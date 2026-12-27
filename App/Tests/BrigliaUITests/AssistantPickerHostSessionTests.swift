import Combine
import Foundation
import XCTest
@testable import BrigliaUI

@MainActor
final class AssistantPickerHostSessionTests: XCTestCase {
    private typealias Session = AssistantPickerSession
    private typealias Context = Session.Context
    private typealias Request = Session.Request
    private typealias Query = Session.HostQuery
    private typealias Job = Task<Void, Never>

    private var local: Context?
    private var lookups: [AssistantTarget] = []
    private var onLookup: (() -> Void)?

    private func context(main: Bool = false, key: String = "b", supported: Bool = true,
                         admitted: Bool = true) throws -> Context {
        typealias Grid = AssistantGridSnapshot
        let first = AssistantTarget(installationID: "office", profileID: "default", generation: "Main.1")
        let work = AssistantTarget(installationID: "office", profileID: "work", generation: "Work.2")
        let rows = [first, work].map {
            Grid.Row(id: $0, name: "Same", character: $0 == first ? .bree : .ginger, provider: "AI",
                     state: .off, canChooseProvider: true, canOpenSettings: true, canRetry: false)
        }
        let grid = try XCTUnwrap(Grid(computer: "Desktop", rows: rows, canCreate: false, canManagePhones: true))
        let computer = String(repeating: "a", count: 64)
        let binding = Session.Binding(target: main ? first : work, computerKey: computer,
                                      assistantKey: main ? computer : String(repeating: key, count: 64))
        return Context(grid: grid, binding: binding, supportsPickerV2: supported, admitted: admitted)
    }

    private nonisolated static func model(_ id: String) -> String {
        #"{"id":"\#(id)","label":"Model","efforts":["high"],"default_effort":"high","host":"automatic"}"#
    }

