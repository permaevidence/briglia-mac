import XCTest
import StarterCore
@testable import HostKit

/// The app was replaced by hand: the starter that runs is of another build, and no record of an update says so.
extension UpdateInstallTests {
    private final class Leftover: @unchecked Sendable {
        enum Build { case installed, other, absent }
        static let hash = String(repeating: "a", count: 40)
        let swapper: UpdateSwapper
        let app: URL
        let memory = LeftoverMemory()
        let main = UUID().uuidString.lowercased(), work = UUID().uuidString.lowercased()
        var build = Build.other
        var enabled = true
        var id = "old"
        var several = true
        var capable = true
        var own = true
        var hasLaunch = true
        var silent = false
        var working = false
        /// What the engine says of its own update, and whether it takes new work.
        var update: Any = NSNull()
        var admission = "open"
        var word: String?
        var present = true
        var desired = "running"
        var changesInstance = false
        var pending: Snapshot.Pending?
        var code = "refused"
        var time = Date(timeIntervalSince1970: 1_796_650_000)
        var switches = 0
        var ends: [Date] = []
        var makeWay = UpdateStarter.MakeWay.accepted
        var questions = 0
        /// The launch record's first assistant has ended.
        var ended = false

        init(paths: HostPaths, policy: UpdatePolicy, app: URL) {
            self.app = app
            var time: () -> Date = { Date() }
            swapper = UpdateSwapper(paths: paths, policy: policy,
                                    proofs: UpdateProofs(starter: { _ in false }, window: { _, _, _, _ in false }), now: { time() })
            swapper.identity = { _ in .pair(.init(app: String(repeating: "b", count: 40), starter: Self.hash)) }
            time = { [unowned self] in self.time }
        }

        private var reads = 0
        private var status: [String: Any] {
            ["type": "host_status_result", "admission": admission, "updates": ["schema": 1, "active": update] as [String: Any], "instance_id": changesInstance ? "first-\(reads)" : "first", "pid": 42, "start_time": 30, "image": 1,
             "capabilities": capable ? ["unified_updates"] : [], "owner": ["kind": "host"], "data_root": "/example/data",
             "assistants": ["runner_api": 1, "registry": true, "has_extras": several, "main_generation": main, "supervisor": several] as [String: Any],
             "activity": ["state": "idle", "since": 30, "turns_started": 1, "turns_finished": 1] as [String: Any],
             "task": ["active": false],
             "display_activity": ["schema": 1, "main_generation": main, "revision": 7,
                                  "extras": [["id": "work", "generation": work, "state": word ?? (working ? "working" : "free")]]] as [String: Any]]
        }

        func look(_ expected: LeftoverLook, file: StaticString = #filePath, line: UInt = #line) async {
            let base = Flavor.peerRequirement(identifier: Flavor.hostLabel)
            var starter = UpdateStarter(enabled: { self.enabled }, request: { [self] requirement, request in
                let wanted: String
                switch build {
                case .installed: wanted = base + " and cdhash H\"\(Self.hash)\""
                case .other: wanted = base + " and !(cdhash H\"\(Self.hash)\")"
                case .absent: return nil
                }
                guard requirement == wanted else { return nil }
                if request == .beginSwitch {
                    switches += 1
                    if silent { return nil }
                    if code == "recorded" { pending = .init(id: "switch", kind: "switch", phase: "handover", whenIdle: true) }
                    return HostReply(code: code, refusal: code == "refused" ? "supervised" : nil)
                }
                XCTAssertEqual(request, .snapshot)
                reads += 1
                var s = Snapshot.empty(at: 1)
                s.starter = id
                s.observed = true
                s.pending = pending
                s.adoption = .init(executable: "/example/bin/tool", dataRoot: "/example/data", hostedConsent: true,
                                   hostedEstablished: true, permissionsPassed: "full", cliVersion: "0.2.88")
                s.owner = present ? OwnerStatus.decode(status) : nil
                s.desired = desired
                s.ownerIsOwnChild = own
                s.launch = hasLaunch ? Snapshot.Launch(phase: "running") : nil
                s.ownerParentedHere = true
                return HostReply(code: "ok", snapshot: s)
            }, launches: { nil }, restore: { false })
            starter.roster = { [self] _ in (7, ["default": main, "work": work]) }
            starter.status = { [self] _ in status }
            starter.makeWay = { [self] _ in questions += 1; return makeWay }
            starter.launched = { [self] _ in (ProcessIdentity(pid: 42, startTime: 30, boot: "boot"), ended) }
            starter.tools = UpdateTools { [self] program, arguments, _ in
                XCTAssertEqual(program, "/bin/launchctl")
                XCTAssertEqual(arguments, ["kill", "SIGTERM", "gui/\(getuid())/\(Flavor.hostLabel)"])
                ends.append(time)
                return (0, "", "")
            }
            let result = await swapper.leftoverPass(installed: app, starter: starter, memory: memory)
            XCTAssertEqual(result, expected, file: file, line: line)
        }
    }

