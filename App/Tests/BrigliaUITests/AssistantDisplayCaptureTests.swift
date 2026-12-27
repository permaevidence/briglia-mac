import Foundation
import HostKit
import os
import XCTest
@testable import BrigliaUI

private typealias Adapter = AssistantDisplayCapture
private typealias Evidence = AssistantDisplayRoster.Evidence

private enum Sample {
    static let path = "/synthetic/bin/cli-é"
    static let installation = "desk-é"
    static let hash = String(repeating: "a1", count: 20)
    static let other = String(repeating: "b2", count: 20)
    static let adoption = Snapshot.AdoptionFacts(executable: path, dataRoot: "/synthetic/data-é",
                                                  hostedConsent: true, hostedEstablished: true,
                                                  permissionsPassed: "full", cliVersion: "1.0")
    static let evidence = Evidence(adoption: adoption, installationID: installation, installedCDHash: hash)
    static let environment: [String: String] = {
        var env = ["HOME": "/synthetic", "USER": "test", "LOGNAME": "test", "TMPDIR": "/synthetic/tmp/",
                   "LANG": "en_US.UTF-8", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "BRIGLIA_HOST": "mac-app/1"]
        #if LAB
        for (key, value) in Flavor.privateRoots(home: URL(fileURLWithPath: "/synthetic", isDirectory: true)) {
            env[key] = value
        }
        #endif
        return env
    }()

    static func line(solo: Bool = false, revision: Int = 1, generation: Int = 2, pin: String = Sample.hash) -> Data {
        let main = #"{"character":"bree","generation":"00000000-0000-4000-8000-000000000001","id":"default","name_b64":"QnJlZQ=="}"#
        let work = #"{"character":"ginger","generation":"00000000-0000-4000-8000-00000000000\#(generation)","id":"work","name_b64":"V29yaw=="}"#
        let members = solo ? main : main + "," + work
        let json = #"{"members":[\#(members)],"ok":true,"responder_cdhash":"\#(pin)","revision":\#(revision),"schema":1}"#
        return Data((json + "\n").utf8)
    }

    static let capture = AssistantDisplayRoster.Capture(executable: path, processCDHash: hash, profileID: "default",
                                                        arguments: ["setup-api", "assistant-roster"], input: nil,
                                                        status: 0, output: line())
}

private final class DisplaySource: Adapter.Source {
    typealias Observation = (generation: Adapter.Generation, evidence: Evidence)
    private let sample: @Sendable (Int, Adapter.Generation) -> Observation?
    let generation = Adapter.Generation()
    let reads = OSAllocatedUnfairLock(initialState: [Bool]())

    init(sample: @escaping @Sendable (Int, Adapter.Generation) -> Observation? = { _, id in (id, Sample.evidence) }) {
        self.sample = sample
    }

    func current() -> Observation? {
        let index = reads.withLock { threads in
            threads.append(Thread.isMainThread)
            return threads.count
        }
        return sample(index, generation)
    }

    func adapter(environment: [String: String] = Sample.environment,
                 installed: @escaping Adapter.Installed = { _ in Sample.hash },
                 capture: @escaping Adapter.Capture = { _, admit in
                     guard admit(Sample.hash) else { return nil }
                     return (0, Sample.line())
                 }) -> Adapter {
        Adapter(cliEnvironment: environment, source: self, generation: generation, installed: { call in
            XCTAssertFalse(Thread.isMainThread)
            return installed(call)
        }, capture: { call, admit in
            XCTAssertFalse(Thread.isMainThread)
            return capture(call, admit)
        })
    }
}

private final class DisplayGate: Sendable {
    let entered = XCTestExpectation(description: "Worker paused")
    let resume = DispatchSemaphore(value: 0)

    func pause() {
        entered.fulfill()
        XCTAssertEqual(resume.wait(timeout: .now() + 40), .success)
    }
}

@MainActor
final class AssistantDisplayCaptureTests: XCTestCase {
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

    private func bind(_ m: AppModel) throws -> AssistantGridPublication {
        let owner = try XCTUnwrap(m.beginAssistantGrid())
        XCTAssertTrue(owner.bindDisplayOnly(adoptedExecutable: Sample.path, expectedCDHash: Sample.hash,
                                            installationID: Sample.installation, computer: "Desk"))
        return owner
    }

