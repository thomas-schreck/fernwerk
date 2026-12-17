import AppKit
import FernwerkCore
import FileProvider
import ServiceManagement

/// The menu bar app (plan 10.2). AppKit instead of SwiftUI's MenuBarExtra:
/// the Command Line Tools have no SwiftUI macro plugins (D20). The menu is
/// built when it opens, from one status call; no timers. Strings from the
/// daemon are sanitized there; names built here pass DisplayPolicy again.
@MainActor
final class MenuController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let client = ControlClient()
    private var message: String?

    override init() {
        super.init()
        item.button?.image = NSImage(
            systemSymbolName: "externaldrive.connected.to.line.below", accessibilityDescription: "Fernwerk")
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status: DaemonStatus?
        do {
            status = try client.call(DaemonStatus.self, timeout: 2) { c, r in c.status(reply: r) }
        } catch {
            status = nil
            add(L("fernwerkd is not reachable: %@", DisplayPolicy.sanitize(error.description)))
        }
        if let status { addStatus(status) }
        menu.addItem(.separator())
        if let message { add(message) }
        add(L("Reload config"), #selector(reload))
        add(L("Open config folder"), #selector(openConfigFolder))
        let login = add(L("Start at login"), #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        add(L("About Fernwerk"), #selector(about))
        add(L("Check for Updates…"), #selector(checkForUpdates)).isEnabled = Updates.controller != nil
        add(L("Quit Fernwerk"), #selector(quit))
    }

    private func addStatus(_ s: DaemonStatus) {
        if let e = s.configError { add(L("Config error: %@", DisplayPolicy.sanitize(e))) }
        for name in s.connecting {
            let label = s.mounts.first { $0.name == name }?.label ?? DisplayPolicy.sanitize(name)
            add(L("Connecting to %@…", label))
        }
        if disabledDomains(s).count > 0 { add(L("Fernwerk is turned off in System Settings…"), #selector(openExtensionSettings)) }
        if s.mounts.isEmpty { add(L("No mounts configured.")) }
        for m in s.mounts {
            let entry = add("\(dot(m)) \(m.label)")
            let sub = NSMenu()
            sub.autoenablesItems = false
            func line(_ t: String) {
                let i = NSMenuItem(title: t, action: nil, keyEquivalent: "")
                i.isEnabled = false
                sub.addItem(i)
            }
            line(m.effective ?? m.host)
            if m.activation != .active { line(L("Pending: run Reload config.")) }
            if m.paused { line(L("Syncing is paused.")) }
            if let e = m.lastError { line(e) }
            if let x = m.sshMessage { line(x) }
            for (title, action) in [
                (L("Open in Finder"), #selector(openInFinder(_:))), (L("Refresh"), #selector(refresh(_:))),
                (L("Run doctor"), #selector(runDoctor(_:))),
            ] {
                let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
                i.target = self
                i.representedObject = m.name
                i.isEnabled = m.activation == .active || action == #selector(runDoctor(_:))
                sub.addItem(i)
            }
            let pause = NSMenuItem(
                title: m.paused ? L("Resume syncing") : L("Pause syncing"), action: #selector(togglePause(_:)), keyEquivalent: "")
            pause.target = self
            pause.representedObject = (m.name, !m.paused)
            pause.isEnabled = m.activation == .active
            sub.addItem(pause)
            entry.submenu = sub
            entry.isEnabled = true
        }
        if !s.transfers.isEmpty {
            menu.addItem(.separator())
            for t in s.transfers {
                let percent = t.total > 0 ? Int(Double(t.done) / Double(t.total) * 100) : 0
                let entry = add("\(t.upload ? "↑" : "↓") \(DisplayPolicy.sanitize(t.name)) \(percent) %")
                guard t.cancellable else { continue }
                let sub = NSMenu()
                let cancel = NSMenuItem(title: L("Cancel transfer"), action: #selector(cancelTransfer(_:)), keyEquivalent: "")
                cancel.target = self
                cancel.representedObject = t.token
                sub.addItem(cancel)
                entry.submenu = sub
                entry.isEnabled = true
            }
        }
    }

    /// Domains the user has switched off; asked synchronously with a short
    /// wait so the menu can be built in one pass.
    private func disabledDomains(_ s: DaemonStatus) -> [String] {
        let box = DomainBox()
        let done = DispatchSemaphore(value: 0)
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
            box.names = domains.filter { !$0.userEnabled }.map(\.identifier.rawValue)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)
        return box.names
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        i.isEnabled = action != nil
        menu.addItem(i)
        return i
    }

    private func dot(_ m: MountStatus) -> String {
        if m.lastError != nil { return "🔴" }
        if m.paused { return "⏸" }
        switch m.state {
        case "connected": return "🟢"
        case "connecting": return "🟡"
        default: return "⚪️"
        }
    }

    /// Runs a control call off the main thread; its outcome is shown the
    /// next time the menu opens.
    private func run<T: Decodable & Sendable>(
        _ type: T.Type, _ describe: @escaping @Sendable (T) -> String,
        _ body: @escaping @Sendable (ControlXPC, @escaping @Sendable (Data?, Data?) -> Void) -> Void
    ) {
        let client = self.client
        DispatchQueue.global().async {
            let text: String
            do { text = describe(try client.call(type, timeout: 60, body)) } catch let e as ControlClient.Failure {
                text = e.description
            } catch { text = error.localizedDescription }
            Task { @MainActor in self.message = DisplayPolicy.sanitize(text) }
        }
    }

    @objc private func reload() {
        run(
            ReloadResult.self,
            { r in
                if let e = r.error { return e }
                if r.activated.isEmpty && r.removed.isEmpty { return L("No changes.") }
                return L("Activated: %ld, removed: %ld", r.activated.count, r.removed.count)
            }
        ) { c, r in c.reload(reply: r) }
    }

    @objc private func togglePause(_ sender: NSMenuItem) {
        guard let (name, paused) = sender.representedObject as? (String, Bool) else { return }
        run(Bool.self, { p in L(p ? "%@ paused." : "%@ resumed.", name) }) { c, r in c.pause(name, paused: paused, reply: r) }
    }

    @objc private func refresh(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        run([String].self, { _ in L("Refreshing %@.", name) }) { c, r in c.refresh(name, reply: r) }
    }

    @objc private func openConfigFolder() {
        let dir = FernwerkPaths.configDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            message = DisplayPolicy.sanitize(error.localizedDescription)
        }
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }

    @objc private func about() { About.show() }

    /// Stops the transfer; an upload leaves no file on the server, and a new
    /// file stays on the Mac, not synced, until it changes (D25).
    @objc private func cancelTransfer(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String else { return }
        _ = try? client.call(Int.self, timeout: 2) { c, r in c.cancelTransfer(token, reply: r) }
    }

    @objc private func checkForUpdates() {
        NSApp.activate()
        Updates.controller?.checkForUpdates(nil)
    }

    @objc private func openInFinder(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        Task {
            guard let domain = try? await NSFileProviderManager.domains().first(where: { $0.identifier.rawValue == name }),
                let manager = NSFileProviderManager(for: domain),
                let url = try? await manager.getUserVisibleURL(for: .rootContainer)
            else { return }
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openExtensionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        } else {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    /// Terminal with `fernwerk doctor -- <mount>`: the name is a separate,
    /// single-quoted argument in a script only the user can read.
    @objc private func runDoctor(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        let cli = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/fernwerk").path
        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fernwerk-doctor-\(UUID().uuidString)")
        let fm = FileManager.default
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])) != nil
        else { return }
        let script = dir.appendingPathComponent("doctor.command")
        let text = "#!/bin/sh\n\(quote(cli)) doctor -- \(quote(name))\n"
        guard fm.createFile(atPath: script.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o700]),
            let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
        else { return }
        NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }
}

private final class DomainBox: @unchecked Sendable {
    var names: [String] = []
}
