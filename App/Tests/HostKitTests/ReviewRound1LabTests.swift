import XCTest
import Darwin
@testable import HostKit
import StarterCore

/// The cases of implementation review round 1, with the real engine against the stand-in CLI.
final class ReviewRound1LabTests: LabCase {
    func on() -> Snapshot {
        lab.temper(["telegram_bot": "@bree_bot"])
        lab.adopt()
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        return lab.until("running") { $0.view == "running" && $0.pending == nil }
    }

    private func setupAPI(_ operation: String, _ body: [String: Any]) -> [String: Any]? {
        let env = ["XDG_DATA_HOME": lab.dataHome.path, "XDG_CONFIG_HOME": lab.configHome.path, "HOME": lab.home.path, "PATH": "/usr/bin:/bin"]
        let input = try! JSONSerialization.data(withJSONObject: body)
        guard let result = Spawn.capture(executable: lab.executable, arguments: ["setup-api", operation], environment: env, input: input, limit: 10) else { return nil }
        return (try? JSONSerialization.jsonObject(with: result.output)) as? [String: Any]
    }

    // MARK: 5 — a supervisor, at the request and at the launch itself

    func testNothingIsLaunchedWhileASupervisorRunsOrThatIsNotKnown() {
        lab.temper(["telegram_bot": "@b", "supervisor": true])
        lab.adopt()
        let refused = lab.ask(.start)
        XCTAssertEqual(refused.code, "refused")
        XCTAssertEqual(refused.refusal, "supervised")
        // Not known is not "none": the start waits, nothing is written, nothing is launched.
        lab.temper(["supervisor": "not_known"])
        lab.ask(.sessionEnded(id: "test"))                 // what was read a moment ago is asked for again
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        for _ in 0..<4 { lab.tick() }
        XCTAssertNil(lab.launch)
        XCTAssertEqual(lab.intent, .absent)
        // Known: it starts.
        lab.temper(["supervisor": false])
        XCTAssertTrue(lab.until("running", 20) { $0.view == "running" && $0.pending == nil }.ownerIsOwnChild)
    }

    func testASupervisorThatAppearsJustBeforeARelaunchIsSeenAtTheLaunchItself() {
        _ = on()
        let first = lab.launch!
        // The supervisor starts; then the child dies. Whatever the last pass knew, the launch asks again.
        lab.temper(["supervisor": true])
        kill(first.process!.pid, SIGKILL)
        let seen = lab.until("supervised", 25) { $0.view == "supervised" }
        XCTAssertNil(seen.owner)
        for _ in 0..<5 { lab.tick() }
        XCTAssertEqual(lab.launch?.nonce, first.nonce, "no launch beside a supervisor")
    }

    /// The launch effect by itself, as the pass would ask for it: it asks afresh, and launches only on "none runs".
    func testTheLaunchItselfAsksWhetherASupervisorRuns() {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        guard case .write(let intent) = IntentFile.write(lab.data, desired: .running, operation: "earlier", expectedCounter: nil, now: 1) else { return XCTFail("the intent") }
        func launch(_ nonce: String) -> Bool {
            lab.driver.queue.sync { lab.driver.execute(.launch(purpose: .ordinary, op: nil, nonce: nonce, intentCounter: intent.counter, crashes: [])) }
        }
        lab.temper(["supervisor": true])
        XCTAssertFalse(launch("n1"))
        XCTAssertNil(lab.launch, "nothing was spawned beside a supervisor")
        lab.temper(["supervisor": "not_known"])
        XCTAssertFalse(launch("n2"))
        XCTAssertNil(lab.launch, "nor on 'not known'")
        lab.temper(["supervisor": false])
        XCTAssertTrue(launch("n3"))
        XCTAssertEqual(lab.launch?.nonce, "n3")
        XCTAssertNotNil(lab.launch?.unique, "the daemon's unique id is stored with the launch")
    }

    // MARK: 6 — another assistant's work is not the dead daemon's

