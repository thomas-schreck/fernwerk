import Foundation
import Testing

@testable import SFTPKit

@Suite struct CodecTests {
    @Test func readerRejectsTruncatedFields() {
        var r = WireReader([0, 0, 0])
        #expect(throws: SFTPError.self) { try r.u32() }
        var s = WireReader([0, 0, 0, 9, 1, 2])  // claims 9 bytes, has 2
        #expect(throws: SFTPError.self) { try s.string(max: 100) }
        var t = WireReader([0, 0, 0, 3, 1, 2, 3])
        #expect(throws: SFTPError.self) { try t.string(max: 2) }  // above the caller's maximum
        var u = WireReader([0xFF, 0xFF, 0xFF, 0xFF])
        #expect(throws: SFTPError.self) { try u.string(max: Int.max) }
    }

    @Test func framerLimits() throws {
        var f = PacketFramer(maxPacket: 100)
        f.append(Data([0, 0, 0, 3, 1]))
        #expect(try f.next() == nil)  // incomplete
        f.append(Data([2, 3]))
        #expect(try f.next() == [1, 2, 3])
        var zero = PacketFramer(maxPacket: 100)
        zero.append(Data([0, 0, 0, 0]))
        #expect(throws: SFTPError.self) { try zero.next() }
        var big = PacketFramer(maxPacket: 100)
        big.append(Data([0, 0, 0, 101]))
        #expect(throws: SFTPError.self) { try big.next() }  // before any payload arrives
    }

    @Test func attributesRoundTrip() throws {
        let a = Attributes(size: 1 << 40, uid: 501, gid: 20, permissions: 0o100644, atime: 1, mtime: 2)
        var w = WireWriter()
        a.encode(&w)
        var r = WireReader(w.bytes)
        #expect(try Attributes.decode(&r) == a)
        #expect(r.isAtEnd)
        #expect(a.type == .file)
        #expect(Attributes(permissions: 0o040755).type == .directory)
        #expect(Attributes(permissions: 0o120777).type == .symlink)
        #expect(Attributes(permissions: 0o010644).type == .other)
        #expect(Attributes().type == .unknown)
    }

    @Test func tooManyExtendedAttributes() {
        var w = WireWriter()
        w.u32(Attributes.flagExtended)
        w.u32(65)
        var r = WireReader(w.bytes)
        #expect(throws: SFTPError.self) { try Attributes.decode(&r) }
    }

    @Test func nameCountBoundedByPacket() {
        var w = WireWriter()
        w.u32(1_000_000)  // count, but no entries follow
        var r = WireReader(w.bytes)
        #expect(throws: SFTPError.self) { try Reply.decode(type: PacketType.name, &r) }
    }

    @Test func trailingBytesAreViolations() {
        var w = WireWriter()
        w.u32(0)
        w.string("ok")
        w.string("")
        w.u8(7)
        var r = WireReader(w.bytes)
        #expect(throws: SFTPError.self) { try Reply.decode(type: PacketType.status, &r) }
    }

    @Test func statusWithoutMessage() throws {
        var w = WireWriter()
        w.u32(StatusCode.eof)
        var r = WireReader(w.bytes)
        guard case .status(let code, let message) = try Reply.decode(type: PacketType.status, &r) else {
            Issue.record("not a status")
            return
        }
        #expect(code == StatusCode.eof)
        #expect(message.isEmpty)
    }

    @Test func handleLengthCapped() {
        var w = WireWriter()
        w.string([UInt8](repeating: 1, count: 257))
        var r = WireReader(w.bytes)
        #expect(throws: SFTPError.self) { try Reply.decode(type: PacketType.handle, &r) }
    }

    @Test func versionDecoding() throws {
        var w = WireWriter()
        w.u8(PacketType.version)
        w.u32(3)
        w.string("posix-rename@openssh.com")
        w.string("1")
        let info = try SFTPClient.decodeVersion(w.bytes)
        #expect(info.supports(ServerInfo.posixRename))
        var v4 = WireWriter()
        v4.u8(PacketType.version)
        v4.u32(4)
        #expect(throws: SFTPError.self) { try SFTPClient.decodeVersion(v4.bytes) }
    }

