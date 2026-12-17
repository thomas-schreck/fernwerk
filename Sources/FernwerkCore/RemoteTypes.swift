import Foundation

/// A remote item after the daemon's checks (names, symlinks, types): what
/// the extension and the UIs get. Crosses XPC as JSON.
public struct RemoteEntry: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case file, directory, symlink }

    public var name: String
    public var kind: Kind
    public var size: UInt64
    public var mtime: UInt64
    /// Permission bits only (& 0o7777).
    public var mode: UInt32
    /// Relative, inside the mount (plan 9.3). Only for symlinks.
    public var linkTarget: String?

    public init(name: String, kind: Kind, size: UInt64, mtime: UInt64, mode: UInt32, linkTarget: String? = nil) {
        self.name = name
        self.kind = kind
        self.size = size
        self.mtime = mtime
        self.mode = mode
        self.linkTarget = linkTarget
    }

    /// What a delete compares (plan 9.7).
    public var version: WorkerVersion {
        WorkerVersion(type: kind.workerType, size: size, mtime: mtime)
    }
}

extension RemoteEntry.Kind {
    public var workerType: WorkerFileType {
        switch self {
        case .file: .file
        case .directory: .directory
        case .symlink: .symlink
        }
    }
}

public struct ListResult: Codable, Sendable, Equatable {
    public var entries: [RemoteEntry]
    /// Not shown by the name, type or symlink policy (plan 9.3, 9.4).
    public var hidden: Int
    /// Not shown because they collide with another name (plan 9.4).
    public var colliding: Int

    public init(entries: [RemoteEntry], hidden: Int, colliding: Int) {
        self.entries = entries
        self.hidden = hidden
        self.colliding = colliding
    }
}

/// Errors as they cross XPC: a code the extension maps (plan 9.9) and a
/// message that has passed the display policy.
public struct RemoteError: Error, Codable, Sendable, Equatable, CustomStringConvertible {
    public enum Code: String, Codable, Sendable {
        case noSuchItem, permissionDenied, serverUnreachable, notAuthenticated, insufficientQuota, exists
        case deletionRejected, readOnly, invalidPath, unknownMount, pendingReload, refused, cancelled, failed
        /// Cancelled from the menu or the CLI, not by the system (D25).
        case stopped
    }

    public var code: Code
    public var message: String

    public init(_ code: Code, _ message: String = "") {
        self.code = code
        self.message = DisplayPolicy.sanitize(message)
    }

    public var description: String { message.isEmpty ? code.rawValue : "\(code.rawValue): \(message)" }

    /// The message of a refusal because the file changed on the server.
    public static let changedMessage = "changed on the server"

    public var isChangedOnServer: Bool { code == .refused && message == Self.changedMessage }

    public static func from(_ f: WorkerFailure) -> RemoteError {
        if f.code == .changedDuringTransfer { return RemoteError(.refused, changedMessage) }
        let code: Code =
            switch f.code {
            case .noSuchFile: .noSuchItem
            case .permissionDenied: .permissionDenied
            case .connectionLost, .timeout, .protocolViolation: .serverUnreachable
            case .notAuthenticated: .notAuthenticated
            case .exists: .exists
            case .cancelled: .cancelled
            case .refused, .changedDuringTransfer, .limitExceeded, .unsupported: .refused
            case .failure:
                f.message.localizedCaseInsensitiveContains("quota") || f.message.contains("No space") ? .insufficientQuota : .failed
            }
        return RemoteError(code, f.message)
    }
}
