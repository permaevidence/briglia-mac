import Foundation
import HostKit

/// How a Telegram pairing begins, as the install is found when Telegram is chosen (plan §21.2.1 and §21.2.3; Beta A
/// design §7.2, `telegram`).
public enum TelegramStart: String, Equatable, Sendable {
    /// Nothing runs: the session runs at once. The pairing turns Briglia on in the background; cancelling leaves it off.
    case stopped
    /// A Briglia the starter did not launch (in Terminal): it stops there, and starts here once Telegram is paired.
    case terminal
    /// Briglia's saved choice is On (the app's own runs, or is about to start again): it is off while the session
    /// runs, and starts again when the session is done or cancelled.
    case hosted
}

/// The Telegram steps of the pairing window (plan §7.6, 6b).
public enum TelegramScreen: Equatable, Sendable {
    /// What pairing Telegram does, before anything is done. `bot`: the bot it uses now (pairing another replaces it).
    case intro(TelegramStart, bot: String?)
    /// Briglia is stopping for the session (the hand-over), or the session is starting.
    case preparing(stopping: Bool)
    /// Steps 1 and 2: BotFather, then the token. `checking`: the token went and its answer has not come. `problem`: why
    /// the last one was refused, as a code the window words.
    case token(checking: Bool, problem: String?)
    /// Step 3: open the bot and press Start; waiting for the first message. `timedOut`: a whole wait passed with none.
    case waiting(bot: String?, timedOut: Bool)
    /// Is this you?
    case candidate(bot: String?, name: String)
    /// The pairing is being saved, or the starter is reading its receipt.
    case saving
    /// Saved, with this attempt's receipt. `on`: Briglia has started; until then it is starting.
    case paired(bot: String?, on: Bool)
    /// It ended before the pairing was saved, after Briglia was stopped for it (plan §21.2.1): [Continue pairing]
    /// [Pair an iPhone instead] and a third choice. `startsAgain`: the third choice starts Briglia again (its saved
    /// choice is On), or leaves it off; nil while the saved choice cannot be read (then the third choice waits).
    /// `terminal`: it was stopped in Terminal, where it can start again.
    case notFinished(startsAgain: Bool?, terminal: Bool)
    /// It could not go on: a fact the window words, with [Try again] and [Close].
    case failed(String)
}

/// What the user does in the Telegram steps. The token itself never travels in an event: the model hands it over.
public enum TelegramEvent: Equatable, Sendable {
    /// The intro's [Continue] or [Stop and pair].
    case begin
    /// [Continue] under the token field: the model hands the field's text over (`PairingFlow.submitTelegramToken`).
    case submitToken
    case openBotFather
    case openBot
    case keepWaiting
    case thisIsMe
    case notMe
    case continuePairing
    case pairIPhoneInstead
    /// The third choice: leave it off, or start it again.
    case leave
    case tryAgain
}

/// The app's end of one `setup-api telegram-pair` session: `TelegramPairChild`, or a test's stand-in.
public protocol TelegramSession: AnyObject {
    @discardableResult func send(_ object: [String: Any]) -> Bool
    /// Ends the session: its input closes (the CLI's cancel); its keeper bounds the rest.
    func endSession()
}

extension TelegramPairChild: TelegramSession {
    public func endSession() { end() }
}