    private func leftover() -> Leftover {
        Leftover(paths: paths, policy: policy(), app: scratch.appendingPathComponent("Briglia.app"))
    }

    private func record(_ kind: OperationKind, id: String) throws {
        XCTAssertTrue(JSONFile.write(PendingOperation(id: id, kind: kind, phase: .recorded, counterAtRecord: 1, at: 1), to: paths.pending))
    }

    func testLeftoverStarterIsEndedOnceEveryAssistantIsFree() async throws {
        let l = leftover()
        l.working = true
        await l.look(.waitingForIdle)
        XCTAssertTrue(l.ends.isEmpty)
        l.working = false
        await l.look(.restarting)
        XCTAssertEqual(l.ends, [l.time])
        // launchd has not started the installed build yet.
        l.time.addTimeInterval(5)
        l.build = .absent
        await l.look(.restarting)
        l.build = .installed
        await l.look(.settled)
        XCTAssertEqual(l.ends.count, 1)
    }

    func testLeftoverStarterAloneHandsOverByItselfAndACancelStays() async throws {
        // Off, or an engine from before the question: the old starter does it by itself.
        let l = leftover()
        l.several = false
        l.capable = false
        l.code = "recorded"
        await l.look(.later)
        XCTAssertEqual(l.pending?.kind, "switch")
        await l.look(.later)
        l.pending = nil
        await l.look(.settled)
        await l.look(.settled)
        XCTAssertEqual(l.switches, 1)
        XCTAssertTrue(l.ends.isEmpty)
    }

    /// Everybody looks free, but the engine still has a command in the background or a message to send.
    func testTheEngineDecidesWhetherALeftoverStarterCanEnd() async throws {
        let l = leftover()
        l.makeWay = .busy
        for asked in 1...4 {
            await l.look(.waitingForIdle)
            await l.look(.waitingForIdle)
            XCTAssertEqual(l.questions, asked, "asked every 30 seconds at most")
            l.time.addTimeInterval(30)
        }
        XCTAssertTrue(l.ends.isEmpty)
        l.makeWay = .notKnown
        await l.look(.waitingForIdle)
        l.time.addTimeInterval(60)
        await l.look(.restartMac)
        XCTAssertTrue(l.ends.isEmpty)
        l.makeWay = .accepted
        l.time.addTimeInterval(30)
        await l.look(.restarting)
        XCTAssertEqual(l.ends, [l.time])
    }

    /// Its yes got lost. It ends, and the old starter doesn't start it again beside the others.
    func testALeftoverStarterWithoutItsFirstAssistantIsEnded() async throws {
        let l = leftover()
        l.present = false
        await l.look(.later)
        XCTAssertTrue(l.ends.isEmpty)
        l.ended = true
        await l.look(.restarting)
        XCTAssertEqual(l.ends, [l.time])
        XCTAssertEqual(l.questions, 0)
    }

