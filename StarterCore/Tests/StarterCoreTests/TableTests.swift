import XCTest
@testable import StarterCore

/// The remaining rows of the design's tables, one by one: the evidence rule
/// (§5.3 G4), the checks (§7.1), the requests (§12) and the CLI's
/// latest-attempt rule (§4.3).
final class TableTests: XCTestCase {
    func decide(_ launch: LaunchRecord?, _ exit: Stored<ExitRecord>, counter: Int = 7, lease: Bool = false, now: Int = 0) -> Evidence {
        Evidence.decide(counter: counter, launch: launch, exit: exit, leaseHeld: lease, now: now)
    }

    func testEvidenceRows() {
        func exit(_ r: ExitReason, nonce: String = "n0") -> Stored<ExitRecord> { .value(ExitRecord(nonce: nonce, reason: r)) }
        XCTAssertEqual(decide(nil, .absent), .launch, "no launch yet")
        XCTAssertEqual(decide(ended(counter: 6), exit(.startFailed)), .launch, "an older generation is no evidence")
        var never = ended(counter: 7); never.neverRan = true
        XCTAssertEqual(decide(never, exit(.startFailed)), .launch, "a child that never ran is no evidence")
        XCTAssertEqual(decide(ended(counter: 7), exit(.startFailed)), .needsRepair("start_failed"))
        XCTAssertEqual(decide(ended(counter: 7), exit(.reexec)), .needsRepair("reexec"))
        XCTAssertEqual(decide(ended(counter: 7), exit(.leaseHeld), lease: true), .waitForLease)
        XCTAssertEqual(decide(ended(counter: 7), exit(.leaseHeld), lease: false), .launch)
        XCTAssertEqual(decide(ended(counter: 7), exit(.pairingWait), lease: true), .waitForLease)
        XCTAssertEqual(decide(ended(counter: 7), exit(.signal)), .launch)
        XCTAssertEqual(decide(ended(counter: 7), exit(.handover)), .launch)
        XCTAssertEqual(decide(ended(counter: 7), exit(.stop)), .notKnown, "cannot occur with a running intent of the same generation")
        XCTAssertEqual(decide(ended(counter: 7), .notKnown), .notKnown)
        // A record for another nonce is ignored: this launch left none, so it crashed.
        guard case .record(let crashed) = decide(ended(counter: 7), exit(.startFailed, nonce: "older"), now: 40) else { return XCTFail() }
        XCTAssertEqual(crashed.crashes, [CrashEntry(nonce: "n0", at: 40)])
        var crashLoop = ended(counter: 7); crashLoop.hold = .crashLoop
        XCTAssertEqual(decide(crashLoop, .absent), .hold(.crashLoop))
    }

    func testBackoffLadderIsCountedFromTheStoredTime() {
        let ladder = [2, 5, 15, 60]
        for n in 1...4 {
            // n crashes within ten minutes.
            let crashes = (0..<n).map { CrashEntry(nonce: "c\($0)", at: 100 * $0) }
            let last = crashes.last!
            let record = ended(nonce: last.nonce, counter: 7, crashes: crashes)
            XCTAssertEqual(decide(record, .absent, now: last.at + ladder[n - 1] - 1), .wait, "\(n) crashes")
            XCTAssertEqual(decide(record, .absent, now: last.at + ladder[n - 1]), .launch, "\(n) crashes")
        }
    }

