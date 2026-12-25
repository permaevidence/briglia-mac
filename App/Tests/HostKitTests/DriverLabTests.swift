import XCTest
import Darwin
@testable import HostKit
import StarterCore

/// The starter's engine against real processes: the stand-in CLI spawned
/// suspended, resumed, answering on its socket, deciding `quit`, exiting.
final class DriverLabTests: LabCase {
    func on() -> Snapshot {
        lab.temper(["telegram_bot": "@bree_bot"])
        lab.adopt()
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        return lab.until("running") { $0.view == "running" && $0.pending == nil }
    }

    func testAdoptionLaunchesNothingAndWritesNoIntent() {
        lab.adopt()
        for _ in 0..<5 { lab.tick() }
        XCTAssertNil(lab.launch)
        XCTAssertEqual(lab.intent, .absent)
        XCTAssertEqual(lab.adoption?.dataRoot, lab.data.url.path, "the data root is what the adopted Briglia itself reports")
        XCTAssertEqual(lab.tick().view, "off")
    }

    func testStoredFactsKeepTheirReadTimeAcrossPassesUntilRediscovery() throws {
        lab.adopt()
        let first = lab.tick()
        let readAt = try XCTUnwrap(first.storedAt)
        let cached = lab.tick()
        XCTAssertNotEqual(cached.pass, first.pass)
        XCTAssertEqual(cached.stored, first.stored)
        XCTAssertEqual(cached.storedAt, readAt)

        let adoption = try XCTUnwrap(lab.adoption)
        let driver = lab.driver
        driver.queue.sync { _ = driver.discover(adoption, fresh: true) }
        let refreshed = lab.tick()
        XCTAssertNotEqual(try XCTUnwrap(refreshed.storedAt), readAt)
        let reply = HostReply(code: "ok", snapshot: refreshed)
        XCTAssertEqual(HostXPCCodec.decodeReply(HostXPCCodec.encode(reply))?.snapshot?.storedAt, refreshed.storedAt)
    }

    func testOwnerObservationTimeBelongsToTheReadAcrossCachedReplies() throws {
        let running = on()
        let first = try XCTUnwrap(running.ownerObservedAt)
        let cached = lab.driver.snapshot()
        XCTAssertEqual(cached.pass, running.pass)
        XCTAssertEqual(cached.ownerObservedAt, first)
        let reply = HostReply(code: "ok", snapshot: cached)
        XCTAssertEqual(HostXPCCodec.decodeReply(HostXPCCodec.encode(reply))?.snapshot?.ownerObservedAt, first)
        let fresh = lab.tick()
        XCTAssertGreaterThan(try XCTUnwrap(fresh.ownerObservedAt), first)
    }

    func testOnThenOff() {
        let running = on()
        XCTAssertTrue(running.ownerIsOwnChild)
        XCTAssertEqual(running.desired, "running")
        XCTAssertEqual(lab.adoption?.hostedEstablished, true)
        XCTAssertEqual(running.owner?.display.assistantName, "Bree")
        let child = lab.launch!.process!
        // The child got exactly the environment of the design: the host context, a PATH that starts with its own folder.
        let env = Proc.environment(of: child.pid)!
        XCTAssertEqual(env["BRIGLIA_HOST"], "mac-app/1")
        XCTAssertEqual(env["BRIGLIA_HOST_NONCE"], lab.launch!.nonce)
        XCTAssertTrue(env["PATH"]!.hasPrefix((lab.executable as NSString).deletingLastPathComponent + ":"))
        XCTAssertEqual(env["BRIGLIA_HOST_FEATURES"], "unified_updates,host_api_max=1")
        XCTAssertEqual(Set(env.keys), ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "PATH", "BRIGLIA_HOST", "BRIGLIA_HOST_NONCE", "BRIGLIA_HOST_FEATURES", "XDG_DATA_HOME", "XDG_CONFIG_HOME"])

