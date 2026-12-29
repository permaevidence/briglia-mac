import XCTest
@testable import HostKit

/// Beta B design §8.3 "Recorded notices" and §8.5: what a check leaves for the window, the order results are published
/// in (kept in the update records with the tickets and the floor), and the starter's own checks.
extension UpdateCheckTests {
    func testANoticeSaysWhatTheCheckFoundAtTheTimeItDecided() async throws {
        let world = World()
        oneProduct(world)
        let report = await checker(world).check()
        XCTAssertEqual(report.checkedAt, clocks.wall, "the time the check decided")
        let n = UpdateNotice(report, serial: 7)
        XCTAssertEqual(n.serial, 7)
        XCTAssertEqual(n.kind, .offer)
        XCTAssertEqual(n.version, "1.0.2")
        XCTAssertEqual(n.sequence, 2)
        XCTAssertEqual(n.digest, manifest(2).digest)
        XCTAssertEqual(n.checkedAt, clocks.wall)
        let closed = UpdateNotice(UpdateCheckReport(outcome: .couldNotCheck(.network("state_503")), clockBehind: true, checkedAt: Self.t0), serial: 1)
        XCTAssertEqual(closed.kind, .couldNotCheck)
        XCTAssertEqual(closed.failure, "network:state_503")
        XCTAssertTrue(closed.clockBehind)
        XCTAssertNil(closed.digest)
    }

    func testAnOfferIsShownForADayToANewerBuildAndNotAfterLater() {
        let at = Self.t0
        let n = UpdateNotice(serial: 1, kind: .offer, checkedAt: at, version: "1.0.2", sequence: 2, digest: String(repeating: "a", count: 64))
        func shown(_ notice: UpdateNotice, now: Date = at.addingTimeInterval(60), floor: Int = 1, build: String = "1.0.1") -> String? {
            notice.offered(now: now, floor: floor, buildVersion: build)?.version
        }
        XCTAssertEqual(shown(n), "1.0.2")
        XCTAssertEqual(shown(n, now: at.addingTimeInterval(UpdateNotice.offerLifetime - 1)), "1.0.2")
        XCTAssertNil(shown(n, now: at.addingTimeInterval(UpdateNotice.offerLifetime)), "24 hours after the check decided")
        XCTAssertNil(shown(n, now: at.addingTimeInterval(-60)), "a check that seems to lie in the future offers nothing")
        XCTAssertNil(shown(n, floor: 2), "a build at that sequence ran here")
        XCTAssertNil(shown(n, build: "1.0.2"), "the running build is that release")
        var later = n
        later.later = true
        XCTAssertNil(shown(later))
        for kind in [UpdateNotice.Kind.upToDate, .waiting, .couldNotCheck] {
            var other = n
            other.kind = kind
            XCTAssertNil(shown(other))
        }
    }

