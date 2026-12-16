#if DRIVER && DEBUG
import XCTest
import StarterCore
@testable import HostKit

final class V9InterruptionTests: XCTestCase {
    private typealias Cut = V9Interruption
    private typealias Sample = Cut.Sample

    // No live adapters. Even an accidental call to Proc.signal(image, …)
    // with these synthetic images has no audit token and must refuse.
    private final class Lab {
        var starter: Sample
        var daemon: Sample
        let launch: Cut.Launch
        var record: LaunchRecord?
        var gone = Set<Int32>()
        var attempts = [Proc.Image]()
        var delivered = [Proc.Image]()
        var reply = true
        var onReply: (Lab) -> Void = { _ in }
        var afterStarter: (Lab) -> Void = { _ in }
        var beforeDelivery: (Lab, Int32) -> Void = { _, _ in }

        init() {
            func sample(_ pid: Int32, _ parent: Int32, _ path: String) -> Sample {
                let p = ProcessIdentity(pid: pid, startTime: 50, boot: "test")
                return Sample(stamp: .init(process: p, unique: UInt64(pid + 100), version: 3),
                              image: Proc.Image(pid: pid, version: 3), parent: parent,
                              parentUnique: UInt64(parent + 100), uid: 501, executable: path,
                              loaded: "code-\(pid)", installed: "code-\(pid)")
            }
            let s = sample(10, 1, Cut.host), d = sample(11, 10, Cut.bin)
            starter = s
            daemon = d
            launch = .init(starter: s.stamp, daemon: d.stamp, nonce: "launch")
            record = LaunchRecord(nonce: launch.nonce, phase: .running, process: daemon.stamp.process,
                                  intentCounter: 1, unique: daemon.stamp.unique)
        }

        func run(_ end: Bool = true) -> String? {
            Cut.interrupt(launch, user: 501, endDaemon: end, record: { self.record }, sample: {
                self.gone.contains($0) ? nil : ($0 == 10 ? self.starter : self.daemon)
            }, answering: { image in
                XCTAssertEqual(image, self.daemon.image)
                self.onReply(self)
                return self.reply
            }, deliver: { image in
                self.attempts.append(image)
                self.beforeDelivery(self, image.pid)
                guard image == (image.pid == 10 ? self.starter : self.daemon).image else { return false }
                self.delivered.append(image)
                self.gone.insert(image.pid)
                if image.pid == 10 {
                    self.daemon.parent = 1
                    self.afterStarter(self)
                }
                return true
            }, gone: { self.gone.contains($0) }, pause: {})
        }
    }

    private final class Startup {
        static let nonce = String(repeating: "a", count: 32)
        static func cut(_ scenario: String = "daemon_ended", generation: Int = 0) -> Cut.Request {
            Cut.Request(scenario: scenario, id: String(repeating: "b", count: 32), generation: generation,
                        instance: String(repeating: "c", count: 32), image: 1, nonce: nonce)
        }

        var once = true
        var request: Cut.Request? = Startup.cut()
        var launch: Cut.Launch?
        var replacement: Cut.Stamp
        var result: Stored<String> = .absent
        var time = 0.0
        var pauses = [Double]()

        init() {
            let original = Lab().launch
            launch = Cut.Launch(starter: original.starter, daemon: original.daemon, nonce: Self.nonce)
            replacement = Cut.Stamp(process: ProcessIdentity(pid: 12, startTime: 51, boot: "test"),
                                    unique: 112, version: 3)
        }

        func wait(afterPause: (Startup) -> Void = { _ in }) -> String? {
            Cut.waitForInterruption(replacement: replacement, once: { self.once },
                                    request: { self.request }, launch: { self.launch },
                                    interrupted: { self.result }, now: { self.time }, pause: { interval in
                self.pauses.append(interval)
                self.time += interval
                afterPause(self)
            })
        }
    }

    func testV9ReplacementWaitsForDeliveredOrExited() {
        for result in ["delivered", "exited"] {
            let start = Startup()
            XCTAssertEqual(start.wait { $0.result = .value(result) }, result)
            XCTAssertEqual(start.pauses, [0.02])
            let ready = Startup()
            ready.result = .value(result)
            XCTAssertEqual(ready.wait(), result)
            XCTAssertTrue(ready.pauses.isEmpty)
        }
    }