    private func session(router: Bool = true) -> Session {
        Session(current: { target in
            self.lookups.append(target)
            let context = self.local
            let action = self.onLookup
            self.onLookup = nil
            action?()
            return context
        }, read: { binding in
            let target = #"{"id":"\#(binding.target.profileID)","generation":"\#(binding.target.generation)","key":"\#(binding.assistantKey)"}"#
            let basic = #"{"id":"openai","label":"Base","model":"small","effort":"low","models":[{"id":"small","label":"Small","efforts":["low"],"default_effort":"low"}]}"#
            let models = [Self.model("old"), Self.model("lab/K")].joined(separator: ",")
            let provider = #"{"id":"openrouter","label":"Router","model":"old","effort":"high","models":[\#(models)]}"#
            let providers = router ? "\(basic),\(provider)" : basic
            let basis = String(repeating: "1", count: 64)
            return Data(#"{"v":2,"computer":"\#(binding.computerKey)","target":\#(target),"basis":"\#(basis)","providers":[\#(providers)],"active":"openai"}"#.utf8)
        })
    }

    private func open(_ panel: Session, _ shown: Context) async throws -> Request {
        local = shown
        let job = try XCTUnwrap(panel.open(.provider(shown.binding.target), shown: shown))
        await job.value
        XCTAssertEqual(panel.state.snapshot?.binding, shown.binding)
        return try XCTUnwrap(panel.state.request)
    }

    // The reader ignores cancellation until released. Timeouts only bound a broken test.
    @MainActor
    private final class Gate {
        private let entered = XCTestExpectation(description: "Host reader entered")
        private let resume = XCTestExpectation(description: "Host reader released")

        func park() async {
            entered.fulfill()
            let result = await XCTWaiter.fulfillment(of: [resume], timeout: 30)
            XCTAssertEqual(result, .completed)
        }

        func wait() async throws {
            let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
            guard result == .completed else {
                XCTFail("Host reader did not start")
                throw CancellationError()
            }
        }

        func release() { resume.fulfill() }
    }

    private nonisolated static func reply(_ query: Query, slug: String?) -> Data {
        let echo = String(decoding: query.input, as: UTF8.self)
        let rows = slug.map { #"{"slug":"\#($0)","name":"Company","degraded":false}"# } ?? ""
        return Data(#"{"query":\#(echo),"model":\#(model(query.model)),"rows":[\#(rows)]}"#.utf8)
    }

    private func load(_ panel: Session, _ request: Request, model: String = "lab/K",
                      slug: String? = "north", gate: Gate? = nil) throws -> Job {
        try XCTUnwrap(panel.loadHosts(request, proposedModel: model) { query in
            await gate?.park()
            return Self.reply(query, slug: slug)
        })
    }

    private let unexpected: Session.HostRead = { _ in
        XCTFail("Unexpected host dispatch")
        return Data()
    }

    private func received(_ panel: Session, line: UInt = #line) throws -> Session.Hosts {
        guard case .received(let hosts) = panel.hostState else {
            XCTFail("Expected a validated reply", line: line)
            throw CancellationError()
        }
        return hosts
    }

    private func assertIdle(_ panel: Session, line: UInt = #line) {
        guard case .idle = panel.hostState else { return XCTFail("Expected no proposal", line: line) }
    }

    func testAssistantPickerHostSessionKnownManualAndEmptySuccess() async throws {
        let panel = session()
        let request = try await open(panel, context())
        let menu = try XCTUnwrap(panel.state.snapshot)
        let original = try XCTUnwrap(menu.current)
        XCTAssertEqual(original.model, "small")
        XCTAssertEqual(menu.providers.last?.selectedModel.id, "old")
        assertIdle(panel)
        let known = AssistantPickerSnapshot.Selection(provider: "openrouter", model: "lab/K",
                                                       effort: "high", host: .company("north"))
        XCTAssertFalse(panel.accepts(known, for: request))
        try await load(panel, request).value
        let hosts = try received(panel)
        XCTAssertEqual(hosts.query, menu.hostQuery(model: "lab/K"))
        XCTAssertEqual(hosts.rows.map(\.slug), ["north"])
        XCTAssertTrue(panel.accepts(known, for: request))

        let manual = AssistantPickerSnapshot.Selection(provider: "openrouter", model: "lab/new",
                                                        effort: "high", host: .automatic)
        let next = try load(panel, request, model: manual.model, slug: nil)
        XCTAssertFalse(panel.accepts(known, for: request))
        await next.value
        let empty = try received(panel)
        XCTAssertEqual(empty.query, menu.hostQuery(model: manual.model))
        XCTAssertNil(empty.failure)
        XCTAssertTrue(empty.rows.isEmpty)
        XCTAssertEqual(empty.model?.id, manual.model)
        XCTAssertTrue(panel.accepts(manual, for: request))
        XCTAssertFalse(panel.accepts(known, for: request))
        panel.clearHosts(request)
        assertIdle(panel)
        XCTAssertFalse(panel.accepts(manual, for: request))
        XCTAssertTrue(panel.accepts(original, for: request))
        XCTAssertEqual(panel.state.snapshot?.current, original)
        XCTAssertTrue(lookups.allSatisfy { $0 == request.binding.target })
    }

    func testAssistantPickerHostSessionTypedFailuresInvalidReplyAndRetry() async throws {
        let panel = session()
        let request = try await open(panel, context())
        for reason in [Session.Hosts.Failure.timeout, .invalid, .unavailable, .stale] {
            let job = try XCTUnwrap(panel.loadHosts(request, proposedModel: "lab/K") { query in
                let echo = String(decoding: query.input, as: UTF8.self)
                return Data(#"{"query":\#(echo),"failure":"\#(reason.rawValue)"}"#.utf8)
            })
            await job.value
            let hosts = try received(panel)
            XCTAssertEqual(hosts.failure, reason)
            XCTAssertNil(hosts.model)
            XCTAssertTrue(hosts.rows.isEmpty)
        }
        let other = try XCTUnwrap(panel.state.snapshot?.hostQuery(model: "old"))
        enum Failure: Error { case offline }
        let readers: [Session.HostRead] = [
            { _ in throw Failure.offline }, { _ in throw CancellationError() },
            { _ in Data([0xff]) }, { _ in Self.reply(other, slug: "north") }
        ]
        for read in readers {
            let job = try XCTUnwrap(panel.loadHosts(request, proposedModel: "lab/K", read: read))
            await job.value
            guard case .failed(let query) = panel.hostState else { return XCTFail("Expected local failure") }
            XCTAssertEqual(query.model, "lab/K")
            XCTAssertTrue(panel.state.request === request)
            XCTAssertNotNil(panel.state.snapshot)
            try await load(panel, request).value
            XCTAssertEqual(try received(panel).rows.first?.slug, "north")
        }
    }

    func testAssistantPickerHostSessionRepeatedModelAndABA() async throws {
        let panel = session()
        let request = try await open(panel, context())
        let first = Gate(), second = Gate()
        let old = try load(panel, request, slug: "old", gate: first)
        try await first.wait()
        let retry = try load(panel, request, slug: "retry", gate: second)
        try await second.wait()
        XCTAssertTrue(old.isCancelled)
        first.release()
        await old.value
        guard case .loading = panel.hostState else { return XCTFail("Retry was overwritten") }
        let third = Gate()
        let changed = try XCTUnwrap(panel.loadHosts(request, proposedModel: "lab/new") { _ in
            await third.park()
            throw CancellationError()
        })
        try await third.wait()
        try await load(panel, request, slug: "latest").value
        XCTAssertTrue(retry.isCancelled)
        XCTAssertTrue(changed.isCancelled)
        let count = lookups.count
        third.release()
        await changed.value
        second.release()
        await retry.value
        XCTAssertEqual(lookups.count, count)
        XCTAssertEqual(try received(panel).rows.first?.slug, "latest")
    }

    func testAssistantPickerHostSessionRefreshSwitchAndObsoleteActions() async throws {
        let panel = session()
        let work = try context()
        let first = try await open(panel, work)
        let a = Gate(), b = Gate(), c = Gate()
        let old = try load(panel, first, slug: "old", gate: a)
        try await a.wait()
        let refresh = try XCTUnwrap(panel.refresh(first))
        assertIdle(panel)
        let second = try XCTUnwrap(panel.state.request)
        XCTAssertNil(panel.loadHosts(second, proposedModel: "lab/K", read: unexpected))
        await refresh.value
        let refreshed = try load(panel, second, slug: "refreshed", gate: b)
        try await b.wait()
        let main = try await open(panel, context(main: true))
        assertIdle(panel)
        let foreign = try load(panel, main, slug: "main", gate: c)
        try await c.wait()
        let latest = try await open(panel, work)
        let current = try load(panel, latest, slug: "latest")
        let count = lookups.count
        for stale in [first, second, main] {
            XCTAssertNil(panel.loadHosts(stale, proposedModel: "lab/K", read: unexpected))
            panel.clearHosts(stale)
            XCTAssertNil(panel.refresh(stale))
        }
        XCTAssertEqual(lookups.count, count)
        XCTAssertFalse(current.isCancelled)
        await current.value
        for (gate, job) in [(b, refreshed), (c, foreign), (a, old)] {
            XCTAssertTrue(job.isCancelled)
            gate.release()
            await job.value
            XCTAssertTrue(panel.state.request === latest)
            XCTAssertEqual(try received(panel).rows.first?.slug, "latest")
        }
    }

    func testAssistantPickerHostSessionAdmissionAtStartDispatchAndDelivery() async throws {
        let shown = try context()
        for lost in try [context(key: "c"), context(supported: false), context(admitted: false)] {
            let panel = session()
            let first = try await open(panel, shown)
            local = lost
            XCTAssertNil(panel.loadHosts(first, proposedModel: "lab/K", read: unexpected))
            XCTAssertNil(panel.state.request)
            let second = try await open(panel, shown)
            let queued = try XCTUnwrap(panel.loadHosts(second, proposedModel: "lab/K", read: unexpected))
            local = lost
            await queued.value
            XCTAssertNil(panel.state.request)
            let third = try await open(panel, shown)
            let gate = Gate()
            let job = try load(panel, third, gate: gate)
            try await gate.wait()
            local = lost
            gate.release()
            await job.value
            guard case .unavailable = panel.state else { return XCTFail("Lost admission") }
            assertIdle(panel)
        }
    }

    func testAssistantPickerHostSessionRefreshAndRevalidationDiscardCompletedListing() async throws {
        let panel = session()
        let first = try await open(panel, context())
        let choice = AssistantPickerSnapshot.Selection(provider: "openrouter", model: "lab/new",
                                                       effort: "high", host: .company("north"))
        try await load(panel, first, model: choice.model).value
        XCTAssertTrue(panel.accepts(choice, for: first))
        let refresh = try XCTUnwrap(panel.refresh(first))
        assertIdle(panel)
        await refresh.value
        let latest = try XCTUnwrap(panel.state.request)
        XCTAssertFalse(panel.accepts(choice, for: latest))
        try await load(panel, latest, model: choice.model).value
        XCTAssertFalse(panel.accepts(choice, for: first))
        XCTAssertTrue(panel.accepts(choice, for: latest))
        local = nil
        panel.revalidate()
        assertIdle(panel)
        XCTAssertNil(panel.state.snapshot)
        XCTAssertFalse(panel.accepts(choice, for: latest))
    }

    func testAssistantPickerHostSessionReentrantLookupKeepsNewerRequestAndProposal() async throws {
        let panel = session()
        let request = try await open(panel, context())
        var refresh: Job?
        onLookup = { refresh = panel.refresh(request) }
        XCTAssertNil(panel.loadHosts(request, proposedModel: "lab/K", read: unexpected))
        try await XCTUnwrap(refresh).value
        let displayed = try XCTUnwrap(panel.state.request)
        XCTAssertFalse(displayed === request)
        let queued = try XCTUnwrap(panel.loadHosts(displayed, proposedModel: "lab/K", read: unexpected))
        onLookup = { panel.clearHosts(displayed) }
        await queued.value
        assertIdle(panel)

        let gate = Gate()
        let old = try load(panel, displayed, slug: "old", gate: gate)
        try await gate.wait()
        var newer: Job?
        onLookup = {
            newer = panel.loadHosts(displayed, proposedModel: "lab/K") { Self.reply($0, slug: "new") }
        }
        gate.release()
        await old.value
        try await XCTUnwrap(newer).value
        XCTAssertEqual(try received(panel).rows.first?.slug, "new")
    }

    func testAssistantPickerHostSessionCancellationWhileQueuedAndSuspended() async throws {
        let panel = session()
        let request = try await open(panel, context())
        let queued = try XCTUnwrap(panel.loadHosts(request, proposedModel: "lab/K", read: unexpected))
        queued.cancel()
        await queued.value
        guard case .failed = panel.hostState else { return XCTFail("Queued cancellation still loading") }

        let gate = Gate()
        let parked = try load(panel, request, slug: "late", gate: gate)
        try await gate.wait()
        let stopped = XCTestExpectation(description: "Cancellation settles before reader returns")
        let observation = panel.$hostState.sink { if case .failed = $0 { stopped.fulfill() } }
        parked.cancel()
        let result = await XCTWaiter.fulfillment(of: [stopped], timeout: 30)
        observation.cancel()
        XCTAssertEqual(result, .completed)
        try await load(panel, request).value
        gate.release()
        await parked.value
        XCTAssertEqual(try received(panel).rows.first?.slug, "north")
    }

    func testAssistantPickerHostSessionProviderClearInvalidProposalAndClosedPanel() async throws {
        let plain = session(router: false)
        let base = try await open(plain, context())
        XCTAssertNil(plain.loadHosts(base, proposedModel: "lab/K", read: unexpected))
        XCTAssertTrue(plain.accepts(try XCTUnwrap(plain.state.snapshot?.current), for: base))
        let panel = session()
        enum Action { case clear, invalidModel, invalidate, dismiss }
        for action in [Action.clear, .invalidModel, .invalidate, .dismiss] {
            let request = try await open(panel, context())
            let gate = Gate()
            let job = try load(panel, request, gate: gate)
            try await gate.wait()
            switch action {
            case .clear: panel.clearHosts(request)
            case .invalidModel: XCTAssertNil(panel.loadHosts(request, proposedModel: "", read: unexpected))
            case .invalidate: panel.invalidate()
            case .dismiss: panel.dismiss()
            }
            XCTAssertTrue(job.isCancelled)
            assertIdle(panel)
            gate.release()
            await job.value
            assertIdle(panel)
            if action == .clear || action == .invalidModel {
                XCTAssertTrue(panel.state.request === request)
            } else {
                XCTAssertNil(panel.loadHosts(request, proposedModel: "lab/K", read: unexpected))
                XCTAssertNil(panel.state.snapshot)
            }
        }
        guard case .closed = panel.state else { return XCTFail("Dismissed session reopened") }
    }

    func testAssistantPickerHostSessionSuspensionDoesNotRetainPanel() async throws {
        var panel: Session? = session()
        weak var observed = panel
        let request = try await open(XCTUnwrap(panel), context())
        let gate = Gate()
        let job = try load(XCTUnwrap(panel), request, gate: gate)
        try await gate.wait()
        panel = nil
        XCTAssertNil(observed)
        XCTAssertTrue(job.isCancelled)
        gate.release()
        await job.value
    }
}
