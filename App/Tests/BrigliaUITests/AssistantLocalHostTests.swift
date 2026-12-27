#if DEBUG
import Foundation
import os
import XCTest
@testable import BrigliaUI
@testable import HostKit

private typealias Object = [String: Any]
private typealias Sheet = AssistantCreationSheet
private typealias Picker = AssistantPickerSnapshot

private enum Wire {
    static let prepare = "assistant_create_prepare"
    static let hosts = "assistant_create_hosts"
    static let create = "assistant_create"
    static let instance = String(repeating: "a", count: 32)
    static let key = String(repeating: "b", count: 64)
    static let basis = String(repeating: "c", count: 64)
    static let generation = "00000000-0000-4000-8000-000000000001"
    static let created = "00000000-0000-4000-8000-000000000002"
    static let target = #"{"id":"default","generation":"\#(generation)","key":"\#(key)"}"#
    static let main = #"{"provider":"openrouter","model":"lab/one","effort":"high","host":"default"}"#
    static let saved = #"{"id":"lab/one","label":"One","efforts":["low","high"],"default_effort":"low","host":"default","preset":"fast"}"#
    static let other = #"{"id":"lab/two","label":"Two","efforts":["high"],"default_effort":"high","host":"automatic"}"#
    static let manual = #"{"id":"lab/new","label":"New","efforts":["high","xhigh"],"default_effort":"xhigh","host":"remembered"}"#
    static let row = #"{"slug":"north","name":"North","degraded":true}"#

    static func encoded(_ text: String) -> String { Data(text.utf8).base64EncodedString() }

    static func query(_ id: String) -> String {
        #"{"v":2,"computer":"\#(key)","target":\#(target),"basis":"\#(basis)","model":"\#(id)"}"#
    }

    static func listing(_ id: String = "lab/one") -> String {
        #"{"query":\#(query(id)),"model":\#(id == "lab/new" ? manual : saved),"rows":[\#(row)]}"#
    }

    static func header(_ id: String) -> String {
        #"{"v":1,"action":"create","op_id":"\#(id)","computer":"\#(key)","target":"#
    }

    static func snapshot() throws -> Snapshot {
        var s = Snapshot.empty(at: 100)
        s.starter = "starter"
        s.pass = 1
        s.begun = 1
        s.observed = true
        s.adoptionAbsent = false
        s.adoption = .init(executable: "/synthetic/bin/engine", dataRoot: "/synthetic/data",
                           hostedConsent: true, hostedEstablished: true, permissionsPassed: "full", cliVersion: nil)
        s.view = "running"
        s.desired = "running"
        s.intentCounter = 4
        s.launch = .init(phase: "running")
        s.leaseHeld = true
        s.ownerIsOwnChild = true
        s.ownerParentedHere = true
        s.ownerObservedAt = 9
        s.owner = try XCTUnwrap(OwnerStatus.decode([
            "instance_id": instance, "pid": 88, "start_time": 50, "image": 3, "host_api": 1,
            "owner": ["kind": "host", "tty": false] as Object, "task": ["active": true],
            "intent_counter": 4, "data_root": "/synthetic/data", "mode": "full", "admission": "open",
            "assistants": ["runner_api": 1, "registry": false, "has_extras": false, "supervisor": false]
        ]))
        return s
    }
}

private final class Peer: Sendable {
    private let requests = OSAllocatedUnfairLock(initialState: [Data]())
    let refreshes = OSAllocatedUnfairLock(initialState: 0)
    let clock = OSAllocatedUnfairLock(initialState: 10.0)
    let alter: AssistantCreationHost.Reply
    var sent: [Object] { requests.withLock { $0 }.compactMap { JSONValue.object($0) } }
    var types: [String] { sent.compactMap { $0["type"] as? String } }

    init(alter: @escaping AssistantCreationHost.Reply = { reply, _ in reply }) {
        self.alter = alter
    }

