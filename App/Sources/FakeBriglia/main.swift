import Foundation
import Darwin
import HostKit
import StarterCore

// A stand-in for the Briglia CLI, for tests and for the screenshot lab. It
// speaks the host contract (the lease, the app socket with `host_status`,
// `quit` and `quit_cancel` decided by the reference model, the intent file,
// the exit record, `setup-api discover`) and does nothing else. It is not
// Briglia and reads no Briglia folder: it refuses to run without private
// storage roots.
//
// Its temper is read from `<data root>/fake.json` on every request, so a
// test can change it while the stand-in runs.

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
if args.first == "__helper" {
    // A detached helper of a stand-in daemon: it only waits to be ended.
    while true { sleep(3600) }
}

/// A new process in its own session with exactly this environment; nil when it could not be started.
func startDetached(_ path: String, _ arguments: [String], environment: [String: String]) -> pid_t? {
    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
    var pid: pid_t = 0
    let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    return posix_spawn(&pid, path, nil, &attr, argv, envp) == 0 ? pid : nil
}
func note(_ pid: pid_t?, _ name: String, in folder: String) {
    if let pid { try? "\(pid)".write(toFile: folder + "/" + name, atomically: true, encoding: .utf8) }
}

// Another assistant, started the way the hosted assistant's menu starts one (design §2, §11): through an
// intermediate process that ends at once and passes on no host variable; then a supervisor (`daemon --all`),
// its member (`BRIGLIA_SUPERVISED=1`, another profile), and the member's task. They only wait to be ended;
// the task is one of Apple's programs (macOS hides its environment) and writes a line five times a second.
if args.first == "__extra-start", args.count > 1 {
    var own = ProcessInfo.processInfo.environment
    own["BRIGLIA_HOST"] = nil
    own["BRIGLIA_HOST_NONCE"] = nil
    note(startDetached(CommandLine.arguments[0], ["daemon", "--all", "__extra", args[1]], environment: own), "extra-supervisor.pid", in: args[1])
    exit(0)
}
if let i = args.firstIndex(of: "__extra"), args.count > i + 1 {
    let folder = args[i + 1]
    var own = ProcessInfo.processInfo.environment
    if args.contains("--all") {
        own["BRIGLIA_SUPERVISED"] = "1"
        own["BRIGLIA_PROFILE"] = "work"
        note(startDetached(CommandLine.arguments[0], ["daemon", "--profile", "work", "__extra", folder], environment: own), "extra-member.pid", in: folder)
    } else {
        note(startDetached("/bin/sh", ["-c", "while :; do /bin/date >> \"$0\"; /bin/sleep 0.2; done", folder + "/extra-task.log"], environment: own),
             "extra-task.pid", in: folder)
    }
    while true { sleep(3600) }
}
let cliVersion = ProcessInfo.processInfo.environment["BRIGLIA_FAKE_VERSION"] ?? "\(CLIRelease.minimumVersion)-standin"
if args.first == "--version" {
    print("briglia \(cliVersion)")
    exit(0)
}
guard let dataHome = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], dataHome.hasPrefix("/"),
      ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]?.hasPrefix("/") == true else {
    FileHandle.standardError.write(Data("the stand-in runs only with private XDG_DATA_HOME and XDG_CONFIG_HOME\n".utf8))
    exit(64)
}
let root = DataRoot(dataHome + "/briglia")
_ = JSONFile.ensureFolder(root.host)
let temperFile = root.url.appendingPathComponent("fake.json")

func temper() -> [String: Any] {
    guard let data = try? Data(contentsOf: temperFile), let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
    return o
}
func setTemper(_ change: (inout [String: Any]) -> Void) {
    var t = temper()
    change(&t)
    if let data = try? JSONSerialization.data(withJSONObject: t, options: [.sortedKeys]) { JSONFile.writeData(data, to: temperFile) }
}
func flag(_ key: String, _ fallback: Bool = false) -> Bool { temper()[key] as? Bool ?? fallback }
func number(_ key: String, _ fallback: Double) -> Double { (temper()[key] as? NSNumber)?.doubleValue ?? fallback }
func text(_ key: String, _ fallback: String) -> String { temper()[key] as? String ?? fallback }
func tri(_ key: String, _ fallback: Any) -> Any { temper()[key] ?? fallback }

