import FernwerkCore
import FernwerkDaemon
import FileProvider
import Foundation
import os

/// File Provider domains through NSFileProviderManager (plan 5, 9).
struct FileProviderDomains: DomainManaging {
    func domain(_ m: Mount) -> NSFileProviderDomain {
        NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(m.name), displayName: m.displayName)
    }

    func add(_ mount: Mount) async throws {
        try await NSFileProviderManager.add(domain(mount))
    }

    static var group: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: XPCNames.appGroup)?
            .appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    func remove(_ name: String) async throws {
        let domains = try await NSFileProviderManager.domains()
        if let d = domains.first(where: { $0.identifier.rawValue == name }) {
            // Keeps local changes that were not uploaded (plan 5).
            if let preserved = try await NSFileProviderManager.remove(d, mode: .preserveDirtyUserData) {
                log.notice("domain \(name, privacy: .public) removed; unsynced files kept in \(preserved.path, privacy: .private)")
            }
        }
        if let group = Self.group {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: group.appendingPathComponent("Items/\(name).sqlite\(suffix)"))
            }
            try? FileManager.default.removeItem(at: group.appendingPathComponent("Refresh/\(name)"))
        }
    }

    /// Manual refresh (plan 9.6): a new generation in the app group, then
    /// the working set is signalled; the extension re-lists what it has seen.
    func signal(_ name: String) async {
        if let group = Self.group {
            let dir = group.appendingPathComponent("Refresh", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? Data(UUID().uuidString.utf8).write(to: dir.appendingPathComponent(name), options: .atomic)
        }
        guard let d = try? await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == name }),
            let m = NSFileProviderManager(for: d)
        else { return }
        do { try await m.signalEnumerator(for: .workingSet) } catch {
            log.error("signal \(name, privacy: .public) failed: \((error as NSError).code, privacy: .public)")
        }
    }

    func isEnabled(_ name: String) async -> Bool? {
        guard let d = try? await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == name }) else {
            return nil
        }
        return d.userEnabled
    }

    func setPaused(_ name: String, _ paused: Bool) async throws {
        guard let d = try await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == name }),
            let m = NSFileProviderManager(for: d)
        else { throw RemoteError(.unknownMount) }
        if paused {
            // Shown by the Finder; not temporary, so it lasts until "Resume".
            try await m.disconnect(reason: L("Paused in Fernwerk"), options: [])
        } else {
            try await m.reconnect()
        }
    }

    func isPaused(_ name: String) async -> Bool {
        (try? await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == name }))??.isDisconnected ?? false
    }
}

let log = Logger(subsystem: "de.schreck-thomas.fernwerk", category: "daemon")
// launchd starts BundleProgram with a relative argv[0]: ask the kernel.
var pathBuffer = [CChar](repeating: 0, count: 4096)
let pathLength = proc_pidpath(getpid(), &pathBuffer, UInt32(pathBuffer.count))
guard pathLength > 0 else { fatalError("fernwerkd: own path unknown") }
let executable = URL(fileURLWithPath: String(cString: pathBuffer))
// The worker is the daemon's sibling in Contents/MacOS.
let worker = executable.deletingLastPathComponent().appendingPathComponent("fernwerk-sftp").path
let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
    "Library/Application Support/fernwerk", isDirectory: true)
// ssh gets the daemon's environment from launchd (SSH_AUTH_SOCK, S3).
let environment = ProcessInfo.processInfo.environment
var sessionEnvironment = MountSession.Environment(
    worker: worker,
    transport: { mount in
        TransportCommand(
            executable: SSHCommand.executable, arguments: SSHCommand.sftpArguments(alias: mount.host) ?? [],
            environment: environment)
    },
    stateDirectory: support)
sessionEnvironment.sshConfig = MountRegistry.runSSHG
let registry = MountRegistry(
    settingsFile: FernwerkPaths.settingsFile(), stateDirectory: support, sessionEnvironment: sessionEnvironment,
    domains: FileProviderDomains())
let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
let daemon = Daemon(registry: registry, version: version)
signal(SIGPIPE, SIG_IGN)
Task { await daemon.run(settingsDirectory: FernwerkPaths.configDirectory()) }
withExtendedLifetime(daemon) { dispatchMain() }