    func answer(_ object: Object, active: @Sendable () -> Bool) -> Object? {
        XCTAssertFalse(Thread.isMainThread)
        guard let type = object["type"] as? String, let ref = object["ref"] as? String,
              let data = try? JSONSerialization.data(withJSONObject: object) else { XCTFail(); return nil }
        requests.withLock { $0.append(data) }
        XCTAssertEqual(object["instance_id"] as? String, Wire.instance)
        XCTAssertEqual(JSONValue.int(object["image"]), 3)
        XCTAssertTrue(JSONValue.matches(ref, "^[a-z0-9]{32}$"))
        var reply: Object = ["type": type + "_result", "ref": ref, "ok": true]
        switch type {
        case Wire.prepare:
            XCTAssertEqual(Set(object.keys), ["type", "ref", "instance_id", "image"])
            let first = #"{"id":"default","generation":"\#(Wire.generation)","key":"\#(Wire.key)","character":"bree","name":"Desk","state":"working"}"#
            let provider = #"{"id":"openrouter","label":"Router","model":"lab/one","effort":"high","models":[\#(Wire.saved),\#(Wire.other)]}"#
            reply["directory"] = Wire.encoded(#"{"v":1,"complete":true,"key":"\#(Wire.key)","revision":41,"name":"My Mac","can_create":true,"entries":[\#(first)]}"#)
            reply["picker"] = Wire.encoded(#"{"v":2,"computer":"\#(Wire.key)","target":\#(Wire.target),"basis":"\#(Wire.basis)","providers":[\#(provider)],"active":"openrouter"}"#)
        case Wire.hosts:
            XCTAssertEqual(Set(object.keys), ["type", "ref", "instance_id", "image", "query"])
            let id = object["query"] as? String == Wire.encoded(Wire.query("lab/new")) ? "lab/new" : "lab/one"
            XCTAssertEqual(object["query"] as? String, Wire.encoded(Wire.query(id)))
            reply["hosts"] = Wire.encoded(Wire.listing(id))
            return alter(reply, active)
        case Wire.create:
            XCTAssertEqual(Set(object.keys), ["type", "ref", "instance_id", "image", "operation", "basis", "main"])
            guard let text = object["operation"] as? String, let data = Data(base64Encoded: text),
                  let id = JSONValue.object(data)?["op_id"] as? String else { XCTFail(); return nil }
            reply["result"] = Wire.encoded(Wire.header(id) + #"{"id":"work","generation":"\#(Wire.created)"},"code":"applied","revision":42}"#)
        default:
            XCTFail("Unexpected request")
            return nil
        }
        return reply
    }
}

private final class Gate: Sendable {
    let entered = XCTestExpectation(description: "Host request in flight")
    let resume = DispatchSemaphore(value: 0)

    func hold() {
        entered.fulfill()
        XCTAssertEqual(resume.wait(timeout: .now() + 40), .success)
    }

    func wait() async throws {
        let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
        XCTAssertEqual(result, .completed)
        if result != .completed { throw CancellationError() }
    }
}

@MainActor
final class AssistantLocalHostTests: XCTestCase {
    private func window(_ peer: Peer) throws -> AppModel {
        let model = AppModel(localCreationReply: { peer.answer($0, active: $1) },
                             now: { peer.clock.withLock { $0 } }, send: { request, _ in
            XCTAssertEqual(request, .snapshot)
            peer.refreshes.withLock { $0 += 1 }
        })
        model.background = .enabled
        model.onboarding.termsAccepted = Onboarding.termsVersion
        model.onboarding.warningAccepted = Onboarding.warningVersion
        model.onboarding.setupCompleted = true
        model.snapshot = try Wire.snapshot()
        model.mainWindow(visible: true)
        return model
    }

    private func open(_ model: AppModel, alternate: Bool = true) async throws -> Sheet {
        let click = try XCTUnwrap(model.newAssistantMenuAction)
        click({})
        let preparation = try XCTUnwrap(model.localEntry?.preparation)
        await preparation.value
        let panel = try XCTUnwrap(model.localEntry?.panel)
        let sheet = Sheet(panel: panel, lang: .en)
        sheet.draft.rename("Work")
        if alternate { sheet.draft.chooseDifferent(from: sheet.draft.display) }
        return sheet
    }

    private func lookup(_ sheet: Sheet, in model: AppModel) throws -> Task<Void, Never> {
        let draft = sheet.draft
        draft.openPicker(from: try XCTUnwrap(draft.menu), present: sheet.presentPicker)
        XCTAssertNotNil(draft.request)
        XCTAssertFalse(draft.canCreate)
        return try XCTUnwrap(model.localEntry?.pickerTask)
    }

    private func submit(_ sheet: Sheet, in model: AppModel, peer: Peer, choice: String?) async throws {
        let display = sheet.draft.display
        let work = try XCTUnwrap(sheet.create(from: display) { XCTFail() })
        XCTAssertNil(sheet.create(from: display) { XCTFail() })
        await work.value
        XCTAssertEqual(model.localEntry?.panel?.phase, .applied)
        XCTAssertNil(sheet.create(from: sheet.draft.display) { XCTFail() })
        XCTAssertEqual(peer.refreshes.withLock { $0 }, 1)
        XCTAssertEqual(peer.types.filter { $0 == Wire.create }.count, 1)
        XCTAssertEqual(Set(peer.sent.compactMap { $0["ref"] as? String }).count, peer.sent.count)
        let request = try XCTUnwrap(peer.sent.last)
        XCTAssertEqual(request["basis"] as? String, Wire.basis)
        XCTAssertEqual(request["main"] as? String, Wire.encoded(Wire.main))
        let encoded = try XCTUnwrap(request["operation"] as? String)
        let bytes = try XCTUnwrap(Data(base64Encoded: encoded))
        let id = try XCTUnwrap(JSONValue.object(bytes)?["op_id"] as? String)
        XCTAssertNotNil(UUID(uuidString: id))
        let suffix = choice.map { #","choice":{"basis":"\#(Wire.basis)","selection":\#($0)}"# } ?? ""
        let expected = Wire.header(id) + Wire.target + #","revision":41,"name":"Work","character":"ginger"\#(suffix)}"#
        XCTAssertEqual(encoded, Wire.encoded(expected))
        sheet.disappeared()
    }

    func testLocalHostOfferedRowAndOneSubmission() async throws {
        let peer = Peer()
        let model = try window(peer)
        let sheet = try await open(model)
        let draft = sheet.draft
        let first = try XCTUnwrap(draft.menu)
        XCTAssertEqual(first.hosts, [.preset, .automatic])
        draft.select(.host(.company("north")), from: first)
        XCTAssertTrue(draft.menu === first)
        XCTAssertEqual(peer.types, [Wire.prepare])
        try await lookup(sheet, in: model).value
        let listed = try XCTUnwrap(draft.menu)
        XCTAssertEqual(listed.choice, first.choice)
        XCTAssertFalse(draft.canCreate)
        XCTAssertEqual(listed.hosts, [.preset, .automatic, .company("north")])
        XCTAssertEqual(listed.listing?.rows.first?.name, "North")
        XCTAssertEqual(listed.listing?.rows.first?.degraded, true)
        draft.select(.host(.company("north")), from: listed)
        draft.select(.effort("low"), from: try XCTUnwrap(draft.menu))
        let shown = try XCTUnwrap(draft.menu)
        XCTAssertEqual(shown.choice.host, .company("north"))
        XCTAssertEqual(shown.choice.effort, "low")
        try await lookup(sheet, in: model).value
        XCTAssertEqual(draft.menu?.choice, shown.choice)
        XCTAssertEqual(draft.input.picker.current, first.choice)
        XCTAssertEqual(peer.refreshes.withLock { $0 }, 0)
        try await submit(sheet, in: model, peer: peer,
                         choice: #"{"provider":"openrouter","model":"lab/one","effort":"low","host":"north"}"#)
        XCTAssertEqual(peer.types, [Wire.prepare, Wire.hosts, Wire.hosts, Wire.create])
    }

    func testLocalHostManualIDUsesReturnedDefaultsAndOptions() async throws {
        let peer = Peer()
        let model = try window(peer)
        let sheet = try await open(model)
        let draft = sheet.draft
        draft.enterModel("bad id", from: try XCTUnwrap(draft.menu))
        draft.openPicker(from: try XCTUnwrap(draft.menu), present: sheet.presentPicker)
        XCTAssertNil(draft.request)
        draft.enterModel("lab/new", from: try XCTUnwrap(draft.menu))
        XCTAssertEqual(peer.types, [Wire.prepare])
        try await lookup(sheet, in: model).value
        XCTAssertEqual(peer.sent.last?["query"] as? String, Wire.encoded(Wire.query("lab/new")))
        let menu = try XCTUnwrap(draft.menu)
        XCTAssertNil(menu.entry)
        XCTAssertEqual(menu.model.label, "New")
        XCTAssertEqual(menu.model.efforts, ["high", "xhigh"])
        XCTAssertEqual(menu.choice, Picker.Selection(provider: "openrouter", model: "lab/new", effort: "xhigh", host: .remembered))
        XCTAssertEqual(menu.hosts, [.remembered, .automatic, .company("north")])
        draft.select(.effort("low"), from: menu)
        XCTAssertTrue(draft.menu === menu)
        draft.select(.host(.company("north")), from: menu)
        try await submit(sheet, in: model, peer: peer,
                         choice: #"{"provider":"openrouter","model":"lab/new","effort":"xhigh","host":"north"}"#)
        XCTAssertEqual(peer.types, [Wire.prepare, Wire.hosts, Wire.create])
    }

    /// Letters can come faster than the page is drawn. Each one counts, in the name and in the model.
    func testLocalHostEveryLetterCountsBeforeTheNextDrawing() async throws {
        let app = try window(Peer())
        let sheet = try await open(app)
        let draft = sheet.draft
        let name = sheet.nameText
        for typed in ["W", "Wo", "W"] {
            name.wrappedValue = typed
            XCTAssertEqual(name.wrappedValue, typed)
            XCTAssertEqual(draft.name, typed)
        }
        draft.enterModel("", from: try XCTUnwrap(draft.menu))
        let model = sheet.modelText
        for typed in ["l", "la", "lab/new", "la"] {
            model.wrappedValue = typed
            XCTAssertEqual(model.wrappedValue, typed)
            XCTAssertEqual(draft.menu?.entry, typed)
        }
        // After "Back" there is no field any more.
        draft.enterModel(nil, from: try XCTUnwrap(draft.menu))
        model.wrappedValue = "late"
        XCTAssertNotNil(draft.menu)
        XCTAssertNil(draft.menu?.entry)
        XCTAssertEqual(draft.state, .editing)
        XCTAssertNotNil(app.localEntry?.panel)
    }

    func testLocalHostWrongReplyStaleBusyAndUnavailable() async throws {
        for fault in ["missing", "type", "ref", "number", "false", "busy", "lost", "base64", "padding",
                      "oversize", "inner", "basis", "generation", "model", "metadata", "duplicate", "stale", "unavailable"] {
            let peer = Peer { answer, _ in
                var reply = answer
                let listing = Wire.listing()
                switch fault {
                case "missing": reply["hosts"] = nil
                case "type": reply["type"] = "assistant_create_result"
                case "ref": reply["ref"] = "other"
                case "number": reply["ok"] = 1
                case "false": reply["ok"] = false
                case "busy":
                    reply["ok"] = false
                    reply["hosts"] = nil
                    reply["reason"] = "busy"
                case "lost": return nil
                case "base64": reply["hosts"] = "!"
                case "padding": reply["hosts"] = Wire.encoded(listing) + "="
                case "oversize": reply["hosts"] = Data(repeating: 65, count: 20_001).base64EncodedString()
                case "inner": reply["hosts"] = Wire.encoded("{}")
                case "basis": reply["hosts"] = Wire.encoded(listing.replacingOccurrences(of: Wire.basis, with: Wire.key))
                case "generation": reply["hosts"] = Wire.encoded(listing.replacingOccurrences(of: Wire.generation, with: Wire.created))
                case "model": reply["hosts"] = Wire.encoded(Wire.listing("lab/new"))
                case "metadata": reply["hosts"] = Wire.encoded(listing.replacingOccurrences(of: "One", with: "Other"))
                case "duplicate": reply["hosts"] = Wire.encoded(listing.replacingOccurrences(of: Wire.row, with: Wire.row + "," + Wire.row))
                default: reply["hosts"] = Wire.encoded(#"{"query":\#(Wire.query("lab/one")),"failure":"\#(fault)"}"#)
                }
                return reply
            }
            let model = try window(peer)
            let sheet = try await open(model)
            let draft = sheet.draft
            draft.select(.effort("low"), from: try XCTUnwrap(draft.menu))
            XCTAssertTrue(draft.canCreate)
            let before = draft.menu?.choice
            try await lookup(sheet, in: model).value
            XCTAssertNil(draft.request, fault)
            XCTAssertTrue(draft.pickerFailed, fault)
            XCTAssertEqual(draft.menu?.choice, before, fault)
            XCTAssertNil(draft.menu?.listing, fault)
            XCTAssertFalse(draft.canCreate, fault)
            XCTAssertNil(sheet.create(from: draft.display) { XCTFail() })
            XCTAssertEqual(peer.types, [Wire.prepare, Wire.hosts], fault)
            XCTAssertEqual(peer.refreshes.withLock { $0 }, 0)
            sheet.disappeared()
        }
    }

    func testLocalHostWireBoundsAndCanonicalBytes() async throws {
        let primary = try XCTUnwrap(AssistantCreationHost.Primary(Wire.snapshot(), now: 10))
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let maximum = Data(repeating: 0x41, count: 20_000)
        let host = AssistantCreationHost(primary) { request, _ in
            XCTAssertFalse(Thread.isMainThread)
            let index = calls.withLock { count in
                count += 1
                return count
            }
            let payload: String
            switch index {
            case 1: payload = maximum.base64EncodedString()
            case 2: payload = "QR==" // Nonzero pad bits for the byte encoded as QQ==.
            case 3: payload = (maximum + Data([0x41])).base64EncodedString()
            default: payload = ""
            }
            return ["type": "assistant_create_hosts_result", "ref": request["ref"] as? String ?? "",
                    "ok": true, "hosts": payload]
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let query = Data(repeating: 0x42, count: 2048)
                XCTAssertNil(host.hosts(query: Data(), active: { true }))
                XCTAssertNil(host.hosts(query: query + Data([0x42]), active: { true }))
                XCTAssertNil(host.hosts(query: query, active: { false }))
                XCTAssertEqual(calls.withLock { $0 }, 0)
                XCTAssertEqual(host.hosts(query: query, active: { true }), maximum)
                for _ in 0..<3 { XCTAssertNil(host.hosts(query: Data([0x42]), active: { true })) }
                XCTAssertEqual(calls.withLock { $0 }, 4)
                done.resume()
            }
        }
    }

    func testLocalHostWrongManualModelAndWithdrawnChoiceNeverSubstitute() async throws {
        let attempt = OSAllocatedUnfairLock(initialState: 0)
        let peer = Peer { answer, _ in
            var reply = answer
            let index = attempt.withLock { count in
                count += 1
                return count
            }
            switch index {
            case 1: reply["hosts"] = Wire.encoded(Wire.listing())
            case 2: break
            default: reply["hosts"] = Wire.encoded(Wire.listing("lab/new").replacingOccurrences(of: Wire.row, with: ""))
            }
            return reply
        }
        let model = try window(peer)
        let sheet = try await open(model)
        let draft = sheet.draft
        draft.enterModel("lab/new", from: try XCTUnwrap(draft.menu))
        try await lookup(sheet, in: model).value
        XCTAssertTrue(draft.pickerFailed)
        XCTAssertEqual(draft.menu?.entry, "lab/new")
        XCTAssertEqual(draft.menu?.choice, draft.effectiveMain)
        XCTAssertFalse(draft.canCreate)
        try await lookup(sheet, in: model).value
        XCTAssertFalse(draft.pickerFailed)
        draft.select(.host(.company("north")), from: try XCTUnwrap(draft.menu))
        XCTAssertTrue(draft.canCreate)
        try await lookup(sheet, in: model).value
        XCTAssertTrue(draft.pickerFailed)
        XCTAssertEqual(draft.menu?.choice.host, .company("north"))
        XCTAssertFalse(draft.canCreate)
        XCTAssertEqual(peer.types, [Wire.prepare, Wire.hosts, Wire.hosts, Wire.hosts])
        sheet.disappeared()
    }

    func testLocalHostDismissalOrIdentityLossCannotDeliverToSecondSheet() async throws {
        for loss in ["dismiss", "image", "instance", "installation", "admission", "window"] {
            let first = Gate()
            let second = Gate()
            let started = OSAllocatedUnfairLock(initialState: false)
            let peer = Peer { answer, active in
                let isSecond = started.withLock { flag in
                    let previous = flag
                    flag = true
                    return previous
                }
                (isSecond ? second : first).hold()
                XCTAssertEqual(active(), isSecond, loss)
                return answer
            }
            let model = try window(peer)
            let original = model.snapshot
            let sheet = try await open(model)
            let task = try lookup(sheet, in: model)
            try await first.wait()
            defer { first.resume.signal() }
            let old = try XCTUnwrap(sheet.draft.request)
            sheet.draft.openPicker(from: try XCTUnwrap(sheet.draft.menu)) { _, _ in XCTFail("Overlapping read") }
            XCTAssertNil(sheet.create(from: sheet.draft.display) { XCTFail() })
            switch loss {
            case "dismiss": sheet.disappeared()
            case "image": model.snapshot?.owner?.image = 4
            case "instance": model.snapshot?.owner?.instanceID = String(repeating: "d", count: 32)
            case "installation": model.snapshot?.adoption?.executable = "/synthetic/other"
            case "admission": model.snapshot?.owner?.admissionOpen = false
            default: model.mainWindow(visible: false)
            }
            XCTAssertNil(model.localEntry?.panel, loss)
            XCTAssertTrue(task.isCancelled, loss)
            model.snapshot = original
            if loss == "window" { model.mainWindow(visible: true) }
            let replacement = try await open(model)
            let nextTask = try lookup(replacement, in: model)
            try await second.wait()
            defer { second.resume.signal() }
            let next = try XCTUnwrap(replacement.draft.request)
            XCTAssertEqual(next.query, old.query)
            XCTAssertFalse(next === old)
            sheet.presentPicker(next) { _, _ in XCTFail("Retired presenter") }
            first.resume.signal()
            await task.value
            XCTAssertNil(sheet.draft.menu?.listing)
            XCTAssertTrue(replacement.draft.request === next)
            XCTAssertNil(replacement.draft.menu?.listing)
            XCTAssertFalse(nextTask.isCancelled)
            second.resume.signal()
            await nextTask.value
            XCTAssertEqual(replacement.draft.menu?.listing?.rows.first?.slug, "north")
            XCTAssertEqual(peer.types, [Wire.prepare, Wire.hosts, Wire.prepare, Wire.hosts])
            XCTAssertEqual(peer.refreshes.withLock { $0 }, 0)
            replacement.disappeared()
        }
    }

    func testLocalHostLookupOutlivesAGapAndStopsWhenCancelled() async throws {
        for cancel in [false, true] {
            let gate = Gate()
            let peer = Peer { reply, active in
                gate.hold()
                XCTAssertEqual(active(), !cancel)
                return reply
            }
            let model = try window(peer)
            let sheet = try await open(model)
            let work = try lookup(sheet, in: model)
            try await gate.wait()
            if cancel { work.cancel() } else { peer.clock.withLock { $0 = 15 } }
            gate.resume.signal()
            await work.value
            XCTAssertEqual(model.localEntry?.panel == nil, cancel)
            XCTAssertNil(sheet.draft.request)
            XCTAssertEqual(sheet.draft.menu?.listing == nil, cancel)
            if cancel { XCTAssertFalse(sheet.draft.canCreate) }
            XCTAssertEqual(peer.types, [Wire.prepare, Wire.hosts])
        }
    }

    func testLocalHostInFlightDoesNotRetainWindowOrPanel() async throws {
        let gate = Gate()
        let peer = Peer { reply, active in
            gate.hold()
            XCTAssertFalse(active())
            return reply
        }
        var model: AppModel? = try window(peer)
        weak var owner = model
        var sheet: Sheet? = try await open(XCTUnwrap(model))
        weak var panel = model?.localEntry?.panel
        let work = try lookup(XCTUnwrap(sheet), in: XCTUnwrap(model))
        try await gate.wait()
        sheet = nil
        model = nil
        XCTAssertNil(owner)
        XCTAssertNil(panel)
        gate.resume.signal()
        await work.value
        XCTAssertTrue(work.isCancelled)
    }

    func testLocalHostInheritedAndDirectModelSkipLookup() async throws {
        for alternate in [false, true] {
            let peer = Peer()
            let model = try window(peer)
            let sheet = try await open(model, alternate: alternate)
            if alternate {
                sheet.draft.select(.model("lab/two"), from: try XCTUnwrap(sheet.draft.menu))
            }
            let choice = #"{"provider":"openrouter","model":"lab/two","effort":"high","host":"automatic"}"#
            try await submit(sheet, in: model, peer: peer, choice: alternate ? choice : nil)
            XCTAssertEqual(peer.types, [Wire.prepare, Wire.create])
        }
    }

    func testLocalHostExplicitPresenterStillOverridesSocket() async throws {
        let peer = Peer()
        let creation = AssistantLocalCreation(now: { 10 }) { peer.answer($0, active: $1) }
        let snapshot = try Wire.snapshot()
        var presented = 0
        let opened = await creation.prepare(snapshot: snapshot, installationID: "test", current: { (snapshot, "test") },
                                            presentPicker: { request, reply in
            presented += 1
            reply(request, .cancelled)
        }, onRefresh: { _, _ in XCTFail() }, onReconcile: { _, _ in XCTFail() })
        let panel = try XCTUnwrap(opened)
        let draft = panel.draft
        draft.chooseDifferent(from: draft.display)
        draft.openPicker(from: try XCTUnwrap(draft.menu), present: panel.presentPicker)
        XCTAssertEqual(presented, 1)
        XCTAssertNil(draft.request)
        XCTAssertFalse(draft.pickerFailed)
        XCTAssertEqual(peer.types, [Wire.prepare])
        panel.close()
    }
}
#endif
