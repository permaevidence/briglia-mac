import Combine
import Foundation
import HostKit
import os
import XCTest
@testable import BrigliaUI

private typealias Panel = AssistantCreationPanel
private typealias Exchange = AssistantCreationExchange
private typealias Executor = AssistantCreationExecutor
private typealias Draft = AssistantCreationDraft
private typealias Sheet = AssistantCreationSheet

private enum Wire {
    static let key = String(repeating: "b", count: 64)
    static let basis = String(repeating: "c", count: 64)
    static let generation = "10805db1-20d7-4e00-b250-f7165c7741eb"
    static let created = "4accc9f1-46c1-42b0-949e-63f1b18825eb"
    static let target = #"{"id":"default","generation":"\#(generation)","key":"\#(key)"}"#

    static func header(_ id: String) -> String {
        #"{"v":1,"action":"create","op_id":"\#(id)","computer":"\#(key)","target":"#
    }

    enum Reply: Sendable {
        case applied, refused(Exchange.Failure), lost, unrelated
    }

    static func response(to input: Data, reply: Reply) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: input) as? [String: Any],
              let id = object["op_id"] as? String else {
            XCTFail("Missing operation ID")
            return nil
        }
        let body: String
        switch reply {
        case .applied:
            body = header(id) + #"{"id":"work","generation":"\#(created)"},"code":"applied","revision":42}"#
        case .refused(let failure):
            body = header(id) + target + #","code":"\#(failure.rawValue)"}"#
        case .lost: return nil
        case .unrelated: body = header("other") + target + #","code":"name_taken"}"#
        }
        return Data(body.utf8)
    }
}

private final class Hold: Sendable {
    let entered = XCTestExpectation(description: "Capture admitted")
    let resume = DispatchSemaphore(value: 0)
    let nextWrite = OSAllocatedUnfairLock(initialState: Bool?.none)

    func waitForCapture() async {
        let result = await XCTWaiter.fulfillment(of: [entered], timeout: 30)
        XCTAssertEqual(result, .completed)
    }
}

@MainActor
private final class Fixture {
    private let sent = OSAllocatedUnfairLock(initialState: [Data]())
    let input: Draft.Input
    let session: Exchange.Session
    let lifetime: Executor.Lifetime
    var live: Exchange.Grant?
    var onLookup: (() -> Void)?
    var refreshes: [Exchange.Request] = []
    var reconciliations: [Exchange.Request] = []
    var picker: (Draft.PickerRequest, Draft.ReturnChoice)?
    var refusesToSend = false
    var calls: [Data] { sent.withLock { $0 } }

    init() throws {
        let main = AssistantTarget(installationID: "desktop", profileID: "default", generation: Wire.generation)
        let row = AssistantGridSnapshot.Row(id: main, name: "Alba", character: .bree, provider: "Display only",
                                            state: .off, canChooseProvider: false, canOpenSettings: false, canRetry: false)
        let grid = try XCTUnwrap(AssistantGridSnapshot(computer: "Desk", rows: [row], canCreate: true, canManagePhones: false))
        let binding = AssistantPickerSnapshot.Binding(target: main, computerKey: Wire.key, assistantKey: Wire.key)
        let model = #"{"id":"mini","label":"Small","efforts":["low","high"],"default_effort":"low"}"#
        let first = #"{"id":"openai","label":"First","model":"mini","effort":"low","models":[\#(model)]}"#
        let known = #"{"id":"lab/K","label":"Known","efforts":["low","high"],"default_effort":"low","host":"default","preset":"east"}"#
        let router = #"{"id":"openrouter","label":"OpenRouter","model":"lab/K","effort":"low","models":[\#(known)]}"#
        let text = #"{"v":2,"computer":"\#(Wire.key)","target":\#(Wire.target),"basis":"\#(Wire.basis)","providers":[\#(first),\#(router)],"active":"openai"}"#
        let snapshot = try XCTUnwrap(AssistantPickerSnapshot(Data(text.utf8), captured: binding, current: binding))
        input = Draft.Input(grid: grid, rosterRevision: 41, picker: snapshot)
        session = Exchange.Session(callerID: "caller", primary: binding)
        lifetime = Executor.Lifetime(session: session)
        live = Exchange.Grant(session: session, input: input, admitted: true, supportsComputerV1: true, supportsPickerV2: true)
    }