    /// Only the last ten minutes count: a crash weeks after the others is a first one, also over a record that still lists them all.
    func testCrashesWeeksApartEachWaitTwoSeconds() {
        let week = 7 * 86_400
        let old = (0..<6).map { CrashEntry(nonce: "c\($0)", at: week * $0) }
        let last = week * 5
        let listed = ended(nonce: "c5", counter: 7, crashes: old)
        XCTAssertEqual(decide(listed, .absent, now: last + 1), .wait)
        XCTAssertEqual(decide(listed, .absent, now: last + 2), .launch)

        // The next one is written without the old ones, so the list does not grow with the months.
        let next = ended(nonce: "c6", counter: 7, crashes: old)
        guard case .record(let written) = decide(next, .absent, now: week * 6) else { return XCTFail("the crash was not recorded") }
        XCTAssertEqual(written.crashes, [CrashEntry(nonce: "c6", at: week * 6)])
        XCTAssertEqual(decide(written, .absent, now: week * 6 + 2), .launch)

        // One from nine minutes ago stays, and counts.
        guard case .record(let close) = decide(ended(nonce: "c6", counter: 7, crashes: old), .absent, now: last + 540) else { return XCTFail() }
        XCTAssertEqual(close.crashes.map(\.nonce), ["c5", "c6"])
        XCTAssertEqual(decide(close, .absent, now: last + 540 + 4), .wait)
        XCTAssertEqual(decide(close, .absent, now: last + 540 + 5), .launch)
    }

    func testFiveCrashesOutsideTenMinutesDoNotHold() {
        let spread = [0, 200, 400, 590, 601].enumerated().map { CrashEntry(nonce: "c\($0.offset)", at: $0.element) }
        let record = ended(nonce: "c4", counter: 7, crashes: spread)
        if case .record(let r) = decide(record, .absent, now: 602) { XCTFail("held: \(String(describing: r.hold))") }
        let tight = [10, 200, 400, 590, 601].enumerated().map { CrashEntry(nonce: "c\($0.offset)", at: $0.element) }
        guard case .record(let held) = decide(ended(nonce: "c4", counter: 7, crashes: tight), .absent, now: 602) else { return XCTFail() }
        XCTAssertEqual(held.hold, .crashLoop)
    }

    func testMayStartOrdinary() {
        let none = Facts(telegram: false, phonesPaired: 0, phoneSwitchSaved: false)
        XCTAssertEqual(Checks.mayStartOrdinary(adopted(consent: false), running: nil, facts: telegramPaired), .consent)
        XCTAssertEqual(Checks.mayStartOrdinary(adopted(permissions: nil), running: nil, facts: telegramPaired), .permissions)
        XCTAssertEqual(Checks.mayStartOrdinary(adopted(), running: nil, facts: none), .channel)
        XCTAssertEqual(Checks.mayStartOrdinary(adopted(), running: nil, facts: Facts(telegram: false, phonesPaired: 2, phoneSwitchSaved: false)), .channel,
                       "a paired phone with the saved switch off is no channel")
        XCTAssertNil(Checks.mayStartOrdinary(adopted(), running: nil, facts: Facts(telegram: false, phonesPaired: 1, phoneSwitchSaved: true)))
        XCTAssertNil(Checks.mayStartOrdinary(adopted(), running: nil, facts: telegramPaired))
        XCTAssertEqual(Checks.mayStartOrdinary(adopted(), running: nil, facts: nil), .notKnown)
        XCTAssertEqual(Checks.mayStartOrdinary(adopted(), running: nil, facts: Facts(telegram: false, phonesPaired: nil, phoneSwitchSaved: true)), .notKnown,
                       "pairing data that cannot be read satisfies nothing and is never 'nothing paired'")
        XCTAssertEqual(Checks.mayStartOrdinary(adopted(), running: nil, facts: Facts(telegram: nil, phonesPaired: 0, phoneSwitchSaved: false)), .notKnown)
        // A running owner's own answer is used instead of the stored facts.
        var owner = hosted(terminal, instance: "t"); owner.telegram = false
        XCTAssertEqual(Checks.mayStartOrdinary(adopted(), running: owner, facts: telegramPaired), .channel)
        // Once established, nothing is looked at.
        XCTAssertNil(Checks.mayStartOrdinary(adopted(consent: false, established: true, permissions: nil), running: nil, facts: nil))
    }

    // MARK: §4.3, the rows the first tests left

