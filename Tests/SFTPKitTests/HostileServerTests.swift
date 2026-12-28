import Foundation
import Testing

@testable import SFTPKit

/// A server under the test's control, over a pair of pipes: it sends what
/// the test tells it to, including replies a real server would never send.
final class ScriptedServer: @unchecked Sendable {
    let client: SFTPClient
    private let transport: FileDescriptorTransport
    private var framer = PacketFramer(maxPacket: 1 << 20)

    init(configuration: ClientConfiguration = ClientConfiguration()) {
        var toServer: [Int32] = [0, 0]
        var toClient: [Int32] = [0, 0]
        pipe(&toServer)
        pipe(&toClient)
        transport = FileDescriptorTransport(readFD: toServer[0], writeFD: toClient[1])
        client = SFTPClient(
            transport: FileDescriptorTransport(readFD: toClient[0], writeFD: toServer[1]), configuration: configuration)
    }

    /// The next packet the client sent (type byte first).
    func receive() async throws -> [UInt8] {
        while true {
            if let p = try framer.next() { return p }
            let data = try await transport.read(maxLength: 65536)
            guard !data.isEmpty else { throw SFTPError.connectionLost }
            framer.append(data)
        }
    }

    /// Request ID of a received packet.
    static func id(_ packet: [UInt8]) -> UInt32 {
        packet[1 ..< 5].reduce(0) { $0 << 8 | UInt32($1) }
    }

    func send(_ type: UInt8, _ body: (inout WireWriter) -> Void) {
        var w = WireWriter()
        w.u8(type)
        body(&w)
        transport.send(SFTPClient.frame(w.bytes))
    }

    func sendRaw(_ bytes: [UInt8]) { transport.send(Data(bytes)) }

    func sendVersion(extensions: [(String, String)] = []) {
        send(PacketType.version) { w in
            w.u32(3)
            for (n, d) in extensions {
                w.string(n)
                w.string(d)
            }
        }
    }

    func sendStatus(id: UInt32, code: UInt32 = 0) {
        send(PacketType.status) { w in
            w.u32(id)
            w.u32(code)
            w.string("")
            w.string("")
        }
    }

    func sendAttrs(id: UInt32, _ a: Attributes) {
        send(PacketType.attrs) { w in
            w.u32(id)
            a.encode(&w)
        }
    }

    /// Connects the client: answers INIT with VERSION.
    func handshake(extensions: [(String, String)] = []) async throws -> ServerInfo {
        async let info = client.connect()
        let initPacket = try await receive()
        #expect(initPacket == [PacketType.initialize, 0, 0, 0, 3])
        sendVersion(extensions: extensions)
        return try await info
    }

    func closeConnection() { transport.close() }
}

@Suite struct HostileServerTests {
    static func fast() -> ClientConfiguration {
        var c = ClientConfiguration()
        c.metadataTimeout = .milliseconds(300)
        c.dataTimeout = .milliseconds(300)
        c.connectTimeout = .milliseconds(300)
        c.watchdogInterval = .milliseconds(20)
        return c
    }

    @Test func handshakeAndLimits() async throws {
        let s = ScriptedServer()
        let info = Task { try await s.client.connect() }
        _ = try await s.receive()
        s.sendVersion(extensions: [(ServerInfo.limits, "1"), (ServerInfo.posixRename, "1")])
        let request = try await s.receive()
        #expect(request[0] == PacketType.extended)
        s.send(PacketType.extendedReply) { w in
            w.u32(ScriptedServer.id(request))
            w.u64(1 << 40)
            w.u64(1 << 40)  // read length far above the cap
            w.u64(100)  // write length below the floor
            w.u64(1000)
        }
        let result = try await info.value
        #expect(result.maxReadLength == 256 * 1024)
        #expect(result.maxWriteLength == 4 * 1024)
        #expect(result.maxOpenHandles == 16)
        #expect(result.supports(ServerInfo.posixRename))
    }

    @Test func wrongVersionEndsSession() async throws {
        let s = ScriptedServer()
        let info = Task { try await s.client.connect() }
        _ = try await s.receive()
        s.send(PacketType.version) { $0.u32(6) }
        await #expect(throws: SFTPError.self) { try await info.value }
        #expect(await s.client.isClosed)
    }