func display() -> [String: Any] {
    let t = temper()
    return ["assistant_name": t["assistant_name"] ?? "Bree", "provider": t["provider"] ?? "OpenRouter",
            "model": t["model"] ?? "DeepSeek V4.1 Flash", "telegram_bot": t["telegram_bot"] ?? NSNull(),
            "phones": t["phones"] ?? [String]()]
}
/// A mail change that waited for the task in progress is applied once there is none.
func settlePendingMail() {
    guard !flag("task_active"), let waiting = temper()["pending_mail"] as? [String: Any] else { return }
    setTemper {
        $0["pending_mail"] = nil
        if waiting["remove"] as? Bool == true { $0["agentmail_key_last4"] = nil; $0["agentmail_inbox"] = nil }
        else { $0["agentmail_key_last4"] = waiting["last4"]; $0["agentmail_inbox"] = waiting["inbox"] }
    }
}
func email() -> [String: Any] {
    settlePendingMail()
    let t = temper()
    let last4 = t["agentmail_key_last4"]
    return ["provider": last4 is String ? "agentmail" : "none", "agentmail_key_last4": last4 ?? NSNull(),
            "agentmail_inbox": t["agentmail_inbox"] ?? NSNull()]
}

func printJSON(_ object: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

if args.first == "setup-api" {
    switch args.dropFirst().first {
    case "discover":
        if flag("discover_fails") { exit(1) }
        let phones = (temper()["phones"] as? [String])?.count ?? 0
        printJSON(["ok": true, "host_api": 1, "version": cliVersion, "sequence": 134,
                   "data_root": root.url.path, "config_root": ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]! + "/briglia",
                   "provider_configured": tri("provider_configured", true), "name_configured": tri("name_configured", true),
                   "telegram_configured": tri("telegram_configured", temper()["telegram_bot"] is String),
                   "phones_paired": tri("phones_paired", phones), "phone_switch_saved": tri("phone_switch_saved", true),
                   "keep_awake": tri("keep_awake", true),
                   "telegram_pair_operation": temper()["telegram_pair_operation"] ?? NSNull(),
                   "assistants": ["registry": flag("registry"), "supervisor": temper()["supervisor"] ?? false] as [String: Any],
                   "display": display(), "email": email()])
        exit(0)
    case "probe":
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let o = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any], o["kind"] as? String == "agentmail",
              let key = o["api_key"] as? String else { printJSON(["schema": 2, "ok": false, "reason_code": "internal"]); exit(0) }
        // The stand-in's AgentMail: reachable unless told otherwise; it accepts keys that start with "am_" and are long enough.
        if flag("agentmail_unreachable") { printJSON(["schema": 2, "ok": false, "reason": "AgentMail unreachable", "reason_code": "unreachable"]); exit(0) }
        if key.hasPrefix("am_"), key.count >= 12 { printJSON(["schema": 2, "ok": true, "inboxes": ["bree@agentmail.to"]]) }
        else { printJSON(["schema": 2, "ok": false, "reason": "AgentMail returned HTTP 401", "reason_code": "refused"]) }
        exit(0)
    case "apply":
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let o = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] else {
            printJSON(["ok": false, "code": "bad_request"]); exit(2)
        }
        if let awake = (o["keep_awake"] as? [String: Any])?["enabled"] as? Bool { setTemper { $0["keep_awake"] = awake } }
        var warnings: [String] = []
        if let mail = o["email_calendar"] as? [String: Any] {
            // Busy is decided before anything changes; a change that waits is not visible until it is applied.
            let busy = flag("task_active")
            if busy, o["accept_pending"] as? Bool != true {
                printJSON(["ok": false, "error": ["code": "agent_busy"] as [String: Any], "applied": [String]()]); exit(0)
            }
            var change: [String: Any]?
            if mail["provider"] as? String == "agentmail", let key = mail["api_key"] as? String {
                // The stand-in's "check with AgentMail" at the save: unreachable is a warning and the key is saved all the same, as the CLI does.
                if flag("agentmail_unreachable_at_apply") {
                    warnings.append("agentmail: could not list inboxes (unreachable) — continuing; Briglia retries at runtime")
                } else {
                    guard key.hasPrefix("am_"), key.count >= 12 else { printJSON(["ok": false, "code": "agentmail_key_rejected"]); exit(2) }
                }
                change = ["last4": String(key.suffix(4)), "inbox": "bree@agentmail.to"]
            } else if mail["provider"] as? String == "none", mail["remove_credentials"] as? Bool == true {
                change = ["remove": true]
            }
            if let change {
                if busy {
                    setTemper { $0["pending_mail"] = change }
                    printJSON(["ok": true, "applied": ["email_calendar"], "state": "pending", "ticket": "t-1", "restart_needed": false, "warnings": warnings]); exit(0)
                }
                setTemper { $0["pending_mail"] = change }
                settlePendingMail()
            }
        }
        printJSON(["schema": 2, "ok": true, "applied": Array(o.keys.filter { $0 != "accept_pending" }), "restart_needed": false, "warnings": warnings])
        exit(0)
    // `setup-api telegram-pair` (Beta A design §4.6), as the stand-in plays it: JSON lines on stdin and stdout. Its
    // "Telegram" is the temper file: `tg_refuse` (a code for the token step), `tg_timeout` (every wait times out),
    // `tg_candidate` ({name, chat}), `tg_slow_save` (seconds the save takes), `tg_save_refused` (a code for the save).
    // Like the CLI it holds the instance lease (`menu-pairing`) from the accepted token to its end, and the confirmation
    // writes the bot, the chat and the receipt in one write of the temper file (the CLI's one batch). It notes its pid
    // (`tg_session_pid`) and every request it got, without the token (`tg_ops`).
    case "telegram-pair":
        signal(SIGPIPE, SIG_IGN)
        func say(_ o: [String: Any]) { printJSON(o) }
        func noteOp(_ op: String) { setTemper { $0["tg_ops"] = (($0["tg_ops"] as? [String]) ?? []) + [op] } }
        var operation: String?
        var candidate: (name: String, chat: String)?
        var rejected = Set<String>()
        var leaseHeldHere: Int32 = -1
        // `tg_ignore_term`: like a CLI blocked in its save (on the settings lock), SIGTERM does not end it; SIGKILL does.
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        signal(SIGTERM, SIG_IGN)
        if !flag("tg_ignore_term") {
            term.setEventHandler { setTemper { $0["tg_ended_by"] = "SIGTERM" }; exit(143) }
            term.resume()
        }
        setTemper { $0["tg_session_pid"] = Int(getpid()); $0["tg_ops"] = [String]() }
        while let line = readLine(strippingNewline: true) {
            guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], let op = o["op"] as? String else {
                say(["ok": false, "code": "malformed"]); continue
            }
            noteOp(op)
            switch op {
            case "cancel":
                say(["ok": true, "cancelled": true]); setTemper { $0["tg_ended_by"] = "cancel" }; exit(0)
            case "token":
                guard operation == nil else { say(["ok": false, "code": "already_started"]); continue }
                guard let id = o["operation"] as? String, !id.isEmpty, let token = o["token"] as? String, token.contains(":") else {
                    say(["ok": false, "code": "invalid_token"]); continue
                }
                if let code = temper()["tg_refuse"] as? String { say(["ok": false, "code": code, "message": "refused by the stand-in"]); continue }
                let fd = open(root.lease.path, O_CREAT | O_RDWR, 0o600)
                guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                    if fd >= 0 { close(fd) }
                    say(["ok": false, "code": "running"]); continue
                }
                _ = ftruncate(fd, 0)
                _ = "\(getpid()) menu-pairing\n".withCString { write(fd, $0, strlen($0)) }
                leaseHeldHere = fd
                operation = id
                say(["ok": true, "bot": "@fake_bot"])
            case "wait":
                guard operation != nil, leaseHeldHere >= 0 else { say(["ok": false, "code": "no_token"]); continue }
                if let c = candidate { rejected.insert(c.chat); candidate = nil }
                usleep(200_000)
                if flag("tg_timeout") { say(["event": "timeout"]); continue }
                let c = temper()["tg_candidate"] as? [String: String] ?? ["name": "Tester", "chat": "4242"]
                guard let name = c["name"], let chat = c["chat"], !rejected.contains(chat) else { say(["event": "timeout"]); continue }
                candidate = (name, chat)
                say(["event": "candidate", "name": name, "user": chat])
            case "confirm":
                guard let id = operation, let c = candidate else { say(["ok": false, "code": "no_candidate"]); continue }
                usleep(useconds_t(number("tg_slow_save", 0) * 1_000_000))
                if let code = temper()["tg_save_refused"] as? String { say(["ok": false, "code": code]); continue }
                setTemper { $0["telegram_bot"] = "@fake_bot"; $0["telegram_chat"] = c.chat; $0["telegram_pair_operation"] = id }
                say(["ok": true, "paired": true]); setTemper { $0["tg_ended_by"] = "paired" }; exit(0)
            default:
                say(["ok": false, "code": "unknown_op"])
            }
        }
        // The end of input: a cancel, as in the CLI.
        setTemper { $0["tg_ended_by"] = "end_of_input" }
        exit(0)
    default:
        printJSON(["ok": false, "code": "unknown_operation"]); exit(2)
    }
}

