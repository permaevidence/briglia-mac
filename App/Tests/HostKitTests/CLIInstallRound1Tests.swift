import CryptoKit
import Darwin
import XCTest
@testable import HostKit

/// B2a review round 1: one test (or more) per finding, in the same scratch home as `CLIInstallTests`.
extension CLIInstallTests {
    func staging() throws -> URL { bin.appendingPathComponent(try XCTUnwrap(journal()).stagingName) }
    func exists(_ url: URL) -> Bool { var st = stat(); return lstat(url.path, &st) == 0 }

    /// Runs `r` until `point`, as if the app were killed there.
    func stopped(at point: String, _ s: Served) async {
        s.stopAt = [point]
        let got = await installer(s).run()
        XCTAssertEqual(got, .failed("stopped"), point)
        s.stopAt = []
    }

    // MARK: Finding 1: a partial placement resumes only on verified files

    func testAStagedBinaryChangedAfterTheBundleRenameIsNeverPublished() async throws {
        let s = try served(try release())
        await stopped(at: "placed:\(CLIPaths.bundleName)", s)
        let stagedBinary = try staging().appendingPathComponent("unpacked/briglia")
        try Data("#!/bin/sh\necho changed\n".utf8).write(to: stagedBinary)
        guard case .interference = await installer(s).run() else { return XCTFail("placed a changed binary") }
        XCTAssertFalse(exists(bin.appendingPathComponent("briglia")), "the binary never published")
    }

    func testAFileChangedInThePlacedBundleStopsTheRestOfThePlacement() async throws {
        let s = try served(try release())
        await stopped(at: "placed:\(CLIPaths.bundleName)", s)
        try Data("changed".utf8).write(to: bin.appendingPathComponent(CLIPaths.bundleName + "/BundledSkills/skill.md"))
        guard case .interference = await installer(s).run() else { return XCTFail("placed beside a changed bundle") }
        XCTAssertFalse(exists(bin.appendingPathComponent("briglia")), "the binary not placed")
    }

    /// An item missing from both places reaches the friendly screen instead of failing the same way on every retry.
    func testAStagedBinaryMissingFromBothPlacesReachesTheFriendlyScreen() async throws {
        let s = try served(try release())
        await stopped(at: "placed:\(CLIPaths.bundleName)", s)
        try FileManager.default.removeItem(at: try staging().appendingPathComponent("unpacked/briglia"))
        guard case .interference(let found) = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertEqual(found, ["the staged briglia is missing"])
        guard case .notClean = await installer(s).run() else { return XCTFail("a later run must not resume it") }
    }

    // MARK: Finding 2: [Check again] after interference needs the evidence of one release

    func testTheEvidenceComparesTheBinaryAndEveryBundleFileWithTheRelease() async throws {
        let r = try release()
        let s = try served(r)
        do { let got = await installer(s).run(); XCTAssertEqual(got, .installed(version: "0.2.80", sequence: 140)) }
        let binary = bin.appendingPathComponent("briglia").path
        guard case .oneRelease(let version, let fingerprint) = await installer(s).evidence(binary: binary, version: "0.2.80") else { return XCTFail("no evidence") }
        XCTAssertEqual(version, "0.2.80")
        XCTAssertEqual(fingerprint, CLIInstaller.fingerprint(binary: binary), "taken again, it is the same install")
        // The evidence's scratch folder is gone again; nothing but the app's own files in its folder.
        XCTAssertFalse(names(paths.support).contains { $0.hasPrefix("cli-evidence-") })
        // One bundle file changed: the version alone is not evidence.
        let skill = bin.appendingPathComponent(CLIPaths.bundleName + "/BundledSkills/skill.md")
        try Data("other".utf8).write(to: skill)
        do { let got = await installer(s).evidence(binary: binary, version: "0.2.80"); XCTAssertEqual(got, .differs([skill.path])) }
        try Data("skill".utf8).write(to: skill)
        // A file the release does not have.
        let extra = bin.appendingPathComponent(CLIPaths.bundleName + "/extra.txt")
        try Data("x".utf8).write(to: extra)
        do { let got = await installer(s).evidence(binary: binary, version: "0.2.80"); XCTAssertEqual(got, .differs([extra.path])) }
        try FileManager.default.removeItem(at: extra)
        // A release that names another version, or no signed release at all.
        let other = try release(version: "0.2.81")
        s.versionEnvelopes["0.2.80"] = try envelope(other)
        guard case .differs = await installer(s).evidence(binary: binary, version: "0.2.80") else { return XCTFail("another version") }
        s.versionEnvelopes["0.2.80"] = nil
        guard case .notKnown = await installer(s).evidence(binary: binary, version: "0.2.80") else { return XCTFail("no manifest") }
    }

