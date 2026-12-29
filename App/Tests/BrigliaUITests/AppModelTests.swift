import XCTest
import struct StarterCore.Adoption
@testable import BrigliaUI
@testable import HostKit

/// The app model against a made-up starter and a made-up CLI (implementation review round 2, findings 10 to 12).
/// Nothing here reaches the real starter, the real CLI, launchd or the system's power requests.
@MainActor
final class AppModelTests: XCTestCase {
    final class Outside {
        var sent: [HostRequest] = []
        /// Replies by request, in order; a request without one is held until `answer` is called.
        var replies: [(HostRequest) -> HostReply??] = []
        var held: [(HostRequest, (HostReply?) -> Void)] = []
        var cliCalls: [(body: [String: Any], operation: String, then: ([String: Any]?) -> Void)] = []
        var background: BackgroundItem = .enabled
        var heldByBriglia: Bool? = false
        var power: [Bool] = []
        var answer: (HostRequest) -> HostReply?? = { _ in .some(HostReply(code: "ok")) }
        /// What the model would have opened outside itself (nothing here reaches the system), and whether it "opens".
        var opened: [Opening] = []
        var opens = true
        var registered = 0
        // Stop using the app: unregister calls (each answered by `unregisterAnswers` or held), the checks, quits.
        var unregisters = 0
        var unregisterHeld: [(Bool) -> Void] = []
        var holdUnregister = false
        let checks = Checks()
        var quits = 0
    }

    /// What verification finds; read off the main thread, as the real checks are.
    final class Checks: @unchecked Sendable {
        private let lock = NSLock()
        private var values: (Bool?, Bool?, Bool?) = (false, false, false)
        private var foundOthers = false
        private var looks = 0
        private var stalled = false
        func set(label: Bool?, starter: Bool?, briglia: Bool?) { lock.lock(); values = (label, starter, briglia); lock.unlock() }
        /// A look that does not come back (as `launchctl` hanging would), until this is set false again (at most 10 s).
        var stall: Bool {
            get { lock.lock(); defer { lock.unlock() }; return stalled }
            set { lock.lock(); stalled = newValue; lock.unlock() }
        }
        func read() -> (Bool?, Bool?, Bool?) {
            let until = Date().addingTimeInterval(10)
            while stall, Date() < until { usleep(20_000) }
            lock.lock(); defer { lock.unlock() }; looks += 1; return values
        }
        var count: Int { lock.lock(); defer { lock.unlock() }; return looks }
        /// Another assistant than the first one runs.
        var others: Bool {
            get { lock.lock(); defer { lock.unlock() }; looks += 1; return foundOthers }
            set { lock.lock(); foundOthers = newValue; lock.unlock() }
        }
    }

