import Darwin
import Foundation
import XCTest
import StarterCore
@testable import HostKit

/// Only Lab's FakeBriglia and ProcStandIn are started here.
final class RunnerClientTests: LabCase {
    let main = "00000000-0000-0000-0000-000000000001"
    let extra = "00000000-0000-0000-0000-000000000002"
    let other = "00000000-0000-0000-0000-000000000003"
    let instance = String(repeating: "1", count: 32)

    func facts(_ supervisor: Bool) -> [String: Any] {
        ["registry": true, "supervisor": supervisor, "main_generation": main, "runner_api": 1, "has_extras": true]
    }

    func reply(_ state: String, child: String = "stopped") -> [String: Any] {
        var result: [String: Any] = ["state": state, "children": [
            ["profile": "work", "generation": extra, "enabled": true, "state": child] as [String: Any]
        ]]
        if state == "running" || state == "stopping" { result["instance"] = instance }
        return result
    }

    var lastID: String? { JSONFile.read(String.self, at: lab.data.url.appendingPathComponent("fake-runner-id")).value }

    func prepare(_ desired: Desired = .running) throws -> RunnerContext {
        lab.config.expectedDataRoot = lab.data.url.path
        lab.config.standardFolders = false
        lab.newStarter()
        var a = Adoption(executable: lab.executable, dataRoot: lab.data.url.path, hostedConsent: true, permissionsPassed: "full")
        a.adoptionID = String(repeating: "2", count: 32)
        XCTAssertTrue(JSONFile.write(a, to: lab.config.paths.adoption))
        _ = IntentFile.write(lab.data, desired: desired, operation: "initial", expectedCounter: 0, now: 1)
        lab.temper(["runner_parent": Int(getpid()), "runner_facts": facts(false),
                    "runner_expected": ["action": "status"], "runner_response": reply("absent")])
        return try current()
    }

    func current() throws -> RunnerContext {
        let hash = try XCTUnwrap(UpdateIdentity.cdhash(URL(fileURLWithPath: lab.executable)))
        return RunnerContext(adoption: try XCTUnwrap(lab.adoption), mainGeneration: main,
                             intent: try XCTUnwrap(lab.intent.value), cdhash: hash)
    }

    func call(_ action: RunnerAction, _ context: RunnerContext) -> RunnerReply {
        answer { once(action, context) }
    }

    private func once(_ action: RunnerAction, _ context: RunnerContext) -> RunnerReply {
        let done = expectation(description: "runner reply")
        let driver = lab.driver
        var result: RunnerReply?
        driver.queue.sync {
            driver.runner(action, for: context) { answer in
                dispatchPrecondition(condition: .onQueue(driver.queue))
                result = answer
                done.fulfill()
            }
        }
        // The app gives a stop 75 seconds, and each of the two looks around it 10.
        wait(for: [done], timeout: 120)
        return result ?? .uncertain
    }

    func testDirectChildStatusIDScopeRestartAndForeign() throws {
        let context = try prepare()
        XCTAssertTrue(call(.status(), context).confirmedDown)
        let first = try XCTUnwrap(lastID)
        lab.newStarter()
        XCTAssertTrue(call(.status(), context).confirmedDown)
        XCTAssertEqual(lastID, first)
        lab.temper(["runner_expected": ["action": "status", "instance": instance]])
        XCTAssertTrue(call(.status(instance: instance), context).confirmedDown)
        let targeted = try XCTUnwrap(lastID)
        XCTAssertNotEqual(targeted, first)
        lab.temper(["runner_expected": ["action": "status"], "runner_facts": facts(true),
                    "runner_response": ["state": "foreign", "children": []] as [String: Any]])
        XCTAssertEqual(call(.status(), context), .foreign)
        XCTAssertEqual(lastID, first)
        _ = IntentFile.cliStop(lab.data, requestID: "off", now: 2)
        XCTAssertEqual(call(.status(), context), .superseded)
        XCTAssertEqual(call(.status(), try current()), .foreign)
        XCTAssertNotEqual(lastID, first)
    }