    /// Finding 4 (round 1): results are published in the order their checks began, whatever order they end in; the
    /// same notice again keeps a [Later] made on it; [Later] touches only the notice it names. All of it in the records.
    func testTheStorePublishesInTheOrderChecksBegan() throws {
        let paths = recordsFolder()
        let records = UpdateRecordsFile(paths: paths)
        let first = try XCTUnwrap(UpdateNoticeStore.ticket(records))
        let second = try XCTUnwrap(UpdateNoticeStore.ticket(records))
        XCTAssertEqual(second, first + 1)
        func v(_ n: UpdateNotice?, _ issued: Int) -> UpdateView { UpdateView(notice: n, floor: 0, checkSerial: issued) }
        let b = UpdateNotice(serial: second, kind: .upToDate, checkedAt: Self.t0)
        let a = UpdateNotice(serial: first, kind: .offer, checkedAt: Self.t0, version: "1.0.2", sequence: 2, digest: String(repeating: "a", count: 64))
        XCTAssertEqual(UpdateNoticeStore.publish(b, records), .published(v(b, second)))
        XCTAssertEqual(UpdateNoticeStore.publish(a, records), .superseded(v(b, second)), "a check that began earlier never replaces a later one")
        XCTAssertEqual(UpdateNoticeStore.view(records), v(b, second))
        // [Later] on an older notice leaves the newer one as it is.
        XCTAssertEqual(UpdateNoticeStore.later(serial: first, records), .done(v(b, second)))
        XCTAssertEqual(UpdateNoticeStore.view(records)?.notice?.later, false)
        // The same notice saved again keeps its [Later].
        let third = try XCTUnwrap(UpdateNoticeStore.ticket(records))
        let c = UpdateNotice(serial: third, kind: .offer, checkedAt: Self.t0, version: "1.0.3", sequence: 3, digest: String(repeating: "c", count: 64))
        XCTAssertEqual(UpdateNoticeStore.publish(c, records), .published(v(c, third)))
        var cLater = c
        cLater.later = true
        XCTAssertEqual(UpdateNoticeStore.later(serial: third, records), .done(v(cLater, third)))
        XCTAssertEqual(UpdateNoticeStore.publish(c, records), .published(v(cLater, third)), "a retry of the same check keeps the Later")
        // Both copies of the records carry it.
        guard case .records(let stored, let complete) = UpdateRecordsFile.read(paths) else { return XCTFail("records unreadable") }
        XCTAssertEqual(stored.notice, cLater)
        XCTAssertTrue(complete)
    }

    /// Records that cannot be had: no ticket, nothing published, nothing marked, nothing to look at.
    func testTheStoreFailsClosedWithoutTheRecords() {
        let records = UpdateRecordsMemory()
        records.failing = true
        let n = UpdateNotice(serial: 1, kind: .upToDate, checkedAt: Self.t0)
        XCTAssertNil(UpdateNoticeStore.ticket(records))
        XCTAssertNil(UpdateNoticeStore.view(records))
        XCTAssertEqual(UpdateNoticeStore.publish(n, records), .failed)
        XCTAssertEqual(UpdateNoticeStore.later(serial: 1, records), .failed)
        XCTAssertNil(records.records.notice)
    }

    /// A ticket is always above the stored notice's own, even when the count was lost: a later check's result is never
    /// left behind an old notice.
    func testATicketIsAboveThePublishedNoticeEvenAfterTheCountWasLost() throws {
        let records = UpdateRecordsMemory()
        records.set { $0.notice = UpdateNotice(serial: 57, kind: .upToDate, checkedAt: Self.t0) }   // a count of 0
        XCTAssertEqual(UpdateNoticeStore.ticket(records), 58)
        let n = UpdateNotice(serial: 58, kind: .offer, checkedAt: Self.t0, version: "1.0.2", sequence: 2, digest: String(repeating: "a", count: 64))
        XCTAssertEqual(UpdateNoticeStore.publish(n, records), .published(UpdateView(notice: n, floor: 0, checkSerial: 58)),
                       "the later check's result is published")
    }

    /// Round 3, findings 2 and 3: a stored notice is current only while no check that began after it is still to
    /// publish (one in flight, one whose result could not be saved).
    func testAStoredNoticeIsNotCurrentWhileALaterCheckIsOutstanding() throws {
        let records = UpdateRecordsMemory()
        let one = try XCTUnwrap(UpdateNoticeStore.ticket(records))
        let offer = UpdateNotice(serial: one, kind: .offer, checkedAt: Self.t0, version: "1.0.2", sequence: 2, digest: String(repeating: "a", count: 64))
        _ = UpdateNoticeStore.publish(offer, records)
        XCTAssertEqual(UpdateNoticeStore.view(records)?.current, offer)
        let two = try XCTUnwrap(UpdateNoticeStore.ticket(records))
        XCTAssertNil(UpdateNoticeStore.view(records)?.current, "a later check began and has not published")
        let refusal = UpdateNotice(serial: two, kind: .couldNotCheck, checkedAt: Self.t0)
        XCTAssertEqual(UpdateNoticeStore.publish(refusal, records), .published(UpdateView(notice: refusal, floor: 0, checkSerial: two)))
        XCTAssertEqual(UpdateNoticeStore.view(records)?.current, refusal)
    }

