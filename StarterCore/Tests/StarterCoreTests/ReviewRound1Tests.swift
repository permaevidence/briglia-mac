import XCTest
@testable import StarterCore

/// The cases of implementation review round 1: transitions between two observations.
final class ReviewRound1Tests: XCTestCase {
    private func world(_ records: Records, _ obs: Observations) -> World { World(records: records, obs: obs) }
    private let terminalStatus = HostStatus(instanceID: "t", pid: terminal.pid, startTime: terminal.startTime, ownerKind: .terminalChat,
                                            telegram: true, phoneSwitchSaved: true)
    private func outsideTarget() -> Target { Target(process: terminal, instanceID: "t", owned: false) }
    private func ownTarget() -> Target { Target(process: child, instanceID: "i1", owned: true) }
    private func record(_ r: RequestResult, file: StaticString = #filePath, line: UInt = #line) -> PendingOperation {
        if case .record(let op) = r { return op }
        XCTFail("not recorded: \(r)", file: file, line: line)
        return PendingOperation(id: "missing", kind: .start, phase: .starting, counterAtRecord: -1, at: -1)
    }
    private func writesIntent(_ r: PassResult) -> Bool {
        r.effects.contains { if case .writeIntent = $0 { return true } else { return false } }
    }
    private func cancels(_ r: PassResult) -> Bool {
        r.effects.contains { if case .sendQuitCancel = $0 { return true } else { return false } }
    }

    // MARK: 1 — a Stop never reaches further than the press

    func testAConditionalOffOnASilentChildStaysConditional() {
        let records = Records(adoption: .value(adopted(established: true)), launch: .value(running(counter: 3)))
        // The window showed instance i1, idle. A task starts and `host_status` times out.
        var obs = Observations(now: 10, intent: intent(.running, 3), recorded: .alive(stopped: false), boot: "b1")
        obs.ownInstance = "i1"                                            // this starter saw this launch answer as i1
        let op = record(Requests.stop(instance: "i1", condition: .idle, records, obs, fresh: fresh()))
        XCTAssertEqual(op.target, ownTarget())
        XCTAssertEqual(op.condition, .idle, "the user did not confirm anything")
        var w = world(Records(adoption: records.adoption, launch: records.launch, pending: .value(op)), obs)
        var sent: [Effect] = []
        for t in 10 ..< 60 {
            w.obs.now = t
            let r = w.pass()
            XCTAssertFalse(writesIntent(r), "no intent before the CLI decided")
            XCTAssertEqual(r.forced, [], "no forced path for a conditional Off")
            sent += r.quits
            if t > 45 { XCTAssertEqual(r.view, .didNotAnswer) }
        }
        XCTAssertFalse(sent.isEmpty)
        for e in sent { if case .sendQuit(_, _, _, let condition) = e { XCTAssertEqual(condition, .idle) } }
        // The request reaches the busy child: the question, nothing lost.
        w.records.pending = .value(Requests.decision(.busy, attempt: w.records.pending.must.mustAttempt.id, w.records.pending.must))
        XCTAssertEqual(w.pass().view, .busyAsk)
        XCTAssertEqual(w.obs.intent, intent(.running, 3))
    }

    func testAnOffOnASilentBrigliaInTerminalIsNotGuessed() {
        let records = Records(adoption: .value(adopted(established: true)))
        let obs = Observations(now: 10, intent: intent(.stopped, 3), boot: "b1")
        XCTAssertEqual(Requests.stop(instance: "t", condition: .idle, records, obs, fresh: fresh()), .refused(.stale))
        XCTAssertEqual(Requests.stop(instance: "t", condition: .confirmed, records, obs, fresh: fresh()), .refused(.stale))
    }

    func testAnOffPressedWhileNothingAnsweredNeverReachesABrigliaInTerminal() {
        // A backoff: intent running, the last launch ended. The user presses Off on "starting again".
        let records = Records(adoption: .value(adopted(established: true)), launch: .value(ended(counter: 3)))
        // Before the request is handled, a Briglia was started in Terminal and answers.
        var obs = Observations(now: 10, intent: intent(.running, 3), answering: terminalStatus, boot: "b1")
        let op = record(Requests.stop(instance: nil, condition: .confirmed, records, obs, fresh: fresh()))
        XCTAssertNil(op.target, "it cancels the restart; the Briglia in Terminal is not its target")
        var w = world(Records(adoption: records.adoption, launch: records.launch, pending: .value(op)), obs)
        for t in 10 ..< 30 {
            w.obs.now = t
            let r = w.pass()
            XCTAssertEqual(r.quits, [])
            XCTAssertEqual(r.forced, [])
        }
        XCTAssertEqual(w.obs.intent.value?.desired, .stopped)
        XCTAssertEqual(w.records.pending, .absent)
        // With nothing of the starter's to stop, the same press is refused and shows who runs.
        obs.intent = intent(.stopped, 4)
        XCTAssertEqual(Requests.stop(instance: nil, condition: .confirmed, Records(adoption: records.adoption), obs, fresh: fresh()),
                       .refused(.anotherOwner))
    }