    func testV9ReplacementSkipsUnmarkedInvalidAndSurvivorStarts() {
        let defects: [(Startup) -> Void] = [
            { $0.once = false }, { $0.request = nil }, { $0.launch = nil },
            { $0.request = Startup.cut("starter_killed_daemon_alive") }, { $0.request = Startup.cut("phone") },
            { $0.request = Startup.cut(generation: -1) }, { $0.launch?.nonce = String(repeating: "d", count: 32) },
            { $0.launch?.starter.process.pid = 1 }, { $0.launch?.daemon.process.startTime = 0 },
            { $0.launch?.starter.unique = 0 }, { $0.launch?.daemon.unique = 110 },
            { $0.launch?.daemon.process.pid = 10 }, { $0.launch?.starter.process.boot = "old" },
            { $0.replacement.process.boot = "old" }, { $0.replacement.process.startTime = 49 },
            { $0.replacement = $0.launch!.starter }, { $0.replacement.process.pid = 11 },
            { $0.replacement.unique = 110 }
        ]
        for (index, change) in defects.enumerated() {
            let start = Startup()
            change(start)
            XCTAssertNil(start.wait(), "defect \(index)")
            XCTAssertTrue(start.pauses.isEmpty, "defect \(index)")
        }
    }

    func testV9ReplacementRejectsChangedBindingsDuringWait() {
        let changes: [(Startup) -> Void] = [
            { $0.once = false }, { $0.request = nil }, { $0.launch = nil },
            { $0.request = Startup.cut(generation: 1) }, { $0.launch?.starter.version += 1 },
            { $0.launch?.daemon.unique += 10 }
        ]
        for change in changes {
            let start = Startup()
            XCTAssertNil(start.wait {
                change($0)
                $0.result = .value("delivered")
            })
            XCTAssertEqual(start.pauses, [0.02])
        }
    }

    func testV9ReplacementRejectsWrongOrUnreadableResult() {
        let invalid: [Stored<String>] = [.value("orphan"), .value("other"), .notKnown]
        for result in invalid {
            let start = Startup()
            XCTAssertNil(start.wait { $0.result = result })
            XCTAssertEqual(start.pauses, [0.02])
        }
    }

    func testV9ReplacementTimeoutDoesNotAcceptLateResult() {
        let start = Startup()
        XCTAssertNil(start.wait {
            if $0.pauses.count == 1 { $0.time = 19.995 }
            else { $0.result = .value("exited") }
        })
        XCTAssertEqual(start.pauses.count, 2)
        XCTAssertEqual(start.time, 20, accuracy: 0.000001)
    }

    func testFreshPhoneRequestRequiresThisInstallationLaunchAndIntent() throws {
        let lab = Lab()
        let request = Cut.Request(scenario: "daemon_ended", id: "intent", generation: 1,
                                  instance: "instance", image: 1, nonce: "launch")
        let active: [String: Any] = ["id": "intent", "origin": "phone", "waiting_for": "free",
                                     "steps": [["kind": "cli", "state": "waiting"]]]
        let updates: [String: Any] = ["schema": 1, "generation": 1, "executable": Cut.bin, "active": active]
        let status = try XCTUnwrap(OwnerStatus.decode([
            "pid": 11, "start_time": 50, "owner": ["kind": "host"], "channels": ["phones_paired": 1],
            "sequence": 9101, "instance_id": "instance", "image": 1, "version": "0.2.84",
            "data_root": Cut.data, "updates": updates
        ]))
        XCTAssertTrue(request.matches(status, lab.launch))
        let changes: [(inout OwnerStatus) -> Void] = [
            { $0.dataRoot = "/other" }, { $0.updates?.executable = "/other/briglia" },
            { $0.ownerKind = "terminal_daemon" }, { $0.startTime += 1 }, { $0.image = 2 },
            { $0.instanceID = "another" }, { $0.updates?.generation = 2 }, { $0.updates?.active?.id = "other" },
            { $0.updates?.active?.origin = .app }, { $0.phonesPaired = 0 }, { $0.sequence = 9102 }
        ]
        for change in changes {
            var other = status
            change(&other)
            XCTAssertFalse(request.matches(other, lab.launch))
        }
        var stale = lab.launch
        stale.nonce = "stale"
        XCTAssertFalse(request.matches(status, stale))
    }

    func testOnlyOriginalImagesAndAlreadyExitedChild() {
        let both = Lab()
        XCTAssertEqual(both.run(), "delivered")
        XCTAssertEqual(both.delivered, [both.starter.image, both.daemon.image])
        let alive = Lab()
        XCTAssertEqual(alive.run(false), "orphan")
        XCTAssertEqual(alive.attempts, [alive.starter.image])
        let ended = Lab()
        ended.afterStarter = { $0.gone.insert(11) }
        XCTAssertEqual(ended.run(), "exited")
        XCTAssertEqual(ended.attempts, [ended.starter.image])
    }

