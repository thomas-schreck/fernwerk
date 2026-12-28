import FernwerkCore
import Foundation
import os

/// One mount in the daemon: its connection (lazy, idle-closed, plan 6.3),
/// the path policy (8.3) and the second check of every worker reply (4.2).
/// All paths in this API are mount-relative and validated here.
public actor MountSession {
    public enum State: String, Codable, Sendable { case idle, connecting, connected, failed }

    public struct Environment: Sendable {
        public var worker: String
        public var transport: @Sendable (Mount) -> TransportCommand
        public var timeouts = WorkerConnection.Timeouts()
        public var idleTimeout: Duration = .seconds(600)
        public var backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(5)]
        /// Where the names of temporary upload files are recorded.
        public var stateDirectory: URL
        /// `ssh -G` for an alias, run before each connection to check the
        /// activated target (audit B3); nil skips the check (tests).
        public var sshConfig: (@Sendable (String) -> String?)?

        public init(worker: String, transport: @escaping @Sendable (Mount) -> TransportCommand, stateDirectory: URL) {
            self.worker = worker
            self.transport = transport
            self.stateDirectory = stateDirectory
        }
    }

    public let mount: Mount
    let environment: Environment
    private let log = Logger(subsystem: "de.schreck-thomas.fernwerk", category: "mount")
    private var connection: WorkerConnection?
    private var connecting: Task<WorkerConnection, Error>?
    private var root: String?
    private var lastUse = ContinuousClock.now
    private var inFlight = 0
    private(set) var activeTransfers = 0
    private var transferWaiters: [(id: Int, continuation: CheckedContinuation<Bool, Never>)] = []
    private var lastTransferWaiter = 0
    private var closed = false
    private var idleTask: Task<Void, Never>?
    public private(set) var state: State = .idle
    public private(set) var lastError: RemoteError?
    public private(set) var lastStderr: [SSHStderr.Line] = []
    private var temporary: [String: UInt32?] = [:]
    private var onStateChange: (@Sendable (String, State) -> Void)?

    /// The `user@hostname:port` the mount was activated for.
    let expectedTarget: String?

    public init(
        mount: Mount, environment: Environment, expectedTarget: String? = nil,
        onStateChange: (@Sendable (String, State) -> Void)? = nil
    ) {
        self.mount = mount
        self.environment = environment
        self.expectedTarget = expectedTarget
        self.onStateChange = onStateChange
        temporary = Self.loadTemporary(environment.stateDirectory, mount.name)
    }

    // MARK: Operations

    /// Listing with the parts of a multi-frame reply collected.
    public func listDirectory(_ path: String) async throws(RemoteError) -> ListResult {
        let parts = try components(path)
        let collector = EntryCollector()
        let reply = try await call(interim: { r in
            if case .entries(let list, _) = r { collector.add(list) }
        }) { root in .list(path: PathPolicy.join(root: root, parts)) }
        guard case .entries(let list, true) = reply else { throw RemoteError(.failed, "unexpected reply") }
        collector.add(list)
        return validateListing(collector.entries, folder: parts)
    }

    public func stat(_ path: String) async throws(RemoteError) -> RemoteEntry {
        let parts = try components(path)
        let reply = try await call { root in .lstat(path: PathPolicy.join(root: root, parts)) }
        return try entry(reply, at: parts)
    }

    public func download(_ path: String, to fd: Int32, progress: @escaping @Sendable (UInt64, UInt64) -> Void)
        async throws(RemoteError) -> RemoteEntry
    {
        let parts = try components(path)
        try Self.requireRegularFile(fd)
        let reply = try await call(
            descriptor: fd,
            interim: { r in if case .progress(let d, let t) = r { progress(d, t) } }
        ) { root in .download(path: PathPolicy.join(root: root, parts)) }
        return try entry(reply, at: parts)
    }

    /// Plan 9.8: one range of a file at the version the system asked for.
    public func readRange(
        _ path: String, to fd: Int32, offset: UInt64, length: UInt64, expected: WorkerVersion,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws(RemoteError) -> RemoteEntry {
        let parts = try components(path)
        try Self.requireRegularFile(fd)
        let reply = try await call(
            descriptor: fd,
            interim: { r in if case .progress(let d, let t) = r { progress(d, t) } }
        ) { root in .readRange(path: PathPolicy.join(root: root, parts), offset: offset, length: length, expected: expected) }
        return try entry(reply, at: parts)
    }

    public func upload(
        from fd: Int32, to path: String, replacing: Bool, progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws(RemoteError) -> RemoteEntry {
        let parts = try mutablePath(path)
        try Self.requireRegularFile(fd)
        let reply = try await call(
            descriptor: fd,
            interim: { [weak self] r in
                switch r {
                case .progress(let d, let t): progress(d, t)
                case .temporaryCreated(let p): Task { await self?.recordTemporary(p, uid: nil) }
                case .temporaryOwner(let p, let uid): Task { await self?.recordTemporary(p, uid: uid) }
                case .temporaryRemoved(let p): Task { await self?.forgetTemporary(p) }
                default: break
                }
            }
        ) { root in .upload(path: PathPolicy.join(root: root, parts), replacing: replacing) }
        log.info("upload in \(self.mount.name, privacy: .public): \(path, privacy: .private)")
        return try entry(reply, at: parts)
    }

    public func mkdir(_ path: String) async throws(RemoteError) -> RemoteEntry {
        let parts = try mutablePath(path)
        let reply = try await call { root in .mkdir(path: PathPolicy.join(root: root, parts)) }
        log.info("mkdir in \(self.mount.name, privacy: .public): \(path, privacy: .private)")
        return try entry(reply, at: parts)
    }

    public func rename(_ from: String, to: String, overwrite: Bool) async throws(RemoteError) -> RemoteEntry {
        let source = try mutablePath(from)
        let target = try mutablePath(to)
        guard !target.starts(with: source) else { throw RemoteError(.invalidPath, "into itself") }
        let reply = try await call { root in
            .rename(from: PathPolicy.join(root: root, source), to: PathPolicy.join(root: root, target), overwrite: overwrite)
        }
        log.info("rename in \(self.mount.name, privacy: .public): \(from, privacy: .private) -> \(to, privacy: .private)")
        return try entry(reply, at: target)
    }

    /// `known`: versions of all descendants the caller knows, by path
    /// relative to `path`; nil for a non-recursive delete.
    public func remove(_ path: String, expected: WorkerVersion, known: [String: WorkerVersion]?) async throws(RemoteError)
        -> Int
    {
        let parts = try mutablePath(path)
        if let known {
            guard known.count <= WorkerProtocol.maxKnownChildren else { throw RemoteError(.refused, "too many items") }
            for key in known.keys { _ = try components(key) }
            let reply = try await call { root in
                .removeTree(path: PathPolicy.join(root: root, parts), expected: expected, known: known)
            }
            guard case .count(let n) = reply else { throw RemoteError(.failed, "unexpected reply") }
            log.info("delete in \(self.mount.name, privacy: .public): \(path, privacy: .private), \(n) items")
            return Int(n)
        }
        let reply = try await call { root in .remove(path: PathPolicy.join(root: root, parts), expected: expected) }
        guard case .done = reply else { throw RemoteError(.failed, "unexpected reply") }
        log.info("delete in \(self.mount.name, privacy: .public): \(path, privacy: .private)")
        return 1
    }

    /// The SFTP checks of `fernwerk doctor` (plan 10.1).
    public func check() async throws(RemoteError) -> (root: String, entries: Int) {
        let result = try await listDirectory("")
        _ = try await stat("")
        return (root ?? "", result.entries.count)
    }

    public func close() {
        closed = true
        connection?.terminate(WorkerFailure(.connectionLost, "closed"))
        connection = nil
        connecting?.cancel()
        connecting = nil
        idleTask?.cancel()
        setState(.idle)
    }

    /// Test hook: the running connection's process ids.
    public var processIDs: (transport: pid_t, worker: pid_t)? {
        connection.map { ($0.transportPID, $0.workerPID) }
    }

    public var resolvedRoot: String? { root }

    // MARK: Paths

    private func components(_ path: String) throws(RemoteError) -> [String] {
        do { return try PathPolicy.components(of: path) } catch { throw RemoteError(.invalidPath) }
    }

    /// Mutations: never on a read-only mount, never the mount root (8.3).
    private func mutablePath(_ path: String) throws(RemoteError) -> [String] {
        guard !mount.readOnly else { throw RemoteError(.readOnly) }
        let parts = try components(path)
        guard !parts.isEmpty else { throw RemoteError(.refused, "mount root") }
        // Fernwerk's own temporary names are not available to clients.
        if let last = parts.last, last.hasPrefix(".fernwerk-"), last.hasSuffix(".part") {
            throw RemoteError(.invalidPath)
        }
        return parts
    }

    /// The extension passes a descriptor of a file it created or opened:
    /// only regular files are accepted (no FIFO, socket or device).
    static func requireRegularFile(_ fd: Int32) throws(RemoteError) {
        var st = Darwin.stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            throw RemoteError(.refused, "not a regular file")
        }
    }

    // MARK: Validation of worker replies

    private func entry(_ reply: WorkerReply, at parts: [String]) throws(RemoteError) -> RemoteEntry {
        guard case .entry(var e) = reply else { throw RemoteError(.failed, "unexpected reply") }
        e.name = Array((parts.last ?? "").utf8)
        guard let r = validate(e, folder: Array(parts.dropLast())) else {
            throw RemoteError(.refused, "not shown by Fernwerk's policy")
        }
        return r
    }

    func validateListing(_ entries: [WorkerEntry], folder: [String]) -> ListResult {
        var hidden = 0
        var valid: [RemoteEntry] = []
        let temporaryNames = temporaryNames(in: folder)
        for e in entries {
            guard let r = validate(e, folder: folder), !temporaryNames.contains(r.name) else {
                hidden += 1
                continue
            }
            valid.append(r)
        }
        // Swift compares strings by canonical equivalence, so NFC and NFD
        // spellings of one name are equal here: count removed entries.
        let colliding = NamePolicy.collidingNames(valid.map(\.name))
        let before = valid.count
        if !colliding.isEmpty { valid.removeAll { colliding.contains($0.name) } }
        let removed = before - valid.count
        if hidden > 0 || removed > 0 {
            log.notice("\(self.mount.name, privacy: .public): \(hidden) entries hidden, \(removed) colliding names")
        }
        return ListResult(entries: valid, hidden: hidden, colliding: removed)
    }

    /// Plan 9.3 and 9.4: names, types, symlink targets.
    func validate(_ e: WorkerEntry, folder: [String]) -> RemoteEntry? {
        let kind: RemoteEntry.Kind
        switch e.type {
        case .file: kind = .file
        case .directory: kind = .directory
        case .symlink: kind = .symlink
        case .other: return nil
        }
        // What the extension and the database store as Int64 (audit A2).
        guard e.size <= UInt64(Int64.max), e.mtime <= UInt64(UInt32.max) else { return nil }
        let name: String
        if e.name.isEmpty && folder.isEmpty {
            name = ""  // the mount root itself
        } else {
            guard case .success(let n) = NamePolicy.check(e.name, isDirectory: kind == .directory) else { return nil }
            name = n
        }
        var link: String?
        if kind == .symlink {
            guard let raw = e.linkTarget, !raw.contains(0), let text = String(validating: raw, as: UTF8.self),
                let root, let local = SymlinkPolicy.localTarget(text, linkParent: folder, root: root)
            else { return nil }
            link = local
        }
        return RemoteEntry(name: name, kind: kind, size: e.size, mtime: e.mtime, mode: e.mode & 0o7777, linkTarget: link)
    }

    // MARK: Connection

    private func call(
        descriptor: Int32? = nil, interim: @escaping @Sendable (WorkerReply) -> Void = { _ in },
        _ make: (String) -> WorkerRequest
    ) async throws(RemoteError) -> WorkerReply {
        var reply: WorkerReply?
        // A worker that died unnoticed: the request never reached it, so it
        // is repeated once on a new connection. Nothing else is repeated.
        inFlight += 1
        defer { inFlight -= 1 }
        let isTransfer = descriptor != nil
        if isTransfer { try await takeTransferSlot() }
        defer { if isTransfer { releaseTransferSlot() } }
        for attempt in 1 ... 2 {
            let c = try await connected()
            // Cancelled while the mount was connecting: the request must not
            // start now (audit B2).
            if Task.isCancelled { throw RemoteError(.cancelled) }
            guard let root else { throw RemoteError(.serverUnreachable) }
            lastUse = .now
            do {
                reply = try await c.call(make(root), descriptor: descriptor, interim: interim)
                break
            } catch is WorkerConnection.NotSent {
                if attempt == 2 { throw RemoteError(.serverUnreachable, "worker unreachable") }
            } catch let f as WorkerFailure {
                throw RemoteError.from(f)
            } catch {
                throw RemoteError(.cancelled)
            }
        }
        guard let reply else { throw RemoteError(.serverUnreachable) }
        lastUse = .now
        if case .failure(let f) = reply { throw RemoteError.from(f) }
        return reply
    }

    /// Waits while `maxTransfers` transfers are with the worker. The wait has
    /// no time limit, as the running ones have theirs, but it can be cancelled.
    private func takeTransferSlot() async throws(RemoteError) {
        if activeTransfers < WorkerProtocol.maxTransfers {
            activeTransfers += 1
            return
        }
        lastTransferWaiter += 1
        let id = lastTransferWaiter
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                transferWaiters.append((id: id, continuation: c))
            }
        } onCancel: {
            Task { await self.dropTransferWaiter(id) }
        }
        guard granted else { throw RemoteError(.cancelled) }
    }

    /// The slot goes to the next one waiting, in order.
    private func releaseTransferSlot() {
        if transferWaiters.isEmpty {
            activeTransfers -= 1
        } else {
            transferWaiters.removeFirst().continuation.resume(returning: true)
        }
    }

    private func dropTransferWaiter(_ id: Int) {
        guard let i = transferWaiters.firstIndex(where: { $0.id == id }) else { return }
        transferWaiters.remove(at: i).continuation.resume(returning: false)
    }

    var waitingTransfers: Int { transferWaiters.count }

    private func connected() async throws(RemoteError) -> WorkerConnection {
        // A closed session belongs to a mount that was removed or changed.
        guard !closed else { throw RemoteError(.cancelled) }
        if let connection, !connection.isEnded { return connection }
        connection = nil
        if let connecting {
            do { return try await connecting.value } catch { throw Self.remote(error) }
        }
        let task = Task { try await self.connectWithBackoff() }
        connecting = task
        defer { connecting = nil }
        do {
            let c = try await task.value
            return c
        } catch {
            throw Self.remote(error)
        }
    }

    private static func remote(_ error: Error) -> RemoteError {
        if let r = error as? RemoteError { return r }
        if let f = error as? WorkerFailure { return RemoteError.from(f) }
        return RemoteError(.serverUnreachable, "\(error)")
    }

    private func connectWithBackoff() async throws -> WorkerConnection {
        setState(.connecting)
        // The ssh config may have changed since the last reload: connect only
        // where the activation said, and without a proxy (audit B3, B10).
        if let probe = environment.sshConfig, let expectedTarget {
            guard let output = probe(mount.host) else {
                let e = RemoteError(.serverUnreachable, L("ssh -G failed for this alias."))
                lastError = e
                setState(.failed)
                throw e
            }
            let effective = SSHEffectiveConfig(sshGOutput: output)
            if effective.target != expectedTarget || effective.usesProxy {
                let e = RemoteError(.pendingReload, L("The ssh target changed since activation."))
                lastError = e
                setState(.failed)
                log.error("\(self.mount.name, privacy: .public): ssh target changed, not connecting")
                throw e
            }
        }
        var attempt = 0
        while true {
            do {
                let c = try await connectOnce()
                setState(.connected)
                lastError = nil
                return c
            } catch let f as WorkerFailure {
                lastStderr = []
                // Authentication problems do not get better by retrying.
                if f.code == .notAuthenticated || attempt >= environment.backoff.count {
                    let e = RemoteError.from(f)
                    lastError = e
                    setState(.failed)
                    throw e
                }
                try await Task.sleep(for: environment.backoff[attempt])
                attempt += 1
            }
        }
    }

    private func connectOnce() async throws -> WorkerConnection {
        let name = mount.name
        let (c, login) = try await WorkerConnection.start(
            worker: environment.worker, transport: environment.transport(mount), timeouts: environment.timeouts
        ) { [weak self] reason in
            Task { await self?.connectionEnded(reason) }
        }
        let resolved: String
        do {
            resolved = try PathPolicy.validateRoot(mount.path ?? login)
        } catch {
            c.terminate()
            throw WorkerFailure(.refused, "login directory is not a usable path")
        }
        // Closed while connecting: nobody would ever end this connection
        // (audit B6).
        guard !closed else {
            c.terminate()
            throw RemoteError(.cancelled)
        }
        root = resolved
        connection = c
        log.info("\(name, privacy: .public): connected")
        startIdleTimer()
        await cleanTemporary(c)
        return c
    }

    private func connectionEnded(_ reason: WorkerFailure) {
        lastStderr = connection?.stderrTail ?? lastStderr
        connection = nil
        idleTask?.cancel()
        if state == .connected {
            log.notice("\(self.mount.name, privacy: .public): session ended (\(reason.code.rawValue))")
            setState(.idle)
        }
    }

    private func startIdleTimer() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self else { return }
                if await self.idleExpired() { return }
            }
        }
    }

    private func idleExpired() -> Bool {
        guard let connection else { return true }
        // A running request, such as a long transfer, is use (audit B7).
        if inFlight > 0 { lastUse = .now }
        if ContinuousClock.now - lastUse > environment.idleTimeout {
            log.info("\(self.mount.name, privacy: .public): idle, closing")
            connection.terminate(WorkerFailure(.connectionLost, "idle"))
            self.connection = nil
            setState(.idle)
            return true
        }
        return false
    }

    private func setState(_ s: State) {
        guard state != s else { return }
        state = s
        onStateChange?(mount.name, s)
    }

    // MARK: Temporary files (plan 7.6)

    private func temporaryNames(in folder: [String]) -> Set<String> {
        guard let root, !temporary.isEmpty else { return [] }
        let prefix = PathPolicy.join(root: root, folder)
        var out: Set<String> = []
        for path in temporary.keys where (path as NSString).deletingLastPathComponent == prefix {
            out.insert((path as NSString).lastPathComponent)
        }
        return out
    }

    func recordTemporary(_ path: String, uid: UInt32?) {
        guard temporary.count < WorkerProtocol.maxTemporaryPaths else { return }
        temporary[path] = uid
        saveTemporary()
    }

    func forgetTemporary(_ path: String) {
        temporary[path] = nil
        saveTemporary()
    }

    private func cleanTemporary(_ c: WorkerConnection) async {
        var owned: [String: UInt32] = [:]
        for (p, uid) in temporary { if let uid { owned[p] = uid } }
        guard !owned.isEmpty else { return }
        _ = try? await c.call(.cleanTemporary(paths: owned)) { [weak self] r in
            if case .temporaryRemoved(let p) = r { Task { await self?.forgetTemporary(p) } }
        }
    }

    private var temporaryFile: URL {
        environment.stateDirectory.appendingPathComponent("\(mount.name).temporary.json")
    }

    private func saveTemporary() {
        let list = temporary.map { TemporaryRecord(path: $0.key, uid: $0.value) }
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? FileManager.default.createDirectory(
            at: environment.stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? data.write(to: temporaryFile, options: .atomic)
    }

    static func loadTemporary(_ dir: URL, _ name: String) -> [String: UInt32?] {
        let url = dir.appendingPathComponent("\(name).temporary.json")
        guard let data = try? Data(contentsOf: url), data.count < 1 << 20,
            let list = try? JSONDecoder().decode([TemporaryRecord].self, from: data)
        else { return [:] }
        var out: [String: UInt32?] = [:]
        for r in list.prefix(WorkerProtocol.maxTemporaryPaths) { out[r.path] = r.uid }
        return out
    }
}

struct TemporaryRecord: Codable {
    var path: String
    var uid: UInt32?
}

final class EntryCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [WorkerEntry] = []
    func add(_ e: [WorkerEntry]) { lock.withLock { list.append(contentsOf: e) } }
    var entries: [WorkerEntry] { lock.withLock { list } }
}
