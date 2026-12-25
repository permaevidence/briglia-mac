import Foundation
import XCTest
@testable import BrigliaUI

@MainActor
final class AssistantLocalScopeTests: XCTestCase {
    private typealias Picker = AssistantPickerSnapshot
    private typealias Binding = Picker.Binding
    private typealias Session = AssistantPickerSession
    private typealias Choice = AssistantPickerChoice

    private let computer = String(repeating: "a", count: 64)
    private let assistant = String(repeating: "b", count: 64)
    private let generation = "be346e79-e424-4168-a301-5bbc8967f103"
    private let replacement = "be346e79-e424-4168-a301-5bbc8967f104"

    private func target(_ id: String = "work", generation: String? = nil,
                        installation: String = "desk-é") -> AssistantTarget {
        .init(installationID: installation, profileID: id, generation: generation ?? self.generation)
    }

    private func context(_ binding: Binding, admitted: Bool = true, supported: Bool = true,
                         enabled: Bool = true) throws -> Session.Context {
        let main = target("default", generation: "main.1", installation: binding.target.installationID)
        let rows = [main, binding.target].map { id in
            AssistantGridSnapshot.Row(id: id, name: id == main ? "Main" : "Work",
                character: id == main ? .bree : .ginger, provider: "Router", state: .unavailable,
                canChooseProvider: enabled, canOpenSettings: false, canRetry: false)
        }
        let grid = try XCTUnwrap(AssistantGridSnapshot(computer: "Desktop", rows: rows,
                                                       canCreate: true, canManagePhones: false))
        return .init(grid: grid, binding: binding, supportsPickerV2: supported, admitted: admitted)
    }

    // Independent fixtures, never decoded from the request under test.
    private struct Wire: Sendable {
        let scope: String
        var version = 2
        let basis = String(repeating: "c", count: 64)
        let operation = "9A95AF21-A766-4364-A437-A1CC11C68F7D"
        let selection = #"{"provider":"openrouter","model":"lab/new","effort":"high","host":"east"}"#

