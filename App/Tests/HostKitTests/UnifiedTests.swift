import Darwin
import XCTest
import StarterCore
@testable import HostKit

private typealias Object = [String: Any]
private let admission = String(repeating: "a", count: 32)

private func status(_ updates: Object, executable: String = "/private/test/engine", root: String = "/private/test/data") -> Snapshot {
    var s = Snapshot.empty(at: 100)
    s.adoption = .init(executable: executable, dataRoot: root, hostedConsent: true, hostedEstablished: true,
                       permissionsPassed: "full", cliVersion: nil)
    s.adoption?.adoptionID = "0123456789abcdef0123456789abcdef"
    s.observed = true
    s.ownerIsOwnChild = true
    s.ownerParentedHere = true
    s.owner = OwnerStatus.decode(["instance_id": "owner", "image": 1, "pid": 42, "start_time": 34,
                                  "owner": ["kind": "host"], "capabilities": ["unified_updates"],
                                  "data_root": root, "updates": updates])
    return s
}

private func intent(_ state: String = "waiting", outcome: Any = NSNull()) -> Object {
    let step: Object = ["kind": "cli", "state": state, "outcome": outcome, "step_gen": 3]
    return ["id": admission, "steps": [step], "waiting_for": "free", "origin": "telegram",
            "created": 23, "updated": 45, "recipients": 2]
}

private func verified(_ digest: String, serial: Int) -> UpdateNotice {
    let artifact = AppManifest.Artifact(url: URL(fileURLWithPath: "/private/test/unused"), sha256: digest, size: 1)
    let now = Date().addingTimeInterval(-1)
    let manifest = AppManifest(sequence: 20, version: "2.0.0", published: now, expires: now.addingTimeInterval(3600),
                               zip: artifact, dmg: artifact, teamID: "test", bundleID: "test", starterID: "starter",
                               appCDHash: String(repeating: "1", count: 40), starterCDHash: String(repeating: "2", count: 40),
                               minMacOS: MacOSVersion(major: 15, minor: 0, patch: 0), hostAPI: 7, digest: digest)
    let offer = UpdateOffer(product: "test", manifest: manifest, stateSequence: 4, eligibleAt: now, checkedAt: now, decideBefore: 100)
    return UpdateNotice(UpdateCheckReport(outcome: .offer(offer), clockBehind: false, checkedAt: now), serial: serial)
}

final class UnifiedWireTests: XCTestCase {
    func testAllStepStatesWaitAndCancellation() throws {
        let states = ["pending_check", "waiting", "checking", "accepted", "deciding", "installing",
                      "restart_pending", "done", "failed", "cancelled", "revoked", "superseded", "future"]
        for (index, state) in states.enumerated() {
            let item = try XCTUnwrap(status(["schema": 1, "active": intent(state)]).updates?.active)
            XCTAssertEqual(item.steps.first?.state.rawValue, state == "future" ? "unknown" : state)
            XCTAssertEqual(item.steps.first?.stepGen, 3)
            XCTAssertEqual(item.waitingFor, ["waiting", "accepted"].contains(state) ? .free : nil)
            XCTAssertEqual(item.canCancel, index < 4)
            XCTAssertEqual(item.origin, .telegram)
            XCTAssertEqual(item.created, 23)
            XCTAssertEqual(item.updated, 45)
            XCTAssertEqual(item.recipients, 2)
        }
        var active = intent()
        active["steps"] = [["kind": "app", "state": "waiting"], ["kind": "cli", "state": "done"]]
        XCTAssertEqual(OwnerUpdates.Intent.parse(active)?.canCancel, false)
        active["steps"] = [42, ["kind": "cli", "state": "waiting"]] as [Any]
        XCTAssertEqual(OwnerUpdates.Intent.parse(active)?.steps.map(\.state), [.unknown, .waiting])
        XCTAssertEqual(OwnerUpdates.Intent.parse(active)?.canCancel, false)
    }

    func testCancellationIgnoresTerminalStepsButRequiresKnownSurvivingWork() throws {
        let engine = ["kind": "cli", "state": "waiting"]
        for state in ["done", "cancelled", "revoked", "superseded", "failed"] {
            let ended = ["kind": "app", "state": state, "outcome": state == "failed" ? "host_gone" : state]
            var active = intent()
            for steps in [[engine, ended], [ended, engine]] {
                active["steps"] = steps
                XCTAssertEqual(OwnerUpdates.Intent.parse(active)?.canCancel, true, state)
            }
            active["steps"] = [ended]
            XCTAssertEqual(OwnerUpdates.Intent.parse(active)?.canCancel, false, state)
        }
        for state in ["deciding", "installing", "restart_pending", "authorized", "future"] {
            var active = intent()
            let kind = state == "authorized" ? "app" : "cli"
            active["steps"] = [engine, ["kind": kind, "state": state]]
            XCTAssertEqual(OwnerUpdates.Intent.parse(active)?.canCancel, false, state)
        }
    }

    func testEveryOutcomeAndUnknown() throws {
        let codes = ["up_to_date", "done", "busy_return", "offline", "older_feed", "trust_refused", "manifest_invalid",
                     "no_build", "unwritable", "needs_newer_host", "revoked", "cancelled_user", "cancelled_stop", "wiped",
                     "stuck_recovery", "unknown_outcome", "terminal_owner", "superseded", "prerequisite_failed",
                     "not_started", "host_gone", "expired", "future"]
        for code in codes {
            var active = intent("failed", outcome: code)
            active["outcome"] = code
            let item = try XCTUnwrap(status(["schema": 1, "active": active]).updates?.active)
            XCTAssertEqual(item.steps.first?.outcome?.rawValue, code == "future" ? "failed" : code)
            XCTAssertEqual(item.outcome, item.steps.first?.outcome)
        }
        XCTAssertEqual(UpdateAnswer.refusal("not a known code"), .failed)
        XCTAssertEqual(UpdateAnswer.refusal("invalid_token"), .offerChanged)
        XCTAssertEqual(UpdateAnswer.refusal("stale_generation"), .staleGeneration)
        XCTAssertEqual(UpdateAnswer.refusal("up_to_date"), .upToDate)
        XCTAssertEqual(UpdateAnswer.refusal("request_unreadable"), .unreadable)
        XCTAssertEqual(UpdateWire.answer(.failure(.unsupported)).0, .unsupported)
    }

    func testSchemaBadMembersAndSnapshotRoundTrip() throws {
        XCTAssertNil(status(["schema": 2]).updates)
        XCTAssertNil(status(["schema": true]).updates)
        let cli: Object = ["latest": ["version": "2", "sequence": 72, "security": "critical"] as Object,
                           "eligible": true, "check": "ok", "checked_at": 123]
        let wanted: Object = ["id": "i", "offer_id": "o", "step_gen": 6]
        let block: Object = ["schema": 1, "managed": true, "generation": 2, "token": "selection", "upgrade_token": admission,
                             "active": 42, "cli": cli, "notices": [false, ["id": "n", "version": "3", "security": "fixes"]] as [Any],
                             "check_enabled": "not_known", "app_step_wanted": wanted, "host_report_at": 71]
        let s = status(block)
        let u = try XCTUnwrap(s.updates)
        XCTAssertEqual(s.owner?.instanceID, "owner")
        XCTAssertNil(u.active)
        XCTAssertNil(u.checkEnabled)
        XCTAssertEqual(u.cli?.latest?.security, .critical)
        XCTAssertEqual(u.cli?.latest?.sequence, 72)
        XCTAssertEqual(u.cli?.eligible, true)
        XCTAssertEqual(u.cli?.checkedAt, 123)
        XCTAssertEqual(u.notices.map(\.id), ["n"])
        XCTAssertEqual(u.appStepWanted?.stepGen, 6)
        XCTAssertEqual(u.hostReportAt, 71)
        XCTAssertEqual(u.upgradeToken, admission)
        XCTAssertEqual(HostXPCCodec.decodeReply(HostXPCCodec.encode(HostReply(code: "ok", snapshot: s)))?.snapshot, s)
        XCTAssertEqual(status(["schema": 1, "check_enabled": false]).updates?.checkEnabled, false)
    }

    func testRoutesAndDisplayedValuesStayBound() {
        var s = status(["schema": 1, "managed": true, "generation": 3, "token": "old"])
        let shown = UpdateSelection(snapshot: s, enabled: true, offerID: "offer")
        XCTAssertEqual(shown.route, .unified)
        XCTAssertEqual(UpdateRoute(s, enabled: false), .appOnly)
        s.owner?.updates?.managed = false
        s.owner?.updates?.token = "new"
        XCTAssertEqual(UpdateRoute(s, enabled: true), .reportFirst)
        XCTAssertEqual(shown.request, .unifiedUpdate(token: "old", generation: "3", offerID: "offer"))
        s.owner?.updates?.executable = "/different"
        XCTAssertEqual(UpdateRoute(s, enabled: true), .terminal)
        s.owner?.updates?.executable = nil
        s.owner?.dataRoot = "/different"
        XCTAssertEqual(UpdateRoute(s, enabled: true), .terminal)
        s.owner?.dataRoot = nil
        s.owner?.capabilities = []
        XCTAssertEqual(UpdateRoute(s, enabled: true), .legacy)
        s.ownerIsOwnChild = false
        XCTAssertEqual(UpdateRoute(s, enabled: true), .terminal)
        s.owner = nil
        XCTAssertEqual(UpdateRoute(s, enabled: true), .unavailable)
        s.view = "off"
        XCTAssertEqual(UpdateRoute(s, enabled: true), .off)
        XCTAssertEqual(UpdateSelection(snapshot: s, enabled: true, offerID: "offer").request,
                       .deferEngine(generation: "none", offerID: "offer"))
    }

    func testOnlyConfirmedAbsenceAllowsALocalRoute() {
        var s = Snapshot.empty(at: 1)
        s.observed = false
        XCTAssertEqual(UpdateRoute(s, enabled: true), .unavailable)
        s.adoptionAbsent = true
        XCTAssertEqual(UpdateRoute(s, enabled: true), .appOnly)
        s.recordsReadable = false
        XCTAssertEqual(UpdateRoute(s, enabled: true), .unavailable)
        XCTAssertEqual(UpdateRoute(s, enabled: false), .appOnly)
    }

    func testInstallationIDAndLocalRoutesAreBounded() {
        let short = String(repeating: "è", count: 64)
        func decode(_ r: HostRequest) -> HostRequest? { HostXPCCodec.decodeRequest(HostXPCCodec.encode(r)) }
        let valid = HostRequest.deferEngine(generation: "none", offerID: "o", installationID: short)
        XCTAssertEqual(decode(valid), valid)
        XCTAssertNil(decode(.deferEngine(generation: "none", offerID: "o", installationID: short + "a")))
        for route in [UpdateRoute.appOnly, .terminal, .legacy] {
            XCTAssertEqual(decode(.confirmLocalUpdate(route: route)), .confirmLocalUpdate(route: route))
        }
        XCTAssertNil(decode(.confirmLocalUpdate(route: .unified)))
    }

    func testSpentIDsStayBoundedWithoutEvictingLiveIDs() throws {
        var history = EngineSelection(Adoption(executable: "/private/test/e", dataRoot: "/private/test/d"))
        history.observe(generation: 7, now: 0)
        for i in 0..<256 { XCTAssertTrue(history.spend(String(format: "%032x", i), now: i)) }
        let first = String(repeating: "0", count: 32)
        XCTAssertFalse(history.spend(admission, now: 256))
        XCTAssertEqual(history.spent.count, 256)
        history = try JSONDecoder().decode(EngineSelection.self, from: JSONEncoder().encode(history))
        XCTAssertFalse(history.spend(first, now: 86399))
        XCTAssertTrue(history.spend(admission, now: 86400))
        XCTAssertFalse(history.spent.contains(first))
        XCTAssertEqual(history.spent.count, 256)
        history.observe(generation: 8, now: 86401)
        XCTAssertTrue(history.spent.isEmpty)
    }

    func testClosedRequestsBoundEveryFieldInBytes() {
        let short = String(repeating: "a", count: 128)
        let long = short + "b"
        func decode(_ r: HostRequest) -> HostRequest? { HostXPCCodec.decodeRequest(HostXPCCodec.encode(r)) }
        let valid: [HostRequest] = [.unifiedUpdate(token: short, generation: short, offerID: short),
                                    .deferEngine(generation: short, offerID: short), .cancelUpdate(id: short), .checkBoth]
        for request in valid { XCTAssertEqual(decode(request), request) }
        XCTAssertNil(decode(.unifiedUpdate(token: long, generation: short, offerID: nil)))
        XCTAssertNil(decode(.unifiedUpdate(token: short, generation: long, offerID: nil)))
        XCTAssertNil(decode(.unifiedUpdate(token: short, generation: short, offerID: long)))
        XCTAssertNil(decode(.deferEngine(generation: long, offerID: short)))
        XCTAssertNil(decode(.deferEngine(generation: short, offerID: long)))
        XCTAssertNil(decode(.cancelUpdate(id: String(repeating: "è", count: 65))))
    }
}

final class UnifiedReportTests: XCTestCase {
    private var paths: HostPaths!
    private var updates: HostUpdates!
    private var adoption: Adoption!
    private var owner: Snapshot!
    private var bodies: [Object] = []

