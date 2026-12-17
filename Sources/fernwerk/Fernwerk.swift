import ArgumentParser
import FernwerkCore
import Foundation

/// The command line tool in Fernwerk.app/Contents/MacOS (plan 10.1).
/// Exit codes: 0 ok, 1 runtime error, 2 usage error, 3 daemon unreachable.
@main
struct Fernwerk: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "fernwerk",
        abstract: "Remote folders over SFTP in the Finder.",
        version: Version.appVersion,
        subcommands: [
            Status.self, Reload.self, Refresh.self, Doctor.self, Cancel.self, Pause.self, Resume.self, Open.self, Log.self, Version.self,
            InstallCLI.self,
        ])

    /// ArgumentParser exits 64 on usage errors; the plan says 2.
    static func main() {
        do {
            var command = try parseAsRoot()
            try command.run()
        } catch {
            let code = exitCode(for: error)
            if code == .validationFailure {
                FileHandle.standardError.write(Data((fullMessage(for: error) + "\n").utf8))
                Darwin.exit(2)
            }
            exit(withError: error)
        }
    }
}

/// Errors as `fernwerk: <message>` on stderr with the plan's exit codes.
func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("fernwerk: \(message)\n".utf8))
    exit(code)
}

func control<T: Decodable>(
    _ type: T.Type, timeout: TimeInterval = 30, _ body: (ControlXPC, @escaping @Sendable (Data?, Data?) -> Void) -> Void
) -> T {
    do {
        return try ControlClient().call(type, timeout: timeout, body)
    } catch {
        switch error {
        case .unreachable, .timeout: fail(error.description, code: 3)
        case .remote: fail(error.description)
        }
    }
}

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Mounts, connections and transfers.")
    @Flag(help: "JSON output.") var json = false

    func run() {
        let s = control(DaemonStatus.self) { c, r in c.status(reply: r) }
        if json {
            let e = JSONEncoder()
            e.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: (try? e.encode(s)) ?? Data(), as: UTF8.self))
            return
        }
        print("fernwerkd \(s.version)")
        if let e = s.configError { print(L("config error: %@", e)) }
        if s.mounts.isEmpty { print(L("No mounts configured.")) }
        for m in s.mounts {
            var line = "\(m.name)  \(m.label)  \(m.effective ?? m.host)\(m.path.map { ":" + $0 } ?? "")"
            line += "  " + (m.activation == .active ? m.state : L("pending: reload to activate"))
            if m.readOnly { line += "  " + L("read-only") }
            if m.paused { line += "  " + L("paused") }
            print(line)
            if let e = m.lastError { print("  " + L("error: %@", e)) }
            if let ssh = m.sshMessage { print("  ssh: " + ssh) }
        }
        for t in s.transfers {
            let pct = t.total > 0 ? Int(Double(t.done) / Double(t.total) * 100) : 0
            let id = t.cancellable ? String(t.token.prefix(8)).lowercased() : "--------"
            print("\(t.upload ? "↑" : "↓") \(id)  \(t.mount)  \(t.name)  \(pct)%")
        }
    }
}

struct Reload: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Re-read the config and activate new mounts.")

    func run() {
        let r = control(ReloadResult.self) { c, r in c.reload(reply: r) }
        if let e = r.error { fail(L("config error: %@", e)) }
        for n in r.activated { print(L("activated: %@", n)) }
        for n in r.removed { print(L("removed: %@", n)) }
        if r.activated.isEmpty && r.removed.isEmpty { print(L("No changes.")) }
    }
}

struct Refresh: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Re-list the folders the Finder has seen.")
    @Argument(help: "Mount name; all mounts if omitted.") var mount: String?

    func run() {
        let names = control([String].self) { c, r in c.refresh(mount, reply: r) }
        for n in names { print(L("refreshing: %@", n)) }
    }
}

struct Cancel: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Cancel a transfer (id from `fernwerk status`), or all with --all.",
        discussion: "A new file stays on the Mac, not synced, until it changes. Uploads that replace a file cannot be cancelled.")
    @Argument(help: "The transfer's id or its start.") var id: String?
    @Flag(help: "Cancel every transfer.") var all = false

    func validate() throws {
        guard all != (id != nil) else { throw ValidationError(L("Give a transfer id or --all.")) }
    }

    func run() {
        var token: String?
        if let id {
            let matches = control(DaemonStatus.self) { c, r in c.status(reply: r) }.transfers
                .filter { $0.cancellable && $0.token.lowercased().hasPrefix(id.lowercased()) }
            guard matches.count == 1 else { fail(matches.isEmpty ? L("no such transfer") : L("id is not unique")) }
            token = matches[0].token
        }
        let n = control(Int.self) { c, r in c.cancelTransfer(token, reply: r) }
        print(L("cancelled: %ld", n))
    }
}

