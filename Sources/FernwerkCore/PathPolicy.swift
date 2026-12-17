import Foundation

/// Mount-relative paths from clients and mount roots from the config
/// (plan 8.3). Paths are rejected, never normalized: a path that needs
/// normalizing is either a bug or an attack, and normalizing can turn one
/// into something that escapes the mount root.
public enum PathPolicy {
    public static let maxPathBytes = 4096

    public enum Rejection: Error, Equatable, Sendable {
        case tooLong
        case absolute
        case emptyComponent
        case dotComponent
        case badName(NamePolicy.Rejection)
        case notAbsolute
    }

    /// Components of a mount-relative path. "" is the mount root.
    public static func components(of path: String) throws(Rejection) -> [String] {
        if path.utf8.count > maxPathBytes { throw .tooLong }
        if path.isEmpty { return [] }
        if path.utf8.first == 0x2F { throw .absolute }
        let parts = split(path, omittingEmpty: false)
        for p in parts {
            if p.isEmpty { throw .emptyComponent }
            if p == "." || p == ".." { throw .dotComponent }
            // The package rule depends on the item type, which the caller
            // checks where it knows it (creating a folder, enumerating).
            if case .failure(let r) = NamePolicy.check(p, isDirectory: false) { throw .badName(r) }
        }
        return parts
    }

    /// A mount root: absolute, already normal ("/" or "/a/b"), no trailing
    /// slash, every component a valid name.
    public static func validateRoot(_ root: String) throws(Rejection) -> String {
        if root.utf8.count > maxPathBytes { throw .tooLong }
        guard root.utf8.first == 0x2F else { throw .notAbsolute }
        if root == "/" { return root }
        _ = try components(of: String(root.dropFirst()))
        return root
    }

    /// Splits at the byte "/", as the server and the kernel do. Not
    /// `String.split`: that works on characters, and a "/" after a Unicode
    /// prepend character (U+0600 and others) is part of that character and
    /// would not separate (audit A1).
    public static func split(_ path: String, omittingEmpty: Bool) -> [String] {
        path.utf8.split(separator: 0x2F, omittingEmptySubsequences: omittingEmpty).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Server path of a validated relative path below a validated root.
    public static func join(root: String, _ components: [String]) -> String {
        if components.isEmpty { return root }
        return (root == "/" ? "" : root) + "/" + components.joined(separator: "/")
    }
}
