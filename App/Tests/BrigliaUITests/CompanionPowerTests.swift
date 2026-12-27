import Foundation
import XCTest
@testable import BrigliaUI
@testable import HostKit

@MainActor
final class CompanionPowerTests: XCTestCase {
    private let main = "00000000-0000-0000-0000-000000000001"
    private let work = "00000000-0000-0000-0000-000000000002"
    private let replacement = "00000000-0000-0000-0000-000000000003"
    private let instance = String(repeating: "a", count: 32)
    private let revision = String(repeating: "b", count: 32)
    private let next = String(repeating: "c", count: 32)
    private let installation = "computer-1"
    private var sent: [HostRequest] = []
    private var replies: [(HostReply?) -> Void] = []

    private func model() -> AppModel {
        var updates = AppUpdates.inert
        updates.monotonic = { 100 }
        let m = AppModel(outside: AppOutside(send: { [weak self] request, reply in
            self?.sent.append(request)
            self?.replies.append(reply)
        }, cli: { _, _, _ in XCTFail("Unexpected CLI call") }, unregister: { $0(true) },
           leaveChecks: LeaveChecks(labelLoaded: { false }, starterRunning: { false }, brigliaRunning: { false }), updates: updates,
           now: { Date(timeIntervalSince1970: 1000) }))
        let root = m.supportFolder
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        m.background = .enabled
        m.lang = .en
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        return m
    }

    private func running(_ m: AppModel) throws -> Snapshot {
        let executable = m.supportFolder.appendingPathComponent("engine").path
        let root = m.supportFolder.appendingPathComponent("store").path
        var s = Snapshot.empty(at: 1000)
        s.starter = "starter-A"
        s.pass = 7
        s.begun = 7
        s.observed = true
        s.ownerObservedAt = 99
        s.adoption = .init(executable: executable, dataRoot: root, hostedConsent: true,
                           hostedEstablished: true, permissionsPassed: "full", cliVersion: "1.0.0")
        s.view = "running"
        s.desired = "running"
        s.intentCounter = 4
        s.ownerIsOwnChild = true
        s.ownerParentedHere = true
        s.launch = .init(phase: "running")
        s.leaseHeld = true
        let status: [String: Any] = [
            "instance_id": instance, "pid": 42, "start_time": 10, "host_api": 1, "image": 1,
            "owner": ["kind": "host"], "intent_counter": 4, "data_root": root, "admission": "open",
            "display": ["assistant_name": "First"], "capabilities": ["unified_updates"],
            "assistants": ["registry": true, "runner_api": 1, "main_generation": main,
                           "has_extras": true, "supervisor": true] as [String: Any],
            "updates": ["schema": 1, "managed": true, "generation": 4, "host_report_at": 999,
                        "executable": executable, "active": NSNull()] as [String: Any]
        ]
        s.owner = try XCTUnwrap(OwnerStatus.decode(status))
        s.extras = parked()
        return s
    }

    private func parked(_ id: String? = nil, generation: String? = nil, enabled: Bool = true,
                        state: String = "parked", retry: Bool = true) -> Snapshot.Extras {
        .init(state: .running, ownedSupervisor: true,
              rows: [.init(profile: "work", generation: generation ?? work, enabled: enabled, state: state, canRetry: retry)],
              revision: id ?? revision)
    }

    /// Both are on, and the first one says how the other one is.
    private func told(_ m: AppModel, _ state: String, at time: Double, pass: Int = 7) throws -> Snapshot {
        var s = try running(m)
        s.pass = pass
        s.begun = pass
        s.ownerObservedAt = time
        s.adoptionAbsent = false
        s.lastGeneration = 4
        s.extras = parked(state: "running", retry: false)
        s.displayActivity = try XCTUnwrap(AssistantDisplayActivity([
            "schema": 1, "main_generation": main, "revision": 5, "extras": [["id": "work", "generation": work, "state": state]]
        ] as [String: Any]))
        XCTAssertEqual(s.displayActivity(at: time)?.revision, 5)
        return s
    }

    func testOneLineAboutFoldersIsMeantForAllOfThem() throws {
        let m = model()
        var s = try told(m, "free", at: 99)
        s.adoption?.permissionsPassed = "less"
        m.snapshot = s
        XCTAssertEqual(m.face.banner?.action, .giveAccess)
        XCTAssertEqual(m.face.banner?.text, "Briglia cannot open some of your folders.")
        // While they start, their list is still empty.
        s.extras = nil
        s.owner?.supervisor = false
        m.snapshot = s
        XCTAssertEqual(m.face.banner?.text, "Briglia cannot open some of your folders.")
    }

    private func stopped(_ m: AppModel, state: Snapshot.Extras.State) throws -> Snapshot {
        var s = try running(m)
        let stored: [String: Any] = [
            "ok": true, "host_api": 1, "version": "1.0.0", "data_root": try XCTUnwrap(s.adoption?.dataRoot),
            "assistants": ["registry": true, "runner_api": 1, "main_generation": main,
                           "has_extras": true, "supervisor": false] as [String: Any]
        ]
        s.stored = try XCTUnwrap(Discovered.decode(try JSONSerialization.data(withJSONObject: stored)))
        s.storedAt = Date(timeIntervalSince1970: 999)
        s.owner = nil
        s.ownerIsOwnChild = false
        s.ownerParentedHere = false
        s.leaseHeld = false
        s.intentCounter = 5
        s.desired = "stopped"
        s.view = state == .down ? "off" : state == .incomplete ? "needs_attention" : "turning_off"
        s.viewDetail = state == .incomplete ? "extras" : nil
        s.launch = .init(phase: "ended")
        s.extras = .init(state: state, ownedSupervisor: false, rows: state == .down ? [
            .init(profile: "work", generation: work, enabled: true, state: "stopped", canRetry: false)
        ] : [], revision: nil)
        return s
    }

    func testMissingExtrasKeepsSoloAndLegacySupervision() throws {
        let m = model()
        var s = try running(m)
        s.extras = nil
        m.snapshot = s
        XCTAssertEqual(m.face.row, "1")
        XCTAssertEqual(m.face.press, .openFullSettings)
        s.owner?.supervisor = false
        s.ownerObservedAt = nil
        m.snapshot = s
        XCTAssertEqual(m.face.row, "6")
        XCTAssertEqual(m.face.buttonLabel, "Turn First off")
        XCTAssertEqual(m.face.press, .stop(instance: instance, confirmed: false))
        s = try stopped(m, state: .down)
        s.extras = nil
        m.snapshot = s
        XCTAssertEqual(m.face.row, "15")
        XCTAssertEqual(m.face.title, "Briglia is off")
        XCTAssertEqual(m.face.press, .start)
    }

