import StarterCore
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
        var memory = SwitchMemory()
        var gone = false
        var ended = false
        /// The process of the launch record.
        var launched: Int32? = 42
        var makeWay = UpdateStarter.MakeWay.accepted
        var questions = 0
        var whileAsked: () -> Void = {}
        var losesDuringFlush = false
        var partial = false
        var slow = false
        var unanswered = false
        var launchd: Int32 = 0

        /// Unless a test says otherwise, the refusal has lasted long enough.
        init(_ p: SwitchPeer, refusedFor seconds: TimeInterval? = SwitchMemory.patience) {
            self.p = p
            memory.refusedSince = seconds.map { p.time.addingTimeInterval(-$0) }
        }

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
            if partial { reply["display_activity"] = nil }
            return reply
        }

        func pass(_ expected: UpdateSwitchResult, interrupt: Bool = false,
                  file: StaticString = #filePath, line: UInt = #line) async {
            let window = p.window()
            window.stopAt = { interrupt && $0 == "restartRequested" }
            var starter = UpdateStarter(enabled: { self.p.enabled }, request: { [self] requirement, operation in
                guard var reply = p.answer(requirement, operation) else { return nil }
                if operation == .beginSwitch {
                    if unanswered { return nil }
                    if pendingAfterRefusal { p.pending = .init(id: "other", kind: "move", phase: "handover") }
                    return HostReply(code: code, refusal: refusal)
                }
                reply.snapshot?.observed = true
                reply.snapshot?.starter = "previous"
                reply.snapshot?.adoption = .init(executable: "/example/bin/tool", dataRoot: "/example/data",
                    hostedConsent: true, hostedEstablished: true, permissionsPassed: "less", cliVersion: "0.2.87")
                reply.snapshot?.owner = gone ? nil : OwnerStatus.decode(status)
                reply.snapshot?.ownerIsOwnChild = true
                reply.snapshot?.ownerParentedHere = true
                return reply
            }, launches: { self.p.launches() }, restore: { false })
            starter.roster = { [self] _ in
                if slow { Thread.sleep(forTimeInterval: 2.6) }
                var list = ["default": main, "work": work]
                if missingRow { list["third"] = UUID().uuidString.lowercased() }
                return (7, list)
            }
            starter.status = { [self] _ in
                if startsDuringFlush, p.record?.starterRestarts != nil { extra = "working" }
                return silence || (losesDuringFlush && p.record?.starterRestarts != nil) ? nil : status
            }
            starter.launched = { [self] _ in launched.map { (ProcessIdentity(pid: $0, startTime: 30, boot: "boot"), ended) } }
            starter.makeWay = { [self] s in
                XCTAssertEqual(s.owner?.instanceID, "first")
                XCTAssertNotNil(p.record?.starterRestartAt)
                questions += 1
                whileAsked()
                return makeWay
            }
            starter.tools = UpdateTools { [self] program, arguments, _ in
                XCTAssertEqual(program, "/bin/launchctl")
                XCTAssertEqual(arguments, ["kill", "SIGTERM", "gui/\(getuid())/\(Flavor.hostLabel)"])
                XCTAssertEqual(p.record?.phase, .switched)
                XCTAssertEqual(p.record?.starterRestartAt, p.time)
                XCTAssertEqual(p.record?.starterRuns, p.runs)
                requests.append(p.time)
                return (launchd, "", "")
            }
            let result = await window.windowPass(installed: p.app, starter: starter, memory: memory)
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

    /// 0.1.8 and later normally make way by themselves. Updated together with the engine they can refuse like the older ones.
    private func restarted(from version: String, line: UInt = #line) async throws {
        let h = Handover(try await exchanged(version))
        h.extra = "working"
        await h.pass(.waitingForIdle, line: line)
        XCTAssertTrue(h.requests.isEmpty, line: line)
        h.extra = "free"
        await h.pass(.waiting, line: line)
        XCTAssertEqual(h.requests, [h.p.time], line: line)
        h.p.build = .new
        await h.pass(.done, line: line)
        XCTAssertEqual(h.p.record?.phase, .complete, line: line)
    }

    func testStarter018IsRestartedToo() async throws { try await restarted(from: "0.1.8") }
    func testStarter019IsRestartedToo() async throws { try await restarted(from: "0.1.9") }
    func testStarter0110IsNotTakenForAnOlderOne() async throws { try await restarted(from: "0.1.10") }
    func testStarter100IsRestartedToo() async throws { try await restarted(from: "1.0.0") }

    /// Right after an update of the engine the old starter may find the other assistants again, and then makes way itself.
    func testAShortRefusalLeavesTheHandoverToTheStarter() async throws {
        let h = Handover(try await exchanged("0.1.8"), refusedFor: nil)
        await h.pass(.waiting)
        h.p.time.addTimeInterval(19)
        await h.pass(.waiting)
        h.code = "recorded"
        await h.pass(.waiting)
        XCTAssertEqual(h.p.record?.phase, .switched)
        // A new refusal is waited for afresh. The same after no answer, or one for another reason.
        h.code = "refused"
        for other in [nil, "not_known"] {
            h.p.time.addTimeInterval(19)
            await h.pass(.waiting)
            h.unanswered = other == nil
            h.refusal = other ?? h.refusal
            h.p.time.addTimeInterval(10)
            await h.pass(.waiting)
            h.unanswered = false
            h.refusal = "supervised"
        }
        h.p.time.addTimeInterval(19)
        await h.pass(.waiting)
        h.p.time.addTimeInterval(19)
        await h.pass(.waiting)
        XCTAssertTrue(h.requests.isEmpty)
        XCTAssertEqual(h.questions, 0)
        h.p.time.addTimeInterval(1)
        await h.pass(.waiting)
        XCTAssertEqual(h.requests, [h.p.time])
        XCTAssertEqual(h.questions, 1)
    }

    /// It looks idle, but the engine still has a command in the background or a message to send.
    func testTheEngineDecidesWhetherItCanEnd() async throws {
        let h = Handover(try await exchanged("0.1.8"))
        h.makeWay = .busy
        for asked in 1...5 {
            await h.pass(.waitingForIdle)
            XCTAssertEqual(h.questions, asked)
            XCTAssertNil(h.p.record?.starterRestarts)
            XCTAssertNil(h.p.record?.switchedAt)
            await h.pass(.waitingForIdle)
            XCTAssertEqual(h.questions, asked, "not asked again right away")
            h.p.time.addTimeInterval(30)
        }
        XCTAssertTrue(h.requests.isEmpty)
        h.makeWay = .accepted
        await h.pass(.waiting)
        XCTAssertEqual(h.requests, [h.p.time])
        XCTAssertEqual(h.p.record?.starterRestarts, 1)
        h.p.build = .new
        await h.pass(.done)
        XCTAssertEqual(h.p.record?.phase, .complete)
    }

    /// The answer got lost, or the window was closed right after a yes: the first assistant ends, and the old starter
    /// doesn't start it again.
    func testALostYesStillHandsOver() async throws {
        let h = Handover(try await exchanged("0.1.8"))
        h.makeWay = .notKnown
        await h.pass(.waitingForIdle)
        XCTAssertTrue(h.requests.isEmpty)
        XCTAssertNil(h.p.record?.starterRestarts)
        h.gone = true
        h.p.time.addTimeInterval(30)
        await h.pass(.waitingForIdle)
        XCTAssertTrue(h.requests.isEmpty, "it doesn't answer, but it may still run")
        // The window was closed meanwhile, and the new one knows nothing of the question.
        h.ended = true
        h.refusal = "not_known"
        h.memory = SwitchMemory()
        await h.pass(.waiting)
        h.p.time.addTimeInterval(SwitchMemory.patience)
        await h.pass(.waiting)
        XCTAssertEqual(h.requests, [h.p.time])
        XCTAssertEqual(h.questions, 1)
        h.p.build = .new
        await h.pass(.done)
    }

    /// An engine that never answers the question ends in a clear line, never in the old app.
    func testAnEngineWithoutAnAnswerAsksForARestartOfTheMac() async throws {
        let h = Handover(try await exchanged("0.1.8"))
        h.makeWay = .notKnown
        for (seconds, expected) in [(0, UpdateSwitchResult.waitingForIdle), (30, .waitingForIdle), (30, .restartMac),
                                    (5, .restartMac), (600, .restartMac)] {
            h.p.time.addTimeInterval(TimeInterval(seconds))
            await h.pass(expected)
        }
        XCTAssertTrue(h.requests.isEmpty)
        XCTAssertEqual(h.p.restores, 0)
        h.makeWay = .accepted
        h.p.time.addTimeInterval(30)
        await h.pass(.waiting)
        XCTAssertEqual(h.requests, [h.p.time])
    }

    func testAnswersThatAlwaysComeTooLateAskForARestartOfTheMac() async throws {
        let h = Handover(try await exchanged("0.1.8"))
        h.slow = true
        await h.pass(.waitingForIdle)
        h.p.time.addTimeInterval(60)
        await h.pass(.restartMac)
        XCTAssertTrue(h.requests.isEmpty)
        XCTAssertEqual(h.questions, 0)
    }

    /// The first look succeeds, the one after the record was written never does. That is no work.
    func testStatesMissingAtTheLastLookAskForARestartOfTheMac() async throws {
        let h = Handover(try await exchanged("0.1.8"))
        h.losesDuringFlush = true
        await h.pass(.waitingForIdle)
        for expected in [UpdateSwitchResult.waitingForIdle, .restartMac, .restartMac] {
            h.p.time.addTimeInterval(30)
            await h.pass(expected)
        }
        XCTAssertNil(h.p.record?.starterRestarts)
        XCTAssertTrue(h.requests.isEmpty)
        XCTAssertEqual(h.questions, 0)
    }

    /// Its own work is known although the report about the others is missing. A restart of the Mac would interrupt it.
    func testWorkOfTheFirstOneIsKnownWithoutTheOthers() async throws {
        let h = Handover(try await exchanged("0.1.8"))
        h.partial = true
        h.task = true
        for _ in 1...3 {
            await h.pass(.waitingForIdle)
            h.p.time.addTimeInterval(600)
        }
        h.task = false
        await h.pass(.waitingForIdle)
        h.p.time.addTimeInterval(60)
        await h.pass(.restartMac)
    }

    func testAStarterThatNeverAnswersTheRequestAsksForARestartOfTheMac() async throws {
        let h = Handover(try await exchanged("0.1.8"), refusedFor: nil)
        h.unanswered = true
        await h.pass(.waiting)
        h.p.time.addTimeInterval(60)
        await h.pass(.restartMac)
        h.unanswered = false
        h.code = "recorded"
        await h.pass(.waiting)
        XCTAssertTrue(h.requests.isEmpty)
    }

    /// The old starter asks the engine by itself. After a minute the window says what it waits for, never that a restart helps.
    func testAHandoverThatTakesLongSaysThatItWaitsForTheAssistants() async throws {
        let h = Handover(try await exchanged("0.1.8"), refusedFor: nil)
        h.code = "recorded"
        await h.pass(.waiting)
        h.p.time.addTimeInterval(59)
        await h.pass(.waiting)
        for _ in 1...3 {
            h.p.time.addTimeInterval(600)
            await h.pass(.waitingForIdle)
        }
        XCTAssertTrue(h.requests.isEmpty)
    }

    /// It recorded the hand-over, but can't ask the engine or gets no answer. "Busy" is an answer, however long it lasts.
    func testARecordedHandoverWithoutAnAnswerAsksForARestartOfTheMac() async throws {
        let h = Handover(try await exchanged("0.1.8"), refusedFor: nil)
        h.p.pending = .init(id: "switch", kind: "switch", phase: "handover", whenIdle: true, decision: "busy")
        await h.pass(.waiting)
        for _ in 1...3 {
            h.p.time.addTimeInterval(600)
            await h.pass(.waitingForIdle)
        }
        h.p.pending?.decision = nil
        h.p.pending?.unanswered = 59
        await h.pass(.waitingForIdle)
        h.p.pending?.unanswered = 60
        await h.pass(.waiting)
        h.p.time.addTimeInterval(60)
        await h.pass(.restartMac)
        h.p.pending?.decision = "busy"
        await h.pass(.waitingForIdle)
        XCTAssertEqual(h.questions, 0)
        XCTAssertTrue(h.requests.isEmpty)
    }

    /// The answer takes seconds. What the user does meanwhile goes first.
    func testAnOffDuringTheQuestionGoesFirst() async throws {
        let h = Handover(try await exchanged("0.1.8"))
        let pending = paths.pending
        h.whileAsked = {
            XCTAssertTrue(JSONFile.write(PendingOperation(id: "off", kind: .stop, phase: .recorded, counterAtRecord: 1, at: 1), to: pending))
        }
        await h.pass(.waitingForIdle)
        XCTAssertEqual(h.questions, 1)
        XCTAssertTrue(h.requests.isEmpty)
        XCTAssertNil(h.p.record?.starterRestarts)
    }

    /// The yes is of the process that said it, not of another one that the starter launched meanwhile.
    func testAnotherFirstAssistantHasToBeAskedItself() async throws {
        let h = Handover(try await exchanged("0.1.8"))
        h.whileAsked = { h.launched = 43 }
        await h.pass(.waitingForIdle)
        XCTAssertEqual(h.questions, 1)
        XCTAssertTrue(h.requests.isEmpty)
        // The same while it is gone: one that was launched again is no longer gone.
        h.whileAsked = {}
        h.gone = true
        h.p.time.addTimeInterval(30)
        await h.pass(.waitingForIdle)
        XCTAssertTrue(h.requests.isEmpty)
    }

    func testARequestThatLaunchdRefusesIsRepeated() async throws {
        let h = Handover(try await exchanged("0.1.8"))
        h.launchd = 1
        await h.pass(.waiting)
        XCTAssertEqual(h.p.record?.starterRestarts, 1)
        await h.pass(.waiting)
        XCTAssertEqual(h.requests.count, 1)
        h.launchd = 0
        h.p.time.addTimeInterval(30)
        await h.pass(.waiting)
        XCTAssertEqual(h.requests.count, 2)
        h.p.build = .new
        await h.pass(.done)
    }

    private func restartOfTheMac(_ unsure: (Handover, Bool) -> Void, line: UInt = #line) async throws {
        let h = Handover(try await exchanged("0.1.8"))
        unsure(h, true)
        for (seconds, expected) in [(0, UpdateSwitchResult.waitingForIdle), (59, .waitingForIdle), (1, .restartMac), (600, .restartMac)] {
            h.p.time.addTimeInterval(TimeInterval(seconds))
            await h.pass(expected, line: line)
        }
        // Work that is known is no reason, however long it takes.
        unsure(h, false)
        h.extra = "working"
        await h.pass(.waitingForIdle, line: line)
        h.p.time.addTimeInterval(3600)
        await h.pass(.waitingForIdle, line: line)
        XCTAssertTrue(h.requests.isEmpty, line: line)
        h.extra = "free"
        await h.pass(.waiting, line: line)
        XCTAssertEqual(h.requests, [h.p.time], line: line)
    }

    func testAMinuteWithoutStatusAsksForARestartOfTheMac() async throws { try await restartOfTheMac { $0.silence = $1 } }
    func testAMinuteWithAnotherListAsksForARestartOfTheMac() async throws { try await restartOfTheMac { $0.missingRow = $1 } }
    func testAMinuteWithoutTheFirstOneAsksForARestartOfTheMac() async throws { try await restartOfTheMac { $0.gone = $1 } }

    func testOnlySupervisedWithNoPendingOperationCanRestart() async throws {
        let h = Handover(try await exchanged())
        h.refusal = "stale"
        await h.pass(.waiting)
        h.refusal = "supervised"
        h.code = "error"
        await h.pass(.waiting)
        h.code = "refused"
        h.single = true
        h.memory.refusedSince = h.p.time.addingTimeInterval(-SwitchMemory.patience)
        await h.pass(.waitingForIdle)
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
        XCTAssertNil(h.p.record?.starterRestarts)
        XCTAssertNotNil(h.p.record?.starterRestartAt)
        XCTAssertTrue(h.requests.isEmpty)
        XCTAssertEqual(h.questions, 0)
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

    // MARK: a newer copy put in Applications by hand

    private struct ByHand {
        let p: SwitchPeer
        let window: UpdateSwapper
        let pair: UpdateIdentity.Pair

        var enabled = true
        var running = true

        func pass(_ expected: UpdateSwitchResult, restore: Bool? = nil, line: UInt = #line) async {
            let (enabled, running) = (enabled, running)
            let starter = UpdateStarter(enabled: { enabled }, request: { _, _ in nil }, launches: { .init(runs: 3, ended: running ? 2 : 3) },
                                        restore: { XCTAssertNotNil(restore, line: line); return restore ?? false })
            let result = await window.windowPass(installed: p.app, starter: starter, memory: SwitchMemory())
            XCTAssertEqual(result, expected, line: line)
        }
    }

    /// 0.1.8 to 0.1.9 got stuck, and the installed copy is now a third build. This window is that build, unless told otherwise.
    private func byHand(newer: Int = 1, own: Bool = true, phase: UpdateTransaction.Phase? = nil) async throws -> ByHand {
        let p = try await exchanged("0.1.8")
        var t = try XCTUnwrap(p.record)
        if let phase { t.phase = phase; XCTAssertTrue(UpdateTransactionFile.write(t, paths)) }
        var policy = p.updatedPolicy
        policy.buildSequence = t.new.sequence + newer
        let window = UpdateSwapper(paths: paths, policy: policy, proofs: p.swapper.proofs, now: { p.time })
        let third = try release(version: "3.0.0", bundleVersion: "300", starterID: "com.example.briglia.third", zipped: false)
        let pair = UpdateIdentity.Pair(app: third.appCDHash, starter: third.starterCDHash)
        XCTAssertFalse([t.new.pair, t.previous.pair].contains(pair))
        try FileManager.default.removeItem(at: p.app)
        try FileManager.default.moveItem(at: third.app, to: p.app)
        window.isThisProcess = { hash, requirement in own && hash == pair.app && requirement == policy.appRequirement }
        return ByHand(p: p, window: window, pair: pair)
    }

    func testANewerCopyPutInByHandEndsTheStuckUpdate() async throws {
        let h = try await byHand()
        await h.pass(.done)
        XCTAssertEqual(h.p.record?.phase, .complete)
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.p.staged.app.path), "the old starter may run from there")
        await h.pass(.done)
        XCTAssertEqual(h.p.record?.protectsStaging, false)
        XCTAssertEqual(UpdateStaging.cleanUp(paths), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.p.staged.app.path))
    }

    /// 0.1.9 or a restart of the Mac has already given it up. The engine was told so, and that stays; the app is in order.
    func testANewerCopyPutInByHandEndsAnEarlierDamage() async throws {
        let h = try await byHand(phase: .damaged)
        await h.pass(.done)
        XCTAssertEqual(h.p.record?.phase, .damaged)
        XCTAssertEqual(h.p.record?.protectsStaging, false, "the next update isn't blocked")
        await h.pass(.done)
    }

    /// What the engine is told: done only if the exchange surely happened.
    private func overtaken(_ phase: UpdateTransaction.Phase, other: String?, is expected: UpdateTransaction.Phase, line: UInt = #line) async throws {
        let h = try await byHand(phase: phase)
        let copy = h.p.staged.app
        if other != "previous" { try FileManager.default.removeItem(at: copy) }
        if other == "unrelated" {
            try FileManager.default.moveItem(at: try release(version: "4.0.0", bundleVersion: "400", starterID: "com.example.briglia.fourth", zipped: false).app, to: copy)
        } else if other == "broken" {
            try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: false)
        }
        await h.pass(.done, line: line)
        XCTAssertEqual(h.p.record?.phase, expected, line: line)
        await h.pass(.done, line: line)
        XCTAssertEqual(h.p.record?.protectsStaging, false, line: line)
        XCTAssertEqual(UpdateStaging.cleanUp(paths), 1, line: line)
    }

    func testOvertakenAfterTheExchangeIsDone() async throws { try await overtaken(.exchanged, other: "previous", is: .complete) }
    func testOvertakenAfterTheProofsIsDoneWithoutTheOldCopy() async throws { try await overtaken(.switched, other: nil, is: .complete) }
    func testOvertakenWithoutTheOtherCopyIsNotDone() async throws { try await overtaken(.prepared, other: nil, is: .damaged) }
    func testOvertakenWithABrokenCopyIsNotDone() async throws { try await overtaken(.exchanged, other: "broken", is: .damaged) }
    func testOvertakenWithAnUnrelatedCopyIsNotDone() async throws { try await overtaken(.prepared, other: "unrelated", is: .damaged) }

    private func byHandAfterAWayBack(enabled: Bool, running: Bool) async throws -> ByHand {
        var h = try await byHand(phase: .rolledBack)
        var t = try XCTUnwrap(h.p.record)
        t.restoreStarter = true
        t.registrationStarted = true
        XCTAssertTrue(UpdateTransactionFile.write(t, paths))
        h.enabled = enabled
        h.running = running
        return h
    }

    /// Registering it again ends the old starter, and with it whatever its assistants do. They are asked first (`leftoverPass`).
    func testAnOldStarterThatStillRunsIsNotRegisteredAgain() async throws {
        let h = try await byHandAfterAWayBack(enabled: true, running: true)
        await h.pass(.done)
        XCTAssertNil(h.p.record?.restoreStarter)
        XCTAssertNil(h.p.record?.registrationStarted)
        XCTAssertEqual(h.p.record?.phase, .rolledBack)
    }

    func testAHelperThatDoesNotRunIsRegisteredAgain() async throws {
        let h = try await byHandAfterAWayBack(enabled: true, running: false)
        await h.pass(.waiting, restore: false)
        await h.pass(.done, restore: true)
        XCTAssertNil(h.p.record?.restoreStarter)
    }

    /// The old app came back, but its helper isn't registered again yet. That is still owed, now for the newer copy.
    func testANewerCopyPutInByHandRegistersTheHelperAfterAWayBack() async throws {
        let h = try await byHandAfterAWayBack(enabled: false, running: false)
        await h.pass(.waiting, restore: false)
        XCTAssertEqual(h.p.record?.restoreStarter, true)
        await h.pass(.done, restore: true)
        XCTAssertNil(h.p.record?.restoreStarter)
        XCTAssertEqual(h.p.record?.phase, .rolledBack)
        await h.pass(.done)
    }

    func testACopyThatIsNotThisWindowsOwnBuildStaysDamaged() async throws {
        let h = try await byHand(own: false)
        await h.pass(.damaged)
        XCTAssertEqual(h.p.record?.phase, .damaged)
    }

    func testACopyThatIsNotNewerStaysDamaged() async throws {
        let h = try await byHand(newer: 0)
        await h.pass(.damaged)
        XCTAssertEqual(h.p.record?.phase, .damaged)
    }
}
