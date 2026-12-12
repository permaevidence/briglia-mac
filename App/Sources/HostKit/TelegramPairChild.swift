import Foundation
import Darwin

/// What `setup-api telegram-pair` writes, one JSON object per line (Beta A design §4.6).
public enum TelegramPairMessage: Equatable, Sendable {
    /// `{"ok":true,"bot":"@name"}`: the token was accepted and the session holds the `menu-pairing` lease. nil: the bot
    /// has no user name.
    case bot(String?)
    /// `{"ok":false,"code":…,"message":…}`: that step was refused (`token_refused`, `running`, `storage`, `scan_failed`,
    /// `chat_refused`, …). The message never carries the token: the CLI scrubs it.
    case refused(code: String, message: String?)
    /// `{"event":"candidate","name":…,"user":"<chat id>"}`: someone wrote to the bot.
    case candidate(name: String, chat: String)
    /// `{"event":"timeout"}`: nobody wrote within one wait.
    case timeout
    /// `{"ok":true,"paired":true}`: saved, with this operation's receipt in the same batch.
    case paired
    /// `{"ok":true,"cancelled":true}`.
    case cancelled
    /// Anything else (a newer CLI's line): ignored.
    case other

    public static func parse(_ line: Data) -> TelegramPairMessage {
        guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return .other }
        func text(_ key: String) -> String? { o[key] as? String }
        if let event = text("event") {
            switch event {
            case "candidate":
                guard let name = text("name"), let chat = text("user") else { return .other }
                return .candidate(name: name, chat: chat)
            case "timeout": return .timeout
            default: return .other
            }
        }
        guard let ok = o["ok"] as? Bool else { return .other }
        if !ok { return text("code").map { .refused(code: $0, message: text("message")) } ?? .other }
        if o["paired"] as? Bool == true { return .paired }
        if o["cancelled"] as? Bool == true { return .cancelled }
        if o.keys.contains("bot") { return .bot(text("bot")) }
        return .other
    }
}

/// The app's side of one `setup-api telegram-pair` session: the child, its input and its lines.
///
/// - The child runs under a keeper (`BrigliaHost __telegram-keeper`, `TelegramKeeper`) that the app starts in its own
///   process group: the app's two pipes are the child's standard input and output, and a third pipe is the app's life line.
/// - The token goes to the child on its standard input only: never in an argument, the environment, a file or a log.
/// - Ending the session closes the child's input (the CLI's cancel: a save that had already begun is wholly there with
///   its receipt, or not at all; `discover` tells which) and the life line. The keeper then bounds the child's end
///   (SIGTERM, then SIGKILL, each after a grace). It does the same when the app is gone, since the system closes the app's
///   ends then: the bound never depends on the app being there.
/// - The app sends no signal to anything: only the keeper signals, and only its own child.
public final class TelegramPairChild: @unchecked Sendable {
    public typealias Deliver = (TelegramPairMessage) -> Void
    /// The session's exit status (the child's, through its keeper), or nil when it could not be waited for.
    public typealias Ended = (Int32?) -> Void

    private let lock = NSLock()
    private var input: Int32
    private var life: Int32
    private var exited = false
    /// The longest line read; a longer one is dropped whole (no line the CLI writes comes near it).
    static let lineLimit = 64 * 1024

    private init(input: Int32, life: Int32) { self.input = input; self.life = life }

