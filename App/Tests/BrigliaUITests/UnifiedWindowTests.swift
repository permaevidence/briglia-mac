import AppKit
import SwiftUI
import XCTest
import StarterCore
@testable import BrigliaUI
@testable import HostKit

@MainActor
final class UnifiedWindowTests: XCTestCase {
    private let checks = UpdateWindowTests.Checks()
    private var sent: [HostRequest] = []
    private var answer: UpdateAnswer = .checked
    private var beforeReply: (() -> Void)?

    private func window(off: Bool = false) throws -> AppModel {
        let folder = UpdateWindowTests.realTemporaryDirectory()
            .appendingPathComponent("unified-window-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let paths = HostPaths(support: folder.appendingPathComponent("host"))
        let records = UpdateRecordsFile(paths: paths)
        let checks = self.checks
        checks.answer = { _ in UpdateWindowTests.offer() }
        var outside = AppOutside()
        outside.updates = AppUpdates.store(records: records, noteRunning: { UpdateNoticeStore.view(records) },
                                           check: { await checks.check($0) })
        outside.onboardingFile = folder.appendingPathComponent("onboarding.json")
        outside.now = { UpdateWindowTests.t0 }
        outside.background = { .enabled }
        outside.send = { [weak self] request, reply in
            guard let self else { return reply(nil) }
            self.sent.append(request)
            self.beforeReply?()
            var response = HostReply(code: "ok")
            response.update = self.answer
            reply(response)
        }
        let model = AppModel(outside: outside)
        model.lang = .en
        model.background = .enabled
        var s = Snapshot.empty(at: 1)
        s.observed = true
        s.view = off ? "off" : "running"
        s.adoption = .init(executable: folder.appendingPathComponent("fake").path, dataRoot: folder.path,
                           hostedConsent: true, hostedEstablished: true, permissionsPassed: nil, cliVersion: nil)
        s.adoption?.adoptionID = "0123456789abcdef0123456789abcdef"
        if !off {
            let block: [String: Any] = ["schema": 1, "managed": true, "generation": 4, "token": "shown"]
            s.owner = OwnerStatus.decode(["instance_id": "test", "pid": 42, "start_time": 30, "owner": ["kind": "host"],
                                          "image": 1, "capabilities": ["unified_updates"], "updates": block])
            s.ownerIsOwnChild = true
            s.ownerParentedHere = true
        }
        model.snapshot = s
        return model
    }

    private func settle(_ condition: () -> Bool) async throws {
        for _ in 0..<3000 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("window did not settle")
    }

    func testOffWaitsForSaveAndStillRunsBoundCheckOnFailure() async throws {
        let m = try window(off: true)
        m.startUpdates()
        try await settle { m.settings.updateOffered != nil }
        let id = try XCTUnwrap(m.updateNotice?.offerID)
        answer = .notSaved
        beforeReply = { [weak self] in XCTAssertEqual(self?.checks.bound.count, 1) }
        m.settings(.installUpdate(digest: UpdateWindowTests.digest, selection: m.settings.updateSelection))
        try await settle { !m.updateInstalling }
        XCTAssertEqual(sent, [.deferEngine(generation: "none", offerID: id)])
        XCTAssertEqual(checks.bound.last, UpdateWindowTests.digest)
        XCTAssertEqual(m.settings.updateMessage, "The engine update request couldn't be saved.")
        XCTAssertEqual(m.face.update?.line, "The engine update request couldn't be saved.")
        XCTAssertEqual(L(.it).updateMessage(.notSaved, route: .off, saved: false),
                       "Impossibile salvare la richiesta di aggiornamento del motore.")
        XCTAssertEqual(L(.en).updateMessage(nil, route: .off, saved: true),
                       "Briglia for Mac will update now. Briglia's engine will update when Briglia is on.")
    }

    func testLostOffAnswerAfterOwnChildAppearsDoesNotCheckOrStage() async throws {
        let seed = try window(off: true)
        var outside = seed.outside
        let stages = UpdateWindowTests.Stages(folder: seed.supportFolder)
        outside.updates?.stage = { stages.stage($0) }
        var deferred: ((HostReply?) -> Void)?
        var fresh = try XCTUnwrap(seed.snapshot)
        outside.send = { [weak self] request, reply in
            self?.sent.append(request)
            if case .deferEngine = request { deferred = reply; return }
            XCTAssertEqual(request, .confirmLocalUpdate(route: .off))
            var answer = HostReply(code: "refused", snapshot: fresh)
            answer.update = .offerChanged
            reply(answer)
        }
        let m = AppModel(outside: outside)
        m.lang = .en
        m.background = .enabled
        m.take(fresh)
        m.startUpdates()
        try await settle { m.settings.updateOffered != nil }
        let shown = m.updateSelection
        let task = m.installUpdate(UpdateWindowTests.digest, displayed: shown)
        try await settle { deferred != nil }
        fresh.owner = try window().snapshot?.owner
        fresh.ownerIsOwnChild = true
        fresh.ownerParentedHere = true
        fresh.view = "running"
        XCTAssertEqual(UpdateRoute(fresh, enabled: true), .unified)
        try XCTUnwrap(deferred)(nil)
        let result = await task.value
        XCTAssertEqual(result, .admission(.offerChanged))
        XCTAssertEqual(sent, [try XCTUnwrap(shown.request), .confirmLocalUpdate(route: .off)])
        XCTAssertEqual(m.settings.updateMessage, "Briglia's update changed. Look again.")
        XCTAssertEqual(checks.bound, [nil])
        XCTAssertTrue(stages.staged.isEmpty)
    }

    func testOffRefusalWithoutUpdateAndIndeterminateConfirmationDoNotStart() async throws {
        let seed = try window(off: true)
        var outside = seed.outside
        outside.send = { [weak self] request, reply in
            self?.sent.append(request)
            if case .deferEngine = request { reply(HostReply(code: "refused")) }
            else { reply(nil) }
        }
        let m = AppModel(outside: outside)
        m.lang = .en
        m.background = .enabled
        m.take(seed.snapshot)
        m.startUpdates()
        try await settle { m.settings.updateOffered != nil }
        let shown = m.updateSelection
        let result = await m.installUpdate(UpdateWindowTests.digest, displayed: shown).value
        XCTAssertEqual(result, .admission(.failed))
        XCTAssertEqual(sent, [try XCTUnwrap(shown.request), .confirmLocalUpdate(route: .off)])
        XCTAssertEqual(m.settings.updateMessage, "Couldn't update Briglia.")
        XCTAssertEqual(checks.bound, [nil])
    }

    func testOffReconfirmationAloneCannotReplaceTheSaveAnswer() async throws {
        let seed = try window(off: true)
        var outside = seed.outside
        outside.send = { [weak self] request, reply in
            self?.sent.append(request)
            if case .deferEngine = request { return reply(nil) }
            var ok = HostReply(code: "ok")
            ok.update = .localConfirmed
            reply(ok)
        }
        let m = AppModel(outside: outside)
        m.background = .enabled
        m.take(seed.snapshot)
        m.startUpdates()
        try await settle { m.settings.updateOffered != nil }
        let save = try XCTUnwrap(m.updateSelection.request)
        let result = await m.installUpdate(UpdateWindowTests.digest).value
        XCTAssertEqual(result, .admission(.failed))
        XCTAssertEqual(sent, [save, .confirmLocalUpdate(route: .off), save])
        XCTAssertEqual(checks.bound, [nil])
    }

    func testSavedOffSelectionPrecedesLocalUpdate() async throws {
        let m = try window(off: true)
        m.startUpdates()
        try await settle { m.settings.updateOffered != nil }
        answer = .saved
        let saved = UpdateWindowTests.Switch()
        beforeReply = { [weak self] in
            XCTAssertEqual(self?.checks.bound.count, 1)
            saved.on = true
        }
        checks.answer = { bound in
            XCTAssertTrue(saved.on)
            XCTAssertEqual(bound, UpdateWindowTests.digest)
            return UpdateWindowTests.offer()
        }
        m.perform(try XCTUnwrap(m.face.updateAction))
        try await settle { !m.updateInstalling }
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(checks.bound.count, 2)
        XCTAssertEqual(m.updateAnswer, .saved)
    }

    func testClearedStaleSubmissionRestoresUpdateAction() async throws {
        let before = try window(off: true)
        before.startUpdates()
        try await settle { before.settings.updateOffered != nil }
        var s = try XCTUnwrap(before.snapshot)
        s.engineSubmissionID = UUID().uuidString
        before.take(s)
        XCTAssertEqual(before.face.update?.line, "Briglia for Mac will update now. Briglia's engine will update when Briglia is on.")

        // Model the completed app swap. The relaunched window shares the
        // records, runs the offered build and finds no newer app release.
        let root = URL(fileURLWithPath: try XCTUnwrap(s.adoption?.dataRoot))
        let records = UpdateRecordsFile(paths: HostPaths(support: root.appendingPathComponent("host")))
        let installed = try XCTUnwrap(before.updateNotice?.sequence)
        _ = records.update { $0.releaseFloor = installed }
        checks.answer = { _ in UpdateWindowTests.upToDate() }
        let m = AppModel(outside: before.outside)
        m.lang = .en
        m.background = .enabled
        m.take(s)
        m.startUpdates()
        try await settle { m.settings.update?.kind == .upToDate && !m.updateChecking }
        XCTAssertEqual(UpdateNoticeStore.view(records)?.floor, installed)
        XCTAssertNil(m.updateNotice?.offerID)
        XCTAssertNil(m.settings.updateDigest)
        XCTAssertNil(m.face.updateAction)

        s.engineSubmissionID = nil
        s.view = "running"
        s.ownerIsOwnChild = true
        s.ownerParentedHere = true
        let latest: [String: Any] = ["version": "2", "sequence": 21, "security": "none"]
        let cli: [String: Any] = ["check": "ok", "checked_at": 42, "latest": latest, "eligible": true]
        let block: [String: Any] = ["schema": 1, "managed": true, "generation": 5, "token": "current", "cli": cli]
        s.owner = OwnerStatus.decode(["instance_id": "test", "pid": 42, "start_time": 30, "owner": ["kind": "host"],
                                      "image": 1, "sequence": 20, "capabilities": ["unified_updates"], "updates": block])
        s.engineSubmissionRefused = true
        m.take(s)
        XCTAssertNil(m.updateAnswer)
        XCTAssertNil(m.settings.updateMessage)
        XCTAssertNil(m.settings.updateDigest)
        XCTAssertNil(m.settings.updateOffered)
        XCTAssertFalse(m.settings.updateUpToDate)
        XCTAssertTrue(m.settings.updateEngineOnly)
        XCTAssertEqual(m.face.update?.button?.title, "Update Briglia")
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: nil, selection: m.updateSelection)))
        XCTAssertEqual(m.settings.updateSelection?.request, .unifiedUpdate(token: "current", generation: "5", offerID: nil))
        m.perform(try XCTUnwrap(m.face.updateAction))
        try await settle { !m.updateInstalling }
        XCTAssertEqual(sent, [.unifiedUpdate(token: "current", generation: "5", offerID: nil)])
        XCTAssertEqual(checks.bound.count, 2)
        s.owner?.sequence = 21
        m.take(s)
        XCTAssertFalse(m.settings.updateEngineOnly)
        XCTAssertNil(m.face.updateAction)
        XCTAssertTrue(m.settings.updateUpToDate)
    }

    /// macOS can take its time to say whether the background item is on. The window must not stand still for it.
    func testThePollNeverWaitsForTheBackgroundItem() async throws {
        final class Slow: @unchecked Sendable {
            private let lock = NSLock()
            private var item = BackgroundItem.enabled, count = 0
            let gate = DispatchSemaphore(value: 0)
            var asked: Int { lock.withLock { count } }
            func say(_ new: BackgroundItem) { lock.withLock { item = new } }
            func read(wait: Bool) -> BackgroundItem {
                let now = lock.withLock { count += 1; return item }
                if wait { _ = gate.wait(timeout: .now() + 20) }
                return now
            }
        }
        let slow = Slow()
        var outside = try window().outside
        outside.background = nil
        outside.backgroundStatus = { slow.read(wait: !Thread.isMainThread) }
        let m = AppModel(outside: outside)
        m.refreshBackground()
        XCTAssertEqual(m.background, .enabled)
        slow.say(.requiresApproval)
        let start = ContinuousClock.now
        for _ in 0..<5 { m.pollBackground() }
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500))
        try await settle { slow.asked == 2 }
        // Five polls ask once, and the last known answer stands meanwhile.
        XCTAssertEqual(m.background, .enabled)
        slow.gate.signal()
        try await settle { m.background == .requiresApproval }
        XCTAssertEqual(m.background, .requiresApproval)
        XCTAssertEqual(slow.asked, 2)

        // An answer that was on its way when the app looked by itself is the older one.
        m.pollBackground()
        try await settle { slow.asked == 3 }
        slow.say(.enabled)
        m.refreshBackground()
        XCTAssertEqual(m.background, .enabled)
        slow.gate.signal()
        m.pollBackground()
        try await settle { m.pollBackground(); return slow.asked == 5 }
        XCTAssertEqual(m.background, .enabled)
        slow.gate.signal()
    }

    func testRelaunchRequiresCurrentSuccessfulObservationsOfBothParts() async throws {
        let original = try window()
        checks.answer = { _ in UpdateWindowTests.upToDate() }
        original.startUpdates()
        try await settle { original.updateNotice != nil && !original.updateChecking }
        answer = .checkFailed
        original.settings(.checkForUpdates)
        try await settle { !original.updateChecking }
        var s = try XCTUnwrap(original.snapshot)
        let m = AppModel(outside: original.outside)
        m.background = .enabled
        m.take(s)
        m.startUpdates()
        try await settle { m.updateNotice?.serial != original.updateNotice?.serial && m.updateNotice != nil && !m.updateChecking }
        XCTAssertTrue(m.settings.updateCouldNotCheck)
        XCTAssertFalse(m.settings.updateUpToDate)
        let invalid: [Any?] = [nil, "unreadable", ["schema": 2], ["schema": 1, "cli": "bad"] as [String: Any]]
        for raw in invalid {
            s.owner?.updates = OwnerUpdates.parse(raw)
            m.take(s)
            XCTAssertTrue(m.settings.updateCouldNotCheck)
            XCTAssertFalse(m.settings.updateUpToDate)
        }
        for check in ["failed", "none", "off", "future", "ok"] {
            let cli: [String: Any] = ["check": check, "checked_at": 22, "eligible": false, "latest": NSNull()]
            s.owner?.updates = OwnerUpdates.parse(["schema": 1, "cli": cli] as [String: Any])
            m.take(s)
            XCTAssertEqual(m.settings.updateCouldNotCheck, check != "ok")
            XCTAssertEqual(m.settings.updateUpToDate, check == "ok")
        }
        // The first minutes of a new engine: nothing failed, and nothing is known yet.
        s.owner?.updates = OwnerUpdates.parse(["schema": 1, "managed": true, "generation": 0, "active": NSNull(), "cli": ["check": "none", "checked_at": NSNull(), "eligible": false,
                                                                                        "latest": NSNull()] as [String: Any]] as [String: Any])
        m.take(s)
        XCTAssertFalse(m.settings.updateCouldNotCheck)
        XCTAssertFalse(m.settings.updateUpToDate)
        XCTAssertNil(m.face.update)
        s.owner?.updates = nil
        m.background = .requiresApproval
        m.take(s)
        XCTAssertTrue(m.settings.updateUpToDate)
        XCTAssertFalse(m.settings.updateCouldNotCheck)
    }

    func testUnpublishedCheckSurvivesRelaunchOverEarlierSuccessfulObservation() async throws {
        let first = try window()
        checks.answer = { _ in UpdateWindowTests.upToDate() }
        var s = try XCTUnwrap(first.snapshot)
        let cli: [String: Any] = ["check": "ok", "checked_at": 42, "latest": NSNull(), "eligible": false]
        s.owner?.updates = OwnerUpdates.parse(["schema": 1, "managed": true, "cli": cli] as [String: Any])
        first.take(s)
        first.startUpdates()
        try await settle { first.settings.updateUpToDate }
        answer = .checkFailed
        first.settings(.checkForUpdates)
        try await settle { !first.updateChecking }
        XCTAssertEqual(sent, [.checkBoth])
        XCTAssertTrue(first.settings.updateCouldNotCheck)
        XCTAssertFalse(first.settings.updateUpToDate)

        // The reopened window knows the stored notice before its own check begins: wait for a newer one.
        let stored = try XCTUnwrap(first.updateNotice?.serial)
        let reopened = AppModel(outside: first.outside)
        reopened.background = .enabled
        reopened.take(s)
        reopened.startUpdates()
        try await settle { (reopened.updateNotice?.serial ?? 0) > stored && !reopened.updateChecking }
        XCTAssertTrue(reopened.settings.updateCouldNotCheck)
        XCTAssertFalse(reopened.settings.updateUpToDate)
        var other = s
        other.owner?.instanceID = "another"
        reopened.take(other)
        XCTAssertTrue(reopened.settings.updateUpToDate)
        other = s
        other.adoption?.dataRoot += "/different"
        reopened.take(other)
        XCTAssertTrue(reopened.settings.updateUpToDate)
        reopened.take(s)
        XCTAssertFalse(reopened.settings.updateUpToDate)
        s.owner?.updates?.cli?.checkedAt = 43
        s.owner?.updates?.cli?.check = .failed
        reopened.take(s)
        XCTAssertFalse(reopened.settings.updateUpToDate)
        s.owner?.updates?.cli?.check = .ok
        s.owner?.updates?.cli?.checkedAt = 42
        reopened.take(s)
        XCTAssertFalse(reopened.settings.updateUpToDate)
        s.owner?.updates?.cli?.checkedAt = 44
        reopened.take(s)
        XCTAssertTrue(reopened.settings.updateUpToDate)
        XCTAssertFalse(reopened.settings.updateCouldNotCheck)
    }

    func testWindowRetriesPublicationAndHonoursStarterBoundaryAndUnreadableRecords() async throws {
        let first = try window()
        checks.answer = { _ in UpdateWindowTests.upToDate() }
        var s = try XCTUnwrap(first.snapshot)
        let file = first.onboardingFile.appendingPathExtension("engine-check")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let starter = EngineChecks(paths: HostPaths(support: first.supportFolder))
        let boundary = try XCTUnwrap(starter.begin(s))
        s.failedEngineCheck = boundary
        first.take(s)
        first.startUpdates()
        try await settle { first.updateNotice != nil && !first.updateChecking }
        answer = .checkFailed
        first.checkForUpdates(explicit: true)
        try await settle { !first.updateChecking }
        try FileManager.default.removeItem(at: file)
        let cli: [String: Any] = ["check": "ok", "checked_at": boundary.requestedAt, "latest": NSNull(), "eligible": false]
        s.owner?.updates = OwnerUpdates.parse(["schema": 1, "managed": true, "cli": cli] as [String: Any])
        first.take(s)
        XCTAssertTrue(first.settings.updateCouldNotCheck)
        XCTAssertFalse(first.settings.updateUpToDate)
        let saved = try Data(contentsOf: file)
        XCTAssertFalse(saved.isEmpty)
        try Data("{".utf8).write(to: file)
        s.failedEngineCheck = nil
        // The reopened window knows the stored notice before its own check begins: wait for a newer one.
        let stored = try XCTUnwrap(first.updateNotice?.serial)
        let reopened = AppModel(outside: first.outside)
        reopened.background = .enabled
        reopened.take(s)
        reopened.startUpdates()
        try await settle { (reopened.updateNotice?.serial ?? 0) > stored && !reopened.updateChecking }
        XCTAssertTrue(reopened.settings.updateCouldNotCheck)
        XCTAssertFalse(reopened.settings.updateUpToDate)
        try saved.write(to: file)
        reopened.take(s)
        XCTAssertFalse(reopened.settings.updateUpToDate)
        s.owner?.updates?.cli?.checkedAt = boundary.requestedAt + 1
        s.engineCheckUnreadable = true
        reopened.take(s)
        XCTAssertFalse(reopened.settings.updateUpToDate)
        s.engineCheckUnreadable = false
        reopened.take(s)
        XCTAssertTrue(reopened.settings.updateUpToDate)
        s.failedEngineCheck = boundary
        reopened.take(s)
        XCTAssertFalse(reopened.settings.updateUpToDate)
    }

    func testActiveIntentSuppressesSuccessWithBothChecksCurrent() async throws {
        let m = try window()
        checks.answer = { _ in UpdateWindowTests.upToDate() }
        var s = try XCTUnwrap(m.snapshot)
        let cli: [String: Any] = ["check": "ok", "checked_at": 42, "latest": NSNull(), "eligible": false]
        var block: [String: Any] = ["schema": 1, "managed": true, "cli": cli]
        s.owner?.updates = OwnerUpdates.parse(block)
        m.take(s)
        m.startUpdates()
        try await settle { m.settings.updateUpToDate }
        for state in ["future", "wanted", "claimed", "authorized", "waiting", "failed"] {
            let step: [String: Any] = ["kind": "app", "state": state, "step_gen": 1]
            block["active"] = ["id": "joined", "steps": [step]] as [String: Any]
            s.owner?.updates = OwnerUpdates.parse(block)
            XCTAssertEqual(s.updates?.active?.steps.first?.state.rawValue, state == "future" ? "unknown" : state)
            m.take(s)
            XCTAssertFalse(m.settings.updateUpToDate, state)
        }
        let step: [String: Any] = ["kind": "cli", "state": "done", "outcome": "future"]
        block["active"] = ["id": "joined", "steps": [step], "outcome": "future"] as [String: Any]
        s.owner?.updates = OwnerUpdates.parse(block)
        XCTAssertEqual(s.updates?.active?.outcome, .failed)
        XCTAssertEqual(s.updates?.active?.steps.first?.outcome, .failed)
        m.take(s)
        XCTAssertFalse(m.settings.updateUpToDate)
        block["active"] = "unreadable"
        s.owner?.updates = OwnerUpdates.parse(block)
        m.take(s)
        XCTAssertFalse(m.settings.updateUpToDate)
        block["active"] = NSNull()
        s.owner?.updates = OwnerUpdates.parse(block)
        m.take(s)
        XCTAssertTrue(m.settings.updateUpToDate)
    }

    func testUnavailableCheckCannotClearExplicitEngineFailure() async throws {
        let m = try window()
        checks.answer = { _ in UpdateWindowTests.upToDate() }
        var s = try XCTUnwrap(m.snapshot)
        let cli: [String: Any] = ["check": "ok", "checked_at": 20, "eligible": false, "latest": NSNull()]
        s.owner?.updates = OwnerUpdates.parse(["schema": 1, "cli": cli] as [String: Any])
        m.take(s)
        m.startUpdates()
        try await settle { m.settings.updateUpToDate }
        answer = .checkFailed
        m.settings(.checkForUpdates)
        try await settle { !m.updateChecking }
        var unavailable = s
        unavailable.owner = nil
        m.take(unavailable)
        m.settings(.checkForUpdates)
        try await settle { !m.updateChecking }
        XCTAssertTrue(m.settings.updateCouldNotCheck)
        m.take(s)
        XCTAssertFalse(m.settings.updateUpToDate)
        XCTAssertTrue(m.settings.updateCouldNotCheck)
        XCTAssertEqual(sent, [.checkBoth])
    }

    func testConfirmedLocalClickChecksTheDisplayedDigest() async throws {
        let m = try window()
        var s = try XCTUnwrap(m.snapshot)
        s.ownerIsOwnChild = false
        m.take(s)
        m.startUpdates()
        try await settle { m.settings.updateOffered != nil }
        answer = .localConfirmed
        beforeReply = { [weak self] in XCTAssertEqual(self?.checks.bound.count, 1) }
        m.settings(.installUpdate(digest: UpdateWindowTests.digest, selection: m.settings.updateSelection))
        try await settle { !m.updateInstalling }
        XCTAssertEqual(sent, [.confirmLocalUpdate(route: .terminal)])
        XCTAssertEqual(checks.bound.last, UpdateWindowTests.digest)
    }

    func testOffRowCarriesTheDisplayedInstallation() async throws {
        let m = try window(off: true)
        m.snapshot?.installationID = "original"
        m.startUpdates()
        try await settle { m.settings.updateOffered != nil }
        let offer = try XCTUnwrap(m.updateNotice?.offerID)
        let displayed = try XCTUnwrap(m.face.updateAction)
        m.snapshot?.installationID = "replacement"
        answer = .offerChanged
        m.perform(displayed)
        try await settle { !m.updateInstalling }
        XCTAssertEqual(sent, [.deferEngine(generation: "none", offerID: offer, installationID: "original")])
        XCTAssertEqual(checks.bound.count, 1)
        XCTAssertEqual(m.updateAnswer, .offerChanged)
    }

    func testLocalClickRequiresFreshRouteAndUnreadableRecordsHideAction() async throws {
        let m = try window()
        var s = try XCTUnwrap(m.snapshot)
        s.owner?.capabilities = []
        m.take(s)
        m.startUpdates()
        try await settle { m.settings.updateOffered != nil }
        let selection = m.settings.updateSelection
        answer = .offerChanged
        m.settings(.installUpdate(digest: UpdateWindowTests.digest, selection: selection))
        try await settle { !m.updateInstalling }
        XCTAssertEqual(sent, [.confirmLocalUpdate(route: .legacy)])
        XCTAssertEqual(checks.bound.count, 1)
        XCTAssertEqual(m.settings.updateMessage, "Briglia's update changed. Look again.")
        s.owner = nil
        s.adoption = nil
        s.observed = false
        s.recordsReadable = false
        m.take(s)
        XCTAssertNil(m.face.updateAction)
        XCTAssertNil(m.settings.updateDigest)
        XCTAssertEqual(m.settings.updateSelection?.route, .unavailable)
        XCTAssertEqual(m.face.line, "Briglia could not read its own records.")
    }

    func testRowSendsDisplayedSelectionAndNoFallbackOnRefusal() async throws {
        let m = try window()
        m.startUpdates()
        try await settle { m.settings.updateOffered != nil }
        let id = try XCTUnwrap(m.updateNotice?.offerID)
        let displayed = try XCTUnwrap(m.face.updateAction)
        m.snapshot?.owner?.updates?.token = "new"
        m.snapshot?.owner?.updates?.generation = 5
        answer = .offerChanged
        m.perform(displayed)
        try await settle { !m.updateInstalling }
        XCTAssertEqual(sent, [.unifiedUpdate(token: "shown", generation: "4", offerID: id)])
        XCTAssertEqual(m.settings.updateMessage, "Briglia's update changed. Look again.")
        XCTAssertEqual(checks.bound.count, 1)
        let stale = UpdateSelection(snapshot: m.snapshot, enabled: true, offerID: "different")
        m.settings(.installUpdate(digest: UpdateWindowTests.digest, selection: stale))
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(m.updateAnswer, .offerChanged)
    }

    func testExplicitCheckOnlyAndEitherFailure() async throws {
        let m = try window()
        checks.answer = { _ in UpdateWindowTests.upToDate() }
        m.startUpdates()
        try await settle { m.updateNotice != nil && !m.updateChecking }
        XCTAssertTrue(sent.isEmpty)
        answer = .checkFailed
        m.settings(.checkForUpdates)
        try await settle { !m.updateChecking }
        XCTAssertEqual(sent, [.checkBoth])
        XCTAssertEqual(checks.bound.count, 2)
        XCTAssertTrue(m.settings.updateCouldNotCheck)
        XCTAssertEqual(m.l.checkFailed, "Couldn't check for updates.")
        answer = .checked
        checks.answer = { _ in UpdateCheckReport(outcome: .couldNotCheck(.network("offline")), clockBehind: false) }
        m.settings(.checkForUpdates)
        try await settle { !m.updateChecking }
        XCTAssertEqual(sent, [.checkBoth, .checkBoth])
        XCTAssertEqual(m.settings.update?.kind, .couldNotCheck)
        m.snapshot?.owner?.capabilities = []
        checks.answer = { _ in UpdateWindowTests.upToDate() }
        m.settings(.checkForUpdates)
        try await settle { !m.updateChecking }
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(checks.bound.count, 4)
        XCTAssertFalse(m.settings.updateCouldNotCheck)
    }
}