    func testStartParkedRetryReplayAcrossLostAnswerAndRestart() throws {
        let context = try prepare()
        lab.temper(["runner_expected": ["action": "start"], "runner_after": facts(true),
                    "runner_response": reply("running", child: "parked")])
        let parked = RunnerRow(profile: "work", generation: extra, enabled: true, state: .parked, instance: nil)
        XCTAssertEqual(call(.start, context), .running(instance: instance, children: [parked]))
        let start = try XCTUnwrap(lastID)
        let target = RunnerAction.retry(instance: instance, profile: "work", generation: extra)
        let expected = ["action": "retry", "instance": instance, "profile": "work", "generation": extra]
        lab.temper(["runner_expected": expected, "runner_lost": true, "runner_after": nil])
        XCTAssertEqual(call(target, context), .uncertain)
        let retry = try XCTUnwrap(lastID)
        XCTAssertNotEqual(start, retry)
        lab.newStarter()
        lab.temper(["runner_expected": ["action": "status", "instance": instance], "runner_lost": false])
        XCTAssertEqual(call(.status(instance: instance), context), .running(instance: instance, children: [parked]))
        XCTAssertNotEqual(lastID, retry)
        lab.temper(["runner_expected": expected, "runner_response": reply("running", child: "waiting")])
        let waiting = RunnerRow(profile: "work", generation: extra, enabled: true, state: .waiting, instance: nil)
        XCTAssertEqual(call(target, context), .running(instance: instance, children: [waiting]))
        XCTAssertEqual(lastID, retry)
        lab.temper(["runner_error": "stale"])
        XCTAssertEqual(call(target, context), .refused(.stale))
        XCTAssertNotEqual(lastID, retry)
        XCTAssertNil(lab.launch)
    }

    func testInterruptedStopThenRecoveryDrain() throws {
        let context = try prepare(.stopped)
        lab.temper(["runner_facts": facts(true), "runner_expected": ["action": "stop", "instance": instance],
                    "runner_error": "incomplete"])
        XCTAssertEqual(call(.stop(instance: instance), context), .refused(.incomplete))
        let stop = try XCTUnwrap(lastID)
        lab.temper(["runner_expected": ["action": "status"], "runner_error": nil, "runner_facts": facts(false),
                    "runner_response": reply("unknown", child: "starting")])
        guard case .unknown(let children) = call(.status(), context) else { return XCTFail("missing survivor observation") }
        XCTAssertEqual(children.first?.state, .starting)
        lab.temper(["runner_expected": ["action": "stop", "instance": instance], "runner_error": "incomplete"])
        XCTAssertFalse(call(.stop(instance: instance), context).confirmedDown)
        XCTAssertEqual(lastID, stop)
        lab.temper(["runner_expected": ["action": "drain"], "runner_error": nil, "runner_response": reply("stopped")])
        XCTAssertTrue(call(.drain, context).confirmedDown)
        XCTAssertNotEqual(lastID, stop)
        XCTAssertEqual(lab.intent.value, context.intent)
        XCTAssertNil(lab.launch)
    }

    func testStopNeedsFinalSupervisorEvidenceAndSameLease() throws {
        let context = try prepare(.stopped)
        lab.temper(["runner_facts": facts(true), "runner_expected": ["action": "stop", "instance": instance],
                    "runner_response": reply("stopped")])
        XCTAssertEqual(call(.stop(instance: instance), context), .uncertain)
        let id = try XCTUnwrap(lastID)
        lab.temper(["runner_after": facts(false), "runner_late_lease": true])
        XCTAssertEqual(call(.stop(instance: instance), context), .superseded)
        XCTAssertEqual(lastID, id)
        lab.temper(["runner_late_lease": false])
        XCTAssertTrue(call(.stop(instance: instance), context).confirmedDown)
        XCTAssertEqual(lastID, id)
    }

    func testChangedAdoptionWhileQueuedCannotDeliverAndDriverRemainsResponsive() throws {
        let context = try prepare()
        let driver = lab.driver
        let done = expectation(description: "stale adoption")
        driver.runnerIO.suspend()
        driver.queue.sync {
            driver.runner(.start, for: context) { result in
                XCTAssertEqual(result, .superseded)
                done.fulfill()
            }
            driver.runner(.status(), for: context) { XCTAssertEqual($0, .refused(.busy)) }
            var replacement = context.adoption
            replacement.adoptionID = String(repeating: "5", count: 32)
            XCTAssertTrue(JSONFile.write(replacement, to: lab.config.paths.adoption))
        }
        driver.runnerIO.resume()
        wait(for: [done], timeout: 120)
        XCTAssertNil(lastID)
    }

    func testNoDispatchOnWrongPinOldDiscoveryIsolationFailureOrUnknownLease() throws {
        let context = try prepare()
        let wrong = RunnerContext(adoption: context.adoption, mainGeneration: main, intent: context.intent,
                                  cdhash: String(repeating: "0", count: 40))
        XCTAssertEqual(call(.status(), wrong), .uncertain)
        lab.temper(["runner_facts": ["registry": true, "supervisor": false]])
        XCTAssertEqual(call(.status(), context), .unsupported)
        var stale = facts(false)
        stale["main_generation"] = other
        lab.temper(["runner_facts": stale])
        XCTAssertEqual(call(.status(), context), .uncertain)
        lab.temper(["runner_facts": facts(false)])
        try FileManager.default.createSymbolicLink(at: lab.data.lease, withDestinationURL: lab.data.intent)
        XCTAssertEqual(call(.status(), context), .superseded)
        try FileManager.default.removeItem(at: lab.data.lease)
        lab.config.expectedDataRoot = lab.dataHome.appendingPathComponent("other").path
        lab.newStarter()
        XCTAssertEqual(call(.status(), context), .superseded)
        XCTAssertNil(lastID)
    }

