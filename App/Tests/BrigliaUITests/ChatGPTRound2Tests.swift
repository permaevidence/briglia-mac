import XCTest
import HostKit
import StarterCore
@testable import BrigliaUI

/// B3b review round 2: one test (or more) per finding and note, against the same stand-ins as `ChatGPTTests`.
extension ChatGPTTests {
    func childStart(_ fake: Fake) {
        fake.answers["subscription"] = { _ in ["ok": false, "error": ["code": "no_owner"]] }
    }

    // MARK: Finding 1: a confirmed Start again never leaves the sheet busy

    func testAStartAgainConfirmedWhileTheListIsReadIsClosableAndBeginsAfterTheRead() {
        let fake = Fake()
        childStart(fake)
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        fake.authorize?(URL(string: "https://auth.openai.com/first")!, 1_900_000_000)
        let firstEnded = fake.ended
        m.provider(.startAgain)
        // The Settings window comes back while the old child is being stopped: the list is read again, and that read is
        // slow.
        fake.holdReads = true
        m.settings(.opened)
        XCTAssertEqual(fake.heldReads.count, 1)
        firstEnded?(["ok": false, "owner": "this_process", "state": "cancelled", "outcome": "cancelled"])
        XCTAssertEqual(fake.sessions.count, 1, "nothing new begins on a list that is not fresh")
        XCTAssertNil(m.settings.providers.sheet?.signIn.phase)
        XCTAssertEqual(m.settings.providers.sheet?.busy, false, "the sheet can be closed meanwhile")
        // The read answers: the new attempt begins, on that same sheet.
        fake.holdReads = false
        fake.heldReads.removeFirst()(fake.status)
        XCTAssertEqual(fake.sessions.count, 2)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "starting")
    }

    func testAStartAgainWaitingForTheListNeverBeginsOnAnotherSheet() {
        let fake = Fake()
        childStart(fake)
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        fake.authorize?(URL(string: "https://auth.openai.com/first")!, 1_900_000_000)
        let firstEnded = fake.ended
        m.provider(.startAgain)
        fake.holdReads = true
        m.settings(.opened)
        firstEnded?(["ok": false, "owner": "this_process", "state": "cancelled", "outcome": "cancelled"])
        // The read fails: nothing begins, and the sheet stays closable.
        fake.holdReads = false
        fake.heldReads.removeFirst()(nil)
        XCTAssertEqual(fake.sessions.count, 1)
        XCTAssertEqual(m.settings.providers.sheet?.busy, false)
        m.provider(.close)
        XCTAssertNil(m.settings.providers.sheet)
        // Later reads succeed, and a new sheet is opened on ChatGPT: it begins nothing by itself.
        m.provider(.refresh)
        m.provider(.add)
        m.provider(.choose(.chatgpt))
        m.provider(.refresh)
        XCTAssertEqual(fake.sessions.count, 1, "a Start again belongs to its own sheet")
        XCTAssertNil(m.settings.providers.sheet?.signIn.phase)
    }

    // MARK: Finding 2: the running Briglia's attempt is known by its own id

    func testAnotherAttemptOfTheRunningBrigliaIsNeverTakenForThisOne() async {
        let fake = Fake()
        var polls = 0
        fake.answers["subscription"] = { body in
            switch body["action"] as? String {
            case "siwc_start"?:
                return ["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/a", "expires_at": 1_900_000_000, "pending": "A"]
            case "siwc_status"?:
                polls += 1
                // A ended unseen (signed in, say), and someone started B from Telegram; B is then cancelled.
                return polls == 1 ? ["ok": true, "owner": "daemon", "state": "waiting", "pending": "B", "expires_at": 1_900_000_500]
                                  : ["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"]
            default: return nil
            }
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        await waitUntil { m.settings.providers.sheet?.signIn.phase == "ended" }
        XCTAssertEqual(m.settings.providers.sheet?.signIn.state, "failed")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error", "not known: never B's verdict for A")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(polls, 1, "B is not followed")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error", "B's later cancellation changes nothing")
        XCTAssertTrue(fake.subscription("siwc_cancel").isEmpty, "B is never cancelled from A's sheet")
    }

    func testACancelIsSentOnlyWhileTheRunningBrigliaStillHasThisAttempt() async {
        let fake = Fake()
        fake.holdStatus = true
        fake.answers["subscription"] = { body in
            body["action"] as? String == "siwc_start"
                ? ["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/a", "expires_at": 1_900_000_000, "pending": "A"]
                : ["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"]
        }
        let other: [String: Any] = ["ok": true, "owner": "daemon", "state": "waiting", "pending": "B"]
        // Cancel.
        var m = model(fake)
        open(m)
        m.provider(.signIn)
        m.provider(.cancelSignIn)
        await waitUntil { !fake.heldStatus.isEmpty }
        guard let first = fake.heldStatus.popLast() else { return XCTFail("asked before the cancel") }
        first(other)
        XCTAssertTrue(fake.subscription("siwc_cancel").isEmpty, "another attempt is the current one: no cancel")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error")
        // Closing the sheet.
        fake.heldStatus.removeAll()
        m = model(fake)
        open(m)
        m.provider(.signIn)
        m.provider(.close)
        await waitUntil { !fake.heldStatus.isEmpty }
        guard let second = fake.heldStatus.popLast() else { return XCTFail("asked before the cancel") }
        second(other)
        XCTAssertTrue(fake.subscription("siwc_cancel").isEmpty)
        // Quitting.
        m = model(fake)
        open(m)
        m.provider(.signIn)
        fake.quitAnswers["siwc_status"] = other
        m.prepareToQuit()
        XCTAssertEqual(fake.quitCalls.map { $0["action"] as? String }, ["siwc_status"], "no cancel at quit either")
    }

    func testAVerdictTheListContradictsIsSaidAsNotKnown() async {
        func ending(chatgptAfter: Bool) async -> String? {
            let fake = Fake()
            fake.answers["subscription"] = { body in
                if body["action"] as? String == "siwc_start" {
                    return ["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/a", "expires_at": 1_900_000_000, "pending": "A"]
                }
                // A final answer names no attempt: here a later attempt's cancellation, seen after this one ended unseen.
                fake.status = ChatGPTTests.status(chatgpt: chatgptAfter)
                return ["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"]
            }
            let m = model(fake)
            open(m)
            m.provider(.signIn)
            await waitUntil { m.settings.providers.sheet?.signIn.phase == "ended" }
            return m.settings.providers.sheet?.signIn.outcome
        }
        let contradicted = await ending(chatgptAfter: true)
        XCTAssertEqual(contradicted, "error", "ChatGPT is signed in now, and was not when this attempt began: not known")
        let plain = await ending(chatgptAfter: false)
        XCTAssertEqual(plain, "cancelled", "nothing contradicts it: said as the CLI said it")
    }

    // MARK: Finding 3: "You are signed in" only while the list says so

    func testARecoveredSignedInAnswerAfterASignOutIsNotSaidAsSignedIn() async {
        let fake = Fake()
        // The attempt completed while the app was gone, and ChatGPT was signed out after it: the CLI still answers its
        // last result.
        fake.answers["subscription"] = { _ in ["ok": true, "owner": "daemon", "state": "done", "outcome": "signed_in"] }
        let m = model(fake)
        DaemonSignInFile.write(DaemonSignInRecord(pending: "p1", expiresAt: 1_900_000_000), m.daemonSignInFile)
        m.settings(.pane(.providers))
        await waitUntil { m.settings.providers.earlierSignInNote != nil }
        XCTAssertEqual(m.settings.providers.earlierSignInNote, "ended", "said from the list read after it: ChatGPT is not in it")
        XCTAssertNil(DaemonSignInFile.read(m.daemonSignInFile))
    }

    func testTheSignedInNoticeGoesOnceALaterListNoLongerShowsChatGPT() {
        SignInChildFile.write(earlierRecord, recordFile)
        let fake = Fake()
        fake.state = .gone
        fake.status = Self.status(chatgpt: true)
        let m = model(fake)
        m.settings(.pane(.providers))
        XCTAssertEqual(m.settings.providers.earlierSignInNote, "signed_in")
        fake.status = Self.status()                                             // signed out, in Terminal say
        m.provider(.refresh)
        XCTAssertNil(m.settings.providers.earlierSignInNote, "a present-tense notice holds only while the list says so")
    }

    // MARK: Finding 4: a boot whose id cannot be read proves nothing

    func testAChildWhoseBootCannotBeReadIsNeverRecordedNorOpened() {
        let fake = Fake()
        childStart(fake)
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        fake.session?.seen = ObservedChild(boot: Proc.unknownBoot, startTime: 7, unique: 99, imageVersion: 3)
        fake.authorize?(URL(string: "https://auth.openai.com/f")!, 1_900_000_000)
        XCTAssertTrue(fake.opened.isEmpty, "no record, no browser")
        XCTAssertNil(SignInChildFile.read(recordFile))
        XCTAssertEqual(fake.session?.cancelled, 1)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "not_recorded")
    }

    func testARecordAndAnObservationWithoutABootSendNothing() {
        let record = SignInChildRecord(identity: ProcessIdentity(pid: 4242, startTime: 7, boot: Proc.unknownBoot), unique: 99, imageVersion: 3,
                                       expiresAt: Int(Date().timeIntervalSince1970) + 300)
        let seen = ObservedChild(boot: Proc.unknownBoot, startTime: 7, unique: 99, imageVersion: 3)
        XCTAssertFalse(record.matches(seen), "two unreadable boots are not the same boot")
        if case .cannotTell = Proc.state(of: ProcessIdentity(pid: getpid(), startTime: 0, boot: Proc.unknownBoot)) {} else {
            XCTFail("a process recorded without a boot cannot be told")
        }
        SignInChildFile.write(record, recordFile)
        let fake = Fake()
        fake.observed = seen
        let m = model(fake)
        m.settings(.pane(.providers))
        XCTAssertNil(m.settings.providers.earlierSignIn, "whether it is still that child cannot be told")
        m.provider(.cancelEarlierSignIn)
        XCTAssertEqual(fake.signalled, [], "nothing sent")
        XCTAssertNotNil(SignInChildFile.read(recordFile), "kept")
    }

    // MARK: Note 1: closing the window cancels the attempt also while it starts or finishes

    func testClosingTheWindowWhileStartingStopsTheChildAndNeverOpensTheBrowser() {
        let fake = Fake()
        childStart(fake)
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "starting")
        m.settings(.closed)
        XCTAssertEqual(fake.session?.cancelled, 1, "stopped as the window goes")
        XCTAssertNil(m.settings.providers.sheet)
        fake.authorize?(URL(string: "https://auth.openai.com/g")!, 1_900_000_000)
        XCTAssertTrue(fake.opened.isEmpty, "no browser after the window has gone")
    }

    func testClosingTheWindowWhileFinishingCancelsTheRunningBrigliasAttempt() async {
        let fake = Fake()
        fake.answers["subscription"] = { body in
            switch body["action"] as? String {
            case "siwc_start"?: return ["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/a", "expires_at": 1_900_000_000, "pending": "A"]
            // The browser came back: Briglia is saving.
            case "siwc_status"?: return ["ok": true, "owner": "daemon", "state": "finishing", "pending": "A"]
            case "siwc_cancel"?: return ["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"]
            default: return nil
            }
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        await waitUntil { m.settings.providers.sheet?.signIn.phase == "finishing" }
        XCTAssertEqual(m.settings.providers.sheet?.busy, true)
        m.settings(.closed)
        XCTAssertEqual(fake.subscription("siwc_cancel").count, 1, "cancelled by its owner as the window goes")
        XCTAssertNil(m.settings.providers.sheet)
    }

    // MARK: Note 2: a child's forwarded start whose answer was lost

    func testAChildWhoseForwardedStartLostItsAnswerAsksTheRunningBriglia() {
        let lost: [[String: Any]?] = [["ok": false, "error": ["code": "uncertain", "message": "The connection to Briglia was lost; check siwc_status."]], nil]
        for answer in lost {
            let fake = Fake()
            fake.answers["subscription"] = { body in
                switch body["action"] as? String {
                case "siwc_start"?: return ["ok": false, "error": ["code": "no_owner"]]
                case "siwc_status"?:
                    return ["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/h", "expires_at": 1_900_000_000, "pending": "C"]
                default: return nil
                }
            }
            let m = model(fake)
            open(m)
            m.provider(.signIn)
            // Briglia started meanwhile: the child forwarded its start, and that answer was lost (or the child said nothing).
            fake.ended?(answer)
            let s = m.settings.providers.sheet?.signIn
            XCTAssertEqual(s?.owner, .daemon)
            XCTAssertEqual(s?.phase, "waiting")
            XCTAssertEqual(s?.daemonPending, "C")
            XCTAssertEqual(fake.opened, [.link(URL(string: "https://auth.openai.com/h")!)])
        }
    }

    func testAStartingChildsOwnRefusalIsSaidWithItsMessage() {
        let fake = Fake()
        childStart(fake)
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        fake.ended?(["ok": false, "error": ["code": "refused", "message": "ChatGPT sign-in could not start."]])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "ended")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.message, "ChatGPT sign-in could not start.")
        XCTAssertTrue(fake.subscription("siwc_status").isEmpty, "a refusal of its own is not a lost answer")
    }

    // MARK: Note 3: an earlier child's record is never written over while it may run

    func testAnEarlierRecordedChildThatMayStillRunHoldsANewOneBack() {
        let record = earlierRecord
        SignInChildFile.write(record, recordFile)
        let fake = Fake()
        childStart(fake)
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        XCTAssertEqual(m.settings.providers.sheet?.status, "earlier_sign_in")
        XCTAssertNil(fake.session, "no second child")
        XCTAssertEqual(SignInChildFile.read(recordFile), record, "its record is not written over")
        // One whose state cannot be told, long past its end, holds nothing back.
        var old = record
        old.expiresAt = Int(Date().timeIntervalSince1970) - 120
        SignInChildFile.write(old, recordFile)
        fake.state = .cannotTell
        m.provider(.signIn)
        XCTAssertNotNil(fake.session)
        XCTAssertNil(m.settings.providers.sheet?.status)
    }
}