    func open(_ reply: Wire.Reply = .applied, hold: Hold? = nil) throws -> Panel? {
        // Like the local route: one submission, then nothing more is written
        // or accepted once the lifetime is retired.
        let transport: Exchange.Transport = { [lifetime, sent, refusesToSend] request, session in
            guard session === lifetime.session, lifetime.reserve(), !refusesToSend else { throw CancellationError() }
            let body: Data? = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        sent.withLock { $0.append(request.input) }
                        if let hold {
                            hold.entered.fulfill()
                            XCTAssertEqual(hold.resume.wait(timeout: .now() + 40), .success)
                        }
                        let allowed = !lifetime.isRetired
                        hold?.nextWrite.withLock { $0 = allowed }
                        continuation.resume(returning: allowed ? Wire.response(to: request.input, reply: reply) : nil)
                    }
                }
            } onCancel: {
                lifetime.retire()
            }
            guard !lifetime.isRetired, let body else { throw CancellationError() }
            return body
        }
        return Panel(input: input, lifetime: lifetime, current: { [weak self] in
            self?.onLookup?()
            return self?.live
        }, transport: transport, presentPicker: { [weak self] request, receive in
            self?.picker = (request, receive)
        }, onRefresh: { [weak self] original, operation in
            XCTAssertTrue(original === self?.session)
            self?.refreshes.append(operation)
        }, onReconcile: { [weak self] original, operation in
            XCTAssertTrue(original === self?.session)
            self?.reconciliations.append(operation)
        })
    }
}

@MainActor
final class AssistantCreationPanelTests: XCTestCase {
    private func submit(_ sheet: Sheet) throws -> Task<Void, Never> {
        try XCTUnwrap(sheet.create(from: sheet.draft.display) { XCTFail("Unexpected automatic dismissal") })
    }

    private func checkOperation(_ operation: Exchange.Request, _ fixture: Fixture, suffix: String) {
        let expected = Wire.header(operation.operationID.uuidString) + Wire.target + #","revision":41,"# + suffix
        XCTAssertEqual(operation.input, Data(expected.utf8))
        XCTAssertEqual(fixture.calls, [operation.input])
        XCTAssertEqual(operation.revision, 41)
        XCTAssertEqual(operation.basis, Wire.basis)
        XCTAssertEqual(operation.effectiveMain, fixture.input.picker.current)
    }

    /// "Ready" only once the list behind the page says so.
    func testTheLastPageSaysWhetherTheNewAssistantIsReady() async throws {
        let f = try Fixture()
        let panel = try XCTUnwrap(f.open())
        panel.draft.rename(" Garden ")
        try await submit(Sheet(panel: panel, lang: .en)).value
        func said(_ state: AssistantGridSnapshot.State?, _ lang: Lang = .en, wasReady: Bool = false) -> String {
            Sheet(panel: panel, lang: lang, state: state).created(wasReady: wasReady)
        }
        for state in [AssistantGridSnapshot.State.extra(.free, observedAt: 1), .extra(.working, observedAt: 1), .on] {
            XCTAssertEqual(said(state), "Garden is ready.")
            XCTAssertEqual(said(state, .it), "Garden è pronto.")
        }
        for state in [nil, AssistantGridSnapshot.State.starting, .unavailable, .checking, .extra(.unknown, observedAt: 1)] {
            XCTAssertEqual(said(state), "Garden was created and is starting.")
            XCTAssertEqual(said(state, wasReady: true), "Garden is ready.")
        }
        XCTAssertEqual(said(.extra(.failed, observedAt: 1)), "Garden was created but didn't start.")
    }

