import CryptoKit
import Foundation
import Testing

@testable import SFTPKit

/// A local `/usr/libexec/sftp-server` on a fresh temporary folder: the real
/// OpenSSH server code, no network (plan 12, local integration).
struct LocalServer {
    let root: String
    let client: SFTPClient
    let transport: ProcessTransport

    static func start(_ configuration: ClientConfiguration = ClientConfiguration()) async throws -> LocalServer {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let root = dir.resolvingSymlinksInPath().path
        let transport = try ProcessTransport(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: [])
        let client = SFTPClient(transport: transport, configuration: configuration)
        _ = try await client.connect()
        return LocalServer(root: root, client: client, transport: transport)
    }

    func path(_ relative: String) -> String { root + "/" + relative }

    func write(_ relative: String, _ text: String, mode: Int = 0o644) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path(relative)))
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path(relative))
    }

    func read(_ relative: String) throws -> String {
        try String(contentsOfFile: path(relative), encoding: .utf8)
    }

    func mode(_ relative: String) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: path(relative))[.posixPermissions] as! NSNumber).intValue
    }

    func leftovers() throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: root).filter { ($0 as NSString).lastPathComponent.hasPrefix(".fernwerk-") }
    }

    func stop() async {
        await client.close()
        try? FileManager.default.removeItem(atPath: root)
    }
}

/// A local file opened for the test, read or written by descriptor.
final class LocalFile: @unchecked Sendable {
    let fd: Int32
    let path: String

    init(_ path: String, create: Bool) throws {
        self.path = path
        fd = create ? Darwin.open(path, O_RDWR | O_CREAT | O_TRUNC, 0o600) : Darwin.open(path, O_RDONLY)
        guard fd >= 0 else { throw SFTPError.failure("open \(path)") }
    }

    deinit { Darwin.close(fd) }

    var io: FileDescriptorIO { FileDescriptorIO(fd: fd) }
}

