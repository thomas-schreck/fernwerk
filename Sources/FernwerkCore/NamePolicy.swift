import Foundation

/// Which remote names Fernwerk shows (plan 9.4). Names come from the server
/// and from other users on it, so every rule here is a defence: against path
/// tricks, against names that disguise their type, and against names that
/// cannot exist side by side on APFS.
public enum NamePolicy {
    public static let maxNameBytes = 255

    /// Package extensions: such directories are not shown (D13), so nothing
    /// from a server can be started as an application from the Finder. Also
    /// what the Finder installs or opens as a script bundle (D30).
    static let packageExtensions: Set<String> = [
        "app", "bundle", "pkg", "mpkg", "prefpane", "kext", "plugin", "osax", "workflow", "saver", "scptd",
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
    /// rule, which only applies to folders (a file named `x.app` is harmless; flat
    /// files that act when opened, such as `.terminal`, are shown, D30).
    public static func check(_ bytes: [UInt8], isDirectory: Bool) -> Result<String, Rejection> {
        if bytes.isEmpty { return .failure(.empty) }
        if bytes.count > maxNameBytes { return .failure(.tooLong) }
        if bytes.contains(0x2F) || bytes.contains(0) { return .failure(.slashOrNUL) }
        guard let name = String(validating: bytes, as: UTF8.self) else { return .failure(.invalidUTF8) }
        if name == "." || name == ".." { return .failure(.dotOrDotDot) }
        var previous: Unicode.Scalar?
        for s in withoutSubdivisionFlags(name).unicodeScalars {
            if isControl(s) { return .failure(.controlCharacter) }
            if isBidiOrInvisible(s, after: previous) { return .failure(.bidiOrInvisible) }
            previous = s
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

    /// Bidi controls and invisible characters: they make `invoice‮fdp.app`
    /// display as `invoiceppa.pdf`, or two different names look identical.
    /// Judged by Unicode property, not by a list, so fillers, tags and
    /// variation selectors are covered too (audit A9). The one exception is
    /// an emoji's presentation selector, which is visible as the emoji.
    static func isBidiOrInvisible(_ s: Unicode.Scalar, after previous: Unicode.Scalar? = nil) -> Bool {
        switch s.value {
        case 0x061C, 0x200E, 0x200F, 0x202A ... 0x202E, 0x2066 ... 0x2069: return true
        case 0x200B ... 0x200D, 0x2060, 0xFEFF: return true
        case 0xFE0E, 0xFE0F: return previous?.properties.isEmoji != true
        // Ideographic variation sequences (Japanese names): after a Han
        // character the selector picks a glyph variant (review of D27).
        case 0xFE00 ... 0xFE0D, 0xE0100 ... 0xE01EF: return previous?.properties.isIdeographic != true
        default: break
        }
        if s.properties.isDefaultIgnorableCodePoint { return true }
        switch s.properties.generalCategory {
        case .format, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }

    /// The three flags written with tag characters. Tags anywhere else are
    /// invisible text and stay refused.
    static let subdivisionFlags: [String] = ["gbeng", "gbsct", "gbwls"].map { code in
        var s = String.UnicodeScalarView()
        s.append(Unicode.Scalar(0x1F3F4)!)
        for c in code.unicodeScalars { s.append(Unicode.Scalar(0xE0000 + c.value)!) }
        s.append(Unicode.Scalar(0xE007F)!)
        return String(s)
    }

    static func withoutSubdivisionFlags(_ name: String) -> String {
        guard name.unicodeScalars.contains(where: { $0.value == 0xE007F }) else { return name }
        var out = name
        for flag in subdivisionFlags { out = out.replacingOccurrences(of: flag, with: "\u{1F3F4}") }
        return out
    }

    /// Two names that APFS (case-insensitive, normalization-insensitive)
    /// would treat as one get the same key.
    public static func collisionKey(_ name: String) -> String {
        let folded = name.decomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
        // Case folds that Foundation misses and APFS applies (audit A11).
        guard folded.unicodeScalars.contains(where: { extraFolds[$0.value] != nil }) else { return folded }
        var out = String.UnicodeScalarView()
        for s in folded.unicodeScalars { out.append(extraFolds[s.value].flatMap(Unicode.Scalar.init) ?? s) }
        return String(out)
    }

    /// CaseFolding.txt, status C, for the Cyrillic Extended-C letters.
    static let extraFolds: [UInt32: UInt32] = [
        0x1C80: 0x0432, 0x1C81: 0x0434, 0x1C82: 0x043E, 0x1C83: 0x0441, 0x1C84: 0x0442,
        0x1C85: 0x0442, 0x1C86: 0x044A, 0x1C87: 0x0463, 0x1C88: 0xA64B,
    ]

    /// Names to hide because they collide with another name of the same
    /// folder. All of them are hidden, none is preferred: any choice would let
    /// another user on the server decide which file the user edits (plan 9.4).
    public static func collidingNames(_ names: some Sequence<String>) -> Set<String> {
        var byKey: [String: [String]] = [:]
        for n in names { byKey[collisionKey(n), default: []].append(n) }
        return Set(byKey.values.filter { $0.count > 1 }.joined())
    }
}