    func testQuitRowsInOrder() {
        var m = QuitModel(instanceID: "i1", hosted: true, intent: intent(.running, 7))
        func quit(_ m: inout QuitModel, _ id: String, _ seq: Int, instance: String = "i1", stop: Bool = true, _ c: StopCondition = .idle) -> QuitDecision {
            m.quit(QuitRequest(attempt: id, seq: seq, instanceID: instance, stop: stop, condition: c), now: 0)
        }
        // Row 3 before row 6: a stale instance is `stale` even while a task runs, and is kept as that attempt's decision.
        m.taskActive = true
        XCTAssertEqual(quit(&m, "a", 10, instance: "other"), .stale)
        XCTAssertEqual(quit(&m, "a", 10), .stale, "the same attempt keeps its one decision")
        // Row 1: anything older than the kept attempt.
        XCTAssertEqual(quit(&m, "old", 9, .confirmed), .superseded)
        XCTAssertEqual(m.intent, intent(.running, 7))
        // Row 5: a hand-over while /restart would be refused.
        XCTAssertEqual(quit(&m, "h", 11, stop: false), .busy)
        m.taskActive = false; m.restartRefused = true
        XCTAssertEqual(quit(&m, "h2", 12, stop: false), .busy)
        // A conditional stop does not care about what only blocks a restart.
        XCTAssertEqual(quit(&m, "s", 13), .accepted)
        XCTAssertEqual(m.intent.value?.requestID, "s")
        // Row 4, and no re-exec after an accepted quit.
        XCTAssertEqual(quit(&m, "t", 14, .confirmed), .closing)
        XCTAssertFalse(m.reexec())
        XCTAssertEqual(m.intent.value?.counter, 8, "a refused later attempt writes nothing")
    }

    func testCancelRows() {
        var m = QuitModel(instanceID: "i1", hosted: false)
        // A cancel that arrives before its request closes the attempt: the late original gets `cancelled`.
        XCTAssertEqual(m.cancel(attempt: "a", seq: 10), .cancelled)
        XCTAssertEqual(m.quit(QuitRequest(attempt: "a", seq: 10, instanceID: "i1", stop: false, condition: .idle), now: 0), .cancelled)
        XCTAssertFalse(m.closing)
        // An old cancel cannot replace a newer decision.
        XCTAssertEqual(m.quit(QuitRequest(attempt: "b", seq: 11, instanceID: "i1", stop: false, condition: .idle), now: 0), .accepted)
        XCTAssertEqual(m.cancel(attempt: "a", seq: 10), .superseded)
        XCTAssertEqual(m.cancel(attempt: "b", seq: 11), .accepted)
        XCTAssertTrue(m.closing)
    }

    func testANonHostedOwnerWritesNoIntent() {
        var m = QuitModel(instanceID: "t", hosted: false, intent: intent(.running, 7))
        XCTAssertEqual(m.quit(QuitRequest(attempt: "a", seq: 1, instanceID: "t", stop: true, condition: .confirmed), now: 0), .accepted)
        XCTAssertEqual(m.intent, intent(.running, 7))
    }

    // MARK: §12, the requests

    func idleWorld() -> (Records, Observations) {
        (Records(adoption: .value(adopted())), Observations(now: 5, facts: telegramPaired, boot: "b1"))
    }

    func testRequestsRefuseOnUnreadableRecords() {
        var (r, o) = idleWorld()
        r.launch = .notKnown
        XCTAssertEqual(Requests.start(r, o, fresh: fresh()), .refused(.needsAttention("records")))
        XCTAssertEqual(Requests.stop(instance: nil, condition: .confirmed, r, o, fresh: fresh()), .refused(.needsAttention("records")))
        XCTAssertEqual(Requests.beginSwitch(r, o, fresh: fresh()), .refused(.needsAttention("records")))
        XCTAssertEqual(Requests.retry(r, o, fresh: fresh()), .nothing, "retry only reads them again")
        (r, o) = idleWorld()
        o.intent = .notKnown
        XCTAssertEqual(Requests.start(r, o, fresh: fresh()), .refused(.needsAttention("records")))
    }

