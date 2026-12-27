import XCTest
import Darwin
@testable import HostKit
import StarterCore

final class StoresTests: XCTestCase {
    var dir: URL!
    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bm-st-\(UInt32.random(in: 0 ..< .max))")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { chmod(dir.path, 0o700); try? FileManager.default.removeItem(at: dir) }

    func testAbsentUnreadableAndUndecodableAreThreeDifferentThings() {
        let file = dir.appendingPathComponent("pending.json")
        XCTAssertEqual(JSONFile.read(PendingOperation.self, at: file), .absent)
        let op = PendingOperation(id: "X", kind: .stop, phase: .recorded, counterAtRecord: 3, at: 1)
        XCTAssertTrue(JSONFile.write(op, to: file))
        XCTAssertEqual(JSONFile.read(PendingOperation.self, at: file), .value(op))
        var st = stat(); stat(file.path, &st)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "owner-only")
        try! Data("{\"id\":".utf8).write(to: file)
        XCTAssertEqual(JSONFile.read(PendingOperation.self, at: file), .notKnown, "half a file is 'not known', never 'absent'")
        XCTAssertTrue(JSONFile.write(op, to: file))
        chmod(file.path, 0o000)
        XCTAssertEqual(JSONFile.read(PendingOperation.self, at: file), .notKnown)
        chmod(file.path, 0o600)
        XCTAssertTrue(JSONFile.remove(file))
        XCTAssertEqual(JSONFile.read(PendingOperation.self, at: file), .absent)
        XCTAssertTrue(JSONFile.remove(file), "removing what is not there is done")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [], "no temporary file is left behind")
    }

    func testAWriteThatCannotHappenIsReported() {
        chmod(dir.path, 0o500)
        XCTAssertFalse(JSONFile.write(["a": 1], to: dir.appendingPathComponent("x.json")))
    }

    func testTheStartersIntentWriteIsACompareAndWriteUnderTheLock() {
        let root = DataRoot(dir.path)
        XCTAssertEqual(IntentFile.read(root), .absent)
        guard case .write(let first) = IntentFile.write(root, desired: .running, operation: "op1", expectedCounter: 0, now: 5) else { return XCTFail() }
        XCTAssertEqual(first.counter, 1)
        XCTAssertEqual(IntentFile.write(root, desired: .running, operation: "op1", expectedCounter: 0, now: 6), .alreadyDone)
        // The CLI's stop lands in between: a new generation; the starter's prepared write yields.
        guard case .write(let stop) = IntentFile.cliStop(root, requestID: "pill", now: 7) else { return XCTFail() }
        XCTAssertEqual(stop.counter, 2)
        XCTAssertEqual(IntentFile.write(root, desired: .running, operation: "op2", expectedCounter: 1, now: 8), .superseded)
        XCTAssertEqual(IntentFile.read(root).value?.desired, .stopped)
        // Every accepted stop is a new generation, also over `stopped`; only the same id writes nothing.
        guard case .write(let again) = IntentFile.cliStop(root, requestID: "pill2", now: 9) else { return XCTFail() }
        XCTAssertEqual(again.counter, 3)
        XCTAssertEqual(IntentFile.cliStop(root, requestID: "pill2", now: 9), .alreadyDone)
        // An intent file that cannot be decoded is never written over.
        try! Data("garbage".utf8).write(to: root.intent)
        XCTAssertEqual(IntentFile.write(root, desired: .running, operation: "op3", expectedCounter: nil, now: 10), .notKnown)
        XCTAssertEqual(IntentFile.read(root), .notKnown)
    }

    func testManyWritersNeverLoseAGeneration() {
        let root = DataRoot(dir.path)
        DispatchQueue.concurrentPerform(iterations: 40) { i in
            _ = IntentFile.cliStop(root, requestID: "stop-\(i)", now: i)
        }
        XCTAssertEqual(IntentFile.read(root).value?.counter, 40)
    }

    func testAHeldIntentLockIsNotKnownAndNeverWaitedForForever() {
        let root = DataRoot(dir.path)
        guard case .write = IntentFile.write(root, desired: .running, operation: "op1", expectedCounter: 0, now: 5) else { return XCTFail() }
        // Another program holds the lock and does not let go.
        let fd = open(root.intentLock.path, O_RDWR)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        defer { flock(fd, LOCK_UN); close(fd) }
        let started = Date()
        XCTAssertEqual(IntentFile.read(root), .notKnown, "not 'absent', and not the value read without the lock")
        XCTAssertEqual(IntentFile.write(root, desired: .stopped, operation: "op2", expectedCounter: 1, now: 6), .notKnown)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertEqual(JSONFile.read(Intent.self, at: root.intent).value?.requestID, "op1", "nothing was written without the lock")
    }

    func testOnlyOneOfManyComparedWritesWins() {
        // Forty operations all saw generation 0: under the lock exactly one of them writes.
        let root = DataRoot(dir.path)
        let lock = NSLock()
        var wrote = 0, yielded = 0
        DispatchQueue.concurrentPerform(iterations: 40) { i in
            let result = IntentFile.write(root, desired: .running, operation: "op-\(i)", expectedCounter: 0, now: i)
            lock.lock()
            if case .write = result { wrote += 1 } else if result == .superseded { yielded += 1 }
            lock.unlock()
        }
        XCTAssertEqual(wrote, 1)
        XCTAssertEqual(yielded, 39)
        XCTAssertEqual(IntentFile.read(root).value?.counter, 1)
    }

    func testLease() {
        let root = DataRoot(dir.path)
        XCTAssertEqual(Lease.look(root), Lease.Look(held: false, label: nil))
        let fd = open(root.lease.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        _ = "4242 menu-pairing\n".withCString { write(fd, $0, strlen($0)) }
        XCTAssertEqual(Lease.look(root), Lease.Look(held: true, label: "menu-pairing"))
        XCTAssertNil(Lease.take(root), "the sweep never waits for the lease")
        flock(fd, LOCK_UN); close(fd)
        let mine = Lease.take(root)
        XCTAssertNotNil(mine)
        XCTAssertTrue(Lease.look(root).held)
        mine?.unlock()
        XCTAssertFalse(Lease.look(root).held)
    }
}

