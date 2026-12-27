#if DEBUG
import AppKit
import Combine
import Foundation
import os
import XCTest
@testable import BrigliaUI
@testable import HostKit

private final class EntryGate: Sendable {
    let entered = XCTestExpectation(description: "Local request")
    let resume = DispatchSemaphore(value: 0)
    let activeAfterPause = OSAllocatedUnfairLock(initialState: Bool?.none)

    func pause(_ active: () -> Bool) {
        entered.fulfill()
        XCTAssertEqual(resume.wait(timeout: .now() + 40), .success)
        activeAfterPause.withLock { $0 = active() }
    }

    func wait() async throws {
        let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
        XCTAssertEqual(result, .completed)
        if result != .completed { throw CancellationError() }
    }
}

private enum EntryWire {
    typealias Object = [String: Any]
    static let main = "00000000-0000-4000-8000-000000000001"
    static let extra = "00000000-0000-4000-8000-000000000002"
    static let created = "00000000-0000-4000-8000-000000000003"
    static let instance = String(repeating: "a", count: 32)
    static let key = String(repeating: "b", count: 64)
    static let basis = String(repeating: "c", count: 64)
    static let prepare = "assistant_create_prepare"
    static let create = "assistant_create"
    static let settings = "assistant_delete_prepare"
    static let edit = "assistant_edit"

    static func snapshot(multi: Bool = false) throws -> Snapshot {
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
        var facts: Object = ["runner_api": 1, "registry": multi, "has_extras": multi, "supervisor": multi]
        if multi {
            facts["main_generation"] = main
            let row = Snapshot.Extras.Row(profile: "home", generation: extra, enabled: false,
                                          state: "disabled", canRetry: false)
            s.extras = .init(state: .running, ownedSupervisor: true, rows: [row], revision: instance)
        }
        s.owner = try XCTUnwrap(OwnerStatus.decode([
            "instance_id": instance, "pid": 88, "start_time": 50, "image": 3, "host_api": 1,
            "owner": ["kind": "host", "tty": false] as Object, "task": ["active": true],
            "intent_counter": 4, "data_root": "/synthetic/data", "mode": "full", "admission": "open",
            "assistants": facts
        ]))
        return s
    }

    enum Mode: Equatable, Sendable {
        case normal, legacy, malformed, lost, wrongID, refused
        /// The request of this type is answered with a reason: nothing was started.
        case error(String, on: String)
        /// Create comes back with this code instead of an assistant.
        case result(String)
    }