    func testVerifiedCompanionStopsOnlyThroughThePrimaryOnce() throws {
        let m = model()
        let s = try running(m)
        m.snapshot = s
        let press = m.face.press
        XCTAssertEqual(m.face.row, "6")
        XCTAssertEqual(m.face.buttonLabel, "Turn all assistants off")
        XCTAssertEqual(press, .stop(instance: instance, confirmed: false))
        m.perform(press)
        m.perform(press)
        XCTAssertEqual(m.face.press, .none)
        try XCTUnwrap(replies.first)(HostReply(code: "recorded", snapshot: s))
        m.perform(press)
        XCTAssertEqual(sent, [.stop(instance: instance, confirmed: false)])
        XCTAssertTrue(m.reached.isEmpty)
    }

    func testAfterTheLastOtherAssistantIsDeletedTheButtonIsForTheFirstOneAlone() throws {
        let m = model()
        var s = try running(m)
        s.extras = .init(state: .running, ownedSupervisor: true, rows: [], revision: revision)
        s.owner?.runner = RunnerFacts(api: 1, mainGeneration: main, hasExtras: false)
        m.snapshot = s
        XCTAssertEqual(m.face.row, "6")
        XCTAssertEqual(m.face.buttonLabel, "Turn First off")
        XCTAssertEqual(m.face.press, .stop(instance: instance, confirmed: false))
        m.lang = .it
        XCTAssertEqual(m.face.buttonLabel, "Spegni First")
        // The question before it stops a task is about the same one.
        s.owner?.taskActive = true
        m.snapshot = s
        XCTAssertEqual(m.face.press, .askBusy(instance: instance))
        for (lang, title, text) in [
            (Lang.en, "First is in the middle of a task.", "Turn it off anyway? The task stops."),
            (.it, "First sta svolgendo un lavoro.", "Spegnerlo comunque? Il lavoro si interrompe.")
        ] as [(Lang, String, String)] {
            m.lang = lang
            m.perform(m.face.press)
            XCTAssertEqual(m.question?.title, title)
            XCTAssertEqual(m.question?.text, text)
            XCTAssertEqual(m.question?.action, .stop(instance: instance, confirmed: true))
            m.answer(nil)
        }
        XCTAssertTrue(sent.isEmpty)
    }

    func testAfterACrashTheButtonIsForTheFirstOneAloneOnlyWhenThatIsSure() throws {
        let m = model()
        var s = try stopped(m, state: .running)
        s.desired = "running"
        s.view = "starting"
        s.launch = .init(phase: "ended", crashes: 1)
        s.extras = .init(state: .running, ownedSupervisor: true, rows: [], revision: revision)
        s.stored?.supervisor = true
        s.stored?.display.assistantName = "First"
        let known = s.stored?.runner
        let alone = RunnerFacts(api: 1, mainGeneration: main, hasExtras: false)
        for (facts, read, label) in [
            (alone, 999, "Turn First off"),
            (known, 999, "Turn all assistants off"),            // another one is there, only not in the list yet
            (nil, 999, "Turn all assistants off"),
            (alone, 970, "Turn all assistants off")             // too long ago
        ] as [(RunnerFacts?, Double, String)] {
            s.stored?.runner = facts
            s.storedAt = Date(timeIntervalSince1970: read)
            m.snapshot = s
            XCTAssertEqual(m.face.row, "9")
            XCTAssertEqual(m.face.buttonLabel, label)
            XCTAssertEqual(m.face.press, .stop(instance: nil, confirmed: false))
        }
        // The list still names one.
        s.stored?.runner = alone
        s.storedAt = Date(timeIntervalSince1970: 999)
        s.extras = parked()
        m.snapshot = s
        XCTAssertEqual(m.face.buttonLabel, "Turn all assistants off")
    }

    func testOffWhileTheRunnerIsCheckedIsSentOnce() throws {
        let press = Action.stop(instance: instance, confirmed: false)
        // The second time our own start is still on its way.
        for owned in [true, false] {
            sent = []
            let m = model()
            var s = try running(m)
            s.extras = .init(state: .checking, ownedSupervisor: owned, rows: try XCTUnwrap(s.extras?.rows), revision: nil)
            m.snapshot = s
            XCTAssertEqual(m.face.title, "Checking assistants…")
            XCTAssertEqual(m.face.press, press)
            m.perform(press)
            m.perform(press)
            XCTAssertEqual(sent, [.stop(instance: instance, confirmed: false)])
        }
        // A runner that isn't ours gets no Off from here.
        let other = model()
        var s = try running(other)
        s.extras = .init(state: .unavailable, ownedSupervisor: false, rows: [], revision: nil)
        other.snapshot = s
        XCTAssertNotEqual(other.face.press, press)
    }

    /// While all are off, a press on On comes when the last look is a moment old. It counts once, with the next look.
    func testOnPressedWhileTheStatusIsTooOldStartsWithTheNextOne() async throws {
        let m = model()
        var s = try stopped(m, state: .down)
        s.ownerObservedAt = 96.2
        m.snapshot = s
        XCTAssertEqual(m.face.row, "15")
        XCTAssertEqual(m.face.press, .start)
        XCTAssertTrue(m.face.awaitsStatus)
        m.perform(.start)
        m.perform(.start)
        let waiting = try XCTUnwrap(m.waitingPress)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(sent.isEmpty)
        s.ownerObservedAt = 99
        m.snapshot = s
        XCTAssertFalse(m.face.awaitsStatus)
        await waiting.value
        XCTAssertEqual(sent, [.start])
        // The next look says something else: nothing is started.
        sent = []
        let other = model()
        s.ownerObservedAt = 96.2
        other.snapshot = s
        other.perform(.start)
        other.snapshot = try running(other)
        await other.waitingPress?.value
        XCTAssertTrue(sent.isEmpty)
        // After a longer silence there is no On.
        s.ownerObservedAt = 84
        other.snapshot = s
        XCTAssertNotEqual(other.face.press, .start)
        other.perform(.start)
        XCTAssertTrue(sent.isEmpty)
    }

