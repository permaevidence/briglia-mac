import Foundation
import XCTest
@testable import BrigliaUI

@MainActor
final class AssistantPickerChoiceTests: XCTestCase {
    private typealias Session = AssistantPickerSession
    private typealias Context = Session.Context
    private typealias Binding = Session.Binding
    private typealias Choice = AssistantPickerChoice
    private typealias Selection = AssistantPickerSnapshot.Selection
    private typealias Job = Task<Void, Never>

    private let computer = String(repeating: "a", count: 64)
    private let sibling = String(repeating: "b", count: 64)
    private let basis = String(repeating: "1", count: 64)
    private let nextBasis = String(repeating: "2", count: 64)
    private let operation = UUID(uuidString: "B3FE0012-8765-4321-9ABC-1234567890AB")!
    private let plain = Selection(provider: "openai", model: #"lab/K"\x"#, effort: "xhigh", host: nil)

    private func router(_ host: AssistantPickerSnapshot.Host? = .automatic, model: String = "lab/base",
                        effort: String = "high") -> Selection {
        Selection(provider: "openrouter", model: model, effort: effort, host: host)
    }

    private func context(main: Bool = false, installation: String = "local-desktop", generation: String = "W.2",
                         computerKey: String? = nil, key: String? = nil, supported: Bool = true,
                         admitted: Bool = true, enabled: Bool = true) throws -> Context {
        typealias Grid = AssistantGridSnapshot
        let first = AssistantTarget(installationID: installation, profileID: "default", generation: "M.1")
        let work = AssistantTarget(installationID: installation, profileID: "work", generation: generation)
        let rows = [first, work].map {
            Grid.Row(id: $0, name: "Same", character: $0 == first ? .bree : .ginger, provider: "AI",
                     state: .off, canChooseProvider: enabled, canOpenSettings: false, canRetry: false)
        }
        let grid = try XCTUnwrap(Grid(computer: "Desktop", rows: rows, canCreate: false, canManagePhones: false))
        let binding = Binding(target: main ? first : work, computerKey: computerKey ?? computer,
                              assistantKey: main ? computer : (key ?? sibling))
        return Context(grid: grid, binding: binding, supportsPickerV2: supported, admitted: admitted)
    }

    private var workTarget: String { #"{"id":"work","generation":"W.2","key":"\#(sibling)"}"# }
    private var mainTarget: String { #"{"id":"default","generation":"M.1","key":"\#(computer)"}"# }

    private func menu(main: Bool = false, updated: Bool = false, status: String? = nil) -> Data {
        let base = #"{"id":"lab/base","label":"Base","efforts":["high"],"default_effort":"high","host":"remembered","preset":"north"}"#
        let router = #"{"id":"openrouter","label":"Router","model":"lab/base","effort":"high","models":[\#(base)]}"#
        let model = #"{"id":"lab/K\"\\x","label":"Lab","efforts":["default","xhigh"],"default_effort":"default"}"#
        let plain = #"{"id":"openai","label":"Other","model":"lab/K\"\\x","effort":"default","models":[\#(model)]}"#
        let selection = #"{"provider":"openrouter","model":"lab/base","effort":"high","host":"automatic"}"#
        var text = #"{"v":2,"computer":"\#(computer)","target":\#(main ? mainTarget : workTarget),"basis":"\#(updated ? nextBasis : basis)""#
        text += #","providers":[\#(plain),\#(router)],"active":"openai""#
        if let status {
            text += #","change":{"op_id":"B3FE0012-8765-4321-9ABC-1234567890AB","status":"\#(status)","selection":\#(selection)}"#
        }
        return Data((text + "}").utf8)
    }

    // Independent inner fixtures. Never construct a reply from sent bytes.
    private func reply(_ code: String = "applied", main: Bool = false) -> String {
        #"{"v":2,"action":"pick","op_id":"B3FE0012-8765-4321-9ABC-1234567890AB","computer":"\#(computer)","target":\#(main ? mainTarget : workTarget),"code":"\#(code)"}"#
    }

    private func listing(model: String = "lab/new", stale: Bool = false) -> Data {
        let query = #"{"v":2,"computer":"\#(computer)","target":\#(workTarget),"basis":"\#(stale ? nextBasis : basis)","model":"\#(model)"}"#
        let metadata = #"{"id":"\#(model)","label":"New","efforts":["high"],"default_effort":"high","host":"automatic"}"#
        let row = #"{"slug":"north","name":"North","degraded":false}"#
        return Data(#"{"query":\#(query),"model":\#(metadata),"rows":[\#(row)]}"#.utf8)
    }

    // Timeouts only bound a broken test. The transport ignores cancellation.
    @MainActor
    private final class Gate {
        private let entered = XCTestExpectation(description: "pick entered")
        private let resume = XCTestExpectation(description: "pick released")
        private var released = false

        func park() async {
            entered.fulfill()
            let result = await XCTWaiter.fulfillment(of: [resume], timeout: 30)
            XCTAssertEqual(result, .completed)
        }

        func wait() async throws {
            let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
            guard result == .completed else {
                XCTFail("Pick never entered transport")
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
    private final class Local {
        struct Diagnostic: Error { let detail: String }

        var current: Context?
        var grant: Binding?
        var menu = Data()
        var answer: Data?
        var gate: Gate?
        var onLookup: (() -> Void)?
        var onEntry: (() -> Void)?
        var reads = 0
        var calls: [(request: Choice.Request, binding: Binding)] = []
        var admitted: [Binding] = []

        func session() -> Session {
            Session(current: { _ in
                let context = self.current
                let action = self.onLookup
                self.onLookup = nil
                action?()
                return context
            }, read: { _ in await self.read() })
        }

        private func read() -> Data {
            reads += 1
            return menu
        }

        var adapter: Choice {
            Choice { request, captured in
                self.calls.append((request, captured))
                guard self.grant == captured else { throw Diagnostic(detail: "local denial") }
                self.admitted.append(captured)
                self.onEntry?()
                await self.gate?.park()
                guard self.grant == captured, let data = self.answer else {
                    throw Diagnostic(detail: captured.target.installationID)
                }
                return data
            }
        }
    }

    @discardableResult
    private func open(_ panel: Session, _ local: Local, main: Bool = false) async throws -> Session.Request {
        let shown = try context(main: main)
        local.current = shown
        local.grant = shown.binding
        local.menu = menu(main: main)
        local.answer = Data(reply(main: main).utf8)
        let task = try XCTUnwrap(panel.open(.provider(shown.binding.target), shown: shown))
        await task.value
        XCTAssertEqual(panel.state.snapshot?.binding, shown.binding)
        return try XCTUnwrap(panel.state.request)
    }

    private func control(_ panel: Session, _ selection: Selection) throws -> Session.ChoiceControl {
        let request = try XCTUnwrap(panel.state.request)
        return try XCTUnwrap(panel.choiceControl(for: request, selection: selection))
    }

    private func send(_ panel: Session, _ local: Local, _ selection: Selection) throws -> Job {
        let tap = try control(panel, selection)
        return try XCTUnwrap(panel.submit(tap, using: local.adapter, operationID: operation))
    }

    private func load(_ panel: Session, _ request: Session.Request, _ data: Data) throws -> Job {
        try XCTUnwrap(panel.loadHosts(request, proposedModel: "lab/new") { _ in data })
    }

    func testAssistantPickerChoiceExactMainAndWork() async throws {
        let local = Local()
        let panel = local.session()
        let main = try await open(panel, local, main: true)
        try await send(panel, local, plain).value
        let first = try XCTUnwrap(local.calls.first)
        let expected = #"{"v":2,"action":"pick","op_id":"B3FE0012-8765-4321-9ABC-1234567890AB","computer":"\#(computer)","target":\#(mainTarget),"choice":{"basis":"\#(basis)","selection":{"provider":"openai","model":"lab/K\"\\x","effort":"xhigh"}}}"#
        XCTAssertEqual(first.request.input, Data(expected.utf8))
        XCTAssertEqual(first.request.profileArguments, [])
        XCTAssertEqual(first.binding, main.binding)
        XCTAssertEqual(panel.choiceState, .requiresRefresh(operation, .receipt(.applied)))
        XCTAssertEqual(panel.state.snapshot?.current?.effort, "default")

        let work = try await open(panel, local)
        try await load(panel, work, listing()).value
        try await send(panel, local, router(.company("north"), model: "lab/new")).value
        let second = try XCTUnwrap(local.calls.last)
        let manual = #"{"v":2,"action":"pick","op_id":"B3FE0012-8765-4321-9ABC-1234567890AB","computer":"\#(computer)","target":\#(workTarget),"choice":{"basis":"\#(basis)","selection":{"provider":"openrouter","model":"lab/new","effort":"high","host":"north"}}}"#
        XCTAssertEqual(second.request.input, Data(manual.utf8))
        XCTAssertEqual(second.request.profileArguments, ["--profile", "work"])
        XCTAssertEqual(second.binding, work.binding)
        XCTAssertEqual(panel.choiceState, .requiresRefresh(operation, .receipt(.applied)))
        XCTAssertEqual(local.admitted, [main.binding, work.binding])
        for call in local.calls {
            XCTAssertLessThanOrEqual(call.request.input.count, 4_096)
            XCTAssertFalse(String(decoding: call.request.input, as: UTF8.self).contains("local-desktop"))
        }
    }

    func testAssistantPickerChoiceHostPoliciesAndKnownCodes() async throws {
        let local = Local()
        let panel = local.session()
        let policies: [(AssistantPickerSnapshot.Host, String)] = [
            (.automatic, "automatic"), (.preset, "default"), (.remembered, "remembered")
        ]
        let codes: [(String, Choice.Code)] = [
            ("applied", .applied), ("pending", .pending), ("stale", .stale), ("conflict", .conflict),
            ("unavailable", .unavailable), ("invalid", .invalid), ("busy", .busy), ("revoked", .revoked),
            ("failed", .failed), ("expired", .expired), ("name_taken", .nameTaken),
            ("character_taken", .characterTaken), ("stop_failed", .stopFailed), ("update_host", .updateHost),
            ("full", .full)
        ]
        for (index, pair) in codes.enumerated() {
            try await open(panel, local)
            let (host, spelling) = policies[index % policies.count]
            let (word, code) = pair
            local.answer = Data(reply(word).utf8)
            try await send(panel, local, router(host)).value
            let bytes = try XCTUnwrap(local.calls.last?.request.input)
            XCTAssertTrue(String(decoding: bytes, as: UTF8.self).hasSuffix(#","host":"\#(spelling)"}}}"#))
            XCTAssertEqual(panel.choiceState, .requiresRefresh(operation, .receipt(code)))
            XCTAssertEqual(panel.state.snapshot?.current?.provider, "openai")
        }
        XCTAssertEqual(local.calls.count, codes.count)
    }

    func testAssistantPickerChoiceRejectsInvalidMenuAndObsoleteListings() async throws {
        let local = Local()
        let panel = local.session()
        let request = try await open(panel, local)
        let manual = router(.company("north"), model: "lab/new")
        let invalid: [Selection] = [
            router(nil), router(.company("north")), router(effort: "max"), manual,
            Selection(provider: "openai", model: plain.model, effort: "high", host: nil),
            Selection(provider: "openai", model: plain.model, effort: plain.effort, host: .automatic),
            Selection(provider: "openai", model: #"lab/K"\x"#, effort: plain.effort, host: nil)
        ]
        for choice in invalid {
            let tap = try control(panel, choice)
            XCTAssertNil(panel.submit(tap, using: local.adapter))
        }
        let before = try control(panel, router())
        for data in [listing(stale: true), listing(model: "lab/other")] {
            let loading = try load(panel, request, data)
            XCTAssertNil(panel.choiceControl(for: request, selection: manual))
            await loading.value
            guard case .failed = panel.hostState else { return XCTFail("Expected failed listing") }
            XCTAssertNil(panel.choiceControl(for: request, selection: manual))
        }
        try await load(panel, request, listing()).value
        for invalidChoice in [plain, router(), router(.company("other"), model: "lab/new")] {
            XCTAssertNil(panel.submit(try control(panel, invalidChoice), using: local.adapter))
        }
        let old = try control(panel, manual)
        try await load(panel, request, listing()).value
        XCTAssertNil(panel.submit(old, using: local.adapter))
        let queued = try send(panel, local, manual)
        panel.clearHosts(request)
        await queued.value
        XCTAssertNil(panel.submit(before, using: local.adapter))
        XCTAssertTrue(local.calls.isEmpty)
    }

    func testAssistantPickerChoicePendingAppliedAndNewBasisRequireRead() async throws {
        let local = Local()
        let panel = local.session()
        let first = try await open(panel, local)
        let old = try control(panel, router())
        local.answer = Data(reply("pending").utf8)
        try await send(panel, local, router()).value
        XCTAssertEqual(panel.choiceState, .requiresRefresh(operation, .receipt(.pending)))
        XCTAssertNil(panel.state.snapshot?.pending)
        XCTAssertEqual(local.reads, 1)
        XCTAssertNil(panel.submit(old, using: local.adapter))
        XCTAssertNil(panel.choiceControl(for: first, selection: plain))
        local.menu = menu(status: "pending")
        try await XCTUnwrap(panel.refresh(first)).value
        let pending = try XCTUnwrap(panel.state.request)
        XCTAssertEqual(panel.state.snapshot?.pending, router())
        XCTAssertEqual(panel.state.snapshot?.current?.provider, "openai")
        XCTAssertTrue(panel.accepts(plain, for: pending))
        XCTAssertNil(panel.choiceControl(for: pending, selection: plain))
        local.menu = menu(updated: true, status: "applied")
        try await XCTUnwrap(panel.refresh(pending)).value
        XCTAssertEqual(panel.state.snapshot?.current?.provider, "openai")
        XCTAssertNil(panel.submit(old, using: local.adapter))
        XCTAssertNil(panel.choiceControl(for: first, selection: router()))
        local.answer = Data(reply("stale").utf8)
        try await send(panel, local, plain).value
        XCTAssertEqual(panel.choiceState, .requiresRefresh(operation, .receipt(.stale)))
        let sent = try XCTUnwrap(local.calls.last?.request.input)
        XCTAssertTrue(String(decoding: sent, as: UTF8.self).contains(#""basis":"\#(nextBasis)""#))
        XCTAssertEqual(local.reads, 3)
        XCTAssertEqual(local.calls.count, 2)
    }

    func testAssistantPickerChoiceStrictInnerResultAndCorrelation() async throws {
        let local = Local()
        let panel = local.session()
        let valid = reply()
        var invalid: [Data] = []
        func replace(_ old: String, _ replacement: String) {
            XCTAssertTrue(valid.contains(old))
            invalid.append(Data(valid.replacingOccurrences(of: old, with: replacement).utf8))
        }
        for value in ["true", "1", "2.0", "2e0", "02", #""2""#, " 2"] {
            replace(#""v":2"#, #""v":\#(value)"#)
        }
        replace(#""v":2"#, #""v":2,"\u0076":2"#)
        replace(#""key":"#, #""\u006bey":"\#(sibling)","key":"#)
        replace(#""code":"#, #""code":"failed","code":"#)
        replace(#","key":"\#(sibling)""#, "")
        replace("pick", "edit")
        replace("work", "side")
        replace("W.2", "W.3")
        replace(sibling, computer)
        replace(computer, nextBasis)
        replace("B3FE0012", "b3fe0012")
        replace("applied", "success")
        replace(#""applied""#, "null")
        replace(#""applied"}"#, #""applied",}"#)
        replace(#"},"code""#, #",},"code""#)
        invalid.append(Data(reply(main: true).utf8))
        invalid.append(Data(#"{"ok":true,"operation":\#(valid)}"#.utf8))
        invalid.append(Data(#"{"ok":true,"route_picker":{}}"#.utf8))
        invalid.append(Data((valid + valid).utf8))
        invalid.append(Data((valid + "\n").utf8))
        invalid.append(Data(valid.dropLast().utf8))
        invalid.append(Data([0xff]))
        invalid.append(Data())
        invalid.append(Data(repeating: 0x7b, count: 4_097))
        for (index, bytes) in invalid.enumerated() {
            let request = try await open(panel, local)
            local.answer = bytes
            try await send(panel, local, plain).value
            XCTAssertEqual(panel.choiceState, .requiresRefresh(operation, .unknown), "fixture \(index)")
            XCTAssertTrue(panel.state.request === request)
            XCTAssertNil(panel.choiceControl(for: request, selection: plain))
        }
        XCTAssertEqual(local.calls.count, invalid.count)
        try await open(panel, local)
        let escaped = valid.replacingOccurrences(of: "pick", with: #"p\u0069ck"#)
        local.answer = Data(escaped.utf8)
        try await send(panel, local, plain).value
        XCTAssertEqual(panel.choiceState, .requiresRefresh(operation, .receipt(.applied)))

        // A newer CLI can say more. Only a code that this app knows confirms anything.
        let newer = valid.replacingOccurrences(of: #""code":"#, with: #""note":["Fatto: già pronto"],"revision":1,"code":"#)
            .replacingOccurrences(of: #""key":"#, with: #""extra":null,"key":"#)
        let results: [(String, Choice.Outcome)] = [
            (newer, .receipt(.applied)), (newer.replacingOccurrences(of: "applied", with: "scheduled"), .unknown)
        ]
        for (text, outcome) in results {
            try await open(panel, local)
            local.answer = Data(text.utf8)
            try await send(panel, local, plain).value
            XCTAssertEqual(panel.choiceState, .requiresRefresh(operation, outcome))
        }
    }

    func testAssistantPickerChoiceUnsupportedAndReadOnlyBehavior() async throws {
        let local = Local()
        let panel = local.session()
        for shown in try [context(supported: false), context(enabled: false), context(admitted: false)] {
            local.current = shown
            XCTAssertNil(panel.open(.provider(shown.binding.target), shown: shown))
            XCTAssertNil(panel.state.request)
        }
        XCTAssertEqual(local.reads, 0)
        let request = try await open(panel, local)
        XCTAssertTrue(panel.accepts(plain, for: request))
        _ = try control(panel, plain)
        try await XCTUnwrap(panel.refresh(request)).value
        XCTAssertEqual(panel.state.snapshot?.current?.provider, "openai")
        XCTAssertEqual(panel.choiceState, .idle)
        XCTAssertEqual(local.reads, 2)
        XCTAssertTrue(local.calls.isEmpty)
    }

    func testAssistantPickerChoiceAdmissionAtTapEntryAndDelivery() async throws {
        let changed = String(repeating: "c", count: 64)
        let losses: [Context?] = try [
            nil, context(supported: false), context(admitted: false), context(enabled: false),
            context(installation: "replacement"), context(generation: "W.3"),
            context(computerKey: changed), context(key: changed), context(main: true)
        ]
        for lost in losses {
            let local = Local()
            let panel = local.session()
            try await open(panel, local)
            let old = try control(panel, plain)
            local.current = lost
            XCTAssertNil(panel.submit(old, using: local.adapter))
            XCTAssertNil(panel.state.request)

            try await open(panel, local)
            let queued = try send(panel, local, plain)
            local.current = lost
            await queued.value
            XCTAssertNil(panel.state.request)
            XCTAssertTrue(local.calls.isEmpty)

            let work = try await open(panel, local)
            let gate = Gate()
            defer { gate.release() }
            local.gate = gate
            let job = try send(panel, local, plain)
            try await gate.wait()
            local.current = lost
            gate.release()
            await job.value
            guard case .unavailable = panel.state else { return XCTFail("Stale delivery") }
            XCTAssertEqual(panel.choiceState, .idle)
            XCTAssertEqual(local.admitted, [work.binding])
        }
    }

    func testAssistantPickerChoiceListingAndGrantChangeDuringSend() async throws {
        for revoked in [false, true] {
            let local = Local()
            let panel = local.session()
            let work = try await open(panel, local)
            try await load(panel, work, listing()).value
            let gate = Gate()
            defer { gate.release() }
            local.gate = gate
            let job = try send(panel, local, router(.company("north"), model: "lab/new"))
            try await gate.wait()
            try await load(panel, work, listing()).value
            if revoked { local.current = try context(admitted: false) }
            gate.release()
            await job.value
            if revoked {
                XCTAssertNil(panel.state.request)
                XCTAssertEqual(panel.choiceState, .idle)
            } else {
                XCTAssertTrue(panel.state.request === work)
                XCTAssertEqual(panel.choiceState, .requiresRefresh(operation, .unknown))
            }
            XCTAssertEqual(local.admitted, [work.binding])
        }
    }

    func testAssistantPickerChoiceReentrantAndOverlappingTaps() async throws {
        let local = Local()
        let panel = local.session()
        let work = try await open(panel, local)
        let first = try control(panel, router())
        let second = try control(panel, plain)
        let gate = Gate()
        defer { gate.release() }
        local.gate = gate
        var attempts = 0
        let again: () -> Void = {
            attempts += 1
            XCTAssertNil(panel.submit(second, using: local.adapter))
        }
        local.onLookup = again
        local.onEntry = again
        defer { local.onEntry = nil }
        let job = try XCTUnwrap(panel.submit(first, using: local.adapter, operationID: operation))
        XCTAssertNil(panel.submit(first, using: local.adapter))
        local.onLookup = again
        try await gate.wait()
        XCTAssertEqual(panel.choiceState, .submitting(operation))
        XCTAssertEqual(attempts, 3)
        XCTAssertNil(panel.submit(second, using: local.adapter))
        local.onLookup = again
        gate.release()
        await job.value
        XCTAssertEqual(attempts, 4)
        XCTAssertEqual(local.calls.count, 1)
        XCTAssertEqual(local.admitted, [work.binding])
        XCTAssertEqual(panel.choiceState, .requiresRefresh(operation, .receipt(.applied)))
        XCTAssertNil(panel.submit(second, using: local.adapter))
        XCTAssertNil(panel.choiceControl(for: work, selection: plain))
    }

    func testAssistantPickerChoiceReentrantSelectionChange() async throws {
        let local = Local()
        let panel = local.session()
        let work = try await open(panel, local)
        let first = try control(panel, plain)
        var refresh: Job?
        local.onLookup = { refresh = panel.refresh(work) }
        XCTAssertNil(panel.submit(first, using: local.adapter))
        try await XCTUnwrap(refresh).value
        let queued = try send(panel, local, plain)
        local.onLookup = { panel.dismiss() }
        await queued.value
        XCTAssertTrue(local.calls.isEmpty)
        try await open(panel, local)
        local.onEntry = { local.onLookup = { panel.dismiss() } }
        defer { local.onEntry = nil }
        try await send(panel, local, plain).value
        guard case .closed = panel.state else { return XCTFail("Dismissal was lost") }
        XCTAssertEqual(panel.choiceState, .idle)
        XCTAssertEqual(local.calls.count, 1)
    }

    func testAssistantPickerChoiceRefreshDismissAndSwitchABA() async throws {
        enum Change { case refresh, dismiss, switchBack, revokeAndRestore }
        for change in [Change.refresh, .dismiss, .switchBack, .revokeAndRestore] {
            let local = Local()
            let panel = local.session()
            let first = try await open(panel, local)
            let stale = try control(panel, plain)
            let gate = Gate()
            defer { gate.release() }
            local.gate = gate
            let job = try send(panel, local, router())
            try await gate.wait()
            switch change {
            case .refresh:
                try await XCTUnwrap(panel.refresh(first)).value
            case .dismiss:
                panel.dismiss()
            case .switchBack:
                let main = try await open(panel, local, main: true)
                XCTAssertNil(panel.choiceControl(for: main, selection: plain))
                try await open(panel, local)
            case .revokeAndRestore:
                local.current = try context(admitted: false)
                panel.revalidate()
                local.current = try context()
                panel.revalidate()
                XCTAssertNil(panel.state.request)
            }
            let latest = panel.state.request
            XCTAssertFalse(latest === first)
            XCTAssertFalse(job.isCancelled)
            XCTAssertNil(panel.submit(stale, using: local.adapter))
            gate.release()
            await job.value
            XCTAssertTrue(panel.state.request === latest)
            XCTAssertEqual(panel.choiceState, .idle)
            XCTAssertNil(panel.submit(stale, using: local.adapter))
            XCTAssertEqual(local.admitted, [first.binding])
            if let latest {
                XCTAssertEqual(latest.binding, first.binding)
                XCTAssertEqual(panel.state.snapshot?.current?.provider, "openai")
            } else {
                XCTAssertNil(panel.state.snapshot)
            }
        }
    }

    func testAssistantPickerChoiceCancellationBeforeAndAfterEntry() async throws {
        let local = Local()
        let panel = local.session()
        let work = try await open(panel, local)
        let queued = try send(panel, local, plain)
        queued.cancel()
        await queued.value
        XCTAssertTrue(local.calls.isEmpty)
        XCTAssertEqual(panel.choiceState, .idle)
        let gate = Gate()
        defer { gate.release() }
        local.gate = gate
        let job = try send(panel, local, plain)
        try await gate.wait()
        job.cancel()
        XCTAssertNil(panel.choiceControl(for: work, selection: plain))
        gate.release()
        await job.value
        XCTAssertEqual(panel.choiceState, .requiresRefresh(operation, .unknown))
        XCTAssertEqual(local.admitted, [work.binding])
        XCTAssertNil(panel.choiceControl(for: work, selection: plain))
        XCTAssertEqual(local.reads, 1)
    }

    func testAssistantPickerChoiceIndependentGrantAndLostReply() async throws {
        enum Loss { case destination, revoked, missingReply }
        for loss in [Loss.destination, .revoked, .missingReply] {
            let local = Local()
            let panel = local.session()
            let work = try await open(panel, local)
            let tap = try control(panel, router())
            let gate = Gate()
            defer { gate.release() }
            if loss == .destination {
                local.grant = try context(installation: "replacement").binding
            } else {
                local.gate = gate
            }
            let job = try XCTUnwrap(panel.submit(tap, using: local.adapter, operationID: operation))
            if loss != .destination {
                try await gate.wait()
                if loss == .revoked { local.grant = nil } else { local.answer = nil }
                gate.release()
            }
            await job.value
            XCTAssertEqual(panel.choiceState, .requiresRefresh(operation, .unknown))
            XCTAssertEqual(panel.state.snapshot?.current?.provider, "openai")
            XCTAssertNil(panel.submit(tap, using: local.adapter))
            XCTAssertEqual(local.reads, 1)
            local.grant = work.binding
            local.menu = loss == .destination ? menu() : menu(updated: true, status: "pending")
            try await XCTUnwrap(panel.refresh(work)).value
            XCTAssertEqual(panel.state.snapshot?.pending, loss == .destination ? nil : router())
            XCTAssertEqual(local.calls.count, 1)
            XCTAssertEqual(local.admitted, loss == .destination ? [] : [work.binding])
        }
    }
}
