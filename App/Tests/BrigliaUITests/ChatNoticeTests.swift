import HostKit
import SwiftUI
import XCTest
@testable import BrigliaUI

@MainActor
final class ChatNoticeTests: XCTestCase {
    func testEveryMainFaceActionHasAPlaceInChat() {
        let shots = Screenshots.all.filter { $0.input != nil }
        XCTAssertGreaterThan(shots.count, 60)
        for lang in Lang.allCases {
            var kinds = Set<String>()
            var rows = Set<String>()
            for shot in shots {
                guard let input = shot.input else { continue }
                let face = WindowModel.face(input, lang: lang)
                let question = shot.question?(L(lang, name: face.name))
                rows.insert(face.row)
                check(face, question, shot.name, kinds: &kinds)
            }
            for input in otherFaces {
                let face = WindowModel.face(input, lang: lang)
                rows.insert(face.row)
                check(face, nil, face.title, kinds: &kinds)
            }
            let expectedRows = Set((1...16).map { String($0) } + ["3a"] + (19...26).map { String($0) })
            XCTAssertTrue(expectedRows.isSubset(of: rows), "Missing rows \(expectedRows.subtracting(rows))")
            let required = ["start", "stop", "askBusy", "cancel", "retry", "turnOffAnyway", "showDetails",
                            "move", "openLoginItems", "registerAgain", "allowDocuments", "openDocumentsSettings",
                            "pair", "addProvider", "giveAccess", "keepAwake", "installUpdate", "openAgain",
                            "chooseRoute", "openFullSettings", "setUpToolsAgain", "leaveCancel", "showLeaveResult"]
            XCTAssertTrue(Set(required).isSubset(of: kinds), "Missing fixtures for \(Set(required).subtracting(kinds))")
        }
    }

    func testTheStripStaysAwayWhenThereIsNothingToDo() {
        func notice(_ row: String, line: String = "", extras: Bool = true, partly: Bool = false,
                    change: (inout MainFace) -> Void = { _ in }) -> ChatNotice {
            var face = MainFace(row: row, name: "Vera", button: row == "7" ? .pulsingOn : .on, buttonLabel: "", press: .none,
                                title: "The title", line: line, provider: "", talk: "")
            face.hasExtras = extras
            face.partlyOff = partly
            change(&face)
            return ChatNotice(face)
        }
        let l = L(.en)
        for extras in [false, true] {
            for row in ["5", "6", "15"] {
                XCTAssertFalse(notice(row, line: "Working in the background.", extras: extras).showStatus, row)
                XCTAssertFalse(notice(row, extras: extras).moving, row)
            }
            for row in ["3", "7", "16"] {
                XCTAssertTrue(notice(row, extras: extras).moving, row)
                XCTAssertFalse(notice(row, extras: extras).showStatus, row)
                XCTAssertTrue(notice(row, line: "It is taking longer than usual.", extras: extras).showStatus, row)
                XCTAssertFalse(notice(row, line: "It is taking longer than usual.", extras: extras).moving, row)
            }
        }
        XCTAssertTrue(notice("15", line: "One is still open in its own Terminal window.", partly: true).showStatus)
        // Everybody turns off. While the others start, a ready one says Ready.
        XCTAssertEqual(notice("3").status(.ready, l), "The title")
        XCTAssertEqual(notice("7").status(.ready, l), ChatScreen.Assistant.State.ready.label(l))
        XCTAssertEqual(notice("7").status(.working, l), ChatScreen.Assistant.State.working.label(l))
        XCTAssertEqual(notice("7").status(.off, l), "The title")
        XCTAssertEqual(notice("7").status(.failed, l), ChatScreen.Assistant.State.failed.label(l))
        XCTAssertEqual(notice("6").status(.ready, l), ChatScreen.Assistant.State.ready.label(l))
        // On, and the conversation is not there yet. Only when it does not come at all is it not available.
        XCTAssertEqual(notice("6").status(.unavailable, connecting: true, l), "Connecting…")
        XCTAssertEqual(notice("6").status(.unavailable, l), ChatScreen.Assistant.State.unavailable.label(l))
        XCTAssertEqual(notice("7").status(.unavailable, connecting: true, l), "The title")
        XCTAssertEqual(notice("6").status(.ready, connecting: true, l), ChatScreen.Assistant.State.ready.label(l))

        let failed = UpdateRow(line: l.checkFailed, button: nil, warning: true, onlyCheckFailed: true)
        XCTAssertNil(notice("6") { $0.update = failed }.update)
        let offer = UpdateRow(line: "A new version of Briglia is ready.", button: nil)
        XCTAssertEqual(notice("6") { $0.update = offer }.update, offer)
    }