/// The Telegram path of the pairing window (plan §7.6 6b, §21.2.1; Beta A design §4.6 and §7.2 `telegram`; Beta B
/// design §6.3):
/// - **Before anything:** the intro says what pairing Telegram does for this install. Its confirmation is the consent to
///   running in the background (`setConsent`, when it is not given yet), then `beginTelegram` for the Briglia the window
///   saw (or for none).
/// - **The starter** stops that Briglia (the hand-over), then records the operation in `session`. Nothing is started
///   while a session runs: the session holds the lease.
/// - **The session** is this app's child (`setup-api telegram-pair`): the token on its input only, then the wait for the
///   first message, the candidate, and the confirmation, which saves the bot with this operation's receipt.
/// - **Paired** is known by the receipt, never by an answer: the starter reads it (`sessionEnded` makes it look at once)
///   and moves the operation to `starting`, the ordinary start.
/// - **A session that ends without the receipt:** Cancel or Back gives up the operation (`cancel`) when Briglia was off
///   or was the app's own: the first stays off, the second starts again. A Briglia stopped in Terminal leaves the
///   operation stored, with the three choices of plan §21.2.1. So does a session that ended by itself.
/// - **Closing the window** ends the session the same way as Back; once its child has ended, the operation's decision and
///   withdrawal go through the ledger, which outlives the window.
@MainActor
final class TelegramFlow {
    struct Port {
        var starter: (HostRequest, @escaping (HostReply?) -> Void) -> Void
        var snapshot: () -> Snapshot?
        /// Starts a session of the adopted Briglia; nil when it could not be started.
        var session: (_ deliver: @escaping @MainActor (TelegramPairMessage) -> Void,
                      _ ended: @escaping @MainActor (Int32?) -> Void) -> TelegramSession?
        var open: (URL) -> Void
        var now: () -> Int
        var ledger: PairingLedger
    }

    private(set) var screen: TelegramScreen
    var changed: (() -> Void)?
    /// "Pair an iPhone instead": the pairing start that replaced the operation, for the iPhone path to follow.
    var pairInstead: ((String) -> Void)?
    /// The Telegram path is over without a pairing, and the window goes back to its choice (looked at afresh).
    var backToChoice: (() -> Void)?
    /// The user's own choice ended the path (the third choice, taken as it was shown): the window closes.
    var done: (() -> Void)?
    private let port: Port

    private enum AfterEnd: Equatable { case decide, retry }
    private enum Mode: Equatable {
        case intro
        /// The consent and `beginTelegram` are on their way.
        case asking
        /// The starter has the operation; the window follows it until it is in `session`.
        case following(op: String)
        /// The session child runs.
        case session(op: String)
        /// The child was asked to end (Back, Try again): its end comes first, then the decision or a new session.
        case ending(op: String, then: AfterEnd)
        /// The child ended without `paired`: what the starter makes of it. Only its replies to `sessionEnded` decide
        /// (asked again every `confirmEvery` seconds): they read the receipt after the child ended.
        case deciding(op: String, byUser: Bool, since: Int, asked: Int)
        /// The child said it saved: the starter's own reading of the receipt is awaited.
        case confirming(op: String, since: Int, asked: Int)
        /// The starter has the receipt (the operation is in `starting`): it starts Briglia.
        case starting(op: String)
        case notFinished(op: String)
        case finished
    }
    private var mode: Mode = .intro
    private var start: TelegramStart
    private var instance: String?
    /// The saved choice's counter the intro was made from: `beginTelegram` carries it, and the starter refuses it
    /// (`stale`) when the saved choice changed, so the operation is only ever admitted under the promise the user read.
    private var counter: Int?
    private var bot: String?
    private var child: TelegramSession?
    /// Each session is one number: a line or an end from another is stale.
    private var sessionNumber = 0
    private var closed = false
    /// What closing the window asked of the session still running: the operation to decide on, once its child has
    /// ended (the session's end callback holds this, not the window).
    private final class AfterClose { var decide: String? }
    private var afterClose = AfterClose()

    /// How long the window waits for the starter's word on a session that ended (the receipt read, the operation's phase).
    static let decideWithin = 30
    /// How often the window asks the starter to read the receipt again while it confirms one.
    static let confirmEvery = 5