        var read: String { #"{"v":\#(version),\#(scope)}"# }
        var query: String { #"{"v":\#(version),\#(scope),"basis":"\#(basis)","model":"lab/new"}"# }
        var pick: String { #"{"v":\#(version),"action":"pick","op_id":"\#(operation)",\#(scope)"# }
        var choice: String { #"\#(pick),"choice":{"basis":"\#(basis)","selection":\#(selection)}}"# }

        func snapshot(_ status: String? = nil) -> Data {
            let id = status == "applied" ? "lab/new" : "lab/old"
            let host = status == "applied" ? "east" : "automatic"
            let effort = status == "applied" ? "high" : "low"
            let model = #"{"id":"\#(id)","label":"Model","efforts":["low","high"],"default_effort":"low","host":"\#(host)"}"#
            let row = #"{"id":"openrouter","label":"Router","model":"\#(id)","effort":"\#(effort)","models":[\#(model)]}"#
            let change = status.map { #","change":{"op_id":"\#(operation)","status":"\#($0)","selection":\#(selection)}"# } ?? ""
            return Data(#"{"v":\#(version),\#(scope),"basis":"\#(basis)","providers":[\#(row)],"active":"openrouter"\#(change)}"#.utf8)
        }

        var listing: Data {
            let model = #"{"id":"lab/new","label":"Model","efforts":["low","high"],"default_effort":"low","host":"automatic"}"#
            return Data(#"{"query":\#(query),"model":\#(model),"rows":[{"slug":"east","name":"East","degraded":false}]}"#.utf8)
        }
        var failure: Data { Data(#"{"query":\#(query),"failure":"stale"}"#.utf8) }
        func receipt(_ code: String) -> Data { Data(#"\#(pick),"code":"\#(code)"}"#.utf8) }
    }

    private func wire(_ suffix: String = "") -> Wire {
        Wire(scope: #""computer":"\#(computer)","target":{"id":"work","generation":"\#(generation)"\#(suffix)}"#)
    }

    @MainActor
    private final class Exchange {
        let shown: Session.Context
        let wire: Wire
        let operation: UUID
        var current: Session.Context?
        var menu: Data
        var reads = 0
        var writes = 0
        var duringRead: (() -> Void)?

        init(_ shown: Session.Context, _ wire: Wire) throws {
            self.shown = shown
            self.wire = wire
            operation = try XCTUnwrap(UUID(uuidString: wire.operation))
            current = shown
            menu = wire.snapshot()
        }

        var read: Session.Read {
            AssistantPickerRead { request, captured in
                await self.respond(request, captured)
            }.read
        }

        private func respond(_ request: AssistantPickerRead.Request, _ captured: Binding) -> Data {
            reads += 1
            XCTAssertEqual(captured, shown.binding)
            XCTAssertEqual(request.input, Data(wire.read.utf8))
            XCTAssertEqual(request.profileArguments, ["--profile", "work"])
            duringRead?()
            return menu
        }

        func session() throws -> Session {
            let lookup: @MainActor (AssistantTarget) -> Session.Context? = { _ in self.current }
            if shown.binding.isLocalExtra {
                return try XCTUnwrap(Session(localExtra: shown.binding, current: lookup, read: read))
            }
            return Session(current: lookup, read: read)
        }

        func open() async throws -> Session {
            let session = try self.session()
            try await XCTUnwrap(session.open(.provider(shown.binding.target), shown: shown)).value
            XCTAssertEqual(session.state.snapshot?.binding, shown.binding)
            return session
        }

        func adapter(_ response: Data, during: @escaping @MainActor @Sendable () async throws -> Void = {}) -> Choice {
            Choice { request, captured in
                self.writes += 1
                XCTAssertEqual(captured, self.shown.binding)
                XCTAssertEqual(request.input, Data(self.wire.choice.utf8))
                XCTAssertEqual(request.profileArguments, ["--profile", "work"])
                try await during()
                return response
            }
        }
    }

    private func exchange(keyed: Bool = false) throws -> Exchange {
        if keyed {
            let binding = Binding(target: target(), computerKey: computer, assistantKey: assistant)
            return try Exchange(context(binding), wire(#","key":"\#(assistant)""#))
        }
        let binding = try XCTUnwrap(Binding(localExtra: target(), computerKey: computer))
        return try Exchange(context(binding), wire())
    }

    private func propose(_ session: Session, _ peer: Exchange) async throws -> Session.ChoiceControl {
        let request = try XCTUnwrap(session.state.request)
        let draft = try XCTUnwrap(AssistantPickerDraft(session, for: request))
        let menu = try XCTUnwrap(draft.menu)
        let wire = peer.wire
        try await XCTUnwrap(draft.loadHosts(for: "lab/new", from: menu) { query in
            XCTAssertEqual(query.binding, request.binding)
            XCTAssertEqual(query.input, Data(wire.query.utf8))
            return wire.listing
        }).value
        XCTAssertFalse(draft.select(.effort("max"), from: try XCTUnwrap(draft.menu)))
        XCTAssertFalse(draft.select(.host(.company("west")), from: try XCTUnwrap(draft.menu)))
        XCTAssertTrue(draft.select(.effort("high"), from: try XCTUnwrap(draft.menu)))
        XCTAssertTrue(draft.select(.host(.company("east")), from: try XCTUnwrap(draft.menu)))
        let edited = try XCTUnwrap(draft.menu)
        return try XCTUnwrap(draft.choiceControl(for: edited))
    }

    func testLocalScopeExactRequestsReceiptsAndExplicitRefresh() async throws {
        for keyed in [false, true] {
            for code in [Choice.Code.pending, .applied, .stale] {
                let peer = try exchange(keyed: keyed)
                let session = try await peer.open()
                let displayed = try XCTUnwrap(session.state.request)
                let control = try await propose(session, peer)
                let adapter = peer.adapter(peer.wire.receipt(code.rawValue))
                let job = try XCTUnwrap(session.submit(control, using: adapter, operationID: peer.operation))
                XCTAssertNil(session.submit(control, using: adapter, operationID: peer.operation))
                await job.value
                XCTAssertEqual(session.choiceState, .requiresRefresh(peer.operation, .receipt(code)))
                XCTAssertEqual(session.state.snapshot?.current?.model, "lab/old")
                XCTAssertNil(session.state.snapshot?.pending)
                XCTAssertNil(session.submit(control, using: adapter, operationID: peer.operation))
                XCTAssertEqual(peer.reads, 1)
                XCTAssertEqual(peer.writes, 1)

                peer.menu = peer.wire.snapshot(code.rawValue)
                try await XCTUnwrap(session.refresh(displayed)).value
                XCTAssertNil(session.refresh(displayed))
                let snapshot = try XCTUnwrap(session.state.snapshot)
                XCTAssertEqual(snapshot.change?.status.rawValue, code.rawValue)
                XCTAssertEqual(snapshot.current?.model, code == .applied ? "lab/new" : "lab/old")
                XCTAssertEqual(snapshot.pending?.model, code == .pending ? "lab/new" : nil)
                let next = try XCTUnwrap(session.state.request)
                let draft = try XCTUnwrap(AssistantPickerDraft(session, for: next))
                XCTAssertEqual(draft.menu?.canEdit, code != .pending)
                if code == .pending {
                    XCTAssertNil(session.choiceControl(for: next, selection: try XCTUnwrap(snapshot.pending)))
                }
            }
        }
    }

    func testLocalScopeRejectsForeignAndAmbiguousRepliesOnEveryPath() async throws {
        let key = #","key":"\#(assistant)""#
        let badKeys = [#","key":null"#, #","key":"""#, #","key":"\#(computer)""#,
                       key + #","\u006bey":"\#(assistant)""#, #","key":"\#(String(repeating: "d", count: 64))""#]
        for keyed in [false, true] {
            let peer = try exchange(keyed: keyed)
            let binding = peer.shown.binding
            let snapshot = try XCTUnwrap(Picker(peer.menu, captured: binding, current: binding))
            let query = try XCTUnwrap(snapshot.hostQuery(model: "lab/new"))
            func hosts(_ data: Data) -> Picker.Hosts? {
                snapshot.hosts(data, for: query, current: binding, proposedModel: "lab/new")
            }
            XCTAssertEqual(hosts(peer.wire.failure)?.failure, .stale)
            let suffix = keyed ? key : ""
            var invalid = (badKeys + [keyed ? "" : key, suffix + #","\u0069d":"work""#]).map { wire($0) }
            for (old, new) in [(generation, replacement), ("work", "other"), (computer, assistant),
                               (#""id":"work""#, #""id":null"#), (#""generation":"\#(generation)""#, #""generation":null"#)] {
                invalid.append(Wire(scope: peer.wire.scope.replacingOccurrences(of: old, with: new)))
            }
            invalid.append(Wire(scope: peer.wire.scope, version: 1))
            for bad in invalid {
                XCTAssertNotEqual(bad.read, peer.wire.read)
                peer.menu = bad.snapshot()
                do {
                    _ = try await peer.read(binding)
                    XCTFail("Accepted invalid read \(bad.read)")
                } catch {
                    XCTAssertEqual(error as? AssistantPickerRead.Failure, .invalidReply)
                }
                XCTAssertNil(hosts(bad.listing), bad.read)
                XCTAssertNil(hosts(bad.failure), bad.read)
                peer.menu = peer.wire.snapshot()
                let session = try await peer.open()
                let control = try await propose(session, peer)
                let adapter = peer.adapter(bad.receipt("applied"))
                try await XCTUnwrap(session.submit(control, using: adapter, operationID: peer.operation)).value
                XCTAssertEqual(session.choiceState, .requiresRefresh(peer.operation, .unknown), bad.read)
                XCTAssertEqual(session.state.snapshot?.current?.model, "lab/old")
            }
            XCTAssertEqual(peer.writes, invalid.count)
        }
    }

    func testLocalScopeRequiresExplicitValidExtraAndNeverRepairsKeyedInput() async throws {
        for id in ["", "default", "all", "shared", "profiles", "Work", "-work", "work\n", String(repeating: "x", count: 25)] {
            XCTAssertNil(Binding(localExtra: target(id), computerKey: computer))
        }
        for value in ["", "main.1", generation.uppercased(), generation + "\n", generation.replacingOccurrences(of: "-", with: "")] {
            XCTAssertNil(Binding(localExtra: target(generation: value), computerKey: computer))
        }
        for installation in ["", "  "] {
            XCTAssertNil(Binding(localExtra: target(installation: installation), computerKey: computer))
        }
        let peer = try exchange()
        let local = peer.shown.binding
        XCTAssertEqual(local.assistantKey, "")
        XCTAssertNotEqual(local, try exchange(keyed: true).shown.binding)
        for key in ["", "fake", computer.uppercased(), String(computer.dropLast()), computer + "\n", computer] {
            if key != computer { XCTAssertNil(Binding(localExtra: target(), computerKey: key)) }
            let bad = Binding(target: target(), computerKey: computer, assistantKey: key)
            XCTAssertEqual(bad.assistantKey, key)
            XCTAssertNotEqual(bad, local)
            XCTAssertNil(Session(localExtra: bad, current: { _ in peer.current }, read: peer.read))
            let shown = try context(bad)
            let session = Session(current: { _ in shown }, read: peer.read)
            XCTAssertNil(session.open(.provider(bad.target), shown: shown))
            XCTAssertNil(Picker(peer.menu, captured: bad, current: bad))
            do {
                _ = try await peer.read(bad)
                XCTFail("Sent an invalid public binding")
            } catch {
                XCTAssertEqual(error as? AssistantPickerRead.Failure, .invalidScope)
            }
        }
        XCTAssertEqual(peer.reads, 0)
    }

    func testLocalScopeCannotGrantAdmissionOrEnterCreation() throws {
        let peer = try exchange()
        let binding = peer.shown.binding
        let action = AssistantGridAction.provider(binding.target)
        let session = try peer.session()
        for denied in try [context(binding, admitted: false), context(binding, supported: false), context(binding, enabled: false)] {
            XCTAssertNil(session.open(action, shown: denied))
            peer.current = denied
            XCTAssertNil(session.open(action, shown: peer.shown))
        }
        peer.current = nil
        XCTAssertNil(session.open(action, shown: peer.shown))
        peer.current = peer.shown
        XCTAssertNil(session.open(.provider(target("other")), shown: peer.shown))
        XCTAssertEqual(peer.reads, 0)

        let snapshot = try XCTUnwrap(Picker(peer.menu, captured: binding, current: binding))
        let input = AssistantCreationDraft.Input(grid: peer.shown.grid, rosterRevision: 1, picker: snapshot)
        XCTAssertNil(AssistantCreationDraft(input, current: { input }))
    }

    func testLocalScopeReplacementBeforeDispatchAndDuringDelivery() async throws {
        let peer = try exchange()
        let original = peer.shown.binding
        let session = try peer.session()
        let changed = try [
            XCTUnwrap(Binding(localExtra: target(generation: replacement), computerKey: computer)),
            XCTUnwrap(Binding(localExtra: target(installation: "desk-e\u{301}"), computerKey: computer)),
            XCTUnwrap(Binding(localExtra: target(), computerKey: assistant)),
            XCTUnwrap(Binding(localExtra: target("other"), computerKey: computer)),
            exchange(keyed: true).shown.binding
        ]
        let snapshot = try XCTUnwrap(Picker(peer.menu, captured: original, current: original))
        let query = try XCTUnwrap(snapshot.hostQuery(model: "lab/new"))
        for binding in changed {
            let next = try context(binding)
            XCTAssertNotEqual(binding, original)
            XCTAssertNil(Picker(peer.menu, captured: original, current: binding))
            XCTAssertNil(snapshot.hosts(peer.wire.listing, for: query, current: binding, proposedModel: "lab/new"))
            peer.current = next
            XCTAssertNil(session.open(.provider(binding.target), shown: next))
            XCTAssertNil(session.open(.provider(original.target), shown: peer.shown))
            peer.current = peer.shown
            peer.duringRead = { [weak peer] in peer?.current = next }
            try await XCTUnwrap(session.open(.provider(original.target), shown: peer.shown)).value
            XCTAssertNil(session.state.request)
            XCTAssertNil(session.state.snapshot)

            peer.duringRead = nil
            peer.current = peer.shown
            try await XCTUnwrap(session.open(.provider(original.target), shown: peer.shown)).value
            let control = try await propose(session, peer)
            let adapter = peer.adapter(peer.wire.receipt("pending")) { peer.current = next }
            try await XCTUnwrap(session.submit(control, using: adapter, operationID: peer.operation)).value
            XCTAssertNil(session.state.request)
            XCTAssertEqual(session.choiceState, .idle)
        }
        XCTAssertEqual(peer.reads, 2 * changed.count)
        XCTAssertEqual(peer.writes, changed.count)
    }

    func testLocalScopeLateReceiptCannotReplaceRefreshedMenu() async throws {
        let peer = try exchange()
        let session = try await peer.open()
        let displayed = try XCTUnwrap(session.state.request)
        let control = try await propose(session, peer)
        let adapter = peer.adapter(peer.wire.receipt("applied")) {
            peer.menu = peer.wire.snapshot("pending")
            try await XCTUnwrap(session.refresh(displayed)).value
            XCTAssertEqual(session.choiceState, .busy)
        }
        try await XCTUnwrap(session.submit(control, using: adapter, operationID: peer.operation)).value
        XCTAssertEqual(session.choiceState, .idle)
        XCTAssertEqual(session.state.snapshot?.current?.model, "lab/old")
        XCTAssertEqual(session.state.snapshot?.pending?.model, "lab/new")
        XCTAssertNil(session.submit(control, using: adapter, operationID: peer.operation))
        XCTAssertEqual(peer.writes, 1)
    }

    func testLocalScopeCancellationBeforeAndAfterTransportEntry() async throws {
        let peer = try exchange()
        let session = try await peer.open()
        let control = try await propose(session, peer)
        let adapter = peer.adapter(peer.wire.receipt("applied")) {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let queued = try XCTUnwrap(session.submit(control, using: adapter, operationID: peer.operation))
        queued.cancel()
        await queued.value
        XCTAssertEqual(peer.writes, 0)
        XCTAssertEqual(session.choiceState, .idle)
        try await XCTUnwrap(session.submit(control, using: adapter, operationID: peer.operation)).value
        XCTAssertEqual(peer.writes, 1)
        XCTAssertEqual(session.choiceState, .requiresRefresh(peer.operation, .unknown))
        XCTAssertNil(session.submit(control, using: adapter, operationID: peer.operation))
    }
}
