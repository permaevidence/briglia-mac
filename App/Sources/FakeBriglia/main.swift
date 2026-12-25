import Foundation
import CoreFoundation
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
/// `version` in fake.json: a running stand-in goes on under the version it started with, as a program does.
let cliVersion: String = {
    let env = ProcessInfo.processInfo.environment
    if let home = env["XDG_DATA_HOME"], let data = try? Data(contentsOf: URL(fileURLWithPath: home + "/briglia/fake.json")),
       let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let version = o["version"] as? String { return version }
    return env["BRIGLIA_FAKE_VERSION"] ?? "\(CLIRelease.minimumVersion)-standin"
}()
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
    var reply = object
    if args == ["setup-api", "discover"] || args == ["setup-api", "extras-runner"], temper()["runner_facts"] != nil {
        reply["responder_cdhash"] = UpdateIdentity.cdhash(URL(fileURLWithPath: CommandLine.arguments[0]))
    }
    let data = (try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys])) ?? Data("{}".utf8)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

if args.first == "setup-api" {
    switch args.dropFirst().first {
    case "extras-runner":
        fakeRunner(root, options: temper())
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
                   "assistants": temper()["runner_facts"] ?? (["registry": flag("registry"), "supervisor": temper()["supervisor"] ?? false] as [String: Any]),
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

// SIGUSR1: the end of an update. The same process goes on as the program that is installed by now.
signal(SIGUSR1, SIG_IGN)
let updated = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .global())
updated.setEventHandler {
    var none = sigset_t()
    sigemptyset(&none)
    pthread_sigmask(SIG_SETMASK, &none, nil)
    execv(CommandLine.arguments[0], CommandLine.unsafeArgv)
    leave("start_failed", code: 1)
}
updated.resume()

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
            "assistants": t["runner_facts"] ?? (["registry": flag("registry"), "supervisor": t["supervisor"] ?? false] as [String: Any]),
            "display": display(), "email": email(), "landing": t["landing"] ?? "available"]
    status["capabilities"] = t["capabilities"]
    if flag("unified_updates") {
        var capabilities = t["capabilities"] as? [String] ?? []
        if !capabilities.contains("unified_updates") { capabilities.append("unified_updates") }
        status["capabilities"] = capabilities
    }
    if (status["capabilities"] as? [String])?.contains("unified_updates") == true || t["updates"] != nil {
        status["updates"] = fakeUpdates(t)
        status["data_root"] = t["update_data_root"] ?? root.url.path
    }
    // Change these in fake.json between polls, independently of task_active.
    status["activity"] = t["activity"]
    status["image"] = t["image"] ?? 1
    return status
}

// fake.json: unified_updates toggles capability independently of the schema
// block. "updates" overrides any fields, including a complete active intent.
// <verb>_refused and <verb>_silent control each answer independently.
let updateRecordLock = NSLock()

func fakeIntent(_ t: [String: Any], id: String) -> [String: Any] {
    let step: [String: Any] = ["kind": t["step_kind"] ?? "cli", "step_gen": t["step_gen"] ?? 1,
                               "state": t["step_state"] ?? "waiting", "outcome": t["step_outcome"] ?? NSNull()]
    return ["id": id, "aliases": [String](), "steps": [step], "origin": "app", "created": wall(), "updated": wall(), "recipients": 1,
            "waiting_for": (step["state"] as? String == "waiting") ? "free" as Any : NSNull(),
            "outcome": t["intent_outcome"] ?? NSNull()]
}

