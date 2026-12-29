import XCTest
import HostKit
@testable import BrigliaUI

/// B2b's review, round 1: one test (or more) per finding and note, against the same stand-ins as `InstallScreenTests`.
extension InstallScreenTests {
    func unfinishedJournal(_ m: AppModel) {
        var journal = InstallJournal(txn: "abc123def456", started: Date())
        journal.phase = .accepted
        XCTAssertTrue(InstallJournalFile.write(journal, m.installPaths))
    }

    func completeJournal(_ m: AppModel, version: String = "0.2.80", sequence: Int = 136, tools: ToolsDuty? = nil) {
        var journal = InstallJournal(txn: "abc123def456", started: Date())
        journal.phase = .complete
        let release: [String: Any] = ["version": version, "sequence": sequence, "url": "https://example.test/a.tar.gz",
                                      "sha256": String(repeating: "0", count: 64), "size": 1]
        journal.release = try! JSONDecoder().decode(InstallJournal.Release.self, from: JSONSerialization.data(withJSONObject: release))
        journal.tools = tools
        XCTAssertTrue(InstallJournalFile.write(journal, m.installPaths))
    }

    /// The app opened again on what `m` left in its folder.
    func laterLaunch(of m: AppModel, _ f: Fake) -> AppModel {
        let n = model(f)
        try? FileManager.default.removeItem(at: n.supportFolder)
        do { try FileManager.default.copyItem(at: m.supportFolder, to: n.supportFolder) } catch { XCTFail("\(error)") }
        n.onboarding = JSONFile.read(Onboarding.self, at: n.onboardingFile).value ?? Onboarding()
        XCTAssertEqual(n.onboarding.warningAccepted, m.onboarding.warningAccepted, "its files were read")
        return n
    }

