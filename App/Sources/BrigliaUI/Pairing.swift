import Foundation
import HostKit

/// A pairing code as the running Briglia made it (its `phone` request, action `pair`): ten minutes, one use. The payload
/// stays in memory only (Beta B design §6.2): it is never written to a file or a log.
public struct PairingCode: Equatable, Sendable {
    public var payload: String
    /// The CLI's number for this code: a code made later (here or in the browser menu) has another one.
    public var serial: Int
    /// When it runs out, in seconds since 1970 (the CLI's clock is this Mac's).
    public var expiresAt: Int
    public init(payload: String, serial: Int, expiresAt: Int) {
        self.payload = payload; self.serial = serial; self.expiresAt = expiresAt
    }
}

/// Why a code that was shown is no longer shown.
public enum PairingEnd: String, Equatable, Sendable {
    /// It ran out (its own expiry, measured here, whatever any read says).
    case expired
    /// Used, withdrawn, or replaced by a newer code that another surface made.
    case ended
    /// A code is open, but the running Briglia no longer knows its number (it recovered its phone link from its files, or
    /// started again): the window cannot tell whether it is the one shown, so it stops showing it. It may still work
    /// until it runs out.
    case untracked
}

/// What the pairing window shows (plan §7.6, Beta B design §6.2).
public enum PairingScreen: Equatable, Sendable {
    /// iPhone or Telegram.
    case choose
    /// The Telegram steps (plan §7.6, 6b).
    case telegram(TelegramScreen)
    /// Pairing from Off would turn on background operation for the first time.
    case iphoneConsent
    /// An iPhone: Briglia is being started for pairing, or the code is being made.
    case iphoneStarting
    /// An iPhone: the code to scan, or to copy as text, and the seconds it has left.
    case iphoneCode(PairingCode, secondsLeft: Int)
    /// An iPhone: the code shown is no longer shown, and why. [New code]
    case iphoneEnded(PairingEnd)
    /// An iPhone: a new phone paired.
    case iphonePaired(name: String)
    /// It could not go on: a fact (`no_starter`, `phone_app_off`, `no_answer`, `not_known`, `interrupted`, the CLI's own
    /// refusal codes, …). The window words it, with [Try again] and [Close].
    case failed(String)
}

/// What the user does in the pairing window.
/// Where the pairing window opens.
public enum PairingStart: Equatable, Sendable { case list, iphone, telegram }

public enum PairingEvent: Equatable, Sendable {
    case iphone
    case confirmIPhone
    case telegram
    case newCode
    case copyCode
    case tryAgain
    case back
    /// A step of the Telegram path.
    case tg(TelegramEvent)
}

/// The phone status as the running Briglia reports it (its `phone` request, action `status`).
struct PhoneStatus: Equatable {
    struct Phone: Equatable { var id: String; var name: String }
    var phones: [Phone]
    var open: Bool
    var serial: Int

    /// nil unless the answer is `ok` and its list is known: a list that cannot be read is "not known", never "none".
    static func read(_ answer: [String: Any]?) -> PhoneStatus? {
        guard let answer, answer["ok"] as? Bool == true, let status = answer["status"] as? [String: Any],
              status["known"] as? Bool == true, let list = status["phones"] as? [[String: Any]] else { return nil }
        var phones: [Phone] = []
        for entry in list {
            guard let id = entry["id"] as? String, !id.isEmpty else { return nil }
            phones.append(Phone(id: id, name: (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id))
        }
        return PhoneStatus(phones: phones, open: status["pairing_open"] as? Bool ?? false,
                           serial: (status["pairing_serial"] as? NSNumber)?.intValue ?? 0)
    }
}

extension PairingCode {
    /// The code in a `pair` answer, or nil (a refusal, or an answer without one).
    static func read(_ answer: [String: Any]?) -> PairingCode? {
        guard let answer, answer["ok"] as? Bool == true, let payload = answer["payload"] as? String, !payload.isEmpty,
              let serial = (answer["serial"] as? NSNumber)?.intValue, let expires = (answer["expires_at"] as? NSNumber)?.intValue
        else { return nil }
        return PairingCode(payload: payload, serial: serial, expiresAt: expires)
    }
}

/// What this app issued for pairing that must not outlive the window that showed it (Beta B design §6.1 item 2,
/// §6.2): the codes it got, by socket and serial, until a `pair_cancel` for each is answered `ok` or it runs out, and the
/// pairing starts it began, until a starter confirms each withdrawal (`recorded`, or `nothing`: the start is gone). It
/// belongs to the model, not to a window: a reply that comes after its window closed, or after its attempt ended, is
/// withdrawn here, and a withdrawal without its confirmation is sent again from the poll.
@MainActor
final class PairingLedger {
    struct Code: Equatable, Sendable { var socket: URL; var serial: Int; var expiresAt: Int }
    struct Port {
        var starter: (HostRequest, @escaping (HostReply?) -> Void) -> Void
        var phone: ([String: Any], URL, @escaping ([String: Any]?) -> Void) -> Void
        /// The same `phone` request, answered before it returns (bounded): for the app's last moments.
        var phoneNow: ([String: Any], URL) -> [String: Any]?
        var now: () -> Int
    }
    static let retryEvery = 3
    /// A request without an answer after this long counts as unanswered, and may go again.
    static let answerWithin = 15

