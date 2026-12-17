import FernwerkCore
import Foundation
import Testing

@testable import FernwerkDaemon

final class RecordingDomains: DomainManaging, @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []
    var removed: [String] { lock.withLock { names } }

    func add(_ mount: Mount) async throws {}
    func remove(_ name: String) async throws { lock.withLock { names.append(name) } }
    func signal(_ name: String) async {}
    func isEnabled(_ name: String) async -> Bool? { true }
    func setPaused(_ name: String, _ paused: Bool) async throws {}
    func isPaused(_ name: String) async -> Bool { false }
}

@Suite struct RegistryTests {
    func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-registry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func registry(_ dir: URL, _ domains: RecordingDomains, sshConfig: @escaping @Sendable (String) -> String?) -> MountRegistry {
        let env = MountSession.Environment(
            worker: "/usr/bin/false", transport: { _ in TransportCommand(executable: "/usr/bin/false", arguments: [], environment: [:]) },
            stateDirectory: dir)
        return MountRegistry(
            settingsFile: dir.appendingPathComponent("settings.json"), stateDirectory: dir, sessionEnvironment: env,
            domains: domains, sshConfig: sshConfig)
    }

    /// A failing `ssh -G` (a typo in the ssh config, a timeout) must not
    /// remove the domain with its database (audit B8).
    @Test func failedSSHConfigKeepsActivationAndDomain() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"mounts":[{"name":"a","host":"hosta"}]}"#.utf8).write(to: dir.appendingPathComponent("settings.json"))
        try Data(#"{"a":"hosta"}"#.utf8).write(to: dir.appendingPathComponent("activated.json"))
        let domains = RecordingDomains()
        let r = registry(dir, domains) { _ in nil }

        let result = await r.load(activateAll: false)
        #expect(result.removed.isEmpty && domains.removed.isEmpty)
        #expect(await !r.isActive("a"))
        #expect(MountRegistry.loadActivated(dir) == ["a": "hosta"])
    }

    /// Entries of the state file become file names in `domains.remove`
    /// (audit B5).
    @Test func ignoresInvalidActivationEntries() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"../../x":"h","ok":"-oProxyCommand=x","fine":"host"}"#.utf8)
            .write(to: dir.appendingPathComponent("activated.json"))
        #expect(MountRegistry.loadActivated(dir) == ["fine": "host"])

        let domains = RecordingDomains()
        let r = registry(dir, domains) { _ in nil }
        await r.load(activateAll: false)
        #expect(domains.removed == ["fine"])
    }
}
