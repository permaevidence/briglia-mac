#if DEBUG
import Foundation
import HostKit
import os
import XCTest
@testable import BrigliaUI

private enum Sample {
    static let path = "/synthetic/bin/cli-é"
    static let root = "/synthetic/data-é"
    static let installation = "local-é"
    static let hash = String(repeating: "bc", count: 20)
    static let adoption = Snapshot.AdoptionFacts(executable: path, dataRoot: root, hostedConsent: true,
                                                 hostedEstablished: true, permissionsPassed: "full", cliVersion: "1.0")

    static func line(_ revision: Int = 1, solo: Bool = false, pin: String = Sample.hash) -> Data {
        let main = #"{"character":"bree","generation":"00000000-0000-4000-8000-000000000001","id":"default","name_b64":"QnJlZQ=="}"#
        let work = #"{"character":"ginger","generation":"00000000-0000-4000-8000-000000000002","id":"work","name_b64":"V29yaw=="}"#
        let members = solo ? main : main + "," + work
        let json = #"{"members":[\#(members)],"ok":true,"responder_cdhash":"\#(pin)","revision":\#(revision),"schema":1}"#
        return Data((json + "\n").utf8)
    }
}

private final class Gate: Sendable {
    let entered = XCTestExpectation(description: "Worker paused")
    let resume = DispatchSemaphore(value: 0)

    func pause() {
        XCTAssertFalse(Thread.isMainThread)
        entered.fulfill()
        XCTAssertEqual(resume.wait(timeout: .now() + 40), .success)
    }
}

/// No path lookup, process, or code inspection. Each event is recorded
/// before calling the hook so a paused worker never holds the recorder lock.
private final class Probe: AssistantDisplayRead.Origin {
    enum Event: Sendable { case acquire, mainMatch, workerMatch, installed, capture, admitted, refused }
    typealias Reply = (status: Int32, output: Data)?
    let executable: String
    let dataRoot: String
    let installedCDHash: String
    private let image: String?
    private let hook: @Sendable (Event, Int) -> Bool
    private let reply: @Sendable (Int) -> Reply
    private let events = OSAllocatedUnfairLock(initialState: [Event]())
    let calls = OSAllocatedUnfairLock(initialState: [AssistantDisplayCapture.Call]())

    init(path: String = Sample.path, root: String = Sample.root, hash: String = Sample.hash,
         image: String? = Sample.hash, hook: @escaping @Sendable (Event, Int) -> Bool = { _, _ in true },
         reply: @escaping @Sendable (Int) -> Reply = { _ in (0, Sample.line()) }) {
        executable = path
        dataRoot = root
        installedCDHash = hash
        self.image = image
        self.hook = hook
        self.reply = reply
    }

    func count(_ event: Event) -> Int { events.withLock { $0.filter { $0 == event }.count } }

    private func record(_ event: Event) -> Bool {
        XCTAssertEqual(Thread.isMainThread, event == .mainMatch)
        events.withLock { $0.append(event) }
        return hook(event, count(event))
    }

    func matches(_ facts: Snapshot.AdoptionFacts?) -> Bool {
        XCTAssertEqual(facts, Sample.adoption)
        return record(Thread.isMainThread ? .mainMatch : .workerMatch)
    }

    func revalidate() -> Bool { record(.installed) }

    @MainActor
    func read(_ owner: AssistantGridPublication, id: String = Sample.installation,
              computer: String = "Desk") -> Task<Bool, Never>? {
        owner.readDisplayForTesting(installationID: id, computer: computer, acquire: { [self] in
            record(.acquire) ? self : nil
        }, capture: { [self] call, admit in
            calls.withLock { $0.append(call) }
            guard record(.capture) else { return nil }
            // Even a refused image can supply a convincing fake reply.
            _ = record(admit(image) ? .admitted : .refused)
            return reply(count(.capture))
        })
    }
}

