import SwiftUI
import XCTest
@testable import HostKit
@testable import BrigliaUI

extension ChannelsTests {
    func testLastPhoneWithChatKeepsRunningWithoutGuard() {
        let f = Fake()
        let pairing = "097ecf6ab314582d7f5038ad1e45b2c9"
        running(f, phones: [("aa11bb22", "Home")], telegram: false)
        f.snapshot?.owner?.version = "0.2.88"
        f.snapshot?.owner?.capabilities = ["unpair_checked"]
        f.phoneAnswers["status"] = { _ in Self.phoneStatus([("aa11bb22", "Home")], pairings: [pairing]) }
        f.phoneAnswers["unpair_checked"] = { _ in ["checked": true, "ok": true] }
        let d = desk(f)
        d.handle(.removePhone(id: "aa11bb22", pairing: pairing))
        guard case .confirmPhone(_, false, _, _) = d.screen else { return XCTFail("Unexpected turn off") }
        d.handle(.confirmPhone)
        assertCLIRequests(f.phoneCalls.filter { $0["action"] as? String != "status" },
                          [["action": "unpair_checked", "pairing": pairing, "erase": false]])
        XCTAssertEqual(d.screen, .done(.phoneRemoved(name: "Home", erase: false, turningOff: false)))
        XCTAssertTrue(f.stops.isEmpty)
    }

    func testLastBotWithChatRestartsEvenOnQuit() {
        for quit in [false, true] {
            let f = Fake()
            running(f, phones: [])
            f.snapshot?.owner?.version = "0.2.88"
            f.statusCapabilities = ["telegram_remove"]
            f.discoveredJSON = ["ok": true, "host_api": 1, "version": "0.2.88",
                                "telegram_configured": true, "phones_paired": 0, "phone_switch_saved": false]
            let d = desk(f)
            d.handle(.removeBot)
            XCTAssertEqual(d.screen, .confirmBot(how: .pause))
            d.handle(.confirmBot)
            XCTAssertEqual(f.stops.map { $0.confirmed }, [false])
            off(f, phones: [], telegram: false)
            f.snapshot?.stored?.version = "0.2.88"
            if quit { d.quitting() }
            else {
                f.applyAnswer = { _ in
                    f.discoveredJSON?["telegram_configured"] = false
                    return ["ok": true]
                }
                d.tick()
                XCTAssertEqual(f.botCalls.map { $0.operation }, ["telegram-remove"])
                assertCLIRequests(f.botCalls.map { $0.body }, [["expect_masked_token": "1234…wxyz"]])
                XCTAssertEqual(d.screen, .done(.botRemoved(startingAgain: true, off: false)))
                f.applyAnswer = { _ in nil }
            }
            XCTAssertEqual(f.starts, 1)
        }
    }

    func testInstalledVersionAndPairingBanner() {
        for (version, chat) in [("0.2.87", false), ("0.2.88", true), ("0.2.100", true), ("0.3.0", true)] {
            let f = Fake()
            off(f, phones: [], telegram: false)
            f.snapshot?.stored?.version = version
            XCTAssertEqual(f.snapshot?.stored?.facts.chat, chat)
            let face = WindowModel.face(WindowInput(snapshot: f.snapshot), lang: .en)
            XCTAssertEqual(face.banner?.action == .pair, !chat)
            let model = AppModel(outside: .init())
            model.snapshot = f.snapshot
            XCTAssertEqual(model.knownWithoutChannel(), !chat)
            let done = SetupScreen.done(.init(state: "off", keepAwake: true, laptop: false,
                                             noChannel: model.knownWithoutChannel(), chat: chat))
            XCTAssertEqual(done.primary?.event, chat ? .turnOn : .pair)
        }
        XCTAssertNil(Finder.supportsChat("not_known"))
    }

    /// The chat offers to connect an iPhone while there is neither an iPhone nor Telegram, until "Not now".
    func testTheChatOffersToConnectAnIPhone() throws {
        let f = Fake()
        off(f, phones: [], telegram: false)
        f.snapshot?.stored?.version = "0.2.88"
        let (model, file) = offering()
        model.take(f.snapshot)
        let banner = try XCTUnwrap(model.face.banner)
        XCTAssertEqual(banner.action, .connectPhone)
        XCTAssertTrue(banner.calm)
        XCTAssertEqual(ChatNotice(model.face).banner, banner, "the chat shows it")

        for (phones, telegram) in [(["Home"], false), ([], true)] as [([String], Bool)] {
            let other = Fake()
            off(other, phones: phones, telegram: telegram)
            other.snapshot?.stored?.version = "0.2.88"
            model.take(other.snapshot)
            XCTAssertNotEqual(model.face.banner?.action, .connectPhone, "\(phones) \(telegram)")
        }
        model.take(f.snapshot)
        XCTAssertEqual(model.face.banner?.action, .connectPhone)
        model.perform(.closePhoneOffer)
        XCTAssertNotEqual(model.face.banner?.action, .connectPhone)
        let again = AppModel(outside: .init(onboardingFile: file))
        again.take(f.snapshot)
        XCTAssertNotEqual(again.face.banner?.action, .connectPhone, "it came back after the app was opened again")
    }

