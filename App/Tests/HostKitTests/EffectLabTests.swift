import XCTest
import Darwin
@testable import HostKit
import StarterCore

/// Each effect, asked of the engine when it must refuse: the rules never ask
/// for these, and the engine does not rely on that.
final class EffectLabTests: LabCase {
    func execute(_ effect: Effect) -> Bool { lab.driver.queue.sync { lab.driver.execute(effect) } }

    func bystander() -> (Process, ProcessIdentity) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["600"]
        try! p.run()
        addTeardownBlock { p.terminate() }
        return (p, Proc.identity(of: p.processIdentifier)!)
    }

    func testALaunchReReadsTheIntentAndTheOperation() {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        // No intent at all, then `stopped`, then a generation that is not the intent's.
        XCTAssertFalse(execute(.launch(purpose: .ordinary, op: nil, nonce: "n", intentCounter: 0, crashes: [])))
        _ = IntentFile.write(lab.data, desired: .stopped, operation: "x", expectedCounter: nil, now: 1)
        XCTAssertFalse(execute(.launch(purpose: .ordinary, op: nil, nonce: "n", intentCounter: 1, crashes: [])))
        _ = IntentFile.write(lab.data, desired: .running, operation: "y", expectedCounter: nil, now: 2)
        XCTAssertFalse(execute(.launch(purpose: .ordinary, op: nil, nonce: "n", intentCounter: 1, crashes: [])))
        // A pairing launch without its pending operation, and one over a running intent.
        XCTAssertFalse(execute(.launch(purpose: .pairing, op: "P", nonce: "n", intentCounter: 2, crashes: [])))
        XCTAssertNil(lab.launch, "nothing was spawned and no record was written")
        XCTAssertTrue(execute(.launch(purpose: .ordinary, op: nil, nonce: "n", intentCounter: 2, crashes: [])))
        XCTAssertEqual(lab.launch?.phase, .running)
        // And never a second launch over one that is not ended.
        XCTAssertFalse(execute(.launch(purpose: .ordinary, op: nil, nonce: "n2", intentCounter: 2, crashes: [])))
        XCTAssertEqual(lab.launch?.nonce, "n")
    }

    func testTheChildIsItsOwnGroupLeaderAndStartsInTheHomeFolder() {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        _ = IntentFile.write(lab.data, desired: .running, operation: "y", expectedCounter: nil, now: 2)
        XCTAssertTrue(execute(.launch(purpose: .ordinary, op: nil, nonce: "n", intentCounter: 1, crashes: [])))
        guard let child = lab.launch?.process, case .found(let info) = Proc.info(child.pid) else { return XCTFail() }
        XCTAssertEqual(info.pgid, child.pid, "the daemon's own group, which the sweep and the forced path rely on")
        XCTAssertEqual(info.ppid, getpid(), "the starter stays its parent")
    }

    func testSignalsOnlyEverGoToTheRecordedChild() {
        lab.adopt()
        let (process, identity) = bystander()
        // No launch record names it: no forced end, no kill, no resume.
        XCTAssertFalse(execute(.forcedEnd(identity)))
        XCTAssertFalse(execute(.killSuspended(identity)), "a running process is never killed as 'never ran'")
        XCTAssertFalse(execute(.resume(identity)))
        // Even when a record names it: a running child is not "suspended", and one this starter did not spawn is not resumed.
        JSONFile.write(LaunchRecord(nonce: "n", phase: .spawned, process: identity, intentCounter: 1), to: lab.config.paths.launch)
        XCTAssertFalse(execute(.killSuspended(identity)))
        kill(identity.pid, SIGSTOP)
        usleep(100_000)
        XCTAssertEqual(Proc.state(of: identity), .alive(stopped: true))
        XCTAssertFalse(execute(.resume(identity)), "a child an earlier starter left suspended is never resumed")
        XCTAssertEqual(Proc.state(of: identity), .alive(stopped: true))
        XCTAssertEqual(lab.launch?.neverRan, false, "nor taken for one of this starter's own that never ran")
        XCTAssertTrue(process.isRunning)
        // A recorded PID whose start time is not the recorded one is someone else.
        let reused = ProcessIdentity(pid: identity.pid, startTime: identity.startTime - 100, boot: identity.boot)
        JSONFile.write(LaunchRecord(nonce: "n", phase: .running, process: reused, intentCounter: 1), to: lab.config.paths.launch)
        XCTAssertTrue(execute(.forcedEnd(reused)), "the recorded child is gone: nothing to end")
        XCTAssertTrue(process.isRunning, "and the process that now has its PID was not touched")
        kill(identity.pid, SIGCONT)
    }

    /// The starter's own launch, running (resumed): "kill one that never ran" never touches it. (The bystander case
    /// above is also refused by the signal's own checks; this child passes them, so only this rule protects it.)
    func testARunningLaunchIsNeverKilledAsOneThatNeverRan() {
        lab.temper(["telegram_bot": "@b", "ready_delay": 30])
        lab.adopt()
        _ = IntentFile.write(lab.data, desired: .running, operation: "y", expectedCounter: nil, now: 2)
        XCTAssertTrue(execute(.launch(purpose: .ordinary, op: nil, nonce: "n", intentCounter: 1, crashes: [])))
        guard let child = lab.launch?.process else { return XCTFail("no launch") }
        usleep(300_000)
        XCTAssertEqual(Proc.state(of: child), .alive(stopped: false))
        XCTAssertFalse(execute(.killSuspended(child)), "a running child is never killed as 'never ran'")
        usleep(200_000)
        XCTAssertTrue(Proc.state(of: child).isAlive, "and it still runs")
        XCTAssertTrue(execute(.forcedEnd(child)))
        XCTAssertTrue(Proc.waitGone(child, seconds: 3))
    }

    func testTheForcedPathAsksFirstAndKillsTheGroupOnlyAfterTheLimit() {
        lab.temper(["telegram_bot": "@b", "ready_delay": 30])
        lab.adopt()
        _ = IntentFile.write(lab.data, desired: .running, operation: "y", expectedCounter: nil, now: 2)
        XCTAssertTrue(execute(.launch(purpose: .ordinary, op: nil, nonce: "n", intentCounter: 1, crashes: [])))
        let child = lab.launch!.process!
        usleep(400_000)
        XCTAssertTrue(execute(.forcedEnd(child)))
        XCTAssertTrue(Proc.waitGone(child, seconds: 3))
        let exit = JSONFile.read(ExitRecord.self, at: lab.data.exit).value
        XCTAssertEqual(exit?.reason, .signal, "it was asked with SIGTERM and wrote its exit record; it was not killed outright")
        XCTAssertEqual(exit?.nonce, "n")
    }

    /// A child that does not act on SIGTERM (a Briglia frozen in the kernel did not, on the virtual Mac's first
    /// install) is ended by the SIGKILL to its group once the limit has passed. Its leader, already ending when it
    /// is signalled on its own, is not reported as "not this starter's own launch".
    func testAChildThatIgnoresTheRequestIsEndedByItsGroupAndNoRefusalIsReported() {
        lab.temper(["telegram_bot": "@b", "ready_delay": 30, "ignore_sigterm": true])
        lab.adopt()
        _ = IntentFile.write(lab.data, desired: .running, operation: "y", expectedCounter: nil, now: 2)
        XCTAssertTrue(execute(.launch(purpose: .ordinary, op: nil, nonce: "n", intentCounter: 1, crashes: [])))
        let child = lab.launch!.process!
        usleep(400_000)
        XCTAssertTrue(execute(.forcedEnd(child)))                       // SIGCONT, then SIGTERM: not acted on
        usleep(300_000)
        XCTAssertTrue(Proc.state(of: child).isAlive, "it did not act on SIGTERM")
        usleep(UInt32((lab.config.forcedKillAfter + 0.3) * 1_000_000))
        XCTAssertTrue(execute(.forcedEnd(child)))                       // the limit has passed: SIGKILL to its group
        XCTAssertTrue(Proc.waitGone(child, seconds: 3))
        XCTAssertFalse(lab.logged.lines.contains { $0.hasPrefix("not signalled") }, "\(lab.logged.lines)")
    }

    func testASweepNeedsTheLeaseAndADaemonThatIsGone() {
        lab.adopt()
        let (_, identity) = bystander()
        // The recorded daemon is alive: never swept.
        JSONFile.write(LaunchRecord(nonce: "n", phase: .ended, process: identity, intentCounter: 1), to: lab.config.paths.launch)
        XCTAssertFalse(execute(.sweep(nonce: "n")))
        XCTAssertEqual(lab.launch?.swept, false)
        // The daemon is gone, but someone holds the lease: the sweep stays owed.
        let gone = ProcessIdentity(pid: identity.pid, startTime: identity.startTime - 100, boot: identity.boot)
        JSONFile.write(LaunchRecord(nonce: "n", phase: .ended, process: gone, intentCounter: 1), to: lab.config.paths.launch)
        let holder = Lease.take(lab.data)
        XCTAssertNotNil(holder)
        XCTAssertFalse(execute(.sweep(nonce: "n")))
        XCTAssertEqual(lab.launch?.swept, false)
        // Another launch's nonce is not this record's.
        holder?.unlock()
        XCTAssertFalse(execute(.sweep(nonce: "another")))
        XCTAssertEqual(lab.launch?.swept, false)
    }

    func testStarterChecksTheMinimumAtDiscoveryAdoptionAndLaunch() {
        lab.config.minimumVersion = DriverConfig.standard(starterExecutable: "/usr/bin/false").minimumVersion
        XCTAssertEqual(lab.config.minimumVersion, CLIRelease.minimumVersion)
        func report(_ version: String) {
            lab.config.extraEnvironment["BRIGLIA_FAKE_VERSION"] = version
            lab.newStarter()
        }
        report("0.2.79")
        XCTAssertEqual(lab.ask(.findBriglia).candidates?.first?.tooOld, true)
        XCTAssertEqual(lab.ask(.adopt(index: 0, replace: false)).refusalDetail, "too_old")
        XCTAssertNil(lab.adoption)

        report("0.2.80")
        XCTAssertEqual(lab.ask(.findBriglia).candidates?.first?.tooOld, false)
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        _ = IntentFile.write(lab.data, desired: .running, operation: "y", expectedCounter: nil, now: 2)
        let launch = Effect.launch(purpose: .ordinary, op: nil, nonce: "n", intentCounter: 1, crashes: [])
        report("0.2.79")
        XCTAssertFalse(execute(launch))
        XCTAssertNil(lab.launch)
        report("0.2.80")
        XCTAssertTrue(execute(launch))
        XCTAssertEqual(lab.launch?.phase, .running)
    }

    func testAdoptionRechecksTheVersionAfterDiscovery() throws {
        XCTAssertEqual(lab.ask(.findBriglia).candidates?.first?.tooOld, false)
        try "#!/bin/sh\necho 'briglia 0.2.79'\n".write(toFile: lab.executable, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(lab.executable, 0o755), 0)
        XCTAssertEqual(lab.ask(.adopt(index: 0, replace: false)).refusalDetail, "too_old")
        XCTAssertNil(lab.adoption)
    }

    func testAdoptionReportsWhyTheCandidateNoLongerAnswers() throws {
        XCTAssertEqual(lab.ask(.findBriglia).candidates?.first?.tooOld, false)
        try "#!/bin/sh\nexit 1\n".write(toFile: lab.executable, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(lab.executable, 0o755), 0)
        XCTAssertEqual(lab.ask(.adopt(index: 0, replace: false)).refusalDetail, "no_version")
        try FileManager.default.removeItem(atPath: lab.executable)
        XCTAssertEqual(lab.ask(.adopt(index: 0, replace: false)).refusalDetail, "missing")
        XCTAssertNil(lab.adoption)
    }

    func testAdoptionRefusesWhatTheStarterWouldNotRun() throws {
        // A copy that is too old, and one outside the rules, beside the good one.
        let bin = (lab.executable as NSString).deletingLastPathComponent
        let old = bin + "/briglia-old"
        try "#!/bin/sh\necho 'briglia 0.2.79'\n".write(toFile: old, atomically: true, encoding: .utf8)
        chmod(old, 0o755)
        lab.config.places = [old, "/bin/sh", lab.executable]
        lab.newStarter()
        let found = lab.ask(.findBriglia).candidates ?? []
        XCTAssertEqual(found.map(\.tooOld), [true, false, false])
        XCTAssertEqual(lab.ask(.adopt(index: 0, replace: false)).refusalDetail, "too_old")
        XCTAssertEqual(lab.ask(.adopt(index: 1, replace: false)).refusalDetail, "outside_home")
        XCTAssertEqual(lab.ask(.adopt(index: 7, replace: false)).code, "refused")
        XCTAssertNil(lab.adoption)
        XCTAssertEqual(lab.ask(.adopt(index: 2, replace: false)).code, "ok")
        XCTAssertEqual(lab.adoption?.executable, lab.executable)
        // Another copy is not adopted over this one without the user's word, and never while something runs.
        lab.config.places = [lab.executable + "-2", lab.executable]
        try FileManager.default.copyItem(atPath: lab.executable, toPath: lab.executable + "-2")
        lab.newStarter()
        _ = lab.ask(.findBriglia)
        XCTAssertEqual(lab.ask(.adopt(index: 0, replace: false)).refusalDetail, "adopted")
        XCTAssertEqual(lab.adoption?.executable, lab.executable)
        XCTAssertEqual(lab.ask(.adopt(index: 0, replace: true)).code, "ok")
        XCTAssertEqual(lab.adoption?.executable, lab.executable + "-2")
    }

    func testTheRecordedPathOfTheCLIIsUsedWhenNothingWasCapturedLive() {
        // The stand-in, run outside the app once, left its record; the starter reads it at adoption.
        let outside = try! lab.startOutside(path: "/recorded/tools:/usr/bin")
        _ = lab.until("it answers") { _ in FileManager.default.fileExists(atPath: self.lab.data.lastPath.path) }
        kill(outside.processIdentifier, SIGTERM)
        outside.waitUntilExit()
        lab.adopt()
        let folders = JSONFile.read(ToolFolders.self, at: lab.config.paths.toolFolders).value
        XCTAssertEqual(folders?.ran.from, "record")
        XCTAssertEqual(folders?.ran.entries.map(\.p), ["/recorded/tools", "/usr/bin"])
    }
}
