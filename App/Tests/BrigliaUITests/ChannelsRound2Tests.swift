import XCTest
import HostKit
@testable import BrigliaUI

/// The channel controls' review, round 2: one test (or more) per finding and note, against the same stand-ins.
extension ChannelsTests {
    // MARK: Finding 1: the bot is known by the masked token read before its question

    func testABotWhoseTokenAloneChangedWhileTheQuestionIsOpenIsNotRemoved() {
        let f = Fake()
        off(f, phones: ["Matteo's iPhone"])
        let d = desk(f)
        d.handle(.removeBot)
        XCTAssertEqual(f.statusReads, 1, "the stored bot is read before the question is shown")
        XCTAssertEqual(d.screen, .confirmBot(how: .now))
        // Replaced in the full settings meanwhile: the CLI keeps the old handle (a display name), the token is new.
        f.botStored = ["configured": true, "bot_username": "bree_bot", "masked_token": "55555…aaaa"]
        d.handle(.confirmBot)
        XCTAssertTrue(f.applies.isEmpty, "the replacement is never removed")
        XCTAssertEqual(d.screen, .failed(code: "bot_changed", message: nil))
    }

    func testTwoUnknownHandlesNeverMakeTwoBotsTheSame() {
        let f = Fake()
        off(f, phones: ["Matteo's iPhone"])
        f.snapshot?.stored?.display.telegramBot = nil
        f.botStored = ["configured": true, "masked_token": "12345…wxyz"]
        let d = desk(f)
        d.handle(.removeBot)
        XCTAssertEqual(d.screen, .confirmBot(how: .now))
        f.botStored = ["configured": true, "masked_token": "67890…abcd"]
        d.handle(.confirmBot)
        XCTAssertTrue(f.applies.isEmpty)
        XCTAssertEqual(d.screen, .failed(code: "bot_changed", message: nil))
    }

    func testABotThatCannotBeReadOrToldApartIsNotAskedAbout() {
        let f = Fake()
        off(f, phones: ["Matteo's iPhone"])
        f.botStored = nil                                                       // no answer
        let d = desk(f)
        d.handle(.removeBot)
        XCTAssertEqual(d.screen, .failed(code: "bot_not_read", message: nil))
        d.handle(.back)
        f.botStored = ["configured": true, "bot_username": "bree_bot", "masked_token": "•••"]   // a token too short to show
        d.handle(.removeBot)
        XCTAssertEqual(d.screen, .failed(code: "bot_not_identified", message: nil))
        XCTAssertTrue(f.applies.isEmpty)
    }

    // MARK: Finding 2: Briglia is turned on again only when a way to talk to it is left

    func testAPauseGivenUpWithNothingLeftKeepsBrigliaOff() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        let d = desk(f)
        d.handle(.removeBot)
        d.handle(.confirmBot)
        XCTAssertEqual(f.stops.count, 1)
        // While it turned off, another change removed Telegram and switched the phone app off.
        f.botStored = ["configured": false]
        f.discoveredTelegram = false
        f.discovered = (1, false)
        off(f, phones: ["Matteo's iPhone"])
        d.tick()
        XCTAssertTrue(f.applies.isEmpty)
        XCTAssertEqual(f.starts, 0, "nothing to talk to it through: it stays off")
        XCTAssertEqual(d.screen, .staysOff(removedHere: false))
        d.handle(.back)
        XCTAssertEqual(d.screen, .list)
    }

    func testStoredFactsThatShowTheBotGoneAndNothingElseKeepBrigliaOff() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        let d = desk(f)
        d.handle(.removeBot)
        d.handle(.confirmBot)
        // The bot is still the one asked about when read, then gone, with the phone app off, when the facts are read.
        f.discoveredTelegram = false
        f.discovered = (1, false)
        off(f, phones: ["Matteo's iPhone"])
        d.tick()
        XCTAssertTrue(f.applies.isEmpty)
        XCTAssertEqual(f.starts, 0)
        XCTAssertEqual(d.screen, .staysOff(removedHere: false), "never said as 'Telegram was kept'")
    }

    func testAPauseWhoseRemovalLeftNothingKeepsBrigliaOff() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        f.applyAnswer = { _ in
            // The phone was unpaired elsewhere as the bot went.
            f.discoveredTelegram = false
            f.discovered = (0, true)
            return ["ok": true, "applied": ["telegram"]]
        }
        let d = desk(f)
        d.handle(.removeBot)
        d.handle(.confirmBot)
        off(f, phones: ["Matteo's iPhone"])
        d.tick()
        XCTAssertEqual(f.applies.count, 1)
        XCTAssertEqual(f.starts, 0)
        XCTAssertEqual(d.screen, .staysOff(removedHere: true))
    }

    func testQuittingDuringAPauseWithNothingLeftDoesNotStartBriglia() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        let d = desk(f)
        d.handle(.removeBot)
        d.handle(.confirmBot)
        // What the starter last read: no Telegram, no phone.
        f.snapshot?.stored = Screenshots.stored(telegram: false, phones: [])
        d.quitting()
        XCTAssertEqual(f.starts, 0)
        XCTAssertFalse(d.busy)
    }

    // MARK: Finding 3: a phone whose id another phone's name could match

    func testAPhoneWhoseIdIsAnotherPhonesNameIsNotRemovedHere() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone"), ("ab12cd34", "C91F5FDE")])
        let d = desk(f)
        XCTAssertEqual(d.list.phones?.map(\.shared), [true, false], "its id is the other phone's name (without case)")
        d.handle(.removePhone(id: "c91f5fde"))
        XCTAssertEqual(d.screen, .list)
        // On the list read right before the removal, too.
        running(f, phones: [("c91f5fde", "Matteo's iPhone"), ("ab12cd34", "iPad")])
        f.now += ChannelDesk.readEvery
        d.tick()
        d.handle(.removePhone(id: "c91f5fde"))
        XCTAssertEqual(d.screen, .confirmPhone(phone: .init(id: "c91f5fde", name: "Matteo's iPhone", pairedAt: 1_796_800_000), turnOff: false, erase: false))
        f.phoneAnswers["status"] = { _ in Self.phoneStatus([("c91f5fde", "Matteo's iPhone"), ("ab12cd34", "c91f5fde")]) }
        d.handle(.confirmPhone)
        XCTAssertTrue(f.unpairs().isEmpty, "the other phone is never reached by this id")
        XCTAssertEqual(d.screen, .failed(code: "shared_id", message: nil))
    }

    // MARK: Note: the Off after a removal needs the list, or the stored facts, to say nothing is left

    func testAReplyWithoutItsListTurnsBrigliaOffOnlyOnTheStoredFacts() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")], telegram: false)
        f.phoneAnswers["unpair"] = { _ in ["ok": true, "code": "removed"] }
        f.discovered = nil                                                      // the stored facts cannot be read
        let d = desk(f)
        d.handle(.removePhone(id: "c91f5fde"))
        d.handle(.confirmPhone)
        XCTAssertEqual(f.unpairs().count, 1)
        XCTAssertTrue(f.stops.isEmpty, "what is left is not known: never turned off on the earlier decision")
        XCTAssertEqual(d.screen, .done(.phoneRemoved(name: "Matteo's iPhone", erase: false, turningOff: false)))
    }
}