    func testAnOffOnStartingReachesTheChildThatBecameReady() {
        let records = Records(adoption: .value(adopted(established: true)), launch: .value(running(counter: 3)))
        let obs = Observations(now: 10, intent: intent(.running, 3), recorded: .alive(stopped: false), answering: hosted(), boot: "b1")
        XCTAssertEqual(record(Requests.stop(instance: nil, condition: .confirmed, records, obs, fresh: fresh())).target, ownTarget())
    }

    // MARK: 2 — an accepted request and an unresolved one are different things

    private func handoverOp(_ kind: OperationKind, decision: QuitDecision?, cancelling: Bool) -> PendingOperation {
        PendingOperation(id: "m1", kind: kind, phase: .handover, counterAtRecord: 3, cancelling: cancelling, target: outsideTarget(),
                         attempt: Attempt(id: "a1", seq: 5, decision: decision), at: 0, acknowledged: true)
    }

    func testACancelThatLearnsOfTheAcceptanceLetsTheMoveGoOn() {
        let adoption = Stored.value(adopted())
        let gone = Observations(now: 20, intent: intent(.stopped, 3), target: .gone, facts: telegramPaired, boot: "b1")
        // The move was accepted, its reply lost; Cancel got `accepted`. Terminal closes: the assistant starts as promised.
        var w = world(Records(adoption: adoption, pending: .value(handoverOp(.move, decision: .accepted, cancelling: true))), gone)
        _ = w.pass()
        XCTAssertEqual(w.records.pending.must.phase, .starting)
        XCTAssertFalse(w.records.pending.must.cancelling)
        var launched = false
        for _ in 0 ..< 4 { if !w.pass().launches.isEmpty { launched = true } }
        XCTAssertTrue(launched)
        // Telegram: the session follows.
        w = world(Records(adoption: adoption, pending: .value(handoverOp(.telegram, decision: .accepted, cancelling: true))), gone)
        _ = w.pass()
        XCTAssertEqual(w.records.pending.must.phase, .session)
        // Unresolved while cancelling: the user's last word was "do not". Nothing starts.
        w = world(Records(adoption: adoption, pending: .value(handoverOp(.move, decision: nil, cancelling: true))), gone)
        let r = w.pass()
        XCTAssertEqual(w.records.pending, .absent)
        XCTAssertEqual(r.launches, [])
        XCTAssertFalse(writesIntent(r))
        // A pairing whose window was closed: Terminal is off, and the pairing launch is not made, accepted or not.
        for decision in [QuitDecision.accepted, nil] {
            w = world(Records(adoption: adoption, pending: .value(handoverOp(.pairing, decision: decision, cancelling: true))), gone)
            XCTAssertEqual(w.pass().view, .pairingCancelled)
            XCTAssertEqual(w.records.pending, .absent)
        }
    }

