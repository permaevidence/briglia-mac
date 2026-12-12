import XCTest
import HostKit
@testable import BrigliaUI

/// B3a review round 3: one test per finding (the fourth, on the real launch path, is in HostKitTests).
extension ProvidersTests {
    // MARK: Finding 1: only the latest read makes the list one to act on

    func testAnEarlierAnswerWhileALaterReadIsPendingOffersNothing() {
        let cli = CLI()
        cli.status = Self.servers(["srv-1", "srv-2"])
        cli.answers["apply"] = { _ in ["ok": true] }
        let m = model(cli)
        m.settings(.pane(.providers))
        cli.hold = ["status"]
        m.loadProviders()
        m.loadProviders()
        cli.hold = []
        let earlier = cli.held.removeFirst(), later = cli.held.removeFirst()
        earlier.reply(Self.servers(["srv-1", "srv-2"]))
        m.provider(.remove("server:srv-1"))
        XCTAssertEqual(cli.ops("apply").count, 0, "the later read is still pending")
        later.reply(nil)
        m.provider(.remove("server:srv-1"))
        XCTAssertEqual(cli.ops("apply").count, 0, "the later read failed: still nothing on the list")
        m.provider(.refresh)
        m.provider(.remove("server:srv-1"))
        XCTAssertEqual(cli.ops("apply").count, 1)
    }

    // MARK: Finding 2: a confirmation marks only its own submission

    func testAConfirmationRecoveredInTheBackgroundMarksOnlyItsOwnSheet() {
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
        // A refresh learns it was saved; the reads after that are held.
        cli.answers["result"] = { _ in cli.status = ProvidersTests.status(rows: true, active: "openrouter"); return ["ok": true, "state": "applied"] }
        cli.hold = ["status"]
        m.provider(.refresh)
        cli.held.removeFirst().reply(ProvidersTests.status())
        XCTAssertEqual(m.settings.providers.sheet?.saved, true, "saved at once, on its own sheet")
        // The user goes on to another form before the read back answers: that form is never marked.
        m.provider(.back)
        m.provider(.choose(.server))
        cli.hold = []
        while !cli.held.isEmpty { cli.held.removeFirst().reply(cli.status) }
        XCTAssertEqual(m.settings.providers.sheet?.page, .server)
        XCTAssertEqual(m.settings.providers.sheet?.saved, false)
        XCTAssertNil(m.settings.providers.sheet?.savedModel)
    }

    // MARK: Finding 3: a cancellation's late answer says nothing once the change has settled

    func testACancelStaysBusyThroughItsRecoveryAndALateAnswerSaysNothingAfterwards() {
        let cli = CLI()
        cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": false]], active: "openrouter")
        cli.answers["apply"] = { body in ["ok": true, "state": "pending", "ticket": "t5", "request_id": body["request_id"] ?? ""] }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.use("server:srv-1"))
        let id = cli.ops("apply").first?["request_id"] as? String ?? ""
        cli.answers["cancel"] = { _ in nil }
        cli.hold = ["result"]
        m.provider(.cancelChange("t5"))
        m.provider(.cancelChange("t5"))
        XCTAssertEqual(cli.ops("cancel").count, 1, "the ticket stays busy until what became of it is known")
        // A refresh's own lookup settles it as cancelled first; the cancel's lookup answers "pending" last.
        m.provider(.refresh)
        let cancelLookup = cli.held.removeFirst()
        cli.hold = []
        while !cli.held.isEmpty { cli.held.removeFirst().reply(["ok": true, "state": "cancelled", "request_id": id]) }
        XCTAssertEqual(openRows(), [], "settled")
        cancelLookup.reply(["ok": true, "state": "pending", "ticket": "t5", "request_id": id])
        XCTAssertNotEqual(m.settings.providers.notice, "still_waiting", "an answer older than the settlement says nothing")
        XCTAssertFalse(m.settings.providers.cancelling.contains("t5"))
    }
}