    /// Two copies of the records keep the later check's notice (the same check's with any [Later]); a notice that cannot
    /// be read is dropped and never makes the records unreadable.
    func testTheRecordsKeepTheLaterNoticeAndDropOneTheyCannotRead() throws {
        let a = UpdateNotice(serial: 3, kind: .upToDate, checkedAt: Self.t0)
        let b = UpdateNotice(serial: 4, kind: .offer, checkedAt: Self.t0, version: "1.0.2", sequence: 2, digest: String(repeating: "a", count: 64))
        var r1 = UpdateRecords(), r2 = UpdateRecords()
        r1.notice = a
        r2.notice = b
        XCTAssertEqual(r1.merged(with: r2).notice, b)
        XCTAssertEqual(r2.merged(with: r1).notice, b)
        var bLater = b
        bLater.later = true
        r1.notice = bLater
        XCTAssertEqual(r1.merged(with: r2).notice?.later, true)
        XCTAssertEqual(r2.merged(with: r1).notice?.later, true)
        // An unreadable notice beside a stored floor: the records read, the floor kept, the notice gone.
        let paths = recordsFolder()
        let text = #"{"schema":1,"stateFloors":{"briglia-mac":5},"retiredKeys":[],"releaseFloor":3,"checkSerial":9,"notice":{"serial":"x"}}"#
        XCTAssertTrue(JSONFile.writeData(Data(text.utf8), to: paths.updateRecords))
        XCTAssertTrue(JSONFile.writeData(Data(text.utf8), to: paths.updateRecordsBackup))
        guard case .records(let stored, _) = UpdateRecordsFile.read(paths) else { return XCTFail("records unreadable") }
        XCTAssertNil(stored.notice)
        XCTAssertEqual(stored.releaseFloor, 3)
        XCTAssertEqual(stored.checkSerial, 9)
        XCTAssertEqual(stored.stateFloors["briglia-mac"], 5)
        // Round 3, finding 3: an older offer published late (ticket 8, below the 9 handed out) is stored but never
        // current, since the result of check 9 cannot be read; a fresh check's result is.
        let records = UpdateRecordsFile(paths: paths)
        let late = UpdateNotice(serial: 8, kind: .offer, checkedAt: Self.t0, version: "1.0.2", sequence: 2, digest: String(repeating: "a", count: 64))
        guard case .published(let after) = UpdateNoticeStore.publish(late, records) else { return XCTFail("not published") }
        XCTAssertEqual(after.notice, late)
        XCTAssertNil(after.current)
        let fresh = try XCTUnwrap(UpdateNoticeStore.ticket(records))
        XCTAssertEqual(fresh, 10)
        let n = UpdateNotice(serial: fresh, kind: .upToDate, checkedAt: Self.t0)
        _ = UpdateNoticeStore.publish(n, records)
        XCTAssertEqual(UpdateNoticeStore.view(records)?.current, n)
    }

    /// Noting the build gives the records as that same change left them: the floor, the notice and the last ticket.
    func testNotingTheBuildGivesTheFloorStoredWithIt() {
        let world = World()
        let records = UpdateRecordsMemory()
        let n = UpdateNotice(serial: 4, kind: .upToDate, checkedAt: Self.t0)
        records.set { $0.releaseFloor = 5; $0.notice = n; $0.checkSerial = 4 }
        XCTAssertEqual(checker(world, records: records, policy: policy(buildSequence: 3)).noteRunningView(),
                       UpdateView(notice: n, floor: 5, checkSerial: 4))
        XCTAssertEqual(checker(world, records: records, policy: policy(buildSequence: 7)).noteRunningView()?.floor, 7)
        XCTAssertEqual(records.records.releaseFloor, 7)
        records.failing = true
        XCTAssertNil(checker(world, records: records, policy: policy(buildSequence: 8)).noteRunningView())
    }

