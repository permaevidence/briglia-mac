import Darwin
import XCTest
@testable import HostKit

/// B6 part 2b-ii-a review round 2: one test (or more) per finding, in the swap tests' world. (Finding 1 is in the round-1
/// durability test, which now keeps the flush failing through a recovery.)
extension UpdateInstallTests {
    // MARK: Finding 2: one operation at a time on a hold, of this installation

    func testTwoSwapsNeverShareOneHold() async throws {
        let (swapper, staged, installed, _, _) = try await swapWorld()
        let hold = try XCTUnwrap(UpdateLockHold.take(paths, limit: 1))
        let entered = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0)
        swapper.stopAt = { point in
            if point == "prepared" { entered.signal(); proceed.wait() }
            return false
        }
        final class Box: @unchecked Sendable { var first: UpdateSwapper.Result?; var released = false }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            box.first = swapper.swap(staged, installed: installed, runningVersion: "1.0.1", runningSequence: 1, holding: hold)
            done.signal()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 10), .success)
        // While the first swap uses it, a second one on the same hold does nothing.
        XCTAssertEqual(swapper.swap(staged, installed: installed, runningVersion: "1.0.1", runningSequence: 1, holding: hold), .failed("lock"))
        // And a release waits for the swap to end.
        let releasing = DispatchSemaphore(value: 0)
        Thread.detachNewThread { hold.release(); box.released = true; releasing.signal() }
        XCTAssertEqual(releasing.wait(timeout: .now() + 0.5), .timedOut, "not released while the swap uses it")
        proceed.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 60), .success)
        XCTAssertEqual(releasing.wait(timeout: .now() + 10), .success)
        guard case .verified = box.first else { return XCTFail("the first swap goes on: \(String(describing: box.first))") }
        // A released hold admits nothing more.
        XCTAssertEqual(swapper.swap(staged, installed: installed, runningVersion: "1.0.1", runningSequence: 1, holding: hold), .failed("lock"))
    }

    func testAHoldOfAnotherSupportFolderAdmitsNoSwap() async throws {
        let (swapper, staged, installed, old, _) = try await swapWorld()
        let otherSupport = scratch.appendingPathComponent("other-support-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: otherSupport, withIntermediateDirectories: true)
        let otherHold = try XCTUnwrap(UpdateLockHold.take(HostPaths(support: otherSupport), limit: 1))
        defer { otherHold.release() }
        XCTAssertEqual(swapper.swap(staged, installed: installed, runningVersion: "1.0.1", runningSequence: 1, holding: otherHold), .failed("lock"))
        XCTAssertEqual(UpdateIdentity.at(installed), pair(old))
        XCTAssertNil(UpdateTransactionFile.read(paths).value, "no record written")
    }

    // MARK: Finding 3: the kept staging folder is kept under another spelling of its name

    func testTheKeptStagingFolderIsKeptUnderAnotherSpellingOfItsName() async throws {
        let (swapper, staged, installed, old, _) = try await swapWorld()
        guard case .verified = try swapHolding(swapper, staged, installed) else { return XCTFail() }
        staged.staging.release()
        let t = try XCTUnwrap(UpdateTransactionFile.read(paths).value)
        let root = UpdateStaging.root(paths)
        // A case-only change of the folder's six-character suffix (the volume ignores case).
        let suffix = t.stagingName.suffix(6)
        let respelled = String(t.stagingName.dropLast(6)) + String(suffix.map { $0.isUppercase ? Character($0.lowercased()) : Character($0.uppercased()) })
        if respelled == t.stagingName { throw XCTSkip("the suffix has no letter to respell") }
        XCTAssertEqual(rename(root.appendingPathComponent(t.stagingName).path, root.appendingPathComponent(respelled).path), 0)
        XCTAssertEqual(UpdateStaging.cleanUp(paths, now: Date().addingTimeInterval(3600)), 1, "kept: its device and inode are the record's")
        XCTAssertEqual(UpdateIdentity.at(root.appendingPathComponent(respelled).appendingPathComponent("unpacked/\(t.appName)")), pair(old),
                       "the previous copy survives")
    }

    // MARK: Finding 4: the other copy is found only through no link, as the swap-back reaches it

    func testALinkedUnpackedFolderIsNotTheOtherCopyAndRecoveryReachesDamaged() async throws {
        let (swapper0, staged, installed, old, new) = try await swapWorld()
        swapper0.stopAt = { $0 == "exchanged" }
        XCTAssertEqual(try swapHolding(swapper0, staged, installed), .failed("stopped"))
        staged.staging.release()
        let t = try XCTUnwrap(UpdateTransactionFile.read(paths).value)
        // The staging folder's `unpacked` restored as a link to a folder that holds the previous build.
        let unpacked = UpdateStaging.root(paths).appendingPathComponent(t.stagingName).appendingPathComponent("unpacked")
        let elsewhere = scratch.appendingPathComponent("restored-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: unpacked, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: unpacked, withDestinationURL: elsewhere)
        XCTAssertEqual(UpdateIdentity.at(elsewhere.appendingPathComponent(t.appName)), pair(old))
        XCTAssertEqual(swapper0.otherLook(t), .unknown, "a link on the way is not the other copy")
        // The proofs fail on recovery: neither copy can be put back from here, so the record says damaged at once.
        let swapper = UpdateSwapper(paths: paths, policy: swapper0.policy, proofs: UpdateProofs(starter: { _ in false }, window: { _, _, _, _ in false }))
        XCTAssertEqual(swapper.recover(installed: installed), .damaged)
        XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, .damaged)
        XCTAssertEqual(UpdateIdentity.at(installed), pair(new), "nothing moved")
    }

    // MARK: Finding 5: a proof's child keeps its deadline by itself, and a status that cannot be had fails

    /// The real starter's `--selftest`, stalled (a test-only switch of debug builds): no watchdog of an updater runs, and it
    /// ends by itself at its `--within` deadline.
    func testAStalledProofChildEndsAtItsOwnDeadlineWithNoUpdaterWatching() throws {
        let starter = Self.products.appendingPathComponent("BrigliaHost")
        let started = Date()
        let p = Process()
        p.executableURL = starter
        p.arguments = ["--selftest", "--within", "1"]
        p.environment = ["BRIGLIA_TEST_PROOF_STALL": "1", "PATH": "/usr/bin:/bin"]
        try p.run()
        // Bounded here (the test's own child): a child that keeps no deadline is ended by the test, and the test fails.
        while p.isRunning, Date().timeIntervalSince(started) < 10 { usleep(50_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL); p.waitUntilExit(); return XCTFail("it kept no deadline of its own") }
        XCTAssertEqual(p.terminationReason, .uncaughtSignal)
        XCTAssertEqual(p.terminationStatus, SIGALRM, "ended by its own alarm")
    }

    /// Its updater gone (the process that started it ends a second later), the stalled child ends at once too, long before
    /// its deadline. The child's PID is read as one line (the child keeps the pipe open), and the clock starts then.
    func testAStalledProofChildEndsWhenItsUpdaterIsGone() throws {
        let starter = Self.products.appendingPathComponent("BrigliaHost")
        let sh = try shCopy()
        let p = Process()
        p.executableURL = sh
        // The updater stays until the child has armed its deadline, then ends.
        p.arguments = ["-c", "'\(starter.path)' --selftest --within 60 & echo $!; sleep 1"]
        p.environment = ["BRIGLIA_TEST_PROOF_STALL": "1", "PATH": "/usr/bin:/bin"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        var line = Data()
        while !line.contains(0x0A) {
            let chunk = out.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            line.append(chunk)
        }
        let child = try XCTUnwrap(pid_t(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let deadline = DispatchTime.now() + 10
        while kill(child, 0) == 0, DispatchTime.now() < deadline { usleep(50_000) }
        XCTAssertNotEqual(kill(child, 0), 0, "gone with its updater, well before its 60 s deadline")
        XCTAssertEqual(errno, ESRCH)
        p.waitUntilExit()
    }

    // MARK: Round 4, findings 1–4: each proof's child runs under its guard, which ends the group on time whatever becomes
    // of the updater

    /// A signed copy of the system's `sleep` (a program that stalls before any proof entry point of ours).
    func sleepCopy() throws -> URL {
        let copy = scratch.appendingPathComponent("tools-\(UUID().uuidString)/sleep")
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: copy.path)
        XCTAssertEqual(run("/usr/bin/codesign", ["--force", "-s", "-", copy.path]).status, 0)
        return copy
    }

    /// Waits (bounded) until no process has this PID; true once there is none.
    func waitGone(_ pid: pid_t, seconds: Double) -> Bool {
        let deadline = DispatchTime.now() + seconds
        while kill(pid, 0) == 0, DispatchTime.now() < deadline { usleep(20_000) }
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    func testAProofsChildRunsUnderItsGuardInAGroupOfItsOwn() throws {
        let child = ProofChild(try sleepCopy().path, ["30"], limit: 10, guardProgram: Self.guardProgram)
        XCTAssertTrue(child.start(input: nil, output: nil))
        let image = try XCTUnwrap(child.proofImage(), "the guard reports its child")
        XCTAssertNotEqual(image.pid, child.pid, "the child is the guard's, never the updater's own")
        XCTAssertEqual(getpgid(child.pid), child.pid, "the guard leads a group of its own")
        XCTAssertEqual(getpgid(image.pid), child.pid, "and its child is in it")
        XCTAssertNotEqual(getpgid(child.pid), getpgrp(), "never the updater's group")
        XCTAssertTrue(child.end())
        XCTAssertTrue(waitGone(image.pid, seconds: 5), "the child ends with its group")
    }

    /// The updater's watchdog lost (as with an updater stalled or gone): the guard alone ends the group at the deadline.
    func testAStalledChildIsEndedAtTheDeadlineByItsGuardAlone() throws {
        let child = ProofChild(try sleepCopy().path, ["30"], limit: 1, guardProgram: Self.guardProgram)
        let started = DispatchTime.now()
        XCTAssertTrue(child.start(input: nil, output: nil))
        child.loseWatchdogForTests()
        let image = try XCTUnwrap(child.proofImage())
        defer { child.end() }
        XCTAssertTrue(waitGone(child.pid, seconds: 8), "the guard ended its group by itself")
        XCTAssertLessThan(Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9, 6)
        XCTAssertTrue(waitGone(image.pid, seconds: 5), "and the stalled child with it")
        XCTAssertNil(child.waitExit(), "ended, never a pass")
    }

    /// The updater gone (here a shell that started the guard and ends a second later): the guard ends its group at once,
    /// long before the proof's 60 s deadline, with no starter and no record involved.
    func testTheGuardEndsTheGroupAtOnceWhenItsUpdaterIsGone() throws {
        let sh = try shCopy()
        let sleep = try sleepCopy()
        let reportFile = scratch.appendingPathComponent("report-\(UUID().uuidString)")
        let deadline = DispatchTime.now() + 60
        let p = Process()
        p.executableURL = sh
        // The shell is the updater: its PID ($$) is the one the guard watches; the guard's report goes to a file.
        p.arguments = ["-c", "'\(Self.guardProgram)' \(ProofGuard.mode) \(deadline.uptimeNanoseconds) $$ '\(sleep.path)' 30 3>'\(reportFile.path)' & echo $!; sleep 1"]
        p.environment = ["PATH": "/usr/bin:/bin"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        var line = Data()
        while !line.contains(0x0A) {
            let chunk = out.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            line.append(chunk)
        }
        let guardPID = try XCTUnwrap(pid_t(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        p.waitUntilExit()
        XCTAssertTrue(waitGone(guardPID, seconds: 10), "the guard ended with its updater")
        let report = try String(contentsOf: reportFile, encoding: .utf8).split(separator: " ")
        let child = try XCTUnwrap(report.count == 3 ? pid_t(report[1]) : nil, "the guard had started its child")
        XCTAssertTrue(waitGone(child, seconds: 10), "and the child with it, well before its 60 s deadline")
    }

    /// Round 5, finding 1: the updater gone before the guard writes its report (the report pipe has no reader). The guard
    /// is not ended by `SIGPIPE` with its child left running: the write fails, and it ends the whole group itself.
    func testAGuardWhoseReportHasNoReaderEndsTheGroupInsteadOfDying() throws {
        let sh = try shCopy()
        var report: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&report), 0)
        close(report[0])                                        // the reader is gone before anything is written
        var actions: posix_spawn_file_actions_t?
        XCTAssertEqual(posix_spawn_file_actions_init(&actions), 0)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        if report[1] == 3 { posix_spawn_file_actions_addinherit_np(&actions, 3) } else { posix_spawn_file_actions_adddup2(&actions, report[1], 3) }
        var attr: posix_spawnattr_t?
        XCTAssertEqual(posix_spawnattr_init(&attr), 0)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attr, 0)
        var none = sigset_t(); sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        var all = sigset_t(); sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)
        // A child that stalls, with no alarm of its own.
        let arguments = [Self.guardProgram] + ProofGuard.arguments(deadline: .now() + 60, updater: getpid(), executable: sh.path, ["-c", "exec sleep 30"])
        let argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        let environment: [String] = ["PATH=/usr/bin:/bin"]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) } + [nil]
        var guardPID: pid_t = 0
        let rc = posix_spawn(&guardPID, Self.guardProgram, &actions, &attr, argv, envp)
        for p in argv + envp { free(p) }
        close(report[1])
        guard rc == 0, guardPID > 0 else { return XCTFail("the guard did not start") }
        // Whatever is left of the test's own group is ended at the end, only while the group is known to be there still.
        var groupGone = false
        defer { if !groupGone, killpg(guardPID, 0) == 0 { _ = killpg(guardPID, SIGKILL) } }
        var status: Int32 = 0
        while waitpid(guardPID, &status, 0) == -1, errno == EINTR {}
        XCTAssertEqual(status & 0x7f, SIGKILL, "the guard ended its group itself, not by SIGPIPE")
        // Nothing of its group is left, long before the proof's 60 s deadline.
        let deadline = DispatchTime.now() + 10
        while killpg(guardPID, 0) == 0, DispatchTime.now() < deadline { usleep(20_000) }
        groupGone = killpg(guardPID, 0) == -1 && errno == ESRCH
        XCTAssertTrue(groupGone, "the stalled child ended with the group")
    }

    /// The guard's deadline is the updater's own, on the clock `DispatchTime` keeps (never a wall clock); a guard whose
    /// updater is not its parent starts nothing.
    func testTheGuardTakesTheUpdatersDeadlineAndNoOtherUpdater() throws {
        let d = DispatchTime.now() + 7
        XCTAssertEqual(ProofGuard.arguments(deadline: d, updater: 42, executable: "/x", ["a"]),
                       [ProofGuard.mode, String(d.uptimeNanoseconds), "42", "/x", "a"])
        let skew = Int64(bitPattern: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) - Int64(bitPattern: DispatchTime.now().uptimeNanoseconds)
        XCTAssertLessThan(abs(skew), 50_000_000, "the guard's clock is DispatchTime's")
        // The updater named is not the guard's parent: another process of this test, alive throughout (this test's own
        // parent may be launchd, which the guard refuses for another reason). Nothing is started. The guard leads a group
        // of its own, as the updater starts it, so that only the updater check can refuse it (planted bug H502).
        let sleep = try sleepCopy()
        let other = Process()
        other.executableURL = sleep
        other.arguments = ["60"]
        try other.run()
        defer { other.terminate(); other.waitUntilExit() }
        let arguments = ProofGuard.arguments(deadline: .now() + 30, updater: other.processIdentifier, executable: sleep.path, ["30"])
        guard let guardPID = spawnGuard(arguments, report: nil) else { return XCTFail("the guard did not start") }
        var status: Int32 = 0
        var ended = false
        let deadline = DispatchTime.now() + 10
        while DispatchTime.now() < deadline {
            let r = waitpid(guardPID, &status, WNOHANG)
            if r == guardPID { ended = true; break }
            if r == -1, errno != EINTR { break }
            usleep(20_000)
        }
        if !ended {
            // It went on: its group (the guard and what it started) is ended, and the guard reaped.
            _ = killpg(guardPID, SIGKILL)
            while waitpid(guardPID, &status, 0) == -1, errno == EINTR {}
            return XCTFail("it went on")
        }
        XCTAssertEqual(status & 0x7f, 0, "it exited by itself")
        XCTAssertEqual((status >> 8) & 0xff, ProofGuard.failed, "refused")
        // Nothing of its group was started: the group is gone with it (only then is it known not to be signalled).
        XCTAssertEqual(killpg(guardPID, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    /// Starts the guard as the updater does: its own process group, default signal dispositions, nothing inherited but
    /// standard input, output and error on `/dev/null`, and the report on descriptor 3 when one is given.
    func spawnGuard(_ guardArguments: [String], report: Int32?) -> pid_t? {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        if let report {
            if report == 3 { posix_spawn_file_actions_addinherit_np(&actions, 3) } else { posix_spawn_file_actions_adddup2(&actions, report, 3) }
        }
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attr, 0)
        var none = sigset_t(); sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        var all = sigset_t(); sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)
        let arguments = [Self.guardProgram] + guardArguments
        let argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        let environment: [String] = ["PATH=/usr/bin:/bin"]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) } + [nil]
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, Self.guardProgram, &actions, &attr, argv, envp)
        for p in argv + envp { free(p) }
        return rc == 0 && pid > 0 ? pid : nil
    }

    /// The proofs pass the deadline to the child, never more than the proof's limit.
    func testTheProofsPassTheirDeadlineToTheChild() {
        XCTAssertEqual(UpdateProofs.within(), ["--within", "60"])
        XCTAssertEqual(UpdateProofs.within(2.5), ["--within", "3"])
    }
}
