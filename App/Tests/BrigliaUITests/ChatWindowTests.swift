import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ChatTestSupport
import XCTest
@testable import BrigliaUI

@MainActor
private final class MountedChat {
    let window: NSWindow
    let host: NSHostingView<ChatWindowView>
    var events: [ChatEvent] = []

    private let stop: Bool

    init(_ screen: ChatScreen, width: CGFloat = 1000, height: CGFloat = 680, stop: Bool = false) throws {
        self.stop = stop
        // SwiftUI builds its accessibility tree only once somebody asks for it, as VoiceOver does.
        NSApplication.shared.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
        guard let display = NSScreen.main else { throw XCTSkip("No screen") }
        let rect = NSRect(origin: display.visibleFrame.origin, size: NSSize(width: width, height: height))
        window = NSWindow(contentRect: rect, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        host = NSHostingView(rootView: ChatWindowView(screen: screen, lang: .en, previewStop: stop, send: { _ in }))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: rect.size)
        window.contentView = host
        show(screen)
        window.makeKeyAndOrderFront(nil)
        settle()
    }

    func show(_ screen: ChatScreen) {
        host.rootView = ChatWindowView(screen: screen, lang: .en, previewStop: stop) { [weak self] in self?.events.append($0) }
        settle()
    }

    /// For what the app does a little later on purpose, as the keyboard focus.
    func until(_ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(20)
        while !condition() && Date() < end { settle() }
        return condition()
    }

    func settle() {
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.04 * ChatTestListener.slow))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func find<T: NSView>(_ type: T.Type, in view: NSView? = nil) -> T? {
        let root = view ?? host
        if let result = root as? T { return result }
        for child in root.subviews {
            if let result = find(type, in: child) { return result }
        }
        return nil
    }

    /// SwiftUI's elements answer the accessibility questions without declaring
    /// the protocol, and some of them name themselves with formatted text.
    private static func ask(_ element: NSObject, _ question: String) -> Any? {
        let selector = NSSelectorFromString(question)
        return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
    }

    private static func names(of element: NSObject) -> [String] {
        ["accessibilityLabel", "accessibilityTitle"].compactMap { question in
            let value = ask(element, question)
            let text = (value as? NSAttributedString)?.string ?? value as? String
            return text?.isEmpty == false ? text : nil
        }
    }

    private func elements() -> [NSObject] {
        var found: [NSObject] = [], seen = Set<ObjectIdentifier>()
        func collect(_ element: NSObject) {
            guard seen.insert(ObjectIdentifier(element)).inserted else { return }
            found.append(element)
            for child in Self.ask(element, "accessibilityChildren") as? [NSObject] ?? [] { collect(child) }
        }
        collect(host)
        return found
    }

    func control(_ title: String) -> NSObject? { elements().first { Self.names(of: $0).contains(title) } }

    func press(_ title: String) throws {
        guard let item = control(title) else {
            XCTFail("No control \(title) among \(elements().map { "\(type(of: $0)) \(Self.names(of: $0))" })")
            throw XCTSkip("no control")
        }
        let press = NSSelectorFromString("accessibilityPerformPress")
        XCTAssertTrue(item.responds(to: press), title)
        typealias Press = @convention(c) (NSObject, Selector) -> Bool
        XCTAssertTrue(unsafeBitCast(item.method(for: press), to: Press.self)(item, press), title)
        settle()
    }

    func key(_ text: String, _ code: UInt16, flags: NSEvent.ModifierFlags = .command) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        if flags.contains(.command) {
            _ = window.performKeyEquivalent(with: event)
        } else {
            window.sendEvent(event)
        }
        settle()
    }
}

