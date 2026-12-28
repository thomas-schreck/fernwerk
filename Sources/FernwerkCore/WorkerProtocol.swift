import Foundation

/// The control channel between fernwerkd and one fernwerk-sftp worker
/// (plan 4.2). One datagram per frame on a Unix socket pair:
///
///     u8 kind, u32 id, body
///
/// Requests go from the daemon to the worker, replies back with the same
/// id. Both sides decode strictly: every field bounded, no trailing bytes.
/// The daemon treats the worker as untrusted (it parses data from the
/// server) and validates every reply again (`MountSession`).
public enum WorkerProtocol {
    public static let maxFrame = 1 << 20
    public static let maxName = 255
    public static let maxPath = 4096
    public static let maxMessage = 1024
    /// Entries per `entries` frame; a listing comes in several frames.
    public static let entriesPerFrame = 2000
    public static let maxKnownChildren = 10_000
    public static let maxTemporaryPaths = 1000
    /// Transfers a worker runs at once. The daemon sends no more: one that
    /// waited in the worker would be silent and run into the watchdog.
    public static let maxTransfers = 4
}

public enum WorkerFileType: UInt8, Sendable, Codable {
    case other = 0, file = 1, directory = 2, symlink = 3
}

/// One file as the worker reports it. `name` is raw bytes: the daemon
/// applies the name policy.
public struct WorkerEntry: Sendable, Equatable {
    public var name: [UInt8]
    public var type: WorkerFileType
    public var size: UInt64
    public var mtime: UInt64
    public var mode: UInt32
    public var uid: UInt32
    public var linkTarget: [UInt8]?

    public init(
        name: [UInt8] = [], type: WorkerFileType, size: UInt64 = 0, mtime: UInt64 = 0, mode: UInt32 = 0, uid: UInt32 = 0,
        linkTarget: [UInt8]? = nil
    ) {
        self.name = name
        self.type = type
        self.size = size
        self.mtime = mtime
        self.mode = mode
        self.uid = uid
        self.linkTarget = linkTarget
    }
}

/// Type, size and mtime: what a delete compares (plan 9.7).
public struct WorkerVersion: Sendable, Equatable, Hashable, Codable {
    public var type: WorkerFileType
    public var size: UInt64
    public var mtime: UInt64

    public init(type: WorkerFileType, size: UInt64, mtime: UInt64) {
        self.type = type
        self.size = size
        self.mtime = mtime
    }
}

public enum WorkerErrorCode: UInt8, Sendable, Codable {
    case noSuchFile = 1, permissionDenied, failure, unsupported, connectionLost, protocolViolation, timeout
    case limitExceeded, cancelled, refused, changedDuringTransfer, exists, notAuthenticated
}

public struct WorkerFailure: Error, Sendable, Equatable {
    public var code: WorkerErrorCode
    public var message: String

    public init(_ code: WorkerErrorCode, _ message: String = "") {
        self.code = code
        self.message = message
    }
}

public enum WorkerRequest: Sendable, Equatable {
    case list(path: String)
    case lstat(path: String)
    case realpath(path: String)
    /// With the destination descriptor (SCM_RIGHTS).
    case download(path: String)
    /// With the source descriptor (SCM_RIGHTS).
    case upload(path: String, replacing: Bool)
    case mkdir(path: String)
    case rename(from: String, to: String, overwrite: Bool)
    case remove(path: String, expected: WorkerVersion)
    case removeTree(path: String, expected: WorkerVersion, known: [String: WorkerVersion])
    case cancel(target: UInt32)
    /// Leftover temporary files of earlier sessions (plan 7.6).
    case cleanTemporary(paths: [String: UInt32])
    /// One range of a file of version `expected`, with the destination
    /// descriptor (plan 9.8).
    case readRange(path: String, offset: UInt64, length: UInt64, expected: WorkerVersion)

    var kind: UInt8 {
        switch self {
        case .list: 1
        case .lstat: 2
        case .realpath: 3
        case .download: 4
        case .upload: 5
        case .mkdir: 6
        case .rename: 7
        case .remove: 8
        case .removeTree: 13  // 9 until 2026-12: full paths
        case .cancel: 10
        case .cleanTemporary: 11
        case .readRange: 12
        }
    }

