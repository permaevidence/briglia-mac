import Darwin
import Foundation
import Security
import StarterCore
import XCTest
@testable import HostKit

final class OrdinaryRunnerTests: LabCase {
    private let script = ExtrasDriverTests.Script()

    private func configure(linked: Bool = false) throws {
        let starter = try XCTUnwrap(Proc.executable(of: getpid()))
        let standard = DriverConfig.standard(starterExecutable: starter)
        XCTAssertFalse(standard.updaterConfigured)
        XCTAssertEqual(standard.runnerParent?(), true)
        lab.config.starterExecutable = starter
        lab.config.runnerParent = standard.runnerParent
        lab.config.runnerPin = standard.runnerPin
        lab.config.standardFolders = false
        lab.config.expectedDataRoot = linked ? nil : lab.data.url.path
        lab.config.extraEnvironment["BRIGLIA_INSTANCE_ID"] = String(repeating: "7", count: 32)
        lab.config.extraEnvironment["BRIGLIA_FAKE_VERSION"] = "\(CLIRelease.minimumVersion)-dev"
        lab.newStarter()
        // The existing stand-in has no discovery capabilities array and
        // accepts only the legacy helper environment. Check the real
        // command environment independently below.
        lab.driver.runnerCapabilities = { _ in ["unified_updates"] }
        lab.driver.beforeRunner = { [script, weak lab = self.lab] action in
            if let lab { script.prepare(action, in: lab) }
        }
        lab.temper(["runner_parent": Int(getpid()), "runner_facts": script.facts,
                    "telegram_bot": "@standin", "unified_updates": true,
                    "host_updates_report_refused": "unavailable", "updates": ["generation": 4]])
        lab.adopt()
    }

    private func start() throws -> Snapshot {
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        let on = lab.until("hosted daemon and parked extra", 120) {
            $0.view == "running" && $0.pending == nil && $0.extras?.rows.first?.canRetry == true
        }
        XCTAssertTrue(on.ownerIsOwnChild)
        XCTAssertEqual(on.ownerParentedHere, true)
        XCTAssertEqual(on.updates?.managed, false)
        XCTAssertNil(on.updates?.hostReportAt)
        XCTAssertEqual(on.updates?.generation, 4)
        XCTAssertEqual(on.extras?.ownedSupervisor, true)
        let launch = try XCTUnwrap(lab.launch)
        let process = try XCTUnwrap(launch.process)
        let env = try XCTUnwrap(Proc.environment(of: process.pid))
        XCTAssertEqual(env["BRIGLIA_HOST_NONCE"], launch.nonce)
        XCTAssertEqual(env["BRIGLIA_HOST_FEATURES"], "unified_updates,host_api_max=1,runner_v1")
        return on
    }

