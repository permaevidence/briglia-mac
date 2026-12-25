import Foundation
import Darwin
import Security
import StarterCore

/// Starting the child the way design §5.2 asks: suspended, in its own
/// process group, with exactly the given environment, its output in a log
/// file. The caller records the PID before it resumes the child.
public enum Spawn {
    public struct Failure: Error, Equatable { public var what: String }

    public static func suspended(executable: String, arguments: [String], environment: [String: String],
                                 output: URL, workingDirectory: String? = nil) -> Result<ProcessIdentity, Failure> {
        _ = JSONFile.ensureFolder(output.deletingLastPathComponent())
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { return .failure(Failure(what: "attributes")) }
        defer { posix_spawnattr_destroy(&attr) }
        let flags = POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attr, Int16(flags))
        posix_spawnattr_setpgroup(&attr, 0)
        var none = sigset_t(); sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        var all = sigset_t(); sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return .failure(Failure(what: "file actions")) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        // The child's output log is opened here, never through a link, and only as a plain file with one name
        // (a hard link left by a backup or a restore would share the writes); the child gets it as 1 and 2.
        let log = open(output.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard log >= 0 else { return .failure(Failure(what: "log")) }
        defer { close(log) }
        var st = stat()
        guard fstat(log, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else { return .failure(Failure(what: "log")) }
        posix_spawn_file_actions_adddup2(&actions, log, 1)
        posix_spawn_file_actions_adddup2(&actions, log, 2)
        if let dir = workingDirectory { posix_spawn_file_actions_addchdir_np(&actions, dir) }

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for p in argv + envp { free(p) } }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
        guard rc == 0, pid > 0 else { return .failure(Failure(what: "posix_spawn: \(String(cString: strerror(rc)))")) }
        guard let identity = Proc.identity(of: pid) else {
            // It has not run one instruction. It is this process's own child: ending it and waiting for it
            // establishes that it is gone before the caller records that it never ran.
            kill(pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
            return .failure(Failure(what: "the new process could not be identified"))
        }
        return .success(identity)
    }

    /// The code a process runs, by its image's audit token: the CDHash the kernel loaded, from a valid dynamic code
    /// object (nil when it cannot be read).
    public static func cdhash(of image: Proc.Image) -> String? {
        guestCode(image).flatMap(unique)
    }

    /// The same, only when the process runs the file at `executable` itself (B3a round 4, finding 2). A script's process
    /// runs its interpreter: that code says nothing about the program the script goes on to start, so it is nil (no code
    /// known), as it is when the code's own file cannot be told.
    public static func cdhash(of image: Proc.Image, runningFile executable: String) -> String? {
        guard let code = guestCode(image) else { return nil }
        var url: CFURL?
        guard SecCodeCopyPath(unsafeBitCast(code, to: SecStaticCode.self), [], &url) == errSecSuccess, let url,
              let ran = resolved((url as URL).path), let wanted = resolved(executable), ran == wanted else { return nil }
        return unique(code)
    }

    /// The valid dynamic code object of a process's image, by its audit token.
    private static func guestCode(_ image: Proc.Image) -> SecCode? {
        guard image.token.count == 8 else { return nil }
        let tokenData = image.token.withUnsafeBufferPointer { Data(buffer: $0) }
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: tokenData] as CFDictionary, [], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess else { return nil }
        return code
    }

