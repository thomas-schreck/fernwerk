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
        #expect(MountRegistry.loadActivated(dir) == ["a": .init(alias: "hosta", target: nil)])
    }

    /// Entries of the state file become file names in `domains.remove`
    /// (audit B5).
    @Test func ignoresInvalidActivationEntries() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"../../x":"h","ok":"-oProxyCommand=x","fine":"host"}"#.utf8)
            .write(to: dir.appendingPathComponent("activated.json"))
        #expect(MountRegistry.loadActivated(dir) == ["fine": .init(alias: "host", target: nil)])

        try Data(#"{"mounts":[]}"#.utf8).write(to: dir.appendingPathComponent("settings.json"))
        let domains = RecordingDomains()
        let r = registry(dir, domains) { _ in nil }
        await r.load(activateAll: false)
        #expect(domains.removed == ["fine"])
    }

    /// Activation binds where the alias leads (audit B3): a changed HostName
    /// waits for a reload and removes nothing.
    @Test func changedTargetWaitsForReload() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"mounts":[{"name":"a","host":"hosta"}]}"#.utf8).write(to: dir.appendingPathComponent("settings.json"))
        let output = Locked("user alice\nhostname h1.example\nport 22\n")
        let domains = RecordingDomains()
        let r = registry(dir, domains) { _ in output.value }

        #expect(await r.load(activateAll: true).activated == ["a"])
        #expect(await r.isActive("a"))

        output.value = "user alice\nhostname h2.example\nport 22\n"
        await r.load(activateAll: false)
        #expect(await !r.isActive("a"))
        #expect(domains.removed.isEmpty)
        #expect(await r.status().first?.lastError?.contains("reload") == true)
        do {
            _ = try await r.session("a")
            Issue.record("session of a mount with a changed target")
        } catch { #expect(error.code == .pendingReload) }

        #expect(await r.load(activateAll: true).activated == ["a"])
        #expect(await r.isActive("a"))
    }

    /// State written before targets were bound adopts the current target.
    @Test func oldActivationAdoptsTarget() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"mounts":[{"name":"a","host":"hosta"}]}"#.utf8).write(to: dir.appendingPathComponent("settings.json"))
        try Data(#"{"a":"hosta"}"#.utf8).write(to: dir.appendingPathComponent("activated.json"))
        let r = registry(dir, RecordingDomains()) { _ in "user alice\nhostname h1.example\nport 2222\n" }
        await r.load(activateAll: false)
        #expect(await r.isActive("a"))
        #expect(MountRegistry.loadActivated(dir) == ["a": .init(alias: "hosta", target: "alice@h1.example:2222")])
    }

    /// A jump host or proxy command does not get the pinned options (B10).
    @Test func proxyIsRefused() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"mounts":[{"name":"a","host":"hosta"},{"name":"b","host":"hostb"}]}"#.utf8)
            .write(to: dir.appendingPathComponent("settings.json"))
        let r = registry(dir, RecordingDomains()) { alias in
            alias == "hosta"
                ? "user alice\nhostname h1.example\nport 22\nproxyjump jump\n"
                : "user alice\nhostname h2.example\nport 22\nproxycommand nc %h %p\n"
        }
        #expect(await r.load(activateAll: true).activated.isEmpty)
        #expect(await !r.isActive("a"))
        #expect(await !r.isActive("b"))
    }

    /// A proxy only in some networks (Match exec) makes the mount wait; it
    /// does not remove it (review of D27).
    @Test func proxyLaterKeepsTheMount() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"mounts":[{"name":"a","host":"hosta"}]}"#.utf8).write(to: dir.appendingPathComponent("settings.json"))
        let output = Locked("user alice\nhostname h1.example\nport 22\n")
        let domains = RecordingDomains()
        let r = registry(dir, domains) { _ in output.value }
        #expect(await r.load(activateAll: true).activated == ["a"])
        output.value = "user alice\nhostname h1.example\nport 22\nproxyjump bastion\n"
        await r.load(activateAll: false)
        #expect(await !r.isActive("a"))
        #expect(domains.removed.isEmpty)
        output.value = "user alice\nhostname h1.example\nport 22\n"
        await r.load(activateAll: false)
        #expect(await r.isActive("a"))
    }

    /// After a reload that accepts a new target, the session expects it.
    @Test func reloadRenewsTheSession() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"mounts":[{"name":"a","host":"hosta"}]}"#.utf8).write(to: dir.appendingPathComponent("settings.json"))
        let output = Locked("user alice\nhostname h1.example\nport 22\n")
        let r = registry(dir, RecordingDomains()) { _ in output.value }
        await r.load(activateAll: true)
        let first = try await r.session("a")
        output.value = "user alice\nhostname h2.example\nport 22\n"
        await r.load(activateAll: true)
        let second = try await r.session("a")
        #expect(first !== second)
        #expect(await second.expectedTarget == "alice@h2.example:22")
    }

    /// An editor that deletes and rewrites the file must not remove every
    /// domain.
    @Test func missingConfigKeepsActiveMounts() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("settings.json")
        try Data(#"{"mounts":[{"name":"a","host":"hosta"}]}"#.utf8).write(to: file)
        let domains = RecordingDomains()
        let r = registry(dir, domains) { _ in "user alice\nhostname h1.example\nport 22\n" }
        await r.load(activateAll: true)
        try FileManager.default.removeItem(at: file)
        #expect(await r.load(activateAll: false).error != nil)
        #expect(domains.removed.isEmpty)
        #expect(await r.isActive("a"))
    }

    /// The session checks the target again right before it connects.
    @Test func sessionRefusesAChangedTarget() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var env = MountSession.Environment(
            worker: "/usr/bin/false", transport: { _ in TransportCommand(executable: "/usr/bin/false", arguments: [], environment: [:]) },
            stateDirectory: dir)
        env.sshConfig = { _ in "user alice\nhostname elsewhere.example\nport 22\n" }
        let s = MountSession(
            mount: Mount(name: "a", host: "hosta", path: "/srv", label: nil, readOnly: false), environment: env,
            expectedTarget: "alice@h1.example:22")
        do {
            _ = try await s.listDirectory("")
            Issue.record("connected to a changed target")
        } catch let e as RemoteError { #expect(e.code == .pendingReload) }
        #expect(await s.state == .failed)
    }
}

final class Locked<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}
