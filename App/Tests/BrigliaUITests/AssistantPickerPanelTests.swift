import Foundation
import XCTest
@testable import BrigliaUI

@MainActor
final class AssistantPickerPanelTests: XCTestCase {
    private typealias Panel = AssistantPickerPanel
    private typealias Session = AssistantPickerSession
    private typealias Job = Task<Void, Never>

    // A cancelled reader or transport can still deliver its original reply.
    @MainActor
    private final class Gate {
        private let entered = XCTestExpectation(description: "Entered")
        private let released = XCTestExpectation(description: "Released")

        func park() async {
            entered.fulfill()
            let result = await XCTWaiter.fulfillment(of: [released], timeout: 30)
            XCTAssertEqual(result, .completed)
        }

        func wait() async throws {
            let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
            XCTAssertEqual(result, .completed)
            if result != .completed { throw CancellationError() }
        }

        func release() { released.fulfill() }
    }

    @MainActor
    private final class Fixture {
        let work: Session.Context
        let main: Session.Context
        var admitted = true
        var badRead = false
        var empty = false
        var active: String? = "openai"
        var status: String?
        var hostFailure = false
        var noCompanies = false
        var receipt: String?
        var hostGate: Gate?
        var pickGate: Gate?
        var reads: [Session.Binding] = []
        var queries: [Session.HostQuery] = []
        var writes: [Session.Binding] = []
        var picks: [AssistantPickerChoice.Request] = []
        var refreshes: [Session.Request] = []
        var dismissals: [Session.Request] = []

        init(sameNames: Bool = false) throws {
            typealias Grid = AssistantGridSnapshot
            let a = AssistantTarget(installationID: "desktop", profileID: "default", generation: "one")
            let b = AssistantTarget(installationID: "desktop", profileID: "second", generation: "two")
            let name = "Work %@"
            let rows = [a, b].map {
                Grid.Row(id: $0, name: $0 == b || sameNames ? name : "Home", character: $0 == a ? .bree : .ginger,
                         provider: "Old label", state: .off, canChooseProvider: true, canOpenSettings: false, canRetry: false)
            }
            let grid = try XCTUnwrap(Grid(computer: "Desk {name}", rows: rows, canCreate: false, canManagePhones: false))
            let computer = String(repeating: "a", count: 64)
            let first = Session.Binding(target: a, computerKey: computer, assistantKey: computer)
            let extra = Session.Binding(target: b, computerKey: computer, assistantKey: String(repeating: "b", count: 64))
            main = Session.Context(grid: grid, binding: first, supportsPickerV2: true, admitted: true)
            work = Session.Context(grid: grid, binding: extra, supportsPickerV2: true, admitted: true)
        }

        lazy var session = Session(current: { [unowned self] target in
            guard self.admitted else { return nil }
            return target == self.work.binding.target ? self.work : self.main
        }, read: { [unowned self] binding in await self.read(binding) })

        private let saved = #"{"id":"lab/saved","label":"Saved","efforts":["low","xhigh"],"default_effort":"low","host":"default","preset":"east"}"#
        private let custom = #"{"id":"lab/new","label":"New","efforts":["none","xhigh"],"default_effort":"none","host":"remembered"}"#

