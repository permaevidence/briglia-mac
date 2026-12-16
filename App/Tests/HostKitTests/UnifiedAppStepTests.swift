import Darwin
import XCTest
import StarterCore
@testable import HostKit

private typealias Object = [String: Any]

private func offeredBuild(in folder: URL) -> UpdateOffer {
    let digest = String(repeating: "d", count: 64)
    let artifact = AppManifest.Artifact(url: folder.appendingPathComponent("unused"), sha256: digest, size: 1)
    let now = Date().addingTimeInterval(-2)
    let manifest = AppManifest(sequence: 23, version: "2.0.0", published: now, expires: now.addingTimeInterval(3600),
                               zip: artifact, dmg: artifact, teamID: "test", bundleID: "test", starterID: "starter",
                               appCDHash: String(repeating: "1", count: 40), starterCDHash: String(repeating: "2", count: 40),
                               minMacOS: MacOSVersion(major: 15, minor: 0, patch: 0), hostAPI: 1, digest: digest)
    return UpdateOffer(product: "test", manifest: manifest, stateSequence: 4, eligibleAt: now, checkedAt: now, decideBefore: 100)
}

final class UnifiedAppStepTests: XCTestCase {
    private var paths: HostPaths!
    private var host: HostUpdates!
    private var s: Snapshot!
    private var wanted: OwnerUpdates.Wanted!
    private let peer = AppClaimant(process: ProcessIdentity(pid: 42, startTime: 123, boot: "test"), version: 3)
    private let txn = UUID().uuidString.lowercased()

