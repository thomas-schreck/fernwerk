import FernwerkCore
import Foundation

/// `fernwerk doctor` (plan 10.1), run inside the daemon so it sees the
/// daemon's environment (agent socket) and sessions. No remote commands:
/// the SFTP check is INIT, REALPATH, LSTAT and OPENDIR of the root.
enum Doctor {
    static func run(registry: MountRegistry, mount: String?) async -> [DoctorCheck] {
        var checks: [DoctorCheck] = []
        if let e = await registry.configError {
            checks.append(DoctorCheck(L("Config"), .failed, e))
        } else {
            checks.append(DoctorCheck(L("Config"), .ok, registry.settingsFile.path))
        }
        checks.append(contentsOf: agentChecks())
        let entries = await registry.entries
        let names = entries.keys.sorted().filter { mount == nil || $0 == mount }
        if let mount, names.isEmpty {
            checks.append(DoctorCheck(L("Mount"), .failed, L("No mount named %@.", mount)))
        }
        for name in names {
            guard let e = entries[name] else { continue }
            checks.append(contentsOf: await mountChecks(e, registry: registry))
        }
        return checks
    }

    static func agentChecks() -> [DoctorCheck] {
        guard let sock = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !sock.isEmpty else {
            return [
                DoctorCheck(
                    L("SSH agent"), .warning, L("SSH_AUTH_SOCK is not set; IdentityAgent in ~/.ssh/config can provide one."))
            ]
        }
        var st = Darwin.stat()
        guard lstat(sock, &st) == 0, st.st_mode & S_IFMT == S_IFSOCK else {
            return [DoctorCheck(L("SSH agent"), .failed, L("The agent socket does not exist."))]
        }
        // `ssh-add -l` exits 1 when the agent holds no keys; only the count is shown.
        let output = MountRegistry.runProcess("/usr/bin/ssh-add", ["-l"], timeout: 5)
        let keys = output.map { $0.split(separator: "\n").count } ?? 0
        return [
            DoctorCheck(
                L("SSH agent"), keys > 0 ? .ok : .warning,
                keys > 0 ? L("%ld keys in the agent", keys) : L("The agent holds no keys (or asks on use)."))
        ]
    }

    static func mountChecks(_ e: MountRegistry.Entry, registry: MountRegistry) async -> [DoctorCheck] {
        let name = e.mount.name
        var checks: [DoctorCheck] = []
        let title = L("Mount %@", name)
        if let alias = e.aliasError {
            checks.append(DoctorCheck(title, .failed, alias))
            return checks
        }
        checks.append(
            DoctorCheck(
                title + " – ssh", .info,
                L(
                    "%@ via %@; options set by Fernwerk: %@", e.effective?.summary ?? "?", e.mount.host,
                    SSHCommand.pinnedOptions.map { "\($0.0)=\($0.1)" }.joined(separator: ", "))))
        guard await registry.isActive(name) else {
            checks.append(DoctorCheck(title, .warning, L("pending: run `fernwerk reload` to activate")))
            return checks
        }
        if let enabled = await registry.domains.isEnabled(name), !enabled {
            checks.append(
                DoctorCheck(
                    title, .failed,
                    L("The File Provider is disabled: System Settings → General → Login Items & Extensions → File Providers.")))
        }
        do {
            let session = try await registry.session(name)
            let (root, count) = try await session.check()
            checks.append(DoctorCheck(title + " – SFTP", .ok, L("root %@, %ld entries", root, count)))
        } catch {
            var detail = error.description
            if let s = try? await registry.session(name), let line = await s.lastStderr.last {
                detail += " – " + SSHStderr.display(line)
            }
            checks.append(DoctorCheck(title + " – SFTP", .failed, detail))
        }
        return checks
    }
}
