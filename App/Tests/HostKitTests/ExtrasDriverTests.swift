import Darwin
import Foundation
import XCTest
import StarterCore
@testable import HostKit

/// Only Lab's private copy of FakeBriglia. The script runs on the driver's
/// queue and supplies replies to the real checked runner client.
final class ExtrasDriverTests: LabCase {
    final class Script: @unchecked Sendable {
        let main = "00000000-0000-0000-0000-000000000001"
        let work = "00000000-0000-0000-0000-000000000002"
        let instance = String(repeating: "3", count: 32)
        var calls: [RunnerAction] = []
        /// Without the looks that came after the first. When an answer takes too long on a slow Mac, the app looks once
        /// more. Everything else must be there exactly as often as it was asked for.
        var asked: [RunnerAction] { calls.enumerated().filter { $0.offset == 0 || $0.element != .status() }.map(\.element) }
        var active = false
        var parked = true
        var orphan = false
        var foreign = false
        /// Briglia's own runner, started from Terminal: "independent", or "leaving" once an Off has told it to end.
        var terminal: String?
        /// Work is open in a Terminal of its own.
        var elsewhere = false
        var lost = false
        var stale = false
        var staleChallenge = false
        /// What is answered, once each, when First is ready and the runner is asked for: "lost", or a refusal.
        var unclear: [String] = []
        /// Whether the program's fingerprint can be read just now.
        var pinWorks: () -> Bool = { true }
        /// The rules' time, where a test sets it.
        var time = Int(Date().timeIntervalSince1970)

        var facts: [String: Any] {
            var facts: [String: Any] = ["registry": true, "runner_api": 1, "main_generation": main,
                                        "has_extras": true, "supervisor": active || terminal != nil]
            if terminal != nil { facts["own_runner"] = true }
            return facts
        }

        func prepare(_ action: RunnerAction, in lab: Lab) {
            calls.append(action)
            var expected = ["action": action.verb]
            expected["instance"] = action.instance
            var state = active ? "running" : (orphan ? "unknown" : "absent")
            if foreign { state = "foreign" }
            let fromTerminal = terminal != nil
            if let now = terminal {
                state = now
                if action == .drain { (state, terminal) = ("leaving", "leaving") }
                else if now == "leaving" { (state, terminal) = ("absent", nil) }
            }
            switch action {
            case _ where fromTerminal: break
            case .status: break
            case .start:
                active = true
                state = "running"
            case .retry(let id, let profile, let generation):
                XCTAssertEqual(id, instance)
                expected["profile"] = profile
                expected["generation"] = generation
                parked = false
            case .stop(let id):
                XCTAssertEqual(id, instance)
                active = false
                state = "stopped"
            case .drain:
                XCTAssertTrue(orphan)
                orphan = false
                state = "stopped"
            }
            let child = elsewhere ? "elsewhere" : active ? (parked ? "parked" : "waiting") : (orphan ? "starting" : "stopped")
            let row: [String: Any] = ["profile": "work", "generation": work, "enabled": true, "state": child]
            let bare = foreign || state == "independent" || state == "leaving"
            var response: [String: Any] = ["state": state, "children": bare ? [] : [row]]
            if state == "running" { response["instance"] = instance }
            if stale { response["counter"] = 0 }
            if staleChallenge && action == .status(instance: instance) { response["main_generation"] = work }
            let answer: String? = action == .status(instance: instance) && !unclear.isEmpty ? unclear.removeFirst() : nil
            lab.temper(["runner_expected": expected, "runner_response": response, "runner_after": facts,
                        "runner_lost": lost || answer == "lost", "runner_error": answer == "lost" ? nil : answer])
        }
    }

    private let script = Script()
    private var empty: [String: Any] {
        ["registry": false, "supervisor": false, "runner_api": 1, "has_extras": false]
    }

    private func configure(_ facts: [String: Any], parent: Bool = true, pin: Bool = true) {
        lab.config.expectedDataRoot = lab.data.url.path
        lab.config.standardFolders = false
        lab.config.updaterConfigured = true
        lab.config.runnerParent = { parent }
        lab.config.runnerPin = { [script] in pin && script.pinWorks() ? UpdateIdentity.cdhash($0) : nil }
        lab.config.extraEnvironment["BRIGLIA_INSTANCE_ID"] = String(repeating: "7", count: 32)
        lab.newStarter()
        // The stand-in's discovery omits the capabilities array. Its live
        // host_status and the update receiver use the real capability flag.
        lab.driver.runnerCapabilities = { _ in ["unified_updates"] }
        lab.driver.beforeRunner = { [script, weak lab = self.lab] action in
            if let lab { script.prepare(action, in: lab) }
        }
        let updates: [String: Any] = ["generation": 4, "host_report_at": Int(Date().timeIntervalSince1970)]
        lab.temper(["runner_parent": Int(getpid()), "runner_facts": facts, "telegram_bot": "@standin",
                    "unified_updates": true, "updates": updates])
        lab.adopt()
    }

    private func start() throws -> ProcessIdentity {
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        _ = lab.until("managed primary", 120) { $0.view == "running" && $0.pending == nil && $0.updates?.managed == true }
        return try XCTUnwrap(lab.launch?.process)
    }

    private var calls: [RunnerAction] { lab.driver.queue.sync { script.calls } }
    private var asked: [RunnerAction] { lab.driver.queue.sync { script.asked } }

