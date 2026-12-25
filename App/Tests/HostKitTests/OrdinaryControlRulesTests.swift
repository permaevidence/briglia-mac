import Foundation
import StarterCore
import XCTest
@testable import HostKit

/// Inspect the effects selected by the real starter rules without executing them.
final class OrdinaryControlRulesTests: XCTestCase {
    private let main = "00000000-0000-0000-0000-000000000001"
    private let primary = String(repeating: "1", count: 32)
    private let nonce = String(repeating: "6", count: 32)
    private let process = ProcessIdentity(pid: 201, startTime: 50, boot: "boot")
    private let fresh = Fresh(nonce: String(repeating: "a", count: 32),
                              operationID: String(repeating: "b", count: 32),
                              attemptID: String(repeating: "d", count: 32), seq: 10)
    private let intent = Intent(desired: .running, counter: 8, writer: "starter", requestID: "one", at: 9)
    private let adoption = Adoption(executable: "/example/bin/tool", dataRoot: "/example/data",
                                    hostedConsent: true, hostedEstablished: true, permissionsPassed: "full", lastSeq: 9)

    private func pass(_ records: Records, _ obs: Observations) -> PassResult {
        var timers = Timers()
        return Starter.pass(records, obs, timers: &timers, fresh: fresh)
    }

    private func hosted(busy: Bool) -> (Records, Observations) {
        let launch = LaunchRecord(nonce: nonce, phase: .running, process: process, intentCounter: 8, unique: 101)
        let host = HostStatus(instanceID: primary, pid: process.pid, startTime: process.startTime, taskActive: busy)
        var obs = Observations(now: 100, intent: .value(intent), recorded: .alive(stopped: false),
                               spawnedByThisStarter: true, answering: host, leaseHeld: true, boot: process.boot, supervisor: true)
        obs.ownInstance = primary
        return (Records(adoption: .value(adoption), launch: .value(launch)), obs)
    }

    func testSupervisionAndInheritedStopKeepTargetAndCondition() {
        for busy in [false, true] {
            let (records, seen) = hosted(busy: busy)
            XCTAssertEqual(records.pending, .absent)
            XCTAssertEqual(seen.intent.value?.desired, .running)
            XCTAssertTrue(seen.primaryBlocked)
            XCTAssertFalse(seen.ownedExtras)
            XCTAssertEqual(Requests.start(records, seen, fresh: fresh), .refused(.supervised))
            XCTAssertTrue(RunnerAction.status(instance: primary).valid(for: intent, main: main))
            XCTAssertFalse(RunnerAction.stop(instance: primary).valid(for: intent, main: main))
            for condition in [StopCondition.idle, .confirmed] {
                XCTAssertEqual(Requests.stop(instance: primary, condition: condition, records, seen, fresh: fresh),
                               .refused(.supervised))
                for inherited in [true, false] {
                    var obs = seen
                    obs.inheritedHost = inherited
                    obs.ownedExtras = !inherited
                    let target = Target(process: process, instanceID: primary, owned: true)
                    let expected = PendingOperation(id: fresh.operationID, kind: .stop, phase: .recorded,
                        counterAtRecord: 8, target: target, condition: condition, at: obs.now)
                    XCTAssertEqual(Requests.stop(instance: primary, condition: condition, records, obs, fresh: fresh),
                                   .record(expected))
                }
            }
        }
    }

    func testConditionalQuitAndBusyDecisionStayBound() throws {
        let (original, seen) = hosted(busy: false)
        var obs = seen
        obs.ownedExtras = true
        guard case .record(let op) = Requests.stop(instance: primary, condition: .idle, original, obs, fresh: fresh)
        else { return XCTFail("Missing ordinary stop") }
        var records = original
        records.pending = .value(op)
        XCTAssertEqual(Requests.cancel(id: op.id, records), .clear)
        var timers = Timers()
        let first = Starter.pass(records, seen, timers: &timers, fresh: fresh)
        guard case .writePending(let sent?) = first.effects.last else { return XCTFail("Missing attempt") }
        let attempt = try XCTUnwrap(sent.attempt)
        let target = try XCTUnwrap(sent.target)
        records.pending = .value(sent)
        XCTAssertEqual(Starter.pass(records, seen, timers: &timers, fresh: fresh),
                       PassResult([.sendQuit(attempt, to: target, stop: true, condition: .idle)], .turningOff))
        records.pending = .value(Requests.decision(.busy, attempt: attempt.id, sent))
        XCTAssertEqual(Starter.pass(records, seen, timers: &timers, fresh: fresh),
                       PassResult([.writePending(nil)], .busyAsk))
    }

