import Foundation
import XCTest
import StarterCore
@testable import HostKit

final class RunnerLifecycleTests: XCTestCase {
    let main = "00000000-0000-0000-0000-000000000001"
    let extra = "00000000-0000-0000-0000-000000000002"
    let other = "00000000-0000-0000-0000-000000000003"
    let instance = String(repeating: "a", count: 32)
    let worker = String(repeating: "b", count: 32)

    private func lifecycle(_ desired: Desired = .running) -> RunnerLifecycle {
        let a = Adoption(executable: "/example", dataRoot: "/data")
        let intent = Intent(desired: desired, counter: 7, writer: "starter", requestID: nil, at: 1)
        let context = RunnerContext(adoption: a, mainGeneration: main, intent: intent, cdhash: String(repeating: "a", count: 40))
        let file = ItemIdentity(device: 1, inode: 2, type: 0, owner: 1)
        let local = RunnerBinding.Local(support: file, data: file, host: file, lock: file, executable: file,
                                        seconds: 1, nanos: 0, records: Records(adoption: .value(a)), primary: .vacant(nil))
        return RunnerLifecycle(scope: .init(context: context, local: local))
    }

    private func row(_ state: RunnerRow.State) -> RunnerRow {
        RunnerRow(profile: "work", generation: extra, enabled: state != .disabled, state: state,
                  instance: state == .running ? worker : nil)
    }

    func testFirstEnabledExtraAndSurvivorsOnly() {
        var life = lifecycle()
        XCTAssertEqual(life.next(now: 0, canStart: true), .status())
        life.receive(.absent([row(.disabled)]), action: .status(), now: 1)
        XCTAssertNil(life.next(now: 2, canStart: true))
        life.receive(.absent([row(.stopped)]), action: .status(), now: 12)
        XCTAssertNil(life.next(now: 13, canStart: false))
        XCTAssertEqual(life.next(now: 13, canStart: true), .start)
        life.receive(.running(instance: instance, children: [row(.running)]), action: .start, now: 14)
        XCTAssertNil(life.next(now: 15, canStart: true))
        XCTAssertEqual(life.next(now: 25, canStart: true), .status())
        life.receive(.unknown([row(.running)]), action: .status(), now: 26)
        XCTAssertEqual(life.next(now: 27, canStart: true), .start)
        life.receive(.unknown([]), action: .status(), now: 28)
        XCTAssertNil(life.next(now: 28, canStart: true))
        life.receive(.foreign, action: .status(), now: 30)
        XCTAssertNil(life.next(now: 300, canStart: true))
        XCTAssertFalse(life.snapshot(stopping: false, busy: false).ownedSupervisor)
    }

    func testTheRunnerFromTerminalIsWaitedForAndEndedByOff() {
        var life = lifecycle()
        life.receive(.terminal(leaving: false), action: .status(), now: 1)
        XCTAssertEqual(life.snapshot(stopping: false, busy: false).state, .leaving)
        XCTAssertNil(life.next(now: 2, canStart: true), "no second runner beside it")
        XCTAssertEqual(life.next(now: 11, canStart: true), .status())
        life.receive(.absent([row(.stopped)]), action: .status(), now: 12)
        XCTAssertEqual(life.next(now: 13, canStart: true), .start)

        var off = lifecycle(.stopped)
        off.receive(.terminal(leaving: false), action: .status(), now: 1)
        XCTAssertEqual(off.next(now: 2, canStart: false), .drain)
        off.receive(.terminal(leaving: true), action: .drain, now: 3)
        XCTAssertNil(off.next(now: 4, canStart: false), "it was told once")
        XCTAssertEqual(off.snapshot(stopping: true, busy: false).state, .stopping)
        XCTAssertEqual(off.next(now: 5, canStart: false), .status())
        off.receive(.absent([row(.elsewhere)]), action: .status(), now: 6)
        XCTAssertNil(off.next(now: 60, canStart: false), "nobody asked")
        XCTAssertEqual(off.snapshot(stopping: true, busy: false).state, .down)

        // Asked by the app it looks again, and nothing it hears then makes it act.
        for (i, answer) in [RunnerReply.uncertain, .refused(.busy), .unknown([row(.running)]), .foreign, .terminal(leaving: false),
                            .running(instance: instance, children: [row(.running)])].enumerated() {
            let now = 60 + Double(i) * 10
            off.lookWanted = true
            XCTAssertEqual(off.next(now: now, canStart: false), .status())
            off.lookWanted = false
            off.receive(answer, action: .status(), now: now)
            XCTAssertNil(off.next(now: now + 9, canStart: false))
            XCTAssertEqual(off.snapshot(stopping: true, busy: false).state, .down)
            XCTAssertEqual(off.rows.map(\.state), [.elsewhere])
        }
        off.receive(.absent([row(.stopped)]), action: .status(), now: 120)
        XCTAssertEqual(off.rows.map(\.state), [.stopped])

        // Nobody could tell it. That is said after three tries, not repeated for ever.
        var deaf = lifecycle(.stopped)
        deaf.receive(.terminal(leaving: false), action: .status(), now: 1)
        for time in [2.0, 102, 202] {
            XCTAssertEqual(deaf.next(now: time, canStart: false), .drain)
            deaf.receive(.refused(.incomplete), action: .drain, now: time)
            XCTAssertEqual(deaf.next(now: time + 99, canStart: false), .status())
            deaf.receive(.terminal(leaving: false), action: .status(), now: time + 99)
        }
        XCTAssertNil(deaf.next(now: 400, canStart: false))
        XCTAssertEqual(deaf.snapshot(stopping: true, busy: false).state, .incomplete)
    }