    /// Finding 4 (round 1): a result handled late keeps the time its check decided, so its 24 hours are not renewed.
    func testAResultHandledLateKeepsTheTimeItsCheckDecided() async throws {
        let world = World()
        oneProduct(world)
        let report = await checker(world).check()
        clocks.wall = Self.t0.addingTimeInterval(25 * 3600)          // handled a day later
        let n = UpdateNotice(report, serial: 1)
        XCTAssertEqual(n.checkedAt, Self.t0)
        XCTAssertNil(n.offered(now: clocks.wall, floor: 1, buildVersion: "1.0.1"))
    }

    /// The starter: this build noted as run, a check at launch, then one a day, each published in order.
    func testTheStarterChecksAtLaunchAndOnceADay() async throws {
        let world = World()
        oneProduct(world)
        let records = UpdateRecordsFile(paths: recordsFolder())
        let pauses = Pauses()
        let lines = Lines()
        let schedule = UpdateSchedule(checker: checker(world, records: records, policy: policy(buildSequence: 1)),
                                      log: { lines.add($0) }, pause: { t in await pauses.wait(t, returnFirst: 1) })
        schedule.start()
        defer { schedule.stop() }
        for _ in 0 ..< 3000 where world.requests.filter({ $0.method == "POST" }).count < 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(world.requests.filter { $0.method == "POST" }.count, 2, "at launch, and once more after the day's pause")
        XCTAssertEqual(pauses.asked.first, UpdateSchedule.interval)
        for _ in 0 ..< 3000 where UpdateNoticeStore.view(records)?.notice?.serial != 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        let view = try XCTUnwrap(UpdateNoticeStore.view(records))
        XCTAssertEqual(view.floor, 1, "this build noted as run")
        XCTAssertEqual(view.notice?.serial, 2)
        XCTAssertEqual(view.notice?.kind, .offer)
        XCTAssertTrue(lines.all.contains { $0.hasPrefix("update check: offer") })
    }

    /// While checks fail the starter tries again after 5, 15 and 60 minutes and then every hour. A release that is not
    /// offered yet is looked at again as soon as its wait is over.
    func testWhenTheNextCheckComes() {
        let now = Self.t0
        func notice(_ outcome: UpdateCheckOutcome) -> UpdateNotice {
            UpdateNotice(UpdateCheckReport(outcome: outcome, clockBehind: false, checkedAt: now), serial: 1)
        }
        let failed = notice(.couldNotCheck(.network("state_unreachable")))
        var pace = UpdatePace()
        XCTAssertEqual((0 ..< 5).map { _ in pace.next(after: failed, now: now) }, [300, 900, 3600, 3600, 3600])
        XCTAssertEqual(pace.next(after: notice(.upToDate), now: now), UpdateSchedule.interval)
        XCTAssertEqual(pace.next(after: nil, now: now), 300, "one that could not begin counts as failed, and the count began again")
        XCTAssertEqual(pace.next(after: notice(.couldNotCheck(.records)), now: now), 900)
        XCTAssertEqual(pace.next(after: notice(.couldNotCheck(.noReleaseKey)), now: now), UpdateSchedule.interval)
        var kept = UpdateNotice(serial: 1, kind: .offer, checkedAt: now, version: "1.0.2", sequence: 2, digest: String(repeating: "a", count: 64))
        kept.failure = "network:state_unreachable"
        XCTAssertEqual(pace.next(after: kept, now: now), 3600, "an offer that a failed check left standing")

        func waiting(_ left: TimeInterval?) -> TimeInterval {
            pace.next(after: notice(.waiting(eligibleAt: left.map { now.addingTimeInterval($0) })), now: now)
        }
        XCTAssertEqual(waiting(4 * 3600), 4 * 3600 + 60)
        XCTAssertEqual(waiting(-60), 900, "this Mac's clock is ahead: not again at once")
        XCTAssertEqual(waiting(30 * 3600), UpdateSchedule.interval)
        XCTAssertEqual(waiting(nil), UpdateSchedule.interval)
    }