struct Pause: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Pause syncing a mount: stops its transfers until `fernwerk resume`.")
    @Argument(help: "Mount name.") var mount: String

    func run() {
        _ = control(Bool.self) { c, r in c.pause(mount, paused: true, reply: r) }
        print(L("%@ paused.", mount))
    }
}

struct Resume: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Resume syncing a paused mount.")
    @Argument(help: "Mount name.") var mount: String

    func run() {
        _ = control(Bool.self) { c, r in c.pause(mount, paused: false, reply: r) }
        print(L("%@ resumed.", mount))
    }
}

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Check config, agent, ssh and the SFTP session.")
    @Argument(help: "Mount name; all mounts if omitted.") var mount: String?

    func run() throws {
        let checks = control([DoctorCheck].self, timeout: 180) { c, r in c.doctor(mount, reply: r) }
        var failed = false
        for c in checks {
            let mark =
                switch c.result {
                case .ok: "✓"
                case .warning: "!"
                case .failed: "✗"
                case .info: "·"
                }
            if c.result == .failed { failed = true }
            print("\(mark) \(c.title)\(c.detail.isEmpty ? "" : ": " + c.detail)")
        }
        if failed { throw ExitCode(1) }
    }
}

struct Open: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Open a mount in the Finder.")
    @Argument(help: "Mount name; the first mount if omitted.") var mount: String?

    func run() {
        let s = control(DaemonStatus.self) { c, r in c.status(reply: r) }
        guard let m = s.mounts.first(where: { mount == nil || $0.name == mount }) else {
            fail(L("No mount named %@.", mount ?? "?"))
        }
        // The domain's folder under ~/Library/CloudStorage is named by the
        // system; it carries the domain identifier in an extended attribute.
        let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/CloudStorage")
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        let wanted = Array("de.schreck-thomas.fernwerk.provider/\(m.name)".utf8)
        func domainID(_ folder: String) -> [UInt8] {
            let path = base.appendingPathComponent(folder).path
            var buffer = [UInt8](repeating: 0, count: 256)
            let n = getxattr(path, "com.apple.file-provider-domain-id", &buffer, buffer.count, 0, XATTR_NOFOLLOW)
            return n > 0 ? Array(buffer.prefix(n)) : []
        }
        // Only a real folder that is no package: the attribute can be set on
        // anything by any process of the user, and `open` would start an
        // application, a .command file or follow a symlink (audit D4).
        func isPlainFolder(_ folder: String) -> Bool {
            let url = base.appendingPathComponent(folder)
            var st = stat()
            guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, url.pathExtension.isEmpty else { return false }
            return (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == false
        }
        guard let folder = folders.sorted().first(where: { domainID($0) == wanted && isPlainFolder($0) }) else {
            fail(L("The mount %@ is not in the Finder yet.", m.name))
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["--", base.appendingPathComponent(folder).path]
        try? p.run()
        p.waitUntilExit()
    }
}

struct Log: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show Fernwerk's log.")
    @Flag(name: .shortAndLong, help: "Follow the log.") var follow = false

    func run() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        let predicate = "subsystem == \"de.schreck-thomas.fernwerk\""
        p.arguments = follow ? ["stream", "--predicate", predicate] : ["show", "--last", "1h", "--predicate", predicate]
        try p.run()
        p.waitUntilExit()
    }
}

struct Version: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show the versions of Fernwerk and fernwerkd.")

    /// Where this tool really is, from the kernel. Not argv[0]: started
    /// through PATH that is just "fernwerk", which resolves against the
    /// working directory (audit D2).
    static var executable: URL? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(getpid(), &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath()
    }

    /// The CLI lives in Fernwerk.app/Contents/Helpers; the version is the app's.
    static var appVersion: String {
        guard let exe = executable, exe.path.hasSuffix("/Contents/Helpers/fernwerk") else { return "dev" }
        let plist = exe.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        let info = NSDictionary(contentsOf: plist)
        return DisplayPolicy.sanitize(info?["CFBundleShortVersionString"] as? String ?? "dev")
    }

    func run() {
        print("fernwerk \(Self.appVersion)")
        if let v = try? ControlClient().ping(timeout: 3) { print("fernwerkd \(DisplayPolicy.sanitize(v))") }
    }
}

struct InstallCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install-cli", abstract: "Link this tool into ~/.local/bin.")

    func run() throws {
        guard let me = Version.executable, me.path.hasSuffix("/Contents/Helpers/fernwerk") else {
            fail(L("install-cli works only from inside Fernwerk.app."))
        }
        let bin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let link = bin.appendingPathComponent("fernwerk")
        if let existing = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) {
            guard existing.hasSuffix("/Contents/Helpers/fernwerk") else { fail(L("%@ exists and is not Fernwerk's link.", link.path)) }
            try FileManager.default.removeItem(at: link)
        } else if FileManager.default.fileExists(atPath: link.path) {
            fail(L("%@ exists and is not Fernwerk's link.", link.path))
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: me)
        print(L("linked %@", link.path))
    }
}
