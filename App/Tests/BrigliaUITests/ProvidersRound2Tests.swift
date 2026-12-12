import XCTest
import HostKit
@testable import BrigliaUI

/// B3a review round 2: one test (or more) per finding, with the same stand-in CLI as `ProvidersTests`.
extension ProvidersTests {
    nonisolated static func servers(_ ids: [String]) -> [String: Any] {
        status(servers: ids.map { ["id": $0, "name": $0.uppercased(), "model": "llama", "active": false] })
    }

    // MARK: Finding 1: only a fresh list is one to act on

    func testAnOlderListArrivingLateNeverEnablesRemovingTheLastProvider() {
        let cli = CLI()
        let two = Self.servers(["srv-1", "srv-2"]), one = Self.servers(["srv-2"])
        cli.status = two
        let m = model(cli)
        m.settings(.pane(.providers))
        // A read begins (it will answer with both servers) ...
        cli.hold = ["status"]
        m.loadProviders()
        cli.hold = []
        // ... a removal is sent and settled, and the read after it answers with one ...
        cli.answers["apply"] = { _ in cli.status = one; return ["ok": true] }
        m.sendProviderChange(["server": ["action": "remove", "id": "srv-1"]], what: "remove", row: "server:srv-1") { _, _ in }
        XCTAssertEqual(m.settings.providers.status?.rows.map(\.id), ["server:srv-2"])
        // ... then the older read answers, late: its list is not the list now.
        cli.held.removeFirst().reply(two)
        XCTAssertEqual(m.settings.providers.status?.rows.map(\.id), ["server:srv-2"])
        m.provider(.remove("server:srv-2"))
        XCTAssertEqual(cli.ops("apply").count, 1, "the last provider is never removed")
    }

    func testAReadOvertakenByALaterOneIsNotUsed() {
        let cli = CLI()
        cli.status = Self.servers(["srv-1", "srv-2"])
        let m = model(cli)
        m.settings(.pane(.providers))
        cli.hold = ["status"]
        m.loadProviders()
        m.loadProviders()
        cli.hold = []
        let older = cli.held.removeFirst(), newer = cli.held.removeFirst()
        newer.reply(Self.servers(["srv-2"]))
        older.reply(Self.servers(["srv-1", "srv-2"]))
        XCTAssertEqual(m.settings.providers.status?.rows.map(\.id), ["server:srv-2"], "the later read's list stands")
    }

    /// Reopened, the pane offers nothing on the list it still shows until that read answers; a read that fails leaves
    /// the list shown and offers nothing on it either.
    func testAListBeingReadOrThatCouldNotBeReadOffersNoChange() {
        let cli = CLI()
        cli.status = Self.servers(["srv-1", "srv-2"])
        cli.answers["apply"] = { _ in ["ok": true] }
        let m = model(cli)
        m.settings(.pane(.providers))
        cli.hold = ["status"]
        m.settings(.opened)
        m.provider(.use("server:srv-1"))
        XCTAssertEqual(cli.ops("apply").count, 0, "not while its read is pending")
        cli.hold = []
        cli.held.removeFirst().reply(nil)
        XCTAssertTrue(m.settings.providers.readFailed)
        m.provider(.use("server:srv-1"))
        XCTAssertEqual(cli.ops("apply").count, 0, "not on a list that could not be read again")
        m.provider(.refresh)
        m.provider(.use("server:srv-1"))
        XCTAssertEqual(cli.ops("apply").count, 1, "once read again")
    }

    // MARK: Finding 2: a save Briglia could not confirm ends the sheet

