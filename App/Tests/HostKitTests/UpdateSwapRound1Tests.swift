import Darwin
import XCTest
@testable import HostKit

/// B6 part 2b-ii-a review round 1: one test (or more) per finding, in the swap tests' world.
extension UpdateInstallTests {
    /// The test's own copy of `/bin/sh`, signed again ad hoc (a copied system program keeps Apple's launch constraints, and
    /// the system ends it). It runs the system's `/bin/bash`, as `/bin/sh` does: that is the image a proof then sees.
    func shCopy() throws -> URL {
        let copy = scratch.appendingPathComponent("tools-\(UUID().uuidString)/sh")
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/bin/sh", toPath: copy.path)
        XCTAssertEqual(run("/usr/bin/codesign", ["--force", "-s", "-", copy.path]).status, 0)
        return copy
    }

    // MARK: Finding 1: the staged copy is checked right before the exchange

    func testAStagedCopyChangedBeforeTheExchangeIsNeverInstalled() async throws {
        let (swapper, staged, installed, old, _) = try await swapWorld()
        // Restored from elsewhere into the same staging folder: another build at the staged copy's place.
        let other = try release(version: "1.0.3", bundleVersion: "300", zipped: false)
        try FileManager.default.removeItem(at: staged.app)
        try FileManager.default.copyItem(at: other.app, to: staged.app)
        XCTAssertEqual(try swapHolding(swapper, staged, installed), .failed("staged_changed"))
        XCTAssertEqual(UpdateIdentity.at(installed), pair(old), "the installed app never moved")
        XCTAssertEqual(UpdateIdentity.at(staged.app), pair(other))
        XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, .rolledBack)
    }

    // MARK: Finding 2: cleanup and an updater never overlap

    func testCleanupDoesNothingWhileAnUpdaterHoldsTheLock() async throws {
        let (_, staged, _, _, _) = try await swapWorld()
        staged.staging.release()
        let updater = try XCTUnwrap(UpdateLockHold.take(paths, limit: 1))
        XCTAssertNil(UpdateStaging.cleanUp(paths, now: Date().addingTimeInterval(3600)), "not while an updater holds update.lock")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.app.path))
        updater.release()
        XCTAssertEqual(UpdateStaging.cleanUp(paths, now: Date().addingTimeInterval(3600)), 0, "then the leftover is removed")
    }

    // MARK: Finding 3: one transaction at a time, and its staging folder is its own

    func testASecondSwapNeverWritesOverAnUnfinishedRecord() async throws {
        let (swapper, staged, installed, old, _) = try await swapWorld()
        guard case .verified(let txn) = try swapHolding(swapper, staged, installed) else { return XCTFail() }
        // The staged copy discarded after the exchange: the previous copy, now in its folder, is the transaction's.
        staged.discard()
        XCTAssertEqual(UpdateIdentity.at(staged.app), pair(old), "the previous copy is kept until the transaction ends")
        // Another staged copy, while the first awaits proof C: nothing is written over.
        let second = try release(version: "1.0.4", bundleVersion: "400")
        let m = manifest(second, version: "1.0.4")
        let world = UpdateCheckTests.World()
        world.artifacts[m.zip.url] = second.zip
        let (installer, _) = try installer(world)
        let staged2 = try (await installer.stage(m)).get()
        XCTAssertEqual(try swapHolding(swapper, staged2, installed), .failed("unfinished"))
        XCTAssertEqual(UpdateTransactionFile.read(paths).value?.txn, txn, "the first record stands")
        staged2.discard()
    }

    // MARK: Finding 4: recovery acts only on this installation's transaction

    func testRecoveryActsOnlyOnThisInstallationsTransaction() async throws {
        let (swapper, staged, installed, old, new) = try await swapWorld()
        swapper.stopAt = { $0 == "swapped" }
        XCTAssertEqual(try swapHolding(swapper, staged, installed), .failed("stopped"))
        staged.staging.release()
        // Another installation of the app (a second copy elsewhere) starting: not its transaction.
        let elsewhere = scratch.appendingPathComponent("Elsewhere/Briglia.app")
        XCTAssertEqual(swapper.recover(installed: elsewhere), .nothing)
        XCTAssertEqual(UpdateIdentity.at(installed), pair(new))
        XCTAssertEqual(UpdateIdentity.at(staged.app), pair(old))
        // A record restored from another installation, naming its paths: this one leaves both alone.
        var t = try XCTUnwrap(UpdateTransactionFile.read(paths).value)
        let secondInstall = scratch.appendingPathComponent("Second/Briglia.app")
        try FileManager.default.createDirectory(at: secondInstall.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: installed, to: secondInstall)
        t.installed = secondInstall.path
        XCTAssertTrue(UpdateTransactionFile.write(t, paths))
        XCTAssertEqual(swapper.recover(installed: installed), .nothing)
        XCTAssertEqual(UpdateIdentity.at(secondInstall), pair(new), "the other installation untouched")
        XCTAssertEqual(UpdateIdentity.at(installed), pair(new))
        XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, .prepared)
    }

    /// The other copy is only ever in the recorded staging folder: one restored under its name (another folder) is not it.
    func testAStagingFolderThatIsNotTheRecordedOneHoldsNoOtherCopy() async throws {
        let (swapper, staged, installed, _, new) = try await swapWorld()
        swapper.stopAt = { $0 == "swapped" }
        XCTAssertEqual(try swapHolding(swapper, staged, installed), .failed("stopped"))
        staged.staging.release()
        let aside = scratch.appendingPathComponent("aside")
        try FileManager.default.moveItem(at: staged.folder, to: aside)
        XCTAssertEqual(run("/usr/bin/ditto", [aside.path, staged.folder.path]).status, 0)
        XCTAssertEqual(swapper.recover(installed: installed), .damaged, "not the recorded folder: nothing run or exchanged")
        XCTAssertEqual(UpdateIdentity.at(installed), pair(new))
    }

    // MARK: Finding 5: a rollback removes its own staging folder only; damaged keeps it

    func testARollbackRemovesOnlyItsOwnStagingFolder() async throws {
        let (swapper, staged, installed, old, _) = try await swapWorld(proofA: false)
        // Another staging folder, unlocked: the general cleanup's business, never a rollback's.
        let unrelated = UpdateStaging.root(paths).appendingPathComponent(UpdateStaging.prefix + "AAAAAA")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(unrelated.path, 0o700), 0)
        try Data().write(to: unrelated.appendingPathComponent(UpdateStaging.lockName))
        try Data("theirs".utf8).write(to: unrelated.appendingPathComponent("file"))
        swapper.stopAt = { $0 == "exchanged" }
        XCTAssertEqual(try swapHolding(swapper, staged, installed), .failed("stopped"))
        staged.staging.release()
        swapper.stopAt = nil
        XCTAssertEqual(swapper.recover(installed: installed), .rolledBack, "proof A fails again: swapped back")
        XCTAssertEqual(UpdateIdentity.at(installed), pair(old))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.folder.path), "its own staging folder removed")
        XCTAssertEqual(try Data(contentsOf: unrelated.appendingPathComponent("file")), Data("theirs".utf8), "no other")
    }

    func testADamagedTransactionKeepsItsStagingFolder() async throws {
        let (swapper, staged, installed, old, _) = try await swapWorld()
        swapper.stopAt = { $0 == "exchanged" }
        XCTAssertEqual(try swapHolding(swapper, staged, installed), .failed("stopped"))
        staged.staging.release()
        // A restore leaves the installed path empty: the previous build survives only in the staging folder.
        try FileManager.default.removeItem(at: installed)
        XCTAssertEqual(swapper.recover(installed: installed), .damaged)
        XCTAssertEqual(UpdateStaging.cleanUp(paths, now: Date().addingTimeInterval(3600)), 1, "kept by the damaged record")
        XCTAssertEqual(UpdateIdentity.at(staged.app), pair(old), "the last copy survives")
        let lock = try XCTUnwrap(UpdateLockHold.take(paths, limit: 1))
        XCTAssertEqual(swapper.swap(staged, installed: installed, runningVersion: "1.0.1", runningSequence: 1, holding: lock), .failed("unfinished"))
        lock.release()
    }

    // MARK: Finding 6: a window that ends early fails its proof, never with a signal

    func testAWriteToAChildThatHasGoneIsAFailureNotASignal() {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&fds), 0)
        XCTAssertEqual(fcntl(fds[1], F_SETNOSIGPIPE, 1), 0)
        close(fds[0])
        XCTAssertFalse(UpdateProofs.writeAll(fds[1], "checked\n"), "EPIPE, and this process goes on")
        close(fds[1])
    }

    func testAWindowThatEndsBeforeItIsToldFailsItsProof() throws {
        let sh = try shCopy()
        // The image the proof sees once `sh` has handed over to the system's bash.
        let hash = try XCTUnwrap(UpdateIdentity.cdhash(URL(fileURLWithPath: "/bin/bash")))
        let started = Date()
        // Ready, then its input closed: the updater's "checked" finds no reader.
        XCTAssertFalse(UpdateProofs.verifyWindow(sh, arguments: ["-c", "echo 'ready t1'; exec 0<&-; while :; do :; done"], txn: "t1",
                                                 expectedCDHash: hash, requirement: "anchor apple", limit: 20, guardProgram: Self.guardProgram))
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "failed at once, not at the deadline")
    }

    // MARK: Finding 7: the deadline bounds each child

    func testAProofThatOutlivesItsDeadlineFailsAndItsChildIsEnded() throws {
        let sh = try shCopy()
        let pidFile = scratch.appendingPathComponent("child.pid")
        var started = Date()
        XCTAssertFalse(UpdateProofs.verifyWindow(sh, arguments: ["-c", "echo $$ > '\(pidFile.path)'; while :; do :; done"], txn: "t2",
                                                 expectedCDHash: "00", requirement: "anchor apple", limit: 1, guardProgram: Self.guardProgram))
        XCTAssertLessThan(Date().timeIntervalSince(started), 6)
        let pid = try XCTUnwrap(Int32(String(decoding: try Data(contentsOf: pidFile), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), -1, "the child is gone")
        XCTAssertEqual(errno, ESRCH)
        // Proof A's runner: the same deadline, no grace after it.
        started = Date()
        let child = ProofChild(sh.path, ["-c", "while :; do :; done"], limit: 1, guardProgram: Self.guardProgram)
        XCTAssertTrue(child.start(input: nil, output: nil))
        XCTAssertNil(child.waitExit())
        XCTAssertLessThan(Date().timeIntervalSince(started), 6)
        XCTAssertEqual(kill(child.pid, 0), -1, "ended and reaped")
    }

    func testALineQueuedBeforeTheDeadlineIsNotTakenAfterIt() {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&fds), 0)
        XCTAssertTrue(UpdateProofs.writeAll(fds[1], "ready x\n"))
        close(fds[1])
        let lines = UpdateProofs.LineReader(FileHandle(fileDescriptor: fds[0], closeOnDealloc: true))
        usleep(200_000)
        XCTAssertNil(lines.next(until: .now()), "the deadline has passed")
        XCTAssertEqual(lines.next(until: .now() + 2), "ready x")
    }

    // MARK: Finding 8: a swap-back whose folders could not be flushed is left for recovery

    func testASwapBackNotSurelyLastingIsLeftForRecovery() async throws {
        let (swapper0, staged, installed, old, _) = try await swapWorld()
        let saved = UpdateStaging.syncFolder
        defer { UpdateStaging.syncFolder = saved }
        // Proof A fails after the forward exchange; from then on folders cannot be flushed.
        let swapper = UpdateSwapper(paths: paths, policy: swapper0.policy, proofs: UpdateProofs(starter: { _ in
            UpdateStaging.syncFolder = { _ in false }
            return false
        }, window: { _, _, _, _ in true }))
        XCTAssertEqual(try swapHolding(swapper, staged, installed), .failed("durability"))
        XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, .exchanged, "no terminal phase on an unsure rename")
        staged.staging.release()
        // Round 2, finding 1: while folders still cannot be flushed, recovery commits nothing and both copies stay.
        XCTAssertEqual(swapper.recover(installed: installed), .nothing)
        XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, .exchanged)
        XCTAssertEqual(UpdateIdentity.at(installed), pair(old))
        XCTAssertNotEqual(UpdateIdentity.at(staged.app), .absent, "the new build is kept too")
        UpdateStaging.syncFolder = saved
        XCTAssertEqual(swapper.recover(installed: installed), .rolledBack, "decided by what is at the two paths")
        XCTAssertEqual(UpdateIdentity.at(installed), pair(old))
        XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, .rolledBack)
    }

    // MARK: Note: "verified" counts only once recorded

    func testAVerifiedThatCouldNotBeRecordedIsNotVerified() async throws {
        let (swapper0, staged, installed, _, new) = try await swapWorld()
        let support = paths.support
        final class Once: @unchecked Sendable { var first = true }
        let once = Once()
        let swapper = UpdateSwapper(paths: paths, policy: swapper0.policy, proofs: UpdateProofs(starter: { _ in true }, window: { _, _, _, _ in
            // The record cannot be written once the proofs have passed (the first time only).
            if once.first { once.first = false; chmod(support.path, 0o500) }
            return true
        }))
        defer { chmod(support.path, 0o700) }
        XCTAssertEqual(try swapHolding(swapper, staged, installed), .failed("record"))
        chmod(support.path, 0o700)
        XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, .exchanged)
        staged.staging.release()
        XCTAssertEqual(swapper.recover(installed: installed), .awaitingStarter, "the proofs run again and are recorded")
        XCTAssertEqual(UpdateIdentity.at(installed), pair(new))
    }
}
