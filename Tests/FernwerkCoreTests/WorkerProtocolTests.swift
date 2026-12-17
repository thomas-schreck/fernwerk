import Foundation
import Testing

@testable import FernwerkCore

@Suite struct WorkerProtocolTests {
    static let requests: [WorkerRequest] = [
        .list(path: "/a"), .lstat(path: "/b"), .realpath(path: "."), .download(path: "/c"),
        .upload(path: "/d", replacing: true), .mkdir(path: "/e"), .rename(from: "/f", to: "/g", overwrite: false),
        .remove(path: "/h", expected: WorkerVersion(type: .file, size: 3, mtime: 4)),
        .removeTree(
            path: "/i", expected: WorkerVersion(type: .directory, size: 0, mtime: 1),
            known: ["x": WorkerVersion(type: .symlink, size: 1, mtime: 2)]),
        .cancel(target: 9), .cleanTemporary(paths: ["/j/.fernwerk-00.part": 501]),
        .readRange(path: "/k", offset: 1 << 33, length: 4096, expected: WorkerVersion(type: .file, size: 1 << 34, mtime: 7)),
    ]

    static let replies: [WorkerReply] = [
        .ready(loginDirectory: "/home/user"),
        .entry(WorkerEntry(name: [0x61], type: .symlink, size: 1, mtime: 2, mode: 0o777, uid: 5, linkTarget: [0x62])),
        .entries([WorkerEntry(name: [0x61], type: .file)], last: true), .done, .count(7), .text("/x"),
        .progress(done: 1, total: 2), .temporaryCreated(path: "/t"), .temporaryOwner(path: "/t", uid: 501),
        .temporaryRemoved(path: "/t"), .failure(WorkerFailure(.permissionDenied, "no")),
    ]

    @Test func roundTrips() throws {
        for (i, r) in Self.requests.enumerated() {
            let (id, decoded) = try WorkerRequest.decode(r.encode(id: UInt32(i)))
            #expect(id == UInt32(i))
            #expect(decoded == r)
        }
        for (i, r) in Self.replies.enumerated() {
            let (id, decoded) = try WorkerReply.decode(r.encode(id: UInt32(i)))
            #expect(id == UInt32(i))
            #expect(decoded == r)
        }
    }

    @Test func strictDecoding() {
        #expect(throws: ProtocolViolation.self) { try WorkerReply.decode(WorkerReply.done.encode(id: 1) + [0]) }
        #expect(throws: ProtocolViolation.self) { try WorkerReply.decode([200, 0, 0, 0, 1]) }
        #expect(throws: ProtocolViolation.self) { try WorkerRequest.decode([1, 0, 0, 0, 1, 0, 0, 0, 2, 0x61, 0]) }  // NUL
        #expect(throws: ProtocolViolation.self) { try WorkerRequest.decode([5, 0, 0, 0, 1, 0, 0, 0, 1, 0x61, 2]) }  // bool 2
        var big = FrameWriter()
        big.u8(129)
        big.u32(1)
        big.data([UInt8](repeating: 0x61, count: 256))  // name above 255 bytes
        #expect(throws: ProtocolViolation.self) { try WorkerReply.decode(big.bytes) }
    }

    /// Mutated frames: decoding fails or succeeds, never traps.
    @Test func fuzz() {
        var g = SystemRandomNumberGenerator()
        let scale = Int(ProcessInfo.processInfo.environment["FERNWERK_FUZZ_SCALE"] ?? "") ?? 1
        let frames = Self.requests.enumerated().map { $1.encode(id: UInt32($0)) } + Self.replies.map { $0.encode(id: 3) }
        for _ in 0 ..< (5000 * scale) {
            var f = frames.randomElement(using: &g)!
            for _ in 0 ..< Int.random(in: 1 ... 4, using: &g) {
                switch Int.random(in: 0 ..< 3, using: &g) {
                case 0 where !f.isEmpty: f[Int.random(in: 0 ..< f.count, using: &g)] = .random(in: 0 ... 255, using: &g)
                case 1 where !f.isEmpty: f.removeLast(Int.random(in: 1 ... f.count, using: &g))
                default: f.insert(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF], at: Int.random(in: 0 ... f.count, using: &g))
                }
            }
            _ = try? WorkerRequest.decode(f)
            _ = try? WorkerReply.decode(f)
        }
    }
}