        XCTAssertEqual(lab.ask(.stop(instance: running.owner!.instanceID, confirmed: false)).code, "recorded")
        let off = lab.until("off") { $0.view == "off" && $0.pending == nil }
        XCTAssertEqual(off.desired, "stopped")
        XCTAssertEqual(Proc.state(of: child), .gone)
        XCTAssertEqual(lab.launch?.swept, true)
        XCTAssertEqual(lab.intent.value?.writer, "cli", "the CLI accepted the conditional stop and wrote the intent itself")
        for _ in 0..<5 { lab.tick() }
        XCTAssertEqual(lab.launch?.process, child, "nothing is launched afterwards")
    }

    func testANewStarterFindsItsChildRunningAndSpawnsNoOther() {
        _ = on()
        let child = lab.launch!.process!
        lab.newStarter()
        let again = lab.until("running under the new starter") { $0.view == "running" }
        XCTAssertTrue(again.ownerIsOwnChild)
        XCTAssertEqual(lab.launch?.process, child)
    }

    func testACrashIsSweptAndTheChildComesBack() throws {
        let hidden = try XCTUnwrap(TestMachine.applesProgramsHideTheirEnvironment)
        lab.temper(["helper": true])
        _ = on()
        let first = lab.launch!
        let helper = Int32(try! String(contentsOf: lab.data.url.appendingPathComponent("helper.pid")))!
        let apple = Int32(try! String(contentsOf: lab.data.url.appendingPathComponent("helper-apple.pid")))!
        XCTAssertNotNil(Proc.identity(of: helper))
        XCTAssertEqual(Proc.environment(of: helper)?["BRIGLIA_HOST_NONCE"], first.nonce)
        if hidden {
            XCTAssertNil(Proc.environment(of: apple))
        } else {
            XCTAssertEqual(Proc.environment(of: apple)?["BRIGLIA_HOST_NONCE"], first.nonce)
        }
        XCTAssertNotNil(Proc.unique(of: apple), "the unique id of the parent that started it can be read")
        XCTAssertNotNil(first.unique, "the daemon's own unique id was stored when it was spawned")
        XCTAssertEqual(Proc.unique(of: apple)?.parent, first.unique)
        // An unrelated process of the same user, without the nonce, in its own session.
        let bystander = Process()
        bystander.executableURL = URL(fileURLWithPath: "/bin/sleep")
        bystander.arguments = ["600"]
        try! bystander.run()
        defer { bystander.terminate() }
        lab.temper(["helper": false])

        kill(first.process!.pid, SIGKILL)
        let back = lab.until("a new child after the crash", 20) { $0.view == "running" && self.lab.launch?.nonce != first.nonce }
        XCTAssertTrue(back.ownerIsOwnChild)
        XCTAssertNil(Proc.identity(of: helper), "what the dead daemon started was ended before the new one")
        XCTAssertTrue(bystander.isRunning, "a process that does not descend from the dead daemon is never signalled")
        if hidden {
            XCTAssertNotNil(Proc.identity(of: apple))
            XCTAssertEqual(lab.tick().sweepNotExamined, 1, "left alone, and counted")
        } else {
            XCTAssertNil(Proc.identity(of: apple), "its own marker identifies it")
            XCTAssertEqual(lab.tick().sweepNotExamined, 0)
        }
        XCTAssertEqual(lab.launch?.crashes.count, 1)
        XCTAssertEqual(lab.launch?.intentCounter, first.intentCounter, "a retry stays in the generation")
    }

    func testOffWithEveryReplyLost() {
        let running = on()
        lab.temper(["drop_replies": true])
        lab.ask(.stop(instance: running.owner!.instanceID, confirmed: false))
        let off = lab.until("off") { $0.view == "off" && $0.pending == nil }
        XCTAssertEqual(off.desired, "stopped")
    }

    func testBusyAsksAndWritesNothingThenConfirmedTurnsOff() {
        let running = on()
        lab.temper(["task_active": true])
        lab.ask(.stop(instance: running.owner!.instanceID, confirmed: false))
        let asked = lab.until("the question") { $0.view == "busy_ask" }
        XCTAssertNil(asked.pending)
        XCTAssertEqual(lab.intent.value?.desired, .running)
        lab.newStarter()                                        // a starter restart while the question is on screen
        XCTAssertEqual(lab.until("still running") { $0.view == "running" }.desired, "running")
        lab.ask(.stop(instance: running.owner!.instanceID, confirmed: true))
        XCTAssertEqual(lab.until("off") { $0.view == "off" && $0.pending == nil }.desired, "stopped")
        XCTAssertEqual(lab.intent.value?.writer, "cli")
    }

    func testOffBeforeReadyUsesTheForcedPathOnlyAfterStoppedIsStored() {
        lab.temper(["telegram_bot": "@b", "never_ready": true, "ignore_sigterm": true])
        lab.adopt()
        lab.ask(.start)
        lab.until("a child that is not ready") { $0.view == "starting" && self.lab.launch?.phase == .running }
        let child = lab.launch!.process!
        XCTAssertEqual(lab.ask(.stop(instance: nil, confirmed: false)).code, "recorded")
        let off = lab.until("off", 20) { $0.view == "off" && $0.pending == nil }
        XCTAssertEqual(off.desired, "stopped")
        XCTAssertEqual(lab.intent.value?.writer, "starter")
        XCTAssertEqual(Proc.state(of: child), .gone, "SIGTERM was ignored; the group was killed after the limit")
    }

    func testTheWindowLearnsThatASilentBrigliaHadBeenRunning() {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        _ = IntentFile.write(lab.data, desired: .running, operation: "earlier", expectedCounter: nil, now: 1)
        var held = LaunchRecord(nonce: "nonce-held", phase: .ended, intentCounter: lab.intent.value!.counter, swept: true, hold: .notReady)
        held.answered = true
        JSONFile.write(held, to: lab.config.paths.launch)
        XCTAssertEqual(lab.until("the hold") { $0.viewDetail == "not_ready" }.launch?.answered, true)
    }

    func testASuspendedChildOfADeadStarterNeverRuns() {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        // An earlier starter spawned the child suspended, recorded it and died before the resume.
        _ = IntentFile.write(lab.data, desired: .running, operation: "earlier", expectedCounter: nil, now: 1)
        let env = lab.driver.queue.sync { lab.driver.environment(for: lab.adoption!, nonce: "nonce-earlier") }
        guard case .success(let child) = Spawn.suspended(executable: lab.executable, arguments: ["daemon"], environment: env,
                                                         output: lab.config.paths.childLog) else { return XCTFail() }
        JSONFile.write(LaunchRecord(nonce: "nonce-earlier", phase: .spawned, process: child, intentCounter: 1), to: lab.config.paths.launch)
        XCTAssertEqual(Proc.state(of: child), .alive(stopped: true))
        lab.tick()
        XCTAssertEqual(Proc.state(of: child), .gone)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lab.data.socket.path), "it never ran one instruction")
        // Whether to launch is then decided afresh: the intent says running, so a new child starts.
        let running = lab.until("a fresh child") { $0.view == "running" }
        XCTAssertNotEqual(lab.launch?.process, child)
        XCTAssertTrue(running.ownerIsOwnChild)
    }

    func testASpawnThatWasNeverRecordedIsFoundByItsNonceAndKilled() {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        let env = lab.driver.queue.sync { lab.driver.environment(for: lab.adoption!, nonce: "nonce-lost") }
        guard case .success(let child) = Spawn.suspended(executable: lab.executable, arguments: ["daemon"], environment: env,
                                                         output: lab.config.paths.childLog) else { return XCTFail() }
        JSONFile.write(LaunchRecord(nonce: "nonce-lost", phase: .launching, intentCounter: 0), to: lab.config.paths.launch)
        lab.tick()
        XCTAssertEqual(Proc.state(of: child), .gone)
        XCTAssertEqual(lab.launch?.phase, .ended)
        XCTAssertEqual(lab.launch?.neverRan, true)
    }

    func testAnotherOwnerIsLeftAloneAndOffAsksIt() throws {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        let terminal = try lab.startOutside()
        lab.until("the Terminal Briglia answers") { $0.owner != nil }
        _ = IntentFile.write(lab.data, desired: .running, operation: "earlier", expectedCounter: nil, now: 1)
        let seen = lab.until("another owner") { $0.view == "another_owner" }
        XCTAssertEqual(seen.owner?.ownerKind, "terminal_chat")
        XCTAssertFalse(seen.ownerIsOwnChild)
        XCTAssertNil(lab.launch, "nothing is launched while another Briglia answers, whatever the intent says")

        lab.ask(.stop(instance: seen.owner!.instanceID, confirmed: false))
        let off = lab.until("off") { $0.view == "off" && $0.pending == nil }
        terminal.waitUntilExit()
        XCTAssertEqual(terminal.terminationStatus, 0, "it quit by its own graceful path; no signal was sent")
        XCTAssertEqual(off.desired, "stopped", "recorded once the Off had taken effect, so Briglia does not come back")
        XCTAssertEqual(lab.intent.value?.writer, "starter")
        for _ in 0..<5 { lab.tick() }
        XCTAssertNil(lab.launch)
    }

    func testTheMoveKeepsTheToolFolders() throws {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        let terminal = try lab.startOutside(path: "/custom/tools:/usr/bin:/bin:relative:/custom/tools")
        let seen = lab.until("another owner") { $0.view == "another_owner" }
        XCTAssertEqual(lab.ask(.beginMove(instance: seen.owner!.instanceID, whenIdle: false)).code, "recorded")
        let moved = lab.until("running in the background", 20) { $0.view == "running" && $0.pending == nil }
        XCTAssertTrue(moved.ownerIsOwnChild)
        XCTAssertFalse(terminal.isRunning)
        XCTAssertEqual(lab.adoption?.hostedEstablished, true)
        let folders = JSONFile.read(ToolFolders.self, at: lab.config.paths.toolFolders).value
        XCTAssertEqual(folders?.ran.from, "live")
        XCTAssertEqual(folders?.ran.entries.map(\.p), ["/custom/tools", "/usr/bin", "/bin"])
        XCTAssertEqual(folders?.dropped, 1, "only the number of dropped entries is stored")
        let path = Proc.environment(of: lab.launch!.process!.pid)!["PATH"]!
        XCTAssertTrue(path.contains(":/custom/tools:"), path)
    }

    func testTheMoveWaitsForAnIdleBriglia() throws {
        lab.temper(["telegram_bot": "@b", "task_active": true])
        lab.adopt()
        try lab.startOutside()
        let seen = lab.until("another owner") { $0.view == "another_owner" }
        lab.ask(.beginMove(instance: seen.owner!.instanceID, whenIdle: true))
        let waiting = lab.until("waiting for idle") { $0.view == "waiting_idle" }
        XCTAssertEqual(waiting.pending?.kind, "move")
        lab.temper(["task_active": false])
        XCTAssertTrue(lab.until("moved", 25) { $0.view == "running" && $0.pending == nil }.ownerIsOwnChild)
    }

    func testRestartAndStarterShutdown() {
        let running = on()
        let first = lab.launch!.process!
        XCTAssertEqual(lab.ask(.beginRestart(instance: running.owner!.instanceID, whenIdle: false)).code, "recorded")
        lab.until("restarted", 20) { $0.view == "running" && $0.pending == nil && self.lab.launch?.process != first }
        let second = lab.launch!.process!
        // launchd ends the starter: the child is asked to end, the intent and the records stay.
        lab.driver.queue.sync { lab.driver.shutDown(wait: 5) }
        XCTAssertEqual(Proc.state(of: second), .gone)
        XCTAssertEqual(lab.intent.value?.desired, .running)
        XCTAssertEqual(lab.ask(.start).refusal, "shutting_down")
        // The next starter continues from the records: the exit record says `signal`, so it launches.
        lab.newStarter()
        lab.until("running again after the login", 20) { $0.view == "running" && self.lab.launch?.process != second }
    }

    func testUnreadableRecordsStopEverything() {
        _ = on()
        let child = lab.launch!.process!
        try! Data("{ not json".utf8).write(to: lab.config.paths.pending)
        let s = lab.tick()
        XCTAssertEqual(s.view, "needs_attention")
        XCTAssertFalse(s.recordsReadable)
        XCTAssertEqual(lab.ask(.stop(instance: nil, confirmed: true)).refusal, "needs_attention")
        XCTAssertTrue(Proc.state(of: child).isAlive, "nothing is launched or ended on unreadable records")
        try! FileManager.default.removeItem(at: lab.config.paths.pending)
        XCTAssertEqual(lab.until("readable again") { $0.view == "running" }.recordsReadable, true)
    }

    func testAnExecutableThatBreaksTheRulesIsNeverRun() {
        lab.temper(["telegram_bot": "@b"])
        lab.adopt()
        chmod((lab.executable as NSString).deletingLastPathComponent, 0o777)
        usleep(2_100_000)                                        // past the stored answer of the last discover
        lab.ask(.start)
        for _ in 0..<4 { lab.tick() }
        XCTAssertNil(lab.launch?.process)
        XCTAssertEqual(lab.driver.snapshot().lastError, "executable:writable_by_others")
        XCTAssertEqual(lab.intent, .absent, "it was not even asked for its stored facts, so nothing was decided")
        // With an intent that already says running (an install that worked yesterday), the launch itself refuses.
        _ = IntentFile.write(lab.data, desired: .running, operation: "yesterday", expectedCounter: nil, now: 1)
        for _ in 0..<4 { lab.tick() }
        XCTAssertNil(lab.launch?.process)
        XCTAssertEqual(lab.driver.snapshot().lastError, "executable:writable_by_others")
        chmod((lab.executable as NSString).deletingLastPathComponent, 0o700)
        lab.until("launched once the folder is the user's alone") { $0.view == "running" }
        XCTAssertNil(lab.driver.snapshot().lastError)
    }
}

