import XCTest
import HostKit
@testable import BrigliaUI

/// B3a review round 4: one test per finding (the second also on the real launch path, in HostKitTests), and the note.
extension ProvidersTests {
    private func waitingChange(_ cli: CLI) -> (AppModel, String) {
        cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": false]], active: "openrouter")
        cli.answers["apply"] = { body in ["ok": true, "state": "pending", "ticket": "t5", "request_id": body["request_id"] ?? ""] }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.use("server:srv-1"))
        return (m, cli.ops("apply").first?["request_id"] as? String ?? "")
    }

    // MARK: Finding 1: a waiting notice ends with the change it is about

    /// The cancel's reply is lost; its lookup says "still waiting" first, then a refresh learns the change was cancelled:
    /// the notice goes with it.
    func testAWaitingNoticeEndsWhenTheChangeIsKnownCancelled() {
        let cli = CLI()
        let (m, id) = waitingChange(cli)
        cli.answers["cancel"] = { _ in nil }
        cli.answers["result"] = { _ in ["ok": true, "state": "pending", "ticket": "t5", "request_id": id] }
        m.provider(.cancelChange("t5"))
        XCTAssertEqual(m.settings.providers.notice, "still_waiting")
        XCTAssertEqual(m.settings.providers.noticeRequest, id)
        cli.answers["result"] = { _ in ["ok": true, "state": "cancelled", "request_id": id] }
        m.provider(.refresh)
        XCTAssertEqual(openRows(), [], "settled")
        XCTAssertNil(m.settings.providers.notice, "no notice says it still waits")
    }

    /// The record cannot be written when the change is learned cancelled: the late "still waiting" answer of the cancel's
    /// own lookup still says nothing, and the record is tidied once it can be written again.
    func testALateWaitingAnswerSaysNothingEvenWhenTheRecordCouldNotBeUpdated() throws {
        let cli = CLI()
        let (m, id) = waitingChange(cli)
        cli.answers["cancel"] = { _ in nil }
        cli.hold = ["result"]
        m.provider(.cancelChange("t5"))
        let cancelLookup = cli.held.removeFirst()
        XCTAssertEqual(chmod(folder.path, 0o500), 0)
        defer { chmod(folder.path, 0o700) }
        m.provider(.refresh)
        cli.hold = []
        while !cli.held.isEmpty { cli.held.removeFirst().reply(["ok": true, "state": "cancelled", "request_id": id]) }
        XCTAssertEqual(openRows().map(\.id), [id], "the record could not be written: the change is still in it")
        cancelLookup.reply(["ok": true, "state": "pending", "ticket": "t5", "request_id": id])
        XCTAssertNotEqual(m.settings.providers.notice, "still_waiting", "older than the cancellation: it says nothing")
        XCTAssertNotEqual(m.settings.providers.notice, "cancel_not_confirmed")
        // Writable again: the next read tidies the record, and still says nothing about a waiting change.
        XCTAssertEqual(chmod(folder.path, 0o700), 0)
        cli.answers["result"] = { _ in ["ok": true, "state": "cancelled", "request_id": id] }
        m.provider(.refresh)
        XCTAssertEqual(openRows(), [])
        XCTAssertNil(m.settings.providers.notice)
    }

    // MARK: Finding 2: no key through a launcher whose CLI cannot be told

    /// The process that answers the status read runs a launcher's interpreter, not the adopted file (its code is not
    /// known): the key is sent to nothing, neither to look for models nor to save.
    func testAKeyIsNeverSentThroughALauncherTheAppCannotCheck() {
        let cli = CLI()
        let m = model(cli, code: { nil })
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.server))
        m.provider(.serverName("Work"))
        m.provider(.serverAddress("https://example.test/v1"))
        m.provider(.key("made-up-key"))
        m.provider(.lookForModels)
        XCTAssertEqual(m.settings.providers.sheet?.status, "not_checkable")
        XCTAssertEqual(cli.ops("probe").count, 0, "the key never sent")
        m.provider(.otherModel("qwen"))
        m.provider(.model(ProviderSheet.otherModelTag))
        m.provider(.saveServer)
        XCTAssertEqual(m.settings.providers.sheet?.status, "not_checkable")
        XCTAssertEqual(cli.ops("probe").count + cli.ops("apply").count, 0)
        XCTAssertEqual(openRows(), [])
        // A learning read that met two different codes knows neither.
        let pin = CodePin.learn()
        XCTAssertTrue(pin.admits("cli-1"))
        XCTAssertTrue(pin.admits("cli-2"))
        XCTAssertTrue(pin.learnedNothing)
        XCTAssertNil(pin.cdhash)
    }

    // MARK: Note on correction 1: a failed later read stands against an older answer

    func testAnOlderAnswerAfterALaterFailedReadKeepsReadAgain() {
        let cli = CLI()
        cli.status = Self.servers(["srv-1", "srv-2"])
        let m = model(cli)
        m.settings(.pane(.providers))
        cli.hold = ["status"]
        m.loadProviders()
        m.loadProviders()
        cli.hold = []
        let earlier = cli.held.removeFirst(), later = cli.held.removeFirst()
        later.reply(nil)
        earlier.reply(Self.servers(["srv-1", "srv-2"]))
        XCTAssertTrue(m.settings.providers.readFailed, "[Read again] stays")
        XCTAssertTrue(m.settings.providers.stale)
    }
}
