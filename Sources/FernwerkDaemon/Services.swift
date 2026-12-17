import FernwerkCore
import Foundation
import os

/// The daemon: the two XPC services of plan 8.1 on top of the registry.
public final class Daemon: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    public let registry: MountRegistry
    let version: String
    let transfers = TransferTable()
    /// Limits over all files connections together (audit B11).
    let allRequests = RequestGate(limit: 1024)
    static let maxFilesConnections = 64
    private let connectionLock = NSLock()
    private var filesConnections = 0
    private let log = Logger(subsystem: "de.schreck-thomas.fernwerk", category: "xpc")
    private var listeners: [NSXPCListener] = []
    private var filesListener: NSXPCListener?
    private var watcher: ConfigWatcher?

    public init(registry: MountRegistry, version: String) {
        self.registry = registry
        self.version = version
    }

    /// Starts both Mach services with their pinned requirements, loads the
    /// config and watches it.
    public func run(settingsDirectory: URL) async {
        await registry.load(activateAll: false)
        watcher = ConfigWatcher(directory: settingsDirectory) { [registry] in
            Task { await registry.load(activateAll: false) }
        }
        for (name, requirement) in [(XPCNames.files, XPCNames.filesClients), (XPCNames.control, XPCNames.controlClients)] {
            let l = NSXPCListener(machServiceName: name)
            l.setConnectionCodeSigningRequirement(requirement)
            l.delegate = self
            // Before resume: the role of a connection is decided by this
            // (audit B4).
            if name == XPCNames.files { filesListener = l }
            listeners.append(l)
            l.resume()
        }
        log.info("fernwerkd \(self.version, privacy: .public) started")
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        // The requirement was already checked on the audit token
        // (setConnectionCodeSigningRequirement); a connection that fails it
        // never reaches this point.
        if listener === filesListener {
            let admitted = connectionLock.withLock {
                guard filesConnections < Self.maxFilesConnections else { return false }
                filesConnections += 1
                return true
            }
            guard admitted else {
                log.error("refusing a files connection: \(Self.maxFilesConnections) are open")
                return false
            }
            let service = FilesService(daemon: self, connection: c)
            c.exportedInterface = NSXPCInterface(with: FilesXPC.self)
            c.exportedObject = service
            c.remoteObjectInterface = NSXPCInterface(with: ProgressXPC.self)
            c.invalidationHandler = { [transfers, weak self] in
                transfers.cancelAll(owner: ObjectIdentifier(service))
                self?.connectionLock.withLock { self?.filesConnections -= 1 }
            }
        } else {
            c.exportedInterface = NSXPCInterface(with: ControlXPC.self)
            c.exportedObject = ControlService(daemon: self)
        }
        c.resume()
        return true
    }
}

// MARK: Files

/// Requests at a time (plan 8.3): 256 per connection, inside a limit for
/// all connections together.
final class RequestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0
    let limit: Int
    let parent: RequestGate?

    init(limit: Int = 256, parent: RequestGate? = nil) {
        self.limit = limit
        self.parent = parent
    }

    func enter() -> Bool {
        let entered = lock.withLock {
            guard running < limit else { return false }
            running += 1
            return true
        }
        guard entered else { return false }
        if let parent, !parent.enter() {
            lock.withLock { running -= 1 }
            return false
        }
        return true
    }

    func leave() {
        lock.withLock { running -= 1 }
        parent?.leave()
    }
}

final class TransferTable: @unchecked Sendable {
    struct Item {
        let owner: ObjectIdentifier
        /// Set by `start`; the entry exists before its task runs.
        var task: Task<Void, Never>?
        var status: TransferStatus
        /// Cancelled from the menu or the CLI.
        var stopped = false
        /// Cancelled before `start`: the task is cancelled as it arrives.
        var cancelled = false
    }
    private let lock = NSLock()
    private var items: [String: Item] = [:]

    func key(_ owner: ObjectIdentifier, _ id: String) -> String { "\(owner.hashValue)/\(id)" }

