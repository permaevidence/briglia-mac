import Foundation
import Darwin

/// `BrigliaHost __telegram-keeper <grace> <executable> <arguments…>`: the parent of one `setup-api telegram-pair`
/// child, for the app (Beta B design §6.3). It is what keeps the session's end bounded whatever becomes of the app.
///
/// - Its standard input and output are the child's: the app's two pipes, handed on to the child and then closed here,
///   so the child's input ends exactly when the app's end of it closes, and the app sees the end of the child's output
///   exactly when the child ends.
/// - Descriptor 3 is the app's life line. It closes when the app ends the session, or when the app is gone (the system
///   closes it). From then on the child has `grace` seconds; then SIGTERM, `grace` more, then SIGKILL. The session's
///   lease is a lock the system releases when the child ends.
/// - The child is the keeper's own: its end is awaited without reaping it (`waitid` with `WNOWAIT`), and marked under
///   the lock every signal takes before it is reaped, so a signal only ever reaches the child.
/// - The keeper exits with the child's status (128 + the signal when a signal ended it).
public enum TelegramKeeper {
    public static let mode = "__telegram-keeper"

    public static func run(_ args: [String]) -> Never {
        guard args.count >= 2, let grace = Double(args[0]), grace > 0, grace <= 60, args[1].hasPrefix("/") else { exit(64) }
        signal(SIGPIPE, SIG_IGN)
        let executable = args[1]

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { exit(70) }
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attr, Int16(flags))
        var none = sigset_t(); sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        var all = sigset_t(); sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { exit(70) }
        // Exactly the app's two pipes as 0 and 1, and nothing else (the life line stays the keeper's).
        posix_spawn_file_actions_adddup2(&actions, 0, 0)
        posix_spawn_file_actions_adddup2(&actions, 1, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let argv: [UnsafeMutablePointer<CChar>?] = Array(args.dropFirst()).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.sorted { $0.key < $1.key }
            .map { strdup("\($0.key)=\($0.value)") } + [nil]
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
        for p in argv + envp { free(p) }
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attr)
        guard rc == 0, pid > 0 else { exit(70) }
        // The pipes are the child's alone from here.
        close(0)
        close(1)

        let lock = NSLock()
        var ended = false
        func signalChild(_ sig: Int32) {
            lock.lock(); defer { lock.unlock() }
            guard !ended else { return }
            kill(pid, sig)
        }
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 64)
            while true {
                let n = read(3, &buffer, buffer.count)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { break }
            }
            // The app ended the session, or is gone: the child's input has closed with it. Bounded from here.
            usleep(useconds_t(grace * 1_000_000))
            signalChild(SIGTERM)
            usleep(useconds_t(grace * 1_000_000))
            signalChild(SIGKILL)
        }
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
        var status: Int32 = 0
        lock.lock()
        ended = true
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        lock.unlock()
        exit((status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f))
    }
}
