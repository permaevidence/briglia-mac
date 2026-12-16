import Darwin
import StarterCore
import XCTest
@testable import HostKit

/// Beta B design §8.6 and §18 N8: the swap of a staged copy with the installed app, its proofs, the swap-back and the
/// recovery by what is at the two paths. The bundles are the install tests' own, signed ad hoc.
extension UpdateInstallTests {
    /// The installed app (an older build), a staged copy of the newer one, and a swapper whose proofs the test decides.
    func swapWorld(proofA: Bool = true, proofB: Bool = true, previousStarter: String = starterID) async throws -> (UpdateSwapper, StagedUpdate, URL, Release, Release) {
        let installedRelease = try release(version: "1.0.1", bundleVersion: "100", starterID: previousStarter, zipped: false)
        let installed = scratch.appendingPathComponent("Installed/Briglia.app")
        try FileManager.default.createDirectory(at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: installedRelease.app, to: installed)
        let newRelease = try release()
        let m = manifest(newRelease)
        let world = UpdateCheckTests.World()
        world.artifacts[m.zip.url] = newRelease.zip
        let (installer, _) = try installer(world)
        let staged = try (await installer.stage(m)).get()
        let swapper = UpdateSwapper(paths: paths, policy: policy(), proofs: UpdateProofs(starter: { _ in proofA }, window: { _, _, _, _ in proofB }))
        return (swapper, staged, installed, installedRelease, newRelease)
    }

    func pair(_ r: Release) -> UpdateIdentity.Look { .pair(.init(app: r.appCDHash, starter: r.starterCDHash)) }

    /// The swap as the window runs it: holding `update.lock` (from the final check), which is released afterwards.
    func swapHolding(_ swapper: UpdateSwapper, _ staged: StagedUpdate, _ installed: URL) throws -> UpdateSwapper.Result {
        let lock = try XCTUnwrap(UpdateLockHold.take(paths, limit: 1))
        defer { lock.release() }
        return swapper.swap(staged, installed: installed, runningVersion: "1.0.1", runningSequence: 1, holding: lock)
    }

    func testVerifiedAppSwapPreservesAdoptionIDForNewStarter() async throws {
        let host = HostUpdates(paths: paths, configured: { true })
        var adoption = Adoption(executable: scratch.appendingPathComponent("briglia").path, dataRoot: scratch.path)
        adoption.adoptionID = UpdateNotice.freshID()
        XCTAssertTrue(host.adoptionFile.store(adoption))
        let (swapper, staged, installed, _, _) = try await swapWorld()
        defer { staged.staging.release() }
        guard case .verified = try swapHolding(swapper, staged, installed) else { return XCTFail() }
        let successor = HostUpdates(paths: paths, configured: { true })
        var restored = try XCTUnwrap(successor.adoptionFile.read().value)
        XCTAssertTrue(successor.prepareAdoption(&restored, needsID: true))
        XCTAssertEqual(restored, adoption)
    }

    func testASwapPutsTheNewAppInPlaceAndProvesIt() async throws {
        let (swapper, staged, installed, old, new) = try await swapWorld()
        guard case .verified = try swapHolding(swapper, staged, installed) else { return XCTFail() }
        XCTAssertEqual(UpdateIdentity.at(installed), pair(new), "the new build is installed")
        XCTAssertEqual(UpdateIdentity.at(staged.app), pair(old), "the previous one is kept where the staged copy was")
        let t = try XCTUnwrap(UpdateTransactionFile.read(paths).value)
        XCTAssertEqual(t.phase, .verified)
        XCTAssertEqual(t.previous.pair, .init(app: old.appCDHash, starter: old.starterCDHash))
        XCTAssertEqual(t.new.pair, .init(app: new.appCDHash, starter: new.starterCDHash))
        // Until proof C the previous copy is never removed: the next cleanup leaves its staging folder.
        staged.staging.release()
        XCTAssertEqual(UpdateStaging.cleanUp(paths, now: Date().addingTimeInterval(3600)), 1)
        XCTAssertEqual(UpdateIdentity.at(staged.app), pair(old))
    }

