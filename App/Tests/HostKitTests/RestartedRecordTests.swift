import XCTest
@testable import HostKit

/// macOS gives the disks new numbers at each start of the Mac. An update recorded before a restart is recognised after it,
/// also in the record that an earlier release wrote.
extension UpdateInstallTests {
    /// The update's record as a restart leaves it: written with the number that the disk had before.
    @discardableResult
    private func restartMac(_ phase: UpdateTransaction.Phase? = nil) throws -> UpdateTransaction {
        var t = try XCTUnwrap(UpdateTransactionFile.read(paths).value)
        t.stagingDevice += 4
        if let phase { t.phase = phase }
        XCTAssertTrue(UpdateTransactionFile.write(t, paths))
        return t
    }

    func testAProvedUpdateGoesOnAfterARestart() async throws {
        for phase in [UpdateTransaction.Phase.verified, .switched] {
            let (swapper, staged, installed, old, new) = try await swapWorld(previousStarter: "com.example.briglia.previous")
            guard case .verified = try swapHolding(swapper, staged, installed) else { return XCTFail() }
            staged.discard()
            let t = try restartMac(phase)
            XCTAssertEqual(swapper.otherLook(t), pair(old), "the previous copy is found")
            XCTAssertEqual(swapper.recover(installed: installed), .awaitingStarter, "\(phase)")
            XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, phase)
            let peer = SwitchPeer(swapper, staged, installed, t)
            await peer.pass(.done)
            XCTAssertEqual(peer.record?.phase, .complete)
            XCTAssertEqual(UpdateIdentity.at(installed), pair(new))
            XCTAssertFalse(FileManager.default.fileExists(atPath: staged.folder.path), "the previous copy is removed")
            try FileManager.default.removeItem(at: installed)
        }
    }

    func testAnUpdateStoppedEarlierIsProvedOrTakenBackAfterARestart() async throws {
        // Before the exchange, then after it with a proof that fails and with proofs that pass.
        for (point, passes) in [("prepared", true), ("exchanged", false), ("exchanged", true)] {
            let (swapper, staged, installed, old, new) = try await swapWorld(proofA: passes)
            swapper.stopAt = { $0 == point }
            XCTAssertEqual(try swapHolding(swapper, staged, installed), .failed("stopped"))
            staged.staging.release()
            swapper.stopAt = nil
            try restartMac()
            let done = point == "exchanged" && passes
            XCTAssertEqual(swapper.recover(installed: installed), done ? .awaitingStarter : .rolledBack, point)
            XCTAssertEqual(UpdateTransactionFile.read(paths).value?.phase, done ? .verified : .rolledBack)
            XCTAssertEqual(UpdateIdentity.at(installed), pair(done ? new : old))
            XCTAssertEqual(FileManager.default.fileExists(atPath: staged.folder.path), done, "its own staging folder")
            try FileManager.default.removeItem(at: installed)
        }
    }

    func testAnotherFolderOrALinkInItsPlaceIsStillNotTheRecordedOneAfterARestart() async throws {
        for linked in [false, true] {
            let (swapper, staged, installed, old, new) = try await swapWorld()
            guard case .verified = try swapHolding(swapper, staged, installed) else { return XCTFail() }
            staged.staging.release()
            let aside = scratch.appendingPathComponent("aside-\(linked)")
            try FileManager.default.moveItem(at: staged.folder, to: aside)
            if linked {
                try FileManager.default.createSymbolicLink(at: staged.folder, withDestinationURL: aside)
            } else {
                XCTAssertEqual(run("/usr/bin/ditto", [aside.path, staged.folder.path]).status, 0)
            }
            let t = try restartMac()
            XCTAssertEqual(swapper.otherLook(t), .unknown)
            XCTAssertEqual(swapper.recover(installed: installed), .damaged, linked ? "a link" : "another folder")
            XCTAssertEqual(UpdateIdentity.at(installed), pair(new), "nothing is exchanged")
            XCTAssertEqual(UpdateIdentity.at(aside.appendingPathComponent("unpacked/\(t.appName)")), pair(old), "nothing is removed")
            // As a repair would: the damaged record accounted for.
            try FileManager.default.removeItem(at: installed)
            try FileManager.default.removeItem(at: UpdateStaging.root(paths))
            JSONFile.remove(UpdateTransactionFile.url(paths))
        }
    }

    func testTheKeptFolderIsKeptUnderAnotherSpellingAfterARestart() async throws {
        let (swapper, staged, installed, old, _) = try await swapWorld()
        guard case .verified = try swapHolding(swapper, staged, installed) else { return XCTFail() }
        staged.staging.release()
        let t = try restartMac()
        let respelled = UpdateStaging.prefix + String(t.stagingName.dropFirst(UpdateStaging.prefix.count).map {
            Character($0.isUppercase ? $0.lowercased() : $0.uppercased())
        })
        if respelled == t.stagingName { throw XCTSkip("the suffix has no letter to respell") }
        let root = UpdateStaging.root(paths)
        XCTAssertEqual(rename(root.appendingPathComponent(t.stagingName).path, root.appendingPathComponent(respelled).path), 0)
        XCTAssertEqual(UpdateStaging.cleanUp(paths, now: Date().addingTimeInterval(3600)), 1)
        XCTAssertEqual(UpdateIdentity.at(root.appendingPathComponent("\(respelled)/unpacked/\(t.appName)")), pair(old))
    }
}

extension UpdateCheckTests {
    private func restartMac(_ lab: PlacementLab) throws {
        var t = try XCTUnwrap(lab.record)
        t.stagingDevice += 4
        guard case .directory(let device, let inode)? = t.replacement else { return XCTFail("no replaced copy") }
        t.replacement = .directory(device: device + 4, inode: inode)
        XCTAssertTrue(UpdateTransactionFile.write(t, lab.paths))
    }

    func testAReplacedCopyIsRemovedAfterARestart() async throws {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target, damaged: true)
        await lab.expect(.open(lab.target), .replace(lab.target))
        try restartMac(lab)
        let other = URL(fileURLWithPath: try XCTUnwrap(lab.record?.other))
        let starter = UpdateStarter(enabled: { true }, request: { requirement, _ in requirement.contains("!(") ? nil : HostReply(code: "ok") },
                                    launches: { nil }, restore: { XCTFail("no previous starter to register"); return false })
        let result = await lab.swapped().windowPass(installed: lab.target, starter: starter, memory: SwitchMemory())
        XCTAssertEqual(result, .done)
        XCTAssertEqual(lab.record?.phase, .complete)
        XCTAssertEqual(PlacementObject.at(other), .absent)
    }

    func testACopyNotYetReplacedIsToldFromTheNewOneAfterARestart() async throws {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target) // Same hashes on both sides, only the inode tells them apart.
        lab.adopt()
        lab.exit = PlacementProbeExit.notFound.rawValue
        let before = PlacementObject.at(lab.target)
        lab.stop = "prepared"
        await lab.expect(.replacementFailed, .replace(lab.target))
        try restartMac(lab)
        let other = URL(fileURLWithPath: try XCTUnwrap(lab.record?.other))
        XCTAssertEqual(lab.swapped().recover(installed: lab.target), .rolledBack)
        XCTAssertEqual(PlacementObject.at(lab.target), before)
        XCTAssertEqual(PlacementObject.at(other), .absent)
        XCTAssertTrue(lab.proofs.isEmpty, "the old copy is never started as the new one")
    }
}
