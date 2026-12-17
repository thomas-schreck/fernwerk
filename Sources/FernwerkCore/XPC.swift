import Foundation

/// fernwerkd's two Mach services (plan 8.1). Each listener and each client
/// pins exactly one code signing requirement: Developer ID, Team ID and
/// identifier. There is no other requirement in any build.
public enum XPCNames {
    public static let team = "BZ2FAUGS9B"
    public static let files = "BZ2FAUGS9B.de.schreck-thomas.fernwerk.files"
    public static let control = "BZ2FAUGS9B.de.schreck-thomas.fernwerk.control"

    public static let appIdentifier = "de.schreck-thomas.fernwerk"
    public static let daemonIdentifier = "de.schreck-thomas.fernwerk.daemon"
    public static let workerIdentifier = "de.schreck-thomas.fernwerk.sftp"
    public static let providerIdentifier = "de.schreck-thomas.fernwerk.provider"
    public static let cliIdentifier = "de.schreck-thomas.fernwerk.cli"
    public static let appGroup = "BZ2FAUGS9B.de.schreck-thomas.fernwerk"

    /// Developer ID Application, issued under Apple's Developer ID CA, for
    /// this team, with one of the given identifiers. The two certificate
    /// fields refuse Apple Development builds (A2).
    public static func requirement(_ identifiers: [String]) -> String {
        let ids = identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        return """
            anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
            and certificate leaf[field.1.2.840.113635.100.6.1.13] exists \
            and certificate leaf[subject.OU] = "\(team)" and (\(ids))
            """
    }

    public static let filesClients = requirement([providerIdentifier])
    public static let controlClients = requirement([appIdentifier, cliIdentifier])
    public static let daemon = requirement([daemonIdentifier])
}

/// The extension's service. Requests and results are JSON (`Codable` value
/// types, size-limited); descriptors travel as `FileHandle`.
@objc public protocol FilesXPC {
    func list(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void)
    func stat(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void)
    func download(_ request: Data, to handle: FileHandle, reply: @escaping @Sendable (Data?, Data?) -> Void)
    func upload(_ request: Data, from handle: FileHandle, reply: @escaping @Sendable (Data?, Data?) -> Void)
    func mkdir(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void)
    func rename(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void)
    func remove(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void)
    func cancel(_ transferID: String)
    /// Mounts the extension may serve (active ones), for domain checks.
    func mounts(reply: @escaping @Sendable (Data?, Data?) -> Void)
}

/// Exported by the extension on its connection: transfer progress.
@objc public protocol ProgressXPC {
    func progress(_ transferID: String, done: UInt64, total: UInt64)
}

/// The app's and CLI's service.
@objc public protocol ControlXPC {
    func ping(reply: @escaping @Sendable (String) -> Void)
    func status(reply: @escaping @Sendable (Data?, Data?) -> Void)
    func reload(reply: @escaping @Sendable (Data?, Data?) -> Void)
    func refresh(_ mount: String?, reply: @escaping @Sendable (Data?, Data?) -> Void)
    func doctor(_ mount: String?, reply: @escaping @Sendable (Data?, Data?) -> Void)
    /// Cancels the transfer with this token, or every transfer for nil;
    /// replies with the number cancelled.
    func cancelTransfer(_ token: String?, reply: @escaping @Sendable (Data?, Data?) -> Void)
    /// Disconnects (paused true) or reconnects a mount's domain.
    func pause(_ mount: String, paused: Bool, reply: @escaping @Sendable (Data?, Data?) -> Void)
}

// MARK: Requests

/// What the extension learns about its mount.
public struct MountInfo: Codable, Sendable, Equatable {
    public var name: String
    public var readOnly: Bool
    public init(name: String, readOnly: Bool) {
        self.name = name
        self.readOnly = readOnly
    }
}

public struct PathRequest: Codable, Sendable {
    public var mount: String
    public var path: String
    public init(mount: String, path: String) {
        self.mount = mount
        self.path = path
    }
}

public struct TransferRequest: Codable, Sendable {
    public var mount: String
    public var path: String
    public var transferID: String
    public var replacing: Bool
    /// Downloads only: one range of the file at this version (plan 9.8).
    public var range: ByteRange?
    public init(mount: String, path: String, transferID: String, replacing: Bool = false, range: ByteRange? = nil) {
        self.mount = mount
        self.path = path
        self.transferID = transferID
        self.replacing = replacing
        self.range = range
    }
}