    private let port: Port
    private(set) var codes: [Code] = []
    private(set) var starts: [String] = []
    /// Each code's or start's latest request: when it went, and whether its answer is still awaited.
    private var sentAt: [String: Int] = [:]
    private var awaited: Set<String> = []

    init(port: Port) { self.port = port }

    private static func key(_ c: Code) -> String { "code \(c.serial) \(c.socket.path)" }
    private static func key(start id: String) -> String { "start " + id }

    /// A code this app got and no window shows any more.
    func withdraw(_ code: Code) {
        guard code.expiresAt > port.now() else { return }        // run out: it cannot be used
        if !codes.contains(code) { codes.append(code) }
        send(code)
    }

    /// A pairing start this app began and no window follows any more.
    func withdrawStart(_ id: String) {
        if !starts.contains(id) { starts.append(id) }
        send(start: id)
    }

    /// From the poll: what is due again. A code that ran out is dropped.
    func tick() {
        let now = port.now()
        codes.removeAll { $0.expiresAt <= now }
        for c in codes where due(Self.key(c), now) { send(c) }
        for id in starts where due(Self.key(start: id), now) { send(start: id) }
        for (op, first) in telegramDecisions {
            if now - first >= Self.telegramDecideWithin { telegramDecisions[op] = nil }
            else if due(Self.key(telegram: op), now) { askTelegram(op) }
        }
    }

    // MARK: Telegram operations whose window closed while their session ran

    /// Once the session's child has ended, the starter reads the receipt afresh (`sessionEnded`). Still in `session`
    /// with the facts read (no receipt): withdrawn. In `starting` (the receipt was read), or gone: nothing more. Facts
    /// that cannot be read: asked again from the poll, for a while; then the operation stays stored, and the main window
    /// offers its choices.
    private(set) var telegramDecisions: [String: Int] = [:]
    static let telegramDecideWithin = 120
    private static func key(telegram op: String) -> String { "telegram " + op }

    func decideTelegram(_ op: String) {
        if telegramDecisions[op] == nil { telegramDecisions[op] = port.now() }
        askTelegram(op)
    }

    private func askTelegram(_ op: String) {
        let k = Self.key(telegram: op)
        if awaited.contains(k), port.now() - (sentAt[k] ?? 0) < Self.answerWithin { return }
        awaited.insert(k)
        sentAt[k] = port.now()
        port.starter(.sessionEnded(id: op)) { [self] reply in
            awaited.remove(k)
            // Only an answered request read the receipt afresh: a refusal carries an older view. Asked again.
            guard telegramDecisions[op] != nil, reply?.code == "ok", let s = reply?.snapshot else { return }
            guard s.recordsReadable else { return }                                             // says nothing: asked again
            guard let p = s.pending, p.id == op else { telegramDecisions[op] = nil; return }       // gone
            if p.phase == "session" {
                guard s.view == "telegram_session" else { return }                                // facts not read
                telegramDecisions[op] = nil
                withdrawStart(op)
            } else {
                telegramDecisions[op] = nil                                                          // starting, or past it
            }
        }
    }

    private func due(_ key: String, _ now: Int) -> Bool {
        let last = sentAt[key] ?? Int.min / 2
        return awaited.contains(key) ? now - last >= Self.answerWithin : now - last >= Self.retryEvery
    }