func fakeUpdates(_ t: [String: Any]) -> [String: Any] {
    let id = String(format: "%016llx%016llx", UInt64.random(in: .min ... .max), UInt64.random(in: .min ... .max))
    let cli: [String: Any] = ["latest": NSNull(), "eligible": false, "check": t["engine_check"] ?? "none",
                              "checked_at": t["engine_checked_at"] ?? NSNull()]
    let overrides = t["updates"] as? [String: Any] ?? [:]
    let generation = fakeGeneration(overrides)
    let selection = FakeSelection(t, generation: generation)
    // Like C2, identify the installed executable even when a Terminal launch
    // uses a different spelling of the path in argv[0].
    let executable = Proc.executable(of: getpid()) ?? CommandLine.arguments[0]
    var block: [String: Any] = ["schema": 1, "generation": generation,
                                "upgrade_token": id, "check_enabled": true,
                                "executable": executable, "cli": cli, "active": NSNull(),
                                "app_step_wanted": t["app_step_wanted"] ?? NSNull(), "notices": t["notices"] ?? [[String: Any]](),
                                "host_report_at": NSNull()]
    if t["step_state"] != nil { block["active"] = fakeIntent(t, id: text("intent_id", String(repeating: "a", count: 32))) }
    if let step = FakeAppStep(t) {
        block["active"] = step.active
        block["app_step_wanted"] = step.wanted
    }
    for (key, value) in overrides { block[key] = value }
    block["managed"] = selection.managed
    block["token"] = selection.token
    if let issued = block["upgrade_token"] as? String, let generation = updateInteger(block["generation"]) {
        updateRecordLock.withLock { issuedIDs[issued] = generation }
    }
    return block
}

private var issuedIDs = [String: Int]()
private var admittedIDs = [String: Int]()
private var currentGeneration = 0

// Changing just the observation does not reset the installation's epoch.
private func fakeGeneration(_ overrides: [String: Any]) -> Int {
    updateRecordLock.withLock {
        if let epoch = updateInteger(overrides["generation"]), epoch != currentGeneration {
            currentGeneration = epoch
            issuedIDs.removeAll()
            admittedIDs.removeAll()
        }
        return currentGeneration
    }
}

private func updateInteger(_ raw: Any?) -> Int? {
    guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
          let value = Int(n.stringValue), value >= 0 else { return nil }
    return value
}

// Typed wire fields and presence facts. The contract supplies value grammars,
// refusal precedence and mutations, including the per-receipt predicates.
private struct FakeReport: Decodable {
    struct Launch: Decodable { let instance_id: String; let image: Int }
    struct Offer: Codable, Equatable { let offer_id, version: String; let sequence, host_api: Int }
    struct App: Decodable {
        let version, check: String
        let sequence: Int
        let checked_at: Int?
        let offer: Offer?
    }
    struct Receipt: Decodable {
        let id, state: String
        let step_gen: Int
        let txn, outcome, claim: String?
        var code: String { outcome ?? state }

        func facts(_ grammar: ReceiverRule.Grammar, missingTxn: Bool, rawOutcome: Any?) -> Set<String> {
            var facts: Set<String> = ["state:" + state]
            if missingTxn { facts.insert("missingTxn") }
            // outcome must be present and non-null (coordinator 2026-12-14, C2 receipt grammar).
            if rawOutcome == nil { facts.insert("missingOutcome") } else if rawOutcome is NSNull { facts.insert("nullOutcome") }
            if let claim, !grammar.matches(claim, grammar.identifier) { facts.insert("badClaim") }
            if let outcome {
                if outcome != state { facts.insert("outcomeDiffers") }
                if !grammar.matches(outcome, grammar.failureCode) { facts.insert("badFailureCode") }
            }
            return facts
        }
    }
    let launch: Launch
    let generation, host_api_max: Int
    let updater: String
    let app: App
    let steps: [Receipt]
    let notices_acked: [String]
}

// The configured wanted object seeds an app-only intent. Persist the
// receiver's state separately so a lost socket reply changes no decision.
private struct FakeAppStep {
    let id: String
    let offer: String
    let seed: Int
    let generation: Int
    let reportedAdoptionID: String?
    var gen: Int
    var state = "wanted"
    var adoptionID: String?
    var claim: String?
    var txn: String?
    var outcome: String?
    var offerFields: FakeReport.Offer?