    func testStandardPinAcceptsAdHocCodeAndRejectsInvalidCode() throws {
        let standard = DriverConfig.standard(starterExecutable: try XCTUnwrap(Proc.executable(of: getpid())))
        let program = lab.home.appendingPathComponent("private-copy")
        try FileManager.default.copyItem(at: Lab.procStandIn, to: program)
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(program as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)), &info) == errSecSuccess,
              let dict = info as? [String: Any], let flags = dict[kSecCodeInfoFlags as String] as? UInt32,
              SecCodeSignatureFlags(rawValue: flags).contains(.adhoc) else {
            return XCTFail("Expected the copied ProcStandIn to have an ad hoc signature")
        }
        let expected = try XCTUnwrap(UpdateIdentity.cdhash(program))
        XCTAssertEqual(standard.runnerPin(program), expected)
        let invalid = lab.root.appendingPathComponent("invalid")
        try Data("invalid".utf8).write(to: invalid)
        XCTAssertNil(standard.runnerPin(invalid))
    }

    func testStandardHooksAndDirectCommandIncarnation() throws {
        XCTAssertNil(lab.config.runnerParent)
        let wrong = DriverConfig.standard(starterExecutable: lab.executable)
        XCTAssertEqual(wrong.runnerParent?(), false)
        try configure()
        let adoption = try XCTUnwrap(lab.adoption)
        let disk = try XCTUnwrap(UpdateIdentity.cdhash(URL(fileURLWithPath: lab.executable)))
        XCTAssertEqual(lab.driver.installedPin(adoption), disk)
        var base = lab.driver.environment(for: adoption, nonce: nil)
        XCTAssertEqual(base["BRIGLIA_HOST_FEATURES"], "unified_updates,host_api_max=1")
        base["BRIGLIA_HOST_NONCE"] = "foreign"
        base["BRIGLIA_INHERITED_FD"] = "4"
        base["BRIGLIA_SUPERVISED"] = "1"
        let env = try XCTUnwrap(Driver.runnerCommandEnvironment(base))
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        XCTAssertEqual(proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, size), size)
        let parent = "\(getpid()).\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)"
        XCTAssertEqual(env["BRIGLIA_HOST"], "mac-app/1")
        XCTAssertEqual(env["BRIGLIA_HOST_FEATURES"], "unified_updates,host_api_max=1,runner_v1,runner_parent=\(parent)")
        XCTAssertEqual(env["XDG_DATA_HOME"], lab.dataHome.path)
        XCTAssertNil(env["BRIGLIA_HOST_NONCE"])
        XCTAssertNil(env["BRIGLIA_INSTANCE_ID"])
        XCTAssertNil(env["BRIGLIA_INHERITED_FD"])
        XCTAssertNil(env["BRIGLIA_SUPERVISED"])
        base["BRIGLIA_HOST_FEATURES"] = "host_api_max=1"
        XCTAssertNil(Driver.runnerCommandEnvironment(base))
    }

    func testUnreportedOnRetryOffOn() throws {
        try configure()
        let on = try start()
        let first = try XCTUnwrap(lab.launch)
        let revision = try XCTUnwrap(on.extras?.revision)
        let request = HostRequest.retryExtra(profile: "work", generation: script.work, revision: revision)
        XCTAssertEqual(lab.ask(request).code, "recorded")
        XCTAssertEqual(lab.ask(request).code, "refused")
        _ = lab.until("retry", 120) { $0.extras?.rows.first?.state == "waiting" }
        XCTAssertEqual(lab.launch, first)
        XCTAssertEqual(lab.ask(.stop(instance: on.owner?.instanceID, confirmed: true)).code, "recorded")
        let off = lab.until("verified stop", 45) { $0.view == "off" && $0.extras?.state == .down }
        XCTAssertNil(off.owner)
        XCTAssertEqual(off.extras?.rows.first?.enabled, true)
        XCTAssertEqual(Proc.state(of: try XCTUnwrap(first.process)), .gone)
        let file = lab.data.url.appendingPathComponent("fake.json")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let requests = try XCTUnwrap(json["update_requests"] as? [[String: Any]])
        let quit = try XCTUnwrap(requests.first { $0["type"] as? String == "quit" })
        XCTAssertEqual(quit["condition"] as? String, "confirmed")
        XCTAssertEqual(quit["instance_id"] as? String, on.owner?.instanceID)
        XCTAssertNil(json["reported_managed"])
        lab.driver.queue.sync { self.script.parked = true }
        _ = try start()
        XCTAssertNotEqual(lab.launch?.nonce, first.nonce)
        let calls = lab.driver.queue.sync { self.script.calls }
        XCTAssertEqual(calls.filter { $0 == .start }.count, 2)
        XCTAssertEqual(calls.filter { $0.verb == "stop" }, [.stop(instance: script.instance)])
        XCTAssertEqual(calls.filter { $0.verb == "retry" }.count, 1)
    }

    func testTheOthersStartRetryAndStopWithTheDataFolderBehindALink() throws {
        let disk = lab.root.appendingPathComponent("disk")
        try FileManager.default.moveItem(at: lab.data.url, to: disk)
        try FileManager.default.createSymbolicLink(at: lab.data.url, withDestinationURL: disk)
        try configure(linked: true)
        let on = try start()
        XCTAssertEqual(lab.adoption?.dataRoot, lab.data.url.path)
        let revision = try XCTUnwrap(on.extras?.revision)
        XCTAssertEqual(lab.ask(.retryExtra(profile: "work", generation: script.work, revision: revision)).code, "recorded")
        _ = lab.until("retry", 120) { $0.extras?.rows.first?.state == "waiting" }
        XCTAssertEqual(lab.ask(.stop(instance: on.owner?.instanceID, confirmed: true)).code, "recorded")
        _ = lab.until("verified stop", 45) { $0.view == "off" && $0.extras?.state == .down }
        let calls = lab.driver.queue.sync { self.script.calls }
        XCTAssertEqual(calls.filter { $0 == .start }.count, 1)
        XCTAssertEqual(calls.filter { $0.verb == "stop" }, [.stop(instance: script.instance)])
    }

    /// 0.1.5 could do this too. The other assistants can't be used through a link to the program yet, and an Off must
    /// not wait for them.
    func testTheFirstGoesOnAndOffWithItsProgramBehindALink() throws {
        let local = lab.home.appendingPathComponent(".local"), files = lab.home.appendingPathComponent("files")
        try FileManager.default.moveItem(at: local, to: files)
        try FileManager.default.createSymbolicLink(at: local, withDestinationURL: files)
        try configure()
        XCTAssertEqual(lab.adoption?.executable, lab.executable)
        for _ in 1...2 {
            XCTAssertEqual(lab.ask(.start).code, "recorded")
            let on = lab.until("on", 30) { $0.view == "running" && $0.pending == nil }
            XCTAssertTrue(on.ownerIsOwnChild)
            XCTAssertNil(on.extras)
            XCTAssertEqual(lab.ask(.stop(instance: on.owner?.instanceID, confirmed: true)).code, "recorded")
            XCTAssertNil(lab.until("off", 30) { $0.view == "off" && $0.pending == nil }.extras)
        }
        XCTAssertEqual(lab.driver.queue.sync { self.script.calls }, [])
    }

    /// "Stop using the app" saves its record, asks for Off, and goes on only once every assistant is known to be off.
    func testOffEndsTheOthersTooWhileTheAppIsBeingLeft() throws {
        try configure()
        let on = try start()
        let leave = AppLeaveRecord(phase: .stopping, started: Date(), phaseAt: Date(), executable: lab.executable, dataRoot: lab.data.url.path)
        XCTAssertTrue(JSONFile.write(leave, to: lab.config.paths.leave))
        XCTAssertEqual(lab.tick().extras?.state, .running, "nothing was stopped yet")
        XCTAssertEqual(lab.ask(.stop(instance: on.owner?.instanceID, confirmed: true)).code, "recorded")
        _ = lab.until("all off", 45) { $0.view == "off" && $0.pending == nil && $0.extras?.state == .down }
        XCTAssertEqual(lab.driver.queue.sync { self.script.calls }.filter { $0.verb == "stop" }, [.stop(instance: script.instance)])
    }

    func testLiveScopeCannotAuthorizeLegacyOrUpdateHandover() throws {
        try configure()
        _ = try start()
        let driver = lab.driver
        try driver.queue.sync {
            let context = try XCTUnwrap(driver.extras.scope?.standardContext)
            XCTAssertNotNil(driver.runnerBinding(context))
            var old = context
            old.ordinaryVersion = nil
            XCTAssertNil(driver.runnerBinding(old))
            var mixed = context
            mixed.ordinaryVersion = CLIRelease.minimumVersion
            XCTAssertNil(driver.runnerBinding(mixed))
            var missing = context
            missing.owner = nil
            XCTAssertNil(driver.runnerBinding(missing))
            var pending = PendingOperation(id: "switch", kind: .switch, phase: .handover,
                                           counterAtRecord: context.intent.counter, at: 1)
            pending.updateHandover = true
            XCTAssertTrue(JSONFile.write(pending, to: driver.config.paths.pending))
            XCTAssertNil(driver.runnerBinding(context))
        }
    }

    func testMissingDiscoveryCapabilityDoesNotAdvertiseOrControl() throws {
        try configure()
        lab.driver.runnerCapabilities = { $0["capabilities"] as? [String] }
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        _ = lab.until("primary only") { $0.view == "running" && $0.pending == nil }
        let process = try XCTUnwrap(lab.launch?.process)
        XCTAssertEqual(Proc.environment(of: process.pid)?["BRIGLIA_HOST_FEATURES"], "unified_updates,host_api_max=1")
        XCTAssertEqual(lab.tick().extras?.state, .unavailable)
        XCTAssertTrue(lab.driver.queue.sync { self.script.calls.isEmpty })
    }

    func testWorkerRechecksHostedGenerationAndImageBeforeDelivery() throws {
        try configure()
        _ = try start()
        let driver = lab.driver
        let receipt = lab.data.url.appendingPathComponent("fake-runner-id")
        let original = try XCTUnwrap(JSONFile.read(String.self, at: receipt).value)
        let context = try driver.queue.sync { try XCTUnwrap(driver.extras.scope?.standardContext) }
        for (generation, image) in [(5, 1), (4, 2)] {
            let reply = answer {
                let done = expectation(description: "stale host rejected")
                var result: RunnerReply?
                driver.queue.sync {
                    driver.beforeRunner = { [script, weak lab = self.lab] action in
                        guard let lab else { return }
                        script.prepare(action, in: lab)
                        lab.temper(["updates": ["generation": generation], "image": image])
                    }
                    driver.runner(.status(instance: self.script.instance), for: context) {
                        result = $0
                        done.fulfill()
                    }
                }
                wait(for: [done], timeout: 120)
                return result ?? .unsupported
            }
            XCTAssertEqual(reply, .uncertain)
            XCTAssertEqual(JSONFile.read(String.self, at: receipt).value, original)
        }
    }

    func testIdenticalReplacementCannotSpendLiveRevision() throws {
        try configure()
        let on = try start()
        let revision = try XCTUnwrap(on.extras?.revision)
        let driver = lab.driver
        try driver.queue.sync {
            let context = try XCTUnwrap(driver.extras.scope?.standardContext)
            let replacement = self.lab.root.appendingPathComponent("replacement")
            try FileManager.default.copyItem(at: Lab.standIn, to: replacement)
            XCTAssertEqual(rename(replacement.path, self.lab.executable), 0)
            XCTAssertEqual(driver.installedPin(context.adoption), context.cdhash)
            XCTAssertNil(driver.runnerBinding(context))
        }
        XCTAssertEqual(lab.ask(.retryExtra(profile: "work", generation: script.work, revision: revision)).code, "refused")
        XCTAssertEqual(driver.queue.sync { self.script.asked }, [.status(), .start])
    }
}

