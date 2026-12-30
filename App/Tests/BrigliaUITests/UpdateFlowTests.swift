import XCTest
@testable import BrigliaUI
@testable import HostKit

extension UpdateWindowTests {
    func testWaitingForTheStarterReplacesTheSupervisedHeadline() async throws {
        for idle in [false, true] {
            let w = world { u in
                u.windowPass = { _ in idle ? .waiting : .waitingForIdle }
            }
            let m = w.model
            m.lang = .en
            m.background = .enabled
            var s = Snapshot.empty(at: 1)
            s.view = "supervised"
            s.owner = OwnerStatus.decode(["instance_id": "first", "pid": 42, "start_time": 30,
                                          "owner": ["kind": "host"], "display": ["assistant_name": "Vera"]])
            m.snapshot = s
            XCTAssertEqual(m.face.press, .openFullSettings)
            m.startUpdates()
            try await settle { m.settings.updateInstalling }
            XCTAssertEqual(m.face.name, "Vera")
            XCTAssertEqual(m.face.title, "Updating Briglia…")
            XCTAssertEqual(m.face.line, idle ? "" : "The update will finish when every assistant is free.")
            XCTAssertEqual(m.face.press, .none)
            XCTAssertNil(m.face.updateAction)
            m.lang = .it
            XCTAssertEqual(m.face.title, "Aggiornamento di Briglia…")
        }
    }

    /// The old starter can't be asked to make way: the window says what helps, and goes on looking.
    func testAStuckHandoverAsksForARestartOfTheMac() async throws {
        let passes = Passes()
        let w = world { u in u.windowPass = { _ in passes.next() } }
        let m = w.model
        m.lang = .en
        m.background = .enabled
        var s = Snapshot.empty(at: 1)
        s.view = "supervised"
        s.owner = OwnerStatus.decode(["instance_id": "first", "pid": 42, "start_time": 30,
                                      "owner": ["kind": "host"], "display": ["assistant_name": "Vera"]])
        m.snapshot = s
        passes.set(.restartMac)
        m.startUpdates()
        try await settle { m.face.title == "Restart this Mac once" }
        XCTAssertEqual(m.face.line, "Then the new version of the app takes over.")
        XCTAssertEqual(m.face.press, .none)
        XCTAssertNil(m.face.updateAction)
        m.lang = .it
        XCTAssertEqual(m.face.title, "Riavvia questo Mac una volta")
        m.lang = .en
        for (result, title) in [(UpdateSwitchResult.waiting, "Updating Briglia…"), (.restartMac, "Restart this Mac once")] {
            passes.set(result)
            w.clock.now.addTimeInterval(6)
            m.poll()
            try await settle { m.face.title == title }
            XCTAssertEqual(m.face.title, title)
        }
        // The others are being checked, as in the update that got stuck: another headline, so the update's own line says it.
        s.view = "one_moment"
        s.owner = nil
        m.snapshot = s
        XCTAssertNotEqual(m.face.row, "1")
        XCTAssertEqual(m.face.update?.line, "Restart this Mac once. Then the new version of the app takes over.")
        XCTAssertEqual(m.settings.unified?.row(m.l)?.line, m.face.update?.line)
        for (result, line) in [(UpdateSwitchResult.waiting, "Updating Briglia…"),
                               (.waitingForIdle, "The update will finish when every assistant is free.")] {
            passes.set(result)
            w.clock.now.addTimeInterval(6)
            m.poll()
            try await settle { m.face.update?.line == line }
            XCTAssertEqual(m.face.update?.line, line)
        }
        passes.set(.done)
        w.clock.now.addTimeInterval(6)
        m.poll()
        try await settle { m.face.update == nil }
        XCTAssertNil(m.face.update)
    }

    private final class Passes: @unchecked Sendable {
        private let lock = NSLock()
        private var result = UpdateSwitchResult.waiting
        func set(_ value: UpdateSwitchResult) { lock.withLock { result = value } }
        func next() -> UpdateSwitchResult { lock.withLock { result } }
    }

