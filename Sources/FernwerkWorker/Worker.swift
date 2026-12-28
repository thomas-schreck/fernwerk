import FernwerkCore
import Foundation
import SFTPKit

/// fernwerk-sftp: one SFTP session for one mount, inside the sandbox.
///
/// Descriptors (set up by fernwerkd, plan 4.2): 3 = ssh stdout, 4 = ssh
/// stdin, 5 = control socket. The worker exits when the control socket
/// closes, on a protocol violation from the daemon, and when the SFTP
/// session ends; fernwerkd then reconnects on the next request.
public final class Worker: @unchecked Sendable {
    public static let sftpIn: Int32 = 3
    public static let sftpOut: Int32 = 4
    public static let control: Int32 = 5

    enum Exit: Int32 {
        case controlClosed = 0, sandbox = 10, connect = 11, protocolViolation = 12, sessionEnded = 13
    }

    let socket: FrameSocket
    let client: SFTPClient
    private let lock = NSLock()
    private var cancelled: Set<UInt32> = []
    private var running: Set<UInt32> = []

    init(socket: FrameSocket, client: SFTPClient) {
        self.socket = socket
        self.client = client
    }

    /// The worker's entry point. Never returns.
    public static func main(configuration: ClientConfiguration = ClientConfiguration()) -> Never {
        do {
            try Sandbox.enter()
        } catch {
            // Without the sandbox the worker does not touch any input.
            _exit(Exit.sandbox.rawValue)
        }
        var configuration = configuration
        configuration.maxTransfers = WorkerProtocol.maxTransfers
        let socket = FrameSocket(fd: control)
        let client = SFTPClient(
            transport: FileDescriptorTransport(readFD: sftpIn, writeFD: sftpOut), configuration: configuration)
        let worker = Worker(socket: socket, client: client)
        Task.detached { await worker.start() }
        dispatchMain()
    }

    func start() async {
        do {
            _ = try await client.connect()
            let home = try await client.realpath(".")
            reply(0, .ready(loginDirectory: home))
        } catch {
            reply(0, .failure(Self.failure(error)))
            exit(.connect)
        }
        let thread = Thread { [self] in receiveLoop() }
        thread.stackSize = 1 << 20
        thread.start()
    }

    private func receiveLoop() {
        while true {
            let message: (frame: [UInt8], descriptor: Int32?)?
            do { message = try socket.receive() } catch { exit(.protocolViolation) }
            guard let message else { exit(.controlClosed) }
            let decoded: (UInt32, WorkerRequest)
            do { decoded = try WorkerRequest.decode(message.frame) } catch {
                if let d = message.descriptor { close(d) }
                exit(.protocolViolation)
            }
            let (id, request) = decoded
            // A descriptor only with a transfer, a transfer only with one.
            guard request.carriesDescriptor == (message.descriptor != nil) else {
                if let d = message.descriptor { close(d) }
                exit(.protocolViolation)
            }
            if case .cancel(let target) = request {
                lock.withLock { if running.contains(target) { cancelled.insert(target) } }
                continue
            }
            let fresh = lock.withLock { running.insert(id).inserted }
            guard fresh else {
                if let d = message.descriptor { close(d) }
                exit(.protocolViolation)
            }
            let descriptor = message.descriptor
            Task.detached { [self] in
                let result: WorkerReply
                do {
                    result = try await handle(id: id, request, descriptor: descriptor)
                } catch {
                    result = .failure(Self.failure(error))
                }
                if let descriptor { close(descriptor) }
                lock.withLock {
                    running.remove(id)
                    cancelled.remove(id)
                }
                reply(id, result)
                if await client.isClosed { exit(.sessionEnded) }
            }
        }
    }

    private func reply(_ id: UInt32, _ r: WorkerReply) {
        do { try socket.send(r.encode(id: id)) } catch { exit(.controlClosed) }
    }

    private func exit(_ code: Exit) -> Never {
        _exit(code.rawValue)
    }

    private func control(for id: UInt32) -> TransferControl {
        TransferControl(
            isCancelled: { [self] in lock.withLock { cancelled.contains(id) } },
            progress: { [self] done, total in reply(id, .progress(done: done, total: total)) })
    }

    // MARK: Requests