    func testLateReplyCannotConfirmAReplacedGenerationOrNewIntent() throws {
        let context = try prepare()
        var changed = facts(false)
        changed["main_generation"] = other
        lab.temper(["runner_after": changed])
        XCTAssertEqual(call(.status(), context), .uncertain)
        XCTAssertNotNil(lastID)
        lab.temper(["runner_facts": facts(false), "runner_after": facts(true), "runner_late_stop": true,
                    "runner_response": reply("running", child: "waiting"), "runner_expected": ["action": "start"]])
        XCTAssertEqual(call(.start, context), .superseded)
        XCTAssertEqual(lab.intent.value?.desired, .stopped)
        XCTAssertEqual(lab.intent.value?.counter, 2)
    }

    func testHeldLeaseNeedsThisStartersManagedPrimary() throws {
        lab.config.extraEnvironment["BRIGLIA_INSTANCE_ID"] = String(repeating: "7", count: 32)
        lab.config.expectedDataRoot = lab.data.url.path
        lab.config.standardFolders = false
        lab.newStarter()
        lab.temper(["telegram_bot": "@standin", "runner_parent": Int(getpid()), "runner_facts": facts(false),
                    "runner_expected": ["action": "status"], "runner_response": reply("absent"),
                    "updates": ["managed": false]])
        lab.adopt()
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        _ = lab.until("hosted stand-in") { $0.view == "running" && $0.pending == nil }
        let context = try current()
        XCTAssertEqual(call(.status(), context), .uncertain)
        XCTAssertNil(lastID)
        lab.temper(["updates": ["managed": true, "host_report_at": 1] as [String: Any]])
        XCTAssertEqual(call(.status(), context), .uncertain)
        XCTAssertNil(lastID)
        lab.temper(["updates": ["managed": true, "host_report_at": Int(Date().timeIntervalSince1970)] as [String: Any]])
        XCTAssertTrue(call(.status(), context).confirmedDown)
        XCTAssertNotNil(lastID)
    }

    /// People move Briglia's data to another disk and leave a link in its place, or in place of the folder above it.
    func testTheDataFolderMayBeReachedThroughALink() throws {
        let fm = FileManager.default
        for above in [false, true] {
            lab.tearDown()
            lab = try Lab()
            let disk = lab.root.appendingPathComponent("disk")
            let named = above ? lab.dataHome : lab.data.url
            try fm.moveItem(at: named, to: disk)
            try fm.createSymbolicLink(at: named, withDestinationURL: disk)
            let context = try prepare()
            lab.config.expectedDataRoot = nil      // a release build
            lab.newStarter()
            XCTAssertEqual(context.adoption.dataRoot, lab.data.url.path)
            XCTAssertTrue(call(.status(), context).confirmedDown, "link above: \(above)")
            XCTAssertNotNil(lastID, "asked with the path as Briglia reports it")
            // Inside Briglia's folder nothing is a link.
            let moved = lab.root.appendingPathComponent("moved")
            try fm.moveItem(at: lab.data.host, to: moved)
            try fm.createSymbolicLink(at: lab.data.host, withDestinationURL: moved)
            XCTAssertEqual(call(.status(), context), .superseded)
            try fm.removeItem(at: lab.data.host)
            try fm.moveItem(at: moved, to: lab.data.host)
            XCTAssertTrue(call(.status(), context).confirmedDown)
            // The disk isn't connected.
            try fm.moveItem(at: disk, to: moved)
            XCTAssertEqual(call(.status(), context), .superseded)
            try fm.moveItem(at: moved, to: disk)
            XCTAssertTrue(call(.status(), context).confirmedDown)
        }
    }

