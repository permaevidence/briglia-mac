import Foundation
import XCTest
@testable import BrigliaUI

@MainActor
final class AssistantPickerSessionTests: XCTestCase {
    private typealias Session = AssistantPickerSession
    private typealias Context = Session.Context
    private typealias Binding = Session.Binding
    private typealias Grid = AssistantGridSnapshot
    private typealias Job = Task<Void, Never>

    private let computer = String(repeating: "a", count: 64)
    private let assistant = String(repeating: "b", count: 64)
    private let other = String(repeating: "c", count: 64)

    private func work(_ installation: String = "office", id: String = "work", generation: String = "Work.2",
                      mainKey: String? = nil, key: String? = nil) -> Binding {
        let target = AssistantTarget(installationID: installation, profileID: id, generation: generation)
        return Binding(target: target, computerKey: mainKey ?? computer, assistantKey: key ?? assistant)
    }

    private var main: Binding { work(id: "default", generation: "Main.1", key: computer) }

    private func row(_ binding: Binding, enabled: Bool = true, busy: Bool = true) -> Grid.Row {
        let activity = BreeActivity(instance: binding.target.profileID, image: 1, started: 1, working: busy)
        return Grid.Row(id: binding.target, name: "Work", character: binding.target.profileID == "default" ? .bree : .ginger,
                        provider: "AI", state: .activity(activity, observedAt: 10), canChooseProvider: enabled,
                        canOpenSettings: true, canRetry: false)
    }

    private func context(_ binding: Binding, rows: [Grid.Row]? = nil, supported: Bool = true,
                         admitted: Bool = true) throws -> Context {
        let peer = binding.target.profileID == "default" ? work(binding.target.installationID) :
            work(binding.target.installationID, id: "default", generation: "Main.1", key: computer)
        let grid = try XCTUnwrap(Grid(computer: "Desktop", rows: rows ?? [row(peer), row(binding)],
                                      canCreate: true, canManagePhones: true))
        return Context(grid: grid, binding: binding, supportsPickerV2: supported, admitted: admitted)
    }