extension OrdinaryRunnerTests {
    // Queue the observation before the worker's first synchronous check.
    // Take the CLI side of the lock only after the normal intent and host reads.
    private func contendDuring(_ target: RunnerAction, replace: Bool = false) -> XCTestExpectation {
        let observed = expectation(description: "contended extras observation")
        let driver = lab.driver
        let prepare = driver.beforeRunner
        driver.beforeRunner = { [weak driver] action in
            prepare?(action)
            guard action == target, let driver else { return }
            driver.beforeRunner = prepare
            driver.queue.async {
                defer { observed.fulfill() }
                guard driver.runnerInFlight, let scope = driver.extras.scope,
                      let context = scope.standardContext, let binding = driver.runnerBinding(context)
                else { return XCTFail("expected an admitted ordinary command") }
                let path = DataRoot(context.adoption.dataRoot).intentLock
                var held: FileLock?
                driver.afterLook = {
                    if replace {
                        XCTAssertEqual(rename(path.path, path.appendingPathExtension("original").path), 0)
                    }
                    held = FileLock(path, exclusive: true, blocking: false, createFolder: replace)
                }
                let seen = driver.observe()
                driver.afterLook = nil
                guard let held else { return XCTFail("exclusive intent lock was not taken") }
                XCTAssertEqual(seen.obs.intent, .value(context.intent))
                // Could not look: nothing is forgotten, and nothing may be asked for in this pass.
                XCTAssertFalse(seen.extrasChecked)
                XCTAssertEqual(seen.extras?.state, .checking)
                XCTAssertEqual(seen.extras?.ownedSupervisor, false)
                XCTAssertNil(seen.extras?.revision)
                XCTAssertFalse(seen.obs.ownedExtras)
                XCTAssertNil(driver.extras.armed)
                XCTAssertEqual(driver.extras.scope, scope)
                XCTAssertNil(driver.runnerLocal(context.adoption, intent: context.intent))
                XCTAssertNil(driver.runnerBinding(context))
                held.unlock()
                XCTAssertEqual(driver.runnerBinding(context) == binding, !replace)
            }
        }
        return observed
    }