    func testStartIsOneRequest() {
        let (r, o) = idleWorld()
        guard case .record(let op) = Requests.start(r, o, fresh: fresh()) else { return XCTFail() }
        XCTAssertEqual(op.kind, .start); XCTAssertEqual(op.counterAtRecord, 0)
        var again = r; again.pending = .value(op)
        XCTAssertEqual(Requests.start(again, o, fresh: fresh(2)), .nothing, "a second press while the first is in flight")
        // Not beside a child that is already there, and not beside another owner.
        var withChild = r; withChild.launch = .value(running(counter: 1))
        var alive = o; alive.recorded = .alive(stopped: false)
        XCTAssertEqual(Requests.start(withChild, alive, fresh: fresh()), .nothing)
        var other = o; other.answering = hosted(terminal, instance: "t")
        XCTAssertEqual(Requests.start(r, other, fresh: fresh()), .refused(.anotherOwner))
        XCTAssertEqual(Requests.start(Records(adoption: .absent), o, fresh: fresh()), .refused(.off), "nothing is adopted yet")
    }

    func testRetryOnlyOnAHoldOrNeedsRepair() {
        var (r, o) = idleWorld()
        o.intent = intent(.running, 7)
        var held = ended(counter: 7); held.hold = .notReady
        r.launch = .value(held)
        guard case .record(let op) = Requests.retry(r, o, fresh: fresh()) else { return XCTFail() }
        XCTAssertEqual(op.kind, .start); XCTAssertEqual(op.counterAtRecord, 7)
        r.launch = .value(ended(counter: 7))
        o.exit = .value(ExitRecord(nonce: "n0", reason: .startFailed))
        guard case .record = Requests.retry(r, o, fresh: fresh()) else { return XCTFail() }
        o.exit = .value(ExitRecord(nonce: "n0", reason: .signal))
        XCTAssertEqual(Requests.retry(r, o, fresh: fresh()), .nothing, "anything else: nothing")
        o.intent = intent(.stopped, 8)
        XCTAssertEqual(Requests.retry(r, o, fresh: fresh()), .nothing)
    }

    func testStopBindsToTheInstanceTheWindowShowed() {
        var (r, o) = idleWorld()
        r.launch = .value(running(counter: 7))
        o.intent = intent(.running, 7); o.recorded = .alive(stopped: false); o.answering = hosted()
        XCTAssertEqual(Requests.stop(instance: "an older one", condition: .idle, r, o, fresh: fresh()), .refused(.stale))
        guard case .record(let own) = Requests.stop(instance: "i1", condition: .idle, r, o, fresh: fresh()) else { return XCTFail() }
        XCTAssertEqual(own.target, Target(process: child, instanceID: "i1", owned: true))
        XCTAssertEqual(own.phase, .recorded); XCTAssertNil(own.attempt, "recorded before anything is sent")
        // A Briglia the starter did not launch: bound by this boot's identity, never owned.
        o.answering = hosted(terminal, instance: "t"); o.recorded = .gone
        guard case .record(let outside) = Requests.stop(instance: "t", condition: .idle, r, o, fresh: fresh()) else { return XCTFail() }
        XCTAssertEqual(outside.target, Target(process: terminal, instanceID: "t", owned: false))
    }

    func testASecondStopChangesNothingUnlessItConfirms() {
        var (r, o) = idleWorld()
        r.launch = .value(running(counter: 7))
        o.intent = intent(.running, 7); o.recorded = .alive(stopped: false); o.answering = hosted()
        guard case .record(let first) = Requests.stop(instance: "i1", condition: .idle, r, o, fresh: fresh(1)) else { return XCTFail() }
        r.pending = .value(first)
        XCTAssertEqual(Requests.stop(instance: "i1", condition: .idle, r, o, fresh: fresh(2)), .nothing)
        guard case .record(let confirmed) = Requests.stop(instance: "i1", condition: .confirmed, r, o, fresh: fresh(3)) else { return XCTFail() }
        XCTAssertEqual(confirmed.condition, .confirmed); XCTAssertEqual(confirmed.target, first.target); XCTAssertNotEqual(confirmed.id, first.id)
        r.pending = .value(confirmed)
        XCTAssertEqual(Requests.stop(instance: "i1", condition: .confirmed, r, o, fresh: fresh(4)), .nothing)
        XCTAssertEqual(Requests.stop(instance: "i1", condition: .idle, r, o, fresh: fresh(5)), .nothing, "a confirmed Stop is never weakened")
    }