    private func send(_ c: Code) {
        let k = Self.key(c)
        if awaited.contains(k), port.now() - (sentAt[k] ?? 0) < Self.answerWithin { return }
        awaited.insert(k)
        sentAt[k] = port.now()
        port.phone(["action": "pair_cancel", "serial": c.serial], c.socket) { [self] answer in
            awaited.remove(k)
            if answer?["ok"] as? Bool == true { codes.removeAll { $0 == c } }
        }
    }

    private func send(start id: String) {
        let k = Self.key(start: id)
        if awaited.contains(k), port.now() - (sentAt[k] ?? 0) < Self.answerWithin { return }
        awaited.insert(k)
        sentAt[k] = port.now()
        port.starter(.cancel(id: id)) { [self] reply in
            awaited.remove(k)
            if let code = reply?.code, code == "recorded" || code == "nothing" { starts.removeAll { $0 == id } }
        }
    }

    /// The app is quitting: each code still owed is withdrawn now, its answer awaited (bounded); each start's cancel goes
    /// once more (a starter also ends a start whose window went silent).
    func quitting() {
        let now = port.now()
        for c in codes where c.expiresAt > now {
            if port.phoneNow(["action": "pair_cancel", "serial": c.serial], c.socket)?["ok"] as? Bool == true { codes.removeAll { $0 == c } }
        }
        for id in starts { port.starter(.cancel(id: id)) { _ in } }
    }
}

/// The pairing window's work for an iPhone (Beta B design §6.1 items 4 and 5, §6.2):
/// - **A Briglia that runs and can make codes** pairs in place: the app reads its phone ids (the baseline) before the first
///   code, asks it for a code, and shows it bound to the serial and expiry it returned. A new phone id is a new phone.
/// - **Nothing runs:** a pairing start through the starter. Its reply carries the operation's id; the window answers with
///   its first heartbeat (the acknowledgement) and keeps beating every 2 s while it is open. Once the child has taken its
///   baseline (`baselineTaken`), the window asks it for a code as above. A new phone promotes the child into the ordinary
///   start (the starter's rule).
/// - **One attempt at a time.** A choice of iPhone, or Try again, begins an attempt; Back, a failure and closing end it.
///   Every reply carries the attempt (and the code request) that asked: one that is not the current one never changes
///   the window, and whatever it carries (a code, a pairing start) is withdrawn through the ledger, which outlives the
///   window. Ending an attempt withdraws what it holds the same way. A recognised new phone ends the asking for codes.
@MainActor
final class PairingFlow {
    struct Port {
        /// A request to the starter, and its reply (nil: none came).
        var starter: (HostRequest, @escaping (HostReply?) -> Void) -> Void
        /// A `phone` request (its `action` and fields) to whatever answers on this socket, and its answer (nil: none).
        var phone: ([String: Any], URL, @escaping ([String: Any]?) -> Void) -> Void
        /// The starter's latest view.
        var snapshot: () -> Snapshot?
        /// Now, in seconds since 1970.
        var now: () -> Int
        /// Where whatever this window no longer follows goes, to be withdrawn and seen through.
        var ledger: PairingLedger
        /// The Telegram path: a `setup-api telegram-pair` session of the adopted Briglia (nil: none could be started),
        /// and a link opened in the browser.
        var session: (_ deliver: @escaping @MainActor (TelegramPairMessage) -> Void,
                      _ ended: @escaping @MainActor (Int32?) -> Void) -> TelegramSession? = { _, _ in nil }
        var open: (URL) -> Void = { _ in }
    }

    private(set) var screen: PairingScreen = .choose
    var changed: (() -> Void)?
    /// The user's choice ended what the window was for (Telegram's third choice): the window closes.
    var finished: (() -> Void)?
    private let port: Port

