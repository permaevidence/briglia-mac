#if DEBUG
import AppKit
import Foundation
import os
import StarterCore
import XCTest
@testable import BrigliaUI
@testable import HostKit

private final class DeleteWire: Sendable {
    typealias Object = [String: Any]
    static let prepare = "assistant_delete_prepare"
    static let submit = "assistant_delete"
    static let edit = "assistant_edit"
    static let key = String(repeating: "b", count: 64)
    static let extraKey = String(repeating: "c", count: 64)
    static let instance = String(repeating: "a", count: 32)
    static let computer = "Mac {name} %d"
    static let name = "Cafe\u{301}  / \"%s\" {name}"
    static let hash = String(repeating: "ab", count: 20)
    let count: Int
    let keyed: Bool
    /// The last one's character, when it is one that this app does not know.
    let slug: String?
    let executable: String
    let dataRoot: String
    let change: @Sendable (Int, String) -> String?
    let sent = OSAllocatedUnfairLock(initialState: [String]())
    let edits = OSAllocatedUnfairLock(initialState: [String]())
    /// What the last directory said. A deletion has to carry exactly this.
    private let told = OSAllocatedUnfairLock(initialState: (revision: 41, name: DeleteWire.name))

    init(count: Int = 2, keyed: Bool = false, slug: String? = nil,
         executable: String = "/synthetic/bin/engine", dataRoot: String = "/synthetic/data",
         change: @escaping @Sendable (Int, String) -> String? = { _, value in value }) {
        self.count = count
        self.keyed = keyed
        self.slug = slug
        self.executable = executable
        self.dataRoot = dataRoot
        self.change = change
    }

    func generation(_ i: Int) -> String { "00000000-0000-4000-8000-00000000000\(i)" }
    func id(_ i: Int) -> String { i == 0 ? "default" : "extra-\(i)" }
    func name(_ i: Int) -> String { i == count - 1 ? Self.name : "Desk \(i)" }
    func character(_ i: Int) -> String {
        i == count - 1 ? slug ?? AssistantCharacter.allCases[i].rawValue : AssistantCharacter.allCases[i].rawValue
    }

    func snapshot(revision: Int = 41) throws -> Snapshot {
        var s = Snapshot.empty(at: 1000)
        s.starter = "starter"
        s.pass = 1
        s.begun = 1
        s.observed = true
        s.adoptionAbsent = false
        s.adoption = .init(executable: executable, dataRoot: dataRoot,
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
            "owner": ["kind": "host", "tty": false] as Object, "task": ["active": true],
            "intent_counter": 4, "data_root": dataRoot, "mode": "full", "admission": "open",
            "capabilities": ["unified_updates"],
            "updates": ["schema": 1, "managed": true, "generation": 4, "host_report_at": 999,
                        "executable": executable, "active": NSNull()] as Object,
            "assistants": ["runner_api": 1, "registry": true, "has_extras": true,
                           "main_generation": generation(0), "supervisor": true] as Object
        ]))
        let rows = (1..<count).map {
            Snapshot.Extras.Row(profile: id($0), generation: generation($0), enabled: true, state: "running", canRetry: false)
        }
        s.extras = .init(state: .running, ownedSupervisor: true, rows: rows, revision: Self.instance)
        s.displayActivity = AssistantDisplayActivity([
            "schema": 1, "main_generation": generation(0), "revision": revision,
            "extras": rows.map { ["id": $0.profile, "generation": $0.generation, "state": "working"] }
        ] as Object)
        XCTAssertEqual(s.displayActivity(at: 10)?.revision, revision)
        return s
    }

    @MainActor
    func publish(_ model: AppModel, automatic: Bool = true, revision: Int = 41, again: Bool = false) throws {
        let owner = try XCTUnwrap(automatic ? model.reserveWindowDisplay() : model.beginAssistantGrid())
        let adoption = try XCTUnwrap(model.snapshot?.adoption)
        if !again {
            XCTAssertTrue(owner.bindDisplayOnly(adoptedExecutable: adoption.executable, expectedCDHash: Self.hash,
                                                installationID: generation(0), computer: "This Mac"))
        }
        let output = try list(revision: revision)
        let finish = try XCTUnwrap(owner.nextDisplayRead())
        XCTAssertTrue(finish(.init(executable: adoption.executable, processCDHash: Self.hash, profileID: "default",
                                   arguments: AssistantDisplayRoster.arguments, input: nil, status: 0, output: output),
                             .init(adoption: adoption, installationID: generation(0), installedCDHash: Self.hash)))
    }

    private func list(revision: Int = 41) throws -> Data {
        let members = (0..<count).map { i in
            ["character": character(i), "generation": generation(i), "id": id(i),
             "name_b64": Data(name(i).utf8).base64EncodedString()]
        }
        return try line(["members": members, "ok": true, "responder_cdhash": Self.hash, "revision": revision, "schema": 1])
    }

    private func line(_ object: Object) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) + [10]
    }

    /// The window's own read of the list: what Briglia's program answers to its two questions.
    func answer(_ call: AssistantDisplayCapture.Call, admit: (String?) -> Bool) -> (status: Int32, output: Data)? {
        guard call.executable == executable, admit(Self.hash) else { return nil }
        let asked = call.arguments == AssistantDisplayRoster.arguments
        if !asked { XCTAssertEqual(call.arguments, ["setup-api", "discover"]) }
        let found: Object = ["ok": true, "host_api": 1, "data_root": dataRoot, "responder_cdhash": Self.hash,
                             "assistants": ["display_roster_api": 1, "registry": true, "runner_api": 1, "has_extras": true,
                                            "main_generation": generation(0)] as Object]
        guard let output = try? asked ? list() : line(found) else { return nil }
        return (0, output)
    }

    private func directory() throws -> String {
        let rows = (0..<count).map { i in
            var row = ["id": id(i), "generation": generation(i), "character": character(i),
                       "name": name(i), "state": "working"]
            if i == 0 { row["key"] = Self.key }
            if keyed && i == count - 1 { row["key"] = Self.extraKey }
            return row
        }
        var body: Object = ["v": 1, "complete": true, "key": Self.key, "revision": 41,
                            "name": Self.computer, "can_create": count < 8, "entries": rows]
        if count == 8 { body["reason"] = "full" }
        return String(decoding: try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes, .sortedKeys]),
                      as: UTF8.self)
    }

    func target(_ i: Int) -> String {
        let key = i == 0 ? #","key":"\#(Self.key)""# : keyed ? #","key":"\#(Self.extraKey)""# : ""
        return #"{"id":"\#(id(i))","generation":"\#(generation(i))"\#(key)}"#
    }

    func reply(_ request: Object, active: @Sendable () -> Bool) -> Object? {
        XCTAssertFalse(Thread.isMainThread)
        guard active(), let type = request["type"] as? String, let ref = request["ref"] as? String else { return nil }
        let call = sent.withLock { $0.append(type); return $0.count }
        XCTAssertEqual(request["instance_id"] as? String, Self.instance)
        XCTAssertEqual(JSONValue.int(request["image"]), 3)
        var response: Object = ["type": type + "_result", "ref": ref, "ok": true]
        let payload: String
        if type == Self.prepare {
            XCTAssertEqual(request.count, 4)
            guard let directory = try? directory() else { return nil }
            payload = directory
        } else if type == Self.edit {
            guard let encoded = request["operation"] as? String, let bytes = Data(base64Encoded: encoded),
                  let operation = JSONValue.object(bytes), let op = operation["op_id"] as? String,
                  let row = operation["target"] as? Object else { XCTFail("Missing operation"); return nil }
            edits.withLock { $0.append(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: op, with: "OP")) }
            let target = row["id"] as? String == "default" ? target(0) : target(count - 1)
            payload = #"{"v":1,"action":"edit","op_id":"\#(op)","computer":"\#(Self.key)","target":\#(target),"code":"applied","revision":42}"#
        } else {
            XCTAssertEqual(type, Self.submit)
            XCTAssertEqual(request.count, 5)
            guard let encoded = request["operation"] as? String, let bytes = Data(base64Encoded: encoded),
                  let operation = JSONValue.object(bytes), let op = operation["op_id"] as? String,
                  UUID(uuidString: op)?.uuidString == op else { XCTFail("Missing operation"); return nil }
            XCTAssertEqual(encoded, bytes.base64EncodedString())
            XCTAssertLessThanOrEqual(bytes.count, 4096)
            let i = count - 1
            var target = #"{"id":"\#(id(i))","generation":"\#(generation(i))""#
            if keyed { target += #","key":"\#(Self.extraKey)""# }
            let prefix = #"{"v":1,"action":"delete","op_id":"\#(op)","computer":"\#(Self.key)","target":\#(target)}"#
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let told = self.told.withLock { $0 }
            guard let quoted = try? encoder.encode(told.name) else { return nil }
            let expected = prefix + #","revision":\#(told.revision),"confirmed_name":\#(String(decoding: quoted, as: UTF8.self))}"#
            XCTAssertEqual(bytes, Data(expected.utf8))
            payload = prefix + #","code":"applied","revision":43}"#
        }
        guard let changed = change(call, payload) else { return nil }
        if type == Self.prepare, let list = JSONValue.object(Data(changed.utf8)), let number = JSONValue.int(list["revision"]),
           let row = (list["entries"] as? [Object])?.first(where: { $0["id"] as? String == id(count - 1) }),
           let name = row["name"] as? String {
            told.withLock { $0 = (number, name) }
        }
        if changed.hasPrefix("error:") {
            return ["type": type + "_result", "ref": ref, "ok": false, "error": String(changed.dropFirst(6))]
        }
        if changed == "wrong-ref" { response["ref"] = "wrong" }
        if changed == "picker" { response["picker"] = "unexpected" }
        if changed == "numeric-ok" { response["ok"] = 1 }
        let raw = ["wrong-ref", "picker", "numeric-ok"].contains(changed) ? payload : changed
        response[type == Self.prepare ? "directory" : "result"] = Data(raw.utf8).base64EncodedString()
        return response
    }
}

@MainActor
private final class DeleteWindow {
    let model: AppModel
    let wire: DeleteWire
    let clock = OSAllocatedUnfairLock(initialState: 10.0)
    private(set) var prompts = 0
    private(set) var cancellations = 0
    private(set) var finish: (@MainActor @Sendable (Bool) -> Void)?
    private(set) var refreshes = 0
    private(set) var answer: ((HostReply?) -> Void)?
    private final class Read { weak var window: DeleteWindow? }

    /// `origin`: the window reads the list by itself, from this record of the app. Otherwise it is given one.
    init(_ wire: DeleteWire = DeleteWire(), automatic: Bool = true, revision: Int = 41,
         origin: (@Sendable () -> (any AssistantDisplayRead.Origin)?)? = nil, unsaved: String? = nil) throws {
        self.wire = wire
        let read = Read()
        model = AppModel(localCreationReply: { wire.reply($0, active: $1) }, now: { [clock] in clock.withLock { $0 } },
                         send: { request, reply in
            if request == .probeAccess { reply(nil); return }
            XCTAssertEqual(request, .snapshot)
            read.window?.refreshes += 1
            read.window?.answer = reply
        })
        read.window = self
        model.localEntry?.testingAuthentication = { [weak self] _, finish in
            self?.prompts += 1
            self?.finish = finish
            return { [weak self] in self?.cancellations += 1 }
        }
        model.background = .enabled
        model.onboarding.termsAccepted = Onboarding.termsVersion
        model.onboarding.warningAccepted = Onboarding.warningVersion
        model.onboarding.setupCompleted = true
        var first = try wire.snapshot()
        first.adoption?.unconfirmedPromotionFrom = unsaved
        model.snapshot = first
        if let origin {
            model.enableWindowDisplayForTesting(acquire: origin, capture: { wire.answer($0, admit: $1) })
        }
        model.mainWindow(visible: true)
        if origin == nil { try wire.publish(model, automatic: automatic, revision: revision) }
    }

    var sent: [String] { wire.sent.withLock { $0 } }
    var view: MainWindowView {
        MainWindowView(face: model.face, lang: model.lang, model: model, assistants: model.assistantGridInput)
    }

    func open(_ index: Int? = nil) async throws -> AssistantLocalDeletion {
        let gear = try XCTUnwrap(view.tiles?.localSettings[index ?? wire.count - 1])
        gear()
        gear()
        let panel = try XCTUnwrap(model.localEntry?.deletion)
        XCTAssertTrue(view.deletionPresented.wrappedValue)
        let work = try XCTUnwrap(panel.work)
        await work.value
        return panel
    }

    func confirm() async throws -> AssistantLocalDeletion {
        let panel = try await open()
        XCTAssertEqual(panel.phase, .review)
        panel.requestAuthentication(model.l)
        finish?(true)
        XCTAssertEqual(panel.phase, .confirm)
        panel.confirm()
        panel.confirm()
        let work = try XCTUnwrap(panel.work)
        await work.value
        return panel
    }
}

@MainActor
final class AssistantLocalDeletionTests: XCTestCase {
    private let prepare = DeleteWire.prepare
    private let submit = DeleteWire.submit

