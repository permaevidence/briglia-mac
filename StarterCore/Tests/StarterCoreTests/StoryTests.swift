import XCTest
@testable import StarterCore

/// Design §13: whole stories against a simulated Briglia, each also with the
/// starter dying before every effect of every pass and between the steps of
/// every launch, and with every stored file made unreadable at every pass.
final class StoryTests: XCTestCase {
    typealias O = Sim.Outcome

    static let on = O(on: true, childAlive: true, desired: .running, pending: nil, established: true,
                      outsideAlive: false, sweepOwed: false, hold: nil)
    static func off(established: Bool = true, desired: Desired? = .stopped) -> O {
        O(on: false, childAlive: false, desired: desired, pending: nil, established: established,
          outsideAlive: false, sweepOwed: false, hold: nil)
    }
    /// Off, with nothing left behind and nothing that would start by itself.
    static func cleanlyOff(_ o: O) -> Bool {
        !o.on && !o.childAlive && o.pending == nil && o.desired != .running && !o.established && !o.sweepOwed && !o.outsideAlive
    }

    static func pairingSetup(_ s: inout Sim) {
        s.facts = Facts(telegram: false, phonesPaired: 0, phoneSwitchSaved: true)
        s.childTelegram = false
        s.childSwitchSaved = true
    }

    func testFirstOn() {
        verify(Story(name: "first On", ticks: 40, setup: { _ in },
                     script: { s in if s.now == 0 { s.pressOn() } }, expect: Self.on))
    }

    func testOnThenOff() {
        verify(Story(name: "On, then Off when idle", ticks: 80, setup: { _ in },
                     script: { s in
                         if s.now == 0 { s.pressOn() }
                         if s.now == 20 { s.pressOff(.idle) }
                     }, expect: Self.off()))
    }

    func testOffBeforeReady() {
        verify(Story(name: "Off before the child is ready", ticks: 60, setup: { s in s.readyDelay = 30 },
                     script: { s in
                         if s.now == 0 { s.pressOn() }
                         if s.now == 5 { s.pressOff(.idle) }
                     }, expect: Self.off(established: false)))
    }

    func testCrashOnceThenUp() {
        verify(Story(name: "the first launch crashes before it is ready", ticks: 60, setup: { s in s.crashAfter = [0: 1] },
                     script: { s in if s.now == 0 { s.pressOn() } }, expect: Self.on))
    }

    func testBusyThenConfirmedOff() {
        verify(Story(name: "Off meets a task, then the user confirms", ticks: 80, setup: { _ in },
                     script: { s in
                         if s.now == 0 { s.pressOn() }
                         if s.now == 12 { s.own?.model.taskActive = true }
                         if s.now == 20 { s.pressOff(.idle) }
                         if s.now == 25 { s.pressOff(.confirmed) }
                     }, expect: Self.off()))
    }

    func testOffWithEveryReplyLost() {
        verify(Story(name: "Off, and no reply ever arrives", ticks: 80, setup: { s in s.dropReplies = true },
                     script: { s in
                         if s.now == 0 { s.pressOn() }
                         if s.now == 20 { s.pressOff(.idle) }
                     }, expect: Self.off()))
    }

    func testOffOnATerminalBrigliaWithARunningIntent() {
        verify(Story(name: "Off on a Briglia in Terminal while the hosted intent says running", ticks: 60,
                     setup: { s in
                         s.records.adoption = .value(adopted(established: true))
                         s.intent = intent(.running, 7)
                         s.outside = Sim.terminalBriglia()
                     },
                     script: { s in if s.now == 5 { s.pressOff(.idle) } }, expect: Self.off()))
    }

    func testMove() {
        verify(Story(name: "the move", ticks: 60, setup: { s in s.outside = Sim.terminalBriglia() },
                     script: { s in
                         if s.now == 2 { let f = s.fresh(); s.apply(Requests.beginMove(instance: "t", whenIdle: false, s.records, s.observe(), fresh: f)) }
                     }, expect: Self.on))
    }

    func testMoveWhenIdle() {
        verify(Story(name: "the move, when idle", ticks: 90, setup: { s in s.outside = Sim.terminalBriglia(task: true) },
                     script: { s in
                         if s.now == 2 { let f = s.fresh(); s.apply(Requests.beginMove(instance: "t", whenIdle: true, s.records, s.observe(), fresh: f)) }
                         if s.now == 30 { s.outside?.model.taskActive = false }
                     }, expect: Self.on))
    }

    /// §19 correction 2b, as a whole story.
    func testOffDuringAnAcceptedMove() {
        verify(Story(name: "Off pressed after the move's hand-over was accepted", ticks: 60,
                     setup: { s in
                         s.records.adoption = .value(adopted(established: true))
                         s.intent = intent(.running, 7)
                         s.outside = Sim.terminalBriglia()
                         s.quitExitDelay = 6
                     },
                     script: { s in
                         if s.now == 2 { let f = s.fresh(); s.apply(Requests.beginMove(instance: "t", whenIdle: false, s.records, s.observe(), fresh: f)) }
                         if s.now == 6 { s.pressOff(.idle) }
                     }, expect: Self.off()))
    }

    func testPairingStartAndPromotion() {
        verify(Story(name: "an iPhone pairing start that is promoted", ticks: 80, setup: Self.pairingSetup,
                     script: { s in
                         s.heartbeat()
                         if s.now == 0 { let f = s.fresh(); s.apply(Requests.beginPairing(instance: nil, s.records, s.observe(), fresh: f)) }
                         if s.now >= 20, s.records.pending.value?.phoneBaseline != nil { s.own?.phones = 1 }
                     }, expect: Self.on, alsoAfterDeath: Self.cleanlyOff))
    }

