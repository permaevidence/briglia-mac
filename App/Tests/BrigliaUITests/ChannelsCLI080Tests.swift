import XCTest
import HostKit
@testable import BrigliaUI

extension ChannelsTests {
    private var homePairing: String { "097ecf6ab314582d7f5038ad1e45b2c9" }
    private var workPairing: String { "e168df02b3c095784fb627a19e483dac" }
    private var home: ChannelList.Phone {
        .init(id: "aa11bb22", name: "Home", pairedAt: 1_796_800_000, pairing: homePairing)
    }

    private func listPhones(_ f: Fake, _ phones: [(String, String)], pairings: [Any?], telegram: Bool = true, checked: Bool = true) {
        running(f, phones: phones, telegram: telegram)
        if checked { f.snapshot?.owner?.capabilities = ["unpair_checked"] }
        f.phoneAnswers["status"] = { _ in Self.phoneStatus(phones, pairings: pairings) }
    }

    private func remove(_ f: Fake, checked: Bool = true, last: Bool = false, reply: [String: Any]?) -> ChannelDesk {
        listPhones(f, [("aa11bb22", "Home")], pairings: [homePairing], telegram: !last, checked: checked)
        f.phoneAnswers[checked ? "unpair_checked" : "unpair"] = { _ in reply }
        let d = desk(f)
        d.handle(.removePhone(id: "aa11bb22", pairing: homePairing))
        XCTAssertEqual(d.screen, .confirmPhone(phone: home, turnOff: last, erase: false))
        d.handle(.setErase(true))
        d.handle(.confirmPhone)
        return d
    }

    private func removals(_ f: Fake) -> [[String: Any]] {
        f.phoneCalls.filter { $0["action"] as? String != "status" }
    }

    private func checkedRemoval(keep: Bool) -> [String: Any] {
        ["action": "unpair_checked", "pairing": homePairing, "erase": true, "keep_a_way": keep]
    }

    func testOnlyTheListedLowercaseHexPairingCanBeConfirmedAndRemoved() {
        for value in [nil, NSNull(), 1234, "", homePairing.uppercased(), String(homePairing.dropLast()), homePairing + "0",
                      String(repeating: "g", count: 32)] as [Any?] {
            let f = Fake()
            listPhones(f, [("aa11bb22", "Home")], pairings: [value])
            let d = desk(f)
            XCTAssertTrue(d.list.checksPairings)
            XCTAssertNil(d.list.phones?.first?.pairing)
            d.handle(.removePhone(id: "aa11bb22"))
            d.handle(.confirmPhone)
            XCTAssertEqual(d.screen, .failed(code: "briglia_changed", message: nil))
            XCTAssertTrue(removals(f).isEmpty)
        }
    }

    func testAReplacedOrMissingPairingAtConfirmationNeverRemovesThePhone() {
        for replacement in [workPairing, nil] as [String?] {
            let f = Fake()
            let phones = [("aa11bb22", "Home")]
            listPhones(f, phones, pairings: [homePairing])
            let d = desk(f)
            XCTAssertEqual(d.list.phones, [home])
            d.handle(.removePhone(id: "aa11bb22", pairing: homePairing))
            d.handle(.setErase(true))
            XCTAssertEqual(d.screen, .confirmPhone(phone: home, turnOff: false, erase: true))
            f.phoneAnswers["status"] = { _ in Self.phoneStatus(phones, pairings: [replacement]) }
            d.handle(.confirmPhone)
            XCTAssertEqual(d.screen, .failed(code: replacement == nil ? "briglia_changed" : "gone", message: nil))
            XCTAssertTrue(removals(f).isEmpty)
        }
    }

    func testASharedShortIDIsRemovedByTheSelectedRowsPairing() {
        let f = Fake()
        listPhones(f, [("aa11bb22", "Work"), ("aa11bb22", "Home")], pairings: [workPairing, homePairing])
        let d = desk(f)
        XCTAssertEqual(d.list.phones?.map(\.shared), [true, true])
        d.handle(.removePhone(id: "aa11bb22", pairing: homePairing))
        var selected = home
        selected.shared = true
        XCTAssertEqual(d.screen, .confirmPhone(phone: selected, turnOff: false, erase: false))
        var reply = Self.phoneStatus([("aa11bb22", "Work")], pairings: [workPairing])
        reply["checked"] = true
        f.phoneAnswers["unpair_checked"] = { _ in reply }
        d.handle(.setErase(true))
        d.handle(.confirmPhone)
        assertCLIRequests(removals(f), [checkedRemoval(keep: true)])
        XCTAssertEqual(d.screen, .done(.phoneRemoved(name: "Home", erase: true, turningOff: false)))
    }