    /// Enters a transfer before its task exists, so a second request with
    /// the same id is refused without ever running and the task's `finish`
    /// only ever removes its own entry (audit B1).
    func reserve(owner: ObjectIdentifier, id: String, status: TransferStatus) -> Bool {
        lock.withLock {
            let k = key(owner, id)
            guard items[k] == nil else { return false }
            var status = status
            status.token = UUID().uuidString
            items[k] = Item(owner: owner, status: status)
            return true
        }
    }

    func start(owner: ObjectIdentifier, id: String, task: Task<Void, Never>) {
        lock.withLock {
            let k = key(owner, id)
            guard items[k] != nil else { return task.cancel() }
            items[k]?.task = task
            if items[k]?.cancelled == true { task.cancel() }
        }
    }

    func add(owner: ObjectIdentifier, id: String, task: Task<Void, Never>, status: TransferStatus) -> Bool {
        guard reserve(owner: owner, id: id, status: status) else { return false }
        start(owner: owner, id: id, task: task)
        return true
    }

    private func cancelUnlocked(_ k: String) {
        items[k]?.cancelled = true
        items[k]?.task?.cancel()
    }

    func progress(owner: ObjectIdentifier, id: String, done: UInt64, total: UInt64) {
        lock.withLock {
            items[key(owner, id)]?.status.done = done
            items[key(owner, id)]?.status.total = total
        }
    }

    func finish(owner: ObjectIdentifier, id: String) { lock.withLock { items[key(owner, id)] = nil } }

    func cancel(owner: ObjectIdentifier, id: String) { lock.withLock { cancelUnlocked(key(owner, id)) } }

    func cancelAll(owner: ObjectIdentifier) {
        lock.withLock { for (k, i) in items where i.owner == owner { cancelUnlocked(k) } }
    }

    /// From the menu or the CLI (control service): by token, or all for nil;
    /// only cancellable transfers. Marked stopped, so the extension excludes
    /// a new file from sync instead of the system retrying it.
    @discardableResult
    func cancel(token: String?) -> Int {
        lock.withLock {
            let keys = items.filter { (token == nil || $0.value.status.token == token) && $0.value.status.cancellable }.map(\.key)
            for k in keys {
                items[k]?.stopped = true
                cancelUnlocked(k)
            }
            return keys.count
        }
    }

    /// "Pause syncing": the mount's transfers end as cancelled by the
    /// system, which retries them after "Resume".
    func cancel(mount: String) { lock.withLock { for (k, i) in items where i.status.mount == mount { cancelUnlocked(k) } } }

    func isStopped(owner: ObjectIdentifier, id: String) -> Bool { lock.withLock { items[key(owner, id)]?.stopped ?? false } }

    var all: [TransferStatus] { lock.withLock { items.values.map(\.status) } }
}

final class FilesService: NSObject, FilesXPC, @unchecked Sendable {
    unowned let daemon: Daemon
    weak var connection: NSXPCConnection?
    let gate: RequestGate
    private let log = Logger(subsystem: "de.schreck-thomas.fernwerk", category: "files")

    init(daemon: Daemon, connection: NSXPCConnection) {
        self.daemon = daemon
        self.connection = connection
        gate = RequestGate(parent: daemon.allRequests)
    }

    private typealias Reply = @Sendable (Data?, Data?) -> Void

    /// Runs one request: gate, decode, work, encode. Errors go back as a
    /// `RemoteError` in the second argument.
    private func serve<Req: Decodable & Sendable, Res: Encodable & Sendable>(
        _ type: Req.Type, _ data: Data, _ reply: @escaping Reply,
        _ work: @escaping @Sendable (Req, MountSession) async throws(RemoteError) -> Res
    ) {
        guard gate.enter() else { return reply(nil, XPCCoding.encode(RemoteError(.refused, "too many requests"))) }
        let registry = daemon.registry
        Task { [gate] in
            defer { gate.leave() }
            do {
                let request = try XPCCoding.decode(type, data)
                let mount = Self.mountName(request)
                let session = try await registry.session(mount)
                reply(XPCCoding.encode(try await work(request, session)), nil)
            } catch let e as RemoteError {
                reply(nil, XPCCoding.encode(e))
            } catch {
                reply(nil, XPCCoding.encode(RemoteError(.failed)))
            }
        }
    }

