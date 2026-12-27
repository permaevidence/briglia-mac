#if DEBUG
import Foundation
import os
import StarterCore
import XCTest
@testable import BrigliaUI
@testable import HostKit

private final class RowWire: Sendable {
    typealias Object = [String: Any]
    static let primary = String(repeating: "a", count: 32)
    static let computer = String(repeating: "b", count: 64)
    static let key = String(repeating: "d", count: 64)
    static let basis = String(repeating: "c", count: 64)
    static let hash = String(repeating: "ab", count: 20)
    static let ids = ["default", "home", "rest", "work"]
    static let names = ["Main", "Home", "Rest", "Work"]
    static let list = "assistant_delete_prepare"
    static let status = "host_status"
    static let read = "assistant_picker_read"
    static let hosts = "assistant_picker_hosts"
    static let choose = "assistant_picker_choose"

    static func generation(_ index: Int) -> String { "00000000-0000-4000-8000-00000000000\(index)" }
    static func instance(_ index: Int) -> String { String(repeating: String(index), count: 32) }

    struct State: Sendable {
        var fault = ""
        var requests: [String] = []
        var refs = Set<String>()
        var operation: String?
        var finished = false
        /// Requests of this kind that get no answer once a choice has arrived.
        var unanswered: [String: Int] = [:]
        /// What the AI page names afterwards. Empty: the choice, as it is.
        var record = ""
    }

    let state = OSAllocatedUnfairLock(initialState: State())
    let entered = XCTestExpectation(description: "Worker received choice")
    let resume = DispatchSemaphore(value: 0)
    let selected: Int
    let keyed: Bool
    let busy: Bool
    var profile: String { Self.ids[selected] }
    var worker: String { Self.instance(selected) }
    var picks: [String] { state.withLock { $0.requests.filter { $0.hasPrefix("assistant_picker_") } } }
    var fault: String {
        get { state.withLock { $0.fault } }
        set { state.withLock { $0.fault = newValue } }
    }

    init(selected: Int = 3, keyed: Bool = false, busy: Bool = false) {
        self.selected = selected
        self.keyed = keyed
        self.busy = busy
    }

    private func member(_ index: Int) -> [String: String] {
        ["id": Self.ids[index], "generation": Self.generation(index),
         "character": AssistantCharacter.allCases[index].rawValue]
    }

