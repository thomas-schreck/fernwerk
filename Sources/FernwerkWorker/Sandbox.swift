import Foundation

/// The sandbox fernwerk-sftp enters before it reads a single byte from the
/// server or the daemon (plan 4.2). Same construction as hexwerk's child
/// process (hexwerk #129): a command line tool has no bundle for the App
/// Sandbox, so it applies a profile of its own with `sandbox_init`.
///
/// `(deny default)` denies file, network, mach, process (fork, exec,
/// signals) and IOKit operations. The worker needs none of them: it talks
/// SFTP over descriptors 3 and 4, the daemon over descriptor 5, and reads or
/// writes file contents only through descriptors the daemon passes it.
/// Allowed and denied on top of the default, as in hexwerk:
/// - sysctl-read (the Swift runtime asks for the page size and CPU count),
///   without the kern.proc* names (other processes' lists, argv, environment);
/// - process-info* denied: path, task and BSD info of other processes;
/// - iokit-get-properties denied: hardware identifiers.
/// The worker never logs: os_log would need a mach lookup.
/// `SandboxTests` probe each denial from inside the same profile.
public enum Sandbox {
    static let profile = """
        (version 1)
        (deny default)
        (allow sysctl-read)
        (deny sysctl-read (sysctl-name-prefix "kern.proc"))
        (deny process-info*)
        (deny iokit-get-properties)

        """

    /// Enters the sandbox for the rest of the process's life.
    public static func enter() throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sandbox_init(profile, 0, &error) == 0 else {
            let message = error.map { String(cString: $0) } ?? "sandbox_init failed"
            if let error { sandbox_free_error(error) }
            throw SandboxError(message: message)
        }
    }
}

public struct SandboxError: Error, CustomStringConvertible {
    public let message: String
    public var description: String { message }
}

// sandbox.h marks these deprecated (and Swift does not import them); they
// remain the documented way for a process to sandbox itself with a profile
// string (flags 0), used by Chromium and others.
@_silgen_name("sandbox_init")
private func sandbox_init(
    _ profile: UnsafePointer<CChar>, _ flags: UInt64, _ errorbuf: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
) -> Int32

@_silgen_name("sandbox_free_error")
private func sandbox_free_error(_ errorbuf: UnsafeMutablePointer<CChar>)