    func model(_ o: Outside, setupDone: Bool = true, file given: URL? = nil) -> AppModel {
        let file = given ?? FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: file.appendingPathExtension("leave")) }
        let m = AppModel(outside: AppOutside(
            send: { request, reply in
                o.sent.append(request)
                // .some(nil) is "no reply at all"; nil is "hold it".
                if let decided = o.answer(request) { reply(decided) } else { o.held.append((request, reply)) }
            },
            cli: { body, operation, then in o.cliCalls.append((body, operation, then)) },
            background: { o.background },
            register: { o.registered += 1; o.background = .enabled },
            unregister: { done in
                o.unregisters += 1
                o.background = .notRegistered
                if o.holdUnregister { o.unregisterHeld.append(done) } else { done(true) }
            },
            leaveChecks: { let c = o.checks; return LeaveChecks(labelLoaded: { c.read().0 }, starterRunning: { c.read().1 }, brigliaRunning: { c.read().2 },
                                                                   othersRunning: { c.others }) }(),
            quit: { o.quits += 1 },
            heldByBriglia: { _ in o.heldByBriglia },
            power: { o.power.append($0) },
            onboardingFile: file,
            workspace: { o.opened.append($0); return o.opens }))
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = setupDone
        return m
    }
    let off = Screenshots.snap(view: "off", desired: "stopped")
    func terminalOwner(task: Bool = false) -> Snapshot {
        Screenshots.snap(view: "another_owner", owner: Screenshots.owner(kind: "terminal_chat", task: task), desired: "stopped")
    }

    // MARK: the Documents folder (the virtual Mac's first install)

    final class Looks: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0, main = false
        var answer: DocumentsAccess = .allowed
        func look() -> DocumentsAccess { lock.lock(); n += 1; main = main || Thread.isMainThread; lock.unlock(); return answer }
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
        var onMain: Bool { lock.lock(); defer { lock.unlock() }; return main }
    }

    func settle(_ m: AppModel, while busy: () -> Bool) {
        let deadline = Date().addingTimeInterval(30)
        while busy(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    func testTheDocumentsQuestionIsAskedOnlyOnAPressOffTheMainThreadAndRemembered() {
        let o = Outside()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        let m = model(o, file: file)
        let looks = Looks()
        m.documentsCheck = { _ in looks.look() }
        XCTAssertEqual(AppModel(outside: AppOutside(send: { _, r in r(nil) }, cli: { _, _, _ in }, background: { .enabled }, heldByBriglia: { _ in nil },
                                                    power: { _ in }, onboardingFile: file, workspace: { _ in false })).documentsCheck("/nowhere"), .unknown,
                       "a model made outside the app never looks at a real folder")
        // Nothing is looked at by itself: an answer not given yet is not read again.
        m.refreshDocuments()
        settle(m) { false }
        XCTAssertEqual(looks.count, 0)
        XCTAssertEqual(m.documents, .unknown)
        // The press asks; while macOS asks, the state says so, on the setup step and in settings too.
        m.setup(.allowDocuments)
        XCTAssertEqual(m.documents, .asking)
        XCTAssertEqual(m.settings.documents, .asking)
        settle(m) { m.documents == .asking }
        XCTAssertEqual(m.documents, .allowed)
        XCTAssertEqual(looks.count, 1)
        XCTAssertFalse(looks.onMain, "the look blocks while macOS asks: never on the main thread")
        // Remembered: a new model starts with the answer, and reading it again asks nothing new.
        let next = model(o, file: file)
        XCTAssertEqual(next.documents, .allowed)
        looks.answer = .refused                                        // turned off in System Settings meanwhile
        next.documentsCheck = { _ in looks.look() }
        next.settings(.pane(.permissions))
        settle(next) { next.documents == .allowed }
        XCTAssertEqual(next.documents, .refused)
        XCTAssertEqual(next.settings.documents, .refused)
    }

    func testAQuestionLeftOpenIsNotRememberedAsAnAnswer() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        var stored = Onboarding()
        stored.documents = "asking"
        XCTAssertTrue(JSONFile.write(stored, to: file))
        let m = model(Outside(), file: file)
        XCTAssertEqual(m.documents, .unknown, "the app quit while macOS asked: that is no answer")
        let looks = Looks()
        m.documentsCheck = { _ in looks.look() }
        m.refreshDocuments()
        settle(m) { false }
        XCTAssertEqual(looks.count, 0, "and nothing is asked again by itself")
    }

    func testFullAccessCoversTheDocumentsFolderAndNothingIsAsked() {
        let o = Outside()
        o.answer = { $0 == .probeAccess ? .some(HostReply(code: "ok", probe: AccessProbe.Report(state: .full, unavailable: []))) : .some(HostReply(code: "ok")) }
        let m = model(o)
        let looks = Looks()
        m.documentsCheck = { _ in looks.look() }
        m.settings(.pane(.permissions))
        XCTAssertTrue(m.fullAccess)
        m.perform(.allowDocuments)
        settle(m) { false }
        XCTAssertEqual(looks.count, 0)
        XCTAssertEqual(m.documents, .unknown)
        XCTAssertFalse(m.face.line.contains("Documents"))
    }

    func testWhatTheAppsOwnBrigliaFoundIsShownUntilTheAppHasItsOwnAnswer() {
        let m = model(Outside())
        m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(landing: "available"), own: true))
        XCTAssertEqual(m.documentsShown, .allowed)
        XCTAssertEqual(m.settings.documents, .allowed)
        m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(landing: "not_allowed"), own: true))
        XCTAssertEqual(m.documentsShown, .refused)
        m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(landing: "waiting"), own: true))
        XCTAssertEqual(m.documentsShown, .unknown, "waiting is no answer")
        // A Briglia in Terminal, or one a user LaunchAgent started: its answer is that app's, not this one's.
        m.take(Screenshots.snap(view: "another_owner", owner: Screenshots.owner(kind: "terminal_chat", landing: "available"), desired: "stopped"))
        XCTAssertEqual(m.documentsShown, .unknown)
        m.take(Screenshots.snap(view: "another_owner", owner: Screenshots.owner(kind: "terminal_daemon", landing: "not_allowed"), desired: "stopped"))
        XCTAssertEqual(m.documentsShown, .unknown)
    }

    func testTheDocumentsPageOfSystemSettingsGoesThroughTheOneOpener() {
        let o = Outside()
        let m = model(o)
        m.perform(.openDocumentsSettings)
        XCTAssertEqual(o.opened, [.link(BrigliaUI.Outside.filesAndFolders)])
    }

    // MARK: 10 — a start that failed is said

    func testAFirstStartThatCouldNotBeStoredIsSaid() {
        let o = Outside()
        let m = model(o)
        m.take(off)
        o.answer = { $0 == .start ? .some(HostReply(code: "error", refusal: "could_not_save")) : .some(HostReply(code: "ok")) }
        m.perform(.start)
        XCTAssertEqual(m.question, Questions.notSaved(m.l, again: .start), "the user pressed On and is told why it is still off")
        // The starter gave no answer at all.
        m.question = nil
        o.answer = { $0 == .start ? .some(nil) : .some(HostReply(code: "ok")) }
        m.perform(.start)
        XCTAssertEqual(m.question, Questions.noAnswer(m.l))
        // The tool folders could not be read.
        m.question = nil
        o.answer = { $0 == .start ? .some(HostReply(code: "error", refusal: "tool_folders")) : .some(HostReply(code: "ok")) }
        m.perform(.start)
        XCTAssertEqual(m.question, Questions.toolFolders(m.l))
    }

    func testAConsentThatCouldNotBeStoredStartsNothing() {
        let o = Outside()
        let m = model(o)
        m.take(Screenshots.snap(view: "off", desired: "stopped", established: false))
        o.answer = { $0 == .setConsent ? .some(HostReply(code: "error", refusal: "could_not_save")) : .some(HostReply(code: "ok")) }
        m.perform(.start)                                                 // the first-start question
        XCTAssertEqual(m.question, Questions.firstStart(m.l))
        m.answer(.start)
        XCTAssertFalse(o.sent.contains(.start))
        XCTAssertEqual(m.question, Questions.notSaved(m.l, again: .start))
    }

    func testASetupMoveThatBrigliaRefusesLaterComesBackToItsStep() {
        let o = Outside()
        let m = model(o, setupDone: false)
        m.settings.providers.status = ProviderStatus.parse(ProvidersTests.status(rows: true, active: "openrouter"))
        let terminal = terminalOwner()
        m.take(terminal)
        m.setup = .move(busy: false, problem: nil)
        var recorded = terminal
        recorded.pending = .init(id: "m1", kind: "move", phase: "handover")
        o.answer = { r in
            if case .beginMove = r { return .some(HostReply(code: "recorded", snapshot: recorded)) }
            return .some(HostReply(code: "ok"))
        }
        m.setup(.moveNow)
        guard case .done(let d) = m.setup else { return XCTFail("the last screen, while it moves") }
        XCTAssertEqual(d.state, "moving")
        // A task had started: Briglia refuses, the starter ends the operation with that outcome.
        var refused = terminalOwner(task: true)
        refused.outcome = .init(id: "m1", kind: "move", targetInstance: terminal.owner?.instanceID, view: "busy_ask",
                                at: Int(Date().timeIntervalSince1970))
        m.take(refused)
        XCTAssertEqual(m.setup, .move(busy: true, problem: nil), "the step with 'Move when idle', not a last screen that says Terminal")
        XCTAssertNil(m.question)
        // An outcome of some other operation changes nothing in setup.
        m.setup = .done(.init(state: "terminal", keepAwake: nil, laptop: false))
        refused.outcome = .init(id: "other", kind: "move", view: "busy_ask", at: Int(Date().timeIntervalSince1970))
        m.take(refused)
        guard case .done = m.setup else { return XCTFail() }
    }

    /// Beside `daemon --all` or another program that runs them, nothing can be moved from here: setup's last page says what the window says.
    func testSetupBesideOtherAssistantsEndsWithTheWordsOfTheMainWindow() {
        for supervisor in [true, false] {
            let m = model(Outside(), setupDone: false)
            m.settings.providers.status = ProviderStatus.parse(ProvidersTests.status(rows: true, active: "openrouter"))
            let s = Screenshots.snap(view: "supervised", owner: Screenshots.owner(kind: "supervised", supervisor: supervisor), desired: "stopped")
            m.take(s)
            m.setup = .email(.init())
            m.setup(.emailSkip)
            guard case .done(let d) = m.setup else { return XCTFail("setup did not reach its last screen: \(m.setup)") }
            for lang in Lang.allCases {
                let window = WindowModel.face(WindowInput(snapshot: s), lang: lang)
                XCTAssertEqual(window.row, "1")
                XCTAssertEqual(d.runsOutside(L(lang, name: window.name)), window.title + ". " + window.line)
            }
        }
        XCTAssertNil(SetupScreen.Done(state: "on", keepAwake: nil, laptop: false).runsOutside(L(.en, name: "Bree")))
    }

    func testAMoveBesideAnotherProgramsAssistantsSaysWhatHelps() {
        let o = Outside()
        let m = model(o, setupDone: false)
        m.take(terminalOwner())
        m.setup = .move(busy: false, problem: nil)
        o.answer = { r in
            if case .beginMove = r { return .some(HostReply(code: "refused", refusal: "supervised")) }
            return .some(HostReply(code: "ok"))
        }
        m.setup(.moveNow)
        XCTAssertEqual(m.setup, .move(busy: false, problem: "supervised"))
    }

    // MARK: 11 — an AgentMail edit that was left saves nothing and keeps nothing

    func testClosingSetupDuringTheKeyCheckSavesNothing() {
        let o = Outside()
        let m = model(o, setupDone: false)
        m.take(off)
        m.setup = .email(.init(entering: true, key: "am_fixture_0000"))
        m.setupWindow(visible: true)
        m.setup(.emailSave)
        XCTAssertEqual(o.cliCalls.count, 1)
        XCTAssertEqual(o.cliCalls[0].operation, "probe")
        m.setupWindow(visible: false)                                     // the window is closed while AgentMail is asked
        guard case .email(let closed) = m.setup else { return XCTFail() }
        XCTAssertEqual(closed.key, "", "the key does not stay in the model")
        o.cliCalls[0].then(["ok": true])                                  // the check comes back fine
        XCTAssertEqual(o.cliCalls.count, 1, "nothing is saved after the window was closed")
        // Closed before Save: the typed key goes too.
        m.setup = .email(.init(entering: true, key: "am_fixture_1111"))
        m.setupWindow(visible: false)
        guard case .email(let unsent) = m.setup else { return XCTFail() }
        XCTAssertEqual(unsent.key, "")
    }

    func testASaveThatFailsAfterSettingsWasLeftKeepsNoKey() {
        let o = Outside()
        let m = model(o)
        m.take(off)
        m.settings(.agentMailEdit)
        m.settings(.agentMailKey("am_fixture_0000"))
        m.settings(.agentMailSave)
        o.cliCalls[0].then(["ok": true])                                  // the check; the save itself runs now
        XCTAssertEqual(o.cliCalls.count, 2)
        m.settings(.closed)                                               // the window is closed during the save
        XCTAssertEqual(m.settings.agentMail.key, "am_fixture_0000", "the save is under way: it is waited for")
        o.cliCalls[1].then(["ok": false])
        XCTAssertEqual(m.settings.agentMail.key, "")
        XCTAssertFalse(m.settings.agentMail.editing)
    }

    func testASaveKeepsBothWhatTheCLISays() {
        let o = Outside()
        let m = model(o)
        m.take(off)
        m.settings(.agentMailEdit)
        m.settings(.agentMailKey("am_fixture_0000"))
        m.settings(.agentMailSave)
        o.cliCalls[0].then(["ok": true])
        o.cliCalls[1].then(["ok": true, "state": "pending", "warnings": ["agentmail: could not list inboxes"]])
        XCTAssertEqual(m.settings.agentMail.status, "saved_unchecked_idle", "pending and unchecked are both said")
        // In setup the unchecked save is said before the next step.
        let s = model(o, setupDone: false)
        s.take(off)
        s.setup = .email(.init(entering: true, key: "am_fixture_0000"))
        s.setup(.emailSave)
        o.cliCalls[2].then(["ok": true])
        o.cliCalls[3].then(["ok": true, "state": "applied", "warnings": ["agentmail: could not list inboxes"]])
        guard case .email(let e) = s.setup else { return XCTFail("the email step stays, with what happened") }
        XCTAssertEqual(e.status, "saved_unchecked")
        XCTAssertEqual(e.key, "")
    }

    // MARK: 12 — setup holds the Mac awake only on the confirmed choice

    func testTheSetupKeepAwakeRequestFollowsTheSavedChoiceNotTheSwitch() {
        let o = Outside()
        let m = model(o, setupDone: false)
        var saved = off
        saved.stored?.keepAwake = false
        o.answer = { $0 == .snapshot ? .some(HostReply(code: "ok", snapshot: saved)) : .some(HostReply(code: "ok")) }
        m.setup = .permissions(.init(access: .full, background: .enabled, keepAwake: false, keepAwakeState: "off", laptop: false))
        m.setupWindow(visible: true)
        m.poll()
        XCTAssertFalse(m.holdsSetupAssertion)
        // The user flips the switch on; the CLI's save is slow.
        m.setup(.keepAwake(true))
        m.poll()
        XCTAssertFalse(m.holdsSetupAssertion, "nothing is held on a choice that is not saved yet")
        guard case .permissions(let during) = m.setup else { return XCTFail() }
        XCTAssertEqual(during.keepAwakeState, "checking", "and 'Working' is not claimed")
        // Saved.
        o.cliCalls[0].then(["ok": true])
        XCTAssertTrue(m.holdsSetupAssertion)
        // The starter is lost (its background item was turned off): what was known is not known any more.
        o.background = .requiresApproval
        m.poll()
        XCTAssertFalse(m.holdsSetupAssertion, "nothing is held on a remembered choice")
        // A save that fails leaves the stored choice in charge.
        o.background = .enabled
        m.poll()
        XCTAssertFalse(m.holdsSetupAssertion, "the snapshot still says off")
        m.setup(.keepAwake(true))
        o.cliCalls[1].then(["ok": false])
        m.poll()
        XCTAssertFalse(m.holdsSetupAssertion)
    }

    func testTheLastScreenSaysNothingAboutSleepWhenTheChoiceIsNotKnown() {
        let o = Outside()
        let m = model(o, setupDone: false)
        m.settings.providers.status = ProviderStatus.parse(ProvidersTests.status(rows: true, active: "openrouter"))
        var unknown = off
        unknown.stored?.keepAwake = nil
        m.take(unknown)
        m.setup = .move(busy: false, problem: nil)
        m.poll()
        m.setup(.notNow)
        guard case .done(let d) = m.setup else { return XCTFail() }
        XCTAssertNil(d.keepAwake)
    }

    // MARK: the settings link

    func testALinkThatDidNotOpenIsSaid() {
        let o = Outside()
        var links = 0
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let m = AppModel(outside: AppOutside(send: { _, reply in reply(HostReply(code: "ok")) }, cli: { _, _, _ in }, background: { o.background },
                                             heldByBriglia: { _ in false }, power: { _ in },
                                             menuLink: { links += 1; return URL(string: "http://127.0.0.1:49152/start?t=x") }, onboardingFile: file,
                                             workspace: { o.opened.append($0); return o.opens }))
        m.onboarding.termsAccepted = Onboarding.termsVersion; m.onboarding.warningAccepted = Onboarding.warningVersion; m.onboarding.setupCompleted = true
        m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true))
        o.opens = false                                                   // the browser did not open it
        m.perform(.openFullSettings)
        XCTAssertEqual(links, 1)
        XCTAssertEqual(o.opened, [.link(URL(string: "http://127.0.0.1:49152/start?t=x")!)])
        XCTAssertEqual(m.question, Questions.couldNotOpen(m.l))
        m.question = nil
        o.opens = true
        m.perform(.openFullSettings)
        XCTAssertNil(m.question)
    }

    // MARK: review round 3

    func testTurnOffAnywayThatCouldNotBeSavedStaysTheSameOperations() {
        let o = Outside()
        let m = model(o)
        m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true))
        o.answer = { r in
            if case .stopAnyway = r { return .some(HostReply(code: "error", refusal: "could_not_save")) }
            return .some(HostReply(code: "ok"))
        }
        m.perform(.turnOffAnyway(id: "op-7"))
        XCTAssertEqual(m.question?.action, .turnOffAnyway(id: "op-7"), "asked again about that operation, never as a new Off of whatever runs now")
        // A Stop that names nothing is never offered for confirmation.
        m.question = nil
        o.answer = { r in
            if case .stop = r { return .some(HostReply(code: "error", refusal: "could_not_save")) }
            return .some(HostReply(code: "ok"))
        }
        m.perform(.stop(instance: nil, confirmed: false))
        XCTAssertEqual(m.question, Questions.notSaved(m.l, again: nil))
    }

    func testALostReplyIsNotReportedAsNothingChanged() {
        let o = Outside()
        let m = model(o)
        m.take(off)
        o.answer = { $0 == .start ? .some(nil) : .some(HostReply(code: "ok")) }
        m.perform(.start)
        XCTAssertEqual(m.question, Questions.noAnswer(m.l))
        XCTAssertFalse(m.question!.text.contains("Nothing was changed"))
    }

    func testTheOutcomeOfSetupsMoveIsHeardAlsoWhenItIsOld() {
        let o = Outside()
        let m = model(o, setupDone: false)
        m.settings.providers.status = ProviderStatus.parse(ProvidersTests.status(rows: true, active: "openrouter"))
        let terminal = terminalOwner()
        m.take(terminal)
        m.setup = .move(busy: false, problem: nil)
        var recorded = terminal
        recorded.pending = .init(id: "m1", kind: "move", phase: "handover")
        o.answer = { r in
            if case .beginMove = r { return .some(HostReply(code: "recorded", snapshot: recorded)) }
            return .some(HostReply(code: "ok"))
        }
        m.setup(.moveNow)
        // The Mac slept: the refusal is ten minutes old when the app sees it.
        var refused = terminalOwner(task: true)
        refused.outcome = .init(id: "m1", kind: "move", view: "busy_ask", at: Int(Date().timeIntervalSince1970) - 600)
        m.take(refused)
        XCTAssertEqual(m.setup, .move(busy: true, problem: nil))
    }

    func testClosingSetupDuringASaveThatFailsKeepsNoKey() {
        let o = Outside()
        let m = model(o, setupDone: false)
        m.take(off)
        m.setup = .email(.init(entering: true, key: "am_fixture_0000"))
        m.setupWindow(visible: true)
        m.setup(.emailSave)
        o.cliCalls[0].then(["ok": true])                                  // the check; the save itself runs now
        m.setupWindow(visible: false)                                     // the window is closed during the save
        o.cliCalls[1].then(["ok": false])                                 // and the save fails
        guard case .email(let e) = m.setup else { return XCTFail() }
        XCTAssertEqual(e.key, "")
    }

    func testLosingTheStarterDuringAKeepAwakeSaveReleasesTheMac() {
        let o = Outside()
        let m = model(o, setupDone: false)
        var saved = off
        saved.stored?.keepAwake = true
        o.answer = { $0 == .snapshot ? .some(HostReply(code: "ok", snapshot: saved)) : .some(HostReply(code: "ok")) }
        m.setup = .permissions(.init(access: .full, background: .enabled, keepAwake: true, keepAwakeState: "checking", laptop: false))
        m.setupWindow(visible: true)
        m.poll()
        XCTAssertTrue(m.holdsSetupAssertion, "the confirmed choice is on")
        m.setup(.keepAwake(false))                                        // the CLI's save is slow
        o.background = .requiresApproval                                  // and the background item is turned off meanwhile
        m.poll()
        XCTAssertFalse(m.holdsSetupAssertion, "nothing is held on a choice that cannot be checked any more")
    }

    // MARK: review round 4

    func testALostReplyToSetupsMoveClaimsNothingAndItsOutcomeIsStillHeard() {
        let o = Outside()
        let m = model(o, setupDone: false)
        let terminal = terminalOwner()
        m.take(terminal)
        m.setup = .move(busy: false, problem: nil)
        o.answer = { r in
            if case .beginMove = r { return .some(nil) }                  // recorded by the starter; the reply is lost
            return .some(HostReply(code: "ok"))
        }
        m.setup(.moveNow)
        XCTAssertEqual(m.setup, .move(busy: false, problem: "no_answer"), "not 'nothing was changed'")
        // The starter did record it, and Briglia refused busy: the choice comes back although setup never learned the id.
        var refused = terminalOwner(task: true)
        refused.outcome = .init(id: "m9", kind: "move", view: "busy_ask", at: Int(Date().timeIntervalSince1970))
        m.take(refused)
        XCTAssertEqual(m.setup, .move(busy: true, problem: nil))
    }

    func testClosingAndReopeningSetupDuringASaveThatFailsKeepsNoKey() {
        let o = Outside()
        let m = model(o, setupDone: false)
        m.take(off)
        m.setup = .email(.init(entering: true, key: "am_fixture_0000"))
        m.setupWindow(visible: true)
        m.setup(.emailSave)
        o.cliCalls[0].then(["ok": true])                                  // the save itself runs now
        m.setupWindow(visible: false)
        m.setupWindow(visible: true)                                      // closed and opened again before it returns
        o.cliCalls[1].then(["ok": false])
        guard case .email(let e) = m.setup else { return XCTFail() }
        XCTAssertEqual(e.key, "")
    }

    func testAnUnknownSavedChoiceHoldsNothingAlsoDuringASaveAndALateAnswerConfirmsNothing() {
        let o = Outside()
        let m = model(o, setupDone: false)
        var saved = off
        saved.stored?.keepAwake = true
        o.answer = { $0 == .snapshot ? .some(HostReply(code: "ok", snapshot: saved)) : .some(HostReply(code: "ok")) }
        m.setup = .permissions(.init(access: .full, background: .enabled, keepAwake: true, keepAwakeState: "checking", laptop: false))
        m.setupWindow(visible: true)
        m.poll()
        XCTAssertTrue(m.holdsSetupAssertion)
        // A save runs slowly, and meanwhile the starter's snapshots can no longer say what is saved.
        m.setup(.keepAwake(false))
        saved.stored?.keepAwake = nil
        m.poll()
        XCTAssertFalse(m.holdsSetupAssertion, "an unknown choice holds nothing, also while a save runs")
        // The starter is gone when a save of On answers late: nothing is confirmed without it.
        o.cliCalls[0].then(["ok": false])
        m.setup(.keepAwake(true))
        o.background = .requiresApproval
        m.poll()
        o.cliCalls[1].then(["ok": true])
        XCTAssertFalse(m.holdsSetupAssertion)
    }

    // MARK: review round 5 (notes)

    /// The outcome of setup's move can be seen in a snapshot before the request's own reply is known to be lost.
    /// It is not used up meanwhile: once the reply has said (or not said) whose it is, it is heard.
    func testAnOutcomeSeenBeforeTheReplyToSetupsMoveIsStillHeard() {
        func isMove(_ r: HostRequest) -> Bool { if case .beginMove = r { return true }; return false }
        var refused = terminalOwner(task: true)
        refused.outcome = .init(id: "m9", kind: "move", view: "busy_ask", at: Int(Date().timeIntervalSince1970))
        // The reply is lost.
        do {
            let o = Outside()
            let m = model(o, setupDone: false)
            m.take(terminalOwner())
            m.setup = .move(busy: false, problem: nil)
            o.answer = { isMove($0) ? nil : .some(HostReply(code: "ok")) }      // the move's reply is held
            m.setup(.moveNow)
            m.take(refused)                                               // a poll shows the outcome first
            XCTAssertEqual(m.setup, .move(busy: false, problem: nil), "nothing is said before the reply")
            let held = o.held.first { isMove($0.0) }
            XCTAssertNotNil(held)
            held?.1(nil)                                                  // and the reply never comes
            XCTAssertEqual(m.setup, .move(busy: true, problem: nil), "the choice comes back")
        }
        // The reply says "recorded", and by then the operation has already ended with that outcome.
        do {
            let o = Outside()
            let m = model(o, setupDone: false)
            m.settings.providers.status = ProviderStatus.parse(ProvidersTests.status(rows: true, active: "openrouter"))
            m.take(terminalOwner())
            m.setup = .move(busy: false, problem: nil)
            o.answer = { isMove($0) ? .some(HostReply(code: "recorded", snapshot: refused)) : .some(HostReply(code: "ok")) }
            m.setup(.moveNow)
            XCTAssertEqual(m.setup, .move(busy: true, problem: nil))
        }
    }

    /// A choice that was just saved does not stand against a snapshot that cannot say what is saved.
    func testAJustSavedChoiceHoldsNothingOnceTheSavedValueIsNotKnown() {
        let o = Outside()
        let m = model(o, setupDone: false)
        var saved = off
        saved.stored?.keepAwake = false
        o.answer = { $0 == .snapshot ? .some(HostReply(code: "ok", snapshot: saved)) : .some(HostReply(code: "ok")) }
        m.setup = .permissions(.init(access: .full, background: .enabled, keepAwake: false, keepAwakeState: "off", laptop: false))
        m.setupWindow(visible: true)
        m.poll()
        m.setup(.keepAwake(true))
        o.cliCalls[0].then(["ok": true])
        XCTAssertTrue(m.holdsSetupAssertion, "saved and confirmed")
        m.poll()
        XCTAssertTrue(m.holdsSetupAssertion, "the snapshot has not caught up yet: the confirmed choice stands for a moment")
        saved.stored?.keepAwake = nil                                     // right after it, the starter cannot say what is saved
        m.poll()
        XCTAssertFalse(m.holdsSetupAssertion, "not known is not known, also a second after a save")
    }

    // MARK: setup's last step without a working channel (design §20.6; the coordinator, 2026-12-08)

    /// An adopted install, off, with its permissions decision stored and these stored channel facts; setup ends after its email step.
    func lastStep(_ o: Outside, telegram: Bool?, phones: Int?, saved: Bool?, version: String? = nil) -> AppModel {
        var s = off
        if let version { s.stored?.version = version; s.adoption?.hostedEstablished = false }
        s.stored?.telegram = telegram; s.stored?.phonesPaired = phones; s.stored?.phoneSwitchSaved = saved
        o.answer = { $0 == .snapshot ? .some(HostReply(code: "ok", snapshot: s)) : .some(HostReply(code: "ok")) }
        let m = model(o, setupDone: false)
        m.poll()
        m.setup = .email(.init())
        m.setup(.emailSkip)
        return m
    }

    /// The last page lists what setup left open, follows it, and offers the way to finish it.
    func testTheLastStepListsWhatIsMissing() {
        func missing(_ m: AppModel) -> [SetupScreen.Missing]? {
            guard case .done(let d) = m.setup else { return nil }
            return d.missing
        }
        let o = Outside()
        let m = lastStep(o, telegram: false, phones: 0, saved: true, version: "0.2.88")
        XCTAssertEqual(missing(m), [], "nothing is missing")
        var s = m.snapshot
        for (passed, item) in [("less", SetupScreen.Missing.access(some: false)), ("partial", .access(some: true))] {
            s?.adoption?.permissionsPassed = passed
            let now = s
            o.answer = { $0 == .snapshot ? .some(HostReply(code: "ok", snapshot: now)) : .some(HostReply(code: "ok")) }
            m.poll()
            XCTAssertEqual(missing(m), [item])
            guard case .done(let d) = m.setup else { return XCTFail("\(m.setup)") }
            XCTAssertTrue(d.almostReady)
            XCTAssertEqual(m.setup.primary?.event, .turnOn, "it can be turned on all the same")
        }
        m.toolsSetup = "running"
        m.poll()
        XCTAssertEqual(missing(m), [.access(some: true), .toolsLoading])
        guard case .done(let d) = m.setup, d.canGiveAccess else { return XCTFail("\(m.setup)") }
        let done = m.setup
        m.setup(.giveAccess)
        guard case .permissions = m.setup else { return XCTFail("not the step for the access: \(m.setup)") }
        m.setup = done
        m.toolsSetup = "failed"
        o.background = .requiresApproval
        m.refreshBackground()
        m.poll()
        XCTAssertNil(m.snapshot, "without its background item the starter is not asked")
        XCTAssertEqual(missing(m), [.background, .access(some: true), .tools])
        guard case .done(let e) = m.setup else { return XCTFail("\(m.setup)") }
        XCTAssertFalse(e.canGiveAccess, "nothing could save it now")
    }

    /// Only a download that goes on is nothing to finish.
    func testToolsStillLoadingAreNotMissing() {
        XCTAssertFalse(SetupScreen.Done(state: "off", keepAwake: nil, laptop: false, missing: [.toolsLoading]).almostReady)
        XCTAssertTrue(SetupScreen.Done(state: "off", keepAwake: nil, laptop: false, missing: [.toolsLoading, .provider]).almostReady)
    }

    func testSetupEndsOnTheStepThatIsLeftWhenItIsKnownThatThereIsNoWorkingChannel() {
        let o = Outside()
        let m = lastStep(o, telegram: false, phones: 0, saved: true)
        guard case .done(let d) = m.setup else { return XCTFail("setup did not reach its last screen: \(m.setup)") }
        XCTAssertTrue(d.noChannel, "no Telegram and no paired phone: not a plain Done")
        XCTAssertEqual(d.state, "off")
        // Later: setup ends, nothing is opened, and the main window keeps its explanation (needs(channel)).
        m.setup(.finish)
        XCTAssertTrue(m.onboarding.setupCompleted)
        XCTAssertEqual(o.opened, [])
        XCTAssertEqual(m.face.banner?.action, .pair)
    }

    func testOpenFullSettingsOnTheLastStepEndsSetupAndOpensBrigliasOwnSettings() {
        let o = Outside()
        let m = lastStep(o, telegram: false, phones: 1, saved: false)       // a paired phone whose saved switch is off is no channel
        guard case .done(let d) = m.setup, d.noChannel else { return XCTFail("not the step that is left: \(m.setup)") }
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("Briglia settings.command")
        addTeardownBlock { try? FileManager.default.removeItem(at: script) }
        m.setup(.openFullSettings)
        XCTAssertTrue(m.onboarding.setupCompleted)
        XCTAssertEqual(o.opened, [.terminal(script)], "Briglia is off: its own settings, in Terminal")
        // The main window's banner for that phone goes where its switch is: full settings, not the pairing window.
        XCTAssertEqual(m.face.banner?.action, .openFullSettings)
    }

    /// Beta B design §6: the same last step offers pairing in the app; setup ends, and the pairing window is asked for.
    func testPairOnTheLastStepEndsSetupAndAsksForThePairingWindow() {
        let o = Outside()
        let m = lastStep(o, telegram: false, phones: 1, saved: false)
        guard case .done(let d) = m.setup, d.noChannel else { return XCTFail("not the step that is left: \(m.setup)") }
        m.setup(.pair)
        XCTAssertTrue(m.onboarding.setupCompleted)
        XCTAssertTrue(m.pairingWanted, "the view layer opens the pairing window")
        XCTAssertEqual(o.opened, [], "nothing else is opened")
    }

    /// The page says what being on means. Its one button is the consent and the first start, without a second question.
    func testTheLastStepTurnsBrigliaOnWhenOneCanChatHere() {
        func last(_ o: Outside, version: String = "0.2.88") -> AppModel {
            let m = lastStep(o, telegram: false, phones: 0, saved: true, version: version)
            o.sent = []
            return m
        }
        var o = Outside(), m = last(o)
        guard case .done(let d) = m.setup, d.turnsOn, !d.noChannel else { return XCTFail("not the last step: \(m.setup)") }
        XCTAssertEqual(m.setup.primary?.event, .turnOn)
        m.setup(.turnOn)
        XCTAssertTrue(m.onboarding.setupCompleted)
        XCTAssertNil(m.question)
        XCTAssertEqual(o.sent.filter { $0 != .snapshot }, [.setConsent, .start])

        // The consent is not saved: nothing starts, and the window says why.
        o = Outside(); m = last(o)
        let snapshot = o.answer
        o.answer = { $0 == .setConsent ? .some(HostReply(code: "error", refusal: "could_not_save")) : snapshot($0) }
        m.setup(.turnOn)
        XCTAssertEqual(o.sent.filter { $0 != .snapshot }, [.setConsent])

        // Pairing first, or an older CLI: nothing is turned on.
        o = Outside(); m = last(o)
        m.setup(.pair)
        XCTAssertTrue(m.pairingWanted)
        XCTAssertEqual(o.sent.filter { $0 != .snapshot }, [])
        o = Outside(); m = last(o, version: "0.2.87")
        XCTAssertEqual(m.setup.primary?.event, .pair)

        // It runs by now: the button only ends the setup.
        o = Outside(); m = last(o)
        guard var running = m.snapshot else { return XCTFail("no status") }
        (running.view, running.desired, running.owner, running.ownerIsOwnChild) = ("running", "running", Screenshots.owner(), true)
        o.answer = { $0 == .snapshot ? .some(HostReply(code: "ok", snapshot: running)) : .some(HostReply(code: "ok")) }
        m.settings.providers.status = ProviderStatus.parse(ProvidersTests.status(rows: true, active: "openrouter"))
        m.poll()
        m.setup(.turnOn)
        XCTAssertTrue(m.onboarding.setupCompleted)
        XCTAssertEqual(o.sent.filter { $0 != .snapshot }, [])
    }

    func testAWorkingChannelOrFactsThatAreNotKnownEndOnAPlainDone() {
        let cases: [(Bool?, Int?, Bool?)] = [(true, 0, true), (false, 1, true), (nil, 0, true), (false, nil, true), (false, 0, nil)]
        for (telegram, phones, saved) in cases {
            let o = Outside()
            let m = lastStep(o, telegram: telegram, phones: phones, saved: saved)
            guard case .done(let d) = m.setup else { return XCTFail("setup did not reach its last screen: \(m.setup)") }
            XCTAssertFalse(d.noChannel, "Telegram \(String(describing: telegram)), phones \(String(describing: phones)), switch \(String(describing: saved))")
        }
    }

    func testAChannelConnectedWhileTheLastStepIsShownTurnsItIntoAPlainDone() {
        let o = Outside()
        let m = lastStep(o, telegram: false, phones: 0, saved: true)
        guard case .done(let before) = m.setup, before.noChannel else { return XCTFail("not the step that is left: \(m.setup)") }
        var connected = off
        connected.stored?.telegram = true; connected.stored?.phonesPaired = 0
        o.answer = { $0 == .snapshot ? .some(HostReply(code: "ok", snapshot: connected)) : .some(HostReply(code: "ok")) }
        m.poll()
        guard case .done(let after) = m.setup else { return XCTFail("setup left its last screen: \(m.setup)") }
        XCTAssertFalse(after.noChannel, "Telegram was connected meanwhile (for example from the full settings)")
    }

    /// [Register again] registers once and reads the status back; it never registers by itself, and never over the
    /// user's own "off" in System Settings (Beta B design §4.2).
    func testRegisterAgainIsOneManualRegistration() {
        let o = Outside()
        o.background = .notRegistered
        let m = model(o)
        m.refreshBackground()
        XCTAssertEqual(o.registered, 0, "nothing registers by itself")
        m.perform(.registerAgain)
        XCTAssertEqual(o.registered, 1)
        XCTAssertEqual(m.background, .enabled)
        m.perform(.registerAgain)
        XCTAssertEqual(o.registered, 1, "already registered: nothing more")
        o.background = .requiresApproval
        m.refreshBackground()
        m.perform(.registerAgain)
        XCTAssertEqual(o.registered, 1, "the user's own off stands")
    }

    func testRegistrationIsStillExpectedDuringSetupUnlessTheUserLeaves() {
        let o = Outside()
        let m = model(o)
        m.perform(.openSetup)
        let reopened = JSONFile.read(Onboarding.self, at: m.onboardingFile).value
        XCTAssertEqual(reopened?.setupCompleted, false)
        XCTAssertEqual(reopened?.registrationRequested, true)

        let returning = model(o, setupDone: false)
        returning.onboarding.registrationRequested = false
        o.background = .notRegistered
        returning.perform(.registerAgain)
        XCTAssertEqual(JSONFile.read(Onboarding.self, at: returning.onboardingFile).value?.registrationRequested, true)
    }

    func testPlacementRefusesNotFoundWhileRegistrationSaveIsPending() {
        enum Retry { case poll, save, quit }
        for retry in [Retry.poll, .save, .quit] {
            let root = AppModel.realTemporaryDirectory().appendingPathComponent("briglia-registration-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = HostPaths(support: root.appendingPathComponent("host"))
            XCTAssertTrue(JSONFile.write(Adoption(executable: "/test/briglia", dataRoot: "/test/data"), to: paths.adoption))
            var reset = Onboarding()
            reset.registrationRequested = false
            XCTAssertTrue(JSONFile.write(reset, to: paths.onboarding))
            XCTAssertTrue(AppPlacement.starterHealthy(.notFound, paths: paths))

            var background = BackgroundItem.notRegistered
            var writes = 0
            let m = AppModel(outside: AppOutside(background: { background }, register: { background = .enabled },
                                                 onboardingFile: paths.onboarding, writeOnboarding: { record, file in
                writes += 1
                return writes > 2 && JSONFile.write(record, to: file)
            }))
            m.perform(.registerAgain)
            XCTAssertEqual(writes, 1)
            XCTAssertEqual(m.onboarding.registrationRequested, true)
            XCTAssertEqual(JSONFile.read(Onboarding.self, at: paths.onboarding).value, reset)
            XCTAssertFalse(AppPlacement.starterHealthy(.notFound, paths: paths))
            XCTAssertTrue(AppPlacement.starterHealthy(.passed, paths: paths))

            m.poll() // A second failure must leave the retry owed.
            XCTAssertEqual(writes, 2)
            XCTAssertFalse(AppPlacement.starterHealthy(.notFound, paths: paths))
            switch retry {
            case .poll: m.poll()
            case .save: m.settings(.language(.it))
            case .quit: m.prepareToQuit()
            }
            XCTAssertEqual(writes, 3)
            XCTAssertEqual(JSONFile.read(Onboarding.self, at: paths.onboarding).value?.registrationRequested, true)
            XCTAssertFalse(AppPlacement.starterHealthy(.notFound, paths: paths), "the saved intent now requires registration")
            m.prepareToQuit()
            XCTAssertEqual(writes, 3, "a confirmed save ends retries")
            XCTAssertTrue(JSONFile.write(reset, to: paths.onboarding))
            XCTAssertTrue(AppPlacement.starterHealthy(.notFound, paths: paths), "a later leave can excuse notFound again")
        }
    }

    func testReadableRegistrationBeforeAdoptionStillNeedsAConfirmedSave() {
        var background = BackgroundItem.notRegistered
        var writes = 0
        let m = AppModel(outside: AppOutside(background: { background }, register: { background = .requiresApproval },
                                             writeOnboarding: { record, file in
            writes += 1
            return JSONFile.write(record, to: file) && writes > 1 // First folder flush fails after rename.
        }))
        defer { try? FileManager.default.removeItem(at: m.supportFolder) }
        m.perform(.registerAgain)
        XCTAssertEqual(JSONFile.read(Onboarding.self, at: m.onboardingFile).value?.registrationRequested, true)
        XCTAssertFalse(AppPlacement.starterHealthy(.notFound, paths: m.installPaths))
        XCTAssertNil(FileLock(m.onboardingFile, exclusive: true, blocking: false, createFolder: false))
        m.poll()
        XCTAssertEqual(writes, 2)
        XCTAssertTrue(AppPlacement.starterHealthy(.notFound, paths: m.installPaths), "normal pre-adoption policy resumes")
    }

    // MARK: Stop using the app (Beta B design §7.1)

    func leaveFile(_ m: AppModel, _ file: URL) -> LeaveRecord? { JSONFile.read(LeaveRecord.self, at: file.appendingPathExtension("leave")).value }

    /// Waits on the main run loop until `done` holds (verification runs off the main thread).
    func wait(_ m: AppModel, seconds: Double = 3, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { m.advanceLeave(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// The starter of these tests, and the passes it has begun.
    private var passes = 0
    func stamped(_ s: Snapshot, pass: Int, begun: Int, starter: String = "s1") -> Snapshot {
        var s = s
        s.starter = starter
        s.pass = pass
        s.begun = begun
        return s
    }
    /// A snapshot from a pass the starter began after now: it first answers a request sent now with what it shows (and
    /// the passes it has begun so far), and the pass after those is the one returned (each later one later still).
    func fresh(_ m: AppModel, _ s: Snapshot) -> Snapshot {
        passes += 1
        let shown = m.snapshot ?? Snapshot.empty(at: 0)
        m.take(stamped(shown, pass: shown.starter == "s1" ? (shown.pass ?? passes) : passes, begun: passes))
        passes += 1
        return stamped(s, pass: passes, begun: passes)
    }
    func isStop(_ r: HostRequest) -> Bool { if case .stop = r { return true } else { return false } }

    /// The background part is turned off in System Settings and the first assistant ends with it. The app looks for the rest.
    func testWithoutTheBackgroundPartTheAppSaysThatTheOthersMayGoOn() {
        let o = Outside()
        o.background = .requiresApproval
        let m = model(o)
        addTeardownBlock { try? FileManager.default.removeItem(at: m.supportFolder) }
        let short = "It is turned off in System Settings."
        m.lang = .en
        o.checks.others = true
        m.poll()
        settle(m) { false }
        XCTAssertEqual(o.checks.count, 0, "nothing is set up: there is nothing to look for")
        XCTAssertEqual(m.face.line, short)
        XCTAssertTrue(JSONFile.write(Adoption(executable: "/test/briglia", dataRoot: "/test/data"), to: m.installPaths.adoption))
        m.poll()
        settle(m) { m.face.line == short }
        XCTAssertEqual(m.face.line, short + " Your other assistants may keep running until you restart this Mac.")
        // After the restart nothing runs any more, and it is not said again.
        o.checks.others = false
        m.poll()
        settle(m) { m.face.line != short }
        XCTAssertEqual(m.face.line, short)
        // Allowed again and turned off once more: what was found before does not count for a moment.
        o.checks.others = true
        m.poll()
        settle(m) { m.face.line == short }
        o.background = .enabled
        m.poll()
        o.checks.others = false
        o.background = .requiresApproval
        m.poll()
        XCTAssertEqual(m.face.line, short)
    }

    func testWithOneAssistantOthersAreNeverMentionedWhileItIsStillEnding() {
        let o = Outside()
        let m = model(o)
        addTeardownBlock { try? FileManager.default.removeItem(at: m.supportFolder) }
        m.lang = .en
        XCTAssertTrue(JSONFile.write(Adoption(executable: "/test/briglia", dataRoot: "/test/data"), to: m.installPaths.adoption))
        o.checks.set(label: true, starter: true, briglia: true)
        o.background = .requiresApproval
        // A later look starts only once the result of the one before was taken in.
        settle(m) {
            m.poll()
            XCTAssertEqual(m.face.line, "It is turned off in System Settings.")
            return o.checks.count < 3
        }
        XCTAssertGreaterThanOrEqual(o.checks.count, 3)
    }

    func testALeaveRemembersThatItIsAboutSeveralAssistants() throws {
        let o = Outside()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        let m = model(o, file: file)
        m.lang = .en
        var shown = off
        shown.extras = .init(state: .down, ownedSupervisor: false,
                             rows: [.init(profile: "work", generation: "00000000-0000-0000-0000-000000000002", enabled: true, state: "off", canRetry: false)],
                             revision: nil)
        m.take(shown)
        XCTAssertTrue(m.settings.others)
        m.settings(.stopUsingApp)
        XCTAssertTrue(try XCTUnwrap(m.question).text.hasPrefix("Your assistants will be turned off"))
        m.answer(.stopUsingApp)
        XCTAssertEqual(leaveFile(m, file)?.others, true)
        // The starter is gone at the end: only the record can still tell.
        m.take(fresh(m, off))
        wait(m) { m.leave?.phase == .done }
        XCTAssertEqual(m.face.line, "Your assistants are off and won't start when you log in.")
        XCTAssertTrue(m.settings.others)
        // A record from an earlier version does not say, and is read as before.
        let old = Data(#"{"phase":"done","started":0,"phaseAt":0,"executable":"/x"}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(LeaveRecord.self, from: old).others)
    }

    func testFromOffTheLeaveIsRecordedUnregistersVerifiesAndShowsTheResult() {
        let o = Outside()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        let m = model(o, file: file)
        m.take(off)
        m.settings(.stopUsingApp)
        XCTAssertEqual(m.question?.action, .stopUsingApp, "asked first")
        XCTAssertNil(m.leave)
        m.answer(.stopUsingApp)
        // The Off on screen is older than the leave: nothing is decided on it.
        XCTAssertEqual(m.leave?.phase, .stopping)
        XCTAssertEqual(o.unregisters, 0)
        // The starter's next pass says Off: nothing is sent; the item is unregistered; verification finds nothing.
        m.take(fresh(m, off))
        wait(m) { m.leave?.phase == .done }
        XCTAssertEqual(m.leave?.phase, .done)
        XCTAssertFalse(o.sent.contains(where: isStop), "already off: no Stop")
        XCTAssertEqual(o.unregisters, 1)
        XCTAssertEqual(leaveFile(m, file)?.phase, .done, "every phase is saved")
        XCTAssertEqual(leaveFile(m, file)?.executable, "/Users/matteo/.local/bin/briglia")
        XCTAssertEqual(m.question?.action, .leaveQuit)
        XCTAssertEqual(m.question?.commands.map(\.line), ["/Users/matteo/.local/bin/briglia daemon", "/Users/matteo/.local/bin/briglia"])
        XCTAssertEqual(m.face.row, "22")
        XCTAssertEqual(o.registered, 0, "nothing registers again by itself")
        // Quit: the app is to be set up again from adoption (saved first), and then the record goes.
        m.answer(.leaveQuit)
        XCTAssertEqual(o.quits, 1)
        XCTAssertEqual(JSONFile.read(Onboarding.self, at: file).value?.setupCompleted, false)
        XCTAssertEqual(JSONFile.read(Onboarding.self, at: file).value?.registrationRequested, false)
        XCTAssertNil(leaveFile(m, file))
        XCTAssertNil(m.leave)
    }

    /// Round 1, finding 1, and round 2, finding 1: an Off observed by a pass that began before the leave never authorizes
    /// unregistering, also when it is published, or its reply arrives, after the leave, and whatever its time says.
    func testAnOffShownBeforeTheLeaveDecidesNothing() {
        let o = Outside()
        o.answer = { r in r == .snapshot ? nil : .some(HostReply(code: "ok")) }      // every snapshot reply is held
        let m = model(o)
        m.take(stamped(off, pass: 3, begun: 3))                                       // on screen: Off
        m.poll()                                                                      // asked before the leave
        m.perform(.stopUsingApp)
        m.poll()                                                                      // asked after it
        XCTAssertEqual(o.held.count, 2)
        // Pass 4 began before the leave (the lease free, then a slow look at the stored facts; a Briglia took the lease
        // meanwhile) and publishes Off after it. The starter answers both requests with it; for the later one it had
        // begun 4 passes. Its time is the moment it published, after the leave.
        var late = stamped(off, pass: 4, begun: 4)
        late.at = Int(Date().timeIntervalSince1970) + 3600
        o.held[0].1(HostReply(code: "ok", snapshot: late))
        o.held[1].1(HostReply(code: "ok", snapshot: late))
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertFalse(m.leaveSnapshotFresh, "a pass begun before the starter answered a request sent after the leave")
        XCTAssertEqual(o.unregisters, 0, "no fresh observation: nothing unregistered")
        XCTAssertFalse(o.sent.contains(where: isStop))
        // Asked again: still no new pass, though more have begun meanwhile.
        m.poll()
        o.held[2].1(HostReply(code: "ok", snapshot: stamped(off, pass: 4, begun: 5)))
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertEqual(o.unregisters, 0)
        // Pass 5 began after the starter answered: it shows the Briglia started in Terminal. A Stop, never an unregister.
        m.poll()
        o.held[3].1(HostReply(code: "ok", snapshot: stamped(terminalOwner(), pass: 5, begun: 5)))
        m.advanceLeave()
        XCTAssertTrue(m.leaveSnapshotFresh)
        XCTAssertEqual(o.unregisters, 0)
        XCTAssertTrue(o.sent.contains(where: isStop), "Off is asked of what runs now")
        // An older pass arriving late changes nothing shown, whatever its time.
        m.take(late)
        XCTAssertEqual(m.snapshot?.view, "another_owner")
        XCTAssertEqual(o.unregisters, 0)
    }

    /// Round 2, finding 1: replies are ordered by the starter's pass numbers, or, between starters, by the order the
    /// requests were sent; a new starter's passes count only after it answered a request sent after the leave.
    func testANewStartersPassesCountOnlyAfterItAnsweredARequestSentAfterTheLeave() {
        let o = Outside()
        o.answer = { r in r == .snapshot ? nil : .some(HostReply(code: "ok")) }
        let m = model(o)
        m.take(stamped(off, pass: 7, begun: 7))
        m.poll()                                                                      // [0], before the leave
        m.perform(.stopUsingApp)
        m.poll()                                                                      // [1], after it
        // A new starter (it numbers from 1) answers the earlier request with an Off of its first pass: nothing is known
        // of when that pass began, so nothing is decided.
        o.held[0].1(HostReply(code: "ok", snapshot: stamped(off, pass: 1, begun: 1, starter: "s2")))
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertEqual(m.snapshot?.starter, "s2", "a reply to a later request than the one shown is shown")
        XCTAssertFalse(m.leaveSnapshotFresh)
        XCTAssertEqual(o.unregisters, 0)
        // It answers the later request having begun 2 passes: only its third decides.
        o.held[1].1(HostReply(code: "ok", snapshot: stamped(off, pass: 2, begun: 2, starter: "s2")))
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertFalse(m.leaveSnapshotFresh)
        XCTAssertEqual(o.unregisters, 0)
        m.poll()
        // A late reply of the old starter (to a request sent before this one) is not shown over the new one.
        o.held[2].1(HostReply(code: "ok", snapshot: stamped(off, pass: 3, begun: 3, starter: "s2")))
        m.take(stamped(terminalOwner(), pass: 9, begun: 9), asked: 1)
        XCTAssertEqual(m.snapshot?.starter, "s2")
        o.answer = { _ in .some(HostReply(code: "ok")) }
        wait(m) { m.leave?.phase == .done }
        XCTAssertEqual(o.unregisters, 1, "the third pass decides")
    }

    /// Round 2, finding 2: only a pass that looked at the leave's own installation decides. A pass without an adoption
    /// looked at nothing; a choice that could not be read when the pass published is not "no choice saved".
    func testOffIsDecidedOnlyOnAPassThatLookedAtTheLeavesInstallation() {
        let o = Outside()
        let m = model(o)
        m.take(off)
        m.perform(.stopUsingApp)
        XCTAssertEqual(m.leave?.dataRoot, "/Users/matteo/.local/share/briglia", "the installation is recorded")
        // The adoption record went missing: the pass returns Off before looking at the owner or the lease.
        let unadopted = Screenshots.snap(view: "off", desired: nil) { $0.adoption = nil; $0.observed = false; $0.stored = nil }
        m.take(fresh(m, unadopted))
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertEqual(m.leave?.phase, .stopping)
        XCTAssertEqual(o.unregisters, 0)
        // The intent could not be read when the pass published: not readable, so no "never turned on".
        m.take(fresh(m, Screenshots.snap(view: "off", desired: nil) { $0.recordsReadable = false }))
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertEqual(o.unregisters, 0)
        // Another installation adopted meanwhile: not this one.
        m.take(fresh(m, Screenshots.snap(view: "off", desired: "stopped") { $0.adoption?.dataRoot = "/Users/matteo/other" }))
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertEqual(o.unregisters, 0)
        // This installation, looked at, Off: it goes on.
        m.take(fresh(m, off))
        wait(m) { m.leave?.phase == .done }
        XCTAssertEqual(o.unregisters, 1)
    }

    /// Round 2, finding 3: a stopping record written before `offAsked` was kept counts as asked: only [Try again] asks.
    func testAnOlderStoppingRecordCountsItsOffAsAsked() throws {
        let o = Outside()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        let record = LeaveRecord(phase: .stopping, started: Date(), phaseAt: Date(), executable: "/Users/matteo/.local/bin/briglia")
        XCTAssertTrue(JSONFile.write(record, to: file.appendingPathExtension("leave")))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file.appendingPathExtension("leave"))) as? [String: Any])
        for key in ["offAsked", "dataRoot", "unregisterUnconfirmed"] { object[key] = nil }
        try JSONSerialization.data(withJSONObject: object).write(to: file.appendingPathExtension("leave"))
        let m = model(o, file: file)
        XCTAssertEqual(m.leave?.offAsked, true, "not said: as asked")
        // The user had said no to the busy question; the task ended; the app reopens and sees the assistant idle. Such a
        // record (from `ac3cc4c`) has no data root either, so it also cannot tell its installation (round 3, finding 2).
        m.take(fresh(m, Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)))
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertFalse(o.sent.contains(where: isStop), "no Stop without a new press")
        XCTAssertEqual(m.face.banner?.action, .leaveCancel)
        // A record that keeps its data root but not whether Off was asked: as asked, so only [Try again] asks.
        var withRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file.appendingPathExtension("leave"))) as? [String: Any])
        withRoot["dataRoot"] = "/Users/matteo/.local/share/briglia"
        try JSONSerialization.data(withJSONObject: withRoot).write(to: file.appendingPathExtension("leave"))
        let n = model(o, file: file)
        XCTAssertEqual(n.leave?.offAsked, true)
        n.take(fresh(n, Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)))
        for _ in 0..<3 { n.advanceLeave() }
        XCTAssertFalse(o.sent.contains(where: isStop), "no Stop without a new press")
        XCTAssertTrue(n.leaveStuck)
        XCTAssertEqual(n.face.banner?.action, .leaveTryAgain)
        n.perform(.leaveTryAgain)
        n.take(fresh(n, Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)))
        n.advanceLeave()
        XCTAssertEqual(o.sent.filter(isStop).count, 1, "[Try again] asks")
        // A finished record that does not say stays as it was.
        let done = LeaveRecord(phase: .done, started: Date(), phaseAt: Date(), executable: "/x/briglia")
        var doneObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(done)) as? [String: Any])
        doneObject["offAsked"] = nil
        XCTAssertEqual(try JSONDecoder().decode(LeaveRecord.self, from: JSONSerialization.data(withJSONObject: doneObject)).offAsked, false)
    }

    /// Round 2, finding 3: the power button's own Off, pressed while the leave waits for its first fresh pass, is the
    /// leave's Off too: a busy question the user declines stays declined.
    func testThePowerButtonsOffDuringALeaveIsSavedAsAsked() {
        let o = Outside()
        let m = model(o)
        m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(task: true), own: true))
        m.perform(.stopUsingApp)
        XCTAssertFalse(m.leaveSnapshotFresh, "no pass since the leave yet")
        XCTAssertEqual(m.face.press, .askBusy(instance: "i1"), "the state's own button, while Off is asked for")
        m.perform(m.face.press)
        XCTAssertEqual(m.question?.action, .stop(instance: "i1", confirmed: true))
        XCTAssertEqual(m.leave?.offAsked, true, "saved as asked before the question was shown")
        m.answer(nil)                                                                // "no"
        // The task ends; the next pass shows the assistant idle: nothing is asked by itself.
        m.take(fresh(m, Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)))
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertFalse(o.sent.contains(where: isStop), "no automatic Stop after the user said no")
        XCTAssertTrue(m.leaveStuck)
        // The idle button's direct Off is also saved first, and nothing is sent when that cannot be saved.
        let p = Outside()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-ro-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { chmod(folder.path, 0o700); try? FileManager.default.removeItem(at: folder) }
        let n = model(p, file: folder.appendingPathComponent("onboarding.json"))
        n.take(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true))
        n.perform(.stopUsingApp)
        XCTAssertNotNil(n.leave)
        chmod(folder.path, 0o500)
        guard case .stop = n.face.press else { return XCTFail("the idle button is Off: \(n.face.press)") }
        n.perform(n.face.press)
        XCTAssertFalse(p.sent.contains(where: isStop), "not sent: it could not be saved as asked")
        XCTAssertEqual(n.face.banner?.action, .leaveTryAgain, "said, with Try again")
    }

    /// Round 3, finding 1: a Stop whose pending record could not be read when the pass published is not "nothing
    /// pending", also when "stopped" is saved: nothing is unregistered.
    func testOffWithRecordsThatCannotBeReadIsNotSettled() {
        let o = Outside()
        let m = model(o)
        m.take(off)
        m.perform(.stopUsingApp)
        m.take(fresh(m, Screenshots.snap(view: "off", desired: "stopped") { $0.recordsReadable = false; $0.pending = nil }))
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertEqual(m.leave?.phase, .stopping)
        XCTAssertEqual(o.unregisters, 0)
        m.take(fresh(m, off))
        wait(m) { m.leave?.phase == .done }
        XCTAssertEqual(o.unregisters, 1, "readable again, and Off: it goes on")
    }

    /// Round 3, finding 2: a leave whose record does not say which data root it was for (written before that was kept)
    /// never takes an Off, from any root, and asks for nothing: it explains, and offers Cancel; a new leave then works.
    /// A newer leave whose installation was replaced meanwhile sends no Stop to the other one either.
    func testALeaveThatCannotTellItsInstallationOnlyCancels() throws {
        let o = Outside()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        let record = LeaveRecord(phase: .stopping, started: Date(), phaseAt: Date(), executable: "/Users/matteo/.local/bin/briglia")
        XCTAssertTrue(JSONFile.write(record, to: file.appendingPathExtension("leave")))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file.appendingPathExtension("leave"))) as? [String: Any])
        for key in ["offAsked", "dataRoot", "unregisterUnconfirmed"] { object[key] = nil }
        try JSONSerialization.data(withJSONObject: object).write(to: file.appendingPathExtension("leave"))
        let m = model(o, file: file)
        XCTAssertNil(m.leave?.dataRoot)
        XCTAssertTrue(m.leaveCannotTell)
        XCTAssertEqual(m.face.banner?.action, .leaveCancel, "it says so, with Cancel")
        // The same executable with another data root, Off: not this leave's. Nor is its own root, which it cannot tell.
        m.take(fresh(m, Screenshots.snap(view: "off", desired: "stopped") { $0.adoption?.dataRoot = "/Users/matteo/other" }))
        for _ in 0..<3 { m.advanceLeave() }
        m.take(fresh(m, off))
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertEqual(m.leave?.phase, .stopping)
        XCTAssertEqual(o.unregisters, 0)
        XCTAssertFalse(o.sent.contains(where: isStop))
        m.perform(m.face.banner!.action)
        XCTAssertNil(m.leave, "cancelled")
        // A new leave knows its installation, and goes on.
        m.perform(.stopUsingApp)
        XCTAssertEqual(m.leave?.dataRoot, "/Users/matteo/.local/share/briglia")
        m.take(fresh(m, off))
        wait(m) { m.leave?.phase == .done }
        XCTAssertEqual(o.unregisters, 1)
        // A leave whose installation was replaced meanwhile: no Stop to the other one, and it says so.
        let p = Outside()
        let n = model(p)
        n.take(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true))
        n.perform(.stopUsingApp)
        n.take(fresh(n, Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true) { $0.adoption?.dataRoot = "/Users/matteo/other" }))
        for _ in 0..<3 { n.advanceLeave() }
        XCTAssertFalse(p.sent.contains(where: isStop), "nothing asked of another installation")
        XCTAssertEqual(n.leave?.offAsked, false)
        XCTAssertEqual(n.face.banner?.action, .leaveCancel)
    }

    /// Round 4, note 1: the automatic Stop waits for a pass that looked at the leave's installation. A snapshot that names
    /// it but was not observed (the adoption changed between the look and the publication) carries an earlier look's
    /// owner facts: nothing is asked on it.
    func testTheAutomaticStopWaitsForAPassThatLookedAtTheLeavesInstallation() {
        let o = Outside()
        let m = model(o)
        m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(task: true), own: true))
        m.perform(.stopUsingApp)
        m.take(fresh(m, Screenshots.snap(view: "running", owner: Screenshots.owner(task: true), own: true) { $0.observed = false }))
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertNil(m.question, "no busy question on facts that are not this installation's")
        XCTAssertEqual(m.leave?.offAsked, false, "nothing consumed")
        XCTAssertFalse(o.sent.contains(where: isStop))
        // The next pass looked: asked, the normal way.
        m.take(fresh(m, Screenshots.snap(view: "running", owner: Screenshots.owner(task: true), own: true)))
        m.advanceLeave()
        XCTAssertEqual(m.question?.action, .stop(instance: "i1", confirmed: true))
        XCTAssertEqual(m.leave?.offAsked, true)
    }

    /// Round 3, finding 3: a Stop already pending when the leave began ends with the busy question from the starter;
    /// it is saved as the leave's Off asked before it is shown, so a decline stays a decline, also after a relaunch.
    func testABusyQuestionFromAStopAlreadyPendingIsSavedAsAskedBeforeItIsShown() throws {
        let o = Outside()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        let m = model(o, file: file)
        let pendingStop = Screenshots.snap(view: "turning_off", owner: Screenshots.owner(task: true), own: true) {
            $0.pending = .init(id: "s1", kind: "stop", phase: "sent")
        }
        m.take(pendingStop)
        m.perform(.stopUsingApp)
        m.take(fresh(m, pendingStop))
        m.advanceLeave()
        XCTAssertFalse(o.sent.contains(where: isStop), "a Stop is already under way: nothing more is sent")
        XCTAssertEqual(m.leave?.offAsked, false)
        // The starter's pass ends that Stop: a task started, so it asks.
        let now = Int(Date().timeIntervalSince1970)
        m.take(fresh(m, Screenshots.snap(view: "running", owner: Screenshots.owner(task: true), own: true) {
            $0.outcome = .init(id: "s1", kind: "stop", targetInstance: "i1", view: "busy_ask", at: now)
        }))
        XCTAssertEqual(m.question?.action, .stop(instance: "i1", confirmed: true), "the busy question")
        XCTAssertEqual(leaveFile(m, file)?.offAsked, true, "saved as asked before it was shown")
        m.answer(nil)                                                                     // "no"
        m.take(fresh(m, Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)))
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertFalse(o.sent.contains(where: isStop), "no automatic Stop after the user said no")
        XCTAssertTrue(m.leaveStuck)
        let next = model(o, file: file)
        next.take(fresh(next, Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)))
        for _ in 0..<3 { next.advanceLeave() }
        XCTAssertFalse(o.sent.contains(where: isStop), "nor after a relaunch")
    }

    /// Round 2, finding 5: a model made outside the app, given nothing, reaches nothing of the system: not launchd, not
    /// the starter, not the process table, power, the CLI, a settings link or an opening, through a whole leave too.
    func testAModelGivenNothingReachesNothing() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: file.appendingPathExtension("leave")) }
        var done = Onboarding()
        done.termsAccepted = Onboarding.termsVersion
        done.warningAccepted = Onboarding.warningVersion
        done.setupCompleted = true
        XCTAssertTrue(JSONFile.write(done, to: file))
        let m = AppModel(outside: AppOutside(onboardingFile: file))
        for _ in 0..<3 { m.poll() }
        XCTAssertEqual(m.background, .unknown, "not known, not asked of launchd")
        m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true))
        m.perform(.openFullSettings)
        m.perform(.showDetails)
        m.setKeepAwake(true)
        m.perform(.registerAgain)
        m.leaveVerifyBound = 0.2
        m.perform(.stopUsingApp)
        m.take(fresh(m, off))
        wait(m) { m.leave?.phase == .failed }
        XCTAssertEqual(m.leave?.phase, .failed, "verification could tell nothing, and says so")
        XCTAssertEqual(m.leave?.unregisterUnconfirmed, true)
        m.perform(.leaveQuit)
        for _ in 0..<3 { m.poll() }
        XCTAssertEqual(m.reached, [], "nothing of the system was reached")
        // Round 3, finding 4: Show Log names the log in the model's own private folder, never the app's real one.
        var opened: [Opening] = []
        let n = AppModel(outside: AppOutside(onboardingFile: file, workspace: { opened.append($0); return false }))
        n.perform(.showDetails)
        let privateLog = n.supportFolder.appendingPathComponent("logs", isDirectory: true).appendingPathComponent("starter.log", isDirectory: false)
        XCTAssertEqual(opened, [.reveal(privateLog)], "the log in the model's own folder")
        XCTAssertEqual(n.reached, [])
    }

    func testTheLeaveAsksForOffTheNormalWayAndAdvancesOnlyWhenOffSettled() {
        let o = Outside()
        o.answer = { r in if case .stop = r { return nil } else { return .some(HostReply(code: "ok")) } }   // the Stop's reply is held
        let m = model(o)
        m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true))
        m.perform(.stopUsingApp)
        m.take(fresh(m, Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)))
        m.advanceLeave()
        XCTAssertEqual(o.sent.filter { $0 == .stop(instance: "i1", confirmed: false) }.count, 1, "the window's own Off, once")
        XCTAssertEqual(m.leave?.offAsked, true, "saved as asked")
        // While it is on its way, and while the starter turns off, nothing else is sent and nothing advances.
        for _ in 0..<3 { m.advanceLeave() }
        XCTAssertEqual(o.sent.filter(isStop).count, 1)
        XCTAssertEqual(m.leave?.phase, .stopping)
        XCTAssertFalse(m.leaveStuck)
        o.held.first?.1(HostReply(code: "recorded"))
        m.take(fresh(m, Screenshots.snap(view: "turning_off", owner: Screenshots.owner(), own: true) { $0.pending = .init(id: "p", kind: "stop", phase: "sent") }))
        m.advanceLeave()
        XCTAssertEqual(m.leave?.phase, .stopping)
        XCTAssertEqual(o.unregisters, 0, "nothing is unregistered before Off settled")
        // Off settled: unregistered, verified, done.
        m.take(fresh(m, off))
        wait(m) { m.leave?.phase == .done }
        XCTAssertEqual(o.unregisters, 1)
        XCTAssertEqual(m.leave?.phase, .done)
    }

    func testABusyQuestionCancelledLeavesTheLeaveWhereItWasAndSaysSo() {
        let o = Outside()
        let m = model(o)
        m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(task: true), own: true))
        m.perform(.stopUsingApp)
        m.take(fresh(m, Screenshots.snap(view: "running", owner: Screenshots.owner(task: true), own: true)))
        m.advanceLeave()
        XCTAssertEqual(m.question?.action, .stop(instance: "i1", confirmed: true), "a task runs: the busy question, as the window asks it")
        m.answer(nil)
        m.advanceLeave()
        XCTAssertEqual(m.leave?.phase, .stopping)
        XCTAssertTrue(m.leaveStuck)
        XCTAssertEqual(m.face.banner?.action, .leaveTryAgain)
        XCTAssertNil(m.question, "not asked again by itself")
        XCTAssertEqual(o.unregisters, 0)
        // Try again asks again, on the starter's next pass.
        m.perform(.leaveTryAgain)
        m.take(fresh(m, Screenshots.snap(view: "running", owner: Screenshots.owner(task: true), own: true)))
        m.advanceLeave()
        XCTAssertEqual(m.question?.action, .stop(instance: "i1", confirmed: true))
        // Cancel: the leave goes; nothing was unregistered.
        m.answer(nil)
        m.perform(.leaveCancel)
        XCTAssertNil(m.leave)
        XCTAssertEqual(o.unregisters, 0)
    }

    /// Round 1, finding 2: a Stop the user declined is not asked again by a reopened app.
    func testAReopenedAppDoesNotAskAgainForAnOffTheUserDeclined() {
        let o = Outside()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        let first = model(o, file: file)
        first.take(Screenshots.snap(view: "running", owner: Screenshots.owner(task: true), own: true))
        first.perform(.stopUsingApp)
        first.take(fresh(first, Screenshots.snap(view: "running", owner: Screenshots.owner(task: true), own: true)))
        first.advanceLeave()
        first.answer(nil)                                                            // "no"
        // The app quits; the task ends; a new app opens and sees the assistant idle.
        let next = model(o, file: file)
        next.take(fresh(next, Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)))
        for _ in 0..<3 { next.advanceLeave() }
        XCTAssertFalse(o.sent.contains(where: isStop), "no Stop without a new press")
        XCTAssertNil(next.question)
        XCTAssertTrue(next.leaveStuck)
        XCTAssertEqual(next.face.banner?.action, .leaveTryAgain)
        next.perform(.leaveTryAgain)
        next.take(fresh(next, Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)))
        next.advanceLeave()
        XCTAssertEqual(o.sent.filter(isStop).count, 1, "[Try again] asks")
    }

    func testARefusalOrALostReplyLeavesItWhereItWas() {
        for reply in [HostReply?.some(HostReply(code: "refused", refusal: "could_not_save")), .none] {
            let o = Outside()
            o.answer = { r in if case .stop = r { return .some(reply) } else { return .some(HostReply(code: "ok")) } }
            let m = model(o)
            m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true))
            m.perform(.stopUsingApp)
            m.take(fresh(m, Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)))
            m.advanceLeave()
            XCTAssertNotNil(m.question, "the refusal, or the missing answer, is said")
            m.answer(nil)
            m.advanceLeave()
            XCTAssertEqual(m.leave?.phase, .stopping)
            XCTAssertTrue(m.leaveStuck)
            XCTAssertEqual(o.unregisters, 0)
        }
    }

    func testACrashResumesFromTheSavedPhase() throws {
        let o = Outside()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        let first = model(o, file: file)
        first.take(off)
        o.holdUnregister = true
        first.perform(.stopUsingApp)
        first.take(fresh(first, off))
        first.advanceLeave()
        XCTAssertEqual(leaveFile(first, file)?.phase, .unregistering, "saved before it is acted on")
        // The app stops here. A new one finds the record and carries on.
        o.holdUnregister = false
        let next = model(o, file: file)
        XCTAssertEqual(next.leave?.phase, .unregistering)
        wait(next) { next.leave?.phase == .done }
        XCTAssertEqual(next.leave?.phase, .done)
        XCTAssertGreaterThanOrEqual(o.unregisters, 2, "unregistering again is harmless")
        // And a launch that finds a finished leave sets the app up again (as stored: the test helper sets its own
        // flags in memory after the model is made).
        let after = model(o, file: file)
        XCTAssertNil(after.leave)
        XCTAssertEqual(JSONFile.read(Onboarding.self, at: file).value?.setupCompleted, false)
        XCTAssertNil(leaveFile(after, file))
    }

    func testVerificationNamesWhatIsLeftAfterItsBoundAndNeverClaimsDone() throws {
        let o = Outside()
        o.checks.set(label: true, starter: nil, briglia: false)
        let m = model(o)
        m.take(off)
        m.perform(.stopUsingApp)
        m.take(fresh(m, off))
        // Two whole looks (three facts each): the first one's answer was taken before the second began.
        wait(m) { o.checks.count >= 6 }
        XCTAssertGreaterThanOrEqual(o.checks.count, 6, "it looks again while within its bound")
        XCTAssertEqual(m.leave?.phase, .verifying, "still within its bound: looked again later, never done")
        m.perform(.leaveCancel)
        XCTAssertEqual(m.leave?.phase, .verifying, "the background item is already unregistered: no cancelling now")
        // Past the bound: failed, with what is left, present or not known; Check again looks again.
        m.leaveVerifyBound = 0.2
        wait(m) { m.leave?.phase == .failed }
        XCTAssertEqual(m.leave?.phase, .failed)
        XCTAssertEqual(m.leave?.left, ["label", "starter?"], "a fact that could not be told says so")
        XCTAssertEqual(m.question?.action, .leaveCheckAgain)
        XCTAssertEqual(m.question?.alternatives.first?.action, .openLoginItems)
        XCTAssertTrue(m.question?.text.contains("could not check") == true)
        m.answer(nil)
        o.checks.set(label: false, starter: false, briglia: false)
        m.perform(.leaveCheckAgain)
        wait(m) { m.leave?.phase == .done }
        XCTAssertEqual(m.leave?.phase, .done)
    }

    /// Round 1, finding 6: a look that never comes back, and an unregister that never answers, each end within the bound.
    func testAStalledLookOrUnregisterEndsWithinItsBound() {
        let o = Outside()
        o.holdUnregister = true                                                      // its answer never comes
        let m = model(o)
        m.leaveVerifyBound = 0.3
        m.take(off)
        m.perform(.stopUsingApp)
        m.take(fresh(m, off))
        m.advanceLeave()
        XCTAssertEqual(m.leave?.phase, .unregistering)
        wait(m) { m.leave?.phase != .unregistering }
        XCTAssertNotEqual(m.leave?.phase, .unregistering, "an unregister without an answer does not hold the leave")
        // A look that never returns: after the bound, everything counts as "could not tell", with Check again.
        let stalled = Outside()
        stalled.checks.stall = true
        let n = model(stalled)
        n.leaveVerifyBound = 0.3
        n.take(off)
        n.perform(.stopUsingApp)
        n.take(fresh(n, off))
        wait(n) { n.leave?.phase == .failed }
        XCTAssertEqual(n.leave?.phase, .failed)
        XCTAssertEqual(n.leave?.left, ["label?", "starter?", "briglia?"])
        XCTAssertEqual(n.face.banner?.action, .leaveCheckAgain)
        stalled.checks.stall = false
    }

    func testAnUnreadableRecordStopsEverythingAndOffersNoRepair() throws {
        let o = Outside()
        o.background = .notRegistered
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        try Data("not json".utf8).write(to: file.appendingPathExtension("leave"))
        let m = model(o, file: file)
        XCTAssertTrue(m.leaveNotKnown)
        XCTAssertTrue(m.showsLeave, "shown before setup")
        XCTAssertEqual(m.face.row, "24")
        XCTAssertNotEqual(m.face.press, .registerAgain, "no repair of the background item is offered")
        XCTAssertNotEqual(m.face.banner?.action, .registerAgain)
        m.take(off)
        m.settings(.stopUsingApp)
        XCTAssertNil(m.question, "no new leave over one that cannot be read")
        try FileManager.default.removeItem(at: file.appendingPathExtension("leave"))
        m.perform(.leaveCheckAgain)
        XCTAssertFalse(m.leaveNotKnown)
    }

    /// Round 1, finding 5: a leave goes on, and is shown, also when the app's own small file is gone.
    func testALeaveGoesOnWithoutTheAppsOwnFile() throws {
        let o = Outside()
        o.background = .notRegistered
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file.appendingPathExtension("leave")) }
        let record = LeaveRecord(phase: .verifying, started: Date(), phaseAt: Date(), executable: "/x/briglia")
        XCTAssertTrue(JSONFile.write(record, to: file.appendingPathExtension("leave")))
        // No onboarding file at all, and the flags not filled in: as a fresh install would read it.
        let m = AppModel(outside: AppOutside(send: { _, r in r(nil) }, cli: { _, _, _ in }, background: { o.background },
                                             leaveFile: file.appendingPathExtension("leave"),
                                             leaveChecks: LeaveChecks(labelLoaded: { false }, starterRunning: { false }, brigliaRunning: { false }),
                                             heldByBriglia: { _ in nil }, power: { _ in }, onboardingFile: file, workspace: { _ in false }))
        XCTAssertTrue(m.needsSetup)
        XCTAssertTrue(m.showsLeave, "the leave is shown, not setup")
        for _ in 0..<1500 where m.leave?.phase != .done { m.poll(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertEqual(m.leave?.phase, .done, "verification ran without the app's own file")
    }

    /// Round 1, finding 4: setup is marked due (saved) before the record goes; a step that fails keeps the leave,
    /// shown with its actions, and nothing quits.
    func testFinishingSavesSetupFirstAndKeepsTheLeaveOnAFailure() throws {
        let done = LeaveRecord(phase: .done, started: Date(), phaseAt: Date(), executable: "/x/briglia")
        // Both writable: finished at launch.
        let o = Outside()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        XCTAssertTrue(JSONFile.write(done, to: file.appendingPathExtension("leave")))
        let reopened = model(o, file: file)
        XCTAssertNil(reopened.leave)
        XCTAssertEqual(JSONFile.read(Onboarding.self, at: file).value?.setupCompleted, false)
        // The app's small file cannot be written (a folder stands in its place): the record stays, nothing quits.
        let blocked = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: blocked.appendingPathComponent("keep"))
        addTeardownBlock { try? FileManager.default.removeItem(at: blocked) }
        XCTAssertTrue(JSONFile.write(done, to: blocked.appendingPathExtension("leave")))
        let first = model(o, file: blocked)
        XCTAssertEqual(first.leave?.phase, .done, "kept")
        XCTAssertTrue(first.showsLeave, "shown, with its actions")
        first.perform(.leaveQuit)
        XCTAssertEqual(o.quits, 0, "nothing quits while setup could not be marked due")
        XCTAssertNotNil(leaveFile(first, blocked), "and the record that says so is still there")
        // The record cannot be removed (it is locked), while the small file can be written: setup is due (saved), the
        // leave stays on screen, nothing quits; once the record can go, it goes.
        let locked = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-\(UUID().uuidString).json")
        XCTAssertTrue(JSONFile.write(done, to: locked.appendingPathExtension("leave")))
        XCTAssertEqual(chflags(locked.appendingPathExtension("leave").path, UInt32(UF_IMMUTABLE)), 0)
        addTeardownBlock { chflags(locked.appendingPathExtension("leave").path, 0); try? FileManager.default.removeItem(at: locked.appendingPathExtension("leave")) }
        let second = model(o, file: locked)
        XCTAssertEqual(second.leave?.phase, .done)
        XCTAssertTrue(second.showsLeave)
        XCTAssertEqual(JSONFile.read(Onboarding.self, at: locked).value?.setupCompleted, false, "setup is due, saved first")
        second.perform(.leaveQuit)
        XCTAssertEqual(o.quits, 0)
        XCTAssertEqual(chflags(locked.appendingPathExtension("leave").path, 0), 0)
        second.perform(.leaveQuit)
        XCTAssertEqual(o.quits, 1)
        XCTAssertNil(leaveFile(second, locked))
    }

    /// Round 1, finding 7: a model made outside the app never uses the app's support folder.
    func testAModelMadeInATestKeepsItsFilesInAPrivateFolder() {
        let m = AppModel(outside: AppOutside(send: { _, r in r(nil) }, cli: { _, _, _ in }, background: { .enabled },
                                             heldByBriglia: { _ in nil }, power: { _ in }, workspace: { _ in false }))
        let support = Flavor.supportFolder().path
        XCTAssertFalse(m.onboardingFile.path.hasPrefix(support))
        XCTAssertFalse(m.leaveFile.path.hasPrefix(support))
        // The temporary folder with its links resolved (B2a round 2: the journal is reached through no link).
        XCTAssertTrue(m.leaveFile.path.hasPrefix(AppModel.realTemporaryDirectory().path))
        XCTAssertFalse(m.live)
    }

    func testALeaveThatCannotBeRecordedDoesNothing() throws {
        let o = Outside()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-appmodel-ro-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { chmod(folder.path, 0o700); try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("onboarding.json")
        let m = model(o, file: file)
        m.take(Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true))
        chmod(folder.path, 0o500)
        m.perform(.stopUsingApp)
        XCTAssertNil(m.leave)
        XCTAssertEqual(m.question?.action, .stopUsingApp, "said, with Try again")
        XCTAssertFalse(o.sent.contains(where: isStop), "nothing sent")
    }

    // MARK: the live checks, on a made-up process table (round 1, finding 3)

    func testTheLiveChecksNeverTurnWhatCannotBeReadIntoGone() {
        func table(_ entries: [(pid: Int32, owner: Proc.Owner, path: String?, env: [String: String]?)]) -> LeaveProcessTable {
            LeaveProcessTable(pids: { entries.map(\.pid) },
                              owner: { pid in entries.first { $0.pid == pid }?.owner ?? .gone },
                              executable: { pid in entries.first { $0.pid == pid }?.path },
                              environment: { pid in entries.first { $0.pid == pid }?.env ?? nil },
                              me: 501)
        }
        let b = "/x/briglia"
        // Nothing of ours runs it: gone.
        XCTAssertEqual(LeaveRules.running(b, marker: "BRIGLIA_HOST", in: table([(10, .uid(501), "/bin/zsh", ["A": "1"])])), false)
        // Started by a starter: running.
        XCTAssertEqual(LeaveRules.running(b, marker: "BRIGLIA_HOST", in: table([(10, .uid(501), b, ["BRIGLIA_HOST": "1"])])), true)
        // Started in Terminal (no marker): not counted.
        XCTAssertEqual(LeaveRules.running(b, marker: "BRIGLIA_HOST", in: table([(10, .uid(501), b, ["HOME": "/h"])])), false)
        // Its environment cannot be read (hidden or cleared): not known.
        XCTAssertNil(LeaveRules.running(b, marker: "BRIGLIA_HOST", in: table([(10, .uid(501), b, nil)])))
        // One of ours whose program cannot be read: not known.
        XCTAssertNil(LeaveRules.running(b, marker: "BRIGLIA_HOST", in: table([(10, .uid(501), nil, nil)])))
        // Another user's process, and a PID that is gone: told apart.
        XCTAssertEqual(LeaveRules.running(b, marker: "BRIGLIA_HOST", in: table([(10, .uid(0), nil, nil), (11, .gone, nil, nil)])), false)
        // Whose it is cannot be told: not known.
        XCTAssertNil(LeaveRules.running(b, marker: "BRIGLIA_HOST", in: table([(10, .cannotTell, nil, nil)])))
        // No table at all: not known.
        XCTAssertNil(LeaveRules.running(b, marker: nil, in: LeaveProcessTable(pids: { nil }, owner: { _ in .gone }, executable: { _ in nil },
                                                                                 environment: { _ in nil }, me: 501)))
        // The starter: by its program alone.
        XCTAssertEqual(LeaveRules.running("/A.app/BrigliaHost", marker: nil, in: table([(10, .uid(501), "/A.app/BrigliaHost", nil)])), true)
    }

    /// A browser that updated itself while it is open has no path any more. It must not keep anybody from leaving; a
    /// Briglia whose own file an update replaced must not be told as gone.
    func testAProgramWhoseFileIsGoneIsToldApartByItsMarkAndItsName() {
        func look(_ program: String, _ marker: String?, path: String? = nil, _ command: Proc.Command, _ env: [String: String]?) -> Bool? {
            LeaveRules.running(program, marker: marker, in: LeaveProcessTable(pids: { [10] }, owner: { _ in .uid(501) }, executable: { _ in path },
                                                                              command: { _ in command }, environment: { _ in env }, me: 501))
        }
        let b = "/x/briglia", mark = "BRIGLIA_HOST", host = "/A.app/Contents/MacOS/BrigliaHost"
        // Ended, and not yet cleaned up by the one that started it.
        XCTAssertEqual(look(b, mark, .gone, nil), false)
        XCTAssertEqual(look(host, nil, .gone, nil), false)
        // Somebody else's: with another name, or without the mark.
        XCTAssertEqual(look(b, mark, .name("Browser"), ["HOME": "/h"]), false)
        XCTAssertEqual(look(b, mark, .name("Browser"), nil), false)
        XCTAssertEqual(look(b, mark, .name("node"), [mark: "mac-app/1"]), false, "started by Briglia, and updated since")
        XCTAssertEqual(look(b, mark, .name("briglia"), ["HOME": "/h"]), false, "opened in Terminal")
        XCTAssertEqual(look(host, nil, .name("Browser"), ["HOME": "/h"]), false)
        // Ours, or nothing that tells.
        XCTAssertNil(look(b, mark, .name("briglia"), [mark: "mac-app/1"]))
        XCTAssertNil(look(b, mark, .cannotTell, [mark: "mac-app/1"]))
        XCTAssertNil(look(b, mark, .name("briglia"), nil))
        XCTAssertNil(look(b, mark, .cannotTell, nil))
        XCTAssertNil(look(host, nil, .name("BrigliaHost"), ["HOME": "/h"]))
        // An update moves the old file aside first: the path is another one, the name is not.
        XCTAssertNil(look(b, mark, path: "/x/.briglia-upgrade-old-bin", .name("briglia"), [mark: "mac-app/1"]))
        XCTAssertEqual(look(b, mark, path: "/x/.briglia-upgrade-old-bin", .name("briglia"), ["HOME": "/h"]), false)
        XCTAssertEqual(look(b, mark, path: "/y/briglia", .name("briglia"), [mark: "mac-app/1"]), false, "another installation")
        XCTAssertEqual(look(b, mark, path: "/usr/bin/tool", .name("tool"), [mark: "mac-app/1"]), false, "started by Briglia")
    }

    func testRealProgramsWhoseFileIsGoneAreToldApart() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-leave-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        // The kernel's own form of the path (/private/var, not /var).
        let folder = URL(fileURLWithPath: try XCTUnwrap(realpath(made.path, nil).map { p -> String in defer { free(p) }; return String(cString: p) }))
        var started: [Process] = []
        defer {
            for p in started where p.isRunning { p.terminate(); p.waitUntilExit() }
            try? FileManager.default.removeItem(at: folder)
        }
        let standIn = Bundle(for: AppModelTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ProcStandIn")
        let mark = "LEAVE_TEST_MARK"
        func file(_ name: String) throws -> URL {
            let copy = folder.appendingPathComponent(name)
            try FileManager.default.copyItem(at: standIn, to: copy)
            return copy
        }
        func start(_ program: URL, marked: Bool = false) throws -> Int32 {
            let p = Process()
            p.executableURL = program
            p.arguments = ["sleep", "60"]
            p.environment = marked ? [mark: "1"] : ["HOME": folder.path]
            try p.run()
            started.append(p)
            return p.processIdentifier
        }
        /// The kernel's table, but only this one process of the test's own.
        func look(_ pid: Int32, _ program: URL, _ marker: String?) -> Bool? {
            var table = LeaveProcessTable.real
            table.pids = { [pid] }
            return LeaveRules.running(program.path, marker: marker, in: table)
        }
        let ours = try file("own-program-with-a-long-name"), other = try file("other-program")
        let link = folder.appendingPathComponent("a-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: ours)
        let marked = try start(ours, marked: true), plain = try start(ours), linked = try start(link, marked: true)
        let foreign = try start(other), tool = try start(other, marked: true)
        XCTAssertEqual(look(marked, ours, mark), true)
        XCTAssertEqual(look(plain, ours, mark), false)
        XCTAssertEqual(look(linked, ours, mark), true)
        XCTAssertEqual(look(foreign, ours, mark), false)

        // Moved aside, then deleted, as an update does.
        let aside = folder.appendingPathComponent(".old")
        try FileManager.default.moveItem(at: ours, to: aside)
        XCTAssertNil(look(marked, ours, mark))
        try FileManager.default.removeItem(at: aside)
        try FileManager.default.removeItem(at: other)
        for pid in [marked, plain, linked, foreign, tool] { XCTAssertNil(Proc.executable(of: pid), "the case this test is about") }
        XCTAssertNil(look(marked, ours, mark))
        XCTAssertNil(look(linked, ours, mark), "started through a link")
        XCTAssertNil(look(plain, ours, nil), "by its name, which the kernel cuts short")
        XCTAssertEqual(look(plain, ours, mark), false)
        XCTAssertEqual(look(foreign, ours, mark), false)
        XCTAssertEqual(look(foreign, ours, nil), false)
        XCTAssertEqual(look(tool, ours, mark), false, "started by Briglia")

        // Ended, and left for the test to clean up.
        let short = try file("short-program")
        var pid: pid_t = 0
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup(short.path), strdup("sleep"), strdup("0"), nil]
        defer { arguments.forEach { free($0) } }
        XCTAssertEqual(posix_spawn(&pid, short.path, nil, nil, &arguments, nil), 0)
        defer { var status: Int32 = 0; waitpid(pid, &status, 0) }
        let deadline = Date().addingTimeInterval(20)
        while Proc.command(of: pid) != .gone, Date() < deadline { usleep(20_000) }
        XCTAssertEqual(Proc.owner(of: pid), .uid(getuid()), "still in the table")
        XCTAssertEqual(look(pid, short, mark), false)
        XCTAssertEqual(look(pid, short, nil), false)
    }

    func testOnlyAnotherAssistantCountsAsOneOfTheOthers() {
        let b = "/x/briglia", theirs = ["BRIGLIA_SUPERVISED": "1"]
        func found(_ env: [String: String]?, _ arguments: [String]?, owner: Proc.Owner = .uid(501), path: String? = nil) -> Bool {
            LeaveRules.othersRunning(b, in: LeaveProcessTable(pids: { [10] }, owner: { _ in owner }, executable: { _ in path ?? b },
                                                             environment: { _ in env }, arguments: { _ in arguments }, me: 501))
        }
        XCTAssertTrue(found(theirs, [b, "--profile", "work", "daemon"]))
        XCTAssertTrue(found(["BRIGLIA_SUPERVISED": "1", "BRIGLIA_PROFILE": "work"], [b, "daemon"]), "after a restart of its own")
        // The first one, whoever started it, and the runner, which is no assistant.
        XCTAssertFalse(found(["BRIGLIA_HOST": "mac-app/1"], [b, "daemon"]))
        XCTAssertFalse(found(theirs, [b, "--profile", "default", "daemon"]))
        XCTAssertFalse(found(["HOME": "/h"], [b, "daemon", "--all"]))
        // In a Terminal window of its own, of another user, another program, or not to be read.
        XCTAssertFalse(found(["HOME": "/h"], [b, "--profile", "work", "daemon"]))
        XCTAssertFalse(found(theirs, [b, "--profile", "work", "daemon"], owner: .uid(502)))
        XCTAssertFalse(found(theirs, [b, "--profile", "work", "daemon"], path: "/y/briglia"))
        XCTAssertFalse(found(nil, nil))
    }

    func testTheResultSheetQuotesThePathForTerminal() {
        XCTAssertEqual(LeaveRules.shellQuoted("/Users/matteo/.local/bin/briglia"), "/Users/matteo/.local/bin/briglia")
        XCTAssertEqual(LeaveRules.shellQuoted("/Users/Anna Maria/.local/bin/briglia"), "'/Users/Anna Maria/.local/bin/briglia'")
        XCTAssertEqual(LeaveRules.shellQuoted("/Users/d'Ar/bin/briglia"), "'/Users/d'\\''Ar/bin/briglia'")
    }
}
