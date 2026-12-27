import XCTest
import HostKit
@testable import BrigliaUI

/// Beta B design §2.3–§2.6 and §3.5, plan §7.2–§7.3 and §7.9 (B2b): the consent on a clean Mac, the Installing screen, its
/// problems and the waits it tries again after, the tools afterwards, and the resume rule for this app's own install.
/// Against stand-ins for the starter, the CLI, the install, the clean check and the disk; nothing is installed or looked at.
@MainActor
final class InstallScreenTests: XCTestCase {
    final class Fake: @unchecked Sendable {
        var requests: [HostRequest] = []
        var candidates: [Finder.Candidate] = []
        var clean: CleanCheck.Result = .clean
        var free: Int64? = 120_000_000_000
        /// The install's answers, one per run (the last one repeats); a run's progress callbacks are kept.
        var outcomes: [CLIInstallOutcome] = [.installed(version: "0.2.80", sequence: 136)]
        var runs = 0
        var progress: [@Sendable (CLIInstallStep) -> Void] = []
        /// When set, a run waits here until the test lets it end.
        var hold = false
        var held: [CheckedContinuation<CLIInstallOutcome, Never>] = []
        var cliCalls: [String] = []
        var finds = 0
        var cleanLooks = 0
        /// The bound start of the tools (B2b round 1, finding 2): the releases it was asked for, its answers (one per
        /// start; the last one repeats), and the children it started.
        var toolsReleases: [PlacedRelease] = []
        var toolsAnswers: [PlacedStart] = [.started]
        var toolsReply: [String: Any]? = ["schema": 1, "ok": true, "marked": true, "packs": [] as [Any]]
        var toolsHold = false
        var children: [FakeChild] = []
        /// When set, the bound start waits here, after the release is asked for and before the child is made.
        var toolsHoldStart = false
        /// When set, the bound start waits here after the child is made, before it hands it over.
        var toolsHoldAfterMade = false
        let toolsStartGate = DispatchSemaphore(value: 0)
        /// The found CLI's bundle-check (B2b round 1, note 5).
        var bundleOK: Bool? = true
        var bundleChecks: [String] = []
    }

    /// A tools child that answers `reply`, or waits (`hold`) until it is ended or released.
    final class FakeChild: SetupChildHandle, @unchecked Sendable {
        let reply: [String: Any]?
        let hold: Bool
        let released = DispatchSemaphore(value: 0)
        private(set) var ended = false
        init(reply: [String: Any]?, hold: Bool) { self.reply = reply; self.hold = hold }
        func waitForReply() -> [String: Any]? {
            if hold { released.wait() }
            return ended ? nil : reply
        }
        func end() { ended = true; released.signal() }
        func release() { released.signal() }
    }

    func model(_ f: Fake, retry: Double = 0.05) -> AppModel {
        AppModel(outside: AppOutside(send: { request, reply in
            f.requests.append(request)
            if request == .findBriglia { return reply(HostReply(code: "ok", candidates: [])) }
            reply(HostReply(code: "ok"))
        }, cli: { _, operation, then in
            f.cliCalls.append(operation)
            then(operation == "packs.setup" ? ["schema": 1, "ok": true, "marked": true, "packs": []] : nil)
        }, findBriglia: { _ in f.finds += 1; return f.candidates }, installCLI: { progress in
            f.runs += 1
            f.progress.append(progress)
            for step in [CLIInstallStep.downloading, .checking, .installing] { progress(step) }
            if f.hold { return await withCheckedContinuation { f.held.append($0) } }
            return f.outcomes[min(f.runs - 1, f.outcomes.count - 1)]
        }, cleanCheck: { f.cleanLooks += 1; return f.clean }, freeBytes: { f.free }, installRetry: retry, installAdvance: 0.05,
           startTools: { release in
            f.toolsReleases.append(release)
            if f.toolsHoldStart { f.toolsStartGate.wait() }
            let answer = f.toolsAnswers[min(f.toolsReleases.count - 1, f.toolsAnswers.count - 1)]
            guard answer == .started else { return (answer, nil) }
            let child = FakeChild(reply: f.toolsReply, hold: f.toolsHold)
            f.children.append(child)
            if f.toolsHoldAfterMade { f.toolsStartGate.wait() }
            return (answer, child)
        }, toolsRetry: 0.05, bundleCheck: { path in f.bundleChecks.append(path); return f.bundleOK }))
    }

    /// The current warning accepted and saved, as a consent earlier did.
    func acceptWarning(_ m: AppModel) {
        m.onboarding.warningAccepted = Onboarding.warningVersion
        XCTAssertTrue(JSONFile.write(m.onboarding, to: m.onboardingFile))
    }

