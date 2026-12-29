import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import BrigliaUI
@testable import HostKit
import ChatTestSupport

private enum TrialMessages {
    static func make(_ range: Range<Int>) -> [ChatRow] {
        var seed: UInt64 = 0xD12A7
        let start = Date(timeIntervalSince1970: 1_767_225_600)
        let long = String(repeating: "Il treno attraversa la valle e raggiunge il lago. The next stop is Como. ", count: 100)
        let shapes: [CGSize?] = [CGSize(width: 720, height: 1280), CGSize(width: 1920, height: 600),
                                 CGSize(width: 800, height: 800), nil]
        return range.map { i in
            seed = seed &* 6364136223846793005 &+ 1
            let sample = Int((seed >> 32) % 40)
            let date = start.addingTimeInterval(Double(i * 480))
            var row = ChatRow(id: String(i), sender: .assistant, text: "Ho trovato le due coincidenze.", date: date)
            switch sample {
            case 0:
                row.text = long
            case 1...4:
                row.text = "## Itinerario\n- Milano **Centrale**\n- Como San Giovanni\n- A piedi fino al lago"
            case 5...7:
                row.text = "Try this.\n\n```swift\nlet stops = [\"Milano\", \"Como\"]\nfor stop in stops {\n    print(stop)\n}\n```"
            case 8...10:
                row.text = "```\n| Partenza | Arrivo |\n|----------|--------|\n| 09:20    | 10:10  |\n| 11:15    | 12:00  |\n```"
            case 11...14:
                row.text = "The view from the ferry."
                row.files = [.init(name: "Lago.jpg", kind: .picture(pixels: shapes[sample - 11]))]
            case 15...18:
                row.text = "1. Take the train to Como.\n2. Walk to the ferry.\n3. Keep the **return ticket**."
                row.files = [.init(name: "Orari.pdf")]
            case 19...30:
                row = ChatRow(id: String(i), sender: .user, text: "A che ora parte il prossimo treno?", date: date,
                              voice: sample == 20)
            default:
                break
            }
            return row
        }
    }
}

@MainActor
final class ConversationListTests: XCTestCase {
    private typealias Host = NSHostingView<MessageView>
    private enum TrialError: Error { case wrongPage, memoryUnavailable }

    private func mount(_ rows: [ChatRow], dark: Bool = false, l: L = L(.en),
                       requestOlder: (() -> Void)? = nil, measure: Bool = false) throws -> (NSWindow, ConversationList) {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { throw XCTSkip("No screen") }
        let rect = NSRect(x: screen.visibleFrame.minX, y: screen.visibleFrame.minY, width: 750, height: 540)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        let start = ProcessInfo.processInfo.systemUptime
        let list = ConversationList(frame: NSRect(origin: .zero, size: rect.size), rows: rows, l: l,
                                    hasOlder: requestOlder != nil, requestOlder: requestOlder)
        window.contentView = list
        window.orderFront(nil)
        list.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        if measure { print("CHAT-LIST open-60-ms \((ProcessInfo.processInfo.systemUptime - start) * 1000)") }
        settle(list)
        return (window, list)
    }

    private func settle(_ list: ConversationList) {
        RunLoop.current.run(until: Date().addingTimeInterval(ChatTestListener.pause(0.02)))
        list.layoutSubtreeIfNeeded()
        list.window?.displayIfNeeded()
    }

    private func hosts(_ list: ConversationList) -> [Host] {
        let views = list.scroll.documentView?.subviews ?? []
        return views.compactMap { $0 as? Host }.sorted { $0.frame.minY < $1.frame.minY }
    }