    // MARK: Finding 3: cleanup keeps the available evidence

    func testCleanupLeavesAReplacementAtARecordedNameAndItsFolders() async throws {
        let s = try served(try release())
        await stopped(at: "staged", s)
        let skill = try staging().appendingPathComponent("unpacked/" + CLIPaths.bundleName + "/BundledSkills/skill.md")
        // Restored from elsewhere: another file at the recorded name.
        try FileManager.default.removeItem(at: skill)
        try Data("restored".utf8).write(to: skill)
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertEqual(try Data(contentsOf: skill), Data("restored".utf8), "the replacement is not ours to remove")
        // What is ours beside it is gone; the folders holding the replacement stay.
        XCTAssertFalse(exists(try staging().appendingPathComponent("unpacked/briglia")))
        XCTAssertFalse(exists(try staging().appendingPathComponent("unpacked/LICENSE")))
        XCTAssertFalse(exists(try staging().appendingPathComponent(InstallJournal.archiveName)))
    }

    /// The same content at a recorded name is still not the same item: cleanup after interference leaves it (and the
    /// archive, likewise copied back) where it is.
    func testCleanupLeavesAnIdenticalCopyAtARecordedName() async throws {
        let s = try served(try release())
        await stopped(at: "staged", s)
        let licence = try staging().appendingPathComponent("unpacked/LICENSE")
        let archive = try staging().appendingPathComponent(InstallJournal.archiveName)
        for item in [licence, archive] {
            let copy = try Data(contentsOf: item)
            let mode = try FileManager.default.attributesOfItem(atPath: item.path)[.posixPermissions]
            try FileManager.default.removeItem(at: item)
            try copy.write(to: item)
            if let mode { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: item.path) }
        }
        // Something not ours beside them stops the install.
        try Data("theirs".utf8).write(to: try staging().appendingPathComponent("theirs.txt"))
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertTrue(exists(licence), "a copy is not the item the unpack made")
        XCTAssertTrue(exists(archive), "a copy is not the file the download made")
        XCTAssertFalse(exists(try staging().appendingPathComponent("unpacked/briglia")), "ours removed")
    }

    func testAnUnpackedFolderWhoseIdentityWasNotRecordedIsOursOnlyWhileEmpty() async throws {
        let s = try served(try release())
        await stopped(at: "listed", s)
        XCTAssertNil(journal()?.unpacked)
        // A non-empty `unpacked` the journal never recorded.
        let unpacked = try staging().appendingPathComponent("unpacked")
        try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: unpacked.appendingPathComponent("briglia"))
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertEqual(try Data(contentsOf: unpacked.appendingPathComponent("briglia")), Data("theirs".utf8))
    }

    // MARK: Finding 4: no link below the home folder leads the install elsewhere

    func testALinkedLocalBinIsNeverUsed() async throws {
        let elsewhere = scratch.appendingPathComponent("other-tools")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: bin, withDestinationURL: elsewhere)
        guard case .notKnown = await installer(try served(try release())).run() else { return XCTFail("installed through a link") }
        XCTAssertEqual(names(elsewhere), [], "nothing made, locked or placed there")
        XCTAssertNil(journal())
    }

    func testALinkedDataRootParentIsNeverUsed() async throws {
        let elsewhere = scratch.appendingPathComponent("other-share")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".local"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".local/share"), withDestinationURL: elsewhere)
        guard case .notKnown = await installer(try served(try release())).run() else { return XCTFail("installed through a link") }
        XCTAssertEqual(names(elsewhere), [])
    }

    /// Resumed: `~/.local/bin` is opened through no link and compared with the journal before anything is made or
    /// locked in it.
    func testAResumeNeverLocksOrPlacesThroughALink() async throws {
        let s = try served(try release())
        await stopped(at: "checked", s)
        let moved = scratch.appendingPathComponent("moved-bin")
        try FileManager.default.moveItem(at: bin, to: moved)
        try FileManager.default.createSymbolicLink(at: bin, withDestinationURL: moved)
        guard case .interference = await installer(s).run() else { return XCTFail("resumed through a link") }
        XCTAssertFalse(exists(moved.appendingPathComponent(InstallPlacementLock.fileName)), "no lock made there")
        XCTAssertFalse(exists(moved.appendingPathComponent("briglia")), "nothing placed there")
    }

    // MARK: Finding 5: the trust store never takes another writer's data root, or follows a link

    func testTheTrustStoreNeverWritesIntoADataRootAnotherWriterMade() async throws {
        let s = try served(try release())
        let theirs = dataRoot.appendingPathComponent("conversation.json")
        s.duringManifest = {
            try? FileManager.default.createDirectory(at: self.dataRoot, withIntermediateDirectories: true)
            try? Data("theirs".utf8).write(to: theirs)
        }
        guard case .interference(let found) = await installer(s).run() else { return XCTFail("stored into their data root") }
        XCTAssertEqual(found, [dataRoot.path])
        XCTAssertEqual(names(dataRoot), ["conversation.json"], "no trust file, no lock made in it")
    }

    func testARestoredLinkAtTheTrustStoresLockIsNeverFollowed() async throws {
        let s = try served(try release())
        await stopped(at: "trustIntent", s)
        let target = scratch.appendingPathComponent("lock-target")
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: dataRoot.appendingPathComponent("release_trust.json.lock").path, withDestinationPath: target.path)
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertFalse(exists(target), "the link's target never made")
    }

    /// A data root of ours holds only the trust store's own files, each a plain file (the clean check's own rule, with
    /// nothing else in the way).
    func testADataRootOfOursHoldsOnlyTheTrustStoresPlainFiles() throws {
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        let ours = [dataRoot.path: OwnedItem(identity: nil, children: CLIPaths.trustStoreNames, childPrefixes: [CLIPaths.trustTempPrefix],
                                             plainChildren: true)]
        try Data("{}".utf8).write(to: dataRoot.appendingPathComponent("release_trust.json"))
        try Data().write(to: dataRoot.appendingPathComponent("release_trust.json.lock"))
        XCTAssertEqual(CleanCheck.look(home: home, ours: ours, processes: { [] }), .clean)
        try Data("x".utf8).write(to: dataRoot.appendingPathComponent("conversation.json"))
        XCTAssertEqual(CleanCheck.look(home: home, ours: ours, processes: { [] }), .traces([dataRoot.path]), "another name")
        try FileManager.default.removeItem(at: dataRoot.appendingPathComponent("conversation.json"))
        try FileManager.default.removeItem(at: dataRoot.appendingPathComponent("release_trust.json.lock"))
        try FileManager.default.createSymbolicLink(atPath: dataRoot.appendingPathComponent("release_trust.json.lock").path,
                                                   withDestinationPath: scratch.appendingPathComponent("elsewhere").path)
        XCTAssertEqual(CleanCheck.look(home: home, ours: ours, processes: { [] }), .traces([dataRoot.path]), "a link at a trust store name")
    }

    /// The same link, made while the manifest is fetched (no clean check in between): the store's own folder rule
    /// refuses it before the shared store opens its lock by path.
    func testALinkAtTheTrustStoresLockMadeDuringTheFetchIsNeverFollowed() async throws {
        let s = try served(try release())
        let target = scratch.appendingPathComponent("lock-target-2")
        s.duringManifest = {
            try? FileManager.default.createDirectory(at: self.dataRoot, withIntermediateDirectories: true)
            try? FileManager.default.createSymbolicLink(atPath: self.dataRoot.appendingPathComponent("release_trust.json.lock").path,
                                                        withDestinationPath: target.path)
        }
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped") }
        XCTAssertFalse(exists(target), "the link's target never made")
    }

    // MARK: Finding 6: a higher floor is honoured at acceptance and before placing

    func testAFloorRaisedDuringAcceptanceSupersedesTheCandidate() async throws {
        let first = try release(sequence: 140)
        let newer = try release(version: "0.2.81", sequence: 1000)
        let s = try served(first)
        s.archives[newer.url] = newer.archive
        var raised = false
        var world = installer(s).world
        world.stopAt = { point in
            // Another writer accepts a newer release between this candidate's floor read and its store.
            if point == "storing", !raised {
                raised = true
                _ = try? self.installer(s).trustStore(expected: nil).store(999, domain: self.policy.trustDomain)
                s.envelope = (try? self.envelope(newer)) ?? Data()
            }
            return false
        }
        do { let got = await CLIInstaller(world: world).run(); XCTAssertEqual(got, .installed(version: "0.2.81", sequence: 1000)) }
        XCTAssertEqual(s.downloads, 1, "the superseded candidate was never downloaded")
        try assertInstalled(newer)
    }

    func testAFloorRaisedBeforePlacingGivesUpTheStagingAndFetchesAgain() async throws {
        let first = try release(sequence: 140)
        let newer = try release(version: "0.2.81", sequence: 1000)
        let s = try served(first)
        await stopped(at: "checked", s)
        XCTAssertEqual(try installer(s).trustStore(expected: journal()?.dataRoot).store(999, domain: policy.trustDomain), 999)
        s.envelope = try envelope(newer)
        s.archives[newer.url] = newer.archive
        do { let got = await installer(s).run(); XCTAssertEqual(got, .installed(version: "0.2.81", sequence: 1000)) }
        try assertInstalled(newer)
    }

    // MARK: Finding 7: a live process whose program cannot be told

    func testALiveProcessWhoseProgramCannotBeToldIsNotKnown() throws {
        func list(_ command: Proc.Command) -> [String]? {
            CleanCheck.runningExecutables(pids: { [10, 11] }, path: { $0 == 10 ? "/usr/bin/true" : nil }, command: { _ in command })
        }
        XCTAssertNil(list(.cannotTell), "a live process left out would make the Mac look clean")
        XCTAssertEqual(list(.gone), ["/usr/bin/true"], "one that ended meanwhile is left out")
        XCTAssertEqual(list(.name("briglia")), ["/usr/bin/true", "briglia"])
        XCTAssertEqual(CleanCheck.look(home: home, processes: { ["briglia"] }), .traces(["a running briglia"]))
        // The kernel's table names this very process, and no process at a PID that is none.
        guard case .name = Proc.command(of: getpid()) else { return XCTFail("this process not named") }
        XCTAssertEqual(Proc.command(of: Int32.max), .gone)
    }

    // MARK: Finding 8: only a lock file is a free lock

    func testALockNameThatIsNotALockFileIsATrace() throws {
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let lock = bin.appendingPathComponent(InstallPlacementLock.fileName)
        try FileManager.default.createSymbolicLink(atPath: lock.path, withDestinationPath: scratch.appendingPathComponent("nowhere").path)
        XCTAssertEqual(CleanCheck.look(home: home, processes: { [] }), .traces([lock.path]))
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)
        XCTAssertEqual(CleanCheck.look(home: home, processes: { [] }), .traces([lock.path]))
    }

    func testALockEntryThatIsNoLongerALockFileStopsTheInstallNotAsBusy() async throws {
        let s = try served(try release())
        await stopped(at: "checked", s)
        let lock = bin.appendingPathComponent(InstallPlacementLock.fileName)
        try? FileManager.default.removeItem(at: lock)
        let target = scratch.appendingPathComponent("lock-elsewhere")
        try FileManager.default.createSymbolicLink(atPath: lock.path, withDestinationPath: target.path)
        guard case .interference = await installer(s).run() else { return XCTFail("not routed to the friendly screen") }
        XCTAssertFalse(exists(target))
        XCTAssertFalse(exists(bin.appendingPathComponent("briglia")))
    }

    // MARK: Finding 9: the release layout is complete

    func testEachOfTheFourReleaseEntriesIsRequired() {
        let all = ["briglia", "\(CLIPaths.bundleName)/", "\(CLIPaths.bundleName)/a", "LICENSE", "THIRD_PARTY_NOTICES.md"]
        XCTAssertNotNil(CLIInstaller.validEntries(all.joined(separator: "\n")))
        for missing in ["briglia", "LICENSE", "THIRD_PARTY_NOTICES.md"] {
            XCTAssertNil(CLIInstaller.validEntries(all.filter { $0 != missing }.joined(separator: "\n")), missing)
        }
        XCTAssertNil(CLIInstaller.validEntries(all.filter { !$0.hasPrefix(CLIPaths.bundleName) }.joined(separator: "\n")), "the bundle")
    }

    func testAnArchiveWithoutTheNoticesIsRefused() async throws {
        let r = try release { try FileManager.default.removeItem(at: $0.appendingPathComponent("THIRD_PARTY_NOTICES.md")) }
        do { let got = await installer(try served(r)).run(); XCTAssertEqual(got, .failed("entries")) }
        XCTAssertEqual(placed, [])
    }

    // MARK: Finding 10: another copy of the app

    func testAnotherCopyOfTheAppHoldingTheJournalIsALiveWriter() async throws {
        let s = try served(try release())
        guard case .held(let theirs) = InstallJournalLock.take(paths, home: home, wait: 0) else { return XCTFail("lock not taken") }
        do { let got = await installer(s).run(); XCTAssertEqual(got, .writerBusy) }
        XCTAssertNil(journal(), "nothing read or written meanwhile")
        XCTAssertEqual(s.downloads, 0)
        theirs.release()
        do { let got = await installer(s).run(); XCTAssertEqual(got, .installed(version: "0.2.80", sequence: 140)) }
    }

    // MARK: Notes

    func testAForeignSiblingOfUnpackedStopsItAtCheckedAndWhileSettling() async throws {
        let s = try served(try release())
        await stopped(at: "checked", s)
        let theirs = try staging().appendingPathComponent("theirs.txt")
        try Data("theirs".utf8).write(to: theirs)
        guard case .interference = await installer(s).run() else { return XCTFail("not stopped at checked") }
        XCTAssertEqual(try Data(contentsOf: theirs), Data("theirs".utf8))
        // While settling (placed, the lock released): the same.
        Self.removeAll(home)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        JSONFile.remove(InstallJournalFile.url(paths))
        let again = try served(try release())
        var world = installer(again).world
        var late: URL?
        world.stopAt = { point in
            if point == "settling", let j = self.journal() {
                late = self.bin.appendingPathComponent(j.stagingName + "/late.txt")
                try? Data("late".utf8).write(to: late!)
            }
            return false
        }
        guard case .interference = await CLIInstaller(world: world).run() else { return XCTFail("not stopped while settling") }
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(late)), Data("late".utf8))
    }

    func testAListingOfAFolderReadsItFromItsStart() throws {
        let folder = scratch.appendingPathComponent("listing")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for n in 0 ..< 40 { try Data().write(to: folder.appendingPathComponent("f\(n)")) }
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY)
        defer { close(fd) }
        XCTAssertEqual(InstallFS.names(in: fd)?.count, 40)
        XCTAssertEqual(InstallFS.names(in: fd)?.count, 40, "a second listing of the same descriptor is complete too")
    }
}