    func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        var tries = 0
        while !condition(), tries < 3000 {
            tries += 1
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Welcome accepted, then the look for Briglia.
    func toConsent(_ m: AppModel) async {
        m.setup = .welcome(accepted: true)
        m.setup(.next)
        await waitUntil { if case .fullAccess(let found, _) = m.setup { return found != .looking }; return true }
    }

    // MARK: the consent on a clean Mac

    func testFirstRunRefuses079AndAccepts080() async {
        for version in ["0.2.79", "0.2.80"] {
            let candidate = foundCLI("/x/briglia", version: version)
            let m = AppModel(outside: AppOutside(findBriglia: { minimum in
                XCTAssertEqual(minimum, CLIRelease.minimumVersion)
                var result = candidate
                result.tooOld = !Finder.isAtLeast(version, minimum)
                return [result]
            }))
            await toConsent(m)
            let expected: SetupScreen.Found = version == "0.2.79" ? .tooOld(version: version) : .installed(version: version)
            XCTAssertEqual(m.setup, .fullAccess(found: expected, understood: false))
        }
    }

    func testACleanMacIsOfferedTheInstallAndNothingIsInstalledBeforeTheConsent() async {
        let f = Fake()
        let m = model(f)
        await toConsent(m)
        guard case .fullAccess(.install(let tools, let free, nil), false) = m.setup else { return XCTFail("not the install consent: \(m.setup)") }
        XCTAssertEqual(tools, CLIRelease.setupToolsBytes)
        XCTAssertEqual(free, 120_000_000_000)
        m.setup(.install)
        XCTAssertEqual(f.runs, 0, "nothing before the box is ticked")
        XCTAssertEqual(m.onboarding.warningAccepted, 0)
        m.setup(.understood(true))
        m.setup(.install)
        await waitUntil { f.runs == 1 }
        XCTAssertEqual(f.runs, 1)
        XCTAssertEqual(m.onboarding.warningAccepted, Onboarding.warningVersion, "the warning recorded at the consent")
    }

    func testTooLittleFreeSpaceKeepsTheInstallClosed() async {
        let f = Fake()
        f.free = 1_300_000_000
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        guard case .fullAccess(let found, true) = m.setup else { return XCTFail("left the consent") }
        XCTAssertFalse(found.canContinue)
        XCTAssertEqual(f.runs, 0)
    }

    func testTracesOfBrigliaSendTheMacToTheFriendlyScreen() async {
        let f = Fake()
        f.clean = .traces(["/Users/me/.local/share/briglia"])
        let m = model(f)
        await toConsent(m)
        guard case .reinstall(let r) = m.setup else { return XCTFail("installed over traces: \(m.setup)") }
        XCTAssertEqual(r.reason, .broken)
        XCTAssertEqual(r.details, ["/Users/me/.local/share/briglia"])
        let g = Fake()
        g.clean = .notKnown("the process list could not be read")
        let n = model(g)
        await toConsent(n)
        guard case .reinstall(let s) = n.setup else { return XCTFail("installed without knowing") }
        XCTAssertEqual(s.details, ["the process list could not be read"])
        XCTAssertEqual(f.runs + g.runs, 0)
    }

    // MARK: the Installing screen

    func testTheStepsShowAndTheNextScreenFollowsOnceInstalled() async {
        let f = Fake()
        f.hold = true
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        await waitUntil { if case .installing(let i) = m.setup { return i.step == .installing }; return false }
        guard case .installing(let during) = m.setup else { return XCTFail() }
        XCTAssertEqual(during.done, [.downloading, .checking])
        XCTAssertTrue(during.running)
        f.held.removeFirst().resume(returning: .installed(version: "0.2.80", sequence: 136))
        await waitUntil { if case .installing(let i) = m.setup { return i.installed }; return false }
        await waitUntil { !f.toolsReleases.isEmpty }
        XCTAssertEqual(f.toolsReleases, [PlacedRelease(version: "0.2.80", sequence: 136)], "the tools asked for at once, of the release just placed")
        await waitUntil { if case .permissions = m.setup { return true }; return false }
        guard case .permissions = m.setup else { return XCTFail("did not move on") }
        XCTAssertTrue(f.requests.contains(.findBriglia), "the starter adopts the new install")
        XCTAssertEqual(m.toolsSetup, "ready")
    }

    func testAWriterHoldingTheLockIsWaitedForAndTriedAgainByItself() async {
        let f = Fake()
        f.outcomes = [.writerBusy, .installed(version: "0.2.80", sequence: 136)]
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        await waitUntil { if case .installing(let i) = m.setup { return i.problem == "writer_busy" }; return false }
        await waitUntil { f.runs == 2 }
        XCTAssertEqual(f.runs, 2, "tried again by itself")
        await waitUntil { if case .permissions = m.setup { return true }; return false }
    }

    func testOfflineIsTriedAgainByItselfAndARefusalWaitsForTheUser() async {
        let f = Fake()
        f.outcomes = [.failed("manifest_fetch"), .failed("sha256")]
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        await waitUntil { f.runs == 2 }
        await waitUntil { if case .installing(let i) = m.setup { return i.problem == "refused" }; return false }
        guard case .installing(let i) = m.setup else { return XCTFail() }
        XCTAssertEqual(i.details, ["sha256"], "the reason, for the details")
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(f.runs, 2, "a refusal is not tried again by itself")
        f.outcomes = [.installed(version: "0.2.80", sequence: 136)]
        f.runs = 0
        m.setup(.tryAgain)
        await waitUntil { f.runs == 1 }
        XCTAssertEqual(f.runs, 1)
    }

    func testTooLittleSpaceDuringTheInstallIsSaidWithWhatToFree() async {
        let f = Fake()
        f.outcomes = [.failed("download")]
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        f.free = 900_000_000
        await waitUntil { if case .installing(let i) = m.setup { return i.problem != nil }; return false }
        guard case .installing(let i) = m.setup else { return XCTFail() }
        XCTAssertEqual(i.problem, "disk_full")
        XCTAssertEqual(i.freeBytes, 900_000_000)
    }

    func testWhatIsNotOursToInstallOverGoesToTheFriendlyScreen() async {
        for (outcome, reason) in [(CLIInstallOutcome.notClean(["a running briglia"]), SetupScreen.Reinstall.Reason.broken),
                                  (.notKnown("journal"), .broken), (.interference(["the staging folder changed"]), .interference)] {
            let f = Fake()
            f.outcomes = [outcome]
            let m = model(f)
            await toConsent(m)
            m.setup(.understood(true))
            m.setup(.install)
            await waitUntil { if case .reinstall = m.setup { return true }; return false }
            guard case .reinstall(let r) = m.setup else { return XCTFail("\(outcome)") }
            XCTAssertEqual(r.reason, reason)
        }
    }

    func testALateStepOfAnEarlierRunChangesNothing() async {
        let f = Fake()
        f.outcomes = [.failed("sha256")]
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        await waitUntil { if case .installing(let i) = m.setup { return i.problem == "refused" }; return false }
        f.hold = true
        m.setup(.tryAgain)
        await waitUntil { f.runs == 2 }
        await waitUntil { if case .installing(let i) = m.setup { return i.step == .installing }; return false }
        // The first run's progress, late: nothing changes on the second.
        f.progress[0](.downloading)
        try? await Task.sleep(nanoseconds: 100_000_000)
        guard case .installing(let i) = m.setup else { return XCTFail() }
        XCTAssertEqual(i.step, .installing)
        f.held.removeFirst().resume(returning: .failed("sha256"))
    }

    // MARK: the resume rule

    func testAnInterruptedInstallOfOursIsRepairedNeverOfferedAgain() async throws {
        let f = Fake()
        let m = model(f)
        acceptWarning(m)                                    // its Repair needs the current warning, saved (B2b round 1)
        var journal = InstallJournal(txn: "abc123def456", started: Date())
        journal.phase = .accepted
        XCTAssertTrue(InstallJournalFile.write(journal, m.installPaths))
        await toConsent(m)
        guard case .installing(let i) = m.setup else { return XCTFail("not carried on: \(m.setup)") }
        XCTAssertEqual(i.problem, "interrupted")
        XCTAssertEqual(f.finds, 0, "no other install looked for meanwhile")
        m.setup(.repair)
        await waitUntil { f.runs == 1 }
        XCTAssertEqual(f.runs, 1, "the install carries on (or undoes) its own run")
    }

    func testAnAbandonedInstallGoesToTheFriendlyScreenWithEvidence() async {
        let f = Fake()
        let m = model(f)
        var journal = InstallJournal(txn: "abc123def456", started: Date())
        journal.abandoned = Date()
        XCTAssertTrue(InstallJournalFile.write(journal, m.installPaths))
        await toConsent(m)
        guard case .reinstall(let r) = m.setup else { return XCTFail("\(m.setup)") }
        XCTAssertEqual(r.reason, .interference)
        XCTAssertEqual(f.runs, 0)
    }

    func testTheProblemRowsComeFromTheInstallsCodes() {
        XCTAssertEqual(CLIInstallProblem.of("manifest_fetch", freeBytes: nil), "offline")
        XCTAssertEqual(CLIInstallProblem.of("download", freeBytes: 50_000_000_000), "offline")
        XCTAssertEqual(CLIInstallProblem.of("download", freeBytes: 500_000_000), "disk_full")
        for code in ["manifest_invalid", "no_platform", "too_old", "rollback", "sha256", "list", "entries", "superseded", "bundle_check", "version"] {
            XCTAssertEqual(CLIInstallProblem.of(code, freeBytes: nil), "refused", code)
        }
        XCTAssertEqual(CLIInstallProblem.of("journal", freeBytes: nil), "failed")
        XCTAssertEqual(SetupView.size(571_441_770, .en), "0.6 GB")
        XCTAssertEqual(SetupView.size(571_441_770, .it), "0,6 GB")
        XCTAssertEqual(SetupView.size(2_000_000_000, .en), "2 GB")
    }
}
