import XCTest
import Darwin
@testable import HostKit
import StarterCore

/// The sweep's one rule (design §9, §20.3) on a made-up process table: a process is signalled only when
/// its own environment, read at that moment, carries the launch's nonce. No process of this Mac is
/// listed, read or signalled by these tests.
final class SweepTableTests: XCTestCase {
    static func unique(_ pid: Int32) -> UInt64 { UInt64(pid) + 10_000 }
    static let launchd = unique(1)

    final class World {
        struct P {
            var info: Proc.Info
            var args: [String]
            /// Empty is a hidden environment (what the kernel answers for Apple's programs); nil is one that cannot be read at all.
            var env: [String: String]?
            var exe: String?
            var unique: Proc.Unique?
            /// A process the kernel has not finished ending: a delivered SIGKILL does not make it disappear here.
            var lingers = false
            /// The kernel's version of the image: another one after every `exec`.
            var version: UInt32 = 1
            var imageReadable = true
        }
        var procs: [Int32: P] = [:]
        var signals: [(pid: Int32, sig: Int32)] = []
        var failingListings: Set<Int> = []
        var listings = 0
        /// PIDs that are another process by the time anything looks again after the listing.
        var replacedAfterListing: Set<Int32> = []
        /// Called on every pause of the sweep (while it waits for what it ended to be gone): what happens meanwhile.
        var meanwhile: (() -> Void)?
        /// Called when a signal is on its way, before the kernel delivers it: what happens in that instant.
        var beforeDelivery: ((Proc.Image, Int32) -> Void)?
        /// Signals the kernel refused: the process was another image by then, or gone.
        var refused: [(pid: Int32, sig: Int32)] = []

        /// The process replaces itself by another program: same PID, same start time, same unique id; another image.
        func exec(_ pid: Int32, env: [String: String]? = ["PATH": "/usr/bin"], exe: String? = "/usr/local/bin/other") {
            procs[pid]?.env = env; procs[pid]?.exe = exe; procs[pid]?.version += 1
        }
        private var looks: [Int32: Int] = [:]

        init() {
            procs[1] = P(info: Proc.Info(pid: 1, startTime: 1, stopped: false, zombie: false, uid: 0, pgid: 1, ppid: 0), args: ["launchd"], env: nil,
                         exe: "/sbin/launchd", unique: Proc.Unique(id: SweepTableTests.launchd, parent: 0))
        }

        /// `parent`: the unique id of the process that started it; by default launchd's.
        func add(_ pid: Int32, pgid: Int32? = nil, uid: UInt32 = 501, env: [String: String]? = [:], args: [String] = ["x"], exe: String? = "/usr/bin/x",
                 parent: UInt64 = SweepTableTests.launchd, start: Int? = nil, readableUnique: Bool = true, lingers: Bool = false, zombie: Bool = false) {
            procs[pid] = P(info: Proc.Info(pid: pid, startTime: start ?? 5000 + Int(pid), stopped: false, zombie: zombie, uid: uid, pgid: pgid ?? pid, ppid: 1),
                           args: args, env: env, exe: exe,
                           unique: readableUnique ? Proc.Unique(id: SweepTableTests.unique(pid), parent: parent) : nil, lingers: lingers)
        }

        var table: Sweep.Table {
            Sweep.Table(boot: "b1", me: 50, uid: 501,
                        pids: { [unowned self] in
                            self.listings += 1
                            self.looks = [:]
                            return self.failingListings.contains(self.listings) ? nil : Array(self.procs.keys).sorted()
                        },
                        info: { [unowned self] pid in
                            guard var p = self.procs[pid] else { return .gone }
                            self.looks[pid, default: 0] += 1
                            if self.replacedAfterListing.contains(pid), self.looks[pid]! > 1 { p.info.startTime += 777 }
                            return .found(p.info)
                        },
                        startedWith: { [unowned self] pid in self.procs[pid].flatMap { p in p.env.map { (p.args, $0) } } },
                        executableOf: { [unowned self] pid in self.procs[pid]?.exe },
                        uniqueOf: { [unowned self] pid in self.procs[pid]?.unique },
                        imageOf: { [unowned self] pid in
                            self.procs[pid].flatMap { $0.imageReadable ? Proc.Image(pid: pid, version: $0.version) : nil }
                        },
                        signal: { [unowned self] image, sig in
                            self.beforeDelivery?(image, sig)
                            // The kernel delivers to that image only.
                            guard let p = self.procs[image.pid], p.version == image.version else { self.refused.append((image.pid, sig)); return false }
                            self.signals.append((image.pid, sig))
                            if sig == SIGKILL, !p.lingers { self.procs[image.pid] = nil }
                            return true
                        },
                        pause: { [unowned self] _ in self.meanwhile?() })
        }
        func signalled(_ pid: Int32) -> Bool { signals.contains { $0.pid == pid } }
    }

