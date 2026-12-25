import AppKit
import XCTest
@testable import BrigliaUI
import HostKit

@MainActor
final class BreePollingTests: XCTestCase {
    private func activity(_ started: Int, working: Bool) throws -> OwnerActivity {
        try XCTUnwrap(OwnerStatus.decode([
            "instance_id": "cli", "image": 3, "pid": 42, "start_time": 10, "owner": ["kind": "host"],
            "mode": "full", "activity": ["state": working ? "working" : "idle", "since": 10,
                "turns_started": started, "turns_finished": working ? started - 1 : started] as [String: Any]
        ])?.activity)
    }

    func testOnlyTheVisibleOnWindowConsumesActivityFromOrdinaryPolls() throws {
        let starter = AccessRecheckTests.Starter()
        starter.record.adoption?.permissionsPassed = "full"
        let owner = try XCTUnwrap(OwnerStatus.decode([
            "instance_id": "cli", "image": 3, "pid": 42, "start_time": 10, "owner": ["kind": "host"],
            "mode": "full", "activity": ["state": "working", "since": 10, "turns_started": 2, "turns_finished": 1] as [String: Any]
        ]))
        starter.record.owner = owner
        starter.record.ownerObservedAt = Driver.monotonicSeconds()
        var snapshots = 0
        let model = AppModel(outside: AppOutside(send: { request, reply in
            if request == .snapshot { snapshots += 1 }
            starter.send(request, reply: reply)
        }, cli: { _, _, _ in XCTFail("Activity must not add CLI requests") }, background: { .enabled }))
        model.onboarding.termsAccepted = Onboarding.termsVersion
        model.onboarding.warningAccepted = Onboarding.warningVersion
        model.onboarding.setupCompleted = true
        model.poll()
        XCTAssertEqual(model.breeObservation(unoccluded: true), .unavailable)
        model.mainWindow(visible: true)
        model.poll()
        XCTAssertEqual(model.breeObservation(unoccluded: false), .unavailable)
        let working = BreeObservation.activity(.init(instance: "cli", image: 3, started: 2, working: true))
        XCTAssertEqual(model.breeObservation(unoccluded: true), working)
        starter.record.owner?.mode = "setup"
        model.poll()
        XCTAssertEqual(model.breeObservation(unoccluded: true), .inactive)
        starter.record.owner = owner
        for state in ["off", "not_known"] {
            starter.record.view = state
            model.poll()
            XCTAssertEqual(model.breeObservation(unoccluded: true), state == "off" ? .inactive : .unavailable)
        }
        starter.record.view = "running"
        model.poll()
        XCTAssertEqual(model.breeObservation(unoccluded: true), working)
        model.mainWindow(visible: false)
        XCTAssertEqual(model.breeObservation(unoccluded: true), .unavailable)
        model.mainWindow(visible: true)
        model.take(nil)
        XCTAssertEqual(model.breeObservation(unoccluded: true), .unavailable)
        XCTAssertEqual(snapshots, 6, "Exactly one ordinary snapshot per poll, including while hidden")
        XCTAssertTrue(model.reached.isEmpty)
    }

    func testOffAndSetupCancelQueuedPlaybackButAMissingPollPreservesIt() throws {
        for state in ["off", "setup", "missing"] {
            let starter = AccessRecheckTests.Starter()
            starter.record.adoption?.permissionsPassed = "full"
            starter.record.owner?.image = 7
            let model = starter.model()
            model.mainWindow(visible: true)
            var plan = BreeMotion()
            for started in 10...12 {
                starter.record.owner?.activity = try activity(started, working: false)
                model.poll()
                plan.observe(model.breeObservation(unoccluded: true))
                if started == 11 { XCTAssertEqual(plan.advance(), .init(segment: .start, index: 0)) }
            }
            XCTAssertEqual(plan.pendingStarts, 1)
            switch state {
            case "off":
                starter.record = Screenshots.snap(view: "off", desired: "stopped")
                model.poll()
            case "setup":
                starter.record.owner?.mode = "setup"
                model.poll()
            default: model.take(nil)
            }
            // Exercise both the ordinary refresh and the last-moment recheck.
            if state == "setup" { plan.observe(model.breeObservation(unoccluded: true)) }
            for index in 1..<96 { XCTAssertEqual(plan.advance(), .init(segment: .start, index: index)) }
            for index in 0..<96 { XCTAssertEqual(plan.advance(), .init(segment: .return, index: index)) }
            let boundary = plan.advance { model.breeObservation(unoccluded: true) }
            if state == "missing" {
                XCTAssertEqual(boundary, .init(segment: .start, index: 0))
                for index in 1..<96 { XCTAssertEqual(plan.advance(), .init(segment: .start, index: index)) }
                for index in 0..<96 { XCTAssertEqual(plan.advance(), .init(segment: .return, index: index)) }
                XCTAssertEqual(plan.advance(), .still)
            } else {
                XCTAssertEqual(boundary, .still)
            }
            XCTAssertFalse(plan.needsTick)
            XCTAssertTrue(model.reached.isEmpty)
        }
    }