    /// The install as `s` shows it: who answers, the saved choice, and that choice's counter. nil: the saved choice
    /// cannot be read, and the intro promises nothing.
    private static func classify(_ s: Snapshot?) -> (start: TelegramStart, instance: String?, counter: Int?)? {
        guard let s, s.recordsReadable else { return nil }
        if let owner = s.owner { return (s.ownerIsOwnChild ? .hosted : .terminal, owner.instanceID, s.intentCounter) }
        // Nothing answers: a saved On (a start under way, a crash's backoff) starts again whatever happens here.
        return (s.desired == "running" ? .hosted : .stopped, nil, s.intentCounter)
    }

    /// A new Telegram path, for the install as `snapshot` shows it.
    init(port: Port, snapshot s: Snapshot?) {
        self.port = port
        let display = s?.owner?.display ?? s?.stored?.display
        bot = display?.telegramBot
        let found = Self.classify(s)
        start = found?.start ?? .stopped
        instance = found?.instance
        counter = found?.counter
        screen = .intro(start, bot: bot)
        // An operation the starter already has (the window was closed, the app quit): taken up where it is.
        if let p = s?.pending, p.kind == "telegram", !p.cancelling {
            start = p.targetOwned == false ? .terminal : (s?.desired == "running" ? .hosted : .stopped)
            switch p.phase {
            case "handover":
                mode = .following(op: p.id)
                screen = .preparing(stopping: true)
            case "session":
                mode = .notFinished(op: p.id)
                screen = notFinishedScreen(s)
            case "starting":
                mode = .starting(op: p.id)
                screen = .paired(bot: bot, on: false)
            default:
                break
            }
        } else if found == nil {
            // Nothing can be promised about the saved choice: nothing is begun until it can be read.
            mode = .finished
            screen = .failed("not_known")
        }
    }

    /// The window is in its intro (Back there returns to the choice).
    var atIntro: Bool { mode == .intro }
    /// Nothing of this path is under way any more (a failure, a choice made): Try again begins it afresh.
    var isOver: Bool { mode == .finished }

    private func show(_ s: TelegramScreen) {
        guard screen != s else { return }
        screen = s
        changed?()
    }

    private func fail(_ why: String) {
        mode = .finished
        show(.failed(why))
    }

    private func notFinishedScreen(_ s: Snapshot?) -> TelegramScreen {
        let known = s?.recordsReadable == true
        return .notFinished(startsAgain: known ? s?.desired == "running" : nil, terminal: start == .terminal)
    }

    // MARK: events

