#if DEBUG
import Combine
import Foundation
import os
import XCTest
@testable import BrigliaUI
@testable import HostKit

private final class WindowProbe: AssistantDisplayRead.Origin {
    static let path = "/synthetic/bin/engine"
    static let root = "/synthetic/data"
    static let main = "00000000-0000-4000-8000-000000000001"
    static let hash = String(repeating: "ab", count: 20)
    let executable = WindowProbe.path
    let dataRoot = WindowProbe.root
    let installedCDHash = WindowProbe.hash

    enum Reply: Sendable { case normal, old, absent, solo }
    let paused = XCTestExpectation(description: "Checked child paused")
    let resume = DispatchSemaphore(value: 0)
    private let pauseAt: Int?
    private let first: Reply
    private let later: Reply
    private let log = OSAllocatedUnfairLock(initialState: [String]())
    var events: [String] { log.withLock { $0 } }

    /// `then` is the reply from the second read on.
    init(_ reply: Reply = .normal, then: Reply? = nil, pauseAt: Int? = nil) {
        first = reply
        later = then ?? reply
        self.pauseAt = pauseAt
    }

    func matches(_ facts: Snapshot.AdoptionFacts?) -> Bool {
        facts?.executable == executable && facts?.dataRoot == dataRoot
    }

    func revalidate() -> Bool {
        XCTAssertFalse(Thread.isMainThread)
        return true
    }

    var acquire: @Sendable () -> (any AssistantDisplayRead.Origin)? {
        { [self] in
            XCTAssertFalse(Thread.isMainThread)
            log.withLock { $0.append("origin") }
            return self
        }
    }

    var capture: AssistantDisplayCapture.Capture {
        { [self] call, admit in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(call.executable, executable)
            XCTAssertNil(call.input)
            let verb = call.arguments.last ?? ""
            XCTAssertEqual(call.arguments, ["setup-api", verb])
            XCTAssertTrue(admit(installedCDHash))
            let (index, reads) = log.withLock { events in
                events.append(verb)
                return (events.count, events.filter { $0 == "discover" }.count)
            }
            let reply = reads > 1 ? later : first
            if index == pauseAt {
                paused.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 40), .success)
            }
            if verb == "discover" {
                if reply == .absent { return nil }
                let offer = reply == .old ? "" : #""display_roster_api":1,"#
                let line = #"{"ok":true,"host_api":1,"data_root":"\#(dataRoot)","responder_cdhash":"\#(installedCDHash)","assistants":{\#(offer)"registry":true,"runner_api":1,"main_generation":"\#(Self.main)","has_extras":true}}"#
                return (0, Data((line + "\n").utf8))
            }
            XCTAssertEqual(verb, "assistant-roster")
            let desk = #"{"character":"bree","generation":"\#(Self.main)","id":"default","name_b64":"RGVzaw=="}"#
            let work = #"{"character":"ginger","generation":"00000000-0000-4000-8000-000000000002","id":"work","name_b64":"V29yaw=="}"#
            let members = reply == .solo ? desk : desk + "," + work
            let line = #"{"members":[\#(members)],"ok":true,"responder_cdhash":"\#(installedCDHash)","revision":1,"schema":1}"#
            return (0, Data((line + "\n").utf8))
        }
    }
}

@MainActor
final class AssistantWindowDisplayTests: XCTestCase {
    private let read = ["origin", "discover", "assistant-roster"]
    private var polled: Snapshot?
    private var polls = 0
    private let clock = OSAllocatedUnfairLock(initialState: 100.0)

    private func model(_ probe: WindowProbe? = nil) -> AppModel {
        var updates = AppUpdates.inert
        updates.monotonic = { [clock] in clock.withLock { $0 } }
        let m = AppModel(outside: AppOutside(send: { [weak self] request, reply in
            switch request {
            case .snapshot:
                self?.polls += 1
                reply(HostReply(code: "ok", snapshot: self?.polled))
            case .probeAccess: reply(nil)
            default: XCTFail("Unexpected starter request")
            }
        }, cli: { _, _, _ in XCTFail("Unexpected CLI call") }, background: { .enabled },
           updates: updates, now: { Date(timeIntervalSince1970: 1000) }))
        m.lang = .en
        m.background = .enabled
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        if let probe { m.enableWindowDisplayForTesting(acquire: probe.acquire, capture: probe.capture) }
        return m
    }

