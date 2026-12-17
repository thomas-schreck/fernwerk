import FernwerkCore
import Foundation
import Testing

@testable import FernwerkDaemon

/// Regression tests for the security audit of 17.12.2026 (D26).
@Suite(.serialized) struct AuditTests {
    /// A folder whose listing does not fit one frame: many links with long
    /// targets. Before, the worker ended on "frame too large" (A4).
    @Test func listingLargerThanOneFrame() async throws {
        let m = try LocalMount.start()
        let target = String(repeating: "t", count: 1000)
        for i in 0 ..< 1500 { try FileManager.default.createSymbolicLink(atPath: m.file("link\(i)"), withDestinationPath: target) }
        try m.write("plain", "x")
        let result = try await m.session.listDirectory("")
        // The links point outside the mount and are hidden; the listing arrives.
        #expect(result.entries.map(\.name) == ["plain"] && result.hidden == 1500)
        await m.stop()
    }

    /// Sizes the extension and the database cannot hold are not passed on (A2).
    @Test func entriesWithImpossibleSizesAreHidden() async throws {
        let m = try LocalMount.start()
        let s = m.session
        let ok = WorkerEntry(name: Array("a".utf8), type: .file, size: UInt64(Int64.max), mtime: 1)
        let big = WorkerEntry(name: Array("b".utf8), type: .file, size: UInt64(Int64.max) + 1, mtime: 1)
        let late = WorkerEntry(name: Array("c".utf8), type: .file, size: 1, mtime: UInt64(UInt32.max) + 1)
        #expect(await s.validate(ok, folder: []) != nil)
        #expect(await s.validate(big, folder: []) == nil)
        #expect(await s.validate(late, folder: []) == nil)
        await m.stop()
    }

    /// A datagram with more descriptors than allowed: all of them are
    /// closed, none stays open in the receiver (A6).
    @Test func surplusDescriptorsAreClosed() throws {
        // Copies of a pipe of this test's own are sent and counted: tests run
        // in parallel, so a count of every descriptor would see theirs.
        var pipeFDs: [Int32] = [0, 0]
        #expect(pipe(&pipeFDs) == 0)
        defer { pipeFDs.forEach { close($0) } }
        var marker = stat()
        #expect(fstat(pipeFDs[0], &marker) == 0)
        func openCount() -> Int {
            (0 ..< 4096).filter { fd in
                var st = stat()
                return fstat(Int32(fd), &st) == 0 && st.st_dev == marker.st_dev && st.st_ino == marker.st_ino
            }.count
        }
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0)
        defer { fds.forEach { close($0) } }
        let before = openCount()

        let count = 64
        let space = MemoryLayout<cmsghdr>.size + 4 * count
        var control = [UInt8](repeating: 0, count: (space + 3) & ~3)
        control.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: cmsghdr(cmsg_len: socklen_t(space), cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS), as: cmsghdr.self)
            for i in 0 ..< count {
                raw.storeBytes(of: pipeFDs[0], toByteOffset: MemoryLayout<cmsghdr>.size + 4 * i, as: Int32.self)
            }
        }
        var byte: UInt8 = 1
        let sent = withUnsafeMutablePointer(to: &byte) { p -> Int in
            var iov = iovec(iov_base: p, iov_len: 1)
            return control.withUnsafeMutableBytes { c in
                withUnsafeMutablePointer(to: &iov) { iovp in
                    var msg = msghdr()
                    msg.msg_iov = iovp
                    msg.msg_iovlen = 1
                    msg.msg_control = c.baseAddress
                    msg.msg_controllen = socklen_t(c.count)
                    return sendmsg(fds[0], &msg, 0)
                }
            }
        }
        #expect(sent == 1)
        #expect(throws: (any Error).self) { try FrameSocket(fd: dup(fds[1])).receive() }
        #expect(openCount() == before)
    }
}
