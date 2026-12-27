import Foundation
import XCTest
@testable import BrigliaUI

@MainActor
final class AssistantPickerDraftTests: XCTestCase {
    private typealias Draft = AssistantPickerDraft
    private typealias Session = AssistantPickerSession
    private typealias Selection = AssistantPickerSnapshot.Selection
    private typealias Job = Task<Void, Never>

    private let basic = Selection(provider: "openai", model: "small", effort: "low", host: nil)
    private let saved = Selection(provider: "openrouter", model: "lab/K", effort: "xhigh", host: .company("saved"))
    private let operation = UUID(uuidString: "12345678-ABCD-4321-9ABC-1234567890AB")!
    private let known = #"{"id":"lab/K","label":"Known","efforts":["low","xhigh"],"default_effort":"low","host":"saved","preset":"east"}"#
    private let manual = #"{"id":"lab/new","label":"New","efforts":["xhigh","none"],"default_effort":"none","host":"remembered"}"#
    private let north = #"{"slug":"north","name":"North","degraded":false}"#
    private let unexpected: Session.HostRead = { _ in
        XCTFail("Unexpected host lookup")
        return Data()
    }

    private var local: [AssistantTarget: Session.Context] = [:]
    private var onLookup: (() -> Void)?

    private func context(main: Bool = false, generation: String = "Work.2") throws -> Session.Context {
        typealias Grid = AssistantGridSnapshot
        let first = AssistantTarget(installationID: "desktop", profileID: "default", generation: "Main.1")
        let work = AssistantTarget(installationID: "desktop", profileID: "work", generation: generation)
        let rows = [first, work].map {
            Grid.Row(id: $0, name: "Same", character: $0 == first ? .bree : .ginger, provider: "AI",
                     state: .off, canChooseProvider: true, canOpenSettings: false, canRetry: false)
        }
        let grid = try XCTUnwrap(Grid(computer: "Desktop", rows: rows, canCreate: false, canManagePhones: false))
        let computer = String(repeating: "a", count: 64)
        let binding = Session.Binding(target: main ? first : work, computerKey: computer,
                                      assistantKey: main ? computer : String(repeating: "b", count: 64))
        return Session.Context(grid: grid, binding: binding, supportsPickerV2: true, admitted: true)
    }

