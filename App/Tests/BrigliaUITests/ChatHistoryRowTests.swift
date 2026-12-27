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
}
