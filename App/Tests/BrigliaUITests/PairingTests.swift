import XCTest
@testable import BrigliaUI
@testable import HostKit

/// The pairing window's work (Beta B design §6.1 items 4 and 5, §6.2) against a made-up starter and a made-up Briglia
/// socket. Nothing here reaches the real starter, a real socket or the pasteboard.
@MainActor
final class PairingTests: XCTestCase {
    /// The made-up world: what the starter shows, its replies, and what the running Briglia answers to `phone` requests.
    final class World {
        var snapshot: Snapshot?
        var now = 1_000_000
        var sent: [HostRequest] = []
        /// The starter's reply to each request (nil: no reply at all); `hold` keeps `beginPairing`'s for later.
        var reply: (HostRequest) -> HostReply? = { _ in HostReply(code: "ok") }
        var holdBegin = false
        var holdConsent = false
        var heldConsents: [(HostReply?) -> Void] = []
        /// Every `beginPairing` reply held, in the order they were asked.
        var heldBegins: [(HostReply?) -> Void] = []
        var heldBegin: ((HostReply?) -> Void)? { heldBegins.last }
        /// The running Briglia: its phones, its open code, and every `phone` request it was asked, in order.
        var phones: [(id: String, name: String)] = [("old", "Old iPhone")]
        var listKnown = true
        var open = false
        var serial = 0
        var asked: [String] = []
        /// The socket of each `phone` request, in order.
        var askedSockets: [URL] = []
        var cancelled: [Int] = []
        var answers = true
        /// `pair_cancel` answered (false: no answer at all, as from a socket that failed).
        var cancelAnswers = true
        /// `pair` answers held, in the order they were asked (to close the window while a code is being made).
        var holdPair = false
        var heldPairs: [() -> Void] = []
        var heldPair: (() -> Void)? { heldPairs.last }
        /// The next `status` answer held (a read on its way).
        var holdNextStatus = false
        var heldStatus: (() -> Void)?
        /// The ledger the window's flow uses (kept here: it outlives the flow, as the model's does).
        var ledger: PairingLedger?

        func phone(_ action: [String: Any], _ socket: URL, _ then: @escaping ([String: Any]?) -> Void) {
            let what = action["action"] as? String ?? ""
            asked.append(what)
            askedSockets.append(socket)
            guard answers else { return then(nil) }
            switch what {
            case "status":
                if holdNextStatus {
                    holdNextStatus = false
                    heldStatus = { [self] in then(["ok": true, "status": status()]) }
                    return
                }
                then(["ok": true, "status": status()])
            case "pair":
                let answer: () -> Void = { [self] in
                    serial += 1
                    open = true
                    then(["ok": true, "payload": "briglia://pair?c=\(serial)", "serial": serial, "expires_at": now + 600, "status": status()])
                }
                if holdPair { heldPairs.append(answer) } else { answer() }
            case "pair_cancel":
                let s = (action["serial"] as? NSNumber)?.intValue ?? -1
                cancelled.append(s)
                guard cancelAnswers else { return then(nil) }
                if s == serial { open = false }
                then(["ok": true, "status": status()])
            default:
                then(nil)
            }
        }
        func status() -> [String: Any] {
            ["known": listKnown, "phones": listKnown ? phones.map { ["id": $0.id, "name": $0.name, "paired_at": 0] as [String: Any] } : [],
             "pairing_open": open, "pairing_serial": serial]
        }
    }

    func flow(_ w: World) -> PairingFlow {
        let ledger = PairingLedger(port: .init(
            starter: { r, then in w.sent.append(r); then(w.reply(r)) },
            phone: { a, s, then in w.phone(a, s, then) },
            phoneNow: { a, s in
                var out: [String: Any]?
                w.phone(a, s) { out = $0 }
                return out
            },
            now: { w.now }))
        w.ledger = ledger
        return PairingFlow(port: .init(
            starter: { r, then in
                w.sent.append(r)
                if r == .setConsent, w.holdConsent { w.heldConsents.append(then); return }
                if case .beginPairing = r, w.holdBegin { w.heldBegins.append(then); return }
                then(w.reply(r))
            },
            phone: { a, s, then in w.phone(a, s, then) },
            snapshot: { w.snapshot },
            now: { w.now },
            ledger: ledger))
    }

    /// The starter's reply that records a pairing start with this id.
    func recorded(_ id: String) -> HostReply {
        HostReply(code: "recorded", snapshot: Screenshots.snap(view: "pairing", desired: "stopped") { $0.pending = .init(id: id, kind: "pairing", phase: "launching") })
    }
    /// The starter shows the start in `code`, its baseline taken, with the child answering.
    func inCode(_ id: String) -> Snapshot {
        Screenshots.snap(view: "pairing", owner: Screenshots.owner(), own: true, desired: "stopped") { s in
            s.pending = .init(id: id, kind: "pairing", phase: "code", baselineTaken: true)
        }
    }

