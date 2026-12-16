import FileProvider
import Foundation

final class Service: NSObject, SpikeAgent {
    func ping(reply: @escaping (String) -> Void) {
        let env = ProcessInfo.processInfo.environment
        reply("pong pid=\(getpid()) ppid=\(getppid()) SSH_AUTH_SOCK=\(env["SSH_AUTH_SOCK"] ?? "<unset>")")
    }

    func domainOp(_ op: String, reply: @escaping (String) -> Void) {
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("spike"), displayName: "Fernwerk Spike")
        switch op {
        case "add":
            NSFileProviderManager.add(domain) { e in reply("agent add: \(e.map { "\($0)" } ?? "ok")") }
        case "remove":
            NSFileProviderManager.remove(domain) { e in reply("agent remove: \(e.map { "\($0)" } ?? "ok")") }
        case "list":
            NSFileProviderManager.getDomainsWithCompletionHandler { d, e in
                reply("agent list: \(d.map { "\($0.identifier.rawValue)" }) err=\(e.map { "\($0)" } ?? "none")")
            }
        case "signal":
            guard let m = NSFileProviderManager(for: domain) else { return reply("agent signal: no manager") }
            m.signalEnumerator(for: .workingSet) { e in reply("agent signal: \(e.map { "\($0)" } ?? "ok")") }
        default: reply("unknown op")
        }
    }

    func sshInit(_ alias: String, unknownHostKey: Bool, reply: @escaping (String) -> Void) {
        DispatchQueue.global().async { reply(runSSH(alias, unknownHostKey: unknownHostKey)) }
    }
}

func runSSH(_ alias: String, unknownHostKey: Bool) -> String {
    let cm = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/fernwerk-spike/cm")
    try? FileManager.default.createDirectory(at: cm, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var args = ["-o", "BatchMode=yes"]
    if unknownHostKey {
        args += ["-o", "UserKnownHostsFile=/dev/null", "-o", "GlobalKnownHostsFile=/dev/null",
                 "-o", "StrictHostKeyChecking=yes", "-o", "ControlMaster=no", "-o", "ControlPath=none"]
    } else {
        args += ["-o", "ControlMaster=auto", "-o", "ControlPath=\(cm.path)/%C", "-o", "ControlPersist=600"]
    }
    args += ["-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3", "-s", "--", alias, "sftp"]
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    p.arguments = args
    let inP = Pipe(), outP = Pipe(), errP = Pipe()
    p.standardInput = inP; p.standardOutput = outP; p.standardError = errP
    let t0 = Date()
    do { try p.run() } catch { return "spawn failed: \(error)" }
    // SSH_FXP_INIT, version 3
    inP.fileHandleForWriting.write(Data([0, 0, 0, 5, 1, 0, 0, 0, 3]))
    var answer = "no reply"
    let sem = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        let h = outP.fileHandleForReading
        let lenD = h.readData(ofLength: 4)
        guard lenD.count == 4 else { answer = "eof before VERSION"; sem.signal(); return }
        let len = lenD.reduce(0) { $0 << 8 | Int($1) }
        guard len > 0, len < 65536 else { answer = "bad length \(len)"; sem.signal(); return }
        let body = h.readData(ofLength: len)
        let b = [UInt8](body)
        guard b.count == len, b[0] == 2 else { answer = "unexpected packet type \(b.first ?? 0)"; sem.signal(); return }
        let ver = b[1..<5].reduce(0) { $0 << 8 | Int($1) }
        var exts: [String] = []
        var i = 5
        func str() -> String? {
            guard i + 4 <= b.count else { return nil }
            let n = b[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }; i += 4
            guard i + n <= b.count else { return nil }
            defer { i += n }
            return String(decoding: b[i..<i + n], as: UTF8.self)
        }
        while let name = str(), let data = str() { exts.append("\(name)=\(data)") }
        answer = "VERSION \(ver) exts=\(exts)"
        sem.signal()
    }
    let ok = sem.wait(timeout: .now() + 60) == .success
    let elapsed = String(format: "%.1fs", Date().timeIntervalSince(t0))
    try? inP.fileHandleForWriting.close()
    if !ok { p.terminate() }
    p.waitUntilExit()
    let err = String(decoding: errP.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    return "\(ok ? answer : "TIMEOUT (\(answer))") in \(elapsed); exit=\(p.terminationStatus); stderr=\(err.split(separator: "\n").suffix(4))"
}

final class Delegate: NSObject, NSXPCListenerDelegate {
    func listener(_ l: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        NSLog("fernwerk-spike agent: connection from pid %d", c.processIdentifier)
        c.exportedInterface = NSXPCInterface(with: SpikeAgent.self)
        c.exportedObject = Service()
        c.resume()
        return true
    }
}

@main enum AgentMain {
    static func main() {
        if CommandLine.arguments.count > 2, CommandLine.arguments[1] == "ssh" {
            print(runSSH(CommandLine.arguments[2], unknownHostKey: false)); exit(0)
        }
        NSLog("fernwerk-spike agent: started pid %d", getpid())
        let d = Delegate()
        let l = NSXPCListener(machServiceName: machName)
        l.delegate = d
        l.resume()
        withExtendedLifetime(d) { dispatchMain() }
    }
}