    func handle(id: UInt32, _ request: WorkerRequest, descriptor: Int32?) async throws -> WorkerReply {
        switch request {
        case .list(let path):
            let entries = try await client.listDirectory(path)
            // Frames go out while the links are read, cut by number and by
            // size: one frame must fit a datagram (an entry can take over
            // 4 KiB), and a folder full of links must not stay silent until
            // the daemon's watchdog ends the session (audit A4, A5).
            var out: [WorkerEntry] = []
            var bytes = 0
            for e in entries where e.name.count <= WorkerProtocol.maxName {
                var w = Self.entry(e.attributes, name: e.name)
                if w.type == .symlink {
                    let link = try? await client.readlink(PathJoin.child(path, e.name))
                    w.linkTarget = link.flatMap { $0.count <= WorkerProtocol.maxPath ? $0 : nil }
                }
                let size = 64 + w.name.count + (w.linkTarget?.count ?? 0)
                if out.count == WorkerProtocol.entriesPerFrame || bytes + size > WorkerProtocol.maxFrame / 2 {
                    reply(id, .entries(out, last: false))
                    out = []
                    bytes = 0
                }
                out.append(w)
                bytes += size
            }
            return .entries(out, last: true)
        case .lstat(let path):
            return .entry(try await entry(path))
        case .realpath(let path):
            let p = try await client.realpath(path)
            guard p.utf8.count <= WorkerProtocol.maxPath else { throw SFTPError.limitExceeded("path too long") }
            return .text(p)
        case .download(let path):
            let attrs = try await client.download(
                path, to: FileDescriptorIO(fd: descriptor!), maxSize: Self.freeSpace(descriptor!), control: control(for: id))
            return .entry(Self.entry(attrs))
        case .readRange(let path, let offset, let length, let expected):
            guard expected.type == .file else { throw SFTPError.refused("not a regular file") }
            guard UInt64(length) <= Self.freeSpace(descriptor!) else { throw SFTPError.limitExceeded("larger than the free space") }
            let attrs = try await client.downloadRange(
                path, offset: offset, length: length, expectedSize: expected.size, expectedMtime: expected.mtime,
                to: FileDescriptorIO(fd: descriptor!), control: control(for: id))
            return .entry(Self.entry(attrs))
        case .upload(let path, let replacing):
            let attrs = try await client.upload(
                from: FileDescriptorIO(fd: descriptor!), to: path, replacing: replacing, control: control(for: id)
            ) { [self] event in
                switch event {
                case .created(let p): reply(id, .temporaryCreated(path: p))
                case .owner(let p, let uid): reply(id, .temporaryOwner(path: p, uid: uid))
                case .removed(let p): reply(id, .temporaryRemoved(path: p))
                }
            }
            return .entry(Self.entry(attrs))
        case .mkdir(let path):
            do { try await client.mkdir(path) } catch SFTPError.failure(let m) {
                if (try? await client.lstat(path)) != nil { throw WorkerFailure(.exists, m) }
                throw SFTPError.failure(m)
            }
            return .entry(try await entry(path))
        case .rename(let from, let to, let overwrite):
            if overwrite {
                // Replace files and links only, never a folder.
                if let target = try? await client.lstat(to), target.type == .directory {
                    throw SFTPError.refused("target is a folder")
                }
                guard await client.server?.supports(ServerInfo.posixRename) == true else {
                    throw SFTPError.unsupported("server cannot replace atomically")
                }
                try await client.posixRename(from, to: to)
            } else {
                // SSH_FXP_RENAME must not replace an existing target; OpenSSH
                // keeps to that, some servers do not. Checked right before as
                // well, which narrows the window on those (D19).
                if (try? await client.lstat(to)) != nil { throw WorkerFailure(.exists, "target exists") }
                do { try await client.rename(from, to: to) } catch SFTPError.failure(let m) {
                    // OpenSSH answers a plain "Failure" when the target exists.
                    if (try? await client.lstat(to)) != nil { throw WorkerFailure(.exists, m) }
                    throw SFTPError.failure(m)
                }
            }
            return .entry(try await entry(to))
        case .remove(let path, let expected):
            let current: WorkerEntry
            do { current = try await entry(path) } catch SFTPError.noSuchFile { return .done }
            guard Self.matches(current, expected) else { throw SFTPError.refused("changed on the server") }
            do {
                if current.type == .directory { try await client.rmdir(path) } else { try await client.remove(path) }
            } catch SFTPError.noSuchFile {}
            return .done
        case .removeTree(let path, let expected, let known):
            let current: WorkerEntry
            do { current = try await entry(path) } catch SFTPError.noSuchFile { return .count(0) }
            guard current.type == .directory, Self.matches(current, expected) else {
                throw SFTPError.refused("changed on the server")
            }
            // Without a sign of life the daemon's watchdog would end the
            // session in the middle of a large folder.
            let total = UInt64(SFTPClient.removeTreeSteps(entries: known.count))
            let n = try await client.removeTree(path) { relative, attrs in
                guard let v = known[relative] else { return false }
                return Self.matches(Self.entry(attrs), v)
            } progress: { [self] steps in
                reply(id, .progress(done: min(UInt64(steps), total), total: total))
            }
            return .count(UInt32(n))
        case .cleanTemporary(let paths):
            for (path, uid) in paths {
                let name = (path as NSString).lastPathComponent
                guard SFTPClient.isTemporaryName(name) else { continue }
                do {
                    let a = try await client.lstat(path)
                    guard a.type == .file, a.uid == uid else { continue }
                    try await client.remove(path)
                } catch SFTPError.noSuchFile {
                } catch {
                    continue
                }
                reply(id, .temporaryRemoved(path: path))
            }
            return .done
        case .cancel:
            return .done
        }
    }