    func testOnWithoutRegistryThenFirstExtraRetryAndGlobalOff() throws {
        configure(empty)
        let primary = try start()
        let environment = try XCTUnwrap(Proc.environment(of: primary.pid))
        XCTAssertEqual(environment["BRIGLIA_HOST_FEATURES"], "unified_updates,host_api_max=1,runner_v1")
        XCTAssertTrue(calls.isEmpty)
        lab.driver.queue.sync {
            self.lab.temper(["runner_facts": self.script.facts])
        }
        let running = lab.until("first managed extra", 120) { $0.extras?.rows.first?.canRetry == true }
        XCTAssertEqual(asked, [.status(), .start])
        XCTAssertTrue(running.ownerIsOwnChild)
        XCTAssertEqual(running.extras?.ownedSupervisor, true)
        XCTAssertEqual(lab.launch?.process, primary)
        let revision = try XCTUnwrap(running.extras?.revision)
        let request = HostRequest.retryExtra(profile: "work", generation: script.work, revision: revision)
        XCTAssertEqual(lab.ask(.retryExtra(profile: "work", generation: script.main, revision: revision)).code, "refused")
        XCTAssertEqual(lab.ask(request).code, "recorded")
        XCTAssertEqual(lab.ask(request).code, "refused")
        let retried = lab.until("only work resumed", 120) { $0.extras?.rows.first?.state == "waiting" }
        XCTAssertEqual(calls.filter { $0.verb == "retry" }, [.retry(instance: script.instance, profile: "work", generation: script.work)])
        XCTAssertEqual(lab.launch?.process, primary)
        XCTAssertEqual(lab.ask(.stop(instance: retried.owner?.instanceID, confirmed: true)).code, "recorded")
        let off = lab.until("both down", 45) { $0.view == "off" && $0.extras?.state == .down }
        XCTAssertNil(off.owner)
        XCTAssertEqual(off.desired, "stopped")
        XCTAssertEqual(off.extras?.rows.first?.enabled, true)
        XCTAssertEqual(calls.filter { $0.verb == "stop" }, [.stop(instance: script.instance)])
        XCTAssertEqual(calls.filter { $0.verb == "start" }.count, 1)
        XCTAssertFalse(calls.contains(.drain))
    }

    func testNoAdvertisementWhenParentCannotManage() throws {
        configure(empty, parent: false)
        let primary = try start()
        XCTAssertEqual(Proc.environment(of: primary.pid)?["BRIGLIA_HOST_FEATURES"], "unified_updates,host_api_max=1")
        XCTAssertTrue(calls.isEmpty)
    }

    func testRunnerAPIWithoutUnifiedDiscoveryIsInsufficient() throws {
        configure(empty)
        lab.driver.queue.sync { self.lab.driver.runnerCapabilities = { _ in [] } }
        let primary = try start()
        XCTAssertEqual(Proc.environment(of: primary.pid)?["BRIGLIA_HOST_FEATURES"], "unified_updates,host_api_max=1")
        lab.temper(["runner_facts": script.facts])
        XCTAssertEqual(lab.tick().extras?.state, .unavailable)
        XCTAssertTrue(calls.isEmpty)
    }

    func testReplacementAdoptionCannotSpendPreviousOwnershipAfterRestart() throws {
        script.lost = true
        configure(script.facts)
        _ = IntentFile.write(lab.data, desired: .stopped, operation: "off", expectedCounter: 0, now: 1)
        _ = lab.until("interrupted stop", 120) { _ in !self.calls.isEmpty && self.lab.driver.queue.sync { !self.lab.driver.runnerInFlight } }
        try lab.driver.queue.sync {
            var replacement = try XCTUnwrap(self.lab.adoption)
            replacement.adoptionID = String(repeating: "5", count: 32)
            XCTAssertTrue(JSONFile.write(replacement, to: self.lab.config.paths.adoption))
        }
        lab.newStarter()
        lab.driver.beforeRunner = { _ in XCTFail("the new adoption has no authority over the old runner") }
        let blocked = lab.tick()
        XCTAssertEqual(blocked.extras?.state, .incomplete)
        XCTAssertNotEqual(blocked.view, "off")
        XCTAssertEqual(lab.intent.value?.counter, 1)
        XCTAssertNil(lab.launch)
    }

    func testNoLearnedPinFromDiscovery() throws {
        configure(script.facts, pin: false)
        let primary = try start()
        XCTAssertEqual(Proc.environment(of: primary.pid)?["BRIGLIA_HOST_FEATURES"], "unified_updates,host_api_max=1")
        XCTAssertTrue(calls.isEmpty)
        _ = IntentFile.cliStop(lab.data, requestID: "off", now: 3)
        _ = lab.until("primary gone", 35) { $0.owner == nil && $0.pending == nil && $0.launch?.phase == "ended" }
        XCTAssertNotEqual(lab.tick().view, "off")
        XCTAssertTrue(calls.isEmpty)
    }

    func testLegacyAndUnsupportedFactsNeverOptIn() throws {
        configure(["registry": false, "supervisor": false])
        let primary = try start()
        XCTAssertEqual(Proc.environment(of: primary.pid)?["BRIGLIA_HOST_FEATURES"], "unified_updates,host_api_max=1")
        lab.temper(["runner_facts": ["registry": true, "supervisor": false, "runner_api": 2] as [String: Any]])
        XCTAssertNil(lab.tick().extras)
        XCTAssertTrue(calls.isEmpty)
    }

    func testStartupOffDrainsOnlyAuthenticatedSurvivors() {
        script.orphan = true
        configure(script.facts)
        _ = IntentFile.write(lab.data, desired: .stopped, operation: "off", expectedCounter: 0, now: 1)
        let off = lab.until("drained", 120) { $0.view == "off" && $0.extras?.state == .down }
        XCTAssertEqual(asked, [.status(), .drain])
        XCTAssertEqual(off.intentCounter, 1)
        XCTAssertNil(lab.launch)
        let before = calls.count
        for _ in 0..<4 { XCTAssertEqual(lab.tick().view, "off") }
        XCTAssertEqual(calls.count, before)
    }

    func testLostAndStaleResultsCannotConfirmOffAndRetryReobserves() {
        script.lost = true
        configure(script.facts)
        _ = IntentFile.write(lab.data, desired: .stopped, operation: "off", expectedCounter: 0, now: 1)
        _ = lab.until("lost reply", 120) { _ in !self.calls.isEmpty && self.lab.driver.queue.sync { !self.lab.driver.runnerInFlight } }
        XCTAssertNotEqual(lab.tick().view, "off")
        lab.driver.queue.sync {
            self.script.lost = false
            self.script.stale = true
        }
        let failed = lab.until("bounded stop", 35) { $0.extras?.state == .incomplete }
        XCTAssertEqual(failed.view, "needs_attention")
        XCTAssertEqual(calls, [.status(), .status(), .status()])
        lab.driver.queue.sync { self.script.stale = false }
        _ = lab.ask(.retry)
        _ = lab.until("verified after retry", 120) { $0.extras?.state == .down && $0.view == "off" }
        XCTAssertGreaterThan(calls.count, 3)
        XCTAssertEqual(asked, [.status()], "it only looked")
    }

