#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import BrigliaUI
@testable import HostKit

/// The published order and the host's own checked directory agree.
private enum ChatDirectory {
    typealias Object = [String: Any]
    static let main = "00000000-0000-4000-8000-000000000001"
    static let extra = "00000000-0000-4000-8000-000000000002"
    static let hash = String(repeating: "ab", count: 20)
    static let primary = String(repeating: "a", count: 32)
    static let worker = String(repeating: "b", count: 32)
    static let key = String(repeating: "c", count: 64)
    static let basis = String(repeating: "d", count: 64)

    static func reply(_ request: Object, active: @Sendable () -> Bool) -> Object? {
        guard active(), let type = request["type"] as? String, let ref = request["ref"] as? String else { return nil }
        if type == "host_status" {
            return ["type": "host_status_result", "ref": ref, "ok": true, "mode": "full", "host_api": 1,
                    "owner": ["kind": "supervised", "tty": false] as Object, "admission": "open",
                    "instance_id": worker, "pid": 92, "start_time": 70, "image": 7,
                    "data_root": "/synthetic/data/profiles/home"]
        }
        let first = #"{"id":"default","generation":"\#(main)","key":"\#(key)"}"#
        let second = #"{"id":"home","generation":"\#(extra)"}"#
        let desk = String(first.dropLast()) + #","name":"Desk","character":"bree","state":"free"}"#
        let home = String(second.dropLast()) + #","name":"Home","character":"ginger","state":"free"}"#
        let directory = #"{"v":1,"complete":true,"key":"\#(key)","revision":41,"name":"Mac","can_create":true,"entries":[\#(desk),\#(home)]}"#
        let target = request["instance_id"] as? String == worker ? second : first
        let model = #"{"id":"mini","label":"Small","efforts":["low","high"],"default_effort":"low"}"#
        let provider = #"{"id":"openai","label":"Plain","model":"mini","effort":"low","models":[\#(model)]}"#
        let menu = #"{"v":2,"computer":"\#(key)","target":\#(target),"basis":"\#(basis)","providers":[\#(provider)],"active":"openai"}"#
        var result: Object = ["type": type + "_result", "ref": ref, "ok": true]
        if type == "assistant_picker_read" {
            result["result"] = Data(menu.utf8).base64EncodedString()
        } else {
            result["directory"] = Data(directory.utf8).base64EncodedString()
            if type == "assistant_create_prepare" { result["picker"] = Data(menu.utf8).base64EncodedString() }
        }
        return result
    }

    @MainActor static func install(in app: AppModel) throws -> [AssistantTarget] {
        let adoption = Snapshot.AdoptionFacts(executable: "/synthetic/bin/engine", dataRoot: "/synthetic/data",
                                              hostedConsent: true, hostedEstablished: true, permissionsPassed: "full", cliVersion: "1.0")
        var s = Snapshot.empty(at: 1000)
        s.starter = "starter"
        s.pass = 1
        s.begun = 1
        s.observed = true
        s.adoptionAbsent = false
        s.adoption = adoption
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
            "instance_id": primary, "pid": 88, "start_time": 50, "image": 3, "host_api": 1,
            "owner": ["kind": "host", "tty": false] as Object, "task": ["active": false],
            "intent_counter": 4, "data_root": adoption.dataRoot, "mode": "full", "admission": "open",
            "capabilities": ["unified_updates"],
            "updates": ["schema": 1, "managed": true, "generation": 4, "host_report_at": 999,
                        "executable": adoption.executable, "active": NSNull()] as Object,
            "assistants": ["runner_api": 1, "registry": true, "has_extras": true,
                           "main_generation": main, "supervisor": true] as Object
        ]))
        var row = Snapshot.Extras.Row(profile: "home", generation: extra, enabled: true, state: "running", canRetry: false)
        row.workerDigest = Snapshot.Extras.Row.digest(profile: "home", generation: extra, instance: worker, fingerprint: hash)
        s.extras = .init(state: .running, ownedSupervisor: true, rows: [row], revision: primary)
        s.displayActivity = AssistantDisplayActivity(["schema": 1, "main_generation": main, "revision": 41,
            "extras": [["id": "home", "generation": extra, "state": "free"]]] as Object)
        app.snapshot = s
        let publication = try XCTUnwrap(app.reserveWindowDisplay())
        XCTAssertTrue(publication.bindDisplayOnly(adoptedExecutable: adoption.executable, expectedCDHash: hash,
                                                  installationID: main, computer: "Mac"))
        let members = [["id": "default", "generation": main, "name_b64": "RGVzaw==", "character": "bree"],
                       ["id": "home", "generation": extra, "name_b64": "SG9tZQ==", "character": "ginger", "ai_b64": "U21hbGw="]]
        let object: Object = ["ok": true, "schema": 1, "revision": 41, "members": members, "responder_cdhash": hash]
        let bytes = try JSONSerialization.data(withJSONObject: object) + Data([10])
        let finish = try XCTUnwrap(publication.nextDisplayRead())
        XCTAssertTrue(finish(.init(executable: adoption.executable, processCDHash: hash, profileID: "default",
                                   arguments: AssistantDisplayRoster.arguments, input: nil, status: 0, output: bytes),
                             .init(adoption: adoption, installationID: main, installedCDHash: hash)))
        let rows = try XCTUnwrap(app.assistantGridInput?.snapshot.rows)
        return rows.map(\.id)
    }
}