    func testBusyLockKeepsAStartOnItsWay() throws {
        try configure()
        let observed = contendDuring(.start)
        let on = try start()
        wait(for: [observed], timeout: 1)
        lab.driver.queue.sync {
            XCTAssertEqual(self.script.asked, [.status(), .start])
            XCTAssertEqual(self.lab.driver.extras.armed, self.script.instance)
        }
        XCTAssertEqual(lab.ask(.stop(instance: on.owner?.instanceID, confirmed: true)).code, "recorded")
        _ = lab.until("ordinary stop after contention", 45) { $0.view == "off" && $0.extras?.state == .down }
        let calls = lab.driver.queue.sync { self.script.calls }
        XCTAssertEqual(calls.filter { $0 == .start }.count, 1)
        XCTAssertEqual(calls.filter { $0.verb == "stop" }, [.stop(instance: script.instance)])
    }

    /// Briglia reports the runner before the answer to our own Start is here: Off is kept, not refused.
    func testOffIsKeptWhileOurOwnStartIsOnItsWay() throws {
        try configure()
        let observed = expectation(description: "runner seen before the answer")
        let driver = lab.driver
        let prepare = driver.beforeRunner
        driver.beforeRunner = { [script, weak driver, weak lab = self.lab] action in
            prepare?(action)
            guard action == .start, let driver, let lab else { return }
            driver.beforeRunner = prepare
            driver.queue.async {
                defer { observed.fulfill() }
                var facts = script.facts
                lab.temper(["runner_facts": facts])
                let seen = driver.observe()
                XCTAssertTrue(driver.runnerInFlight)
                XCTAssertTrue(seen.obs.supervisor)
                XCTAssertEqual(seen.extras?.state, .checking)
                XCTAssertFalse(seen.obs.ownedExtras)
                XCTAssertTrue(seen.obs.checkingSupervisor)
                facts["supervisor"] = false
                lab.temper(["runner_facts": facts])
            }
        }
        _ = try start()
        wait(for: [observed], timeout: 1)
        // A Start whose answer wasn't clear is looked at once more. It is never sent again.
        XCTAssertEqual(driver.queue.sync { self.script.asked }, [.status(), .start])
    }