    func handle(_ event: TelegramEvent) {
        guard !closed else { return }
        switch event {
        case .begin:
            guard mode == .intro else { return }
            begin()
        case .submitToken:
            break                                   // the model hands the token over (see the event's comment)
        case .openBotFather:
            if let url = URL(string: "https://t.me/BotFather") { port.open(url) }
        case .openBot:
            guard let name = bot.map({ $0.hasPrefix("@") ? String($0.dropFirst()) : $0 }), !name.isEmpty,
                  name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }), let url = URL(string: "https://t.me/" + name) else { return }
            port.open(url)
        case .keepWaiting, .notMe:
            guard case .session = mode, child?.send(["op": "wait"]) == true else { return }
            show(.waiting(bot: bot, timedOut: false))
        case .thisIsMe:
            guard case .session = mode, child?.send(["op": "confirm"]) == true else { return }
            show(.saving)
        case .continuePairing:
            guard case .notFinished(let op) = mode else { return }
            runSession(op)
        case .pairIPhoneInstead:
            guard case .notFinished(let op) = mode else { return }
            mode = .finished
            show(.preparing(stopping: false))
            port.starter(.pairInstead(id: op)) { [weak self, ledger = port.ledger] reply in
                let id = reply?.code == "recorded" ? reply?.snapshot?.pending.flatMap { $0.kind == "pairing" ? $0.id : nil } : nil
                // The window closed meanwhile: the start that replaced it is withdrawn, as any late start is.
                guard let self, !self.closed else {
                    if let id { ledger.withdrawStart(id) }
                    return
                }
                guard let id else { return self.fail(reply.map(PairingFlow.refusal) ?? "no_answer") }
                self.pairInstead?(id)
            }
        case .leave:
            // The third choice is offered only when the saved choice it follows is known, and it follows the saved
            // choice as it is pressed: a different one is shown first (the user presses what it says), and one that
            // cannot be read now offers nothing.
            guard case .notFinished(let op) = mode, case .notFinished(_?, _) = screen else { return }
            let current = notFinishedScreen(port.snapshot())
            guard current == screen else { return show(current) }
            mode = .finished
            port.ledger.withdrawStart(op)
            done?()
        case .tryAgain:
            // A step failed inside the session: a new session for the same operation, once the old one has ended. (A
            // path that is over is begun afresh by the window, from what it sees now.)
            guard case .session(let op) = mode else { return }
            endChild(op, then: .retry)
        }
    }

    /// The token, from the model's field. It goes to the session's input and nowhere else; nothing here keeps it.
    func submit(token raw: String) {
        guard case .session(let op) = mode, case .token(let checking, _) = screen, !checking else { return }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        guard token.contains(":") else { return show(.token(checking: false, problem: "invalid_token")) }
        guard child?.send(["op": "token", "operation": op, "token": token]) == true else { return show(.token(checking: false, problem: "no_session")) }
        show(.token(checking: true, problem: nil))
    }

    // MARK: the operation

    private func begin() {
        // What the intro promised is checked again against what the starter shows now: a changed install, or a saved
        // choice that cannot be read, begins nothing.
        guard let found = Self.classify(port.snapshot()) else { return fail("not_known") }
        if found.start != start || found.instance != instance {
            start = found.start
            instance = found.instance
            counter = found.counter
            return show(.intro(start, bot: bot))
        }
        // The same promise: it is made for the saved choice as read now, and the starter checks that one.
        counter = found.counter
        mode = .asking
        show(.preparing(stopping: start != .stopped))
        let consent = port.snapshot()?.adoption?.hostedConsent == true
        let ask = { [weak self] in
            guard let self, !self.closed, self.mode == .asking else { return }
            self.port.starter(.beginTelegram(instance: self.instance, intentCounter: self.counter)) { [weak self, ledger = self.port.ledger] reply in
                let id = reply?.code == "recorded" ? reply?.snapshot?.pending.flatMap { $0.kind == "telegram" ? $0.id : nil } : nil
                // Closed, or no longer asking (Back): the operation this reply names is withdrawn.
                guard let self, !self.closed, self.mode == .asking else {
                    if let id { ledger.withdrawStart(id) }
                    return
                }
                guard let reply else { return self.fail("no_answer") }
                // What the intro promised is not what the starter finds (another saved choice, another Briglia): the
                // intro again, for what is there now. Nothing was recorded.
                if id == nil, reply.code == "refused", reply.refusal == "stale" { return self.introAgain(reply.snapshot ?? self.port.snapshot()) }
                guard let id else { return self.fail(reply.code == "nothing" ? "one_moment" : PairingFlow.refusal(reply)) }
                self.mode = .following(op: id)
                self.tick()
            }
        }
        if consent { return ask() }
        // The intro's confirmation is the consent to running in the background (plan §21.2.1, §21.2.3).
        port.starter(.setConsent) { [weak self] reply in
            guard let self, !self.closed, self.mode == .asking else { return }
            guard reply?.code == "ok" || reply?.code == "recorded" else { return self.fail("could_not_save") }
            ask()
        }
    }

    /// The intro once more, for the install as `s` shows it (the user confirms what it says now).
    private func introAgain(_ s: Snapshot?) {
        guard let found = Self.classify(s) else { return fail("not_known") }
        start = found.start
        instance = found.instance
        counter = found.counter
        mode = .intro
        show(.intro(start, bot: bot))
    }

    /// Every second while the window is open.
    func tick() {
        guard !closed else { return }
        let now = port.now()
        switch mode {
        case .following(let op):
            guard let s = port.snapshot() else { return }
            if let p = s.pending, p.id == op {
                switch p.phase {
                case "session": runSession(op)
                case "starting": mode = .starting(op: op); show(.paired(bot: bot, on: false))
                default: show(.preparing(stopping: true))
                }
            } else if s.outcome?.id == op {
                // The starter ended it before the session: its reason (busy, stale, another owner, …).
                fail(s.outcome?.view ?? "interrupted")
            }
        case .deciding(let op, let byUser, let since, let asked):
            // The window's own view may predate the child's end (and the receipt): only the starter's replies decide.
            // Without a decision in time, the choices, which change nothing by themselves.
            if now - since >= Self.decideWithin {
                mode = .notFinished(op: op)
                return show(notFinishedScreen(port.snapshot()))
            }
            if now - asked >= Self.confirmEvery {
                mode = .deciding(op: op, byUser: byUser, since: since, asked: now)
                ask(op)
            }
        case .notFinished(let op):
            // The choices follow the saved choice while the screen is open. An operation the starter no longer has
            // (records read) has no choices left.
            guard let s = port.snapshot() else { return show(notFinishedScreen(nil)) }
            // The starter's word that came after the deadline: this operation in `starting` (its receipt read), or its
            // start done. Neither is a failure, and no choice is left to make.
            if let p = s.pending, p.id == op, p.phase == "starting" {
                mode = .starting(op: op)
                return show(.paired(bot: bot, on: false))
            }
            if s.pending?.id != op, s.outcome?.id == op, s.outcome?.view == "running" {
                mode = .finished
                return show(.paired(bot: bot, on: true))
            }
            if s.recordsReadable, s.pending?.id != op {
                return fail(s.outcome?.id == op ? (s.outcome?.view ?? "interrupted") : "interrupted")
            }
            show(notFinishedScreen(s))
        case .confirming(let op, let since, let asked):
            if let s = port.snapshot(), confirmed(op, s) { return }
            if now - asked >= Self.confirmEvery {
                mode = .confirming(op: op, since: since, asked: now)
                askToConfirm(op)
            }
        case .starting(let op):
            guard let s = port.snapshot() else { return }
            if let p = s.pending, p.id == op {
                show(.paired(bot: bot, on: false))
            } else if s.outcome?.id == op {
                if s.outcome?.view == "running" { mode = .finished; show(.paired(bot: bot, on: true)) }
                else { fail("paired_not_started") }
            }
        default:
            break
        }
    }

    /// The starter's word on a receipt the session reported: this operation in `starting` (the receipt read), or its
    /// start done (`running`). Nothing else says the pairing was made.
    @discardableResult
    private func confirmed(_ op: String, _ s: Snapshot) -> Bool {
        if let p = s.pending, p.id == op, p.phase == "starting" {
            mode = .starting(op: op)
            show(.paired(bot: bot, on: false))
            return true
        }
        if s.pending?.id != op, s.outcome?.id == op {
            // Its start done: the receipt was read. Any other end may have come before the starter read the receipt
            // (a newer saved choice, say): whether Telegram is paired is not known here.
            if s.outcome?.view == "running" { mode = .finished; show(.paired(bot: bot, on: true)) }
            else { fail("not_confirmed") }
            return true
        }
        return false
    }

    private func askToConfirm(_ op: String) {
        port.starter(.sessionEnded(id: op)) { [weak self] reply in
            guard let self, !self.closed, case .confirming(let current, _, _) = self.mode, current == op, let s = reply?.snapshot else { return }
            self.confirmed(op, s)
        }
    }

    /// A session for `op`: a new child, and the token step.
    private func runSession(_ op: String) {
        sessionNumber += 1
        let number = sessionNumber
        let after = AfterClose()
        afterClose = after
        let ledger = port.ledger
        let started = port.session({ [weak self] message in
            guard let self, self.sessionNumber == number, !self.closed else { return }
            self.received(message, op)
        }, { [weak self] _ in
            // The window closed while this session ran: the decision on its operation is the ledger's now.
            if let decide = after.decide { return ledger.decideTelegram(decide) }
            guard let self, !self.closed, self.sessionNumber == number else { return }
            self.childEnded(op)
        })
        guard let started else { return fail("no_session") }
        child = started
        mode = .session(op: op)
        show(.token(checking: false, problem: nil))
    }

    private func received(_ message: TelegramPairMessage, _ op: String) {
        guard case .session(let current) = mode, current == op else { return }
        switch message {
        case .bot(let name):
            // The accepted bot's own name, also when it has none (never the bot this one replaces).
            bot = name
            // The lease is held now: the wait for the first message begins at once.
            guard child?.send(["op": "wait"]) == true else { return }
            show(.waiting(bot: bot, timedOut: false))
        case .refused(let code, _):
            switch screen {
            case .token: show(.token(checking: false, problem: code))
            default: show(.failed(code))
            }
        case .timeout:
            show(.waiting(bot: bot, timedOut: true))
        case .candidate(let name, _):
            show(.candidate(bot: bot, name: name))
        case .paired:
            // The session says it saved; the starter's reading of the receipt says it is paired.
            let now = port.now()
            mode = .confirming(op: op, since: now, asked: now)
            show(.saving)
            askToConfirm(op)
        case .cancelled, .other:
            break
        }
    }

    /// The child ended.
    private func childEnded(_ op: String) {
        child = nil
        switch mode {
        case .session(let current) where current == op:
            // It ended by itself (it failed, or it was killed): the starter's word, then the three choices.
            mode = .deciding(op: op, byUser: false, since: port.now(), asked: port.now())
            ask(op)
        case .ending(let current, let next) where current == op:
            switch next {
            case .retry:
                runSession(op)
            case .decide:
                mode = .deciding(op: op, byUser: true, since: port.now(), asked: port.now())
                ask(op)
            }
        default:
            break                       // confirming: the starter's reading of the receipt decides
        }
    }

    /// Ends the session's child at the user's word (Back, Try again). What follows waits for its end: a save already
    /// past its last cancel shows its receipt by then.
    private func endChild(_ op: String, then next: AfterEnd) {
        mode = .ending(op: op, then: next)
        show(.preparing(stopping: false))
        child?.endSession()
    }

    private func ask(_ op: String) {
        port.starter(.sessionEnded(id: op)) { [weak self] reply in
            guard let self, !self.closed else { return }
            // Only an answered request read the receipt afresh: a refusal (shutting down, say) carries an older view.
            if case .deciding(let current, let byUser, _, _) = self.mode, current == op, reply?.code == "ok", let s = reply?.snapshot {
                self.decided(op, byUser: byUser, s)
            }
        }
    }

    /// What the starter made of a session that ended without `paired`: the receipt won (it starts), the operation is
    /// still in `session` with the facts known (no receipt), or it is gone.
    private func decided(_ op: String, byUser: Bool, _ s: Snapshot) {
        guard case .deciding = mode else { return }
        // Records that could not be read say nothing of the operation (a missing one is not a gone one): asked again.
        guard s.recordsReadable else { return }
        if let p = s.pending, p.id == op {
            switch p.phase {
            case "starting":
                mode = .starting(op: op)
                show(.paired(bot: bot, on: false))
            case "session" where s.view == "telegram_session":
                // No receipt, and the facts were read. At the user's word, an install that was off, or whose saved choice
                // is On, gives the operation up (off stays off; On starts again). A Briglia stopped in Terminal, or a
                // session that ended by itself, keeps it, with the three choices.
                if byUser, start != .terminal {
                    mode = .finished
                    port.ledger.withdrawStart(op)
                    backToChoice?()
                } else {
                    mode = .notFinished(op: op)
                    show(notFinishedScreen(s))
                }
            default:
                break                   // the facts could not be read: asked again (`tick`), until the deadline
            }
        } else if s.outcome?.id == op, s.outcome?.view == "running" {
            // The receipt was read and the start is done (the session's last line was lost).
            mode = .finished
            show(.paired(bot: bot, on: true))
        } else {
            fail(s.outcome?.id == op ? (s.outcome?.view ?? "interrupted") : "interrupted")
        }
    }

    /// Back in the Telegram steps.
    func back() {
        switch mode {
        case .intro, .finished:
            break
        case .asking:
            // Nothing is asked from here: a consent's reply begins nothing, and an operation whose reply comes later is
            // withdrawn.
            mode = .finished
            backToChoice?()
        case .session(let op):
            endChild(op, then: .decide)
        case .following(let op):
            // The hand-over is withdrawn (the starter cancels what it asked of Briglia, or finds it done).
            mode = .finished
            port.ledger.withdrawStart(op)
            backToChoice?()
        default:
            break
        }
    }

    /// The window was closed: a session still running ends as at Back, and the decision on its operation waits for its
    /// child's end, in the ledger. An operation is given up only when Briglia was off or its saved choice is On; a
    /// Briglia stopped in Terminal leaves it stored, with its three choices.
    func close() {
        guard !closed else { return }
        closed = true
        let giveUp = start != .terminal
        switch mode {
        case .following(let op):
            port.ledger.withdrawStart(op)
        case .session(let op), .ending(let op, _):
            if giveUp { afterClose.decide = op }
            child?.endSession()
        case .deciding(let op, _, _, _):
            if giveUp { port.ledger.decideTelegram(op) }
        default:
            break
        }
        child = nil
        mode = .finished
    }
}

