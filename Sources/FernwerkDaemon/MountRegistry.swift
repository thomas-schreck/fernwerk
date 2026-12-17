import FernwerkCore
import Foundation
import os

/// File Provider domains, one per active mount. fernwerkd uses
/// NSFileProviderManager (M3); tests record the calls.
public protocol DomainManaging: Sendable {
    func add(_ mount: Mount) async throws
    func remove(_ name: String) async throws
    func signal(_ name: String) async
    /// nil if unknown; false if the user disabled the extension.
    func isEnabled(_ name: String) async -> Bool?
    /// "Pause syncing": disconnects the domain, or reconnects it.
    func setPaused(_ name: String, _ paused: Bool) async throws
    func isPaused(_ name: String) async -> Bool
}

/// Config and activation (plan 5, D14). A mount is active when its name, its
/// host alias and the alias's target (`user@hostname:port` from `ssh -G`)
/// were activated by an explicit reload; a new mount, a changed host or a
/// changed target waits for `fernwerk reload` (audit B3). Other changes and removals apply at once. A
/// config error keeps the last good config.
public actor MountRegistry {
    /// What an explicit reload approved for a mount.
    struct Activation: Codable, Equatable, Sendable {
        var alias: String
        /// nil only in state written before targets were bound.
        var target: String?
    }

    public struct Entry: Sendable {
        public var mount: Mount
        public var effective: SSHEffectiveConfig?
        public var aliasError: String?
        /// Unusable for now, but no reason to remove the mount: `ssh -G`
        /// failed, or a proxy or no target in this network.
        public var keepsActivation = false
    }

    let settingsFile: URL
    let stateDirectory: URL
    let sessionEnvironment: MountSession.Environment
    let domains: DomainManaging
    let sshConfig: @Sendable (String) -> String?
    private let log = Logger(subsystem: "de.schreck-thomas.fernwerk", category: "config")

    public private(set) var entries: [String: Entry] = [:]
    public private(set) var configError: String?
    private var activated: [String: Activation] = [:]
    private var sessions: [String: MountSession] = [:]
    private var order: [String] = []

    public init(
        settingsFile: URL, stateDirectory: URL, sessionEnvironment: MountSession.Environment, domains: DomainManaging,
        sshConfig: @escaping @Sendable (String) -> String? = MountRegistry.runSSHG
    ) {
        self.settingsFile = settingsFile
        self.stateDirectory = stateDirectory
        self.sessionEnvironment = sessionEnvironment
        self.domains = domains
        self.sshConfig = sshConfig
        activated = Self.loadActivated(stateDirectory)
    }

    // MARK: Loading

    /// Reads the config. `activateAll` is an explicit reload (D14).
    @discardableResult
    public func load(activateAll: Bool) async -> ReloadResult {
        let settings: Settings
        do {
            guard let data = try ConfigParser.readFile(settingsFile) else {
                // Editors that save by deleting and writing anew leave a
                // moment without the file: that must not remove every
                // domain. Removing all mounts takes an empty "mounts" list.
                guard activated.isEmpty else {
                    configError = L("The config file is missing.")
                    return ReloadResult(activated: [], removed: [], error: configError)
                }
                configError = nil
                return await apply(Settings(mounts: []), activateAll: activateAll)
            }
            settings = try ConfigParser.parse(data)
            configError = nil
        } catch {
            configError = error.description
            log.error("config: \(error.description, privacy: .private)")
            return ReloadResult(activated: [], removed: [], error: error.description)
        }
        return await apply(settings, activateAll: activateAll)
    }

    private func apply(_ settings: Settings, activateAll: Bool) async -> ReloadResult {
        var newEntries: [String: Entry] = [:]
        for m in settings.mounts {
            var e = Entry(mount: m)
            if let output = sshConfig(m.host) {
                e.effective = SSHEffectiveConfig(sshGOutput: output)
                let userConfig = (try? String(contentsOf: Self.sshUserConfig, encoding: .utf8)) ?? ""
                if !AliasCheck.isDefined(alias: m.host, sshG: output, userConfig: userConfig) {
                    e.aliasError = L("The host alias is not defined in ~/.ssh/config.")
                } else if e.effective?.usesProxy == true {
                    // Often only in some networks (Match exec): the mount
                    // waits, it is not removed (review of D27).
                    e.aliasError = L("ProxyJump and ProxyCommand are not supported.")
                    e.keepsActivation = true
                } else if e.effective?.target == nil {
                    e.aliasError = L("ssh -G names no user and host for this alias.")
                    e.keepsActivation = true
                }
            } else {
                e.aliasError = L("ssh -G failed for this alias.")
                e.keepsActivation = true
            }
            newEntries[m.name] = e
        }
        var activatedNow: [String] = []
        var removed: [String] = []
        // Removed from the config: deactivate at once.
        for name in activated.keys where newEntries[name] == nil {
            activated[name] = nil
            removed.append(name)
        }
        // State from before targets were bound: adopt the current target once.
        for (name, e) in newEntries where e.aliasError == nil {
            if let a = activated[name], a.alias == e.mount.host, a.target == nil {
                activated[name]?.target = e.effective?.target
            }
        }
        if activateAll {
            for (name, e) in newEntries where e.aliasError == nil {
                let approved = Activation(alias: e.mount.host, target: e.effective?.target)
                if activated[name] != approved {
                    activated[name] = approved
                    activatedNow.append(name)
                }
            }
        }
        // An alias that no longer passes the check stays configured but
        // inactive. A failed `ssh -G` (a typo anywhere in the ssh config, a
        // timeout) says nothing about the alias: the mount is unusable until
        // it works again, but keeps its activation and its domain (audit B8).
        for (name, e) in newEntries where e.aliasError != nil && !e.keepsActivation && activated[name] != nil {
            activated[name] = nil
            removed.append(name)
        }
        saveActivated()
        entries = newEntries
        order = settings.mounts.map(\.name)

        // Sessions follow the active set; a changed mount gets a new session.
        for (name, session) in sessions {
            let current = session.mount
            // A reload that accepted a new target needs a session that
            // expects it (review of D27).
            if !isActive(name) || newEntries[name]?.mount != current || session.expectedTarget != activated[name]?.target {
                await session.close()
                sessions[name] = nil
            }
        }
        for name in removed {
            do { try await domains.remove(name) } catch {
                log.error("removing domain \(name, privacy: .public): \(error.localizedDescription, privacy: .private)")
            }
            Self.removeState(stateDirectory, name)
        }
        for name in order where isActive(name) {
            guard let e = newEntries[name] else { continue }
            do { try await domains.add(e.mount) } catch {
                log.error("adding domain \(name, privacy: .public): \(error.localizedDescription, privacy: .private)")
            }
        }
        log.info("config loaded: \(newEntries.count) mounts, \(self.activated.count) active")
        return ReloadResult(activated: activatedNow.sorted(), removed: removed.sorted(), error: nil)
    }

    public func isActive(_ name: String) -> Bool {
        guard let e = entries[name], e.aliasError == nil, let a = activated[name] else { return false }
        return a.alias == e.mount.host && a.target != nil && a.target == e.effective?.target
    }

    /// The alias still names the activated host, but it now leads elsewhere.
    func targetChanged(_ name: String) -> Bool {
        guard let e = entries[name], e.aliasError == nil, let a = activated[name], a.alias == e.mount.host else {
            return false
        }
        return a.target != e.effective?.target
    }

    /// The session of an active mount, created on first use.
    public func session(_ name: String) throws(RemoteError) -> MountSession {
        guard let e = entries[name] else { throw RemoteError(.unknownMount) }
        guard isActive(name) else { throw RemoteError(.pendingReload) }
        if let s = sessions[name] { return s }
        let s = MountSession(mount: e.mount, environment: sessionEnvironment, expectedTarget: activated[name]?.target)
        sessions[name] = s
        return s
    }

    public func activeMounts() -> [Mount] {
        order.compactMap { isActive($0) ? entries[$0]?.mount : nil }
    }

    public func status() async -> [MountStatus] {
        var out: [MountStatus] = []
        for name in order {
            guard let e = entries[name] else { continue }
            let active = isActive(name)
            var state = "idle"
            var lastError = e.aliasError
            if targetChanged(name) { lastError = L("The ssh target of this alias changed. Run fernwerk reload to accept it.") }
            var ssh: String?
            if let s = sessions[name] {
                state = await s.state.rawValue
                if let err = await s.lastError { lastError = err.description }
                ssh = await s.lastStderr.last.map(SSHStderr.display)
            }
            var status = MountStatus(
                name: name, label: DisplayPolicy.sanitize(e.mount.displayName), host: e.mount.host,
                effective: e.effective?.summary, path: e.mount.path, readOnly: e.mount.readOnly,
                activation: active ? .active : .pendingReload, state: state,
                lastError: lastError.map { DisplayPolicy.sanitize($0) }, sshMessage: ssh)
            status.paused = active ? await domains.isPaused(name) : false
            out.append(status)
        }
        return out
    }

    public func connectingMounts() async -> [String] {
        var out: [String] = []
        for (name, s) in sessions where await s.state == .connecting { out.append(name) }
        return out.sorted()
    }

    public func closeAll() async {
        for s in sessions.values { await s.close() }
        sessions.removeAll()
    }

    // MARK: ssh -G

    static var sshUserConfig: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config")
    }

    /// `ssh -G -- <alias>`: local, opens no connection. nil on failure.
    @Sendable public static func runSSHG(_ alias: String) -> String? {
        guard let args = SSHCommand.effectiveConfigArguments(alias: alias) else { return nil }
        return runProcess(SSHCommand.executable, args, timeout: 5)
    }

    /// A short-lived local process with a time limit; stdout if it exited 0.
    static func runProcess(_ executable: String, _ args: [String], timeout: TimeInterval) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let box = DataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            box.data = out.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        if group.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            return nil
        }
        p.waitUntilExit()
        let data = box.data
        guard p.terminationStatus == 0, data.count < 1 << 20 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: State

    private static func activatedFile(_ dir: URL) -> URL { dir.appendingPathComponent("activated.json") }

    static func loadActivated(_ dir: URL) -> [String: Activation] {
        guard let data = try? Data(contentsOf: activatedFile(dir)), data.count < 64 * 1024 else { return [:] }
        var map: [String: Activation]
        if let current = try? JSONDecoder().decode([String: Activation].self, from: data) {
            map = current
        } else if let old = try? JSONDecoder().decode([String: String].self, from: data) {
            map = old.mapValues { Activation(alias: $0, target: nil) }
        } else {
            return [:]
        }
        // Names become file names and aliases ssh arguments (audit B5).
        return map.filter { ConfigParser.isValidName($0.key) && SSHCommand.isValidAlias($0.value.alias) }
    }

    private func saveActivated() {
        try? FileManager.default.createDirectory(
            at: stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = XPCCoding.encode(activated) { try? data.write(to: Self.activatedFile(stateDirectory), options: .atomic) }
    }

    static func removeState(_ dir: URL, _ name: String) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(name).temporary.json"))
    }
}

final class DataBox: @unchecked Sendable {
    var data = Data()
}
