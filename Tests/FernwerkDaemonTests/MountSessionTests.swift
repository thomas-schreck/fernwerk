import FernwerkCore
import Foundation
import Testing

@testable import FernwerkDaemon

/// The daemon side with the real, sandboxed worker and a local
/// `/usr/libexec/sftp-server` in place of ssh (plan 12, local integration).
struct LocalMount {
    let root: String
    let session: MountSession
    let state: URL

    static func start(readOnly: Bool = false, transport: TransportCommand? = nil) throws -> LocalMount {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let root = dir.resolvingSymlinksInPath().path
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-state-\(UUID().uuidString)")
        let command = transport ?? TransportCommand(executable: "/usr/libexec/sftp-server", arguments: [], environment: [:])
        var env = MountSession.Environment(
            worker: buildDirectory.appendingPathComponent("fernwerk-sftp").path, transport: { _ in command },
            stateDirectory: state)
        env.backoff = [.milliseconds(50)]
        let mount = Mount(name: "test", host: "local", path: root, label: nil, readOnly: readOnly)
        return LocalMount(root: root, session: MountSession(mount: mount, environment: env), state: state)
    }

    func file(_ rel: String) -> String { root + "/" + rel }

    func write(_ rel: String, _ text: String, mode: Int = 0o644) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: file(rel)))
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file(rel))
    }

    func stop() async {
        await session.close()
        try? FileManager.default.removeItem(atPath: root)
        try? FileManager.default.removeItem(at: state)
    }
}

func localFile(_ text: String? = nil) throws -> (Int32, String) {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-\(UUID().uuidString)").path
    if let text { try Data(text.utf8).write(to: URL(fileURLWithPath: path)) }
    let fd = open(path, text == nil ? (O_RDWR | O_CREAT | O_TRUNC) : O_RDONLY, 0o600)
    return (fd, path)
}

func waitUntilGone(_ pid: pid_t) async {
    for _ in 0 ..< 100 {
        if kill(pid, 0) != 0 { return }
        try? await Task.sleep(for: .milliseconds(20))
    }
}

@Suite struct MountSessionTests {
    @Test func listsWithPolicies() async throws {
        let m = try LocalMount.start()
        defer { Task { await m.stop() } }
        let fm = FileManager.default
        try m.write("ok.txt", "1")
        try m.write("bad\u{202E}txt.exe", "2")
        try m.write("ctrl\u{1B}[31m", "3")
        try fm.createDirectory(atPath: m.file("Evil.app"), withIntermediateDirectories: false)
        try fm.createDirectory(atPath: m.file("docs"), withIntermediateDirectories: false)
        try fm.createSymbolicLink(atPath: m.file("inside"), withDestinationPath: m.file("docs"))
        try fm.createSymbolicLink(atPath: m.file("escape"), withDestinationPath: NSHomeDirectory())
        try fm.createSymbolicLink(atPath: m.file("up"), withDestinationPath: "../../etc")
        #expect(mkfifo(m.file("fifo"), 0o644) == 0)
        try m.write(".fernwerk-0123456789abcdef0123456789abcdef.part", "stranger's file with our pattern")

        let result = try await m.session.listDirectory("")
        let names = Set(result.entries.map(\.name))
        // A file named like ours but not recorded by us is shown (A5).
        #expect(names == ["ok.txt", "docs", "inside", ".fernwerk-0123456789abcdef0123456789abcdef.part"])
        #expect(result.entries.first { $0.name == "inside" }?.linkTarget == "docs")
        #expect(result.hidden == 6)  // bidi, control, package, escape, up, fifo
        #expect(result.colliding == 0)
        // APFS cannot hold colliding names, so they are given directly.
        let colliding = await m.session.validateListing(
            [
                WorkerEntry(name: Array("Same.txt".utf8), type: .file), WorkerEntry(name: Array("same.txt".utf8), type: .file),
                WorkerEntry(name: Array("e\u{301}".utf8), type: .file), WorkerEntry(name: Array("\u{E9}".utf8), type: .directory),
                WorkerEntry(name: Array("x".utf8), type: .file),
            ], folder: [])
        #expect(colliding.entries.map(\.name) == ["x"])
        #expect(colliding.colliding == 4)
    }

