import FileProvider
import Foundation
import ServiceManagement

// Usage: FernwerkSpike <register|unregister|status|app-add|app-remove|ping|agent-add|agent-list|agent-signal|agent-remove|ssh ALIAS|ssh-unknown ALIAS>
@main enum AppMain {
    static func main() {
        let a = CommandLine.arguments.dropFirst()
        let svc = SMAppService.agent(plistName: agentPlist)
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("spike"), displayName: "Fernwerk Spike")
        func wait(_ body: (@escaping (String) -> Void) -> Void) {
            let sem = DispatchSemaphore(value: 0); var out = ""
            body { out = $0; sem.signal() }
            _ = sem.wait(timeout: .now() + 30); print(out)
        }
        switch a.first ?? "status" {
        case "register": do { try svc.register(); print("registered, status \(svc.status.rawValue)") } catch { print("register: \(error) status \(svc.status.rawValue)") }
        case "unregister": do { try svc.unregister(); print("unregistered") } catch { print("unregister: \(error)") }
        case "status": print("agent status \(svc.status.rawValue) (0 notRegistered, 1 enabled, 2 requiresApproval, 3 notFound)")
        case "app-add": wait { d in NSFileProviderManager.add(domain) { e in d("app add: \(e.map { "\($0)" } ?? "ok")") } }
        case "app-remove": wait { d in NSFileProviderManager.remove(domain) { e in d("app remove: \(e.map { "\($0)" } ?? "ok")") } }
        case "ping": print(callAgent { p, d in p.ping(reply: d) })
        case let op where op.hasPrefix("agent-"): print(callAgent { p, d in p.domainOp(String(op.dropFirst(6)), reply: d) })
        case "ssh": print(callAgent(timeout: 90) { p, d in p.sshInit(a.dropFirst().first ?? "", unknownHostKey: false, reply: d) })
        case "ssh-unknown": print(callAgent(timeout: 90) { p, d in p.sshInit(a.dropFirst().first ?? "", unknownHostKey: true, reply: d) })
        default: print("unknown command")
        }
    }
}