    /// Settings show what is connected, and their buttons open the pairing window on the right page.
    func testSettingsShowWhatIsConnectedAndOpenThePairingWindow() {
        let f = Fake()
        off(f, phones: ["Home"], telegram: true)
        let (model, _) = offering()
        model.take(f.snapshot)
        model.settings(.pane(.channels))
        XCTAssertEqual(model.settings.channels.phones?.map(\.name), ["Home"])
        XCTAssertEqual(model.settings.channels.telegram, true)
        off(f, phones: [], telegram: false)
        model.take(f.snapshot)
        XCTAssertEqual(model.settings.channels.phones, [])
        XCTAssertEqual(model.settings.channels.telegram, false)

        model.settings(.channels(.list))
        XCTAssertTrue(model.pairingWanted)
        model.pairingWanted = false
        model.pairingOpened()
        XCTAssertEqual(model.pairingScreen, .choose)
        // The window is open already.
        model.settings(.channels(.telegram))
        XCTAssertTrue(model.pairingWanted)
        guard case .telegram? = model.pairingScreen else { return XCTFail("\(String(describing: model.pairingScreen))") }
        // What is under way there stays.
        model.settings(.channels(.iphone))
        guard case .telegram? = model.pairingScreen else { return XCTFail("\(String(describing: model.pairingScreen))") }
        model.pairingClosed()
        model.pairingWanted = false

        model.perform(.connectPhone)
        XCTAssertTrue(model.pairingWanted)
        model.pairingOpened()
        XCTAssertNotEqual(model.pairingScreen, .choose, "it opens on the iPhone's page")
        if case .telegram? = model.pairingScreen { XCTFail("Telegram's page") }
        model.pairingClosed()
        // Only once: the next opening is an ordinary one.
        model.pairingOpened()
        XCTAssertEqual(model.pairingScreen, .choose)
        model.pairingClosed()
    }

    /// While a phone or Telegram is being removed, Settings does not start a pairing in the same window.
    func testSettingsStartNoPairingDuringARemoval() {
        for start in [PairingStart.telegram, .iphone] {
            let f = Fake()
            off(f, phones: ["Home"], telegram: true)
            let (model, _) = offering()
            model.take(f.snapshot)
            model.pairingOpened()
            model.channel(.removeBot)
            XCTAssertTrue(model.channelDesk.busy, "its answer is still awaited")
            model.settings(.channels(start))
            XCTAssertTrue(model.pairingWanted, "the window comes to the front")
            XCTAssertEqual(model.pairingScreen, .choose)
            model.pairingClosed()
        }
    }

    func testConnectionPictures() throws {
        _ = NSApplication.shared
        let shots = Screenshots.all.filter { $0.name.contains("iphone-telegram") }
        XCTAssertEqual(shots.count, 2)
        for shot in shots {
            for lang in Lang.allCases {
                for dark in [false, true] {
                    // The real window has a title bar above the tabs.
                    let window = VStack(spacing: 0) {
                        Text(verbatim: "Briglia Settings").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.ink)
                            .frame(maxWidth: .infinity).frame(height: 40)
                        shot.view(lang)
                    }
                    .background(Theme.paper)
                    let size = CGSize(width: shot.size.width, height: shot.size.height + 40)
                    let data = try XCTUnwrap(Screenshots.render(AnyView(window), size: size, dark: dark), shot.name)
                    guard let path = ProcessInfo.processInfo.environment["BRIGLIA_SHOTS"], !path.isEmpty else { continue }
                    let folder = URL(fileURLWithPath: path).appendingPathComponent(lang.rawValue).appendingPathComponent(dark ? "dark" : "light")
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try data.write(to: folder.appendingPathComponent(shot.name + ".png"))
                }
            }
        }
    }

    private func offering() -> (AppModel, URL) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-offer-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let model = AppModel(outside: AppOutside(send: { _, reply in reply(HostReply(code: "ok")) }, cli: { _, _, _ in }, background: { .enabled },
                                                 heldByBriglia: { _ in nil }, power: { _ in }, onboardingFile: file, workspace: { _ in false }))
        model.onboarding.termsAccepted = Onboarding.termsVersion
        model.onboarding.warningAccepted = Onboarding.warningVersion
        model.onboarding.setupCompleted = true
        return (model, file)
    }
}