    /// On was pressed and no new status comes: the window says that it is checking, and nothing is started later.
    func testOnThatGetsNoNewStatusEndsWithTheWindowChecking() async throws {
        XCTAssertGreaterThan(BreeObservation.maxAge + AppModel.longestWait, BreeObservation.shownAge)
        let m = model()
        var s = try stopped(m, state: .down)
        s.ownerObservedAt = 96.2
        m.snapshot = s
        m.perform(.start)
        let waiting = try XCTUnwrap(m.waitingPress)
        // No answer at all for a moment is no answer to the press either.
        m.snapshot = nil
        XCTAssertEqual(m.face.title, "Checking…")
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(m.question)
        XCTAssertTrue(sent.isEmpty)
        s.ownerObservedAt = 84.9
        m.snapshot = s
        await waiting.value
        for (lang, title) in [(Lang.en, "Checking assistants…"), (.it, "Verifica degli assistenti…")] {
            m.lang = lang
            XCTAssertEqual(m.face.title, title)
        }
        XCTAssertEqual(m.face.button, .dimmed)
        XCTAssertEqual(m.face.press, .none)
        s.ownerObservedAt = 99
        m.snapshot = s
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(m.question)
        XCTAssertTrue(sent.isEmpty)
    }

    /// Off comes when the last status is a moment old. The next one says whether an assistant works, and only then Off asks.
    func testOffPressedWhileTheStatusIsTooOldAsksOnlyWhenOneWorks() async throws {
        enum Next: CaseIterable { case idle, working, none, other }
        for next in Next.allCases {
            sent = []
            let m = model()
            func status(_ state: String, at time: Double) throws -> Snapshot { try told(m, state, at: time) }
            let off = Action.stop(instance: instance, confirmed: false)
            m.snapshot = try status("free", at: 99)
            XCTAssertEqual(m.face.press, off)
            m.snapshot = try status("free", at: 96.2)
            XCTAssertEqual(m.face.press, .askBusy(instance: instance))
            // The button that was drawn a moment ago, and the one that is drawn now.
            m.perform(next == .idle ? off : m.face.press)
            let waiting = try XCTUnwrap(m.waitingPress, "\(next)")
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertNil(m.question)
            XCTAssertTrue(sent.isEmpty)
            switch next {
            case .idle: m.snapshot = try status("free", at: 99)
            case .working: m.snapshot = try status("working", at: 99)
            case .none: m.snapshot = try status("free", at: 84)
            case .other:
                var s = try status("free", at: 99)
                s.owner?.instanceID = self.next
                m.snapshot = s
            }
            await waiting.value
            XCTAssertEqual(sent, next == .idle ? [.stop(instance: instance, confirmed: false)] : [], "\(next)")
            XCTAssertEqual(m.question?.action, [.working, .none].contains(next) ? .stop(instance: instance, confirmed: true) : nil, "\(next)")
        }
        // One that was working is asked about at once.
        let m = model()
        var s = try running(m)
        s.owner?.taskActive = true
        s.ownerObservedAt = 96.2
        m.snapshot = s
        m.perform(m.face.press)
        XCTAssertNotNil(m.question)
    }

    /// Off waits only while a restart waits. An assistant that began to work meanwhile is asked about first.
    func testOffThatWaitsAsksFirstWhenOneBeganToWork() async throws {
        let m = model()
        var s = try running(m)
        s.pending = .init(id: "op", kind: "restart", phase: "handover", whenIdle: true, decision: "busy", targetOwned: true)
        s.view = "waiting_idle"
        s.ownerObservedAt = 96.2
        m.snapshot = s
        let press = Action.stop(instance: instance, confirmed: false)
        XCTAssertEqual(m.face.press, press)
        XCTAssertTrue(m.face.awaitsStatus)
        m.perform(press)
        let waiting = try XCTUnwrap(m.waitingPress)
        XCTAssertNil(m.question)
        s.owner?.taskActive = true
        s.ownerObservedAt = 99
        m.snapshot = s
        await waiting.value
        XCTAssertTrue(sent.isEmpty)
        let confirm = Action.stop(instance: instance, confirmed: true)
        XCTAssertEqual(m.question?.action, confirm)
        m.answer(confirm)
        XCTAssertEqual(sent, [.stop(instance: instance, confirmed: true)])
    }

    func testRetryNotSentOrUncertainIsSaidInBothLanguages() throws {
        for (state, en, it) in [(Snapshot.ExtraRetry.State.notSent, "wasn’t sent", "non è stata inviata"),
                                (.uncertain, "couldn’t confirm", "non ha potuto confermare")] {
            sent = []
            replies = []
            let m = model()
            m.snapshot = try running(m)
            let roster = try grid()
            let tap = try XCTUnwrap(m.assistantRetryHandler(installationID: installation, revision: revision) { _ in roster })
            tap(.retry(worker))
            tap(.retry(worker))
            XCTAssertEqual(sent, [.retryExtra(profile: "work", generation: work, revision: revision)])
            try XCTUnwrap(replies.first)(HostReply(code: "recorded"))
            XCTAssertFalse(m.face.banner?.text.contains(en) == true)
            m.snapshot?.extraRetry = .init(revision: next, state: state)
            XCTAssertFalse(m.face.banner?.text.contains(en) == true)
            m.snapshot?.extraRetry = .init(revision: revision, state: state)
            XCTAssertTrue(m.face.banner?.text.contains(en) == true)
            m.lang = .it
            XCTAssertTrue(m.face.banner?.text.contains(it) == true)
            let value = try XCTUnwrap(m.snapshot)
            XCTAssertEqual(HostXPCCodec.decodeReply(HostXPCCodec.encode(HostReply(code: "ok", snapshot: value)))?.snapshot?.extraRetry,
                           value.extraRetry)
            tap(.retry(worker))
            XCTAssertEqual(sent.count, 1)
        }
    }

    func testFirstStartConsentDoesNotCarryAcrossAdoption() throws {
        let m = model()
        var s = try stopped(m, state: .down)
        s.adoption?.hostedEstablished = false
        m.snapshot = s
        m.perform(.start)
        let consent = try XCTUnwrap(m.question?.action)
        XCTAssertEqual(consent, .start)
        XCTAssertTrue(sent.isEmpty)
        m.answer(consent)
        XCTAssertEqual(sent, [.setConsent])
        let changed = m.supportFolder.appendingPathComponent("other-store").path
        s.adoption?.dataRoot = changed
        s.stored?.dataRoot = changed
        m.snapshot = s
        try XCTUnwrap(replies.first)(HostReply(code: "ok"))
        XCTAssertEqual(sent, [.setConsent])
    }

    func testBusyCancelConfirmAndRepeatedAnswers() throws {
        let m = model()
        var s = try running(m)
        s.owner?.taskActive = true
        m.snapshot = s
        let ask = m.face.press
        XCTAssertEqual(ask, .askBusy(instance: instance))
        m.perform(ask)
        let confirm = try XCTUnwrap(m.question?.action)
        XCTAssertEqual(confirm, .stop(instance: instance, confirmed: true))
        m.perform(confirm)
        m.answer(nil)
        XCTAssertTrue(sent.isEmpty)
        m.perform(ask)
        m.answer(confirm)
        m.answer(confirm)
        XCTAssertEqual(sent, [.stop(instance: instance, confirmed: true)])
    }

