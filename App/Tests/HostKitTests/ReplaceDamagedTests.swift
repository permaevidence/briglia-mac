import Darwin
import XCTest
@testable import HostKit

extension UpdateCheckTests {
    private func broken() throws -> PlacementLab {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target, damaged: true)
        return lab
    }

    private func proofC(_ lab: PlacementLab, enabled: Bool = true, mismatch: Bool = false) async -> UpdateSwitchResult {
        let starter = UpdateStarter(enabled: { enabled }, request: { requirement, request in
            XCTAssertEqual(request, .snapshot, "no damaged starter to ask for a switch")
            XCTAssertTrue(requirement.contains(lab.pair.starter))
            return requirement.contains("!(") == mismatch ? HostReply(code: "ok") : nil
        }, launches: { nil }, restore: { XCTFail("no previous starter to register"); return false })
        return await lab.swapped().windowPass(installed: lab.target, starter: starter, memory: SwitchMemory())
    }

    func testReplaceNeedsThePressAndAFreshEligibilityForThisCopysOwnDigest() async throws {
        let lab = try broken()
        await lab.expect(.replace(lab.target))
        XCTAssertNil(lab.record)
        XCTAssertTrue(lab.world.requests.isEmpty)
        await lab.expect(.open(lab.target), .replace(lab.target))
        let requests = lab.world.requests
        XCTAssertEqual(requests.map(\.method), ["GET", "GET", "POST", "GET", "GET", "POST"])
        let posts = try requests.compactMap { request -> [String: Any]? in
            guard let body = request.body else { return nil }
            return try JSONSerialization.jsonObject(with: body) as? [String: Any]
        }
        XCTAssertEqual(posts.compactMap { $0["manifest_sha256"] as? String }, [lab.digest, lab.digest])
        XCTAssertEqual(Set(posts.compactMap { $0["nonce"] as? String }).count, 2)
        XCTAssertEqual(lab.proofs, ["A", "B"])
        XCTAssertEqual(lab.record?.phase, .verified)
    }

    func testTheSameVersionAsTheFloorIsAcceptedOnlyForReplacement() async throws {
        let lab = try broken()
        let records = UpdateRecordsFile(paths: lab.paths)
        _ = records.update { $0.releaseFloor = 2 }
        // Even a version newer than the running one cannot equal the floor in a normal check.
        let ordinary = await checker(lab.world, records: records).check()
        XCTAssertEqual(ordinary.outcome, .upToDate)
        await lab.expect(.open(lab.target), .replace(lab.target))
        let higher = try broken()
        _ = UpdateRecordsFile(paths: higher.paths).update { $0.releaseFloor = 3 }
        await higher.expect(.ineligible(higher.target), .replace(higher.target))
        XCTAssertNil(higher.record)
    }

    func testAWithdrawnOrWaitingOrOtherBuildIsNeverUsedForReplacement() async throws {
        for reason in ["withdrawn", "too_new", "not_current"] {
            let lab = try broken()
            lab.world.answer = { self.answer($0, stateSequence: 5, reason: reason) }
            await lab.expect(.ineligible(lab.target), .replace(lab.target))
            XCTAssertNil(lab.record)
            XCTAssertTrue(lab.proofs.isEmpty)
        }
        let lab = try broken()
        for pair in [UpdateIdentity.Pair(app: Self.cd(8), starter: lab.pair.starter),
                     UpdateIdentity.Pair(app: lab.pair.app, starter: Self.cd(8))] {
            let offer = await lab.checker.replacement(pair)
            XCTAssertNil(offer)
        }
        XCTAssertFalse(lab.world.requests.contains { $0.method == "POST" })
        clocks.wall = Self.published.addingTimeInterval(4 * 3600 - 1)
        await lab.expect(.ineligible(lab.target), .replace(lab.target))
        XCTAssertNil(lab.record)
    }

    func testRefusalAtTheFinalCheckUnderTheLockLeavesTheDamagedObjectInPlace() async throws {
        let lab = try broken()
        let before = PlacementObject.at(lab.target)
        var calls = 0
        lab.world.answer = { [paths = lab.paths] request in
            calls += 1
            if calls == 2 { XCTAssertNil(UpdateLockHold.take(paths, limit: 0)) }
            return self.answer(request, stateSequence: 5, reason: calls == 1 ? "ok" : "withdrawn")
        }
        await lab.expect(.ineligible(lab.target), .replace(lab.target))
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(PlacementObject.at(lab.target), before)
        XCTAssertNil(lab.record)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: UpdateStaging.placementRoot(lab.target).path), [])
    }

    func testTheStagedSelfCopyIsOnTheInstalledVolumeAndFullyChecked() async throws {
        let lab = try broken()
        await lab.expect(.open(lab.target), .replace(lab.target))
        let t = try XCTUnwrap(lab.record)
        var st = stat()
        XCTAssertEqual(stat(lab.system.path, &st), 0)
        XCTAssertEqual(t.stagingDevice, Int64(st.st_dev))
        XCTAssertTrue(t.other.hasPrefix(lab.system.path + "/"))
        let checks = ["/usr/bin/codesign", lab.checker.policy.appRequirement, lab.checker.policy.starterRequirement, "/usr/sbin/spctl"]
        for path in [lab.source.path, t.other] {
            XCTAssertEqual(lab.checked.filter { $0.1.hasPrefix(path) }.map { $0.0 }, checks)
        }
        for check in checks {
            let refused = try broken()
            refused.reject = { $0 == check && $1.path.contains("/unpacked/") }
            await refused.expect(.replacementFailed, .replace(refused.target))
            XCTAssertNil(refused.record)
            XCTAssertEqual(refused.identity(refused.target), .unknown)
        }
    }

    func testTheDamagedObjectIsRecordedByIdentityAndRemovedOnlyAfterProofC() async throws {
        let lab = try broken()
        let before = PlacementObject.at(lab.target)
        await lab.expect(.open(lab.target), .replace(lab.target))
        let t = try XCTUnwrap(lab.record)
        XCTAssertNil(t.previous)
        XCTAssertEqual(t.replacement, before)
        let other = URL(fileURLWithPath: t.other)
        let waiting = await proofC(lab, enabled: false)
        XCTAssertEqual(waiting, .waiting)
        UpdateStaging.cleanUp(lab.paths)
        XCTAssertEqual(PlacementObject.at(other), before)
        let done = await proofC(lab)
        XCTAssertEqual(done, .done)
        XCTAssertEqual(lab.record?.phase, .complete)
        XCTAssertEqual(PlacementObject.at(other), .absent)
    }

    func testAFailedProofPutsTheDamagedObjectBackAndNeverLaunchesIt() async throws {
        for first in [true, false] {
            let lab = try broken()
            let before = PlacementObject.at(lab.target)
            lab.proofA = !first
            lab.proofB = false
            await lab.expect(.replacementFailed, .replace(lab.target))
            XCTAssertEqual(lab.proofs, first ? ["A"] : ["A", "B"])
            XCTAssertEqual(PlacementObject.at(lab.target), before)
            XCTAssertEqual(lab.record?.phase, .rolledBack)
            let result = await proofC(lab)
            XCTAssertEqual(result, .replacementFailed)
            XCTAssertTrue(lab.selftests.isEmpty)
        }
    }

    func testPowerLossAfterTheExchangeIsRecoveredToTheProofs() async throws {
        let lab = try broken()
        lab.stop = "swapped"
        await lab.expect(.replacementFailed, .replace(lab.target))
        XCTAssertEqual(lab.record?.phase, .prepared)
        XCTAssertTrue(lab.proofs.isEmpty)
        let starter = lab.target.appendingPathComponent(UpdateStagedCheck.starterPath)
        XCTAssertEqual(lab.swapped().starterStart(executable: starter), .awaitingStarter)
        XCTAssertEqual(lab.proofs, ["A", "B"])
        XCTAssertEqual(lab.record?.phase, .verified)
        XCTAssertEqual(lab.swapped().recover(installed: lab.target), .awaitingStarter)
        XCTAssertEqual(lab.proofs, ["A", "B"])
    }

    func testPowerLossBeforeTheExchangeLeavesTheDamagedObjectAndRemovesTheStagedCopy() async throws {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target) // Same hashes on both sides, only the inode tells them apart.
        lab.adopt()
        lab.exit = PlacementProbeExit.notFound.rawValue
        let before = PlacementObject.at(lab.target)
        lab.stop = "prepared"
        await lab.expect(.replacementFailed, .replace(lab.target))
        let other = URL(fileURLWithPath: try XCTUnwrap(lab.record?.other))
        XCTAssertEqual(lab.identity(other), .pair(lab.pair))
        XCTAssertEqual(lab.swapped().recover(installed: lab.target), .rolledBack)
        XCTAssertEqual(PlacementObject.at(lab.target), before)
        XCTAssertEqual(PlacementObject.at(other), .absent)
        XCTAssertEqual(lab.record?.phase, .rolledBack)
        XCTAssertTrue(lab.proofs.isEmpty)
    }

    func testAnAmbiguousPreviousCopyIsKeptAndSaid() async throws {
        let lab = try broken()
        await lab.expect(.open(lab.target), .replace(lab.target))
        let other = URL(fileURLWithPath: try XCTUnwrap(lab.record?.other))
        try FileManager.default.moveItem(at: other, to: lab.root.appendingPathComponent("aside"))
        try lab.bundle(other)
        let before = PlacementObject.at(other)
        let result = await proofC(lab)
        XCTAssertEqual(result, .keptPrevious)
        XCTAssertEqual(lab.record?.ambiguousPrevious, true)
        XCTAssertEqual(lab.record?.phase, .complete)
        UpdateStaging.cleanUp(lab.paths)
        XCTAssertEqual(PlacementObject.at(other), before)
    }

    func testAnAbsentInstalledPathIsReplacedByAMoveIntoPlace() async throws {
        let lab = try broken()
        await lab.expect(.replace(lab.target))
        try FileManager.default.removeItem(at: lab.target)
        await lab.expect(.open(lab.target), .replace(lab.target))
        XCTAssertEqual(lab.record?.replacement, .absent)
        XCTAssertEqual(lab.identity(lab.target), .pair(lab.pair))
        let result = await proofC(lab)
        XCTAssertEqual(result, .done)
    }

    func testAFailedProofAtAnEmptyDestinationLeavesItEmpty() async throws {
        let lab = try broken()
        await lab.expect(.replace(lab.target))
        try FileManager.default.removeItem(at: lab.target)
        lab.proofB = false
        await lab.expect(.replacementFailed, .replace(lab.target))
        XCTAssertEqual(lab.record?.phase, .rolledBack)
        XCTAssertEqual(PlacementObject.at(lab.target), .absent)
        XCTAssertEqual(lab.proofs, ["A", "B"])
    }

    func testAnUnrecognizedInstalledObjectAfterPowerLossIsLeftAlone() async throws {
        let lab = try broken()
        lab.stop = "swapped"
        await lab.expect(.replacementFailed, .replace(lab.target))
        let other = URL(fileURLWithPath: try XCTUnwrap(lab.record?.other))
        let kept = PlacementObject.at(other)
        try FileManager.default.moveItem(at: lab.target, to: lab.root.appendingPathComponent("removed"))
        try lab.bundle(lab.target, damaged: true)
        let unexpected = PlacementObject.at(lab.target)
        XCTAssertEqual(lab.swapped().recover(installed: lab.target), .damaged)
        XCTAssertEqual(PlacementObject.at(lab.target), unexpected)
        XCTAssertEqual(PlacementObject.at(other), kept)
        XCTAssertTrue(lab.proofs.isEmpty)
    }

    func testAReplacementNeverRollsBackOnAStarterMismatch() async throws {
        let lab = try broken()
        await lab.expect(.open(lab.target), .replace(lab.target))
        let before = PlacementObject.at(lab.target)
        let result = await proofC(lab, mismatch: true)
        XCTAssertEqual(result, .damaged)
        XCTAssertEqual(lab.record?.phase, .damaged)
        XCTAssertEqual(PlacementObject.at(lab.target), before)
        XCTAssertEqual(lab.record?.swapBacks, 0)
    }
}