    func testCounterRearmDoesNotRetryParkedOrHealthySibling() throws {
        let sibling = RunnerRow(profile: "office", generation: other, enabled: true, state: .running, instance: worker)
        let running = RunnerReply.running(instance: instance, children: [row(.parked), sibling])
        var life = lifecycle()
        life.receive(running, action: .status(), now: 1)
        XCTAssertEqual(life.next(now: 1, canStart: true), .start)
        life.receive(running, action: .start, now: 2)
        XCTAssertNil(life.next(now: 3, canStart: true))
        let snapshot = life.snapshot(stopping: false, busy: false)
        XCTAssertEqual(snapshot.rows.map(\.canRetry), [true, false])
        let revision = try XCTUnwrap(snapshot.revision)
        XCTAssertEqual(life.retry(profile: "work", generation: extra, revision: revision),
                       .retry(instance: instance, profile: "work", generation: extra))
        XCTAssertNil(life.retry(profile: "office", generation: other, revision: revision))
        XCTAssertNil(life.retry(profile: "work", generation: other, revision: revision))
        XCTAssertNil(life.snapshot(stopping: false, busy: true).revision)
        let wire = String(decoding: HostXPCCodec.encode(snapshot), as: UTF8.self)
        for hidden in [instance, worker, "cdhash", "request_id", "owner"] { XCTAssertFalse(wire.contains(hidden)) }
        life.receive(running, action: .status(), now: 15)
        XCTAssertNil(life.retry(profile: "work", generation: extra, revision: revision))
        XCTAssertNil(life.next(now: 16, canStart: true))
    }

    func testInterruptedOffRequiresVerifiedStatusAndDrainsOnlySurvivors() {
        var life = lifecycle(.stopped)
        life.receive(.running(instance: instance, children: [row(.running)]), action: .status(), now: 0)
        XCTAssertEqual(life.next(now: 0, canStart: false), .stop(instance: instance))
        life.receive(.refused(.incomplete), action: .stop(instance: instance), now: 1)
        XCTAssertNil(life.next(now: 1, canStart: false))
        XCTAssertEqual(life.next(now: 2, canStart: false), .status())
        life.receive(.unknown([]), action: .status(), now: 2)
        XCTAssertEqual(life.next(now: 10, canStart: false), .status())
        life.receive(.unknown([row(.starting)]), action: .status(), now: 10)
        XCTAssertEqual(life.next(now: 11, canStart: false), .drain)
        life.receive(.uncertain, action: .drain, now: 12)
        XCTAssertNotEqual(life.snapshot(stopping: true, busy: false).state, .down)
        life.receive(.absent([row(.stopped)]), action: .status(), now: 14)
        XCTAssertEqual(life.snapshot(stopping: true, busy: false).state, .down)
        XCTAssertNil(life.next(now: 1000, canStart: false))
    }

    func testMalformedAndUnreachableShowIncompleteAndAreCheckedAgain() {
        var life = lifecycle(.stopped)
        for failure in [RunnerReply.superseded, .uncertain, .unknown([])] {
            life.receive(failure, action: .status(), now: 1)
        }
        XCTAssertNil(life.next(now: 2, canStart: false))
        XCTAssertEqual(life.next(now: 100, canStart: false), .status())
        XCTAssertEqual(life.snapshot(stopping: true, busy: false).state, .incomplete)
        life.receive(.absent([row(.stopped)]), action: .status(), now: 100)
        XCTAssertEqual(life.snapshot(stopping: true, busy: false).state, .down)
    }