    private func check(_ face: MainFace, _ question: Question?, _ name: String, kinds: inout Set<String>) {
        let notice = ChatNotice(face, question: question)
        XCTAssertEqual(notice.title, face.title, name)
        XCTAssertEqual(notice.line, face.line, name)
        XCTAssertEqual(notice.banner, face.banner, name)
        XCTAssertEqual(notice.question, question, name)
        // A check that failed by itself is said in Settings only.
        XCTAssertEqual(notice.update, face.update?.onlyCheckFailed == true ? nil : face.update, name)
        XCTAssertFalse(notice.moving && notice.showStatus, name)
        if let primary = notice.primary {
            XCTAssertTrue(notice.showStatus, name)
            XCTAssertFalse(primary.label.isEmpty, name)
            XCTAssertEqual(primary.label, face.buttonLabel, name)
        }
        if face.lineAction != nil { XCTAssertTrue(notice.showStatus, name) }
        let main: Action?
        switch face.press {
        case .none:
            XCTAssertNil(notice.primary, name)
            XCTAssertNil(notice.power, name)
            main = nil
        case .start, .stop, .askBusy:
            main = notice.power
        default:
            main = notice.primary?.action ?? notice.banner.flatMap { $0.button == nil ? nil : $0.action }
        }

        // Original control                         Chat location
        let table: [(String, Action?, Action?)] = [
            ("Power / repair", face.press == .none ? nil : face.press, main),
            ("Beside the line", face.lineAction?.action, notice.showStatus ? notice.lineAction?.action : nil),
            ("Provider → header", face.providerAction, notice.provider),
            ("Talk to it from → menu", .pair, notice.phones),
            ("Banner", face.banner?.action, notice.banner?.action),
            ("Question", question?.action, notice.question?.action),
            ("Update", face.updateAction, notice.update?.button.map { .update($0.command) })
        ]
        for (place, expected, actual) in table {
            XCTAssertEqual(actual, expected, "\(name), \(place)")
            if let actual { kinds.insert(actual.kind) }
        }
        XCTAssertEqual(notice.lineAction, face.lineAction, name)
        XCTAssertEqual(notice.banner?.extra, face.banner?.extra, name)
        XCTAssertEqual(notice.question?.alternatives, question?.alternatives, name)
        for action in notice.banner?.extra ?? [] { kinds.insert(action.action.kind) }
    }

    /// The non-picture cases in WindowModelTests include repairs, a waiting
    /// restart, three choices for Documents and the leave process.
    private var otherFaces: [WindowInput] {
        let on = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)
        let off = Screenshots.snap(view: "off", desired: "stopped")
        var cases: [WindowInput] = [
            .init(snapshot: nil, background: .notFound, registrationExpected: true),
            .init(snapshot: nil, background: .notRegistered, registrationExpected: true),
            .init(snapshot: nil, background: .notRegistered),
            .init(snapshot: on, toolsNotMarked: true),
            .init(snapshot: Screenshots.snap(view: "telegram_session", desired: "stopped") {
                $0.pending = .init(id: "t", kind: "telegram", phase: "session", targetOwned: false)
            }, pairingWindowOpen: true),
            .init(snapshot: off, background: .requiresApproval),
            .init(snapshot: Screenshots.snap(view: "one_moment") { $0.leaseHeld = true }, sameViewFor: 31),
            .init(snapshot: Screenshots.snap(view: "needs_attention", detail: "root") { $0.lastError = "root" }),
            .init(snapshot: Screenshots.snap(view: "starting") { $0.lastError = "tool_folders" }),
            .init(snapshot: Screenshots.snap(view: "off", desired: "stopped") { $0.lastError = "tool_folders" }),
            .init(snapshot: Screenshots.snap(view: "waiting_idle", owner: Screenshots.owner(task: true), own: true) {
                $0.pending = .init(id: "r", kind: "restart", phase: "handover", whenIdle: true, decision: "busy", targetOwned: true)
            })
        ]
        for (kind, phase, owned) in [("move", "handover", false), ("stop", "recorded", false),
                                     ("stop", "recorded", true), ("stop", "sent", true), ("start", "starting", false)] {
            cases.append(.init(snapshot: Screenshots.snap(view: "needs_attention", detail: "assistants") {
                $0.pending = .init(id: "p1", kind: kind, phase: phase, targetOwned: owned)
            }))
        }
        for docs in [DocumentsAccess.unknown, .asking, .allowed, .refused] {
            cases.append(.init(snapshot: Screenshots.snap(view: "needs_attention", detail: "not_ready"), documents: docs))
            cases.append(.init(snapshot: Screenshots.snap(view: "running", owner: Screenshots.owner(landing: "waiting"),
                                                         own: true, permissions: "less"), documents: docs))
        }
        let leaves: [LeaveFace] = [.init(phase: nil), .init(phase: .stopping), .init(phase: .stopping, stuck: true),
                                   .init(phase: .stopping, cannotTell: true), .init(phase: .stopping, notSaved: true),
                                   .init(phase: .stopping, waitingForStarter: true), .init(phase: .unregistering),
                                   .init(phase: .verifying), .init(phase: .done), .init(phase: .done, others: true),
                                   .init(phase: .failed, left: ["label"])]
        for leave in leaves {
            cases.append(.init(snapshot: on, leave: leave))
            cases.append(.init(snapshot: off, leave: leave))
        }
        return cases
    }
}

