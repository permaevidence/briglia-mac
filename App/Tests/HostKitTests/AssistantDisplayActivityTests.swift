import Foundation
import StarterCore
import XCTest
@testable import HostKit

/// Synthetic observations only. No driver, filesystem, clocks or transport.
final class AssistantDisplayActivityTests: XCTestCase {
    private typealias Object = [String: Any]
    private typealias Observation = AssistantDisplayObservation
    private typealias Activity = AssistantDisplayActivity

    private let main = "aaaaaaaa-0000-0000-0000-000000000001"
    private let nonce = String(repeating: "a", count: 32)
    private let instance = String(repeating: "b", count: 32)
    private let runner = String(repeating: "c", count: 32)
    private let retryRevision = String(repeating: "d", count: 32)
    private let states = ["working", "free", "off", "unknown", "free", "working", "off"]

    private func row(_ n: Int) -> Object {
        ["id": "work-\(n)", "generation": "bbbbbbbb-0000-0000-0000-00000000000\(n)", "state": states[n % states.count]]
    }

    private func block(_ rows: [Object]? = nil) -> Object {
        ["schema": 1, "main_generation": main, "revision": 31, "extras": rows ?? [row(0)]]
    }

    func testDidNotStartIsReadAndNeverMatchesARunningExtra() throws {
        var entry = row(0)
        entry["state"] = "failed"
        let activity = try XCTUnwrap(Activity(block([entry])))
        XCTAssertEqual(activity.extras.first?.state, .failed)
        for (state, expected) in [("parked", true), ("waiting", true), ("running", false)] {
            let extras = Snapshot.Extras(state: .running, ownedSupervisor: true, rows: [
                .init(profile: "work-0", generation: activity.extras[0].generation, enabled: true, state: state,
                      canRetry: state == "parked")
            ], revision: retryRevision)
            XCTAssertEqual(activity.matches(extras, supervisor: true), expected, state)
        }
    }