    let daemon = ProcessIdentity(pid: 4000, startTime: 5000, boot: "b1")
    /// The dead launch: its daemon had unique id 14000.
    func launch() -> Sweep.Launch { Sweep.Launch(nonce: "n1", daemon: daemon, unique: Self.unique(4000), briglia: "/b/briglia") }
    let nonce = ["BRIGLIA_HOST_NONCE": "n1", "PATH": "/usr/bin"]

    func testOnlyAProcessWhoseOwnEnvironmentCarriesTheNonceIsEnded() {
        let w = World()
        let d = Self.unique(4000)
        w.add(50)                                                         // the starter itself
        w.add(4002, env: nonce)                                           // carries the nonce
        w.add(4003, env: ["BRIGLIA_HOST_NONCE": "another launch"])
        w.add(4004, env: ["PATH": "/usr/bin"])                            // anyone's process
        w.add(4005, pgid: 4000, parent: d)                                // hidden (an Apple program), started by the daemon, in its group: left, counted
        w.add(4006, pgid: 4000, env: ["BRIGLIA_SUPERVISED": "1", "BRIGLIA_HOST_NONCE": "n1"])   // an independent Briglia, even with the nonce
        w.add(4007, env: nonce, args: ["briglia", "daemon", "--all"], exe: "/b/briglia")        // a supervisor
        w.add(4008, uid: 0, env: nonce)                                   // another user's
        w.add(4009, env: nonce, zombie: true)
        w.add(4010, env: nil, parent: d)                                  // started by the daemon; cannot be read at all: left, counted
        w.add(4011, env: ["PATH": "/usr/bin"], parent: d)                 // started by the daemon without the nonce: its own life; counted
        w.add(4012, parent: 424_242)                                      // hidden, somebody's orphan: nothing connects it; not counted
        w.add(4013, env: nonce, args: ["git", "fetch", "--all"], exe: "/usr/bin/git")           // "--all" makes nobody a supervisor but Briglia
        let outcome = Sweep.run(launch(), table: w.table)
        XCTAssertEqual(Set(w.signals.map(\.pid)), [4002, 4013])
        XCTAssertEqual(outcome, Sweep.Outcome(clean: true, ended: 2, notSwept: 3, listingFailed: false),
                       "what the daemon started and cannot be told to be the launch's is counted, never a target")
        XCTAssertTrue(w.signals.allSatisfy { $0.sig == SIGKILL }, "the sweep has one signal")
        XCTAssertEqual(w.signals.count, 2, "one each")
    }

    /// Nothing is taken over from another process: not from the parent that started it, not from a group,
    /// not from the daemon itself. The agent's shell commands are Apple's `/bin/zsh`, whose environment
    /// cannot be read: they are left to finish by themselves (the documented limit).
    func testTheMarkerIsTheProcesssOwn() {
        let w = World()
        let d = Self.unique(4000)
        w.add(5001, env: nonce, parent: d)                                // carries the nonce
        w.add(5002, parent: Self.unique(5001))                            // its hidden child: says nothing itself
        w.add(5003, pgid: 5001, parent: Self.unique(5001))                // nor one in its group
        w.add(5004, pgid: 4000, parent: d)                                // the daemon's own hidden shell
        w.add(5005, parent: Self.unique(5004))                            // and what that shell runs, hidden too
        w.add(5006, env: nonce, parent: Self.unique(5004))                // what that shell runs with a readable environment: its own marker
        let outcome = Sweep.run(launch(), table: w.table)
        XCTAssertEqual(Set(w.signals.map(\.pid)), [5001, 5006])
        for left: Int32 in [5002, 5003, 5004, 5005] { XCTAssertNotNil(w.procs[left], "\(left) is left alone") }
        XCTAssertTrue(outcome.clean)
        XCTAssertEqual(outcome.notSwept, 1, "the daemon's own hidden child is counted")
    }