    func foundCLI(_ path: String, version: String?, rejected: String? = nil) -> Finder.Candidate {
        var object: [String: Any] = ["path": path, "tooOld": false]
        if let version { object["version"] = version }
        if let rejected { object["rejected"] = rejected }
        return try! JSONDecoder().decode(Finder.Candidate.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func journalTools(_ m: AppModel) -> ToolsDuty?? {
        if case .value(let j) = InstallJournalFile.read(m.installPaths) { return .some(j.tools) }
        return nil
    }

    // MARK: Finding 1: Repair only with the current warning accepted and saved

    func testAnInterruptedInstallAsksForTheWarningBeforeItsRepair() async {
        for stored in [0, Onboarding.warningVersion - 1] {
            let f = Fake()
            let m = model(f)
            m.onboarding.warningAccepted = stored
            XCTAssertTrue(JSONFile.write(m.onboarding, to: m.onboardingFile))
            unfinishedJournal(m)
            await toConsent(m)
            guard case .fullAccess(.resume(nil), false) = m.setup else { return XCTFail("Repair offered without the warning (\(stored)): \(m.setup)") }
            m.setup(.repair)
            m.setup(.install)
            XCTAssertEqual(f.runs, 0, "nothing before the box is ticked")
            m.setup(.understood(true))
            m.setup(.install)
            guard case .installing(let i) = m.setup else { return XCTFail("\(m.setup)") }
            XCTAssertEqual(i.problem, "interrupted")
            XCTAssertEqual(f.runs, 0, "Repair is the user's to press")
            XCTAssertTrue(m.warningSaved)
            m.setup(.repair)
            await waitUntil { f.runs == 1 }
            XCTAssertEqual(f.runs, 1)
        }
    }

    func testTheInstallsOwnEntryRefusesWithoutTheWarningSaved() async {
        let f = Fake()
        let m = model(f)
        unfinishedJournal(m)
        m.onboarding.warningAccepted = Onboarding.warningVersion           // in memory only, never saved
        XCTAssertFalse(m.warningSaved)
        // An Installing screen reached anyhow: its Repair goes back to the consent, and nothing runs.
        m.setup = .installing(.init(problem: "interrupted"))
        m.setup(.repair)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(f.runs, 0)
        await waitUntil { if case .fullAccess(.resume, _) = m.setup { return true }; return false }
        guard case .fullAccess(.resume, _) = m.setup else { return XCTFail("\(m.setup)") }
    }

    func testAnAcceptanceThatCannotBeSavedInstallsNothing() async throws {
        let folder = AppModel.realTemporaryDirectory().appendingPathComponent("briglia-onboarding-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { chmod(folder.path, 0o700); try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("onboarding.json")
        var stored = Onboarding()
        stored.termsAccepted = Onboarding.termsVersion
        XCTAssertTrue(JSONFile.write(stored, to: file))
        for resume in [false, true] {
            let f = Fake()
            let m = AppModel(outside: AppOutside(send: { _, reply in reply(HostReply(code: "ok")) }, onboardingFile: file,
                                                 findBriglia: { _ in f.candidates }, installCLI: { _ in f.runs += 1; return .installed(version: "0.2.80", sequence: 136) },
                                                 cleanCheck: { f.clean }, freeBytes: { f.free }, installAdvance: 0.05))
            if resume { unfinishedJournal(m) }
            XCTAssertEqual(m.setup, .fullAccess(found: .looking, understood: false), "the terms were accepted earlier")
            m.startWatching()
            await waitUntil { if case .fullAccess(let found, _) = m.setup { return found != .looking }; return false }
            XCTAssertEqual(chmod(folder.path, 0o500), 0)                   // the folder cannot take the answer
            m.setup(.understood(true))
            m.setup(.install)
            XCTAssertEqual(chmod(folder.path, 0o700), 0)
            if resume {
                XCTAssertEqual(m.setup, .fullAccess(found: .resume(problem: "could_not_save"), understood: true))
            } else {
                guard case .fullAccess(.install(_, _, "could_not_save"), true) = m.setup else { return XCTFail("\(m.setup)") }
            }
            XCTAssertEqual(m.onboarding.warningAccepted, 0, "an answer not saved is not taken as given")
            XCTAssertFalse(m.warningSaved)
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(f.runs, 0)
            // Saved this time: the window goes on.
            m.setup(.install)
            XCTAssertTrue(m.warningSaved)
            if resume {
                guard case .installing(let i) = m.setup else { return XCTFail("\(m.setup)") }
                XCTAssertEqual(i.problem, "interrupted")
            } else {
                await waitUntil { f.runs == 1 }
                XCTAssertEqual(f.runs, 1)
            }
            stored.warningAccepted = 0
            XCTAssertTrue(JSONFile.write(stored, to: file))
            try? FileManager.default.removeItem(at: InstallJournalFile.url(m.installPaths))
        }
    }

    func testAnAcceptedRepairGoesOnToThePermissionsAndTheirUpdates() async {
        let f = Fake()
        let m = model(f)
        unfinishedJournal(m)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        m.setup(.repair)
        await waitUntil { if case .permissions = m.setup { return true }; return false }
        guard case .permissions = m.setup else { return XCTFail("\(m.setup)") }
        XCTAssertTrue(f.requests.contains(.findBriglia), "the starter adopts the repaired install")
        XCTAssertGreaterThanOrEqual(m.onboarding.warningAccepted, Onboarding.warningVersion, "the poll is not held back")
    }

    // MARK: Finding 2: the tools only of the install just completed, and only while it is in place

    func testAChangedInstallGetsNoToolsAndGoesToTheInterferenceScreen() async {
        let f = Fake()
        f.toolsAnswers = [.changed(["~/.local/bin/briglia"])]
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        await waitUntil { if case .reinstall = m.setup { return true }; return false }
        guard case .reinstall(let r) = m.setup else { return XCTFail("moved on with a changed install: \(m.setup)") }
        XCTAssertEqual(r.reason, .interference, "[Check again] needs the evidence of one release")
        XCTAssertEqual(r.details, ["~/.local/bin/briglia"])
        XCTAssertEqual(f.toolsReleases, [PlacedRelease(version: "0.2.80", sequence: 136)])
        XCTAssertTrue(f.children.isEmpty, "no tools request reached it")
        try? await Task.sleep(nanoseconds: 150_000_000)
        guard case .reinstall = m.setup else { return XCTFail("the next screen followed anyway: \(m.setup)") }
        XCTAssertFalse(f.requests.contains(.findBriglia))
    }

    func testAWriterHoldingTheLockAtTheHandoffIsWaitedFor() async {
        let f = Fake()
        f.toolsAnswers = [.busy, .busy, .started]
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        await waitUntil { f.toolsReleases.count == 3 }
        XCTAssertEqual(f.toolsReleases.count, 3, "tried again by itself")
        await waitUntil { if case .permissions = m.setup { return true }; return false }
        guard case .permissions = m.setup else { return XCTFail("\(m.setup)") }
        XCTAssertEqual(f.children.count, 1)
    }

    func testAChangeFoundAfterAWaitForTheLockStillStopsTheWindow() async {
        let f = Fake()
        f.toolsAnswers = [.busy, .busy, .busy, .changed(["~/.local/bin/briglia"])]
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        await waitUntil { f.toolsReleases.count == 4 }
        await waitUntil { if case .reinstall = m.setup { return true }; return false }
        guard case .reinstall(let r) = m.setup else { return XCTFail("the next screen came before the tools were decided: \(m.setup)") }
        XCTAssertEqual(r.reason, .interference)
        XCTAssertFalse(f.requests.contains(.findBriglia))
    }

    func testAWriterThatKeepsTheLockLeavesTheToolsOwedAndTheWindowGoesOn() async {
        let f = Fake()
        f.toolsAnswers = [.busy]
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        await waitUntil { if case .permissions = m.setup { return true }; return false }
        XCTAssertEqual(f.toolsReleases.count, AppModel.toolsTriesLimit + 1)
        XCTAssertEqual(m.toolsSetup, "not_started")
        XCTAssertTrue(f.children.isEmpty)
    }

    // MARK: Note 4: tools still owed are asked for again at the next launch

    func testACompleted079JournalDoesNotCountAsInstalledOrRecoverTools() async {
        let f = Fake()
        var old = foundCLI("/x/briglia", version: "0.2.79")
        old.tooOld = true
        f.candidates = [old]
        let m = model(f)
        acceptWarning(m)
        completeJournal(m, version: "0.2.79", sequence: 135)
        m.startWatching()
        await toConsent(m)
        XCTAssertEqual(m.setup, .fullAccess(found: .tooOld(version: "0.2.79"), understood: false))
        XCTAssertEqual(CLIInstaller.toolsOwed(m.installPaths), .absent)
        XCTAssertTrue(f.toolsReleases.isEmpty)
        XCTAssertEqual(journalTools(m), .some(nil))
    }

    func testToolsOwedAfterAnInterruptionAreAskedForAgainAtTheNextLaunch() async {
        let f = Fake()
        let m = model(f)
        acceptWarning(m)
        completeJournal(m)
        m.startWatching()
        await waitUntil { m.toolsSetup == "ready" }
        XCTAssertEqual(f.toolsReleases, [PlacedRelease(version: "0.2.80", sequence: 136)], "of that release only")
        await waitUntil { self.journalTools(m) == .some(.marked) }
        XCTAssertEqual(journalTools(m), .some(.marked), "confirmed: not owed any more")
        // A later launch asks for nothing.
        let g = Fake()
        let n = laterLaunch(of: m, g)
        n.startWatching()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(g.toolsReleases.isEmpty)
    }

    func testAMarkTheCLICouldNotWriteIsToldApartAndStaysOwed() async {
        let f = Fake()
        f.toolsReply = ["ok": false, "error": ["code": "setup_marker_failed", "message": "could not record"] as [String: Any]]
        let m = model(f)
        acceptWarning(m)
        completeJournal(m)
        m.startWatching()
        await waitUntil { m.toolsSetup == "marker_failed" }
        XCTAssertEqual(m.toolsSetup, "marker_failed")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(journalTools(m), .some(nil), "still owed")
        // A tool that failed after the mark ends the app's part.
        let g = Fake()
        g.toolsReply = ["schema": 1, "ok": false, "marked": true, "packs": [] as [Any]]
        let n = model(g)
        acceptWarning(n)
        completeJournal(n)
        n.startWatching()
        await waitUntil { self.journalTools(n) == .some(.marked) }
        XCTAssertEqual(n.toolsSetup, "failed")
    }

    /// A tool that failed is said, can be tried again, and is remembered until it is there.
    func testAToolThatFailedIsSaidAndTriedAgain() async {
        let f = Fake()
        f.toolsReply = ["schema": 1, "ok": false, "marked": true, "packs": [["id": "a", "outcome": "ready"], ["id": "b", "outcome": "failed"]]]
        let m = model(f)
        acceptWarning(m)
        completeJournal(m)
        m.startWatching()
        await waitUntil { self.journalTools(m) == .some(.marked) }
        XCTAssertEqual(m.toolsSetup, "failed")
        XCTAssertTrue(m.toolsMissing)
        // Again the same launch, still in vain.
        m.perform(.setUpToolsAgain)
        await waitUntil { f.toolsReleases.count == 2 && m.toolsSetup == "failed" }
        XCTAssertEqual(f.toolsReleases.count, 2)
        // The next launch tries again by itself, and says nothing more once they are there.
        let g = Fake()
        let n = laterLaunch(of: m, g)
        XCTAssertTrue(n.toolsMissing, "remembered")
        n.startWatching()
        await waitUntil { n.toolsSetup == "ready" }
        XCTAssertEqual(g.toolsReleases.count, 1)
        XCTAssertFalse(n.toolsMissing)
        let h = Fake()
        await waitUntil { n.onboarding.toolsFailed == nil }
        let last = laterLaunch(of: n, h)
        XCTAssertFalse(last.toolsMissing)
        last.startWatching()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(h.toolsReleases.isEmpty)
    }

    /// The running Briglia goes on with a tool: not a failure, and looked at again at the next launch.
    func testAToolStillBeingInstalledIsNoFailure() async {
        let f = Fake()
        f.toolsReply = ["schema": 1, "ok": false, "marked": true, "packs": [["id": "a", "outcome": "ready"], ["id": "b", "outcome": "installing"]]]
        let m = model(f)
        acceptWarning(m)
        completeJournal(m)
        m.startWatching()
        await waitUntil { m.toolsSetup == "installing" }
        XCTAssertEqual(m.toolsSetup, "installing")
        XCTAssertFalse(m.toolsMissing)
        XCTAssertTrue(m.toolsLoading)
        XCTAssertEqual(m.onboarding.toolsFailed, true)
    }

    func testALaterLaunchFindingTheInstallChangedHandsItsToolsOver() async {
        let f = Fake()
        f.toolsAnswers = [.changed(["the placed files changed"])]
        let m = model(f)
        acceptWarning(m)
        completeJournal(m)
        m.startWatching()
        await waitUntil { self.journalTools(m) == .some(.handedOver) }
        XCTAssertEqual(m.toolsSetup, "handed_over")
        guard case .welcome = m.setup else { return XCTFail("a later launch is not interference: \(m.setup)") }
    }

    // MARK: Note 5: a binary without a working bundle, or that does not answer, is a broken install

    /// Continue on the consent of an install that is already there, ticked.
    func continueAdopting(_ m: AppModel) async {
        m.setup(.understood(true))
        m.setup(.next)
        await waitUntil { if case .fullAccess(.looking, _) = m.setup { return false }; return true }
    }

    func testABrokenInstallIsNotPresentedAsHealthy() async {
        let f = Fake()
        f.candidates = [foundCLI("/Users/me/.local/bin/briglia", version: "0.2.80")]
        f.bundleOK = false
        let m = model(f)
        await toConsent(m)
        XCTAssertEqual(m.setup, .fullAccess(found: .installed(version: "0.2.80"), understood: false))
        XCTAssertTrue(f.bundleChecks.isEmpty, "before the consent, only --version runs (round 2, note)")
        await continueAdopting(m)
        guard case .reinstall(let r) = m.setup else { return XCTFail("a failing bundle-check presented as healthy: \(m.setup)") }
        XCTAssertEqual(r.reason, .broken)
        XCTAssertEqual(r.details, ["/Users/me/.local/bin/briglia: its bundle-check failed"])
        XCTAssertEqual(f.bundleChecks, ["/Users/me/.local/bin/briglia"])
        XCTAssertFalse(f.requests.contains(.findBriglia), "nothing adopted")
        // No answer at all from the binary.
        let g = Fake()
        g.candidates = [foundCLI("/Users/me/.local/bin/briglia", version: nil, rejected: "no_version")]
        let n = model(g)
        await toConsent(n)
        guard case .reinstall(let s) = n.setup else { return XCTFail("\(n.setup)") }
        XCTAssertEqual(s.details, ["/Users/me/.local/bin/briglia did not answer"])
        // A bundle-check that does not answer.
        let h = Fake()
        h.candidates = f.candidates
        h.bundleOK = nil
        let o = model(h)
        await toConsent(o)
        await continueAdopting(o)
        guard case .reinstall(let t) = o.setup else { return XCTFail("\(o.setup)") }
        XCTAssertEqual(t.details, ["/Users/me/.local/bin/briglia: its bundle-check did not answer"])
    }

    func testCheckAgainAdoptsOnlyAnInstallWhoseBundleCheckPasses() async {
        let f = Fake()
        f.candidates = [foundCLI("/Users/me/.local/bin/briglia", version: "0.2.80")]
        f.bundleOK = false
        let m = model(f)
        m.setup = .reinstall(.init(command: ReinstallCommand.line, reason: .broken))
        m.setup(.checkAgain)
        await waitUntil { if case .fullAccess = m.setup { return true }; return false }
        XCTAssertEqual(m.setup, .fullAccess(found: .installed(version: "0.2.80"), understood: false))
        XCTAssertTrue(f.bundleChecks.isEmpty, "the bundle-check waits for the consent")
        await continueAdopting(m)
        guard case .reinstall(let r) = m.setup else { return XCTFail("\(m.setup)") }
        XCTAssertEqual(r.details, ["/Users/me/.local/bin/briglia: its bundle-check failed"])
        f.bundleOK = true
        m.setup(.checkAgain)
        await waitUntil { if case .fullAccess = m.setup { return true }; return false }
        await continueAdopting(m)
        await waitUntil { if case .permissions = m.setup { return true }; return false }
        guard case .permissions = m.setup else { return XCTFail("\(m.setup)") }
    }

    // MARK: Note 6: the free space is measured again while the consent shows

    func testFreedSpaceOpensTheInstallAndUsedSpaceClosesIt() async {
        let f = Fake()
        f.free = 1_300_000_000
        let m = model(f)
        await toConsent(m)
        guard case .fullAccess(let found, _) = m.setup else { return XCTFail() }
        XCTAssertFalse(found.canContinue)
        f.free = 40_000_000_000
        m.poll()
        await waitUntil { if case .fullAccess(let found, _) = m.setup { return found.canContinue }; return false }
        guard case .fullAccess(.install(_, 40_000_000_000, nil), _) = m.setup else { return XCTFail("\(m.setup)") }
        f.free = 1_900_000_000
        m.poll()
        await waitUntil { if case .fullAccess(let found, _) = m.setup { return !found.canContinue }; return false }
        guard case .fullAccess(let now, _) = m.setup else { return XCTFail() }
        XCTAssertFalse(now.canContinue)
    }

    func testSizesNearTheThresholdKeepATenth() {
        XCTAssertEqual(SetupView.size(1_800_000_000, .en, down: true), "1.8 GB")
        XCTAssertEqual(SetupView.size(1_960_000_000, .en, down: true), "1.9 GB", "never shown as the 2 GB it lacks")
        XCTAssertEqual(SetupView.size(1_960_000_000, .it, down: true), "1,9 GB")
        XCTAssertEqual(SetupView.size(2_000_000_000, .en), "2 GB")
        XCTAssertEqual(SetupView.size(120_400_000_000, .en, down: true), "120 GB")
        XCTAssertEqual(SetupView.size(571_441_770, .en), "0.6 GB")
    }

    // MARK: Note 7: a build for tests never offers nor starts an install

    func testATestBuildNeverOffersNorStartsAnInstall() async {
        let f = Fake()
        let m = AppModel(outside: AppOutside(send: { _, reply in reply(HostReply(code: "ok")) }, lab: true,
                                             findBriglia: { _ in [] }, installCLI: { _ in f.runs += 1; return .failed("x") },
                                             cleanCheck: { f.cleanLooks += 1; return .clean }, freeBytes: { 120_000_000_000 }, installAdvance: 0.05))
        await toConsent(m)
        guard case .reinstall(let r) = m.setup else { return XCTFail("a test build offered the install: \(m.setup)") }
        XCTAssertEqual(r.details, ["a test build of this app does not install Briglia"])
        XCTAssertEqual(f.cleanLooks, 0, "the real home folder is never looked at")
        m.setup = .installing(.init(problem: "offline"))
        m.setup(.tryAgain)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(f.runs, 0)
    }

    // MARK: Note 8: the progress rows follow the run back to an earlier step

    func testAStepBackWithinARunClearsTheStepsAfterIt() async {
        let f = Fake()
        f.hold = true
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        await waitUntil { if case .installing(let i) = m.setup { return i.step == .installing }; return false }
        f.progress[0](.downloading)
        await waitUntil { if case .installing(let i) = m.setup { return i.step == .downloading }; return false }
        guard case .installing(let i) = m.setup else { return XCTFail() }
        XCTAssertEqual(i.done, [], "nothing shows done during the new download")
        f.progress[0](.checking)
        await waitUntil { if case .installing(let i) = m.setup { return i.step == .checking }; return false }
        guard case .installing(let j) = m.setup else { return XCTFail() }
        XCTAssertEqual(j.done, [.downloading])
        f.held.removeFirst().resume(returning: .failed("sha256"))
    }

    // MARK: Note 9: a normal quit ends the tools child

    func testANormalQuitEndsTheToolsChild() async {
        let f = Fake()
        f.toolsHold = true
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        await waitUntil { m.toolsSetup == "running" }
        let child = f.children.first
        XCTAssertNotNil(child)
        m.prepareToQuit()
        XCTAssertEqual(child?.ended, true)
        await waitUntil { m.toolsSetup == "failed" }
        XCTAssertEqual(journalTools(m), nil, "no journal here; nothing recorded as marked")
    }
}
