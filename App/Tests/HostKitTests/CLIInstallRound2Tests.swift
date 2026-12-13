import CryptoKit
import Darwin
import XCTest
@testable import HostKit

/// B2a review round 2: one test (or more) per finding, in the same scratch home as `CLIInstallTests`.
extension CLIInstallTests {
    // MARK: Finding 1: nothing without a record of being ours is removed

    /// Interrupted between making the staging folder's identity record and the archive's: a file at the archive's name
    /// is not shown to be ours, and stays.
    func testAnArchiveFileNotRecordedIsLeftWhereItIs() async throws {
        let s = try served(try release())
        await stopped(at: "staging", s)
        let archive = try staging().appendingPathComponent(InstallJournal.archiveName)
        try Data("restored".utf8).write(to: archive)
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertEqual(try Data(contentsOf: archive), Data("restored".utf8))
    }

    /// A release whose listing shows a hard link (or any entry that is not a plain file or folder) is refused from its
    /// verbose listing, before anything is unpacked: nothing unpacked can then be left that is not shown to be ours.
    func testAHardLinkInTheArchiveIsRefusedBeforeAnythingIsUnpacked() async throws {
        let linked = try release(extra: { folder in
            let skills = folder.appendingPathComponent(CLIPaths.bundleName + "/BundledSkills")
            try FileManager.default.linkItem(at: skills.appendingPathComponent("skill.md"), to: skills.appendingPathComponent("twin.md"))
        })
        do { let got = await installer(try served(linked)).run(); XCTAssertEqual(got, .failed("entries")) }
        XCTAssertEqual(placed, [], "the staging folder removed: it held only the recorded archive")
        XCTAssertEqual(journal()?.phase, .accepted)
        // The kinds, line for line with the names.
        let entries = [InstallJournal.Entry(path: "briglia", kind: .file), .init(path: CLIPaths.bundleName, kind: .folder)]
        XCTAssertTrue(CLIInstaller.plainKinds("-rwxr-xr-x  0 a b 9 Dec 11 11:00 briglia\ndrwxr-xr-x  0 a b 0 Dec 11 11:00 x/\n", entries))
        XCTAssertFalse(CLIInstaller.plainKinds("-rwxr-xr-x  0 a b 0 Dec 11 11:00 briglia link to other\ndrwxr-xr-x  0 x/\n", entries))
        XCTAssertFalse(CLIInstaller.plainKinds("lrwxr-xr-x  0 a b 0 Dec 11 11:00 briglia -> /etc\ndrwxr-xr-x  0 x/\n", entries))
        XCTAssertFalse(CLIInstaller.plainKinds("drwxr-xr-x  0 briglia/\n-rw-r--r--  0 x\n", entries), "kinds in the listing's order")
        XCTAssertFalse(CLIInstaller.plainKinds("-rwxr-xr-x  0 a b 9 Dec 11 11:00 briglia\n", entries), "one line per entry")
    }

    /// The evidence's scratch folder: only what the evidence made is removed; something else there stays, with the folder.
    func testTheEvidenceRemovesOnlyWhatItMade() async throws {
        let r = try release()
        let s = try served(r)
        do { let got = await installer(s).run(); XCTAssertEqual(got, .installed(version: "0.2.80", sequence: 140)) }
        var placed: URL?
        s.duringDownload = {
            // While the evidence downloads, something else appears in its scratch folder.
            guard let scratch = self.names(self.paths.support).first(where: { $0.hasPrefix("cli-evidence-") }) else { return }
            placed = self.paths.support.appendingPathComponent(scratch + "/theirs.txt")
            try? Data("theirs".utf8).write(to: placed!)
        }
        guard case .oneRelease = await installer(s).evidence(binary: bin.appendingPathComponent("briglia").path, version: "0.2.80") else {
            return XCTFail("no evidence")
        }
        let theirs = try XCTUnwrap(placed)
        XCTAssertEqual(try Data(contentsOf: theirs), Data("theirs".utf8), "not the evidence's to remove")
        XCTAssertEqual(names(theirs.deletingLastPathComponent()), ["theirs.txt"], "what the evidence made is gone")
    }

    // MARK: Finding 3: a changed kind is a change, and an unfinished placement asks for the evidence

