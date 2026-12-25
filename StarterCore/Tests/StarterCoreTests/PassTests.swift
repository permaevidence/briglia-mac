import XCTest
@testable import StarterCore

func ownStop(_ condition: StopCondition, counter: Int = 7) -> PendingOperation {
    PendingOperation(id: "X", kind: .stop, phase: .recorded, counterAtRecord: counter,
                     target: Target(process: child, instanceID: "i1", owned: true), condition: condition, at: 0)
}

/// §5.3, §6 and §7.2 `start`, including the decisive cases of the design's §18 and §19.
final class PassTests: XCTestCase {
    func startOp(_ id: String = "S", at counter: Int = 0) -> PendingOperation {
        PendingOperation(id: id, kind: .start, phase: .starting, counterAtRecord: counter, at: 0)
    }

    func testUnreadableRecordsNeverLaunchOrSignal() {
        var w = World(records: Records(adoption: .value(adopted()), launch: .notKnown), obs: Observations(now: 0, intent: intent(.running, 3)))
        XCTAssertEqual(w.pass(), PassResult([], .needsAttention("records")))
        w.records.launch = .absent
        w.obs.intent = .notKnown
        XCTAssertEqual(w.pass(), PassResult([], .needsAttention("records")))
    }

    func testShuttingDownDoesNothing() {
        var w = World(records: Records(adoption: .value(adopted())), obs: Observations(now: 0, shuttingDown: true, intent: intent(.running, 3)))
        XCTAssertTrue(w.pass().effects.isEmpty)
    }

    func testStandingRule() {
        var w = World(records: Records(adoption: .value(adopted(established: true))), obs: Observations(now: 0))
        XCTAssertEqual(w.pass(), PassResult([], .off), "no intent: nothing is launched")
        w.obs.intent = intent(.running, 3)
        XCTAssertEqual(w.pass().launches.count, 1)
        w.obs.answering = hosted(terminal, instance: "t")
        let other = w.pass()
        XCTAssertTrue(other.effects.isEmpty)
        XCTAssertEqual(other.view, .anotherOwner)
    }

    func testFirstOnWithoutChannelIsRefusedBeforeAnyWrite() {
        var w = World(records: Records(adoption: .value(adopted()), pending: .value(startOp())),
                      obs: Observations(now: 0, facts: Facts(telegram: false, phonesPaired: 1, phoneSwitchSaved: false)))
        let r = w.pass()
        XCTAssertEqual(r, PassResult([.writePending(nil)], .needs(.channel)))
        XCTAssertEqual(w.obs.intent, .absent)
    }

    /// §18: a first On whose child exits before it is ready, with a sweep owed and `start` still pending.
    func testFirstOnChildDiesBeforeReadySweepOwed() {
        var w = World(records: Records(adoption: .value(adopted()), pending: .value(startOp())),
                      obs: Observations(now: 0, facts: telegramPaired))
        _ = w.pass()
        XCTAssertTrue(IntentRules.carries(w.obs.intent, operation: "S", .running))
        guard case .launch(_, let op, let nonce, let counter, _)? = w.pass().launches.first else { return XCTFail() }
        XCTAssertEqual(op, "S"); XCTAssertEqual(counter, 1)

        w.records.launch = .value(running(nonce: nonce, counter: 1, op: "S"))
        w.obs.recorded = .alive(stopped: false)
        XCTAssertEqual(w.pass(), PassResult([], .starting))

        w.obs.recorded = .gone                      // it exits before readiness
        _ = w.pass()                                // the record becomes `ended`
        XCTAssertEqual(w.records.launch.value?.owesSweep, true)
        w.obs.leaseHeld = true                      // the lease is busy: wait, the operation stays
        XCTAssertEqual(w.pass().view, .oneMoment(leaseLabel: nil))
        XCTAssertNotNil(w.records.pending.value)
        w.obs.leaseHeld = false
        XCTAssertEqual(w.pass().effects, [.sweep(nonce: nonce)])
        w.records.launch = .value({ var l = w.records.launch.must; l.swept = true; return l }())

        _ = w.pass()                                // the crash is recorded, once
        XCTAssertEqual(w.records.launch.value?.crashes.count, 1)
        XCTAssertTrue(w.pass().launches.isEmpty, "the backoff has not passed")
        _ = w.pass()
        XCTAssertEqual(w.records.launch.value?.crashes.count, 1)
        w.obs.now = 2
        guard case .launch(_, let again, let nonce2, let counter2, let carried)? = w.pass().launches.first else { return XCTFail() }
        XCTAssertEqual(again, "S"); XCTAssertEqual(counter2, 1, "a retry stays in the generation"); XCTAssertEqual(carried.count, 1)
        XCTAssertNotNil(w.records.pending.value)
        XCTAssertFalse(w.records.adoption.value!.hostedEstablished)

        w.records.launch = .value(LaunchRecord(nonce: nonce2, phase: .running, op: "S", process: child, intentCounter: 1, crashes: carried))
        w.obs.recorded = .alive(stopped: false)
        w.obs.answering = hosted()
        XCTAssertEqual(w.pass().view, .running)
        XCTAssertTrue(w.records.adoption.value!.hostedEstablished)
        XCTAssertEqual(w.records.pending, .absent)
    }

