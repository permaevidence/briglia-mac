import XCTest
@testable import HostKit

extension UpdateInstallTests {
    private func exchanged(_ version: String = "0.1.7") async throws -> SwitchPeer {
        let (swapper, staged, app, _, _) = try await swapWorld(previousStarter: "com.example.briglia.previous")
        let lock = try XCTUnwrap(UpdateLockHold.take(paths, limit: 1))
        defer { lock.release() }
        guard case .verified = swapper.swap(staged, installed: app, runningVersion: version,
                                           runningSequence: 1, holding: lock) else { throw CocoaError(.fileWriteUnknown) }
        staged.discard()
        let p = SwitchPeer(swapper, staged, app, try XCTUnwrap(UpdateTransactionFile.read(paths).value))
        p.build = .previous
        return p
    }

    func testMovedStarterNeedsItsOwnHashAndCurrentStagingFolder() async throws {
        let p = try await exchanged()
        let t = try XCTUnwrap(p.record)
        let path = p.app.appendingPathComponent(UpdateStagedCheck.starterPath).path
        let moved = p.staged.app.appendingPathComponent(UpdateStagedCheck.starterPath).path
        let hash = t.previous.starterCDHash
        func accepted(_ file: String, _ loaded: String) -> Bool {
            DriverConfig.liveStarter(path, hash: hash, updater: p.swapper) { $0 == file ? loaded : nil }
        }
        XCTAssertTrue(accepted(path, hash))
        XCTAssertFalse(accepted(path, t.new.starterCDHash))
        XCTAssertTrue(accepted(moved, hash))
        XCTAssertFalse(accepted(moved, t.new.starterCDHash))
        XCTAssertFalse(accepted(moved + ".copy", hash))

        var other = t
        other.txn = UUID().uuidString.lowercased()
        XCTAssertFalse(DriverConfig.liveStarter(path, hash: hash, updater: p.swapper) { file in
            guard file == moved else { return nil }
            XCTAssertTrue(UpdateTransactionFile.write(other, paths))
            return hash
        })
        other.stagingName += "-another"
        // Even a log path still pointing to the running file grants nothing.
        XCTAssertTrue(UpdateTransactionFile.write(other, paths))
        XCTAssertFalse(accepted(moved, hash))
        other = t
        other.stagingInode += 1
        XCTAssertTrue(UpdateTransactionFile.write(other, paths))
        XCTAssertFalse(accepted(moved, hash))
        other = t
        other.previous.starterCDHash = t.new.starterCDHash
        XCTAssertTrue(UpdateTransactionFile.write(other, paths))
        XCTAssertFalse(accepted(moved, hash))
        other = t
        other.installed += ".other"
        XCTAssertTrue(UpdateTransactionFile.write(other, paths))
        XCTAssertFalse(accepted(moved, hash))
        other = t
        other.phase = .complete
        XCTAssertTrue(UpdateTransactionFile.write(other, paths))
        XCTAssertFalse(accepted(moved, hash))
    }

    /// The published snapshot has no rows. Only the independent roster and
    /// the direct status know what the other assistant is doing.
    private final class Handover: @unchecked Sendable {
        let p: SwitchPeer
        let main = UUID().uuidString.lowercased()
        let work = UUID().uuidString.lowercased()
        var extra = "free"
        var task: Bool? = false
        var revision = 7
        var missingRow = false
        var silence = false
        var startsDuringFlush = false
        var pendingAfterRefusal = false
        var refusal = "supervised"
        var code = "refused"
        var single = false
        var requests: [Date] = []

        init(_ p: SwitchPeer) { self.p = p }

        var status: [String: Any] {
            let facts: [String: Any] = ["runner_api": 1, "registry": true, "has_extras": !single,
                                        "main_generation": main, "supervisor": true]
            let rows = [["id": "work", "generation": work, "state": extra]]
            let activity: [String: Any] = ["schema": 1, "main_generation": main, "revision": revision, "extras": rows]
            var reply: [String: Any] = [
                "type": "host_status_result", "instance_id": "first", "pid": 42, "start_time": 30, "image": 1,
                "owner": ["kind": "host"], "data_root": "/example/data", "assistants": facts,
                "activity": ["state": "idle", "since": 30, "turns_started": 1, "turns_finished": 1] as [String: Any],
                "display_activity": activity
            ]
            if let task { reply["task"] = ["active": task] }
            return reply
        }

        func pass(_ expected: UpdateSwitchResult, interrupt: Bool = false,
                  file: StaticString = #filePath, line: UInt = #line) async {
            let window = p.window()
            window.stopAt = { interrupt && $0 == "restartRequested" }
            var starter = UpdateStarter(enabled: { self.p.enabled }, request: { [self] requirement, operation in
                guard var reply = p.answer(requirement, operation) else { return nil }
                if operation == .beginSwitch {
                    if pendingAfterRefusal { p.pending = .init(id: "other", kind: "move", phase: "handover") }
                    return HostReply(code: code, refusal: refusal)
                }
                reply.snapshot?.observed = true
                reply.snapshot?.starter = "previous"
                reply.snapshot?.adoption = .init(executable: "/example/bin/tool", dataRoot: "/example/data",
                    hostedConsent: true, hostedEstablished: true, permissionsPassed: "less", cliVersion: "0.2.87")
                reply.snapshot?.owner = OwnerStatus.decode(status)
                reply.snapshot?.ownerIsOwnChild = true
                reply.snapshot?.ownerParentedHere = true
                return reply
            }, launches: { self.p.launches() }, restore: { false })
            starter.roster = { [self] _ in
                var list = ["default": main, "work": work]
                if missingRow { list["third"] = UUID().uuidString.lowercased() }
                return (7, list)
            }
            starter.status = { [self] _ in
                if startsDuringFlush, p.record?.starterRestarts != nil { extra = "working" }
                return silence ? nil : status
            }
            starter.tools = UpdateTools { [self] program, arguments, _ in
                XCTAssertEqual(program, "/bin/launchctl")
                XCTAssertEqual(arguments, ["kill", "SIGTERM", "gui/\(getuid())/\(Flavor.hostLabel)"])
                XCTAssertEqual(p.record?.phase, .switched)
                XCTAssertEqual(p.record?.starterRestartAt, p.time)
                XCTAssertEqual(p.record?.starterRuns, p.runs)
                requests.append(p.time)
                return (0, "", "")
            }
            let result = await window.windowPass(installed: p.app, starter: starter)
            XCTAssertEqual(result, expected, file: file, line: line)
        }
    }