    override func setUpWithError() throws {
        let temp = try XCTUnwrap(realpath(NSTemporaryDirectory(), nil))
        defer { free(temp) }
        let folder = URL(fileURLWithPath: String(cString: temp)).appendingPathComponent("step-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        paths = HostPaths(support: folder)
        host = HostUpdates(paths: paths, configured: { true })
        host.steps.gone = { _ in false }
        let n = UpdateNotice(UpdateCheckReport(outcome: .offer(offeredBuild(in: folder)), clockBehind: false), serial: 1)
        guard case .published = UpdateNoticeStore.publish(n, host.records) else { return XCTFail("publish") }
        wanted = .init(id: "intent", stepGen: 7, offerID: try XCTUnwrap(n.offerID))
        s = Snapshot.empty(at: 1)
        s.observed = true
        s.ownerIsOwnChild = true
        s.ownerParentedHere = true
        s.adoption = .init(executable: folder.appendingPathComponent("fake").path, dataRoot: folder.path,
                           hostedConsent: true, hostedEstablished: true, permissionsPassed: nil, cliVersion: nil)
        s.adoption?.adoptionID = "0123456789abcdef0123456789abcdef"
        let block: Object = ["schema": 1, "managed": true, "generation": 2]
        s.owner = OwnerStatus.decode(["instance_id": "test", "pid": 42, "start_time": 30, "owner": ["kind": "host"],
                                      "image": 1, "capabilities": ["unified_updates"], "updates": block])
        observe("wanted")
    }

    private func observe(_ state: String) {
        let app: Object = ["kind": "app", "state": state, "step_gen": wanted.stepGen, "outcome": NSNull()]
        let active: Object = ["id": wanted.id, "steps": [app], "outcome": NSNull(), "waiting_for": "host"]
        var block: Object = ["schema": 1, "managed": true, "generation": 2, "active": active]
        if state == "wanted" {
            block["app_step_wanted"] = ["id": wanted.id, "step_gen": wanted.stepGen, "offer_id": wanted.offerID] as Object
        }
        s.owner?.updates = OwnerUpdates.parse(block)
    }

    private func claim() throws -> AppStepClaim {
        let grant = try XCTUnwrap(host.steps.claim(wanted, peer: peer, snapshot: s))
        observe("claimed")
        return grant
    }

    private func authorize(_ grant: AppStepClaim, answer: Result<Object, AppSocket.Failure> = .success(["ok": true]),
                           transaction: String? = nil) -> AppAuthorization {
        host.steps.authorize(wanted, claim: grant.claim, txn: transaction ?? txn, peer: peer, snapshot: s, limit: 1) {
            body, socket, _ in
            XCTAssertEqual(socket, DataRoot(self.paths.support.path).socket)
            XCTAssertEqual(body["type"] as? String, "upgrade_authorize")
            XCTAssertEqual(body["step_gen"] as? Int, 7)
            XCTAssertEqual(body["id"] as? String, self.wanted.id)
            XCTAssertEqual(body["offer_id"] as? String, self.wanted.offerID)
            XCTAssertEqual(body["claim"] as? String, grant.claim)
            XCTAssertEqual(body["generation"] as? Int, 2)
            XCTAssertEqual(body["txn"] as? String, self.txn)
            XCTAssertEqual(self.host.steps.file.read().value?.state, .authorizing)
            XCTAssertNotNil(UpdateLockHold.take(self.paths, limit: 0))
            return answer
        }
    }

    private func report() -> Object? {
        var row: Object?
        host.exchange = { body, _, _ in
            XCTAssertEqual(body["generation"] as? Int, self.s.updates?.generation)
            row = (body["steps"] as? [Object])?.first
            XCTAssertNotNil(UpdateLockHold.take(self.paths, limit: 0))
            return .success(["ok": true])
        }
        XCTAssertEqual(host.report(s, force: true, limit: 1), .sent)
        return row
    }

    private func state() -> String? { report()?["state"] as? String }

    func testClaimIsBoundToCurrentOfferStepAndPeer() throws {
        let original = try XCTUnwrap(wanted)
        let idle: Object = ["schema": 1, "managed": true, "generation": 2, "active": NSNull()]
        s.owner?.updates = OwnerUpdates.parse(idle)
        s.owner?.updates?.appStepWanted = wanted
        XCTAssertNil(host.steps.claim(wanted, peer: peer, snapshot: s))
        observe("wanted")
        wanted.offerID = "another"
        s.owner?.updates?.appStepWanted = wanted
        XCTAssertNil(host.steps.claim(wanted, peer: peer, snapshot: s))
        wanted = original
        s.owner?.updates?.appStepWanted = wanted
        var stale = original
        stale.stepGen -= 1
        XCTAssertNil(host.steps.claim(stale, peer: peer, snapshot: s))
        XCTAssertEqual(state(), "wanted")
        let grant = try claim()
        XCTAssertTrue(JSONValue.matches(grant.claim, "^[0-9a-f]{32}$"))
        XCTAssertEqual(try claim(), grant)
        let other = AppClaimant(process: peer.process, version: 4)
        XCTAssertNil(host.steps.claim(wanted, peer: other, snapshot: s))
        XCTAssertEqual(host.steps.file.read().value?.peer, peer)
        XCTAssertEqual(state(), "claimed")
        XCTAssertEqual(host.steps.authorize(wanted, claim: "stale", txn: txn, peer: peer, snapshot: s, limit: 1) {
            _, _, _ in XCTFail("stale claim"); return .failure(.closed)
        }, .refused("stale_claim"))
        observe("wanted")
        s.owner?.updates?.appStepWanted?.stepGen += 1
        XCTAssertEqual(authorize(grant), .refused("stale_claim"))
        var long = original
        long.id = String(repeating: "x", count: 129)
        XCTAssertNil(HostXPCCodec.decodeRequest(HostXPCCodec.encode(HostRequest.claimAppStep(long))))
        long = original
        long.offerID = String(repeating: "è", count: 65)
        XCTAssertFalse(HostRequest.claimAppStep(long).withinBounds)
        XCTAssertFalse(HostRequest.authorizeAppStep(original, claim: grant.claim, txn: "bad").withinBounds)
    }

    func testHintOnlyWhenDisconnectedAndRefusalEndsAsNotOpened() {
        var hints = 0
        host.steps.wake = { hints += 1; $0(false) }
        XCTAssertEqual(state(), "wanted")
        host.steps.dispatch(s, connected: true, now: 1)
        XCTAssertEqual(hints, 0)
        host.steps.dispatch(s, connected: false, now: 2)
        host.steps.dispatch(s, connected: false, now: 3)
        XCTAssertEqual(hints, 1)
        XCTAssertEqual(state(), "not_opened")
    }

    func testLaunchThatNeverConnectsTimesOut() {
        host.steps.wake = { $0(true) }
        XCTAssertEqual(state(), "wanted")
        host.steps.dispatch(s, connected: false, now: 1)
        XCTAssertEqual(state(), "wanted")
        host.steps.dispatch(s, connected: false, now: 31)
        XCTAssertEqual(state(), "not_opened")
    }

    func testUnknownWaitsAndRetryKeepsReservation() throws {
        let grant = try claim()
        let unknown: [Result<Object, AppSocket.Failure>] = [
            .failure(.closed), .failure(.timeout), .failure(.unsupported), .success(["ok": 1]),
            .success(["refused": "not_known"]), .success(["ok": true, "refused": "revoked"]), .success([:])
        ]
        for reply in unknown {
            XCTAssertEqual(authorize(grant, answer: reply), .wait)
            XCTAssertEqual(state(), "claimed")
            XCTAssertEqual(host.steps.file.read().value?.txn, txn)
        }
        XCTAssertEqual(authorize(grant), .authorized)
        XCTAssertEqual(authorize(grant), .authorized)
        XCTAssertEqual(authorize(grant, transaction: UUID().uuidString.lowercased()), .refused("different_txn"))
        XCTAssertEqual(state(), "exchanging")
    }

    func testTransportAndChangingWaitCodesShareOneDeadlineAcrossStarterRestart() throws {
        let grant = try claim()
        var now = 99.0
        host.clock = { now }
        XCTAssertEqual(host.steps.authorize(wanted, claim: grant.claim, txn: txn, peer: peer, snapshot: s, limit: 1) {
            _, _, _ in
            now = 100
            return .failure(.timeout)
        }, .wait)
        for code in ["unavailable", "not_known", "uncertain", "busy", "request_unreadable"] {
            now += 100
            XCTAssertEqual(authorize(grant, answer: .success(["refused": code])), .wait)
            XCTAssertEqual(state(), "claimed")
        }
        host = HostUpdates(paths: paths, configured: { true })
        host.clock = { now }
        host.steps.gone = { _ in false }
        now = 699
        XCTAssertEqual(state(), "claimed", "the wait starts at the answer")
        now = 700
        XCTAssertEqual(host.steps.authorize(wanted, claim: grant.claim, txn: txn, peer: peer, snapshot: s, limit: 1) {
            _, _, _ in XCTFail("authorization sent after deadline"); return .success(["ok": true])
        }, .refused("authorize_wait"))
        let receipt = try XCTUnwrap(report())
        XCTAssertEqual(receipt["state"] as? String, "failed")
        XCTAssertEqual(receipt["outcome"] as? String, "authorize_wait")
        XCTAssertTrue(receipt["txn"] is NSNull)
        XCTAssertEqual(authorize(grant), .refused("authorize_wait"))
    }

    func testLateOKCannotExchangeAndReceiptRespectsReceiverBinding() throws {
        let grant = try claim()
        var now = 50.0
        host.clock = { now }
        XCTAssertEqual(authorize(grant, answer: .success(["refused": "busy"])), .wait)
        now = 649.5
        XCTAssertEqual(host.steps.authorize(wanted, claim: grant.claim, txn: txn, peer: peer, snapshot: s, limit: 2) {
            _, _, limit in
            XCTAssertEqual(limit, 0.5)
            now = 651
            return .success(["ok": true])
        }, .refused("authorize_wait"))
        let receipt = try XCTUnwrap(report())
        XCTAssertEqual(receipt["state"] as? String, "failed")
        XCTAssertEqual(receipt["outcome"] as? String, "authorize_wait")
        XCTAssertEqual(receipt["txn"] as? String, txn)
    }

    func testLostClaimReplyAfterRestartAndUnknownStatus() throws {
        let grant = try claim()
        host = HostUpdates(paths: paths, configured: { true })
        host.steps.gone = { _ in false }
        observe("accepted")
        XCTAssertNil(wanted.current(in: try XCTUnwrap(s.updates)))
        observe("claimed")
        XCTAssertNil(s.updates?.appStepWanted)
        XCTAssertEqual(try claim(), grant)
        s.owner?.updates = OwnerUpdates.parse(["schema": 1, "managed": true, "generation": 2, "active": 42])
        XCTAssertEqual(authorize(grant), .wait)
        XCTAssertEqual(state(), "claimed")
    }

    func testUnreadableJournalNeverReleases() throws {
        let grant = try claim()
        XCTAssertEqual(authorize(grant), .authorized)
        host.steps.gone = { _ in true }
        try Data("bad journal".utf8).write(to: UpdateTransactionFile.url(paths))
        XCTAssertNil(report())
        XCTAssertEqual(host.steps.file.read().value?.state, .exchanging)
    }

    func testRefusalCodeSurvivesRestart() throws {
        let grant = try claim()
        XCTAssertEqual(authorize(grant, answer: .success(["refused": "revoked"])), .refused("revoked"))
        host = HostUpdates(paths: paths, configured: { true })
        let row = try XCTUnwrap(report())
        XCTAssertEqual(row["state"] as? String, "failed")
        XCTAssertEqual(row["outcome"] as? String, "revoked")
        XCTAssertEqual(authorize(grant), .refused("revoked"))
        XCTAssertEqual(host.steps.file.read().value?.txn, txn)
        XCTAssertTrue(row["txn"] is NSNull, "a refusal never authorized the reservation")
    }

    func testDisabledAfterClaimIsDistinctFromInstallationFailure() throws {
        let grant = try claim()
        XCTAssertTrue(grant.finish(.notOpened, paths: paths))
        host = HostUpdates(paths: paths, configured: { true })
        XCTAssertEqual(state(), "not_opened")
    }

    func testStageFailureUsesExistingCode() throws {
        XCTAssertTrue(try claim().finish(.failed("download:offline"), paths: paths))
        let row = try XCTUnwrap(report())
        XCTAssertEqual(row["state"] as? String, "failed")
        XCTAssertEqual(row["outcome"] as? String, "download:offline")
        XCTAssertTrue(row["txn"] is NSNull)
    }

    func testEveryReceiptStateAndFailureCodeUsesTheReceiverGrammar() throws {
        _ = try claim()
        var r = try XCTUnwrap(host.steps.file.read().value)
        let pattern = "^[a-z0-9_]{1,24}(:[a-z0-9_]{1,24})?$"
        r.authorized = true
        r.txn = txn
        for state in AppStepRecord.State.allCases {
            r.state = state
            let code = try XCTUnwrap(r.wire["outcome"] as? String)
            XCTAssertEqual(code, state.rawValue)
            XCTAssertTrue(JSONValue.matches(code, pattern), code)
        }
        let groups: [String: String] = [
            "staging": "mode volume folder lock moved",
            "download": "offline unreachable timeout too_large redirect not_https status file size sha256",
            "unpack": "ditto contents",
            "staged": "info bundle_id version bundle_version codesign requirement_app requirement_starter cdhash_app cdhash_starter notarization",
            "state": "fields schema product sequence issued highest chain lists promoted_entry promoted_order promoted_digest_repeated highest_mismatch withdrawn_entry withdrawn_not_promoted withdrawn_duplicate current current_not_promoted current_not_newest current_withdrawn key_entry key_duplicate key_material_repeated no_active_key retired_key_active",
            "manifest": "fields schema channel sequence version times platforms team_id bundle_id starter_id cdhash min_macos host_api zip dmg not_current identity expired",
            "answer": "fields eligible_reason eligible_times validity nonce request echo state_sequence expired key_retired",
            "chain": "cycle previous_product too_long",
            "not_eligible": "withdrawn not_current unknown_release closed wrong_client too_new",
            "floor": "briglia-mac Briglia-Mac",
            "network": "manifest_unpublished offline"
        ]
        var codes = ["records", "no_release_key", "cancelled_stop", "stale_claim", "different_txn", "expired",
                     "revoked", "stale_generation", "invalid_token", "failed", "unfinished", "record", "lock",
                     "record_unreadable", "installed_unknown", "installed_changed", "staging_moved", "staged_changed",
                     "exchange", "durability", "swap_back", "stopped", "none", "UNKNOWN-CODE", "bad\n", "a:", ":b",
                     "", "é", String(repeating: "A", count: 128) + ":" + String(repeating: "B", count: 128)]
        for (prefix, values) in groups {
            codes += values.split(separator: " ").map { prefix + ":" + String($0) }
        }
        for document in ["state", "manifest", "answer"] {
            let reasons: [UpdateEnvelope.Failure] = [.tooLarge, .malformed, .unsupportedFormat, .wrongChannel, .unknownKey,
                                                      .malformedSignature, .malformedPayload, .payloadTooLarge, .badSignature]
            codes += reasons.map { UpdateCheckFailure.envelope(document, $0).code }
        }
        for read in ["state", "manifest", "eligibility"] {
            for why in ["unreachable", "timeout", "too_large", "redirect", "not_https", "status", "file", "503"] {
                codes.append(UpdateCheckFailure.network(read + "_" + why).code)
            }
        }
        for raw in codes {
            r.end(.failed(raw))
            let code = try XCTUnwrap(r.wire["outcome"] as? String)
            XCTAssertTrue(JSONValue.matches(code, pattern), raw)
            if JSONValue.matches(raw, pattern) { XCTAssertEqual(code, raw) }
        }
        XCTAssertEqual(AppStepRecord.failureCode("Download:Off-line"), "download:off_line")
    }

    func testGenerationChangeInvalidatesAuthorizingBody() throws {
        _ = try claim()
        var r = try XCTUnwrap(host.steps.file.read().value)
        r.state = .authorizing
        r.txn = txn
        var epochs: [Int] = []
        host.exchange = { body, _, _ in
            epochs.append(body["generation"] as? Int ?? -1)
            return .success(["ok": true])
        }
        XCTAssertEqual(host.report(s, limit: 1), .sent)
        XCTAssertEqual(host.report(s, limit: 1), .skipped)
        s.owner?.updates?.generation = 3
        host.authorizing(r, snapshot: s, limit: 1)
        XCTAssertEqual(epochs, [2])
        XCTAssertEqual(host.report(s, limit: 1), .sent)
        host.authorizing(r, snapshot: s, limit: 1)
        XCTAssertEqual(epochs, [2, 3, 3])
    }

    func testLostClaimReplyAndCancellationDoNotBlockNextIntentWhileAlive() throws {
        let lost = try claim()
        XCTAssertEqual(state(), "claimed")
        host = HostUpdates(paths: paths, configured: { true })
        host.steps.gone = { _ in false }
        s.owner?.updates = OwnerUpdates.parse(["schema": 1, "managed": true, "generation": 2, "active": NSNull()])
        XCTAssertNil(report())
        XCTAssertEqual(host.steps.file.read(), .absent)
        wanted.id = "new"
        observe("wanted")
        XCTAssertNotEqual(try claim().claim, lost.claim)
        wanted.id = "another"
        observe("wanted")
        XCTAssertEqual(state(), "wanted")
        XCTAssertEqual(try claim().step.id, "another")
    }

    func testChangedAdoptionArchivesTheClaimAndJournalBeforeNewClaim() throws {
        let grant = try claim()
        XCTAssertEqual(authorize(grant), .authorized)
        let completed = journal(.complete, grant: grant)
        XCTAssertTrue(UpdateTransactionFile.write(completed, paths))
        XCTAssertEqual(state(), "done")
        XCTAssertTrue(completed.awaitingReceipt(paths))
        s.adoption?.dataRoot += "/replacement"
        wanted.id = "replacement"
        observe("wanted")
        host = HostUpdates(paths: paths, configured: { true })
        let row = try XCTUnwrap(report())
        XCTAssertEqual(row["id"] as? String, wanted.id)
        XCTAssertEqual(row["state"] as? String, "wanted")
        XCTAssertTrue(row["txn"] is NSNull)
        let archived = try XCTUnwrap(AppSteps.archive(paths, key: txn).read().value)
        XCTAssertEqual(archived.record.grant, grant)
        XCTAssertEqual(archived.record.state, .done)
        XCTAssertEqual(archived.journal, completed)
        XCTAssertNil(archived.receipt)
        XCTAssertNil(AppSteps.receipt(paths).read().value)
        XCTAssertNotEqual(try claim().claim, grant.claim)
        XCTAssertEqual(AppSteps.archive(paths, key: txn).read().value, archived)
    }

    func testChangedAdoptionAllowsClaimButKeepsUnfinishedJournalForRecovery() throws {
        let grant = try claim()
        XCTAssertEqual(authorize(grant), .authorized)
        let prepared = journal(.prepared, grant: grant)
        XCTAssertTrue(UpdateTransactionFile.write(prepared, paths))
        s.adoption?.executable += "-replacement"
        host.steps.isolatePreviousAdoption(s)
        XCTAssertEqual(host.steps.file.read(), .absent)
        XCTAssertTrue(prepared.belongsToArchivedStep(paths))
        wanted.id = "replacement"
        observe("wanted")
        XCTAssertEqual(state(), "wanted")
        XCTAssertNotEqual(try claim().claim, grant.claim)
        XCTAssertEqual(UpdateTransactionFile.read(paths).value, prepared)
        XCTAssertTrue(prepared.awaitingReceipt(paths))
        XCTAssertEqual(AppSteps.archive(paths, key: txn).read().value?.journal, prepared)
    }

    func testReturnToOriginalRootVerifiesArchivedAuthorizationAfterAnotherSwap() throws {
        let grant = try claim()
        XCTAssertEqual(authorize(grant), .authorized)
        let completed = journal(.complete, grant: grant)
        XCTAssertTrue(UpdateTransactionFile.write(completed, paths))
        let original = s.adoption
        s.adoption?.dataRoot += "/different"
        observe("authorized")
        // Even identical intent and step identifiers at another root are unrelated.
        host.exchange = { body, _, _ in
            XCTAssertEqual(body["type"] as? String, "host_updates_report")
            XCTAssertEqual((body["steps"] as? [Object])?.count, 0)
            return .success(["ok": true])
        }
        XCTAssertEqual(host.report(s, limit: 1), .sent)
        XCTAssertFalse(completed.awaitingReceipt(paths))
        var other = completed
        other.txn = UUID().uuidString.lowercased()
        other.intent_id = nil
        other.step_gen = nil
        XCTAssertTrue(UpdateTransactionFile.write(other, paths))
        host = HostUpdates(paths: paths, configured: { true })
        s.adoption = original
        let archive = AppSteps.archive(paths, key: txn)
        var verified = false
        var checks = 0
        host.exchange = { body, socket, _ in
            XCTAssertEqual(socket, DataRoot(self.paths.support.path).socket)
            XCTAssertNotNil(UpdateLockHold.take(self.paths, limit: 0))
            if body["type"] as? String == "upgrade_authorize" {
                checks += 1
                XCTAssertEqual(body["txn"] as? String, self.txn)
                XCTAssertEqual(body["claim"] as? String, grant.claim)
                XCTAssertEqual(body["id"] as? String, grant.step.id)
                XCTAssertEqual(body["step_gen"] as? Int, grant.step.stepGen)
                XCTAssertEqual(body["offer_id"] as? String, grant.step.offerID)
                XCTAssertEqual(body["generation"] as? Int, 2)
                if !verified { return .success(["ok": false, "refused": "superseded"]) }
            } else {
                let rows = body["steps"] as? [Object]
                XCTAssertEqual(rows?.count, verified ? 1 : 0)
                if verified {
                    XCTAssertEqual(rows?.first?["txn"] as? String, self.txn)
                    XCTAssertEqual(rows?.first?["state"] as? String, "done")
                }
            }
            return .success(["ok": true])
        }
        observe("claimed")
        XCTAssertEqual(host.report(s, force: true, limit: 1), .sent)
        XCTAssertEqual(checks, 0)
        observe("authorized")
        XCTAssertEqual(host.report(s, force: true, limit: 1), .sent)
        XCTAssertEqual(checks, 1)
        verified = true
        XCTAssertEqual(host.report(s, force: true, limit: 1), .sent)
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(archive.read().value?.journal, completed)
        XCTAssertEqual(host.steps.file.read(), .absent)
        XCTAssertNil(host.steps.offeredReport)
        s.owner?.updates = OwnerUpdates.parse(["schema": 1, "managed": true, "generation": 2, "active": NSNull()])
        XCTAssertNil(report())
        XCTAssertEqual(archive.read(), .absent)
        XCTAssertEqual(UpdateTransactionFile.read(paths).value, other)
    }

    func testChangedExecutableSameRootReconcilesAndRetiresOnlyOnAcknowledgement() throws {
        let grant = try claim()
        XCTAssertEqual(authorize(grant), .authorized)
        let completed = journal(.complete, grant: grant)
        XCTAssertTrue(UpdateTransactionFile.write(completed, paths))
        s.adoption?.executable += "-new"
        observe("authorized")
        var requests = [Object]()
        host.exchange = { body, _, _ in requests.append(body); return .success(["ok": true]) }
        XCTAssertEqual(host.report(s, limit: 1), .sent)
        XCTAssertEqual(requests.compactMap { $0["type"] as? String }, ["upgrade_authorize", "host_updates_report"])
        XCTAssertEqual(requests.first?["txn"] as? String, txn)
        let row = try XCTUnwrap((requests.last?["steps"] as? [Object])?.first)
        XCTAssertEqual(row["state"] as? String, "done")
        XCTAssertEqual(row["txn"] as? String, txn)
        XCTAssertEqual(host.steps.file.read(), .absent)
        XCTAssertEqual(AppSteps.archive(paths, key: txn).read().value?.journal, completed)
        XCTAssertNil(AppSteps.receipt(paths).read().value)
        observe("done")
        XCTAssertNil(report())
        XCTAssertEqual(AppSteps.archive(paths, key: txn).read(), .absent)
        XCTAssertEqual(AppSteps.receipt(paths).read().value, txn)
        XCTAssertFalse(completed.awaitingReceipt(paths))
    }

    func testArchivedFailureWaitsForProofAndRetiresWhenForgotten() throws {
        let grant = try claim()
        XCTAssertEqual(authorize(grant), .authorized)
        XCTAssertTrue(grant.finish(.expired, paths: paths))
        s.adoption?.executable += "-new"
        observe("authorized")
        var refusal = "busy"
        host.exchange = { body, _, _ in
            if body["type"] as? String == "upgrade_authorize" {
                return .success(["ok": false, "refused": refusal])
            }
            XCTAssertEqual((body["steps"] as? [Object])?.count, 0)
            return .success(["ok": true])
        }
        XCTAssertEqual(host.report(s, force: true, limit: 1), .sent)
        let archive = AppSteps.archive(paths, key: txn)
        XCTAssertEqual(archive.read().value?.failure?.failure, .expired)
        refusal = "unknown"
        XCTAssertEqual(host.report(s, force: true, limit: 1), .sent)
        XCTAssertEqual(archive.read(), .absent)
    }

    func testLossRequiresPositiveEvidenceAndNewGeneration() throws {
        XCTAssertFalse(peer.gone(lookup: { _ in .cannotTell }, boot: "test"))
        XCTAssertTrue(peer.gone(lookup: { _ in .gone }, boot: "test"))
        XCTAssertTrue(peer.gone(lookup: { pid in
            .found(.init(pid: pid, startTime: 124, stopped: false, zombie: false, uid: 1, pgid: 42, ppid: 1))
        }, boot: "test"))
        let grant = try claim()
        XCTAssertEqual(authorize(grant), .authorized)
        host = HostUpdates(paths: paths, configured: { true })
        host.steps.gone = { _ in false }
        XCTAssertEqual(state(), "exchanging")
        host.steps.gone = { _ in true }
        XCTAssertEqual(state(), "released")
        XCTAssertNil(host.steps.claim(wanted, peer: peer, snapshot: s))
        wanted.stepGen += 1
        observe("wanted")
        XCTAssertEqual(state(), "wanted")
        XCTAssertNotEqual(try claim().claim, grant.claim)
    }

    func testUnreadableClaimSaysNothing() throws {
        _ = try claim()
        let file = paths.support.appendingPathComponent(host.steps.file.name)
        XCTAssertEqual(chmod(file.path, 0o644), 0)
        host.steps.gone = { _ in true }
        XCTAssertNil(report())
        XCTAssertNil(host.steps.claim(wanted, peer: peer, snapshot: s))
    }

    private func journal(_ phase: UpdateTransaction.Phase, grant: AppStepClaim) -> UpdateTransaction {
        let build = UpdateTransaction.Build(appCDHash: grant.pair.app, starterCDHash: grant.pair.starter, version: "2.0.0", sequence: 23)
        return UpdateTransaction(txn: txn, intent_id: wanted.id, step_gen: wanted.stepGen, previous: build,
                                 new: build, installed: paths.support.path, other: paths.support.path, phase: phase, started: Date())
    }

    func testUnrelatedCompletionDoesNotPreventRelease() throws {
        let grant = try claim()
        XCTAssertEqual(authorize(grant), .authorized)
        var old = journal(.complete, grant: grant)
        old.txn = "previous"
        old.intent_id = nil
        old.step_gen = nil
        XCTAssertTrue(UpdateTransactionFile.write(old, paths))
        host.steps.gone = { _ in true }
        XCTAssertEqual(state(), "released")
    }

    func testJournalWinsOverLossAndOnlyMatchingPairCompletes() throws {
        let grant = try claim()
        XCTAssertEqual(authorize(grant), .authorized)
        host.steps.gone = { _ in true }
        var t = journal(.prepared, grant: grant)
        XCTAssertTrue(UpdateTransactionFile.write(t, paths))
        XCTAssertEqual(state(), "exchanging")
        t.phase = .complete
        t.new.starterCDHash = "different"
        XCTAssertTrue(UpdateTransactionFile.write(t, paths))
        XCTAssertEqual(state(), "damaged")
    }

    func testTerminalReportDoesNotReleaseReceiptUntilLaterStatus() throws {
        let grant = try claim()
        XCTAssertEqual(authorize(grant), .authorized)
        let t = journal(.complete, grant: grant)
        XCTAssertTrue(UpdateTransactionFile.write(t, paths))
        host = HostUpdates(paths: paths, configured: { true })
        let row = try XCTUnwrap(report())
        XCTAssertEqual(row["state"] as? String, "done")
        XCTAssertEqual(row["txn"] as? String, txn)
        XCTAssertTrue(t.awaitingReceipt(paths))
        s.owner?.updates = OwnerUpdates.parse(["schema": 1, "generation": 2, "active": 42])
        XCTAssertEqual(state(), "done")
        XCTAssertTrue(t.awaitingReceipt(paths))
        s.owner?.updates = OwnerUpdates.parse(["schema": 1, "generation": 2, "active": NSNull()])
        XCTAssertNil(report())
        XCTAssertFalse(t.awaitingReceipt(paths))
        XCTAssertEqual(host.steps.file.read(), .absent)
    }

    func testMatchingTerminalStepAcknowledgesRollback() throws {
        let grant = try claim()
        XCTAssertEqual(authorize(grant), .authorized)
        let t = journal(.rolledBack, grant: grant)
        XCTAssertTrue(UpdateTransactionFile.write(t, paths))
        XCTAssertEqual(state(), "rolled_back")
        let app: Object = ["kind": "app", "state": "failed", "step_gen": wanted.stepGen]
        let active: Object = ["id": wanted.id, "steps": [app]]
        s.owner?.updates = OwnerUpdates.parse(["schema": 1, "generation": 2, "active": active])
        XCTAssertNil(report())
        XCTAssertFalse(t.awaitingReceipt(paths))
    }

    func testPreparedCarriesReservationAndOrdinarySwapOmitsBinding() throws {
        let root = paths.support
        let installed = root.appendingPathComponent("Test.app")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: false)
        let manifest = offeredBuild(in: root).manifest
        let staging = try UpdateStaging.make(paths, beside: installed).get()
        defer { staging.release() }
        let copy = StagedUpdate(staging: staging, app: staging.folder.appendingPathComponent("Test.app"), manifest: manifest)
        let policy = UpdatePolicy(product: "test", manifestChannel: "test", releaseKeys: [], authority: root, manifestURL: root,
                                  artifactPrefixTemplate: "", stateFloor: 0, buildSequence: 1, buildVersion: "1.0.0",
                                  teamID: "test", bundleID: "test", starterID: "starter")
        let swapper = UpdateSwapper(paths: paths, policy: policy, proofs: .init(starter: { _ in false }, window: { _, _, _, _ in false }))
        swapper.identity = { _ in .pair(.init(app: manifest.appCDHash, starter: manifest.starterCDHash)) }
        swapper.stopAt = { $0 == "prepared" }
        let lock = try XCTUnwrap(UpdateLockHold.take(paths, limit: 1))
        defer { lock.release() }
        func ordinary() -> UpdateSwapper.Result {
            swapper.swap(copy, installed: installed, runningVersion: "1.0.0", runningSequence: 1, holding: lock)
        }
        XCTAssertEqual(ordinary(), .failed("stopped"))
        var old = try XCTUnwrap(UpdateTransactionFile.read(paths).value)
        XCTAssertNil(old.intent_id)
        XCTAssertNil(old.step_gen)
        XCTAssertNotEqual(old.txn, txn)
        old.phase = .complete
        XCTAssertTrue(UpdateTransactionFile.write(old, paths))
        XCTAssertEqual(swapper.swap(copy, installed: installed, holding: lock, step: wanted, txn: txn,
                                    beforeDeadline: { true }), .failed("stopped"))
        var t = try XCTUnwrap(UpdateTransactionFile.read(paths).value)
        XCTAssertEqual(t.txn, txn)
        XCTAssertEqual(t.intent_id, wanted.id)
        XCTAssertEqual(t.step_gen, wanted.stepGen)
        XCTAssertEqual(t.phase, .prepared)
        t.phase = .complete
        XCTAssertTrue(UpdateTransactionFile.write(t, paths))
        XCTAssertEqual(ordinary(), .failed("unfinished"))
        XCTAssertTrue(AppSteps.receipt(paths).store(txn))
        XCTAssertEqual(ordinary(), .failed("stopped"))
        var earlier = try XCTUnwrap(UpdateTransactionFile.read(paths).value)
        earlier.phase = .complete
        XCTAssertTrue(UpdateTransactionFile.write(earlier, paths))
        swapper.stopAt = nil
        let late = UUID().uuidString.lowercased()
        XCTAssertEqual(swapper.swap(copy, installed: installed, holding: lock, step: wanted, txn: late,
                                    beforeDeadline: { false }), .failed("expired"))
        XCTAssertEqual(UpdateTransactionFile.read(paths).value?.expiredBeforeExchange, true)
        XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, .rolledBack)
    }

    func testDeadlineExpiresWithBothDirectoriesOpenBeforeRename() throws {
        let grant = try claim()
        XCTAssertEqual(authorize(grant), .authorized)
        observe("authorized")
        let root = paths.support
        let installed = root.appendingPathComponent("Test.app")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: false)
        let staging = try UpdateStaging.make(paths, beside: installed).get()
        defer { staging.release() }
        let app = staging.folder.appendingPathComponent("unpacked/Test.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let marker = app.appendingPathComponent("new")
        try Data([1]).write(to: marker)
        let copy = StagedUpdate(staging: staging, app: app, manifest: offeredBuild(in: root).manifest)
        let policy = UpdatePolicy(product: "test", manifestChannel: "test", releaseKeys: [], authority: root, manifestURL: root,
                                  artifactPrefixTemplate: "", stateFloor: 0, buildSequence: 1, buildVersion: "1.0.0",
                                  teamID: "test", bundleID: "test", starterID: "starter")
        let swapper = UpdateSwapper(paths: paths, policy: policy, proofs: .init(starter: { _ in XCTFail("proof"); return false },
                                                                              window: { _, _, _, _ in false }))
        swapper.identity = { _ in .pair(grant.pair) }
        let lock = try XCTUnwrap(UpdateLockHold.take(paths, limit: 1))
        var expired = false
        staging.afterExchangeOpen = { unpacked, parent in
            var info = stat()
            XCTAssertEqual(fstatat(unpacked, "Test.app", &info, AT_SYMLINK_NOFOLLOW), 0)
            XCTAssertEqual(fstatat(parent, "Test.app", &info, AT_SYMLINK_NOFOLLOW), 0)
            expired = true
        }
        let result = swapper.swap(copy, installed: installed, holding: lock, step: wanted, txn: txn) {
            !expired
        }
        lock.release()
        XCTAssertTrue(expired)
        XCTAssertEqual(result, .failed("expired"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.appendingPathComponent("new").path))
        let t = try XCTUnwrap(UpdateTransactionFile.read(paths).value)
        XCTAssertEqual(t.expiredBeforeExchange, true)
        XCTAssertEqual(t.phase, .rolledBack)
        XCTAssertEqual(t.txn, txn)
        XCTAssertEqual(t.intent_id, wanted.id)
        XCTAssertTrue(t.awaitingReceipt(paths))
        XCTAssertEqual(state(), "expired")
        XCTAssertTrue(t.awaitingReceipt(paths))
        wanted.stepGen += 1
        observe("wanted")
        XCTAssertEqual(state(), "wanted")
        XCTAssertFalse(t.awaitingReceipt(paths))
        XCTAssertNotEqual(try claim().claim, grant.claim)
    }

    func testUpdateQuitOnlyForCapableOwnerAndExplicitFallback() {
        var conditions: [String] = []
        let body: Object = ["type": "quit", "attempt": "id", "condition": "idle", "intent": "handover"]
        func ask(_ object: Object) -> Result<Object, AppSocket.Failure> {
            conditions.append(object["condition"] as? String ?? "")
            return .failure(.unsupportedCondition)
        }
        _ = Driver.updateQuit(body, capable: false, ask: ask)
        XCTAssertEqual(conditions, ["idle"])
        conditions = []
        _ = Driver.updateQuit(body, capable: true, ask: ask)
        XCTAssertEqual(conditions, ["update_ready", "idle"])
        conditions = []
        _ = Driver.updateQuit(body, capable: true) {
            conditions.append($0["condition"] as? String ?? "")
            return .failure(.timeout)
        }
        XCTAssertEqual(conditions, ["update_ready"])
        for reason in ["busy:task", "closing", "unknown_condition"] {
            conditions = []
            _ = Driver.updateQuit(body, capable: true) {
                conditions.append($0["condition"] as? String ?? "")
                return .success(["attempt": "id", "decision": "refused", "reason": reason])
            }
            XCTAssertEqual(conditions, ["update_ready"])
        }
    }
}