    func testOffReachesTheFirstAssistantAlthoughTheRunnerCannotBeChecked() throws {
        configure(script.facts)
        _ = try start()
        let on = lab.until("running", 120) { $0.extras?.rows.first?.canRetry == true }
        lab.driver.queue.sync {
            self.script.stale = true
            self.script.time = Int(Date().timeIntervalSince1970)
            self.lab.driver.clock = { [script] in script.time }
        }
        XCTAssertEqual(lab.ask(.stop(instance: on.owner?.instanceID, confirmed: true)).code, "recorded")
        // Two seconds go by at every pass while the request waits, more than enough for a forced end, which must not
        // come. Once it was accepted, the time stands still. How fast this Mac is makes no difference.
        _ = lab.until("the first one was asked", 180) {
            guard let phase = $0.pending?.phase, phase == "recorded" || phase == "sent" else { return true }
            self.lab.driver.queue.sync { self.script.time += 2 }
            return false
        }
        _ = lab.until("the first one is gone", 180) { $0.owner == nil && $0.launch?.phase == "ended" }
        XCTAssertEqual(JSONFile.read(ExitRecord.self, at: lab.data.exit).value?.reason, .stop, "it was asked, not ended by force")
        XCTAssertFalse(calls.contains { $0.verb == "stop" }, "before the others were looked at")
        lab.driver.queue.sync { self.script.stale = false }
        _ = lab.until("the others were looked at", 180) {
            if $0.extras?.state == .incomplete { _ = self.lab.ask(.retry) }
            return $0.view == "off" && $0.extras?.state == .down
        }
        XCTAssertEqual(calls.filter { $0.verb == "stop" }, [.stop(instance: script.instance)])
    }

    func testStartupProvesSameRunnerAgainBeforeResume() throws {
        script.active = true
        configure(script.facts)
        _ = IntentFile.write(lab.data, desired: .running, operation: "on", expectedCounter: 0, now: 1)
        let started = lab.until("launch beside verified runner", 35) { $0.ownerIsOwnChild && $0.extras?.rows.first?.canRetry == true }
        XCTAssertEqual(asked.prefix(2), [.status(), .status(instance: script.instance)])
        XCTAssertEqual(started.view, "running")
        XCTAssertEqual(calls.filter { $0 == .start }.count, 1)
        XCTAssertFalse(calls.contains { $0.verb == "retry" })
    }

    func testForeignSupervisorNeverReceivesControl() {
        script.active = true
        script.foreign = true
        configure(script.facts)
        _ = IntentFile.write(lab.data, desired: .running, operation: "on", expectedCounter: 0, now: 1)
        _ = lab.until("foreign", 120) { $0.view == "supervised" && $0.extras?.state == .foreign }
        XCTAssertNil(lab.launch)
        XCTAssertEqual(lab.ask(.stop(instance: nil, confirmed: true)).refusal, "supervised")
        XCTAssertEqual(asked, [.status()])
    }

    func testBrigliaStartsBesideTheRunnerFromTerminalWhichThenMakesWay() throws {
        script.terminal = "independent"
        configure(script.facts)
        _ = try start()
        let waiting = lab.until("the runner from Terminal is known", 120) { $0.extras?.state == .leaving }
        XCTAssertEqual(waiting.view, "running")
        XCTAssertFalse(calls.contains { $0.verb != "status" }, "nothing is started beside it, and nothing is stopped")
        lab.driver.queue.sync {
            self.script.terminal = nil
            self.lab.temper(["runner_facts": self.script.facts])
        }
        _ = lab.until("the app's runner takes over", 120) { $0.extras?.rows.first?.canRetry == true }
        XCTAssertEqual(calls.filter { $0.verb != "status" }, [.start])
    }

    func testOffEndsTheRunnerFromTerminal() {
        script.terminal = "independent"
        configure(script.facts)
        _ = IntentFile.write(lab.data, desired: .stopped, operation: "off", expectedCounter: 0, now: 1)
        _ = lab.until("all are off", 120) { $0.view == "off" && $0.extras?.state == .down }
        XCTAssertEqual(calls.filter { $0.verb != "status" }, [.drain])
        XCTAssertNil(lab.launch)
    }

    func testChangedAdoptionWhileSuspendedCannotResumeAdvertisedChild() {
        configure(empty)
        _ = IntentFile.write(lab.data, desired: .running, operation: "on", expectedCounter: 0, now: 1)
        lab.driver.queue.sync {
            let driver = self.lab.driver
            driver.beforeResume = {
                var a = self.lab.adoption!
                a.adoptionID = String(repeating: "b", count: 32)
                XCTAssertTrue(JSONFile.write(a, to: driver.config.paths.adoption))
            }
            defer { driver.beforeResume = nil }
            XCTAssertFalse(driver.execute(.launch(purpose: .ordinary, op: nil, nonce: String(repeating: "1", count: 32),
                                                  intentCounter: 1, crashes: [])))
            XCTAssertEqual(self.lab.launch?.neverRan, true)
            _ = IntentFile.cliStop(self.lab.data, requestID: "end", now: 2)
        }
    }

    func testRunnerCrashWithSurvivorsWaitsForUpdateThenRearms() throws {
        configure(script.facts)
        let primary = try start()
        _ = lab.until("armed", 120) { $0.extras?.rows.first?.canRetry == true }
        let before = calls.count
        lab.driver.queue.sync {
            self.script.active = false
            self.script.orphan = true
            self.lab.temper(["runner_facts": self.script.facts, "step_state": "waiting"])
        }
        for _ in 0..<3 {
            let busy = lab.tick()
            XCTAssertNotEqual(busy.updates?.explicitlyIdle, true)
            XCTAssertNil(busy.extras?.revision)
        }
        XCTAssertEqual(asked, [.status(), .start])
        XCTAssertEqual(calls.count, before)
        lab.temper(["step_state": nil])
        _ = lab.until("recovered", 120) { $0.extras?.rows.first?.canRetry == true }
        XCTAssertEqual(asked, [.status(), .start, .start])
        XCTAssertEqual(calls.dropFirst(before).first, .status(), "it looks again before the second start")
        XCTAssertEqual(lab.launch?.process, primary)
    }

