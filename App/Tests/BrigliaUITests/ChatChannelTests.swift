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
}
