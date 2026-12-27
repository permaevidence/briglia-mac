import AppKit
import SwiftUI
import XCTest
@testable import BrigliaUI
import ChatTestSupport

@MainActor
final class AssistantGridTests: XCTestCase {
    private typealias Grid = AssistantGridSnapshot

    private func row(_ index: Int, scope: String = "computer", generation: String = "v1",
                     name: String? = nil, state: Grid.State = .off, enabled: Bool = true) -> Grid.Row {
        let character = AssistantCharacter.allCases[index]
        let target = AssistantTarget(installationID: scope, profileID: "p\(index)", generation: generation)
        return Grid.Row(id: target, name: name ?? character.rawValue.capitalized, character: character,
                        provider: "DeepSeek V4.1 Flash", state: state,
                        canChooseProvider: enabled, canOpenSettings: enabled, canRetry: enabled)
    }

    private func roster(_ rows: [Grid.Row], enabled: Bool = true) throws -> Grid {
        try XCTUnwrap(Grid(computer: "Desktop", rows: rows, canCreate: enabled, canManagePhones: enabled))
    }

    private func face(_ lang: Lang = .en, busy: Bool = false) -> MainFace {
        let sample = Screenshots.snap(view: "running", owner: Screenshots.owner(task: busy), own: true)
        return WindowModel.face(WindowInput(snapshot: sample), lang: lang)
    }

    func testActivityCountsUseEachOriginalReadTimeAndNeverInferReadyFromMissingEvidence() throws {
        let work = BreeActivity(instance: "a", image: 1, started: 7, working: true)
        let idle = BreeActivity(instance: "b", image: 1, started: 7, working: false)
        let grid = try roster([
            row(0, state: .activity(work, observedAt: 100)),
            row(1, state: .activity(work, observedAt: 101)),
            row(2, state: .activity(idle, observedAt: 102)),
            row(3, state: .off), row(4, state: .failed), row(5, state: .starting),
            row(6, state: .unavailable), row(7, state: .activity(work, observedAt: nil))
        ])
        XCTAssertEqual(grid.summary(at: 102.5, L(.it)), "2 al lavoro")
        XCTAssertEqual(grid.summary(at: 115.5, L(.en)), "1 working")
        XCTAssertEqual(grid.summary(at: 116.5, L(.it)), "1 pronto")
        XCTAssertEqual(grid.summary(at: 117.5, L(.en)), "None ready")
        let states = grid.rows.map { $0.state.current(at: 115.5) }
        XCTAssertEqual(states.map(\.observation), [.unavailable, .activity(work), .activity(idle), .inactive,
                                                  .inactive, .inactive, .unavailable, .unavailable])
        XCTAssertEqual(states[1].observedAt, 101)
        XCTAssertEqual(states[0].label(L(.it)), "Non raggiungibile")
        XCTAssertEqual(states[4].label(L(.en)), "Didn't start")
        XCTAssertEqual(Grid.State.activity(idle, observedAt: 106).current(at: 105), .unavailable)
        XCTAssertEqual(Grid.State.activity(work, observedAt: .nan).current(at: 105), .unavailable)
        XCTAssertEqual(try roster([row(0), row(1)]).summary(at: 105, L(.en)), "All off")
    }