    func testCounterChangeDuringRunnerIOCannotPublishOrStart() {
        configure(script.facts)
        _ = IntentFile.write(lab.data, desired: .stopped, operation: "off", expectedCounter: 0, now: 1)
        let driver = lab.driver
        driver.runnerIO.suspend()
        lab.tick()
        XCTAssertEqual(calls, [.status()])
        _ = IntentFile.write(lab.data, desired: .stopped, operation: "next", expectedCounter: 1, now: 2)
        XCTAssertEqual(lab.intent.value?.counter, 2)
        lab.temper(["runner_facts": empty])
        driver.runnerIO.resume()
        _ = lab.until("old observation rejected", 120) { _ in !driver.queue.sync { driver.runnerInFlight } }
        XCTAssertNil(JSONFile.read(String.self, at: lab.data.url.appendingPathComponent("fake-runner-id")).value)
        XCTAssertEqual(lab.tick().extras?.state, .incomplete)
        XCTAssertEqual(calls, [.status()])
    }

    func testStaleTargetedProofDoesNotResumeOrLoop() {
        script.active = true
        script.staleChallenge = true
        configure(script.facts)
        _ = IntentFile.write(lab.data, desired: .running, operation: "on", expectedCounter: 0, now: 1)
        _ = lab.until("failed suspended proof", 35) { $0.view == "supervised" && self.lab.launch?.neverRan == true }
        let first = lab.launch?.nonce, before = calls.count
        for _ in 0..<3 {
            XCTAssertNil(lab.tick().owner)
            XCTAssertEqual(lab.launch?.nonce, first)
        }
        XCTAssertEqual(asked, [.status(), .status(instance: script.instance)])
        XCTAssertEqual(calls.count, before)
    }

    func testTerminalSupervisorAppearsAtQuitBoundary() throws {
        configure(empty)
        let terminal = try lab.startOutside()
        let owner = try XCTUnwrap(lab.until("Terminal") { $0.view == "another_owner" }.owner)
        let target = Target(process: ProcessIdentity(pid: owner.pid, startTime: owner.startTime, boot: Proc.boot),
                            instanceID: owner.instanceID, owned: false)
        let attempt = Attempt(id: "late", seq: 10)
        let op = PendingOperation(id: "stop", kind: .stop, phase: .sent, counterAtRecord: 0,
                                  target: target, condition: .idle, attempt: attempt, at: 1)
        lab.driver.queue.sync {
            XCTAssertTrue(JSONFile.write(op, to: self.lab.config.paths.pending))
            self.lab.driver.afterSupervisorLook = {
                self.script.active = true
                self.lab.temper(["runner_facts": self.script.facts])
            }
            defer { self.lab.driver.afterSupervisorLook = nil }
            _ = self.lab.driver.execute(.sendQuit(attempt, to: target, stop: true, condition: .idle))
            XCTAssertNil(self.lab.pending.value?.attempt?.decision)
        }
        XCTAssertTrue(terminal.isRunning)
        XCTAssertTrue(calls.isEmpty)
    }

    func testIncompleteLaunchReceiptNeedsVerifiedVacancyBeforeReplacement() throws {
        configure(script.facts)
        _ = IntentFile.write(lab.data, desired: .running, operation: "on", expectedCounter: 0, now: 1)
        try lab.driver.queue.sync {
            var context = RunnerContext(adoption: try XCTUnwrap(self.lab.adoption), mainGeneration: self.script.main,
                                        intent: try XCTUnwrap(self.lab.intent.value), cdhash: String(repeating: "1", count: 40))
            let first = try XCTUnwrap(RunnerStore(paths: self.lab.config.paths, context: context))
            let ticket = try XCTUnwrap(first.reserve(.start))
            XCTAssertEqual(first.finish(ticket, reply: .uncertain), .uncertain)
            context.ownership = try XCTUnwrap(first.ownership)
            let resumed = try XCTUnwrap(RunnerStore(paths: self.lab.config.paths, context: context))
            let replay = try XCTUnwrap(resumed.reserve(.start))
            XCTAssertEqual(replay.id, ticket.id)
            XCTAssertEqual(resumed.finish(replay, reply: .refused(.incomplete)), .refused(.incomplete))
            XCTAssertFalse(resumed.retireLaunch(.start, after: .unknown([])))
            XCTAssertFalse(resumed.retireLaunch(.start, after: .foreign))
            XCTAssertEqual(resumed.reserve(.start)?.id, ticket.id)
            XCTAssertTrue(resumed.retireLaunch(.start, after: .absent([])))
            XCTAssertNotEqual(try XCTUnwrap(resumed.reserve(.start)).id, ticket.id)
        }
    }
}

/// Another version of Briglia than the app was made for. 0.2.86 says only whether a list and a supervisor exist.
extension ExtrasDriverTests {
    private func features() -> String? {
        lab.launch?.process.flatMap { Proc.environment(of: $0.pid)?["BRIGLIA_HOST_FEATURES"] }
    }

    /// The update from 0.2.86 ends in the process the app started for 0.2.86.
    private func configureAndUpdateFrom0286() throws -> ProcessIdentity {
        configure(["registry": false, "supervisor": false])
        let old = try start()
        XCTAssertEqual(features(), "unified_updates,host_api_max=1")
        for _ in 0..<3 { lab.tick() }
        XCTAssertEqual(lab.pending, .absent)
        XCTAssertEqual(lab.launch?.process, old)
        return old
    }

