#if DEBUG
import AppKit
import ChatTestSupport
import SwiftUI
import XCTest
@testable import BrigliaUI
@testable import HostKit

final class AssistantServer: ChatTestListener {
    @MainActor var member: ChatModel.Member {
        var owner = Screenshots.owner()
        owner.pid = getpid()
        if case .found(let info) = Proc.info(getpid()) { owner.startTime = info.startTime }
        return .init(assistant: .init(id: id, name: name, character: .bree), ai: "AI " + name,
                     endpoint: ChatEndpoint(socket: url, owner: owner))
    }
    var target: AssistantTarget { id }

    init(_ name: String, profile: String = "default", generation: String = "one") throws {
        self.name = name
        id = .init(installationID: "one", profileID: profile, generation: generation)
        try super.init()
    }

    private let name: String
    private let id: AssistantTarget

    var starting: ChatModel.Member { without(.starting) }
    var unreachable: ChatModel.Member { without(.unavailable) }
    var off: ChatModel.Member { without(.off) }

    private func without(_ state: ChatScreen.Assistant.State) -> ChatModel.Member {
        .init(assistant: .init(id: id, name: name, character: .bree, state: state), ai: "", endpoint: nil)
    }

    func message(_ text: String, user: Bool = false) -> [String: Any] {
        ["type": "message", "id": text, "role": user ? "user" : "assistant",
         "queued": false, "text": text, "ts": 1234]
    }

    func hello(_ texts: [String], epoch: Int = 1, last: Int? = nil, unsettled: Bool = false,
               next: String? = nil, working: Bool = false) throws {
        try accept()
        var greeting: [String: Any] = [
            "type": "hello", "chat": 1, "target": ["profile": id.profileID, "generation": id.generation],
            "epochs": ["first": epoch, "last": last ?? epoch, "unsettled": unsettled] as [String: Any],
            "history": texts.map { message($0) }, "turn_active": working, "status": "Ready",
            "images_dir": "", "documents_dir": "", "privacy": false
        ]
        greeting["next"] = next
        try line(greeting)
    }

    func status(_ privacy: Bool = false, started: Int? = nil) throws {
        var value: [String: Any] = ["type": "status", "privacy": privacy, "status": "Working", "turn_active": true]
        value["turn_started"] = started
        try line(value)
    }
}

@MainActor
final class LiveChatFixture {
    let app: AppModel
    let window: NSWindow
    let host: NSHostingView<LiveChatWindow>
    var chat: ChatModel { app.chat }
    var screen: ChatScreen { chat.screen(face: app.face, question: app.question, lang: .en) }

