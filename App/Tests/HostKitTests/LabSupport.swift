import XCTest
import Darwin
@testable import HostKit
import StarterCore

/// A private little Mac for one test: a home with the stand-in CLI in it,
/// private storage roots, the starter's own support folder. Nothing outside
/// this folder is read or written, and everything started here is ended in
/// `tearDown`.
final class Lab {
    let root: URL
    let home: URL
    let executable: String
    let dataHome: URL
    let configHome: URL
    var config: DriverConfig
    var driver: Driver
    /// What the starter wrote to its log.
    let logged: LogBox
    private(set) var outside: [Process] = []
    var starterExits = 0

    static var standIn: URL {
        Bundle(for: Lab.self).bundleURL.deletingLastPathComponent().appendingPathComponent("FakeBriglia")
    }
    static var procStandIn: URL {
        standIn.deletingLastPathComponent().appendingPathComponent("ProcStandIn")
    }

    /// Only sign a private copy. Different identifiers give the same program different CDHashes.
    static func copyProcStandIn(to program: URL, identifier: String) throws {
        try FileManager.default.copyItem(at: procStandIn, to: program)
        let sign = UpdateTools.system.run("/usr/bin/codesign", ["--force", "-s", "-", "-i", identifier, program.path], 60)
        XCTAssertEqual(sign.status, 0, sign.errors)
    }

    /// The starter's program, for its keeper mode (a Telegram pairing session's parent).
    static var keeper: URL {
        Bundle(for: Lab.self).bundleURL.deletingLastPathComponent().appendingPathComponent("BrigliaHost")
    }

    init() throws {
        // The kernel's own form of the temporary folder (/private/var, not /var): paths here compare with what
        // the kernel reports for a process and with the no-link rules of lab and tester builds.
        let tmp: String = { guard let c = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }; defer { free(c) }; return String(cString: c) }()
        root = URL(fileURLWithPath: tmp).appendingPathComponent("bm-\(String(UInt32.random(in: 0 ..< .max), radix: 36))")
        home = root.appendingPathComponent("h")
        dataHome = root.appendingPathComponent("d")
        configHome = root.appendingPathComponent("c")
        let bin = home.appendingPathComponent(".local/bin")
        for dir in [bin, dataHome.appendingPathComponent("briglia"), configHome] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // The folder of NSTemporaryDirectory is the user's own; the lab's folders are created owner-only above.
        chmod(root.path, 0o700); chmod(home.path, 0o700); chmod(home.appendingPathComponent(".local").path, 0o700)
        executable = bin.appendingPathComponent("briglia-standin").path
        try FileManager.default.copyItem(at: Lab.standIn, to: URL(fileURLWithPath: executable))
        config = DriverConfig(paths: HostPaths(support: root.appendingPathComponent("s")), home: home, places: [executable],
                              minimumVersion: CLIRelease.minimumVersion,
                              extraEnvironment: ["XDG_DATA_HOME": dataHome.path, "XDG_CONFIG_HOME": configHome.path],
                              starterExecutable: "/usr/bin/false", exitStarter: {})
        config.forcedKillAfter = 1
        config.sweepSettle = 1
        let box = LogBox()
        logged = box
        driver = Driver(config: config, log: { box.add($0) })
    }

    var data: DataRoot { DataRoot(dataHome.appendingPathComponent("briglia").path) }

    static var receiverContract: URL {
        Bundle.module.url(forResource: "c2_receiver_contract", withExtension: "json", subdirectory: "Resources")
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Resources/c2_receiver_contract.json")
    }

    func temper(_ change: [String: Any?]) {
        let file = data.url.appendingPathComponent("fake.json")
        var t = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [String: Any]) ?? [:]
        for (k, v) in change { t[k] = v }
        if change.keys.contains("unified_updates") { t["receiver_contract"] = Lab.receiverContract.path }
        JSONFile.writeData(try! JSONSerialization.data(withJSONObject: t), to: file)
    }

    /// A new starter process over the same stored records.
    func newStarter() {
        driver = Driver(config: config, log: logged.add)
    }

    @discardableResult func tick() -> Snapshot {
        driver.queue.sync { driver.tick() }
        return driver.snapshot()
    }

    @discardableResult func ask(_ request: HostRequest) -> HostReply {
        driver.queue.sync { driver.handle(request) }
    }

    /// Passes every 100 ms until the condition holds.
    @discardableResult
    func until(_ what: String, _ seconds: Double = 15, file: StaticString = #filePath, line: UInt = #line,
               _ condition: (Snapshot) -> Bool) -> Snapshot {
        let deadline = Date().addingTimeInterval(seconds)
        var last = tick()
        while !condition(last), Date() < deadline {
            usleep(100_000)
            last = tick()
        }
        if !condition(last) { XCTFail("never: \(what); view \(last.view) \(last.viewDetail ?? "") pending \(String(describing: last.pending)) error \(last.lastError ?? "-")", file: file, line: line) }
        return last
    }

    func adopt(consent: Bool = true, permissions: String? = "full") {
        let found = ask(.findBriglia)
        XCTAssertEqual(found.candidates?.first?.rejected, nil)
        XCTAssertEqual(ask(.adopt(index: 0, replace: false)).code, "ok")
        if consent { XCTAssertEqual(ask(.setConsent).code, "ok") }
        if let permissions { XCTAssertEqual(ask(.setPermissionsFor(permissions, adoption: AdoptionDigest.of(executable))).code, "ok") }
    }

    /// A Briglia the starter did not launch: the stand-in as a chat in "Terminal".
    @discardableResult
    func startOutside(mode: String = "chat", path: String = "/custom/tools:/usr/bin:/bin") throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = [mode]
        p.environment = ["XDG_DATA_HOME": dataHome.path, "XDG_CONFIG_HOME": configHome.path, "PATH": path, "HOME": home.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        outside.append(p)
        return p
    }

    var launch: LaunchRecord? { JSONFile.read(LaunchRecord.self, at: config.paths.launch).value }
    var pending: Stored<PendingOperation> { JSONFile.read(PendingOperation.self, at: config.paths.pending) }
    var adoption: Adoption? { JSONFile.read(Adoption.self, at: config.paths.adoption).value }
    var intent: Stored<Intent> { IntentFile.read(data) }

    func tearDown() {
        if let p = launch?.process, Proc.state(of: p).isAlive { kill(-p.pid, SIGKILL); kill(p.pid, SIGKILL) }
        for p in outside where p.isRunning { kill(p.processIdentifier, SIGKILL) }
        for name in ["helper.pid", "helper-apple.pid", "extra-task.pid", "extra-member.pid", "extra-supervisor.pid"] {
            if let text = try? String(contentsOf: data.url.appendingPathComponent(name)), let pid = Int32(text), pid > 1 { kill(pid, SIGKILL) }
        }
        try? FileManager.default.removeItem(at: root)
    }
}

