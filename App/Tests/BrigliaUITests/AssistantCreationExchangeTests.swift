import Combine
import Foundation
import XCTest
@testable import BrigliaUI

@MainActor
final class AssistantCreationExchangeTests: XCTestCase {
    private typealias Draft = AssistantCreationDraft
    private typealias Exchange = AssistantCreationExchange
    private typealias Snapshot = AssistantPickerSnapshot
    private typealias Grid = AssistantGridSnapshot
    private typealias Proposal = AssistantCreationProposal

    private let operation = UUID(uuidString: "B3FE0012-8765-4321-9ABC-1234567890AB")!
    private let key = String(repeating: "a", count: 64)
    private let basis = String(repeating: "b", count: 64)
    private let first = "10805db1-20d7-4e00-b250-f7165c7741eb"
    private let existing = "838d7ed9-a675-49f4-a5da-59822e51427b"
    private let created = "4accc9f1-46c1-42b0-949e-63f1b18825eb"

    private var primary: String {
        #"{"id":"default","generation":"\#(first)","key":"\#(key)"}"#
    }

    private var envelope: String {
        #"{"v":1,"action":"create","op_id":"B3FE0012-8765-4321-9ABC-1234567890AB","computer":"\#(key)","target":"#
    }

    private func applied(_ revision: Int = 42) -> String {
        envelope + #"{"id":"work","generation":"\#(created)"},"code":"applied","revision":\#(revision)}"#
    }

    private func failure(_ code: String) -> String {
        envelope + primary + #","code":"\#(code)"}"#
    }

    private func input(revision: Int = 41, grid: Grid? = nil, newBasis: String? = nil,
                       active: String = "openai", keyOverride: String? = nil) throws -> Draft.Input {
        let main = AssistantTarget(installationID: "local-only", profileID: "default", generation: first)
        let extra = AssistantTarget(installationID: "local-only", profileID: "home", generation: existing)
        let rows = [main, extra].map { target in
            Grid.Row(id: target, name: target == main ? "Alba" : "Casa",
                     character: target == main ? .bree : .tofu, provider: "Display only",
                     state: .off, canChooseProvider: false, canOpenSettings: false, canRetry: false)
        }
        let roster = try XCTUnwrap(grid ?? Grid(computer: "Desktop", rows: rows, canCreate: true, canManagePhones: false))
        let computer = keyOverride ?? key
        let binding = Snapshot.Binding(target: main, computerKey: computer, assistantKey: computer)
        let target = #"{"id":"default","generation":"\#(first)","key":"\#(computer)"}"#
        let model = #"{"id":"mini","label":"Small","efforts":["low","high"],"default_effort":"low"}"#
        let router = #"{"id":"lab/base","label":"Base","efforts":["high"],"default_effort":"high","host":"default","preset":"east"}"#
        let one = #"{"id":"openai","label":"First","model":"mini","effort":"low","models":[\#(model)]}"#
        let two = #"{"id":"openrouter","label":"Second","model":"lab/base","effort":"high","models":[\#(router)]}"#
        let text = #"{"v":2,"computer":"\#(computer)","target":\#(target),"basis":"\#(newBasis ?? basis)","providers":[\#(one),\#(two)],"active":"\#(active)"}"#
        let picker = try XCTUnwrap(Snapshot(Data(text.utf8), captured: binding, current: binding))
        return Draft.Input(grid: roster, rosterRevision: revision, picker: picker)
    }

    @MainActor
    private final class Owner {
        let session: Exchange.Session
        var live: Exchange.Session
        var roster: Draft.Input
        var draftInput: Draft.Input?
        var admitted = true
        var computer = true
        var picker = true
        var reply: Data?
        var waitForReply: XCTestExpectation?
        var onLookup: (() -> Void)?
        var onSend: (() -> Void)?
        var sent: [Exchange.Request] = []

        init(_ input: Draft.Input, _ answer: String, primary: Snapshot.Binding? = nil) {
            let session = Exchange.Session(callerID: "local-caller", primary: primary ?? input.picker.binding)
            self.session = session
            live = session
            roster = input
            draftInput = input
            reply = Data(answer.utf8)
        }

