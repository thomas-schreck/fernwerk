import Foundation

/// Constants of SFTP version 3 (draft-ietf-secsh-filexfer-02).
enum PacketType {
    static let initialize: UInt8 = 1
    static let version: UInt8 = 2
    static let open: UInt8 = 3
    static let close: UInt8 = 4
    static let read: UInt8 = 5
    static let write: UInt8 = 6
    static let lstat: UInt8 = 7
    static let fstat: UInt8 = 8
    static let setstat: UInt8 = 9
    static let fsetstat: UInt8 = 10
    static let opendir: UInt8 = 11
    static let readdir: UInt8 = 12
    static let remove: UInt8 = 13
    static let mkdir: UInt8 = 14
    static let rmdir: UInt8 = 15
    static let realpath: UInt8 = 16
    static let stat: UInt8 = 17
    static let rename: UInt8 = 18
    static let readlink: UInt8 = 19
    static let status: UInt8 = 101
    static let handle: UInt8 = 102
    static let data: UInt8 = 103
    static let name: UInt8 = 104
    static let attrs: UInt8 = 105
    static let extended: UInt8 = 200
    static let extendedReply: UInt8 = 201
}

enum StatusCode {
    static let ok: UInt32 = 0
    static let eof: UInt32 = 1
    static let noSuchFile: UInt32 = 2
    static let permissionDenied: UInt32 = 3
    static let failure: UInt32 = 4
    static let badMessage: UInt32 = 5
    static let opUnsupported: UInt32 = 8
}

public struct OpenFlags: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let read = OpenFlags(rawValue: 0x01)
    public static let write = OpenFlags(rawValue: 0x02)
    public static let append = OpenFlags(rawValue: 0x04)
    public static let create = OpenFlags(rawValue: 0x08)
    public static let truncate = OpenFlags(rawValue: 0x10)
    public static let exclusive = OpenFlags(rawValue: 0x20)
}

public enum FileType: Sendable, Equatable {
    case file, directory, symlink, other, unknown
}

/// File attributes (ATTRS). Fields are optional as in the protocol.
public struct Attributes: Sendable, Equatable {
    public var size: UInt64?
    public var uid: UInt32?
    public var gid: UInt32?
    public var permissions: UInt32?
    public var atime: UInt32?
    public var mtime: UInt32?

    public init(
        size: UInt64? = nil, uid: UInt32? = nil, gid: UInt32? = nil, permissions: UInt32? = nil,
        atime: UInt32? = nil, mtime: UInt32? = nil
    ) {
        self.size = size
        self.uid = uid
        self.gid = gid
        self.permissions = permissions
        self.atime = atime
        self.mtime = mtime
    }

    public var type: FileType {
        guard let p = permissions else { return .unknown }
        switch p & 0o170000 {
        case 0o100000: return .file
        case 0o040000: return .directory
        case 0o120000: return .symlink
        default: return .other
        }
    }

    static let flagSize: UInt32 = 0x1
    static let flagUIDGID: UInt32 = 0x2
    static let flagPermissions: UInt32 = 0x4
    static let flagTimes: UInt32 = 0x8
    static let flagExtended: UInt32 = 0x8000_0000
    static let maxExtendedPairs: UInt32 = 64

    static func decode(_ r: inout WireReader) throws(SFTPError) -> Attributes {
        let flags = try r.u32()
        var a = Attributes()
        if flags & flagSize != 0 { a.size = try r.u64() }
        if flags & flagUIDGID != 0 {
            a.uid = try r.u32()
            a.gid = try r.u32()
        }
        if flags & flagPermissions != 0 { a.permissions = try r.u32() }
        if flags & flagTimes != 0 {
            a.atime = try r.u32()
            a.mtime = try r.u32()
        }
        if flags & flagExtended != 0 {
            let count = try r.u32()
            guard count <= maxExtendedPairs else { throw .protocolViolation("\(count) extended attributes") }
            for _ in 0 ..< count {
                _ = try r.string(max: r.remaining)
                _ = try r.string(max: r.remaining)
            }
        }
        return a
    }

    func encode(_ w: inout WireWriter) {
        var flags: UInt32 = 0
        if size != nil { flags |= Self.flagSize }
        if uid != nil, gid != nil { flags |= Self.flagUIDGID }
        if permissions != nil { flags |= Self.flagPermissions }
        if atime != nil, mtime != nil { flags |= Self.flagTimes }
        w.u32(flags)
        if let size { w.u64(size) }
        if let uid, let gid {
            w.u32(uid)
            w.u32(gid)
        }
        if let permissions { w.u32(permissions) }
        if let atime, let mtime {
            w.u32(atime)
            w.u32(mtime)
        }
    }
}

/// One entry of a NAME reply. The name stays raw bytes: whether it is shown
/// is decided by FernwerkCore's NamePolicy, which also rejects invalid UTF-8.
public struct NameEntry: Sendable, Equatable {
    public var name: [UInt8]
    public var attributes: Attributes

    public var nameString: String? { String(validating: name, as: UTF8.self) }
}

public struct Handle: Sendable, Equatable {
    let bytes: [UInt8]
    static let maxLength = 256
}

enum Reply: Sendable {
    case status(code: UInt32, message: String)
    case handle(Handle)
    case data([UInt8])
    case name([NameEntry])
    case attrs(Attributes)
    case extendedReply([UInt8])

    static let maxMessage = 1024
    static let maxName = 4096

    /// Decodes a reply body after its type byte and request ID.
    static func decode(type: UInt8, _ r: inout WireReader) throws(SFTPError) -> Reply {
        let reply: Reply
        switch type {
        case PacketType.status:
            let code = try r.u32()
            // Version 3 servers may omit message and language tag.
            var message = ""
            if !r.isAtEnd {
                message = try r.lossyText(max: maxMessage)
                _ = try r.string(max: 256)
            }
            reply = .status(code: code, message: message)
        case PacketType.handle:
            reply = .handle(Handle(bytes: try r.string(max: Handle.maxLength)))
        case PacketType.data:
            reply = .data(try r.string(max: r.remaining))
        case PacketType.name:
            let count = try r.u32()
            // Each entry needs at least 12 bytes (two empty strings, flags).
            guard count <= UInt32(r.remaining / 12) else { throw .protocolViolation("name count \(count)") }
            var entries: [NameEntry] = []
            entries.reserveCapacity(Int(count))
            for _ in 0 ..< count {
                let name = try r.string(max: maxName)
                _ = try r.string(max: r.remaining)  // longname, unused
                entries.append(NameEntry(name: name, attributes: try Attributes.decode(&r)))
            }
            reply = .name(entries)
        case PacketType.attrs:
            reply = .attrs(try Attributes.decode(&r))
        case PacketType.extendedReply:
            reply = .extendedReply(r.rest())
        default:
            throw .protocolViolation("unexpected packet type \(type)")
        }
        try r.expectEnd()
        return reply
    }
}

/// What the server announced in VERSION, and the limits Fernwerk derived.
public struct ServerInfo: Sendable, Equatable {
    public var version: UInt32
    public var extensions: [String: String]
    public var maxReadLength: Int
    public var maxWriteLength: Int
    public var maxOpenHandles: Int

    public func supports(_ name: String) -> Bool { extensions[name] != nil }

    public static let posixRename = "posix-rename@openssh.com"
    public static let limits = "limits@openssh.com"
    public static let fsync = "fsync@openssh.com"
    public static let statvfs = "statvfs@openssh.com"
}