    private enum Mode: Equatable {
        case none
        case confirming(Snapshot.AdoptionFacts)
        case savingConsent
        /// Asked the starter for a pairing start; its reply has not come.
        case asking
        /// Briglia is starting by itself: its code will come from it, in place, once it answers.
        case waitingForOwner(since: Int)
        case inPlace(socket: URL)
        case start(op: String)
        case finished
    }
    private var mode: Mode = .none
    /// The current attempt, and within it the current code request (the first, then each New code). A reply is current
    /// only for both.
    private var attempt = 0
    private var generation = 0
    /// The phone ids before the first code (this window's own copy), and the socket of the Briglia they were read from:
    /// only an id not in it, read from that same Briglia, is a new phone.
    private var baseline: [String]?
    private var baselineSocket: URL?
    /// The start left the starter's view without its word: the phone list is being read to decide (once).
    private var concluding = false
    /// The code the window holds (shown, or ended but not yet withdrawn), and where it came from.
    private var code: PairingCode?
    private var codeSocket: URL?
    /// One `phone` request of the current code request at a time.
    private var askingPhone = false
    private var lastBeat: Int?
    private var closed = false
    /// The pairing start's operation has been seen in the starter's view: only then does its absence mean it ended.
    private var opSeen = false
    private var startedAt = 0
    /// A new phone was recognised in this attempt: no more codes are asked for.
    private var succeeded = false
    /// The Telegram path, while it is chosen.
    private var telegram: TelegramFlow?

    /// How long the window waits for a Briglia that is starting by itself to answer.
    static let ownerWait = 90
    static let beatEvery = 2

    init(port: Port) { self.port = port }

    private func show(_ s: PairingScreen) {
        guard screen != s else { return }
        screen = s
        changed?()
    }

    /// The attempt ends on a failure: what it holds is withdrawn, and the window says why.
    private func fail(_ why: String) {
        endAttempt()
        mode = .finished
        show(.failed(why))
    }

    func handle(_ event: PairingEvent) {
        guard !closed else { return }
        switch event {
        case .iphone:
            guard mode == .none || mode == .finished, telegram == nil else { return }
            begin()
        case .confirmIPhone:
            confirmIPhone()
        case .telegram:
            guard mode == .none || mode == .finished, telegram == nil else { return }
            beginTelegram()
        case .newCode: newCode()
        case .tryAgain:
            if telegram != nil { return }
            endAttempt(); begin()
        case .back:
            if let t = telegram {
                if t.atIntro || t.isOver { leaveTelegram() } else { t.back() }
                return
            }
            endAttempt(); show(.choose)
        case .copyCode: break                       // the model copies `code` (see `currentCode`)
        case .tg(let e):
            guard let t = telegram else { return }
            // A path that is over is begun afresh, from what the window sees now.
            if e == .tryAgain, t.isOver { return beginTelegram() }
            t.handle(e)
        }
    }

    // MARK: Telegram

    /// The Telegram path, for the install as the window sees it now (or as the starter keeps it: an operation it has).
    private func beginTelegram() {
        telegram?.close()
        let flow = TelegramFlow(port: .init(starter: port.starter, snapshot: port.snapshot, session: port.session, open: port.open,
                                            now: port.now, ledger: port.ledger), snapshot: port.snapshot())
        flow.changed = { [weak self, weak flow] in
            guard let self, let flow, self.telegram === flow else { return }
            self.show(.telegram(flow.screen))
        }
        flow.backToChoice = { [weak self, weak flow] in
            guard let self, let flow, self.telegram === flow else { return }
            self.leaveTelegram()
        }
        flow.pairInstead = { [weak self, weak flow] id in
            guard let self, let flow, self.telegram === flow else { return }
            self.adoptStart(id)
        }
        flow.done = { [weak self, weak flow] in
            guard let self, let flow, self.telegram === flow else { return }
            self.finished?()
        }
        telegram = flow
        show(.telegram(flow.screen))
    }

    private func leaveTelegram() {
        telegram?.close()
        telegram = nil
        mode = .none
        show(.choose)
    }

    /// An operation the starter keeps for this window to take up (a Telegram pairing that was not finished, or still
    /// handing over): the window opens on it instead of the choice.
    func resumeStored() {
        guard telegram == nil, mode == .none, let p = port.snapshot()?.pending, p.kind == "telegram", !p.cancelling else { return }
        beginTelegram()
    }

    /// The token, from the model's field, for the Telegram session.
    func submitTelegramToken(_ token: String) {
        telegram?.submit(token: token)
    }

