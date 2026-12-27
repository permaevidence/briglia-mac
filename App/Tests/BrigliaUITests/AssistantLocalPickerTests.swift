#if DEBUG
import Combine
import Foundation
import os
import XCTest
@testable import BrigliaUI
@testable import HostKit

private final class PickerGate: Sendable {
    let entered = XCTestExpectation(description: "Local picker request")
    let resume = DispatchSemaphore(value: 0)
    let stillActive = OSAllocatedUnfairLock(initialState: Bool?.none)

    func pause(_ active: () -> Bool) {
        entered.fulfill()
        XCTAssertEqual(resume.wait(timeout: .now() + 40), .success)
        let valid = active()
        stillActive.withLock { $0 = valid }
    }

    func wait() async throws {
        let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
        XCTAssertEqual(result, .completed)
        if result != .completed { throw CancellationError() }
    }
}

private final class LocalPickerWire: Sendable {
    typealias Object = [String: Any]
    static let prepare = "assistant_delete_prepare"
    static let read = "assistant_picker_read"
    static let hosts = "assistant_picker_hosts"
    static let choose = "assistant_picker_choose"
    static let instance = String(repeating: "a", count: 32)
    static let key = String(repeating: "b", count: 64)
    static let basis = String(repeating: "c", count: 64)
    static let hash = String(repeating: "ab", count: 20)
    static let main = "00000000-0000-4000-8000-000000000000"
    static let scope = #""computer":"\#(key)","target":{"id":"default","generation":"\#(main)","key":"\#(key)"}"#
    static let query = #"{"v":2,\#(scope)}"#
    static let listing = #"{"v":2,\#(scope),"basis":"\#(basis)","model":"lab/router"}"#
    static let model = #"{"id":"lab/router","label":"Router","efforts":["low","high"],"default_effort":"low","host":"automatic"}"#
    static let simple = #"{"id":"openai","label":"Plain","model":"small","effort":"low","models":[{"id":"small","label":"Small","efforts":["low","high"],"default_effort":"low"}]}"#
    static let router = #"{"id":"openrouter","label":"Router","model":"lab/router","effort":"low","models":[\#(model)]}"#
    static let selection = #"{"provider":"openrouter","model":"lab/router","effort":"high","host":"west"}"#
    static let menu = #"{"v":2,\#(scope),"basis":"\#(basis)","providers":[\#(simple),\#(router)],"active":"openai"}"#
    static let pending = String(menu.dropLast()) + #","change":{"op_id":"pending-id","status":"pending","selection":\#(selection)}}"#
    static let listed = #"{"query":\#(listing),"model":\#(model),"rows":[{"slug":"west","name":"West","degraded":false}]}"#

    let count: Int
    let busy: Bool
    let pause: PickerGate?
    let pauseAt: Int
    let transform: @Sendable (Int, Object) -> Object?
    let calls = OSAllocatedUnfairLock(initialState: [String]())

    init(count: Int = 2, busy: Bool = false, pause: PickerGate? = nil, at: Int = 0,
         transform: @escaping @Sendable (Int, Object) -> Object? = { _, reply in reply }) {
        self.count = count
        self.busy = busy
        self.pause = pause
        self.pauseAt = at
        self.transform = transform
    }

    func generation(_ index: Int) -> String { String(Self.main.dropLast()) + String(index) }
    func profile(_ index: Int) -> String { index == 0 ? "default" : "extra-\(index)" }
    func name(_ index: Int) -> String { index == 0 ? "Cafe\u{301}" : "Desk \(index)" }

    func snapshot(revision: Int = 41) throws -> Snapshot {
        var s = Snapshot.empty(at: 1000)
        s.starter = "starter"
        s.pass = 1
        s.begun = 1
        s.observed = true
        s.adoptionAbsent = false
        s.adoption = .init(executable: "/synthetic/bin/engine", dataRoot: "/synthetic/data",
                           hostedConsent: true, hostedEstablished: true, permissionsPassed: "full", cliVersion: "1.0")
        s.view = "running"
        s.desired = "running"
        s.intentCounter = 4
        s.launch = .init(phase: "running")
        s.leaseHeld = true
        s.ownerIsOwnChild = true
        s.ownerParentedHere = true
        s.ownerObservedAt = 9
        s.lastGeneration = 4
        s.owner = try XCTUnwrap(OwnerStatus.decode([
            "instance_id": Self.instance, "pid": 88, "start_time": 50, "image": 3, "host_api": 1,
            "owner": ["kind": "host", "tty": false] as Object, "task": ["active": busy],
            "intent_counter": 4, "data_root": "/synthetic/data", "mode": "full", "admission": "open",
            "capabilities": ["unified_updates"],
            "updates": ["schema": 1, "managed": true, "generation": 4, "host_report_at": 999,
                        "executable": "/synthetic/bin/engine", "active": NSNull()] as Object,
            "assistants": ["runner_api": 1, "registry": true, "has_extras": true,
                           "main_generation": Self.main, "supervisor": true] as Object
        ]))
        let rows = (1..<count).map {
            Snapshot.Extras.Row(profile: profile($0), generation: generation($0), enabled: true, state: "running", canRetry: false)
        }
        s.extras = .init(state: .running, ownedSupervisor: true, rows: rows, revision: Self.instance)
        s.displayActivity = AssistantDisplayActivity([
            "schema": 1, "main_generation": Self.main, "revision": revision,
            "extras": rows.map { ["id": $0.profile, "generation": $0.generation, "state": "working"] }
        ] as Object)
        XCTAssertEqual(s.displayActivity(at: 10)?.revision, revision)
        return s
    }

    @MainActor @discardableResult
    func publish(_ model: AppModel, automatic: Bool = true, revision: Int, again: Bool = false) throws -> AssistantGridPublication {
        let owner = try XCTUnwrap(automatic ? model.reserveWindowDisplay() : model.beginAssistantGrid())
        let adoption = try XCTUnwrap(model.snapshot?.adoption)
        if !again {
            XCTAssertTrue(owner.bindDisplayOnly(adoptedExecutable: adoption.executable, expectedCDHash: Self.hash,
                                                installationID: Self.main, computer: "This Mac"))
        }
        let members = (0..<count).map { i in
            ["character": AssistantCharacter.allCases[i].rawValue, "generation": generation(i), "id": profile(i),
             "name_b64": Data(name(i).utf8).base64EncodedString()]
        }
        let line: Object = ["members": members, "ok": true, "responder_cdhash": Self.hash,
                            "revision": revision, "schema": 1]
        var bytes = try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes])
        bytes.append(10)
        let finish = try XCTUnwrap(owner.nextDisplayRead())
        XCTAssertTrue(finish(.init(executable: adoption.executable, processCDHash: Self.hash, profileID: "default",
                                   arguments: AssistantDisplayRoster.arguments, input: nil, status: 0, output: bytes),
                             .init(adoption: adoption, installationID: Self.main, installedCDHash: Self.hash)))
        return owner
    }

    func directory(reordered: Bool = false) -> String {
        var entries = (0..<count).map { i -> String in
            let key = i == 0 ? #","key":"\#(Self.key)""# : ""
            let state = i == 0 && !busy ? "free" : "working"
            return #"{"id":"\#(profile(i))","generation":"\#(generation(i))","character":"\#(AssistantCharacter.allCases[i].rawValue)","name":"\#(name(i))","state":"\#(state)"\#(key)}"#
        }
        if reordered { entries.swapAt(1, 2) }
        let create = count == 8 ? #""can_create":false,"reason":"full""# : #""can_create":true"#
        return #"{"v":1,"complete":true,"key":"\#(Self.key)","revision":41,"name":"Desk Mac",\#(create),"entries":[\#(entries.joined(separator: ","))]}"#
    }

    static func encode(_ text: String) -> String { Data(text.utf8).base64EncodedString() }

    func reply(_ request: Object, active: @Sendable () -> Bool) -> Object? {
        XCTAssertFalse(Thread.isMainThread)
        guard active(), let type = request["type"] as? String, let ref = request["ref"] as? String else { return nil }
        let call = calls.withLock { $0.append(type); return $0.count }
        XCTAssertFalse(ref.isEmpty)
        XCTAssertEqual(request["instance_id"] as? String, Self.instance)
        XCTAssertEqual(JSONValue.int(request["image"]), 3)
        XCTAssertEqual(request.count, type == Self.prepare ? 4 : 5)
        var response: Object = ["type": type + "_result", "ref": ref, "ok": true]
        switch type {
        case Self.prepare:
            response["directory"] = Self.encode(directory())
        case Self.read:
            XCTAssertEqual(request["query"] as? String, Self.encode(Self.query))
            response["result"] = Self.encode(Self.menu)
        case Self.hosts:
            XCTAssertEqual(request["query"] as? String, Self.encode(Self.listing))
            response["result"] = Self.encode(Self.listed)
        case Self.choose:
            guard let encoded = request["operation"] as? String, let bytes = Data(base64Encoded: encoded),
                  let op = JSONValue.object(bytes)?["op_id"] as? String, UUID(uuidString: op)?.uuidString == op
            else { XCTFail("Missing operation ID"); return nil }
            let prefix = #"{"v":2,"action":"pick","op_id":"\#(op)",\#(Self.scope)"#
            let expected = prefix + #","choice":{"basis":"\#(Self.basis)","selection":\#(Self.selection)}}"#
            XCTAssertEqual(encoded, Self.encode(expected))
            let status = busy ? "pending" : "applied"
            response["result"] = Self.encode(prefix + #","code":"\#(status)"}"#)
        default:
            XCTFail("Unexpected request")
            return nil
        }
        if call == pauseAt { pause?.pause(active) }
        return transform(call, response)
    }
}