    /// Real processes: an assistant started from the hosted one's menu (an intermediate, a supervisor, its member)
    /// is in the middle of a task when the hosted daemon dies. The sweep ends what the dead daemon started for
    /// itself when its marker can be read, and the other assistant's task goes on.
    func testAnotherAssistantStartedFromTheHostedMenuKeepsItsTaskThroughTheSweep() throws {
        let hidden = try XCTUnwrap(TestMachine.applesProgramsHideTheirEnvironment)
        lab.temper(["helper": true, "extra_assistant": true])
        _ = on()
        let first = lab.launch!
        func pid(_ name: String) -> Int32? {
            (try? String(contentsOf: lab.data.url.appendingPathComponent(name), encoding: .utf8)).flatMap { Int32($0) }
        }
        let appears = Date().addingTimeInterval(15)
        while pid("extra-task.pid") == nil, Date() < appears { usleep(100_000) }
        let supervisor = try XCTUnwrap(pid("extra-supervisor.pid")), member = try XCTUnwrap(pid("extra-member.pid")), task = try XCTUnwrap(pid("extra-task.pid"))
        let helper = try XCTUnwrap(pid("helper.pid")), apple = try XCTUnwrap(pid("helper-apple.pid"))
        // What the case is made of.
        XCTAssertNotNil(Proc.environment(of: supervisor))
        XCTAssertNil(Proc.environment(of: supervisor)?["BRIGLIA_HOST_NONCE"], "it was started without the host variables")
        XCTAssertEqual(Proc.environment(of: member)?["BRIGLIA_SUPERVISED"], "1")
        if hidden {
            XCTAssertNil(Proc.environment(of: task))
            XCTAssertNil(Proc.environment(of: apple))
        } else {
            XCTAssertEqual(Proc.environment(of: task)?["BRIGLIA_SUPERVISED"], "1")
            XCTAssertNil(Proc.environment(of: task)?["BRIGLIA_HOST_NONCE"])
            XCTAssertEqual(Proc.environment(of: apple)?["BRIGLIA_HOST_NONCE"], first.nonce)
        }
        XCTAssertEqual(Proc.unique(of: task)?.parent, Proc.unique(of: member)?.id)
        XCTAssertEqual(Proc.unique(of: apple)?.parent, first.unique, "the dead daemon's own program names the daemon")
        // None of the other assistant's processes carries the launch's marker in its own environment.
        let dead = Sweep.Launch(nonce: first.nonce, daemon: first.process, unique: first.unique, briglia: Driver.resolved(lab.executable))
        for other in [supervisor, member, task] { XCTAssertNotEqual(Sweep.mark(other, dead, .real), .ours, "pid \(other)") }
        XCTAssertEqual(Sweep.mark(task, dead, .real), hidden ? .notExaminable : .notOurs)
        XCTAssertEqual(Sweep.mark(apple, dead, .real), hidden ? .notExaminable : .ours)
        XCTAssertEqual(Sweep.mark(helper, dead, .real), .ours, "the dead daemon's own readable helper does")
        lab.temper(["helper": false, "extra_assistant": false])
        let log = lab.data.url.appendingPathComponent("extra-task.log").path
        func lines() -> Int { ((try? FileManager.default.attributesOfItem(atPath: log))?[.size] as? Int) ?? 0 }

        kill(first.process!.pid, SIGKILL)
        let back = lab.until("a new child after the crash", 25) { $0.view == "running" && self.lab.launch?.nonce != first.nonce }
        XCTAssertTrue(back.ownerIsOwnChild)
        // Only helpers whose own environment identifies this launch are gone.
        XCTAssertNil(Proc.identity(of: helper))
        if hidden {
            XCTAssertNotNil(Proc.identity(of: apple))
        } else {
            XCTAssertNil(Proc.identity(of: apple))
        }
        // The other assistant, all of it, is alive, and its task still makes progress.
        for other in [supervisor, member, task] { XCTAssertNotNil(Proc.identity(of: other), "pid \(other)") }
        let before = lines()
        usleep(900_000)
        XCTAssertGreaterThan(lines(), before, "the task goes on")
    }