    public var carriesDescriptor: Bool {
        switch self {
        case .download, .upload, .readRange: true
        default: false
        }
    }
}

public enum WorkerReply: Sendable, Equatable {
    /// First frame after start: SFTP session established.
    case ready(loginDirectory: String)
    case entry(WorkerEntry)
    /// Part of a listing; `last` ends it.
    case entries([WorkerEntry], last: Bool)
    case done
    case count(UInt32)
    case text(String)
    case progress(done: UInt64, total: UInt64)
    case temporaryCreated(path: String)
    case temporaryOwner(path: String, uid: UInt32)
    case temporaryRemoved(path: String)
    case failure(WorkerFailure)

    var kind: UInt8 {
        switch self {
        case .ready: 128
        case .entry: 129
        case .entries: 130
        case .done: 131
        case .count: 132
        case .text: 133
        case .progress: 134
        case .temporaryCreated: 135
        case .temporaryOwner: 136
        case .temporaryRemoved: 137
        case .failure: 138
        }
    }

    /// Replies that do not end a request.
    public var isInterim: Bool {
        switch self {
        case .progress, .temporaryCreated, .temporaryOwner, .temporaryRemoved: true
        case .entries(_, let last): !last
        default: false
        }
    }
}

public struct ProtocolViolation: Error, Sendable, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

// MARK: Codec

public struct FrameWriter {
    public private(set) var bytes: [UInt8] = []

    public init() {}

    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func bool(_ v: Bool) { bytes.append(v ? 1 : 0) }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { bytes.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.bigEndian) { bytes.append(contentsOf: $0) } }
    mutating func data(_ v: [UInt8]) {
        u32(UInt32(v.count))
        bytes.append(contentsOf: v)
    }
    mutating func string(_ v: String) { data(Array(v.utf8)) }
}

public struct FrameReader {
    let bytes: [UInt8]
    var offset: Int

    public init(_ bytes: [UInt8], offset: Int = 0) {
        self.bytes = bytes
        self.offset = offset
    }