    func testBrigliaStartsOnceMoreAfterTheUpdateFrom0286() throws {
        let old = try configureAndUpdateFrom0286()
        lab.temper(["runner_facts": empty])
        _ = lab.until("started once more", 45) {
            $0.view == "running" && $0.pending == nil && $0.updates?.managed == true && self.lab.launch?.process != old
        }
        let new = lab.launch?.process
        XCTAssertEqual(features(), "unified_updates,host_api_max=1,runner_v1")
        for _ in 0..<5 { lab.tick() }
        XCTAssertEqual(lab.launch?.process, new)
        XCTAssertEqual(lab.pending, .absent)
        XCTAssertEqual(lab.intent.value?.desired, .running)
        XCTAssertTrue(calls.isEmpty)
    }

    func testThatRestartWaitsForTheTaskAndCanBeCancelled() throws {
        let old = try configureAndUpdateFrom0286()
        lab.temper(["runner_facts": empty, "task_active": true])
        let waiting = lab.until("waits until idle") { $0.pending?.kind == "restart" }
        XCTAssertEqual(lab.pending.value?.whenIdle, true)
        let cancelled = lab.ask(.cancel(id: try XCTUnwrap(waiting.pending?.id)))
        XCTAssertEqual(cancelled.code, "recorded", cancelled.refusal ?? "")
        _ = lab.until("cancelled") { $0.pending == nil }
        lab.temper(["task_active": false])
        for _ in 0..<5 { lab.tick() }
        XCTAssertEqual(lab.pending, .absent)
        XCTAssertEqual(lab.launch?.process, old)
    }

    /// 0.2.86's own runner outlives the update, until the Mac restarts. The first assistant was started for 0.2.86 and
    /// can't ask it, but this app never had a runner then, so the window can say at once what to do.
    func testTheRunnerOf0286BesideTheAppsOwnBrigliaIsSomebodyElses() throws {
        let old = try configureAndUpdateFrom0286()
        var facts = script.facts
        facts["supervisor"] = true
        lab.temper(["runner_facts": facts])
        for _ in 0..<5 {
            let seen = lab.tick()
            XCTAssertEqual(seen.extras?.state, .foreign)
            XCTAssertEqual(seen.extras?.ownedSupervisor, false)
            XCTAssertTrue(seen.ownerIsOwnChild)
            XCTAssertEqual(seen.view, "running")
        }
        XCTAssertEqual(lab.launch?.process, old, "it isn't started again: beside that runner it could not come back")
        XCTAssertEqual(lab.pending, .absent)
        XCTAssertTrue(calls.isEmpty)
        // That runner ends, and the first assistant is started once more, now with the app's own.
        lab.temper(["runner_facts": script.facts])
        _ = lab.until("both in the app", 60) { $0.view == "running" && $0.extras?.rows.first?.canRetry == true }
        XCTAssertNotEqual(lab.launch?.process, old)
        XCTAssertEqual(features(), "unified_updates,host_api_max=1,runner_v1")
        XCTAssertEqual(calls.filter { $0 == .start }.count, 1)
    }

    /// A runner that can't be checked just now may be this app's: nothing is said about whose it is.
    func testARunnerThatCannotBeCheckedIsNotSomebodyElses() throws {
        var facts = script.facts
        facts["supervisor"] = true
        // The first assistant could have started the app's runner, and this starter can't prove anything about it.
        configure(empty)
        _ = try start()
        XCTAssertEqual(features(), "unified_updates,host_api_max=1,runner_v1")
        lab.newStarter()
        lab.temper(["runner_facts": facts])
        for _ in 0..<5 { XCTAssertEqual(lab.tick().extras?.state, .unavailable) }
    }

    /// The first assistant was started for 0.2.86, but a runner of this app's is still noted.
    func testANotedRunnerOfThisAppIsNotSomebodyElses() throws {
        _ = try configureAndUpdateFrom0286()
        let adoption = try XCTUnwrap(lab.adoption)
        lab.driver.queue.sync {
            let noted = Driver.RunnerObligation(generation: self.script.main, ownership: String(repeating: "a", count: 64))
            XCTAssertTrue(self.lab.driver.obligation(adoption).store(noted, replacing: .absent))
        }
        var facts = script.facts
        facts["supervisor"] = true
        lab.temper(["runner_facts": facts])
        for _ in 0..<5 { XCTAssertEqual(lab.tick().extras?.state, .unavailable) }
    }

    /// While a restart or an update waits, the first assistant is still asked what the others do, for the window's
    /// words. It is no proof about them, so it stays apart from what the window may act on.
    func testTheFirstOneStillTellsWhoWorksWhileSomethingWaits() throws {
        /// The ordinary clock's passes, as while the window is open.
        func look(_ what: String, line: UInt = #line, _ condition: (Snapshot) -> Bool) -> Snapshot {
            let deadline = Date().addingTimeInterval(30)
            repeat {
                lab.driver.noteAppContact()
                usleep(50_000)
            } while !condition(lab.driver.snapshot()) && Date() < deadline
            let last = lab.driver.snapshot()
            XCTAssertTrue(condition(last), what, line: line)
            return last
        }
        func temper(_ change: [String: Any?]) { lab.driver.queue.sync { lab.temper(change) } }
        func update(_ active: Any) {
            temper(["updates": ["generation": 4, "host_report_at": Int(Date().timeIntervalSince1970), "active": active] as [String: Any]])
        }
        configure(script.facts)
        _ = try start()
        let on = lab.until("another assistant", 120) { $0.extras?.rows.first?.canRetry == true }
        temper(["task_active": true, "display_activity": [
            "schema": 1, "main_generation": script.main, "revision": 5,
            "extras": [["id": "work", "generation": script.work, "state": "working"]]
        ] as [String: Any]])
        XCTAssertNil(look("a pass with nothing waiting") { ($0.pass ?? 0) > (on.pass ?? 0) + 1 }.waitingActivity)

        let asked = lab.ask(.beginRestart(instance: try XCTUnwrap(on.owner?.instanceID), whenIdle: true))
        XCTAssertEqual(asked.code, "recorded", asked.refusal ?? "")
        let waits = look("the restart waits") { $0.view == "waiting_idle" && $0.waitingActivity != nil }
        XCTAssertEqual(waits.waitingActivity?.extras.map(\.state), [.working])
        XCTAssertNil(waits.displayActivity)
        XCTAssertEqual(waits.extras?.rows.map(\.state), on.extras?.rows.map(\.state), "what was known stays known")

        XCTAssertEqual(lab.ask(.cancel(id: try XCTUnwrap(waits.pending?.id))).code, "recorded")
        _ = look("cancelled") { $0.pending == nil && $0.waitingActivity == nil }
        update(["id": String(repeating: "a", count: 32), "waiting_for": "free", "steps": [["kind": "cli", "state": "waiting"]]] as [String: Any])
        let updating = look("the update waits") { $0.updates?.active != nil && $0.waitingActivity != nil }
        XCTAssertEqual(updating.waitingActivity?.extras.map(\.state), [.working])
        XCTAssertNil(updating.displayActivity)
        update(NSNull())
        _ = look("nothing waits") { $0.updates?.explicitlyIdle == true && $0.waitingActivity == nil }
    }

