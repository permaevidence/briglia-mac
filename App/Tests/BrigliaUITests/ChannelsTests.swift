import XCTest
import HostKit
@testable import BrigliaUI

/// Design §6.5: what Briglia talks through, after setup. Against a stand-in for the starter, the running Briglia's socket
/// and `setup-api` (no Briglia runs; ids and names are made up).
@MainActor
final class ChannelsTests: XCTestCase {
    final class Fake {
        var snapshot: Snapshot?
        var phoneCalls: [[String: Any]] = []
        /// By action; nil answer: the reply is lost.
        var phoneAnswers: [String: ([String: Any]) -> [String: Any]?] = [:]
        var holdPhone: Set<String> = []
        var heldPhone: [(action: [String: Any], reply: ([String: Any]?) -> Void)] = []
        var botCalls: [(operation: String, body: [String: Any])] = []
        var applies: [[String: Any]] { botCalls.filter { $0.operation == "apply" }.map(\.body) }
        var applyAnswer: ([String: Any]) -> [String: Any]? = { _ in ["ok": true, "applied": ["telegram"]] }
        var stops: [(instance: String?, confirmed: Bool)] = []
        var starts = 0
        var cancels: [String] = []
        var now = 1000
        /// `setup-api status`'s Telegram section (nil: no answer), and `setup-api discover`'s stored facts.
        var botStored: [String: Any]? = ["configured": true, "bot_username": "bree_bot", "masked_token": "1234…wxyz"]
        var discovered: (phones: Int, switchOn: Bool)? = (1, true)
        /// `setup-api discover`'s Telegram fact (nil: not reported).
        var discoveredTelegram: Bool? = true
        /// `setup-api discover`'s whole reply, when a test gives it (then the two above are not used).
        var discoveredJSON: [String: Any]?
        var statusReads = 0
        var statusCapabilities: [String]?
        var discovers = 0
        func unpairs() -> [[String: Any]] { phoneCalls.filter { $0["action"] as? String == "unpair" } }
    }

    static func phoneStatus(_ phones: [(String, String)], eraseOwed: Int = 0, pairings: [Any?] = []) -> [String: Any] {
        let rows = phones.enumerated().map { index, phone in
            var row: [String: Any] = ["id": phone.0, "name": phone.1, "paired_at": 1_796_800_000]
            if pairings.indices.contains(index) { row["pairing"] = pairings[index] }
            return row
        }
        return ["ok": true, "status": ["known": true, "erase_owed": eraseOwed, "phones": rows] as [String: Any]]
    }

    func desk(_ f: Fake) -> ChannelDesk {
        let d = ChannelDesk(port: .init(
            snapshot: { f.snapshot },
            phone: { action, _, then in
                f.phoneCalls.append(action)
                let a = action["action"] as? String ?? ""
                if f.holdPhone.contains(a) { return f.heldPhone.append((action, then)) }
                then(f.phoneAnswers[a]?(action) ?? nil)
            },
            apply: { body, operation, then in
                f.botCalls.append((operation, body))
                if operation == "apply" {
                    assertCLIRequests([body], [["telegram": ["remove": true]]])
                } else {
                    XCTAssertEqual(operation, "telegram-remove")
                    XCTAssertTrue(f.statusCapabilities?.contains("telegram_remove") == true)
                }
                then(f.applyAnswer(body))
            },
            status: { then in
                f.statusReads += 1
                then(f.botStored.map { bot in
                    var status: [String: Any] = ["ok": true, "telegram": bot]
                    status["capabilities"] = f.statusCapabilities
                    return status
                })
            },
            discover: { then in
                f.discovers += 1
                if let json = f.discoveredJSON {
                    return then((try? JSONSerialization.data(withJSONObject: json)).flatMap(Discovered.decode))
                }
                guard let d = f.discovered else { return then(nil) }
                var json: [String: Any] = ["ok": true, "host_api": 1, "version": "0.2.79",
                                           "phones_paired": d.phones, "phone_switch_saved": d.switchOn, "display": [:] as [String: Any]]
                if let telegram = f.discoveredTelegram { json["telegram_configured"] = telegram }
                then((try? JSONSerialization.data(withJSONObject: json)).flatMap(Discovered.decode))
            },
            cancel: { f.cancels.append($0) },
            stop: { f.stops.append(($0, $1)) },
            start: { f.starts += 1 },
            now: { f.now }))
        d.visible = true
        return d
    }

