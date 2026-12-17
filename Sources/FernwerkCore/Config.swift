import Foundation

/// Where Fernwerk keeps its configuration: `$XDG_CONFIG_HOME/fernwerk` if set
/// and non-empty, else `~/.config/fernwerk`, as in the sibling projects.
public enum FernwerkPaths {
    public static func configDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let env = environment["XDG_CONFIG_HOME"], !env.isEmpty {
            return URL(fileURLWithPath: env).appendingPathComponent("fernwerk")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/fernwerk")
    }

    public static func settingsFile(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        configDirectory(environment: environment).appendingPathComponent("settings.json")
    }
}

public struct Mount: Equatable, Sendable {
    public var name: String
    public var host: String
    /// Validated absolute root; nil means the SFTP login directory.
    public var path: String?
    public var label: String?
    public var readOnly: Bool

    public var displayName: String { label ?? name }

    public init(name: String, host: String, path: String?, label: String?, readOnly: Bool) {
        self.name = name
        self.host = host
        self.path = path
        self.label = label
        self.readOnly = readOnly
    }
}

public struct Settings: Equatable, Sendable {
    public var mounts: [Mount]

    public init(mounts: [Mount]) { self.mounts = mounts }
}

public struct ConfigError: Error, Equatable, Sendable, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// Parses `settings.json` strictly (plan 5). Unknown keys are errors, so a
/// typo cannot silently drop `read_only`; JSONSerialization instead of
/// Codable because JSONDecoder ignores unknown keys.
public enum ConfigParser {
    public static let maxBytes = 64 * 1024
    public static let maxMounts = 32
    static let mountKeys: Set<String> = ["name", "host", "path", "label", "read_only"]

    /// Reads the config file without blocking: a FIFO or a link to
    /// `/dev/zero` would otherwise stall the daemon (audit B11). nil if
    /// there is no file.
    public static func readFile(_ url: URL) throws(ConfigError) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw ConfigError(L("The config file cannot be read."))
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            throw ConfigError(L("The config file is not a regular file."))
        }
        guard st.st_size <= maxBytes else {
            throw ConfigError(L("The configuration is larger than %ld KiB.", maxBytes / 1024))
        }
        var data = Data(count: Int(st.st_size) + 1)
        var total = 0
        while total < data.count {
            let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + total, $0.count - total) }
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw ConfigError(L("The config file cannot be read.")) }
            if n == 0 { break }
            total += n
        }
        data.count = total
        return data
    }

    public static func parse(_ data: Data) throws(ConfigError) -> Settings {
        guard data.count <= maxBytes else {
            throw ConfigError(L("The configuration is larger than %ld KiB.", maxBytes / 1024))
        }
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data) } catch {
            throw ConfigError(L("The configuration is not valid JSON."))
        }
        guard let top = object as? [String: Any] else {
            throw ConfigError(L("The configuration must be a JSON object."))
        }
        for key in top.keys where key != "mounts" {
            throw ConfigError(L("Unknown key \"%@\".", DisplayPolicy.sanitize(key)))
        }
        guard let list = top["mounts"] as? [Any] else {
            throw ConfigError(L("\"mounts\" must be a list."))
        }
        guard list.count <= maxMounts else {
            throw ConfigError(L("At most %ld mounts are allowed.", maxMounts))
        }
        var mounts: [Mount] = []
        for (i, item) in list.enumerated() {
            let m = try parseMount(item, index: i + 1)
            if mounts.contains(where: { $0.name == m.name }) {
                throw ConfigError(L("Mount %ld: the name \"%@\" is used twice.", i + 1, m.name))
            }
            mounts.append(m)
        }
        return Settings(mounts: mounts)
    }

    static func parseMount(_ item: Any, index: Int) throws(ConfigError) -> Mount {
        guard let dict = item as? [String: Any] else {
            throw ConfigError(L("Mount %ld must be a JSON object.", index))
        }
        for key in dict.keys where !mountKeys.contains(key) {
            throw ConfigError(L("Mount %ld: unknown key \"%@\".", index, DisplayPolicy.sanitize(key)))
        }
        guard let name = dict["name"] as? String, isValidName(name) else {
            throw ConfigError(L("Mount %ld: \"name\" must be 1 to 32 characters a-z, 0-9 or -, starting with a letter or digit.", index))
        }
        guard let host = dict["host"] as? String, SSHCommand.isValidAlias(host) else {
            throw ConfigError(L("Mount %ld: \"host\" must be a Host alias from ~/.ssh/config (letters, digits, . _ -).", index))
        }
        var path: String?
        if let raw = dict["path"] {
            guard let p = raw as? String, let valid = try? PathPolicy.validateRoot(p) else {
                throw ConfigError(L("Mount %ld: \"path\" must be an absolute path without . or .. components.", index))
            }
            path = valid
        }
        var label: String?
        if let raw = dict["label"] {
            guard let l = raw as? String, !l.isEmpty, l.count <= 64,
                !l.unicodeScalars.contains(where: { NamePolicy.isControl($0) || NamePolicy.isBidiOrInvisible($0) })
            else {
                throw ConfigError(L("Mount %ld: \"label\" must be 1 to 64 characters without control characters.", index))
            }
            label = l
        }
        var readOnly = false
        if let raw = dict["read_only"] {
            // NSNumber also decodes 0 and 1; only a JSON boolean counts.
            guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
                throw ConfigError(L("Mount %ld: \"read_only\" must be true or false.", index))
            }
            readOnly = n.boolValue
        }
        return Mount(name: name, host: host, path: path, label: label, readOnly: readOnly)
    }

    /// Mount names become domain identifiers and database file names.
    public static func isValidName(_ name: String) -> Bool {
        let b = Array(name.utf8)
        guard (1 ... 32).contains(b.count) else { return false }
        func ok(_ c: UInt8) -> Bool { (0x61 ... 0x7A).contains(c) || (0x30 ... 0x39).contains(c) }
        return ok(b[0]) && b.allSatisfy { ok($0) || $0 == 0x2D }
    }
}
