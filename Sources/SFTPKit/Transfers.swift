import Foundation

/// Where downloaded bytes go. Chunks arrive out of order.
public protocol DataSink: Sendable {
    func write(_ bytes: [UInt8], at offset: UInt64) throws
}

/// Where uploaded bytes come from.
public protocol DataSource: Sendable {
    func size() throws -> UInt64
    func read(at offset: UInt64, count: Int) throws -> [UInt8]
}

/// pread/pwrite on a descriptor the caller owns (in the worker: the file
/// descriptor the extension opened in its container, plan 4.2).
public struct FileDescriptorIO: DataSink, DataSource {
    public let fd: Int32

    public init(fd: Int32) { self.fd = fd }

    public func write(_ bytes: [UInt8], at offset: UInt64) throws {
        var done = 0
        while done < bytes.count {
            let n = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress! + done, bytes.count - done, off_t(offset) + off_t(done)) }
            if n < 0 {
                if errno == EINTR { continue }
                throw SFTPError.failure("local write failed: \(String(cString: strerror(errno)))")
            }
            done += n
        }
    }

    public func size() throws -> UInt64 {
        var st = Darwin.stat()
        guard fstat(fd, &st) == 0 else { throw SFTPError.failure("local stat failed") }
        return UInt64(st.st_size)
    }

    public func read(at offset: UInt64, count: Int) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + done, count - done, off_t(offset) + off_t(done)) }
            if n < 0 {
                if errno == EINTR { continue }
                throw SFTPError.failure("local read failed: \(String(cString: strerror(errno)))")
            }
            if n == 0 { throw SFTPError.changedDuringTransfer }  // local file shrank
            done += n
        }
        return buffer
    }
}

/// Cancellation and progress for one transfer. Progress is reported at most
/// four times per second, plus once at the end.
public struct TransferControl: Sendable {
    public var isCancelled: @Sendable () -> Bool
    public var progress: @Sendable (_ done: UInt64, _ total: UInt64) -> Void

    public init(
        isCancelled: @escaping @Sendable () -> Bool = { false },
        progress: @escaping @Sendable (UInt64, UInt64) -> Void = { _, _ in }
    ) {
        self.isCancelled = isCancelled
        self.progress = progress
    }
}

final class ProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var done: UInt64 = 0
    private var last: ContinuousClock.Instant?
    private let total: UInt64
    private let report: @Sendable (UInt64, UInt64) -> Void

    init(total: UInt64, report: @escaping @Sendable (UInt64, UInt64) -> Void) {
        self.total = total
        self.report = report
    }

    /// Reports under the lock: chunks finish in parallel, and a smaller value
    /// sent after a larger one would end the session ("progress went back").
    func add(_ n: Int) {
        let now = ContinuousClock.now
        lock.withLock {
            done += UInt64(n)
            guard last == nil || now - last! >= .milliseconds(250) || done == total else { return }
            last = now
            report(done, total)
        }
    }
}

public enum TemporaryEvent: Sendable, Hashable {
    case created(String)
    /// The uid the server gave the temporary file: only a file with this
    /// owner is removed as a leftover later (plan 7.6).
    case owner(String, uid: UInt32)
    /// Gone, or not a leftover any more: it must not be hidden or removed.
    case removed(String)
}

extension SFTPClient {
    /// Plan 7.5: only a regular file, checked by LSTAT and again on the open
    /// handle; never more bytes than FSTAT reported; size and mtime must not
    /// change during the transfer. `maxSize` bounds what a server can make
    /// the Mac store, as FSTAT is the server's word (audit A7).
    public func download(
        _ path: String, to sink: some DataSink, maxSize: UInt64 = .max, control: TransferControl = TransferControl()
    ) async throws -> Attributes {
        try await withTransferSlot {
            // LSTAT first: opening a FIFO would block the single-threaded server.
            guard try await lstat(path).type == .file else { throw SFTPError.refused("not a regular file") }
            let handle = try await open(path, flags: .read)
            // A handle is closed once: the server gives its number to the
            // next OPEN at once, and a second CLOSE would close a handle of
            // another transfer (audit A3).
            var closed = false
            do {
                let before = try await fstat(handle)
                guard before.type == .file, let size = before.size else { throw SFTPError.refused("not a regular file") }
                guard size <= maxSize else { throw SFTPError.limitExceeded("larger than the free space") }
                let counter = ProgressCounter(total: size, report: control.progress)
                try await pipelined(total: size, chunk: server?.maxReadLength ?? 32 * 1024, control: control) { offset, length in
                    var got = 0
                    while got < length {
                        guard let bytes = try await self.read(handle, offset: offset + UInt64(got), length: length - got) else {
                            throw SFTPError.changedDuringTransfer  // shorter than FSTAT said
                        }
                        guard !bytes.isEmpty else { throw SFTPError.protocolViolation("empty DATA") }
                        try sink.write(bytes, at: offset + UInt64(got))
                        got += bytes.count
                        counter.add(bytes.count)
                    }
                }
                let after = try await fstat(handle)
                guard after.size == before.size, after.mtime == before.mtime else { throw SFTPError.changedDuringTransfer }
                closed = true
                try await close(handle)
                if size == 0 { control.progress(0, 0) }
                return after
            } catch {
                if !closed { try? await close(handle) }
                throw error
            }
        }
    }

