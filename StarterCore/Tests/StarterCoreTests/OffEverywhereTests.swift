import XCTest
@testable import StarterCore

/// Design §13: Off pressed in every state of the window's table (plan §21.4).
/// The button and the menu-bar item send the same request, so one press per row.
final class OffEverywhereTests: XCTestCase {
    func established() -> Sim {
        var s = Sim(adoption: adopted(established: true))
        s.intent = intent(.running, 3)
        return s
    }

    func assertOff(_ s: Sim, launchesBefore: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(s.violations, [], file: file, line: line)
        XCTAssertFalse(s.ownAlive, file: file, line: line)
        XCTAssertEqual(s.intent.value?.desired, .stopped, file: file, line: line)
        XCTAssertEqual(s.records.pending, .absent, file: file, line: line)
        XCTAssertEqual(s.records.launch.value?.owesSweep ?? false, false, file: file, line: line)
        XCTAssertEqual(s.launches, launchesBefore, "nothing is launched afterwards", file: file, line: line)
        XCTAssertEqual(s.views.last, .off, file: file, line: line)
    }

    /// Row 2: Needs attention (a held generation).
    func testRow2NeedsAttention() {
        var s = Sim()
        s.readyDelay = nil
        s.pressOn()
        s.run(110)
        XCTAssertEqual(s.views.last, .needsAttention("not_ready"))
        let launches = s.launches
        guard case .record = s.pressOff(.idle) else { return XCTFail() }
        s.run(20)
        assertOff(s, launchesBefore: launches)
    }

    /// Row 3: already turning off. A second press does nothing; the first completes.
    func testRow3AlreadyTurningOff() {
        var s = established()
        s.quitExitDelay = 8
        s.run(15)
        guard case .record(let first) = s.pressOff(.idle) else { return XCTFail() }
        s.run(3)
        XCTAssertEqual(s.views.last, .turningOff)
        XCTAssertEqual(s.pressOff(.idle), .nothing)
        XCTAssertEqual(s.records.pending.value?.id, first.id)
        s.run(30)
        assertOff(s, launchesBefore: 1)
    }

    /// Row 3a: a pairing start shows its code. Off ends the child; nothing is established.
    func testRow3aPairing() {
        var s = Sim()
        StoryTests.pairingSetup(&s)
        let f = s.fresh()
        s.apply(Requests.beginPairing(instance: nil, s.records, s.observe(), fresh: f))
        s.run(15) { $0.heartbeat() }
        XCTAssertEqual(s.views.last, .pairing)
        XCTAssertTrue(s.ownReady)
        guard case .record(let stop) = s.pressOff(.idle) else { return XCTFail() }
        XCTAssertEqual(stop.kind, .stop)
        s.run(20)
        assertOff(s, launchesBefore: 1)
        XCTAssertFalse(s.records.adoption.value!.hostedEstablished)
    }

    /// Row 5: a task in progress. The conditional Off is refused, nothing is written, the app asks.
    func testRow5BusyAsksAndWritesNothing() {
        var s = established()
        s.run(15)
        s.own?.model.taskActive = true
        s.pressOff(.idle)
        s.run(10)
        XCTAssertTrue(s.views.contains(.busyAsk))
        XCTAssertEqual(s.intent, intent(.running, 3), "the intent was not touched")
        XCTAssertEqual(s.records.pending, .absent)
        XCTAssertTrue(s.ownReady, "and Briglia keeps running, also across a starter restart")
        s.starterDies()
        s.run(10)
        XCTAssertTrue(s.ownReady)
        XCTAssertEqual(s.violations, [])
    }

    /// Row 7: starting, with the starter dying right after the press.
    func testRow7Starting() {
        var s = established()
        s.readyDelay = 40
        s.run(5)
        XCTAssertEqual(s.views.last, .starting)
        s.pressOff(.idle)
        s.starterDies()
        s.run(20)
        assertOff(s, launchesBefore: 1)
    }

    /// Telegram review round 1, note: a receipt that could not be read is not "no receipt". The operation stays in
    /// `session` and the view says not known, so nothing gives it up on that answer; read with this receipt, it starts.
    func testAReceiptThatCannotBeReadDecidesNothing() {
        var s = Sim()
        s.facts = Facts(telegram: false, phonesPaired: 0, phoneSwitchSaved: false, telegramPairOperationKnown: false)
        let f = s.fresh()
        s.apply(Requests.beginTelegram(instance: nil, seenCounter: s.observe().intent.value?.counter, s.records, s.observe(), fresh: f))
        s.run(3)
        XCTAssertEqual(s.views.last, .notKnown)
        XCTAssertEqual(s.records.pending.value?.phase, .session)
        guard let id = s.records.pending.value?.id else { return XCTFail("no operation") }
        s.facts = Facts(telegram: true, phonesPaired: 0, phoneSwitchSaved: false, telegramPairOperation: id)
        s.run(3)
        XCTAssertNotEqual(s.records.pending.value?.phase, .session, "the receipt read: the ordinary start")
    }