    @Test func limitsAreClamped() {
        #expect(SFTPClient.clampLength(0) == 32 * 1024)
        #expect(SFTPClient.clampLength(1) == 4 * 1024)
        #expect(SFTPClient.clampLength(1 << 32) == 256 * 1024)
        #expect(SFTPClient.clampLength(65536) == 65536)
    }

    @Test func temporaryNames() {
        let a = SFTPClient.temporaryName()
        let b = SFTPClient.temporaryName()
        #expect(a != b)
        #expect(SFTPClient.isTemporaryName(a))
        #expect(!SFTPClient.isTemporaryName(".fernwerk-1234.part"))
        #expect(!SFTPClient.isTemporaryName(".fernwerk-" + String(repeating: "g", count: 32) + ".part"))
    }
}

/// Random mutations of valid replies: decoding must fail or succeed, never
/// trap, hang or allocate according to a forged length. Short in the normal
/// run; `FERNWERK_FUZZ_SCALE` multiplies the iterations, `FERNWERK_FUZZ_SEED`
/// reproduces a run.
@Suite struct FuzzTests {
    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static var iterations: Int {
        2000 * (Int(ProcessInfo.processInfo.environment["FERNWERK_FUZZ_SCALE"] ?? "") ?? 1)
    }

    static var seed: UInt64 {
        UInt64(ProcessInfo.processInfo.environment["FERNWERK_FUZZ_SEED"] ?? "") ?? 0xF3E7
    }

    static func samples() -> [(UInt8, [UInt8])] {
        var status = WireWriter()
        status.u32(4)
        status.string("Failure")
        status.string("en")
        var name = WireWriter()
        name.u32(2)
        for n in ["a.txt", "b"] {
            name.string(n)
            name.string("-rw-r--r-- 1 u g 0 Jan 1 a")
            Attributes(size: 5, uid: 1, gid: 1, permissions: 0o100644, atime: 0, mtime: 0).encode(&name)
        }
        var attrs = WireWriter()
        Attributes(size: 1, permissions: 0o40755, atime: 0, mtime: 0).encode(&attrs)
        var data = WireWriter()
        data.string([UInt8](repeating: 7, count: 40))
        var handle = WireWriter()
        handle.string([1, 2, 3, 4])
        return [
            (PacketType.status, status.bytes), (PacketType.name, name.bytes), (PacketType.attrs, attrs.bytes),
            (PacketType.data, data.bytes), (PacketType.handle, handle.bytes),
        ]
    }

    @Test func mutatedRepliesNeverTrap() {
        var rng = SplitMix(state: Self.seed)
        let samples = Self.samples()
        for _ in 0 ..< Self.iterations {
            let (type, original) = samples[Int.random(in: 0 ..< samples.count, using: &rng)]
            var bytes = original
            for _ in 0 ..< Int.random(in: 1 ... 4, using: &rng) {
                switch Int.random(in: 0 ..< 4, using: &rng) {
                case 0 where !bytes.isEmpty:
                    bytes[Int.random(in: 0 ..< bytes.count, using: &rng)] = UInt8.random(in: 0 ... 255, using: &rng)
                case 1 where !bytes.isEmpty: bytes.removeLast(Int.random(in: 1 ... bytes.count, using: &rng))
                case 2: bytes.insert(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF], at: Int.random(in: 0 ... bytes.count, using: &rng))
                default: bytes.append(UInt8.random(in: 0 ... 255, using: &rng))
                }
            }
            var r = WireReader(bytes)
            _ = try? Reply.decode(type: type, &r)
            var version = [PacketType.version] + bytes
            _ = try? SFTPClient.decodeVersion(version)
            version.removeAll()
        }
    }

    @Test func randomStreamsThroughTheFramer() {
        var rng = SplitMix(state: Self.seed &+ 1)
        for _ in 0 ..< Self.iterations {
            var f = PacketFramer(maxPacket: 4096)
            let n = Int.random(in: 0 ... 64, using: &rng)
            f.append(Data((0 ..< n).map { _ in UInt8.random(in: 0 ... 255, using: &rng) }))
            while let p = try? f.next() {
                guard p.count > 5 else { continue }
                var r = WireReader(p, offset: 5)
                _ = try? Reply.decode(type: p[0], &r)
            }
        }
    }
}