    /// "Pair an iPhone instead": the pairing start that replaced the Telegram operation is this window's start now. Its
    /// first heartbeat, sent at once, is its acknowledgement.
    private func adoptStart(_ id: String) {
        telegram?.close()
        telegram = nil
        endAttempt()
        mode = .start(op: id)
        opSeen = false
        startedAt = port.now()
        show(.iphoneStarting)
        beat()
    }

    /// The code on screen, while it is shown.
    var currentCode: PairingCode? {
        if case .iphoneCode(let c, _) = screen { return c }
        return nil
    }

    private func current(_ a: Int, _ g: Int) -> Bool { !closed && a == attempt && g == generation }

    /// What the window holds goes to the ledger: the code it got (unless a new phone used it: then it is withdrawn too,
    /// in case it is still open), and a pairing start that no new phone has made the ordinary one. Then a new attempt
    /// number makes every reply still on its way a stale one.
    private func endAttempt() {
        if let held = code, let socket = codeSocket {
            port.ledger.withdraw(.init(socket: socket, serial: held.serial, expiresAt: held.expiresAt))
        }
        if case .start(let op) = mode, !succeeded { port.ledger.withdrawStart(op) }
        attempt += 1
        generation = 0
        mode = .none
        baseline = nil
        baselineSocket = nil
        code = nil
        codeSocket = nil
        askingPhone = false
        lastBeat = nil
        opSeen = false
        succeeded = false
        concluding = false
    }

    private func begin() {
        endAttempt()
        guard let s = port.snapshot(), let adoption = s.adoption else { return fail("no_starter") }
        if s.owner == nil, s.desired != "running", !adoption.hostedConsent {
            mode = .confirming(adoption)
            return show(.iphoneConsent)
        }
        let socket = DataRoot(adoption.dataRoot).socket
        show(.iphoneStarting)
        if let owner = s.owner {
            // Whoever answers can make the code itself, if its phone app is running: in place (item 5).
            guard owner.phoneSwitchRunning else { return fail("phone_app_off") }
            mode = .inPlace(socket: socket)
            takeBaselineThenCode(socket)
        } else if s.desired == "running" {
            // Briglia is starting (or about to): the starter refuses a pairing start; its code will come from it.
            mode = .waitingForOwner(since: port.now())
        } else {
            mode = .asking
            let mine = attempt
            let ledger = port.ledger
            port.starter(.beginPairing(instance: nil)) { [weak self] reply in
                let id = reply?.code == "recorded" ? reply?.snapshot?.pending.flatMap { $0.kind == "pairing" ? $0.id : nil } : nil
                // Closed, or another attempt by now: the start this reply names is withdrawn, and never acknowledged.
                guard let self, !self.closed, self.attempt == mine, self.mode == .asking else {
                    if let id { ledger.withdrawStart(id) }
                    return
                }
                self.started(id, reply)
            }
        }
    }

    private func confirmIPhone() {
        guard case .confirming(let install) = mode else { return }
        guard let s = port.snapshot(), s.recordsReadable, s.adoption == install,
              s.owner == nil, s.desired != "running" else { return fail("stale") }
        mode = .savingConsent
        show(.iphoneStarting)
        let mine = attempt
        port.starter(.setConsent) { [weak self] reply in
            // Back, close or a newer attempt must never start pairing on a late save.
            guard let self, self.attempt == mine, !self.closed, self.mode == .savingConsent else { return }
            guard reply?.code == "ok" else { return self.fail("could_not_save") }
            guard let current = self.port.snapshot(), current.recordsReadable,
                  let saved = current.adoption, saved.hostedConsent,
                  saved.executable == install.executable, saved.dataRoot == install.dataRoot
            else { return self.fail("stale") }
            self.begin()
        }
    }

    /// The reply to `beginPairing`: its operation's id. The first heartbeat, sent at once, is its acknowledgement.
    private func started(_ id: String?, _ reply: HostReply?) {
        guard let reply else { return fail("no_answer") }
        guard let id else { return fail(Self.refusal(reply)) }
        mode = .start(op: id)
        // Seen only in the view the window follows (its own snapshot), never in the reply alone.
        opSeen = false
        startedAt = port.now()
        beat()
    }

    private func beat() {
        guard case .start(let op) = mode else { return }
        lastBeat = port.now()
        port.starter(.pairingAlive(id: op)) { _ in }
    }