    /// With all of them off, the open window notices who is opened or closed in a Terminal of its own. It only looks.
    func testWhileOffTheWindowNoticesWhoIsOpenInTerminal() throws {
        try configure()
        let on = try start()
        XCTAssertEqual(lab.ask(.stop(instance: on.owner?.instanceID, confirmed: true)).code, "recorded")
        let off = lab.until("all off", 45) { $0.view == "off" && $0.pending == nil && $0.extras?.state == .down }
        XCTAssertEqual(off.extras?.rows.map(\.state), ["stopped"])
        let driver = lab.driver
        let adoption = try XCTUnwrap(lab.driver.queue.sync { driver.readRecords().adoption.value })
        let before = driver.queue.sync { self.script.calls.count }
        var looks = 0
        func look(elsewhere: Bool, lost: Bool = false) -> Snapshot {
            driver.queue.sync { (self.script.elsewhere, self.script.lost) = (elsewhere, lost) }
            looks += 1
            XCTAssertEqual(lab.ask(.lookAtOthers).code, "ok")
            _ = lab.until("look \(looks)", 120) { _ in
                driver.queue.sync { self.script.calls.count == before + looks && !driver.runnerInFlight }
            }
            let seen = lab.tick()
            XCTAssertEqual(seen.view, "off")
            XCTAssertEqual(seen.extras?.state, .down)
            XCTAssertFalse(driver.queue.sync { driver.extrasOutstanding(adoption) }, "a look leaves nothing to finish")
            return seen
        }
        let opened = look(elsewhere: true)
        XCTAssertEqual(opened.extras?.rows.map(\.state), ["elsewhere"])
        XCTAssertGreaterThan(try XCTUnwrap(opened.extras?.lookedAt), try XCTUnwrap(off.extras?.lookedAt))
        let unanswered = look(elsewhere: false, lost: true)
        XCTAssertEqual(unanswered.extras, opened.extras, "one look without an answer changes nothing")
        XCTAssertEqual(look(elsewhere: false).extras?.rows.map(\.state), ["stopped"])
        XCTAssertTrue(driver.queue.sync { self.script.calls.suffix(looks).allSatisfy { $0 == .status() } })

        // Nobody asks: nobody looks. A question during a look gets a look of its own.
        driver.queue.sync { driver.extras.nextCheck = 0 }
        for _ in 0..<3 { lab.ask(.snapshot); lab.tick() }
        driver.queue.sync { driver.runnerInFlight = true }
        lab.ask(.lookAtOthers)
        lab.tick()
        XCTAssertEqual(driver.queue.sync { self.script.calls.count }, before + looks)
        driver.queue.sync { driver.runnerInFlight = false }
        _ = lab.until("the look asked for", 5) { _ in driver.queue.sync { self.script.calls.count == before + looks + 1 } }
    }