    override func setUpWithError() throws {
        let temp = try XCTUnwrap(realpath(NSTemporaryDirectory(), nil))
        defer { free(temp) }
        let folder = URL(fileURLWithPath: String(cString: temp)).appendingPathComponent("unified-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        paths = HostPaths(support: folder)
        updates = HostUpdates(paths: paths, configured: { true })
        let binary = folder.appendingPathComponent("fake-engine")
        try Data("binary".utf8).write(to: binary)
        adoption = Adoption(executable: binary.path, dataRoot: folder.path)
        owner = status(["schema": 1, "managed": true, "upgrade_token": admission, "generation": 7, "token": "selection"],
                       executable: binary.path, root: folder.path)
        updates.exchange = { [unowned self] body, socket, _ in
            XCTAssertEqual(socket, DataRoot(folder.path).socket)
            let lock = UpdateLockHold.take(self.paths, limit: 0)
            XCTAssertNotNil(lock, "socket exchange must run outside update.lock")
            lock?.release()
            self.bodies.append(body)
            return .success(["ok": true, "intent": intent()])
        }
    }

    private func poll(leave: Date? = nil) {
        var s = owner!
        updates.poll(&s, adoption: adoption, leave: leave, limit: 1)
        owner = s
    }

    private func publish(_ notice: UpdateNotice) throws -> UpdateNotice {
        guard case .published(let view) = UpdateNoticeStore.publish(notice, updates.records) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return try XCTUnwrap(view.current)
    }

    func testOfferContinuityWithdrawalAndOldSchema() throws {
        let digest = String(repeating: "d", count: 64)
        let a = try publish(verified(digest, serial: 1))
        let id = try XCTUnwrap(a.offerID)
        XCTAssertTrue(JSONValue.matches(id, "^[0-9a-f]{32}$"))
        XCTAssertEqual(a.hostAPI, 7)
        XCTAssertEqual(a.appCDHash, String(repeating: "1", count: 40))
        XCTAssertEqual(a.starterCDHash, String(repeating: "2", count: 40))
        XCTAssertEqual(try publish(verified(digest, serial: 2)).offerID, id)
        let b = try publish(verified(String(repeating: "e", count: 64), serial: 3))
        XCTAssertNotEqual(b.offerID, id)
        XCTAssertEqual(updates.request(owner, adoption: adoption, generation: "7", token: "selection", offerID: id, limit: 1), .offerChanged)
        XCTAssertTrue(bodies.isEmpty)
        let withdrawn = UpdateNotice(serial: 4, kind: .couldNotCheck, checkedAt: Date(), failure: "not_eligible:withdrawn")
        XCTAssertNil(try publish(withdrawn).offerID)
        XCTAssertNotEqual(try publish(verified(digest, serial: 5)).offerID, id)
        let old = #"{"schema":1,"stateFloors":{},"retiredKeys":[],"releaseFloor":3,"checkSerial":4,"notice":{"serial":4,"kind":"offer","checkedAt":0,"version":"1.0.2","sequence":4,"digest":"legacy","clockBehind":false,"later":false}}"#
        let decoded = try JSONDecoder().decode(UpdateRecords.self, from: Data(old.utf8))
        XCTAssertEqual(decoded.notice?.digest, "legacy")
        XCTAssertNil(decoded.notice?.offerID)
        XCTAssertEqual(decoded.engineNotices, [])
    }

    func testReportsOnlyForOwnCapableLaunchOnChangeImageAndHourly() throws {
        var time = 0.0
        updates.clock = { time }
        owner.ownerIsOwnChild = false
        poll()
        owner.ownerIsOwnChild = true
        owner.ownerParentedHere = false
        poll()
        owner.ownerParentedHere = true
        owner.owner?.capabilities = []
        poll()
        XCTAssertTrue(bodies.isEmpty)
        owner.owner?.capabilities = ["unified_updates"]
        poll()
        time = 3599
        poll()
        XCTAssertEqual(bodies.count, 1)
        XCTAssertEqual(bodies.first?["updater"] as? String, "ok")
        XCTAssertEqual(bodies.first?["host_api_max"] as? Int, Flavor.hostAPIMax)
        XCTAssertEqual((bodies.first?["steps"] as? [Object])?.count, 0)
        time = 3600
        poll()
        owner.owner?.image = 2
        poll()
        poll()
        owner.owner?.instanceID = "another"
        poll()
        XCTAssertEqual(bodies.count, 4)
        let n = try publish(verified(String(repeating: "d", count: 64), serial: 1))
        poll()
        XCTAssertEqual(bodies.count, 5)
        let offer = (bodies.last?["app"] as? Object)?["offer"] as? Object
        XCTAssertEqual(offer?["host_api"] as? Int, 7)
        XCTAssertEqual(offer?["offer_id"] as? String, n.offerID)
        XCTAssertNil(offer?["digest"])
        updates.configured = { false }
        poll()
        XCTAssertEqual(bodies.last?["updater"] as? String, "unavailable")
    }

    func testGenerationAloneChangesTheReportAndMissingGenerationSuspendsIt() {
        poll()
        owner.owner?.updates?.generation = 8
        poll()
        poll()
        owner.owner?.updates?.generation = nil
        poll()
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies.compactMap { $0["generation"] as? Int }, [7, 8])
    }

    func testStaleAndSilentReportsWaitForAnotherPoll() {
        let normal = updates.exchange
        updates.exchange = { body, socket, limit in
            _ = normal(body, socket, limit)
            return .success(["refused": "stale_image"])
        }
        poll()
        XCTAssertEqual(bodies.count, 1)
        owner.owner?.image = 4
        updates.exchange = { body, socket, limit in
            _ = normal(body, socket, limit)
            return .failure(.timeout)
        }
        poll()
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual((bodies.last?["launch"] as? Object)?["image"] as? Int, 4)
        updates.exchange = normal
        poll()
        poll()
        XCTAssertEqual(bodies.count, 3)
    }

    func testNoticesConfirmedBeforeAckBoundedAndFailedWrite() throws {
        owner.owner?.updates?.notices = (0..<35).map { .init(id: "n\($0)", version: "1", security: .fixes) }
        let normal = updates.exchange
        updates.exchange = { [unowned self] body, socket, limit in
            if let ack = body["notices_acked"] as? [String], !ack.isEmpty {
                let durable = JSONFile.read(UpdateRecords.self, at: self.paths.updateRecords)
                XCTAssertEqual(durable.value?.engineNotices.map(\.id), ack)
                XCTAssertEqual(durable.value?.engineNotices.first?.firstSeen, 100)
            }
            return normal(body, socket, limit)
        }
        poll()
        XCTAssertEqual(bodies.first?["notices_acked"] as? [String], (3..<35).map { "n\($0)" })
        try FileManager.default.removeItem(at: paths.updateRecordsBackup)
        try FileManager.default.createDirectory(at: paths.updateRecordsBackup, withIntermediateDirectories: false)
        poll()
        XCTAssertEqual(bodies.last?["notices_acked"] as? [String], [])
        XCTAssertEqual(bodies.last?["updater"] as? String, "unavailable")
    }

    private final class InterruptedRecords: UpdateRecordsAccess, @unchecked Sendable {
        var failOn = 1
        var accesses = 0
        var stored = UpdateRecords()

        func update<T>(_ change: (inout UpdateRecords) -> T) -> T? {
            accesses += 1
            var next = stored
            let result = change(&next)
            guard accesses != failOn else { return nil }
            stored = next
            return result
        }
    }

    func testFailedPublicationOrReadBackCannotAck() {
        owner.owner?.updates?.notices = [.init(id: "first", version: "2", security: .critical)]
        for failure in [1, 2] {
            let storage = InterruptedRecords()
            storage.failOn = failure
            let reporter = HostUpdates(paths: paths, configured: { true }, records: storage)
            reporter.exchange = updates.exchange
            reporter.report(owner, limit: 1)
            XCTAssertEqual(storage.accesses, failure)
            XCTAssertEqual(bodies.last?["notices_acked"] as? [String], [])
            reporter.report(owner, limit: 1)
            XCTAssertEqual(bodies.last?["notices_acked"] as? [String], ["first"])
        }
    }

    func testSettledEmptyIntentAndIndeterminateReplies() {
        let settled: Object = ["id": admission, "steps": [Object](), "outcome": "up_to_date"]
        XCTAssertTrue(UpdateWire.answer(.success(["ok": true, "intent": settled])).definitive)
        XCTAssertFalse(UpdateWire.answer(.success(["ok": true])).definitive)
        XCTAssertFalse(UpdateWire.answer(.success(["refused": "request_unreadable"])).definitive)
        XCTAssertFalse(UpdateWire.answer(.failure(.closed)).definitive)
    }

    private func observeActive(_ active: Object?) {
        let block: Object = ["schema": 1, "managed": true, "generation": 7, "token": "selection",
                             "upgrade_token": admission, "active": active as Any? ?? NSNull()]
        owner.owner?.updates = OwnerUpdates.parse(block)
    }

    private func settlement(_ outcome: String, id: String = admission) -> Object {
        let engine = outcome == "failed" ? "failed" : "done"
        var result = intent(engine, outcome: engine == "failed" ? "offline" : "done")
        result["id"] = id
        result["waiting_for"] = NSNull()
        result["outcome"] = outcome
        if outcome == "partial" {
            result["steps"] = [["kind": "cli", "state": "done", "outcome": "done"],
                               ["kind": "app", "state": "failed", "outcome": "host_gone"]]
        }
        return result
    }

    func testActiveToNullFetchesEachSettledOutcomeAndPublishesItThroughXPC() throws {
        updates.wallTime = { 100 }
        let normal = updates.exchange
        for outcome in ["done", "partial", "failed"] {
            var active = intent()
            active["id"] = outcome
            let result = settlement(outcome, id: outcome)
            var gets = 0
            updates.exchange = { body, socket, limit in
                _ = normal(body, socket, limit)
                guard body["type"] as? String == "upgrade_get" else { return .success(["ok": true]) }
                gets += 1
                XCTAssertEqual(Set(body.keys), ["type", "id", "generation"])
                XCTAssertEqual(body["id"] as? String, outcome)
                XCTAssertEqual(body["generation"] as? Int, 7)
                XCTAssertLessThanOrEqual(limit, 1)
                return .success(["intent": result])
            }
            observeActive(active)
            poll()
            XCTAssertEqual(gets, 0)
            XCTAssertNil(owner.settledUpdate)
            observeActive(nil)
            poll()
            XCTAssertNil(owner.updates?.active)
            let reply = HostXPCCodec.encode(HostReply(code: "ok", snapshot: owner))
            let published = try XCTUnwrap(HostXPCCodec.decodeReply(reply)?.snapshot?.settledUpdate)
            XCTAssertEqual(published, OwnerUpdates.Intent.parse(result))
            poll()
            XCTAssertEqual(owner.settledUpdate, published)
            XCTAssertEqual(gets, 1)
        }
    }

    func testAdmissionBetweenPollsLostLookupAndRelaunchUseOriginalUpdatedTime() throws {
        let normal = updates.exchange
        var gets = 0
        var time = 100
        let result = settlement("done")
        let link: UpdateWire.Exchange = { body, socket, limit in
            let ordinary = normal(body, socket, limit)
            guard body["type"] as? String == "upgrade_get" else { return ordinary }
            gets += 1
            XCTAssertEqual(body["id"] as? String, admission)
            if gets == 1 { return .failure(.closed) }
            if gets == 2 { return .success(["refused": "not_known"]) }
            return .success(["intent": result])
        }
        func restart() {
            updates = HostUpdates(paths: paths, configured: { true })
            updates.exchange = link
            updates.wallTime = { time }
        }
        restart()
        observeActive(nil)
        poll()
        guard case .accepted = updates.request(owner, adoption: adoption, generation: "7", token: "selection",
                                               offerID: nil, limit: 1) else { return XCTFail("admission") }
        restart()
        for count in 1...2 {
            poll()
            XCTAssertEqual(gets, count)
            XCTAssertNil(owner.settledUpdate)
        }
        poll()
        XCTAssertEqual(owner.settledUpdate?.outcome, .done)
        XCTAssertEqual(gets, 3)
        time = 45 + 3599
        restart()
        poll()
        XCTAssertEqual(owner.settledUpdate?.updated, 45)
        time += 1
        restart()
        poll()
        XCTAssertNil(owner.settledUpdate)
        XCTAssertEqual(gets, 3)
    }

    func testReplacementFetchesDisplacedIDAndRefusalsAreBounded() {
        updates.wallTime = { 100 }
        let normal = updates.exchange
        var ids: [String] = []
        let result = settlement("failed")
        updates.exchange = { body, socket, limit in
            let ordinary = normal(body, socket, limit)
            guard body["type"] as? String == "upgrade_get", let id = body["id"] as? String else { return ordinary }
            ids.append(id)
            if id == admission { return .success(["intent": result]) }
            if ids.count == 2 { return .success(["intent": result]) } // wrong id
            return .success(["refused": "stale_generation"])
        }
        observeActive(intent())
        poll()
        var next = intent()
        next["id"] = "next"
        observeActive(next)
        poll()
        XCTAssertEqual(owner.updates?.active?.id, "next")
        XCTAssertEqual(owner.settledUpdate?.id, admission)
        observeActive(nil)
        owner.ownerParentedHere = false
        poll()
        XCTAssertEqual(ids, [admission])
        owner.ownerParentedHere = true
        for _ in 0..<8 {
            poll()
            XCTAssertNil(owner.settledUpdate)
        }
        XCTAssertEqual(ids, [admission] + Array(repeating: "next", count: 4))
    }