@MainActor
final class LiveChatManagementTests: XCTestCase {
    func testAStatusWithNothingNewDoesNotDrawTheWindow() throws {
        let app = AppModel(localCreationReply: { ChatDirectory.reply($0, active: $1) }, now: { 10 }, send: { _, _ in })
        app.onboarding.termsAccepted = Onboarding.termsVersion
        app.onboarding.warningAccepted = Onboarding.warningVersion
        app.onboarding.setupCompleted = true
        app.background = .enabled
        let w = try LiveChatFixture(app)
        defer { w.close() }
        let first = try AssistantServer("Desk", generation: ChatDirectory.main)
        let second = try AssistantServer("Home", profile: "home", generation: ChatDirectory.extra)
        app.followChatForTesting([ChatDirectory.main: try XCTUnwrap(first.member.endpoint),
                                  ChatDirectory.extra: try XCTUnwrap(second.member.endpoint)])
        let ids = try ChatDirectory.install(in: app)
        try first.hello(["From the desk"])
        try second.hello(["From home"])
        try w.until { w.text().contains("From the desk") && w.text().contains("From home") }
        w.settle(0.5)

        let drawn = ChatWindowView.drawings, told = w.chat.changes
        for _ in 1...5 {
            app.snapshot = app.snapshot
            w.settle(0.05)
        }
        XCTAssertEqual(ChatWindowView.drawings, drawn)
        XCTAssertEqual(w.chat.changes, told)
        // What is pressed afterwards still works.
        try w.press("Choose AI")
        try w.until { w.window.attachedSheet != nil && app.localEntry?.picker?.panel != nil }
        app.localEntry?.picker?.close()
        try w.until { w.window.attachedSheet == nil }

        // Written and taken out again before the window was drawn. It shows
        // what it showed before, but the text has to leave the editor.
        w.settle(0.3)
        let editor = try XCTUnwrap(w.views(ChatTextView.self).first)
        editor.insertText("Gone", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(w.screen.draft, "Gone")
        w.send(.input(w.screen.selected, .edit("")))
        try w.until { editor.string.isEmpty }

        // Written and sent at once.
        editor.insertText("Quick", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(w.screen.draft, "Quick")
        editor.submit?("Quick")
        XCTAssertEqual(w.screen.draft, "")
        app.snapshot = app.snapshot
        try w.until { editor.string.isEmpty }
        try w.until { w.text().contains("Quick") }
        try w.until { first.hasRequest }
        XCTAssertEqual(try first.readRequest()["text"] as? String, "Quick")

        // A message that comes in is drawn, and so is a new name in the list.
        try first.line(first.message("Something new"))
        try w.until { w.text().contains("Something new") }
        XCTAssertGreaterThan(ChatWindowView.drawings, drawn)
        XCTAssertEqual(w.screen.assistants.map(\.id), ids)
    }

    func testCreationSettingsDeletionAndBothAISheetsOpenAndClose() throws {
        let app = AppModel(localCreationReply: { ChatDirectory.reply($0, active: $1) }, now: { 10 }, send: { _, _ in })
        app.onboarding.termsAccepted = Onboarding.termsVersion
        app.onboarding.warningAccepted = Onboarding.warningVersion
        app.onboarding.setupCompleted = true
        app.background = .enabled
        let w = try LiveChatFixture(app)
        defer { w.close() }
        let first = try AssistantServer("Desk", generation: ChatDirectory.main)
        let second = try AssistantServer("Home", profile: "home", generation: ChatDirectory.extra)
        app.followChatForTesting([ChatDirectory.main: try XCTUnwrap(first.member.endpoint),
                                  ChatDirectory.extra: try XCTUnwrap(second.member.endpoint)])
        let ids = try ChatDirectory.install(in: app)
        try first.hello(["From the desk"])
        try second.hello(["From home"])
        try w.until { w.text().contains("From the desk") && w.text().contains("From home") }
        XCTAssertEqual(w.screen.assistants.map(\.id), ids)
        w.send(.select(ids[1]))
        XCTAssertEqual(w.screen.ai, "Small")
        w.settle()
        try w.press("New assistant")
        try w.until { w.window.attachedSheet != nil && app.localEntry?.panel != nil }
        XCTAssertTrue(try XCTUnwrap(app.localEntry?.panel).close())
        try w.until { w.window.attachedSheet == nil }
        for id in ids {
            w.send(.select(id))
            w.settle()
            w.send(.assistantSettings(id))
            try w.until { w.window.attachedSheet != nil && app.localEntry?.deletion?.phase == .review }
            let panel = try XCTUnwrap(app.localEntry?.deletion)
            XCTAssertEqual(panel.row.id, id)
            XCTAssertEqual(panel.canDelete, id != ids[0])
            panel.close()
            try w.until { w.window.attachedSheet == nil }
            w.settle()
            try w.press("Choose AI")
            try w.until { w.window.attachedSheet != nil && app.localEntry?.picker?.panel != nil }
            XCTAssertEqual(app.localEntry?.picker?.row?.id, id)
            app.localEntry?.picker?.close()
            try w.until { w.window.attachedSheet == nil }
        }
        w.send(.select(ids[0]))
        w.settle()
        w.send(.delete(ids[1]))
        try w.until { w.window.attachedSheet != nil && app.localEntry?.deletion?.phase == .review }
        XCTAssertEqual(app.localEntry?.deletion?.row.id, ids[1])
        app.localEntry?.deletion?.close()
        try w.until { w.window.attachedSheet == nil }
        w.window.orderOut(nil)
        app.mainWindow(visible: false)
        try second.line(second.message("While closed"))
        try w.until { w.screen.assistants.last?.unread == .count(1) }
        app.mainWindow(visible: true)
        w.window.makeKeyAndOrderFront(nil)
        w.send(.select(ids[1]))
        try w.until { w.text().contains("While closed") }
        XCTAssertFalse(first.hasConnection || second.hasConnection)
    }
}
#endif
