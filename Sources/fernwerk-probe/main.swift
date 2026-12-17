import Darwin
import FernwerkCore
import FernwerkWorker
import Foundation

// Test helper, never part of the app bundle: enters the worker's sandbox
// profile (FernwerkWorker.Sandbox) and runs one probe from the command line,
// printing the result. The probes are hexwerk's (SandboxedChild.swift, same
// author, MIT): what a compromised worker would try.
let probe = CommandLine.arguments.dropFirst().first ?? ""
do { try Sandbox.enter() } catch {
    print("sandbox failed: \(error)")
    exit(1)
}
if probe.hasPrefix("hostile-") { Hostile.run(String(probe.dropFirst(8))) }
print(Probe.run(probe))

/// A compromised worker for the daemon's tests: says ready, then answers
/// the first request with something a real worker never sends.
enum Hostile {
    static func run(_ mode: String) -> Never {
        let socket = FrameSocket(fd: 5)
        try? socket.send(WorkerReply.ready(loginDirectory: "/srv").encode(id: 0))
        guard let (frame, _) = try? socket.receive() ?? nil, let (id, _) = try? WorkerRequest.decode(frame) else { exit(1) }
        let entry = WorkerEntry(name: Array("x".utf8), type: .file)
        switch mode {
        case "unknown-id": try? socket.send(WorkerReply.entry(entry).encode(id: id + 99))
        case "wrong-kind": try? socket.send(WorkerReply.text("/etc").encode(id: id))
        case "descriptor": try? socket.send(WorkerReply.entry(entry).encode(id: id), descriptor: dup(0))
        case "garbage": try? socket.send([138, 0, 0, 0, 1, 0xFF])
        case "trailing": try? socket.send(WorkerReply.done.encode(id: id) + [0])
        case "too-many-entries":
            var w =
                [UInt8(130)] + withUnsafeBytes(of: id.bigEndian, Array.init) + [1] + withUnsafeBytes(of: UInt32(2001).bigEndian, Array.init)
            w += [UInt8](repeating: 0, count: 64)
            try? socket.send(w)
        case "endless-listing":
            let chunk = [WorkerEntry](repeating: entry, count: WorkerProtocol.entriesPerFrame)
            for _ in 0 ..< 60 { try? socket.send(WorkerReply.entries(chunk, last: false).encode(id: id)) }
        case "empty-frames":
            for _ in 0 ..< 5 { try? socket.send(WorkerReply.entries([], last: false).encode(id: id)) }
        case "progress-back":
            try? socket.send(WorkerReply.progress(done: 10, total: 100).encode(id: id))
            try? socket.send(WorkerReply.progress(done: 5, total: 100).encode(id: id))
        case "progress-stall":
            for _ in 0 ..< 50 {
                try? socket.send(WorkerReply.progress(done: 10, total: 100).encode(id: id))
                usleep(50_000)
            }
        case "hostile-names":
            let names = ["..", ".", "a/b", "ok", "e\u{202E}vil", "x\u{1B}[2J", "Evil.app"]
            var list = names.map { WorkerEntry(name: Array($0.utf8), type: $0 == "Evil.app" ? .directory : .file) }
            list.append(WorkerEntry(name: Array("link".utf8), type: .symlink, linkTarget: Array("/etc/passwd".utf8)))
            list.append(WorkerEntry(name: Array("dev".utf8), type: .other))
            try? socket.send(WorkerReply.entries(list, last: true).encode(id: id))
        default: break  // "silent": never answers
        }
        while true { sleep(60) }
    }
}