    static func reply(_ request: Object, multi: Bool, mode: Mode) -> Object? {
        func encode(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
        guard let type = request["type"] as? String, let ref = request["ref"] as? String else { return nil }
        if case .error(let reason, on: type) = mode {
            return ["type": type + "_result", "ref": ref, "ok": false, "error": reason]
        }
        var reply: Object = ["type": type + "_result", "ref": ref, "ok": true]
        let target = #"{"id":"default","generation":"\#(main)","key":"\#(key)"}"#
        let second = multi ? #",{"id":"home","generation":"\#(extra)","character":"ginger","name":"Home","state":"off"}"# : ""
        let first = #"{"id":"default","generation":"\#(main)","key":"\#(key)","character":"bree","name":"Desk","state":"working"}"#
        let directory = encode(#"{"v":1,"complete":true,"key":"\#(key)","revision":41,"name":"My Mac","can_create":true,"entries":[\#(first)\#(second)]}"#)
        if type == settings {
            reply["directory"] = directory
        } else if type == edit {
            guard let encoded = request["operation"] as? String, let bytes = Data(base64Encoded: encoded),
                  let operation = JSONValue.object(bytes), let id = operation["op_id"] as? String else { return nil }
            XCTAssertEqual(JSONValue.int(operation["revision"]), 41)
            XCTAssertEqual(operation["name"] as? String, "Nina")
            XCTAssertNil(operation["character"])
            reply["result"] = encode(#"{"v":1,"action":"edit","op_id":"\#(id)","computer":"\#(key)","target":\#(target),"code":"applied","revision":42}"#)
        } else if type == prepare {
            if mode == .legacy { return nil }
            if mode == .malformed { return reply }
            let model = #"{"id":"mini","label":"Small","efforts":["low","high"],"default_effort":"low"}"#
            let provider = #"{"id":"openai","label":"First","model":"mini","effort":"low","models":[\#(model)]}"#
            reply["directory"] = directory
            reply["picker"] = encode(#"{"v":2,"computer":"\#(key)","target":\#(target),"basis":"\#(basis)","providers":[\#(provider)],"active":"openai"}"#)
        } else {
            guard type == create, let encoded = request["operation"] as? String,
                  let bytes = Data(base64Encoded: encoded), let operation = JSONValue.object(bytes),
                  let id = operation["op_id"] as? String else { XCTFail("Missing operation"); return nil }
            XCTAssertEqual(JSONValue.int(operation["revision"]), 41)
            if mode == .lost { return nil }
            let header = #"{"v":1,"action":"create","op_id":"\#(mode == .wrongID ? extra : id)","computer":"\#(key)","target":"#
            var code: String? = mode == .refused ? "name_taken" : nil
            if case .result(let other) = mode { code = other }
            let result = code.map { target + #","code":"\#($0)"}"# }
                ?? #"{"id":"work","generation":"\#(created)"},"code":"applied","revision":42}"#
            reply["result"] = encode(header + result)
        }
        return reply
    }
}

@MainActor
private final class EntryWindow {
    let model: AppModel
    private let requests = OSAllocatedUnfairLock(initialState: [String]())
    let clock = OSAllocatedUnfairLock(initialState: 10.0)
    var sent: [String] { requests.withLock { $0 } }
    var expectedRequest = HostRequest.snapshot
    private(set) var observations = 0
    var answer: ((HostReply?) -> Void)?

    init(visible: Bool = true, multi: Bool = false, mode: EntryWire.Mode = .normal,
         preparing: EntryGate? = nil, submitting: EntryGate? = nil) throws {
        let read = Read()
        model = AppModel(localCreationReply: { [requests] object, active in
            XCTAssertFalse(Thread.isMainThread)
            let type = object["type"] as? String ?? ""
            requests.withLock { $0.append(type) }
            (type == EntryWire.prepare ? preparing : submitting)?.pause(active)
            return EntryWire.reply(object, multi: multi, mode: mode)
        }, now: { [clock] in clock.withLock { $0 } }, send: { request, reply in
            XCTAssertEqual(request, read.window?.expectedRequest)
            if request == .snapshot { read.window?.observations += 1 }
            read.window?.answer = reply
        })
        read.window = self
        model.background = .enabled
        model.onboarding.termsAccepted = Onboarding.termsVersion
        model.onboarding.warningAccepted = Onboarding.warningVersion
        model.onboarding.setupCompleted = true
        model.snapshot = try EntryWire.snapshot(multi: multi)
        if visible { model.mainWindow(visible: true) }
    }

    private final class Read { weak var window: EntryWindow? }

    var view: MainWindowView {
        MainWindowView(face: model.face, lang: model.lang, model: model, assistants: model.assistantGridInput)
    }

    func open() async throws -> AssistantCreationPanel {
        let action = try XCTUnwrap(model.newAssistantMenuAction)
        action({})
        let work = try XCTUnwrap(model.localEntry?.preparation)
        await work.value
        return try XCTUnwrap(model.localEntry?.panel)
    }

    func publish(automatic: Bool) throws -> AssistantGridInput {
        let owner = try XCTUnwrap(automatic ? model.reserveWindowDisplay() : model.beginAssistantGrid())
        let a = try XCTUnwrap(model.snapshot?.adoption)
        let hash = String(repeating: "ab", count: 20)
        XCTAssertTrue(owner.bindDisplayOnly(adoptedExecutable: a.executable, expectedCDHash: hash,
                                            installationID: "display", computer: "Display only"))
        let first = #"{"character":"bree","generation":"\#(EntryWire.main)","id":"default","name_b64":"QnJlZQ=="}"#
        let second = #"{"character":"ginger","generation":"\#(EntryWire.extra)","id":"home","name_b64":"SG9tZQ=="}"#
        let line = #"{"members":[\#(first),\#(second)],"ok":true,"responder_cdhash":"\#(hash)","revision":3,"schema":1}"#
        let finish = try XCTUnwrap(owner.nextDisplayRead())
        XCTAssertTrue(finish(.init(executable: a.executable, processCDHash: hash, profileID: "default",
                                   arguments: AssistantDisplayRoster.arguments, input: nil, status: 0,
                                   output: Data((line + "\n").utf8)),
                             .init(adoption: a, installationID: "display", installedCDHash: hash)))
        return try XCTUnwrap(model.assistantGridInput)
    }
}

@MainActor
final class AssistantLocalEntryTests: XCTestCase {
    private func submit(_ panel: AssistantCreationPanel) throws -> Task<Void, Never> {
        let sheet = AssistantCreationSheet(panel: panel, lang: .en)
        let shown = sheet.draft.display
        let work = try XCTUnwrap(sheet.create(from: shown) { XCTFail("Unexpected dismissal") })
        XCTAssertNil(sheet.create(from: shown) { XCTFail("Duplicate submission") })
        return work
    }

    func testLocalEntrySoloMenuWaitsForVisibleWindowAndConfirmation() async throws {
        let w = try EntryWindow(visible: false)
        let m = w.model
        let click = try XCTUnwrap(m.newAssistantMenuAction)
        var openings = 0
        let observer = m.objectWillChange.sink { _ in click { XCTFail("Reentered") } }
        click { openings += 1 }
        click { openings += 1 }
        XCTAssertEqual(openings, 1)
        XCTAssertNil(m.localEntry?.preparation)
        m.mainWindow(visible: true)
        let work = try XCTUnwrap(m.localEntry?.preparation)
        await work.value
        observer.cancel()
        let panel = try XCTUnwrap(m.localEntry?.panel)
        XCTAssertNil(w.view.tiles)
        XCTAssertTrue(w.view.creationPresented.wrappedValue)
        XCTAssertNil(m.newAssistantMenuAction)
        XCTAssertEqual(w.sent, [EntryWire.prepare])
        XCTAssertFalse(panel.draft.input.grid.installationID.isEmpty)
        panel.draft.rename("Work")
        let nested = panel.objectWillChange.sink { _ in XCTAssertNil(panel.create(from: panel.draft.display)) }
        try await submit(panel).value
        nested.cancel()
        XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
        XCTAssertEqual(w.observations, 1)
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertTrue(m.localEntry?.panel === panel)
        XCTAssertNil(m.assistantGridInput)
        var observed = try EntryWire.snapshot(multi: true)
        observed.pass = 2
        observed.begun = 2
        let refresh = try XCTUnwrap(w.answer)
        refresh(HostReply(code: "ok", snapshot: observed))
        XCTAssertEqual(m.snapshot?.pass, 2)
        XCTAssertTrue(m.localEntry?.panel === panel)
        XCTAssertNil(m.assistantGridInput)
        let sheet = AssistantCreationSheet(panel: panel, lang: .it)
        XCTAssertEqual(sheet.message(panel.phase), "Work è stato creato e si sta avviando.")
        sheet.close { XCTAssertEqual(panel.phase, .closed) }
        XCTAssertNil(m.localEntry?.panel)
        XCTAssertEqual(w.observations, 1)
    }

    func testLocalEntryAutomaticFooterAndUnchangedManualActions() async throws {
        for automatic in [false, true] {
            let w = try EntryWindow(multi: true)
            let input = try w.publish(automatic: automatic)
            let create = AssistantGridAction.newAssistant(installationID: "display")
            XCTAssertFalse(input.snapshot.allows(create))
            input.perform(create)
            XCTAssertNil(w.model.localEntry?.preparation)
            let tiles = try XCTUnwrap(w.view.tiles)
            if automatic {
                let click = try XCTUnwrap(tiles.createAction)
                click()
                click()
                let work = try XCTUnwrap(w.model.localEntry?.preparation)
                await work.value
                let panel = try XCTUnwrap(w.model.localEntry?.panel)
                XCTAssertEqual(panel.draft.input.rosterRevision, 41)
                XCTAssertEqual(panel.draft.mainName, "Desk")
                XCTAssertNotEqual(panel.draft.input.grid.installationID, "display")
                XCTAssertTrue(w.model.assistantGridInput?.snapshot.publication === input.snapshot.publication)
                try await submit(panel).value
                XCTAssertEqual(panel.phase, .applied)
                XCTAssertEqual(w.observations, 1)
                w.model.mainWindow(visible: false)
                w.model.mainWindow(visible: true)
                click()
                XCTAssertNil(w.model.localEntry?.preparation)
                XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
            } else {
                XCTAssertNil(tiles.createAction)
                XCTAssertNil(w.model.newAssistantMenuAction)
                let grid = try XCTUnwrap(AssistantGridSnapshot(computer: "Manual", rows: input.snapshot.rows,
                                                               canCreate: true, canManagePhones: false))
                var actions: [AssistantGridAction] = []
                let manual = MainWindowView(face: w.model.face, lang: .en, model: w.model,
                                            assistants: .init(snapshot: grid) { actions.append($0) })
                let press = try XCTUnwrap(manual.tiles?.createAction)
                press()
                XCTAssertEqual(actions, [create])
                XCTAssertTrue(w.sent.isEmpty)
            }
        }
    }

    func testOneAssistantWindowOffersANewAssistantOnlyWhenPossible() async throws {
        let w = try EntryWindow()
        let m = w.model
        let ready = m.snapshot
        XCTAssertTrue(w.view.offersNewAssistant)
        // A reading that is a little too old changes nothing on the button, but opens nothing either.
        m.snapshot?.ownerObservedAt = 1
        XCTAssertTrue(w.view.offersNewAssistant)
        XCTAssertNotNil(w.view.newAssistant)
        XCTAssertNil(m.newAssistantMenuAction)
        // After a longer silence it is still in its place, without its action.
        w.clock.withLock { $0 = 17 }
        XCTAssertTrue(w.view.offersNewAssistant)
        XCTAssertNil(w.view.newAssistant)
        w.clock.withLock { $0 = 10 }
        // Off, and a list that can't be read at the moment: no button.
        m.snapshot = ready
        m.snapshot?.view = "off"
        XCTAssertFalse(w.view.offersNewAssistant)
        m.snapshot = ready
        m.snapshot?.owner?.runner = nil
        XCTAssertFalse(w.view.offersNewAssistant)
        m.snapshot = ready
        let click = try XCTUnwrap(w.view.newAssistant)
        click()
        click()
        let work = try XCTUnwrap(m.localEntry?.preparation)
        await work.value
        XCTAssertNotNil(m.localEntry?.panel)
        XCTAssertEqual(w.sent, [EntryWire.prepare])
        // Still in its place under the open form.
        XCTAssertTrue(w.view.offersNewAssistant)
        XCTAssertNil(w.view.newAssistant)
    }

    func testNewAssistantAndTheNamePressedWhileTheStatusIsTooOldOpenWithTheNextOne() async throws {
        for (press, name) in [("menu", false), ("window", false), ("name", true)] {
            let w = try EntryWindow()
            let m = w.model
            w.clock.withLock { $0 = 12.8 }
            XCTAssertNil(m.newAssistantMenuAction)
            XCTAssertNil(m.newAssistantHint)
            var shown = 0
            // Of two presses the last one counts, and it opens one page.
            try XCTUnwrap(name ? w.view.newAssistant : w.view.assistantSettings)()
            switch press {
            case "menu": try XCTUnwrap(m.newAssistantPress)({ shown += 1 })
            case "window": try XCTUnwrap(w.view.newAssistant)()
            default: try XCTUnwrap(w.view.assistantSettings)()
            }
            let waiting = try XCTUnwrap(m.localEntry?.pressing)
            XCTAssertEqual(shown, press == "menu" ? 1 : 0, "the window comes at once")
            XCTAssertNil(m.localEntry?.preparation)
            XCTAssertNil(m.localEntry?.deletion)
            XCTAssertTrue(w.sent.isEmpty)
            m.snapshot?.ownerObservedAt = 12.8
            await waiting.value
            if let work = m.localEntry?.preparation { await work.value }
            if let work = m.localEntry?.deletion?.work { await work.value }
            XCTAssertEqual(m.localEntry?.panel != nil, !name, press)
            XCTAssertEqual(m.localEntry?.deletion != nil, name, press)
            XCTAssertEqual(w.sent, [name ? EntryWire.settings : EntryWire.prepare], press)
        }
    }

    func testTheMenuSaysWhyNewAssistantIsGrey() throws {
        let w = try EntryWindow()
        let m = w.model
        let ready = m.snapshot
        XCTAssertNotNil(m.newAssistantMenuAction)
        XCTAssertNil(m.newAssistantHint, "nothing to explain while it can be pressed")
        for (lang, off, restart, open, full) in [
            (Lang.en, "Turn Briglia on to make changes", "You can make changes after the restart", "First finish what is open", "8 of 8 assistants"),
            (.it, "Accendi Briglia per fare modifiche", "Potrai fare modifiche dopo il riavvio", "Prima completa ciò che è aperto", "8 assistenti su 8")
        ] {
            m.lang = lang
            m.snapshot = Screenshots.snap(view: "off", desired: "stopped")
            XCTAssertNil(m.newAssistantMenuAction)
            XCTAssertEqual(m.newAssistantHint, off)
            // The app was updated, and the first assistant is at work.
            m.snapshot = ready
            m.snapshot?.ownerParentedHere = false
            m.snapshot?.pending = .init(id: "r", kind: "restart", phase: "handover", whenIdle: true, decision: "busy", targetOwned: true)
            XCTAssertNil(m.newAssistantMenuAction)
            XCTAssertEqual(m.newAssistantHint, restart)
            XCTAssertFalse(w.view.offersNewAssistant)
            XCTAssertEqual(w.view.face.hint, restart, "the window says the same")
            // Starting and the like: the line at the top says it.
            m.snapshot = Screenshots.snap(view: "starting") { $0.launch = .init(phase: "running") }
            XCTAssertNil(m.newAssistantMenuAction)
            XCTAssertNil(m.newAssistantHint)
            m.snapshot = ready
            m.question = Questions.updateFirst(m.l)
            XCTAssertEqual(m.newAssistantHint, open)
            m.question = nil
            m.snapshot?.extras = .init(state: .running, ownedSupervisor: true, rows: (1...7).map {
                .init(profile: "a-\($0)", generation: UUID().uuidString, enabled: true, state: "running", canRetry: false)
            }, revision: nil)
            XCTAssertEqual(m.newAssistantHint, full)
        }
    }

    /// Briglia runs, and its program is reached through a link: other assistants aren't possible yet, and that is said.
    func testNewAssistantSaysThatALinkLeadsToTheProgram() throws {
        let w = try EntryWindow()
        let m = w.model
        for (lang, linked) in [(Lang.en, "Not possible while a symbolic link leads to Briglia's program"),
                               (.it, "Non è possibile finché un link simbolico porta al programma di Briglia")] {
            m.lang = lang
            for real in ["/synthetic/bin/engine", "/synthetic/files/bin/engine"] {
                m.snapshot?.owner = try XCTUnwrap(OwnerStatus.decode([
                    "instance_id": EntryWire.instance, "pid": 88, "start_time": 50, "image": 3, "host_api": 1,
                    "owner": ["kind": "host", "tty": false] as [String: Any], "task": ["active": false],
                    "intent_counter": 4, "data_root": "/synthetic/data", "mode": "full", "admission": "open",
                    "updates": ["schema": 1, "generation": 4, "executable": real, "active": NSNull()] as [String: Any],
                    "assistants": ["runner_api": 1, "registry": false, "has_extras": false, "supervisor": false] as [String: Any]
                ]))
                let direct = real == m.snapshot?.adoption?.executable
                XCTAssertEqual(w.view.offersNewAssistant, direct)
                XCTAssertEqual(m.newAssistantMenuAction != nil, direct)
                XCTAssertEqual(m.newAssistantHint, direct ? nil : linked)
                XCTAssertEqual(w.view.face.hint, direct ? nil : linked, "the window says the same")
            }
        }
    }

    /// 0.2.86 says only whether a list and a supervisor exist.
    func testNewAssistantAsksForTheUpdateOfAnOldBriglia() throws {
        let w = try EntryWindow()
        let m = w.model
        let old = try XCTUnwrap(OwnerStatus.decode([
            "instance_id": EntryWire.instance, "pid": 88, "start_time": 50, "image": 3, "host_api": 1,
            "sequence": 142, "version": "0.2.86", "capabilities": ["unified_updates"],
            "owner": ["kind": "host", "tty": false] as [String: Any], "task": ["active": false],
            "intent_counter": 4, "data_root": "/synthetic/data", "mode": "full", "admission": "open",
            "assistants": ["registry": false, "supervisor": false]
        ]))
        for lang in [Lang.en, .it] {
            m.lang = lang
            m.snapshot?.owner = old
            XCTAssertTrue(m.needsNewerBriglia)
            XCTAssertTrue(w.view.offersNewAssistant)
            var shown = 0
            let click = try XCTUnwrap(m.newAssistantMenuAction)
            click { shown += 1 }
            click { shown += 1 }
            XCTAssertEqual(shown, 2)
            XCTAssertEqual(m.question, Questions.updateFirst(L(lang, name: m.name)))
            XCTAssertNil(m.newAssistantMenuAction)
            m.question = nil
        }
        XCTAssertNil(m.localEntry?.preparation)
        XCTAssertNil(m.localEntry?.panel)
        XCTAssertTrue(w.sent.isEmpty)
    }

    func testOneAssistantWindowOpensItsSettingsFromItsName() async throws {
        let w = try EntryWindow()
        let open = try XCTUnwrap(w.view.assistantSettings)
        open()
        open()
        let page = try XCTUnwrap(w.model.localEntry?.deletion)
        XCTAssertTrue(w.view.deletionPresented.wrappedValue)
        XCTAssertNil(w.view.assistantSettings)
        let loading = try XCTUnwrap(page.work)
        await loading.value
        XCTAssertEqual(page.phase, .review)
        XCTAssertEqual(page.name, "Desk")
        XCTAssertEqual(page.characters, AssistantCharacter.allCases)
        XCTAssertFalse(page.canDelete || page.canSave)
        page.name = "Nina"
        page.save()
        page.save()
        let saving = try XCTUnwrap(page.work)
        await saving.value
        XCTAssertEqual(page.phase, .applied)
        XCTAssertEqual(w.sent, [EntryWire.settings, EntryWire.edit])
        XCTAssertEqual(w.observations, 1)
        page.close()
        XCTAssertNotNil(w.view.assistantSettings)
        w.model.snapshot?.view = "off"
        XCTAssertNil(w.view.assistantSettings)
    }

    func testTheWindowOffersEverythingAgainAfterTheLastOtherAssistantIsDeleted() async throws {
        let w = try EntryWindow(multi: true)
        XCTAssertTrue(w.model.face.hasExtras)
        // Briglia's own list names nobody else now. What started the deleted one is still on and stays on.
        w.model.snapshot?.extras = .init(state: .running, ownedSupervisor: true, rows: [], revision: EntryWire.instance)
        w.model.snapshot?.owner?.runner = RunnerFacts(api: 1, mainGeneration: EntryWire.main, hasExtras: false)
        XCTAssertNil(w.view.tiles)
        XCTAssertFalse(w.model.face.hasExtras)
        XCTAssertTrue(w.view.offersNewAssistant)
        XCTAssertNotNil(w.view.newAssistant)
        let gear = try XCTUnwrap(w.view.assistantSettings)
        gear()
        XCTAssertNotNil(w.model.localEntry?.deletion)
        w.model.localEntry?.deletion?.close()
        // Without that word from the list, or with a name in it, there may be others.
        w.model.snapshot?.owner?.runner = RunnerFacts(api: 1, mainGeneration: EntryWire.main, hasExtras: nil)
        XCTAssertTrue(w.model.face.hasExtras)
        XCTAssertFalse(w.view.offersNewAssistant)
        w.model.snapshot?.owner?.runner = RunnerFacts(api: 1, mainGeneration: EntryWire.main, hasExtras: false)
        w.model.snapshot?.extras = try EntryWire.snapshot(multi: true).extras
        XCTAssertTrue(w.model.face.hasExtras)
        XCTAssertFalse(w.view.offersNewAssistant)
    }

    func testGridNamesTheFirstAssistantsAIAndPhonesOpensPairing() async throws {
        let w = try EntryWindow(multi: true)
        w.model.snapshot?.owner?.display.provider = "OpenRouter"
        w.model.snapshot?.owner?.display.model = "DeepSeek V4.1 Flash"
        let input = try w.publish(automatic: true)
        var actions: [Action] = []
        var view = w.view
        view.perform = { actions.append($0) }
        let tiles = try XCTUnwrap(view.tiles)
        XCTAssertEqual(tiles.knownProvider(at: 0), "OpenRouter · DeepSeek V4.1 Flash")
        XCTAssertEqual(tiles.knownProvider(at: 0), w.model.face.provider)
        // This list names no AI. None is made up for the others or borrowed from the first.
        XCTAssertNil(tiles.knownProvider(at: 1))
        XCTAssertEqual(input.snapshot.rows.map(\.provider), ["", ""])
        let phones = try XCTUnwrap(tiles.phonesAction)
        phones()
        XCTAssertEqual(actions, [.pair])
        w.model.perform(.pair)
        XCTAssertTrue(w.model.pairingWanted)
        XCTAssertTrue(w.sent.isEmpty)
    }

    /// From the press on, the tiles only say that they are being turned off. Nothing on them can be pressed.
    func testNothingOnTheTilesCanBePressedDuringOff() async throws {
        let w = try EntryWindow(multi: true)
        w.model.snapshot?.owner?.taskActive = false
        _ = try w.publish(automatic: true)
        XCTAssertNotNil(w.model.newAssistantMenuAction)
        let off = HostRequest.stop(instance: EntryWire.instance, confirmed: false)
        w.expectedRequest = off
        w.model.request(off)
        for taken in [false, true] {
            if taken { try XCTUnwrap(w.answer)(HostReply(code: "recorded", snapshot: w.model.snapshot)) }
            let tiles = try XCTUnwrap(w.view.tiles)
            XCTAssertEqual(tiles.input.snapshot.rows.map(\.state), [.stopping, .off])
            XCTAssertTrue(tiles.gears.isEmpty && tiles.localSettings.isEmpty && tiles.pickers.isEmpty && tiles.extraProviders.isEmpty)
            XCTAssertNil(tiles.localProvider)
            XCTAssertNil(tiles.createAction)
            XCTAssertNil(tiles.localRetry)
            XCTAssertNil(w.model.newAssistantMenuAction)
            XCTAssertEqual(w.model.face.press, .none)
        }
        XCTAssertTrue(w.sent.isEmpty)
    }

    func testLocalEntryUnavailableLegacyMalformedAndStale() async throws {
        for mode in [EntryWire.Mode.legacy, .malformed] {
            let w = try EntryWindow(mode: mode)
            let m = w.model
            let original = m.snapshot
            m.snapshot?.ownerObservedAt = 1
            XCTAssertNil(m.newAssistantMenuAction)
            m.snapshot = original
            m.lang = mode == .legacy ? .it : .en
            let click = try XCTUnwrap(m.newAssistantMenuAction)
            click({})
            let work = try XCTUnwrap(m.localEntry?.preparation)
            await work.value
            XCTAssertNil(m.localEntry?.panel)
            XCTAssertEqual(m.question?.title, mode == .legacy ? "Al momento non puoi creare un assistente."
                : "You can't create an assistant right now.")
            m.question = nil
            click({})
            XCTAssertNil(m.localEntry?.preparation)
            XCTAssertEqual(w.sent, [EntryWire.prepare])
            XCTAssertEqual(w.observations, 0)
        }
    }

    func testLocalEntryNoDeferredOpeningAfterLossOrReplacement() async throws {
        let w = try EntryWindow(visible: false)
        let m = w.model
        let first = try XCTUnwrap(m.newAssistantMenuAction)
        let original = m.snapshot
        first {
            m.snapshot?.owner?.instanceID = String(repeating: "d", count: 32)
            m.snapshot = original
        }
        m.mainWindow(visible: true)
        first { XCTFail("Retired menu action") }
        XCTAssertNil(m.localEntry?.preparation)
        XCTAssertTrue(w.sent.isEmpty)
    }

    func testLocalEntryPrepareCancelledAndLatePanelDiscarded() async throws {
        for close in [true, false] {
            let gate = EntryGate()
            let w = try EntryWindow(preparing: gate)
            let m = w.model
            let click = try XCTUnwrap(m.newAssistantMenuAction)
            click({})
            let work = try XCTUnwrap(m.localEntry?.preparation)
            try await gate.wait()
            if close {
                m.mainWindow(visible: false)
                m.mainWindow(visible: true)
            } else {
                m.snapshot?.pending = .init(id: "stop", kind: "stop", phase: "waiting")
                m.snapshot?.pending = nil
            }
            XCTAssertTrue(work.isCancelled)
            gate.resume.signal()
            await work.value
            XCTAssertEqual(gate.activeAfterPause.withLock { $0 }, false)
            XCTAssertNil(m.localEntry?.panel)
            XCTAssertNil(m.question)
            XCTAssertEqual(w.sent, [EntryWire.prepare])
        }
    }

    func testLocalEntryLosesEligibilityPermanently() async throws {
        let losses: [(AppModel) -> Void] = [
            { $0.background = .unknown },
            { $0.question = Questions.noAnswer($0.l) },
            { $0.routeSession = RouteSession(target: nil, attempt: 0, read: 0, changes: 0) },
            { $0.pairingWanted = true },
            { $0.providerInFlight = ["applying"] },
            { $0.settings.providers.sheet = ProviderSheet(page: .openrouter) },
            { $0.snapshot?.owner?.admissionOpen = false },
            { $0.snapshot?.owner?.image = 4 },
            { $0.snapshot?.starter = "other" },
            { $0.snapshot?.adoption?.executable = "/synthetic/other" },
            { $0.snapshot?.shuttingDown = true },
            { $0.prepareToQuit() }
        ]
        for lose in losses {
            let w = try EntryWindow()
            let panel = try await w.open()
            let original = w.model.snapshot
            lose(w.model)
            w.model.snapshot = original
            XCTAssertNil(w.model.localEntry?.panel)
            XCTAssertEqual(panel.phase, .unavailable)
            XCTAssertNil(panel.create(from: panel.draft.display))
            XCTAssertEqual(w.sent, [EntryWire.prepare])
        }
    }

    /// An update check changes nothing here. A real update ends the form, and the window says why.
    func testLocalEntryGoesOnDuringAnUpdateCheckAndNamesARealUpdate() async throws {
        let w = try EntryWindow()
        w.model.checkForUpdates()
        XCTAssertTrue(w.model.updateChecking)
        let panel = try await w.open()
        for _ in 0..<3000 where w.model.updateChecking { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(w.model.updateChecking)
        w.model.checkForUpdates()
        XCTAssertTrue(w.model.updateChecking)
        XCTAssertEqual(panel.phase, .editing)
        XCTAssertTrue(w.model.localEntry?.panel === panel)
        XCTAssertNil(w.model.question)
        w.model.snapshot?.engineSubmissionID = "update"
        XCTAssertNil(w.model.localEntry?.panel)
        XCTAssertEqual(w.model.question, Questions.pageClosed(w.model.l, gone: false, updating: true, unchanged: true))
        XCTAssertEqual(w.sent, [EntryWire.prepare])
    }

    func testLocalEntryCancellationAndStaleDismissal() async throws {
        let w = try EntryWindow()
        let first = try await w.open()
        let old = w.view.creationPresented
        let sheet = AssistantCreationSheet(panel: first, lang: .en)
        sheet.disappeared()
        XCTAssertEqual(first.phase, .closed)
        w.model.snapshot?.installationID = "unrelated"
        w.model.snapshot?.owner?.display.assistantName = "Renamed"
        let second = try await w.open()
        old.wrappedValue = false
        XCTAssertTrue(w.model.localEntry?.panel === second)
        XCTAssertEqual(first.draft.input.grid.installationID, second.draft.input.grid.installationID)
        // An open form outlives a gap between two readings.
        w.clock.withLock { $0 = 15 }
        w.model.localEntry?.revalidate()
        XCTAssertTrue(w.model.localEntry?.panel === second)
        w.model.snapshot?.ownerObservedAt = 15
        XCTAssertEqual(second.phase, .editing)
        XCTAssertTrue(w.model.localEntry?.panel === second)
        XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.prepare])
        XCTAssertEqual(w.observations, 0)
    }

    /// Hiding the window closes the form. What was typed is there again, but not after Cancel.
    func testNewAssistantKeepsWhatWasTypedWhileTheWindowWasHidden() async throws {
        let w = try EntryWindow()
        let first = try await w.open()
        let suggested = first.draft.name
        let picked = try XCTUnwrap(first.draft.freeCharacters.last)
        first.draft.pick(picked)
        first.draft.rename("Garden")
        w.model.mainWindow(visible: false)
        XCTAssertNil(w.model.localEntry?.panel)
        w.model.mainWindow(visible: true)
        let second = try await w.open()
        XCTAssertFalse(second === first)
        XCTAssertEqual(second.draft.name, "Garden")
        XCTAssertEqual(second.draft.character, picked)
        XCTAssertTrue(second.draft.canCreate)
        AssistantCreationSheet(panel: second, lang: .en).close {}
        let third = try await w.open()
        XCTAssertEqual(third.draft.name, suggested)
    }

    /// "Try again" on the page about a busy computer: the form is there as it was filled in, and nothing is sent yet.
    func testTryAgainOpensTheRefusedFormAsItWasFilledIn() async throws {
        let w = try EntryWindow(mode: .error("busy", on: EntryWire.create))
        let first = try await w.open()
        let picked = try XCTUnwrap(first.draft.freeCharacters.last)
        first.draft.pick(picked)
        first.draft.rename("Garden")
        first.draft.chooseDifferent(from: first.draft.display)
        first.draft.select(.effort("high"), from: try XCTUnwrap(first.draft.menu))
        let ai = try XCTUnwrap(first.draft.menu?.choice)
        XCTAssertEqual(ai.effort, "high")
        try await submit(first).value
        XCTAssertEqual(first.phase, .refused(.busy))
        let entry = try XCTUnwrap(w.model.localEntry)
        entry.again(first)
        entry.again(first)
        await entry.preparation?.value
        let second = try XCTUnwrap(entry.panel)
        XCTAssertFalse(second === first)
        XCTAssertEqual(second.phase, .editing)
        XCTAssertEqual(second.draft.name, "Garden")
        XCTAssertEqual(second.draft.character, picked)
        XCTAssertEqual(second.draft.menu?.choice, ai)
        XCTAssertTrue(second.draft.canCreate)
        XCTAssertNil(w.model.question)
        XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create, EntryWire.prepare])
    }

    func testARefusedNameIsKeptAndOneThatMayExistIsNot() async throws {
        for (mode, kept) in [(EntryWire.Mode.refused, true), (.lost, false), (.normal, false)] {
            let w = try EntryWindow(mode: mode)
            let panel = try await w.open()
            panel.draft.rename("Garden")
            try await submit(panel).value
            XCTAssertFalse(panel.phase.active)
            AssistantCreationSheet(panel: panel, lang: .en).close {}
            XCTAssertEqual(panel.typed?.name, kept ? "Garden" : nil)
        }
    }

    func testSettingsKeepWhatWasTypedWhileTheWindowWasHidden() async throws {
        let w = try EntryWindow()
        func page() async throws -> AssistantLocalDeletion {
            let open = try XCTUnwrap(w.view.assistantSettings)
            open()
            let page = try XCTUnwrap(w.model.localEntry?.deletion)
            let loading = try XCTUnwrap(page.work)
            await loading.value
            XCTAssertEqual(page.phase, .review)
            return page
        }
        let first = try await page()
        let picked = try XCTUnwrap(first.characters.last)
        first.name = "Nina"
        first.pick(picked)
        w.model.mainWindow(visible: false)
        XCTAssertNil(w.model.localEntry?.deletion)
        w.model.mainWindow(visible: true)
        let second = try await page()
        XCTAssertEqual(second.name, "Nina")
        XCTAssertEqual(second.character, picked)
        XCTAssertTrue(second.canSave)
        second.close()
        let third = try await page()
        XCTAssertEqual(third.name, "Desk")
        XCTAssertFalse(third.canSave)
        third.name = "Nina"
        third.save()
        let saving = try XCTUnwrap(third.work)
        await saving.value
        XCTAssertEqual(third.phase, .applied)
        third.close()
        XCTAssertNil(third.typed)
    }

    func testLocalEntrySoloStopNeedsANewerObservation() async throws {
        let w = try EntryWindow()
        let panel = try await w.open()
        w.expectedRequest = .stop(instance: EntryWire.instance, confirmed: false)
        w.model.request(w.expectedRequest)
        XCTAssertEqual(panel.phase, .unavailable)
        XCTAssertNil(w.model.newAssistantMenuAction)
        let reply = try XCTUnwrap(w.answer)
        reply(HostReply(code: "recorded"))
        XCTAssertNil(w.model.newAssistantMenuAction)
        w.model.snapshot?.begun = 2
        w.model.snapshot?.pass = 2
        XCTAssertNotNil(w.model.newAssistantMenuAction)
        XCTAssertEqual(w.sent, [EntryWire.prepare])
    }

    func testLocalEntryFirstExtraDuringSubmissionKeepsReceipt() async throws {
        let gate = EntryGate()
        let w = try EntryWindow(submitting: gate)
        let panel = try await w.open()
        let work = try submit(panel)
        try await gate.wait()
        var next = try EntryWire.snapshot(multi: true)
        next.pass = 2
        next.begun = 2
        next.installationID = "unrelated-update"
        w.model.snapshot = next
        _ = try w.publish(automatic: true)
        XCTAssertTrue(w.view.creationPresented.wrappedValue)
        XCTAssertEqual(panel.phase, .submitting)
        gate.resume.signal()
        await work.value
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertEqual(w.observations, 1)
        XCTAssertTrue(w.model.localEntry?.panel === panel)
        XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
    }

    func testLocalEntryPrepareDoesNotRetainModel() async throws {
        let gate = EntryGate()
        var window: EntryWindow? = try EntryWindow(preparing: gate)
        weak var model = window?.model
        let click = try XCTUnwrap(model?.newAssistantMenuAction)
        click({})
        let work = try XCTUnwrap(model?.localEntry?.preparation)
        try await gate.wait()
        window = nil
        XCTAssertNil(model)
        gate.resume.signal()
        await work.value
        XCTAssertTrue(work.isCancelled)
        XCTAssertEqual(gate.activeAfterPause.withLock { $0 }, false)
    }

    func testLocalEntryLateSuccessAfterCloseOrOwnerLoss() async throws {
        for close in [true, false] {
            let gate = EntryGate()
            let w = try EntryWindow(submitting: gate)
            let panel = try await w.open()
            let work = try submit(panel)
            try await gate.wait()
            if close {
                w.view.creationPresented.wrappedValue = false
            } else {
                w.model.snapshot?.owner?.instanceID = String(repeating: "e", count: 32)
                w.model.snapshot?.owner?.instanceID = EntryWire.instance
            }
            gate.resume.signal()
            await work.value
            XCTAssertEqual(gate.activeAfterPause.withLock { $0 }, false)
            XCTAssertEqual(panel.phase, close ? .closed : .unconfirmed)
            XCTAssertNil(w.model.localEntry?.panel)
            XCTAssertEqual(w.model.question, close ? nil : Questions.unproven(w.model.l))
            XCTAssertEqual(w.observations, close ? 1 : 0)
            XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
        }
    }

    func testLocalEntryWithoutAFreshReadingSendsNothingAndCanCreateAgain() async throws {
        let w = try EntryWindow()
        let panel = try await w.open()
        panel.draft.rename("Work")
        w.clock.withLock { $0 = 15 }
        // Eight seconds pass without a fresh reading.
        try await submit(panel).value
        XCTAssertEqual(panel.phase, .editing)
        XCTAssertEqual(AssistantCreationSheet(panel: panel, lang: .en).hint, L(.en).notAnswering)
        XCTAssertEqual(panel.draft.name, "Work")
        XCTAssertTrue(w.model.localEntry?.panel === panel)
        XCTAssertEqual(w.sent, [EntryWire.prepare])
        XCTAssertEqual(w.observations, 0)
        w.model.snapshot?.ownerObservedAt = 15
        try await submit(panel).value
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
    }

    func testLocalEntryNamesTheReasonWhenNothingWasStarted() async throws {
        let general = "Check that Briglia is on, then try again."
        let opening: [(String, Lang, String)] = [
            ("phone_reset", .en, "Reset the phone link again in the full settings, then try again."),
            ("phone_reset", .it, "Azzera di nuovo il collegamento con i telefoni nelle impostazioni complete, poi riprova."),
            ("busy", .en, "The computer is busy. Try again in a moment."),
            ("full", .en, "This computer already has eight assistants. To create another one, delete one first."),
            ("stale", .en, general), ("unavailable", .en, general), ("another", .en, general)
        ]
        for (code, lang, text) in opening {
            let w = try EntryWindow(mode: .error(code, on: EntryWire.prepare))
            w.model.lang = lang
            let click = try XCTUnwrap(w.model.newAssistantMenuAction)
            click({})
            let work = try XCTUnwrap(w.model.localEntry?.preparation)
            await work.value
            XCTAssertNil(w.model.localEntry?.panel)
            XCTAssertEqual(w.model.question?.text, text)
            XCTAssertEqual(w.sent, [EntryWire.prepare])
        }
        // After sending, "unavailable" doesn't rule out that the assistant was created.
        let sending: [(String, AssistantCreationPanel.Phase)] = [
            ("phone_reset", .refused(.phoneReset)), ("busy", .refused(.busy)), ("unavailable", .unconfirmed)
        ]
        for (code, phase) in sending {
            let w = try EntryWindow(mode: .error(code, on: EntryWire.create))
            let panel = try await w.open()
            try await submit(panel).value
            XCTAssertEqual(panel.phase, phase)
            if code == "phone_reset" {
                XCTAssertEqual(AssistantCreationSheet(panel: panel, lang: .it).message(panel.phase),
                               "Azzera di nuovo il collegamento con i telefoni nelle impostazioni complete, poi riprova.")
            }
            XCTAssertNil(panel.create(from: panel.draft.display))
            XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
        }
    }

    func testLocalEntryUncertainAndRefusedNeverRetry() async throws {
        // The last two don't rule out that the assistant was created: the list is looked at again.
        for mode in [EntryWire.Mode.lost, .wrongID, .refused, .result("unavailable"), .result("expired")] {
            let w = try EntryWindow(mode: mode)
            let panel = try await w.open()
            try await submit(panel).value
            XCTAssertEqual(panel.phase, mode == .refused ? .refused(.nameTaken) : .unconfirmed)
            XCTAssertTrue(w.model.localEntry?.panel === panel)
            XCTAssertEqual(w.observations, mode == .refused ? 0 : 1)
            XCTAssertNil(panel.create(from: panel.draft.display))
            panel.close()
            w.answer?(HostReply(code: "ok", snapshot: try EntryWire.snapshot(multi: true)))
            XCTAssertNil(w.model.snapshot?.extras)
            XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
        }
    }
}
#endif

#if DEBUG
extension AssistantLocalEntryTests {
    private func registration(pass: Int = 2, at time: Double = 9.5, generation: String = EntryWire.main,
                              hasExtras: Bool? = nil) throws -> Snapshot {
        var s = try EntryWire.snapshot()
        s.pass = pass
        s.begun = pass
        s.ownerObservedAt = time
        var facts: EntryWire.Object = ["runner_api": 1, "registry": true, "main_generation": generation,
                                       "supervisor": false]
        if let hasExtras { facts["has_extras"] = hasExtras }
        s.owner = try XCTUnwrap(OwnerStatus.decode([
            "instance_id": EntryWire.instance, "pid": 88, "start_time": 50, "image": 3, "host_api": 1,
            "owner": ["kind": "host", "tty": false] as EntryWire.Object, "task": ["active": true],
            "intent_counter": 4, "data_root": "/synthetic/data", "mode": "full", "admission": "open",
            "assistants": facts
        ]))
        s.extras = .init(state: .unavailable, ownedSupervisor: false, rows: [], revision: nil)
        return s
    }

    func testLocalRegistrationIncompleteThenCompleteBeforeReceipt() async throws {
        let gate = EntryGate()
        let w = try EntryWindow(submitting: gate)
        let panel = try await w.open()
        let partial = try registration()
        let runner = try XCTUnwrap(partial.owner?.runner)
        XCTAssertEqual(runner.api, 1)
        XCTAssertEqual(runner.mainGeneration, panel.draft.input.picker.binding.target.generation)
        XCTAssertNil(runner.hasExtras)
        let complete = try registration(pass: 3, at: 10, hasExtras: true)
        let work = try submit(panel)
        try await gate.wait()
        w.model.snapshot = partial
        XCTAssertTrue(w.model.localEntry?.panel === panel)
        XCTAssertEqual(panel.phase, .submitting)
        XCTAssertNil(w.model.newAssistantMenuAction)
        XCTAssertNil(panel.create(from: panel.draft.display))
        XCTAssertEqual(w.observations, 0)
        w.model.snapshot = complete
        XCTAssertTrue(w.model.localEntry?.panel === panel)
        XCTAssertEqual(panel.phase, .submitting)
        XCTAssertEqual(w.observations, 0)
        gate.resume.signal()
        await work.value
        XCTAssertEqual(gate.activeAfterPause.withLock { $0 }, true)
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertTrue(w.model.localEntry?.panel === panel)
        XCTAssertNil(panel.create(from: panel.draft.display))
        XCTAssertEqual(w.observations, 1)
        XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
    }

    func testLocalRegistrationReceiptWhileIncomplete() async throws {
        let gate = EntryGate()
        let w = try EntryWindow(submitting: gate)
        let panel = try await w.open()
        var partial = try registration()
        partial.extras = nil
        let work = try submit(panel)
        try await gate.wait()
        w.model.snapshot = partial
        w.model.localEntry?.revalidate()
        XCTAssertEqual(panel.phase, .submitting)
        XCTAssertEqual(w.observations, 0)
        gate.resume.signal()
        await work.value
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertNil(w.model.snapshot?.owner?.runner?.hasExtras)
        XCTAssertEqual(w.observations, 1)
        let refresh = try XCTUnwrap(w.answer)
        refresh(HostReply(code: "ok", snapshot: try registration(pass: 3, at: 10, hasExtras: true)))
        XCTAssertEqual(w.model.snapshot?.owner?.runner?.hasExtras, true)
        XCTAssertTrue(w.model.localEntry?.panel === panel)
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertEqual(w.observations, 1)
        XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
    }

    func testLocalRegistrationNoOfferOrSendBeforeHandoff() async throws {
        let partial = try registration()
        let idle = try EntryWindow()
        idle.model.snapshot = partial
        XCTAssertNil(idle.model.newAssistantMenuAction)
        XCTAssertTrue(idle.sent.isEmpty)

        let editing = try EntryWindow()
        let openPanel = try await editing.open()
        editing.model.snapshot = partial
        XCTAssertEqual(openPanel.phase, .unavailable)
        XCTAssertNil(openPanel.create(from: openPanel.draft.display))
        XCTAssertNil(editing.model.newAssistantMenuAction)
        XCTAssertEqual(editing.sent, [EntryWire.prepare])

        for next in [partial, try registration(hasExtras: true)] {
            let w = try EntryWindow()
            let panel = try await w.open()
            var entered = false
            let observer = panel.objectWillChange.sink { _ in
                guard panel.phase == .submitting else { return }
                entered = true
                w.model.snapshot = next
            }
            let work = try submit(panel)
            observer.cancel()
            XCTAssertTrue(entered)
            XCTAssertNil(w.model.localEntry?.panel)
            XCTAssertEqual(panel.phase, .unavailable)
            await work.value
            XCTAssertEqual(w.sent, [EntryWire.prepare])
            XCTAssertEqual(w.observations, 0)
        }
    }

    /// The last other assistant was deleted, and what started it is still on with nobody in it.
    private func emptied(pass: Int = 1, at time: Double = 9, hasExtras: Bool? = false,
                         _ state: Snapshot.Extras.State = .running, owned: Bool = true) throws -> Snapshot {
        var s = try EntryWire.snapshot(multi: true)
        s.pass = pass
        s.begun = pass
        s.ownerObservedAt = time
        s.owner?.runner = RunnerFacts(api: 1, mainGeneration: EntryWire.main, hasExtras: hasExtras)
        s.extras = .init(state: state, ownedSupervisor: owned, rows: [], revision: state == .running ? EntryWire.instance : nil)
        return s
    }

    /// Briglia is changing its list: it doesn't say whether there are others.
    private func changing(pass: Int = 2, at time: Double = 9.5) throws -> Snapshot {
        try emptied(pass: pass, at: time, hasExtras: nil, .checking)
    }

    /// There are others now, and the app checks anew whether what runs them is its own.
    private func unproven(pass: Int = 2, at time: Double = 9.5) throws -> Snapshot {
        try emptied(pass: pass, at: time, hasExtras: true, .checking, owned: false)
    }

    /// Both are known again.
    private func known(pass: Int, at time: Double = 10) throws -> Snapshot {
        var s = try emptied(pass: pass, at: time, hasExtras: true)
        s.extras = .init(state: .running, ownedSupervisor: true, rows: [
            .init(profile: "work", generation: EntryWire.created, enabled: true, state: "running", canRetry: false)
        ], revision: EntryWire.instance)
        return s
    }

    /// The page after Create, with `next` as the status before the answer and once more after it.
    private func applied(from start: Snapshot? = nil,
                         through next: (Int, Double) throws -> Snapshot) async throws -> (EntryWindow, AssistantCreationPanel) {
        let gate = EntryGate()
        let w = try EntryWindow(submitting: gate)
        w.model.snapshot = try start ?? emptied()
        let panel = try await w.open()
        let work = try submit(panel)
        try await gate.wait()
        w.model.snapshot = try next(2, 9.5)
        XCTAssertTrue(w.model.localEntry?.panel === panel)
        XCTAssertEqual(panel.phase, .submitting)
        gate.resume.signal()
        await work.value
        XCTAssertEqual(gate.activeAfterPause.withLock { $0 }, true)
        XCTAssertEqual(panel.phase, .applied)
        w.model.snapshot = try next(3, 9.75)
        XCTAssertTrue(w.model.localEntry?.panel === panel)
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertNil(w.model.question)
        XCTAssertNil(panel.create(from: panel.draft.display))
        XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
        return (w, panel)
    }

    func testAfterTheLastWasDeletedThePageStaysWhileTheListIsBeingChanged() async throws {
        let (w, panel) = try await applied { try self.changing(pass: $0, at: $1) }
        w.model.snapshot = try known(pass: 4)
        XCTAssertTrue(w.model.localEntry?.panel === panel)
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertNil(w.model.question)
    }

    func testAfterTheLastWasDeletedThePageStaysWhileTheRunnerIsCheckedAnew() async throws {
        let (w, panel) = try await applied { try self.unproven(pass: $0, at: $1) }
        w.model.snapshot = try known(pass: 4)
        XCTAssertTrue(w.model.localEntry?.panel === panel)
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertNil(w.model.question)
    }

    /// Everything was turned off and on after the deletion, so nothing runs others until the new one is there.
    func testAfterTheDeletionAndOffAndOnThePageStaysWhileTheNewOneStarts() async throws {
        func alone(_ s: Snapshot, _ extras: Snapshot.Extras? = nil) -> Snapshot {
            var s = s
            s.owner?.supervisor = false
            s.extras = extras
            return s
        }
        let (w, panel) = try await applied(from: alone(emptied())) { alone(try self.changing(pass: $0, at: $1)) }
        let stopped = Snapshot.Extras(state: .down, ownedSupervisor: false, rows: [
            .init(profile: "work", generation: EntryWire.created, enabled: true, state: "stopped", canRetry: false)
        ], revision: nil)
        for next in [alone(try known(pass: 4, at: 9.8), stopped), try unproven(pass: 5, at: 9.9), try known(pass: 6)] {
            w.model.snapshot = next
            XCTAssertTrue(w.model.localEntry?.panel === panel)
            XCTAssertEqual(panel.phase, .applied)
            XCTAssertNil(w.model.question)
        }
    }

    /// The page after Create while its answer isn't there yet, through these statuses. `ends`: with the last one.
    private func waiting(through statuses: [Snapshot], ends: Bool) async throws {
        let gate = EntryGate()
        let w = try EntryWindow(submitting: gate)
        w.model.snapshot = try emptied()
        let panel = try await w.open()
        let work = try submit(panel)
        try await gate.wait()
        for (index, next) in statuses.enumerated() {
            w.model.snapshot = next
            let gone = ends && index == statuses.count - 1
            XCTAssertEqual(w.model.localEntry?.panel === panel, !gone, "\(index)")
            XCTAssertEqual(w.model.question, gone ? Questions.unproven(w.model.l) : nil, "\(index)")
        }
        gate.resume.signal()
        await work.value
        XCTAssertEqual(panel.phase == .applied, !ends)
        XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
    }

    func testAfterTheLastWasDeletedTheOrdinaryCheckAppliesAgainOnceAllIsKnown() async throws {
        for next in [try changing(pass: 4, at: 10), try unproven(pass: 4, at: 10)] {
            try await waiting(through: [changing(at: 9.2), known(pass: 3, at: 9.4), next], ends: true)
        }
    }

    /// The regular look at the runner was under way when Create was sent. It comes back after the list was changed.
    func testAfterTheLastWasDeletedALookThatWasUnderWayDoesNotCountAsKnown() async throws {
        let late = try emptied(pass: 3, at: 9.4, hasExtras: true, .checking)
        try await waiting(through: [changing(at: 9.2), late, unproven(pass: 4, at: 9.6), known(pass: 5)], ends: false)
    }

    /// Whatever became of Briglia since: the page says what was done until the person closes it, and offers nothing.
    func testAResultStaysUntilThePersonClosesIt() async throws {
        let changes: [(inout Snapshot) -> Void] = [
            { $0.owner?.instanceID = String(repeating: "d", count: 32) },
            { $0.extras = .init(state: .unavailable, ownedSupervisor: false, rows: [], revision: nil) },
            { $0.view = "off"; $0.desired = "stopped" },
            { $0.owner = nil; $0.leaseHeld = false },
            { $0.pending = .init(id: "stop", kind: "stop", phase: "waiting") }
        ]
        for change in changes {
            let (w, panel) = try await applied { try self.changing(pass: $0, at: $1) }
            let read = w.observations
            var next = try known(pass: 4)
            change(&next)
            w.model.snapshot = next
            w.expectedRequest = .stop(instance: EntryWire.instance, confirmed: false)
            w.model.request(w.expectedRequest)
            XCTAssertTrue(w.model.localEntry?.panel === panel)
            XCTAssertEqual(panel.phase, .applied)
            XCTAssertNil(w.model.question)
            XCTAssertNil(w.view.newAssistant)
            XCTAssertNil(w.view.assistantSettings)
            XCTAssertNil(panel.create(from: panel.draft.display))
            XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
            XCTAssertEqual(w.observations, read)
            panel.close()
            XCTAssertNil(w.model.localEntry?.panel)
            XCTAssertNil(w.model.question)
            try XCTUnwrap(w.answer)(HostReply(code: "refused"))
            w.model.snapshot = try known(pass: 5)
            XCTAssertNotNil(w.model.newAssistantMenuAction, "after Done everything is offered as ever")
        }
    }

    func testTheMacCanQuitWithAResultOpenButNotWithAnOpenForm() async throws {
        let w = try EntryWindow()
        let panel = try await w.open()
        try await withSheet(AssistantCreationSheet(panel: panel, lang: .en)) { sheet in
            XCTAssertEqual(panel.phase, .editing)
            XCTAssertTrue(sheet.preventsApplicationTerminationWhenModal)
            panel.draft.rename("Work")
            try await submit(panel).value
            XCTAssertEqual(panel.phase, .applied)
            try await waitForSheet { !sheet.preventsApplicationTerminationWhenModal }
            XCTAssertFalse(sheet.preventsApplicationTerminationWhenModal)
        }
    }

    /// In the real field of "New assistant", every letter counts however fast it comes.
    func testANameTypedVeryFastForANewAssistantKeepsEveryLetter() async throws {
        let w = try EntryWindow()
        let panel = try await w.open()
        try await withSheet(AssistantCreationSheet(panel: panel, lang: .en)) { sheet in
            XCTAssertEqual(try typeFast("Rosa", in: sheet), "Rosa")
            XCTAssertEqual(panel.draft.name, "Rosa")
            XCTAssertEqual(panel.draft.state, .editing)
            XCTAssertTrue(w.model.localEntry?.panel === panel)
        }
    }

    func testOffFromTheMenuBarClosesAResultAndKeepsWhatWasTyped() async throws {
        for finished in [false, true] {
            let w = try EntryWindow()
            let panel = try await w.open()
            panel.draft.rename("Work")
            if finished { try await submit(panel).value }
            XCTAssertEqual(panel.phase, finished ? .applied : .editing)
            w.answer = nil
            w.expectedRequest = .stop(instance: EntryWire.instance, confirmed: false)
            w.model.perform(.stop(instance: EntryWire.instance, confirmed: false))
            XCTAssertNotNil(w.answer, "Off is sent")
            XCTAssertNil(w.model.question)
            XCTAssertNil(w.model.localEntry?.panel)
            // A form closes too, but what was typed is there again the next time.
            XCTAssertEqual(panel.typed?.name, finished ? nil : "Work")
        }
    }

    func testAResultMakesRoomForAQuestionAndAnUpdate() async throws {
        for change: (AppModel) -> Void in [
            { $0.question = Questions.noAnswer($0.l) },
            { $0.settingsWanted = true },
            { $0.snapshot?.engineSubmissionID = "update" }
        ] {
            let (w, _) = try await applied { try self.changing(pass: $0, at: $1) }
            change(w.model)
            w.model.localEntry?.revalidate()
            XCTAssertNil(w.model.localEntry?.panel)
        }
    }

    func testAfterTheLastWasDeletedNothingIsSentWhileTheListIsBeingChanged() async throws {
        for next in [try changing(), try unproven()] {
            // The form is open.
            let editing = try EntryWindow()
            editing.model.snapshot = try emptied()
            let open = try await editing.open()
            editing.model.snapshot = next
            XCTAssertEqual(open.phase, .unavailable)
            XCTAssertNil(editing.model.localEntry?.panel)
            XCTAssertEqual(editing.sent, [EntryWire.prepare])
            // Create was pressed, and the request hasn't left yet.
            let w = try EntryWindow()
            w.model.snapshot = try emptied()
            let panel = try await w.open()
            let observer = panel.objectWillChange.sink { _ in
                if panel.phase == .submitting { w.model.snapshot = next }
            }
            let work = try submit(panel)
            observer.cancel()
            await work.value
            XCTAssertNil(w.model.localEntry?.panel)
            XCTAssertEqual(w.sent, [EntryWire.prepare])
        }
    }

    func testAfterTheLastWasDeletedAnotherOrStoppedFirstAssistantEndsAnUnansweredPage() async throws {
        let changes: [(inout Snapshot) -> Void] = [
            { $0.owner?.instanceID = String(repeating: "d", count: 32) },
            { $0.owner?.image = 4 },
            { $0.owner?.runner = RunnerFacts(api: 1, mainGeneration: EntryWire.extra, hasExtras: nil) },
            { $0.adoption?.executable = "/synthetic/other" },
            { $0.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil) },
            // It was turned off, or it crashed.
            { $0.view = "off"; $0.desired = "stopped" },
            { $0.owner = nil; $0.leaseHeld = false }
        ]
        for change in changes {
            let gate = EntryGate()
            let w = try EntryWindow(submitting: gate)
            w.model.snapshot = try emptied()
            let panel = try await w.open()
            let work = try submit(panel)
            try await gate.wait()
            var next = try changing()
            change(&next)
            w.model.snapshot = next
            XCTAssertNil(w.model.localEntry?.panel)
            XCTAssertEqual(w.model.question, Questions.unproven(w.model.l))
            gate.resume.signal()
            await work.value
            XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
        }
    }

    func testLocalRegistrationRejectsInvalidFirstObservation() async throws {
        let changes: [(inout Snapshot) -> Void] = [
            { $0.owner?.supervisor = true },
            { $0.owner?.supervisor = nil },
            { $0.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil) },
            { $0.owner?.instanceID = String(repeating: "d", count: 32) },
            { $0.adoption?.executable = "/synthetic/other" },
            { $0.engineSubmissionID = "updating" },
            { $0.pass = 1 },
            { $0.ownerObservedAt = 9 },
            { $0.ownerObservedAt = 8.5 },
            { $0.ownerObservedAt = 1 }
        ]
        var invalid = try changes.map { change in
            var next = try registration()
            change(&next)
            return next
        }
        invalid.append(try registration(generation: EntryWire.extra))
        invalid.append(try registration(hasExtras: false))
        for next in invalid {
            let gate = EntryGate()
            let w = try EntryWindow(submitting: gate)
            let panel = try await w.open()
            let work = try submit(panel)
            try await gate.wait()
            w.model.snapshot = next
            gate.resume.signal()
            await work.value
            XCTAssertEqual(gate.activeAfterPause.withLock { $0 }, false)
            XCTAssertNil(w.model.localEntry?.panel)
            XCTAssertEqual(panel.phase, .unconfirmed)
            XCTAssertEqual(w.observations, 0)
            XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
        }
    }