    func testOlderBrigliaPutBackRunsAloneUntilTheNextUpdate() throws {
        configure(script.facts)
        _ = try start()
        _ = lab.until("another assistant", 120) { $0.extras?.rows.first?.canRetry == true }
        let before = calls.count
        let adoption = try XCTUnwrap(lab.adoption)
        func noted() -> Bool { lab.driver.queue.sync { self.lab.driver.obligation(adoption).read() != .absent } }
        lab.driver.queue.sync {
            self.script.active = false
            self.lab.temper(["runner_facts": ["registry": true, "supervisor": false] as [String: Any]])
        }
        let alone = lab.until("0.2.86 answers") { $0.extras == nil }
        XCTAssertEqual(alone.view, "running")
        XCTAssertEqual(lab.ask(.stop(instance: alone.owner?.instanceID, confirmed: true)).code, "recorded")
        _ = lab.until("off", 45) { $0.view == "off" }
        for _ in 0..<3 { XCTAssertEqual(lab.tick().view, "off") }
        _ = try start()
        XCTAssertEqual(features(), "unified_updates,host_api_max=1")
        XCTAssertNil(lab.tick().extras)
        XCTAssertEqual(calls.count, before)
        XCTAssertTrue(noted())
        lab.driver.queue.sync { self.lab.temper(["runner_facts": self.script.facts]) }
        _ = lab.until("both again after the update", 60) { $0.view == "running" && $0.extras?.rows.first?.canRetry == true }
        XCTAssertEqual(features(), "unified_updates,host_api_max=1,runner_v1")
        XCTAssertEqual(calls.dropFirst(before).filter { $0 == .start }.count, 1)
    }
}

/// First is started while the app's runner goes on. Only a clear no ends that. Anything else is asked again.
extension ExtrasDriverTests {
    private var tries: StartTries { lab.driver.queue.sync { lab.driver.startTries } }
    private var challenge: RunnerAction { .status(instance: script.instance) }

    /// Every First of this lab that exists, also one that was prepared and never let go on.
    private var firsts: [Int32] {
        (Proc.allPIDs() ?? []).filter {
            guard let start = Proc.startedWith($0) else { return false }
            return Array(start.arguments.dropFirst()) == ["daemon"] && start.environment["XDG_DATA_HOME"] == lab.dataHome.path
        }
    }

    private func turnOnBesideTheRunner(pauses: [Double] = [600]) {
        script.active = true
        configure(script.facts)
        lab.driver.startPauses = pauses
        _ = IntentFile.write(lab.data, desired: .running, operation: "on", expectedCounter: 0, now: 1)
    }

    private func thePauseIsOver() { lab.driver.queue.sync { lab.driver.startTries.next = 0 } }

    /// It is no refusal: what was known of the others stands, and nothing is left of the process that was prepared.
    private func waitsForTheNextTry(line: UInt = #line) {
        // The pass that put the start off still shows what it saw before.
        let seen = lab.until("tried again later", 60, line: line) { $0.startTries == 1 && $0.extras?.state != .running }
        XCTAssertNotEqual(seen.view, "supervised", line: line)
        XCTAssertEqual(seen.extras?.state, .checking, line: line)
        XCTAssertEqual(seen.extras?.ownedSupervisor, true, line: line)
        XCTAssertEqual(seen.extras?.rows.map(\.profile), ["work"], line: line)
        XCTAssertEqual(firsts, [], line: line)
    }

    private func firstRunsOnce(line: UInt = #line) {
        let on = lab.until("First runs beside the others", 60, line: line) {
            $0.view == "running" && $0.extras?.rows.first?.canRetry == true
        }
        XCTAssertNil(on.startTries, line: line)
        for _ in 0..<3 { lab.tick() }
        XCTAssertEqual(firsts, [lab.launch?.process?.pid].compactMap { $0 }, line: line)
        XCTAssertEqual(features(), "unified_updates,host_api_max=1,runner_v1", line: line)
        XCTAssertEqual(calls.filter { $0 == .start }.count, 1, line: line)
    }

    func testABusyAnswerIsNoRefusal() {
        script.unclear = ["busy"]
        turnOnBesideTheRunner()
        waitsForTheNextTry()
        XCTAssertEqual(asked, [.status(), challenge])
        let before = calls.count
        thePauseIsOver()
        firstRunsOnce()
        XCTAssertEqual(asked.prefix(3), [.status(), challenge, challenge])
        XCTAssertEqual(calls.dropFirst(before).first, .status(), "the runner is found anew first")
    }

    func testNoAnswerIsNoRefusal() {
        script.unclear = ["lost"]
        turnOnBesideTheRunner()
        waitsForTheNextTry()
        thePauseIsOver()
        firstRunsOnce()
    }

    func testAnAnswerThatComesTooLateIsNoRefusal() {
        turnOnBesideTheRunner()
        var late = true
        lab.driver.afterRunner = { [challenge] action in
            guard late, action == challenge else { return }
            late = false
            usleep(2_200_000)
        }
        waitsForTheNextTry()
        thePauseIsOver()
        firstRunsOnce()
    }