    func testCreationPanelInheritanceAndCloseAfterApplied() async throws {
        let f = try Fixture()
        let panel = try XCTUnwrap(f.open())
        let en = Sheet(panel: panel, lang: .en)
        let it = Sheet(panel: panel, lang: .it)
        XCTAssertEqual(en.sameLabel, "Same AI as Alba")
        XCTAssertEqual(it.sameLabel, "Stessa AI di Alba")
        let old = en.draft.display
        en.draft.pick(.mango)
        XCTAssertEqual(en.draft.name, "Mango")
        en.draft.rename("  Cafe\u{301}  \"月\"  ")
        en.draft.pick(.verdi)
        XCTAssertNil(en.create(from: old) { XCTFail() })
        XCTAssertEqual(panel.phase, .editing)
        let work = try submit(en)
        XCTAssertEqual(panel.phase, .submitting)
        XCTAssertEqual(en.draft.state, .handedOff)
        XCTAssertEqual(en.message(panel.phase), "Creating assistant…")
        XCTAssertEqual(it.message(panel.phase), "Creazione dell’assistente…")
        XCTAssertFalse(f.lifetime.isRetired)
        XCTAssertNil(en.create(from: en.draft.display) { XCTFail() })
        XCTAssertNil(panel.created)
        await work.value
        XCTAssertEqual(panel.phase, .applied)
        XCTAssertEqual(panel.created?.profile, "work")
        XCTAssertEqual(en.message(panel.phase), "Cafe\u{301}  \"月\" was created and is starting.")
        XCTAssertEqual(it.message(panel.phase), "Cafe\u{301}  \"月\" è stato creato e si sta avviando.")
        XCTAssertTrue(f.lifetime.isRetired)
        XCTAssertEqual(f.refreshes.count, 1)
        checkOperation(try XCTUnwrap(f.refreshes.first), f,
                       suffix: #""name":"Cafe\#("\u{301}")  \"月\"","character":"verdi"}"#)
        XCTAssertTrue(f.reconciliations.isEmpty)
        XCTAssertEqual(panel.draft.input.grid.rows.count, 1)
        XCTAssertNil(en.create(from: en.draft.display) { XCTFail() })
        var dismissed = 0
        en.close { dismissed += 1 }
        en.disappeared()
        it.close { dismissed += 1 }
        XCTAssertEqual(dismissed, 1)
        XCTAssertEqual(panel.phase, .closed)
        XCTAssertEqual(f.refreshes.count, 1)
        XCTAssertTrue(f.reconciliations.isEmpty)
    }

    func testCreationPanelExplicitAIAndPickerStayLocal() async throws {
        let f = try Fixture()
        let panel = try XCTUnwrap(f.open())
        let sheet = Sheet(panel: panel, lang: .it)
        let draft = sheet.draft
        draft.chooseDifferent(from: draft.display)
        draft.select(.provider("openrouter"), from: try XCTUnwrap(draft.menu))
        draft.openPicker(from: try XCTUnwrap(draft.menu), present: sheet.presentPicker)
        let (request, receive) = try XCTUnwrap(f.picker)
        XCTAssertNil(sheet.create(from: draft.display) { XCTFail() })
        receive(request, .cancelled)
        draft.select(.host(.automatic), from: try XCTUnwrap(draft.menu))
        draft.select(.effort("high"), from: try XCTUnwrap(draft.menu))
        receive(request, .unavailable)
        try await submit(sheet).value
        XCTAssertEqual(panel.phase, .applied)
        let choice = #""choice":{"basis":"\#(Wire.basis)","selection":{"provider":"openrouter","model":"lab/K","effort":"high","host":"automatic"}}}"#
        checkOperation(try XCTUnwrap(f.refreshes.first), f, suffix: #""name":"Ginger","character":"ginger","# + choice)
        XCTAssertEqual(draft.effectiveMain.provider, "openai")
        XCTAssertNil(draft.input.picker.change)
    }

    func testCreationPanelTypedRefusalsInBothLanguages() async throws {
        let cases: [(Exchange.Failure, String, String)] = [
            (.nameTaken, "This name is already in use. Choose another one.", "Questo nome è già in uso. Scegline un altro."),
            (.characterTaken, "This character is already in use. Choose another one.",
             "Questo personaggio è già in uso. Scegline un altro."),
            (.full, "This computer already has eight assistants. To create another one, delete one first.",
             "Su questo computer ci sono già otto assistenti. Per crearne un altro, prima eliminane uno."),
            (.stale, "Something changed on the computer in the meantime. Close this page and start again.",
             "Nel frattempo è cambiato qualcosa sul computer. Chiudi questa pagina e ricomincia."),
            (.failed, "The assistant wasn't created. Close this page and try again.",
             "L'assistente non è stato creato. Chiudi questa pagina e riprova.")
        ]
        for (failure, english, italian) in cases {
            let f = try Fixture()
            let panel = try XCTUnwrap(f.open(.refused(failure)))
            let sheet = Sheet(panel: panel, lang: .en)
            try await submit(sheet).value
            XCTAssertEqual(panel.phase, .refused(failure))
            XCTAssertEqual(sheet.message(panel.phase), english)
            XCTAssertEqual(Sheet(panel: panel, lang: .it).message(panel.phase), italian)
            XCTAssertNil(sheet.create(from: sheet.draft.display) { XCTFail() })
            XCTAssertEqual(f.calls.count, 1)
            XCTAssertEqual(f.refreshes.map(\.input), f.calls)
            XCTAssertTrue(f.reconciliations.isEmpty)
            XCTAssertTrue(f.lifetime.isRetired)
        }
        // These two don't say whether the assistant was created.
        for failure in [Exchange.Failure.expired, .unavailable] {
            XCTAssertEqual(Sheet.reason(failure, L(.en)), L(.en).creationUnconfirmed)
        }
    }

    func testCreationPanelLostAndUnrelatedRepliesReconcileOnce() async throws {
        for reply in [Wire.Reply.lost, .unrelated] {
            let f = try Fixture()
            let panel = try XCTUnwrap(f.open(reply))
            let sheet = Sheet(panel: panel, lang: .en)
            try await submit(sheet).value
            XCTAssertEqual(panel.phase, .unconfirmed)
            XCTAssertEqual(sheet.message(panel.phase),
                           "The new assistant isn't confirmed yet. Check the assistant list before you create another one.")
            XCTAssertEqual(Sheet(panel: panel, lang: .it).message(panel.phase),
                           "Il nuovo assistente non è ancora confermato. Controlla l'elenco degli assistenti prima di crearne un altro.")
            XCTAssertNil(sheet.create(from: sheet.draft.display) { XCTFail() })
            sheet.disappeared()
            XCTAssertTrue(f.lifetime.isRetired)
            XCTAssertTrue(f.refreshes.isEmpty)
            XCTAssertEqual(f.reconciliations.count, 1)
            checkOperation(try XCTUnwrap(f.reconciliations.first), f, suffix: #""name":"Ginger","character":"ginger"}"#)
        }
    }

    func testCreationPanelMissingGrantAndUnsentRequest() async throws {
        let absent = try Fixture()
        absent.live = nil
        XCTAssertNil(try absent.open())
        XCTAssertTrue(absent.lifetime.isRetired)

        let denied = try Fixture()
        denied.live = Exchange.Grant(session: denied.session, input: denied.input, admitted: true,
                                     supportsComputerV1: true, supportsPickerV2: false)
        XCTAssertNil(try denied.open())
        XCTAssertTrue(denied.lifetime.isRetired)

        let f = try Fixture()
        f.refusesToSend = true
        let panel = try XCTUnwrap(f.open())
        try await submit(Sheet(panel: panel, lang: .en)).value
        XCTAssertTrue(f.calls.isEmpty)
        XCTAssertTrue(f.lifetime.isRetired)
        // The exchange handed off an operation even though it was never sent.
        XCTAssertEqual(panel.phase, .unconfirmed)
        XCTAssertEqual(f.reconciliations.count, 1)
        XCTAssertTrue(f.refreshes.isEmpty)
    }

    func testCreationPanelStaleEditAndLossBeforeDispatch() async throws {
        let stale = try Fixture()
        let editing = try XCTUnwrap(stale.open())
        stale.live = nil
        editing.draft.rename("Late")
        XCTAssertEqual(editing.draft.state, .invalidated)
        XCTAssertEqual(editing.phase, .unavailable)
        XCTAssertTrue(stale.lifetime.isRetired)

        let f = try Fixture()
        let panel = try XCTUnwrap(f.open())
        let sheet = Sheet(panel: panel, lang: .en)
        let work = try submit(sheet)
        let original = f.live
        f.live = nil
        await work.value
        XCTAssertEqual(panel.phase, .unavailable)
        XCTAssertEqual(sheet.message(panel.phase), "Nothing was sent. Close this page and start again.")
        XCTAssertEqual(Sheet(panel: panel, lang: .it).message(panel.phase),
                       "Non è stato inviato nulla. Chiudi questa pagina e ricomincia.")
        XCTAssertTrue(f.lifetime.isRetired)
        f.live = original
        panel.revalidate()
        XCTAssertNil(sheet.create(from: sheet.draft.display) { XCTFail() })
        XCTAssertTrue(f.calls.isEmpty)
        XCTAssertTrue(f.reconciliations.isEmpty)
        XCTAssertTrue(f.refreshes.isEmpty)
    }

    func testCreationPanelCancelBeforeHandoffAndDisappearBeforeDispatch() async throws {
        let f = try Fixture()
        let panel = try XCTUnwrap(f.open())
        let sheet = Sheet(panel: panel, lang: .en)
        var dismissals = 0
        sheet.close { dismissals += 1 }
        sheet.disappeared()
        XCTAssertEqual(dismissals, 1)
        XCTAssertEqual(panel.phase, .closed)
        XCTAssertEqual(panel.draft.state, .cancelled)
        XCTAssertTrue(f.lifetime.isRetired)
        XCTAssertNil(sheet.create(from: sheet.draft.display) { XCTFail() })

        let next = try Fixture()
        let second = try XCTUnwrap(next.open())
        let other = Sheet(panel: second, lang: .it)
        let work = try submit(other)
        other.disappeared()
        XCTAssertEqual(second.phase, .closed)
        XCTAssertTrue(next.lifetime.isRetired)
        await work.value
        XCTAssertTrue(next.calls.isEmpty)
        XCTAssertTrue(next.refreshes.isEmpty)
        XCTAssertTrue(next.reconciliations.isEmpty)
    }

    func testCreationPanelChecksFreshSheetGrantAfterSuspension() async throws {
        let f = try Fixture()
        let hold = Hold()
        let panel = try XCTUnwrap(f.open(hold: hold))
        let work = try submit(Sheet(panel: panel, lang: .en))
        await hold.waitForCapture()
        var reads = 0
        f.onLookup = { reads += 1 }
        // No explicit notification.
        f.live = nil
        hold.resume.signal()
        await work.value
        XCTAssertGreaterThan(reads, 0)
        XCTAssertEqual(hold.nextWrite.withLock { $0 }, true)
        XCTAssertTrue(f.lifetime.isRetired)
        XCTAssertEqual(panel.phase, .unconfirmed)
        XCTAssertTrue(f.refreshes.isEmpty)
        XCTAssertEqual(f.reconciliations.map(\.input), f.calls)
        XCTAssertEqual(f.calls.count, 1)
    }

    func testCreationPanelRetiredLifetimeDuringCapture() async throws {
        let f = try Fixture()
        let hold = Hold()
        let panel = try XCTUnwrap(f.open(hold: hold))
        let work = try submit(Sheet(panel: panel, lang: .en))
        await hold.waitForCapture()
        f.lifetime.retire()
        hold.resume.signal()
        await work.value
        XCTAssertEqual(hold.nextWrite.withLock { $0 }, false)
        XCTAssertTrue(f.lifetime.isRetired)
        XCTAssertEqual(panel.phase, .unconfirmed)
        XCTAssertEqual(f.reconciliations.map(\.input), f.calls)
        XCTAssertEqual(f.calls.count, 1)
        XCTAssertTrue(f.refreshes.isEmpty)
    }

    func testCreationPanelReentrantCloseDuringReplyLookup() async throws {
        let f = try Fixture()
        let hold = Hold()
        let panel = try XCTUnwrap(f.open(hold: hold))
        let sheet = Sheet(panel: panel, lang: .en)
        let work = try submit(sheet)
        await hold.waitForCapture()
        f.onLookup = { sheet.disappeared() }
        defer { f.onLookup = nil }
        hold.resume.signal()
        await work.value
        XCTAssertEqual(hold.nextWrite.withLock { $0 }, true)
        XCTAssertEqual(panel.phase, .closed)
        XCTAssertTrue(f.lifetime.isRetired)
        XCTAssertTrue(f.refreshes.isEmpty)
        XCTAssertEqual(f.reconciliations.map(\.input), f.calls)
        XCTAssertEqual(f.reconciliations.count, 1)
    }

    func testCreationPanelCloseDisappearInvalidateAndRevalidateWhileHeld() async throws {
        enum Stop: CaseIterable { case close, disappear, invalidate, revoke }
        for stop in Stop.allCases {
            let f = try Fixture()
            let hold = Hold()
            let panel = try XCTUnwrap(f.open(hold: hold))
            let sheet = Sheet(panel: panel, lang: .en)
            let work = try submit(sheet)
            await hold.waitForCapture()
            XCTAssertEqual(panel.phase, .submitting)
            XCTAssertNil(sheet.create(from: sheet.draft.display) { XCTFail() })
            var dismissals = 0
            switch stop {
            case .close: sheet.close { dismissals += 1 }
            case .disappear: sheet.disappeared()
            case .invalidate: panel.invalidate()
            case .revoke:
                let original = f.live
                f.live = nil
                panel.revalidate()
                f.live = original
                panel.revalidate()
            }
            let expected: Panel.Phase = stop == .close || stop == .disappear ? .closed : .unconfirmed
            XCTAssertEqual(panel.phase, expected)
            XCTAssertEqual(dismissals, stop == .close ? 1 : 0)
            XCTAssertTrue(f.lifetime.isRetired)
            XCTAssertEqual(f.reconciliations.map(\.input), f.calls)
            XCTAssertEqual(f.calls.count, 1)
            hold.resume.signal()
            await work.value
            XCTAssertEqual(hold.nextWrite.withLock { $0 }, false)
            XCTAssertEqual(panel.phase, expected)
            XCTAssertTrue(f.refreshes.isEmpty)
            sheet.disappeared()
            XCTAssertEqual(f.reconciliations.count, 1)
        }
    }

    func testCreationPanelIdenticalReconnectCannotAdoptOperationOrDraft() async throws {
        let f = try Fixture()
        let hold = Hold()
        let panel = try XCTUnwrap(f.open(hold: hold))
        let sheet = Sheet(panel: panel, lang: .en)
        let work = try submit(sheet)
        await hold.waitForCapture()
        let next = try Fixture()
        let replacement = try XCTUnwrap(next.open())
        XCTAssertEqual(f.session.primary, next.session.primary)
        XCTAssertEqual(f.session.callerID, next.session.callerID)
        // Keep even the same grid publication to isolate session identity.
        f.live = Exchange.Grant(session: next.session, input: f.input, admitted: true,
                                supportsComputerV1: true, supportsPickerV2: true)
        panel.revalidate()
        XCTAssertEqual(panel.phase, .unconfirmed)
        XCTAssertTrue(f.lifetime.isRetired)
        let fresh = Sheet(panel: replacement, lang: .en)
        XCTAssertNil(fresh.create(from: sheet.draft.display) { XCTFail() })
        sheet.disappeared()
        hold.resume.signal()
        await work.value
        XCTAssertEqual(panel.phase, .closed)
        XCTAssertEqual(f.reconciliations.map(\.input), f.calls)
        XCTAssertTrue(f.refreshes.isEmpty)
        XCTAssertEqual(replacement.phase, .editing)
        XCTAssertFalse(next.lifetime.isRetired)
        XCTAssertTrue(next.calls.isEmpty)
        XCTAssertTrue(next.refreshes.isEmpty)
        XCTAssertTrue(next.reconciliations.isEmpty)
        try await submit(fresh).value
        XCTAssertEqual(replacement.phase, .applied)
        XCTAssertEqual(next.calls.count, 1)
    }

    func testCreationPanelSynchronousReentryAndCancellation() async throws {
        let f = try Fixture()
        let panel = try XCTUnwrap(f.open())
        let sheet = Sheet(panel: panel, lang: .en)
        var notifications: [Panel.Phase] = []
        let observing = panel.objectWillChange.sink { _ in
            notifications.append(panel.phase)
            XCTAssertNil(sheet.create(from: sheet.draft.display) { XCTFail() })
            if panel.phase == .submitting { sheet.disappeared() }
        }
        defer { observing.cancel() }
        let work = try submit(sheet)
        XCTAssertTrue(f.lifetime.isRetired)
        XCTAssertEqual(panel.phase, .closed)
        await work.value
        XCTAssertEqual(notifications, [.submitting])
        XCTAssertTrue(f.calls.isEmpty)
        XCTAssertTrue(f.reconciliations.isEmpty)

        let other = try Fixture()
        let owner = try XCTUnwrap(other.open())
        let form = Sheet(panel: owner, lang: .it)
        let draftObserver = owner.draft.objectWillChange.sink { _ in
            XCTAssertNil(form.create(from: form.draft.display) { XCTFail() })
            if form.draft.state == .handedOff { owner.invalidate() }
        }
        defer { draftObserver.cancel() }
        owner.draft.rename("Work")
        XCTAssertEqual(owner.phase, .editing)
        XCTAssertNil(form.create(from: form.draft.display) { XCTFail() })
        XCTAssertTrue(other.lifetime.isRetired)
        XCTAssertEqual(owner.phase, .unavailable)
        XCTAssertTrue(other.calls.isEmpty)
    }

    func testCreationPanelLookupCanDismissDuringCreate() throws {
        let f = try Fixture()
        let panel = try XCTUnwrap(f.open())
        let sheet = Sheet(panel: panel, lang: .en)
        f.onLookup = {
            XCTAssertNil(sheet.create(from: sheet.draft.display) { XCTFail() })
            sheet.disappeared()
        }
        defer { f.onLookup = nil }
        XCTAssertNil(sheet.create(from: sheet.draft.display) { XCTFail() })
        XCTAssertTrue(f.lifetime.isRetired)
        XCTAssertEqual(panel.phase, .closed)
        XCTAssertEqual(sheet.draft.state, .cancelled)
        XCTAssertTrue(f.calls.isEmpty)
    }

    func testCreationPanelOnlySheetRetainsOwnerWhileCaptureIsHeld() async throws {
        let f = try Fixture()
        let hold = Hold()
        var panel = try f.open(hold: hold)
        weak var owner = panel
        var sheet: Sheet? = Sheet(panel: try XCTUnwrap(panel), lang: .en)
        panel = nil
        XCTAssertNotNil(owner)
        let work = try submit(XCTUnwrap(sheet))
        await hold.waitForCapture()
        sheet = nil
        XCTAssertNil(owner)
        XCTAssertTrue(f.lifetime.isRetired)
        XCTAssertEqual(f.reconciliations.count, 1)
        hold.resume.signal()
        await work.value
        XCTAssertEqual(hold.nextWrite.withLock { $0 }, false)
        XCTAssertTrue(f.refreshes.isEmpty)
        XCTAssertEqual(f.reconciliations.map(\.input), f.calls)
    }

    func testCreationPanelProposalOnlyStillDismissesImmediately() throws {
        let f = try Fixture()
        let draft = try XCTUnwrap(Draft(f.input) { f.input })
        var events: [String] = []
        let sheet = Sheet(draft: draft, lang: .en, presentPicker: { _, _ in XCTFail() }) { proposal in
            XCTAssertEqual(proposal.ai, .sameAsMain)
            events.append(proposal.name)
        }
        XCTAssertNil(sheet.create(from: draft.display) { events.append("dismiss") })
        XCTAssertEqual(events, ["Ginger", "dismiss"])
        sheet.disappeared()
        XCTAssertEqual(draft.state, .handedOff)
        XCTAssertNil(sheet.create(from: draft.display) { XCTFail() })
        XCTAssertEqual(events, ["Ginger", "dismiss"])
        XCTAssertTrue(f.calls.isEmpty)
    }

    func testCreationLifetimeAllowsOneSubmissionAndNoneOnceRetired() throws {
        let session = try Fixture().session
        let once = Executor.Lifetime(session: session)
        XCTAssertTrue(once.reserve())
        XCTAssertFalse(once.reserve())
        XCTAssertFalse(once.isRetired)
        let retired = Executor.Lifetime(session: session)
        retired.retire()
        XCTAssertFalse(retired.reserve())
        XCTAssertTrue(retired.isRetired)
    }

    func testCreationPanelPinCancellationRetiresOnlyBoundLifetime() throws {
        let f = try Fixture()
        let other = Executor.Lifetime(session: f.session)
        let panel = try XCTUnwrap(f.open())
        XCTAssertEqual(panel.phase, .editing)
        XCTAssertFalse(f.lifetime.isRetired)
        XCTAssertTrue(panel.close())
        XCTAssertEqual(panel.phase, .closed)
        XCTAssertEqual(panel.draft.state, .cancelled)
        XCTAssertTrue(f.lifetime.isRetired)
        XCTAssertFalse(other.isRetired)
        XCTAssertTrue(f.calls.isEmpty)
    }

    func testCreationPanelNotifyPublishesAfterEachTransition() async throws {
        let cases: [(Wire.Reply, Panel.Phase)] = [
            (.applied, .applied),
            (.refused(.nameTaken), .refused(.nameTaken)),
            (.lost, .unconfirmed)
        ]
        for (reply, outcome) in cases {
            let f = try Fixture()
            let panel = try XCTUnwrap(f.open(reply))
            var phases: [Panel.Phase] = []
            let observing = panel.objectWillChange.sink { _ in phases.append(panel.phase) }
            defer { observing.cancel() }

            let work = try submit(Sheet(panel: panel, lang: .en))
            XCTAssertEqual(phases, [.submitting])
            await work.value
            XCTAssertEqual(phases, [.submitting, outcome])
            XCTAssertTrue(panel.close())
            XCTAssertFalse(panel.close())
            XCTAssertEqual(phases, [.submitting, outcome, .closed])
            XCTAssertEqual(f.calls.count, 1)
            XCTAssertEqual(f.refreshes.count, outcome == .unconfirmed ? 0 : 1)
            XCTAssertEqual(f.reconciliations.count, outcome == .unconfirmed ? 1 : 0)
        }
    }

    func testCreationPanelNotifyNestedCloseDuringSubmissionPublishesOnce() async throws {
        let f = try Fixture()
        let panel = try XCTUnwrap(f.open())
        var phases: [Panel.Phase] = []
        let observing = panel.objectWillChange.sink { _ in
            phases.append(panel.phase)
            if panel.phase == .submitting {
                XCTAssertTrue(panel.close())
                XCTAssertEqual(panel.phase, .closed)
            }
        }
        defer { observing.cancel() }

        let work = try submit(Sheet(panel: panel, lang: .en))
        XCTAssertEqual(phases, [.submitting])
        XCTAssertEqual(panel.phase, .closed)
        XCTAssertTrue(f.lifetime.isRetired)
        await work.value
        XCTAssertEqual(panel.phase, .closed)
        XCTAssertEqual(phases, [.submitting])
        XCTAssertTrue(f.calls.isEmpty)
        XCTAssertTrue(f.refreshes.isEmpty)
        XCTAssertTrue(f.reconciliations.isEmpty)
    }
}
