import XCTest
@testable import StarterCore

/// §7.2–§7.4: the hand-over, the move and the iPhone pairing start, with the decisive cases of §18 and §19.
final class OperationTests: XCTestCase {
    let terminalTarget = Target(process: terminal, instanceID: "t", owned: false)

    func moveWorld(whenIdle: Bool = false) -> World {
        let op = PendingOperation(id: "M", kind: .move, phase: .handover, counterAtRecord: 0, whenIdle: whenIdle,
                                  target: terminalTarget, at: 0)
        return World(records: Records(adoption: .value(adopted()), pending: .value(op)),
                     obs: Observations(now: 0, target: .alive(stopped: false),
                                       answering: HostStatus(instanceID: "t", pid: terminal.pid, startTime: terminal.startTime,
                                                             ownerKind: .terminalChat, telegram: true)))
    }

    func decide(_ w: inout World, _ d: QuitDecision, toCancel: Bool = false) {
        let op = w.records.pending.must
        w.records.pending = .value(Requests.decision(d, attempt: op.mustAttempt.id, toCancel: toCancel, op))
    }

    /// §18: a move gets `busy`, the user chose "when idle", the task ends.
    func testBusyThenIdleSendsANewAttempt() {
        var w = moveWorld(whenIdle: true)
        w.obs.answering?.taskActive = true
        let first = w.pass()
        XCTAssertTrue(first.effects.contains(.capturePath(terminalTarget)), "the PATH is read before the hand-over can end it")
        let busyAttempt = w.records.pending.must.mustAttempt
        XCTAssertEqual(w.pass().quits.count, 1)
        decide(&w, .busy)
        XCTAssertEqual(w.pass(), PassResult([], .waitingIdle), "the busy attempt is never sent again")
        w.obs.answering?.taskActive = false
        w.obs.now = 10
        _ = w.pass()
        let newAttempt = w.records.pending.must.mustAttempt
        XCTAssertNotEqual(newAttempt.id, busyAttempt.id)
        XCTAssertGreaterThan(newAttempt.seq, busyAttempt.seq)
        XCTAssertNil(newAttempt.decision)
        guard case .sendQuit(let sent, _, let stop, _)? = w.pass().quits.first else { return XCTFail() }
        XCTAssertEqual(sent.id, newAttempt.id); XCTAssertFalse(stop)
    }

    func testBusyWithoutWhenIdleIsCleared() {
        var w = moveWorld()
        _ = w.pass(); _ = w.pass()
        decide(&w, .busy)
        XCTAssertEqual(w.pass(), PassResult([.writePending(nil)], .busyAsk))
    }

    /// §19 correction: a hand-over accepted just before the starter died still carries the move out.
    func testHandoverContinuesWhenTheTargetIsGone() {
        var w = moveWorld()
        _ = w.pass(); _ = w.pass()                  // attempt recorded and sent; no decision was stored
        w.newStarter()
        w.obs.target = .gone; w.obs.answering = nil
        w.obs.facts = telegramPaired
        _ = w.pass()
        XCTAssertEqual(w.records.pending.value?.phase, .starting)
        _ = w.pass()
        XCTAssertTrue(IntentRules.carries(w.obs.intent, operation: "M", .running))
        XCTAssertEqual(w.pass().launches.count, 1)
    }

    func testGoneAndAnotherOwnerComesFirst() {
        var w = moveWorld()
        _ = w.pass(); _ = w.pass()
        w.obs.target = .gone
        w.obs.answering = hosted(ProcessIdentity(pid: 900, startTime: 5, boot: "b1"), instance: "other")
        XCTAssertEqual(w.pass(), PassResult([.writePending(nil)], .anotherOwner))
    }

