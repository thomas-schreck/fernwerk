import Foundation

/// Sorting ssh's stderr (plan 6.3): lines from the local ssh client are
/// shown as the ssh message, anything else is labelled remote output.
/// Everything still passes `DisplayPolicy` before it is shown.
public enum SSHStderr {
    /// One line of ssh's stderr. Once the session is up, the server can send
    /// any text to the same stream, also one that looks like ssh's own: from
    /// then on no line counts as local.
    public struct Line: Equatable, Sendable {
        public let text: String
        public let duringSession: Bool

        public init(_ text: String, duringSession: Bool) {
            self.text = text
            self.duringSession = duringSession
        }

        public var isAuthenticationProblem: Bool { !duringSession && SSHStderr.isAuthenticationProblem(text) }
        public var isLocalClientLine: Bool { !duringSession && SSHStderr.isLocalClientLine(text) }
    }

    static let authenticationPatterns = [
        "Permission denied (", "Host key verification failed", "host key is known", "No ED25519 host key is known",
        "REMOTE HOST IDENTIFICATION HAS CHANGED", "Too many authentication failures", "agent refused operation",
    ]

    static func isAuthenticationProblem(_ line: String) -> Bool {
        authenticationPatterns.contains { line.contains($0) }
    }

    static func isLocalClientLine(_ line: String) -> Bool {
        line.hasPrefix("ssh:") || line.hasPrefix("kex_exchange_identification:") || line.hasPrefix("Connection ")
            || isAuthenticationProblem(line)
    }

    /// The text to show for a stderr line.
    public static func display(_ line: Line) -> String {
        line.isLocalClientLine
            ? DisplayPolicy.sanitize(line.text) : L("remote output: %@", DisplayPolicy.sanitize(line.text))
    }
}