/// The words for the Telegram steps' problems, each with what to do.
enum TelegramWords {
    static func problem(_ code: String, l: L) -> String {
        switch code {
        case "invalid_token":
            return l("That does not look like a bot token. It looks like 123456789:AA… Copy it again from BotFather.",
                     "Non sembra un token di un bot. Ha questa forma: 123456789:AA… Copialo di nuovo da BotFather.")
        case "token_refused":
            return l("Telegram did not accept this token. Copy it again from BotFather.",
                     "Telegram non ha accettato questo token. Copialo di nuovo da BotFather.")
        case "running":
            return l("{name} is still stopping. Try again in a moment.", "{name} si sta ancora fermando. Riprova tra un momento.")
        case "storage":
            return l("{name} could not prepare its settings folder. Nothing was changed. Try again.",
                     "{name} non è riuscito a preparare la cartella delle impostazioni. Non è cambiato nulla. Riprova.")
        case "no_session":
            return l("The pairing could not be started. Try again.", "Non è stato possibile avviare l'abbinamento. Riprova.")
        case "scan_failed":
            return l("Telegram could not be reached to look for your message. Check the internet connection, then try again.",
                     "Non è stato possibile raggiungere Telegram per cercare il tuo messaggio. Controlla la connessione a internet, poi riprova.")
        case "chat_refused":
            return l("Telegram did not let the bot write to this chat. Send it another message, then try again.",
                     "Telegram non permette al bot di scrivere in questa chat. Mandagli un altro messaggio, poi riprova.")
        case "not_confirmed":
            return l("{name} could not confirm the pairing. Briglia's window shows whether Telegram is paired.",
                     "{name} non ha potuto confermare l'abbinamento. La finestra di Briglia mostra se Telegram è abbinato.")
        case "paired_not_started":
            return l("Telegram is paired, but {name} did not start. Turn it on from Briglia's window.",
                     "Telegram è abbinato, ma {name} non si è avviato. Accendilo dalla finestra di Briglia.")
        default:
            return PairingWords.failure(code, l: l)
        }
    }
}
