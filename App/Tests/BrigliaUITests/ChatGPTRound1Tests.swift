import XCTest
import HostKit
import StarterCore
@testable import BrigliaUI

/// B3b review round 1: one test (or more) per finding and note, against the same stand-ins as `ChatGPTTests`.
extension ChatGPTTests {
    func daemonWaiting(_ fake: Fake, url: String = "https://auth.openai.com/a?state=s1") {
        let previous = fake.answers["subscription"]
        fake.answers["subscription"] = { body in
            if body["action"] as? String == "siwc_start" {
                return ["ok": true, "owner": "daemon", "state": "waiting", "url": url, "expires_at": 1_900_000_000, "pending": "p1"]
            }
            return previous?(body) ?? ["ok": true, "owner": "daemon", "state": "waiting"]
        }
    }

    // MARK: Finding 1: a cancel that comes after the sign-in completed says what happened

    func testACancelAfterTheBrowserFinishedSaysTheSignIn() async {
        let fake = Fake()
        fake.holdStatus = true
        fake.answers["subscription"] = { body in
            switch body["action"] as? String {
            case "siwc_start"?: return ["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/a", "expires_at": 1_900_000_000]
            // The attempt had already ended (signed in) when the cancel arrived: the CLI answers "idle".
            case "siwc_cancel"?: return ["ok": true, "owner": "daemon", "state": "idle"]
            default: return nil
            }
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        m.provider(.cancelSignIn)
        // Asked first whether the attempt is still this one (round 2): it is, so the cancel is sent.
        await waitUntil { !fake.heldStatus.isEmpty }
        guard let before = fake.heldStatus.popLast() else { return XCTFail("the attempt is asked about before the cancel") }
        before(["ok": true, "owner": "daemon", "state": "waiting"])
        XCTAssertEqual(fake.subscription("siwc_cancel").count, 1)
        await waitUntil { !fake.heldStatus.isEmpty }
        fake.status = Self.status(chatgpt: true)
        guard let after = fake.heldStatus.popLast() else { return XCTFail("the outcome is asked about, never taken for a cancel") }
        after(["ok": true, "owner": "daemon", "state": "done", "outcome": "signed_in"])
        let s = m.settings.providers.sheet?.signIn
        XCTAssertEqual(s?.state, "done")
        XCTAssertEqual(s?.outcome, "signed_in", "asked, never taken for a cancel")
    }

    func testALostCancelReplyIsAskedAboutAndAnUnknownOutcomeIsNeverSaidAsCancelled() async {
        let fake = Fake()
        var asked = 0
        fake.answers["subscription"] = { body in
            switch body["action"] as? String {
            case "siwc_start"?: return ["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/a", "expires_at": 1_900_000_000]
            case "siwc_cancel"?: return nil                                     // the reply is lost
            case "siwc_status"?:
                asked += 1
                // Still this attempt when the cancel is about to be sent; then Briglia started again meanwhile.
                return asked == 1 ? ["ok": true, "owner": "daemon", "state": "waiting"] : ["ok": true, "owner": "daemon", "state": "idle"]
            default: return nil
            }
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        let readsBefore = fake.calls.filter { $0.operation == "status" }.count
        m.provider(.cancelSignIn)
        XCTAssertEqual(fake.subscription("siwc_cancel").count, 1, "sent while the attempt was this one")
        let s = m.settings.providers.sheet?.signIn
        XCTAssertEqual(s?.phase, "ended")
        XCTAssertEqual(s?.state, "failed")
        XCTAssertEqual(s?.outcome, "error", "could not confirm: never 'did not complete'")
        XCTAssertGreaterThan(fake.calls.filter { $0.operation == "status" }.count, readsBefore, "the list is read again")
    }

    // MARK: Finding 2: a reopen judges an earlier child only from what is known

    func testAFailedReadOnReopenKeepsTheEarlierChildsRecordAndSaysNothing() {
        SignInChildFile.write(earlierRecord, recordFile)
        let fake = Fake()
        fake.state = .gone
        fake.status = nil                                                       // the providers cannot be read
        let m = model(fake)
        m.settings(.pane(.providers))
        XCTAssertNotNil(SignInChildFile.read(recordFile), "kept: nothing is known yet")
        XCTAssertNil(m.settings.providers.earlierSignInNote)
        // A later read that succeeds says what is true.
        fake.status = Self.status(chatgpt: true)
        m.provider(.refresh)
        XCTAssertEqual(m.settings.providers.earlierSignInNote, "signed_in")
        XCTAssertNil(SignInChildFile.read(recordFile))
    }

    func testAnEarlierChildWhoseStateCannotBeToldOrThatRunsPastItsDeadlineIsKept() {
        var record = earlierRecord
        SignInChildFile.write(record, recordFile)
        let fake = Fake()
        fake.state = .cannotTell
        var m = model(fake)
        m.settings(.pane(.providers))
        XCTAssertNotNil(SignInChildFile.read(recordFile), "whether it ended cannot be told: kept")
        XCTAssertNil(m.settings.providers.earlierSignInNote)
        // Alive past its browser deadline: it may still be saving, so it is shown as ending, never judged.
        record.expiresAt = Int(Date().timeIntervalSince1970) - 30
        SignInChildFile.write(record, recordFile)
        fake.state = .alive(stopped: false)
        m = model(fake)
        m.settings(.pane(.providers))
        XCTAssertEqual(m.settings.providers.earlierSignIn, record.expiresAt)
        XCTAssertTrue(m.settings.providers.earlierSignInEnding)
        XCTAssertNotNil(SignInChildFile.read(recordFile))
        XCTAssertNil(m.settings.providers.earlierSignInNote)
    }

    func testAnEarlierChildThatEndedWithoutChatGPTInTheListIsNotSaidUnfinished() {
        SignInChildFile.write(earlierRecord, recordFile)
        let fake = Fake()
        fake.state = .gone
        let m = model(fake)
        m.settings(.pane(.providers))
        XCTAssertEqual(m.settings.providers.earlierSignInNote, "ended", "a login saved without switching need not show as a provider")
    }

    // MARK: Finding 3: every answer belongs to its own attempt

    func testStartAgainWaitsForTheOldChildAndItsLateAnswersChangeNothing() {
        let fake = Fake()
        fake.answers["subscription"] = { _ in ["ok": false, "error": ["code": "no_owner"]] }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        fake.authorize?(URL(string: "https://auth.openai.com/first")!, 1_900_000_000)
        let first = fake.session
        let firstEnded = fake.ended
        m.settings.providers.sheet?.signIn.late = true
        m.provider(.startAgain)
        XCTAssertEqual(first?.cancelled, 1)
        XCTAssertEqual(fake.sessions.count, 1, "the new attempt waits for the old one to end")
        firstEnded?(["ok": false, "owner": "this_process", "state": "cancelled", "outcome": "cancelled"])
        XCTAssertEqual(fake.sessions.count, 2, "then it begins")
        fake.authorize?(URL(string: "https://auth.openai.com/second")!, 1_900_000_100)
        let second = SignInChildFile.read(recordFile)
        XCTAssertEqual(second?.expiresAt, 1_900_000_100)
        // A late, repeated answer of the first child: nothing changes on the second attempt.
        firstEnded?(["ok": false, "owner": "this_process", "state": "cancelled", "outcome": "cancelled"])
        let s = m.settings.providers.sheet?.signIn
        XCTAssertEqual(s?.phase, "waiting")
        XCTAssertEqual(s?.owner, .child)
        XCTAssertEqual(SignInChildFile.read(recordFile), second, "the second child's record kept")
        XCTAssertNotNil(m.signInSession)
    }

    func testAnOldAttemptsPollAnswerChangesNothingOnTheNextOne() async {
        let fake = Fake()
        fake.holdStatus = true
        fake.answers["subscription"] = { body in
            switch body["action"] as? String {
            case "siwc_start"?: return ["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/a", "expires_at": 1_900_000_000]
            case "siwc_cancel"?: return ["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"]
            default: return nil
            }
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        await waitUntil { !fake.heldStatus.isEmpty }
        let oldPoll = fake.heldStatus.removeFirst()
        m.provider(.cancelSignIn)
        await waitUntil { !fake.heldStatus.isEmpty }
        guard let before = fake.heldStatus.popLast() else { return XCTFail("the attempt is asked about before the cancel") }
        before(["ok": true, "owner": "daemon", "state": "waiting"])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.state, "cancelled")
        m.provider(.signIn)
        let attempt = m.settings.providers.sheet?.signIn.attempt
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "waiting")
        oldPoll(["ok": true, "owner": "daemon", "state": "done", "outcome": "signed_in"])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.attempt, attempt)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "waiting", "the first attempt's answer is not the second's")
        XCTAssertNil(m.settings.providers.sheet?.signIn.outcome)
    }

    // MARK: Finding 4: every wait is bounded

    func testAChildThatNeverGivesItsAddressIsStoppedAndTheSheetCanBeClosed() async {
        let fake = Fake()
        fake.answers["subscription"] = { _ in ["ok": false, "error": ["code": "no_owner"]] }
        let m = model(fake, startLimit: 0.05)
        open(m)
        m.provider(.signIn)
        XCTAssertEqual(m.settings.providers.sheet?.busy, true)
        await waitUntil { m.settings.providers.sheet?.signIn.phase == "ended" }
        XCTAssertEqual(fake.session?.cancelled, 1, "stopped while the app is its parent")
        XCTAssertEqual(m.settings.providers.sheet?.busy, false, "closable")
        XCTAssertTrue(fake.opened.isEmpty, "no browser was opened")
    }

    func testAChildThatDoesNotEndWhenToldLeavesAClosableSheetAndItsRecord() async {
        let fake = Fake()
        fake.answers["subscription"] = { _ in ["ok": false, "error": ["code": "no_owner"]] }
        let m = model(fake, stopLimit: 0.05)
        open(m)
        m.provider(.signIn)
        fake.authorize?(URL(string: "https://auth.openai.com/b")!, 1_900_000_000)
        m.provider(.cancelSignIn)
        await waitUntil { m.settings.providers.sheet?.signIn.phase == "ended" }
        let s = m.settings.providers.sheet?.signIn
        XCTAssertEqual(s?.state, "unknown")
        XCTAssertEqual(s?.outcome, "still_running")
        XCTAssertEqual(m.settings.providers.sheet?.busy, false, "closable")
        XCTAssertNotNil(SignInChildFile.read(recordFile), "the record stays for a later look")
        // No second child beside it.
        let ended = fake.ended
        m.settings.providers.sheet = ProviderSheet(page: .chatgpt)
        m.provider(.signIn)
        XCTAssertEqual(fake.sessions.count, 1)
        XCTAssertEqual(m.settings.providers.sheet?.status, "earlier_sign_in")
        // When it does end, its record goes with it.
        ended?(["ok": false, "owner": "this_process", "state": "cancelled", "outcome": "cancelled"])
        XCTAssertNil(SignInChildFile.read(recordFile))
        XCTAssertNil(m.signInSession)
    }

    func testADaemonThatStopsAnsweringEndsTheWaitAsNotKnown() async {
        let fake = Fake()
        fake.answers["subscription"] = { body in
            switch body["action"] as? String {
            case "siwc_start"?: return ["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/a", "expires_at": 1_900_000_000]
            default: return ["ok": false, "error": ["code": "no_owner"]]          // Briglia stopped meanwhile
            }
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        await waitUntil { m.settings.providers.sheet?.signIn.phase == "ended" }
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "error", "given up after three, as not known")
        XCTAssertEqual(fake.subscription("siwc_status").count, 3)
    }

    // MARK: Finding 5: the sign-in address is never logged

    func testARefusedOpeningOfTheSignInPageNeverLogsItsAddress() {
        let fake = Fake()
        daemonWaiting(fake, url: "https://auth.openai.com/oauth/authorize?state=secret-state-123&nonce=n-456")
        let m = model(fake, lab: true)
        var logged: [String] = []
        m.refusedOpening = { logged.append("REFUSED open \($0)") }
        open(m)
        m.provider(.signIn)
        XCTAssertEqual(logged.count, 1)
        XCTAssertFalse(logged.joined().contains("secret-state-123"))
        XCTAssertFalse(logged.joined().contains("n-456"))
        XCTAssertTrue(logged.joined().contains("https://auth.openai.com/oauth/authorize"), "what was refused is still named")
    }

    // MARK: Notes

    func testTheOptionalKeyIsOfferedOnlyWhenThisCLIServesItAndNoKeyIsSaved() {
        func ending(_ status: [String: Any]?) -> ProviderSheet.Page? {
            let fake = Fake()
            fake.answers["subscription"] = { _ in ["ok": true, "owner": "daemon", "state": "done", "outcome": "signed_in"] }
            let m = model(fake)
            open(m)
            fake.status = status
            m.provider(.signIn)
            return m.settings.providers.sheet?.page
        }
        XCTAssertEqual(ending(Self.status(chatgpt: true)), .voiceImages, "a fresh install: no OpenRouter key yet")
        XCTAssertEqual(ending(Self.status(chatgpt: true, openrouter: true)), .chatgpt, "a key is saved already")
        var keyOnly = Self.status(chatgpt: true)
        keyOnly["media"] = ["image_backend": "openRouter", "openai_key_optional": true]
        XCTAssertEqual(ending(keyOnly), .chatgpt, "a key saved for voice and images, with no OpenRouter row: the flag alone says so")
        var older = Self.status(chatgpt: true)
        older["media"] = ["image_backend": "openRouter"]
        XCTAssertEqual(ending(older), .chatgpt, "an older CLI does not route voice and images through OpenRouter")
        XCTAssertEqual(ending(nil), .chatgpt, "never from a list that could not be read")
    }

    func testAStartForwardedByTheChildToANewlyStartedBrigliaIsTheBrigliasAttempt() async {
        let fake = Fake()
        fake.answers["subscription"] = { body in
            body["action"] as? String == "siwc_start" ? ["ok": false, "error": ["code": "no_owner"]] : ["ok": true, "owner": "daemon", "state": "waiting"]
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        // Briglia started between the two requests: the child forwarded its start and printed the running Briglia's reply.
        fake.ended?(["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/c", "expires_at": 1_900_000_000])
        let s = m.settings.providers.sheet?.signIn
        XCTAssertEqual(s?.owner, .daemon)
        XCTAssertEqual(s?.phase, "waiting")
        XCTAssertEqual(fake.opened, [.link(URL(string: "https://auth.openai.com/c")!)])
        await waitUntil { !fake.subscription("siwc_status").isEmpty }
        XCTAssertFalse(fake.subscription("siwc_status").isEmpty, "asked about as the running Briglia's")
    }

    func testClosingTheSheetOrTheWindowOrQuittingCancelsTheAttemptByItsOwner() {
        let fake = Fake()
        daemonWaiting(fake)
        var m = model(fake)
        open(m)
        m.provider(.signIn)
        m.provider(.close)
        XCTAssertEqual(fake.subscription("siwc_cancel").count, 1, "closing the sheet")
        m = model(fake)
        open(m)
        m.provider(.signIn)
        m.settings(.closed)
        XCTAssertEqual(fake.subscription("siwc_cancel").count, 2, "closing the window")
        m = model(fake)
        open(m)
        m.provider(.signIn)
        XCTAssertNotNil(DaemonSignInFile.read(m.daemonSignInFile), "kept for the next launch")
        fake.quitAnswers["siwc_status"] = ["ok": true, "owner": "daemon", "state": "waiting", "pending": "p1"]
        fake.quitAnswers["siwc_cancel"] = ["ok": true, "owner": "daemon", "state": "cancelled", "outcome": "cancelled"]
        m.prepareToQuit()
        XCTAssertEqual(fake.quitCalls.map { $0["action"] as? String }, ["siwc_status", "siwc_cancel"], "quitting, answered before the app exits")
        XCTAssertNil(DaemonSignInFile.read(m.daemonSignInFile), "a confirmed cancel forgets it")
    }

    func testAnAttemptARunningBrigliaStillHasIsShownAfterAReopen() async {
        let fake = Fake()
        daemonWaiting(fake)
        var m = model(fake)
        open(m)
        m.provider(.signIn)
        // The app ends without a cancel (a crash): the next launch asks the running Briglia.
        m = model(fake)
        fake.answers["subscription"] = { _ in ["ok": true, "owner": "daemon", "state": "waiting", "pending": "p1", "expires_at": 1_900_000_000] }
        m.settings(.pane(.providers))
        XCTAssertEqual(m.settings.providers.earlierSignIn, 1_900_000_000)
        XCTAssertEqual(m.settings.providers.earlierSignInOwner, .daemon)
        XCTAssertTrue(m.settings.providers.earlierSignInCancellable)
        // It ends signed in: the pane says so (from the list read after it), and its record goes.
        fake.status = Self.status(chatgpt: true)
        fake.answers["subscription"] = { _ in ["ok": true, "owner": "daemon", "state": "done", "outcome": "signed_in"] }
        await waitUntil { m.settings.providers.earlierSignInNote != nil }
        XCTAssertEqual(m.settings.providers.earlierSignInNote, "signed_in")
        XCTAssertNil(m.settings.providers.earlierSignIn)
        XCTAssertNil(DaemonSignInFile.read(m.daemonSignInFile))
    }

    func testALostStartReplyIsAskedAboutBeforeAnythingIsSaid() {
        let fake = Fake()
        fake.answers["subscription"] = { body in
            switch body["action"] as? String {
            case "siwc_start"?: return ["ok": false, "error": ["code": "uncertain"]]
            case "siwc_status"?: return ["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/d", "expires_at": 1_900_000_000]
            default: return nil
            }
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "waiting", "the attempt the running Briglia has is taken up")
        XCTAssertEqual(fake.opened, [.link(URL(string: "https://auth.openai.com/d")!)])
    }

    func testTheBrowserOpensOnlyOnceTheChildIsRecorded() throws {
        let fake = Fake()
        fake.answers["subscription"] = { _ in ["ok": false, "error": ["code": "no_owner"]] }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        fake.session?.seen = nil                                                // the child cannot be read
        fake.authorize?(URL(string: "https://auth.openai.com/e")!, 1_900_000_000)
        XCTAssertTrue(fake.opened.isEmpty, "no record, no browser")
        XCTAssertEqual(fake.session?.cancelled, 1)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "not_recorded")
        // The record cannot be written: the same.
        let fake2 = Fake()
        fake2.answers["subscription"] = { _ in ["ok": false, "error": ["code": "no_owner"]] }
        let m2 = model(fake2)
        open(m2)
        m2.provider(.signIn)
        XCTAssertEqual(chmod(folder.path, 0o500), 0)
        defer { chmod(folder.path, 0o700) }
        fake2.authorize?(URL(string: "https://auth.openai.com/e")!, 1_900_000_000)
        XCTAssertTrue(fake2.opened.isEmpty)
        XCTAssertEqual(fake2.session?.cancelled, 1)
    }

    func testSetupWaitsForAnUnrecordedChildToEndBeforeOfferingSignInAgain() throws {
        for cannotWrite in [false, true] {
            let fake = Fake()
            childStart(fake)
            let m = model(fake)
            m.beginProviderSetup(choosing: true)
            m.setup(.provider(.choose(.chatgpt)))
            m.setup(.provider(.signIn))
            let authorize = try XCTUnwrap(fake.authorize)
            let ended = try XCTUnwrap(fake.ended)
            let url = URL(string: "https://auth.openai.com/e")!
            if cannotWrite {
                XCTAssertEqual(chmod(folder.path, 0o500), 0)
                defer { chmod(folder.path, 0o700) }
                authorize(url, 1_900_000_000)
            } else {
                fake.session?.seen = nil
                authorize(url, 1_900_000_000)
            }
            XCTAssertTrue(fake.opened.isEmpty)
            XCTAssertEqual(fake.session?.cancelled, 1)
            let s = try XCTUnwrap(m.settings.providers.sheet?.signIn)
            XCTAssertEqual(s.phase, "ended")
            XCTAssertEqual(s.outcome, "not_recorded")
            XCTAssertEqual(m.settings.providers.sheet?.busy, false, "Done stays available")
            XCTAssertFalse(m.settings.providers.needsProviderCheck)
            XCTAssertNil(m.settings.providers.setupSignInRetry)
            for lang in [Lang.en, .it] {
                let waiting = try XCTUnwrap(SignIn.sentence(state: s.state, outcome: s.outcome, l: L(lang),
                                                           inSetup: true, childEnding: s.stoppingUnrecordedChild))
                XCTAssertFalse(waiting.again)
                XCTAssertTrue(waiting.text.contains(lang == .en ? "Wait" : "Attendi"))
                XCTAssertTrue(waiting.text.contains(lang == .en ? "Done" : "Fine"))
            }
            m.setup(.provider(.signIn))
            XCTAssertEqual(fake.subscription("siwc_start").count, 1)
            XCTAssertEqual(fake.sessions.count, 1)

            fake.holdReads = true
            ended(["state": "cancelled", "outcome": "cancelled"])
            XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "not_recorded")
            XCTAssertEqual(m.settings.providers.setupSignInRetry, .refresh)
            let read = try XCTUnwrap(fake.heldReads.popLast())
            // Even after the callback, a record that cannot be read must still block another start.
            if cannotWrite { try Data("{not json".utf8).write(to: recordFile) }
            read(fake.status)
            if cannotWrite {
                XCTAssertFalse(m.settings.providers.needsProviderCheck)
                XCTAssertEqual(m.settings.providers.setupSignInRetry, .refresh)
                try FileManager.default.removeItem(at: recordFile)
                fake.holdReads = false
                m.setup(.provider(try XCTUnwrap(m.settings.providers.setupSignInRetry)))
            }
            let retry = try XCTUnwrap(m.settings.providers.setupSignInRetry)
            XCTAssertEqual(retry, .signIn)
            let stopped = try XCTUnwrap(m.settings.providers.sheet?.signIn)
            XCTAssertEqual(SignIn.sentence(state: stopped.state, outcome: stopped.outcome, l: L(.en),
                                           inSetup: true, childEnding: stopped.stoppingUnrecordedChild)?.again, true)
            m.setup(.provider(retry))
            XCTAssertEqual(fake.subscription("siwc_start").count, 2)
            XCTAssertEqual(fake.sessions.count, 2)
            XCTAssertNotEqual(m.settings.providers.sheet?.signIn.attempt, s.attempt)
        }
    }

    func testASavedSignInIsSentToTheFullSettingsAndTheKeysWordsWaitForTheRead() {
        XCTAssertTrue(SignIn.sentence(state: "done", outcome: "saved", l: L(.en))?.text.contains("open the full settings") == true)
        XCTAssertFalse(SignIn.sentence(state: "cancelled", outcome: "saved", l: L(.en))?.text.contains("Click ChatGPT") == true)
        // The optional key's result: nothing said of routing or of ChatGPT before the read that follows the save.
        let fake = Fake()
        fake.status = Self.status(chatgpt: true)
        fake.answers["probe"] = { _ in ["ok": true] }
        fake.answers["apply"] = { _ in fake.status = nil; return ["ok": true] }   // the read after the save fails
        let m = model(fake)
        m.settings(.pane(.providers))
        m.provider(.add)
        m.settings.providers.sheet?.page = .voiceImages
        m.provider(.addVoiceKey)
        m.provider(.key("sk-or-v1-made-up-for-tests"))
        m.provider(.saveOpenRouter)
        XCTAssertEqual(m.settings.providers.sheet?.readBack, "failed")
        XCTAssertNil(m.settings.providers.sheet?.mediaVia)
        XCTAssertNil(m.settings.providers.sheet?.chatgptInUse)
    }
}