    // MARK: 13 — the lease

    func testALeaseThatCannotBeLookedAtIsNotFree() {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        let lease = lab.data.lease.path
        FileManager.default.createFile(atPath: lease, contents: Data("1 chat\n".utf8))
        chmod(lease, 0)
        defer { chmod(lease, 0o600) }
        let seen = lab.tick()
        XCTAssertTrue(seen.leaseNotKnown)
        XCTAssertEqual(seen.view, "not_known", "neither on nor off is claimed")
        let refused = lab.ask(.start)
        XCTAssertEqual(refused.code, "refused")
        XCTAssertEqual(refused.refusal, "not_known")
        XCTAssertEqual(lab.intent, .absent)
    }

    func testOffIsNotClaimedWhileSomeoneHoldsTheLease() {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        let holder = Lease.take(lab.data)
        XCTAssertNotNil(holder)
        XCTAssertEqual(lab.tick().view, "one_moment")
        XCTAssertEqual(lab.ask(.start).refusal, "one_moment")
        holder?.unlock()
        XCTAssertEqual(lab.tick().view, "off")
    }

    // MARK: 10 and row 12 — the socket's own answers

    func testTheSettingsLinkComesWithTheAck() throws {
        lab.adopt()
        try lab.startOutside()
        lab.until("the Terminal Briglia answers") { $0.owner != nil }
        XCTAssertEqual(MenuLink.ask(on: lab.data.socket)?.absoluteString, "http://127.0.0.1:49999/menu?token=standin")
        // Only a loopback http link is ever returned.
        for bad in ["https://briglia.dev/menu", "http://198.51.100.5:8080/menu", "file:///etc/passwd", "not a link"] {
            lab.temper(["menu_url": bad])
            XCTAssertNil(MenuLink.ask(on: lab.data.socket), bad)
        }
        lab.temper(["menu_url": "http://localhost:5000/x", "menu_fails": true])
        XCTAssertNil(MenuLink.ask(on: lab.data.socket, limit: 2), "a refusal is an answer, not a wait")
    }

    func testABrigliaThatDoesNotKnowTheQuestionIsSaidToBeRunning() throws {
        lab.temper(["outdated": true])
        lab.adopt()
        try lab.startOutside()
        let seen = lab.until("an older Briglia") { $0.ownerOutdated }
        XCTAssertNil(seen.owner)
        XCTAssertTrue(seen.leaseHeld)
        XCTAssertEqual(seen.view, "one_moment", "never off, never started over it")
        XCTAssertEqual(lab.ask(.start).code, "refused")
    }

    // MARK: 11 — what an operation ended with, and which operation

    func testARefusedFirstStartIsAnsweredWithItsReason() {
        // Adopted, consent and permissions given, and no phone, no Telegram.
        lab.adopt()
        let reply = lab.ask(.start)
        XCTAssertEqual(reply.code, "refused", "not 'recorded': the user must see why nothing started")
        XCTAssertEqual(reply.refusal, "needs")
        XCTAssertEqual(reply.refusalDetail, "channel")
        XCTAssertEqual(reply.snapshot?.outcome?.kind, "start")
        XCTAssertEqual(lab.pending, .absent)
        XCTAssertEqual(lab.intent, .absent)
        XCTAssertNil(lab.launch)
    }

