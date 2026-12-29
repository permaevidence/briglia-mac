import XCTest
@testable import BrigliaUI
@testable import HostKit

/// Beta B design §8.3 "Recorded notices" and §8.5, in the window: the update row, the stored notice, [Later]
/// on the notice it was about, [Update] bound to its release, results published in the order checks began, the floor,
/// and Settings' Updates card. The records are the real ones in a private folder; the checks are made up. Nothing here
/// reaches the network, and none of the update work may run on the main thread.
@MainActor
final class UpdateWindowTests: XCTestCase {
    /// The checks, made up: what each answers and what each was bound to, plain checks held until released, and where
    /// every check and every records access ran.
    final class Checks: @unchecked Sendable {
        private let lock = NSLock()
        private var _bound: [String?] = []
        private var held: [CheckedContinuation<Void, Never>] = []
        private var _hold = false
        private var _answer: @Sendable (String?) -> UpdateCheckReport = { _ in
            UpdateCheckReport(outcome: .upToDate, clockBehind: false, checkedAt: UpdateWindowTests.t0)
        }
        private var _offMain: [Bool] = []

        var answer: @Sendable (String?) -> UpdateCheckReport {
            get { lock.lock(); defer { lock.unlock() }; return _answer }
            set { lock.lock(); _answer = newValue; lock.unlock() }
        }
        var bound: [String?] { lock.lock(); defer { lock.unlock() }; return _bound }
        var hold: Bool { get { lock.lock(); defer { lock.unlock() }; return _hold } set { lock.lock(); _hold = newValue; lock.unlock() } }
        var waiting: Int { lock.lock(); defer { lock.unlock() }; return held.count }
        /// Every check and every records access so far ran off the main thread.
        var allOffMain: Bool { lock.lock(); defer { lock.unlock() }; return !_offMain.isEmpty && _offMain.allSatisfy { $0 } }

        /// Where a check or an access runs (kept out of async code, where `Thread.isMainThread` is not to be used).
        func noteIO() {
            let off = !Thread.isMainThread
            lock.lock(); _offMain.append(off); lock.unlock()
        }

        func check(_ b: String?) async -> UpdateCheckReport {
            noteIO()
            if begin(b) { await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in park(c) } }
            return answer(b)
        }

