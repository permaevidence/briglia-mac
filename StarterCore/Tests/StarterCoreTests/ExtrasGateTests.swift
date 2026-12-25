import XCTest
@testable import StarterCore

final class ExtrasGateTests: XCTestCase {
    func testOwnedSupervisorExemptsOnlyOrdinaryLaunch() {
        var world = World(records: Records(adoption: .value(adopted(established: true))),
                          obs: Observations(now: 1, intent: intent(.running, 4), supervisor: true))
        XCTAssertEqual(world.pass().view, .supervised)
        world.obs.checkingSupervisor = true
        XCTAssertTrue(world.pass().launches.isEmpty)
        world.obs.checkingSupervisor = false
        world.obs.ownedExtras = true
        XCTAssertEqual(world.pass().launches.count, 1)
        world.obs.leaseHeld = true
        XCTAssertTrue(world.pass().launches.isEmpty)
        world.obs.leaseHeld = false
        world.obs.supervisorNotKnown = true
        XCTAssertTrue(world.pass().launches.isEmpty)
        world.obs.supervisorNotKnown = false
        world.obs.answering = hosted(terminal)
        world.obs.answering?.ownerKind = .supervised
        XCTAssertEqual(world.pass().view, .supervised)
        world.obs.answering?.ownerKind = .terminalChat
        XCTAssertEqual(Requests.stop(instance: "i1", condition: .confirmed, world.records, world.obs, fresh: fresh()),
                       .refused(.supervised))
        XCTAssertEqual(Requests.beginMove(instance: "i1", whenIdle: true, world.records, world.obs, fresh: fresh()),
                       .refused(.supervised))
        world.obs.answering = nil
        world.obs.intent = intent(.stopped, 5)
        XCTAssertEqual(Requests.beginPairing(instance: nil, world.records, world.obs, fresh: fresh()), .refused(.supervised))
        XCTAssertEqual(Requests.beginTelegram(instance: nil, seenCounter: 5, world.records, world.obs, fresh: fresh()),
                       .refused(.supervised))
    }

    func testStopAndUpdateSwitchRequireIndependentOwnership() {
        let records = Records(adoption: .value(adopted()), launch: .value(running(counter: 1)))
        var obs = Observations(now: 2, intent: intent(.running, 1), recorded: .alive(stopped: false),
                               answering: hosted(), leaseHeld: true, supervisor: true)
        func stop() -> RequestResult { Requests.stop(instance: "i1", condition: .idle, records, obs, fresh: fresh()) }
        XCTAssertEqual(stop(), .refused(.supervised))
        XCTAssertEqual(Requests.beginSwitch(records, obs, fresh: fresh()), .refused(.supervised))
        obs.ownedExtras = true
        guard case .record(let op) = stop(), case .record(let change) = Requests.beginSwitch(records, obs, fresh: fresh())
        else { return XCTFail("the hosted primary remains controllable") }
        XCTAssertEqual(op.target?.process, child)
        XCTAssertEqual(op.condition, .idle)
        XCTAssertEqual(change.target?.owned, true)
        obs.ownedExtras = false
        obs.inheritedHost = true
        guard case .record(let restart) = Requests.beginRestart(instance: "i1", whenIdle: true, records, obs, fresh: fresh())
        else { return XCTFail("handover after the starter changed") }
        XCTAssertTrue(restart.whenIdle)
        XCTAssertEqual(Requests.beginRestart(instance: "i1", whenIdle: false, records, obs, fresh: fresh()), .refused(.supervised))
        XCTAssertEqual(Requests.beginSwitch(records, obs, fresh: fresh()), .refused(.supervised))
        obs.answering?.ownerKind = .supervised
        XCTAssertEqual(stop(), .refused(.supervised))
        XCTAssertEqual(Requests.beginRestart(instance: "i1", whenIdle: true, records, obs, fresh: fresh()), .refused(.supervised))
    }

