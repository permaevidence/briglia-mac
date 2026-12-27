#if DEBUG
import Foundation
import os
import XCTest
@testable import BrigliaUI
@testable import HostKit

private final class ActivityRoster: AssistantDisplayRead.Origin {
    static let main = "aaaaaaaa-0000-4000-8000-000000000001"
    static let work = "bbbbbbbb-0000-4000-8000-000000000002"
    static let home = "cccccccc-0000-4000-8000-000000000003"
    static let replacement = "dddddddd-0000-4000-8000-000000000004"
    let executable = "/synthetic/bin/engine"
    let dataRoot = "/synthetic/data"
    let installedCDHash = String(repeating: "ab", count: 20)
    let revision = OSAllocatedUnfairLock(initialState: 31)
    let calls = OSAllocatedUnfairLock(initialState: [String]())
    let includeHome: Bool
    /// Who is in the list beside the first one.
    let others: OSAllocatedUnfairLock<[String]>
    /// The app's own record has been written since a read first looked at it.
    let rewritten = OSAllocatedUnfairLock(initialState: false)
    /// The CLI gives no answer.
    let silent = OSAllocatedUnfairLock(initialState: false)
    /// The CLI takes until this is taken back. `asked`: it is at it.
    let slow = OSAllocatedUnfairLock(initialState: false)
    let asked = OSAllocatedUnfairLock(initialState: false)

    init(includeHome: Bool = false) {
        self.includeHome = includeHome
        others = OSAllocatedUnfairLock(initialState: includeHome ? ["work", "home"] : ["work"])
    }

    func matches(_ facts: Snapshot.AdoptionFacts?) -> Bool {
        facts?.executable == executable && facts?.dataRoot == dataRoot
    }

    func revalidate() -> Bool { !rewritten.withLock { $0 } }

    var capture: AssistantDisplayCapture.Capture {
        { [self] call, admit in
            guard call.executable == executable, call.input == nil, admit(installedCDHash), !silent.withLock({ $0 }) else { return nil }
            while slow.withLock({ $0 }) {
                asked.withLock { $0 = true }
                usleep(1000)
            }
            let line: String
            let others = others.withLock { $0 }
            if call.arguments == ["setup-api", "discover"] {
                line = #"{"ok":true,"host_api":1,"data_root":"\#(dataRoot)","responder_cdhash":"\#(installedCDHash)","assistants":{"display_roster_api":1,"registry":true,"runner_api":1,"main_generation":"\#(Self.main)","has_extras":\#(!others.isEmpty)}}"#
            } else {
                XCTAssertEqual(call.arguments, ["setup-api", "assistant-roster"])
                let main = #"{"character":"bree","generation":"\#(Self.main)","id":"default","name_b64":"QnJlZQ=="}"#
                let work = #"{"character":"ginger","generation":"\#(Self.work)","id":"work","name_b64":"V29yaw=="}"#
                let home = #"{"character":"tofu","generation":"\#(Self.home)","id":"home","name_b64":"SG9tZQ=="}"#
                let members = ([main] + others.map { $0 == "work" ? work : home }).joined(separator: ",")
                let version = revision.withLock { $0 }
                line = #"{"members":[\#(members)],"ok":true,"responder_cdhash":"\#(installedCDHash)","revision":\#(version),"schema":1}"#
            }
            calls.withLock { $0.append(call.arguments.last ?? "") }
            return (0, Data((line + "\n").utf8))
        }
    }
}

@MainActor
final class AssistantWindowActivityTests: XCTestCase {
    private typealias Object = [String: Any]
    private typealias Level = (id: String, generation: String, state: String)
    private typealias State = AssistantGridSnapshot.State
    private let instance = String(repeating: "a", count: 32)
    private let clock = OSAllocatedUnfairLock(initialState: (now: 11.0, reads: 0))
    private var receive: ((HostReply?) -> Void)?
    private var retried: [HostRequest] = []
    private var looks = 0
    /// What was asked for with the power button. Only the tests of Off and On expect it.
    private var power: [HostRequest]?
    private var powerReply: ((HostReply?) -> Void)?
    private var lastPass = 6

    private func model(_ roster: ActivityRoster) -> AppModel {
        var updates = AppUpdates.inert
        updates.monotonic = { [clock] in clock.withLock { $0.reads += 1; return $0.now } }
        let m = AppModel(outside: AppOutside(send: { [weak self] request, reply in
            switch request {
            case .snapshot:
                XCTAssertNil(self?.receive)
                self?.receive = reply
            case .probeAccess: reply(nil)
            case .retryExtra: self?.retried.append(request)
            case .lookAtOthers: self?.looks += 1
            case .start, .stop, .retry:
                XCTAssertNotNil(self?.power, "Unexpected starter request")
                self?.power?.append(request)
                self?.powerReply = reply
            default: XCTFail("Unexpected starter request")
            }
        }, cli: { _, _, _ in XCTFail("Unexpected CLI call") }, background: { .enabled },
           updates: updates, now: { Date(timeIntervalSince1970: 1000) }))
        m.lang = .en
        m.background = .enabled
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        m.enableWindowDisplayForTesting(acquire: {
            roster.rewritten.withLock { $0 = false }
            return roster
        }, capture: roster.capture)
        m.mainWindow(visible: true)
        return m
    }