    func testOneFailedLookWhileOffKeepsTheAssistants() throws {
        try configure()
        let on = try start()
        XCTAssertEqual(lab.ask(.stop(instance: on.owner?.instanceID, confirmed: true)).code, "recorded")
        let off = lab.until("all off", 45) { $0.view == "off" && $0.pending == nil && $0.extras?.state == .down }
        let rows = try XCTUnwrap(off.extras?.rows)
        XCTAssertFalse(rows.isEmpty)
        let driver = lab.driver
        func look() -> Snapshot {
            driver.noteAppContact()
            driver.queue.sync { driver.discovered = (at: Date.distantPast, value: nil) }
            return lab.tick()
        }
        XCTAssertEqual(look().extras?.state, .down)
        lab.temper(["discover_fails": true])
        for _ in 0..<2 {
            let shown = look()
            XCTAssertEqual(shown.extras?.state, .checking)
            XCTAssertEqual(shown.extras?.rows, rows)
        }
        // After three looks it is said that they can't be checked.
        XCTAssertEqual(look().extras?.state, .incomplete)
        lab.temper(["discover_fails": nil])
        XCTAssertEqual(look().extras?.state, .down)
    }

    func testReplacedLockEndsAStartOnItsWay() throws {
        try configure()
        let observed = contendDuring(.start, replace: true)
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        let blocked = lab.until("replacement invalidates Start", 120) { snapshot in
            snapshot.extras?.state == .unavailable && self.lab.driver.queue.sync {
                self.script.calls.contains(.start) && !self.lab.driver.runnerInFlight
            }
        }
        wait(for: [observed], timeout: 1)
        XCTAssertNil(blocked.extras?.revision)
        lab.driver.queue.sync {
            XCTAssertNil(self.lab.driver.extras.scope)
            XCTAssertNil(self.lab.driver.extras.armed)
            XCTAssertEqual(self.script.asked, [.status(), .start])
        }
    }

    func testBusyLockKeepsTheAnswerOfACheck() throws {
        try configure()
        let observed = contendDuring(.status())
        _ = try start()
        wait(for: [observed], timeout: 1)
        XCTAssertEqual(lab.driver.queue.sync { self.script.asked }, [.status(), .start])
    }

