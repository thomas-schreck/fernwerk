import Foundation

/// Sorting ssh's stderr (plan 6.3): lines from the local ssh client are
/// shown as the ssh message, anything else is labelled remote output.
/// Everything still passes `DisplayPolicy` before it is shown.
public enum SSHStderr {
    static let authenticationPatterns = [
        "Permission denied (", "Host key verification failed", "host key is known", "No ED25519 host key is known",
        "REMOTE HOST IDENTIFICATION HAS CHANGED", "Too many authentication failures", "agent refused operation",
    ]

    public static func isAuthenticationProblem(_ line: String) -> Bool {
        authenticationPatterns.contains { line.contains($0) }
    }

    public static func isLocalClientLine(_ line: String) -> Bool {
        line.hasPrefix("ssh:") || line.hasPrefix("kex_exchange_identification:") || line.hasPrefix("Connection ")
            || isAuthenticationProblem(line)
    }

    /// The text to show for a stderr line.
    public static func display(_ line: String) -> String {
        isLocalClientLine(line)
            ? DisplayPolicy.sanitize(line) : L("remote output: %@", DisplayPolicy.sanitize(line))
    }
}