@MainActor
private final class LocalPickerWindow {
    let model: AppModel
    let wire: LocalPickerWire
    let publication: AssistantGridPublication
    let clock = OSAllocatedUnfairLock(initialState: 10.0)
    var sent: [String] { wire.calls.withLock { $0 } }
    var view: MainWindowView {
        MainWindowView(face: model.face, lang: model.lang, question: model.question,
                       model: model, assistants: model.assistantGridInput)
    }

    init(_ wire: LocalPickerWire = LocalPickerWire(), automatic: Bool = true, revision: Int = 41, looking: Double = 10) throws {
        self.wire = wire
        AssistantLocalPicker.looks = (.milliseconds(10), looking)
        let model = AppModel(localCreationReply: { wire.reply($0, active: $1) },
                             now: { [clock] in clock.withLock { $0 } }, send: { _, _ in XCTFail("Unexpected starter request") })
        self.model = model
        model.background = .enabled
        model.onboarding.termsAccepted = Onboarding.termsVersion
        model.onboarding.warningAccepted = Onboarding.warningVersion
        model.onboarding.setupCompleted = true
        model.snapshot = try wire.snapshot()
        model.mainWindow(visible: true)
        publication = try wire.publish(model, automatic: automatic, revision: revision)
    }

    func start() throws -> AssistantLocalPicker {
        let click = try XCTUnwrap(view.tiles?.providerAction(at: 0))
        click()
        click()
        return try XCTUnwrap(model.localEntry?.picker)
    }

    func open() async throws -> AssistantPickerPanel.Presentation {
        let owner = try start()
        try await XCTUnwrap(owner.work).value
        try await XCTUnwrap(owner.initialRead).value
        XCTAssertTrue(view.localPickerPresented.wrappedValue)
        return try XCTUnwrap(owner.panel)
    }

    func edit(_ panel: AssistantPickerPanel.Presentation) throws -> AssistantPickerPanel.Editor {
        let editor = AssistantPickerPanel.Editor(panel)
        let first = try XCTUnwrap(editor.display)
        XCTAssertFalse(first.canApply)
        first.select(.provider("openrouter"))
        XCTAssertNil(first.apply())
        return editor
    }

    func ready(_ panel: AssistantPickerPanel.Presentation) async throws -> AssistantPickerPanel.Display {
        let editor = try edit(panel)
        let lookup = try XCTUnwrap(editor.display?.lookUp())
        XCTAssertNil(editor.display?.apply())
        await lookup.value
        let listing = try XCTUnwrap(editor.display)
        XCTAssertEqual(listing.menu.listing?.rows.first?.slug, "west")
        listing.select(.host(.company("west")))
        editor.display?.select(.effort("high"))
        let shown = try XCTUnwrap(editor.display)
        XCTAssertTrue(shown.canApply)
        return shown
    }
}

@MainActor
final class AssistantLocalPickerTests: XCTestCase {
    private typealias Wire = LocalPickerWire
    private typealias Window = LocalPickerWindow