    /// Twelve seconds pass between two looks: the last answer of the runner is then too old to act on.
    private func age() {
        lab.driver.queue.sync { self.lab.driver.extras.nextCheck -= 12 }
    }

    /// Two simulated minutes in which the CLI answers late, busy, in part, or not at all.
    func testHarmlessMomentsKeepTheRunnerAndSendOneStartAndOneStop() throws {
        try configure()
        let on = try start()
        let driver = lab.driver
        let rows = try XCTUnwrap(on.extras?.rows)
        let process = try XCTUnwrap(lab.launch?.process)
        let lock = DataRoot(try XCTUnwrap(lab.adoption).dataRoot).intentLock
        let facts = script.facts
        let partial = facts.filter { $0.key != "has_extras" && $0.key != "main_generation" }
        func checked(_ what: String) {
            lab.until(what, 60) {
                driver.noteAppContact()
                return $0.extras?.state == .running && $0.extras?.revision != nil && $0.view == "running"
            }
        }
        for round in 0..<2 {
            for fault in ["late", "busy", "partial", "lock", "lost"] {
                let what = "\(fault), round \(round)"
                driver.noteAppContact()
                var held: FileLock?
                switch fault {
                case "late": lab.temper(["host_status_silent": true])
                case "busy": lab.temper(["updates": ["generation": NSNull()] as [String: Any]])
                case "partial": lab.temper(["runner_facts": partial])
                case "lock":
                    driver.queue.sync {
                        driver.afterLook = { held = held ?? FileLock(lock, exclusive: true, blocking: false, createFolder: false) }
                    }
                default: driver.queue.sync { self.script.lost = true }
                }
                age()
                var shown = lab.tick()
                if fault == "lost" {
                    shown = lab.until(what, 60) {
                        driver.noteAppContact()
                        return $0.extras?.state == .checking
                    }
                }
                XCTAssertEqual(shown.extras?.state, .checking, what)
                XCTAssertEqual(shown.extras?.ownedSupervisor, true, what)
                XCTAssertEqual(shown.extras?.rows.map(\.profile), rows.map(\.profile), what)
                XCTAssertEqual(shown.extras?.rows.map(\.generation), rows.map(\.generation), what)
                XCTAssertNil(shown.extras?.revision, what)
                XCTAssertNotEqual(shown.view, "supervised", what)
                driver.queue.sync {
                    driver.afterLook = nil
                    self.script.lost = false
                }
                held?.unlock()
                lab.temper(["host_status_silent": nil, "updates": ["generation": 4], "runner_facts": facts])
                age()
                checked("checked again after \(what)")
                XCTAssertEqual(lab.launch?.process, process, what)
            }
        }
        // Off works although the last answer of the runner is too old by now.
        age()
        XCTAssertEqual(lab.ask(.stop(instance: on.owner?.instanceID, confirmed: true)).code, "recorded")
        _ = lab.until("off", 45) { $0.view == "off" && $0.extras?.state == .down }
        for _ in 0..<3 { XCTAssertEqual(lab.tick().view, "off") }
        let calls = driver.queue.sync { self.script.calls }
        XCTAssertEqual(calls.filter { $0 == .start }.count, 1)
        XCTAssertEqual(calls.filter { $0.verb == "stop" }, [.stop(instance: script.instance)])
        XCTAssertFalse(calls.contains { $0.verb == "retry" || $0.verb == "drain" })
    }

    private func assertForgotten(_ change: (ProcessIdentity) -> Void) throws {
        try configure()
        let on = try start()
        let old = try XCTUnwrap(on.extras?.revision)
        let process = try XCTUnwrap(lab.launch?.process)
        let before = lab.driver.queue.sync { self.script.calls.count }
        change(process)
        let seen = lab.tick()
        let sent = lab.driver.queue.sync { self.script.calls.dropFirst(before) }
        XCTAssertEqual(seen.extras?.rows ?? [], [])
        XCTAssertNotEqual(seen.extras?.ownedSupervisor, true)
        XCTAssertNil(seen.extras?.revision)
        XCTAssertTrue(sent.allSatisfy { $0.verb == "status" })
        XCTAssertEqual(lab.ask(.retryExtra(profile: "work", generation: script.work, revision: old)).code, "refused")
    }

