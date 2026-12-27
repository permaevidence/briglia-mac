#if DEBUG
import Foundation
import os
import XCTest
@testable import BrigliaUI
@testable import HostKit

private typealias Object = [String: Any]
private typealias Panel = AssistantCreationPanel
private typealias Exchange = AssistantCreationExchange

private enum Wire {
    static let instance = String(repeating: "a", count: 32)
    static let key = String(repeating: "b", count: 64)
    static let basis = String(repeating: "c", count: 64)
    static let main = "00000000-0000-4000-8000-000000000001"
    static let extra = "00000000-0000-4000-8000-000000000002"
    static let created = "00000000-0000-4000-8000-000000000003"
    static let target = #"{"id":"default","generation":"\#(main)","key":"\#(key)"}"#
    static let first = #"{"id":"default","generation":"\#(main)","key":"\#(key)","character":"bree","name":"Bree","state":"working"}"#
    static let second = #"{"id":"home","generation":"\#(extra)","character":"ginger","name":"Home","state":"off"}"#

    static func directory(multi: Bool) -> String {
        let rows = multi ? first + "," + second : first
        return #"{"v":1,"complete":true,"key":"\#(key)","revision":41,"name":"My Mac","can_create":true,"entries":[\#(rows)]}"#
    }

    static func picker(host: String) -> String {
        let model = #"{"id":"company/one","label":"One","efforts":["low","high"],"default_effort":"low","host":"\#(host)","preset":"fast"}"#
        let provider = #"{"id":"openrouter","label":"Router","model":"company/one","effort":"high","models":[\#(model)]}"#
        return #"{"v":2,"computer":"\#(key)","target":\#(target),"basis":"\#(basis)","providers":[\#(provider)],"active":"openrouter"}"#
    }

    static func encoded(_ string: String) -> String { Data(string.utf8).base64EncodedString() }

    static func header(_ id: String) -> String {
        #"{"v":1,"action":"create","op_id":"\#(id)","computer":"\#(key)","target":"#
    }

    static func response(_ object: Object, multi: Bool, host: String) -> Object {
        let ref = object["ref"] as? String ?? ""
        if object["type"] as? String == "assistant_create_prepare" {
            return ["type": "assistant_create_prepare_result", "ref": ref, "ok": true,
                    "directory": encoded(directory(multi: multi)), "picker": encoded(picker(host: host))]
        }
        guard let text = object["operation"] as? String, let data = Data(base64Encoded: text),
              let operation = JSONValue.object(data), let id = operation["op_id"] as? String else {
            XCTFail("Missing operation")
            return [:]
        }
        let body = header(id) + #"{"id":"work","generation":"\#(created)"},"code":"applied","revision":42}"#
        return ["type": "assistant_create_result", "ref": ref, "ok": true, "result": encoded(body)]
    }
}

@MainActor
private final class Window {
    var status: Snapshot
    var scope = "local-install"
    var refreshed: [Exchange.Request] = []
    var reconciled: [Exchange.Request] = []
    private let requests = OSAllocatedUnfairLock(initialState: [Data]())
    var sent: [Object] { requests.withLock { $0 }.compactMap { JSONValue.object($0) } }

    init(multi: Bool = false) throws {
        var s = Snapshot.empty(at: 100)
        s.starter = "starter"
        s.pass = 5
        s.begun = 5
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
        var owner: Object = [
            "instance_id": Wire.instance, "pid": 88, "start_time": 50, "image": 3, "host_api": 1,
            "owner": ["kind": "host", "tty": false] as Object, "task": ["active": true],
            "intent_counter": 4, "data_root": "/synthetic/data", "mode": "full", "admission": "open"
        ]
        if multi {
            owner["assistants"] = ["runner_api": 1, "registry": true, "has_extras": true,
                                   "main_generation": Wire.main, "supervisor": true] as Object
            let row = Snapshot.Extras.Row(profile: "home", generation: Wire.extra, enabled: false,
                                          state: "disabled", canRetry: false)
            s.extras = .init(state: .running, ownedSupervisor: true, rows: [row], revision: Wire.instance)
        }
        s.owner = try XCTUnwrap(OwnerStatus.decode(owner))
        status = s
    }

