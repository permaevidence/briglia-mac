import XCTest
import Darwin
@testable import HostKit
import StarterCore

/// The engine's cases of implementation review round 2, with the real engine against the stand-in CLI.
final class ReviewRound2LabTests: LabCase {
    func on() -> Snapshot {
        lab.temper(["telegram_bot": "@bree_bot"])
        lab.adopt()
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        return lab.until("running") { $0.view == "running" && $0.pending == nil }
    }

    // MARK: 4 — a confirmed Off is of the Briglia the window showed

    func testAConfirmedOffOnTheChildThatCrashedDoesNotStopTheOneThatReplacedIt() {
        let running = on()
        let first = lab.launch!.process!
        let shown = running.owner!.instanceID
        // The child crashes; the starter launches another, which has not answered when the user confirms.
        lab.temper(["ready_delay": 4])
        kill(first.pid, SIGKILL)
        let again = lab.until("the next launch", 30) { _ in
            guard let l = self.lab.launch, l.phase == .running, let p = l.process else { return false }
            return p != first
        }
        _ = again
        let second = lab.launch!.process!
        let reply = lab.ask(.stop(instance: shown, confirmed: true))
        XCTAssertEqual(reply.code, "refused")
        XCTAssertEqual(reply.refusal, "stale", "what the user confirmed turning off is gone")
        XCTAssertEqual(lab.intent.value?.desired, .running)
        XCTAssertEqual(lab.pending, .absent)
        let back = lab.until("running again", 30) { $0.view == "running" }
        XCTAssertTrue(Proc.state(of: second).isAlive, "the replacement was not stopped")
        XCTAssertNotEqual(back.owner?.instanceID, shown)
    }

    // MARK: 6 — a launch is looked at again at the point that lets the child run

    func testAStopDecidedWhileALaunchWasPreparedLetsNothingRun() {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        guard case .write(let intent) = IntentFile.write(lab.data, desired: .running, operation: "earlier", expectedCounter: nil, now: 1) else { return XCTFail("the intent") }
        // While the version check and the look for a supervisor run, the user presses Stop in the browser.
        lab.driver.beforeResume = { [lab] in
            _ = IntentFile.write(lab!.data, desired: .stopped, operation: "browser-stop", expectedCounter: nil, now: 2)
        }
        let launched = lab.driver.queue.sync { lab.driver.execute(.launch(purpose: .ordinary, op: nil, nonce: "n1", intentCounter: intent.counter, crashes: [])) }
        XCTAssertFalse(launched)
        XCTAssertEqual(lab.launch?.phase, .ended)
        XCTAssertEqual(lab.launch?.neverRan, true, "the child was ended before it ran one instruction")
        if let p = lab.launch?.process { XCTAssertEqual(Proc.state(of: p), .gone) }
        // The ended child's exit notice runs a pass of its own on the driver's queue. That pass must be over before the
        // intent changes: otherwise it, not this control, launches (the starter doing its job, early on a slow Mac).
        // Only that notice reaps the child, so a PID the kernel no longer knows means it ran; then the queue drains.
        if let p = lab.launch?.process {
            let deadline = Date().addingTimeInterval(10)
            while kill(p.pid, 0) == 0, Date() < deadline { usleep(10_000) }
            XCTAssertEqual(kill(p.pid, 0), -1, "the ended child was reaped by its exit notice")
            lab.driver.queue.sync {}
        }
        // The control: nothing changes meanwhile, and it runs.
        lab.driver.beforeResume = nil
        _ = IntentFile.write(lab.data, desired: .running, operation: "again", expectedCounter: nil, now: 3)
        let counter = lab.intent.value!.counter
        XCTAssertTrue(lab.driver.queue.sync { lab.driver.execute(.launch(purpose: .ordinary, op: nil, nonce: "n2", intentCounter: counter, crashes: [])) })
        XCTAssertEqual(lab.launch?.phase, .running)
    }