    /// The old starter would only ask it whether it is idle, and its command in the background would be cut off.
    func testOneAssistantAloneIsAskedByTheWindowToo() async throws {
        let l = leftover()
        l.several = false
        l.code = "recorded"
        l.makeWay = .busy
        await l.look(.waitingForIdle)
        l.time.addTimeInterval(600)
        await l.look(.waitingForIdle)
        XCTAssertTrue(l.ends.isEmpty)
        l.makeWay = .accepted
        l.time.addTimeInterval(30)
        await l.look(.restarting)
        XCTAssertEqual(l.ends, [l.time])
        XCTAssertEqual(l.switches, 0)
        XCTAssertEqual(l.questions, 3)
    }

    /// One missed answer: the old starter finds the first assistant again at its next look, and would ask it for less.
    func testAFirstAssistantThatIsNotSeenIsNotLeftToTheOldStarter() async throws {
        let l = leftover()
        l.several = false
        l.code = "recorded"
        l.present = false
        await l.look(.later)
        l.present = true
        l.makeWay = .busy
        await l.look(.waitingForIdle)
        XCTAssertEqual(l.questions, 1)
        l.present = false
        l.time.addTimeInterval(30)
        await l.look(.later)
        l.present = true
        await l.look(.waitingForIdle)
        XCTAssertEqual(l.questions, 2)
        // Seen, but not as its own, although the one it launched still runs.
        l.own = false
        await l.look(.later)
        l.own = true
        XCTAssertTrue(l.ends.isEmpty)
        l.makeWay = .accepted
        l.time.addTimeInterval(30)
        await l.look(.restarting)
        XCTAssertEqual(l.ends, [l.time])
        XCTAssertEqual(l.switches, 0)
    }

    /// Nothing ends that one. The old starter just leaves.
    func testAnEngineStartedByAnotherIsLeftAlone() async throws {
        let l = leftover()
        l.several = false
        l.own = false
        l.hasLaunch = false
        l.code = "recorded"
        await l.look(.later)
        XCTAssertEqual(l.switches, 1)
        XCTAssertEqual(l.questions, 0)
        XCTAssertTrue(l.ends.isEmpty)
    }

    func testALeftoverStarterThatCanNoLongerHandOverAsksForARestartOfTheMac() async throws {
        let stuck = leftover()
        stuck.pending = .init(id: "switch", kind: "switch", phase: "handover", whenIdle: true, decision: "busy")
        await stuck.look(.later)
        stuck.time.addTimeInterval(600)
        await stuck.look(.later)
        stuck.pending?.decision = nil
        stuck.pending?.unanswered = 60
        await stuck.look(.later)
        stuck.time.addTimeInterval(60)
        await stuck.look(.restartMac)
        let silent = leftover()
        silent.several = false
        silent.capable = false
        silent.silent = true
        await silent.look(.later)
        silent.time.addTimeInterval(60)
        await silent.look(.restartMac)
        XCTAssertTrue(stuck.ends.isEmpty && silent.ends.isEmpty)
    }

    func testLeftoverStarterWithAnOffThatWaitsIsEnded() async throws {
        let l = leftover()
        l.pending = .init(id: "off", kind: "stop", phase: "sent")
        try record(.stop, id: "off")
        l.working = true
        await l.look(.waitingForIdle)
        l.working = false
        await l.look(.restarting)
        XCTAssertEqual(l.ends.count, 1)
        XCTAssertEqual(l.switches, 0)
        XCTAssertEqual(l.questions, 0, "an Off is the user's own wish")
        let other = leftover()
        other.pending = .init(id: "pairing", kind: "pairing", phase: "starting")
        await other.look(.later)
        XCTAssertTrue(other.ends.isEmpty)
    }

    func testLeftoverStarterStaysWhileTheEngineIsUpdatedOrTakesNothingNew() async throws {
        let l = leftover()
        let start = l.time
        l.update = ["id": "engine", "state": "waiting"]
        await l.look(.waitingForIdle)
        // However long it takes: this is no reason to restart the Mac.
        l.time = start.addingTimeInterval(600)
        await l.look(.waitingForIdle)
        l.update = NSNull()
        l.admission = "closed"
        await l.look(.waitingForIdle)
        XCTAssertTrue(l.ends.isEmpty)
        l.admission = "open"
        await l.look(.restarting)
        XCTAssertEqual(l.ends.count, 1)
    }