    mutating func u8() throws(ProtocolViolation) -> UInt8 {
        guard offset < bytes.count else { throw ProtocolViolation("truncated frame") }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func bool() throws(ProtocolViolation) -> Bool {
        switch try u8() {
        case 0: return false
        case 1: return true
        default: throw ProtocolViolation("bad boolean")
        }
    }

    mutating func u32() throws(ProtocolViolation) -> UInt32 {
        guard bytes.count - offset >= 4 else { throw ProtocolViolation("truncated frame") }
        defer { offset += 4 }
        return bytes[offset ..< offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func u64() throws(ProtocolViolation) -> UInt64 {
        guard bytes.count - offset >= 8 else { throw ProtocolViolation("truncated frame") }
        defer { offset += 8 }
        return bytes[offset ..< offset + 8].reduce(0) { $0 << 8 | UInt64($1) }
    }

    mutating func data(max: Int) throws(ProtocolViolation) -> [UInt8] {
        let n = Int(try u32())
        guard n <= max else { throw ProtocolViolation("field of \(n) bytes, limit \(max)") }
        guard bytes.count - offset >= n else { throw ProtocolViolation("truncated frame") }
        defer { offset += n }
        return Array(bytes[offset ..< offset + n])
    }

    /// Strict UTF-8 without NUL.
    mutating func string(max: Int) throws(ProtocolViolation) -> String {
        let raw = try data(max: max)
        guard !raw.contains(0), let s = String(validating: raw, as: UTF8.self) else {
            throw ProtocolViolation("bad string")
        }
        return s
    }

    func expectEnd() throws(ProtocolViolation) {
        guard offset == bytes.count else { throw ProtocolViolation("trailing bytes") }
    }
}

extension WorkerEntry {
    func encode(_ w: inout FrameWriter) {
        w.data(name)
        w.u8(type.rawValue)
        w.u64(size)
        w.u64(mtime)
        w.u32(mode)
        w.u32(uid)
        w.bool(linkTarget != nil)
        if let linkTarget { w.data(linkTarget) }
    }

    static func decode(_ r: inout FrameReader) throws(ProtocolViolation) -> WorkerEntry {
        let name = try r.data(max: WorkerProtocol.maxName)
        guard let type = WorkerFileType(rawValue: try r.u8()) else { throw ProtocolViolation("bad file type") }
        let size = try r.u64()
        let mtime = try r.u64()
        let mode = try r.u32()
        let uid = try r.u32()
        let link = try r.bool() ? try r.data(max: WorkerProtocol.maxPath) : nil
        return WorkerEntry(name: name, type: type, size: size, mtime: mtime, mode: mode, uid: uid, linkTarget: link)
    }
}

extension WorkerVersion {
    func encode(_ w: inout FrameWriter) {
        w.u8(type.rawValue)
        w.u64(size)
        w.u64(mtime)
    }

    static func decode(_ r: inout FrameReader) throws(ProtocolViolation) -> WorkerVersion {
        guard let type = WorkerFileType(rawValue: try r.u8()) else { throw ProtocolViolation("bad file type") }
        return WorkerVersion(type: type, size: try r.u64(), mtime: try r.u64())
    }
}

extension WorkerRequest {
    public func encode(id: UInt32) -> [UInt8] {
        var w = FrameWriter()
        w.u8(kind)
        w.u32(id)
        switch self {
        case .list(let p), .lstat(let p), .realpath(let p), .download(let p), .mkdir(let p): w.string(p)
        case .upload(let p, let replacing):
            w.string(p)
            w.bool(replacing)
        case .rename(let from, let to, let overwrite):
            w.string(from)
            w.string(to)
            w.bool(overwrite)
        case .remove(let p, let expected):
            w.string(p)
            expected.encode(&w)
        case .removeTree(let p, let expected, let known):
            w.string(p)
            expected.encode(&w)
            w.u32(UInt32(known.count))
            // Sorted, and each path without the bytes it shares with the one
            // before: 10,000 full paths would not fit into a frame.
            let sorted = known.map { (Array($0.key.utf8), $0.value) }.sorted { $0.0.lexicographicallyPrecedes($1.0) }
            var previous: [UInt8] = []
            for (path, version) in sorted {
                let shared = zip(previous, path).prefix(while: { $0 == $1 }).count
                w.u32(UInt32(shared))
                w.data(Array(path[shared...]))
                version.encode(&w)
                previous = path
            }
        case .cancel(let target): w.u32(target)
        case .cleanTemporary(let paths):
            w.u32(UInt32(paths.count))
            for (p, uid) in paths.sorted(by: { $0.key < $1.key }) {
                w.string(p)
                w.u32(uid)
            }
        case .readRange(let p, let offset, let length, let expected):
            w.string(p)
            w.u64(offset)
            w.u64(length)
            expected.encode(&w)
        }
        return w.bytes
    }

    public static func decode(_ frame: [UInt8]) throws(ProtocolViolation) -> (UInt32, WorkerRequest) {
        var r = FrameReader(frame)
        let kind = try r.u8()
        let id = try r.u32()
        let max = WorkerProtocol.maxPath
        let request: WorkerRequest
        switch kind {
        case 1: request = .list(path: try r.string(max: max))
        case 2: request = .lstat(path: try r.string(max: max))
        case 3: request = .realpath(path: try r.string(max: max))
        case 4: request = .download(path: try r.string(max: max))
        case 5: request = .upload(path: try r.string(max: max), replacing: try r.bool())
        case 6: request = .mkdir(path: try r.string(max: max))
        case 7: request = .rename(from: try r.string(max: max), to: try r.string(max: max), overwrite: try r.bool())
        case 8: request = .remove(path: try r.string(max: max), expected: try WorkerVersion.decode(&r))
        case 13:
            let p = try r.string(max: max)
            let expected = try WorkerVersion.decode(&r)
            let n = Int(try r.u32())
            guard n <= WorkerProtocol.maxKnownChildren else { throw ProtocolViolation("too many children") }
            var known: [String: WorkerVersion] = [:]
            var previous: [UInt8] = []
            for i in 0 ..< n {
                let shared = Int(try r.u32())
                guard shared <= previous.count else { throw ProtocolViolation("bad path prefix") }
                let rest = try r.data(max: max - shared)
                let path = Array(previous.prefix(shared)) + rest
                guard i == 0 || previous.lexicographicallyPrecedes(path) else { throw ProtocolViolation("paths out of order") }
                guard !path.contains(0), let key = String(validating: path, as: UTF8.self) else {
                    throw ProtocolViolation("bad string")
                }
                known[key] = try WorkerVersion.decode(&r)
                previous = path
            }
            request = .removeTree(path: p, expected: expected, known: known)
        case 10: request = .cancel(target: try r.u32())
        case 11:
            let n = Int(try r.u32())
            guard n <= WorkerProtocol.maxTemporaryPaths else { throw ProtocolViolation("too many paths") }
            var paths: [String: UInt32] = [:]
            for _ in 0 ..< n { paths[try r.string(max: max)] = try r.u32() }
            request = .cleanTemporary(paths: paths)
        case 12:
            request = .readRange(
                path: try r.string(max: max), offset: try r.u64(), length: try r.u64(), expected: try WorkerVersion.decode(&r))
        default: throw ProtocolViolation("unknown request \(kind)")
        }
        try r.expectEnd()
        return (id, request)
    }
}

extension WorkerReply {
    public func encode(id: UInt32) -> [UInt8] {
        var w = FrameWriter()
        w.u8(kind)
        w.u32(id)
        switch self {
        case .ready(let dir): w.string(dir)
        case .entry(let e): e.encode(&w)
        case .entries(let list, let last):
            w.bool(last)
            w.u32(UInt32(list.count))
            for e in list { e.encode(&w) }
        case .done: break
        case .count(let n): w.u32(n)
        case .text(let s): w.string(s)
        case .progress(let done, let total):
            w.u64(done)
            w.u64(total)
        case .temporaryCreated(let p), .temporaryRemoved(let p): w.string(p)
        case .temporaryOwner(let p, let uid):
            w.string(p)
            w.u32(uid)
        case .failure(let f):
            w.u8(f.code.rawValue)
            // In bytes, as the receiver counts; 4 spare for a sequence cut
            // in the middle, which becomes U+FFFD (audit A8).
            w.string(String(decoding: f.message.utf8.prefix(WorkerProtocol.maxMessage - 4), as: UTF8.self))
        }
        return w.bytes
    }

    public static func decode(_ frame: [UInt8]) throws(ProtocolViolation) -> (UInt32, WorkerReply) {
        var r = FrameReader(frame)
        let kind = try r.u8()
        let id = try r.u32()
        let max = WorkerProtocol.maxPath
        let reply: WorkerReply
        switch kind {
        case 128: reply = .ready(loginDirectory: try r.string(max: max))
        case 129: reply = .entry(try WorkerEntry.decode(&r))
        case 130:
            let last = try r.bool()
            let n = Int(try r.u32())
            guard n <= WorkerProtocol.entriesPerFrame else { throw ProtocolViolation("too many entries in a frame") }
            var list: [WorkerEntry] = []
            list.reserveCapacity(n)
            for _ in 0 ..< n { list.append(try WorkerEntry.decode(&r)) }
            reply = .entries(list, last: last)
        case 131: reply = .done
        case 132: reply = .count(try r.u32())
        case 133: reply = .text(try r.string(max: max))
        case 134: reply = .progress(done: try r.u64(), total: try r.u64())
        case 135: reply = .temporaryCreated(path: try r.string(max: max))
        case 136: reply = .temporaryOwner(path: try r.string(max: max), uid: try r.u32())
        case 137: reply = .temporaryRemoved(path: try r.string(max: max))
        case 138:
            guard let code = WorkerErrorCode(rawValue: try r.u8()) else { throw ProtocolViolation("bad error code") }
            // Lossy on purpose: a server's message is shown, not trusted.
            let raw = try r.data(max: WorkerProtocol.maxMessage)
            reply = .failure(WorkerFailure(code, String(decoding: raw, as: UTF8.self)))
        default: throw ProtocolViolation("unknown reply \(kind)")
        }
        try r.expectEnd()
        return (id, reply)
    }
}