    /// Starts `keeper __telegram-keeper <grace> <executable> setup-api telegram-pair`, in its own process group, with
    /// exactly `environment` (the keeper hands it on to the child unchanged). `deliver` gets each line, in order, on
    /// `queue`; `ended` comes last, after every line, on `queue`.
    public static func start(keeper: String, executable: String, environment: [String: String], grace: Double = 5,
                             queue: DispatchQueue, deliver: @escaping Deliver, ended: @escaping Ended) -> TelegramPairChild? {
        var toChild: [Int32] = [-1, -1], fromChild: [Int32] = [-1, -1], lifeLine: [Int32] = [-1, -1]
        guard pipe(&toChild) == 0 else { return nil }
        guard pipe(&fromChild) == 0 else { close(toChild[0]); close(toChild[1]); return nil }
        guard pipe(&lifeLine) == 0 else { for fd in toChild + fromChild { close(fd) }; return nil }
        // The ends the app keeps are its own: not inherited by anything it starts later.
        for fd in [toChild[1], fromChild[0], lifeLine[1]] { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        // A session that has gone does not end the app with SIGPIPE when it is written to.
        _ = fcntl(toChild[1], F_SETNOSIGPIPE, 1)
        _ = fcntl(lifeLine[1], F_SETNOSIGPIPE, 1)
        func closeAll() { for fd in toChild + fromChild + lifeLine where fd >= 0 { close(fd) } }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { closeAll(); return nil }
        defer { posix_spawnattr_destroy(&attr) }
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attr, Int16(flags))
        posix_spawnattr_setpgroup(&attr, 0)
        var none = sigset_t(); sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        var all = sigset_t(); sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { closeAll(); return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, toChild[0], 0)
        posix_spawn_file_actions_adddup2(&actions, fromChild[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, lifeLine[0], 3)

        let arguments = [keeper, TelegramKeeper.mode, String(grace), executable, "setup-api", "telegram-pair"]
        let argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for p in argv + envp { free(p) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, keeper, &actions, &attr, argv, envp)
        // The keeper's ends belong to the keeper now (or to nobody).
        close(toChild[0]); close(fromChild[1]); close(lifeLine[0])
        guard rc == 0, pid > 0 else { close(toChild[1]); close(fromChild[0]); close(lifeLine[1]); return nil }

        let child = TelegramPairChild(input: toChild[1], life: lifeLine[1])
        let output = fromChild[0]
        let reading = DispatchGroup()
        reading.enter()
        Thread.detachNewThread {
            var pending = Data()
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            var dropping = false
            while true {
                let n = read(output, &buffer, buffer.count)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { break }
                pending.append(contentsOf: buffer[0..<n])
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = pending[pending.startIndex..<newline]
                    pending.removeSubrange(pending.startIndex...newline)
                    // The end of a line that was too long, or a whole line over the limit: dropped whole.
                    if dropping { dropping = false; continue }
                    if line.isEmpty || line.count > lineLimit { continue }
                    let message = TelegramPairMessage.parse(Data(line))
                    queue.async { deliver(message) }
                }
                if pending.count > lineLimit { pending.removeAll(); dropping = true }
            }
            close(output)
            reading.leave()
        }
        Thread.detachNewThread {
            // The keeper is the app's own child; the app never signals it, so reaping it at once is safe.
            var status: Int32 = 0
            let waited = { () -> Bool in
                while true {
                    if waitpid(pid, &status, 0) == pid { return true }
                    if errno != EINTR { return false }
                }
            }()
            child.lock.lock(); child.exited = true; child.lock.unlock()
            // Every line the child wrote comes before its end (bounded: something holding the pipe open cannot keep the
            // end from being reported).
            _ = reading.wait(timeout: .now() + 2)
            let code: Int32? = waited && (status & 0x7f) == 0 ? (status >> 8) & 0xff : nil
            queue.async { ended(code) }
        }
        return child
    }

    /// One request line. False when it could not be written (the session has gone, or it is ending).
    @discardableResult
    public func send(_ object: [String: Any]) -> Bool {
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object) else { return false }
        data.append(0x0A)
        lock.lock(); defer { lock.unlock() }
        guard input >= 0 else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = write(input, raw.baseAddress! + offset, raw.count - offset)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    /// Ends the session: the child's input and the life line close at once (the CLI's cancel; the keeper bounds the
    /// rest). Safe to call more than once.
    public func end() {
        lock.lock(); defer { lock.unlock() }
        if input >= 0 { close(input); input = -1 }
        if life >= 0 { close(life); life = -1 }
    }

    /// The session has ended (it may not have been reported yet).
    public var hasEnded: Bool { lock.lock(); defer { lock.unlock() }; return exited }

    deinit {
        if input >= 0 { close(input) }
        if life >= 0 { close(life) }
    }
}