#if DEBUG
extension ChatNoticeTests {
    /// Compare the visible result and requests to the old window's own
    /// action on a second inert app. Include the ids in conditional actions.
    func testMountedNoticeActionsMatchTheMainWindow() throws {
        let w = try LiveChatFixture()
        defer { w.close() }
        var cases: [(WindowInput, Question?)] = Screenshots.all.compactMap { shot in
            guard let input = shot.input else { return nil }
            let face = WindowModel.face(input, lang: .en)
            return (input, shot.question?(L(.en, name: face.name)))
        }
        cases += otherFaces.map { ($0, nil) }
        var covered = Set<String>()
        for (input, question) in cases {
            let face = WindowModel.face(input, lang: .en)
            let notice = ChatNotice(face, question: question)
            var buttons: [(String, Action)] = []
            if let question {
                if !question.confirm.isEmpty { buttons.append((question.confirm, question.action)) }
                buttons += question.alternatives.map { ($0.label, $0.action) }
            } else {
                buttons.append(("Choose AI", notice.provider))
                if let action = notice.power {
                    let screen = w.chat.screen(face: face, question: nil, lang: .en)
                    buttons.append((screen.powerLabel(L(.en)), action))
                }
                if let action = notice.primary, !action.label.isEmpty { buttons.append((action.label, action.action)) }
                if let action = notice.lineAction { buttons.append((action.label, action.action)) }
                if let banner = notice.banner {
                    if let title = banner.button { buttons.append((title, banner.action)) }
                    buttons += banner.secondary
                }
                if let update = notice.update, let button = update.button, !button.disabled {
                    buttons.append((update.line, .update(button.command)))
                }
            }
            for (title, action) in buttons where action != .none && !covered.contains(action.kind) {
                var oldRequests: [HostRequest] = []
                var chatRequests: [HostRequest] = []
                func application(_ send: @escaping (HostRequest) -> Void) -> AppModel {
                    var outside = AppOutside()
                    outside.lab = true
                    outside.send = { request, _ in send(request) }
                    let model = AppModel(outside: outside)
                    model.lang = .en
                    model.onboarding.termsAccepted = Onboarding.termsVersion
                    model.onboarding.warningAccepted = Onboarding.warningVersion
                    model.onboarding.setupCompleted = true
                    model.background = input.background
                    model.snapshot = input.snapshot
                    model.question = question
                    return model
                }
                let old = application { oldRequests.append($0) }
                let app = application { chatRequests.append($0) }
                let actions = ChatActions(model: app, grid: nil, face: face)
                var screen = actions.enabled(app.chat.screen(face: face, question: question, lang: .en))
                screen.showsColumn = true
                let expected: ChatEvent = title == "Choose AI" ? .provider(screen.selected.target)
                    : question == nil ? .perform(action) : .answer(action)
                var pressed: [ChatEvent] = []
                let host = NSHostingView(rootView: ChatWindowView(screen: screen, lang: .en) { event in
                    pressed.append(event)
                    app.chat.handle(event, management: actions.perform)
                })
                host.sizingOptions = []
                host.frame = w.host.bounds
                w.window.contentView = host
                host.layoutSubtreeIfNeeded()
                w.settle()
                try w.press(title, in: host)
                if question == nil { old.perform(action) } else { old.answer(action) }
                XCTAssertEqual(pressed, [expected], title)
                XCTAssertEqual(chatRequests, oldRequests, title)
                XCTAssertEqual(app.question, old.question, title)
                XCTAssertEqual(app.routeSession != nil, old.routeSession != nil, title)
                XCTAssertEqual(app.pairingWanted, old.pairingWanted, title)
                XCTAssertEqual(app.settingsWanted, old.settingsWanted, title)
                XCTAssertEqual(app.face.press, old.face.press, title)
                covered.insert(action.kind)
            }
        }
        let required = ["start", "stop", "askBusy", "cancel", "retry", "turnOffAnyway", "showDetails",
                        "move", "openLoginItems", "registerAgain", "allowDocuments", "openDocumentsSettings",
                        "pair", "addProvider", "giveAccess", "keepAwake", "installUpdate", "openAgain",
                        "chooseRoute", "openFullSettings", "setUpToolsAgain", "leaveCancel", "showLeaveResult"]
        XCTAssertTrue(Set(required).isSubset(of: covered), "Missing presses \(Set(required).subtracting(covered))")
    }
}
#endif
