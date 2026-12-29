import XCTest
@testable import BrigliaUI
@testable import HostKit

/// What the app opens outside itself, and the lab's refusal. On 8 December a lab story pressed the banner
/// that was on screen ("Give access") instead of the move it meant, and System Settings opened at Full Disk
/// Access. Nothing here reaches the system: every model gets a stand-in that records what would be opened.
@MainActor
final class OutsideTests: XCTestCase {
    /// Every action, with made-up details.
    static let everyAction: [Action] = [
        .none, .start, .stop(instance: "i", confirmed: false), .askBusy(instance: "i"), .turnOffAnyway(id: "x"), .cancel(id: "x"),
        .retry, .showDetails, .move(instance: "i"), .moveWhenIdle(instance: "i"), .openFullSettings, .openLoginItems, .giveAccess,
        .keepAwake(true), .pair, .addProvider, .openSetup, .allowDocuments, .openDocumentsSettings, .registerAgain,
        .stopUsingApp, .leaveTryAgain, .leaveCancel, .leaveCheckAgain, .showLeaveResult, .leaveQuit, .leaveSetUpAgain,
    ]
    let script = FileManager.default.temporaryDirectory.appendingPathComponent("Briglia settings.command")

    /// A model whose openings are recorded, never made; `lab` asks it for a lab build's refusal.
    func model(lab: Bool, opened: @escaping (Opening) -> Void, menuLink: URL? = nil) -> AppModel {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-outside-\(UUID().uuidString).json")
        let script = script
        addTeardownBlock { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: script) }
        let m = AppModel(outside: AppOutside(send: { _, reply in reply(HostReply(code: "ok")) }, cli: { _, _, _ in }, background: { .enabled },
                                             heldByBriglia: { _ in false }, power: { _ in }, menuLink: { menuLink },
                                             onboardingFile: file, workspace: { opened($0); return true }, lab: lab))
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        return m
    }

    // MARK: the names a lab story presses by

    func testEveryActionHasItsOwnName() {
        let names = Self.everyAction.map(\.kind)
        XCTAssertEqual(Set(names).count, Self.everyAction.count, "two actions share a name: a story could press one for the other")
        XCTAssertEqual(Action.stop(instance: nil, confirmed: true).kind, "stop", "the details are not part of the name")
        XCTAssertEqual(Action.move(instance: "a").kind, "move")
        XCTAssertEqual(Action.moveWhenIdle(instance: "a").kind, "moveWhenIdle")
        XCTAssertEqual(Action.giveAccess.kind, "giveAccess")
    }

    // MARK: System Settings

    func testOnlyGiveAccessAndOpenLoginItemsOpenSystemSettings() {
        for action in Self.everyAction {
            let page = Outside.systemSettingsPage(of: action)
            switch action {
            case .giveAccess:
                XCTAssertEqual(page, Outside.fullDiskAccess)
            case .openLoginItems:
                XCTAssertEqual(page, Outside.loginItems)
            case .openDocumentsSettings:
                XCTAssertEqual(page, Outside.filesAndFolders)
            default:
                XCTAssertNil(page, "\(action) opens no page of System Settings")
            }
            if let page { XCTAssertTrue(Outside.isSystemSettings(page)) }
        }
    }

    func testALinkIntoSystemSettingsIsKnownWhateverTheCaseOfItsScheme() {
        XCTAssertTrue(Outside.isSystemSettings(URL(string: "X-Apple.SystemPreferences:com.apple.preference.security?Privacy_AllFiles")!))
        XCTAssertTrue(Outside.isSystemSettings(Outside.loginItems))
        XCTAssertFalse(Outside.isSystemSettings(URL(string: "https://agentmail.to")!))
        XCTAssertFalse(Outside.isSystemSettings(URL(string: "http://127.0.0.1:49152/menu")!))
    }

    // MARK: a lab build opens nothing

    func testALabBuildOpensNothingAndARealBuildWhatItIsAskedTo() {
        let openings: [Opening] = [.link(Outside.fullDiskAccess), .link(Outside.loginItems), .link(URL(string: "https://agentmail.to")!),
                                   .link(URL(string: "http://127.0.0.1:49152/menu")!), .terminal(script), .reveal(URL(fileURLWithPath: "/tmp/x.log"))]
        for opening in openings {
            XCTAssertFalse(Outside.mayOpen(opening, lab: true), "a lab build opens \(opening)")
            XCTAssertTrue(Outside.mayOpen(opening, lab: false), "a release build does not open \(opening)")
        }
    }

    func testInALabBuildNoWayIntoSystemSettingsOrAnythingElseOutsideReachesTheSystem() {
        var opened: [Opening] = []
        var refused: [Opening] = []
        let m = model(lab: true, opened: { opened.append($0) }, menuLink: URL(string: "http://127.0.0.1:49152/menu?t=x"))
        m.refusedOpening = { refused.append($0) }
        try? FileManager.default.removeItem(at: script)
        // Every way the app has into System Settings: the window's button and banner, setup, Settings.
        m.perform(.giveAccess)
        m.perform(.openLoginItems)
        m.setup(.openPrivacySettings)
        m.setup(.openLoginItems)
        m.settings(.openPrivacySettings)
        m.settings(.openLoginItems)
        // And the rest of what it opens: the browser, Finder, Terminal while Briglia is off.
        m.setup(.openTerms)
        m.settings(.openAgentMail)
        m.perform(.showDetails)
        m.take(Screenshots.snap(view: "off", desired: "stopped"))
        m.perform(.openFullSettings)
        XCTAssertEqual(opened, [], "nothing reached the system")
        XCTAssertEqual(refused.filter { Outside.isSystemSettings($0.url) }.count, 6, "each way into System Settings was refused, and said")
        XCTAssertTrue(refused.contains(.link(Outside.fullDiskAccess)))
        XCTAssertTrue(refused.contains(.link(Outside.loginItems)))
        XCTAssertTrue(refused.contains(.terminal(script)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: script.path), "a lab build writes no script for Terminal either")
    }

    func testInALabBuildTheRunningBrigliasSettingsLinkIsNotOpenedEither() {
        var opened: [Opening] = []
        var refused: [Opening] = []
        let link = URL(string: "http://127.0.0.1:49152/menu?t=x")!
        let m = model(lab: true, opened: { opened.append($0) }, menuLink: link)
        m.refusedOpening = { refused.append($0) }
        m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true))
        m.perform(.openFullSettings)
        XCTAssertEqual(opened, [])
        XCTAssertEqual(refused, [.link(link)])
    }

    // MARK: a release build opens the right places

    func testARealBuildOpensTheRightPlaces() {
        var opened: [Opening] = []
        let m = model(lab: false, opened: { opened.append($0) })
        m.perform(.giveAccess)
        m.perform(.openLoginItems)
        m.setup(.openPrivacySettings)
        XCTAssertEqual(opened, [.link(Outside.fullDiskAccess), .link(Outside.loginItems), .link(Outside.fullDiskAccess)])
        opened = []
        m.perform(.showDetails)
        // A model made in a test names the log in its own private folder (B5 round 3, finding 4); the app itself, the
        // starter's real one.
        let privateLog = m.supportFolder.appendingPathComponent("logs", isDirectory: true).appendingPathComponent("starter.log", isDirectory: false)
        XCTAssertEqual(opened, [.reveal(privateLog)])
        // The app's own branch, on a made-up home: the starter's log in its support folder there.
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-home-\(UUID().uuidString)", isDirectory: true)
        XCTAssertEqual(AppModel.starterLog(live: true, home: home, support: m.supportFolder), HostPaths.standard(home: home).starterLog)
        XCTAssertTrue(HostPaths.standard(home: home).starterLog.path.hasPrefix(home.path))
        opened = []
        m.take(Screenshots.snap(view: "off", desired: "stopped"))
        m.perform(.openFullSettings)
        XCTAssertEqual(opened, [.terminal(script)], "while Briglia is off, its own menu in Terminal")
        let text = (try? String(contentsOf: script, encoding: .utf8)) ?? ""
        // The page is told where the app's own access is recorded: Terminal's says nothing about it.
        XCTAssertEqual(text, "#!/bin/zsh\nexport BRIGLIA_MENU_APP_RECORD='\(m.installPaths.adoption.path)'\nexec '/Users/matteo/.local/bin/briglia' menu\n")
    }
}
