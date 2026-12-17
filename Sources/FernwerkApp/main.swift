import AppKit
import FernwerkCore
import ServiceManagement

// First launch and every launch (plan 10.2, D4): register fernwerkd as a
// login agent and create an example config if none exists. Then the menu.
let agent = SMAppService.agent(plistName: "de.schreck-thomas.fernwerk.daemon.plist")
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
    run("/bin/launchctl", ["kickstart", "-k", "gui/\(getuid())/de.schreck-thomas.fernwerk.daemon"])
    UserDefaults.standard.set(current, forKey: "launchedBuild")
}

func run(_ tool: String, _ arguments: [String]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = arguments
    do {
        try p.run()
        p.waitUntilExit()
    } catch {
        NSLog("Fernwerk: %@ failed: %@", tool, "\(error)")
    }
}