    func testACheckedRemovalAsksToKeepAWay() {
        let f = Fake()
        var reply = Self.phoneStatus([])
        reply["checked"] = true
        let d = remove(f, reply: reply)
        assertCLIRequests(removals(f), [checkedRemoval(keep: true)])
        XCTAssertEqual(d.screen, .done(.phoneRemoved(name: "Home", erase: true, turningOff: false)))
        XCTAssertTrue(f.stops.isEmpty)
    }

    func testAConfirmedLastWayRemovalDoesNotAskToKeepAWay() {
        for added in [false, true] {
            let f = Fake()
            var reply = Self.phoneStatus(added ? [("cc33dd44", "Work")] : [])
            reply["checked"] = true
            let d = remove(f, last: true, reply: reply)
            assertCLIRequests(removals(f), [checkedRemoval(keep: false)])
            XCTAssertEqual(d.screen, .done(.phoneRemoved(name: "Home", erase: true, turningOff: !added)))
            XCTAssertEqual(f.stops.count, added ? 0 : 1)
        }
    }

    func testATurnOffConfirmationStillAppliesWhenTheFreshListGainsAPhone() {
        let f = Fake()
        listPhones(f, [("aa11bb22", "Home")], pairings: [homePairing], telegram: false)
        let d = desk(f)
        d.handle(.removePhone(id: "aa11bb22", pairing: homePairing))
        d.handle(.setErase(true))
        XCTAssertEqual(d.screen, .confirmPhone(phone: home, turnOff: true, erase: true))
        let work = ("cc33dd44", "Work")
        listPhones(f, [("aa11bb22", "Home"), work], pairings: [homePairing, workPairing], telegram: false)
        var reply = Self.phoneStatus([work], pairings: [workPairing])
        reply["checked"] = true
        f.phoneAnswers["unpair_checked"] = { _ in reply }
        d.handle(.confirmPhone)
        assertCLIRequests(removals(f), [checkedRemoval(keep: false)])
        XCTAssertEqual(d.screen, .done(.phoneRemoved(name: "Home", erase: true, turningOff: false)))
        XCTAssertTrue(f.stops.isEmpty)
    }

    func testLastWayIsAskedAgainWithTheTurnOffConfirmation() {
        let f = Fake()
        let d = remove(f, reply: ["checked": true, "ok": false, "code": "last_way"])
        assertCLIRequests(removals(f), [checkedRemoval(keep: true)])
        XCTAssertEqual(d.screen, .confirmPhone(phone: home, turnOff: true, erase: true, cliLast: true))
        XCTAssertTrue(f.stops.isEmpty)
        XCTAssertFalse(d.busy)
        f.snapshot?.owner?.telegram = false
        var reply = Self.phoneStatus([])
        reply["checked"] = true
        f.phoneAnswers["unpair_checked"] = { _ in reply }
        d.handle(.confirmPhone)
        assertCLIRequests(removals(f), [checkedRemoval(keep: true), checkedRemoval(keep: false)])
        XCTAssertEqual(f.stops.first?.confirmed, true)
    }

    func testLastWayForAPhoneIsConfirmedOnceEvenWhenTheListStillShowsAnotherPhone() {
        let f = Fake()
        listPhones(f, [("aa11bb22", "Home"), ("cc33dd44", "Work")], pairings: [homePairing, workPairing], telegram: false)
        let d = desk(f)
        var removed = Self.phoneStatus([("cc33dd44", "Work")], pairings: [workPairing])
        removed["checked"] = true
        f.phoneAnswers["unpair_checked"] = { body in
            if body["keep_a_way"] as? Bool == true { return ["ok": false, "checked": true, "code": "last_way"] }
            return removed
        }
        d.handle(.removePhone(id: "aa11bb22", pairing: homePairing))
        d.handle(.setErase(true))
        d.handle(.confirmPhone)
        XCTAssertEqual(d.screen, .confirmPhone(phone: home, turnOff: true, erase: true, cliLast: true))
        XCTAssertEqual(ChannelRules.lastAfterRemovingPhone(d.list), false)
        d.handle(.confirmPhone)
        assertCLIRequests(removals(f), [checkedRemoval(keep: true), checkedRemoval(keep: false)])
        XCTAssertEqual(d.screen, .done(.phoneRemoved(name: "Home", erase: true, turningOff: false)))
        XCTAssertTrue(f.stops.isEmpty)
    }

