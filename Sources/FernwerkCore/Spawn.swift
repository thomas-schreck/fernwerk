import Foundation

/// posix_spawn with an explicit descriptor map: the child gets exactly the
/// descriptors in `descriptors` (child number → parent descriptor) and no
/// other, because `POSIX_SPAWN_CLOEXEC_DEFAULT` closes everything not
/// mapped. Arguments are an array, never a shell (plan 6.1).
public enum Spawn {
    public static func run(
        _ executable: String, arguments: [String], environment: [String: String], descriptors: [Int32: Int32]
    ) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Sources are first copied above every target number: otherwise a
        // dup2 onto a number that is another entry's source would replace
        // that source before it is used (audit B12).
        var copies: [Int32] = []
        defer { copies.forEach { close($0) } }
        for (target, source) in descriptors {
            if target == source {
                posix_spawn_file_actions_addinherit_np(&actions, source)
            } else {
                let copy = fcntl(source, F_DUPFD_CLOEXEC, 64)
                guard copy >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                copies.append(copy)
                posix_spawn_file_actions_adddup2(&actions, copy, target)
            }
        }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { envp.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        guard rc == 0 else { throw POSIXError(.init(rawValue: rc) ?? .EIO) }
        return pid
    }

    /// A pipe with both ends close-on-exec (only the spawn map passes them on).
    public static func pipe() throws -> (read: Int32, write: Int32) {
        var fds: [Int32] = [0, 0]
        guard Darwin.pipe(&fds) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        for f in fds { _ = fcntl(f, F_SETFD, FD_CLOEXEC) }
        return (fds[0], fds[1])
    }
}
