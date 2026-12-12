import XCTest
import HostKit
@testable import BrigliaUI

/// B3b's review, round 5: one test (or more) per finding and note, against the same stand-ins.
extension ChatGPTTests {
    // MARK: Finding: an ordinary poll naming another attempt before the list read after the ending

    func testAPollNamingAnotherAttemptBeforeTheListReadKeepsTheEndingNeutral() async {
        let fake = Fake()                                                       // no ChatGPT login when A begins
        fake.holdStatus = true
        daemonAttempt(fake) { _ in nil }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        m.provider(.cancelSignIn)                                               // its status first: held
        await waitUntil { fake.heldStatus.count >= 2 }                          // and an ordinary poll's, held too
        guard fake.heldStatus.count >= 2 else { return XCTFail("the cancel's status and a poll's") }
        let beforeCancel = fake.heldStatus.removeFirst()
        let poll = fake.heldStatus.removeFirst()
        fake.holdReads = true
        // B's unnamed cancellation ends A's sheet: neutral first, and the list is read (held).
        beforeCancel(["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "ended")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
        await waitUntil { !fake.heldReads.isEmpty }
        // The poll, late, names B before the list comes back: the ending stays neutral for good.
        poll(["ok": true, "owner": "daemon", "state": "waiting", "pending": "B"])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.withdrawn, true)
        fake.holdReads = false
        fake.heldReads.forEach { $0(Self.status()) }                            // no ChatGPT row (A saved, not switched)
        fake.heldReads.removeAll()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error", "B's cancellation is never said for A")
    }

    // MARK: Notes: the optional key's page and a withdrawn verdict

    func attemptEndingSignedInThenNamingB(_ fake: Fake) -> () -> Void {
        fake.holdPaste = true
        var pasted = false
        daemonAttempt(fake) { body in
            guard body["action"] as? String == "siwc_status" else { return nil }
            return pasted ? ["ok": true, "owner": "daemon", "state": "done", "outcome": "signed_in"]
                          : ["ok": true, "owner": "daemon", "state": "waiting", "pending": "A"]
        }
        return { pasted = true }
    }

    func testAVerdictWithdrawnBeforeTheListReadOffersNoKey() async {
        let fake = Fake()
        let pasted = attemptEndingSignedInThenNamingB(fake)
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        await waitUntil { m.settings.providers.sheet?.signIn.late == true }
        m.provider(.signInPaste("http://localhost:1455/auth/callback?code=c&state=s"))
        m.provider(.sendPaste)
        fake.holdReads = true
        pasted()
        await waitUntil { m.settings.providers.sheet?.signIn.phase == "ended" }
        await waitUntil { !fake.heldReads.isEmpty }
        // The paste's reply, late, names B: withdrawn before the list read returns.
        fake.heldPaste.removeFirst()(["ok": true, "owner": "daemon", "state": "waiting", "pending": "B"])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.withdrawn, true)
        fake.holdReads = false
        fake.heldReads.forEach { $0(Self.status(chatgpt: true)) }              // a list that would offer the key
        fake.heldReads.removeAll()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(m.settings.providers.sheet?.page, .chatgpt, "no key offered for a withdrawn sign-in")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
    }

    func testAWithdrawalAfterTheKeyWasOfferedGoesBackToTheSignIn() async {
        let fake = Fake()
        let pasted = attemptEndingSignedInThenNamingB(fake)
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        await waitUntil { m.settings.providers.sheet?.signIn.late == true }
        m.provider(.signInPaste("http://localhost:1455/auth/callback?code=c&state=s"))
        m.provider(.sendPaste)
        fake.status = Self.status(chatgpt: true)
        pasted()
        await waitUntil { m.settings.providers.sheet?.page == .voiceImages }
        XCTAssertEqual(m.settings.providers.sheet?.page, .voiceImages)
        fake.heldPaste.removeFirst()(["ok": true, "owner": "daemon", "state": "waiting", "pending": "B"])
        XCTAssertEqual(m.settings.providers.sheet?.page, .chatgpt)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
    }
}