    func snapshot(_ problem: String = "") throws -> Snapshot {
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
            "instance_id": Self.primary, "pid": 88, "start_time": 50, "image": 3, "host_api": 1,
            "owner": ["kind": "host", "tty": false] as Object, "task": ["active": true],
            "intent_counter": 4, "data_root": "/synthetic/data", "mode": "full", "admission": "open",
            "capabilities": ["unified_updates"],
            "updates": ["schema": 1, "managed": true, "generation": 4, "host_report_at": 999,
                        "executable": "/synthetic/bin/engine", "active": NSNull()] as Object,
            "assistants": ["runner_api": 1, "registry": true, "has_extras": true,
                           "main_generation": Self.generation(0), "supervisor": true] as Object
        ]))
        var rows: [RunnerRow] = []
        var activity: [[String: String]] = []
        for i in 1...3 {
            let fault = i == selected ? problem : ""
            let id = Self.ids[i], generation = Self.generation(fault == "generation" ? 9 : i)
            let enabled = i != 2 && fault != "disabled"
            let running = enabled && fault != "off"
            let instance = running && fault != "legacy" ? Self.instance(fault == "restart" ? 9 : i) : nil
            rows.append(.init(profile: id, generation: generation, enabled: enabled,
                              state: running ? .running : enabled ? .stopped : .disabled, instance: instance))
            let state = fault == "unknown" ? "unknown" : running ? (busy ? "working" : "free") : "off"
            activity.append(["id": id, "generation": generation, "state": state])
        }
        // The supervisor lists its workers in a different order.
        let a = Adoption(executable: "/synthetic/bin/engine", dataRoot: "/synthetic/data")
        let intent = Intent(desired: .running, counter: 4, writer: "starter", requestID: nil, at: 1)
        let context = RunnerContext(adoption: a, mainGeneration: Self.generation(0), intent: intent,
            cdhash: problem == "fingerprint" ? String(repeating: "a", count: 40) : Self.hash,
            hasExtras: true, supervisor: true, owner: RunnerContext.Owner(try XCTUnwrap(s.owner)),
            ownership: String(repeating: "8", count: 64), ordinaryVersion: "1.0")
        let file = ItemIdentity(device: 1, inode: 2, type: 0, owner: 1)
        let local = RunnerBinding.Local(support: file, data: file, host: file, lock: file, executable: file,
                                        seconds: 1, nanos: 0, records: Records(adoption: .value(a)), primary: .vacant(nil))
        let supervisor = String(repeating: "e", count: 32)
        var lifecycle = RunnerLifecycle(scope: .standard(context, local))
        lifecycle.reply = .running(instance: supervisor, children: rows.reversed())
        lifecycle.armed = supervisor
        lifecycle.revision = String(repeating: "f", count: 32)
        let bytes = HostXPCCodec.encode(lifecycle.snapshot(stopping: false, busy: false))
        let text = String(decoding: bytes, as: UTF8.self)
        for secret in [worker, supervisor, Self.hash, Self.computer, Self.key] { XCTAssertFalse(text.contains(secret)) }
        s.extras = try JSONDecoder().decode(Snapshot.Extras.self, from: bytes)
        if problem == "foreign" { s.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil) }
        let revision = problem == "revision" ? 42 : 41
        let block: Object = ["schema": 1, "main_generation": Self.generation(0), "revision": revision, "extras": activity]
        if busy {
            s.owner?.version = "1.0"
            s.owner?.updates?.managed = false
            s.owner?.updates?.hostReportAt = nil
            let ordinary: Object = [
                "starter": "starter", "pass": 1, "observedAt": 9, "version": "1.0", "pid": 88,
                "start": 50, "instance": Self.primary, "image": 3, "generation": 4, "counter": 4,
                "executable": a.executable, "root": a.dataRoot, "permissions": "full",
                "main": Self.generation(0), "revision": revision, "runnerRevision": try XCTUnwrap(lifecycle.revision)
            ]
            let envelope = try JSONSerialization.data(withJSONObject: ["activity": encode(block), "ordinary": ordinary] as Object)
            s.displayActivity = try JSONDecoder().decode(AssistantDisplayActivity.self, from: envelope)
        } else {
            s.displayActivity = AssistantDisplayActivity(block)
        }
        if problem == "missing" { s.displayActivity = nil }
        return s
    }

    @MainActor @discardableResult
    func publish(_ model: AppModel, automatic: Bool = true, revision: Int = 41, again: Bool = false) throws -> AssistantGridPublication {
        let owner = try XCTUnwrap(automatic ? model.reserveWindowDisplay() : model.beginAssistantGrid())
        let adoption = try XCTUnwrap(model.snapshot?.adoption)
        let main = Self.generation(0)
        if !again {
            XCTAssertTrue(owner.bindDisplayOnly(adoptedExecutable: adoption.executable, expectedCDHash: Self.hash,
                                                installationID: main, computer: "This Mac"))
        }
        let members = Self.ids.indices.map { index in
            var row = member(index)
            row["name_b64"] = Data(Self.names[index].utf8).base64EncodedString()
            return row
        }
        let line: Object = ["members": members, "ok": true, "responder_cdhash": Self.hash, "revision": revision, "schema": 1]
        var bytes = try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes])
        bytes.append(10)
        let finish = try XCTUnwrap(owner.nextDisplayRead())
        XCTAssertTrue(finish(.init(executable: adoption.executable, processCDHash: Self.hash, profileID: "default",
                                   arguments: AssistantDisplayRoster.arguments, input: nil, status: 0, output: bytes),
                             .init(adoption: adoption, installationID: main, installedCDHash: Self.hash)))
        return owner
    }

    private func encode(_ object: Object) -> String {
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return data?.base64EncodedString() ?? ""
    }

    private func directory(_ fault: String) -> String {
        var rows = Self.ids.indices.map { index in
            var row = member(index)
            row["name"] = Self.names[index]
            row["state"] = index == 2 ? "off" : busy ? "working" : "free"
            return row
        }
        let computer = fault == "computer" ? String(repeating: "e", count: 64) : Self.computer
        rows[0]["key"] = computer
        if keyed != (fault == "key") { rows[selected]["key"] = Self.key }
        if fault == "generation" { rows[selected]["generation"] = Self.generation(7) }
        if fault == "off" { rows[selected]["state"] = "off" }
        if fault == "sibling" { rows[2]["name"] = "Changed" }
        return encode(["v": 1, "complete": true, "key": computer, "revision": fault == "revision" ? 42 : 41,
                       "name": "Office", "can_create": true, "entries": rows])
    }

    private var target: [String: String] {
        var t = ["id": profile, "generation": Self.generation(selected)]
        if keyed { t["key"] = Self.key }
        return t
    }

    private var selection: [String: String] {
        ["provider": "openrouter", "model": "lab/new", "effort": "high", "host": "west"]
    }

    private func routerModel(_ id: String, host: String = "automatic") -> Object {
        ["id": id, "label": id, "efforts": ["low", "high"], "default_effort": "low", "host": host]
    }

    private func menu(_ state: State) -> Object {
        let applied = state.operation != nil && state.record.isEmpty && (!busy || state.finished)
        let plain: Object = ["id": "openai", "label": "Plain", "model": "small", "effort": "low",
                             "models": [["id": "small", "label": "Small", "efforts": ["low"], "default_effort": "low"] as Object]]
        let router: Object = ["id": "openrouter", "label": "Router", "model": applied ? "lab/new" : "lab/old",
                              "effort": applied ? "high" : "low",
                              "models": [routerModel("lab/old"), routerModel("lab/new", host: applied ? "west" : "automatic")]]
        var result: Object = ["v": 2, "computer": Self.computer, "target": target, "basis": Self.basis,
                              "providers": [plain, router], "active": applied ? "openrouter" : "openai"]
        if let operation = state.operation, state.record != "none" {
            let status = ["", "other"].contains(state.record) ? (applied ? "applied" : "pending") : state.record
            result["change"] = ["op_id": state.record == "other" ? "later-id" : operation, "status": status, "selection": selection] as Object
        }
        if state.fault == "scope" { result["target"] = ["id": profile, "generation": Self.generation(selected)] }
        return result
    }

    func reply(_ request: Object, active: @Sendable () -> Bool) -> Object? {
        XCTAssertFalse(Thread.isMainThread)
        guard active(), let type = request["type"] as? String, let ref = request["ref"] as? String else { return nil }
        let sample = state.withLock { value -> State in
            value.requests.append(type)
            XCTAssertTrue(value.refs.insert(ref).inserted)
            return value
        }
        let muted = state.withLock { value -> Bool in
            guard value.operation != nil, let left = value.unanswered[type], left > 0 else { return false }
            value.unanswered[type] = left - 1
            return true
        }
        if muted { return nil }
        let fault = sample.fault
        var result: Object = ["type": type + "_result", "ref": ref, "ok": true]
        if type == "assistant_delete_prepare" {
            XCTAssertEqual(request.count, 4)
            XCTAssertEqual(request["instance_id"] as? String, Self.primary)
            XCTAssertEqual(JSONValue.int(request["image"]), 3)
            result["directory"] = directory(fault)
            return result
        }
        if type == "host_status" {
            XCTAssertEqual(request.count, 2)
            result["mode"] = "full"
            result["host_api"] = 1
            result["owner"] = ["kind": fault == "owner" ? "host" : "supervised", "tty": false] as Object
            result["admission"] = fault == "closed" ? "closing" : "open"
            result["instance_id"] = fault == "wrongWorker" ? Self.instance(9) : worker
            result["pid"] = fault == "pid" ? 93 : 92
            result["start_time"] = fault == "start" ? 123 : 70
            result["image"] = fault == "image" || (fault == "after" && sample.operation != nil) ? 8 : 7
            result["data_root"] = fault == "root" ? "/synthetic/data" : "/synthetic/data/profiles/" + profile
            if fault == "old" { result["image"] = nil }
            if fault == "badStatus" { result["ref"] = "other" }
            return result
        }
        XCTAssertEqual(request.count, 5)
        XCTAssertEqual(request["instance_id"] as? String, worker)
        XCTAssertEqual(JSONValue.int(request["image"]), 7)
        guard let text = request[type == Self.choose ? "operation" : "query"] as? String,
              let data = Data(base64Encoded: text), let body = JSONValue.object(data) else { XCTFail(); return nil }
        XCTAssertEqual(JSONValue.int(body["v"]), 2)
        XCTAssertEqual(body["computer"] as? String, Self.computer)
        XCTAssertEqual(body["target"] as? [String: String], target)
        switch type {
        case Self.read:
            XCTAssertEqual(body.count, 3)
            if fault == "unsupported" { return nil }
            result["result"] = encode(menu(sample))
        case Self.hosts:
            XCTAssertEqual(body.count, 5)
            XCTAssertEqual(body["model"] as? String, "lab/new")
            XCTAssertEqual(body["basis"] as? String, Self.basis)
            result["result"] = encode(["query": body, "model": routerModel("lab/new"),
                                       "rows": [["slug": "west", "name": "West", "degraded": false] as Object]])
            if fault == "listing" { result["ref"] = "wrong" }
        case Self.choose:
            guard let op = body["op_id"] as? String, UUID(uuidString: op)?.uuidString == op,
                  let choice = body["choice"] as? Object else { XCTFail(); return nil }
            XCTAssertEqual(body.count, 6)
            XCTAssertEqual(body["action"] as? String, "pick")
            XCTAssertEqual(choice["basis"] as? String, Self.basis)
            XCTAssertEqual(choice["selection"] as? [String: String], selection)
            XCTAssertNil(sample.operation)
            state.withLock { $0.operation = op }
            if fault == "hold" {
                entered.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 40), .success)
            }
            if fault == "lost" { return nil }
            var receipt = body
            receipt["choice"] = nil
            receipt["code"] = fault == "stale" ? "stale" : busy ? "pending" : "applied"
            if fault == "ref" { result["ref"] = "wrong" }
            if fault == "op" { receipt["op_id"] = "wrong" }
            if fault == "target" { receipt["target"] = ["id": "default", "generation": Self.generation(0), "key": Self.computer] }
            result["result"] = fault == "malformed" ? "%%" : encode(receipt)
        default: XCTFail("Unexpected request \(type)"); return nil
        }
        return result
    }
}

