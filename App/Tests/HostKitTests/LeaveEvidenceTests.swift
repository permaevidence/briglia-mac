import XCTest
import Darwin
@testable import HostKit
import StarterCore

/// What "Stop using the app" decides on (Beta B, B5 implementation review round 2): the starter's pass numbers, a pass
/// that looked at no installation, the saved choice read once, and a process list that is complete or not known.
final class LeaveEvidenceTests: LabCase {
    /// Finding 1: a pass is numbered as its observation begins. A reply read out while a pass is still looking already
    /// counts it; that pass's view, published afterwards (with a later time), is not numbered above what the reply
    /// counted, so an app that confirmed something before asking never takes it as a pass begun after the confirmation.
    func testAReplyCountsAPassStillLookingAndThatPassPublishesNoHigherNumber() {
        lab.adopt()
        let before = lab.tick()
        XCTAssertNotNil(before.starter)
        XCTAssertNotNil(before.pass)
        let looking = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        let driver = lab.driver
        driver.queue.sync { driver.afterLook = { looking.signal(); release.wait() } }
        DispatchQueue.global().async { driver.queue.sync { driver.tick() }; done.signal() }
        XCTAssertEqual(looking.wait(timeout: .now() + 15), .success, "the pass looked")
        let reply = driver.snapshot()                                     // read out while that pass is held
        release.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 15), .success)
        driver.queue.sync { driver.afterLook = nil }
        let published = driver.snapshot()
        XCTAssertEqual(reply.starter, before.starter)
        XCTAssertLessThan(reply.pass ?? .max, reply.begun ?? 0, "the pass still looking has begun, and the reply counts it")
        XCTAssertEqual(published.pass, reply.begun, "published after the reply, numbered no higher than the reply counted")
        XCTAssertGreaterThanOrEqual(published.at, reply.at)
        // A new starter process is another starter, and numbers its passes from 1 again.
        lab.newStarter()
        let other = lab.tick()
        XCTAssertNotEqual(other.starter, before.starter)
        XCTAssertEqual(other.pass, 1)
        XCTAssertGreaterThanOrEqual(other.begun ?? 0, 1)
    }

    /// Finding 2: a pass without an adoption looks at no owner and no lease, and says so.
    func testAPassWithoutAnAdoptionSaysItObservedNothing() throws {
        lab.adopt()
        XCTAssertEqual(lab.tick().observed, true)
        let adoption = try Data(contentsOf: lab.config.paths.adoption)
        try FileManager.default.removeItem(at: lab.config.paths.adoption)
        let s = lab.tick()
        XCTAssertEqual(s.view, "off")
        XCTAssertNil(s.adoption)
        XCTAssertEqual(s.observed, false, "nothing was looked at: its owner and lease fields are only defaults")
        try adoption.write(to: lab.config.paths.adoption)
        XCTAssertEqual(lab.tick().observed, true)
    }
}

final class SnapshotFactsTests: XCTestCase {
    /// Finding 2: the saved choice and whether it could be read come from one read, the one made as the pass publishes;
    /// one the pass itself could not read is not readable either.
    func testTheSavedChoiceAndItsReadabilityComeFromOneRead() {
        let stopped = Intent(desired: .stopped, counter: 4, writer: "cli", requestID: nil, at: 1)
        func facts(_ observed: Stored<Intent>, _ now: Stored<Intent>) -> (String?, Int?, Bool) {
            let f = Driver.intentFacts(observed: observed, now: now)
            return (f.desired, f.counter, f.readable)
        }
        XCTAssert(facts(.absent, .absent) == (nil, nil, true), "never saved, and known to be so")
        XCTAssert(facts(.absent, .notKnown) == (nil, nil, false), "unreadable as the pass published: not \"never saved\"")
        XCTAssert(facts(.notKnown, .absent) == (nil, nil, false), "unreadable as the pass looked")
        XCTAssert(facts(.absent, .value(stopped)) == ("stopped", 4, true), "what is stored now, after the pass's effects")
        XCTAssert(facts(.notKnown, .value(stopped)) == ("stopped", 4, false))
    }

    /// Finding 4: a listing that fills its buffer may have been cut short; it is taken again with more room, and one
    /// that cannot be completed is "not known", never a complete list.
    func testAFullProcessListingIsTakenAgainOrNotKnown() {
        /// A made-up kernel: `count` processes; each listing starts `grow` more first (as processes started meanwhile).
        final class Kernel {
            var count: Int
            let grow: Int
            var listings = 0
            init(count: Int, grow: Int) { self.count = count; self.grow = grow }
            func list(_ buffer: UnsafeMutableRawPointer?, _ size: Int32) -> Int32 {
                guard let buffer else { return Int32(count) }
                listings += 1
                count += grow
                let room = Int(size) / MemoryLayout<Int32>.stride
                let n = min(room, count)
                let pids = buffer.bindMemory(to: Int32.self, capacity: room)
                for i in 0..<n { pids[i] = Int32(i + 1) }
                return Int32(n)
            }
        }
        // Steady: one listing, complete.
        let steady = Kernel(count: 300, grow: 0)
        XCTAssertEqual(Proc.allPIDs(listing: steady.list)?.count, 300)
        XCTAssertEqual(steady.listings, 1)
        // More started than the first buffer had room for: the full buffer is not taken as the list.
        let growing = Kernel(count: 300, grow: 400)
        let listed = Proc.allPIDs(listing: growing.list)
        XCTAssertGreaterThan(growing.listings, 1, "a full buffer is listed again")
        XCTAssertEqual(listed?.count, growing.count, "the list that is returned is complete")
        // Always more than the room: not known.
        let flood = Kernel(count: 300, grow: 1_000_000)
        XCTAssertNil(Proc.allPIDs(listing: flood.list))
        // A failed listing: not known.
        XCTAssertNil(Proc.allPIDs(listing: { buffer, _ in buffer == nil ? 10 : -1 }))
        // The real kernel: a complete list containing this process.
        XCTAssertTrue(Proc.allPIDs()?.contains(getpid()) == true)
    }
}
