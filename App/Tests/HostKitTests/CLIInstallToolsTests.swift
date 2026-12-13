import Darwin
import XCTest
@testable import HostKit

/// B2b round 1, finding 2 and note 4: the tools are started only on the CLI the app's own install completed, checked
/// against its journal under the placement lock, with the lock held while the child is made; and the journal keeps what
/// the app still owes of them. Same scratch home, test releases and fake CLI as `CLIInstallTests`.
extension CLIInstallTests {
    func installed() async throws -> (Served, CLIInstaller) {
        let r = try release()
        let s = try served(r)
        let engine = installer(s)
        let got = await engine.run()
        XCTAssertEqual(got, .installed(version: "0.2.80", sequence: 140))
        return (s, engine)
    }

    var release140: PlacedRelease { PlacedRelease(version: "0.2.80", sequence: 140) }

    /// What the official installer does to put another release in place: under the lock, a new file renamed over.
    func placeOver(_ name: String, contents: String) throws {
        let lock = try XCTUnwrap(try InstallPlacementLock.acquire(in: bin, timeout: 1))
        defer { lock.release() }
        let temp = bin.appendingPathComponent(".\(name).new")
        try Data(contents.utf8).write(to: temp)
        XCTAssertEqual(chmod(temp.path, 0o755), 0)
        XCTAssertEqual(rename(temp.path, bin.appendingPathComponent(name).path), 0)
    }

    func testTheToolsStartOnTheInstallJustCompletedWithTheLockHeld() async throws {
        let (_, installer) = try await installed()
        var paths: [String] = []
        var lockFreeDuringStart: Bool?
        let got = installer.startPlaced(release140) { path in
            paths.append(path)
            let other = try? InstallPlacementLock.acquire(in: self.bin, timeout: 0)
            lockFreeDuringStart = other != nil
            other?.release()
            return true
        }
        XCTAssertEqual(got, .started)
        XCTAssertEqual(paths, [bin.appendingPathComponent("briglia").path])
        XCTAssertEqual(lockFreeDuringStart, false, "the child is made under the placement lock")
        let after = try XCTUnwrap(try InstallPlacementLock.acquire(in: bin, timeout: 0), "released once it is made")
        after.release()
    }

    func testAReleasePlacedOverOursAfterItCompletedGetsNoTools() async throws {
        let (_, installer) = try await installed()
        try placeOver("briglia", contents: "#!/bin/sh\necho 0.2.81\n")
        var started = 0
        let got = installer.startPlaced(release140) { _ in started += 1; return true }
        guard case .changed = got else { return XCTFail("\(got)") }
        XCTAssertEqual(started, 0, "the other release receives no tools request")
    }

    func testAChangedFileInTheBundleGetsNoTools() async throws {
        let (_, installer) = try await installed()
        let skill = bin.appendingPathComponent(CLIPaths.bundleName + "/BundledSkills/skill.md")
        try Data("another skill".utf8).write(to: skill)
        var started = 0
        let got = installer.startPlaced(release140) { _ in started += 1; return true }
        guard case .changed = got else { return XCTFail("\(got)") }
        XCTAssertEqual(started, 0)
    }

    func testAWriterHoldingTheLockAtTheHandoffStartsNothingUntilItIsDone() async throws {
        let (_, installer) = try await installed()
        let lock = try XCTUnwrap(try InstallPlacementLock.acquire(in: bin, timeout: 1))
        var started = 0
        XCTAssertEqual(installer.startPlaced(release140) { _ in started += 1; return true }, .busy)
        XCTAssertEqual(started, 0)
        lock.release()
        XCTAssertEqual(installer.startPlaced(release140) { _ in started += 1; return true }, .started)
        XCTAssertEqual(started, 1)
    }

    func testToolsAreAskedOfTheCompletedReleaseOnly() async throws {
        let (_, installer) = try await installed()
        var started = 0
        for other in [PlacedRelease(version: "0.2.81", sequence: 141), PlacedRelease(version: "0.2.80", sequence: 139)] {
            let got = installer.startPlaced(other) { _ in started += 1; return true }
            guard case .changed = got else { return XCTFail("\(other): \(got)") }
        }
        // An install given up after interference, and no journal at all.
        var journal = try XCTUnwrap(self.journal())
        journal.abandoned = Date()
        XCTAssertTrue(InstallJournalFile.write(journal, paths))
        let abandoned = installer.startPlaced(release140) { _ in started += 1; return true }
        guard case .changed = abandoned else { return XCTFail("\(abandoned)") }
        XCTAssertEqual(unlink(InstallJournalFile.url(paths).path), 0)
        let none = installer.startPlaced(release140) { _ in started += 1; return true }
        guard case .changed = none else { return XCTFail("\(none)") }
        XCTAssertEqual(started, 0)
    }