public struct ByteRange: Codable, Sendable, Equatable {
    public var offset: UInt64
    public var length: UInt64
    public var expected: WorkerVersion
    public init(offset: UInt64, length: UInt64, expected: WorkerVersion) {
        self.offset = offset
        self.length = length
        self.expected = expected
    }
}

public struct RenameRequest: Codable, Sendable {
    public var mount: String
    public var from: String
    public var to: String
    public var overwrite: Bool
    public init(mount: String, from: String, to: String, overwrite: Bool) {
        self.mount = mount
        self.from = from
        self.to = to
        self.overwrite = overwrite
    }
}

public struct RemoveRequest: Codable, Sendable {
    public var mount: String
    public var path: String
    public var expected: WorkerVersion
    /// Versions of all known descendants, relative to `path`; nil: not recursive.
    public var known: [String: WorkerVersion]?
    public init(mount: String, path: String, expected: WorkerVersion, known: [String: WorkerVersion]?) {
        self.mount = mount
        self.path = path
        self.expected = expected
        self.known = known
    }
}

// MARK: Status

public struct MountStatus: Codable, Sendable, Equatable {
    public enum Activation: String, Codable, Sendable { case active, pendingReload, removedPendingReload }

    public var name: String
    public var label: String
    public var host: String
    /// `user@hostname:port` from `ssh -G`, if known.
    public var effective: String?
    public var path: String?
    public var readOnly: Bool
    public var activation: Activation
    public var state: String
    public var lastError: String?
    public var sshMessage: String?
    /// Disconnected from the Finder with "Pause syncing" (D25).
    public var paused = false

    public init(
        name: String, label: String, host: String, effective: String?, path: String?, readOnly: Bool,
        activation: Activation, state: String, lastError: String?, sshMessage: String?
    ) {
        self.name = name
        self.label = label
        self.host = host
        self.effective = effective
        self.path = path
        self.readOnly = readOnly
        self.activation = activation
        self.state = state
        self.lastError = lastError
        self.sshMessage = sshMessage
    }
}

public struct TransferStatus: Codable, Sendable, Equatable {
    /// Random per transfer, set by the daemon; names it for cancelTransfer.
    public var token: String = ""
    /// False for an upload that replaces a file: stopping it would make the
    /// system delete the file on the server (excludedFromSync, D25).
    public var cancellable = true
    public var mount: String
    public var name: String
    public var upload: Bool
    public var done: UInt64
    public var total: UInt64

    public init(mount: String, name: String, upload: Bool, done: UInt64, total: UInt64) {
        self.mount = mount
        self.name = name
        self.upload = upload
        self.done = done
        self.total = total
    }
}

public struct DaemonStatus: Codable, Sendable, Equatable {
    public var version: String
    public var configError: String?
    public var mounts: [MountStatus]
    public var transfers: [TransferStatus]
    /// Mounts that `connecting` currently authenticates (Touch ID context).
    public var connecting: [String]

    public init(
        version: String, configError: String?, mounts: [MountStatus], transfers: [TransferStatus], connecting: [String]
    ) {
        self.version = version
        self.configError = configError
        self.mounts = mounts
        self.transfers = transfers
        self.connecting = connecting
    }
}

public struct ReloadResult: Codable, Sendable, Equatable {
    public var activated: [String]
    public var removed: [String]
    public var error: String?
    public init(activated: [String], removed: [String], error: String?) {
        self.activated = activated
        self.removed = removed
        self.error = error
    }
}

public struct DoctorCheck: Codable, Sendable, Equatable {
    public enum Result: String, Codable, Sendable { case ok, warning, failed, info }
    public var title: String
    public var result: Result
    public var detail: String

    public init(_ title: String, _ result: Result, _ detail: String = "") {
        self.title = title
        self.result = result
        self.detail = DisplayPolicy.sanitize(detail, maxLength: 2000)
    }
}

/// JSON with a size limit, for every XPC payload.
public enum XPCCoding {
    public static let maxPayload = 8 << 20

    public static func encode<T: Encodable>(_ value: T) -> Data? {
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        return try? e.encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, _ data: Data?) throws -> T {
        guard let data, data.count <= maxPayload else { throw RemoteError(.failed, "bad payload") }
        do { return try JSONDecoder().decode(type, from: data) } catch { throw RemoteError(.failed, "bad payload") }
    }
}