        private func read(_ binding: Session.Binding) -> Data {
            reads.append(binding)
            if badRead { return Data("internal error".utf8) }
            let simple = #"{"id":"openai","label":"Plain","model":"small","effort":"low","models":[{"id":"small","label":"Small","efforts":["low","high"],"default_effort":"low"}]}"#
            let router = #"{"id":"openrouter","label":"Router","model":"lab/saved","effort":"xhigh","models":[\#(saved)]}"#
            let providers = empty ? "" : simple + "," + router
            let current = active.map { #","active":"\#($0)""# } ?? ""
            let selection = #"{"provider":"openrouter","model":"lab/saved","effort":"xhigh","host":"default"}"#
            let change = status.map { #","change":{"op_id":"private-op","status":"\#($0)","selection":\#(selection)}"# } ?? ""
            let target = #"{"id":"\#(binding.target.profileID)","generation":"\#(binding.target.generation)","key":"\#(binding.assistantKey)"}"#
            let basis = String(repeating: "1", count: 64)
            let head = #"{"v":2,"computer":"\#(binding.computerKey)","target":\#(target),"basis":"\#(basis)""#
            return Data((head + #","providers":[\#(providers)]\#(current)\#(change)}"#).utf8)
        }

        private func hosts(_ query: Session.HostQuery) async -> Data {
            queries.append(query)
            let echo = String(decoding: query.input, as: UTF8.self)
            if hostFailure { return Data(#"{"query":\#(echo),"failure":"timeout"}"#.utf8) }
            let model = query.model == "lab/new" ? custom : saved
            let rows = noCompanies ? "" : #"{"slug":"east","name":"East Coast","degraded":false}"#
            let reply = Data(#"{"query":\#(echo),"model":\#(model),"rows":[\#(rows)]}"#.utf8)
            await hostGate?.park()
            return reply
        }

        private func pick(_ request: AssistantPickerChoice.Request, _ binding: Session.Binding) async throws -> Data {
            writes.append(binding)
            picks.append(request)
            await pickGate?.park()
            guard let receipt else { throw CancellationError() }
            var value = try XCTUnwrap(JSONSerialization.jsonObject(with: request.input) as? [String: Any])
            value.removeValue(forKey: "choice")
            value["code"] = receipt
            return try JSONSerialization.data(withJSONObject: value)
        }

        func presentation(_ context: Session.Context, lang: Lang = .en) -> Panel.Presentation? {
            guard let request = session.state.request else { return nil }
            return Panel.Presentation(session: session, request: request, shown: context, lang: lang,
                                      readHosts: { await self.hosts($0) },
                                      transport: { try await self.pick($0, $1) },
                                      onDismiss: { self.dismissals.append($0) },
                                      onRefresh: { self.refreshes.append($0) })
        }

        func start(_ context: Session.Context) throws -> Job {
            try XCTUnwrap(session.open(.provider(context.binding.target), shown: context))
        }

        func open(main: Bool = false, lang: Lang = .en) async throws -> Panel.Editor {
            let context = main ? self.main : work
            try await start(context).value
            return Panel.Editor(try XCTUnwrap(presentation(context, lang: lang)))
        }
    }

    private func shown(_ editor: Panel.Editor, line: UInt = #line) throws -> Panel.Display {
        try XCTUnwrap(editor.display, line: line)
    }

    private func fields(_ editor: Panel.Editor) throws -> Panel.Fields {
        Panel.Fields(display: try shown(editor), l: editor.panel.l)
    }

    func testAssistantPickerPanelRejectsSoloUnsupportedAndReplacedRows() async throws {
        let fixture = try Fixture()
        let work = fixture.work
        let sole = try XCTUnwrap(work.grid.rows.last)
        let solo = try XCTUnwrap(AssistantGridSnapshot(computer: work.grid.computer, rows: [sole],
                                                       canCreate: false, canManagePhones: false))
        let editor = try await fixture.open()
        let replacement = AssistantTarget(installationID: sole.id.installationID, profileID: sole.id.profileID,
                                          generation: "replacement")
        let binding = Session.Binding(target: replacement, computerKey: work.binding.computerKey,
                                      assistantKey: work.binding.assistantKey)
        let newRow = AssistantGridSnapshot.Row(id: replacement, name: sole.name, character: sole.character,
                                               provider: sole.provider, state: .off, canChooseProvider: true,
                                               canOpenSettings: false, canRetry: false)
        let first = try XCTUnwrap(work.grid.rows.first)
        let changed = try XCTUnwrap(AssistantGridSnapshot(computer: work.grid.computer, rows: [first, newRow],
                                                          canCreate: false, canManagePhones: false))
        for context in [
            Session.Context(grid: solo, binding: work.binding, supportsPickerV2: true, admitted: true),
            Session.Context(grid: work.grid, binding: work.binding, supportsPickerV2: false, admitted: true),
            Session.Context(grid: work.grid, binding: work.binding, supportsPickerV2: true, admitted: false),
            Session.Context(grid: changed, binding: work.binding, supportsPickerV2: true, admitted: true),
            Session.Context(grid: changed, binding: binding, supportsPickerV2: true, admitted: true)
        ] {
            XCTAssertNil(fixture.presentation(context))
        }
        XCTAssertTrue(editor.panel.current)
        XCTAssertEqual(fixture.reads, [work.binding])
        XCTAssertTrue(fixture.writes.isEmpty)
    }

    func testAssistantPickerPanelCurrentAndPendingInBothLanguages() async throws {
        let fixture = try Fixture()
        fixture.status = "pending"
        for lang in Lang.allCases {
            let editor = try await fixture.open(lang: lang)
            let view = try fields(editor)
            let display = view.display
            let picker = display.draft.picker
            XCTAssertEqual(editor.panel.title, lang == .en ? "AI for Work %@" : "AI per Work %@")
            XCTAssertEqual(editor.panel.subtitle, lang == .en ? "Only for Work %@ · Desk {name}" : "Solo per Work %@ · Desk {name}")
            XCTAssertEqual(view.summary(picker.current), lang == .en ? "Plain · Small · Low" : "Plain · Small · Basso")
            XCTAssertEqual(view.summary(picker.pending), lang == .en ? "Router · Saved · Extra high · Recommended" :
                           "Router · Saved · Molto alto · Consigliata")
            // The provider's name isn't said twice.
            let pending = try XCTUnwrap(picker.pending)
            XCTAssertEqual(view.summary(.init(provider: pending.provider, model: pending.model, effort: pending.effort, host: .automatic)),
                           lang == .en ? "Router · Saved · Extra high" : "Router · Saved · Molto alto")
            XCTAssertTrue(try XCTUnwrap(editor.panel.message).contains("Work %@"))
            XCTAssertFalse(display.menu.canEdit)
            display.select(.provider("openrouter"))
            XCTAssertEqual(editor.display?.menu.choice, picker.current)
            XCTAssertNil(display.apply())
            XCTAssertTrue(editor.panel.canRefresh)
        }
        XCTAssertTrue(fixture.writes.isEmpty)
    }

    func testAssistantPickerPanelFailedEmptyAndNoActiveProvider() async throws {
        let fixture = try Fixture()
        fixture.badRead = true
        let job = try fixture.start(fixture.work)
        let panel = try XCTUnwrap(fixture.presentation(fixture.work))
        XCTAssertEqual(panel.message, "Reading providers…")
        XCTAssertNil(panel.refresh())
        await job.value
        XCTAssertEqual(panel.message, "Couldn’t read the choices. Try again.")
        XCTAssertNil(Panel.Editor(panel).display)
        fixture.badRead = false
        fixture.active = nil
        fixture.empty = true
        try await XCTUnwrap(panel.refresh()).value
        let empty = Panel.Editor(try XCTUnwrap(fixture.presentation(fixture.work)))
        XCTAssertTrue(try fields(empty).providers.isEmpty)
        XCTAssertNil(try shown(empty).apply())
        fixture.empty = false
        let editor = try await fixture.open()
        let display = try shown(editor)
        XCTAssertNil(display.menu.provider)
        XCTAssertFalse(display.canApply)
        display.select(.provider("openai"))
        XCTAssertTrue(try shown(editor).canApply)
        XCTAssertTrue(try fields(editor).hosts.isEmpty)
        editor.panel.dismiss()
        XCTAssertTrue(fixture.queries.isEmpty)
        XCTAssertTrue(fixture.writes.isEmpty)
    }

    func testAssistantPickerPanelOnlySuppliedOptionsAndExplicitLookup() async throws {
        let fixture = try Fixture()
        let editor = try await fixture.open()
        let original = try shown(editor)
        XCTAssertFalse(original.canApply)
        original.select(.provider("openrouter"))
        let saved = try fields(editor)
        XCTAssertEqual(saved.models.map(\.label), ["Saved"])
        XCTAssertEqual(saved.efforts.map(\.label), ["Low", "Extra high"])
        XCTAssertEqual(saved.hosts.map(\.label), ["Recommended", "Automatic · OpenRouter"])
        XCTAssertTrue(saved.display.canApply)
        saved.display.anotherModel()
        XCTAssertNil(saved.display.apply())
        try shown(editor).type("bad model")
        XCTAssertNil(try shown(editor).lookUp())
        try shown(editor).type("lab/new")
        let typed = try shown(editor)
        XCTAssertFalse(typed.canApply)
        XCTAssertNil(typed.apply())
        XCTAssertTrue(fixture.queries.isEmpty)
        let gate = Gate()
        fixture.hostGate = gate
        let job = try XCTUnwrap(typed.lookUp())
        try await gate.wait()
        let loading = try fields(editor)
        XCTAssertEqual(loading.hostMessage, "Loading…")
        XCTAssertNil(loading.display.apply())
        XCTAssertNil(typed.lookUp())
        gate.release()
        await job.value
        let result = try fields(editor)
        XCTAssertEqual(result.display.menu.model?.label, "New")
        XCTAssertEqual(result.efforts.map(\.label), ["None", "Extra high"])
        XCTAssertEqual(result.hosts.map(\.label), ["Remembered choice", "Automatic · OpenRouter", "East Coast"])
        XCTAssertEqual(fixture.queries.map(\.model), ["lab/new"])
        XCTAssertEqual(fixture.queries.map(\.binding), [fixture.work.binding])
        result.display.select(.host(.company("east")))
        try shown(editor).select(.effort("xhigh"))
        let picked = try shown(editor)
        XCTAssertTrue(picked.canApply)
        XCTAssertEqual(picked.menu.choice?.host, .company("east"))
        XCTAssertEqual(picked.menu.choice?.effort, "xhigh")
        picked.anotherModel()
        try shown(editor).type("lab/other")
        XCTAssertNil(picked.apply())
        XCTAssertNil(try shown(editor).apply())
        try shown(editor).back()
        XCTAssertNil(picked.apply())
        XCTAssertTrue(try shown(editor).canApply)
        editor.panel.dismiss()
        XCTAssertTrue(fixture.writes.isEmpty)
    }

    /// Letters can come faster than the page is drawn. Each one counts, and none after "Back".
    func testAssistantPickerPanelEveryLetterCountsBeforeTheNextDrawing() async throws {
        let fixture = try Fixture()
        fixture.active = "openrouter"
        let editor = try await fixture.open()
        try await XCTUnwrap(shown(editor).lookUp()).value
        try shown(editor).anotherModel()
        let text = try shown(editor).text
        for typed in ["l", "la", "lab/new", "la"] {
            text.wrappedValue = typed
            XCTAssertEqual(text.wrappedValue, typed)
            XCTAssertEqual(try shown(editor).entry.text, typed)
        }
        try shown(editor).back()
        text.wrappedValue = "late"
        XCTAssertNil(try shown(editor).entry.text)
    }

    func testAssistantPickerPanelCustomChoiceAndStaleText() async throws {
        let fixture = try Fixture()
        fixture.active = "openrouter"
        fixture.receipt = "pending"
        let editor = try await fixture.open()
        try await XCTUnwrap(shown(editor).lookUp()).value
        let saved = try fields(editor)
        XCTAssertEqual(saved.hosts.map(\.label), ["East Coast · Recommended", "Automatic · OpenRouter", "East Coast"])
        saved.display.anotherModel()
        try shown(editor).type("lab/saved")
        let stale = try shown(editor)
        stale.type("lab/new")
        XCTAssertNil(stale.lookUp())
        try await XCTUnwrap(shown(editor).lookUp()).value
        let result = try fields(editor)
        result.display.select(try XCTUnwrap(result.hosts.last).edit)
        let choice = try shown(editor)
        stale.type("lab/saved")
        XCTAssertNil(result.display.apply())
        XCTAssertTrue(fixture.writes.isEmpty)
        try await XCTUnwrap(choice.apply()).value
        let request = try XCTUnwrap(fixture.picks.first)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: request.input) as? [String: Any])
        let pick = try XCTUnwrap(root["choice"] as? [String: Any])
        XCTAssertEqual(pick["selection"] as? [String: String],
                       ["provider": "openrouter", "model": "lab/new", "effort": "none", "host": "east"])
        XCTAssertEqual(fixture.writes, [fixture.work.binding])
        XCTAssertEqual(editor.panel.message, "Change pending. Refresh to check when it takes effect.")
        XCTAssertNil(try shown(editor).draft.picker.pending)
    }

    func testAssistantPickerPanelHostFailureAndExplicitRetry() async throws {
        let fixture = try Fixture()
        let editor = try await fixture.open(lang: .it)
        try shown(editor).select(.provider("openrouter"))
        fixture.hostFailure = true
        try await XCTUnwrap(shown(editor).lookUp()).value
        let failed = try fields(editor)
        XCTAssertEqual(failed.hostMessage, "Al momento non è possibile leggere il modello.")
        XCTAssertNil(failed.display.apply())
        XCTAssertTrue(failed.hosts.isEmpty)
        XCTAssertEqual(fixture.queries.count, 1)
        fixture.hostFailure = false
        fixture.noCompanies = true
        try await XCTUnwrap(failed.display.lookUp()).value
        let empty = try fields(editor)
        XCTAssertEqual(empty.hostMessage, "Nessuna azienda in elenco.")
        XCTAssertEqual(empty.hosts.map(\.label), ["Consigliata", "Automatica · OpenRouter"])
        XCTAssertEqual(fixture.queries.count, 2)
        XCTAssertNil(failed.display.lookUp())
        XCTAssertTrue(empty.display.canApply)
        XCTAssertTrue(fixture.writes.isEmpty)
    }

    func testAssistantPickerPanelOneApplyUnknownAndFreshRead() async throws {
        let fixture = try Fixture(sameNames: true)
        let editor = try await fixture.open()
        let panel = editor.panel
        XCTAssertNil(fixture.presentation(fixture.main))
        try shown(editor).select(.provider("openrouter"))
        let ready = try shown(editor)
        let gate = Gate()
        fixture.pickGate = gate
        let job = try XCTUnwrap(ready.apply())
        try await gate.wait()
        XCTAssertNil(ready.apply())
        XCTAssertNil(panel.refresh())
        XCTAssertEqual(fixture.writes, [fixture.work.binding])
        XCTAssertEqual(fixture.picks.first?.profileArguments, ["--profile", "second"])
        gate.release()
        await job.value
        guard case .requiresRefresh(_, .unknown) = fixture.session.choiceState else { return XCTFail("Missing uncertainty") }
        XCTAssertEqual(panel.message, "The change may have gone through. Refresh to check before trying again.")
        XCTAssertNil(try shown(editor).apply())
        XCTAssertEqual(fixture.reads, [fixture.work.binding])
        fixture.active = "openrouter"
        try await XCTUnwrap(panel.refresh()).value
        XCTAssertTrue(fixture.refreshes.first === panel.request)
        let fresh = Panel.Editor(try XCTUnwrap(fixture.presentation(fixture.work)))
        XCTAssertEqual(try shown(fresh).draft.picker.current?.provider, "openrouter")
        XCTAssertNil(ready.apply())
        panel.dismiss()
        XCTAssertTrue(fresh.panel.current)
        XCTAssertTrue(fixture.dismissals.isEmpty)
        XCTAssertEqual(fixture.reads, [fixture.work.binding, fixture.work.binding])
        XCTAssertEqual(fixture.writes, [fixture.work.binding])
    }

    func testAssistantPickerPanelReceiptIsNotEffective() async throws {
        let fixture = try Fixture()
        fixture.receipt = "applied"
        let editor = try await fixture.open()
        try shown(editor).select(.effort("high"))
        try await XCTUnwrap(shown(editor).apply()).value
        guard case .requiresRefresh(_, .receipt(.applied)) = fixture.session.choiceState else {
            return XCTFail("Expected a matching receipt")
        }
        XCTAssertEqual(editor.panel.message, "Saved. Refresh to see what’s in use.")
        XCTAssertEqual(try shown(editor).draft.picker.current?.effort, "low")
        XCTAssertFalse(try shown(editor).canApply)
        XCTAssertEqual(fixture.reads.count, 1)
        XCTAssertEqual(fixture.writes.count, 1)
    }

    func testAssistantPickerPanelStaleEventsAndIgnoredCancellation() async throws {
        let fixture = try Fixture(sameNames: true)
        let old = try await fixture.open()
        try shown(old).select(.provider("openrouter"))
        let gate = Gate()
        fixture.hostGate = gate
        let lookup = try XCTUnwrap(shown(old).lookUp())
        try await gate.wait()
        let other = try await fixture.open(main: true)
        try shown(other).select(.effort("high"))
        let stale = try shown(other)
        let latest = try await fixture.open()
        XCTAssertTrue(lookup.isCancelled)
        gate.release()
        await lookup.value
        for retired in [old.panel, other.panel] {
            retired.dismiss()
            XCTAssertNil(retired.refresh())
        }
        stale.select(.provider("openrouter"))
        XCTAssertNil(stale.apply())
        XCTAssertTrue(latest.panel.current)
        XCTAssertNil(try shown(latest).menu.listing)
        XCTAssertEqual(try shown(latest).menu.effort, "low")
        XCTAssertTrue(fixture.refreshes.isEmpty)
        XCTAssertTrue(fixture.dismissals.isEmpty)
        latest.panel.dismiss()
        latest.panel.dismiss()
        XCTAssertEqual(fixture.dismissals.count, 1)
        XCTAssertTrue(fixture.dismissals.first === latest.panel.request)
        XCTAssertTrue(fixture.writes.isEmpty)
    }

    func testAssistantPickerPanelTransportOutlivesDismissal() async throws {
        let fixture = try Fixture(sameNames: true)
        let first = try await fixture.open()
        try shown(first).select(.effort("high"))
        let gate = Gate()
        fixture.pickGate = gate
        fixture.receipt = "applied"
        let job = try XCTUnwrap(shown(first).apply())
        try await gate.wait()
        first.panel.dismiss()
        job.cancel()
        let other = try await fixture.open(main: true)
        XCTAssertFalse(try shown(other).menu.canEdit)
        let latest = try await fixture.open()
        gate.release()
        await job.value
        XCTAssertTrue(latest.panel.current)
        XCTAssertNil(latest.panel.message)
        XCTAssertTrue(try shown(latest).menu.canEdit)
        XCTAssertEqual(fixture.writes, [fixture.work.binding])
        XCTAssertEqual(fixture.dismissals.count, 1)
        XCTAssertTrue(fixture.refreshes.isEmpty)
    }

    func testAssistantPickerPanelAdmissionLostAtApply() async throws {
        let fixture = try Fixture()
        let editor = try await fixture.open()
        try shown(editor).select(.effort("high"))
        let ready = try shown(editor)
        fixture.admitted = false
        XCTAssertTrue(ready.canApply)
        XCTAssertTrue(editor.panel.current)
        XCTAssertNil(ready.apply())
        XCTAssertFalse(editor.panel.current)
        XCTAssertNil(editor.panel.refresh())
        XCTAssertTrue(fixture.writes.isEmpty)
    }
}