    private func waitFor(_ event: XCTestExpectation) async throws {
        let result = await XCTWaiter.fulfillment(of: [event], timeout: 30)
        XCTAssertEqual(result, .completed)
        if result != .completed { throw CancellationError() }
    }

    private func check(_ task: Task<Bool, Never>?, _ expected: Bool, line: UInt = #line) async throws {
        let work = try XCTUnwrap(task, line: line)
        let done = XCTestExpectation(description: "Read returned")
        Task {
            let result = await work.value
            XCTAssertEqual(result, expected, line: line)
            done.fulfill()
        }
        defer { work.cancel() }
        try await waitFor(done)
    }

    func testDisplayCaptureExplicitCallLimitsAndDisabledGrid() async throws {
        let m = model()
        let source = DisplaySource()
        let calls = OSAllocatedUnfairLock(initialState: [Adapter.Call]())
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let adapter = source.adapter(installed: { call in
            XCTAssertTrue(call.executable.utf8.elementsEqual(Sample.path.utf8))
            checks.withLock { $0 += 1 }
            return Sample.hash
        }, capture: { call, admit in
            calls.withLock { $0.append(call) }
            XCTAssertTrue(admit(Sample.hash))
            return (0, Sample.line())
        })
        let unbound = try XCTUnwrap(m.beginAssistantGrid())
        XCTAssertNil(unbound.captureDisplay(using: adapter))
        let owner = try bind(m)
        XCTAssertTrue(calls.withLock { $0.isEmpty })
        XCTAssertNil(m.assistantGridInput)
        try await check(owner.captureDisplay(using: adapter), true)
        XCTAssertEqual(checks.withLock { $0 }, 3)
        XCTAssertEqual(source.reads.withLock { $0 }, [false, false, false, true])
        XCTAssertEqual(calls.withLock { $0.count }, 1)
        let call = try XCTUnwrap(calls.withLock { $0.first })
        XCTAssertTrue(call.executable.utf8.elementsEqual(Sample.path.utf8))
        XCTAssertEqual(call.arguments, ["setup-api", "assistant-roster"])
        XCTAssertNil(call.input)
        XCTAssertEqual(call.environment, Sample.environment)
        XCTAssertEqual(call.maxBytes, 16_384)
        XCTAssertEqual(call.limit, 15)
        let input = try XCTUnwrap(m.assistantGridInput)
        let grid = input.snapshot
        XCTAssertEqual(grid.computer, "Desk")
        XCTAssertTrue(grid.installationID.utf8.elementsEqual(Sample.installation.utf8))
        XCTAssertEqual(grid.rows.map(\.name), ["Bree", "Work"])
        XCTAssertEqual(grid.rows.map(\.character), [.bree, .ginger])
        XCTAssertEqual(grid.rows.map(\.id.profileID), ["default", "work"])
        XCTAssertFalse(grid.canCreate)
        XCTAssertFalse(grid.canManagePhones)
        for row in grid.rows {
            XCTAssertEqual(row.provider, "")
            XCTAssertEqual(row.state, .unavailable)
            XCTAssertFalse(row.canChooseProvider || row.canRetry || row.canOpenSettings)
            input.perform(.provider(row.id))
            input.perform(.settings(row.id))
            input.perform(.retry(row.id))
        }
        XCTAssertNil(m.routeSession)
        XCTAssertNil(m.question)
        XCTAssertEqual(calls.withLock { $0.count }, 1)
    }

    func testDisplayCaptureRejectsEnvironmentBeforeInspection() async throws {
        let m = model()
        let owner = try bind(m)
        let source = DisplaySource()
        var bad = Sample.environment.keys.map { key in Sample.environment.filter { $0.key != key } }
        for (key, value) in [
            ("BRIGLIA_HOST_FEATURES", "anything"), ("DYLD_INSERT_LIBRARIES", "/synthetic/lib"),
            ("HOME", "relative"), ("HOME", "/synthetic/../other"), ("TMPDIR", "/synthetic/./tmp"),
            ("LANG", "C"), ("PATH", "/synthetic"), ("BRIGLIA_HOST", "mac-app/2"),
            ("USER", "someone"), ("LOGNAME", ""), ("TMPDIR", "/synthetic/tmp\0other"),
            ("XDG_DATA_HOME", "/synthetic/wrong"), ("XDG_CONFIG_HOME", "/synthetic/wrong")
        ] {
            var environment = Sample.environment
            environment[key] = value
            bad.append(environment)
        }
        for environment in bad {
            let adapter = source.adapter(environment: environment, installed: { _ in
                XCTFail("Unexpected file check")
                return nil
            }, capture: { _, _ in
                XCTFail("Unexpected launch")
                return nil
            })
            try await check(owner.captureDisplay(using: adapter), false)
        }
        XCTAssertTrue(source.reads.withLock { $0.isEmpty })
        XCTAssertNil(m.assistantGridInput)
    }