enum TestMachine {
    static let marker = "BRIGLIA_TEST_ENVIRONMENT"

    static func markedSleep() throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        p.environment = [marker: "visible"]
        try p.run()
        return p
    }

    /// Ask once through the same reader as the sweep. A failed probe is a test failure in either case.
    static let applesProgramsHideTheirEnvironment: Bool? = {
        guard let p = try? markedSleep() else { return nil }
        defer { p.terminate(); p.waitUntilExit() }
        guard let started = Proc.startedWith(p.processIdentifier) else { return nil }
        if started.environment.isEmpty { return true }
        return started.environment[marker] == "visible" ? false : nil
    }()
}

class LabCase: XCTestCase {
    var lab: Lab!
    override func setUpWithError() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: Lab.standIn.path), "the stand-in CLI is not built")
        lab = try Lab()
    }
    override func tearDown() {
        lab?.tearDown()
        lab = nil
    }

    /// The app drops an answer that it can check only more than two seconds after it came (`superseded`), and ends a look
    /// at its own limits (`uncertain`). When that much time has passed, it says how slow this Mac is, not what the app
    /// makes of the answer. The same question is then asked again, at most four times, with the stand-in as it was before.
    /// A quick reply counts at once, and so does every other one.
    func answer(_ ask: () -> RunnerReply) -> RunnerReply {
        let temper = lab.data.url.appendingPathComponent("fake.json")
        let before = try? Data(contentsOf: temper), leased = ItemIdentity.of(lab.data.lease.path) != .absent
        for _ in 0..<4 {
            let began = DispatchTime.now()
            let reply = ask()
            let took = Double(DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds) / 1e9
            guard reply == .superseded || reply == .uncertain, took >= 2 else { return reply }
            print("slow Mac: \(reply) after \(took) s, asked again")
            if let before { JSONFile.writeData(before, to: temper) }
            if !leased { unlink(lab.data.lease.path) }
        }
        return ask()
    }
}

/// The lines a starter logged (any thread).
final class LogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    func add(_ line: String) { lock.lock(); all.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return all }
}