    func testTheStarterChecksAgainSoonAfterAFailure() async throws {
        let world = World()
        oneProduct(world)
        world.stateStatus["briglia-mac"] = 503
        let records = UpdateRecordsFile(paths: recordsFolder())
        let pauses = Pauses()
        let schedule = UpdateSchedule(checker: checker(world, records: records, policy: policy(buildSequence: 1)), log: { _ in },
                                      pause: { t in
                                          // The server is back during the third wait.
                                          if pauses.asked.count == 2 { world.stateStatus = [:] }
                                          await pauses.wait(t, returnFirst: 3)
                                      })
        schedule.start()
        defer { schedule.stop() }
        for _ in 0 ..< 3000 where pauses.asked.count < 4 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(pauses.asked, [300, 900, 3600, UpdateSchedule.interval])
        XCTAssertEqual(UpdateNoticeStore.view(records)?.notice?.kind, .offer)
    }

    /// A plain check that got no answer leaves the offer an earlier one made, for the rest of its day. Anything the
    /// authority said against it, a check bound to a click, and a build that already ran take it away.
    func testACheckWithoutAnAnswerKeepsTheOffer() throws {
        let day = UpdateNotice.offerLifetime
        func publish(_ failure: UpdateCheckFailure, after: TimeInterval = 60, plain: Bool = true, later: Bool = false,
                     floor: Int = 1) throws -> (UpdateNotice, UpdateRecordsMemory) {
            var ran = UpdateRecords()
            ran.releaseFloor = floor
            let records = UpdateRecordsMemory(ran)
            var offer = UpdateNotice(serial: try XCTUnwrap(UpdateNoticeStore.ticket(records)), kind: .offer, checkedAt: Self.t0,
                                     version: "1.0.2", sequence: 2, digest: String(repeating: "a", count: 64))
            offer.offerID = String(repeating: "b", count: 32)
            offer.later = later
            _ = UpdateNoticeStore.publish(offer, records)
            var n = UpdateNotice(UpdateCheckReport(outcome: .couldNotCheck(failure), clockBehind: false, checkedAt: Self.t0.addingTimeInterval(after)),
                                 serial: try XCTUnwrap(UpdateNoticeStore.ticket(records)))
            n.keepsOffer = plain
            guard case .published(let view) = UpdateNoticeStore.publish(n, records) else { throw CocoaError(.fileNoSuchFile) }
            XCTAssertEqual(view.current?.serial, 2, "the check is settled either way")
            return (try XCTUnwrap(view.notice), records)
        }
        let down = UpdateCheckFailure.network("state_unreachable")
        let (kept, records) = try publish(down)
        XCTAssertEqual(kept.kind, .offer)
        XCTAssertEqual(kept.checkedAt, Self.t0, "its day does not begin again")
        XCTAssertEqual(kept.offerID, String(repeating: "b", count: 32))
        XCTAssertEqual(kept.failure, "network:state_unreachable")
        XCTAssertTrue(kept.checkFailed)
        XCTAssertNil(kept.keepsOffer)
        XCTAssertEqual(kept.offered(now: Self.t0.addingTimeInterval(day - 1), floor: 1, buildVersion: "1.0.1")?.version, "1.0.2")
        XCTAssertNil(kept.offered(now: Self.t0.addingTimeInterval(day), floor: 1, buildVersion: "1.0.1"))
        // The next check that works says nothing of the failure.
        var good = kept
        good.serial = try XCTUnwrap(UpdateNoticeStore.ticket(records))
        good.failure = nil
        guard case .published(let view) = UpdateNoticeStore.publish(good, records) else { return XCTFail("not published") }
        XCTAssertEqual(view.notice?.checkFailed, false)

        XCTAssertEqual(try publish(down, after: day).0.kind, .couldNotCheck, "a day after its check")
        XCTAssertEqual(try publish(down, after: -60).0.kind, .couldNotCheck, "a check that seems to lie in the future")
        XCTAssertEqual(try publish(down, plain: false).0.kind, .couldNotCheck, "a click's own check")
        XCTAssertEqual(try publish(down, later: true).0.kind, .couldNotCheck, "put off with Later")
        XCTAssertEqual(try publish(down, floor: 2).0.kind, .couldNotCheck, "that build ran here")
        for silent in ["manifest_timeout", "state_503"] {
            XCTAssertEqual(try publish(.network(silent)).0.kind, .offer, silent)
        }
        for said in [UpdateCheckFailure.notEligible("withdrawn"), .state("current_withdrawn"), .notCurrent, .records,
                     .network("manifest_404"), .network("manifest_unpublished"), .network("state_too_large")] {
            XCTAssertEqual(try publish(said).0.kind, .couldNotCheck, said.code)
        }
    }

