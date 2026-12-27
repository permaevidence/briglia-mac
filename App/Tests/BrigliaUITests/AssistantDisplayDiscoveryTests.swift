#if DEBUG
import Foundation
import HostKit
import os
import XCTest
@testable import BrigliaUI

private enum Sample {
    static let path = "/synthetic/bin/cli-é"
    static let root = "/synthetic/data-é"
    static let hash = String(repeating: "bc", count: 20)
    static let otherHash = String(repeating: "ab", count: 20)
    static let main = "abcdef00-0000-4000-8000-000000000001"
    static let other = "abcdef00-0000-4000-8000-000000000003"
    static let adoption = Snapshot.AdoptionFacts(executable: path, dataRoot: root, hostedConsent: true,
                                                 hostedEstablished: true, permissionsPassed: "full", cliVersion: "1.0")
    static let offer = #"{"ok":true,"host_api":1,"data_root":"\#(root)","responder_cdhash":"\#(hash)","assistants":{"display_roster_api":1,"runner_api":1,"registry":true,"main_generation":"\#(main)","has_extras":true,"other":42},"display":{"assistant_name":"Ignored"}}"#
    static let old = offer.replacingOccurrences(of: #""display_roster_api":1,"#, with: "")

    static func discover(_ text: String = Sample.offer) -> Data { Data((text + "\n").utf8) }

    static func roster(_ revision: Int = 1, generation: String = Sample.main, solo: Bool = false) -> Data {
        let first = #"{"character":"bree","generation":"\#(generation)","id":"default","name_b64":"QnJlZQ=="}"#
        let work = #"{"character":"ginger","generation":"abcdef00-0000-4000-8000-000000000002","id":"work","name_b64":"V29yaw=="}"#
        let members = solo ? first : first + "," + work
        let line = #"{"members":[\#(members)],"ok":true,"responder_cdhash":"\#(hash)","revision":\#(revision),"schema":1}"#
        return Data((line + "\n").utf8)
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

private final class Probe: AssistantDisplayRead.Origin {
    enum Event: Sendable { case acquire, mainMatch, workerMatch, installed, capture, accepted, refused }
    typealias Reply = (status: Int32, output: Data)?
    let executable = Sample.path
    let dataRoot = Sample.root
    let installedCDHash = Sample.hash
    private let events = OSAllocatedUnfairLock(initialState: [Event]())
    private let log = OSAllocatedUnfairLock(initialState: [AssistantDisplayCapture.Call]())
    private let hook: @Sendable (Event, Int) -> Bool
    private let images: @Sendable (Int) -> [String?]
    private let reply: @Sendable (Int, Bool) -> Reply

    init(hook: @escaping @Sendable (Event, Int) -> Bool = { _, _ in true },
         images: @escaping @Sendable (Int) -> [String?] = { _ in [Sample.hash] },
         reply: @escaping @Sendable (Int, Bool) -> Reply = { _, discover in
             (0, discover ? Sample.discover() : Sample.roster())
         }) {
        self.hook = hook
        self.images = images
        self.reply = reply
    }

    var calls: [AssistantDisplayCapture.Call] { log.withLock { $0 } }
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
    func read(_ owner: AssistantGridPublication, computer: String = "Desk", explicit: String? = nil)
        -> Task<Bool, Never>? {
        let acquire: @Sendable () -> (any AssistantDisplayRead.Origin)? = { [self] in
            record(.acquire) ? self : nil
        }
        let capture: AssistantDisplayCapture.Capture = { [self] call, admit in
            let index = log.withLock { calls in
                calls.append(call)
                return calls.count
            }
            guard record(.capture) else { return nil }
            for image in images(index) {
                _ = record(admit(image) ? .accepted : .refused)
            }
            // Even a refused child supplies plausible stdout.
            return reply(index, call.arguments == ["setup-api", "discover"])
        }
        if let explicit {
            return owner.readDisplayForTesting(installationID: explicit, computer: computer,
                                               acquire: acquire, capture: capture)
        }
        return owner.readDisplayForTesting(computer: computer, acquire: acquire, capture: capture)
    }
}

@MainActor
final class AssistantDisplayDiscoveryTests: XCTestCase {
    private func model() -> AppModel {
        let m = AppModel(outside: AppOutside(
            send: { _, _ in XCTFail("Unexpected starter request") },
            cli: { _, _, _ in XCTFail("Unexpected solo CLI call") },
            updates: .inert, now: { Date(timeIntervalSince1970: 1000) }))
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

    func testDisplayDiscoveryExplicitReadRefreshAndDisabledControls() async throws {
        let m = model()
        let owner = try XCTUnwrap(m.beginAssistantGrid())
        let probe = Probe()
        let other = Probe()
        XCTAssertNil(probe.read(owner, computer: " \t"))
        m.snapshot?.pass = 2
        XCTAssertTrue(probe.calls.isEmpty)
        try await check(probe.read(owner), true)
        let input = try XCTUnwrap(m.assistantGridInput)
        let grid = input.snapshot
        XCTAssertEqual(grid.computer, "Desk")
        XCTAssertEqual(grid.installationID, Sample.main)
        XCTAssertEqual(grid.rows.map(\.name), ["Bree", "Work"])
        XCTAssertFalse(grid.canCreate || grid.canManagePhones)
        input.perform(.newAssistant(installationID: Sample.main))
        input.perform(.phones(installationID: Sample.main))
        for row in grid.rows {
            XCTAssertEqual(row.id.installationID, Sample.main)
            XCTAssertEqual(row.state, .unavailable)
            XCTAssertFalse(row.canChooseProvider || row.canOpenSettings || row.canRetry)
            input.perform(.settings(row.id))
            input.perform(.provider(row.id))
            input.perform(.retry(row.id))
        }
        XCTAssertNil(m.routeSession)
        XCTAssertNil(m.question)
        XCTAssertNil(other.read(owner, computer: "Elsewhere"))
        XCTAssertNil(other.read(owner, explicit: Sample.main))
        XCTAssertNil(owner.nextDisplayRead())
        XCTAssertFalse(owner.bindDisplayOnly(adoptedExecutable: Sample.path, expectedCDHash: Sample.hash,
                                             installationID: Sample.main, computer: "Desk"))
        try await check(other.read(owner), true)
        let refreshed = try XCTUnwrap(m.assistantGridInput)
        XCTAssertFalse(refreshed.snapshot.publication === grid.publication)
        XCTAssertEqual(other.count(.acquire), 0)
        XCTAssertTrue(other.calls.isEmpty)
        XCTAssertEqual(probe.count(.acquire), 1)
        XCTAssertEqual(probe.count(.installed), 12)
        XCTAssertEqual(probe.count(.workerMatch), 12)
        XCTAssertEqual(probe.count(.accepted), 4)
        XCTAssertEqual(probe.calls.count, 4)
        for (index, call) in probe.calls.enumerated() {
            let discover = index.isMultiple(of: 2)
            XCTAssertEqual(call.executable, Sample.path)
            XCTAssertEqual(call.arguments, ["setup-api", discover ? "discover" : "assistant-roster"])
            XCTAssertEqual(call.environment, m.cliEnvironment())
            XCTAssertNil(call.environment["BRIGLIA_HOST_FEATURES"])
            XCTAssertNil(call.input)
            XCTAssertEqual(call.maxBytes, discover ? 1 << 20 : 16_384)
            XCTAssertEqual(call.limit, discover ? 10 : 15)
        }
    }

    func testDisplayDiscoveryExplicitIDRemainsIndependent() async throws {
        let m = model()
        let owner = try XCTUnwrap(m.beginAssistantGrid())
        let probe = Probe(reply: { index, _ in (0, Sample.roster(index, generation: Sample.other, solo: index == 2)) })
        try await check(probe.read(owner, explicit: Sample.main), true)
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
        XCTAssertNil(probe.read(owner))
        try await check(probe.read(owner, explicit: Sample.main), false)
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
        XCTAssertEqual(probe.calls.map(\.arguments), Array(repeating: ["setup-api", "assistant-roster"], count: 2))
    }

    func testDisplayDiscoveryParserRequiresValidIndependentFactsAndBoundedSuccess() throws {
        let valid = Sample.discover()
        func parse(_ bytes: Data, status: Int32 = 0, hash: String = Sample.hash,
                   root: String = Sample.root) -> AssistantDisplayDiscovery? {
            AssistantDisplayDiscovery(output: bytes, status: status, expectedCDHash: hash, dataRoot: root)
        }
        let full = valid + Data(repeating: 32, count: (1 << 20) - valid.count)
        XCTAssertEqual(try XCTUnwrap(parse(full)).mainGeneration, Sample.main)
        XCTAssertNil(parse(full + Data([32])))
        XCTAssertNil(parse(valid, status: 1))
        for hash in [Sample.hash.uppercased(), String(Sample.hash.dropLast()), String(repeating: "g", count: 40)] {
            let reply = Sample.offer.replacingOccurrences(of: Sample.hash, with: hash)
            XCTAssertNil(parse(Sample.discover(reply), hash: hash))
        }
        for root in ["", "relative", "/synthetic/../data"] {
            let reply = Sample.offer.replacingOccurrences(of: Sample.root, with: root)
            XCTAssertNil(parse(Sample.discover(reply), root: root))
        }
    }

    func testDisplayDiscoveryOldAndMalformedRepliesNeverReadRoster() async throws {
        let m = model()
        let replacements = [
            (#""ok":true"#, #""ok":1"#), (#""ok":true"#, #""ok":false"#),
            (#""ok":true"#, #""ok":true,"error":{}"#), (#""ok":true"#, #""ok":true,"refused":true"#),
            (#""host_api":1"#, #""host_api":true"#), (#""host_api":1"#, #""host_api":2"#),
            (#""host_api":1"#, #""host_api":1.0"#), (#""host_api":1"#, #""host_api":1,"host_api":1"#),
            (Sample.hash, Sample.otherHash), (Sample.hash, Sample.hash.uppercased()), (Sample.hash, ""),
            (Sample.root, "/synthetic/data-e\u{301}"), (Sample.root, "/other"),
            ("assistants", "other_field"), ("display_roster_api", "other_api"),
            (#""display_roster_api":1"#, #""display_roster_api":true"#),
            (#""display_roster_api":1"#, #""display_roster_api":1e0"#),
            (#""display_roster_api":1"#, #""display_roster_api":2"#),
            (#""display_roster_api":1"#, #""display_roster_api":1,"display_roster_\u0061pi":1"#),
            (#""runner_api":1"#, #""runner_api":true"#), (#""runner_api":1"#, #""runner_api":1.0"#),
            (#""runner_api":1"#, #""runner_api":2"#), ("runner_api", "missing_runner"),
            (#""registry":true"#, #""registry":1"#), (#""registry":true"#, #""registry":false"#),
            ("registry", "missing_registry"), ("main_generation", "missing_main"),
            (Sample.main, Sample.main.uppercased()), (Sample.main, "invalid"),
            (#""has_extras":true"#, #""has_extras":0"#), (#""has_extras":true"#, #""has_extras":null"#),
            (#""has_extras":true"#, #""has_extras":"not_known""#), ("has_extras", "missing_extras")
        ]
        let valid = Sample.discover()
        var invalid = [Sample.discover(Sample.old), valid + valid, Data(), valid + Data(repeating: 32, count: 1 << 20)]
        for (key, value) in replacements {
            let bytes = Sample.discover(Sample.offer.replacingOccurrences(of: key, with: value))
            XCTAssertNotEqual(bytes, valid)
            invalid.append(bytes)
        }
        for bytes in invalid {
            let owner = try XCTUnwrap(m.beginAssistantGrid())
            let probe = Probe(reply: { _, _ in (0, bytes) })
            try await check(probe.read(owner), false)
            XCTAssertFalse(owner.current)
            XCTAssertNil(m.assistantGridInput)
            XCTAssertNil(probe.read(owner))
            XCTAssertEqual(probe.calls.map(\.arguments), [["setup-api", "discover"]])
        }
    }

    func testDisplayDiscoveryLossOrChangeAfterPublicationRetiresOwner() async throws {
        let m = model()
        let failures: [Probe.Reply] = [
            nil, (1, Sample.discover()), (0, Sample.discover(Sample.old)),
            (0, Sample.discover(Sample.offer.replacingOccurrences(of: Sample.main, with: Sample.other))),
            (0, Sample.discover(Sample.offer.replacingOccurrences(of: Sample.hash, with: Sample.otherHash))),
            (0, Sample.discover(Sample.offer.replacingOccurrences(of: Sample.root, with: "/other")))
        ]
        for failure in failures {
            let owner = try XCTUnwrap(m.beginAssistantGrid())
            let probe = Probe(reply: { index, discover in
                if index == 3 { return failure }
                return (0, discover ? Sample.discover() : Sample.roster())
            })
            try await check(probe.read(owner), true)
            XCTAssertNotNil(m.assistantGridInput)
            try await check(probe.read(owner), false)
            XCTAssertFalse(owner.current)
            XCTAssertNil(m.assistantGridInput)
            XCTAssertNil(probe.read(owner))
            XCTAssertEqual(probe.calls.count, 3)
        }
    }

    func testDisplayDiscoveryMismatchedMainEvenOnStaleOrSoloRosterRevokes() async throws {
        let m = model()
        for prior in [false, true] {
            for solo in [false, true] {
                let owner = try XCTUnwrap(m.beginAssistantGrid())
                let probe = Probe(reply: { index, discover in
                    if discover { return (0, Sample.discover()) }
                    if prior && index == 2 { return (0, Sample.roster(5)) }
                    return (0, Sample.roster(1, generation: Sample.other, solo: solo))
                })
                if prior { try await check(probe.read(owner), true) }
                try await check(probe.read(owner), false)
                XCTAssertFalse(owner.current)
                XCTAssertNil(m.assistantGridInput)
                XCTAssertNil(probe.read(owner))
            }
        }
    }

    func testDisplayDiscoverySoloBaselineAndReturnToOriginalUI() async throws {
        let m = model()
        let owner = try XCTUnwrap(m.beginAssistantGrid())
        let solo = Sample.offer.replacingOccurrences(of: #""has_extras":true"#, with: #""has_extras":false"#)
        let probe = Probe(reply: { index, discover in
            if discover { return (0, Sample.discover(index == 1 || index == 7 ? solo : Sample.offer)) }
            switch index {
            case 2: return (0, Sample.roster(2, solo: true))
            case 4: return (0, Sample.roster(1))
            case 6: return (0, Sample.roster(3))
            default: return (0, Sample.roster(4, solo: true))
            }
        })
        for _ in 1...2 {
            try await check(probe.read(owner), false)
            XCTAssertTrue(owner.current)
            XCTAssertNil(m.assistantGridInput)
        }
        try await check(probe.read(owner), true)
        XCTAssertNotNil(m.assistantGridInput)
        try await check(probe.read(owner), false)
        XCTAssertNil(m.assistantGridInput)
        XCTAssertEqual(probe.calls.count, 8)
    }

    func testDisplayDiscoveryRosterFailuresPreserveScopeAndLastCompleteGrid() async throws {
        let m = model()
        let owner = try XCTUnwrap(m.beginAssistantGrid())
        let probe = Probe(reply: { index, discover in
            if discover { return (0, Sample.discover()) }
            switch index {
            case 2: return (0, Sample.roster(3))
            case 4: return nil
            case 6: return (1, Sample.roster(5))
            case 8: return (0, Data("invalid\n".utf8))
            case 10: return (0, Sample.roster(2))
            default: return (0, Sample.roster(4))
            }
        })
        try await check(probe.read(owner), true)
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
        for _ in 1...4 {
            try await check(probe.read(owner), false)
            XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
        }
        try await check(probe.read(owner), true)
        XCTAssertFalse(m.assistantGridInput?.snapshot.publication === shown)
        XCTAssertEqual(probe.calls.count, 12)
        let fresh = try XCTUnwrap(m.beginAssistantGrid())
        let changed = Probe(reply: { index, _ in
            if index == 1 { return (0, Sample.discover()) }
            if index == 2 { return nil }
            return (0, Sample.discover(Sample.offer.replacingOccurrences(of: Sample.main, with: Sample.other)))
        })
        try await check(changed.read(fresh), false)
        XCTAssertTrue(fresh.current)
        try await check(changed.read(fresh), false)
        XCTAssertFalse(fresh.current)
        XCTAssertEqual(changed.calls.count, 3)
    }

    func testDisplayDiscoveryBothCommandsRequireOneMatchingSuspendedChild() async throws {
        let m = model()
        let invalid: [[String?]] = [[], [nil], [Sample.otherHash], [Sample.hash, Sample.hash]]
        for command in 1...2 {
            for children in invalid {
                let owner = try XCTUnwrap(m.beginAssistantGrid())
                let probe = Probe(images: { $0 == command ? children : [Sample.hash] })
                try await check(probe.read(owner), false)
                XCTAssertEqual(probe.calls.count, command)
                XCTAssertNil(m.assistantGridInput)
                if command == 1 { XCTAssertFalse(owner.current) }
            }
        }
    }

    func testDisplayDiscoveryOriginLossAtEveryWorkerCheckClearsDisplay() async throws {
        let m = model()
        for event in [Probe.Event.installed, .workerMatch] {
            for stage in 1...6 {
                let owner = try XCTUnwrap(m.beginAssistantGrid())
                let probe = Probe(hook: { seen, index in seen != event || index != 6 + stage })
                try await check(probe.read(owner), true)
                try await check(probe.read(owner), false)
                XCTAssertFalse(owner.current)
                XCTAssertNil(m.assistantGridInput)
                XCTAssertNil(probe.read(owner))
                XCTAssertEqual(probe.count(.acquire), 1)
                XCTAssertEqual(probe.calls.count, 2 + (stage + 1) / 3)
            }
        }
    }

    func testDisplayDiscoveryMainActorLossOrCancellationBetweenCommandsAndBeforePublishing() async throws {
        let m = model()
        for stage in [2, 3] {
            for cancel in [false, true] {
                let owner = try XCTUnwrap(m.beginAssistantGrid())
                let probe = Probe(hook: { event, index in
                    guard event == .mainMatch, index == stage else { return true }
                    if cancel { withUnsafeCurrentTask { $0?.cancel() } }
                    return cancel
                })
                try await check(probe.read(owner), false)
                XCTAssertEqual(probe.calls.count, stage - 1)
                XCTAssertNil(m.assistantGridInput)
                XCTAssertEqual(owner.current, cancel)
                if cancel {
                    try await check(probe.read(owner), true)
                    XCTAssertEqual(probe.count(.acquire), 1)
                }
            }
        }
    }

    func testDisplayDiscoveryOverlapAndCancellationHoldOneSlotThroughBothCommands() async throws {
        let m = model()
        let pauses: [(Probe.Event, Int)] = [
            (.acquire, 1), (.capture, 1), (.accepted, 1), (.installed, 4), (.capture, 2), (.accepted, 2)
        ]
        for (event, stage) in pauses {
            for cancel in [false, true] {
                let owner = try XCTUnwrap(m.beginAssistantGrid())
                let gate = Gate()
                let probe = Probe(hook: { seen, index in
                    if event == seen && index == stage { gate.pause() }
                    return true
                })
                let task = try XCTUnwrap(probe.read(owner))
                try await waitFor(gate.entered)
                XCTAssertNil(probe.read(owner, explicit: Sample.main))
                XCTAssertFalse(task.isCancelled)
                if cancel { task.cancel() } else { XCTAssertNil(probe.read(owner)) }
                XCTAssertTrue(task.isCancelled)
                XCTAssertNil(probe.read(owner))
                gate.resume.signal()
                try await check(task, false)
                XCTAssertNil(m.assistantGridInput)
                XCTAssertEqual(probe.calls.count, event == .acquire ? 0 : (event == .installed ? 1 : stage))
                try await check(probe.read(owner), true)
                XCTAssertEqual(probe.count(.acquire), 1)
                XCTAssertEqual(probe.calls.suffix(2).map(\.arguments),
                               [["setup-api", "discover"], ["setup-api", "assistant-roster"]])
            }
        }
    }

    func testDisplayDiscoveryCancelledRosterCannotChangeScopeOrBaseline() async throws {
        let m = model()
        for change in [false, true] {
            let owner = try XCTUnwrap(m.beginAssistantGrid())
            let gate = Gate()
            let probe = Probe(hook: { event, index in
                if event == .accepted && index == 2 { gate.pause() }
                return true
            }, reply: { index, discover in
                if discover {
                    let main = change && index == 3 ? Sample.other : Sample.main
                    return (0, Sample.discover(Sample.offer.replacingOccurrences(of: Sample.main, with: main)))
                }
                return (0, Sample.roster(index == 2 ? 10 : 1))
            })
            let task = try XCTUnwrap(probe.read(owner))
            try await waitFor(gate.entered)
            task.cancel()
            gate.resume.signal()
            try await check(task, false)
            try await check(probe.read(owner), !change)
            XCTAssertEqual(owner.current, !change)
            XCTAssertEqual(probe.calls.count, change ? 3 : 4)
            XCTAssertEqual(m.assistantGridInput != nil, !change)
        }
    }

    func testDisplayDiscoveryReplacementWhileEitherChildRunsCannotDisplaceNewGrid() async throws {
        let m = model()
        for stage in 1...2 {
            let old = try XCTUnwrap(m.beginAssistantGrid())
            let gate = Gate()
            let probe = Probe(hook: { event, index in
                if event == .accepted && index == stage { gate.pause() }
                return true
            })
            let task = try XCTUnwrap(probe.read(old))
            try await waitFor(gate.entered)
            let fresh = try XCTUnwrap(m.beginAssistantGrid())
            try await check(Probe().read(fresh), true)
            let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
            gate.resume.signal()
            try await check(task, false)
            XCTAssertEqual(probe.calls.count, stage)
            XCTAssertNil(probe.read(old))
            XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
        }
    }

    func testDisplayDiscoveryNeitherSuspensionRetainsOwnerOrModel() async throws {
        for stage in 1...2 {
            var m: AppModel? = model()
            var owner = try XCTUnwrap(m).beginAssistantGrid()
            weak var weakModel = m
            weak var weakOwner = owner
            let gate = Gate()
            let probe = Probe(hook: { event, index in
                if event == .capture && index == stage { gate.pause() }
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
            XCTAssertEqual(probe.count(.accepted), stage - 1)
        }
    }
}
#endif
