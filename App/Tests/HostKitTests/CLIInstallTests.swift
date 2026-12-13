import CryptoKit
import Darwin
import XCTest
@testable import HostKit

/// Beta B design §3.1–§3.5 and §18 N1–N3: the app's own install of the CLI. Everything happens under a scratch home
/// folder; the "CLI" is a small shell script with a bundle beside it, packed with the system's `tar` and served by the
/// test; releases are signed with a test key under a test policy. No Briglia binary runs and nothing leaves the Mac.
final class CLIInstallTests: XCTestCase {
    var scratch: URL!
    var home: URL!
    var paths: HostPaths!
    let key = Curve25519.Signing.PrivateKey()
    static let keyID = "test-release-key-1"
    static let channel = "briglia-cli-test"
    static let prefix = "https://example.test/briglia-cli/releases/download/v{version}/"
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        let real = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        scratch = URL(fileURLWithPath: String(cString: real)).appendingPathComponent("briglia-cli-install-\(UUID().uuidString)")
        free(real)
        home = scratch.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        paths = HostPaths(support: scratch.appendingPathComponent("support/host"))
        try FileManager.default.createDirectory(at: paths.support, withIntermediateDirectories: true)
        let folder = scratch!
        addTeardownBlock { Self.removeAll(folder) }
    }

    static func removeAll(_ url: URL) {
        if let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) {
            for case let item as URL in walker {
                var st = stat()
                if lstat(item.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR { chmod(item.path, 0o700) }
            }
        }
        chmod(url.path, 0o700)
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: releases made by the tests

    var policy: ReleasePolicy {
        ReleasePolicy(keys: [ReleaseKey(keyId: Self.keyID, publicKeyHex: key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined())!],
                      channel: Self.channel, artifactURLPrefix: Self.prefix)
    }

    struct Release {
        var archive: Data
        var version: String
        var sequence: Int
        var url: URL
        var sha256: String { SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined() }
    }

    /// A CLI archive: `briglia` (a script answering `--version` and `bundle-check`), its bundle and the licence.
    func release(version: String = "0.2.80", reports: String? = nil, sequence: Int = 140, bundleCheck: Int = 0,
                 extra: ((URL) throws -> Void)? = nil) throws -> Release {
        let folder = scratch.appendingPathComponent("pack-\(UUID().uuidString)")
        let bundle = folder.appendingPathComponent(CLIPaths.bundleName)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("BundledSkills"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("MCPBundles/playwright"), withIntermediateDirectories: true)
        try Data("skill".utf8).write(to: bundle.appendingPathComponent("BundledSkills/skill.md"))
        try Data("{}".utf8).write(to: bundle.appendingPathComponent("MCPBundles/playwright/package.json"))
        try Data("licence".utf8).write(to: folder.appendingPathComponent("LICENSE"))
        try Data("notices".utf8).write(to: folder.appendingPathComponent("THIRD_PARTY_NOTICES.md"))
        let script = """
        #!/bin/sh
        case "$1" in
          --version) echo "\(reports ?? version)" ;;
          bundle-check) d=$(dirname "$0"); [ -d "$d/\(CLIPaths.bundleName)/BundledSkills" ] || exit 1; exit \(bundleCheck) ;;
          *) exit 2 ;;
        esac
        """
        try Data(script.utf8).write(to: folder.appendingPathComponent("briglia"))
        XCTAssertEqual(chmod(folder.appendingPathComponent("briglia").path, 0o755), 0)
        try extra?(folder)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        let out = scratch.appendingPathComponent("archive-\(UUID().uuidString).tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-c", "-z", "-f", out.path, "-C", folder.path] + names
        tar.environment = ["COPYFILE_DISABLE": "1", "PATH": "/usr/bin:/bin"]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)
        let url = URL(string: Self.prefix.replacingOccurrences(of: "{version}", with: version) + "briglia-macos-arm64.tar.gz")!
        return Release(archive: try Data(contentsOf: out), version: version, sequence: sequence, url: url)
    }

    /// The signed envelope naming `r` (or other values, for the refusals).
    func envelope(_ r: Release, sha256: String? = nil, size: Int? = nil, platform: String = "macos-arm64", signer: Curve25519.Signing.PrivateKey? = nil,
                  channel: String = channel, version: String? = nil) throws -> Data {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let payload: [String: Any] = [
            "channel": channel, "schema": 1, "sequence": r.sequence, "version": version ?? r.version,
            "published": iso.string(from: Self.now.addingTimeInterval(-3600)), "expires": iso.string(from: Self.now.addingTimeInterval(180 * 86400)),
            "platforms": [platform: ["url": r.url.absoluteString, "sha256": sha256 ?? r.sha256, "size": size ?? r.archive.count]],
        ]
        let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let signature = try (signer ?? key).signature(for: ReleaseSigning.domainInput(channel: channel, keyId: Self.keyID, payload: bytes))
        let env: [String: Any] = ["format": "ada-release-envelope-v1", "channel": channel, "keyId": Self.keyID,
                                  "payload": bytes.base64EncodedString(), "signature": signature.base64EncodedString()]
        return try JSONSerialization.data(withJSONObject: env, options: [.sortedKeys])
    }

    final class Served: @unchecked Sendable {
        var envelope = Data()
        /// Each release's own signed manifest, by version (the evidence of §18 N2).
        var versionEnvelopes: [String: Data] = [:]
        var archives: [URL: Data] = [:]
        var processes: [String] = []
        var downloads = 0
        /// Runs when a download starts (a test changes the Mac under it).
        var duringDownload: (() -> Void)?
        /// Runs when the manifest is fetched.
        var duringManifest: (() -> Void)?
        var stopAt: Set<String> = []
    }

    func installer(_ served: Served, lockWait: TimeInterval = 0.3) -> CLIInstaller {
        CLIInstaller(world: .init(
            home: home, paths: paths, policy: policy, compiledFloor: CLIRelease.compiledFloor, minimumVersion: CLIRelease.minimumVersion,
            fetchEnvelope: { served.duringManifest?(); return served.envelope },
            fetchVersionEnvelope: { version in
                guard let data = served.versionEnvelopes[version] else { throw URLError(.fileDoesNotExist) }
                return data
            },
            download: { url, size in
                served.downloads += 1
                served.duringDownload?()
                guard let data = served.archives[url] else { throw URLError(.fileDoesNotExist) }
                guard Int64(data.count) <= size else { throw URLError(.dataLengthExceedsMaximum) }
                return data
            },
            tools: .system, processes: { served.processes }, settle: 0, lockWait: lockWait, now: { Self.now },
            stopAt: { served.stopAt.contains($0) }))
    }

    func served(_ r: Release) throws -> Served {
        let s = Served()
        s.envelope = try envelope(r)
        s.versionEnvelopes[r.version] = s.envelope
        s.archives[r.url] = r.archive
        return s
    }

    var bin: URL { home.appendingPathComponent(".local/bin") }
    var dataRoot: URL { home.appendingPathComponent(".local/share/briglia") }

    func journal() -> InstallJournal? {
        if case .value(let j) = InstallJournalFile.read(paths) { return j }
        return nil
    }

    func names(_ url: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted() }

    /// What is in ~/.local/bin besides the (free) placement lock file.
    var placed: [String] { names(bin).filter { $0 != InstallPlacementLock.fileName } }

    func floor() -> ReleaseTrustStore.Floor { ReleaseTrustStore.floor(at: CLIPaths.trustFile(home: home), for: policy.trustDomain) }

    /// The install as it should end: the CLI placed, the floor stored, the staging gone, the journal complete.
    func assertInstalled(_ r: Release, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(names(bin), [CLIPaths.binaryName, CLIPaths.bundleName, InstallPlacementLock.fileName].sorted(), file: file, line: line)
        let mode = try FileManager.default.attributesOfItem(atPath: bin.appendingPathComponent("briglia").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o755, file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bin.appendingPathComponent(CLIPaths.bundleName + "/BundledSkills/skill.md").path),
                      file: file, line: line)
        XCTAssertEqual(floor(), .value(r.sequence), file: file, line: line)
        XCTAssertEqual(Set(names(dataRoot)), CLIPaths.trustStoreNames, file: file, line: line)
        let j = try XCTUnwrap(journal(), file: file, line: line)
        XCTAssertEqual(j.phase, .complete, file: file, line: line)
        XCTAssertEqual(j.release?.version, r.version, file: file, line: line)
    }

    // MARK: §3.3

    func testACleanMacGetsTheCLIPlacedAndTheJournalCompleted() async throws {
        let r = try release()
        let s = try served(r)
        var steps: [CLIInstallStep] = []
        let lock = NSLock()
        let outcome = await installer(s).run { step in lock.lock(); steps.append(step); lock.unlock() }
        XCTAssertEqual(outcome, .installed(version: "0.2.80", sequence: 140))
        try assertInstalled(r)
        XCTAssertEqual(steps.first, .downloading)
        XCTAssertTrue(steps.contains(.checking) && steps.contains(.installing))
        // A complete install of ours is not a trace for the next look, and the clean check sees the CLI now.
        XCTAssertNotEqual(CleanCheck.look(home: home, processes: { [] }), .clean)
        XCTAssertEqual(CleanCheck.look(home: home, ours: journal()!.owned(home: home), processes: { [] }), .clean)
    }

    func testTheFloorIsStoredAtAcceptanceBeforeTheDownload() async throws {
        let r = try release()
        let s = try served(r)
        var floorAtDownload: ReleaseTrustStore.Floor?
        s.duringDownload = { floorAtDownload = self.floor() }
        _ = await installer(s).run()
        XCTAssertEqual(floorAtDownload, .value(140))
    }

    func testAReleaseBelowTheFloorIsRefused() async throws {
        // The compiled floor: a release numbered below it is never installed (negative control for the embedded floor).
        let old = try release(sequence: CLIRelease.compiledFloor - 1)
        let outcome = await installer(try served(old)).run()
        XCTAssertEqual(outcome, .failed("rollback"))
        XCTAssertEqual(placed, [], "nothing staged or placed")
        // The stored floor: an earlier acceptance of 150 refuses 149.
        let first = try release(sequence: 150)
        let s = try served(first)
        s.archives = [:]
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("download")) }
        XCTAssertEqual(floor(), .value(150))
        let lower = try release(sequence: 149)
        do { let got = await installer(try served(lower)).run(); XCTAssertEqual(got, .failed("rollback")) }
    }

    func testAnUnreadableFloorStops() async throws {
        let r = try release()
        let s = try served(r)
        s.archives = [:]
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("download")) }
        XCTAssertEqual(chmod(CLIPaths.trustFile(home: home).path, 0), 0)
        defer { chmod(CLIPaths.trustFile(home: home).path, 0o600) }
        do { let got = await installer(try served(r)).run(); XCTAssertEqual(got, .failed("floor_unreadable")) }
        XCTAssertEqual(placed, [], "nothing staged or placed")
    }

    func testAManifestThatIsNotTheSignedOneIsRefused() async throws {
        let r = try release()
        let s = try served(r)
        s.envelope = try envelope(r, signer: Curve25519.Signing.PrivateKey())
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("manifest_invalid")) }
        s.envelope = try envelope(r, platform: "linux-arm64")
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("no_platform")) }
        let older = try release(version: "0.2.79")
        s.envelope = try envelope(older)
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("too_old")) }
        XCTAssertEqual(placed, [])
        XCTAssertEqual(floor(), .absent, "nothing accepted")
    }

    func testADownloadThatIsNotTheSignedOneStopsAndLeavesNoStaging() async throws {
        let r = try release()
        let s = try served(r)
        s.archives[r.url] = r.archive + Data([0])
        s.envelope = try envelope(r, size: r.archive.count + 1)
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("sha256")) }
        XCTAssertEqual(placed, [], "the staging folder removed")
        XCTAssertEqual(journal()?.phase, .accepted, "a retry fetches the manifest again")
        // The retry, with the right archive, installs.
        do { let got = await installer(try served(r)).run(); XCTAssertEqual(got, .installed(version: "0.2.80", sequence: 140)) }
    }

    func testAnArchiveWithAnythingElseIsRefused() async throws {
        let extraFile = try release { try Data("x".utf8).write(to: $0.appendingPathComponent("evil.sh")) }
        do { let got = await installer(try served(extraFile)).run(); XCTAssertEqual(got, .failed("entries")) }
        XCTAssertEqual(placed, [])
        let link = try release {
            try FileManager.default.createSymbolicLink(atPath: $0.appendingPathComponent(CLIPaths.bundleName + "/escape").path, withDestinationPath: "/etc")
        }
        do { let got = await installer(try served(link)).run(); XCTAssertEqual(got, .failed("entries")) }
        XCTAssertEqual(placed, [])
        XCTAssertNil(CLIInstaller.validEntries("briglia\n../x\n\(CLIPaths.bundleName)/\n"))
        XCTAssertNil(CLIInstaller.validEntries("/briglia\n\(CLIPaths.bundleName)/\n"))
        XCTAssertNil(CLIInstaller.validEntries("briglia/\n\(CLIPaths.bundleName)/\n"), "briglia must be a file")
        XCTAssertNil(CLIInstaller.validEntries("\(CLIPaths.bundleName)/\n"), "no briglia")
        XCTAssertNotNil(CLIInstaller.validEntries("./briglia\n./\(CLIPaths.bundleName)/\n./\(CLIPaths.bundleName)/a\nLICENSE\nTHIRD_PARTY_NOTICES.md\n"))
    }

    func testTheStagedCLIMustCheckItsBundleAndNameTheManifestsVersion() async throws {
        let wrong = try release(reports: "0.2.81")
        do { let got = await installer(try served(wrong)).run(); XCTAssertEqual(got, .failed("version")) }
        XCTAssertEqual(placed, [])
        let broken = try release(bundleCheck: 1)
        do { let got = await installer(try served(broken)).run(); XCTAssertEqual(got, .failed("bundle_check")) }
        XCTAssertEqual(placed, [])
    }

    func testALiveWriterHoldingTheLockMakesTheAppWait() async throws {
        let r = try release()
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        var lock = try XCTUnwrap(try InstallPlacementLock.acquire(in: bin, timeout: 1))
        do { let got = await installer(try served(r)).run(); XCTAssertEqual(got, .writerBusy) }
        XCTAssertEqual(journal()?.phase, .checked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bin.appendingPathComponent("briglia").path), "nothing placed")
        lock.release()
        lock = try XCTUnwrap(try InstallPlacementLock.acquire(in: bin, timeout: 1))
        lock.release()
        do { let got = await installer(try served(r)).run(); XCTAssertEqual(got, .installed(version: "0.2.80", sequence: 140)) }
        try assertInstalled(r)
    }

    func testTheBundleIsPlacedBeforeTheBinary() async throws {
        let s = try served(try release())
        s.stopAt = ["placed:\(CLIPaths.bundleName)"]
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("stopped")) }
        XCTAssertEqual(placed.filter { !$0.hasPrefix(".briglia-staging-") }, [CLIPaths.bundleName], "the bundle alone")
    }

    /// The renames and the checks of what was placed happen while the placement lock is held; it is released once
    /// "placed" is journaled, before the settling time (§3.3).
    func testThePlacementHappensUnderTheLock() async throws {
        let s = try served(try release())
        var free: [String: Bool] = [:]
        var world = installer(s).world
        world.stopAt = { point in
            guard point.hasPrefix("plac") || point == "settling" else { return false }
            var other: InstallPlacementLock?
            do { other = try InstallPlacementLock.acquire(in: self.bin, timeout: 0) } catch {}
            free[point] = other != nil
            other?.release()
            return false
        }
        do { let got = await CLIInstaller(world: world).run(); XCTAssertEqual(got, .installed(version: "0.2.80", sequence: 140)) }
        XCTAssertEqual(free, ["placing": false, "placed:\(CLIPaths.bundleName)": false, "placed:\(CLIPaths.binaryName)": false, "placed": false,
                              "settling": true])
    }

    /// A writer that places a binary between our last look and our rename is never written over (§18 N2).
    func testALateWriterIsNeverWrittenOver() async throws {
        let s = try served(try release())
        let theirs = bin.appendingPathComponent(CLIPaths.binaryName)
        var world = installer(s).world
        world.stopAt = { point in
            // After the last look, right before the rename.
            if point == "renaming:\(CLIPaths.binaryName)" { try? Data("theirs".utf8).write(to: theirs) }
            return false
        }
        guard case .interference = await CLIInstaller(world: world).run() else { return XCTFail("not stopped") }
        XCTAssertEqual(try Data(contentsOf: theirs), Data("theirs".utf8))
    }

    // MARK: §3.5 and §18 N2–N3

    func testRepairAfterTheMinimumRisesNeverFinishesTheOldRelease() async throws {
        let old = try release(version: "0.2.79", sequence: 135)
        let current = try release(version: "0.2.80", sequence: 136)
        for point in ["staged", "checked", "placing", "placed:\(CLIPaths.bundleName)", "placed:\(CLIPaths.binaryName)", "placed"] {
            Self.removeAll(home)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            JSONFile.remove(InstallJournalFile.url(paths))
            let first = try served(old)
            first.stopAt = [point]
            var previous = installer(first).world
            previous.minimumVersion = old.version
            let interrupted = await CLIInstaller(world: previous).run()
            XCTAssertEqual(interrupted, .failed("stopped"), point)
            XCTAssertEqual(journal()?.release?.version, old.version)
            XCTAssertEqual(floor(), .value(old.sequence))

            let staging = try XCTUnwrap(journal()?.stagingName)
            let before = placed.filter { $0 != staging }
            let next = try served(current)
            var repair = installer(next).world
            repair.tools = ToolRun { job in
                XCTAssertGreaterThan(next.downloads, 0, "the old staged CLI must never run during repair")
                return ToolRun.system.run(job)
            }
            let result = await CLIInstaller(world: repair).run()
            if before.isEmpty {
                XCTAssertEqual(result, .installed(version: current.version, sequence: current.sequence), point)
                XCTAssertEqual(next.downloads, 1)
                try assertInstalled(current)
            } else {
                guard case .interference = result else { return XCTFail("finished a stale placement at \(point): \(result)") }
                XCTAssertEqual(placed, before, point)
                XCTAssertEqual(next.downloads, 0)
                XCTAssertEqual(floor(), .value(old.sequence))
                XCTAssertNotNil(journal()?.abandoned)
                XCTAssertNil(journal()?.completed)
                XCTAssertEqual(CLIInstaller.toolsOwed(paths, home: home), .absent)
            }
        }
    }

    /// Killed after every step, then run again: it finishes, or starts again from the manifest.
    func testKilledAfterEveryStepItFinishesOrStartsAgain() async throws {
        let r = try release()
        // ("unpacked", inside the unpacking, leaves what it cannot show is ours: testAnInterruptionInsideTheUnpacking….)
        // ("made", between making the staging folder and journaling its identity, leaves a folder nothing shows is ours:
        // testAStagingFolderWhoseIdentityWasNotRecordedStays.)
        for point in ["trustIntent", "storing", "stored", "accepted", "staging", "archive", "listed", "staged", "checked", "placing",
                      "placed:\(CLIPaths.bundleName)", "placed:\(CLIPaths.binaryName)", "placed"] {
            Self.removeAll(home)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            JSONFile.remove(InstallJournalFile.url(paths))
            let s = try served(r)
            s.stopAt = [point]
            do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("stopped"), point) }
            s.stopAt = []
            do { let got = await installer(s).run(); XCTAssertEqual(got, .installed(version: "0.2.80", sequence: 140), point) }
            try assertInstalled(r)
        }
    }

    func testForeignFilesAppearingMidwayStopItAndOnlyOurStagingIsRemoved() async throws {
        let r = try release()
        let s = try served(r)
        let foreign = home.appendingPathComponent(".config/briglia")
        s.duringDownload = { try? FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true) }
        guard case .interference(let found) = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertEqual(found, [foreign.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreign.path), "the other writer's left alone")
        XCTAssertEqual(placed, [], "our staging removed, nothing placed")
        XCTAssertEqual(floor(), .value(140), "the trust store kept")
        XCTAssertNotNil(journal()?.abandoned)
        // A later run starts afresh, and only on a clean Mac.
        guard case .notClean = await installer(try served(r)).run() else { return XCTFail("installed beside a trace") }
    }

    func testABinaryPlacedByAnotherWriterIsNeverWrittenOver() async throws {
        let r = try release()
        let s = try served(r)
        s.stopAt = ["placing"]
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("stopped")) }
        try Data("theirs".utf8).write(to: bin.appendingPathComponent("briglia"))
        s.stopAt = []
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertEqual(try Data(contentsOf: bin.appendingPathComponent("briglia")), Data("theirs".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bin.appendingPathComponent(CLIPaths.bundleName).path), "ours not placed beside it")
    }

    func testAnInPlaceChangeToTheStagedFilesStopsIt() async throws {
        let r = try release()
        let s = try served(r)
        s.stopAt = ["staged"]
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("stopped")) }
        let j = try XCTUnwrap(journal())
        let skill = bin.appendingPathComponent(j.stagingName + "/unpacked/" + CLIPaths.bundleName + "/BundledSkills/skill.md")
        try Data("changed".utf8).write(to: skill)
        s.stopAt = []
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: bin.appendingPathComponent("briglia").path), "nothing placed")
    }

    func testAForeignChildInOurStagingIsLeftUntouched() async throws {
        let r = try release()
        let s = try served(r)
        s.stopAt = ["listed"]
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("stopped")) }
        let j = try XCTUnwrap(journal())
        let theirs = bin.appendingPathComponent(j.stagingName + "/theirs.txt")
        try Data("theirs".utf8).write(to: theirs)
        // Resumed inside the unpacking: our staging removed entry by entry, what is not ours stays, and the install
        // stops there (§3.5).
        s.stopAt = []
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertEqual(try Data(contentsOf: theirs), Data("theirs".utf8))
        XCTAssertEqual(names(bin.appendingPathComponent(j.stagingName)), ["theirs.txt"])
    }

    /// Interrupted inside the unpacking: nothing the unpack made was recorded yet, so nothing shows it is ours. It is left
    /// where it is, and the install stops at the friendly screen (B2a round 2, finding 1).
    func testAnInterruptionInsideTheUnpackingLeavesWhatItCannotShowIsOurs() async throws {
        let r = try release()
        let s = try served(r)
        s.stopAt = ["unpacked"]
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("stopped")) }
        XCTAssertEqual(journal()?.phase, .listed)
        let j = try XCTUnwrap(journal())
        let licence = bin.appendingPathComponent(j.stagingName + "/unpacked/LICENSE")
        // A restore puts another file of the user's at a listed name.
        try FileManager.default.removeItem(at: licence)
        try Data("restored".utf8).write(to: licence)
        s.stopAt = []
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertEqual(try Data(contentsOf: licence), Data("restored".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bin.appendingPathComponent(j.stagingName + "/unpacked/briglia").path),
                      "what the unpack made is left too: nothing shows it is ours")
        XCTAssertFalse(FileManager.default.fileExists(atPath: bin.appendingPathComponent(j.stagingName + "/" + InstallJournal.archiveName).path),
                       "the archive, recorded before its first byte, is removed")
    }

    func testAHigherFloorAfterTheBundleRenameStopsThePlacement() async throws {
        let r = try release()
        let s = try served(r)
        s.stopAt = ["placed:\(CLIPaths.bundleName)"]
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("stopped")) }
        let again = installer(s)
        XCTAssertEqual(try again.trustStore(expected: journal()?.dataRoot).store(999, domain: policy.trustDomain), 999)
        s.stopAt = []
        guard case .interference = await again.run() else { return XCTFail("placed below the floor") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: bin.appendingPathComponent("briglia").path), "the binary not placed")
    }

    /// §18 N3: stopped after the trust store was made but before the journal knew its identity: still ours.
    func testATrustStoreMadeJustBeforeTheAppStoppedIsOurs() async throws {
        let r = try release()
        let s = try served(r)
        s.stopAt = ["stored"]
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("stopped")) }
        XCTAssertNil(journal()?.dataRoot)
        s.stopAt = []
        do { let got = await installer(s).run(); XCTAssertEqual(got, .installed(version: "0.2.80", sequence: 140)) }
        // But a data root holding anything else is not ours.
        try FileManager.default.removeItem(at: InstallJournalFile.url(paths))
        Self.removeAll(home)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        s.stopAt = ["stored"]
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("stopped")) }
        try Data("x".utf8).write(to: dataRoot.appendingPathComponent("conversation.json"))
        s.stopAt = []
        guard case .interference(let found) = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertEqual(found, [dataRoot.path])
    }

    // MARK: §3.1 and §18 N1

    /// §3.1 and N1's places, listed here on their own (not read back from `CleanCheck.places`, so dropping one there is
    /// caught here).
    var traces: [String] {
        [".local/bin/briglia", ".local/bin/briglia-cli_briglia.bundle", ".local/share/briglia", ".config/briglia",
         ".local/share/briglia-shared", ".local/bin/ada", ".local/bin/ada-cli_ada.bundle", ".local/bin/.ada-upgrade-staged-bin",
         ".local/bin/.ada-upgrade-staged-bundle", ".config/ada", ".local/share/ada", ".local/state/briglia-migrate",
         ".local/state/briglia-migrate.lock"].map { home.path + "/" + $0 }
    }

    func testEachTraceAloneRefusesTheInstallAndNothingIsMade() async throws {
        let r = try release()
        XCTAssertEqual(Set(CleanCheck.places(home: home)), Set(traces + ["/usr/local/bin/briglia"]))
        for place in traces {
            Self.removeAll(home)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: place), withIntermediateDirectories: true)
            guard case .notClean(let found) = await installer(try served(r)).run() else { XCTFail(place); continue }
            XCTAssertEqual(found, [place])
            XCTAssertFalse(FileManager.default.fileExists(atPath: dataRoot.path) && place != dataRoot.path, "no trust store made: \(place)")
            XCTAssertNil(journal(), place)
        }
        // A staging entry of the CLI's own upgrades; a running briglia.
        Self.removeAll(home)
        try FileManager.default.createDirectory(at: bin.appendingPathComponent(".briglia-upgrade-staged-bin-1234abcd"), withIntermediateDirectories: true)
        guard case .notClean = await installer(try served(r)).run() else { return XCTFail("staging entry") }
        Self.removeAll(home)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let s = try served(r)
        s.processes = ["/opt/somewhere/briglia"]
        do { let got = await installer(s).run(); XCTAssertEqual(got, .notClean(["a running briglia"])) }
    }

    func testAFreePlacementLockIsNotATrace() throws {
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data().write(to: bin.appendingPathComponent(InstallPlacementLock.fileName))
        XCTAssertEqual(CleanCheck.look(home: home, processes: { [] }), .clean)
    }

    func testAnUnreadableSearchLocationIsNotKnown() async throws {
        let config = home.appendingPathComponent(".config")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(config.path, 0), 0)
        defer { chmod(config.path, 0o700) }
        guard case .notKnown = await installer(try served(try release())).run() else { return XCTFail("installed without knowing") }
        XCTAssertNil(journal())
        guard case .notKnown = CleanCheck.look(home: home, processes: { nil }) else { return XCTFail("no process list") }
    }

    func testAnAdaOnlyHomeGetsNothingMade() async throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".config/ada"), withIntermediateDirectories: true)
        guard case .notClean = await installer(try served(try release())).run() else { return XCTFail("installed beside Ada") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".local").path), "no Briglia root made")
    }

    func testOurOwnItemsCountOnlyWithTheirIdentity() throws {
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let item = bin.appendingPathComponent("briglia")
        try Data("x".utf8).write(to: item)
        guard case .item(let id) = ItemIdentity.of(item.path) else { return XCTFail() }
        XCTAssertEqual(CleanCheck.look(home: home, ours: [item.path: OwnedItem(identity: id)], processes: { [] }), .clean)
        // Replaced by another file: foreign.
        try FileManager.default.removeItem(at: item)
        try Data("y".utf8).write(to: item)
        XCTAssertEqual(CleanCheck.look(home: home, ours: [item.path: OwnedItem(identity: id)], processes: { [] }), .traces([item.path]))
    }

    // MARK: §3.2: the shared verifier

    /// The app compiles the CLI's `ReleaseVerify.swift` byte for byte, from the accepted commit (`583e7116`).
    func testTheVerifierIsTheCLIsOwnFileByteForByte() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/HostKit/CLIInstall/ReleaseVerify.swift")
        let data = try Data(contentsOf: file)
        var hasher = Insecure.SHA1()
        hasher.update(data: Data("blob \(data.count)\0".utf8))
        hasher.update(data: data)
        XCTAssertEqual(hasher.finalize().map { String(format: "%02x", $0) }.joined(), "1641c7e9ad02dad0cbaeb8b54b4b9bd1e5890ded")
    }

    func testTheProductionPolicyIsTheCLIs() throws {
        let p = ReleasePolicy.production(repository: CLIPaths.repository)
        XCTAssertEqual(p.keys.map(\.keyId), ["briglia-cli-release-v1-94d967bae0867c2e"])
        XCTAssertEqual(p.channel, "briglia-cli")
        XCTAssertEqual(p.artifactURLPrefix, "https://github.com/permaevidence/briglia-cli/releases/download/v{version}/")
        XCTAssertEqual(p.trustDomain, "briglia-cli|https://github.com/permaevidence/briglia-cli/releases/download/v{version}/")
        XCTAssertEqual(CLIRelease.compiledFloor, 134)
        let production = CLIInstaller.production(paths: paths, home: home)
        XCTAssertEqual(production.world.policy.trustDomain, p.trustDomain)
        XCTAssertEqual(production.world.compiledFloor, 134)
        XCTAssertEqual(CLIPaths.manifestURL.absoluteString, "https://github.com/permaevidence/briglia-cli/releases/latest/download/manifest.sig.json")
        // Negative controls: a release signed with a test key, and a development version, are refused by it.
        let r = try release()
        XCTAssertThrowsError(try ReleaseSigning.verifyEnvelope(try envelope(r, channel: "briglia-cli"), policy: p, now: Self.now))
        var dev = policy
        dev.acceptsDevVersions = false
        let devRelease = try release(version: "0.2.79-dev")
        XCTAssertThrowsError(try ReleaseSigning.verifyEnvelope(try envelope(devRelease), policy: dev, now: Self.now))
        dev.acceptsDevVersions = true
        XCTAssertNoThrow(try ReleaseSigning.verifyEnvelope(try envelope(devRelease), policy: dev, now: Self.now))
    }

    // MARK: §3.5 and §18 N4: the copied command

    func testTheCopiedCommandRunsOnlyTheInstallerWithTheCompiledDigest() throws {
        let line = ReinstallCommand.line
        XCTAssertEqual(CLIRelease.minimumVersion, "0.2.80")
        XCTAssertEqual(ReinstallCommand.installerVersion, CLIRelease.minimumVersion)
        XCTAssertFalse(ReinstallCommand.isPlaceholder)
        XCTAssertEqual(ReinstallCommand.installerSHA256, "3ad2822b2e0180906d2553ec58ec0bcec439d60d0a923c73848ffcd93e0e7df9")
        XCTAssertTrue(line.contains(ReinstallCommand.installerSHA256))
        XCTAssertFalse(line.contains("\n"), "one line")
        XCTAssertTrue(line.contains("https://github.com/permaevidence/briglia-cli/releases/download/v\(ReinstallCommand.installerVersion)/install.sh"))
        XCTAssertFalse(line.contains("latest"))
        XCTAssertTrue(line.contains("BRIGLIA_SIGNED_ONLY=1"))
        // Run as a user would, with `curl` standing in: a substituted script never runs; the right one does.
        let fake = scratch.appendingPathComponent("fakebin")
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        let marker = scratch.appendingPathComponent("ran")
        let script = "#!/bin/sh\ntouch '\(marker.path)'\necho \"$BRIGLIA_SIGNED_ONLY\" > '\(marker.path)'\n"
        let curl = "#!/bin/sh\nwhile [ $# -gt 0 ]; do if [ \"$1\" = -o ]; then shift; printf '%s' \"$SCRIPT\" > \"$1\"; fi; shift; done\n"
        try Data(curl.utf8).write(to: fake.appendingPathComponent("curl"))
        XCTAssertEqual(chmod(fake.appendingPathComponent("curl").path, 0o755), 0)
        func runLine(_ digest: String) throws -> Int32 {
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
            shell.arguments = ["-c", ReinstallCommand.line(installerURL: "https://example.test/v1/install.sh", sha256: digest)]
            shell.environment = ["PATH": fake.path + ":/usr/bin:/bin", "HOME": home.path, "SCRIPT": script, "TMPDIR": scratch.path + "/"]
            shell.standardOutput = FileHandle.nullDevice
            shell.standardError = FileHandle.nullDevice
            try shell.run()
            shell.waitUntilExit()
            return shell.terminationStatus
        }
        XCTAssertNotEqual(try runLine(String(repeating: "0", count: 64)), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "a script with another digest never runs")
        let digest = SHA256.hash(data: Data(script.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(try runLine(digest), 0)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "1\n", "it ran, in its signed-only mode")
        XCTAssertEqual(names(scratch).filter { $0.hasPrefix("tmp.") }, [], "the downloaded script removed")
    }
}