    /// The authority names another release, or the same one, and then the connection is lost: only the same one is
    /// still offered.
    func testAnOfferTheAuthorityReplacedIsNotKept() async throws {
        let world = World()
        oneProduct(world)
        world.answer = nil
        for (digest, kind) in [(manifest(2).digest, UpdateNotice.Kind.offer), (String(repeating: "a", count: 64), .couldNotCheck)] {
            var ran = UpdateRecords()
            ran.releaseFloor = 1
            let records = UpdateRecordsMemory(ran)
            _ = UpdateNoticeStore.publish(UpdateNotice(serial: try XCTUnwrap(UpdateNoticeStore.ticket(records)), kind: .offer,
                                                       checkedAt: clocks.wall.addingTimeInterval(-60), version: "1.0.2", sequence: 2, digest: digest), records)
            let checked = await UpdateNoticeStore.checkAndPublish(checker(world, records: records, policy: policy(buildSequence: 1)))
            XCTAssertEqual(checked?.notice.failure, "network:eligibility_503")
            let stored = try XCTUnwrap(UpdateNoticeStore.view(records)?.notice)
            XCTAssertEqual(stored.kind, kind)
            XCTAssertNil(stored.named)
        }
    }

    /// Finding 5 (round 1): until this build is noted as run, the starter tries again (a minute, doubling) and checks
    /// nothing.
    func testTheStarterNotesItsBuildBeforeItChecks() async throws {
        let world = World()
        oneProduct(world)
        let records = UpdateRecordsMemory()
        records.failing = true
        let pauses = Pauses()
        let schedule = UpdateSchedule(checker: checker(world, records: records, policy: policy(buildSequence: 1)), log: { _ in },
                                      pause: { t in
                                          // The records come back during the third wait.
                                          if pauses.asked.count == 2 { records.failing = false }
                                          await pauses.wait(t, returnFirst: 3)
                                      })
        schedule.start()
        defer { schedule.stop() }
        for _ in 0 ..< 3000 where world.requests.filter({ $0.method == "POST" }).isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(Array(pauses.asked.prefix(3)), [UpdateSchedule.noteRetry, 2 * UpdateSchedule.noteRetry, 4 * UpdateSchedule.noteRetry],
                       "tried again first, each wait twice the last")
        XCTAssertEqual(records.records.releaseFloor, 1)
        XCTAssertEqual(world.requests.filter { $0.method == "POST" }.count, 1)
    }