    func testAnOutsideOffKnownToBeAcceptedIsRecordedAlsoAfterACancel() {
        func op(_ decision: QuitDecision?, cancelling: Bool) -> PendingOperation {
            PendingOperation(id: "s1", kind: .stop, phase: .sent, counterAtRecord: 3, cancelling: cancelling, target: outsideTarget(),
                             condition: .idle, attempt: Attempt(id: "a1", seq: 5, decision: decision), at: 0)
        }
        let adoption = Stored.value(adopted(established: true))
        let gone = Observations(now: 20, intent: intent(.running, 3), target: .gone, boot: "b1")
        // The cancel learned the Off was accepted: without `stopped` the starter would bring Briglia back.
        var w = world(Records(adoption: adoption, pending: .value(op(.accepted, cancelling: true))), gone)
        _ = w.pass()
        XCTAssertEqual(w.obs.intent.value?.desired, .stopped)
        XCTAssertEqual(w.pass().launches, [])
        // Unresolved while cancelling: nothing is written.
        w = world(Records(adoption: adoption, pending: .value(op(nil, cancelling: true))), gone)
        XCTAssertFalse(writesIntent(w.pass()))
        XCTAssertEqual(w.records.pending, .absent)
        // A known acceptance is recorded at once, while the owner is still shutting down (§6.4).
        var alive = gone
        alive.target = .alive(stopped: false)
        alive.answering = terminalStatus
        w = world(Records(adoption: adoption, pending: .value(op(.accepted, cancelling: false))), alive)
        _ = w.pass()
        XCTAssertEqual(w.obs.intent.value?.desired, .stopped)
        _ = w.pass()
        XCTAssertEqual(w.records.pending, .absent)
        // `closing` is someone else's shutdown: it waits for the process.
        w = world(Records(adoption: adoption, pending: .value(op(.closing, cancelling: false))), alive)
        XCTAssertFalse(writesIntent(w.pass()))
        XCTAssertEqual(w.records.pending.must.phase, .sent)
    }