extension UnifiedWindowTests {
    func testSettlementSurvivesIdleOnlyForTheSameGenerationAndInstallation() throws {
        for changeGeneration in [true, false] {
            let m = try window()
            m.take(try engineSnapshot(m, state: "waiting"))
            XCTAssertEqual(m.face.updateAction, .update(.cancel(id: "shown-id")))
            var s = try engineSnapshot(m, state: "failed", outcome: "failed")
            XCTAssertNil(s.updates?.active)
            m.take(s)
            XCTAssertEqual(m.face.update?.button?.title, "Try again")
            s.owner?.updates?.active = nil
            m.take(s)
            m.take(s)
            XCTAssertEqual(m.face.update?.button?.title, "Try again")
            if changeGeneration { s.owner?.updates?.generation = 6 }
            else { s.adoption?.dataRoot += "/different" }
            m.take(s)
            XCTAssertEqual(m.face.update?.button?.title, "Update Briglia")
            XCTAssertEqual(m.face.update, m.settings.unified?.row(m.l))
        }
    }

    func testSettingsAndRowKeepFailedCheckEvidenceUntilANewerSuccess() throws {
        let m = try window()
        var s = try engineSnapshot(m)
        s.owner?.sequence = 85
        let checks = EngineChecks(paths: HostPaths(support: m.supportFolder))
        let failure = try XCTUnwrap(checks.begin(s))
        s.failedEngineCheck = failure
        s.owner?.updates?.cli?.checkedAt = failure.requestedAt
        m.take(s)
        XCTAssertEqual(m.face.update?.line, "Couldn't check for updates.")
        XCTAssertNil(m.face.updateAction)
        XCTAssertEqual(m.face.update, m.settings.unified?.row(m.l))
        s.owner?.updates?.cli?.checkedAt = failure.requestedAt + 1
        s.owner?.updates?.cli?.check = .failed
        m.take(s)
        XCTAssertEqual(m.face.update?.line, "Couldn't check for updates.")
        s.failedEngineCheck = nil
        s.owner?.updates?.cli?.check = .ok
        m.take(s)
        XCTAssertNil(m.face.update)
        XCTAssertNil(m.settings.unified?.row(m.l))
    }