    func testDisplayCaptureRequiresExactlyOneAcceptedChild() async throws {
        let m = model()
        let owner = try bind(m)
        let source = DisplaySource()
        defer { withExtendedLifetime(source) {} }
        let hash = Sample.hash
        let cases: [[String?]] = [[], [nil], [Sample.other], [hash, hash], [hash, nil],
                                 [hash, Sample.other], [Sample.other, hash], [nil, hash]]
        for images in cases {
            let adapter = source.adapter(capture: { _, admit in
                for (index, image) in images.enumerated() {
                    XCTAssertEqual(admit(image), index == 0 && image == hash)
                }
                return (0, Sample.line())
            })
            try await check(owner.captureDisplay(using: adapter), false)
        }
        let concurrent = source.adapter(capture: { _, admit in
            DispatchQueue.concurrentPerform(iterations: 2) { _ in _ = admit(hash) }
            return (0, Sample.line())
        })
        try await check(owner.captureDisplay(using: concurrent), false)
        XCTAssertNil(m.assistantGridInput)
    }

    func testDisplayCaptureSoloAndFailedReadsKeepLastDisplay() async throws {
        let m = model()
        let owner = try bind(m)
        let source = DisplaySource()
        defer { withExtendedLifetime(source) {} }
        func reply(_ output: Data?, status: Int32 = 0) -> Adapter {
            source.adapter(capture: { _, admit in
                XCTAssertTrue(admit(Sample.hash))
                guard let output else { return nil }
                return (status, output)
            })
        }
        let solo = reply(Sample.line(solo: true))
        try await check(owner.captureDisplay(using: solo), false)
        XCTAssertNil(m.assistantGridInput)
        let good = Sample.line(revision: 2)
        try await check(owner.captureDisplay(using: reply(good)), true)
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
        let failures = [
            reply(nil), reply(good, status: 1), reply(Data(repeating: 65, count: 16_385)),
            reply(good + good), reply(Data(good.dropLast())), reply(Sample.line(revision: 3, pin: Sample.other)),
            reply(Sample.line(revision: 3, generation: 3)), reply(Sample.line(solo: true, revision: 3)),
            reply(Sample.line())
        ]
        for adapter in failures {
            try await check(owner.captureDisplay(using: adapter), false)
            XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
        }
        try await check(owner.captureDisplay(using: reply(Sample.line(revision: 3))), true)
        XCTAssertFalse(m.assistantGridInput?.snapshot.publication === shown)
    }

    func testDisplayCaptureInstalledPinAtEachWorkerCheck() async throws {
        let m = model()
        let owner = try bind(m)
        let source = DisplaySource()
        defer { withExtendedLifetime(source) {} }
        for stage in 1...3 {
            for bad in [nil, Sample.other] {
                let checks = OSAllocatedUnfairLock(initialState: 0)
                let adapter = source.adapter(installed: { _ in
                    let index = checks.withLock { count in
                        count += 1
                        return count
                    }
                    return index == stage ? bad : Sample.hash
                }, capture: { _, admit in
                    XCTAssertGreaterThan(stage, 1)
                    XCTAssertEqual(admit(Sample.hash), stage == 3)
                    return (0, Sample.line())
                })
                try await check(owner.captureDisplay(using: adapter), false)
                XCTAssertEqual(checks.withLock { $0 }, stage)
                XCTAssertNil(m.assistantGridInput)
            }
        }
    }