    /// Every second while the window is open. Its own deadlines (a code's expiry, the wait for an owner) are kept by its
    /// own clock, whatever any read says.
    func tick() {
        guard !closed else { return }
        telegram?.tick()
        let now = port.now()
        switch mode {
        case .none, .confirming, .savingConsent, .asking, .finished:
            break
        case .waitingForOwner(let since):
            if now - since >= Self.ownerWait { return fail("no_answer") }
            guard let s = port.snapshot() else { return }
            if let owner = s.owner, let adoption = s.adoption {
                guard owner.phoneSwitchRunning else { return fail("phone_app_off") }
                let socket = DataRoot(adoption.dataRoot).socket
                mode = .inPlace(socket: socket)
                takeBaselineThenCode(socket)
            }
        case .inPlace(let socket):
            follow(socket, now: now)
        case .start(let op):
            if lastBeat.map({ now - $0 >= Self.beatEvery }) ?? true { beat() }
            // A code shown runs out, and counts down, by the window's clock, whatever the starter's view says (or whether
            // there is one).
            if let shown = code {
                if now >= shown.expiresAt { ended(.expired) }
                else if case .iphoneCode = screen { show(.iphoneCode(shown, secondsLeft: shown.expiresAt - now)) }
            }
            // A view whose records could not be read says nothing about the start: neither that it is there nor that
            // it ended.
            guard let s = port.snapshot(), s.recordsReadable else { return }
            if let pending = s.pending, pending.id == op {
                opSeen = true
                guard !succeeded, pending.phase == "code", pending.baselineTaken, let adoption = s.adoption else { return }
                let socket = DataRoot(adoption.dataRoot).socket
                if code == nil {
                    if case .iphoneEnded = screen { return }      // the user asks for a new one
                    takeBaselineThenCode(socket)
                } else {
                    follow(socket, now: now)
                }
            } else if !opSeen {
                // The view shown is older than the start: it is looked at again, for a while.
                if now - startedAt >= Self.ownerWait { fail("interrupted") }
            } else {
                over(op, s)
            }
        }
    }

    /// The start is over (its operation left a readable view of the starter after the window saw it). Only the starter's
    /// own word for this operation, a promotion, or a readable phone list of the same Briglia with a new phone, says it
    /// paired. Without the starter's word, the operation stays the window's until that is decided, and a start the window
    /// gives up is withdrawn through the ledger (`nothing` if it is gone, as it should be).
    private func over(_ op: String, _ s: Snapshot) {
        if succeeded { mode = .finished; return }
        if let outcome = s.outcome, outcome.id == op {
            // The starter ended it, in its own words: nothing is left to withdraw of it, and no heartbeat goes any more.
            mode = .finished
            if outcome.view == "running" {
                // Promoted: by the starter's rule, a phone not in the baseline paired. Its name, when it can be read.
                succeeded = true
                withdrawHeldCode()
                show(.iphonePaired(name: ""))
                if let socket = baselineSocket { nameTheNewPhone(socket) }
                return
            }
            return fail(outcome.view == "pairing_cancelled" ? "cancelled" : "interrupted")
        }
        // The starter's word for it is not there (a later operation's replaced it): the phone list of the Briglia the
        // baseline came from decides; another installation's list says nothing about it.
        guard !concluding else { return }
        concluding = true
        guard let adoption = s.adoption, let base = baseline, let socket = baselineSocket,
              DataRoot(adoption.dataRoot).socket == socket else { return fail("interrupted") }
        let mine = (attempt, generation)
        port.phone(["action": "status"], socket) { [weak self] answer in
            guard let self, self.current(mine.0, mine.1) else { return }
            if let status = PhoneStatus.read(answer), let new = status.phones.first(where: { !base.contains($0.id) }) {
                self.succeeded = true
                self.mode = .finished
                self.withdrawHeldCode()
                self.show(.iphonePaired(name: new.name))
            } else {
                self.fail("interrupted")
            }
        }
    }