    func testChangedLaunchOrIdentityRefusesBeforeDelivery() {
        let defects: [(Lab) -> Void] = [
            { $0.starter.stamp.process.startTime += 1 }, { $0.daemon.stamp.process.startTime += 1 },
            { $0.starter.stamp.unique += 1 }, { $0.daemon.stamp.unique += 1 }, { $0.daemon.parentUnique += 1 },
            { $0.daemon.parent = 1 }, { $0.starter.parent = 7 }, { $0.starter.uid = 502 }, { $0.daemon.uid = 502 },
            { $0.record?.nonce = "stale" }, { $0.record?.phase = .ended }, { $0.record?.unique = 900 },
            { $0.record?.process?.boot = "old" }, { $0.record = nil }, { $0.reply = false },
            { $0.starter.executable += ".other" }, { $0.daemon.executable = "/another/briglia" },
            { $0.starter.loaded = "different" }, { $0.daemon.installed = "different" },
            { $0.daemon.image.version += 1 }, { $0.starter.image.version += 1 }, { $0.gone.insert(11) }
        ]
        for (index, change) in defects.enumerated() {
            let lab = Lab()
            lab.onReply = change
            XCTAssertNil(lab.run(), "defect \(index)")
            XCTAssertTrue(lab.attempts.isEmpty, "defect \(index)")
        }
    }

    func testV9InterruptionRequiresDisappearanceAndRefusesLostOrphan() {
        let lost = Lab()
        lost.afterStarter = { $0.gone.insert(11) }
        XCTAssertNil(lost.run(false))
        XCTAssertEqual(lost.attempts, [lost.starter.image])
        for defect in ["none", "starter", "daemon", "refused", "last-record", "last-image"] {
            let lab = Lab()
            var reads = 0, orphanReads = 0
            let result = Cut.interrupt(lab.launch, user: 501, endDaemon: true, record: {
                reads += 1
                if defect == "last-record" && reads == 3 { lab.record?.neverRan = true }
                return lab.record
            }, sample: { pid in
                if pid == 10 { return lab.starter }
                if lab.daemon.parent == 1 {
                    orphanReads += 1
                    if defect == "last-image" && orphanReads == 2 { lab.daemon.image.version += 1 }
                }
                return lab.daemon
            }, answering: { _ in true }, deliver: { image in
                lab.attempts.append(image)
                if defect == "refused" { return false }
                if image.pid == 10 { lab.daemon.parent = 1 }
                if defect != (image.pid == 10 ? "starter" : "daemon") { lab.gone.insert(image.pid) }
                return true
            }, gone: { lab.gone.contains($0) }, pause: {})
            if defect == "none" { XCTAssertEqual(result, "delivered") }
            else { XCTAssertNil(result, defect) }
            let expected: [Int32] = defect == "last-record" ? [] : (["none", "daemon"].contains(defect) ? [10, 11] : [10])
            XCTAssertEqual(lab.attempts.map(\.pid), expected, defect)
        }
    }

    func testReparentedReplacementOrExecNeverReceivesDelivery() {
        let defects: [(Lab) -> Void] = [
            { $0.daemon.stamp.unique += 1 }, { $0.daemon.parentUnique += 1 }, { $0.daemon.parent = 9 },
            { $0.daemon.stamp.process.startTime += 1 }, { $0.daemon.executable += ".other" },
            { $0.daemon.image.version += 1 }, { $0.record?.nonce = "new" }, { $0.daemon.loaded = "other" }
        ]
        for change in defects {
            let lab = Lab()
            lab.afterStarter = change
            XCTAssertNil(lab.run())
            XCTAssertEqual(lab.attempts, [lab.starter.image])
        }
        for pid: Int32 in [10, 11] {
            let lab = Lab()
            lab.beforeDelivery = { current, requested in
                if requested == pid {
                    if pid == 10 { current.starter.image.version += 1 }
                    else { current.daemon.image.version += 1 }
                }
            }
            XCTAssertNil(lab.run())
            XCTAssertEqual(lab.attempts.last?.version, 3)
            XCTAssertEqual(lab.delivered.map(\.pid), pid == 10 ? [] : [10])
        }
    }
}
#endif