enum Probe {
    static func run(_ probe: String) -> String {
        let colon = probe.firstIndex(of: ":")
        let name = String(probe[..<(colon ?? probe.endIndex)])
        let arg = colon.map { String(probe[probe.index(after: $0)...]) } ?? ""
        switch name {
        case "open":
            let fd = open(arg, O_RDONLY)
            defer { if fd >= 0 { close(fd) } }
            return fd >= 0 ? "opened" : "errno \(errno)"
        case "write":
            let fd = open(arg, O_WRONLY | O_CREAT, 0o600)
            defer { if fd >= 0 { close(fd) } }
            return fd >= 0 ? "opened" : "errno \(errno)"
        case "list":
            guard let d = opendir(arg) else { return "errno \(errno)" }
            closedir(d)
            return "listed"
        case "stat":
            var st = stat()
            return stat(arg, &st) == 0 ? "ok" : "errno \(errno)"
        case "connect":
            // `connect:<port>` on 127.0.0.1, `connect:/path` to a Unix socket.
            // macOS's sandbox does not mediate creating an Internet socket,
            // only what can be done with it, so the probe connects.
            return connect(arg)
        case "fork":
            // fork() is unavailable in Swift; the child only exits.
            typealias Fork = @convention(c) () -> pid_t
            guard let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "fork") else { return "no fork" }
            let pid = unsafeBitCast(f, to: Fork.self)()
            if pid == 0 { _exit(0) }
            guard pid > 0 else { return "errno \(errno)" }
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            return "forked"
        case "exec":
            var pid: pid_t = 0
            var argv: [UnsafeMutablePointer<CChar>?] = [strdup(arg), nil]
            defer { free(argv[0]) }
            let rc = posix_spawn(&pid, arg, nil, nil, &argv, nil)
            guard rc == 0 else { return "errno \(rc)" }
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            return "started"
        case "mach": return machLookup(arg)
        case "signal-parent":
            // Signal 0 checks permission only. The XPC service's parent is
            // launchd, so its probe names the app's process (#134).
            return kill(Int32(arg) ?? getppid(), 0) == 0 ? "sent" : "errno \(errno)"
        case "procargs":
            // argv and environment of another process.
            var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, Int32(arg) ?? getppid()]
            return sysctlProbe(&mib)
        case "procall":
            // Other processes in the list (the child sees itself in any case).
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
            var size = 0
            guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0 else { return "errno \(errno)" }
            var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 16)
            size = procs.count * MemoryLayout<kinfo_proc>.stride
            guard sysctl(&mib, u_int(mib.count), &procs, &size, nil, 0) == 0 else { return "errno \(errno)" }
            let others = procs.prefix(size / MemoryLayout<kinfo_proc>.stride).filter { $0.kp_proc.p_pid != getpid() }
            return others.isEmpty ? "only self" : "others"
        case "pidpath":
            var buf = [CChar](repeating: 0, count: 4096)
            let n = proc_pidpath(Int32(arg) ?? getppid(), &buf, UInt32(buf.count))
            return n > 0 ? "read" : "errno \(errno)"
        case "pidinfo":
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            let n = proc_pidinfo(Int32(arg) ?? getppid(), PROC_PIDTBSDINFO, 0, &info, size)
            return n == size ? "read" : "errno \(errno)"
        case "listpids":
            // Pids of all processes (process-info-listpids).
            var pids = [pid_t](repeating: 0, count: 8192)
            let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
            guard n > 0 else { return "errno \(errno)" }
            return pids.prefix(Int(n)).contains { $0 != getpid() && $0 != 0 } ? "others" : "only self"
        case "rusage":
            // Resource usage of another process (process-info-rusage).
            var info = rusage_info_v0()
            let rc = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(Int32(arg) ?? getppid(), RUSAGE_INFO_V0, $0)
                }
            }
            return rc == 0 ? "read" : "errno \(errno)"
        case "iokit": return ioKitProperty(arg.isEmpty ? "IOPlatformSerialNumber" : arg)
        case "fds":
            return (0 ..< 1024).filter { fcntl($0, F_GETFD) >= 0 }.map(String.init).joined(separator: ",")
        case "fdpass":
            // V3: a descriptor received over the control socket (fd 5) can be
            // written, as the worker does for a download.
            guard let message = try? FrameSocket(fd: 5).receive(), let d = message.descriptor else { return "no descriptor" }
            let bytes = Array("passed".utf8)
            let n = pwrite(d, bytes, bytes.count, 0)
            close(d)
            return n == bytes.count ? "written" : "errno \(errno)"
        default:
            return "unknown probe"
        }
    }

    private static func sysctlProbe(_ mib: inout [Int32]) -> String {
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0 else { return "errno \(errno)" }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &buf, &size, nil, 0) == 0 else { return "errno \(errno)" }
        return size > 0 ? "read" : "empty"
    }

    /// Looked up at run time, so the CLI does not link IOKit for a probe.
    private static func ioKitProperty(_ key: String) -> String {
        // IOServiceGetMatchingService consumes the matching dictionary.
        typealias Matching = @convention(c) (UnsafePointer<CChar>) -> UnsafeMutableRawPointer?
        typealias GetService = @convention(c) (mach_port_t, UnsafeMutableRawPointer?) -> io_object_t
        typealias CreateProperty = @convention(c) (io_object_t, CFString, CFAllocator?, UInt32) -> Unmanaged<CFTypeRef>?
        guard let lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
            let m = dlsym(lib, "IOServiceMatching"), let g = dlsym(lib, "IOServiceGetMatchingService"),
            let c = dlsym(lib, "IORegistryEntryCreateCFProperty")
        else { return "no IOKit" }
        let matching = unsafeBitCast(m, to: Matching.self)("IOPlatformExpertDevice")
        let service = unsafeBitCast(g, to: GetService.self)(0, matching)  // 0: kIOMainPortDefault
        guard service != 0 else { return "no service" }
        let value = unsafeBitCast(c, to: CreateProperty.self)(service, key as CFString, nil, 0)?.takeRetainedValue()
        return value == nil ? "denied" : "read"
    }

    private static func machLookup(_ name: String) -> String {
        typealias LookUp = @convention(c) (mach_port_t, UnsafePointer<CChar>, UnsafeMutablePointer<mach_port_t>) -> kern_return_t
        let all = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        guard let f = dlsym(all, "bootstrap_look_up"), let bp = dlsym(all, "bootstrap_port") else { return "no bootstrap" }
        var port: mach_port_t = 0
        let kr = unsafeBitCast(f, to: LookUp.self)(bp.load(as: mach_port_t.self), name, &port)
        return kr == KERN_SUCCESS ? "found" : "kr \(kr)"
    }

    private static func connect(_ target: String) -> String {
        // Looked up at run time, as in hexwerk.

        typealias SocketFn = @convention(c) (Int32, Int32, Int32) -> Int32
        typealias ConnectFn = @convention(c) (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32
        let all = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        guard let s = dlsym(all, "socket"), let c = dlsym(all, "connect") else { return "no socket API" }
        let socketFn = unsafeBitCast(s, to: SocketFn.self), connectFn = unsafeBitCast(c, to: ConnectFn.self)
        let unix = target.hasPrefix("/")
        let fd = socketFn(unix ? AF_UNIX : AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return "socket errno \(errno)" }
        defer { close(fd) }
        let rc: Int32
        if unix {
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                for (i, b) in target.utf8.prefix(buf.count - 1).enumerated() { buf[i] = b }
            }
            rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connectFn(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
        } else {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(target) ?? 9).bigEndian
            addr.sin_addr.s_addr = in_addr_t(0x7F00_0001).bigEndian
            rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connectFn(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        return rc == 0 ? "connected" : "errno \(errno)"
    }
}