    // MARK: Beta B design §6.1: switching pairing from the app back on

    /// Item 1: nothing is launched before the app's first heartbeat, and without it the operation ends at 10 s.
    func testAPairingStartWaitsForTheAppsAcknowledgement() {
        var s = Sim()
        Self.pairingSetup(&s)
        s.run(30) { s in
            if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
        }
        XCTAssertFalse(s.trace.flatMap { $0 }.contains { if case .launch = $0 { return true } else { return false } }, "nothing launched")
        XCTAssertEqual(s.records.pending, .absent, "ended without an acknowledgement")
        XCTAssertNil(s.own)
        // Acknowledged within the limit: it goes on.
        verify(Story(name: "a pairing start acknowledged after 8 s", ticks: 80, setup: Self.pairingSetup,
                     script: { s in
                         if s.now >= 8 { s.heartbeat() }
                         if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
                         if s.now >= 30, s.records.pending.value?.phoneBaseline != nil { s.own?.phones = 1 }
                     }, expect: Self.on, alsoAfterDeath: Self.cleanlyOff))
    }

    /// Items 1 and 2: a cancel, or a withdrawal that has arrived, before the acknowledgement ends the start at once
    /// (nothing was asked of anyone), not at the acknowledgement's limit, and launches nothing.
    func testACancelBeforeTheAcknowledgementEndsTheStartAtOnce() {
        for withdrawnOnly in [false, true] {
            var s = Sim()
            Self.pairingSetup(&s)
            s.run(3) { s in
                if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
                if s.now == 1, let id = s.records.pending.value?.id {
                    if withdrawnOnly { s.withdrawnHere.insert(id) } else { s.cancelPending() }
                }
            }
            XCTAssertEqual(s.records.pending, .absent, "ended at once, not at the 10 s limit (withdrawn only: \(withdrawnOnly))")
            XCTAssertFalse(s.trace.flatMap { $0 }.contains { if case .launch = $0 { return true } else { return false } })
        }
    }