    func open(host: String = "default",
              alter: @escaping @Sendable (Object, @Sendable () -> Bool) -> Object? = { reply, _ in reply }) async -> Panel? {
        let connection = AssistantLocalCreation(now: { 10 }) { [requests, multi = status.extras != nil] object, active in
            XCTAssertFalse(Thread.isMainThread)
            guard active(), let bytes = try? JSONSerialization.data(withJSONObject: object) else { return nil }
            requests.withLock { $0.append(bytes) }
            return alter(Wire.response(object, multi: multi, host: host), active)
        }
        return await connection.prepare(snapshot: status, installationID: scope, current: { [weak self] in
            guard let self else { return nil }
            return (self.status, self.scope)
        }, presentPicker: { _, _ in XCTFail("Unexpected picker") },
           onRefresh: { [weak self] _, operation in self?.refreshed.append(operation) },
           onReconcile: { [weak self] _, operation in self?.reconciled.append(operation) })
    }
}

private final class Pause: Sendable {
    let entered = XCTestExpectation(description: "Worker at request")
    let resume = DispatchSemaphore(value: 0)

    func hold() {
        entered.fulfill()
        XCTAssertEqual(resume.wait(timeout: .now() + 40), .success)
    }

    func wait() async {
        let outcome = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
        XCTAssertEqual(outcome, .completed)
    }
}

@MainActor
final class AssistantLocalCreationTests: XCTestCase {
    private func submit(_ panel: Panel) throws -> Task<Void, Never> {
        let sheet = AssistantCreationSheet(panel: panel, lang: .en)
        return try XCTUnwrap(sheet.create(from: sheet.draft.display) { XCTFail("Unexpected dismissal") })
    }

    func testLocalCreationSoloAndMultipleSendDisplayedMainAndExactOperation() async throws {
        for host in ["default", "automatic", "remembered", "company"] {
            let multi = host != "default"
            let window = try Window(multi: multi)
            let opened = await window.open(host: host)
            let panel = try XCTUnwrap(opened)
            let draft = panel.draft
            XCTAssertEqual(draft.input.grid.installationID, window.scope)
            XCTAssertEqual(draft.input.grid.computer, "My Mac")
            XCTAssertEqual(draft.freeCharacters.count, multi ? 6 : 7)
            XCTAssertEqual(window.sent.count, 1)
            draft.rename("Work")
            var choice = ""
            if multi {
                draft.chooseDifferent(from: draft.display)
                draft.select(.effort("low"), from: try XCTUnwrap(draft.menu))
                choice = #","choice":{"basis":"\#(Wire.basis)","selection":{"provider":"openrouter","model":"company/one","effort":"low","host":"\#(host)"}}"#
            }
            try await submit(panel).value
            XCTAssertEqual(panel.phase, .applied)
            XCTAssertEqual(window.refreshed.count, 1)
            XCTAssertTrue(window.reconciled.isEmpty)
            let operation = try XCTUnwrap(window.refreshed.first)
            let character = multi ? "tofu" : "ginger"
            let expected = Wire.header(operation.operationID.uuidString) + Wire.target +
                #","revision":41,"name":"Work","character":"\#(character)"\#(choice)}"#
            XCTAssertEqual(operation.input, Data(expected.utf8))
            let sent = window.sent
            XCTAssertEqual(sent.count, 2)
            let preparation = try XCTUnwrap(sent.first)
            let creation = try XCTUnwrap(sent.last)
            XCTAssertEqual(Set(preparation.keys), ["type", "ref", "instance_id", "image"])
            XCTAssertEqual(Set(creation.keys), ["type", "ref", "instance_id", "image", "operation", "basis", "main"])
            XCTAssertEqual(preparation["type"] as? String, "assistant_create_prepare")
            XCTAssertEqual(creation["type"] as? String, "assistant_create")
            XCTAssertNotEqual(preparation["ref"] as? String, creation["ref"] as? String)
            for request in sent {
                let ref = try XCTUnwrap(request["ref"] as? String)
                XCTAssertTrue(JSONValue.matches(ref, "^[a-zA-Z0-9._-]{1,64}$"))
                XCTAssertEqual(request["instance_id"] as? String, Wire.instance)
                XCTAssertEqual(JSONValue.int(request["image"]), 3)
            }
            let main = #"{"provider":"openrouter","model":"company/one","effort":"high","host":"\#(host)"}"#
            XCTAssertEqual(creation["main"] as? String, Wire.encoded(main))
            XCTAssertEqual(creation["basis"] as? String, Wire.basis)
            XCTAssertEqual(creation["operation"] as? String, operation.input.base64EncodedString())
            XCTAssertNil(panel.create(from: draft.display))
            panel.close()
        }
    }