        /// Notes the check; a plain one waits while `hold` is set.
        private func begin(_ b: String?) -> Bool { lock.lock(); defer { lock.unlock() }; _bound.append(b); return _hold && b == nil }
        private func park(_ c: CheckedContinuation<Void, Never>) { lock.lock(); held.append(c); lock.unlock() }
        func release() { lock.lock(); let all = held; held = []; _hold = false; lock.unlock(); all.forEach { $0.resume() } }
    }

    /// Staging, made up: what each [Update] staged, and what it answers (by default a staged copy in a folder of the
    /// world's, which the window must remove).
    final class Stages: @unchecked Sendable {
        private let lock = NSLock()
        private var _staged: [AppManifest] = []
        private var _failure: UpdateStageFailure?
        private var _cleanUps = 0
        let folder: URL
        init(folder: URL) { self.folder = folder }
        var staged: [AppManifest] { lock.lock(); defer { lock.unlock() }; return _staged }
        var failure: UpdateStageFailure? { get { lock.lock(); defer { lock.unlock() }; return _failure } set { lock.lock(); _failure = newValue; lock.unlock() } }
        var cleanUps: Int { lock.lock(); defer { lock.unlock() }; return _cleanUps }
        func cleanUp() { lock.lock(); _cleanUps += 1; lock.unlock() }
        func stage(_ m: AppManifest) -> Result<StagedUpdate, UpdateStageFailure> {
            lock.lock(); _staged.append(m); let failure = _failure; lock.unlock()
            if let failure { return .failure(failure) }
            let app = folder.appendingPathComponent("unpacked/Briglia.app")
            try? FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            return .success(StagedUpdate(staging: UpdateStaging(standIn: folder), app: app, manifest: m))
        }
    }

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t = UpdateWindowTests.t0
        var now: Date { get { lock.lock(); defer { lock.unlock() }; return t } set { lock.lock(); t = newValue; lock.unlock() } }
    }

    final class Switch: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool
        init(_ value: Bool = false) { self.value = value }
        var on: Bool { get { lock.lock(); defer { lock.unlock() }; return value } set { lock.lock(); value = newValue; lock.unlock() } }
    }

    nonisolated static let t0 = Date(timeIntervalSince1970: 1_796_650_000)
    nonisolated static let digest = String(repeating: "d", count: 64)

    nonisolated static func offer(_ version: String = "1.0.2", sequence: Int = 2, digest: String = UpdateWindowTests.digest,
                                  at: Date = UpdateWindowTests.t0) -> UpdateCheckReport {
        let artifact = AppManifest.Artifact(url: URL(string: "https://github.com/permaevidence/briglia-mac/releases/download/v\(version)/Briglia-\(version).zip")!,
                                            sha256: String(repeating: "a", count: 64), size: 1)
        let m = AppManifest(sequence: sequence, version: version, published: Date(timeIntervalSince1970: 0), expires: Date(timeIntervalSince1970: 1e10),
                            zip: artifact, dmg: artifact, teamID: "D3NH2BPWCU", bundleID: "com.permaevidence.briglia.mac",
                            starterID: "com.permaevidence.briglia.mac.host", appCDHash: String(repeating: "1", count: 40),
                            starterCDHash: String(repeating: "2", count: 40), minMacOS: MacOSVersion(major: 14, minor: 0, patch: 0), hostAPI: 1, digest: digest)
        return UpdateCheckReport(outcome: .offer(UpdateOffer(product: "briglia-mac", manifest: m, stateSequence: 5, eligibleAt: Date(timeIntervalSince1970: 0),
                                                             checkedAt: at, decideBefore: 1e12)), clockBehind: false, checkedAt: at)
    }

    nonisolated static func upToDate(at: Date = UpdateWindowTests.t0) -> UpdateCheckReport {
        UpdateCheckReport(outcome: .upToDate, clockBehind: false, checkedAt: at)
    }

    struct World {
        let model: AppModel
        let paths: HostPaths
        let records: UpdateRecordsFile
        let checks: Checks
        let clock: Clock
        let stages: Stages

        /// The notice as stored in the records now.
        var stored: UpdateNotice? { UpdateNoticeStore.view(records)?.notice }
    }

    /// A window over the real records in a private folder, with made-up checks. Every check and every records access is
    /// noted with the thread it ran on.
    func world(noteRunning: (@Sendable () -> UpdateView?)? = nil, outside: AppOutside = AppOutside(),
               change: (inout AppUpdates) -> Void = { _ in }) -> World {
        let folder = Self.realTemporaryDirectory().appendingPathComponent("briglia-update-window-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let paths = HostPaths(support: folder)
        let records = UpdateRecordsFile(paths: paths)
        let checks = Checks()
        let clock = Clock()
        let stages = Stages(folder: folder.appendingPathComponent("staging"))
        let note: @Sendable () -> UpdateView? = noteRunning ?? {
            records.update { r -> UpdateView in
                r.releaseFloor = max(r.releaseFloor, Flavor.releaseSequence)
                return UpdateView(notice: r.notice, floor: r.releaseFloor, checkSerial: r.checkSerial)
            }
        }
        var u = AppUpdates.store(records: records, noteRunning: { checks.noteIO(); return note() }, check: { await checks.check($0) })
        let view = u.view, ticket = u.ticket, publish = u.publish, later = u.later
        u.view = { checks.noteIO(); return view() }
        u.ticket = { checks.noteIO(); return ticket() }
        u.publish = { checks.noteIO(); return publish($0) }
        u.later = { checks.noteIO(); return later($0) }
        u.stage = { m in checks.noteIO(); return stages.stage(m) }
        u.paths = paths
        u.installed = folder.appendingPathComponent("Installed/Briglia.app")
        u.monotonic = { clock.now.timeIntervalSince(Self.t0) }
        u.finalCheck = { digest, _ in await checks.check(digest) }
        u.cleanUp = { checks.noteIO(); stages.cleanUp() }
        u.discard = { staged in try? FileManager.default.removeItem(at: staged.folder); return true }
        change(&u)
        var o = outside
        o.onboardingFile = folder.appendingPathComponent("onboarding.json")
        o.updates = u
        o.now = { clock.now }
        return World(model: AppModel(outside: o), paths: paths, records: records, checks: checks, clock: clock, stages: stages)
    }

    func settle(_ condition: @escaping () -> Bool) async throws {
        var tries = 0
        while !condition(), tries < 3000 {
            tries += 1
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Another check (the starter's), begun now and published now.
    @discardableResult
    func publishElsewhere(_ w: World, _ report: UpdateCheckReport) -> UpdateNotice {
        let serial = UpdateNoticeStore.ticket(w.records)!
        let n = UpdateNotice(report, serial: serial)
        var expected = n
        // Preserve the full-value assertion when this check confirms an earlier digest.
        if n.kind == .offer, let old = w.stored, n.digest == old.digest, let existing = old.offerID {
            expected.offerID = existing
        }
        if case .published(let v) = UpdateNoticeStore.publish(n, w.records) { XCTAssertEqual(v.notice, expected) } else { XCTFail("not published") }
        return expected
    }

    /// A window whose launch check has offered release 1.0.2.
    func offering(_ w: World) async throws -> AppModel {
        w.checks.answer = { _ in Self.offer() }
        let m = w.model
        m.startUpdates()
        try await settle { m.face.updateAction != nil }
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: Self.digest, selection: m.updateSelection)))
        return m
    }

    // MARK: the face

    func testTheRowOffersOnlyACurrentRelease() {
        let s = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)
        let selection = UpdateSelection(snapshot: s, enabled: false, offerID: "1.0.2")
        var input = WindowInput(snapshot: s)
        input.update = UnifiedUpdate(selection: selection, digest: Self.digest, now: s.at)
        let shown = WindowModel.face(input, lang: .en)
        XCTAssertEqual(shown.update?.line, "A new version of Briglia is ready.")
        XCTAssertEqual(shown.updateAction, .update(.install(digest: Self.digest, selection: selection)))
        let none = WindowModel.face(WindowInput(snapshot: s), lang: .en)
        XCTAssertNil(none.update)
        XCTAssertNil(none.updateAction)
        XCTAssertEqual(WindowModel.face(input, lang: .it).update?.line, "È pronta una nuova versione di Briglia.")
        input.leave = LeaveFace(phase: .stopping)
        let leaving = WindowModel.face(input, lang: .en)
        XCTAssertNil(leaving.updateAction, "not while the app is being left")
        XCTAssertNil(leaving.update)
        var card = SettingsState(pane: .general, name: "Bree")
        card.unified = input.update
        XCTAssertEqual(card.updateRow(L(.en)), shown.update)
        card.leaving = "stopping"
        XCTAssertNil(card.updateRow(L(.en))?.line)
        XCTAssertNil(card.updateRow(L(.en))?.button?.command)
    }

    // MARK: the launch check and the row

    /// A day after the check both buttons expire. No check work runs on the main thread.
    func testTheLaunchCheckIsPublishedAndBothButtonsExpire() async throws {
        let w = world()
        let m = try await offering(w)
        XCTAssertEqual(w.checks.bound, [nil], "one plain check at launch")
        XCTAssertEqual(w.stored?.digest, Self.digest, "published for the starter to see")
        let displayed = try XCTUnwrap(m.face.updateAction)
        XCTAssertEqual(displayed, .update(.install(digest: Self.digest, selection: m.updateSelection)))
        XCTAssertNil(m.question)
        let later = Self.t0.addingTimeInterval(UpdateNotice.offerLifetime)
        w.checks.answer = { _ in Self.upToDate(at: later) }
        w.clock.now = later
        m.poll()
        XCTAssertNil(m.face.updateAction)
        XCTAssertNil(m.settings.unified?.row(m.l)?.button, "neither button outlives its offer")
        m.perform(displayed)
        XCTAssertFalse(m.updateInstalling)
        XCTAssertNil(m.question)
        try await settle { w.checks.bound.count == 2 && m.updateNotice?.kind == .upToDate }
        XCTAssertEqual(m.updateNotice?.kind, .upToDate)
        XCTAssertTrue(w.checks.allOffMain, "every check and every records access runs off the main thread")
    }

    /// A later check by the starter withdraws both buttons.
    func testALaterCheckThatNoLongerOffersRemovesBothButtons() async throws {
        let w = world()
        let m = try await offering(w)
        XCTAssertNotNil(m.face.updateAction)
        XCTAssertNotNil(m.settings.unified?.row(m.l)?.button)
        publishElsewhere(w, UpdateCheckReport(outcome: .couldNotCheck(.notEligible("withdrawn")), clockBehind: false, checkedAt: Self.t0))
        m.poll()
        try await settle { m.updateNotice?.kind == .couldNotCheck }
        XCTAssertNil(m.question)
        XCTAssertNil(m.settings.unified?.row(m.l)?.button)
        XCTAssertNil(m.face.updateAction)
    }

    func checkCardOffer(_ m: AppModel, visible: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let card = m.settings.updateRow(m.l)
        let ready = m.l("A new version of Briglia is ready.", "È pronta una nuova versione di Briglia.")
        XCTAssertEqual(card?.line, visible ? ready : nil, file: file, line: line)
        XCTAssertEqual(card?.button?.command, visible ? .install(digest: Self.digest, selection: m.updateSelection) : nil,
                       file: file, line: line)
    }

    /// Round 1, finding 3, and round 2, finding 1: [Later] hides the release everywhere (the row and Settings) until a
    /// later check, and applies to the notice it was about only.
    func testLaterHidesThatNoticeEverywhereUntilALaterCheckAndNoOther() async throws {
        let w = world()
        let m = try await offering(w)
        let first = m.updateNotice!.serial
        m.updateLater(serial: first)
        XCTAssertNil(m.face.updateAction)
        XCTAssertNil(m.settings.updateOffered, "Settings offers it no more than the footer does")
        checkCardOffer(m, visible: false)
        try await settle { w.stored?.later == true && m.updateNotice?.later == true }
        XCTAssertEqual(w.stored?.later, true)
        XCTAssertEqual(m.updateNotice?.later, true)
        XCTAssertNil(m.settings.updateOffered)
        XCTAssertEqual(m.settings.update?.kind, .offer, "Settings still says what the last check found")
        checkCardOffer(m, visible: false)
        // A later check offers it again.
        m.checkForUpdates()
        try await settle { m.face.updateAction != nil }
        XCTAssertNotEqual(m.updateNotice?.serial, first)
        XCTAssertEqual(m.settings.updateOffered, "1.0.2")
        checkCardOffer(m, visible: true)
        // A [Later] about the first notice, arriving once the later one is shown: the later one stays offered.
        m.updateLater(serial: first)
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: Self.digest, selection: m.updateSelection)))
        checkCardOffer(m, visible: true)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: Self.digest, selection: m.updateSelection)))
        checkCardOffer(m, visible: true)
        XCTAssertEqual(w.stored?.later, false)
        XCTAssertTrue(w.checks.allOffMain)
    }

    /// Round 1, finding 3: a [Later] that cannot be saved keeps the release hidden while the records are looked at again,
    /// and is saved once saving works.
    func testALaterThatCouldNotBeSavedKeepsTheReleaseHiddenAndIsSavedAgain() async throws {
        let saving = Switch()
        let w = world { u in
            let later = u.later
            u.later = { s in saving.on ? later(s) : .failed }
        }
        let m = try await offering(w)
        m.updateLater(serial: try XCTUnwrap(m.updateNotice?.serial))
        XCTAssertNil(m.face.updateAction)
        checkCardOffer(m, visible: false)
        for _ in 0 ..< 5 {
            m.poll()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(w.stored?.later, false, "not saved yet")
        XCTAssertNil(m.face.updateAction, "the stored copy, without the Later, does not bring it back")
        XCTAssertNil(m.settings.updateOffered)
        checkCardOffer(m, visible: false)
        saving.on = true
        try await settle { m.poll(); return w.stored?.later == true }
        XCTAssertEqual(w.stored?.later, true, "saved again from the poll")
        XCTAssertNil(m.face.updateAction)
        checkCardOffer(m, visible: false)
        XCTAssertTrue(w.checks.allOffMain)
    }

    /// Round 1, finding 2: an [Update] whose bound check finds the release no longer current withdraws the offer at once,
    /// before the plain check that follows has answered.
    func testABoundCheckThatFailsWithdrawsTheOfferAtOnce() async throws {
        let w = world()
        let m = try await offering(w)
        w.checks.answer = { b in b == nil ? Self.upToDate() : UpdateCheckReport(outcome: .couldNotCheck(.notCurrent), clockBehind: false, checkedAt: Self.t0) }
        w.checks.hold = true                             // the plain check that follows waits
        m.perform(try XCTUnwrap(m.face.updateAction))
        try await settle { w.checks.waiting == 1 }
        XCTAssertEqual(w.checks.bound, [nil, Self.digest, nil])
        XCTAssertEqual(m.updateNotice?.kind, .couldNotCheck)
        XCTAssertNil(m.face.updateAction)
        XCTAssertNotEqual(w.stored?.kind, .offer, "withdrawn in the records too")
        w.checks.release()
        try await settle { m.updateNotice?.kind == .upToDate }
    }

    nonisolated static func offline(at: Date = UpdateWindowTests.t0) -> UpdateCheckReport {
        UpdateCheckReport(outcome: .couldNotCheck(.network("state_unreachable")), clockBehind: false, checkedAt: at)
    }

    /// A check without an answer hides nothing and is tried again soon, by the window too.
    func testAFailedCheckKeepsTheOfferAndIsTriedAgainSoon() async throws {
        let w = world()
        let m = try await offering(w)
        var at = Self.t0.addingTimeInterval(UpdateSchedule.interval - 7200)
        w.clock.now = at
        w.checks.answer = { [at] _ in Self.offline(at: at) }
        m.checkForUpdates()
        try await settle { w.checks.bound.count == 2 && !m.updateChecking }
        checkCardOffer(m, visible: true)
        XCTAssertNotNil(m.face.updateAction)
        XCTAssertEqual(w.stored?.failure, "network:state_unreachable")
        for (n, wait) in [(3, 300.0), (4, 900.0)] {
            w.clock.now = at.addingTimeInterval(wait - 1)
            m.poll()
            XCTAssertFalse(m.updateChecking, "not before \(wait) s")
            at = at.addingTimeInterval(wait)
            w.clock.now = at
            w.checks.answer = { [at] _ in Self.offline(at: at) }
            m.poll()
            try await settle { w.checks.bound.count == n && !m.updateChecking }
            XCTAssertEqual(w.checks.bound.count, n)
            checkCardOffer(m, visible: true)
        }
    }

    /// The four hours after a release: looked at again when they end, not a day later.
    func testAReleaseThatWaitsIsLookedAtAgainWhenItsWaitIsOver() async throws {
        let w = world()
        let ready = Self.t0.addingTimeInterval(4 * 3600)
        w.checks.answer = { _ in UpdateCheckReport(outcome: .waiting(eligibleAt: ready), clockBehind: false, checkedAt: Self.t0) }
        let m = w.model
        m.startUpdates()
        try await settle { m.updateNotice?.kind == .waiting && !m.updateChecking }
        w.clock.now = ready.addingTimeInterval(-60)
        m.poll()
        XCTAssertFalse(m.updateChecking)
        let then = ready.addingTimeInterval(60)
        w.clock.now = then
        w.checks.answer = { _ in Self.offer(at: then) }
        m.poll()
        try await settle { m.face.updateAction != nil }
        XCTAssertNotNil(m.face.updateAction)
        XCTAssertEqual(w.checks.bound.count, 2)
    }

    /// [Check now] tries twice. Without an answer both times Settings says so, and an offer stays with its button.
    func testCheckNowTriesTwiceAndKeepsTheOffer() async throws {
        let waits = Waits()
        let w = world { $0.pause = { waits.add($0) } }
        let m = try await offering(w)
        w.checks.answer = { _ in Self.offline() }
        m.checkForUpdates(explicit: true)
        try await settle { w.checks.bound.count == 3 && !m.updateChecking }
        XCTAssertEqual(w.checks.bound, [nil, nil, nil])
        XCTAssertEqual(waits.all, [3])
        checkCardOffer(m, visible: true)
        XCTAssertNotNil(m.face.updateAction)
        let lines = SettingsView(state: m.settings, lang: m.lang).updateStatusLines.map(\.text)
        XCTAssertTrue(lines.contains(m.l.checkFailed), "\(lines)")
        // The next plain check that fails is no longer the button's: it says nothing beside the offer.
        m.checkForUpdates()
        try await settle { w.checks.bound.count == 4 && !m.updateChecking }
        XCTAssertFalse(SettingsView(state: m.settings, lang: m.lang).updateStatusLines.map(\.text).contains(m.l.checkFailed))
        // An answer at the second try counts; any other failure is not tried twice.
        let answers = Tries()
        w.checks.answer = { _ in answers.next() ? Self.upToDate() : Self.offline() }
        m.checkForUpdates(explicit: true)
        try await settle { w.checks.bound.count == 6 && !m.updateChecking }
        XCTAssertEqual(m.updateNotice?.kind, .upToDate)
        w.checks.answer = { _ in UpdateCheckReport(outcome: .couldNotCheck(.records), clockBehind: false, checkedAt: Self.t0) }
        m.checkForUpdates(explicit: true)
        try await settle { w.checks.bound.count == 7 && !m.updateChecking }
        XCTAssertEqual(waits.all, [3, 3])
        XCTAssertEqual(m.settings.updateRow(m.l)?.line, m.l.checkFailed)
    }

    final class Waits: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [TimeInterval] = []
        func add(_ t: TimeInterval) { lock.lock(); list.append(t); lock.unlock() }
        var all: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return list }
    }

    /// Both bound checks pass. The stand-in refuses the exchange, so the checked copy must go.
    func testUpdateStagesTheReleaseItWasBoundTo() async throws {
        let w = world()
        let m = try await offering(w)
        m.perform(try XCTUnwrap(m.face.updateAction))
        try await settle { m.question != nil }
        XCTAssertEqual(w.checks.bound.last, Self.digest)
        XCTAssertEqual(w.stages.staged.map(\.digest), [Self.digest])
        XCTAssertEqual(m.question?.title, Questions.updateFailed(m.l).title)
        XCTAssertFalse(FileManager.default.fileExists(atPath: w.stages.folder.path), "the checked copy is removed")
        XCTAssertFalse(m.updateInstalling)
        XCTAssertTrue(w.checks.allOffMain, "staging runs off the main thread too")
    }

    /// §8.5: a step of [Update] that fails says so; nothing is replaced, and the offer stands.
    func testAnUpdateThatCannotBeStagedSaysSo() async throws {
        let w = world()
        let m = try await offering(w)
        w.stages.failure = UpdateStageFailure(why: .download("sha256"), leftover: nil)
        m.perform(try XCTUnwrap(m.face.updateAction))
        try await settle { m.question != nil }
        XCTAssertEqual(m.question?.title, Questions.updateFailed(m.l).title)
        XCTAssertEqual(m.updateFailure, "download:sha256")
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: Self.digest, selection: m.updateSelection)), "the release is still offered")
    }

    /// Staging folders left over from an earlier [Update] are cleaned up when the window starts (round 1, finding 1):
    /// a staging that could not remove its folder leaves it, unlocked, in `update-staging`.
    func testStagingLeftoversAreCleanedUpAtLaunch() async throws {
        let w = world()
        let m = try await offering(w)
        XCTAssertEqual(w.stages.cleanUps, 1, "at launch")
        w.stages.failure = UpdateStageFailure(why: .staged("codesign"), leftover: w.stages.folder)
        m.perform(try XCTUnwrap(m.face.updateAction))
        try await settle { m.question != nil }
        XCTAssertEqual(m.question?.title, Questions.updateFailed(m.l).title)
        // A failed exchange whose copy cannot be removed now says the same as any other failed exchange.
        let v = world { $0.discard = { _ in false } }
        let n = try await offering(v)
        n.perform(try XCTUnwrap(n.face.updateAction))
        try await settle { n.question != nil }
        XCTAssertEqual(n.question?.title, Questions.updateFailed(n.l).title)
        XCTAssertTrue(FileManager.default.fileExists(atPath: v.stages.folder.path))
    }

    /// Round 1, finding 3: the update policy (a lab build reads a file) is chosen on the desk, never on the main thread.
    func testThePolicyIsChosenOffTheMainThread() async throws {
        let folder = Self.realTemporaryDirectory().appendingPathComponent("briglia-update-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let checks = Checks()
        var policy = UpdatePolicy.release
        policy.releaseKeys = []                              // every check fails closed, before any request
        let chosen = policy
        let u = AppUpdates.real(paths: HostPaths(support: folder), policy: { checks.noteIO(); return chosen })
        XCTAssertFalse(checks.allOffMain, "nothing chosen yet")
        var o = AppOutside()
        o.onboardingFile = folder.appendingPathComponent("onboarding.json")
        o.updates = u
        let m = AppModel(outside: o)
        m.startUpdates()
        try await settle { m.updateNotice != nil && !m.updateChecking }
        XCTAssertEqual(m.updateNotice?.failure, "no_release_key")
        XCTAssertTrue(checks.allOffMain, "chosen, and off the main thread")
    }

    /// Defence in depth: a bound check that answers with another release than the one [Update] was bound to stages
    /// nothing.
    func testAnUpdateStagesOnlyTheReleaseItWasBoundTo() async throws {
        let w = world()
        let m = try await offering(w)
        w.checks.answer = { b in b == nil ? Self.upToDate() : Self.offer("1.0.3", sequence: 3, digest: String(repeating: "e", count: 64)) }
        m.perform(try XCTUnwrap(m.face.updateAction))
        try await settle { w.checks.bound.count == 3 && !m.updateChecking }
        XCTAssertEqual(w.stages.staged, [])
    }

    /// A bound check that no longer offers the release stages nothing.
    func testNothingIsStagedWhenTheBoundCheckNoLongerOffersIt() async throws {
        let w = world()
        let m = try await offering(w)
        w.checks.answer = { b in b == nil ? Self.upToDate() : UpdateCheckReport(outcome: .couldNotCheck(.notCurrent), clockBehind: false, checkedAt: Self.t0) }
        m.perform(try XCTUnwrap(m.face.updateAction))
        try await settle { m.updateNotice?.kind == .upToDate }
        XCTAssertEqual(w.stages.staged, [])
        XCTAssertNil(m.question)
    }

    // MARK: order, saving and the floor

    /// Round 1, finding 4: the window's check held while the starter's later check publishes: the window's late result
    /// changes nothing.
    func testALateResultNeverReplacesALaterCheck() async throws {
        let w = world()
        w.checks.hold = true
        w.checks.answer = { _ in Self.offer() }
        let m = w.model
        m.startUpdates()
        try await settle { w.checks.waiting == 1 }
        let starters = publishElsewhere(w, Self.upToDate())
        w.checks.release()
        try await settle { m.updateNotice != nil && !m.updateChecking }
        XCTAssertEqual(m.updateNotice?.serial, starters.serial)
        XCTAssertEqual(m.updateNotice?.kind, .upToDate)
        XCTAssertNil(m.face.updateAction)
        XCTAssertEqual(w.stored?.kind, .upToDate)
    }

    /// Round 2, finding 3: a result whose save fails is never shown, even before the window has seen the later check
    /// that the records hold; once it can be saved, the later check's notice is what shows.
    func testAResultThatCouldNotBeSavedIsNeverShown() async throws {
        let saving = Switch()
        let w = world { u in
            let publish = u.publish
            u.publish = { n in saving.on ? publish(n) : .failed }
        }
        w.checks.hold = true
        w.checks.answer = { _ in Self.offer() }
        let m = w.model
        m.startUpdates()
        try await settle { w.checks.waiting == 1 }
        let starters = publishElsewhere(w, Self.upToDate())  // not yet seen by the window
        w.checks.release()
        try await settle { !m.updateChecking }
        XCTAssertNil(m.face.updateAction, "an offer whose order is not known is not shown")
        XCTAssertNil(m.settings.updateOffered)
        XCTAssertTrue(m.settings.updateCouldNotCheck)
        saving.on = true
        try await settle { m.poll(); return m.updateNotice?.serial == starters.serial && !m.settings.updateCouldNotCheck }
        XCTAssertEqual(m.updateNotice?.kind, .upToDate)
        XCTAssertNil(m.face.updateAction)
        XCTAssertEqual(w.stored?.serial, starters.serial)
    }

    func testRelaunchAfterUpdateHidesInstalledOfferAndTimeBeforeAnyNewCheck() async throws {
        let gate = Gate()
        let w = world { updates in
            let view = updates.view
            updates.view = { gate.pass(); return view() }
        }
        // The swap's final bound check published 1.0.2. The relaunched build has raised the floor to 2.
        let previous = publishElsewhere(w, Self.offer("1.0.2", sequence: 2, at: Self.t0.addingTimeInterval(-60)))
        _ = w.records.update { $0.releaseFloor = 2 }
        let m = w.model
        gate.arm()
        defer { gate.open() }
        m.startUpdates()
        try await settle { m.updateNotice == previous }
        XCTAssertEqual(m.updateNotice, previous)
        XCTAssertTrue(w.checks.bound.isEmpty)
        XCTAssertFalse(m.updateChecking)
        XCTAssertNil(m.settings.update, "neither the old result nor its Last checked time")
        XCTAssertNil(m.settings.updateOffered)
        XCTAssertNil(m.settings.updateDigest)
        XCTAssertNil(m.face.update)
        XCTAssertNil(m.face.updateAction)

        gate.open()
        try await settle { m.settings.update?.kind == .upToDate }
        XCTAssertEqual(m.settings.update?.kind, .upToDate)
        XCTAssertEqual(m.settings.update?.checkedAt, Self.t0)
    }

    /// Round 2, finding 4: a notice stored before this window's first check (what the last session left, perhaps with a
    /// [Later] or a refusal that never got saved) offers nothing until a check of this session has published, even
    /// before that check has begun.
    func testAnOfferStoredBeforeTheWindowsFirstCheckIsNotShown() async throws {
        let gate = Gate()
        let w = world { u in
            let view = u.view
            u.view = { gate.pass(); return view() }
        }
        publishElsewhere(w, Self.offer())                  // left from before
        w.checks.hold = true
        w.checks.answer = { _ in Self.upToDate() }
        let m = w.model
        gate.arm()                                          // the launch's look waits: noting the build is all there is
        m.startUpdates()
        try await settle { m.updateNotice != nil }
        XCTAssertEqual(m.updateNotice?.kind, .offer, "the stored notice is known")
        XCTAssertNil(m.face.updateAction, "but offers nothing before this session's first check has even begun")
        XCTAssertNil(m.settings.updateOffered)
        gate.open()
        try await settle { w.checks.waiting == 1 }
        XCTAssertNil(m.face.updateAction)
        w.checks.release()
        try await settle { m.updateNotice?.kind == .upToDate }
        XCTAssertNil(m.face.updateAction)
        // A check of this session that offers it: shown.
        w.checks.answer = { _ in Self.offer() }
        m.checkForUpdates()
        try await settle { m.face.updateAction != nil }
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: Self.digest, selection: m.updateSelection)))
    }

    /// Round 1, finding 5: an offer for a release at or below a build that ran here is not shown, and nothing is shown
    /// until this build is noted as run.
    func testAnOfferNotAboveTheFloorOrBeforeTheBuildIsNotedIsNotShown() async throws {
        let w = world()
        _ = w.records.update { $0.releaseFloor = 2 }
        w.checks.answer = { _ in Self.offer(sequence: 2) }
        let m = w.model
        m.startUpdates()
        try await settle { m.updateNotice != nil && !m.updateChecking }
        XCTAssertEqual(m.updateNotice?.kind, .offer)
        XCTAssertNil(m.face.updateAction, "a build at that sequence ran here")
        // Not noted: nothing offered; noted on a later try, it is.
        let tries = Tries()
        let records = Box<UpdateRecordsFile>()
        let v = world(noteRunning: {
            guard tries.next() else { return nil }
            return records.value?.update { r in UpdateView(notice: r.notice, floor: r.releaseFloor, checkSerial: r.checkSerial) }
        })
        records.value = v.records
        v.checks.answer = { _ in Self.offer(sequence: 3) }
        let n = v.model
        n.startUpdates()
        try await settle { n.updateNotice != nil && !n.updateChecking }
        XCTAssertNil(n.face.updateAction, "not shown before this build is noted as run")
        v.clock.now = Self.t0.addingTimeInterval(UpdateSchedule.noteRetry)
        n.poll()
        try await settle { n.face.updateAction != nil }
        XCTAssertEqual(n.face.updateAction, .update(.install(digest: Self.digest, selection: n.updateSelection)))
    }

    /// Round 4: noting the build on a later try enables offers only with the records as that same change left them, so
    /// a floor raised meanwhile (here to the offered release) keeps the offer hidden, with no other look at the records.
    func testNotingTheBuildLaterUsesTheFloorItFound() async throws {
        let tries = Tries()
        let records = Box<UpdateRecordsFile>()
        let w = world(noteRunning: {
            guard tries.next() else { return nil }
            return records.value?.update { r in UpdateView(notice: r.notice, floor: r.releaseFloor, checkSerial: r.checkSerial) }
        })
        records.value = w.records
        w.checks.answer = { _ in Self.offer(sequence: 3) }
        let m = w.model
        m.startUpdates()
        try await settle { m.updateNotice != nil && !m.updateChecking }
        XCTAssertNil(m.face.updateAction, "not noted yet")
        _ = w.records.update { $0.releaseFloor = 3 }      // a newer build ran meanwhile
        await m.noteRunningAgain().value                    // its answer applied
        XCTAssertNil(m.face.updateAction, "at the floor the note itself found")
        XCTAssertNil(m.settings.updateOffered)
        // Noted all the same: a later check's newer release is offered.
        publishElsewhere(w, Self.offer("1.0.4", sequence: 4))
        m.poll()
        try await settle { m.face.updateAction != nil }
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: Self.digest, selection: m.updateSelection)))
    }

    final class Box<T: AnyObject>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T?
        var value: T? { get { lock.lock(); defer { lock.unlock() }; return _value } set { lock.lock(); _value = newValue; lock.unlock() } }
    }

    /// Round 2, finding 2: a floor raised while the window is open (a newer build ran) hides an offer at or below it.
    func testAFloorRaisedWhileTheWindowIsOpenHidesTheOffer() async throws {
        let w = world()
        let m = try await offering(w)
        _ = w.records.update { $0.releaseFloor = 2 }
        m.poll()
        try await settle { m.face.updateAction == nil }
        XCTAssertNil(m.face.updateAction)
        XCTAssertNil(m.settings.updateOffered)
    }

    /// Round 2, finding 2: a look at the records that fails leaves the floor unknown, and nothing is offered until a look
    /// succeeds.
    func testAFailedLookAtTheRecordsHidesTheOfferUntilOneSucceeds() async throws {
        let looking = Switch(true)
        let w = world { u in
            let view = u.view
            u.view = { looking.on ? view() : nil }
        }
        let m = try await offering(w)
        looking.on = false
        m.poll()
        try await settle { m.face.updateAction == nil }
        XCTAssertNil(m.face.updateAction)
        looking.on = true
        m.poll()
        try await settle { m.face.updateAction != nil }
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: Self.digest, selection: m.updateSelection)))
    }

    /// Holds looks at the records while armed: the desk waits, the window's main thread does not.
    final class Gate: @unchecked Sendable {
        private let sema = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var armed = false
        func arm() { lock.lock(); armed = true; lock.unlock() }
        func pass() {
            lock.lock(); let a = armed; lock.unlock()
            if a { sema.wait() }
        }
        func open() {
            lock.lock(); let a = armed; armed = false; lock.unlock()
            if a { sema.signal() }
        }
    }

    final class Tries: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func next() -> Bool { lock.lock(); defer { lock.unlock() }; n += 1; return n > 1 }
    }

    /// Others' checks are read as they land, and the window checks again a day after its own.
    func testOthersChecksAreReadAndTheWindowChecksAgainAfterADay() async throws {
        let w = world()
        let m = w.model
        m.startUpdates()
        try await settle { m.updateNotice != nil && !m.updateChecking }
        XCTAssertEqual(m.updateNotice?.kind, .upToDate)
        publishElsewhere(w, Self.offer("1.0.3", sequence: 3))
        m.poll()
        try await settle { m.updateNotice?.version == "1.0.3" }
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: Self.digest, selection: m.updateSelection)))
        XCTAssertEqual(w.checks.bound.count, 1)
        w.clock.now = Self.t0.addingTimeInterval(UpdateSchedule.interval)
        m.poll()
        try await settle { w.checks.bound.count == 2 }
        XCTAssertEqual(w.checks.bound.count, 2)
    }

    /// A check that cannot begin (no ticket: the update records cannot be had): nothing is offered, Settings says the
    /// check failed, and the window tries again a minute later.
    func testACheckThatCannotBeginOffersNothingAndIsTriedAgainSoon() async throws {
        let tickets = Switch()
        let w = world { u in
            let ticket = u.ticket
            u.ticket = { tickets.on ? ticket() : nil }
        }
        w.checks.answer = { _ in Self.offer() }
        publishElsewhere(w, Self.offer())
        let m = w.model
        m.startUpdates()
        try await settle { m.updateNotice != nil && m.settings.updateCouldNotCheck }
        XCTAssertEqual(m.updateNotice?.kind, .offer, "the stored notice is still known")
        XCTAssertTrue(m.settings.updateCouldNotCheck)
        XCTAssertNil(m.face.updateAction, "nothing offered while checks cannot begin")
        XCTAssertNil(m.settings.updateOffered)
        tickets.on = true
        w.clock.now = Self.t0.addingTimeInterval(UpdateSchedule.noteRetry)
        m.poll()
        try await settle { m.face.updateAction != nil }
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: Self.digest, selection: m.updateSelection)))
        XCTAssertFalse(m.settings.updateCouldNotCheck)
        // Shown, then a check that cannot begin: hidden again, and Settings says so.
        tickets.on = false
        m.checkForUpdates()
        try await settle { m.settings.updateCouldNotCheck }
        XCTAssertNil(m.face.updateAction)
        XCTAssertNil(m.settings.updateOffered)
    }

    /// Looks at the records are applied in the order the desk took them: an older one arriving late changes nothing.
    func testAnOlderLookIsNeverAppliedOverANewerOne() {
        let m = world().model
        let newer = UpdateNotice(serial: 5, kind: .upToDate, checkedAt: Self.t0)
        let older = UpdateNotice(serial: 4, kind: .offer, checkedAt: Self.t0, version: "1.0.2", sequence: 2, digest: Self.digest)
        m.adopt(UpdateView(notice: newer, floor: 0, checkSerial: 5), stamp: 7)
        m.adopt(UpdateView(notice: older, floor: 0, checkSerial: 4), stamp: 6)
        XCTAssertEqual(m.updateNotice, newer)
    }

    /// Round 3, finding 1: a floor raised while the window's check runs comes back with that check's own result, so its
    /// offer is never shown, not even until the next look.
    func testAFloorRaisedDuringTheCheckHidesItsOffer() async throws {
        let w = world()
        let m = try await offering(w)
        let records = w.records
        w.checks.answer = { _ in
            _ = records.update { $0.releaseFloor = 3 }          // a newer build ran while this check was out
            return Self.offer("1.0.3", sequence: 3)
        }
        m.checkForUpdates()
        try await settle { !m.updateChecking }
        XCTAssertEqual(m.updateNotice?.version, "1.0.3")
        XCTAssertNil(m.face.updateAction, "at the floor stored with it")
        XCTAssertNil(m.settings.updateOffered)
    }

    /// Round 3, finding 2: a check that began after the stored notice and has not published (here the starter's, its
    /// result not saved yet) leaves nothing to offer until a later result is stored.
    func testAnOfferIsHiddenWhileALaterCheckIsOutstanding() async throws {
        let w = world()
        let m = try await offering(w)
        _ = UpdateNoticeStore.ticket(w.records)
        m.poll()
        try await settle { m.face.updateAction == nil }
        XCTAssertNil(m.face.updateAction)
        XCTAssertNil(m.settings.updateOffered)
        checkCardOffer(m, visible: false)
        // Its result, saved at last: what it found decides.
        let n = UpdateNotice(Self.offer(), serial: UpdateNoticeStore.view(w.records)!.checkSerial)
        _ = UpdateNoticeStore.publish(n, w.records)
        m.poll()
        try await settle { m.face.updateAction != nil }
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: Self.digest, selection: m.updateSelection)))
        checkCardOffer(m, visible: true)
    }

    // MARK: Settings

    /// The last check's time is written in the window's language, whatever the Mac's own.
    func testTheLastCheckTimeIsInTheWindowsLanguage() {
        let it = SettingsView.when(Self.t0, lang: .it)
        let en = SettingsView.when(Self.t0, lang: .en)
        XCTAssertTrue(it.contains("dic"), it)
        XCTAssertTrue(en.contains("Dec"), en)
    }

    func testSettingsShowsTheLastCheckAndUpdateCarriesItsRelease() async throws {
        let w = world()
        w.checks.answer = { _ in UpdateCheckReport(outcome: .couldNotCheck(.network("unreachable")), clockBehind: true, checkedAt: Self.t0) }
        let m = w.model
        m.startUpdates()
        try await settle { m.updateNotice != nil && !m.updateChecking }
        XCTAssertEqual(m.settings.update?.kind, .couldNotCheck)
        XCTAssertEqual(m.settings.update?.clockBehind, true)
        XCTAssertNil(m.settings.updateOffered)
        XCTAssertEqual(m.settings.updateRow(m.l)?.line, m.l.checkFailed)
        XCTAssertNil(m.settings.updateRow(m.l)?.button?.command)
        w.checks.answer = { _ in Self.offer() }
        m.settings(.checkForUpdates)
        try await settle { m.settings.updateOffered != nil }
        XCTAssertEqual(m.settings.updateOffered, "1.0.2")
        XCTAssertEqual(m.settings.updateDigest, Self.digest)
        checkCardOffer(m, visible: true)
        // While a check runs, nothing is offered, so Settings' [Update] runs nothing.
        w.checks.hold = true
        m.settings(.checkForUpdates)
        try await settle { w.checks.waiting == 1 }
        XCTAssertNil(m.settings.updateOffered)
        checkCardOffer(m, visible: false)
        let during = w.checks.bound.count
        m.settings(.installUpdate(digest: Self.digest))
        XCTAssertFalse(m.updateInstalling, "nothing is offered, so no check runs")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(w.checks.bound.count, during)
        w.checks.release()
        try await settle { m.settings.updateOffered != nil }
        checkCardOffer(m, visible: true)
        // [Update] runs a check bound to the release Settings showed; a digest it did not show runs nothing.
        m.settings(.installUpdate(digest: Self.digest))
        try await settle { w.checks.bound.last == Self.digest && !m.updateInstalling }
        XCTAssertEqual(w.checks.bound.last, Self.digest)
        let before = w.checks.bound.count
        m.settings(.installUpdate(digest: String(repeating: "f", count: 64)))
        XCTAssertFalse(m.updateInstalling, "a digest Settings did not show runs nothing")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(w.checks.bound.count, before)
    }
}


extension UpdateWindowTests {
    /// The temporary folder by its real path (`/var` is a link): `update.lock` is reached through no link (B6 part 2b-ii-a
    /// round 2, finding 2).
    static func realTemporaryDirectory() -> URL {
        let tmp = FileManager.default.temporaryDirectory
        guard let real = realpath(tmp.path, nil) else { return tmp }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real), isDirectory: true)
    }
}
