import XCTest
@testable import HostKit
import StarterCore

extension UpdateInstallTests {
    /// Each window has its own build policy. The peer changes only between awaited passes.
    final class SwitchPeer: @unchecked Sendable {
        enum Build { case new, previous, other, absent }
        var build = Build.new
        var enabled = true
        var runs = 7
        var launchOutput: String?
        var pending: Snapshot.Pending?
        var reply: String? = "recorded"
        var time = Date(timeIntervalSince1970: 1_796_650_000)
        var requests: [(String, HostRequest)] = []
        var restores = 0
        var restoreSucceeds = true
        var onAnswer: () -> Void = {}
        var onRestore: () -> Void = {}
        let current: String
        let previous: String
        let neither: String
        let app: URL
        let staged: StagedUpdate
        let swapper: UpdateSwapper
        let updatedPolicy: UpdatePolicy

        init(_ swapper: UpdateSwapper, _ staged: StagedUpdate, _ app: URL, _ t: UpdateTransaction) {
            self.swapper = swapper; self.staged = staged; self.app = app
            var policy = swapper.policy
            policy.buildSequence = t.new.sequence
            policy.buildVersion = t.new.version
            updatedPolicy = policy
            let base = Flavor.peerRequirement(identifier: Flavor.hostLabel)
            current = base + " and cdhash H\"\(t.new.starterCDHash)\""
            previous = base + " and cdhash H\"\(t.previous.starterCDHash)\""
            neither = base + " and !(cdhash H\"\(t.new.starterCDHash)\" or cdhash H\"\(t.previous.starterCDHash)\")"
        }

        var record: UpdateTransaction? { UpdateTransactionFile.read(swapper.paths).value }
        var switches: [String] { requests.filter { $0.1 == .beginSwitch }.map { $0.0 } }

        func answer(_ requirement: String, _ request: HostRequest) -> HostReply? {
            requests.append((requirement, request))
            let wanted: String
            switch build {
            case .new: wanted = current
            case .previous: wanted = previous
            case .other: wanted = neither
            case .absent: return nil
            }
            guard requirement == wanted else { return nil }
            onAnswer()
            if request == .beginSwitch { return reply.map { HostReply(code: $0) } }
            XCTAssertEqual(request, .snapshot)
            var s = Snapshot.empty(at: 1)
            s.pending = pending
            return HostReply(code: "ok", snapshot: s)
        }

        func launches() -> UpdateStarter.Launches? {
            let state = build == .absent ? "waiting" : "running"
            let output = launchOutput ?? "\tstate = \(state)\n\truns = \(runs)\n"
            return .read(using: UpdateTools { _, _, _ in (0, output, "") })
        }

        func window(restored: Bool = false) -> UpdateSwapper {
            UpdateSwapper(paths: swapper.paths, policy: restored ? swapper.policy : updatedPolicy,
                          proofs: swapper.proofs, now: { self.time })
        }

        func pass(_ expected: UpdateSwitchResult, restored: Bool = false, file: StaticString = #filePath, line: UInt = #line) async {
            let starter = UpdateStarter(enabled: { self.enabled }, request: { self.answer($0, $1) },
                                        launches: { self.launches() }, restore: {
                XCTAssertEqual(self.record?.phase, .rolledBack)
                self.restores += 1
                self.onRestore()
                return self.restoreSucceeds
            })
            // As on a fresh opening of the window, only the journal survives between passes.
            let result = await window(restored: restored).windowPass(installed: app, starter: starter, memory: SwitchMemory())
            XCTAssertEqual(result, expected, file: file, line: line)
        }

        func finishRollback() async {
            XCTAssertEqual(restores, 0)
            XCTAssertEqual(record?.restoreStarter, true)
            await pass(.done, restored: true)
            XCTAssertEqual(restores, 1)
            XCTAssertNil(record?.restoreStarter)
        }
    }

    private func verifiedPeer() async throws -> SwitchPeer {
        let (swapper, staged, app, _, _) = try await swapWorld(previousStarter: "com.example.briglia.previous")
        guard case .verified = try swapHolding(swapper, staged, app) else { throw CocoaError(.fileWriteUnknown) }
        staged.discard()
        let t = try XCTUnwrap(UpdateTransactionFile.read(paths).value)
        XCTAssertNotEqual(t.previous.starterCDHash, t.new.starterCDHash)
        return SwitchPeer(swapper, staged, app, t)
    }

