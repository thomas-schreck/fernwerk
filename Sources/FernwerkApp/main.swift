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
if agent.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = MainActor.assumeIsolated { MenuController() }
app.run()