    /// Another assistant, started from the hosted assistant's menu, is doing work when the hosted daemon dies.
    /// None of its processes carries the launch's nonce, and none is touched.
    func testTheTaskOfAnotherAssistantSurvivesTheSweepOfTheDeadDaemon() {
        let w = World()
        let d = Self.unique(4000)
        w.add(50)
        // The dead daemon's own work.
        w.add(5001, env: [:], args: ["/bin/zsh", "-lc", "npm test"], parent: d)
        w.add(5002, env: nonce, args: ["node", "test.js"], parent: Self.unique(5001))
        w.add(5003, env: nonce, args: ["node", "mcp.js"])
        // Assistant "work": its supervisor was started by the daemon itself, without the host's variables.
        w.add(7000, env: ["PATH": "/usr/bin"], args: ["briglia", "daemon", "--all"], exe: "/b/briglia", parent: d)
        w.add(7001, env: ["BRIGLIA_SUPERVISED": "1", "BRIGLIA_PROFILE": "work"], args: ["briglia", "daemon", "--profile", "work"], exe: "/b/briglia",
              parent: Self.unique(7000))
        w.add(7002, env: [:], args: ["/bin/zsh", "-lc", "make release"], parent: Self.unique(7001))     // its task: a shell in its own session
        w.add(7003, env: ["PATH": "/usr/bin"], parent: Self.unique(7002))                               // and what the shell runs
        // Assistant "home": through an intermediate that is gone; its task shares the dead daemon's group number.
        w.add(7100, env: ["PATH": "/usr/bin"], args: ["briglia", "daemon", "--all"], exe: "/b/briglia", parent: 777)
        w.add(7101, env: ["BRIGLIA_SUPERVISED": "1"], args: ["briglia", "daemon"], exe: "/b/briglia", parent: Self.unique(7100))
        w.add(7102, pgid: 4000, env: [:], args: ["/bin/zsh", "-lc", "sleep 600"], parent: Self.unique(7101))
        let outcome = Sweep.run(launch(), table: w.table)
        XCTAssertEqual(Set(w.signals.map(\.pid)), [5002, 5003], "the dead daemon's own work that says so itself, and nothing of the other assistants")
        for survivor: Int32 in [7000, 7001, 7002, 7003, 7100, 7101, 7102] { XCTAssertNotNil(w.procs[survivor], "\(survivor)") }
        for other: Int32 in [7000, 7001, 7002, 7003, 7100, 7101, 7102] {
            XCTAssertNotEqual(Sweep.mark(other, launch(), w.table), .ours, "\(other) does not carry the launch's nonce")
        }
        XCTAssertTrue(outcome.clean)
    }

    /// Review round 3, finding 4, as it stands after round 6: there is one signal, and the process's own
    /// marker is read again right before it.
    func testTheMarkerIsReadAgainBeforeTheSignal() {
        // Between the look and the signal the process changed: its environment no longer carries the nonce.
        let w = World()
        w.add(4002, env: nonce)
        var table = w.table
        var reads = 0
        let startedWith = table.startedWith
        table.startedWith = { pid in
            reads += 1
            if reads > 1 { w.procs[4002]?.env = ["PATH": "/usr/bin"] }
            return startedWith(pid)
        }
        let outcome = Sweep.run(launch(), passes: 1, table: table)
        XCTAssertTrue(w.signals.isEmpty)
        XCTAssertEqual(outcome.notSwept, 1, "skipped at the re-read, and counted")
    }

    /// Review round 4, 2: a Briglia that is somebody's supervisor is told by its program and its arguments. When
    /// the program cannot be read, nothing can be said about the process, whatever its environment shows.
    func testAProcessWhoseProgramCannotBeReadIsNotExaminable() {
        let w = World()
        w.add(4002, env: nonce, args: ["briglia", "daemon", "--all"], exe: nil)      // a supervisor that carries the nonce; its path is not readable
        w.add(4003, env: nonce, exe: nil, parent: Self.unique(4000))                  // the daemon's own helper, not readable either: left, counted
        let outcome = Sweep.run(launch(), table: w.table)
        XCTAssertTrue(w.signals.isEmpty)
        XCTAssertEqual(Sweep.mark(4002, launch(), w.table), .notExaminable)
        XCTAssertEqual(outcome, Sweep.Outcome(clean: true, ended: 0, notSwept: 1, listingFailed: false))
    }

    /// Review round 6, A1: after a crash there is no polite request. A SIGTERM that a process has blocked stays
    /// pending, also across an `exec`, and would end the program the process becomes. One SIGKILL, nothing else.
    func testTheSweepSendsOneSIGKILLAndNothingElse() {
        XCTAssertEqual(Sweep.endSignal, SIGKILL)
        let w = World()
        w.add(4002, env: nonce)
        let outcome = Sweep.run(launch(), settle: 0.2, table: w.table)
        XCTAssertEqual(w.signals.map(\.sig), [SIGKILL])
        XCTAssertTrue(outcome.clean)
        XCTAssertEqual(outcome.ended, 1, "one process, counted once")
    }

