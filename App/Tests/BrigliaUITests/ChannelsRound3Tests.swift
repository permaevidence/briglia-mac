import XCTest
import HostKit
@testable import BrigliaUI

/// The channel controls' review, round 3: one test (or more) per finding and note, against the same stand-ins.
extension ChannelsTests {
    static let partialNothingLeft: [String: Any] = ["ok": true, "host_api": 1, "version": "0.2.79", "telegram_configured": false,
                                                    "phones_paired": "not_known", "phone_switch_saved": false, "display": [:] as [String: Any]]

    // MARK: Finding 1: the question asks about the bot saved now, never about its cached handle

    func testTheBotQuestionAsksAboutTheBotSavedNowNotItsCachedHandle() {
        let f = Fake()
        off(f, phones: ["Matteo's iPhone"])
        // The bot was replaced in the full settings before Remove… was pressed: the CLI keeps the old handle for display.
        f.botStored = ["configured": true, "bot_username": "bree_bot", "masked_token": "99999…zzzz"]
        let d = desk(f)
        d.handle(.removeBot)
        XCTAssertEqual(d.screen, .confirmBot(how: .now))
        let words = ChannelPageView.botQuestion(L(.en))
        XCTAssertFalse(words.contains("@"), "no handle is shown as the bot's identity")
        XCTAssertTrue(words.contains("saved in"), "the bot saved now, whichever it is")
        XCTAssertFalse(ChannelPageView.botQuestion(L(.it)).contains("@"))
        // What is confirmed is what was asked: the bot saved now (the one whose token the question holds).
        d.handle(.confirmBot)
        XCTAssertEqual(f.applies.count, 1)
    }

    // MARK: Finding 2: partial stored facts that settle it keep Briglia off

    func testPartialFactsThatShowNothingLeftKeepBrigliaOffAfterAPause() {
        for when in ["status", "discover"] {
            let f = Fake()
            running(f, phones: [("c91f5fde", "Matteo's iPhone")])
            let d = desk(f)
            d.handle(.removeBot)
            d.handle(.confirmBot)
            // Telegram removed elsewhere, the phone app switched off, and the phone count not known.
            if when == "status" { f.botStored = ["configured": false] }
            f.discoveredJSON = Self.partialNothingLeft
            off(f, phones: ["Matteo's iPhone"])
            d.tick()
            XCTAssertTrue(f.applies.isEmpty, when)
            XCTAssertEqual(f.starts, 0, "no Telegram and the phone app off: nothing is left (\(when))")
            XCTAssertEqual(d.screen, .staysOff(removedHere: false), when)
        }
    }

    func testQuittingDuringAPauseWithPartialFactsShowingNothingLeftDoesNotStartBriglia() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        let d = desk(f)
        d.handle(.removeBot)
        d.handle(.confirmBot)
        f.snapshot?.stored = Discovered.decode(try! JSONSerialization.data(withJSONObject: Self.partialNothingLeft))
        XCTAssertNotNil(f.snapshot?.stored)
        XCTAssertNil(f.snapshot?.stored?.phonesPaired)
        d.quitting()
        XCTAssertEqual(f.starts, 0)
    }

    func testTheRuleOnPartialFacts() {
        XCTAssertEqual(ChannelRules.nothingLeft(telegram: false, phones: nil, phoneAppOn: false), true)
        XCTAssertEqual(ChannelRules.nothingLeft(telegram: false, phones: 0, phoneAppOn: nil), true)
        XCTAssertNil(ChannelRules.nothingLeft(telegram: false, phones: nil, phoneAppOn: true), "a phone may be paired")
        XCTAssertNil(ChannelRules.nothingLeft(telegram: nil, phones: 0, phoneAppOn: false), "Telegram not known")
        XCTAssertEqual(ChannelRules.nothingLeft(telegram: nil, phones: 1, phoneAppOn: true), false)
        XCTAssertEqual(ChannelRules.nothingLeft(telegram: true, phones: nil, phoneAppOn: nil), false)
    }

    // MARK: Note: a reset also ends the erase still owed

    func testTheResetAdviceSaysItEndsTheEraseStillOwed() {
        XCTAssertTrue(ChannelPageView.problem("shared_id", nil, l: L(.en)).contains("erase still owed"))
        XCTAssertTrue(ChannelPageView.problem("shared_id", nil, l: L(.it)).contains("cancellazione ancora dovuta"))
    }
}