guard let mode = args.first, mode == "daemon" || mode == "chat" else {
    FileHandle.standardError.write(Data("usage: --version | daemon | chat | setup-api discover|apply\n".utf8))
    exit(64)
}

// MARK: a running owner

let env = ProcessInfo.processInfo.environment
let hosted = mode == "daemon" && env["BRIGLIA_HOST"] != nil
let nonce = env["BRIGLIA_HOST_NONCE"] ?? ""
let instanceID = env["BRIGLIA_INSTANCE_ID"] ?? String(format: "%016llx", UInt64.random(in: 0 ... .max))
let started = Date()
let myStart: Int = { if case .found(let i) = Proc.info(getpid()) { return i.startTime } else { return 0 } }()
let wall = { Int(Date().timeIntervalSince1970) }

func writeExit(_ reason: String, request: String? = nil) {
    guard hosted else { return }
    var o: [String: Any] = ["schema": 1, "nonce": nonce, "instance_id": instanceID, "image": 1, "reason": reason,
                            "version": cliVersion, "at": wall()]
    if let request { o["request_id"] = request }
    if let counter = IntentFile.read(root).value?.counter { o["intent_counter"] = counter }
    if let data = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) { JSONFile.writeData(data, to: root.exit) }
}

if flag("start_failed") {
    writeExit("start_failed")
    exit(1)
}