    private static func unique(_ code: SecCode) -> String? {
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation) | UInt32(kSecCSDynamicInformation))
        guard SecCodeCopySigningInformation(unsafeBitCast(code, to: SecStaticCode.self), flags, &info) == errSecSuccess,
              let dict = info as? [String: Any], let unique = dict[kSecCodeInfoUnique as String] as? Data else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    /// A path with every link resolved, or nil.
    private static func resolved(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    /// Run a short helper to its end and return what it printed, like `capture`, but started suspended: `check` sees the
    /// new process's image (its code identity before it has run one instruction), and only when it agrees does the
    /// process run and get `input` (B3a round 3, finding 4: a key goes only to the very process whose code was checked).
    /// The child is this process's own and is reaped here. nil on any failure, at the limit, or when `check` refused it.
    public static func captureChecked(executable: String, arguments: [String], environment: [String: String], input: Data?,
                                      limit seconds: Double, maxBytes: Int = 1 << 20,
                                      check: (Proc.Image) -> Bool) -> (status: Int32, output: Data)? {
        var writer = TransportWrite(input)
        return runCapture(executable: executable, arguments: arguments, environment: environment, input: &writer,
                          limit: seconds, maxBytes: maxBytes, check: check, policy: .ordinary)
    }

    struct InputTarget {
        let executable: String
        let child: TransportPeer

        fileprivate func current() -> TransportPeer? {
            let pid = child.image.pid
            guard child.uid == getuid(), case .found(let info) = Proc.info(pid),
                  info.ppid == getpid(), let image = Proc.image(of: pid) else { return nil }
            return TransportPeer(info, image: image, uid: child.uid)
        }
    }

    private enum InputPolicy {
        case ordinary
        case checked((InputTarget, TransportWrite.Progress) -> Bool)
    }

    /// Only runCapture reaps this direct child. Check ownership again after
    /// callbacks and before signalling, even on the suspended refusal path.
    private static func stopAndReap(_ pid: pid_t) {
        var status: Int32 = 0
        let cleanup = DispatchTime.now() + 1
        var signalled = false
        while DispatchTime.now() < cleanup {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid { return }
            if r < 0 {
                if errno == EINTR { continue }
                return
            }
            if !signalled {
                kill(pid, SIGKILL)
                signalled = true
            }
            usleep(1_000)
        }
        // A stalled kernel exit must neither hold the caller nor leave
        // a zombie. Transfer only the reap, never a signal or a check.
        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        exit.setEventHandler {
            defer { exit.cancel() }
            var result: Int32 = 0
            let end = DispatchTime.now() + 1
            while waitpid(pid, &result, WNOHANG) < 0, errno == EINTR, DispatchTime.now() < end {}
        }
        exit.resume()
    }

    /// Revalidate the suspended child and check the target on every stdin attempt.
    @available(*, noasync)
    static func captureChecked(executable: String, arguments: [String], environment: [String: String], input: Data?,
                               limit seconds: Double, maxBytes: Int = 1 << 20, check: (Proc.Image) -> Bool,
                               beforeWrite: @escaping (InputTarget, TransportWrite.Progress) -> Bool)
        -> Result<(status: Int32, output: Data), TransportFailure> {
        var writer = TransportWrite(input)
        guard let result = runCapture(executable: executable, arguments: arguments, environment: environment,
                                      input: &writer, limit: seconds, maxBytes: maxBytes, check: check,
                                      policy: .checked(beforeWrite)) else { return .failure(writer.failure) }
        return .success(result)
    }

    private static func runCapture(executable: String, arguments: [String], environment: [String: String],
                                   input: inout TransportWrite, limit seconds: Double, maxBytes: Int,
                                   check: (Proc.Image) -> Bool, policy: InputPolicy) -> (status: Int32, output: Data)? {
        guard let deadline = TransportWrite.deadline(seconds) else { return nil }
        let uid = getuid()
        var toChild: [Int32] = [-1, -1], fromChild: [Int32] = [-1, -1]
        guard pipe(&toChild) == 0 else { return nil }
        guard pipe(&fromChild) == 0 else { close(toChild[0]); close(toChild[1]); return nil }
        guard fcntl(toChild[1], F_SETNOSIGPIPE, 1) == 0,
              fcntl(toChild[1], F_SETFL, O_NONBLOCK) == 0,
              fcntl(fromChild[0], F_SETFL, O_NONBLOCK) == 0 else {
            for fd in toChild + fromChild { close(fd) }
            return nil
        }
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { for fd in toChild + fromChild { close(fd) }; return nil }
        defer { posix_spawnattr_destroy(&attr) }
        guard posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)) == 0 else {
            for fd in toChild + fromChild { close(fd) }
            return nil
        }
        var none = sigset_t(); sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        var all = sigset_t(); sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { for fd in toChild + fromChild { close(fd) }; return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_adddup2(&actions, toChild[0], 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, fromChild[1], 1) == 0,
              posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) == 0 else {
            for fd in toChild + fromChild { close(fd) }
            return nil
        }
        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        let pairs = environment.map { "\($0.key)=\($0.value)" }.sorted()
        let envp: [UnsafeMutablePointer<CChar>?] = pairs.map { strdup($0) } + [nil]
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
        for ptr in argv + envp { free(ptr) }
        close(toChild[0]); close(fromChild[1])
        guard rc == 0, pid > 1 else { close(toChild[1]); close(fromChild[0]); return nil }
        // Only this direct child is ever ended. Never signal a reaped PID.
        var ended = false
        var status: Int32 = 0
        var writer = toChild[1]
        let reader = fromChild[0]
        defer {
            if writer >= 0 { close(writer) }
            close(reader)
            if !ended { stopAndReap(pid) }
        }
        guard DispatchTime.now() < deadline, let image = Proc.image(of: pid) else { return nil }
        let target: InputTarget?
        switch policy {
        case .ordinary: target = nil
        case .checked:
            guard case .found(let info) = Proc.info(pid), info.ppid == getpid(), info.stopped,
                  let child = TransportPeer(info, image: image, uid: uid) else { return nil }
            target = InputTarget(executable: executable, child: child)
        }
        guard check(image) else { return nil }
        guard DispatchTime.now() < deadline, Proc.image(of: pid) == image else { return nil }
        if let target {
            guard target.current() == target.child, case .found(let info) = Proc.info(pid), info.stopped else { return nil }
        }
        let observed = waitpid(pid, &status, WNOHANG)
        if observed != 0 {
            ended = observed == pid || errno == ECHILD
            return nil
        }
        guard DispatchTime.now() < deadline else { return nil }
        switch policy {
        case .ordinary: guard kill(pid, SIGCONT) == 0 else { return nil }
        case .checked: guard Proc.signal(image, SIGCONT) else { return nil }
        }

        // Drain output while delivering input. A full pipe in either direction,
        // an inherited descriptor and a child that closes stdout early all
        // share one monotonic deadline. A truncated prefix is never a reply.
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        var eof = false
        while DispatchTime.now() < deadline {
            if writer >= 0, input.state == .complete {
                close(writer); writer = -1
            }
            if !ended {
                let r = waitpid(pid, &status, WNOHANG)
                if r == pid {
                    ended = true
                }
                if r < 0 {
                    if errno == EINTR { continue }
                    ended = errno == ECHILD
                    return nil
                }
            }
            if ended {
                guard input.state == .complete, status & 0x7f == 0 else { return nil }
                if eof, DispatchTime.now() < deadline { return ((status >> 8) & 0xff, output) }
            }
            var fds = [pollfd(fd: writer, events: Int16(POLLOUT), revents: 0),
                       pollfd(fd: eof ? -1 : reader, events: Int16(POLLIN), revents: 0)]
            let ready = poll(&fds, 2, min(10, TransportWrite.milliseconds(until: deadline)))
            if ready < 0 { if errno == EINTR { continue }; return nil }
            guard DispatchTime.now() < deadline else { return nil }
            if writer >= 0, fds[0].revents == 0, let target, target.current() != target.child {
                return nil
            }
            if writer >= 0, fds[0].revents != 0 {
                guard fds[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL) == 0 else { return nil }
                let state = input.attempt(on: writer, until: deadline) { _, progress in
                    switch policy {
                    case .ordinary: return true
                    case .checked(let beforeWrite):
                        guard let target else { return false }
                        return target.child.unchanged(until: deadline, reading: target.current) {
                            beforeWrite(target, progress)
                        }
                    }
                }
                switch state {
                case .ready, .wait, .complete: break
                case .vetoed, .timeout, .closed: return nil
                }
            }
            if !eof, fds[1].revents != 0 {
                let n = read(reader, &buffer, buffer.count)
                if n == 0 {
                    eof = true
                } else if n > 0 {
                    guard maxBytes >= output.count, n <= maxBytes - output.count else { return nil }
                    output.append(buffer, count: n)
                } else if errno != EAGAIN && errno != EINTR { return nil }
            }
        }
        return nil
    }

    /// Run a short helper to its end and return what it printed (bounded), or nil on any failure or at the limit.
    public static func capture(executable: String, arguments: [String], environment: [String: String],
                               input: Data? = nil, limit seconds: Double, maxBytes: Int = 1 << 20) -> (status: Int32, output: Data)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        let stdin = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        do { try process.run() } catch { return nil }
        if let input { stdin.fileHandleForWriting.write(input); try? stdin.fileHandleForWriting.close() }
        var collected = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            while let chunk = try? out.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
                if collected.count < maxBytes { collected.append(chunk.prefix(maxBytes - collected.count)) }
            }
            group.leave()
        }
        // One limit for all of it: a helper that closes its output and then never ends is given up too.
        let deadline = Date().addingTimeInterval(seconds)
        func giveUp() {
            process.terminate()
            usleep(200_000)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            _ = group.wait(timeout: .now() + 2)
        }
        if group.wait(timeout: .now() + seconds) == .timedOut {
            giveUp()
            return nil
        }
        while process.isRunning {
            if Date() >= deadline { giveUp(); return nil }
            usleep(10_000)
        }
        return (process.terminationStatus, collected)
    }
}