    func testDisplayCaptureRequiresIndependentContinuityThroughMainReturn() async throws {
        let m = model()
        let changes: [@Sendable (inout Snapshot.AdoptionFacts) -> Void] = [
            { $0.executable = "/synthetic/bin/cli-e\u{301}" },
            { $0.dataRoot = "/synthetic/data-e\u{301}" },
            { $0.hostedConsent.toggle() }, { $0.permissionsPassed = "partial" }
        ]
        let changed = changes.map { change in
            var adoption = Sample.adoption
            change(&adoption)
            return Evidence(adoption: adoption, installationID: Sample.installation, installedCDHash: Sample.hash)
        }
        XCTAssertEqual(changed.first?.adoption, Sample.adoption)
        let variants = changed + [
            Evidence(adoption: Sample.adoption, installationID: "desk-e\u{301}", installedCDHash: Sample.hash),
            Evidence(adoption: Sample.adoption, installationID: Sample.installation, installedCDHash: Sample.other)
        ]
        let losses: [(newGeneration: Bool, evidence: Evidence?)] =
            [(false, nil), (true, Sample.evidence)] + variants.map { (false, Optional($0)) }
        for stage in 1...4 {
            for loss in losses {
                let owner = try bind(m)
                let source = DisplaySource { index, id in
                    guard index == stage else { return (id, Sample.evidence) }
                    guard let evidence = loss.evidence else { return nil }
                    return (loss.newGeneration ? Adapter.Generation() : id, evidence)
                }
                let adapter = source.adapter(capture: { _, admit in
                    XCTAssertGreaterThan(stage, 1)
                    XCTAssertEqual(admit(Sample.hash), stage > 2)
                    return (0, Sample.line())
                })
                try await check(owner.captureDisplay(using: adapter), false)
                XCTAssertEqual(source.reads.withLock { $0.count }, stage)
                XCTAssertNil(m.assistantGridInput)
            }
        }
        let owner = try bind(m)
        let source = DisplaySource()
        defer { withExtendedLifetime(source) {} }
        try await check(owner.captureDisplay(using: source.adapter()), true)
        let replacement = DisplaySource()
        XCTAssertNil(owner.captureDisplay(using: replacement.adapter()))
        XCTAssertTrue(replacement.reads.withLock { $0.isEmpty })
        XCTAssertNotNil(m.assistantGridInput)
    }

    func testDisplayCaptureLatestReadAndOneShotCompletion() async throws {
        let m = model()
        let owner = try bind(m)
        let source = DisplaySource()
        defer { withExtendedLifetime(source) {} }
        let previous = try XCTUnwrap(owner.nextDisplayRead())
        let gate = DisplayGate()
        let adapter = source.adapter(capture: { _, admit in
            XCTAssertTrue(admit(Sample.hash))
            gate.pause()
            return (0, Sample.line(revision: 2))
        })
        let task = try XCTUnwrap(owner.captureDisplay(using: adapter))
        try await waitFor(gate.entered)
        XCTAssertFalse(previous(Sample.capture, Sample.evidence))
        let latest = try XCTUnwrap(owner.nextDisplayRead())
        XCTAssertTrue(latest(Sample.capture, Sample.evidence))
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
        gate.resume.signal()
        try await check(task, false)
        XCTAssertFalse(latest(Sample.capture, Sample.evidence))
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
    }

    func testDisplayCaptureBusySlotSurvivesCancellation() async throws {
        let m = model()
        let owner = try bind(m)
        let source = DisplaySource()
        defer { withExtendedLifetime(source) {} }
        for cancel in [false, true] {
            let gate = DisplayGate()
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let adapter = source.adapter(capture: { _, admit in
                calls.withLock { $0 += 1 }
                gate.pause()
                XCTAssertFalse(admit(Sample.hash))
                return (0, Sample.line())
            })
            let task = try XCTUnwrap(owner.captureDisplay(using: adapter))
            try await waitFor(gate.entered)
            if cancel { task.cancel() }
            XCTAssertNil(owner.captureDisplay(using: adapter))
            XCTAssertTrue(task.isCancelled)
            gate.resume.signal()
            try await check(task, false)
            XCTAssertEqual(calls.withLock { $0 }, 1)
            XCTAssertNil(m.assistantGridInput)
        }
        try await check(owner.captureDisplay(using: source.adapter()), true)
        XCTAssertNotNil(m.assistantGridInput)
    }