    /// A Briglia that runs (the starter's own, or one in Terminal) and can make codes.
    func running() -> Snapshot { Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true) }
    /// Nothing runs, and Briglia is off.
    func off() -> Snapshot { Screenshots.snap(view: "off", desired: "stopped") }

    func isCancel(_ r: HostRequest) -> Bool { if case .cancel = r { return true } else { return false } }
    func beats(_ w: World) -> Int { w.sent.filter { if case .pairingAlive = $0 { return true } else { return false } }.count }

    // MARK: a Briglia that runs: in place (item 5)

    func testInPlaceTheBaselineComesFirstAndOnlyANewPhonePairs() {
        let w = World()
        w.snapshot = running()
        let f = flow(w)
        f.handle(.iphone)
        XCTAssertEqual(w.asked, ["status", "pair"], "the phone ids are read before the first code is asked for")
        guard case .iphoneCode(let code, let left) = f.screen else { return XCTFail("no code: \(f.screen)") }
        XCTAssertEqual(code.serial, 1)
        XCTAssertEqual(left, 600)
        XCTAssertTrue(w.sent.isEmpty, "nothing asked of the starter")
        // The phone the Mac had already is no new phone; time passes.
        w.now += 30
        f.tick()
        XCTAssertEqual(f.screen, .iphoneCode(code, secondsLeft: 570))
        // A new phone pairs: paired, by its name.
        w.phones.append(("new", "Matteo's iPhone"))
        f.tick()
        XCTAssertEqual(f.screen, .iphonePaired(name: "Matteo's iPhone"))
        XCTAssertEqual(w.cancelled, [1], "the code it held is withdrawn as the phone pairs (harmless if it was used)")
        // Closing after it paired withdraws nothing more.
        f.close()
        XCTAssertEqual(w.cancelled, [1])
    }

    func testAPhoneListThatCannotBeReadShowsNoCode() {
        let w = World()
        w.snapshot = running()
        w.listKnown = false
        let f = flow(w)
        f.handle(.iphone)
        XCTAssertEqual(f.screen, .failed("not_known"))
        XCTAssertEqual(w.asked, ["status"], "no code is asked for without a baseline")
    }

    func testACodeReplacedElsewhereOrRunOutIsNoLongerShownAsGood() {
        let w = World()
        w.snapshot = running()
        let f = flow(w)
        f.handle(.iphone)
        // A newer code made elsewhere (the browser menu): this one is no longer valid.
        w.serial += 1
        f.tick()
        XCTAssertEqual(f.screen, .iphoneEnded(.ended))
        // New code: a new one, the baseline kept (the old phone still does not count).
        f.handle(.newCode)
        guard case .iphoneCode(let second, _) = f.screen else { return XCTFail("no new code: \(f.screen)") }
        XCTAssertEqual(second.serial, 3)
        XCTAssertEqual(w.asked.filter { $0 == "pair" }.count, 2)
        // It runs out.
        w.now += 601
        f.tick()
        XCTAssertEqual(f.screen, .iphoneEnded(.expired))
    }

    func testClosingWithdrawsTheOpenCodeByItsSerial() {
        let w = World()
        w.snapshot = running()
        let f = flow(w)
        f.handle(.iphone)
        f.close()
        XCTAssertEqual(w.cancelled, [1])
        XCTAssertFalse(w.open)
        // Closed while a code was being made: that code is withdrawn as it arrives.
        let v = World()
        v.snapshot = running()
        v.holdPair = true
        let g = flow(v)
        g.handle(.iphone)
        XCTAssertEqual(g.screen, .iphoneStarting)
        g.close()
        v.heldPair?()
        XCTAssertEqual(v.cancelled, [1], "the late code is withdrawn")
        XCTAssertEqual(g.screen, .iphoneStarting, "nothing shown after the window closed")
    }

    func testAnOwnerWithoutItsPhoneAppSaysSo() {
        let w = World()
        w.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true) { s in
            s.owner?.phoneSwitchRunning = false
        }
        let f = flow(w)
        f.handle(.iphone)
        XCTAssertEqual(f.screen, .failed("phone_app_off"))
        XCTAssertTrue(w.asked.isEmpty)
    }

    // MARK: nothing runs: a pairing start (items 1 to 4)

    private func freshInstall() -> Snapshot {
        Screenshots.snap(view: "off", desired: nil, established: false, permissions: "less") {
            $0.adoption?.hostedConsent = false
            $0.stored = Screenshots.stored(telegram: false, phones: [])
        }
    }

    func testFreshIPhonePairingWaitsForConfirmationAndSavedConsentBeforeStarting() throws {
        let w = World()
        w.snapshot = freshInstall()
        w.phones = []
        w.holdConsent = true
        let start = recorded("first")
        w.reply = { $0 == .beginPairing(instance: nil) ? start : HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.iphone)
        XCTAssertEqual(f.screen, .iphoneConsent)
        f.handle(.back)
        f.handle(.confirmIPhone)
        XCTAssertEqual(f.screen, .choose)
        XCTAssertTrue(w.sent.isEmpty)
        f.handle(.iphone)
        f.handle(.confirmIPhone)
        f.handle(.confirmIPhone)
        f.tick()
        XCTAssertEqual(w.sent, [.setConsent])
        let saved = try XCTUnwrap(w.heldConsents.first)
        w.snapshot?.adoption?.hostedConsent = true
        saved(HostReply(code: "ok", snapshot: w.snapshot))
        XCTAssertEqual(w.sent, [.setConsent, .beginPairing(instance: nil), .pairingAlive(id: "first")])
        XCTAssertTrue(w.asked.isEmpty)
        w.snapshot = inCode("first")
        f.tick()
        XCTAssertEqual(w.asked, ["status", "pair"])
        guard case .iphoneCode = f.screen else { return XCTFail("missing pairing code") }
    }

    func testIPhoneConsentFailureOrChangedInstallNeverStartsPairing() {
        let replies: [HostReply?] = [nil, HostReply(code: "error"), HostReply(code: "ok")]
        for reply in replies {
            let w = World()
            w.snapshot = freshInstall()
            w.reply = { _ in reply }
            let f = flow(w)
            f.handle(.iphone)
            f.handle(.confirmIPhone)
            XCTAssertEqual(f.screen, .failed(reply?.code == "ok" ? "stale" : "could_not_save"))
            XCTAssertEqual(w.sent, [.setConsent])
            f.handle(.tryAgain)
            XCTAssertEqual(f.screen, .iphoneConsent)
            w.snapshot?.adoption?.executable = "/another"
            f.handle(.confirmIPhone)
            XCTAssertEqual(f.screen, .failed("stale"))
            XCTAssertEqual(w.sent, [.setConsent])
        }
    }

    func testLateIPhoneConsentCannotStartAfterBackCloseOrAnotherAttempt() throws {
        let w = World()
        w.snapshot = freshInstall()
        w.holdConsent = true
        let f = flow(w)
        f.handle(.iphone)
        f.handle(.confirmIPhone)
        let first = try XCTUnwrap(w.heldConsents.first)
        f.handle(.back)
        f.handle(.iphone)
        f.handle(.confirmIPhone)
        XCTAssertEqual(w.heldConsents.count, 2)
        w.snapshot?.adoption?.hostedConsent = true
        first(HostReply(code: "ok", snapshot: w.snapshot))
        XCTAssertEqual(f.screen, .iphoneStarting)
        f.close()
        w.heldConsents.last?(HostReply(code: "ok", snapshot: w.snapshot))
        XCTAssertEqual(w.sent, [.setConsent, .setConsent])
        XCTAssertTrue(w.asked.isEmpty)
    }

    func testIPhoneInPlaceNeedsNoBackgroundConsent() {
        let w = World()
        w.snapshot = running()
        w.snapshot?.adoption?.hostedConsent = false
        let f = flow(w)
        f.handle(.iphone)
        XCTAssertTrue(w.sent.isEmpty)
        XCTAssertEqual(w.asked, ["status", "pair"])
    }

    /// The reply carries the operation's id; the first heartbeat goes at once (the acknowledgement), then every 2 s; the
    /// code is asked for only once the child has taken its baseline; a new phone pairs; closing then withdraws nothing.
    func testAPairingStartIsAcknowledgedBeatsAndShowsTheChildsCode() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in
            if case .beginPairing = r {
                return HostReply(code: "recorded", snapshot: Screenshots.snap(view: "pairing", desired: "stopped") { s in
                    s.pending = .init(id: "op1", kind: "pairing", phase: "launching")
                })
            }
            return HostReply(code: "ok")
        }
        let f = flow(w)
        f.handle(.iphone)
        XCTAssertEqual(w.sent.first, .beginPairing(instance: nil))
        XCTAssertEqual(w.sent.last, .pairingAlive(id: "op1"), "the acknowledgement, at once")
        XCTAssertEqual(f.screen, .iphoneStarting)
        w.snapshot = Screenshots.snap(view: "pairing", desired: "stopped") { $0.pending = .init(id: "op1", kind: "pairing", phase: "launching") }
        // Heartbeats every 2 s while the window is open.
        for _ in 0..<4 { w.now += 1; f.tick() }
        XCTAssertEqual(beats(w), 3)
        // The child is in `code`, but its baseline is not taken yet: no code is asked for.
        w.snapshot = Screenshots.snap(view: "pairing", owner: Screenshots.owner(phones: ["Old iPhone"]), own: true, desired: "stopped") { s in
            s.pending = .init(id: "op1", kind: "pairing", phase: "code")
        }
        f.tick()
        XCTAssertTrue(w.asked.isEmpty)
        // Its baseline taken: the window reads the phone ids, then asks the child for a code.
        w.snapshot?.pending?.baselineTaken = true
        f.tick()
        XCTAssertEqual(w.asked, ["status", "pair"])
        guard case .iphoneCode = f.screen else { return XCTFail("no code: \(f.screen)") }
        w.phones.append(("new", "Matteo's iPhone"))
        f.tick()
        XCTAssertEqual(f.screen, .iphonePaired(name: "Matteo's iPhone"))
        f.close()
        XCTAssertFalse(w.sent.contains(where: isCancel), "a phone paired: the start becomes the ordinary one")
    }

    func testClosingBeforeANewPhoneWithdrawsTheStartAndAReplyThatComesLateIsWithdrawnToo() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in
            if case .beginPairing = r {
                return HostReply(code: "recorded", snapshot: Screenshots.snap(view: "pairing", desired: "stopped") { $0.pending = .init(id: "op1", kind: "pairing", phase: "launching") })
            }
            return HostReply(code: "ok")
        }
        let f = flow(w)
        f.handle(.iphone)
        f.close()
        XCTAssertEqual(w.sent.last, .cancel(id: "op1"))
        let tail = w.sent.count
        f.tick()
        XCTAssertEqual(w.sent.count, tail, "no heartbeat after the window closed")
        // The window closes before beginPairing's reply comes: the start that reply names is withdrawn.
        let v = World()
        v.snapshot = off()
        v.holdBegin = true
        let g = flow(v)
        g.handle(.iphone)
        g.close()
        v.heldBegin?(HostReply(code: "recorded", snapshot: Screenshots.snap(view: "pairing", desired: "stopped") { $0.pending = .init(id: "op2", kind: "pairing", phase: "launching") }))
        XCTAssertEqual(v.sent.last, .cancel(id: "op2"))
        XCTAssertFalse(v.sent.contains(.pairingAlive(id: "op2")), "never acknowledged")
    }

    func testARefusalOrAnEndedStartSaysWhyAndAPromotionSeenFirstByTheStarterIsPaired() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in if case .beginPairing = r { return HostReply(code: "refused", refusal: "needs", refusalDetail: "channel") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.iphone)
        XCTAssertEqual(f.screen, .failed("phone_app_off"))
        // An ended start (the starter's outcome): interrupted.
        let v = World()
        v.snapshot = off()
        v.reply = { r in
            if case .beginPairing = r { return HostReply(code: "recorded", snapshot: Screenshots.snap(view: "pairing", desired: "stopped") { $0.pending = .init(id: "op1", kind: "pairing", phase: "launching") }) }
            return HostReply(code: "ok")
        }
        let g = flow(v)
        g.handle(.iphone)
        // An older view, without the start yet, decides nothing.
        g.tick()
        XCTAssertEqual(g.screen, .iphoneStarting)
        v.snapshot = Screenshots.snap(view: "pairing", desired: "stopped") { $0.pending = .init(id: "op1", kind: "pairing", phase: "launching") }
        g.tick()
        v.snapshot = Screenshots.snap(view: "off", desired: "stopped") { $0.outcome = .init(id: "op1", kind: "pairing", view: "pairing_interrupted", at: 0) }
        g.tick()
        XCTAssertEqual(g.screen, .failed("interrupted"))
        // The starter promoted the start before the window saw the new phone: paired.
        let u = World()
        u.snapshot = off()
        u.reply = v.reply
        let h = flow(u)
        h.handle(.iphone)
        u.snapshot = Screenshots.snap(view: "pairing", owner: Screenshots.owner(), own: true, desired: "stopped") { s in
            s.pending = .init(id: "op1", kind: "pairing", phase: "code", baselineTaken: true)
        }
        h.tick()
        u.phones.append(("new", "Matteo's iPhone"))
        u.snapshot = running()
        h.tick()
        XCTAssertEqual(h.screen, .iphonePaired(name: "Matteo's iPhone"))
    }

    func testABrigliaThatIsStartingIsWaitedForThenPairedInPlace() {
        let w = World()
        w.snapshot = Screenshots.snap(view: "starting", desired: "running")
        let f = flow(w)
        f.handle(.iphone)
        XCTAssertEqual(f.screen, .iphoneStarting)
        XCTAssertTrue(w.sent.isEmpty, "no pairing start while Briglia is starting by itself")
        w.snapshot = running()
        f.tick()
        guard case .iphoneCode = f.screen else { return XCTFail("no code: \(f.screen)") }
        // Without an answer within the bound: it says so.
        let v = World()
        v.snapshot = Screenshots.snap(view: "starting", desired: "running")
        let g = flow(v)
        g.handle(.iphone)
        v.now += PairingFlow.ownerWait
        g.tick()
        XCTAssertEqual(g.screen, .failed("no_answer"))
    }

    // MARK: the window and the model

    func testTelegramAndBackAndWords() {
        let w = World()
        w.snapshot = running()
        let f = flow(w)
        f.handle(.telegram)
        XCTAssertEqual(f.screen, .telegram(.intro(.hosted, bot: "@bree_bot")), "the app's own Briglia: it stops for the session")
        f.handle(.back)
        XCTAssertEqual(f.screen, .choose)
        let l = L(.en, name: "Bree")
        for why in ["no_starter", "phone_app_off", "no_answer", "not_known", "relays", "too_many", "busy", "storage", "stopped", "offer",
                    "interrupted", "cancelled", "busy_ask", "another_owner", "something else"] {
            XCTAssertFalse(PairingWords.failure(why, l: l).isEmpty)
        }
        XCTAssertEqual(PairingView.clock(65), "1:05")
        XCTAssertEqual(PairingView.clock(-3), "0:00")
        XCTAssertNotNil(QRImage.render("briglia://pair?c=1"))
    }

    /// The window's side of a withdrawal (round 2 of the engine's review, finding 3): a cancel that no starter confirmed
    /// is sent again until one answers that it was stored (or that the start is gone); the window sends no heartbeat for it.
    func testAWithdrawalIsRepeatedUntilAStarterConfirmsIt() {
        var replies: [HostReply?] = [nil, HostReply(code: "error", refusal: "could_not_save"), HostReply(code: "recorded")]
        var sent: [HostRequest] = []
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-pairing-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let m = AppModel(outside: AppOutside(send: { r, reply in
            sent.append(r)
            switch r {
            case .beginPairing:
                reply(HostReply(code: "recorded", snapshot: Screenshots.snap(view: "pairing", desired: "stopped") {
                    $0.pending = .init(id: "op1", kind: "pairing", phase: "launching")
                }))
            case .cancel: reply(replies.isEmpty ? HostReply(code: "nothing") : replies.removeFirst())
            default: reply(HostReply(code: "ok"))
            }
        }, cli: { _, _, _ in }, background: { .enabled }, heldByBriglia: { _ in nil }, power: { _ in }, onboardingFile: file,
           workspace: { _ in false }))
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        m.take(Screenshots.snap(view: "off", desired: "stopped"))
        m.pairingOpened()
        m.pairing(.iphone)
        m.pairingClosed()
        func cancels() -> Int { sent.filter { if case .cancel(id: "op1") = $0 { return true } else { return false } }.count }
        XCTAssertEqual(cancels(), 1)
        XCTAssertEqual(m.cancelsAwaitingConfirmation, ["op1"], "no reply: not confirmed")
        let beatsBefore = sent.filter { if case .pairingAlive = $0 { return true } else { return false } }.count
        for _ in 0..<2 {
            RunLoop.main.run(until: Date().addingTimeInterval(AppModel.cancelRetryEvery + 0.1))
            m.poll()
        }
        XCTAssertEqual(cancels(), 3, "sent again until a starter said it was stored")
        XCTAssertEqual(m.cancelsAwaitingConfirmation, [])
        XCTAssertEqual(sent.filter { if case .pairingAlive = $0 { return true } else { return false } }.count, beatsBefore, "no heartbeat after the withdrawal")
        RunLoop.main.run(until: Date().addingTimeInterval(AppModel.cancelRetryEvery + 0.1))
        m.poll()
        XCTAssertEqual(cancels(), 3, "confirmed: not sent again")
    }

    func testTheModelOpensAndClosesTheWindowsFlowAndCopiesOnlyThroughItsStandIn() {
        var copied: [(String, Int)] = []
        var asked: [[String: Any]] = []
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-pairing-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let m = AppModel(outside: AppOutside(send: { _, reply in reply(HostReply(code: "ok")) }, cli: { _, _, _ in }, background: { .enabled },
                                             heldByBriglia: { _ in nil }, power: { _ in }, onboardingFile: file, workspace: { _ in false },
                                             phone: { action, _, then in
                                                 asked.append(action)
                                                 switch action["action"] as? String {
                                                 case "status": then(["ok": true, "status": ["known": true, "phones": [], "pairing_open": true, "pairing_serial": 7]])
                                                 case "pair": then(["ok": true, "payload": "briglia://pair?x", "serial": 7, "expires_at": Int(Date().timeIntervalSince1970) + 600])
                                                 default: then(["ok": true, "status": [:]])
                                                 }
                                             },
                                             copy: { copied.append(($0, $1)) }))
        m.perform(.pair)
        XCTAssertTrue(m.pairingWanted, "the view layer opens the window")
        m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true))
        m.pairingOpened()
        XCTAssertEqual(m.pairingScreen, .choose)
        m.pairing(.iphone)
        guard case .iphoneCode(let code, _)? = m.pairingScreen else { return XCTFail("no code: \(String(describing: m.pairingScreen))") }
        m.pairing(.copyCode)
        XCTAssertEqual(copied.first?.0, code.payload)
        XCTAssertEqual(copied.first?.1, code.expiresAt)
        m.pairingClosed()
        XCTAssertNil(m.pairingScreen)
        XCTAssertEqual(asked.last?["action"] as? String, "pair_cancel")
        XCTAssertEqual((asked.last?["serial"] as? NSNumber)?.intValue, 7)
        XCTAssertEqual(m.reached, [])
        // A model given nothing answers nothing: no code, and nothing of the system is reached.
        let bare = AppModel(outside: AppOutside(onboardingFile: file))
        bare.take(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true))
        bare.pairingOpened()
        bare.pairing(.iphone)
        XCTAssertEqual(bare.pairingScreen, .failed("not_known"))
        bare.pairingClosed()
        XCTAssertEqual(bare.reached, [])
    }

    // MARK: implementation review round 1 of the window

    /// A model whose starter and Briglia are made up, its pairing window open on `snapshot`.
    func model(_ snapshot: Snapshot, send: @escaping (HostRequest, @escaping (HostReply?) -> Void) -> Void,
               phone: @escaping ([String: Any], URL, @escaping ([String: Any]?) -> Void) -> Void = { _, _, then in then(nil) },
               phoneNow: @escaping ([String: Any], URL) -> [String: Any]? = { _, _ in nil },
               uncopy: @escaping () -> Void = {}) -> AppModel {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-pairing-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let m = AppModel(outside: AppOutside(send: send, cli: { _, _, _ in }, background: { .enabled }, heldByBriglia: { _ in nil },
                                             power: { _ in }, onboardingFile: file, workspace: { _ in false },
                                             phone: phone, phoneNow: phoneNow, copy: { _, _ in }, uncopy: uncopy))
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        m.take(snapshot)
        m.pairingOpened()
        return m
    }

    /// Finding 1: the window closes (the model lets its flow go) before `beginPairing`'s reply comes. The start that reply
    /// names is withdrawn all the same, and never acknowledged.
    func testALateStartAfterTheModelClosedTheWindowIsWithdrawn() {
        var sent: [HostRequest] = []
        var held: ((HostReply?) -> Void)?
        let m = model(off(), send: { r, reply in
            sent.append(r)
            if case .beginPairing = r { held = reply; return }
            reply(HostReply(code: "recorded"))
        })
        m.pairing(.iphone)
        m.pairingClosed()
        XCTAssertNotNil(held)
        held?(recorded("late"))
        XCTAssertTrue(sent.contains(.cancel(id: "late")), "withdrawn through the model's ledger")
        XCTAssertFalse(sent.contains(.pairingAlive(id: "late")), "never acknowledged")
    }

    /// Finding 1, in place: a code that arrives after the model closed the window is withdrawn by its serial.
    func testALateCodeAfterTheModelClosedTheWindowIsWithdrawn() {
        var asked: [[String: Any]] = []
        var heldPair: (([String: Any]?) -> Void)?
        let m = model(running(), send: { _, reply in reply(HostReply(code: "ok")) }, phone: { action, _, then in
            asked.append(action)
            switch action["action"] as? String {
            case "status": then(["ok": true, "status": ["known": true, "phones": [], "pairing_open": false, "pairing_serial": 0]])
            case "pair": heldPair = then
            default: then(["ok": true, "status": [:]])
            }
        })
        m.pairing(.iphone)
        m.pairingClosed()
        heldPair?(["ok": true, "payload": "briglia://pair?late", "serial": 9, "expires_at": Int(Date().timeIntervalSince1970) + 600])
        XCTAssertEqual(asked.last?["action"] as? String, "pair_cancel")
        XCTAssertEqual((asked.last?["serial"] as? NSNumber)?.intValue, 9)
    }

    /// Finding 2: Back, then iPhone again, while the first `beginPairing` is still unanswered. The first reply, arriving
    /// while the second attempt asks, is not adopted: its start is withdrawn and never acknowledged; the second's is used.
    func testBackThenIPhoneDoesNotAdoptTheFirstAttemptsReply() {
        let w = World()
        w.snapshot = off()
        w.holdBegin = true
        let f = flow(w)
        f.handle(.iphone)
        f.handle(.back)
        f.handle(.iphone)
        XCTAssertEqual(w.heldBegins.count, 2)
        w.heldBegins[0](recorded("first"))
        XCTAssertTrue(w.sent.contains(.cancel(id: "first")))
        XCTAssertFalse(w.sent.contains(.pairingAlive(id: "first")))
        XCTAssertEqual(f.screen, .iphoneStarting)
        w.heldBegins[1](recorded("second"))
        XCTAssertEqual(w.sent.last, .pairingAlive(id: "second"), "the second attempt's own start, acknowledged")
    }

    /// Finding 2, in place: the first attempt's code, arriving during the second, is withdrawn and never shown; the second
    /// attempt reads its own baseline.
    func testBackThenIPhoneInPlaceWithdrawsTheFirstCodeAndTakesAFreshBaseline() {
        let w = World()
        w.snapshot = running()
        w.holdPair = true
        let f = flow(w)
        f.handle(.iphone)
        f.handle(.back)
        w.phones.append(("between", "Another iPhone"))          // paired between the two attempts
        f.handle(.iphone)
        XCTAssertEqual(w.asked, ["status", "pair", "status", "pair"], "the second attempt reads its own baseline")
        w.heldPairs[0]()                                          // serial 1, for the first attempt
        XCTAssertEqual(w.cancelled, [1], "withdrawn")
        XCTAssertEqual(f.screen, .iphoneStarting, "never shown")
        w.heldPairs[1]()                                          // serial 2
        guard case .iphoneCode(let code, _) = f.screen else { return XCTFail("no code: \(f.screen)") }
        XCTAssertEqual(code.serial, 2)
        w.now += 1
        f.tick()
        XCTAssertEqual(f.screen, .iphoneCode(code, secondsLeft: 599), "the phone paired before this attempt is no new phone")
    }

    /// Finding 3: New code while a status read is on its way. The code shown is withdrawn at once; the late read decides
    /// nothing about the new code.
    func testNewCodeWithdrawsTheCodeShownAtOnceAndALateReadDecidesNothing() {
        let w = World()
        w.snapshot = running()
        let f = flow(w)
        f.handle(.iphone)
        w.holdNextStatus = true
        w.now += 1
        f.tick()                                                  // a status read for code 1, on its way
        f.handle(.newCode)
        XCTAssertEqual(w.cancelled, [1], "the old code is withdrawn before anything else")
        guard case .iphoneCode(let second, _) = f.screen else { return XCTFail("no new code: \(f.screen)") }
        XCTAssertEqual(second.serial, 2)
        w.heldStatus?()
        XCTAssertEqual(f.screen, .iphoneCode(second, secondsLeft: 600), "the old read decides nothing")
    }

    /// Finding 4: a failure on an acknowledged pairing start withdraws it (through the ledger), and no heartbeat follows.
    func testAFailureOnAnAcknowledgedStartWithdrawsIt() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in if case .beginPairing = r { return self.recorded("op1") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.iphone)
        w.snapshot = inCode("op1")
        w.listKnown = false
        f.tick()
        XCTAssertEqual(f.screen, .failed("not_known"))
        XCTAssertTrue(w.sent.contains(.cancel(id: "op1")))
        let tail = beats(w)
        w.now += 4
        f.tick()
        XCTAssertEqual(beats(w), tail, "no heartbeat for a start the window gave up")
    }

    /// Finding 4, in place: a withdrawal without an answer is sent again until one comes; a code that ran out is dropped.
    func testAnUnansweredWithdrawalOfACodeIsSentAgainUntilAnswered() {
        let w = World()
        w.snapshot = running()
        let f = flow(w)
        f.handle(.iphone)
        w.cancelAnswers = false
        f.close()
        XCTAssertEqual(w.cancelled, [1])
        w.now += PairingLedger.retryEvery
        w.ledger?.tick()
        XCTAssertEqual(w.cancelled, [1, 1], "sent again")
        w.cancelAnswers = true
        w.now += PairingLedger.retryEvery
        w.ledger?.tick()
        XCTAssertEqual(w.cancelled, [1, 1, 1])
        XCTAssertEqual(w.ledger?.codes ?? [], [], "answered: done")
        // Another, never answered, is dropped once it runs out.
        let v = World()
        v.snapshot = running()
        let g = flow(v)
        g.handle(.iphone)
        v.cancelAnswers = false
        g.close()
        v.now += 601
        v.ledger?.tick()
        XCTAssertEqual(v.ledger?.codes ?? [], [])
        XCTAssertEqual(v.cancelled, [1], "a code that ran out cannot be used: nothing more is sent")
    }

    /// Finding 5: a phone pairs with the code shown, and the user presses New code before the window saw it. The status
    /// read of New code finds the phone: paired, and no new code is asked for.
    func testAPhoneThatPairedBeforeNewCodeEndsTheAskingForCodes() {
        let w = World()
        w.snapshot = running()
        let f = flow(w)
        f.handle(.iphone)
        w.phones.append(("new", "Matteo's iPhone"))
        f.handle(.newCode)
        XCTAssertEqual(f.screen, .iphonePaired(name: "Matteo's iPhone"))
        XCTAssertEqual(w.asked.filter { $0 == "pair" }.count, 1, "no second code")
        f.handle(.newCode)
        XCTAssertEqual(w.asked.filter { $0 == "pair" }.count, 1, "nor after it paired")
    }

    /// Finding 5, the start path: once the window saw the new phone, the child still in `code` gets no new code request.
    func testOnTheStartPathNoCodeIsAskedForAfterTheNewPhone() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in if case .beginPairing = r { return self.recorded("op1") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.iphone)
        w.snapshot = inCode("op1")
        f.tick()
        w.phones.append(("new", "Matteo's iPhone"))
        w.now += 1
        f.tick()
        XCTAssertEqual(f.screen, .iphonePaired(name: "Matteo's iPhone"))
        let asked = w.asked.count
        for _ in 0..<3 { w.now += 1; f.tick() }
        XCTAssertEqual(w.asked.count, asked, "nothing more is asked of the child")
        XCTAssertGreaterThan(beats(w), 1, "the window still beats: the starter promotes only a window it hears")
    }

    /// Finding 6: the start ended, and an ordinary start came before the window looked again. Without the starter's word
    /// for this start, only a new phone in the list says it paired: here there is none.
    func testAnOrdinaryStartAfterAnInterruptedPairingIsNotCalledPaired() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in if case .beginPairing = r { return self.recorded("op1") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.iphone)
        w.snapshot = inCode("op1")
        f.tick()
        guard case .iphoneCode = f.screen else { return XCTFail("no code: \(f.screen)") }
        w.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true) { s in
            s.outcome = .init(id: "another", kind: "start", view: "running", at: 0)
        }
        w.now += 1
        f.tick()
        XCTAssertEqual(f.screen, .failed("interrupted"))
    }

    /// Finding 6, the other side: the starter's own word for this start, a promotion, says it paired.
    func testAPromotionByTheStartersWordIsPaired() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in if case .beginPairing = r { return self.recorded("op1") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.iphone)
        w.snapshot = inCode("op1")
        f.tick()
        w.phones.append(("new", "Matteo's iPhone"))
        w.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true) { s in
            s.outcome = .init(id: "op1", kind: "pairing", view: "running", at: 0)
        }
        w.now += 1
        f.tick()
        XCTAssertEqual(f.screen, .iphonePaired(name: "Matteo's iPhone"))
    }

    /// Finding 7: the app quits with a code shown and copied. The code is withdrawn before the app goes (its answer
    /// awaited), and the copy is taken off the pasteboard.
    func testQuittingWithdrawsTheCodeShownAndTakesTheCopyOffThePasteboard() {
        var now: [[String: Any]] = []
        var uncopied = 0
        let m = model(running(), send: { _, reply in reply(HostReply(code: "ok")) }, phone: { action, _, then in
            switch action["action"] as? String {
            case "status": then(["ok": true, "status": ["known": true, "phones": [], "pairing_open": false, "pairing_serial": 0]])
            case "pair": then(["ok": true, "payload": "briglia://pair?q", "serial": 5, "expires_at": Int(Date().timeIntervalSince1970) + 600])
            default: break                                    // the asynchronous withdrawal gets no answer before the app goes
            }
        }, phoneNow: { action, _ in now.append(action); return ["ok": true] }, uncopy: { uncopied += 1 })
        m.pairing(.iphone)
        m.pairing(.copyCode)
        m.prepareToQuit()
        XCTAssertEqual(now.first?["action"] as? String, "pair_cancel")
        XCTAssertEqual((now.first?["serial"] as? NSNumber)?.intValue, 5)
        XCTAssertEqual(uncopied, 1)
        XCTAssertEqual(m.ledger.codes, [], "answered as the app quit")
    }

    /// Notes: the window's own deadlines hold without any read. A code runs out by the window's clock, and the wait for
    /// an owner ends without any view.
    func testTheWindowsOwnDeadlinesHoldWithoutAnyRead() {
        let w = World()
        w.snapshot = running()
        let f = flow(w)
        f.handle(.iphone)
        w.answers = false
        w.now += 601
        f.tick()
        XCTAssertEqual(f.screen, .iphoneEnded(.expired))
        let v = World()
        v.snapshot = Screenshots.snap(view: "starting", desired: "running")
        let g = flow(v)
        g.handle(.iphone)
        v.snapshot = nil
        v.now += PairingFlow.ownerWait
        g.tick()
        XCTAssertEqual(g.screen, .failed("no_answer"))
    }

    /// Note: an open code whose number the running Briglia lost is said so, not "no longer valid".
    func testAnOpenCodeWhoseNumberWasLostIsSaidSo() {
        let w = World()
        w.snapshot = running()
        let f = flow(w)
        f.handle(.iphone)
        w.serial = 0
        w.now += 1
        f.tick()
        XCTAssertEqual(f.screen, .iphoneEnded(.untracked))
    }

    // MARK: implementation review round 2 of the window

    /// Finding 1: a view whose records could not be read (no pending record shown) says nothing about the start. The
    /// window keeps it, and closing withdraws it.
    func testAnUnreadableViewDecidesNothingAndClosingWithdrawsTheStart() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in if case .beginPairing = r { return self.recorded("op1") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.iphone)
        w.snapshot = inCode("op1")
        f.tick()
        guard case .iphoneCode(let code, _) = f.screen else { return XCTFail("no code: \(f.screen)") }
        w.snapshot = Screenshots.snap(view: "not_known", desired: "stopped") { $0.recordsReadable = false; $0.pending = nil }
        w.now += 1
        f.tick()
        XCTAssertEqual(f.screen, .iphoneCode(code, secondsLeft: 599), "nothing decided")
        f.close()
        XCTAssertTrue(w.sent.contains(.cancel(id: "op1")), "the start is withdrawn")
    }

    /// Finding 2: the start ended without the starter's word, and the view now names another installation. Its phone
    /// list says nothing about this start, however its phones compare with this baseline.
    func testAnotherInstallationsPhonesSayNothingAboutThisStart() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in if case .beginPairing = r { return self.recorded("op1") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.iphone)
        w.snapshot = inCode("op1")
        f.tick()
        w.phones.append(("b-phone", "A phone of the other installation"))
        w.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true) { $0.adoption?.dataRoot = "/Users/other/.local/share/briglia" }
        let reads = w.asked.filter { $0 == "status" }.count
        w.now += 1
        f.tick()
        XCTAssertEqual(f.screen, .failed("interrupted"))
        XCTAssertEqual(w.asked.filter { $0 == "status" }.count, reads, "the other installation's list is not read")
        XCTAssertTrue(w.sent.contains(.cancel(id: "op1")), "given up without the starter's word: withdrawn (harmless if gone)")
    }

    /// Note: on the start path too, a code shown runs out by the window's clock without any view of the starter.
    func testOnTheStartPathACodeRunsOutWithoutAView() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in if case .beginPairing = r { return self.recorded("op1") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.iphone)
        w.snapshot = inCode("op1")
        f.tick()
        w.snapshot = nil
        w.now += 601
        f.tick()
        XCTAssertEqual(f.screen, .iphoneEnded(.expired))
    }

    // MARK: implementation review round 3 of the window

    /// The start ended without the starter's word; its phone list (installation A) is being read when a view names
    /// installation B and New code is pressed. New code waits for nothing and supersedes nothing: A's list decides
    /// ("interrupted", the start withdrawn), and nothing is asked of B.
    func testNewCodeWhileTheStartsEndIsDecidedAsksNothingOfAnotherInstallation() {
        let w = World()
        w.snapshot = off()
        w.reply = { r in if case .beginPairing = r { return self.recorded("op1") }; return HostReply(code: "ok") }
        let f = flow(w)
        f.handle(.iphone)
        w.snapshot = inCode("op1")
        f.tick()
        guard case .iphoneCode = f.screen else { return XCTFail("no code: \(f.screen)") }
        let a = w.askedSockets.first
        // The start leaves the view without its word: A's list is asked for, and held.
        w.holdNextStatus = true
        w.snapshot = Screenshots.snap(view: "off", desired: "stopped")
        w.now += 1
        f.tick()
        XCTAssertNotNil(w.heldStatus, "A's list is on its way")
        // A view naming B, and New code.
        w.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true) { $0.adoption?.dataRoot = "/Users/other/.local/share/briglia" }
        w.phones.append(("b-phone", "A phone of the other installation"))
        let requests = w.askedSockets.count
        f.handle(.newCode)
        XCTAssertEqual(w.askedSockets.count, requests, "nothing is asked of B")
        // A's answer, with only its baseline phone (b-phone is B's, and A's held answer is read before it).
        w.phones.removeLast()
        w.heldStatus?()
        XCTAssertEqual(f.screen, .failed("interrupted"))
        XCTAssertTrue(w.sent.contains(.cancel(id: "op1")), "A's start is withdrawn")
        XCTAssertTrue(w.askedSockets.allSatisfy { $0 == a }, "every request went to A")
    }
}