// The lease, exactly where Briglia keeps it, with its `<pid> <label>` line.
let leaseFD = open(root.lease.path, O_CREAT | O_RDWR, 0o600)
guard leaseFD >= 0, flock(leaseFD, LOCK_EX | LOCK_NB) == 0 else {
    writeExit(Lease.look(root).label == "menu-pairing" ? "pairing_wait" : "lease_held")
    exit(75)
}
_ = ftruncate(leaseFD, 0)
_ = "\(getpid()) \(mode)\n".withCString { write(leaseFD, $0, strlen($0)) }
_ = fcntl(leaseFD, F_SETFD, FD_CLOEXEC)

if !hosted, let path = env["PATH"] {
    // A start outside the app records the cleaned PATH it runs with.
    let cleaned = ToolFolders.clean(path).entries.map(\.p)
    JSONFile.write(ToolFolders.CLIRecord(schema: 1, entries: cleaned, at: wall()), to: root.lastPath)
}

if flag("helper") {
    // Detached children that carry this launch's environment, for the sweep's tests: this program
    // itself (its environment can be read) and one of Apple's programs (macOS hides its environment).
    func detached(_ path: String, _ arguments: [String], record: String) {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        if posix_spawn(&pid, path, nil, &attr, argv, envp) == 0 {
            try? "\(pid)".write(to: root.url.appendingPathComponent(record), atomically: true, encoding: .utf8)
        }
    }
    detached(CommandLine.arguments[0], ["__helper"], record: "helper.pid")
    detached("/bin/sleep", ["600"], record: "helper-apple.pid")
}

