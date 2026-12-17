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
        if path.hasPrefix("/") { throw .absolute }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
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
        guard root.hasPrefix("/") else { throw .notAbsolute }
        if root == "/" { return root }
        _ = try components(of: String(root.dropFirst()))
        return root
    }

    /// Server path of a validated relative path below a validated root.
    public static func join(root: String, _ components: [String]) -> String {
        if components.isEmpty { return root }
        return (root == "/" ? "" : root) + "/" + components.joined(separator: "/")
    }
}