    func testLocalRegistrationRejectsRegressionDuringSubmission() async throws {
        let partial = try registration()
        let complete = try registration(pass: 3, at: 9.75, hasExtras: true)
        var lost = try EntryWire.snapshot()
        lost.pass = 3
        lost.begun = 3
        lost.ownerObservedAt = 10
        var replaced = complete
        replaced.owner?.image = 4
        var stale = complete
        stale.pass = partial.pass
        let transitions = [
            [partial, lost], [partial, replaced], [partial, stale],
            [partial, try registration(pass: 3, at: 10, generation: EntryWire.extra, hasExtras: true)],
            [partial, try registration(pass: 3, at: 10, hasExtras: false)],
            [partial, complete, try registration(pass: 4, at: 10)]
        ]
        for steps in transitions {
            let gate = EntryGate()
            let w = try EntryWindow(submitting: gate)
            let panel = try await w.open()
            let work = try submit(panel)
            try await gate.wait()
            for step in steps {
                XCTAssertEqual(panel.phase, .submitting)
                w.model.snapshot = step
            }
            XCTAssertNil(w.model.localEntry?.panel)
            w.model.snapshot = complete
            gate.resume.signal()
            await work.value
            XCTAssertEqual(gate.activeAfterPause.withLock { $0 }, false)
            XCTAssertEqual(panel.phase, .unconfirmed)
            XCTAssertEqual(w.observations, 0)
            XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
        }
    }