    private func snapshot(_ generation: String = "one", pass: Int = 7) -> Snapshot {
        var s = Snapshot.empty(at: 1000)
        s.starter = "starter"
        s.pass = pass
        s.begun = pass
        s.observed = true
        s.view = "running"
        s.installationID = "ignored-updater-id"
        s.adoption = .init(executable: WindowProbe.path, dataRoot: WindowProbe.root, hostedConsent: true,
                           hostedEstablished: true, permissionsPassed: "full", cliVersion: "1.0")
        s.owner = Screenshots.owner(task: true, phones: [], supervisor: true)
        s.ownerIsOwnChild = true
        s.leaseHeld = true
        let rows: [Snapshot.Extras.Row] = [
            .init(profile: "hint", generation: generation, enabled: true,
                  state: pass.isMultiple(of: 2) ? "parked" : "running", canRetry: pass.isMultiple(of: 2)),
            .init(profile: "second", generation: "two", enabled: false, state: "disabled", canRetry: false)
        ]
        s.extras = .init(state: .running, ownedSupervisor: true,
                         rows: pass.isMultiple(of: 2) ? Array(rows.reversed()) : rows, revision: "r\(pass)")
        return s
    }

    private func waitFor(_ event: XCTestExpectation) async throws {
        let result = await XCTWaiter.fulfillment(of: [event], timeout: 30)
        XCTAssertEqual(result, .completed)
        if result != .completed { throw CancellationError() }
    }

    private func finish(_ task: Task<Void, Never>?) async throws {
        let work = try XCTUnwrap(task)
        let done = XCTestExpectation(description: "Automatic worker drained")
        Task {
            await work.value
            done.fulfill()
        }
        try await waitFor(done)
    }

    private func checkGrid(_ m: AppModel, computer: String = "This Mac") throws {
        let input = try XCTUnwrap(m.assistantGridInput)
        let grid = input.snapshot
        XCTAssertEqual(grid.computer, computer)
        XCTAssertEqual(grid.installationID, WindowProbe.main)
        XCTAssertEqual(grid.rows.map(\.id.profileID), ["default", "work"])
        XCTAssertEqual(grid.rows.map(\.name), ["Desk", "Work"])
        XCTAssertFalse(grid.canCreate || grid.canManagePhones)
        input.perform(.newAssistant(installationID: grid.installationID))
        input.perform(.phones(installationID: grid.installationID))
        for row in grid.rows {
            XCTAssertEqual(row.state, .unavailable)
            XCTAssertNil(row.state.observedAt)
            XCTAssertEqual(row.provider, "")
            XCTAssertFalse(row.canChooseProvider || row.canOpenSettings || row.canRetry)
            input.perform(.provider(row.id))
            input.perform(.settings(row.id))
            input.perform(.retry(row.id))
        }
        XCTAssertNil(m.routeSession)
        XCTAssertNil(m.question)
        XCTAssertTrue(m.reached.isEmpty)
    }

    func testWindowDisplayOpenBeforeOrAfterObservationAndRejectStaleTake() async throws {
        for openFirst in [false, true] {
            let probe = WindowProbe()
            let m = model(probe)
            m.lang = openFirst ? .it : .en
            if openFirst { m.mainWindow(visible: true) } else { m.take(snapshot(), asked: 10) }
            XCTAssertNil(m.windowWorkForTesting)
            if openFirst { m.take(snapshot(), asked: 10) } else { m.mainWindow(visible: true) }
            m.becameActive()
            try await finish(m.windowWorkForTesting)
            try checkGrid(m, computer: openFirst ? "Questo Mac" : "This Mac")
            let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
            m.take(snapshot("stale", pass: 6), asked: 11)
            m.take(nil, asked: 9)
            m.mainWindow(visible: true)
            XCTAssertEqual(m.snapshot?.pass, 7)
            XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
            XCTAssertNil(m.windowWorkForTesting)
            XCTAssertEqual(probe.events, read)
        }
    }

