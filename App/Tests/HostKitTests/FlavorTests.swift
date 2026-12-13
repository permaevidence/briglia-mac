import XCTest
import Darwin
@testable import HostKit
import StarterCore

/// Which install a build may adopt. Built with `-DLAB -DTESTER` (scripts/flavor_test.sh), the last test
/// checks the tester build's places and roots: the test assistant in ~/.local/briglia-tester and nothing else.
final class FlavorTests: LabCase {
    func testDisplayVersionUsesTheBundleShortVersionWhenAvailable() {
        XCTAssertEqual(Flavor.displayVersion(in: ["CFBundleShortVersionString": "0.1.2", "CFBundleVersion": "23"]), "0.1.2")
        XCTAssertEqual(Flavor.displayVersion(in: ["CFBundleVersion": "23"]), Flavor.build)
        XCTAssertEqual(Flavor.displayVersion(in: ["CFBundleShortVersionString": ""]), Flavor.build)
        XCTAssertEqual(Flavor.displayVersion(in: nil), Flavor.build)
    }

    /// The kernel's own form of a path (the temporary folder is reached through /var, which is /private/var).
    func canonical(_ url: URL) -> URL {
        guard let c = realpath(url.path, nil) else { return url }
        defer { free(c) }
        return URL(fileURLWithPath: String(cString: c))
    }

    func testADataRootFitsOnlyWhenItIsTheExpectedOne() {
        let tester = "/Users/x/.local/briglia-tester/data/briglia"
        XCTAssertTrue(Flavor.dataRootFits("/Users/x/.local/share/briglia", expected: nil), "a release build adopts what its places hold")
        XCTAssertFalse(Flavor.dataRootFits("relative/briglia", expected: nil), "never a relative root")
        XCTAssertTrue(Flavor.dataRootFits(tester, expected: tester))
        XCTAssertFalse(Flavor.dataRootFits(tester + "/", expected: tester), "taken as written, never normalized")
        XCTAssertFalse(Flavor.dataRootFits("/Users/x/.local/briglia-tester/data/x/../briglia", expected: tester), "`..` after a folder")
        XCTAssertFalse(Flavor.dataRootFits("/Users/x/.local/share/briglia", expected: tester), "the real install's root, to a tester build")
        XCTAssertFalse(Flavor.dataRootFits("/Users/x/.local/briglia-tester/data/briglia-2", expected: tester))
        XCTAssertFalse(Flavor.dataRootFits("/Users/x/.local/briglia-tester/data", expected: tester))
        XCTAssertEqual(Flavor.lexical("/private/var/x/./y/../z//"), "/private/var/x/z", "by its text alone: /private stays")
    }