        func connect(_ draft: Draft) -> Exchange? {
            Exchange(draft: draft, session: session, current: {
                let action = self.onLookup
                self.onLookup = nil
                action?()
                return Exchange.Grant(session: self.live, input: self.roster, admitted: self.admitted,
                                      supportsComputerV1: self.computer, supportsPickerV2: self.picker)
            }, transport: { request, captured in
                self.sent.append(request)
                XCTAssertTrue(captured === self.session)
                self.onSend?()
                if let wait = self.waitForReply {
                    let result = await XCTWaiter.fulfillment(of: [wait], timeout: 30)
                    XCTAssertEqual(result, .completed)
                }
                guard let answer = self.reply else { throw CancellationError() }
                return answer
            })
        }
    }

    private func setup(_ answer: String, revision: Int = 41) throws -> (Owner, Draft, Exchange) {
        let captured = try input(revision: revision)
        let owner = Owner(captured, answer)
        let draft = try XCTUnwrap(Draft(captured) { owner.draftInput })
        return (owner, draft, try XCTUnwrap(owner.connect(draft)))
    }

    private func handoff(_ draft: Draft) throws -> Proposal {
        var proposal: Proposal?
        draft.create(from: draft.display) { proposal = $0 }
        return try XCTUnwrap(proposal)
    }

    private func submit(_ draft: Draft, _ exchange: Exchange) throws -> Task<Void, Never> {
        var task: Task<Void, Never>?
        draft.create(from: draft.display) { proposal in
            task = exchange.submit(proposal, operationID: operation)
            XCTAssertNil(exchange.submit(proposal, operationID: operation))
        }
        return try XCTUnwrap(task)
    }

    func testExchangeCreationInheritedExactBytesAndSingleDelivery() async throws {
        let (owner, draft, exchange) = try setup(applied())
        let before = draft.input.picker.current
        draft.rename("  Cafe\u{301}  \"月\" \\ Work  ")
        let task = try submit(draft, exchange)
        XCTAssertEqual(exchange.state, .submitting(operation))
        XCTAssertTrue(owner.sent.isEmpty)
        await task.value
        let request = try XCTUnwrap(owner.sent.first)
        let expected = envelope + primary + #","revision":41,"name":"Cafe\#("\u{301}")  \"月\" \\ Work","character":"ginger"}"#
        XCTAssertEqual(request.input, Data(expected.utf8))
        XCTAssertEqual(request.operationID, operation)
        XCTAssertEqual(request.basis, basis)
        XCTAssertEqual(request.effectiveMain, before)
        XCTAssertEqual(exchange.operation, request)
        XCTAssertEqual(exchange.state, .finished(operation, .applied(id: "work", generation: created, revision: 42)))
        draft.create(from: draft.display) { _ in XCTFail("Second handoff") }
        draft.cancel()
        XCTAssertEqual(owner.sent.count, 1)
        XCTAssertEqual(draft.input.picker.current, before)
        XCTAssertNil(draft.input.picker.change)
    }

