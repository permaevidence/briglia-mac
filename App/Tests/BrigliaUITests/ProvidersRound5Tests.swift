import XCTest
import HostKit
@testable import BrigliaUI

/// B3a review round 5: findings 1 and 3 (finding 2 waits for the CLI's own word on its code; see the round-5 request).
extension ProvidersTests {
    // MARK: Finding 1: the cancel's own reply, after the cancellation was learned, says nothing

    func testACancelReplyAfterTheCancellationWasLearnedSaysNothing() {
        for late in [["ok": false, "error": ["code": "uncertain"]] as [String: Any]?, nil] {
            let cli = CLI()
            cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": false]], active: "openrouter")
            cli.answers["apply"] = { body in ["ok": true, "state": "pending", "ticket": "t5", "request_id": body["request_id"] ?? ""] }
            let m = model(cli)
            m.settings(.pane(.providers))
            m.provider(.use("server:srv-1"))
            let id = cli.ops("apply").first?["request_id"] as? String ?? ""
            cli.hold = ["cancel"]
            m.provider(.cancelChange("t5"))
            let cancel = cli.held.removeFirst()
            cli.hold = []
            // A refresh learns that the change was cancelled, and the record is tidied.
            cli.answers["result"] = { _ in ["ok": true, "state": "cancelled", "request_id": id] }
            m.provider(.refresh)
            XCTAssertEqual(openRows(), [])
            // Then the cancel's own reply comes, uncertain or lost: nothing contradicts the cancellation.
            cancel.reply(late)
            XCTAssertNotEqual(m.settings.providers.notice, "cancel_not_confirmed")
            XCTAssertNotEqual(m.settings.providers.notice, "still_waiting")
            XCTAssertFalse(m.settings.providers.cancelling.contains("t5"))
        }
    }

    // MARK: Finding 3: a definitive answer after "could not confirm" is said

    func testADefinitiveAnswerReplacesAnEarlierUncertainty() throws {
        let cli = CLI()
        cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": false]], active: "openrouter")
        let support = folder!
        // The change is written down and sent; its reply is lost, and from then on the record cannot be tidied.
        cli.answers["apply"] = { _ in chmod(support.path, 0o500); return nil }
        // Bounded here: a model that asked again at once would ask without end (the stand-in stops answering after 5).
        final class Count: @unchecked Sendable { var asks = 0 }
        let count = Count()
        cli.answers["result"] = { _ in count.asks += 1; return count.asks > 5 ? nil : ["ok": true, "schema": 2, "state": "uncertain"] }
        let m = model(cli)
        m.settings(.pane(.providers))
        defer { chmod(folder.path, 0o700) }
        m.provider(.use("server:srv-1"))
        XCTAssertEqual(count.asks, 1, "asked once; the read after that answer does not ask again")
        XCTAssertEqual(m.settings.providers.notice, "not_confirmed")
        let id = try XCTUnwrap(cli.ops("apply").first?["request_id"] as? String)
        XCTAssertEqual(openRows().map(\.id), [id], "still in the record")
        XCTAssertEqual(chmod(folder.path, 0o700), 0)
        cli.answers["result"] = { _ in ["ok": true, "schema": 2, "state": "refused", "code": "invalid_value", "message": "no such server", "request_id": id] }
        m.provider(.refresh)
        XCTAssertEqual(m.settings.providers.notice, "refused:invalid_value", "the definitive answer is said")
        XCTAssertEqual(openRows(), [])
    }
}