@MainActor
final class ChatWindowTests: XCTestCase {
    func testReturnShiftReturnAndExternallyOwnedDrafts() throws {
        var screen = Screenshots.chatScreen("several")
        let first = screen.selected
        let chat = try MountedChat(screen)
        defer { chat.window.close() }
        let field = try XCTUnwrap(chat.find(ChatTextView.self))
        XCTAssertTrue(chat.until { chat.window.firstResponder === field })
        XCTAssertNil(chat.control("Send"))
        let text = "  Caffè ☕️  "
        field.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(chat.events, [.input(first, .edit(text))])
        screen.draft = text
        chat.show(screen)
        XCTAssertNotNil(chat.control("Send"))
        try chat.key("\r", 36, flags: .shift)
        XCTAssertEqual(field.string, text + "\n")
        XCTAssertEqual(chat.events.last, .input(first, .edit(text + "\n")))
        screen.draft = text + "\n"
        chat.show(screen)
        try chat.key("\r", 36, flags: [])
        XCTAssertEqual(chat.events.last, .input(first, .send(screen.draft, [])))
        XCTAssertEqual(field.string, screen.draft)

        let other = ChatScreen.ID(target: screen.assistants[1].id, epoch: 17)
        try chat.key("2", 19)
        XCTAssertEqual(chat.events.last, .select(other.target))
        let original = screen
        screen.selected = other
        screen.draft = "別の下書き"
        chat.show(screen)
        let second = try XCTUnwrap(chat.find(ChatTextView.self))
        XCTAssertTrue(chat.until { chat.window.firstResponder === second })
        XCTAssertEqual(second.string, screen.draft)
        second.insertText("！", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(chat.events.last, .input(other, .edit(screen.draft + "！")))
        try chat.key("1", 18)
        chat.show(original)
        XCTAssertEqual(chat.find(ChatTextView.self)?.string, original.draft)
        XCTAssertEqual(chat.events.last, .select(first.target), "Displaying a draft must not publish another edit")
    }

    func testMarkedAccentsAndJapaneseNeverSendOnConversion() throws {
        let screen = Screenshots.chatScreen("one")
        let chat = try MountedChat(screen)
        defer { chat.window.close() }
        let text = try XCTUnwrap(chat.find(ChatTextView.self))
        for (marked, committed) in [("e\u{300}", "è"), ("にほんご", "日本語")] {
            text.setMarkedText(marked, selectedRange: NSRange(location: (marked as NSString).length, length: 0),
                               replacementRange: NSRange(location: 0, length: (text.string as NSString).length))
            chat.settle()
            XCTAssertTrue(text.hasMarkedText())
            XCTAssertNil(chat.control("Send"))
            try chat.key("\r", 36, flags: [])
            XCTAssertFalse(chat.events.contains { if case .input(_, .send) = $0 { return true }; return false })
            text.insertText(committed, replacementRange: NSRange(location: 0, length: (text.string as NSString).length))
            XCTAssertEqual(text.string, committed)
            XCTAssertEqual(chat.events.last, .input(screen.selected, .edit(committed)))
        }
    }

    func testFilePastePictureDropAndSendWithOnlyFiles() throws {
        var screen = Screenshots.chatScreen("several")
        let chat = try MountedChat(screen)
        defer { chat.window.close() }
        let text = try XCTUnwrap(chat.find(ChatTextView.self))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let url = URL(fileURLWithPath: #filePath)
        XCTAssertTrue(board.writeObjects([url as NSURL]))
        XCTAssertTrue(text.readSelection(from: board, type: .fileURL))
        XCTAssertEqual(chat.events, [.input(screen.selected, .attach([url]))])
        XCTAssertTrue(text.string.isEmpty)
        board.clearContents()
        let picture = try XCTUnwrap(NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?.tiffRepresentation)
        XCTAssertTrue(board.setData(picture, forType: .tiff))
        XCTAssertTrue(text.readSelection(from: board, type: .tiff))
        XCTAssertEqual(chat.events.last, .input(screen.selected, .picture(picture)))
        screen.files = [.init(id: "one", name: url.lastPathComponent)]
        chat.show(screen)
        try chat.press("Send")
        XCTAssertEqual(chat.events.last, .input(screen.selected, .send("", screen.files)))
        try chat.press("Remove " + url.lastPathComponent)
        XCTAssertEqual(chat.events.last, .input(screen.selected, .remove("one")))

        let old = screen.selected
        let urls = [url, url.deletingLastPathComponent().appendingPathComponent("ChatNoticeTests.swift")]
        let providers = urls.map { NSItemProvider(item: $0.dataRepresentation as NSData, typeIdentifier: UTType.fileURL.identifier) }
        XCTAssertTrue(ChatDrop.accept(providers, target: old, send: chat.host.rootView.send))
        screen.selected = .init(target: screen.assistants[1].id, epoch: 42)
        screen.files = []
        chat.show(screen)
        let deadline = Date().addingTimeInterval(20)
        while chat.events.last != .input(old, .attach(urls)) && Date() < deadline { chat.settle() }
        XCTAssertEqual(chat.events.last, .input(old, .attach(urls)))
        XCTAssertNil(chat.control("Send"))
    }

    func testAssistantShortcutsAndNoWayToStopInTheChat() throws {
        var screen = Screenshots.chatScreen("eight")
        let chat = try MountedChat(screen)
        defer { chat.window.close() }
        let codes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28]
        for (i, code) in codes.enumerated() {
            try chat.key(String(i + 1), code)
            XCTAssertEqual(chat.events.last, .select(screen.assistants[i].id))
        }
        screen = Screenshots.chatScreen("working")
        chat.show(screen)
        try chat.key("n", 45)
        try chat.key(",", 43)
        XCTAssertEqual(Array(chat.events.suffix(2)), [.newAssistant, .settings])
        XCTAssertNotNil(chat.control("Send"))
        XCTAssertNotNil(chat.control("Voice message"), "The microphone stays while the assistant works")
        for title in ["Stop work", "Stop", "Stop all of Work's work?"] {
            XCTAssertNil(chat.control(title), "Nothing in the chat stops the work")
        }
        try chat.key(".", 47)
        XCTAssertNil(chat.control("Stop"), "Stopping has no shortcut")
        XCTAssertEqual(chat.events.last, .settings)
    }

    func testStopNeedsItsOwnClickAndClosesWithTheWork() throws {
        var screen = Screenshots.chatScreen("stop-question")
        let cancelled = try MountedChat(screen, stop: true)
        defer { cancelled.window.close() }
        XCTAssertNotNil(cancelled.control("Stop"))
        try cancelled.key("\r", 36, flags: [])
        XCTAssertTrue(cancelled.events.isEmpty, "Return never stops the work")
        try cancelled.press("Cancel")
        XCTAssertNil(cancelled.control("Stop"))
        XCTAssertTrue(cancelled.events.isEmpty)

        let confirmed = try MountedChat(screen, stop: true)
        defer { confirmed.window.close() }
        try confirmed.press("Stop")
        XCTAssertEqual(confirmed.events, [.input(screen.selected, .stop)])
        XCTAssertEqual(confirmed.find(ChatTextView.self)?.string, screen.draft)

        let ended = try MountedChat(screen, stop: true)
        defer { ended.window.close() }
        screen.work = nil
        ended.show(screen)
        XCTAssertNil(ended.control("Stop"))
        XCTAssertTrue(ended.events.isEmpty)
    }

    func testColumnAt719And720AndSolo() throws {
        let chat = try MountedChat(Screenshots.chatScreen("several"), width: 720, height: 480)
        defer { chat.window.close() }
        let list = try XCTUnwrap(chat.find(ConversationList.self))
        XCTAssertEqual(list.bounds.width, 720 - 248, accuracy: 1)
        chat.window.setContentSize(NSSize(width: 719, height: 480))
        chat.settle()
        XCTAssertEqual(list.bounds.width, 719, accuracy: 1)
        try chat.press("Show assistants")
        XCTAssertNotNil(chat.control("Hide assistants"))
        XCTAssertEqual(list.bounds.width, 719, accuracy: 1, "The overlay does not rewrap the conversation")
        try chat.press("Hide assistants")
        chat.window.setContentSize(NSSize(width: 720, height: 480))
        chat.settle()
        XCTAssertEqual(list.bounds.width, 472, accuracy: 1)
        chat.show(Screenshots.chatScreen("one"))
        XCTAssertEqual(try XCTUnwrap(chat.find(ConversationList.self)).bounds.width, 720, accuracy: 1)
    }

    func testGrowingEditorFollowsLatestAndPreservesReader() throws {
        var screen = Screenshots.chatScreen("one")
        screen.rows = (0..<50).map { ChatRow(id: String($0), sender: .assistant, text: "Line \($0)", date: Date()) }
        let chat = try MountedChat(screen, width: 520, height: 480)
        defer { chat.window.close() }
        let list = try XCTUnwrap(chat.find(ConversationList.self))
        let clip = list.scroll.contentView
        let document = try XCTUnwrap(list.scroll.documentView)
        let editor = try XCTUnwrap(chat.find(ChatTextView.self))
        let initialHeight = clip.bounds.height
        let long = String(repeating: "A new line\n", count: 25)
        screen.draft = long
        chat.show(screen)
        XCTAssertLessThan(clip.bounds.height, initialHeight - 80)
        XCTAssertEqual(clip.bounds.maxY, document.bounds.maxY, accuracy: 1)
        XCTAssertTrue(list.jump.isHidden)
        XCTAssertGreaterThan(editor.bounds.height, try XCTUnwrap(editor.enclosingScrollView).contentSize.height)
        let hosts = document.subviews.compactMap { $0 as? NSHostingView<MessageView> }
        let last = try XCTUnwrap(hosts.first { $0.rootView.row.id == "49" })
        XCTAssertEqual(last.frame.maxY, clip.bounds.maxY, accuracy: 1)
        XCTAssertGreaterThanOrEqual(last.convert(last.bounds, to: nil).minY, editor.convert(editor.visibleRect, to: nil).maxY)

        screen.draft = ""
        chat.show(screen)
        let middle = try XCTUnwrap(hosts.first { $0.rootView.row.id == "20" })
        clip.scroll(to: NSPoint(x: 0, y: middle.frame.minY - 5))
        list.scroll.reflectScrolledClipView(clip)
        chat.settle()
        let before = middle.convert(middle.bounds, to: nil).maxY
        screen.draft = long
        chat.show(screen)
        XCTAssertTrue(middle.frame.intersects(clip.bounds))
        XCTAssertEqual(middle.convert(middle.bounds, to: nil).maxY, before, accuracy: 1)
        XCTAssertFalse(list.jump.isHidden)
    }

    func testWorkingFooterAndPrivacy() throws {
        var screen = Screenshots.chatScreen("working")
        let chat = try MountedChat(screen)
        defer { chat.window.close() }
        let footer = try XCTUnwrap(chat.find(NSHostingView<ChatWorking>.self))
        let list = try XCTUnwrap(chat.find(ConversationList.self))
        let before = footer.frame
        XCTAssertEqual(before.height, 92)
        XCTAssertEqual(before.maxY, list.scroll.contentView.bounds.maxY, accuracy: 1)
        XCTAssertEqual(footer.rootView.label, "Working for 1 min 20 s")
        screen.work?.since = nil
        chat.show(screen)
        XCTAssertEqual(footer.rootView.label, "Working")
        XCTAssertEqual(footer.frame, before)
        chat.show(Screenshots.chatScreen("privacy"))
        XCTAssertNil(chat.find(ConversationList.self))
        XCTAssertNil(chat.find(ChatTextView.self))
        try chat.press("Show conversation")
        XCTAssertEqual(chat.events.last, .input(Screenshots.chatScreen("privacy").selected, .show))
    }

    func testReplacementsAndNoticeActionsWithColumnHidden() throws {
        var screen = Screenshots.chatScreen("off")
        let chat = try MountedChat(screen, width: 520, height: 480)
        defer { chat.window.close() }
        XCTAssertNotNil(chat.find(ConversationList.self))
        XCTAssertNil(chat.find(ChatTextView.self))
        try chat.press("Turn on Briglia")
        XCTAssertEqual(chat.events.last, .perform(.start))
        screen.rows = []
        chat.show(screen)
        XCTAssertNil(chat.find(ConversationList.self))
        XCTAssertNotNil(chat.control("Turn on Briglia"))

        screen = Screenshots.chatScreen("failed")
        chat.show(screen)
        try chat.press("Try again")
        XCTAssertEqual(chat.events.last, .retry(screen.selected.target))
        screen = Screenshots.chatScreen("unavailable")
        chat.show(screen)
        try chat.press("Try again")
        XCTAssertEqual(chat.events.last, .input(screen.selected, .reconnect))
        chat.show(Screenshots.chatScreen("old-cli"))
        try chat.press("Update")
        XCTAssertEqual(chat.events.last, .perform(.update(.check)))

        chat.show(Screenshots.chatScreen("notice"))
        try chat.press("Give access")
        XCTAssertEqual(chat.events.last, .perform(.giveAccess))
        screen = Screenshots.chatScreen("update")
        chat.show(screen)
        let button = try XCTUnwrap(screen.notice.update?.button)
        let line = try XCTUnwrap(screen.notice.update?.line)
        XCTAssertFalse(button.disabled)
        try chat.press(line)
        XCTAssertEqual(chat.events.last, .perform(.update(button.command)))
    }

    func testWindowQuestionBlocksKeyboardAndPreservesAnswer() throws {
        var screen = Screenshots.chatScreen("several")
        let input = try XCTUnwrap(Screenshots.all.first { $0.name == "main-03b-busy-ask-before-off" }?.input)
        let face = WindowModel.face(input, lang: .en)
        let question = Questions.busy(L(.en, name: face.name), instance: "shown-instance")
        screen.notice = ChatNotice(face, question: question)
        let chat = try MountedChat(screen)
        defer { chat.window.close() }
        try chat.key("2", 19)
        try chat.key("n", 45)
        XCTAssertTrue(chat.events.isEmpty)
        try chat.press(question.confirm)
        XCTAssertEqual(chat.events, [.answer(.stop(instance: "shown-instance", confirmed: true))])
    }

    func testANoticeTakesOnlyTheHeightItNeeds() throws {
        let chat = try MountedChat(Screenshots.chatScreen("several"))
        defer { chat.window.close() }
        let full = try XCTUnwrap(chat.find(ConversationList.self)).bounds.height
        for state in ["notice", "update"] {
            chat.show(Screenshots.chatScreen(state))
            let height = try XCTUnwrap(chat.find(ConversationList.self)).bounds.height
            XCTAssertLessThan(height, full - 30, state)
            XCTAssertGreaterThan(height, full - 80, "A gap under the \(state)")
        }
    }

    func testTheConversationLeavesTheHeaderAndTheColumnVisible() throws {
        // "new" has no message list, so nothing can cover the column and the header there.
        let shots = Dictionary(uniqueKeysWithValues: Screenshots.all.map { ($0.name, $0) })
        func picture(_ name: String) throws -> NSBitmapImageRep {
            let shot = try XCTUnwrap(shots[name])
            return try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(Screenshots.render(shot.view(.en), size: shot.size, dark: false))))
        }
        let expected = try picture("chat-new"), seen = try picture("chat-several")
        let scale = expected.pixelsWide / Int(expected.size.width)
        let margin = (Int(expected.size.width) - Int(ChatWindowView.standard.width)) / 2
        for point in [(120, 500), (240, 600)] {
            let x = (margin + point.0) * scale, y = (margin + point.1) * scale
            XCTAssertEqual(seen.colorAt(x: x, y: y), expected.colorAt(x: x, y: y), "The column at \(point)")
        }
        // The header's name and the AI on the right are dark on a light ground.
        let dark = (260..<990).contains { x in
            (10..<44).contains { y in (seen.colorAt(x: (margin + x) * scale, y: (margin + y) * scale)?.brightnessComponent ?? 1) < 0.35 }
        }
        XCTAssertTrue(dark, "The header is covered")
    }

    func testPicturesInBothLanguagesAndAppearances() throws {
        _ = NSApplication.shared
        let shots = Screenshots.all.filter { $0.name.hasPrefix("chat-") }
        let names = ["several", "one", "working", "new", "off", "failed", "privacy", "old-cli", "unavailable",
                     "notice", "update", "files", "long-names", "eight", "offer", "offer-small", "small", "largest-text", "stop-question",
                     "slow-start", "slow-start-access"]
        XCTAssertEqual(shots.map(\.name).sorted(), names.map { "chat-" + $0 }.sorted())
        for shot in shots {
            for lang in Lang.allCases {
                for dark in [false, true] {
                    try autoreleasepool {
                        let data = try XCTUnwrap(Screenshots.render(shot.view(lang), size: shot.size, dark: dark), shot.name)
                        if let path = ProcessInfo.processInfo.environment["BRIGLIA_SHOTS"], !path.isEmpty {
                            let folder = URL(fileURLWithPath: path).appendingPathComponent(lang.rawValue).appendingPathComponent(dark ? "dark" : "light")
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            try data.write(to: folder.appendingPathComponent(shot.name + ".png"))
                        }
                        let image = try XCTUnwrap(NSBitmapImageRep(data: data))
                        XCTAssertGreaterThanOrEqual(image.pixelsWide, Int(shot.size.width))
                        XCTAssertGreaterThanOrEqual(image.pixelsHigh, Int(shot.size.height))
                    }
                }
            }
        }
    }
}