func sha256(_ path: String) throws -> String {
    let h = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    defer { try? h.close() }
    var hasher = SHA256()
    while let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

@Suite struct LocalServerTests {
    @Test func listsLargeFolder() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        try FileManager.default.createDirectory(atPath: s.path("big"), withIntermediateDirectories: false)
        for i in 0 ..< 5000 { FileManager.default.createFile(atPath: s.path("big/f\(i)"), contents: nil) }
        let entries = try await s.client.listDirectory(s.path("big"))
        #expect(entries.count == 5000)
        #expect(Set(entries.compactMap(\.nameString)).contains("f4999"))
        #expect(entries.allSatisfy { $0.attributes.type == .file })
    }

    @Test func listingLimit() async throws {
        var c = ClientConfiguration()
        c.maxEntriesPerFolder = 10
        let s = try await LocalServer.start(c)
        defer { Task { await s.stop() } }
        for i in 0 ..< 11 { try s.write("f\(i)", "") }
        await #expect(throws: SFTPError.limitExceeded("more than 10 entries")) { try await s.client.listDirectory(s.root) }
    }

    /// The acceptance transfer of M1: 1 GiB, pipelined, both directions,
    /// checksums equal.
    @Test func oneGiBBothWays() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        let source = s.path("big.bin")
        let h = try FileHandle(
            forWritingTo: URL(
                fileURLWithPath: {
                    FileManager.default.createFile(atPath: source, contents: nil); return source
                }()))
        for offset: UInt64 in [0, 12_345_678, 1 << 29, (1 << 30) - 5] {
            try h.seek(toOffset: offset)
            try h.write(contentsOf: Data("marker-\(offset)".utf8.prefix(5)))
        }
        try h.truncate(atOffset: 1 << 30)
        try h.close()
        let expected = try sha256(source)

        let local = try LocalFile(s.path("download.bin"), create: true)
        let progress = Counter()
        let start = ContinuousClock.now
        let attrs = try await s.client.download(
            source, to: local.io, control: TransferControl(progress: { done, _ in progress.set(done) }))
        let down = ContinuousClock.now - start
        #expect(attrs.size == 1 << 30)
        #expect(progress.value == 1 << 30)
        #expect(try sha256(local.path) == expected)

        let up = try LocalFile(local.path, create: false)
        let t = ContinuousClock.now
        _ = try await s.client.upload(from: up.io, to: s.path("upload.bin"), replacing: false)
        let upTime = ContinuousClock.now - t
        #expect(try sha256(s.path("upload.bin")) == expected)
        #expect(try s.leftovers().isEmpty)
        print("1 GiB local: download \(down), upload \(upTime)")
    }

    @Test func cancelledDownloadAndUpload() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        try Data(count: 8 << 20).write(to: URL(fileURLWithPath: s.path("src")))
        let flag = Counter()
        let control = TransferControl(isCancelled: { flag.value > 0 }, progress: { done, _ in if done > 1 << 20 { flag.set(1) } })
        let local = try LocalFile(s.path("dst"), create: true)
        await #expect(throws: SFTPError.cancelled) { try await s.client.download(s.path("src"), to: local.io, control: control) }
        flag.set(0)
        let src = try LocalFile(s.path("src"), create: false)
        let events = Recorder()
        await #expect(throws: SFTPError.cancelled) {
            try await s.client.upload(from: src.io, to: s.path("up"), replacing: false, control: control, onTemporary: events.add)
        }
        #expect(try s.leftovers().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: s.path("up")))
        #expect(events.values.count == 3)  // created, owner, removed
        // The session is still usable after a cancel.
        #expect(try await s.client.lstat(s.path("src")).type == .file)
    }

    @Test func replaceKeepsOwnModeAtomically() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        try s.write("doc.txt", "old", mode: 0o640)
        try "new".write(toFile: s.path("local"), atomically: false, encoding: .utf8)
        let src = try LocalFile(s.path("local"), create: false)
        _ = try await s.client.upload(from: src.io, to: s.path("doc.txt"), replacing: true)
        #expect(try s.read("doc.txt") == "new")
        #expect(try s.mode("doc.txt") == 0o640)
        #expect(try s.leftovers().isEmpty)
    }

    @Test func setuidBitIsNeverCopied() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        try s.write("tool", "old", mode: 0o4757)
        try "new".write(toFile: s.path("local"), atomically: false, encoding: .utf8)
        let src = try LocalFile(s.path("local"), create: false)
        _ = try await s.client.upload(from: src.io, to: s.path("tool"), replacing: true)
        #expect(try s.mode("tool") == 0o757)
    }

    @Test func newFileGets0644AndTemporaryFileIs0600() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        let seen = Recorder()
        struct Probe: DataSource {
            let root: String
            let seen: Recorder
            func size() throws -> UInt64 { 3 }
            func read(at offset: UInt64, count: Int) throws -> [UInt8] {
                // The temporary file exists now; record its mode as other users would see it.
                for name in try FileManager.default.contentsOfDirectory(atPath: root) where name.hasPrefix(".fernwerk-") {
                    let mode = (try FileManager.default.attributesOfItem(atPath: root + "/" + name)[.posixPermissions] as! NSNumber)
                        .intValue
                    seen.add(.created(String(mode, radix: 8)))
                }
                return Array("abc".utf8)
            }
        }
        _ = try await s.client.upload(from: Probe(root: s.root, seen: seen), to: s.path("new.txt"), replacing: false)
        #expect(seen.values == [.created("600")])
        #expect(try s.mode("new.txt") == 0o644)
    }

    @Test func exclusiveOpenDoesNotFollowAPlantedSymlink() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        try s.write("victim", "secret")
        try FileManager.default.createSymbolicLink(atPath: s.path("planted"), withDestinationPath: s.path("victim"))
        await #expect(throws: SFTPError.self) {
            try await s.client.open(s.path("planted"), flags: [.write, .create, .exclusive], attributes: Attributes(permissions: 0o600))
        }
        #expect(try s.read("victim") == "secret")
    }

    @Test func replacingASymlinkIsRefused() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        try s.write("victim", "secret")
        try FileManager.default.createSymbolicLink(atPath: s.path("link"), withDestinationPath: s.path("victim"))
        try "evil".write(toFile: s.path("local"), atomically: false, encoding: .utf8)
        let src = try LocalFile(s.path("local"), create: false)
        await #expect(throws: SFTPError.refused("target is not a regular file")) {
            try await s.client.upload(from: src.io, to: s.path("link"), replacing: true)
        }
        #expect(try s.read("victim") == "secret")
        #expect(try s.leftovers().isEmpty)
    }

    @Test func uploadWithoutReplaceRefusesExistingTarget() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        try s.write("doc", "keep")
        try "x".write(toFile: s.path("local"), atomically: false, encoding: .utf8)
        let src = try LocalFile(s.path("local"), create: false)
        await #expect(throws: SFTPError.refused("target exists")) {
            try await s.client.upload(from: src.io, to: s.path("doc"), replacing: false)
        }
        #expect(try s.read("doc") == "keep")
    }

    @Test func replaceWithoutPosixRename() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        await s.client.dropExtensionForTesting(ServerInfo.posixRename)
        try s.write("doc", "old", mode: 0o600)
        try "new".write(toFile: s.path("local"), atomically: false, encoding: .utf8)
        let src = try LocalFile(s.path("local"), create: false)
        _ = try await s.client.upload(from: src.io, to: s.path("doc"), replacing: true)
        #expect(try s.read("doc") == "new")
        #expect(try s.mode("doc") == 0o600)
    }

    @Test func recursiveDeleteRemovesLinksNotTheirTargets() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        let fm = FileManager.default
        try fm.createDirectory(atPath: s.path("outside"), withIntermediateDirectories: true)
        try s.write("outside/precious", "keep")
        try fm.createDirectory(atPath: s.path("tree/sub/deeper"), withIntermediateDirectories: true)
        try s.write("tree/a", "1")
        try s.write("tree/sub/b", "2")
        try fm.createSymbolicLink(atPath: s.path("tree/sub/link"), withDestinationPath: s.path("outside"))
        let seen = Recorder()
        let count = try await s.client.removeTree(s.path("tree")) { rel, _ in
            seen.add(.created(rel))
            return true
        }
        #expect(count == 5)
        #expect(Set(seen.values) == Set(["a", "sub", "sub/b", "sub/deeper", "sub/link"].map { TemporaryEvent.created($0) }))
        #expect(!fm.fileExists(atPath: s.path("tree")))
        #expect(try s.read("outside/precious") == "keep")
    }

    @Test func recursiveDeleteRefusesUnknownEntriesBeforeDeleting() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        try FileManager.default.createDirectory(atPath: s.path("tree"), withIntermediateDirectories: true)
        try s.write("tree/known", "1")
        try s.write("tree/new-from-colleague", "2")
        await #expect(throws: SFTPError.refused("unknown or changed entry")) {
            try await s.client.removeTree(s.path("tree")) { rel, _ in rel == "known" }
        }
        #expect(try s.read("tree/known") == "1")
        #expect(try s.read("tree/new-from-colleague") == "2")
    }

    /// A folder below that vanishes while the tree is read is a change,
    /// not a success: nothing is deleted (review of 1e53af8).
    @Test func recursiveDeleteRefusesWhenSomethingVanishes() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        let fm = FileManager.default
        try fm.createDirectory(atPath: s.path("tree/sub"), withIntermediateDirectories: true)
        try s.write("tree/a", "1")
        let sub = s.path("tree/sub")
        await #expect(throws: SFTPError.refused("changed during delete")) {
            try await s.client.removeTree(s.path("tree")) { rel, _ in
                if rel == "sub" { try? FileManager.default.removeItem(atPath: sub) }
                return true
            }
        }
        #expect(try s.read("tree/a") == "1")
    }

    @Test func recursiveDeleteReportsProgress() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        for i in 0 ..< 5 {
            try FileManager.default.createDirectory(atPath: s.path("tree/d\(i)/e"), withIntermediateDirectories: true)
            try s.write("tree/d\(i)/f", "1")
        }
        let seen = Recorder()
        let count = try await s.client.removeTree(s.path("tree"), progressInterval: .zero) { _, _ in
            true
        } progress: { steps in
            seen.add(.created(String(steps)))
        }
        #expect(count == 15)
        // 15 entries, 11 folders listed, checked and removed, 5 files removed.
        #expect(seen.values == (1 ... 53).map { TemporaryEvent.created(String($0)) })
        #expect(53 <= SFTPClient.removeTreeSteps(entries: count))
    }

    @Test func recursiveDeleteLimit() async throws {
        var c = ClientConfiguration()
        c.maxRecursiveDeleteEntries = 3
        let s = try await LocalServer.start(c)
        defer { Task { await s.stop() } }
        try FileManager.default.createDirectory(atPath: s.path("tree"), withIntermediateDirectories: true)
        for i in 0 ..< 5 { try s.write("tree/f\(i)", "") }
        await #expect(throws: SFTPError.refused("more than 3 entries")) {
            try await s.client.removeTree(s.path("tree")) { _, _ in true }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.path("tree")).count == 5)
    }

    @Test func downloadRefusesFIFOWithoutHanging() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        #expect(mkfifo(s.path("fifo"), 0o644) == 0)
        let local = try LocalFile(s.path("dst"), create: true)
        await #expect(throws: SFTPError.refused("not a regular file")) { try await s.client.download(s.path("fifo"), to: local.io) }
    }

    /// FSTAT is the server's word: a size above the limit is refused before
    /// a byte is written (audit A7).
    @Test func downloadRefusesMoreThanMaxSize() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        try Data(count: 4096).write(to: URL(fileURLWithPath: s.path("src")))
        let local = try LocalFile(s.path("dst"), create: true)
        await #expect(throws: SFTPError.limitExceeded("larger than the free space")) {
            try await s.client.download(s.path("src"), to: local.io, maxSize: 4095)
        }
        #expect(try FileManager.default.attributesOfItem(atPath: s.path("dst"))[.size] as? Int == 0)
        _ = try await s.client.download(s.path("src"), to: local.io, maxSize: 4096)
    }

    @Test func downloadDetectsChangeDuringTransfer() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        try Data(count: 1 << 20).write(to: URL(fileURLWithPath: s.path("growing")))
        struct GrowingSink: DataSink {
            let target: LocalFile
            let source: String
            func write(_ bytes: [UInt8], at offset: UInt64) throws {
                try target.io.write(bytes, at: offset)
                if offset == 0, let h = FileHandle(forWritingAtPath: source) {
                    h.seekToEndOfFile()
                    h.write(Data("more".utf8))
                    try? h.close()
                }
            }
        }
        let sink = GrowingSink(target: try LocalFile(s.path("dst"), create: true), source: s.path("growing"))
        await #expect(throws: SFTPError.changedDuringTransfer) { try await s.client.download(s.path("growing"), to: sink) }
    }

    @Test func readlinkReturnsRawTarget() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        try FileManager.default.createSymbolicLink(atPath: s.path("l"), withDestinationPath: "/Users/someone/.zshrc")
        #expect(try await s.client.readlink(s.path("l")) == Array("/Users/someone/.zshrc".utf8))
        #expect(try await s.client.lstat(s.path("l")).type == .symlink)
    }

    @Test func killedServerEndsSession() async throws {
        let s = try await LocalServer.start()
        defer { Task { await s.stop() } }
        s.transport.kill()
        await #expect(throws: SFTPError.connectionLost) {
            while true { _ = try await s.client.lstat(s.root) }
        }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var v: UInt64 = 0
    var value: UInt64 { lock.withLock { v } }
    func set(_ n: UInt64) { lock.withLock { v = n } }
}

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var v: [TemporaryEvent] = []
    var values: [TemporaryEvent] { lock.withLock { v } }
    func add(_ e: TemporaryEvent) { lock.withLock { v.append(e) } }
}