    func testWindowDisplaySlowPollsAndFocusCoalesceThenRefocusRefreshes() async throws {
        let probe = WindowProbe(pauseAt: 2)
        let m = model(probe)
        m.mainWindow(visible: true)
        polled = snapshot()
        m.poll()
        try await waitFor(probe.paused)
        for pass in 8...20 {
            polled = snapshot(pass: pass)
            polled?.owner?.taskActive = pass.isMultiple(of: 2)
            polled?.installationID = "update-\(pass)"
            m.poll()
            m.becameActive()
        }
        XCTAssertEqual(probe.events, ["origin", "discover"])
        probe.resume.signal()
        try await finish(m.windowWorkForTesting)
        try checkGrid(m)
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
        m.poll()
        polled = snapshot(pass: 21)
        m.poll()
        XCTAssertEqual(polls, 16)
        XCTAssertEqual(m.snapshot?.pass, 21)
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
        XCTAssertEqual(probe.events, read)
        m.becameActive()
        m.becameActive()
        try await finish(m.windowWorkForTesting)
        XCTAssertEqual(probe.events, read + ["discover", "assistant-roster"])
        XCTAssertFalse(m.assistantGridInput?.snapshot.publication === shown)
        try checkGrid(m)
    }

    func testWindowDisplayReadsAgainAfterAnAIChange() async throws {
        let probe = WindowProbe()
        let m = model(probe)
        m.mainWindow(visible: true)
        m.take(snapshot())
        try await finish(m.windowWorkForTesting)
        let first = try XCTUnwrap(m.assistantGridInput).snapshot
        m.take(snapshot(pass: 8))
        XCTAssertNil(m.windowWorkForTesting)

        // Changed on the phone. One read, not one for every poll.
        let again = ["discover", "assistant-roster"]
        for pass in 9...11 {
            var s = snapshot(pass: pass)
            s.owner?.display.model = "Other"
            m.take(s)
            if pass == 9 { try await finish(m.windowWorkForTesting) } else { XCTAssertNil(m.windowWorkForTesting) }
        }
        XCTAssertEqual(probe.events, read + again)

        // The AI panel closed. A panel of an older list asks for nothing.
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot
        XCTAssertFalse(shown.publication === first.publication)
        m.refreshAfterPicker(of: first)
        XCTAssertNil(m.windowWorkForTesting)
        m.refreshAfterPicker(of: shown)
        try await finish(m.windowWorkForTesting)
        XCTAssertEqual(probe.events, read + again + again)
        try checkGrid(m)
    }

