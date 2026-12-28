import FernwerkCore
import Foundation

/// What carries the SFTP bytes: `/usr/bin/ssh … sftp` in the daemon,
/// `/usr/libexec/sftp-server` in tests.
public struct TransportCommand: Sendable {
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]

    public init(executable: String, arguments: [String], environment: [String: String]) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
    }
}

/// One running ssh process and the worker attached to it (plan 4.2).
/// fernwerkd never holds the SFTP pipes: they go from ssh straight to the
/// worker. It keeps ssh's stderr and the control socket.
///
/// Every reply from the worker is checked against the request it answers
/// (kind, interim replies allowed for it); anything else ends the session.
public final class WorkerConnection: @unchecked Sendable {
    public struct Timeouts: Sendable {
        /// Without any frame from the worker for this long, a request ends
        /// the session. Above the worker's own SFTP timeouts (30 s, 60 s).
        public var metadata: Duration = .seconds(45)
        public var transfer: Duration = .seconds(90)
        public var connect: Duration = .seconds(130)
        public init() {}
    }

    private struct Pending {
        let request: WorkerRequest
        let continuation: CheckedContinuation<WorkerReply, Error>
        let interim: @Sendable (WorkerReply) -> Void
        var lastFrame: ContinuousClock.Instant
        var listed = 0
        var progress: (done: UInt64, total: UInt64)?
        var lastForwarded: ContinuousClock.Instant?
        var temporaryEvents = 0
        var removedPaths: Set<String> = []
    }

    let socket: FrameSocket
    let timeouts: Timeouts
    public let transportPID: pid_t
    public let workerPID: pid_t
    private let lock = NSLock()
    private var pending: [UInt32: Pending] = [:]
    private var nextID: UInt32 = 1
    private var ended: WorkerFailure?
    private var stderrLines: [SSHStderr.Line] = []
    private var ready = false
    private var exits: [DispatchSourceProcess] = []
    private var watchdog: DispatchSourceTimer?
    private var onEnd: (@Sendable (WorkerFailure) -> Void)?

    private init(socket: FrameSocket, timeouts: Timeouts, transportPID: pid_t, workerPID: pid_t) {
        self.socket = socket
        self.timeouts = timeouts
        self.transportPID = transportPID
        self.workerPID = workerPID
    }

    /// Starts transport and worker and waits for the worker's `ready`.
    public static func start(
        worker: String, transport: TransportCommand, timeouts: Timeouts = Timeouts(),
        onEnd: @escaping @Sendable (WorkerFailure) -> Void = { _ in }
    ) async throws -> (WorkerConnection, loginDirectory: String) {
        let toTransport = try Spawn.pipe()
        let fromTransport = try Spawn.pipe()
        let errors = try Spawn.pipe()
        let devNull = open("/dev/null", O_RDWR | O_CLOEXEC)
        let (mine, theirs) = try FrameSocket.pair()
        defer {
            for fd in [toTransport.read, toTransport.write, fromTransport.read, fromTransport.write, errors.write, devNull] {
                close(fd)
            }
        }
        let transportPID = try Spawn.run(
            transport.executable, arguments: transport.arguments, environment: transport.environment,
            descriptors: [0: toTransport.read, 1: fromTransport.write, 2: errors.write])
        let workerPID: pid_t
        do {
            workerPID = try Spawn.run(
                worker, arguments: [], environment: [:],
                descriptors: [0: devNull, 1: devNull, 2: devNull, 3: fromTransport.read, 4: toTransport.write, 5: theirs.fd])
        } catch {
            kill(transportPID, SIGKILL)
            _ = waitpid(transportPID, nil, 0)
            close(errors.read)
            throw error
        }
        withExtendedLifetime(theirs) {}
        let c = WorkerConnection(socket: mine, timeouts: timeouts, transportPID: transportPID, workerPID: workerPID)
        c.onEnd = onEnd
        c.watchExits()
        c.readErrors(errors.read)
        let ready = try await c.awaitReady()
        c.startReceiving()
        c.startWatchdog()
        return (c, ready)
    }

    /// The last 20 lines ssh wrote to stderr.
    public var stderrTail: [SSHStderr.Line] { lock.withLock { stderrLines } }

    public var isEnded: Bool { lock.withLock { ended != nil } }

