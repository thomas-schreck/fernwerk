import Foundation

// Spike only (S1-S3). Not production code.
let appGroup = "BZ2FAUGS9B.de.schreck-thomas.fernwerk"
let machName = "BZ2FAUGS9B.de.schreck-thomas.fernwerk.spike.xpc"
let agentPlist = "de.schreck-thomas.fernwerk.spike.agent.plist"

@objc protocol SpikeAgent {
    func ping(reply: @escaping (String) -> Void)
    func domainOp(_ op: String, reply: @escaping (String) -> Void)
    func sshInit(_ alias: String, unknownHostKey: Bool, reply: @escaping (String) -> Void)
}

/// Calls the agent over its Mach service and waits up to `timeout` seconds.
func callAgent(timeout: Double = 30, _ body: @escaping (SpikeAgent, @escaping (String) -> Void) -> Void) -> String {
    let c = NSXPCConnection(machServiceName: machName, options: [])
    c.remoteObjectInterface = NSXPCInterface(with: SpikeAgent.self)
    c.resume()
    let sem = DispatchSemaphore(value: 0)
    var result = "timeout"
    let lock = NSLock()
    let proxy = c.remoteObjectProxyWithErrorHandler { err in
        lock.lock(); result = "xpc error: \(err)"; lock.unlock(); sem.signal()
    } as! SpikeAgent
    body(proxy) { s in lock.lock(); result = s; lock.unlock(); sem.signal() }
    _ = sem.wait(timeout: .now() + timeout)
    c.invalidate()
    lock.lock(); defer { lock.unlock() }
    return result
}