    private static func mountName(_ r: Any) -> String {
        switch r {
        case let r as PathRequest: r.mount
        case let r as TransferRequest: r.mount
        case let r as RenameRequest: r.mount
        case let r as RemoveRequest: r.mount
        default: ""
        }
    }

    func list(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        serve(PathRequest.self, request, reply) { r, s throws(RemoteError) in try await s.listDirectory(r.path) }
    }

    func stat(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        serve(PathRequest.self, request, reply) { r, s throws(RemoteError) in try await s.stat(r.path) }
    }

    func mkdir(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        serve(PathRequest.self, request, reply) { r, s throws(RemoteError) in try await s.mkdir(r.path) }
    }

    func rename(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        serve(RenameRequest.self, request, reply) { r, s throws(RemoteError) in
            try await s.rename(r.from, to: r.to, overwrite: r.overwrite)
        }
    }

    func remove(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        serve(RemoveRequest.self, request, reply) { r, s throws(RemoteError) in
            try await s.remove(r.path, expected: r.expected, known: r.known)
        }
    }

    func mounts(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let registry = daemon.registry
        Task {
            let info = await registry.activeMounts().map { MountInfo(name: $0.name, readOnly: $0.readOnly) }
            reply(XPCCoding.encode(info), nil)
        }
    }

    func download(_ request: Data, to handle: FileHandle, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        transfer(request, handle: handle, upload: false, reply: reply)
    }

    func upload(_ request: Data, from handle: FileHandle, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        transfer(request, handle: handle, upload: true, reply: reply)
    }

    func cancel(_ transferID: String) {
        daemon.transfers.cancel(owner: ObjectIdentifier(self), id: transferID)
    }

    private func transfer(_ data: Data, handle: FileHandle, upload: Bool, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        guard gate.enter() else { return reply(nil, XPCCoding.encode(RemoteError(.refused, "too many requests"))) }
        let request: TransferRequest
        do { request = try XPCCoding.decode(TransferRequest.self, data) } catch {
            gate.leave()
            return reply(nil, XPCCoding.encode(RemoteError(.failed, "bad payload")))
        }
        guard request.transferID.utf8.count <= 128 else {
            gate.leave()
            return reply(nil, XPCCoding.encode(RemoteError(.failed, "bad transfer id")))
        }
        let owner = ObjectIdentifier(self)
        let registry = daemon.registry
        let table = daemon.transfers
        // The mount name is shown in status as it is: only a valid name gets
        // into the table.
        guard ConfigParser.isValidName(request.mount) else {
            gate.leave()
            return reply(nil, XPCCoding.encode(RemoteError(.unknownMount)))
        }
        let name = (request.path as NSString).lastPathComponent
        var status = TransferStatus(mount: request.mount, name: DisplayPolicy.sanitize(name), upload: upload, done: 0, total: 0)
        status.cancellable = !(upload && request.replacing)
        guard table.reserve(owner: owner, id: request.transferID, status: status) else {
            gate.leave()
            return reply(nil, XPCCoding.encode(RemoteError(.refused, "transfer id in use")))
        }
        let progressProxy = ProgressRelay(connection?.remoteObjectProxyWithErrorHandler { _ in } as? ProgressXPC)
        let id = request.transferID
        let task = Task { [gate] in
            defer {
                gate.leave()
                table.finish(owner: owner, id: id)
            }
            let report: @Sendable (UInt64, UInt64) -> Void = { done, total in
                table.progress(owner: owner, id: id, done: done, total: total)
                progressProxy.send(id, done, total)
            }
            do {
                let session = try await registry.session(request.mount)
                let fd = handle.fileDescriptor
                let entry =
                    upload
                    ? try await session.upload(from: fd, to: request.path, replacing: request.replacing, progress: report)
                    : try await {
                        if let r = request.range {
                            return try await session.readRange(
                                request.path, to: fd, offset: r.offset, length: r.length, expected: r.expected, progress: report)
                        }
                        return try await session.download(request.path, to: fd, progress: report)
                    }()
                withExtendedLifetime(handle) {}
                reply(XPCCoding.encode(entry), nil)
            } catch {
                if table.isStopped(owner: owner, id: id) {
                    reply(nil, XPCCoding.encode(RemoteError(.stopped)))
                } else {
                    reply(nil, XPCCoding.encode(error as? RemoteError ?? RemoteError(.failed)))
                }
            }
        }
        table.start(owner: owner, id: id, task: task)
    }
}

