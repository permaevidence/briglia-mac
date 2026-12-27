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
