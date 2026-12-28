import Foundation

/// Single SFTP requests. Paths are server paths; FernwerkCore's PathPolicy
/// and fernwerkd decide which paths may be asked for at all.
extension SFTPClient {
    public func realpath(_ path: String) async throws -> String {
        let reply = try await request(PacketType.realpath, expect: PacketType.name) { $0.string(path) }
        let entries = try Self.names(reply)
        guard entries.count == 1, let name = entries[0].nameString else {
            throw SFTPError.protocolViolation("REALPATH returned \(entries.count) names")
        }
        return name
    }

    public func lstat(_ path: String) async throws -> Attributes {
        try Self.attributes(try await request(PacketType.lstat, expect: PacketType.attrs) { $0.string(path) })
    }

    public func stat(_ path: String) async throws -> Attributes {
        try Self.attributes(try await request(PacketType.stat, expect: PacketType.attrs) { $0.string(path) })
    }

    public func fstat(_ handle: Handle) async throws -> Attributes {
        try Self.attributes(try await request(PacketType.fstat, expect: PacketType.attrs) { $0.string(handle.bytes) })
    }

    public func open(_ path: String, flags: OpenFlags, attributes: Attributes = Attributes()) async throws -> Handle {
        let reply = try await request(PacketType.open, expect: PacketType.handle) { w in
            w.string(path)
            w.u32(flags.rawValue)
            attributes.encode(&w)
        }
        return try Self.handle(reply)
    }

    public func close(_ handle: Handle) async throws {
        try Self.expectOK(try await request(PacketType.close, expect: nil) { $0.string(handle.bytes) })
    }

    /// Up to `length` bytes at `offset`; nil at end of file. The server may
    /// return fewer bytes, never more (checked in the reader).
    public func read(_ handle: Handle, offset: UInt64, length: Int) async throws -> [UInt8]? {
        let reply = try await request(PacketType.read, expect: PacketType.data, isData: true, maxData: length) { w in
            w.string(handle.bytes)
            w.u64(offset)
            w.u32(UInt32(length))
        }
        switch reply {
        case .data(let bytes): return bytes
        case .status(StatusCode.eof, _): return nil
        case .status(let code, let message):
            try Self.check(code: code, message: message)
            throw SFTPError.protocolViolation("READ answered with OK")
        default: throw SFTPError.protocolViolation("unexpected reply to READ")
        }
    }

    public func write(_ handle: Handle, offset: UInt64, bytes: [UInt8]) async throws {
        let reply = try await request(PacketType.write, expect: nil, isData: true) { w in
            w.string(handle.bytes)
            w.u64(offset)
            w.string(bytes)
        }
        try Self.expectOK(reply)
    }

    public func fsetstat(_ handle: Handle, _ attributes: Attributes) async throws {
        try Self.expectOK(
            try await request(PacketType.fsetstat, expect: nil) { w in
                w.string(handle.bytes)
                attributes.encode(&w)
            })
    }

    public func fsync(_ handle: Handle) async throws {
        _ = try await extended(ServerInfo.fsync, expectReply: false, timeout: configuration.fsyncTimeout) {
            $0.string(handle.bytes)
        }
    }

    static let maxKeptName = 255

    /// All entries of a folder except "." and "..", at most
    /// `maxEntriesPerFolder` (plan 7.3).
    public func listDirectory(_ path: String) async throws -> [NameEntry] {
        let handle = try Self.handle(try await request(PacketType.opendir, expect: PacketType.handle) { $0.string(path) })
        var out: [NameEntry] = []
        do {
            while true {
                let reply = try await request(PacketType.readdir, expect: PacketType.name) { $0.string(handle.bytes) }
                if case .status(StatusCode.eof, _) = reply { break }
                for var e in try Self.names(reply) where e.name != [0x2E] && e.name != [0x2E, 0x2E] {
                    // No Mac name is longer than 255 bytes. Keeping only "/"
                    // bounds the memory (up to 4 KiB per name otherwise,
                    // audit A11); a name with a slash is hidden by the name
                    // policy and refused by the recursive delete.
                    if e.name.count > Self.maxKeptName { e.name = [0x2F] }
                    out.append(e)
                    if out.count > configuration.maxEntriesPerFolder {
                        throw SFTPError.limitExceeded("more than \(configuration.maxEntriesPerFolder) entries")
                    }
                }
            }
        } catch {
            try? await close(handle)
            throw error
        }
        try await close(handle)
        return out
    }

    /// The raw link text; FernwerkCore's SymlinkPolicy decides what is shown.
    public func readlink(_ path: String) async throws -> [UInt8] {
        let entries = try Self.names(try await request(PacketType.readlink, expect: PacketType.name) { $0.string(path) })
        guard entries.count == 1 else { throw SFTPError.protocolViolation("READLINK returned \(entries.count) names") }
        return entries[0].name
    }

    public func remove(_ path: String) async throws {
        try Self.expectOK(try await request(PacketType.remove, expect: nil) { $0.string(path) })
    }

    public func rmdir(_ path: String) async throws {
        try Self.expectOK(try await request(PacketType.rmdir, expect: nil) { $0.string(path) })
    }

    /// With the server's default mode (plan 7.7).
    public func mkdir(_ path: String) async throws {
        try Self.expectOK(
            try await request(PacketType.mkdir, expect: nil) { w in
                w.string(path)
                Attributes().encode(&w)
            })
    }

    /// Plain RENAME: OpenSSH fails if `to` exists, so this never overwrites.
    public func rename(_ from: String, to: String) async throws {
        try Self.expectOK(
            try await request(PacketType.rename, expect: nil) { w in
                w.string(from)
                w.string(to)
            })
    }

    /// Atomic replace; requires `posix-rename@openssh.com`.
    public func posixRename(_ from: String, to: String) async throws {
        _ = try await extended(ServerInfo.posixRename, expectReply: false) { w in
            w.string(from)
            w.string(to)
        }
    }

    // MARK: Reply helpers

    static func attributes(_ reply: Reply) throws -> Attributes {
        switch reply {
        case .attrs(let a): return a
        case .status(let code, let message):
            try check(code: code, message: message)
            throw SFTPError.protocolViolation("expected ATTRS")
        default: throw SFTPError.protocolViolation("expected ATTRS")
        }
    }

    static func handle(_ reply: Reply) throws -> Handle {
        switch reply {
        case .handle(let h): return h
        case .status(let code, let message):
            try check(code: code, message: message)
            throw SFTPError.protocolViolation("expected HANDLE")
        default: throw SFTPError.protocolViolation("expected HANDLE")
        }
    }

    static func names(_ reply: Reply) throws -> [NameEntry] {
        switch reply {
        case .name(let n): return n
        case .status(let code, let message):
            try check(code: code, message: message)
            throw SFTPError.protocolViolation("expected NAME")
        default: throw SFTPError.protocolViolation("expected NAME")
        }
    }
}