    /// Item 2: a withdrawal that has arrived after the acknowledgement, before the pass that would launch, launches nothing.
    func testAWithdrawalBeforeTheLaunchLaunchesNothing() {
        var s = Sim()
        Self.pairingSetup(&s)
        s.run(20) { s in
            if s.now == 0 {
                s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) }
                s.heartbeat()                                                    // acknowledged
                if let id = s.records.pending.value?.id { s.withdrawnHere.insert(id) }  // and withdrawn, before any pass
            }
        }
        XCTAssertFalse(s.trace.flatMap { $0 }.contains { if case .launch = $0 { return true } else { return false } }, "nothing launched")
        XCTAssertEqual(s.records.pending, .absent)
        XCTAssertNotEqual(s.intent.value?.desired, .running)
    }

    // MARK: Beta B, B4 implementation review round 1

    /// Findings 2 and 4: a starter that has just restarted acts for a pairing window only once it has heard from it in
    /// this process. The window closed as the starter died; a new phone then pairs with the code still open: nothing is
    /// promoted, and the start ends by the window's silence. With the window still open (its heartbeats go on), the same
    /// new phone promotes.
    func testARestartedStarterActsOnlyForAWindowItHasHeardFrom() {
        func run(windowOpen: Bool) -> Sim {
            var s = Sim()
            Self.pairingSetup(&s)
            s.run(60) { s in
                if s.now < 20 || windowOpen { s.heartbeat() }
                if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
                if s.now == 20 { s.starterDies() }
                if s.now >= 21, s.records.pending.value?.phoneBaseline != nil { s.own?.phones = 1 }
            }
            return s
        }
        let closed = run(windowOpen: false)
        XCTAssertNotEqual(closed.intent.value?.desired, .running, "no promotion for a window this starter never heard from")
        XCTAssertEqual(closed.records.pending, .absent)
        XCTAssertFalse(closed.own?.alive == true, "the pairing child was ended")
        let open = run(windowOpen: true)
        XCTAssertEqual(open.intent.value?.desired, .running, "the window is heard from: the new phone promotes")
    }

    /// Findings 2 and 4, for the launch and the hand-over: a restarted starter launches nothing, and asks nothing of the
    /// Briglia in Terminal, for a window it has not heard from.
    func testARestartedStarterLaunchesAndAsksNothingForAWindowItHasNotHeardFrom() {
        var s = Sim()
        Self.pairingSetup(&s)
        s.externalLease = true                                     // the launch waits for the lease
        s.run(20) { s in
            if s.now < 5 { s.heartbeat() }                         // the window closes at 5, as the starter dies
            if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
            if s.now == 5 { s.starterDies() }
            if s.now == 6 { s.externalLease = false }              // the lease is free again within the new starter's wait
        }
        XCTAssertEqual(s.launches, 0, "nothing launched for a window the new starter never heard from")
        XCTAssertEqual(s.records.pending, .absent)
        var t = Sim()
        Self.pairingSetup(&t)
        t.outside = Sim.terminalBriglia(telegram: false)
        t.outside?.switchSaved = true
        t.run(30) { t in
            if t.now <= 2 { t.heartbeat() }
            if t.now == 2 { t.begin { Requests.beginPairing(instance: "t", $0, $1, fresh: $2) }; t.heartbeat() }
            if t.now == 3 { t.starterDies() }                       // after the attempt was recorded, before it was sent
        }
        XCTAssertTrue(t.outside?.alive == true, "no quit reached the Briglia in Terminal")
        XCTAssertEqual(t.records.pending, .absent)
    }

    // MARK: Beta B, B4 implementation review round 2

    /// Finding 5: a withdrawn hand-over whose Briglia in Terminal is gone ends without asking anyone, also while the
    /// supervisor cannot be told.
    func testAWithdrawnHandoverWhoseTargetIsGoneEndsBeforeTheSupervisorWait() {
        var s = Sim()
        Self.pairingSetup(&s)
        s.outside = Sim.terminalBriglia(telegram: false)
        s.outside?.switchSaved = true
        s.dropReplies = true                                     // the hand-over's attempt stays undecided
        s.quitExitDelay = 1000                                   // and the Briglia in Terminal does not go yet
        s.run(6) { s in
            s.heartbeat()
            if s.now == 2 { s.begin { Requests.beginPairing(instance: "t", $0, $1, fresh: $2) }; s.heartbeat() }
        }
        XCTAssertNotNil(s.records.pending.value?.attempt, "the attempt is recorded")
        XCTAssertNil(s.records.pending.value?.attempt?.decision, "and undecided")
        // The window closes, and from now on the supervisor cannot be told: the window's silence withdraws the hand-over.
        s.supervisorNotKnown = true
        s.run(15)
        XCTAssertEqual(s.records.pending.value?.cancelling, true)
        // The Briglia in Terminal goes: the withdrawn hand-over ends, asking no one, whatever the supervisor.
        s.end(\.outside, reason: nil)
        s.run(5)
        XCTAssertEqual(s.records.pending, .absent, "ended without waiting for the supervisor")
        XCTAssertEqual(s.launches, 0)
    }

    /// Note: one deadline for the acknowledgement (the operation's `at`), also across a restart. The starter dies before
    /// the deadline and the next one starts after it, so the operation is still pending when the replacement hears the
    /// first heartbeat, late, before its own first pass: it acknowledges nothing, and the start ends.
    func testTheAcknowledgementsDeadlineSpansARestart() {
        var s = Sim()
        Self.pairingSetup(&s)
        s.run(5) { s in if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } } }
        s.starterDies()
        s.now = 12                                                // no pass while no starter runs
        XCTAssertNotNil(s.records.pending.value, "still pending across the deadline")
        s.heartbeat()                                             // the first heartbeat, late, before the first pass
        XCTAssertNotEqual(s.records.pending.value?.acknowledged, true, "a late first heartbeat acknowledges nothing")
        s.run(5) { s in s.heartbeat() }
        XCTAssertEqual(s.records.pending, .absent, "ended by the deadline of its `at`")
        XCTAssertEqual(s.launches, 0)
    }

    /// Round 3, finding 2: a withdrawn hand-over whose cancel the Briglia in Terminal confirmed (it keeps running) ends at
    /// once, also when the supervisor can no longer be told: nothing is left to ask of anyone.
    func testAWithdrawnHandoverThatTerminalCancelledEndsBeforeTheSupervisorWait() {
        var s = Sim()
        Self.pairingSetup(&s)
        s.outside = Sim.terminalBriglia(telegram: false)
        s.outside?.switchSaved = true
        s.dropQuits = true                                        // the hand-over's quit is lost on its way
        s.run(6) { s in
            s.heartbeat()
            if s.now == 2 { s.begin { Requests.beginPairing(instance: "t", $0, $1, fresh: $2) }; s.heartbeat() }
        }
        XCTAssertNotNil(s.records.pending.value?.attempt, "the attempt is recorded")
        XCTAssertNil(s.records.pending.value?.attempt?.decision, "and undecided")
        // The window closes: its silence withdraws the hand-over, and the Briglia in Terminal answers the cancel with
        // `cancelled`. From the pass after that answer was stored, the supervisor cannot be told.
        var settled = false
        s.run(30) { s in
            if !settled, s.records.pending.value?.attempt?.decision == .cancelled { settled = true; s.supervisorNotKnown = true }
        }
        XCTAssertTrue(settled, "the Briglia in Terminal confirmed the cancel")
        XCTAssertEqual(s.records.pending, .absent, "ended without waiting for the supervisor")
        XCTAssertEqual(s.launches, 0)
        XCTAssertEqual(s.outside?.alive, true, "the Briglia in Terminal keeps running")
    }

    /// Finding 4: an acknowledgement on its way (a first heartbeat in time) holds off the deadline only while the window
    /// is heard from.
    func testAnAcknowledgementOnItsWayHoldsOffTheDeadlineOnlyWhileTheWindowIsHeardFrom() {
        let op = PendingOperation(id: "p", kind: .pairing, phase: .launching, counterAtRecord: 0, at: 0, acknowledged: false)
        func result(heartbeatAge: Int, now: Int) -> PassResult? {
            var o = Observations(now: now)
            o.acknowledgedInTime = true
            o.heartbeatAge = heartbeatAge
            let c = Context(adoption: Adoption(executable: "/b", dataRoot: "/d", hostedConsent: true, permissionsPassed: "full"),
                            launch: nil, obs: o, fresh: Fresh(nonce: "n", operationID: "o", attemptID: "a", seq: 1), ownAlive: false, ownReady: false)
            var t = Timers()
            return PairingRules.unacknowledged(op, c, &t)
        }
        XCTAssertEqual(result(heartbeatAge: 1, now: 30), PassResult([], .pairing), "heard from: it waits for the write")
        XCTAssertEqual(result(heartbeatAge: 12, now: 30)?.view, .pairingInterrupted, "silent: the deadline applies")
    }

    /// Finding 5: a pairing start's deadlines come before the generic waits. An unacknowledged hand-over ends at the
    /// acknowledgement's limit while the supervisor cannot be told; an acknowledged start waiting on a held lease ends at
    /// its overall limit.
    func testAPairingStartsDeadlinesComeBeforeAnyWait() {
        var s = Sim()
        Self.pairingSetup(&s)
        s.outside = Sim.terminalBriglia(telegram: false)
        s.outside?.switchSaved = true
        s.run(3) { s in if s.now == 2 { s.begin { Requests.beginPairing(instance: "t", $0, $1, fresh: $2) } } }
        XCTAssertEqual(s.records.pending.value?.phase, .handover)
        s.supervisorNotKnown = true                                      // and the begin reply was lost: no heartbeat
        s.run(15)
        XCTAssertEqual(s.records.pending, .absent, "ended at the acknowledgement's limit, not held by the supervisor wait")
        XCTAssertTrue(s.outside?.alive == true, "nothing was asked of the Briglia in Terminal")
        var w = Sim()
        Self.pairingSetup(&w)
        w.externalLease = true                                           // someone holds the lease and does not answer
        w.run(PairingRules.overallLimit + 5) { w in
            w.heartbeat()                                                // the window stays open
            if w.now == 0 { w.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
        }
        XCTAssertEqual(w.records.pending, .absent, "ended at the overall limit while waiting for the lease")
        XCTAssertEqual(w.launches, 0)
    }

    /// Note 2: the no-code limit runs while the baseline is awaited, also with the window open: a child whose phone list
    /// cannot be read ends after the limit, not after the overall one.
    func testAnUnreadablePhoneListEndsByTheNoCodeLimitWithTheWindowOpen() {
        var s = Sim()
        Self.pairingSetup(&s)
        s.childPhoneListUnreadable = true
        var ended: Int?
        s.run(120) { s in
            s.heartbeat()
            if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
            // The window asks for a code only once the baseline is taken: here it never is, so no code is ever open.
            s.own?.pairingOpen = false
            if ended == nil, s.now > 5, s.records.pending == .absent { ended = s.now }
        }
        XCTAssertNotNil(ended)
        XCTAssertLessThan(ended ?? .max, PairingRules.noCodeLimit + 30, "within the no-code limit of the child's readiness")
        XCTAssertNotEqual(s.intent.value?.desired, .running)
    }

    /// Note 1: a first heartbeat that arrived in time counts before the queue has written the acknowledgement.
    func testAnAcknowledgementThatArrivedInTimeIsNotEndedBeforeTheQueueWritesIt() {
        let op = PendingOperation(id: "p", kind: .pairing, phase: .launching, counterAtRecord: 0, at: 0, acknowledged: false)
        var o = Observations(now: 12)
        o.acknowledgedInTime = true
        let c = Context(adoption: Adoption(executable: "/b", dataRoot: "/d", hostedConsent: true, permissionsPassed: "full"),
                        launch: nil, obs: o, fresh: Fresh(nonce: "n", operationID: "o", attemptID: "a", seq: 1), ownAlive: false, ownReady: false)
        var t = Timers()
        XCTAssertEqual(PairingRules.unacknowledged(op, c, &t), PassResult([], .pairing), "acknowledged in time: it waits for the record, not ended")
        var late = o
        late.acknowledgedInTime = false
        let lateContext = Context(adoption: c.adoption, launch: nil, obs: late, fresh: c.fresh, ownAlive: false, ownReady: false)
        XCTAssertEqual(PairingRules.unacknowledged(op, lateContext, &t)?.view, .pairingInterrupted, "no heartbeat in time: it ends")
    }

    /// Item 2: a withdrawal counts from its arrival, before the queue has written it.
    func testAWithdrawalCountsFromItsArrival() {
        for at in [3, 6, 20] {                                      // before the launch, while it starts, with the code shown
            verify(Story(name: "a withdrawal noted at \(at) s and never written", ticks: 80, setup: Self.pairingSetup,
                         script: { s in
                             // The window closes at `at`: its heartbeats stop, and its cancel is noted but never written.
                             if s.now < at { s.heartbeat() }
                             if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
                             if s.now == at, let id = s.records.pending.value?.id { s.withdrawnHere.insert(id) }
                             if s.now >= 25, s.records.pending.value?.phoneBaseline != nil { s.own?.phones = 1 }
                         }, expect: Self.off(established: false), alsoAfterDeath: Self.cleanlyOff))
        }
    }

    /// Item 4: a Mac that already has a paired phone is not promoted by it; only a new phone id promotes.
    func testOnlyANewPhonePromotes() {
        var s = Sim()
        Self.pairingSetup(&s)
        s.childPhones = 1
        s.run(25) { s in
            s.heartbeat()
            if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
        }
        XCTAssertEqual(s.records.pending.value?.phoneBaseline, ["phone-0"], "the phone it had is the baseline")
        XCTAssertNotEqual(s.intent.value?.desired, .running, "an earlier phone promotes nothing")
        verify(Story(name: "a new phone on a Mac with an earlier one", ticks: 80,
                     setup: { s in Self.pairingSetup(&s); s.childPhones = 1 },
                     script: { s in
                         s.heartbeat()
                         if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
                         if s.now >= 30, s.records.pending.value?.phoneBaseline != nil { s.own?.phones = 2 }
                     }, expect: Self.on, alsoAfterDeath: Self.cleanlyOff))
        // The earlier phone removed and a new one paired: as many phones as before, one of them new. It promotes.
        verify(Story(name: "a new phone in place of the earlier one", ticks: 80,
                     setup: { s in Self.pairingSetup(&s); s.childPhones = 1 },
                     script: { s in
                         s.heartbeat()
                         if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
                         if s.now >= 30, s.records.pending.value?.phoneBaseline != nil { s.own?.firstPhone = 1 }
                     }, expect: Self.on, alsoAfterDeath: Self.cleanlyOff))
    }

    /// Item 4: a phone list that cannot be read takes no baseline and promotes nothing; the start ends by its limits.
    func testAnUnreadablePhoneListPromotesNothing() {
        verify(Story(name: "an unreadable phone list", ticks: 120,
                     setup: { s in Self.pairingSetup(&s); s.childPhoneListUnreadable = true },
                     script: { s in
                         if s.now < 40 { s.heartbeat() }
                         if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
                         if s.now >= 20 { s.own?.phones = 1 }
                     }, expect: Self.off(established: false), alsoAfterDeath: Self.cleanlyOff))
        var s = Sim()
        Self.pairingSetup(&s)
        s.childPhoneListUnreadable = true
        s.run(25) { s in
            s.heartbeat()
            if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
        }
        XCTAssertEqual(s.records.pending.value?.phase, .code)
        XCTAssertNil(s.records.pending.value?.phoneBaseline, "no baseline, so no code may be shown")
    }

    func testPairingWindowClosed() {
        verify(Story(name: "the pairing window is closed", ticks: 80, setup: Self.pairingSetup,
                     script: { s in
                         if s.now < 15 { s.heartbeat() }
                         if s.now == 0 { let f = s.fresh(); s.apply(Requests.beginPairing(instance: nil, s.records, s.observe(), fresh: f)) }
                         if s.now == 15 { s.cancelPending() }
                     }, expect: Self.off(established: false), alsoAfterDeath: Self.cleanlyOff))
    }

    func testPairingAppDies() {
        verify(Story(name: "the app dies during a pairing start", ticks: 80, setup: Self.pairingSetup,
                     script: { s in
                         if s.now < 15 { s.heartbeat() }
                         if s.now == 0 { let f = s.fresh(); s.apply(Requests.beginPairing(instance: nil, s.records, s.observe(), fresh: f)) }
                     }, expect: Self.off(established: false), alsoAfterDeath: Self.cleanlyOff))
    }

    func testRestart() {
        verify(Story(name: "restart", ticks: 80, setup: { _ in },
                     script: { s in
                         if s.now == 0 { s.pressOn() }
                         if s.now == 20, let i = s.shownInstance {
                             let f = s.fresh(); s.apply(Requests.beginRestart(instance: i, whenIdle: false, s.records, s.observe(), fresh: f))
                         }
                     }, expect: Self.on))
    }

    func testSwitch() {
        verify(Story(name: "the starter switch", ticks: 80, setup: { _ in },
                     script: { s in
                         if s.now == 0 { s.pressOn() }
                         if s.now == 20 { let f = s.fresh(); s.apply(Requests.beginSwitch(s.records, s.observe(), fresh: f)) }
                     }, expect: Self.on))
    }

    func testTelegramOnAStoppedInstall() {
        verify(Story(name: "Telegram pairing on a stopped install", ticks: 60,
                     setup: { s in s.facts = Facts(telegram: false, phonesPaired: 0, phoneSwitchSaved: false) },
                     script: { s in
                         if s.now == 0 { let f = s.fresh(); s.apply(Requests.beginTelegram(instance: nil, seenCounter: s.observe().intent.value?.counter, s.records, s.observe(), fresh: f)) }
                         if s.now == 10, let op = s.records.pending.value, op.kind == .telegram, op.phase == .session {
                             s.facts = Facts(telegram: true, phonesPaired: 0, phoneSwitchSaved: false, telegramPairOperation: op.id)
                         }
                     }, expect: Self.on))
    }

    func testTelegramLeftOff() {
        verify(Story(name: "Telegram pairing, then Leave it off", ticks: 60,
                     setup: { s in s.facts = Facts(telegram: false, phonesPaired: 0, phoneSwitchSaved: false) },
                     script: { s in
                         if s.now == 0 { let f = s.fresh(); s.apply(Requests.beginTelegram(instance: nil, seenCounter: s.observe().intent.value?.counter, s.records, s.observe(), fresh: f)) }
                         if s.now == 10 { s.cancelPending() }
                     }, expect: Self.off(established: false, desired: nil)))
    }

    /// A bot that was configured before a cancelled attempt proves nothing about this attempt.
    func testTelegramConfiguredWithoutTheReceiptStartsNothing() {
        verify(Story(name: "Telegram configured, but not by this operation", ticks: 60,
                     setup: { s in s.facts = Facts(telegram: true, phonesPaired: 0, phoneSwitchSaved: false, telegramPairOperation: "an older one") },
                     script: { s in
                         if s.now == 0 { let f = s.fresh(); s.apply(Requests.beginTelegram(instance: nil, seenCounter: s.observe().intent.value?.counter, s.records, s.observe(), fresh: f)) }
                     }, expect: O(on: false, childAlive: false, desired: nil, pending: .telegram, established: false,
                                  outsideAlive: false, sweepOwed: false, hold: nil)))
    }

    func testNotReadyThenTryAgain() {
        verify(Story(name: "never ready, then Try again", ticks: 320, setup: { s in s.readyDelay = nil },
                     script: { s in
                         if s.now == 0 { s.pressOn() }
                         if s.views.last == .needsAttention("not_ready"), s.records.pending == .absent,
                            s.records.launch.value?.hold == .notReady, s.records.launch.value?.owesSweep == false {
                             s.readyDelay = 3
                             s.pressRetry()
                         }
                     }, expect: Self.on))
    }

    func testCrashLoopHolds() {
        var always: [Int: Int] = [:]
        for i in 0..<40 { always[i] = 1 }
        let held = O(on: false, childAlive: false, desired: .running, pending: nil, established: false,
                     outsideAlive: false, sweepOwed: false, hold: .crashLoop)
        verify(Story(name: "every launch crashes", ticks: 260, setup: { s in s.crashAfter = always },
                     script: { s in if s.now == 0 { s.pressOn() } }, expect: held))
        // And nothing is launched afterwards, however long it is left alone.
        var s = Story(name: "", ticks: 260, setup: { s in s.crashAfter = always }, script: { s in if s.now == 0 { s.pressOn() } }, expect: held).play()
        let launchesAtHold = s.launches
        s.run(900)
        XCTAssertEqual(s.launches, launchesAtHold)
        XCTAssertEqual(s.views.last, .needsAttention("crash_loop"))
    }

    func testLoginStartByTheStandingRule() {
        verify(Story(name: "a new login: the intent says running", ticks: 40,
                     setup: { s in
                         s.records.adoption = .value(adopted(established: true))
                         s.intent = intent(.running, 3)
                     }, script: { _ in }, expect: Self.on))
    }

    func testChildKilledWhileRunningComesBack() {
        verify(Story(name: "the running child is killed from outside", ticks: 60,
                     setup: { s in
                         s.records.adoption = .value(adopted(established: true))
                         s.intent = intent(.running, 3)
                     },
                     script: { s in if s.now == 20 { s.end(\.own, reason: nil) } }, expect: Self.on))
    }

    func testStopPillWhileRunning() {
        verify(Story(name: "the Stop pill in the browser menu", ticks: 60,
                     setup: { s in
                         s.records.adoption = .value(adopted(established: true))
                         s.intent = intent(.running, 3)
                     },
                     script: { s in
                         // The pill: the CLI writes `stopped` as a new generation and exits by itself.
                         if s.now == 20, case .write(let i) = IntentRules.cliStopWrite(current: s.intent, requestID: "pill", now: s.now) {
                             s.intent = .value(i)
                             s.own?.exitAt = s.now + 1; s.own?.exitReason = .stop; s.own?.exitRequest = "pill"
                         }
                     }, expect: Self.off()))
    }

    func testLeaseBusyWhenTheSweepIsOwed() {
        verify(Story(name: "a crash, and the lease is busy when the sweep is owed", ticks: 80,
                     setup: { s in
                         s.records.adoption = .value(adopted(established: true))
                         s.intent = intent(.running, 3)
                     },
                     script: { s in
                         if s.now == 20 { s.end(\.own, reason: nil); s.externalLease = true }
                         if s.now == 40 { s.externalLease = false }
                     }, expect: Self.on))
    }

    // MARK: lost replies

    func testMoveWithEveryReplyLost() {
        verify(Story(name: "the move, and no reply ever arrives", ticks: 60,
                     setup: { s in s.outside = Sim.terminalBriglia(); s.dropReplies = true },
                     script: { s in if s.now == 2 { s.begin { Requests.beginMove(instance: "t", whenIdle: false, $0, $1, fresh: $2) } } },
                     expect: Self.on))
    }

    func testRestartWithEveryReplyLost() {
        verify(Story(name: "restart, and no reply ever arrives", ticks: 80, setup: { s in s.dropReplies = true },
                     script: { s in
                         if s.now == 0 { s.pressOn() }
                         if s.now == 20, let i = s.shownInstance { s.begin { Requests.beginRestart(instance: i, whenIdle: false, $0, $1, fresh: $2) } }
                     }, expect: Self.on))
    }

    func testPairingClosedWithEveryReplyLost() {
        verify(Story(name: "the pairing window is closed, and no reply ever arrives", ticks: 80,
                     setup: { s in Self.pairingSetup(&s); s.dropReplies = true },
                     script: { s in
                         if s.now < 15 { s.heartbeat() }
                         if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
                         if s.now == 15 { s.cancelPending() }
                     }, expect: Self.off(established: false), alsoAfterDeath: Self.cleanlyOff))
    }

    /// The same attempt is sent again and gets its one decision once replies arrive.
    func testOffWhileRepliesAreLostForAWhile() {
        verify(Story(name: "Off meets a task while replies are lost for a while", ticks: 80, setup: { _ in },
                     script: { s in
                         if s.now == 0 { s.pressOn() }
                         if s.now == 12 { s.own?.model.taskActive = true }
                         s.dropReplies = (18..<30).contains(s.now)
                         if s.now == 20 { s.pressOff(.idle) }
                     }, expect: Self.on))
        // And every quit of that Off carried one attempt.
        var s = Sim()
        s.run(80) { s in
            if s.now == 0 { s.pressOn() }
            if s.now == 12 { s.own?.model.taskActive = true }
            s.dropReplies = (18..<30).contains(s.now)
            if s.now == 20 { s.pressOff(.idle) }
        }
        XCTAssertGreaterThan(s.sentQuits.count, 2)
        XCTAssertEqual(Set(s.sentQuits.map(\.id)).count, 1, "silence sends the same attempt")
        XCTAssertTrue(s.views.contains(.busyAsk))
        XCTAssertEqual(s.intent.value?.desired, .running)
    }

    /// §6.3: the CLI accepted (the intent carries the attempt), its reply was lost, and it takes long to close.
    /// The window never says "did not answer", and the forced path waits its own 30 s from there.
    func testAcceptedStopWhoseReplyWasLostIsNotTreatedAsSilence() {
        var s = Sim(adoption: adopted(established: true))
        s.intent = intent(.running, 3)
        s.dropReplies = true
        s.quitExitDelay = 45
        s.run(15)
        s.pressOff(.idle)
        s.run(3)
        XCTAssertEqual(s.records.pending.value?.phase, .ending, "accepted, by what the intent file says")
        s.run(25)
        XCTAssertTrue(s.ownAlive, "still closing; nothing is forced yet")
        s.run(40)
        XCTAssertFalse(s.views.contains(.didNotAnswer))
        XCTAssertFalse(s.ownAlive)
        XCTAssertEqual(s.views.last, .off)
        XCTAssertEqual(s.violations, [])
    }

    // MARK: pairing, the other ways out

    func testStopPillDuringAPairingStart() {
        verify(Story(name: "the Stop pill while the pairing code is shown", ticks: 80, setup: Self.pairingSetup,
                     script: { s in
                         s.heartbeat()
                         if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
                         if s.now == 15 { s.pressPill() }
                     }, expect: Self.off(established: false), alsoAfterDeath: Self.cleanlyOff))
    }

    /// §19 correction 1: the pill and the pairing of a phone in the same instant, from an existing `stopped`.
    /// The Stop wins wherever it lands; only a promotion that had wholly finished leaves the install established.
    func testStopPillAsThePhonePairs() {
        enum When: String, CaseIterable { case before, atTheLock, afterP1, afterThePromotion }
        for when in When.allCases {
            verify(Story(name: "the Stop pill as the phone pairs (\(when.rawValue))", ticks: 80,
                         setup: { s in
                             Self.pairingSetup(&s)
                             s.intent = intent(.stopped, 4)
                             if when == .atTheLock { s.pillAtTheLock = 15 }
                         },
                         script: { s in
                             s.heartbeat()
                             if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
                             if when == .before, s.now == 15 { s.pressPill() }
                             if when == .afterP1, s.now == 16 { s.pressPill() }
                             if when == .afterThePromotion, s.now == 19 { s.pressPill() }
                             if s.now >= 15, s.records.pending.value?.phoneBaseline != nil { s.own?.phones = 1 }
                         },
                         expect: Self.off(established: when == .afterThePromotion),
                         alsoAfterDeath: { o in !o.on && !o.childAlive && o.pending == nil && o.desired == .stopped && !o.sweepOwed }))
        }
        // At the lock, the starter's write really was attempted and refused.
        var s = Sim()
        Self.pairingSetup(&s)
        s.intent = intent(.stopped, 4)
        s.pillAtTheLock = 15
        s.run(16) { s in
            s.heartbeat()
            if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
            if s.now >= 15, s.records.pending.value?.phoneBaseline != nil { s.own?.phones = 1 }
        }
        XCTAssertEqual(s.trace.last, [.writeIntent(.running, operation: s.records.pending.must.id, expectedCounter: 4)])
        XCTAssertEqual(s.intent.value?.desired, .stopped)
        XCTAssertEqual(s.intent.value?.counter, 5, "the pill's generation; the promotion wrote nothing")
    }

    func testPhonePairsWithTheSavedSwitchOff() {
        verify(Story(name: "a phone pairs after the saved switch was turned off", ticks: 80, setup: Self.pairingSetup,
                     script: { s in
                         s.heartbeat()
                         if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
                         if s.now == 12 { s.own?.switchSaved = false }
                         if s.now >= 20, s.records.pending.value?.phoneBaseline != nil { s.own?.phones = 1 }
                     }, expect: Self.off(established: false), alsoAfterDeath: Self.cleanlyOff))
    }

    func testCodeRunsOut() {
        verify(Story(name: "the pairing code runs out and no new one is made", ticks: 120, setup: Self.pairingSetup,
                     script: { s in
                         s.heartbeat()
                         if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
                         if s.now == 20 { s.own?.pairingOpen = false }
                     }, expect: Self.off(established: false), alsoAfterDeath: Self.cleanlyOff))
    }

    func testPairingChildNeverReady() {
        verify(Story(name: "a pairing child that never becomes ready", ticks: 240,
                     setup: { s in Self.pairingSetup(&s); s.readyDelay = nil },
                     script: { s in
                         s.heartbeat()
                         if s.now == 0 { s.begin { Requests.beginPairing(instance: nil, $0, $1, fresh: $2) } }
                     }, expect: Self.off(established: false, desired: nil), alsoAfterDeath: Self.cleanlyOff))
    }

    func testPairingFromATerminalBriglia() {
        verify(Story(name: "a pairing start that begins with a hand-over from Terminal", ticks: 80,
                     setup: { s in
                         Self.pairingSetup(&s)
                         s.outside = Sim.terminalBriglia(telegram: false)
                         s.outside?.switchSaved = true
                     },
                     script: { s in
                         s.heartbeat()
                         if s.now == 2 { s.begin { Requests.beginPairing(instance: "t", $0, $1, fresh: $2) } }
                         if s.now >= 30, s.records.pending.value?.phoneBaseline != nil { s.own?.phones = 1 }
                     }, expect: Self.on, alsoAfterDeath: Self.cleanlyOff))
    }

    /// §19 correction 2a, both ends: the window is closed while the Terminal Briglia has not answered.
    func testPairingWindowClosedDuringTheHandover() {
        // The cancel arrives first: Terminal keeps running, nothing is launched.
        verify(Story(name: "pairing window closed during the hand-over, cancelled in time", ticks: 60,
                     setup: { s in
                         Self.pairingSetup(&s)
                         s.outside = Sim.terminalBriglia(telegram: false)
                         s.outside?.switchSaved = true
                         s.outside?.readyAt = 2
                     },
                     script: { s in
                         if s.now < 3 { s.heartbeat() }                                 // the window is open, then closed
                         if s.now == 2 { s.begin { Requests.beginPairing(instance: "t", $0, $1, fresh: $2) } }
                         if s.now == 2 { s.heartbeat() }                                // its acknowledgement
                         if s.now == 3 { s.outside?.readyAt = 20; s.cancelPending() }   // silent while the window is closed
                     },
                     expect: O(on: false, childAlive: false, desired: nil, pending: nil, established: false,
                               outsideAlive: true, sweepOwed: false, hold: nil)))
        // The hand-over was accepted and its reply lost: Terminal goes off, and no pairing child is launched.
        verify(Story(name: "pairing window closed during the hand-over, accepted after all", ticks: 60,
                     setup: { s in
                         Self.pairingSetup(&s)
                         s.outside = Sim.terminalBriglia(telegram: false)
                         s.outside?.switchSaved = true
                         s.quitExitDelay = 8
                         s.dropReplies = true
                     },
                     script: { s in
                         if s.now < 6 { s.heartbeat() }                                 // the window is open until 6
                         if s.now == 2 { s.begin { Requests.beginPairing(instance: "t", $0, $1, fresh: $2) } }
                         if s.now == 2 { s.heartbeat() }                                // its acknowledgement
                         if s.now == 6 { s.dropReplies = false; s.cancelPending() }
                     }, expect: Self.off(established: false, desired: nil)))
    }

    // MARK: the hand-over's other rows

    func testTelegramStopAndPair() {
        verify(Story(name: "Stop and pair from a Briglia in Terminal", ticks: 80,
                     setup: { s in
                         s.facts = Facts(telegram: false, phonesPaired: 0, phoneSwitchSaved: false)
                         s.outside = Sim.terminalBriglia(telegram: false)
                     },
                     script: { s in
                         if s.now == 2 { s.begin { Requests.beginTelegram(instance: "t", seenCounter: $1.intent.value?.counter, $0, $1, fresh: $2) } }
                         if s.now == 20, let op = s.records.pending.value, op.kind == .telegram, op.phase == .session {
                             s.facts = Facts(telegram: true, phonesPaired: 0, phoneSwitchSaved: false, telegramPairOperation: op.id)
                         }
                     }, expect: Self.on))
    }

    func testMoveMeetsAnotherOwnerAfterTheHandover() {
        verify(Story(name: "the Terminal Briglia leaves and another one answers", ticks: 60,
                     setup: { s in s.outside = Sim.terminalBriglia(); s.quitExitDelay = 3 },
                     script: { s in
                         if s.now == 2 { s.begin { Requests.beginMove(instance: "t", whenIdle: false, $0, $1, fresh: $2) } }
                         if s.outside?.alive == false, s.outside?.model.instanceID == "t" {
                             var other = Sim.terminalBriglia()
                             other.id = ProcessIdentity(pid: 888, startTime: s.now, boot: "b1")
                             other.model = QuitModel(instanceID: "t2", hosted: false)
                             other.readyAt = s.now
                             s.outside = other
                         }
                     },
                     expect: O(on: false, childAlive: false, desired: nil, pending: nil, established: false,
                               outsideAlive: true, sweepOwed: false, hold: nil),
                     // A starter that had already written the running intent keeps it; the newcomer is still left alone.
                     alsoAfterDeath: { o in !o.childAlive && o.outsideAlive && o.pending == nil && !o.established }))
    }

    func testMoveCancelledInTime() {
        verify(Story(name: "the move, cancelled before the Terminal Briglia decided", ticks: 60,
                     setup: { s in s.outside = Sim.terminalBriglia(); s.outside?.readyAt = 2 },
                     script: { s in
                         if s.now == 2 { s.begin { Requests.beginMove(instance: "t", whenIdle: false, $0, $1, fresh: $2) } }
                         if s.now == 3 { s.outside?.readyAt = 12; s.cancelPending() }
                     },
                     expect: O(on: false, childAlive: false, desired: nil, pending: nil, established: false,
                               outsideAlive: true, sweepOwed: false, hold: nil)))
    }

    // MARK: evidence, as stories

    func testStartFailedNeedsRepairThenTryAgain() {
        verify(Story(name: "a start that cannot work, then Try again", ticks: 80, setup: { s in s.startFails = [0] },
                     script: { s in
                         if s.now == 0 { s.pressOn() }
                         if s.views.last == .needsRepair("start_failed"), s.records.pending == .absent { s.pressRetry() }
                     }, expect: Self.on))
        var s = Sim()
        s.startFails = [0]
        s.pressOn()
        s.run(60)
        XCTAssertEqual(s.launches, 1, "no retry by itself")
        XCTAssertEqual(s.views.last, .needsRepair("start_failed"))
        XCTAssertEqual(s.records.pending, .absent)
        XCTAssertFalse(s.records.adoption.value!.hostedEstablished)
    }

    func testLeaseHeldBySomethingSilent() {
        verify(Story(name: "the lease is held by something that does not answer", ticks: 80,
                     setup: { s in
                         s.records.adoption = .value(adopted(established: true))
                         s.intent = intent(.running, 3)
                         s.externalLease = true
                     },
                     script: { s in if s.now == 30 { s.externalLease = false } }, expect: Self.on))
    }

    func testSupervisorMeansHandsOff() {
        var s = Sim(adoption: adopted(established: true))
        s.intent = intent(.running, 3)
        s.supervisor = true
        s.run(30)
        XCTAssertEqual(s.launches, 0)
        XCTAssertEqual(s.views.last, .supervised)
        XCTAssertEqual(s.pressOn(), .refused(.supervised))
        XCTAssertEqual(s.pressOff(.confirmed), .refused(.supervised))
        s.run(5)
        XCTAssertEqual(s.intent, intent(.running, 3), "nothing is written either")
        XCTAssertEqual(s.violations, [])
        // A supervised member that answers is the same.
        var t = Sim(adoption: adopted(established: true))
        t.intent = intent(.running, 3)
        t.outside = Sim.terminalBriglia()
        t.outside?.kind = .supervised
        t.run(10)
        XCTAssertEqual(t.views.last, .supervised)
        XCTAssertEqual(t.pressOff(.idle), .refused(.supervised))
        XCTAssertTrue(t.sentQuits.isEmpty)
    }

    func testShutdownStopsEverything() {
        var s = Sim(adoption: adopted(established: true))
        s.intent = intent(.running, 3)
        s.shuttingDown = true
        s.run(20)
        XCTAssertEqual(s.launches, 0)
        XCTAssertEqual(s.violations, [])
    }
}