    func testLocalPickerOnlyPrimaryAndExclusiveOffer() async throws {
        let w = try Window()
        let tiles = try XCTUnwrap(w.view.tiles)
        let click = try XCTUnwrap(tiles.providerAction(at: 0))
        let gear = try XCTUnwrap(tiles.localSettings[1])
        let create = try XCTUnwrap(tiles.createAction)
        XCTAssertNotNil(tiles.localSettings[0])
        XCTAssertNil(tiles.providerAction(at: 1))
        for row in tiles.input.snapshot.rows {
            XCTAssertFalse(tiles.input.snapshot.allows(.provider(row.id)))
            tiles.input.perform(.provider(row.id))
        }
        XCTAssertTrue(w.sent.isEmpty)
        let observer = w.model.objectWillChange.sink {
            click()
            create()
            gear()
        }
        let panel = try await w.open()
        observer.cancel()
        XCTAssertEqual(panel.title, "AI for " + w.wire.name(0))
        XCTAssertEqual(panel.computer, "Desk Mac")
        XCTAssertEqual(panel.request.binding.target.profileID, "default")
        XCTAssertEqual(panel.request.binding.target.generation, Wire.main)
        XCTAssertNotEqual(panel.request.binding.target.installationID, tiles.input.snapshot.installationID)
        XCTAssertEqual(panel.request.binding.computerKey, Wire.key)
        XCTAssertEqual(panel.request.binding.assistantKey, Wire.key)
        XCTAssertNil(w.view.tiles?.localProvider)
        XCTAssertNil(w.model.newAssistantMenuAction)
        XCTAssertNil(w.model.localEntry?.deletion)
        XCTAssertNil(w.model.localEntry?.preparation)
        XCTAssertTrue(w.model.assistantGridInput?.snapshot.publication === tiles.input.snapshot.publication)
        XCTAssertEqual(w.sent, [Wire.prepare, Wire.read])
        panel.dismiss()
        click()
        gear()
        create()
        XCTAssertNil(w.model.localEntry?.picker)
        XCTAssertNil(w.model.localEntry?.deletion)
        XCTAssertNil(w.model.localEntry?.preparation)
        XCTAssertNotNil(w.model.newAssistantMenuAction)

        let next = try XCTUnwrap(w.view.tiles)
        next.localSettings[1]?()
        next.localProvider?()
        XCTAssertNil(w.model.localEntry?.picker)
        let deletion = try XCTUnwrap(w.model.localEntry?.deletion)
        try await XCTUnwrap(deletion.work).value
        XCTAssertEqual(deletion.phase, .review)
        deletion.close()
        XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.prepare])
    }

    func testLocalPickerFullRosterApplyAndRefreshAfterReceipt() async throws {
        for busy in [false, true] {
            let w = try Window(Wire(count: 8, busy: busy) { call, result in
                guard call == 5 else { return result }
                var answer = result
                answer["result"] = Wire.encode(busy ? Wire.pending : Wire.menu.replacingOccurrences(
                    of: #""active":"openai""#, with: #""active":"openrouter""#))
                return answer
            })
            let panel = try await w.open()
            let stale = w.view.localPickerPresented
            let display = try await w.ready(panel)
            let apply = try XCTUnwrap(display.apply())
            XCTAssertNil(display.apply())
            XCTAssertNil(panel.refresh())
            await apply.value
            guard case .requiresRefresh(_, let outcome) = panel.session.choiceState else {
                return XCTFail("Missing receipt")
            }
            XCTAssertEqual(outcome, .receipt(busy ? .pending : .applied))
            XCTAssertEqual(panel.session.state.snapshot?.current?.provider, "openai")
            XCTAssertNil(panel.session.state.snapshot?.pending)
            XCTAssertTrue(try XCTUnwrap(panel.message).contains(busy ? "pending" : "Saved"))
            XCTAssertNil(display.apply())
            XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.hosts, Wire.choose])
            let refresh = try XCTUnwrap(panel.refresh())
            let next = try XCTUnwrap(w.model.localEntry?.picker?.panel)
            XCTAssertFalse(next.request === panel.request)
            XCTAssertFalse(stale.wrappedValue)
            stale.wrappedValue = false
            panel.dismiss()
            XCTAssertNil(panel.refresh())
            await refresh.value
            XCTAssertTrue(w.view.localPickerPresented.wrappedValue)
            XCTAssertTrue(next.current)
            XCTAssertEqual(next.session.state.snapshot?.current?.provider, busy ? "openai" : "openrouter")
            XCTAssertEqual(next.session.state.snapshot?.pending?.host, busy ? .company("west") : nil)
            let editor = AssistantPickerPanel.Editor(next)
            XCTAssertEqual(editor.display?.menu.canEdit, !busy)
            if busy {
                XCTAssertNil(editor.display?.lookUp())
                XCTAssertNil(editor.display?.apply())
            }
            XCTAssertNil(display.apply())
            XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.hosts, Wire.choose, Wire.read])
            next.dismiss()
        }
    }

    func testLocalPickerRejectsStaleAndIncompleteDirectoryWithoutFallback() async throws {
        let changes = [
            (#""complete":true"#, #""complete":false"#), (#""revision":41"#, #""revision":40"#),
            (#""revision":41"#, #""revision":41,"revision":41"#),
            ("Cafe\u{301}", "Café"), ("Desk 2", "Renamed"), ("extra-1", "extra-5"),
            ("000000000001", "000000000005"), ("000000000000", "000000000006"),
            ("ginger", "verdi"), (#""state":"free","key":"b"#, #""state":"free","key":"e"#)
        ]
        for (old, new) in changes {
            let directory = Wire(count: 3).directory().replacingOccurrences(of: old, with: new, options: .literal)
            let w = try Window(Wire(count: 3) { _, reply in
                var answer = reply
                answer["directory"] = Wire.encode(directory)
                return answer
            })
            let owner = try w.start()
            try await XCTUnwrap(owner.work).value
            XCTAssertNil(w.model.localEntry?.picker, old)
            XCTAssertNil(w.model.routeSession)
            XCTAssertEqual(w.model.question?.title, "The AI settings can't be read right now.")
            XCTAssertEqual(w.sent, [Wire.prepare])
        }
        for directory in [nil, Wire().directory(), Wire(count: 3).directory(reordered: true)] {
            let w = try Window(Wire(count: 3) { _, reply in
                guard let directory else { return nil }
                var answer = reply
                answer["directory"] = Wire.encode(directory)
                return answer
            })
            w.model.lang = .it
            let owner = try w.start()
            try await XCTUnwrap(owner.work).value
            XCTAssertEqual(w.model.question?.title, "Al momento non è possibile leggere le impostazioni dell'AI.")
            XCTAssertNil(owner.panel)
            XCTAssertEqual(w.sent, [Wire.prepare])
        }
    }

    func testLocalPickerWithTheAnswersOfANewerCLI() async throws {
        let w = try Window(Wire { _, reply in
            var answer = reply
            answer["served_by"] = ["name": "newer"]
            guard let text = answer["result"] as? String, let bytes = Data(base64Encoded: text) else { return answer }
            let inner = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: #""target":{"#, with: #""target":{"slot":3,"#)
            answer["result"] = Wire.encode(String(inner.dropLast()) + #","note":{"it":["Fatto: già pronto"]}}"#)
            return answer
        })
        let panel = try await w.open()
        let shown = try await w.ready(panel)
        try await XCTUnwrap(shown.apply()).value
        guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else { return XCTFail("Not confirmed") }
        XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.hosts, Wire.choose])
    }

    func testLocalPickerRejectsBadRepliesAtEveryStep() async throws {
        for call in 2...4 {
            for fault in ["ref", "type", "ok", "base64", "size", "scope", "lost"] {
                let w = try Window(Wire { n, reply in
                    guard n == call else { return reply }
                    var result = reply
                    switch fault {
                    case "ref", "type": result[fault] = "wrong"
                    case "ok": result["ok"] = 1
                    case "base64": result["result"] = "e31="
                    case "size": result["result"] = Data(repeating: 65, count: call == 4 ? 4097 : 20_001).base64EncodedString()
                    case "scope":
                        guard let text = result["result"] as? String, let bytes = Data(base64Encoded: text) else { return nil }
                        result["result"] = Wire.encode(String(decoding: bytes, as: UTF8.self)
                            .replacingOccurrences(of: Wire.main, with: "00000000-0000-4000-8000-000000000009"))
                    default: return nil
                    }
                    return result
                })
                let panel = try await w.open()
                if call == 2 {
                    guard case .failed = panel.session.state else { return XCTFail(fault) }
                    XCTAssertNil(AssistantPickerPanel.Editor(panel).display)
                } else if call == 3 {
                    let editor = try w.edit(panel)
                    try await XCTUnwrap(editor.display?.lookUp()).value
                    guard case .failed = panel.session.hostState else { return XCTFail(fault) }
                    XCTAssertNil(editor.display?.apply())
                } else {
                    let shown = try await w.ready(panel)
                    try await XCTUnwrap(shown.apply()).value
                    // The AI page is read again, and there is no trace of the choice.
                    guard case .requiresRefresh(_, .notChanged) = panel.session.choiceState else { return XCTFail(fault) }
                    XCTAssertTrue(try XCTUnwrap(panel.message).contains("wasn't changed"))
                    XCTAssertNil(shown.apply())
                    try await XCTUnwrap(panel.refresh()).value
                    XCTAssertNil(shown.apply())
                    XCTAssertEqual(w.sent.last, Wire.read)
                }
                XCTAssertNil(w.model.routeSession)
                XCTAssertEqual(w.sent.filter { $0 == Wire.choose }.count, call == 4 ? 1 : 0)
                XCTAssertEqual(w.sent.count, call == 4 ? 6 : call)
                w.model.localEntry?.picker?.close()
            }
        }
    }

    func testLocalPickerReentrantRefreshDismissAndApply() async throws {
        let w = try Window()
        let first = try await w.open()
        var nested = 0
        let observation = first.session.objectWillChange.sink {
            nested += 1
            if nested == 1 { XCTAssertNil(first.refresh()) }
        }
        let refresh = try XCTUnwrap(first.refresh())
        observation.cancel()
        XCTAssertGreaterThan(nested, 0)
        await refresh.value
        let next = try XCTUnwrap(w.model.localEntry?.picker?.panel)
        let display = try await w.ready(next)
        var closed = false
        let cancellation = next.session.objectWillChange.sink {
            guard !closed else { return }
            closed = true
            XCTAssertNil(display.apply())
            next.dismiss()
        }
        try await XCTUnwrap(display.apply()).value
        cancellation.cancel()
        XCTAssertTrue(closed)
        XCTAssertNil(w.model.localEntry?.picker)
        XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.read, Wire.hosts])
    }

    func testLocalPickerTransportRejectsExtraScopeAndNoncanonicalBytes() async throws {
        typealias Host = AssistantCreationHost
        let wire = Wire()
        let primary = try XCTUnwrap(Host.Primary(try wire.snapshot(), now: 10))
        let host = Host(primary, testing: { request, active in
            guard var reply = wire.reply(request, active: active) else { return nil }
            // Same decoded bytes as e30= on permissive decoders.
            reply["result"] = "e31="
            return reply
        })
        let prefix = #"{"v":2,"action":"pick","op_id":"00000000-0000-4000-8000-000000000022",\#(Wire.scope)"#
        let operation = prefix + #","choice":{"basis":"\#(Wire.basis)","selection":\#(Wire.selection)}}"#
        let requests: [(Host.Picker, String, Int)] = [
            (.read, Wire.query, 1024), (.hosts, Wire.listing, 2048), (.choose, operation, 4096)
        ]
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                for (verb, text, limit) in requests {
                    let invalid = [
                        text.replacingOccurrences(of: "default", with: "extra-1"),
                        text.replacingOccurrences(of: Wire.main, with: wire.generation(1)),
                        text.replacingOccurrences(of: Wire.key, with: Wire.basis),
                        text.replacingOccurrences(of: #""target":{"#, with: #""target":{"scope":"other","#),
                        String(text.dropLast()) + #","profile":"default"}"#,
                        String(text.dropLast()) + #","v":2}"#,
                        String(repeating: "a", count: limit + 1)
                    ]
                    for bad in invalid {
                        XCTAssertNil(host.picker(verb, input: Data(bad.utf8), computer: Wire.key,
                                                 active: { true }, lostOwner: { XCTFail() }))
                    }
                    XCTAssertNil(host.picker(verb, input: Data(text.utf8), computer: Wire.key,
                                             active: { false }, lostOwner: { XCTFail() }))
                    XCTAssertNil(host.picker(verb, input: Data(text.utf8), computer: Wire.key,
                                             active: { true }, lostOwner: { XCTFail() }))
                }
                done.resume()
            }
        }
        XCTAssertEqual(wire.calls.withLock { $0 }, [Wire.read, Wire.hosts, Wire.choose])
    }

    func testLocalPickerChoicesAndEveryChangeHaveTimeToFinish() async throws {
        typealias Host = AssistantCreationHost
        for type in [Wire.prepare, Wire.read, "assistant_create_prepare"] { XCTAssertEqual(Host.limit(type), 15, type) }
        for type in [Wire.hosts, Wire.choose, "assistant_create_hosts", "assistant_create", "assistant_edit", "assistant_delete"] {
            XCTAssertEqual(Host.limit(type), 45, type)
        }
        let wire = Wire()
        let primary = try XCTUnwrap(Host.Primary(try wire.snapshot(), now: 10))
        let host = Host(primary, testing: { wire.reply($0, active: $1) })
        let operation = #"{"v":2,"action":"pick","op_id":"00000000-0000-4000-8000-000000000022",\#(Wire.scope)"# +
            #","choice":{"basis":"\#(Wire.basis)","selection":\#(Wire.selection)}}"#
        let left = OSAllocatedUnfairLock(initialState: 0.0)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                XCTAssertNotNil(host.picker(.choose, input: Data(operation.utf8), computer: Wire.key, active: { true },
                                            lostOwner: { XCTFail() }, didWrite: { end in
                    let now = DispatchTime.now().uptimeNanoseconds
                    left.withLock { $0 = (Double(end.uptimeNanoseconds) - Double(now)) / 1_000_000_000 }
                }))
                done.resume()
            }
        }
        XCTAssertEqual(left.withLock { $0 }, 45, accuracy: 5)
    }

    func testLocalPickerOwnerPollingAndAuthorityLossCannotRevive() async throws {
        let losses: [(Window) throws -> Void] = [
            { $0.model.snapshot?.owner?.pid = 99 },
            { $0.model.snapshot?.owner?.startTime = 52 },
            { $0.model.snapshot?.owner?.image = 6 },
            { $0.model.snapshot?.owner?.instanceID = String(repeating: "d", count: 32) },
            { $0.model.snapshot?.adoption?.dataRoot = "/synthetic/replaced" },
            { $0.model.snapshot?.adoption?.executable = "/synthetic/new" },
            { $0.model.question = Questions.noAnswer($0.model.l) },
            { $0.model.routeSession = RouteSession(target: nil, attempt: 0, read: 0, changes: 0) },
            { $0.model.mainWindow(visible: false) }
        ]
        for lose in losses {
            let w = try Window()
            let panel = try await w.open()
            for tick in 10...13 {
                w.clock.withLock { $0 = Double(tick) }
                w.model.snapshot?.ownerObservedAt = Double(tick)
                w.model.becameActive()
                XCTAssertTrue(panel.current)
            }
            let display = try await w.ready(panel)
            let original = w.model.snapshot
            try lose(w)
            w.model.snapshot = original
            XCTAssertNil(w.model.localEntry?.picker)
            XCTAssertFalse(panel.current)
            XCTAssertNil(display.apply())
            XCTAssertNil(panel.refresh())
            XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.hosts])
        }
    }

    func testLocalPickerLateResultsAfterCancellationAndReplacement() async throws {
        for call in 1...4 {
            let gate = PickerGate()
            let w = try Window(Wire(pause: gate, at: call))
            let owner = try w.start()
            let preparation = try XCTUnwrap(owner.work)
            let work: Task<Void, Never>
            if call == 1 {
                work = preparation
            } else {
                await preparation.value
                let read = try XCTUnwrap(owner.initialRead)
                if call == 2 {
                    work = read
                } else {
                    await read.value
                    let panel = try XCTUnwrap(owner.panel)
                    if call == 3 {
                        let editor = try w.edit(panel)
                        work = try XCTUnwrap(editor.display?.lookUp())
                    } else {
                        let shown = try await w.ready(panel)
                        work = try XCTUnwrap(shown.apply())
                    }
                }
            }
            try await gate.wait()
            let stale = w.view.localPickerPresented
            if call == 1 {
                work.cancel()
                gate.resume.signal()
                await work.value
                XCTAssertNil(w.model.localEntry?.picker)
            } else {
                if call == 4 {
                    let first = w.model.snapshot
                    w.model.snapshot?.owner?.image = 7
                    w.model.snapshot = first
                    // The page is gone with a choice on its way.
                    XCTAssertEqual(w.model.question, Questions.unproven(w.model.l))
                    w.model.question = nil
                } else {
                    stale.wrappedValue = false
                }
                XCTAssertNil(w.model.localEntry?.picker)
            }
            let next = try await w.open()
            stale.wrappedValue = false
            if call != 1 {
                gate.resume.signal()
                await work.value
            }
            XCTAssertEqual(gate.stillActive.withLock { $0 }, false)
            XCTAssertTrue(w.model.localEntry?.picker?.panel?.request === next.request)
            XCTAssertNil(owner.panel)
            XCTAssertTrue(next.current)
            XCTAssertNil(w.model.question)
            XCTAssertEqual(w.sent.count, call + 2)
            next.dismiss()
        }
    }

    func testLocalPickerCancellationOfChoiceAndHostAttemptReplacement() async throws {
        let listing = PickerGate()
        let w = try Window(Wire(pause: listing, at: 3))
        let panel = try await w.open()
        let editor = try w.edit(panel)
        let first = try XCTUnwrap(editor.display?.lookUp())
        try await listing.wait()
        editor.display?.select(.provider("openai"))
        editor.display?.select(.provider("openrouter"))
        let second = try XCTUnwrap(editor.display?.lookUp())
        await second.value
        listing.resume.signal()
        await first.value
        XCTAssertEqual(listing.stillActive.withLock { $0 }, false)
        XCTAssertEqual(editor.display?.menu.listing?.rows.first?.slug, "west")
        XCTAssertTrue(panel.current)
        panel.dismiss()

        let gate = PickerGate()
        let other = try Window(Wire(pause: gate, at: 4))
        let current = try await other.open()
        let shown = try await other.ready(current)
        let send = try XCTUnwrap(shown.apply())
        try await gate.wait()
        send.cancel()
        gate.resume.signal()
        await send.value
        XCTAssertEqual(gate.stillActive.withLock { $0 }, false)
        XCTAssertNil(other.model.localEntry?.picker)
        XCTAssertNil(shown.apply())
        XCTAssertEqual(other.sent, [Wire.prepare, Wire.read, Wire.hosts, Wire.choose])
    }

    func testLocalPickerOwnerLossDuringRead() async throws {
        let gate = PickerGate()
        var window: Window? = try Window(Wire(pause: gate, at: 2))
        weak var model = window?.model
        let picker = try XCTUnwrap(window?.start())
        try await XCTUnwrap(picker.work).value
        let read = try XCTUnwrap(picker.initialRead)
        let panel = try XCTUnwrap(picker.panel)
        try await gate.wait()
        window = nil
        XCTAssertNil(model)
        gate.resume.signal()
        await read.value
        XCTAssertFalse(panel.current)
        XCTAssertEqual(gate.stillActive.withLock { $0 }, false)
    }

    func testLocalPickerOldControlsAndUnchangedManualSoloBehavior() async throws {
        let w = try Window()
        let stale = try XCTUnwrap(w.view.tiles?.localProvider)
        let old = w.model.snapshot
        w.model.snapshot = try w.wire.snapshot(revision: 42)
        XCTAssertNil(w.view.tiles?.localProvider)
        w.model.snapshot = old
        XCTAssertNotNil(w.view.tiles?.localProvider)
        stale()
        XCTAssertNil(w.model.localEntry?.picker)
        let late = try XCTUnwrap(w.view.tiles?.localProvider)
        w.publication.revoke()
        _ = try w.wire.publish(w.model, automatic: true, revision: 41)
        late()
        XCTAssertNil(w.model.localEntry?.picker)
        w.model.mainWindow(visible: false)
        XCTAssertNil(w.view.tiles)
        XCTAssertTrue(w.sent.isEmpty)

        let behind = try Window(revision: 40)
        XCTAssertNil(behind.view.tiles?.localProvider)
        let manual = try Window(automatic: false)
        XCTAssertNil(manual.view.tiles?.localProvider)
        let rows = try XCTUnwrap(manual.view.grid?.snapshot.rows).map {
            AssistantGridSnapshot.Row(id: $0.id, name: $0.name, character: $0.character, provider: "Manual",
                                      state: .off, canChooseProvider: true, canOpenSettings: false, canRetry: false)
        }
        let grid = try XCTUnwrap(AssistantGridSnapshot(computer: "Desk", rows: rows, canCreate: false, canManagePhones: false))
        let custom = MainWindowView(face: manual.model.face, lang: .en, model: manual.model,
                                    assistants: .init(snapshot: grid) { _ in XCTFail() })
        XCTAssertNil(custom.tiles?.localProvider)
        XCTAssertTrue(grid.allows(.provider(rows[1].id)))
        let solo = try XCTUnwrap(AssistantGridSnapshot(computer: "Desk", rows: [rows[0]],
                                                      canCreate: false, canManagePhones: false))
        var actions: [Action] = []
        let view = MainWindowView(face: manual.model.face, lang: .en, model: manual.model,
                                  assistants: .init(snapshot: solo) { _ in XCTFail() }, perform: { actions.append($0) })
        XCTAssertNil(view.tiles)
        view.providerPressed()
        XCTAssertEqual(actions, [view.face.providerAction])
        XCTAssertTrue(manual.sent.isEmpty)
    }

    /// The list was read again while the page was open, with the same or a higher number, or is not shown just now.
    /// Nothing about the assistant itself is different, so the choice goes out as usual.
    func testLocalPickerGoesOnWhenTheListIsReadAgain() async throws {
        for change in ["same", "higher", "withdrawn"] {
            let w = try Window(Wire(count: 3))
            let panel = try await w.open()
            let shown = try await w.ready(panel)
            let old = try XCTUnwrap(w.model.assistantGridInput).snapshot.publication
            if change == "withdrawn" {
                w.publication.revoke()
                XCTAssertNil(w.model.assistantGridInput)
            } else {
                let revision = change == "same" ? 41 : 42
                w.model.snapshot = try w.wire.snapshot(revision: revision)
                try w.wire.publish(w.model, revision: revision, again: true)
                XCTAssertFalse(try XCTUnwrap(w.model.assistantGridInput).snapshot.publication === old)
            }
            w.model.localEntry?.revalidate()
            XCTAssertTrue(panel.current, change)
            XCTAssertTrue(w.view.localPickerPresented.wrappedValue, change)
            try await XCTUnwrap(shown.apply(), change).value
            guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else { return XCTFail(change) }
            XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.hosts, Wire.choose])
            panel.dismiss()
            XCTAssertNil(w.model.localEntry?.picker)
            XCTAssertNil(w.model.question)
        }
    }

    func testLocalPickerGoesOnDuringAnUpdateCheck() async throws {
        let w = try Window()
        let panel = try await w.open()
        w.model.checkForUpdates()
        XCTAssertTrue(w.model.updateChecking)
        XCTAssertTrue(panel.current)
        panel.dismiss()
        XCTAssertTrue(w.model.updateChecking)
        let again = try await w.open()
        for _ in 0..<3000 where w.model.updateChecking { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(w.model.updateChecking)
        XCTAssertTrue(again.current)
        let shown = try await w.ready(again)
        try await XCTUnwrap(shown.apply()).value
        guard case .requiresRefresh(_, .receipt(.applied)) = again.session.choiceState else { return XCTFail("No receipt") }
        again.dismiss()
    }

    private func receiptSample(_ w: Window, pass: Int, time: Double, revision: Int? = 41) throws -> Snapshot {
        var s = try w.wire.snapshot(revision: revision ?? 41)
        s.pass = pass
        s.begun = pass
        s.ownerObservedAt = time
        if revision == nil { s.displayActivity = nil }
        return s
    }

    // Exercise the pass-bound ordinary publication as well as the managed
    // samples above. One extra is running and the other is disabled.
    private func ordinaryReceiptSample(_ w: Window, pass: Int, missing: Bool = false) throws -> Snapshot {
        let time = Double(pass + 8)
        var s = try receiptSample(w, pass: pass, time: time)
        s.owner?.version = "1.0"
        s.owner?.updates?.managed = false
        s.owner?.updates?.hostReportAt = nil
        let rows = [
            try XCTUnwrap(s.extras?.rows.first),
            Snapshot.Extras.Row(profile: w.wire.profile(2), generation: w.wire.generation(2),
                                enabled: false, state: "disabled", canRetry: false)
        ]
        s.extras = .init(state: .running, ownedSupervisor: true, rows: rows, revision: Wire.instance)
        s.displayActivity = nil
        if missing { return s }
        let activity: Wire.Object = [
            "schema": 1, "main_generation": Wire.main, "revision": 41,
            "extras": rows.map { ["id": $0.profile, "generation": $0.generation, "state": $0.enabled ? "working" : "off"] }
        ]
        let ordinary: Wire.Object = [
            "starter": "starter", "pass": pass, "observedAt": time, "version": "1.0", "pid": 88,
            "start": 50, "instance": Wire.instance, "image": 3, "generation": 4, "counter": 4,
            "executable": "/synthetic/bin/engine", "root": "/synthetic/data", "permissions": "full",
            "main": Wire.main, "revision": 41, "runnerRevision": Wire.instance
        ]
        let bytes = try JSONSerialization.data(withJSONObject: activity)
        let envelope = try JSONSerialization.data(withJSONObject: [
            "activity": bytes.base64EncodedString(), "ordinary": ordinary
        ] as Wire.Object)
        s.displayActivity = try JSONDecoder().decode(AssistantDisplayActivity.self, from: envelope)
        XCTAssertEqual(s.displayActivity(at: time)?.revision, 41)
        return s
    }

    // What a pass looks like that could not check everything just now.
    private func incomplete(_ w: Window, pass: Int, _ kind: Int) throws -> Snapshot {
        var s = try ordinaryReceiptSample(w, pass: pass, missing: true)
        if kind == 0 { return s }
        s.extras = .init(state: .checking, ownedSupervisor: true, rows: try XCTUnwrap(s.extras?.rows), revision: nil)
        switch kind {
        case 1: s.owner?.updates?.generation = nil
        case 2: s.owner?.runner = RunnerFacts(api: 1, mainGeneration: Wire.main, hasExtras: nil)
        default:
            s.owner = nil
            s.ownerObservedAt = nil
            s.ownerIsOwnChild = false
            s.ownerParentedHere = nil
            s.view = "not_known"
        }
        return s
    }

    private func ordinaryWindow(pause: PickerGate? = nil, at call: Int = 0) throws -> Window {
        let directory = Wire(count: 3).directory().replacingOccurrences(
            of: #""Desk 2","state":"working""#, with: #""Desk 2","state":"off""#)
        let w = try Window(Wire(count: 3, pause: pause, at: call) { call, result in
            guard call == 1 else { return result }
            var answer = result
            answer["directory"] = Wire.encode(directory)
            return answer
        })
        w.model.take(try ordinaryReceiptSample(w, pass: 1))
        return w
    }

    func testLocalPickerStaysThroughIncompletePassesAtEveryStep() async throws {
        for call in 1...4 {
            let gate = PickerGate()
            let w = try ordinaryWindow(pause: gate, at: call)
            let grid = try XCTUnwrap(w.model.assistantGridInput).snapshot
            let owner = try w.start()
            var editor: AssistantPickerPanel.Editor?
            var work = try XCTUnwrap(owner.work)
            if call > 1 {
                await work.value
                work = try XCTUnwrap(owner.initialRead)
            }
            if call > 2 {
                await work.value
                let panel = try XCTUnwrap(owner.panel)
                if call == 3 {
                    editor = try w.edit(panel)
                    work = try XCTUnwrap(editor?.display?.lookUp())
                } else {
                    let shown = try await w.ready(panel)
                    work = try XCTUnwrap(shown.apply())
                    XCTAssertNil(shown.apply())
                }
            }
            try await gate.wait()
            // Eight seconds without one full answer, more than three times the age limit.
            for tick in 0..<8 {
                w.clock.withLock { $0 = Double(10 + tick) }
                w.model.take(try incomplete(w, pass: tick + 2, tick % 4))
                w.model.localEntry?.revalidate()
                XCTAssertTrue(w.model.localEntry?.picker === owner, "request \(call), pass \(tick)")
                XCTAssertTrue(w.model.assistantGridInput?.snapshot.publication === grid.publication)
                XCTAssertNil(w.view.tiles?.localProvider)
                XCTAssertNil(w.model.newAssistantMenuAction)
            }
            w.clock.withLock { $0 = 18 }
            w.model.take(try ordinaryReceiptSample(w, pass: 10))
            gate.resume.signal()
            await work.value
            XCTAssertEqual(gate.stillActive.withLock { $0 }, true)
            if call == 1 { try await XCTUnwrap(owner.initialRead).value }
            let panel = try XCTUnwrap(owner.panel)
            XCTAssertTrue(panel.current)
            XCTAssertNotNil(panel.session.state.snapshot)
            if call == 3 { XCTAssertEqual(editor?.display?.menu.listing?.rows.first?.slug, "west") }
            if call == 4 {
                guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else { return XCTFail("No receipt") }
                XCTAssertTrue(panel.canRefresh)
            }
            XCTAssertEqual(w.sent, Array([Wire.prepare, Wire.read, Wire.hosts, Wire.choose].prefix(max(call, 2))))
            panel.dismiss()
        }
    }

    func testLocalPickerChoiceWaitsForAFreshReadingAndIsSentOnce() async throws {
        for returns in [true, false] {
            let w = try ordinaryWindow()
            let panel = try await w.open()
            let shown = try await w.ready(panel)
            w.clock.withLock { $0 = 17 }
            w.model.take(try incomplete(w, pass: 9, 3))
            XCTAssertTrue(panel.current)
            let work = try XCTUnwrap(shown.apply())
            try await Task.sleep(for: .milliseconds(300))
            guard case .submitting = panel.session.choiceState else { return XCTFail("Not waiting") }
            XCTAssertNil(shown.apply())
            XCTAssertNil(panel.refresh())
            XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.hosts])
            if returns {
                w.clock.withLock { $0 = 18 }
                w.model.take(try ordinaryReceiptSample(w, pass: 10))
            } else {
                w.model.mainWindow(visible: false)
            }
            await work.value
            if returns {
                guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else { return XCTFail("No receipt") }
                panel.dismiss()
            }
            XCTAssertNil(w.model.localEntry?.picker)
            XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.hosts] + (returns ? [Wire.choose] : []))
        }
    }

    func testLocalPickerChoiceWithoutAFreshReadingIsNotSentAndCanBeAppliedAgain() async throws {
        let w = try ordinaryWindow()
        let panel = try await w.open()
        let shown = try await w.ready(panel)
        w.clock.withLock { $0 = 17 }
        w.model.take(try incomplete(w, pass: 9, 3))
        // Eight seconds pass without a fresh reading.
        try await XCTUnwrap(shown.apply()).value
        XCTAssertEqual(panel.session.choiceState, .idle)
        XCTAssertEqual(panel.message, panel.l.notAnswering)
        XCTAssertTrue(panel.current)
        XCTAssertNil(w.model.question)
        XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.hosts])
        w.clock.withLock { $0 = 18 }
        w.model.take(try ordinaryReceiptSample(w, pass: 10))
        try await XCTUnwrap(shown.editor.display?.apply()).value
        guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else { return XCTFail("No receipt") }
        XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.hosts, Wire.choose])
        panel.dismiss()
    }

    func testLocalPickerNamesWhyNothingWasDoneAndGoesOn() async throws {
        for code in ["busy", "phone_reset"] {
            for step in 2...4 {
                let w = try Window(Wire { call, result in
                    guard call == step else { return result }
                    var answer = result
                    answer["ok"] = false
                    answer["error"] = code
                    answer["result"] = nil
                    return answer
                })
                var panel = try await w.open()
                let text = code == "busy" ? panel.l.computerBusy : panel.l.phoneReset
                if step == 2 {
                    XCTAssertEqual(panel.message, text)
                    try await XCTUnwrap(panel.refresh()).value
                    panel = try XCTUnwrap(w.model.localEntry?.picker?.panel)
                }
                if step == 3 {
                    let editor = try w.edit(panel)
                    try await XCTUnwrap(editor.display?.lookUp()).value
                    let display = try XCTUnwrap(editor.display)
                    XCTAssertEqual(AssistantPickerPanel.Fields(display: display, l: panel.l).hostMessage, text)
                    try await XCTUnwrap(display.lookUp()).value
                    XCTAssertEqual(editor.display?.menu.listing?.rows.first?.slug, "west")
                } else {
                    let shown = try await w.ready(panel)
                    try await XCTUnwrap(shown.apply()).value
                    if step == 4 {
                        XCTAssertEqual(panel.session.choiceState, .idle)
                        XCTAssertEqual(panel.message, text)
                        try await XCTUnwrap(shown.editor.display?.apply()).value
                    }
                    guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else {
                        return XCTFail("No receipt")
                    }
                }
                XCTAssertNil(w.model.question)
                panel.dismiss()
            }
        }
    }

    func testLocalPickerReceiptMissingCannotHideContraryObservations() async throws {
        let changes: [(inout Snapshot) -> Void] = [
            { $0.starter = "replacement" },
            { $0.owner?.pid = 99 }, { $0.owner?.image = 7 }, { $0.owner?.startTime = 51 },
            { $0.owner?.instanceID = String(repeating: "d", count: 32) },
            { $0.owner?.admissionOpen = false }, { $0.ownerParentedHere = false }, { $0.leaseHeld = false },
            { $0.adoption?.dataRoot = "/other" }, { $0.owner?.updates?.activeUnreadable = true },
            { $0.owner?.runner = RunnerFacts(api: 1, mainGeneration: Wire.basis, hasExtras: nil) },
            { $0.extras = nil }
        ]
        // Says nothing against the first assistant. Its page stays and shows the answer.
        let harmless: [(inout Snapshot) -> Void] = [
            { $0.owner?.updates?.generation = 5 }, { $0.owner?.supervisor = false }, { $0.owner?.registry = false }
        ]
        for fault in 0..<(changes.count + 5 + harmless.count) {
            let stays = fault >= changes.count
            let gate = PickerGate()
            let w = try Window(Wire(count: 3, pause: gate, at: 4))
            let panel = try await w.open()
            let shown = try await w.ready(panel)
            let missing = try receiptSample(w, pass: 2, time: 10, revision: nil)
            var next = try receiptSample(w, pass: 3, time: 11, revision: nil)
            let restored = try receiptSample(w, pass: 4, time: 11)
            var rows = try XCTUnwrap(next.extras?.rows)
            switch fault - changes.count {
            case 0:
                next.extras = .init(state: .running, ownedSupervisor: true, rows: rows.reversed(), revision: Wire.instance)
            case 1:
                rows[1] = .init(profile: rows[1].profile, generation: w.wire.generation(5),
                                enabled: true, state: "running", canRetry: false)
                next.extras = .init(state: .running, ownedSupervisor: true, rows: rows, revision: Wire.instance)
            case 2:
                next = try receiptSample(w, pass: 3, time: 11, revision: 42)
            case 3, 4:
                let invalid = fault == changes.count + 3
                if !invalid { rows.reverse() }
                next.displayActivity = try XCTUnwrap(AssistantDisplayActivity([
                    "schema": 1, "main_generation": Wire.main, "revision": 41,
                    "extras": rows.map { ["id": $0.profile, "generation": $0.generation,
                                          "state": invalid ? "off" : "working"] }
                ] as Wire.Object))
                XCTAssertNotNil(next.displayActivity)
                XCTAssertEqual(next.displayActivity(at: 11) == nil, invalid)
            default:
                (stays ? harmless[fault - changes.count - 5] : changes[fault])(&next)
            }
            let work = try XCTUnwrap(shown.apply())
            try await gate.wait()
            w.model.take(missing)
            XCTAssertTrue(panel.current)
            w.clock.withLock { $0 = 11 }
            w.model.take(next)
            XCTAssertEqual(w.model.localEntry?.picker != nil, stays, "fault \(fault)")
            w.model.take(restored)
            gate.resume.signal()
            await work.value
            XCTAssertEqual(gate.stillActive.withLock { $0 }, stays, "fault \(fault)")
            XCTAssertEqual(panel.current, stays, "fault \(fault)")
            if stays {
                guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else { return XCTFail("fault \(fault)") }
                XCTAssertNil(w.model.question, "fault \(fault)")
            }
            XCTAssertNil(shown.apply())
            XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.hosts, Wire.choose])
        }
    }

    func testLocalPickerLossWhileAChoiceIsOnItsWayClosesIt() async throws {
        for loss in ["revision", "instance", "image", "order", "dismiss", "cancel", "revoke", "window", "question"] {
            // The list alone is no loss. The page stays and shows the answer.
            let stays = ["revision", "order", "revoke"].contains(loss)
            let gate = PickerGate()
            let w = try Window(Wire(count: 3, pause: gate, at: 4))
            let panel = try await w.open()
            let shown = try await w.ready(panel)
            let work = try XCTUnwrap(shown.apply())
            try await gate.wait()
            // An incomplete pass keeps the panel. It hides nothing that comes after it.
            w.model.take(try receiptSample(w, pass: 2, time: 10, revision: nil))
            XCTAssertTrue(panel.current, loss)
            var next = try receiptSample(w, pass: 3, time: 10, revision: loss == "revision" ? 42 : 41)
            switch loss {
            case "instance": next.owner?.instanceID = String(repeating: "d", count: 32)
            case "image": next.owner?.image = 7
            case "order":
                let rows = try XCTUnwrap(next.extras?.rows)
                next.displayActivity = try XCTUnwrap(AssistantDisplayActivity([
                    "schema": 1, "main_generation": Wire.main, "revision": 41,
                    "extras": rows.reversed().map { ["id": $0.profile, "generation": $0.generation, "state": "working"] }
                ] as Wire.Object))
                XCTAssertNotNil(next.displayActivity(at: 10))
            default: break
            }
            switch loss {
            case "dismiss": panel.dismiss()
            case "cancel": work.cancel()
            case "revoke": w.publication.revoke()
            case "window": w.model.mainWindow(visible: false)
            case "question": w.model.question = Questions.noAnswer(w.model.l)
            default: w.model.take(next)
            }
            gate.resume.signal()
            await work.value
            XCTAssertEqual(gate.stillActive.withLock { $0 }, stays, loss)
            if stays {
                XCTAssertTrue(panel.current, loss)
                guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else { return XCTFail(loss) }
                XCTAssertNil(w.model.question, loss)
                XCTAssertNil(shown.apply(), loss)
                XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.hosts, Wire.choose], loss)
                panel.dismiss()
                continue
            }
            XCTAssertNil(w.model.localEntry?.picker, loss)
            // Only the person's own closing, or another question, leaves out what is not known.
            XCTAssertEqual(w.model.question == Questions.unproven(w.model.l),
                           !["dismiss", "cancel", "question"].contains(loss), loss)
            w.model.take(try receiptSample(w, pass: 4, time: 10))
            XCTAssertFalse(panel.current)
            XCTAssertNil(shown.apply())
            XCTAssertNil(panel.refresh())
            XCTAssertEqual(w.sent, [Wire.prepare, Wire.read, Wire.hosts, Wire.choose])
        }
    }

    func testLocalPickerReceiptMissingReplyAndInvalidCorrelationNeverResend() async throws {
        for (fault, answers) in ["lost", "ref", "op_id", "target", "code"].flatMap({ [($0, true), ($0, false)] }) {
            let gate = PickerGate()
            let w = try Window(Wire(pause: gate, at: 4) { call, result in
                guard call == 4 else { return call < 4 || answers ? result : nil }
                var answer = result
                if fault == "lost" { return nil }
                if fault == "ref" {
                    answer["ref"] = "wrong"
                } else {
                    guard let text = result["result"] as? String, let data = Data(base64Encoded: text) else { return nil }
                    let original = String(decoding: data, as: UTF8.self)
                    let field = fault == "op_id" ? #""op_id":""# : fault == "target" ? Wire.main : "applied"
                    answer["result"] = Wire.encode(original.replacingOccurrences(of: field, with: field + "x"))
                }
                return answer
            }, looking: answers ? 10 : 0.3)
            let panel = try await w.open()
            let shown = try await w.ready(panel)
            let work = try XCTUnwrap(shown.apply())
            try await gate.wait()
            w.model.take(try receiptSample(w, pass: 2, time: 10, revision: nil))
            XCTAssertTrue(panel.current)
            // The status is old by now. The choice has left, so it is still looked up.
            w.clock.withLock { $0 = 15 }
            gate.resume.signal()
            await work.value
            guard case .requiresRefresh(_, let outcome) = panel.session.choiceState else { return XCTFail(fault) }
            XCTAssertEqual(outcome, answers ? .notChanged : .unknown, fault)
            XCTAssertNil(shown.apply())
            XCTAssertEqual(Array(w.sent.prefix(4)), [Wire.prepare, Wire.read, Wire.hosts, Wire.choose])
            let looks = w.sent.dropFirst(4)
            XCTAssertTrue(looks.allSatisfy { $0 == Wire.read }, fault)
            if answers { XCTAssertEqual(looks.count, 1, fault) }
            panel.dismiss()
        }
    }
}
#endif