    func testSupervisedWaitsForEveryAssistantAndUnknownActivity() async throws {
        let h = Handover(try await exchanged("0.1.6"))
        for state in ["working", "unknown", "future", ""] {
            h.extra = state
            await h.pass(.waitingForIdle)
        }
        h.extra = "free"
        h.task = true
        await h.pass(.waitingForIdle)
        h.task = nil
        await h.pass(.waitingForIdle)
        h.task = false
        h.revision = 8
        await h.pass(.waitingForIdle)
        h.revision = 7
        h.missingRow = true
        await h.pass(.waitingForIdle)
        h.missingRow = false
        h.silence = true
        await h.pass(.waitingForIdle)
        XCTAssertTrue(h.requests.isEmpty)
        XCTAssertNil(h.p.record?.starterRestarts)
        h.silence = false
        h.p.time.addTimeInterval(3600)
        await h.pass(.waiting)
        XCTAssertEqual(h.requests, [h.p.time])
        XCTAssertEqual(h.p.record?.starterRestarts, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.p.staged.app.path))
        h.p.build = .new
        await h.pass(.done)
        XCTAssertEqual(h.p.record?.phase, .complete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.p.staged.app.path))
    }

    func testOnlySupervisedWithNoPendingOperationCanRestart() async throws {
        let h = Handover(try await exchanged())
        h.refusal = "stale"
        await h.pass(.waiting)
        h.refusal = "supervised"
        h.code = "error"
        await h.pass(.waiting)
        h.code = "refused"
        h.single = true
        await h.pass(.waiting)
        h.single = false
        h.pendingAfterRefusal = true
        await h.pass(.waitingForIdle)
        await h.pass(.waiting)
        XCTAssertTrue(h.requests.isEmpty)
        XCTAssertEqual(h.p.record?.phase, .verified)
    }

    func testStarterBeforeMultipleAssistantsKeepsNormalSwitch() async throws {
        let h = Handover(try await exchanged("0.1.5"))
        await h.pass(.waiting)
        XCTAssertEqual(h.p.record?.phase, .verified)
        h.code = "recorded"
        await h.pass(.waiting)
        XCTAssertTrue(h.requests.isEmpty)
        XCTAssertEqual(h.p.record?.phase, .switched)
        h.p.build = .new
        await h.pass(.done)
        XCTAssertEqual(h.p.record?.phase, .complete)
    }

    func testInterruptedRestartChargesAttemptBeforeLaunchdAndRechecksIdle() async throws {
        let h = Handover(try await exchanged())
        await h.pass(.waiting, interrupt: true)
        XCTAssertTrue(h.requests.isEmpty)
        XCTAssertEqual(h.p.record?.starterRestarts, 1)
        h.p.time.addTimeInterval(29)
        await h.pass(.waiting)
        XCTAssertTrue(h.requests.isEmpty)
        h.p.time.addTimeInterval(1)
        h.extra = "working"
        await h.pass(.waitingForIdle)
        XCTAssertTrue(h.requests.isEmpty)
        h.extra = "free"
        await h.pass(.waiting)
        XCTAssertEqual(h.requests, [h.p.time])
        XCTAssertEqual(h.p.record?.starterRestarts, 2)
        h.p.time.addTimeInterval(29)
        await h.pass(.waiting)
        XCTAssertEqual(h.requests.count, 1)
        h.p.build = .new
        await h.pass(.done)
        XCTAssertEqual(h.p.record?.phase, .complete)
    }

    func testWorkBeginningDuringTheJournalWritePreventsRestart() async throws {
        let h = Handover(try await exchanged())
        h.startsDuringFlush = true
        await h.pass(.waitingForIdle)
        XCTAssertEqual(h.p.record?.starterRestarts, 1)
        XCTAssertTrue(h.requests.isEmpty)
        h.startsDuringFlush = false
        h.extra = "free"
        h.p.time.addTimeInterval(30)
        await h.pass(.waiting)
        XCTAssertEqual(h.requests, [h.p.time])
    }

    func testThreeRestartRequestsThenFiveMinutesForProofC() async throws {
        let h = Handover(try await exchanged())
        let start = h.p.time
        for seconds in [0, 29, 30, 59, 60, 90, 359] {
            h.p.time = start.addingTimeInterval(Double(seconds))
            await h.pass(.waiting)
        }
        XCTAssertEqual(h.requests, [start, start.addingTimeInterval(30), start.addingTimeInterval(60)])
        XCTAssertEqual(h.p.record?.starterRestarts, 3)
        h.p.time.addTimeInterval(1)
        await h.pass(.reopen)
        XCTAssertEqual(h.p.record?.phase, .rolledBack)
        XCTAssertEqual(h.p.record?.swapBacks, 1)
        XCTAssertEqual(UpdateIdentity.at(h.p.app), .pair(try XCTUnwrap(h.p.record).previous.pair))
    }
}