    init(_ model: AppModel? = nil) throws {
        let app = model ?? AppModel(outside: .init(send: { _, _ in }))
        self.app = app
        app.lang = .en
        if model == nil {
            app.onboarding.termsAccepted = Onboarding.termsVersion
            app.onboarding.warningAccepted = Onboarding.warningVersion
            app.onboarding.setupCompleted = true
            app.background = .enabled
            app.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)
        }
        app.mainWindow(visible: true)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        guard let display = NSScreen.main else { throw XCTSkip("No screen") }
        let rect = NSRect(origin: display.visibleFrame.origin, size: ChatWindowView.standard)
        window = NSWindow(contentRect: rect, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        host = NSHostingView(rootView: LiveChatWindow(model: app))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: rect.size)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        settle()
    }

    func close() {
        app.mainWindow(visible: false)
        chat.update([])
        window.close()
    }

    func send(_ event: ChatEvent) {
        chat.handle(event, management: ChatActions(model: app, grid: app.assistantGridInput, face: app.face).perform)
    }

    func settle(_ delay: Double = 0.06) {
        RunLoop.current.run(until: Date().addingTimeInterval(ChatTestListener.pause(delay)))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) throws {
        let end = Date().addingTimeInterval(20)
        while !condition() {
            if Date() > end {
                XCTFail("Window did not reach the expected state: \(screen.field), \(screen.rows.count) rows, " +
                        "sheet \(window.attachedSheet != nil), route \(app.routeSession != nil), question \(app.question != nil), " +
                        "setup \(app.needsSetup), leave \(app.showsLeave)", file: file, line: line)
                throw POSIXError(.ETIMEDOUT)
            }
            settle(0.002)
        }
    }

    func views<T: NSView>(_ type: T.Type) -> [T] {
        func collect(_ view: NSView) -> [T] {
            [view as? T].compactMap { $0 } + view.subviews.flatMap(collect)
        }
        return collect(host)
    }

    // Include AX values, tooltips, the editor, and all laid-out messages,
    // even the ones outside the scroll view's clip.
    func text() -> String {
        var seen = Set<ObjectIdentifier>()
        func collect(_ item: NSObject) -> [String] {
            guard seen.insert(ObjectIdentifier(item)).inserted else { return [] }
            func ask(_ name: String) -> Any? {
                let selector = NSSelectorFromString(name)
                return item.responds(to: selector) ? item.perform(selector)?.takeUnretainedValue() : nil
            }
            let values = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue", "accessibilityHelp"]
                .compactMap { name -> String? in
                    let v = ask(name)
                    return (v as? NSAttributedString)?.string ?? v as? String
                }
            return values + ((ask("accessibilityChildren") as? [NSObject]) ?? []).flatMap(collect)
        }
        var values = collect(host)
        values += views(NSHostingView<MessageView>.self).map { $0.rootView.row.text }
        values += views(NSTextView.self).map(\.string)
        return values.joined(separator: "\n")
    }

    func press(_ title: String, in root: NSView? = nil) throws {
        var visited = Set<ObjectIdentifier>()
        func search(_ item: NSObject) -> Bool {
            guard visited.insert(ObjectIdentifier(item)).inserted else { return false }
            func value(_ name: String) -> Any? {
                let selector = NSSelectorFromString(name)
                return item.responds(to: selector) ? item.perform(selector)?.takeUnretainedValue() : nil
            }
            let press = NSSelectorFromString("accessibilityPerformPress")
            if item.responds(to: press), ["accessibilityLabel", "accessibilityTitle"].contains(where: {
                let v = value($0)
                return (v as? String ?? (v as? NSAttributedString)?.string) == title
            }) {
                typealias Press = @convention(c) (NSObject, Selector) -> Bool
                if unsafeBitCast(item.method(for: press), to: Press.self)(item, press) { return true }
            }
            return ((value("accessibilityChildren") as? [NSObject]) ?? []).contains(where: search)
        }
        XCTAssertTrue(search(root ?? host), title)
        settle()
    }
}

@MainActor
final class LiveChatTests: XCTestCase {
    func testSoloAdditionConcurrentMessagesMissingRosterAndRecreation() throws {
        let first = try AssistantServer("Desk")
        let other = try AssistantServer("Home", profile: "home", generation: "two")
        let w = try LiveChatFixture()
        defer { w.close() }
        w.chat.update([first.member])
        try first.hello(["Only here"])
        try w.until { w.text().contains("Only here") }
        XCTAssertFalse(w.screen.showsColumn)
        let desk = w.screen.selected
        let roster = [first.member, other.member]
        w.chat.update(roster)
        try other.hello(["Private home"])
        try w.until { w.screen.assistants.last?.preview == "Private home" }
        XCTAssertTrue(w.screen.showsColumn)
        w.send(.select(other.target))
        let home = w.screen.selected
        w.send(.input(home, .edit("Home draft")))
        try other.line(other.message("Home reply"))
        w.send(.select(first.target))
        try first.line(first.message("Desk reply"))
        w.send(.input(home, .edit("Changed home draft")))
        w.send(.input(desk, .edit("Desk draft")))
        try w.until { w.screen.rows.last?.text == "Desk reply" && w.screen.assistants.last?.unread == .count(1) }
        XCTAssertEqual(w.screen.draft, "Desk draft")
        XCTAssertFalse(w.screen.rows.contains { $0.text.contains("Home") })
        w.send(.select(other.target))
        w.settle()
        XCTAssertEqual(w.screen.draft, "Changed home draft")
        XCTAssertEqual(w.screen.rows.map(\.text), ["Private home", "Home reply"])
        let before = w.screen
        for _ in 0..<4 { w.chat.update(nil); w.settle() }
        XCTAssertEqual(w.screen, before)
        w.chat.update(roster)
        w.settle()
        XCTAssertFalse(first.hasConnection || other.hasConnection, "A second live session was opened")
        w.chat.update([first.member])
        XCTAssertEqual(w.screen.selected, desk)
        let again = try AssistantServer("Home", profile: "home", generation: "three")
        w.chat.update([first.member, again.member])
        try again.hello([])
        w.send(.select(again.target))
        try w.until { w.screen.field == .write }
        w.send(.input(home, .edit("Stale edit")))
        w.settle()
        XCTAssertTrue(w.screen.rows.isEmpty && w.screen.draft.isEmpty)
        XCTAssertEqual(w.screen.assistants.last?.preview, "")
        XCTAssertFalse(w.text().contains("Home reply") || w.text().contains("home draft"))
    }