    func testLastActiveWriteFailureRetainsLookupWithAndWithoutPriorSettlement() throws {
        updates.wallTime = { 100 }
        var ids: [String] = []
        updates.exchange = { [unowned self] body, _, _ in
            guard body["type"] as? String == "upgrade_get", let id = body["id"] as? String else {
                return .success(["ok": true])
            }
            ids.append(id)
            if id == "second" && ids.count == 2 { return .failure(.closed) }
            return .success(["intent": self.settlement(id == "first" ? "done" : "failed", id: id)])
        }
        for id in ["first", "second"] {
            var active = intent()
            active["id"] = id
            observeActive(active)
            var writes = 0
            updates.syncHistory = { _ in writes += 1; return -1 }
            poll()
            XCTAssertEqual(writes, 1)
            XCTAssertNil(owner.settledUpdate)
            observeActive(nil)
            updates.syncHistory = fsync
            poll()
            XCTAssertEqual(ids.last, id)
            if id == "second" {
                XCTAssertNil(owner.settledUpdate, "the older success must stay hidden during the retry")
                poll()
            }
            XCTAssertEqual(owner.settledUpdate?.id, id)
            XCTAssertEqual(owner.settledUpdate?.outcome, id == "first" ? .done : .failed)
        }
        XCTAssertEqual(ids, ["first", "second", "second"])
        updates = HostUpdates(paths: paths, configured: { true })
        updates.wallTime = { 100 }
        poll()
        XCTAssertEqual(owner.settledUpdate?.id, "second")
        XCTAssertEqual(owner.settledUpdate?.outcome, .failed)
    }

    func testFailedAdmissionHistoryAndLookupWritesRetryWithoutSpendingAttempts() throws {
        updates.wallTime = { 100 }
        observeActive(nil)
        updates.syncHistory = { _ in -1 }
        guard case .accepted = updates.request(owner, adoption: adoption, generation: "7", token: "selection",
                                               offerID: nil, limit: 1) else { return XCTFail("admission") }
        let result = settlement("failed")
        var gets = 0
        updates.exchange = { body, _, _ in
            guard body["type"] as? String == "upgrade_get" else { return .success(["ok": true]) }
            gets += 1
            XCTAssertEqual(body["id"] as? String, admission)
            return .success(["intent": result])
        }
        for _ in 0..<5 {
            poll()
            XCTAssertNil(owner.settledUpdate)
        }
        XCTAssertEqual(gets, 0)
        var writes = 0
        updates.syncHistory = { fd in
            writes += 1
            return writes == 1 ? fsync(fd) : -1
        }
        poll()
        XCTAssertEqual(gets, 1)
        XCTAssertNil(owner.settledUpdate)
        updates.syncHistory = fsync
        poll()
        XCTAssertEqual(owner.settledUpdate?.outcome, .failed)
        XCTAssertEqual(gets, 1)
    }

