import Darwin
import Foundation
import StarterCore
import XCTest
@testable import HostKit

/// Only inert files under a new private root. No runner or daemon is started.
final class OrdinaryRunnerContinuityTests: XCTestCase {
    private let main = "00000000-0000-0000-0000-000000000001"
    private let extra = "00000000-0000-0000-0000-000000000002"
    private let instance = String(repeating: "2", count: 32)
    private let pin = String(repeating: "c", count: 40)

    private func scratch() throws -> URL {
        let path = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(path) }
        let root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func config(_ home: URL) -> DriverConfig {
        DriverConfig(paths: HostPaths(support: home), home: home, places: [home.appendingPathComponent("stand-in").path],
                     minimumVersion: CLIRelease.minimumVersion, starterExecutable: "stand-in")
    }

    func testStandardPinStillUsesExistingDriverPolicy() throws {
        try XCTSkipIf(Flavor.isLab, "The lab requires a different executable and checks external paths")
        let home = try scratch()
        let path = home.appendingPathComponent("stand-in")
        try Data("inert".utf8).write(to: path)
        XCTAssertEqual(chmod(path.path, 0o700), 0)
        let a = Adoption(executable: path.path, dataRoot: home.path, hostedEstablished: true)
        for configured in [false, true] {
            var settings = config(home)
            settings.updaterConfigured = configured
            if configured { settings.runnerParent = { true } }
            let valid = configured ? String(repeating: "b", count: 40) : pin
            for value in [valid, configured ? "wrong" : "bad", nil] as [String?] {
                settings.runnerPin = { url in
                    XCTAssertEqual(url.path, path.path)
                    return value
                }
                let driver = Driver(config: settings)
                driver.queue.sync {
                    XCTAssertEqual(driver.installedPin(a), value == valid ? valid : nil)
                    XCTAssertNil(driver.extras.scope)
                    XCTAssertNil(driver.preparedRunner)
                    XCTAssertFalse(driver.runnerInFlight)
                    XCTAssertTrue(driver.execute(.writePending(nil)))
                }
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["stand-in"])
    }

    func testReplacementDuringPinReadIsRefused() throws {
        try XCTSkipIf(Flavor.isLab, "The lab checks external executable paths")
        let home = try scratch()
        let tool = home.appendingPathComponent("stand-in")
        let bytes = Data("inert".utf8)
        try bytes.write(to: tool)
        XCTAssertEqual(chmod(tool.path, 0o700), 0)
        let a = Adoption(executable: tool.path, dataRoot: home.path, hostedEstablished: true)
        var settings = config(home)
        let valid = pin
        settings.runnerPin = { url in
            do { try bytes.write(to: url, options: .atomic) }
            catch { XCTFail("Replacement failed"); return nil }
            XCTAssertEqual(chmod(url.path, 0o700), 0)
            return valid
        }
        let driver = Driver(config: settings)
        let before = try XCTUnwrap(RunnerBinding.plain(tool.path))
        driver.queue.sync { XCTAssertNil(driver.installedPin(a)) }
        XCTAssertNotEqual(RunnerBinding.plain(tool.path), before)
    }

    private func context(_ home: URL, desired: Desired) -> RunnerContext {
        var a = Adoption(executable: home.appendingPathComponent("stand-in").path,
                         dataRoot: home.path, hostedEstablished: true)
        a.adoptionID = String(repeating: "a", count: 32)
        let intent = Intent(desired: desired, counter: 8, writer: "starter", requestID: "one", at: 9)
        return RunnerContext(adoption: a, mainGeneration: main, intent: intent, cdhash: pin)
    }

    func testUncertainMutationAndStatusKeepOwnerAndIDsAcrossReopen() throws {
        let home = try scratch()
        let paths = HostPaths(support: home)
        var c = context(home, desired: .stopped)
        let initial = try XCTUnwrap(RunnerStore(paths: paths, context: c))
        XCTAssertNil(initial.ownership)
        let poll = try XCTUnwrap(initial.reserve(.status()))
        XCTAssertTrue(initial.current(poll))
        c.ownership = try XCTUnwrap(initial.ownership)
        let store = try XCTUnwrap(RunnerStore(paths: paths, context: c))
        let status = try XCTUnwrap(store.reserve(.status()))
        XCTAssertEqual(status.id, poll.id)
        XCTAssertTrue(store.current(status))
        let first = try XCTUnwrap(store.reserve(.drain))
        XCTAssertEqual(store.finish(first, reply: .uncertain), .uncertain)
        let reopened = try XCTUnwrap(RunnerStore(paths: paths, context: c))
        XCTAssertEqual(reopened.ownership, store.ownership)
        XCTAssertEqual(reopened.reserve(.status())?.id, status.id)
        XCTAssertEqual(reopened.reserve(.drain)?.id, first.id)
        let recovered = try XCTUnwrap(reopened.reserve(.drain))
        XCTAssertEqual(first.id, recovered.id)
        XCTAssertEqual(try XCTUnwrap(first.input()), try XCTUnwrap(recovered.input()))
        XCTAssertTrue(reopened.current(first))
        XCTAssertEqual(reopened.finish(recovered, reply: .stopped([])), .stopped([]))
        XCTAssertFalse(reopened.current(first))
        XCTAssertEqual(reopened.finish(first, reply: .stopped([])), .superseded)
    }

    /// After a restart of the Mac the disk can have another number. A folder put in place of the first one has one too.
    func testAnotherNumberForTheDataFolderKeepsTheRunner() throws {
        let home = try scratch()
        let support = home.appendingPathComponent("support"), data = home.appendingPathComponent("data")
        for folder in [support, data] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let c = context(data, desired: .stopped)
        let store = try XCTUnwrap(RunnerStore(paths: HostPaths(support: support), context: c))
        XCTAssertNotNil(store.reserve(.status()))
        let owner = try XCTUnwrap(store.ownership)
        let before = try XCTUnwrap(RunnerBinding.directory(data.path))
        try FileManager.default.moveItem(at: data, to: home.appendingPathComponent("first"))
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertNotEqual(RunnerBinding.directory(data.path), before)
        XCTAssertEqual(RunnerStore(paths: HostPaths(support: support), context: c)?.ownership, owner)
    }

    func testWithdrawalIsStickyEvenWhenStorageFails() throws {
        for fails in [false, true] {
            let settings = config(try scratch())
            let driver = Driver(config: settings)
            driver.withdrawalStoresFail = fails
            driver.noteWithdrawn(instance)
            XCTAssertEqual(driver.withdrawalsStored, !fails)
            XCTAssertTrue(driver.isWithdrawn(instance))
            driver.withdrawalStoresFail = false
            driver.noteWithdrawn(instance)
            XCTAssertTrue(driver.withdrawalsStored)
            XCTAssertTrue(Driver(config: settings).isWithdrawn(instance))
        }
    }

    func testSuspensionCannotProceedWithoutStarterAuthority() throws {
        let home = try scratch()
        var settings = config(home)
        settings.runnerParent = { false }
        settings.runnerPin = { _ in XCTFail("unexpected pin lookup"); return nil }
        let driver = Driver(config: settings)
        let life = try lifecycle(.running)
        let scope = try XCTUnwrap(life.scope)
        let context = try XCTUnwrap(scope.standardContext)
        let child = ProcessIdentity(pid: 201, startTime: 50, boot: "boot")
        let nonce = String(repeating: "6", count: 32)
        let record = LaunchRecord(nonce: nonce, phase: .spawned, process: child, intentCounter: 8, unique: 101)
        let plan = RunnerLaunch(nonce: nonce, intent: context.intent, hash: pin,
                                facts: RunnerFacts(api: 1, mainGeneration: main, hasExtras: true),
                                local: scope.local, instance: instance, ownership: nil)
        driver.queue.sync {
            driver.beforeRunner = { _ in XCTFail("unexpected command") }
            driver.extras = life
            XCTAssertFalse(driver.validSuspension(plan, process: child, record: record))
            driver.challengeSuspended(plan, process: child, record: record)
            XCTAssertNil(driver.preparedRunner)
            XCTAssertFalse(driver.runnerInFlight)
        }
    }

    private func lifecycle(_ desired: Desired) throws -> RunnerLifecycle {
        let home = try scratch()
        var c = context(home, desired: desired)
        c.supervisor = false
        c.hasExtras = true
        let item = try XCTUnwrap(RunnerBinding.directory(home.path))
        let local = RunnerBinding.Local(support: item, data: item, host: item, lock: item, executable: item,
            seconds: 1, nanos: 0, records: Records(adoption: .value(c.adoption)), primary: .vacant(nil))
        let scope = RunnerLifecycle.Scope.standard(c, local)
        XCTAssertEqual(scope.standardContext, c)
        return RunnerLifecycle(scope: scope)
    }

    private func row(_ state: RunnerRow.State) -> RunnerRow {
        RunnerRow(profile: "work", generation: extra, enabled: state != .disabled, state: state, instance: nil)
    }

    func testStandardPinRetryAndPolling() throws {
        var life = try lifecycle(.running)
        XCTAssertEqual(life.next(now: 0, canStart: true), .status())
        life.receive(.absent([row(.disabled)]), action: .status(), now: 1)
        XCTAssertNil(life.next(now: 2, canStart: true))
        life.receive(.absent([row(.stopped)]), action: .status(), now: 11)
        XCTAssertNil(life.next(now: 12, canStart: false))
        XCTAssertEqual(life.next(now: 12, canStart: true), .start)
        XCTAssertEqual(life.next(now: 21, canStart: true), .status())

        life = try lifecycle(.running)
        life.receive(.absent([row(.stopped)]), action: .status(), now: 0)
        XCTAssertEqual(life.next(now: 1, canStart: true), .start)
        let reply = RunnerReply.running(instance: instance, children: [row(.parked)])
        life.receive(reply, action: .start, now: 2)
        let revision = try XCTUnwrap(life.revision)
        XCTAssertEqual(life.scope?.standardContext?.cdhash, pin)
        XCTAssertEqual(life.scope?.standardContext?.supervisor, true)
        let target = RunnerAction.retry(instance: instance, profile: "work", generation: extra)
        XCTAssertEqual(life.retry(profile: "work", generation: extra, revision: revision), target)
        XCTAssertNil(life.retry(profile: "work", generation: main, revision: revision))
        XCTAssertNil(life.next(now: 3, canStart: true))
        XCTAssertEqual(life.next(now: 12, canStart: true), .status())
        life.revision = nil
        XCTAssertNil(life.retry(profile: "work", generation: extra, revision: revision))
        life.receive(.uncertain, action: target, now: 13)
        XCTAssertEqual(life.next(now: 14, canStart: true), .status())
        life.receive(reply, action: .status(), now: 15)
        XCTAssertNil(life.next(now: 16, canStart: true))
        life.receive(.foreign, action: .status(), now: 17)
        XCTAssertTrue(life.exhausted)
        XCTAssertNil(life.next(now: 100, canStart: true))
        XCTAssertEqual(life.snapshot(stopping: false, busy: false).state, .foreign)
        XCTAssertNil(life.revision)
    }

    func testIncompleteLaunchAndDrainRequireConfirmation() throws {
        var life = try lifecycle(.running)
        for i in 0..<3 {
            let now = Double(i * 5)
            life.receive(.absent([row(.stopped)]), action: .status(), now: now)
            XCTAssertEqual(life.next(now: now, canStart: true), .start)
            life.receive(.refused(.incomplete), action: .start, now: now + 1)
            XCTAssertEqual(life.incompleteLaunch, .start)
            XCTAssertEqual(life.next(now: now + 2, canStart: true), .status())
        }
        life.receive(.absent([row(.stopped)]), action: .status(), now: 16)
        XCTAssertTrue(life.exhausted)
        XCTAssertNil(life.next(now: 100, canStart: true))

        life = try lifecycle(.stopped)
        let stop = RunnerAction.stop(instance: instance)
        life.receive(.running(instance: instance, children: [row(.parked)]), action: .status(), now: 0)
        XCTAssertEqual(life.next(now: 1, canStart: false), stop)
        life.receive(.uncertain, action: stop, now: 1)
        XCTAssertTrue(life.confirming)
        XCTAssertEqual(life.next(now: 2, canStart: false), .status())
        XCTAssertNotEqual(life.snapshot(stopping: true, busy: false).state, .down)
        life = try lifecycle(.stopped)
        life.receive(.unknown([]), action: .status(), now: 3)
        XCTAssertNil(life.next(now: 3, canStart: false))
        life.receive(.unknown([row(.starting)]), action: .status(), now: 6)
        XCTAssertEqual(life.next(now: 7, canStart: false), .drain)
        life.receive(.refused(.incomplete), action: .drain, now: 8)
        XCTAssertEqual(life.incompleteLaunch, .drain)
        XCTAssertEqual(life.next(now: 9, canStart: false), .status())
        for time in [10.0, 20, 30] { life.receive(.uncertain, action: .status(), now: time) }
        XCTAssertEqual(life.next(now: 100, canStart: false), .status())
        XCTAssertEqual(life.snapshot(stopping: true, busy: false).state, .incomplete)
    }

    func testStopRequiresCompleteBoundedReplyBeforeRetirement() throws {
        let home = try scratch()
        let c = context(home, desired: .stopped)
        let store = try XCTUnwrap(RunnerStore(paths: HostPaths(support: home), context: c))
        let request = try XCTUnwrap(store.reserve(.stop(instance: instance)))
        let child = ["profile": "work", "generation": extra, "enabled": true, "state": "stopped"] as [String: Any]
        let frame = try JSONSerialization.data(withJSONObject: [
            "ok": true, "v": 1, "request_id": request.id, "counter": c.intent.counter,
            "main_generation": main, "responder_cdhash": pin, "state": "stopped", "children": [child]
        ] as [String: Any], options: [.sortedKeys])
        func receipt(_ bytes: Data, exit: Int32 = 0) -> RunnerReply {
            request.decode(bytes, exit: exit, supervisor: false, hasExtras: true)
        }
        let excess = frame + Data(repeating: 32, count: 16_385 - frame.count)
        for reply in [receipt(Data()), receipt(Data(frame.dropLast())), receipt(frame, exit: 75), receipt(excess)] {
            XCTAssertEqual(reply, .uncertain)
            XCTAssertEqual(store.finish(request, reply: reply), .uncertain)
            XCTAssertTrue(store.current(request))
        }
        XCTAssertEqual(store.finish(request, reply: receipt(frame)), .stopped([row(.stopped)]))
        XCTAssertFalse(store.current(request))
    }

    func testUntargetedStatusKeepsSeparateIDAndChecksResponder() throws {
        let home = try scratch()
        let c = context(home, desired: .running)
        let store = try XCTUnwrap(RunnerStore(paths: HostPaths(support: home), context: c))
        let ordinary = try XCTUnwrap(store.reserve(.status()))
        let targeted = try XCTUnwrap(store.reserve(.status(instance: instance)))
        XCTAssertNil(ordinary.action.instance)
        XCTAssertNotEqual(ordinary.id, targeted.id)
        let child = ["profile": "work", "generation": extra, "enabled": true, "state": "parked"] as [String: Any]
        var raw: [String: Any] = ["v": 1, "request_id": ordinary.id, "responder_cdhash": pin,
            "ok": true, "state": "running", "main_generation": main, "counter": 8, "instance": instance, "children": [child]]
        let bytes = try JSONSerialization.data(withJSONObject: raw)
        XCTAssertEqual(ordinary.decode(bytes, exit: 0, supervisor: true, hasExtras: true),
                       .running(instance: instance, children: [row(.parked)]))
        XCTAssertEqual(targeted.decode(bytes, exit: 0, supervisor: true, hasExtras: true), .uncertain)
        raw["responder_cdhash"] = String(repeating: "d", count: 40)
        let changed = try JSONSerialization.data(withJSONObject: raw)
        XCTAssertEqual(ordinary.decode(changed, exit: 0, supervisor: true, hasExtras: true), .uncertain)
    }
}