    func testAFailedProofSwapsBack() async throws {
        for (a, b, reason) in [(false, true, "proof_a"), (true, false, "proof_b")] {
            let (swapper, staged, installed, old, _) = try await swapWorld(proofA: a, proofB: b)
            XCTAssertEqual(try swapHolding(swapper, staged, installed), .rolledBack(reason))
            XCTAssertEqual(UpdateIdentity.at(installed), pair(old), "the previous build is back: \(reason)")
            XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, .rolledBack)
            staged.discard()
            try FileManager.default.removeItem(at: installed)
        }
    }

    /// A swap-back needs the previous copy exactly as recorded: a changed one is not put back, and nothing else moves.
    func testASwapBackNeedsThePreviousCopyAsRecorded() async throws {
        // During the live swap: the previous copy changes after the exchange, and proof A fails: it is not put back.
        do {
            let (swapper, staged, installed, _, new) = try await swapWorld(proofA: false)
            swapper.stopAt = { point in
                if point == "exchanged" { try? Data("changed".utf8).write(to: staged.app.appendingPathComponent("Contents/Info.plist")) }
                return false
            }
            XCTAssertEqual(try swapHolding(swapper, staged, installed), .damaged)
            XCTAssertEqual(UpdateIdentity.at(installed), pair(new), "nothing put back")
            staged.staging.release()
            XCTAssertEqual(swapper.recover(installed: installed), .nothing, "damaged is final: nothing more is touched")
            try FileManager.default.removeItem(at: installed)
            try FileManager.default.removeItem(at: UpdateStaging.root(paths))
            // As a repair would: the damaged record accounted for.
            JSONFile.remove(UpdateTransactionFile.url(paths))
        }
        // After a restart: recovery finds the changed previous copy and touches nothing.
        let (swapper, staged, installed, _, new) = try await swapWorld(proofA: false)
        swapper.stopAt = { $0 == "exchanged" }
        XCTAssertEqual(try swapHolding(swapper, staged, installed), .failed("stopped"))
        // The previous copy (now at the other path) changes: its signature no longer validates.
        try Data("changed".utf8).write(to: staged.app.appendingPathComponent("Contents/Info.plist"))
        staged.staging.release()
        XCTAssertEqual(swapper.recover(installed: installed), .damaged)
        XCTAssertEqual(UpdateIdentity.at(installed), pair(new), "nothing put back")
        XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, .damaged)
    }

    /// Killed around the exchange: recovery goes by what is at the two paths, not by the phase written.
    func testKilledAroundTheExchangeIsRecoveredByWhatIsThere() async throws {
        // Before the exchange: the previous copy is still installed, so the swap is rolled back and the staging removed.
        do {
            let (swapper, staged, installed, old, _) = try await swapWorld()
            swapper.stopAt = { $0 == "prepared" }
            XCTAssertEqual(try swapHolding(swapper, staged, installed), .failed("stopped"))
            staged.staging.release()
            XCTAssertEqual(swapper.recover(installed: installed), .rolledBack)
            XCTAssertEqual(UpdateIdentity.at(installed), pair(old))
            XCTAssertEqual(leftovers(UpdateStaging.root(paths)), [], "the staging folder removed with the new copy")
            try FileManager.default.removeItem(at: installed)
        }
        // After the exchange, before "exchanged" was written: the swap happened, so the proofs run again.
        do {
            let (swapper, staged, installed, _, new) = try await swapWorld()
            swapper.stopAt = { $0 == "swapped" }
            XCTAssertEqual(try swapHolding(swapper, staged, installed), .failed("stopped"))
            XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, .prepared)
            staged.staging.release()
            // Not while a live updater holds update.lock.
            let held = try XCTUnwrap(UpdateLockHold.take(paths, limit: 1))
            XCTAssertEqual(swapper.recover(installed: installed), .nothing)
            held.release()
            XCTAssertEqual(swapper.recover(installed: installed), .awaitingStarter)
            XCTAssertEqual(UpdateIdentity.at(installed), pair(new))
            XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, .verified)
        }
    }

    func testTheRecoveryDecisionIsByIdentities() {
        let previous = UpdateTransaction.Build(appCDHash: "p1", starterCDHash: "p2", version: "1.0.1", sequence: 1)
        let new = UpdateTransaction.Build(appCDHash: "n1", starterCDHash: "n2", version: "1.0.2", sequence: 2)
        func t(_ phase: UpdateTransaction.Phase) -> UpdateTransaction {
            UpdateTransaction(txn: "t", previous: previous, new: new, installed: "/a", other: "/b", phase: phase, started: Date())
        }
        let n = UpdateIdentity.Look.pair(new.pair), p = UpdateIdentity.Look.pair(previous.pair)
        XCTAssertEqual(UpdateRecovery.decide(t(.prepared), installed: n, other: p), .proofsAgain, "the exchange happened, whatever phase was written")
        XCTAssertEqual(UpdateRecovery.decide(t(.exchanged), installed: n, other: p), .proofsAgain)
        XCTAssertEqual(UpdateRecovery.decide(t(.verified), installed: n, other: p), .awaitingStarter)
        XCTAssertEqual(UpdateRecovery.decide(t(.switched), installed: n, other: .absent), .awaitingStarter)
        XCTAssertEqual(UpdateRecovery.decide(t(.exchanged), installed: n, other: .absent), .damaged)
        XCTAssertEqual(UpdateRecovery.decide(t(.exchanged), installed: p, other: n), .rolledBack)
        XCTAssertEqual(UpdateRecovery.decide(t(.prepared), installed: p, other: .absent), .rolledBack)
        XCTAssertEqual(UpdateRecovery.decide(t(.exchanged), installed: .unknown, other: p), .damaged)
        XCTAssertEqual(UpdateRecovery.decide(t(.exchanged), installed: .pair(.init(app: "x", starter: "y")), other: p), .damaged)
        XCTAssertEqual(UpdateRecovery.decide(t(.rolledBack), installed: n, other: p), .nothing)
    }

    func testCleanupNeverTakesTheFolderOfAnUnfinishedSwapAndStopsWithoutItsRecord() async throws {
        let (swapper, staged, installed, _, _) = try await swapWorld()
        _ = try swapHolding(swapper, staged, installed)
        staged.staging.release()
        XCTAssertEqual(UpdateStaging.cleanUp(paths, now: Date().addingTimeInterval(3600)), 1, "kept: it holds the previous copy")
        try Data("not json".utf8).write(to: UpdateTransactionFile.url(paths))
        XCTAssertNil(UpdateStaging.cleanUp(paths, now: Date().addingTimeInterval(3600)), "without its record, nothing is cleaned up")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.app.path))
    }

    // MARK: the real proofs

    /// A made-up bundle holding a copy of one of this package's own programs (built beside the tests, not system ones),
    /// with an Info.plist, as an installed app would hold it.
    func bundleWith(_ program: URL, as name: String, version: String? = "1.0.2") throws -> URL {
        let app = scratch.appendingPathComponent("proof-\(UUID().uuidString)/Briglia.app")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: program, to: macOS.appendingPathComponent(name))
        var info: [String: Any] = ["CFBundleIdentifier": Self.appID, "CFBundleExecutable": "Briglia", "CFBundlePackageType": "APPL"]
        if let version { info["CFBundleShortVersionString"] = version }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        return app
    }

    static var products: URL { Bundle(for: Lab.self).bundleURL.deletingLastPathComponent() }
    /// The guard of the tests' proofs: the starter's program as built (the updater here is the test runner).
    static var guardProgram: String { products.appendingPathComponent("BrigliaHost").path }

    func testProofAIsTheNewStartersOwnRun() throws {
        let good = try bundleWith(Self.products.appendingPathComponent("BrigliaHost"), as: "BrigliaHost")
        XCTAssertTrue(UpdateProofs.system(guardProgram: { Self.guardProgram }).starter(good))
        // A starter that finds no version in its bundle does not pass.
        let bad = try bundleWith(Self.products.appendingPathComponent("BrigliaHost"), as: "BrigliaHost", version: nil)
        XCTAssertFalse(UpdateProofs.system(guardProgram: { Self.guardProgram }).starter(bad))
        XCTAssertFalse(UpdateProofs.system(guardProgram: { nil }).starter(good), "no guard, no proof")
    }

    func testProofARejectsTheExitCodePlacementAcceptsBeforeRegistration() throws {
        // ProcStandIn exits 2 for an unrecognised command, including --selftest.
        let app = try bundleWith(Lab.procStandIn, as: "BrigliaHost")
        XCTAssertEqual(UpdateProofs.starterExit(app, checkBackground: false, guardProgram: Self.guardProgram), 2)
        XCTAssertFalse(UpdateProofs.system(guardProgram: { Self.guardProgram }).starter(app))
    }

    func testProofBChecksTheLiveImageOfTheNewWindow() throws {
        let app = try bundleWith(Self.products.appendingPathComponent("Briglia"), as: "Briglia")
        let window = app.appendingPathComponent("Contents/MacOS/Briglia")
        // Sealed as a release is (here ad hoc: no keychain), so the bundle's CDHash is the one its window runs with.
        XCTAssertEqual(run("/usr/bin/codesign", ["--force", "-s", "-", "-i", Self.appID, app.path]).status, 0)
        let hash = try XCTUnwrap(UpdateIdentity.cdhash(app))
        XCTAssertEqual(hash, try cdhash(app), "the CDHash codesign reports for the bundle")
        func verify(_ txn: String, expected: String, requirement: String) -> Bool {
            UpdateProofs.verifyWindow(window, arguments: ["--update-verify", txn], txn: txn, expectedCDHash: expected, requirement: requirement, limit: 30,
                                      guardProgram: Self.guardProgram)
        }
        XCTAssertTrue(verify("t1", expected: hash, requirement: "cdhash H\"\(hash)\""))
        XCTAssertFalse(verify("t2", expected: String(repeating: "0", count: 40), requirement: "cdhash H\"\(hash)\""), "another build's CDHash")
        XCTAssertFalse(verify("t3", expected: hash, requirement: "identifier \"com.example.other\""), "another requirement")
        XCTAssertFalse(UpdateProofs.verifyWindow(window, arguments: ["--update-verify", "other"], txn: "t4", expectedCDHash: hash,
                                                 requirement: "cdhash H\"\(hash)\"", limit: 30, guardProgram: Self.guardProgram), "another transaction")
    }
}