    func testAChildThatCannotBeMadeIsNotStarted() async throws {
        let (_, installer) = try await installed()
        XCTAssertEqual(installer.startPlaced(release140) { _ in false }, .notKnown("the operation could not be started"))
    }

    func testACompletedReleaseBelowTheMinimumCannotRecoverOrStartTools() async throws {
        let old = try release(version: "0.2.79", sequence: 135)
        let current = installer(try served(old))
        var previous = current.world
        previous.minimumVersion = old.version
        let outcome = await CLIInstaller(world: previous).run()
        XCTAssertEqual(outcome, .installed(version: old.version, sequence: old.sequence))
        try assertInstalled(old)
        let saved = try XCTUnwrap(journal())
        XCTAssertNil(saved.tools)

        let recorded = PlacedRelease(version: old.version, sequence: old.sequence)
        XCTAssertEqual(CLIInstaller.toolsOwed(paths, home: home), .absent)
        let start = current.startPlaced(recorded) { _ in
            XCTFail("even a direct request must not start the old CLI")
            return true
        }
        guard case .changed = start else { return XCTFail("\(start)") }
        XCTAssertFalse(CLIInstaller.noteTools(.marked, of: recorded, paths, home: home))
        XCTAssertFalse(current.noteChangedAfterCompletion(recorded))
        guard case .notClean = await current.run() else { return XCTFail("the old install must remain in place for reinstall") }
        XCTAssertEqual(journal(), saved)
    }

    func testTheJournalKeepsTheToolsOwedUntilAMarkIsConfirmed() async throws {
        _ = try await installed()
        XCTAssertEqual(CLIInstaller.toolsOwed(paths), .value(release140))
        XCTAssertFalse(CLIInstaller.noteTools(.marked, of: PlacedRelease(version: "0.2.81", sequence: 141), paths), "only for that release")
        XCTAssertEqual(CLIInstaller.toolsOwed(paths), .value(release140))
        XCTAssertTrue(CLIInstaller.noteTools(.marked, of: release140, paths))
        XCTAssertEqual(CLIInstaller.toolsOwed(paths), .absent)
        XCTAssertEqual(journal()?.tools, .marked)
        XCTAssertEqual(journal()?.phase, .complete, "nothing else of the journal changes")
    }

    func testAChangeAfterCompletionIsRecordedAsInterference() async throws {
        let (_, installer) = try await installed()
        XCTAssertFalse(CLIInstaller.needsEvidence(paths))
        XCTAssertTrue(installer.noteChangedAfterCompletion(release140))
        XCTAssertTrue(CLIInstaller.needsEvidence(paths), "[Check again] needs the evidence of one release")
        XCTAssertEqual(CLIInstaller.toolsOwed(paths), .absent)
        XCTAssertEqual(InstallJournalFile.state(paths), .abandoned)
    }

    func testWithoutAPlacementLockTheToolsAreNotStarted() async throws {
        let (_, engine) = try await installed()
        var world = engine.world
        world.lockAcquire = { _, _ in throw InstallPlacementLock.Failure(message: "no flock here", lockingUnsupported: true) }
        let unlocked = CLIInstaller(world: world)
        var started = 0
        let got = unlocked.startPlaced(release140) { _ in started += 1; return true }
        guard case .notKnown = got else { return XCTFail("\(got)") }
        XCTAssertEqual(started, 0, "no exclusion, no child: the tools stay owed")
        XCTAssertEqual(CLIInstaller.toolsOwed(paths), .value(release140))
    }

    func testAJournalOfAnotherSchemaStartsNoTools() async throws {
        let (_, engine) = try await installed()
        var journal = try XCTUnwrap(self.journal())
        journal.schema = InstallJournal.currentSchema - 1
        XCTAssertTrue(InstallJournalFile.write(journal, paths))
        var started = 0
        let got = engine.startPlaced(release140) { _ in started += 1; return true }
        guard case .changed = got else { return XCTFail("\(got)") }
        XCTAssertEqual(started, 0)
        XCTAssertEqual(CLIInstaller.toolsOwed(paths), .absent, "its tools are not owed through it either")
    }

    func testABundleCheckTellsABrokenInstall() throws {
        let folder = scratch.appendingPathComponent("broken")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let program = folder.appendingPathComponent("briglia")
        for (status, expected) in [(0, true), (1, false)] {
            try Data("#!/bin/sh\n[ \"$1\" = bundle-check ] && exit \(status)\nexit 2\n".utf8).write(to: program)
            XCTAssertEqual(chmod(program.path, 0o755), 0)
            XCTAssertEqual(Finder.bundleCheck(program.path, environment: ["PATH": "/usr/bin:/bin"]), expected)
        }
        XCTAssertNil(Finder.bundleCheck(folder.appendingPathComponent("missing").path, environment: [:]), "no answer")
    }
}
