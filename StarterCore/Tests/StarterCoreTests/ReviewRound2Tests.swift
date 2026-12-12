import XCTest
@testable import StarterCore

/// The cases of implementation review round 2 that are the rules' own.
final class ReviewRound2Tests: XCTestCase {
    private func world(_ records: Records, _ obs: Observations) -> World { World(records: records, obs: obs) }
    private func ownTarget(_ instance: String = "i1") -> Target { Target(process: child, instanceID: instance, owned: true) }
    private func writesIntent(_ r: PassResult) -> Bool {
        r.effects.contains { if case .writeIntent = $0 { return true } else { return false } }
    }
    private let adoption = Stored.value(adopted(established: true))

    // MARK: 4 — a confirmed Off is of the Briglia the window showed

    func testAConfirmedOffNeverReachesTheChildThatReplacedTheOneItWasPressedOn() {
        // The window showed instance A, busy, and asked. A crashed; the starter launched B (the same record
        // shape, another launch), which is starting and has not answered. The user confirms.
        let records = Records(adoption: adoption, launch: .value(running(nonce: "nB", counter: 3)))
        var obs = Observations(now: 10, intent: intent(.running, 3), recorded: .alive(stopped: false), boot: "b1")
        obs.ownInstance = nil                                             // this starter never saw launch nB answer
        XCTAssertEqual(Requests.stop(instance: "A", condition: .confirmed, records, obs, fresh: fresh()), .refused(.stale))
        XCTAssertEqual(Requests.stop(instance: "A", condition: .idle, records, obs, fresh: fresh()), .refused(.stale))
        // B answered once as "B" and is silent now: an Off pressed on A is still not B's.
        obs.ownInstance = "B"
        XCTAssertEqual(Requests.stop(instance: "A", condition: .confirmed, records, obs, fresh: fresh()), .refused(.stale))
        // The control: the Briglia the window showed, silent now, keeps its Stop.
        guard case .record(let op) = Requests.stop(instance: "B", condition: .confirmed, records, obs, fresh: fresh()) else {
            return XCTFail("the Stop of the Briglia that was shown is recorded")
        }
        XCTAssertEqual(op.target, ownTarget("B"))
    }