    func testABusyMoveIsRememberedAsAMoveOfThatBriglia() throws {
        lab.temper(["telegram_bot": "@b", "task_active": true])
        lab.adopt()
        let terminal = try lab.startOutside()
        let seen = lab.until("another owner") { $0.view == "another_owner" }
        let instance = seen.owner!.instanceID
        lab.ask(.beginMove(instance: instance, whenIdle: false))
        let after = lab.until("the busy refusal") { $0.outcome?.view == "busy_ask" }
        XCTAssertEqual(after.outcome?.kind, "move", "the question that follows is about the move, not about turning off")
        XCTAssertEqual(after.outcome?.targetInstance, instance)
        XCTAssertEqual(after.outcome?.targetOwned, false)
        XCTAssertNil(after.pending)
        // It stays, whatever the view says on later passes.
        for _ in 0..<3 { lab.tick() }
        XCTAssertEqual(lab.tick().outcome?.kind, "move")
        XCTAssertTrue(terminal.isRunning)
        XCTAssertEqual(lab.intent, .absent)
    }

    // MARK: 4 — a stop whose generation the CLI cannot store

    func testAConditionalOffThatCannotBeStoredAsksAndAConfirmedOneGoesOn() {
        let running = on()
        let child = lab.launch!.process!
        let instance = running.owner!.instanceID
        lab.temper(["intent_write_fails": true])
        lab.ask(.stop(instance: instance, confirmed: false))
        let asked = lab.until("could not save") { $0.outcome?.view == "could_not_save" }
        XCTAssertEqual(asked.outcome?.kind, "stop")
        XCTAssertEqual(asked.outcome?.condition, "idle")
        XCTAssertTrue(Proc.state(of: child).isAlive, "refused: nothing was accepted")
        XCTAssertEqual(lab.intent.value?.desired, .running)
        // The user confirms: the starter stores `stopped` itself, the CLI still cannot store its own
        // generation and refuses, and the Stop goes on by the forced path.
        lab.ask(.stop(instance: instance, confirmed: true))
        let off = lab.until("off", 30) { $0.view == "off" && $0.pending == nil }
        XCTAssertEqual(off.desired, "stopped")
        XCTAssertEqual(lab.intent.value?.writer, "starter")
        XCTAssertEqual(Proc.state(of: child), .gone)
    }

    // MARK: 8 — the tool folders

    func testAHandOverDoesNotGoOnWhenTheToolFoldersCannotBeKept() throws {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        let terminal = try lab.startOutside()
        let seen = lab.until("another owner") { $0.view == "another_owner" }
        // The stored folders cannot be read: nothing is put in their place, and the Briglia in Terminal is not asked to leave.
        let file = lab.config.paths.toolFolders
        try Data("not json".utf8).write(to: file)
        lab.ask(.beginMove(instance: seen.owner!.instanceID, whenIdle: false))
        for _ in 0..<5 { lab.tick() }
        XCTAssertTrue(terminal.isRunning)
        XCTAssertEqual(lab.tick().lastError, "tool_folders")
        XCTAssertEqual(try Data(contentsOf: file), Data("not json".utf8))
        let shell = lab.ask(.readShellPath)
        XCTAssertEqual(shell.code, "error")
        XCTAssertEqual(shell.refusal, "tool_folders")
        XCTAssertEqual(try Data(contentsOf: file), Data("not json".utf8), "an unreadable record is never replaced by a new reading")
        // Readable again: the move goes on, with what the Briglia in Terminal used.
        try FileManager.default.removeItem(at: file)
        let moved = lab.until("running in the background", 25) { $0.view == "running" && $0.pending == nil }
        XCTAssertTrue(moved.ownerIsOwnChild)
        XCTAssertEqual(JSONFile.read(ToolFolders.self, at: file).value?.ran.from, "live")
    }

    func testAnUnreadableFolderRecordLaunchesNothing() throws {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        try Data("not json".utf8).write(to: lab.config.paths.toolFolders)
        lab.ask(.start)
        for _ in 0..<4 { lab.tick() }
        XCTAssertNil(lab.launch?.process, "nothing is spawned with a guessed PATH")
        XCTAssertEqual(lab.tick().lastError, "tool_folders")
        // The launch itself refuses too, whoever asks for it.
        guard case .write(let intent) = IntentFile.write(lab.data, desired: .running, operation: "earlier", expectedCounter: nil, now: 1) else { return XCTFail("the intent") }
        let launched = lab.driver.queue.sync {
            (lab.driver.execute(.launch(purpose: .ordinary, op: nil, nonce: "n1", intentCounter: intent.counter, crashes: [])), lab.launch)
        }
        XCTAssertFalse(launched.0)
        XCTAssertNil(launched.1?.process)
    }