@MainActor
private final class RowWindow {
    let model: AppModel
    let wire: RowWire
    let publication: AssistantGridPublication
    let clock = OSAllocatedUnfairLock(initialState: 10.0)

    init(_ wire: RowWire = RowWire(), automatic: Bool = true, looking: Double = 10) throws {
        self.wire = wire
        AssistantLocalPicker.looks = (.milliseconds(10), looking)
        let model = AppModel(localCreationReply: { wire.reply($0, active: $1) },
                             now: { [clock] in clock.withLock { $0 } }, send: { _, _ in XCTFail("Unexpected request") })
        self.model = model
        model.background = .enabled
        model.onboarding.termsAccepted = Onboarding.termsVersion
        model.onboarding.warningAccepted = Onboarding.warningVersion
        model.onboarding.setupCompleted = true
        model.snapshot = try wire.snapshot()
        model.mainWindow(visible: true)
        publication = try wire.publish(model, automatic: automatic)
    }

    var view: MainWindowView {
        MainWindowView(face: model.face, lang: model.lang, question: model.question,
                       model: model, assistants: model.assistantGridInput)
    }

    func start() async throws -> AssistantLocalPicker {
        let tiles = try XCTUnwrap(view.tiles)
        let click = try XCTUnwrap(tiles.providerAction(at: wire.selected))
        click()
        click()
        tiles.providerAction(at: 0)?()
        tiles.providerAction(at: wire.selected == 1 ? 3 : 1)?()
        let owner = try XCTUnwrap(model.localEntry?.picker)
        try await XCTUnwrap(owner.work).value
        return owner
    }