    /// The baseline (once), then a code from whatever answers on `socket`.
    private func takeBaselineThenCode(_ socket: URL) {
        guard !askingPhone, !succeeded else { return }
        // Once the baseline is read, every read and code of the attempt comes from that same Briglia.
        if let base = baselineSocket, base != socket { return }
        askingPhone = true
        let mine = (attempt, generation)
        let ledger = port.ledger
        port.phone(["action": "status"], socket) { [weak self] answer in
            guard let self, self.current(mine.0, mine.1), self.isCurrent(socket) else { return }
            guard let status = PhoneStatus.read(answer) else { return self.fail("not_known") }
            if self.baseline == nil { self.baseline = status.phones.map(\.id); self.baselineSocket = socket }
            // A phone that paired meanwhile (with an earlier code): paired, and no new code is asked for.
            if let base = self.baseline, let new = status.phones.first(where: { !base.contains($0.id) }) {
                self.askingPhone = false
                return self.paired(new.name)
            }
            self.port.phone(["action": "pair"], socket) { [weak self] answer in
                let made = PairingCode.read(answer)
                // Closed, another attempt or code request by now, or a phone paired meanwhile: this code is withdrawn.
                guard let self, self.current(mine.0, mine.1), self.isCurrent(socket), !self.succeeded else {
                    if let made { ledger.withdraw(.init(socket: socket, serial: made.serial, expiresAt: made.expiresAt)) }
                    return
                }
                self.askingPhone = false
                guard let made else { return self.fail((answer?["code"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "pair") }
                self.code = made
                self.codeSocket = socket
                self.show(.iphoneCode(made, secondsLeft: max(0, made.expiresAt - self.port.now())))
            }
        }
    }

    /// While a code is shown: its expiry first, by this window's clock; then a new phone id ends it as paired, and a code
    /// the CLI no longer has open under its serial (replaced or closed elsewhere), or whose number it lost, is no longer
    /// shown as good.
    private func follow(_ socket: URL, now: Int) {
        guard let shown = code else { return }
        if now >= shown.expiresAt { return ended(.expired) }
        show(.iphoneCode(shown, secondsLeft: shown.expiresAt - now))
        if let base = baselineSocket, base != socket { return }
        guard !askingPhone else { return }
        askingPhone = true
        let mine = (attempt, generation)
        port.phone(["action": "status"], socket) { [weak self] answer in
            guard let self, self.current(mine.0, mine.1) else { return }
            self.askingPhone = false
            // An answer that cannot be read decides nothing: it is asked again next second.
            guard self.code == shown, let status = PhoneStatus.read(answer) else { return }
            if let base = self.baseline, let new = status.phones.first(where: { !base.contains($0.id) }) { return self.paired(new.name) }
            if !status.open || (status.serial != 0 && status.serial != shown.serial) { return self.ended(.ended) }
            if status.serial == 0, shown.serial != 0 { return self.ended(.untracked) }
        }
    }

    /// The code is not shown any more: it is withdrawn (an untracked or replaced one may still be open).
    private func ended(_ why: PairingEnd) {
        withdrawHeldCode()
        show(.iphoneEnded(why))
    }

    /// A new phone paired: no more codes in this attempt; whatever code the window holds is withdrawn (the phone used
    /// one; any other must not stay open). In place, that is the end; a start stays until the starter promotes it.
    private func paired(_ name: String) {
        succeeded = true
        withdrawHeldCode()
        if case .inPlace = mode { mode = .finished }
        show(.iphonePaired(name: name))
    }

    private func withdrawHeldCode() {
        if let held = code, let socket = codeSocket {
            port.ledger.withdraw(.init(socket: socket, serial: held.serial, expiresAt: held.expiresAt))
        }
        code = nil
        codeSocket = nil
    }

    /// "Paired", with the new phone's name when the running Briglia can say it (an id not in the baseline).
    private func nameTheNewPhone(_ socket: URL) {
        let mine = (attempt, generation)
        port.phone(["action": "status"], socket) { [weak self] answer in
            guard let self, self.current(mine.0, mine.1), let base = self.baseline, let status = PhoneStatus.read(answer),
                  let new = status.phones.first(where: { !base.contains($0.id) }) else { return }
            self.show(.iphonePaired(name: new.name))
        }
    }

    private func isCurrent(_ socket: URL) -> Bool {
        switch mode {
        case .inPlace(let s): return s == socket
        case .start: return true
        default: return false
        }
    }

    /// New code: the code held is withdrawn at once (so it never stays open behind "Getting a code"), and a new code
    /// request begins; a status read still on its way belongs to the old one and decides nothing.
    /// Only from the Briglia the attempt is following, and never while the end of its start is being decided (the
    /// decision is not superseded by a code request).
    private func newCode() {
        guard !succeeded, !concluding, let s = port.snapshot(), s.recordsReadable, let adoption = s.adoption else { return }
        let socket = DataRoot(adoption.dataRoot).socket
        if let base = baselineSocket, base != socket { return }
        switch mode {
        case .inPlace(let own) where own == socket: break
        case .start(let op) where s.pending?.id == op: break
        default: return
        }
        withdrawHeldCode()
        generation += 1
        askingPhone = false
        show(.iphoneStarting)
        takeBaselineThenCode(socket)
    }

    /// The window was closed: the attempt ends (what it holds is withdrawn), and nothing more is done.
    func close() {
        guard !closed else { return }
        telegram?.close()
        telegram = nil
        endAttempt()
        closed = true
    }

    /// A refusal of `beginPairing`, as a fact the window words.
    static func refusal(_ reply: HostReply) -> String {
        switch (reply.refusal, reply.refusalDetail) {
        case ("needs", "channel"?): return "phone_app_off"
        case ("needs", let detail?): return "needs_" + detail
        case (let view?, _): return view
        default: return reply.code
        }
    }
}

/// The words for a pairing window's failure, each with what to do.
enum PairingWords {
    static func failure(_ why: String, l: L) -> String {
        switch why {
        case "no_starter":
            return l("Briglia's background part is not answering. Try again in a moment.",
                     "La parte in background di Briglia non risponde. Riprova tra un momento.")
        case "phone_app_off", "unavailable":
            return l("The phone app is turned off in {name}'s settings. Turn it on in its full settings, then try again.",
                     "L'app per il telefono è disattivata nelle impostazioni di {name}. Attivala nelle impostazioni complete, poi riprova.")
        case "no_answer":
            return l("{name} did not answer. Try again.", "{name} non ha risposto. Riprova.")
        case "could_not_save":
            return l("Briglia could not save your choice. Try again.", "Briglia non è riuscita a salvare la tua scelta. Riprova.")
        case "not_known", "files":
            return l("{name} could not read its pairing data. Nothing was changed. Try again in a moment.",
                     "{name} non è riuscito a leggere i dati di abbinamento. Non è cambiato nulla. Riprova tra un momento.")
        case "relays":
            return l("Could not reach the pairing service. Check the internet connection.",
                     "Impossibile raggiungere il servizio di abbinamento. Controlla la connessione a internet.")
        case "too_many":
            return l("No more phones can be paired. Remove one in {name}'s full settings first.",
                     "Non si possono abbinare altri telefoni. Rimuovine uno prima, nelle impostazioni complete di {name}.")
        case "busy":
            return l("{name} is taking in a message from a phone right now. Try again in a moment.",
                     "{name} sta ricevendo un messaggio da un telefono proprio ora. Riprova tra un momento.")
        case "storage", "code_storage":
            return l("{name} could not save to disk. Nothing was changed. Try again.",
                     "{name} non è riuscito a salvare sul disco. Non è cambiato nulla. Riprova.")
        case "stopped":
            return l("{name}'s phone link is not running. Try again in a moment.",
                     "Il collegamento con il telefono di {name} non è attivo. Riprova tra un momento.")
        case "offer":
            return l("The pairing code could not be made: the assistant's name is too long for it. Rename it in its full settings.",
                     "Non è stato possibile creare il codice: il nome dell'assistente è troppo lungo. Rinominalo nelle impostazioni complete.")
        case "interrupted":
            return l("Pairing was interrupted. Try again.", "L'abbinamento si è interrotto. Riprova.")
        case "cancelled":
            return l("Pairing was cancelled.", "L'abbinamento è stato annullato.")
        case "busy_ask":
            return l("{name} is in the middle of something. Try again when it is idle.",
                     "{name} è nel mezzo di un lavoro. Riprova quando è libero.")
        case "another_owner", "supervised", "one_moment", "stale":
            return l("{name} is being changed right now. Try again in a moment.",
                     "{name} sta cambiando proprio ora. Riprova tra un momento.")
        default:
            return l("That did not work. Nothing was changed. Try again.", "Non ha funzionato. Non è cambiato nulla. Riprova.")
        }
    }
}