    private func engineSnapshot(_ model: AppModel, state: String? = nil, outcome: String? = nil) throws -> Snapshot {
        var s = try XCTUnwrap(model.snapshot)
        s.owner?.sequence = 84
        s.owner?.version = "0.2.84"
        let latest: [String: Any] = ["version": "0.2.85", "sequence": 85, "security": "critical"]
        let cli: [String: Any] = ["check": "ok", "eligible": true, "checked_at": 42, "latest": latest]
        var block: [String: Any] = ["schema": 1, "managed": true, "generation": 4, "token": "shown", "cli": cli, "active": NSNull()]
        s.updateSettlement = nil
        if let state {
            var step = ["kind": "cli", "state": state]
            switch state {
            case "cancelled": step["outcome"] = "cancelled_user"
            case "failed": step["outcome"] = "offline"
            default: step["outcome"] = outcome
            }
            var item: [String: Any] = ["id": "shown-id", "steps": [step],
                                       "waiting_for": "free", "updated": Int(UpdateWindowTests.t0.timeIntervalSince1970)]
            if let outcome {
                item["outcome"] = state == "superseded" ? "failed" : outcome
                let a = try XCTUnwrap(s.adoption)
                s.updateSettlement = UpdateSettlement(executable: a.executable, dataRoot: a.dataRoot, generation: 4,
                                                      intent: try XCTUnwrap(OwnerUpdates.Intent.parse(item)))
            } else { block["active"] = item }
        }
        s.owner?.updates = OwnerUpdates.parse(block)
        return s
    }