    func open() async throws -> AssistantPickerPanel.Presentation {
        let owner = try await start()
        try await XCTUnwrap(owner.initialRead).value
        XCTAssertTrue(view.localPickerPresented.wrappedValue)
        return try XCTUnwrap(owner.panel)
    }

    func edit(_ panel: AssistantPickerPanel.Presentation) async throws -> AssistantPickerPanel.Editor {
        let editor = AssistantPickerPanel.Editor(panel)
        let display = try XCTUnwrap(editor.display)
        XCTAssertFalse(display.canApply)
        display.select(.provider("openrouter"))
        editor.display?.select(.model("lab/new"))
        let lookup = try XCTUnwrap(editor.display?.lookUp())
        XCTAssertNil(editor.display?.apply())
        await lookup.value
        return editor
    }

    func ready(_ panel: AssistantPickerPanel.Presentation) async throws -> AssistantPickerPanel.Display {
        let editor = try await edit(panel)
        XCTAssertEqual(editor.display?.menu.listing?.rows.first?.slug, "west")
        editor.display?.select(.host(.company("west")))
        editor.display?.select(.effort("high"))
        let display = try XCTUnwrap(editor.display)
        XCTAssertTrue(display.canApply)
        return display
    }

    func refresh(_ panel: AssistantPickerPanel.Presentation) async throws -> AssistantPickerPanel.Presentation {
        try await XCTUnwrap(panel.refresh()).value
        XCTAssertNil(panel.refresh())
        let fresh = try XCTUnwrap(model.localEntry?.picker?.panel)
        XCTAssertFalse(fresh.request === panel.request)
        XCTAssertEqual(fresh.request.binding, panel.request.binding)
        return fresh
    }
}

@MainActor
final class AssistantRowPickerTests: XCTestCase {
    func testRowPickerKeyedAndLocalApplyOnceAndRefreshAfterBusy() async throws {
        for keyed in [false, true] {
            for busy in [false, true] {
                let wire = RowWire(selected: keyed ? 1 : 3, keyed: keyed, busy: busy)
                let w = try RowWindow(wire)
                let before = try XCTUnwrap(w.model.snapshot)
                let tiles = try XCTUnwrap(w.view.tiles)
                XCTAssertNotNil(tiles.localProvider)
                XCTAssertNil(tiles.providerAction(at: 2))
                for row in tiles.input.snapshot.rows {
                    XCTAssertFalse(tiles.input.snapshot.allows(.provider(row.id)))
                    tiles.input.perform(.provider(row.id))
                }
                XCTAssertTrue(wire.state.withLock { $0.requests.isEmpty })
                let panel = try await w.open()
                XCTAssertEqual(panel.title, "AI for " + RowWire.names[wire.selected])
                XCTAssertEqual(panel.computer, "Office")
                let binding = panel.request.binding
                XCTAssertEqual(binding.target.profileID, wire.profile)
                XCTAssertEqual(binding.target.generation, RowWire.generation(wire.selected))
                XCTAssertEqual(binding.computerKey, RowWire.computer)
                XCTAssertEqual(binding.isLocalExtra, !keyed)
                XCTAssertEqual(binding.assistantKey, keyed ? RowWire.key : "")
                XCTAssertNil(w.model.newAssistantMenuAction)
                XCTAssertNil(w.view.tiles?.localProvider)
                XCTAssertEqual(panel.session.state.snapshot?.current?.provider, "openai")
                let shown = try await w.ready(panel)
                let job = try XCTUnwrap(shown.apply())
                XCTAssertNil(shown.apply())
                XCTAssertNil(panel.refresh())
                await job.value
                guard case .requiresRefresh(let id, let outcome) = panel.session.choiceState else {
                    return XCTFail("Missing receipt")
                }
                XCTAssertEqual(outcome, .receipt(busy ? .pending : .applied))
                XCTAssertEqual(panel.session.state.snapshot?.current?.provider, "openai")
                XCTAssertNil(panel.session.state.snapshot?.pending)
                XCTAssertNil(shown.apply())
                var fresh = try await w.refresh(panel)
                if busy {
                    XCTAssertEqual(fresh.session.state.snapshot?.pending?.host, .company("west"))
                    XCTAssertEqual(fresh.session.state.snapshot?.current?.provider, "openai")
                    XCTAssertEqual(AssistantPickerPanel.Editor(fresh).display?.menu.canEdit, false)
                    wire.state.withLock { $0.finished = true }
                    fresh = try await w.refresh(fresh)
                }
                let actual = try XCTUnwrap(fresh.session.state.snapshot)
                XCTAssertNil(actual.pending)
                XCTAssertEqual(actual.change?.operationID, id.uuidString)
                XCTAssertEqual(actual.current?.provider, "openrouter")
                XCTAssertEqual(actual.current?.model, "lab/new")
                XCTAssertEqual(actual.current?.host, .company("west"))
                XCTAssertEqual(actual.current?.effort, "high")
                XCTAssertEqual(wire.picks, [RowWire.read, RowWire.hosts, RowWire.choose, RowWire.read] +
                               (busy ? [RowWire.read] : []))
                XCTAssertEqual(w.model.snapshot, before)
                XCTAssertNil(w.model.routeSession)
                fresh.dismiss()
                tiles.providerAction(at: wire.selected)?()
                XCTAssertNil(w.model.localEntry?.picker)
            }
        }
    }