    init?(_ t: [String: Any]) {
        guard let input = t["app_step_wanted"] as? [String: Any],
              let id = input["id"] as? String, let offer = input["offer_id"] as? String,
              let seed = updateInteger(input["step_gen"]) else { return nil }
        self.id = id
        self.offer = offer
        self.seed = seed
        gen = seed
        generation = fakeGeneration(t["updates"] as? [String: Any] ?? [:])
        reportedAdoptionID = updateInteger(t["reported_generation"]) == generation ? t["reported_adoption_id"] as? String : nil
        // A step can appear after the report that established management.
        if t["reported_managed"] as? Bool == true { adoptionID = reportedAdoptionID }
        if let saved = t["received_step"] as? [String: Any],
           saved["id"] as? String == id, saved["offer_id"] as? String == offer,
           updateInteger(saved["seed"]) == seed, updateInteger(saved["generation"]) == generation,
           let gen = updateInteger(saved["step_gen"]), let state = saved["state"] as? String {
            self.gen = gen
            self.state = state
            adoptionID = saved["adoption_id"] as? String ?? adoptionID
            txn = saved["txn"] as? String
            claim = saved["claim"] as? String
            outcome = saved["outcome"] as? String
            aggregate = saved["aggregate"] as? String
            if let fields = saved["offer"], let data = try? JSONSerialization.data(withJSONObject: fields) {
                offerFields = try? JSONDecoder().decode(FakeReport.Offer.self, from: data)
            }
        }
    }

    var intent: [String: Any] {
        let step: [String: Any] = ["kind": "app", "state": state, "step_gen": gen, "outcome": outcome as Any? ?? NSNull()]
        return ["id": id, "steps": [step], "outcome": aggregate as Any? ?? NSNull(),
                "waiting_for": outcome == nil ? "host" as Any : NSNull()]
    }

    var aggregate: String?
    var active: Any { outcome == nil ? intent as Any : NSNull() }

    var wanted: Any {
        guard state == "wanted" else { return NSNull() }
        return ["id": id, "step_gen": gen, "offer_id": offer] as [String: Any]
    }

    func save(_ t: inout [String: Any]) {
        var saved: [String: Any] = ["id": id, "offer_id": offer, "seed": seed, "generation": generation,
                                    "step_gen": gen, "state": state]
        saved["adoption_id"] = adoptionID
        saved["txn"] = txn
        saved["claim"] = claim
        saved["outcome"] = outcome
        saved["aggregate"] = aggregate
        if let offerFields, let data = try? JSONEncoder().encode(offerFields) {
            saved["offer"] = try? JSONSerialization.jsonObject(with: data)
        }
        t["received_step"] = saved
    }

    var facts: Set<String> {
        var facts: Set<String> = [outcome == nil ? "open" : "settled", txn == nil ? "unbound" : "bound"]
        if gen < Int.max - 1 { facts.insert("canAdvance") }
        if claim == nil { facts.insert("noClaim") }
        return facts
    }

    mutating func apply(_ change: ReceiverRule.Change, claim: String? = nil, txn: String? = nil, code: String? = nil) {
        state = change.state
        if change.advance == true {
            gen += 1
            self.claim = nil
            self.txn = nil
        }
        if change.bindClaim == true, let claim { self.claim = claim }
        if change.bindTxn == true { self.txn = txn }
        outcome = change.outcome == "$code" ? code : change.outcome
        aggregate = change.aggregate
    }