// MARK: Control

final class ControlService: NSObject, ControlXPC, @unchecked Sendable {
    unowned let daemon: Daemon

    init(daemon: Daemon) { self.daemon = daemon }

    func ping(reply: @escaping @Sendable (String) -> Void) { reply(daemon.version) }

    func status(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let d = daemon
        Task {
            let status = DaemonStatus(
                version: d.version, configError: await d.registry.configError, mounts: await d.registry.status(),
                transfers: d.transfers.all, connecting: await d.registry.connectingMounts())
            reply(XPCCoding.encode(status), nil)
        }
    }

    func reload(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let registry = daemon.registry
        Task { reply(XPCCoding.encode(await registry.load(activateAll: true)), nil) }
    }

    func refresh(_ mount: String?, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let registry = daemon.registry
        Task {
            let names = await registry.activeMounts().map(\.name).filter { mount == nil || $0 == mount }
            guard !names.isEmpty else { return reply(nil, XPCCoding.encode(RemoteError(.unknownMount))) }
            for n in names { await registry.domains.signal(n) }
            reply(XPCCoding.encode(names), nil)
        }
    }

    func doctor(_ mount: String?, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let registry = daemon.registry
        Task { reply(XPCCoding.encode(await Doctor.run(registry: registry, mount: mount)), nil) }
    }

    func cancelTransfer(_ token: String?, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        guard token.map({ $0.utf8.count <= 64 }) ?? true else {
            return reply(nil, XPCCoding.encode(RemoteError(.failed, "bad token")))
        }
        reply(XPCCoding.encode(daemon.transfers.cancel(token: token)), nil)
    }

    func pause(_ mount: String, paused: Bool, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let registry = daemon.registry
        let transfers = daemon.transfers
        Task {
            guard await registry.activeMounts().contains(where: { $0.name == mount }) else {
                return reply(nil, XPCCoding.encode(RemoteError(.unknownMount)))
            }
            do {
                try await registry.domains.setPaused(mount, paused)
                if paused { transfers.cancel(mount: mount) }
                reply(XPCCoding.encode(paused), nil)
            } catch {
                reply(nil, XPCCoding.encode(error as? RemoteError ?? RemoteError(.failed, "\((error as NSError).code)")))
            }
        }
    }
}

// MARK: Config watching

/// Watches the config folder (the file may be replaced atomically) and
/// calls back debounced by 1 s (plan 5).
final class ConfigWatcher: @unchecked Sendable {
    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private let queue = DispatchQueue(label: "config-watch")
    private let directory: URL
    private let onChange: @Sendable () -> Void

    init(directory: URL, onChange: @escaping @Sendable () -> Void) {
        self.directory = directory
        self.onChange = onChange
        queue.async { self.watch() }
    }

    private func watch() {
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else {
            // The folder does not exist yet: look again in 5 s.
            queue.asyncAfter(deadline: .now() + 5) { self.watch() }
            return
        }
        let s = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend, .attrib], queue: queue)
        s.setEventHandler { [weak self] in
            guard let self else { return }
            if s.data.contains(.delete) || s.data.contains(.rename) {
                s.cancel()
                self.queue.asyncAfter(deadline: .now() + 1) { self.watch() }
            }
            self.schedule()
        }
        s.setCancelHandler { close(fd) }
        s.resume()
        source = s
    }

    private func schedule() {
        pending?.cancel()
        let item = DispatchWorkItem { [onChange] in onChange() }
        pending = item
        queue.asyncAfter(deadline: .now() + 1, execute: item)
    }
}

/// The extension's progress proxy; NSXPC proxies may be used from any thread.
struct ProgressRelay: @unchecked Sendable {
    let proxy: ProgressXPC?
    init(_ proxy: ProgressXPC?) { self.proxy = proxy }
    func send(_ id: String, _ done: UInt64, _ total: UInt64) { proxy?.progress(id, done: done, total: total) }
}
