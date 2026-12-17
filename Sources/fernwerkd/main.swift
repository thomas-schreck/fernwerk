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

    func remove(_ name: String) async throws {
        let domains = try await NSFileProviderManager.domains()
        guard let d = domains.first(where: { $0.identifier.rawValue == name }) else { return }
        // Keeps local changes that were not uploaded (plan 5).
        _ = try await NSFileProviderManager.remove(d, mode: .preserveDirtyUserData)
    }

    func signal(_ name: String) async {
        guard let d = try? await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == name }),
            let m = NSFileProviderManager(for: d)
        else { return }
        try? await m.signalEnumerator(for: .workingSet)
    }

    func isEnabled(_ name: String) async -> Bool? {
        guard let d = try? await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == name }) else {
            return nil
        }
        return d.userEnabled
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
let registry = MountRegistry(
    settingsFile: FernwerkPaths.settingsFile(), stateDirectory: support, sessionEnvironment: sessionEnvironment,
    domains: FileProviderDomains())
let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
let daemon = Daemon(registry: registry, version: version)
signal(SIGPIPE, SIG_IGN)
Task { await daemon.run(settingsDirectory: FernwerkPaths.configDirectory()) }
withExtendedLifetime(daemon) { dispatchMain() }
