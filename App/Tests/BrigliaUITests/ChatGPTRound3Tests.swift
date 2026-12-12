import XCTest
import HostKit
import StarterCore
@testable import BrigliaUI

/// B3b review round 3: one test (or more) per finding and note, against the same stand-ins as `ChatGPTTests`.
extension ChatGPTTests {
    func daemonAttempt(_ fake: Fake, pending: String = "A", later: @escaping ([String: Any]) -> [String: Any]?) {
        fake.answers["subscription"] = { body in
            if body["action"] as? String == "siwc_start" {
                return ["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/a", "expires_at": 1_900_000_000, "pending": pending]
            }
            return later(body)
        }
    }

    // MARK: Finding 1: a verdict the list could contradict stays neutral until the list read after it says otherwise

    func testAVerdictIsNeutralUntilTheListReadAfterItSupportsIt() async {
        func run(list after: [String: Any]?) async -> (before: String?, after: String?) {
            let fake = Fake()
            daemonAttempt(fake) { _ in ["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"] }
            let m = model(fake)
            open(m)
            fake.holdReads = true
            m.provider(.signIn)
            await waitUntil { m.settings.providers.sheet?.signIn.phase == "ended" }
            let before = m.settings.providers.sheet?.signIn.outcome
            XCTAssertEqual(m.settings.providers.sheet?.busy, false, "closable meanwhile")
            await waitUntil { !fake.heldReads.isEmpty }
            fake.holdReads = false
            fake.heldReads.forEach { $0(after) }
            fake.heldReads.removeAll()
            return (before, m.settings.providers.sheet?.signIn.outcome)
        }
        let plain = await run(list: Self.status())
        XCTAssertEqual(plain.before, "error", "neutral before the list is read: never 'did not complete' first")
        XCTAssertEqual(plain.after, "cancelled", "the list does not contradict it: then said as the CLI said it")
        let contradicted = await run(list: Self.status(chatgpt: true))
        XCTAssertEqual(contradicted.after, "error", "ChatGPT is signed in now: it stays not known")
        let failed = await run(list: nil)
        XCTAssertEqual(failed.after, "error", "a read that fails leaves it neutral")
    }

    // MARK: Finding 2: every reply naming another live attempt is checked before anything else is made of it

    func testAPasteReplyNamingAnotherAttemptEndsThisOneAsNotKnown() async {
        let fake = Fake()
        fake.status = Self.status(chatgpt: true)                               // signed in before: the list cannot tell
        var pasted = false
        daemonAttempt(fake) { body in
            switch body["action"] as? String {
            // A completed while its sheet still showed the paste field; B started elsewhere, and A's callback is refused
            // against B: the reply is the flow's status, naming B. B is cancelled before the next poll.
            case "siwc_paste"?:
                pasted = true
                return ["ok": true, "owner": "daemon", "state": "waiting", "pending": "B"]
            case "siwc_status"?:
                return pasted ? ["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"]
                              : ["ok": true, "owner": "daemon", "state": "waiting", "pending": "A"]
            default: return nil
            }
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        await waitUntil { m.settings.providers.sheet?.signIn.late == true }
        m.provider(.signInPaste("http://localhost:1455/auth/callback?code=made-up&state=s"))
        m.provider(.sendPaste)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "ended", "at once")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error", "B's cancellation is never said for A")
    }

