import XCTest
@testable import BrigliaUI
@testable import HostKit

/// The Telegram path of the pairing window (plan §7.6 6b, §21.2.1; Beta A design §4.6, §7.2 `telegram`) against a made-up
/// starter and a made-up session. Nothing here starts a process, reaches a socket or opens a link.
@MainActor
final class TelegramFlowTests: XCTestCase {
    final class Session: TelegramSession {
        var sent: [[String: Any]] = []
        var ended = false
        var deliver: (@MainActor (TelegramPairMessage) -> Void)?
        var finish: (@MainActor (Int32?) -> Void)?
        func send(_ object: [String: Any]) -> Bool {
            guard !ended else { return false }
            sent.append(object)
            return true
        }
        func endSession() { ended = true }
        var ops: [String] { sent.compactMap { $0["op"] as? String } }
    }

    final class World {
        var snapshot: Snapshot?
        var now = 2_000_000
        var sent: [HostRequest] = []
        var reply: (HostRequest) -> HostReply? = { _ in HostReply(code: "ok") }
        var sessions: [Session] = []
        var opened: [URL] = []
        var ledger: PairingLedger?
        var session: Session? { sessions.last }
        /// `beginTelegram`'s reply held for later (to close the window before it comes).
        var holdBegin = false
        var heldBegin: ((HostReply?) -> Void)?
        /// `setConsent`'s reply held for later (Back while it is on its way).
        var holdConsent = false
        var heldConsent: ((HostReply?) -> Void)?
        /// The window's `sessionEnded` replies held for later (the window's own view meanwhile).
        var holdSessionEnded = false
        var heldSessionEnded: [(HostReply?) -> Void] = []
    }

    func flow(_ w: World) -> PairingFlow {
        let ledger = PairingLedger(port: .init(
            starter: { r, then in w.sent.append(r); then(w.reply(r)) },
            phone: { _, _, then in then(nil) },
            phoneNow: { _, _ in nil },
            now: { w.now }))
        w.ledger = ledger
        return PairingFlow(port: .init(
            starter: { r, then in
                w.sent.append(r)
                if case .beginTelegram = r, w.holdBegin { w.heldBegin = then; return }
                if case .setConsent = r, w.holdConsent { w.heldConsent = then; return }
                if case .sessionEnded = r, w.holdSessionEnded { w.heldSessionEnded.append(then); return }
                then(w.reply(r))
            },
            phone: { _, _, then in then(nil) },
            snapshot: { w.snapshot },
            now: { w.now },
            ledger: ledger,
            session: { deliver, ended in
                let s = Session()
                s.deliver = deliver
                s.finish = ended
                w.sessions.append(s)
                return s
            },
            open: { w.opened.append($0) }))
    }

    /// Nothing runs, no Telegram is paired yet; the consent is given.
    func off(consent: Bool = true, counter: Int = 7) -> Snapshot {
        Screenshots.snap(view: "off", desired: "stopped") {
            $0.adoption?.hostedConsent = consent
            $0.stored = Screenshots.stored(telegram: false)
            $0.intentCounter = counter
        }
    }
    /// The starter shows the Telegram operation in `phase`.
    func withOp(_ s: Snapshot, _ id: String, _ phase: String, view: String = "telegram_session", targetOwned: Bool? = nil) -> Snapshot {
        var s = s
        s.view = view
        s.pending = .init(id: id, kind: "telegram", phase: phase, targetOwned: targetOwned)
        return s
    }
    func recorded(_ id: String, _ phase: String) -> HostReply {
        HostReply(code: "recorded", snapshot: withOp(off(), id, phase))
    }

    // MARK: the whole path on an install that is off