    func testALinkInThePlacedBundleIsAChangeThatAsksForTheEvidence() async throws {
        let s = try served(try release())
        await stopped(at: "placed:\(CLIPaths.bundleName)", s)
        XCTAssertTrue(CLIInstaller.needsEvidence(paths, home: home), "placing begun, not shown complete")
        let skill = bin.appendingPathComponent(CLIPaths.bundleName + "/BundledSkills/skill.md")
        try FileManager.default.removeItem(at: skill)
        try FileManager.default.createSymbolicLink(atPath: skill.path, withDestinationPath: "/etc/hosts")
        guard case .interference(let found) = await installer(s).run() else { return XCTFail("a link taken for a read failure") }
        XCTAssertEqual(found, [skill.path])
        XCTAssertNotNil(journal()?.abandoned)
        XCTAssertTrue(CLIInstaller.needsEvidence(paths, home: home))
    }

    // MARK: Finding 4: the support folder is reached through no link

    func testALinkedSupportFolderIsNeverWrittenThrough() async throws {
        let elsewhere = scratch.appendingPathComponent("elsewhere-host")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: paths.support)
        try FileManager.default.createSymbolicLink(at: paths.support, withDestinationURL: elsewhere)
        guard case .notKnown = await installer(try served(try release())).run() else { return XCTFail("went on through a link") }
        XCTAssertEqual(names(elsewhere), [], "no lock and no journal made there")
        XCTAssertEqual(InstallJournalFile.read(paths, home: home), .notKnown)
        XCTAssertFalse(InstallJournalFile.write(InstallJournal(txn: "x", started: Date()), paths, home: home))
        XCTAssertEqual(names(elsewhere), [])
    }

    // MARK: Finding 5: a trust store file of another user is not ours

    func testATrustStoreFileOfAnotherUserIsNotOurs() {
        XCTAssertTrue(CleanCheck.isPlainOwnFile(ItemIdentity(device: 1, inode: 2, type: UInt32(S_IFREG), owner: getuid())))
        XCTAssertFalse(CleanCheck.isPlainOwnFile(ItemIdentity(device: 1, inode: 2, type: UInt32(S_IFREG), owner: getuid() == 0 ? 501 : 0)),
                       "another user's file")
        XCTAssertFalse(CleanCheck.isPlainOwnFile(ItemIdentity(device: 1, inode: 2, type: UInt32(S_IFLNK), owner: getuid())))
    }

    // MARK: Finding 6: an older journal, or an incomplete recorded release, is not carried on

    func testAJournalOfAnEarlierSchemaIsNotCarriedOn() async throws {
        let s = try served(try release())
        await stopped(at: "staged", s)
        var j = try XCTUnwrap(journal())
        j.schema = 1
        XCTAssertTrue(InstallJournalFile.write(j, paths, home: home))
        guard case .interference = await installer(s).run() else { return XCTFail("carried on") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: bin.appendingPathComponent("briglia").path), "nothing run or placed")
    }

    func testARecordedReleaseWithoutEveryEntryIsNeverRunOrPlaced() async throws {
        let s = try served(try release())
        await stopped(at: "staged", s)
        var j = try XCTUnwrap(journal())
        // As round one could record it: the notices missing from the listing (and so from what was unpacked).
        j.entries?.removeAll { $0.path == "THIRD_PARTY_NOTICES.md" }
        try FileManager.default.removeItem(at: try staging().appendingPathComponent("unpacked/THIRD_PARTY_NOTICES.md"))
        XCTAssertTrue(InstallJournalFile.write(j, paths, home: home))
        guard case .interference(let found) = await installer(s).run() else { return XCTFail("carried on") }
        XCTAssertEqual(found, ["the staged release is not a complete release"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: bin.appendingPathComponent("briglia").path))
    }

    // MARK: Finding 7: a journal that is not a plain file never blocks

    func testAPipeAtTheJournalIsNotKnownAndNeverWaits() throws {
        XCTAssertEqual(mkfifo(InstallJournalFile.url(paths).path, 0o600), 0)
        let started = Date()
        XCTAssertEqual(InstallJournalFile.read(paths, home: home), .notKnown)
        XCTAssertTrue(CLIInstaller.needsEvidence(paths, home: home))
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }
}