    func testExpiredRowsCannotAuthorizeStartOrTargetedStop() {
        var running = lifecycle()
        running.receive(.absent([row(.stopped)]), action: .status(), now: 1)
        XCTAssertEqual(running.next(now: 12, canStart: true), .status())
        var stopped = lifecycle(.stopped)
        stopped.receive(.running(instance: instance, children: [row(.parked)]), action: .status(), now: 1)
        XCTAssertEqual(stopped.next(now: 12, canStart: false), .status())
        for i in 1...3 {
            running.receive(.stopping(instance: instance, children: []), action: .status(), now: Double(i * 10))
        }
        XCTAssertNil(running.next(now: 31, canStart: true))
        XCTAssertEqual(running.next(now: 100, canStart: true), .status())
    }

    func testFailedChecksKeepWhatIsKnownAndNeverEnd() {
        let running = RunnerReply.running(instance: instance, children: [row(.parked)])
        let failures = [RunnerReply.uncertain, .superseded, .refused(.busy)]
        var life = lifecycle()
        life.receive(running, action: .start, now: 0)
        var now = 10.0
        for i in 0..<12 {
            XCTAssertEqual(life.next(now: now, canStart: true), .status())
            life.receive(failures[i % 3], action: .status(), now: now)
            XCTAssertNil(life.next(now: now + 1, canStart: true))
            let shown = life.snapshot(stopping: false, busy: false)
            XCTAssertEqual(shown.state, .checking)
            XCTAssertTrue(shown.ownedSupervisor)
            XCTAssertEqual(shown.rows.map(\.generation), [extra])
            XCTAssertNil(shown.revision)
            now += 32
        }
        life.receive(running, action: .status(), now: now)
        XCTAssertNil(life.next(now: now, canStart: true))
        XCTAssertEqual(life.snapshot(stopping: false, busy: false).state, .running)
        XCTAssertNotNil(life.snapshot(stopping: false, busy: false).revision)
    }

    func testStartWithoutAnAnswerIsCheckedAndNotSentAgain() {
        var life = lifecycle()
        life.receive(.absent([row(.stopped)]), action: .status(), now: 0)
        XCTAssertEqual(life.next(now: 1, canStart: true), .start)
        life.receive(.uncertain, action: .start, now: 1)
        XCTAssertNil(life.next(now: 1.5, canStart: true))
        XCTAssertEqual(life.next(now: 2, canStart: true), .status())
        life.receive(.running(instance: instance, children: [row(.running)]), action: .status(), now: 2)
        XCTAssertNil(life.next(now: 3, canStart: true))
        XCTAssertEqual(life.snapshot(stopping: false, busy: false).state, .running)
    }

    func testARunnerThatIsStillEndingIsWaitedForBeforeANewOne() {
        var life = lifecycle()
        life.receive(.stopping(instance: instance, children: [row(.running)]), action: .status(), now: 1)
        XCTAssertNil(life.next(now: 2, canStart: true))
        XCTAssertEqual(life.next(now: 3, canStart: true), .status())
        life.receive(.absent([row(.stopped)]), action: .status(), now: 3)
        XCTAssertEqual(life.next(now: 4, canStart: true), .start)
    }

    func testRetryRequestHasClosedShape() {
        let request = HostRequest.retryExtra(profile: "work", generation: extra, revision: instance)
        let wire = HostXPCCodec.encode(request)
        XCTAssertEqual(HostXPCCodec.decodeRequest(wire), request)
        let text = String(decoding: wire, as: UTF8.self)
        for field in ["owner", "instance", "profile"] {
            let bad = text.replacingOccurrences(of: "\"generation\":", with: "\"\(field)\":\"work\",\"generation\":")
            XCTAssertNil(HostXPCCodec.decodeRequest(Data(bad.utf8)))
        }
        for name in ["default", "all", "shared", "profiles", "../job", "job\n"] {
            XCTAssertFalse(HostRequest.retryExtra(profile: name, generation: extra, revision: instance).withinBounds)
        }
        XCTAssertFalse(HostRequest.retryExtra(profile: "work", generation: "", revision: instance).withinBounds)
        XCTAssertFalse(HostRequest.retryExtra(profile: "work", generation: extra, revision: "x").withinBounds)
    }
}
