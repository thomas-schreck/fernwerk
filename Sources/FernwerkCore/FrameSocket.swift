import Foundation

/// One end of the daemon–worker socket pair: `AF_UNIX`, `SOCK_DGRAM`, so
/// every frame is one datagram and a passed descriptor belongs to exactly
/// one frame. Blocking I/O; `send` may be called from any thread.
public final class FrameSocket: @unchecked Sendable {
    public let fd: Int32
    private let sendLock = NSLock()

    /// Takes ownership of `fd`.
    public init(fd: Int32) {
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var size = Int32(WorkerProtocol.maxFrame + 64 * 1024)
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { Darwin.close(fd) }

    /// A connected pair, both ends close-on-exec.
    public static func pair() throws -> (FrameSocket, FrameSocket) {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        for f in fds { _ = fcntl(f, F_SETFD, FD_CLOEXEC) }
        return (FrameSocket(fd: fds[0]), FrameSocket(fd: fds[1]))
    }

    /// Ends both directions; a blocked `receive` on either end returns.
    public func shutdown() { Darwin.shutdown(fd, SHUT_RDWR) }

    public func send(_ frame: [UInt8], descriptor: Int32? = nil) throws {
        guard frame.count <= WorkerProtocol.maxFrame else { throw ProtocolViolation("frame too large") }
        sendLock.lock()
        defer { sendLock.unlock() }
        var frame = frame
        let space = Int(Self.cmsgSpace(MemoryLayout<Int32>.size))
        var control = [UInt8](repeating: 0, count: descriptor == nil ? 0 : space)
        let rc: Int = frame.withUnsafeMutableBytes { buf in
            var iov = iovec(iov_base: buf.baseAddress, iov_len: buf.count)
            return control.withUnsafeMutableBytes { cbuf in
                withUnsafeMutablePointer(to: &iov) { iovp in
                    var msg = msghdr()
                    msg.msg_iov = iovp
                    msg.msg_iovlen = 1
                    if let descriptor {
                        msg.msg_control = cbuf.baseAddress
                        msg.msg_controllen = socklen_t(space)
                        let cmsg = cbuf.baseAddress!.assumingMemoryBound(to: cmsghdr.self)
                        cmsg.pointee.cmsg_len = socklen_t(Self.cmsgLen(MemoryLayout<Int32>.size))
                        cmsg.pointee.cmsg_level = SOL_SOCKET
                        cmsg.pointee.cmsg_type = SCM_RIGHTS
                        (cbuf.baseAddress! + Self.cmsgDataOffset).storeBytes(of: descriptor, as: Int32.self)
                    }
                    // A full receive queue makes a Unix datagram socket fail
                    // with ENOBUFS instead of blocking (BSD): wait and retry,
                    // for at most 30 s.
                    var waited = 0
                    var pause: UInt32 = 200
                    while true {
                        let n = sendmsg(fd, &msg, 0)
                        if n < 0 && errno == EINTR { continue }
                        if n < 0 && (errno == ENOBUFS || errno == EAGAIN) && waited < 30_000_000 {
                            usleep(pause)
                            waited += Int(pause)
                            pause = min(pause * 2, 20_000)
                            continue
                        }
                        return n
                    }
                }
            }
        }
        guard rc == frame.count else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    /// The next frame and the descriptor that came with it, if any. Returns
    /// nil when the other end is gone. More than one descriptor, or a
    /// truncated datagram, is a protocol violation; any descriptors received
    /// are closed in that case.
    public func receive() throws -> (frame: [UInt8], descriptor: Int32?)? {
        var buffer = [UInt8](repeating: 0, count: WorkerProtocol.maxFrame + 1)
        // Room for every descriptor the kernel lets one datagram carry: what
        // does not fit is installed in this process all the same, but its
        // number is cut off and it could never be closed (audit A6).
        let space = Int(Self.cmsgSpace(MemoryLayout<Int32>.size * 1024))
        var control = [UInt8](repeating: 0, count: space)
        var flags: Int32 = 0
        var controlLength = 0
        let n: Int = buffer.withUnsafeMutableBytes { buf in
            var iov = iovec(iov_base: buf.baseAddress, iov_len: buf.count)
            return control.withUnsafeMutableBytes { cbuf in
                withUnsafeMutablePointer(to: &iov) { iovp in
                    var msg = msghdr()
                    msg.msg_iov = iovp
                    msg.msg_iovlen = 1
                    msg.msg_control = cbuf.baseAddress
                    msg.msg_controllen = socklen_t(space)
                    while true {
                        let r = recvmsg(fd, &msg, 0)
                        if r < 0 && errno == EINTR { continue }
                        flags = msg.msg_flags
                        controlLength = Int(msg.msg_controllen)
                        return r
                    }
                }
            }
        }
        if n < 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let descriptors = Self.descriptors(in: control, length: controlLength)
        if n == 0 && descriptors.isEmpty { return nil }
        guard flags & (MSG_TRUNC | MSG_CTRUNC) == 0, n <= WorkerProtocol.maxFrame, descriptors.count <= 1 else {
            for d in descriptors { Darwin.close(d) }
            throw ProtocolViolation("bad datagram")
        }
        if let d = descriptors.first { _ = fcntl(d, F_SETFD, FD_CLOEXEC) }
        return (Array(buffer.prefix(n)), descriptors.first)
    }

    private static func descriptors(in control: [UInt8], length: Int) -> [Int32] {
        var out: [Int32] = []
        var offset = 0
        let header = MemoryLayout<cmsghdr>.size
        while offset + header <= length {
            let (len, level, type) = control.withUnsafeBytes { raw -> (Int, Int32, Int32) in
                let c = raw.loadUnaligned(fromByteOffset: offset, as: cmsghdr.self)
                return (Int(c.cmsg_len), c.cmsg_level, c.cmsg_type)
            }
            guard len >= header else { break }
            // A cut-off message still names the descriptors that fit.
            let end = min(offset + len, length)
            if level == SOL_SOCKET && type == SCM_RIGHTS {
                var p = offset + cmsgDataOffset
                while p + 4 <= end {
                    out.append(control.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: p, as: Int32.self) })
                    p += 4
                }
            }
            offset += align(len)
        }
        return out
    }

    // CMSG_* macros are not imported into Swift.
    private static func align(_ n: Int) -> Int { (n + 3) & ~3 }
    private static var cmsgDataOffset: Int { align(MemoryLayout<cmsghdr>.size) }
    private static func cmsgLen(_ n: Int) -> Int { cmsgDataOffset + n }
    private static func cmsgSpace(_ n: Int) -> Int { cmsgDataOffset + align(n) }
}