    /// Briglia runs here (own child), with these phones and Telegram as said.
    func running(_ f: Fake, phones: [(String, String)], telegram: Bool = true, task: Bool = false, own: Bool = true) {
        f.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(kind: own ? "host" : "terminal_chat", task: task, telegram: telegram,
                                                                                 phones: phones.map(\.1)), own: own)
        f.phoneAnswers["status"] = { _ in Self.phoneStatus(phones) }
    }

    func off(_ f: Fake, phones: [String], telegram: Bool = true) {
        f.snapshot = Screenshots.snap(view: "off", desired: "stopped") { $0.stored = Screenshots.stored(telegram: telegram, phones: phones) }
    }

    // MARK: the list

    func testTheListShowsEachPhoneAndTheBot() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone"), ("ab12cd34", "iPad")])
        let d = desk(f)
        XCTAssertEqual(d.list.phones?.map(\.name), ["Matteo's iPhone", "iPad"])
        XCTAssertEqual(d.list.phones?.map(\.id), ["c91f5fde", "ab12cd34"], "ids from the running Briglia's own list")
        XCTAssertEqual(d.list.bot, "@bree_bot")
        XCTAssertEqual(d.list.running, .own(instance: "i1"))
        XCTAssertTrue(ChannelsPage(list: d.list).shown)
    }

    /// Off: the stored names only, no ids, so no phone can be removed here (the running Briglia removes phones).
    func testWhenOffPhonesAreListedButCannotBeRemoved() {
        let f = Fake()
        off(f, phones: ["Matteo's iPhone"])
        let d = desk(f)
        XCTAssertEqual(d.list.running, .off)
        XCTAssertEqual(d.list.phones, [.init(id: nil, name: "Matteo's iPhone")])
        d.handle(.removePhone(id: "c91f5fde"))
        XCTAssertEqual(d.screen, .list)
        XCTAssertTrue(f.phoneCalls.isEmpty, "nothing asked of a Briglia that does not run")
    }

    /// No channel known: B4's first choice stays.
    func testWithoutAnyChannelTheFirstChoiceStays() {
        let f = Fake()
        off(f, phones: [], telegram: false)
        XCTAssertFalse(ChannelsPage(list: desk(f).list).shown)
    }

    // MARK: a phone

    func testRemovingAPhoneSendsItsIdAndTheEraseChoice() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        f.phoneAnswers["unpair"] = { _ in ["ok": true, "code": "removed_erase", "message": "Removed", "status": Self.phoneStatus([])["status"]!] }
        let d = desk(f)
        d.handle(.removePhone(id: "c91f5fde"))
        XCTAssertEqual(d.screen, .confirmPhone(phone: .init(id: "c91f5fde", name: "Matteo's iPhone", pairedAt: 1_796_800_000), turnOff: false, erase: false), "Telegram remains")
        d.handle(.setErase(true))
        d.handle(.confirmPhone)
        XCTAssertEqual(f.unpairs().count, 1)
        XCTAssertEqual(f.unpairs().first?["phone"] as? String, "c91f5fde", "by its id, never its name")
        XCTAssertEqual(f.unpairs().first?["erase"] as? Bool, true)
        XCTAssertEqual(d.screen, .done(.phoneRemoved(name: "Matteo's iPhone", erase: true, turningOff: false)))
        XCTAssertTrue(f.stops.isEmpty, "not the last way: Briglia stays on")
    }

    /// The last way to talk to a running Briglia: the question says it turns off; after the removal it is turned off
    /// (whatever it is doing, as confirmed).
    func testRemovingTheLastPhoneTurnsBrigliaOffAsConfirmed() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")], telegram: false)
        f.phoneAnswers["unpair"] = { _ in ["ok": true, "code": "removed"] }
        // The reply carries no list: the stored facts read after it say that nothing is left.
        f.discovered = (0, true)
        f.discoveredTelegram = false
        let d = desk(f)
        d.handle(.removePhone(id: "c91f5fde"))
        XCTAssertEqual(d.screen, .confirmPhone(phone: .init(id: "c91f5fde", name: "Matteo's iPhone", pairedAt: 1_796_800_000), turnOff: true, erase: false))
        d.handle(.confirmPhone)
        XCTAssertEqual(f.unpairs().count, 1)
        XCTAssertEqual(f.stops.count, 1)
        XCTAssertEqual(f.stops.first?.instance, "i1")
        XCTAssertEqual(f.stops.first?.confirmed, true)
        XCTAssertEqual(f.discovers, 1)
        XCTAssertEqual(d.screen, .done(.phoneRemoved(name: "Matteo's iPhone", erase: false, turningOff: true)))
    }

    /// It became the last way between the question and the removal (the bot was removed elsewhere): nothing is sent, and
    /// the question comes again, now saying Briglia turns off.
    func testAPhoneThatBecameTheLastWayIsAskedAgain() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        let d = desk(f)
        d.handle(.removePhone(id: "c91f5fde"))
        XCTAssertEqual(d.screen, .confirmPhone(phone: .init(id: "c91f5fde", name: "Matteo's iPhone", pairedAt: 1_796_800_000), turnOff: false, erase: false))
        running(f, phones: [("c91f5fde", "Matteo's iPhone")], telegram: false)
        d.handle(.confirmPhone)
        XCTAssertTrue(f.unpairs().isEmpty, "nothing removed without the new question")
        XCTAssertEqual(d.screen, .confirmPhone(phone: .init(id: "c91f5fde", name: "Matteo's iPhone", pairedAt: 1_796_800_000), turnOff: true, erase: false))
        XCTAssertTrue(f.stops.isEmpty)
    }

    /// The phone was removed elsewhere meanwhile: nothing is sent (its id is not asked for, never matched by name).
    func testAPhoneGoneMeanwhileIsNotRemoved() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone"), ("ab12cd34", "iPad")])
        let d = desk(f)
        d.handle(.removePhone(id: "c91f5fde"))
        f.phoneAnswers["status"] = { _ in Self.phoneStatus([("ab12cd34", "iPad")]) }
        d.handle(.confirmPhone)
        XCTAssertTrue(f.unpairs().isEmpty)
        XCTAssertEqual(d.screen, .failed(code: "gone", message: nil))
    }

    /// What it can be reached through cannot be told (the phone switch not known): no removal is offered.
    func testNoRemovalWhileTheLastWayCannotBeTold() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        f.snapshot?.owner?.phoneSwitchSaved = nil
        let d = desk(f)
        d.handle(.removePhone(id: "c91f5fde"))
        XCTAssertEqual(d.screen, .list)
    }

    /// The CLI's refusal or a lost reply is said; a lost reply never turns Briglia off.
    func testARefusalOrALostReplyIsSaidAndNothingMoreHappens() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")], telegram: false)
        f.phoneAnswers["unpair"] = { _ in nil }
        let d = desk(f)
        d.handle(.removePhone(id: "c91f5fde"))
        d.handle(.confirmPhone)
        XCTAssertEqual(d.screen, .failed(code: "no_answer", message: nil))
        XCTAssertTrue(f.stops.isEmpty, "not known to be removed: Briglia is not turned off")
        d.handle(.back)
        f.phoneAnswers["unpair"] = { _ in ["ok": false, "code": "unknown_outcome", "message": "Could not confirm the removal."] }
        d.handle(.removePhone(id: "c91f5fde"))
        d.handle(.confirmPhone)
        XCTAssertEqual(d.screen, .failed(code: "unknown_outcome", message: "Could not confirm the removal."))
        XCTAssertTrue(f.stops.isEmpty)
    }

    /// A late answer of an earlier attempt does nothing.
    func testALateAnswerOfAnEarlierAttemptDoesNothing() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        f.holdPhone = ["unpair"]
        let d = desk(f)
        d.handle(.removePhone(id: "c91f5fde"))
        d.handle(.confirmPhone)
        XCTAssertEqual(f.heldPhone.count, 1)
        XCTAssertTrue(d.busy)
        d.handle(.back)
        XCTAssertEqual(d.screen, .working(.removingPhone("Matteo's iPhone")), "no way back while it is being removed")
        f.heldPhone.removeFirst().reply(["ok": true, "code": "removed"])
        XCTAssertEqual(d.screen, .done(.phoneRemoved(name: "Matteo's iPhone", erase: false, turningOff: false)))
        XCTAssertFalse(d.busy)
    }

    // MARK: the bot

    func testRemovingTheBotWhileOffIsOneApply() {
        let f = Fake()
        off(f, phones: ["Matteo's iPhone"])
        let d = desk(f)
        d.handle(.removeBot)
        XCTAssertEqual(d.screen, .confirmBot(how: .now))
        d.handle(.confirmBot)
        XCTAssertEqual(f.applies.count, 1)
        XCTAssertEqual((f.applies.first?["telegram"] as? [String: Any])?["remove"] as? Bool, true)
        XCTAssertEqual(f.applies.first?.count, 1, "nothing else in the change")
        XCTAssertEqual(d.screen, .done(.botRemoved(startingAgain: false, off: false)))
        XCTAssertTrue(f.stops.isEmpty)
        XCTAssertEqual(f.starts, 0)
    }

    /// Running here, and not the last way: Briglia turns off (only when idle), the bot goes, and Briglia starts again.
    func testRemovingTheBotWhileOnPausesBriglia() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        let d = desk(f)
        d.handle(.removeBot)
        XCTAssertEqual(d.screen, .confirmBot(how: .pause))
        d.handle(.confirmBot)
        XCTAssertEqual(f.stops.count, 1)
        XCTAssertEqual(f.stops.first?.confirmed, false, "only when idle")
        XCTAssertEqual(d.screen, .working(.turningOff))
        XCTAssertTrue(f.applies.isEmpty, "never while it runs: a running Briglia refuses a bot change")
        off(f, phones: ["Matteo's iPhone"])
        d.tick()
        XCTAssertEqual(f.applies.count, 1)
        XCTAssertEqual(f.starts, 1)
        XCTAssertEqual(d.screen, .done(.botRemoved(startingAgain: true, off: false)))
    }

    /// The bot is the last way: Briglia turns off (whatever it is doing, as confirmed), the bot goes, and it stays off.
    func testRemovingTheLastWayWhileOnTurnsBrigliaOff() {
        let f = Fake()
        running(f, phones: [])
        let d = desk(f)
        d.handle(.removeBot)
        XCTAssertEqual(d.screen, .confirmBot(how: .turnOff))
        d.handle(.confirmBot)
        XCTAssertEqual(f.stops.first?.confirmed, true)
        off(f, phones: [])
        d.tick()
        XCTAssertEqual(f.applies.count, 1)
        XCTAssertEqual(f.starts, 0, "it stays off")
        XCTAssertEqual(d.screen, .done(.botRemoved(startingAgain: false, off: true)))
    }

    /// A refused removal during a pause: Briglia is started again all the same, and the refusal is said.
    func testARefusedRemovalDuringAPauseStillStartsBrigliaAgain() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        f.applyAnswer = { _ in ["ok": false, "error": ["code": "identity_refused", "message": "the registry is busy"]] }
        let d = desk(f)
        d.handle(.removeBot)
        d.handle(.confirmBot)
        off(f, phones: ["Matteo's iPhone"])
        d.tick()
        XCTAssertEqual(f.starts, 1)
        XCTAssertEqual(d.screen, .failed(code: "bot_not_removed_on_again", message: "the registry is busy"))
    }

    /// Briglia does not turn off within the limit, or is turned on again by someone: nothing is removed.
    func testWithoutOffNothingIsRemoved() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        let d = desk(f)
        d.handle(.removeBot)
        d.handle(.confirmBot)
        f.now += ChannelDesk.offLimit
        d.tick()
        XCTAssertEqual(d.screen, .failed(code: "did_not_stop_on_again", message: nil))
        XCTAssertTrue(f.applies.isEmpty)
        XCTAssertEqual(f.starts, 1, "its Off withdrawn: On asked for")
        // Another instance answers meanwhile (turned on again): nothing removed.
        d.handle(.back)
        d.handle(.removeBot)
        d.handle(.confirmBot)
        f.snapshot?.owner = Screenshots.owner()
        f.snapshot?.owner?.instanceID = "i2"
        d.tick()
        XCTAssertEqual(d.screen, .failed(code: "turned_on", message: nil))
        XCTAssertTrue(f.applies.isEmpty)
    }

    /// Running in Terminal, or busy: nothing is done, and the page says why.
    func testABotIsNotRemovedFromABrigliaInTerminalOrABusyOne() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")], own: false)
        let d = desk(f)
        d.handle(.removeBot)
        XCTAssertEqual(d.screen, .failed(code: "terminal", message: nil))
        d.handle(.back)
        running(f, phones: [("c91f5fde", "Matteo's iPhone")], task: true)
        d.tick()
        d.handle(.removeBot)
        XCTAssertEqual(d.screen, .failed(code: "busy", message: nil))
        XCTAssertTrue(f.stops.isEmpty)
        XCTAssertTrue(f.applies.isEmpty)
    }

    /// The app quits during a pause: Briglia, turned off only for a moment, is turned on again.
    func testQuittingDuringAPauseTurnsBrigliaOnAgain() {
        let f = Fake()
        running(f, phones: [("c91f5fde", "Matteo's iPhone")])
        let d = desk(f)
        d.handle(.removeBot)
        d.handle(.confirmBot)
        d.quitting()
        XCTAssertEqual(f.starts, 1)
        XCTAssertFalse(d.busy)
    }

    // MARK: the rule

    func testTheLastWayIsTheStartersRule() {
        let l = ChannelList(phones: [.init(id: "a", name: "A")], telegram: true, phoneAppOn: true)
        XCTAssertEqual(ChannelRules.lastAfterRemovingPhone(l), false)
        XCTAssertEqual(ChannelRules.lastAfterRemovingBot(l), false)
        var noBot = l; noBot.telegram = false
        XCTAssertEqual(ChannelRules.lastAfterRemovingPhone(noBot), true)
        var switchOff = l; switchOff.phoneAppOn = false
        XCTAssertEqual(ChannelRules.lastAfterRemovingBot(switchOff), true, "phones do not count with the phone app off")
        var unknown = l; unknown.phoneAppOn = nil
        XCTAssertNil(ChannelRules.lastAfterRemovingBot(unknown))
    }
}