    func testBeginMove() {
        var (r, o) = idleWorld()
        o.answering = HostStatus(instanceID: "t", pid: terminal.pid, startTime: terminal.startTime, ownerKind: .terminalChat, telegram: true)
        XCTAssertEqual(Requests.beginMove(instance: "other", whenIdle: false, r, o, fresh: fresh()), .refused(.stale))
        guard case .record(let op) = Requests.beginMove(instance: "t", whenIdle: true, r, o, fresh: fresh()) else { return XCTFail() }
        XCTAssertEqual(op.kind, .move); XCTAssertEqual(op.phase, .handover); XCTAssertTrue(op.whenIdle)
        XCTAssertEqual(op.target, Target(process: terminal, instanceID: "t", owned: false))
        XCTAssertNil(op.attempt)
        r.adoption = .value(adopted(consent: false))
        XCTAssertEqual(Requests.beginMove(instance: "t", whenIdle: false, r, o, fresh: fresh()), .refused(.needs(.consent)))
        r.adoption = .value(adopted())
        o.answering?.telegram = false
        XCTAssertEqual(Requests.beginMove(instance: "t", whenIdle: false, r, o, fresh: fresh()), .refused(.needs(.channel)),
                       "no channel that would work under the starter: nothing is asked of the Terminal Briglia")
        // The starter's own child cannot be "moved".
        r.launch = .value(running(counter: 1)); o.recorded = .alive(stopped: false); o.answering = hosted()
        XCTAssertEqual(Requests.beginMove(instance: "i1", whenIdle: false, r, o, fresh: fresh()), .refused(.stale))
    }

    func testBeginPairingPreconditions() {
        var (r, o) = idleWorld()
        o.facts = Facts(telegram: false, phonesPaired: 0, phoneSwitchSaved: true)
        guard case .record(let op) = Requests.beginPairing(instance: nil, r, o, fresh: fresh()) else { return XCTFail() }
        XCTAssertEqual(op.kind, .pairing); XCTAssertEqual(op.phase, .launching)
        o.facts = Facts(telegram: false, phonesPaired: 0, phoneSwitchSaved: false)
        XCTAssertEqual(Requests.beginPairing(instance: nil, r, o, fresh: fresh()), .refused(.needs(.channel)), "the saved switch comes first")
        o.facts = Facts(telegram: false, phonesPaired: 0, phoneSwitchSaved: nil)
        XCTAssertEqual(Requests.beginPairing(instance: nil, r, o, fresh: fresh()), .refused(.needs(.notKnown)))
        o.facts = Facts(telegram: false, phonesPaired: 0, phoneSwitchSaved: true)
        o.intent = intent(.running, 3)
        XCTAssertEqual(Requests.beginPairing(instance: nil, r, o, fresh: fresh()), .refused(.needs(.notKnown)), "never over a running intent")
        o.intent = .absent
        r.adoption = .value(adopted(permissions: nil))
        XCTAssertEqual(Requests.beginPairing(instance: nil, r, o, fresh: fresh()), .refused(.needs(.permissions)))
        // With a Briglia in Terminal it starts as a hand-over, and the saved switch is read from that Briglia.
        r.adoption = .value(adopted())
        o.answering = HostStatus(instanceID: "t", pid: terminal.pid, startTime: terminal.startTime, ownerKind: .terminalChat, phoneSwitchSaved: true)
        o.facts = nil
        guard case .record(let handover) = Requests.beginPairing(instance: "t", r, o, fresh: fresh()) else { return XCTFail() }
        XCTAssertEqual(handover.phase, .handover); XCTAssertEqual(handover.target?.owned, false)
    }

