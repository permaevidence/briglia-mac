import XCTest
@testable import HostKit

/// Beta B design §8.5 "On [Update]" steps 2–4: the zip downloaded within its signed size and digest, unpacked into an
/// owner-only folder beside the app, and the staged copy checked. The releases here are made by the tests: a bundle of
/// two copies of `/usr/bin/true`, signed ad hoc (no keychain, nothing sent anywhere) and zipped as a release is. Only
/// `ditto` and `codesign` run; `spctl` is never run (its answers are made up).
final class UpdateInstallTests: XCTestCase {
    static let appID = "com.example.briglia"
    static let starterID = "com.example.briglia.host"
    static let prefix = "https://github.com/permaevidence/briglia-mac/releases/download/v{version}/"

    /// A made-up release: the bundle, its zip, and the two CDHashes as `codesign` reports them.
    struct Release {
        let app: URL
        let zip: Data
        let appCDHash: String
        let starterCDHash: String
    }

    var scratch: URL!

    override func setUpWithError() throws {
        // Without links on the way (/var is one): the staging folder is reached only through real folders.
        let real = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        let base = URL(fileURLWithPath: String(cString: real))
        free(real)
        scratch = base.appendingPathComponent("briglia-install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let folder = scratch!
        addTeardownBlock { Self.removeAll(folder) }
    }

    /// The test's own scratch removed, read-only folders included (tests only: by path).
    static func removeAll(_ url: URL) {
        if let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) {
            for case let item as URL in walker {
                var st = stat()
                if lstat(item.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR { chmod(item.path, 0o700) }
            }
        }
        try? FileManager.default.removeItem(at: url)
    }

    func run(_ program: String, _ arguments: [String]) -> UpdateTools.Ran {
        UpdateTools.system.run(program, arguments, 60)
    }

    func cdhash(_ path: URL) throws -> String {
        let out = run("/usr/bin/codesign", ["-dvvv", path.path]).errors
        let line = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("CDHash=") })
        return String(line.dropFirst("CDHash=".count))
    }

    /// A bundle named `name` with the two executables, signed ad hoc with these identifiers, then `tamper`ed, and zipped.
    func release(name: String = "Briglia.app", version: String = "1.0.2", bundleVersion: String = "200", bundleID: String = appID,
                 starterID: String = starterID, extra: String? = nil, zipped: Bool = true, tamper: ((URL) throws -> Void)? = nil) throws -> Release {
        let folder = scratch.appendingPathComponent("release-\(UUID().uuidString)")
        let app = folder.appendingPathComponent(name)
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: macOS.appendingPathComponent("Briglia").path)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: macOS.appendingPathComponent("BrigliaHost").path)
        let info: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleExecutable": "Briglia", "CFBundlePackageType": "APPL",
                                   "CFBundleShortVersionString": version, "CFBundleVersion": bundleVersion]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        XCTAssertEqual(run("/usr/bin/codesign", ["--force", "-s", "-", "-i", starterID, macOS.appendingPathComponent("BrigliaHost").path]).status, 0)
        XCTAssertEqual(run("/usr/bin/codesign", ["--force", "-s", "-", "-i", bundleID, app.path]).status, 0)
        let appHash = try cdhash(app), starterHash = try cdhash(macOS.appendingPathComponent("BrigliaHost"))
        try tamper?(app)
        if let extra { try Data("x".utf8).write(to: folder.appendingPathComponent(extra)) }
        guard zipped else { return Release(app: app, zip: Data(), appCDHash: appHash, starterCDHash: starterHash) }
        let zip = scratch.appendingPathComponent("\(UUID().uuidString).zip")
        let items = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        // As the release is made: `ditto -c -k --keepParent` of the bundle (here, of every item, to add an extra one).
        if items.count == 1 {
            XCTAssertEqual(run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, zip.path]).status, 0)
        } else {
            XCTAssertEqual(run("/usr/bin/ditto", ["-c", "-k", folder.path, zip.path]).status, 0)
        }
        return Release(app: app, zip: try Data(contentsOf: zip), appCDHash: appHash, starterCDHash: starterHash)
    }

    func policy(requireNotarization: Bool = false, appRequirement: String? = nil, starterRequirement: String? = nil) -> UpdatePolicy {
        UpdatePolicy(product: "briglia-mac", manifestChannel: "briglia-mac", releaseKeys: [], authority: URL(string: "https://authority.test")!,
                     manifestURL: URL(string: "https://github.com/permaevidence/briglia-mac/releases/latest/download/m.json")!,
                     artifactPrefixTemplate: Self.prefix, stateFloor: 1, buildSequence: 1, buildVersion: "1.0.1",
                     teamID: "D3NH2BPWCU", bundleID: Self.appID, starterID: Self.starterID,
                     appRequirement: appRequirement ?? "identifier \"\(Self.appID)\"",
                     starterRequirement: starterRequirement ?? "identifier \"\(Self.starterID)\"", requireNotarization: requireNotarization)
    }

    func manifest(_ r: Release, version: String = "1.0.2", size: Int64? = nil, sha256: String? = nil,
                  appCDHash: String? = nil, starterCDHash: String? = nil) -> AppManifest {
        let p = policy()
        let zip = AppManifest.Artifact(url: URL(string: p.artifactPrefix(version) + p.zipName(version))!,
                                       sha256: sha256 ?? r.zip.sha256Hex, size: size ?? Int64(r.zip.count))
        let dmg = AppManifest.Artifact(url: URL(string: p.artifactPrefix(version) + p.dmgName(version))!, sha256: String(repeating: "0", count: 64), size: 1)
        return AppManifest(sequence: 2, version: version, published: Date(timeIntervalSince1970: 0), expires: Date(timeIntervalSince1970: 1e10),
                           zip: zip, dmg: dmg, teamID: "D3NH2BPWCU", bundleID: Self.appID, starterID: Self.starterID,
                           appCDHash: appCDHash ?? r.appCDHash, starterCDHash: starterCDHash ?? r.starterCDHash,
                           minMacOS: MacOSVersion(major: 14, minor: 0, patch: 0), hostAPI: 1, digest: String(repeating: "d", count: 64))
    }

    /// The app's support folder (here, the test's own).
    var paths: HostPaths {
        let support = scratch.appendingPathComponent("support")
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return HostPaths(support: support)
    }

    /// The installed app (only its volume matters here), and an installer whose staging folders are made in the test's
    /// support folder; `base` is its `update-staging`.
    func installer(_ world: UpdateCheckTests.World, policy p: UpdatePolicy? = nil, tools: UpdateTools = .system,
                   runningBundleVersion: Int = 100) throws -> (UpdateInstaller, base: URL) {
        let installed = scratch.appendingPathComponent("Installed/Briglia.app")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        return (UpdateInstaller(policy: p ?? policy(), transport: world, tools: tools, installed: installed,
                                runningBundleVersion: runningBundleVersion, paths: paths), UpdateStaging.root(paths))
    }

    /// What is in `update-staging` (nothing at all when it was never made).
    func leftovers(_ base: URL) -> [String] {
        guard FileManager.default.fileExists(atPath: base.path) else { return [] }
        return (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? ["unreadable"]
    }

    // MARK: staging

    func testAReleaseIsDownloadedUnpackedAndCheckedBesideTheApp() async throws {
        let r = try release()
        let m = manifest(r)
        let world = UpdateCheckTests.World()
        world.artifacts[m.zip.url] = r.zip
        let (installer, base) = try installer(world)
        let staged = try (await installer.stage(m)).get()
        XCTAssertEqual(staged.app.lastPathComponent, "Briglia.app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.app.appendingPathComponent("Contents/MacOS/BrigliaHost").path))
        var st = stat()
        XCTAssertEqual(lstat(staged.folder.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700, "owner-only")
        XCTAssertEqual(st.st_uid, getuid())
        XCTAssertEqual(staged.folder.deletingLastPathComponent().path, base.path, "inside update-staging")
        XCTAssertEqual(lstat(base.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700, "update-staging is owner-only too")
        XCTAssertEqual(UpdateStaging.cleanUp(paths), 1, "held while staged: never cleaned up")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.folder.appendingPathComponent("Briglia-1.0.2.zip").path), "the zip is gone once unpacked")
        XCTAssertEqual(world.requests.map(\.method), ["DOWNLOAD"])
        XCTAssertEqual(world.requests.first?.url, m.zip.url)
        staged.discard()
        XCTAssertEqual(leftovers(base), [])
    }

    func testADownloadThatIsNotTheSignedOneIsRefusedAndLeavesNothing() async throws {
        let r = try release()
        for (m, why) in [(manifest(r, size: Int64(r.zip.count) + 1), "download:size"),
                         (manifest(r, sha256: String(repeating: "a", count: 64)), "download:sha256"),
                         (manifest(r, size: Int64(r.zip.count) - 1), "download:too_large")] {
            let world = UpdateCheckTests.World()
            world.artifacts[m.zip.url] = r.zip
            let (installer, base) = try installer(world)
            let result = await installer.stage(m)
            XCTAssertEqual(result.failure?.why.code, why)
            XCTAssertEqual(leftovers(base), [], why)
        }
        let (installer, base) = try installer(UpdateCheckTests.World())
        let unreachable = await installer.stage(manifest(r))
        XCTAssertEqual(unreachable.failure?.why.code, "download:unreachable")
        XCTAssertEqual(leftovers(base), [])
    }

    func testAZipThatIsNotExactlyTheAppIsRefused() async throws {
        let cases: [(Release, String)] = [
            (try release(name: "Other.app"), "unpack:contents"),
            (try release(extra: "README.txt"), "unpack:contents"),
        ]
        for (r, why) in cases {
            let m = manifest(r)
            let world = UpdateCheckTests.World()
            world.artifacts[m.zip.url] = r.zip
            let (installer, base) = try installer(world)
            let result = await installer.stage(m)
            XCTAssertEqual(result.failure?.why.code, why)
            XCTAssertEqual(leftovers(base), [])
        }
        // Not a zip at all.
        let garbage = Data(repeating: 7, count: 512)
        let r = Release(app: scratch, zip: garbage, appCDHash: "", starterCDHash: "")
        let m = manifest(r)
        let world = UpdateCheckTests.World()
        world.artifacts[m.zip.url] = garbage
        let (installer, base) = try installer(world)
        let notAZip = await installer.stage(m)
        XCTAssertEqual(notAZip.failure?.why.code, "unpack:ditto")
        XCTAssertEqual(leftovers(base), [])
    }

    /// Round 1, finding 1 (and round 2): a staging folder that cannot be removed stays in `update-staging`, unlocked, and
    /// the next cleanup removes it. No list of paths is kept.
    func testAStagingFolderThatCannotBeRemovedIsRemovedByTheNextCleanup() async throws {
        let r = try release(version: "1.0.3")
        let m = manifest(r)
        let world = UpdateCheckTests.World()
        world.artifacts[m.zip.url] = r.zip
        var (installer, base) = try installer(world)
        installer.remove = { _ in false }
        let result = await installer.stage(m)
        XCTAssertEqual(result.failure?.why.code, "staged:version")
        let leftover = try XCTUnwrap(result.failure?.leftover)
        XCTAssertEqual(leftovers(base), [leftover.lastPathComponent])
        XCTAssertEqual(UpdateStaging.cleanUp(paths), 0)
        XCTAssertEqual(leftovers(base), [])
    }

    /// Round 2, finding 1: cleanup removes only staging folders of ours, inside `update-staging`, that nobody holds; it
    /// never acts through a linked `update-staging`, and leaves anything else (and its permissions) as it is.
    func testCleanupRemovesOnlyStagingFoldersOfOursThatNobodyHolds() throws {
        let installed = scratch.appendingPathComponent("Installed/Briglia.app")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        let held = try UpdateStaging.make(paths, beside: installed).get()
        let root = UpdateStaging.root(paths)
        XCTAssertEqual(UpdateStaging.cleanUp(paths), 1, "held: kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: held.folder.path))
        held.release()
        XCTAssertEqual(UpdateStaging.cleanUp(paths), 0, "released: removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.folder.path))
        // Not ours to remove: another name, and a file with our prefix.
        let other = root.appendingPathComponent("someone-else")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let file = root.appendingPathComponent(UpdateStaging.prefix + "ABCDEF")
        try Data("x".utf8).write(to: file)
        // A folder of ours with no lock file: kept while fresh, removed once old.
        let fresh = root.appendingPathComponent(UpdateStaging.prefix + "GHIJKL")
        XCTAssertEqual(mkdir(fresh.path, 0o700), 0)
        XCTAssertEqual(UpdateStaging.cleanUp(paths), 2, "the file and the fresh folder")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertEqual(UpdateStaging.cleanUp(paths, now: Date().addingTimeInterval(UpdateStaging.unlockedGrace + 60)), 1, "the file only")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        // Round 4, finding 1: a folder of that name restored from elsewhere (not owner-only) is not ours, however old.
        let restored = root.appendingPathComponent(UpdateStaging.prefix + "RSTRD1")
        XCTAssertEqual(mkdir(restored.path, 0o755), 0)
        XCTAssertEqual(chmod(restored.path, 0o755), 0)
        try Data("theirs".utf8).write(to: restored.appendingPathComponent("file"))
        XCTAssertEqual(UpdateStaging.cleanUp(paths, now: Date().addingTimeInterval(3600)), 2, "the file, and the restored folder")
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("file")), Data("theirs".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: restored.path)[.posixPermissions] as? Int, 0o755)
        try FileManager.default.removeItem(at: restored)
        // Round 3's note: a lock file that cannot be opened is no evidence that the staging ended, however old.
        let unreadable = root.appendingPathComponent(UpdateStaging.prefix + "MNOPQR")
        XCTAssertEqual(mkdir(unreadable.path, 0o700), 0)
        let unreadableLock = unreadable.appendingPathComponent(UpdateStaging.lockName)
        try Data().write(to: unreadableLock)
        XCTAssertEqual(chmod(unreadableLock.path, 0), 0)
        XCTAssertEqual(UpdateStaging.cleanUp(paths, now: Date().addingTimeInterval(3600)), 2, "the file, and the folder whose lock cannot be opened")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unreadableLock.path))
        XCTAssertEqual(chmod(unreadableLock.path, 0o600), 0)
        XCTAssertEqual(UpdateStaging.cleanUp(paths), 1, "once it can be opened, a free lock lets it go")
        // A linked support folder (an ancestor of update-staging): nothing is done through it.
        let linkedHost = scratch.appendingPathComponent("linked-host")
        let realHost = scratch.appendingPathComponent("real-host")
        let theirs = realHost.appendingPathComponent("update-staging/" + UpdateStaging.prefix + "ZZZZZZ")
        try FileManager.default.createDirectory(at: theirs, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(realHost.appendingPathComponent("update-staging").path, 0o700), 0)
        XCTAssertEqual(chmod(theirs.path, 0o700), 0)
        let theirLocked = theirs.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: theirLocked, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: theirLocked.appendingPathComponent("file"))
        XCTAssertEqual(chmod(theirLocked.path, 0o555), 0)
        try FileManager.default.createSymbolicLink(at: linkedHost, withDestinationURL: realHost)
        let linked = HostPaths(support: linkedHost)
        XCTAssertNil(UpdateStaging.cleanUp(linked, now: Date().addingTimeInterval(3600)))
        // Round 4's note: a dangling linked support folder is not "nothing to clean" either.
        let dangling = scratch.appendingPathComponent("dangling-host")
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: scratch.appendingPathComponent("nowhere"))
        XCTAssertNil(UpdateStaging.cleanUp(HostPaths(support: dangling)))
        XCTAssertEqual(try Data(contentsOf: theirLocked.appendingPathComponent("file")), Data("keep".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: theirLocked.path)[.posixPermissions] as? Int, 0o555)
        XCTAssertEqual(UpdateStaging.make(linked, beside: installed).failure, .staging("mode"), "never staged through a linked ancestor")
        // A linked update-staging: nothing is done there, and what it points at keeps its contents and permissions.
        let elsewhere = scratch.appendingPathComponent("elsewhere")
        let victim = elsewhere.appendingPathComponent(UpdateStaging.prefix + "MNOPQR")
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        let locked = victim.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: locked.appendingPathComponent("file"))
        XCTAssertEqual(chmod(locked.path, 0o555), 0)
        XCTAssertEqual(chmod(elsewhere.path, 0o700), 0)
        XCTAssertEqual(chmod(victim.path, 0o700), 0)
        try FileManager.default.removeItem(at: root)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: elsewhere)
        XCTAssertNil(UpdateStaging.cleanUp(paths, now: Date().addingTimeInterval(3600)))
        XCTAssertEqual(try Data(contentsOf: locked.appendingPathComponent("file")), Data("keep".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: locked.path)[.posixPermissions] as? Int, 0o555)
        XCTAssertEqual(UpdateStaging.make(paths, beside: installed).failure, .staging("mode"), "never staged through a link")
        XCTAssertEqual(chmod(locked.path, 0o700), 0)
    }

    /// Round 3, finding 1: the system's tools take a path. Replacing update-staging by a link while the zip downloads
    /// stops the staging before anything runs on the path, and nothing is written where the link leads.
    func testAStagingFolderReplacedWhileStagingStopsItAndNothingIsWrittenElsewhere() async throws {
        let r = try release()
        let m = manifest(r)
        let world = UpdateCheckTests.World()
        world.artifacts[m.zip.url] = r.zip
        let (installer, base) = try installer(world)
        let elsewhere = scratch.appendingPathComponent("elsewhere")
        let moved = scratch.appendingPathComponent("moved-staging")
        let zipName = installer.policy.zipName(m.version)
        world.duringDownload = {
            // The staging folder's name, made just now; then a look-alike where the link will lead, holding a zip of that
            // name, so that a path-based unpacking there would find something to unpack.
            guard let name = (try? FileManager.default.contentsOfDirectory(atPath: base.path))?.first else { return }
            try? FileManager.default.createDirectory(at: elsewhere.appendingPathComponent(name), withIntermediateDirectories: true)
            try? r.zip.write(to: elsewhere.appendingPathComponent(name + "/" + zipName))
            try? FileManager.default.moveItem(at: base, to: moved)
            try? FileManager.default.createSymbolicLink(at: base, withDestinationURL: elsewhere)
        }
        let result = await installer.stage(m)
        XCTAssertEqual(result.failure?.why, .staging("moved"))
        XCTAssertNil(result.failure?.leftover, "the folder made was removed where it now is")
        XCTAssertEqual(leftovers(moved), [])
        let lookAlike = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).first)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.appendingPathComponent(lookAlike).path), [zipName],
                       "nothing downloaded, unpacked or removed there")
    }

    /// Our own folders and files stay usable by us, and owner-only, whatever the umask.
    func testStagingIsUsableWhateverTheUmask() throws {
        let installed = scratch.appendingPathComponent("Installed/Briglia.app")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        let support = paths
        let sinkFile = scratch.appendingPathComponent("umask.zip")
        let old = umask(0o777)
        let made = UpdateStaging.make(support, beside: installed)
        let sink = DownloadSink(file: sinkFile, limit: 5)
        umask(old)
        let staging = try made.get()
        func mode(_ url: URL) -> Int? { try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
        XCTAssertEqual(mode(UpdateStaging.root(support)), 0o700)
        XCTAssertEqual(mode(staging.folder), 0o700)
        XCTAssertEqual(mode(staging.folder.appendingPathComponent(UpdateStaging.lockName)), 0o600)
        XCTAssertNotNil(sink)
        XCTAssertEqual(mode(sinkFile), 0o600)
        sink?.abandon()
        staging.release()
        XCTAssertEqual(UpdateStaging.cleanUp(support), 0, "its leftover can be removed")
        XCTAssertEqual(leftovers(UpdateStaging.root(support)), [])
    }

    /// Round 3, finding 1: a staging folder is removed relative to the update-staging it was made in, and only while it
    /// is still that folder: replacing update-staging by another folder before the discard leaves the new one, and what
    /// is in it, as it is.
    func testDiscardRemovesOnlyTheFolderThatWasMade() throws {
        let installed = scratch.appendingPathComponent("Installed/Briglia.app")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        let staging = try UpdateStaging.make(paths, beside: installed).get()
        let root = UpdateStaging.root(paths)
        let moved = scratch.appendingPathComponent("moved-staging")
        try FileManager.default.moveItem(at: root, to: moved)
        // A new update-staging with an entry of the same name, holding something with narrow permissions.
        let impostor = root.appendingPathComponent(staging.name)
        let locked = impostor.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: locked.appendingPathComponent("file"))
        XCTAssertEqual(chmod(locked.path, 0o555), 0)
        XCTAssertTrue(staging.remove(), "the folder made is removed where it now is")
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.appendingPathComponent(staging.name).path))
        XCTAssertEqual(try Data(contentsOf: locked.appendingPathComponent("file")), Data("keep".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: locked.path)[.posixPermissions] as? Int, 0o555)
        staging.release()
        XCTAssertEqual(chmod(locked.path, 0o700), 0)
        // The entry replaced in its own update-staging by another folder of that name: left as it is.
        try FileManager.default.removeItem(at: root)
        let second = try UpdateStaging.make(paths, beside: installed).get()
        let original = second.folder
        try FileManager.default.moveItem(at: original, to: root.appendingPathComponent(UpdateStaging.prefix + "MOVED0"))
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: original.appendingPathComponent("file"))
        XCTAssertFalse(second.remove(), "not the folder that was made")
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("file")), Data("theirs".utf8))
        second.release()
    }

    /// Round 2, finding 3: a pipe where a small file of ours should be is refused at once, never waited on.
    func testSmallFilesAreReadWithoutWaitingOnAPipe() throws {
        let fifo = scratch.appendingPathComponent("notice.json")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let started = Date()
        XCTAssertEqual(JSONFile.read([String].self, at: fifo), .notKnown)
        let support = scratch.appendingPathComponent("records")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let records = HostPaths(support: support)
        XCTAssertEqual(mkfifo(records.updateRecords.path, 0o600), 0)
        XCTAssertEqual(UpdateRecordsFile.read(records), .unreadable)
        // Round 3, finding 2: beside a valid backup, the pipe is still not a copy, and nothing is written over either.
        var backup = UpdateRecords()
        backup.releaseFloor = 4
        let backupData = try JSONEncoder().encode(backup)
        try backupData.write(to: records.updateRecordsBackup)
        XCTAssertNil(UpdateRecordsFile(paths: records).update { $0.releaseFloor = 5 })
        var st = stat()
        XCTAssertEqual(lstat(records.updateRecords.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFIFO, "the pipe is left as it is")
        XCTAssertEqual(try Data(contentsOf: records.updateRecordsBackup), backupData, "the backup too")
        let staging = UpdateStaging.root(paths)
        XCTAssertEqual(mkdir(staging.path, 0o700), 0)
        let entry = staging.appendingPathComponent(UpdateStaging.prefix + "STUVWX")
        XCTAssertEqual(mkdir(entry.path, 0o700), 0)
        XCTAssertEqual(mkfifo(entry.appendingPathComponent(UpdateStaging.lockName).path, 0o600), 0)
        _ = UpdateStaging.cleanUp(paths)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    /// What `ditto` unpacks without write permission for its own folder is removed all the same.
    func testAReadOnlyFolderInsideAStagedCopyIsStillRemoved() async throws {
        let r = try release(version: "1.0.3") { app in
            let locked = app.appendingPathComponent("Contents/Resources/locked")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: locked.appendingPathComponent("file"))
            XCTAssertEqual(chmod(locked.path, 0o555), 0)
        }
        let m = manifest(r)
        let world = UpdateCheckTests.World()
        world.artifacts[m.zip.url] = r.zip
        let (installer, base) = try installer(world)
        let result = await installer.stage(m)
        XCTAssertEqual(result.failure?.why.code, "staged:version")
        XCTAssertNil(result.failure?.leftover)
        XCTAssertEqual(leftovers(base), [])
    }

    /// Round 4, finding 2: a folder its owner cannot read or enter (an app unpacked that way) is still removed, at once and
    /// by the cleanup after a relaunch.
    func testAnOwnerUnreadableFolderInAStagingIsRemovedNowAndAfterARelaunch() throws {
        let installed = scratch.appendingPathComponent("Installed/Briglia.app")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        func lockedTree(_ staging: UpdateStaging) throws {
            let app = staging.folder.appendingPathComponent("unpacked/Briglia.app")
            let inner = app.appendingPathComponent("locked")
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: inner.appendingPathComponent("file"))
            XCTAssertEqual(chmod(inner.path, 0), 0)
            XCTAssertEqual(chmod(app.path, 0), 0)
        }
        let now = try UpdateStaging.make(paths, beside: installed).get()
        try lockedTree(now)
        XCTAssertTrue(now.remove(), "removed at once")
        now.release()
        XCTAssertEqual(leftovers(UpdateStaging.root(paths)), [])
        let later = try UpdateStaging.make(paths, beside: installed).get()
        try lockedTree(later)
        later.release()
        XCTAssertEqual(UpdateStaging.cleanUp(paths), 0, "removed by the next cleanup")
        XCTAssertEqual(leftovers(UpdateStaging.root(paths)), [])
    }

    /// Round 4, finding 3: a listing that ends with an error is no listing, so a partial one never passes for "exactly
    /// the one app bundle".
    func testAListingThatEndsInAnErrorIsNoListing() async throws {
        func failingAfter(_ wanted: String) -> (UnsafeMutablePointer<DIR>) -> UnsafeMutablePointer<dirent>? {
            var seen = false
            return { dir in
                if seen { seen = false; errno = EIO; return nil }
                let entry = readdir(dir)
                if let entry {
                    let name = withUnsafePointer(to: entry.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
                    }
                    if name == wanted { seen = true }
                }
                return entry
            }
        }
        defer { UpdateStaging.readEntry = { readdir($0) } }
        let folder = scratch.appendingPathComponent("listing")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("a"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("b"), withIntermediateDirectories: true)
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        XCTAssertEqual(Set(UpdateStaging.names(in: fd) ?? []), ["a", "b"])
        UpdateStaging.readEntry = failingAfter("a")
        XCTAssertNil(UpdateStaging.names(in: fd))
        // In a staging: the listing fails right after Briglia.app, and the staging is refused.
        let r = try release()
        let m = manifest(r)
        let world = UpdateCheckTests.World()
        world.artifacts[m.zip.url] = r.zip
        let (installer, base) = try installer(world)
        UpdateStaging.readEntry = failingAfter("Briglia.app")
        let result = await installer.stage(m)
        UpdateStaging.readEntry = { readdir($0) }
        XCTAssertEqual(result.failure?.why, .unpack("contents"))
        // The failed removal may have taken the lock file first: the folder is then left for the five-minute rule.
        XCTAssertEqual(UpdateStaging.cleanUp(paths, now: Date().addingTimeInterval(3600)), 0)
        XCTAssertEqual(leftovers(base), [])
    }

    func testAFailedCheckOfTheStagedCopyLeavesNothing() async throws {
        let r = try release(version: "1.0.3")
        let m = manifest(r)
        let world = UpdateCheckTests.World()
        world.artifacts[m.zip.url] = r.zip
        let (installer, base) = try installer(world)
        let result = await installer.stage(m)
        XCTAssertEqual(result.failure?.why.code, "staged:version")
        XCTAssertEqual(leftovers(base), [])
    }

    // MARK: the staged copy's checks

    func testTheStagedChecksRefuseEachWrongThing() throws {
        let tools = UpdateTools.system
        let good = try release()
        let m = manifest(good)
        XCTAssertNil(UpdateStagedCheck.check(app: good.app, manifest: m, policy: policy(), runningBundleVersion: 100, tools: tools))
        func failure(_ r: Release, _ m: AppManifest, policy p: UpdatePolicy? = nil, running: Int = 100) -> String? {
            UpdateStagedCheck.check(app: r.app, manifest: m, policy: p ?? policy(), runningBundleVersion: running, tools: tools)
        }
        let otherID = try release(bundleID: "com.example.other")
        XCTAssertEqual(failure(otherID, manifest(otherID)), "bundle_id")
        XCTAssertEqual(failure(good, manifest(good, version: "1.0.3")), "version")
        XCTAssertEqual(failure(good, m, running: 200), "bundle_version", "not above the running build")
        let words = try release(bundleVersion: "2a")
        XCTAssertEqual(failure(words, manifest(words)), "bundle_version")
        let unreadable = try release { app in
            try Data("<!-- -->".utf8).write(to: app.appendingPathComponent("Contents/Info.plist"), options: .atomic)
        }
        XCTAssertEqual(failure(unreadable, manifest(unreadable)), "info")
        // Round 1, finding 4: the Info.plist is read through no link, never waits, and is bounded.
        let linkedPlist = try release { app in
            let plist = app.appendingPathComponent("Contents/Info.plist")
            let elsewhere = app.deletingLastPathComponent().appendingPathComponent("Info.plist")
            try FileManager.default.moveItem(at: plist, to: elsewhere)
            try FileManager.default.createSymbolicLink(at: plist, withDestinationURL: elsewhere)
        }
        XCTAssertEqual(failure(linkedPlist, manifest(linkedPlist)), "info")
        let linkedContents = try release { app in
            let contents = app.appendingPathComponent("Contents")
            let elsewhere = app.deletingLastPathComponent().appendingPathComponent("Contents")
            try FileManager.default.moveItem(at: contents, to: elsewhere)
            try FileManager.default.createSymbolicLink(at: contents, withDestinationURL: elsewhere)
        }
        XCTAssertEqual(failure(linkedContents, manifest(linkedContents)), "info")
        let fifo = try release(zipped: false) { app in
            let plist = app.appendingPathComponent("Contents/Info.plist")
            try FileManager.default.removeItem(at: plist)
            XCTAssertEqual(mkfifo(plist.path, 0o600), 0)
        }
        XCTAssertEqual(failure(fifo, manifest(fifo)), "info", "a pipe is not waited on")
        let oversize = try release { app in
            let info: [String: Any] = ["CFBundleIdentifier": Self.appID, "CFBundleExecutable": "Briglia", "CFBundleShortVersionString": "1.0.2",
                                       "CFBundleVersion": "200", "Padding": String(repeating: "x", count: UpdateStagedCheck.maxInfoBytes)]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        }
        XCTAssertEqual(failure(oversize, manifest(oversize)), "info")
        let added = try release { app in
            // A file put inside the sealed bundle after signing.
            try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
            try Data("added".utf8).write(to: app.appendingPathComponent("Contents/Resources/added.txt"))
        }
        XCTAssertEqual(failure(added, manifest(added)), "codesign")
        XCTAssertEqual(failure(good, m, policy: policy(appRequirement: "identifier \"com.example.other\"")), "requirement_app")
        XCTAssertEqual(failure(good, m, policy: policy(starterRequirement: "identifier \"com.example.other.host\"")), "requirement_starter")
        XCTAssertEqual(failure(good, manifest(good, appCDHash: String(repeating: "0", count: 40))), "cdhash_app")
        XCTAssertEqual(failure(good, manifest(good, starterCDHash: String(repeating: "0", count: 40))), "cdhash_starter")
        // The release requirement (Developer ID, this team): an ad hoc signature never satisfies it.
        XCTAssertEqual(failure(good, m, policy: policy(appRequirement: UpdatePolicy.developerIDRequirement(identifier: Self.appID, teamID: "D3NH2BPWCU"))),
                       "requirement_app")
    }

    /// spctl's `--raw` verdict, as it prints it.
    static func assessment(verdict: Bool, source: String, originator: String = "Developer ID Application: Perma Evidence SA (D3NH2BPWCU)") -> String {
        let plist: [String: Any] = ["assessment:verdict": verdict, "assessment:originator": originator,
                                    "assessment:authority": ["assessment:authority:source": source, "assessment:authority:flags": 2]]
        return String(decoding: try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0), as: UTF8.self)
    }

    /// Round 1, finding 5: notarization is spctl's structured verdict, its source exactly "Notarized Developer ID".
    func testNotarizationIsWhatSpctlSaysOfTheApp() throws {
        let good = try release()
        let m = manifest(good)
        func with(_ status: Int32, _ output: String) -> String? {
            let tools = UpdateTools { program, arguments, limit in
                guard program == "/usr/sbin/spctl" else { return UpdateTools.system.run(program, arguments, limit) }
                guard arguments == ["--assess", "--type", "execute", "--raw", good.app.path] else { return (2, "", "usage") }
                return (status, output, "")
            }
            return UpdateStagedCheck.check(app: good.app, manifest: m, policy: policy(requireNotarization: true), runningBundleVersion: 100, tools: tools)
        }
        XCTAssertNil(with(0, Self.assessment(verdict: true, source: "Notarized Developer ID")))
        XCTAssertEqual(with(0, Self.assessment(verdict: true, source: "Developer ID")), "notarization", "signed but not notarized")
        XCTAssertEqual(with(0, Self.assessment(verdict: true, source: "Developer ID", originator: "source=Notarized Developer ID")), "notarization",
                       "the words elsewhere in the answer count for nothing")
        XCTAssertEqual(with(0, Self.assessment(verdict: false, source: "Notarized Developer ID")), "notarization", "rejected")
        XCTAssertEqual(with(3, Self.assessment(verdict: true, source: "Notarized Developer ID")), "notarization", "spctl's own refusal")
        XCTAssertEqual(with(0, "\(good.app.path): accepted\nsource=Notarized Developer ID\n"), "notarization", "not its structured answer")
        XCTAssertEqual(with(-1, ""), "notarization", "spctl did not answer in time")
    }

    // MARK: the pieces

    func testTheToolsKeepBothStreamsAndEndAProgramThatRunsTooLong() throws {
        let r = UpdateTools.system.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"], 10)
        XCTAssertEqual(r.status, 3)
        XCTAssertEqual(r.output, "out\n")
        XCTAssertEqual(r.errors, "err\n")
        let started = Date()
        XCTAssertEqual(UpdateTools.system.run("/bin/sleep", ["30"], 0.5).status, -1)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertEqual(UpdateTools.system.run("/nonexistent/program", [], 5).status, -1)
        // Round 1, finding 2: a program that closes its output and goes on is ended by its own deadline all the same.
        let pidFile = scratch.appendingPathComponent("pid")
        let quiet = Date()
        let closed = UpdateTools.system.run("/bin/sh", ["-c", "echo $$ > '\(pidFile.path)'; exec >&- 2>&-; exec /bin/sleep 30"], 0.5)
        XCTAssertEqual(closed.status, -1)
        XCTAssertLessThan(Date().timeIntervalSince(quiet), 10)
        let pid = try XCTUnwrap(Int32(String(decoding: try Data(contentsOf: pidFile), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let alive = kill(pid, 0) == 0
        if alive { kill(pid, SIGKILL) }
        XCTAssertFalse(alive, "the program was ended")
    }

    func testTheDownloadSinkKeepsWithinItsLimitAndHashes() throws {
        let file = scratch.appendingPathComponent("artifact.zip")
        let sink = try XCTUnwrap(DownloadSink(file: file, limit: 5))
        XCTAssertTrue(sink.append(Data("hello".utf8)))
        XCTAssertFalse(sink.append(0x21), "one byte over the limit")
        sink.abandon()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let again = try XCTUnwrap(DownloadSink(file: file, limit: 5))
        XCTAssertTrue(again.append(Data("hello".utf8)))
        let done = try XCTUnwrap(again.finish())
        XCTAssertEqual(done, UpdateDownload(bytes: 5, sha256: Data("hello".utf8).sha256Hex))
        XCTAssertEqual(try Data(contentsOf: file), Data("hello".utf8))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertNil(DownloadSink(file: file, limit: 5), "never over a file that is already there")
        let link = scratch.appendingPathComponent("link.zip")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: scratch.appendingPathComponent("elsewhere"))
        XCTAssertNil(DownloadSink(file: link, limit: 5), "never through a link")
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.appendingPathComponent("elsewhere").path))
    }

    func testTheReleaseRequirementIsTheDeveloperIDOfThisTeam() {
        XCTAssertEqual(UpdatePolicy.developerIDRequirement(identifier: "com.permaevidence.briglia.mac", teamID: "D3NH2BPWCU"),
                       "identifier \"com.permaevidence.briglia.mac\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and "
                       + "certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"D3NH2BPWCU\"")
        let release = UpdatePolicy.release
        XCTAssertTrue(release.requireNotarization)
        XCTAssertEqual(release.appRequirement, UpdatePolicy.developerIDRequirement(identifier: Flavor.bundleID, teamID: Flavor.teamID))
        XCTAssertEqual(release.starterRequirement, UpdatePolicy.developerIDRequirement(identifier: Flavor.hostLabel, teamID: Flavor.teamID))
        XCTAssertEqual(release.appBundleName, "Briglia.app")
    }
}

extension Result {
    var failure: Failure? {
        if case .failure(let f) = self { return f }
        return nil
    }
}
