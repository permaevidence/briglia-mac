import Darwin
import XCTest
import StarterCore
@testable import HostKit

extension UpdateCheckTests {
    /// Plain directories and a file standing in for each signature. No program is launched.
    /// The authority signs the same state, manifest and nonce-bound answers as in UpdateCheckTests.
    final class PlacementLab: @unchecked Sendable {
        let root: URL
        let paths: HostPaths
        let system: URL
        let personal: URL
        let source: URL
        let target: URL
        let world = World()
        let checker: UpdateChecker
        let pair: UpdateIdentity.Pair
        let digest: String
        var writable = true
        var readOnly = false
        var exit: Int32? = 0
        var notFound = false
        var selftests: [URL] = []
        var proofA = true
        var proofB = true
        var proofs: [String] = []
        var checked: [(String, String)] = []
        var reject: (String, URL) -> Bool = { _, _ in false }
        var stop: String?
        var record: UpdateTransaction? { UpdateTransactionFile.read(paths).value }

        init(_ test: UpdateCheckTests) throws {
            let real = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
            defer { free(real) }
            let folder = URL(fileURLWithPath: String(cString: real)).appendingPathComponent("briglia-placement-\(UUID().uuidString)")
            root = folder
            test.addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
            paths = HostPaths(support: folder.appendingPathComponent("support/host"))
            system = folder.appendingPathComponent("Applications")
            personal = folder.appendingPathComponent("Home/Applications")
            source = folder.appendingPathComponent("Downloads/Briglia.app")
            target = system.appendingPathComponent("Briglia.app")
            let manifest = test.manifest(2)
            pair = .init(app: manifest.app, starter: manifest.starter)
            digest = manifest.digest
            test.oneProduct(world)
            checker = test.checker(world, records: UpdateRecordsFile(paths: paths), policy: test.policy(buildSequence: 2, buildVersion: "1.0.2"))
            for dir in [system, personal.deletingLastPathComponent(), paths.support] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try bundle(source)
        }

        func bundle(_ app: URL, damaged: Bool = false) throws {
            let contents = app.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": checker.policy.bundleID, "CFBundleShortVersionString": "1.0.2", "CFBundleVersion": "200"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
            try Data((damaged ? "broken" : "signed").utf8).write(to: app.appendingPathComponent("signature"))
        }

        func adopt() {
            let adoption = Adoption(executable: root.appendingPathComponent("bin/briglia-placement-test").path,
                                    dataRoot: root.appendingPathComponent("xdg/data").path)
            XCTAssertTrue(JSONFile.write(adoption, to: paths.adoption))
        }

        func identity(_ app: URL) -> UpdateIdentity.Look {
            guard PlacementObject.at(app) != .absent else { return .absent }
            return (try? Data(contentsOf: app.appendingPathComponent("signature"))) == Data("signed".utf8) ? .pair(pair) : .unknown
        }

        func swapped() -> UpdateSwapper {
            let proofs = UpdateProofs(starter: { app in
                XCTAssertEqual(self.identity(app), .pair(self.pair))
                self.proofs.append("A")
                return self.proofA
            }, window: { app, txn, hash, requirement in
                XCTAssertEqual(self.identity(app), .pair(self.pair))
                XCTAssertEqual(txn, self.record?.txn)
                XCTAssertEqual(hash, self.pair.app)
                XCTAssertEqual(requirement, self.checker.policy.appRequirement)
                self.proofs.append("B")
                return self.proofB
            })
            let swapper = UpdateSwapper(paths: paths, policy: checker.policy, proofs: proofs, now: { self.checker.wallClock() })
            swapper.identity = { self.identity($0) }
            swapper.stopAt = { self.stop == $0 }
            return swapper
        }

        func placement(from app: URL? = nil) -> AppPlacement {
            var tools = UpdateTools { program, args, _ in
                let url = URL(fileURLWithPath: args.last!)
                self.checked.append((program, url.path))
                if self.reject(program, url) { return (1, "", "") }
                if program == "/usr/bin/codesign" {
                    XCTAssertEqual(Array(args.dropLast()), ["--verify", "--deep", "--strict"])
                    return (self.identity(url) == .pair(self.pair) ? 0 : 1, "", "")
                }
                XCTAssertEqual(program, "/usr/sbin/spctl")
                XCTAssertEqual(Array(args.dropLast()), ["--assess", "--type", "execute", "--raw"])
                let verdict: [String: Any] = ["assessment:verdict": true,
                    "assessment:authority": ["assessment:authority:source": "Notarized Developer ID"]]
                let data = try! PropertyListSerialization.data(fromPropertyList: verdict, format: .xml, options: 0)
                return (0, String(decoding: data, as: UTF8.self), "")
            }
            tools.signature = { url, requirement in
                let starter = url.lastPathComponent == "BrigliaHost"
                XCTAssertEqual(requirement, starter ? self.checker.policy.starterRequirement : self.checker.policy.appRequirement)
                self.checked.append((requirement, url.path))
                return (!self.reject(requirement, url), starter ? self.pair.starter : self.pair.app)
            }
            var placement = AppPlacement(source: app ?? source, bundleVersion: 200, system: system, personal: personal,
                                         checker: checker, swapper: swapped(), tools: tools)
            placement.belongs = { url, _ in FileManager.default.fileExists(atPath: url.appendingPathComponent("signature").path) }
            placement.running = { $0 == self.pair.app && $1 == self.checker.policy.appRequirement }
            placement.writable = { _ in self.writable }
            placement.readOnly = { _ in self.readOnly }
            placement.selftest = { url in
                self.selftests.append(url)
                return self.notFound ? 2 : self.exit
            }
            return placement
        }

