import Darwin
import ServiceManagement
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
        var exit: Int32? = PlacementProbeExit(status: .enabled).rawValue
        /// This lab's own record of placed copies (never the process-wide one).
        let placed = AppPlacement.PlacedCopies()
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

        func saveSetup(completed: Bool, registrationRequested: Bool? = nil) {
            var record = AppOnboarding()
            record.termsAccepted = AppOnboarding.termsVersion
            record.warningAccepted = AppOnboarding.warningVersion
            record.setupCompleted = completed
            record.registrationRequested = registrationRequested
            XCTAssertTrue(JSONFile.write(record, to: paths.onboarding))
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
                return self.exit
            }
            placement.placedCopies = placed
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
        XCTAssertTrue(lab.selftests.isEmpty)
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

    func testAnInstalledCopyOpensBeforeBackgroundRegistration() async throws {
        for status in [SMAppService.Status.notFound, .notRegistered] {
            let lab = try PlacementLab(self)
            try lab.bundle(lab.target)
            lab.exit = PlacementProbeExit(status: status).rawValue
            await lab.expect(.open(lab.target))
            XCTAssertEqual(lab.selftests.map(\.path), [lab.target.path])
            XCTAssertNil(lab.record)
            XCTAssertTrue(lab.world.requests.isEmpty)
        }
    }

    func testABackgroundItemNotFoundOutranksAPassingSelftest() async throws {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target)
        lab.adopt()
        lab.exit = 2 // An older installed starter's .notFound response.
        await lab.expect(.replace(lab.target))
        XCTAssertEqual(lab.selftests.count, 1)
        lab.exit = PlacementProbeExit(status: .enabled).rawValue
        await lab.expect(.open(lab.target), .replace(lab.target))
        XCTAssertNil(lab.record, "the installed app recovered before the press")
    }

    func testNotFoundStillMeansDamageWhileRegistrationIsExpected() async throws {
        for completed in [true, false] {
            let lab = try PlacementLab(self)
            lab.adopt()
            lab.saveSetup(completed: completed, registrationRequested: completed ? nil : true)
            lab.exit = PlacementProbeExit(status: .notFound).rawValue
            var placement = lab.placement()
            placement.quarantined = { _ in XCTFail("damage reached quarantine"); return true }
            let move = await placement.run(.move(lab.target))
            XCTAssertEqual(move, .moveFailed)
            let installed = await placement.run(.inspect)
            XCTAssertEqual(installed, .replace(lab.target))
            XCTAssertEqual(lab.selftests.map(\.path), [lab.target.path, lab.target.path])
            XCTAssertEqual(lab.identity(lab.source), .pair(lab.pair))
        }
    }

    func testPlacementRefusesNotFoundWhileAnotherCopyIsSavingRegistration() async throws {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target)
        lab.adopt()
        lab.saveSetup(completed: false, registrationRequested: false)
        // Stand in for a different process holding the old reset, without a local pending save.
        let pending = try XCTUnwrap(FileLock(lab.paths.onboarding, exclusive: false, blocking: false, createFolder: false))
        lab.exit = PlacementProbeExit(status: .notFound).rawValue
        await lab.expect(.replace(lab.target))
        lab.exit = PlacementProbeExit(status: .notRegistered).rawValue
        await lab.expect(.open(lab.target))
        pending.unlock()
        lab.exit = PlacementProbeExit(status: .notFound).rawValue
        await lab.expect(.open(lab.target))
    }

    func testUnreadableLeaveOrOnboardingPreventsTheMove() async throws {
        for status in [SMAppService.Status.notFound, .notRegistered] {
            for brokenLeave in [true, false] {
                let lab = try PlacementLab(self)
                lab.adopt()
                lab.saveSetup(completed: false, registrationRequested: false)
                try Data("broken".utf8).write(to: brokenLeave ? lab.paths.leave : lab.paths.onboarding)
                lab.exit = PlacementProbeExit(status: status).rawValue
                await lab.expect(.moveFailed, .move(lab.target))
                XCTAssertEqual(PlacementObject.at(lab.target), .absent)
                XCTAssertEqual(lab.identity(lab.source), .pair(lab.pair))
                try lab.bundle(lab.target)
                await lab.expect(.replace(lab.target))
            }
        }
    }

    func testOnlyACommittedLeaveForThisInstallationExcusesNotFoundBeforeReset() async throws {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target)
        lab.adopt()
        lab.saveSetup(completed: true)
        let adoption = try XCTUnwrap(JSONFile.read(Adoption.self, at: lab.paths.adoption).value)
        lab.exit = PlacementProbeExit(status: .notFound).rawValue
        var record = AppLeaveRecord(phase: .stopping, started: Date(), phaseAt: Date(),
                                    executable: adoption.executable, dataRoot: adoption.dataRoot)
        XCTAssertTrue(JSONFile.write(record, to: lab.paths.leave))
        await lab.expect(.replace(lab.target))
        record.phase = .done
        record.dataRoot = "/another"
        XCTAssertTrue(JSONFile.write(record, to: lab.paths.leave))
        await lab.expect(.replace(lab.target))
        record.dataRoot = adoption.dataRoot
        XCTAssertTrue(JSONFile.write(record, to: lab.paths.leave))
        await lab.expect(.open(lab.target))
    }

    func testAnUnreadableAdoptionRecordDoesNotExcuseNotFound() async throws {
        let lab = try PlacementLab(self)
        try lab.bundle(lab.target)
        try Data("broken".utf8).write(to: lab.paths.adoption)
        lab.exit = PlacementProbeExit(status: .notFound).rawValue
        await lab.expect(.replace(lab.target))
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
            XCTAssertEqual(lab.selftests, [target])
            XCTAssertEqual(lab.identity(target), .pair(lab.pair))
            XCTAssertEqual(PlacementObject.at(UpdateStaging.placementRoot(target)), .absent)
            XCTAssertEqual(PlacementObject.at(lab.source), .absent)
            XCTAssertTrue(lab.world.requests.isEmpty)
            await lab.expect(.installed, from: target)
            XCTAssertEqual(lab.world.requests.map(\.method), ["GET"])
        }
    }

    func testFailedOrUnreadableStarterProbeBlocksMoveAndInstalledCopy() async throws {
        for status: Int32? in [1, PlacementProbeExit.unreadable.rawValue, ProofGuard.failed, ProofDeadline.exitCode, nil] {
            let lab = try PlacementLab(self)
            lab.exit = status
            var placement = lab.placement()
            placement.quarantined = { _ in XCTFail("failed probe reached quarantine"); return true }
            let move = await placement.run(.move(lab.target))
            XCTAssertEqual(move, .moveFailed)
            let retry = await placement.run(.inspect)
            XCTAssertEqual(retry, .replace(lab.target))
            XCTAssertEqual(lab.selftests.map(\.path), [lab.target.path, lab.target.path])
            XCTAssertEqual(lab.identity(lab.source), .pair(lab.pair))
        }
    }

    func testFreshMoveRejectsAReplacementOrChangedSignatureDuringSelftest() async throws {
        for replace in [true, false] {
            let lab = try PlacementLab(self)
            var placement = lab.placement()
            placement.selftest = { app in
                XCTAssertEqual(app, lab.target)
                XCTAssertEqual(lab.identity(app), .pair(lab.pair))
                do {
                    if replace {
                        try FileManager.default.moveItem(at: app, to: lab.root.appendingPathComponent("saved.app"))
                        try lab.bundle(app)
                    } else {
                        try Data("changed".utf8).write(to: app.appendingPathComponent("signature"))
                    }
                } catch { XCTFail("\(error)") }
                return 0
            }
            let result = await placement.run(.move(lab.target))
            XCTAssertEqual(result, .moveFailed)
            XCTAssertEqual(lab.identity(lab.source), .pair(lab.pair))
        }
    }

    // The owner's narrow exception: the moved copy's quarantine goes only after every check, so macOS asks once.
    final class Seen: @unchecked Sendable { var events: [String] = [] }

    func testAFreshMoveRemovesTheCopysQuarantineOnlyAfterItsChecks() async throws {
        for status in [SMAppService.Status.notFound, .notRegistered, .enabled, .requiresApproval] {
            let lab = try PlacementLab(self)
            lab.readOnly = true
            lab.exit = PlacementProbeExit(status: status).rawValue
            let seen = Seen()
            var placement = lab.placement()
            let selftest = placement.selftest
            placement.selftest = { app in seen.events.append("selftest"); return selftest(app) }
            placement.quarantined = { app in XCTAssertEqual(app, lab.target); seen.events.append("look"); return true }
            placement.clearQuarantine = { app in XCTAssertEqual(app, lab.target); seen.events.append("clear"); return true }
            let result = await placement.run(.move(lab.target))
            XCTAssertEqual(result, .open(lab.target))
            XCTAssertEqual(lab.selftests, [lab.target])
            XCTAssertEqual(seen.events, ["selftest", "look", "clear"])
        }
    }

    func testMoveAndRetryAfterLeaveOpenAndClearThePlacedCopyOnce() async throws {
        for status in [SMAppService.Status.notFound, .notRegistered] {
            for retry in [false, true] {
                let lab = try PlacementLab(self)
                lab.adopt()
                // The original leave saved only the reset. New leaves also clear registrationRequested.
                lab.saveSetup(completed: false, registrationRequested: retry ? false : nil)
                lab.readOnly = true
                var placement = lab.placement()
                let seen = Seen()
                placement.quarantined = { app in XCTAssertEqual(app, lab.target); seen.events.append("look"); return true }
                placement.clearQuarantine = { app in XCTAssertEqual(app, lab.target); seen.events.append("clear"); return true }
                if retry {
                    lab.exit = PlacementProbeExit.unreadable.rawValue
                    let failed = await placement.run(.move(lab.target))
                    XCTAssertEqual(failed, .moveFailed)
                    XCTAssertTrue(seen.events.isEmpty)
                }
                lab.exit = PlacementProbeExit(status: status).rawValue
                let result = await placement.run(retry ? .inspect : .move(lab.target))
                XCTAssertEqual(result, .open(lab.target))
                XCTAssertEqual(lab.selftests.map(\.path), Array(repeating: lab.target.path, count: retry ? 2 : 1))
                XCTAssertEqual(seen.events, ["look", "clear"])
                XCTAssertEqual(lab.identity(lab.source), .pair(lab.pair))
                XCTAssertTrue(lab.world.requests.isEmpty)
            }
        }
    }

    func testInstalledCopyOpensAfterLeaveWithTheOriginalSetupReset() async throws {
        for status in [SMAppService.Status.notFound, .notRegistered] {
            let lab = try PlacementLab(self)
            try lab.bundle(lab.target)
            lab.adopt()
            lab.saveSetup(completed: false) // Existing onboarding.json, written before registrationRequested.
            lab.exit = PlacementProbeExit(status: status).rawValue
            var placement = lab.placement()
            placement.clearQuarantine = { _ in XCTFail("another process placed this copy"); return false }
            let result = await placement.run(.inspect)
            XCTAssertEqual(result, .open(lab.target))
            XCTAssertEqual(lab.selftests.map(\.path), [lab.target.path])
            XCTAssertTrue(lab.world.requests.isEmpty)
        }
    }

    func testNothingIsRemovedWhenTheSelfCheckFails() async throws {
        let lab = try PlacementLab(self)
        lab.exit = 1
        let seen = Seen()
        var placement = lab.placement()
        placement.quarantined = { _ in seen.events.append("look"); return true }
        placement.clearQuarantine = { _ in seen.events.append("clear"); return true }
        let result = await placement.run(.move(lab.target))
        XCTAssertEqual(result, .moveFailed)
        XCTAssertFalse(seen.events.contains("clear"))
    }

    func testNothingIsRemovedWhenTheCopyChangesRightBeforeTheRemoval() async throws {
        for replace in [true, false] {
            let lab = try PlacementLab(self)
            let seen = Seen()
            var placement = lab.placement()
            placement.quarantined = { app in
                do {
                    if replace {
                        try FileManager.default.moveItem(at: app, to: lab.root.appendingPathComponent("saved.app"))
                        try lab.bundle(app)
                    } else {
                        try Data("changed".utf8).write(to: app.appendingPathComponent("signature"))
                    }
                } catch { XCTFail("\(error)") }
                return true
            }
            placement.clearQuarantine = { _ in seen.events.append("clear"); return true }
            let result = await placement.run(.move(lab.target))
            XCTAssertEqual(result, .moveFailed)
            XCTAssertTrue(seen.events.isEmpty)
        }
    }

    func testNothingIsRemovedForACopyOutsideTheTeam() async throws {
        let lab = try PlacementLab(self)
        let seen = Seen()
        var placement = lab.placement()
        placement.belongs = { _, _ in false }
        placement.quarantined = { _ in true }
        placement.clearQuarantine = { _ in seen.events.append("clear"); return true }
        let result = await placement.run(.move(lab.target))
        XCTAssertEqual(result, .moveFailed)
        XCTAssertTrue(seen.events.isEmpty)
    }

    func testNothingIsRemovedWithoutAQuarantineAndAFailedRemovalStillOpens() async throws {
        for (has, removes) in [(false, true), (true, false)] {
            let lab = try PlacementLab(self)
            let seen = Seen()
            var placement = lab.placement()
            placement.quarantined = { _ in has }
            placement.clearQuarantine = { _ in seen.events.append("clear"); return removes }
            let result = await placement.run(.move(lab.target))
            XCTAssertEqual(result, .open(lab.target))
            XCTAssertEqual(seen.events, has ? ["clear"] : [])
        }
    }

    /// Real attributes on scratch files: every item of the copy loses its quarantine, and a file outside the copy,
    /// reached through a link inside it, keeps its own.
    func testTheRemovalStaysInsideTheCopyAndNeverFollowsALink() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("placement-qtn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let copy = root.appendingPathComponent("Briglia.app"), outside = root.appendingPathComponent("outside")
        let inner = copy.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let file = inner.appendingPathComponent("Briglia"), foreign = outside.appendingPathComponent("keep")
        try Data("x".utf8).write(to: file)
        try Data("y".utf8).write(to: foreign)
        try FileManager.default.createSymbolicLink(at: copy.appendingPathComponent("Contents/link"), withDestinationURL: outside)
        let value = "0183;00000000;;00000000-0000-0000-0000-000000000000"
        for url in [copy, inner, file, foreign, outside] {
            XCTAssertEqual(setxattr(url.path, "com.apple.quarantine", value, value.utf8.count, 0, 0), 0)
        }
        XCTAssertTrue(AppPlacement.hasQuarantine(copy))
        XCTAssertTrue(AppPlacement.removeQuarantine(under: copy))
        for url in [copy, inner, file] { XCTAssertFalse(AppPlacement.hasQuarantine(url), url.path) }
        XCTAssertTrue(AppPlacement.hasQuarantine(outside))
        XCTAssertTrue(AppPlacement.hasQuarantine(foreign))
    }

    func testTryAgainAfterAFailedSelfCheckRemovesTheQuarantineOfThisPlacementsCopy() async throws {
        let lab = try PlacementLab(self)
        let seen = Seen()
        var placement = lab.placement()
        placement.quarantined = { _ in true }
        placement.clearQuarantine = { app in XCTAssertEqual(app, lab.target); seen.events.append("clear"); return true }
        lab.exit = 1
        let first = await placement.run(.move(lab.target))
        XCTAssertEqual(first, .moveFailed)
        XCTAssertTrue(seen.events.isEmpty)
        lab.exit = PlacementProbeExit(status: .notFound).rawValue
        let retry = await placement.run(.inspect)
        XCTAssertEqual(retry, .open(lab.target))
        XCTAssertEqual(seen.events, ["clear"])
    }

    func testTryAgainNeverRemovesTheQuarantineOfACopyThisProcessDidNotPlace() async throws {
        let lab = try PlacementLab(self)
        let seen = Seen()
        var mover = lab.placement()
        lab.exit = 1
        let first = await mover.run(.move(lab.target))
        XCTAssertEqual(first, .moveFailed)
        // Another process (a relaunch) has its own, empty record.
        mover.placedCopies = AppPlacement.PlacedCopies()
        mover.quarantined = { _ in true }
        mover.clearQuarantine = { _ in seen.events.append("clear"); return true }
        lab.exit = 0
        let retry = await mover.run(.inspect)
        XCTAssertEqual(retry, .open(lab.target))
        XCTAssertTrue(seen.events.isEmpty)
    }

    func testTryAgainRefusesItsOwnCopyChangedSinceThePlacement() async throws {
        let lab = try PlacementLab(self)
        let seen = Seen()
        var placement = lab.placement()
        placement.clearQuarantine = { _ in seen.events.append("clear"); return true }
        lab.exit = 1
        let first = await placement.run(.move(lab.target))
        XCTAssertEqual(first, .moveFailed)
        lab.exit = 0
        placement.quarantined = { app in
            do { try Data("changed".utf8).write(to: app.appendingPathComponent("signature")) } catch { XCTFail("\(error)") }
            return true
        }
        let retry = await placement.run(.inspect)
        XCTAssertNotEqual(retry, .open(lab.target))
        XCTAssertTrue(seen.events.isEmpty)
    }

    func testMoveLeavesAnExistingEmptyPlacementRootAlone() async throws {
        let lab = try PlacementLab(self)
        let root = UpdateStaging.placementRoot(lab.target)
        XCTAssertEqual(mkdir(root.path, 0o700), 0)
        let before = try XCTUnwrap(PlacementObject.at(root))
        await lab.expect(.open(lab.target), .move(lab.target))
        XCTAssertEqual(PlacementObject.at(root), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testMoveLeavesANonemptyPlacementRootAlone() async throws {
        let lab = try PlacementLab(self)
        let root = UpdateStaging.placementRoot(lab.target)
        var placement = lab.placement()
        placement.readOnly = { _ in
            XCTAssertEqual(mkdir(root.appendingPathComponent("keep").path, 0o700), 0)
            return true
        }
        let result = await placement.run(.move(lab.target))
        XCTAssertEqual(result, .open(lab.target))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["keep"])
    }

    func testMoveDoesNotRemoveASubstitutedRootOrFollowALink() async throws {
        for link in [true, false] {
            let lab = try PlacementLab(self)
            let root = UpdateStaging.placementRoot(lab.target)
            let saved = lab.system.appendingPathComponent("saved")
            var placement = lab.placement()
            placement.readOnly = { _ in
                XCTAssertEqual(rename(root.path, saved.path), 0)
                if link {
                    XCTAssertEqual(symlink(saved.path, root.path), 0)
                } else {
                    XCTAssertEqual(mkdir(root.path, 0o700), 0)
                }
                return true
            }
            let result = await placement.run(.move(lab.target))
            XCTAssertEqual(result, .open(lab.target))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: saved.path), [])
            var st = stat()
            XCTAssertEqual(lstat(root.path, &st), 0)
            XCTAssertEqual(st.st_mode & S_IFMT, link ? S_IFLNK : S_IFDIR)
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