#if DEBUG
extension AssistantLocalPickerTests {
    func testLocalPickerFailuresAndUncorrelatedResults() async throws {
        let cases: [(String, AssistantPickerChoice.Outcome)] = [
            ("failed", .receipt(.failed)), ("unavailable", .receipt(.unavailable)), ("expired", .receipt(.expired)),
            ("stale", .receipt(.stale)), ("revoked", .receipt(.revoked)), ("lost", .unknown), ("ref", .unknown), ("operation", .unknown)
        ]
        for ((fault, outcome), answers) in cases.flatMap({ [($0, true), ($0, false)] }) {
            let decided = ["stale", "revoked"].contains(fault)
            let w = try Window(Wire { call, result in
                guard call == 4 else { return call < 4 || answers ? result : nil }
                if fault == "lost" { return nil }
                var answer = result
                if fault == "ref" {
                    answer["ref"] = "other"
                } else {
                    guard let text = result["result"] as? String, let data = Data(base64Encoded: text) else { return nil }
                    let receipt = String(decoding: data, as: UTF8.self)
                    answer["result"] = Wire.encode(fault == "operation"
                        ? receipt.replacingOccurrences(of: #""op_id":""#, with: #""op_id":"x"#)
                        : receipt.replacingOccurrences(of: "applied", with: fault))
                }
                return answer
            }, looking: answers ? 10 : 0.3)
            let panel = try await w.open()
            let shown = try await w.ready(panel)
            try await XCTUnwrap(shown.apply()).value
            guard case .requiresRefresh(_, let actual) = panel.session.choiceState else { return XCTFail(fault) }
            XCTAssertEqual(actual, answers && !decided ? .notChanged : outcome, fault)
            // Only what was decided before any change, or looked up, is called unchanged.
            XCTAssertEqual(panel.message?.contains("wasn't changed"), decided || answers, fault)
            XCTAssertEqual(panel.session.state.snapshot?.current?.provider, "openai")
            XCTAssertNil(shown.apply())
            XCTAssertEqual(Array(w.sent.prefix(4)), [Wire.prepare, Wire.read, Wire.hosts, Wire.choose])
            let looks = w.sent.dropFirst(4)
            XCTAssertTrue(looks.allSatisfy { $0 == Wire.read }, fault)
            if decided || answers { XCTAssertEqual(looks.count, decided ? 0 : 1, fault) }
            panel.dismiss()
        }
    }

    func testLocalPickerWorkerRequiresSameInstanceThroughDelivery() async throws {
        for restart in [false, true] {
            let gate = PickerGate()
            let w = try Window()
            let wire = w.wire
            let profile = wire.profile(1), generation = wire.generation(1)
            let instance = String(repeating: "d", count: 32)
            let scope = #""computer":"\#(Wire.key)","target":{"id":"\#(profile)","generation":"\#(generation)"}"#
            func sample(_ pass: Int, _ time: Double, worker: String, missing: Bool = false) throws -> Snapshot {
                var s = try receiptSample(w, pass: pass, time: time, revision: missing ? nil : 41)
                var row = try XCTUnwrap(s.extras?.rows.first)
                row.workerDigest = Snapshot.Extras.Row.digest(profile: profile, generation: generation,
                                                              instance: worker, fingerprint: Wire.hash)
                s.extras = .init(state: .running, ownedSupervisor: true, rows: [row], revision: Wire.instance)
                return s
            }
            w.model.take(try sample(1, 9, worker: instance))
            w.model.localEntry?.testingReply = { request, active in
                guard active(), let type = request["type"] as? String, let ref = request["ref"] as? String else { return nil }
                if type == Wire.prepare { return wire.reply(request, active: active) }
                if type == "host_status" {
                    return ["type": "host_status_result", "ref": ref, "ok": true, "host_api": 1, "mode": "full",
                            "owner": ["kind": "supervised", "tty": false] as Wire.Object, "admission": "open",
                            "instance_id": instance, "pid": 92, "start_time": 70, "image": 7,
                            "data_root": "/synthetic/data/profiles/" + profile]
                }
                wire.calls.withLock { $0.append(type) }
                XCTAssertEqual(request["instance_id"] as? String, instance)
                XCTAssertEqual(JSONValue.int(request["image"]), 7)
                let result: String
                if type == Wire.read {
                    XCTAssertEqual(request["query"] as? String, Wire.encode(Wire.query.replacingOccurrences(of: Wire.scope, with: scope)))
                    result = Wire.menu.replacingOccurrences(of: Wire.scope, with: scope)
                } else {
                    guard type == Wire.choose, let text = request["operation"] as? String,
                          let bytes = Data(base64Encoded: text), let id = JSONValue.object(bytes)?["op_id"] as? String
                    else { XCTFail("Unexpected worker request"); return nil }
                    let prefix = #"{"v":2,"action":"pick","op_id":"\#(id)",\#(scope)"#
                    let selection = #"{"provider":"openai","model":"small","effort":"high"}"#
                    XCTAssertEqual(text, Wire.encode(prefix + #","choice":{"basis":"\#(Wire.basis)","selection":\#(selection)}}"#))
                    result = prefix + #","code":"applied"}"#
                    gate.pause(active)
                }
                return ["type": type + "_result", "ref": ref, "ok": true, "result": Wire.encode(result)]
            }
            let click = try XCTUnwrap(w.view.tiles?.providerAction(at: 1))
            click()
            let owner = try XCTUnwrap(w.model.localEntry?.picker)
            try await XCTUnwrap(owner.work).value
            try await XCTUnwrap(owner.initialRead).value
            let panel = try XCTUnwrap(owner.panel)
            let editor = AssistantPickerPanel.Editor(panel)
            editor.display?.select(.effort("high"))
            let shown = try XCTUnwrap(editor.display)
            let omitted = try sample(2, 10.25, worker: instance, missing: true)
            let after = try sample(3, 12, worker: String(repeating: "e", count: 32))
            let work = try XCTUnwrap(shown.apply())
            try await gate.wait()
            // The reading is old by now. A choice that was written still gets its answer.
            w.clock.withLock { $0 = 12 }
            w.model.take(omitted)
            XCTAssertTrue(panel.current)
            XCTAssertNil(shown.apply())
            if restart { w.model.take(after) }
            gate.resume.signal()
            await work.value
            if restart {
                XCTAssertNil(w.model.localEntry?.picker)
                XCTAssertFalse(panel.current)
            } else {
                guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else { return XCTFail() }
                XCTAssertEqual(panel.session.state.snapshot?.current?.effort, "low")
                panel.dismiss()
            }
            XCTAssertEqual(w.sent.filter { $0 != Wire.prepare }, [Wire.read, Wire.choose])
        }
    }
}
#endif