        func expect(_ expected: PlacementResult, _ request: PlacementRequest = .inspect, from app: URL? = nil,
                    file: StaticString = #filePath, line: UInt = #line) async {
            let result = await placement(from: app).run(request)
            XCTAssertEqual(result, expected, file: file, line: line)
        }
    }

    func testADraggedCopyChecksItsOwnBuildUntilAdoption() async throws {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target)
        await lab.expect(.installed, from: lab.target)
        XCTAssertEqual(lab.world.requests.map(\.url), [lab.checker.policy.stateURL("briglia-mac")])

        lab.adopt()
        lab.world.stateStatus["briglia-mac"] = 503
        var adopted = lab.placement(from: lab.target)
        adopted.running = { _, _ in XCTFail("an adopted installation skips the self check"); return false }
        let result = await adopted.run(.inspect)
        XCTAssertEqual(result, .installed)
        XCTAssertEqual(lab.world.requests.count, 1)
        XCTAssertTrue(lab.checked.isEmpty)
        XCTAssertTrue(lab.selftests.isEmpty)
    }

    func testADraggedCopyOnACleanMacWaitsUntilOnlineAndPromoted() async throws {
        let lab = try PlacementLab(self)
        let app = lab.personal.appendingPathComponent("Briglia.app")
        try lab.bundle(app)
        try FileManager.default.removeItem(at: lab.paths.support.deletingLastPathComponent())
        lab.world.stateStatus["briglia-mac"] = 503
        await lab.expect(.offline, from: app)
        lab.world.stateStatus.removeAll()
        await lab.expect(.installed, from: app)
        XCTAssertEqual(lab.world.requests.map(\.method), ["GET", "GET"])
    }

    func testALinkIntoApplicationsIsNotAnInstalledCopy() async throws {
        let lab = try PlacementLab(self)
        let link = lab.system.appendingPathComponent("Linked.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: lab.source)
        await lab.expect(.move(lab.target), from: link)
        XCTAssertTrue(lab.selftests.isEmpty)
    }

    func testTheFirstTeamCopyWinsEvenUnderAnotherName() async throws {
        let lab = try PlacementLab(self)
        let renamed = lab.system.appendingPathComponent("Earlier.app", isDirectory: true)
        let personal = lab.personal.appendingPathComponent("Briglia.app", isDirectory: false)
        try FileManager.default.createDirectory(at: lab.target, withIntermediateDirectories: true) // unrelated
        try lab.bundle(renamed)
        try lab.bundle(personal, damaged: true)
        let answer = await lab.placement().run(.inspect)
        guard case .open(let app) = answer else { return XCTFail("expected the healthy system copy") }
        XCTAssertEqual(app.path, renamed.path)
        XCTAssertEqual(lab.selftests.map(\.path), [renamed.path])
        XCTAssertTrue(lab.world.requests.isEmpty)
        try FileManager.default.removeItem(at: renamed)
        await lab.expect(.replace(personal))
    }

    func testAMoveRefusesAnUnverifiedSourceAndNeverOverwritesAnUnrelatedApp() async throws {
        let lab = try PlacementLab(self)
        lab.reject = { check, _ in check == "/usr/sbin/spctl" }
        await lab.expect(.moveFailed, .move(lab.target))
        XCTAssertEqual(PlacementObject.at(lab.target), .absent)
        lab.reject = { _, _ in false }
        try FileManager.default.createDirectory(at: lab.target, withIntermediateDirectories: true)
        let foreign = PlacementObject.at(lab.target)
        await lab.expect(.moveFailed, .move(lab.target))
        XCTAssertEqual(PlacementObject.at(lab.target), foreign)
        XCTAssertEqual(lab.identity(lab.source), .pair(lab.pair))
    }

    func testAnInstalledCopyFailingItsSignatureIsBroken() async throws {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target, damaged: true)
        await lab.expect(.replace(lab.target))
        try lab.bundle(lab.target)
        for requirement in [lab.checker.policy.appRequirement, lab.checker.policy.starterRequirement] {
            lab.reject = { check, _ in check == requirement }
            await lab.expect(.replace(lab.target))
        }
        XCTAssertTrue(lab.selftests.isEmpty)
        XCTAssertTrue(lab.world.requests.isEmpty)
    }

    func testASelftestThatFailsOrNeverAnswersIsBroken() async throws {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target)
        for status: Int32? in [1, nil] {
            lab.exit = status
            await lab.expect(.replace(lab.target))
        }
        XCTAssertEqual(lab.selftests.map(\.path), [lab.target.path, lab.target.path])
    }

    func testABackgroundItemNotFoundOutranksAPassingSelftest() async throws {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target)
        lab.notFound = true
        await lab.expect(.replace(lab.target))
        XCTAssertEqual(lab.selftests.count, 1)
        lab.notFound = false
        await lab.expect(.open(lab.target), .replace(lab.target))
        XCTAssertNil(lab.record, "the installed app recovered before the press")
    }

    func testAnUnrecoverableTransactionOutranksAPassingSelftest() async throws {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target)
        let build = UpdateTransaction.Build(appCDHash: Self.cd(9), starterCDHash: Self.cd(8), version: "1.0.1", sequence: 1)
        let t = UpdateTransaction(txn: "interrupted", previous: build, new: build, installed: lab.target.path,
                                  other: lab.root.appendingPathComponent("missing").path, phase: .exchanged, started: clocks.wall)
        XCTAssertTrue(UpdateTransactionFile.write(t, lab.paths))
        await lab.expect(.replace(lab.target))
        XCTAssertEqual(lab.record?.phase, .damaged)
        await lab.expect(.open(lab.target), .replace(lab.target))
        XCTAssertEqual(lab.record?.phase, .verified)
    }

    func testWithNoInstalledCopyTheCopyMovesToApplicationsOrTheUsersOwn() async throws {
        for system in [true, false] {
            let lab = try PlacementLab(self)
            lab.writable = system
            let target = system ? lab.target : lab.personal.appendingPathComponent("Briglia.app")
            await lab.expect(.move(target))
            XCTAssertEqual(PlacementObject.at(target), .absent)
            await lab.expect(.open(target), .move(target))
            XCTAssertEqual(lab.identity(target), .pair(lab.pair))
            XCTAssertEqual(PlacementObject.at(lab.source), .absent)
            XCTAssertTrue(lab.world.requests.isEmpty)
            await lab.expect(.installed, from: target)
            XCTAssertEqual(lab.world.requests.map(\.method), ["GET"])
        }
    }

    func testACopyOnAReadOnlyDiskIsCopiedNotMoved() async throws {
        let lab = try PlacementLab(self)
        lab.readOnly = true
        await lab.expect(.open(lab.target), .move(lab.target))
        XCTAssertEqual(lab.identity(lab.target), .pair(lab.pair))
        XCTAssertEqual(lab.identity(lab.source), .pair(lab.pair))
    }

    func testOfflineTheMoveHappensAndSetupWaitsForTheConnection() async throws {
        let lab = try PlacementLab(self)
        lab.world.stateStatus["briglia-mac"] = 503
        await lab.expect(.open(lab.target), .move(lab.target))
        await lab.expect(.offline, from: lab.target)
        lab.world.stateStatus.removeAll()
        await lab.expect(.installed, from: lab.target)
        XCTAssertEqual(lab.world.requests.map(\.method), ["GET", "GET"])
    }

    func testAnAdoptedInstallationIsNeverBlockedByTheSelfCheck() async throws {
        let lab = try PlacementLab(self)
        await lab.expect(.open(lab.target), .move(lab.target))
        lab.adopt()
        lab.world.stateStatus["briglia-mac"] = 503
        await lab.expect(.installed, from: lab.target)
        XCTAssertTrue(lab.world.requests.isEmpty)
    }

    func testTheMovedBuildMustAppearInTheSignedStateAndNotBeWithdrawn() async throws {
        let lab = try PlacementLab(self)
        await lab.expect(.open(lab.target), .move(lab.target))
        await expectUnreleasedAndWithdrawnBuildsBlocked(lab)
    }

    func testADraggedBuildMustAppearInTheSignedStateAndNotBeWithdrawn() async throws {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target)
        await expectUnreleasedAndWithdrawnBuildsBlocked(lab)
    }

    private func expectUnreleasedAndWithdrawnBuildsBlocked(_ lab: PlacementLab) async {
        lab.world.states["briglia-mac"] = signState(stateJSON(sequence: 6, promoted: [promotion(1)]))
        await lab.expect(.notPromoted, from: lab.target)
        let withdrawn: [String: Any] = ["version": "1.0.2", "sequence": 2, "manifest_sha256": lab.digest, "reason": "bad build"]
        lab.world.states["briglia-mac"] = signState(stateJSON(sequence: 7, promoted: [promotion(1), promotion(2)], withdrawn: [withdrawn]))
        await lab.expect(.withdrawn, from: lab.target)
        XCTAssertEqual(lab.world.requests.map(\.method), ["GET", "GET"])
    }
}