    func testAnAppReplacedByHandSaysWhatItWaitsForAndLooksAgain() async throws {
        let looks = Looks()
        let w = world { u in u.leftoverPass = { _ in looks.next() } }
        let m = w.model
        m.lang = .en
        m.background = .enabled
        var s = Snapshot.empty(at: 1)
        s.view = "supervised"
        s.owner = OwnerStatus.decode(["instance_id": "first", "pid": 42, "start_time": 30,
                                      "owner": ["kind": "host"], "display": ["assistant_name": "Vera"]])
        m.snapshot = s
        func shows(_ look: LeftoverLook, _ title: String, _ line: String) async throws {
            looks.set(look)
            let before = looks.count
            w.clock.now.addTimeInterval(6)
            m.poll()
            try await settle { looks.count > before && m.face.title == title }
            XCTAssertEqual(m.face.line, line)
            XCTAssertEqual(m.face.press, .none)
        }
        looks.set(.waitingForIdle)
        m.startUpdates()
        try await settle { m.face.title == "Updating Briglia…" }
        XCTAssertEqual(m.face.line, "The update will finish when every assistant is free.")
        try await shows(.restarting, "Updating Briglia…", "")
        try await shows(.restartMac, "Restart this Mac once", "Then the new version of the app takes over.")
        // Still looking: the installed build can take over after all.
        looks.set(.later)
        w.clock.now.addTimeInterval(6)
        m.poll()
        try await settle { m.face.press == .openFullSettings }
        looks.set(.settled)
        let before = looks.count
        w.clock.now.addTimeInterval(6)
        m.poll()
        try await settle { looks.count == before + 1 }
        w.clock.now.addTimeInterval(6)
        m.poll()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(looks.count, before + 1)
    }

    private final class Looks: @unchecked Sendable {
        private let lock = NSLock()
        private var look = LeftoverLook.settled
        private var asked = 0
        var count: Int { lock.withLock { asked } }
        func set(_ value: LeftoverLook) { lock.withLock { look = value } }
        func next() -> LeftoverLook { lock.withLock { asked += 1; return look } }
    }

    func testTheSecondCheckRunsUnderTheLockRightBeforeTheSwap() async throws {
        let entered = Switch(), swapped = Switch(), gate = Gate()
        gate.arm()
        defer { gate.open() }
        let w = world(change: { u in
            let paths = u.paths!
            u.finalCheck = { digest, held in
                XCTAssertEqual(digest, Self.digest)
                XCTAssertNil(UpdateLockHold.take(paths, limit: 0))
                XCTAssertEqual(held.paths, paths)
                XCTAssertEqual(UpdateNoticeStore.view(held)?.checkSerial, 3)
                entered.on = true
                gate.pass()
                return Self.offer()
            }
            u.swap = { staged, hold in
                XCTAssertTrue(entered.on)
                XCTAssertEqual(staged.manifest.digest, Self.digest)
                XCTAssertNil(UpdateLockHold.take(paths, limit: 0))
                guard hold.claim(for: paths) else { XCTFail("another lock"); return .failed("lock") }
                hold.unclaim()
                swapped.on = true
                return .failed("exchange")
            }
        })
        let m = try await offering(w)
        m.lang = .en
        m.installUpdate(Self.digest)
        try await settle { entered.on }
        XCTAssertTrue(entered.on)
        XCTAssertFalse(swapped.on)
        XCTAssertEqual(m.face.update?.line, "Installing the update…")
        XCTAssertNil(m.face.updateAction)
        XCTAssertTrue(m.settings.updateInstalling)
        XCTAssertNil(m.settings.updateDigest)
        m.lang = .it
        XCTAssertEqual(m.face.update?.line, "Installazione dell'aggiornamento…")
        m.installUpdate(Self.digest)
        m.settings(.installUpdate(digest: Self.digest))
        gate.open()
        try await settle { !m.updateInstalling }
        XCTAssertTrue(swapped.on)
        XCTAssertEqual(w.stages.staged.count, 1)
        XCTAssertEqual(w.stored?.serial, 3)
        XCTAssertFalse(m.settings.updateInstalling)
        XCTAssertFalse(FileManager.default.fileExists(atPath: w.stages.folder.path))
    }

