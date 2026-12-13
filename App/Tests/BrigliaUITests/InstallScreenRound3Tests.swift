import XCTest
import HostKit
@testable import BrigliaUI

/// B2b's review, round 3: one test (or more) per finding and note, against the same stand-ins as `InstallScreenTests`.
extension InstallScreenTests {
    final class SaveBox: @unchecked Sendable { var fails = true }

    /// A model whose terms were accepted earlier, with its own small file (and how it is written).
    func adoptingModel(_ f: Fake, file: URL, write: ((Onboarding, URL) -> Bool)? = nil) -> AppModel {
        AppModel(outside: AppOutside(send: { request, reply in
            f.requests.append(request)
            reply(HostReply(code: "ok"))
        }, onboardingFile: file, findBriglia: { _ in f.candidates }, installAdvance: 0.05,
           startTools: { release in
            f.toolsReleases.append(release)
            let child = FakeChild(reply: f.toolsReply, hold: false)
            f.children.append(child)
            return (.started, child)
        }, toolsRetry: 0.05, writeOnboarding: write, bundleCheck: { path in f.bundleChecks.append(path); return f.bundleOK }))
    }

    func onboardingFile(setupCompleted: Bool = false) throws -> URL {
        let folder = AppModel.realTemporaryDirectory().appendingPathComponent("briglia-onboarding-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("onboarding.json")
        var stored = Onboarding()
        stored.termsAccepted = Onboarding.termsVersion
        stored.setupCompleted = setupCompleted
        XCTAssertTrue(JSONFile.write(stored, to: file))
        return file
    }

    // MARK: Finding: an acceptance written but not flushed is not taken as saved

    func testAnAcceptanceThatFailsAtTheFolderFlushStartsNoTools() async throws {
        let file = try onboardingFile()
        let box = SaveBox()
        let f = Fake()
        f.candidates = [foundCLI("/Users/me/.local/bin/briglia", version: "0.2.80")]
        // The new file is renamed into place (readable), then the folder's flush fails.
        let m = adoptingModel(f, file: file) { onboarding, url in JSONFile.write(onboarding, to: url) && !box.fails }
        completeJournal(m)
        m.startWatching()
        await waitUntil { if case .fullAccess(.installed, _) = m.setup { return true }; return false }
        m.setup(.understood(true))
        m.setup(.next)
        await waitUntil { if case .fullAccess(.installed(_, "could_not_save"), true) = m.setup { return true }; return false }
        guard case .fullAccess(.installed(_, "could_not_save"), true) = m.setup else { return XCTFail("\(m.setup)") }
        XCTAssertEqual(JSONFile.read(Onboarding.self, at: file).value?.warningAccepted, Onboarding.warningVersion, "the file is readable")
        XCTAssertFalse(m.warningSaved)
        for _ in 0..<3 { m.poll(); try? await Task.sleep(nanoseconds: 60_000_000) }
        XCTAssertTrue(f.toolsReleases.isEmpty, "a save that failed starts no tools")
        XCTAssertEqual(journalTools(m), .some(nil))
        XCTAssertFalse(f.requests.contains(.findBriglia), "nothing adopted")
        // Saved this time: exactly one bound start.
        box.fails = false
        m.setup(.next)
        await waitUntil { if case .permissions = m.setup { return true }; return false }
        m.poll()
        await waitUntil { f.toolsReleases.count == 1 }
        XCTAssertEqual(f.toolsReleases, [PlacedRelease(version: "0.2.80", sequence: 136)])
        m.poll()
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(f.toolsReleases.count, 1)
    }

    // MARK: Round 4: an acceptance read from disk is made lasting before it releases anything

    func testARelaunchAfterAFailedFlushStartsNoToolsUntilASaveLasts() async throws {
        let file = try onboardingFile()
        let box = SaveBox()
        let f = Fake()
        f.candidates = [foundCLI("/Users/me/.local/bin/briglia", version: "0.2.80")]
        let write: (Onboarding, URL) -> Bool = { onboarding, url in JSONFile.write(onboarding, to: url) && !box.fails }
        let m = adoptingModel(f, file: file, write: write)
        completeJournal(m)
        m.startWatching()
        await waitUntil { if case .fullAccess(.installed, _) = m.setup { return true }; return false }
        m.setup(.understood(true))
        m.setup(.next)
        await waitUntil { if case .fullAccess(.installed(_, "could_not_save"), true) = m.setup { return true }; return false }
        // Quit and opened again: the acceptance is read from the file the failed save left readable.
        let g = Fake()
        g.candidates = f.candidates
        let n = adoptingModel(g, file: file, write: write)
        XCTAssertEqual(n.onboarding.warningAccepted, Onboarding.warningVersion, "read from the file")
        completeJournal(n)
        n.startWatching()
        for _ in 0..<3 { n.poll(); try? await Task.sleep(nanoseconds: 60_000_000) }
        XCTAssertTrue(g.toolsReleases.isEmpty, "an acceptance whose save never lasted releases no tools")
        XCTAssertEqual(journalTools(n), .some(nil))
        // The folder takes the save now: exactly one bound start.
        box.fails = false
        n.poll()
        await waitUntil { g.toolsReleases.count == 1 }
        XCTAssertEqual(g.toolsReleases, [PlacedRelease(version: "0.2.80", sequence: 136)])
        n.poll()
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(g.toolsReleases.count, 1)
    }

    // MARK: Notes

    func testAQuitWhileTheChildIsBeingHandedOverWaitsForIt() async {
        let f = Fake()
        f.toolsHoldAfterMade = true
        let m = model(f)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        await waitUntil { !f.children.isEmpty }
        // The child is made and not handed over yet: the quit waits for it, then ends it, before it returns.
        let gate = f.toolsStartGate
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { gate.signal() }
        m.prepareToQuit()
        XCTAssertEqual(f.children.first?.ended, true, "ended before the quit went on")
    }

    func testARenewedConsentStaysUntilTheBundleCheckPasses() async throws {
        let file = try onboardingFile(setupCompleted: true)
        let f = Fake()
        f.candidates = [foundCLI("/Users/me/.local/bin/briglia", version: "0.2.80")]
        f.bundleOK = false
        let m = adoptingModel(f, file: file)
        XCTAssertTrue(m.needsSetup, "an older warning is asked again")
        m.startWatching()
        await waitUntil { if case .fullAccess(.installed, _) = m.setup { return true }; return false }
        m.setup(.understood(true))
        m.setup(.next)
        XCTAssertTrue(m.needsSetup, "the setup window stays while the bundle-check runs")
        await waitUntil { if case .reinstall = m.setup { return true }; return false }
        guard case .reinstall(let r) = m.setup else { return XCTFail("\(m.setup)") }
        XCTAssertEqual(r.reason, .broken)
        XCTAssertTrue(m.needsSetup, "the friendly screen is shown, not hidden behind the main window")
    }
}
