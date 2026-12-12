import XCTest
import Darwin
@testable import HostKit
import StarterCore

/// The search for a suspended child that was never recorded, on a made-up process table: a process is
/// passed over only on the owner the kernel gives for every PID, never because a read was refused.
final class SuspendedSearchTests: XCTestCase {
    struct P {
        var owner: Proc.Owner = .uid(501)
        var info: Proc.Lookup
        var exe: String? = "/b/briglia"
        var env: [String: String]? = ["BRIGLIA_HOST_NONCE": "n1"]
    }
    static func stopped(_ pid: Int32, uid: UInt32 = 501) -> Proc.Lookup {
        .found(Proc.Info(pid: pid, startTime: 7000 + Int(pid), stopped: true, zombie: false, uid: uid, pgid: pid, ppid: 1))
    }
    func search(_ procs: [Int32: P]) -> SuspendedListing {
        let table = SuspendedSearch.Table(uid: 501, pids: { procs.keys.sorted() }, ownerOf: { procs[$0]?.owner ?? .gone },
                                          info: { procs[$0]?.info ?? .gone }, executableOf: { procs[$0]?.exe },
                                          environmentOf: { procs[$0]?.env }, boot: "b1")
        return SuspendedSearch.list(nonce: "n1", executables: ["/b/briglia"], table: table)
    }
    let child = ProcessIdentity(pid: 300, startTime: 7300, boot: "b1")

    func testAProcessOfThisUserThatCannotBeReadLeavesTheSearchIncomplete() {
        // Refused basic information, this user's own: it may be the child.
        XCTAssertEqual(search([300: P(info: Self.stopped(300)), 310: P(info: .cannotTell)]), .incomplete)
        // The same refusal for another user's process: passed over on its owner, and the child is found.
        XCTAssertEqual(search([300: P(info: Self.stopped(300)), 310: P(owner: .uid(0), info: .cannotTell, exe: nil, env: nil)]), .complete([child]))
        // Another user's is passed over also when everything about it could be read.
        XCTAssertEqual(search([300: P(info: Self.stopped(300)), 310: P(owner: .uid(0), info: Self.stopped(310, uid: 0))]), .complete([child]))
        // This user's own, stopped, with an executable or an environment that cannot be read.
        XCTAssertEqual(search([310: P(info: Self.stopped(310), exe: nil)]), .incomplete)
        XCTAssertEqual(search([310: P(info: Self.stopped(310), env: nil)]), .incomplete)
    }

    func testAnOwnerThatCannotBeReadLeavesTheSearchIncompleteAndAGoneProcessDoesNot() {
        XCTAssertEqual(search([300: P(info: Self.stopped(300)), 310: P(owner: .cannotTell, info: Self.stopped(310, uid: 0))]), .incomplete)
        XCTAssertEqual(search([300: P(info: Self.stopped(300)), 310: P(owner: .gone, info: .cannotTell)]), .complete([child]))
        XCTAssertEqual(search([300: P(info: Self.stopped(300)), 310: P(info: .gone)]), .complete([child]))
    }

    func testTheKernelGivesTheOwnerOfEveryProcess() {
        XCTAssertEqual(Proc.owner(of: getpid()), .uid(getuid()))
        XCTAssertEqual(Proc.owner(of: 1), .uid(0))                       // launchd: its other details are refused to this user
        XCTAssertEqual(Proc.owner(of: 0), .gone)
        guard let pids = Proc.allPIDs() else { return XCTFail("no listing") }
        // A process may end between the listing and the read; none may be unreadable.
        XCTAssertFalse(pids.contains { Proc.owner(of: $0) == .cannotTell })
    }
}