final class ToolFolderTests: XCTestCase {
    let probe = ToolFolders.Probe(exists: { !$0.contains("gone") }, openToAll: { $0.contains("open") })

    func testCleaning() {
        let long = "/" + String(repeating: "a", count: 1100)
        let (entries, dropped) = ToolFolders.clean("/opt/homebrew/bin::.:relative/bin:/usr/bin:/opt/homebrew/bin:\(long):/tmp/open:/x\u{07}y:/gone/bin", probe: probe)
        XCTAssertEqual(entries.map(\.p), ["/opt/homebrew/bin", "/usr/bin", "/gone/bin"])
        XCTAssertEqual(entries.map(\.e), [true, true, false], "an entry is kept even if the folder does not exist now")
        XCTAssertEqual(dropped, 6, "empty, '.', relative, over-long, open to all, control character; a duplicate is not counted")
        let many = (0..<100).map { "/f\($0)" }.joined(separator: ":")
        XCTAssertEqual(ToolFolders.clean(many, probe: probe).entries.count, 64)
        let fat = (0..<60).map { "/" + String(repeating: "b", count: 500) + "\($0)" }.joined(separator: ":")
        XCTAssertLessThanOrEqual(ToolFolders.clean(fat, probe: probe).entries.map { $0.p.utf8.count + 1 }.reduce(0, +), 8192)
    }

    func testTheNewerSourceGoesFirst() {
        var f = ToolFolders()
        f.recordRan(path: "/node20/bin:/usr/bin", from: "live", at: 100, probe: probe)
        XCTAssertEqual(f.assemble(executable: "/Users/x/.local/bin/briglia", home: "/gone", probe: probe),
                       "/Users/x/.local/bin:/node20/bin:/usr/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/bin:/usr/sbin:/sbin")
        // The user selects another Node and presses "Refresh list". The newer reading takes precedence.
        f.recordShell(.path("/node22/bin:/node20/bin:/usr/bin"), shellPath: "/bin/zsh", at: 200, probe: probe)
        XCTAssertTrue(f.assemble(executable: "/Users/x/.local/bin/briglia", home: "/gone", probe: probe).hasPrefix("/Users/x/.local/bin:/node22/bin:/node20/bin:"))
        // A later move from Terminal decides again.
        f.recordRan(path: "/node20/bin:/usr/bin", from: "live", at: 300, probe: probe)
        XCTAssertTrue(f.assemble(executable: "/Users/x/.local/bin/briglia", home: "/gone", probe: probe).hasPrefix("/Users/x/.local/bin:/node20/bin:/usr/bin:/node22/bin:"))
        // An older reading never replaces a newer one.
        f.recordRan(path: "/ancient", from: "record", at: 50, probe: probe)
        XCTAssertEqual(f.ran.entries.map(\.p), ["/node20/bin", "/usr/bin"])
    }

    func testAFailedReadingChangesNothingButItsOwnResult() {
        var f = ToolFolders()
        f.recordShell(.path("/a:/b"), shellPath: "/bin/zsh", at: 100, probe: probe)
        let before = f
        for why in [ShellReading.Why.timeout, .overflow, .noMarkers, .failed, .unsupportedShell] {
            f.recordShell(.failed(why), shellPath: "/bin/zsh", at: 200, probe: probe)
            XCTAssertEqual(f.shell.entries, before.shell.entries)
            XCTAssertEqual(f.shell.at, 100)
            XCTAssertEqual(f.shell.lastResult, why.rawValue)
            XCTAssertEqual(f.shell.lastTry, 200)
        }
    }

    func testNoDroppedTextIsStored() throws {
        var f = ToolFolders()
        f.recordRan(path: "/ok:secret-relative-entry:/tmp/open-to-all", from: "live", at: 1, probe: probe)
        let stored = String(decoding: try JSONEncoder().encode(f), as: UTF8.self)
        XCTAssertFalse(stored.contains("secret-relative-entry"))
        XCTAssertFalse(stored.contains("open-to-all"))
        XCTAssertEqual(f.dropped, 2)
        XCTAssertTrue(f.changed(probe: ToolFolders.Probe(exists: { _ in false }, openToAll: { _ in false })))
    }
}

final class ShellReadingTests: XCTestCase {
    var dir: URL!
    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bm-sh-\(UInt32.random(in: 0 ..< .max))")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// A fake login shell: a script named `zsh` that does `body` and may then run the real command it was given.
    func shell(_ body: String, name: String = "zsh") -> String {
        let folder = dir.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent(name).path
        try! "#!/bin/sh\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o700)
        return path
    }
    let run = "PATH=\"/from/profile:$PATH\"; export PATH; shift 3; /bin/sh -c \"$1\""   // the arguments are -l -i -c <command>
    func read(_ shell: String, limit: Double = 5) -> ShellReading.Result {
        ShellReading.read(shell: shell, home: dir.path, baseEnvironment: ["HOME": dir.path, "SECRET_TOKEN": "x"], limit: limit)
    }

    func testAnOrdinaryProfileWithNoiseAroundTheMarkers() {
        let result = read(shell("echo 'Welcome back! \u{1B}[32mlast login…'\n" + run + "\necho 'bye'"))
        XCTAssertEqual(result, .path("/from/profile:/usr/bin:/bin:/usr/sbin:/sbin"))
    }

    func testTheShellGetsTheSmallEnvironmentAndNoTerminal() {
        let out = dir.appendingPathComponent("seen.txt").path
        _ = read(shell("env > '\(out)'; if [ -t 0 ]; then echo TTY >> '\(out)'; fi; pwd >> '\(out)'\n" + run))
        let seen = try! String(contentsOfFile: out)
        XCTAssertFalse(seen.contains("SECRET_TOKEN"))
        XCTAssertFalse(seen.contains("BRIGLIA_HOST"))
        XCTAssertTrue(seen.contains("TERM=dumb"))
        XCTAssertFalse(seen.contains("TTY"))
        XCTAssertTrue(seen.contains((dir.path as NSString).resolvingSymlinksInPath) || seen.contains(dir.path), "it runs in the home folder")
    }