    private func waitForRows(_ count: Int, in list: ConversationList) {
        let deadline = Date().addingTimeInterval(20)
        while hosts(list).count < count && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))
        }
        XCTAssertGreaterThanOrEqual(hosts(list).count, count)
    }

    private func screenRect(_ view: NSView) throws -> NSRect {
        let window = try XCTUnwrap(view.window)
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    private func scroll(_ list: ConversationList, to y: CGFloat) {
        let clip = list.scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: y))
        list.scroll.reflectScrolledClipView(clip)
    }

    private struct Sample {
        let id: String
        let top: CGFloat
    }

    private func sample(_ list: ConversationList, host: Host) throws -> Sample {
        let rect = try screenRect(host)
        XCTAssertTrue(rect.intersects(try screenRect(list.scroll.contentView)))
        return Sample(id: host.rootView.row.id, top: rect.maxY)
    }

    private func assertStationary(_ before: Sample, in list: ConversationList,
                                  file: StaticString = #filePath, line: UInt = #line) throws {
        let host = try XCTUnwrap(hosts(list).first { $0.rootView.row.id == before.id }, file: file, line: line)
        let after = try sample(list, host: host)
        XCTAssertEqual(before.top, after.top, accuracy: 1, "Message \(before.id)", file: file, line: line)
    }

    func testMoreOfAnAnswerGrowsBelowTheReader() throws {
        let text = String(repeating: "A sentence that fills the line. ", count: 60)
        var state = ChatState(target: AssistantTarget(installationID: "test", profileID: "default", generation: "one"))
        state.link = .connected
        state.epochs = try JSONDecoder().decode(ChatState.Epochs.self, from: Data(#"{"first":1,"last":1}"#.utf8))
        func add(_ id: String, _ text: String) {
            state.rows.append(.message(.init(id: id, role: .assistant, text: text, date: .now, queued: false, voice: false, files: [])))
        }
        func notice(_ left: Int) -> String {
            "\n\n[MESSAGE TRUNCATED — \(left) more characters. Send /continue to receive the next part.]"
        }
        for i in 0..<79 { add(String(i), "Message \(i)") }
        add("79", text + notice(5000))
        let first = ChatPage(state, previous: nil)
        let (window, list) = try mount([])
        defer { window.close() }
        list.display(first.rows, scale: 1, working: nil, publication: first)
        settle(list)
        try assertBottom(list, id: "79")
        let host = try XCTUnwrap(hosts(list).last)
        let before = try sample(list, host: host)
        let height = host.frame.height

        // The assistant starts to work: only the colours change.
        list.more = .busy
        settle(list)
        XCTAssertEqual(try XCTUnwrap(hosts(list).last).fittingSize.height, height, accuracy: 1)
        list.more = .ready

        add("80", CutAnswer.continued + text + notice(3000))
        let second = ChatPage(state, previous: first)
        list.display(second.rows, scale: 1, working: nil, publication: second)
        settle(list)
        try assertStationary(before, in: list)
        XCTAssertGreaterThan(try XCTUnwrap(hosts(list).last).frame.height, height + 100)
        XCTAssertFalse(list.jump.isHidden)

        // At the end again, the next answer is followed as always.
        list.jump.performClick(nil)
        settle(list)
        // Taller than the window now: only its end can be at the bottom.
        let clip = try screenRect(list.scroll.contentView)
        XCTAssertEqual(try screenRect(XCTUnwrap(hosts(list).last)).minY, clip.minY, accuracy: 1)
        XCTAssertTrue(list.jump.isHidden)
        add("81", "The next answer")
        let third = ChatPage(state, previous: second)
        list.display(third.rows, scale: 1, working: nil, publication: third)
        settle(list)
        try assertBottom(list, id: "81")
    }

    private func assertBottom(_ list: ConversationList, id: String) throws {
        let last = try XCTUnwrap(hosts(list).last)
        let clip = try screenRect(list.scroll.contentView)
        let rect = try screenRect(last)
        XCTAssertEqual(last.rootView.row.id, id)
        XCTAssertGreaterThan(rect.height, 0)
        XCTAssertLessThanOrEqual(rect.maxY, clip.maxY + 1)
        XCTAssertEqual(rect.minY, clip.minY, accuracy: 1)
        XCTAssertTrue(list.jump.isHidden)
    }

    /// Move the real clip view into the paging zone. The list reads the
    /// offset on the next turn, so both samples include the user's scroll.
    private func page(_ list: ConversationList, up: Bool, expected: Range<Int>, measure: Bool = false) throws {
        let clip = list.scroll.contentView
        let document = try XCTUnwrap(list.scroll.documentView)
        let y = up ? 80 : document.frame.height - clip.bounds.height - 80
        scroll(list, to: y)
        let visible = try XCTUnwrap(hosts(list).first { $0.frame.maxY > clip.bounds.minY + 80 })
        let before = try sample(list, host: visible)
        let start = ProcessInfo.processInfo.systemUptime
        let first = String(expected.lowerBound)
        let last = String(expected.upperBound - 1)
        let deadline = Date().addingTimeInterval(20)
        repeat {
            RunLoop.current.run(until: Date().addingTimeInterval(0.002))
            let current = hosts(list)
            if current.first?.rootView.row.id == first && current.last?.rootView.row.id == last { break }
        } while Date() < deadline
        list.layoutSubtreeIfNeeded()
        list.window?.displayIfNeeded()
        if measure { print("CHAT-LIST add-60-ms \((ProcessInfo.processInfo.systemUptime - start) * 1000)") }
        try assertStationary(before, in: list)
        settle(list)
        try assertStationary(before, in: list)
        let ids = hosts(list).map { $0.rootView.row.id }
        guard ids == expected.map({ String($0) }) else {
            XCTFail("Expected \(expected), got \(ids.count) messages from \(ids.first ?? "?") to \(ids.last ?? "?")")
            throw TrialError.wrongPage
        }
    }

    func testHundredPagesEachWay() throws {
        let (window, list) = try mount(TrialMessages.make(0..<5000), measure: true)
        defer { window.close() }
        XCTAssertEqual(hosts(list).count, 60)
        for step in 1...83 {
            let lower = max(0, 4940 - 60 * step)
            try autoreleasepool {
                try page(list, up: true, expected: lower..<min(5000, lower + 400), measure: step == 1)
            }
        }
        scroll(list, to: 0)
        settle(list)
        let first = try XCTUnwrap(hosts(list).first)
        XCTAssertEqual(first.rootView.row.id, "0")
        _ = try sample(list, host: first)
        for step in 1...77 {
            let upper = min(5000, 400 + step * 60)
            try autoreleasepool { try page(list, up: false, expected: (upper - 400)..<upper) }
        }
        let document = try XCTUnwrap(list.scroll.documentView)
        scroll(list, to: document.frame.height - list.scroll.contentView.bounds.height)
        settle(list)
        XCTAssertTrue(list.jump.isHidden)
        let last = try XCTUnwrap(hosts(list).last)
        _ = try sample(list, host: last)
        print("CHAT-LIST round-trip-resident-bytes \(try residentBytes())")

        // The first six pages grew the initial window. Six pages of live
        // arrivals on this second visit make 100 actual changes each way.
        for step in 1...17 {
            let lower = 4600 - step * 60
            try autoreleasepool { try page(list, up: true, expected: lower..<(lower + 400)) }
        }
        let clip = list.scroll.contentView
        let host = try XCTUnwrap(hosts(list).first { $0.frame.maxY > clip.bounds.minY + 80 })
        let reading = try sample(list, host: host)
        list.receive(TrialMessages.make(5000..<5001))
        settle(list)
        try assertStationary(reading, in: list)
        XCTAssertFalse(list.jump.isHidden)
        list.receive(TrialMessages.make(5001..<5360))
        settle(list)
        try assertStationary(reading, in: list)
        for step in 1...23 {
            let upper = 3980 + step * 60
            try autoreleasepool { try page(list, up: false, expected: (upper - 400)..<upper) }
        }
        print("CHAT-LIST longest-piece-ms \(list.longestPieceMS)")
    }

    /// Precise wheel events without gesture phases. Once a trackpad gesture begins, AppKit takes the events that follow
    /// from the window server and ignores the ones a test sends. A trackpad's glide has to be tried by hand.
    func testPreciseScrollEventsAcrossPagesBothWays() throws {
        let date = Date()
        let rows = (0..<1500).map { ChatRow(id: String($0), sender: .assistant, text: "Reply \($0)", date: date) }
        let (window, list) = try mount(rows)
        defer { window.close() }

        // Moving by whole rows keeps the same screen point inside a message,
        // never in the gap between messages, even after a two-row delta.
        var anchor = try XCTUnwrap(hosts(list).dropLast(4).last)
        let rect = try screenRect(anchor)
        let point = NSPoint(x: rect.midX, y: rect.midY)
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let pitch = rect.height + 20
        var expected = rows.count - 5

        func send(_ steps: Int) throws {
            let delta = CGFloat(steps) * pitch
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                              wheel1: Int32(delta), wheel2: 0, wheel3: 0))
            wheel.location = CGPoint(x: point.x, y: screen.frame.maxY - point.y)
            wheel.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            wheel.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(delta))
            let event = try XCTUnwrap(NSEvent(cgEvent: wheel))
            XCTAssertTrue(event.hasPreciseScrollingDeltas)
            XCTAssertEqual(event.scrollingDeltaY, delta)
            XCTAssertEqual(event.phase, [])

            let before = try sample(list, host: anchor)
            list.scroll.scrollWheel(with: event)
            // Keep sending events on a cadence independent of page completion.
            RunLoop.current.run(until: Date().addingTimeInterval(0.012))
            list.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let after = try sample(list, host: anchor)
            XCTAssertEqual(before.top - after.top, delta, accuracy: 1, "Message \(before.id), \(event)")

            let clip = list.scroll.contentView.bounds
            let visible = hosts(list).filter { !$0.isHidden && $0.frame.intersects(clip) }
            let first = try XCTUnwrap(visible.first)
            let last = try XCTUnwrap(visible.last)
            XCTAssertLessThanOrEqual(first.frame.minY - clip.minY, 20)
            XCTAssertLessThanOrEqual(clip.maxY - last.frame.maxY, 20)
            for (a, b) in zip(visible, visible.dropFirst()) {
                XCTAssertEqual(b.frame.minY - a.frame.maxY, 20, accuracy: 1)
            }
            expected -= steps
            anchor = try XCTUnwrap(visible.first { try screenRect($0).contains(point) })
            guard anchor.rootView.row.id == String(expected) else {
                XCTFail("Expected \(expected) at \(point), got \(anchor.rootView.row.id) after \(event)")
                throw TrialError.wrongPage
            }
            XCTAssertEqual(try screenRect(anchor).maxY, rect.maxY, accuracy: 1)
        }

        // Each flick travels 60 rows. Go far enough to evict more than
        // ten pages from the 400-row window before reversing direction.
        for direction in [1, -1] {
            for _ in 0..<18 {
                try autoreleasepool {
                    for _ in 0..<2 { try send(direction) }
                    for _ in 0..<25 { try send(2 * direction) }
                    for _ in 0..<8 { try send(direction) }
                }
            }
            if direction == 1 {
                let newest = try XCTUnwrap(hosts(list).last)
                XCTAssertLessThanOrEqual(try XCTUnwrap(Int(newest.rootView.row.id)), rows.count - 1 - 600)
            }
        }
        try assertBottom(list, id: "1499")
    }

    private func residentBytes() throws -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { throw TrialError.memoryUnavailable }
        return info.resident_size
    }

    func testOpeningAndArrivalsFollowOnlyAtBottom() throws {
        var rows = TrialMessages.make(0..<120)
        let now = try XCTUnwrap(rows.last?.date)
        rows[119].text = "See you on the train."
        rows[119].files = []
        let (window, list) = try mount(rows)
        defer { window.close() }
        try assertBottom(list, id: "119")
        list.receive([ChatRow(id: "120", sender: .user, text: "Grazie!", date: now)])
        settle(list)
        try assertBottom(list, id: "120")

        let host = try XCTUnwrap(hosts(list).first { $0.rootView.row.id == "90" })
        scroll(list, to: host.frame.minY - 40)
        settle(list)
        let before = try sample(list, host: host)
        list.receive([ChatRow(id: "121", sender: .assistant, text: "A presto!", date: now)])
        settle(list)
        try assertStationary(before, in: list)
        XCTAssertFalse(list.jump.isHidden)
        XCTAssertTrue(list.jump.isEnabled)
        XCTAssertTrue(list.bounds.contains(list.jump.frame))
        XCTAssertEqual(list.jump.accessibilityLabel(), "Jump to latest")
        XCTAssertEqual(list.jump.toolTip, "Jump to latest")
        XCTAssertEqual(list.jump.title, "", "the words are drawn over the arrow")
        XCTAssertEqual(list.jump.imagePosition, .imageOnly)
        list.jump.performClick(nil)
        settle(list)
        try assertBottom(list, id: "121")
    }

    func testResizeArrivalAndJumpWhilePaging() throws {
        let date = Date()
        let rows = (0..<180).map { ChatRow(id: String($0), sender: .assistant, text: "Reply \($0)", date: date) }
        let (window, list) = try mount(rows)
        defer { window.close() }
        scroll(list, to: 0)
        let before = try sample(list, host: XCTUnwrap(hosts(list).first))
        waitForRows(61, in: list)
        try assertStationary(before, in: list)
        window.setContentSize(NSSize(width: 520, height: 540))
        list.layoutSubtreeIfNeeded()
        list.receive([ChatRow(id: "180", sender: .user, text: "Thanks!", date: date)])
        let partial = hosts(list).count
        waitForRows(partial + 1, in: list)
        XCTAssertLessThan(hosts(list).count, 120)
        XCTAssertTrue(hosts(list).allSatisfy { $0.frame.width < 520 })
        try assertStationary(before, in: list)
        XCTAssertFalse(list.jump.isHidden)

        list.jump.performClick(nil)
        settle(list)
        try assertBottom(list, id: "180")
        XCTAssertEqual(hosts(list).map { $0.rootView.row.id }, (121...180).map { String($0) })
    }

    func testHistoryAndLiveEditPreserveReadingPosition() throws {
        var pending = false
        let (window, list) = try mount(TrialMessages.make(60..<120), requestOlder: { pending = true })
        defer { window.close() }
        scroll(list, to: 70)
        settle(list)
        let host = try XCTUnwrap(hosts(list).first { $0.frame.maxY > 180 })
        let before = try sample(list, host: host)
        if pending { list.receiveHistory(TrialMessages.make(0..<60), hasOlder: false) }
        waitForRows(120, in: list)
        settle(list)
        XCTAssertEqual(hosts(list).map { $0.rootView.row.id }, (0..<120).map { String($0) })
        try assertStationary(before, in: list)

        var edited = try XCTUnwrap(hosts(list).first?.rootView.row)
        edited.text = String(repeating: "Una nuova riga. ", count: 300)
        let document = try XCTUnwrap(list.scroll.documentView)
        let height = document.frame.height
        list.receive([edited, edited])
        settle(list)
        XCTAssertEqual(hosts(list).count, 120)
        XCTAssertNotEqual(document.frame.height, height)
        try assertStationary(before, in: list)
    }

    func testPictureReplacesPlaceholderWithoutMovingText() throws {
        var rows = TrialMessages.make(0..<60)
        rows[30] = ChatRow(id: "30", sender: .assistant, text: "", date: rows[30].date,
                           files: [.init(name: "Treno.jpg", kind: .picture(pixels: CGSize(width: 720, height: 1280)))])
        rows[31] = ChatRow(id: "31", sender: .user, text: "Bellissima!", date: rows[31].date)
        let (window, list) = try mount(rows)
        defer { window.close() }
        let picture = try XCTUnwrap(hosts(list).first { $0.rootView.row.id == "30" })
        scroll(list, to: picture.frame.minY - 40)
        settle(list)
        let reply = try XCTUnwrap(hosts(list).first { $0.rootView.row.id == "31" })
        let before = try sample(list, host: reply)
        let height = picture.frame.height
        XCTAssertGreaterThanOrEqual(height, 240)
        let placeholder = try png(picture)
        let image = NSImage(size: NSSize(width: 90, height: 160), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        list.showPicture(image, for: "30", fileAt: 0)
        settle(list)
        let loaded = try XCTUnwrap(hosts(list).first { $0.rootView.row.id == "30" })
        XCTAssertNotEqual(try png(loaded), placeholder)
        XCTAssertEqual(loaded.frame.height, height, accuracy: 1)
        XCTAssertEqual(loaded.fittingSize.height, height, accuracy: 1)
        try assertStationary(before, in: list)
    }

    func testResizeKeepsReadingMessageVisible() throws {
        var rows = TrialMessages.make(0..<60)
        rows[25] = ChatRow(id: "25", sender: .assistant, text: String(repeating: "Da Milano a Como. ", count: 80),
                           date: rows[25].date)
        let (window, list) = try mount(rows)
        defer { window.close() }
        let wide = try XCTUnwrap(hosts(list).first { $0.rootView.row.id == "25" })
        scroll(list, to: wide.frame.minY + 25)
        settle(list)
        let before = try sample(list, host: wide)
        XCTAssertEqual(wide.frame.width, 640, accuracy: 1)
        XCTAssertEqual(wide.frame.midX, list.scroll.contentView.bounds.midX, accuracy: 1)
        let height = wide.frame.height
        window.setContentSize(NSSize(width: 520, height: 540))
        settle(list)
        let narrow = try XCTUnwrap(hosts(list).first { $0.rootView.row.id == "25" })
        XCTAssertLessThan(narrow.frame.width, 520)
        XCTAssertGreaterThan(narrow.frame.height, height)
        try assertStationary(before, in: list)
        window.setContentSize(NSSize(width: 750, height: 540))
        settle(list)
        try assertStationary(before, in: list)
    }

    func testOnlyWebLinksRemainClickable() {
        let reply = Prose.inline("[Train](https://example.com) [Ferry](http://example.org) [File](file:///a) [Email](mailto:a@example.com)")
        XCTAssertEqual(String(reply.characters), "Train Ferry File Email")
        XCTAssertEqual(reply.runs.compactMap { $0.link?.scheme }, ["https", "http"])
    }

    private func png(_ view: NSView) throws -> Data {
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    func testListPictures() throws {
        guard let path = ProcessInfo.processInfo.environment["BRIGLIA_SHOTS"], !path.isEmpty else {
            throw XCTSkip("Only with a folder in BRIGLIA_SHOTS.")
        }
        let now = Date()
        for lang in Lang.allCases {
            let l = L(lang)
            let rows = [
                ChatRow(id: "1", sender: .user,
                        text: l("Can we get to Como before lunch?", "Riusciamo ad arrivare a Como prima di pranzo?"),
                        date: now.addingTimeInterval(-240)),
                ChatRow(id: "2", sender: .assistant,
                        text: l("**Two trains arrive before noon.**\n\n1. The 9:20 arrives at 10:10.\n2. The 10:20 arrives at 11:10.\n\nThe earlier one gives you time to walk along the lake.",
                                "**Due treni arrivano prima di mezzogiorno.**\n\n1. Quello delle 9:20 arriva alle 10:10.\n2. Quello delle 10:20 arriva alle 11:10.\n\nCon il primo hai tempo per una passeggiata sul lungolago."),
                        date: now.addingTimeInterval(-180), files: [.init(name: l("Timetable.pdf", "Orari.pdf"))]),
                ChatRow(id: "3", sender: .user, text: l("Let’s take the first one.", "Prendiamo il primo."),
                        date: now.addingTimeInterval(-60), voice: true),
                ChatRow(id: "4", sender: .assistant,
                        text: l("Meet at Milano Centrale at **9:00**.", "Appuntamento a Milano Centrale alle **9:00**."), date: now)
            ]
            var previous: Data?
            for dark in [false, true] {
                let (window, list) = try mount(rows, dark: dark, l: l)
                defer { window.close() }
                try assertBottom(list, id: "4")
                let data = try png(list)
                if let previous { XCTAssertNotEqual(data, previous) }
                previous = data
                let folder = URL(fileURLWithPath: path, isDirectory: true)
                    .appendingPathComponent(lang.rawValue).appendingPathComponent(dark ? "dark" : "light")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: folder.appendingPathComponent("chat-list.png"))
                // Scrolled up, with the button that goes back down.
                let (upper, long) = try mount(TrialMessages.make(0..<60), dark: dark, l: l)
                defer { upper.close() }
                scroll(long, to: 900)
                settle(long)
                XCTAssertFalse(long.jump.isHidden)
                try png(long).write(to: folder.appendingPathComponent("chat-list-up.png"))
            }
        }
    }
}
