import XCTest
import HostKit
@testable import BrigliaUI

/// The channel controls' review, round 1: one test (or more) per finding and note, against the same stand-ins.
extension ChannelsTests {
    // MARK: Finding 1: the bot's question is bound to the bot, the installation and the instance it showed

    func testABotReplacedWhileTheQuestionIsOpenIsNotRemoved() {
        let f = Fake()
        off(f, phones: ["Matteo's iPhone"])
        let d = desk(f)
        d.handle(.removeBot)
        XCTAssertEqual(d.screen, .confirmBot(how: .now))
        // Changed in the full settings meanwhile: the stored bot is another one.
        f.botStored = ["configured": true, "bot_username": "other_bot", "masked_token": "9999…zzzz"]
        d.handle(.confirmBot)
        XCTAssertTrue(f.applies.isEmpty, "the other bot is never removed")
        XCTAssertEqual(d.screen, .failed(code: "bot_changed", message: nil))
    }

    func testABotWhoseListedHandleChangedSendsTheQuestionBackToTheList() {
        let f = Fake()
        off(f, phones: ["Matteo's iPhone"])
        let d = desk(f)
        d.handle(.removeBot)
        let reads = f.statusReads
        f.snapshot?.stored?.display.telegramBot = "@other_bot"
        d.handle(.confirmBot)
        XCTAssertEqual(d.screen, .list)
        XCTAssertEqual(f.statusReads, reads, "nothing asked, nothing removed")
        XCTAssertTrue(f.applies.isEmpty)
    }