if flag("extra_assistant") {
    // What the hosted assistant's menu does for "another assistant": an intermediate process, which starts the rest and ends.
    _ = startDetached(CommandLine.arguments[0], ["__extra-start", root.url.path], environment: env)
}

let state = NSLock()
var model = QuitModel(instanceID: instanceID, hosted: hosted)
// The phone pairing code this stand-in issued last (`phone` · `pair`), under `state`.
var pairingSerial = 0
var pairingOpen = false

func leave(_ reason: String, request: String? = nil, code: Int32 = 0) -> Never {
    writeExit(reason, request: request)
    unlink(root.socket.path)
    exit(code)
}

signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
signal(SIGPIPE, SIG_IGN)
let signals = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
    s.setEventHandler {
        if flag("ignore_sigterm") { return }
        usleep(UInt32(number("signal_exit_delay", 0) * 1_000_000))
        leave("signal")
    }
    s.resume()
    return s
}

if let crash = temper()["crash_after"] as? NSNumber {
    DispatchQueue.global().asyncAfter(deadline: .now() + crash.doubleValue) { kill(getpid(), SIGKILL) }
}

func pairingOpenNow() -> Bool { state.lock(); defer { state.unlock() }; return pairingOpen }
func pairingSerialNow() -> Int { state.lock(); defer { state.unlock() }; return pairingSerial }

func hostStatus(ref: Any?) -> [String: Any] {
    state.lock()
    let closing = model.closing
    state.unlock()
    let t = temper()
    let phones = (t["phones"] as? [String])?.count ?? 0
    var status: [String: Any] = ["type": "host_status_result", "ref": ref ?? NSNull(), "host_api": 1, "version": cliVersion, "sequence": 134,
            "instance_id": instanceID, "image": 1, "pid": Int(getpid()), "start_time": myStart, "data_root": root.url.path,
            "owner": ["kind": hosted ? "host" : (flag("supervised") ? "supervised" : (mode == "chat" ? "terminal_chat" : "terminal_daemon")),
                      "nonce": nonce, "tty": mode == "chat"] as [String: Any],
            "mode": t["mode"] ?? "full",
            "task": ["active": flag("task_active")] as [String: Any],
            "admission": closing ? "closing" : "open",
            "intent_counter": IntentFile.read(root).value?.counter ?? 0,
            "channels": ["telegram": t["telegram_configured"] ?? (t["telegram_bot"] is String), "phones_paired": t["phones_paired"] ?? phones,
                         "phone_switch_saved": t["phone_switch_saved"] ?? true, "phone_switch_running": t["phone_switch_running"] ?? true,
                         "pairing": ["open": flag("pairing_open") || pairingOpenNow(), "serial": t["pairing_serial"] ?? max(1, pairingSerialNow()),
                                     "expires_at": wall() + 600] as [String: Any]] as [String: Any],
            "keep_awake": ["wanted": t["keep_awake"] ?? true, "held": t["keep_awake_held"] ?? (t["keep_awake"] ?? true),
                           "confirmed": t["keep_awake_confirmed"] ?? ((t["keep_awake"] as? Bool ?? true) ? "yes" : "no")] as [String: Any],
            "assistants": ["registry": flag("registry"), "supervisor": t["supervisor"] ?? false] as [String: Any],
            "display": display(), "email": email(), "landing": t["landing"] ?? "available"]
    status["capabilities"] = t["capabilities"]
    // Change these in fake.json between polls, independently of task_active.
    status["activity"] = t["activity"]
    status["image"] = t["image"] ?? 1
    return status
}