    #if !TESTER   // it adopts the stand-in, which the tester build would never run
    func testAStarterThatExpectsAnotherDataRootAdoptsNothing() throws {
        lab.config.expectedDataRoot = lab.root.appendingPathComponent("elsewhere/data/briglia").path
        lab.newStarter()
        XCTAssertNil(lab.ask(.findBriglia).candidates?.first?.rejected)
        let refused = lab.ask(.adopt(index: 0, replace: false))
        XCTAssertEqual(refused.code, "refused")
        XCTAssertEqual(refused.refusalDetail, "data_root")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lab.config.paths.adoption.path), "nothing was recorded")
        // Its own root: adopted.
        lab.config.expectedDataRoot = lab.data.url.path
        lab.newStarter()
        XCTAssertNil(lab.ask(.findBriglia).candidates?.first?.rejected)
        XCTAssertEqual(lab.ask(.adopt(index: 0, replace: false)).code, "ok")
        XCTAssertEqual(JSONFile.read(Adoption.self, at: lab.config.paths.adoption).value?.dataRoot, lab.data.url.path)
    }
    #endif

    // MARK: isolation review of the tester build: what a lab or tester build may run, read and signal

    func testTheExecutableOfALabOrTesterBuildIsExactlyItsOwnPlainFile() throws {
        let fm = FileManager.default
        let dir = canonical(lab.root).appendingPathComponent("exe")
        try fm.createDirectory(at: dir.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let expected = dir.appendingPathComponent("bin/briglia-tester").path
        let real = dir.appendingPathComponent("real-briglia").path        // stands for the real install's ~/.local/bin/briglia
        XCTAssertTrue(fm.createFile(atPath: real, contents: Data("real".utf8), attributes: [.posixPermissions: 0o700]))
        XCTAssertTrue(fm.createFile(atPath: expected, contents: Data("own".utf8), attributes: [.posixPermissions: 0o700]))
        XCTAssertNil(Finder.exactExecutableProblem(expected, expected: expected, foreign: [real]), "its own plain file")
        XCTAssertEqual(Finder.exactExecutableProblem(real, expected: expected, foreign: [real]), "not_this_build")
        // A leftover link to the real install, then the same file under another name.
        try fm.removeItem(atPath: expected)
        try fm.createSymbolicLink(atPath: expected, withDestinationPath: real)
        XCTAssertEqual(Finder.exactExecutableProblem(expected, expected: expected, foreign: [real]), "not_a_plain_file")
        try fm.removeItem(atPath: expected)
        try fm.linkItem(atPath: real, toPath: expected)
        XCTAssertEqual(Finder.exactExecutableProblem(expected, expected: expected, foreign: [real]), "same_file_as_the_real_install")
        // A link in a folder above it.
        try fm.removeItem(atPath: expected)
        XCTAssertTrue(fm.createFile(atPath: expected, contents: Data("own".utf8), attributes: [.posixPermissions: 0o700]))
        let viaLink = canonical(lab.root).appendingPathComponent("exe-link")
        try fm.createSymbolicLink(at: viaLink, withDestinationURL: dir)
        let linked = viaLink.appendingPathComponent("bin/briglia-tester").path
        XCTAssertEqual(Finder.exactExecutableProblem(linked, expected: linked, foreign: [real]), "linked")
        XCTAssertEqual(Finder.exactExecutableProblem(dir.appendingPathComponent("bin/gone").path, expected: dir.appendingPathComponent("bin/gone").path, foreign: [real]), "missing")
    }

    #if !TESTER   // it adopts the stand-in, which the tester build would never run
    func testAStoredAdoptionOfAnotherInstallIsNotActedOn() throws {
        lab.temper(["telegram_bot": "@b"])
        lab.config.expectedDataRoot = lab.data.url.path
        lab.newStarter()
        lab.adopt()
        XCTAssertNotNil(lab.tick().adoption, "its own adoption is acted on")
        // A stale or copied record that names another install's data root.
        let other = lab.root.appendingPathComponent("other/data/briglia")
        try FileManager.default.createDirectory(at: other.appendingPathComponent("host"), withIntermediateDirectories: true)
        var a = try XCTUnwrap(JSONFile.read(Adoption.self, at: lab.config.paths.adoption).value)
        let own = a
        a.dataRoot = other.path
        XCTAssertTrue(JSONFile.write(a, to: lab.config.paths.adoption))
        XCTAssertEqual(lab.driver.queue.sync { lab.driver.readRecords().adoption }, .notKnown)
        XCTAssertNil(lab.tick().adoption, "nothing of it reaches the window")
        _ = lab.ask(.start)
        _ = lab.ask(.stop(instance: nil, confirmed: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.appendingPathComponent("host/intent.json").path), "no intent written there")
        // One that names another executable.
        a = own
        a.executable = "/usr/bin/true"
        XCTAssertTrue(JSONFile.write(a, to: lab.config.paths.adoption))
        XCTAssertEqual(lab.driver.queue.sync { lab.driver.readRecords().adoption }, .notKnown)
        // A release build (no expected root) takes what is stored, as before.
        lab.config.expectedDataRoot = nil
        lab.newStarter()
        XCTAssertNotNil(lab.driver.queue.sync { lab.driver.readRecords().adoption.value })
    }
    #endif

    func testTheChildsPATHOfALabOrTesterBuildHasNoStandardFolder() {
        let everything = ToolFolders.Probe(exists: { !$0.hasSuffix("/briglia") }, openToAll: { _ in false })   // every folder, no briglia
        var f = ToolFolders()
        f.recordRan(path: "/rec/bin:/usr/bin", from: "live", at: 100, probe: everything)
        XCTAssertEqual(f.assemble(executable: "/t/bin/briglia-tester", home: "/Users/x", probe: everything, standard: false),
                       "/t/bin:/rec/bin:/usr/bin:/bin:/usr/sbin:/sbin", "no ~/.local/bin, ~/bin, Homebrew or /usr/local/bin")
        XCTAssertTrue(f.assemble(executable: "/t/bin/briglia-tester", home: "/Users/x", probe: everything).contains("/Users/x/.local/bin"),
                      "a release build adds the standard folders that exist")
        // The starter of a lab or tester build builds the child's environment that way.
        lab.config.standardFolders = false
        lab.newStarter()
        let home = lab.home.appendingPathComponent(".local/bin").path            // exists: the stand-in lives there
        let path = lab.driver.environment(for: Adoption(executable: "/t/bin/briglia-tester", dataRoot: lab.data.url.path), nonce: nil, folders: f)["PATH"] ?? ""
        XCTAssertFalse(path.split(separator: ":").map(String.init).contains(home), path)
    }

    #if !TESTER   // it adopts the stand-in, which the tester build would never run
    func testALabOrTesterBuildRunsNoLoginShell() {
        lab.config.readsShell = false
        lab.newStarter()
        lab.adopt()
        let reply = lab.ask(.readShellPath)
        XCTAssertEqual(reply.refusal, "not_in_this_build")
        XCTAssertNil(JSONFile.read(ToolFolders.self, at: lab.config.paths.toolFolders).value?.shell.at, "no shell was read")
    }
    #endif

    #if !TESTER   // it adopts the stand-in, which the tester build would never run
    func testARecordThatNamesAnotherProgramIsNeverSignalled() throws {
        lab.adopt()
        // A program of this user that the starter did not launch, named by a stale or copied launch record.
        let bystander = Process()
        bystander.executableURL = URL(fileURLWithPath: "/bin/sleep")
        bystander.arguments = ["600"]
        try bystander.run()
        addTeardownBlock { bystander.terminate() }
        let id = try XCTUnwrap(Proc.identity(of: bystander.processIdentifier))
        var record = LaunchRecord(nonce: "n", phase: .running, purpose: .ordinary, op: nil, intentCounter: 1, crashes: [])
        record.process = id
        XCTAssertTrue(JSONFile.write(record, to: lab.config.paths.launch))
        XCTAssertFalse(lab.driver.isThisLaunch(id))
        // The forced path, both steps, and the starter's own end.
        _ = lab.driver.queue.sync { lab.driver.execute(.forcedEnd(id)) }
        usleep(1_200_000)                                                        // past forcedKillAfter (1 s in the lab)
        _ = lab.driver.queue.sync { lab.driver.execute(.forcedEnd(id)) }
        lab.driver.beginShutdown()
        usleep(300_000)
        XCTAssertTrue(Proc.state(of: id).isAlive, "nothing reached a program that is not the adopted one")
        XCTAssertTrue(bystander.isRunning)
    }
    #endif

    #if !TESTER   // it adopts the stand-in, which the tester build would never run
    func testTheSameProgramStartedSomeOtherWayIsNeverSignalled() throws {
        lab.adopt()
        // The adopted program, started in "Terminal" (or by its own script): no marker of a launch of this starter.
        let outside = try lab.startOutside()
        let id = try XCTUnwrap(Proc.identity(of: outside.processIdentifier))
        var record = LaunchRecord(nonce: "n-own", phase: .running, purpose: .ordinary, op: nil, intentCounter: 1, crashes: [])
        record.process = id
        XCTAssertTrue(JSONFile.write(record, to: lab.config.paths.launch))
        XCTAssertFalse(lab.driver.isThisLaunch(id))
        _ = lab.driver.queue.sync { lab.driver.execute(.forcedEnd(id)) }
        usleep(1_200_000)
        _ = lab.driver.queue.sync { lab.driver.execute(.forcedEnd(id)) }
        usleep(300_000)
        XCTAssertTrue(outside.isRunning, "an outside Stop goes through its socket only, never a signal")
    }

    func testAnAdoptedPathThatNowLeadsElsewhereIsNeverSignalled() throws {
        lab.adopt()
        // A program whose environment can be read and even carries this launch's marker (not one of Apple's, whose
        // environment macOS hides), and the adopted path replaced by a link to that program.
        let bystander = Process()
        bystander.executableURL = Lab.standIn
        bystander.arguments = ["__helper"]
        bystander.environment = ["BRIGLIA_HOST_NONCE": "n-own", "PATH": "/usr/bin"]
        try bystander.run()
        addTeardownBlock { bystander.terminate() }
        let id = try XCTUnwrap(Proc.identity(of: bystander.processIdentifier))
        var record = LaunchRecord(nonce: "n-own", phase: .running, purpose: .ordinary, op: nil, intentCounter: 1, crashes: [])
        record.process = id
        XCTAssertTrue(JSONFile.write(record, to: lab.config.paths.launch))
        try FileManager.default.removeItem(atPath: lab.executable)
        try FileManager.default.createSymbolicLink(atPath: lab.executable, withDestinationPath: Lab.standIn.path)
        XCTAssertFalse(lab.driver.isThisLaunch(id), "the adopted path no longer passes its own rules")
        lab.driver.beginShutdown()
        usleep(300_000)
        XCTAssertTrue(bystander.isRunning)
    }

    func testACopiedHandOverReadsNoProcessThatDoesNotAnswerOnTheAdoptedSocket() throws {
        lab.adopt()
        // A process whose environment can be read, named by a copied operation; it does not answer on the adopted socket.
        let bystander = Process()
        bystander.executableURL = Lab.standIn
        bystander.arguments = ["__helper"]
        bystander.environment = ["PATH": "/someone/elses/bin:/usr/bin"]
        try bystander.run()
        addTeardownBlock { bystander.terminate() }
        let id = try XCTUnwrap(Proc.identity(of: bystander.processIdentifier))
        let before = try? Data(contentsOf: lab.config.paths.toolFolders)
        XCTAssertFalse(lab.driver.queue.sync { lab.driver.execute(.capturePath(Target(process: id, instanceID: "copied", owned: false))) })
        XCTAssertEqual(try? Data(contentsOf: lab.config.paths.toolFolders), before, "nothing of its PATH was stored")
        XCTAssertFalse(String(decoding: (try? Data(contentsOf: lab.config.paths.toolFolders)) ?? Data(), as: UTF8.self).contains("/someone/elses/bin"))
    }
    #endif

    func testALinkedRootOrSupportFolderStopsALabOrTesterBuild() throws {
        let fm = FileManager.default
        let root = lab.root.appendingPathComponent("troot")
        XCTAssertNil(Flavor.linkProblem(root: root), "nothing there yet: it is created as a folder")
        try fm.createDirectory(at: root.appendingPathComponent("support"), withIntermediateDirectories: true)
        XCTAssertNil(Flavor.linkProblem(root: root))
        try fm.removeItem(at: root.appendingPathComponent("support"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("support"), withDestinationURL: lab.root)
        XCTAssertEqual(Flavor.linkProblem(root: root), "link:support")
        let linkedRoot = lab.root.appendingPathComponent("troot-link")
        try fm.createSymbolicLink(at: linkedRoot, withDestinationURL: root)
        XCTAssertEqual(Flavor.linkProblem(root: linkedRoot), "link:troot-link")
        try fm.createDirectory(at: root.appendingPathComponent("real"), withIntermediateDirectories: true)
        XCTAssertEqual(Flavor.linkProblem(root: linkedRoot.appendingPathComponent("real")), "linked:real", "a root reached through a link")
        // Leftover links deeper in the folders the build uses (round 2, finding 1).
        try fm.removeItem(at: root.appendingPathComponent("support"))
        try fm.createDirectory(at: root.appendingPathComponent("support/host"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root.appendingPathComponent("support/host/logs"), withDestinationURL: lab.root)
        XCTAssertEqual(Flavor.linkProblem(root: root), "link:support/host/logs")
        try fm.removeItem(at: root.appendingPathComponent("support/host/logs"))
        try fm.createDirectory(at: root.appendingPathComponent("data"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root.appendingPathComponent("data/briglia"), withDestinationURL: lab.root)
        XCTAssertEqual(Flavor.linkProblem(root: root), "link:data/briglia")
        // And the adoption's data root, on every read: the right name through a link is not the data root.
        let expected = root.appendingPathComponent("data/briglia").path
        XCTAssertFalse(Flavor.dataRootFits(expected, expected: expected), "a data root that is a leftover link")
        try fm.removeItem(at: root.appendingPathComponent("data/briglia"))
        try fm.createDirectory(at: root.appendingPathComponent("data/briglia"), withIntermediateDirectories: true)
        XCTAssertTrue(Flavor.dataRootFits(expected, expected: expected))
        XCTAssertNil(Flavor.linkProblem(root: root))
        // `..` after a linked folder (isolation review round 3): the text says the expected root, the kernel opens
        // the parent of the link's destination.
        let deep = canonical(lab.root).appendingPathComponent("elsewhere/deep")
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        try fm.createDirectory(at: deep.deletingLastPathComponent().appendingPathComponent("briglia"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root.appendingPathComponent("data/lnk"), withDestinationURL: deep)
        XCTAssertFalse(Flavor.dataRootFits(root.path + "/data/lnk/../briglia", expected: expected), "dots after a linked folder")
        XCTAssertTrue(Flavor.dataRootFits(expected, expected: expected), "control: the expected root itself")
    }

    func testTheStarterNeverAppendsThroughALinkedLogAndNeverConnectsThroughALinkedSocket() throws {
        let fm = FileManager.default
        let dir = canonical(lab.root).appendingPathComponent("lk")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("someone-elses.txt")
        XCTAssertTrue(fm.createFile(atPath: target.path, contents: Data()))
        try fm.createSymbolicLink(at: dir.appendingPathComponent("starter.log"), withDestinationURL: target)
        HostLog(file: dir.appendingPathComponent("starter.log")).write("a line")
        XCTAssertEqual(try Data(contentsOf: target).count, 0, "nothing appended through the link")
        // A listening socket, and a leftover link to it under the name the starter asks.
        let real = dir.appendingPathComponent("r.sock").path, link = dir.appendingPathComponent("app-chat.sock").path
        let server = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(server, 0)
        defer { close(server) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(real.utf8)) }
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(server, 4), 0)
        _ = fcntl(server, F_SETFL, fcntl(server, F_GETFL) | O_NONBLOCK)
        try fm.createSymbolicLink(atPath: link, withDestinationPath: real)
        if case .success = AppSocket.request(["type": "host_status"], on: URL(fileURLWithPath: link), expecting: "host_status_result", ref: "r", limit: 0.5) {
            XCTFail("an answer through a link")
        }
        XCTAssertLessThan(Darwin.accept(server, nil, nil), 0, "nothing connected through the link")
        // Control: the real socket is reached.
        _ = AppSocket.request(["type": "host_status"], on: URL(fileURLWithPath: real), expecting: "host_status_result", ref: "r", limit: 0.5)
        let peer = Darwin.accept(server, nil, nil)
        XCTAssertGreaterThanOrEqual(peer, 0, "the control connection")
        if peer >= 0 { close(peer) }
    }

    #if LAB
    /// Beta B §8: a lab build's update policy comes from its own file (a local authority, its own key, test copies not
    /// notarized); anything else in that file, or anything missing, and it has none.
    func testALabBuildReadsItsOwnUpdatePolicy() throws {
        let file = canonical(lab.root).appendingPathComponent("lab-update-policy.json")
        let key = String(repeating: "ab", count: 32)
        func policy(_ o: [String: Any]) throws -> UpdatePolicy? {
            try JSONSerialization.data(withJSONObject: o).write(to: file)
            return UpdatePolicy.labUpdatePolicy(at: file)
        }
        let good: [String: Any] = ["authority": "http://127.0.0.1:8787", "manifest_url": "http://127.0.0.1:8787/meta/m.json",
                                   "artifact_prefix": "http://127.0.0.1:8787/download/v{version}/",
                                   "release_keys": [["key_id": "lab-1", "public_key": key]], "state_floor": 2]
        let p = try XCTUnwrap(try policy(good))
        XCTAssertEqual(p.authority.absoluteString, "http://127.0.0.1:8787")
        XCTAssertEqual(p.releaseKeys.map(\.keyID), ["lab-1"])
        XCTAssertEqual(p.artifactPrefix("1.0.2"), "http://127.0.0.1:8787/download/v1.0.2/")
        XCTAssertEqual(p.stateFloor, 2)
        XCTAssertFalse(p.requireNotarization)
        XCTAssertEqual(p.bundleID, Flavor.bundleID)
        XCTAssertEqual(p.appBundleName, Flavor.appName + ".app")
        XCTAssertEqual(p.manifestRedirectHosts, [], "a local authority is never redirected")
        XCTAssertEqual(p.appRequirement, UpdatePolicy.developerIDRequirement(identifier: Flavor.bundleID, teamID: Flavor.teamID))
        var bad = good
        bad["authority"] = "http://example.com"
        XCTAssertNil(try policy(bad), "plain HTTP only to this Mac")
        bad = good
        bad["artifact_prefix"] = "http://127.0.0.1:8787/download/"
        XCTAssertNil(try policy(bad), "no {version}")
        bad = good
        bad["release_keys"] = []
        XCTAssertNil(try policy(bad), "no key")
        bad = good
        bad["release_keys"] = [["key_id": "lab-1", "public_key": "00"]]
        XCTAssertNil(try policy(bad), "not a key")
        bad = good
        bad["extra"] = 1
        XCTAssertNil(try policy(bad), "nothing else")
        try FileManager.default.removeItem(at: file)
        XCTAssertNil(UpdatePolicy.labUpdatePolicy(at: file), "no file")
        // Round 1, finding 3: only a bounded regular file, through no link, and nothing that could keep the read waiting.
        let real = canonical(lab.root).appendingPathComponent("elsewhere.json")
        try JSONSerialization.data(withJSONObject: good).write(to: real)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: real)
        XCTAssertNil(UpdatePolicy.labUpdatePolicy(at: file), "a link")
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        XCTAssertNil(UpdatePolicy.labUpdatePolicy(at: file), "a pipe, not waited on")
        try FileManager.default.removeItem(at: file)
        var big = good
        big["state_floor"] = 1
        var text = String(decoding: try JSONSerialization.data(withJSONObject: big), as: UTF8.self)
        text += String(repeating: " ", count: UpdatePolicy.labFileLimit)
        try Data(text.utf8).write(to: file)
        XCTAssertNil(UpdatePolicy.labUpdatePolicy(at: file), "too large")
    }

    /// A lab or tester build never looks at a real Documents folder (macOS would ask about it on the Mac it runs
    /// on): it answers what is staged. A real look at this home would fail (it is not a folder) and answer refused.
    func testALabOrTesterBuildNeverLooksAtTheDocumentsFolder() throws {
        XCTAssertEqual(DocumentsAccess.ask(home: "/dev/null/home"), .allowed, "nothing staged: allowed, without looking")
        let home = canonical(lab.root).appendingPathComponent("dh")
        let root = Flavor.labRoot(home: home)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"database":1,"documents":1}"#.utf8).write(to: root.appendingPathComponent("probe.json"))
        XCTAssertEqual(DocumentsAccess.ask(home: home.path), .refused, "the staged refusal")
    }
    #endif

    // Isolation review round 3 (the link class, one level deeper): records, locks and logs are never reached
    // through a link; a root that is not there yet is checked through its existing ancestor; a link that appears
    // during a run stops every pass and request.
    func testRecordsLocksAndLogsAreNeverReachedThroughALink() throws {
        let fm = FileManager.default
        let dir = canonical(lab.root).appendingPathComponent("lk3")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let theirs = dir.appendingPathComponent("theirs.json")
        XCTAssertTrue(JSONFile.write(Adoption(executable: "/x", dataRoot: "/y"), to: theirs))
        let linked = dir.appendingPathComponent("intent.json")
        try fm.createSymbolicLink(at: linked, withDestinationURL: theirs)
        XCTAssertEqual(JSONFile.read(Adoption.self, at: linked), .notKnown, "a record is not read through a link")
        XCTAssertNotNil(JSONFile.read(Adoption.self, at: theirs).value, "control: the file itself reads")
        let lockTarget = dir.appendingPathComponent("their.lock")
        XCTAssertTrue(fm.createFile(atPath: lockTarget.path, contents: Data()))
        try fm.createSymbolicLink(at: dir.appendingPathComponent("intent.lock"), withDestinationURL: lockTarget)
        XCTAssertNil(FileLock(dir.appendingPathComponent("intent.lock"), exclusive: true, blocking: false, createFolder: false),
                     "no lock is taken on another file through a link")
        try fm.createSymbolicLink(at: dir.appendingPathComponent("instance.lock"), withDestinationURL: lockTarget)
        XCTAssertTrue(Lease.look(at: dir.appendingPathComponent("instance.lock").path).notKnown, "a linked lease is not looked through")
        // The starter's log and the child's output log: not through a link, and not as a file with a second name.
        let target = dir.appendingPathComponent("someone-elses.log")
        XCTAssertTrue(fm.createFile(atPath: target.path, contents: Data()))
        try fm.linkItem(at: target, to: dir.appendingPathComponent("starter.log"))
        HostLog(file: dir.appendingPathComponent("starter.log")).write("a line")
        XCTAssertEqual(try Data(contentsOf: target).count, 0, "nothing written into a hard-linked log")
        // A link to a file with one name: only the no-follow open refuses it (the hard-link rule would not).
        let single = dir.appendingPathComponent("single.log")
        XCTAssertTrue(fm.createFile(atPath: single.path, contents: Data()))
        try fm.createSymbolicLink(at: dir.appendingPathComponent("briglia.log"), withDestinationURL: single)
        if case .success(let child) = Spawn.suspended(executable: "/usr/bin/true", arguments: [], environment: [:],
                                                      output: dir.appendingPathComponent("briglia.log")) {
            kill(child.pid, SIGKILL); var s: Int32 = 0; waitpid(child.pid, &s, 0)
            XCTFail("a child started with its output through a link")
        }
        try fm.removeItem(at: dir.appendingPathComponent("briglia.log"))
        try fm.linkItem(at: target, to: dir.appendingPathComponent("briglia.log"))
        if case .success(let child) = Spawn.suspended(executable: "/usr/bin/true", arguments: [], environment: [:],
                                                      output: dir.appendingPathComponent("briglia.log")) {
            kill(child.pid, SIGKILL); var s: Int32 = 0; waitpid(child.pid, &s, 0)
            XCTFail("a child started with its output into a hard-linked log")
        }
        XCTAssertEqual(try Data(contentsOf: target).count, 0)
        XCTAssertEqual(try Data(contentsOf: single).count, 0)
        // Control: a plain log of its own starts the child.
        if case .success(let child) = Spawn.suspended(executable: "/usr/bin/true", arguments: [], environment: [:],
                                                      output: dir.appendingPathComponent("own.log")) {
            kill(child.pid, SIGKILL); var s: Int32 = 0; waitpid(child.pid, &s, 0)
        } else { XCTFail("a plain log of its own") }
    }

    func testARootThatIsNotThereYetIsCheckedThroughItsAncestors() throws {
        let fm = FileManager.default
        let elsewhere = canonical(lab.root).appendingPathComponent("elsewhere")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let linkedLocal = canonical(lab.root).appendingPathComponent("local-link")
        try fm.createSymbolicLink(at: linkedLocal, withDestinationURL: elsewhere)
        XCTAssertEqual(Flavor.linkProblem(root: linkedLocal.appendingPathComponent("briglia-tester")), "linked:briglia-tester",
                       "a root that is not there yet, under a linked folder")
        XCTAssertEqual(Flavor.linkProblem(root: URL(fileURLWithPath: canonical(lab.root).path + "/a/../b")), "not_plain:b")
    }

    #if !TESTER   // it adopts the stand-in, which the tester build would never run
    func testALinkThatAppearsDuringARunStopsEveryPassAndRequest() {
        final class Root: @unchecked Sendable { var problem: String? = "link:support/host/logs" }
        let root = Root()
        lab.adopt()
        lab.config.rootCheck = { root.problem }
        lab.newStarter()
        let reply = lab.ask(.start)
        XCTAssertEqual(reply.refusal, "needs_attention")
        XCTAssertEqual(reply.refusalDetail, "root")
        let shown = lab.tick()
        XCTAssertEqual(shown.lastError, "root")
        XCTAssertEqual(shown.view, "needs_attention", "the window says why nothing happens")
        XCTAssertEqual(shown.viewDetail, "root")
        XCTAssertNil(JSONFile.read(LaunchRecord.self, at: lab.config.paths.launch).value, "nothing launched")
        XCTAssertNil(IntentFile.read(lab.data).value, "no intent written")
        // The link removed: the passes went on by themselves, and the next one acts again (no tick from here).
        root.problem = nil
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, lab.driver.snapshot().lastError == "root" { usleep(100_000) }
        XCTAssertNotEqual(lab.driver.snapshot().lastError, "root", "a pass ran by itself after the link went")
    }
    #endif

    func testARecordedFolderThatHoldsABrigliaIsNotOnALabOrTesterChildsPATH() throws {
        // A real folder like ~/.local/bin with an executable `briglia` in it, stored in the tool folders as a copied
        // record or an earlier reading would have it; the starter builds the child's environment with the real probe.
        let fm = FileManager.default
        let bin = lab.home.appendingPathComponent(".local/bin")                   // exists: the stand-in lives there
        XCTAssertTrue(fm.createFile(atPath: bin.appendingPathComponent("briglia").path, contents: Data("#!/bin/sh\nexit 0\n".utf8),
                                    attributes: [.posixPermissions: 0o755]))
        let other = lab.root.appendingPathComponent("tools/bin")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        var f = ToolFolders()
        f.recordRan(path: "\(bin.path):\(other.path):/usr/bin", from: "live", at: 100)
        XCTAssertTrue(JSONFile.write(f, to: lab.config.paths.toolFolders))
        #if LAB && TESTER
        lab.config.standardFolders = Flavor.addsStandardFolders                    // the tester build's own value
        XCTAssertFalse(lab.config.standardFolders)
        #else
        lab.config.standardFolders = false                                         // what a lab or tester build sets
        #endif
        lab.newStarter()
        let adoption = Adoption(executable: lab.root.appendingPathComponent("t/bin/briglia-tester").path, dataRoot: lab.data.url.path)
        let path = lab.driver.environment(for: adoption, nonce: nil)["PATH"] ?? ""
        let parts = path.split(separator: ":").map(String.init)
        XCTAssertFalse(parts.contains(bin.path), "the stored folder that holds briglia: \(path)")
        XCTAssertTrue(parts.contains(other.path), "a stored folder with no briglia stays")
        XCTAssertFalse(parts.contains { ToolFolders.Probe.brigliaIn($0) }, "no folder on the child's PATH provides a bare briglia")
        // A release build keeps it, as before.
        lab.config.standardFolders = true
        lab.newStarter()
        XCTAssertTrue((lab.driver.environment(for: adoption, nonce: nil)["PATH"] ?? "").split(separator: ":").map(String.init).contains(bin.path))
    }

    #if LAB && TESTER
    func testTheTesterBuildReachesOnlyTheTestAssistant() {
        let home = URL(fileURLWithPath: "/Users/x")
        let root = "/Users/x/.local/briglia-tester"
        XCTAssertEqual(Flavor.bundleID, "com.permaevidence.briglia.mac.test")
        XCTAssertEqual(Flavor.hostLabel, "com.permaevidence.briglia.mac.test.host")
        XCTAssertEqual(Finder.fixedPlaces(home: home), [root + "/bin/briglia-tester"], "only the test assistant's executable")
        XCTAssertEqual(Flavor.expectedDataRoot(home: home), root + "/data/briglia")
        let starter = DriverConfig.standard(starterExecutable: "/x")
        XCTAssertNotNil(starter.expectedDataRoot, "the starter of this build adopts only the test assistant's data root")
        XCTAssertEqual(starter.expectedDataRoot, Flavor.expectedDataRoot())
        XCTAssertEqual(starter.extraEnvironment, Flavor.privateRoots())
        XCTAssertFalse(starter.standardFolders, "no ~/.local/bin (the real install's briglia) in the test assistant's PATH")
        XCTAssertFalse(starter.readsShell, "no login shell")
        XCTAssertEqual(Flavor.onlyExecutable(home: home), root + "/bin/briglia-tester")
        XCTAssertEqual(Flavor.supportFolder(home: home).path, root + "/support", "the starter's own records stay inside the tester root")
        // Exactly what ~/.local/briglia-tester/bin/env.sh gives it (PATH comes from the tool folders).
        XCTAssertEqual(Flavor.privateRoots(home: home), [
            "XDG_CONFIG_HOME": root + "/config", "XDG_DATA_HOME": root + "/data", "XDG_CACHE_HOME": root + "/cache",
            "TMPDIR": root + "/tmp/", "BRIGLIA_TEST_LANDING_ROOT": root + "/landing", "BRIGLIA_EXPERIMENTAL_PHONE": "1",
            "BRIGLIA_TEST_EXPORT_HOME": root + "/export",
        ])
        // Nothing in the environment points it elsewhere.
        setenv("BRIGLIA_MAC_LAB_ROOT", "/Users/x/.cache/briglia-mac-app/lab/root", 1)
        defer { unsetenv("BRIGLIA_MAC_LAB_ROOT") }
        XCTAssertEqual(Flavor.labRoot(home: home).path, root)
        // None of the real install's places or folders.
        let everything = Finder.fixedPlaces(home: home) + Array(Flavor.privateRoots(home: home).values)
            + [Flavor.expectedDataRoot(home: home) ?? "", Flavor.supportFolder(home: home).path]
        for value in everything where value != "1" {
            XCTAssertTrue(value.hasPrefix(root + "/"), "\(value) is outside the tester root")
            for real in ["/.local/bin/briglia", "/.local/share/briglia", "/.config/briglia", "/Documents/Briglia", "Application Support/Briglia"] {
                XCTAssertFalse(value.contains(real), "\(value) names the real install's \(real)")
            }
        }
    }
    func testTheTesterBuildRunsOnlyItsOwnPlainExecutableAndRefusesALinkedRoot() throws {
        let fm = FileManager.default
        let home = canonical(lab.home)
        let bin = home.appendingPathComponent(".local/briglia-tester/bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let real = home.appendingPathComponent(".local/bin/briglia").path        // the real install's place, in this test's home
        XCTAssertTrue(fm.createFile(atPath: real, contents: Data("real".utf8), attributes: [.posixPermissions: 0o700]))
        let own = bin.appendingPathComponent("briglia-tester").path
        try fm.createSymbolicLink(atPath: own, withDestinationPath: real)
        XCTAssertNotNil(Finder.pathProblem(own, home: home), "a link to the real install is not run")
        try fm.removeItem(atPath: own)
        try fm.linkItem(atPath: real, toPath: own)
        XCTAssertEqual(Finder.pathProblem(own, home: home), "same_file_as_the_real_install")
        try fm.removeItem(atPath: own)
        XCTAssertTrue(fm.createFile(atPath: own, contents: Data("own".utf8), attributes: [.posixPermissions: 0o700]))
        XCTAssertNil(Finder.pathProblem(own, home: home), "its own plain file")
        XCTAssertNotNil(Finder.pathProblem(real, home: home), "never the real install's executable")
        // The staged probe is never read through a link.
        let staged = home.appendingPathComponent("staged.json")
        XCTAssertTrue(fm.createFile(atPath: staged.path, contents: Data("{\"database\": 0}".utf8)))
        try fm.createSymbolicLink(at: home.appendingPathComponent(".local/briglia-tester/probe.json"), withDestinationURL: staged)
        XCTAssertEqual(Flavor.labProbe(home: home)["database"], EPERM, "not what the link points at")
        // Its root's support folder as a link: it does not start; so with a link deeper in its folders.
        try fm.createDirectory(at: home.appendingPathComponent(".local/briglia-tester/data"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: home.appendingPathComponent(".local/briglia-tester/data/briglia"), withDestinationURL: home)
        XCTAssertEqual(Flavor.rootProblem(home: home), "link:data/briglia")
        try fm.createSymbolicLink(at: home.appendingPathComponent(".local/briglia-tester/support"), withDestinationURL: home)
        XCTAssertEqual(Flavor.rootProblem(home: home), "link:support")
    }
    #elseif !LAB
    func testATestBuildOfTheReleaseExpectsNoDataRootAndGivesNoPrivateRoots() {
        let home = URL(fileURLWithPath: "/Users/x")
        XCTAssertNil(Flavor.expectedDataRoot(home: home))
        XCTAssertEqual(Flavor.privateRoots(home: home), [:])
        XCTAssertEqual(Finder.fixedPlaces(home: home), ["/Users/x/.local/bin/briglia", "/usr/local/bin/briglia"])
        XCTAssertNil(Flavor.onlyExecutable(home: home))
        XCTAssertTrue(Flavor.addsStandardFolders)
        XCTAssertTrue(Flavor.readsShell)
        XCTAssertNil(Flavor.rootProblem(home: home))
    }
    #endif
}
