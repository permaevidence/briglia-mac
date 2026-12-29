import XCTest
@testable import BrigliaUI
import HostKit

@MainActor
final class WindowModelTests: XCTestCase {
    func face(_ s: Snapshot?, background: BackgroundItem = .enabled, since: Int = 0, lang: Lang = .en) -> MainFace {
        WindowModel.face(WindowInput(snapshot: s, background: background, sameViewFor: since), lang: lang)
    }

    /// Every fixture of the screenshot set lands on the row its name says, in both languages.
    func testRows() {
        let expect: [String: String] = [
            "main-01-on": "6", "main-02-off": "15", "main-02b-off-never-started": "15", "main-03-busy": "5", "main-04-in-terminal": "10",
            "main-04c-move-waits-for-idle": "10", "main-05-banner-less-access": "6", "main-06-started-outside": "11", "main-07-keep-awake-off": "6",
            "main-08-no-provider": "4", "main-10-starting": "7", "main-11-turning-off": "3", "main-11b-did-not-answer": "3", "main-12-pairing": "3a",
            "main-13-one-moment": "8", "main-14-stopped-unexpectedly": "9", "main-15-needs-attention-did-not-start": "2",
            "main-15b-needs-attention-keeps-stopping": "2", "main-15c-needs-attention-records": "2", "main-16-with-other-assistants": "1",
            "main-15d-did-not-answer-documents": "2", "main-15e-starting-documents": "7", "main-15f-did-not-answer": "2",
            "main-01b-on-documents-waiting": "6", "main-01c-on-documents-not-allowed": "6",
            "main-17-lease-held": "13", "main-18-background-item-off": "14", "main-19-checking": "16",
            "main-22-older-briglia": "12", "main-23-hand-over-not-answering": "13", "main-25-pairing-not-known": "15",
        ]
        var seen = 0
        for shot in Screenshots.all {
            guard let input = shot.input, let row = expect[shot.name] else { continue }
            seen += 1
            for lang in Lang.allCases {
                XCTAssertEqual(WindowModel.face(input, lang: lang).row, row, shot.name)
            }
        }
        XCTAssertEqual(seen, expect.count, "every named fixture exists")
    }

    func testTheWindowShowsTheStoredCharacterAndOtherwiseBree() throws {
        func shown(_ character: String?) throws -> AssistantCharacter {
            var display: [String: Any] = ["assistant_name": "Nora"]
            display["assistant_character"] = character
            let data = try JSONSerialization.data(withJSONObject: ["ok": true, "host_api": 1, "display": display] as [String: Any])
            let found = try XCTUnwrap(Discovered.decode(data))
            return face(Screenshots.snap(view: "off", desired: "stopped") { $0.stored?.display = found.display }).character
        }
        XCTAssertEqual(try shown("hugo"), .hugo)
        XCTAssertEqual(try shown(nil), .bree, "an older CLI")
        XCTAssertEqual(try shown("someone"), .bree)
        XCTAssertEqual(face(nil).character, .bree)
    }

    func testOnIsClaimedOnlyForAReadyOwner() {
        // A held lease alone, or a launched child that does not answer, never reads "on".
        let leased = Screenshots.snap(view: "one_moment") { $0.leaseHeld = true }
        XCTAssertEqual(face(leased).row, "13")
        XCTAssertEqual(face(leased).press, .none)
        let starting = Screenshots.snap(view: "starting") { $0.launch = .init(phase: "running"); $0.stored = nil }
        XCTAssertEqual(face(starting).row, "7")
        XCTAssertEqual(face(starting).title, "Starting…")
        XCTAssertEqual(face(starting).press, .stop(instance: nil, confirmed: false), "Off is allowed while it starts")
        XCTAssertEqual(face(nil).row, "16")
    }

