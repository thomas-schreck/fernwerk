import Foundation

/// Every string that comes from a server or another user (file names, SFTP
/// status messages, ssh stderr, labels) passes here before it reaches the
/// CLI, the menu or a notification (plan 10.3). Raw control characters could
/// otherwise inject terminal escape sequences, and bidi or zero-width
/// characters could make a message say something other than it seems to.
public enum DisplayPolicy {
    public static let maxLength = 300

    public static func sanitize(_ text: String, maxLength: Int = maxLength) -> String {
        var out = ""
        var count = 0
        var previous: Unicode.Scalar?
        for s in text.unicodeScalars {
            defer { previous = s }
            let piece: String
            if NamePolicy.isControl(s) || NamePolicy.isBidiOrInvisible(s, after: previous) {
                piece = s.value <= 0xFF ? String(format: "\\x%02X", s.value) : String(format: "\\u{%04X}", s.value)
            } else {
                piece = String(s)
            }
            if count + piece.count > maxLength {
                out += "…"
                return out
            }
            out += piece
            count += piece.count
        }
        return out
    }
}