    func testGoneAndUnavailableExplainWhyNothingWasRemoved() {
        for code in ["gone", "unavailable"] {
            let f = Fake()
            let d = remove(f, reply: ["ok": false, "checked": true, "code": code, "message": "refused"])
            XCTAssertEqual(d.screen, .failed(code: code, message: nil))
            assertCLIRequests(removals(f), [checkedRemoval(keep: true)])
            XCTAssertTrue(f.stops.isEmpty)
        }
        XCTAssertTrue(ChannelPageView.problem("unavailable", nil, l: L(.en)).contains("phone app is off"))
        XCTAssertTrue(ChannelPageView.problem("unavailable", nil, l: L(.it)).contains("è spenta"))
    }

    func testAnAnswerWithoutTheCheckedMarkRemovedNothingAndIsNotResentPlain() {
        for mark in [nil, false, "true", 1] as [Any?] {
            let f = Fake()
            var reply = Self.phoneStatus([])
            reply["checked"] = mark
            let d = remove(f, last: true, reply: reply)
            assertCLIRequests(removals(f), [checkedRemoval(keep: false)])
            XCTAssertEqual(d.screen, .failed(code: "briglia_changed", message: nil))
            XCTAssertTrue(f.stops.isEmpty)
        }
        XCTAssertTrue(ChannelPageView.problem("briglia_changed", nil, l: L(.en)).contains("Nothing was removed"))
        XCTAssertTrue(ChannelPageView.problem("briglia_changed", nil, l: L(.it)).contains("Non è stato rimosso nulla"))
    }

    func testWithoutTheCapabilityThePlainUnpairIsSentAsToday() {
        let f = Fake()
        f.statusCapabilities = ["unpair_checked"]
        let d = remove(f, checked: false, reply: Self.phoneStatus([]))
        assertCLIRequests(removals(f), [["action": "unpair", "phone": "aa11bb22", "erase": true]])
        XCTAssertEqual(d.screen, .done(.phoneRemoved(name: "Home", erase: true, turningOff: false)))
    }

    /// The earlier reads say the opposite of the one that checks the mask with Briglia off.
    private func removeBot(_ f: Fake, how: BotRemoval, guarded: Bool) -> ChannelDesk {
        if how == .now { off(f, phones: []) }
        else { running(f, phones: how == .pause ? [("aa11bb22", "Home")] : []) }
        f.botStored = ["configured": true, "bot_username": "bree_bot", "masked_token": "12345…abcd"]
        let guards = ["telegram_remove"]
        f.statusCapabilities = guarded ? nil : guards
        let d = desk(f)
        d.handle(.removeBot)
        XCTAssertEqual(d.screen, .confirmBot(how: how))
        if how == .now { f.statusCapabilities = guarded ? guards : nil }
        d.handle(.confirmBot)
        if how != .now {
            XCTAssertTrue(f.botCalls.isEmpty)
            off(f, phones: how == .pause ? ["Home"] : [])
            f.statusCapabilities = guarded ? guards : nil
            d.tick()
        }
        return d
    }

    private func assertTelegramRemove(_ f: Fake, keep: [Bool], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(f.botCalls.map(\.operation), Array(repeating: "telegram-remove", count: keep.count), file: file, line: line)
        assertCLIRequests(f.botCalls.map(\.body), keep.map { ["expect_masked_token": "12345…abcd", "keep_a_way": $0] }, file: file, line: line)
        XCTAssertTrue(f.applies.isEmpty, file: file, line: line)
    }

    func testTelegramRemoveCarriesTheConfirmedMaskAndKeepsAWayOnlyForAPause() {
        for how in [BotRemoval.now, .pause, .turnOff] {
            let f = Fake()
            let d = removeBot(f, how: how, guarded: true)
            assertTelegramRemove(f, keep: [how == .pause])
            XCTAssertEqual(d.screen, .done(.botRemoved(startingAgain: how == .pause, off: how == .turnOff)))
            XCTAssertEqual(f.starts, how == .pause ? 1 : 0)
        }
    }

    func testBotChangedOnAPauseTurnsBrigliaOnAgainAndSaysTheBotChanged() {
        for how in [BotRemoval.now, .pause, .turnOff] {
            let f = Fake()
            f.applyAnswer = { _ in ["ok": false, "error": ["code": "bot_changed", "message": "changed"]] }
            let d = removeBot(f, how: how, guarded: true)
            XCTAssertEqual(d.screen, .failed(code: how == .pause ? "bot_changed_on_again" : "bot_changed", message: nil))
            assertTelegramRemove(f, keep: [how == .pause])
            XCTAssertEqual(f.starts, how == .pause ? 1 : 0)
        }
    }