    func testOnAndOffAreKeptWhileTheRunnerIsOnlyBeingChecked() {
        var records = Records(adoption: .value(adopted(established: true)))
        var obs = Observations(now: 1, intent: intent(.stopped, 4), supervisor: true)
        func start() -> RequestResult { Requests.start(records, obs, fresh: fresh()) }
        XCTAssertEqual(start(), .refused(.supervised))
        obs.checkingSupervisor = true
        guard case .record(let on) = start() else { return XCTFail("On was not kept") }
        XCTAssertEqual(on.kind, .start)

        records = Records(adoption: .value(adopted()), launch: .value(running(counter: 1)))
        obs = Observations(now: 2, intent: intent(.running, 1), recorded: .alive(stopped: false),
                           answering: hosted(), leaseHeld: true, supervisor: true)
        func stop() -> RequestResult { Requests.stop(instance: "i1", condition: .idle, records, obs, fresh: fresh()) }
        XCTAssertEqual(stop(), .refused(.supervised))
        obs.checkingSupervisor = true
        guard case .record(let off) = stop() else { return XCTFail("Off was not kept") }
        XCTAssertEqual(off.kind, .stop)
        // A second press changes nothing: the first one is still to be carried out.
        records.pending = .value(off)
        XCTAssertEqual(stop(), .nothing)
    }

    func testNobodyIsEndedByForceBeforeTheRequestWentOut() {
        var world = World(records: Records(adoption: .value(adopted(established: true)), launch: .value(running(counter: 7)),
                                           pending: .value(ownStop(.confirmed))),
                          obs: Observations(now: 0, intent: intent(.running, 7), recorded: .alive(stopped: false), answering: hosted()))
        _ = world.pass()
        _ = world.pass()
        XCTAssertEqual(world.pass().quits.count, 1)
        world.obs.heldAttempt = world.records.pending.must.mustAttempt.id
        for now in [20, 40, 60] {
            world.obs.now = now
            let waiting = world.pass()
            XCTAssertTrue(waiting.forced.isEmpty)
            XCTAssertEqual(waiting.quits.count, 1)
            XCTAssertEqual(waiting.view, .turningOff)
        }
        world.obs.heldAttempt = nil
        world.obs.now = 89
        XCTAssertTrue(world.pass().forced.isEmpty)
        world.obs.now = 91
        XCTAssertEqual(world.pass().forced, [.forcedEnd(child)], "30 s after the last time it waited")
    }

    func testOnlyAffirmativeShutdownCanCompleteOffAndLegacyStaysSimple() {
        var world = World(records: Records(adoption: .value(adopted())), obs: Observations(now: 10, intent: intent(.stopped, 2)))
        XCTAssertEqual(world.pass().view, .off)
        world.obs.extrasStop = .checking
        world.records.pending = .value(PendingOperation(id: "stop", kind: .stop, phase: .ending, counterAtRecord: 2, at: 9))
        let settling = world.pass()
        XCTAssertEqual(settling.view, .turningOff)
        XCTAssertEqual(settling.effects, [.writePending(nil)])
        world.obs.extrasStop = .incomplete
        XCTAssertEqual(world.pass(), PassResult([], .needsAttention("extras")))
        world.obs.supervisor = true
        XCTAssertEqual(world.pass().view, .needsAttention("extras"))
        world.obs.extrasStop = .confirmed
        XCTAssertEqual(world.pass().view, .supervised)
        world.obs.supervisor = false
        world.obs.leaseNotKnown = true
        XCTAssertEqual(world.pass().view, .notKnown)
        world.obs.leaseNotKnown = false
        XCTAssertEqual(world.pass(), PassResult([], .off))
    }

    func testOwnedRunnerDoesNotBypassCrashAccountingOrSweep() {
        var world = World(records: Records(adoption: .value(adopted()), launch: .value(ended(counter: 2, swept: false))),
                          obs: Observations(now: 10, intent: intent(.running, 2), supervisor: true))
        world.obs.ownedExtras = true
        XCTAssertEqual(world.pass().effects, [.sweep(nonce: "n0")])
        var swept = world.records.launch.must
        swept.swept = true
        world.records.launch = .value(swept)
        XCTAssertTrue(world.pass().launches.isEmpty)
        XCTAssertEqual(world.records.launch.value?.crashes.count, 1)
        XCTAssertTrue(world.pass().launches.isEmpty)
        world.obs.now += 3
        XCTAssertEqual(world.pass().launches.count, 1)
    }
}