    private func entry(_ path: String) async throws -> WorkerEntry {
        var e = Self.entry(try await client.lstat(path))
        if e.type == .symlink {
            let link = try? await client.readlink(path)
            e.linkTarget = link.flatMap { $0.count <= WorkerProtocol.maxPath ? $0 : nil }
        }
        return e
    }

    /// What may be written to the descriptor's volume, keeping 256 MiB free
    /// for the system; unbounded if the volume cannot be asked.
    static func freeSpace(_ fd: Int32) -> UInt64 {
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0 else { return .max }
        let free = UInt64(fs.f_bavail).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
        guard !free.overflow else { return .max }
        return free.partialValue.subtractingReportingOverflow(256 << 20).overflow ? 0 : free.partialValue - (256 << 20)
    }

    static func entry(_ a: Attributes, name: [UInt8] = []) -> WorkerEntry {
        let type: WorkerFileType =
            switch a.type {
            case .file: .file
            case .directory: .directory
            case .symlink: .symlink
            default: .other
            }
        return WorkerEntry(
            name: name, type: type, size: a.size ?? 0, mtime: UInt64(a.mtime ?? 0), mode: a.permissions ?? 0, uid: a.uid ?? 0)
    }

    /// Folders change size and mtime with their contents: only the type is
    /// compared. Files and links: type, size and mtime.
    static func matches(_ e: WorkerEntry, _ v: WorkerVersion) -> Bool {
        guard e.type == v.type else { return false }
        return e.type == .directory || (e.size == v.size && e.mtime == v.mtime)
    }

    static func failure(_ error: Error) -> WorkerFailure {
        if let f = error as? WorkerFailure { return f }
        guard let e = error as? SFTPError else { return WorkerFailure(.failure, "\(error)") }
        switch e {
        case .noSuchFile(let m): return WorkerFailure(.noSuchFile, m)
        case .permissionDenied(let m): return WorkerFailure(.permissionDenied, m)
        case .failure(let m): return WorkerFailure(.failure, m)
        case .unsupported(let m): return WorkerFailure(.unsupported, m)
        case .connectionLost: return WorkerFailure(.connectionLost)
        case .protocolViolation(let m): return WorkerFailure(.protocolViolation, m)
        case .timeout: return WorkerFailure(.timeout)
        case .limitExceeded(let m): return WorkerFailure(.limitExceeded, m)
        case .cancelled: return WorkerFailure(.cancelled)
        case .refused(let m): return WorkerFailure(m == "target exists" ? .exists : .refused, m)
        case .changedDuringTransfer: return WorkerFailure(.changedDuringTransfer)
        }
    }
}

extension PathJoin {
    static func child(_ directory: String, _ name: [UInt8]) -> String {
        child(directory, String(decoding: name, as: UTF8.self))
    }
}