    func testLocalDeletionOnlyAutomaticExtraAndNoCompetitionWithCreate() async throws {
        let manual = try DeleteWindow(automatic: false)
        XCTAssertTrue(try XCTUnwrap(manual.view.tiles).localSettings.isEmpty)
        XCTAssertNil(manual.model.newAssistantMenuAction)
        let stale = try DeleteWindow(revision: 40)
        XCTAssertTrue(try XCTUnwrap(stale.view.tiles).localSettings.isEmpty)
        let w = try DeleteWindow()
        let grid = try XCTUnwrap(w.view.tiles)
        XCTAssertNotNil(grid.localSettings[0])
        let oldCreate = try XCTUnwrap(grid.createAction)
        let oldGear = try XCTUnwrap(grid.localSettings[1])
        let panel = try await w.open()
        oldCreate()
        XCTAssertNil(w.model.localEntry?.preparation)
        XCTAssertNil(w.model.newAssistantMenuAction)
        panel.close()
        oldGear()
        XCTAssertNil(w.model.localEntry?.deletion)
        XCTAssertNotNil(w.model.newAssistantMenuAction)
        XCTAssertNotNil(try DeleteWindow(DeleteWire(count: 7)).model.newAssistantMenuAction)
        XCTAssertNil(try DeleteWindow(DeleteWire(count: 8)).model.newAssistantMenuAction)
        w.model.snapshot?.pending = .init(id: "stop", kind: "stop", phase: "waiting")
        XCTAssertTrue(try XCTUnwrap(w.view.tiles).localSettings.isEmpty)
        w.model.snapshot?.pending = nil
        // One pass that could not tell who is working keeps the gears, until the last full one is too old.
        w.model.snapshot?.displayActivity = nil
        XCTAssertFalse(try XCTUnwrap(w.view.tiles).localSettings.isEmpty)
        w.clock.withLock { $0 = 12 }
        XCTAssertTrue(try XCTUnwrap(w.view.tiles).localSettings.isEmpty)
        w.model.snapshot?.extras = nil
        XCTAssertNil(w.view.tiles)
        XCTAssertEqual(w.sent, [prepare])
        XCTAssertTrue(manual.sent.isEmpty && stale.sent.isEmpty)
    }

    #if !TESTER
    /// Full access was given only after setup, so the app's record keeps the earlier answer for good. The tiles come all
    /// the same, with New assistant, settings, AI and Delete. Only a change that isn't surely saved holds them back.
    func testTheListAndItsPagesComeWhenAccessWasGivenAfterSetup() async throws {
        for earlier in ["partial", "less"] {
            let (home, record) = try recordedHome(permissionsBeforeFull: earlier)
            let wire = DeleteWire(executable: record.executable, dataRoot: record.dataRoot)
            let w = try DeleteWindow(wire, origin: {
                AssistantDisplayOrigin.acquire(temporaryHome: home, readHash: { _ in DeleteWire.hash })
            })
            await w.model.windowWorkForTesting?.value
            let tiles = try XCTUnwrap(w.view.tiles, earlier)
            XCTAssertEqual(w.model.assistantGridInput?.snapshot.rows.map(\.name), [wire.name(0), wire.name(1)])
            XCTAssertNotNil(tiles.createAction)
            XCTAssertNotNil(w.model.newAssistantMenuAction)
            XCTAssertNotNil(tiles.providerAction(at: 0))
            for index in [0, 1] {
                let page = try await w.open(index)
                XCTAssertEqual(page.phase, .review)
                XCTAssertEqual(page.canDelete, index > 0)
                page.close()
            }
            let page = try await w.confirm()
            XCTAssertEqual(page.phase, .applied)
            XCTAssertEqual(w.sent, [prepare, prepare, prepare, prepare, submit])

            let held = try DeleteWindow(wire, origin: {
                AssistantDisplayOrigin.acquire(temporaryHome: home, readHash: { _ in DeleteWire.hash })
            }, unsaved: earlier)
            await held.model.windowWorkForTesting?.value
            XCTAssertNil(held.view.tiles)
            held.model.snapshot = try wire.snapshot()
            held.model.becameActive()
            await held.model.windowWorkForTesting?.value
            XCTAssertNotNil(held.view.tiles)
        }
    }

    /// A folder like the user's own, with the app's record as it is after access was given later.
    private func recordedHome(permissionsBeforeFull earlier: String) throws -> (URL, Adoption) {
        let fm = FileManager.default
        let base = try XCTUnwrap(realpath(fm.temporaryDirectory.path, nil))
        defer { free(base) }
        let home = URL(fileURLWithPath: String(cString: base), isDirectory: true)
            .appendingPathComponent("display-origin-" + UUID().uuidString, isDirectory: true)
        addTeardownBlock { try FileManager.default.removeItem(at: home) }
        let paths = HostPaths.standard(home: home), program = CLIProofFiles.Ownership.executable(home: home)
        let bin = program.deletingLastPathComponent()
        var record = Adoption(executable: program.path, dataRoot: CLIProofFiles.Ownership.dataRoot(home: home),
                              hostedConsent: true, hostedEstablished: true, permissionsPassed: "full")
        record.adoptionID = String(repeating: "b2", count: 16)
        record.permissionsBeforeFull = earlier
        for folder in [home, home.appendingPathComponent(".local"), paths.support, URL(fileURLWithPath: record.dataRoot), bin,
                       bin.appendingPathComponent(CLIPaths.bundleName)] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try Data("inert".utf8).write(to: program)
        XCTAssertEqual(chmod(program.path, 0o700), 0)
        try JSONEncoder().encode(record).write(to: paths.adoption)
        XCTAssertEqual(chmod(paths.adoption.path, 0o600), 0)
        return (home, record)
    }
    #endif

    func testAGearPressedWhileTheStatusIsTooOldOpensItsPageWithTheNextOne() async throws {
        let w = try DeleteWindow()
        XCTAssertNotNil(w.view.tiles?.settingsAction(at: 1))
        // The look at the others takes a while, so the last full status gets too old to open anything.
        w.clock.withLock { $0 = 12 }
        let tiles = try XCTUnwrap(w.view.tiles)
        XCTAssertTrue(tiles.localSettings.isEmpty)
        let first = try XCTUnwrap(tiles.settingsAction(at: 0)), second = try XCTUnwrap(tiles.settingsAction(at: 1))
        first()
        try await Task.sleep(for: .milliseconds(50))
        second()
        let waiting = try XCTUnwrap(w.model.localEntry?.pressing)
        XCTAssertNil(w.model.localEntry?.deletion)
        XCTAssertTrue(w.sent.isEmpty)
        w.model.snapshot?.ownerObservedAt = 12
        await waiting.value
        let page = try XCTUnwrap(w.model.localEntry?.deletion)
        XCTAssertEqual(page.row.id.profileID, w.wire.id(1), "the last press counts")
        let loading = try XCTUnwrap(page.work)
        await loading.value
        XCTAssertEqual(page.phase, .review)
        XCTAssertEqual(w.sent, [prepare])
        // Once Briglia has said nothing for longer, the gears are grey as ever.
        page.close()
        w.clock.withLock { $0 = 28 }
        XCTAssertNil(w.view.tiles?.settingsAction(at: 0))
        XCTAssertNil(w.view.tiles?.settingsAction(at: 1))
    }

    func testAWaitingPressEndsWhenAnythingElseChanges() async throws {
        let changes: [(DeleteWindow, Bool) throws -> Void] = [
            { w, changed in w.model.mainWindow(visible: !changed) },
            { w, changed in w.model.snapshot?.pending = changed ? .init(id: "stop", kind: "stop", phase: "waiting") : nil },
            { w, changed in w.clock.withLock { $0 = changed ? 26 : 12 } }
        ]
        for (index, change) in changes.enumerated() {
            let w = try DeleteWindow()
            w.clock.withLock { $0 = 12 }
            try XCTUnwrap(w.view.tiles?.settingsAction(at: 1))()
            let waiting = try XCTUnwrap(w.model.localEntry?.pressing)
            try change(w, true)
            try await Task.sleep(for: .milliseconds(500))
            try change(w, false)
            w.model.snapshot?.ownerObservedAt = 12
            await waiting.value
            XCTAssertNil(w.model.localEntry?.deletion, "\(index)")
            XCTAssertTrue(w.sent.isEmpty, "\(index)")
        }
    }

