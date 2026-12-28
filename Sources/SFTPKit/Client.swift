import Foundation

public struct ClientConfiguration: Sendable {
    /// Largest packet accepted from the server (plan 7.3).
    public var maxPacket = 256 * 1024 + 1024
    public var maxInFlight = 64
    /// Data requests may not take the last slots, so metadata never waits
    /// behind a multi-GB transfer (plan 7.4).
    public var maxDataInFlight = 56
    public var metadataTimeout: Duration = .seconds(30)
    public var dataTimeout: Duration = .seconds(60)
    /// The server answers fsync only when a whole upload is on its disk.
    /// Below the daemon's 90 s without a frame for a transfer.
    public var fsyncTimeout: Duration = .seconds(75)
    public var connectTimeout: Duration = .seconds(120)
    public var maxEntriesPerFolder = 100_000
    /// Requests in flight per transfer; `maxDataInFlight` caps all
    /// transfers of a mount together. 48 × 255 KiB keeps a link with 50 ms
    /// round trips busy at about 240 MB/s; 16 fell 25 % short of the sftp
    /// CLI on the test link (D21).
    public var transferWindow = 48
    public var maxTransfers = 4
    public var maxRecursiveDeleteEntries = 10_000
    /// Watchdog period; tests shorten it together with the timeouts.
    public var watchdogInterval: Duration = .milliseconds(250)

    public init() {}
}