    func testRowPickerMissingEvidenceLegacyManualAndStaleButtons() throws {
        let manual = try RowWindow(automatic: false)
        XCTAssertNil(manual.view.tiles?.providerAction(at: 3))
        XCTAssertTrue(manual.wire.state.withLock { $0.requests.isEmpty })
        for problem in ["legacy", "unknown", "off", "disabled", "foreign", "generation", "revision", "expiry"] {
            let w = try RowWindow()
            let click = try XCTUnwrap(w.view.tiles?.providerAction(at: 3))
            if problem == "expiry" { w.clock.withLock { $0 = 25 } }
            w.model.snapshot = try w.wire.snapshot(problem)
            XCTAssertNil(w.view.tiles?.providerAction(at: 3), problem)
            if problem == "legacy" {
                XCTAssertNotNil(w.view.tiles?.localProvider)
                XCTAssertNotNil(w.view.tiles?.providerAction(at: 1))
            }
            w.model.snapshot = try w.wire.snapshot()
            click()
            XCTAssertNil(w.model.localEntry?.picker, problem)
            XCTAssertTrue(w.wire.state.withLock { $0.requests.isEmpty })
        }
        // Only the sample of who is working is missing in this pass. Until the last one is too old, the button stays.
        let w = try RowWindow()
        w.model.snapshot = try w.wire.snapshot("missing")
        XCTAssertNotNil(w.view.tiles?.providerAction(at: 3))
        w.clock.withLock { $0 = 25 }
        XCTAssertNil(w.view.tiles?.providerAction(at: 3))
    }

    /// The button was drawn with a fresh status or with one that is a little too old already. Pressed, it waits either way.
    func testTheAILinePressedWhileTheStatusIsTooOldOpensItsPageWithTheNextOne() async throws {
        for drawnBefore in [true, false] {
            let w = try RowWindow()
            var click: (() -> Void)?
            if drawnBefore { click = w.view.tiles?.providerAction(at: 3) }
            w.clock.withLock { $0 = 12.8 }
            let tiles = try XCTUnwrap(w.view.tiles)
            XCTAssertNil(tiles.localProvider)
            XCTAssertNotNil(tiles.providerAction(at: 0))
            XCTAssertNil(tiles.providerAction(at: 2), "an assistant that is off has no AI page")
            if !drawnBefore { click = tiles.providerAction(at: 3) }
            try XCTUnwrap(click)()
            let waiting = try XCTUnwrap(w.model.localEntry?.pressing)
            XCTAssertNil(w.model.localEntry?.picker)
            XCTAssertTrue(w.wire.state.withLock { $0.requests.isEmpty })
            w.model.snapshot?.ownerObservedAt = 12.8
            await waiting.value
            XCTAssertEqual(w.model.localEntry?.picker?.row?.id.profileID, w.wire.profile)
            w.model.localEntry?.picker?.close()
        }
    }

    /// An update that went through or was refused, and a check that failed, are kept for up to an hour. They must not
    /// close the AI line of the others while the first one's stays open.
    func testRowPickerStaysOpenAfterAnUpdateLikeTheFirstOnes() throws {
        let w = try RowWindow()
        let wire = w.wire
        let intent = try XCTUnwrap(OwnerUpdates.Intent.parse(["id": "done", "steps": [["kind": "cli", "state": "done", "outcome": "done"]],
                                                              "outcome": "done", "updated": 999] as RowWire.Object))
        for change: (inout Snapshot) throws -> Void in [
            { $0.updateSettlement = UpdateSettlement(executable: "/synthetic/bin/engine", dataRoot: "/synthetic/data", generation: 4, intent: intent) },
            { $0.engineSubmissionRefused = true },
            { $0.engineCheckUnreadable = true },
            { $0.failedEngineCheck = EngineCheckBoundary(scope: try XCTUnwrap(EngineCheckBoundary.Scope($0)), observation: nil, requestedAt: 990,
                                                           monotonic: 1, previous: nil) }
        ] {
            var s = try wire.snapshot()
            try change(&s)
            XCTAssertNotEqual(s, try wire.snapshot())
            w.model.snapshot = s
            XCTAssertNotNil(w.view.tiles?.providerAction(at: 0))
            XCTAssertNotNil(w.view.tiles?.providerAction(at: wire.selected))
        }
    }

    func testRowPickerRefusesBadRosterOrWorkerBeforeRead() async throws {
        for fault in ["generation", "revision", "off", "sibling", "old", "owner", "closed", "wrongWorker", "root",
                      "badStatus", "fingerprint"] {
            let w = try RowWindow()
            if fault == "fingerprint" { w.model.snapshot = try w.wire.snapshot(fault) }
            w.wire.fault = fault
            let owner = try await w.start()
            XCTAssertNil(owner.panel, fault)
            XCTAssertNil(w.model.localEntry?.picker, fault)
            XCTAssertTrue(w.wire.picks.isEmpty, fault)
            XCTAssertNil(w.model.routeSession)
        }
    }

