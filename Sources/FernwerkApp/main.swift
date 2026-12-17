import AppKit
import FernwerkCore
import ServiceManagement

// M2: registers fernwerkd as a login agent and creates an example config.
// The menu bar UI follows in M5.
let agent = SMAppService.agent(plistName: "de.schreck-thomas.fernwerk.daemon.plist")
if agent.status != .enabled {
    do { try agent.register() } catch { NSLog("Fernwerk: registering the agent failed: %@", "\(error)") }
}
FirstRun.createExampleConfig()
if agent.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