    mutating func receive(_ report: FakeReport, adoption: String?) {
        var identity = facts
        identity.insert(report.updater)
        if let adoptionID, adoptionID != adoption { identity.insert("changedAdoption") }
        if let reportedAdoptionID, reportedAdoptionID == adoption { identity.insert("sameReportedAdoption") }
        if let rule = receiverRules.first(where: { $0.phase == "adoption" && $0.matches(identity) }) {
            if let change = rule.change { apply(change) }
            if rule.bindAdoption == true { adoptionID = adoption }
            if rule.skipReceipts == true { return }
        }
        let offered = report.app.offer
        if offerFields == nil, offered?.offer_id == offer { offerFields = offered }
        for row in report.steps {
            var input = facts
            input.insert(report.updater)
            input.insert("state:" + row.state)
            input.insert("code:" + row.code)
            if row.id == id && row.step_gen == gen { input.insert("sameStep") }
            if row.txn == txn { input.insert("sameTxn") }
            if row.claim == nil || row.claim == claim { input.insert("matchingClaim") }
            if claim == nil || input.contains("matchingClaim") { input.insert("compatibleClaim") }
            if let change = ReceiverRule.transition("receipt", input) {
                apply(change, claim: row.claim, txn: row.txn, code: row.code)
            }
        }
        var input = facts
        input.insert(report.updater)
        if offered?.offer_id != offer || offered != offerFields { input.insert("changedOffer") }
        if let change = ReceiverRule.transition("after", input) { apply(change) }
    }
}

// First matching row wins in each phase. "validate" rows participate in
// request order for every receipt before any mutation. "adoption" runs
// once before processing an accepted batch. "receipt" rows read
// the previous receipt's result, then "after" considers the final state.
private struct ReceiverRule: Decodable {
    struct Request: Decodable { let type: String }
    struct Grammar: Decodable {
        let updaters, checks: [String]
        let version, identifier, failureCode, admissionID: String
        func matches(_ text: String, _ pattern: String) -> Bool {
            text.range(of: pattern, options: .regularExpression) != nil
        }
    }
    struct Change: Decodable {
        let state: String
        let bindClaim, bindTxn, advance: Bool?
        let outcome, aggregate: String?
    }
    let request: Request
    let when: [String]
    let unless: [String]?
    let phase: String?
    let bindAdoption, skipReceipts: Bool?
    let grammar: Grammar?
    let change: Change?
    let result: String
    let managed: Bool

    var refusal: String? {
        result == "ok" ? nil : String(result.dropFirst("refused: ".count))
    }

    func matches(_ facts: Set<String>) -> Bool {
        facts.isSuperset(of: when) && facts.isDisjoint(with: unless ?? [])
    }

    static func transition(_ phase: String, _ facts: Set<String>) -> Change? {
        receiverRules.first { $0.phase == phase && $0.matches(facts) }?.change
    }
}

private let receiverRules: [ReceiverRule] = {
    guard let path = temper()["receiver_contract"] as? String,
          let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let rows = try? JSONDecoder().decode([ReceiverRule].self, from: data) else { return [] }
    return rows
}()

private struct FakeSelection {
    let managed: Bool
    let offer: String?
    let token: String

    init(_ t: [String: Any], generation: Int) {
        let block = t["updates"] as? [String: Any] ?? [:]
        if let reported = t["reported_managed"] as? Bool {
            managed = reported && t["reported_instance"] as? String == instanceID &&
                updateInteger(t["reported_image"]) == updateInteger(t["image"] ?? 1) &&
                updateInteger(t["reported_generation"]) == generation
        } else {
            managed = (block["managed"] ?? t["managed"]) as? Bool == true
        }
        offer = managed ? t["reported_offer"] as? String : nil
        let base = block["token"] as? String ?? "1234567890abcdef"
        token = offer.map { AdoptionDigest.of(base + "\0" + $0) } ?? base
    }
}