    func testSelectionRestoresOnlyTheSavedProfileAndGeneration() throws {
        let first = try AssistantServer("Desk")
        let other = try AssistantServer("Home", profile: "home", generation: "two")
        let replacement = try AssistantServer("Home", profile: "home", generation: "three")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppModel(outside: .init())
        let old = ChatModel(defaults: defaults)
        old.update([first.off, other.off])
        old.handle(.select(other.target)) { _ in XCTFail() }
        let reopened = ChatModel(defaults: defaults)
        reopened.update([first.off, other.off])
        XCTAssertEqual(reopened.screen(face: app.face, question: nil, lang: .en).assistant?.name, "Home")
        let replaced = ChatModel(defaults: defaults)
        replaced.update([first.off, replacement.off])
        XCTAssertEqual(replaced.screen(face: app.face, question: nil, lang: .en).assistant?.name, "Desk")
    }

    func testANewAssistantOpensOnceItIsInTheList() throws {
        let first = try AssistantServer("Desk")
        let other = try AssistantServer("Home", profile: "home", generation: "ABC")
        let app = AppModel(outside: .init())
        func name(_ model: ChatModel) -> String? { model.screen(face: app.face, question: nil, lang: .en).assistant?.name }
        // In the list already, or only later.
        var model = ChatModel()
        model.update([first.off, other.off])
        XCTAssertEqual(name(model), "Desk")
        model.show("home", "abc")
        XCTAssertEqual(name(model), "Home")
        model = ChatModel()
        model.update([first.off])
        model.show("home", "abc")
        XCTAssertEqual(name(model), "Desk")
        model.update([first.off, other.off])
        XCTAssertEqual(name(model), "Home")
        // Once: another choice stays.
        model.handle(.select(first.target)) { _ in XCTFail() }
        model.update([first.off, other.off])
        XCTAssertEqual(name(model), "Desk")
        // Chosen or written meanwhile: nobody is taken away from there.
        for event in [ChatEvent.select(first.target), .input(.init(target: first.target, epoch: 0), .edit("Draft"))] {
            model = ChatModel()
            model.update([first.off])
            model.show("home", "abc")
            model.handle(event) { _ in }
            model.update([first.off, other.off])
            XCTAssertEqual(name(model), "Desk")
        }
        // Another one with the same profile name is not the new one.
        model = ChatModel()
        model.update([first.off])
        model.show("home", "abd")
        model.update([first.off, other.off])
        XCTAssertEqual(name(model), "Desk")
    }

    func testTheColumnStaysAsItWasLeft() throws {
        let first = try AssistantServer("Desk")
        let other = try AssistantServer("Home", profile: "home", generation: "two")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppModel(outside: .init())
        func shows(_ rows: [ChatModel.Member], choose: Bool? = nil) -> Bool {
            let model = ChatModel(defaults: defaults)
            model.update(rows)
            if let choose { model.handle(.column(choose)) { _ in XCTFail() } }
            return model.screen(face: app.face, question: nil, lang: .en).showsColumn
        }
        // Nobody chose yet: only with several assistants.
        XCTAssertFalse(shows([first.off]))
        XCTAssertTrue(shows([first.off, other.off]))
        XCTAssertTrue(shows([first.off], choose: true))
        XCTAssertTrue(shows([first.off]))
        XCTAssertFalse(shows([first.off, other.off], choose: false))
        XCTAssertFalse(shows([first.off, other.off]))
    }