extension DriverLabTests {
    func testFailedPromotionRemainsUnconfirmedAcrossPassesAndStarterRestart() throws {
        lab.adopt(permissions: "less")
        let promote = HostRequest.setPermissionsFor("full", adoption: AdoptionDigest.of(lab.executable))
        var flushes = 0
        let failFlush: (URL) -> Bool = { _ in flushes += 1; return false }
        lab.driver.queue.sync { lab.driver.flushAccessFolder = failFlush }
        XCTAssertEqual(lab.ask(promote).refusal, "could_not_save")
        XCTAssertEqual(lab.adoption?.permissionsPassed, "full", "the rename succeeded")
        let path = lab.config.paths.adoption.path
        let file = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int)
        XCTAssertEqual(lab.tick().adoption?.unconfirmedPromotionFrom, "less")
        let reply = try XCTUnwrap(HostXPCCodec.decodeReply(HostXPCCodec.encode(lab.ask(.snapshot))))
        XCTAssertEqual(reply.snapshot?.adoption?.permissionsPassed, "full")
        XCTAssertEqual(reply.snapshot?.adoption?.unconfirmedPromotionFrom, "less")
        XCTAssertEqual(flushes, 1)

        lab.newStarter()
        lab.driver.queue.sync { lab.driver.flushAccessFolder = failFlush }
        XCTAssertEqual(lab.tick().adoption?.unconfirmedPromotionFrom, "less")
        XCTAssertEqual(lab.tick().adoption?.unconfirmedPromotionFrom, "less")
        XCTAssertEqual(flushes, 2, "one confirmation attempt on restart")
        XCTAssertEqual(lab.ask(.setPermissionsFor("full", adoption: AdoptionDigest.of("/other"))).refusal, "stale")
        XCTAssertEqual(flushes, 2, "confirmation still requires the bound installation")
        XCTAssertEqual(lab.ask(promote).refusal, "could_not_save")
        XCTAssertEqual(flushes, 3)
        XCTAssertEqual(lab.tick().adoption?.unconfirmedPromotionFrom, "less")