    func testLocalRegistrationCompletesAfterALongGap() async throws {
        let gate = EntryGate()
        let w = try EntryWindow(submitting: gate)
        let panel = try await w.open()
        let partial = try registration()
        let complete = try registration(pass: 3, at: 15, hasExtras: true)
        let work = try submit(panel)
        try await gate.wait()
        w.model.snapshot = partial
        XCTAssertEqual(panel.phase, .submitting)
        w.clock.withLock { $0 = 15 }
        w.model.snapshot = complete
        gate.resume.signal()
        await work.value
        XCTAssertEqual(gate.activeAfterPause.withLock { $0 }, true)
        XCTAssertTrue(w.model.localEntry?.panel === panel)
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertEqual(w.observations, 1)
        XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
    }

    func testLocalRegistrationIncompleteCannotConfirmOrRetry() async throws {
        let partial = try registration()
        for mode in [EntryWire.Mode.lost, .wrongID, .refused, .normal] {
            let gate = EntryGate()
            let w = try EntryWindow(mode: mode, submitting: gate)
            let panel = try await w.open()
            let work = try submit(panel)
            try await gate.wait()
            w.model.snapshot = partial
            XCTAssertEqual(panel.phase, .submitting)
            XCTAssertEqual(w.observations, 0)
            if mode == .normal { panel.close() }
            gate.resume.signal()
            await work.value
            if mode == .normal {
                XCTAssertEqual(gate.activeAfterPause.withLock { $0 }, false)
                XCTAssertEqual(panel.phase, .closed)
                XCTAssertNil(w.model.localEntry?.panel)
            } else {
                XCTAssertEqual(panel.phase, mode == .refused ? .refused(.nameTaken) : .unconfirmed)
                XCTAssertTrue(w.model.localEntry?.panel === panel)
            }
            XCTAssertNil(panel.create(from: panel.draft.display))
            XCTAssertNil(w.model.newAssistantMenuAction)
            XCTAssertEqual(w.observations, mode == .refused ? 0 : 1)
            XCTAssertEqual(w.sent, [EntryWire.prepare, EntryWire.create])
        }
    }
}
#endif