    func testAReleaseWithdrawnBeforeTheSecondCheckReplacesNothing() async throws {
        let contention = Box<UpdateLockHold>(), withdrawn = Switch(), asked = Switch()
        defer { contention.value?.release() }
        let w = world(change: { u in
            let stage = u.stage, paths = u.paths!
            u.stage = { manifest in
                let staged = await stage(manifest)
                contention.value = UpdateLockHold.take(paths, limit: 0)
                return staged
            }
            u.finalCheck = { digest, _ in
                XCTAssertEqual(digest, Self.digest)
                asked.on = true
                if !withdrawn.on { return Self.offer() }
                return UpdateCheckReport(outcome: .couldNotCheck(.notEligible("withdrawn")), clockBehind: false, checkedAt: Self.t0)
            }
            u.swap = { _, _ in XCTFail("withdrawn"); return .failed("withdrawn") }
        })
        let m = try await offering(w)
        w.checks.answer = { $0 == nil ? Self.upToDate() : Self.offer() }
        w.checks.hold = true
        m.installUpdate(Self.digest)
        try await settle { contention.value != nil }
        XCTAssertNotNil(contention.value)
        XCTAssertFalse(asked.on)
        withdrawn.on = true
        contention.value?.release()
        try await settle { w.checks.waiting == 1 }
        XCTAssertTrue(asked.on)
        XCTAssertEqual(w.stages.staged.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: w.stages.folder.path))
        XCTAssertEqual(w.stored?.failure, "not_eligible:withdrawn")
        XCTAssertNil(m.face.updateAction)
        XCTAssertNil(m.question)
        w.checks.release()
        try await settle { m.updateNotice?.kind == .upToDate }
        XCTAssertEqual(m.updateNotice?.kind, .upToDate)
    }

    func testAVerifiedSwapOpensTheNewWindowAndQuits() async throws {
        var opened: [Opening] = [], quit = false
        var o = AppOutside()
        o.workspace = { opened.append($0); return true }
        o.quit = { XCTAssertEqual(opened.count, 1); quit = true }
        let w = world(outside: o, change: { u in u.swap = { _, _ in .verified(txn: "verified") } })
        let m = try await offering(w)
        m.settings(.installUpdate(digest: Self.digest))
        try await settle { !m.updateInstalling }
        XCTAssertEqual(w.checks.bound, [nil, Self.digest, Self.digest])
        XCTAssertNil(m.question)
        XCTAssertEqual(opened, Flavor.isLab ? [] : [.application(w.paths.support.appendingPathComponent("Installed/Briglia.app"))])
        XCTAssertEqual(quit, !Flavor.isLab)
        XCTAssertTrue(m.reached.isEmpty)
    }

    func testAFailedOpeningOffersOnlyOpenAgainAndQuit() async throws {
        try XCTSkipIf(Flavor.isLab, "A lab build refuses the opening before it reaches the workspace.")
        var opened: [Opening] = [], quits = 0
        var o = AppOutside()
        o.workspace = { opened.append($0); return false }
        o.quit = { quits += 1 }
        let w = world(outside: o, change: { u in u.swap = { _, _ in .verified(txn: "verified") } })
        let m = try await offering(w)
        m.lang = .en
        m.settings(.installUpdate(digest: Self.digest))
        try await settle { !m.updateInstalling }
        let app = Opening.application(w.paths.support.appendingPathComponent("Installed/Briglia.app"))
        XCTAssertEqual(opened, [app])
        let question = try XCTUnwrap(m.question)
        XCTAssertEqual(question.title, "Briglia for Mac was updated.")
        XCTAssertEqual(question.text, "Open it again to finish.")
        XCTAssertEqual(question.confirm, "Open again")
        XCTAssertEqual(question.cancel, "Quit")
        XCTAssertEqual(question.action, .openAgain)
        XCTAssertNil(m.face.updateAction)
        XCTAssertNil(m.settings.updateDigest)
        XCTAssertNil(m.settings.updateOffered)
        XCTAssertTrue(m.settings.updateReopening)
        m.perform(.update(.install(digest: Self.digest, selection: m.updateSelection)))
        m.settings(.checkForUpdates)
        m.settings(.installUpdate(digest: Self.digest))
        m.installUpdate(Self.digest)
        XCTAssertFalse(m.updateChecking)
        XCTAssertFalse(m.updateInstalling)
        XCTAssertEqual(m.question, question)
        m.answer(question.action)
        XCTAssertEqual(opened, [app, app])
        XCTAssertEqual(w.stages.staged.count, 1)
        XCTAssertEqual(w.checks.bound, [nil, Self.digest, Self.digest])
        XCTAssertEqual(m.question, question)
        XCTAssertEqual(quits, 0)
        m.answer(nil)
        XCTAssertEqual(quits, 1)
        XCTAssertTrue(m.reached.isEmpty)
    }

    func testAnOpeningErrorOrTenSecondsOfSilenceAllowsAnotherTry() async throws {
        try XCTSkipIf(Flavor.isLab, "A lab build refuses the opening before it reaches the workspace.")
        var replies: [(Bool) -> Void] = [], quits = 0
        var o = AppOutside()
        o.workspace = { _ in true }
        o.applicationReply = { replies.append($0) }
        o.quit = { quits += 1 }
        let w = world(outside: o, change: { u in u.swap = { _, _ in .verified(txn: "verified") } })
        let m = try await offering(w)
        m.lang = .it
        m.installUpdate(Self.digest)
        try await settle { !replies.isEmpty }
        XCTAssertNil(m.question)
        XCTAssertEqual(quits, 0)
        let first = try XCTUnwrap(replies.first)
        first(false)
        let question = try XCTUnwrap(m.question)
        XCTAssertEqual(question.title, "Briglia per Mac è stato aggiornato.")
        XCTAssertEqual(question.text, "Riaprilo per completare l'operazione.")
        XCTAssertEqual(question.confirm, "Riapri")
        XCTAssertEqual(question.cancel, "Esci")
        m.answer(question.action)
        XCTAssertEqual(replies.count, 2)
        let slow = try XCTUnwrap(replies.last)
        w.clock.now.addTimeInterval(9)
        m.poll()
        XCTAssertNil(m.question)
        w.clock.now.addTimeInterval(1)
        m.poll()
        XCTAssertEqual(m.question, question)
        XCTAssertNil(m.updateOffered())
        m.answer(question.action)
        XCTAssertEqual(replies.count, 3)
        slow(true)
        first(false)
        XCTAssertEqual(quits, 0)
        XCTAssertNil(m.question)
        replies.last?(true)
        XCTAssertEqual(quits, 1)
        w.clock.now.addTimeInterval(11)
        m.poll()
        XCTAssertNil(m.question)
        XCTAssertTrue(m.reached.isEmpty)
    }

    func testALabRefusesTheInstalledAppToo() async throws {
        var o = AppOutside()
        o.lab = true
        o.workspace = { _ in XCTFail(); return false }
        o.quit = { XCTFail() }
        let w = world(outside: o, change: { u in u.swap = { _, _ in .verified(txn: "lab") } })
        let m = try await offering(w)
        var refused: Opening?
        m.refusedOpening = { refused = $0 }
        m.installUpdate(Self.digest)
        try await settle { !m.updateInstalling }
        XCTAssertEqual(refused, .application(w.paths.support.appendingPathComponent("Installed/Briglia.app")))
        w.clock.now.addTimeInterval(11)
        m.poll()
        XCTAssertNil(m.question)
    }

    func testAFailedProofSaysTheCurrentVersionKeepsWorking() async throws {
        let w = world(change: { u in u.swap = { _, _ in .rolledBack("proof_b") } })
        let m = try await offering(w)
        m.lang = .en
        m.installUpdate(Self.digest)
        try await settle { !m.updateInstalling }
        XCTAssertEqual(m.updateFailure, "proof_b")
        XCTAssertEqual(m.question?.title, "The update could not be installed.")
        XCTAssertEqual(m.question?.text, "Your current version keeps working.")
        XCTAssertEqual(m.face.updateAction, .update(.install(digest: Self.digest, selection: m.updateSelection)))
    }

    func testADamagedTransactionIsSaidWithTheDownloadAdvice() async throws {
        let w = world(change: { u in u.swap = { _, _ in .damaged } })
        let m = try await offering(w)
        m.lang = .en
        m.installUpdate(Self.digest)
        try await settle { !m.updateInstalling }
        XCTAssertEqual(m.question?.title, "The app's update was interrupted and could not be finished.")
        XCTAssertEqual(m.question?.text, "Download Briglia for Mac again from briglia.dev.")
        XCTAssertEqual(m.question?.action, Action.none)
        XCTAssertNil(m.face.updateAction)

        let checked = Checks()
        let other = world(change: { u in
            u.windowPass = { _ in checked.noteIO(); return .damaged }
        })
        other.model.lang = .it
        other.model.startUpdates()
        try await settle { other.model.updateNotice != nil }
        XCTAssertTrue(checked.allOffMain)
        XCTAssertEqual(other.model.question?.text, "Scarica di nuovo Briglia per Mac da briglia.dev.")
        XCTAssertEqual(other.model.question?.cancel, "Chiudi")
        XCTAssertEqual(other.model.question?.confirm, "")
    }

    func testRestoredWindowUnregistersThenRegistersWithoutReopening() async throws {
        var events: [String] = []
        var item = BackgroundItem.enabled
        var o = AppOutside()
        o.background = { item }
        o.unregister = { done in events.append("unregister"); item = .notRegistered; done(true) }
        o.register = { events.append("register"); item = .enabled }
        o.workspace = { _ in events.append("open"); return true }
        o.quit = { events.append("quit") }
        let w = world(outside: o, change: { u in
            u.windowPass = { starter in
                let restored = await starter.restore()
                XCTAssertTrue(restored)
                return .done
            }
        })
        w.model.startUpdates()
        try await settle { w.model.updateNotice != nil }
        XCTAssertEqual(events, ["unregister", "register"])
        XCTAssertNotNil(w.model.updateNotice)
        XCTAssertFalse(w.model.settings.updateReopening)
        XCTAssertTrue(w.model.reached.isEmpty)
    }

    func testRollbackPollRetriesOnlyRegistrationAndRespectsAUserDisable() async throws {
        for disabled in [false, true] {
            var item = BackgroundItem.enabled
            var events: [String] = []
            var o = AppOutside()
            o.background = { item }
            o.unregister = { done in events.append("unregister"); item = .notRegistered; done(true) }
            o.register = {
                if events.last == "register" { item = .enabled }
                events.append("register")
            }
            let w = world(outside: o) { u in
                u.windowPass = { starter in await starter.restore() ? .done : .waiting }
            }
            let m = w.model
            m.startUpdates()
            try await settle { m.updateNotice != nil }
            XCTAssertEqual(events, ["unregister", "register"])
            XCTAssertEqual(item, .notRegistered)
            XCTAssertTrue(m.settings.updateInstalling)

            if disabled { item = .requiresApproval }
            w.clock.now = Self.t0.addingTimeInterval(6)
            m.poll()
            try await settle { !m.settings.updateInstalling }
            XCTAssertFalse(m.settings.updateInstalling)
            XCTAssertEqual(item, disabled ? .requiresApproval : .enabled)
            XCTAssertEqual(events, disabled ? ["unregister", "register"] : ["unregister", "register", "register"])
        }
    }

    func testRetryAfterRollbackOpensTheRestoredCopyWithoutAnotherSwitch() async throws {
        try XCTSkipIf(Flavor.isLab, "A lab build refuses the opening before it reaches the workspace.")
        var opened: [Opening] = [], quits = 0
        var o = AppOutside()
        o.workspace = { opened.append($0); return opened.count == 2 }
        o.quit = { quits += 1 }
        let switched = Switch()
        let w = world(outside: o, change: { u in
            u.windowPass = { _ in
                XCTAssertFalse(switched.on)
                switched.on = true
                return .reopen
            }
        })
        let m = w.model
        m.lang = .en
        m.startUpdates()
        try await settle { m.question != nil }
        XCTAssertEqual(m.question?.title, "The previous version of Briglia for Mac was restored.")
        XCTAssertEqual(quits, 0)
        m.answer(m.question?.action)
        let app = Opening.application(w.paths.support.appendingPathComponent("Installed/Briglia.app"))
        XCTAssertEqual(opened, [app, app])
        XCTAssertEqual(quits, 1)
        XCTAssertTrue(w.checks.bound.isEmpty)
        XCTAssertTrue(m.reached.isEmpty)
    }

    func testAnUnregisteredItemCannotPassTheUpdateStarterCheck() async throws {
        for item in [BackgroundItem.notFound, .notRegistered, .unknown] {
            var o = AppOutside()
            o.background = { item }
            let w = world(outside: o) { u in
                u.windowPass = { starter in
                    let enabled = await starter.enabled()
                    XCTAssertFalse(enabled)
                    return enabled ? .done : .waiting
                }
            }
            w.model.onboarding.setupCompleted = true
            w.model.startUpdates()
            try await settle { w.model.updateNotice != nil }
            XCTAssertNotNil(w.model.updateNotice)
            XCTAssertTrue(w.model.settings.updateInstalling)
        }
    }

    func testTheSwitchResumesAfterRegisterAgain() async throws {
        var item = BackgroundItem.notRegistered
        var o = AppOutside()
        o.background = { item }
        o.register = { item = .enabled }
        let resumed = Switch()
        let w = world(outside: o, change: { u in
            u.windowPass = { starter in
                guard await starter.enabled() else { return .waiting }
                resumed.on = true
                return .done
            }
        })
        let m = w.model
        m.onboarding.setupCompleted = true
        m.startUpdates()
        try await settle { m.updateNotice != nil }
        XCTAssertEqual(m.face.banner?.action, .registerAgain)
        XCTAssertFalse(resumed.on)
        m.perform(.registerAgain)
        m.poll()
        try await settle { resumed.on && !m.settings.updateInstalling }
        XCTAssertTrue(resumed.on)
        XCTAssertEqual(item, .enabled)
    }
}
