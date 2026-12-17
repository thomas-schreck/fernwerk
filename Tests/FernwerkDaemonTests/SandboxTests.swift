import FernwerkCore
import Foundation
import Testing

let buildDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent(".build/debug")

/// Runs the probe helper: the worker's sandbox profile, then one probe.
func probe(_ name: String, extra: [Int32: Int32] = [:]) throws -> String {
    let exe = buildDirectory.appendingPathComponent("fernwerk-probe").path
    try #require(FileManager.default.isExecutableFile(atPath: exe), "swift build missing")
    let out = try Spawn.pipe()
    let devNull = open("/dev/null", O_RDWR | O_CLOEXEC)
    defer { close(devNull) }
    var map: [Int32: Int32] = [0: devNull, 1: out.write, 2: devNull]
    for (k, v) in extra { map[k] = v }
    let pid = try Spawn.run(exe, arguments: [name], environment: [:], descriptors: map)
    close(out.write)
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = read(out.read, &buffer, buffer.count)
        if n <= 0 { break }
        data.append(contentsOf: buffer.prefix(n))
    }
    close(out.read)
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Plan 12, worker sandbox probes (V5): what a compromised worker would try.
@Suite struct SandboxTests {
    @Test func noFiles() throws {
        let secret = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-\(UUID().uuidString)")
        try Data("secret".utf8).write(to: secret)
        defer { try? FileManager.default.removeItem(at: secret) }
        #expect(try probe("open:" + secret.path) == "errno \(EPERM)")
        // Only where it exists (not on CI runners): a missing file answers
        // ENOENT, which says nothing about the sandbox.
        let sshConfig = NSHomeDirectory() + "/.ssh/config"
        if FileManager.default.fileExists(atPath: sshConfig) {
            #expect(try probe("open:" + sshConfig) == "errno \(EPERM)")
        }
        #expect(try probe("open:/etc/hosts") == "errno \(EPERM)")
        #expect(try probe("list:/") == "errno \(EPERM)")
        #expect(try probe("list:" + NSHomeDirectory()) == "errno \(EPERM)")
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-\(UUID().uuidString)")
        #expect(try probe("write:" + target.path) == "errno \(EPERM)")
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test func noNetwork() throws {
        #expect(try probe("connect:22") == "errno \(EPERM)")
        #expect(try probe("connect:/var/run/syslog") == "errno \(EPERM)")
        if let sock = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] {
            #expect(try probe("connect:" + sock) == "errno \(EPERM)")
        }
    }

    @Test func noProcessesMachOrHardware() throws {
        let me = getpid()
        #expect(try probe("fork") == "errno \(EPERM)")
        #expect(try probe("exec:/usr/bin/ssh") == "errno \(EPERM)")
        #expect(try probe("mach:com.apple.cfprefsd.daemon") != "found")
        #expect(try probe("mach:com.apple.SecurityServer") != "found")
        #expect(try probe("mach:BZ2FAUGS9B.de.schreck-thomas.fernwerk.control") != "found")
        #expect(try probe("signal-parent:\(me)") == "errno \(EPERM)")
        #expect(try probe("procargs:\(me)") == "errno \(EPERM)")
        #expect(try probe("procall") == "errno \(EPERM)")
        #expect(try probe("pidpath:\(me)") == "errno \(EPERM)")
        #expect(try probe("pidinfo:\(me)") == "errno \(EPERM)")
        #expect(try probe("listpids") == "errno \(EPERM)")
        #expect(try probe("iokit") == "denied")
    }

    @Test func onlyMappedDescriptorsReachTheChild() throws {
        let devNull = open("/dev/null", O_RDONLY)
        let leaked = fcntl(devNull, F_DUPFD, 10)  // not close-on-exec
        close(devNull)
        defer { close(leaked) }
        #expect(try probe("fds") == "0,1,2")
    }

    /// V3: a descriptor passed with SCM_RIGHTS into the sandboxed process
    /// can be written, although the sandbox denies opening any file.
    @Test func passedDescriptorIsWritable() throws {
        let (mine, theirs) = try FrameSocket.pair()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        let fd = open(file.path, O_RDWR)
        try mine.send([1, 2, 3], descriptor: fd)
        close(fd)
        #expect(try probe("fdpass", extra: [5: theirs.fd]) == "written")
        #expect(try String(contentsOf: file, encoding: .utf8) == "passed")
    }
}
