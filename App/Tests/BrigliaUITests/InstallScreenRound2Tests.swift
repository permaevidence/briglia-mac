import XCTest
import HostKit
@testable import BrigliaUI

/// B2b's review, round 2: one test (or more) per finding and note, against the same stand-ins as `InstallScreenTests`.
extension InstallScreenTests {
    // MARK: Finding 1: tools still owed wait for the current warning accepted and saved

    func testOwedToolsWaitForTheCurrentWarningSaved() async {
        // Missing, older, and accepted in memory only.
        for (memory, file) in [(0, nil), (Onboarding.warningVersion - 1, Onboarding.warningVersion - 1), (Onboarding.warningVersion, nil)] as [(Int, Int?)] {
            let f = Fake()
            let m = model(f)
            if let file {
                var stored = m.onboarding
                stored.warningAccepted = file
                XCTAssertTrue(JSONFile.write(stored, to: m.onboardingFile))
            }
            m.onboarding.warningAccepted = memory
            completeJournal(m)
            m.startWatching()
            m.poll()
            try? await Task.sleep(nanoseconds: 150_000_000)
            m.poll()
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(f.toolsReleases.isEmpty, "no tools before the warning is saved (memory \(memory), file \(String(describing: file)))")
            XCTAssertTrue(f.children.isEmpty)
            XCTAssertEqual(journalTools(m), .some(nil), "still owed")
            // Saved later in the same launch: asked for then, once (round 3, note: the deferral is not used up).
            acceptWarning(m)
            m.poll()
            await waitUntil { f.toolsReleases.count == 1 }
            XCTAssertEqual(f.toolsReleases.count, 1)
            m.poll()
            try? await Task.sleep(nanoseconds: 80_000_000)
            XCTAssertEqual(f.toolsReleases.count, 1)
        }
    }

    func testAnAcceptanceWriteThatFailsLeavesTheToolsOwed() async throws {
        let folder = AppModel.realTemporaryDirectory().appendingPathComponent("briglia-onboarding-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { chmod(folder.path, 0o700); try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("onboarding.json")
        var stored = Onboarding()
        stored.termsAccepted = Onboarding.termsVersion
        XCTAssertTrue(JSONFile.write(stored, to: file))
        let f = Fake()
        f.candidates = [foundCLI("/Users/me/.local/bin/briglia", version: "0.2.80")]
        let m = AppModel(outside: AppOutside(send: { _, reply in reply(HostReply(code: "ok")) }, onboardingFile: file,
                                             findBriglia: { _ in f.candidates }, installAdvance: 0.05,
                                             startTools: { release in f.toolsReleases.append(release); return (.notKnown("tests"), nil) },
                                             toolsRetry: 0.05, bundleCheck: { _ in true }))
        completeJournal(m)
        m.startWatching()
        await waitUntil { if case .fullAccess(.installed, _) = m.setup { return true }; return false }
        // The adopted install's Continue, with the folder unable to take the answer.
        XCTAssertEqual(chmod(folder.path, 0o500), 0)
        m.setup(.understood(true))
        m.setup(.next)
        await waitUntil { if case .fullAccess(.installed(_, "could_not_save"), true) = m.setup { return true }; return false }
        guard case .fullAccess(.installed(_, "could_not_save"), true) = m.setup else { return XCTFail("adopted on an answer not saved: \(m.setup)") }
        // Still unable to take it while the app goes on (a later save would make the answer saved, and the tools due).
        for _ in 0..<3 { m.poll(); try? await Task.sleep(nanoseconds: 60_000_000) }
        XCTAssertFalse(m.warningSaved)
        XCTAssertTrue(f.toolsReleases.isEmpty, "an answer that was not saved starts no tools")
        XCTAssertEqual(journalTools(m), .some(nil))
        XCTAssertEqual(chmod(folder.path, 0o700), 0)
    }

    func testDeferredToolsStartOnceTheWarningIsSaved() async {
        let f = Fake()
        let m = model(f)
        completeJournal(m)
        m.startWatching()
        m.poll()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(f.toolsReleases.isEmpty)
        acceptWarning(m)
        m.poll()
        await waitUntil { m.toolsSetup == "ready" }
        XCTAssertEqual(f.toolsReleases, [PlacedRelease(version: "0.2.80", sequence: 136)], "exactly one, of that release")
        m.poll()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(f.toolsReleases.count, 1)
        await waitUntil { self.journalTools(m) == .some(.marked) }
        XCTAssertEqual(journalTools(m), .some(.marked))
    }

    // MARK: Note: a mark the CLI could not write is said, with [Try again]

    func testAMarkTheCLICouldNotWriteIsShownWithTryAgain() async {
        let banner = WindowModel.face(WindowInput(snapshot: Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true),
                                                  fullAccess: true, toolsNotMarked: true), lang: .en).banner
        XCTAssertEqual(banner?.action, .setUpToolsAgain)
        XCTAssertEqual(banner?.button, "Try again")
        let f = Fake()
        f.toolsReply = ["ok": false, "error": ["code": "setup_marker_failed", "message": "could not record"] as [String: Any]]
        let m = model(f)
        acceptWarning(m)
        completeJournal(m)
        m.startWatching()
        await waitUntil { m.toolsSetup == "marker_failed" }
        f.toolsReply = ["schema": 1, "ok": true, "marked": true, "packs": [] as [Any]]
        m.perform(.setUpToolsAgain)
        await waitUntil { m.toolsSetup == "ready" }
        XCTAssertEqual(f.toolsReleases.count, 2, "asked again, of that release")
        await waitUntil { self.journalTools(m) == .some(.marked) }
        XCTAssertEqual(journalTools(m), .some(.marked))
    }

    func testTryAgainNeedsTheWarningSavedToo() async {
        let f = Fake()
        f.toolsReply = ["ok": false, "error": ["code": "setup_marker_failed", "message": "could not record"] as [String: Any]]
        let m = model(f)
        acceptWarning(m)
        completeJournal(m)
        m.startWatching()
        await waitUntil { m.toolsSetup == "marker_failed" }
        // The acceptance is gone from its file meanwhile (a restore): [Try again] starts nothing.
        var stored = m.onboarding
        stored.warningAccepted = 0
        XCTAssertTrue(JSONFile.write(stored, to: m.onboardingFile))
        m.perform(.setUpToolsAgain)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(f.toolsReleases.count, 1)
    }

    // MARK: Note: a quit while the child is being made ends it

    func testAQuitDuringTheToolsHandoffEndsTheChild() async {
        let f = Fake()
        f.toolsHoldStart = true
        f.toolsHold = true
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        await waitUntil { !f.toolsReleases.isEmpty }
        // The start is between its checks and the child: the app quits now, before the window has the child.
        m.prepareToQuit()
        f.toolsStartGate.signal()
        await waitUntil { f.children.first?.ended == true }
        XCTAssertEqual(f.children.count, 1)
        XCTAssertEqual(f.children.first?.ended, true, "the child made after the quit is ended")
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(f.toolsReleases.count, 1, "nothing more is started")
        XCTAssertNotEqual(m.toolsSetup, "running")
    }
}