    func testFailuresEachHaveTheirName() {
        XCTAssertEqual(read(shell("echo 'no markers here'")), .failed(.noMarkers))
        XCTAssertEqual(read("/bin/fish"), .failed(.unsupportedShell))
        XCTAssertEqual(read(shell("true", name: "tcsh")), .failed(.unsupportedShell))
        XCTAssertEqual(read("/nonexistent/zsh"), .failed(.failed))
        // A megabyte of chatter before the markers: read up to the limit, then given up.
        XCTAssertEqual(read(shell("/usr/bin/head -c 1048576 /dev/zero | /usr/bin/tr '\\0' 'x'\n" + run)), .failed(.overflow))
    }

    func testAShellThatNeverExitsIsEndedAtTheLimitWithItsHelpers() {
        let pidFile = dir.appendingPathComponent("helper.pid").path
        let started = Date()
        let result = read(shell("/bin/sleep 300 &\necho $! > '\(pidFile)'\n/bin/sleep 300"), limit: 1)
        XCTAssertEqual(result, .failed(.timeout))
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        usleep(200_000)
        let helper = Int32(try! String(contentsOfFile: pidFile).trimmingCharacters(in: .whitespacesAndNewlines))!
        XCTAssertEqual(kill(helper, 0), -1, "a helper in the shell's own session is ended with it")
    }

    func testAHelperLeftBehindDoesNotHoldTheReadingOpen() {
        // The markers arrive, a background job of the profile still holds the pipe: the reading is done at once.
        let started = Date()
        let result = read(shell("(/bin/sleep 30) &\n" + run), limit: 8)
        XCTAssertEqual(result, .path("/from/profile:/usr/bin:/bin:/usr/sbin:/sbin"))
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
    }
}