    func testCancelByPhase() {
        let target = Target(process: terminal, instanceID: "t", owned: false)
        func rec(_ op: PendingOperation) -> Records { Records(adoption: .value(adopted()), pending: .value(op)) }
        let move = PendingOperation(id: "M", kind: .move, phase: .handover, counterAtRecord: 0, target: target, at: 0)
        XCTAssertEqual(Requests.cancel(id: "someone else's", rec(move)), .nothing)
        guard case .record(let c) = Requests.cancel(id: "M", rec(move)) else { return XCTFail() }
        XCTAssertTrue(c.cancelling)
        XCTAssertEqual(Requests.cancel(id: "M", rec(c)), .nothing)
        let session = PendingOperation(id: "T", kind: .telegram, phase: .session, counterAtRecord: 0, at: 0)
        XCTAssertEqual(Requests.cancel(id: "T", rec(session)), .clear, "Leave it off")
        let starting = PendingOperation(id: "S", kind: .start, phase: .starting, counterAtRecord: 0, at: 0)
        XCTAssertEqual(Requests.cancel(id: "S", rec(starting)), .nothing)
        // An Off whose attempt is undecided can be cancelled (§6.3); a decided one cannot.
        var off = PendingOperation(id: "X", kind: .stop, phase: .sent, counterAtRecord: 0, target: target, condition: .idle,
                                   attempt: Attempt(id: "a", seq: 1), at: 0)
        guard case .record = Requests.cancel(id: "X", rec(off)) else { return XCTFail() }
        off.attempt?.decision = .accepted
        XCTAssertEqual(Requests.cancel(id: "X", rec(off)), .nothing)
    }

    func testADecisionIsKept() {
        let op = PendingOperation(id: "X", kind: .stop, phase: .sent, counterAtRecord: 0, attempt: Attempt(id: "a", seq: 1), at: 0)
        XCTAssertEqual(Requests.decision(.busy, attempt: "another", op), op, "an answer for another attempt changes nothing")
        let busy = Requests.decision(.busy, attempt: "a", op)
        XCTAssertEqual(busy.attempt?.decision, .busy)
        XCTAssertEqual(Requests.decision(.accepted, attempt: "a", busy).attempt?.decision, .busy, "one decision per attempt")
        let accepted = Requests.decision(.accepted, attempt: "a", op)
        XCTAssertEqual(Requests.decision(.cancelled, attempt: "a", toCancel: true, accepted).attempt?.decision, .accepted,
                       "an accepted attempt is never settled as cancelled")
        XCTAssertEqual(Requests.decision(.cancelled, attempt: "a", toCancel: true, op).attempt?.decision, .cancelled)
    }

    func testRecordsRoundTripWithTheDesignsFieldNames() throws {
        let op = PendingOperation(id: "P", kind: .pairing, phase: .handover, counterAtRecord: 7, whenIdle: true, cancelling: true,
                                  target: Target(process: terminal, instanceID: "t", owned: false), condition: .idle,
                                  attempt: Attempt(id: "a", seq: 9, decision: .intentWriteFailed), at: 3)
        let data = try JSONEncoder().encode(op)
        XCTAssertEqual(try JSONDecoder().decode(PendingOperation.self, from: data), op)
        let json = String(decoding: data, as: UTF8.self)
        for key in ["counter_at_record", "when_idle", "instance_id", "start_time", "intent_write_failed"] {
            XCTAssertTrue(json.contains(key), key)
        }
        let launch = LaunchRecord(nonce: "n", phase: .spawned, purpose: .pairing, op: "P", process: child, intentCounter: 7,
                                  neverRan: true, swept: false, hold: .notReady, crashes: [CrashEntry(nonce: "n", at: 1)])
        let l = try JSONEncoder().encode(launch)
        XCTAssertEqual(try JSONDecoder().decode(LaunchRecord.self, from: l), launch)
        for key in ["intent_counter", "never_ran", "not_ready"] { XCTAssertTrue(String(decoding: l, as: UTF8.self).contains(key), key) }
        let i = Intent(desired: .stopped, counter: 8, writer: "cli", requestID: "a", at: 1)
        XCTAssertTrue(String(decoding: try JSONEncoder().encode(i), as: UTF8.self).contains("request_id"))
        XCTAssertThrowsError(try JSONDecoder().decode(Intent.self, from: Data(#"{"schema":1,"desired":"maybe","counter":1,"writer":"x","at":0}"#.utf8)),
                             "an undecodable file is 'not known', which the reader reports; it never decodes to a default")
    }
}