    func testAllStartingStoppingOrBeingCheckedAreNotCalledUnreachable() throws {
        let idle = BreeActivity(instance: "b", image: 1, started: 7, working: false)
        let known = row(1, state: .activity(idle, observedAt: 4))
        let grid = try roster([row(0, state: .unavailable), row(1, state: .unavailable)])
        func tiles(_ number: String, _ lang: Lang) throws -> AssistantGridView {
            var now = face()
            now.row = number
            now.line = number == "9" ? "Starting it again…" : ""
            now.hint = WindowModel.hint(now, nil, L(lang, name: now.name))
            return try XCTUnwrap(MainWindowView(face: now, lang: lang, assistants: AssistantGridInput(snapshot: grid) { _ in },
                                                perform: { _ in }, answer: { _ in }).tiles)
        }
        for (number, state, en, it) in [("7", .starting, "Starting…", "Avvio…"),
                                        ("3", .stopping, "Turning off…", "Spegnimento…"),
                                        ("16", .checking, "Checking…", "Verifica…"),
                                        ("9", .checking, "Checking…", "Verifica…")] as [(String, Grid.State, String, String)] {
            XCTAssertEqual(try tiles(number, .en).summary(at: 5), en)
            XCTAssertEqual(try tiles(number, .it).summary(at: 5), it)
            XCTAssertEqual(try tiles(number, .en).shown(grid.rows[0], at: 5), state)
            XCTAssertEqual(try tiles(number, .en).shown(known, at: 5), known.state)
            // After a crash, the line above the tiles says more than they do.
            XCTAssertEqual(try tiles(number, .en).isSaid(at: 5), number != "9", number)
        }
        XCTAssertFalse(try tiles("2", .en).isSaid(at: 5))
        XCTAssertEqual(try tiles("6", .en).shown(grid.rows[0], at: 5), .unavailable)
        // On or Off was pressed and there is no answer yet.
        var waiting = face()
        waiting.row = "6"
        waiting.press = .none
        XCTAssertEqual(try XCTUnwrap(MainWindowView(face: waiting, lang: .en, assistants: AssistantGridInput(snapshot: grid) { _ in },
                                                    perform: { _ in }, answer: { _ in }).tiles).shown(grid.rows[0], at: 5), .checking)
        // While Briglia is off, the grey buttons say why.
        XCTAssertEqual(try tiles("15", .en).face.hint, "Turn Briglia on to make changes")
        XCTAssertEqual(try tiles("15", .it).face.hint, "Accendi Briglia per fare modifiche")
        XCTAssertNil(try tiles("6", .en).face.hint)
    }

    func testTheWindowMakesRoomForTheListAndKeepsAChosenSize() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main else { throw XCTSkip("No screen") }
        let grid = try roster((0..<8).map { row($0) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 600),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let sizer = GridWindowSize.Sizer(frame: .zero)
        window.contentView?.addSubview(sizer)
        func show(_ grid: Grid?, _ notices: CGFloat = 0) {
            sizer.show(grid, notices: notices)
            RunLoop.current.run(until: Date().addingTimeInterval(ChatTestListener.pause(0.05)))
        }
        show(grid)
        let room = (window.screen ?? screen).visibleFrame
        let bar = window.frame.height - window.contentLayoutRect.height
        XCTAssertEqual(window.contentLayoutRect.size,
                       grid.constrainedSize(available: CGSize(width: room.width, height: room.height - bar)))
        XCTAssertTrue(room.contains(window.frame))

        // Messages above the list borrow the height they lack and give it back.
        XCTAssertEqual(grid.missingHeight(notices: 40, in: grid.preferredSize), 0)
        XCTAssertEqual(grid.missingHeight(notices: 130, in: grid.preferredSize), 49)
        let before = window.frame.height
        let missing = grid.missingHeight(notices: 130, in: window.contentLayoutRect.size)
        XCTAssertGreaterThan(missing, 0)
        for _ in 0..<2 {
            show(grid, 130)
            XCTAssertEqual(window.frame.height, min(before + missing, room.height))
            show(grid)
            XCTAssertEqual(window.frame.height, before)
        }
        // A size chosen meanwhile stays.
        show(grid, 130)
        window.setContentSize(CGSize(width: 780, height: 500))
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
        let kept = window.frame.size
        show(grid)
        XCTAssertEqual(window.frame.size, kept)

        window.setContentSize(CGSize(width: 420, height: 460))
        let chosen = window.frame.size
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
        show(nil)
        window.setContentSize(CGSize(width: 380, height: 600))
        show(grid)
        XCTAssertEqual(window.frame.size, chosen)
    }

    func testRejectsAmbiguousMembershipAndActionsForAnotherGenerationOrComputer() throws {
        let a = row(0, name: "Work")
        let b = row(1, name: "Work", state: .failed)
        let replacement = row(1, generation: "v2", name: "Work", state: .failed)
        let foreign = row(1, scope: "other", name: "Work", state: .failed)
        for invalid in [[], [a, foreign], [b, replacement], [row(0, generation: "")], [row(1, scope: "")]] {
            XCTAssertNil(Grid(computer: "Desktop", rows: invalid, canCreate: true, canManagePhones: true))
        }
        let current = try roster([replacement, a])
        var actions: [AssistantGridAction] = []
        let input = AssistantGridInput(snapshot: current) { actions.append($0) }
        for target in [b.id, foreign.id] {
            input.perform(.settings(target))
            input.perform(.provider(target))
            input.perform(.retry(target))
        }
        input.perform(.retry(a.id))
        input.perform(.phones(installationID: "other"))
        input.perform(.newAssistant(installationID: "other"))
        XCTAssertTrue(actions.isEmpty)
        input.perform(.retry(replacement.id))
        input.perform(.provider(a.id))
        XCTAssertEqual(actions, [.retry(replacement.id), .provider(a.id)])

        let locked = try roster([a, row(1, state: .failed, enabled: false)], enabled: false)
        let denied = AssistantGridInput(snapshot: locked) { _ in XCTFail("Disabled command") }
        for action in [AssistantGridAction.provider(b.id), .settings(b.id), .retry(b.id),
                       .phones(installationID: "computer"), .newAssistant(installationID: "computer")] {
            XCTAssertFalse(locked.allows(action))
            denied.perform(action)
        }
        XCTAssertTrue(locked.allows(.settings(a.id)))
    }

