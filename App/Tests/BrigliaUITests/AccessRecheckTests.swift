import XCTest
import os
@testable import BrigliaUI
@testable import HostKit

@MainActor
final class AccessRecheckTests: XCTestCase {
    /// Keep the starter's record separate from the window. Only a bound save changes it.
    @MainActor
    final class Starter {
        var record = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true, permissions: "partial")
        var answer: HostReply? = HostReply(code: "ok", probe: .init(state: .full, unavailable: []))
        var hold = false
        var held: ((HostReply?) -> Void)?
        var holdSave = false
        var heldSave: ((HostReply?) -> Void)?
        var probes = 0
        var saves: [HostRequest] = []
        var opened: [Opening] = []
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 100))

        func send(_ request: HostRequest, reply: @escaping (HostReply?) -> Void) {
            switch request {
            case .snapshot:
                reply(HostReply(code: "ok", snapshot: record))
            case .probeAccess:
                probes += 1
                if hold { held = reply } else { reply(answer) }
            case .setPermissionsFor(let value, let digest):
                saves.append(request)
                guard let adoption = record.adoption, digest == AdoptionDigest.of(adoption.executable) else {
                    return reply(HostReply(code: "refused", refusal: "stale", snapshot: record))
                }
                if holdSave { heldSave = reply; return }
                record.adoption?.permissionsPassed = value
                record.adoption?.unconfirmedPromotionFrom = nil
                reply(HostReply(code: "ok", snapshot: record))
            default:
                XCTFail("Unexpected request \(request)")
                reply(nil)
            }
        }

        func model() -> AppModel {
            let m = AppModel(outside: AppOutside(send: send, background: { .enabled },
                workspace: { [self] in opened.append($0); return true }, now: { [clock] in clock.withLock { $0 } }))
            m.onboarding.termsAccepted = Onboarding.termsVersion
            m.onboarding.warningAccepted = Onboarding.warningVersion
            m.onboarding.setupCompleted = true
            return m
        }

        func advance() { clock.withLock { $0.addTimeInterval(10) } }
    }

    func testOpeningBeforeTheFirstSnapshotPromotesPartialAndLessForTheShownInstall() throws {
        for saved in ["partial", "less"] {
            let s = Starter()
            s.record.adoption?.permissionsPassed = saved
            let target = try XCTUnwrap(s.record.adoption?.executable)
            let m = s.model()
            m.mainWindow(visible: true)
            m.take(nil)
            m.take(.empty(at: 0))
            XCTAssertEqual(s.probes, 0)
            m.poll()
            XCTAssertEqual(s.probes, 1)
            XCTAssertEqual(s.saves, [.setPermissionsFor("full", adoption: AdoptionDigest.of(target))])
            XCTAssertEqual(s.record.adoption?.permissionsPassed, "full")
            XCTAssertEqual(m.snapshot?.adoption?.permissionsPassed, "full")
            XCTAssertNil(m.face.banner)
            let reopened = s.model()
            reopened.poll()
            XCTAssertNil(reopened.face.banner)
        }
    }

    func testRecheckPromotesPartialWithoutAUserDatabase() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let child = home.appendingPathComponent("starter")
        let script = """
        #!/bin/sh
        [ "$1" = __probe ] || exit 9
        echo '{"database":2,"Mail":0,"Safari":0,"Messages":0}'
        """
        try script.write(to: child, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.path)

        let s = Starter()
        s.hold = true
        let target = try XCTUnwrap(s.record.adoption?.executable)
        let m = s.model()
        m.mainWindow(visible: true)
        m.poll()
        XCTAssertEqual(s.probes, 1)
        XCTAssertEqual(m.face.banner?.action, .giveAccess)
        XCTAssertEqual(s.record.adoption?.permissionsPassed, "partial")
        let reply = try XCTUnwrap(s.held)
        let report = AccessProbe.run(executable: child.path, home: home.path, environment: ["PATH": "/usr/bin:/bin"])
        reply(HostReply(code: "ok", probe: report))
        XCTAssertEqual(s.saves, [.setPermissionsFor("full", adoption: AdoptionDigest.of(target))])
        XCTAssertEqual(s.record.adoption?.permissionsPassed, "full")
        XCTAssertEqual(m.snapshot?.adoption?.permissionsPassed, "full")
        XCTAssertNil(m.face.banner)
        let reopened = s.model()
        reopened.poll()
        XCTAssertNil(reopened.face.banner)
    }

    func testNoAnswerUnreadableFailureAndNonFullReportsLeaveRecordAndBannerAlone() {
        let replies: [HostReply?] = [
            nil, HostReply(code: "ok"), HostReply(code: "error", probe: .init(state: .full, unavailable: [])),
            HostReply(code: "ok", probe: .init(state: .couldNotCheck, unavailable: [])),
            HostReply(code: "ok", probe: .init(state: .notDetected, unavailable: [])),
            HostReply(code: "ok", probe: .init(state: .partial, unavailable: ["Mail"]))
        ]
        for saved in ["partial", "less", "full"] {
            let s = Starter()
            s.record.adoption?.permissionsPassed = saved
            let m = s.model()
            m.poll()
            let banner = m.face.banner
            if saved != "full" { XCTAssertEqual(banner?.action, .giveAccess) }
            m.mainWindow(visible: true)
            for answer in replies {
                s.answer = answer
                s.advance()
                m.becameActive()
                m.poll()
                XCTAssertEqual(s.record.adoption?.permissionsPassed, saved)
                XCTAssertEqual(m.face.banner, banner)
            }
            XCTAssertEqual(s.probes, replies.count)
            XCTAssertTrue(s.saves.isEmpty)
        }
    }

    func testFailedSaveKeepsTheBannerUntilALaterActivationRetries() {
        let s = Starter()
        s.record = Screenshots.snap(view: "off", desired: "stopped", permissions: "less")
        s.holdSave = true
        let m = s.model()
        m.mainWindow(visible: true)
        m.poll()
        XCTAssertEqual(s.saves.count, 1)
        XCTAssertEqual(m.face.banner?.action, .giveAccess, "a passing probe is not a saved decision")
        s.heldSave?(HostReply(code: "error", refusal: "could_not_save", snapshot: s.record))
        XCTAssertEqual(s.record.adoption?.permissionsPassed, "less")
        XCTAssertEqual(m.face.banner?.action, .giveAccess)
        s.holdSave = false
        s.advance()
        m.poll()
        XCTAssertEqual(s.probes, 1, "polling alone never retries")
        m.becameActive()
        m.poll()
        XCTAssertEqual(s.probes, 2)
        XCTAssertEqual(s.saves.count, 2)
        XCTAssertEqual(s.record.adoption?.permissionsPassed, "full")
        XCTAssertNil(m.face.banner)
    }

    func testReadableFullAfterFailedSaveStillNeedsConfirmation() throws {
        let s = Starter()
        let target = try XCTUnwrap(s.record.adoption?.executable)
        s.holdSave = true
        let m = s.model()
        m.mainWindow(visible: true)
        m.poll()
        let first = try XCTUnwrap(s.heldSave)
        s.heldSave = nil

        // The rename succeeds. A poll sees the new record before the directory flush fails.
        s.record.adoption?.permissionsPassed = "full"
        m.poll()
        XCTAssertEqual(m.face.banner?.action, .giveAccess)
        first(HostReply(code: "error", refusal: "could_not_save", snapshot: s.record))
        s.advance()
        m.poll()
        XCTAssertEqual(m.face.banner?.action, .giveAccess)
        XCTAssertEqual(s.probes, 1)
        XCTAssertEqual(s.saves.count, 1)

        m.becameActive()
        m.poll()
        XCTAssertEqual(s.probes, 2)
        let save = HostRequest.setPermissionsFor("full", adoption: AdoptionDigest.of(target))
        XCTAssertEqual(s.saves, [save, save])
        let retry = try XCTUnwrap(s.heldSave)
        let confirmed = s.record
        s.record.adoption?.cliVersion = "0.2.80"
        m.poll()
        XCTAssertEqual(m.face.banner?.action, .giveAccess)
        retry(HostReply(code: "ok", snapshot: confirmed))
        XCTAssertNil(m.face.banner)
        XCTAssertEqual(m.settings.access, .full)
        XCTAssertEqual(m.snapshot?.adoption?.cliVersion, "0.2.80", "the newer poll still wins")
        s.advance()
        m.becameActive()
        m.poll()
        XCTAssertEqual(s.saves.count, 2)
    }

    func testRelaunchWithReadableFullRetriesTheFailedFlushOnActivation() throws {
        let s = Starter()
        let target = try XCTUnwrap(s.record.adoption?.executable)
        let save = HostRequest.setPermissionsFor("full", adoption: AdoptionDigest.of(target))
        s.holdSave = true
        do {
            let first = s.model()
            first.mainWindow(visible: true)
            first.poll()
            let failed = try XCTUnwrap(s.heldSave)
            s.heldSave = nil
            s.record.adoption?.permissionsPassed = "full"
            s.record.adoption?.unconfirmedPromotionFrom = "partial"
            failed(HostReply(code: "error", refusal: "could_not_save", snapshot: s.record))
            XCTAssertEqual(first.face.banner?.action, .giveAccess)
        }

        let reopened = s.model()
        reopened.poll()
        XCTAssertEqual(reopened.snapshot?.adoption?.permissionsPassed, "full")
        XCTAssertEqual(reopened.face.banner?.action, .giveAccess)
        s.advance()
        reopened.poll()
        XCTAssertEqual(s.probes, 1, "polls alone do not retry an inherited failure")
        XCTAssertEqual(s.saves, [save])
        reopened.becameActive()
        reopened.poll()
        XCTAssertEqual(s.probes, 2)
        XCTAssertEqual(s.saves, [save, save])
        XCTAssertEqual(reopened.face.banner?.action, .giveAccess)
        let retry = try XCTUnwrap(s.heldSave)
        s.record.adoption?.unconfirmedPromotionFrom = nil
        retry(HostReply(code: "ok", snapshot: s.record))
        XCTAssertNil(reopened.face.banner)
        s.advance()
        reopened.becameActive()
        reopened.poll()
        XCTAssertEqual(s.probes, 2)
        XCTAssertNil(reopened.face.banner)
    }

    func testGiveAccessReturnSurvivesImmediateClosureDuringTheRateLimit() throws {
        try XCTSkipIf(Flavor.isLab, "Lab builds refuse System Settings")
        let s = Starter()
        let full = s.answer
        s.answer = HostReply(code: "ok", probe: .init(state: .partial, unavailable: ["Mail"]))
        let m = s.model()
        m.mainWindow(visible: true)
        m.poll()
        XCTAssertEqual(s.probes, 1)
        XCTAssertEqual(m.face.banner?.action, .giveAccess)
        m.perform(.giveAccess)
        XCTAssertEqual(s.opened, [.link(BrigliaUI.Outside.fullDiskAccess)])
        s.answer = full
        m.becameActive()
        m.mainWindow(visible: false)
        m.poll()
        XCTAssertEqual(s.probes, 1, "the return still respects the rate limit")
        XCTAssertTrue(s.saves.isEmpty)
        s.advance()
        m.poll()
        XCTAssertEqual(s.probes, 2)
        XCTAssertEqual(s.saves.count, 1)
        XCTAssertNil(m.face.banner)
        s.advance()
        m.poll()
        XCTAssertEqual(s.probes, 2, "one return buys one check")
    }

    func testGiveAccessChecksOnReturnEvenWithTheMainWindowClosed() throws {
        try XCTSkipIf(Flavor.isLab, "Lab builds refuse System Settings")
        let s = Starter()
        let m = s.model()
        m.poll()
        m.perform(.giveAccess)
        XCTAssertEqual(s.opened, [.link(BrigliaUI.Outside.fullDiskAccess)])
        m.poll()
        XCTAssertEqual(s.probes, 0)
        m.becameActive()
        m.poll()
        XCTAssertEqual(s.probes, 1)
        XCTAssertNil(m.face.banner)
        s.advance()
        m.becameActive()
        m.poll()
        XCTAssertEqual(s.probes, 1)
    }

    func testSettingsAloneRetriesAFailedSaveOnTheNextActivation() throws {
        try XCTSkipIf(Flavor.isLab, "Lab builds refuse System Settings")
        let s = Starter()
        s.holdSave = true
        let m = s.model()
        m.poll()
        m.settings(.openPrivacySettings)
        m.becameActive()
        m.poll()
        let first = try XCTUnwrap(s.heldSave)
        first(HostReply(code: "error", refusal: "could_not_save", snapshot: s.record))
        s.holdSave = false
        s.advance()
        m.poll()
        XCTAssertEqual(m.face.banner?.action, .giveAccess)
        XCTAssertEqual(s.probes, 1)
        XCTAssertEqual(s.saves.count, 1)
        m.becameActive()
        m.poll()
        XCTAssertEqual(s.probes, 2)
        XCTAssertEqual(s.saves.count, 2)
        XCTAssertEqual(s.record.adoption?.permissionsPassed, "full")
        XCTAssertNil(m.face.banner)
        s.advance()
        m.becameActive()
        m.poll()
        XCTAssertEqual(s.probes, 2, "a successful retry ends Settings-only checks")
    }

    func testSettingsRetryDoesNotFollowAChangedInstallation() throws {
        try XCTSkipIf(Flavor.isLab, "Lab builds refuse System Settings")
        let s = Starter()
        s.holdSave = true
        let m = s.model()
        m.poll()
        m.settings(.openPrivacySettings)
        m.becameActive()
        m.poll()
        let first = try XCTUnwrap(s.heldSave)
        first(HostReply(code: "error", refusal: "could_not_save", snapshot: s.record))
        s.advance()
        m.becameActive()
        s.record.adoption?.dataRoot = "/another/root"
        m.poll()
        s.advance()
        m.becameActive()
        m.poll()
        XCTAssertEqual(s.probes, 1)
        XCTAssertEqual(s.saves.count, 1)
    }

    func testLaterNegativeReportsRefreshLiveAccessAndDocumentsWithoutDowngradingFull() {
        for state in [AccessProbe.State.partial, .notDetected] {
            let s = Starter()
            s.record.owner = Screenshots.owner(landing: "not_allowed")
            let m = s.model()
            m.mainWindow(visible: true)
            m.poll()
            XCTAssertTrue(m.fullAccess)
            XCTAssertEqual(m.settings.access, .full)
            XCTAssertNil(m.face.banner)

            s.answer = HostReply(code: "ok", probe: .init(state: .couldNotCheck, unavailable: []))
            s.advance()
            m.becameActive()
            m.poll()
            XCTAssertTrue(m.fullAccess)

            s.answer = HostReply(code: "ok", probe: .init(state: state, unavailable: ["Mail"]))
            s.advance()
            m.becameActive()
            m.poll()
            XCTAssertFalse(m.fullAccess)
            XCTAssertEqual(m.settings.access, state)
            XCTAssertEqual(m.settings.unavailable, ["Mail"])
            XCTAssertEqual(m.face.banner?.action, .openDocumentsSettings)
            XCTAssertEqual(s.saves.count, 1)
            XCTAssertEqual(s.record.adoption?.permissionsPassed, "full")
            XCTAssertEqual(m.snapshot?.adoption?.permissionsPassed, "full")
        }
    }

    func testReturnDuringAProbeWaitsForItAndStillGetsAFreshCheck() {
        let s = Starter()
        s.hold = true
        let m = s.model()
        m.mainWindow(visible: true)
        m.becameActive()
        m.poll()
        m.perform(.giveAccess)
        m.becameActive()
        s.advance()
        m.poll()
        XCTAssertEqual(s.probes, 1)
        s.hold = false
        s.held?(nil)
        m.poll()
        XCTAssertEqual(s.probes, 2)
        XCTAssertNil(m.face.banner)
    }

    func testRapidActivationsCoalesceAndFullIsNeverRewritten() {
        let s = Starter()
        s.record.adoption?.permissionsPassed = "full"
        let m = s.model()
        m.mainWindow(visible: true)
        m.poll()
        for _ in 0..<5 {
            m.becameActive()
            m.poll()
        }
        XCTAssertEqual(s.probes, 1)
        s.advance()
        m.poll()
        s.advance()
        m.poll()
        XCTAssertEqual(s.probes, 2)
        XCTAssertTrue(s.saves.isEmpty)
    }

    func testSetupAndUnownedOrUnknownInstallationsDoNotRecheck() {
        let s = Starter()
        let m = s.model()
        m.onboarding.setupCompleted = false
        m.mainWindow(visible: true)
        m.perform(.giveAccess)
        m.becameActive()
        m.poll()
        XCTAssertEqual(s.probes, 0)
        m.onboarding.setupCompleted = true
        m.poll()
        XCTAssertEqual(s.probes, 0, "setup did not queue a check")
        let original = s.record
        let changes: [(inout Snapshot) -> Void] = [
            { $0.adoption = nil }, { $0.adoption?.permissionsPassed = nil }, { $0.adoption?.hostedConsent = false },
            { $0.recordsReadable = false }, { $0.observed = false },
            { $0.owner = Screenshots.owner(kind: "terminal_chat"); $0.ownerIsOwnChild = false },
            { $0.owner = nil; $0.ownerIsOwnChild = false; $0.leaseHeld = true }
        ]
        for change in changes {
            s.record = original
            change(&s.record)
            s.advance()
            m.becameActive()
            m.poll()
        }
        XCTAssertEqual(s.probes, 0)
        XCTAssertTrue(s.saves.isEmpty)
    }

    func testDelayedFullDoesNotFollowAChangedAdoptionOrAReopenedSetup() {
        let changes: [(AppModel, Starter) -> Void] = [
            { m, _ in m.onboarding.setupCompleted = false },
            { _, s in s.record.adoption?.executable = "/another/briglia" },
            { _, s in s.record.adoption?.dataRoot = "/another/root" },
            { _, s in s.record.ownerIsOwnChild = false }
        ]
        for change in changes {
            let s = Starter()
            s.hold = true
            let m = s.model()
            m.mainWindow(visible: true)
            m.poll()
            XCTAssertEqual(s.probes, 1)
            change(m, s)
            m.poll()
            s.held?(s.answer)
            XCTAssertTrue(s.saves.isEmpty)
            XCTAssertEqual(s.record.adoption?.permissionsPassed, "partial")
        }
    }
}