    func testOffInstallFromTheIntroToTheReceiptAndTheStart() {
        let w = World()
        w.snapshot = off(consent: false)
        w.reply = { r in
            switch r {
            case .setConsent: return HostReply(code: "ok")
            case .beginTelegram: return self.recorded("t1", "session")
            default: return HostReply(code: "ok")
            }
        }
        let f = flow(w)
        f.handle(.telegram)
        XCTAssertEqual(f.screen, .telegram(.intro(.stopped, bot: nil)))
        XCTAssertTrue(w.sent.isEmpty, "nothing is asked before the intro is confirmed")
        f.handle(.tg(.begin))
        XCTAssertEqual(Array(w.sent.prefix(2)), [.setConsent, .beginTelegram(instance: nil, intentCounter: 7)],
                       "the consent first, then the operation, under the saved choice the intro was made from")
        w.snapshot = withOp(off(), "t1", "session")
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.token(checking: false, problem: nil)))
        guard let session = w.session else { return XCTFail("no session") }
        // The token goes to the session's input, with this operation's id.
        f.submitTelegramToken("123456:SECRET")
        XCTAssertEqual(session.sent.first?["op"] as? String, "token")
        XCTAssertEqual(session.sent.first?["operation"] as? String, "t1")
        XCTAssertEqual(session.sent.first?["token"] as? String, "123456:SECRET")
        XCTAssertEqual(f.screen, .telegram(.token(checking: true, problem: nil)))
        session.deliver?(.bot("@bree_bot"))
        XCTAssertEqual(session.ops.last, "wait", "the wait for the first message begins at once")
        XCTAssertEqual(f.screen, .telegram(.waiting(bot: "@bree_bot", timedOut: false)))
        f.handle(.tg(.openBot))
        XCTAssertEqual(w.opened.last?.absoluteString, "https://t.me/bree_bot")
        session.deliver?(.timeout)
        XCTAssertEqual(f.screen, .telegram(.waiting(bot: "@bree_bot", timedOut: true)))
        f.handle(.tg(.keepWaiting))
        XCTAssertEqual(session.ops.last, "wait")
        session.deliver?(.candidate(name: "Someone", chat: "11"))
        f.handle(.tg(.notMe))
        XCTAssertEqual(session.ops.last, "wait", "not this one: the CLI looks for another")
        session.deliver?(.candidate(name: "Matteo", chat: "42"))
        XCTAssertEqual(f.screen, .telegram(.candidate(bot: "@bree_bot", name: "Matteo")))
        f.handle(.tg(.thisIsMe))
        XCTAssertEqual(session.ops.last, "confirm")
        XCTAssertEqual(f.screen, .telegram(.saving))
        session.deliver?(.paired)
        XCTAssertEqual(f.screen, .telegram(.saving), "the session's word is not the starter's")
        XCTAssertEqual(w.sent.last, .sessionEnded(id: "t1"), "the starter reads the receipt at once")
        session.finish?(0)
        w.now += 1
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.saving), "still in `session` in the starter's view: not paired yet")
        // The starter moves the operation to `starting` (the receipt read), then the start completes.
        w.snapshot = withOp(off(), "t1", "starting", view: "starting")
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.paired(bot: "@bree_bot", on: false)))
        w.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true) { $0.outcome = .init(id: "t1", kind: "telegram", view: "running", at: 0) }
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.paired(bot: "@bree_bot", on: true)))
    }

    func testATokenWithoutItsShapeIsNotSentAndARefusalIsWorded() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in if case .beginTelegram = r { return self.recorded("t1", "session") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        w.snapshot = withOp(off(), "t1", "session")
        f.tick()
        guard let session = w.session else { return XCTFail("no session") }
        f.submitTelegramToken("   not a token  ")
        XCTAssertTrue(session.sent.isEmpty)
        XCTAssertEqual(f.screen, .telegram(.token(checking: false, problem: "invalid_token")))
        f.submitTelegramToken("123:abc")
        session.deliver?(.refused(code: "token_refused", message: "Unauthorized"))
        XCTAssertEqual(f.screen, .telegram(.token(checking: false, problem: "token_refused")))
        let l = L(.en, name: "Bree")
        for code in ["invalid_token", "token_refused", "running", "storage", "no_session", "scan_failed", "chat_refused",
                     "paired_not_started", "busy_ask", "something else"] {
            XCTAssertFalse(TelegramWords.problem(code, l: l).isEmpty)
        }
    }

    // MARK: Briglia in Terminal, and the app's own

    func testABrigliaInTerminalIsHandedOverThenTheSessionRuns() {
        let w = World()
        w.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(kind: "terminal_chat"), own: false)
        w.reply = { r in
            if case .beginTelegram = r {
                return HostReply(code: "recorded", snapshot: self.withOp(w.snapshot!, "t2", "handover", view: "handing_over", targetOwned: false))
            }
            return HostReply(code: "ok")
        }
        let f = flow(w)
        f.handle(.telegram)
        guard case .telegram(.intro(.terminal, _)) = f.screen else { return XCTFail("intro: \(f.screen)") }
        f.handle(.tg(.begin))
        guard case .beginTelegram(let instance, _)? = w.sent.first(where: { if case .beginTelegram = $0 { return true }; return false }) else {
            return XCTFail("no beginTelegram")
        }
        XCTAssertEqual(instance, w.snapshot?.owner?.instanceID, "bound to the Briglia the window saw")
        XCTAssertEqual(f.screen, .telegram(.preparing(stopping: true)))
        XCTAssertTrue(w.sessions.isEmpty, "no session while Briglia runs")
        // The starter shows the operation handing over (Briglia still stopping): still no session.
        w.snapshot = withOp(w.snapshot!, "t2", "handover", view: "handing_over", targetOwned: false)
        f.tick()
        XCTAssertTrue(w.sessions.isEmpty, "no session before the starter's `session`")
        XCTAssertEqual(f.screen, .telegram(.preparing(stopping: true)))
        w.snapshot = withOp(off(), "t2", "session", targetOwned: false)
        f.tick()
        XCTAssertEqual(w.sessions.count, 1)
        XCTAssertEqual(f.screen, .telegram(.token(checking: false, problem: nil)))
    }

    /// Back in the session, after Briglia was stopped in Terminal: no receipt, so the three choices.
    func testBackAfterAStopInTerminalOffersTheThreeChoices() {
        let w = World()
        w.snapshot = withOp(off(), "t2", "session", targetOwned: false)
        w.reply = { r in if case .sessionEnded = r { return HostReply(code: "ok", snapshot: w.snapshot) }; return HostReply(code: "ok") }
        let f = flow(w)
        f.resumeStored()
        XCTAssertEqual(f.screen, .telegram(.notFinished(startsAgain: false, terminal: true)), "a stored operation is taken up where it is")
        f.handle(.tg(.continuePairing))
        XCTAssertEqual(f.screen, .telegram(.token(checking: false, problem: nil)))
        f.handle(.back)
        XCTAssertTrue(w.session?.ended == true, "the session's input is closed")
        XCTAssertFalse(w.sent.contains(.sessionEnded(id: "t2")), "nothing is decided before the child has ended")
        w.session?.finish?(0)
        XCTAssertEqual(f.screen, .telegram(.notFinished(startsAgain: false, terminal: true)))
        XCTAssertFalse(w.sent.contains(.cancel(id: "t2")), "kept: the choice is the user's")
        f.handle(.tg(.leave))
        XCTAssertTrue(w.sent.contains(.cancel(id: "t2")), "Leave it off gives the operation up")
    }

    /// Back in the session on an install that was off: no receipt, so the operation is given up and the window returns to
    /// its choice.
    func testBackOnAnOffInstallGivesTheOperationUp() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in
            switch r {
            case .beginTelegram: return self.recorded("t1", "session")
            case .sessionEnded: return HostReply(code: "ok", snapshot: w.snapshot)
            default: return HostReply(code: "ok")
            }
        }
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        w.snapshot = withOp(off(), "t1", "session")
        f.tick()
        f.handle(.back)
        w.session?.finish?(0)
        XCTAssertTrue(w.sent.contains(.cancel(id: "t1")))
        XCTAssertEqual(f.screen, .choose)
    }

    /// The receipt won the race: Back while the save was being made, and the starter has the receipt.
    func testTheReceiptWinsOverABackThatCameDuringTheSave() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in
            switch r {
            case .beginTelegram: return self.recorded("t1", "session")
            case .sessionEnded: return HostReply(code: "ok", snapshot: self.withOp(self.off(), "t1", "starting", view: "starting"))
            default: return HostReply(code: "ok")
            }
        }
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        w.snapshot = withOp(off(), "t1", "session")
        f.tick()
        w.session?.deliver?(.bot("@b"))
        w.session?.deliver?(.candidate(name: "Matteo", chat: "42"))
        f.handle(.tg(.thisIsMe))
        f.handle(.back)
        w.session?.finish?(0)
        XCTAssertEqual(f.screen, .telegram(.paired(bot: "@b", on: false)))
        XCTAssertFalse(w.sent.contains(.cancel(id: "t1")), "a pairing that was saved is not given up")
    }

    /// A session that ends by itself (its child failed): the three choices, also on an install that was off.
    func testASessionThatEndsByItselfOffersTheThreeChoices() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in
            switch r {
            case .beginTelegram: return self.recorded("t1", "session")
            case .sessionEnded: return HostReply(code: "ok", snapshot: w.snapshot)
            default: return HostReply(code: "ok")
            }
        }
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        w.snapshot = withOp(off(), "t1", "session")
        f.tick()
        w.session?.finish?(1)
        XCTAssertEqual(f.screen, .telegram(.notFinished(startsAgain: false, terminal: false)))
        XCTAssertFalse(w.sent.contains(.cancel(id: "t1")))
    }

    func testFactsThatCannotBeReadAreAskedAgainForAWhile() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in
            switch r {
            case .beginTelegram: return self.recorded("t1", "session")
            case .sessionEnded: return HostReply(code: "ok", snapshot: self.withOp(self.off(), "t1", "session", view: "not_known"))
            default: return HostReply(code: "ok")
            }
        }
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        w.snapshot = withOp(off(), "t1", "session")
        f.tick()
        f.handle(.back)
        w.session?.finish?(0)
        XCTAssertEqual(f.screen, .telegram(.preparing(stopping: false)), "not decided on facts that could not be read")
        XCTAssertFalse(w.sent.contains(.cancel(id: "t1")))
        w.snapshot = withOp(off(), "t1", "session", view: "not_known")
        w.now += TelegramFlow.decideWithin
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.notFinished(startsAgain: false, terminal: false)), "then the choices, which change nothing by themselves")
    }

    // MARK: closing, and the choices

    func testClosingTheWindowEndsTheSessionAndGivesUpOnlyWhatIsNotTerminals() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in
            switch r {
            case .beginTelegram: return self.recorded("t1", "session")
            case .sessionEnded: return HostReply(code: "ok", snapshot: w.snapshot)
            default: return HostReply(code: "ok")
            }
        }
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        w.snapshot = withOp(off(), "t1", "session")
        f.tick()
        f.close()
        XCTAssertTrue(w.session?.ended == true)
        XCTAssertFalse(w.sent.contains(.cancel(id: "t1")), "nothing is given up before the child has ended")
        w.session?.finish?(0)
        XCTAssertTrue(w.sent.contains(.sessionEnded(id: "t1")), "the receipt is read afresh first")
        XCTAssertTrue(w.sent.contains(.cancel(id: "t1")), "off stays off: the operation is given up")
        // Stopped in Terminal: kept, with its three choices for the next time.
        let v = World()
        v.snapshot = withOp(off(), "t2", "session", targetOwned: false)
        let g = flow(v)
        v.reply = { r in if case .sessionEnded = r { return HostReply(code: "ok", snapshot: v.snapshot) }; return HostReply(code: "ok") }
        g.resumeStored()
        g.handle(.tg(.continuePairing))
        g.close()
        XCTAssertTrue(v.session?.ended == true)
        v.session?.finish?(0)
        XCTAssertFalse(v.sent.contains(.sessionEnded(id: "t2")), "nothing is decided for it once its child has ended")
        XCTAssertFalse(v.sent.contains(.cancel(id: "t2")))
        v.ledger?.tick()
        XCTAssertFalse(v.sent.contains(.cancel(id: "t2")))
    }

    /// The window closes before `beginTelegram`'s reply comes: the operation it names is withdrawn all the same.
    func testALateOperationAfterTheWindowClosedIsWithdrawn() {
        let w = World()
        w.snapshot = off()
        w.holdBegin = true
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        f.close()
        w.heldBegin?(recorded("late", "session"))
        XCTAssertTrue(w.sent.contains(.cancel(id: "late")))
        XCTAssertTrue(w.sessions.isEmpty, "no session for a window that closed")
    }

    func testPairAnIPhoneInsteadFollowsTheStartThatReplacedTheOperation() {
        let w = World()
        w.snapshot = withOp(off(), "t2", "session", targetOwned: false)
        w.reply = { r in
            if case .pairInstead = r {
                return HostReply(code: "recorded", snapshot: Screenshots.snap(view: "pairing", desired: "stopped") {
                    $0.pending = .init(id: "p9", kind: "pairing", phase: "launching")
                })
            }
            return HostReply(code: "ok")
        }
        let f = flow(w)
        f.resumeStored()
        f.handle(.tg(.pairIPhoneInstead))
        XCTAssertTrue(w.sent.contains(.pairInstead(id: "t2")))
        XCTAssertEqual(w.sent.last, .pairingAlive(id: "p9"), "the new start, acknowledged at once by the iPhone path")
        XCTAssertEqual(f.screen, .iphoneStarting)
    }

    func testANewTelegramPathReplacesAFailedOneAndBackLeavesTheIntro() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in if case .beginTelegram = r { return HostReply(code: "refused", refusal: "busy_ask") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        XCTAssertEqual(f.screen, .telegram(.failed("busy_ask")))
        f.handle(.tg(.tryAgain))
        XCTAssertEqual(f.screen, .telegram(.intro(.stopped, bot: nil)), "begun afresh")
        f.handle(.back)
        XCTAssertEqual(f.screen, .choose)
    }

    // MARK: the model and the main window

    func testTheModelHandsTheTokenOverOnceAndClearsItWithTheWindow() {
        var sessions: [Session] = []
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-telegram-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let m = AppModel(outside: AppOutside(send: { r, reply in
            if case .beginTelegram = r { return reply(self.recorded("t1", "session")) }
            reply(HostReply(code: "ok"))
        }, cli: { _, _, _ in }, background: { .enabled }, heldByBriglia: { _ in nil }, power: { _ in }, onboardingFile: file,
           workspace: { _ in false }, telegram: { deliver, ended in
            let s = Session(); s.deliver = deliver; s.finish = ended; sessions.append(s); return s
        }))
        m.take(off())
        m.pairingOpened()
        m.pairing(.telegram)
        m.pairing(.tg(.begin))
        m.take(withOp(off(), "t1", "session"))
        m.poll()
        XCTAssertEqual(sessions.count, 1)
        m.telegramToken = "123456:SECRET"
        m.pairing(.tg(.submitToken))
        XCTAssertEqual(m.telegramToken, "", "the token leaves the model as it is sent")
        XCTAssertEqual(sessions.first?.sent.first?["token"] as? String, "123456:SECRET")
        m.telegramToken = "typed again"
        m.pairingClosed()
        XCTAssertEqual(m.telegramToken, "", "and does not outlive the window")
        XCTAssertEqual(m.reached, [])
    }

    func testTheMainWindowSaysWhereAnUnfinishedTelegramPairingIs() {
        let s = withOp(off(), "t1", "session", targetOwned: false)
        let closed = WindowModel.face(WindowInput(snapshot: s), lang: .en)
        XCTAssertEqual(closed.row, "25")
        XCTAssertEqual(closed.lineAction?.action, .pair, "its choices are in the pairing window")
        let open = WindowModel.face(WindowInput(snapshot: s, pairingWindowOpen: true), lang: .en)
        XCTAssertEqual(open.row, "26")
    }

    // MARK: implementation review round 1

    /// Finding 1: a session that saved and then went (its last line lost) is paired by the starter's word alone: here its
    /// start is already done.
    func testALostLastLineWithTheStartDoneIsPaired() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in
            switch r {
            case .beginTelegram: return self.recorded("t1", "session")
            case .sessionEnded:
                return HostReply(code: "ok", snapshot: Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true) {
                    $0.outcome = .init(id: "t1", kind: "telegram", view: "running", at: 0)
                })
            default: return HostReply(code: "ok")
            }
        }
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        w.snapshot = withOp(off(), "t1", "session")
        f.tick()
        w.session?.deliver?(.bot("@b"))
        w.session?.finish?(0)
        XCTAssertEqual(f.screen, .telegram(.paired(bot: "@b", on: true)))
    }

    /// Finding 1: no other answer says it is paired (an owner that runs, the saved choice On).
    func testOnlyThisOperationsStartSaysTheStartIsDone() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in if case .beginTelegram = r { return self.recorded("t1", "session") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        w.snapshot = withOp(off(), "t1", "session")
        f.tick()
        w.session?.deliver?(.paired)
        w.snapshot = withOp(off(), "t1", "starting", view: "starting")
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.paired(bot: nil, on: false)))
        w.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true) { $0.outcome = .init(id: "another", kind: "start", view: "running", at: 0) }
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.paired(bot: nil, on: false)), "another operation's start is not this one's")
    }

    /// Finding 2: nothing answers, but the saved choice is On (a crash's backoff): the intro does not promise Off.
    func testASavedOnWithNothingAnsweringIsNotPromisedOff() {
        let w = World()
        w.snapshot = Screenshots.snap(view: "starting", desired: "running") { $0.stored = Screenshots.stored(telegram: false) }
        let f = flow(w)
        f.handle(.telegram)
        XCTAssertEqual(f.screen, .telegram(.intro(.hosted, bot: nil)))
    }

    /// Finding 2: a saved choice that cannot be read begins nothing, and a kept operation's third choice waits for it.
    func testAnUnreadableSavedChoiceBeginsNothingAndWithholdsTheThirdChoice() {
        let w = World()
        w.snapshot = Screenshots.snap(view: "not_known", desired: nil) { $0.recordsReadable = false }
        let f = flow(w)
        f.handle(.telegram)
        XCTAssertEqual(f.screen, .telegram(.failed("not_known")))
        XCTAssertTrue(w.sent.isEmpty)
        let v = World()
        v.snapshot = withOp(Screenshots.snap(view: "not_known", desired: nil) { $0.recordsReadable = false }, "t3", "session", view: "not_known", targetOwned: false)
        let g = flow(v)
        g.resumeStored()
        XCTAssertEqual(g.screen, .telegram(.notFinished(startsAgain: nil, terminal: true)))
        g.handle(.tg(.leave))
        XCTAssertFalse(v.sent.contains(.cancel(id: "t3")), "not offered, and not done")
    }

    /// Finding 2: the intro checks again what it promised before it begins: a Briglia started meanwhile shows the intro
    /// for it, and nothing is asked.
    func testTheIntroIsCheckedAgainBeforeItBegins() {
        let w = World()
        w.snapshot = off()
        let f = flow(w)
        f.handle(.telegram)
        XCTAssertEqual(f.screen, .telegram(.intro(.stopped, bot: nil)))
        w.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(telegram: false), own: true)
        f.handle(.tg(.begin))
        XCTAssertEqual(f.screen, .telegram(.intro(.hosted, bot: nil)))
        XCTAssertTrue(w.sent.isEmpty)
    }

    /// Note: Back while the consent is on its way begins nothing.
    func testBackWhileTheConsentIsOnItsWayBeginsNothing() {
        let w = World()
        w.snapshot = off(consent: false)
        w.holdConsent = true
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        XCTAssertEqual(w.sent, [.setConsent])
        f.handle(.back)
        XCTAssertEqual(f.screen, .choose)
        w.heldConsent?(HostReply(code: "ok"))
        XCTAssertEqual(w.sent, [.setConsent], "no operation after Back")
    }

    /// Note: a new bot without a user name does not keep the name of the bot it replaces.
    func testANewBotWithoutANameDoesNotKeepTheOldOne() {
        let w = World()
        w.snapshot = Screenshots.snap(view: "off", desired: "stopped")             // Telegram paired with @bree_bot
        w.reply = { r in if case .beginTelegram = r { return self.recorded("t1", "session") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.telegram)
        XCTAssertEqual(f.screen, .telegram(.intro(.stopped, bot: "@bree_bot")))
        f.handle(.tg(.begin))
        w.snapshot = withOp(off(), "t1", "session")
        f.tick()
        w.session?.deliver?(.bot(nil))
        XCTAssertEqual(f.screen, .telegram(.waiting(bot: nil, timedOut: false)))
        f.handle(.tg(.openBot))
        XCTAssertTrue(w.opened.isEmpty, "no link to the old bot")
    }

    // MARK: implementation review round 2

    /// Finding 1: the session said it saved, and the operation ended before the starter showed it in `starting`: whether
    /// Telegram is paired is not known, and nothing says it is.
    func testAPairedLineWithTheOperationEndedUnreadIsNotCalledPaired() {
        for byReply in [false, true] {
            let w = World()
            w.snapshot = off()
            let gone = Screenshots.snap(view: "off", desired: "running") {
                $0.stored = Screenshots.stored(telegram: false)
                $0.intentCounter = 8
                $0.outcome = .init(id: "t1", kind: "telegram", view: "not_known", at: 0)
            }
            w.reply = { r in
                switch r {
                case .beginTelegram: return self.recorded("t1", "session")
                case .sessionEnded: return HostReply(code: "ok", snapshot: byReply ? gone : w.snapshot)
                default: return HostReply(code: "ok")
                }
            }
            let f = flow(w)
            f.handle(.telegram)
            f.handle(.tg(.begin))
            w.snapshot = withOp(off(), "t1", "session")
            f.tick()
            w.session?.deliver?(.paired)
            if !byReply {
                XCTAssertEqual(f.screen, .telegram(.saving))
                w.snapshot = gone
                f.tick()
            }
            XCTAssertEqual(f.screen, .telegram(.failed("not_confirmed")), "by reply: \(byReply)")
        }
        XCTAssertFalse(TelegramWords.problem("not_confirmed", l: L(.en, name: "Bree")).contains("Nothing was changed"))
    }

    /// Finding 2: the intro's saved choice changed between Continue and the starter (here while the consent was on its
    /// way): the request still names the choice the user confirmed, the starter refuses it, and the intro is shown again
    /// for what is there now. Confirmed again, the operation names the new one.
    func testAChangedSavedChoiceAtTheStarterShowsTheIntroAgain() {
        let w = World()
        w.snapshot = off(consent: false)
        w.holdConsent = true
        let onNow = Screenshots.snap(view: "starting", desired: "running") {
            $0.stored = Screenshots.stored(telegram: false)
            $0.intentCounter = 8
        }
        w.reply = { r in
            // The starter's own check: the saved choice the request names against the one stored.
            if case .beginTelegram(_, let counter) = r {
                return counter == w.snapshot?.intentCounter ? self.recorded("t1", "session") : HostReply(code: "refused", refusal: "stale", snapshot: w.snapshot)
            }
            return HostReply(code: "ok")
        }
        let f = flow(w)
        f.handle(.telegram)
        XCTAssertEqual(f.screen, .telegram(.intro(.stopped, bot: nil)))
        f.handle(.tg(.begin))
        w.snapshot = onNow                                          // turned on elsewhere meanwhile
        w.heldConsent?(HostReply(code: "ok", snapshot: onNow))
        XCTAssertEqual(w.sent.last, .beginTelegram(instance: nil, intentCounter: 7), "the choice the user confirmed")
        XCTAssertEqual(f.screen, .telegram(.intro(.hosted, bot: nil)), "the intro for what is there now")
        XCTAssertTrue(w.sessions.isEmpty)
        w.holdConsent = false
        f.handle(.tg(.begin))
        XCTAssertEqual(w.sent.last, .beginTelegram(instance: nil, intentCounter: 8))
        w.snapshot = withOp(onNow, "t1", "session")
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.token(checking: false, problem: nil)))
    }

    /// Finding 2: the same promise with a newer counter (the saved choice written again, the same) goes ahead under the
    /// newer one.
    func testTheSamePromiseGoesAheadUnderTheSavedChoiceReadAtContinue() {
        let w = World()
        w.snapshot = off()
        let f = flow(w)
        f.handle(.telegram)
        w.snapshot = off(counter: 9)
        f.handle(.tg(.begin))
        XCTAssertEqual(w.sent.last, .beginTelegram(instance: nil, intentCounter: 9))
    }

    /// Note: after Back, only the starter's reply to `sessionEnded` (asked once the child ended) decides; the window's
    /// own view, which may predate the receipt, gives nothing up. A reply that cannot be read is asked again.
    func testBackDecidesOnlyOnTheStartersReplyAfterTheChildEnded() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in if case .beginTelegram = r { return self.recorded("t1", "session") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        w.snapshot = withOp(off(), "t1", "session")
        f.tick()
        w.holdSessionEnded = true
        f.handle(.back)
        w.session?.finish?(0)
        XCTAssertEqual(w.heldSessionEnded.count, 1)
        f.tick()                                                    // its own view: `session`, facts read
        XCTAssertFalse(w.sent.contains(.cancel(id: "t1")), "not on the window's own view")
        var unreadable = withOp(off(), "t1", "session")
        unreadable.recordsReadable = false
        unreadable.pending = nil
        w.heldSessionEnded.removeFirst()(HostReply(code: "ok", snapshot: unreadable))
        XCTAssertFalse(w.sent.contains(.cancel(id: "t1")), "records that cannot be read say nothing")
        XCTAssertEqual(f.screen, .telegram(.preparing(stopping: false)))
        w.now += TelegramFlow.confirmEvery
        f.tick()
        XCTAssertEqual(w.heldSessionEnded.count, 1, "asked again")
        w.heldSessionEnded.removeFirst()(HostReply(code: "ok", snapshot: withOp(off(), "t1", "starting", view: "starting")))
        XCTAssertEqual(f.screen, .telegram(.paired(bot: nil, on: false)), "the receipt the child saved as it ended")
        XCTAssertFalse(w.sent.contains(.cancel(id: "t1")))
    }

    /// Note: the ledger reads records that cannot be read as saying nothing, not as an operation gone; it asks again and
    /// withdraws once the starter shows no receipt.
    func testTheLedgerAsksAgainWhenTheRecordsCannotBeRead() {
        let w = World()
        w.snapshot = off()
        var unreadable = withOp(off(), "t1", "session")
        unreadable.recordsReadable = false
        unreadable.pending = nil
        var answer = unreadable
        w.reply = { r in
            switch r {
            case .beginTelegram: return self.recorded("t1", "session")
            case .sessionEnded: return HostReply(code: "ok", snapshot: answer)
            default: return HostReply(code: "ok")
            }
        }
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        w.snapshot = withOp(off(), "t1", "session")
        f.tick()
        f.close()
        w.session?.finish?(0)
        XCTAssertTrue(w.sent.contains(.sessionEnded(id: "t1")))
        XCTAssertFalse(w.sent.contains(.cancel(id: "t1")))
        XCTAssertNotNil(w.ledger?.telegramDecisions["t1"], "still to be decided")
        answer = withOp(off(), "t1", "session")
        w.now += PairingLedger.retryEvery
        w.ledger?.tick()
        XCTAssertTrue(w.sent.contains(.cancel(id: "t1")), "no receipt, the facts read: given up")
    }

    /// Note: the unfinished screen follows the saved choice while it is open, and its third choice is looked at again as
    /// it is pressed.
    func testTheUnfinishedScreenFollowsTheSavedChoice() {
        let w = World()
        var unreadable = withOp(off(), "t2", "session", targetOwned: false)
        unreadable.recordsReadable = false
        w.snapshot = unreadable
        let f = flow(w)
        var finished = 0
        f.finished = { finished += 1 }
        f.resumeStored()
        XCTAssertEqual(f.screen, .telegram(.notFinished(startsAgain: nil, terminal: true)))
        w.snapshot = withOp(off(), "t2", "session", targetOwned: false)
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.notFinished(startsAgain: false, terminal: true)), "the third choice once it can be read")
        w.snapshot = nil
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.notFinished(startsAgain: nil, terminal: true)), "no view: hidden again at once")
        w.snapshot = withOp(off(), "t2", "session", targetOwned: false)
        f.tick()
        // Turned on elsewhere: Leave it off is now Start it again, shown before anything is done.
        var on = withOp(off(), "t2", "session", targetOwned: false)
        on.desired = "running"
        w.snapshot = on
        f.handle(.tg(.leave))
        XCTAssertFalse(w.sent.contains(.cancel(id: "t2")), "not what the button said")
        XCTAssertEqual(f.screen, .telegram(.notFinished(startsAgain: true, terminal: true)))
        XCTAssertEqual(finished, 0, "the window stays open on the new label")
        f.handle(.tg(.leave))
        XCTAssertTrue(w.sent.contains(.cancel(id: "t2")))
        XCTAssertEqual(finished, 1, "taken: the window closes")
    }

    /// Note: an operation the starter no longer has leaves the unfinished screen with no choices on it.
    func testAnOperationGoneFromTheStarterEndsTheUnfinishedScreen() {
        let w = World()
        w.snapshot = withOp(off(), "t2", "session", targetOwned: false)
        let f = flow(w)
        f.resumeStored()
        w.snapshot = off()
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.failed("interrupted")))
        XCTAssertFalse(w.sent.contains(.cancel(id: "t2")))
    }

    // MARK: implementation review round 3 (notes)

    /// Note 2: a refused `sessionEnded` (the starter shutting down, say) carries an older view; it decides nothing, for
    /// the window after Back and for the ledger after Close. The answered one then decides.
    func testARefusedSessionEndedReplyDecidesNothing() {
        for closeInstead in [false, true] {
            let w = World()
            w.snapshot = off()
            var answered = false
            w.reply = { r in
                switch r {
                case .beginTelegram: return self.recorded("t1", "session")
                case .sessionEnded:
                    return answered ? HostReply(code: "ok", snapshot: self.withOp(self.off(), "t1", "starting", view: "starting"))
                                    : HostReply(code: "refused", refusal: "shutting_down", snapshot: self.withOp(self.off(), "t1", "session"))
                default: return HostReply(code: "ok")
                }
            }
            let f = flow(w)
            f.handle(.telegram)
            f.handle(.tg(.begin))
            w.snapshot = withOp(off(), "t1", "session")
            f.tick()
            if closeInstead { f.close() } else { f.handle(.back) }
            w.session?.finish?(0)
            XCTAssertTrue(w.sent.contains(.sessionEnded(id: "t1")))
            XCTAssertFalse(w.sent.contains(.cancel(id: "t1")), "close: \(closeInstead)")
            answered = true
            w.now += max(TelegramFlow.confirmEvery, PairingLedger.retryEvery)
            if closeInstead { w.ledger?.tick() } else { f.tick() }
            XCTAssertFalse(w.sent.contains(.cancel(id: "t1")), "the receipt saved during the exit wins (close: \(closeInstead))")
            if !closeInstead { XCTAssertEqual(f.screen, .telegram(.paired(bot: nil, on: false))) }
            else { XCTAssertNil(w.ledger?.telegramDecisions["t1"], "decided: in `starting`") }
        }
    }

    /// Note 4: the starter's word after the deciding deadline (this operation in `starting`, then its start done) is
    /// shown as the pairing it is, not as a failure.
    func testTheStartersWordAfterTheDeadlineIsShownAsSuccess() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in
            switch r {
            case .beginTelegram: return self.recorded("t1", "session")
            case .sessionEnded: return HostReply(code: "ok", snapshot: self.withOp(self.off(), "t1", "session", view: "not_known"))
            default: return HostReply(code: "ok")
            }
        }
        let f = flow(w)
        f.handle(.telegram)
        f.handle(.tg(.begin))
        w.snapshot = withOp(off(), "t1", "session")
        f.tick()
        f.handle(.back)
        w.session?.finish?(0)
        w.now += TelegramFlow.decideWithin
        w.snapshot = withOp(off(), "t1", "session", view: "not_known")
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.notFinished(startsAgain: false, terminal: false)))
        w.snapshot = withOp(off(), "t1", "starting", view: "starting")
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.paired(bot: nil, on: false)))
        w.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true) { $0.outcome = .init(id: "t1", kind: "telegram", view: "running", at: 0) }
        f.tick()
        XCTAssertEqual(f.screen, .telegram(.paired(bot: nil, on: true)))
        // Its start done straight from the choices (no `starting` seen) is the same.
        let v = World()
        v.snapshot = withOp(off(), "t2", "session", targetOwned: false)
        let g = flow(v)
        g.resumeStored()
        v.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true) { $0.outcome = .init(id: "t2", kind: "telegram", view: "running", at: 0) }
        g.tick()
        XCTAssertEqual(g.screen, .telegram(.paired(bot: nil, on: true)))
        XCTAssertFalse(v.sent.contains(.cancel(id: "t2")))
    }

    /// Note 1, in the model: the window closes after the third choice only when the flow took it; a label that changed
    /// under the press keeps the window open on the new one.
    func testTheWindowClosesAfterTheThirdChoiceOnlyWhenItWasTaken() {
        var sent: [HostRequest] = []
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-telegram-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let m = AppModel(outside: AppOutside(send: { r, reply in sent.append(r); reply(HostReply(code: "ok")) },
                                             cli: { _, _, _ in }, background: { .enabled }, heldByBriglia: { _ in nil }, power: { _ in },
                                             onboardingFile: file, workspace: { _ in false }, telegram: { _, _ in nil }))
        m.take(withOp(off(), "t2", "session", targetOwned: false))
        m.pairingOpened()
        XCTAssertEqual(m.pairingScreen, .telegram(.notFinished(startsAgain: false, terminal: true)))
        var on = withOp(off(), "t2", "session", targetOwned: false)
        on.desired = "running"
        m.take(on)
        m.pairing(.tg(.leave))
        XCTAssertFalse(m.pairingDismissWanted, "not what the button said: the window stays")
        XCTAssertEqual(m.pairingScreen, .telegram(.notFinished(startsAgain: true, terminal: true)))
        XCTAssertFalse(sent.contains(.cancel(id: "t2")))
        m.pairing(.tg(.leave))
        XCTAssertTrue(m.pairingDismissWanted)
        XCTAssertTrue(sent.contains(.cancel(id: "t2")))
        m.pairingClosed()
        XCTAssertFalse(m.pairingDismissWanted)
        XCTAssertEqual(m.reached, [])
    }
}