    func testNoSignalToAPidThatIsAnotherProcessByNow() {
        let w = World()
        w.add(4002, env: nonce)
        w.replacedAfterListing = [4002]                                   // between the look and the signal, the PID went to someone else
        _ = Sweep.run(launch(), settle: 0.1, passes: 1, table: w.table)
        XCTAssertTrue(w.signals.isEmpty, "also the first signal is sent only to the process that was seen")
        // The same PID and start time with another unique id is another process too.
        let v = World()
        v.add(4002, env: nonce)
        var table = v.table
        var asked = 0
        table.uniqueOf = { pid in
            asked += 1
            return asked > 1 ? Proc.Unique(id: 999_999, parent: Self.launchd) : v.procs[pid]?.unique
        }
        _ = Sweep.run(launch(), settle: 0.1, passes: 1, table: table)
        XCTAssertTrue(v.signals.isEmpty)
    }

    func testWhatCannotBeEndedIsReportedNotHidden() {
        let w = World()
        w.add(4002, env: nonce)
        var table = w.table
        table.signal = { image, sig in w.signals.append((image.pid, sig)); return true }      // nothing dies
        let outcome = Sweep.run(launch(), settle: 0.1, passes: 5, table: table)
        XCTAssertFalse(outcome.clean)
        XCTAssertEqual(outcome.ended, 0)
        XCTAssertEqual(w.signals.count, 5, "at most five passes")
        XCTAssertTrue(w.signals.allSatisfy { $0.sig == SIGKILL })
    }

    func testAFailedListingIsNeverAnEmptyOne() {
        let w = World()
        w.failingListings = [1]
        XCTAssertEqual(Sweep.run(launch(), table: w.table), Sweep.Outcome(clean: false, ended: 0, notSwept: 0, listingFailed: true))
        // Also the last look, after five passes that each found something to end: a failure there is not "nothing left".
        let stubborn = World()
        stubborn.add(4002, env: nonce)
        stubborn.failingListings = [6]
        var table = stubborn.table
        table.signal = { _, _ in true }
        let outcome = Sweep.run(launch(), settle: 0.05, passes: 5, table: table)
        XCTAssertFalse(outcome.clean)
        XCTAssertTrue(outcome.listingFailed)
    }

    func testAStarterThatIsToldToEndStopsSweepingAndTheSweepStaysOwed() {
        let w = World()
        w.add(4002, env: nonce)
        w.add(4003, env: nonce)
        let outcome = Sweep.run(launch(), stop: { true }, table: w.table)
        XCTAssertFalse(outcome.clean)
        XCTAssertFalse(outcome.listingFailed)
        XCTAssertTrue(w.signals.isEmpty)
        // Told to end while the processes were being listed: nothing is signalled after that either.
        var asked = 0
        _ = Sweep.run(launch(), stop: { asked += 1; return asked > 1 }, table: w.table)
        XCTAssertTrue(w.signals.isEmpty, "the look was done; no signal follows it")
        // Told to end between two signals: the second is not sent.
        asked = 0
        _ = Sweep.run(launch(), stop: { asked += 1; return asked > 2 }, table: w.table)
        XCTAssertEqual(w.signals.count, 1)
        // Told to end while it waits for what it ended to be gone: no further pass, no further signal.
        let s = World()
        s.add(4002, env: nonce, lingers: true)
        var told = false
        s.meanwhile = { told = true }
        let stopped = Sweep.run(launch(), settle: 0.2, stop: { told }, table: s.table)
        XCTAssertEqual(s.signals.map(\.sig), [SIGKILL])
        XCTAssertFalse(stopped.clean, "the sweep stays owed")
    }

    func testNothingIsSweptAfterARestartOfTheMac() {
        let w = World()
        w.add(4002, env: nonce)                                           // a new process that happens to carry the old value
        var before = launch()
        before.daemon = ProcessIdentity(pid: 4000, startTime: 5000, boot: "the boot before")
        XCTAssertTrue(Sweep.run(before, table: w.table).clean)
        XCTAssertTrue(w.signals.isEmpty)
    }