    func testAnOldStatusIsNoRefusal() {
        var old = true
        script.pinWorks = { [unowned self] in
            // Reading the fingerprint took so long that the runner has to be asked again.
            if old, self.lab.driver.extras.instance != nil { (old, self.lab.driver.extras.nextCheck) = (false, 0) }
            return true
        }
        turnOnBesideTheRunner()
        waitsForTheNextTry()
        XCTAssertEqual(asked, [.status()])
        XCTAssertNil(lab.launch)
        thePauseIsOver()
        firstRunsOnce()
    }

    /// Briglia itself holds the lock for a moment while it reads or writes the choice.
    func testALockInUseBeforeTheStartIsNoRefusal() {
        var lock: FileLock?
        var free = true
        script.pinWorks = { [unowned self] in
            if free, self.lab.driver.extras.instance != nil {
                free = false
                lock = FileLock(self.lab.data.intentLock, exclusive: true, createFolder: false)
                XCTAssertNotNil(lock)
            }
            return true
        }
        turnOnBesideTheRunner()
        _ = lab.until("the lock was in use", 60) { _ in self.tries.count == 1 }
        lock = nil
        waitsForTheNextTry()
        XCTAssertNil(lab.launch)
        thePauseIsOver()
        firstRunsOnce()
    }

    func testALockInUseOnceFirstIsReadyIsNoRefusal() {
        turnOnBesideTheRunner()
        var lock: FileLock?
        lab.driver.beforeResume = { [unowned self] in
            self.lab.driver.beforeResume = nil
            lock = FileLock(self.lab.data.intentLock, exclusive: true, createFolder: false)
            XCTAssertNotNil(lock)
        }
        _ = lab.until("the lock was in use", 60) { _ in self.tries.count == 1 }
        lock = nil
        waitsForTheNextTry()
        XCTAssertEqual(asked, [.status()])
        XCTAssertEqual(lab.launch?.neverRan, true)
        thePauseIsOver()
        firstRunsOnce()
    }

    func testAClearNoIsAskedAgainOnlyByThePerson() {
        script.unclear = ["stale"]
        turnOnBesideTheRunner(pauses: [0])
        _ = lab.until("refused", 60) { $0.view == "supervised" && self.lab.launch?.neverRan == true }
        let first = lab.launch?.nonce, before = calls.count
        for _ in 0..<5 {
            usleep(100_000)
            let seen = lab.tick()
            XCTAssertEqual(seen.view, "supervised")
            XCTAssertNil(seen.startTries)
        }
        XCTAssertEqual(lab.launch?.nonce, first)
        XCTAssertEqual(asked, [.status(), challenge])
        XCTAssertEqual(calls.count, before)
        XCTAssertEqual(firsts, [])
        _ = lab.ask(.retry)
        firstRunsOnce()
    }

    func testNothingIsAskedOrStartedDuringThePauseAndTryAgainEndsIt() {
        script.unclear = ["busy"]
        turnOnBesideTheRunner()
        waitsForTheNextTry()
        let first = lab.launch?.nonce, before = calls.count
        for _ in 0..<10 {
            usleep(100_000)
            XCTAssertEqual(lab.tick().startTries, 1)
        }
        XCTAssertEqual(asked, [.status(), challenge])
        XCTAssertEqual(calls.count, before)
        XCTAssertEqual(lab.launch?.nonce, first)
        _ = lab.ask(.retry)
        firstRunsOnce()
    }

    /// After one unclear answer the runner says nothing at all. No new try is made then, and "Try again" and Off are
    /// there all the same, however often they are pressed.
    func testARunnerThatFallsSilentIsSaidAndTryAgainKeepsOff() {
        script.unclear = ["busy"]
        turnOnBesideTheRunner()
        waitsForTheNextTry()
        let first = lab.launch?.nonce
        lab.driver.queue.sync { self.script.lost = true }
        thePauseIsOver()
        _ = lab.until("looks without an answer", 60) { $0.startTries == 3 }
        XCTAssertEqual(tries.count, 1)
        for _ in 0..<5 {
            let seen = lab.ask(.retry).snapshot
            XCTAssertEqual(tries.count, 1)
            XCTAssertEqual(tries.next, 0)
            XCTAssertTrue((1...2).contains(seen?.startTries ?? 0), "it begins anew and is still said")
            XCTAssertNotEqual(seen?.view, "supervised")
            XCTAssertEqual(seen?.extras?.ownedSupervisor, true)
            XCTAssertEqual(lab.launch?.nonce, first)
            XCTAssertEqual(firsts, [])
        }
        let asked = lab.ask(.stop(instance: nil, confirmed: false))
        XCTAssertEqual(asked.code, "recorded", asked.refusal ?? "")
        lab.driver.queue.sync { self.script.lost = false }
        let off = lab.until("all are off", 60) { $0.view == "off" && $0.extras?.state == .down }
        XCTAssertNil(off.startTries)
        XCTAssertEqual(lab.launch?.nonce, first)
        XCTAssertEqual(firsts, [])
    }

    /// First is ready, and the runner's answer is held back until the returned one is signalled.
    private func firstWaitsForTheAnswer(line: UInt = #line) -> DispatchSemaphore {
        let asked = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        var held = false
        lab.driver.afterRunner = { [challenge] action in
            guard !held, action == challenge else { return }
            held = true
            asked.signal()
            _ = goOn.wait(timeout: .now() + 10)
        }
        var ready = false
        _ = lab.until("First waits for the answer", 60, line: line) { _ in
            ready = ready || asked.wait(timeout: .now()) == .success
            return ready
        }
        XCTAssertEqual(firsts.count, 1, line: line)
        return goOn
    }

    func testTryAgainPressedManyTimesNeverMakesASecondFirst() {
        script.unclear = ["busy"]
        turnOnBesideTheRunner(pauses: [0.2])
        defer { for pid in firsts { kill(pid, SIGKILL) } }
        // How many there are each time one has just been prepared.
        var together: [Int] = []
        lab.driver.beforeResume = { [unowned self] in together.append(self.firsts.count) }
        let goOn = firstWaitsForTheAnswer()
        let waiting = firsts
        for _ in 0..<5 {
            _ = lab.ask(.retry)
            XCTAssertEqual(firsts, waiting)
        }
        goOn.signal()
        // Meanwhile the unclear answer arrives, this First is ended, and the next one is prepared.
        for _ in 0..<20 {
            _ = lab.ask(.retry)
            XCTAssertLessThanOrEqual(firsts.count, 1)
        }
        firstRunsOnce()
        XCTAssertNotEqual(firsts, waiting)
        let counts = lab.driver.queue.sync { together }
        XCTAssertGreaterThanOrEqual(counts.count, 2)
        XCTAssertEqual(Set(counts), [1])
    }