    func testDisplayCaptureCancellationAndWorkerRevocationDuringAdmission() async throws {
        let m = model()
        for stage in 1...3 {
            for cancel in [false, true] {
                let owner = try bind(m)
                let gate = DisplayGate()
                let source = DisplaySource { [weak owner] index, id in
                    if index == stage {
                        XCTAssertFalse(Thread.isMainThread)
                        if cancel { gate.pause() } else { owner?.revoke() }
                    }
                    return (id, Sample.evidence)
                }
                let adapter = source.adapter(capture: { _, admit in
                    XCTAssertGreaterThan(stage, 1)
                    XCTAssertEqual(admit(Sample.hash), stage == 3)
                    return (0, Sample.line())
                })
                let task = try XCTUnwrap(owner.captureDisplay(using: adapter))
                if cancel {
                    try await waitFor(gate.entered)
                    task.cancel()
                    gate.resume.signal()
                }
                try await check(task, false)
                XCTAssertEqual(source.reads.withLock { $0.count }, stage)
                XCTAssertEqual(owner.current, cancel)
                XCTAssertNil(m.assistantGridInput)
            }
        }
    }

    func testDisplayCaptureCancelledBeforeLaunchAndAtMainReturn() async throws {
        let m = model()
        let owner = try bind(m)
        let source = DisplaySource { index, id in
            if index == 4 {
                XCTAssertTrue(Thread.isMainThread)
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return (id, Sample.evidence)
        }
        let early = source.adapter(installed: { _ in
            XCTFail("Cancelled before file inspection")
            return nil
        }, capture: { _, _ in
            XCTFail("Cancelled before launch")
            return nil
        })
        let task = try XCTUnwrap(owner.captureDisplay(using: early))
        task.cancel()
        try await check(task, false)
        XCTAssertTrue(source.reads.withLock { $0.isEmpty })
        try await check(owner.captureDisplay(using: source.adapter()), false)
        XCTAssertEqual(source.reads.withLock { $0 }, [false, false, false, true])
        XCTAssertNil(m.assistantGridInput)
        try await check(owner.captureDisplay(using: source.adapter()), true)
        withExtendedLifetime(source) {}
        XCTAssertNotNil(m.assistantGridInput)
    }

    func testDisplayCaptureDelayedCloseReplacementAndAdoptionLoss() async throws {
        let m = model()
        let original = try XCTUnwrap(m.snapshot)
        let source = DisplaySource()
        defer { withExtendedLifetime(source) {} }
        let losses: [(AppModel) -> Void] = [
            { $0.mainWindow(visible: false) }, { _ = $0.beginAssistantGrid() },
            { $0.snapshot?.adoption?.executable = "/synthetic/bin/cli-e\u{301}" },
            { $0.snapshot?.adoption?.dataRoot = "/synthetic/data-e\u{301}" }
        ]
        for lose in losses {
            let owner = try bind(m)
            let gate = DisplayGate()
            let adapter = source.adapter(capture: { _, admit in
                XCTAssertTrue(admit(Sample.hash))
                gate.pause()
                return (0, Sample.line(revision: 2))
            })
            let task = try XCTUnwrap(owner.captureDisplay(using: adapter))
            try await waitFor(gate.entered)
            lose(m)
            XCTAssertFalse(owner.current)
            m.snapshot = original
            m.mainWindow(visible: true)
            let fresh = try bind(m)
            XCTAssertTrue(try XCTUnwrap(fresh.nextDisplayRead())(Sample.capture, Sample.evidence))
            let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
            gate.resume.signal()
            try await check(task, false)
            XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
        }
    }

    func testDisplayCaptureDoesNotKeepSourceModelOrPublicationAlive() async throws {
        for dropSource in [true, false] {
            var m: AppModel? = model()
            var owner: AssistantGridPublication? = try bind(XCTUnwrap(m))
            var source: DisplaySource? = DisplaySource()
            weak var weakModel = m
            weak var weakOwner = owner
            weak var weakSource = source
            let gate = DisplayGate()
            let adapter = try XCTUnwrap(source).adapter(capture: { _, admit in
                gate.pause()
                XCTAssertFalse(admit(Sample.hash))
                return (0, Sample.line())
            })
            let task = try XCTUnwrap(owner?.captureDisplay(using: adapter))
            try await waitFor(gate.entered)
            if dropSource {
                source = nil
                XCTAssertNil(weakSource)
            } else {
                owner = nil
                m = nil
                XCTAssertNil(weakModel)
                XCTAssertNil(weakOwner)
            }
            gate.resume.signal()
            try await check(task, false)
            XCTAssertNil(m?.assistantGridInput)
            withExtendedLifetime(source) {}
        }
    }
}