/// An SFTP v3 session over one transport: a request-ID table, one reader
/// task, pipelined requests and a watchdog. Any protocol violation, timeout
/// or end of stream ends the session for good (plan 7.2, 7.3); the owner
/// starts a new one.
public actor SFTPClient {
    private let transport: any ByteTransport
    public let configuration: ClientConfiguration
    private var framer: PacketFramer
    private var nextID: UInt32 = 1
    private var pending: [UInt32: Pending] = [:]
    private var versionWaiter: (continuation: CheckedContinuation<ServerInfo, Error>, deadline: ContinuousClock.Instant)?
    private(set) var failure: SFTPError?
    private var inFlight = 0
    private var dataInFlight = 0
    private var metadataWaiters: [CheckedContinuation<Void, Never>] = []
    private var dataWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeTransfers = 0
    private var transferWaiters: [CheckedContinuation<Void, Never>] = []
    private var readerTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    public private(set) var server: ServerInfo?

    private struct Pending {
        let continuation: CheckedContinuation<Reply, Error>
        let expected: UInt8?
        let deadline: ContinuousClock.Instant
        let isData: Bool
        let maxData: Int?
    }

    public init(transport: any ByteTransport, configuration: ClientConfiguration = ClientConfiguration()) {
        self.transport = transport
        self.configuration = configuration
        self.framer = PacketFramer(maxPacket: configuration.maxPacket)
    }

    // MARK: Session

    /// INIT/VERSION, then the server's limits if it announces them.
    public func connect() async throws -> ServerInfo {
        precondition(readerTask == nil, "connect() called twice")
        readerTask = Task { await self.runReader() }
        watchdogTask = Task { await self.runWatchdog() }
        var w = WireWriter()
        w.u8(PacketType.initialize)
        w.u32(3)
        let deadline = ContinuousClock.now + configuration.connectTimeout
        var info = try await withCheckedThrowingContinuation { (c: CheckedContinuation<ServerInfo, Error>) in
            versionWaiter = (c, deadline)
            transport.send(Self.frame(w.bytes))
        }
        if info.supports(ServerInfo.limits) {
            let reply = try await extended(ServerInfo.limits, expectReply: true) { _ in }
            var r = WireReader(reply)
            _ = try r.u64()  // max packet length: ours is fixed
            let maxRead = try r.u64()
            let maxWrite = try r.u64()
            let maxHandles = try r.u64()
            info.maxReadLength = Self.clampLength(maxRead)
            info.maxWriteLength = Self.clampLength(maxWrite)
            if maxHandles > 0 { info.maxOpenHandles = Int(min(maxHandles, 16)) }
        }
        server = info
        return info
    }

    /// Server limits are clamped to [4 KiB, 256 KiB] (plan 7.3); 0 means
    /// "not stated".
    static func clampLength(_ v: UInt64) -> Int {
        v == 0 ? 32 * 1024 : Int(min(max(v, 4 * 1024), 256 * 1024))
    }

    public func close() {
        fail(.connectionLost)
    }

    /// Tests: behave as if the server had not announced `name`.
    func dropExtensionForTesting(_ name: String) {
        server?.extensions[name] = nil
    }

    public var isClosed: Bool { failure != nil }

    static func frame(_ body: [UInt8]) -> Data {
        var w = WireWriter()
        w.u32(UInt32(body.count))
        w.raw(body)
        return Data(w.bytes)
    }

    private func runReader() async {
        while failure == nil {
            let data: Data
            do { data = try await transport.read(maxLength: 256 * 1024) } catch {
                fail(.connectionLost)
                return
            }
            if data.isEmpty {
                fail(.connectionLost)
                return
            }
            framer.append(data)
            do {
                while failure == nil, let packet = try framer.next() { try dispatch(packet) }
            } catch {
                fail(error)
                return
            }
        }
    }

    private func runWatchdog() async {
        while failure == nil {
            try? await Task.sleep(for: configuration.watchdogInterval)
            let now = ContinuousClock.now
            if let v = versionWaiter, v.deadline < now {
                fail(.timeout)
                return
            }
            if pending.values.contains(where: { $0.deadline < now }) {
                fail(.timeout)
                return
            }
        }
    }

    private func dispatch(_ packet: [UInt8]) throws(SFTPError) {
        let type = packet[0]
        if type == PacketType.version {
            guard let waiter = versionWaiter else { throw .protocolViolation("unexpected VERSION") }
            let info = try Self.decodeVersion(packet)
            versionWaiter = nil
            waiter.continuation.resume(returning: info)
            return
        }
        guard versionWaiter == nil else { throw .protocolViolation("packet before VERSION") }
        var r = WireReader(packet, offset: 1)
        let id = try r.u32()
        guard let p = pending[id] else { throw .protocolViolation("reply to unknown request \(id)") }
        guard type == PacketType.status || type == p.expected else {
            throw .protocolViolation("reply type \(type) to request \(id)")
        }
        let reply = try Reply.decode(type: type, &r)
        if case .data(let bytes) = reply, let max = p.maxData, bytes.count > max {
            throw .protocolViolation("DATA of \(bytes.count) bytes for a read of \(max)")
        }
        pending[id] = nil
        releaseSlot(isData: p.isData)
        p.continuation.resume(returning: reply)
    }

    static func decodeVersion(_ packet: [UInt8]) throws(SFTPError) -> ServerInfo {
        var r = WireReader(packet, offset: 1)
        let version = try r.u32()
        guard version == 3 else { throw .protocolViolation("server speaks SFTP version \(version)") }
        var extensions: [String: String] = [:]
        while !r.isAtEnd {
            guard extensions.count < 64 else { throw .protocolViolation("too many extensions") }
            let name = String(decoding: try r.string(max: 256), as: UTF8.self)
            let data = String(decoding: try r.string(max: 4096), as: UTF8.self)
            extensions[name] = data
        }
        return ServerInfo(
            version: version, extensions: extensions, maxReadLength: 32 * 1024, maxWriteLength: 32 * 1024,
            maxOpenHandles: 16)
    }

    /// Ends the session: every waiting request fails with `error`.
    private func fail(_ error: SFTPError) {
        guard failure == nil else { return }
        failure = error
        let waiting = pending.values
        pending.removeAll()
        for p in waiting { p.continuation.resume(throwing: error) }
        if let v = versionWaiter {
            versionWaiter = nil
            v.continuation.resume(throwing: error)
        }
        for w in metadataWaiters + dataWaiters + transferWaiters { w.resume() }
        metadataWaiters.removeAll()
        dataWaiters.removeAll()
        transferWaiters.removeAll()
        transport.close()
        watchdogTask?.cancel()
    }

    // MARK: Requests

    private func canTake(isData: Bool) -> Bool {
        inFlight < configuration.maxInFlight && (!isData || dataInFlight < configuration.maxDataInFlight)
    }

    private func acquireSlot(isData: Bool) async throws(SFTPError) {
        while failure == nil, !canTake(isData: isData) {
            await withCheckedContinuation { c in
                if isData { dataWaiters.append(c) } else { metadataWaiters.append(c) }
            }
        }
        if let failure { throw failure }
        inFlight += 1
        if isData { dataInFlight += 1 }
    }

    private func releaseSlot(isData: Bool) {
        inFlight -= 1
        if isData { dataInFlight -= 1 }
        // Metadata first (plan 7.4).
        if !metadataWaiters.isEmpty {
            metadataWaiters.removeFirst().resume()
        } else if !dataWaiters.isEmpty, canTake(isData: true) {
            dataWaiters.removeFirst().resume()
        }
    }

    func request(
        _ type: UInt8, expect: UInt8?, isData: Bool = false, maxData: Int? = nil, timeout: Duration? = nil,
        _ payload: (inout WireWriter) -> Void
    ) async throws -> Reply {
        try await acquireSlot(isData: isData)
        let id = nextID
        nextID = nextID == UInt32.max ? 1 : nextID + 1
        var w = WireWriter()
        w.u8(type)
        w.u32(id)
        payload(&w)
        let timeout = timeout ?? (isData ? configuration.dataTimeout : configuration.metadataTimeout)
        let entry = (deadline: ContinuousClock.now + timeout, isData: isData, maxData: maxData, expected: expect)
        let packet = Self.frame(w.bytes)
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<Reply, Error>) in
            if let failure {
                c.resume(throwing: failure)
                return
            }
            pending[id] = Pending(
                continuation: c, expected: entry.expected, deadline: entry.deadline, isData: entry.isData,
                maxData: entry.maxData)
            transport.send(packet)
        }
    }

    /// Runs `body` while holding one of the `maxTransfers` transfer slots.
    func withTransferSlot<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        while failure == nil, activeTransfers >= configuration.maxTransfers {
            await withCheckedContinuation { transferWaiters.append($0) }
        }
        if let failure { throw failure }
        activeTransfers += 1
        defer {
            activeTransfers -= 1
            if !transferWaiters.isEmpty { transferWaiters.removeFirst().resume() }
        }
        return try await body()
    }

    func extended(
        _ name: String, expectReply: Bool, timeout: Duration? = nil, _ payload: (inout WireWriter) -> Void
    ) async throws -> [UInt8] {
        let expected = expectReply ? PacketType.extendedReply : nil
        let reply = try await request(PacketType.extended, expect: expected, timeout: timeout) { w in
            w.string(name)
            payload(&w)
        }
        switch reply {
        case .extendedReply(let bytes): return bytes
        case .status(let code, let message):
            try Self.check(code: code, message: message)
            return []
        default: throw SFTPError.protocolViolation("unexpected reply to \(name)")
        }
    }

    static func check(code: UInt32, message: String) throws(SFTPError) {
        switch code {
        case StatusCode.ok: return
        case StatusCode.noSuchFile: throw .noSuchFile(message)
        case StatusCode.permissionDenied: throw .permissionDenied(message)
        case StatusCode.opUnsupported: throw .unsupported(message)
        default: throw .failure(message)
        }
    }

    static func expectOK(_ reply: Reply) throws(SFTPError) {
        guard case .status(let code, let message) = reply else { throw .protocolViolation("expected STATUS") }
        try check(code: code, message: message)
    }
}