    func testAnUnconfirmedSaveEndsTheSheetWhateverIsTypedAfterwards() {
        let cli = CLI()
        cli.answers["probe"] = { _ in ["ok": true] }
        cli.answers["apply"] = { _ in ["ok": true, "state": "uncertain"] }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.openrouter))
        m.provider(.key("sk-or-v1-made-up-for-tests"))
        m.provider(.saveOpenRouter)
        XCTAssertEqual(m.settings.providers.sheet?.ended, true)
        // The key pasted again, Save pressed again: nothing more is checked or sent.
        m.provider(.key("sk-or-v1-made-up-for-tests"))
        m.provider(.saveOpenRouter)
        XCTAssertEqual(cli.ops("probe").count, 1)
        XCTAssertEqual(cli.ops("apply").count, 1)
        XCTAssertEqual(m.settings.providers.sheet?.key, "")
        // The same for a server.
        m.provider(.close)
        m.provider(.refresh)
        m.provider(.add)
        m.provider(.choose(.server))
        m.provider(.serverName("Home"))
        m.provider(.serverAddress("http://localhost:11434/v1"))
        m.provider(.otherModel("llama"))
        m.provider(.model(ProviderSheet.otherModelTag))
        m.provider(.saveServer)
        XCTAssertEqual(m.settings.providers.sheet?.ended, true)
        m.provider(.serverName("Home 2"))
        m.provider(.saveServer)
        XCTAssertEqual(cli.ops("apply").count, 2, "one save per sheet")
    }

    // MARK: Finding 3: the CLI's answer reaches the sheet that waits for it

    func testARefreshThatLearnsTheOutcomeTellsTheWaitingSheet() {
        let cli = CLI()
        cli.answers["probe"] = { _ in ["ok": true] }
        cli.answers["apply"] = { _ in nil }
        cli.answers["result"] = { _ in nil }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.openrouter))
        m.provider(.key("sk-or-v1-made-up-for-tests"))
        m.provider(.saveOpenRouter)
        XCTAssertEqual(m.settings.providers.sheet?.status, "unanswered")
        cli.answers["result"] = { _ in cli.status = ProvidersTests.status(rows: true, active: "openrouter"); return ["ok": true, "state": "applied"] }
        m.provider(.refresh)
        XCTAssertEqual(openRows(), [], "settled by the refresh")
        XCTAssertEqual(m.settings.providers.sheet?.saved, true, "and the sheet says so")
        XCTAssertNil(m.settings.providers.sheet?.pendingRequest)
    }

    func testCheckAgainSaysWhatTheCLIAnsweredWhateverBecameOfTheAppsRecord() throws {
        let cli = CLI()
        cli.answers["probe"] = { _ in ["ok": true] }
        cli.answers["apply"] = { _ in nil }
        cli.answers["result"] = { _ in nil }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.openrouter))
        m.provider(.key("sk-or-v1-made-up-for-tests"))
        m.provider(.saveOpenRouter)
        // The app's record becomes unreadable; Briglia answers "applied" for the save's own id.
        try Data("not json".utf8).write(to: folder.appendingPathComponent("provider-requests.json"))
        cli.answers["result"] = { _ in cli.status = ProvidersTests.status(rows: true, active: "openrouter"); return ["ok": true, "state": "applied"] }
        m.provider(.checkSaved)
        XCTAssertEqual(m.settings.providers.sheet?.saved, true, "never 'could not confirm' for a confirmed save")
        XCTAssertNotEqual(m.settings.providers.sheet?.status, "not_confirmed")
    }

    // MARK: Finding 4: an unreadable record of changes offers no change

    func testAnUnreadableRecordOfChangesOffersNoChangeAndASecondIsNeverSent() throws {
        let cli = CLI()
        cli.status = Self.servers(["srv-1", "srv-2"])
        cli.answers["apply"] = { _ in ["ok": true] }
        let record = folder.appendingPathComponent("provider-requests.json")
        try Data("not json".utf8).write(to: record)
        let m = model(cli)
        m.settings(.pane(.providers))
        XCTAssertTrue(m.settings.providers.journalUnreadable)
        m.provider(.use("server:srv-1"))
        XCTAssertEqual(cli.ops("apply").count, 0)
        // Readable again (here: gone), but not read again yet: still nothing offered.
        try FileManager.default.removeItem(at: record)
        m.provider(.use("server:srv-1"))
        XCTAssertEqual(cli.ops("apply").count, 0, "not until the record is read again")
        // Holding a change still open: nothing is sent at the moment of submission either.
        XCTAssertTrue(ProviderRequestsFile.write([ProviderRequest(id: "mac-earlier", what: "use", sent: Date(), row: "server:srv-1")], record))
        var refused: ProviderOutcome?
        m.sendProviderChange(["server": ["action": "use", "id": "srv-1"]], what: "use", row: "server:srv-1") { outcome, _ in refused = outcome }
        XCTAssertEqual(refused, .refused(code: "change_open", message: nil))
        XCTAssertEqual(cli.ops("apply").count, 0)
        XCTAssertEqual(openRows().map(\.id), ["mac-earlier"], "no second id added")
        // Read again and empty: offered again.
        try FileManager.default.removeItem(at: record)
        m.provider(.refresh)
        XCTAssertFalse(m.settings.providers.journalUnreadable)
        m.provider(.use("server:srv-1"))
        XCTAssertEqual(cli.ops("apply").count, 1)
    }

    /// A read that a change overtook is made again; until a read answers after the change, nothing is offered on the
    /// list the pane still shows.
    func testAReadThatAChangeOvertookIsMadeAgain() {
        let cli = CLI()
        let two = Self.servers(["srv-1", "srv-2"]), one = Self.servers(["srv-2"])
        cli.status = two
        let m = model(cli)
        m.settings(.pane(.providers))
        cli.hold = ["status"]
        m.loadProviders()
        cli.answers["apply"] = { _ in cli.status = one; return ["ok": true] }
        m.sendProviderChange(["server": ["action": "remove", "id": "srv-1"]], what: "remove", row: "server:srv-1") { _, _ in }
        // The older read answers while the read after the change is still held.
        cli.held.removeFirst().reply(two)
        m.provider(.remove("server:srv-2"))
        XCTAssertEqual(cli.ops("apply").count, 1, "nothing offered on a list older than the change")
    }

    // MARK: Finding 5: a cancellation is said as Briglia answered it

    func testACancelWhoseOutcomeIsNotKnownSaysSoAndAPendingAnswerSaysItStillWaits() {
        let cli = CLI()
        cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": false]], active: "openrouter")
        cli.answers["apply"] = { body in ["ok": true, "state": "pending", "ticket": "t5", "request_id": body["request_id"] ?? ""] }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.use("server:srv-1"))
        let id = cli.ops("apply").first?["request_id"] as? String
        // The cancel's reply is lost, and so is the answer by the change's id.
        cli.answers["cancel"] = { _ in nil }
        cli.answers["result"] = { _ in nil }
        m.provider(.cancelChange("t5"))
        XCTAssertEqual(m.settings.providers.notice, "cancel_not_confirmed")
        // Uncertain, and the change's id says it still waits under the same ticket.
        cli.answers["cancel"] = { _ in ["ok": false, "error": ["code": "uncertain"]] }
        cli.answers["result"] = { _ in ["ok": true, "state": "pending", "ticket": "t5", "request_id": id ?? ""] }
        m.provider(.cancelChange("t5"))
        XCTAssertEqual(m.settings.providers.notice, "still_waiting")
        XCTAssertEqual(openRows().first?.ticket, "t5", "still open, with its ticket")
    }

    // MARK: Finding 6: a key goes only through the CLI whose rule was checked

    func testAKeyGoesOnlyThroughTheCLIWhoseRuleWasChecked() {
        let cli = CLI()
        final class Code: @unchecked Sendable { var now = "cli-1" }
        let code = Code()
        let m = model(cli, code: { code.now })
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.server))
        m.provider(.serverName("Work"))
        m.provider(.serverAddress("https://example.test/v1"))
        m.provider(.key("made-up-key"))
        // Rolled back right after the process that read the rule ran: the next process is other code.
        cli.answers["status"] = { _ in code.now = "cli-0"; return cli.status }
        m.provider(.lookForModels)
        XCTAssertEqual(m.settings.providers.sheet?.status, "cli_changed")
        XCTAssertEqual(cli.ops("probe").count, 0, "the key never sent")
        // Changed after the check, before the save: the save is not sent either, and nothing is left open.
        cli.answers["status"] = nil
        code.now = "cli-1"
        cli.answers["probe"] = { _ in code.now = "cli-2"; return ["ok": true] }
        m.provider(.otherModel("qwen"))
        m.provider(.model(ProviderSheet.otherModelTag))
        m.provider(.saveServer)
        XCTAssertEqual(m.settings.providers.sheet?.status, "cli_changed")
        XCTAssertEqual(cli.ops("apply").count, 0)
        XCTAssertEqual(openRows(), [])
    }
}
