import Foundation

/// The ssh invocation (plan 6.1). ssh uses the first value it sees for an
/// option and command-line options come first, so these always win over
/// `~/.ssh/config` (D6). They make sure a long-lived background connection
/// carries nothing but SFTP, whatever the user's config says for the host:
/// no control socket (D12), no agent, Kerberos or X11 forwarding, no port
/// forwards, no local or remote commands, no TOFU, no host keys from DNS and
/// no silent host key updates.
public enum SSHCommand {
    public static let executable = "/usr/bin/ssh"

    public static let pinnedOptions: [(String, String)] = [
        ("BatchMode", "yes"),
        ("ControlMaster", "no"),
        ("ControlPath", "none"),
        ("StrictHostKeyChecking", "yes"),
        // With "yes", ssh trusts a DNSSEC-signed SSHFP record for a key that
        // is not in known_hosts.
        ("VerifyHostKeyDNS", "no"),
        ("UpdateHostKeys", "no"),
        ("ForwardAgent", "no"),
        ("GSSAPIDelegateCredentials", "no"),
        ("ForwardX11", "no"),
        ("ForwardX11Trusted", "no"),
        ("ClearAllForwardings", "yes"),
        ("Tunnel", "no"),
        ("PermitLocalCommand", "no"),
        ("RemoteCommand", "none"),
        ("RequestTTY", "no"),
        // Aliases with a proxy are refused (B10); this holds if the config
        // changes between that check and the connection.
        ("ProxyCommand", "none"),
        ("ProxyJump", "none"),
        ("ServerAliveInterval", "15"),
        ("ServerAliveCountMax", "3"),
        ("ConnectTimeout", "20"),
        // Hides the server's pre-login banner, which would otherwise show up
        // in status and doctor as if the local ssh had said it (audit B9).
        ("LogLevel", "ERROR"),
    ]

    /// `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`: no `@`, `:`, `%`, `/`, whitespace
    /// or leading `-`, so the alias can only ever be a Host alias.
    public static func isValidAlias(_ alias: String) -> Bool {
        let b = Array(alias.utf8)
        guard (1 ... 64).contains(b.count) else { return false }
        func alnum(_ c: UInt8) -> Bool {
            (0x30 ... 0x39).contains(c) || (0x41 ... 0x5A).contains(c) || (0x61 ... 0x7A).contains(c)
        }
        return alnum(b[0]) && b.allSatisfy { alnum($0) || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D }
    }

    /// Arguments for the SFTP subsystem; the alias comes after `--`.
    public static func sftpArguments(alias: String) -> [String]? {
        guard isValidAlias(alias) else { return nil }
        var args = ["-T"]
        for (k, v) in pinnedOptions { args += ["-o", "\(k)=\(v)"] }
        return args + ["-s", "--", alias, "sftp"]
    }

    /// Arguments for `ssh -G` (prints the effective config, connects nowhere).
    public static func effectiveConfigArguments(alias: String) -> [String]? {
        guard isValidAlias(alias) else { return nil }
        return ["-G", "--", alias]
    }
}

/// What `ssh -G <alias>` reports, for status and doctor.
public struct SSHEffectiveConfig: Equatable, Sendable {
    public var user: String?
    public var hostname: String?
    public var port: String?
    public var proxyJump: String?
    public var proxyCommand: String?
    public var identityAgent: String?

    public init(sshGOutput: String) {
        for line in sshGOutput.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0].lowercased() {
            case "user": user = parts[1]
            case "hostname": hostname = parts[1]
            case "port": port = parts[1]
            case "proxyjump": proxyJump = parts[1]
            case "proxycommand": proxyCommand = parts[1]
            case "identityagent": identityAgent = parts[1]
            default: break
            }
        }
    }

    /// A jump host or proxy command runs a second ssh or another program
    /// that does not get the pinned options (audit B10): not supported.
    public var usesProxy: Bool {
        [proxyJump, proxyCommand].contains { $0 != nil && $0?.lowercased() != "none" }
    }

    /// Where the alias leads, as activation binds it (audit B3); nil if
    /// `ssh -G` did not name a user and a host.
    public var target: String? {
        guard let user, let hostname else { return nil }
        return "\(user)@\(hostname):\(port ?? "22")"
    }

    /// `user@hostname:port`, display-safe.
    public var summary: String {
        DisplayPolicy.sanitize("\(user ?? "?")@\(hostname ?? "?"):\(port ?? "22")")
    }
}

/// Rejects aliases that no Host block defines (plan 5, A10): a typo would
/// otherwise fall through to DNS and connect to whatever answers.
public enum AliasCheck {
    /// - Parameters:
    ///   - sshG: output of `ssh -G -- <alias>`.
    ///   - userConfig: text of `~/.ssh/config` (not following Include).
    public static func isDefined(alias: String, sshG: String, userConfig: String) -> Bool {
        let effective = SSHEffectiveConfig(sshGOutput: sshG)
        if let h = effective.hostname, h.lowercased() != alias.lowercased() { return true }
        // HostName not changed by any block: accept only if the alias is
        // written literally in a Host line (a block for a real DNS name).
        for line in userConfig.split(whereSeparator: \.isNewline) {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            guard trimmed.lowercased().hasPrefix("host"), !trimmed.lowercased().hasPrefix("hostname") else { continue }
            var rest = trimmed.dropFirst(4)
            guard let first = rest.first, first == " " || first == "\t" || first == "=" else { continue }
            rest = rest.drop { $0 == " " || $0 == "\t" || $0 == "=" }
            let patterns = rest.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            if patterns.contains(where: { $0.lowercased() == alias.lowercased() }) { return true }
        }
        return false
    }
}