    func testHandoverAndQuitDecisions() {
        let attempt = StarterCore.Attempt(id: fresh.attemptID, seq: fresh.seq)
        let target = Target(process: process, instanceID: primary, owned: false)
        let body = Driver.quitBody(attempt, target: target, stop: false, condition: .idle)
        XCTAssertEqual(body["intent"] as? String, "handover")
        XCTAssertEqual(body["instance_id"] as? String, target.instanceID)
        XCTAssertEqual(body["condition"] as? String, "idle")
        XCTAssertEqual(Driver.quitDecision(["attempt": attempt.id, "decision": "cancelled"], attempt: attempt), .cancelled)
        XCTAssertEqual(Driver.quitDecision(["attempt": attempt.id, "decision": "refused", "reason": "busy:other"],
                                           attempt: attempt), .busy)
        XCTAssertNil(Driver.quitDecision(["attempt": "other", "decision": "accepted"], attempt: attempt))
    }

    func testLegacyHostAndRequestCodec() throws {
        let raw = #"{"ok":true,"host_api":1,"version":"0.2.86","ver\u0073ion":"0.2.87","data_root":"/example/data","assistants":{"registry":true,"runner_api":1,"supervisor":false,"has_extras":true,"main_generation":"00000000-0000-0000-0000-000000000001"}}"#
        let ambiguous = try XCTUnwrap(Discovered.decode(Data(raw.utf8)))
        XCTAssertNil(ambiguous.runner)
        let rawStatus: [String: Any] = [
            "instance_id": primary, "pid": 201, "start_time": 50, "owner": ["kind": "host"],
            "version": "0.2.86", "task": ["active": false], "admission": "open", "mode": "full",
            "channels": ["pairing": ["open": false]]
        ]
        for key in ["admission", "task", "mode", "channels"] {
            var fields = rawStatus
            fields[key] = nil
            let ordinary = try XCTUnwrap(OwnerStatus.decode(fields))
            XCTAssertTrue(ordinary.admissionOpen)
            XCTAssertFalse(ordinary.taskActive)
            XCTAssertEqual(ordinary.mode, "full")
            XCTAssertFalse(ordinary.pairingOpen)
        }
        let token = String(repeating: "e", count: 32)
        let unknown: [String: Any] = ["action": "idle", "offer": token, "instance": primary,
            "starter": "0123456789abcdef", "pass": 4, "begun": 5, "revision": nonce]
        XCTAssertNil(HostXPCCodec.decodeRequest(try JSONSerialization.data(withJSONObject: unknown)))
        for request in [HostRequest.snapshot, .stop(instance: nil, confirmed: false), .stopAnyway(id: nonce),
                        .cancel(id: nonce), .start, .retry, .stop(instance: primary, confirmed: false),
                        .stop(instance: primary, confirmed: true)] {
            XCTAssertEqual(HostXPCCodec.decodeRequest(HostXPCCodec.encode(request)), request)
        }
        var snapshot = Snapshot.empty(at: 100)
        snapshot.owner = try XCTUnwrap(OwnerStatus.decode(rawStatus))
        snapshot.desired = "running"
        snapshot.extras = .init(state: .running, ownedSupervisor: true, rows: [], revision: nonce)
        let reply = HostReply(code: "ok", snapshot: snapshot)
        let data = HostXPCCodec.encode(reply)
        XCTAssertEqual(HostXPCCodec.decodeReply(data), reply)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(token))
    }

    func testClosingHostStatusAndDecisionEnvelopes() throws {
        let status = #"""
        {"type":"host_status_result","ref":"s-1","host_api":1,"version":"0.2.86","sequence":150,
         "instance_id":"11111111111111111111111111111111","image":7,"pid":201,"start_time":50,
         "data_root":"/fixture/data","mode":"full","task":{"active":true},"admission":"closing",
         "activity":{"state":"working","since":90,"turns_started":3,"turns_finished":2},
         "owner":{"kind":"host","nonce":"66666666666666666666666666666666","tty":false},"intent_counter":10,
         "channels":{"telegram":false,"phones_paired":1,"phone_switch_saved":true,"phone_switch_running":true,
                     "pairing":{"open":false,"serial":0,"expires_at":null}},
         "keep_awake":{"wanted":false,"held":false,"confirmed":"unknown"},"capabilities":["unified_updates"],
         "updates":{"schema":1,"managed":true,"generation":2,"executable":"/fixture/bin/cli","active":null,"host_report_at":80},
         "landing":"available","landing_reason":null,"display":{},"email":{},
         "assistants":{"registry":true,"runner_api":1,"main_generation":"00000000-0000-0000-0000-000000000001",
                       "has_extras":true,"supervisor":true}}
        """#
        let decision = #"{"type":"quit_result","ref":"q-1","attempt":"dddddddddddddddddddddddddddddddd","seq":10,"decision":"accepted","reason":null}"#
        let intent = #"{"at":101,"counter":10,"desired":"stopped","request_id":"dddddddddddddddddddddddddddddddd","schema":1,"writer":"cli"}"#
        let statusObject = try XCTUnwrap(JSONShape.hostObject(Data(status.utf8)))
        let owner = try XCTUnwrap(OwnerStatus.decode(statusObject))
        var open = statusObject
        open["ref"] = "s-0"
        open["admission"] = "open"
        open["intent_counter"] = 9
        var expected = try XCTUnwrap(OwnerStatus.decode(open))
        XCTAssertTrue(expected.admissionOpen)
        expected.admissionOpen = false
        expected.intentCounter = 10
        XCTAssertEqual(owner, expected)
        XCTAssertFalse(owner.core.admissionOpen)
        XCTAssertTrue(owner.taskActive)
        XCTAssertEqual(owner.activity?.turnsStarted, 3)
        XCTAssertEqual(owner.supervisor, true)
        let reply = try XCTUnwrap(JSONShape.hostObject(Data((decision + "\n").utf8)))
        let held = StarterCore.Attempt(id: String(repeating: "d", count: 32), seq: 10)
        XCTAssertEqual(reply["ref"] as? String, "q-1")
        XCTAssertEqual(OwnerActivity.count(reply["seq"]), held.seq)
        XCTAssertNil(reply["intent_counter"])
        XCTAssertTrue(reply["reason"] is NSNull)
        XCTAssertEqual(Driver.quitDecision(reply, attempt: held), .accepted)
        let stored = try JSONDecoder().decode(Intent.self, from: Data(intent.utf8))
        XCTAssertEqual(stored.counter, owner.intentCounter)
        XCTAssertEqual(stored.requestID, held.id)
        XCTAssertEqual(stored, Intent(desired: .stopped, counter: 10, writer: "cli", requestID: held.id, at: 101))
    }

    func testSweepCrashAccountingAndRestartRequireCurrentOwnership() {
        var launch = LaunchRecord(nonce: nonce, phase: .ended, process: process, intentCounter: 8, endedAt: 60)
        var records = Records(adoption: .value(adoption), launch: .value(launch))
        var obs = Observations(now: 100, intent: .value(intent), recorded: .gone, boot: process.boot, supervisor: true)
        XCTAssertTrue(launch.owesSweep)
        XCTAssertTrue(obs.primaryBlocked)
        XCTAssertFalse(obs.ownedExtras)
        XCTAssertEqual(pass(records, obs), PassResult([], .supervised))
        obs.ownedExtras = true
        let sweep = PassResult([.sweep(nonce: nonce)], .oneMoment(leaseLabel: nil))
        XCTAssertEqual(pass(records, obs), sweep)
        obs.supervisor = false
        obs.ownedExtras = false
        XCTAssertEqual(pass(records, obs), sweep)

        launch.swept = true
        records.launch = .value(launch)
        var recorded = launch
        recorded.crashes.append(.init(nonce: nonce, at: 100))
        let crash = PassResult([.writeLaunch(recorded)], .starting)
        XCTAssertEqual(pass(records, obs), crash)
        obs.supervisor = true
        XCTAssertEqual(pass(records, obs), PassResult([], .supervised))
        XCTAssertEqual(records.launch.value?.crashes, [])
        obs.ownedExtras = true
        XCTAssertEqual(pass(records, obs), crash)
        records.launch = .value(recorded)
        XCTAssertEqual(pass(records, obs), PassResult([], .starting))
        obs.now = 102
        XCTAssertEqual(pass(records, obs), PassResult([
            .launch(purpose: .ordinary, op: nil, nonce: fresh.nonce, intentCounter: 8, crashes: recorded.crashes)
        ], .starting))

        records.launch = .value(launch)
        obs.exit = .value(.init(nonce: nonce, reason: .signal))
        let restart = PassResult([.launch(purpose: .ordinary, op: nil, nonce: fresh.nonce,
                                          intentCounter: 8, crashes: [])], .starting)
        XCTAssertEqual(pass(records, obs), restart)
        obs.ownedExtras = false
        obs.supervisor = false
        XCTAssertEqual(pass(records, obs), restart)
    }

    func testSuspendedRecoveryOnlyResumesThisStartersChild() {
        var child = LaunchRecord(nonce: nonce, phase: .spawned, process: process, intentCounter: 8, unique: 101)
        var running = child
        running.phase = .running
        let records = Records(adoption: .value(adoption), launch: .value(child))
        var obs = Observations(now: 100, intent: .value(intent), recorded: .alive(stopped: true),
                               spawnedByThisStarter: true, boot: process.boot, supervisor: true)
        let effects: [Effect] = [.resume(process), .writeLaunch(running)]
        XCTAssertEqual(LaunchRules.unfinished(child, obs), .effects(effects))
        XCTAssertEqual(pass(records, obs), PassResult(effects, .starting))
        obs.spawnedByThisStarter = false
        XCTAssertFalse(pass(records, obs).effects.contains(.resume(process)))
        obs.spawnedByThisStarter = true
        child.neverRan = true
        XCTAssertFalse(pass(Records(adoption: .value(adoption), launch: .value(child)), obs).effects.contains(.resume(process)))
    }

    func testStoppedExtrasAndNewStartKeepTheirOwnCounters() throws {
        for counter in [9, 10] {
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            addTeardownBlock { try FileManager.default.removeItem(at: scratch) }
            let pending = HostPaths(support: scratch).pending
            let root = DataRoot(scratch.appendingPathComponent("data").path)
            XCTAssertTrue(JSONFile.write(intent, to: root.intent))
            if counter == 10 {
                let earlier = Intent(desired: .stopped, counter: 9, writer: "cli", requestID: nonce, at: 100)
                XCTAssertEqual(IntentFile.cliStop(root, requestID: nonce, now: 100), .write(earlier))
            }
            var launch = LaunchRecord(nonce: nonce, phase: .ended, process: process, intentCounter: 8, swept: true, endedAt: 101)
            var records = Records(adoption: .value(adoption), launch: .value(launch))
            let stopped = Intent(desired: .stopped, counter: counter, writer: "cli", requestID: fresh.attemptID, at: 101)
            XCTAssertEqual(IntentFile.cliStop(root, requestID: fresh.attemptID, now: 101), .write(stopped))
            XCTAssertEqual(IntentFile.cliStop(root, requestID: fresh.attemptID, now: 102), .alreadyDone)
            XCTAssertEqual(IntentFile.read(root), .value(stopped))
            let exit = ExitRecord(nonce: nonce, reason: .stop, requestID: fresh.attemptID, intentCounter: counter)
            var obs = Observations(now: 102, intent: .value(stopped), exit: .value(exit), recorded: .gone, boot: process.boot)
            obs.extrasStop = .incomplete
            XCTAssertFalse(obs.ownedExtras)
            XCTAssertFalse(obs.inheritedHost)
            XCTAssertEqual(pass(records, obs), PassResult([], .needsAttention("extras")))
            var other = obs
            other.answering = HostStatus(instanceID: primary, pid: 202, startTime: 51)
            XCTAssertEqual(pass(records, other), PassResult([], .anotherOwner))
            var closing = records
            let ending = PendingOperation(id: fresh.operationID, kind: .stop, phase: .ending, counterAtRecord: 8,
                target: Target(process: process, instanceID: primary, owned: true),
                condition: counter == 9 ? .idle : .confirmed,
                attempt: .init(id: fresh.attemptID, seq: fresh.seq, decision: .accepted), at: 100)
            closing.pending = .value(ending)
            XCTAssertEqual(pass(closing, obs), PassResult([.writePending(nil)], .needsAttention("extras")))
            XCTAssertTrue(JSONFile.writeData(Data("{".utf8), to: pending))
            closing.pending = JSONFile.read(PendingOperation.self, at: pending)
            XCTAssertEqual(closing.pending, .notKnown)
            XCTAssertEqual(pass(closing, obs), PassResult([], .needsAttention("records")))
            try FileManager.default.removeItem(at: pending)
            XCTAssertEqual(JSONFile.read(PendingOperation.self, at: pending), .absent)
            launch.swept = false
            XCTAssertEqual(pass(Records(adoption: .value(adoption), launch: .value(launch)), obs),
                           PassResult([.sweep(nonce: nonce)], .oneMoment(leaseLabel: nil)))
            obs.extrasStop = .unneeded
            XCTAssertEqual(pass(records, obs), PassResult([], .off))
            obs.extrasStop = .confirmed
            XCTAssertEqual(records.pending, .absent)
            XCTAssertEqual(pass(records, obs), PassResult([], .off))
            XCTAssertEqual(Requests.retry(records, obs, fresh: fresh), .nothing)

            let press = Fresh(nonce: String(repeating: "12", count: 16), operationID: String(repeating: "34", count: 16),
                              attemptID: String(repeating: "56", count: 16), seq: 11)
            guard case .record(let start) = Requests.start(records, obs, fresh: press)
            else { return XCTFail("Missing new start") }
            XCTAssertEqual(start.kind, .start)
            XCTAssertEqual(start.id, press.operationID)
            XCTAssertEqual(start.counterAtRecord, counter)
            XCTAssertTrue(JSONFile.write(start, to: pending))
            records.pending = JSONFile.read(PendingOperation.self, at: pending)
            XCTAssertEqual(records.pending, .value(start))
            XCTAssertEqual(pass(records, obs), PassResult([
                .writeIntent(.running, operation: start.id, expectedCounter: counter)
            ], .starting))
            let next = Intent(desired: .running, counter: counter + 1, writer: "starter", requestID: start.id, at: 102)
            XCTAssertEqual(IntentRules.starterWrite(current: .value(stopped), desired: .running, operation: start.id,
                                                    expectedCounter: counter, now: 102), .write(next))
            XCTAssertEqual(IntentFile.write(root, desired: .running, operation: start.id,
                                            expectedCounter: counter - 1, now: 102), .superseded)
            XCTAssertEqual(IntentFile.read(root), .value(stopped))
            XCTAssertEqual(IntentFile.write(root, desired: .running, operation: start.id,
                                            expectedCounter: counter, now: 102), .write(next))
            obs.intent = IntentFile.read(root)
            XCTAssertEqual(obs.intent, .value(next))
            records.pending = JSONFile.read(PendingOperation.self, at: pending)
            XCTAssertEqual(pass(records, obs), PassResult([
                .launch(purpose: .ordinary, op: start.id, nonce: fresh.nonce, intentCounter: counter + 1, crashes: [])
            ], .starting))
            XCTAssertEqual(records.pending, .value(start))
        }
    }
}
