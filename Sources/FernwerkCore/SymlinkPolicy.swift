import Foundation

/// How a server symlink appears on the Mac (plan 9.3, D11).
///
/// File Provider turns a symlink item into a real local symlink, and Finder,
/// editors and `cp` follow it on the Mac. A target such as `/Users/alice/.zshrc`
/// or `../../../.ssh/config` would therefore point at the user's local files:
/// saving through it overwrites them. Only targets that stay inside the
/// mount are shown, and always as relative paths, so they resolve inside the
/// domain folder and nowhere else.
public enum SymlinkPolicy {
    /// The relative target to show, or nil if the link must not be shown.
    ///
    /// - Parameters:
    ///   - target: the link text from READLINK.
    ///   - linkParent: mount-relative components of the folder holding the link.
    ///   - root: the mount root on the server (validated, absolute).
    public static func localTarget(_ target: String, linkParent: [String], root: String) -> String? {
        if target.isEmpty || target.utf8.count > PathPolicy.maxPathBytes || target.utf8.contains(0) { return nil }

        // Resolve to mount-relative components, lexically.
        var resolved: [String]
        var parts = PathPolicy.split(target, omittingEmpty: true)
        if target.utf8.first == 0x2F {
            let rootParts = root == "/" ? [] : PathPolicy.split(root, omittingEmpty: true)
            guard let absolute = normalizeAbsolute(parts) else { return nil }
            guard absolute.starts(with: rootParts) else { return nil }
            resolved = Array(absolute.dropFirst(rootParts.count))
            // Below the root the same rule as for a relative target.
            for p in resolved {
                if case .failure = NamePolicy.check(p, isDirectory: false) { return nil }
            }
            parts = []
        } else {
            resolved = linkParent
        }
        // Every real component must be a name Fernwerk would show.
        for p in parts where p != "." && p != ".." {
            if case .failure = NamePolicy.check(p, isDirectory: false) { return nil }
        }
        for p in parts {
            switch p {
            case ".": continue
            case "..":
                // Leaving the mount root: the target is outside.
                guard !resolved.isEmpty else { return nil }
                resolved.removeLast()
            default:
                resolved.append(p)
            }
        }

        // Relative path from the link's folder to the resolved target.
        var common = 0
        while common < linkParent.count, common < resolved.count, linkParent[common] == resolved[common] { common += 1 }
        let up = Array(repeating: "..", count: linkParent.count - common)
        let rel = up + resolved[common...]
        return rel.isEmpty ? "." : rel.joined(separator: "/")
    }

    /// Lexical normalization of an absolute path; ".." above "/" is an
    /// error here, not "/" as the kernel would make it, because such a
    /// target is suspicious in itself.
    static func normalizeAbsolute(_ parts: [String]) -> [String]? {
        var out: [String] = []
        for p in parts {
            switch p {
            case ".": continue
            case "..":
                guard !out.isEmpty else { return nil }
                out.removeLast()
            default: out.append(p)
            }
        }
        return out
    }
}