final class UnifiedAppStepWireTests: LabCase {
    private func startStep() throws -> OwnerUpdates.Wanted {
        lab.config.updaterConfigured = true
        lab.newStarter()
        let n = UpdateNotice(UpdateCheckReport(outcome: .offer(offeredBuild(in: lab.root)), clockBehind: false), serial: 1)
        let offer = try XCTUnwrap(n.offerID)
        guard case .published = UpdateNoticeStore.publish(n, lab.driver.updates.records) else { throw CocoaError(.fileWriteUnknown) }
        let wanted: Object = ["id": "phone", "step_gen": 3, "offer_id": offer]
        lab.temper(["telegram_bot": "@bree_bot", "managed": true, "unified_updates": true,
                    "app_step_wanted": wanted, "updates": ["generation": 9]])
        lab.adopt()
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        let s = lab.until("running") { $0.view == "running" && $0.pending == nil }
        XCTAssertEqual(s.updates?.active?.steps.first?.state, .wanted)
        return try XCTUnwrap(s.updates?.appStepWanted)
    }

    private func askAsApp(_ request: HostRequest) throws -> HostReply {
        let peer = AppClaimant(process: try XCTUnwrap(Proc.identity(of: getpid())), version: 1)
        return lab.driver.queue.sync { lab.driver.handle(request, claimant: peer) }
    }