    private func manualSelection(_ draft: Draft) throws -> Snapshot.Selection {
        let picker = draft.input.picker
        draft.chooseDifferent(from: draft.display)
        draft.select(.provider("openrouter"), from: try XCTUnwrap(draft.menu))
        let model = #"lab/K"\x"#
        draft.enterModel(model, from: try XCTUnwrap(draft.menu))
        let query = try XCTUnwrap(picker.hostQuery(model: model))
        let echo = String(decoding: query.input, as: UTF8.self)
        let metadata = #"{"id":"lab/K\"\\x","label":"Manual","efforts":["high"],"default_effort":"high","host":"automatic"}"#
        let row = #"{"slug":"north","name":"Company","degraded":false}"#
        let bytes = Data(#"{"query":\#(echo),"model":\#(metadata),"rows":[\#(row)]}"#.utf8)
        let listing = try XCTUnwrap(picker.hosts(bytes, for: query, current: picker.binding, proposedModel: model))
        let choice = Snapshot.Selection(provider: "openrouter", model: model, effort: "high", host: .company("north"))
        XCTAssertFalse(picker.accepts(choice))
        XCTAssertTrue(picker.accepts(choice, listing: listing))
        draft.openPicker(from: try XCTUnwrap(draft.menu)) { request, reply in
            XCTAssertEqual(request.query, query)
            reply(request, .selected(choice, listing))
            reply(request, .cancelled)
        }
        XCTAssertEqual(draft.menu?.listing, listing)
        return choice
    }

    func testExchangeCreationManualHostUsesOriginalListingOnce() async throws {
        let (owner, draft, exchange) = try setup(applied())
        let picker = draft.input.picker
        let choice = try manualSelection(draft)
        try await submit(draft, exchange).value
        let fields = #"{"provider":"openrouter","model":"lab/K\"\\x","effort":"high","host":"north"}"#
        let expected = envelope + primary + #","revision":41,"name":"Ginger","character":"ginger","choice":{"basis":"\#(basis)","selection":\#(fields)}}"#
        XCTAssertEqual(owner.sent.map(\.input), [Data(expected.utf8)])
        XCTAssertEqual(exchange.state, .finished(operation, .applied(id: "work", generation: created, revision: 42)))
        XCTAssertEqual(draft.input.picker.current, picker.current)
        XCTAssertNil(draft.input.picker.change)
        XCTAssertEqual(draft.menu?.choice, choice)
    }

    func testExchangeCreationManualHostWrongPrimaryAtHandoffNeverFallsBack() throws {
        let (owner, draft, exchange) = try setup(applied())
        let choice = try manualSelection(draft)
        let replaced = try input(grid: draft.input.grid, keyOverride: String(repeating: "e", count: 64))
        draft.create(from: draft.display) { proposal in
            XCTAssertEqual(proposal.ai, .different(choice))
            owner.roster = replaced
            XCTAssertNil(exchange.submit(proposal, operationID: operation))
        }
        XCTAssertEqual(exchange.state, .invalidated)
        XCTAssertTrue(owner.sent.isEmpty)
        XCTAssertEqual(draft.input.picker.current?.provider, "openai")
        XCTAssertNil(draft.input.picker.change)
    }

    func testExchangeCreationExplicitWithoutHostAndCorrelatedRejection() async throws {
        let (owner, draft, exchange) = try setup(failure("name_taken"))
        draft.chooseDifferent(from: draft.display)
        draft.select(.effort("high"), from: try XCTUnwrap(draft.menu))
        let proposal = try handoff(draft)
        let task = try XCTUnwrap(exchange.submit(proposal, operationID: operation))
        await task.value
        let fields = #"{"provider":"openai","model":"mini","effort":"high"}"#
        let expected = envelope + primary + #","revision":41,"name":"Ginger","character":"ginger","choice":{"basis":"\#(basis)","selection":\#(fields)}}"#
        XCTAssertEqual(owner.sent.map(\.input), [Data(expected.utf8)])
        XCTAssertEqual(exchange.state, .finished(operation, .rejected(.nameTaken)))
        XCTAssertNil(exchange.submit(proposal, operationID: operation))
        XCTAssertEqual(draft.input.picker.current?.effort, "low")
    }

    func testExchangeCreationProposalOnlyAndWrongIssue() throws {
        let captured = try input()
        let plain = try XCTUnwrap(Draft(captured) { captured })
        let foreign = try handoff(plain)
        XCTAssertEqual(plain.state, .handedOff)
        let owner = Owner(captured, applied())
        XCTAssertNil(owner.connect(plain))
        for useForeign in [true, false] {
            let draft = try XCTUnwrap(Draft(captured) { captured })
            let exchange = try XCTUnwrap(owner.connect(draft))
            XCTAssertNil(owner.connect(draft))
            let real = try handoff(draft)
            let rebuilt = Proposal(rosterRevision: real.rosterRevision, binding: real.binding,
                                   basis: real.basis, effectiveMain: real.effectiveMain,
                                   name: real.name, character: real.character, ai: real.ai)
            XCTAssertEqual(real, foreign)
            XCTAssertEqual(real, rebuilt)
            XCTAssertNil(exchange.submit(useForeign ? foreign : rebuilt, operationID: operation))
            XCTAssertEqual(exchange.state, .invalidated)
            XCTAssertNil(exchange.submit(real, operationID: operation))
            XCTAssertTrue(owner.sent.isEmpty)
        }
    }

    func testExchangeCreationRequiresAuthenticatedPrimaryAndBothCapabilities() throws {
        let captured = try input()
        let other = try input(grid: captured.grid, keyOverride: String(repeating: "e", count: 64))
        let owner = Owner(captured, applied())
        func denied(_ candidate: Owner, line: UInt = #line) throws {
            let draft = try XCTUnwrap(Draft(captured) { captured })
            XCTAssertNil(candidate.connect(draft), line: line)
            XCTAssertTrue(candidate.sent.isEmpty, line: line)
        }
        owner.admitted = false
        try denied(owner)
        owner.admitted = true
        owner.computer = false
        try denied(owner)
        owner.computer = true
        owner.picker = false
        try denied(owner)
        owner.picker = true
        owner.roster = other
        try denied(owner)
        owner.roster = captured
        owner.live = Exchange.Session(callerID: "different", primary: captured.picker.binding)
        try denied(owner)
        try denied(Owner(captured, applied(), primary: other.picker.binding))
        let extra = Snapshot.Binding(target: captured.grid.rows[1].id, computerKey: key, assistantKey: basis)
        try denied(Owner(captured, applied(), primary: extra))
    }

    func testExchangeCreationReleasedSessionCannotRebindDraft() throws {
        let captured = try input()
        let draft = try XCTUnwrap(Draft(captured) { captured })
        let owner = Owner(captured, applied())
        var exchange = owner.connect(draft)
        weak var previous = exchange
        XCTAssertNotNil(exchange)
        exchange?.invalidate()
        exchange = nil
        XCTAssertNil(previous)
        XCTAssertNil(Owner(captured, applied()).connect(draft))
        XCTAssertTrue(owner.sent.isEmpty)
    }

    func testExchangeCreationRechecksDraftAndGrantBeforeDispatch() async throws {
        for change in 0..<8 {
            let (owner, draft, exchange) = try setup(applied())
            let task = try submit(draft, exchange)
            let grid = draft.input.grid
            switch change {
            case 0: owner.live = Exchange.Session(callerID: owner.session.callerID, primary: owner.session.primary)
            case 1: owner.roster = try input(grid: grid, newBasis: String(repeating: "f", count: 64))
            case 2: owner.roster = try input(grid: grid, active: "openrouter")
            case 3: owner.roster = try input(revision: 42, grid: grid)
            case 4: owner.roster = try input()
            case 5: owner.draftInput = nil
            case 6: draft.cancel()
            default: task.cancel()
            }
            await task.value
            XCTAssertEqual(exchange.state, .invalidated)
            XCTAssertNil(exchange.operation)
            XCTAssertTrue(owner.sent.isEmpty)
            XCTAssertEqual(draft.state, .handedOff)
        }
    }

    func testExchangeCreationSynchronousRevocationCannotBeRestored() throws {
        let (owner, draft, exchange) = try setup(applied())
        let proposal = try handoff(draft)
        let id = operation
        owner.onLookup = {
            XCTAssertNil(exchange.submit(proposal, operationID: id))
            exchange.invalidate()
        }
        XCTAssertNil(exchange.submit(proposal, operationID: id))
        XCTAssertNil(exchange.submit(proposal, operationID: id))
        XCTAssertEqual(exchange.state, .invalidated)
        XCTAssertTrue(owner.sent.isEmpty)
    }

    func testExchangeCreationReplyRequiresSameLiveCallerAndPicker() async throws {
        for change in 0..<7 {
            let (owner, draft, exchange) = try setup(applied())
            let changed = try input(grid: draft.input.grid, active: "openrouter")
            let replacement = Exchange.Session(callerID: "another", primary: owner.session.primary)
            owner.onSend = {
                switch change {
                case 0: owner.live = replacement
                case 1: owner.computer = false
                case 2: owner.draftInput = changed
                case 3: owner.roster = changed
                case 4: draft.cancel()
                case 5:
                    owner.admitted = false
                    exchange.revalidate()
                    owner.admitted = true
                default: owner.reply = nil
                }
            }
            let proposal = try handoff(draft)
            let task = try XCTUnwrap(exchange.submit(proposal, operationID: operation))
            await task.value
            owner.onSend = nil
            XCTAssertEqual(exchange.state, .finished(operation, .unconfirmed))
            XCTAssertEqual(exchange.operation, owner.sent.first)
            XCTAssertNil(exchange.submit(proposal, operationID: operation))
            XCTAssertEqual(owner.sent.count, 1)
            XCTAssertEqual(draft.input.picker.current?.provider, "openai")
        }
    }

    func testExchangeCreationDismissedWhileSuspendedKeepsOperationForReconciliation() async throws {
        let (owner, draft, exchange) = try setup(applied())
        let entered = XCTestExpectation(description: "Owner received the request")
        let release = XCTestExpectation(description: "Owner returned a late reply")
        owner.waitForReply = release
        owner.onSend = { entered.fulfill() }
        let task = try submit(draft, exchange)
        let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
        XCTAssertEqual(result, .completed)
        draft.cancel()
        XCTAssertEqual(exchange.state, .finished(operation, .unconfirmed))
        release.fulfill()
        await task.value
        XCTAssertEqual(exchange.state, .finished(operation, .unconfirmed))
        XCTAssertEqual(owner.sent.count, 1)
        XCTAssertEqual(exchange.operation, owner.sent.first)
    }

    func testExchangeCreationRevisionAndNameLimits() async throws {
        let maximum = 9_007_199_254_740_991
        for revision in [0, maximum, maximum + 1, Int.max] {
            let (owner, draft, exchange) = try setup(applied(), revision: revision)
            let proposal = try handoff(draft)
            XCTAssertEqual(proposal.rosterRevision, revision)
            XCTAssertNil(exchange.submit(proposal, operationID: operation))
            XCTAssertTrue(owner.sent.isEmpty)
        }
        let (owner, draft, exchange) = try setup(applied(maximum), revision: maximum - 1)
        let name = "ab" + String(repeating: "\u{301}", count: 511)
        XCTAssertEqual(name.utf8.count, 1024)
        draft.rename(name)
        try await submit(draft, exchange).value
        let expected = envelope + primary + #","revision":9007199254740990,"name":"\#(name)","character":"ginger"}"#
        XCTAssertEqual(owner.sent.map(\.input), [Data(expected.utf8)])
        XCTAssertEqual(exchange.state, .finished(operation, .applied(id: "work", generation: created, revision: maximum)))
        XCTAssertEqual(draft.state, .handedOff)
    }

    func testExchangeCreationRejectsContradictoryOrMalformedResults() async throws {
        let ok = applied()
        let denied = failure("conflict")
        func replace(_ token: String, _ replacement: String) -> String {
            ok.replacingOccurrences(of: token, with: replacement)
        }
        let bad = [
            "", "{}", ok + "{}", ok + "\n", String(ok.dropLast()) + ",}",
            replace(#""v":1"#, #""v":true"#), replace(#""v":1"#, #""v":1.0"#),
            replace(#""v":1"#, #""v":1,"v":1"#), replace(#""v":1"#, #""v":1,"\u0076":1"#),
            replace("create", "pick"), replace(key, basis), replace(operation.uuidString, operation.uuidString.lowercased()),
            replace("applied", "pending"), replace("applied", "unknown"), replace("applied", "failed"),
            replace(#","code":"applied""#, ""), replace(#","revision":42"#, ""),
            replace(#""revision":42"#, #""revision":true"#), replace(#""revision":42"#, #""revision":4.2e1"#),
            replace(#""revision":42"#, #""revision":42.0"#), replace(#""revision":42"#, #""revision":"42""#),
            applied(41), applied(43), applied(9_007_199_254_740_992),
            replace(#""id":"work""#, #""id":"work","id":"work""#),
            replace(created, existing), replace(created, first), replace(created, created.uppercased()),
            replace(created, "work.1"), replace(created, String(created.dropLast())),
            replace("work", "default"), replace("work", "home"), replace("work", "all"),
            replace("work", "shared"), replace("work", "profiles"), replace("work", "-work"),
            replace("work", "WORK"), replace("work", String(repeating: "a", count: 25)),
            failure("applied"), failure("pending"), failure("unknown"),
            // These two don't rule out that the assistant was created.
            failure("expired"), failure("unavailable"),
            denied.replacingOccurrences(of: first, with: created),
            denied.replacingOccurrences(of: "default", with: "work"),
            denied.replacingOccurrences(of: #","key":"\#(key)""#, with: ""),
            denied.replacingOccurrences(of: #""key":"\#(key)""#, with: #""key":"\#(basis)""#),
            String(denied.dropLast()) + #","revision":42}"#
        ]
        for (index, answer) in bad.enumerated() {
            let (owner, draft, exchange) = try setup(answer)
            try await submit(draft, exchange).value
            XCTAssertEqual(exchange.state, .finished(operation, .unconfirmed), "Fixture \(index)")
            XCTAssertEqual(owner.sent.count, 1)
            XCTAssertEqual(exchange.operation, owner.sent.first)
            XCTAssertEqual(draft.state, .handedOff)
        }
    }

    func testExchangeCreationResultOfANewerCLI() async throws {
        let more = #","note":{"it":["Fatto: già pronto"]},"code":"#
        func newer(_ reply: String) -> String {
            reply.replacingOccurrences(of: #""id":""#, with: #""slot":3,"id":""#).replacingOccurrences(of: #","code":"#, with: more)
        }
        let results: [(String, Exchange.Outcome)] = [
            (newer(applied()), .applied(id: "work", generation: created, revision: 42)),
            (newer(failure("conflict")), .rejected(.conflict)),
            (newer(failure("later")), .unconfirmed),
            (newer(applied()).replacingOccurrences(of: "applied", with: "applied_later"), .unconfirmed)
        ]
        for (index, (answer, expected)) in results.enumerated() {
            XCTAssertTrue(answer.contains(more) && answer.contains("slot"))
            let (owner, draft, exchange) = try setup(answer)
            try await submit(draft, exchange).value
            XCTAssertEqual(exchange.state, .finished(operation, expected), "Fixture \(index)")
            XCTAssertEqual(owner.sent.count, 1)
        }
    }

    func testExchangeCreationReplyByteLimitAndInvalidUTF8() async throws {
        XCTAssertEqual(Exchange.Request.maximumBytes, 4096)
        for size in [4096, 4097] {
            let (owner, draft, exchange) = try setup(applied())
            var data = Data(applied().utf8)
            data.insert(contentsOf: repeatElement(UInt8(0x61), count: size - data.count), at: 1)
            XCTAssertEqual(data.count, size)
            owner.reply = data
            try await submit(draft, exchange).value
            XCTAssertEqual(exchange.state, .finished(operation, .unconfirmed))
            XCTAssertEqual(draft.state, .handedOff)
        }
        let (owner, draft, exchange) = try setup(applied())
        owner.reply = Data([0x7b, 0xff, 0x7d])
        try await submit(draft, exchange).value
        XCTAssertEqual(exchange.state, .finished(operation, .unconfirmed))
        XCTAssertEqual(draft.state, .handedOff)
    }

    func testExchangeCreationSynchronousObserverRetiresControlsBeforeNotification() throws {
        let (owner, draft, exchange) = try setup(applied())
        let old = draft.display
        var notifications = 0
        var observing = false
        let observation = draft.objectWillChange.sink { _ in
            XCTAssertFalse(observing)
            observing = true
            defer { observing = false }
            notifications += 1
            XCTAssertFalse(draft.display === old)
            draft.rename("Reentry")
            draft.create(from: old) { _ in XCTFail("Old display") }
            draft.create(from: draft.display) { _ in XCTFail("Reentrant Create") }
            if notifications == 1 {
                draft.cancel()
                XCTAssertEqual(draft.state, .editing)
            }
        }
        defer { observation.cancel() }
        draft.rename("Work")
        XCTAssertEqual(notifications, 2)
        XCTAssertEqual(draft.name, "Work")
        XCTAssertEqual(draft.state, .cancelled)
        XCTAssertEqual(exchange.state, .invalidated)
        XCTAssertTrue(owner.sent.isEmpty)
    }
}
