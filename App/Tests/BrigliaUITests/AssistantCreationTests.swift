import Foundation
import XCTest
@testable import BrigliaUI

@MainActor
final class AssistantCreationTests: XCTestCase {
    private typealias Draft = AssistantCreationDraft
    private typealias Input = Draft.Input
    private typealias Grid = AssistantGridSnapshot
    private typealias Snapshot = AssistantPickerSnapshot
    private typealias Proposal = AssistantCreationProposal

    private let known = #"{"id":"lab/K","label":"Known","efforts":["low","high"],"default_effort":"low","host":"default","preset":"east"}"#
    private let manual = #"{"id":"lab/new","label":"New","efforts":["none","xhigh"],"default_effort":"none","host":"automatic"}"#
    private let north = Snapshot.Selection(provider: "openrouter", model: "lab/K", effort: "high", host: .company("north"))

    private func row(_ id: String = "default", _ name: String = "Alba", _ character: AssistantCharacter = .bree,
                     installation: String = "desktop", generation: String? = nil) -> Grid.Row {
        let target = AssistantTarget(installationID: installation, profileID: id, generation: generation ?? id + ".1")
        return .init(id: target, name: name, character: character, provider: "Display only",
                     state: .off, canChooseProvider: false, canOpenSettings: false, canRetry: false)
    }

    private func grid(_ rows: [Grid.Row]? = nil, granted: Bool = true) throws -> Grid {
        try XCTUnwrap(Grid(computer: "Desktop", rows: rows ?? [row(), row("home", "Casa", .tofu)],
                           canCreate: granted, canManagePhones: false))
    }