    func testWindowDisplayLegacySoloAndIneligibleNeverReserve() {
        let inert = model()
        inert.mainWindow(visible: true)
        inert.take(snapshot())
        inert.becameActive()
        XCTAssertNil(inert.windowWorkForTesting)
        XCTAssertNil(inert.assistantGridInput)
        let probe = WindowProbe()
        let m = model(probe)
        m.mainWindow(visible: true)
        let changes: [(inout Snapshot) -> Void] = [
            { $0.extras = nil }, { $0.observed = nil }, { $0.recordsReadable = false },
            { $0.adoption = nil }, { $0.adoptionAbsent = true }, { $0.shuttingDown = true },
            { $0.adoption?.hostedConsent = false }, { $0.adoption?.hostedEstablished = false },
            { $0.owner?.mode = "setup" }, { $0.owner?.admissionOpen = false },
            { $0.ownerIsOwnChild = false }, { $0.owner?.ownerKind = "terminal_chat" },
            { $0.owner = nil }, { $0.view = "supervised" },
            { $0.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil) },
            { $0.extras = .init(state: .checking, ownedSupervisor: false, rows: [], revision: nil) }
        ]
        for change in changes {
            var s = snapshot()
            change(&s)
            m.take(s)
            m.becameActive()
            XCTAssertNil(m.windowWorkForTesting)
            XCTAssertNil(m.assistantGridInput)
        }
        m.background = .unknown
        m.take(snapshot())
        m.onboarding.setupCompleted = false
        m.background = .enabled
        m.take(snapshot())
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertTrue(probe.events.isEmpty)
        XCTAssertTrue(m.reached.isEmpty)
    }

    func testWindowDisplayDiscoveryFailureOrSoloDoesNotRetryOnPoll() async throws {
        for reply in [WindowProbe.Reply.absent, .old, .solo] {
            let probe = WindowProbe(reply)
            let m = model(probe)
            m.mainWindow(visible: true)
            m.take(snapshot())
            try await finish(m.windowWorkForTesting)
            for pass in 8...16 { m.take(snapshot(pass: pass)) }
            XCTAssertNil(m.windowWorkForTesting)
            XCTAssertNil(m.assistantGridInput)
            XCTAssertEqual(probe.events, reply == .solo ? read : ["origin", "discover"])
            m.becameActive()
            try await finish(m.windowWorkForTesting)
            XCTAssertNil(m.assistantGridInput)
            XCTAssertEqual(probe.events, reply == .solo ? read + ["discover", "assistant-roster"]
                                                       : ["origin", "discover", "origin", "discover"])
        }
    }

    /// The CLI did not answer in time, for example: the open window looks once more by itself, and then no more.
    func testWindowDisplayWithoutAListReadsOnceMoreAfterThirtySeconds() async throws {
        for reply in [WindowProbe.Reply.absent, .solo] {
            clock.withLock { $0 = 100 }
            let probe = WindowProbe(reply)
            let m = model(probe)
            m.mainWindow(visible: true)
            m.take(snapshot())
            try await finish(m.windowWorkForTesting)
            let once = probe.events
            clock.withLock { $0 = 129.9 }
            for pass in 8...10 { m.take(snapshot(pass: pass)) }
            XCTAssertNil(m.windowWorkForTesting)
            XCTAssertEqual(probe.events, once)
            clock.withLock { $0 = 130 }
            m.take(snapshot(pass: 11))
            try await finish(m.windowWorkForTesting)
            let twice = probe.events
            XCTAssertEqual(twice.filter { $0 == "discover" }.count, 2)
            clock.withLock { $0 = 1000 }
            for pass in 12...16 { m.take(snapshot(pass: pass)) }
            XCTAssertNil(m.windowWorkForTesting)
            XCTAssertNil(m.assistantGridInput)
            XCTAssertEqual(probe.events, twice)
        }
    }

    func testWindowDisplayShowsTheListThatTheSecondReadBrings() async throws {
        let probe = WindowProbe(.absent, then: .normal)
        let m = model(probe)
        m.mainWindow(visible: true)
        m.take(snapshot())
        try await finish(m.windowWorkForTesting)
        XCTAssertNil(m.assistantGridInput)
        // Nothing is read for a closed window. Opened again, it reads at once, as always.
        m.mainWindow(visible: false)
        clock.withLock { $0 = 200 }
        m.take(snapshot(pass: 8))
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertEqual(probe.events, ["origin", "discover"])
        m.mainWindow(visible: true)
        try await finish(m.windowWorkForTesting)
        try checkGrid(m)
        // With the list there, the clock asks for nothing.
        clock.withLock { $0 = 1000 }
        m.take(snapshot(pass: 9))
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertEqual(probe.events, ["origin", "discover"] + read)

        let late = WindowProbe(.absent, then: .normal)
        let open = model(late)
        open.mainWindow(visible: true)
        open.take(snapshot())
        try await finish(open.windowWorkForTesting)
        clock.withLock { $0 = 1030 }
        open.take(snapshot(pass: 8))
        try await finish(open.windowWorkForTesting)
        try checkGrid(open)
        XCTAssertEqual(late.events, ["origin", "discover"] + read)
    }

    func testWindowDisplayVacantInstallationRequiresExtrasButNotRunnerMembership() async throws {
        let probe = WindowProbe()
        let m = model(probe)
        var s = snapshot()
        s.view = "off"
        s.owner = nil
        s.ownerIsOwnChild = false
        s.leaseHeld = false
        s.extras = nil
        m.mainWindow(visible: true)
        m.take(s)
        m.becameActive()
        m.take(s)
        XCTAssertNil(m.assistantGridInput)
        XCTAssertNil(m.windowWorkForTesting)
        s.extras = .init(state: .down, ownedSupervisor: false, rows: [], revision: nil)
        m.take(s)
        try await finish(m.windowWorkForTesting)
        try checkGrid(m)
        XCTAssertEqual(probe.events, read)
    }

    func testWindowDisplayCloseReopenOrHintBurstWaitsForOldWorker() async throws {
        for reopen in [true, false] {
            let probe = WindowProbe(pauseAt: 3)
            let m = model(probe)
            m.take(snapshot())
            m.mainWindow(visible: true)
            let old = try XCTUnwrap(m.windowWorkForTesting)
            try await waitFor(probe.paused)
            if reopen {
                m.mainWindow(visible: false)
                m.mainWindow(visible: true)
            } else {
                m.take(snapshot("replacement"))
                m.take(snapshot("latest"))
            }
            m.becameActive()
            XCTAssertEqual(m.windowWorkForTesting, old)
            XCTAssertNil(m.assistantGridInput)
            XCTAssertEqual(probe.events, read)
            probe.resume.signal()
            try await finish(old)
            if let pending = m.windowWorkForTesting { try await finish(pending) }
            XCTAssertEqual(probe.events, read + read)
            try checkGrid(m)
            m.mainWindow(visible: false)
            XCTAssertNil(m.assistantGridInput)
            m.take(snapshot("latest"))
            XCTAssertNil(m.windowWorkForTesting)
        }
    }

    func testWindowDisplayLossRestorationAndReplacementRequireFreshProof() async throws {
        let changes: [(inout Snapshot) -> Void] = [
            { $0.extras = nil }, { $0.adoption = nil }, { $0.observed = false },
            { $0.adoption?.hostedEstablished = false },
            { $0.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil) }
        ]
        for change in changes {
            let probe = WindowProbe(pauseAt: 5)
            let m = model(probe)
            m.mainWindow(visible: true)
            m.take(snapshot())
            try await finish(m.windowWorkForTesting)
            let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
            m.becameActive()
            try await waitFor(probe.paused)
            var lost = snapshot()
            change(&lost)
            m.take(lost)
            XCTAssertNil(m.assistantGridInput)
            m.take(snapshot())
            XCTAssertNil(m.assistantGridInput)
            let old = try XCTUnwrap(m.windowWorkForTesting)
            probe.resume.signal()
            try await finish(old)
            if let pending = m.windowWorkForTesting { try await finish(pending) }
            try checkGrid(m)
            XCTAssertFalse(m.assistantGridInput?.snapshot.publication === shown)
            m.take(snapshot("changed"))
            XCTAssertNil(m.assistantGridInput)
            try await finish(m.windowWorkForTesting)
            try checkGrid(m)
            XCTAssertEqual(probe.events, read + ["discover", "assistant-roster"] + read + read)
        }
    }

    func testWindowDisplayNeverShowsAnotherDestination() async throws {
        let probe = WindowProbe()
        let m = model(probe)
        m.mainWindow(visible: true)
        m.take(snapshot())
        try await finish(m.windowWorkForTesting)
        try checkGrid(m)
        var moved = snapshot()
        moved.adoption?.dataRoot = "/synthetic/other"
        m.take(moved)
        m.becameActive()
        XCTAssertNil(m.assistantGridInput)
        XCTAssertNil(m.beginAssistantGrid())
        m.take(moved)
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertEqual(probe.events, read)
    }

    func testWindowDisplayChangedMainHintAndSamePathAdoptionReplaceObservation() async throws {
        let probe = WindowProbe()
        let m = model(probe)
        m.mainWindow(visible: true)
        var s = snapshot()
        s.owner?.runner = .init(api: 1, mainGeneration: "old", hasExtras: true)
        m.take(s)
        try await finish(m.windowWorkForTesting)
        try checkGrid(m)
        s.owner?.runner = .init(api: 1, mainGeneration: "new", hasExtras: true)
        m.take(s)
        XCTAssertNil(m.assistantGridInput)
        try await finish(m.windowWorkForTesting)
        try checkGrid(m)
        s.adoption?.permissionsPassed = "less"
        m.take(s)
        XCTAssertNil(m.assistantGridInput)
        try await finish(m.windowWorkForTesting)
        try checkGrid(m)
        XCTAssertEqual(probe.events, read + read + read)
    }

    func testWindowDisplayManualOwnerSupersedesSlowReadAndKeepsReservation() async throws {
        let probe = WindowProbe(pauseAt: 2)
        let m = model(probe)
        m.mainWindow(visible: true)
        m.take(snapshot())
        try await waitFor(probe.paused)
        let manual = try XCTUnwrap(m.beginAssistantGrid())
        let other = WindowProbe()
        let task = try XCTUnwrap(manual.readDisplayForTesting(computer: "Desk", acquire: other.acquire,
                                                              capture: other.capture))
        let done = XCTestExpectation(description: "Manual owner published")
        Task {
            let result = await task.value
            XCTAssertTrue(result)
            done.fulfill()
        }
        try await waitFor(done)
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
        m.take(snapshot("replacement"))
        probe.resume.signal()
        try await finish(m.windowWorkForTesting)
        m.becameActive()
        m.take(snapshot())
        XCTAssertTrue(manual.current)
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertEqual(probe.events, ["origin", "discover"])
        XCTAssertEqual(other.events, read)
        try checkGrid(m, computer: "Desk")
    }

    func testWindowDisplayObserverCanReserveDuringPublication() async throws {
        let probe = WindowProbe(pauseAt: 3)
        let m = model(probe)
        m.mainWindow(visible: true)
        m.take(snapshot())
        try await waitFor(probe.paused)
        var manual: AssistantGridPublication?
        let observation = m.objectWillChange.first().sink { _ in manual = m.beginAssistantGrid() }
        defer { observation.cancel() }
        probe.resume.signal()
        try await finish(m.windowWorkForTesting)
        XCTAssertTrue(try XCTUnwrap(manual).current)
        XCTAssertNil(m.assistantGridInput)
        XCTAssertEqual(probe.events, read)
    }

    func testWindowDisplayWaitsForQuestionAndDoesNotInterruptRouteSheet() async throws {
        let probe = WindowProbe(pauseAt: 3)
        let m = model(probe)
        m.question = Questions.firstStart(m.l)
        m.mainWindow(visible: true)
        m.take(snapshot())
        m.becameActive()
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertEqual(m.question?.action, .start)
        m.question = nil
        m.take(snapshot())
        try await waitFor(probe.paused)
        let session = RouteSession(target: m.snapshot?.adoption, attempt: 0, read: 1, changes: 0)
        m.routeSession = session
        probe.resume.signal()
        try await finish(m.windowWorkForTesting)
        XCTAssertEqual(m.routeSession?.id, session.id)
        XCTAssertNil(m.assistantGridInput)
        m.routeSession = nil
        try checkGrid(m)
        XCTAssertEqual(probe.events, read)
    }

    func testWindowDisplayQuitRejectsLateRefresh() async throws {
        let probe = WindowProbe(pauseAt: 4)
        let m = model(probe)
        m.mainWindow(visible: true)
        m.take(snapshot())
        try await finish(m.windowWorkForTesting)
        try checkGrid(m)
        m.becameActive()
        try await waitFor(probe.paused)
        m.prepareToQuit()
        XCTAssertNil(m.assistantGridInput)
        probe.resume.signal()
        try await finish(m.windowWorkForTesting)
        m.take(snapshot())
        m.becameActive()
        XCTAssertNil(m.windowWorkForTesting)
        XCTAssertNil(m.assistantGridInput)
        XCTAssertEqual(probe.events, read + ["discover"])
    }

    func testWindowDisplayOutstandingWorkerDoesNotRetainModel() async throws {
        for stage in [2, 3] {
            let probe = WindowProbe(pauseAt: stage)
            var m: AppModel? = model(probe)
            weak var weakModel = m
            m?.mainWindow(visible: true)
            m?.take(snapshot())
            let work = try XCTUnwrap(m?.windowWorkForTesting)
            try await waitFor(probe.paused)
            m = nil
            XCTAssertNil(weakModel)
            probe.resume.signal()
            try await finish(work)
            XCTAssertEqual(probe.events, Array(read.prefix(stage)))
        }
    }
}
#endif