    private func fake() throws -> Object {
        let data = try Data(contentsOf: lab.data.url.appendingPathComponent("fake.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
    }

    private func latestReport() throws -> Object {
        let calls = try XCTUnwrap(try fake()["update_requests"] as? [Object])
        return try XCTUnwrap(calls.last { $0["type"] as? String == "host_updates_report" })
    }

    func testEveryReportCarriesTheStoredAdoptionID() throws {
        let step = try startStep()
        let id = try XCTUnwrap(lab.adoption?.adoptionID)
        let grant = try XCTUnwrap(try askAsApp(.claimAppStep(step)).appClaim)
        let txn = UUID().uuidString.lowercased()
        XCTAssertEqual(try askAsApp(.authorizeAppStep(step, claim: grant.claim, txn: txn)).authorization, .authorized)
        lab.driver.updates.configured = { false }
        lab.tick()
        let leave = AppLeaveRecord(phase: .stopping, started: Date(), phaseAt: Date(),
                                   executable: lab.executable, dataRoot: lab.data.url.path)
        XCTAssertTrue(JSONFile.write(leave, to: lab.config.paths.leave))
        lab.tick()
        let calls = try XCTUnwrap(try fake()["update_requests"] as? [Object])
        let reports = calls.filter { $0["type"] as? String == "host_updates_report" }
        XCTAssertEqual(Set(reports.compactMap { $0["updater"] as? String }), ["ok", "unavailable", "leaving"])
        let states = reports.flatMap { $0["steps"] as? [Object] ?? [] }.compactMap { $0["state"] as? String }
        XCTAssertTrue(states.contains("claimed"))
        XCTAssertTrue(states.contains("authorizing"))
        for report in reports { XCTAssertEqual(report["adoption_id"] as? String, id) }
        XCTAssertEqual((try fake()["received_step"] as? Object)?["adoption_id"] as? String, id)
    }

    func testStepCreatedAfterManagementIsReleasedOnlyOnceOnAdoptionChange() throws {
        let step = try startStep()
        try lab.driver.queue.sync {
            let wanted: Object = ["id": "later", "offer_id": step.offerID, "step_gen": 1]
            lab.temper(["app_step_wanted": wanted, "received_step": nil])
            var body = try latestReport()
            let next = UpdateNotice.freshID()
            body["adoption_id"] = next
            body["steps"] = [Object]()
            for _ in 0..<2 {
                let reply = try AppSocket.request(body, on: lab.data.socket, expecting: "host_updates_report_result",
                                                  ref: UpdateNotice.freshID(), limit: 2).get()
                XCTAssertEqual(reply["ok"] as? Bool, true)
                let saved = try XCTUnwrap(try fake()["received_step"] as? Object)
                XCTAssertEqual(saved["adoption_id"] as? String, next)
                XCTAssertEqual(saved["state"] as? String, "wanted")
                XCTAssertEqual(saved["step_gen"] as? Int, 2)
                XCTAssertNil(saved["claim"])
            }
        }
    }

    func testInvalidAdoptionIDRefusesTheWholeReportAndPreservesManagement() throws {
        let step = try startStep()
        _ = try XCTUnwrap(try askAsApp(.claimAppStep(step)).appClaim)
        try lab.driver.queue.sync {
            let before = try fake()
            let saved = try XCTUnwrap(before["received_step"] as? NSDictionary)
            var body = try latestReport()
            body["updater"] = "leaving"
            func refused(_ reason: String) throws {
                let reply = try AppSocket.request(body, on: lab.data.socket, expecting: "host_updates_report_result",
                                                  ref: UpdateNotice.freshID(), limit: 2).get()
                XCTAssertEqual(reply["ok"] as? Bool, false)
                XCTAssertEqual(reply["refused"] as? String, reason)
                let after = try fake()
                XCTAssertEqual(after["received_step"] as? NSDictionary, saved)
                XCTAssertEqual(after["reported_adoption_id"] as? String, before["reported_adoption_id"] as? String)
                XCTAssertEqual(after["reported_managed"] as? Bool, true)
            }
            let id = try XCTUnwrap(lab.adoption?.adoptionID)
            for value in [nil, NSNull(), true, 7, String(id.dropLast()), id + "a", id + "\n",
                          String(repeating: "A", count: 32), String(repeating: "g", count: 32)] as [Any?] {
                body["adoption_id"] = value
                try refused("request_unreadable")
            }
            for epoch in [nil, false, 8] as [Any?] {
                body["generation"] = epoch
                try refused("stale_generation")
            }
        }
    }

    private func checkReceipt(_ state: String, _ outcome: String, txn: String? = nil) throws {
        let row = try XCTUnwrap((try latestReport()["steps"] as? [Object])?.first)
        XCTAssertEqual(row["state"] as? String, state)
        XCTAssertEqual(row["outcome"] as? String, outcome)
        if let txn { XCTAssertEqual(row["txn"] as? String, txn) }
        else { XCTAssertTrue(row["txn"] is NSNull) }
        let received = try XCTUnwrap(try fake()["received_step"] as? Object)
        XCTAssertEqual(received["outcome"] as? String, outcome)
        XCTAssertNotNil(lab.driver.updates.steps.file.read().value, "ok does not acknowledge a receipt")
        let later = lab.tick()
        XCTAssertNil(later.updates?.active)
        XCTAssertEqual(lab.driver.updates.steps.file.read(), .absent)
    }

    func testReceiverVerifiesArchivedTransactionBeforeConsumingFailureOnReturn() throws {
        let step = try startStep()
        let grant = try XCTUnwrap(try askAsApp(.claimAppStep(step)).appClaim)
        let txn = UUID().uuidString.lowercased()
        XCTAssertEqual(try askAsApp(.authorizeAppStep(step, claim: grant.claim, txn: txn)).authorization, .authorized)
        XCTAssertTrue(grant.finish(.failed("installed_unknown"), paths: lab.config.paths))
        let steps = lab.driver.updates.steps
        var other = lab.driver.snapshot()
        other.adoption?.dataRoot += "/different"
        lab.driver.queue.sync { steps.isolatePreviousAdoption(other) }
        let archive = AppSteps.archive(lab.config.paths, key: txn)
        XCTAssertEqual(archive.read().value?.record.grant, grant)
        XCTAssertEqual(steps.file.read(), .absent)
        lab.tick()
        let requests = try XCTUnwrap(try fake()["update_requests"] as? [Object])
        let last = requests.suffix(2)
        XCTAssertEqual(last.compactMap { $0["type"] as? String }, ["upgrade_authorize", "host_updates_report"])
        XCTAssertEqual(last.first?["txn"] as? String, txn)
        XCTAssertEqual(last.first?["claim"] as? String, grant.claim)
        let row = try XCTUnwrap((last.last?["steps"] as? [Object])?.first)
        XCTAssertEqual(row["txn"] as? String, txn)
        XCTAssertEqual(row["outcome"] as? String, "installed_unknown")
        XCTAssertEqual(archive.read().value?.failure?.failure, .failed("installed_unknown"))
        XCTAssertNil(lab.tick().updates?.active)
        XCTAssertEqual(archive.read(), .absent)
        XCTAssertEqual(steps.file.read(), .absent)
    }

    func testReceiverConsumesLaunchRefusal() throws {
        _ = try startStep()
        let steps = lab.driver.updates.steps
        steps.wake = { $0(false) }
        steps.dispatch(lab.driver.snapshot(), connected: false, now: 1)
        lab.tick()
        try checkReceipt("not_opened", "not_opened")
    }

    func testLostClaimThenCancelThroughReceiverWithProcessStillAlive() throws {
        let step = try startStep()
        _ = try askAsApp(.claimAppStep(step)) // Discard the grant, as on a lost reply.
        let steps = lab.driver.updates.steps
        let lost = try XCTUnwrap(steps.file.read().value)
        XCTAssertEqual(lost.peer?.gone(), false)
        XCTAssertEqual(lab.tick().updates?.active?.steps.first?.state, .claimed)
        XCTAssertEqual(lab.ask(.cancelUpdate(id: step.id)).code, "ok")
        XCTAssertNil(lab.tick().updates?.active)
        XCTAssertEqual(steps.file.read(), .absent)
        let next: Object = ["id": "next", "step_gen": 1, "offer_id": step.offerID]
        lab.temper(["app_step_wanted": next])
        let wanted = try XCTUnwrap(lab.tick().updates?.appStepWanted)
        let grant = try XCTUnwrap(try askAsApp(.claimAppStep(wanted)).appClaim)
        XCTAssertNotEqual(grant.claim, lost.grant?.claim)
        XCTAssertEqual(lost.peer?.gone(), false)
    }

    func testReceiverKeepsClaimAcrossPendingTicketAndSameOfferPublication() throws {
        let step = try startStep()
        let grant = try XCTUnwrap(try askAsApp(.claimAppStep(step)).appClaim)
        let records = lab.driver.updates.records
        let serial = try XCTUnwrap(UpdateNoticeStore.ticket(records))
        XCTAssertNil(UpdateNoticeStore.view(records)?.current)
        // Force a real heartbeat during the wait, even when the offer is unchanged.
        lab.driver.updates.clock = { Driver.monotonicSeconds() + 7200 }
        let before = try latestReport()["ref"] as? String
        XCTAssertEqual(lab.tick().updates?.active?.steps.first?.state, .claimed)
        let pending = try latestReport()
        XCTAssertNotEqual(pending["ref"] as? String, before)
        let app = try XCTUnwrap(pending["app"] as? Object)
        XCTAssertEqual((app["offer"] as? Object)?["offer_id"] as? String, step.offerID)
        let report = UpdateCheckReport(outcome: .offer(offeredBuild(in: lab.root)), clockBehind: false)
        guard case .published(let view) = UpdateNoticeStore.publish(UpdateNotice(report, serial: serial), records)
        else { return XCTFail("recheck") }
        XCTAssertEqual(view.current?.offerID, step.offerID)
        XCTAssertEqual(lab.tick().updates?.active?.steps.first?.state, .claimed)
        XCTAssertEqual(lab.driver.updates.steps.file.read().value?.grant, grant)
    }

    func testReceiverConsumesStageFailureAndIgnoresInvalidRows() throws {
        let step = try startStep()
        let grant = try XCTUnwrap(try askAsApp(.claimAppStep(step)).appClaim)
        var body = try latestReport()
        let invalid: [Object] = [
            ["state": "not_opened", "outcome": "failed", "txn": NSNull()],
            ["state": "failed", "outcome": "BAD-CODE", "txn": NSNull()],
            ["state": "failed", "outcome": "download:offline", "txn": "unreserved"],
            ["state": "failed", "outcome": "failed", "txn": NSNull(), "claim": "other"],
            ["state": "expired", "outcome": "expired", "txn": NSNull()]
        ]
        for (index, input) in invalid.enumerated() {
            var row = input
            row["id"] = step.id
            row["step_gen"] = step.stepGen
            body["steps"] = [row]
            let reply = try AppSocket.request(body, on: lab.data.socket, expecting: "host_updates_report_result",
                                              ref: UpdateNotice.freshID(), limit: 2).get()
            if index < 2 {
                XCTAssertEqual(reply["ok"] as? Bool, false)
                XCTAssertEqual(reply["refused"] as? String, "invalid_report")
            } else {
                XCTAssertEqual(reply["ok"] as? Bool, true)
                XCTAssertNil(reply["refused"])
            }
            XCTAssertEqual(lab.tick().updates?.active?.steps.first?.state, .claimed)
            XCTAssertEqual(lab.driver.updates.steps.file.read().value?.grant, grant)
        }
        XCTAssertTrue(grant.finish(.failed("download:offline"), paths: lab.config.paths))
        lab.tick()
        try checkReceipt("failed", "download:offline")
    }

    func testReceiverConsumesCheckFailureWithNoReservation() throws {
        let step = try startStep()
        let grant = try XCTUnwrap(try askAsApp(.claimAppStep(step)).appClaim)
        let records = lab.driver.updates.records
        let serial = try XCTUnwrap(UpdateNoticeStore.ticket(records))
        let check = UpdateCheckReport(outcome: .couldNotCheck(.network("manifest_timeout")), clockBehind: false)
        guard case .published = UpdateNoticeStore.publish(UpdateNotice(check, serial: serial), records) else { return XCTFail("check") }
        XCTAssertTrue(grant.finish(.failed("network:manifest_timeout"), paths: lab.config.paths))
        lab.tick()
        try checkReceipt("failed", "network:manifest_timeout")
    }

    func testReceiverReleasesLostClaimAndConsumesSupersessionUnderNewGeneration() throws {
        let step = try startStep()
        let old = try XCTUnwrap(try askAsApp(.claimAppStep(step)).appClaim)
        lab.driver.updates.steps.gone = { _ in true }
        lab.tick()
        let row = try XCTUnwrap((try latestReport()["steps"] as? [Object])?.first)
        XCTAssertEqual(row["state"] as? String, "released")
        XCTAssertEqual(row["outcome"] as? String, "released")
        XCTAssertTrue(row["txn"] is NSNull)
        XCTAssertEqual(lab.driver.updates.steps.file.read().value?.grant, old)
        lab.driver.updates.steps.gone = { _ in false }
        let next = try XCTUnwrap(lab.tick().updates?.appStepWanted)
        XCTAssertEqual(next.stepGen, step.stepGen + 1)
        let grant = try XCTUnwrap(try askAsApp(.claimAppStep(next)).appClaim)
        XCTAssertNotEqual(grant.claim, old.claim)
        XCTAssertTrue(grant.finish(.superseded, paths: lab.config.paths))
        lab.tick()
        try checkReceipt("superseded", "superseded")
    }

    func testReceiverExpiresOnlyMatchingAuthorizationThenAcceptsNewClaimAndFailureBeforePrepared() throws {
        let step = try startStep()
        let grant = try XCTUnwrap(try askAsApp(.claimAppStep(step)).appClaim)
        let txn = UUID().uuidString.lowercased()
        XCTAssertEqual(try askAsApp(.authorizeAppStep(step, claim: grant.claim, txn: txn)).authorization, .authorized)
        var body = try latestReport()
        let wrong: Object = ["id": step.id, "step_gen": step.stepGen, "state": "expired", "outcome": "expired",
                             "txn": UUID().uuidString.lowercased()]
        body["steps"] = [wrong]
        let reply = try AppSocket.request(body, on: lab.data.socket, expecting: "host_updates_report_result",
                                          ref: UpdateNotice.freshID(), limit: 2).get()
        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertEqual(lab.tick().updates?.active?.steps.first?.state, .authorized)
        XCTAssertTrue(grant.finish(.expired, paths: lab.config.paths))
        lab.tick()
        let row = try XCTUnwrap((try latestReport()["steps"] as? [Object])?.first)
        XCTAssertEqual(row["state"] as? String, "expired")
        XCTAssertEqual(row["outcome"] as? String, "expired")
        XCTAssertEqual(row["txn"] as? String, txn)
        XCTAssertEqual(lab.driver.updates.steps.file.read().value?.state, .expired)
        let later = lab.tick()
        let next = try XCTUnwrap(later.updates?.appStepWanted)
        XCTAssertEqual(next.stepGen, step.stepGen + 1)
        XCTAssertEqual(later.updates?.active?.steps.first?.state, .wanted)
        XCTAssertNil(try askAsApp(.claimAppStep(step)).appClaim)
        let again = try XCTUnwrap(try askAsApp(.claimAppStep(next)).appClaim)
        XCTAssertNotEqual(again.claim, grant.claim)
        let newTxn = UUID().uuidString.lowercased()
        XCTAssertEqual(try askAsApp(.authorizeAppStep(next, claim: again.claim, txn: newTxn)).authorization, .authorized)
        XCTAssertTrue(again.finish(.failed("installed_unknown"), paths: lab.config.paths))
        XCTAssertEqual(UpdateTransactionFile.read(lab.config.paths), .absent)
        lab.tick()
        try checkReceipt("failed", "installed_unknown", txn: newTxn)
    }

    func testRealUnknownConditionEnvelopeRetriesOrdinaryQuitOnce() throws {
        _ = try startStep()
        lab.temper(["unknown_condition": true, "task_active": true])
        let instance = try XCTUnwrap(lab.driver.snapshot().owner?.instanceID)
        let body: Object = ["type": "quit", "attempt": "id", "seq": 7, "instance_id": instance,
                            "condition": "idle", "intent": "handover"]
        let answer = Driver.updateQuit(body, capable: true) { request in
            AppSocket.request(request, on: self.lab.data.socket, expecting: "quit_result", ref: UpdateNotice.freshID(), limit: 2)
        }
        XCTAssertEqual(QuitWire.decision(try answer.get()), .busy)
        let calls = try XCTUnwrap(try fake()["update_requests"] as? [Object])
        let quits = calls.filter { $0["type"] as? String == "quit" }
        XCTAssertEqual(quits.compactMap { $0["condition"] as? String }, ["update_ready", "idle"])
        XCTAssertEqual(quits.compactMap { $0["attempt"] as? String }, ["id", "id"])
        lab.temper(["unknown_condition": nil])
        var malformed = body
        malformed["seq"] = nil
        var count = 0
        let unrelated = Driver.updateQuit(malformed, capable: true) { request in
            count += 1
            return AppSocket.request(request, on: self.lab.data.socket, expecting: "quit_result", ref: UpdateNotice.freshID(), limit: 2)
        }
        guard case .failure(.refused) = unrelated else { return XCTFail("unrelated quit error") }
        XCTAssertEqual(count, 1)
    }

    func testConnectionClaimAndFakeAuthorizationReplay() throws {
        lab.config.updaterConfigured = true
        lab.newStarter()
        let paths = lab.config.paths
        let n = UpdateNotice(UpdateCheckReport(outcome: .offer(offeredBuild(in: lab.root)), clockBehind: false), serial: 1)
        let offerID = try XCTUnwrap(n.offerID)
        guard case .published = UpdateNoticeStore.publish(n, lab.driver.updates.records) else { return XCTFail("publish") }
        let wanted: Object = ["id": "test", "step_gen": 3, "offer_id": offerID]
        lab.temper(["telegram_bot": "@bree_bot", "app_step_wanted": wanted, "managed": true, "unified_updates": true])
        lab.adopt()
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        let s = lab.until("running") { $0.view == "running" && $0.pending == nil }
        let step = try XCTUnwrap(s.updates?.appStepWanted)
        XCTAssertEqual(s.updates?.active?.steps.first?.state, .wanted)
        XCTAssertEqual(step.offerID, offerID)
        XCTAssertNil(lab.ask(.claimAppStep(step)).appClaim, "a caller without a connection has no identity")

        let service = HostService(driver: lab.driver, peerRequirement: nil)
        let listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        let c = NSXPCConnection(listenerEndpoint: listener.endpoint)
        c.remoteObjectInterface = NSXPCInterface(with: HostXPC.self)
        c.resume()
        defer { c.invalidate(); listener.invalidate(); withExtendedLifetime(service) {} }
        func ask(_ request: HostRequest) -> HostReply? {
            let done = DispatchSemaphore(value: 0)
            let box = ReplyBox()
            let proxy = c.remoteObjectProxyWithErrorHandler { _ in done.signal() } as? HostXPC
            proxy?.request(HostXPCCodec.encode(request)) { data in
                box.set(HostXPCCodec.decodeReply(data))
                done.signal()
            }
            _ = done.wait(timeout: .now() + 10)
            return box.value
        }
        let claim = try XCTUnwrap(ask(.claimAppStep(step))?.appClaim)
        let claimed = lab.tick()
        XCTAssertEqual(claimed.updates?.active?.steps.first?.state, .claimed)
        XCTAssertNil(claimed.updates?.appStepWanted)
        let stored = try XCTUnwrap(AppSteps(paths: paths).file.read().value)
        XCTAssertEqual(stored.peer?.process.pid, getpid())
        XCTAssertEqual(stored.peer?.version, Proc.image(of: getpid())?.version)
        let txn = UUID().uuidString.lowercased()
        let request = HostRequest.authorizeAppStep(step, claim: claim.claim, txn: txn)
        lab.temper(["upgrade_authorize_unknown": true])
        let hold = try XCTUnwrap(UpdateLockHold.take(paths, limit: 1))
        defer { hold.release() }
        XCTAssertEqual(ask(request)?.authorization, .wait)
        lab.temper(["upgrade_authorize_unknown": nil, "upgrade_authorize_drop_reply": true])
        XCTAssertEqual(ask(request)?.authorization, .wait)
        let authorized = try XCTUnwrap(lab.driver.queue.sync { lab.driver.hostStatus(lab.data)?.updates })
        XCTAssertEqual(authorized.active?.steps.first?.state, .authorized)
        XCTAssertNil(authorized.appStepWanted)
        XCTAssertEqual(step.current(in: authorized), true)
        lab.temper(["upgrade_authorize_drop_reply": nil, "upgrade_authorize_refused": "revoked"])
        XCTAssertEqual(ask(request)?.authorization, .authorized)
        let url = lab.data.url.appendingPathComponent("fake.json")
        let file = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Object)
        let calls = try XCTUnwrap(file["update_requests"] as? [Object])
        for call in calls where ["host_updates_report", "upgrade_authorize"].contains(call["type"] as? String ?? "") {
            XCTAssertEqual(call["generation"] as? Int, s.updates?.generation)
        }
        let rows = calls.flatMap { $0["steps"] as? [Object] ?? [] }
        XCTAssertTrue(rows.contains { $0["state"] as? String == "claimed" && $0["id"] as? String == "test" })
        XCTAssertTrue(rows.contains { $0["state"] as? String == "authorizing" && $0["txn"] as? String == txn })
        let auth = calls.filter { $0["type"] as? String == "upgrade_authorize" }
        XCTAssertEqual(auth.count, 3)
        XCTAssertEqual(auth.compactMap { $0["txn"] as? String }, [txn, txn, txn])
        var body = try XCTUnwrap(auth.last)
        body["txn"] = UUID().uuidString.lowercased()
        func direct() -> AppAuthorization {
            AppAuthorization.parse(UpdateWire.send(body, lab.data.socket, 1) { AppSocket.peer($0)?.pid == s.owner?.pid })
        }
        for invalid in [nil, NSNull(), true, "0", 1, -1] as [Any?] {
            body["generation"] = invalid
            XCTAssertEqual(direct(), .refused("stale_generation"))
        }
        body["generation"] = s.updates?.generation
        XCTAssertEqual(direct(), .refused("superseded"))
        body["claim"] = String(repeating: "b", count: 32)
        XCTAssertEqual(direct(), .refused("revoked"))
        lab.temper(["upgrade_authorize_refused": nil])
        XCTAssertEqual(direct(), .refused("revoked"))
    }

    func testSuccessorRequiresRecordedReparentedChildAndRunningIntent() throws {
        lab.temper(["telegram_bot": "@bree_bot", "unified_updates": true, "managed": true])
        lab.adopt()
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        var observed = lab.until("running") { $0.view == "running" && $0.pending == nil }
        observed.ownerParentedHere = false
        observed.owner?.updates?.managed = false
        lab.newStarter()
        let driver = lab.driver
        driver.queue.sync {
            var seen = driver.observe()
            let original = seen.obs.intent
            func orphan(_ pid: Int32) -> Proc.Lookup {
                guard case .found(var info) = Proc.info(pid) else { return .cannotTell }
                info.ppid = 1
                return .found(info)
            }
            driver.recoverParentage(seen, snapshot: observed, lookup: { _ in .cannotTell })
            XCTAssertEqual(self.lab.pending, .absent)
            seen.obs.intent = .absent
            driver.recoverParentage(seen, snapshot: observed, lookup: orphan)
            XCTAssertEqual(self.lab.pending, .absent)
            seen.obs.intent = original
            driver.recoverParentage(seen, snapshot: observed, lookup: orphan)
            XCTAssertEqual(self.lab.pending.value?.kind, .restart)
            XCTAssertEqual(self.lab.pending.value?.updateHandover, true)
            XCTAssertEqual(self.lab.intent, original)
        }
    }

    func testSwitchSendsUpdateReadyAndBusyPreservesRunningChoice() throws {
        lab.temper(["telegram_bot": "@bree_bot", "unified_updates": true, "managed": true, "update_busy": true])
        lab.adopt()
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        lab.until("running") { $0.view == "running" && $0.pending == nil }
        let build = UpdateTransaction.Build(appCDHash: "test", starterCDHash: "test", version: "2.0.0", sequence: 23)
        let t = UpdateTransaction(txn: UUID().uuidString.lowercased(), intent_id: "intent", step_gen: 4, previous: build,
                                  new: build, installed: lab.root.path, other: lab.root.path, phase: .verified, started: Date())
        XCTAssertTrue(UpdateTransactionFile.write(t, lab.config.paths))
        XCTAssertEqual(lab.ask(.beginSwitch).code, "recorded")
        lab.until("update handover") { _ in self.lab.pending.value?.attempt?.decision == .busy }
        let file = lab.data.url.appendingPathComponent("fake.json")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Object)
        let calls = try XCTUnwrap(json["update_requests"] as? [Object])
        let quit = try XCTUnwrap(calls.first { $0["type"] as? String == "quit" })
        XCTAssertEqual(quit["condition"] as? String, "update_ready")
        XCTAssertEqual(quit["intent"] as? String, "handover")
        XCTAssertEqual(IntentFile.read(lab.data).value?.desired, .running)
    }
}