    // MARK: 9 — the starter being told to end

    func testAStarterThatWasToldToEndLaunchesNothingMore() {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        _ = IntentFile.write(lab.data, desired: .running, operation: "earlier", expectedCounter: nil, now: 1)
        lab.driver.beginShutdown()
        XCTAssertTrue(lab.driver.terminating)
        for _ in 0..<3 { lab.driver.queue.sync { lab.driver.tick() } }
        XCTAssertNil(lab.launch, "a pass after the signal does nothing")
        XCTAssertEqual(lab.ask(.start).refusal, "shutting_down")
        // The control: a new starter over the same records does launch.
        lab.newStarter()
        XCTAssertTrue(lab.until("running", 20) { $0.view == "running" }.ownerIsOwnChild)
    }

    func testTheSignalReachesTheChildAtOnceAndNotOnlyAfterThePass() {
        _ = on()
        let child = lab.launch!.process!
        // From another thread, while the driver's queue is held by something slow.
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        lab.driver.queue.async { held.signal(); release.wait() }
        held.wait()
        lab.driver.beginShutdown()
        XCTAssertTrue(Proc.waitGone(child, seconds: 10), "the child got its SIGTERM although the queue was busy")
        release.signal()
        lab.driver.queue.sync {}
        XCTAssertEqual(lab.intent.value?.desired, .running, "a shutdown writes nothing to the intent")
    }

    // MARK: 16 — the stand-in's AgentMail answers, as the app reads them

    func testAMailChangeThatWaitsIsNotShownAsDone() {
        lab.adopt()
        XCTAssertEqual(setupAPI("apply", ["email_calendar": ["provider": "agentmail", "api_key": "am_lab_fixture_key_9Zq4", "install_cli": true], "accept_pending": true])?["ok"] as? Bool, true)
        XCTAssertEqual((setupAPI("discover", [:])?["email"] as? [String: Any])?["agentmail_key_last4"] as? String, "9Zq4")
        // A removal while a task runs waits: the answer says so, and the key is still what is in use.
        lab.temper(["task_active": true])
        let busy = setupAPI("apply", ["email_calendar": ["provider": "none", "remove_credentials": true]])
        XCTAssertEqual(busy?["ok"] as? Bool, false, "without accept_pending a busy assistant refuses, and nothing changed")
        let waiting = setupAPI("apply", ["email_calendar": ["provider": "none", "remove_credentials": true], "accept_pending": true])
        XCTAssertEqual(waiting?["state"] as? String, "pending")
        let still = (try? JSONSerialization.jsonObject(with: Data(contentsOf: lab.data.url.appendingPathComponent("fake.json")))) as? [String: Any]
        XCTAssertEqual(still?["agentmail_key_last4"] as? String, "9Zq4")
        // Idle: it is applied.
        lab.temper(["task_active": false])
        XCTAssertTrue((setupAPI("discover", [:])?["email"] as? [String: Any])?["agentmail_key_last4"] is NSNull)
        // A key saved while AgentMail could not be reached for the second check: saved, with the CLI's warning.
        lab.temper(["agentmail_unreachable_at_apply": true])
        let unchecked = setupAPI("apply", ["email_calendar": ["provider": "agentmail", "api_key": "am_lab_fixture_key_1234", "install_cli": true], "accept_pending": true])
        XCTAssertEqual(unchecked?["ok"] as? Bool, true)
        XCTAssertEqual((unchecked?["warnings"] as? [String])?.first?.hasPrefix("agentmail: could not"), true)
    }
}
