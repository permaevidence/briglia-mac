import Foundation
import XCTest
@testable import BrigliaUI

final class ConversationWindowTests: XCTestCase {
    private func messages(_ range: Range<Int>) -> [ChatRow] {
        range.map {
            ChatRow(id: String($0), sender: .assistant, text: "Reply \($0)",
                    date: Date(timeIntervalSince1970: TimeInterval($0)))
        }
    }

    func testFiveThousandInOrderBothWays() {
        let all = messages(0..<5000)
        var window = ConversationWindow(all)
        XCTAssertEqual(window.shown, all.suffix(60))

        var ascending = Array(window.shown)
        var start = 4940
        while start > 0 {
            let previous = start
            start = max(0, start - 60)
            window.showOlder()
            XCTAssertEqual(window.shown, all[start..<min(start + 400, 5000)])
            ascending.insert(contentsOf: window.shown.prefix(previous - start), at: 0)
        }
        XCTAssertEqual(ascending, all)
        XCTAssertFalse(window.canShowOlder)
        XCTAssertFalse(window.needsHistory)

        var returning = Array(window.shown)
        var end = 400
        while end < all.count {
            let previous = end
            end = min(end + 60, all.count)
            window.showNewer()
            XCTAssertEqual(window.shown, all[(end - 400)..<end])
            returning.append(contentsOf: window.shown.suffix(end - previous))
        }
        XCTAssertEqual(returning, all)
        XCTAssertFalse(window.canShowNewer)
    }

    func testMessagesWhileReadingAndJumpToLatest() {
        var window = ConversationWindow(messages(0..<5000))
        for _ in 0..<50 { window.showOlder() }
        let reading = window.shown
        window.receive(messages(5000..<5500), following: false)
        XCTAssertEqual(window.shown, reading)
        window.showNewer()
        XCTAssertEqual(window.shown, messages(2000..<2400)[...])
        window.jumpToLatest()
        XCTAssertEqual(window.shown, messages(5440..<5500)[...])
        window.receive(messages(5500..<5501), following: true)
        XCTAssertEqual(window.shown, messages(5440..<5501)[...])
        window.receive(messages(5501..<6000), following: true)
        XCTAssertEqual(window.shown, messages(5600..<6000)[...])
    }

    func testEditsAndDuplicatesKeepTheirOriginalPlace() {
        let all = messages(0..<5000)
        var window = ConversationWindow(all + [all[4970]])
        var first = all[0]
        first.text = "Edit while off screen"
        var last = all[4999]
        last.text = "Edit on screen"
        window.receive([first, last, last], following: true)
        XCTAssertEqual(window.shown.count, 60)
        XCTAssertEqual(window.shown.last, last)
        XCTAssertEqual(window.shown.map(\.id), all.suffix(60).map(\.id))
        for _ in 0..<83 { window.showOlder() }
        XCTAssertEqual(window.shown.first, first)
        XCTAssertEqual(window.shown.map(\.id), all.prefix(400).map(\.id))
    }

    func testHistoryAfterMemoryAndAcrossEmptyOrOverlappingPages() {
        let all = messages(0..<200)
        var window = ConversationWindow(Array(all[80...]), hasOlder: true)
        XCTAssertFalse(window.needsHistory)
        window.showOlder()
        XCTAssertEqual(window.shown, all[80...])
        XCTAssertTrue(window.needsHistory)
        window.prepend([], hasOlder: true)
        XCTAssertTrue(window.needsHistory)
        var stale = all[80]
        stale.text = "Replaced"
        window.prepend(Array(all[25..<80]) + [all[79], stale], hasOlder: true)
        XCTAssertEqual(window.shown, all[80...])
        XCTAssertFalse(window.needsHistory)
        window.showOlder()
        XCTAssertEqual(window.shown, all[25...])
        XCTAssertTrue(window.needsHistory)
        window.prepend(Array(all[..<25]), hasOlder: false)
        window.jumpToLatest()
        XCTAssertEqual(window.shown, all.suffix(60))
        for _ in 0..<3 { window.showOlder() }
        XCTAssertEqual(window.shown, all[...])
        XCTAssertFalse(window.needsHistory)
    }

    func testEmptyOpeningCanStartInHistory() {
        var window = ConversationWindow([], hasOlder: true)
        XCTAssertTrue(window.needsHistory)
        let page = messages(0..<60)
        window.prepend(page, hasOlder: false)
        window.showOlder()
        XCTAssertEqual(window.shown, page[...])
        XCTAssertFalse(window.needsHistory)
        XCTAssertFalse(window.canShowNewer)
    }
}