    /// Telegram review round 2, finding 2: the operation is admitted only under the saved choice the window's intro was
    /// made from. Another counter (the saved choice changed since, or the intro saw none) is refused as stale, and
    /// nothing is recorded; the same one is admitted.
    func testTelegramIsAdmittedOnlyUnderTheSavedChoiceTheIntroWasMadeFrom() {
        var s = Sim()
        s.facts = Facts(telegram: false, phonesPaired: 0, phoneSwitchSaved: false)
        s.intent = .value(Intent(desired: .stopped, counter: 7, writer: "starter", requestID: nil, at: 0))
        let f = s.fresh()
        XCTAssertEqual(Requests.beginTelegram(instance: nil, seenCounter: 6, s.records, s.observe(), fresh: f), .refused(.stale))
        XCTAssertEqual(Requests.beginTelegram(instance: nil, seenCounter: nil, s.records, s.observe(), fresh: f), .refused(.stale))
        s.intent = .notKnown
        XCTAssertNotEqual(Requests.beginTelegram(instance: nil, seenCounter: 7, s.records, s.observe(), fresh: f).recorded, true,
                          "a saved choice that cannot be read admits nothing")
        s.intent = .value(Intent(desired: .stopped, counter: 7, writer: "starter", requestID: nil, at: 0))
        XCTAssertEqual(Requests.beginTelegram(instance: nil, seenCounter: 7, s.records, s.observe(), fresh: f).recorded, true)
    }

    /// Row 8: an operation with nothing running (a Telegram session, a move after the Terminal Briglia left).
    func testRow8OperationWithNothingRunning() {
        var s = Sim()
        s.facts = Facts(telegram: false, phonesPaired: 0, phoneSwitchSaved: false)
        let f = s.fresh()
        s.apply(Requests.beginTelegram(instance: nil, seenCounter: s.observe().intent.value?.counter, s.records, s.observe(), fresh: f))
        s.run(5)
        XCTAssertEqual(s.views.last, .telegramSession)
        guard case .record(let stop) = s.pressOff(.idle) else { return XCTFail() }
        XCTAssertNil(stop.target); XCTAssertEqual(stop.condition, .confirmed)
        s.run(10)
        assertOff(s, launchesBefore: 0)
        // The receipt arriving afterwards starts nothing: the operation is gone.
        s.facts = Facts(telegram: true, phonesPaired: 0, phoneSwitchSaved: false, telegramPairOperation: "O101")
        s.run(10)
        XCTAssertEqual(s.launches, 0)

        var m = Sim()
        m.outside = Sim.terminalBriglia()
        m.quitExitDelay = 0
        let g = m.fresh()
        m.apply(Requests.beginMove(instance: "t", whenIdle: false, m.records, m.observe(), fresh: g))
        while m.outside?.alive == true { m.tick() }
        m.tick()                                    // the move is now `starting`; nothing is launched yet
        XCTAssertEqual(m.records.pending.value?.phase, .starting)
        m.pressOff(.idle)
        m.run(15)
        XCTAssertEqual(m.launches, 0)
        XCTAssertEqual(m.records.pending, .absent)
        XCTAssertEqual(m.intent.value?.desired, .stopped)
        XCTAssertEqual(m.violations, [])
    }

    /// Row 9: the child crashed; the backoff is running.
    func testRow9CrashBackoff() {
        var s = established()
        s.crashAfter = [0: 5, 1: 5, 2: 5]
        s.run(8)                                    // it crashed at 5; the first backoff runs
        XCTAssertFalse(s.ownAlive)
        XCTAssertEqual(s.records.launch.value?.crashes.count, 1)
        let launches = s.launches
        s.pressOff(.idle)
        s.run(40)
        assertOff(s, launchesBefore: launches)
    }

    /// Rows 10 and 11: a Briglia the starter did not launch. Busy: refused, nothing written, left alone.
    func testRow10OutsideBusy() {
        var s = established()
        s.outside = Sim.terminalBriglia(task: true)
        s.run(3)
        XCTAssertEqual(s.views.last, .anotherOwner)
        s.pressOff(.idle)
        s.run(10)
        XCTAssertTrue(s.views.contains(.busyAsk))
        XCTAssertEqual(s.outside?.alive, true)
        XCTAssertEqual(s.intent, intent(.running, 3))
        XCTAssertEqual(s.records.pending, .absent)
        // Confirmed: it turns off, and the hosted intent does not bring Briglia back.
        s.pressOff(.confirmed)
        s.run(15)
        XCTAssertEqual(s.outside?.alive, false)
        assertOff(s, launchesBefore: 0)
    }