    func testAStatusBeforeTheCancelNamingAnotherAttemptIsNeverDroppedByAPoll() async {
        let fake = Fake()
        fake.status = Self.status(chatgpt: true)
        fake.holdStatus = true
        daemonAttempt(fake) { _ in ["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"] }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        m.provider(.cancelSignIn)                                               // its status first: held
        await waitUntil { fake.heldStatus.count >= 2 }                          // and a poll's, held too
        guard fake.heldStatus.count >= 2 else { return XCTFail("the cancel's status and a poll's") }
        let beforeCancel = fake.heldStatus.removeFirst()
        let poll = fake.heldStatus.removeFirst()
        poll(["ok": true, "owner": "daemon", "state": "waiting", "pending": "A"])   // a poll answered late: "waiting" again
        beforeCancel(["ok": true, "owner": "daemon", "state": "waiting", "pending": "B"])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "ended")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error", "A ended unseen: not known")
        XCTAssertTrue(fake.subscription("siwc_cancel").isEmpty, "B is never cancelled from A's sheet")
    }

    // MARK: Notes

    func testAForwardedStartAnsweredAfterTheWindowClosedIsCancelled() {
        let fake = Fake()
        fake.answers["subscription"] = { body in
            switch body["action"] as? String {
            case "siwc_start"?: return ["ok": false, "error": ["code": "no_owner"]]
            case "siwc_status"?: return ["ok": true, "owner": "daemon", "state": "waiting", "pending": "F"]
            case "siwc_cancel"?: return ["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"]
            default: return nil
            }
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        m.settings(.closed)
        XCTAssertNil(m.settings.providers.sheet)
        // The child had forwarded its start to a newly running Briglia: its answer comes after the window went.
        fake.ended?(["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/f", "expires_at": 1_900_000_000, "pending": "F"])
        XCTAssertEqual(fake.subscription("siwc_cancel").count, 1, "cancelled, as the app's own start would be")
        XCTAssertTrue(fake.opened.isEmpty)
    }

    func testALostStartWhoseStatusComesAfterTheWindowClosedIsCancelled() {
        let fake = Fake()
        fake.answers["subscription"] = { body in
            switch body["action"] as? String {
            case "siwc_start"?: return nil                                  // the start's answer is lost
            case "siwc_status"?: return ["ok": true, "owner": "daemon", "state": "waiting", "pending": "L"]
            case "siwc_cancel"?: return ["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"]
            default: return nil
            }
        }
        fake.holdStatus = true
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        XCTAssertEqual(fake.heldStatus.count, 1, "the lost start is asked about")
        fake.holdStatus = false
        m.settings(.closed)
        XCTAssertNil(m.settings.providers.sheet)
        // The answer comes after the window went: the attempt the lost start opened is cancelled, by its own id.
        fake.heldStatus.removeFirst()(["ok": true, "owner": "daemon", "state": "waiting", "pending": "L"])
        XCTAssertEqual(fake.subscription("siwc_cancel").count, 1)
        XCTAssertTrue(fake.opened.isEmpty)
    }

    func testARefusedStartLeavesTheRecordOfAnAttemptThatStillRuns() {
        let fake = Fake()
        fake.answers["subscription"] = { body in
            switch body["action"] as? String {
            case "siwc_start"?:
                return ["ok": false, "owner": "daemon", "state": "failed", "outcome": "refused", "message": "A ChatGPT sign-in is already in progress."]
            default: return ["ok": true, "owner": "daemon", "state": "waiting", "pending": "A", "expires_at": 1_900_000_000]
            }
        }
        let m = model(fake)
        let earlier = DaemonSignInRecord(pending: "A", expiresAt: 1_900_000_000)
        DaemonSignInFile.write(earlier, m.daemonSignInFile)
        open(m)
        XCTAssertEqual(m.settings.providers.earlierSignInOwner, .daemon)
        m.provider(.signIn)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "refused")
        XCTAssertEqual(DaemonSignInFile.read(m.daemonSignInFile), earlier, "the running attempt's record stays")
    }

    func testAChildRecordThatCannotBeReadHoldsANewChildBack() throws {
        try Data("{not json".utf8).write(to: recordFile)
        let fake = Fake()
        childStart(fake)
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        XCTAssertEqual(m.settings.providers.sheet?.status, "earlier_sign_in")
        XCTAssertNil(fake.session, "no new child over a record that cannot be read")
        XCTAssertEqual(try Data(contentsOf: recordFile), Data("{not json".utf8))
    }

    func testARecoveredEndingIsJudgedOnceEvenWhenItsRecordCannotBeRemoved() async {
        let fake = Fake()
        fake.holdStatus = true
        let m = model(fake)
        DaemonSignInFile.write(DaemonSignInRecord(pending: "A", expiresAt: 1_900_000_000), m.daemonSignInFile)
        XCTAssertEqual(chmod(folder.path, 0o500), 0)                        // the record cannot be removed
        defer { chmod(folder.path, 0o700) }
        m.settings(.pane(.providers))
        await waitUntil { !fake.heldStatus.isEmpty }
        guard let first = fake.heldStatus.popLast() else { return XCTFail("the earlier attempt is asked about") }
        let readsBefore = fake.calls.filter { $0.operation == "status" }.count
        first(["ok": true, "owner": "daemon", "state": "done", "outcome": "signed_in"])
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(fake.heldStatus.isEmpty, "judged once: not asked about again")
        XCTAssertEqual(fake.calls.filter { $0.operation == "status" }.count, readsBefore + 1, "one read for the judgement")
    }
}
