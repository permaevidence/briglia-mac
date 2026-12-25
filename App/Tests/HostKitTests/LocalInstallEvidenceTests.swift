import Darwin
import Foundation
import StarterCore
import XCTest
@testable import HostKit

final class LocalInstallEvidenceTests: XCTestCase {
    private enum Failure: Error { case fixture }
    private var home: URL!
    private var paths: HostPaths { HostPaths(support: home.appendingPathComponent("support")) }
    private var bin: URL { CLIPaths.binFolder(home: home) }
    private var program: URL { bin.appendingPathComponent(CLIPaths.binaryName) }

    override func setUpWithError() throws {
        let path = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(path) }
        let root = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        home = root
        for folder in [paths.support, CLIPaths.dataRoot(home: home)] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
    }

    func testFloorUsesOnlyTheProductionDomainAndRejectsUncertainRecords() throws {
        let file = CLIPaths.trustFile(home: home)
        XCTAssertEqual(CLIProofFiles.floor(home: home), .absent)
        let domain = ReleasePolicy.production(repository: CLIPaths.repository).trustDomain
        let state = ReleaseTrustStore.State(schema: ReleaseTrustStore.schemaVersion, domains: [domain: 158, "other": 999])
        XCTAssertTrue(JSONFile.write(state, to: file))
        XCTAssertEqual(CLIProofFiles.floor(home: home), .value(158))
        XCTAssertEqual(CLIProofFiles.floor(home: home), ReleaseTrustStore.floor(at: file, for: domain))
        try Data("broken".utf8).write(to: file)
        XCTAssertNotNil(CLIProofFiles.floor(home: home).unreadableReason)
        try Data(repeating: 32, count: (1 << 20) + 1).write(to: file)
        XCTAssertNotNil(CLIProofFiles.floor(home: home).unreadableReason)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        XCTAssertNotNil(CLIProofFiles.floor(home: home).unreadableReason)
    }

    func testFloorRejectsReplacedRoot() throws {
        let root = CLIPaths.dataRoot(home: home)
        let identity = try XCTUnwrap(RunnerBinding.directory(root.path))
        XCTAssertEqual(CLIProofFiles.floor(home: home, expectedRoot: identity), .absent)
        try FileManager.default.moveItem(at: root, to: home.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertNotNil(CLIProofFiles.floor(home: home, expectedRoot: identity).unreadableReason)
    }

    func testArchiveRequiresDigestAndExactSize() {
        let bytes = Data(repeating: 37, count: 65537)
        let platform = ReleaseSigning.Manifest.Platform(url: "", sha256: CLIInstaller.sha256(bytes), size: Int64(bytes.count))
        XCTAssertTrue(CLIInstaller.matchesArchive(bytes, platform: platform))
        XCTAssertFalse(CLIInstaller.matchesArchive(Data(repeating: 38, count: 65537), platform: platform))
        var wrong = bytes
        wrong[wrong.count - 1] ^= 1
        XCTAssertFalse(CLIInstaller.matchesArchive(wrong, platform: platform))
        XCTAssertFalse(CLIInstaller.matchesArchive(bytes.dropLast(), platform: platform))
    }

    func testInjectedInstallerStillRefusesWithoutDownloadingOrWriting() async throws {
        let installer = CLIInstaller(world: .init(home: home, paths: paths,
            policy: .production(repository: CLIPaths.repository), compiledFloor: CLIRelease.compiledFloor,
            minimumVersion: CLIRelease.minimumVersion, fetchEnvelope: { throw Failure.fixture },
            fetchVersionEnvelope: { _ in Data("{}".utf8) },
            download: { _, _ in XCTFail("unexpected download"); throw Failure.fixture },
            tools: ToolRun { _ in XCTFail("unexpected tool"); return .init(status: -1) },
            processes: { [] }, settle: 0, lockWait: 0, now: { Date(timeIntervalSince1970: 0) }))
        let result = await installer.evidence(binary: home.appendingPathComponent("binary").path, version: "0.2.86")
        XCTAssertEqual(result, .differs(["the release 0.2.86 is not a signed Briglia release"]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: paths.support.path), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: CLIPaths.trustFile(home: home).path))
    }

    func testExistingSignedFixtureIsValidOnlyInItsOwnWorld() async throws {
        typealias Fixture = UpdateAuthorityFixture
        let key = try XCTUnwrap(ReleaseKey(keyId: Fixture.releaseKeyID, publicKeyHex: Fixture.releaseKeyHex))
        let policy = ReleasePolicy(keys: [key], channel: Fixture.first, artifactURLPrefix: UpdateCheckTests.prefix)
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: Fixture.issuedAt))
        let raw = Data(Fixture.manifest.utf8)
        let signed = try ReleaseSigning.verifyEnvelope(raw, policy: policy, now: date)
        XCTAssertEqual(signed.version, "1.0.2")
        XCTAssertThrowsError(try ReleaseSigning.verifyEnvelope(raw, policy: policy, now: signed.expires))
        var damaged = try XCTUnwrap(JSONShape.hostObject(raw))
        damaged["payload"] = (signed.payload + Data([32])).base64EncodedString()
        let invalid = try JSONSerialization.data(withJSONObject: damaged, options: [.sortedKeys])
        XCTAssertThrowsError(try ReleaseSigning.verifyEnvelope(invalid, policy: policy, now: date)) { error in
            guard case ReleaseVerifyError.badSignature = error else { return XCTFail("unexpected failure \(error)") }
        }
        func installer(_ now: Date) -> CLIInstaller {
            CLIInstaller(world: .init(home: home, paths: paths, policy: policy, compiledFloor: 1,
                minimumVersion: "0.0.0", fetchEnvelope: { throw Failure.fixture },
                fetchVersionEnvelope: { _ in raw },
                download: { _, _ in XCTFail("unexpected download"); throw Failure.fixture },
                tools: ToolRun { _ in XCTFail("unexpected tool"); return .init(status: -1) },
                processes: { [] }, settle: 0, lockWait: 0, now: { now }))
        }
        let platform = await installer(date).evidence(binary: program.path, version: "1.0.2")
        XCTAssertEqual(platform, .differs(["the release 1.0.2 has no macOS build"]))
        let mismatch = await installer(date).evidence(binary: program.path, version: "1.0.1")
        XCTAssertEqual(mismatch, .differs(["the signed release 1.0.1 names 1.0.2"]))
        let stale = await installer(signed.expires).evidence(binary: program.path, version: "1.0.2")
        XCTAssertEqual(stale, .differs(["the release 1.0.2 is not a signed Briglia release"]))
        // The fixture's foreign channel fails before the production trust reader can be called.
        #if arch(arm64) && !LAB && !DRIVER
        XCTAssertNil(CLIInstaller.offlineRelease(raw, archive: Data(repeating: 37, count: 65537), version: "1.0.2"))
        #endif
    }

    func testFingerprintAndOwnershipAcrossIdenticalReplacementAndLinks() throws {
        try XCTSkipIf(Flavor.isLab, "The lab can redirect its support folder outside the fixture")
        let manager = FileManager.default
        let host = HostPaths.standard(home: home)
        let bundle = bin.appendingPathComponent(CLIPaths.bundleName)
        let skills = bundle.appendingPathComponent("BundledSkills")
        let item = skills.appendingPathComponent("skill.md")
        for folder in [host.support, bin, bundle, skills] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        }
        let binary = Data("stand-in".utf8)
        let skill = Data("skill".utf8)
        try binary.write(to: program)
        XCTAssertEqual(chmod(program.path, 0o755), 0)
        try skill.write(to: item)
        var a = Adoption(executable: program.path, dataRoot: CLIPaths.dataRoot(home: home).path, hostedEstablished: true)
        a.adoptionID = String(repeating: "a", count: 32)
        XCTAssertTrue(JSONFile.write(a, to: host.adoption))
        let original = try XCTUnwrap(CLIInstaller.fingerprint(binary: program.path))
        let entries: [InstallJournal.Entry] = [
            .init(path: CLIPaths.binaryName, kind: .file, sha256: CLIInstaller.sha256(binary), size: Int64(binary.count)),
            .init(path: CLIPaths.bundleName + "/BundledSkills", kind: .folder),
            .init(path: CLIPaths.bundleName + "/BundledSkills/skill.md", kind: .file,
                  sha256: CLIInstaller.sha256(skill), size: Int64(skill.count))
        ]
        XCTAssertEqual(original.keys, CLIInstaller.keys(entries))
        XCTAssertFalse(manager.fileExists(atPath: CLIPaths.trustFile(home: home).path))
        let owner = try XCTUnwrap(CLIProofFiles.Ownership(home: home, adoption: a))
        let support = try XCTUnwrap(RunnerBinding.directory(host.support.path))
        let data = try XCTUnwrap(RunnerBinding.directory(a.dataRoot))
        let id = try XCTUnwrap(RunnerBinding.plain(program.path))
        let changed = try XCTUnwrap(RunnerBinding.stamp(program.path))
        let local = RunnerBinding.Local(support: support, data: data, host: data, lock: data, executable: id,
                                        seconds: changed.tv_sec, nanos: changed.tv_nsec,
                                        records: Records(adoption: .value(a)), primary: .vacant(nil))
        XCTAssertTrue(owner.current(home: home, adoption: a))
        XCTAssertTrue(owner.matches(local))
        try binary.write(to: program, options: .atomic)
        XCTAssertEqual(chmod(program.path, 0o755), 0)
        XCTAssertEqual(CLIInstaller.fingerprint(binary: program.path), original)
        XCTAssertFalse(owner.current(home: home, adoption: a))
        let fresh = try XCTUnwrap(CLIProofFiles.Ownership(home: home, adoption: a))
        XCTAssertFalse(fresh.matches(local))
        var replacement = a
        replacement.adoptionID = String(repeating: "b", count: 32)
        XCTAssertFalse(fresh.current(home: home, adoption: replacement))
        XCTAssertTrue(JSONFile.write(replacement, to: host.adoption))
        XCTAssertNil(CLIProofFiles.Ownership(home: home, adoption: a))
        XCTAssertTrue(JSONFile.write(a, to: host.adoption))
        XCTAssertFalse(fresh.current(home: home, adoption: a))
        try Data("Skill".utf8).write(to: item)
        XCTAssertNotEqual(CLIInstaller.fingerprint(binary: program.path), original)
        try skill.write(to: item)
        let other = bundle.appendingPathComponent("other")
        try manager.linkItem(at: program, to: other)
        XCTAssertNil(CLIProofFiles.Ownership(home: home, adoption: a))
        try manager.removeItem(at: other)
        let beforeLink = try XCTUnwrap(CLIProofFiles.Ownership(home: home, adoption: a))
        let moved = bin.appendingPathComponent("moved")
        try manager.moveItem(at: program, to: moved)
        try manager.createSymbolicLink(at: program, withDestinationURL: moved)
        XCTAssertEqual(CLIInstaller.fingerprint(binary: program.path), original)
        XCTAssertNil(CLIProofFiles.Ownership(home: home, adoption: a))
        XCTAssertFalse(beforeLink.current(home: home, adoption: a))
        try manager.removeItem(at: program)
        try manager.moveItem(at: moved, to: program)
        let beforeBundle = try XCTUnwrap(CLIProofFiles.Ownership(home: home, adoption: a))
        let displaced = home.appendingPathComponent("displaced")
        try manager.moveItem(at: bundle, to: displaced)
        try manager.createSymbolicLink(at: bundle, withDestinationURL: displaced)
        XCTAssertFalse(beforeBundle.current(home: home, adoption: a))
        XCTAssertNil(CLIProofFiles.Ownership(home: home, adoption: a))
        try manager.removeItem(at: bundle)
        try manager.moveItem(at: displaced, to: bundle)
        XCTAssertNotNil(CLIProofFiles.Ownership(home: home, adoption: a))
        try Data("{}".utf8).write(to: host.adoption)
        XCTAssertNil(CLIProofFiles.Ownership(home: home, adoption: a))
    }
}
