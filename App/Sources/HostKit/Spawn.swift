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
        var toChild: [Int32] = [-1, -1], fromChild: [Int32] = [-1, -1]
        guard pipe(&toChild) == 0 else { return nil }
        guard pipe(&fromChild) == 0 else { close(toChild[0]); close(toChild[1]); return nil }
        _ = fcntl(toChild[1], F_SETNOSIGPIPE, 1)
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { for fd in toChild + fromChild { close(fd) }; return nil }
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var none = sigset_t(); sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        var all = sigset_t(); sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { for fd in toChild + fromChild { close(fd) }; return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, toChild[0], 0)
        posix_spawn_file_actions_adddup2(&actions, fromChild[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        let pairs = environment.map { "\($0.key)=\($0.value)" }.sorted()
        let envp: [UnsafeMutablePointer<CChar>?] = pairs.map { strdup($0) } + [nil]
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, &attr, argv, envp)
        for ptr in argv + envp { free(ptr) }
        close(toChild[0]); close(fromChild[1])
        guard rc == 0, pid > 0 else { close(toChild[1]); close(fromChild[0]); return nil }
        // Not yet run: ended and reaped here when its code is not the one wanted (it never sees the input).
        func endUnrun() {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        }
        guard let image = Proc.image(of: pid), check(image) else {
            endUnrun(); close(toChild[1]); close(fromChild[0])
            return nil
        }
        kill(pid, SIGCONT)
        var wrote = true
        if let input {
            wrote = input.withUnsafeBytes { raw -> Bool in
                var offset = 0
                while offset < raw.count {
                    let n = write(toChild[1], raw.baseAddress! + offset, raw.count - offset)
                    if n < 0 { if errno == EINTR { continue }; return false }
                    offset += n
                }
                return true
            }
        }
        close(toChild[1])
        var collected = Data()
        let reading = DispatchSemaphore(value: 0)
        let reader = fromChild[0]
        let readerBox = OutputBox()
        DispatchQueue.global().async {
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = read(reader, &buffer, buffer.count)
                if n < 0 { if errno == EINTR { continue }; break }
                if n == 0 { break }
                readerBox.append(buffer[0 ..< n], max: maxBytes)
            }
            reading.signal()
        }
        // One limit for all of it, then the child is ended and reaped either way.
        let deadline = DispatchTime.now() + seconds
        var status: Int32 = 0
        var ended = false
        while DispatchTime.now() < deadline {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid { ended = true; break }
            if r == -1, errno != EINTR { break }
            usleep(10_000)
        }
        if !ended {
            kill(pid, SIGKILL)
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
            _ = reading.wait(timeout: .now() + 2)
            close(reader)
            return nil
        }
        _ = reading.wait(timeout: .now() + 2)
        close(reader)
        collected = readerBox.data
        guard wrote, (status & 0x7f) == 0 else { return nil }
        return ((status >> 8) & 0xff, collected)
    }

    final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = Data()
        var data: Data { lock.lock(); defer { lock.unlock() }; return stored }
        func append(_ bytes: ArraySlice<UInt8>, max: Int) {
            lock.lock(); defer { lock.unlock() }
            if stored.count < max { stored.append(contentsOf: bytes.prefix(max - stored.count)) }
        }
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