    func testABotReplacedDuringThePauseIsNotRemovedAndBrigliaStartsAgain() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        let d = desk(f)
        d.handle(.removeBot)
        d.handle(.confirmBot)
        XCTAssertEqual(f.stops.count, 1)
        // While it was turning off, another bot was saved (its masked token differs).
        f.botStored = ["configured": true, "bot_username": "bree_bot", "masked_token": "5555…aaaa"]
        off(f, phones: ["Matteo's iPhone"])
        d.tick()
        XCTAssertTrue(f.applies.isEmpty)
        XCTAssertEqual(f.starts, 1, "on again: nothing was removed")
        XCTAssertEqual(d.screen, .failed(code: "bot_changed_on_again", message: nil))
    }

    func testAnotherRunningInstanceThanTheQuestionsSendsItBack() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        let d = desk(f)
        d.handle(.removeBot)
        let reads = f.statusReads
        f.snapshot?.owner?.instanceID = "i2"
        d.handle(.confirmBot)
        XCTAssertEqual(d.screen, .list)
        XCTAssertEqual(f.statusReads, reads, "sent back by the question's own evidence, before anything is read")
        XCTAssertTrue(f.stops.isEmpty, "nothing stopped for a question about another instance")
    }

    // MARK: Finding 2: during a pause, the bot is removed only while it is not the last way, from the stored facts

    func testABotThatBecameTheLastWayDuringAPauseIsKept() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        let d = desk(f)
        d.handle(.removeBot)
        XCTAssertEqual(d.screen, .confirmBot(how: .pause))
        d.handle(.confirmBot)
        // The phone was unpaired elsewhere meanwhile: the stored facts now say no phone.
        f.discovered = (0, true)
        off(f, phones: [])
        d.tick()
        XCTAssertEqual(f.discovers, 1, "the stored facts read right before the removal")
        XCTAssertTrue(f.applies.isEmpty, "the last way is kept")
        XCTAssertEqual(f.starts, 1)
        XCTAssertEqual(d.screen, .failed(code: "now_last_on_again", message: nil))
        // Facts that cannot be read keep it too.
        d.handle(.back)
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        d.tick()
        d.handle(.removeBot)
        d.handle(.confirmBot)
        f.discovered = nil
        off(f, phones: ["Matteo's iPhone"])
        d.tick()
        XCTAssertTrue(f.applies.isEmpty)
    }

    // MARK: Finding 3: the erase switch belongs to one question

    func testTheEraseSwitchIsEachQuestionsOwn() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone"), ("ab12cd34", "iPad")])
        f.phoneAnswers["unpair"] = { _ in ["ok": true, "code": "removed"] }
        let d = desk(f)
        d.handle(.removePhone(id: "c91f5fde"))
        d.handle(.setErase(true))
        d.handle(.back)
        d.handle(.removePhone(id: "ab12cd34"))
        guard case .confirmPhone(_, _, let erase, _) = d.screen else { return XCTFail("no question") }
        XCTAssertFalse(erase, "off for every new question")
        d.handle(.confirmPhone)
        XCTAssertEqual(f.unpairs().first?["erase"] as? Bool, false)
    }

    // MARK: Finding 4: what is left is decided on the CLI's answer

    func testAPlainRemovalThatLeftNoWayAsksInsteadOfTurningOff() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone"), ("ab12cd34", "iPad")], telegram: false)
        // The other phone went at the same moment: the CLI's answer lists none left.
        f.phoneAnswers["unpair"] = { _ in ["ok": true, "code": "removed", "status": Self.phoneStatus([])["status"]!] }
        let d = desk(f)
        d.handle(.removePhone(id: "c91f5fde"))
        XCTAssertEqual(d.screen, .confirmPhone(phone: .init(id: "c91f5fde", name: "Matteo's iPhone", pairedAt: 1_796_800_000), turnOff: false, erase: false))
        d.handle(.confirmPhone)
        XCTAssertEqual(d.screen, .noWayLeft(phone: "Matteo's iPhone"))
        XCTAssertTrue(f.stops.isEmpty, "never turned off unasked")
        d.handle(.turnOff)
        XCTAssertEqual(f.stops.first?.instance, "i1")
        XCTAssertEqual(f.stops.first?.confirmed, true)
    }

    func testAConfirmedTurnOffIsNotDoneWhenAWayWasAddedMeanwhile() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")], telegram: false)
        // A second phone was paired at the same moment: the CLI's answer lists one left.
        f.phoneAnswers["unpair"] = { _ in ["ok": true, "code": "removed", "status": Self.phoneStatus([("ab12cd34", "iPad")])["status"]!] }
        let d = desk(f)
        d.handle(.removePhone(id: "c91f5fde"))
        d.handle(.confirmPhone)
        XCTAssertTrue(f.stops.isEmpty, "a way is left: Briglia stays on")
        XCTAssertEqual(d.screen, .done(.phoneRemoved(name: "Matteo's iPhone", erase: false, turningOff: false)))
    }

    // MARK: Finding 5: a short id shared by two phones

    func testAPhoneWhoseShortIdIsSharedIsNotRemovedHere() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone"), ("c91f5fde", "iPad")])
        let d = desk(f)
        XCTAssertEqual(d.list.phones?.map(\.shared), [true, true])
        d.handle(.removePhone(id: "c91f5fde"))
        XCTAssertEqual(d.screen, .list)
        XCTAssertTrue(f.unpairs().isEmpty)
    }

    func testTheConfirmedPhoneMustBeTheOneStillListed() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone"), ("ab12cd34", "iPad")])
        let d = desk(f)
        d.handle(.removePhone(id: "c91f5fde"))
        // Meanwhile that phone went, and another one now has the same short id.
        f.phoneAnswers["status"] = { _ in Self.phoneStatus([("c91f5fde", "Work iPhone"), ("ab12cd34", "iPad")]) }
        d.handle(.confirmPhone)
        XCTAssertTrue(f.unpairs().isEmpty, "another phone is never removed")
        XCTAssertEqual(d.screen, .failed(code: "gone", message: nil))
    }

    // MARK: Notes

    func testQuittingDuringAPauseWithdrawsAnOffThatIsStillPending() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        let d = desk(f)
        d.handle(.removeBot)
        d.handle(.confirmBot)
        f.snapshot?.pending = .init(id: "op-7", kind: "stop", phase: "waiting", whenIdle: true, cancelling: false, decision: nil, unanswered: 0)
        d.quitting()
        XCTAssertEqual(f.cancels, ["op-7"], "a Start would do nothing while it is pending")
        XCTAssertEqual(f.starts, 1)
    }

    func testRecordsOrALeaseThatCannotBeReadAreNeverOff() {
        let f = Fake()
        off(f, phones: ["Matteo's iPhone"])
        f.snapshot?.recordsReadable = false
        XCTAssertEqual(desk(f).list.running, .changing)
        off(f, phones: ["Matteo's iPhone"])
        f.snapshot?.leaseNotKnown = true
        let d = desk(f)
        XCTAssertEqual(d.list.running, .changing)
        d.handle(.removeBot)
        XCTAssertEqual(d.screen, .list, "no removal on a state that is not known")
    }

    func testTheOffLimitIsCheckedBeforeALateOff() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        let d = desk(f)
        d.handle(.removeBot)
        d.handle(.confirmBot)
        f.now += ChannelDesk.offLimit
        off(f, phones: ["Matteo's iPhone"])
        d.tick()
        XCTAssertTrue(f.applies.isEmpty, "seen off only after the limit: given up")
        XCTAssertEqual(f.starts, 1)
        XCTAssertEqual(d.screen, .failed(code: "did_not_stop_on_again", message: nil))
    }

    func testALostBotRemovalReplyIsSaidAsNotKnown() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        f.applyAnswer = { _ in nil }
        let d = desk(f)
        d.handle(.removeBot)
        d.handle(.confirmBot)
        off(f, phones: ["Matteo's iPhone"])
        d.tick()
        XCTAssertEqual(d.screen, .failed(code: "bot_unknown_on_again", message: nil))
        XCTAssertTrue(ChannelPageView.problem("bot_unknown_on_again", nil, l: L(.en)).contains("did not say whether the bot was removed"))
    }
}