    /// §18: the user cancels a hand-over and the cancel gets no answer.
    func testCancelWithoutAnAnswerKeepsTheOperation() {
        var w = moveWorld()
        _ = w.pass(); _ = w.pass()
        w.records.pending = .value(Requests.cancel(w.records.pending.must))
        let cancelling = w.pass()
        XCTAssertTrue(cancelling.quits.isEmpty, "cancelling comes before sending the attempt again")
        XCTAssertTrue(cancelling.effects.contains { if case .sendQuitCancel = $0 { return true } else { return false } })
        w.obs.now = 300
        _ = w.pass()
        XCTAssertNotNil(w.records.pending.value, "it stays until a decision or the target's disappearance")
        // Cancelled: nothing was done.
        var cancelled = w
        decide(&cancelled, .cancelled, toCancel: true)
        XCTAssertEqual(cancelled.pass().effects, [.writePending(nil)])
        // The target goes away first: cleared, nothing written, nothing launched.
        w.obs.target = .gone; w.obs.answering = nil
        XCTAssertEqual(w.pass().effects, [.writePending(nil)])
        XCTAssertEqual(w.obs.intent, .absent)
    }

    // MARK: Pairing

    func pairingWorld(phase: OperationPhase, intent i: Stored<Intent> = intent(.stopped, 7)) -> World {
        // Acknowledged by the app, and (in `code`) with the baseline taken: no phone before the first code.
        let op = PendingOperation(id: "P", kind: .pairing, phase: phase, counterAtRecord: 7, at: 0, acknowledged: true,
                                  phoneBaseline: phase == .code ? [] : nil)
        let child = running(nonce: "np", counter: 7, op: "P", purpose: .pairing)
        return World(records: Records(adoption: .value(adopted()), launch: .value(child), pending: .value(op)),
                     obs: Observations(now: 0, intent: i, recorded: .alive(stopped: false),
                                       answering: HostStatus(instanceID: "i1", pid: 4242, startTime: 100, phoneSwitchSaved: true,
                                                             pairingOpen: true, pairingSerial: 1, phoneIDs: []), heartbeatAge: 0))
    }

    func testPromotion() {
        var w = pairingWorld(phase: .code)
        XCTAssertEqual(w.pass(), PassResult([], .pairing))
        w.obs.answering?.phonesPaired = 1
        w.obs.answering?.phoneIDs = ["phone-0"]
        XCTAssertEqual(w.pass().effects, [.writeIntent(.running, operation: "P", expectedCounter: 7)])
        // The starter dies after P1: a new starter finishes all of it.
        w.newStarter()
        let finished = w.pass()
        XCTAssertEqual(finished.view, .running)
        XCTAssertEqual(w.records.launch.value?.purpose, .ordinary)
        XCTAssertEqual(w.records.launch.value?.intentCounter, 8)
        XCTAssertTrue(w.records.adoption.value!.hostedEstablished)
        XCTAssertEqual(w.records.pending, .absent)
        XCTAssertEqual(w.pass(), PassResult([], .running), "the promoted child is an ordinary start, not an abandoned pairing launch")
    }

    func testNoPromotionWithTheSavedSwitchOff() {
        var w = pairingWorld(phase: .code)
        w.obs.answering?.phonesPaired = 1
        w.obs.answering?.phoneIDs = ["phone-0"]
        w.obs.answering?.phoneSwitchSaved = false
        _ = w.pass()
        XCTAssertEqual(w.records.pending.value?.phase, .ending)
        XCTAssertEqual(w.obs.intent, intent(.stopped, 7))
    }

    /// §19 correction 1: a Stop pressed in the browser as the phone pairs wins, from an existing `stopped`.
    func testBrowserStopWinsOverPromotion() {
        var w = pairingWorld(phase: .code)
        w.obs.answering?.phonesPaired = 1
        w.obs.answering?.phoneIDs = ["phone-0"]
        // The pill's write lands first: a new generation over `stopped`.
        guard case .write(let pill) = IntentRules.cliStopWrite(current: w.obs.intent, requestID: "pill", now: 0) else { return XCTFail() }
        XCTAssertEqual(pill.counter, 8)
        XCTAssertEqual(IntentRules.starterWrite(current: .value(pill), desired: .running, operation: "P", expectedCounter: 7, now: 0), .superseded)
        w.obs.intent = .value(pill)
        _ = w.pass()
        XCTAssertEqual(w.records.pending.value?.phase, .ending)
        XCTAssertFalse(w.records.adoption.value!.hostedEstablished)
    }