func handle(_ o: [String: Any]) -> [String: Any]? {
    let ref = o["ref"]
    func nack(_ why: String) -> [String: Any] { ["type": "nack", "ref": ref ?? NSNull(), "error": why] }
    switch o["type"] as? String {
    case "host_status":
        // An older Briglia does not know the request and says so.
        if flag("outdated") { return nack("unknown request type \"host_status\"") }
        return hostStatus(ref: ref)
    case "phone":
        // As the CLI's `phone` request (stage S6): `status` lists the paired phones with their ids (from the temper's
        // "phone_ids", or made from "phones"; "phones_unreadable" makes the list "not known"); `pair` makes a
        // ten-minute code; `pair_cancel` withdraws it. The code's payload is a made-up value, never a real one.
        let t = temper()
        let ids = (t["phone_ids"] as? [String]) ?? ((t["phones"] as? [String]) ?? []).map { "id-\($0)" }
        let known = !flag("phones_unreadable")
        func status() -> [String: Any] {
            state.lock(); defer { state.unlock() }
            return ["available": true, "known": known,
                    "phones": known ? ids.map { ["id": $0, "name": $0, "paired_at": 0] as [String: Any] } : [[String: Any]](),
                    "pairing_open": pairingOpen, "pairing_serial": pairingSerial]
        }
        switch o["action"] as? String {
        case "status":
            return ["type": "phone_result", "ref": ref ?? NSNull(), "ok": true, "status": status()]
        case "pair":
            if flag("pair_fails") { return ["type": "phone_result", "ref": ref ?? NSNull(), "ok": false, "code": "relays", "message": "no relay", "status": status()] }
            state.lock()
            pairingSerial += 1
            pairingOpen = true
            let serial = pairingSerial
            state.unlock()
            return ["type": "phone_result", "ref": ref ?? NSNull(), "ok": true, "payload": "standin-pairing-\(serial)",
                    "expires_at": wall() + 600, "serial": serial, "status": status()]
        case "pair_cancel":
            state.lock()
            if (o["serial"] as? NSNumber)?.intValue == pairingSerial { pairingOpen = false }
            state.unlock()
            return ["type": "phone_result", "ref": ref ?? NSNull(), "ok": true, "status": status()]
        default:
            return ["type": "phone_result", "ref": ref ?? NSNull(), "ok": false, "message": "unknown phone action"]
        }
    case "menu":
        // As the CLI: an `ack` that carries the link of the settings page.
        if flag("menu_fails") { return nack("Could not open the menu") }
        return ["type": "ack", "ref": ref ?? NSNull(), "url": text("menu_url", "http://127.0.0.1:49999/menu?token=standin")]
    case "quit":
        guard let attempt = o["attempt"] as? String, let seq = (o["seq"] as? NSNumber)?.intValue, let instance = o["instance_id"] as? String,
              let intent = o["intent"] as? String, let condition = StopCondition(rawValue: o["condition"] as? String ?? "") else {
            return ["type": "error", "ref": ref ?? NSNull(), "message": "bad quit"]
        }
        let stop = intent == "stop"
        state.lock()
        model.taskActive = flag("task_active")
        model.restartRefused = flag("restart_refused")
        // The comparison, the decision and the intent write are one step under the intent's lock.
        let lock = FileLock(root.intentLock, exclusive: true, createFolder: true)
        model.intent = JSONFile.read(Intent.self, at: root.intent)
        // The stop is accepted only when its generation is really stored: the write is the model's own step.
        let fails = flag("intent_write_fails") || lock == nil
        model.store = { fails ? false : JSONFile.write($0, to: root.intent) }
        let decision = model.quit(QuitRequest(attempt: attempt, seq: seq, instanceID: instance, stop: stop, condition: condition), now: wall())
        lock?.unlock()
        let firstAcceptance = decision == .accepted && model.closing
        state.unlock()
        if firstAcceptance {
            DispatchQueue.global().asyncAfter(deadline: .now() + number("quit_exit_delay", 0.3)) { leave(stop ? "stop" : "handover", request: attempt) }
        }
        if flag("drop_replies") { return nil }
        var reply: [String: Any] = ["type": "quit_result", "ref": ref ?? NSNull(), "attempt": attempt, "seq": seq]
        switch decision {
        case .accepted: reply["decision"] = "accepted"; reply["reason"] = NSNull()
        case .stale: reply["decision"] = "stale"; reply["reason"] = NSNull()
        case .superseded: reply["decision"] = "superseded"; reply["reason"] = NSNull()
        case .busy: reply["decision"] = "refused"; reply["reason"] = "busy:task"
        case .closing: reply["decision"] = "refused"; reply["reason"] = "closing"
        case .intentWriteFailed: reply["decision"] = "refused"; reply["reason"] = "intent_write_failed"
        case .cancelled: reply["decision"] = "refused"; reply["reason"] = "cancelled"
        }
        return reply
    case "quit_cancel":
        guard let attempt = o["attempt"] as? String, let seq = (o["seq"] as? NSNumber)?.intValue else {
            return ["type": "error", "ref": ref ?? NSNull(), "message": "bad quit_cancel"]
        }
        state.lock()
        let decision = model.cancel(attempt: attempt, seq: seq)
        state.unlock()
        if flag("drop_replies") { return nil }
        return ["type": "quit_cancel_result", "ref": ref ?? NSNull(), "attempt": attempt, "seq": seq, "decision": decision.rawValue]
    case "pill":
        // The Stop pill of the browser menu, for tests: the intent first, as a new generation, then the exit.
        let id = "pill-\(UInt32.random(in: 0 ..< .max))"
        if hosted { _ = IntentFile.cliStop(root, requestID: id, now: wall()) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { leave("stop", request: id) }
        return ["type": "pill_result", "ref": ref ?? NSNull()]
    default:
        return nack("unknown request type")
    }
}

func serve(_ fd: Int32) {
    var uid: uid_t = 0, gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { close(fd); return }
    func send(_ o: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: o) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { _ = write(fd, $0.baseAddress, $0.count) }
    }
    send(["type": "hello", "protocol": 1])
    var pending = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = read(fd, &buffer, buffer.count)
        if n <= 0 { break }
        pending.append(buffer, count: n)
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending.subdata(in: pending.startIndex..<newline)
            pending.removeSubrange(pending.startIndex...newline)
            if let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let reply = handle(o) { send(reply) }
        }
    }
    close(fd)
}

// Ready: only now does the socket exist and answer.
if flag("never_ready") {
    while true { sleep(3600) }
}
usleep(UInt32(number("ready_delay", 0.2) * 1_000_000))
unlink(root.socket.path)
let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(root.socket.path.utf8)) }
let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
guard bound == 0, listen(listenFD, 16) == 0 else {
    writeExit("start_failed")
    exit(1)
}
chmod(root.socket.path, 0o600)
while true {
    let fd = accept(listenFD, nil, nil)
    if fd < 0 { if errno == EINTR { continue }; break }
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    Thread.detachNewThread { serve(fd) }
}