    /// After a night of sleep, one unanswered question is no reason to end a healthy Briglia.
    func testSleepDoesNotCountTowardsTheLimitForAnAnswer() {
        var w = World(records: Records(adoption: .value(adopted(established: true)), launch: .value(running(counter: 5))),
                      obs: Observations(now: 1000, intent: intent(.running, 5), recorded: .alive(stopped: false), answering: hosted(), leaseHeld: true))
        w.obs.asleep = 500                             // it slept before this starter began
        XCTAssertEqual(w.pass().view, .running)
        // Eight hours later it wakes, and Briglia needs a moment.
        w.obs.now += 28_800
        w.obs.asleep += 28_790
        w.obs.answering = nil
        XCTAssertEqual(w.pass(), PassResult([], .starting))
        w.obs.now += 89
        XCTAssertEqual(w.pass(), PassResult([], .starting))
        // Awake, the limit still holds.
        w.obs.now += 1
        let over = w.pass()
        XCTAssertEqual(over.view, .needsAttention("not_ready"))
        XCTAssertEqual(over.forced, [.forcedEnd(child)])
        XCTAssertEqual(w.records.launch.value?.answered, true, "it had been running: the window does not say that it did not start")
    }

    /// §19 correction 4: the starter dies right after `hold: not_ready`; the child then becomes ready.
    func testHeldChildIsEndedNotEstablished() {
        var w = World(records: Records(adoption: .value(adopted()), launch: .value(running(counter: 1, op: "S")),
                                       pending: .value(startOp())),
                      obs: Observations(now: 0, intent: intent(.running, 1, by: "S"), recorded: .alive(stopped: false)))
        XCTAssertEqual(w.pass(), PassResult([], .starting))
        w.obs.now = 90
        let limit = w.pass()
        XCTAssertEqual(limit.effects.count, 2)
        XCTAssertEqual(w.records.launch.value?.hold, .notReady)
        XCTAssertNil(w.records.launch.value?.answered, "it never answered")
        XCTAssertEqual(limit.effects.last, .forcedEnd(child), "the hold is stored before the child is ended")

        w.newStarter()
        w.obs.answering = hosted()                  // it became ready after all
        let recovered = w.pass()
        XCTAssertEqual(recovered.effects, [.forcedEnd(child)])
        XCTAssertFalse(w.records.adoption.value!.hostedEstablished)

        w.obs.recorded = .gone; w.obs.answering = nil
        w.obs.exit = .value(ExitRecord(nonce: "n0", reason: .signal))
        _ = w.pass()                                // ended
        XCTAssertEqual(w.pass().effects, [.sweep(nonce: "n0")])
        w.records.launch = .value({ var l = w.records.launch.must; l.swept = true; return l }())
        let held = w.pass()
        XCTAssertEqual(held, PassResult([.writePending(nil)], .needsAttention("not_ready")))
        XCTAssertTrue(w.pass().launches.isEmpty, "no relaunch until Try again")
    }

    /// G2 on the way to Off: a sweep that is owed waits for a busy lease; that is never "could not clean up".
    func testAnOwedSweepWaitsForTheLeaseAlsoOnTheWayToOff() {
        var w = World(records: Records(adoption: .value(adopted(established: true)), launch: .value(ended(counter: 7, swept: false))),
                      obs: Observations(now: 0, intent: intent(.stopped, 8), leaseHeld: true, leaseLabel: "menu-pairing"))
        XCTAssertEqual(w.pass(), PassResult([], .oneMoment(leaseLabel: "menu-pairing")))
        w.obs.leaseHeld = false
        XCTAssertEqual(w.pass().effects, [.sweep(nonce: "n0")])
    }