    func testAnotherImageIsForgottenAtOnce() throws {
        try assertForgotten { _ in self.lab.temper(["image": 2]) }
    }

    func testAnotherRegistryIsForgottenAtOnce() throws {
        try assertForgotten { _ in
            var facts = self.script.facts
            facts["main_generation"] = "00000000-0000-0000-0000-000000000009"
            self.lab.temper(["runner_facts": facts])
        }
        for _ in 0..<3 { XCTAssertEqual(lab.tick().extras?.rows ?? [], []) }
        XCTAssertEqual(lab.driver.queue.sync { self.script.asked }, [.status(), .start])
    }

    func testAnEndedProcessIsForgottenAtOnce() throws {
        try assertForgotten { process in
            XCTAssertEqual(kill(process.pid, SIGKILL), 0)
            let end = Date().addingTimeInterval(30)
            while Proc.state(of: process) != .gone, Date() < end { usleep(20_000) }
            XCTAssertEqual(Proc.state(of: process), .gone)
        }
    }
}

/// Briglia updates itself under the running app: another program at the same place goes on in the same process.
extension OrdinaryRunnerTests {
    private func updateBriglia(endsRunner: Bool = false) throws {
        let program = lab.root.appendingPathComponent("next")
        try FileManager.default.copyItem(at: Lab.standIn, to: program)
        let signed = UpdateTools.system.run("/usr/bin/codesign", ["--force", "-s", "-", "-i", "next", program.path], 60)
        XCTAssertEqual(signed.status, 0, signed.errors)
        let process = try XCTUnwrap(lab.launch?.process)
        try lab.driver.queue.sync {
            if endsRunner { (self.script.active, self.script.orphan) = (false, true) }
            let before = try XCTUnwrap(Proc.image(of: process.pid))
            self.lab.temper(["version": "99.0.0", "image": 2, "runner_facts": self.script.facts])
            XCTAssertNotEqual(UpdateIdentity.cdhash(program), UpdateIdentity.cdhash(URL(fileURLWithPath: self.lab.executable)))
            XCTAssertEqual(rename(program.path, self.lab.executable), 0)
            XCTAssertEqual(kill(process.pid, SIGUSR1), 0)
            let end = Date().addingTimeInterval(30)
            while Proc.image(of: process.pid).map({ $0 == before }) ?? true, Date() < end { usleep(20_000) }
            XCTAssertNotEqual(Proc.image(of: process.pid), before)
        }
    }

    private func assertOthersComeBack(endsRunner: Bool) throws {
        try configure()
        _ = try start()
        let first = try XCTUnwrap(lab.launch)
        try updateBriglia(endsRunner: endsRunner)
        let on = lab.until("the others are back after the update", 45) {
            $0.owner?.version == "99.0.0" && $0.extras?.state == .running && $0.extras?.rows.first?.canRetry == true
        }
        XCTAssertEqual(on.view, "running")
        XCTAssertEqual(on.extras?.rows.map(\.profile), ["work"])
        for _ in 0..<4 { lab.tick() }
        XCTAssertEqual(lab.launch?.process, first.process)
        XCTAssertEqual(lab.launch?.nonce, first.nonce)
        let calls = lab.driver.queue.sync { self.script.calls }
        XCTAssertEqual(calls.filter { $0 == .start }.count, 2, "one before the update, one after it")
        XCTAssertFalse(calls.contains { $0.verb == "stop" || $0.verb == "drain" })
        XCTAssertEqual(lab.ask(.stop(instance: on.owner?.instanceID, confirmed: true)).code, "recorded")
        _ = lab.until("off", 45) { $0.view == "off" && $0.extras?.state == .down }
    }

    func testUpdateKeepsTheOtherAssistants() throws { try assertOthersComeBack(endsRunner: false) }

    func testUpdateThatEndedTheRunnerStartsOneNewRunner() throws { try assertOthersComeBack(endsRunner: true) }
}
