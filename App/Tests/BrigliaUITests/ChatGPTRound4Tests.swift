import XCTest
import HostKit
@testable import BrigliaUI

/// B3b's review, round 4: one test (or more) per finding and note, against the same stand-ins.
extension ChatGPTTests {
    // MARK: Finding 1: the status read after an inconclusive Cancel is checked before the phase

    func testAStatusAfterAnIdleCancelNamingAnotherAttemptIsNeverDroppedByAPoll() async {
        let fake = Fake()
        fake.status = Self.status(chatgpt: true)                               // signed in before: the list cannot tell
        fake.holdStatus = true
        daemonAttempt(fake) { body in
            body["action"] as? String == "siwc_cancel" ? ["ok": true, "owner": "daemon", "state": "idle"] : nil
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        m.provider(.cancelSignIn)                                               // its status first: held
        await waitUntil { fake.heldStatus.count >= 2 }                          // and a poll's, held too
        guard fake.heldStatus.count >= 2 else { return XCTFail("the cancel's status and a poll's") }
        let beforeCancel = fake.heldStatus.removeFirst()
        let poll = fake.heldStatus.removeFirst()
        beforeCancel(["ok": true, "owner": "daemon", "state": "waiting", "pending": "A"])     // A: the cancel is sent
        XCTAssertEqual(fake.subscription("siwc_cancel").count, 1)
        await waitUntil { !fake.heldStatus.isEmpty }                            // "idle": the follow-up status, held
        guard !fake.heldStatus.isEmpty else { return XCTFail("no status after the idle cancel") }
        let after = fake.heldStatus.removeFirst()
        poll(["ok": true, "owner": "daemon", "state": "waiting", "pending": "A"])   // the late poll: "waiting" again
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "waiting")
        after(["ok": true, "owner": "daemon", "state": "waiting", "pending": "B"])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "ended")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error", "A ended unseen: not known")
        // B's cancellation, seen by any later answer, never becomes A's.
        fake.holdStatus = false
        fake.heldStatus.forEach { $0(["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"]) }
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
    }

    // MARK: Finding 2: a paste's reply naming another attempt beside a final pair

    func testAPasteReplyWithAFinalPairAndAnotherAttemptsIdIsNotSaidForThisOne() async {
        let fake = Fake()
        fake.status = Self.status(chatgpt: true)
        daemonAttempt(fake) { body in
            switch body["action"] as? String {
            // B's browser refusal pasted into A's sheet: the reply keeps B's id beside B's final pair.
            case "siwc_paste"?: return ["ok": true, "owner": "daemon", "state": "failed", "outcome": "browser_error", "pending": "B"]
            case "siwc_status"?: return ["ok": true, "owner": "daemon", "state": "waiting", "pending": "A"]
            default: return nil
            }
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        await waitUntil { m.settings.providers.sheet?.signIn.late == true }
        m.provider(.signInPaste("http://localhost:1455/auth/callback?error=access_denied&state=s"))
        m.provider(.sendPaste)
        await waitUntil { m.settings.providers.sheet?.signIn.phase == "ended" }
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error", "B's failure is never said for A")
    }

    // MARK: Note: evidence of another attempt after a faster ending withdraws that ending

    func testAReplyNamingAnotherAttemptAfterTheEndingWithdrawsTheVerdict() async {
        let fake = Fake()
        fake.status = Self.status(chatgpt: true)
        fake.holdPaste = true
        var pasted = false
        daemonAttempt(fake) { body in
            guard body["action"] as? String == "siwc_status" else { return nil }
            return pasted ? ["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"]
                          : ["ok": true, "owner": "daemon", "state": "waiting", "pending": "A"]
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        await waitUntil { m.settings.providers.sheet?.signIn.late == true }
        m.provider(.signInPaste("http://localhost:1455/auth/callback?code=c&state=s"))
        m.provider(.sendPaste)
        pasted = true
        XCTAssertEqual(fake.heldPaste.count, 1)
        // A poll ends the sheet first with an answer that names nobody (B's cancellation, said for A).
        await waitUntil { m.settings.providers.sheet?.signIn.phase == "ended" }
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "cancelled")
        // The paste's reply, late, names B: the verdict is withdrawn, and the list read does not bring it back.
        fake.heldPaste.removeFirst()(["ok": true, "owner": "daemon", "state": "waiting", "pending": "B"])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.withdrawn, true)
        m.loadProviders { _ in }
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
    }
}