    func testOffEndsAFirstThatWaitsForTheRunnersAnswerAtOnce() {
        turnOnBesideTheRunner()
        let goOn = firstWaitsForTheAnswer()
        _ = lab.ask(.retry)
        let asked = lab.ask(.stop(instance: nil, confirmed: false))
        XCTAssertEqual(asked.code, "recorded", asked.refusal ?? "")
        XCTAssertEqual(firsts, [], "without waiting for the answer")
        _ = lab.ask(.retry)
        goOn.signal()
        _ = lab.until("all are off", 60) { $0.view == "off" && $0.extras?.state == .down }
        XCTAssertEqual(lab.launch?.neverRan, true)
        XCTAssertEqual(calls.filter { $0.verb == "stop" }, [.stop(instance: script.instance)])
        XCTAssertFalse(calls.contains(.start))
        XCTAssertEqual(firsts, [])
    }

    func testThePausesGrowAndTheLastOneRepeats() {
        script.unclear = ["busy", "busy", "busy", "busy"]
        turnOnBesideTheRunner(pauses: [0.2, 0.2, 600])
        _ = lab.until("two pauses passed by themselves", 90) { $0.startTries == 3 }
        for _ in 0..<5 {
            usleep(100_000)
            XCTAssertEqual(lab.tick().startTries, 3)
        }
        XCTAssertEqual(firsts, [])
        thePauseIsOver()
        _ = lab.until("the fourth", 60) { $0.startTries == 4 }
        XCTAssertGreaterThan(tries.next, Driver.monotonicSeconds() + 500)
        thePauseIsOver()
        firstRunsOnce()
        XCTAssertEqual(Driver(config: lab.config, log: { _ in }).startPauses, [5, 10, 20, 30])
    }

    func testOffDuringThePauseTurnsTheOthersOff() {
        script.unclear = ["busy"]
        turnOnBesideTheRunner()
        waitsForTheNextTry()
        let asked = lab.ask(.stop(instance: nil, confirmed: false))
        XCTAssertEqual(asked.code, "recorded", asked.refusal ?? "")
        let off = lab.until("all are off", 60) { $0.view == "off" && $0.extras?.state == .down }
        XCTAssertNil(off.startTries)
        XCTAssertEqual(calls.filter { $0.verb == "stop" }, [.stop(instance: script.instance)])
        XCTAssertFalse(calls.contains(.start))
        XCTAssertEqual(firsts, [])
    }
}

/// First runs, but the check for the other assistants failed just when it was started: it knows nothing of the app's
/// runner, and they stay off.
extension ExtrasDriverTests {
    private var repair: (counter: Int, failures: Int, next: Double) { lab.driver.queue.sync { lab.driver.runnerRepair } }
    private func checkAgainNow() { lab.driver.queue.sync { lab.driver.runnerRepair.next = 0 } }

    func testAStartWithoutTheOthersIsMadeAgainOnceTheCheckWorks() throws {
        script.pinWorks = { false }
        configure(script.facts)
        let old = try start()
        XCTAssertEqual(features(), "unified_updates,host_api_max=1")
        // While the check fails, First isn't touched, and the check is made more and more rarely.
        _ = lab.until("checked once") { _ in self.repair.failures == 1 }
        XCTAssertGreaterThan(repair.next, Driver.monotonicSeconds() + 5)
        for _ in 0..<3 { lab.tick() }
        XCTAssertEqual(repair.failures, 1)
        checkAgainNow()
        _ = lab.until("checked again") { _ in self.repair.failures == 2 }
        XCTAssertGreaterThan(repair.next, Driver.monotonicSeconds() + 15)
        XCTAssertEqual(lab.pending, .absent)
        XCTAssertEqual(lab.launch?.process, old)

        // It works again, in the middle of a task: that is finished first.
        lab.driver.queue.sync {
            self.script.pinWorks = { true }
            self.lab.temper(["task_active": true])
            self.lab.driver.runnerRepair.next = 0
        }
        _ = lab.until("waits until idle", 30) { $0.pending?.kind == "restart" }
        XCTAssertEqual(lab.pending.value?.whenIdle, true)
        for _ in 0..<5 { lab.tick() }
        XCTAssertEqual(lab.launch?.process, old)
        lab.temper(["task_active": false])
        _ = lab.until("with the others", 60) { $0.view == "running" && $0.extras?.rows.first?.canRetry == true }
        let new = lab.launch?.process
        XCTAssertNotEqual(new, old)
        XCTAssertEqual(features(), "unified_updates,host_api_max=1,runner_v1")
        for _ in 0..<5 { lab.tick() }
        XCTAssertEqual(lab.launch?.process, new)
        XCTAssertEqual(lab.pending, .absent)
        XCTAssertEqual(firsts, [new?.pid].compactMap { $0 })
    }

    func testThatStartIsMadeAgainOnlyOnce() {
        // The check works while First runs, and never when it is started.
        script.pinWorks = { [unowned self] in self.lab.launch?.process.map { Proc.state(of: $0).isAlive } ?? false }
        configure(script.facts)
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        _ = lab.until("First runs", 30) { $0.owner != nil && self.lab.launch?.phase == .running }
        let old = lab.launch?.process
        _ = lab.until("started once more", 60) {
            $0.view == "running" && $0.pending == nil && $0.updates?.managed == true && self.lab.launch?.process != old
        }
        let again = lab.launch?.process
        XCTAssertEqual(features(), "unified_updates,host_api_max=1", "it didn't help")
        for _ in 0..<5 {
            checkAgainNow()
            lab.tick()
        }
        XCTAssertEqual(lab.pending, .absent)
        XCTAssertEqual(lab.launch?.process, again)
        XCTAssertEqual(repair.counter, lab.intent.value?.counter, "until the next On")
    }
}