    // Decode the socket fields from bytes, then pass the starter's snapshot
    // through the real reply codec before delivering it to the waiting poll.
    private func status(_ roster: ActivityRoster, pass: Int = 7, revision: Int? = 31,
                        main: String = ActivityRoster.main, working: Bool = true,
                        levels: [Level] = [("work", ActivityRoster.work, "working")],
                        failed: String = "parked") throws -> Snapshot {
        var object: Object = [
            "type": "host_status_result", "host_api": 1, "capabilities": ["unified_updates"],
            "instance_id": instance, "pid": 88, "start_time": 50, "image": 3,
            "owner": ["kind": "host", "tty": false] as Object, "task": ["active": !working],
            "admission": "open", "mode": "full", "data_root": roster.dataRoot, "intent_counter": 8,
            "activity": ["state": working ? "working" : "idle", "since": 90,
                         "turns_started": 9, "turns_finished": working ? 8 : 9] as Object,
            "updates": ["schema": 1, "managed": true, "generation": 4, "host_report_at": 999,
                        "executable": roster.executable, "active": NSNull()] as Object,
            "assistants": ["runner_api": 1, "registry": true, "has_extras": true,
                           "main_generation": main, "supervisor": true] as Object
        ]
        if let revision {
            object["display_activity"] = [
                "schema": 1, "main_generation": main, "revision": revision,
                "extras": levels.map { ["id": $0.id, "generation": $0.generation, "state": $0.state] }
            ] as Object
        }
        let bytes = try JSONSerialization.data(withJSONObject: object)
        let raw = AppSocket.hostReply(try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? Object), line: bytes)
        var s = Snapshot.empty(at: 1000)
        s.starter = "starter"
        s.pass = pass
        s.begun = pass
        s.observed = true
        s.adoptionAbsent = false
        s.adoption = .init(executable: roster.executable, dataRoot: roster.dataRoot, hostedConsent: true,
                           hostedEstablished: true, permissionsPassed: "full", cliVersion: "1.0")
        s.installationID = "unrelated-updater"
        s.desired = "running"
        s.view = "running"
        s.intentCounter = 8
        s.launch = .init(phase: "running")
        s.owner = try XCTUnwrap(OwnerStatus.decode(raw))
        s.ownerIsOwnChild = true
        s.ownerParentedHere = true
        s.ownerObservedAt = 10
        s.leaseHeld = true
        s.lastGeneration = 4
        // Runner order and retry revision are deliberately independent.
        let rows = levels.reversed().map { entry in
            Snapshot.Extras.Row(profile: entry.id, generation: entry.generation, enabled: entry.state != "off",
                                state: ["off": "disabled", "failed": failed][entry.state] ?? "running",
                                canRetry: entry.state == "failed" && failed == "parked")
        }
        s.extras = .init(state: .running, ownedSupervisor: true, rows: rows, revision: String(repeating: "b", count: 32))
        s.displayActivity = AssistantDisplayActivity(raw["display_activity"])
        XCTAssertEqual(s.displayActivity(at: 11)?.revision, revision)
        return s
    }

    private func deliver(_ snapshot: Snapshot) throws {
        let reply = HostReply(code: "ok", snapshot: snapshot)
        let decoded = try XCTUnwrap(HostXPCCodec.decodeReply(HostXPCCodec.encode(reply)))
        let finish = try XCTUnwrap(receive)
        receive = nil
        finish(decoded)
    }

    private func finishRead(_ m: AppModel) async throws {
        let work = try XCTUnwrap(m.windowWorkForTesting)
        await work.value
        XCTAssertNil(m.windowWorkForTesting)
    }

    private func open(_ roster: ActivityRoster, _ snapshot: Snapshot) async throws -> AppModel {
        let m = model(roster)
        m.poll()
        try deliver(snapshot)
        try await finishRead(m)
        XCTAssertFalse(m.live)
        XCTAssertTrue(m.reached.isEmpty)
        return m
    }

    private var busy: State {
        .activity(BreeActivity(instance: instance, image: 3, started: 9, working: true), observedAt: 10)
    }

    private func states(_ m: AppModel) throws -> [State] {
        try XCTUnwrap(m.assistantGridInput).snapshot.rows.map(\.state)
    }

    private func poll(_ m: AppModel, _ sample: Snapshot) throws {
        m.poll()
        try deliver(sample)
    }

    func testAssistantThatDidNotStartOffersOneTryAgainAndLeavesTheOthersAlone() async throws {
        let roster = ActivityRoster(includeHome: true)
        let levels: [Level] = [("work", ActivityRoster.work, "failed"), ("home", ActivityRoster.home, "working")]
        let m = try await open(roster, status(roster, levels: levels, failed: "waiting"))
        let id = try XCTUnwrap(m.assistantGridInput).snapshot.rows[1].id
        XCTAssertEqual(try states(m), [busy, .extra(.failed, observedAt: 10), .extra(.working, observedAt: 10)])
        XCTAssertEqual(try states(m)[1].label(L(.en)), "Didn't start")
        XCTAssertEqual(try states(m)[1].label(L(.it)), "Non si è avviato")
        XCTAssertEqual(try states(m)[1].current(at: 26), .unavailable)
        // It is still being started again on its own.
        XCTAssertFalse(try XCTUnwrap(m.assistantGridInput).snapshot.allows(.retry(id)))
        try poll(m, status(roster, pass: 8, levels: levels))
        let input = try XCTUnwrap(m.assistantGridInput)
        XCTAssertTrue(input.snapshot.allows(.retry(id)))
        XCTAssertFalse(input.snapshot.allows(.retry(input.snapshot.rows[2].id)))
        let retry = try XCTUnwrap(m.windowRetry(for: input))
        retry(.retry(input.snapshot.rows[2].id))
        XCTAssertTrue(retried.isEmpty)
        retry(.retry(id))
        retry(.retry(id))
        XCTAssertEqual(retried, [.retryExtra(profile: "work", generation: ActivityRoster.work,
                                             revision: String(repeating: "b", count: 32))])
        XCTAssertNil(try m.windowRetry(for: XCTUnwrap(m.assistantGridInput)))
    }

    #if DRIVER
    func testVMStoryReadsEveryAssistantFromTheWindow() async throws {
        let roster = ActivityRoster(includeHome: true)
        let levels: [Level] = [("work", ActivityRoster.work, "failed"), ("home", ActivityRoster.home, "off")]
        let m = try await open(roster, status(roster, working: false, levels: levels, failed: "waiting"))
        XCTAssertEqual(VMStory.vmAssistantStates(m, at: 11), "Bree:on,Work:failed,Home:off")
        XCTAssertEqual(VMStory.vmAssistantStates(m, at: 26), "Bree:unknown,Work:unknown,Home:unknown")
        try poll(m, status(roster, pass: 8, levels: levels))
        XCTAssertEqual(VMStory.vmAssistantStates(m, at: 11), "Bree:working,Work:retry,Home:off")
        XCTAssertEqual(VMStory.vmAssistantTiles(m, at: 11), "Bree:Working,Work:Didn't start,Home:Off")
        XCTAssertEqual(VMStory.vmAssistantTiles(m, at: 100), "Bree:Not reachable,Work:Not reachable,Home:Not reachable")
        let off = try await open(ActivityRoster(includeHome: true), down(roster))
        XCTAssertEqual(VMStory.vmAssistantStates(off, at: 11), "Bree:off,Work:off,Home:off")
    }
    #endif

    private func down(_ roster: ActivityRoster, pass: Int = 7, main: String = ActivityRoster.main,
                      rows: [Snapshot.Extras.Row]? = nil) throws -> Snapshot {
        var s = try status(roster, pass: pass, revision: nil)
        let discovery: Object = [
            "ok": true, "host_api": 1, "version": "1.0", "data_root": roster.dataRoot,
            "assistants": ["registry": true, "runner_api": 1, "main_generation": main,
                           "has_extras": true, "supervisor": false] as Object
        ]
        s.stored = try XCTUnwrap(Discovered.decode(try JSONSerialization.data(withJSONObject: discovery)))
        s.storedAt = Date(timeIntervalSince1970: 999)
        s.owner = nil
        s.ownerIsOwnChild = false
        s.ownerParentedHere = false
        s.leaseHeld = false
        s.desired = "stopped"
        s.view = "off"
        s.launch = .init(phase: "ended")
        var members = [Snapshot.Extras.Row(profile: "work", generation: ActivityRoster.work, enabled: true,
                                           state: "stopped", canRetry: false)]
        if roster.includeHome {
            members.append(.init(profile: "home", generation: ActivityRoster.home, enabled: false,
                                 state: "disabled", canRetry: false))
        }
        s.extras = .init(state: .down, ownedSupervisor: false, rows: rows ?? members, revision: nil)
        return s
    }

    func testWindowDownStoppedAndDisabledAreInactiveWithoutNewActions() async throws {
        let roster = ActivityRoster(includeHome: true)
        let s = try down(roster)
        XCTAssertEqual(CompanionPower.resolve(s, enabled: true, now: 11), .off)
        XCTAssertNil(s.displayActivity)
        XCTAssertNil(s.extras?.revision)
        let m = try await open(roster, s)
        let input = try XCTUnwrap(m.assistantGridInput)
        let grid = input.snapshot
        XCTAssertEqual(grid.rows.map(\.id.profileID), ["default", "work", "home"])
        XCTAssertEqual(grid.summary(at: 11, m.l), "All off")
        XCTAssertEqual(grid.summary(at: 11, L(.it)), "Tutti spenti")
        XCTAssertEqual(grid.summary(at: 11, m.l, checkingOff: true), "Checking…")
        XCTAssertFalse(grid.canCreate || grid.canManagePhones)
        for row in grid.rows {
            XCTAssertEqual(row.state, .groupOff(observedAt: 10))
            XCTAssertEqual(row.state.label(m.l), "Off")
            XCTAssertEqual(row.state.label(L(.it)), "Spento")
            XCTAssertTrue(row.state.displaysOff)
            XCTAssertEqual(row.state.observation, .inactive)
            var motion = BreeMotion(counts: row.character.counts)
            motion.observe(row.state.observation)
            XCTAssertFalse(motion.needsTick)
            XCTAssertFalse(row.state.ready)
            XCTAssertFalse(row.canChooseProvider || row.canOpenSettings || row.canRetry)
            for action in [AssistantGridAction.provider(row.id), .settings(row.id), .retry(row.id),
                           .phones(installationID: grid.installationID), .newAssistant(installationID: grid.installationID)] {
                XCTAssertFalse(grid.allows(action))
                input.perform(action)
            }
        }
        XCTAssertEqual(m.face.row, "15")
        XCTAssertEqual(m.face.press, .start)
        XCTAssertNil(m.question)
        XCTAssertNil(m.routeSession)
        XCTAssertTrue(m.reached.isEmpty)
    }

    func testWindowDownOriginalObservationExpiresOnRetainedGridAndGetter() async throws {
        let roster = ActivityRoster()
        let s = try down(roster)
        let m = try await open(roster, s)
        clock.withLock { $0.now = 25 }
        try poll(m, s)
        let grid = try XCTUnwrap(m.assistantGridInput).snapshot
        for row in grid.rows {
            XCTAssertEqual(row.state.current(at: 25).observedAt, 10)
            XCTAssertEqual(row.state.current(at: 9.999), .unavailable)
            XCTAssertEqual(row.state.current(at: 25.001), .unavailable)
        }
        XCTAssertEqual(grid.summary(at: 25, m.l), "All off")
        XCTAssertEqual(grid.summary(at: 25.001, m.l), "None ready")
        XCTAssertEqual(grid.summary(at: 25.001, m.l, checkingOff: true), "None ready")
        clock.withLock { $0.now = 25.001 }
        XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        try poll(m, s)
        XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === grid.publication)
        XCTAssertEqual(roster.calls.withLock { $0 }, ["discover", "assistant-roster"])
        XCTAssertEqual(State.off.current(at: 100), .off)
        XCTAssertNil(State.off.observedAt)
        XCTAssertEqual(State.extra(.off, observedAt: 10).observation, .extra(working: false))
    }

    func testWindowDownRequiresExactOrderedRosterEvenWithConfirmedPower() async throws {
        let roster = ActivityRoster(includeHome: true)
        let rows = try XCTUnwrap(try down(roster).extras?.rows)
        let other = Snapshot.Extras.Row(profile: "other", generation: ActivityRoster.home, enabled: false,
                                        state: "disabled", canRetry: false)
        let replacement = Snapshot.Extras.Row(profile: "home", generation: ActivityRoster.replacement, enabled: false,
                                              state: "disabled", canRetry: false)
        for sample in [
            try down(roster, main: ActivityRoster.replacement),
            try down(roster, rows: [rows[0]]),
            try down(roster, rows: rows + [.init(profile: "other", generation: ActivityRoster.replacement,
                                                 enabled: true, state: "stopped", canRetry: false)]),
            try down(roster, rows: [rows[0], other]),
            try down(roster, rows: [rows[0], replacement]),
            try down(roster, rows: [rows[1], rows[0]])
        ] {
            XCTAssertEqual(CompanionPower.resolve(sample, enabled: true, now: 11), .off)
            let m = try await open(roster, sample)
            let grid = try XCTUnwrap(m.assistantGridInput).snapshot
            XCTAssertEqual(grid.rows.map(\.id.generation), [ActivityRoster.main, ActivityRoster.work, ActivityRoster.home])
            XCTAssertEqual(grid.rows.map(\.state), [.unavailable, .unavailable, .unavailable])
            XCTAssertEqual(grid.summary(at: 11, m.l), "None ready")
            try poll(m, sample)
            XCTAssertNil(m.windowWorkForTesting)
        }
        XCTAssertEqual(roster.calls.withLock { $0.count }, 12)
    }

    func testWindowDownRejectsFutureStaleDiscoveryAndUnconfirmedStops() async throws {
        let roster = ActivityRoster()
        let s = try down(roster)
        let m = try await open(roster, s)
        let grid = try XCTUnwrap(m.assistantGridInput).snapshot
        let rows = try XCTUnwrap(s.extras?.rows)
        let changes: [(inout Snapshot) -> Void] = [
            { $0.ownerObservedAt = 12 }, { $0.ownerObservedAt = nil },
            { $0.storedAt = Date(timeIntervalSince1970: 984) }, { $0.storedAt = nil },
            { $0.stored?.registry = false }, { $0.stored?.dataRoot = "/other" },
            { $0.desired = "running" },
            { $0.extras = .init(state: .checking, ownedSupervisor: false, rows: rows, revision: nil) },
            { $0.extras = .init(state: .down, ownedSupervisor: false, rows: rows, revision: "31") },
            { $0.extras = .init(state: .down, ownedSupervisor: false, rows: [
                .init(profile: "work", generation: ActivityRoster.work, enabled: true, state: "running", canRetry: false)
            ], revision: nil) },
            // Our own Off is under way.
            { $0.view = "turning_off" }, { $0.pending = .init(id: "stop", kind: "stop", phase: "handover") }
        ]
        for (index, change) in changes.enumerated() {
            var sample = s
            change(&sample)
            try poll(m, sample)
            XCTAssertEqual(try states(m), Array(repeating: index < changes.count - 2 ? .unavailable : .stopping, count: 2))
            XCTAssertTrue(m.assistantGridInput?.snapshot.publication === grid.publication)
            XCTAssertNil(m.windowWorkForTesting)
        }
        XCTAssertEqual(roster.calls.withLock { $0 }, ["discover", "assistant-roster"])
        var missing = s
        missing.stored = nil
        let unconfirmed = try await open(roster, missing)
        XCTAssertEqual(try states(unconfirmed), [.unavailable, .unavailable])
    }

    func testWindowDownRechecksOrderAndRunningActivityOnEachPoll() async throws {
        let roster = ActivityRoster(includeHome: true)
        let s = try down(roster)
        let m = try await open(roster, s)
        let grid = try XCTUnwrap(m.assistantGridInput).snapshot
        let rows = try XCTUnwrap(s.extras?.rows)
        try poll(m, down(roster, pass: 8, rows: Array(rows.reversed())))
        XCTAssertEqual(try states(m), [.unavailable, .unavailable, .unavailable])
        try poll(m, down(roster, pass: 9))
        XCTAssertEqual(try states(m), Array(repeating: State.groupOff(observedAt: 10), count: 3))
        let levels: [Level] = [("work", ActivityRoster.work, "off"), ("home", ActivityRoster.home, "off")]
        try poll(m, status(roster, pass: 10, revision: nil, levels: levels))
        XCTAssertEqual(try states(m), [.unavailable, .unavailable, .unavailable])
        try poll(m, status(roster, pass: 11, levels: levels))
        XCTAssertEqual(try states(m), [busy, .extra(.off, observedAt: 10), .extra(.off, observedAt: 10)])
        XCTAssertEqual(m.assistantGridInput?.snapshot.summary(at: 11, m.l), "1 working")
        XCTAssertEqual(m.face.press, .stop(instance: instance, confirmed: false))
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === grid.publication)
        XCTAssertEqual(grid.summary(at: 11, m.l), "All off")
        var solo = try down(roster, pass: 12)
        solo.extras = nil
        solo.stored?.runner = nil
        try poll(m, solo)
        XCTAssertNil(m.assistantGridInput)
        XCTAssertEqual(m.face.press, .start)
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertEqual(roster.calls.withLock { $0 }, ["discover", "assistant-roster"])
    }

    func testListStaysThroughAFailedLookWhileOffAndThroughOurOwnStart() async throws {
        let roster = ActivityRoster(includeHome: true)
        let off = try down(roster)
        let m = try await open(roster, off)
        let grid = try XCTUnwrap(m.assistantGridInput).snapshot
        let rows = try XCTUnwrap(off.extras?.rows)
        var unanswered = try down(roster, pass: 8)
        unanswered.stored = nil
        unanswered.extras = .init(state: .checking, ownedSupervisor: false, rows: rows, revision: nil)
        try poll(m, unanswered)
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === grid.publication)
        let levels: [Level] = [("work", ActivityRoster.work, "free"), ("home", ActivityRoster.home, "free")]
        var starting = try status(roster, pass: 9, revision: nil, levels: levels)
        starting.extras = .init(state: .checking, ownedSupervisor: false, rows: rows, revision: nil)
        try poll(m, starting)
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === grid.publication)
        XCTAssertNil(m.windowWorkForTesting)
        // Somebody else's runner still ends it.
        starting.pass = 10
        starting.begun = 10
        starting.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil)
        try poll(m, starting)
        XCTAssertNil(m.assistantGridInput)
    }

    func testWindowDownRespectsPanelsVisibilityAdoptionAndManualReads() async throws {
        let roster = ActivityRoster()
        let s = try down(roster)
        let m = try await open(roster, s)
        let first = try XCTUnwrap(m.assistantGridInput).snapshot.publication
        m.question = Questions.firstStart(m.l)
        XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        m.question = nil
        m.routeSession = RouteSession(target: s.adoption, attempt: 0, read: 1, changes: 0)
        try poll(m, s)
        XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        XCTAssertNotNil(m.routeSession)
        m.routeSession = nil
        XCTAssertEqual(try states(m), [.groupOff(observedAt: 10), .groupOff(observedAt: 10)])
        m.mainWindow(visible: false)
        XCTAssertNil(m.assistantGridInput)
        m.mainWindow(visible: true)
        XCTAssertEqual(try states(m), [.checking, .checking])
        try await finishRead(m)
        XCTAssertFalse(m.assistantGridInput?.snapshot.publication === first)
        XCTAssertEqual(try states(m), [.groupOff(observedAt: 10), .groupOff(observedAt: 10)])
        let manual = try XCTUnwrap(m.beginAssistantGrid())
        let work = try XCTUnwrap(manual.readDisplayForTesting(computer: "Desk", acquire: { roster },
                                                              capture: roster.capture))
        let accepted = await work.value
        XCTAssertTrue(accepted)
        try poll(m, s)
        XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        var changed = s
        changed.adoption?.hostedConsent = false
        try poll(m, changed)
        XCTAssertFalse(manual.current)
        XCTAssertNil(m.assistantGridInput)
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertEqual(roster.calls.withLock { $0.count }, 6)
    }

    func testWindowDownWaitsForPowerReplyAndNewPass() async throws {
        let roster = ActivityRoster()
        var updates = AppUpdates.inert
        updates.monotonic = { [clock] in clock.withLock { $0.now } }
        var start: ((HostReply?) -> Void)?
        let m = AppModel(outside: AppOutside(send: { [weak self] request, reply in
            switch request {
            case .snapshot: self?.receive = reply
            case .probeAccess, .lookAtOthers: reply(nil)
            case .start: start = reply
            default: XCTFail("Unexpected starter request")
            }
        }, cli: { _, _, _ in XCTFail("Unexpected CLI call") }, background: { .enabled },
           updates: updates, now: { Date(timeIntervalSince1970: 1000) }))
        m.background = .enabled
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        m.enableWindowDisplayForTesting(acquire: { roster }, capture: roster.capture)
        m.mainWindow(visible: true)
        let s = try down(roster)
        try poll(m, s)
        try await finishRead(m)
        m.request(.start)
        XCTAssertEqual(try states(m), [.starting, .starting])
        try XCTUnwrap(start)(HostReply(code: "recorded", snapshot: s))
        XCTAssertEqual(try states(m), [.starting, .starting])
        try poll(m, down(roster, pass: 8))
        XCTAssertEqual(try states(m), [.groupOff(observedAt: 10), .groupOff(observedAt: 10)])
        XCTAssertEqual(roster.calls.withLock { $0 }, ["discover", "assistant-roster"])
        XCTAssertTrue(m.reached.isEmpty)
    }

    func testWindowRevisionCheckedRenameWithoutFocusOrNewAuthority() async throws {
        let roster = ActivityRoster()
        var updates = AppUpdates.inert
        updates.monotonic = { [clock] in clock.withLock { $0.now } }
        var stop: ((HostReply?) -> Void)?
        let m = AppModel(outside: AppOutside(send: { [weak self] request, reply in
            switch request {
            case .snapshot: self?.receive = reply
            case .probeAccess, .lookAtOthers: reply(nil)
            case .stop: stop = reply
            default: XCTFail("Unexpected starter request")
            }
        }, cli: { _, _, _ in XCTFail("Unexpected CLI call") }, background: { .enabled },
           updates: updates, now: { Date(timeIntervalSince1970: 1000) }))
        m.background = .enabled
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        let capture = roster.capture
        m.enableWindowDisplayForTesting(acquire: { roster }) { call, admit in
            guard let reply = capture(call, admit) else { return nil }
            guard call.arguments == ["setup-api", "assistant-roster"] else { return reply }
            switch roster.revision.withLock({ $0 }) {
            case 32: return nil
            case 33:
                let changed = String(decoding: reply.output, as: UTF8.self)
                    .replacingOccurrences(of: "V29yaw==", with: Data("Studio".utf8).base64EncodedString())
                    .replacingOccurrences(of: "ginger", with: "domino")
                return (reply.status, Data(changed.utf8))
            default: return reply
            }
        }
        m.mainWindow(visible: true)
        try poll(m, status(roster))
        try await finishRead(m)
        let first = try XCTUnwrap(m.assistantGridInput).snapshot
        let press = m.face.press
        roster.revision.withLock { $0 = 32 }
        m.request(.stop(instance: instance, confirmed: false))
        try poll(m, status(roster, pass: 8, revision: 32))
        XCTAssertNil(m.windowWorkForTesting)
        let answer = try XCTUnwrap(stop)
        answer(nil)
        try poll(m, status(roster, pass: 9, revision: 32))
        try await finishRead(m)
        try poll(m, status(roster, pass: 10, revision: 32))
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === first.publication)
        XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10)])
        XCTAssertNil(m.deletionRevision(for: first))

        roster.revision.withLock { $0 = 33 }
        try poll(m, status(roster, pass: 11, revision: 33))
        XCTAssertEqual(m.assistantGridInput?.snapshot.rows.last?.name, "Work")
        XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10)])
        try await finishRead(m)
        let input = try XCTUnwrap(m.assistantGridInput)
        let grid = input.snapshot
        XCTAssertEqual(grid.rows.map(\.id), first.rows.map(\.id))
        XCTAssertEqual(grid.rows.last?.name, "Studio")
        XCTAssertEqual(grid.rows.last?.character, .domino)
        XCTAssertEqual(grid.rows.map(\.state), [busy, .extra(.working, observedAt: 10)])
        XCTAssertFalse(grid.canCreate || grid.canManagePhones)
        XCTAssertTrue(grid.rows.allSatisfy { !$0.canChooseProvider && !$0.canOpenSettings && !$0.canRetry })
        XCTAssertEqual(m.face.press, press)
        XCTAssertTrue(m.reached.isEmpty)

        try poll(m, status(roster, pass: 10, revision: 34))
        XCTAssertEqual(m.snapshot?.pass, 11)
        try poll(m, status(roster, pass: 12, revision: 32))
        XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10)])
        XCTAssertNil(m.deletionRevision(for: grid))
        XCTAssertEqual(m.assistantGridInput?.snapshot.rows.last?.name, "Studio")
        XCTAssertNil(m.windowWorkForTesting)
        let read = ["discover", "assistant-roster"]
        XCTAssertEqual(roster.calls.withLock { $0 }, read + read + read)
    }

    func testWindowRevisionOlderRepliesSpendHighestAttemptAndFocusStillReads() async throws {
        let roster = ActivityRoster()
        let m = try await open(roster, status(roster))
        roster.revision.withLock { $0 = 30 }
        try poll(m, status(roster, pass: 8, revision: 35))
        try await finishRead(m)
        roster.revision.withLock { $0 = 32 }
        let revisions: [Int?] = [35, nil, 34, 31, 35]
        for (index, revision) in revisions.enumerated() {
            try poll(m, status(roster, pass: 9 + index, revision: revision))
            XCTAssertNil(m.windowWorkForTesting)
        }
        m.becameActive()
        try await finishRead(m)
        XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10)])
        XCTAssertNil(m.deletionRevision(for: try XCTUnwrap(m.assistantGridInput).snapshot))
        try poll(m, status(roster, pass: 14, revision: 35))
        XCTAssertNil(m.windowWorkForTesting)
        try poll(m, status(roster, pass: 15, revision: 32))
        XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10)])
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertEqual(roster.calls.withLock { $0.count }, 6)

        roster.revision.withLock { $0 = 33 }
        try poll(m, status(roster, pass: 16, revision: 36))
        try await finishRead(m)
        try poll(m, status(roster, pass: 17, revision: 36))
        XCTAssertNil(m.deletionRevision(for: try XCTUnwrap(m.assistantGridInput).snapshot))
        XCTAssertNil(m.windowWorkForTesting)
        try poll(m, status(roster, pass: 18, revision: 33))
        XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10)])
        XCTAssertEqual(roster.calls.withLock { $0.count }, 8)
    }

    func testWindowRevisionCoalescesUntilAnotherEligiblePollAndNeverRenewsAge() async throws {
        let roster = ActivityRoster()
        let m = try await open(roster, status(roster))
        roster.revision.withLock { $0 = 32 }
        try poll(m, status(roster, pass: 8, revision: 32))
        let work = try XCTUnwrap(m.windowWorkForTesting)
        // Stay on the main actor until all three observations have arrived.
        try poll(m, status(roster, pass: 9, revision: 33))
        try poll(m, status(roster, pass: 10, revision: 34))
        XCTAssertEqual(m.windowWorkForTesting, work)
        try await finishRead(m)
        XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10)])
        XCTAssertNil(m.deletionRevision(for: try XCTUnwrap(m.assistantGridInput).snapshot))
        XCTAssertEqual(roster.calls.withLock { $0.count }, 4)
        roster.revision.withLock { $0 = 34 }
        clock.withLock { $0.now = 12.501 }
        try poll(m, status(roster, pass: 11, revision: 34))
        XCTAssertNil(m.windowWorkForTesting)
        var fresh = try status(roster, pass: 12, revision: 34)
        fresh.ownerObservedAt = 12
        try poll(m, fresh)
        clock.withLock { $0.now = 27.001 }
        try await finishRead(m)
        XCTAssertEqual(m.snapshot?.ownerObservedAt, 12)
        XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        fresh.ownerObservedAt = 27
        fresh.pass = 13
        fresh.begun = 13
        try poll(m, fresh)
        XCTAssertEqual(try states(m).last, .extra(.working, observedAt: 27))
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertEqual(roster.calls.withLock { $0.count }, 6)
    }

    func testWindowRevisionRequiresExactOrderedMembershipEvenWithRunningProof() async throws {
        let roster = ActivityRoster(includeHome: true)
        let work: Level = ("work", ActivityRoster.work, "working")
        let home: Level = ("home", ActivityRoster.home, "free")
        // Those that are in both keep their words. Nothing can be pressed on them, and the list isn't read again for it.
        let known: [State] = [busy, .extra(.working, observedAt: 10), .checking]
        for (sample, words) in [
            (try status(roster, revision: 32, levels: [home, work]), [busy, .extra(.working, observedAt: 10), .extra(.free, observedAt: 10)]),
            (try status(roster, revision: 32, levels: [work]), known),
            (try status(roster, revision: 32, levels: [work, ("other", ActivityRoster.home, "free")]), known),
            (try status(roster, revision: 32, levels: [work, ("home", ActivityRoster.replacement, "free")]), known),
            (try status(roster, revision: 32, main: ActivityRoster.replacement, levels: [work, home]), [.unavailable, .unavailable, .unavailable])
        ] as [(Snapshot, [State])] {
            // Hold the runner hints constant across the initial read and poll.
            XCTAssertEqual(CompanionPower.resolve(sample, enabled: true, now: 11), .running)
            let m = try await open(roster, sample)
            try poll(m, sample)
            XCTAssertEqual(try states(m), words)
            XCTAssertNil(m.deletionRevision(for: try XCTUnwrap(m.assistantGridInput).snapshot))
            XCTAssertNil(m.windowWorkForTesting)
        }
        XCTAssertEqual(roster.calls.withLock { $0.count }, 10)
    }

    func testWindowRevisionBlockedEvidenceDoesNotSpendAttemptOrBypassDeferral() async throws {
        let roster = ActivityRoster()
        let m = try await open(roster, status(roster))
        let first = try XCTUnwrap(m.assistantGridInput).snapshot.publication
        let hint = try status(roster, pass: 8, revision: 32)
        let changes: [(inout Snapshot) -> Void] = [
            { $0.ownerObservedAt = nil }, { $0.ownerObservedAt = 12 }, { $0.begun = 9 },
            { $0.ownerParentedHere = false }, { $0.owner?.mode = "partial" },
            { $0.owner?.updates?.managed = false }, { $0.desired = "stopped" },
            {
                $0.pending = .init(id: "stop", kind: "stop", phase: "handover", targetOwned: true)
                $0.view = "waiting_idle"
            }
        ]
        for change in changes {
            var sample = hint
            change(&sample)
            try poll(m, sample)
            XCTAssertNil(m.windowWorkForTesting)
        }
        m.question = Questions.firstStart(m.l)
        try poll(m, hint)
        XCTAssertNil(m.windowWorkForTesting)
        m.question = nil
        m.routeSession = RouteSession(target: hint.adoption, attempt: 0, read: 1, changes: 0)
        try poll(m, hint)
        m.routeSession = nil
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === first)
        XCTAssertNil(m.windowWorkForTesting)
        roster.revision.withLock { $0 = 32 }
        try poll(m, hint)
        m.question = Questions.firstStart(m.l)
        try await finishRead(m)
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === first)
        XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        m.question = nil
        XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10)])
        XCTAssertEqual(roster.calls.withLock { $0.count }, 4)
    }

    func testReopenedWindowShowsTheKnownAssistantsUntilTheFirstAnswer() async throws {
        let roster = ActivityRoster(includeHome: true)
        let levels: [Level] = [("work", ActivityRoster.work, "free"), ("home", ActivityRoster.home, "free")]
        let m = try await open(roster, status(roster, levels: levels))
        let known = try XCTUnwrap(m.assistantGridInput).snapshot
        m.mainWindow(visible: false)
        m.mainWindow(visible: true)
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot
        XCTAssertEqual(shown.rows.map(\.id), known.rows.map(\.id))
        XCTAssertEqual(shown.rows.map(\.name), known.rows.map(\.name))
        XCTAssertEqual(try states(m), [.checking, .checking, .checking])
        for row in shown.rows {
            XCTAssertFalse(shown.allows(.settings(row.id)) || shown.allows(.provider(row.id)) || shown.allows(.retry(row.id)))
        }
        try await finishRead(m)
        XCTAssertEqual(try states(m), [busy, .extra(.free, observedAt: 10), .extra(.free, observedAt: 10)])

        // Without the others there is nothing to keep.
        m.mainWindow(visible: false)
        var solo = try status(roster, pass: 8, revision: nil)
        solo.extras = nil
        solo.owner?.runner = nil
        solo.owner?.supervisor = false
        m.take(solo)
        m.mainWindow(visible: true)
        XCTAssertNil(m.assistantGridInput)
    }

    func testWindowRevisionCloseResetsAttemptsAndManualReplacementIgnoresHints() async throws {
        let roster = ActivityRoster()
        let m = try await open(roster, status(roster))
        let hint = try status(roster, pass: 8, revision: 35)
        try poll(m, hint)
        let old = try XCTUnwrap(m.windowWorkForTesting)
        m.mainWindow(visible: false)
        await old.value
        XCTAssertNil(m.assistantGridInput)
        XCTAssertNil(m.windowWorkForTesting)
        m.mainWindow(visible: true)
        try await finishRead(m)
        XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10)])
        XCTAssertNil(m.deletionRevision(for: try XCTUnwrap(m.assistantGridInput).snapshot))
        roster.revision.withLock { $0 = 35 }
        try poll(m, hint)
        try await finishRead(m)
        XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10)])

        try poll(m, status(roster, pass: 9, revision: 36))
        let replaced = try XCTUnwrap(m.windowWorkForTesting)
        let manual = try XCTUnwrap(m.beginAssistantGrid())
        await replaced.value
        XCTAssertNil(m.assistantGridInput)
        let read = try XCTUnwrap(manual.readDisplayForTesting(computer: "Desk", acquire: { roster },
                                                              capture: roster.capture))
        let accepted = await read.value
        XCTAssertTrue(accepted)
        try poll(m, status(roster, pass: 10, revision: 37))
        XCTAssertTrue(manual.current)
        XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        XCTAssertNil(m.windowWorkForTesting)
    }

    func testWindowActivityPollChangesOnlyWorkAndKeepsControlsAndIdentity() async throws {
        let roster = ActivityRoster()
        let m = try await open(roster, status(roster))
        clock.withLock { $0.reads = 0 }
        let input = try XCTUnwrap(m.assistantGridInput)
        // Once for the words, and once for how long they are kept.
        XCTAssertEqual(clock.withLock { $0.reads }, 2)
        let grid = input.snapshot
        XCTAssertEqual(grid.rows.map(\.state), [busy, .extra(.working, observedAt: 10)])
        XCTAssertEqual(grid.summary(at: 11, m.l), "2 working")
        XCTAssertEqual(grid.installationID, ActivityRoster.main)
        XCTAssertEqual(grid.rows.map(\.name), ["Bree", "Work"])
        XCTAssertFalse(grid.canCreate || grid.canManagePhones)
        for row in grid.rows {
            XCTAssertFalse(row.canChooseProvider || row.canOpenSettings || row.canRetry)
            for action in [AssistantGridAction.provider(row.id), .settings(row.id), .retry(row.id),
                           .phones(installationID: grid.installationID), .newAssistant(installationID: grid.installationID)] {
                XCTAssertFalse(grid.allows(action))
                input.perform(action)
            }
        }
        XCTAssertEqual(m.face.press, .askBusy(instance: instance))
        let press = Action.stop(instance: instance, confirmed: false)
        m.poll()
        try deliver(status(roster, pass: 8, levels: [("work", ActivityRoster.work, "free")]))
        let changed = try XCTUnwrap(m.assistantGridInput).snapshot
        XCTAssertTrue(changed.publication === grid.publication)
        XCTAssertEqual(changed.rows.map(\.id), grid.rows.map(\.id))
        XCTAssertEqual(changed.rows.map(\.state), [busy, .extra(.free, observedAt: 10)])
        XCTAssertEqual(grid.rows.last?.state, .extra(.working, observedAt: 10))
        XCTAssertEqual(m.face.press, press)
        m.poll()
        // This pass could not tell who is working. The last answer stands until it is too old.
        try deliver(status(roster, pass: 9, revision: nil))
        XCTAssertEqual(try states(m), [busy, .extra(.free, observedAt: 10)])
        clock.withLock { $0.now = 25.001 }
        XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === grid.publication)
        XCTAssertNil(m.question)
        XCTAssertNil(m.routeSession)
        XCTAssertNil(m.windowWorkForTesting)
        // Nobody could be read, so Off asks.
        XCTAssertEqual(m.face.press, .askBusy(instance: instance))
        for (lang, title) in [(.en, "An assistant may still be working."),
                              (.it, "Un assistente potrebbe essere ancora al lavoro.")] as [(Lang, String)] {
            m.lang = lang
            m.perform(m.face.press)
            XCTAssertEqual(m.question?.title, title)
            XCTAssertEqual(m.question?.action, .stop(instance: instance, confirmed: true))
            m.answer(nil)
        }
        XCTAssertEqual(roster.calls.withLock { $0 }, ["discover", "assistant-roster"])
        XCTAssertTrue(m.reached.isEmpty)
    }

    /// A look at everything can take a few seconds. Meanwhile the window says what the last one said, and sends nothing on it.
    func testTilesKeepTheirWordsWhileTheNextAnswerIsAwaited() async throws {
        let roster = ActivityRoster()
        let m = try await open(roster, status(roster, levels: [("work", ActivityRoster.work, "free")]))
        let press = m.face.press
        XCTAssertEqual(press, .stop(instance: instance, confirmed: false))
        clock.withLock { $0.now = 13.8 }
        let grid = try XCTUnwrap(m.assistantGridInput).snapshot
        XCTAssertEqual(grid.rows.map { $0.state.current(at: 13.8).label(m.l) }, ["Working", "Ready"])
        XCTAssertEqual(grid.summary(at: 13.8, m.l), "1 working")
        XCTAssertEqual(m.breeObservation(unoccluded: true, at: 13.8), busy.observation)
        XCTAssertEqual(m.face.row, "6")
        XCTAssertEqual(m.face.title, "Your assistants are on")
        XCTAssertNil(m.deletionRevision(for: grid, now: 13.8))
        // One of them may have begun to work since. Off waits for the next status, also when it was drawn before.
        XCTAssertEqual(m.face.press, .askBusy(instance: instance))
        m.perform(press)
        let waiting = try XCTUnwrap(m.waitingPress)
        XCTAssertNil(m.question)
        XCTAssertNil(receive)
        clock.withLock { $0.now = 25.001 }
        XCTAssertEqual(grid.rows.map { $0.state.current(at: 25.001).label(m.l) }, ["Not reachable", "Not reachable"])
        XCTAssertEqual(m.breeObservation(unoccluded: true, at: 25.001), .unavailable)
        XCTAssertEqual(m.face.title, "Checking assistants…")
        // No status has come, so Off asks.
        await waiting.value
        XCTAssertEqual(m.question?.action, .stop(instance: instance, confirmed: true))
        m.answer(nil)
        XCTAssertNil(receive)
    }

    /// Only waiting keeps the old words. What Briglia or the starter says itself is shown with the same status.
    func testARealChangeShowsAtOnceWhileTheNextAnswerIsAwaited() async throws {
        let roster = ActivityRoster()
        let free: [Level] = [("work", ActivityRoster.work, "free")]
        let m = try await open(roster, status(roster, working: false, levels: free))
        clock.withLock { $0.now = 13.8 }
        // The others couldn't be checked in this pass, but the first one says that it works now.
        var partial = try status(roster, pass: 8, revision: nil, levels: free)
        partial.ownerObservedAt = 13
        try poll(m, partial)
        XCTAssertEqual(try states(m), [.activity(BreeActivity(instance: instance, image: 3, started: 9, working: true), observedAt: 13),
                                       .extra(.free, observedAt: 10)])
        var failed = try status(roster, pass: 9, levels: [("work", ActivityRoster.work, "failed")])
        failed.ownerObservedAt = 13.5
        try poll(m, failed)
        XCTAssertEqual(try states(m)[1], .extra(.failed, observedAt: 13.5))
        var off = try down(roster, pass: 10)
        off.ownerObservedAt = 13.7
        try poll(m, off)
        XCTAssertEqual(try states(m), [.groupOff(observedAt: 13.7), .groupOff(observedAt: 13.7)])
        XCTAssertEqual(m.face.row, "15")
        clock.withLock { $0.now = 11 }
        let other = try await open(roster, status(roster, levels: free))
        clock.withLock { $0.now = 13.8 }
        var foreign = try status(roster, pass: 8, revision: nil, levels: free)
        foreign.view = "supervised"
        foreign.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil)
        try poll(other, foreign)
        XCTAssertEqual(other.face.row, "1")
        XCTAssertNil(other.assistantGridInput)
    }

    /// The first one stopped unexpectedly. The starter knows that, so the last full answer isn't kept any longer.
    func testACrashShowsAtOnceWhileTheNextAnswerIsAwaited() async throws {
        let roster = ActivityRoster()
        for view in ["starting", "one_moment"] {
            clock.withLock { $0.now = 11 }
            let m = try await open(roster, status(roster, levels: [("work", ActivityRoster.work, "free")]))
            clock.withLock { $0.now = 13.8 }
            XCTAssertEqual(m.face.row, "6", view)
            XCTAssertEqual(try states(m), [busy, .extra(.free, observedAt: 10)], view)
            var crashed = try down(roster, pass: 8)
            crashed.desired = "running"
            crashed.view = view
            crashed.launch = .init(phase: "ended", crashes: 1)
            crashed.stored?.supervisor = true
            crashed.extras = .init(state: .checking, ownedSupervisor: true, rows: [
                .init(profile: "work", generation: ActivityRoster.work, enabled: true, state: "running", canRetry: false)
            ], revision: nil)
            try poll(m, crashed)
            XCTAssertEqual(m.face.row, "9", view)
            XCTAssertEqual(m.face.line, "Starting it again…", view)
            XCTAssertEqual(try states(m), [.starting, .on], view)
            XCTAssertEqual(m.breeObservation(unoccluded: true, at: 13.8), .unavailable, view)
        }
    }

    func testWindowActivityOriginalTimeExpiresOnTimelineAndOnRepeatedPoll() async throws {
        let roster = ActivityRoster()
        var s = try status(roster, working: false, levels: [("work", ActivityRoster.work, "free")])
        let m = try await open(roster, s)
        let ready = State.activity(BreeActivity(instance: instance, image: 3, started: 9, working: false), observedAt: 10)
        clock.withLock { $0.now = 25 }
        let grid = try XCTUnwrap(m.assistantGridInput).snapshot
        XCTAssertEqual(grid.rows.map(\.state), [ready, .extra(.free, observedAt: 10)])
        XCTAssertEqual(grid.summary(at: 25, m.l), "2 ready")
        XCTAssertEqual(grid.rows.map { $0.state.current(at: 25.001) }, [.unavailable, .unavailable])
        clock.withLock { $0.now = 25.001 }
        m.poll()
        try deliver(s)
        XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        XCTAssertEqual(m.snapshot?.ownerObservedAt, 10)
        for time in [nil, 26.0] as [Double?] {
            s.ownerObservedAt = time
            m.take(s)
            XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        }
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === grid.publication)
    }

    func testWindowActivityMissingMainTurnsAndLegacySolo() async throws {
        let roster = ActivityRoster()
        var s = try status(roster, working: false)
        s.owner?.activity = nil
        let m = try await open(roster, s)
        XCTAssertEqual(m.snapshot?.owner?.taskActive, true)
        XCTAssertEqual(try states(m), [.unavailable, .extra(.working, observedAt: 10)])
        XCTAssertEqual(m.face.press, .askBusy(instance: instance))

        var solo = try status(roster, pass: 8, revision: nil)
        solo.extras = nil
        solo.owner?.runner = nil
        solo.owner?.supervisor = false
        m.poll()
        try deliver(solo)
        XCTAssertNil(m.assistantGridInput)
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertEqual(m.face.press, .stop(instance: instance, confirmed: false))
        XCTAssertEqual(m.breeObservation(unoccluded: true, at: 11), busy.observation)
        XCTAssertEqual(roster.calls.withLock { $0 }, ["discover", "assistant-roster"])
    }

    func testWindowActivityOrderedJoinRejectsMismatchEvenWithValidRunnerProof() async throws {
        let roster = ActivityRoster(includeHome: true)
        let work: Level = ("work", ActivityRoster.work, "free")
        let home: Level = ("home", ActivityRoster.home, "working")
        let s = try status(roster, levels: [work, home])
        let m = try await open(roster, s)
        let grid = try XCTUnwrap(m.assistantGridInput).snapshot
        XCTAssertEqual(grid.rows.map(\.state), [busy, .extra(.free, observedAt: 10), .extra(.working, observedAt: 10)])
        for mismatch in [
            try status(roster, levels: [home, work]),
            try status(roster, levels: [work, ("home", ActivityRoster.replacement, "working")]),
            try status(roster, levels: [work, ("other", ActivityRoster.home, "working")]),
            try status(roster, levels: [work]),
            try status(roster, main: ActivityRoster.replacement, levels: [work, home])
        ] {
            XCTAssertEqual(CompanionPower.resolve(mismatch, enabled: true, now: 11), .running)
            m.take(mismatch)
            // A changed runner membership hint requires its own independent read.
            if m.windowWorkForTesting != nil { try await finishRead(m) }
            let withheld = try XCTUnwrap(m.assistantGridInput).snapshot
            XCTAssertEqual(withheld.rows.map(\.id), grid.rows.map(\.id))
            XCTAssertEqual(withheld.rows.map(\.state), [.unavailable, .unavailable, .unavailable])
        }
    }

    func testWindowActivityOldReplyAfterRefreshUsesAcceptedRosterRevision() async throws {
        let roster = ActivityRoster()
        let m = try await open(roster, status(roster))
        let first = try XCTUnwrap(m.assistantGridInput).snapshot
        XCTAssertEqual(first.rows.first?.state, busy)
        m.poll()
        let late = try status(roster, pass: 8)
        roster.revision.withLock { $0 = 32 }
        m.becameActive()
        try await finishRead(m)
        let refreshed = try XCTUnwrap(m.assistantGridInput).snapshot
        XCTAssertFalse(first.publication === refreshed.publication)
        XCTAssertEqual(refreshed.rows.map(\.state), [busy, .extra(.working, observedAt: 10)])
        try deliver(late)
        XCTAssertEqual(m.snapshot?.pass, 8)
        XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10)])
        XCTAssertNil(m.deletionRevision(for: refreshed))
        m.poll()
        try deliver(status(roster, pass: 9, revision: 32))
        XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10)])
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === refreshed.publication)
        XCTAssertEqual(roster.calls.withLock { $0 }, ["discover", "assistant-roster", "discover", "assistant-roster"])
    }

    /// What the starter says while something waits: nothing it checked about the others, only what the first one tells.
    private func waiting(_ known: Snapshot, restart: Bool, told: [Level]? = nil) throws -> Snapshot {
        var s = known
        s.displayActivity = nil
        s.extras = s.extras.map { .init(state: $0.state, ownedSupervisor: $0.ownedSupervisor, rows: $0.rows, revision: nil) }
        s.waitingActivity = told.flatMap { levels in
            AssistantDisplayActivity([
                "schema": 1, "main_generation": ActivityRoster.main, "revision": 31,
                "extras": levels.map { ["id": $0.id, "generation": $0.generation, "state": $0.state] }
            ] as Object)
        }
        XCTAssertEqual(s.waitingActivity == nil, told == nil)
        if restart {
            s.pending = .init(id: "restart", kind: "restart", phase: "handover", whenIdle: true, decision: "busy", targetOwned: true)
            s.view = "waiting_idle"
        } else {
            s.owner?.updates?.explicitlyIdle = nil
            s.owner?.updates?.active = OwnerUpdates.Intent.parse([
                "id": "update", "waiting_for": "free", "steps": [["kind": "cli", "state": "waiting"]]
            ] as Object)
            XCTAssertNotNil(s.owner?.updates?.active)
        }
        return s
    }

    func testTilesAgreeWithTheWindowWhileARestartOrAnUpdateWaits() async throws {
        let work = ("work", ActivityRoster.work), home = ("home", ActivityRoster.home)
        for restart in [true, false] {
            let roster = ActivityRoster(includeHome: true)
            func known(_ pass: Int, _ first: String, _ second: String) throws -> Snapshot {
                try status(roster, pass: pass, levels: [(work.0, work.1, first), (home.0, home.1, second)])
            }
            let m = try await open(roster, known(7, "free", "off"))
            let publication = try XCTUnwrap(m.assistantGridInput?.snapshot.publication)

            // Only what was known before: on or off, never "Not reachable".
            try poll(m, waiting(known(8, "free", "off"), restart: restart))
            XCTAssertEqual(try states(m), [busy, .on, .off])
            XCTAssertEqual(m.face.title, "Your assistants are on")
            XCTAssertEqual(m.assistantGridInput?.snapshot.summary(at: 11, m.l), "1 working")
            XCTAssertTrue(m.assistantGridInput?.snapshot.publication === publication)
            XCTAssertNil(m.newAssistantMenuAction)
            XCTAssertEqual(m.face.hint, restart ? "You can make changes after the restart" : "You can make changes after the update")

            // The first one tells what the others do.
            let one: [Level] = [(work.0, work.1, "working"), (home.0, home.1, "free")]
            try poll(m, waiting(known(9, "free", "free"), restart: restart, told: one))
            XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10), .extra(.free, observedAt: 10)])
            XCTAssertEqual(m.assistantGridInput?.snapshot.summary(at: 11, m.l), "2 working")
            if !restart { XCTAssertEqual(m.face.update?.line, "The update will finish when every assistant is free.") }
            let free: [Level] = [(work.0, work.1, "free"), (home.0, home.1, "free")]
            try poll(m, waiting(known(10, "free", "free"), restart: restart, told: free))
            if restart { XCTAssertEqual(m.face.line, "Briglia restarts when it is idle.") }
            else { XCTAssertEqual(m.face.update?.line, "The update will finish when Briglia is free.") }

            // Only the one that was asked and did not answer.
            let silent: [Level] = [(work.0, work.1, "unknown"), (home.0, home.1, "free")]
            try poll(m, waiting(known(11, "free", "free"), restart: restart, told: silent))
            XCTAssertEqual(try states(m), [busy, .unavailable, .extra(.free, observedAt: 10)])
            let grid = try XCTUnwrap(m.assistantGridInput?.snapshot)
            XCTAssertFalse(grid.rows.contains { grid.allows(.retry($0.id)) })

            // It is over: checked again as always.
            try poll(m, known(12, "free", "working"))
            XCTAssertEqual(try states(m), [busy, .extra(.free, observedAt: 10), .extra(.working, observedAt: 10)])
        }
    }

    /// Before an update is put in place, the first one stops telling. The starter's list is then older than its last word.
    func testTilesKeepTheLastWordWhenTheFirstAssistantFallsSilentDuringAWait() async throws {
        let work = ("work", ActivityRoster.work), home = ("home", ActivityRoster.home)
        for restart in [true, false] {
            let roster = ActivityRoster(includeHome: true)
            func during(_ pass: Int, _ runners: [String], told: [String]? = nil) throws -> Snapshot {
                var s = try waiting(status(roster, pass: pass, levels: [(work.0, work.1, "free"), (home.0, home.1, "free")]),
                                    restart: restart, told: told.map { [(work.0, work.1, $0[0]), (home.0, home.1, $0[1])] })
                s.extras = .init(state: .running, ownedSupervisor: true, rows: zip([work, home], runners).map {
                    .init(profile: $0.0, generation: $0.1, enabled: true, state: $1, canRetry: false)
                }, revision: nil)
                return s
            }
            let m = try await open(roster, status(roster, levels: [(work.0, work.1, "free"), (home.0, home.1, "free")]))
            try poll(m, during(8, ["waiting", "running"], told: ["free", "off"]))
            XCTAssertEqual(try states(m), [busy, .extra(.free, observedAt: 10), .extra(.off, observedAt: 10)])
            try poll(m, during(9, ["waiting", "running"]))
            XCTAssertEqual(try states(m), [busy, .on, .off], "not back to Starting and On")
            // One poll without an answer takes nothing back, even if the list has to be read again after it.
            var silent = try during(9, ["waiting", "running"])
            (silent.owner, silent.ownerIsOwnChild, silent.ownerParentedHere) = (nil, false, false)
            try poll(m, silent)
            try poll(m, during(9, ["waiting", "running"]))
            if m.windowWorkForTesting != nil { try await finishRead(m) }
            XCTAssertEqual(try states(m), [busy, .on, .off])
            // An answer that says nothing about one of them leaves its last word.
            try poll(m, during(10, ["waiting", "running"], told: ["failed", "unknown"]))
            try poll(m, during(11, ["waiting", "running"]))
            XCTAssertEqual(try states(m), [busy, .failed, .off])
            // What the starter alone knows still counts.
            try poll(m, during(12, ["elsewhere", "starting"]))
            XCTAssertEqual(try states(m), [busy, .terminal, .starting])
            // The next wait begins without it.
            try poll(m, status(roster, pass: 13, levels: [(work.0, work.1, "free"), (home.0, home.1, "free")]))
            try poll(m, during(14, ["running", "running"]))
            XCTAssertEqual(try states(m), [busy, .on, .on])
        }
    }

    /// At an update the first one restarts, and an answer is missing for a moment. The list stays, with nothing to press.
    func testTheListStaysWhileAnAnswerIsMissingDuringAWait() async throws {
        let levels: [Level] = [("work", ActivityRoster.work, "free"), ("home", ActivityRoster.home, "off")]
        for restart in [true, false] {
            clock.withLock { $0.now = 11 }
            let roster = ActivityRoster(includeHome: true)
            func answer(_ pass: Int) throws -> Snapshot { try waiting(status(roster, pass: pass, levels: levels), restart: restart, told: levels) }
            func silent(_ pass: Int) throws -> Snapshot {
                var s = try answer(pass)
                (s.owner, s.ownerIsOwnChild, s.ownerParentedHere, s.waitingActivity) = (nil, false, false, nil)
                s.adoption?.cliVersion = nil
                return s
            }
            let known: [State] = [busy, .extra(.free, observedAt: 10), .extra(.off, observedAt: 10)]
            let m = try await open(roster, status(roster, levels: levels))
            try poll(m, answer(8))
            XCTAssertEqual(try states(m), known)
            for pass in 9...10 {
                try poll(m, silent(pass))
                XCTAssertEqual(try states(m), [.on, .on, .off])
                let list = try XCTUnwrap(m.assistantGridInput?.snapshot)
                XCTAssertEqual(list.rows.map(\.name), ["Bree", "Work", "Home"])
                XCTAssertFalse(list.canCreate || list.canManagePhones)
                XCTAssertFalse(list.rows.contains { $0.canChooseProvider || $0.canOpenSettings || $0.canRetry })
            }
            // The next answer has the list read again. Until that is done, it doesn't go away either.
            try poll(m, answer(11))
            XCTAssertEqual(try states(m), [.on, .on, .off])
            try await finishRead(m)
            XCTAssertEqual(try states(m), known)
            // It isn't kept for ever, nor once Off was chosen.
            try poll(m, silent(12))
            XCTAssertNotNil(m.assistantGridInput)
            var off = try silent(13)
            off.desired = "stopped"
            try poll(m, off)
            XCTAssertNil(m.assistantGridInput)
            try poll(m, silent(14))
            XCTAssertNotNil(m.assistantGridInput)
            clock.withLock { $0.now = 11 + Double(WindowModel.waitBound) }
            try poll(m, silent(15))
            XCTAssertNil(m.assistantGridInput)
        }
    }

    /// The first one is started again beside the others, and nothing clear is known about their runner. However long
    /// that takes, the list stays, with nothing to press.
    func testTheListStaysWhileTheFirstOneIsStartedBesideTheOthers() async throws {
        let roster = ActivityRoster(includeHome: true)
        let levels: [Level] = [("work", ActivityRoster.work, "free"), ("home", ActivityRoster.home, "off")]
        let rows: [Snapshot.Extras.Row] = [
            .init(profile: "work", generation: ActivityRoster.work, enabled: true, state: "running", canRetry: false),
            .init(profile: "home", generation: ActivityRoster.home, enabled: false, state: "disabled", canRetry: false)
        ]
        func trying(_ pass: Int, known: Bool = true, version: String? = "1.0") throws -> Snapshot {
            var s = try down(roster, pass: pass)
            s.desired = "running"
            s.view = "not_known"
            s.stored?.supervisor = true
            s.adoption?.cliVersion = version
            s.startTries = pass - 7
            s.extras = .init(state: known ? .checking : .unavailable, ownedSupervisor: known, rows: known ? rows : [], revision: nil)
            return s
        }
        func check(_ m: AppModel, _ expect: [State], line: UInt = #line) throws {
            XCTAssertEqual(try states(m), expect, line: line)
            XCTAssertEqual(m.face.title, "Starting…", line: line)
            let list = try XCTUnwrap(m.assistantGridInput?.snapshot)
            XCTAssertEqual(list.rows.map(\.name), ["Bree", "Work", "Home"], line: line)
            XCTAssertFalse(list.canCreate || list.canManagePhones, line: line)
            XCTAssertFalse(list.rows.contains { $0.canChooseProvider || $0.canOpenSettings || $0.canRetry }, line: line)
        }
        let m = try await open(roster, status(roster, levels: levels))
        for pass in 8...11 {
            clock.withLock { $0.now = Double(40 * pass) }
            try poll(m, trying(pass))
            try check(m, [.starting, .on, .off])
        }
        // The list may have to be read again meanwhile.
        try poll(m, trying(12, version: nil))
        try check(m, [.starting, .on, .off])
        if m.windowWorkForTesting != nil { try await finishRead(m) }
        try check(m, [.starting, .on, .off])
        // Nothing at all could be read about the others: they are still there.
        for pass in 13...14 {
            try poll(m, trying(pass, known: false, version: nil))
            try check(m, [.starting, .checking, .checking])
        }
        // It could not start: its tile says so like the window, and the others are still there.
        for (pass, view, detail) in [(15, "needs_repair", "start_failed"), (16, "needs_attention", "exit")] {
            var ended = try trying(pass)
            (ended.view, ended.viewDetail, ended.startTries) = (view, detail, nil)
            try poll(m, ended)
            XCTAssertEqual(try states(m), [.failed, .on, .off], view)
            XCTAssertEqual(m.face.row, "2", view)
            XCTAssertEqual(m.face.banner?.action, .retry, view)
        }
        // First answers while the list is still being read again.
        clock.withLock { $0.now = 11 }
        try poll(m, status(roster, pass: 17, levels: levels))
        XCTAssertNotNil(m.assistantGridInput)
        if m.windowWorkForTesting != nil { try await finishRead(m) }
        XCTAssertEqual(try states(m), [busy, .extra(.free, observedAt: 10), .extra(.off, observedAt: 10)])
        // Somebody else's runner ends it, as always.
        var foreign = try trying(18)
        foreign.view = "supervised"
        foreign.startTries = nil
        foreign.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil)
        try poll(m, foreign)
        XCTAssertNil(m.assistantGridInput)
    }

    func testTheFirstTileSaysThatItIsOnWhileTheOthersCannotBeChecked() async throws {
        let roster = ActivityRoster()
        let m = try await open(roster, status(roster))
        var s = try status(roster, pass: 8)
        s.displayActivity = nil
        s.owner?.supervisor = nil
        s.owner?.runner = .init(api: 1, mainGeneration: nil, hasExtras: nil)
        s.extras = .init(state: .unavailable, ownedSupervisor: false, rows: [], revision: nil)
        try poll(m, s)
        XCTAssertEqual(m.face.title, "Can't check the other assistants")
        XCTAssertEqual(m.face.line, "Briglia is on.")
        XCTAssertEqual(try states(m), [busy, .unavailable])
    }

    func testWaitingTilesSayWhatWasLastKnownOfEachOne() async throws {
        let roster = ActivityRoster()
        let m = try await open(roster, status(roster, working: false))
        let expect: [(String, State, String, String)] = [
            ("running", .on, "On", "Acceso"), ("starting", .starting, "Starting…", "Avvio…"), ("waiting", .starting, "Starting…", "Avvio…"),
            ("elsewhere", .terminal, "In Terminal", "Nel Terminale"), ("parked", .failed, "Didn't start", "Non si è avviato"),
            ("stopping", .stopping, "Turning off…", "Spegnimento…"), ("disabled", .off, "Off", "Spento")
        ]
        for (index, (word, state, en, it)) in expect.enumerated() {
            var s = try waiting(status(roster, pass: 8 + index, working: false), restart: true)
            s.extras = .init(state: .running, ownedSupervisor: true, rows: [
                .init(profile: "work", generation: ActivityRoster.work, enabled: word != "disabled", state: word, canRetry: false)
            ], revision: nil)
            try poll(m, s)
            XCTAssertEqual(try states(m).last, state, word)
            XCTAssertEqual(state.label(L(.en)), en)
            XCTAssertEqual(state.label(L(.it)), it)
        }
        // The first one didn't say either: it is on, that much is known.
        var s = try waiting(status(roster, pass: 20, working: false), restart: true)
        s.owner?.activity = nil
        try poll(m, s)
        XCTAssertEqual(try states(m), [.on, .on])
        XCTAssertEqual(m.assistantGridInput?.snapshot.summary(at: 11, m.l), "All on")
    }

    func testOneAssistantReadsTheSameWhileARestartOrAnUpdateWaits() throws {
        for restart in [true, false] {
            var s = try status(ActivityRoster())
            s.extras = nil
            s.owner?.runner = nil
            s.owner?.supervisor = false
            s.owner?.taskActive = true
            s = try waiting(s, restart: restart)
            var input = WindowInput(snapshot: s)
            input.monotonicNow = 11
            let face = WindowModel.face(input, lang: .en)
            XCTAssertEqual(face.row, "5")
            XCTAssertEqual(face.lineAction?.action, restart ? .cancel(id: "restart") : nil)
            if restart { XCTAssertEqual(face.line, "Restarts when it is idle.") }
            XCTAssertEqual(face.hint, restart ? "You can make changes after the restart" : "You can make changes after the update")
            XCTAssertFalse(s.othersMayWork)
        }
    }

    func testOffAsksFirstWhenOnlyAnotherAssistantWorks() async throws {
        let roster = ActivityRoster()
        var s = try status(roster, working: false)
        s.owner?.taskActive = false
        let m = try await open(roster, s)
        XCTAssertEqual(m.face.row, "5")
        XCTAssertEqual(m.face.title, "Your assistants are on")
        XCTAssertEqual(m.face.press, .askBusy(instance: instance))
        for (lang, title, text) in [
            (Lang.en, "Work is in the middle of a task.", "Turn all assistants off anyway? Work in progress stops."),
            (.it, "Work sta svolgendo un lavoro.", "Spegnere comunque tutti gli assistenti? Il lavoro in corso si interrompe.")
        ] as [(Lang, String, String)] {
            m.lang = lang
            m.perform(m.face.press)
            XCTAssertEqual(m.question?.title, title)
            XCTAssertEqual(m.question?.text, text)
            XCTAssertNotNil(m.question?.character)
            XCTAssertEqual(m.question?.character, m.assistantGridInput?.snapshot.rows[1].character)
            XCTAssertEqual(m.question?.action, .stop(instance: instance, confirmed: true))
            m.answer(nil)
        }
        s = try status(roster, pass: 8, working: false, levels: [("work", ActivityRoster.work, "free")])
        s.owner?.taskActive = false
        try poll(m, s)
        XCTAssertEqual(m.face.press, .stop(instance: instance, confirmed: false))
    }

    func testAnotherAssistantThatIsStartingSaysSo() async throws {
        let roster = ActivityRoster()
        let m = try await open(roster, status(roster))
        for (offset, level) in ["off", "unknown"].enumerated() {
            var s = try status(roster, pass: 8 + offset, levels: [("work", ActivityRoster.work, level)])
            s.extras = .init(state: .running, ownedSupervisor: true, rows: [
                .init(profile: "work", generation: ActivityRoster.work, enabled: true, state: "starting", canRetry: false)
            ], revision: String(repeating: "b", count: 32))
            try poll(m, s)
            XCTAssertEqual(try states(m), [busy, .starting])
        }
    }

    func testAssistantsInTerminalSaySo() async throws {
        let roster = ActivityRoster(includeHome: true)
        let levels: [Level] = [("work", ActivityRoster.work, "working"), ("home", ActivityRoster.home, "free")]
        var s = try status(roster, levels: levels)
        let known = try XCTUnwrap(s.extras)
        func open(_ rows: [Snapshot.Extras.Row]) -> [Snapshot.Extras.Row] {
            rows.map { $0.profile != "work" ? $0 : .init(profile: $0.profile, generation: $0.generation, enabled: $0.enabled,
                                                         state: "elsewhere", canRetry: false) }
        }
        s.extras = .init(state: known.state, ownedSupervisor: true, rows: open(known.rows), revision: known.revision)
        let m = try await self.open(roster, s)
        XCTAssertEqual(try states(m), [busy, .terminal, .extra(.free, observedAt: 10)])
        XCTAssertEqual(State.terminal.label(L(.en)), "In Terminal")
        XCTAssertEqual(State.terminal.label(L(.it)), "Nel Terminale")
        // Its own window goes on, so it is not part of what Off would interrupt.
        s.owner?.taskActive = false
        s.pass = 8
        s.begun = 8
        try poll(m, s)
        XCTAssertEqual(m.face.press, .stop(instance: instance, confirmed: false))
        var off = try down(roster, pass: 9)
        off.extras = .init(state: .down, ownedSupervisor: false, rows: open(try XCTUnwrap(off.extras?.rows)), revision: nil)
        try poll(m, off)
        XCTAssertEqual(try states(m), [.groupOff(observedAt: 10), .terminal, .groupOff(observedAt: 10)])
        XCTAssertEqual(m.assistantGridInput?.snapshot.summary(at: 11, m.l), "1 in Terminal")
        XCTAssertEqual(m.face.line, "Work is still open in its own Terminal window.")

        // Stop using the app closes the list. Its record keeps the names, also when the app is opened again in between.
        let folder = m.supportFolder
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        m.settings(.stopUsingApp)
        m.answer(.stopUsingApp)
        XCTAssertNil(m.assistantGridInput)
        XCTAssertEqual(JSONFile.read(LeaveRecord.self, at: m.leaveFile).value?.names["work"], "Work")
        for pass in 10...11 {
            off.pass = pass
            off.begun = pass
            off.extras?.lookedAt = 11
            try poll(m, off)
        }
        XCTAssertEqual(m.leave?.open, ["Work"])
    }

    func testTheOthersAreLookedAtOnlyWhileTheWindowIsSeen() async throws {
        let roster = ActivityRoster(includeHome: true)
        let off = try down(roster)
        let m = try await open(roster, off)
        looks = 0
        func pass(at time: Double) throws -> Int {
            clock.withLock { $0.now = time }
            try poll(m, off)
            return looks
        }
        m.becameActive()
        XCTAssertEqual(try pass(at: 20), 1, "at once when it comes to the front")
        XCTAssertEqual(try pass(at: 49), 1)
        XCTAssertEqual(try pass(at: 50), 2)
        m.menuOpened()
        XCTAssertEqual(looks, 2, "the window shows it already")

        m.mainWindow(visible: false)
        XCTAssertEqual(try pass(at: 500), 2, "nobody sees it")
        m.menuOpened()
        m.menuOpened()
        XCTAssertEqual(looks, 3)
        XCTAssertEqual(try pass(at: 900), 3)

        m.mainWindow(visible: true)
        XCTAssertEqual(try pass(at: 901), 4, "at once when it opens")
    }

    func testWindowActivityOffAndUnknownAreIndividualAndNeverRetry() async throws {
        let roster = ActivityRoster(includeHome: true)
        let s = try status(roster, levels: [("work", ActivityRoster.work, "off"), ("home", ActivityRoster.home, "unknown")])
        let m = try await open(roster, s)
        let grid = try XCTUnwrap(m.assistantGridInput).snapshot
        XCTAssertEqual(grid.rows.map(\.state), [busy, .extra(.off, observedAt: 10), .unavailable])
        XCTAssertTrue(grid.rows[1].state.displaysOff)
        XCTAssertFalse(grid.allows(.retry(grid.rows[1].id)))
        XCTAssertEqual(grid.rows[1].state.current(at: 25.001), .unavailable)
        XCTAssertEqual(m.face.press, .askBusy(instance: instance))
        let changes: [(inout Snapshot) -> Void] = [
            { $0.ownerParentedHere = false }, { $0.owner?.mode = "partial" }, { $0.begun = 8 },
            { $0.owner?.updates?.managed = false },
            {
                $0.pending = .init(id: "stop", kind: "stop", phase: "handover", targetOwned: true)
                $0.view = "waiting_idle"
            }
        ]
        for (index, change) in changes.enumerated() {
            var invalid = s
            change(&invalid)
            m.take(invalid)
            XCTAssertEqual(try states(m), index < 4 ? [.unavailable, .unavailable, .unavailable] : [.stopping, .off, .stopping])
            XCTAssertTrue(m.assistantGridInput?.snapshot.publication === grid.publication)
        }
    }

    func testWindowActivityQuestionRouteVisibilityAdoptionAndShutdown() async throws {
        let roster = ActivityRoster()
        let s = try status(roster)
        let m = try await open(roster, s)
        let original = try XCTUnwrap(m.assistantGridInput).snapshot
        m.question = Questions.firstStart(m.l)
        XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        m.question = nil
        m.routeSession = RouteSession(target: s.adoption, attempt: 0, read: 1, changes: 0)
        XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        m.routeSession = nil
        XCTAssertEqual(try states(m), [busy, .extra(.working, observedAt: 10)])
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === original.publication)
        m.mainWindow(visible: false)
        XCTAssertNil(m.assistantGridInput)
        m.mainWindow(visible: true)
        XCTAssertEqual(try states(m), [.checking, .checking])
        try await finishRead(m)
        XCTAssertFalse(m.assistantGridInput?.snapshot.publication === original.publication)
        m.background = .unknown
        XCTAssertNil(m.assistantGridInput)
        m.background = .enabled
        m.take(s)
        try await finishRead(m)
        let before = try XCTUnwrap(m.assistantGridInput).snapshot
        var changed = s
        changed.adoption?.permissionsPassed = "less"
        m.take(changed)
        XCTAssertNil(m.assistantGridInput)
        try await finishRead(m)
        XCTAssertFalse(m.assistantGridInput?.snapshot.publication === before.publication)
        changed.shuttingDown = true
        m.take(changed)
        XCTAssertNil(m.assistantGridInput)
        m.prepareToQuit()
        m.take(s)
        XCTAssertNil(m.assistantGridInput)
        XCTAssertNil(m.windowWorkForTesting)
    }

    // MARK: Off and On with several assistants, step by step

    /// The window as it is drawn: every tile, the words above them, the title.
    private func drawn(_ m: AppModel) -> String {
        let view = MainWindowView(face: m.face, lang: m.lang, question: m.question, model: m, assistants: m.assistantGridInput)
        let now = clock.withLock { $0.now }
        guard let tiles = view.tiles else { return "one assistant | " + m.face.title }
        let words = tiles.input.snapshot.rows.map { tiles.shown($0, at: now).label(m.l) }.joined(separator: ", ")
        return [words, tiles.summary(at: now), m.face.title].joined(separator: " | ")
    }

    /// The same before and after the list was read again, if this step has it read.
    private func expect(_ m: AppModel, _ text: String, line: UInt = #line) async throws {
        XCTAssertEqual(drawn(m), text, line: line)
        XCTAssertNil(m.question, line: line)
        let list = m.assistantGridInput?.snapshot
        XCTAssertFalse(list?.canCreate == true || list?.canManagePhones == true, line: line)
        XCTAssertFalse(list?.rows.contains { $0.canChooseProvider || $0.canOpenSettings } == true, line: line)
        guard m.windowWorkForTesting != nil else { return }
        try await finishRead(m)
        XCTAssertEqual(drawn(m), text, "after the list was read again", line: line)
    }

    private func start() {
        clock.withLock { $0.now = 11 }
        lastPass = 6
        power = []
        powerReply = nil
    }

    /// The next status, `seconds` after the last one.
    private func step(_ m: AppModel, _ sample: Snapshot, after seconds: Double = 1) throws {
        var s = sample
        let now = clock.withLock { $0.now += seconds; return $0.now }
        s.ownerObservedAt = now
        try poll(m, s)
    }

    /// The starter took the press. Its status is still the one from before.
    private func answerPower(_ m: AppModel, _ code: String = "recorded") throws {
        let reply = try XCTUnwrap(powerReply)
        powerReply = nil
        reply(HostReply(code: code, snapshot: m.snapshot))
    }

    private func extras(_ state: Snapshot.Extras.State, _ words: [String] = [], owned: Bool = false) -> Snapshot.Extras {
        let ids = [("work", ActivityRoster.work), ("home", ActivityRoster.home)]
        return .init(state: state, ownedSupervisor: owned, rows: zip(ids, words).map {
            .init(profile: $0.0, generation: $0.1, enabled: $1 != "disabled", state: $1, canRetry: $1 == "parked")
        }, revision: state == .running ? String(repeating: "b", count: 32) : nil)
    }

    /// Briglia is on. `levels`: what the first assistant says of Work and Home; nil: nothing yet. `runner`: what their runner says.
    private func up(_ roster: ActivityRoster, _ levels: [String]?, runner: [String]? = nil) throws -> Snapshot {
        let ids = [("work", ActivityRoster.work), ("home", ActivityRoster.home)]
        let told: [Level] = zip(ids, levels ?? ["free", "free"]).map { ($0.0, $0.1, $1) }
        lastPass += 1
        var s = try status(roster, pass: lastPass, revision: levels == nil ? nil : roster.revision.withLock { $0 },
                           working: false, levels: told)
        s.owner?.taskActive = false
        s.adoption?.permissionsPassed = "partial"
        if let runner { s.extras = extras(.running, runner, owned: true) }
        return s
    }

    /// The statuses of one Off and one On, as measured on a Mac with two assistants.
    private enum Step {
        case offTaken, offBegun, firstEnding, firstEnded, othersEnding, off
        case onTaken, firstStarting, firstReady, othersUnread, othersStarting
    }

    /// `home`: what the runner says of Home before and after.
    private func sample(_ step: Step, _ roster: ActivityRoster, home: String = "running") throws -> Snapshot {
        let rests = home == "disabled"
        if [.offTaken, .offBegun].contains(step) {
            var s = try up(roster, nil, runner: ["running", home])
            s.pending = .init(id: "off", kind: "stop", phase: "sent", targetOwned: true)
            s.view = "turning_off"
            guard step == .offBegun else { return s }
            s.desired = "stopped"
            s.owner?.admissionOpen = false
            return s
        }
        if [.firstReady, .othersUnread].contains(step) {
            var s = try up(roster, nil)
            s.owner?.supervisor = false
            s.extras = extras(step == .firstReady ? .checking : .unavailable)
            return s
        }
        if step == .othersStarting { return try up(roster, nil, runner: ["starting", rests ? home : "starting"]) }
        lastPass += 1
        var s = try down(roster, pass: lastPass, rows: extras(.down, ["stopped", rests ? home : "stopped"]).rows)
        s.adoption?.permissionsPassed = "partial"
        switch step {
        case .firstEnding:
            s.pending = .init(id: "off", kind: "stop", phase: "sent", targetOwned: true)
            (s.view, s.launch, s.leaseHeld) = ("turning_off", .init(phase: "running"), true)
            s.adoption?.cliVersion = nil
            (s.stored, s.extras) = (nil, extras(.stopping, owned: true))
        case .firstEnded:
            s.view = "one_moment"
            s.adoption?.cliVersion = nil
            (s.stored, s.extras) = (nil, extras(.checking))
        case .othersEnding:
            (s.view, s.extras) = ("turning_off", extras(.stopping))
        case .onTaken:
            s.pending = .init(id: "on", kind: "start", phase: "sent")
            s.view = "starting"
        case .firstStarting:
            s.pending = .init(id: "on", kind: "start", phase: "sent")
            (s.desired, s.view, s.launch, s.leaseHeld) = ("running", "starting", .init(phase: "running"), true)
            s.adoption?.cliVersion = nil
            (s.stored, s.extras) = (nil, extras(.checking))
        default: break
        }
        return s
    }

    private let turningOff = "Turning off…, Turning off…, Turning off… | Turning off… | Turning off…"
    private let allOff = "Off, Off, Off | All off | All assistants are off"
    private let starting = "Starting…, Starting…, Starting… | Starting… | Starting…"
    private let allReady = "Ready, Ready, Ready | 3 ready | Your assistants are on"

    private func turnOff(_ m: AppModel, _ roster: ActivityRoster, line: UInt = #line) async throws {
        for step in [Step.offTaken, .offBegun, .firstEnding, .firstEnded, .othersEnding] {
            try self.step(m, sample(step, roster))
            try await expect(m, turningOff, line: line)
        }
        try step(m, sample(.off, roster))
        try await expect(m, allOff, line: line)
    }

    func testOffAndOnGoOneWayOnEveryTile() async throws {
        for (rests, pressed) in [(false, true), (false, false), (true, true), (true, false)] {
            start()
            let roster = ActivityRoster(includeHome: true)
            let home = rests ? "disabled" : "running"
            func look(_ m: AppModel, _ first: String, _ work: String, home word: String? = nil, _ rest: String, line: UInt = #line) async throws {
                try await expect(m, "\(first), \(work), \(rests ? "Off" : word ?? work) | \(rest)", line: line)
                XCTAssertEqual(m.face.banner?.action, .giveAccess, "the message about the folders stays", line: line)
            }
            let ready = "\(rests ? 2 : 3) ready | Your assistants are on"
            let m = try await open(roster, up(roster, ["free", rests ? "off" : "free"]))
            try await look(m, "Ready", "Ready", ready)
            if pressed {
                XCTAssertEqual(m.face.press, .stop(instance: instance, confirmed: false))
                m.perform(m.face.press)
                try await look(m, "Turning off…", "Turning off…", "Turning off… | Turning off…")
                try answerPower(m)
                try await look(m, "Turning off…", "Turning off…", "Turning off… | Turning off…")
            }
            for step in [Step.offTaken, .offBegun, .firstEnding, .firstEnded, .othersEnding] {
                try self.step(m, sample(step, roster, home: home))
                try await look(m, "Turning off…", "Turning off…", "Turning off… | Turning off…")
                XCTAssertEqual(m.face.press, .none, "\(step)")
                XCTAssertEqual(m.face.line, "", "\(step)")
            }
            try step(m, sample(.off, roster, home: home))
            try await look(m, "Off", "Off", "All off | All assistants are off")

            XCTAssertEqual(m.face.press, .start)
            if pressed {
                m.perform(.start)
                try await look(m, "Starting…", "Starting…", "Starting… | Starting…")
                try answerPower(m)
                try await look(m, "Starting…", "Starting…", "Starting… | Starting…")
            }
            for step in [Step.onTaken, .firstStarting] {
                try self.step(m, sample(step, roster, home: home))
                try await look(m, "Starting…", "Starting…", "Starting… | Starting…")
            }
            for step in [Step.firstReady, .othersUnread] {
                try self.step(m, sample(step, roster, home: home))
                try await look(m, "Ready", "Starting…", "1 ready | Starting…")
                // A tile says so. A line above them would only push them down for a moment.
                let view = MainWindowView(face: m.face, lang: m.lang, question: m.question, model: m, assistants: m.assistantGridInput)
                XCTAssertEqual(view.tiles?.isSaid(at: clock.withLock { $0.now }), true)
            }
            try step(m, sample(.othersStarting, roster, home: home))
            try await look(m, "Ready", "Starting…", "1 ready | Your assistants are on")
            // Each one says so itself. The runner is asked only every ten seconds.
            try step(m, up(roster, ["free", "off"], runner: ["running", rests ? home : "starting"]), after: 10)
            try await look(m, "Ready", "Ready", home: "Starting…", "2 ready | Your assistants are on")
            for seconds in [1.0, 40] {
                try step(m, up(roster, ["free", rests ? "off" : "free"], runner: ["running", home]), after: seconds)
                try await look(m, "Ready", "Ready", ready)
            }
            XCTAssertEqual(power, pressed ? [.stop(instance: instance, confirmed: false), .start] : [])
        }
    }

    /// "Didn't start" stays during Off, isn't there any more at the next On, and shows at once when it happens again.
    func testAnAssistantThatDidNotStartIsStartedAgainWithTheNextOn() async throws {
        start()
        let roster = ActivityRoster(includeHome: true)
        let m = try await open(roster, up(roster, ["free", "failed"]))
        let failed = "Ready, Ready, Didn't start | 2 ready | Your assistants are on"
        for again in [true, false] {
            try await expect(m, failed)
            let going = "Turning off…, Turning off…, Didn't start | Turning off… | Turning off…"
            m.perform(m.face.press)
            try await expect(m, going)
            try answerPower(m)
            for step in [Step.offTaken, .offBegun, .firstEnding, .firstEnded, .othersEnding] {
                try self.step(m, sample(step, roster, home: "parked"))
                try await expect(m, going)
            }
            try step(m, sample(.off, roster))
            try await expect(m, allOff)
            m.perform(.start)
            try await expect(m, starting)
            try answerPower(m)
            for step in [Step.onTaken, .firstStarting] {
                try self.step(m, sample(step, roster))
                try await expect(m, starting)
            }
            for step in [Step.firstReady, .othersStarting] {
                try self.step(m, sample(step, roster))
                try await expect(m, "Ready, Starting…, Starting… | 1 ready | " + (step == .firstReady ? "Starting…" : "Your assistants are on"))
            }
            guard again else { break }
            // The runner gave up on it, before anyone could say more.
            try step(m, up(roster, nil, runner: ["starting", "parked"]))
            try await expect(m, "Ready, Starting…, Didn't start | 1 ready | Your assistants are on")
            try step(m, up(roster, ["free", "failed"]))
        }
        try step(m, up(roster, ["free", "free"]))
        try await expect(m, allReady)
    }

    /// Bringing the window to the front has the list read. Off writes into the record that the read relies on, so it ends
    /// without a list. The tiles stay all the same, also when a read ends like that during On.
    func testTheTilesStayWhenAReadOfTheListEndsDuringOffAndOn() async throws {
        start()
        let roster = ActivityRoster(includeHome: true)
        let m = try await open(roster, up(roster, ["free", "free"]))
        try await expect(m, allReady)
        func press(_ text: String, line: UInt = #line) async throws {
            roster.asked.withLock { $0 = false }
            roster.slow.withLock { $0 = true }
            m.becameActive()
            let read = try XCTUnwrap(m.windowWorkForTesting, line: line)
            for _ in 0..<6000 where !roster.asked.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(roster.asked.withLock { $0 }, "the list is being read", line: line)
            m.perform(m.face.press)
            XCTAssertEqual(drawn(m), text, line: line)
            roster.rewritten.withLock { $0 = true }
            roster.slow.withLock { $0 = false }
            // The read ends beside the window, which can be drawn before it hears of it.
            for _ in 0..<20 {
                usleep(10_000)
                XCTAssertEqual(drawn(m), text, "while the read ends", line: line)
            }
            await read.value
            XCTAssertEqual(drawn(m), text, "after the read has ended", line: line)
            XCTAssertNotNil(m.windowWorkForTesting, "it is read again at once", line: line)
            try await expect(m, text, line: line)
            try answerPower(m)
            try await expect(m, text, line: line)
        }
        try await press(turningOff)
        try await turnOff(m, roster)
        try await press(starting)
        for step in [Step.onTaken, .firstStarting] {
            try self.step(m, sample(step, roster))
            try await expect(m, starting)
        }
        try step(m, sample(.firstReady, roster))
        try await expect(m, "Ready, Starting…, Starting… | 1 ready | Starting…")
        try step(m, up(roster, ["free", "free"]))
        try await expect(m, allReady)
        XCTAssertEqual(power, [.stop(instance: instance, confirmed: false), .start])
    }

    /// The CLI can be too busy to answer during Off and On. Every read fails then, and the tiles still stay.
    func testTheTilesStayWhenTheListCannotBeReadDuringOffAndOn() async throws {
        start()
        let roster = ActivityRoster(includeHome: true)
        let m = try await open(roster, up(roster, ["free", "free"]))
        roster.silent.withLock { $0 = true }
        m.perform(m.face.press)
        try answerPower(m)
        try await turnOff(m, roster)
        XCTAssertNil(m.windowWorkForTesting)
        try step(m, sample(.off, roster))
        try await expect(m, allOff)
        m.perform(.start)
        try await expect(m, starting)
        try answerPower(m)
        for step in [Step.onTaken, .firstStarting] {
            try self.step(m, sample(step, roster))
            try await expect(m, starting)
        }
        try step(m, sample(.firstReady, roster))
        try await expect(m, "Ready, Starting…, Starting… | 1 ready | Starting…")
        try step(m, up(roster, ["free", "free"]))
        try await expect(m, allReady)
        // Until it is read once more, each one still has its own word.
        try step(m, up(roster, ["free", "working"]), after: 29)
        XCTAssertNil(m.windowWorkForTesting)
        try await expect(m, "Ready, Ready, Working | 1 working | Your assistants are on")
        roster.silent.withLock { $0 = false }
        try step(m, up(roster, ["free", "free"]), after: 2)
        XCTAssertNotNil(m.windowWorkForTesting)
        try await expect(m, allReady)
    }

    /// One status can be missing or say nothing, from the press on.
    func testTheTilesStayWhenAStatusIsMissingDuringOffAndOn() async throws {
        let missing: [(Snapshot) -> Snapshot?] = [
            { _ in nil },
            // Something was recorded right after the starter had looked, before it knew the others' runner.
            { var s = $0; if s.owner?.supervisor != true { s.extras = nil }; return s },
            // Its own record could not be read.
            {
                var s = $0
                (s.adoption, s.observed, s.extras, s.owner, s.recordsReadable, s.view) = (nil, false, nil, nil, false, "not_known")
                (s.ownerIsOwnChild, s.pending, s.desired) = (false, nil, nil)
                return s
            }
        ]
        for (index, change) in missing.enumerated() {
            start()
            let roster = ActivityRoster(includeHome: true)
            let m = try await open(roster, up(roster, ["free", "free"]))
            func miss(_ sample: Snapshot, _ text: String, line: UInt = #line) throws {
                m.poll()
                let finish = try XCTUnwrap(receive, line: line)
                receive = nil
                var s = change(sample)
                s?.ownerObservedAt = clock.withLock { $0.now }
                finish(HostReply(code: "ok", snapshot: s))
                // A record that can't be read is said in the title at once.
                let shown = index == 2 ? drawn(m).components(separatedBy: " | ").dropLast() : drawn(m).components(separatedBy: " | ")[...]
                XCTAssertEqual(shown.joined(separator: " | "), text.components(separatedBy: " | ").prefix(shown.count).joined(separator: " | "),
                               "\(index)", line: line)
                let list = m.assistantGridInput?.snapshot
                XCTAssertFalse(list?.rows.contains { $0.canChooseProvider || $0.canOpenSettings || $0.canRetry } == true, line: line)
            }
            m.perform(m.face.press)
            // Nothing newer than the press has come yet.
            if index == 0 { try miss(up(roster, ["free", "free"]), turningOff) }
            try answerPower(m)
            for step in [Step.offTaken, .offBegun, .firstEnding, .firstEnded, .othersEnding] {
                try self.step(m, sample(step, roster))
                try await expect(m, turningOff)
                try miss(sample(step, roster), turningOff)
            }
            try step(m, sample(.off, roster))
            try await expect(m, allOff)
            m.perform(.start)
            try answerPower(m)
            for step in [Step.onTaken, .firstStarting] {
                try self.step(m, sample(step, roster))
                try await expect(m, starting)
                try miss(sample(step, roster), starting)
            }
            try step(m, sample(.firstReady, roster))
            try await expect(m, "Ready, Starting…, Starting… | 1 ready | Starting…")
            try step(m, up(roster, ["free", "free"]))
            try await expect(m, allReady)
            // Everyone is on. "Starting…" isn't said again, and the tiles still stay.
            guard index == 0 else { continue }
            try miss(up(roster, ["free", "free"]), "Checking…, Checking…, Checking… | Checking… | Checking…")
            try step(m, up(roster, ["free", "free"]))
            try await expect(m, allReady)
        }
    }

    /// The tiles are kept for the same Briglia and for those who are still there, not for anything else.
    func testWhatEndsTheKeptTilesDuringOn() async throws {
        let ends: [(String, (inout Snapshot) -> Void)] = [
            ("another installation", { $0.adoption?.dataRoot = "/synthetic/other" }),
            ("someone else runs them", {
                ($0.view, $0.pending) = ("supervised", nil)
                $0.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil)
            }),
            ("someone else runs the first one", { ($0.view, $0.pending) = ("another_owner", nil) }),
            ("the app isn't set up for it any more", { ($0.adoption, $0.adoptionAbsent, $0.extras) = (nil, true, nil) })
        ]
        for (name, change) in ends {
            start()
            let roster = ActivityRoster(includeHome: true)
            let m = try await open(roster, sample(.off, roster))
            m.perform(.start)
            try answerPower(m)
            try step(m, sample(.firstStarting, roster))
            try await expect(m, starting)
            var s = try sample(.firstStarting, roster)
            change(&s)
            try step(m, s)
            XCTAssertNil(m.assistantGridInput, name)
        }
        // One of them was deleted meanwhile: only its own tile goes.
        start()
        let roster = ActivityRoster(includeHome: true)
        let m = try await open(roster, sample(.off, roster))
        roster.silent.withLock { $0 = true }
        m.perform(.start)
        try answerPower(m)
        try step(m, sample(.firstStarting, roster))
        try await expect(m, starting)
        var s = try up(roster, ["free"])
        s.extras = extras(.running, ["running"], owned: true)
        try step(m, s)
        try await expect(m, "Ready, Ready | 2 ready | Your assistants are on")
    }

    /// The first word about the others can already be their last one. It counts while the list is read again, but only
    /// the new list has something to press.
    func testAfterOnEachOneHasItsOwnWordWhileTheListIsReadAgain() async throws {
        for (word, runner, text) in [("free", "running", "Ready, Ready, Ready | 3 ready | Your assistants are on"),
                                     ("failed", "parked", "Ready, Ready, Didn't start | 2 ready | Your assistants are on")] {
            start()
            let roster = ActivityRoster(includeHome: true)
            let m = try await open(roster, sample(.off, roster))
            m.perform(.start)
            try answerPower(m)
            for step in [Step.onTaken, .firstStarting] {
                try self.step(m, sample(step, roster))
                try await expect(m, starting)
            }
            try step(m, sample(.firstReady, roster))
            try await expect(m, "Ready, Starting…, Starting… | 1 ready | Starting…")
            try step(m, up(roster, ["free", word], runner: ["running", runner]))
            XCTAssertNotNil(m.windowWorkForTesting, "the list is being read")
            let kept = try XCTUnwrap(m.assistantGridInput?.snapshot)
            XCTAssertFalse(kept.canCreate || kept.canManagePhones)
            XCTAssertFalse(kept.rows.contains { $0.canChooseProvider || $0.canOpenSettings || $0.canRetry })
            try await expect(m, text)
            let read = try XCTUnwrap(m.assistantGridInput?.snapshot)
            XCTAssertEqual(read.rows.map { read.allows(.retry($0.id)) }, [false, false, word == "failed"])
        }
    }

    func testAnAssistantThatNeverAnswersAfterOnIsNotReachableAfterAWhile() async throws {
        let wait = Double(WindowModel.waitBound)
        for others in [false, true] {
            start()
            let roster = ActivityRoster(includeHome: true)
            let m = try await open(roster, sample(.off, roster))
            m.perform(.start)
            try answerPower(m)
            try step(m, sample(.onTaken, roster))
            try step(m, sample(.firstStarting, roster))
            try await expect(m, starting)
            // From here on, On isn't being asked for any more.
            try step(m, sample(.firstReady, roster))
            try await expect(m, "Ready, Starting…, Starting… | 1 ready | Starting…")
            func later() throws -> Snapshot {
                others ? try sample(.othersUnread, roster) : try up(roster, ["free", "unknown"], runner: ["running", "running"])
            }
            for seconds in [9.0, 10, 9.5] {
                try step(m, later(), after: seconds)
                try await expect(m, others ? "Ready, Starting…, Starting… | 1 ready | Starting…"
                                     : "Ready, Ready, Starting… | 2 ready | Your assistants are on")
            }
            try step(m, later(), after: wait - 29.5)
            try await expect(m, others ? "Ready, Not reachable, Not reachable | 1 ready | Can't check the other assistants"
                                 : "Ready, Ready, Not reachable | 2 ready | Your assistants are on")
        }
    }

    func testACrashOfTheFirstOneDuringOnShowsAtOnce() async throws {
        start()
        let roster = ActivityRoster(includeHome: true)
        let m = try await open(roster, sample(.off, roster))
        m.perform(.start)
        try answerPower(m)
        try step(m, sample(.onTaken, roster))
        try step(m, sample(.firstStarting, roster))
        try await expect(m, starting)
        var crashed = try sample(.firstStarting, roster)
        (crashed.pending, crashed.leaseHeld, crashed.launch) = (nil, false, .init(phase: "ended", crashes: 1))
        try step(m, crashed)
        try await expect(m, "Checking…, Checking…, Checking… | Checking… | Briglia stopped unexpectedly")
        var again = try sample(.firstStarting, roster)
        (again.pending, again.launch) = (nil, .init(phase: "running", crashes: 1))
        try step(m, again)
        try await expect(m, starting)
        try step(m, sample(.firstReady, roster))
        try await expect(m, "Ready, Starting…, Starting… | 1 ready | Starting…")
        try step(m, up(roster, ["free", "free"]))
        try await expect(m, allReady)
    }

    func testAnOffThatFailedShowsAtOnceAndTryAgainKeepsTheTiles() async throws {
        for left in [[], ["running", "stopped"]] {
            start()
            let roster = ActivityRoster(includeHome: true)
            let m = try await open(roster, up(roster, ["free", "free"]))
            m.perform(m.face.press)
            try answerPower(m)
            for step in [Step.offTaken, .offBegun, .firstEnding, .firstEnded, .othersEnding] {
                try self.step(m, sample(step, roster))
                try await expect(m, turningOff)
            }
            func failed() throws -> Snapshot {
                var s = try sample(.off, roster)
                (s.view, s.viewDetail, s.extras) = ("needs_attention", "extras", extras(.incomplete, left))
                return s
            }
            let said = "Not reachable, Not reachable, Not reachable | None ready | Not all assistants are off"
            try step(m, failed())
            try await expect(m, said)
            m.perform(.retry)
            try await expect(m, said)
            try answerPower(m, "nothing")
            try await expect(m, said)
            try step(m, sample(.othersEnding, roster))
            try await expect(m, turningOff)
            try step(m, sample(.off, roster))
            try await expect(m, allOff)
            XCTAssertEqual(power, [.stop(instance: instance, confirmed: false), .retry])
        }
    }

    func testAWindowOpenedDuringOnShowsTheSameSteps() async throws {
        // Closed and opened again.
        for late in [false, true] {
            start()
            let roster = ActivityRoster(includeHome: true)
            let m = try await open(roster, sample(.off, roster))
            m.perform(.start)
            try answerPower(m)
            if late {
                try step(m, sample(.onTaken, roster))
                try step(m, sample(.firstStarting, roster))
            }
            m.mainWindow(visible: false)
            XCTAssertNil(m.assistantGridInput)
            m.mainWindow(visible: true)
            try await expect(m, starting)
            if !late { try step(m, sample(.firstStarting, roster)) }
            try await expect(m, starting)
            try step(m, sample(.firstReady, roster))
            try await expect(m, "Ready, Starting…, Starting… | 1 ready | Starting…")
        }
        // Opened for the first time. The list can be read once the first one answers.
        start()
        let roster = ActivityRoster(includeHome: true)
        let m = model(roster)
        m.mainWindow(visible: false)
        try poll(m, sample(.off, roster))
        try step(m, sample(.firstStarting, roster))
        m.mainWindow(visible: true)
        XCTAssertNil(m.windowWorkForTesting)
        try await expect(m, "one assistant | Starting…")
        try step(m, sample(.firstReady, roster))
        XCTAssertEqual(drawn(m), "one assistant | Starting…")
        try await finishRead(m)
        try await expect(m, "Ready, Starting…, Starting… | 1 ready | Starting…")
    }

    func testOffDuringOnTurnsEveryTileAtOnce() async throws {
        start()
        let roster = ActivityRoster(includeHome: true)
        let m = try await open(roster, sample(.off, roster))
        m.perform(.start)
        try answerPower(m)
        try step(m, sample(.onTaken, roster))
        try step(m, sample(.firstStarting, roster))
        try await expect(m, starting)
        XCTAssertEqual(m.face.press, .stop(instance: nil, confirmed: false))
        m.perform(m.face.press)
        try await expect(m, turningOff)
        try answerPower(m)
        try await expect(m, turningOff)
        for step in [Step.firstEnding, .firstEnded, .othersEnding] {
            try self.step(m, sample(step, roster))
            try await expect(m, turningOff)
            XCTAssertEqual(m.face.press, .none, "On isn't offered before it is off")
        }
        try step(m, sample(.off, roster))
        try await expect(m, allOff)
        XCTAssertEqual(power, [.start, .stop(instance: nil, confirmed: false)])
    }

    /// With the first one alone, everything reads as it always did, also right after the last other one was deleted.
    func testOffAndOnWithTheFirstOneAloneReadAsBefore() async throws {
        start()
        let roster = ActivityRoster(includeHome: true)
        let m = try await open(roster, up(roster, ["free", "free"]))
        try await expect(m, allReady)
        roster.others.withLock { $0 = [] }
        func alone(_ s: Snapshot) -> Snapshot {
            var s = s
            let facts = RunnerFacts(api: 1, mainGeneration: ActivityRoster.main, hasExtras: false)
            if s.owner != nil { s.owner?.runner = facts }
            if s.stored != nil { s.stored?.runner = facts }
            s.extras = s.extras.map { .init(state: $0.state, ownedSupervisor: $0.ownedSupervisor, rows: [], revision: $0.revision) }
            s.displayActivity = nil
            return s
        }
        func look(_ title: String, line: UInt = #line) async throws { try await expect(m, "one assistant | " + title, line: line) }
        try step(m, alone(up(roster, nil)))
        try await look("Briglia is on")
        m.perform(m.face.press)
        try await look("Briglia is on")
        try answerPower(m)
        let off: [(Step, String)] = [(.offTaken, "Turning off…"), (.offBegun, "Turning off…"), (.firstEnding, "Turning off…"),
                                     (.firstEnded, "Checking assistants…"), (.othersEnding, "Turning off…"), (.off, "Briglia is off")]
        for (step, title) in off {
            try self.step(m, alone(sample(step, roster)))
            try await look(title)
        }
        m.perform(.start)
        try await look("Briglia is off")
        try answerPower(m)
        let on: [(Step, String)] = [(.onTaken, "Checking assistants…"), (.firstStarting, "Starting…"), (.firstReady, "Checking assistants…")]
        for (step, title) in on {
            try self.step(m, alone(sample(step, roster)))
            try await look(title)
        }
        try step(m, alone(up(roster, nil)))
        try await look("Briglia is on")
    }

    /// One that was off by itself is turned on, on the phone or in the browser: only its own tile changes.
    func testOneAssistantTurnedOnByItselfChangesOnlyItsTile() async throws {
        start()
        let roster = ActivityRoster(includeHome: true)
        let m = try await open(roster, up(roster, ["free", "off"]))
        try await expect(m, "Ready, Ready, Off | 2 ready | Your assistants are on")
        try step(m, up(roster, ["free", "off"], runner: ["running", "starting"]))
        try await expect(m, "Ready, Ready, Starting… | 2 ready | Your assistants are on")
        try step(m, up(roster, ["free", "free"]))
        try await expect(m, allReady)
    }

    /// After a save or a change on a phone, the list and the status are from different moments for a while. The tiles keep
    /// their words then, for 15 seconds at the most, and nothing can be pressed.
    func testTheTilesKeepTheirWordsWhileTheListAndTheStatusHaveDifferentNumbers() async throws {
        start()
        let roster = ActivityRoster(includeHome: true)
        let m = try await open(roster, up(roster, ["free", "free"]))
        try await expect(m, allReady)
        func pressable() throws -> Bool { try m.deletionRevision(for: XCTUnwrap(m.assistantGridInput).snapshot) != nil }
        XCTAssertTrue(try pressable())
        // A save on this Mac: the new list is there first.
        roster.revision.withLock { $0 = 32 }
        m.becameActive()
        try await finishRead(m)
        try await expect(m, allReady)
        XCTAssertFalse(try pressable())
        XCTAssertTrue(m.isListUneven, "a press on a gear waits")
        try step(m, up(roster, ["free", "free"]))
        try await expect(m, allReady)
        XCTAssertTrue(try pressable())
        XCTAssertFalse(m.isListUneven)
        // A change on the iPhone: the status knows first.
        roster.revision.withLock { $0 = 33 }
        try step(m, up(roster, ["free", "free"]))
        XCTAssertNotNil(m.windowWorkForTesting)
        XCTAssertEqual(drawn(m), allReady)
        XCTAssertFalse(try pressable())
        try await expect(m, allReady)
        XCTAssertTrue(try pressable())
        // The list can't be brought up to date. "Try again" waits too, and after a while the window says that something is wrong.
        func ahead(_ words: [String]) throws -> Snapshot {
            roster.revision.withLock { $0 = 40 }
            defer { roster.revision.withLock { $0 = 33 } }
            return try up(roster, words, runner: ["parked", "running"])
        }
        let failed = "Ready, Didn't start, Ready | 2 ready | Your assistants are on"
        for seconds in [1.0, 14] {
            try step(m, ahead(["failed", "free"]), after: seconds)
            try await expect(m, failed)
            XCTAssertFalse(try XCTUnwrap(m.assistantGridInput).snapshot.rows[1].canRetry)
            XCTAssertTrue(m.isListUneven)
        }
        try step(m, ahead(["failed", "free"]), after: 2)
        XCTAssertFalse(m.isListUneven, "the gears say it too")
        XCTAssertEqual(drawn(m), "Not reachable, Not reachable, Not reachable | None ready | Your assistants are on")
        try step(m, up(roster, ["failed", "free"], runner: ["parked", "running"]))
        try await expect(m, failed)
        XCTAssertTrue(try XCTUnwrap(m.assistantGridInput).snapshot.rows[1].canRetry)
    }

    /// One is added on the phone or in the browser, and the window comes to the front just then: the new list is there before
    /// the first status that knows it. The others are as they were, and the new one never gets the word of another one.
    func testTheOthersKeepTheirWordsWhenTheNewListComesBeforeTheStatus() async throws {
        start()
        let roster = ActivityRoster(includeHome: true)
        roster.others.withLock { $0 = ["home"] }
        func onlyHome() throws -> Snapshot {
            lastPass += 1
            var s = try status(roster, pass: lastPass, revision: roster.revision.withLock { $0 }, working: false,
                               levels: [("home", ActivityRoster.home, "working")])
            s.owner?.taskActive = false
            s.adoption?.permissionsPassed = "partial"
            return s
        }
        let known = "Ready, Working | 1 working | Your assistants are on"
        let m = try await open(roster, onlyHome())
        func pressable() throws -> Bool { try m.deletionRevision(for: XCTUnwrap(m.assistantGridInput).snapshot) != nil }
        try await expect(m, known)
        roster.others.withLock { $0 = ["work", "home"] }
        roster.revision.withLock { $0 = 32 }
        m.becameActive()
        try await finishRead(m)
        XCTAssertEqual(drawn(m), "Ready, Checking…, Working | 1 working | Your assistants are on")
        XCTAssertFalse(try pressable())
        XCTAssertTrue(m.isListUneven, "a press on a gear waits")
        let three = "Ready, Ready, Working | 1 working | Your assistants are on"
        try step(m, up(roster, ["free", "working"]))
        try await expect(m, three)
        XCTAssertTrue(try pressable())
        // One is deleted there. A shorter list alone doesn't prove that, so its tile stays until Briglia says it too.
        roster.others.withLock { $0 = ["home"] }
        roster.revision.withLock { $0 = 33 }
        m.becameActive()
        try await finishRead(m)
        try await expect(m, three)
        try step(m, onlyHome())
        XCTAssertEqual(try XCTUnwrap(m.assistantGridInput).snapshot.rows.map(\.name), ["Bree", "Home"])
        XCTAssertFalse(try pressable())
        try await expect(m, known)
        XCTAssertTrue(try pressable())
    }

    /// The list has to be read again when another one was created. The window doesn't become the one for one assistant meanwhile.
    func testTheTilesStayWhileTheNewListIsReadAfterCreating() async throws {
        start()
        let roster = ActivityRoster(includeHome: true)
        roster.others.withLock { $0 = ["work"] }
        func two() throws -> Snapshot {
            var s = try up(roster, ["free"])
            s.extras = extras(.running, ["running"], owned: true)
            return s
        }
        let m = try await open(roster, two())
        let known = "Ready, Ready | 2 ready | Your assistants are on"
        try await expect(m, known)
        roster.others.withLock { $0 = ["work", "home"] }
        roster.revision.withLock { $0 = 32 }
        try step(m, up(roster, ["free", "free"]))
        XCTAssertEqual(drawn(m), known)
        let kept = try XCTUnwrap(m.assistantGridInput).snapshot
        XCTAssertNil(m.deletionRevision(for: kept))
        XCTAssertFalse(kept.rows.contains { $0.canChooseProvider || $0.canOpenSettings || $0.canRetry })
        try await finishRead(m)
        try await expect(m, allReady)
        // Whoever was deleted is gone at once.
        roster.others.withLock { $0 = ["work"] }
        roster.revision.withLock { $0 = 33 }
        try step(m, two())
        XCTAssertEqual(drawn(m), known)
        try await finishRead(m)
        try await expect(m, known)
        // Another first assistant is another Briglia.
        try step(m, status(roster, pass: 20, main: ActivityRoster.replacement, levels: [("work", ActivityRoster.work, "free")]))
        XCTAssertNil(m.assistantGridInput)
    }

    /// Briglia's status leaves out how the others are while it and their runner don't agree about a new one. The others keep
    /// their words then, and the new one starts.
    func testTheTilesKeepTheirWordsWhileNoStatusSaysHowTheOthersAre() async throws {
        func opened() async throws -> (ActivityRoster, AppModel) {
            start()
            let roster = ActivityRoster(includeHome: true)
            roster.others.withLock { $0 = ["work"] }
            var two = try up(roster, ["free"])
            two.extras = extras(.running, ["running"], owned: true)
            let m = try await open(roster, two)
            try await expect(m, "Ready, Ready | 2 ready | Your assistants are on")
            roster.others.withLock { $0 = ["work", "home"] }
            roster.revision.withLock { $0 = 32 }
            return (roster, m)
        }
        let (roster, m) = try await opened()
        try step(m, up(roster, nil, runner: ["running", "starting"]))
        XCTAssertEqual(drawn(m), "Ready, Ready | 2 ready | Your assistants are on")
        try await finishRead(m)
        let starting = "Ready, Ready, Starting… | 2 ready | Your assistants are on"
        try await expect(m, starting)
        XCTAssertNil(m.deletionRevision(for: try XCTUnwrap(m.assistantGridInput).snapshot))
        try step(m, up(roster, nil, runner: ["running", "starting"]), after: 10)
        try await expect(m, starting)
        // It runs, and doesn't answer yet.
        try step(m, up(roster, ["free", "unknown"], runner: ["running", "running"]))
        try await expect(m, starting)
        try step(m, up(roster, ["free", "free"]))
        try await expect(m, allReady)
        // Later that is no longer a start.
        try step(m, up(roster, ["free", "unknown"], runner: ["running", "running"]), after: 40)
        try await expect(m, "Ready, Ready, Not reachable | 2 ready | Your assistants are on")

        // A failed start shows at once, and so does one that the others' runner gave up on.
        for (runner, text) in [(["running", "parked"], "Ready, Ready, Didn't start | 2 ready | Your assistants are on"),
                               (["parked", "starting"], "Ready, Didn't start, Starting… | 1 ready | Your assistants are on")] {
            let (roster, m) = try await opened()
            try step(m, up(roster, nil, runner: runner))
            try await finishRead(m)
            try await expect(m, text)
        }

        // Without any news of them, the words end after 15 seconds.
        let (silent, n) = try await opened()
        try step(n, up(silent, nil, runner: ["running", "running"]))
        try await finishRead(n)
        try await expect(n, "Ready, Ready, Checking… | 2 ready | Your assistants are on")
        try step(n, up(silent, nil, runner: ["running", "running"]), after: 16)
        XCTAssertTrue(drawn(n).hasPrefix("Not reachable, Not reachable, "), drawn(n))
    }

    func testWindowActivityManualPublicationPreservesActions() async throws {
        let roster = ActivityRoster()
        let s = try status(roster)
        let m = try await open(roster, s)
        let manual = try XCTUnwrap(m.beginAssistantGrid())
        let read = try XCTUnwrap(manual.readDisplayForTesting(computer: "Desk", acquire: { roster },
                                                              capture: roster.capture))
        let accepted = await read.value
        XCTAssertTrue(accepted)
        m.take(s)
        XCTAssertEqual(try states(m), [.unavailable, .unavailable])
        let source = try XCTUnwrap(m.assistantGridInput).snapshot
        let rows = source.rows.map {
            AssistantGridSnapshot.Row(id: $0.id, name: $0.name, character: $0.character, provider: "AI",
                                      state: .failed, canChooseProvider: true, canOpenSettings: true, canRetry: true)
        }
        let grid = try XCTUnwrap(AssistantGridSnapshot(computer: "Desk", rows: rows, canCreate: true, canManagePhones: true))
        var sent: [AssistantGridAction] = []
        let plain = AssistantGridInput(snapshot: grid) { sent.append($0) }
        plain.projectingWindowActivity(from: s, now: 11).perform(.retry(rows[1].id))
        XCTAssertEqual(sent, [.retry(rows[1].id)])
        XCTAssertTrue(m.reached.isEmpty)
    }
}
#endif