    func testAPairingLaunchNeedsTheAppsWindowAtThatMoment() {
        lab.temper(["phone_switch_saved": true])
        lab.adopt()
        /// One step on the driver's queue, so that no pass of the starter comes between the stored operation, the
        /// app's heartbeat and the launch: the operation as stored, then the launch, then what the record says.
        func launch(_ id: String, _ nonce: String, alive: Bool, cancelling: Bool = false, closing: Bool = false) -> (ran: Bool, record: LaunchRecord?) {
            lab.driver.queue.sync {
                func store(cancelling: Bool) {
                    JSONFile.write(PendingOperation(id: id, kind: .pairing, phase: .launching, counterAtRecord: 0, cancelling: cancelling, at: 0,
                                                    acknowledged: true),
                                   to: lab.config.paths.pending)
                }
                store(cancelling: cancelling)
                if alive { lab.driver.notePairingAlive(id) }
                lab.driver.beforeResume = closing ? { store(cancelling: true) } : nil
                let ran = lab.driver.execute(.launch(purpose: .pairing, op: id, nonce: nonce, intentCounter: 0, crashes: []))
                lab.driver.beforeResume = nil
                return (ran, lab.launch)
            }
        }
        // The app never said its window is open (or stopped saying so): the child is spawned suspended and never let run.
        let silent = launch("p1", "n1", alive: false)
        XCTAssertFalse(silent.ran)
        XCTAssertEqual(silent.record?.nonce, "n1")
        XCTAssertEqual(silent.record?.neverRan, true)
        if let p = silent.record?.process { XCTAssertEqual(Proc.state(of: p), .gone) }
        // Cancelled before the launch: nothing is spawned at all.
        let cancelled = launch("p2", "n2", alive: true, cancelling: true)
        XCTAssertFalse(cancelled.ran)
        XCTAssertNotEqual(cancelled.record?.nonce, "n2")
        // The window closes while the launch is prepared.
        let closed = launch("p3", "n3", alive: true, closing: true)
        XCTAssertFalse(closed.ran)
        XCTAssertEqual(closed.record?.nonce, "n3")
        XCTAssertEqual(closed.record?.neverRan, true)
        // The control: the window is open, and it runs.
        let open = launch("p4", "n4", alive: true)
        XCTAssertTrue(open.ran)
        XCTAssertEqual(open.record?.nonce, "n4")
        XCTAssertEqual(open.record?.phase, .running)
        XCTAssertEqual(open.record?.purpose, .pairing)
    }

    // MARK: 7 — a quit goes to a Briglia in Terminal only when it is known, at that moment, that no supervisor runs

    func testASupervisorThatAppearsBeforeTheQuitIsSentIsSeen() throws {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        let terminal = try lab.startOutside()
        let seen = lab.until("another owner") { $0.view == "another_owner" }
        let owner = seen.owner!
        let target = Target(process: ProcessIdentity(pid: owner.pid, startTime: owner.startTime, boot: Proc.boot), instanceID: owner.instanceID, owned: false)
        func send(_ attempt: Attempt) -> QuitDecision? {
            JSONFile.write(PendingOperation(id: "s1", kind: .stop, phase: .sent, counterAtRecord: 0, target: target, condition: .idle, attempt: attempt, at: 0),
                           to: lab.config.paths.pending)
            _ = lab.driver.queue.sync { lab.driver.execute(.sendQuit(attempt, to: target, stop: true, condition: .idle)) }
            return lab.pending.value?.attempt?.decision
        }
        lab.temper(["supervisor": true])
        XCTAssertNil(send(Attempt(id: "a1", seq: 10)), "nothing was asked of it")
        lab.temper(["supervisor": "not_known"])
        XCTAssertNil(send(Attempt(id: "a2", seq: 11)))
        XCTAssertTrue(terminal.isRunning)
        lab.temper(["supervisor": false])
        XCTAssertEqual(send(Attempt(id: "a3", seq: 12)), .accepted)
    }

    // MARK: 8 — a start that would lose the tool folders is not recorded