    func testBusyConfirmationCannotMoveToAnotherAdoptionOrInstance() throws {
        let m = model()
        var s = try running(m)
        s.owner?.taskActive = true
        for change in [0, 1, 2, 3] {
            m.snapshot = s
            m.perform(m.face.press)
            let confirm = try XCTUnwrap(m.question?.action)
            switch change {
            case 0: m.snapshot?.adoption?.dataRoot += "-new"
            case 1: m.snapshot?.owner?.instanceID = next
            case 2: m.snapshot?.extras = nil
            default: m.snapshot?.ownerObservedAt = 69
            }
            m.answer(confirm)
        }
        XCTAssertTrue(sent.isEmpty)
    }

    /// The first assistant is started anew while its busy question is open: the answer still means Off.
    func testAnOffConfirmedForTheOneBeforeIsAskedAgain() throws {
        for busy in [true, false] {
            sent = []
            let m = model()
            var s = try running(m)
            s.owner?.taskActive = true
            m.snapshot = s
            m.perform(m.face.press)
            let confirm = try XCTUnwrap(m.question?.action)
            m.snapshot?.owner?.instanceID = next
            m.snapshot?.owner?.taskActive = busy
            m.answer(confirm)
            if busy {
                XCTAssertTrue(sent.isEmpty, "the new one is asked about first")
                XCTAssertEqual(m.question?.action, .stop(instance: next, confirmed: true))
            } else {
                XCTAssertNil(m.question)
                XCTAssertEqual(sent, [.stop(instance: next, confirmed: false)], "only while it is idle")
            }
        }
    }

    func testAPressRefusedBecauseOfAnotherRunnerSaysSo() throws {
        for (lang, title) in [(Lang.en, "Nothing was changed"), (.it, "Non è stato modificato nulla")] {
            replies = []
            let m = model()
            m.lang = lang
            m.snapshot = try running(m)
            m.perform(m.face.press)
            try XCTUnwrap(replies.first)(HostReply(code: "refused", refusal: "supervised"))
            XCTAssertEqual(m.question?.title, title)
            XCTAssertEqual(m.question?.action, Action.none)
        }
    }

    func testConditionalStopRefusedBusyStillNeedsExplicitConfirmation() throws {
        let m = model()
        var s = try running(m)
        m.snapshot = s
        m.perform(m.face.press)
        s.owner?.taskActive = true
        s.pass = 8
        s.begun = 8
        try XCTUnwrap(replies.first)(HostReply(code: "refused", refusal: "busy_ask", snapshot: s))
        let confirm = try XCTUnwrap(m.question?.action)
        XCTAssertEqual(sent, [.stop(instance: instance, confirmed: false)])
        m.answer(confirm)
        XCTAssertEqual(sent, [.stop(instance: instance, confirmed: false), .stop(instance: instance, confirmed: true)])
    }

    func testRecheckingDuringHandoverRetainsOneBoundCancel() throws {
        let m = model()
        var s = try running(m)
        s.extras = .init(state: .checking, ownedSupervisor: false, rows: [], revision: nil)
        s.pending = .init(id: "op", kind: "restart", phase: "handover", whenIdle: true, decision: "busy", targetOwned: true)
        s.view = "waiting_idle"
        m.snapshot = s
        XCTAssertEqual(m.face.press, .none)
        let cancel = try XCTUnwrap(m.face.lineAction?.action)
        m.perform(.cancel(id: "another"))
        m.perform(cancel)
        m.perform(cancel)
        XCTAssertEqual(sent, [.cancel(id: "op")])
        m.snapshot?.pending?.cancelling = true
        try XCTUnwrap(replies.first)(HostReply(code: "recorded"))
        m.perform(cancel)
        XCTAssertEqual(sent.count, 1)
    }