    func testOrdinaryEngineOfferAndRetryUseTheDisplayedRequestFromEitherSurface() async throws {
        for fromCard in [false, true] {
            for retry in [false, true] {
                sent.removeAll()
                let m = try window()
                var s = try engineSnapshot(m, state: retry ? "failed" : nil, outcome: retry ? "failed" : nil)
                if retry { s.owner?.sequence = 85 }
                m.take(s)
                XCTAssertNil(s.engineSubmissionRefused)
                XCTAssertEqual(m.settings.version, "0.2.84")
                XCTAssertEqual(m.settings.engineCheckedAt, Date(timeIntervalSince1970: 42))
                let row = try XCTUnwrap(m.face.updateAction)
                let card = try XCTUnwrap(m.settings.unified?.row(m.l)?.button)
                XCTAssertEqual(row, .update(card.command))
                XCTAssertEqual(card.title, retry ? "Try again" : "Update Briglia")
                XCTAssertFalse(card.disabled)
                XCTAssertNil(m.question)
                s.owner?.updates?.token = "later"
                s.owner?.updates?.generation = 5
                // The retry in generation 5 must have its own settlement.
                if retry {
                    let old = try XCTUnwrap(s.updateSettlement)
                    var next = old.intent
                    next.id = "another-failure"
                    s.updateSettlement = UpdateSettlement(executable: old.executable, dataRoot: old.dataRoot,
                                                          generation: 5, intent: next)
                }
                m.take(s)
                XCTAssertEqual(m.settings.updateRow(m.l)?.button?.title, retry ? "Try again" : "Update Briglia")
                answer = .offerChanged
                if fromCard { m.settings(card.command.event) } else { m.perform(row) }
                XCTAssertTrue(m.updateInstalling)
                XCTAssertNil(m.face.updateAction)
                XCTAssertNil(m.settings.unified?.row(m.l)?.button)
                m.perform(row)
                m.settings(card.command.event)
                try await settle { !m.updateInstalling }
                XCTAssertEqual(sent, [.unifiedUpdate(token: "shown", generation: "4", offerID: nil)])
                XCTAssertEqual(m.face.update?.line, "Briglia's update changed. Look again.")
                XCTAssertEqual(m.face.update, m.settings.unified?.row(m.l))
                m.take(s)
                XCTAssertNotNil(m.face.updateAction)
                XCTAssertTrue(checks.bound.isEmpty)
            }
        }
    }