    func testLastWayOnAPauseKeepsTheBotAndTurnsBrigliaOnAgain() {
        let f = Fake()
        f.applyAnswer = { _ in
            f.discovered = (0, true)
            return ["ok": false, "error": ["code": "last_way", "message": "kept"]]
        }
        let d = removeBot(f, how: .pause, guarded: true)
        XCTAssertEqual(d.screen, .failed(code: "now_last_on_again", message: nil))
        assertTelegramRemove(f, keep: [true])
        XCTAssertEqual(f.starts, 1)
    }

    private func restartAfterLastWay(_ f: Fake) -> ChannelDesk {
        f.applyAnswer = { _ in ["ok": false, "error": ["code": "last_way"]] }
        let d = removeBot(f, how: .pause, guarded: true)
        XCTAssertEqual(d.screen, .failed(code: "now_last_on_again", message: nil))
        XCTAssertEqual(f.starts, 1)
        running(f, phones: [("aa11bb22", "Home")])
        f.snapshot?.owner?.instanceID = "restarted"
        d.tick()
        XCTAssertEqual(ChannelRules.lastAfterRemovingBot(d.list), false)
        XCTAssertEqual(d.screen, .confirmBot(how: .turnOff))
        return d
    }

    func testLastWayOnAPauseOffersTurnOffEvenWhenTheListStillCountsAPhone() {
        let f = Fake()
        let d = restartAfterLastWay(f)
        f.applyAnswer = { _ in ["ok": true] }
        d.handle(.confirmBot)
        XCTAssertEqual(f.stops.map(\.confirmed), [false, true])
        XCTAssertEqual(f.stops.last?.instance, "restarted")
        off(f, phones: ["Home"])
        d.tick()
        assertTelegramRemove(f, keep: [true, false])
        XCTAssertEqual(d.screen, .done(.botRemoved(startingAgain: false, off: true)))
        XCTAssertEqual(f.starts, 1)
    }

    func testReturningToTheListDuringRestartKeepsLastWayOnlyForThatBot() {
        for changed in [false, true] {
            let f = Fake()
            f.applyAnswer = { _ in ["ok": false, "error": ["code": "last_way"]] }
            let d = removeBot(f, how: .pause, guarded: true)
            d.handle(.back)
            running(f, phones: [("aa11bb22", "Home")])
            if changed { f.botStored?["masked_token"] = "99999…xyz0" }
            d.tick()
            d.handle(.removeBot)
            XCTAssertEqual(d.screen, .confirmBot(how: changed ? .pause : .turnOff))
            assertTelegramRemove(f, keep: [true])
        }
    }

    func testTheTurnOffQuestionAfterLastWayStillChecksTheInstallationInstanceAndMask() {
        for change in ["installation", "instance", "mask"] {
            let f = Fake()
            let d = restartAfterLastWay(f)
            switch change {
            case "installation": f.snapshot?.adoption?.dataRoot = "/tmp/another-test-installation"
            case "instance": f.snapshot?.owner?.instanceID = "another"
            default: f.botStored?["masked_token"] = "99999…xyz0"
            }
            d.handle(.confirmBot)
            XCTAssertEqual(d.screen, change == "mask" ? .failed(code: "bot_changed", message: nil) : .list)
            XCTAssertEqual(f.stops.count, 1)
            assertTelegramRemove(f, keep: [true])
        }
    }

    func testTelegramRemoveRefusedByAnOlderCLIOrUnansweredNeverFallsBackToApply() {
        for lost in [false, true] {
            let f = Fake()
            f.applyAnswer = { _ in lost ? nil : ["ok": false, "error": ["code": "unknown_verb"]] }
            let d = removeBot(f, how: .now, guarded: true)
            XCTAssertEqual(d.screen, .failed(code: lost ? "bot_unknown" : "bot_not_removed", message: nil))
            assertTelegramRemove(f, keep: [false])
        }
    }

    func testWithoutTelegramRemoveTheApplyBodyIsUnchanged() {
        for how in [BotRemoval.now, .pause, .turnOff] {
            let f = Fake()
            _ = removeBot(f, how: how, guarded: false)
            XCTAssertEqual(f.botCalls.map(\.operation), ["apply"])
            assertCLIRequests(f.applies, [["telegram": ["remove": true]]])
        }
    }
}
