import AppKit
import XCTest
@testable import BrigliaUI
@testable import HostKit

@MainActor
final class ChatHistoryRowTests: XCTestCase {
    func testRowsKeepDatesFilesQueueAndHistory() throws {
        let target = AssistantTarget(installationID: "test", profileID: "default", generation: "one")
        var state = ChatState(target: target)
        state.link = .connected
        state.epochs = try JSONDecoder().decode(ChatState.Epochs.self, from: Data(#"{"first":1,"last":3}"#.utf8))
        let start = Date(timeIntervalSince1970: 10), end = Date(timeIntervalSince1970: 20)
        let file = ChatState.File("letter.pdf", directory: "/documents")
        state.rows = [
            .gap(id: "g", start: start, end: end),
            .message(.init(id: "m", role: .user, text: "Hello", date: end, queued: true, voice: true, files: [file]))
        ]
        state.history = .loading
        let rows = ChatRow.rows(from: state)
        XCTAssertEqual(rows.map(\.history), [.loading, .gap(start: start, end: end), nil])
        XCTAssertEqual(ChatDays.starts(in: rows[...]), ["m"])
        let message = try XCTUnwrap(rows.last)
        XCTAssertEqual(message.id, "m")
        XCTAssertTrue(message.queued && message.voice && message.sender == .user)
        XCTAssertEqual(message.text, "Hello")
        XCTAssertEqual(message.files.first?.url?.path, "/documents/letter.pdf")
        state.rows.append(.message(.init(id: "empty", role: .assistant, text: " \n", date: end, queued: false, voice: false, files: [])))
        XCTAssertEqual(ChatRow.rows(from: state).last?.id, "m", "An empty message has no row")
        state.history = .failed
        XCTAssertEqual(ChatRow.rows(from: state).first?.history, .failed)
        state.privacy = true
        XCTAssertTrue(ChatRow.rows(from: state).isEmpty)
    }

    func testPageReplacesLoadingLabelWithoutJumpingToLatest() {
        let rows = (0..<800).map { ChatRow(id: String($0), sender: .assistant, text: "Hello", date: .now) }
        let loading = ChatRow(id: "history", sender: .assistant, text: "", date: .distantPast, history: .loading)
        var window = ConversationWindow([loading] + Array(rows.dropFirst(60)))
        while window.canShowOlder { window.showOlder() }
        XCTAssertEqual(window.shown.first?.history, .loading)
        window.replace(rows, following: false)
        XCTAssertEqual(window.shown.first?.id, "60")
        window.showOlder()
        XCTAssertEqual(window.shown.first?.id, "0")
    }

    func testHistoryPictures() throws {
        _ = NSApplication.shared
        let shots = Screenshots.all.filter { $0.name.hasPrefix("history-") }
        XCTAssertEqual(Set(shots.map(\.name)), ["history-loading", "history-failed", "history-gap"])
        for lang in Lang.allCases {
            for dark in [false, true] {
                var rendered = Set<Data>()
                for shot in shots {
                    let data = try XCTUnwrap(Screenshots.render(shot.view(lang), size: shot.size, dark: dark))
                    XCTAssertTrue(rendered.insert(data).inserted, "History states look identical")
                    if let root = ProcessInfo.processInfo.environment["BRIGLIA_SHOTS"], !root.isEmpty {
                        let folder = URL(fileURLWithPath: root).appendingPathComponent(lang.rawValue)
                            .appendingPathComponent(dark ? "dark" : "light")
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        try data.write(to: folder.appendingPathComponent(shot.name + ".png"))
                    }
                }
            }
        }
    }

    private func notice(_ left: String) -> String {
        "\n\n[MESSAGE TRUNCATED — \(left) more characters. Send /continue to receive the next part.]"
    }

    private func pages(_ texts: [(ChatState.Message.Role, String)], at once: Int) throws -> ChatPage {
        var state = ChatState(target: AssistantTarget(installationID: "test", profileID: "default", generation: "one"))
        state.link = .connected
        state.epochs = try JSONDecoder().decode(ChatState.Epochs.self, from: Data(#"{"first":1,"last":1}"#.utf8))
        var page: ChatPage?
        for (i, item) in texts.enumerated() {
            state.rows.append(.message(.init(id: String(i), role: item.0, text: item.1, date: Date(timeIntervalSince1970: Double(i)),
                                             queued: false, voice: false, files: [])))
            if (i + 1) % once == 0 || i == texts.count - 1 { page = ChatPage(state, previous: page) }
        }
        return try XCTUnwrap(page)
    }

    func testPartsOfACutAnswerAreOneMessage() throws {
        let first = String(repeating: "è 12345 ", count: 480) + "th"
        let texts: [(ChatState.Message.Role, String)] = [
            (.user, "Why?"), (.assistant, first + notice("5150")), (.assistant, CutAnswer.continued + "ree\n\nfour" + notice("1300")),
            (.assistant, CutAnswer.continued + " five"), (.user, "And?"), (.assistant, "Next" + notice("70"))]
        // One by one as they arrive, in batches, and all at once.
        for size in 1...6 {
            let cut = try pages(Array(texts.prefix(2)), at: size)
            XCTAssertEqual(cut.rows.last?.text, first, "to the last character before the notice")
            XCTAssertEqual(cut.rows.last?.left, 5150)
            XCTAssertEqual(cut.open, 1)
            let more = try pages(Array(texts.prefix(3)), at: size)
            XCTAssertEqual(more.rows.map(\.id), ["0", "1"])
            XCTAssertEqual(more.rows[1].text, first + "ree\n\nfour")
            XCTAssertEqual(more.rows[1].left, 1300)
            XCTAssertEqual(more.index["2"], 1)
            XCTAssertEqual(more.unread(after: "1"), .none, "a part that was asked for is not news")
            XCTAssertTrue(more.parts.contains(texts[2].1))
            let whole = try pages(Array(texts.prefix(5)), at: size)
            XCTAssertEqual(whole.rows.map(\.text), ["Why?", first + "ree\n\nfour five", "And?"])
            XCTAssertNil(whole.rows[1].left)
            XCTAssertFalse(whole.rows[1].cut)
            XCTAssertNil(whole.open)
            let next = try pages(texts, at: size)
            XCTAssertEqual(next.rows.map(\.left), [nil, nil, nil, 70])
            XCTAssertEqual(next.unread(after: "2"), .count(1))
        }
        let over = try pages([texts[1], (.user, "Enough"), (.assistant, "Two")], at: 1)
        XCTAssertNil(over.rows[0].left, "the next answer takes the button away")
        XCTAssertTrue(over.rows[0].cut)
        let alone = try pages([(.assistant, CutAnswer.continued + "the end")], at: 1)
        XCTAssertEqual(alone.rows[0].text, "…the end")
        for text in ["Short", "x" + notice("12") + " and on", "x" + notice("0"), "x" + notice("1 000"), "x" + notice("")] {
            let page = try pages([(.assistant, text)], at: 1)
            XCTAssertEqual(page.rows[0].text, text)
            XCTAssertNil(page.rows[0].left)
        }
        XCTAssertEqual(try pages([(.user, "x" + notice("12"))], at: 1).rows[0].text, "x" + notice("12"))
    }

    func testMorePictures() throws {
        _ = NSApplication.shared
        let shots = Screenshots.all.filter { $0.name.hasPrefix("more-") }
        XCTAssertEqual(Set(shots.map(\.name)), ["more-cut", "more-next", "more-working"])
        for lang in Lang.allCases {
            for dark in [false, true] {
                var rendered = Set<Data>()
                for shot in shots {
                    let data = try XCTUnwrap(Screenshots.render(shot.view(lang), size: shot.size, dark: dark))
                    XCTAssertTrue(rendered.insert(data).inserted, "States of a cut answer look identical")
                    if let root = ProcessInfo.processInfo.environment["BRIGLIA_SHOTS"], !root.isEmpty {
                        let folder = URL(fileURLWithPath: root).appendingPathComponent(lang.rawValue)
                            .appendingPathComponent(dark ? "dark" : "light")
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        try data.write(to: folder.appendingPathComponent(shot.name + ".png"))
                    }
                }
            }
        }
    }
}