    /// Right after a save, the list is there before the first status that knows it. The gears stay as they are, and a press
    /// opens its page once both fit.
    func testAGearPressedRightAfterASaveOpensItsPageOnceTheStatusKnowsTheList() async throws {
        let w = try DeleteWindow(DeleteWire(count: 3) { _, payload in
            payload.replacingOccurrences(of: #""revision":41"#, with: #""revision":42"#)
        })
        try w.wire.publish(w.model, revision: 42, again: true)
        let tiles = try XCTUnwrap(w.view.tiles)
        XCTAssertTrue(tiles.localSettings.isEmpty)
        XCTAssertNotNil(tiles.settingsAction(at: 0))
        try XCTUnwrap(tiles.settingsAction(at: 2))()
        let waiting = try XCTUnwrap(w.model.localEntry?.pressing)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(w.model.localEntry?.deletion)
        XCTAssertTrue(w.sent.isEmpty)
        var next = try w.wire.snapshot(revision: 42)
        next.pass = 2
        next.begun = 2
        w.model.snapshot = next
        await waiting.value
        let page = try XCTUnwrap(w.model.localEntry?.deletion)
        XCTAssertEqual(page.row.id.profileID, w.wire.id(2))
        await page.work?.value
        XCTAssertEqual(page.phase, .review)
        XCTAssertEqual(w.sent, [prepare])
    }

    /// After a page was closed, the list is read again. A gear pressed just then still opens the page of its own assistant.
    func testAWaitingPressStaysWithItsAssistantWhenTheListIsReadAgain() async throws {
        for revision in [41, 42] {
            let w = try DeleteWindow(DeleteWire(count: 3) { _, payload in
                payload.replacingOccurrences(of: #""revision":41"#, with: #""revision":\#(revision)"#)
            })
            w.clock.withLock { $0 = 12 }
            try XCTUnwrap(w.view.tiles?.settingsAction(at: 2))()
            let waiting = try XCTUnwrap(w.model.localEntry?.pressing)
            try w.wire.publish(w.model, revision: revision, again: true)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertNil(w.model.localEntry?.deletion)
            var next = try w.wire.snapshot(revision: revision)
            next.pass = 2
            next.begun = 2
            next.ownerObservedAt = 12
            w.model.snapshot = next
            await waiting.value
            let page = try XCTUnwrap(w.model.localEntry?.deletion, "\(revision)")
            XCTAssertEqual(page.row.id.profileID, w.wire.id(2))
            await page.work?.value
            XCTAssertEqual(page.phase, .review)
            XCTAssertEqual(w.sent, [prepare])
        }
        // It was deleted meanwhile, and another one has its name now. The press never goes to that one.
        let w = try DeleteWindow(DeleteWire(count: 3))
        w.clock.withLock { $0 = 12 }
        try XCTUnwrap(w.view.tiles?.settingsAction(at: 2))()
        let waiting = try XCTUnwrap(w.model.localEntry?.pressing)
        let less = DeleteWire(count: 2)
        var next = try less.snapshot(revision: 42)
        next.pass = 2
        next.begun = 2
        next.ownerObservedAt = 12
        w.model.snapshot = next
        try less.publish(w.model, revision: 42)
        XCTAssertEqual(w.model.assistantGridInput?.snapshot.rows.map(\.name), [less.name(0), w.wire.name(2)])
        await waiting.value
        XCTAssertNil(w.model.localEntry?.deletion)
        XCTAssertTrue(w.sent.isEmpty)
    }

    func testLocalSettingsChangeNameAndCharacterOfAnyAssistant() async throws {
        for index in [0, 1] {
            let w = try DeleteWindow()
            let panel = try await w.open(index)
            XCTAssertEqual(panel.phase, .review)
            XCTAssertEqual(panel.canDelete, index > 0)
            XCTAssertFalse(panel.canSave)
            // Its own character and the free ones, never another assistant's.
            let other = AssistantCharacter.allCases[1 - index]
            XCTAssertEqual(panel.characters, AssistantCharacter.allCases.filter { $0 != other })
            panel.pick(other)
            XCTAssertFalse(panel.canSave)
            panel.name = w.wire.name(1 - index).uppercased()
            guard case .taken? = panel.nameIssue else { return XCTFail("Accepted a name in use") }
            panel.name = " "
            panel.pick(.tofu)
            XCTAssertFalse(panel.canSave)
            panel.save()
            if index == 0 { panel.requestAuthentication(w.model.l) }
            panel.lostFocus()
            XCTAssertEqual(panel.phase, .review)
            panel.name = "  Nina "
            panel.save()
            panel.save()
            let work = try XCTUnwrap(panel.work)
            await work.value
            XCTAssertEqual(panel.phase, .applied)
            XCTAssertEqual(AssistantLocalDeletionSheet(panel: panel, lang: .it).message, "Salvato.")
            XCTAssertEqual(w.sent, [prepare, DeleteWire.edit])
            XCTAssertEqual(w.wire.edits.withLock { $0 }, [
                #"{"v":1,"action":"edit","op_id":"OP","computer":"\#(DeleteWire.key)","target":\#(w.wire.target(index)),"revision":41,"name":"Nina","character":"tofu"}"#
            ])
            XCTAssertEqual(w.prompts, 0)
            XCTAssertEqual(w.refreshes, 1)
        }
    }

    func testLocalSettingsStayOpenWhenTheListChanges() async throws {
        let entered = XCTestExpectation(description: "Checked request")
        let resume = DispatchSemaphore(value: 0)
        let w = try DeleteWindow(DeleteWire { call, payload in
            if call == 2 {
                entered.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 40), .success)
            }
            return payload
        })
        let panel = try await w.open(0)
        w.model.snapshot = try w.wire.snapshot(revision: 42)
        XCTAssertEqual(panel.phase, .review)
        panel.pick(.tofu)
        panel.save()
        let work = try XCTUnwrap(panel.work)
        let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
        XCTAssertEqual(result, .completed)
        w.model.snapshot = try w.wire.snapshot(revision: 43)
        XCTAssertEqual(panel.phase, .submitting)
        resume.signal()
        await work.value
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertTrue(w.wire.edits.withLock { $0.first?.hasSuffix(#""revision":41,"character":"tofu"}"#) == true })
    }

    func testLocalSettingsWaitForAFreshStatusOnlyToSend() async throws {
        let wire = DeleteWire()
        let w = try DeleteWindow(wire)
        let rows = try XCTUnwrap(w.model.assistantGridInput).snapshot.rows
        let primary = try XCTUnwrap(AssistantCreationHost.Primary(try wire.snapshot(), now: 10))
        let clock = OSAllocatedUnfairLock(initialState: 10.0)
        let observed = OSAllocatedUnfairLock<Double?>(initialState: 9)
        let page = AssistantLocalDeletion(rows: rows, index: 1, revision: 41, primary: primary,
                                          now: { clock.withLock { $0 } }, live: false,
                                          current: { observed.withLock { $0 } },
                                          dismiss: { XCTFail("Closed while typing") }, refresh: {})
        page.useTestHost({ wire.reply($0, active: $1) }, authenticate: nil)
        page.open()
        let loading = try XCTUnwrap(page.work)
        await loading.value
        page.name = "Nina"
        for gap in [9, nil] as [Double?] {
            observed.withLock { $0 = gap }
            clock.withLock { $0 = 60 }
            page.revalidate()
            page.save()
            page.requestAuthentication(w.model.l)
            await page.pressing?.value
            XCTAssertNil(page.pressing)
            XCTAssertEqual(page.phase, .review)
            XCTAssertEqual(page.name, "Nina")
            XCTAssertNotNil(AssistantLocalDeletionSheet(panel: page, lang: .en).hint)
        }
        XCTAssertEqual(w.sent, [prepare])
        observed.withLock { $0 = 60 }
        page.revalidate()
        XCTAssertNil(AssistantLocalDeletionSheet(panel: page, lang: .en).hint)
        page.save()
        let saving = try XCTUnwrap(page.work)
        await saving.value
        XCTAssertEqual(page.phase, .applied)
        XCTAssertEqual(w.sent, [prepare, DeleteWire.edit])
    }

    /// A press can come when the last look is a moment old. It counts once, with the next look, and the page has nothing to say.
    func testAPressOnAnOldStatusIsSentOnceWithTheNextOne() async throws {
        func next(_ w: DeleteWindow, _ page: AssistantLocalDeletion, sent: [String]) async throws {
            let waiting = try XCTUnwrap(page.pressing)
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertEqual(w.sent, sent)
            for lang in [Lang.en, .it] { XCTAssertNil(AssistantLocalDeletionSheet(panel: page, lang: lang).hint) }
            w.model.snapshot?.ownerObservedAt = w.clock.withLock { $0 }
            await waiting.value
            XCTAssertNil(page.pressing)
        }
        let w = try DeleteWindow()
        let page = try await w.open()
        page.name = "Nina"
        w.clock.withLock { $0 = 12 }
        var redrawn = 0
        let observer = page.objectWillChange.sink { _ in redrawn += 1 }
        page.save()
        XCTAssertEqual(redrawn, 1, "the buttons turn grey")
        observer.cancel()
        let first = try XCTUnwrap(page.pressing)
        page.save()
        page.requestAuthentication(w.model.l)
        XCTAssertEqual(page.pressing, first)
        XCTAssertEqual(page.phase, .review)
        try await next(w, page, sent: [prepare])
        await page.work?.value
        XCTAssertEqual(page.phase, .applied)
        XCTAssertEqual(w.prompts, 0)
        XCTAssertEqual(w.sent, [prepare, DeleteWire.edit])

        let other = try DeleteWindow()
        let deletion = try await other.open()
        other.clock.withLock { $0 = 12 }
        deletion.requestAuthentication(other.model.l)
        deletion.requestAuthentication(other.model.l)
        XCTAssertEqual(other.prompts, 0)
        try await next(other, deletion, sent: [prepare])
        XCTAssertEqual(other.prompts, 1)
        other.finish?(true)
        other.clock.withLock { $0 = 15 }
        deletion.confirm()
        deletion.confirm()
        XCTAssertEqual(deletion.phase, .confirm)
        try await next(other, deletion, sent: [prepare])
        await deletion.work?.value
        XCTAssertEqual(deletion.phase, .applied)
        XCTAssertEqual(other.prompts, 1)
        XCTAssertEqual(other.sent, [prepare, prepare, submit])
    }

    func testAWaitingPressOnThePageEndsWhenAnythingElseChanges() async throws {
        let changes: [(DeleteWindow, AssistantLocalDeletion) -> Void] = [
            { _, page in page.close() },
            { w, _ in w.model.question = Questions.noAnswer(w.model.l) },
            { w, _ in w.model.snapshot?.pending = .init(id: "stop", kind: "stop", phase: "waiting") },
            { w, _ in w.model.snapshot?.owner?.instanceID = String(repeating: "f", count: 32) },
            { w, _ in w.clock.withLock { $0 = 40 } },               // the password is over
            { _, page in page.lostFocus() },
            { _, page in page.name = "Nora" }
        ]
        for deleting in [true, false] {
            for (index, change) in changes.enumerated() where deleting ? index < 6 : ![4, 5].contains(index) {
                let w = try DeleteWindow()
                let page = try await w.open()
                if deleting {
                    page.requestAuthentication(w.model.l)
                    w.finish?(true)
                } else {
                    page.name = "Nina"
                }
                w.clock.withLock { $0 = 12 }
                if deleting { page.confirm() } else { page.save() }
                let waiting = try XCTUnwrap(page.pressing)
                change(w, page)
                try await Task.sleep(for: .milliseconds(250))
                w.model.snapshot?.ownerObservedAt = w.clock.withLock { $0 }
                await waiting.value
                XCTAssertEqual(page.phase, index == 6 ? .review : [4, 5].contains(index) ? .denied : .closed, "\(index)")
                XCTAssertFalse(page.waiting, "\(index)")
                XCTAssertEqual(w.sent, [prepare], "\(index)")
            }
        }
    }

    /// The list is read after the press as always. When it is another one by then, the page asks again and sends nothing by itself.
    func testAWaitingPressIsCheckedAgainWithTheListOfThatMoment() async throws {
        let w = try DeleteWindow(DeleteWire { call, payload in
            call == 1 ? payload : payload.replacingOccurrences(of: "ginger", with: "tofu")
        })
        let page = try await w.open()
        page.requestAuthentication(w.model.l)
        w.finish?(true)
        w.clock.withLock { $0 = 12 }
        page.confirm()
        let waiting = try XCTUnwrap(page.pressing)
        w.model.snapshot?.ownerObservedAt = 12
        await waiting.value
        await page.work?.value
        XCTAssertEqual(page.phase, .confirm)
        XCTAssertTrue(page.listChanged)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(page.pressing)
        XCTAssertEqual(w.sent, [prepare, prepare])
        // Gone from the list: the page ends.
        let gone = try DeleteWindow(DeleteWire { call, payload in
            call == 1 ? payload : payload.replacingOccurrences(of: "00000000-0000-4000-8000-000000000001", with: "00000000-0000-4000-8000-000000000009")
        })
        let last = try await gone.open()
        last.requestAuthentication(gone.model.l)
        gone.finish?(true)
        gone.clock.withLock { $0 = 12 }
        last.confirm()
        gone.model.snapshot?.ownerObservedAt = 12
        await last.pressing?.value
        await last.work?.value
        XCTAssertEqual(last.phase, .unavailable)
        XCTAssertEqual(gone.sent, [prepare, prepare])
    }

    func testLocalSettingsRefusedOrUnconfirmedSaveIsNeverRepeated() async throws {
        let cases: [(String?, AssistantLocalDeletion.Phase, String)] = [
            ("name_taken", .refused(.nameTaken), "already in use"),
            ("character_taken", .refused(.characterTaken), "already in use"),
            ("stale", .refused(.stale), "Nothing was saved"), ("busy", .refused(.busy), "The computer is busy"),
            ("unavailable", .unconfirmed, "Check the assistant list"), (nil, .unconfirmed, "Check the assistant list")
        ]
        for (code, phase, text) in cases {
            let w = try DeleteWindow(DeleteWire { call, payload in
                guard call == 2 else { return payload }
                return code.map { payload.replacingOccurrences(of: #""applied","revision":42"#, with: #""\#($0)""#) }
            })
            let panel = try await w.open()
            panel.name = "Nina"
            panel.save()
            let work = try XCTUnwrap(panel.work)
            await work.value
            XCTAssertEqual(panel.phase, phase)
            XCTAssertTrue(try XCTUnwrap(AssistantLocalDeletionSheet(panel: panel, lang: .en).message).contains(text))
            panel.save()
            XCTAssertEqual(w.sent, [prepare, DeleteWire.edit])
        }
    }

    func testLocalSettingsAndDeletionNameTheReasonWhenNothingWasStarted() async throws {
        let reset = ("Reset the phone link again in the full settings, then try again.",
                     "Azzera di nuovo il collegamento con i telefoni nelle impostazioni complete, poi riprova.")
        let restart = ("This assistant still runs the previous version. Turn Briglia off and on again, then try again.",
                       "Questo assistente usa ancora la versione precedente. Spegni e riaccendi Briglia, poi riprova.")
        let busy = ("The computer is busy. Try again in a moment.", "Il computer è occupato. Riprova tra poco.")
        func window(_ code: String, at failing: Int) throws -> DeleteWindow {
            try DeleteWindow(DeleteWire { call, payload in call == failing ? "error:" + code : payload })
        }
        func check(_ panel: AssistantLocalDeletion, _ phase: AssistantLocalDeletion.Phase, _ text: (String, String)?) {
            XCTAssertEqual(panel.phase, phase)
            guard let text else { return }
            XCTAssertEqual(AssistantLocalDeletionSheet(panel: panel, lang: .en).message, text.0)
            XCTAssertEqual(AssistantLocalDeletionSheet(panel: panel, lang: .it).message, text.1)
        }
        // "unavailable" gives no reason, and after a change was sent it doesn't rule the change out.
        let opening: [(String, AssistantLocalDeletion.Phase, (String, String)?)] = [
            ("phone_reset", .refused(.phoneReset), reset), ("busy", .refused(.busy), busy),
            ("stale", .unavailable, nil), ("unavailable", .unavailable, nil), ("another", .unavailable, nil)
        ]
        for (code, phase, text) in opening {
            let w = try window(code, at: 1)
            check(try await w.open(), phase, text)
            XCTAssertEqual(w.sent, [prepare])
        }
        let saving: [(String, AssistantLocalDeletion.Phase, (String, String)?)] = [
            ("phone_reset", .refused(.phoneReset), reset), ("restart_first", .refused(.restartFirst), restart),
            ("unavailable", .unconfirmed, nil)
        ]
        for (code, phase, text) in saving {
            let w = try window(code, at: 2)
            let panel = try await w.open()
            panel.name = "Nina"
            panel.save()
            let work = try XCTUnwrap(panel.work)
            await work.value
            check(panel, phase, text)
            panel.save()
            XCTAssertEqual(w.sent, [prepare, DeleteWire.edit])
        }
        let deleting: [(String, Int, AssistantLocalDeletion.Phase, (String, String)?)] = [
            ("phone_reset", 2, .refused(.phoneReset), reset), ("unavailable", 2, .unavailable, nil),
            ("phone_reset", 3, .refused(.phoneReset), reset), ("busy", 3, .refused(.busy), busy),
            ("unavailable", 3, .unconfirmed, nil)
        ]
        for (code, failing, phase, text) in deleting {
            let w = try window(code, at: failing)
            check(try await w.confirm(), phase, text)
            XCTAssertEqual(w.sent, failing == 2 ? [prepare, prepare] : [prepare, prepare, submit])
        }
    }

    func testLocalSettingsAndDeletionWithTheAnswersOfANewerCLI() async throws {
        @Sendable func newer(_ payload: String) -> String {
            payload.replacingOccurrences(of: #""v":1"#, with: #""v":1,"about":{"list":[{"deep":true}]}"#)
                .replacingOccurrences(of: #""generation":"#, with: #""slot":3,"generation":"#)
                .replacingOccurrences(of: #""state":"working""#, with: #""state":"dreaming""#)
                .replacingOccurrences(of: #""can_create":true"#, with: #""can_create":false,"reason":"another""#)
        }
        let saved = try DeleteWindow(DeleteWire { _, payload in newer(payload) })
        let editor = try await saved.open()
        XCTAssertEqual(editor.phase, .review)
        editor.name = "Nina"
        editor.save()
        let work = try XCTUnwrap(editor.work)
        await work.value
        XCTAssertEqual(editor.phase, .applied)
        XCTAssertEqual(saved.sent, [prepare, DeleteWire.edit])
        // A result this app does not know is never read as done, nor as refused.
        let codes: [(String, AssistantLocalDeletion.Phase)] = [("applied", .applied), ("scheduled", .unconfirmed)]
        for (code, phase) in codes {
            let w = try DeleteWindow(DeleteWire { call, payload in
                newer(call == 3 ? payload.replacingOccurrences(of: #""applied""#, with: #""\#(code)""#) : payload)
            })
            let panel = try await w.confirm()
            XCTAssertEqual(panel.phase, phase)
            XCTAssertEqual(w.sent, [prepare, prepare, submit])
        }
        let extended = try DeleteWindow(DeleteWire { call, payload in call == 1 ? "picker" : payload })
        let panel = try await extended.open()
        XCTAssertEqual(panel.phase, .review)
    }

    func testLocalSettingsOfAnUnknownCharacterKeepItUnlessChanged() async throws {
        let choices: [AssistantCharacter?] = [nil, .tofu]
        for picked in choices {
            let w = try DeleteWindow(DeleteWire(slug: "otter"))
            let panel = try await w.open()
            XCTAssertEqual(panel.phase, .review)
            XCTAssertEqual(panel.row.character, .unknown)
            XCTAssertEqual(panel.characters, AssistantCharacter.allCases.filter { $0 != .bree })
            XCTAssertFalse(panel.canSave)
            panel.name = "Nina"
            if let picked { panel.pick(picked) }
            panel.save()
            let work = try XCTUnwrap(panel.work)
            await work.value
            XCTAssertEqual(panel.phase, .applied)
            let sent = try XCTUnwrap(w.wire.edits.withLock { $0.first })
            XCTAssertTrue(sent.hasSuffix(picked == nil ? #""name":"Nina"}"# : #""name":"Nina","character":"tofu"}"#), sent)
        }
    }

    func testLocalDeletionFullAndKeylessExplicitNamedConfirmationAndSolo() async throws {
        for keyed in [false, true] {
            let w = try DeleteWindow(DeleteWire(count: keyed ? 8 : 2, keyed: keyed))
            let panel = try await w.open()
            let sheet = AssistantLocalDeletionSheet(panel: panel, lang: .en)
            let italian = AssistantLocalDeletionSheet(panel: panel, lang: .it)
            XCTAssertEqual(panel.computer, DeleteWire.computer)
            XCTAssertEqual(panel.row.character, keyed ? .verdi : .ginger)
            XCTAssertEqual(Array(sheet.deleteLabel.utf8), Array(("Delete " + DeleteWire.name).utf8))
            XCTAssertEqual(italian.deleteLabel, "Elimina " + DeleteWire.name)
            XCTAssertTrue(sheet.warning.contains("stops its current task"))
            XCTAssertTrue(sheet.warning.contains("private memory, reminders, automations and settings"))
            for part in ["What it wrote to your other assistants stays", "so do your files, accounts", "the chats on your phones"] {
                XCTAssertTrue(sheet.kept.contains(part), part)
            }
            for part in ["Quello che ha scritto agli altri assistenti resta", "i tuoi file, gli account", "le chat sui tuoi telefoni"] {
                XCTAssertTrue(italian.kept.contains(part), part)
            }
            XCTAssertEqual(w.prompts, 0)
            panel.confirm()
            panel.requestAuthentication(w.model.l)
            panel.requestAuthentication(w.model.l)
            panel.confirm()
            XCTAssertEqual(panel.phase, .authenticating)
            XCTAssertEqual(w.prompts, 1)
            w.finish?(true)
            w.finish?(false)
            XCTAssertEqual(panel.phase, .confirm)
            XCTAssertEqual(w.sent, [prepare])
            panel.confirm()
            panel.confirm()
            let work = try XCTUnwrap(panel.work)
            await work.value
            XCTAssertEqual(panel.phase, .applied)
            panel.confirm()
            XCTAssertEqual(w.sent, [prepare, prepare, submit])
            XCTAssertEqual(w.refreshes, 1)
            if !keyed {
                var next = try w.wire.snapshot()
                next.pass = 2
                next.begun = 2
                next.extras = nil
                next.displayActivity = nil
                next.owner?.supervisor = false
                next.owner?.runner = RunnerFacts(api: 1, mainGeneration: w.wire.generation(0), hasExtras: false)
                w.answer?(HostReply(code: "ok", snapshot: next))
                XCTAssertNil(w.view.tiles)
                XCTAssertEqual(w.model.snapshot?.pass, 2)
            }
        }
    }

    func testLocalDeletionFailedAuthenticationDismissalAndLateCallback() async throws {
        let w = try DeleteWindow()
        let first = try await w.open()
        first.requestAuthentication(w.model.l)
        w.finish?(false)
        w.finish?(true)
        first.confirm()
        XCTAssertEqual(first.phase, .denied)
        first.close()
        let second = try await w.open()
        let old = w.view.deletionPresented
        second.requestAuthentication(w.model.l)
        let late = try XCTUnwrap(w.finish)
        old.wrappedValue = false
        XCTAssertEqual(w.cancellations, 2)
        let third = try await w.open()
        third.requestAuthentication(w.model.l)
        old.wrappedValue = false
        late(true)
        second.confirm()
        XCTAssertEqual(third.phase, .authenticating)
        w.model.mainWindow(visible: false)
        w.finish?(true)
        third.confirm()
        XCTAssertEqual(w.cancellations, 3)
        XCTAssertNil(w.model.localEntry?.deletion)
        XCTAssertEqual(w.sent, [prepare, prepare, prepare])
    }

    func testLocalDeletionFreshOwnerDoesNotRenewAuthentication() async throws {
        let w = try DeleteWindow()
        let panel = try await w.open()
        panel.requestAuthentication(w.model.l)
        w.finish?(true)
        for tick in 11...40 {
            w.clock.withLock { $0 = Double(tick) }
            w.model.snapshot?.ownerObservedAt = Double(tick)
            if tick < 40 { XCTAssertEqual(panel.phase, .confirm) }
        }
        panel.confirm()
        // The page says that the confirmation is over.
        XCTAssertEqual(panel.phase, .denied)
        XCTAssertTrue(w.view.deletionPresented.wrappedValue)
        XCTAssertEqual(w.sent, [prepare])
    }

    func testLocalDeletionSurvivesThePasswordPromptAndShowsItsResult() async throws {
        let entered = XCTestExpectation(description: "Delete request")
        let resume = DispatchSemaphore(value: 0)
        let w = try DeleteWindow(DeleteWire { call, payload in
            if call == 3 {
                entered.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 40), .success)
            }
            return payload
        })
        let panel = try await w.open()
        panel.requestAuthentication(w.model.l)
        panel.lostFocus()
        XCTAssertEqual(panel.phase, .authenticating)
        w.finish?(true)
        XCTAssertEqual(panel.phase, .confirm)
        panel.confirm()
        let work = try XCTUnwrap(panel.work)
        let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
        XCTAssertEqual(result, .completed)
        panel.lostFocus()
        XCTAssertEqual(panel.phase, .submitting)
        resume.signal()
        await work.value
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertEqual(w.sent, [prepare, prepare, submit])

        // Leaving before the last press still ends the deletion. The page stays and says so.
        let other = try DeleteWindow()
        let left = try await other.open()
        left.requestAuthentication(other.model.l)
        other.finish?(true)
        left.lostFocus()
        XCTAssertEqual(left.phase, .denied)
        XCTAssertEqual(AssistantLocalDeletionSheet(panel: left, lang: .en).message, "You didn't confirm. Nothing was deleted.")
        XCTAssertEqual(AssistantLocalDeletionSheet(panel: left, lang: .it).message,
                       "Non hai confermato. Non è stato eliminato nulla.")
        left.confirm()
        left.lostFocus()
        XCTAssertTrue(other.view.deletionPresented.wrappedValue)
        XCTAssertEqual(other.sent, [prepare])
    }

    func testLocalDeletionDisappearanceCannotConfirmLostReply() async throws {
        let w = try DeleteWindow(DeleteWire { call, payload in call == 3 ? nil : payload })
        let panel = try await w.confirm()
        XCTAssertEqual(panel.phase, .unconfirmed)
        var next = try w.wire.snapshot()
        next.pass = 2
        next.begun = 2
        next.displayActivity = nil
        next.extras = nil
        next.owner?.supervisor = false
        next.owner?.runner = RunnerFacts(api: 1, mainGeneration: w.wire.generation(0), hasExtras: false)
        w.answer?(HostReply(code: "ok", snapshot: next))
        XCTAssertNil(w.view.tiles)
        XCTAssertNotEqual(panel.phase, .applied)
        panel.confirm()
        XCTAssertEqual(w.sent, [prepare, prepare, submit])
    }

    func testLocalDeletionIdentityEvidenceAndCompetingSheetLoss() async throws {
        let losses: [(DeleteWindow) throws -> Void] = [
            { $0.model.snapshot?.owner?.image = 4 },
            { $0.model.snapshot?.adoption?.executable = "/synthetic/replaced" },
            { $0.model.snapshot?.owner?.instanceID = String(repeating: "f", count: 32) },
            { $0.model.snapshot?.pending = .init(id: "stop", kind: "stop", phase: "waiting") },
            { $0.model.question = Questions.noAnswer($0.model.l) },
            { $0.model.routeSession = RouteSession(target: nil, attempt: 0, read: 0, changes: 0) }
        ]
        for lose in losses {
            let w = try DeleteWindow()
            let panel = try await w.open()
            panel.requestAuthentication(w.model.l)
            let original = w.model.snapshot
            try lose(w)
            w.model.snapshot = original
            w.finish?(true)
            panel.confirm()
            XCTAssertEqual(panel.phase, .closed)
            XCTAssertEqual(w.cancellations, 1)
            XCTAssertEqual(w.sent, [prepare])
        }
    }

    func testLocalDeletionRequiresEntireExactDirectory() async throws {
        let changes: [(String, String)] = [
            (#""complete":true"#, #""complete":false"#), (#""v":1"#, #""v":true"#),
            (#""revision":41"#, #""revision":40"#), (#""revision":41"#, #""revision":41,"revision":41"#),
            (#""can_create":true"#, #""can_create":false,"reason":"full""#),
            ("extra-2", "extra-4"), ("000000000002", "000000000005"), ("000000000000", "000000000006")
        ]
        for (old, new) in changes {
            let w = try DeleteWindow(DeleteWire(count: 3) { _, payload in
                payload.replacingOccurrences(of: old, with: new, options: .literal)
            })
            let panel = try await w.open()
            XCTAssertEqual(panel.phase, .unavailable, old)
            panel.requestAuthentication(w.model.l)
            XCTAssertEqual(w.prompts, 0)
            XCTAssertEqual(w.sent, [prepare])
        }
        for malformed: String? in [nil, "wrong-ref", "numeric-ok", "{}"] {
            let w = try DeleteWindow(DeleteWire { _, _ in malformed })
            let panel = try await w.open()
            XCTAssertEqual(panel.phase, .unavailable)
            XCTAssertEqual(w.sent, [prepare])
        }
    }

    /// The window's list can be a moment older than the one just read: after a save, or when someone changed something on a
    /// phone. While this assistant is in it, its page opens with the new list, and with its new name and character.
    func testLocalSettingsOpenWithTheListThatWasJustRead() async throws {
        let mine = AssistantCharacter.allCases[2], free = AssistantCharacter.allCases[5]
        let changes: [(String, String)] = [
            ("Desk 0", "Other"), ("Desk 1", "Other"), ("extra-1", "extra-4"), ("000000000001", "000000000005"),
            (AssistantCharacter.allCases[1].rawValue, AssistantCharacter.allCases[4].rawValue),
            (mine.rawValue, free.rawValue), ("Cafe\u{301}", "Café"), ("  /", " /"), ("order", "")
        ]
        for revision in [41, 42] {
            for (old, new) in changes {
                let w = try DeleteWindow(DeleteWire(count: 3) { call, payload in
                    if call == 2 { return payload.replacingOccurrences(of: #""revision":42"#, with: #""revision":43"#) }
                    var text = payload.replacingOccurrences(of: old, with: new, options: .literal)
                    if old == "order", var list = JSONValue.object(Data(payload.utf8)),
                       let rows = list["entries"] as? [DeleteWire.Object], rows.count == 3 {
                        list["entries"] = [rows[0], rows[2], rows[1]]
                        text = (try? JSONSerialization.data(withJSONObject: list, options: [.withoutEscapingSlashes, .sortedKeys]))
                            .map { String(decoding: $0, as: UTF8.self) } ?? ""
                    }
                    return text.replacingOccurrences(of: #""revision":41"#, with: #""revision":\#(revision)"#)
                })
                let panel = try await w.open()
                XCTAssertEqual(panel.phase, .review, old)
                let name = DeleteWire.name.replacingOccurrences(of: old, with: new, options: .literal)
                XCTAssertEqual(Array(panel.row.name.utf8), Array(name.utf8))
                XCTAssertEqual(Array(panel.name.utf8), Array(name.utf8))
                XCTAssertEqual(panel.character, old == mine.rawValue ? free : mine)
                XCTAssertFalse(panel.canSave, old)
                panel.pick(AssistantCharacter.allCases[6])
                panel.save()
                let work = try XCTUnwrap(panel.work)
                await work.value
                XCTAssertEqual(panel.phase, .applied, old)
                XCTAssertEqual(w.sent, [prepare, DeleteWire.edit])
                XCTAssertEqual(w.wire.edits.withLock { $0 }, [
                    #"{"v":1,"action":"edit","op_id":"OP","computer":"\#(DeleteWire.key)","target":\#(w.wire.target(2)),"revision":\#(revision),"character":"\#(AssistantCharacter.allCases[6].rawValue)"}"#
                ])
            }
        }
    }

    /// The look at the list can take longer than a status counts. Then the page looks once more with the next one.
    func testLocalSettingsLookOnceMoreWhenTheStatusGetsTooOldMeanwhile() async throws {
        enum Next { case atOnce, later, never, closed }
        let cases: [(late: Int, next: Next, phase: AssistantLocalDeletion.Phase, looks: Int)] = [
            (1, .atOnce, .review, 2), (1, .later, .review, 2), (2, .atOnce, .unavailable, 2),
            (1, .never, .unavailable, 1), (1, .closed, .closed, 1)
        ]
        let w = try DeleteWindow()
        let rows = try XCTUnwrap(w.model.assistantGridInput).snapshot.rows
        let primary = try XCTUnwrap(AssistantCreationHost.Primary(try w.wire.snapshot(), now: 10))
        for (late, next, phase, looks) in cases {
            let clock = OSAllocatedUnfairLock(initialState: 10.0)
            let observed = OSAllocatedUnfairLock(initialState: 9.0)
            let looked = XCTestExpectation(description: "Looked")
            let wire = DeleteWire { call, payload in
                if call <= late {
                    let time = clock.withLock { $0 += 3; return $0 }
                    if next == .atOnce { observed.withLock { $0 = time } }
                }
                if call == 1 { looked.fulfill() }
                return payload
            }
            let page = AssistantLocalDeletion(rows: rows, index: 1, revision: 41, primary: primary,
                                              now: { clock.withLock { $0 } }, live: false,
                                              current: { observed.withLock { $0 } }, dismiss: {}, refresh: {})
            page.useTestHost({ wire.reply($0, active: $1) }, authenticate: nil)
            let notes = OSAllocatedUnfairLock(initialState: [String]())
            page.note = { line in notes.withLock { $0.append(line) } }
            page.open()
            let work = try XCTUnwrap(page.work)
            let result = await XCTWaiter.fulfillment(of: [looked], timeout: 30)
            XCTAssertEqual(result, .completed)
            if next == .later || next == .closed {
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertEqual(page.phase, .loading)
                if next == .closed { page.close() } else { observed.withLock { $0 = 13 } }
            }
            await work.value
            XCTAssertEqual(page.phase, phase, "\(late) \(next)")
            let age = next == .never ? "4.0" : "0.0"
            XCTAssertEqual(notes.withLock { $0 }, phase == .unavailable
                ? ["settings page: unavailable, status too old while the list was read, status \(age) s old"] : [], "\(late) \(next)")
            XCTAssertEqual(wire.sent.withLock { $0 }, Array(repeating: prepare, count: looks), "\(late) \(next)")
        }
    }

    /// Letters can come faster than the page is drawn. The field then has to know what was typed, not what was drawn last.
    func testTheNameFieldKnowsEveryLetterBeforeTheNextDrawing() async throws {
        let w = try DeleteWindow()
        let panel = try await w.open(0)
        let text = AssistantLocalDeletionSheet(panel: panel, lang: .en).nameText
        for typed in ["Des", "Desk", "Desk 0"] {
            text.wrappedValue = typed
            XCTAssertEqual(text.wrappedValue, typed)
            XCTAssertEqual(panel.name, typed)
        }
        XCTAssertFalse(panel.canSave)
    }

    /// The same in the real field: the name that the assistant already has, typed over it at once.
    func testTheSameNameTypedVeryFastIsNotSavedWithoutItsLastLetter() async throws {
        let w = try DeleteWindow()
        let panel = try await w.open(0)
        try await withSheet(AssistantLocalDeletionSheet(panel: panel, lang: .en)) { sheet in
            XCTAssertEqual(try typeFast("Desk 0", in: sheet), "Desk 0")
            XCTAssertEqual(panel.name, "Desk 0")
            XCTAssertFalse(panel.canSave)
        }
    }

    /// "Delete assistant…" is at the bottom. The page that follows begins at its top.
    func testTheNextPageOfTheSettingsBeginsAtItsTop() async throws {
        func scroll(in view: NSView?) -> NSScrollView? {
            guard let view else { return nil }
            return (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scroll(in: $0) }.first
        }
        let w = try DeleteWindow()
        let panel = try await w.open()
        try await withSheet(AssistantLocalDeletionSheet(panel: panel, lang: .it).frame(height: 340)) { sheet in
            let first = try XCTUnwrap(scroll(in: sheet.contentView))
            let bottom = try XCTUnwrap(first.documentView).frame.height - first.contentView.bounds.height
            XCTAssertGreaterThan(bottom, 20)
            first.contentView.scroll(to: NSPoint(x: 0, y: bottom))
            first.reflectScrolledClipView(first.contentView)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertGreaterThan(first.contentView.bounds.minY, 20)
            panel.requestAuthentication(w.model.l)
            w.finish?(true)
            XCTAssertEqual(panel.phase, .confirm)
            try await Task.sleep(for: .milliseconds(300))
            try await waitForSheet { (scroll(in: sheet.contentView)?.contentView.bounds.minY ?? 99) <= 1 }
            XCTAssertEqual(try XCTUnwrap(scroll(in: sheet.contentView)).contentView.bounds.minY, 0, accuracy: 1)
        }
    }

    func testLocalDeletionFreshDirectoryCannotRetarget() async throws {
        for (old, new) in [(DeleteWire.key, String(repeating: "d", count: 64)),
                           (DeleteWire.extraKey, String(repeating: "d", count: 64)),
                           (DeleteWire.computer, "Other"), ("000000000001", "000000000002")] {
            let w = try DeleteWindow(DeleteWire(keyed: true) { call, payload in
                call == 2 ? payload.replacingOccurrences(of: old, with: new) : payload
            })
            let panel = try await w.confirm()
            XCTAssertEqual(panel.phase, .unavailable)
            panel.confirm()
            XCTAssertEqual(w.sent, [prepare, prepare])
            XCTAssertEqual(w.refreshes, 0)
        }
    }

    /// The list was read again while the page was open: before Delete was pressed, or while macOS asked for the
    /// password. The number may be higher. The deletion goes on with the same assistant and the new number.
    func testLocalDeletionGoesOnWhenTheListIsReadAgain() async throws {
        for revision in [41, 42] {
            for early in [true, false] {
                let w = try DeleteWindow(DeleteWire { call, payload in
                    call == 1 ? payload : payload.replacingOccurrences(of: #""revision":41"#, with: #""revision":\#(revision)"#)
                })
                func readAgain() throws {
                    let old = try XCTUnwrap(w.model.assistantGridInput).snapshot.publication
                    w.model.snapshot = try w.wire.snapshot(revision: revision)
                    try w.wire.publish(w.model, revision: revision, again: true)
                    XCTAssertFalse(w.model.assistantGridInput?.snapshot.publication === old)
                }
                let panel = try await w.open()
                if early { try readAgain() }
                XCTAssertEqual(panel.phase, .review)
                panel.requestAuthentication(w.model.l)
                XCTAssertEqual(panel.phase, .authenticating)
                if !early { try readAgain() }
                w.finish?(true)
                XCTAssertEqual(panel.phase, .confirm)
                panel.confirm()
                let work = try XCTUnwrap(panel.work)
                await work.value
                XCTAssertEqual(panel.phase, .applied)
                XCTAssertNil(w.model.question)
                XCTAssertEqual(w.prompts, 1)
                XCTAssertEqual(w.sent, [prepare, prepare, submit])
                XCTAssertEqual(w.refreshes, 1)
            }
        }
    }

    /// Another assistant's name, the number and the order can change until the last press.
    func testLocalDeletionFollowsTheFreshListToTheSameAssistant() async throws {
        let changes: [@Sendable (String) -> String] = [
            { $0.replacingOccurrences(of: "Desk 0", with: "Renamed") },
            { $0.replacingOccurrences(of: #""revision":41"#, with: #""revision":42"#) },
            { payload in
                guard var list = JSONValue.object(Data(payload.utf8)), let rows = list["entries"] as? [DeleteWire.Object],
                      rows.count == 3 else { return "" }
                list["entries"] = [rows[0], rows[2], rows[1]]
                guard let data = try? JSONSerialization.data(withJSONObject: list, options: [.withoutEscapingSlashes, .sortedKeys])
                else { return "" }
                return String(decoding: data, as: UTF8.self)
            }
        ]
        for change in changes {
            let w = try DeleteWindow(DeleteWire(count: 3, keyed: true) { call, payload in call == 2 ? change(payload) : payload })
            let panel = try await w.confirm()
            XCTAssertEqual(panel.phase, .applied)
            XCTAssertEqual(panel.row.name, DeleteWire.name)
            XCTAssertEqual(w.sent, [prepare, prepare, submit])
        }
    }

    /// Nothing is deleted under a name or character that the person has not seen.
    func testLocalDeletionAsksAgainForANewNameOrCharacter() async throws {
        for (old, new) in [("  /", " /"), ("ginger", "tofu")] {
            let w = try DeleteWindow(DeleteWire { call, payload in
                call == 1 ? payload : payload.replacingOccurrences(of: old, with: new)
            })
            let panel = try await w.confirm()
            XCTAssertEqual(panel.phase, .confirm)
            XCTAssertEqual(w.sent, [prepare, prepare])
            let sheet = AssistantLocalDeletionSheet(panel: panel, lang: .en)
            XCTAssertTrue(try XCTUnwrap(sheet.hint).contains("Nothing was deleted"))
            XCTAssertNotNil(AssistantLocalDeletionSheet(panel: panel, lang: .it).hint)
            XCTAssertEqual(sheet.deleteLabel, "Delete " + DeleteWire.name.replacingOccurrences(of: old, with: new))
            XCTAssertEqual(panel.row.character, new == "tofu" ? .tofu : .ginger)
            panel.confirm()
            let work = try XCTUnwrap(panel.work)
            await work.value
            XCTAssertEqual(panel.phase, .applied)
            XCTAssertEqual(w.prompts, 1)
            XCTAssertEqual(w.sent, [prepare, prepare, prepare, submit])
        }
    }

    func testLocalDeletionStaysOpenWhileTheActivityCannotBeRead() async throws {
        let (w, panel) = try await pausedDeletion { w, _ in w.model.snapshot?.displayActivity = nil }
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertEqual(w.refreshes, 1)
        let other = try DeleteWindow()
        let page = try await other.open()
        other.model.snapshot?.displayActivity = nil
        XCTAssertEqual(page.phase, .review)
        page.requestAuthentication(other.model.l)
        other.model.snapshot?.displayActivity = nil
        other.finish?(true)
        XCTAssertEqual(page.phase, .confirm)
        XCTAssertNil(other.model.question)
    }

    /// An update check changes nothing here. It neither closes the page nor keeps it from opening.
    func testLocalDeletionGoesOnDuringAnUpdateCheck() async throws {
        let w = try DeleteWindow()
        let panel = try await w.open()
        w.model.checkForUpdates()
        XCTAssertTrue(w.model.updateChecking)
        XCTAssertEqual(panel.phase, .review)
        panel.close()
        XCTAssertTrue(w.model.updateChecking)
        let again = try await w.open()
        for _ in 0..<3000 where w.model.updateChecking { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(w.model.updateChecking)
        XCTAssertEqual(again.phase, .review)
        again.requestAuthentication(w.model.l)
        XCTAssertEqual(again.phase, .authenticating)
    }

    /// A page that has to go says why, in both languages. One that the person closed says nothing.
    func testLocalDeletionSaysWhyItsPageClosed() async throws {
        let gone = [DeleteWire.name + " is no longer in the assistant list. Nothing was changed.",
                    DeleteWire.name + " non è più nell'elenco degli assistenti. Non è cambiato nulla."]
        let cases: [(count: Int, lose: (DeleteWindow) throws -> Void, text: [String])] = [
            (2, { $0.model.snapshot = try self.removed($0) }, gone),
            (3, { $0.model.snapshot = try self.removed($0) }, gone),
            (2, { $0.model.snapshot?.engineSubmissionID = "update" }, [
                "Briglia is being updated. Open the page again after the update. Nothing was changed.",
                "Briglia si sta aggiornando. Riapri la pagina dopo l'aggiornamento. Non è cambiato nulla."]),
            (2, { $0.model.snapshot?.owner?.image = 4 }, [
                "Briglia was turned off or started again, or is busy with something else. Open the page again when it is on. Nothing was changed.",
                "Briglia è stato spento o riavviato, oppure sta facendo altro. Riapri la pagina quando è acceso. Non è cambiato nulla."])
        ]
        for (count, lose, text) in cases {
            for (lang, words) in zip([Lang.en, .it], text) {
                for confirming in [false, true] {
                    let w = try DeleteWindow(DeleteWire(count: count))
                    w.model.lang = lang
                    let panel = try await w.open()
                    if confirming {
                        panel.requestAuthentication(w.model.l)
                        w.finish?(true)
                    }
                    try lose(w)
                    XCTAssertEqual(panel.phase, .closed)
                    XCTAssertFalse(w.view.deletionPresented.wrappedValue)
                    XCTAssertEqual(w.model.question?.title, lang == .en ? "This page was closed." : "Questa pagina è stata chiusa.")
                    XCTAssertEqual(w.model.question?.text, words)
                    XCTAssertEqual(w.sent, [prepare])
                }
            }
        }
        for hidden in [false, true] {
            let w = try DeleteWindow()
            let panel = try await w.open()
            if hidden { w.model.mainWindow(visible: false) } else { panel.close() }
            XCTAssertNil(w.model.localEntry?.deletion)
            XCTAssertNil(w.model.question)
        }
    }

    func testLocalDeletionStopRefusalWithoutRetryAndStaleOneAsksAgain() async throws {
        for reason in ["busy", "unavailable", "update_host"] {
            for code in ["stop_failed", "stale"] {
                let w = try DeleteWindow(DeleteWire { call, payload in
                    if call < 3 {
                        return payload.replacingOccurrences(of: #""can_create":true"#,
                            with: #""can_create":false,"reason":"\#(reason)""#)
                    }
                    guard call == 3 else { return payload }
                    return payload.replacingOccurrences(of: #""applied","revision":43"#, with: #""\#(code)""#)
                })
                let panel = try await w.confirm()
                let sheet = AssistantLocalDeletionSheet(panel: panel, lang: .en)
                XCTAssertEqual(w.refreshes, 0)
                XCTAssertEqual(w.sent, [prepare, prepare, submit])
                guard code == "stale" else {
                    XCTAssertEqual(panel.phase, .refused(.stopFailed))
                    XCTAssertTrue(try XCTUnwrap(sheet.message).contains("Nothing was deleted"))
                    panel.confirm()
                    XCTAssertEqual(w.sent, [prepare, prepare, submit])
                    continue
                }
                // The list had just changed, so nothing was done. Only another press sends again.
                XCTAssertEqual(panel.phase, .confirm)
                XCTAssertTrue(try XCTUnwrap(sheet.hint).contains("Nothing was deleted"))
                w.model.localEntry?.revalidate()
                XCTAssertEqual(w.sent, [prepare, prepare, submit])
                panel.confirm()
                let work = try XCTUnwrap(panel.work)
                await work.value
                XCTAssertEqual(panel.phase, .applied)
                XCTAssertEqual(w.prompts, 1)
                XCTAssertEqual(w.sent, [prepare, prepare, submit, prepare, submit])
            }
        }
    }

    func testLocalDeletionUncertainAlwaysChecksListOnce() async throws {
        let changes: [@Sendable (String) -> String?] = [
            { _ in nil }, { _ in "wrong-ref" }, { _ in "numeric-ok" }, { _ in "{}" },
            { $0.replacingOccurrences(of: "delete", with: "edit") },
            { $0.replacingOccurrences(of: #""op_id":""#, with: #""op_id":"x"#) },
            { $0.replacingOccurrences(of: DeleteWire.key, with: DeleteWire.extraKey) },
            { $0.replacingOccurrences(of: DeleteWire.extraKey, with: DeleteWire.key) },
            { $0.replacingOccurrences(of: "extra-1", with: "default") },
            { $0.replacingOccurrences(of: "000000000001", with: "000000000002") },
            { $0.replacingOccurrences(of: #""id":"extra-1""#, with: #""id":"extra-1","id":"extra-1""#) },
            { $0.replacingOccurrences(of: #""v":1"#, with: #""v":true"#) },
            { $0.replacingOccurrences(of: #""revision":43"#, with: #""revision":41"#) },
            { $0.replacingOccurrences(of: #""revision":43"#, with: #""revision":43.0"#) },
            { $0.replacingOccurrences(of: #""revision":43"#, with: #""revision":43,"revision":43"#) },
            { $0.replacingOccurrences(of: #","revision":43"#, with: "") },
            { $0.replacingOccurrences(of: "applied", with: "stale") },
            { $0.replacingOccurrences(of: #""applied","revision":43"#, with: #""expired""#) },
            { $0.replacingOccurrences(of: #""applied","revision":43"#, with: #""unavailable""#) },
            { $0.replacingOccurrences(of: #""applied","revision":43"#, with: #""unknown""#) }
        ]
        for change in changes {
            let w = try DeleteWindow(DeleteWire(keyed: true) { call, payload in call == 3 ? change(payload) : payload })
            let panel = try await w.confirm()
            XCTAssertEqual(panel.phase, .unconfirmed)
            XCTAssertTrue(try XCTUnwrap(AssistantLocalDeletionSheet(panel: panel, lang: .en).message).contains("delete it again"))
            panel.confirm()
            XCTAssertEqual(w.refreshes, 1)
            XCTAssertEqual(w.sent, [prepare, prepare, submit])
        }
    }

    func testLocalDeletionDismissalOrRevisionChangeDiscardsLateSuccess() async throws {
        for (pause, dismiss) in [(2, true), (3, true), (3, false)] {
            let entered = XCTestExpectation(description: "Checked request")
            let resume = DispatchSemaphore(value: 0)
            let w = try DeleteWindow(DeleteWire { call, payload in
                if call == pause {
                    entered.fulfill()
                    XCTAssertEqual(resume.wait(timeout: .now() + 40), .success)
                }
                return payload
            })
            let panel = try await w.open()
            panel.requestAuthentication(w.model.l)
            w.finish?(true)
            panel.confirm()
            let work = try XCTUnwrap(panel.work)
            let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
            XCTAssertEqual(result, .completed)
            if dismiss {
                w.view.deletionPresented.wrappedValue = false
            } else {
                w.model.snapshot = try w.wire.snapshot(revision: 42)
            }
            resume.signal()
            await work.value
            if dismiss {
                XCTAssertTrue(work.isCancelled)
                XCTAssertEqual(panel.phase, .closed)
                XCTAssertNil(w.model.localEntry?.deletion)
            } else {
                XCTAssertEqual(panel.phase, .unconfirmed)
            }
            XCTAssertEqual(w.sent, pause == 2 ? [prepare, prepare] : [prepare, prepare, submit])
            XCTAssertEqual(w.refreshes, pause == 2 ? 0 : 1)
        }
    }
}
#endif

#if DEBUG
import Combine

extension AssistantLocalDeletionTests {
    /// `again`: presses Delete once more at the end, which must do nothing.
    private func pausedDeletion(count: Int = 3, pause: Int = 3, confirmAt: Int = 10, fresh: Int = 41, again: Bool = true,
                                reply: @escaping @Sendable (String) -> String? = { $0 },
                                during: (DeleteWindow, AssistantLocalDeletion) throws -> Void)
        async throws -> (DeleteWindow, AssistantLocalDeletion) {
        let entered = XCTestExpectation(description: "Deletion request received")
        let resume = DispatchSemaphore(value: 0)
        let w = try DeleteWindow(DeleteWire(count: count, keyed: true) { call, payload in
            if call == pause {
                entered.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 40), .success)
            }
            guard call == 3 else {
                return call == 1 ? payload : payload.replacingOccurrences(of: #""revision":41"#, with: #""revision":\#(fresh)"#)
            }
            return reply(payload.replacingOccurrences(of: #""revision":43"#, with: #""revision":\#(fresh + 1)"#))
        })
        if count > 2 {
            var start = try w.wire.snapshot()
            let rows = try XCTUnwrap(start.extras?.rows).map { row in
                row.profile == w.wire.id(count - 1) ? row :
                    Snapshot.Extras.Row(profile: row.profile, generation: row.generation,
                                        enabled: false, state: "disabled", canRetry: false)
            }
            start.extras = .init(state: .running, ownedSupervisor: true, rows: rows, revision: DeleteWire.instance)
            start.displayActivity = try XCTUnwrap(AssistantDisplayActivity([
                "schema": 1, "main_generation": w.wire.generation(0), "revision": 41,
                "extras": rows.map { ["id": $0.profile, "generation": $0.generation, "state": $0.enabled ? "working" : "off"] }
            ] as DeleteWire.Object))
            w.model.snapshot = start
        }
        let panel = try await w.open()
        panel.requestAuthentication(w.model.l)
        w.finish?(true)
        if confirmAt > 10 {
            for tick in 11...confirmAt {
                var s = try XCTUnwrap(w.model.snapshot)
                s.pass = tick - 9
                s.begun = s.pass
                s.ownerObservedAt = Double(tick)
                w.clock.withLock { $0 = Double(tick) }
                w.model.snapshot = s
            }
        }
        panel.confirm()
        let work = try XCTUnwrap(panel.work)
        let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
        XCTAssertEqual(result, .completed)
        do {
            defer { resume.signal() }
            XCTAssertEqual(panel.phase, pause == 2 ? .checking : .submitting)
            try during(w, panel)
        }
        await work.value
        if again { panel.confirm() }
        XCTAssertEqual(w.sent, pause == 2 ? [prepare, prepare] : [prepare, prepare, submit])
        return (w, panel)
    }

    private func removing(_ w: DeleteWindow, pass: Int = 2) throws -> Snapshot {
        var s = try w.wire.snapshot()
        s.pass = pass
        s.begun = pass
        s.ownerObservedAt = Double(8 + pass)
        s.owner?.runner = RunnerFacts(api: 1, mainGeneration: w.wire.generation(0), hasExtras: nil)
        s.extras = .init(state: .unavailable, ownedSupervisor: false, rows: [], revision: nil)
        s.displayActivity = nil
        return s
    }

    private func removed(_ w: DeleteWindow, pass: Int = 2, activity: Int? = 42) throws -> Snapshot {
        var s = try removing(w, pass: pass)
        let wire = w.wire
        let rows = (1..<(wire.count - 1)).map {
            Snapshot.Extras.Row(profile: wire.id($0), generation: wire.generation($0),
                                enabled: false, state: "disabled", canRetry: false)
        }
        s.owner?.runner = RunnerFacts(api: 1, mainGeneration: wire.generation(0), hasExtras: !rows.isEmpty)
        s.owner?.supervisor = !rows.isEmpty
        if rows.isEmpty {
            s.extras = nil
        } else {
            s.extras = .init(state: .running, ownedSupervisor: true, rows: rows, revision: DeleteWire.instance)
            if let activity {
                s.displayActivity = try XCTUnwrap(AssistantDisplayActivity([
                    "schema": 1, "main_generation": wire.generation(0), "revision": activity,
                    "extras": rows.map { ["id": $0.profile, "generation": $0.generation, "state": "off"] }
                ] as DeleteWire.Object))
            }
        }
        return s
    }

    func testLocalDeleteReceiptProvisionalKeepsOnlySheetAndRevokesGrid() async throws {
        let (w, panel) = try await pausedDeletion { w, panel in
            let next = try removing(w)
            XCTAssertNil(AssistantCreationHost.Primary(next, now: 10))
            w.model.snapshot = next
            w.model.localEntry?.revalidate()
            XCTAssertTrue(w.view.deletionPresented.wrappedValue)
            XCTAssertNil(w.view.tiles)
            XCTAssertNil(w.model.newAssistantMenuAction)
            XCTAssertNil(w.model.localEntry?.picker)
            XCTAssertEqual(panel.phase, .submitting)
            panel.confirm()
        }
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertEqual(w.refreshes, 1)
        w.model.localEntry?.revalidate()
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertNil(w.model.newAssistantMenuAction)
        panel.close()
        XCTAssertNil(w.model.localEntry?.deletion)
    }

    /// After the last deletion Briglia says "nobody else", and what started the deleted one is checked anew.
    func testTheMacCanQuitWithTheLastPageOfTheSettingsOpen() async throws {
        let w = try DeleteWindow()
        let panel = try await w.open()
        try await withSheet(AssistantLocalDeletionSheet(panel: panel, lang: .en)) { sheet in
            XCTAssertEqual(panel.phase, .review)
            XCTAssertTrue(sheet.preventsApplicationTerminationWhenModal)
            panel.name = "Nina"
            panel.save()
            let work = try XCTUnwrap(panel.work)
            await work.value
            XCTAssertEqual(panel.phase, .applied)
            try await waitForSheet { !sheet.preventsApplicationTerminationWhenModal }
            XCTAssertFalse(sheet.preventsApplicationTerminationWhenModal)
        }
    }

    func testADeletionsResultStaysUntilThePersonClosesIt() async throws {
        let (w, panel) = try await pausedDeletion(count: 2) { w, _ in w.model.snapshot = try removed(w) }
        XCTAssertEqual(panel.phase, .applied)
        for pass in 3...7 {
            var next = try removed(w, pass: pass)
            next.owner?.supervisor = true
            next.extras = .init(state: pass < 6 ? .checking : .unavailable, ownedSupervisor: false, rows: [], revision: nil)
            if pass == 7 { next.view = "off"; next.desired = "stopped" }
            w.clock.withLock { $0 = Double(8 + pass) }
            w.model.snapshot = next
            XCTAssertTrue(w.model.localEntry?.deletion === panel, "\(pass)")
            XCTAssertEqual(panel.phase, .applied, "\(pass)")
            XCTAssertNil(w.model.newAssistantPress, "\(pass)")
        }
        panel.confirm()
        XCTAssertEqual(w.sent, [prepare, prepare, submit])
        panel.close()
        XCTAssertNil(w.model.localEntry?.deletion)
        XCTAssertNil(w.model.question)
        w.clock.withLock { $0 = 16 }
        w.model.snapshot = try removed(w, pass: 8)
        XCTAssertNotNil(w.model.newAssistantMenuAction)
    }

    func testLocalDeleteReceiptDisabledSurvivorsAndLastExtra() async throws {
        for (count, provisional, activity) in [(2, false, false), (2, true, false), (3, true, true),
                                                (3, false, false), (4, false, true)] {
            let (w, panel) = try await pausedDeletion(count: count) { w, panel in
                if provisional {
                    w.model.snapshot = try removing(w)
                    w.clock.withLock { $0 = 11 }
                }
                w.model.snapshot = try removed(w, pass: provisional ? 3 : 2, activity: activity ? 42 : nil)
                XCTAssertEqual(panel.phase, .submitting)
                // Those that are left stay in the window while the list is read again. No tile has anything to press.
                let left = w.view.tiles?.input.snapshot
                XCTAssertEqual(left?.rows.map(\.id.generation), provisional || count == 2 ? nil : (0..<(count - 1)).map(w.wire.generation))
                XCTAssertTrue(left?.rows.allSatisfy { $0.state == .checking && !$0.canChooseProvider && !$0.canOpenSettings && !$0.canRetry } ?? true)
                XCTAssertFalse(left?.canCreate == true || left?.canManagePhones == true)
                XCTAssertTrue(w.view.tiles?.localSettings.isEmpty ?? true)
                XCTAssertNil(w.view.tiles?.createAction)
                XCTAssertNil(w.model.newAssistantMenuAction)
            }
            XCTAssertEqual(panel.phase, .applied)
            XCTAssertEqual(w.refreshes, 1)
        }
    }

    /// The list had number 42 just before the deletion, not 41 as when the page was opened. 43 is without the assistant.
    func testLocalDeleteReceiptCountsFromTheFreshNumber() async throws {
        for provisional in [false, true] {
            let (w, panel) = try await pausedDeletion(fresh: 42) { w, panel in
                if provisional {
                    w.model.snapshot = try removing(w)
                    w.clock.withLock { $0 = 11 }
                }
                w.model.snapshot = try removed(w, pass: provisional ? 3 : 2, activity: 43)
                XCTAssertTrue(panel.transitioned)
                XCTAssertEqual(panel.phase, .submitting)
            }
            XCTAssertEqual(panel.phase, .applied)
            XCTAssertEqual(w.refreshes, 1)
        }
    }

    func testLocalDeleteReceiptNeedsCompleteWrite() async throws {
        let (before, checking) = try await pausedDeletion(pause: 2) { w, _ in
            w.model.snapshot = try removing(w)
        }
        XCTAssertEqual(checking.phase, .closed)
        XCTAssertEqual(before.refreshes, 0)

        // The phase notification is synchronous, before dispatch to the peer.
        let w = try DeleteWindow()
        let panel = try await w.open()
        let next = try removing(w)
        let observation = panel.objectWillChange.sink { _ in
            if panel.phase == .submitting { w.model.snapshot = next }
        }
        defer { observation.cancel() }
        panel.requestAuthentication(w.model.l)
        w.finish?(true)
        panel.confirm()
        let work = try XCTUnwrap(panel.work)
        await work.value
        XCTAssertEqual(panel.phase, .closed)
        XCTAssertEqual(w.sent, [prepare, prepare])
        XCTAssertEqual(w.refreshes, 0)
    }

    func testLocalDeleteWithALateStatusSendsNothingAndCanBePressedAgain() async throws {
        let (w, panel) = try await pausedDeletion(pause: 2) { w, _ in w.clock.withLock { $0 = 15 } }
        XCTAssertEqual(panel.phase, .confirm)
        XCTAssertFalse(panel.waiting)
        await panel.pressing?.value
        XCTAssertEqual(panel.phase, .confirm)
        XCTAssertEqual(w.sent, [prepare, prepare])
        XCTAssertTrue(panel.waiting)
        w.model.snapshot?.ownerObservedAt = 15
        XCTAssertFalse(panel.waiting)
        panel.confirm()
        let work = try XCTUnwrap(panel.work)
        await work.value
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertEqual(w.sent.filter { $0 == submit }, [submit])
        XCTAssertEqual(w.prompts, 1)
    }

    /// The status got too old while the list was read. The same press begins again with the next one.
    func testLocalDeleteGoesOnByItselfWhenTheNextStatusComes() async throws {
        let (w, panel) = try await pausedDeletion(pause: 2, again: false) { w, _ in w.clock.withLock { $0 = 15 } }
        // It waits by itself, before anyone presses again. A second press does nothing.
        let waiting = try XCTUnwrap(panel.pressing)
        panel.confirm()
        w.model.snapshot?.ownerObservedAt = 15
        await waiting.value
        await panel.work?.value
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertEqual(w.prompts, 1)
        XCTAssertEqual(w.sent, [prepare, prepare, prepare, submit])
    }

    func testLocalDeleteThatIsLostOnItsWayAsksToCheckTheList() async throws {
        for lost in [true, false] {
            let (w, _) = try await pausedDeletion { w, panel in
                if lost {
                    w.model.snapshot?.owner?.instanceID = String(repeating: "d", count: 32)
                } else {
                    panel.close()
                }
            }
            XCTAssertNil(w.model.localEntry?.deletion)
            XCTAssertEqual(w.model.question, lost ? Questions.unproven(w.model.l) : nil)
        }
    }

    func testLocalDeleteReceiptOneWriteOneAcceptanceAndDirectPeer() async throws {
        typealias Host = AssistantCreationHost
        let wire = DeleteWire()
        let primary = try XCTUnwrap(Host.Primary(try wire.snapshot(), now: 10))
        let pending = Host.DeletionReceipt(now: { 10 })
        let host = Host(primary, testing: { request, active in
            if request["type"] as? String == DeleteWire.submit {
                XCTAssertFalse(pending.mayWrite)
                XCTAssertTrue(pending.receiving)
            }
            return wire.reply(request, active: active)
        })
        XCTAssertFalse(pending.mayWrite)
        XCTAssertTrue(pending.observe(until: 11.5))
        XCTAssertFalse(pending.receiving)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                defer { done.resume() }
                guard let roster = host.prepareDeletion(active: { pending.mayWrite }) else { return XCTFail() }
                let result = host.delete(from: roster, index: 1, receipt: pending, active: { pending.mayWrite })
                XCTAssertEqual(result, .applied)
                XCTAssertFalse(pending.mayWrite)
                XCTAssertEqual(host.delete(from: roster, index: 1, receipt: pending, active: { true }), .unconfirmed)
                XCTAssertEqual(pending.finish(result, requiring: nil), .applied)
                XCTAssertFalse(pending.observe(until: 12))
                XCTAssertEqual(pending.finish(result, requiring: nil), .unconfirmed)
                let direct = Host(primary, testing: { wire.reply($0, active: $1) })
                XCTAssertEqual(direct.delete(from: roster, index: 1, active: { true }), .applied)
            }
        }
        XCTAssertEqual(wire.sent.withLock { $0 }, [prepare, submit, submit])
    }

    func testLocalDeleteReceiptFreshPassesCannotRenewAuthentication() async throws {
        // The password is from 10 and counts until 40. It only has to last until the deletion has left, at 35.
        for end in [39, 44] {
            let (w, panel) = try await pausedDeletion(confirmAt: 35) { w, panel in
                for tick in 36...end {
                    w.clock.withLock { $0 = Double(tick) }
                    w.model.snapshot = try removing(w, pass: tick - 8)
                    XCTAssertEqual(panel.phase, .submitting)
                }
            }
            XCTAssertEqual(panel.phase, .applied)
            XCTAssertEqual(w.prompts, 1)
        }
    }

    /// The deletion has left. However old the status gets, or however long the next one takes, only its answer counts.
    func testADeletionOnItsWayWaitsForItsAnswerHoweverOldTheStatusGets() async throws {
        for gap in 0...3 {
            let (w, panel) = try await pausedDeletion { w, panel in
                if gap > 0 { w.model.snapshot = try removing(w) }
                w.clock.withLock { $0 = 20 }
                w.model.localEntry?.revalidate()
                XCTAssertEqual(panel.phase, .submitting, "\(gap)")
                if gap > 1 { w.model.snapshot = try removing(w, pass: gap == 2 ? 12 : 7) }
                XCTAssertEqual(panel.phase, .submitting, "\(gap)")
            }
            XCTAssertEqual(panel.phase, .applied, "\(gap)")
            XCTAssertEqual(w.prompts, 1)
        }
        // Another Briglia answers after the gap: that is no news about this one.
        let (_, panel) = try await pausedDeletion { w, _ in
            w.clock.withLock { $0 = 20 }
            var other = try removing(w, pass: 12)
            other.owner?.instanceID = String(repeating: "d", count: 32)
            w.model.snapshot = other
        }
        XCTAssertNotEqual(panel.phase, .applied)
    }

    /// The status gets too old between the press and the sending, or during the look at the list before Delete. Nothing has
    /// left then, so the same press goes on with the next status. It does that once, and nothing is ever sent twice.
    func testAPressThatIsTooLateToBeSentGoesOnWithTheNextStatus() async throws {
        typealias Phase = AssistantLocalDeletion.Phase
        let source = try DeleteWindow()
        let rows = try XCTUnwrap(source.model.assistantGridInput).snapshot.rows
        let primary = try XCTUnwrap(AssistantCreationHost.Primary(try source.wire.snapshot(), now: 10))
        for (deletes, step) in [(false, Phase.submitting), (true, .submitting), (true, .checking)] {
            for (times, jump) in [(1, 3.0), (2, 3.0), (1, 31.0)] where deletes || jump == 3 {
                let what = "\(deletes) \(step) \(times) \(jump)"
                let clock = OSAllocatedUnfairLock(initialState: 10.0)
                let observed = OSAllocatedUnfairLock(initialState: 9.0)
                let armed = OSAllocatedUnfairLock(initialState: false)
                let wire = DeleteWire()
                // The worker's next look at the time finds the status too old. The next status is there at once.
                let page = AssistantLocalDeletion(rows: rows, index: 1, revision: 41, primary: primary, now: {
                    if !Thread.isMainThread, armed.withLock({ let was = $0; $0 = false; return was }) {
                        let time = clock.withLock { $0 += jump; return $0 }
                        observed.withLock { $0 = time }
                    }
                    return clock.withLock { $0 }
                }, live: false, current: { observed.withLock { $0 } }, dismiss: {}, refresh: {})
                page.useTestHost({ wire.reply($0, active: $1) }, authenticate: { _, done in done(true); return {} })
                let notes = OSAllocatedUnfairLock(initialState: [String]())
                page.note = { line in notes.withLock { $0.append(line) } }
                page.open()
                await page.work?.value
                XCTAssertEqual(page.phase, .review, what)
                var left = times
                let watch = page.objectWillChange.sink { _ in
                    guard left > 0, page.phase == step else { return }
                    left -= 1
                    armed.withLock { $0 = true }
                }
                defer { watch.cancel() }
                func press() { deletes ? page.confirm() : page.save() }
                func settled() async {
                    repeat {
                        await page.pressing?.value
                        await page.work?.value
                    } while page.pressing != nil || page.phase == .submitting || page.phase == .checking
                }
                if deletes { page.requestAuthentication(source.model.l) } else { page.name = "Nina" }
                XCTAssertEqual(page.phase, deletes ? .confirm : .review, what)
                press()
                await settled()
                let changes = deletes ? submit : DeleteWire.edit
                if jump > 30 {
                    XCTAssertEqual(page.phase, .denied, what)
                    XCTAssertFalse(wire.sent.withLock { $0.contains(changes) }, what)
                    continue
                }
                if times > 1 {
                    XCTAssertEqual(page.phase, deletes ? .confirm : .review, what)
                    XCTAssertTrue(page.waiting, what)
                    XCTAssertFalse(wire.sent.withLock { $0.contains(changes) }, what)
                    press()
                    await settled()
                }
                XCTAssertEqual(page.phase, .applied, what)
                XCTAssertEqual(wire.sent.withLock { $0.filter { $0 == changes } }, [changes], what)
                XCTAssertEqual(notes.withLock { $0 }, [], what)
            }
        }
    }

    /// While it's still to be sent, a status that is too old or comes too late ends nothing.
    func testASaveThatHasNotLeftSurvivesALateStatus() async throws {
        for comes in [false, true] {
            let w = try DeleteWindow()
            let panel = try await w.open()
            panel.name = "Nina"
            panel.save()
            // The worker hasn't begun yet.
            w.clock.withLock { $0 = 13 }
            var next = try w.wire.snapshot()
            next.ownerObservedAt = 13
            next.pass = 2
            next.begun = 2
            if comes { w.model.snapshot = next } else { w.model.localEntry?.revalidate() }
            XCTAssertEqual(panel.phase, .submitting)
            await panel.work?.value
            if !comes {
                XCTAssertNotNil(panel.pressing)
                XCTAssertEqual(panel.phase, .review)
                XCTAssertEqual(panel.name, "Nina")
                w.model.snapshot = next
            }
            repeat {
                await panel.pressing?.value
                await panel.work?.value
            } while panel.pressing != nil || panel.phase == .submitting
            XCTAssertEqual(panel.phase, .applied)
            XCTAssertEqual(w.sent, [prepare, DeleteWire.edit])
        }
        // Another Briglia answers meanwhile: then it isn't sent at all.
        let w = try DeleteWindow()
        let panel = try await w.open()
        panel.name = "Nina"
        panel.save()
        w.clock.withLock { $0 = 13 }
        var other = try w.wire.snapshot()
        other.ownerObservedAt = 13
        other.owner?.instanceID = String(repeating: "d", count: 32)
        w.model.snapshot = other
        await panel.work?.value
        XCTAssertNil(panel.pressing)
        XCTAssertNotEqual(panel.phase, .applied)
        XCTAssertEqual(w.sent, [prepare])
    }

    /// The same for a new name. The page says that it couldn't be confirmed only without an answer, and the log says why.
    func testASaveOnItsWayWaitsForItsAnswerHoweverOldTheStatusGets() async throws {
        enum Case: CaseIterable { case old, late, listChanges, noAnswer, otherBriglia }
        for one in Case.allCases {
            let entered = XCTestExpectation(description: "Save received")
            let resume = DispatchSemaphore(value: 0)
            let w = try DeleteWindow(DeleteWire(count: 3) { call, payload in
                guard call == 2 else { return payload }
                entered.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 40), .success)
                return one == .noAnswer ? nil : payload
            })
            let panel = try await w.open()
            let notes = OSAllocatedUnfairLock(initialState: [String]())
            panel.note = { line in notes.withLock { $0.append(line) } }
            panel.name = "Nina"
            panel.save()
            let work = try XCTUnwrap(panel.work)
            let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
            XCTAssertEqual(result, .completed)
            do {
                defer { resume.signal() }
                w.clock.withLock { $0 = 20 }
                w.model.localEntry?.revalidate()
                XCTAssertEqual(panel.phase, .submitting, "\(one)")
                var next = try one == .listChanges ? removing(w) : w.wire.snapshot()
                next.pass = 12
                next.begun = 12
                next.ownerObservedAt = one == .late ? 14 : 20
                // While the list is written, Briglia leaves out whether there are others, and the runner is checked anew.
                if one == .listChanges { next.extras = .init(state: .checking, ownedSupervisor: false, rows: [], revision: nil) }
                if one == .otherBriglia { next.owner?.instanceID = String(repeating: "d", count: 32) }
                if one != .old, one != .noAnswer { w.model.snapshot = next }
                if one != .otherBriglia { XCTAssertEqual(panel.phase, .submitting, "\(one)") }
                panel.save()
            }
            await work.value
            switch one {
            case .old, .late, .listChanges:
                XCTAssertEqual(panel.phase, .applied, "\(one)")
                XCTAssertEqual(notes.withLock { $0 }, [], "\(one)")
            case .noAnswer:
                XCTAssertEqual(panel.phase, .unconfirmed)
                XCTAssertEqual(notes.withLock { $0 }, ["settings page: unconfirmed, no answer, status 11.0 s old"])
            case .otherBriglia: XCTAssertNotEqual(panel.phase, .applied)
            }
            XCTAssertEqual(w.sent, [prepare, DeleteWire.edit], "\(one)")
        }
    }

    func testLocalDeleteReceiptSendsNothingOnceThePasswordIsOver() async throws {
        typealias Host = AssistantCreationHost
        let wire = DeleteWire()
        let primary = try XCTUnwrap(Host.Primary(try wire.snapshot(), now: 10))
        let clock = OSAllocatedUnfairLock(initialState: 10.0)
        let late = Host.DeletionReceipt(now: { clock.withLock { $0 } })
        XCTAssertTrue(late.observe(until: 12.5, sendBefore: 11))
        XCTAssertTrue(late.mayWrite)
        clock.withLock { $0 = 11 }
        XCTAssertFalse(late.mayWrite)
        XCTAssertFalse(late.observe(until: 13.5, sendBefore: 11))
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                defer { done.resume() }
                let host = Host(primary, testing: { wire.reply($0, active: $1) })
                guard let roster = host.prepareDeletion(active: { true }) else { return XCTFail() }
                XCTAssertEqual(host.delete(from: roster, index: 1, receipt: late, active: { true }), .unconfirmed)
            }
        }
        XCTAssertEqual(wire.sent.withLock { $0 }, [prepare])
    }

    func testLocalSettingsAndDeletionSayWhatClosingDoesWhileTheyWait() async throws {
        let w = try DeleteWindow()
        let panel = try await w.open(0)
        let sheet = AssistantLocalDeletionSheet(panel: panel, lang: .en)
        XCTAssertEqual(sheet.leaveLabel, "Cancel")
        panel.name = "Nina"
        panel.save()
        XCTAssertEqual(panel.phase, .submitting)
        XCTAssertEqual(sheet.leaveLabel, "Close")
        XCTAssertEqual(sheet.message, "Saving… If you close now, the change may still go through.")
        let work = try XCTUnwrap(panel.work)
        await work.value
        XCTAssertEqual(panel.phase, .applied)

        _ = try await pausedDeletion { _, panel in
            let sheet = AssistantLocalDeletionSheet(panel: panel, lang: .en)
            XCTAssertEqual(sheet.leaveLabel, "Close")
            XCTAssertEqual(sheet.message, "Deleting… If you close now, check the assistant list.")
        }
    }

    func testLocalDeleteReceiptOnlyCorrelatedNextRevisionAndRefreshOnce() async throws {
        let changes: [@Sendable (String) -> String?] = [
            { _ in nil }, { _ in "wrong-ref" }, { _ in "{}" },
            { $0.replacingOccurrences(of: #""revision":42"#, with: #""revision":43"#) },
            { $0.replacingOccurrences(of: #""revision":42"#, with: #""revision":41"#) },
            { $0.replacingOccurrences(of: #""op_id":""#, with: #""op_id":"X"#) },
            { $0.replacingOccurrences(of: DeleteWire.extraKey, with: DeleteWire.key) },
            { $0.replacingOccurrences(of: DeleteWire.key, with: DeleteWire.extraKey) },
            { $0.replacingOccurrences(of: "000000000002", with: "000000000001") },
            { $0.replacingOccurrences(of: "extra-2", with: "extra-1") },
            { $0.replacingOccurrences(of: #""applied","revision":42"#, with: #""stale""#) }
        ]
        for change in changes {
            let (w, panel) = try await pausedDeletion(reply: change) { w, _ in
                w.model.snapshot = try removing(w)
            }
            XCTAssertEqual(panel.phase, .unconfirmed)
            XCTAssertEqual(w.refreshes, 1)
            w.answer?(HostReply(code: "ok", snapshot: try removed(w)))
            XCTAssertNotEqual(panel.phase, .applied)
            XCTAssertEqual(w.refreshes, 1)
        }
    }

    func testLocalDeleteReceiptForeignReplacedStaleOrCompetingSnapshotCannotRecover() async throws {
        let changes: [(inout Snapshot) -> Void] = [
            { $0.starter = "new" }, { $0.installationID = "changed" }, { $0.owner?.pid = 99 },
            { $0.owner?.startTime = 51 }, { $0.owner?.image = 4 }, { $0.ownerParentedHere = false },
            { $0.owner?.instanceID = String(repeating: "d", count: 32) },
            { $0.adoption?.dataRoot = "/other" }, { $0.adoption?.cliVersion = "1.1" },
            { $0.leaseHeld = false }, { $0.launch?.crashes = 1 }, { $0.owner?.admissionOpen = false },
            { $0.owner?.registry = false }, { $0.owner?.supervisor = nil }, { $0.owner?.updates?.activeUnreadable = true },
            { $0.owner?.runner = RunnerFacts(api: 1, mainGeneration: "00000000-0000-4000-8000-000000000006", hasExtras: nil) },
            { $0.extras = nil }, { $0.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil) },
            { $0.extras = .init(state: .unavailable, ownedSupervisor: true, rows: [], revision: nil) },
            { $0.extras = .init(state: .unavailable, ownedSupervisor: false, rows: [], revision: DeleteWire.instance) },
            { $0.pass = 1; $0.begun = 1 }, { $0.begun = 3 }, { $0.ownerObservedAt = 9 }, { $0.ownerObservedAt = 11 }
        ]
        for change in changes {
            let (w, panel) = try await pausedDeletion { w, _ in
                var invalid = try removing(w)
                change(&invalid)
                w.model.snapshot = invalid
                w.model.snapshot = try removing(w)
            }
            XCTAssertNotEqual(panel.phase, .applied)
            XCTAssertEqual(w.prompts, 1)
        }
        for loss in 0...3 {
            let (w, panel) = try await pausedDeletion { w, panel in
                w.model.snapshot = try removing(w)
                switch loss {
                case 0: w.model.question = Questions.noAnswer(w.model.l)
                case 1: w.model.snapshot = nil
                case 2: panel.work?.cancel()
                default: w.view.deletionPresented.wrappedValue = false
                }
                w.model.question = nil
                w.model.snapshot = try removing(w)
            }
            XCTAssertNotEqual(panel.phase, .applied)
            XCTAssertEqual(w.prompts, 1)
        }
    }

    func testLocalDeleteReceiptRejectsWrongSurvivorsAndRegression() async throws {
        for loss in 0...9 {
            let (w, panel) = try await pausedDeletion(count: 4) { w, _ in
                var next = try removed(w)
                let rows = try XCTUnwrap(next.extras?.rows)
                switch loss {
                case 0: next = try removed(w, activity: 43)
                case 1: next.extras = try w.wire.snapshot().extras
                case 2: next.owner?.supervisor = false
                case 3:
                    next.displayActivity = nil
                    next.extras = .init(state: .running, ownedSupervisor: true, rows: [rows[0], rows[0]],
                                        revision: DeleteWire.instance)
                case 4:
                    next.displayActivity = try XCTUnwrap(AssistantDisplayActivity([
                        "schema": 1, "main_generation": w.wire.generation(0), "revision": 42,
                        "extras": rows.reversed().map { ["id": $0.profile, "generation": $0.generation, "state": "off"] }
                    ] as DeleteWire.Object))
                case 5:
                    w.model.snapshot = next
                    w.clock.withLock { $0 = 11 }
                    next = try removing(w, pass: 3)
                case 6:
                    w.model.snapshot = try removing(w)
                case 7:
                    next = try w.wire.snapshot(revision: 42)
                    next.pass = 2
                    next.begun = 2
                    next.ownerObservedAt = 10
                case 8:
                    next.displayActivity = nil
                    let replaced = Snapshot.Extras.Row(profile: rows[1].profile, generation: w.wire.generation(5),
                                                       enabled: false, state: "disabled", canRetry: false)
                    next.extras = .init(state: .running, ownedSupervisor: true, rows: [rows[0], replaced],
                                        revision: DeleteWire.instance)
                default:
                    w.model.snapshot = try removing(w)
                    next = try w.wire.snapshot()
                }
                w.model.snapshot = next
            }
            XCTAssertNotEqual(panel.phase, .applied)
            XCTAssertEqual(w.prompts, 1)
        }
    }
}
#endif