        lab.driver.queue.sync { lab.driver.flushAccessFolder = JSONFile.syncFolder }
        let saved = lab.ask(promote)
        XCTAssertEqual(saved.code, "ok")
        XCTAssertEqual(saved.snapshot?.adoption?.permissionsPassed, "full")
        XCTAssertNil(saved.snapshot?.adoption?.unconfirmedPromotionFrom)
        XCTAssertNil(lab.tick().adoption?.unconfirmedPromotionFrom)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int, file,
                       "confirmation never replaces the readable file")
    }

    /// B2a round 4, finding 2: the permissions decision names (by digest) the install it was made for; the starter
    /// refuses it for a record naming another one, and writes nothing.
    func testAPermissionsDecisionForAnotherInstallIsRefused() {
        lab.adopt(permissions: nil)
        let other = AdoptionDigest.of("/Users/someone/.local/bin/briglia")
        let refused = lab.ask(.setPermissionsFor("full", adoption: other))
        XCTAssertEqual(refused.code, "refused")
        XCTAssertEqual(refused.refusal, "stale")
        XCTAssertNil(lab.adoption?.permissionsPassed, "nothing written")
        let mine = AdoptionDigest.of(lab.adoption?.executable ?? "")
        XCTAssertEqual(lab.ask(.setPermissionsFor("full", adoption: mine)).code, "ok")
        XCTAssertEqual(lab.adoption?.permissionsPassed, "full")
        XCTAssertFalse(HostRequest.setPermissionsFor("full", adoption: "/etc/passwd").withinBounds, "never a path")
    }

    /// Round 5, finding 1: the bound decision is a call of its own. A starter of an earlier build, whose only permissions
    /// call ignored a digest, cannot decode it (so it writes nothing); and the earlier, unbound call is no call here.
    func testTheBoundDecisionIsACallAnEarlierStarterCannotDecode() throws {
        /// The earlier builds' calls, as their decoders knew them: the permissions call with an optional digest (`92a29c2d`;
        /// `0792d3e9` had it without one). Neither knows the bound call's name.
        enum EarlierRequest: Codable { case snapshot; case setPermissionsPassed(String, adoption: String? = nil) }
        let bound = HostXPCCodec.encode(HostRequest.setPermissionsFor("full", adoption: AdoptionDigest.of("/x")))
        XCTAssertThrowsError(try JSONDecoder().decode(EarlierRequest.self, from: bound), "an earlier starter refuses it unread")
        let unbound = try JSONEncoder().encode(EarlierRequest.setPermissionsPassed("full"))
        XCTAssertNil(HostXPCCodec.decodeRequest(unbound), "nor does this starter take a decision without its install")
        lab.adopt(permissions: nil)
        var answer: HostReply?
        HostService(driver: lab.driver, peerRequirement: nil).request(unbound) { answer = HostXPCCodec.decodeReply($0) }
        XCTAssertEqual(answer?.code, "error")
        XCTAssertEqual(answer?.refusal, "bad_request")
        XCTAssertNil(lab.adoption?.permissionsPassed, "nothing written")
    }
}