    func testTheConfirmationOfAPendingConditionalOffIsOfTheSameBriglia() {
        let pending = PendingOperation(id: "s1", kind: .stop, phase: .sent, counterAtRecord: 3, target: ownTarget("B"),
                                       condition: .idle, attempt: Attempt(id: "a1", seq: 5), at: 0)
        let records = Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(pending))
        let obs = Observations(now: 10, intent: intent(.running, 3), recorded: .alive(stopped: false), boot: "b1")
        // A confirmation that was asked about another Briglia does not turn this conditional Off into a forced one.
        XCTAssertEqual(Requests.stop(instance: "A", condition: .confirmed, records, obs, fresh: fresh()), .refused(.stale))
        guard case .record(let op) = Requests.stop(instance: "B", condition: .confirmed, records, obs, fresh: fresh()) else {
            return XCTFail("the confirmation of the pending Off is taken")
        }
        XCTAssertEqual(op.condition, .confirmed)
        XCTAssertEqual(op.target, ownTarget("B"))
    }

    func testAConfirmationThatNamesNoBrigliaDoesNotUpgradeAPendingConditionalOff() {
        // "Turn off anyway" could not be saved; while its question was open, that Stop settled and another
        // conditional Off is pending for a child launched since. A confirmation without a name is not its.
        let pending = PendingOperation(id: "s2", kind: .stop, phase: .sent, counterAtRecord: 3, target: ownTarget("B"),
                                       condition: .idle, attempt: Attempt(id: "a2", seq: 6), at: 0)
        let records = Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(pending))
        let obs = Observations(now: 10, intent: intent(.running, 3), recorded: .alive(stopped: false), boot: "b1")
        XCTAssertEqual(Requests.stop(instance: nil, condition: .confirmed, records, obs, fresh: fresh()), .nothing)
        // The window's own way, by the operation's id, is refused for an id that is not the pending one.
        XCTAssertEqual(Requests.stopAnyway(id: "s1", records, obs, fresh: fresh()), .nothing)
        guard case .record(let op) = Requests.stopAnyway(id: "s2", records, obs, fresh: fresh()) else { return XCTFail() }
        XCTAssertEqual(op.target, ownTarget("B"))
    }

    // MARK: 5 — a settled Cancel stays settled; an acceptance written at exit counts

    private func stop(decision: QuitDecision?, cancelling: Bool, condition: StopCondition = .idle) -> PendingOperation {
        PendingOperation(id: "s1", kind: .stop, phase: .sent, counterAtRecord: 3, cancelling: cancelling, target: ownTarget(),
                         condition: condition, attempt: Attempt(id: "a1", seq: 5, decision: decision), at: 0)
    }

    func testAnOwnStopThatWasCancelledAndThenTheChildCrashedLeavesBrigliaOn() {
        let gone = Observations(now: 20, intent: intent(.running, 3), recorded: .gone, boot: "b1")
        for decision: QuitDecision in [.cancelled, .busy, .stale] {
            var w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(stop(decision: decision, cancelling: true))), gone)
            for _ in 0 ..< 4 { XCTAssertFalse(writesIntent(w.pass()), "\(decision): the CLI said no; the crash is not the Stop") }
            XCTAssertEqual(w.records.pending, .absent)
            XCTAssertEqual(w.obs.intent, intent(.running, 3), "Briglia is brought back, as after any crash")
        }
        // The controls: an acceptance, by the reply or by what the child wrote as it left, ends as a Stop.
        var w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(stop(decision: .accepted, cancelling: true))), gone)
        for _ in 0 ..< 4 { _ = w.pass() }
        XCTAssertEqual(w.obs.intent.value?.desired, .stopped)
        var left = gone
        left.exit = .value(ExitRecord(nonce: "n0", reason: .stop, requestID: "a1", intentCounter: 3))
        w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(stop(decision: nil, cancelling: true))), left)
        for _ in 0 ..< 4 { _ = w.pass() }
        XCTAssertEqual(w.obs.intent.value?.desired, .stopped, "the exit record carries the attempt: accepted, the cancel came too late")
        // An exit record of another launch, or for another request, is no acceptance.
        left.exit = .value(ExitRecord(nonce: "another", reason: .stop, requestID: "a1", intentCounter: 3))
        w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(stop(decision: nil, cancelling: true))), left)
        for _ in 0 ..< 4 { XCTAssertFalse(writesIntent(w.pass())) }
    }

    func testAHandoverAcceptedAtExitGoesOnAlsoUnderACancel() {
        // A hosted child was asked to hand over for a Telegram pairing; it accepted, the reply was lost, the
        // user pressed Cancel, and the child left with the attempt in its exit record.
        let op = PendingOperation(id: "t1", kind: .telegram, phase: .handover, counterAtRecord: 3, cancelling: true, target: ownTarget(),
                                  attempt: Attempt(id: "a1", seq: 5), at: 0)
        var gone = Observations(now: 20, intent: intent(.running, 3), recorded: .gone, facts: telegramPaired, boot: "b1")
        gone.exit = .value(ExitRecord(nonce: "n0", reason: .handover, requestID: "a1", intentCounter: 3))
        var w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(op)), gone)
        for _ in 0 ..< 4 { _ = w.pass() }
        XCTAssertEqual(w.records.pending.must.phase, .session, "what was promised follows: the session choices")
        // The record cannot be read on this pass: the operation stays until it can (review round 3, 7).
        gone.exit = .notKnown
        w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(op)), gone)
        for _ in 0 ..< 4 { _ = w.pass() }
        XCTAssertEqual(w.records.pending.must.phase, .handover, "kept, not cleared")
        w.obs.exit = .value(ExitRecord(nonce: "n0", reason: .handover, requestID: "a1", intentCounter: 3))
        for _ in 0 ..< 4 { _ = w.pass() }
        XCTAssertEqual(w.records.pending.must.phase, .session)
        // Without that record, unresolved under a cancel: nothing follows.
        gone.exit = .absent
        w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(op)), gone)
        for _ in 0 ..< 4 { _ = w.pass() }
        XCTAssertEqual(w.records.pending, .absent)
    }

    // MARK: the id on file is acceptance only for a child that is gone or closing (CLI review round 2, 3)

    func testAVisibleButRefusedWriteIsNotTakenForAcceptanceWhileTheChildAnswers() {
        // The CLI's write became visible, its folder flush failed, it refused (`intent_write_failed`) and
        // keeps running; the reply was lost. The file carries the attempt id.
        var obs = Observations(now: 5, intent: intent(.stopped, 4, by: "a1", writer: "cli"), recorded: .alive(stopped: false),
                               answering: hosted(), boot: "b1")
        var w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(stop(decision: nil, cancelling: false))), obs)
        let r = w.pass()
        XCTAssertEqual(w.records.pending.must.phase, .sent, "it answers with its admission open: it accepted nothing")
        XCTAssertFalse(r.quits.isEmpty, "the same attempt is asked again")
        XCTAssertTrue(r.forced.isEmpty)
        // The kept decision arrives: a conditional Off says it could not be saved; nothing is forced.
        w.records.pending = .value(stop(decision: .intentWriteFailed, cancelling: false))
        XCTAssertEqual(w.pass().view, .couldNotSave)
        XCTAssertEqual(w.records.pending, .absent)
        // The refused write is taken back, so that the question stays the user's: on the passes that
        // follow, nothing stops the child by itself while "Turn off anyway?" is open.
        XCTAssertEqual(w.obs.intent.value?.desired, .running)
        for t in 6 ..< 12 {
            w.obs.now = t
            let r = w.pass()
            XCTAssertEqual(r.view, .running)
            XCTAssertEqual(w.records.pending, .absent, "no Stop of the starter's own making")
            XCTAssertTrue(r.forced.isEmpty)
        }
        // A child that does not answer at all says nothing: the attempt stays unresolved, is asked again,
        // and a conditional Off is never forced on the file alone.
        var silent = obs
        silent.answering = nil
        w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(stop(decision: nil, cancelling: false))), silent)
        for t in 5 ..< 80 {
            w.obs.now = t
            let r = w.pass()
            XCTAssertEqual(w.records.pending.must.phase, .sent, "second \(t)")
            XCTAssertTrue(r.forced.isEmpty)
        }
        XCTAssertEqual(w.pass().view, .didNotAnswer)
        // The control (§6.3): the same file with a child that is closing is an accepted Stop.
        obs.answering = HostStatus(instanceID: "i1", pid: child.pid, startTime: child.startTime, taskActive: false, admissionOpen: false, telegram: true)
        w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(stop(decision: nil, cancelling: false))), obs)
        _ = w.pass()
        XCTAssertEqual(w.records.pending.must.phase, .ending)
        // And one that was taken for closing while it was silent, and then answers open, is asked again.
        w.obs.answering = hosted()
        _ = w.pass()
        XCTAssertEqual(w.records.pending.must.phase, .sent)
    }

    // MARK: 7 — what is not known about the other assistants is said after a minute, also while an operation waits

    func testAnOperationThatWaitsForSupervisorEvidenceSaysSoAfterAMinute() {
        // A first On.
        let start = PendingOperation(id: "st", kind: .start, phase: .starting, counterAtRecord: 3, at: 0)
        var obs = Observations(now: 0, intent: intent(.stopped, 3), facts: telegramPaired, boot: "b1", supervisorNotKnown: true)
        var w = world(Records(adoption: adoption, pending: .value(start)), obs)
        XCTAssertEqual(w.pass().view, .notKnown)
        w.obs.now = 59
        XCTAssertEqual(w.pass().view, .notKnown)
        w.obs.now = 61
        let late = w.pass()
        XCTAssertEqual(late.view, .needsAttention("assistants"))
        XCTAssertTrue(late.effects.isEmpty, "nothing is written or launched on it")
        XCTAssertEqual(w.records.pending.must.id, "st", "the operation stays; the window has its Cancel")
        // An Off on a Briglia in Terminal.
        let off = PendingOperation(id: "s1", kind: .stop, phase: .recorded, counterAtRecord: 3,
                                   target: Target(process: terminal, instanceID: "t", owned: false), condition: .idle, at: 0)
        obs = Observations(now: 0, intent: intent(.stopped, 3), target: .alive(stopped: false), boot: "b1", supervisorNotKnown: true)
        w = world(Records(adoption: adoption, pending: .value(off)), obs)
        XCTAssertEqual(w.pass().view, .notKnown)
        w.obs.now = 61
        let said = w.pass()
        XCTAssertEqual(said.view, .needsAttention("assistants"))
        XCTAssertTrue(said.quits.isEmpty)
        // A move nobody was asked for yet, cancelled while that is not known: withdrawn at once.
        var move = PendingOperation(id: "m1", kind: .move, phase: .handover, counterAtRecord: 3,
                                    target: Target(process: terminal, instanceID: "t", owned: false), at: 0)
        move.cancelling = true
        w = world(Records(adoption: adoption, pending: .value(move)), obs)
        _ = w.pass()
        XCTAssertEqual(w.records.pending, .absent)
    }

    // MARK: review round 4

    func testASettledCancelOrAStoredRefusalGovernsTheVisibleWrite() {
        // The CLI's refused write is visible (`stopped`, by the attempt); its refusal reply was lost; the user pressed
        // Cancel after the silence, and the CLI, which never accepted, answers `cancelled`.
        let visible = intent(.stopped, 4, by: "a1", writer: "cli")
        var obs = Observations(now: 5, intent: visible, recorded: .alive(stopped: false), answering: hosted(), boot: "b1")
        var w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(stop(decision: .cancelled, cancelling: true))), obs)
        _ = w.pass()
        XCTAssertEqual(w.records.pending, .absent)
        XCTAssertEqual(w.obs.intent.value?.desired, .running, "the refused write is put back with the cancel")
        for t in 6 ..< 10 {
            w.obs.now = t
            XCTAssertEqual(w.pass().view, .running)
            XCTAssertEqual(w.records.pending, .absent, "nothing stops the child after the user cancelled")
        }
        // The refusal was stored, and the child crashed before the pass that would have put the file back:
        // the stored refusal governs, not the id on the file. Briglia comes back, as after any crash.
        obs.recorded = .gone
        obs.answering = nil
        w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(stop(decision: .intentWriteFailed, cancelling: false))), obs)
        for _ in 0 ..< 4 { _ = w.pass() }
        XCTAssertEqual(w.records.pending, .absent)
        XCTAssertEqual(w.obs.intent.value?.desired, .running)
        // The control (§6.3): gone, undecided, the file carries the attempt: accepted.
        w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(stop(decision: nil, cancelling: false))), obs)
        for _ in 0 ..< 4 { _ = w.pass() }
        XCTAssertEqual(w.obs.intent.value?.desired, .stopped)
    }

    func testAnUnreadableExitRecordDoesNotHoldAHandoverThatAnotherOwnerSettles() {
        // A restart: the hosted child left, its reply was lost, its exit record cannot be read; a Briglia in Terminal runs now.
        let op = PendingOperation(id: "r1", kind: .restart, phase: .handover, counterAtRecord: 3, target: ownTarget(),
                                  attempt: Attempt(id: "a1", seq: 5), at: 0)
        var gone = Observations(now: 20, intent: intent(.running, 3), recorded: .gone,
                                answering: HostStatus(instanceID: "t", pid: terminal.pid, startTime: terminal.startTime, ownerKind: .terminalChat, telegram: true),
                                boot: "b1")
        gone.exit = .notKnown
        var w = world(Records(adoption: adoption, launch: .value(running(counter: 3)), pending: .value(op)), gone)
        for _ in 0 ..< 4 { _ = w.pass() }
        XCTAssertEqual(w.records.pending, .absent, "someone else runs now: the hand-over is over, whatever the record says")
    }

    func testARecordedOffOfABrigliaInTerminalIsWithdrawnByCancel() {
        func recorded(_ condition: StopCondition, owned: Bool) -> Records {
            Records(adoption: adoption, pending: .value(PendingOperation(
                id: "s1", kind: .stop, phase: .recorded, counterAtRecord: 3,
                target: Target(process: owned ? child : terminal, instanceID: "x", owned: owned), condition: condition, at: 0)))
        }
        XCTAssertEqual(Requests.cancel(id: "s1", recorded(.confirmed, owned: false)), .clear, "nothing was asked of it yet, and nothing was written")
        XCTAssertEqual(Requests.cancel(id: "s1", recorded(.idle, owned: true)), .clear)
        XCTAssertEqual(Requests.cancel(id: "s1", recorded(.confirmed, owned: true)), .nothing, "the starter has stored `stopped` for it already")
    }
}