    func testRowPickerFailedReadAndListingNeverEnableApply() async throws {
        for fault in ["unsupported", "scope", "listing"] {
            let w = try RowWindow(RowWire(keyed: true))
            w.wire.fault = fault
            let panel = try await w.open()
            if fault == "listing" {
                let editor = try await w.edit(panel)
                guard case .failed = panel.session.hostState else { return XCTFail() }
                XCTAssertNil(editor.display?.apply())
                XCTAssertEqual(w.wire.picks, [RowWire.read, RowWire.hosts])
            } else {
                guard case .failed = panel.session.state else { return XCTFail() }
                XCTAssertNil(AssistantPickerPanel.Editor(panel).display)
                XCTAssertEqual(w.wire.picks, [RowWire.read])
            }
            panel.dismiss()
        }
    }

    func testRowPickerChecksPinnedRosterAndEndpointAtApplyAndDelivery() async throws {
        for fault in ["key", "computer", "generation", "revision", "off", "sibling", "wrongWorker", "root",
                      "image", "pid", "start", "closed", "after"] {
            let w = try RowWindow(RowWire(keyed: true))
            let panel = try await w.open()
            let ready = try await w.ready(panel)
            w.wire.fault = fault
            try await XCTUnwrap(ready.apply()).value
            XCTAssertNil(ready.apply())
            // A higher number, or a new name for somebody else, says nothing about this assistant.
            if ["revision", "sibling"].contains(fault) {
                XCTAssertTrue(panel.current, fault)
                guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else { return XCTFail(fault) }
                XCTAssertEqual(w.wire.picks, [RowWire.read, RowWire.hosts, RowWire.choose], fault)
                XCTAssertNil(w.model.question, fault)
                panel.dismiss()
                continue
            }
            XCTAssertFalse(panel.current, fault)
            XCTAssertNil(w.model.localEntry?.picker, fault)
            // Only "after" let the choice leave before the other process answered.
            if fault == "after" {
                XCTAssertEqual(w.model.question, Questions.unproven(w.model.l))
            } else {
                XCTAssertEqual(w.model.question?.title, "This page was closed.", fault)
                XCTAssertEqual(w.model.question?.text.hasSuffix(" Nothing was changed."), true, fault)
            }
            XCTAssertEqual(w.wire.picks.filter { $0 == RowWire.choose }.count, fault == "after" ? 1 : 0, fault)
        }
        let local = try RowWindow()
        let panel = try await local.open()
        local.wire.fault = "key"
        try await XCTUnwrap(panel.refresh()).value
        XCTAssertNil(local.model.localEntry?.picker)
        XCTAssertEqual(local.wire.picks, [RowWire.read])
    }

    /// The same assistant still runs. Neither a new reading of the list, a higher number nor a passing gap ends its page.
    func testRowPickerGoesOnWhenTheListIsReadAgain() async throws {
        for problem in ["", "revision", "missing", "unknown"] {
            let w = try RowWindow()
            let panel = try await w.open()
            let ready = try await w.ready(panel)
            let old = try XCTUnwrap(w.model.assistantGridInput).snapshot.publication
            w.model.snapshot = try w.wire.snapshot(problem)
            if problem == "" || problem == "revision" {
                try w.wire.publish(w.model, revision: problem == "" ? 41 : 42, again: true)
                XCTAssertFalse(try XCTUnwrap(w.model.assistantGridInput).snapshot.publication === old)
            }
            w.wire.fault = problem
            w.model.localEntry?.revalidate()
            XCTAssertTrue(panel.current, problem)
            try await XCTUnwrap(ready.apply(), problem).value
            guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else { return XCTFail(problem) }
            XCTAssertEqual(w.wire.picks, [RowWire.read, RowWire.hosts, RowWire.choose])
            panel.dismiss()
            XCTAssertNil(w.model.question)
        }
    }

    /// Like the settings page, the AI page says why it had to go. After a choice it no longer says that nothing was changed.
    func testRowPickerSaysWhyItsPageClosed() async throws {
        func without(_ w: RowWindow) throws -> Snapshot {
            var s = try w.wire.snapshot("missing")
            let rows = try XCTUnwrap(s.extras?.rows).filter { $0.profile != w.wire.profile }
            s.extras = .init(state: .running, ownedSupervisor: true, rows: rows, revision: s.extras?.revision)
            return s
        }
        let cases: [(lose: (RowWindow) throws -> Void, text: String)] = [
            ({ $0.model.snapshot = try without($0) }, "Work is no longer in the assistant list."),
            ({ $0.model.snapshot?.engineSubmissionID = "update" },
             "Briglia is being updated. Open the page again after the update."),
            ({ $0.model.snapshot = try $0.wire.snapshot("restart") },
             "Briglia was turned off or started again, or is busy with something else. Open the page again when it is on.")
        ]
        for (lose, text) in cases {
            for chosen in [false, true] {
                let w = try RowWindow()
                let panel = try await w.open()
                if chosen {
                    let ready = try await w.ready(panel)
                    try await XCTUnwrap(ready.apply()).value
                }
                try lose(w)
                XCTAssertFalse(panel.current)
                XCTAssertNil(w.model.localEntry?.picker)
                XCTAssertEqual(w.model.question?.title, "This page was closed.")
                XCTAssertEqual(w.model.question?.text, text + (chosen ? "" : " Nothing was changed."))
            }
        }
        for hidden in [false, true] {
            let w = try RowWindow()
            let panel = try await w.open()
            if hidden { w.model.mainWindow(visible: false) } else { panel.dismiss() }
            XCTAssertNil(w.model.localEntry?.picker)
            XCTAssertNil(w.model.question)
        }
    }

