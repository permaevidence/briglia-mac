import Combine
import Foundation
import XCTest
@testable import BrigliaUI

@MainActor
final class AssistantPickerReadTests: XCTestCase {
    private typealias Reader = AssistantPickerRead
    private typealias Binding = Reader.Binding
    private typealias Session = AssistantPickerSession

    private let computer = "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
    private let sibling = "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"
    private let other = "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9"

    private func binding(_ id: String = "work", generation: String = "one", installation: String = "fixture-install",
                         mainKey: String? = nil, key: String? = nil) -> Binding {
        let target = AssistantTarget(installationID: installation, profileID: id, generation: generation)
        return Binding(target: target, computerKey: mainKey ?? computer, assistantKey: key ?? sibling)
    }

    private var main: Binding { binding("default", key: computer) }

    private func snapshot(_ scope: Binding, providers: String = "", extra: String = "") -> Data {
        let target = #"{"id":"\#(scope.target.profileID)","generation":"\#(scope.target.generation)","key":"\#(scope.assistantKey)"}"#
        let basis = String(repeating: "1", count: 64)
        return Data(#"{"v":2,"computer":"\#(scope.computerKey)","target":\#(target),"basis":"\#(basis)","providers":[\#(providers)]\#(extra)}"#.utf8)
    }

    @MainActor
    private final class Local {
        struct Diagnostic: Error { let detail: String }

        var calls: [(request: Reader.Request, captured: Binding)] = []
        var reply: Data?
        var duringSend: (() -> Void)?
        var context: Session.Context?

        var read: Session.Read {
            Reader { request, captured in
                try await self.send(request, captured)
            }.read
        }

        private func send(_ request: Reader.Request, _ captured: Binding) throws -> Data {
            calls.append((request, captured))
            duringSend?()
            guard let reply else { throw Diagnostic(detail: "fixture-caller " + captured.target.installationID) }
            return reply
        }
    }

    private func expectFailure(_ expected: Reader.Failure, _ read: Session.Read, _ scope: Binding,
                               line: UInt = #line) async {
        do {
            _ = try await read(scope)
            XCTFail("Unexpected success", line: line)
        } catch {
            XCTAssertEqual(error as? Reader.Failure, expected, line: line)
        }
    }

    func testAssistantPickerReadExactDefaultAndWorkRequestsKeepBindingLocal() async throws {
        let first = Data(#"{"v":2,"computer":"79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798","target":{"id":"default","generation":"one","key":"79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"}}"#.utf8)
        let work = Data(#"{"v":2,"computer":"79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798","target":{"id":"work","generation":"one","key":"c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"}}"#.utf8)
        let scopes = [main, binding(), binding(installation: "fixture-caller")]
        let local = Local()
        for scope in scopes {
            let reply = snapshot(scope)
            local.reply = reply
            let delivered = try await local.read(scope)
            XCTAssertEqual(delivered, reply)
        }
        XCTAssertEqual(local.calls.map { $0.captured }, scopes)
        XCTAssertEqual(local.calls.map { $0.request.input }, [first, work, work])
        XCTAssertEqual(local.calls.map { $0.request.profileArguments }, [[], ["--profile", "work"], ["--profile", "work"]])
        for call in local.calls {
            let text = String(decoding: call.request.input, as: UTF8.self)
            XCTAssertFalse(text.contains("fixture-"))
            XCTAssertFalse(text.contains("installationID"))
            XCTAssertFalse(text.contains("callerID"))
            XCTAssertTrue(call.request.input.allSatisfy { $0 > 0x20 && $0 < 0x7f })
        }
    }

    func testAssistantPickerReadMaximumRequestAndLiteralProfile() async throws {
        let id = "9-" + String(repeating: "z", count: 22)
        let token = String(repeating: "Ab9._-00", count: 8)
        let scope = binding(id, generation: token)
        let local = Local()
        local.reply = snapshot(scope)
        _ = try await local.read(scope)
        let request = try XCTUnwrap(local.calls.first?.request)
        XCTAssertEqual(request.profileArguments, ["--profile", id])
        XCTAssertEqual(request.input.count, 281)
        XCTAssertLessThanOrEqual(request.input.count, 1_024)
        let expected = #"{"v":2,"computer":"\#(computer)","target":{"id":"\#(id)","generation":"\#(token)","key":"\#(sibling)"}}"#
        XCTAssertEqual(request.input, Data(expected.utf8))
        await expectFailure(.invalidScope, local.read, binding(id + "z"))
        await expectFailure(.invalidScope, local.read, binding(generation: token + "a"))
        XCTAssertEqual(local.calls.map { $0.captured }, [scope])
    }

    func testAssistantPickerReadMalformedScopesNeverSend() async {
        let local = Local()
        var bad = [binding(installation: ""), binding("default"), binding(key: computer)]
        for id in ["", "all", "shared", "profiles", "Work", "-work", "--profile", "a_b", "a.b",
                   "w ork", "work\n", "default\r\n", "work\u{2028}", "work\0", "wörk", "w\"k"] {
            bad.append(binding(id))
        }
        for token in ["", "two words", "a/b", "one\n", "one\r", "one\u{2029}", "one\0", "\u{212a}", "one\\"] {
            bad.append(binding(generation: token))
        }
        for key in ["", String(computer.dropLast()), computer + "0", computer + "\n", sibling + "\r\n",
                    computer.uppercased(), String(repeating: "g", count: 64), String(repeating: "0", count: 63) + "\n"] {
            bad.append(binding(mainKey: key))
            bad.append(binding(key: key))
        }
        for scope in bad { await expectFailure(.invalidScope, local.read, scope) }
        XCTAssertTrue(local.calls.isEmpty)
    }

    func testAssistantPickerReadRejectsChangedDestinationWithoutRetry() async {
        let local = Local()
        let scope = binding()
        let foreign = [main, binding("side"), binding(generation: "One"), binding(mainKey: other), binding(key: other)]
        for destination in foreign {
            local.reply = snapshot(destination)
            await expectFailure(.invalidReply, local.read, scope)
        }
        XCTAssertEqual(local.calls.map { $0.captured }, Array(repeating: scope, count: foreign.count))
        XCTAssertTrue(local.calls.allSatisfy { $0.request.profileArguments == ["--profile", "work"] })
    }

    func testAssistantPickerReadOnlyOneCompactSnapshot() async throws {
        let local = Local()
        let scope = binding()
        let valid = snapshot(scope)
        let text = String(decoding: valid, as: UTF8.self)
        var invalid: [Data] = []
        invalid.append(Data())
        invalid.append(Data([0xff]) + valid)
        invalid.append(Data(valid.dropLast()))
        invalid.append(valid + valid)
        invalid.append(valid + Data("{}".utf8))
        invalid.append(valid + Data("\n".utf8))
        invalid.append(valid + Data([0]))
        invalid.append(Data((" " + text).utf8))
        invalid.append(Data(text.replacingOccurrences(of: ":2,", with: ": 2,").utf8))
        invalid.append(Data(text.replacingOccurrences(of: ":2,", with: #":2,"\u0076":2,"#).utf8))
        invalid.append(Data(#"{"ok":true,"picker":\#(text)}"#.utf8))
        invalid.append(snapshot(scope, providers: "{}"))
        for data in invalid {
            local.reply = data
            await expectFailure(.invalidReply, local.read, scope)
        }
        XCTAssertEqual(local.calls.count, invalid.count)
        // A newer CLI may say more than this app knows.
        let newer = snapshot(scope, extra: #","error":"fixture-caller""#)
        local.reply = newer
        let delivered = try await local.read(scope)
        XCTAssertEqual(delivered, newer)
    }

    func testAssistantPickerReadExactSnapshotByteLimit() async throws {
        let scope = binding()
        func record(_ modelLabel: String, _ providerLabel: String) -> Data {
            let models = (0..<64).map { index in
                #"{"id":"m\#(index)","label":"\#(modelLabel)","efforts":["low"],"default_effort":"low"}"#
            }.joined(separator: ",")
            let row = #"{"id":"openai","label":"\#(providerLabel)","model":"m0","effort":"low","models":[\#(models)]}"#
            return snapshot(scope, providers: row)
        }
        let room = 20_000 - record("", "").count
        let label = String(repeating: "M", count: room / 64 - 1)
        let provider = String(repeating: "P", count: room % 64 + 64)
        let limit = record(label, provider)
        let over = record(label, provider + "x")
        XCTAssertEqual(limit.count, 20_000)
        XCTAssertEqual(over.count, 20_001)
        let local = Local()
        local.reply = limit
        let delivered = try await local.read(scope)
        XCTAssertEqual(delivered, limit)
        local.reply = over
        await expectFailure(.invalidReply, local.read, scope)
        XCTAssertEqual(local.calls.count, 2)
    }

    func testAssistantPickerReadTransportErrorsHaveFixedCategories() async {
        let local = Local()
        await expectFailure(.unavailable, local.read, binding())
        XCTAssertEqual(local.calls.map { $0.captured }, [binding()])
        let cancelled = Reader { _, _ in throw CancellationError() }
        await expectFailure(.cancelled, cancelled.read, binding())
    }

    func testAssistantPickerReadCancellationBeforeSendAndOnReturn() async {
        let scope = binding()
        for before in [true, false] {
            let local = Local()
            local.reply = snapshot(scope)
            if !before {
                local.duringSend = { withUnsafeCurrentTask { $0?.cancel() } }
            }
            // Cancel only the child read. The transport deliberately returns
            // a valid record even when it has just cancelled its caller.
            let done = XCTestExpectation(description: "cancelled read finished")
            let job = Task { @MainActor in
                if before { withUnsafeCurrentTask { $0?.cancel() } }
                await self.expectFailure(.cancelled, local.read, scope)
                done.fulfill()
            }
            defer { job.cancel() }
            let result = await XCTWaiter.fulfillment(of: [done], timeout: 30)
            XCTAssertEqual(result, .completed)
            XCTAssertEqual(local.calls.map { $0.captured }, before ? [] : [scope])
        }
    }

    private func context(_ work: Binding, supported: Bool = true, admitted: Bool = true,
                         busy: Bool = true) throws -> Session.Context {
        func row(_ binding: Binding, busy: Bool) -> AssistantGridSnapshot.Row {
            let id = binding.target
            let activity = BreeActivity(instance: id.profileID, image: 1, started: 1, working: busy)
            return .init(id: id, name: "Work", character: id.profileID == "default" ? .bree : .ginger,
                         provider: "AI", state: .activity(activity, observedAt: 10), canChooseProvider: true,
                         canOpenSettings: false, canRetry: false)
        }
        let peer = binding("default", installation: work.target.installationID, key: computer)
        let rows = [row(peer, busy: true), row(work, busy: busy)]
        let grid = try XCTUnwrap(AssistantGridSnapshot(computer: "Desktop", rows: rows,
                                                       canCreate: false, canManagePhones: false))
        return Session.Context(grid: grid, binding: work, supportsPickerV2: supported, admitted: admitted)
    }

    private func choice(_ work: Binding, applied: Bool) -> Data {
        let chat = #"{"id":"chatgpt","label":"Chat","model":"small","effort":"low","models":[{"id":"small","label":"Small","efforts":["low"],"default_effort":"low"}]}"#
        let router = #"{"id":"openrouter","label":"Router","model":"vendor/large","effort":"high","models":[{"id":"vendor/large","label":"Large model","efforts":["high"],"default_effort":"high","host":"company"}]}"#
        let selection = #"{"provider":"openrouter","model":"vendor/large","effort":"high","host":"company"}"#
        let status = applied ? "applied" : "pending"
        let active = applied ? "openrouter" : "chatgpt"
        let change = #","active":"\#(active)","change":{"op_id":"pick-1","status":"\#(status)","selection":\#(selection)}"#
        return snapshot(work, providers: chat + "," + router, extra: change)
    }

    /// Observe publication with a deadline, including when a job has already finished.
    private func finish(_ session: Session, _ task: Task<Void, Never>?) async throws {
        let job = try XCTUnwrap(task)
        let done = XCTestExpectation(description: "session left loading")
        let observation = session.$state.sink { state in
            if case .loading = state { return }
            done.fulfill()
        }
        defer { observation.cancel() }
        let result = await XCTWaiter.fulfillment(of: [done], timeout: 30)
        guard result == .completed else {
            job.cancel()
            XCTFail("Session did not finish")
            throw CancellationError()
        }
    }

    func testAssistantPickerReadSessionPendingAppliedAndFailedRefresh() async throws {
        let work = binding()
        let shown = try context(work)
        let local = Local()
        local.context = shown
        local.reply = choice(work, applied: false)
        let session = Session(current: { _ in local.context }, read: local.read)
        try await finish(session, session.open(.provider(work.target), shown: shown))
        let busy = try XCTUnwrap(session.state.snapshot)
        XCTAssertEqual(busy.binding, work)
        XCTAssertEqual(busy.current, .init(provider: "chatgpt", model: "small", effort: "low", host: nil))
        XCTAssertEqual(busy.pending, .init(provider: "openrouter", model: "vendor/large", effort: "high",
                                           host: .company("company")))

        local.context = try context(work, busy: false)
        local.reply = choice(work, applied: true)
        let pending = try XCTUnwrap(session.state.request)
        try await finish(session, session.refresh(pending))
        let updated = try XCTUnwrap(session.state.snapshot)
        XCTAssertEqual(updated.binding, work)
        XCTAssertEqual(updated.change?.status, .applied)
        XCTAssertEqual(updated.current, busy.pending)
        XCTAssertNil(updated.pending)
        XCTAssertNil(session.refresh(pending))

        local.reply = nil
        let applied = try XCTUnwrap(session.state.request)
        let refresh = session.refresh(applied)
        XCTAssertNil(session.state.snapshot)
        try await finish(session, refresh)
        guard case .failed = session.state else { return XCTFail("Expected failed refresh") }
        XCTAssertNil(session.state.snapshot)
        XCTAssertEqual(local.calls.map { $0.captured }, [work, work, work])
        XCTAssertTrue(local.calls.allSatisfy { $0.request.profileArguments == ["--profile", "work"] })
    }

    func testAssistantPickerReadSessionDiscardsReplyAfterLocalReplacement() async throws {
        let work = binding()
        let shown = try context(work)
        // The two installations have identical public request and reply fields.
        let replacement = try context(binding(installation: "another-install"))
        let local = Local()
        local.context = shown
        local.reply = choice(work, applied: false)
        local.duringSend = { [weak local] in local?.context = replacement }
        let session = Session(current: { _ in local.context }, read: local.read)
        try await finish(session, session.open(.provider(work.target), shown: shown))
        guard case .unavailable = session.state else { return XCTFail("Expected invalidation") }
        XCTAssertNil(session.state.request)
        XCTAssertNil(session.state.snapshot)
        XCTAssertEqual(local.calls.map { $0.captured }, [work])
    }

    func testAssistantPickerReadUnsupportedAndLegacyRemainIndependent() async throws {
        let work = binding()
        let local = Local()
        let session = Session(current: { _ in local.context }, read: local.read)
        for shown in try [context(work, supported: false), context(work, admitted: false)] {
            local.context = shown
            XCTAssertNil(session.open(.provider(work.target), shown: shown))
            guard case .unavailable = session.state else { return XCTFail("Expected unavailable") }
        }
        XCTAssertTrue(local.calls.isEmpty)

        let model = #"{"id":"small","label":"Small","efforts":["low"],"default_effort":"low"}"#
        let row = #"{"id":"openai","model":"small","effort":"low","models":[\#(model)]}"#
        let picker = #"{"basis":"\#(computer)","active":"openai","providers":[\#(row)]}"#
        let profiles = #"{"openai":{"configured":true,"model":"small","effort":"low"}}"#
        let legacy = Data(#"{"ok":true,"capabilities":["route_picker_v1"],"providers":{"active":"openai","profiles":\#(profiles),"servers":[]},"settings_pending":[],"route_picker":\#(picker)}"#.utf8)
        let reply = try XCTUnwrap(RoutePicker.decodeReply(legacy))
        XCTAssertEqual(ProviderStatus.parse(reply)?.routePicker?.current?.model, "small")
        local.reply = legacy
        await expectFailure(.invalidReply, local.read, work)
        XCTAssertEqual(local.calls.map { $0.captured }, [work])
    }
}