    func testSupervisedFullOwnerSuppliesWorkAndQuickRepliesOnlyWhenObserved() throws {
        let starter = AccessRecheckTests.Starter()
        var owner = Screenshots.owner(kind: "supervised", supervisor: true)
        owner.image = 7
        owner.activity = try activity(10, working: false)
        starter.record = Screenshots.snap(view: "supervised", owner: owner)
        let model = starter.model()
        model.mainWindow(visible: true)
        var plan = BreeMotion()
        model.poll()
        plan.observe(model.breeObservation(unoccluded: true))
        starter.record.owner?.activity = try activity(11, working: false)
        model.poll()
        plan.observe(model.breeObservation(unoccluded: true))
        XCTAssertEqual(plan.advance().segment, .start)

        starter.record.owner?.activity = try activity(12, working: true)
        starter.record.ownerObservedAt = 100
        model.poll()
        XCTAssertEqual(model.breeObservation(unoccluded: true, at: 101),
                       .activity(.init(instance: owner.instanceID, image: 7, started: 12, working: true)))
        starter.record.observed = false
        model.poll()
        XCTAssertEqual(model.breeObservation(unoccluded: true, at: 101), .unavailable)
        starter.record.observed = true
        starter.record.owner?.mode = "setup"
        model.poll()
        XCTAssertEqual(model.breeObservation(unoccluded: true, at: 101), .inactive)
        starter.record.owner = nil
        model.poll()
        XCTAssertEqual(model.breeObservation(unoccluded: true, at: 101), .unavailable)
        XCTAssertTrue(model.reached.isEmpty)
    }

    func testCachedWorkingPassExpiresAtIntroAndLoopBoundaries() throws {
        for enterLoop in [false, true] {
            let starter = AccessRecheckTests.Starter()
            starter.record.adoption?.permissionsPassed = "full"
            starter.record.starter = "one"
            starter.record.pass = 1
            starter.record.owner?.image = 7
            starter.record.owner?.activity = try activity(1, working: true)
            starter.record.ownerObservedAt = 100
            let model = starter.model()
            model.mainWindow(visible: true)
            model.poll()
            var plan = BreeMotion()
            plan.observe(model.breeObservation(unoccluded: true, at: 100))
            for _ in 0..<96 { XCTAssertEqual(plan.advance().segment, .start) }
            if enterLoop {
                starter.record.pass = 2
                starter.record.ownerObservedAt = 103
                model.poll()
                let first = plan.advance { model.breeObservation(unoccluded: true, at: 104) }
                XCTAssertEqual(first.segment, .typing)
                for _ in 1..<88 { XCTAssertEqual(plan.advance().segment, .typing) }
            }
            let read = try XCTUnwrap(starter.record.ownerObservedAt)
            for offset in 1...2 {
                model.poll() // same published pass, even if a newer one has begun
                plan.observe(model.breeObservation(unoccluded: true, at: read + Double(offset)))
            }
            let boundary = plan.advance { model.breeObservation(unoccluded: true, at: read + 16) }
            XCTAssertEqual(boundary, .init(segment: .return, index: 0))
            model.poll()
            XCTAssertEqual(model.breeObservation(unoccluded: true, at: read + 17), .unavailable)
            XCTAssertTrue(model.reached.isEmpty)
        }
    }

    func testOrdinarySnapshotTimerRunsDuringEventTracking() {
        _ = NSApplication.shared
        let starter = AccessRecheckTests.Starter()
        starter.record.adoption?.permissionsPassed = "full"
        let model = starter.model()
        model.mainWindow(visible: true)
        let timer = model.schedulePoll()
        defer { timer.invalidate() }
        XCTAssertEqual(timer.timeInterval, 1)
        timer.fireDate = Date()
        let limit = Date(timeIntervalSinceNow: 0.5)
        while model.snapshot == nil && Date() < limit {
            _ = RunLoop.main.run(mode: .eventTracking, before: limit)
        }
        XCTAssertEqual(model.snapshot, starter.record)
        XCTAssertTrue(model.reached.isEmpty)
    }
}