    func testRowPickerUnknownAndStaleReceiptsNeverResubmit() async throws {
        for fault in ["lost", "malformed", "ref", "op", "target", "stale"] {
            let w = try RowWindow()
            let panel = try await w.open()
            let ready = try await w.ready(panel)
            w.wire.fault = fault
            try await XCTUnwrap(ready.apply()).value
            guard case .requiresRefresh(_, let outcome) = panel.session.choiceState else { return XCTFail(fault) }
            // The choice was applied. Only its answer was lost or belongs to something else.
            XCTAssertEqual(outcome, .receipt(fault == "stale" ? .stale : .applied))
            XCTAssertEqual(panel.session.state.snapshot?.current?.provider, "openai")
            XCTAssertNil(ready.apply())
            XCTAssertEqual(w.wire.picks, [RowWire.read, RowWire.hosts, RowWire.choose] + (fault == "stale" ? [] : [RowWire.read]))
            panel.dismiss()
        }
    }

    /// The assistant itself has answered. A list or status that can't be read right afterwards takes nothing back.
    func testRowPickerKeepsTheAnswerWhenTheNextCheckGetsNone() async throws {
        for (check, busy) in [(RowWire.list, false), (RowWire.list, true), (RowWire.status, false), (RowWire.status, true)] {
            let w = try RowWindow(RowWire(busy: busy), looking: 0.3)
            let panel = try await w.open()
            let ready = try await w.ready(panel)
            w.wire.state.withLock { $0.unanswered[check] = .max }
            try await XCTUnwrap(ready.apply()).value
            XCTAssertTrue(panel.current, check)
            XCTAssertNil(w.model.question, check)
            guard case .requiresRefresh(_, let outcome) = panel.session.choiceState else { return XCTFail(check) }
            XCTAssertEqual(outcome, .receipt(busy ? .pending : .applied), check)
            XCTAssertEqual(w.wire.picks, [RowWire.read, RowWire.hosts, RowWire.choose], check)
            panel.dismiss()
        }
    }

    func testRowPickerLooksUpWhatBecameOfAChoiceWithoutAnAnswer() async throws {
        let cases: [(record: String, busy: Bool, outcome: AssistantPickerChoice.Outcome, text: String)] = [
            ("", false, .receipt(.applied), "Saved."), ("", true, .receipt(.pending), "Change pending."),
            ("none", false, .notChanged, "wasn't changed"), ("failed", false, .notChanged, "wasn't changed"),
            ("stale", false, .notChanged, "wasn't changed"),
            // Another change came after it, or this app doesn't know the word.
            ("other", false, .unknown, "may have gone through"), ("scheduled", false, .unknown, "may have gone through")
        ]
        for (record, busy, outcome, text) in cases {
            let w = try RowWindow(RowWire(busy: busy))
            let panel = try await w.open()
            let ready = try await w.ready(panel)
            w.wire.state.withLock { $0.record = record }
            w.wire.fault = "lost"
            try await XCTUnwrap(ready.apply()).value
            XCTAssertTrue(panel.current, record)
            guard case .requiresRefresh(_, let actual) = panel.session.choiceState else { return XCTFail(record) }
            XCTAssertEqual(actual, outcome, record)
            XCTAssertTrue(try XCTUnwrap(panel.message).contains(text), record)
            XCTAssertNil(ready.apply(), record)
            XCTAssertEqual(w.wire.picks, [RowWire.read, RowWire.hosts, RowWire.choose, RowWire.read], record)
            panel.dismiss()
        }
    }

    /// Briglia is still busy with it at first, or the list can't be read for a moment.
    func testRowPickerLooksAgainUntilBrigliaAnswers() async throws {
        for silent in [RowWire.read, RowWire.list, RowWire.status] {
            let w = try RowWindow()
            let panel = try await w.open()
            let ready = try await w.ready(panel)
            w.wire.state.withLock { $0.unanswered[silent] = 3 }
            w.wire.fault = "lost"
            try await XCTUnwrap(ready.apply()).value
            guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else { return XCTFail(silent) }
            XCTAssertEqual(w.wire.picks.filter { $0 == RowWire.choose }.count, 1, silent)
            panel.dismiss()
        }
        let w = try RowWindow(looking: 0.3)
        let panel = try await w.open()
        let ready = try await w.ready(panel)
        w.wire.state.withLock { $0.unanswered[RowWire.read] = .max }
        w.wire.fault = "lost"
        try await XCTUnwrap(ready.apply()).value
        guard case .requiresRefresh(_, .unknown) = panel.session.choiceState else { return XCTFail("Not unknown") }
        XCTAssertEqual(w.wire.picks.filter { $0 == RowWire.choose }.count, 1)
        panel.dismiss()
    }

    /// The choice itself can take all the time there is. It is still looked up once.
    func testRowPickerLooksOnceWhenTheChoiceTookAllTheTime() async throws {
        let w = try RowWindow(looking: 0)
        let panel = try await w.open()
        let ready = try await w.ready(panel)
        w.wire.fault = "lost"
        try await XCTUnwrap(ready.apply()).value
        guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else { return XCTFail("Not looked up") }
        XCTAssertEqual(w.wire.picks, [RowWire.read, RowWire.hosts, RowWire.choose, RowWire.read])
        panel.dismiss()
    }