final class FinderTests: XCTestCase {
    var home: URL!
    override func setUp() {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bm-f-\(UInt32.random(in: 0 ..< .max))")
        try! FileManager.default.createDirectory(at: base.appendingPathComponent("h/.local/bin"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        home = URL(fileURLWithPath: (base.path as NSString).resolvingSymlinksInPath).appendingPathComponent("h")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: home.deletingLastPathComponent()) }

    func script(_ rel: String, _ body: String = "echo 'briglia 0.2.80'") -> String {
        let path = home.appendingPathComponent(rel).path
        try! "#!/bin/sh\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
        return path
    }

    func testPathRules() {
        let good = script(".local/bin/briglia")
        XCTAssertNil(Finder.pathProblem(good, home: home))
        XCTAssertEqual(Finder.pathProblem(home.appendingPathComponent(".local/bin/nothing").path, home: home), "missing")
        // A link that stays inside the home folder is followed; one that leaves it is refused.
        let inside = home.appendingPathComponent("linked").path
        symlink(good, inside)
        XCTAssertNil(Finder.pathProblem(inside, home: home))
        let outside = home.appendingPathComponent("escaped").path
        symlink("/bin/sh", outside)
        XCTAssertEqual(Finder.pathProblem(outside, home: home), "outside_home")
        XCTAssertEqual(Finder.pathProblem("/bin/sh", home: home), "outside_home")
        // A folder on the way that others can write to.
        chmod(home.appendingPathComponent(".local").path, 0o775)
        XCTAssertEqual(Finder.pathProblem(good, home: home), "writable_by_others")
        chmod(home.appendingPathComponent(".local").path, 0o700)
        chmod(good, 0o766)
        XCTAssertEqual(Finder.pathProblem(good, home: home), "writable_by_others")
        chmod(good, 0o644)
        XCTAssertEqual(Finder.pathProblem(good, home: home), "not_executable")
        chmod(good, 0o755)
        XCTAssertEqual(Finder.pathProblem(good, home: home, uid: getuid() + 1), "not_owned")
    }

    func testVersions() {
        XCTAssertTrue(Finder.isAtLeast("0.2.76", "0.2.76"))
        XCTAssertTrue(Finder.isAtLeast("0.2.76-standin", "0.2.76"))
        XCTAssertTrue(Finder.isAtLeast("0.3.0", "0.2.76"))
        XCTAssertTrue(Finder.isAtLeast("0.2.100", "0.2.76"))
        XCTAssertFalse(Finder.isAtLeast("0.2.75", "0.2.76"))
        XCTAssertFalse(Finder.isAtLeast("0.2", "0.2.76"))
    }

    func testFindReportsWhatItAcceptsAndWhy() {
        let good = script(".local/bin/briglia")
        let old = script(".local/bin/briglia-old", "echo 'briglia 0.2.79'")
        let mute = script(".local/bin/briglia-mute", "exit 3")
        let found = Finder.find(places: [good, old, mute, home.appendingPathComponent("absent").path, "/bin/sh"], home: home,
                                minimumVersion: CLIRelease.minimumVersion, environment: ["PATH": "/usr/bin:/bin"])
        XCTAssertEqual(found.map(\.path), [good, old, mute, "/bin/sh"], "a place with nothing in it is not a candidate")
        XCTAssertEqual(found[0], Finder.Candidate(path: good, version: "0.2.80", rejected: nil, tooOld: false))
        XCTAssertEqual(found[1].tooOld, true)
        XCTAssertEqual(found[2].rejected, "no_version")
        XCTAssertEqual(found[3].rejected, "outside_home", "an executable outside the rules is never run, not even for its version")
    }
}

/// The access probe's whole path, from staged places and a staged child: the test copy's code,
/// without a look at any protected place of this Mac.
final class ProbeTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        let made = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bm-probe-\(String(UInt32.random(in: 0 ..< .max), radix: 36))")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        base = URL(fileURLWithPath: (made.path as NSString).resolvingSymlinksInPath)
    }

    override func tearDown() {
        unsetenv("BRIGLIA_MAC_LAB_ROOT")
        try? FileManager.default.removeItem(at: base)
    }

    /// A stand-in for the starter in probe mode: it answers only when asked `__probe`.
    private func child(_ body: String) throws -> String {
        let path = base.appendingPathComponent("starter-\(String(UInt32.random(in: 0 ..< .max), radix: 36))").path
        try ("#!/bin/sh\n[ \"$1\" = __probe ] || exit 9\n" + body + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o700)
        return path
    }

    func testTheChildLooksOnlyUnderTheHomeItIsGiven() throws {
        let home = base.appendingPathComponent("home")
        let set = AccessProbe.paths(home: home.path)
        XCTAssertTrue(set.database.hasPrefix(home.path + "/") && set.folders.allSatisfy { $0.path.hasPrefix(home.path + "/") })
        // No database or protected folders to check.
        var seen = AccessProbe.observe(home: home.path)
        XCTAssertEqual(seen, ["database": ENOENT, "Mail": ENOENT, "Safari": ENOENT, "Messages": ENOENT])
        XCTAssertEqual(AccessProbe.classify(seen).state, .couldNotCheck)
        try FileManager.default.createDirectory(atPath: set.folders[0].path, withIntermediateDirectories: true)
        seen = AccessProbe.observe(home: home.path)
        XCTAssertEqual(seen, ["database": ENOENT, "Mail": 0, "Safari": ENOENT, "Messages": ENOENT])
        XCTAssertEqual(AccessProbe.classify(seen), AccessProbe.Report(state: .full, unavailable: []))
        // A readable database is full access, whatever else is there.
        try FileManager.default.createDirectory(atPath: (set.database as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: set.database, contents: Data())
        seen = AccessProbe.observe(home: home.path)
        XCTAssertEqual(seen, ["database": 0, "Mail": 0, "Safari": ENOENT, "Messages": ENOENT])
        XCTAssertEqual(AccessProbe.classify(seen), AccessProbe.Report(state: .full, unavailable: []))
        // An ordinary permission refusal is not the privacy system's: the probe does not call it "not detected".
        chmod(set.database, 0)
        seen = AccessProbe.observe(home: home.path)
        XCTAssertEqual(seen["database"], EACCES)
        XCTAssertEqual(AccessProbe.classify(seen).state, .couldNotCheck)
    }

    func testALinkAboveTheHomeDoesNotBlockProtectedFolderReads() throws {
        let parent = base.appendingPathComponent("users")
        let alias = base.appendingPathComponent("linked-users")
        try FileManager.default.createDirectory(at: parent.appendingPathComponent("home/Library/Mail"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: parent)
        let seen = AccessProbe.observe(home: alias.appendingPathComponent("home").path)
        XCTAssertEqual(seen, ["database": ENOENT, "Mail": 0, "Safari": ENOENT, "Messages": ENOENT])
        XCTAssertEqual(AccessProbe.classify(seen).state, .full)
    }

    func testALinkToAReadableFolderCannotProveFullAccess() throws {
        let home = base.appendingPathComponent("home")
        let library = home.appendingPathComponent("Library")
        let other = base.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: library.appendingPathComponent("Mail"), withDestinationURL: other)
        try FileManager.default.createDirectory(at: library.appendingPathComponent("Safari"), withIntermediateDirectories: false)
        let seen = AccessProbe.observe(home: home.path)
        XCTAssertEqual(seen["database"], ENOENT)
        XCTAssertNotEqual(try XCTUnwrap(seen["Mail"]), 0)
        XCTAssertEqual(seen["Safari"], 0)
        XCTAssertEqual(seen["Messages"], ENOENT)
        XCTAssertEqual(AccessProbe.classify(seen).state, .couldNotCheck)
    }

    func testALinkAtLibraryCannotProveFullAccess() throws {
        let home = base.appendingPathComponent("home")
        let other = base.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other.appendingPathComponent("Mail"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("Library"), withDestinationURL: other)
        let seen = AccessProbe.observe(home: home.path)
        XCTAssertEqual(seen["database"], ENOENT)
        XCTAssertNotEqual(try XCTUnwrap(seen["Mail"]), 0)
        XCTAssertEqual(AccessProbe.classify(seen).state, .couldNotCheck)
    }

    func testTheStartersSideTakesTheChildsAnswerAndNothingElse() throws {
        func run(_ body: String) throws -> AccessProbe.Report {
            AccessProbe.run(executable: try child(body), home: base.path, environment: ["PATH": "/usr/bin:/bin"])
        }
        XCTAssertEqual(try run(#"echo '{"database":0}'"#), AccessProbe.Report(state: .full, unavailable: []))
        XCTAssertEqual(try run(#"echo '{"database":1,"Mail":1,"Safari":2}'"#), AccessProbe.Report(state: .notDetected, unavailable: ["Mail"]))
        XCTAssertEqual(try run(#"echo '{"database":1,"Mail":0,"Safari":1}'"#), AccessProbe.Report(state: .partial, unavailable: ["Safari"]))
        // A child that fails, says something else, or says it and then fails: "could not check", never a state.
        XCTAssertEqual(try run("exit 3").state, .couldNotCheck)
        XCTAssertEqual(try run("echo full").state, .couldNotCheck)
        XCTAssertEqual(try run(#"echo '{"database":0}'; exit 1"#).state, .couldNotCheck)
        XCTAssertEqual(AccessProbe.run(executable: base.appendingPathComponent("nothing-here").path, home: base.path, environment: [:]).state, .couldNotCheck)
        // The child is asked `__probe` and nothing else: this one answers "full" to any other word.
        let other = base.appendingPathComponent("starter-other").path
        try "#!/bin/sh\n[ \"$1\" = __probe ] && exit 9\necho '{\"database\":0}'\n".write(toFile: other, atomically: true, encoding: .utf8)
        chmod(other, 0o700)
        XCTAssertEqual(AccessProbe.run(executable: other, home: base.path, environment: [:]).state, .couldNotCheck)
    }

    func testAChildThatNeverAnswersIsGivenUp() throws {
        let started = Date()
        let report = AccessProbe.run(executable: try child("exec /bin/sleep 60"), home: base.path, environment: [:])
        XCTAssertEqual(report.state, .couldNotCheck)
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
    }

    func testTheStarterAnswersTheWindowFromItsOwnProbeChild() throws {
        let lab = try Lab()
        defer { lab.tearDown() }
        lab.config.starterExecutable = try child(#"echo '{"database":1,"Mail":0,"Messages":1}'"#)
        lab.newStarter()
        XCTAssertEqual(lab.ask(.probeAccess).probe, AccessProbe.Report(state: .partial, unavailable: ["Messages"]))
        lab.config.starterExecutable = try child("exit 1")
        lab.newStarter()
        XCTAssertEqual(lab.ask(.probeAccess).probe?.state, .couldNotCheck)
    }

    #if !LAB
    /// The lab's staged answer does not exist outside a lab build: a file where a lab build would
    /// read it, and the lab's own environment variable, change nothing.
    func testNoFileCanTellTheRealAppWhatAccessItHas() throws {
        let lab = try Lab()
        defer { lab.tearDown() }
        let full = Data(#"{"database": 0}"#.utf8)
        let usual = lab.home.appendingPathComponent(".cache/briglia-mac-app/lab/root")
        let named = base.appendingPathComponent("named-root")
        for root in [usual, named] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try full.write(to: root.appendingPathComponent("probe.json"))
        }
        setenv("BRIGLIA_MAC_LAB_ROOT", named.path, 1)
        XCTAssertNil(AccessProbe.staged(home: lab.home))
        lab.config.starterExecutable = try child(#"echo '{"database":1,"Mail":1}'"#)
        lab.newStarter()
        XCTAssertEqual(lab.ask(.probeAccess).probe, AccessProbe.Report(state: .notDetected, unavailable: ["Mail"]),
                       "the answer is the probe child's, not the staged file's")
    }
    #endif
}

final class SmallTableTests: XCTestCase {
    func testDocumentsAnswers() throws {
        XCTAssertEqual(DocumentsAccess.from(errno: 0), .allowed)
        XCTAssertEqual(DocumentsAccess.from(errno: ENOENT), .allowed, "no Documents folder: nothing to wait for")
        XCTAssertEqual(DocumentsAccess.from(errno: EPERM), .refused, "the privacy system's refusal")
        XCTAssertEqual(DocumentsAccess.from(errno: EACCES), .refused, "the folder's own permissions")
        XCTAssertTrue(DocumentsAccess.allowed.answered && DocumentsAccess.refused.answered)
        XCTAssertFalse(DocumentsAccess.asking.answered || DocumentsAccess.unknown.answered)
        #if !LAB
        // The real look, at scratch homes only (a temporary folder is not a protected one: nothing is asked here).
        let fm = FileManager.default
        let tmp: String = { guard let c = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }; defer { free(c) }; return String(cString: c) }()
        let home = URL(fileURLWithPath: tmp).appendingPathComponent("docs-\(UUID().uuidString)")
        addTeardownBlock { chmod(home.appendingPathComponent("Documents").path, 0o700); try? fm.removeItem(at: home) }
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        XCTAssertEqual(DocumentsAccess.ask(home: home.path), .allowed, "no Documents folder")
        try fm.createDirectory(at: home.appendingPathComponent("Documents"), withIntermediateDirectories: true)
        XCTAssertEqual(DocumentsAccess.ask(home: home.path), .allowed)
        chmod(home.appendingPathComponent("Documents").path, 0)
        XCTAssertEqual(DocumentsAccess.ask(home: home.path), .refused)
        #endif
    }

    func testAccessStates() {
        func c(_ database: Int32?, _ folders: [String: Int32] = [:]) -> AccessProbe.Report {
            var o = folders
            if let database { o["database"] = database }
            return AccessProbe.classify(o)
        }
        XCTAssertEqual(c(0, ["Mail": EPERM]).state, .full, "the database readable wins over everything else")
        XCTAssertEqual(c(EPERM, ["Mail": EPERM, "Safari": EPERM, "Messages": ENOENT]), AccessProbe.Report(state: .notDetected, unavailable: ["Mail", "Safari"]))
        XCTAssertEqual(c(EPERM, ["Mail": 0, "Safari": EPERM]), AccessProbe.Report(state: .partial, unavailable: ["Safari"]))
        XCTAssertEqual(c(EPERM, ["Mail": 0, "Safari": 0, "Messages": 0]).state, .partial)
        XCTAssertEqual(c(EPERM, [:]).state, .notDetected)
        XCTAssertEqual(c(EACCES).state, .couldNotCheck)
        XCTAssertEqual(c(EACCES, ["Mail": 0, "Safari": 0, "Messages": 0]).state, .couldNotCheck)
        XCTAssertEqual(c(EPERM, ["Mail": EIO]).state, .couldNotCheck)
        XCTAssertEqual(c(nil).state, .couldNotCheck)
    }

    func testAccessWithoutAUserDatabase() {
        func check(_ mail: Int32, _ safari: Int32, _ messages: Int32) -> AccessProbe.Report {
            AccessProbe.classify(["database": ENOENT, "Mail": mail, "Safari": safari, "Messages": messages])
        }
        XCTAssertEqual(check(0, 0, 0), AccessProbe.Report(state: .full, unavailable: []))
        XCTAssertEqual(check(ENOENT, 0, ENOENT), AccessProbe.Report(state: .full, unavailable: []))
        XCTAssertEqual(check(EPERM, EPERM, EPERM), AccessProbe.Report(state: .notDetected, unavailable: ["Mail", "Messages", "Safari"]))
        XCTAssertEqual(check(EPERM, ENOENT, ENOENT), AccessProbe.Report(state: .notDetected, unavailable: ["Mail"]))
        XCTAssertEqual(check(0, EPERM, ENOENT), AccessProbe.Report(state: .partial, unavailable: ["Safari"]))
        XCTAssertEqual(check(ENOENT, ENOENT, ENOENT).state, .couldNotCheck)
        XCTAssertEqual(check(0, EACCES, ENOENT).state, .couldNotCheck)
        XCTAssertEqual(check(EPERM, 0, EIO), AccessProbe.Report(state: .couldNotCheck, unavailable: ["Mail"]))
        XCTAssertEqual(AccessProbe.classify(["database": ENOENT]).state, .couldNotCheck)
        XCTAssertEqual(AccessProbe.classify(["database": ENOENT, "Mail": 0]).state, .couldNotCheck)
        XCTAssertEqual(AccessProbe.classify(["database": ENOENT, "Mail": ENOENT, "Safari": ENOENT,
                                             "Messages": ENOENT, "documents": 0]).state, .couldNotCheck)
    }

    func testRequestsAreBounded() {
        let long = String(repeating: "x", count: 500)
        XCTAssertNil(HostXPCCodec.decodeRequest(HostXPCCodec.encode(HostRequest.cancel(id: long))))
        XCTAssertNil(HostXPCCodec.decodeRequest(HostXPCCodec.encode(HostRequest.adopt(index: 400, replace: false))))
        XCTAssertNil(HostXPCCodec.decodeRequest(HostXPCCodec.encode(HostRequest.setPermissionsFor("/etc/passwd", adoption: AdoptionDigest.of("/x")))))
        XCTAssertNil(HostXPCCodec.decodeRequest(Data(repeating: 0x20, count: 10_000)))
        XCTAssertNil(HostXPCCodec.decodeRequest(Data(#"{"launch":{"path":"/bin/sh"}}"#.utf8)), "there is no call that carries a path")
        for r in [HostRequest.snapshot, .start, .stop(instance: nil, confirmed: true), .beginMove(instance: "abc", whenIdle: true), .probeAccess] {
            XCTAssertEqual(HostXPCCodec.decodeRequest(HostXPCCodec.encode(r)), r)
        }
    }

    func testNotKnownNeverBecomesFalseOrZero() {
        let json = #"{"ok":true,"host_api":1,"version":"0.2.76","data_root":"/d","provider_configured":"not_known","name_configured":true,"telegram_configured":false,"phones_paired":"not_known","phone_switch_saved":"not_known","keep_awake":true,"telegram_pair_operation":"not_known","assistants":{"registry":false,"supervisor":"not_known"},"display":{"assistant_name":"not_known","provider":"OpenRouter","model":"X","telegram_bot":null,"phones":["A"]}}"#
        let d = Discovered.decode(Data(json.utf8))!
        XCTAssertNil(d.providerConfigured); XCTAssertEqual(d.nameConfigured, true); XCTAssertEqual(d.telegram, false)
        XCTAssertNil(d.phonesPaired); XCTAssertNil(d.phoneSwitchSaved); XCTAssertNil(d.supervisor); XCTAssertNil(d.telegramPairOperation)
        XCTAssertNil(d.display.assistantName); XCTAssertEqual(d.display.provider, "OpenRouter"); XCTAssertTrue(d.display.telegramKnown)
        // An unreadable receipt is not "no receipt" (Telegram review round 1).
        XCTAssertFalse(d.telegramPairOperationKnown)
        XCTAssertEqual(d.facts, Facts(telegram: false, phonesPaired: nil, phoneSwitchSaved: nil, telegramPairOperation: nil,
                                      telegramPairOperationKnown: false))
        XCTAssertEqual(Checks.mayStartOrdinary(Adoption(executable: "/x", dataRoot: "/d", hostedConsent: true, permissionsPassed: "full"),
                                               running: nil, facts: d.facts), .notKnown)
        XCTAssertNil(Discovered.decode(Data(#"{"ok":false}"#.utf8)))
        XCTAssertNil(Discovered.decode(Data("garbage".utf8)))
    }

    func testQuitRepliesDecodeToOneDecision() {
        func d(_ decision: String, _ reason: Any = NSNull()) -> QuitDecision? { QuitWire.decision(["decision": decision, "reason": reason]) }
        XCTAssertEqual(d("accepted"), .accepted); XCTAssertEqual(d("stale"), .stale); XCTAssertEqual(d("superseded"), .superseded)
        XCTAssertEqual(d("cancelled"), .cancelled)
        XCTAssertEqual(d("refused", "busy:task"), .busy); XCTAssertEqual(d("refused", "busy:archiving"), .busy)
        XCTAssertEqual(d("refused", "closing"), .closing); XCTAssertEqual(d("refused", "intent_write_failed"), .intentWriteFailed)
        XCTAssertEqual(d("refused", "cancelled"), .cancelled)
        XCTAssertNil(d("refused", "something new"), "an answer that is not understood decides nothing")
        XCTAssertNil(d("maybe"))
    }

    func testAProcessIsItselfOnlyWithItsStartTimeAndBoot() {
        let me = Proc.identity(of: getpid())!
        XCTAssertEqual(Proc.state(of: me), .alive(stopped: false))
        XCTAssertEqual(Proc.state(of: ProcessIdentity(pid: me.pid, startTime: me.startTime - 5, boot: me.boot)), .gone, "a reused PID is not the recorded process")
        XCTAssertEqual(Proc.state(of: ProcessIdentity(pid: me.pid, startTime: me.startTime, boot: "another boot")), .gone)
        XCTAssertEqual(Proc.environment(of: getpid())?["HOME"], ProcessInfo.processInfo.environment["HOME"])
        XCTAssertNil(Proc.environment(of: 1), "launchd's environment cannot be read: 'not examined', never 'does not carry it'")
        // Signal 0 only asks; it is used here so that a broken check cannot end the test's own process.
        XCTAssertFalse(Proc.signal(ProcessIdentity(pid: me.pid, startTime: 1, boot: me.boot), 0), "no signal to a PID that is not the recorded process")
        XCTAssertTrue(Proc.signal(me, 0))
        XCTAssertFalse(Proc.signal(ProcessIdentity(pid: 1, startTime: 0, boot: me.boot), 0, group: true), "never PID 1, in either form")
    }

    func testTheMachineCheckMatchesWhatTheKernelShows() throws {
        let hidden = try XCTUnwrap(TestMachine.applesProgramsHideTheirEnvironment)
        let p = try TestMachine.markedSleep()
        defer { p.terminate(); p.waitUntilExit() }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, p.processIdentifier]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return XCTFail("no size") }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0 else { return XCTFail("no arguments") }
        // The marker is only in the environment. Look for its whole entry without using Proc's parser.
        let fields = bytes.prefix(size).dropFirst(MemoryLayout<Int32>.size).split(separator: 0)
        XCTAssertTrue(fields.contains { $0.elementsEqual("30".utf8) }, "the kernel returned the sleep argument")
        let visible = fields.contains { $0.elementsEqual("\(TestMachine.marker)=visible".utf8) }
        XCTAssertEqual(hidden, !visible)
    }

    /// What the sweep counts by (never what it signals by), asked of this Mac's own kernel: a process keeps the unique id of the
    /// parent that STARTED it after that parent is gone, also when it is one of Apple's own programs.
    func testAnOrphanStillNamesTheParentThatStartedIt() throws {
        let hidden = try XCTUnwrap(TestMachine.applesProgramsHideTheirEnvironment)
        let me = try XCTUnwrap(Proc.unique(of: getpid()))
        XCTAssertNotEqual(me.id, 0)
        XCTAssertNotNil(Proc.unique(of: 1), "launchd's can be read too")
        // An intermediate (Apple's /bin/sh) starts a sleep in the background, says its PID, stays a second and ends.
        let middle = Process()
        middle.executableURL = URL(fileURLWithPath: "/bin/sh")
        middle.arguments = ["-c", "/bin/sleep 30 & echo $!; /bin/sleep 1"]
        middle.environment = [TestMachine.marker: "orphan"]
        let out = Pipe()
        middle.standardOutput = out
        try middle.run()
        var line = Data()
        while let byte = try out.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data("\n".utf8) { line.append(byte) }
        let orphan = try XCTUnwrap(Int32(String(decoding: line, as: UTF8.self)))
        defer { kill(orphan, SIGKILL) }
        let middleUnique = try XCTUnwrap(Proc.unique(of: middle.processIdentifier))
        XCTAssertEqual(middleUnique.parent, me.id, "a child names its parent")
        XCTAssertEqual(Proc.unique(of: orphan)?.parent, middleUnique.id)
        // The shell can print the PID before its child has become sleep.
        middle.waitUntilExit()
        usleep(300_000)
        guard case .found(let info) = Proc.info(orphan) else { return XCTFail("the orphan is gone") }
        XCTAssertEqual(info.ppid, 1, "launchd has taken it over")
        XCTAssertEqual(Proc.unique(of: orphan)?.parent, middleUnique.id, "and it still names the parent that started it")
        XCTAssertNil(Proc.unique(of: middle.processIdentifier), "whose id nothing carries any more")
        if hidden {
            XCTAssertEqual(Proc.startedWith(orphan)?.environment, [:])
            XCTAssertNil(Proc.environment(of: orphan), "hidden is 'not known', never 'read and empty'")
        } else {
            XCTAssertEqual(Proc.startedWith(orphan)?.environment[TestMachine.marker], "orphan")
            XCTAssertEqual(Proc.environment(of: orphan)?[TestMachine.marker], "orphan")
        }
    }

    /// What the sweep signals by (design §20.5), asked of this Mac's own kernel on a scratch child of this test and
    /// nothing else: a signal sent to one image of a process does not reach the program the process became.
    func testASignalToOneImageDoesNotReachTheProgramItBecame() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "/bin/sleep 1; exec /bin/sleep 30"]
        try child.run()
        let pid = child.processIdentifier
        defer { if child.isRunning { kill(pid, SIGKILL); child.waitUntilExit() } }
        usleep(400_000)                                                   // macOS's /bin/sh has become the shell it stands for by now
        let before = try XCTUnwrap(Proc.image(of: pid), "the image of a process of this user can be read, with no entitlement")
        XCTAssertEqual(before.pid, pid)
        XCTAssertEqual(Proc.image(of: pid), before, "the same image as long as it runs the same program")
        XCTAssertNotEqual(Proc.executable(of: pid), "/bin/sleep", "still the shell")
        // It replaces itself by another program: the same PID, another image.
        var after = before
        let deadline = Date().addingTimeInterval(30)
        while after == before, Date() < deadline { usleep(100_000); after = Proc.image(of: pid) ?? before }
        XCTAssertEqual(after.pid, pid)
        XCTAssertNotEqual(after.version, before.version, "an exec is another image")
        XCTAssertEqual(Proc.executable(of: pid), "/bin/sleep")
        // The signal to the image that was read is refused; the program it became lives on.
        XCTAssertFalse(Proc.signal(before, SIGTERM))
        usleep(300_000)
        XCTAssertTrue(child.isRunning, "it was not reached")
        // A made-up image is never signalled, nor PID 1.
        XCTAssertFalse(Proc.signal(Proc.Image(pid: pid, version: after.version), SIGTERM))
        XCTAssertNil(Proc.image(of: 1))
        usleep(200_000)
        XCTAssertTrue(child.isRunning)
        // The signal to the image it is now is delivered.
        XCTAssertTrue(Proc.signal(after, SIGTERM))
        child.waitUntilExit()
        XCTAssertEqual(child.terminationReason, .uncaughtSignal)
        XCTAssertEqual(child.terminationStatus, SIGTERM)
        XCTAssertFalse(Proc.signal(after, SIGTERM), "nothing is delivered to a process that is gone")
    }

    /// Why the sweep's one signal is SIGKILL (design §20.5, review round 6), asked of this Mac's own kernel on a
    /// scratch child of this test and nothing else: a process can have SIGTERM blocked; the kernel accepts the
    /// signal and it waits (also across an `exec`). The sweep's signal ends that same child at once.
    func testAChildThatBlocksSIGTERMIsEndedByTheSweepsSignal() throws {
        var attr: posix_spawnattr_t?
        XCTAssertEqual(posix_spawnattr_init(&attr), 0)
        defer { posix_spawnattr_destroy(&attr) }
        var mask: sigset_t = 1 << UInt32(SIGTERM - 1)                     // SIGTERM blocked from its first instruction
        XCTAssertEqual(posix_spawnattr_setsigmask(&attr, &mask), 0)
        XCTAssertEqual(posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGMASK)), 0)
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("30"), nil]
        defer { argv.forEach { free($0) } }
        var env: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        XCTAssertEqual(posix_spawn(&pid, "/bin/sleep", nil, &attr, &argv, &env), 0)
        guard pid > 1 else { return XCTFail("no scratch child") }
        var status: Int32 = 0
        var reaped = false
        defer { if !reaped { kill(pid, SIGKILL); waitpid(pid, &status, 0) } }   // this test's own child, not yet reaped: the PID is still its
        usleep(300_000)
        let image = try XCTUnwrap(Proc.image(of: pid))
        // A polite signal is accepted by the kernel, and waits.
        XCTAssertTrue(Proc.signal(image, SIGTERM), "the kernel takes it")
        usleep(500_000)
        XCTAssertEqual(waitpid(pid, &status, WNOHANG), 0, "and the child lives on with the signal pending")
        XCTAssertEqual(Proc.image(of: pid), image)
        // The sweep's own signal, through the real table's own call.
        XCTAssertTrue(Sweep.Table.real.signal(image, Sweep.endSignal))
        for _ in 0..<600 where !reaped {
            if waitpid(pid, &status, WNOHANG) == pid { reaped = true } else { usleep(50_000) }
        }
        XCTAssertTrue(reaped, "a blocked signal mask does not hold the sweep's signal")
        if reaped { XCTAssertEqual(status & 0x7f, SIGKILL) }
    }

    /// `landing` in host_status, exactly as the CLI defines it (CLI 0.2.76); anything else is not known.
    func testTheLandingFolderIsReadAsTheCLIDefinesItAndAnythingElseIsNotKnown() {
        func landing(_ value: Any?) -> Landing? {
            var o: [String: Any] = ["instance_id": "i1", "pid": 4242, "start_time": 100, "owner": ["kind": "host"] as [String: Any]]
            if let value { o["landing"] = value }
            return OwnerStatus.decode(o)?.landing
        }
        XCTAssertEqual(landing("available"), .available)
        XCTAssertEqual(landing("waiting"), .waiting)
        XCTAssertEqual(landing("not_allowed"), .notAllowed)
        XCTAssertNil(landing("not_known"))
        XCTAssertNil(landing(nil), "an older CLI says nothing: not known")
        XCTAssertNil(landing("elsewhere"), "a value this app does not know: not known")
        XCTAssertNil(landing(1))
    }

    func testWhatAnOwnerCouldNotReadStaysNotKnown() {
        func owner(_ channels: [String: Any], _ assistants: [String: Any]) -> OwnerStatus? {
            OwnerStatus.decode(["instance_id": "i1", "pid": 4242, "start_time": 100, "owner": ["kind": "host"] as [String: Any],
                                "channels": channels, "assistants": assistants] as [String: Any])
        }
        let unread = owner(["telegram": "not_known", "phones_paired": "not_known", "phone_switch_saved": "not_known"], ["registry": "not_known", "supervisor": "not_known"])
        XCTAssertNotNil(unread)
        XCTAssertNil(unread?.telegram); XCTAssertNil(unread?.phonesPaired); XCTAssertNil(unread?.phoneSwitchSaved)
        XCTAssertNil(unread?.supervisor); XCTAssertNil(unread?.registry)
        XCTAssertNil(unread?.core.telegram); XCTAssertNil(unread?.core.phonesPaired); XCTAssertNil(unread?.core.phoneSwitchSaved)
        let read = owner(["telegram": false, "phones_paired": 0, "phone_switch_saved": true], ["registry": false, "supervisor": false])
        XCTAssertEqual(read?.telegram, false); XCTAssertEqual(read?.phonesPaired, 0); XCTAssertEqual(read?.phoneSwitchSaved, true)
        XCTAssertEqual(read?.supervisor, false)
    }

    func testTheLeaseIsHeldFreeOrNotKnown() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bm-lease-\(String(UInt32.random(in: 0 ..< .max), radix: 36))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("instance.lock").path
        XCTAssertEqual(Lease.look(at: file), Lease.Look(held: false, label: nil), "no file: nothing ever held it")
        FileManager.default.createFile(atPath: file, contents: Data("123 chat\n".utf8))
        XCTAssertEqual(Lease.look(at: file), Lease.Look(held: false, label: nil))
        // A file that cannot be opened is not a free lease.
        chmod(file, 0)
        XCTAssertEqual(Lease.look(at: file), Lease.Look(held: false, label: nil, notKnown: true))
        chmod(file, 0o600)
    }

    func testIndependentBrigliasAreNeverInASweep() {
        XCTAssertTrue(Sweep.independent(arguments: ["briglia", "daemon"], environment: ["BRIGLIA_SUPERVISED": "1", "BRIGLIA_HOST_NONCE": "n"], isBriglia: true))
        XCTAssertTrue(Sweep.independent(arguments: ["briglia", "daemon", "--all"], environment: [:], isBriglia: true))
        XCTAssertTrue(Sweep.independent(arguments: ["briglia", "--profile", "work", "daemon"], environment: [:], isBriglia: true))
        XCTAssertTrue(Sweep.independent(arguments: ["briglia", "daemon"], environment: ["BRIGLIA_PROFILE": "work"], isBriglia: false))
        XCTAssertFalse(Sweep.independent(arguments: ["briglia", "daemon"], environment: ["BRIGLIA_HOST_NONCE": "n"], isBriglia: true))
        // The arguments count for Briglia itself only.
        XCTAssertFalse(Sweep.independent(arguments: ["git", "fetch", "--all"], environment: ["BRIGLIA_HOST_NONCE": "n"], isBriglia: false))
        XCTAssertFalse(Sweep.independent(arguments: ["tool", "--profile", "x"], environment: [:], isBriglia: false))
    }
}