    /// Plan 7.6. Writes to an exclusively created temporary file with mode
    /// 0600, then renames it onto the target. Never writes into an existing
    /// file in place, never follows a symlink at the target.
    ///
    /// - Parameter onTemporary: tells the owner which temporary names exist,
    ///   so only those are hidden from listings and cleaned up after a crash.
    public func upload(
        from source: some DataSource, to path: String, replacing: Bool, control: TransferControl = TransferControl(),
        onTemporary: @escaping @Sendable (TemporaryEvent) -> Void = { _ in }
    ) async throws -> Attributes {
        try await withTransferSlot {
            guard let server else { throw SFTPError.connectionLost }
            // 1. The target as it is now.
            var target: Attributes?
            do { target = try await lstat(path) } catch SFTPError.noSuchFile {}
            if let target {
                guard replacing else { throw SFTPError.refused("target exists") }
                guard target.type == .file else { throw SFTPError.refused("target is not a regular file") }
            }

            // 2. Exclusive temporary file, mode 0600 from the start.
            let directory = (path as NSString).deletingLastPathComponent
            var temporary = ""
            var handle: Handle?
            var lastError: Error = SFTPError.failure("no temporary file")
            for _ in 0 ..< 3 {
                temporary = PathJoin.child(directory, Self.temporaryName())
                do {
                    handle = try await open(
                        temporary, flags: [.write, .create, .exclusive], attributes: Attributes(permissions: 0o600))
                    break
                } catch SFTPError.failure(let message) {
                    lastError = SFTPError.failure(message)  // most likely "exists": new name
                } catch SFTPError.permissionDenied(let message) {
                    throw SFTPError.permissionDenied(message.isEmpty ? "directory not writable" : message)
                }
            }
            guard let handle else { throw lastError }
            onTemporary(.created(temporary))

            var renamed = false
            var targetRemoved = false
            // See download: a handle is closed once (audit A3).
            var closed = false
            do {
                // 3. The user's uid on this server, from the file just created.
                let own = try await fstat(handle)
                if let uid = own.uid { onTemporary(.owner(temporary, uid: uid)) }
                // 4. Data.
                let size = try source.size()
                let counter = ProgressCounter(total: size, report: control.progress)
                try await pipelined(total: size, chunk: server.maxWriteLength, control: control) { offset, length in
                    let bytes = try source.read(at: offset, count: length)
                    try await self.write(handle, offset: offset, bytes: bytes)
                    counter.add(length)
                }
                if server.supports(ServerInfo.fsync) { try await fsync(handle) }
                // 5. Final mode: the replaced file's, only if it was ours and
                //    without setuid/setgid/sticky; otherwise 0644.
                var mode: UInt32 = 0o644
                if let target, let tm = target.permissions, target.uid != nil, target.uid == own.uid {
                    mode = tm & 0o777
                }
                try await fsetstat(handle, Attributes(permissions: mode))
                closed = true
                try await close(handle)
                // 6. Onto the target.
                if target == nil {
                    // Plain RENAME refuses an existing target on OpenSSH; a
                    // second check narrows the window on servers that do not.
                    if (try? await lstat(path)) != nil { throw SFTPError.refused("target exists") }
                    try await rename(temporary, to: path)
                } else if server.supports(ServerInfo.posixRename) {
                    try await posixRename(temporary, to: path)
                } else {
                    // Gap between REMOVE and RENAME without the extension (documented).
                    guard try await lstat(path).type == .file else { throw SFTPError.refused("target is not a regular file") }
                    // From here on the temporary file can be the only copy on
                    // the server, so the owner forgets it before the REMOVE:
                    // no cleanup after a lost connection may delete it.
                    onTemporary(.removed(temporary))
                    try await remove(path)
                    targetRemoved = true
                    try await rename(temporary, to: path)
                }
                renamed = true
                onTemporary(.removed(temporary))
                if size == 0 { control.progress(0, 0) }
                return try await lstat(path)
            } catch {
                if !renamed {
                    if !closed { try? await close(handle) }
                    if !targetRemoved, (try? await remove(temporary)) != nil { onTemporary(.removed(temporary)) }
                }
                throw error
            }
        }
    }

