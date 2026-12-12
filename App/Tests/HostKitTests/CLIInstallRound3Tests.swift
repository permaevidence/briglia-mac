import Darwin
import XCTest
@testable import HostKit

/// B2a review round 3: one test (or more) per finding of the installer (findings 3 and 4 are the reinstall screen's, in
/// BrigliaUITests).
extension CLIInstallTests {
    // MARK: Finding 1: the archive is removed only when empty, or exactly the signed bytes

    /// After the archive was checked, bytes are restored into that very file (same identity, other content): it is not
    /// shown to be the install's, and stays.
    func testAnArchiveRestoredInPlaceIsLeftWhereItIs() async throws {
        let s = try served(try release())
        await stopped(at: "listed", s)
        let archive = try staging().appendingPathComponent(InstallJournal.archiveName)
        let before = try FileManager.default.attributesOfItem(atPath: archive.path)[.systemFileNumber] as? Int
        let handle = try FileHandle(forWritingTo: archive)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("restored".utf8))
        try handle.close()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: archive.path)[.systemFileNumber] as? Int, before, "the same file")
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertEqual(try Data(contentsOf: archive), Data("restored".utf8))
    }

    /// A download that is not the signed one is refused before any byte is written: the staging folder holds only an
    /// empty archive the install made, and goes.
    func testADownloadThatIsNotSignedIsNeverWritten() async throws {
        let r = try release()
        let s = try served(r)
        s.archives[r.url] = Data(repeating: 0x41, count: r.archive.count)
        do { let got = await installer(s).run(); XCTAssertEqual(got, .failed("sha256")) }
        XCTAssertEqual(placed, [], "the staging folder removed")
        XCTAssertEqual(journal()?.phase, .accepted)
    }

    // MARK: Finding 2: a folder whose identity was not recorded is not ours, empty or not

    func testAStagingFolderWhoseIdentityWasNotRecordedStays() async throws {
        let s = try served(try release())
        await stopped(at: "made", s)
        XCTAssertNil(journal()?.staging)
        let folder = try staging()
        XCTAssertTrue(exists(folder))
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertTrue(exists(folder), "not shown to be ours: left")
    }

    func testAnEmptyUnpackedFolderWhoseIdentityWasNotRecordedStays() async throws {
        let s = try served(try release())
        await stopped(at: "listed", s)
        XCTAssertNil(journal()?.unpacked)
        let unpacked = try staging().appendingPathComponent("unpacked")
        try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: false)
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertTrue(exists(unpacked), "empty, but not shown to be ours: left")
    }

    // MARK: The walk after the unpack (round 3, note on C11): a link is a change, never a file

    func testTheWalkTellsALinkFromAFile() throws {
        let folder = scratch.appendingPathComponent("walk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("inside"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("inside/file"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("inside/link"), withDestinationURL: URL(fileURLWithPath: "/etc"))
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(InstallFS.walkChecked(fd), .wrongKind("inside/link"))
        XCTAssertNil(InstallFS.walk(fd))
    }

    // MARK: Finding 5: a support folder behind a link is not known, never absent

    func testASupportFolderBehindALinkIsNotKnownNeverAbsent() throws {
        let elsewhere = scratch.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: scratch.appendingPathComponent("linked"), withDestinationURL: elsewhere)
        let linked = HostPaths(support: scratch.appendingPathComponent("linked/host"))
        guard case .notKnown = InstallJournalFile.read(linked, home: home) else { return XCTFail("taken for absent") }
        XCTAssertTrue(CLIInstaller.needsEvidence(linked, home: home), "the evidence is asked for")
        // Missing through real folders only: absent.
        let missing = HostPaths(support: scratch.appendingPathComponent("missing/host"))
        guard case .absent = InstallJournalFile.read(missing, home: home) else { return XCTFail("a missing folder is no journal") }
        XCTAssertFalse(CLIInstaller.needsEvidence(missing, home: home))
    }
}