    @Test func pathsAreRejectedNotNormalized() async throws {
        let m = try LocalMount.start()
        defer { Task { await m.stop() } }
        for p in ["../etc", "/etc", "a/../..", "a//b", "./a", "a/\u{202E}"] {
            await #expect(throws: RemoteError(.invalidPath)) { try await m.session.stat(p) }
        }
        await #expect(throws: RemoteError(.refused, "mount root")) {
            try await m.session.remove("", expected: WorkerVersion(type: .directory, size: 0, mtime: 0), known: [:])
        }
        await #expect(throws: RemoteError(.refused, "mount root")) { try await m.session.rename("", to: "x", overwrite: false) }
        await #expect(throws: RemoteError(.invalidPath)) { try await m.session.mkdir(".fernwerk-1.part") }
    }

    @Test func readOnlyRefusesMutations() async throws {
        let m = try LocalMount.start(readOnly: true)
        defer { Task { await m.stop() } }
        try m.write("a", "x")
        await #expect(throws: RemoteError(.readOnly)) { try await m.session.mkdir("d") }
        await #expect(throws: RemoteError(.readOnly)) { try await m.session.rename("a", to: "b", overwrite: false) }
        let (fd, path) = try localFile("y")
        defer {
            close(fd)
            unlink(path)
        }
        await #expect(throws: RemoteError(.readOnly)) {
            try await m.session.upload(from: fd, to: "c", replacing: false) { _, _ in }
        }
        #expect(try await m.session.stat("a").kind == .file)
    }

    @Test func transfersThroughPassedDescriptors() async throws {
        let m = try LocalMount.start()
        defer { Task { await m.stop() } }
        let text = String(repeating: "fernwerk ", count: 100_000)
        let (src, srcPath) = try localFile(text)
        defer {
            close(src)
            unlink(srcPath)
        }
        let up = try await m.session.upload(from: src, to: "big.txt", replacing: false) { _, _ in }
        #expect(up.size == UInt64(text.utf8.count))
        #expect(up.mode == 0o644)
        let (dst, dstPath) = try localFile()
        defer {
            close(dst)
            unlink(dstPath)
        }
        let progress = ProgressBox()
        let down = try await m.session.download("big.txt", to: dst) { d, _ in progress.set(d) }
        #expect(down.size == up.size)
        #expect(try String(contentsOfFile: dstPath, encoding: .utf8) == text)
        #expect(progress.value == up.size)
        // No temporary file left, none recorded.
        #expect(try FileManager.default.contentsOfDirectory(atPath: m.root) == ["big.txt"])
    }

    /// Plan 9.8: a range lands at its own offsets; a changed file (other
    /// version) is refused.
    @Test func readsOneRangeAtItsVersion() async throws {
        let m = try LocalMount.start()
        defer { Task { await m.stop() } }
        let text = (0 ..< 50_000).map { String($0 % 10) }.joined()
        try m.write("log.txt", text)
        let e = try await m.session.stat("log.txt")
        let (dst, dstPath) = try localFile()
        defer {
            close(dst)
            unlink(dstPath)
        }
        let got = try await m.session.readRange("log.txt", to: dst, offset: 40_000, length: 4096, expected: e.version) { _, _ in }
        #expect(got.size == 50_000)
        let data = try Data(contentsOf: URL(fileURLWithPath: dstPath))
        #expect(data.count == 44_096)
        #expect(data.prefix(40_000).allSatisfy { $0 == 0 })  // sparse before the range
        #expect(String(decoding: data.suffix(4096), as: UTF8.self) == String(Array(text)[40_000 ..< 44_096]))
        // Past the end: only what exists.
        _ = try await m.session.readRange("log.txt", to: dst, offset: 49_000, length: 1 << 20, expected: e.version) { _, _ in }
        #expect(try Data(contentsOf: URL(fileURLWithPath: dstPath)).count == 50_000)
        // Another version: refused.
        let stale = WorkerVersion(type: .file, size: 49_999, mtime: e.mtime)
        await #expect(throws: RemoteError.self) {
            try await m.session.readRange("log.txt", to: dst, offset: 0, length: 10, expected: stale) { _, _ in }
        }
    }

    @Test func refusesNonRegularLocalDescriptor() async throws {
        let m = try LocalMount.start()
        defer { Task { await m.stop() } }
        try m.write("a", "x")
        let p = try Spawn.pipe()
        defer {
            close(p.read)
            close(p.write)
        }
        await #expect(throws: RemoteError(.refused, "not a regular file")) {
            try await m.session.download("a", to: p.write) { _, _ in }
        }
    }

    @Test func mutations() async throws {
        let m = try LocalMount.start()
        defer { Task { await m.stop() } }
        #expect(try await m.session.mkdir("d").kind == .directory)
        await #expect(throws: RemoteError(.exists, "Failure")) { try await m.session.mkdir("d") }
        try m.write("d/a", "1")
        try m.write("b", "2")
        await #expect(throws: RemoteError.self) { try await m.session.rename("b", to: "d/a", overwrite: false) }
        #expect(try await m.session.rename("b", to: "d/a", overwrite: true).size == 1)
        await #expect(throws: RemoteError(.invalidPath, "into itself")) {
            try await m.session.rename("d", to: "d/x", overwrite: false)
        }
        let a = try await m.session.stat("d/a")
        // A stale version refuses the delete.
        await #expect(throws: RemoteError.self) {
            try await m.session.remove("d/a", expected: WorkerVersion(type: .file, size: 99, mtime: a.mtime), known: nil)
        }
        #expect(try await m.session.remove("d/a", expected: a.version, known: nil) == 1)
        try m.write("d/new", "from a colleague")
        let d = try await m.session.stat("d")
        await #expect(throws: RemoteError(.refused, "unknown or changed entry")) {
            try await m.session.remove("d", expected: d.version, known: [:])
        }
        let n = try await m.session.stat("d/new")
        #expect(try await m.session.remove("d", expected: d.version, known: ["new": n.version]) == 1)
        #expect(!FileManager.default.fileExists(atPath: m.file("d")))
    }

    /// Plan 12 / M2: killing ssh (here: sftp-server) or the worker ends the
    /// session; the next call reconnects.
    @Test func recoversAfterKillingTransportOrWorker() async throws {
        let m = try LocalMount.start()
        defer { Task { await m.stop() } }
        try m.write("a", "x")
        _ = try await m.session.stat("a")
        let first = try #require(await m.session.processIDs)
        kill(first.transport, SIGKILL)
        await waitUntilGone(first.worker)
        #expect(kill(first.worker, 0) != 0)  // the worker went with it
        #expect(try await m.session.stat("a").kind == .file)
        let second = try #require(await m.session.processIDs)
        #expect(second.transport != first.transport)
        kill(second.worker, SIGKILL)
        await waitUntilGone(second.transport)
        #expect(kill(second.transport, 0) != 0)  // ssh is killed with the worker
        #expect(try await m.session.stat("a").kind == .file)
    }

    @Test func failingTransportReportsUnreachable() async throws {
        let m = try LocalMount.start(transport: TransportCommand(executable: "/usr/bin/false", arguments: [], environment: [:]))
        defer { Task { await m.stop() } }
        await #expect(throws: RemoteError.self) { try await m.session.stat("") }
        #expect(await m.session.state == .failed)
    }

    @Test func idleConnectionCloses() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var env = MountSession.Environment(
            worker: buildDirectory.appendingPathComponent("fernwerk-sftp").path,
            transport: { _ in TransportCommand(executable: "/usr/libexec/sftp-server", arguments: [], environment: [:]) },
            stateDirectory: dir.appendingPathComponent("state"))
        env.idleTimeout = .milliseconds(100)
        let s = MountSession(
            mount: Mount(name: "t", host: "local", path: dir.resolvingSymlinksInPath().path, label: nil, readOnly: false),
            environment: env)
        _ = try await s.stat("")
        let pids = try #require(await s.processIDs)
        try await Task.sleep(for: .seconds(17))
        #expect(await s.processIDs == nil)
        await waitUntilGone(pids.transport)
        #expect(kill(pids.transport, 0) != 0)
    }
}

final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var v: UInt64 = 0
    var value: UInt64 { lock.withLock { v } }
    func set(_ n: UInt64) { lock.withLock { v = n } }
}