    /// Row 10 with a second Briglia started in between: the newcomer is left alone.
    func testRow10ANewcomerIsLeftAlone() {
        var s = established()
        s.outside = Sim.terminalBriglia()
        s.quitExitDelay = 2
        s.run(3)
        s.pressOff(.idle)
        while s.outside?.alive == true { s.tick() }
        // Before the starter looks again, another Briglia has taken its place.
        var newcomer = Sim.terminalBriglia()
        newcomer.id = ProcessIdentity(pid: 888, startTime: s.now, boot: "b1")
        newcomer.model = QuitModel(instanceID: "t2", hosted: false)
        s.outside = newcomer
        s.run(15)
        XCTAssertEqual(s.outside?.alive, true)
        XCTAssertEqual(s.sentQuits.count, 1, "no quit for the newcomer")
        XCTAssertEqual(s.intent.value?.desired, .stopped, "the decision was about the recorded target")
        XCTAssertEqual(s.records.pending, .absent)
        XCTAssertEqual(s.violations, [])
    }

    /// Row 10: the user cancels an Off whose reply never came; the target then leaves by itself.
    func testRow10CancelledThenGoneWritesNothing() {
        var s = established()
        s.outside = Sim.terminalBriglia()
        s.outside?.readyAt = 3                      // it shows as running, then stops answering the socket
        s.run(4)
        s.pressOff(.idle)
        s.run(1)
        s.outside?.readyAt = nil
        s.run(40)
        XCTAssertEqual(s.views.last, .didNotAnswer)
        XCTAssertNotNil(s.records.pending.value, "an unresolved attempt is never dropped")
        s.cancelPending()
        s.run(5)
        XCTAssertEqual(s.records.pending.value?.cancelling, true)
        s.end(\.outside, reason: nil)
        s.run(5)
        XCTAssertEqual(s.records.pending, .absent)
        XCTAssertEqual(s.intent, intent(.running, 3), "the user's last word was 'do not'")
        XCTAssertEqual(s.violations, [])
    }

    /// Rows 12 and 13: something holds the lease and nothing answers (an older CLI, a settings commit).
    func testRows12And13LeaseHeldNobodyAnswers() {
        var s = Sim(adoption: adopted(established: true))
        s.intent = intent(.stopped, 4)
        s.externalLease = true
        s.run(5)
        XCTAssertEqual(s.pressOff(.idle), .refused(.off))
        XCTAssertTrue(s.sentQuits.isEmpty)

        // With a running intent the starter waits for the lease without launching into it; Off ends the waiting.
        var t = established()
        t.externalLease = true
        t.run(12)
        XCTAssertEqual(t.views.last, .oneMoment(leaseLabel: nil))
        XCTAssertEqual(t.launches, 0, "nothing is launched into a held lease")
        let launches = t.launches
        t.pressOff(.idle)
        t.run(10)
        t.externalLease = false
        t.run(20)
        assertOff(t, launchesBefore: launches)
    }

    /// Rows 14 and 15: nothing runs.
    func testRows14And15AlreadyOff() {
        var s = Sim(adoption: adopted(established: true))
        s.intent = intent(.stopped, 4)
        s.run(3)
        XCTAssertEqual(s.pressOff(.idle), .refused(.off))
        var none = Sim()
        none.run(3)
        XCTAssertEqual(none.pressOff(.confirmed), .refused(.off))
        XCTAssertEqual(none.intent, .absent)
    }

    /// Row 16 turning into row 2: the records cannot be read.
    func testRow16Unreadable() {
        var s = established()
        s.records.pending = .notKnown
        XCTAssertEqual(s.pressOff(.confirmed), .refused(.needsAttention("records")))
        s.run(5)
        XCTAssertEqual(s.launches, 0)
        XCTAssertEqual(s.views.last, .needsAttention("records"))
    }

    /// The window's "Turn off anyway" after no answer, with the old request arriving late.
    func testTurnOffAnywayAfterSilence() {
        var s = established()
        s.run(15)
        s.own?.readyAt = nil                        // alive, and silent on the socket
        // The Off was pressed on what the window last showed.
        let o: Observations = { var o = s.observe(); o.answering = s.status(s.own!); return o }()
        let f = s.fresh()
        s.apply(Requests.stop(instance: o.answering?.instanceID, condition: .idle, s.records, o, fresh: f))
        s.run(3)
        // The Off stays what the user pressed: bound to that child, conditional. Nothing written, nothing forced.
        XCTAssertEqual(s.records.pending.must.condition, .idle)
        XCTAssertEqual(s.records.pending.must.target?.owned, true)
        XCTAssertEqual(s.records.pending.must.phase, .sent)
        s.run(40)
        XCTAssertEqual(s.views.last, .didNotAnswer, "silence asks the user; it never becomes a forced Off by itself")
        XCTAssertEqual(s.records.pending.must.condition, .idle)
        XCTAssertEqual(s.intent, intent(.running, 3))
        XCTAssertTrue(s.ownAlive)
        // The user confirms with the window's "Turn off anyway", which names the pending Stop itself: the
        // starter's own decision, the forced path only after `stopped` is stored.
        let anyway = s.fresh()
        s.apply(Requests.stopAnyway(id: s.records.pending.must.id, s.records, s.observe(), fresh: anyway))
        s.run(60)
        assertOff(s, launchesBefore: 1)
    }
}

private extension RequestResult {
    var recorded: Bool { if case .record = self { return true } else { return false } }
}