    /// §18: the starter writes `stopped` for a confirmed Stop and dies before sending `quit`.
    func testConfirmedStopStillSendsItsGracefulRequest() {
        var w = World(records: Records(adoption: .value(adopted(established: true)), launch: .value(running(counter: 7)),
                                       pending: .value(ownStop(.confirmed))),
                      obs: Observations(now: 0, intent: intent(.running, 7), recorded: .alive(stopped: false), answering: hosted()))
        XCTAssertEqual(w.pass().effects, [.writeIntent(.stopped, operation: "X", expectedCounter: nil)])
        XCTAssertEqual(w.obs.intent.value?.desired, .stopped)

        w.newStarter()
        _ = w.pass()                                // the attempt is recorded before it is sent
        XCTAssertEqual(w.records.pending.value?.phase, .sent)
        XCTAssertNotNil(w.records.pending.value?.attempt)
        XCTAssertEqual(w.records.adoption.value?.lastSeq, w.records.pending.value?.attempt?.seq)
        let sent = w.pass()
        XCTAssertEqual(sent.quits.count, 1)
        XCTAssertTrue(sent.forced.isEmpty)
        w.obs.now = 29
        XCTAssertTrue(w.pass().forced.isEmpty)
        w.obs.now = 31
        XCTAssertEqual(w.pass().forced, [.forcedEnd(child)], "only after 30 s of silence")
    }

    /// §19 correction 3: a recorded conditional Off survives a starter restart.
    func testConditionalStopRecordedSurvivesANewStarter() {
        var w = World(records: Records(adoption: .value(adopted(established: true)), launch: .value(running(counter: 7)),
                                       pending: .value(ownStop(.idle))),
                      obs: Observations(now: 0, intent: intent(.running, 7), recorded: .alive(stopped: false), answering: hosted()))
        w.newStarter()
        _ = w.pass()
        guard w.records.pending.value?.phase == .sent else { return XCTFail("the press was lost with the starter") }
        guard case .sendQuit(_, _, let stop, let condition)? = w.pass().quits.first else { return XCTFail() }
        XCTAssertTrue(stop); XCTAssertEqual(condition, .idle)
        XCTAssertEqual(w.obs.intent, intent(.running, 7), "a conditional Stop writes no intent itself")

        // A task started meanwhile: refused, the app asks, nothing was written.
        w.records.pending = .value({ var p = w.records.pending.must; p.attempt?.decision = .busy; return p }())
        XCTAssertEqual(w.pass(), PassResult([.writePending(nil)], .busyAsk))
        XCTAssertEqual(w.obs.intent, intent(.running, 7))
    }

    func testAcceptedStopEndsInOff() {
        var w = World(records: Records(adoption: .value(adopted(established: true)), launch: .value(running(counter: 7)),
                                       pending: .value(ownStop(.idle))),
                      obs: Observations(now: 0, intent: intent(.running, 7), recorded: .alive(stopped: false), answering: hosted()))
        _ = w.pass(); _ = w.pass()
        w.records.pending = .value({ var p = w.records.pending.must; p.attempt?.decision = .accepted; return p }())
        w.obs.intent = intent(.stopped, 8, by: "att1", writer: "cli")      // the CLI wrote it
        _ = w.pass()
        XCTAssertEqual(w.records.pending.value?.phase, .ending)
        w.obs.recorded = .gone; w.obs.answering = nil
        w.obs.exit = .value(ExitRecord(nonce: "n0", reason: .stop, requestID: "att1"))
        _ = w.pass()                                // ended
        XCTAssertEqual(w.pass().effects, [.sweep(nonce: "n0")])
        w.records.launch = .value({ var l = w.records.launch.must; l.swept = true; return l }())
        XCTAssertEqual(w.pass(), PassResult([.writePending(nil)], .off))
        XCTAssertEqual(w.pass(), PassResult([], .off), "nothing is launched afterwards")
    }

