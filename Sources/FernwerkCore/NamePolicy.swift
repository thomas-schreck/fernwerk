import Foundation

/// Which remote names Fernwerk shows (plan 9.4). Names come from the server
/// and from other users on it, so every rule here is a defence: against path
/// tricks, against names that disguise their type, and against names that
/// cannot exist side by side on APFS.
public enum NamePolicy {
    public static let maxNameBytes = 255

    /// Package extensions: such directories are not shown (D13), so nothing
    /// from a server can be started as an application from the Finder.
    static let packageExtensions: Set<String> = [
        "app", "bundle", "pkg", "mpkg", "prefpane", "kext", "plugin", "osax",
    ]

    public enum Rejection: Error, Equatable, Sendable {
        case empty
        case dotOrDotDot
        case slashOrNUL
        case invalidUTF8
        case tooLong
        case controlCharacter
        case bidiOrInvisible
        case package
    }

    /// Checks a name as the server sent it. `isDirectory` enables the package
    /// rule, which only applies to folders (a file named `x.app` is harmless).
    public static func check(_ bytes: [UInt8], isDirectory: Bool) -> Result<String, Rejection> {
        if bytes.isEmpty { return .failure(.empty) }
        if bytes.count > maxNameBytes { return .failure(.tooLong) }
        if bytes.contains(0x2F) || bytes.contains(0) { return .failure(.slashOrNUL) }
        guard let name = String(validating: bytes, as: UTF8.self) else { return .failure(.invalidUTF8) }
        if name == "." || name == ".." { return .failure(.dotOrDotDot) }
        for s in name.unicodeScalars {
            if isControl(s) { return .failure(.controlCharacter) }
            if isBidiOrInvisible(s) { return .failure(.bidiOrInvisible) }
        }
        if isDirectory, isPackageName(name) { return .failure(.package) }
        return .success(name)
    }

    /// The same check for a name that is already a Swift string (names the
    /// user creates on the Mac, path components from clients).
    public static func check(_ name: String, isDirectory: Bool) -> Result<String, Rejection> {
        check(Array(name.utf8), isDirectory: isDirectory)
    }

    public static func isPackageName(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return packageExtensions.contains(name[name.index(after: dot)...].lowercased())
    }

    /// C0, DEL and C1 controls.
    static func isControl(_ s: Unicode.Scalar) -> Bool {
        s.value < 0x20 || (0x7F ... 0x9F).contains(s.value)
    }

    /// Bidi controls and zero-width characters: they make `invoice‮fdp.app`
    /// display as `invoiceppa.pdf`, or two different names look identical.
    static func isBidiOrInvisible(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x061C, 0x200E, 0x200F, 0x202A ... 0x202E, 0x2066 ... 0x2069: true
        case 0x200B ... 0x200D, 0x2060, 0xFEFF: true
        default: false
        }
    }

    /// Two names that APFS (case-insensitive, normalization-insensitive)
    /// would treat as one get the same key.
    public static func collisionKey(_ name: String) -> String {
        name.decomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }

    /// Names to hide because they collide with another name of the same
    /// folder. All of them are hidden, none is preferred: any choice would let
    /// another user on the server decide which file the user edits (plan 9.4).
    public static func collidingNames(_ names: some Sequence<String>) -> Set<String> {
        var byKey: [String: [String]] = [:]
        for n in names { byKey[collisionKey(n), default: []].append(n) }
        return Set(byKey.values.filter { $0.count > 1 }.joined())
    }
}
