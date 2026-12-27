import AppKit
import SwiftUI
import XCTest
@testable import BrigliaUI
import ChatTestSupport

final class SetupWindowTests: XCTestCase {
    @MainActor
    func testWelcomeShowsOnlyThreeTermsBulletsInEnglishAndItalian() {
        let screen = SetupScreen.welcome(accepted: false)
        let en = SetupView(screen: screen, step: 0, steps: 5, lang: .en)
        let it = SetupView(screen: screen, step: 0, steps: 5, lang: .it)
        XCTAssertEqual(en.welcomeTermsBullets, [
            "Briglia is free and provided as is, with no warranty.",
            "Perma Evidence SA and the developers are not responsible for what it does on your Mac or for costs at the services you connect.",
            "The source code is available to inspect."
        ])
        XCTAssertEqual(it.welcomeTermsBullets, [
            "Briglia è gratuito e fornito così com'è, senza garanzia.",
            "Perma Evidence SA e gli sviluppatori non sono responsabili di ciò che fa sul tuo Mac né dei costi presso i servizi che colleghi.",
            "Il codice sorgente è disponibile per essere esaminato."
        ])
    }

    func testCenterInTheVisibleAreaWithTheDockOnAnySide() {
        let size = CGSize(width: 560, height: 668)
        for visible in [
            CGRect(x: 0, y: 80, width: 1440, height: 796),
            CGRect(x: 90, y: 0, width: 1350, height: 876),
            CGRect(x: 0, y: 0, width: 1350, height: 876),
            CGRect(x: -1440, y: -120, width: 1440, height: 800)
        ] {
            let frame = SetupWindowFrame.frame(size: size, visible: visible)
            XCTAssertTrue(visible.contains(frame))
            XCTAssertEqual(frame.midX, visible.midX)
            XCTAssertEqual(frame.midY, visible.midY)
            XCTAssertEqual(frame.size, size)
        }
    }

    func testResizingOnASmallDisplayKeepsTheTopUnderTheMenuBar() {
        let visible = CGRect(x: 36, y: 60, width: 900, height: 580)
        let short = SetupWindowFrame.frame(size: CGSize(width: 520, height: 360), visible: visible)
        XCTAssertEqual(short.midY, visible.midY)
        let tall = SetupWindowFrame.frame(size: CGSize(width: 560, height: 668), visible: visible)
        XCTAssertEqual(tall.midX, visible.midX)
        XCTAssertEqual(tall.maxY, visible.maxY)
        XCTAssertEqual(tall.height, 668)
        XCTAssertEqual(SetupWindowFrame.frame(size: visible.size, visible: visible), visible)
    }
}

extension XCTestCase {
    /// Ask AppKit to resolve Return against the hosted page's shortcuts. Sending keyDown
    /// to the focused page instead could exercise only its onKeyPress fallback.
    @MainActor
    func returnEvents(on page: SetupScreen, providers: ProvidersPane = .init(),
                      beforeReturn: () -> Void = {}) throws -> [SetupEvent] {
        _ = NSApplication.shared
        var events: [SetupEvent] = []
        let view = SetupView(screen: page, step: 0, steps: 5, lang: .en, providers: providers) { events.append($0) }
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Theme.setupSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(ChatTestListener.pause(0.05)))
        events.removeAll()
        beforeReturn()
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil,
                                                characters: "\r", charactersIgnoringModifiers: "\r",
                                                isARepeat: false, keyCode: 36))
        _ = window.performKeyEquivalent(with: key)
        RunLoop.current.run(until: Date().addingTimeInterval(ChatTestListener.pause(0.05)))
        return events
    }
}

extension SetupWindowTests {
    @MainActor
    func testEachPagesPrimaryButtonUsesReturn() throws {
        let install = SetupScreen.Found.install(toolsBytes: 1, freeBytes: nil)
        let permissions = SetupScreen.Permissions(access: .full, background: .enabled, keepAwake: false,
                                                  keepAwakeState: "off", laptop: false)
        let pages: [(SetupScreen, SetupEvent)] = [
            (.welcome(accepted: true), .next),
            (.fullAccess(found: .installed(version: "1.0"), understood: true), .next),
            (.fullAccess(found: install, understood: true), .install),
            (.fullAccess(found: .resume(), understood: true), .install),
            (.permissions(permissions), .next),
            (.provider(.skipWarning), .next),
            (.assistant(.init()), .assistantSave),
            (.email(.init()), .emailSkip),
            (.email(.init(entering: true, key: "abcdefgh")), .emailSave),
            (.email(.init(entering: true, status: "saved_unchecked")), .emailSkip),
            (.move(busy: true, problem: nil), .moveWhenIdle),
            (.move(busy: false, problem: nil), .moveNow),
            (.done(.init(state: "off", keepAwake: nil, laptop: false)), .finish),
            (.done(.init(state: "on", keepAwake: true, laptop: false, noChannel: true)), .pair),
            (.reinstall(.init(command: "example")), .checkAgain),
            (.installing(.init(problem: "failed")), .tryAgain),
            (.installing(.init(problem: "interrupted")), .repair)
        ]
        for (page, event) in pages {
            XCTAssertEqual(try returnEvents(on: page), [event], page.name)
        }
    }

