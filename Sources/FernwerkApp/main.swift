import AppKit
import FernwerkCore
import ServiceManagement

// First launch and every launch (plan 10.2, D4): register fernwerkd as a
// login agent and create an example config if none exists. Then the menu.
let agent = SMAppService.agent(plistName: "de.schreck-thomas.fernwerk.daemon.plist")
let daemonJob = "gui/\(getuid())/de.schreck-thomas.fernwerk.daemon"
// The agent can be enabled while launchd has no job for it: the cask's
// uninstall step (also run by `brew reinstall` and `brew upgrade`) removes the
// job, and Background Task Management still reports the agent enabled. Then
// only registering it again brings fernwerkd back. launchctl exits with 113
// for "Could not find service"; any other failure leaves the agent alone.
if agent.status == .enabled && run("/bin/launchctl", ["print", daemonJob]) == 113 {
    do { try agent.unregister() } catch { NSLog("Fernwerk: unregistering the agent failed: %@", "\(error)") }
}
if agent.status != .enabled {
    do { try agent.register() } catch { NSLog("Fernwerk: registering the agent failed: %@", "\(error)") }
}
FirstRun.createExampleConfig()
afterUpdate()
if agent.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = MainActor.assumeIsolated {
    _ = Updates.controller  // starts Sparkle's scheduler in release builds
    return MenuController()
}
app.run()

/// After an update (Sparkle swaps the bundle) or a new install: replacing the
/// bundle unregisters the File Provider extension, and launchd keeps running
/// the old fernwerkd. On the first launch of a new build both are renewed:
/// the extension registered again, the daemon restarted from the new bundle.
func afterUpdate() {
    let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
    let commit = Bundle.main.infoDictionary?["FernwerkCommit"] as? String ?? ""
    let current = "\(build) \(commit)"
    guard UserDefaults.standard.string(forKey: "launchedBuild") != current else { return }
    let appex = Bundle.main.bundleURL.appending(path: "Contents/PlugIns/FernwerkProvider.appex").path
    run("/usr/bin/pluginkit", ["-a", appex])
    run("/bin/launchctl", ["kickstart", "-k", daemonJob])
    UserDefaults.standard.set(current, forKey: "launchedBuild")
}

@discardableResult
func run(_ tool: String, _ arguments: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = arguments
    p.standardOutput = FileHandle.nullDevice
    do {
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    } catch {
        NSLog("Fernwerk: %@ failed: %@", tool, "\(error)")
        return -1
    }
}