    func testSoloStillUsesTheOriginalFrameAndProvider() throws {
        _ = NSApplication.shared
        let single = try roster([row(0)])
        let input = AssistantGridInput(snapshot: single) { _ in XCTFail("Unexpected grid action") }
        var actions: [Action] = []
        for optional in [nil, input] {
            let view = MainWindowView(face: face(), lang: .en, assistants: optional, perform: { actions.append($0) })
            XCTAssertNil(view.grid)
            XCTAssertEqual(view.breeSide, 128)
            XCTAssertEqual(NSHostingView(rootView: view).fittingSize, Theme.mainSize)
            view.providerPressed()
        }
        XCTAssertEqual(actions, [.chooseRoute, .chooseRoute])
    }

    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        var results: [T] = []
        for child in view.subviews {
            if let match = child as? T { results.append(match) }
            results += descendants(type, in: child)
        }
        return results
    }

    private struct WindowContent: View {
        var view: MainWindowView
        let size: CGSize
        let scheme: ColorScheme

        var body: some View {
            view.environment(\.colorScheme, scheme).frame(width: size.width, height: size.height)
        }
    }

    private func layout(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(ChatTestListener.pause(0.05)))
        host.layoutSubtreeIfNeeded()
    }

    private func mounted(_ view: MainWindowView, size: CGSize, scheme: ColorScheme = .light,
                         check: (NSWindow, NSHostingView<WindowContent>) throws -> Void) rethrows {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: WindowContent(view: view, size: size, scheme: scheme))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        layout(host)
        XCTAssertEqual(host.bounds.size, size)
        try check(window, host)
    }

    private func press(_ window: NSWindow, _ text: String, _ code: UInt16,
                       _ flags: NSEvent.ModifierFlags = .command) throws {
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        _ = window.performKeyEquivalent(with: key)
        RunLoop.current.run(until: Date().addingTimeInterval(ChatTestListener.pause(0.01)))
    }

    func testMountedTwoThroughEightFitAndRouteToTheDisplayedAssistant() throws {
        let codes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28]
        for count in 2...8 {
            let grid = try roster((0..<count).map { row($0, state: $0 == 1 ? .failed : .off) })
            let columns = count <= 4 ? 2 : (count <= 6 ? 3 : 4)
            let side: CGFloat = count <= 4 ? 132 : (count <= 6 ? 120 : 112)
            let size = grid.preferredSize
            if count == 4 { XCTAssertEqual(size, CGSize(width: 480, height: 610)) }
            if count == 8 { XCTAssertEqual(size, CGSize(width: 780, height: 566)) }
            var events: [AssistantGridAction] = []
            let input = AssistantGridInput(snapshot: grid) { events.append($0) }
            let lang: Lang = count.isMultiple(of: 2) ? .it : .en
            let view = MainWindowView(face: face(lang), lang: lang, assistants: input,
                                      perform: { _ in XCTFail("Unexpected global action") })
            try mounted(view, size: size, scheme: lang == .it ? .dark : .light) { window, host in
                let scroll = try XCTUnwrap(descendants(NSScrollView.self, in: host).first)
                let document = try XCTUnwrap(scroll.documentView)
                XCTAssertLessThanOrEqual(document.bounds.height, scroll.contentView.bounds.height + 1)
                XCTAssertLessThanOrEqual(document.bounds.width, scroll.contentView.bounds.width + 1)
                let tiles = descendants(PlaybackView.self, in: host)
                XCTAssertEqual(tiles.count, count)
                let rects = tiles.map { $0.convert($0.bounds, to: document) }
                for rect in rects {
                    XCTAssertEqual(rect.width, side, accuracy: 1)
                    XCTAssertEqual(rect.height, side, accuracy: 1)
                    XCTAssertTrue(document.bounds.contains(rect))
                }
                let top = try XCTUnwrap(rects.map(\.midY).min())
                let first = rects.filter { abs($0.midY - top) < 2 }
                let last = rects.filter { abs($0.midY - top) >= 2 }
                let counts = [first.count, last.count].sorted()
                XCTAssertEqual(counts, [count - columns, columns])
                for line in [first, last] where !line.isEmpty {
                    let xs = line.map(\.midX).sorted()
                    XCTAssertEqual((xs[0] + xs[xs.count - 1]) / 2, document.bounds.midX, accuracy: 1)
                    for (left, right) in zip(xs, xs.dropFirst()) {
                        XCTAssertEqual(right - left, document.bounds.width / CGFloat(columns), accuracy: 1)
                    }
                }
                let layout = AssistantGridLayout(count: count, size: size)
                for (index, row) in grid.rows.enumerated() {
                    let cell = AssistantCell(input: input, row: row, state: row.state,
                                             lang: lang, layout: layout, index: index)
                    let name = NSHostingView(rootView: cell.settings.buttonStyle(.plain).fixedSize()).fittingSize
                    XCTAssertGreaterThan(name.width, 30)
                    XCTAssertLessThanOrEqual(name.width + 12, document.bounds.width / CGFloat(columns))
                    XCTAssertEqual(name.height, 24)
                }
                XCTAssertTrue(events.isEmpty)
                let target = grid.rows[count - 1].id
                try press(window, String(count), codes[count - 1])
                try press(window, String(count), codes[count - 1], [.command, .option])
                try press(window, "2", 19, [.command, .control])
                try press(window, "n", 45)
                var expected: [AssistantGridAction] = [.settings(target), .provider(target), .retry(grid.rows[1].id)]
                if count < 8 { expected.append(.newAssistant(installationID: "computer")) }
                XCTAssertEqual(events, expected)
            }
        }
    }

    func testMountedReorderKeepsClocksAndReplacementGetsANewClockAndTarget() throws {
        let a = row(0, name: "Work")
        let b = row(1, name: "Work")
        let replacement = row(1, generation: "next", name: "Work")
        var commands: [AssistantGridAction] = []
        func main(_ grid: Grid) -> MainWindowView {
            let input = AssistantGridInput(snapshot: grid) { commands.append($0) }
            return MainWindowView(face: face(), lang: .en, assistants: input)
        }
        let grid = try roster([a, b])
        try mounted(main(grid), size: grid.preferredSize) { window, host in
            @MainActor func pair() throws -> (PlaybackView, PlaybackView) {
                let tiles = descendants(PlaybackView.self, in: host).sorted {
                    $0.convert($0.bounds, to: host).midX < $1.convert($1.bounds, to: host).midX
                }
                XCTAssertEqual(tiles.count, 2)
                return (try XCTUnwrap(tiles.first), try XCTUnwrap(tiles.last))
            }
            let initial = try pair()
            host.rootView.view = main(try roster([b, a]))
            layout(host)
            let reordered = try pair()
            XCTAssertTrue(reordered.0 === initial.1)
            XCTAssertTrue(reordered.1 === initial.0)
            try press(window, "1", 18)
            host.rootView.view = main(try roster([replacement, a]))
            layout(host)
            let changed = try pair()
            XCTAssertFalse(changed.0 === reordered.0)
            XCTAssertTrue(changed.1 === reordered.1)
            try press(window, "1", 18)
            XCTAssertEqual(commands, [.settings(b.id), .settings(replacement.id)])
        }
    }

    func testMountedShortAndNarrowWindowsWithNoticesLongNamesAndDisabledActions() throws {
        let name = String(repeating: "Progetti e attività ", count: 10)
        let work = BreeActivity(instance: "old", image: 1, started: 7, working: true)
        let stale = Grid.State.activity(work, observedAt: -100)
        let rows = (0..<8).map { row($0, name: name, state: $0 == 1 ? .failed : stale, enabled: false) }
        let grid = try roster(rows, enabled: false)
        let input = AssistantGridInput(snapshot: grid) { XCTFail("Disabled action \($0)") }
        let short = grid.constrainedSize(available: CGSize(width: 900, height: 510))
        XCTAssertEqual(short, CGSize(width: 780, height: 510))
        let view = MainWindowView(face: face(.it), lang: .it, assistants: input)
        try mounted(view, size: short) { _, host in
            let list = try XCTUnwrap(descendants(NSScrollView.self, in: host).first)
            let document = try XCTUnwrap(list.documentView)
            XCTAssertLessThanOrEqual(document.bounds.height, list.contentView.bounds.height + 1)
            let tiles = descendants(PlaybackView.self, in: host)
            XCTAssertEqual(tiles.count, 8)
            for tile in tiles { XCTAssertEqual(tile.bounds.height, 84, accuracy: 1) }
            let observations = tiles.compactMap { $0.observation?() }
            XCTAssertEqual(observations.filter { $0 == .unavailable }.count, 7)
            XCTAssertEqual(observations.filter { $0 == .inactive }.count, 1)
        }
        let small = grid.constrainedSize(available: CGSize(width: 380, height: 420))
        let layout = AssistantGridLayout(count: 8, size: small)
        XCTAssertEqual(layout.columns, 2)
        XCTAssertEqual(AssistantGridLayout(count: 8, size: Grid.minimumGridSize).columns, 1)
        let cell = AssistantCell(input: input, row: rows[0], state: .unavailable, lang: .it, layout: layout, index: 0)
        XCTAssertEqual(cell.settingsLabel, "Impostazioni di " + name)
        let shot = try XCTUnwrap(Screenshots.all.first { $0.name == "main-15d-did-not-answer-documents" }?.input)
        var attention = WindowModel.face(shot, lang: .it)
        XCTAssertNotNil(attention.banner)
        attention.lineAction = .init(label: "Annulla", action: .cancel(id: "pending"))
        attention.update = .init(line: "Aggiornamento disponibile", button: .init(title: "Verifica", command: .check, disabled: true))
        let noisy = MainWindowView(face: attention, lang: .it, assistants: input,
                                   perform: { _ in XCTFail("Rendering must not send an action") })
        try mounted(noisy, size: small, scheme: .dark) { window, host in
            let list = try XCTUnwrap(descendants(NSScrollView.self, in: host).first)
            let document = try XCTUnwrap(list.documentView)
            XCTAssertGreaterThan(document.bounds.height, 4 * (72 + 80) + 100)
            XCTAssertLessThanOrEqual(document.bounds.width, list.contentView.bounds.width + 1)
            let tile = try XCTUnwrap(descendants(PlaybackView.self, in: host).first)
            XCTAssertEqual(tile.bounds.width, 72, accuracy: 1)
            try press(window, "1", 18)
            try press(window, "2", 19, [.command, .option])
            try press(window, "2", 19, [.command, .control])
            try press(window, "P", 35, [.command, .shift])
        }
    }

    func testMountedBusyPowerUsesExistingQuestionAndBlocksUnderlyingCommands() throws {
        let grid = try roster([row(0), row(1)])
        var events: [AssistantGridAction] = []
        var actions: [Action] = []
        var answers: [Action?] = []
        let input = AssistantGridInput(snapshot: grid) { events.append($0) }
        let busy = face(busy: true)
        var view = MainWindowView(face: busy, lang: .en, assistants: input,
                                  perform: { actions.append($0) }, answer: { answers.append($0) })
        try mounted(view, size: grid.preferredSize) { window, _ in
            try press(window, "P", 35, [.command, .shift])
            try press(window, "\r", 36, [])
        }
        XCTAssertEqual(events, [.phones(installationID: "computer")])
        XCTAssertEqual(actions, [.askBusy(instance: "i1")])
        view.question = Questions.busy(L(.en, name: busy.name), instance: "i1")
        try mounted(view, size: grid.preferredSize) { window, _ in
            try press(window, "1", 18)
            try press(window, "\r", 36, [])
            try press(window, "\u{1b}", 53, [])
        }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(answers, [nil])
    }

    func testMountedPhonesShortcutDispatchesOnceToItsWindow() throws {
        let first = try roster([row(0), row(1)])
        let second = try roster([row(0, scope: "other"), row(1, scope: "other")])
        var firstEvents: [AssistantGridAction] = []
        var secondEvents: [AssistantGridAction] = []
        let a = AssistantGridInput(snapshot: first) { firstEvents.append($0) }
        let b = AssistantGridInput(snapshot: second) { secondEvents.append($0) }
        try mounted(MainWindowView(face: face(), lang: .en, assistants: a), size: first.preferredSize) { window, _ in
            try press(window, "p", 35)
            try press(window, "P", 35, [.command, .shift, .control])
            XCTAssertTrue(firstEvents.isEmpty)
            try press(window, "P", 35, [.command, .shift])
            XCTAssertEqual(firstEvents, [.phones(installationID: "computer")])

            let other = MainWindowView(face: face(), lang: .en, assistants: b)
            try mounted(other, size: second.preferredSize) { otherWindow, _ in
                try press(otherWindow, "P", 35, [.command, .shift])
                XCTAssertEqual(secondEvents, [.phones(installationID: "other")])
                XCTAssertEqual(firstEvents, [.phones(installationID: "computer")])
            }
        }
    }

    func testMountedPhonesShortcutTracksDisabledAndQuestionStates() throws {
        let rows = [row(0), row(1)]
        let grid = try roster(rows)
        let locked = try roster(rows, enabled: false)
        let busy = face(busy: true)
        var events: [AssistantGridAction] = []
        var answers: [Action?] = []
        func main(_ snapshot: Grid) -> MainWindowView {
            let input = AssistantGridInput(snapshot: snapshot) { events.append($0) }
            return MainWindowView(face: busy, lang: .en, assistants: input,
                                  perform: { _ in XCTFail("Unexpected power action") },
                                  answer: { answers.append($0) })
        }
        try mounted(main(grid), size: grid.preferredSize) { window, host in
            try press(window, "P", 35, [.command, .shift])
            XCTAssertEqual(events, [.phones(installationID: "computer")])
            host.rootView.view = main(locked)
            layout(host)
            try press(window, "P", 35, [.command, .shift])
            XCTAssertEqual(events.count, 1)

            var asking = main(grid)
            asking.question = Questions.busy(L(.en, name: busy.name), instance: "i1")
            host.rootView.view = asking
            layout(host)
            try press(window, "P", 35, [.command, .shift])
            XCTAssertEqual(events.count, 1)
            XCTAssertTrue(answers.isEmpty)
            try press(window, "\u{1b}", 53, [])
            XCTAssertEqual(answers, [nil])

            host.rootView.view = main(grid)
            layout(host)
            try press(window, "P", 35, [.command, .shift])
            XCTAssertEqual(events, [.phones(installationID: "computer"), .phones(installationID: "computer")])
        }
    }
}