    func testLeftoverStarterStaysWhileAnotherOperationIsRecorded() async throws {
        let l = leftover()
        try record(.start, id: "new")
        await l.look(.later)
        XCTAssertTrue(l.ends.isEmpty)
        try FileManager.default.removeItem(at: paths.pending)
        await l.look(.restarting)
        XCTAssertEqual(l.ends.count, 1)
    }

    func testAMinuteWithoutKnowingAnythingAsksForARestartOfTheMac() async throws {
        let l = leftover()
        let start = l.time
        l.word = "not_known"
        for (seconds, expected) in [(0, LeftoverLook.waitingForIdle), (59, .waitingForIdle), (60, .restartMac), (65, .restartMac)] {
            l.time = start.addingTimeInterval(Double(seconds))
            await l.look(expected)
        }
        XCTAssertTrue(l.ends.isEmpty)
        // One that works is no doubt, and the minute starts anew.
        l.word = "working"
        await l.look(.waitingForIdle)
        l.word = "not_known"
        await l.look(.waitingForIdle)
        l.word = nil
        await l.look(.restarting)
        XCTAssertEqual(l.ends.count, 1)

        let gone = leftover()
        gone.present = false
        await gone.look(.later)
        gone.time.addTimeInterval(60)
        await gone.look(.restartMac)
        let off = leftover()
        off.present = false
        off.desired = "stopped"
        await off.look(.later)
        off.time.addTimeInterval(600)
        await off.look(.later)
        XCTAssertTrue(gone.ends.isEmpty && off.ends.isEmpty)
    }

    func testLeftoverStarterThatStaysIsAskedThreeTimesThenTheMacHasToRestart() async throws {
        let l = leftover()
        let start = l.time
        for seconds in [0, 29, 30, 59, 60, 89] {
            l.time = start.addingTimeInterval(Double(seconds))
            await l.look(.restarting)
        }
        XCTAssertEqual(l.ends, [0, 30, 60].map { start.addingTimeInterval($0) })
        l.time = start.addingTimeInterval(90)
        await l.look(.restartMac)
        XCTAssertEqual(l.ends.count, 3)
        l.build = .installed
        await l.look(.settled)
    }

    func testAnotherCopysStarterIsNotEndedAgain() async throws {
        let l = leftover()
        await l.look(.restarting)
        l.id = "from another copy"
        l.time.addTimeInterval(40)
        await l.look(.settled)
        XCTAssertEqual(l.ends.count, 1)
        // The same where the starter handed over by itself.
        let alone = leftover()
        alone.several = false
        alone.capable = false
        alone.code = "recorded"
        await alone.look(.later)
        alone.id = "from another copy"
        alone.pending = nil
        await alone.look(.settled)
        await alone.look(.settled)
        XCTAssertEqual(alone.switches, 1)
    }

    func testNothingIsEndedWithoutProofOfALeftoverStarter() async throws {
        let l = leftover()
        l.build = .installed
        await l.look(.settled)
        l.build = .absent
        await l.look(.later)
        l.time.addTimeInterval(60)
        await l.look(.settled)
        l.build = .other
        l.enabled = false
        await l.look(.settled)
        l.enabled = true
        l.changesInstance = true
        await l.look(.waitingForIdle)
        l.changesInstance = false
        let lock = try XCTUnwrap(UpdateLockHold.take(paths, limit: 1))
        await l.look(.later)
        lock.release()
        XCTAssertTrue(l.ends.isEmpty)
        XCTAssertEqual(l.switches, 0)
        XCTAssertEqual(l.questions, 0)
    }

    func testAnUnfinishedUpdateHandsOverByItsOwnRules() async throws {
        let (swapper, staged, app, _, _) = try await swapWorld(previousStarter: "com.example.briglia.previous")
        guard case .verified = try swapHolding(swapper, staged, app) else { return XCTFail("not exchanged") }
        staged.discard()
        let l = Leftover(paths: paths, policy: policy(), app: app)
        await l.look(.settled)
        XCTAssertTrue(l.ends.isEmpty)
        XCTAssertEqual(l.switches, 0)
    }
}