    private func session(active: String? = "openai", status: String? = nil, single: Bool = false) -> Session {
        let small = #"{"id":"small","label":"Small","efforts":["low","high"],"default_effort":"high"}"#
        let plain = #"{"id":"openai","label":"AI","model":"small","effort":"low","models":[\#(small)]}"#
        let other = #"{"id":"alt","label":"Other","efforts":["low","high"],"default_effort":"high","host":"remembered"}"#
        let router = #"{"id":"openrouter","label":"AI","model":"lab/K","effort":"xhigh","models":[\#(other),\#(known)]}"#
        let providers = single ? plain : "\(plain),\(router)"
        let current = active.map { #","active":"\#($0)""# } ?? ""
        let previous = #"{"provider":"openai","model":"small","effort":"high"}"#
        let change = status.map { #","change":{"op_id":"last","status":"\#($0)","selection":\#(previous)}"# } ?? ""
        let basis = String(repeating: "1", count: 64)
        return Session(current: { target in
            let context = self.local[target]
            let action = self.onLookup
            self.onLookup = nil
            action?()
            return context
        }, read: { binding in
            let target = #"{"id":"\#(binding.target.profileID)","generation":"\#(binding.target.generation)","key":"\#(binding.assistantKey)"}"#
            let header = #"{"v":2,"computer":"\#(binding.computerKey)","target":\#(target),"basis":"\#(basis)""#
            return Data((header + #","providers":[\#(providers)]\#(current)\#(change)}"#).utf8)
        })
    }

    private func open(_ session: Session, main: Bool = false) async throws -> Draft {
        let shown = try context(main: main)
        local[shown.binding.target] = shown
        let job = try XCTUnwrap(session.open(.provider(shown.binding.target), shown: shown))
        let request = try XCTUnwrap(session.state.request)
        XCTAssertNil(Draft(session, for: request))
        await job.value
        return try XCTUnwrap(Draft(session, for: request))
    }

    @discardableResult
    private func select(_ edit: Draft.Edit, in draft: Draft, line: UInt = #line) throws -> Draft.Menu {
        let before = try XCTUnwrap(draft.menu, line: line)
        XCTAssertTrue(draft.select(edit, from: before), line: line)
        return try XCTUnwrap(draft.menu, line: line)
    }

    private func reader(_ metadata: String, rows: String = "") -> Session.HostRead {
        { query in
            let echo = String(decoding: query.input, as: UTF8.self)
            return Data(#"{"query":\#(echo),"model":\#(metadata),"rows":[\#(rows)]}"#.utf8)
        }
    }

    private func load(_ draft: Draft, id: String = "lab/new", read: @escaping Session.HostRead) throws -> Job {
        let shown = try XCTUnwrap(draft.menu)
        return try XCTUnwrap(draft.loadHosts(for: id, from: shown, read: read))
    }

    func testAssistantPickerDraftUnknownRequiresProvider() async throws {
        let panel = session(active: nil, single: true)
        let draft = try await open(panel)
        let menu = try XCTUnwrap(draft.menu)
        XCTAssertNil(draft.picker.current)
        XCTAssertNil(menu.provider)
        XCTAssertNil(menu.choice)
        XCTAssertFalse(menu.canApply)
        XCTAssertNil(draft.choiceControl(for: menu))
        XCTAssertFalse(draft.select(.model("small"), from: menu))
        XCTAssertFalse(draft.select(.effort("high"), from: menu))
        XCTAssertFalse(draft.select(.provider("missing"), from: menu))
        XCTAssertNil(draft.loadHosts(for: "lab/new", from: menu, read: unexpected))
        let picked = try select(.provider("openai"), in: draft)
        XCTAssertEqual(picked.choice, basic)
        XCTAssertTrue(picked.canApply)
        XCTAssertNotNil(draft.choiceControl(for: picked))
        XCTAssertEqual(panel.choiceState, .idle)
    }

    func testAssistantPickerDraftSavedChoicesAndDependentResets() async throws {
        let panel = session()
        let draft = try await open(panel)
        let opened = try XCTUnwrap(draft.menu)
        XCTAssertEqual(opened.choice, basic)
        XCTAssertNil(draft.choiceControl(for: opened))
        XCTAssertFalse(draft.select(.model("lab/K"), from: opened))
        XCTAssertFalse(draft.select(.host(.automatic), from: opened))
        XCTAssertNil(draft.loadHosts(for: "lab/new", from: opened, read: unexpected))
        let router = try select(.provider("openrouter"), in: draft)
        XCTAssertEqual(router.choice, saved)
        XCTAssertEqual(router.hosts, [.company("saved"), .automatic, .preset])
        XCTAssertFalse(draft.select(.provider("openrouter"), from: router))
        XCTAssertFalse(draft.select(.model("lab/\u{212A}"), from: router))
        XCTAssertFalse(draft.select(.model("lab/new"), from: router))
        XCTAssertFalse(draft.select(.effort("max"), from: router))
        XCTAssertFalse(draft.select(.host(.remembered), from: router))
        XCTAssertFalse(draft.select(.host(.company("east")), from: router))
        try select(.host(.preset), in: draft)
        let other = try select(.model("alt"), in: draft)
        XCTAssertEqual(other.host, .remembered)
        XCTAssertEqual(other.effort, "high")
        XCTAssertFalse(draft.select(.host(.preset), from: other))
        try select(.effort("low"), in: draft)
        let back = try select(.model("lab/K"), in: draft)
        XCTAssertEqual(back.effort, "low")
        XCTAssertEqual(back.host, .company("saved"))
        try select(.effort("xhigh"), in: draft)
        XCTAssertEqual(draft.menu?.choice, router.choice)
        XCTAssertFalse(draft.select(.host(.automatic), from: router))
        XCTAssertNil(draft.choiceControl(for: router))
        let original = try select(.provider("openai"), in: draft)
        XCTAssertEqual(original.choice, basic)
        XCTAssertEqual(original.hosts, [])
        XCTAssertFalse(original.canApply)
        XCTAssertNil(draft.choiceControl(for: original))
        XCTAssertEqual(panel.choiceState, .idle)
    }

    func testAssistantPickerDraftEffectiveChoiceAndPending() async throws {
        for status in ["pending", "applied", "failed", "stale"] {
            let panel = session(active: "openrouter", status: status)
            let draft = try await open(panel)
            let shown = try XCTUnwrap(draft.menu)
            XCTAssertEqual(draft.picker.current, saved)
            XCTAssertEqual(shown.choice, saved)
            XCTAssertEqual(draft.picker.change?.selection.effort, "high")
            XCTAssertFalse(shown.canApply)
            XCTAssertNil(draft.choiceControl(for: shown))
            if status == "pending" {
                XCTAssertEqual(draft.picker.pending?.provider, "openai")
                XCTAssertFalse(shown.canEdit)
                XCTAssertFalse(draft.select(.effort("low"), from: shown))
                XCTAssertNil(draft.loadHosts(for: "lab/new", from: shown, read: unexpected))
            } else {
                XCTAssertNil(draft.picker.pending)
                let picked = try select(.effort("low"), in: draft)
                XCTAssertNotNil(draft.choiceControl(for: picked))
                XCTAssertEqual(draft.picker.current, saved)
            }
        }
    }

    func testAssistantPickerDraftSavedListingAndRetirement() async throws {
        let panel = session(active: "openrouter")
        let draft = try await open(panel)
        try await load(draft, id: "lab/K", read: reader(known, rows: north)).value
        let loaded = try XCTUnwrap(draft.menu)
        XCTAssertEqual(loaded.choice, saved)
        XCTAssertFalse(loaded.canApply)
        XCTAssertNil(draft.choiceControl(for: loaded))
        let edited = try select(.host(.company("north")), in: draft)
        let control = try XCTUnwrap(draft.choiceControl(for: edited))
        let next = try select(.model("alt"), in: draft)
        XCTAssertNil(next.listing)
        XCTAssertEqual(next.host, .remembered)
        XCTAssertFalse(draft.select(.host(.company("north")), from: next))
        XCTAssertNil(panel.submit(control, using: forbidden))
        try await load(draft, read: reader(manual, rows: north)).value
        let plain = try select(.provider("openai"), in: draft)
        XCTAssertEqual(plain.choice, basic)
        XCTAssertNotNil(draft.choiceControl(for: plain))
        guard case .idle = panel.hostState else { return XCTFail("Listing survived provider change") }
    }

    private var forbidden: AssistantPickerChoice {
        AssistantPickerChoice { _, _ in
            XCTFail("Unexpected pick")
            return Data()
        }
    }

    func testAssistantPickerDraftManualModelAndExplicitApply() async throws {
        let panel = session()
        let draft = try await open(panel)
        try select(.provider("openrouter"), in: draft)
        let lookup = try load(draft, read: reader(manual, rows: north))
        let loading = try XCTUnwrap(draft.menu)
        XCTAssertTrue(loading.loading)
        XCTAssertEqual(loading.proposedModel, "lab/new")
        XCTAssertNil(loading.choice)
        XCTAssertNil(loading.model)
        XCTAssertNil(draft.choiceControl(for: loading))
        await lookup.value
        let loaded = try XCTUnwrap(draft.menu)
        XCTAssertEqual(loaded.model?.efforts, ["xhigh", "none"])
        XCTAssertEqual(loaded.effort, "none")
        XCTAssertEqual(loaded.hosts, [.remembered, .automatic, .company("north")])
        XCTAssertFalse(draft.select(.host(.company("north")), from: loading))
        XCTAssertFalse(draft.select(.host(.company("saved")), from: loaded))
        XCTAssertFalse(draft.select(.host(.preset), from: loaded))
        XCTAssertFalse(draft.select(.effort("high"), from: loaded))
        let effort = try select(.effort("xhigh"), in: draft)
        let picked = try select(.host(.company("north")), in: draft)
        XCTAssertNil(draft.choiceControl(for: effort))
        XCTAssertEqual(picked.choice, Selection(provider: "openrouter", model: "lab/new",
                                               effort: "xhigh", host: .company("north")))
        let control = try XCTUnwrap(draft.choiceControl(for: picked))
        XCTAssertEqual(panel.choiceState, .idle)
        let binding = try context().binding
        let target = #"{"id":"work","generation":"Work.2","key":"\#(binding.assistantKey)"}"#
        let prefix = #"{"v":2,"action":"pick","op_id":"\#(operation.uuidString)","computer":"\#(binding.computerKey)","target":\#(target)"#
        let basis = String(repeating: "1", count: 64)
        let selection = #"{"provider":"openrouter","model":"lab/new","effort":"xhigh","host":"north"}"#
        let expected = prefix + #","choice":{"basis":"\#(basis)","selection":\#(selection)}}"#
        let receipt = Data((prefix + #","code":"pending"}"#).utf8)
        let sent = XCTestExpectation(description: "One explicit pick")
        sent.assertForOverFulfill = true
        let transport = AssistantPickerChoice { message, captured in
            XCTAssertEqual(captured, binding)
            XCTAssertEqual(message.profileArguments, ["--profile", "work"])
            XCTAssertEqual(message.input, Data(expected.utf8))
            sent.fulfill()
            return receipt
        }
        let job = try XCTUnwrap(panel.submit(control, using: transport, operationID: operation))
        XCTAssertEqual(panel.choiceState, .submitting(operation))
        XCTAssertEqual(draft.menu?.canApply, false)
        XCTAssertNil(draft.choiceControl(for: picked))
        XCTAssertFalse(draft.select(.effort("none"), from: picked))
        await job.value
        let result = await XCTWaiter.fulfillment(of: [sent], timeout: 30)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(panel.choiceState, .requiresRefresh(operation, .receipt(.pending)))
        XCTAssertEqual(draft.picker.current, basic)
        XCTAssertEqual(draft.menu?.canApply, false)
        XCTAssertNil(draft.choiceControl(for: picked))
        XCTAssertNil(panel.submit(control, using: forbidden))
    }

    func testAssistantPickerDraftReplacedListingRequiresNewChoices() async throws {
        let panel = session(active: "openrouter")
        let draft = try await open(panel)
        try await load(draft, read: reader(manual, rows: north)).value
        try select(.effort("xhigh"), in: draft)
        let old = try select(.host(.company("north")), in: draft)
        let control = try XCTUnwrap(draft.choiceControl(for: old))
        try await load(draft, read: reader(manual, rows: north)).value
        XCTAssertEqual(draft.menu?.choice, old.choice)
        XCTAssertNil(draft.choiceControl(for: old))
        XCTAssertFalse(draft.select(.host(.automatic), from: old))
        XCTAssertNil(draft.loadHosts(for: "lab/K", from: old, read: unexpected))
        XCTAssertNil(panel.submit(control, using: forbidden))

        let changed = #"{"id":"lab/new","label":"New","efforts":["low"],"default_effort":"low","host":"automatic"}"#
        try await load(draft, read: reader(changed)).value
        let missing = try XCTUnwrap(draft.menu)
        XCTAssertNil(missing.choice)
        XCTAssertNil(missing.effort)
        XCTAssertNil(missing.host)
        XCTAssertFalse(missing.canApply)
        XCTAssertFalse(draft.select(.host(.company("north")), from: missing))
        let partial = try select(.effort("low"), in: draft)
        XCTAssertNil(draft.choiceControl(for: partial))
        let resolved = try select(.host(.automatic), in: draft)
        XCTAssertNotNil(draft.choiceControl(for: resolved))
        panel.clearHosts(draft.request)
        XCTAssertNil(draft.menu)
        XCTAssertNil(draft.choiceControl(for: resolved))
    }

    func testAssistantPickerDraftFailedAndInvalidLookups() async throws {
        let panel = session()
        let draft = try await open(panel)
        try select(.provider("openrouter"), in: draft)
        try await load(draft, id: "lab/K", read: reader(known, rows: north)).value
        let picked = try select(.host(.company("north")), in: draft)
        let failure: Session.HostRead = { query in
            let echo = String(decoding: query.input, as: UTF8.self)
            return Data(#"{"query":\#(echo),"failure":"stale"}"#.utf8)
        }
        try await load(draft, id: "lab/K", read: failure).value
        XCTAssertEqual(draft.menu?.listing?.failure, .stale)
        XCTAssertNil(draft.menu?.choice)
        XCTAssertNil(draft.choiceControl(for: picked))
        let stale = try XCTUnwrap(draft.menu)
        XCTAssertFalse(draft.select(.model("lab/K"), from: stale))
        XCTAssertNil(draft.choiceControl(for: stale))
        let altered = known.replacingOccurrences(of: "saved", with: "changed")
        let readers: [Session.HostRead] = [reader(altered), reader(manual), { _ in throw CancellationError() }]
        for read in readers {
            try await load(draft, id: "lab/K", read: read).value
            let failed = try XCTUnwrap(draft.menu)
            XCTAssertNil(failed.model)
            XCTAssertNil(failed.choice)
            XCTAssertTrue(failed.hosts.isEmpty)
            XCTAssertFalse(draft.select(.model("lab/K"), from: failed))
            XCTAssertFalse(draft.select(.effort("low"), from: failed))
            XCTAssertNil(draft.choiceControl(for: failed))
        }
        try await load(draft, id: "lab/K", read: reader(known, rows: north)).value
        let recovered = try XCTUnwrap(draft.menu)
        XCTAssertEqual(recovered.choice, picked.choice)
        XCTAssertNil(draft.loadHosts(for: "lab/\u{212A}", from: recovered, read: unexpected))
        XCTAssertNil(draft.menu?.choice)
        XCTAssertNil(draft.menu?.listing)
        XCTAssertNil(draft.choiceControl(for: recovered))
        guard case .idle = panel.hostState else { return XCTFail("Invalid input retained hosts") }
    }

    func testAssistantPickerDraftCancellationAndLateReturn() async throws {
        let panel = session(active: "openrouter")
        let draft = try await open(panel)
        let queued = try load(draft, read: unexpected)
        queued.cancel()
        await queued.value
        XCTAssertEqual(draft.menu?.loading, false)
        XCTAssertNil(draft.menu?.choice)

        // This reader deliberately returns a valid listing after cancellation.
        let entered = XCTestExpectation(description: "Reader entered")
        let release = XCTestExpectation(description: "Reader released")
        let reply = reader(manual, rows: north)
        let late = try load(draft) { query in
            entered.fulfill()
            let result = await XCTWaiter.fulfillment(of: [release], timeout: 30)
            XCTAssertEqual(result, .completed)
            return try await reply(query)
        }
        let started = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
        XCTAssertEqual(started, .completed)
        try select(.provider("openai"), in: draft)
        XCTAssertTrue(late.isCancelled)
        try select(.provider("openrouter"), in: draft)
        try await load(draft, read: reader(manual)).value
        let latest = try XCTUnwrap(draft.menu)
        release.fulfill()
        await late.value
        XCTAssertEqual(draft.menu?.listing?.rows, [])
        XCTAssertFalse(draft.select(.host(.company("north")), from: latest))
        XCTAssertNotNil(draft.choiceControl(for: latest))
        panel.dismiss()
        XCTAssertNil(draft.menu)
        XCTAssertNil(draft.choiceControl(for: latest))
    }

    func testAssistantPickerDraftRefreshSwitchAndIndependentRows() async throws {
        let panel = session()
        let old = try await open(panel)
        let picked = try select(.provider("openrouter"), in: old)
        let control = try XCTUnwrap(old.choiceControl(for: picked))
        let refresh = try XCTUnwrap(panel.refresh(old.request))
        await refresh.value
        XCTAssertNil(old.menu)
        XCTAssertNil(Draft(panel, for: old.request))
        XCTAssertNil(old.choiceControl(for: picked))
        XCTAssertNil(panel.submit(control, using: forbidden))
        let request = try XCTUnwrap(panel.state.request)
        let refreshed = try XCTUnwrap(Draft(panel, for: request))
        XCTAssertEqual(refreshed.menu?.choice, basic)
        let previous = try select(.provider("openrouter"), in: refreshed)
        let main = try await open(panel, main: true)
        let other = try select(.provider("openrouter"), in: main)
        let work = try await open(panel)
        let latest = try select(.provider("openrouter"), in: work)
        for stale in [picked, previous, other] {
            XCTAssertFalse(work.select(.effort("low"), from: stale))
            XCTAssertNil(work.loadHosts(for: "lab/new", from: stale, read: unexpected))
            XCTAssertNil(work.choiceControl(for: stale))
        }
        XCTAssertNil(refreshed.choiceControl(for: previous))
        XCTAssertNil(main.choiceControl(for: other))
        let sibling = try await open(session(), main: true)
        let changed = try select(.effort("high"), in: sibling)
        XCTAssertNotNil(sibling.choiceControl(for: changed))
        XCTAssertNil(sibling.choiceControl(for: latest))
        XCTAssertEqual(work.menu?.choice, saved)
        XCTAssertNotNil(work.choiceControl(for: latest))
        XCTAssertEqual(sibling.menu?.choice?.effort, "high")
    }

    func testAssistantPickerDraftAdmissionLossAndStaleControls() async throws {
        let panel = session()
        let draft = try await open(panel)
        let picked = try select(.provider("openrouter"), in: draft)
        let control = try XCTUnwrap(draft.choiceControl(for: picked))
        local.removeAll()
        XCTAssertNil(draft.choiceControl(for: picked))
        XCTAssertNil(panel.state.request)
        XCTAssertNil(panel.submit(control, using: forbidden))

        let reopened = try await open(panel)
        let second = try select(.provider("openrouter"), in: reopened)
        local[reopened.request.binding.target] = try context(generation: "Work.3")
        XCTAssertFalse(reopened.select(.effort("low"), from: second))
        XCTAssertNil(reopened.menu)
        let latest = try await open(panel)
        let shown = try select(.provider("openrouter"), in: latest)
        onLookup = { XCTAssertFalse(latest.select(.provider("openai"), from: shown)) }
        try await load(latest, read: reader(manual, rows: north)).value
        let listing = try XCTUnwrap(latest.menu)
        onLookup = { XCTAssertTrue(latest.select(.host(.company("north")), from: listing)) }
        XCTAssertNil(latest.choiceControl(for: listing))
        XCTAssertEqual(latest.menu?.host, .company("north"))
        XCTAssertNil(latest.choiceControl(for: shown))
        local.removeAll()
        let current = try XCTUnwrap(latest.menu)
        XCTAssertNil(latest.loadHosts(for: "lab/new", from: current, read: unexpected))
        XCTAssertNil(latest.menu)
        XCTAssertNil(latest.choiceControl(for: current))
    }
}