    @Test func replyToUnknownRequestEndsSession() async throws {
        let s = ScriptedServer()
        _ = try await s.handshake()
        let result = Task { try await s.client.lstat("/x") }
        let p = try await s.receive()
        s.sendAttrs(id: ScriptedServer.id(p) + 7, Attributes())
        await #expect(throws: SFTPError.protocolViolation("reply to unknown request \(ScriptedServer.id(p) + 7)")) {
            try await result.value
        }
        await #expect(throws: SFTPError.self) { try await s.client.stat("/y") }
    }

    @Test func wrongReplyTypeEndsSession() async throws {
        let s = ScriptedServer()
        _ = try await s.handshake()
        let result = Task { try await s.client.lstat("/x") }
        let p = try await s.receive()
        s.send(PacketType.handle) { w in
            w.u32(ScriptedServer.id(p))
            w.string([1])
        }
        await #expect(throws: SFTPError.self) { try await result.value }
        #expect(await s.client.isClosed)
    }

    @Test func moreDataThanRequestedEndsSession() async throws {
        let s = ScriptedServer()
        _ = try await s.handshake()
        let result = Task { try await s.client.read(Handle(bytes: [1]), offset: 0, length: 10) }
        let p = try await s.receive()
        s.send(PacketType.data) { w in
            w.u32(ScriptedServer.id(p))
            w.string([UInt8](repeating: 0, count: 11))
        }
        await #expect(throws: SFTPError.protocolViolation("DATA of 11 bytes for a read of 10")) { try await result.value }
    }

    @Test func oversizePacketEndsSession() async throws {
        let s = ScriptedServer()
        _ = try await s.handshake()
        let result = Task { try await s.client.lstat("/x") }
        _ = try await s.receive()
        s.sendRaw([0x7F, 0xFF, 0xFF, 0xFF, PacketType.attrs])  // 2 GiB announced
        await #expect(throws: SFTPError.protocolViolation("packet length 2147483647")) { try await result.value }
    }

    @Test func silentServerTimesOut() async throws {
        let s = ScriptedServer(configuration: Self.fast())
        _ = try await s.handshake()
        let start = ContinuousClock.now
        await #expect(throws: SFTPError.timeout) { try await s.client.lstat("/x") }
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(await s.client.isClosed)
    }

    /// The server answers fsync only after writing out a whole upload.
    @Test func fsyncMayTakeLongerThanMetadata() async throws {
        var c = Self.fast()
        c.fsyncTimeout = .seconds(30)
        let s = ScriptedServer(configuration: c)
        _ = try await s.handshake()
        let result = Task { try await s.client.fsync(Handle(bytes: [1])) }
        let p = try await s.receive()
        try await Task.sleep(for: .milliseconds(700))
        s.sendStatus(id: ScriptedServer.id(p))
        try await result.value
    }

    /// Without `posix-rename` the target is removed first. If the rename then
    /// fails, the temporary file is the only copy: it stays, and the owner is
    /// told to forget it before the target goes.
    @Test func keepsTheTemporaryFileWhenTheTargetIsGone() async throws {
        struct Empty: DataSource {
            func size() throws -> UInt64 { 0 }
            func read(at offset: UInt64, count: Int) throws -> [UInt8] { [] }
        }
        let s = ScriptedServer()
        _ = try await s.handshake()
        let events = Recorder()
        let upload = Task {
            try await s.client.upload(from: Empty(), to: "/d/x", replacing: true, onTemporary: events.add)
        }
        var types: [UInt8] = []
        for _ in 0 ..< 8 {
            let p = try await s.receive()
            types.append(p[0])
            let id = ScriptedServer.id(p)
            switch p[0] {
            case PacketType.lstat, PacketType.fstat: s.sendAttrs(id: id, Attributes(permissions: 0o100644))
            case PacketType.open:
                s.send(PacketType.handle) { w in
                    w.u32(id)
                    w.string([9])
                }
            case PacketType.remove:
                #expect(events.values.count == 2)
                s.sendStatus(id: id)
            case PacketType.rename: s.sendStatus(id: id, code: StatusCode.failure)
            default: s.sendStatus(id: id)
            }
        }
        #expect(
            types == [
                PacketType.lstat, PacketType.open, PacketType.fstat, PacketType.fsetstat, PacketType.close, PacketType.lstat,
                PacketType.remove, PacketType.rename,
            ])
        // Not another REMOVE: the next packet is the one asked for here.
        let next = Task { try await s.client.lstat("/y") }
        let p = try await s.receive()
        #expect(p[0] == PacketType.lstat)
        s.sendAttrs(id: ScriptedServer.id(p), Attributes(permissions: 0o100644))
        _ = try await next.value
        await #expect(throws: SFTPError.failure("")) { try await upload.value }
        guard case .created(let name) = events.values.first else {
            Issue.record("no temporary file")
            return
        }
        #expect(events.values == [.created(name), .removed(name)])
    }

    /// Chunks finish in parallel; the first report is held up here until the
    /// second chunk is counted.
    @Test func progressNeverGoesBack() {
        let entered = DispatchSemaphore(value: 0)
        let seen = Recorder()
        let counter = ProgressCounter(total: 2) { done, _ in
            if done == 1 {
                entered.signal()
                usleep(200_000)
            }
            seen.add(.created(String(done)))
        }
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { counter.add(1) }
        entered.wait()
        counter.add(1)
        group.wait()
        #expect(seen.values == [.created("1"), .created("2")])
    }

    @Test func connectTimesOut() async throws {
        let s = ScriptedServer(configuration: Self.fast())
        await #expect(throws: SFTPError.timeout) { try await s.client.connect() }
    }

    @Test func endOfStreamFailsPendingRequests() async throws {
        let s = ScriptedServer()
        _ = try await s.handshake()
        let result = Task { try await s.client.lstat("/x") }
        _ = try await s.receive()
        s.closeConnection()
        await #expect(throws: SFTPError.connectionLost) { try await result.value }
    }

    @Test func metadataGoesAheadOfData() async throws {
        var c = ClientConfiguration()
        c.maxInFlight = 4
        c.maxDataInFlight = 2
        let s = ScriptedServer(configuration: c)
        _ = try await s.handshake()
        let h = Handle(bytes: [1])
        // Three data requests: two go out, the third must wait for a slot.
        let reads = (0 ..< 3).map { i in Task { try await s.client.read(h, offset: UInt64(i), length: 1) } }
        let first = try await s.receive()
        let second = try await s.receive()
        #expect(first[0] == PacketType.read && second[0] == PacketType.read)
        // A metadata request still goes out while data holds its slots.
        let meta = Task { try await s.client.lstat("/x") }
        let m = try await s.receive()
        #expect(m[0] == PacketType.lstat)
        s.sendAttrs(id: ScriptedServer.id(m), Attributes(permissions: 0o100644))
        #expect(try await meta.value.type == .file)
        // Release the data slots; the third read follows.
        for p in [first, second] { s.sendStatus(id: ScriptedServer.id(p), code: StatusCode.eof) }
        let third = try await s.receive()
        #expect(third[0] == PacketType.read)
        s.sendStatus(id: ScriptedServer.id(third), code: StatusCode.eof)
        for r in reads { #expect(try await r.value == nil) }
    }

    @Test func listingRejectsUnsafeNamesInRecursiveDelete() async throws {
        let s = ScriptedServer()
        _ = try await s.handshake()
        let removed = Task { try await s.client.removeTree("/d") { _, _ in true } }
        let st = try await s.receive()
        s.sendAttrs(id: ScriptedServer.id(st), Attributes(permissions: 0o040755))
        let open = try await s.receive()
        s.send(PacketType.handle) { w in
            w.u32(ScriptedServer.id(open))
            w.string([9])
        }
        let readdir = try await s.receive()
        s.send(PacketType.name) { w in
            w.u32(ScriptedServer.id(readdir))
            w.u32(1)
            w.string("../../home/user")  // a malicious server's "child"
            w.string("")
            Attributes(permissions: 0o040755).encode(&w)
        }
        let readdir2 = try await s.receive()
        s.sendStatus(id: ScriptedServer.id(readdir2), code: StatusCode.eof)
        let close = try await s.receive()
        s.sendStatus(id: ScriptedServer.id(close))
        await #expect(throws: SFTPError.protocolViolation("unsafe name in listing")) { try await removed.value }
    }
}