    private func picker(_ target: AssistantTarget? = nil, key: String = "a", basis: String = "b",
                        active: Bool = true, effort: String = "low", pending: Bool = false) throws -> Snapshot {
        let target = target ?? row().id
        let computer = String(repeating: key, count: 64)
        let assistant = target.profileID == "default" ? computer : String(repeating: "d", count: 64)
        let binding = Snapshot.Binding(target: target, computerKey: computer, assistantKey: assistant)
        let identity = #"{"id":"\#(target.profileID)","generation":"\#(target.generation)","key":"\#(assistant)"}"#
        let model = #"{"id":"small","label":"Small","efforts":["low","high"],"default_effort":"low"}"#
        let other = #"{"id":"large","label":"Large","efforts":["max"],"default_effort":"max"}"#
        let first = #"{"id":"openai","label":"OpenAI","model":"small","effort":"\#(effort)","models":[\#(model),\#(other)]}"#
        let router = #"{"id":"openrouter","label":"OpenRouter","model":"lab/K","effort":"low","models":[\#(known)]}"#
        var json = #"{"v":2,"computer":"\#(computer)","target":\#(identity),"basis":"\#(String(repeating: basis, count: 64))","providers":[\#(first),\#(router)]"#
        if active { json += #","active":"openai""# }
        if pending {
            json += #","change":{"op_id":"req","status":"pending","selection":{"provider":"openai","model":"large","effort":"max"}}"#
        }
        return try XCTUnwrap(Snapshot(Data((json + "}").utf8), captured: binding, current: binding))
    }

    private func input(_ roster: Grid? = nil, revision: Int = 0, main: Snapshot? = nil) throws -> Input {
        try Input(grid: roster ?? grid(), rosterRevision: revision, picker: main ?? picker())
    }

    private func draft(_ input: Input) throws -> Draft {
        try XCTUnwrap(Draft(input, current: { input }))
    }

    private func assertBlocked(_ draft: Draft, line: UInt = #line) {
        XCTAssertFalse(draft.canCreate, line: line)
        draft.create(from: draft.display) { _ in XCTFail("Unexpected proposal", line: line) }
    }

    func testCreationDefaultsAndActualMainInBothLanguages() throws {
        let captured = try input(grid([row()]), main: picker(pending: true))
        let form = try draft(captured)
        XCTAssertEqual(form.freeCharacters, [.ginger, .tofu, .domino, .rigatoni, .hugo, .mango, .verdi])
        XCTAssertEqual(form.character, .ginger)
        XCTAssertEqual(form.name, "Ginger")
        XCTAssertNil(form.menu)
        XCTAssertEqual(form.mainModel.label, "Small")
        XCTAssertNotEqual(form.effectiveMain, captured.picker.pending)
        func sheet(_ lang: Lang) -> AssistantCreationSheet {
            AssistantCreationSheet(draft: form, lang: lang, presentPicker: { _, _ in XCTFail() }, onProposal: { _ in XCTFail() })
        }
        XCTAssertEqual(sheet(.en).sameLabel, "Same AI as Alba")
        XCTAssertEqual(sheet(.it).sameLabel, "Stessa AI di Alba")
        XCTAssertEqual(sheet(.en).warning, "Give each assistant its own area, such as work, health or personal matters. They have separate memories and can write to each other, but if two of them work on the same files, one can undo the other's changes.")
        XCTAssertEqual(sheet(.it).warning, "Dai a ogni assistente un ambito diverso, come lavoro, salute o questioni personali. Hanno memorie separate e possono scriversi, ma se due lavorano sugli stessi file, uno può annullare le modifiche dell'altro.")
        XCTAssertTrue(form.canCreate)
        var sent: Proposal?
        form.create(from: form.display) { sent = $0 }
        XCTAssertEqual(sent, Proposal(rosterRevision: 0, binding: captured.picker.binding, basis: captured.picker.basis,
                                      effectiveMain: form.effectiveMain, name: "Ginger", character: .ginger, ai: .sameAsMain))
    }

    func testCreationOccupiedFreeAndCustomNamePreservesBytes() throws {
        let form = try draft(input(revision: 42))
        XCTAssertEqual(form.freeCharacters, [.ginger, .domino, .rigatoni, .hugo, .mango, .verdi])
        form.pick(.rigatoni)
        XCTAssertEqual(form.name, "Rigatoni")
        form.pick(.tofu)
        XCTAssertEqual(form.character, .rigatoni)
        let name = "Cafe\u{301}  Work"
        form.rename("  \(name)  ")
        form.pick(.verdi)
        XCTAssertEqual(form.name, "  \(name)  ")
        var result: Proposal?
        form.create(from: form.display) { result = $0 }
        let proposal = try XCTUnwrap(result)
        XCTAssertEqual(proposal.rosterRevision, 42)
        XCTAssertEqual(proposal.character, .verdi)
        XCTAssertEqual(Array(proposal.name.utf8), Array(name.utf8))
    }

    func testCreationValidationBoundariesAndSuggestedNameCollision() throws {
        let form = try draft(input(grid([row("default", "GiNGer"), row("home", "Café", .tofu)])))
        XCTAssertEqual(form.nameIssue, .taken)
        assertBlocked(form)
        form.pick(.domino)
        XCTAssertEqual(form.name, "Domino")
        XCTAssertTrue(form.canCreate)
        let forty = String(repeating: "e\u{301}", count: 40)
        let limit = "ab" + String(repeating: "\u{301}", count: 511)
        XCTAssertEqual(limit.utf8.count, 1024)
        for valid in [forty, "  \(limit)  ", "Confirm work"] {
            form.rename(valid)
            XCTAssertTrue(form.canCreate)
        }
        let invalid: [(String, Draft.NameIssue)] = [
            (" \t ", .empty), (" ConFiRm ", .reserved), (" cAFE\u{301} ", .taken), ("ginger", .taken),
            ("a\u{0}b", .invalidCharacter), ("a\nb", .invalidCharacter), ("a\u{2028}b", .invalidCharacter),
            ("a\tb", .invalidCharacter), (forty + "z", .tooLong), (limit + "z", .tooLong)
        ]
        for (text, issue) in invalid {
            form.rename(text)
            XCTAssertEqual(form.nameIssue, issue)
            assertBlocked(form)
        }
        form.rename("")
        form.pick(.mango)
        XCTAssertEqual(form.name, "")
        assertBlocked(form)
    }

    func testCreationDisplayOnlyRemainsDeniedAndFullRosterHasNoSlot() throws {
        let denied = try grid(granted: false)
        let display = AssistantGridInput(displayOnly: denied, rosterRevision: 3)
        XCTAssertFalse(display.snapshot.allows(.newAssistant(installationID: denied.installationID)))
        let full = AssistantCharacter.allCases.enumerated().map { index, character in
            row(index == 0 ? "default" : character.rawValue, character.suggestedName, character)
        }
        let seven = try draft(input(grid(Array(full.dropLast()))))
        XCTAssertEqual(seven.freeCharacters, [.verdi])
        XCTAssertTrue(seven.canCreate)
        for captured in try [input(display.snapshot), input(grid(full)), input(revision: -1), input(main: picker(active: false))] {
            XCTAssertNil(Draft(captured, current: { captured }))
        }
    }

    func testCreationRejectsAmbiguousRosterAndWrongMain() throws {
        let extra = row("home", "Casa", .tofu)
        let inputs = try [
            input(grid([extra, row()])), input(main: picker(extra.id)),
            input(grid([row(), row("home", "ALBA", .tofu)])),
            input(grid([row(), row("home", "Casa", .tofu, generation: "DEFAULT.1")])),
            input(main: picker(row(generation: "Default.1").id)),
            input(main: picker(row(installation: "laptop").id))
        ]
        for captured in inputs { XCTAssertNil(Draft(captured, current: { captured })) }
    }

    func testCreationByteExactInstallationAndGeneration() throws {
        let composed = row(installation: "é")
        let decomposed = row(installation: "e\u{301}")
        let mixed = row("home", "Casa", .tofu, installation: "e\u{301}")
        let kelvin = row(generation: "K")
        let equivalent = row(generation: "\u{212A}")
        XCTAssertEqual(composed.id, decomposed.id)
        XCTAssertEqual(kelvin.id, equivalent.id)
        for captured in try [
            input(grid([composed]), main: picker(decomposed.id)),
            input(grid([composed, mixed]), main: picker(composed.id)),
            input(grid([equivalent]), main: picker(kelvin.id))
        ] {
            XCTAssertNil(Draft(captured, current: { captured }))
        }
    }

    func testCreationLosesAuthorityOnRefreshOrSameDisplayReplacement() throws {
        let captured = try input()
        let replacement = row("home", "Casa", .tofu, generation: "home.2")
        let changes: [Input?] = try [
            nil, input(grid(granted: false)), input(), input(grid([row(), replacement])),
            input(captured.grid, revision: 1), input(captured.grid, main: picker(key: "c")),
            input(captured.grid, main: picker(basis: "e")), input(captured.grid, main: picker(effort: "high")),
            input(captured.grid, main: picker(active: false))
        ]
        for change in changes {
            XCTAssertNil(Draft(captured, current: { change }))
            var live: Input? = captured
            let form = try XCTUnwrap(Draft(captured, current: { live }))
            live = change
            form.create(from: form.display) { _ in XCTFail("Stale Create") }
            XCTAssertEqual(form.state, .invalidated)
            live = captured
            form.revalidate()
            assertBlocked(form)
        }
    }

    private func router(_ form: Draft) throws -> Draft.Menu {
        form.chooseDifferent(from: form.display)
        let first = try XCTUnwrap(form.menu)
        form.select(.provider("openrouter"), from: first)
        let menu = try XCTUnwrap(form.menu)
        XCTAssertEqual(menu.provider.id, "openrouter")
        return menu
    }

    func testCreationLocalChoicesAndStaleMenusNeverApplyToMain() throws {
        let captured = try input()
        let form = try draft(captured)
        let firstDisplay = form.display
        form.chooseDifferent(from: firstDisplay)
        assertBlocked(form)
        let first = try XCTUnwrap(form.menu)
        form.select(.model("missing"), from: first)
        form.select(.host(.automatic), from: first)
        form.select(.effort("max"), from: first)
        XCTAssertTrue(form.menu === first)
        form.select(.model("large"), from: first)
        XCTAssertEqual(form.menu?.choice, .init(provider: "openai", model: "large", effort: "max", host: nil))
        form.select(.provider("openrouter"), from: first)
        XCTAssertEqual(form.menu?.model.id, "large")
        form.sameAsMain(from: try XCTUnwrap(form.menu))
        XCTAssertNil(form.menu)
        form.create(from: firstDisplay) { _ in XCTFail("Retired display") }
        let menu = try router(form)
        XCTAssertEqual(menu.hosts, [.preset, .automatic])
        form.select(.host(.company("north")), from: menu)
        form.select(.model("lab/\u{212A}"), from: menu)
        XCTAssertTrue(form.menu === menu)
        form.select(.host(.automatic), from: menu)
        form.select(.effort("high"), from: try XCTUnwrap(form.menu))
        var sent: Proposal?
        form.create(from: form.display) { sent = $0 }
        let expected = Snapshot.Selection(provider: "openrouter", model: "lab/K", effort: "high", host: .automatic)
        XCTAssertEqual(sent?.ai, .different(expected))
        XCTAssertEqual(form.input.picker.current, .init(provider: "openai", model: "small", effort: "low", host: nil))
        XCTAssertEqual(form.input.picker.current, captured.picker.current)
        XCTAssertNil(form.input.picker.change)
        XCTAssertFalse(captured.grid.rows[0].canChooseProvider)
    }

    private func open(_ form: Draft) throws -> (Draft.PickerRequest, Draft.ReturnChoice) {
        var result: (Draft.PickerRequest, Draft.ReturnChoice)?
        form.openPicker(from: try XCTUnwrap(form.menu)) { request, reply in result = (request, reply) }
        assertBlocked(form)
        return try XCTUnwrap(result)
    }

    private func listing(_ picker: Snapshot, model: String = "lab/K") throws -> Snapshot.Hosts {
        let query = try XCTUnwrap(picker.hostQuery(model: model))
        let echo = String(decoding: query.input, as: UTF8.self)
        let row = #"{"slug":"north","name":"North","degraded":false}"#
        let json = #"{"query":\#(echo),"model":\#(model == "lab/K" ? known : manual),"rows":[\#(row)]}"#
        return try XCTUnwrap(picker.hosts(Data(json.utf8), for: query, current: picker.binding, proposedModel: model))
    }

    func testCreationPickerReturnBoundToDraftAttemptAndExactChoice() throws {
        let captured = try input()
        let form = try draft(captured)
        let second = try draft(captured)
        _ = try router(form)
        _ = try router(second)
        let (old, oldReply) = try open(form)
        oldReply(old, .cancelled)
        let (current, reply) = try open(form)
        let (foreign, otherReply) = try open(second)
        let result = Draft.PickerResult.selected(north, try listing(captured.picker))
        XCTAssertEqual(old.query, current.query)
        XCTAssertEqual(current.query, foreign.query)
        XCTAssertEqual(current.initial, form.menu?.choice)
        XCTAssertEqual(current.input.rosterRevision, captured.rosterRevision)
        oldReply(old, result)
        reply(foreign, result)
        otherReply(current, result)
        XCTAssertTrue(form.request === current)
        XCTAssertTrue(second.request === foreign)
        reply(current, result)
        reply(current, .unavailable)
        XCTAssertNil(form.request)
        XCTAssertTrue(form.canCreate)
        XCTAssertEqual(form.menu?.choice, north)
        XCTAssertEqual(second.menu?.choice.host, .preset)
        var sent: Proposal?
        form.create(from: form.display) { sent = $0 }
        XCTAssertEqual(sent?.ai, .different(north))
        XCTAssertEqual(captured.picker.current, form.effectiveMain)
        second.cancel()
        otherReply(foreign, result)
        XCTAssertEqual(second.state, .cancelled)
        assertBlocked(second)
    }

    func testCreationPickerRejectsMismatchedListingsAndUnsupportedChoices() throws {
        let captured = try input()
        let hosts = try listing(captured.picker)
        let manualChoice = Snapshot.Selection(provider: "openrouter", model: "lab/new", effort: "xhigh", host: .automatic)
        let invalid: [Draft.PickerResult] = try [
            .unavailable, .selected(north, listing(picker(key: "c"))),
            .selected(north, listing(picker(basis: "e"))),
            .selected(manualChoice, listing(captured.picker, model: "lab/new")),
            .selected(.init(provider: "openrouter", model: "lab/K", effort: "max", host: .automatic), hosts),
            .selected(.init(provider: "openrouter", model: "lab/K", effort: "high", host: .company("other")), hosts),
            .selected(.init(provider: "openrouter", model: "lab/K", effort: "low", host: nil), hosts)
        ]
        for result in invalid {
            let form = try draft(captured)
            let before = try router(form)
            let (request, reply) = try open(form)
            reply(request, result)
            reply(request, .selected(north, hosts))
            XCTAssertTrue(form.pickerFailed)
            XCTAssertEqual(form.menu?.choice, before.choice)
            assertBlocked(form)
        }
    }

    func testCreationManualModelNeedsItsOwnValidatedListing() throws {
        let form = try draft(input())
        let before = try router(form)
        form.enterModel("bad id", from: before)
        form.openPicker(from: try XCTUnwrap(form.menu)) { _, _ in XCTFail() }
        assertBlocked(form)
        form.enterModel("lab/new", from: try XCTUnwrap(form.menu))
        let (request, reply) = try open(form)
        XCTAssertEqual(request.query.model, "lab/new")
        XCTAssertNil(request.initial)
        let manualHosts = try listing(form.input.picker, model: "lab/new")
        let selection = Snapshot.Selection(provider: "openrouter", model: "lab/new", effort: "xhigh", host: .automatic)
        reply(request, .selected(selection, manualHosts))
        XCTAssertEqual(form.menu?.model.label, "New")
        XCTAssertNil(form.menu?.entry)
        var sent: Proposal?
        form.create(from: form.display) { sent = $0 }
        XCTAssertEqual(sent?.ai, .different(selection))
    }

    func testCreationPickerLosesGrantDuringPresentation() throws {
        let captured = try input()
        var live: Input? = captured
        let form = try XCTUnwrap(Draft(captured, current: { live }))
        _ = try router(form)
        let (request, reply) = try open(form)
        live = nil
        reply(request, .selected(north, try listing(captured.picker)))
        XCTAssertEqual(form.state, .invalidated)
        XCTAssertNil(form.request)
        live = captured
        assertBlocked(form)
    }

    func testCreationRefreshRevokesOutstandingRequestBeforeIdenticalInputsReturn() throws {
        let captured = try input()
        var live: Input? = captured
        let form = try XCTUnwrap(Draft(captured, current: { live }))
        let menu = try router(form)
        let (request, reply) = try open(form)
        form.sameAsMain(from: menu)
        form.openPicker(from: menu) { _, _ in XCTFail("Overlapping picker") }
        XCTAssertTrue(form.request === request)
        live = nil
        form.revalidate()
        live = captured
        reply(request, .selected(north, try listing(captured.picker)))
        XCTAssertEqual(form.state, .invalidated)
        XCTAssertNil(form.request)
        XCTAssertNotEqual(form.menu?.choice, north)
        assertBlocked(form)
    }

    func testCreationCancellationDuringLookupWins() throws {
        let captured = try input()
        var stop: (() -> Void)?
        let form = try XCTUnwrap(Draft(captured) {
            stop?()
            return captured
        })
        stop = { [weak form] in form?.cancel() }
        form.create(from: form.display) { _ in XCTFail("Cancelled during lookup") }
        XCTAssertEqual(form.state, .cancelled)
        assertBlocked(form)
    }

    func testCreationCancelAndExactlyOnceEvenWithReentry() throws {
        let captured = try input()
        let cancelled = try draft(captured)
        cancelled.cancel()
        cancelled.rename("Late")
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertEqual(cancelled.name, "Ginger")
        assertBlocked(cancelled)

        var onLookup: (() -> Void)?
        let form = try XCTUnwrap(Draft(captured) {
            onLookup?()
            return captured
        })
        let old = form.display
        form.rename("Work")
        form.create(from: old) { _ in XCTFail() }
        let shown = form.display
        var sent: [Proposal] = []
        onLookup = {
            form.create(from: shown) { sent.append($0) }
            form.rename("Reentry")
        }
        form.create(from: shown) { proposal in
            sent.append(proposal)
            form.create(from: shown) { sent.append($0) }
            form.cancel()
        }
        onLookup = nil
        form.create(from: form.display) { sent.append($0) }
        XCTAssertEqual(form.state, .handedOff)
        XCTAssertEqual(sent.map(\.name), ["Work"])
        assertBlocked(form)
    }
}
