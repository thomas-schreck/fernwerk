import AppKit
import FernwerkCore

/// The standard About panel with build number, commit, license, repository
/// link and the bundled libraries, as in hexwerk and lesewerk.
@MainActor
enum About {
    static let repository = URL(string: "https://github.com/thomas-schreck/fernwerk")!

    static func show() {
        let info = Bundle.main.infoDictionary ?? [:]
        func value(_ key: String) -> String? {
            guard let s = info[key] as? String, !s.isEmpty else { return nil }
            return s
        }
        let commit = value("FernwerkCommit")
        let details = [value("CFBundleVersion").map { L("build %@", $0) }, commit].compactMap { $0 }
        // A menu bar app is not active; without this the panel opens behind
        // other windows.
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationVersion: value("CFBundleShortVersionString") ?? "dev",
            // Shown in parentheses after the version; empty hides it.
            .version: details.joined(separator: ", "),
            .credits: credits(commit: commit),
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): "© 2026 Thomas Schreck",
        ])
    }

    private static func credits(commit: String?) -> NSAttributedString {
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        center.paragraphSpacing = 6
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.labelColor, .paragraphStyle: center,
        ]
        let muted = base.merging([.foregroundColor: NSColor.secondaryLabelColor]) { $1 }
        // Notices at the commit this build came from, so they match the
        // bundled library versions; `main` for builds without a commit.
        let notices = repository.appending(path: "blob/\(commit ?? "main")/THIRD_PARTY_NOTICES.md")

        let text = NSMutableAttributedString()
        text.append(NSAttributedString(string: L("Remote folders over SFTP in the Finder.") + "\n", attributes: base))
        text.append(
            NSAttributedString(string: "github.com/thomas-schreck/fernwerk", attributes: base.merging([.link: repository]) { $1 }))
        text.append(NSAttributedString(string: "\n" + L("Released under the MIT License.") + "\n", attributes: base))
        text.append(
            NSAttributedString(
                string: L("Includes Sparkle (MIT) and swift-argument-parser (Apache-2.0).") + "\n", attributes: muted))
        text.append(NSAttributedString(string: L("Third-Party Notices"), attributes: muted.merging([.link: notices]) { $1 }))
        return text
    }
}