@MainActor
final class AssistantDisplayReadTests: XCTestCase {
    private func model() -> AppModel {
        let m = AppModel(outside: AppOutside(
            send: { _, _ in XCTFail("Unexpected starter request") },
            cli: { _, _, _ in XCTFail("Unexpected solo CLI call") },
            updates: .inert, now: { Date(timeIntervalSince1970: 1000) }))
        let root = m.supportFolder
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        m.lang = .en
        m.background = .enabled
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        m.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(phones: []), own: true) {
            $0.adoption = Sample.adoption
        }
        m.mainWindow(visible: true)
        return m
    }

    private func waitFor(_ event: XCTestExpectation) async throws {
        let result = await XCTWaiter.fulfillment(of: [event], timeout: 30)
        XCTAssertEqual(result, .completed)
        if result != .completed { throw CancellationError() }
    }

    private func check(_ task: Task<Bool, Never>?, _ expected: Bool, line: UInt = #line) async throws {
        let work = try XCTUnwrap(task, line: line)
        let done = XCTestExpectation(description: "Display request returned")
        Task {
            let result = await work.value
            XCTAssertEqual(result, expected, line: line)
            done.fulfill()
        }
        defer { work.cancel() }
        try await waitFor(done)
    }

    func testDisplayReadExplicitEnvironmentStableRefreshAndDisabledGrid() async throws {
        let m = model()
        let owner = try XCTUnwrap(m.beginAssistantGrid())
        let probe = Probe()
        m.snapshot?.pass = 2
        XCTAssertNil(m.assistantGridInput)
        XCTAssertNil(probe.read(owner, id: " \n"))
        XCTAssertNil(probe.read(owner, computer: "\t "))
        XCTAssertEqual(probe.count(.acquire), 0)
        XCTAssertEqual(probe.count(.capture), 0)
        try await check(probe.read(owner), true)
        let input = try XCTUnwrap(m.assistantGridInput)
        let grid = input.snapshot
        XCTAssertEqual(grid.computer, "Desk")
        XCTAssertTrue(grid.installationID.utf8.elementsEqual(Sample.installation.utf8))
        XCTAssertEqual(grid.rows.map(\.name), ["Bree", "Work"])
        XCTAssertFalse(grid.canCreate || grid.canManagePhones)
        for row in grid.rows {
            XCTAssertEqual(row.state, .unavailable)
            XCTAssertFalse(row.canChooseProvider || row.canOpenSettings || row.canRetry)
            input.perform(.provider(row.id))
            input.perform(.settings(row.id))
            input.perform(.retry(row.id))
        }
        m.snapshot?.pass = 3
        m.mainWindow(visible: true)
        XCTAssertNil(m.routeSession)
        XCTAssertNil(m.question)
        XCTAssertEqual(probe.count(.capture), 1)
        try await check(probe.read(owner), true)
        XCTAssertFalse(m.assistantGridInput?.snapshot.publication === grid.publication)
        XCTAssertEqual(probe.count(.acquire), 1)
        XCTAssertEqual(probe.count(.installed), 6)
        XCTAssertEqual(probe.count(.workerMatch), 6)
        let calls = probe.calls.withLock { $0 }
        XCTAssertEqual(calls.count, 2)
        for call in calls {
            XCTAssertTrue(call.executable.utf8.elementsEqual(Sample.path.utf8))
            XCTAssertEqual(call.arguments, ["setup-api", "assistant-roster"])
            XCTAssertEqual(call.environment, m.cliEnvironment())
            XCTAssertNil(call.input)
            XCTAssertEqual(call.maxBytes, 16_384)
            XCTAssertEqual(call.limit, 15)
        }
    }

    func testDisplayReadSoloBaselineAndFailedCommandsKeepLastCompleteGrid() async throws {
        let m = model()
        let owner = try XCTUnwrap(m.beginAssistantGrid())
        let probe = Probe(reply: { attempt in
            switch attempt {
            case 1: return (0, Sample.line(2, solo: true))
            case 2: return (0, Sample.line(1))
            case 3: return (0, Sample.line(3))
            case 4: return nil
            case 5: return (1, Sample.line(4))
            case 6: return (0, Data("invalid\n".utf8))
            case 7: return (0, Sample.line(4, pin: String(repeating: "a", count: 40)))
            case 8: return (0, Sample.line(2))
            default: return (0, Sample.line(4))
            }
        })
        for _ in 1...2 {
            try await check(probe.read(owner), false)
            XCTAssertNil(m.assistantGridInput)
        }
        try await check(probe.read(owner), true)
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
        for _ in 4...8 {
            try await check(probe.read(owner), false)
            XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
        }
        try await check(probe.read(owner), true)
        XCTAssertEqual(probe.count(.capture), 9)
        XCTAssertEqual(probe.count(.acquire), 1)
    }

    func testDisplayReadMissingOrMismatchedInitialOriginPermanentlyClosesReservation() async throws {
        let m = model()
        for probe in [Probe(hook: { event, _ in event != .acquire }),
                      Probe(hook: { event, _ in event != .mainMatch }),
                      Probe(path: "/synthetic/bin/cli-e\u{301}"), Probe(root: "/synthetic/data-e\u{301}"),
                      Probe(hash: "")] {
            let owner = try XCTUnwrap(m.beginAssistantGrid())
            try await check(probe.read(owner), false)
            XCTAssertFalse(owner.current)
            XCTAssertNil(Probe().read(owner))
            XCTAssertEqual(probe.count(.acquire), 1)
            XCTAssertEqual(probe.count(.capture), 0)
            XCTAssertNil(m.assistantGridInput)
        }
    }

    func testDisplayReadRejectsMissingOrWrongChildImageDespiteGoodReply() async throws {
        let m = model()
        for hash in [nil, String(repeating: "a", count: 40)] {
            let owner = try XCTUnwrap(m.beginAssistantGrid())
            let probe = Probe(image: hash)
            try await check(probe.read(owner), false)
            XCTAssertEqual(probe.count(.capture), 1)
            XCTAssertEqual(probe.count(.admitted), 0)
            XCTAssertNil(m.assistantGridInput)
        }
    }

    func testDisplayReadLossAtEachWorkerGateRevokesEvenAfterRestoration() async throws {
        let m = model()
        for event in [Probe.Event.installed, .workerMatch] {
            for stage in 1...3 {
                let owner = try XCTUnwrap(m.beginAssistantGrid())
                // Exactly one failed observation. Every later check would succeed.
                let probe = Probe(hook: { seen, index in seen != event || index != 3 + stage })
                try await check(probe.read(owner), true)
                XCTAssertNotNil(m.assistantGridInput)
                try await check(probe.read(owner), false)
                XCTAssertFalse(owner.current)
                XCTAssertNil(m.assistantGridInput)
                XCTAssertNil(probe.read(owner))
                XCTAssertEqual(probe.count(.acquire), 1)
                XCTAssertEqual(probe.count(.capture), stage == 1 ? 1 : 2)
                XCTAssertEqual(probe.count(.admitted), stage == 3 ? 2 : 1)
            }
        }
    }

    func testDisplayReadCommandFailureDoesNotMaskReturnLoss() async throws {
        let m = model()
        let owner = try XCTUnwrap(m.beginAssistantGrid())
        let probe = Probe(hook: { event, index in event != .installed || index != 6 },
                          reply: { ($0 == 1 ? 0 : 1, Sample.line()) })
        try await check(probe.read(owner), true)
        try await check(probe.read(owner), false)
        XCTAssertFalse(owner.current)
        XCTAssertNil(m.assistantGridInput)
    }

    func testDisplayReadWorkerLossClosesPublicationBeforeCaptureReturns() async throws {
        let m = model()
        let owner = try XCTUnwrap(m.beginAssistantGrid())
        let gate = Gate()
        let probe = Probe(hook: { event, index in
            if event == .refused { gate.pause() }
            return event != .installed || index != 5
        })
        try await check(probe.read(owner), true)
        XCTAssertNotNil(m.assistantGridInput)
        let task = try XCTUnwrap(probe.read(owner))
        try await waitFor(gate.entered)
        XCTAssertFalse(owner.current)
        XCTAssertNil(m.assistantGridInput)
        XCTAssertNil(probe.read(owner))
        gate.resume.signal()
        try await check(task, false)
        XCTAssertEqual(probe.count(.acquire), 1)
        XCTAssertEqual(probe.count(.capture), 2)
    }

    func testDisplayReadLaunchOrImageFailureStillChecksOriginOnReturn() async throws {
        let m = model()
        for launch in [false, true] {
            let owner = try XCTUnwrap(m.beginAssistantGrid())
            let probe = Probe(image: nil, hook: { event, index in
                if event == .capture { return launch }
                return event != .installed || index != 2
            })
            try await check(probe.read(owner), false)
            XCTAssertEqual(probe.count(.installed), 2)
            XCTAssertEqual(probe.count(.admitted), 0)
            XCTAssertFalse(owner.current)
            XCTAssertNil(m.assistantGridInput)
        }
    }

    func testDisplayReadCannotReplaceScopeSourceOrBinding() async throws {
        let m = model()
        let owner = try XCTUnwrap(m.beginAssistantGrid())
        let gate = Gate()
        let first = Probe(hook: { event, _ in
            if event == .acquire { gate.pause() }
            return true
        })
        let other = Probe()
        func exclusive() {
            XCTAssertNil(other.read(owner, id: "local-e\u{301}"))
            XCTAssertNil(other.read(owner, computer: "Other"))
            XCTAssertNil(owner.nextDisplayRead())
            XCTAssertFalse(owner.bindDisplayOnly(adoptedExecutable: Sample.path, expectedCDHash: Sample.hash,
                                                 installationID: Sample.installation, computer: "Desk"))
        }
        let task = try XCTUnwrap(first.read(owner))
        try await waitFor(gate.entered)
        exclusive()
        gate.resume.signal()
        try await check(task, true)
        exclusive()
        try await check(other.read(owner), true)
        XCTAssertEqual(first.count(.acquire), 1)
        XCTAssertEqual(first.count(.capture), 2)
        XCTAssertEqual(other.count(.acquire), 0)
        XCTAssertEqual(other.count(.capture), 0)
        let manual = try XCTUnwrap(m.beginAssistantGrid())
        XCTAssertTrue(manual.bindDisplayOnly(adoptedExecutable: Sample.path, expectedCDHash: Sample.hash,
                                             installationID: Sample.installation, computer: "Desk"))
        XCTAssertNil(other.read(manual))
        XCTAssertEqual(other.count(.acquire), 0)
    }

    func testDisplayReadCancellationAndOverlapHoldSlotThroughWorkerReturn() async throws {
        let m = model()
        for event in [Probe.Event.acquire, .installed, .capture, .admitted] {
            for cancel in [false, true] {
                let owner = try XCTUnwrap(m.beginAssistantGrid())
                let gate = Gate()
                let probe = Probe(hook: { seen, index in
                    if seen == event && index == 1 { gate.pause() }
                    return true
                })
                let task = try XCTUnwrap(probe.read(owner))
                try await waitFor(gate.entered)
                if cancel {
                    task.cancel()
                } else {
                    XCTAssertNil(probe.read(owner))
                    XCTAssertNil(probe.read(owner))
                }
                XCTAssertTrue(task.isCancelled)
                gate.resume.signal()
                try await check(task, false)
                XCTAssertNil(m.assistantGridInput)
                XCTAssertEqual(probe.count(.capture), event == .acquire || event == .installed ? 0 : 1)
                XCTAssertEqual(probe.count(.admitted), event == .admitted ? 1 : 0)
                try await check(probe.read(owner), true)
                XCTAssertEqual(probe.count(.acquire), 1)
            }
        }
    }

    func testDisplayReadEarlyCancellationAndFinalMainActorGate() async throws {
        let m = model()
        let early = Probe()
        let reserved = try XCTUnwrap(m.beginAssistantGrid())
        let task = try XCTUnwrap(early.read(reserved))
        task.cancel()
        try await check(task, false)
        XCTAssertEqual(early.count(.acquire), 0)
        XCTAssertEqual(early.count(.capture), 0)

        for cancel in [false, true] {
            let owner = try XCTUnwrap(m.beginAssistantGrid())
            let returned = OSAllocatedUnfairLock(initialState: false)
            let probe = Probe(hook: { event, index in
                if event == .workerMatch && index == 3 { returned.withLock { $0 = true } }
                // The worker has passed all three gates. Invalidate only
                // when the main actor checks the answer before publication.
                guard event == .mainMatch, returned.withLock({ $0 }) else { return true }
                if cancel { withUnsafeCurrentTask { $0?.cancel() } }
                return cancel
            })
            try await check(probe.read(owner), false)
            XCTAssertEqual(probe.count(.installed), 3)
            XCTAssertEqual(owner.current, cancel)
            XCTAssertNil(m.assistantGridInput)
        }
    }

    func testDisplayReadCloseReplacementSetupOrAdoptionChangeWhileSuspended() async throws {
        let losses: [(AppModel) -> Void] = [
            { $0.mainWindow(visible: false) }, { _ = $0.beginAssistantGrid() },
            { $0.onboarding.setupCompleted = false }, { $0.snapshot?.adoption = nil },
            { $0.snapshot?.adoption?.executable = "/synthetic/bin/cli-e\u{301}" },
            { $0.snapshot?.adoption?.dataRoot = "/synthetic/data-e\u{301}" }
        ]
        for event in [Probe.Event.acquire, .admitted] {
            for lose in losses {
                let m = model()
                let owner = try XCTUnwrap(m.beginAssistantGrid())
                let original = m.snapshot
                let gate = Gate()
                let probe = Probe(hook: { seen, _ in
                    if seen == event { gate.pause() }
                    return true
                })
                let task = try XCTUnwrap(probe.read(owner))
                try await waitFor(gate.entered)
                lose(m)
                XCTAssertFalse(owner.current)
                m.snapshot = original
                m.onboarding.setupCompleted = true
                m.mainWindow(visible: true)
                let fresh = try XCTUnwrap(m.beginAssistantGrid())
                try await check(Probe().read(fresh), true)
                let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
                gate.resume.signal()
                try await check(task, false)
                XCTAssertNil(probe.read(owner))
                XCTAssertEqual(probe.count(.capture), event == .acquire ? 0 : 1)
                XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
            }
        }
    }

    func testDisplayReadSuspensionsDoNotRetainModelOrPublication() async throws {
        for event in [Probe.Event.acquire, .capture] {
            var m: AppModel? = model()
            var owner = try XCTUnwrap(m).beginAssistantGrid()
            weak var weakModel = m
            weak var weakOwner = owner
            let gate = Gate()
            let probe = Probe(hook: { seen, _ in
                if seen == event { gate.pause() }
                return true
            })
            let task = try XCTUnwrap(probe.read(XCTUnwrap(owner)))
            try await waitFor(gate.entered)
            owner = nil
            m = nil
            XCTAssertNil(weakModel)
            XCTAssertNil(weakOwner)
            gate.resume.signal()
            try await check(task, false)
            XCTAssertEqual(probe.count(.admitted), 0)
        }
    }
}
#endif
