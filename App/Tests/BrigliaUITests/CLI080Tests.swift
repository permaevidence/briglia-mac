import XCTest
import HostKit
@testable import BrigliaUI

/// Compare the whole sequence, including the JSON types and any unexpected fields, independent of dictionary order.
func assertCLIRequests(_ actual: [[String: Any]], _ expected: [[String: Any]], file: StaticString = #filePath, line: UInt = #line) {
    func json(_ bodies: [[String: Any]]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: bodies, options: [.sortedKeys]), as: UTF8.self)
    }
    XCTAssertEqual(try json(actual), try json(expected), file: file, line: line)
}

extension ChatGPTTests {
    private var cancelA: [String: Any] { ["action": "siwc_cancel_attempt", "pending": "A"] }
    private var pasteA: [String: Any] { ["action": "siwc_paste_attempt", "text": "made-up", "pending": "A"] }
    private var doneA: [String: Any] { ["owner": "daemon", "state": "done", "outcome": "signed_in", "pending": "A", "ok": true] }

    private func attempts(_ fake: Fake, cli: Bool = true, owner: Bool = true) -> AppModel {
        if cli {
            var status = Self.status()
            status["capabilities"] = (status["capabilities"] as! [String]) + ["siwc_attempt_ids"]
            fake.status = status
        }
        let m = model(fake)
        m.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner())
        if owner { m.snapshot?.owner?.capabilities = ["siwc_attempt_ids"] }
        return m
    }

    private func requests(_ fake: Fake) -> [[String: Any]] {
        fake.calls.filter { $0.operation == "subscription" }.map(\.body)
    }

    private func started(_ fake: Fake, cli: Bool = true, owner: Bool = true, reply: [String: Any]?) -> AppModel {
        let m = attempts(fake, cli: cli, owner: owner)
        daemonAttempt(fake) { _ in reply }
        open(m)
        m.provider(.signIn)
        assertCLIRequests(requests(fake), [["action": "siwc_start", "mode": "browser"]])
        fake.calls.removeAll()
        return m
    }

    func testAStartRefusedBeforeThereIsAnAttemptShowsTheReasonWithoutAnID() {
        let fake = Fake()
        let m = attempts(fake)
        let reason = "A ChatGPT sign-in is already waiting; finish it or cancel it first."
        fake.answers["subscription"] = { _ in ["owner": "daemon", "state": "failed", "outcome": "refused", "message": reason] }
        open(m)
        m.provider(.signIn)
        assertCLIRequests(requests(fake), [["action": "siwc_start", "mode": "browser"]])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "ended")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "refused")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.message, reason)
        XCTAssertTrue(fake.opened.isEmpty)
    }

    func testANamedCancelIsSentWithoutAStatusLookFirst() {
        let fake = Fake()
        let m = started(fake, reply: ["owner": "daemon", "state": "cancelled", "outcome": "cancelled", "pending": "A"])
        m.provider(.cancelSignIn)
        assertCLIRequests(requests(fake), [cancelA])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "cancelled")
        XCTAssertNil(DaemonSignInFile.read(m.daemonSignInFile))
    }

    func testATooLateNamedCancelAnsweredByTheAttemptsOwnFinalSaysSignedIn() {
        let fake = Fake()
        let m = started(fake, reply: doneA)
        fake.status = Self.status(chatgpt: true)
        m.provider(.cancelSignIn)
        assertCLIRequests(requests(fake), [cancelA])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "signed_in")
        XCTAssertEqual(m.settings.providers.sheet?.page, .voiceImages)
    }

    func testOtherAttemptOnCancelEndsTheSheetUnseenAndCancelsNothing() {
        let fake = Fake()
        let m = started(fake, reply: ["ok": false, "owner": "daemon", "error": ["code": "other_attempt"]])
        m.provider(.cancelSignIn)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "ended")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
        m.provider(.close)
        assertCLIRequests(requests(fake), [cancelA])
    }

    func testOwnerProtocolUnsupportedIsNotConfirmedAndNeverResentUnnamed() {
        let fake = Fake()
        let m = started(fake, reply: ["ok": false, "error": ["code": "owner_protocol_unsupported"]])
        m.provider(.cancelSignIn)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "ended")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
        m.snapshot?.owner?.capabilities = nil
        m.provider(.refresh)
        m.prepareToQuit()
        assertCLIRequests(requests(fake), [cancelA])
        XCTAssertTrue(fake.quitCalls.isEmpty)
    }

    func testAnOlderCLIRefusingANamedActionLeavesItUnconfirmedWithoutRetry() {
        for paste in [false, true] {
            let fake = Fake()
            let reason = paste ? "Invalid subscription setup request" : "Unknown subscription action"
            let m = started(fake, reply: ["ok": false, "error": ["code": "invalid_value", "message": reason]])
            if paste {
                m.provider(.signInPaste("made-up"))
                m.provider(.sendPaste)
            } else {
                m.provider(.cancelSignIn)
            }
            XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "ended")
            XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
            XCTAssertNil(m.settings.providers.sheet?.signIn.message)
            m.provider(.close)
            assertCLIRequests(requests(fake), [paste ? pasteA : cancelA])
        }
    }

    func testAnEarlierNamedCancelRefusedAtLaunchIsNotConfirmed() {
        let fake = Fake()
        let m = attempts(fake)
        fake.answers["subscription"] = { _ in ["ok": false, "error": ["code": "no_owner"]] }
        XCTAssertTrue(DaemonSignInFile.write(.init(pending: "A", expiresAt: nil), m.daemonSignInFile))
        m.settings(.pane(.providers))
        m.provider(.refresh)
        assertCLIRequests(requests(fake), [cancelA])
        XCTAssertEqual(m.settings.providers.earlierSignInNote, "not_confirmed")
        XCTAssertEqual(DaemonSignInFile.read(m.daemonSignInFile)?.pending, "A")
    }

    private func checkLegacyCancel(cli: Bool, owner: Bool) {
        let fake = Fake()
        let m = started(fake, cli: cli, owner: owner, reply: nil)
        fake.answers["subscription"] = { body in
            if body["action"] as? String == "siwc_cancel" {
                return ["owner": "daemon", "state": "cancelled", "outcome": "cancelled"]
            }
            return ["owner": "daemon", "state": "waiting", "pending": "A"]
        }
        m.provider(.signInPaste("made-up"))
        m.provider(.sendPaste)
        m.provider(.cancelSignIn)
        assertCLIRequests(requests(fake), [["action": "siwc_paste", "text": "made-up"], ["action": "siwc_status"], ["action": "siwc_cancel"]])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "cancelled")
    }

    func testWithoutTheCapabilityCancelLooksFirstAndSendsTheUnnamedCancelAsToday() {
        checkLegacyCancel(cli: false, owner: true)
    }

    func testAnOlderRunningBrigliaKeepsTodaysCancelEvenWithANewerCLI() {
        checkLegacyCancel(cli: true, owner: false)
    }

    func testAStartWithoutAnIdStillLooksBeforeCancelling() {
        let fake = Fake()
        let m = attempts(fake)
        fake.answers["subscription"] = { body in
            if body["action"] as? String == "siwc_cancel" {
                return ["owner": "daemon", "state": "cancelled", "outcome": "cancelled"]
            }
            return ["owner": "daemon", "state": "waiting", "url": "https://example.test/authorize"]
        }
        open(m)
        m.provider(.signIn)
        m.provider(.signInPaste("made-up"))
        m.provider(.sendPaste)
        m.provider(.cancelSignIn)
        assertCLIRequests(requests(fake), [["action": "siwc_start", "mode": "browser"], ["action": "siwc_paste", "text": "made-up"],
                                          ["action": "siwc_status"], ["action": "siwc_cancel"]])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error", "no id to match to this sheet")
    }

    func testAReplyToANamedPasteStillNeedsItsIdAfterTheOwnerChanges() throws {
        let fake = Fake()
        let m = started(fake, reply: nil)
        fake.holdPaste = true
        m.provider(.signInPaste("made-up"))
        m.provider(.sendPaste)
        m.snapshot?.owner?.capabilities = nil
        let answer = try XCTUnwrap(fake.heldPaste.popLast())
        answer(["ok": true, "owner": "daemon", "state": "done", "outcome": "signed_in"])
        assertCLIRequests(requests(fake), [pasteA])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
    }

    func testANamedPasteRefusedAsOtherAttemptUsesNoTextAndEndsUnseen() {
        let fake = Fake()
        let m = started(fake, reply: ["owner": "daemon", "ok": false, "error": ["code": "other_attempt"]])
        m.provider(.signInPaste("made-up"))
        m.provider(.sendPaste)
        m.provider(.sendPaste)
        assertCLIRequests(requests(fake), [pasteA])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.paste, "")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "ended")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
    }

    func testAFinalNamingAnotherAttemptNeverBecomesThisSheetsVerdict() async {
        let fake = Fake()
        var other = doneA
        other["pending"] = "B"
        let m = started(fake, reply: other)
        await waitUntil { m.settings.providers.sheet?.signIn.phase == "ended" }
        assertCLIRequests(requests(fake), [["action": "siwc_status"]])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
        XCTAssertEqual(m.settings.providers.sheet?.page, .chatgpt)
    }

    func testAnAnswerAboutNoAttemptIsNotKnownWhenTheCLINamesAttempts() async {
        var missing = doneA
        missing.removeValue(forKey: "pending")
        for reply in [missing, ["owner": "daemon", "state": "idle"]] {
            let fake = Fake()
            let m = started(fake, reply: reply)
            await waitUntil { m.settings.providers.sheet?.signIn.phase == "ended" }
            XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
            XCTAssertEqual(m.settings.providers.sheet?.page, .chatgpt)
        }
    }

    func testTheQuitPathSendsOneNamedCancel() {
        for id in ["A", "B", nil] as [String?] {
            let fake = Fake()
            let m = started(fake, reply: nil)
            fake.quitAnswer = ["owner": "daemon", "state": "cancelled", "outcome": "cancelled"]
            fake.quitAnswer?["pending"] = id
            m.prepareToQuit()
            assertCLIRequests(fake.quitCalls, [cancelA])
            XCTAssertEqual(DaemonSignInFile.read(m.daemonSignInFile)?.pending, id == "A" ? nil : "A")
            DaemonSignInFile.remove(m.daemonSignInFile)
        }
    }

    func testClosingTheWindowDoesNotRetryAnUnsupportedNamedCancel() {
        let fake = Fake()
        let m = started(fake, reply: ["ok": false, "error": ["code": "owner_protocol_unsupported"]])
        m.settings(.closed)
        m.snapshot?.owner?.capabilities = nil
        m.provider(.refresh)
        assertCLIRequests(requests(fake), [cancelA])
        XCTAssertEqual(m.settings.providers.earlierSignInNote, "not_confirmed")
    }

    func testAnEarlierAttemptsFinalIsLearnedByItsNamedCancelAtLaunch() {
        for signedIn in [false, true] {
            let fake = Fake()
            let m = attempts(fake)
            let final = doneA
            fake.answers["subscription"] = { _ in fake.status = Self.status(chatgpt: signedIn); return final }
            XCTAssertTrue(DaemonSignInFile.write(.init(pending: "A", expiresAt: nil), m.daemonSignInFile))
            m.settings(.pane(.providers))
            assertCLIRequests(requests(fake), [cancelA])
            XCTAssertEqual(fake.calls.map(\.operation), ["status", "subscription", "status"])
            XCTAssertEqual(m.settings.providers.earlierSignInNote, signedIn ? "signed_in" : "ended")
            XCTAssertNil(DaemonSignInFile.read(m.daemonSignInFile))
        }
    }

    func testAnEarlierOtherAttemptHasOnlyANeutralNote() {
        let fake = Fake()
        let m = attempts(fake)
        var status = Self.status(chatgpt: true)
        status["capabilities"] = fake.status?["capabilities"]
        fake.status = status
        fake.answers["subscription"] = { _ in ["ok": false, "error": ["code": "other_attempt"]] }
        XCTAssertTrue(DaemonSignInFile.write(.init(pending: "A", expiresAt: nil), m.daemonSignInFile))
        m.settings(.pane(.providers))
        m.provider(.refresh)
        assertCLIRequests(requests(fake), [cancelA])
        XCTAssertEqual(m.settings.providers.earlierSignInNote, "ended")
        XCTAssertNil(DaemonSignInFile.read(m.daemonSignInFile))
    }

    func testAWaitModeFinalNamingAnotherAttemptThanItsEventIsNotKnown() {
        for (cli, pending, expected) in [(true, "B", "error"), (true, "A", "signed_in"), (false, "B", "signed_in")] {
            let fake = Fake()
            let m = attempts(fake, cli: cli, owner: false)
            m.snapshot?.owner = nil
            childStart(fake)
            open(m)
            m.provider(.signIn)
            fake.authorizePending = "A"
            fake.authorize?(URL(string: "https://example.test/authorize")!, 1_900_000_000)
            fake.ended?(["owner": "this_process", "pending": pending, "state": "done", "outcome": "signed_in"])
            XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, expected)
            XCTAssertNil(SignInChildFile.read(recordFile))
        }
    }

    func testAnUnansweredOrFinishingNamedCancelFollowsWithStatus() {
        for state in [nil, "uncertain", "cancelling", "finishing"] as [String?] {
            let fake = Fake()
            let m = started(fake, reply: nil)
            let final = doneA
            fake.answers["subscription"] = { body in
                if body["action"] as? String == "siwc_status" { return final }
                if state == "uncertain" { return ["ok": false, "error": ["code": "uncertain"]] }
                return state.map { ["owner": "daemon", "state": $0, "pending": "A"] }
            }
            m.provider(.cancelSignIn)
            assertCLIRequests(requests(fake), [cancelA, ["action": "siwc_status"]])
            XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "signed_in")
        }
    }
}