    func testUnreadableHistoryDoesNotReuseACachedSuccess() throws {
        updates.wallTime = { 100 }
        let result = settlement("done")
        updates.exchange = { body, _, _ in
            body["type"] as? String == "upgrade_get" ? .success(["intent": result]) : .success(["ok": true])
        }
        observeActive(intent())
        poll()
        observeActive(nil)
        poll()
        XCTAssertEqual(owner.settledUpdate?.outcome, .done)
        let files = try FileManager.default.contentsOfDirectory(at: paths.support, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("update-history-") })
        try Data("{".utf8).write(to: file)
        poll()
        XCTAssertNil(owner.settledUpdate)
    }

    func testUnmanagedReportsFirstAndDoesNotReuseAdmission() {
        owner.owner?.updates?.managed = false
        func send() -> UpdateAnswer {
            updates.request(owner, adoption: adoption, generation: "6", token: "displayed", offerID: nil, limit: 1)
        }
        guard case .accepted = send() else { return XCTFail("admission") }
        XCTAssertEqual(bodies.compactMap { $0["type"] as? String }, ["host_updates_report", "upgrade_request"])
        XCTAssertEqual(bodies.last?["generation"] as? Int, 6)
        XCTAssertEqual(bodies.last?["token"] as? String, "displayed")
        XCTAssertEqual(bodies.last?["id"] as? String, admission)
        XCTAssertTrue(bodies.last?["offer_id"] is NSNull)
        XCTAssertEqual(send(), .failed)
        XCTAssertEqual(bodies.filter { $0["type"] as? String == "upgrade_request" }.count, 1)
    }

    func testOffReplaysSameIDOnlyAfterManagementAndClearsOnAdmission() throws {
        poll()
        XCTAssertEqual(updates.deferEngine(adoption, generation: "7"), .saved)
        let record = try XCTUnwrap(updates.submission.read().value)
        XCTAssertNotEqual(record.recordID, admission)
        XCTAssertNil(record.requestID)
        XCTAssertEqual(record.binaryHash, EngineSubmission.hash(adoption.executable))
        let url = paths.support.appendingPathComponent(updates.submission.name)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Object)
        XCTAssertEqual(Set(json.keys), ["recordID", "executable", "dataRoot", "binaryHash", "generation", "token"])
        XCTAssertTrue(json["token"] is NSNull)
        XCTAssertEqual(updates.deferEngine(adoption, generation: "7"), .saved)
        XCTAssertEqual(updates.submission.read(), .value(record))
        let normal = updates.exchange
        updates = HostUpdates(paths: paths, configured: { true })
        owner.owner?.updates?.managed = false
        let fresh = String(repeating: "b", count: 32)
        var bound = record
        bound.requestID = fresh
        updates.exchange = { [unowned self] body, socket, limit in
            _ = normal(body, socket, limit)
            guard body["type"] as? String == "upgrade_request" else { return .success(["ok": true]) }
            XCTAssertEqual(self.updates.submission.read(), .value(bound))
            return .failure(.closed)
        }
        poll()
        XCTAssertEqual(owner.engineSubmissionID, record.recordID)
        XCTAssertFalse(bodies.contains { $0["type"] as? String == "upgrade_request" })
        XCTAssertEqual(updates.submission.read(), .value(record))
        owner.owner?.updates?.managed = true
        owner.owner?.updates?.upgradeToken = fresh
        owner.owner?.updates?.generation = 8
        poll()
        XCTAssertEqual(updates.submission.read(), .value(bound))
        XCTAssertEqual(owner.engineSubmissionID, record.recordID)
        updates = HostUpdates(paths: paths, configured: { true })
        owner.owner?.updates?.upgradeToken = admission
        updates.exchange = normal
        poll()
        poll()
        XCTAssertEqual(updates.submission.read(), .absent)
        XCTAssertNil(owner.engineSubmissionID)
        XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [fresh, fresh])
        XCTAssertEqual(bodies.last?["generation"] as? Int, 7)
        XCTAssertTrue(bodies.last?["token"] is NSNull)
        XCTAssertTrue(bodies.last?["offer_id"] is NSNull)
    }

    func testFailedTokenSaveRestoresClickAndRetriesNextPoll() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let record = try XCTUnwrap(updates.submission.read().value)
        var attempts = 0
        updates.submission.syncPublication = { _ in
            attempts += 1
            return -1
        }
        poll()
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(updates.submission.read(), .value(record))
        XCTAssertEqual(owner.engineSubmissionID, record.recordID)
        XCTAssertFalse(bodies.contains { $0["type"] as? String == "upgrade_request" })
        updates.submission.syncPublication = fsync
        poll()
        XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [admission])
        XCTAssertEqual(updates.submission.read(), .absent)
    }

    func testOffWaitsForManagedChildWithValidToken() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let saved = try XCTUnwrap(updates.submission.read().value)
        owner.ownerIsOwnChild = false
        poll()
        owner.ownerIsOwnChild = true
        for token in [nil, NSNull(), "malformed"] as [Any?] {
            var block: Object = ["schema": 1, "managed": true, "generation": 0]
            block["upgrade_token"] = token
            owner.owner?.updates = OwnerUpdates.parse(block)
            poll()
            XCTAssertEqual(updates.submission.read(), .value(saved))
        }
        XCTAssertFalse(bodies.contains { $0["type"] as? String == "upgrade_request" })
        owner.owner?.updates?.upgradeToken = admission
        poll()
        XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [admission])
        XCTAssertEqual(updates.submission.read(), .absent)
    }

    func testIndeterminateRepliesRetrySavedTokenEvenWithoutANewOne() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let normal = updates.exchange
        let replies: [Result<Object, AppSocket.Failure>] = [
            .failure(.timeout), .success(["refused": "not_known"]), .success(["refused": "request_unreadable"]),
            .success(["refused": "busy"]), .success(["ok": true])
        ]
        for reply in replies {
            updates.exchange = { body, socket, limit in
                let result = normal(body, socket, limit)
                return body["type"] as? String == "upgrade_request" ? reply : result
            }
            poll()
            XCTAssertEqual(updates.submission.read().value?.requestID, admission)
            owner.owner?.updates?.upgradeToken = nil
        }
        updates.exchange = normal
        poll()
        XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, Array(repeating: admission, count: replies.count + 1))
        XCTAssertEqual(updates.submission.read(), .absent)
    }

    func testRefusedAdmissionWaitsForADifferentTokenAndConfirmsItOnce() throws {
        let normal = updates.exchange
        for (index, refusal) in ["invalid_token", "expired", "unknown"].enumerated() {
            bodies.removeAll()
            let first = String(repeating: String(index), count: 32)
            let next = String(repeating: String(index + 3), count: 32)
            owner.owner?.updates?.upgradeToken = first
            poll()
            XCTAssertEqual(updates.deferEngine(adoption, generation: "7"), .saved)
            let record = try XCTUnwrap(updates.submission.read().value)
            updates.exchange = { [unowned self] body, socket, limit in
                let result = normal(body, socket, limit)
                guard body["type"] as? String == "upgrade_request" else { return result }
                let id = body["id"] as? String
                XCTAssertEqual(self.updates.submission.read().value?.requestID, id)
                XCTAssertEqual(self.updates.submission.read().value?.recordID, record.recordID)
                return id == first ? .success(["refused": refusal]) : result
            }
            poll()
            XCTAssertEqual(updates.submission.read(), .value(record))
            poll()
            XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [first])
            owner.owner?.updates?.upgradeToken = next
            poll()
            poll()
            XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [first, next])
            XCTAssertEqual(updates.submission.read(), .absent)
            XCTAssertNil(owner.engineSubmissionID)
        }
    }

    func testCancellationAfterLostReplyUsesOnlyTheIssuedID() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let normal = updates.exchange
        updates.exchange = { body, socket, limit in
            let result = normal(body, socket, limit)
            return body["type"] as? String == "upgrade_request" ? .failure(.closed) : result
        }
        poll()
        let local = try XCTUnwrap(owner.engineSubmissionID)
        owner.owner?.updates?.active = OwnerUpdates.Intent.parse(intent())
        guard case .accepted = updates.cancel(local, snapshot: owner, limit: 1) else { return XCTFail("cancel") }
        XCTAssertEqual(bodies.last?["type"] as? String, "upgrade_cancel")
        XCTAssertEqual(bodies.last?["id"] as? String, admission)
        XCTAssertEqual(updates.submission.read(), .absent)
    }

    func testCancellationResolvesJoinedAliasAfterLostReply() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let normal = updates.exchange
        updates.exchange = { body, socket, limit in
            let result = normal(body, socket, limit)
            return body["type"] as? String == "upgrade_request" ? .failure(.closed) : result
        }
        poll()
        let local = try XCTUnwrap(owner.engineSubmissionID)
        var joined = intent()
        joined["id"] = "primary"
        joined["aliases"] = [admission]
        owner.owner?.updates?.active = OwnerUpdates.Intent.parse(joined)
        XCTAssertEqual(owner.updates?.active?.aliases, [admission])
        guard case .accepted = updates.cancel(local, snapshot: owner, limit: 1) else { return XCTFail("joined cancel") }
        XCTAssertEqual(bodies.last?["type"] as? String, "upgrade_cancel")
        XCTAssertEqual(bodies.last?["id"] as? String, "primary")
        XCTAssertEqual(updates.submission.read(), .absent)
    }

    func testExcludedEngineJoinPublishesRecoveryAndConsumesOnlyTheAdmissionID() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let normal = updates.exchange
        var joined = intent()
        joined["id"] = "primary"
        joined["aliases"] = [admission]
        let reply: Object = ["ok": true, "intent": joined, "cli_step": "not_included"]
        var both = reply
        both["app_step"] = "not_included"
        guard case .accepted(let result) = UpdateWire.answer(.success(both)).0 else { return XCTFail("join") }
        XCTAssertEqual(result.cliStepNotIncluded, true)
        XCTAssertEqual(result.appStepNotIncluded, true)
        updates.exchange = { body, socket, limit in
            let answer = normal(body, socket, limit)
            return body["type"] as? String == "upgrade_request" ? .success(reply) : answer
        }
        poll()
        XCTAssertNil(owner.engineSubmissionID)
        XCTAssertEqual(owner.engineSubmissionRefused, true)
        updates = HostUpdates(paths: paths, configured: { true })
        updates.exchange = normal
        poll()
        XCTAssertEqual(owner.engineSubmissionRefused, true)
        XCTAssertEqual(updates.request(owner, adoption: adoption, generation: "7", token: "selection", offerID: nil, limit: 1), .failed)
        let fresh = String(repeating: "f", count: 32)
        owner.owner?.updates?.upgradeToken = fresh
        guard case .accepted = updates.request(owner, adoption: adoption, generation: "7", token: "selection", offerID: nil, limit: 1)
        else { return XCTFail("fresh engine action") }
        poll()
        XCTAssertNil(owner.engineSubmissionRefused)
        XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [admission, fresh])
    }

    func testConflictingPendingGenerationKeepsTheOriginalAndAllowsTheApp() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let original = try XCTUnwrap(updates.submission.read().value)
        owner.ownerIsOwnChild = false
        owner.owner?.updates?.executable = adoption.executable
        poll()
        owner.owner = nil
        owner.view = "off"
        poll()
        XCTAssertEqual(owner.lastGeneration, 7)
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .offerChanged)
        XCTAssertEqual(updates.deferEngine(adoption, generation: "7"), .notSaved)
        XCTAssertEqual(updates.submission.read(), .value(original))
        XCTAssertTrue(bodies.isEmpty)
    }

    func testTerminalGenerationSurvivesOffAndManagedStart() throws {
        owner.ownerIsOwnChild = false
        owner.owner?.updates?.executable = adoption.executable
        poll()
        XCTAssertEqual(owner.lastGeneration, 7)
        owner.owner?.updates?.generation = 9
        owner.owner?.updates?.executable = adoption.executable + "-other"
        poll()
        owner.owner?.updates?.executable = adoption.executable
        owner.owner?.dataRoot = adoption.dataRoot + "-other"
        poll()
        XCTAssertEqual(owner.lastGeneration, 7)
        XCTAssertTrue(bodies.isEmpty)
        let normal = updates.exchange
        updates = HostUpdates(paths: paths, configured: { true })
        updates.exchange = normal
        owner.owner = nil
        owner.view = "off"
        poll()
        XCTAssertEqual(owner.lastGeneration, 7)
        let identity = try XCTUnwrap(owner.installationID)
        XCTAssertEqual(updates.deferEngine(adoption, generation: "7", installationID: identity), .saved)
        owner = status(["schema": 1, "generation": 7, "managed": true, "upgrade_token": admission],
                       executable: adoption.executable, root: adoption.dataRoot)
        poll()
        XCTAssertEqual(bodies.last?["type"] as? String, "upgrade_request")
        XCTAssertEqual(bodies.last?["generation"] as? Int, 7)
    }

    func testGenerationHistoryIsScopedToTheInstallationAcrossReadoption() throws {
        let first = adoption!
        poll()
        XCTAssertEqual(owner.lastGeneration, 7)
        adoption.dataRoot += "/other"
        owner.owner?.dataRoot = adoption.dataRoot
        owner.owner?.updates?.generation = 12
        poll()
        XCTAssertEqual(owner.lastGeneration, 12)
        updates = HostUpdates(paths: paths, configured: { true })
        owner.view = "off"
        owner.owner = nil
        adoption = first
        poll()
        XCTAssertEqual(owner.lastGeneration, 7)
        adoption.dataRoot += "/other"
        poll()
        XCTAssertEqual(owner.lastGeneration, 12)
    }

    func testFailedInvalidationCannotReviveAfterRestart() throws {
        let original = adoption!
        let originalOwner = owner!
        let normal = updates.exchange
        for reason in ["leave", "replacement", "binary", "absent"] {
            owner = originalOwner
            owner.owner = nil
            owner.view = "off"
            poll()
            let generation = owner.lastGeneration.map(String.init) ?? "none"
            XCTAssertEqual(updates.deferEngine(adoption, generation: generation), .saved)
            updates.submission.remove = { _, _ in -1 }
            switch reason {
            case "leave": poll(leave: Date())
            case "replacement":
                adoption.dataRoot += "/different"
                poll()
                adoption = original
            case "binary":
                try Data("replacement".utf8).write(to: URL(fileURLWithPath: adoption.executable))
                poll()
                try Data("binary".utf8).write(to: URL(fileURLWithPath: adoption.executable))
            default: updates.invalidate()
            }
            XCTAssertNotNil(updates.submission.read().value)
            XCTAssertEqual(updates.deferEngine(adoption, generation: generation), .notSaved)
            updates = HostUpdates(paths: paths, configured: { true })
            updates.exchange = normal
            owner = originalOwner
            poll()
            XCTAssertEqual(updates.submission.read(), .absent, reason)
            XCTAssertFalse(bodies.contains { $0["type"] as? String == "upgrade_request" }, reason)
        }
    }

    func testUnreadableSubmissionBlocksAdmissionAndLeaveInvalidatesIt() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let file = paths.support.appendingPathComponent(updates.submission.name)
        XCTAssertEqual(chmod(file.path, 0o644), 0)
        XCTAssertTrue(updates.submission.pending().isNotKnown)
        XCTAssertEqual(updates.request(owner, adoption: adoption, generation: "7", token: "shown", offerID: nil, limit: 1), .unreadable)
        poll(leave: Date())
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        let normal = updates.exchange
        updates = HostUpdates(paths: paths, configured: { true })
        updates.exchange = normal
        poll()
        XCTAssertEqual(updates.submission.read(), .absent)
        XCTAssertFalse(bodies.contains { $0["type"] as? String == "upgrade_request" })
    }

    func testUnreadableSubmissionRecoversWithoutLeaveAcrossRestart() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let saved = try XCTUnwrap(updates.submission.read().value)
        let file = paths.support.appendingPathComponent(updates.submission.name)
        let original = file.appendingPathExtension("original")
        try FileManager.default.moveItem(at: file, to: original)
        XCTAssertTrue(JSONFile.writeData(Data("{".utf8), to: file))
        poll()
        let normal = updates.exchange
        updates = HostUpdates(paths: paths, configured: { true })
        updates.exchange = normal
        poll()
        XCTAssertTrue(bodies.compactMap { $0["id"] }.isEmpty)
        XCTAssertEqual(updates.disposition.read(), .absent)
        XCTAssertEqual(rename(original.path, file.path), 0)
        XCTAssertEqual(updates.submission.read().value, saved)
        poll()
        XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [admission])
        XCTAssertEqual(updates.submission.read(), .absent)
    }

    func testHashUnavailableAtTransmissionAndOnRestartSuspendsWithoutDiscard() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let saved = updates.submission.read()
        let normal = updates.exchange
        let path = adoption.executable
        let away = path + ".away"
        updates.exchange = { body, socket, limit in
            if body["type"] as? String == "host_updates_report" { XCTAssertEqual(rename(path, away), 0) }
            return normal(body, socket, limit)
        }
        poll()
        XCTAssertEqual(updates.submission.read(), saved)
        updates = HostUpdates(paths: paths, configured: { true })
        updates.exchange = normal
        poll()
        XCTAssertNil(owner.installationID)
        XCTAssertEqual(updates.submission.read(), saved)
        XCTAssertTrue(bodies.compactMap { $0["id"] }.isEmpty)
        XCTAssertEqual(rename(away, path), 0)
        poll()
        XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [admission])
        XCTAssertEqual(updates.submission.read(), .absent)
    }

    func testRenewalSurvivesBothFailedPublicationsAndRestart() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let normal = updates.exchange
        updates.exchange = { [unowned self] body, socket, limit in
            let result = normal(body, socket, limit)
            guard body["type"] as? String == "upgrade_request" else { return result }
            self.updates.disposition.syncPublication = { _ in -1 }
            self.updates.submission.syncPublication = { _ in -1 }
            return .success(["ok": false, "refused": "invalid_token"])
        }
        poll()
        XCTAssertEqual(updates.disposition.read(), .absent)
        XCTAssertEqual(updates.submission.read().value?.requestID, admission)
        updates = HostUpdates(paths: paths, configured: { true })
        updates.exchange = normal
        updates.disposition.syncPublication = { _ in -1 }
        updates.submission.syncPublication = { _ in -1 }
        poll()
        XCTAssertEqual(updates.submission.read().value?.requestID, admission)
        updates.disposition.syncPublication = fsync
        updates.submission.syncPublication = fsync
        poll()
        XCTAssertNil(updates.submission.read().value?.requestID)
        let fresh = String(repeating: "f", count: 32)
        owner.owner?.updates?.upgradeToken = fresh
        poll()
        XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [admission, fresh])
        XCTAssertEqual(updates.submission.read(), .absent)
    }

    func testDefinitiveRefusalSurvivesUnavailableJournalAcrossRestart() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let normal = updates.exchange
        updates.disposition.syncPublication = { _ in -1 }
        updates.exchange = { body, socket, limit in
            let result = normal(body, socket, limit)
            return body["type"] as? String == "upgrade_request" ? .success(["ok": false, "refused": "revoked"]) : result
        }
        poll()
        XCTAssertEqual(updates.disposition.read(), .absent)
        XCTAssertEqual(updates.submission.read().value?.requestID, admission)
        updates = HostUpdates(paths: paths, configured: { true })
        updates.exchange = normal
        poll()
        XCTAssertEqual(owner.engineSubmissionRefused, true)
        XCTAssertEqual(updates.submission.read(), .absent)
        XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [admission])
    }

    func testDiscardSurvivesBothFailedWritesAndRestoredBinary() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let file = URL(fileURLWithPath: adoption.executable)
        updates.disposition.syncPublication = { _ in -1 }
        updates.submission.remove = { _, _ in -1 }
        try Data("other".utf8).write(to: file)
        poll()
        XCTAssertEqual(updates.disposition.read(), .absent)
        XCTAssertNotNil(updates.submission.read().value)
        try Data("binary".utf8).write(to: file)
        let normal = updates.exchange
        updates = HostUpdates(paths: paths, configured: { true })
        updates.exchange = normal
        poll()
        XCTAssertEqual(updates.submission.read(), .absent)
        XCTAssertTrue(bodies.compactMap { $0["id"] }.isEmpty)
    }

    func testExpiredIDRemovalMustPersistAcrossRestartBeforeResend() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let normal = updates.exchange
        updates.exchange = { [unowned self] body, socket, limit in
            let result = normal(body, socket, limit)
            guard body["type"] as? String == "upgrade_request" else { return result }
            self.updates.submission.syncPublication = { _ in -1 }
            return .success(["refused": "expired"])
        }
        poll()
        XCTAssertEqual(updates.submission.read().value?.requestID, admission)
        let next = String(repeating: "f", count: 32)
        owner.owner?.updates?.upgradeToken = next
        poll()
        updates = HostUpdates(paths: paths, configured: { true })
        updates.exchange = normal
        updates.submission.syncPublication = { _ in -1 }
        poll()
        XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [admission])
        XCTAssertEqual(updates.submission.read().value?.requestID, admission)
        updates.submission.syncPublication = fsync
        poll()
        XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [admission, next])
        XCTAssertEqual(updates.submission.read(), .absent)
    }

    func testDefinitiveRefusalIsPublishedAcrossRestart() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let normal = updates.exchange
        updates.exchange = { body, socket, limit in
            let result = normal(body, socket, limit)
            return body["type"] as? String == "upgrade_request" ? .success(["refused": "stale_generation"]) : result
        }
        poll()
        XCTAssertNil(owner.engineSubmissionID)
        XCTAssertEqual(owner.engineSubmissionRefused, true)
        updates = HostUpdates(paths: paths, configured: { true })
        updates.exchange = normal
        poll()
        XCTAssertEqual(owner.engineSubmissionRefused, true)
        XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [admission])
    }

    func testBuildOneRecordIsClearedWithoutSending() throws {
        let old: Object = ["id": admission, "token": "selection", "generation": "7",
                           "executable": adoption.executable, "dataRoot": adoption.dataRoot,
                           "binaryHash": try XCTUnwrap(EngineSubmission.hash(adoption.executable))]
        let url = paths.support.appendingPathComponent(updates.submission.name)
        XCTAssertTrue(JSONFile.writeData(try JSONSerialization.data(withJSONObject: old), to: url))
        XCTAssertEqual(chmod(url.path, 0o600), 0)
        poll()
        XCTAssertEqual(updates.submission.read(), .absent)
        XCTAssertFalse(bodies.contains { $0["type"] as? String == "upgrade_request" })
    }

    func testGenerationNoneAndStaleRefusal() throws {
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
        let id = try XCTUnwrap(updates.submission.read().value?.recordID)
        XCTAssertNotNil(UUID(uuidString: id))
        let normal = updates.exchange
        updates.exchange = { body, socket, limit in
            _ = normal(body, socket, limit)
            return body["type"] as? String == "upgrade_request" ? .success(["refused": "stale_generation"]) : .success(["ok": true])
        }
        poll()
        XCTAssertEqual(bodies.last?["generation"] as? String, "none")
        XCTAssertEqual(bodies.last?["id"] as? String, admission)
        XCTAssertNotEqual(bodies.last?["id"] as? String, id)
        XCTAssertNil(owner.engineSubmissionID)
        XCTAssertEqual(updates.submission.read(), .absent)
        poll()
        XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [admission])
    }

    func testDefinitiveRefusalClearsRecordedGenerationWithoutResubmitting() throws {
        let normal = updates.exchange
        poll()
        for (index, refusal) in ["stale_generation", "revoked"].enumerated() {
            bodies.removeAll()
            let id = String(repeating: String(index), count: 32)
            owner.owner?.updates?.upgradeToken = id
            let recorded = try XCTUnwrap(owner.lastGeneration)
            XCTAssertEqual(updates.deferEngine(adoption, generation: String(recorded)), .saved)
            if refusal == "stale_generation" { owner.owner?.updates?.generation = recorded + 1 }
            updates.exchange = { body, socket, limit in
                let result = normal(body, socket, limit)
                return body["type"] as? String == "upgrade_request" ? .success(["refused": refusal]) : result
            }
            poll()
            XCTAssertEqual(bodies.last?["generation"] as? Int, recorded)
            XCTAssertEqual(updates.submission.read(), .absent)
            XCTAssertNil(owner.engineSubmissionID)
            owner.owner?.updates?.upgradeToken = admission
            poll()
            XCTAssertEqual(bodies.compactMap { $0["id"] as? String }, [id])
        }
    }

    func testLocalCancellationLeaveAdoptionAndBinaryChanges() throws {
        func save() throws -> String {
            XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .saved)
            return try XCTUnwrap(updates.submission.read().value?.recordID)
        }
        let id = try save()
        XCTAssertEqual(updates.cancel(id, snapshot: owner, limit: 1), .cancelled)
        XCTAssertEqual(updates.submission.read(), .absent)
        _ = try save()
        poll(leave: Date())
        XCTAssertEqual(updates.submission.read(), .absent)
        XCTAssertEqual(bodies.last?["updater"] as? String, "leaving")
        owner.owner = nil
        _ = try save()
        adoption.dataRoot += "/different"
        poll()
        XCTAssertEqual(updates.submission.read(), .absent)
        _ = try save()
        try Data("changed".utf8).write(to: URL(fileURLWithPath: adoption.executable))
        poll()
        XCTAssertEqual(updates.submission.read(), .absent)
    }

    func testLinkedSubmissionIsNeverReplacedOrFollowed() throws {
        let link = paths.support.appendingPathComponent(updates.submission.name)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: adoption.executable)
        XCTAssertEqual(updates.deferEngine(adoption, generation: "none"), .notSaved)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), adoption.executable)
        XCTAssertEqual(try Data(contentsOf: link), Data("binary".utf8))
    }
}