    func testNeverItselfNeverLaunchdNeverWithoutANonce() {
        let w = World()
        w.add(50, env: nonce)                                             // the sweeper itself, were it ever to carry it
        w.add(1, uid: 501, env: nonce)                                    // PID 1, were it ever the user's
        w.add(0, env: nonce)
        XCTAssertTrue(Sweep.run(launch(), table: w.table).clean)
        XCTAssertTrue(w.signals.isEmpty)
        w.add(4011, env: [:])
        w.add(4012, env: ["BRIGLIA_HOST_NONCE": ""])
        var noNonce = launch()
        noNonce.nonce = ""
        XCTAssertFalse(Sweep.run(noNonce, table: w.table).clean, "an empty nonce matches nothing and sweeps nothing")
        XCTAssertTrue(w.signals.isEmpty)
        // A process whose identity cannot be read in full is not signalled, and counted.
        w.add(4013, env: nonce, readableUnique: false)
        let outcome = Sweep.run(launch(), table: w.table)
        XCTAssertTrue(w.signals.isEmpty)
        XCTAssertEqual(outcome.notSwept, 1)
    }

    // MARK: review round 5, A1 — the read and the signal are about one image of the process

    /// The process becomes another program in the instant between the last read and the signal. The signal
    /// is sent to the image that was read; the kernel does not deliver it to another one.
    func testAnExecBetweenTheLastReadAndTheSignalIsNotReached() {
        let w = World()
        w.add(4002, env: nonce, exe: "/usr/local/bin/launcher", parent: Self.unique(4000))
        w.add(4003, env: nonce)                                           // the control: stays what it is
        w.beforeDelivery = { image, _ in if image.pid == 4002, w.procs[4002]?.version == 1 { w.exec(4002) } }
        let outcome = Sweep.run(launch(), settle: 0.1, table: w.table)
        XCTAssertNotNil(w.procs[4002], "the program it became lives on")
        XCTAssertFalse(w.signalled(4002), "the signal reached nobody")
        XCTAssertEqual(w.refused.map(\.pid), [4002], "it was sent to the image that was read, and the kernel refused it; nothing more is sent")
        XCTAssertEqual(w.signals.filter { $0.pid == 4003 }.map(\.sig), [SIGKILL])
        XCTAssertTrue(outcome.clean)
        XCTAssertEqual(outcome.ended, 1, "only what a signal was delivered to and is gone")
        // The daemon started it, and it was skipped: one process, counted once (round 5, note).
        XCTAssertEqual(outcome.notSwept, 1)
    }

    /// The process becomes another program WHILE it is read for the last time: the marker read is of the old
    /// image, the program read of the new one. The image is not the same before and after: no signal.
    func testAnExecDuringTheLastReadIsNotSignalled() {
        let w = World()
        w.add(4002, env: nonce, exe: "/usr/local/bin/launcher")
        var table = w.table
        var programReads = 0
        let executableOf = table.executableOf
        table.executableOf = { pid in
            programReads += 1
            // The look read it once; this is the read right before the signal, after the marker was read.
            if pid == 4002, programReads == 2 { w.exec(4002, env: ["PATH": "/usr/bin"], exe: "/usr/local/bin/launcher") }
            return executableOf(pid)
        }
        let outcome = Sweep.run(launch(), settle: 0.1, passes: 1, table: table)
        XCTAssertTrue(w.signals.isEmpty, "what was read is not about one image")
        XCTAssertTrue(w.refused.isEmpty, "and nothing was even sent")
        XCTAssertNotNil(w.procs[4002])
        XCTAssertEqual(outcome.notSwept, 1)
    }

    /// Without the image nothing can be bound to it: the process is not signalled, and counted.
    func testAProcessWhoseImageCannotBeReadIsNotSignalled() {
        let w = World()
        w.add(4002, env: nonce)
        w.procs[4002]?.imageReadable = false
        let outcome = Sweep.run(launch(), settle: 0.1, passes: 1, table: w.table)
        XCTAssertTrue(w.signals.isEmpty)
        XCTAssertTrue(w.refused.isEmpty)
        XCTAssertEqual(outcome, Sweep.Outcome(clean: true, ended: 0, notSwept: 1, listingFailed: false), "left alone and counted; it does not hold up the next start")
        // Readable at the look, not any more right before the signal: the same.
        let v = World()
        v.add(4002, env: nonce)
        var table = v.table
        var reads = 0
        let imageOf = table.imageOf
        table.imageOf = { pid in reads += 1; return reads > 1 ? nil : imageOf(pid) }
        let later = Sweep.run(launch(), settle: 0.1, passes: 1, table: table)
        XCTAssertTrue(v.signals.isEmpty)
        XCTAssertEqual(later.notSwept, 1)
    }