    func testCancelCapturesIDAndCannotRepeatOrCrossTheDecision() throws {
        let seed = try window()
        var outside = seed.outside
        var respond: ((HostReply?) -> Void)?
        outside.send = { [weak self] request, reply in
            self?.sent.append(request)
            respond = reply
        }
        let m = AppModel(outside: outside)
        m.background = .enabled
        m.lang = .en
        let waiting = try engineSnapshot(seed, state: "waiting")
        m.take(waiting)
        let displayed = try XCTUnwrap(m.face.updateAction)
        XCTAssertEqual(displayed, .update(.cancel(id: "shown-id")))
        m.take(try engineSnapshot(seed, state: "deciding"))
        m.perform(displayed)
        XCTAssertTrue(sent.isEmpty)
        var another = waiting
        another.owner?.updates?.active?.id = "replacement"
        m.take(another)
        m.perform(displayed)
        XCTAssertTrue(sent.isEmpty)
        m.take(waiting)
        let card = try XCTUnwrap(m.settings.unified?.row(m.l)?.button)
        XCTAssertEqual(displayed, .update(card.command))
        m.settings(card.command.event)
        XCTAssertEqual(m.face.update?.button?.disabled, true)
        XCTAssertEqual(m.settings.unified?.row(m.l)?.button?.disabled, true)
        m.perform(displayed)
        XCTAssertEqual(sent, [.cancelUpdate(id: "shown-id")])
        var reply = HostReply(code: "ok", snapshot: waiting)
        let cancelled = try engineSnapshot(seed, state: "cancelled", outcome: "cancelled")
        reply.update = .accepted(try XCTUnwrap(cancelled.settledUpdate))
        try XCTUnwrap(respond)(reply)
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: nil, selection: m.updateSelection)))
        XCTAssertEqual(m.settings.updateRow(m.l), m.face.update)
    }

    func testEngineAddedToTheSameAppOfferExplainsTheSecondPress() async throws {
        let m = try window()
        m.startUpdates()
        try await settle { m.settings.updateOffered != nil }
        let press = m.updateSelection
        let pending = try engineSnapshot(m, state: "checking")
        answer = .accepted(try XCTUnwrap(pending.updates?.active))
        _ = await m.installUpdate(UpdateWindowTests.digest, displayed: press).value
        var changed = try engineSnapshot(m, state: "superseded", outcome: "superseded")
        changed.owner?.updates?.token = "both"
        m.take(changed)
        m.take(changed)
        XCTAssertEqual(sent, [try XCTUnwrap(press.request)])
        XCTAssertEqual(m.face.update?.line, "There is a newer version. Click once more.")
        XCTAssertEqual(m.settings.updateRow(m.l), m.face.update)
        m.lang = .it
        XCTAssertEqual(m.face.update?.line, "È disponibile una versione più recente. Fai clic ancora una volta.")
        let again = try XCTUnwrap(m.face.updateAction)
        m.perform(again)
        try await settle { !m.updateInstalling }
        XCTAssertEqual(sent, [try XCTUnwrap(press.request), .unifiedUpdate(token: "both", generation: "4", offerID: press.offerID)])
    }

    func testPollAfterSupersededRestoresOfferAndFailedEvidenceBeatsDone() async throws {
        let m = try window()
        m.take(try engineSnapshot(m, state: "checking"))
        let changed = try engineSnapshot(m, state: "superseded", outcome: "superseded")
        m.take(changed)
        XCTAssertEqual(m.face.update?.line, "Briglia's update changed. Look again.")
        XCTAssertNil(m.face.updateAction)
        m.take(changed)
        XCTAssertEqual(m.face.update?.button?.title, "Update Briglia")
        m.take(try engineSnapshot(m, state: "installing"))
        var done = try engineSnapshot(m, state: "done", outcome: "done")
        done.owner?.sequence = 85
        done.engineCheckUnreadable = true
        m.take(done)
        XCTAssertEqual(m.face.update?.line, "Couldn't check for updates.")
        XCTAssertEqual(m.settings.unified?.row(m.l), m.face.update)
        done.engineCheckUnreadable = false
        m.take(done)
        XCTAssertNil(m.face.update, "no launch check yet")
        XCTAssertNil(m.settings.updateRow(m.l))
        checks.answer = { _ in UpdateWindowTests.upToDate() }
        m.startUpdates()
        try await settle { m.updateNotice != nil && !m.updateChecking }
        XCTAssertEqual(m.face.update?.line, "Briglia is up to date.")
        XCTAssertEqual(m.settings.updateRow(m.l), m.face.update)
        done.engineCheckUnreadable = true
        m.take(done)
        XCTAssertEqual(m.face.update?.line, "Couldn't check for updates.")
    }

    func testUnchangedCancelReplyOutlivesRepeatedAndOlderObservations() throws {
        for state in ["deciding", "authorized"] {
            let seed = try window()
            var waiting = try engineSnapshot(seed, state: "waiting")
            waiting.starter = "one"
            waiting.pass = 12
            var steps = [["kind": "cli", "state": state]]
            if state == "authorized" {
                waiting.owner?.updates?.active?.steps.append(.init(["kind": "app", "state": "wanted"]))
                steps = [["kind": "cli", "state": "done", "outcome": "done"], ["kind": "app", "state": state]]
            }
            let item: [String: Any] = ["id": "shown-id", "steps": steps, "updated": Int(UpdateWindowTests.t0.timeIntervalSince1970)]
            var outside = seed.outside
            outside.send = { [weak self, waiting] request, respond in
                self?.sent.append(request)
                var reply = HostReply(code: "ok", snapshot: waiting)
                reply.update = UpdateWire.answer(.success(["ok": true, "intent": item])).0
                respond(reply)
            }
            let m = AppModel(outside: outside)
            m.lang = .en
            m.background = .enabled
            m.take(waiting)
            let command = try XCTUnwrap(m.face.updateAction)
            m.perform(command)
            XCTAssertEqual(m.updateAnswer, .accepted(try XCTUnwrap(OwnerUpdates.Intent.parse(item))))
            for pass in [12, 11, 12] {
                waiting.pass = pass
                m.take(waiting)
                XCTAssertEqual(m.face.update?.line, "Updating Briglia…")
                XCTAssertNil(m.face.updateAction)
                XCTAssertEqual(m.settings.updateRow(m.l), m.face.update)
                m.perform(command)
            }
            waiting.pass = state == "deciding" ? 13 : 1
            if state == "authorized" { waiting.starter = "two" }
            waiting.owner?.updates?.active?.id = "next"
            m.take(waiting)
            XCTAssertEqual(m.face.updateAction, .update(.cancel(id: "next")))
            XCTAssertEqual(m.settings.updateRow(m.l), m.face.update)
        }
        XCTAssertEqual(sent, Array(repeating: .cancelUpdate(id: "shown-id"), count: 2))
    }

    func testCancelReplyPublishesIdleOrReplacementOnBothSurfaces() throws {
        for replacement in [false, true] {
            let seed = try window()
            var waiting = try engineSnapshot(seed, state: "waiting")
            waiting.starter = "one"
            waiting.pass = 12
            var fresh = try engineSnapshot(seed, state: replacement ? "waiting" : nil)
            fresh.starter = "one"
            fresh.pass = 13
            fresh.owner?.updates?.active?.id = "next"
            fresh.owner?.sequence = 85
            var outside = seed.outside
            outside.send = { [weak self, fresh] request, respond in
                self?.sent.append(request)
                var reply = HostReply(code: "error", snapshot: fresh)
                reply.update = .failed
                respond(reply)
            }
            let m = AppModel(outside: outside)
            m.lang = .en
            m.background = .enabled
            m.take(waiting)
            let old = try XCTUnwrap(m.face.updateAction)
            let card = try XCTUnwrap(m.settings.updateRow(m.l)?.button)
            XCTAssertEqual(card.command, .cancel(id: "shown-id"))
            m.perform(old)
            for observation: Snapshot? in [nil, waiting, fresh] {
                if let observation { m.take(observation) }
                XCTAssertEqual(m.face.updateAction, replacement ? .update(.cancel(id: "next")) : nil)
                XCTAssertEqual(m.settings.updateRow(m.l)?.button?.command, replacement ? .cancel(id: "next") : nil)
                XCTAssertEqual(m.face.update, m.settings.updateRow(m.l))
                m.perform(old)
                m.settings(card.command.event)
            }
        }
        XCTAssertEqual(sent, Array(repeating: .cancelUpdate(id: "shown-id"), count: 2))
    }

    func testOnlyMatchingDispatchOrStarterProgressTakesOverQueuedApp() throws {
        let m = try window()
        var s = try engineSnapshot(m, state: "waiting")
        let app: [String: Any] = ["kind": "app", "state": "wanted", "step_gen": 2]
        s.owner?.updates?.active?.steps.append(.init(app))
        var wanted = OwnerUpdates.Wanted(id: "other", stepGen: 2, offerID: "offer")
        s.owner?.updates?.appStepWanted = wanted
        m.take(s)
        XCTAssertEqual(m.face.updateAction, .update(.cancel(id: "shown-id")))
        wanted.id = "shown-id"
        s.owner?.updates?.appStepWanted = wanted
        m.take(s)
        XCTAssertEqual(m.face.update?.line, "Updating Briglia…")
        XCTAssertNil(m.face.updateAction)
        s.owner?.updates?.appStepWanted = nil
        s.appStepInProgress = wanted
        m.take(s)
        XCTAssertEqual(m.face.update?.line, "Updating Briglia…")
        XCTAssertNil(m.face.updateAction)
        s.appStepInProgress?.stepGen = 1
        m.take(s)
        XCTAssertEqual(m.face.updateAction, .update(.cancel(id: "shown-id")))
    }

    private func starter(for m: AppModel, outcome: String, id: String = "shown-id",
                         onGet: @escaping () -> Void = {}) -> HostUpdates {
        let paths = HostPaths(support: m.onboardingFile.deletingLastPathComponent().appendingPathComponent("host"))
        let host = HostUpdates(paths: paths, configured: { true })
        let now = Int(UpdateWindowTests.t0.timeIntervalSince1970)
        host.wallTime = { now }
        host.exchange = { body, _, _ in
            switch body["type"] as? String {
            case "upgrade_request":
                XCTAssertEqual(body["id"] as? String, id)
                let active: [String: Any] = ["id": id, "steps": [["kind": "cli", "state": "waiting"]],
                                             "waiting_for": "free", "updated": now]
                return .success(["ok": true, "intent": active])
            case "upgrade_cancel":
                if outcome == "done" { return .failure(.closed) }
                fallthrough
            case "upgrade_get":
                if body["type"] as? String == "upgrade_get" { onGet() }
                XCTAssertEqual(body["id"] as? String, id)
                XCTAssertEqual(body["generation"] as? Int, 4)
                let cancelled = outcome == "cancelled"
                var steps = [["kind": "cli", "state": cancelled ? "cancelled" : "done",
                              "outcome": cancelled ? "cancelled_user" : "done"]]
                if outcome == "partial" { steps.append(["kind": "app", "state": "superseded", "outcome": "superseded"]) }
                let result: [String: Any] = ["id": id, "outcome": outcome, "updated": now, "steps": steps]
                return .success(["ok": true, "intent": result])
            default: return .success(["ok": true])
            }
        }
        return host
    }

    private func publish(_ observation: Snapshot, from host: HostUpdates, to m: AppModel) throws {
        var s = observation
        let a = try XCTUnwrap(s.adoption)
        host.poll(&s, adoption: Adoption(executable: a.executable, dataRoot: a.dataRoot), leave: nil, limit: 1)
        m.take(s)
        XCTAssertEqual(m.face.update, m.settings.updateRow(m.l))
    }

    func testLostAdmissionReplyAndFailedCancelYieldToActiveThenConfirmedDone() async throws {
        for cancel in [false, true] {
            let seed = try window()
            var gets = 0
            let id = String(repeating: "a", count: 32)
            let host = starter(for: seed, outcome: "done", id: id) { gets += 1 }
            var idle = try engineSnapshot(seed)
            idle.owner?.updates?.upgradeToken = id
            var waiting = try engineSnapshot(seed, state: "waiting")
            waiting.owner?.updates?.active?.id = id
            waiting.starter = "one"
            waiting.pass = 1
            let a = try XCTUnwrap(idle.adoption)
            let adoption = Adoption(executable: a.executable, dataRoot: a.dataRoot)
            var outside = seed.outside
            outside.send = { [idle, waiting] request, reply in
                if cancel {
                    XCTAssertEqual(request, .cancelUpdate(id: id))
                    var response = HostReply(code: "error", snapshot: waiting)
                    response.update = host.cancel(id, snapshot: waiting, limit: 1)
                    XCTAssertEqual(response.update, .failed)
                    reply(response)
                } else {
                    XCTAssertEqual(request, .unifiedUpdate(token: "shown", generation: "4", offerID: nil))
                    let admission = host.request(idle, adoption: adoption, generation: "4", token: "shown", offerID: nil, limit: 1)
                    guard case .accepted = admission else { XCTFail("admission"); return reply(nil) }
                    reply(nil)
                }
            }
            let m = AppModel(outside: outside)
            m.lang = .en
            m.background = .enabled
            checks.answer = { _ in UpdateWindowTests.upToDate() }
            m.startUpdates()
            try await settle { m.updateNotice != nil && !m.updateChecking }
            try publish(cancel ? waiting : idle, from: host, to: m)
            m.perform(try XCTUnwrap(m.face.updateAction))
            try await settle { !m.updateInstalling }
            XCTAssertEqual(m.updateAnswer, .failed)
            if !cancel {
                m.take(idle)
                XCTAssertEqual(m.face.update?.button?.title, "Try again")
                XCTAssertEqual(m.face.update, m.settings.updateRow(m.l))
            }
            var installing = try engineSnapshot(m, state: "installing")
            installing.owner?.updates?.active?.id = id
            installing.starter = "one"
            installing.pass = 2
            try publish(installing, from: host, to: m)
            XCTAssertEqual(gets, 0)
            XCTAssertNil(m.updateAnswer)
            XCTAssertEqual(m.face.update?.line, "Updating Briglia…")
            idle.owner?.sequence = 85
            idle.starter = "one"
            idle.pass = 3
            try publish(idle, from: host, to: m)
            XCTAssertEqual(gets, 1)
            XCTAssertEqual(m.snapshot?.settledUpdate?.id, id)
            XCTAssertEqual(m.snapshot?.settledUpdate?.outcome, .done)
            XCTAssertEqual(m.face.update?.line, "Briglia is up to date.")
            XCTAssertNil(m.face.updateAction)
            idle.engineCheckUnreadable = true
            idle.pass = 4
            try publish(idle, from: host, to: m)
            XCTAssertEqual(m.face.update?.line, "Couldn't check for updates.")
        }
    }

    func testObservationBeforeAdmissionTimeoutStillWins() async throws {
        let seed = try window()
        var outside = seed.outside
        var timeout: ((HostReply?) -> Void)?
        outside.send = { _, reply in timeout = reply }
        let m = AppModel(outside: outside)
        m.background = .enabled
        m.lang = .en
        m.take(try engineSnapshot(seed))
        let request = m.installUpdate(nil)
        try await settle { timeout != nil }
        m.take(try engineSnapshot(seed, state: "waiting"))
        try XCTUnwrap(timeout)(nil)
        let result = await request.value
        XCTAssertEqual(result, .admission(.failed))
        XCTAssertNil(m.updateAnswer)
        XCTAssertEqual(m.face.updateAction, .update(.cancel(id: "shown-id")))
        XCTAssertEqual(m.face.update, m.settings.updateRow(m.l))
    }

    func testSupersededQueuedAppLeavesEngineVisibleUntilSettlement() throws {
        let m = try window()
        let host = starter(for: m, outcome: "partial")
        var s = try engineSnapshot(m, state: "waiting")
        s.owner?.updates?.active?.steps.append(.init(["kind": "app", "state": "wanted"]))
        try publish(s, from: host, to: m)
        let waiting = try XCTUnwrap(m.face.update)
        XCTAssertEqual(waiting.line, "The update will finish when \(m.name) is free.")
        XCTAssertEqual(waiting.button?.command, .cancel(id: "shown-id"))
        var engine = try XCTUnwrap(s.updates?.active?.steps.first)
        let queued = s
        let withdrawn = OwnerUpdates.Step(["kind": "app", "state": "superseded", "outcome": "superseded"])
        s.owner?.updates?.active?.steps = [engine, withdrawn]
        for _ in 0..<2 {
            try publish(s, from: host, to: m)
            XCTAssertEqual(m.face.update, waiting)
            XCTAssertEqual(m.snapshot?.updates?.active?.canCancel, true)
        }
        for state in [OwnerUpdates.State.checking, .accepted, .deciding, .installing] {
            engine.state = state
            s.owner?.updates?.active?.steps = [engine, withdrawn]
            s.owner?.updates?.active?.waitingFor = nil
            try publish(s, from: host, to: m)
            XCTAssertEqual(m.face.update?.line, "Updating Briglia…")
            let cancellable = state == .checking || state == .accepted
            XCTAssertEqual(m.face.updateAction, cancellable ? .update(.cancel(id: "shown-id")) : nil)
            XCTAssertEqual(m.snapshot?.updates?.active?.canCancel, cancellable)
        }
        let idle = try engineSnapshot(m)
        try publish(idle, from: host, to: m)
        XCTAssertEqual(m.snapshot?.settledUpdate?.outcome, .partial)
        XCTAssertEqual(m.face.update?.line, "Briglia's update changed. Look again.")
        XCTAssertNil(m.face.updateAction)
        try publish(idle, from: host, to: m)
        XCTAssertEqual(m.face.update?.button?.title, "Update Briglia")

        // Exercise the alternate ending in its own history, from the same queued work.
        let other = try window()
        let otherHost = starter(for: other, outcome: "cancelled")
        var interrupted = try engineSnapshot(other, state: "waiting")
        interrupted.owner?.updates?.active = queued.updates?.active
        try publish(interrupted, from: otherHost, to: other)
        let failed = OwnerUpdates.Step(["kind": "app", "state": "failed", "outcome": "host_gone"])
        interrupted.owner?.updates?.active?.steps[1] = failed
        try publish(interrupted, from: otherHost, to: other)
        XCTAssertEqual(other.snapshot?.updates?.active?.canCancel, true)
        XCTAssertEqual(other.face.update, waiting)
        XCTAssertEqual(other.settings.updateRow(other.l)?.button?.command, .cancel(id: "shown-id"))
        let answer = otherHost.cancel("shown-id", snapshot: interrupted, limit: 1)
        guard case .accepted(let result) = answer else { return XCTFail("cancel was not sent") }
        XCTAssertEqual(result.outcome, .cancelled)
    }

    func testCancelledSettlementAllowsCheckNowOfferOrFailureAndNewIntentAcrossRelaunch() async throws {
        for offer in [true, false] {
            let seed = try window()
            let host = starter(for: seed, outcome: "cancelled")
            let waiting = try engineSnapshot(seed, state: "waiting")
            let idle = try engineSnapshot(seed)
            var outside = seed.outside
            outside.send = { request, reply in
                var response = HostReply(code: "ok")
                if request == .cancelUpdate(id: "shown-id") {
                    response.update = host.cancel("shown-id", snapshot: waiting, limit: 1)
                } else {
                    XCTAssertEqual(request, .checkBoth)
                    response.update = .checked
                }
                reply(response)
            }
            let m = AppModel(outside: outside)
            m.lang = .en
            m.background = .enabled
            checks.answer = { _ in UpdateWindowTests.upToDate() }
            m.startUpdates()
            try await settle { m.updateNotice != nil && !m.updateChecking }
            try publish(waiting, from: host, to: m)
            m.perform(try XCTUnwrap(m.face.updateAction))
            XCTAssertEqual(m.face.updateAction, .update(.install(digest: nil, selection: m.updateSelection)))
            XCTAssertEqual(m.settings.updateRow(m.l), m.face.update)
            try publish(idle, from: host, to: m)
            XCTAssertEqual(m.snapshot?.settledUpdate?.outcome, .cancelled)
            XCTAssertEqual(m.face.updateAction, .update(.install(digest: nil, selection: m.updateSelection)))
            checks.answer = { _ in
                offer ? UpdateWindowTests.offer() :
                    UpdateCheckReport(outcome: .couldNotCheck(.network("offline")), clockBehind: false, checkedAt: UpdateWindowTests.t0)
            }
            m.settings(.checkForUpdates)
            try await settle { !m.updateChecking }
            func check(_ window: AppModel) {
                XCTAssertEqual(window.face.update, window.settings.updateRow(window.l))
                if offer {
                    XCTAssertEqual(window.face.update?.button?.command,
                                   .install(digest: UpdateWindowTests.digest, selection: window.updateSelection))
                } else {
                    // The engine's release was found before and stays; Settings says that this check failed.
                    XCTAssertEqual(window.face.updateAction, .update(.install(digest: nil, selection: window.updateSelection)))
                    let lines = SettingsView(state: window.settings, lang: .en).updateStatusLines.map(\.text)
                    XCTAssertEqual(lines.filter { $0 == "Couldn't check for updates." }.count, 1)
                }
            }
            check(m)
            let lastSerial = try XCTUnwrap(m.updateNotice?.serial)
            let reopened = AppModel(outside: outside)
            reopened.lang = .en
            reopened.background = .enabled
            let restarted = starter(for: reopened, outcome: "cancelled")
            try publish(idle, from: restarted, to: reopened)
            XCTAssertEqual(reopened.snapshot?.settledUpdate?.outcome, .cancelled)
            XCTAssertEqual(reopened.face.updateAction, .update(.install(digest: nil, selection: reopened.updateSelection)))
            reopened.startUpdates()
            try await settle { (reopened.updateNotice?.serial ?? 0) > lastSerial && !reopened.updateChecking }
            if offer { check(reopened) }
            else {
                XCTAssertEqual(reopened.face.updateAction, .update(.install(digest: nil, selection: reopened.updateSelection)))
                XCTAssertEqual(reopened.settings.updateRow(reopened.l), reopened.face.update)
            }
            var next = waiting
            next.owner?.updates?.active?.id = "next"
            try publish(next, from: restarted, to: reopened)
            XCTAssertEqual(reopened.face.updateAction, .update(.cancel(id: "next")))
        }
    }

    func testCancelledSettlementShowsCurrentAppAndEngineOffer() async throws {
        let seed = try window()
        let host = starter(for: seed, outcome: "cancelled")
        let pending = try engineSnapshot(seed, state: "pending_check")
        let waiting = try engineSnapshot(seed, state: "waiting")
        var outside = seed.outside
        outside.send = { request, reply in
            XCTAssertEqual(request, .cancelUpdate(id: "shown-id"))
            var response = HostReply(code: "ok", snapshot: waiting)
            response.update = host.cancel("shown-id", snapshot: waiting, limit: 1)
            reply(HostXPCCodec.decodeReply(HostXPCCodec.encode(response)))
        }
        let m = AppModel(outside: outside)
        m.lang = .en
        m.background = .enabled
        m.startUpdates()
        try await settle { m.updateNotice != nil && !m.updateChecking }
        try publish(pending, from: host, to: m)
        XCTAssertEqual(m.face.update?.line, "Checking for an update…")
        try publish(waiting, from: host, to: m)
        XCTAssertEqual(m.face.updateAction, .update(.cancel(id: "shown-id")))
        m.perform(try XCTUnwrap(m.face.updateAction))
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: UpdateWindowTests.digest, selection: m.updateSelection)))
        XCTAssertEqual(m.settings.updateRow(m.l), m.face.update)
        try publish(try engineSnapshot(seed), from: host, to: m)
        XCTAssertEqual(m.snapshot?.settledUpdate?.outcome, .cancelled)
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: UpdateWindowTests.digest, selection: m.updateSelection)))
        XCTAssertEqual(m.face.update?.button?.disabled, false)
    }

    /// One half of Check now fails: what the other half found stays offered, and Settings says once that a check failed.
    func testCheckNowPartialFailureKeepsTheOtherPartsOffer() async throws {
        for appFails in [true, false] {
            let seed = try window()
            let host = starter(for: seed, outcome: "cancelled")
            let waiting = try engineSnapshot(seed, state: "waiting")
            var idle = try engineSnapshot(seed)
            idle.starter = "one"
            idle.pass = 2
            let engineChecks = EngineChecks(paths: HostPaths(support: seed.supportFolder))
            let boundary = try XCTUnwrap(engineChecks.begin(idle))
            var outside = seed.outside
            outside.send = { request, reply in
                var response = HostReply(code: "ok", snapshot: waiting)
                if request == .cancelUpdate(id: "shown-id") {
                    response.update = host.cancel("shown-id", snapshot: waiting, limit: 1)
                } else {
                    XCTAssertEqual(request, .checkBoth)
                    var refreshed = idle
                    refreshed.pass = 3
                    refreshed.ownerObservedAt = boundary.monotonic + 1
                    refreshed.owner?.updates?.cli?.checkedAt = boundary.floor + 1
                    refreshed.owner?.updates?.cli?.check = appFails ? .ok : .failed
                    refreshed.engineCheckUnreadable = false
                    if appFails { XCTAssertTrue(boundary.succeeded(in: refreshed)) }
                    else { refreshed.failedEngineCheck = boundary }
                    refreshed.updateSettlement = host.settlement(in: refreshed, limit: 1)
                    response.snapshot = refreshed
                    response.update = appFails ? .checked : .checkFailed
                    response.code = appFails ? "ok" : "error"
                }
                reply(response)
            }
            let m = AppModel(outside: outside)
            m.lang = .en
            m.background = .enabled
            checks.answer = { _ in UpdateWindowTests.upToDate() }
            m.startUpdates()
            try await settle { m.updateNotice != nil && !m.updateChecking }
            try publish(waiting, from: host, to: m)
            m.perform(try XCTUnwrap(m.face.updateAction))
            try publish(idle, from: host, to: m)
            XCTAssertEqual(m.face.updateAction, .update(.install(digest: nil, selection: m.updateSelection)))
            checks.answer = { _ in
                appFails ? UpdateCheckReport(outcome: .couldNotCheck(.network("offline")), clockBehind: false,
                                              checkedAt: UpdateWindowTests.t0) : UpdateWindowTests.offer()
            }
            m.settings(.checkForUpdates)
            try await settle { !m.updateChecking }
            XCTAssertEqual(m.snapshot?.settledUpdate?.outcome, .cancelled)
            XCTAssertGreaterThan(try XCTUnwrap(m.snapshot?.updates?.cli?.checkedAt), boundary.floor)
            XCTAssertEqual(m.settings.update?.kind, appFails ? .couldNotCheck : .offer)
            XCTAssertEqual(m.face.update?.line, "A new version of Briglia is ready. It includes security fixes.")
            XCTAssertEqual(m.face.updateAction, .update(.install(digest: appFails ? nil : UpdateWindowTests.digest, selection: m.updateSelection)))
            XCTAssertEqual(m.settings.updateRow(m.l), m.face.update)
            let lines = SettingsView(state: m.settings, lang: .en).updateStatusLines.map(\.text)
            XCTAssertEqual(lines.filter { $0 == "Couldn't check for updates." }.count, 1)
        }
    }

    func testCancelledSettlementShowsCurrentEngineOfferWithoutACancellationLine() throws {
        let m = try window()
        let host = starter(for: m, outcome: "cancelled")
        try publish(try engineSnapshot(m, state: "waiting"), from: host, to: m)
        try publish(try engineSnapshot(m), from: host, to: m)
        XCTAssertEqual(m.snapshot?.settledUpdate?.outcome, .cancelled)
        XCTAssertEqual(m.face.update?.line, "A new version of Briglia is ready. It includes security fixes.")
        XCTAssertEqual(m.face.update?.button?.title, "Update Briglia")
        XCTAssertEqual(m.face.update?.button?.disabled, false)
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: nil, selection: m.updateSelection)))
        let lines = SettingsView(state: m.settings, lang: .en).updateStatusLines.map(\.text)
        XCTAssertFalse(lines.contains { $0.localizedCaseInsensitiveContains("cancelled") })
    }

    func testPartialFromGetSurvivesWindowAndStarterRelaunchUntilTheHour() throws {
        let m = try window()
        let clock = UpdateWindowTests.Clock()
        let paths = HostPaths(support: m.onboardingFile.deletingLastPathComponent())
        var s = try engineSnapshot(m, state: "waiting")
        s.owner?.updates?.active?.steps.append(.init(["kind": "app", "state": "wanted"]))
        let a = try XCTUnwrap(s.adoption)
        let result: [String: Any] = ["id": "shown-id", "outcome": "partial", "updated": Int(clock.now.timeIntervalSince1970),
                                     "steps": [["kind": "cli", "state": "done", "outcome": "done"],
                                               ["kind": "app", "state": "failed", "outcome": "host_gone"]]]
        var gets = 0
        func starter() -> HostUpdates {
            let host = HostUpdates(paths: paths, configured: { true })
            host.wallTime = { Int(clock.now.timeIntervalSince1970) }
            host.exchange = { body, _, _ in
                guard body["type"] as? String == "upgrade_get" else { return .success(["ok": true]) }
                gets += 1
                XCTAssertEqual(body["id"] as? String, "shown-id")
                XCTAssertEqual(body["generation"] as? Int, 4)
                return .success(["intent": result])
            }
            return host
        }
        func publish(_ host: HostUpdates, to window: AppModel) {
            host.poll(&s, adoption: Adoption(executable: a.executable, dataRoot: a.dataRoot), leave: nil, limit: 1)
            window.take(s)
            XCTAssertEqual(window.face.update, window.settings.updateRow(window.l))
        }
        let host = starter()
        publish(host, to: m)
        XCTAssertEqual(m.face.updateAction, .update(.cancel(id: "shown-id")))
        s = try engineSnapshot(m)
        s.owner?.sequence = 85
        publish(host, to: m)
        XCTAssertEqual(m.face.update?.line, "Briglia's engine was updated, but Briglia for Mac couldn't be.")
        XCTAssertEqual(m.face.update?.button?.title, "Try again")
        var outside = m.outside
        outside.now = { clock.now }
        for age in [3599, 3600] {
            clock.now = UpdateWindowTests.t0.addingTimeInterval(Double(age))
            let reopened = AppModel(outside: outside)
            reopened.lang = .en
            reopened.background = .enabled
            publish(starter(), to: reopened)
            XCTAssertEqual(reopened.face.update, age < 3600 ? m.face.update : nil)
        }
        XCTAssertEqual(gets, 1)
    }

    func testAdmissionOutlivesRepeatedIdlePassUntilNewObservation() async throws {
        let m = try window()
        var idle = try engineSnapshot(m)
        idle.starter = "starter"
        idle.pass = 5
        m.take(idle)
        answer = .accepted(try XCTUnwrap(try engineSnapshot(m, state: "waiting").updates?.active))
        m.perform(try XCTUnwrap(m.face.updateAction))
        try await settle { !m.updateInstalling }
        m.take(idle)
        XCTAssertEqual(m.face.updateAction, .update(.cancel(id: "shown-id")))
        var fresh = try engineSnapshot(m, state: "deciding")
        fresh.pass = 6
        m.take(fresh)
        XCTAssertNil(m.face.updateAction)
        XCTAssertEqual(m.face.update?.line, "Updating Briglia…")
    }

    func testSuccessNeedsReadableAppRecordsAndNoOutstandingTicket() async throws {
        let seed = try window()
        let readable = UpdateWindowTests.Switch(true)
        var outside = seed.outside
        let view = try XCTUnwrap(outside.updates?.view)
        outside.updates?.view = { readable.on ? view() : nil }
        let m = AppModel(outside: outside)
        m.lang = .en
        m.background = .enabled
        var done = try engineSnapshot(seed, state: "done", outcome: "done")
        done.owner?.sequence = 85
        m.take(done)
        checks.answer = { _ in UpdateWindowTests.upToDate() }
        checks.hold = true
        m.startUpdates()
        try await settle { self.checks.waiting == 1 }
        XCTAssertNil(m.settings.updateRow(m.l))
        XCTAssertNil(m.face.update)
        checks.release()
        try await settle { m.face.update?.line == "Briglia is up to date." }
        readable.on = false
        m.poll()
        try await settle { m.face.update == nil }
        XCTAssertNil(m.settings.updateRow(m.l))
        readable.on = true
        m.poll()
        try await settle { m.face.update?.line == "Briglia is up to date." }
        let root = seed.onboardingFile.deletingLastPathComponent()
        let records = UpdateRecordsFile(paths: HostPaths(support: root.appendingPathComponent("host")))
        XCTAssertNotNil(UpdateNoticeStore.ticket(records))
        m.poll()
        try await settle { m.face.update == nil }
        XCTAssertNil(m.settings.updateRow(m.l))
        XCTAssertNotNil(m.settings.update, "the older check is still described")
    }

    func testCardNeverPromotesAppOnlyOrUnknownEngineEvidenceToProductSuccess() async throws {
        let m = try window()
        _ = NSApplication.shared
        let reference = UpdateWindowTests.t0
        func card(_ state: SettingsState) -> SettingsView {
            var view = SettingsView(state: state, lang: .en)
            view.checkReference = reference
            return view
        }
        func assertStatus(_ status: [String], file: StaticString = #filePath, line: UInt = #line) {
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = Locale(identifier: "en")
            func checked(_ date: Date?) -> String {
                guard let date else { return "Not checked yet." }
                return "Last checked " + formatter.localizedString(for: date, relativeTo: reference)
            }
            let times = ["App · " + checked(m.settings.update?.checkedAt), "Engine · " + checked(m.settings.engineCheckedAt)]
            XCTAssertEqual(card(m.settings).updateStatusLines.map(\.text), status + times, file: file, line: line)
        }
        checks.answer = { _ in UpdateWindowTests.upToDate() }
        m.startUpdates()
        try await settle { m.updateNotice != nil && !m.updateChecking }
        var done = try engineSnapshot(m, state: "done", outcome: "done")
        done.owner?.sequence = 85
        m.take(done)
        XCTAssertEqual(m.settings.updateRow(m.l)?.line, "Briglia is up to date.")
        assertStatus(["Briglia is up to date."])
        let withSuccess = m.settings
        var idle = done
        idle.updateSettlement = nil
        m.take(idle)
        XCTAssertTrue(m.settings.updateUpToDate)
        XCTAssertNil(m.settings.updateRow(m.l))
        assertStatus([])
        // Also catch a fallback inserted directly in the card outside the list.
        func height(_ state: SettingsState) -> CGFloat {
            NSHostingView(rootView: card(state).updatesCard.frame(width: 460).fixedSize(horizontal: false, vertical: true)).fittingSize.height
        }
        var withoutFallback = m.settings
        withoutFallback.updateUpToDate = false
        XCTAssertGreaterThan(height(withSuccess), height(withoutFallback))
        XCTAssertEqual(height(m.settings), height(withoutFallback))
        var gated = done
        gated.owner?.sequence = 84
        gated.owner?.updates?.cli?.eligible = false
        m.take(gated)
        XCTAssertTrue(m.settings.needsNewerHost)
        XCTAssertNil(m.settings.updateRow(m.l))
        assertStatus([])
        for missingGeneration in [true, false] {
            var unknown = done
            if missingGeneration { unknown.owner?.updates?.generation = nil }
            else { unknown.owner?.updates?.activeUnreadable = true }
            m.take(unknown)
            XCTAssertEqual(m.settings.updateRow(m.l)?.line, "Couldn't check for updates.")
            XCTAssertEqual(m.face.update, m.settings.updateRow(m.l))
            assertStatus(["Couldn't check for updates."])
        }
        var legacy = done
        legacy.owner?.capabilities = []
        var terminal = done
        terminal.ownerIsOwnChild = false
        let off = try XCTUnwrap(try window(off: true).snapshot)
        for s in [legacy, terminal, off, done] {
            m.background = s == done ? .requiresApproval : .enabled
            m.take(s)
            XCTAssertNotEqual(m.settings.updateRow(m.l)?.line, "Briglia is up to date.")
            XCTAssertEqual(m.settings.updateRow(m.l), m.face.update)
            XCTAssertNil(m.settings.updateRow(m.l)?.button)
            if s == legacy {
                assertStatus(["Send /upgrade to \(m.name) to update Briglia's engine."])
            } else if s == terminal {
                assertStatus(["Briglia is running in Terminal. Update it there with /upgrade."])
            } else {
                assertStatus([])
            }
        }
    }
}