private func updateRule(_ verb: String, _ o: [String: Any], _ t: [String: Any],
                        step: FakeAppStep?, report decoded: inout FakeReport?) -> ReceiverRule? {
    guard let grammar = receiverRules.compactMap(\.grammar).first else { return nil }
    var receipts = [Set<String>]()
    let block = t["updates"] as? [String: Any] ?? [:]
    let current = fakeGeneration(block)
    let selection = FakeSelection(t, generation: current)
    var facts = Set<String>()
    let app = o["origin"] as? String == "app"
    let none = verb == "upgrade_request" && app && o["generation"] as? String == "none"
    let epoch = none ? 0 : updateInteger(o["generation"])
    if none { facts.insert("none") }
    if epoch == nil || (block["generation"] != nil && updateInteger(block["generation"]) == nil) { facts.insert("badEpoch") }
    if epoch != current { facts.insert("stale") }
    if !selection.managed { facts.insert("unmanaged") }
    let id = o["id"] as? String
    if id == nil { facts.insert("missingID") }

    switch verb {
    case "host_updates_report":
        if o["adoption_id"] == nil {
            facts.insert("missingAdoptionID")
        } else if (o["adoption_id"] as? String).map({ JSONValue.matches($0, grammar.admissionID) }) != true {
            facts.insert("badAdoptionID")
        }
        if let data = try? JSONSerialization.data(withJSONObject: o),
           let report = try? JSONDecoder().decode(FakeReport.self, from: data),
           let info = o["app"] as? [String: Any], info["offer"] != nil, let date = info["checked_at"],
           let steps = o["steps"] as? [[String: Any]], let ref = o["ref"] as? String, !ref.isEmpty {
            let app = report.app
            if !grammar.updaters.contains(report.updater) { facts.insert("badReportValue") }
            if !grammar.checks.contains(app.check) { facts.insert("unknownCheck") }
            if !grammar.matches(app.version, grammar.version) { facts.insert("badAppVersion") }
            if app.sequence < 0 { facts.insert("negativeSequence") }
            if report.host_api_max <= 0 { facts.insert("nonpositiveMaximum") }
            if let offer = app.offer {
                if !grammar.matches(offer.offer_id, grammar.identifier) { facts.insert("badOfferID") }
                if !grammar.matches(offer.version, grammar.version) { facts.insert("badOfferVersion") }
                if offer.sequence <= 0 { facts.insert("nonpositiveOfferSequence") }
                if offer.host_api <= 0 { facts.insert("nonpositiveOfferAPI") }
            }
            facts.insert("check:" + app.check)
            if app.check != "none" { facts.insert("datedCheck") }
            if date is NSNull { facts.insert("nullDate") }
            else if let n = date as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                    !["d", "f"].contains(String(cString: n.objCType)) {
                facts.insert("integerDate")
                if n.intValue < 0 { facts.insert("negativeDate") }
            } else { facts.insert("nonIntegerDate") }
            if report.launch.instance_id != instanceID || report.launch.image != updateInteger(t["image"] ?? 1) {
                facts.insert("wrongImage")
            }
            receipts = zip(report.steps, steps).map { $0.facts(grammar, missingTxn: $1["txn"] == nil, rawOutcome: $1["outcome"]) }
            if grammar.updaters.contains(report.updater) { facts.insert(report.updater) }
            decoded = report
        } else { facts.insert("badReportShape") }
    case "upgrade_request":
        if !app { facts.insert("notApp") }
        let token = o["token"] as? String
        let offer = o["offer_id"] as? String
        if !(o["token"] is NSNull) {
            facts.insert("tokenNotNull")
            facts.insert(token == nil ? "badTokenField" : "tokenPresent")
        }
        if !(o["offer_id"] is NSNull) {
            facts.insert("offerNotNull")
            facts.insert(offer == nil ? "badOfferField" : "offerPresent")
        }
        if token == nil && offer == nil { facts.insert("bare") }
        if offer != selection.offer { facts.insert("offerDiffers") }
        if token != selection.token { facts.insert("tokenDiffers") }
        if let id {
            updateRecordLock.withLock {
                if !grammar.matches(id, grammar.admissionID) || issuedIDs[id] != current {
                    facts.insert("unissued")
                }
                if admittedIDs[id] == current { facts.insert("replay") }
            }
        }
    case "upgrade_authorize":
        let gen = (o["step_gen"] as? NSNumber).flatMap {
            CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : Int($0.stringValue)
        }
        if id == nil || gen == nil || !(o["offer_id"] is String)
            || !(o["claim"] is String) || !(o["txn"] is String) { facts.insert("badAuthorization") }
        facts.insert(step != nil && step?.id == id ? "knownID" : "unknownID")
        if let step {
            facts.formUnion(step.facts)
            if let bound = step.adoptionID, let reported = step.reportedAdoptionID, bound != reported {
                facts.insert("changedAdoption")
            }
            if step.gen != gen || step.offer != o["offer_id"] as? String { facts.insert("wrongStep") }
            if step.offer != selection.offer { facts.insert("changedOffer") }
            if let claim = o["claim"] as? String {
                if !grammar.matches(claim, grammar.identifier) { facts.insert("badClaim") }
                if let bound = step.claim, claim != bound { facts.insert("wrongClaim") }
            }
            if let txn = o["txn"] as? String {
                if !grammar.matches(txn, grammar.identifier) { facts.insert("badTxn") }
                facts.insert(step.txn == txn ? "sameTxn" : "differentTxn")
            }
        }
    case "upgrade_get", "upgrade_cancel":
        if let id {
            let active = block["active"] as? [String: Any]
            if let step, step.id == id { facts.formUnion(step.facts) }
            let known = step?.id == id || id == active?["id"] as? String ||
                (active?["aliases"] as? [String])?.contains(id) == true ||
                (t["step_state"] != nil && id == text("intent_id", String(repeating: "a", count: 32))) ||
                updateRecordLock.withLock { admittedIDs[id] == current }
            facts.insert(known ? "knownID" : "unknownID")
        }
    default: return nil
    }
    return receiverRules.first { rule in
        guard rule.request.type == verb else { return false }
        if rule.phase == "validate" { return receipts.contains(where: rule.matches) }
        return rule.phase == nil && rule.matches(facts)
    }
}

