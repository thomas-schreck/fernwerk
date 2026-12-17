import Foundation

/// Errors of the SFTP layer. `protocolViolation`, `timeout` and
/// `connectionLost` end the session; the others belong to one request.
public enum SFTPError: Error, Equatable, Sendable {
    case noSuchFile(String)
    case permissionDenied(String)
    case failure(String)
    case unsupported(String)
    case connectionLost
    case protocolViolation(String)
    case timeout
    case limitExceeded(String)
    case cancelled
    /// Fernwerk refused the operation before or while doing it (a rule of
    /// plan 7.5 to 7.7, e.g. "not a regular file").
    case refused(String)
    /// Size or mtime changed during a download; retrying may succeed.
    case changedDuringTransfer

    var endsSession: Bool {
        switch self {
        case .connectionLost, .protocolViolation, .timeout: true
        default: false
        }
    }
}

/// Reads big-endian SFTP fields from one packet. Every length and count is
/// checked against what is left before it is used (plan 7.2): the server's
/// numbers are never trusted.
struct WireReader {
    private let bytes: [UInt8]
    private(set) var offset: Int

    init(_ bytes: [UInt8], offset: Int = 0) {
        self.bytes = bytes
        self.offset = offset
    }

    var remaining: Int { bytes.count - offset }
    var isAtEnd: Bool { offset == bytes.count }

    mutating func u8() throws(SFTPError) -> UInt8 {
        guard remaining >= 1 else { throw .protocolViolation("truncated byte") }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func u32() throws(SFTPError) -> UInt32 {
        guard remaining >= 4 else { throw .protocolViolation("truncated uint32") }
        var v: UInt32 = 0
        for i in 0 ..< 4 { v = v << 8 | UInt32(bytes[offset + i]) }
        offset += 4
        return v
    }

    mutating func u64() throws(SFTPError) -> UInt64 {
        guard remaining >= 8 else { throw .protocolViolation("truncated uint64") }
        var v: UInt64 = 0
        for i in 0 ..< 8 { v = v << 8 | UInt64(bytes[offset + i]) }
        offset += 8
        return v
    }

    /// A length-prefixed byte string of at most `max` bytes.
    mutating func string(max: Int) throws(SFTPError) -> [UInt8] {
        let n = try u32()
        guard n <= UInt32(remaining), Int(n) <= max else { throw .protocolViolation("string length \(n)") }
        defer { offset += Int(n) }
        return Array(bytes[offset ..< offset + Int(n)])
    }

    /// A string that must be valid UTF-8 (status messages are shown to the
    /// user only after DisplayPolicy; invalid bytes are replaced here).
    mutating func lossyText(max: Int) throws(SFTPError) -> String {
        String(decoding: try string(max: max), as: UTF8.self)
    }

    /// All remaining bytes.
    mutating func rest() -> [UInt8] {
        defer { offset = bytes.count }
        return Array(bytes[offset...])
    }

    func expectEnd() throws(SFTPError) {
        guard isAtEnd else { throw .protocolViolation("\(remaining) trailing bytes") }
    }
}

struct WireWriter {
    private(set) var bytes: [UInt8] = []

    mutating func u8(_ v: UInt8) { bytes.append(v) }

    mutating func u32(_ v: UInt32) {
        bytes += [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
    }

    mutating func u64(_ v: UInt64) {
        u32(UInt32(v >> 32))
        u32(UInt32(v & 0xFFFF_FFFF))
    }

    mutating func string(_ b: [UInt8]) {
        u32(UInt32(b.count))
        bytes += b
    }

    mutating func string(_ s: String) { string(Array(s.utf8)) }

    mutating func raw(_ b: [UInt8]) { bytes += b }
}

/// Splits the byte stream into packets. A length above `maxPacket` or below
/// one byte ends the session before anything is allocated for it.
struct PacketFramer {
    let maxPacket: Int
    private var buffer: [UInt8] = []
    private var start = 0

    init(maxPacket: Int) { self.maxPacket = maxPacket }

    mutating func append(_ data: Data) {
        // Drop consumed bytes now and then instead of on every packet.
        if start > 1 << 20 {
            buffer.removeFirst(start)
            start = 0
        }
        buffer += data
    }

    /// The next complete packet (type byte first), or nil if more input is needed.
    mutating func next() throws(SFTPError) -> [UInt8]? {
        guard buffer.count - start >= 4 else { return nil }
        var len = 0
        for i in 0 ..< 4 { len = len << 8 | Int(buffer[start + i]) }
        guard len >= 1, len <= maxPacket else { throw .protocolViolation("packet length \(len)") }
        guard buffer.count - start - 4 >= len else { return nil }
        let packet = Array(buffer[start + 4 ..< start + 4 + len])
        start += 4 + len
        if start == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            start = 0
        }
        return packet
    }
}