    func testOnlyTheUsersOwnPrivateFolderIsTakenAtTheEndOfALink() throws {
        let fm = FileManager.default
        let real = lab.root.appendingPathComponent("real"), link = lab.root.appendingPathComponent("link")
        for folder in [real, real.appendingPathComponent("host")] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        func point(to target: URL) throws {
            unlink(link.path)
            try fm.createSymbolicLink(at: link, withDestinationURL: target)
        }
        let own = try XCTUnwrap(RunnerBinding.directory(real.path))
        XCTAssertEqual(RunnerBinding.dataFolder(real.path), own, "an ordinary folder, as before")
        try point(to: real)
        XCTAssertEqual(RunnerBinding.dataFolder(link.path), own)
        XCTAssertNil(RunnerBinding.directory(link.path), "the app's own folder, as strict as before")
        XCTAssertNotNil(RunnerBinding.dataFolder(link.appendingPathComponent("host").path, inside: true))
        try fm.createSymbolicLink(at: real.appendingPathComponent("linked"), withDestinationURL: real.appendingPathComponent("host"))
        XCTAssertNil(RunnerBinding.dataFolder(link.appendingPathComponent("linked").path, inside: true))
        for mode: mode_t in [0o720, 0o702] {
            XCTAssertEqual(chmod(real.path, mode), 0)
            XCTAssertNil(RunnerBinding.dataFolder(link.path), "others can write to it")
            XCTAssertNil(RunnerBinding.dataFolder(real.path))
        }
        XCTAssertEqual(chmod(real.path, 0o700), 0)
        XCTAssertEqual(RunnerBinding.dataFolder(link.path), own)
        try point(to: URL(fileURLWithPath: "/Library"))
        XCTAssertNil(RunnerBinding.dataFolder(link.path), "somebody else's")
        try point(to: lab.root.appendingPathComponent("nowhere"))
        XCTAssertNil(RunnerBinding.dataFolder(link.path))
    }

    func testPrivateOwnershipRotationCorruptAndLinkedStoreDoNotReissue() throws {
        let context = try prepare()
        let paths = lab.config.paths
        func reserve(_ basis: RunnerContext) throws -> RunnerRequest {
            try XCTUnwrap(RunnerStore(paths: paths, context: basis)?.reserve(.status()))
        }
        let initial = try reserve(context)
        let input = try XCTUnwrap(initial.input())
        let owner = try XCTUnwrap(JSONValue.object(input)?["owner"] as? String)
        XCTAssertTrue(try reserve(context).owned(by: owner))
        let files = try FileManager.default.contentsOfDirectory(at: paths.support, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("runner-") })
        var st = stat()
        XCTAssertEqual(lstat(file.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        XCTAssertEqual(st.st_nlink, 1)
        XCTAssertFalse(String(decoding: HostXPCCodec.encode(lab.driver.snapshot()), as: UTF8.self).contains(owner))
        XCTAssertFalse(lab.logged.lines.contains { $0.contains(owner) })
        var adopted = context.adoption
        adopted.adoptionID = String(repeating: "3", count: 32)
        var moved = context.adoption
        moved.dataRoot = lab.dataHome.appendingPathComponent("second").path
        XCTAssertTrue(JSONFile.ensureFolder(URL(fileURLWithPath: moved.dataRoot)))
        for (adoption, generation) in [(adopted, main), (moved, main), (context.adoption, other)] {
            let next = RunnerContext(adoption: adoption, mainGeneration: generation, intent: context.intent, cdhash: context.cdhash)
            XCTAssertFalse(try reserve(next).owned(by: owner))
        }
        let link = paths.support.appendingPathComponent("second-name")
        try FileManager.default.linkItem(at: file, to: link)
        XCTAssertNil(RunnerStore(paths: paths, context: context)?.reserve(.start))
        try FileManager.default.removeItem(at: link)
        try FileManager.default.moveItem(at: file, to: link)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: link)
        XCTAssertNil(RunnerStore(paths: paths, context: context)?.reserve(.status()))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: link, to: file)
        XCTAssertTrue(try reserve(context).owned(by: owner))
        XCTAssertEqual(chmod(file.path, 0o644), 0)
        XCTAssertNil(RunnerStore(paths: paths, context: context)?.reserve(.start))
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        XCTAssertTrue(JSONFile.writeData(Data("{".utf8), to: file))
        XCTAssertNil(RunnerStore(paths: paths, context: context)?.reserve(.start))
        XCTAssertEqual(try Data(contentsOf: file), Data("{".utf8))
    }

    func testCheckedCaptureBoundsBothPipesAndRefusesTruncatedPrefix() {
        let bytes = Data(repeating: 65, count: 256 * 1024)
        func capture(_ arguments: [String], limit: Double, maximum: Int) -> Data? {
            Spawn.captureChecked(executable: Lab.procStandIn.path, arguments: arguments,
                                 environment: [:], input: bytes, limit: limit, maxBytes: maximum) { _ in true }?.output
        }
        XCTAssertEqual(capture(["cat"], limit: 10, maximum: bytes.count), bytes)
        XCTAssertNil(capture(["cat"], limit: 10, maximum: bytes.count - 1))
        XCTAssertNil(capture(["sleep", "30"], limit: 0.25, maximum: bytes.count))
    }
}
