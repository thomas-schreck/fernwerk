import FernwerkCore
import Foundation

// Test helper, never bundled: connects to one of fernwerkd's services and
// prints "accepted" or "refused" (plan 12, XPC). scripts/xpc-tests.sh signs
// copies of it with different identifiers.
let service = CommandLine.arguments.dropFirst().first ?? ""
let connection = NSXPCConnection(machServiceName: service == "files" ? XPCNames.files : XPCNames.control, options: [])
connection.setCodeSigningRequirement(XPCNames.daemon)
connection.remoteObjectInterface = NSXPCInterface(with: service == "files" ? FilesXPC.self : ControlXPC.self)
connection.resume()
let done = DispatchSemaphore(value: 0)
// @Sendable: top-level closures would otherwise be main-actor isolated and
// trap when XPC calls them on its own queue.
let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable _ in
    print("refused")
    done.signal()
}
if service == "files" {
    (proxy as? FilesXPC)?.mounts { @Sendable _, _ in
        print("accepted")
        done.signal()
    }
} else {
    (proxy as? ControlXPC)?.ping { @Sendable _ in
        print("accepted")
        done.signal()
    }
}
if done.wait(timeout: .now() + 10) == .timedOut { print("timeout") }