    /// §6.2: Off during the crash backoff, with the starter dying after recording it.
    func testOffWithNothingToSendTo() {
        var w = World(records: Records(adoption: .value(adopted(established: true)), launch: .value(ended(counter: 7)),
                                       pending: .value(PendingOperation(id: "X", kind: .stop, phase: .recorded, counterAtRecord: 7, at: 0))),
                      obs: Observations(now: 0, intent: intent(.running, 7)))
        w.newStarter()
        XCTAssertEqual(w.pass().effects, [.writeIntent(.stopped, operation: "X", expectedCounter: nil)])
        _ = w.pass()
        XCTAssertEqual(w.records.pending.value?.phase, .ending)
        XCTAssertEqual(w.pass(), PassResult([.writePending(nil)], .off))
        XCTAssertTrue(w.pass().launches.isEmpty)
    }

    /// §19 correction 2b: Off on a Terminal Briglia that had just accepted a hand-over.
    func testOutsideOffThatMeetsClosingIsRecordedOnceTheTargetIsGone() {
        let op = PendingOperation(id: "X", kind: .stop, phase: .sent, counterAtRecord: 7,
                                  target: Target(process: terminal, instanceID: "t", owned: false), condition: .idle,
                                  attempt: Attempt(id: "a", seq: 9, decision: .closing), at: 0)
        var w = World(records: Records(adoption: .value(adopted(established: true)), pending: .value(op)),
                      obs: Observations(now: 0, intent: intent(.running, 7), target: .alive(stopped: false),
                                        answering: hosted(terminal, instance: "t")))
        XCTAssertEqual(w.pass(), PassResult([], .turningOff))
        XCTAssertNotNil(w.records.pending.value, "the Off stays until the recorded process is gone")
        w.obs.target = .gone; w.obs.answering = nil
        XCTAssertEqual(w.pass().effects, [.writeIntent(.stopped, operation: "X", expectedCounter: 7)])
        XCTAssertEqual(w.pass(), PassResult([.writePending(nil)], .off))
        XCTAssertTrue(w.pass().launches.isEmpty, "the hosted intent does not bring Briglia back")
    }

    /// §6.4: a lost reply on a Terminal Briglia; the target then goes away.
    func testOutsideOffWithALostReply() {
        let op = PendingOperation(id: "X", kind: .stop, phase: .sent, counterAtRecord: 7,
                                  target: Target(process: terminal, instanceID: "t", owned: false), condition: .idle,
                                  attempt: Attempt(id: "a", seq: 9), at: 0)
        var w = World(records: Records(adoption: .value(adopted(established: true)), pending: .value(op)),
                      obs: Observations(now: 0, intent: intent(.running, 7), target: .alive(stopped: false),
                                        answering: hosted(terminal, instance: "t")))
        XCTAssertEqual(w.pass().quits.count, 1)
        w.obs.now = 1
        XCTAssertTrue(w.pass().quits.isEmpty)
        w.obs.now = 2
        XCTAssertEqual(w.pass().quits.count, 1, "the same attempt, every 2 s")
        w.obs.now = 40
        let silent = w.pass()
        XCTAssertEqual(silent.view, .didNotAnswer)
        XCTAssertTrue(silent.forced.isEmpty, "never a forced path on a Briglia the starter did not launch")
        XCTAssertNotNil(w.records.pending.value, "an unresolved attempt is never dropped")
        w.obs.target = .gone; w.obs.answering = nil
        XCTAssertEqual(w.pass().effects, [.writeIntent(.stopped, operation: "X", expectedCounter: 7)])
    }
    /// An owed sweep while something holds the lease (a Briglia started elsewhere, a settings commit), reached where
    /// an operation ends in Off (here: a pairing child that is gone): one moment, no sweep, no "needs attention";
    /// the sweep runs once the lease is free.
    func testAnOwedSweepWaitsForAHeldLeaseAndSaysOneMoment() {
        let op = PendingOperation(id: "P", kind: .pairing, phase: .code, counterAtRecord: 3, at: 0)
        var gone = ended(counter: 3, swept: false)
        gone.purpose = .pairing
        gone.op = "P"
        var w = World(records: Records(adoption: .value(adopted(established: true)), launch: .value(gone), pending: .value(op)),
                      obs: Observations(now: 0, intent: intent(.stopped, 3), recorded: .gone, leaseHeld: true, leaseLabel: "daemon"))
        XCTAssertEqual(w.pass(), PassResult([], .oneMoment(leaseLabel: "daemon")))
        w.obs.leaseHeld = false
        w.obs.leaseLabel = nil
        XCTAssertEqual(w.pass().effects, [.sweep(nonce: "n0")], "the lease is free: the sweep runs")
    }
}
