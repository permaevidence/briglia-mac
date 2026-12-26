#if DEBUG && !TESTER
import Darwin
import Foundation
import os
import StarterCore
import XCTest
@testable import HostKit

final class AssistantDisplayOriginTests: XCTestCase {
    private struct Fixture: Sendable {
        static let hash = String(repeating: "a1", count: 20)
        let home: URL
        let program: URL
        let data: URL
        let record: URL
        let adoption: Adoption

        var facts: Snapshot.AdoptionFacts {
            .init(executable: program.path, dataRoot: data.path, hostedConsent: true,
                  hostedEstablished: true, permissionsPassed: "full", cliVersion: "1.0")
        }

        func write(_ value: Adoption) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try replace(encoder.encode(value), at: record, mode: 0o600)
        }

        func replace(_ bytes: Data, at url: URL, mode: mode_t) throws {
            try bytes.write(to: url, options: .atomic)
            XCTAssertEqual(chmod(url.path, mode), 0)
        }

        func read(_ hash: @escaping @Sendable (URL) -> String? = { _ in Fixture.hash }) -> AssistantDisplayOrigin? {
            AssistantDisplayOrigin.acquire(temporaryHome: home, readHash: hash)
        }

        func expectRefusal() {
            XCTAssertNil(read { _ in
                XCTFail("Invalid local evidence reached the hash reader")
                return Fixture.hash
            })
        }
    }

    private func fixture() throws -> Fixture {
        XCTAssertFalse(Thread.isMainThread)
        let fm = FileManager.default
        let base = try XCTUnwrap(realpath(fm.temporaryDirectory.path, nil))
        defer { free(base) }
        let home = URL(fileURLWithPath: String(cString: base), isDirectory: true)
            .appendingPathComponent("display-origin-K-" + UUID().uuidString, isDirectory: true)
        let mode: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: mode)
        addTeardownBlock { try FileManager.default.removeItem(at: home) }
        let paths = HostPaths.standard(home: home)
        let program = CLIProofFiles.Ownership.executable(home: home)
        let bin = program.deletingLastPathComponent()
        let data = URL(fileURLWithPath: CLIProofFiles.Ownership.dataRoot(home: home), isDirectory: true)
        for folder in [paths.support, home.appendingPathComponent(".local"), data, bin,
                       bin.appendingPathComponent(CLIPaths.bundleName)] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: mode)
        }
        var adoption = Adoption(executable: program.path, dataRoot: data.path, hostedConsent: true,
                                hostedEstablished: true, permissionsPassed: "full")
        adoption.adoptionID = String(repeating: "b2", count: 16)
        let f = Fixture(home: home, program: program, data: data, record: paths.adoption, adoption: adoption)
        try f.replace(Data("inert".utf8), at: program, mode: 0o700)
        try f.write(adoption)
        return f
    }

    func testDisplayOriginStableLocalReadAndWindowComparison() async throws {
        let f = try fixture()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let origin = try XCTUnwrap(f.read { url in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertTrue(url.path.utf8.elementsEqual(f.program.path.utf8))
            reads.withLock { $0 += 1 }
            return Fixture.hash
        })
        XCTAssertEqual(origin.adoptionID, f.adoption.adoptionID)
        XCTAssertEqual(origin.installedCDHash, Fixture.hash)
        XCTAssertTrue(origin.executable.utf8.elementsEqual(f.program.path.utf8))
        XCTAssertTrue(origin.dataRoot.utf8.elementsEqual(f.data.path.utf8))
        XCTAssertTrue(origin.hostedConsent && origin.hostedEstablished)
        XCTAssertEqual(origin.permissionsPassed, "full")
        XCTAssertTrue(origin.matches(f.facts))
        var noVersion = f.facts
        noVersion.cliVersion = nil
        XCTAssertTrue(origin.matches(noVersion))
        XCTAssertTrue(origin.revalidate())
        XCTAssertTrue(origin.revalidate())
        XCTAssertEqual(reads.withLock { $0 }, 3)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.record.deletingLastPathComponent().path),
                       ["adoption.json"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.data.path), [])
    }

    func testDisplayOriginRefusesAnotherBuildsInstallation() async throws {
        let f = try fixture()
        #if LAB
        let program = CLIPaths.binFolder(home: f.home).appendingPathComponent(CLIPaths.binaryName)
        let data = CLIPaths.dataRoot(home: f.home)
        #else
        let root = f.home.appendingPathComponent(".cache/briglia-mac-app/lab/root", isDirectory: true)
        let program = root.appendingPathComponent("bin/briglia-maclab"), data = root.appendingPathComponent("data/briglia")
        #endif
        // Complete and well formed, in the places of the other kind of build.
        for folder in [data, program.deletingLastPathComponent().appendingPathComponent(CLIPaths.bundleName)] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        try f.replace(Data("inert".utf8), at: program, mode: 0o700)
        for (executable, root) in [(program.path, data.path), (program.path, f.data.path), (f.program.path, data.path)] {
            var other = f.adoption
            other.executable = executable
            other.dataRoot = root
            try f.write(other)
            f.expectRefusal()
        }
        try f.write(f.adoption)
        XCTAssertNotNil(f.read())
    }

    func testDisplayOriginAbsentMalformedAmbiguousAndOversizedRecord() async throws {
        let f = try fixture()
        try FileManager.default.removeItem(at: f.record)
        f.expectRefusal()
        var duplicate = try JSONEncoder().encode(f.adoption)
        duplicate.removeLast()
        duplicate.append(Data(",\"schema\":1}".utf8))
        let oversized = try JSONEncoder().encode(f.adoption) + Data(repeating: 32, count: 1 << 20)
        for bytes in [Data(), Data("{".utf8), Data("{}".utf8), duplicate, oversized] {
            try f.replace(bytes, at: f.record, mode: 0o600)
            f.expectRefusal()
        }
    }

    func testDisplayOriginOldAdoptionAndInvalidStateCannotSupplyEvidence() async throws {
        let f = try fixture()
        let invalid: [(inout Adoption) -> Void] = [
            { $0.adoptionID = nil }, { $0.adoptionID = String(repeating: "A", count: 32) },
            { $0.adoptionID = "abc" }, { $0.schema = 2 }, { $0.lastSeq = -1 },
            { $0.hostedConsent = false }, { $0.hostedEstablished = false },
            { $0.permissionsPassed = nil }, { $0.permissionsPassed = "unknown" },
            { $0.executable += ".other" }, { $0.dataRoot += "/." },
            { $0.executable = $0.executable.replacingOccurrences(of: "K", with: "\u{212A}") },
            { $0.dataRoot = $0.dataRoot.replacingOccurrences(of: "K", with: "\u{212A}") }
        ]
        for change in invalid {
            var value = f.adoption
            change(&value)
            try f.write(value)
            f.expectRefusal()
        }
        for decision in ["partial", "less"] {
            var value = f.adoption
            value.permissionsPassed = decision
            try f.write(value)
            XCTAssertEqual(f.read()?.permissionsPassed, decision)
        }
    }

    /// Full access was given only after setup: the record keeps the earlier answer for good, and the list comes all the
    /// same. Only while the window hears that the change isn't surely saved is it held back.
    func testDisplayOriginReadsARecordWhoseAccessWasGivenLater() async throws {
        let f = try fixture()
        for earlier in ["partial", "less"] {
            var later = f.adoption
            later.permissionsBeforeFull = earlier
            try f.write(later)
            let origin = try XCTUnwrap(f.read(), earlier)
            XCTAssertEqual(origin.permissionsPassed, "full")
            XCTAssertTrue(origin.matches(f.facts))
            XCTAssertTrue(origin.revalidate())
            var unsaved = f.facts
            unsaved.unconfirmedPromotionFrom = earlier
            XCTAssertFalse(origin.matches(unsaved))
            XCTAssertFalse(origin.matches(f.facts))
            XCTAssertFalse(origin.revalidate())
        }
        // Read while access was still the earlier one: the change ends that reading.
        var before = f.adoption
        before.permissionsPassed = "partial"
        try f.write(before)
        let old = try XCTUnwrap(f.read())
        var after = f.adoption
        after.permissionsBeforeFull = "partial"
        try f.write(after)
        XCTAssertFalse(old.revalidate())
        XCTAssertTrue(try XCTUnwrap(f.read()).matches(f.facts))
    }

    func testDisplayOriginWindowLossOrByteMismatchRetiresAllCopies() async throws {
        let f = try fixture()
        let changes: [(inout Snapshot.AdoptionFacts) -> Void] = [
            { $0.executable = $0.executable.replacingOccurrences(of: "K", with: "\u{212A}") },
            { $0.dataRoot = $0.dataRoot.replacingOccurrences(of: "K", with: "\u{212A}") },
            { $0.hostedConsent = false }, { $0.hostedEstablished = false },
            { $0.permissionsPassed = "less" }, { $0.unconfirmedPromotionFrom = "less" }
        ]
        for (index, change) in changes.enumerated() {
            var facts = f.facts
            change(&facts)
            if index < 2 { XCTAssertEqual(facts, f.facts) }
            let origin = try XCTUnwrap(f.read())
            let copy = origin
            XCTAssertFalse(origin.matches(facts))
            XCTAssertFalse(copy.matches(f.facts))
            XCTAssertFalse(copy.revalidate())
        }
        let origin = try XCTUnwrap(f.read())
        XCTAssertFalse(origin.matches(nil))
        XCTAssertFalse(origin.matches(f.facts))
    }

    func testDisplayOriginPreservesOwnershipBeforeHostingIsEstablished() async throws {
        let f = try fixture()
        var consented = f.adoption
        consented.hostedEstablished = false
        try f.write(consented)
        let owner = try XCTUnwrap(CLIProofFiles.Ownership(home: f.home, adoption: consented))
        f.expectRefusal()
        XCTAssertTrue(owner.current(home: f.home, adoption: consented))
    }

    func testDisplayOriginHashUnavailableMalformedOrChanged() async throws {
        let f = try fixture()
        let invalid: [String?] = [nil, "", Fixture.hash.uppercased(), String(Fixture.hash.dropLast()),
                                  Fixture.hash + "\n", String(repeating: "g", count: 40)]
        for hash in invalid { XCTAssertNil(f.read { _ in hash }) }
        for loss in [nil, String(repeating: "c", count: 40)] as [String?] {
            let hash = OSAllocatedUnfairLock(initialState: Optional(Fixture.hash))
            let origin = try XCTUnwrap(f.read { _ in hash.withLock { $0 } })
            hash.withLock { $0 = loss }
            XCTAssertFalse(origin.revalidate())
            hash.withLock { $0 = Fixture.hash }
            XCTAssertFalse(origin.revalidate())
            XCTAssertFalse(origin.matches(f.facts))
            XCTAssertTrue(try XCTUnwrap(f.read()).revalidate())
        }
    }

    func testDisplayOriginIdenticalRecordAndExecutableReplacements() async throws {
        let f = try fixture()
        let original = try XCTUnwrap(f.read())
        try f.write(f.adoption)
        XCTAssertFalse(original.revalidate())
        let fresh = try XCTUnwrap(f.read())
        try f.replace(Data("inert".utf8), at: f.program, mode: 0o700)
        XCTAssertFalse(fresh.revalidate())
        XCTAssertTrue(try XCTUnwrap(f.read()).revalidate())
    }

    func testDisplayOriginLossDuringHashRead() async throws {
        let f = try fixture()
        XCTAssertNil(f.read { _ in
            XCTAssertEqual(unlink(f.record.path), 0)
            return Fixture.hash
        })
        try f.write(f.adoption)
        let lose = OSAllocatedUnfairLock(initialState: false)
        let origin = try XCTUnwrap(f.read { _ in
            if lose.withLock({ $0 }) { XCTAssertEqual(unlink(f.program.path), 0) }
            return Fixture.hash
        })
        lose.withLock { $0 = true }
        XCTAssertFalse(origin.revalidate())
        XCTAssertFalse(origin.matches(f.facts))
    }

    func testDisplayOriginDirectoryReplacementAndRestorationAfterLoss() async throws {
        let f = try fixture()
        let fm = FileManager.default
        let other = f.home.appendingPathComponent("saved")
        let original = try XCTUnwrap(f.read())
        try fm.moveItem(at: f.data, to: other)
        try fm.createDirectory(at: f.data, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        XCTAssertFalse(original.revalidate())
        XCTAssertNotNil(f.read())
        try fm.removeItem(at: f.data)
        try fm.moveItem(at: other, to: f.data)
        XCTAssertFalse(original.revalidate())
        let fresh = try XCTUnwrap(f.read())
        try fm.moveItem(at: f.data, to: other)
        XCTAssertFalse(fresh.revalidate())
        try fm.moveItem(at: other, to: f.data)
        XCTAssertFalse(fresh.revalidate())
        XCTAssertTrue(try XCTUnwrap(f.read()).revalidate())
    }

    func testDisplayOriginRefusesUnsafeModesAndLinks() async throws {
        let f = try fixture()
        XCTAssertEqual(chmod(f.record.path, 0o644), 0)
        f.expectRefusal()
        XCTAssertEqual(chmod(f.record.path, 0o600), 0)
        XCTAssertEqual(chmod(f.data.path, 0o722), 0)
        f.expectRefusal()
        XCTAssertEqual(chmod(f.data.path, 0o700), 0)
        let other = f.home.appendingPathComponent("saved")
        try FileManager.default.moveItem(at: f.record, to: other)
        try FileManager.default.createSymbolicLink(at: f.record, withDestinationURL: other)
        f.expectRefusal()
    }

    /// The list of assistants is shown when the data folder, or the folder above it, was moved and a link left there.
    func testDisplayOriginFollowsALinkToTheDataFolder() async throws {
        let fm = FileManager.default
        for above in [false, true] {
            let f = try fixture()
            let named = above ? f.data.deletingLastPathComponent() : f.data
            let disk = f.home.appendingPathComponent("disk"), other = f.home.appendingPathComponent("other")
            try fm.moveItem(at: named, to: disk)
            try fm.createSymbolicLink(at: named, withDestinationURL: disk)
            let found = f.read()
            XCTAssertNotNil(found)
            let origin = try XCTUnwrap(found)
            XCTAssertEqual(origin.dataRoot, f.data.path)
            XCTAssertTrue(origin.matches(f.facts))
            XCTAssertTrue(origin.revalidate())
            let end = above ? disk.appendingPathComponent(f.data.lastPathComponent) : disk
            XCTAssertEqual(chmod(end.path, 0o702), 0)
            f.expectRefusal()
            XCTAssertEqual(chmod(end.path, 0o700), 0)
            XCTAssertNotNil(f.read())
            // Another folder behind the same path is another installation.
            XCTAssertEqual(unlink(named.path), 0)
            try fm.copyItem(at: disk, to: other)
            try fm.createSymbolicLink(at: named, withDestinationURL: other)
            XCTAssertFalse(origin.revalidate())
        }
    }

    func testDisplayOriginMainThreadCanOnlyCompareInMemory() async throws {
        let f = try fixture()
        let origin = try XCTUnwrap(f.read())
        await MainActor.run {
            f.expectRefusal()
            XCTAssertTrue(origin.matches(f.facts))
            XCTAssertFalse(origin.revalidate())
        }
        XCTAssertFalse(origin.revalidate())
    }
}
#endif