    func testLocalCreationNonRouterMainAndCorrelatedRefusal() async throws {
        let window = try Window()
        let opened = await window.open { response, _ in
            var reply = response
            if let result = response["result"] as? String, let data = Data(base64Encoded: result),
               let id = JSONValue.object(data)?["op_id"] as? String {
                reply["result"] = Wire.encoded(Wire.header(id) + Wire.target + #","code":"name_taken"}"#)
            } else {
                let picker = Wire.picker(host: "default")
                    .replacingOccurrences(of: "openrouter", with: "openai")
                    .replacingOccurrences(of: #","host":"default","preset":"fast""#, with: "")
                reply["picker"] = Wire.encoded(picker)
            }
            return reply
        }
        let panel = try XCTUnwrap(opened)
        try await submit(panel).value
        XCTAssertEqual(panel.phase, .refused(.nameTaken))
        let main = #"{"provider":"openai","model":"company/one","effort":"high"}"#
        XCTAssertEqual(window.sent.last?["main"] as? String, Wire.encoded(main))
        XCTAssertEqual(window.refreshed.count, 1)
        XCTAssertTrue(window.reconciled.isEmpty)
    }

    func testLocalCreationRejectsWrongPrimaryAndIneligibleWindow() async throws {
        let changes: [(inout Snapshot) -> Void] = [
            { $0.owner?.ownerKind = "terminal_chat" }, { $0.ownerIsOwnChild = false },
            { $0.ownerParentedHere = nil }, { $0.adoption?.hostedConsent = false },
            { $0.owner?.admissionOpen = false }, { $0.owner?.image = nil },
            { $0.owner?.dataRoot = "/elsewhere" }, { $0.shuttingDown = true },
            { $0.engineSubmissionID = "updating" }, { $0.ownerObservedAt = 1 },
            { $0.owner?.updates = OwnerUpdates.parse(["schema": 1, "active": "unknown"] as Object) }
        ]
        for change in changes {
            let window = try Window()
            change(&window.status)
            let panel = await window.open()
            XCTAssertNil(panel)
            XCTAssertTrue(window.sent.isEmpty)
        }
    }

    func testLocalCreationLegacyAndMalformedPreparation() async throws {
        let directory = Wire.directory(multi: true)
        let picker = Wire.picker(host: "default")
        let replacements = [
            (#""v":1"#, #""v":true"#), (#""complete":true"#, #""complete":1"#),
            (#""can_create":true"#, #""can_create":false"#), (#""entries""#, #""reason":"busy","entries""#),
            (#""revision":41"#, #""revision":41,"revision":41"#), (#""revision":41"#, #""revision":1.0"#),
            (Wire.first, Wire.first.replacingOccurrences(of: Wire.key, with: Wire.basis)),
            (Wire.first, Wire.first.replacingOccurrences(of: #","key":"\#(Wire.key)""#, with: "")),
            (Wire.second, Wire.second.replacingOccurrences(of: #""state""#, with: #""key":"\#(Wire.key)","state""#)),
            ("Home", "BREE"), (Wire.extra, Wire.main), ("default", "other")
        ]
        var malformed = replacements.map { ("directory", Wire.encoded(directory.replacingOccurrences(of: $0.0, with: $0.1))) }
        malformed += [("picker", Wire.encoded(picker.replacingOccurrences(of: Wire.main, with: Wire.extra))),
                      ("picker", Wire.encoded(picker.replacingOccurrences(of: Wire.key, with: Wire.basis))),
                      ("directory", Wire.encoded(directory) + "="), ("type", "nack"), ("ref", "other")]
        for (field, value) in malformed {
            let window = try Window(multi: true)
            let panel = await window.open { response, _ in
                var invalid = response
                invalid[field] = value
                return invalid
            }
            XCTAssertNil(panel, field)
            XCTAssertEqual(window.sent.count, 1)
        }
    }

    func testLocalCreationWithTheAnswersOfANewerCLI() async throws {
        let window = try Window(multi: true)
        let opened = await window.open(host: "automatic") { response, _ in
            var reply = response
            reply["served_by"] = ["name": "newer"]
            if reply["directory"] != nil {
                let row = Wire.second.replacingOccurrences(of: "ginger", with: "otter")
                    .replacingOccurrences(of: #""state":""#, with: #""tags":[{"a":[1]}],"state":"half-"#)
                reply["directory"] = Wire.encoded(Wire.directory(multi: true).replacingOccurrences(of: Wire.second, with: row)
                    .replacingOccurrences(of: #""entries""#, with: #""limit":8,"entries""#))
            }
            return reply
        }
        let panel = try XCTUnwrap(opened)
        // The other assistant's character is not one of these.
        XCTAssertEqual(panel.draft.freeCharacters, [.ginger, .tofu, .domino, .rigatoni, .hugo, .mango, .verdi])
        try await submit(panel).value
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertEqual(window.refreshed.count, 1)
    }

    func testLocalCreationScopeChangeAndCancellationDuringPrepare() async throws {
        for cancel in [false, true] {
            let window = try Window()
            let pause = Pause()
            let opening = Task { @MainActor in
                await window.open { response, active in
                    pause.hold()
                    if cancel { XCTAssertFalse(active()) }
                    return response
                }
            }
            await pause.wait()
            if cancel { opening.cancel() } else { window.status.owner?.instanceID = String(repeating: "d", count: 32) }
            pause.resume.signal()
            let panel = await opening.value
            XCTAssertNil(panel)
            XCTAssertEqual(window.sent.count, 1)
        }
    }

    func testLocalCreationImageReplacementPreventsSubmission() async throws {
        let window = try Window()
        let opened = await window.open()
        let panel = try XCTUnwrap(opened)
        window.status.owner?.image = 4
        panel.revalidate()
        XCTAssertEqual(panel.phase, .unavailable)
        XCTAssertNil(panel.create(from: panel.draft.display))
        XCTAssertEqual(window.sent.count, 1)
    }

    func testLocalCreationRetirementAndScopeChangeDiscardLateSuccess() async throws {
        for action in ["close", "cancel", "scope"] {
            let window = try Window()
            let pause = Pause()
            let opened = await window.open { reply, active in
                if reply["result"] != nil {
                    pause.hold()
                    if action == "close" { XCTAssertFalse(active()) }
                }
                return reply
            }
            let panel = try XCTUnwrap(opened)
            let work = try submit(panel)
            await pause.wait()
            switch action {
            case "close": panel.close()
            case "cancel": work.cancel()
            default: window.scope = "replacement"
            }
            pause.resume.signal()
            await work.value
            XCTAssertEqual(panel.phase, action == "close" ? .closed : .unconfirmed)
            XCTAssertEqual(window.reconciled.count, 1)
            XCTAssertTrue(window.refreshed.isEmpty)
        }
    }

    func testLocalCreationLostLegacyOrMalformedResultReconcilesOriginalOnce() async throws {
        for field in ["lost", "ok", "number", "ref", "type", "result", "oversize", "inner"] {
            let window = try Window()
            let opened = await window.open { reply, _ in
                guard reply["result"] != nil else { return reply }
                var broken = reply
                switch field {
                case "lost": return nil
                case "ok": broken["ok"] = false
                case "number": broken["ok"] = 1
                case "ref": broken["ref"] = "other"
                case "type": broken["type"] = "ack"
                case "oversize": broken["result"] = Data(repeating: 65, count: 4097).base64EncodedString()
                case "inner": broken["result"] = Wire.encoded("{}")
                default: broken["result"] = "!"
                }
                return broken
            }
            let panel = try XCTUnwrap(opened)
            try await submit(panel).value
            XCTAssertEqual(panel.phase, .unconfirmed, field)
            XCTAssertNil(panel.create(from: panel.draft.display))
            panel.close()
            XCTAssertTrue(window.refreshed.isEmpty)
            XCTAssertEqual(window.reconciled.count, 1)
            XCTAssertEqual(window.sent.count, 2)
            XCTAssertEqual(window.sent.last?["operation"] as? String, window.reconciled.first?.input.base64EncodedString())
        }
    }
}
#endif