    private func record(_ binding: Binding, active: String? = "chatgpt", status: String? = nil) -> Data {
        let chat = #"{"id":"chatgpt","label":"Chat","model":"small","effort":"low","models":[{"id":"small","label":"Small","efforts":["low"],"default_effort":"low"}]}"#
        let router = #"{"id":"openrouter","label":"Router","model":"vendor/large","effort":"high","models":[{"id":"vendor/large","label":"Large","efforts":["high"],"default_effort":"high","host":"company"}]}"#
        let selection = #"{"provider":"openrouter","model":"vendor/large","effort":"high","host":"company"}"#
        let target = #"{"id":"\#(binding.target.profileID)","generation":"\#(binding.target.generation)","key":"\#(binding.assistantKey)"}"#
        let basis = String(repeating: active == "openrouter" ? "2" : "1", count: 64)
        var json = #"{"v":2,"computer":"\#(binding.computerKey)","target":\#(target),"basis":"\#(basis)","providers":[\#(chat),\#(router)]"#
        if let active { json += #","active":"\#(active)""# }
        if let status { json += #","change":{"op_id":"pick-1","status":"\#(status)","selection":\#(selection)}"# }
        return Data((json + "}").utf8)
    }

    /// The reader parks only after recording the binding and copying its
    /// answer. Cancellation deliberately cannot unblock it. Timeouts only
    /// fail a broken test, never decide when a reply should arrive.
    @MainActor
    private final class Barrier {
        private let entered = XCTestExpectation(description: "picker read entered")
        private let resume = XCTestExpectation(description: "picker reply released")
        private var released = false

        func park() async {
            entered.fulfill()
            let result = await XCTWaiter.fulfillment(of: [resume], timeout: 30)
            XCTAssertEqual(result, .completed)
        }

        func wait() async throws {
            let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
            guard result == .completed else {
                XCTFail("Picker did not reach the read barrier")
                throw CancellationError()
            }
        }

        func release() {
            guard !released else { return }
            released = true
            resume.fulfill()
        }
    }

    @MainActor
    private final class Source {
        enum Failure: Error { case unavailable }

        var local: Context?
        var answer: Result<Data, Failure>
        var calls: [Binding] = []
        var lookups: [AssistantTarget] = []
        private var next: Barrier?

        init(_ local: Context, _ data: Data) {
            self.local = local
            answer = .success(data)
        }

        func holdNext() -> Barrier {
            let barrier = Barrier()
            next = barrier
            return barrier
        }

        func session() -> Session {
            Session(current: { target in
                self.lookups.append(target)
                return self.local
            }, read: { binding in try await self.read(binding) })
        }

        private func read(_ binding: Binding) async throws -> Data {
            calls.append(binding)
            let result = answer
            let barrier = next
            next = nil
            await barrier?.park()
            return try result.get()
        }
    }

    private func open(_ session: Session, _ shown: Context) throws -> Job {
        try XCTUnwrap(session.open(.provider(shown.binding.target), shown: shown))
    }

    private func refresh(_ session: Session) throws -> Job {
        let request = try XCTUnwrap(session.state.request)
        return try XCTUnwrap(session.refresh(request))
    }

    private func assertUnavailable(_ session: Session, line: UInt = #line) {
        guard case .unavailable = session.state else { return XCTFail("Expected unavailable", line: line) }
        XCTAssertNil(session.state.request, line: line)
        XCTAssertNil(session.state.snapshot, line: line)
    }

    func testAssistantPickerSessionBusyWorkRefreshAfterReorderKeepsMainIndependent() async throws {
        let a = work()
        let shown = try context(a)
        let source = Source(shown, record(a, status: "pending"))
        let panel = source.session()
        let first = try open(panel, shown)
        source.local = try context(a, rows: [row(a), row(main)])
        await first.value
        let busy = try XCTUnwrap(panel.state.snapshot)
        XCTAssertEqual(busy.binding, a)
        XCTAssertEqual(busy.current, .init(provider: "chatgpt", model: "small", effort: "low", host: nil))
        XCTAssertEqual(busy.pending, .init(provider: "openrouter", model: "vendor/large", effort: "high",
                                            host: .company("company")))

        let mainContext = try context(main)
        let mainSource = Source(mainContext, record(main))
        let mainPanel = mainSource.session()
        try await open(mainPanel, mainContext).value
        source.local = try context(a, rows: [row(main), row(a, busy: false)])
        source.answer = .success(record(a, active: "openrouter", status: "applied"))
        let update = try refresh(panel)
        XCTAssertNil(panel.state.snapshot)
        await update.value
        let applied = try XCTUnwrap(panel.state.snapshot)
        XCTAssertEqual(applied.binding, a)
        XCTAssertNotEqual(applied.basis, busy.basis)
        XCTAssertEqual(applied.current, busy.pending)
        XCTAssertNil(applied.pending)
        XCTAssertEqual(mainPanel.state.snapshot?.current, busy.current)
        XCTAssertNil(mainPanel.state.snapshot?.pending)
        XCTAssertEqual(source.calls, [a, a])
        XCTAssertTrue(source.lookups.allSatisfy { $0 == a.target })
        XCTAssertEqual(mainSource.calls, [main])
    }

    func testAssistantPickerSessionReceiptCannotSupplyCurrentChoice() async throws {
        let a = work()
        let shown = try context(a)
        let source = Source(shown, record(a, status: "applied"))
        let panel = source.session()
        try await open(panel, shown).value
        XCTAssertEqual(panel.state.snapshot?.change?.selection.provider, "openrouter")
        XCTAssertEqual(panel.state.snapshot?.current?.provider, "chatgpt")
        XCTAssertNil(panel.state.snapshot?.pending)
        source.answer = .success(record(a, active: nil, status: "applied"))
        try await refresh(panel).value
        XCTAssertEqual(panel.state.snapshot?.change?.status, .applied)
        XCTAssertNil(panel.state.snapshot?.current)
        XCTAssertNil(panel.state.snapshot?.pending)
        XCTAssertEqual(source.calls, [a, a])
    }

    func testAssistantPickerSessionRejectsWrongActionInvalidScopeAndLegacyWithoutReading() async throws {
        let a = work()
        let shown = try context(a)
        let source = Source(shown, record(a))
        let panel = source.session()
        let actions: [AssistantGridAction] = [
            .settings(a.target), .retry(a.target), .phones(installationID: "office"),
            .newAssistant(installationID: "office"), .provider(main.target),
            .provider(work("elsewhere").target), .provider(work(generation: "Work.3").target)
        ]
        for action in actions {
            XCTAssertNil(panel.open(action, shown: shown))
            assertUnavailable(panel)
        }
        let invalid = try [
            context(a, rows: [row(main), row(a, enabled: false)]), context(a, supported: false),
            context(a, admitted: false), context(main, rows: [row(main)]),
            context(work(id: "shared")), context(work(id: "-work")), context(work(generation: "bad value")),
            context(work(mainKey: "abcd")), context(work(key: assistant.uppercased())),
            context(work(key: computer)), context(work(id: "default"))
        ]
        for bad in invalid {
            source.local = bad
            XCTAssertNil(panel.open(.provider(bad.binding.target), shown: bad))
            assertUnavailable(panel)
        }
        XCTAssertTrue(source.lookups.isEmpty)
        XCTAssertTrue(source.calls.isEmpty)
    }

    func testAssistantPickerSessionRequiresExactUTF8ForActionBindingGridAndRow() async throws {
        let a = work("caf\u{e9}")
        let alias = work("cafe\u{301}")
        XCTAssertEqual(a.target, alias.target)
        XCTAssertNotEqual(a, alias)
        let peer = work(a.target.installationID, id: "default", key: computer)
        let altPeer = work(alias.target.installationID, id: "default", key: computer)
        let shown = try context(a)
        let source = Source(shown, record(a))
        let panel = source.session()
        XCTAssertNil(panel.open(.provider(alias.target), shown: shown))
        for bad in try [context(alias), context(a, rows: [row(peer), row(alias)]),
                        context(a, rows: [row(altPeer), row(a)])] {
            XCTAssertTrue(bad.grid.allows(.provider(a.target)))
            XCTAssertNil(panel.open(.provider(a.target), shown: bad))
            source.local = bad
            XCTAssertNil(panel.open(.provider(a.target), shown: shown))
            assertUnavailable(panel)
        }
        XCTAssertTrue(source.calls.isEmpty)
    }

    func testAssistantPickerSessionRechecksAdmissionBeforeReadOnReturnAndWhileVisible() async throws {
        let a = work()
        let shown = try context(a)
        let lost: [Context?] = try [
            nil, context(a, supported: false), context(a, admitted: false),
            context(a, rows: [row(main), row(a, enabled: false)]),
            context(a, rows: [row(main), row(work(id: "other"))]),
            context(work("elsewhere")), context(work(id: "other")), context(work(generation: "Work.3")),
            context(work(mainKey: other)), context(work(key: other))
        ]
        for changed in lost {
            let source = Source(shown, record(a))
            let panel = source.session()
            source.local = changed
            XCTAssertNil(panel.open(.provider(a.target), shown: shown))
            assertUnavailable(panel)

            source.local = shown
            let queued = try open(panel, shown)
            source.local = changed
            await queued.value
            assertUnavailable(panel)
            XCTAssertTrue(source.calls.isEmpty)

            source.local = shown
            let gate = source.holdNext()
            defer { gate.release() }
            let reading = try open(panel, shown)
            try await gate.wait()
            source.local = changed
            gate.release()
            await reading.value
            assertUnavailable(panel)

            source.local = shown
            try await open(panel, shown).value
            XCTAssertEqual(panel.state.snapshot?.binding, a)
            let displayed = try XCTUnwrap(panel.state.request)
            source.local = changed
            panel.revalidate()
            assertUnavailable(panel)
            source.local = shown
            XCTAssertNil(panel.refresh(displayed))
            XCTAssertEqual(source.calls, [a, a])
        }
    }

    func testAssistantPickerSessionRestoredAdmissionCannotReviveCancelledRead() async throws {
        let a = work()
        let shown = try context(a)
        let source = Source(shown, record(a, status: "pending"))
        let panel = source.session()
        let gate = source.holdNext()
        defer { gate.release() }
        let reading = try open(panel, shown)
        try await gate.wait()
        let displayed = try XCTUnwrap(panel.state.request)
        source.local = try context(a, admitted: false)
        panel.revalidate()
        XCTAssertTrue(reading.isCancelled)
        assertUnavailable(panel)

        source.local = shown
        panel.revalidate()
        XCTAssertNil(panel.refresh(displayed))
        gate.release()
        await reading.value
        assertUnavailable(panel)
        XCTAssertEqual(source.calls, [a])
    }

    func testAssistantPickerSessionRefreshCannotFollowReplacementOrNewKeys() async throws {
        let a = work()
        let shown = try context(a)
        let source = Source(shown, record(a))
        let panel = source.session()
        for replacement in [work("another"), work(generation: "Work.3"), work(key: other), main] {
            source.local = shown
            try await open(panel, shown).value
            let old = try XCTUnwrap(panel.state.request)
            source.local = try context(replacement)
            XCTAssertNil(panel.refresh(old))
            assertUnavailable(panel)
        }
        XCTAssertEqual(source.calls, Array(repeating: a, count: 4))
        XCTAssertTrue(source.lookups.allSatisfy { $0 == a.target })
    }

    func testAssistantPickerSessionMalformedForeignLegacyAndThrownRepliesFailClosed() async throws {
        let a = work()
        let shown = try context(a)
        let source = Source(shown, record(a))
        let panel = source.session()
        try await open(panel, shown).value
        XCTAssertNotNil(panel.state.snapshot)

        let choice = #"{"id":"openai","model":"small","effort":"low","models":[{"id":"small","label":"Small","efforts":["low"],"default_effort":"low"}]}"#
        let profiles = #"{"openai":{"configured":true,"model":"small","effort":"low"}}"#
        let picker = #"{"basis":"\#(computer)","active":"openai","providers":[\#(choice)]}"#
        let legacy = Data(#"{"ok":true,"capabilities":["route_picker_v1"],"providers":{"active":"openai","profiles":\#(profiles),"servers":[]},"settings_pending":[],"route_picker":\#(picker)}"#.utf8)
        let old = try XCTUnwrap(RoutePicker.decodeReply(legacy))
        XCTAssertEqual(ProviderStatus.parse(old)?.routePicker?.current?.model, "small")

        let answers: [Result<Data, Source.Failure>] = [
            .failure(.unavailable), .success(Data([0xff])), .success(legacy), .success(record(main)),
            .success(record(work(generation: "Work.3"))), .success(record(work(mainKey: other))),
            .success(record(work(key: other)))
        ]
        for answer in answers {
            source.answer = answer
            let retry = try refresh(panel)
            XCTAssertNil(panel.state.snapshot)
            await retry.value
            guard case .failed = panel.state else { return XCTFail("Expected a failed read") }
            XCTAssertNil(panel.state.snapshot)
        }
        source.answer = .success(record(a))
        try await refresh(panel).value
        XCTAssertEqual(panel.state.snapshot?.binding, a)
        XCTAssertEqual(source.calls, Array(repeating: a, count: answers.count + 2))
    }

    func testAssistantPickerSessionLatestRefreshWinsOverLateSuccessAndFailure() async throws {
        let a = work()
        let shown = try context(a)
        let source = Source(shown, record(a, status: "pending"))
        let panel = source.session()
        try await open(panel, shown).value

        let first = source.holdNext()
        defer { first.release() }
        let older = try refresh(panel)
        try await first.wait()
        let stale = try XCTUnwrap(panel.state.request)
        let second = source.holdNext()
        defer { second.release() }
        source.answer = .failure(.unavailable)
        let failing = try refresh(panel)
        try await second.wait()
        XCTAssertTrue(older.isCancelled)
        XCTAssertNil(panel.refresh(stale))

        source.answer = .success(record(a, active: "openrouter", status: "applied"))
        try await refresh(panel).value
        let latest = try XCTUnwrap(panel.state.request)
        XCTAssertTrue(failing.isCancelled)
        second.release()
        await failing.value
        XCTAssertTrue(panel.state.request === latest)
        XCTAssertEqual(panel.state.snapshot?.current?.provider, "openrouter")
        first.release()
        await older.value
        XCTAssertTrue(panel.state.request === latest)
        XCTAssertEqual(panel.state.snapshot?.current?.provider, "openrouter")
        XCTAssertNil(panel.state.snapshot?.pending)
        XCTAssertEqual(source.calls, [a, a, a, a])
    }

    func testAssistantPickerSessionSwitchABARejectsOldControlsAndCompletions() async throws {
        let a = work()
        let b = work("another", mainKey: other)
        let shown = try context(a)
        let foreign = try context(b)
        let source = Source(shown, record(a))
        let panel = source.session()
        let first = source.holdNext()
        defer { first.release() }
        let oldA = try open(panel, shown)
        try await first.wait()
        let controlA = try XCTUnwrap(panel.state.request)

        let second = source.holdNext()
        defer { second.release() }
        source.local = foreign
        source.answer = .failure(.unavailable)
        let oldB = try open(panel, foreign)
        try await second.wait()
        let controlB = try XCTUnwrap(panel.state.request)
        XCTAssertNil(panel.refresh(controlA))
        XCTAssertTrue(panel.state.request === controlB)

        source.local = shown
        source.answer = .success(record(a, active: "openrouter"))
        try await open(panel, shown).value
        XCTAssertNil(panel.refresh(controlA))
        XCTAssertNil(panel.refresh(controlB))
        let lookups = source.lookups.count
        first.release()
        await oldA.value
        XCTAssertEqual(panel.state.snapshot?.current?.provider, "openrouter")
        second.release()
        await oldB.value
        XCTAssertEqual(panel.state.snapshot?.binding, a)
        XCTAssertEqual(panel.state.snapshot?.current?.provider, "openrouter")
        XCTAssertEqual(source.lookups.count, lookups)
        XCTAssertEqual(source.calls, [a, b, a])
    }

    func testAssistantPickerSessionInvalidationDismissalAndCancellation() async throws {
        let a = work()
        let shown = try context(a)
        let source = Source(shown, record(a))
        let panel = source.session()
        let queued = try open(panel, shown)
        queued.cancel()
        await queued.value
        assertUnavailable(panel)
        XCTAssertTrue(source.calls.isEmpty)

        try await open(panel, shown).value
        let old = try XCTUnwrap(panel.state.request)
        panel.invalidate()
        assertUnavailable(panel)
        XCTAssertNil(panel.refresh(old))
        let gate = source.holdNext()
        defer { gate.release() }
        let reading = try open(panel, shown)
        try await gate.wait()
        panel.dismiss()
        XCTAssertTrue(reading.isCancelled)
        gate.release()
        await reading.value
        guard case .closed = panel.state else { return XCTFail("Dismissed panel reopened") }
        XCTAssertNil(panel.state.snapshot)

        try await open(panel, shown).value
        XCTAssertNotNil(panel.state.snapshot)
        panel.dismiss()
        XCTAssertNil(panel.state.snapshot)
        XCTAssertEqual(source.calls, [a, a, a])
    }

    func testAssistantPickerSessionAbandonmentCancelsWithoutRetainingPanel() async throws {
        let a = work()
        let shown = try context(a)
        let source = Source(shown, record(a))
        let gate = source.holdNext()
        defer { gate.release() }
        var panel: Session? = source.session()
        weak var observed = panel
        let reading = try open(XCTUnwrap(panel), shown)
        try await gate.wait()
        panel = nil
        XCTAssertNil(observed)
        XCTAssertTrue(reading.isCancelled)
        gate.release()
        await reading.value
        XCTAssertEqual(source.calls, [a])
    }
}