/// Types over what the page's first text field says, letter by letter and without a pause. Returns what it says then.
@MainActor
func typeFast(_ text: String, in sheet: NSWindow) throws -> String {
    func field(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { field(in: $0) }.first
    }
    let name = try XCTUnwrap(field(in: sheet.contentView))
    XCTAssertTrue(sheet.makeFirstResponder(name))
    let editor = try XCTUnwrap(name.currentEditor() as? NSTextView)
    editor.selectAll(nil)
    for letter in text { editor.insertText(String(letter), replacementRange: NSRange(location: NSNotFound, length: 0)) }
    return name.stringValue
}

/// Gives the window the time it needs, up to thirty seconds on a slow Mac. The caller checks the result.
@MainActor
func waitForSheet(_ done: @MainActor () -> Bool) async throws {
    for _ in 0..<300 where !done() { try await Task.sleep(for: .milliseconds(100)) }
}

/// Shows a page as a sheet, like the main window does, and hands over the window that the page got.
@MainActor
func withSheet<Page: View>(_ page: Page, _ check: @MainActor (NSWindow) async throws -> Void) async throws {
    _ = NSApplication.shared
    let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 640),
                          styleMask: [.titled], backing: .buffered, defer: false)
    parent.isReleasedWhenClosed = false
    parent.alphaValue = 0
    parent.contentView = NSHostingView(rootView: Color.clear.sheet(isPresented: .constant(true)) { page })
    parent.makeKeyAndOrderFront(nil)
    defer {
        parent.contentView = nil
        if let sheet = parent.attachedSheet { parent.endSheet(sheet) }
        parent.close()
    }
    for _ in 0..<300 where parent.attachedSheet == nil { try await Task.sleep(for: .milliseconds(100)) }
    let sheet = try XCTUnwrap(parent.attachedSheet, "the page did not open")
    try await Task.sleep(for: .milliseconds(500))
    try await check(sheet)
}