    func testAnAlreadyRunningNewStarterCompletesTheTransaction() async throws {
        let p = try await verifiedPeer()
        await p.pass(.done)
        XCTAssertEqual(p.requests.map { $0.0 }, [p.current])
        XCTAssertEqual(p.requests.map { $0.1 }, [.snapshot])
        XCTAssertEqual(p.record?.phase, .complete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: p.staged.folder.path))
    }

    #if DRIVER
    func testVMStoryProofCMismatchUsesTheNormalPeerChecksAndRestores() async throws {
        let p = try await verifiedPeer()
        var starter = UpdateStarter(enabled: { true }, request: { p.answer($0, $1) },
                                    launches: { p.launches() }, restore: {
            XCTAssertEqual(p.record?.phase, .rolledBack)
            p.restores += 1
            return true
        })
        starter.injectMismatch = { true }
        let result = await p.window().windowPass(installed: p.app, starter: starter, memory: SwitchMemory())
        XCTAssertEqual(result, .reopen)
        XCTAssertEqual(p.requests.map { $0.0 }, [p.current, p.previous, p.neither])
        XCTAssertEqual(p.record?.swapBacks, 1)
        await p.finishRollback()
        XCTAssertEqual(UpdateIdentity.at(p.app), .pair(try XCTUnwrap(p.record).previous.pair))
    }
    #endif

    func testOnlyTheRestoredWindowCanFinishAProofCRollback() async throws {
        let p = try await verifiedPeer()
        p.build = .other
        await p.pass(.reopen)
        // The displaced window can no longer see its background item after the swap-back.
        p.enabled = false
        await p.pass(.reopen)
        XCTAssertEqual(p.restores, 0)
        XCTAssertEqual(p.record?.restoreStarter, true)

        p.enabled = true
        p.restoreSucceeds = false
        await p.pass(.waiting, restored: true)
        XCTAssertEqual(p.record?.restoreStarter, true)
        p.restoreSucceeds = true
        await p.pass(.done, restored: true)
        XCTAssertNil(p.record?.restoreStarter)
        await p.pass(.done, restored: true)
        XCTAssertEqual(p.restores, 2)
        XCTAssertEqual(p.record?.swapBacks, 1)
    }

    func testDisablingTheItemBeforeTheRestoredWindowOpensPreventsRegistration() async throws {
        let p = try await verifiedPeer()
        p.build = .other
        await p.pass(.reopen)
        p.enabled = false
        await p.pass(.done, restored: true)
        XCTAssertEqual(p.restores, 0)
        XCTAssertNil(p.record?.restoreStarter)
        XCTAssertEqual(p.record?.phase, .rolledBack)
    }

    func testFailedRegistrationRetriesAfterUnregisterEvenInAnotherWindow() async throws {
        let p = try await verifiedPeer()
        p.build = .other
        await p.pass(.reopen)
        XCTAssertNil(p.record?.registrationStarted)
        p.onRestore = { [unowned p] in
            XCTAssertEqual(p.record?.registrationStarted, true)
            p.enabled = false  // unregister succeeded, register failed
        }
        p.restoreSucceeds = false
        await p.pass(.waiting, restored: true)
        XCTAssertFalse(p.enabled)
        XCTAssertEqual(p.record?.restoreStarter, true)

        p.onRestore = { [unowned p] in p.enabled = true }
        p.restoreSucceeds = true
        await p.pass(.done, restored: true)
        XCTAssertTrue(p.enabled)
        XCTAssertEqual(p.restores, 2)
        XCTAssertNil(p.record?.registrationStarted)
        XCTAssertNil(p.record?.restoreStarter)
        XCTAssertEqual(p.record?.swapBacks, 1)
    }

    func testTheOldStarterIsAskedToSwitchOnlyWhenItIsThePreviousBuild() async throws {
        let p = try await verifiedPeer()
        p.build = .previous
        p.pending = .init(id: "other", kind: "move", phase: "handover")
        await p.pass(.waiting)
        XCTAssertEqual(p.requests.map { $0.0 }, [p.current, p.previous])
        XCTAssertTrue(p.switches.isEmpty)
        p.pending = nil
        p.reply = "nothing"
        await p.pass(.waiting)
        p.reply = "recorded"
        await p.pass(.waiting)
        XCTAssertEqual(p.record?.phase, .switched)
        XCTAssertEqual(p.switches, [p.previous, p.previous])
        p.pending = .init(id: "switch", kind: "switch", phase: "handover")
        await p.pass(.waiting)
        p.build = .new
        await p.pass(.done)
        XCTAssertEqual(p.switches.count, 2)
    }

    func testALostSwitchReplyIsAskedAgainAndNothingIsRemoved() async throws {
        let p = try await verifiedPeer()
        p.build = .previous
        p.reply = nil
        for _ in 1 ... 4 { await p.pass(.waiting) }
        XCTAssertEqual(p.switches, Array(repeating: p.previous, count: 4))
        XCTAssertEqual(UpdateIdentity.at(p.staged.app), .pair(try XCTUnwrap(p.record).previous.pair))
        XCTAssertEqual(p.restores, 0)
    }

    func testThePreviousCopyIsRemovedOnlyAfterProofCAndItsIdentityCheck() async throws {
        let p = try await verifiedPeer()
        p.build = .absent
        await p.pass(.waiting)
        XCTAssertTrue(FileManager.default.fileExists(atPath: p.staged.app.path))
        p.build = .new
        let info = p.staged.app.appendingPathComponent("Contents/Info.plist")
        p.onAnswer = { try? Data("changed".utf8).write(to: info) }
        await p.pass(.damaged)
        XCTAssertEqual(p.record?.phase, .damaged)
        XCTAssertEqual(try Data(contentsOf: info), Data("changed".utf8))
        // A later window sees the damage the first process already journalled.
        await p.pass(.damaged)
        XCTAssertEqual(UpdateStaging.cleanUp(paths), 1)
    }

    func testAStarterOfNeitherBuildRollsBackWithinTheBound() async throws {
        let p = try await verifiedPeer()
        p.build = .absent
        await p.pass(.waiting)
        p.time.addTimeInterval(299)
        p.build = .other
        await p.pass(.reopen)
        XCTAssertEqual(p.requests.last?.0, p.neither)
        XCTAssertTrue(p.switches.isEmpty)
        XCTAssertEqual(p.record?.phase, .rolledBack)
        XCTAssertEqual(p.record?.swapBacks, 1)
        XCTAssertEqual(UpdateIdentity.at(p.app), .pair(try XCTUnwrap(p.record).previous.pair))
        await p.finishRollback()
        await p.pass(.done, restored: true)
        XCTAssertEqual(p.restores, 1)
    }

    func testTheFiveMinutesDoNotStartAgainWithAnotherWindow() async throws {
        let p = try await verifiedPeer()
        p.build = .absent
        await p.pass(.waiting)
        p.time.addTimeInterval(301)
        await p.pass(.reopen)
        await p.finishRollback()
        XCTAssertEqual(p.record?.phase, .rolledBack)
    }

    func testProofCOnTheFirstPassAfterTheDeadlineStillCompletesTheSwitch() async throws {
        let p = try await verifiedPeer()
        p.build = .absent
        await p.pass(.waiting)
        p.time.addTimeInterval(301)
        p.runs += 4
        p.build = .new
        await p.pass(.done)
        XCTAssertEqual(p.restores, 0)
        XCTAssertEqual(p.record?.phase, .complete)
    }

    func testAnHourWaitingForIdleLeavesFiveMinutesForProofC() async throws {
        let p = try await verifiedPeer()
        p.build = .previous
        await p.pass(.waiting)
        XCTAssertEqual(p.record?.phase, .switched)
        XCTAssertEqual(p.record?.starterRuns, p.runs)
        XCTAssertNil(p.record?.switchedAt)
        p.pending = .init(id: "switch", kind: "switch", phase: "handover")
        for _ in 1 ... 6 {
            p.time.addTimeInterval(600)
            await p.pass(.waiting)
        }
        XCTAssertEqual(p.switches, [p.previous])
        p.build = .absent
        await p.pass(.waiting)
        XCTAssertEqual(p.record?.switchedAt, p.time)
        p.runs += 2
        p.time.addTimeInterval(20)
        await p.pass(.waiting)
        XCTAssertEqual(p.restores, 0)
        p.runs += 1
        p.time.addTimeInterval(10)
        await p.pass(.reopen)
        await p.finishRollback()
        XCTAssertEqual(UpdateIdentity.at(p.app), .pair(try XCTUnwrap(p.record).previous.pair))
    }

    func testThreeLaunchesThatFailedWhileTheWindowWasClosedCountAtReopening() async throws {
        let p = try await verifiedPeer()
        p.build = .previous
        await p.pass(.waiting)
        p.time.addTimeInterval(3600)
        p.build = .absent
        p.runs += 3
        await p.pass(.reopen)
        XCTAssertEqual(p.record?.switchedAt, p.time)
        XCTAssertEqual(p.record?.phase, .rolledBack)
        await p.finishRollback()
        XCTAssertEqual(UpdateIdentity.at(p.app), .pair(try XCTUnwrap(p.record).previous.pair))
    }

    func testAMissedReplyWhileThePreviousStarterIsBusyDoesNotUseUpTheWait() async throws {
        let p = try await verifiedPeer()
        p.build = .previous
        await p.pass(.waiting)
        p.build = .absent
        await p.pass(.waiting)
        p.time.addTimeInterval(5)
        p.build = .previous
        p.pending = .init(id: "switch", kind: "switch", phase: "handover")
        await p.pass(.waiting)
        XCTAssertNil(p.record?.switchedAt)
        p.time.addTimeInterval(600)
        p.build = .absent
        await p.pass(.waiting)
        XCTAssertEqual(p.record?.switchedAt, p.time)
        XCTAssertEqual(p.record?.starterRuns, p.runs)
        p.build = .new
        await p.pass(.done)
        XCTAssertEqual(p.restores, 0)
    }

    func testUnreadableLaunchCountsWaitExactlyFiveMinutesForProofC() async throws {
        let p = try await verifiedPeer()
        p.launchOutput = "\tstate = waiting\n\tlaunches = 17\n"
        XCTAssertNil(p.launches())
        p.build = .previous
        await p.pass(.waiting)
        p.time.addTimeInterval(3600)
        p.build = .absent
        await p.pass(.waiting)
        XCTAssertEqual(p.record?.switchedAt, p.time)
        p.launchOutput = "\tstate = waiting\n\truns = 17\n\truns = 18\n"
        XCTAssertNil(p.launches())
        p.time.addTimeInterval(299)
        await p.pass(.waiting)
        XCTAssertNil(p.record?.starterRuns)
        XCTAssertEqual(p.restores, 0)
        p.launchOutput = "\truns = 19\n"
        XCTAssertNil(p.launches())
        p.time.addTimeInterval(1)
        await p.pass(.reopen)
        await p.finishRollback()
        XCTAssertEqual(p.record?.phase, .rolledBack)
        XCTAssertEqual(UpdateIdentity.at(p.app), .pair(try XCTUnwrap(p.record).previous.pair))
    }

    func testThreeFailedLaunchesRollBackAndReRegisterThePreviousStarter() async throws {
        let p = try await verifiedPeer()
        p.build = .previous
        await p.pass(.waiting)
        p.build = .absent
        for _ in 1 ... 4 { await p.pass(.waiting) }  // missed replies to the same run
        p.runs += 2
        await p.pass(.waiting)
        XCTAssertEqual(p.restores, 0)
        p.runs += 1
        await p.pass(.reopen)
        await p.finishRollback()
        XCTAssertEqual(p.record?.phase, .rolledBack)
        XCTAssertEqual(UpdateIdentity.at(p.app), .pair(try XCTUnwrap(p.record).previous.pair))
    }

    func testOnlyFinishedRunsCountAsFailedLaunches() {
        func read(_ state: String) -> UpdateStarter.Launches? {
            .read(using: UpdateTools { _, _, _ in (0, "\tstate = \(state)\n\truns = 17\n\t\truns = 42\n", "") })
        }
        XCTAssertEqual(read("running")?.ended, 16)
        XCTAssertEqual(read("spawn scheduled")?.ended, 17)
        XCTAssertNil(read("unknown"))
    }

    func testProofCCannotCompleteIfRegistrationDisappearsDuringTheReply() async throws {
        let p = try await verifiedPeer()
        p.onAnswer = { [unowned p] in p.enabled = false }
        await p.pass(.waiting)
        XCTAssertEqual(p.requests.map { $0.0 }, [p.current])
        XCTAssertEqual(p.record?.phase, .switched)
        XCTAssertTrue(FileManager.default.fileExists(atPath: p.staged.app.path))

        p.onAnswer = {}
        p.enabled = true
        await p.pass(.done)
        XCTAssertEqual(p.record?.phase, .complete)
    }

    func testADisabledBackgroundItemWaitsAndNeverRollsBack() async throws {
        let p = try await verifiedPeer()
        p.enabled = false
        p.build = .other
        await p.pass(.waiting)
        p.runs += 9
        p.time.addTimeInterval(3600)
        await p.pass(.waiting)
        XCTAssertEqual(p.record?.phase, .switched)
        XCTAssertNil(p.record?.switchedAt)
        XCTAssertNil(p.record?.starterRuns)
        XCTAssertTrue(p.requests.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: p.staged.app.path))
        p.enabled = true
        p.build = .new
        await p.pass(.done)
        XCTAssertEqual(p.restores, 0)
        XCTAssertEqual(p.record?.phase, .complete)
    }

    func testReEnablingStartsAFreshWaitAndLaunchCount() async throws {
        let p = try await verifiedPeer()
        p.build = .absent
        await p.pass(.waiting)
        p.enabled = false
        p.time.addTimeInterval(301)
        await p.pass(.waiting)
        XCTAssertNil(p.record?.switchedAt)
        XCTAssertNil(p.record?.starterRuns)
        p.enabled = true
        p.runs += 9
        await p.pass(.waiting)
        XCTAssertEqual(p.record?.switchedAt, p.time)
        XCTAssertEqual(p.record?.starterRuns, p.runs)
        p.build = .new
        await p.pass(.done)
        XCTAssertEqual(p.restores, 0)
    }

    func testAnOffPressedDuringTheRollbackStaysOff() async throws {
        let p = try await verifiedPeer()
        let root = DataRoot(scratch.appendingPathComponent("data").path)
        let adopted = Adoption(executable: scratch.appendingPathComponent("bin/briglia-switch-test").path, dataRoot: root.url.path)
        XCTAssertTrue(JSONFile.write(adopted, to: paths.adoption))
        guard case .write = IntentFile.write(root, desired: .running, operation: "on", expectedCounter: 0, now: 1) else { return XCTFail() }
        p.build = .other
        p.onAnswer = { _ = IntentFile.cliStop(root, requestID: "off", now: 2) }
        p.onRestore = { XCTAssertEqual(IntentFile.read(root).value?.desired, .stopped) }
        await p.pass(.reopen)
        await p.finishRollback()
        XCTAssertEqual(IntentFile.read(root).value?.requestID, "off")
        XCTAssertEqual(IntentFile.read(root).value?.counter, 2)
    }

    func testTheStarterAloneRecoversAnExchangedTransactionToVerified() async throws {
        let (swapper, staged, app, old, _) = try await swapWorld()
        swapper.stopAt = { $0 == "exchanged" }
        XCTAssertEqual(try swapHolding(swapper, staged, app), .failed("stopped"))
        staged.staging.release()
        XCTAssertEqual(swapper.starterStart(executable: app.appendingPathComponent(UpdateStagedCheck.starterPath)), .awaitingStarter)
        XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, .verified)
        XCTAssertEqual(UpdateIdentity.at(staged.app), pair(old))
    }

    func testRecoveryAtLaunchLeavesAnotherInstallationsRecordAlone() async throws {
        let p = try await verifiedPeer()
        let before = try Data(contentsOf: UpdateTransactionFile.url(paths))
        let elsewhere = scratch.appendingPathComponent("Elsewhere.app")
        XCTAssertEqual(p.swapper.starterStart(executable: elsewhere.appendingPathComponent(UpdateStagedCheck.starterPath)), .nothing)
        let starter = UpdateStarter(enabled: { true }, request: { _, _ in XCTFail(); return nil },
                                    launches: { XCTFail(); return nil }, restore: { XCTFail(); return false })
        let result = await p.swapper.windowPass(installed: elsewhere, starter: starter, memory: SwitchMemory())
        XCTAssertEqual(result, .done)
        XCTAssertEqual(try Data(contentsOf: UpdateTransactionFile.url(paths)), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: p.staged.app.path))
    }
}