    /// 2b-i round 1, finding 3: the starter's checker (its policy may read a file) is made on the schedule's own task,
    /// never where the schedule was made; and staging folders still to remove are removed before each check.
    func testTheStarterMakesItsCheckerOnItsOwnTaskAndCleansUpFirst() async throws {
        let world = World()
        oneProduct(world)
        let made = Lines(), cleaned = Lines()
        let pauses = Pauses()
        let c = checker(world, records: UpdateRecordsMemory(), policy: policy(buildSequence: 1))
        let schedule = UpdateSchedule(makeChecker: { made.add(Thread.isMainThread ? "main" : "task"); return c },
                                      cleanUp: { cleaned.add("cleaned") }, log: { _ in }, pause: { t in await pauses.wait(t, returnFirst: 0) })
        XCTAssertEqual(made.all, [], "nothing made yet")
        schedule.start()
        defer { schedule.stop() }
        for _ in 0 ..< 3000 where world.requests.filter({ $0.method == "POST" }).isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(made.all, ["task"])
        XCTAssertEqual(cleaned.all, ["cleaned", "cleaned"], "at the start, and again before the check")
    }

    /// A check that cannot decide is published too: the window then says so.
    func testAScheduledCheckThatCannotDecideIsPublished() async throws {
        let world = World()
        let records = UpdateRecordsMemory()
        let schedule = UpdateSchedule(checker: checker(world, records: records, policy: policy(keys: [])), log: { _ in })
        await schedule.checkOnce()
        let n = try XCTUnwrap(records.records.notice)
        XCTAssertEqual(n.kind, .couldNotCheck)
        XCTAssertEqual(n.failure, "no_release_key")
        XCTAssertTrue(world.requests.isEmpty)
    }

    /// Round 3, finding 2: a result the starter could not save is saved again a minute later, before the day's pause.
    func testTheStarterSavesAResultItCouldNotSaveAgain() async throws {
        let world = World()
        let records = FailsAfterTicket()
        let pauses = Pauses()
        let schedule = UpdateSchedule(checker: checker(world, records: records, policy: policy(keys: [])), log: { _ in },
                                      pause: { t in await pauses.wait(t, returnFirst: 1) })
        schedule.start()
        defer { schedule.stop() }
        for _ in 0 ..< 3000 where records.inner.records.notice == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        let n = try XCTUnwrap(records.inner.records.notice)
        XCTAssertEqual(n.serial, 1)
        XCTAssertEqual(n.kind, .couldNotCheck)
        XCTAssertEqual(pauses.asked.first, UpdateSchedule.noteRetry, "saved again after a minute, before the day's pause")
    }

    /// Records in memory whose first change after a ticket fails: that check's result cannot be saved.
    final class FailsAfterTicket: UpdateRecordsAccess, @unchecked Sendable {
        let inner = UpdateRecordsMemory()
        private let lock = NSLock()
        private var armed = true
        private var failNext = false
        func update<T>(_ change: (inout UpdateRecords) -> T) -> T? {
            if takeFailure() { return nil }
            let before = inner.records.checkSerial
            let result = inner.update(change)
            if inner.records.checkSerial > before { arm() }
            return result
        }
        private func takeFailure() -> Bool { lock.lock(); defer { lock.unlock() }; let f = failNext; failNext = false; return f }
        private func arm() { lock.lock(); if armed { armed = false; failNext = true }; lock.unlock() }
    }

    /// The first `returnFirst` pauses return at once; later ones wait until the schedule is stopped.
    final class Pauses: @unchecked Sendable {
        private let lock = NSLock()
        private var _asked: [TimeInterval] = []
        var asked: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return _asked }
        func wait(_ t: TimeInterval, returnFirst: Int) async {
            if note(t) > returnFirst { try? await Task.sleep(nanoseconds: 60_000_000_000) }
        }
        private func note(_ t: TimeInterval) -> Int { lock.lock(); defer { lock.unlock() }; _asked.append(t); return _asked.count }
    }

    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    }
}