    /// Sends a request and waits for its final reply. `interim` receives
    /// progress, temporary-file events and listing parts. The descriptor is
    /// not closed here.
    public func call(
        _ request: WorkerRequest, descriptor: Int32? = nil, interim: @escaping @Sendable (WorkerReply) -> Void = { _ in }
    ) async throws -> WorkerReply {
        try Task.checkCancellation()
        let (id, frame): (UInt32, [UInt8]) = try lock.withLock {
            if let ended { throw ended }
            let id = nextID
            nextID &+= 1
            if nextID == 0 { nextID = 1 }
            return (id, request.encode(id: id))
        }
        // Refused before sending: a frame that does not fit is no fault of the
        // worker and must not end the session with all its other requests.
        guard frame.count <= WorkerProtocol.maxFrame else { throw WorkerFailure(.refused, "too many items or too long paths") }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let failed: WorkerFailure? = lock.withLock {
                    if let ended { return ended }
                    pending[id] = Pending(
                        request: request, continuation: continuation, interim: interim, lastFrame: .now)
                    return nil
                }
                if let failed { return continuation.resume(throwing: failed) }
                do { try socket.send(frame, descriptor: descriptor) } catch {
                    // This request never left: the caller may connect again
                    // and repeat it. The others were sent and fail in end().
                    let mine = lock.withLock { pending.removeValue(forKey: id) }
                    end(WorkerFailure(.connectionLost, "worker unreachable"))
                    if let mine { mine.continuation.resume(throwing: NotSent()) }
                    return
                }
                // Cancelled before the request left: the worker dropped that
                // cancel as it did not know the request yet (audit B2).
                if Task.isCancelled { try? socket.send(WorkerRequest.cancel(target: id).encode(id: 0)) }
            }
        } onCancel: {
            try? self.socket.send(WorkerRequest.cancel(target: id).encode(id: 0))
        }
    }

    /// The request could not be handed to the worker (it had already gone).
    public struct NotSent: Error {}

    /// Ends the session: both processes are killed, pending requests fail.
    public func terminate(_ reason: WorkerFailure = WorkerFailure(.connectionLost, "closed")) {
        end(reason)
    }

    // MARK: Internals

    private func awaitReady() async throws -> String {
        let socket = self.socket
        let limit = timeouts.connect
        let result: Result<String, WorkerFailure> = await withCheckedContinuation { continuation in
            let once = Once()
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.schedule(deadline: .now() + .milliseconds(Int(limit.components.seconds * 1000)))
            timer.setEventHandler {
                if once.take() { continuation.resume(returning: .failure(WorkerFailure(.timeout, "connect timed out"))) }
            }
            timer.resume()
            Thread.detachNewThread {
                let outcome: Result<String, WorkerFailure>
                do {
                    guard let message = try socket.receive() else {
                        throw WorkerFailure(.connectionLost, "worker ended before the session started")
                    }
                    if let d = message.descriptor { close(d) }
                    let (id, reply) = try WorkerReply.decode(message.frame)
                    guard id == 0 else { throw ProtocolViolation("unexpected reply \(id)") }
                    switch reply {
                    case .ready(let dir): outcome = .success(dir)
                    case .failure(let f): outcome = .failure(f)
                    default: throw ProtocolViolation("expected ready")
                    }
                } catch let f as WorkerFailure {
                    outcome = .failure(f)
                } catch {
                    outcome = .failure(WorkerFailure(.protocolViolation, "\(error)"))
                }
                timer.cancel()
                if once.take() { continuation.resume(returning: outcome) }
            }
        }
        switch result {
        case .success(let dir):
            lock.withLock { ready = true }
            return dir
        case .failure(let f):
            let classified = classify(f)
            end(classified)
            throw classified
        }
    }

    /// An ssh failure before the session is usually an authentication or
    /// host key problem: the reason is on ssh's stderr.
    private func classify(_ f: WorkerFailure) -> WorkerFailure {
        // Give the stderr reader a moment to collect ssh's last words.
        usleep(100_000)
        let lines = stderrTail
        if let line = lines.last(where: \.isAuthenticationProblem) {
            return WorkerFailure(.notAuthenticated, line.text)
        }
        if f.code == .connectionLost, let line = lines.last(where: \.isLocalClientLine) {
            return WorkerFailure(.connectionLost, line.text)
        }
        return f
    }

    private func startReceiving() {
        let t = Thread { [self] in
            while true {
                let message: (frame: [UInt8], descriptor: Int32?)?
                do { message = try socket.receive() } catch {
                    return end(WorkerFailure(.protocolViolation, "\(error)"))
                }
                guard let message else { return end(classify(WorkerFailure(.connectionLost, "worker ended"))) }
                if let d = message.descriptor {
                    // The worker never sends descriptors.
                    close(d)
                    return end(WorkerFailure(.protocolViolation, "descriptor from worker"))
                }
                do {
                    let (id, reply) = try WorkerReply.decode(message.frame)
                    try deliver(id, reply)
                } catch {
                    return end(WorkerFailure(.protocolViolation, "\(error)"))
                }
            }
        }
        t.start()
    }

    private func deliver(_ id: UInt32, _ reply: WorkerReply) throws {
        let (entry, finished): (Pending?, Bool) = try lock.withLock {
            guard var p = pending[id] else { throw ProtocolViolation("reply to unknown request \(id)") }
            guard Self.allowed(reply, for: p.request) else { throw ProtocolViolation("unexpected reply") }
            // Only an interim reply that moves on keeps a request alive, so a
            // worker cannot hold one open with empty frames (audit A11).
            var movesOn = true
            var forward = true
            switch reply {
            case .progress(let done, let total):
                guard done <= total, total <= UInt64(Int64.max) else { throw ProtocolViolation("progress out of range") }
                if let last = p.progress {
                    guard total == last.total, done >= last.done else { throw ProtocolViolation("progress went back") }
                    movesOn = done > last.done
                }
                p.progress = (done, total)
                // At most ten updates a second go on to XPC (audit B11).
                let now = ContinuousClock.now
                if done != total, let last = p.lastForwarded, now - last < .milliseconds(100) {
                    forward = false
                } else {
                    p.lastForwarded = now
                }
            case .entries(let list, let last):
                guard last || !list.isEmpty else { throw ProtocolViolation("empty listing frame") }
                p.listed += list.count
                guard p.listed <= 100_000 else { throw ProtocolViolation("listing above 100000 entries") }
            case .temporaryCreated, .temporaryOwner, .temporaryRemoved:
                p.temporaryEvents += 1
                switch (p.request, reply) {
                case (.upload, _):
                    // An upload makes a few temporary files.
                    guard p.temporaryEvents <= 64 else { throw ProtocolViolation("too many temporary file events") }
                case (.cleanTemporary(let paths), .temporaryRemoved(let path)):
                    // Only the files asked for, each once at most (review of D27).
                    guard paths[path] != nil, p.removedPaths.insert(path).inserted else {
                        throw ProtocolViolation("unexpected temporary file removed")
                    }
                default: break
                }
            default: break
            }
            if movesOn { p.lastFrame = .now }
            if reply.isInterim {
                pending[id] = p
                return (forward ? p : nil, false)
            }
            pending[id] = nil
            return (p, true)
        }
        guard let entry else { return }
        if finished {
            entry.continuation.resume(returning: reply)
        } else {
            entry.interim(reply)
        }
    }

    /// Which replies a request may receive.
    static func allowed(_ reply: WorkerReply, for request: WorkerRequest) -> Bool {
        if case .failure = reply { return true }
        switch (request, reply) {
        case (.list, .entries): return true
        case (.lstat, .entry), (.mkdir, .entry), (.rename, .entry): return true
        case (.download, .entry), (.download, .progress): return true
        case (.readRange, .entry), (.readRange, .progress): return true
        case (.upload, .entry), (.upload, .progress), (.upload, .temporaryCreated), (.upload, .temporaryOwner),
            (.upload, .temporaryRemoved):
            return true
        case (.realpath, .text): return true
        case (.remove, .done): return true
        case (.removeTree, .count), (.removeTree, .progress): return true
        case (.cleanTemporary, .temporaryRemoved), (.cleanTemporary, .done): return true
        default: return false
        }
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ContinuousClock.now
            let stalled = lock.withLock {
                pending.values.contains { p in
                    now - p.lastFrame > (p.request.carriesDescriptor ? timeouts.transfer : timeouts.metadata)
                }
            }
            if stalled { end(WorkerFailure(.timeout, "worker did not answer")) }
        }
        timer.resume()
        lock.withLock { watchdog = timer }
    }

    private func watchExits() {
        for pid in [transportPID, workerPID] {
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
            source.setEventHandler { [weak self] in
                guard let self else { return }
                var status: Int32 = 0
                _ = waitpid(pid, &status, WNOHANG)
                let who = pid == workerPID ? "worker" : "ssh"
                end(classify(WorkerFailure(.connectionLost, "\(who) ended")))
            }
            source.resume()
            exits.append(source)
        }
    }

    private func readErrors(_ fd: Int32) {
        Thread.detachNewThread { [weak self] in
            var partial: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                for b in buffer.prefix(n) {
                    if b == 0x0A {
                        self?.addErrorLine(partial)
                        partial.removeAll(keepingCapacity: true)
                    } else if partial.count < 1000 {
                        partial.append(b)
                    }
                }
            }
            if !partial.isEmpty { self?.addErrorLine(partial) }
            close(fd)
        }
    }

    private func addErrorLine(_ bytes: [UInt8]) {
        let line = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        lock.withLock {
            stderrLines.append(SSHStderr.Line(line, duringSession: ready))
            if stderrLines.count > 20 { stderrLines.removeFirst(stderrLines.count - 20) }
        }
    }

    private func end(_ reason: WorkerFailure) {
        let (waiting, callback): ([Pending], (@Sendable (WorkerFailure) -> Void)?) = lock.withLock {
            guard ended == nil else { return ([], nil) }
            ended = reason
            let all = Array(pending.values)
            pending.removeAll()
            watchdog?.cancel()
            return (all, onEnd)
        }
        guard let callback else { return }
        socket.shutdown()
        for pid in [workerPID, transportPID] { kill(pid, SIGTERM) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [transportPID, workerPID] in
            for pid in [workerPID, transportPID] where waitpid(pid, nil, WNOHANG) == 0 {
                kill(pid, SIGKILL)
                _ = waitpid(pid, nil, 0)
            }
        }
        for p in waiting { p.continuation.resume(throwing: reason) }
        callback(reason)
    }
}

/// Resumes a continuation exactly once from either of two racing paths.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}