    func testOffOnShortAndLongDisconnect() throws {
        let a = try AssistantServer("Desk")
        let w = try LiveChatFixture()
        defer { w.close() }
        w.chat.update([a.off])
        XCTAssertEqual(w.screen.field, .off)
        XCTAssertTrue(w.screen.rows.isEmpty)
        XCTAssertEqual(w.screen.assistant?.preview, "")
        w.chat.update([a.member])
        try a.hello(["Remember"])
        try w.until { w.screen.rows.count == 1 }
        let before = w.screen
        a.hangUp()
        w.settle(0.65)
        XCTAssertEqual(w.screen, before)
        try a.hello(["Remember"])
        w.settle(0.2)
        a.hangUp()
        w.settle(5)
        XCTAssertEqual(w.screen.field, .unavailable)
        XCTAssertTrue(w.text().contains("Chat isn't available right now"))
        try a.hello(["Back again"])
        try w.until { w.screen.rows.last?.text == "Back again" }
        w.send(.column(true))
        w.settle()
        try w.press("Turn Briglia off")
        w.app.snapshot = Screenshots.snap(view: "off", desired: "stopped")
        w.chat.update([a.off])
        w.settle()
        XCTAssertEqual(w.screen.field, .off)
        XCTAssertTrue(w.text().contains("Back again"))
        try w.press("Turn on Briglia")
        w.app.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)
        w.chat.update([a.member])
        w.settle()
        XCTAssertFalse(w.text().contains("Back again"))
        try a.hello(["New greeting"], epoch: 2)
        try w.until { w.text().contains("New greeting") }
        XCTAssertFalse(w.text().contains("Back again"))
        XCTAssertEqual(w.screen.assistant?.preview, "New greeting")
        w.chat.update([a.off])
        XCTAssertTrue(w.screen.rows.isEmpty, "A stop elsewhere must not retain dimmed text")
    }

    func testVoiceOverSaysWhoWroteAMessage() throws {
        let a = try AssistantServer("Desk")
        let w = try LiveChatFixture()
        defer { w.close() }
        w.chat.update([a.member])
        try a.hello([])
        try w.until { w.screen.field == .write }
        XCTAssertFalse(w.text().split(separator: "\n").contains("You"))
        try a.line(a.message("Mine", user: true))
        try a.line(a.message("Hers"))
        try w.until { w.screen.rows.count == 2 }
        w.settle()
        let lines = w.text().split(separator: "\n")
        let mine = try XCTUnwrap(lines.firstIndex(of: "You"))
        XCTAssertEqual(lines[(mine + 1)...].first { $0 == "Mine" || $0 == "Hers" }, "Mine")
        XCTAssertGreaterThan(lines.filter { $0 == "Desk" }.count, 0)
    }

    func testAStartingAssistantSaysSo() throws {
        let first = try AssistantServer("Desk")
        let new = try AssistantServer("Home", profile: "home", generation: "two")
        let w = try LiveChatFixture()
        defer { w.close() }
        w.send(.column(true))
        w.chat.update([first.member, new.starting])
        try first.hello(["At the desk"])
        try w.until { w.screen.rows.count == 1 }
        w.send(.select(new.target))
        // Longer than a missing connection is waited for.
        w.settle(4)
        XCTAssertEqual(w.screen.field, .waiting)
        XCTAssertTrue(w.text().contains("Starting…"))
        XCTAssertFalse(w.text().contains("Chat isn't available right now"))
        w.chat.update([first.member, new.member])
        try new.hello(["At home"])
        try w.until { w.text().contains("At home") }
        XCTAssertEqual(w.screen.assistant?.state, .ready)

        // After On the first one is ready before the others.
        w.chat.turningOff(true)
        w.chat.update([first.off, new.off])
        XCTAssertEqual(w.screen.assistant?.state, .off)
        w.chat.update([first.member, new.starting])
        w.settle()
        XCTAssertEqual(w.screen.assistant?.state, .starting)
        XCTAssertEqual(w.screen.field, .off)
        XCTAssertTrue(w.text().contains("At home"), "The dimmed conversation stays while it starts")
        XCTAssertTrue(w.text().contains("Starting…"))
        // It never answered.
        w.chat.update([first.member, new.unreachable])
        w.settle(4)
        XCTAssertEqual(w.screen.field, .unavailable)
        XCTAssertFalse(w.text().contains("At home"))
        XCTAssertFalse(w.text().contains("Starting…"))
    }

    func testPrivacyShowResetUnsettledAndReplacementNeverExposeWithdrawnText() throws {
        let a = try AssistantServer("Desk")
        let w = try LiveChatFixture()
        defer { w.close() }
        w.chat.update([a.member])
        w.send(.column(true))
        try a.hello(["Old words"])
        try w.until { w.text().contains("Old words") }
        w.send(.input(w.screen.selected, .edit("Old draft")))
        func hidden() {
            w.settle()
            XCTAssertFalse(w.text().contains("Old words"))
            XCTAssertFalse(w.text().contains("Old draft"))
            XCTAssertTrue(w.screen.rows.isEmpty)
            XCTAssertEqual(w.screen.assistant?.preview, "")
        }
        try a.status(true)
        try w.until { w.screen.field == .privacy }
        hidden()
        try w.press("Show conversation")
        let show = try a.answer(type: "command_result")
        XCTAssertEqual(show["type"] as? String, "command")
        XCTAssertEqual(show["line"] as? String, "/show")
        hidden()
        try a.status()
        try w.until { a.hasConnection }
        hidden()
        try a.hello(["Old words"], last: 2)
        try w.until { w.screen.rows.count == 1 }
        XCTAssertEqual(w.screen.draft, "Old draft")
        try a.line(["type": "history_reset"])
        try w.until { w.screen.rows.isEmpty }
        hidden()
        w.chat.turningOff(true)
        w.chat.update([a.off])
        hidden()
        // Consume the reconnect already accepted by the listener.
        // It can be closed again by now.
        if a.hasConnection { try? a.accept(); a.hangUp() }
        w.chat.update([a.member])
        try a.hello(["Old words"], epoch: 1, last: 3, unsettled: true)
        try w.until { w.screen.field == .unavailable }
        hidden()
        try a.line(["type": "history_reset"])
        try w.until { a.hasConnection }
        hidden()
        try a.hello(["Other words"], epoch: 3)
        try w.until { w.text().contains("Other words") }
        XCTAssertFalse(w.text().contains("Old words") || w.text().contains("Old draft"))
        XCTAssertEqual(w.screen.draft, "")
        XCTAssertFalse(a.hasConnection)
    }

    func testWrongGreetingImmediatelyWithdrawsThePreviousConversation() throws {
        let a = try AssistantServer("Desk")
        let w = try LiveChatFixture()
        defer { w.close() }
        w.chat.update([a.member])
        w.send(.column(true))
        try a.hello(["Before replacement"])
        try w.until { w.text().contains("Before replacement") }
        a.hangUp()
        try w.until { a.hasConnection }
        try a.accept()
        try a.line(["type": "hello", "chat": 1, "target": ["profile": "default", "generation": "other"],
                    "epochs": ["first": 1, "last": 1], "history": [a.message("Wrong conversation")],
                    "turn_active": false, "status": "Ready", "images_dir": "", "documents_dir": "", "privacy": false])
        w.settle(0.3)
        w.chat.turningOff(true)
        w.chat.update([a.off])
        w.settle()
        XCTAssertFalse(w.text().contains("Before replacement"))
        XCTAssertFalse(w.text().contains("Wrong conversation"))
        XCTAssertEqual(w.screen.assistant?.preview, "")
    }

    func testStopUsesCapturedPeerOnceAndFailureStaysWithThatAssistant() throws {
        let first = try AssistantServer("Desk")
        let other = try AssistantServer("Home", profile: "home", generation: "two")
        let w = try LiveChatFixture()
        defer { w.close() }
        w.chat.update([first.member, other.member])
        try first.hello(["First"], working: true)
        try other.hello(["Second"], working: true)
        try w.until { w.screen.canStop && w.screen.assistants.last?.preview == "Second" }
        let target = w.screen.selected
        w.send(.select(other.target))
        w.send(.input(target, .stop))
        try w.until { first.hasConnection }
        XCTAssertFalse(other.hasConnection)
        let stop = try first.answer(type: "nack")
        XCTAssertEqual(stop["type"] as? String, "stop")
        w.settle()
        XCTAssertNil(w.screen.failure)
        w.send(.select(first.target))
        try w.until { w.text().contains("Couldn’t confirm") }
        first.hangUp()
        try w.until { first.hasConnection }
        try first.hello(["First"], working: true)
        w.settle(0.3)
        XCTAssertFalse(first.hasConnection || other.hasConnection)
    }

    func testHistoryRetryGapAndBeginning() throws {
        let a = try AssistantServer("Desk")
        let w = try LiveChatFixture()
        defer { w.close() }
        w.chat.update([a.member])
        try a.hello(["Tail"], next: "before")
        try w.until { a.hasRequest && w.screen.rows.first?.history == .loading }
        let request = try a.readRequest()
        XCTAssertEqual(request["cursor"] as? String, "before")
        try a.refuse(try XCTUnwrap(request["ref"] as? String), "unavailable")
        try w.until { w.screen.rows.first?.history == .failed }
        w.settle()
        let retry = try XCTUnwrap(w.views(NSHostingView<MessageView>.self).first { $0.rootView.row.history == .failed })
        try w.press("Try again", in: retry)
        try w.until { a.hasRequest }
        let ref = try XCTUnwrap(a.readRequest()["ref"] as? String)
        try a.line(["type": "history_page", "ref": ref, "messages": [a.message("Older")],
                    "gap": ["start": 10, "end": 20]])
        try w.until { w.screen.rows.count == 3 }
        XCTAssertEqual(w.screen.rows.first?.history, .gap(start: .init(timeIntervalSince1970: 10),
                                                           end: .init(timeIntervalSince1970: 20)))
        XCTAssertEqual(w.screen.rows.suffix(2).map(\.text), ["Older", "Tail"])
        XCTAssertFalse(a.hasRequest)
    }
    func testUnreadRequiresTheFrontWindowAndTheBottomAndUsesADotAfterLosingTheMark() throws {
        let a = try AssistantServer("Desk")
        let b = try AssistantServer("Home", profile: "home", generation: "two")
        let w = try LiveChatFixture()
        defer { w.close() }
        var front = true
        ConversationList.inFrontForTesting = { front }
        defer { ConversationList.inFrontForTesting = nil }
        w.chat.update([a.member, b.member])
        try a.hello((1...60).map { "Row \($0)" })
        try b.hello(["Already seen"])
        try w.until { w.screen.rows.count == 60 }
        try a.line(a.message("Here"))
        try w.until { w.screen.rows.count == 61 && w.screen.assistant?.unread == ChatScreen.Assistant.Unread.none }
        let list = try XCTUnwrap(w.views(ConversationList.self).first)
        let clip = list.scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: 120))
        list.scroll.reflectScrolledClipView(clip)
        w.settle()
        XCTAssertFalse(list.jump.isHidden)
        // What the user writes elsewhere never counts, and marks as read what stands before it.
        try a.line(a.message("My own words", user: true))
        try a.line(a.message("While reading"))
        try w.until { w.screen.rows.count == 63 }
        w.settle()
        XCTAssertEqual(w.screen.assistant?.unread, .count(1))
        list.jump.performClick(nil)
        try w.until { w.screen.assistant?.unread == ChatScreen.Assistant.Unread.none }
        front = false
        try a.line(a.message("Behind"))
        try w.until { w.screen.assistant?.unread == .count(1) }
        front = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: w.window)
        try w.until { w.screen.assistant?.unread == ChatScreen.Assistant.Unread.none }
        w.send(.select(b.target))
        for i in 1...100 { try a.line(a.message("While away \(i)")) }
        try w.until { w.screen.assistants[0].unread == .overflow }
        a.hangUp()
        try w.until { a.hasConnection }
        try a.hello(["Far ahead"], next: "older")
        // The session checks one page for an overlap on reconnect.
        try w.until { a.hasRequest }
        try a.page(try XCTUnwrap(a.readRequest()["ref"] as? String), [a.message("No overlap")])
        try w.until { w.screen.assistants[0].unread == .dot }
        XCTAssertEqual(w.screen.assistants[0].preview, "Far ahead")
    }

    func testPreviewsOldCLIAndManagementWhileChatIsUnavailable() throws {
        let a = try AssistantServer("Desk")
        let b = try AssistantServer("Home", profile: "home", generation: "two")
        let w = try LiveChatFixture()
        defer { w.close() }
        w.chat.update([a.member, b.member])
        try a.accept()
        try a.line(["type": "hello", "version": "0.2.87"])
        try b.hello(["# **Hello**\n- [there](https://example.com)"])
        try w.until { w.screen.field == .oldCLI && w.screen.assistants[1].preview == "Hello there" }
        w.settle()
        XCTAssertTrue(w.text().contains("Update Briglia to chat here"))
        var face = w.app.face
        for (command, field) in [(UpdateCommand.check, ChatScreen.Field.oldCLI), (nil, .oldCLI), (.cancel(id: "one"), .waiting)] {
            face.update = UpdateRow(line: "Update", button: command.map { .init(title: "Press", command: $0, disabled: false) })
            XCTAssertEqual(w.chat.screen(face: face, question: nil, lang: .en).field, field)
        }
        XCTAssertEqual(w.chat.screen(face: w.app.face, question: nil, lang: .en, updating: true).field, .waiting)
        for (key, value, expected) in [("images", "a.png", "Picture"), ("documents", "a.txt", "a.txt"), ("voice", "", "Recording")] {
            var msg = b.message(key)
            msg["text"] = ""
            if key == "voice" { msg[key] = true } else { msg[key] = [value] }
            try b.line(msg)
            try w.until { w.screen.assistants[1].preview == expected }
        }
        try b.status()
        try w.until { w.text().contains("Working…") }
        try w.press("Settings")
        XCTAssertTrue(w.app.settingsWanted)
        w.app.settingsWanted = false
        try w.press("Choose AI")
        try w.until { w.window.attachedSheet != nil }
        XCTAssertNotNil(w.app.routeSession)
        w.app.routeSession = nil
        try w.until { w.window.attachedSheet == nil }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
            timestamp: 0, windowNumber: w.window.windowNumber, context: nil, characters: "P",
            charactersIgnoringModifiers: "p", isARepeat: false, keyCode: 35))
        XCTAssertTrue(w.window.performKeyEquivalent(with: event))
        XCTAssertTrue(w.app.pairingWanted)
        XCTAssertFalse(a.hasConnection)
    }

    func testFiveThousandRowsWithStatusesAndLiveMessagesHoldTheReadingPoint() throws {
        let a = try AssistantServer("Desk")
        let w = try LiveChatFixture()
        defer { w.close() }
        w.chat.update([a.member])
        try a.hello((4800..<5000).map { "Row \($0)" }, next: "4800", working: true)
        try w.until { w.screen.rows.count == 200 }
        for end in stride(from: 4800, to: 0, by: -60) {
            w.send(.older(w.screen.selected))
            try w.until { a.hasRequest }
            let request = try a.readRequest()
            XCTAssertEqual(request["cursor"] as? String, String(end))
            try a.page(try XCTUnwrap(request["ref"] as? String), ((end - 60)..<end).map { a.message("Row \($0)") },
                       next: end == 60 ? nil : String(end - 60))
            try w.until { w.screen.rows.count == 5000 - end + 60 }
        }
        w.settle()
        let list = try XCTUnwrap(w.views(ConversationList.self).first)
        let clip = list.scroll.contentView
        let host = try XCTUnwrap(w.views(NSHostingView<MessageView>.self).first { $0.rootView.row.text == "Row 4970" })
        clip.scroll(to: NSPoint(x: 0, y: host.frame.minY - 5))
        list.scroll.reflectScrolledClipView(clip)
        w.settle()
        let y = host.convert(host.bounds, to: nil).maxY
        XCTAssertFalse(list.jump.isHidden)
        list.startMeasuring()
        var longest = 0.0
        for i in 1...100 {
            let since = 1_700_000_000 + i
            try a.status(started: since)
            if i.isMultiple(of: 5) { try a.line(a.message("Live \(i)")) }
            let end = Date().addingTimeInterval(20)
            repeat {
                let start = ProcessInfo.processInfo.systemUptime
                w.settle(0.001)
                longest = max(longest, (ProcessInfo.processInfo.systemUptime - start) * 1000)
                guard Date() < end else { throw POSIXError(.ETIMEDOUT) }
            } while w.screen.work?.since != Date(timeIntervalSince1970: Double(since)) || w.screen.rows.count < 5000 + i / 5
            XCTAssertTrue(host.window === w.window)
            XCTAssertEqual(host.convert(host.bounds, to: nil).maxY, y, accuracy: 1)
        }
        longest = max(longest, list.longestPieceMS)
        print("CHAT-LIVE longest main thread piece (ms) \(longest)")
        XCTAssertLessThanOrEqual(longest, ChatTestListener.smoothMS)
        XCTAssertEqual(w.screen.rows.last?.text, "Live 100")
        XCTAssertEqual(w.screen.assistant?.unread, .count(20))
    }
}
#endif