func recordUpdate(_ o: [String: Any]) {
    updateRecordLock.lock()
    defer { updateRecordLock.unlock() }
    setTemper { t in
        var requests = t["update_requests"] as? [[String: Any]] ?? []
        requests.append(o)
        t["update_requests"] = Array(requests.suffix(128))
    }
}

// Fault injection is separate from the receiver. A configured refusal for
// a new claim can survive a lost reply. It cannot change a bound replay.
private func injectedAuthorizationRefusal(_ o: [String: Any], _ t: [String: Any], step: FakeAppStep?) -> String? {
    guard let step, let claim = o["claim"] as? String, let txn = o["txn"] as? String,
          step.claim != claim || step.txn == nil else { return nil }
    let key = "\(step.generation):\(step.id):\(step.gen):\(claim):\(txn)"
    var refusals = t["authorization_decisions"] as? [String: String] ?? [:]
    if let code = refusals[key] { return code }
    guard let code = t["upgrade_authorize_refused"] as? String else { return nil }
    if !["not_known", "busy", "unavailable", "unknown_authority", "not_managed"].contains(code) {
        refusals[key] = code
        setTemper { $0["authorization_decisions"] = refusals }
    }
    return code
}

func handle(_ o: [String: Any]) -> [String: Any]? {
    let ref = o["ref"]
    func nack(_ why: String) -> [String: Any] { ["type": "nack", "ref": ref ?? NSNull(), "error": why] }
    switch o["type"] as? String {
    case "host_status":
        // An older Briglia does not know the request and says so.
        if flag("outdated") { return nack("unknown request type \"host_status\"") }
        if flag("host_status_silent") { return nil }
        var status = hostStatus(ref: ref)
        if o["display_activity_api"] as? Int == 1 { status["display_activity"] = temper()["display_activity"] }
        return status
    case "host_updates_report", "upgrade_request", "upgrade_cancel", "upgrade_get", "upgrade_authorize", "command":
        guard let verb = o["type"] as? String,
              verb != "command" || o["line"] as? String == "/upgrade check" else { return nack("unknown command") }
        recordUpdate(o)
        let t = temper()
        if flag(verb + "_silent") { return nil }
        guard flag("unified_updates") || (t["capabilities"] as? [String])?.contains("unified_updates") == true
        else { return nack("unsupported") }
        var result: [String: Any] = ["type": verb + "_result", "ref": ref ?? NSNull()]
        // Like the CLI's socket layer, below the contract table: every new verb needs a non-empty string ref.
        // A missing or mistyped ref is refused first, as request_unreadable, and changes no state.
        if verb != "command", (ref as? String)?.isEmpty != false {
            result["ok"] = false
            result["refused"] = "request_unreadable"
            return result
        }
        guard ref is String else { return nack("missing ref") }
        var step = FakeAppStep(t)
        var report: FakeReport?
        let rule = updateRule(verb, o, t, step: step, report: &report)
        guard verb == "command" || rule != nil else { return nack("missing receiver rule") }
        var refusal = rule?.refusal
        if verb == "upgrade_authorize" {
            if flag("upgrade_authorize_nack") { return nack("unsupported") }
            if flag("upgrade_authorize_unknown") { result["ok"] = false; return result }
            refusal = injectedAuthorizationRefusal(o, t, step: step) ?? refusal
        } else if refusal == nil { refusal = t[verb + "_refused"] as? String }
        if let refusal {
            result["ok"] = false
            result["refused"] = refusal
            return result
        }
        let id = o["id"] as? String
        if let change = rule?.change, step?.id == id {
            step?.apply(change, claim: o["claim"] as? String, txn: o["txn"] as? String)
            setTemper { step?.save(&$0) }
        }
        if verb == "upgrade_authorize" {
            result["ok"] = true
            return flag("upgrade_authorize_drop_reply") ? nil : result
        }
        if verb == "command" {
            // The freshness regression exercises a CLI that finishes immediately.
            if t["immediate_engine_check"] as? Bool != true {
                let began = wall()
                while wall() == began { usleep(10_000) }
            }
            setTemper { values in
                values["engine_checked_at"] = wall()
                values["engine_check"] = t["check_result"] ?? "ok"
            }
            result["handled"] = true
            result["lines"] = [String]()
        } else if verb == "host_updates_report" {
            guard let report else { return nack("missing report") }
            let adoption = o["adoption_id"] as? String
            step?.receive(report, adoption: adoption)
            result["ok"] = true
            setTemper { values in
                step?.save(&values)
                let app = o["app"] as? [String: Any]
                values["reported_offer"] = (app?["offer"] as? [String: Any])?["offer_id"]
                values["reported_adoption_id"] = adoption
                values["reported_managed"] = rule?.managed
                values["reported_generation"] = o["generation"]
                values["reported_instance"] = instanceID
                values["reported_image"] = t["image"] ?? 1
            }
        } else {
            if verb == "upgrade_request", let id = o["id"] as? String {
                updateRecordLock.withLock { admittedIDs[id] = issuedIDs[id] }
                result["cli_step"] = t["cli_step"]
                result["app_step"] = t["app_step"]
            }
            if verb != "upgrade_get" { result["ok"] = true }
            var intent = fakeIntent(t, id: id ?? "")
            if let step, step.id == id { intent = step.intent }
            else if let change = rule?.change { intent["outcome"] = change.aggregate }
            result["intent"] = t[verb + "_intent"] ?? intent
        }
        return result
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
        let capable = flag("unified_updates") || (temper()["capabilities"] as? [String])?.contains("unified_updates") == true
        let update = o["condition"] as? String == "update_ready"
        if capable || update || flag("record_quit") { recordUpdate(o) }
        if update && (!capable || flag("unknown_condition")) {
            return ["type": "error", "ref": ref ?? NSNull(), "message": "quit: condition must be idle or confirmed"]
        }
        guard let attempt = o["attempt"] as? String, let seq = (o["seq"] as? NSNumber)?.intValue, let instance = o["instance_id"] as? String,
              let intent = o["intent"] as? String, let condition = StopCondition(rawValue: update ? "idle" : (o["condition"] as? String ?? "")) else {
            return ["type": "error", "ref": ref ?? NSNull(), "message": "bad quit"]
        }
        let stop = intent == "stop"
        state.lock()
        model.taskActive = flag("task_active") || (update && flag("update_busy"))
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