    /// A signal the kernel did not deliver is not a signalled process: a PID that is gone by then is neither ended nor left.
    func testASignalThatWasNotDeliveredCountsNothing() {
        let w = World()
        w.add(4002, env: nonce)
        w.beforeDelivery = { image, _ in w.procs[image.pid] = nil }      // it ended by itself in that instant
        let outcome = Sweep.run(launch(), settle: 0.1, table: w.table)
        XCTAssertEqual(outcome, Sweep.Outcome(clean: true, ended: 0, notSwept: 0, listingFailed: false))
    }

    /// Review round 6, note: a signal the kernel keeps refusing for a process that still carries the nonce does
    /// not make the sweep "not finished". The process is left alone and counted; the next start is not held up.
    func testASignalThatIsKeptBeingRefusedDoesNotHoldUpTheNextStart() {
        let w = World()
        w.add(4002, env: nonce)
        var table = w.table
        table.signal = { image, sig in w.refused.append((image.pid, sig)); return false }
        let outcome = Sweep.run(launch(), settle: 0.1, table: table)
        XCTAssertEqual(outcome, Sweep.Outcome(clean: true, ended: 0, notSwept: 1, listingFailed: false))
        XCTAssertEqual(w.refused.count, 1, "it is not tried five times either")
        // Beside one that is ended: the same, and the other is ended.
        let v = World()
        v.add(4002, env: nonce)
        v.add(4003, env: nonce)
        var mixed = v.table
        let deliver = mixed.signal
        mixed.signal = { image, sig in image.pid == 4002 ? false : deliver(image, sig) }
        let both = Sweep.run(launch(), settle: 0.1, table: mixed)
        XCTAssertEqual(both, Sweep.Outcome(clean: true, ended: 1, notSwept: 1, listingFailed: false))
        // What a signal WAS delivered to and still carries the nonce is another matter: the sweep is not done.
        let l = World()
        l.add(4002, env: nonce, lingers: true)
        XCTAssertFalse(Sweep.run(launch(), settle: 0.05, table: l.table).clean)
    }

    /// Review round 7, note: a process that carries the nonce and is seen for the first time in the last look
    /// (after the last pass that signals) was never signalled. It is left alone and counted, and the sweep is done.
    // Isolation review of the tester build: a lab or tester build's launches all started with its own data home.
    func testALabOrTesterSweepSignalsOnlyWhatStartedWithItsDataHome() {
        let w = World()
        w.add(4002, env: ["BRIGLIA_HOST_NONCE": "n1", "XDG_DATA_HOME": "/t/data"])        // its own launch: ended
        w.add(4003, env: ["BRIGLIA_HOST_NONCE": "n1", "XDG_DATA_HOME": "/other/data"])    // the nonce, another install's data home
        w.add(4004, env: ["BRIGLIA_HOST_NONCE": "n1", "PATH": "/usr/bin"])                // the nonce, no data home at all
        var l = launch()
        l.dataHome = "/t/data"
        _ = Sweep.run(l, settle: 0.05, passes: 1, table: w.table)
        XCTAssertEqual(w.signals.map(\.pid), [4002])
        XCTAssertNotNil(w.procs[4003])
        XCTAssertNotNil(w.procs[4004])
        // A release build (no data home of its own) goes by the nonce alone, as before.
        let r = World()
        r.add(4003, env: ["BRIGLIA_HOST_NONCE": "n1", "XDG_DATA_HOME": "/other/data"])
        _ = Sweep.run(launch(), settle: 0.05, passes: 1, table: r.table)
        XCTAssertEqual(r.signals.map(\.pid), [4003])
    }

    func testWhatIsFirstSeenInTheLastLookDoesNotHoldUpTheNextStart() {
        let w = World()
        w.add(4002, env: nonce)
        var table = w.table
        let pids = table.pids
        var looks = 0
        table.pids = {
            looks += 1
            if looks == 2 { w.add(4005, env: self.nonce) }                // it shows up after the one pass
            return pids()
        }
        let outcome = Sweep.run(launch(), settle: 0.05, passes: 1, table: table)
        XCTAssertEqual(w.signals.map(\.pid), [4002])
        XCTAssertNotNil(w.procs[4005])
        XCTAssertEqual(outcome, Sweep.Outcome(clean: true, ended: 1, notSwept: 1, listingFailed: false))
    }
}