    func testAStartThatCannotReadTheCLIsFolderRecordIsRefused() throws {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        // The CLI wrote its own record of the folders it ran with; it cannot be read just now.
        try FileManager.default.createDirectory(at: lab.data.lastPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: lab.data.lastPath)
        let reply = lab.ask(.start)
        XCTAssertEqual(reply.code, "error")
        XCTAssertEqual(reply.refusal, "tool_folders")
        XCTAssertEqual(lab.pending, .absent, "the start was not recorded")
        for _ in 0..<3 { lab.tick() }
        XCTAssertNil(lab.launch?.process)
        // Readable: the start is recorded, and the folders are the ones Briglia used.
        try Data(#"{"schema":1,"entries":["/custom/tools","/usr/bin"],"at":5,"dropped":0}"#.utf8).write(to: lab.data.lastPath)
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        XCTAssertEqual(JSONFile.read(ToolFolders.self, at: lab.config.paths.toolFolders).value?.ran.from, "record")
    }

    // MARK: review round 3

    /// A child that was left suspended (its resume failed, or the starter was interrupted) is let run only through
    /// the same last look as any launch.
    func testAChildLeftSuspendedIsNotResumedAfterAStop() {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        guard case .write(let intent) = IntentFile.write(lab.data, desired: .running, operation: "earlier", expectedCounter: nil, now: 1) else { return XCTFail("the intent") }
        func suspended(_ nonce: String) -> ProcessIdentity? {
            let env = lab.driver.queue.sync { lab.driver.environment(for: lab.adoption!, nonce: nonce) }
            guard case .success(let child) = Spawn.suspended(executable: lab.executable, arguments: ["daemon"], environment: env,
                                                             output: lab.config.paths.childLog) else { return nil }
            return child
        }
        // A Stop was decided while the child sat suspended: the recovery ends it instead of resuming it.
        guard let first = suspended("n1") else { return XCTFail() }
        let resumed: Bool = lab.driver.queue.sync {
            lab.driver.noteSpawnedHere(first.pid)
            JSONFile.write(LaunchRecord(nonce: "n1", phase: .spawned, process: first, intentCounter: intent.counter), to: lab.config.paths.launch)
            _ = IntentFile.write(lab.data, desired: .stopped, operation: "browser-stop", expectedCounter: nil, now: 2)
            return lab.driver.execute(.resume(first))
        }
        XCTAssertFalse(resumed)
        XCTAssertEqual(Proc.state(of: first), .gone, "it never ran")
        XCTAssertEqual(lab.launch?.neverRan, true)
        XCTAssertEqual(lab.launch?.phase, .ended)
        // An Off that is only recorded yet (its `stopped` not written), or a supervisor that appeared since: the same.
        _ = IntentFile.write(lab.data, desired: .running, operation: "again0", expectedCounter: nil, now: 3)
        let still = lab.intent.value!.counter
        for withSupervisor in [false, true] {
            guard let waiting = suspended(withSupervisor ? "n1c" : "n1b") else { return XCTFail() }
            lab.temper(["supervisor": withSupervisor])
            let resumedUnderIt: Bool = lab.driver.queue.sync {
                lab.driver.noteSpawnedHere(waiting.pid)
                JSONFile.write(LaunchRecord(nonce: withSupervisor ? "n1c" : "n1b", phase: .spawned, process: waiting, intentCounter: still), to: lab.config.paths.launch)
                if !withSupervisor {
                    JSONFile.write(PendingOperation(id: "off", kind: .stop, phase: .recorded, counterAtRecord: still, condition: .confirmed, at: 0),
                                   to: lab.config.paths.pending)
                }
                defer { JSONFile.remove(lab.config.paths.pending) }
                return lab.driver.execute(.resume(waiting))
            }
            XCTAssertFalse(resumedUnderIt, withSupervisor ? "a supervisor runs" : "an Off is recorded")
            XCTAssertEqual(Proc.state(of: waiting), .gone)
        }
        lab.temper(["supervisor": false])
        // The control: nothing was decided meanwhile, and it runs.
        _ = IntentFile.write(lab.data, desired: .running, operation: "again", expectedCounter: nil, now: 3)
        let counter = lab.intent.value!.counter
        guard let second = suspended("n2") else { return XCTFail() }
        let ran: Bool = lab.driver.queue.sync {
            lab.driver.noteSpawnedHere(second.pid)
            JSONFile.write(LaunchRecord(nonce: "n2", phase: .spawned, process: second, intentCounter: counter), to: lab.config.paths.launch)
            return lab.driver.execute(.resume(second))
        }
        XCTAssertTrue(ran)
        XCTAssertEqual(Proc.state(of: second), .alive(stopped: false))
    }

    /// Pairing from the app is on again (Beta B design §6.1): a pairing start is recorded, unacknowledged, and nothing
    /// is launched until the app's first heartbeat (the rest is in `PairingXPCTests`).
    func testAPairingStartIsRecordedAndWaitsForItsAcknowledgement() {
        lab.temper(["phone_switch_saved": true, "telegram_bot": nil])
        lab.adopt()
        let reply = lab.ask(.beginPairing(instance: nil))
        XCTAssertEqual(reply.code, "recorded")
        XCTAssertEqual(reply.snapshot?.pending?.acknowledged, false)
        for _ in 0..<4 { lab.tick() }
        XCTAssertNil(lab.launch, "no child is launched before the acknowledgement")
        // An unknown id is no pairing to switch to.
        XCTAssertNotEqual(lab.ask(.pairInstead(id: "x")).code, "recorded")
    }

    /// A start that does not come through the plain On (a retry, a relaunch) takes the CLI's folder record in at the launch itself.
    func testTheLaunchItselfTakesInTheCLIsFolderRecord() throws {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        guard case .write(let intent) = IntentFile.write(lab.data, desired: .running, operation: "earlier", expectedCounter: nil, now: 1) else { return XCTFail("the intent") }
        try FileManager.default.createDirectory(at: lab.data.lastPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: lab.data.lastPath)
        func launch(_ nonce: String) -> (Bool, LaunchRecord?) {
            lab.driver.queue.sync { (lab.driver.execute(.launch(purpose: .ordinary, op: nil, nonce: nonce, intentCounter: intent.counter, crashes: [])), lab.launch) }
        }
        let refused = launch("n1")
        XCTAssertFalse(refused.0)
        XCTAssertNil(refused.1?.process, "nothing is launched without the folders Briglia used in Terminal")
        try Data(#"{"schema":1,"entries":["/custom/tools","/usr/bin"],"at":5,"dropped":0}"#.utf8).write(to: lab.data.lastPath)
        let went = launch("n2")
        XCTAssertTrue(went.0)
        XCTAssertEqual(JSONFile.read(ToolFolders.self, at: lab.config.paths.toolFolders).value?.ran.from, "record")
    }

    // MARK: review round 5

    /// B1: after a crash the saved choice "on" starts Briglia again by itself, with no operation pending. When the
    /// starter's own record of the tool folders cannot be read, nothing is launched, and Off (the button the
    /// window offers then) settles while the record stays unreadable.
    func testAnAutomaticRestartThatCannotReadTheFoldersCanBeTurnedOff() throws {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        guard case .write = IntentFile.write(lab.data, desired: .running, operation: "earlier", expectedCounter: nil, now: 1) else { return XCTFail("the intent") }
        try FileManager.default.createDirectory(at: lab.config.paths.toolFolders.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: lab.config.paths.toolFolders)
        var s = lab.tick()
        for _ in 0..<3 { s = lab.tick() }
        XCTAssertEqual(s.lastError, "tool_folders")
        XCTAssertNil(s.pending, "nothing is pending: the saved choice is what keeps trying")
        XCTAssertEqual(s.desired, "running")
        XCTAssertNil(lab.launch?.process)
        // Try again changes nothing here.
        _ = lab.ask(.retry)
        XCTAssertEqual(lab.tick().lastError, "tool_folders")
        XCTAssertEqual(lab.intent.value?.desired, .running)
        // Off: what the banner sends.
        XCTAssertEqual(lab.ask(.stop(instance: nil, confirmed: false)).code, "recorded")
        for _ in 0..<3 { s = lab.tick() }
        XCTAssertEqual(lab.intent.value?.desired, .stopped)
        XCTAssertEqual(lab.pending, .absent)
        XCTAssertEqual(s.view, "off")
        XCTAssertNil(s.lastError, "nothing waits for the folders any more")
        XCTAssertNil(lab.launch?.process, "nothing was ever launched")
        XCTAssertTrue(JSONFile.read(ToolFolders.self, at: lab.config.paths.toolFolders).isNotKnown, "the record is as unreadable as before")
    }

    /// Notes: a child left suspended is not let run while the record of a pending operation cannot be read (it
    /// may be an Off); and an Off that CAN be read ends it at once, also when the other assistants cannot be checked.
    func testAChildLeftSuspendedWaitsForNothingThatIsAlreadyDecided() throws {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        guard case .write(let intent) = IntentFile.write(lab.data, desired: .running, operation: "earlier", expectedCounter: nil, now: 1) else { return XCTFail("the intent") }
        func suspended(_ nonce: String) -> ProcessIdentity? {
            let env = lab.driver.queue.sync { lab.driver.environment(for: lab.adoption!, nonce: nonce) }
            guard case .success(let child) = Spawn.suspended(executable: lab.executable, arguments: ["daemon"], environment: env,
                                                             output: lab.config.paths.childLog) else { return nil }
            return child
        }
        // The pending record cannot be read at the last look.
        guard let first = suspended("n1") else { return XCTFail() }
        let ranUnderIt: Bool = try lab.driver.queue.sync {
            lab.driver.noteSpawnedHere(first.pid)
            JSONFile.write(LaunchRecord(nonce: "n1", phase: .spawned, process: first, intentCounter: intent.counter), to: lab.config.paths.launch)
            try Data("not json".utf8).write(to: lab.config.paths.pending)
            defer { JSONFile.remove(lab.config.paths.pending) }
            return lab.driver.execute(.resume(first))
        }
        XCTAssertFalse(ranUnderIt)
        XCTAssertEqual(Proc.state(of: first), .gone, "it did not run one instruction")
        // An Off is recorded and readable; whether a supervisor runs cannot be told.
        guard let second = suspended("n2") else { return XCTFail() }
        lab.temper(["supervisor": "not_known"])
        let resumed: Bool = lab.driver.queue.sync {
            lab.driver.noteSpawnedHere(second.pid)
            JSONFile.write(LaunchRecord(nonce: "n2", phase: .spawned, process: second, intentCounter: intent.counter), to: lab.config.paths.launch)
            JSONFile.write(PendingOperation(id: "off", kind: .stop, phase: .recorded, counterAtRecord: intent.counter, condition: .confirmed, at: 0),
                           to: lab.config.paths.pending)
            defer { JSONFile.remove(lab.config.paths.pending) }
            return lab.driver.execute(.resume(second))
        }
        XCTAssertFalse(resumed)
        XCTAssertEqual(Proc.state(of: second), .gone, "the Off did not wait for what is not known")
        XCTAssertEqual(lab.launch?.neverRan, true)
        lab.temper(["supervisor": false])
        // Review round 6, note: the look for a supervisor can take seconds. An Off saved meanwhile is seen again
        // right before the child is let run.
        guard let third = suspended("n3") else { return XCTFail() }
        let data = lab.data
        let late: Bool = lab.driver.queue.sync {
            lab.driver.noteSpawnedHere(third.pid)
            JSONFile.write(LaunchRecord(nonce: "n3", phase: .spawned, process: third, intentCounter: intent.counter), to: lab.config.paths.launch)
            lab.driver.beforeResume = { _ = IntentFile.write(data, desired: .stopped, operation: "browser-stop", expectedCounter: nil, now: 5) }
            defer { lab.driver.beforeResume = nil }
            return lab.driver.execute(.resume(third))
        }
        XCTAssertFalse(late)
        XCTAssertEqual(Proc.state(of: third), .gone, "it never ran")
        XCTAssertEqual(lab.intent.value?.desired, .stopped)
    }
}