    private func json(_ object: Object) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func socketReply(_ line: String) throws -> Object {
        let bytes = Data(line.utf8)
        return AppSocket.hostReply(try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? Object), line: bytes)
    }

    private struct Fixture {
        var raw: Object
        var seen: Driver.Seen
        var life: RunnerLifecycle
        var snapshot: Snapshot
        var answered: (nonce: String, instance: String)?

        func observation(ordinary: Bool = true, forRequest: Bool = false,
                         available: @autoclosure () -> Bool = true) -> Observation? {
            Observation(ordinary: ordinary, forRequest: forRequest, pass: seen.pass, records: seen.records, obs: seen.obs,
                        answered: answered, lifecycle: life, now: 10, available: available())
        }

        func publish(_ request: Observation, _ activity: Activity, at now: Double = 11,
                     records: Records? = nil, intent: Stored<Intent>? = nil, confirmed: Bool = true) -> Activity? {
            request.publication(activity, seen: seen, snapshot: snapshot, records: records ?? seen.records,
                                intent: intent ?? seen.obs.intent, lifecycle: life, now: now, confirmed: confirmed)
        }
    }

    private func fixture(supervised: Bool = true) throws -> Fixture {
        var a = Adoption(executable: "/example/bin/tool", dataRoot: "/example/data", hostedConsent: true,
                         hostedEstablished: true, permissionsPassed: "full")
        a.adoptionID = String(repeating: "e", count: 32)
        let intent = Intent(desired: .running, counter: 8, writer: "starter", requestID: "on", at: 20)
        let process = ProcessIdentity(pid: 88, startTime: 50, boot: "boot")
        let image = Proc.Image(pid: process.pid, version: 7, token: [0, 10, 0, 0, 0, 88, 0, 7])
        let launch = LaunchRecord(nonce: nonce, phase: .running, process: process, intentCounter: intent.counter)
        let records = Records(adoption: .value(a), launch: .value(launch))
        func file(_ n: UInt64) -> ItemIdentity { ItemIdentity(device: 1, inode: n, type: 0, owner: 10) }
        let local = RunnerBinding.Local(support: file(1), data: file(2), host: file(3), lock: file(4),
            executable: file(5), seconds: 1, nanos: 6, records: records, primary: .hosted(file(6), image, process, nonce))
        let rows = supervised ? (0..<7).map(row) : [row(2)]
        let facts: Object = ["runner_api": 1, "registry": true, "has_extras": true, "main_generation": main,
                             "supervisor": supervised]
        let updates: Object = ["schema": 1, "managed": true, "generation": 4, "host_report_at": 80,
                               "executable": a.executable, "active": NSNull()]
        let reply: Object = [
            "type": "host_status_result", "host_api": 1, "capabilities": ["unified_updates"],
            "instance_id": instance, "pid": 88, "start_time": 50, "image": 3,
            "owner": ["kind": "host", "tty": false, "nonce": nonce] as Object,
            "admission": "open", "mode": "full", "data_root": a.dataRoot, "intent_counter": 8,
            "updates": updates, "assistants": facts, "display_activity": block(rows)
        ]
        let raw = try socketReply(json(reply))
        let owner = try XCTUnwrap(OwnerStatus.decode(raw))
        let context = RunnerContext(adoption: a, mainGeneration: main, intent: intent, cdhash: String(repeating: "f", count: 40),
            hasExtras: true, supervisor: supervised, owner: RunnerContext.Owner(owner), ownership: String(repeating: "1", count: 64))
        let activity = try XCTUnwrap(Activity(raw["display_activity"]))
        let children = activity.extras.reversed().enumerated().map { index, entry in
            let enabled = entry.state != .off
            return RunnerRow(profile: entry.id, generation: entry.generation, enabled: enabled,
                             state: enabled ? .running : .disabled,
                             instance: enabled ? String(repeating: String(index), count: 32) : nil)
        }
        var life = RunnerLifecycle()
        life.scope = .standard(context, local)
        life.reply = supervised ? .running(instance: runner, children: children) : .absent(children)
        life.armed = supervised ? runner : nil
        life.revision = supervised ? retryRevision : nil
        life.nextCheck = 18
        var obs = Observations(now: 90, intent: .value(intent), recorded: .alive(stopped: false),
                               spawnedByThisStarter: true, answering: owner.core, leaseHeld: true,
                               boot: process.boot, supervisor: supervised)
        obs.ownInstance = instance
        obs.ownedExtras = supervised
        let seen = Driver.Seen(pass: 9, records: records, obs: obs, owner: owner, peerImage: image,
                               verifiedInstallation: true, reportAdoptionID: a.adoptionID, ownerObservedAt: 10,
                               stored: nil, extras: life.snapshot(stopping: false, busy: false))
        var s = Snapshot.empty(at: 91)
        s.view = "running"
        s.pass = seen.pass
        s.begun = seen.pass
        s.starter = "starter"
        s.observed = true
        s.adoptionAbsent = false
        s.adoption = .init(executable: a.executable, dataRoot: a.dataRoot, hostedConsent: true,
                           hostedEstablished: true, permissionsPassed: a.permissionsPassed, cliVersion: owner.version)
        s.desired = "running"
        s.intentCounter = intent.counter
        s.launch = .init(phase: "running")
        s.owner = owner
        s.ownerObservedAt = seen.ownerObservedAt
        s.ownerIsOwnChild = true
        s.ownerParentedHere = true
        s.leaseHeld = true
        s.lastGeneration = 4
        s.extras = seen.extras
        return Fixture(raw: raw, seen: seen, life: life, snapshot: s, answered: (nonce, instance))
    }

    private func ordinaryFixture(supervised: Bool = true, version: String = "1.2.3-dev",
                                 managed: Bool = false) throws -> Fixture {
        var f = try fixture(supervised: supervised)
        let scope = try XCTUnwrap(f.life.scope)
        var context = try XCTUnwrap(scope.standardContext)
        context.ordinaryVersion = version
        f.life.scope = .standard(context, scope.local)
        f.raw["version"] = version
        var updates = try XCTUnwrap(f.raw["updates"] as? Object)
        updates["managed"] = managed
        if !managed { updates["host_report_at"] = nil }
        f.raw["updates"] = updates
        f.raw = try socketReply(json(f.raw))
        let owner = try XCTUnwrap(OwnerStatus.decode(f.raw))
        f.seen.owner = owner
        f.seen.obs.answering = owner.core
        f.snapshot.owner = owner
        f.snapshot.adoption?.cliVersion = owner.version
        return f
    }

    private func publication(_ f: Fixture, _ request: Observation, _ value: Activity, at now: Double = 11,
                             confirmed: @autoclosure () -> Bool = false,
                             resumed: @autoclosure () -> Bool = true) -> Activity? {
        request.publication(value, seen: f.seen, snapshot: f.snapshot, records: f.seen.records,
                            intent: f.seen.obs.intent, lifecycle: f.life, now: now,
                            confirmed: confirmed(), resumed: resumed())
    }

    func testOrdinaryDisplayResumedLaunchWithoutReportAndOriginalExpiryAcrossXPC() throws {
        for supervised in [true, false] {
            var f = try ordinaryFixture(supervised: supervised)
            let request = try XCTUnwrap(f.observation())
            XCTAssertTrue(request.context.ordinary)
            XCTAssertEqual(f.seen.owner?.updates?.managed, false)
            XCTAssertNil(f.seen.owner?.updates?.hostReportAt)
            let value = try XCTUnwrap(request.read(f.raw))
            XCTAssertTrue(request.accepts(value, seen: f.seen, lifecycle: f.life, now: 11))
            f.snapshot.displayActivity = value
            XCTAssertNil(f.snapshot.displayActivity(at: 11))
            f.snapshot.displayActivity = nil
            XCTAssertNil(f.publish(request, value, confirmed: true))
            var reports = 0, launches = 0
            func report() -> Bool { reports += 1; return true }
            func launch() -> Bool { launches += 1; return true }
            XCTAssertNil(publication(f, request, value, confirmed: report(), resumed: false))
            XCTAssertNil(publication(f, request, value, at: 12.501, confirmed: report(), resumed: launch()))
            let published = try XCTUnwrap(publication(f, request, value, at: 12.5, confirmed: report(), resumed: launch()))
            XCTAssertEqual(reports, 0)
            XCTAssertEqual(launches, 1)
            XCTAssertEqual(published.extras, value.extras)
            XCTAssertEqual(published.revision, 31)
            f.snapshot.displayActivity = published
            let data = HostXPCCodec.encode(HostReply(code: "ok", snapshot: f.snapshot))
            let decoded = try XCTUnwrap(HostXPCCodec.decodeReply(data)?.snapshot)
            XCTAssertEqual(decoded, f.snapshot)
            XCTAssertEqual(decoded.ownerObservedAt, 10)
            XCTAssertEqual(decoded.displayActivity(at: 12.5), published)
            XCTAssertNil(decoded.displayActivity(at: 12.5001))
            XCTAssertNil(decoded.displayActivity(at: 9.99))
            XCTAssertEqual(UpdateRoute(decoded, enabled: true), .reportFirst)
        }
    }

    func testOrdinaryDisplayManagedAndLegacySamplesCannotSwitchProofs() throws {
        let f = try ordinaryFixture(managed: true)
        let request = try XCTUnwrap(f.observation())
        let value = try XCTUnwrap(request.read(f.raw))
        var launches = 0
        func launch() -> Bool { launches += 1; return true }
        XCTAssertNil(publication(f, request, value, confirmed: false, resumed: launch()))
        XCTAssertEqual(publication(f, request, value, confirmed: true, resumed: launch()), value)
        XCTAssertEqual(launches, 0)
        for report in [nil, 49, 91, 86_500] as [Int?] {
            var bad = f
            bad.seen.owner?.updates?.hostReportAt = report
            bad.snapshot.owner = bad.seen.owner
            XCTAssertNil(publication(bad, request, value, confirmed: true))
        }
        var stale = f
        stale.seen.obs.now = 86_480
        stale.snapshot.at = 86_480
        XCTAssertNil(publication(stale, request, value, confirmed: true))

        let local = try ordinaryFixture()
        let localRequest = try XCTUnwrap(local.observation())
        let localValue = try XCTUnwrap(localRequest.read(local.raw))
        XCTAssertFalse(request.accepts(value, seen: local.seen, lifecycle: local.life, now: 11))
        XCTAssertNil(publication(local, request, value, confirmed: true))
        XCTAssertNil(publication(f, request, localValue, confirmed: true))
        var changed = f.snapshot
        changed.displayActivity = value
        changed.owner?.updates?.managed = false
        XCTAssertNil(changed.displayActivity(at: 11))
        changed.owner?.updates?.hostReportAt = nil
        XCTAssertNil(changed.displayActivity(at: 11))
        let legacy = try fixture()
        let old = try XCTUnwrap(legacy.observation())
        XCTAssertFalse(old.context.ordinary)
        XCTAssertNil(old.read(local.raw))
        var unpinned = local
        unpinned.life = legacy.life
        XCTAssertNil(publication(unpinned, old, localValue, confirmed: true))
        changed.displayActivity = try XCTUnwrap(Activity(local.raw["display_activity"]))
        XCTAssertNil(changed.displayActivity(at: 11))
    }

    func testOrdinaryDisplayRequiresUnambiguousWireFacts() throws {
        let f = try ordinaryFixture()
        let request = try XCTUnwrap(f.observation())
        let updates = try XCTUnwrap(f.raw["updates"] as? Object)
        let bad: [(String, Any?)] = [
            ("managed", nil), ("managed", NSNull()), ("managed", "not_known"), ("managed", 0),
            ("host_report_at", 80), ("host_report_at", 0), ("host_report_at", "not_known"),
            ("host_report_at", false), ("host_report_at", -1), ("host_report_at", [:] as Object),
            ("active", nil), ("active", "not_known"), ("active", ["id": "update"]),
            ("app_step_wanted", [:] as Object), ("app_step_wanted", "not_known"),
            ("app_step_wanted", ["id": "update", "step_gen": 1, "offer_id": "offer"] as Object)
        ]
        for (key, item) in bad {
            var raw = f.raw, changed = updates
            changed[key] = item
            raw["updates"] = changed
            XCTAssertNil(request.read(try socketReply(json(raw))), key)
        }
        for version in [nil, "", "1.2.4-dev", "not_known"] as [String?] {
            var raw = f.raw
            raw["version"] = version
            XCTAssertNil(request.read(raw))
        }
        for version in ["", "not_known"] {
            let unknown = try ordinaryFixture(version: version)
            XCTAssertNil(unknown.observation()?.read(unknown.raw))
        }
        var raw = f.raw, empty = updates
        empty["host_report_at"] = NSNull()
        empty["app_step_wanted"] = NSNull()
        raw["updates"] = empty
        let value = try XCTUnwrap(request.read(try socketReply(json(raw))))
        XCTAssertNotNil(publication(f, request, value))
    }

    func testOrdinaryDisplayRejectsChangedScopePeerAndUpdateState() throws {
        let f = try ordinaryFixture()
        let request = try XCTUnwrap(f.observation())
        let value = try XCTUnwrap(request.read(f.raw))
        let scope = try XCTUnwrap(f.life.scope)
        let context = try XCTUnwrap(scope.standardContext)
        let local = scope.local
        let moved = RunnerBinding.Local(support: local.support, data: local.host, host: local.data,
            lock: local.lock, executable: local.executable, seconds: local.seconds, nanos: local.nanos,
            records: local.records, primary: local.primary)
        var other = context
        other.ownership = String(repeating: "2", count: 64)
        let wanted = OwnerUpdates.Wanted(id: "update", stepGen: 1, offerID: "offer")
        let active = try XCTUnwrap(OwnerUpdates.Intent.parse(["id": "update"]))
        let changes: [(inout Fixture) -> Void] = [
            { $0.life.scope = .standard(context, moved) }, { $0.life.scope = .standard(other, local) },
            { $0.life.scope = nil },
            { $0.life.reply = .foreign }, { $0.life.revision = nil }, { $0.life.nextCheck += 1 },
            { $0.seen.pass += 1 }, { $0.seen.ownerObservedAt = 11 },
            { $0.seen.peerImage?.version += 1 }, { $0.seen.verifiedInstallation = false },
            { $0.seen.reportAdoptionID = nil }, { $0.seen.records.pending = .notKnown },
            { $0.seen.obs.inheritedHost = true }, { $0.seen.obs.spawnedByThisStarter = false },
            { $0.seen.obs.shuttingDown = true }, { $0.seen.obs.boot = "other" }, { $0.seen.obs.exit = .notKnown },
            { $0.seen.obs.now = 49 },
            { $0.seen.obs.leaseHeld = false }, { $0.seen.obs.leaseNotKnown = true },
            { $0.seen.obs.ownedExtras = false }, { $0.seen.obs.supervisorNotKnown = true },
            { $0.seen.owner?.version = "1.2.4-dev" }, { $0.seen.owner?.image = 4 },
            { $0.seen.owner?.updates = nil }, { $0.seen.owner?.updates?.managed = nil },
            { $0.seen.owner?.updates?.managed = true }, { $0.seen.owner?.updates?.hostReportAt = 80 },
            { $0.seen.owner?.updates?.generation = 5 }, { $0.seen.owner?.updates?.executable = "/other" },
            { $0.seen.owner?.updates?.explicitlyIdle = nil }, { $0.seen.owner?.updates?.explicitlyIdle = false },
            { $0.seen.owner?.updates?.activeUnreadable = true }, { $0.seen.owner?.updates?.active = active },
            { $0.seen.owner?.updates?.appStepWanted = wanted }
        ]
        for (index, change) in changes.enumerated() {
            var bad = f
            change(&bad)
            bad.snapshot.owner = bad.seen.owner
            XCTAssertFalse(request.accepts(value, seen: bad.seen, lifecycle: bad.life, now: 11), "case \(index)")
            XCTAssertNil(publication(bad, request, value, confirmed: true), "case \(index)")
        }
        var peer = Proc.Info(pid: 88, startTime: 50, stopped: false, zombie: false, uid: 10, pgid: 88, ppid: 42)
        XCTAssertTrue(request.matchesPeer(peer, parent: 42))
        peer.ppid = 1
        XCTAssertFalse(request.matchesPeer(peer, parent: 42))
    }

    func testOrdinaryDisplayComparesVersionBytesThroughout() throws {
        let version = "1.2.3-\u{e9}", replacement = "1.2.3-e\u{301}"
        XCTAssertEqual(version, replacement)
        var f = try ordinaryFixture(version: version)
        let request = try XCTUnwrap(f.observation())
        let value = try XCTUnwrap(request.read(f.raw))
        let published = try XCTUnwrap(publication(f, request, value))
        let scope = try XCTUnwrap(f.life.scope)
        var context = try XCTUnwrap(scope.standardContext)
        context.ordinaryVersion = replacement
        f.life.scope = .standard(context, scope.local)
        XCTAssertFalse(request.accepts(value, seen: f.seen, lifecycle: f.life, now: 11))
        f.life.scope = scope
        f.raw["version"] = replacement
        XCTAssertNil(request.read(f.raw))
        f.snapshot.owner?.version = replacement
        XCTAssertNil(publication(f, request, value))
        f.seen.owner?.version = replacement
        XCTAssertFalse(request.accepts(value, seen: f.seen, lifecycle: f.life, now: 11))
        f.snapshot.adoption?.cliVersion = replacement
        f.snapshot.displayActivity = published
        XCTAssertNil(f.snapshot.displayActivity(at: 11))
    }

    func testOrdinaryDisplayRechecksPublicationAndTransportedPinsAtUse() throws {
        let f = try ordinaryFixture()
        let request = try XCTUnwrap(f.observation())
        let value = try XCTUnwrap(request.read(f.raw))
        var s = f.snapshot
        s.displayActivity = try XCTUnwrap(publication(f, request, value))
        let decoded = try JSONDecoder().decode(Snapshot.self, from: HostXPCCodec.encode(s))
        XCTAssertNotNil(decoded.displayActivity(at: 11))
        let changes: [(inout Snapshot) -> Void] = [
            { $0.ownerParentedHere = false }, { $0.ownerParentedHere = nil }, { $0.ownerIsOwnChild = false },
            { $0.observed = false }, { $0.recordsReadable = false }, { $0.leaseNotKnown = true },
            { $0.leaseHeld = false }, { $0.launch?.hold = "blocked" }, { $0.shuttingDown = true },
            { $0.pending = .init(id: "move", kind: "move", phase: "pending") },
            { $0.lastGeneration = nil }, { $0.adoption?.cliVersion = nil }, { $0.adoption?.permissionsPassed = "less" },
            { $0.engineSubmissionID = "update" }, { $0.engineSubmissionRefused = true }, { $0.engineCheckUnreadable = true },
            { $0.appStepInProgress = .init(id: "update", stepGen: 1, offerID: "offer") },
            { $0.owner?.updates?.managed = nil }, { $0.owner?.updates?.hostReportAt = 80 },
            { $0.owner?.updates?.managed = true; $0.owner?.updates?.hostReportAt = 80 },
            { $0.owner?.updates?.explicitlyIdle = nil }, { $0.owner?.updates?.activeUnreadable = true },
            { $0.owner?.updates?.appStepWanted = .init(id: "update", stepGen: 1, offerID: "offer") },
            { $0.owner?.pid = 89 }, { $0.owner?.startTime = 51 }, { $0.owner?.image = 4 },
            { $0.owner?.instanceID = String(repeating: "c", count: 32) },
            { $0.owner?.updates?.generation = 5; $0.lastGeneration = 5 },
            { $0.owner?.intentCounter = 9; $0.intentCounter = 9 },
            { $0.owner?.dataRoot = "/other"; $0.adoption?.dataRoot = "/other" },
            { $0.owner?.updates?.executable = "/other"; $0.adoption?.executable = "/other" },
            { $0.at = 49 }, { $0.ownerObservedAt = 11 }, { $0.pass = 10; $0.begun = 10 }
        ]
        for (index, change) in changes.enumerated() {
            var bad = f
            change(&bad.snapshot)
            XCTAssertNil(publication(bad, request, value), "case \(index)")
            var stale = decoded
            change(&stale)
            XCTAssertNil(stale.displayActivity(at: 11), "case \(index)")
        }
        var stale = decoded
        stale.starter = "other"
        XCTAssertNil(stale.displayActivity(at: 11))
        stale = decoded
        stale.begun = 10
        XCTAssertNil(stale.displayActivity(at: 11))
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: HostXPCCodec.encode(s)) as? Object)
        var display = try XCTUnwrap(object["displayActivity"] as? Object)
        display["ordinary"] = NSNull()
        object["displayActivity"] = display
        let damaged = try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(damaged.owner, s.owner)
        XCTAssertNil(damaged.displayActivity(at: 11))
    }

    func testDisplayActivitySevenProfilesAllStatesAndIndependentRevisions() throws {
        let f = try fixture()
        let request = try XCTUnwrap(f.observation())
        let value = try XCTUnwrap(request.read(f.raw))
        XCTAssertEqual(f.publish(request, value), value)
        XCTAssertEqual(value.mainGeneration, main)
        XCTAssertEqual(value.revision, 31)
        XCTAssertEqual(value.extras.map(\.id), (0..<7).map { "work-\($0)" })
        XCTAssertEqual(value.extras.map { $0.state.rawValue }, states)
        XCTAssertEqual(f.snapshot.extras?.revision, retryRevision)
        XCTAssertEqual(value.extras.first?.generation, row(0)["generation"] as? String)
        let down = try fixture(supervised: false)
        let other = try XCTUnwrap(down.observation())
        let off = try XCTUnwrap(other.read(down.raw))
        XCTAssertEqual(down.publish(other, off)?.extras.first?.state, .off)
    }

    func testDisplayActivityOnlyOrdinaryEligibleRequestsOptIn() throws {
        let f = try fixture()
        let body = Observation.request(try XCTUnwrap(f.observation()))
        XCTAssertEqual(Set(body.keys), ["type", "display_activity_api"])
        XCTAssertEqual(OwnerActivity.count(body["display_activity_api"]), 1)
        XCTAssertEqual(body["type"] as? String, "host_status")
        var probes = 0
        func probe() -> Bool { probes += 1; return true }
        XCTAssertNil(f.observation(ordinary: false, available: probe()))
        XCTAssertNil(f.observation(forRequest: true, available: probe()))
        let changes: [(inout Fixture) -> Void] = [
            { $0.life = RunnerLifecycle() }, { $0.life.scope = nil }, { $0.life.nextCheck = 10 },
            { $0.life.reply = .foreign }, { $0.life.armed = nil }, { $0.life.confirming = true },
            { $0.answered = nil }, { $0.answered?.instance = "other" }, { $0.answered?.nonce = "other" },
            { $0.seen.records.pending = .notKnown }, { $0.seen.records.launch = .absent },
            { $0.seen.records.adoption = .notKnown }, { $0.seen.obs.intent = .absent },
            { $0.seen.obs.shuttingDown = true }, { $0.seen.obs.recorded = .alive(stopped: true) },
            { $0.seen.obs.spawnedByThisStarter = false }
        ]
        for change in changes {
            var rejected = f
            change(&rejected)
            let request = Observation.request(rejected.observation(available: probe()))
            XCTAssertEqual(request as? [String: String], ["type": "host_status"])
        }
        XCTAssertEqual(probes, 0)
        XCTAssertNil(f.observation(available: false))
        let scope = try XCTUnwrap(f.life.scope)
        let context = try XCTUnwrap(scope.standardContext)
        var solo = context
        solo.hasExtras = false
        var changed = f
        changed.life.scope = .standard(solo, scope.local)
        XCTAssertNil(changed.observation())
    }

    func testDisplayActivityLegacyAndInvalidDataLeaveOwnerAlone() throws {
        let f = try fixture()
        let request = try XCTUnwrap(f.observation())
        for bad in [nil, NSNull(), false, "working", ["schema": 1], block([])] as [Any?] {
            var raw = f.raw
            raw["display_activity"] = bad
            let reply = try socketReply(json(raw))
            XCTAssertNil(request.read(reply))
            XCTAssertEqual(OwnerStatus.decode(reply), f.seen.owner)
        }
        XCTAssertNil(f.snapshot.displayActivity(at: 10))
        XCTAssertEqual(f.snapshot.extras?.state, .running)
        XCTAssertEqual(UpdateRoute(f.snapshot, enabled: true), .unified)
    }

    func testDisplayActivityRequiresSameLiveParentedPeer() throws {
        let f = try fixture()
        let request = try XCTUnwrap(f.observation())
        let peer = Proc.Info(pid: 88, startTime: 50, stopped: false, zombie: false, uid: 10, pgid: 88, ppid: 42)
        XCTAssertTrue(request.matchesPeer(peer, parent: 42))
        XCTAssertFalse(request.matchesPeer(nil, parent: 42))
        let changes: [(inout Proc.Info) -> Void] = [
            { $0.pid = 89 }, { $0.startTime += 1 }, { $0.ppid = 1 },
            { $0.uid = 12 }, { $0.stopped = true }, { $0.zombie = true }
        ]
        for change in changes {
            var other = peer
            change(&other)
            XCTAssertFalse(request.matchesPeer(other, parent: 42))
        }
    }

    func testDisplayActivityStrictShapeNumbersAndIdentities() throws {
        for revision in [1, 9_007_199_254_740_991] {
            var value = block()
            value["revision"] = revision
            XCTAssertEqual(Activity(value)?.revision, revision)
        }
        for key in ["schema", "revision", "main_generation", "extras"] {
            var value = block()
            value[key] = nil
            XCTAssertNil(Activity(value))
        }
        let fields: [(String, Any)] = [
            ("schema", true), ("schema", 1.0), ("schema", 2), ("schema", "1"), ("revision", true),
            ("revision", 31.0), ("revision", "31"), ("revision", 0), ("revision", -1),
            ("revision", 9_007_199_254_740_992), ("revision", Int.max), ("main_generation", main.uppercased()),
            ("main_generation", "bad"), ("extras", [] as [Object]), ("extras", (0..<8).map(row)),
            ("extras", [row(0), row(0)])
        ]
        for (key, bad) in fields {
            var value = block()
            value[key] = bad
            XCTAssertNil(Activity(value), key)
        }
        for key in ["id", "generation"] {
            var invalid = row(0)
            invalid[key] = nil
            XCTAssertNil(Activity(block([invalid])))
        }
        let invalidIDs = ["", "default", "all", "shared", "profiles", "-x", "Work", "work\n", "a_b",
                          "x/y", "é", String(repeating: "x", count: 25)]
        let changes: [(String, Any)] = [
            ("generation", main), ("generation", "bad"), ("generation", main.uppercased()),
            ("generation", try XCTUnwrap(row(1)["generation"])), ("id", "work-1")
        ]
        for (key, bad) in changes + invalidIDs.map({ ("id", $0 as Any) }) {
            var invalid = row(0)
            invalid[key] = bad
            XCTAssertNil(Activity(block([invalid, row(1)])), key)
        }
    }

    func testDisplayActivityOfANewerCLIReadsAnUnknownStateAsOff() throws {
        var known = row(0), other = row(1), blank = row(2)
        known["since"] = ["at": 5, "by": ["phone"]] as Object
        other["state"] = "dreaming"
        blank["state"] = nil
        var value = block([known, other, blank])
        value["weather"] = ["sunny"]
        let activity = try XCTUnwrap(Activity(value))
        XCTAssertEqual(activity.extras.map(\.state), [.working, .off, .off])
        XCTAssertEqual(activity.extras.map(\.id), ["work-0", "work-1", "work-2"])
        // The runner may well have it running: only a word this app knows can contradict that. The same
        // holds in the window, which gets the sample from the starter.
        let sent = try JSONDecoder().decode(Activity.self, from: JSONEncoder().encode(activity))
        XCTAssertEqual(sent, activity)
        var off = value
        off["extras"] = [known, row(2)]
        for (sample, expected) in [(activity, true), (sent, true), (try XCTUnwrap(Activity(off)), false)] {
            // Nor does a runner that could not tell contradict any of it.
            for (state, result) in [("running", expected), ("unknown", true)] {
                let extras = Snapshot.Extras(state: .running, ownedSupervisor: true, rows: sample.extras.map {
                    .init(profile: $0.id, generation: $0.generation, enabled: true, state: state, canRetry: false)
                }, revision: retryRevision)
                XCTAssertEqual(sample.matches(extras, supervisor: true), result, state)
            }
        }
    }

    func testDisplayActivityAmbiguousSocketLineWithholdsEvidence() throws {
        let f = try fixture()
        let request = try XCTUnwrap(f.observation())
        let original = try json(f.raw)
        let replacements = [
            (#""display_activity":"#, #""display_activity":null,"display_\u0061ctivity":"#),
            (#""revision":31"#, #""revision":1,"revisi\u006fn":31"#),
            (#""state":"working""#, #""state":"free","st\u0061te":"working""#),
            (#""revision":31"#, #""revision":31.0"#),
            (#""revision":31"#, #""revision":31e0"#),
            (#""host_api":1"#, #""host_api":1,"host_api":1"#)
        ]
        for (part, replacement) in replacements {
            let line = original.replacingOccurrences(of: part, with: replacement)
            XCTAssertNotEqual(original, line)
            let raw = try socketReply(line)
            XCTAssertNil(raw["display_activity"])
            XCTAssertNil(request.read(raw))
            let legacy = try XCTUnwrap(OwnerStatus.decode(raw))
            XCTAssertEqual(legacy.core, f.seen.owner?.core)
            XCTAssertEqual(legacy.updates, f.seen.owner?.updates)
            XCTAssertNil(legacy.runner)
            XCTAssertNil(legacy.intentCounter)
        }
    }

    func testDisplayActivityExplicitHostedFactsAndMatchingRowsRequired() throws {
        let f = try fixture()
        let request = try XCTUnwrap(f.observation())
        for field in ["mode", "admission", "owner", "pid", "host_api", "start_time", "type"] {
            var raw = f.raw
            raw[field] = nil
            XCTAssertNil(request.read(raw), field)
        }
        let replacements: [(String, Any)] = [
            ("error", "failed"), ("refused", "stale"), ("ok", false),
            ("mode", "pairing"), ("admission", "closing"), ("host_api", true), ("pid", 88.0),
            ("owner", ["kind": "host", "tty": false, "nonce": "other"] as Object),
            ("owner", ["kind": "host", "tty": true, "nonce": nonce] as Object)
        ]
        for (key, value) in replacements {
            var raw = f.raw
            raw[key] = value
            XCTAssertNil(request.read(raw))
        }
        var wrong = block()
        wrong["main_generation"] = row(7)["generation"]
        var raw = f.raw
        raw["display_activity"] = wrong
        XCTAssertNil(request.read(raw))
        let missing = try XCTUnwrap(Activity(block()))
        XCTAssertNil(f.publish(request, missing))
        for (key, replacement) in [("id", "other"), ("generation", "cccccccc-0000-0000-0000-000000000001"),
                                   ("state", "off")] {
            var rows = (0..<7).map(row)
            rows[0][key] = replacement
            let changed = try XCTUnwrap(Activity(block(rows)))
            XCTAssertNil(f.publish(request, changed))
        }
    }

    func testDisplayActivityRejectsChangedProofAndPublication() throws {
        let f = try fixture()
        let request = try XCTUnwrap(f.observation())
        let value = try XCTUnwrap(request.read(f.raw))
        let changes: [(inout Fixture) -> Void] = [
            { $0.seen.pass += 1 }, { $0.seen.ownerObservedAt = nil }, { $0.seen.verifiedInstallation = false },
            { $0.seen.reportAdoptionID = nil }, { $0.seen.peerImage = nil }, { $0.seen.peerImage?.version += 1 },
            { $0.seen.obs.leaseNotKnown = true }, { $0.seen.obs.leaseHeld = false }, { $0.seen.obs.ownedExtras = false },
            { $0.seen.obs.recorded = .gone }, { $0.seen.obs.inheritedHost = true }, { $0.seen.obs.ownInstance = "other" },
            { $0.seen.obs.supervisorNotKnown = true }, { $0.seen.owner?.mode = "pairing" },
            { $0.seen.owner?.instanceID = "other" }, { $0.seen.owner?.image = 4 },
            { $0.seen.owner?.intentCounter = 9 }, { $0.seen.owner?.capabilities = [] },
            { $0.seen.owner?.dataRoot = "/other" }, { $0.seen.owner?.registry = false },
            { $0.seen.owner?.updates?.managed = false }, { $0.seen.owner?.updates?.generation = 5 },
            { $0.seen.owner?.updates?.hostReportAt = nil }, { $0.seen.owner?.updates?.executable = "/other" },
            { $0.seen.owner?.runner = nil }, { $0.seen.extras = nil }, { $0.life.scope = nil },
            { $0.life.armed = nil }, { $0.life.revision = nil }, { $0.life.failures = 1 },
            { $0.life.reply = .foreign }, { $0.life.nextCheck += 1 }
        ]
        for (index, change) in changes.enumerated() {
            var changed = f
            change(&changed)
            XCTAssertFalse(request.accepts(value, seen: changed.seen, lifecycle: changed.life, now: 11), "case \(index)")
        }
        let publishing: [(inout Snapshot) -> Void] = [
            { $0.shuttingDown = true }, { $0.ownerParentedHere = false }, { $0.ownerIsOwnChild = false },
            { $0.observed = false }, { $0.recordsReadable = false }, { $0.pass = 8 }, { $0.view = "supervised" },
            { $0.ownerObservedAt = 11 }, { $0.intentCounter = 9 }, { $0.desired = "stopped" },
            { $0.lastGeneration = nil }, { $0.owner = nil }, { $0.extras = nil }, { $0.launch?.phase = "ended" },
            { $0.adoption?.dataRoot = "/other" }, { $0.adoption?.permissionsPassed = "less" }
        ]
        for change in publishing {
            var changed = f
            change(&changed.snapshot)
            XCTAssertNil(changed.publish(request, value))
        }
        var current = f.seen.records
        var launch = try XCTUnwrap(current.launch.value)
        launch.nonce = "replacement"
        current.launch = .value(launch)
        XCTAssertNil(f.publish(request, value, records: current))
        current = f.seen.records
        var adoption = try XCTUnwrap(current.adoption.value)
        adoption.adoptionID = nil
        current.adoption = .value(adoption)
        XCTAssertNil(f.publish(request, value, records: current))
        var intent = try XCTUnwrap(f.seen.obs.intent.value)
        intent.writer = "other"
        XCTAssertNil(f.publish(request, value, intent: .value(intent)))
        intent.desired = .stopped
        XCTAssertNil(f.publish(request, value, intent: .value(intent)))
        XCTAssertNil(f.publish(request, value, confirmed: false))
    }

    func testDisplayActivityOriginalAgeAndLatePublication() throws {
        var f = try fixture()
        let request = try XCTUnwrap(f.observation())
        let value = try XCTUnwrap(request.read(f.raw))
        XCTAssertEqual(f.publish(request, value, at: 12.5), value)
        for now in [9.99, 12.5001, Double.nan, Double.infinity] {
            XCTAssertNil(f.publish(request, value, at: now))
        }
        f.life.nextCheck = 11
        let expiring = try XCTUnwrap(f.observation())
        XCTAssertNil(f.publish(expiring, value, at: 11))
        var s = f.snapshot
        s.displayActivity = value
        s.at += 1
        XCTAssertEqual(s.displayActivity(at: 12.5), value)
        XCTAssertNil(s.displayActivity(at: 12.501))
        XCTAssertNil(s.displayActivity(at: 9))
        s.begun = 10
        XCTAssertNil(s.displayActivity(at: 11))
        for stamp in [nil, -1, Double.nan, Double.infinity] as [Double?] {
            XCTAssertFalse(Activity.fresh(stamp, now: 0))
        }
    }

    func testDisplayActivitySnapshotTransportAndBackwardCompatibility() throws {
        let f = try fixture()
        let legacy = HostXPCCodec.encode(f.snapshot)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: legacy) as? Object)
        XCTAssertNil(object["displayActivity"])
        XCTAssertEqual(try JSONDecoder().decode(Snapshot.self, from: legacy), f.snapshot)
        var s = f.snapshot
        let request = try XCTUnwrap(f.observation())
        let value = try XCTUnwrap(request.read(f.raw))
        s.displayActivity = f.publish(request, value)
        let reply = HostReply(code: "ok", snapshot: s)
        let decoded = try XCTUnwrap(HostXPCCodec.decodeReply(HostXPCCodec.encode(reply))?.snapshot)
        XCTAssertEqual(decoded, s)
        XCTAssertEqual(decoded.displayActivity(at: 11), value)
        XCTAssertNil(decoded.displayActivity(at: 12.501))
        XCTAssertEqual(decoded.ownerObservedAt, 10)
        XCTAssertEqual(decoded.owner, f.snapshot.owner)
        XCTAssertEqual(decoded.extras, f.snapshot.extras)
        XCTAssertEqual(UpdateRoute(decoded, enabled: true), UpdateRoute(f.snapshot, enabled: true))

        let line = try json(block())
        for replacement in [#""revision":true"#, #""revision":31.0"#, #""revision":1,"revision":31"#,
                            #""revision":0"#] {
            let bad = line.replacingOccurrences(of: #""revision":31"#, with: replacement)
            let bytes = Data(bad.utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(Activity.self, from: JSONEncoder().encode(bytes)))
            var malformed = object
            malformed["displayActivity"] = bytes.base64EncodedString()
            let data = try JSONSerialization.data(withJSONObject: malformed)
            XCTAssertEqual(try JSONDecoder().decode(Snapshot.self, from: data), f.snapshot)
        }
    }
}