    func testThePressFollowsWhatTheWindowShowed() {
        let idle = face(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true))
        XCTAssertEqual(idle.press, .stop(instance: "i1", confirmed: false), "no task was shown: one conditional request")
        let busy = face(Screenshots.snap(view: "running", owner: Screenshots.owner(task: true), own: true))
        XCTAssertEqual(busy.press, .askBusy(instance: "i1"), "a task was shown: the question first")
        let off = face(Screenshots.snap(view: "off", desired: "stopped"))
        XCTAssertEqual(off.press, .start)
        XCTAssertEqual(off.line, "It stays off until you turn it on.")
    }

    func testSupervisorWinsOverEverything() {
        let s = Screenshots.snap(view: "running", owner: Screenshots.owner(kind: "supervised", task: true, supervisor: true), own: false)
        XCTAssertEqual(face(s).row, "1")
        XCTAssertEqual(face(s).press, .openFullSettings)
    }

    func testBannersInOrderAndOnlyOne() {
        // No provider wins over less access, which wins over keep-awake.
        let setup = Screenshots.snap(view: "running", owner: Screenshots.owner(mode: "setup", awake: false, confirmed: "no"), own: true, permissions: "less")
        XCTAssertEqual(face(setup).banner?.action, .addProvider)
        let less = Screenshots.snap(view: "running", owner: Screenshots.owner(awake: false, confirmed: "no"), own: true, permissions: "less")
        XCTAssertEqual(face(less).banner?.action, .giveAccess)
        XCTAssertEqual(face(less).banner?.text.hasPrefix("Briglia cannot"), false)
        let awakeFailed = Screenshots.snap(view: "running", owner: Screenshots.owner(awake: true, confirmed: "no"), own: true)
        XCTAssertEqual(face(awakeFailed).banner?.action, .showDetails)
        let awakeUnknown = Screenshots.snap(view: "running", owner: Screenshots.owner(awake: true, confirmed: "unknown"), own: true)
        XCTAssertNil(face(awakeUnknown).banner, "'could not check' is not a failure: no banner")
        let awakeOff = Screenshots.snap(view: "running", owner: Screenshots.owner(awake: false, confirmed: "no"), own: true)
        XCTAssertEqual(face(awakeOff).banner?.action, .keepAwake(true))
        let terminal = Screenshots.snap(view: "another_owner", owner: Screenshots.owner(kind: "terminal_chat"), established: false)
        XCTAssertEqual(face(terminal).banner?.action, .move(instance: "i1"))
        XCTAssertEqual(face(terminal).button, .outlined)
    }

    func testAWaitingMoveIsPartOfTheStateWithItsCancel() {
        let s = Screenshots.snap(view: "waiting_idle", owner: Screenshots.owner(kind: "terminal_chat", task: true), established: false) {
            $0.pending = .init(id: "m", kind: "move", phase: "handover", whenIdle: true, decision: "busy", targetOwned: false)
        }
        let f = face(s)
        XCTAssertEqual(f.line, "Moves to the background when it is idle.")
        XCTAssertEqual(f.lineAction?.action, .cancel(id: "m"))
        XCTAssertNil(f.banner, "the move banner is not offered while a move waits")
    }

    func testUnknownPairingStateIsNeverShownAsNothingPaired() {
        var s = Screenshots.snap(view: "off", desired: "stopped")
        s.stored = Discovered.decode(Data(#"{"ok":true,"host_api":1,"version":"0.2.76","provider_configured":true,"telegram_configured":"not_known","phones_paired":"not_known","phone_switch_saved":"not_known","display":{"assistant_name":"Bree","provider":"OpenRouter","model":"X","telegram_bot":"not_known"}}"#.utf8))
        let f = face(s)
        XCTAssertEqual(f.talk, "Turn Bree on to see its phones")
        XCTAssertNil(f.banner)
    }

    func testAWaitPastItsBoundNeedsAttention() {
        let leased = Screenshots.snap(view: "one_moment") { $0.leaseHeld = true }
        XCTAssertEqual(face(leased, since: 10).row, "13")
        XCTAssertEqual(face(leased, since: 31).row, "2")
    }

    func testItalianHasEveryWord() {
        for shot in Screenshots.all where shot.name.hasPrefix("main-") { _ = shot.view(.it) }
        let it = face(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true), lang: .it)
        XCTAssertEqual(it.title, "Bree è acceso")
        XCTAssertEqual(it.buttonLabel, "Spegni Bree")
    }

    // MARK: implementation review round 1

    func testTheLabelSaysWhatThePressDoes() {
        // Row 9 looks "off" and its press is Off: the label follows the press, not the ring.
        let crashed = face(Screenshots.snap(view: "starting") { $0.launch = .init(phase: "ended", crashes: 1) })
        XCTAssertEqual(crashed.row, "9")
        XCTAssertEqual(crashed.press, .stop(instance: nil, confirmed: false))
        XCTAssertEqual(crashed.buttonLabel, "Turn Bree off")
        XCTAssertEqual(face(Screenshots.snap(view: "off", desired: "stopped")).buttonLabel, "Turn Bree on")
        let leased = face(Screenshots.snap(view: "one_moment") { $0.leaseHeld = true })
        XCTAssertEqual(leased.press, .none)
        XCTAssertEqual(leased.buttonLabel, "", "nothing is offered where nothing can be pressed")
        let supervised = face(Screenshots.snap(view: "supervised", owner: Screenshots.owner(kind: "supervised", supervisor: true)))
        XCTAssertEqual(supervised.buttonLabel, "Open full settings")
        XCTAssertEqual(supervised.line, "They were started outside this app. End them there, then turn Bree on here.")
        for supervisor in [false, nil] as [Bool?] {
            var owner = Screenshots.owner(kind: "supervised", supervisor: false)
            owner.supervisor = supervisor
            XCTAssertEqual(face(Screenshots.snap(view: "supervised", owner: owner)).line,
                           "Your other assistants were not started by this app. Restart this Mac, then turn Bree on here.")
        }
        for shot in Screenshots.all {
            guard let input = shot.input else { continue }
            let f = WindowModel.face(input, lang: .en)
            if case .start = f.press { XCTAssertEqual(f.buttonLabel, "Turn \(f.name) on", shot.name) }
            if case .stop = f.press { XCTAssertEqual(f.buttonLabel, "Turn \(f.name) off", shot.name) }
            if case .askBusy = f.press { XCTAssertEqual(f.buttonLabel, "Turn \(f.name) off", shot.name) }
        }
    }

    func testOffIsNeverSaidOverAHeldOrUnreadableLease() {
        let held = face(Screenshots.snap(view: "off", desired: "stopped") { $0.leaseHeld = true })
        XCTAssertEqual(held.row, "13")
        XCTAssertEqual(held.press, .none, "no Start into someone's lease")
        let unknown = face(Screenshots.snap(view: "off", desired: "stopped") { $0.leaseNotKnown = true })
        XCTAssertEqual(unknown.row, "16")
        XCTAssertEqual(unknown.press, .none)
    }

    /// Beta B design §4.2: a background item that is missing after setup is repaired only by hand; one the user turned
    /// off keeps "Open Login Items"; a damaged bundle (.notFound) offers nothing the app cannot do.
    func testTheBackgroundItemsStatesAfterSetup() {
        func f(_ background: BackgroundItem, expected: Bool, lang: Lang = .en) -> MainFace {
            WindowModel.face(WindowInput(snapshot: nil, background: background, registrationExpected: expected), lang: lang)
        }
        let missing = f(.notRegistered, expected: true)
        XCTAssertEqual(missing.row, "20")
        XCTAssertEqual(missing.press, .registerAgain)
        XCTAssertEqual(missing.banner?.action, .registerAgain)
        XCTAssertEqual(missing.banner?.button, "Register again")
        XCTAssertEqual(f(.notRegistered, expected: true, lang: .it).banner?.button, "Registra di nuovo")
        // Before setup finished (or once "Stop using the app" has run), not registered is not a fault: no repair offered.
        XCTAssertEqual(f(.notRegistered, expected: false).row, "16")
        XCTAssertNotEqual(f(.notRegistered, expected: false).press, .registerAgain)
        let damaged = f(.notFound, expected: true)
        XCTAssertEqual(damaged.row, "19")
        XCTAssertEqual(damaged.title, "This copy of the app is damaged")
        XCTAssertNil(damaged.banner)
        XCTAssertNotEqual(damaged.press, .registerAgain)
        // Turned off by the user: the user's choice stands; only System Settings is offered.
        XCTAssertEqual(f(.requiresApproval, expected: true).press, .openLoginItems)
    }

    // MARK: Stop using the app (Beta B design §7.1)

    func testLeavingFacesSayWhereTheLeaveIs() {
        func f(_ s: Snapshot?, _ leave: LeaveFace, background: BackgroundItem = .enabled, lang: Lang = .en) -> MainFace {
            WindowModel.face(WindowInput(snapshot: s, background: background, leave: leave), lang: lang)
        }
        let on = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)
        // While Off is asked for, the state's own face stays, with the leave's banner and its Cancel.
        let asking = f(on, LeaveFace(phase: .stopping))
        XCTAssertEqual(asking.row, "6")
        XCTAssertEqual(asking.press, .stop(instance: "i1", confirmed: false), "Off itself stays available")
        XCTAssertEqual(asking.banner?.extra.first?.action, .leaveCancel)
        XCTAssertNil(asking.banner?.button)
        // Off that did not come is said, with Try again and Cancel.
        let stuck = f(on, LeaveFace(phase: .stopping, stuck: true))
        XCTAssertEqual(stuck.banner?.action, .leaveTryAgain)
        XCTAssertEqual(stuck.banner?.text, "Bree was not turned off, so the app is still in use.")
        XCTAssertEqual(stuck.banner?.extra.first?.action, .leaveCancel)
        XCTAssertEqual(f(on, LeaveFace(phase: .stopping, stuck: true), lang: .it).banner?.text, "Bree non è stato spento, quindi l'app è ancora in uso.")
        // A face that would offer On does not while leaving.
        let off = Screenshots.snap(view: "off", desired: "running")
        XCTAssertEqual(face(off).press, .start)
        XCTAssertEqual(f(off, LeaveFace(phase: .stopping)).press, .none)
        // No starter to ask: said so.
        XCTAssertTrue(f(nil, LeaveFace(phase: .stopping, waitingForStarter: true), background: .requiresApproval).banner?.text.contains("waiting for") == true)
        // A step that could not be saved: Try again.
        XCTAssertEqual(f(on, LeaveFace(phase: .stopping, notSaved: true)).banner?.action, .leaveTryAgain)
        // Unregistering and verifying: one face, nothing to press, and no repair of the background item offered.
        for phase in [LeaveRecord.Phase.unregistering, .verifying] {
            let g = f(nil, LeaveFace(phase: phase), background: .notRegistered)
            XCTAssertEqual(g.row, "21")
            XCTAssertEqual(g.press, .none)
            XCTAssertNil(g.banner)
        }
        // Done: Off, with how to use it from Terminal and how to set the app up again.
        let done = f(nil, LeaveFace(phase: .done), background: .notRegistered)
        XCTAssertEqual(done.row, "22")
        XCTAssertEqual(done.button, .off)
        XCTAssertEqual(done.press, .none)
        XCTAssertEqual(done.banner?.action, .showLeaveResult)
        XCTAssertEqual(done.banner?.extra.first?.action, .leaveSetUpAgain)
        // Failed: what is left, Check again, and the details.
        let failed = f(nil, LeaveFace(phase: .failed, left: ["The background item is still registered."]), background: .enabled)
        XCTAssertEqual(failed.row, "23")
        XCTAssertEqual(failed.line, "The background item is still registered.")
        XCTAssertEqual(failed.banner?.action, .leaveCheckAgain)
        // Round 3, finding 2: the app cannot tell which installation the leave is for: only Cancel, with how to go on.
        let cannotTell = f(on, LeaveFace(phase: .stopping, cannotTell: true))
        XCTAssertEqual(cannotTell.banner?.action, .leaveCancel)
        XCTAssertTrue(cannotTell.banner?.text.contains("Settings › Advanced") == true)
        XCTAssertNotEqual(cannotTell.press, .start)
        // A record that cannot be read: nothing more is done, and only Check again is offered.
        let unknown = f(on, LeaveFace(phase: nil))
        XCTAssertEqual(unknown.row, "24")
        XCTAssertEqual(unknown.press, .none)
        XCTAssertEqual(unknown.banner?.action, .leaveCheckAgain)
    }

    func testOffSettlesOnlyWhenNothingRunsNothingIsPendingAndOffIsSaved() {
        let leave = LeaveRecord(phase: .stopping, started: Date(), phaseAt: Date(), executable: "/Users/matteo/.local/bin/briglia",
                                dataRoot: "/Users/matteo/.local/share/briglia")
        func settled(_ s: Snapshot?) -> Bool { LeaveRules.offSettled(s, leave: leave) }
        XCTAssertTrue(settled(Screenshots.snap(view: "off", desired: "stopped")))
        XCTAssertFalse(settled(nil))
        XCTAssertFalse(settled(Screenshots.snap(view: "off", desired: "running")), "nothing runs, but it would start again")
        // Never turned on (no choice saved, and the records readable): Off. Not readable: not known, so not Off.
        XCTAssertTrue(settled(Screenshots.snap(view: "off", desired: nil)))
        XCTAssertFalse(settled(Screenshots.snap(view: "off", desired: nil) { $0.recordsReadable = false }))
        XCTAssertFalse(settled(Screenshots.snap(view: "off", desired: "stopped") { $0.pending = .init(id: "p", kind: "stop", phase: "ending") }))
        XCTAssertFalse(settled(Screenshots.snap(view: "off", desired: "stopped") { $0.leaseHeld = true }))
        XCTAssertFalse(settled(Screenshots.snap(view: "off", desired: "stopped") { $0.leaseNotKnown = true }))
        XCTAssertFalse(settled(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true, desired: "stopped")))
        // Round 2, finding 2: only a pass that looked at the leave's own installation says anything. A pass without an
        // adoption looked at nothing (its owner and lease fields are defaults); another installation is not this one.
        XCTAssertFalse(settled(Screenshots.snap(view: "off", desired: nil) { $0.observed = false }), "looked at nothing")
        XCTAssertFalse(settled(Screenshots.snap(view: "off", desired: nil) { $0.observed = nil }), "a starter that does not say")
        XCTAssertFalse(settled(Screenshots.snap(view: "off", desired: nil) { $0.adoption = nil; $0.observed = false }))
        XCTAssertFalse(settled(Screenshots.snap(view: "off", desired: "stopped") { $0.adoption?.executable = "/opt/other/briglia" }))
        XCTAssertFalse(settled(Screenshots.snap(view: "off", desired: "stopped") { $0.adoption?.dataRoot = "/Users/matteo/other" }))
        // Round 3, finding 2: a record from before the data root was kept cannot tell which installation it is for.
        var older = leave
        older.dataRoot = nil
        XCTAssertFalse(LeaveRules.offSettled(Screenshots.snap(view: "off", desired: "stopped"), leave: older), "the path alone decides nothing")
        // Round 3, finding 1: records that cannot be read never settle Off, also with "stopped" saved (a Stop whose
        // pending record could not be read at publication is not "nothing pending").
        XCTAssertFalse(settled(Screenshots.snap(view: "off", desired: "stopped") { $0.recordsReadable = false }))
        // What is left: anything not known to be gone counts.
        XCTAssertEqual(LeaveRules.left(label: false, starter: false, briglia: false), [])
        XCTAssertEqual(LeaveRules.left(label: nil, starter: false, briglia: true), ["label?", "briglia"], "not known says so")
    }

    func testWithoutTheStarterNeitherOnNorOffIsClaimed() {
        let f = face(nil, background: .requiresApproval)
        XCTAssertEqual(f.row, "14")
        XCTAssertEqual(f.title, "Briglia cannot run in the background")
        XCTAssertFalse(f.title.contains("is off"))
        XCTAssertEqual(f.press, .openLoginItems)
        XCTAssertEqual(f.buttonLabel, "Open Login Items")
        // The others go on without it, and only the app can say so.
        XCTAssertEqual(f.line, "It is turned off in System Settings.")
        var input = WindowInput(snapshot: nil, background: .requiresApproval)
        input.othersRunning = true
        XCTAssertEqual(WindowModel.face(input, lang: .en).line,
                       "It is turned off in System Settings. Your other assistants may keep running until you restart this Mac.")
        XCTAssertEqual(WindowModel.face(input, lang: .it).line,
                       "È disattivato in Impostazioni di Sistema. Gli altri assistenti potrebbero restare in esecuzione finché non riavvii questo Mac.")
    }

    func testLeavingWithSeveralAssistantsSpeaksOfAllOfThem() {
        func f(_ leave: LeaveFace, _ lang: Lang) -> MainFace {
            WindowModel.face(WindowInput(snapshot: nil, background: .notRegistered, leave: leave), lang: lang)
        }
        let done = LeaveFace(phase: .done, others: true)
        XCTAssertEqual(f(done, .en).line, "Your assistants are off and won't start when you log in.")
        XCTAssertEqual(f(done, .it).line, "I tuoi assistenti sono spenti e non partiranno quando accedi.")
        XCTAssertEqual(f(done, .en).banner?.text, "They still work from Terminal.")
        for leave in [done, LeaveFace(phase: .stopping, others: true), LeaveFace(phase: .stopping, stuck: true, others: true)] {
            for lang in [Lang.en, .it] {
                XCTAssertFalse([f(leave, lang).line, f(leave, lang).banner?.text ?? ""].contains { $0.contains("Briglia") }, "one name alone")
                XCTAssertEqual(f(leave, lang).name, lang == .en ? "Your assistants" : "I tuoi assistenti")
            }
        }
        XCTAssertTrue(Questions.stopUsingApp(L(.en, name: "Bree"), others: true).text.hasPrefix("Your assistants will be turned off"))
        XCTAssertTrue(Questions.stopUsingApp(L(.en, name: "Bree")).text.hasPrefix("Bree will be turned off"))
    }

    func testWhatTheOwnerCouldNotReadIsNotShownAsNothingPaired() {
        var owner = Screenshots.owner(telegram: false, phones: [])
        XCTAssertEqual(face(Screenshots.snap(view: "running", owner: owner, own: true)).talk, "Not paired yet", "the control: all of it known")
        owner.telegram = nil
        owner.phonesPaired = nil
        owner.phoneSwitchSaved = nil
        owner.display.phones = nil
        let f = face(Screenshots.snap(view: "running", owner: owner, own: true))
        XCTAssertEqual(f.talk, "Not known yet")
        XCTAssertNil(f.banner, "no 'Pair' on what is not known")
        // Telegram known to be off, the phones not known: still not "nothing paired".
        owner.telegram = false
        XCTAssertEqual(face(Screenshots.snap(view: "running", owner: owner, own: true)).talk, "Not known yet")
        var stored = Screenshots.stored(telegram: false, phones: [])
        stored.phonesPaired = nil
        stored.display.phones = nil
        let off = face(Screenshots.snap(view: "off", desired: "stopped") { $0.stored = stored })
        XCTAssertNotEqual(off.talk, "Not paired yet")
        XCTAssertNil(off.banner)
    }

    func testTheCancelOfAWaitingOperationIsNeverHidden() {
        // A busy child of the starter's own with a restart that waits for it.
        let busy = face(Screenshots.snap(view: "waiting_idle", owner: Screenshots.owner(task: true), own: true) {
            $0.pending = .init(id: "r", kind: "restart", phase: "handover", whenIdle: true, decision: "busy", targetOwned: true)
        })
        XCTAssertEqual(busy.row, "5")
        XCTAssertEqual(busy.line, "Restarts when it is idle.")
        XCTAssertEqual(busy.lineAction?.action, .cancel(id: "r"))
        // A hand-over asked of a Briglia that does not answer now: nothing to press but its Cancel.
        let silent = face(Screenshots.snap(view: "did_not_answer") {
            $0.leaseHeld = true
            $0.pending = .init(id: "m", kind: "move", phase: "handover", targetOwned: false)
        })
        XCTAssertEqual(silent.press, .none, "not an Off for the Briglia the user asked to move")
        XCTAssertEqual(silent.lineAction?.action, .cancel(id: "m"))
        // The same while it still answers status and not the request.
        let unanswered = face(Screenshots.snap(view: "did_not_answer", owner: Screenshots.owner(kind: "terminal_chat"), established: false) {
            $0.pending = .init(id: "m", kind: "move", phase: "handover", targetOwned: false)
        })
        XCTAssertEqual(unanswered.line, "Bree did not answer.")
        XCTAssertEqual(unanswered.lineAction?.action, .cancel(id: "m"))
        // Once cancelling, no second Cancel.
        let cancelling = face(Screenshots.snap(view: "did_not_answer") {
            $0.leaseHeld = true
            $0.pending = .init(id: "m", kind: "move", phase: "handover", cancelling: true, targetOwned: false)
        })
        XCTAssertNil(cancelling.lineAction)
    }

    func testAnOlderBrigliaIsRunningAndNotManaged() {
        let old = Screenshots.snap(view: "one_moment", desired: "stopped") { $0.leaseHeld = true; $0.ownerOutdated = true; $0.stored = nil }
        XCTAssertEqual(face(old).title, "Briglia is running")
        XCTAssertEqual(face(old).press, .none)
        XCTAssertEqual(face(old, since: 120).row, "12", "it does not become 'not answering': it answers, and does not know the question")
    }

    func testNoMoreThanFourCharactersOfAKeyAreEverKept() {
        let o = Screenshots.owner(last4: "sk-very-long-secret-key-1234")
        XCTAssertEqual(o.email?.last4, "1234")
    }

    // MARK: review round 4

    func testTheWaitForTheOtherAssistantsOffersOnlyWhatWorks() {
        func waiting(_ kind: String, _ phase: String, owned: Bool? = nil) -> MainFace {
            face(Screenshots.snap(view: "needs_attention", detail: "assistants", desired: "stopped") {
                $0.pending = .init(id: "p1", kind: kind, phase: phase, targetOwned: owned)
            })
        }
        // Nobody was asked for anything yet: a cancel withdraws it.
        XCTAssertEqual(waiting("move", "handover", owned: false).banner?.action, .cancel(id: "p1"))
        XCTAssertEqual(waiting("stop", "recorded", owned: false).banner?.action, .cancel(id: "p1"))
        // The Briglia in Terminal has already left, or a start is on its way: a cancel would do nothing; the way out is Off.
        XCTAssertEqual(waiting("move", "starting", owned: false).banner?.action, .stop(instance: nil, confirmed: false))
        XCTAssertEqual(waiting("start", "starting").banner?.action, .stop(instance: nil, confirmed: false))
        XCTAssertFalse(waiting("move", "starting", owned: false).banner!.text.contains("Nothing was changed"))
        // Review round 5 (note): an Off that was already sent cannot be asked for again, and is not withdrawn here.
        // No button is offered that the starter would not act on; the line says that it goes on by itself.
        for owned in [false, true] {
            let sent = waiting("stop", "sent", owned: owned)
            XCTAssertEqual(sent.banner?.action, .showDetails)
            XCTAssertTrue(sent.line.contains("as soon as it can check"), sent.line)
        }
        XCTAssertEqual(waiting("stop", "recorded", owned: true).banner?.action, .showDetails, "nor one that is recorded for Briglia's own child")
    }

    /// Review round 5, B1: after a crash the starter starts Briglia again by itself; no operation is pending then.
    /// When that start waits for the tool folders, the way out is Off, exactly as for a start the user asked for.
    func testAnAutomaticRestartThatWaitsForTheToolFoldersOffersOff() {
        let restart = face(Screenshots.snap(view: "starting", desired: "running") { $0.lastError = "tool_folders" })
        XCTAssertTrue(restart.line.contains("tool folders"))
        XCTAssertEqual(restart.banner?.action, .stop(instance: nil, confirmed: false), "not a Try again that changes nothing")
        // Nothing is trying: the saved choice is Off, and a start was refused. There is nothing to turn off.
        let refused = face(Screenshots.snap(view: "off", desired: "stopped") { $0.lastError = "tool_folders" })
        XCTAssertEqual(refused.banner?.action, .retry)
    }

    /// Isolation review round 3: a lab or tester build whose own folder became a link acts on nothing. The window
    /// says so (not "could not read its records") and offers the details, where the starter names the folder.
    func testAFolderThatBecameALinkIsNamedAsSuch() {
        let snap = Screenshots.snap(view: "needs_attention", detail: "root") { $0.recordsReadable = false; $0.lastError = "root" }
        let en = face(snap)
        XCTAssertEqual(en.row, "2")
        XCTAssertTrue(en.line.contains("through a link"), en.line)
        XCTAssertEqual(en.banner?.action, .showDetails)
        XCTAssertTrue(face(snap, lang: .it).line.contains("collegamento"))
    }

    /// The virtual Mac's first install: the Briglia the app started waited, frozen, on macOS's question about the
    /// Documents folder, and the window said only "did not start". While the app has no answer of its own and full
    /// access does not cover it, that question is the likely cause, and the app can ask it itself.
    func testAStartThatDoesNotAnswerNamesTheDocumentsQuestion() {
        let held = Screenshots.snap(view: "needs_attention", detail: "not_ready") { $0.launch = .init(phase: "ended", hold: "not_ready") }
        func face(_ s: Snapshot, since: Int = 0, documents: DocumentsAccess, full: Bool = false, lang: Lang = .en) -> MainFace {
            WindowModel.face(WindowInput(snapshot: s, sameViewFor: since, documents: documents, fullAccess: full), lang: lang)
        }
        let open = face(held, documents: .unknown)
        XCTAssertEqual(open.row, "2")
        XCTAssertTrue(open.line.contains("Documents folder"), open.line)
        XCTAssertEqual(open.banner?.action, .allowDocuments)
        XCTAssertEqual(open.banner?.extra.map(\.action), [.retry, .showDetails], "Try again stays available")
        XCTAssertTrue(face(held, documents: .unknown, lang: .it).line.contains("cartella Documenti"))
        // The question is on the screen: nothing to press but the answer itself.
        let asking = face(held, documents: .asking)
        XCTAssertTrue(asking.line.contains("Documents folder"))
        XCTAssertNil(asking.banner?.button)
        // Answered, or covered by full access: the Documents folder is not the cause, and the window says what it always said.
        for f in [face(held, documents: .allowed), face(held, documents: .refused), face(held, documents: .unknown, full: true)] {
            XCTAssertEqual(f.line, "Bree did not start.")
            XCTAssertEqual(f.banner?.action, .retry)
        }
        // It had been running and then went silent: it did start. The way out is the same.
        var silent = held
        silent.launch?.answered = true
        XCTAssertEqual(face(silent, documents: .allowed).line, "Bree did not answer.")
        XCTAssertEqual(face(silent, documents: .allowed, lang: .it).line, "Bree non ha risposto.")
        XCTAssertEqual(face(silent, documents: .allowed).banner, face(held, documents: .allowed).banner)
        // Still starting after 20 seconds: the same question, while it is still open.
        let starting = Screenshots.snap(view: "starting") { $0.launch = .init(phase: "running") }
        XCTAssertEqual(face(starting, since: 5, documents: .unknown).line, "", "not at once: a start takes a moment")
        let long = face(starting, since: 25, documents: .unknown)
        XCTAssertEqual(long.row, "7")
        XCTAssertTrue(long.line.contains("Documents folder"), long.line)
        XCTAssertEqual(long.banner?.action, .allowDocuments)
        XCTAssertEqual(long.press, .stop(instance: nil, confirmed: false), "Off stays the way out")
        XCTAssertEqual(face(starting, since: 25, documents: .allowed).line, "Bree is taking longer than usual to start.", "another reason, or none")
    }

    /// An Off that does not come to its end says what helps, instead of "Turning off…" for ever.
    func testAnOffThatTakesLongSaysWhatHelps() {
        var ending = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)
        ending.pending = .init(id: "off", kind: "stop", phase: "sent", targetOwned: true)
        func input(_ seconds: Int, _ s: Snapshot) -> WindowInput {
            var i = WindowInput(snapshot: s)
            i.endingFor = seconds
            return i
        }
        let usual = WindowModel.face(input(59, ending), lang: .en), long = WindowModel.face(input(60, ending), lang: .en)
        XCTAssertEqual(usual.row, "3")
        XCTAssertNil(usual.banner)
        XCTAssertEqual(long.row, "3")
        XCTAssertEqual(long.banner?.text, "This is taking longer than usual. If it stays, restart this Mac.")
        XCTAssertEqual(long.banner?.action, .showDetails)
        XCTAssertEqual(WindowModel.face(input(60, ending), lang: .it).banner?.text, "Ci vuole più del solito. Se resta così, riavvia questo Mac.")
        // An Off that did not get an answer keeps its own way out.
        ending.view = "did_not_answer"
        XCTAssertEqual(WindowModel.face(input(90, ending), lang: .en).banner?.action, .turnOffAnyway(id: "off"))
    }

    /// The time counts from the Off, not from the state before it, and a new Off starts again.
    func testTheTimeOfAnOffStartsWithIt() {
        let clock = UpdateWindowTests.Clock()
        var o = AppOutside(send: { _, _ in })
        o.now = { clock.now }
        let m = AppModel(outside: o)
        m.lang = .en
        m.background = .enabled
        let on = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)
        var ending = on
        ending.pending = .init(id: "off", kind: "stop", phase: "sent", targetOwned: true)
        m.take(on)
        clock.now.addTimeInterval(3600)
        m.take(ending)
        XCTAssertEqual(m.face.row, "3")
        XCTAssertNil(m.face.banner)
        clock.now.addTimeInterval(61)
        m.take(ending)
        XCTAssertEqual(m.face.banner?.action, .showDetails)
        m.take(on)
        clock.now.addTimeInterval(5)
        m.take(ending)
        XCTAssertNil(m.face.banner)
    }

    /// The CLI's own look at Documents › Briglia (`landing` in host_status, CLI 0.2.76): said on the On row, with the
    /// way to fix it; only for the app's own Briglia (another owner's answer is another app's).
    func testTheLandingFolderAsTheAppsOwnBrigliaFoundIt() {
        func on(_ landing: String?, kind: String = "host", own: Bool = true) -> Snapshot {
            Screenshots.snap(view: own ? "running" : "another_owner", owner: Screenshots.owner(kind: kind, landing: landing), own: own,
                             desired: own ? "running" : "stopped")
        }
        func face(_ s: Snapshot, documents: DocumentsAccess = .unknown, full: Bool = false, lang: Lang = .en) -> MainFace {
            WindowModel.face(WindowInput(snapshot: s, documents: documents, fullAccess: full), lang: lang)
        }
        let waiting = face(on("waiting"))
        XCTAssertEqual(waiting.row, "6")
        XCTAssertEqual(waiting.banner?.action, .allowDocuments, "macOS is asking: the app asks in front, the same question")
        XCTAssertTrue(waiting.banner?.text.contains("projects it works on") == true)
        XCTAssertTrue(face(on("waiting"), lang: .it).banner?.text.contains("cartella Documenti") == true)
        let asking = face(on("waiting"), documents: .asking)
        XCTAssertNil(asking.banner?.button, "the question is on the screen: nothing to press but its answer")
        let refused = face(on("not_allowed"))
        XCTAssertEqual(refused.banner?.action, .openDocumentsSettings)
        XCTAssertTrue(refused.banner?.text.contains("off and on again") == true, "macOS may apply the change only to a new start")
        let quiet: [Action?] = [.allowDocuments, .openDocumentsSettings]
        for f in [face(on("available")), face(on(nil)), face(on("not_known")), face(on("elsewhere")), face(on("waiting"), full: true)] {
            XCTAssertFalse(quiet.contains(f.banner?.action), "available, not known, unknown, or covered by full access: nothing is said")
        }
        // After setup with less access (the usual path): the question on the screen comes first; a refusal is
        // covered by the standing "Give access" (full access is the recommended fix, and covers Documents too).
        func less(_ landing: String) -> Snapshot {
            Screenshots.snap(view: "running", owner: Screenshots.owner(landing: landing), own: true, permissions: "less")
        }
        XCTAssertEqual(face(less("waiting")).banner?.action, .allowDocuments, "the question on the screen is explained first")
        XCTAssertEqual(face(less("not_allowed")).banner?.action, .giveAccess)
        XCTAssertEqual(face(less("available")).banner?.action, .giveAccess)
        // A Briglia the app did not start (a user LaunchAgent, say): what it found is its own answer, which the
        // app cannot change.
        let outside = face(on("not_allowed", kind: "terminal_daemon", own: false))
        XCTAssertEqual(outside.row, "11")
        XCTAssertFalse(quiet.contains(outside.banner?.action))
    }

    func testAStartThatWaitsForTheToolFoldersSaysSo() {
        let waiting = face(Screenshots.snap(view: "starting") {
            $0.lastError = "tool_folders"
            $0.pending = .init(id: "s1", kind: "start", phase: "starting")
        })
        XCTAssertEqual(waiting.row, "2")
        XCTAssertTrue(waiting.line.contains("tool folders"))
        XCTAssertEqual(waiting.banner?.action, .stop(instance: nil, confirmed: false))
    }

    func testAdvancedTerminalProgramsSummaryInBothLanguages() {
        var state = SettingsState(pane: .advanced, name: "Bree")
        func summary(_ lang: Lang) -> String {
            SettingsView(state: state, lang: lang).terminalProgramsSummary
        }
        XCTAssertEqual(summary(.en), "Bree looks for programs in the standard folders.")
        XCTAssertEqual(summary(.it), "Bree cerca i programmi nelle cartelle standard.")

        var folders = ToolFolders()
        folders.shell.entries = [.init(p: "/usr/bin", e: true)]
        state.toolFolders = folders
        XCTAssertEqual(summary(.en), "Bree uses the same programs you have in Terminal (1 folder).")
        XCTAssertEqual(summary(.it), "Bree usa gli stessi programmi che hai nel Terminale (1 cartella).")

        folders.ran.from = "live"
        folders.ran.entries = [.init(p: "/opt/homebrew/bin", e: true), .init(p: "/usr/local/bin", e: true)]
        state.toolFolders = folders
        XCTAssertEqual(summary(.en), "Bree uses the same programs you have in Terminal (3 folders).")
        XCTAssertEqual(summary(.it), "Bree usa gli stessi programmi che hai nel Terminale (3 cartelle).")
    }
}