    func testForeignTerminalMoveAndSupervisedTakeoverStaySeparate() throws {
        let m = model()
        var s = try running(m)
        s.owner?.ownerKind = "terminal_chat"
        s.owner?.tty = true
        s.ownerIsOwnChild = false
        s.ownerParentedHere = false
        s.launch = nil
        s.view = "another_owner"
        m.snapshot = s
        XCTAssertEqual(m.face.press, .openFullSettings)
        s.owner?.supervisor = false
        m.snapshot = s
        XCTAssertFalse(m.face.press.isPowerRequest)
        XCTAssertNil(m.face.banner)
        s.extras = .init(state: .unavailable, ownedSupervisor: false, rows: [], revision: nil)
        m.snapshot = s
        XCTAssertEqual(m.face.row, "10")
        XCTAssertEqual(m.face.banner?.action, .move(instance: instance))
        s.owner?.supervisor = true
        s.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil)
        m.snapshot = s
        XCTAssertEqual(m.face.row, "1")
        XCTAssertNil(m.face.banner)
        m.perform(.stop(instance: instance, confirmed: false))
        XCTAssertTrue(sent.isEmpty)
    }

    func testAssistantsFromTerminalFinishThereAndAreSaid() throws {
        let m = model()
        var s = try running(m)
        s.owner?.supervisor = false
        s.extras = .init(state: .leaving, ownedSupervisor: false, rows: [], revision: nil)
        m.snapshot = s
        XCTAssertEqual(m.face.row, "6")
        XCTAssertEqual(m.face.title, "First is on")
        XCTAssertEqual(m.face.line, "Your other assistants finish their work in Terminal, then they go on here.")
        XCTAssertEqual(m.face.buttonLabel, "Turn all assistants off")
        // Nobody says what they do there, so Off asks.
        XCTAssertEqual(m.face.press, .askBusy(instance: instance))
        m.lang = .it
        XCTAssertEqual(m.face.line, "Gli altri assistenti finiscono il lavoro nel Terminale, poi continuano qui.")
        // Another program's runner, or an older Briglia's: only its end frees them.
        s.owner?.supervisor = true
        s.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil)
        m.snapshot = s
        XCTAssertEqual(m.face.line, "Gli altri assistenti non sono stati avviati da questa app. Riavvia questo Mac, poi accendi First da qui.")
        m.lang = .en
        XCTAssertEqual(m.face.line, "Your other assistants were not started by this app. Restart this Mac, then turn First on here.")
    }

    /// Stop using the app turns the others off. The one in a Terminal window of its own goes on, and the last page says so.
    func testTheLastPageOfLeavingNamesAnAssistantThatIsStillOpenInTerminal() throws {
        let off = "Your assistants are off and won't start when you log in."
        let open = "work is still open in its own Terminal window. None of your assistants will start when you log in."
        for (state, line) in [("stopped", off), ("elsewhere", open)] {
            let m = model()
            func pass(_ n: Int, looked: Double = 99, _ state: String = "stopped") throws -> Snapshot {
                var s = try stopped(m, state: .down)
                s.extras = .init(state: .down, ownedSupervisor: false, rows: [
                    .init(profile: "work", generation: work, enabled: true, state: state, canRetry: false)
                ], revision: nil, lookedAt: looked)
                s.pass = n
                s.begun = n
                return s
            }
            m.take(try pass(7))
            m.settings(.stopUsingApp)
            m.answer(.stopUsingApp)
            XCTAssertEqual(m.leave?.phase, .stopping)
            m.take(try pass(8))
            // Everything was off already, but that look is older than the press. The next one decides.
            m.take(try pass(9))
            m.advanceLeave()
            XCTAssertEqual(m.leave?.phase, .stopping)
            XCTAssertFalse(m.leaveStuck)
            m.advanceLeave()
            XCTAssertEqual(sent.filter { $0 == .lookAtOthers }.count, state == "stopped" ? 1 : 2, "one question for each leave, not for each pass")
            m.take(try pass(10, looked: 100, state))
            let deadline = Date().addingTimeInterval(30)
            while m.leave?.phase != .done, Date() < deadline { m.advanceLeave(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            XCTAssertEqual(m.leave?.phase, .done)
            // The sheet covers the window's line, so it names who goes on as well.
            XCTAssertEqual(m.question?.action, .leaveQuit)
            XCTAssertEqual(m.question?.text, state == "elsewhere" ? "work is still open in its own Terminal window." : "")
            // The background part is gone, and with it every other word about them.
            m.snapshot = nil
            XCTAssertEqual(m.face.row, "22")
            XCTAssertEqual(m.face.line, line)
            XCTAssertEqual(m.settings.stillOpen, state == "elsewhere" ? ["work"] : [])
            XCTAssertFalse(sent.contains { if case .stop = $0 { return true } else { return false } }, "all of it was off already")
        }
        XCTAssertEqual(LeaveRules.doneLine(L(.it), others: true, open: ["Work", "Home"]),
                       "Ancora in finestre del Terminale: Work, Home. Nessuno dei tuoi assistenti partirà quando accedi.")
        // A record written before this was kept is read as before.
        let old = Data(#"{"phase":"done","started":0,"phaseAt":0,"executable":"/x","others":true}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(LeaveRecord.self, from: old).open, [])
        XCTAssertEqual(try JSONDecoder().decode(LeaveRecord.self, from: old).names, [:])
    }

    /// Its Off comes by itself, with whatever status is there. One that is a moment too old is no reason to ask.
    func testStopUsingTheAppAsksOnlyWhenOneWorks() throws {
        for state in ["free", "working"] {
            sent = []
            let m = model()
            m.take(try told(m, "free", at: 99))
            m.settings(.stopUsingApp)
            m.answer(.stopUsingApp)
            XCTAssertEqual(m.leave?.phase, .stopping)
            m.take(try told(m, "free", at: 99, pass: 8))
            m.take(try told(m, "free", at: 96.2, pass: 9))
            m.advanceLeave()
            XCTAssertNil(m.question)
            XCTAssertEqual(m.leave?.offAsked, false)
            m.take(try told(m, state, at: 99, pass: 10))
            m.advanceLeave()
            m.advanceLeave()
            let off = HostRequest.stop(instance: instance, confirmed: false)
            XCTAssertEqual(sent.filter { $0 == off }, state == "free" ? [off] : [])
            XCTAssertEqual(m.question?.action, state == "free" ? nil : .stop(instance: instance, confirmed: true))
        }
    }

    func testLeavingGoesOnWhenNobodyCanLookAtTheOthers() throws {
        // The looks keep failing, or the background part never learns anything about the others.
        for known in [true, false] {
            let m = model()
            m.leaveVerifyBound = 1
            func pass(_ n: Int) throws -> Snapshot {
                var s = try stopped(m, state: .down)
                s.extras?.lookedAt = 99
                s.pass = n
                s.begun = n
                return s
            }
            m.take(try pass(7))
            m.settings(.stopUsingApp)
            m.answer(.stopUsingApp)
            m.take(try pass(8))
            var last = try pass(9)
            if !known { last.extras = nil; last.stored = nil }
            m.take(last)
            m.advanceLeave()
            XCTAssertEqual(m.leave?.phase, .stopping)
            XCTAssertFalse(m.leaveStuck)
            let deadline = Date().addingTimeInterval(30)
            while m.leave?.phase != .done, Date() < deadline { m.advanceLeave(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            XCTAssertEqual(m.leave?.phase, .done)
            XCTAssertEqual(m.face.line, "An assistant may still be open in its own Terminal window. None of your assistants will start when you log in.")
            XCTAssertFalse(sent.contains { if case .stop = $0 { return true } else { return false } }, "all of it was off already")
        }
    }

    func testAnAssistantOpenInItsOwnTerminalIsNamedAndTheOthersCanBeTurnedOff() throws {
        let m = model()
        m.snapshot = try running(m)
        m.snapshot?.extras = parked(state: "elsewhere", retry: false)
        XCTAssertEqual(m.face.row, "6")
        XCTAssertEqual(m.face.press, .stop(instance: instance, confirmed: false))
        var off = try stopped(m, state: .down)
        off.extras = .init(state: .down, ownedSupervisor: false, rows: [
            .init(profile: "work", generation: work, enabled: true, state: "elsewhere", canRetry: false)
        ], revision: nil)
        m.snapshot = off
        XCTAssertEqual(m.face.title, "Not all assistants are off")
        XCTAssertEqual(m.face.line, "work is still open in its own Terminal window.")
        XCTAssertEqual(m.face.press, .start)
        m.lang = .it
        XCTAssertEqual(m.face.line, "work è ancora in una sua finestra del Terminale.")
    }

    func testContradictionsStaleOrMissingEvidenceCannotGiveControl() throws {
        let m = model()
        let mutations: [(inout Snapshot) -> Void] = [
            { $0.view = "supervised" }, { $0.view = "stale" }, { $0.owner?.ownerKind = "supervised" },
            { $0.owner?.supervisor = nil }, { $0.owner?.supervisor = false }, { $0.owner?.hostAPI = 2 },
            { $0.ownerIsOwnChild = false }, { $0.ownerParentedHere = false }, { $0.ownerParentedHere = nil },
            { $0.owner?.intentCounter = 9 }, { $0.launch?.purpose = "pairing" }, { $0.owner?.runner = nil },
            { $0.leaseHeld = false }, { $0.leaseNotKnown = true }, { $0.ownerOutdated = true },
            { $0.shuttingDown = true }, { $0.observed = false }, { $0.recordsReadable = false },
            { $0.pass = nil }, { $0.ownerObservedAt = 69 }, { $0.ownerObservedAt = 101 },
            { $0.ownerObservedAt = nil }, { $0.adoption?.executable += "-new" },
            { $0.extras = self.parked(state: "unknown", retry: false) },
            { $0.extras = .init(state: .running, ownedSupervisor: false, rows: [], revision: nil) },
            { $0.extras = .init(state: .unavailable, ownedSupervisor: false, rows: [], revision: nil) }
        ]
        for (index, change) in mutations.enumerated() {
            var s = try running(m)
            change(&s)
            m.snapshot = s
            // Unreadable records are said as such, with Try again: it turns nothing on or off.
            if s.recordsReadable { XCTAssertFalse(m.face.press.isPowerRequest, "mutation \(index)") }
            else { XCTAssertEqual(m.face.press, .retry) }
            m.perform(.stop(instance: instance, confirmed: false))
        }
        XCTAssertTrue(sent.isEmpty)
    }

    func testCheckingAndUnavailableDoNotClaimOff() throws {
        let m = model()
        var s = try running(m)
        s.owner?.supervisor = false
        s.extras = .init(state: .checking, ownedSupervisor: false, rows: [], revision: nil)
        m.snapshot = s
        XCTAssertEqual(m.face.title, "Checking assistants…")
        XCTAssertEqual(m.face.press, .askBusy(instance: instance))
        m.lang = .it
        XCTAssertEqual(m.face.title, "Verifica degli assistenti…")
        s.extras = .init(state: .unavailable, ownedSupervisor: false, rows: [], revision: nil)
        m.snapshot = s
        XCTAssertEqual(m.face.press, .askBusy(instance: instance))
        XCTAssertEqual(m.face.banner?.action, .retry)
        XCTAssertEqual(m.face.button, .attention)
        s.view = "off"
        s.owner = nil
        m.snapshot = s
        XCTAssertEqual(m.face.press, .none)
        XCTAssertNotEqual(m.face.button, .off)
    }

    func testOffNeedsOnlyOurOwnFirstAssistant() throws {
        let changes: [(String, (inout Snapshot) -> Void)] = [
            ("the CLI can't say how the others are", { s in
                s.owner?.supervisor = nil
                s.owner?.runner = .init(api: 1, mainGeneration: nil, hasExtras: nil)
                s.extras = .init(state: .unavailable, ownedSupervisor: false, rows: [], revision: nil)
            }),
            ("their runner was given up", { s in
                s.owner?.supervisor = false
                s.extras = .init(state: .unavailable, ownedSupervisor: false, rows: [], revision: nil)
            }),
            ("no update report", { s in
                s.owner?.updates?.managed = false
                s.owner?.updates?.hostReportAt = nil
            }),
            ("the last answer is a little old", { s in s.ownerObservedAt = 70.5 })
        ]
        for (name, change) in changes {
            sent = []
            let m = model()
            var s = try running(m)
            change(&s)
            m.snapshot = s
            var press = m.face.press
            if press == .askBusy(instance: instance) {
                m.perform(press)
                XCTAssertEqual(m.question?.title, "An assistant may still be working.", name)
                press = try XCTUnwrap(m.question?.action, name)
                m.answer(press)
            } else {
                m.perform(press)
            }
            guard case .stop(instance: instance, _)? = sent.first else { return XCTFail(name) }
            XCTAssertEqual(sent.count, 1, name)
        }
        // "Try again" stays beside it.
        sent = []
        let m = model()
        var s = try running(m)
        changes[0].1(&s)
        m.snapshot = s
        XCTAssertEqual(m.face.title, "Can't check the other assistants")
        XCTAssertEqual(m.face.line, "First is on.")
        XCTAssertEqual(m.face.buttonLabel, "Turn all assistants off")
        m.perform(.retry)
        XCTAssertEqual(sent, [.retry])
        m.lang = .it
        XCTAssertEqual(m.face.line, "First è acceso.")
    }

    func testAStartIsSaidWhileNobodyCanAnswerYet() throws {
        let m = model()
        var s = try stopped(m, state: .checking)
        s.desired = "running"
        s.view = "starting"
        s.launch = .init(phase: "running")
        m.snapshot = s
        XCTAssertEqual(m.face.row, "7")
        XCTAssertEqual(m.face.title, "Starting…")
        XCTAssertEqual(m.face.buttonLabel, "Turn all assistants off")
        XCTAssertEqual(m.face.press, .stop(instance: nil, confirmed: false))
        // On was taken, and the first one isn't launched yet.
        s.launch = .init(phase: "ended")
        m.snapshot = s
        XCTAssertEqual(m.face.title, "Starting…")
        XCTAssertEqual(m.face.press, .none)
        // The first one crashed. It is started again after a wait, and Off is possible meanwhile.
        for view in ["starting", "one_moment"] {
            s.launch = .init(phase: "ended", crashes: 1)
            s.view = view
            m.snapshot = s
            XCTAssertEqual(m.face.row, "9")
            XCTAssertEqual(m.face.line, "Starting it again…")
            XCTAssertEqual(m.face.buttonLabel, "Turn all assistants off")
            XCTAssertEqual(m.face.press, .stop(instance: nil, confirmed: false))
        }
        m.perform(m.face.press)
        XCTAssertEqual(sent, [.stop(instance: nil, confirmed: false)])
    }

    /// First is started beside the others, and nothing clear is known about their runner so far.
    private func triedAgain(_ m: AppModel, _ tries: Int, view: String = "not_known") throws -> Snapshot {
        var s = try stopped(m, state: .checking)
        s.desired = "running"
        s.view = view
        s.stored?.supervisor = true
        s.extras = .init(state: .checking, ownedSupervisor: true, rows: [
            .init(profile: "work", generation: work, enabled: true, state: "running", canRetry: false)
        ], revision: nil)
        s.startTries = tries
        return s
    }

    func testAStartThatIsTriedAgainSaysSoAndCanBeEnded() throws {
        for view in ["not_known", "one_moment", "starting"] {
            for tries in 1...4 {
                sent = []
                replies = []
                let m = model()
                m.snapshot = try triedAgain(m, tries, view: view)
                XCTAssertEqual(m.face.row, "7")
                XCTAssertEqual(m.face.title, "Starting…")
                XCTAssertEqual(m.face.line, tries < 3 ? "" : "It is taking longer than usual.")
                XCTAssertEqual(m.face.banner?.text, tries < 3 ? nil : "Briglia keeps trying.")
                XCTAssertEqual(m.face.banner?.button, tries < 3 ? nil : "Try again")
                XCTAssertEqual(m.face.buttonLabel, "Turn all assistants off")
                m.lang = .it
                XCTAssertEqual(m.face.title, "Avvio…")
                XCTAssertEqual(m.face.line, tries < 3 ? "" : "Ci vuole più del solito.")
                XCTAssertEqual(m.face.banner?.text, tries < 3 ? nil : "Briglia continua a provare.")
                m.perform(tries < 3 ? m.face.press : .retry)
                XCTAssertEqual(sent, [tries < 3 ? .stop(instance: nil, confirmed: false) : .retry])
            }
        }
        // Off is there beside "Try again" too.
        sent = []
        let m = model()
        m.snapshot = try triedAgain(m, 9)
        m.perform(m.face.press)
        XCTAssertEqual(sent, [.stop(instance: nil, confirmed: false)])
    }

    func testAStartThatIsTriedAgainIsNotCalledSilentOrSomebodyElses() throws {
        let m = model()
        var input = WindowInput(snapshot: try triedAgain(m, 1), sameViewFor: 10 * WindowModel.waitBound)
        input.monotonicNow = 100
        XCTAssertEqual(WindowModel.face(input, lang: .en).row, "7")
        XCTAssertNil(WindowModel.face(input, lang: .en).banner)
        input.snapshot?.startTries = nil
        XCTAssertEqual(WindowModel.face(input, lang: .en).row, "2", "without that, Briglia is not answering")
        // A runner that isn't this app's keeps its own sentence.
        input.snapshot?.startTries = 1
        input.snapshot?.view = "supervised"
        input.snapshot?.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil)
        XCTAssertEqual(WindowModel.face(input, lang: .en).row, "1")
        XCTAssertEqual(WindowModel.face(input, lang: .en).title, WindowModel.runsTogether(L(.en)))
    }

    func testShutdownRecoveryRequiresPositiveDownAndFreshVacancy() throws {
        let m = model()
        m.snapshot = try stopped(m, state: .stopping)
        XCTAssertEqual(m.face.button, .pulsingOff)
        XCTAssertEqual(m.face.press, .none)
        m.snapshot = try stopped(m, state: .incomplete)
        XCTAssertEqual(m.face.title, "Not all assistants are off")
        m.lang = .it
        XCTAssertEqual(m.face.title, "Non tutti gli assistenti sono spenti")
        XCTAssertEqual(m.face.banner?.action, .retry)
        m.perform(m.face.press)
        m.perform(.retry)
        XCTAssertEqual(sent, [.retry])
        try XCTUnwrap(replies.first)(HostReply(code: "nothing"))
        var down = try stopped(m, state: .down)
        down.pass = 8
        down.begun = 8
        m.take(down)
        XCTAssertEqual(m.face.title, "Tutti gli assistenti sono spenti")
        XCTAssertEqual(m.face.press, .start)
        let mutations: [(inout Snapshot) -> Void] = [
            { $0.leaseHeld = true }, { $0.leaseNotKnown = true }, { $0.ownerObservedAt = 0 },
            { $0.storedAt = nil }, { $0.stored?.supervisor = true }, { $0.desired = "running" },
            { $0.extras = .init(state: .incomplete, ownedSupervisor: false, rows: [], revision: nil) },
            { $0.extras = .init(state: .down, ownedSupervisor: false, rows: [
                .init(profile: "work", generation: self.work, enabled: true, state: "running", canRetry: false)
            ], revision: nil) }
        ]
        for change in mutations {
            var unsafe = down
            change(&unsafe)
            m.snapshot = unsafe
            XCTAssertNotEqual(m.face.press, .start)
            XCTAssertNotEqual(m.face.button, .off)
        }
        m.snapshot = down
        m.perform(.start)
        m.perform(.start)
        XCTAssertEqual(sent, [.retry, .start])
    }

    func testPendingStopPairingAttentionAndWaitingKeepTheirActions() throws {
        let m = model()
        var s = try running(m)
        s.pending = .init(id: "stop", kind: "stop", phase: "sent", targetOwned: true)
        s.view = "did_not_answer"
        m.snapshot = s
        XCTAssertEqual(m.face.press, .none)
        XCTAssertEqual(m.face.banner?.action, .turnOffAnyway(id: "stop"))
        XCTAssertEqual(m.face.banner?.extra.first?.action, .cancel(id: "stop"))
        s.pending = .init(id: "pair", kind: "pairing", phase: "code")
        s.view = "pairing"
        m.snapshot = s
        XCTAssertEqual(m.face.press, .cancel(id: "pair"))
        s.pending = .init(id: "switch", kind: "switch", phase: "handover", whenIdle: true, decision: "busy")
        s.view = "waiting_idle"
        m.snapshot = s
        XCTAssertEqual(m.face.lineAction?.action, .cancel(id: "switch"))
        s.lastError = "sweep_failed"
        m.snapshot = s
        XCTAssertEqual(m.face.row, "2")
        XCTAssertEqual(m.face.press, .retry)
        s.lastError = nil
        s.pending = nil
        s.view = "running"
        s.adoption?.permissionsPassed = "partial"
        s.owner?.updates?.explicitlyIdle = nil
        s.owner?.updates?.active = OwnerUpdates.Intent.parse([
            "id": "update", "waiting_for": "free", "steps": [["kind": "cli", "state": "waiting"]]
        ] as [String: Any])
        m.snapshot = s
        XCTAssertEqual(m.face.banner?.action, .giveAccess)
        XCTAssertEqual(m.face.updateAction, .update(.cancel(id: "update")))
        // The other one is at rest.
        XCTAssertEqual(m.face.update?.line, "The update will finish when First is free.")
        s.extras = s.extras.map { all in
            .init(state: all.state, ownedSupervisor: all.ownedSupervisor, rows: all.rows.enumerated().map { place, row in
                .init(profile: row.profile, generation: row.generation, enabled: row.enabled,
                      state: place == 0 ? "running" : row.state, canRetry: row.canRetry)
            }, revision: all.revision)
        }
        // As the app takes in each status: Settings follows in the same step.
        s.pass = 8
        s.begun = 8
        m.take(s)
        XCTAssertEqual(m.face.update?.line, "The update will finish when every assistant is free.")
        XCTAssertEqual(m.settings.updateRow(m.l)?.line, m.face.update?.line)
    }

    private var worker: AssistantTarget {
        .init(installationID: installation, profileID: "work", generation: work)
    }

    private func grid(generation: String? = nil, canRetry: Bool = true, failed: Bool = true,
                      primaryGeneration: String? = nil, includeWorker: Bool = true) throws -> AssistantGridSnapshot {
        let first = AssistantTarget(installationID: installation, profileID: "default",
                                    generation: primaryGeneration ?? main)
        let second = AssistantTarget(installationID: installation, profileID: "work", generation: generation ?? work)
        var rows: [AssistantGridSnapshot.Row] = [
            .init(id: first, name: "First", character: .bree, provider: "A", state: .starting,
                  canChooseProvider: false, canOpenSettings: false, canRetry: false)
        ]
        if includeWorker {
            // Its AI may not be known. That never stands in the way of trying again.
            rows.append(.init(id: second, name: "Work", character: .ginger, provider: "",
                              state: failed ? .failed : .starting,
                              canChooseProvider: false, canOpenSettings: false, canRetry: canRetry))
        }
        return try XCTUnwrap(AssistantGridSnapshot(computer: "Test", rows: rows,
                                                  canCreate: false, canManagePhones: false))
    }

    func testRetrySpendsDisplayedRevisionOnceAcrossPollsAndRefusal() throws {
        let m = model()
        var s = try running(m)
        m.take(s)
        let roster = try grid()
        let send = try XCTUnwrap(m.assistantRetryHandler(installationID: installation, revision: revision) { _ in roster })
        let input = AssistantGridInput(snapshot: roster, send: send)
        s.pass = 8
        s.begun = 8
        s.ownerObservedAt = 100
        m.take(s)
        input.perform(.retry(worker))
        input.perform(.retry(worker))
        XCTAssertEqual(sent, [.retryExtra(profile: "work", generation: work, revision: revision)])
        try XCTUnwrap(replies.first)(HostReply(code: "refused", refusal: "stale", snapshot: s))
        input.perform(.retry(worker))
        XCTAssertNil(m.assistantRetryHandler(installationID: installation, revision: revision) { _ in roster })
        s.extras = parked(next)
        s.pass = 9
        s.begun = 9
        m.take(s)
        input.perform(.retry(worker))
        XCTAssertEqual(sent.count, 1)
        let refreshed = try XCTUnwrap(m.assistantRetryHandler(installationID: installation, revision: next) { _ in roster })
        refreshed(.retry(worker))
        XCTAssertEqual(sent.last, .retryExtra(profile: "work", generation: work, revision: next))
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(m.reached.isEmpty)
    }

    func testRetryNeedsIndependentCompleteRosterAndExactAction() throws {
        let m = model()
        m.snapshot = try running(m)
        let roster = try grid()
        XCTAssertNil(m.assistantRetryHandler(installationID: installation, revision: revision) { _ in nil })
        XCTAssertNil(m.assistantRetryHandler(installationID: "other", revision: revision) { _ in roster })
        XCTAssertNil(m.assistantRetryHandler(installationID: installation, revision: next) { _ in roster })
        for invalid in try [grid(generation: replacement), grid(primaryGeneration: replacement), grid(includeWorker: false)] {
            XCTAssertNil(m.assistantRetryHandler(installationID: installation, revision: revision) { _ in invalid })
        }
        var current: AssistantGridSnapshot? = roster
        let send = try XCTUnwrap(m.assistantRetryHandler(installationID: installation, revision: revision) { _ in current })
        send(.retry(.init(installationID: "other", profileID: "work", generation: work)))
        send(.retry(.init(installationID: installation, profileID: "other", generation: work)))
        send(.retry(.init(installationID: installation, profileID: "work", generation: replacement)))
        send(.provider(worker))
        send(.settings(worker))
        send(.newAssistant(installationID: installation))
        current = nil
        send(.retry(worker))
        current = try grid(generation: replacement)
        send(.retry(worker))
        current = try grid(canRetry: false)
        send(.retry(worker))
        current = try grid(failed: false)
        send(.retry(worker))
        XCTAssertTrue(sent.isEmpty)
    }

    func testRetryDoesNotReviveAfterSwitchPendingStaleOrReusedProfile() throws {
        let m = model()
        let s = try running(m)
        let roster = try grid()
        let mutations: [(inout Snapshot) -> Void] = [
            { $0.adoption?.dataRoot += "-new" }, { $0.installationID = "another" },
            { $0.starter = "starter-B" }, { $0.owner?.instanceID = self.next }, { $0.owner?.image = 2 },
            { $0.owner?.updates?.generation = 5 }, { $0.owner?.admissionOpen = false },
            { $0.pending = .init(id: "op", kind: "restart", phase: "handover") },
            { $0.extras = self.parked(self.next) }, { $0.extras = self.parked(generation: self.replacement) },
            { $0.extras = self.parked(retry: false) }, { $0.ownerObservedAt = 90 },
            { $0.owner?.updates?.explicitlyIdle = nil }, { $0.observed = false }, { $0.extras = nil }
        ]
        for change in mutations {
            m.snapshot = s
            let send = try XCTUnwrap(m.assistantRetryHandler(installationID: installation, revision: revision) { _ in roster })
            var other = s
            change(&other)
            m.snapshot = other
            send(.retry(worker))
            m.snapshot = s
            send(.retry(worker))
        }
        XCTAssertTrue(sent.isEmpty)
    }

    func testRetryRejectsIneligibleAndAmbiguousRowsAndDisabledWindow() throws {
        let m = model()
        let roster = try grid()
        let s = try running(m)
        let row = try XCTUnwrap(s.extras?.rows.first)
        for invalid in [parked(enabled: false), parked(state: "waiting"), parked(retry: false),
                        parked("invalid"), .init(state: .running, ownedSupervisor: true, rows: [row, row], revision: revision)] {
            m.snapshot = s
            m.snapshot?.extras = invalid
            let send = m.assistantRetryHandler(installationID: installation, revision: invalid.revision ?? revision) { _ in roster }
            XCTAssertNil(send)
        }
        m.snapshot = s
        let send = try XCTUnwrap(m.assistantRetryHandler(installationID: installation, revision: revision) { _ in roster })
        m.question = Questions.busy(m.l, instance: instance)
        send(.retry(worker))
        m.answer(nil)
        send(.retry(worker))
        m.background = .requiresApproval
        XCTAssertNil(m.assistantRetryHandler(installationID: installation, revision: revision) { _ in roster })
        XCTAssertTrue(sent.isEmpty)
    }
}