    func testAnOwnStopGoneWhileItsCancelWasUnresolvedWritesNothing() {
        func op(cancelling: Bool) -> PendingOperation {
            PendingOperation(id: "s1", kind: .stop, phase: .sent, counterAtRecord: 3, cancelling: cancelling, target: ownTarget(),
                             condition: .idle, attempt: Attempt(id: "a1", seq: 5), at: 0)
        }
        let adoption = Stored.value(adopted(established: true))
        let gone = Observations(now: 20, intent: intent(.running, 3), recorded: .gone, boot: "b1")
        var w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(op(cancelling: true))), gone)
        // The pass first notes the ended launch; the operation's rule follows.
        for _ in 0 ..< 3 { XCTAssertFalse(writesIntent(w.pass())) }
        XCTAssertEqual(w.records.pending, .absent)
        XCTAssertEqual(w.obs.intent, intent(.running, 3))
        // The intent file carries the attempt: the CLI accepted, the cancel came too late.
        var carried = gone
        carried.intent = intent(.stopped, 4, by: "a1", writer: "cli")
        w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(op(cancelling: true))), carried)
        for _ in 0 ..< 4 { _ = w.pass() }
        // It ends as an accepted Stop (what is left is the sweep, which this small driver does not carry out).
        XCTAssertEqual(w.records.pending.must.phase, .ending)
        XCTAssertEqual(w.obs.intent, carried.intent)
    }

    // MARK: 3 — the pairing hand-over under §7.2 and §7.3

    private func pairingHandover(attempt: Attempt?) -> PendingOperation {
        PendingOperation(id: "p1", kind: .pairing, phase: .handover, counterAtRecord: 3, target: outsideTarget(), attempt: attempt, at: 0, acknowledged: true)
    }

    func testAnAppThatIsGoneWithdrawsThePairingHandover() {
        var obs = Observations(now: 0, intent: intent(.stopped, 3), target: .alive(stopped: false), answering: terminalStatus, boot: "b1")
        obs.heartbeatAge = 0                                 // the window is open
        var w = world(Records(adoption: .value(adopted()), pending: .value(pairingHandover(attempt: Attempt(id: "a1", seq: 5)))), obs)
        XCTAssertFalse(w.pass().quits.isEmpty, "with the app alive the hand-over is asked for")
        // No heartbeat for more than ten seconds: the request to the Briglia in Terminal is withdrawn, never sent again.
        w.obs.now = 11
        w.obs.heartbeatAge = 11
        _ = w.pass()
        XCTAssertTrue(w.records.pending.must.cancelling)
        var cancelled = false
        for t in 12 ..< 40 {
            w.obs.now = t
            let r = w.pass()
            XCTAssertEqual(r.quits, [], "no quit after the app is gone")
            if cancels(r) { cancelled = true }
        }
        XCTAssertTrue(cancelled)
        // With its heartbeat, the hand-over goes on.
        w = world(Records(adoption: .value(adopted()), pending: .value(pairingHandover(attempt: Attempt(id: "a1", seq: 5)))), obs)
        for t in 0 ..< 30 {
            w.obs.now = t
            w.obs.heartbeatAge = 0                       // a heartbeat arrives every second
            _ = w.pass()
            XCTAssertFalse(w.records.pending.must.cancelling)
        }
    }

    func testANewerDecisionWithdrawsThePairingHandoverAndLaunch() {
        // A Stop of the same value, one generation on (the browser's pill over an existing `stopped`).
        let newer = intent(.stopped, 4, by: "pill", writer: "cli")
        let obs = Observations(now: 0, intent: newer, target: .alive(stopped: false), answering: terminalStatus, boot: "b1")
        var w = world(Records(adoption: .value(adopted()), pending: .value(pairingHandover(attempt: Attempt(id: "a1", seq: 5)))), obs)
        let r = w.pass()
        XCTAssertEqual(r.quits, [])
        XCTAssertTrue(w.records.pending.must.cancelling)
        // Before anything was asked of anyone: cleared.
        w = world(Records(adoption: .value(adopted()), pending: .value(pairingHandover(attempt: nil))), obs)
        _ = w.pass(); _ = w.pass()
        XCTAssertEqual(w.records.pending, .absent)
        // In `launching`: no launch.
        let launching = PendingOperation(id: "p1", kind: .pairing, phase: .launching, counterAtRecord: 3, at: 0, acknowledged: true)
        var free = Observations(now: 0, intent: newer, facts: Facts(telegram: false, phonesPaired: 0, phoneSwitchSaved: true), boot: "b1")
        w = world(Records(adoption: .value(adopted()), pending: .value(launching)), free)
        XCTAssertEqual(w.pass().launches, [])
        XCTAssertEqual(w.records.pending, .absent)
        // The same record with nothing newer, and the window heard from, does launch (the control).
        free.intent = intent(.stopped, 3)
        free.heartbeatAge = 0
        w = world(Records(adoption: .value(adopted()), pending: .value(launching)), free)
        XCTAssertFalse(w.pass().launches.isEmpty)
    }

    // MARK: 4 and 9 — a failed generation write, and a forced end that goes on

    func testAConfirmedStopWhoseCLICannotStoreItsGenerationGoesOnByTheForcedPath() {
        let adoption = Stored.value(adopted(established: true))
        let stop = PendingOperation(id: "s1", kind: .stop, phase: .sent, counterAtRecord: 3, target: ownTarget(), condition: .confirmed,
                                    attempt: Attempt(id: "a1", seq: 5, decision: .intentWriteFailed), at: 0)
        let obs = Observations(now: 5, intent: intent(.stopped, 4, by: "s1"), recorded: .alive(stopped: false), answering: hosted(), boot: "b1")
        var w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(stop)), obs)
        XCTAssertEqual(w.pass().forced, [.forcedEnd(child)])
        XCTAssertEqual(w.records.pending.must.forced, true)
        // Every later pass continues it: the driver's second step is not kept waiting for another limit.
        for t in 6 ..< 12 {
            w.obs.now = t
            XCTAssertEqual(w.pass().forced, [.forcedEnd(child)])
        }
        // A conditional one asks instead, and nothing is forced.
        var idle = stop
        idle.condition = .idle
        var asked = obs
        asked.intent = intent(.running, 3)
        w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(idle)), asked)
        let r = w.pass()
        XCTAssertEqual(r.view, .couldNotSave)
        XCTAssertEqual(r.forced, [])
    }

    func testAForcedEndAfterSilenceGoesOnAtEveryPass() {
        let stop = PendingOperation(id: "s1", kind: .stop, phase: .sent, counterAtRecord: 3, target: ownTarget(), condition: .confirmed,
                                    attempt: Attempt(id: "a1", seq: 5), at: 0)
        let obs = Observations(now: 0, intent: intent(.stopped, 4, by: "s1"), recorded: .alive(stopped: false), boot: "b1")
        var w = world(Records(adoption: .value(adopted(established: true)), launch: .value(running(counter: 3)), pending: .value(stop)), obs)
        var first: Int?
        for t in 0 ..< 60 {
            w.obs.now = t
            let forced = !w.pass().forced.isEmpty
            if forced, first == nil { first = t }
            if let first, t > first { XCTAssertTrue(forced, "pass at \(t): the forced end is continued") }
        }
        XCTAssertEqual(first, Starter.silenceLimit)
    }

    // MARK: 5 — a supervisor at the decision, and what is not known

    func testASupervisorThatStartsAfterTheRequestStopsTheNextQuit() {
        let stop = PendingOperation(id: "s1", kind: .stop, phase: .sent, counterAtRecord: 3, target: outsideTarget(), condition: .idle,
                                    attempt: Attempt(id: "a1", seq: 5), at: 0)
        var obs = Observations(now: 5, intent: intent(.stopped, 3), target: .alive(stopped: false), answering: terminalStatus, boot: "b1",
                               supervisor: true)
        var w = world(Records(adoption: .value(adopted(established: true)), pending: .value(stop)), obs)
        let r = w.pass()
        XCTAssertEqual(r.quits, [])
        XCTAssertEqual(r.view, .supervised)
        XCTAssertEqual(w.records.pending, .absent)
        // The same for a hand-over, and "not known" waits without asking anything.
        let move = PendingOperation(id: "m1", kind: .move, phase: .handover, counterAtRecord: 3, target: outsideTarget(),
                                    attempt: Attempt(id: "a1", seq: 5), at: 0)
        w = world(Records(adoption: .value(adopted(established: true)), pending: .value(move)), obs)
        XCTAssertEqual(w.pass().quits, [])
        XCTAssertEqual(w.records.pending, .absent)
        obs.supervisor = false
        obs.supervisorNotKnown = true
        w = world(Records(adoption: .value(adopted(established: true)), pending: .value(move)), obs)
        let waiting = w.pass()
        XCTAssertEqual(waiting.effects, [])
        XCTAssertEqual(waiting.view, .notKnown)
        // A Stop of the starter's own child is its own business and goes on.
        let own = PendingOperation(id: "s2", kind: .stop, phase: .sent, counterAtRecord: 3, target: ownTarget(), condition: .confirmed,
                                   attempt: Attempt(id: "a2", seq: 6), at: 0)
        var mine = Observations(now: 5, intent: intent(.stopped, 4, by: "s2"), recorded: .alive(stopped: false), answering: hosted(), boot: "b1",
                                supervisor: true)
        mine.supervisorNotKnown = true
        w = world(Records(adoption: .value(adopted(established: true)), launch: .value(running(counter: 3)), pending: .value(own)), mine)
        XCTAssertFalse(w.pass().quits.isEmpty)
    }

    func testNothingIsLaunchedOnWhatIsNotKnown() {
        let records = Records(adoption: .value(adopted(established: true)))
        var obs = Observations(now: 5, intent: intent(.running, 3), boot: "b1")
        var w = world(records, obs)
        XCTAssertFalse(w.pass().launches.isEmpty, "the control: with everything known it launches")
        obs.supervisorNotKnown = true
        w = world(records, obs)
        XCTAssertEqual(w.pass(), PassResult([], .notKnown))
        obs.supervisorNotKnown = false
        obs.leaseNotKnown = true
        w = world(records, obs)
        XCTAssertEqual(w.pass(), PassResult([], .notKnown))
    }

    // MARK: 13 — "off" and a start need the lease to be free

    func testOffIsNotClaimedAndNoStartIsRecordedIntoAHeldLease() {
        let records = Records(adoption: .value(adopted(established: true)))
        var obs = Observations(now: 5, intent: intent(.stopped, 3), leaseHeld: true, leaseLabel: "chat", boot: "b1")
        var w = world(records, obs)
        XCTAssertEqual(w.pass().view, .oneMoment(leaseLabel: "chat"))
        XCTAssertEqual(Requests.start(records, obs, fresh: fresh()), .refused(.oneMoment(leaseLabel: "chat")))
        obs.leaseHeld = false
        obs.leaseNotKnown = true
        w = world(records, obs)
        XCTAssertEqual(w.pass().view, .notKnown)
        XCTAssertEqual(Requests.start(records, obs, fresh: fresh()), .refused(.notKnown))
        // A start that was recorded just before the holder appeared writes no running intent into its lease.
        let start = PendingOperation(id: "st", kind: .start, phase: .starting, counterAtRecord: 3, at: 0)
        obs.leaseNotKnown = false
        obs.leaseHeld = true
        w = world(Records(adoption: records.adoption, pending: .value(start)), obs)
        for _ in 0 ..< 3 { XCTAssertFalse(writesIntent(w.pass())) }
        XCTAssertEqual(w.obs.intent, intent(.stopped, 3))
        // The holder turns out to be a Briglia in Terminal: the start is dropped, nothing was decided.
        w.obs.leaseHeld = true
        w.obs.answering = terminalStatus
        XCTAssertEqual(w.pass().view, .anotherOwner)
        XCTAssertEqual(w.records.pending, .absent)
        XCTAssertEqual(w.obs.intent, intent(.stopped, 3))
    }
}