    /// §18: the code runs out, the child's quit is accepted, the starter dies before clearing.
    func testEndedPairingIsNeverReadAsAPromotion() {
        var w = pairingWorld(phase: .code)
        w.obs.answering?.pairingOpen = false
        _ = w.pass()
        w.obs.now = 30
        _ = w.pass()
        XCTAssertEqual(w.records.pending.value?.phase, .ending)
        _ = w.pass()                                // the attempt is recorded
        let attempt = w.records.pending.must.mustAttempt
        XCTAssertEqual(w.pass().quits.count, 1)
        // The CLI accepts and writes `stopped` with the attempt id; the child exits; the starter dies.
        guard case .write(let stopped) = IntentRules.cliStopWrite(current: w.obs.intent, requestID: attempt.id, now: 30) else { return XCTFail() }
        w.obs.intent = .value(stopped)
        w.newStarter()
        w.obs.recorded = .gone; w.obs.answering = nil
        w.obs.exit = .value(ExitRecord(nonce: "np", reason: .stop, requestID: attempt.id))
        _ = w.pass()                                // ended
        XCTAssertEqual(w.pass().effects, [.sweep(nonce: "np")])
        w.records.launch = .value({ var l = w.records.launch.must; l.swept = true; return l }())
        XCTAssertEqual(w.pass(), PassResult([.writePending(nil)], .off))
        XCTAssertFalse(w.records.adoption.value!.hostedEstablished)
        XCTAssertEqual(w.pass(), PassResult([], .off))
    }

    func testAppSilentEndsThePairingStart() {
        var w = pairingWorld(phase: .code)
        _ = w.pass()
        w.obs.now = 9
        w.obs.heartbeatAge = 0                                                       // a heartbeat arrives at 9
        w.obs.now = 18
        w.obs.heartbeatAge = 9
        XCTAssertEqual(w.pass(), PassResult([], .pairing))
        w.obs.now = 19
        w.obs.heartbeatAge = 10
        _ = w.pass()
        XCTAssertEqual(w.records.pending.value?.phase, .ending, "10 s without a heartbeat")
    }

    /// §19 correction 2a: the pairing window is closed during the hand-over to a Terminal Briglia.
    func testWindowClosedDuringThePairingHandover() {
        let op = PendingOperation(id: "P", kind: .pairing, phase: .handover, counterAtRecord: 0, target: terminalTarget, at: 0, acknowledged: true)
        var w = World(records: Records(adoption: .value(adopted()), pending: .value(op)),
                      obs: Observations(now: 0, target: .alive(stopped: false),
                                        answering: HostStatus(instanceID: "t", pid: terminal.pid, startTime: terminal.startTime,
                                                              ownerKind: .terminalChat, phoneSwitchSaved: true),
                                        heartbeatAge: 0))                          // the window is open
        _ = w.pass(); _ = w.pass()
        w.records.pending = .value(Requests.cancel(w.records.pending.must))
        _ = w.pass()
        XCTAssertNotNil(w.records.pending.value, "the request to the Terminal Briglia is not forgotten")
        // The hand-over was accepted after all: Terminal goes off, no pairing child is launched.
        decide(&w, .accepted, toCancel: true)
        XCTAssertEqual(w.pass(), PassResult([], .handingOver))
        w.obs.target = .gone; w.obs.answering = nil
        let done = w.pass()
        XCTAssertEqual(done, PassResult([.writePending(nil)], .pairingCancelled))
        XCTAssertTrue(w.pass().launches.isEmpty)
    }
}
