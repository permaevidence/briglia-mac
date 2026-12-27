import XCTest
import StarterCore
@testable import BrigliaUI
@testable import HostKit

@MainActor
final class UnifiedStepWindowTests: XCTestCase {
    private var paths: HostPaths!
    private var model: AppModel!
    private var checks = UpdateWindowTests.Checks()
    private var clock = UpdateWindowTests.Clock()
    private var stages: UpdateWindowTests.Stages!
    private let exchanged = UpdateWindowTests.Switch()
    private let installed = UpdateWindowTests.Switch(true)
    private let suspended = UpdateWindowTests.Checks()
    private let finalSuspension = UpdateWindowTests.Checks()
    private let stageSuspension = UpdateWindowTests.Checks()
    private var successor: AppModel?
    private var handover: [String] = []
    private var opened: [String] = []
    private var activations = 0
    private var launchReply: ((Bool) -> Void)?
    private var grant: AppStepClaim!
    private var txns: [String] = []
    private var replies: [AppAuthorization] = []
    private var requests: [HostRequest] = []
    private var displayedRow: Action?
    private var expire = false
    private var enabled = true
    private var digest: String { UpdateWindowTests.digest }

    private func ready(at date: Date = UpdateWindowTests.t0, moveWhileStaging: Bool = false, verified: Bool = false) async throws {
        let folder = UpdateWindowTests.realTemporaryDirectory().appendingPathComponent("step-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let paths = HostPaths(support: folder)
        self.paths = paths
        let records = UpdateRecordsFile(paths: paths)
        let checks = self.checks, clock = self.clock, installed = self.installed, exchanged = self.exchanged
        let stages = UpdateWindowTests.Stages(folder: folder.appendingPathComponent("staged"))
        self.stages = stages
        clock.now = date
        let suspended = self.suspended, finalSuspension = self.finalSuspension, stageSuspension = self.stageSuspension
        checks.answer = { _ in UpdateWindowTests.offer(at: date) }
        var updates = AppUpdates.store(records: records, noteRunning: { UpdateNoticeStore.view(records) },
                                       check: { bound in
                                           if bound != nil, suspended.hold { _ = await suspended.check(nil) }
                                           return await checks.check(bound)
                                       })
        updates.paths = paths
        updates.installed = folder.appendingPathComponent("Installed.app")
        updates.stillInstalled = { installed.on }
        updates.monotonic = { clock.now.timeIntervalSince(UpdateWindowTests.t0) }
        updates.stage = {
            if stageSuspension.hold { _ = await stageSuspension.check(nil) }
            if moveWhileStaging { installed.on = false }
            return stages.stage($0)
        }
        updates.discard = { copy in try? FileManager.default.removeItem(at: copy.folder); return true }
        updates.finalCheck = { digest, _ in
            XCTAssertNil(UpdateLockHold.take(paths, limit: 0))
            if finalSuspension.hold { _ = await finalSuspension.check(nil) }
            return await checks.check(digest)
        }
        updates.swap = { _, _ in XCTFail("unified click bypassed authorization"); return .failed("local") }
        updates.swapStep = { copy, _, step, txn, _ in
            XCTAssertNil(UpdateLockHold.take(paths, limit: 0))
            XCTAssertEqual(copy.manifest.digest, UpdateWindowTests.digest)
            XCTAssertEqual(step.stepGen, 3)
            XCTAssertEqual(UUID(uuidString: txn)?.uuidString.lowercased(), txn)
            exchanged.on = true
            if verified { return .verified(txn: txn) }
            return .failed("exchange")
        }
        var outside = AppOutside()
        outside.updates = updates
        outside.onboardingFile = folder.appendingPathComponent("onboarding.json")
        outside.now = { clock.now }
        outside.background = { [weak self] in self?.enabled == true ? .enabled : .requiresApproval }
        outside.quit = { [weak self] in
            self?.handover.append("quit")
            self?.model.mainWindow(visible: false)
        }
        if verified {
            outside.workspace = { $0 == .application(folder.appendingPathComponent("Installed.app")) }
            outside.applicationReply = { [weak self] in self?.launchReply = $0 }
            outside.successor = { [weak self] arguments in
                guard let self else { return }
                XCTAssertTrue(self.model.mainWindowVisible)
                var replacement = AppOutside()
                replacement.onboardingFile = folder.appendingPathComponent("onboarding.json")
                let next = AppModel(outside: replacement)
                self.successor = next
                next.connectUpdateWindow(arguments: arguments, open: { [weak self, weak next] id in
                    self?.handover.append(id)
                    if id == "main" { next?.mainWindow(visible: true) }
                }, activate: { [weak self] in self?.handover.append("activate") })
            }
        }
        outside.send = { [weak self] request, reply in
            guard let self else { return reply(nil) }
            self.requests.append(request)
            var answer = HostReply(code: "ok")
            switch request {
            case .claimAppStep(let step):
                XCTAssertEqual(step, self.grant.step)
                answer.appClaim = self.grant
                self.observe("claimed")
            case .authorizeAppStep(let step, let id, let txn):
                XCTAssertEqual(id, self.grant.claim)
                XCTAssertEqual(step, self.grant.step)
                XCTAssertNil(UpdateLockHold.take(paths, limit: 0))
                self.txns.append(txn)
                if self.expire { clock.now.addTimeInterval(1e12 + 1) }
                if self.replies.isEmpty { return reply(nil) }
                answer.authorization = self.replies.removeFirst()
            case .unifiedUpdate: answer.update = .upToDate
            default: XCTFail("unexpected request")
            }
            reply(answer)
        }
        model = AppModel(outside: outside)
        model.connectUpdateWindow(open: { [weak self] id in
            self?.opened.append(id)
            if id == "main" { self?.model.mainWindow(visible: true) }
        }, activate: { [weak self] in self?.activations += 1 })
        model.background = .enabled
        var s = Snapshot.empty(at: 1)
        s.observed = true
        s.ownerIsOwnChild = true
        s.ownerParentedHere = true
        s.adoption = .init(executable: folder.appendingPathComponent("fake").path, dataRoot: folder.path,
                           hostedConsent: true, hostedEstablished: true, permissionsPassed: nil, cliVersion: nil)
        s.adoption?.adoptionID = "0123456789abcdef0123456789abcdef"
        let block: [String: Any] = ["schema": 1, "managed": true, "generation": 2, "token": "shown"]
        s.owner = OwnerStatus.decode(["instance_id": "test", "pid": 42, "start_time": 30, "owner": ["kind": "host"],
                                      "image": 1, "capabilities": ["unified_updates"], "updates": block])
        model.snapshot = s
        model.startUpdates()
        try await settle { self.model.settings.updateOffered != nil }
        let wanted = OwnerUpdates.Wanted(id: "test", stepGen: 3, offerID: try XCTUnwrap(model.updateNotice?.offerID))
        let manifest = try XCTUnwrap(UpdateWindowTests.offer().offer?.manifest)
        grant = AppStepClaim(step: wanted, claim: String(repeating: "7", count: 32), digest: digest,
                             pair: .init(app: manifest.appCDHash, starter: manifest.starterCDHash))
        displayedRow = model.face.updateAction
        observe("wanted")
        let peer = AppClaimant(process: try XCTUnwrap(Proc.identity(of: getpid())), version: 1)
        let record = AppStepRecord(executable: try XCTUnwrap(s.adoption?.executable), dataRoot: folder.path,
                                   step: wanted, grant: grant, peer: peer, state: .claimed)
        XCTAssertTrue(AppSteps(paths: paths).file.store(record))
    }

    private func observe(_ state: String) {
        let wanted = grant.step
        let step: [String: Any] = ["kind": "app", "state": state, "step_gen": wanted.stepGen, "outcome": NSNull()]
        let active: [String: Any] = ["id": wanted.id, "steps": [step], "outcome": NSNull(), "waiting_for": "host"]
        var updates: [String: Any] = ["schema": 1, "managed": true, "generation": 2, "token": "shown", "active": active]
        if state == "wanted" {
            updates["app_step_wanted"] = ["id": wanted.id, "step_gen": wanted.stepGen, "offer_id": wanted.offerID] as [String: Any]
        }
        model.snapshot?.owner?.updates = OwnerUpdates.parse(updates)
    }

    private func settle(_ condition: () -> Bool) async throws {
        for _ in 0..<3000 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("step did not settle")
    }

    private var failure: AppStepFailure? { AppSteps(paths: paths).failure.read().value?.failure }

    private typealias Object = [String: Any]
    private var calls: [Object] = []
    private var refusal: String?

    // A replacement starter has the claimed record but no confirmed report
    // for this image. Exercise the real wire parser and report deduplication.
    private func replacementStarter() -> HostUpdates {
        let host = HostUpdates(paths: paths, configured: { true })
        let clock = self.clock
        host.clock = { clock.now.timeIntervalSince(UpdateWindowTests.t0) }
        host.wallTime = { Int(clock.now.timeIntervalSince1970) }
        host.exchange = { [weak self] body, _, _ in
            guard let self else { return .failure(.closed) }
            self.calls.append(body)
            if body["type"] as? String == "upgrade_authorize", let code = self.refusal {
                return .success(["ok": false, "refused": code])
            }
            return .success(["ok": true])
        }
        return host
    }

    private func launchWindow(using host: HostUpdates, relaunched: Bool = false) async throws {
        let snapshot = try XCTUnwrap(model.snapshot)
        let process = try XCTUnwrap(Proc.identity(of: getpid()))
        let peer = AppClaimant(process: process, version: relaunched ? 2 : 1)
        var outside = model.outside
        let paths = try XCTUnwrap(self.paths)
        if relaunched {
            outside.updates?.stage = { _ in
                XCTFail("the replacement window cannot take the original claim")
                return .failure(UpdateStageFailure(why: .staging("claim"), leftover: nil))
            }
        } else {
            let staging = try UpdateStaging.make(paths, beside: paths.support).get()
            let copies = UpdateWindowTests.Stages(folder: staging.folder)
            stages = copies
            outside.updates?.stage = { manifest in
                copies.stage(manifest).map { StagedUpdate(staging: staging, app: $0.app, manifest: manifest) }
            }
            outside.updates?.discard = { $0.discard() }
        }
        outside.updates?.cleanUp = { UpdateStaging.cleanUp(paths) }
        outside.send = { [weak self] request, reply in
            guard let self, let current = self.model.snapshot else { return reply(nil) }
            var answer = HostReply(code: "ok")
            switch request {
            case .claimAppStep(let step):
                answer.appClaim = host.steps.claim(step, peer: peer, snapshot: current)
                XCTAssertEqual(answer.appClaim, self.grant)
                self.observe("claimed")
            case .authorizeAppStep(let step, let claim, let txn):
                self.txns.append(txn)
                answer.authorization = host.steps.authorize(step, claim: claim, txn: txn, peer: peer,
                    snapshot: current, limit: 1, report: { host.authorizing($0, snapshot: current, limit: 1) },
                    exchange: host.exchange)
            default: XCTFail("unexpected request")
            }
            reply(answer)
        }
        model = AppModel(outside: outside)
        model.lang = .en
        model.background = .enabled
        model.snapshot = snapshot
        model.startUpdates()
        try await settle { self.model.settings.updateOffered != nil && !self.model.updateChecking }
    }

    private func poll(_ host: HostUpdates) throws {
        var s = try XCTUnwrap(model.snapshot)
        let a = try XCTUnwrap(s.adoption)
        host.poll(&s, adoption: Adoption(executable: a.executable, dataRoot: a.dataRoot), leave: nil, limit: 1)
        model.take(s)
    }

    private func startWaiting(_ code: String) async throws -> HostUpdates {
        try await ready(at: Date().addingTimeInterval(-2), verified: true)
        let host = replacementStarter()
        try await launchWindow(using: host)
        refusal = code
        model.pullAppStep()
        try await settle { !self.model.stepInFlight }
        let txn = try XCTUnwrap(txns.first)
        XCTAssertEqual(calls.compactMap { $0["type"] as? String }, ["upgrade_authorize"])
        XCTAssertEqual(host.steps.file.read().value?.txn, txn)
        XCTAssertEqual(host.steps.file.read().value?.state, .claimed)
        XCTAssertTrue(model.updateInstalling)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stages.folder.path))
        XCTAssertFalse(exchanged.on)
        XCTAssertNil(failure)
        try poll(host)
        XCTAssertEqual(calls.compactMap { $0["type"] as? String }, ["upgrade_authorize", "host_updates_report"])
        let row = try XCTUnwrap((calls.last?["steps"] as? [Object])?.first)
        XCTAssertEqual(row["state"] as? String, "claimed")
        XCTAssertEqual(row["outcome"] as? String, "claimed")
        XCTAssertTrue(row["txn"] is NSNull)
        return host
    }

    func testBusyThenReportThenOKExchangesOnlyTheOriginalReservation() async throws {
        let host = try await startWaiting("busy")
        refusal = nil
        clock.now.addTimeInterval(599)
        model.pullAppStep()
        try await settle { !self.model.stepInFlight }
        let attempts = calls.filter { $0["type"] as? String == "upgrade_authorize" }
        XCTAssertEqual(attempts.count, 2)
        let txn = try XCTUnwrap(txns.first)
        for body in attempts {
            XCTAssertEqual(body["id"] as? String, grant.step.id)
            XCTAssertEqual(body["step_gen"] as? Int, grant.step.stepGen)
            XCTAssertEqual(body["claim"] as? String, grant.claim)
            XCTAssertEqual(body["txn"] as? String, txn)
        }
        XCTAssertEqual(stages.staged.map(\.digest), [digest])
        XCTAssertTrue(exchanged.on)
        XCTAssertNil(failure)
        XCTAssertEqual(host.steps.file.read().value?.state, .exchanging)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stages.folder.path))
    }

    func testContinuousBusyTimesOutAndOffersRetry() async throws {
        try await checkTimeout("busy")
    }

    func testContinuousUnreadableTimesOutAndOffersRetry() async throws {
        try await checkTimeout("request_unreadable")
    }

    func testLostStarterReplyAndMissingSnapshotCannotStrandStaging() async throws {
        try await ready()
        model.pullAppStep()
        try await settle { !self.model.stepInFlight }
        XCTAssertEqual(txns.count, 1)
        model.snapshot = nil
        clock.now.addTimeInterval(601)
        model.pullAppStep()
        try await settle { !self.model.stepInFlight }
        XCTAssertEqual(failure, .failed("authorize_wait"))
        XCTAssertFalse(model.updateInstalling)
        XCTAssertFalse(exchanged.on)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stages.folder.path))
    }

    func testWindowAndStarterRelaunchKeepOriginalAuthorizationDeadline() async throws {
        let original = try await startWaiting("request_unreadable")
        let saved = try XCTUnwrap(original.steps.file.read().value)
        let txn = try XCTUnwrap(saved.txn)
        clock.now.addTimeInterval(400)
        let host = replacementStarter()
        host.steps.gone = { _ in true }
        try await launchWindow(using: host, relaunched: true)
        try poll(host)
        model.pullAppStep()
        XCTAssertFalse(model.stepInFlight)
        XCTAssertEqual(host.steps.file.read().value, saved)
        XCTAssertEqual(host.steps.offeredReport?.state, .claimed)
        clock.now.addTimeInterval(199)
        try poll(host)
        XCTAssertEqual(host.steps.file.read().value?.txn, txn)
        XCTAssertNil(failure)
        clock.now.addTimeInterval(2)
        try assertTimeoutReceiptAndRetry(host)
        XCTAssertEqual(txns, [txn])
        XCTAssertFalse(exchanged.on)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stages.folder.path))
    }

    private func checkTimeout(_ code: String) async throws {
        let host = try await startWaiting(code)
        let txn = try XCTUnwrap(txns.first)
        clock.now.addTimeInterval(599)
        model.pullAppStep()
        try await settle { !self.model.stepInFlight }
        XCTAssertEqual(txns, [txn, txn])
        XCTAssertTrue(model.updateInstalling)
        XCTAssertNil(failure)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stages.folder.path))
        clock.now.addTimeInterval(1)
        model.pullAppStep()
        try await settle { !self.model.stepInFlight }
        XCTAssertFalse(model.updateInstalling)
        XCTAssertEqual(failure, .failed("authorize_wait"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stages.folder.path))
        XCTAssertEqual(stages.staged.map(\.digest), [digest])
        XCTAssertFalse(exchanged.on)
        XCTAssertEqual(txns, [txn, txn])
        try assertTimeoutReceiptAndRetry(host)
    }

    private func assertTimeoutReceiptAndRetry(_ host: HostUpdates) throws {
        try poll(host)
        let receipt = try XCTUnwrap((calls.last?["steps"] as? [Object])?.first)
        XCTAssertEqual(receipt["id"] as? String, grant.step.id)
        XCTAssertEqual(receipt["step_gen"] as? Int, grant.step.stepGen)
        XCTAssertEqual(receipt["state"] as? String, "failed")
        XCTAssertEqual(receipt["outcome"] as? String, "authorize_wait")
        XCTAssertTrue(receipt["txn"] is NSNull)
        XCTAssertNil(UpdateTransactionFile.read(paths).value)

        // The next idle poll retrieves the receiver's settled app intent.
        var step = receipt
        step["kind"] = "app"
        let intent: Object = ["id": grant.step.id, "updated": host.wallTime(), "steps": [step], "outcome": "failed"]
        host.exchange = { body, _, _ in
            if body["type"] as? String == "upgrade_get" { return .success(["ok": true, "intent": intent]) }
            return .success(["ok": true])
        }
        model.snapshot?.owner?.updates = OwnerUpdates.parse(["schema": 1, "managed": true, "generation": 2,
                                                            "token": "retry", "active": NSNull()])
        try poll(host)
        XCTAssertEqual(model.snapshot?.settledUpdate?.id, grant.step.id)
        let row = try XCTUnwrap(model.face.update)
        XCTAssertEqual(row, model.settings.updateRow(model.l))
        XCTAssertEqual(row.line, "Couldn't update Briglia. Your current version keeps working.")
        XCTAssertEqual(row.button?.title, "Try again")
        XCTAssertEqual(row.button?.disabled, false)
    }

    func testMenuOnlyClaimOpensMainSceneAndLostReplyKeepsStagingAndTransaction() async throws {
        try await ready()
        model.mainWindow(visible: false)
        XCTAssertFalse(model.mainWindowVisible)
        XCTAssertTrue(opened.isEmpty)
        model.pullAppStep()
        XCTAssertEqual(opened, ["main"])
        XCTAssertEqual(activations, 1)
        XCTAssertTrue(model.mainWindowVisible)
        XCTAssertEqual(model.updatingStep, grant.step)
        try await settle { self.txns.count == 1 }
        XCTAssertTrue(model.updateInstalling)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stages.folder.path))
        XCTAssertEqual(checks.bound, [nil, digest, digest])
        XCTAssertFalse(exchanged.on)
        model.pullAppStep()
        XCTAssertEqual(txns.count, 1)
        observe("authorized")
        replies = [.authorized]
        try await settle {
            self.clock.now.addTimeInterval(1)
            self.model.pullAppStep()
            return !self.model.updateInstalling
        }
        XCTAssertEqual(txns.count, 2)
        XCTAssertEqual(txns.first, txns.last)
        XCTAssertEqual(stages.staged.map(\.digest), [digest])
        XCTAssertEqual(checks.bound, [nil, digest, digest, digest])
        XCTAssertTrue(exchanged.on)
        XCTAssertEqual(failure, .failed("exchange"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stages.folder.path))
        XCTAssertTrue(model.mainWindowVisible)
        XCTAssertEqual(opened, ["main"])
    }

    func testVerifiedStepKeepsMainWindowOpenThroughHandover() async throws {
        try await ready(verified: true)
        replies = [.authorized]
        model.mainWindow(visible: false)
        model.pullAppStep()
        try await settle { !self.model.updateInstalling }
        XCTAssertTrue(exchanged.on)
        XCTAssertNil(model.updatingStep)
        XCTAssertEqual(opened, ["main"])
        XCTAssertEqual(activations, 1)
        XCTAssertTrue(model.mainWindowVisible)
        let finish = try XCTUnwrap(launchReply)
        finish(false)
        XCTAssertTrue(model.mainWindowVisible)
    }

    func testSuccessfulLaunchPresentsSuccessorMainWindowBeforeOldWindowQuits() async throws {
        try await ready(verified: true)
        replies = [.authorized]
        model.mainWindow(visible: false)
        model.pullAppStep()
        try await settle { self.launchReply != nil }
        XCTAssertTrue(exchanged.on)
        XCTAssertTrue(model.mainWindowVisible)
        XCTAssertNil(successor)
        let finish = try XCTUnwrap(launchReply)
        finish(true)
        XCTAssertEqual(handover, ["main", "activate", "quit"])
        XCTAssertFalse(model.mainWindowVisible)
        XCTAssertTrue(try XCTUnwrap(successor).mainWindowVisible)
        XCTAssertNil(failure)
    }

    func testUnreadableStoreAndMissingObservationKeepStagingUntilRetry() async throws {
        try await ready()
        model.pullAppStep()
        try await settle { self.txns.count == 1 && !self.model.stepInFlight }
        let first = try XCTUnwrap(txns.first)
        let snapshot = model.snapshot
        model.snapshot?.owner?.updates = OwnerUpdates.parse(["schema": 1, "managed": true,
                                                             "generation": NSNull(), "active": NSNull()])
        XCTAssertNil(grant.step.current(in: try XCTUnwrap(model.snapshot?.updates)))
        for missing in [false, true] {
            if missing { model.snapshot = nil }
            clock.now.addTimeInterval(31)
            model.pullAppStep()
            XCTAssertTrue(model.stepInFlight)
            try await settle { !self.model.stepInFlight }
            model.pullAppStep()
            XCTAssertFalse(model.stepInFlight, "backoff still applies during unreadable observations")
            XCTAssertTrue(model.updateInstalling)
            XCTAssertTrue(FileManager.default.fileExists(atPath: stages.folder.path))
            XCTAssertEqual(txns, [first])
            XCTAssertNil(failure)
        }
        model.snapshot = snapshot
        observe("authorized")
        replies = [.authorized]
        try await settle {
            self.clock.now.addTimeInterval(1)
            self.model.pullAppStep()
            return !self.model.updateInstalling
        }
        XCTAssertEqual(txns, [first, first])
        XCTAssertEqual(stages.staged.map(\.digest), [digest])
        XCTAssertTrue(exchanged.on)
        XCTAssertEqual(failure, .failed("exchange"))
    }

    func testBackgroundDisabledDuringFirstCheckPreemptsDownloadFailure() async throws {
        try await ready()
        suspended.hold = true
        stages.failure = UpdateStageFailure(why: .download("offline"), leftover: nil)
        model.pullAppStep()
        try await settle { self.suspended.waiting == 1 }
        enabled = false
        suspended.release()
        try await settle { !self.model.updateInstalling }
        XCTAssertEqual(failure, .notOpened)
        XCTAssertTrue(stages.staged.isEmpty)
        XCTAssertTrue(txns.isEmpty)
    }

    func testBackgroundDisabledDuringFailingDownloadIsNotOpened() async throws {
        try await ready()
        stageSuspension.hold = true
        stages.failure = UpdateStageFailure(why: .download("offline"), leftover: nil)
        model.pullAppStep()
        try await settle { self.stageSuspension.waiting == 1 }
        enabled = false
        stageSuspension.release()
        try await settle { !self.model.updateInstalling }
        XCTAssertEqual(stages.staged.count, 1)
        XCTAssertEqual(failure, .notOpened)
        XCTAssertTrue(txns.isEmpty)
    }

    func testMovedDuringFailingFinalCheckIsNotOpened() async throws {
        try await ready()
        finalSuspension.hold = true
        model.pullAppStep()
        try await settle { self.finalSuspension.waiting == 1 }
        installed.on = false
        checks.answer = { _ in UpdateCheckReport(outcome: .couldNotCheck(.network("offline")), clockBehind: false) }
        finalSuspension.release()
        try await settle { !self.model.updateInstalling }
        XCTAssertEqual(checks.bound, [nil, digest, digest])
        XCTAssertEqual(failure, .notOpened)
        XCTAssertTrue(txns.isEmpty)
        XCTAssertFalse(exchanged.on)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stages.folder.path))
    }

    func testMoveDuringSuspendedBoundCheckDoesNotStage() async throws {
        try await ready()
        suspended.hold = true
        model.pullAppStep()
        try await settle { self.suspended.waiting == 1 }
        installed.on = false
        suspended.release()
        try await settle { !self.model.updateInstalling }
        XCTAssertEqual(failure, .notOpened)
        XCTAssertTrue(stages.staged.isEmpty)
        XCTAssertTrue(txns.isEmpty)
    }

    func testMoveDuringStagingClassifiesVolumeFailureAsNotOpened() async throws {
        try await ready(moveWhileStaging: true)
        stages.failure = UpdateStageFailure(why: .staging("volume"), leftover: nil)
        model.pullAppStep()
        try await settle { !self.model.updateInstalling }
        XCTAssertEqual(stages.staged.count, 1)
        XCTAssertEqual(failure, .notOpened)
        XCTAssertTrue(txns.isEmpty)
    }

    func testVolumeFailureWithInstalledCopyIsAStageFailure() async throws {
        try await ready()
        stages.failure = UpdateStageFailure(why: .staging("volume"), leftover: nil)
        model.pullAppStep()
        try await settle { !self.model.updateInstalling }
        XCTAssertEqual(failure, .failed("staging:volume"))
        XCTAssertTrue(txns.isEmpty)
    }

    func testPollDuringFirstBoundCheckKeepsTheConfirmedOffer() async throws {
        try await ready(at: Date().addingTimeInterval(-2))
        suspended.hold = true
        model.pullAppStep()
        try await settle { self.suspended.waiting == 1 }
        defer { suspended.release() }
        let host = HostUpdates(paths: paths, configured: { true })
        let s = try XCTUnwrap(model.snapshot)
        let view = try XCTUnwrap(UpdateNoticeStore.view(host.records))
        XCTAssertNil(view.current)
        XCTAssertNil(HostUpdates.offer(view, now: Date()), "a new claim still needs a published check")
        let id = grant.step.offerID
        host.exchange = { body, _, _ in
            let app = body["app"] as? [String: Any]
            let offer = app?["offer"] as? [String: Any]
            XCTAssertEqual(offer?["offer_id"] as? String, id)
            XCTAssertEqual((body["steps"] as? [[String: Any]])?.first?["state"] as? String, "claimed")
            return .success(["ok": true])
        }
        XCTAssertEqual(host.report(s, force: true, limit: 1), .sent)
        suspended.release()
        try await settle { self.txns.count == 1 }
        XCTAssertEqual(UpdateNoticeStore.view(host.records)?.current?.offerID, id)
        XCTAssertNil(failure)
        XCTAssertEqual(stages.staged.map(\.digest), [digest])
    }

    func testSupersededBeforeStaging() async throws {
        try await ready()
        checks.answer = { _ in UpdateWindowTests.offer(digest: String(repeating: "e", count: 64)) }
        model.pullAppStep()
        try await settle { !self.model.updateInstalling }
        XCTAssertEqual(failure, .superseded)
        XCTAssertTrue(stages.staged.isEmpty)
        XCTAssertTrue(txns.isEmpty)
    }

    func testStageFailureEndsBeforeAuthorization() async throws {
        try await ready()
        stages.failure = UpdateStageFailure(why: .staged("cdhash_app"), leftover: nil)
        model.pullAppStep()
        try await settle { !self.model.updateInstalling }
        XCTAssertEqual(failure, .failed("staged:cdhash_app"))
        XCTAssertTrue(txns.isEmpty)
    }

    func testRefusalDiscardsCopy() async throws {
        try await ready()
        replies = [.refused("revoked")]
        model.pullAppStep()
        try await settle { !self.model.updateInstalling }
        XCTAssertEqual(failure, .failed("revoked"))
        XCTAssertFalse(exchanged.on)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stages.folder.path))
    }

    func testDeadlineAfterAuthorizationPreventsAnyExchange() async throws {
        try await ready()
        replies = [.authorized]
        expire = true
        model.pullAppStep()
        try await settle { !self.model.updateInstalling }
        XCTAssertEqual(txns.count, 1)
        XCTAssertEqual(failure, .expired)
        XCTAssertFalse(exchanged.on)
        XCTAssertNil(UpdateTransactionFile.read(paths).value)
    }

    func testDisabledAfterClaimIsNotOpened() async throws {
        try await ready()
        model.pullAppStep()
        enabled = false
        try await settle { !self.model.updateInstalling }
        XCTAssertEqual(failure, .notOpened)
        XCTAssertTrue(txns.isEmpty)
    }

    func testMovedCopyDoesNotStage() async throws {
        try await ready()
        installed.on = false
        model.pullAppStep()
        try await settle { !self.model.updateInstalling }
        XCTAssertEqual(failure, .notOpened)
        XCTAssertTrue(stages.staged.isEmpty)
    }

    func testBothButtonsUseOneTypedAdmissionAndNoLocalInstall() async throws {
        try await ready()
        model.snapshot?.owner?.updates?.appStepWanted = nil
        let card = try XCTUnwrap(model.settings.unified?.row(model.l)?.button)
        let row = try XCTUnwrap(displayedRow)
        let selection = model.updateSelection
        XCTAssertEqual(card.command, .install(digest: digest, selection: selection))
        XCTAssertEqual(row, .update(card.command))
        let result = await model.installUpdate(digest, displayed: selection).value
        XCTAssertEqual(result, .admission(.upToDate))
        XCTAssertNil(model.face.updateAction, "an outstanding app step has no second action")
        model.perform(row)
        try await settle { !self.model.updateInstalling }
        model.settings(card.command.event)
        try await settle { !self.model.updateInstalling }
        XCTAssertEqual(requests, Array(repeating: try XCTUnwrap(selection.request), count: 3))
        XCTAssertTrue(stages.staged.isEmpty)
    }
}