final class UnifiedDriverTests: LabCase {
    private func start(capable: Bool = true, managed: Bool = true) -> Snapshot {
        let config: Object = ["upgrade_token": admission, "generation": 4, "token": "displayed"]
        lab.temper(["telegram_bot": "@bree_bot", "unified_updates": capable, "updates": config,
                    "managed": managed, "step_state": "waiting", "step_outcome": "busy_return"])
        lab.adopt()
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        return lab.until("running") { $0.view == "running" && $0.pending == nil }
    }

    private func requests() throws -> [Object] {
        let file = lab.data.url.appendingPathComponent("fake.json")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Object)
        return json["update_requests"] as? [Object] ?? []
    }

    func testAdoptionIDSurvivesStarterAndCLIReplacementUntilCompletedLeave() throws {
        lab.adopt(consent: false, permissions: nil)
        let paths = lab.config.paths
        let original = try XCTUnwrap(lab.adoption?.adoptionID)
        XCTAssertTrue(JSONValue.matches(original, "^[0-9a-f]{32}$"))
        var info = stat()
        XCTAssertEqual(lstat(paths.adoption.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFREG)
        XCTAssertEqual(info.st_mode & 0o7777, 0o600)
        XCTAssertEqual(info.st_nlink, 1)
        lab.newStarter()
        lab.tick()
        XCTAssertEqual(lab.adoption?.adoptionID, original)
        let replacement = lab.root.appendingPathComponent("replacement")
        try FileManager.default.copyItem(at: Lab.standIn, to: replacement)
        XCTAssertEqual(rename(replacement.path, lab.executable), 0)
        lab.adopt()
        XCTAssertEqual(lab.adoption?.adoptionID, original)

        let leave = AppLeaveRecord(phase: .done, started: Date(), phaseAt: Date(),
                                   executable: lab.executable, dataRoot: lab.data.url.path)
        XCTAssertTrue(JSONFile.write(leave, to: paths.leave))
        XCTAssertTrue(AppLeaveRecord.finish(at: paths.leave))
        lab.newStarter()
        lab.tick() // A starter poll can reconcile the leave before the setup request.
        lab.adopt()
        let next = try XCTUnwrap(lab.adoption?.adoptionID)
        XCTAssertTrue(JSONValue.matches(next, "^[0-9a-f]{32}$"))
        XCTAssertNotEqual(next, original)
        lab.newStarter()
        lab.adopt()
        XCTAssertEqual(lab.adoption?.adoptionID, next)
    }

    func testReadoptionRetriesFailedIDSaveBeforeForgettingLeave() throws {
        lab.adopt()
        let original = try XCTUnwrap(lab.adoption)
        let file = lab.config.paths.leave
        let leave = AppLeaveRecord(phase: .done, started: Date(), phaseAt: Date(),
                                   executable: lab.executable, dataRoot: lab.data.url.path)
        lab.newStarter()
        XCTAssertTrue(JSONFile.write(leave, to: file))
        XCTAssertTrue(AppLeaveRecord.finish(at: file))
        lab.driver.updates.adoptionFile.syncPublication = { _ in -1 }
        _ = lab.ask(.findBriglia)
        XCTAssertEqual(lab.ask(.adopt(index: 0, replace: false)).refusal, "could_not_save")
        XCTAssertEqual(lab.adoption, original)
        XCTAssertFalse(lab.driver.updates.leaveReconciled)
        lab.newStarter()
        lab.adopt()
        XCTAssertTrue(lab.driver.updates.leaveReconciled)
        XCTAssertNotEqual(try XCTUnwrap(lab.adoption?.adoptionID), original.adoptionID)
    }

    func testLegacyAdoptionMustSaveAndReadBackBeforeFirstReport() throws {
        lab.temper(["telegram_bot": "@bree_bot", "unified_updates": true])
        lab.adopt()
        let paths = lab.config.paths
        var legacy = try XCTUnwrap(lab.adoption)
        legacy.adoptionID = nil
        XCTAssertTrue(JSONFile.write(legacy, to: paths.adoption))
        lab.newStarter()
        var attempts = 0
        lab.driver.updates.adoptionFile.syncPublication = { _ in attempts += 1; return -1 }
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        lab.until("running with a failed adoption save") { $0.view == "running" && $0.pending == nil }
        try lab.driver.queue.sync {
            XCTAssertGreaterThan(attempts, 0)
            XCTAssertNil(lab.adoption?.adoptionID)
            XCTAssertFalse(try requests().contains { $0["type"] as? String == "host_updates_report" })
            let before = try XCTUnwrap(lab.adoption)
            lab.driver.updates.adoptionFile.syncPublication = fsync
            lab.driver.tick()
            let saved = try XCTUnwrap(lab.driver.updates.adoptionFile.read().value)
            let id = try XCTUnwrap(saved.adoptionID)
            XCTAssertTrue(JSONValue.matches(id, "^[0-9a-f]{32}$"))
            var expected = before
            expected.adoptionID = id
            XCTAssertEqual(saved, expected)
            let first = try XCTUnwrap(try requests().first { $0["type"] as? String == "host_updates_report" })
            XCTAssertEqual(first["adoption_id"] as? String, id)
        }
    }

    func testFreshCancelDecisionReturnsNonCancellableIntentBeforeNextPublication() throws {
        _ = start()
        for (index, state) in ["deciding", "installing", "authorized"].enumerated() {
            let id = String(format: "%032x", index + 1)
            func observe(_ steps: [[String: String]]) {
                let active: Object = ["id": id, "steps": steps, "waiting_for": "free"]
                lab.temper(["updates": ["generation": 4, "active": active] as Object])
            }
            let engine = ["kind": "cli", "state": "waiting"]
            observe(state == "authorized" ? [engine, ["kind": "app", "state": "wanted"]] : [engine])
            let waiting = lab.tick()
            XCTAssertEqual(waiting.updates?.active?.id, id)
            XCTAssertEqual(waiting.updates?.active?.canCancel, true)
            if state == "authorized" {
                observe([["kind": "cli", "state": "done", "outcome": "done"], ["kind": "app", "state": state]])
            } else {
                observe([["kind": "cli", "state": state]])
            }
            let reply = lab.ask(.cancelUpdate(id: id))
            guard case .accepted(let fresh)? = reply.update else { return XCTFail(state) }
            XCTAssertEqual(fresh.id, id)
            XCTAssertEqual(fresh.steps.last?.state.rawValue, state)
            XCTAssertFalse(fresh.canCancel)
            XCTAssertEqual(reply.snapshot?.pass, waiting.pass)
            XCTAssertEqual(HostXPCCodec.decodeReply(HostXPCCodec.encode(reply))?.update, .accepted(fresh))
        }
        for replacement in [false, true] {
            let id = String(repeating: replacement ? "b" : "c", count: 32)
            var active = intent()
            active["id"] = id
            lab.temper(["updates": ["generation": 4, "active": active] as Object])
            let waiting = lab.tick()
            XCTAssertEqual(waiting.updates?.active?.id, id)
            XCTAssertEqual(waiting.updates?.active?.canCancel, true)
            let next = String(repeating: "d", count: 32)
            active["id"] = next
            let observed: Any = replacement ? active as Any : NSNull()
            lab.temper(["updates": ["generation": 4, "active": observed] as Object])
            let reply = lab.ask(.cancelUpdate(id: id))
            let decoded = try XCTUnwrap(HostXPCCodec.decodeReply(HostXPCCodec.encode(reply)))
            let fresh = try XCTUnwrap(decoded.snapshot)
            XCTAssertGreaterThan(try XCTUnwrap(fresh.pass), try XCTUnwrap(waiting.pass))
            XCTAssertEqual(fresh.pass, lab.driver.snapshot().pass)
            XCTAssertEqual(fresh.updates, lab.driver.snapshot().updates)
            if replacement {
                XCTAssertEqual(fresh.updates?.active?.id, next)
                XCTAssertEqual(fresh.updates?.active?.canCancel, true)
            } else {
                XCTAssertEqual(fresh.updates?.explicitlyIdle, true)
                XCTAssertNil(fresh.updates?.active)
            }
        }
        XCTAssertFalse(try requests().contains { $0["type"] as? String == "upgrade_cancel" })
    }

    func testLaunchAndWireThroughPrivateStandIn() throws {
        lab.config.updaterConfigured = true
        lab.newStarter()
        let running = start(managed: false)
        lab.until("managed after the ok report") { $0.updates?.managed == true }
        let child = try XCTUnwrap(lab.launch?.process)
        XCTAssertEqual(Proc.environment(of: child.pid)?["BRIGLIA_HOST_FEATURES"], "unified_updates,host_api_max=1")
        XCTAssertEqual(running.updates?.active?.steps.first?.outcome, .busyReturn)
        XCTAssertNil(running.updates?.appStepWanted)
        guard case .accepted? = lab.ask(.unifiedUpdate(token: "displayed", generation: "4", offerID: nil)).update else {
            return XCTFail("unified request")
        }
        guard case .accepted? = lab.ask(.cancelUpdate(id: admission)).update else { return XCTFail("cancel") }
        let generation = try XCTUnwrap(running.updates?.generation)
        guard case .accepted = UpdateWire.get(id: admission, generation: generation, on: lab.data.socket, limit: 2) else { return XCTFail("get") }
        XCTAssertEqual(lab.ask(.checkBoth).update, .checked)
        let calls = try requests()
        XCTAssertEqual(calls.compactMap { $0["type"] as? String },
                       ["host_updates_report", "upgrade_request", "upgrade_cancel", "upgrade_get", "command"])
        for call in calls { XCTAssertNotNil(call["ref"] as? String) }
        let first = try XCTUnwrap(calls.first)
        XCTAssertEqual(first["generation"] as? Int, 4)
        XCTAssertEqual((first["launch"] as? Object)?["instance_id"] as? String, running.owner?.instanceID)
        XCTAssertEqual(first["updater"] as? String, "ok")
        // A replay of the admitted id can still succeed. Use a fresh
        // CLI-issued id to test the loss of management.
        let fresh = String(repeating: "b", count: 32)
        lab.temper(["updates": ["upgrade_token": fresh, "generation": 4, "token": "displayed"] as Object])
        lab.driver.updates.configured = { false }
        lab.tick()
        let report = try XCTUnwrap(try requests().last)
        XCTAssertEqual(report["type"] as? String, "host_updates_report")
        XCTAssertEqual(report["generation"] as? Int, 4)
        XCTAssertEqual((report["launch"] as? Object)?["instance_id"] as? String, running.owner?.instanceID)
        XCTAssertEqual(report["updater"] as? String, "unavailable")
        let unmanaged = lab.tick()
        XCTAssertEqual(unmanaged.updates?.managed, false)
        XCTAssertEqual(unmanaged.updates?.upgradeToken, fresh)
        let next = UpdateWire.request(id: fresh, token: "displayed", generation: "4", offerID: nil)
        let refused = try AppSocket.request(next, on: lab.data.socket, expecting: "upgrade_request_result",
                                            ref: UpdateNotice.freshID(), limit: 2).get()
        XCTAssertEqual(refused["ok"] as? Bool, false)
        XCTAssertEqual(refused["refused"] as? String, "busy")
        XCTAssertNil(refused["intent"])
        let request = try XCTUnwrap(calls.first { $0["type"] as? String == "upgrade_request" })
        XCTAssertEqual(request["origin"] as? String, "app")
        XCTAssertEqual(request["id"] as? String, admission)
        XCTAssertEqual(request["token"] as? String, "displayed")
        XCTAssertEqual(request["generation"] as? Int, 4)
        XCTAssertTrue(request["offer_id"] is NSNull)
        let cancel = try XCTUnwrap(calls.first { $0["type"] as? String == "upgrade_cancel" })
        XCTAssertEqual(cancel["id"] as? String, admission)
        XCTAssertEqual(cancel["generation"] as? Int, 4)
        let get = try XCTUnwrap(calls.first { $0["type"] as? String == "upgrade_get" })
        XCTAssertEqual(get["id"] as? String, admission)
        XCTAssertEqual(get["generation"] as? Int, 4)
        XCTAssertEqual(calls.last?["line"] as? String, "/upgrade check")
        lab.temper(["check_result": "failed", "upgrade_cancel_refused": "unrecognised"])
        XCTAssertEqual(lab.ask(.checkBoth).update, .checkFailed)
        XCTAssertEqual(lab.ask(.cancelUpdate(id: admission)).update, .failed)
    }

    /// The CLI's socket layer refuses a new verb whose ref is missing or not a non-empty string, before the contract
    /// table and without changing state. The stand-in must not be looser (coordinator, 2026-12-14).
    func testStandInRefusesMissingOrMistypedRefOnEveryNewVerbFirst() throws {
        let instance = try XCTUnwrap(start(managed: false).owner?.instanceID)
        func raw(_ body: Object) throws -> Object {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { close(fd) }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let path = Array(lab.data.socket.path.utf8)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            XCTAssertEqual(connected, 0)
            var line = try JSONSerialization.data(withJSONObject: body)
            line.append(0x0A)
            XCTAssertEqual(line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }, line.count)
            // The socket greets first ("hello"), as the real CLI does; the reply is the next line.
            while true {
                var reply = Data()
                var byte: UInt8 = 0
                while read(fd, &byte, 1) == 1, byte != 0x0A { reply.append(byte) }
                let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: reply) as? Object)
                if object["type"] as? String != "hello" { return object }
            }
        }
        let report: Object = ["type": "host_updates_report", "generation": 4,
                              "adoption_id": "0123456789abcdef0123456789abcdef",
                              "launch": ["instance_id": instance, "image": 1] as Object, "updater": "ok", "host_api_max": 1,
                              "app": ["version": "1", "sequence": 1, "offer": NSNull(), "checked_at": NSNull(), "check": "none"] as Object,
                              "steps": [Object](), "notices_acked": [String]()]
        let bodies: [Object] = [
            report,
            ["type": "upgrade_request", "id": "a", "origin": "app", "generation": 4, "token": NSNull(), "offer_id": NSNull()],
            ["type": "upgrade_cancel", "id": "a", "generation": 4],
            ["type": "upgrade_get", "id": "a", "generation": 4],
            ["type": "upgrade_authorize", "id": "a", "step_gen": 1, "offer_id": "A", "claim": "c", "txn": "t", "generation": 4],
        ]
        // Keep scheduled starter reports from changing management while the state is compared.
        try lab.driver.queue.sync {
        let before = lab.driver.hostStatus(lab.data)?.updates?.managed
        for body in bodies {
            let verb = try XCTUnwrap(body["type"] as? String)
            for ref in [nil, 7, "", true] as [Any?] {
                var sent = body
                sent["ref"] = ref
                let reply = try raw(sent)
                XCTAssertEqual(reply["type"] as? String, verb + "_result", "\(verb) \(String(describing: ref))")
                XCTAssertEqual(reply["ok"] as? Bool, false, "\(verb) \(String(describing: ref))")
                XCTAssertEqual(reply["refused"] as? String, "request_unreadable", "\(verb) \(String(describing: ref))")
                XCTAssertNil(reply["intent"], verb)
            }
        }
        // No state changed: the otherwise valid ok report never established management.
        XCTAssertEqual(lab.driver.hostStatus(lab.data)?.updates?.managed, before)
        XCTAssertEqual(before, false)
        }
    }

    func testEveryC2ReceiverContractRowThroughPrivateStandIn() throws {
        let rows = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: Lab.receiverContract)) as? [Object])
        XCTAssertFalse(rows.isEmpty)
        let instance = try XCTUnwrap(start(managed: false).owner?.instanceID)
        // Keep scheduled starter reports from changing management between a
        // row's setup, request and status reads.
        try lab.driver.queue.sync { try checkReceiverRows(rows, instance: instance) }
    }

    private func checkReceiverRows(_ rows: [Object], instance: String) throws {
        func send(_ body: Object) throws -> Object {
            let verb = try XCTUnwrap(body["type"] as? String)
            return try AppSocket.request(body, on: lab.data.socket, expecting: verb + "_result",
                                         ref: UpdateNotice.freshID(), limit: 2).get()
        }
        func readStatus() throws -> OwnerUpdates {
            try XCTUnwrap(lab.driver.hostStatus(lab.data)?.updates)
        }
        for row in rows {
            let name = try XCTUnwrap(row["name"] as? String)
            let initial = try XCTUnwrap(row["start"] as? Object, name)
            let generation = try XCTUnwrap(initial["generation"] as? Int, name)
            let managed = try XCTUnwrap(initial["managed"] as? Bool, name)
            let step: Object = ["id": "intent", "step_gen": 1, "offer_id": "A"]
            let seedLater = initial["seedAfterReport"] as? Bool == true
            let seeded = initial["intent"] as? Bool == true && !seedLater
            let state = initial["state"] as? String
            let adoptionID = initial["adoption_id"] as? String ?? "0123456789abcdef0123456789abcdef"
            let reportedAdoptionID = initial["reported_adoption_id"] as? String
            lab.temper(["updates": ["generation": generation], "step_state": nil, "reported_adoption_id": nil,
                        "app_step_wanted": seeded ? step : nil, "received_step": nil, "authorization_decisions": nil])
            func report(_ active: Bool, offer: String?, newAdoptionID: String? = nil) throws {
                var app: Object = ["version": "1", "sequence": 1, "offer": NSNull(), "check": "none", "checked_at": NSNull()]
                if let offer {
                    app["offer"] = ["offer_id": offer, "version": "2", "sequence": 2, "host_api": 1] as Object
                }
                let claim: Object = ["id": "intent", "step_gen": 1, "state": "claimed", "claim": "claim", "outcome": "claimed"]
                let includeClaim = seeded && active && state != "wanted" && newAdoptionID == nil
                let body: Object = ["type": "host_updates_report", "generation": generation, "host_api_max": 1,
                                    "adoption_id": newAdoptionID ?? adoptionID,
                                    "launch": ["instance_id": instance, "image": 1] as Object,
                                    "updater": active ? "ok" : "unavailable", "app": app,
                                    "steps": includeClaim ? [claim] : [], "notices_acked": [String]()]
                XCTAssertEqual(try send(body)["ok"] as? Bool, true, name)
            }
            var previous: String?
            if let old = initial["previous_offer_id"] as? String {
                try report(true, offer: old)
                previous = try XCTUnwrap(try readStatus().token, name)
            }
            var replayID: String?
            if initial["replay"] as? Bool == true {
                try report(true, offer: nil)
                let id = try XCTUnwrap(try readStatus().upgradeToken, name)
                let original = UpdateWire.request(id: id, token: nil, generation: String(generation), offerID: nil)
                XCTAssertEqual(try send(original)["ok"] as? Bool, true, name)
                replayID = id
            }
            if state == "authorized" && !managed { try report(true, offer: "A") }
            if state != "authorized" || managed { try report(managed, offer: initial["offer_id"] as? String) }
            if state == "authorized" {
                let bind: Object = ["type": "upgrade_authorize", "generation": generation, "id": "intent",
                                    "step_gen": 1, "offer_id": "A", "claim": "claim", "txn": "txn"]
                XCTAssertEqual(try send(bind)["ok"] as? Bool, true, name)
                if !managed { try report(false, offer: nil) }
            } else if state == "cancelled" {
                XCTAssertEqual(try send(["type": "upgrade_cancel", "generation": generation, "id": "intent"])["ok"] as? Bool, true, name)
            }
            if let reportedAdoptionID {
                // Establish the new reporter without replaying the original adoption's claim.
                try report(managed, offer: initial["offer_id"] as? String, newAdoptionID: reportedAdoptionID)
            }
            if seedLater {
                var saved = step
                saved["state"] = state
                saved["generation"] = generation
                saved["seed"] = 1
                lab.temper(["app_step_wanted": step, "received_step": saved])
            }
            let before = try readStatus()
            XCTAssertEqual(before.managed, managed, name)
            XCTAssertEqual(before.generation, generation, name)
            let token = try XCTUnwrap(before.token, name)
            if let previous { XCTAssertNotEqual(previous, token, name) }
            var body = try XCTUnwrap(row["request"] as? Object, name)
            if var launch = body["launch"] as? Object, launch["instance_id"] as? String == "$instance" {
                launch["instance_id"] = instance
                body["launch"] = launch
            }
            if body["id"] as? String == "$id" { body["id"] = try XCTUnwrap(replayID ?? before.upgradeToken, name) }
            if body["token"] as? String == "$token" { body["token"] = token }
            if body["token"] as? String == "$previous" { body["token"] = try XCTUnwrap(previous, name) }
            let reply = try send(body)
            let expected = try XCTUnwrap(row["result"] as? String, name)
            if expected == "ok" {
                XCTAssertNil(reply["refused"], name)
                if body["type"] as? String != "upgrade_get" { XCTAssertEqual(reply["ok"] as? Bool, true, name) }
                if ["upgrade_get", "upgrade_cancel", "upgrade_request"].contains(body["type"] as? String ?? "") {
                    XCTAssertNotNil(reply["intent"] as? Object, name)
                }
            } else {
                XCTAssertEqual(reply["ok"] as? Bool, false, name)
                XCTAssertEqual("refused: " + (try XCTUnwrap(reply["refused"] as? String, name)), expected, name)
                XCTAssertNil(reply["intent"], name)
            }
            let after = try readStatus()
            XCTAssertEqual(after.managed, try XCTUnwrap(row["managed"] as? Bool, name), name)
            if let expected = row["after"] as? Object {
                let file = lab.data.url.appendingPathComponent("fake.json")
                let saved = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Object, name)
                let actual = try XCTUnwrap(saved["received_step"] as? Object, name)
                if let reportedAdoptionID {
                    XCTAssertEqual(saved["reported_adoption_id"] as? String, reportedAdoptionID, name)
                    XCTAssertEqual(actual["adoption_id"] as? String, adoptionID, name)
                }
                for key in ["state", "outcome", "claim", "txn"] {
                    XCTAssertEqual(actual[key] as? String, expected[key] as? String, name + " " + key)
                }
                XCTAssertEqual(actual["step_gen"] as? Int, expected["step_gen"] as? Int, name)
                if expected["outcome"] is NSNull {
                    let current = try XCTUnwrap(after.active?.steps.first, name)
                    XCTAssertEqual(current.state.rawValue, expected["state"] as? String, name)
                    XCTAssertEqual(current.stepGen, expected["step_gen"] as? Int, name)
                } else { XCTAssertNil(after.active, name) }
                if body["type"] as? String == "upgrade_cancel" {
                    let intent = try XCTUnwrap(reply["intent"] as? Object, name)
                    XCTAssertEqual(intent["id"] as? String, "intent", name)
                    let returned = try XCTUnwrap((intent["steps"] as? [Object])?.first, name)
                    XCTAssertEqual(returned["state"] as? String, expected["state"] as? String, name)
                    XCTAssertEqual(returned["step_gen"] as? Int, expected["step_gen"] as? Int, name)
                    if expected["outcome"] is NSNull { XCTAssertTrue(intent["outcome"] is NSNull, name) }
                    else { XCTAssertEqual(intent["outcome"] as? String, "cancelled", name) }
                }
            }
        }
    }

    func testStandInRefusesMissingMistypedAndStaleFields() throws {
        _ = start()
        let report = try XCTUnwrap(try requests().first { $0["type"] as? String == "host_updates_report" })
        let request = UpdateWire.request(id: admission, token: nil, generation: "4", offerID: nil)
        func refused(_ body: Object, _ key: String, _ value: Any?, _ reason: String) throws {
            var changed = body
            changed[key] = value
            let verb = try XCTUnwrap(body["type"] as? String)
            let answer = try AppSocket.request(changed, on: lab.data.socket, expecting: verb + "_result",
                                               ref: UpdateNotice.freshID(), limit: 2).get()
            XCTAssertEqual(answer["ok"] as? Bool, false, verb + " " + key)
            XCTAssertEqual(answer["refused"] as? String, reason, verb + " " + key)
            XCTAssertNil(answer["intent"])
        }
        let cancel: Object = ["type": "upgrade_cancel", "generation": 4, "id": admission]
        let get: Object = ["type": "upgrade_get", "generation": 4, "id": admission]
        for body in [report, request, cancel, get] {
            for value in [nil, true, "4", 3, "none"] as [Any?] {
                try refused(body, "generation", value, "stale_generation")
            }
        }
        for key in ["launch", "updater", "host_api_max", "app", "steps", "notices_acked"] {
            try refused(report, key, nil, "request_unreadable")
            try refused(report, key, false, "request_unreadable")
        }
        let app = try XCTUnwrap(report["app"] as? Object)
        for key in ["version", "sequence", "check", "checked_at", "offer"] {
            var incomplete = app
            incomplete[key] = nil
            try refused(report, "app", incomplete, "request_unreadable")
        }
        try refused(report, "updater", "maybe", "invalid_report")
        try refused(report, "launch", ["instance_id": "another", "image": 1] as Object, "stale_image")
        for value in [nil, 42] as [Any?] {
            for key in ["id", "offer_id", "token"] { try refused(request, key, value, "invalid_token") }
            try refused(request, "origin", value, "revoked")
            try refused(cancel, "id", value, "invalid_token")
            try refused(get, "id", value, "unknown")
        }
        try refused(request, "id", String(repeating: "b", count: 32), "invalid_token")
        // Selection comparisons follow management in C2's admission order.
        lab.driver.updates.configured = { true }
        lab.tick()
        XCTAssertEqual(lab.tick().updates?.managed, true)
        try refused(request, "offer_id", "unreported", "superseded")
        try refused(request, "token", "different", "superseded")
    }

    func testReplacementSocketReceivesNoHostOnlyWrites() throws {
        let running = start()
        let replacement = try Lab()
        defer { replacement.tearDown() }
        replacement.temper(["unified_updates": true])
        let other = try replacement.startOutside()
        let ready = replacement.data.socket
        let deadline = Date().addingTimeInterval(5)
        while MenuLink.ask(on: ready, limit: 0.1) == nil, Date() < deadline { usleep(20_000) }
        XCTAssertNotNil(MenuLink.ask(on: ready, limit: 1))
        XCTAssertNotEqual(other.processIdentifier, running.owner?.pid)
        // Keep the original child and launch record intact. Only the
        // pathname changes after the starter has read host_status.
        let path = lab.data.socket
        lab.driver.afterLook = {
            XCTAssertEqual(rename(ready.path, path.path), 0)
        }
        let result = lab.ask(.checkBoth)
        lab.driver.afterLook = nil
        XCTAssertEqual(result.update, .checkFailed)
        XCTAssertNotNil(MenuLink.ask(on: path, limit: 1))
        lab.driver.queue.sync {
            let exchange = lab.driver.updates.exchange
            for verb in ["host_updates_report", "upgrade_request"] {
                guard case .failure(.wrongPeer) = exchange(["type": verb], path, 1) else {
                    return XCTFail("replacement received " + verb)
                }
            }
        }
        let data = try Data(contentsOf: replacement.data.url.appendingPathComponent("fake.json"))
        let recorded = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? Object)
        XCTAssertNil(recorded["update_requests"])
    }

    func testImmediateEngineCheckSucceedsAfterRequestSecond() throws {
        let scope = try XCTUnwrap(EngineCheckBoundary.Scope(start()))
        lab.temper(["immediate_engine_check": true])
        let checks = lab.driver.engineChecks
        let file = checks.file(scope)
        let wait = checks.wait
        var accepted: Double?
        var waitStarted = 0.0
        var waits = [Double]()
        var boundary: EngineCheckBoundary?
        checks.wallTime = {
            let now = Date().timeIntervalSince1970
            if accepted == nil { accepted = now }
            return now
        }
        checks.wait = { seconds in
            waitStarted = Driver.monotonicSeconds()
            waits.append(seconds)
            wait(seconds)
            // The final host_status must include changes during the wait.
            self.lab.temper(["engine_checked_at": 42, "engine_check": "ok"])
        }
        // Inspect the durable boundary before the refresh pass clears it.
        checks.syncPublication = { fd in
            boundary = file.read().value
            return fsync(fd)
        }
        defer { checks.wait = wait; checks.syncPublication = fsync }
        let reply = lab.ask(.checkBoth)
        let wall = try XCTUnwrap(accepted)
        XCTAssertEqual(waits, [wall.rounded(.down) + 1 - wall])
        let recorded = try XCTUnwrap(boundary)
        XCTAssertEqual(recorded.requestedAt, Int(wall))
        XCTAssertLessThanOrEqual(recorded.monotonic, waitStarted)
        XCTAssertEqual(recorded.observation?.checkedAt, 42)
        XCTAssertEqual(reply.update, .checked)
        XCTAssertGreaterThan(try XCTUnwrap(reply.snapshot?.updates?.cli?.checkedAt), recorded.floor)
        XCTAssertNil(reply.snapshot?.failedEngineCheck)
        XCTAssertEqual(file.read(), .absent)
        XCTAssertEqual(try requests().compactMap { $0["line"] as? String }, ["/upgrade check"])
    }

    func testImmediateEngineCheckRejectsRequestSecondResult() throws {
        _ = start()
        var wall = 100.75
        lab.driver.engineChecks.wallTime = { wall }
        lab.driver.engineChecks.wait = { wall += $0 }
        // Even a handled command can return an observation from the request second.
        let cli: Object = ["check": "ok", "checked_at": 100, "eligible": false, "latest": NSNull()]
        lab.temper(["immediate_engine_check": true])
        lab.driver.afterLook = {
            self.lab.driver.afterLook = nil
            self.lab.temper(["updates": ["cli": cli]])
        }
        defer { lab.driver.afterLook = nil }
        let reply = lab.ask(.checkBoth)
        let failure = try XCTUnwrap(reply.snapshot?.failedEngineCheck)
        XCTAssertNil(failure.observation?.checkedAt)
        XCTAssertEqual(failure.requestedAt, 100)
        XCTAssertEqual(reply.snapshot?.updates?.cli?.checkedAt, 100)
        XCTAssertEqual(reply.update, .checkFailed)
        XCTAssertEqual(try requests().compactMap { $0["line"] as? String }, ["/upgrade check"])
    }

    func testEngineCheckBoundsWaitOnStalledOrBackwardClock() throws {
        _ = start()
        let checks = lab.driver.engineChecks
        var wall = 100.75
        var waits = [Double]()
        checks.wallTime = { wall }
        for (start, end) in [(100.75, 100.75), (50.75, 40.0)] {
            wall = start
            checks.wait = { waits.append($0); wall = end }
            let reply = lab.ask(.checkBoth)
            XCTAssertEqual(reply.update, .checkFailed)
            let failure = try XCTUnwrap(reply.snapshot?.failedEngineCheck)
            XCTAssertEqual(failure.requestedAt, Int(start))
            XCTAssertEqual(failure.floor, 100)
            XCTAssertEqual(checks.file(failure.scope).read(), .value(failure))
        }
        XCTAssertEqual(waits, [0.25, 0.25])
        XCTAssertFalse(try requests().contains { $0["type"] as? String == "command" })
    }

    func testEngineCheckRejectsChangedImageDuringWait() throws {
        let running = start()
        let image = try XCTUnwrap(running.owner?.image)
        let checks = lab.driver.engineChecks
        let wait = checks.wait
        var wall = 100.75
        checks.wallTime = { wall }
        checks.wait = { seconds in
            wall += seconds
            self.lab.temper(["image": image + 1])
        }
        defer { checks.wait = wait }
        XCTAssertEqual(lab.ask(.checkBoth).update, .checkFailed)
        XCTAssertFalse(try requests().contains { $0["type"] as? String == "command" })
        XCTAssertEqual(lab.tick().owner?.image, image + 1)
        XCTAssertNil(lab.driver.snapshot().failedEngineCheck)
    }

    func testRestoredObservationMustPostdateTheFailedCommandEvenAfterRestart() throws {
        _ = start()
        let earlier = Int(Date().timeIntervalSince1970) - 60
        func publish(_ time: Int, check: String = "ok") {
            let cli: Object = ["check": check, "checked_at": time, "eligible": false, "latest": NSNull()]
            lab.temper(["updates": ["cli": cli]])
        }
        publish(earlier)
        XCTAssertEqual(lab.tick().updates?.cli?.checkedAt, earlier)
        // The window saw the old success. The starter's actual pre-command
        // observation and the command's refreshed observation are unavailable.
        lab.temper(["updates": ["cli": NSNull()]])
        let before = Driver.monotonicSeconds()
        let reply = lab.ask(.checkBoth)
        XCTAssertEqual(reply.update, .checkFailed)
        let failure = try XCTUnwrap(reply.snapshot?.failedEngineCheck)
        XCTAssertNil(failure.observation)
        XCTAssertGreaterThanOrEqual(failure.monotonic, before)
        XCTAssertGreaterThan(failure.requestedAt, earlier)
        XCTAssertEqual(HostXPCCodec.decodeReply(HostXPCCodec.encode(reply))?.snapshot?.failedEngineCheck, failure)
        publish(earlier)
        XCTAssertEqual(lab.tick().failedEngineCheck, failure)
        lab.temper(["image": 2])
        XCTAssertNil(lab.tick().failedEngineCheck)
        lab.temper(["image": 1])
        lab.newStarter()
        XCTAssertEqual(lab.tick().failedEngineCheck, failure)
        publish(failure.requestedAt)
        XCTAssertEqual(lab.tick().failedEngineCheck, failure)
        publish(failure.requestedAt + 1, check: "failed")
        XCTAssertEqual(lab.tick().failedEngineCheck, failure)
        publish(failure.requestedAt + 2)
        XCTAssertNil(lab.tick().failedEngineCheck)
        XCTAssertEqual(lab.driver.engineChecks.file(failure.scope).read(), .absent)
    }

    func testFailurePublicationRetriesAndUnreadableEvidenceSurvivesRelaunch() throws {
        _ = start()
        let cli: Object = ["check": "ok", "checked_at": 42, "eligible": false, "latest": NSNull()]
        lab.temper(["updates": ["cli": cli]])
        lab.driver.engineChecks.syncPublication = { _ in -1 }
        let reply = lab.ask(.checkBoth)
        XCTAssertEqual(reply.update, .checkFailed)
        let failure = try XCTUnwrap(reply.snapshot?.failedEngineCheck)
        XCTAssertEqual(failure.observation?.checkedAt, 42)
        let file = lab.driver.engineChecks.file(failure.scope)
        XCTAssertEqual(file.read(), .absent)
        XCTAssertEqual(lab.tick().failedEngineCheck, failure)
        lab.driver.engineChecks.syncPublication = fsync
        XCTAssertEqual(lab.tick().failedEngineCheck, failure)
        XCTAssertEqual(file.read(), .value(failure))
        let path = file.paths.support.appendingPathComponent(file.name)
        let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let backup = path.appendingPathExtension("backup")
        XCTAssertEqual(rename(path.path, backup.path), 0)
        XCTAssertEqual(symlink(backup.path, path.path), 0)
        lab.newStarter()
        XCTAssertEqual(lab.tick().engineCheckUnreadable, true)
        XCTAssertEqual(unlink(path.path), 0)
        XCTAssertEqual(rename(backup.path, path.path), 0)
        XCTAssertEqual(lab.tick().failedEngineCheck, failure)
        XCTAssertEqual(lab.driver.snapshot().engineCheckUnreadable, false)
    }

    func testUnchangedSuccessfulObservationAfterHandledCommandFails() throws {
        _ = start()
        // Freeze what host_status publishes even though the stand-in
        // handles the command. The old whole-second floor alone would pass.
        let cli: Object = ["check": "ok", "checked_at": Int(Date().timeIntervalSince1970) + 1,
                           "eligible": false, "latest": NSNull()]
        lab.temper(["updates": ["cli": cli]])
        XCTAssertEqual(lab.ask(.checkBoth).update, .checkFailed)
        XCTAssertEqual(try requests().last?["line"] as? String, "/upgrade check")
    }

    func testFreshLocalRouteRejectsChangedOwnersAndUnreadableAdoption() throws {
        let absent = lab.tick()
        XCTAssertEqual(UpdateRoute(absent, enabled: true), .appOnly)
        XCTAssertEqual(lab.ask(.confirmLocalUpdate(route: .appOnly)).update, .localConfirmed)
        _ = start(capable: false)
        XCTAssertEqual(lab.ask(.confirmLocalUpdate(route: .legacy)).update, .localConfirmed)
        lab.temper(["unified_updates": true, "image": 2])
        let changed = lab.ask(.confirmLocalUpdate(route: .legacy))
        XCTAssertEqual(changed.update, .offerChanged)
        XCTAssertEqual(UpdateRoute(changed.snapshot, enabled: true), .unified)
        lab.temper(["update_data_root": lab.root.path])
        XCTAssertEqual(UpdateRoute(lab.tick(), enabled: true), .terminal)
        lab.temper(["update_data_root": lab.data.url.path])
        XCTAssertEqual(lab.ask(.confirmLocalUpdate(route: .terminal)).update, .offerChanged)
        XCTAssertEqual(lab.ask(.confirmLocalUpdate(route: .appOnly)).update, .offerChanged)
        try Data("unreadable".utf8).write(to: lab.config.paths.adoption)
        let unreadable = lab.ask(.confirmLocalUpdate(route: .appOnly))
        XCTAssertEqual(unreadable.update, .offerChanged)
        XCTAssertEqual(unreadable.snapshot?.recordsReadable, false)
        XCTAssertEqual(UpdateRoute(unreadable.snapshot, enabled: true), .unavailable)
    }

    func testOffClickCannotMoveToAnotherInstallationOrBinary() throws {
        lab.adopt()
        let paths = lab.config.paths
        let offer = verified(String(repeating: "d", count: 64), serial: 1)
        _ = UpdateNoticeStore.publish(offer, UpdateRecordsFile(paths: paths))
        let id = try XCTUnwrap(offer.offerID)
        let displayed = UpdateSelection(snapshot: lab.tick(), enabled: true, offerID: id)
        let click = try XCTUnwrap(displayed.request)
        XCTAssertNotNil(displayed.installationID)
        XCTAssertEqual(lab.ask(.deferEngine(generation: "none", offerID: id)).update, .offerChanged)
        let original = try XCTUnwrap(lab.adoption)
        var replacement = original
        replacement.executable = lab.home.appendingPathComponent(".local/bin/second-standin").path
        try FileManager.default.copyItem(atPath: original.executable, toPath: replacement.executable)
        XCTAssertTrue(JSONFile.write(replacement, to: paths.adoption))
        XCTAssertNotEqual(lab.tick().installationID, displayed.installationID)
        XCTAssertEqual(lab.ask(click).update, .offerChanged)
        XCTAssertTrue(JSONFile.write(original, to: paths.adoption))
        XCTAssertEqual(lab.tick().installationID, displayed.installationID)
        // Same paths, different bytes after the displayed observation.
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: original.executable))
        try file.seekToEnd()
        try file.write(contentsOf: Data([0]))
        try file.close()
        XCTAssertEqual(lab.ask(click).update, .offerChanged)
        XCTAssertEqual(lab.driver.updates.submission.read(), .absent)
    }

    private func offClick() throws -> HostRequest {
        lab.adopt()
        let notice = verified(String(repeating: "d", count: 64), serial: 1)
        _ = UpdateNoticeStore.publish(notice, UpdateRecordsFile(paths: lab.config.paths))
        return try XCTUnwrap(UpdateSelection(snapshot: lab.tick(), enabled: true, offerID: notice.offerID).request)
    }

    func testOffRetryAfterTerminalObservesInitialGenerationPreservesSubmission() throws {
        lab.temper(["unified_updates": true, "telegram_bot": "@bree_bot", "updates": ["generation": 0]])
        let click = try offClick()
        XCTAssertEqual(lab.ask(click).update, .saved)
        let saved = try XCTUnwrap(lab.driver.updates.submission.read().value)
        XCTAssertEqual(saved.generation, "none")
        let terminal = try lab.startOutside()
        let running = lab.until("Terminal generation zero") { $0.owner != nil && $0.lastGeneration == 0 }
        XCTAssertEqual(UpdateRoute(running, enabled: true), .terminal)
        XCTAssertEqual(lab.ask(.stop(instance: running.owner?.instanceID, confirmed: false)).code, "recorded")
        let off = lab.until("Off again") { UpdateRoute($0, enabled: true) == .off && !terminal.isRunning }
        XCTAssertEqual(off.lastGeneration, 0)
        guard case .deferEngine(_, let offer, _) = click else { return XCTFail("Off") }
        let retry = try XCTUnwrap(UpdateSelection(snapshot: off, enabled: true, offerID: offer).request)
        XCTAssertEqual(retry, .deferEngine(generation: "0", offerID: offer, installationID: off.installationID))
        XCTAssertEqual(lab.ask(retry).update, .saved)
        XCTAssertEqual(lab.driver.updates.submission.read(), .value(saved))
        let confirm = HostRequest.confirmLocalUpdate(route: .off)
        XCTAssertEqual(HostXPCCodec.decodeRequest(HostXPCCodec.encode(confirm)), confirm)
        XCTAssertEqual(lab.ask(.confirmLocalUpdate(route: .off)).update, .localConfirmed)
    }

    func testUnhashableOffInstallationAllowsTheAppUpdateWithoutSaving() throws {
        let click = try offClick()
        try FileManager.default.removeItem(atPath: lab.executable)
        XCTAssertEqual(lab.ask(click).update, .notSaved)
        let off = lab.tick()
        XCTAssertEqual(UpdateRoute(off, enabled: true), .off)
        XCTAssertNil(off.installationID)
        guard case .deferEngine(let generation, let offer, _) = click else { return XCTFail("Off") }
        let shown = UpdateSelection(snapshot: off, enabled: true, offerID: offer)
        XCTAssertEqual(lab.ask(try XCTUnwrap(shown.request)).update, .notSaved)
        XCTAssertEqual(lab.ask(.deferEngine(generation: generation, offerID: "different")).update, .offerChanged)
        XCTAssertEqual(lab.driver.updates.submission.read(), .absent)
    }

    func testUnreadableSecondAdoptionReadSuspendsUntilRestartAndRecovery() throws {
        lab.config.updaterConfigured = true
        lab.newStarter()
        let click = try offClick()
        XCTAssertEqual(lab.ask(click).update, .saved)
        let saved = try XCTUnwrap(lab.driver.updates.submission.read().value)
        let adoption = try XCTUnwrap(lab.adoption)
        let file = lab.config.paths.adoption
        lab.driver.afterLook = { XCTAssertTrue(JSONFile.writeData(Data("{".utf8), to: file)) }
        XCTAssertFalse(lab.tick().recordsReadable)
        lab.newStarter()
        XCTAssertFalse(lab.tick().recordsReadable)
        XCTAssertEqual(lab.driver.updates.submission.read().value, saved)
        XCTAssertTrue(JSONFile.write(adoption, to: file))
        XCTAssertEqual(lab.tick().engineSubmissionID, saved.recordID)
        lab.temper(["telegram_bot": "@bree_bot", "unified_updates": true, "managed": true,
                    "updates": ["upgrade_token": admission, "generation": 0] as Object])
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        lab.until("recovered admission") { $0.view == "running" && $0.engineSubmissionID == nil }
        XCTAssertEqual(try requests().compactMap { $0["id"] as? String }, [admission])
        XCTAssertEqual(lab.driver.updates.submission.read(), .absent)
    }

    func testCompletedLeaveWithFailedDiscardSurvivesSameExecutableReadoption() throws {
        lab.temper(["unified_updates": true])
        let click = try offClick()
        XCTAssertEqual(lab.ask(click).update, .saved)
        let file = lab.config.paths.leave
        let record = AppLeaveRecord(phase: .done, started: Date(), phaseAt: Date(),
                                    executable: lab.executable, dataRoot: lab.data.url.path)
        XCTAssertTrue(JSONFile.write(record, to: file))
        lab.driver.updates.disposition.syncPublication = { _ in -1 }
        lab.driver.updates.submission.remove = { _, _ in -1 }
        lab.tick()
        XCTAssertEqual(lab.driver.updates.disposition.read(), .absent)
        XCTAssertNotNil(lab.driver.updates.submission.read().value)
        XCTAssertTrue(AppLeaveRecord.finish(at: file))
        let completed = file.appendingPathExtension("completed")
        XCTAssertEqual(JSONFile.read(AppLeaveRecord.self, at: completed), .value(record))
        lab.newStarter()
        _ = lab.ask(.findBriglia)
        XCTAssertEqual(lab.ask(.adopt(index: 0, replace: false)).code, "ok")
        XCTAssertEqual(lab.driver.updates.submission.read(), .absent)
        XCTAssertEqual(JSONFile.read(AppLeaveRecord.self, at: completed), .absent)
        XCTAssertNil(lab.tick().engineSubmissionID)
        XCTAssertFalse(try requests().contains { $0["type"] as? String == "upgrade_request" })
    }

    func testLegacyOwnerGetsNeitherReportNorCheck() throws {
        _ = start(capable: false)
        XCTAssertEqual(lab.ask(.checkBoth).update, .checkFailed)
        XCTAssertTrue(try requests().isEmpty)
    }

    func testOffRequestThroughPrivateStandInUsesOnlyIssuedIDAndNullSelection() throws {
        lab.config.updaterConfigured = true
        lab.newStarter()
        lab.temper(["telegram_bot": "@bree_bot", "unified_updates": true, "managed": true,
                    "updates": ["upgrade_token": admission, "generation": 0] as Object])
        lab.adopt()
        let offer = verified(String(repeating: "d", count: 64), serial: 1)
        _ = UpdateNoticeStore.publish(offer, UpdateRecordsFile(paths: lab.config.paths))
        let offerID = try XCTUnwrap(offer.offerID)
        let identity = try XCTUnwrap(lab.driver.snapshot().installationID)
        let saved = lab.ask(.deferEngine(generation: "none", offerID: offerID, installationID: identity))
        XCTAssertEqual(saved.update, .saved)
        let local = try XCTUnwrap(saved.snapshot?.engineSubmissionID)
        XCTAssertNotEqual(local, admission)
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        lab.until("Off admission") { $0.view == "running" && $0.pending == nil && $0.engineSubmissionID == nil }
        lab.tick()
        let calls = try requests().filter { $0["type"] as? String == "upgrade_request" }
        XCTAssertEqual(calls.count, 1)
        let request = try XCTUnwrap(calls.first)
        XCTAssertEqual(Set(request.keys), ["type", "ref", "id", "origin", "generation", "token", "offer_id"])
        XCTAssertNotNil(request["ref"] as? String)
        XCTAssertEqual(request["id"] as? String, admission)
        XCTAssertEqual(request["origin"] as? String, "app")
        XCTAssertEqual(request["generation"] as? String, "none")
        XCTAssertTrue(request["token"] is NSNull)
        XCTAssertTrue(request["offer_id"] is NSNull)
        XCTAssertEqual(lab.driver.updates.submission.read(), .absent)
    }

    func testLeavePrecedesStopEvenIfReportNeverAnswers() throws {
        let running = start()
        lab.temper(["host_updates_report_silent": true])
        let record = AppLeaveRecord(phase: .stopping, started: Date(), phaseAt: Date(),
                                    executable: lab.executable, dataRoot: lab.data.url.path)
        XCTAssertTrue(JSONFile.write(record, to: lab.config.paths.leave))
        let began = Driver.monotonicSeconds()
        XCTAssertEqual(lab.ask(.stop(instance: running.owner?.instanceID, confirmed: false)).code, "recorded")
        XCTAssertLessThan(Driver.monotonicSeconds() - began, 3)
        lab.until("off after silent report") { $0.view == "off" && $0.pending == nil }
        let calls = try requests()
        let leaving = try XCTUnwrap(calls.firstIndex { $0["updater"] as? String == "leaving" })
        let quit = try XCTUnwrap(calls.firstIndex { $0["type"] as? String == "quit" })
        XCTAssertLessThan(leaving, quit)
        XCTAssertEqual(calls.filter { $0["updater"] as? String == "leaving" }.count, 1)
    }

    func testOffRecordIsReadableBeforeXPCConfirmsAndCanBeCancelled() throws {
        lab.adopt()
        let paths = lab.config.paths
        let n = verified(String(repeating: "d", count: 64), serial: 1)
        let id = try XCTUnwrap(n.offerID)
        _ = UpdateNoticeStore.publish(n, UpdateRecordsFile(paths: paths))
        let identity = try XCTUnwrap(lab.driver.snapshot().installationID)
        XCTAssertEqual(lab.ask(.deferEngine(generation: "none", offerID: id, installationID: identity)).update, .saved)
        let file = lab.driver.updates.submission
        let saved = try XCTUnwrap(file.read().value)
        XCTAssertEqual(saved.dataRoot, lab.data.url.path)
        XCTAssertEqual(saved.executable, lab.executable)
        XCTAssertEqual(saved.generation, "none")
        let attrs = try FileManager.default.attributesOfItem(atPath: paths.support.appendingPathComponent(file.name).path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertNil(saved.requestID)
        XCTAssertEqual(lab.tick().engineSubmissionID, saved.recordID)
        XCTAssertEqual(lab.ask(.cancelUpdate(id: saved.recordID)).update, .cancelled)
        XCTAssertEqual(file.read(), .absent)
    }
}
