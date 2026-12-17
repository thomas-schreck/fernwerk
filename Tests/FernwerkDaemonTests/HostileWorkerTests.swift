import FernwerkCore
import Foundation
import Testing

@testable import FernwerkDaemon

/// The daemon treats the worker as compromised (plan 4.2): every reply is
/// checked against its request, anything unexpected ends the session.
@Suite struct HostileWorkerTests {
    func connect(_ mode: String, metadataTimeout: Duration = .seconds(45)) async throws -> WorkerConnection {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-hostile-\(UUID().uuidString)")
        let probe = buildDirectory.appendingPathComponent("fernwerk-probe").path
        try "#!/bin/sh\nexec '\(probe)' hostile-\(mode)\n".write(to: script, atomically: true, encoding: .utf8)
        chmod(script.path, 0o755)
        defer { try? FileManager.default.removeItem(at: script) }
        var t = WorkerConnection.Timeouts()
        t.metadata = metadataTimeout
        let (c, home) = try await WorkerConnection.start(
            worker: script.path, transport: TransportCommand(executable: "/bin/cat", arguments: [], environment: [:]),
            timeouts: t)
        #expect(home == "/srv")
        return c
    }

    @Test(arguments: ["unknown-id", "wrong-kind", "descriptor", "garbage", "trailing", "too-many-entries"])
    func endsSession(_ mode: String) async throws {
        let c = try await connect(mode)
        let request: WorkerRequest = mode == "too-many-entries" ? .list(path: "/srv") : .lstat(path: "/srv/x")
        await #expect(throws: WorkerFailure.self) { try await c.call(request) }
        #expect(c.isEnded)
        await waitUntilGone(c.workerPID)
        #expect(kill(c.workerPID, 0) != 0)
    }

    @Test func listingAboveTheLimitEndsSession() async throws {
        let c = try await connect("endless-listing")
        await #expect(throws: WorkerFailure(.protocolViolation, "listing above 100000 entries")) {
            try await c.call(.list(path: "/srv"))
        }
    }

    @Test func silentWorkerTimesOut() async throws {
        let c = try await connect("silent", metadataTimeout: .milliseconds(500))
        let start = ContinuousClock.now
        await #expect(throws: WorkerFailure(.timeout, "worker did not answer")) { try await c.call(.lstat(path: "/srv")) }
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    /// Names and links from a hostile worker are filtered as from a hostile server.
    @Test func hostileNamesAreHidden() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-state-\(UUID().uuidString)")
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-hostile-\(UUID().uuidString)")
        try "#!/bin/sh\nexec '\(buildDirectory.appendingPathComponent("fernwerk-probe").path)' hostile-hostile-names\n"
            .write(to: script, atomically: true, encoding: .utf8)
        chmod(script.path, 0o755)
        defer {
            try? FileManager.default.removeItem(at: script)
            try? FileManager.default.removeItem(at: dir)
        }
        let s = MountSession(
            mount: Mount(name: "h", host: "local", path: "/srv", label: nil, readOnly: false),
            environment: MountSession.Environment(
                worker: script.path, transport: { _ in TransportCommand(executable: "/bin/cat", arguments: [], environment: [:]) },
                stateDirectory: dir))
        let result = try await s.listDirectory("")
        #expect(result.entries.map(\.name) == ["ok"])
        #expect(result.hidden == 8)
        await s.close()
    }
}