    func testRowPickerLateChoiceCannotRetargetOrSurviveLoss() async throws {
        for loss in ["restart", "generation", "off", "unknown", "revision", "cancel", "dismiss", "window", "revoke"] {
            let w = try RowWindow()
            let panel = try await w.open()
            let ready = try await w.ready(panel)
            w.wire.fault = "hold"
            let job = try XCTUnwrap(ready.apply())
            let entered = await XCTWaiter.fulfillment(of: [w.wire.entered], timeout: 30)
            XCTAssertEqual(entered, .completed)
            XCTAssertNil(ready.apply())
            var replacement: AssistantPickerPanel.Presentation?
            switch loss {
            case "cancel": job.cancel()
            case "dismiss":
                panel.dismiss()
                w.wire.fault = ""
                replacement = try await w.open()
            case "window": w.model.mainWindow(visible: false)
            case "revoke": w.publication.revoke()
            default: w.model.snapshot = try w.wire.snapshot(loss)
            }
            w.wire.resume.signal()
            await job.value
            XCTAssertNil(ready.apply())
            // The same assistant still runs in the same process, so its page stays and shows the answer.
            if ["unknown", "revision", "revoke"].contains(loss) {
                XCTAssertTrue(panel.current, loss)
                guard case .requiresRefresh(_, .receipt(.applied)) = panel.session.choiceState else { return XCTFail(loss) }
                XCTAssertEqual(w.wire.picks, [RowWire.read, RowWire.hosts, RowWire.choose], loss)
                panel.dismiss()
                continue
            }
            XCTAssertFalse(panel.current, loss)
            XCTAssertNil(panel.refresh())
            if let replacement {
                XCTAssertTrue(replacement.current)
                XCTAssertTrue(w.model.localEntry?.picker?.panel?.request === replacement.request)
                XCTAssertEqual(replacement.session.choiceState, .idle)
                replacement.dismiss()
            }
            XCTAssertEqual(w.wire.picks, [RowWire.read, RowWire.hosts, RowWire.choose] +
                           (loss == "dismiss" ? [RowWire.read] : []))
        }
    }
}
#endif

#if DEBUG
extension AssistantRowPickerTests {
    func testRowPickerWorkerRootInstalledSockets() throws {
        for (primary, profile, expected) in [
            ("/Users/test/.local/share/briglia", "work", "/Users/test/.local/share/briglia-profiles/work"),
            ("/Volumes/Team Data/Custom Base/briglia", "home-2", "/Volumes/Team Data/Custom Base/briglia-profiles/home-2")
        ] {
            let root = try XCTUnwrap(AssistantCreationHost.WorkerEndpoint.installedRoot(
                primaryDataRoot: primary, profile: profile))
            XCTAssertEqual(root, expected)
            XCTAssertEqual(DataRoot(root).socket.path, expected + "/app-chat.sock")
        }
    }

    func testRowPickerWorkerRootRejectsMalformedPrimaryAndInvalidProfile() {
        for primary in ["", "/", "briglia", "data/briglia", "~/data/briglia", "/synthetic/data",
                        "/data/notbriglia", "/data/Briglia", "/data/briglia-profiles/work", "/data/briglia/",
                        "//data/briglia", "/data//briglia", "/data/./briglia", "/data/../briglia",
                        "/data\0other/briglia", "/data\nother/briglia"] {
            XCTAssertNil(AssistantCreationHost.WorkerEndpoint.installedRoot(primaryDataRoot: primary, profile: "work"),
                         primary.debugDescription)
        }
        for profile in ["", "default", "all", "shared", "profiles", ".", "..", "../work", "/work", "work/home",
                        "Work", "-work", "work space", "work\0", "work\n", String(repeating: "a", count: 25)] {
            XCTAssertNil(AssistantCreationHost.WorkerEndpoint.installedRoot(primaryDataRoot: "/data/briglia", profile: profile),
                         profile.debugDescription)
        }
    }

    func testRowPickerWorkerRootEndpointRefusesPreviousNestedRoot() throws {
        let wire = RowWire()
        let snapshot = try wire.snapshot()
        let row = try XCTUnwrap(AssistantCreationHost.PickerRow(snapshot, index: wire.selected, revision: 41, now: 10))
        let root = try XCTUnwrap(AssistantCreationHost.WorkerEndpoint.installedRoot(
            primaryDataRoot: "/data/briglia", profile: row.profile))
        func endpoint(reporting reportedRoot: String) -> AssistantCreationHost.WorkerEndpoint? {
            let status: RowWire.Object = [
                "type": "host_status_result", "ref": "check", "ok": true, "host_api": 1,
                "mode": "full", "admission": "open", "owner": ["kind": "supervised", "tty": false] as RowWire.Object,
                "instance_id": wire.worker, "pid": 92, "start_time": 70, "image": 7, "data_root": reportedRoot
            ]
            return AssistantCreationHost.WorkerEndpoint(status, ref: "check", row: row, root: root,
                                                        fingerprint: RowWire.hash, pin: nil)
        }
        XCTAssertNotNil(endpoint(reporting: "/data/briglia-profiles/work"))
        XCTAssertNil(endpoint(reporting: "/data/briglia/profiles/work"))
        XCTAssertNil(endpoint(reporting: "/data/briglia"))
        XCTAssertNil(endpoint(reporting: "/data/briglia-profiles/home"))
    }
}
#endif