    @MainActor
    func testReturnInProviderSetupUsesTheVisiblePrimaryOnly() throws {
        var pane = ProvidersPane()
        pane.status = ProviderStatus.parse(ProvidersTests.status())
        pane.sheet = ProviderSheet(page: .openrouter, first: true)
        XCTAssertEqual(try returnEvents(on: .provider(.key), providers: pane), [])
        pane.sheet?.key = "fixture"
        XCTAssertEqual(try returnEvents(on: .provider(.key), providers: pane), [.provider(.saveOpenRouter)])
        pane.sheet?.status = "checking"
        XCTAssertEqual(try returnEvents(on: .provider(.key), providers: pane), [])
        pane.sheet = ProviderSheet(first: true)
        XCTAssertEqual(try returnEvents(on: .provider(.choose), providers: pane), [])
        pane.status = ProviderStatus.parse(ProvidersTests.status(rows: true, active: "openrouter"))
        XCTAssertEqual(try returnEvents(on: .provider(.choose), providers: pane), [.provider(.choose(.openrouter))])
        pane.sheet?.page = .chatgpt
        XCTAssertEqual(try returnEvents(on: .provider(.details), providers: pane), [.provider(.signIn)])
        pane.sheet?.signIn.attempt = 1
        pane.sheet?.signIn.owner = .daemon
        pane.sheet?.signIn.phase = "waiting"
        pane.sheet?.signIn.late = true
        XCTAssertEqual(try returnEvents(on: .provider(.details), providers: pane), [])
        pane.sheet?.signIn.paste = "https://example.invalid/callback"
        XCTAssertEqual(try returnEvents(on: .provider(.details), providers: pane), [.provider(.sendPaste)])
        pane.sheet?.signIn.phase = "finishing"
        XCTAssertEqual(try returnEvents(on: .provider(.details), providers: pane), [])
    }

    @MainActor
    func testReturnRetriesAnUnreadableProviderJournalInsteadOfDeferringSetup() throws {
        var pane = ProvidersPane()
        pane.status = ProviderStatus.parse(ProvidersTests.status())
        pane.sheet = ProviderSheet(page: .openrouter, first: true)
        pane.journalUnreadable = true
        pane.open = true
        XCTAssertEqual(try returnEvents(on: .provider(.key), providers: pane), [.provider(.refresh)])
    }

    @MainActor
    func testReturnWaitsForTheOptionalSetupKeyReadBack() throws {
        var pane = ProvidersPane()
        pane.status = ProviderStatus.parse(ChatGPTTests.status(chatgpt: true, openrouter: true))
        pane.sheet = ProviderSheet(page: .openrouter)
        pane.sheet?.afterChatGPT = true
        pane.sheet?.saved = true
        pane.sheet?.savedFor = "fixture"
        XCTAssertEqual(try returnEvents(on: .provider(.details), providers: pane), [])
        pane.sheet?.readBack = "failed"
        XCTAssertEqual(try returnEvents(on: .provider(.details), providers: pane), [.provider(.refresh)])
        pane.sheet?.readBack = "done"
        XCTAssertEqual(try returnEvents(on: .provider(.details), providers: pane), [.provider(.close)])
    }

    @MainActor
    func testReturnHonorsConsentAndDisabledStates() throws {
        let disabled: [SetupScreen] = [
            .welcome(accepted: false),
            .fullAccess(found: .tooOld(version: "0.2.79"), understood: true),
            .fullAccess(found: .installed(version: "1.0"), understood: false),
            .fullAccess(found: .install(toolsBytes: 1, freeBytes: nil), understood: false),
            .fullAccess(found: .install(toolsBytes: 1, freeBytes: 0), understood: true),
            .fullAccess(found: .resume(), understood: false),
            .permissions(.init(access: .full, background: .enabled, keepAwake: false, keepAwakeState: "off",
                               laptop: false, lessAccessSheet: true)),
            .assistant(.init(name: " ")),
            .assistant(.init(status: "saving")),
            .email(.init(entering: true, key: "short")),
            .reinstall(.init(command: "example", checking: true)),
            .installing(.init(running: true)),
            .installing(.init(problem: "writer_busy"))
        ]
        for page in disabled { XCTAssertEqual(try returnEvents(on: page), [], page.name) }
    }
}