    /// `.fernwerk-<32 hex>.part`; SystemRandomNumberGenerator is a CSPRNG
    /// on Darwin (arc4random).
    static func temporaryName() -> String {
        var g = SystemRandomNumberGenerator()
        // No String(format:): it may load locale data, which the worker's
        // sandbox does not allow.
        let digits = Array("0123456789abcdef")
        let hex = String(
            (0 ..< 16).flatMap { _ -> [Character] in
                let b = UInt8.random(in: 0 ... 255, using: &g)
                return [digits[Int(b >> 4)], digits[Int(b & 15)]]
            })
        return ".fernwerk-\(hex).part"
    }

    public static func isTemporaryName(_ name: String) -> Bool {
        guard name.hasPrefix(".fernwerk-"), name.hasSuffix(".part"), name.utf8.count == 10 + 32 + 5 else { return false }
        return name.dropFirst(10).prefix(32).allSatisfy(\.isHexDigit)
    }

    /// Runs `chunkWork` for consecutive ranges of `total`, up to
    /// `transferWindow` at a time, and checks for cancellation between them.
    /// Plan 9.8: one range of a file whose size and mtime must still be
    /// `expected` (the version the system asked for), written at the same
    /// offsets into `sink`. Checked with FSTAT before and after.
    public func downloadRange(
        _ path: String, offset: UInt64, length: UInt64, expectedSize: UInt64, expectedMtime: UInt64,
        to sink: some DataSink, control: TransferControl = TransferControl()
    ) async throws -> Attributes {
        try await withTransferSlot {
            guard try await lstat(path).type == .file else { throw SFTPError.refused("not a regular file") }
            let handle = try await open(path, flags: .read)
            // A handle is closed once: the server gives its number to the
            // next OPEN at once, and a second CLOSE would close a handle of
            // another transfer (audit A3).
            var closed = false
            do {
                let before = try await fstat(handle)
                guard before.type == .file, let size = before.size else { throw SFTPError.refused("not a regular file") }
                guard size == expectedSize, before.mtime.map(UInt64.init) == expectedMtime, offset <= size else {
                    throw SFTPError.changedDuringTransfer
                }
                let total = min(length, size - offset)
                let counter = ProgressCounter(total: total, report: control.progress)
                try await pipelined(total: total, chunk: server?.maxReadLength ?? 32 * 1024, control: control) { rel, count in
                    var got = 0
                    while got < count {
                        let at = offset + rel + UInt64(got)
                        guard let bytes = try await self.read(handle, offset: at, length: count - got) else {
                            throw SFTPError.changedDuringTransfer
                        }
                        guard !bytes.isEmpty else { throw SFTPError.protocolViolation("empty DATA") }
                        try sink.write(bytes, at: at)
                        got += bytes.count
                        counter.add(bytes.count)
                    }
                }
                let after = try await fstat(handle)
                guard after.size == before.size, after.mtime == before.mtime else { throw SFTPError.changedDuringTransfer }
                closed = true
                try await close(handle)
                return after
            } catch {
                if !closed { try? await close(handle) }
                throw error
            }
        }
    }

    func pipelined(
        total: UInt64, chunk: Int, control: TransferControl,
        _ chunkWork: @escaping @Sendable (_ offset: UInt64, _ length: Int) async throws -> Void
    ) async throws {
        let window = configuration.transferWindow
        try await withThrowingTaskGroup(of: Void.self) { group in
            var offset: UInt64 = 0
            var running = 0
            while offset < total {
                if control.isCancelled() { throw SFTPError.cancelled }
                if running == window {
                    try await group.next()
                    running -= 1
                }
                let length = Int(min(UInt64(chunk), total - offset))
                let start = offset
                group.addTask { try await chunkWork(start, length) }
                running += 1
                offset += UInt64(length)
            }
            try await group.waitForAll()
        }
        if control.isCancelled() { throw SFTPError.cancelled }
    }
}

public enum PathJoin {
    public static func child(_ directory: String, _ name: String) -> String {
        directory == "/" ? "/" + name : directory + "/" + name
    }
}
