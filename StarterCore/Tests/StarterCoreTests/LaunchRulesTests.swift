import XCTest
@testable import StarterCore

/// §3.1 compare-and-write, §5.2's record table and §5.3's evidence rule.
final class LaunchRulesTests: XCTestCase {
    func testStarterCompareAndWrite() {
        let at7 = intent(.stopped, 7)
        guard case .write(let i) = IntentRules.starterWrite(current: at7, desired: .running, operation: "op", expectedCounter: 7, now: 1)
        else { return XCTFail() }
        XCTAssertEqual(i.counter, 8)
        XCTAssertEqual(IntentRules.starterWrite(current: .value(i), desired: .running, operation: "op", expectedCounter: 7, now: 2), .alreadyDone)
        XCTAssertEqual(IntentRules.starterWrite(current: intent(.stopped, 8, by: "pill", writer: "cli"), desired: .running,
                                                operation: "op", expectedCounter: 7, now: 2), .superseded,
                       "a Stop that advanced the counter wins")
        XCTAssertEqual(IntentRules.starterWrite(current: .notKnown, desired: .running, operation: "op", expectedCounter: 0, now: 0), .notKnown)
        guard case .write(let first) = IntentRules.starterWrite(current: .absent, desired: .running, operation: "op", expectedCounter: 0, now: 0)
        else { return XCTFail() }
        XCTAssertEqual(first.counter, 1)
    }

    func testLaunchingWithoutPID() {
        let record = LaunchRecord(nonce: "n", phase: .launching, intentCounter: 1)
        XCTAssertEqual(LaunchRules.unfinished(record, Observations(now: 0, suspended: nil)), .notKnown)
        XCTAssertEqual(LaunchRules.unfinished(record, Observations(now: 0, suspended: .incomplete)), .notKnown)
        guard case .effects(let none) = LaunchRules.unfinished(record, Observations(now: 0, suspended: .complete([]))),
              case .writeLaunch(let l)? = none.first else { return XCTFail() }
        XCTAssertEqual(l.phase, .ended); XCTAssertTrue(l.neverRan); XCTAssertFalse(l.owesSweep)
        guard case .effects(let found) = LaunchRules.unfinished(record, Observations(now: 0, suspended: .complete([child])))
        else { return XCTFail() }
        XCTAssertEqual(found.first, .killSuspended(child))
    }

    func testSpawned() {
        let record = LaunchRecord(nonce: "n", phase: .spawned, process: child, intentCounter: 1)
        // This starter spawned it: resume.
        guard case .effects(let mine) = LaunchRules.unfinished(record, Observations(now: 0, recorded: .alive(stopped: true), spawnedByThisStarter: true))
        else { return XCTFail() }
        XCTAssertEqual(mine.first, .resume(child))
        // An earlier starter's suspended child is never resumed.
        guard case .effects(let theirs) = LaunchRules.unfinished(record, Observations(now: 0, recorded: .alive(stopped: true)))
        else { return XCTFail() }
        XCTAssertFalse(theirs.contains(.resume(child)))
        XCTAssertTrue(theirs.contains(.killSuspended(child)))
        guard case .writeLaunch(let marked)? = theirs.first else { return XCTFail() }
        XCTAssertTrue(marked.neverRan, "the mark is stored before the kill")
        // Resumed just before the starter died: adopted, nothing spawned.
        guard case .effects(let adopted) = LaunchRules.unfinished(record, Observations(now: 0, recorded: .alive(stopped: false))),
              case .writeLaunch(let now)? = adopted.first else { return XCTFail() }
        XCTAssertEqual(adopted.count, 1); XCTAssertEqual(now.phase, .running)
        // Gone: it may have run.
        guard case .effects(let gone) = LaunchRules.unfinished(record, Observations(now: 0, recorded: .gone)),
              case .writeLaunch(let e)? = gone.first else { return XCTFail() }
        XCTAssertTrue(e.owesSweep)
        XCTAssertEqual(LaunchRules.unfinished(record, Observations(now: 0, recorded: .cannotTell)), .notKnown)
    }

    func testEvidenceCountsOnlyInItsGeneration() {
        let failed = Stored.value(ExitRecord(nonce: "n0", reason: .startFailed))
        XCTAssertEqual(Evidence.decide(counter: 7, launch: ended(counter: 7), exit: failed, leaseHeld: false, now: 0), .needsRepair("start_failed"))
        XCTAssertEqual(Evidence.decide(counter: 8, launch: ended(counter: 7), exit: failed, leaseHeld: false, now: 0), .launch,
                       "Try again is a new generation")
        XCTAssertEqual(Evidence.decide(counter: 7, launch: ended(counter: 7), exit: .notKnown, leaseHeld: false, now: 0), .notKnown)
        let wait = Stored.value(ExitRecord(nonce: "n0", reason: .pairingWait))
        XCTAssertEqual(Evidence.decide(counter: 7, launch: ended(counter: 7), exit: wait, leaseHeld: true, now: 0), .waitForLease)
        XCTAssertEqual(Evidence.decide(counter: 7, launch: ended(counter: 7), exit: wait, leaseHeld: false, now: 0), .launch)
        var held = ended(counter: 7); held.hold = .notReady
        XCTAssertEqual(Evidence.decide(counter: 7, launch: held, exit: .value(ExitRecord(nonce: "n0", reason: .signal)), leaseHeld: false, now: 0),
                       .hold(.notReady), "a forced end after the hold is not an ordinary exit")
    }

    func testOneCrashIsCountedOnce() {
        var record = ended(counter: 7)
        guard case .record(let first) = Evidence.decide(counter: 7, launch: record, exit: .absent, leaseHeld: false, now: 100)
        else { return XCTFail() }
        XCTAssertEqual(first.crashes, [CrashEntry(nonce: "n0", at: 100)])
        record = first
        for now in 100...101 {
            XCTAssertEqual(Evidence.decide(counter: 7, launch: record, exit: .absent, leaseHeld: false, now: now), .wait)
        }
        XCTAssertEqual(Evidence.decide(counter: 7, launch: record, exit: .absent, leaseHeld: false, now: 102), .launch)
        XCTAssertEqual(record.crashes.count, 1, "repeated passes over one dead launch add nothing")
    }

    func testFiveCrashesHold() {
        let earlier = (0..<4).map { CrashEntry(nonce: "old\($0)", at: 10 * $0) }
        let record = ended(nonce: "n5", counter: 7, crashes: earlier + [CrashEntry(nonce: "n5", at: 50)])
        guard case .record(let held) = Evidence.decide(counter: 7, launch: record, exit: .absent, leaseHeld: false, now: 51)
        else { return XCTFail() }
        XCTAssertEqual(held.hold, .crashLoop)
    }
}
