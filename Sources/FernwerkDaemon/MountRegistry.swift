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

/// Config and activation (plan 5, D14). A mount is active when its name and
/// host were activated by an explicit reload; a new mount or a changed host
/// waits for `fernwerk reload`. Other changes and removals apply at once. A
/// config error keeps the last good config.
public actor MountRegistry {
    public struct Entry: Sendable {
        public var mount: Mount
        public var effective: SSHEffectiveConfig?
        public var aliasError: String?
        /// `ssh -G` itself failed; the alias was not judged.
        public var sshFailed = false
    }

    let settingsFile: URL
    let stateDirectory: URL
    let sessionEnvironment: MountSession.Environment
    let domains: DomainManaging
    let sshConfig: @Sendable (String) -> String?
    private let log = Logger(subsystem: "de.schreck-thomas.fernwerk", category: "config")

    public private(set) var entries: [String: Entry] = [:]
    public private(set) var configError: String?
    private var activated: [String: String] = [:]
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
            let data = try Data(contentsOf: settingsFile)
            settings = try ConfigParser.parse(data)
            configError = nil
        } catch let e as ConfigError {
            configError = e.description
            log.error("config: \(e.description, privacy: .private)")
            return ReloadResult(activated: [], removed: [], error: e.description)
        } catch {
            // No config file: nothing configured, nothing removed.
            configError = nil
            settings = Settings(mounts: [])
            if !FileManager.default.fileExists(atPath: settingsFile.path) {
                return await apply(settings, activateAll: activateAll)
            }
            configError = L("The config file cannot be read.")
            return ReloadResult(activated: [], removed: [], error: configError)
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
                }
            } else {
                e.aliasError = L("ssh -G failed for this alias.")
                e.sshFailed = true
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
        if activateAll {
            for (name, e) in newEntries where e.aliasError == nil && activated[name] != e.mount.host {
                activated[name] = e.mount.host
                activatedNow.append(name)
            }
        }
        // An alias that no longer passes the check stays configured but
        // inactive. A failed `ssh -G` (a typo anywhere in the ssh config, a
        // timeout) says nothing about the alias: the mount is unusable until
        // it works again, but keeps its activation and its domain (audit B8).
        for (name, e) in newEntries where e.aliasError != nil && !e.sshFailed && activated[name] != nil {
            activated[name] = nil
            removed.append(name)
        }
        saveActivated()
        entries = newEntries
        order = settings.mounts.map(\.name)

        // Sessions follow the active set; a changed mount gets a new session.
        for (name, session) in sessions {
            let current = session.mount
            if !isActive(name) || newEntries[name]?.mount != current {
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
        guard let e = entries[name], e.aliasError == nil else { return false }
        return activated[name] == e.mount.host
    }

    /// The session of an active mount, created on first use.
    public func session(_ name: String) throws(RemoteError) -> MountSession {
        guard let e = entries[name] else { throw RemoteError(.unknownMount) }
        guard isActive(name) else { throw RemoteError(.pendingReload) }
        if let s = sessions[name] { return s }
        let s = MountSession(mount: e.mount, environment: sessionEnvironment)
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

    static func loadActivated(_ dir: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: activatedFile(dir)), data.count < 64 * 1024,
            let map = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        // Names become file names and aliases ssh arguments (audit B5).
        return map.filter { ConfigParser.isValidName($0.key) && SSHCommand.isValidAlias($0.value) }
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
