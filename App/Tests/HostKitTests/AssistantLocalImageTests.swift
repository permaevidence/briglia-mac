import Darwin
import Foundation
import XCTest
@testable import HostKit

/// Real file observations, inert bytes and synthetic code identities only.
final class AssistantLocalImageTests: XCTestCase {
    private let files = FileManager.default
    private let bytes = Data([1, 2, 3, 4])
    private let fingerprint = String(repeating: "ab", count: 20)
    private let primary = Proc.Image(pid: 70, version: 4, token: [0, 501, 0, 501, 0, 70, 0, 4])
    private let worker = Proc.Image(pid: 71, version: 5, token: [0, 501, 0, 501, 0, 71, 0, 5])
    private var file: URL!
    private var item: ItemIdentity!
    private var path: String { file.path }

    override func setUpWithError() throws {
        let base = try XCTUnwrap(realpath(files.temporaryDirectory.path, nil))
        defer { free(base) }
        let root = URL(fileURLWithPath: String(cString: base), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        file = root.appendingPathComponent("sample")
        try writeFixture(file)
        item = try XCTUnwrap(RunnerBinding.plain(path))
    }

    private func writeFixture(_ url: URL) throws {
        try bytes.write(to: url, options: .withoutOverwriting)
        XCTAssertEqual(chmod(url.path, 0o700), 0)
        // A later in-place write has a distinct mtime even on a coarse clock.
        try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1234)], ofItemAtPath: url.path)
    }

    private func acquire() throws -> AssistantLocalImage {
        try XCTUnwrap(AssistantLocalImage(path: path) { _ in fingerprint })
    }

    private func check(_ image: AssistantLocalImage) -> String? {
        image.checkedHash(of: primary, path: path, executable: item, runningPath: path) { _, _ in fingerprint }
    }

    func testLocalImageOneFullCheckPerSessionAndFreshProofForEachPeer() throws {
        var fullChecks = 0
        func validate(_ url: URL) -> String? {
            fullChecks += 1
            XCTAssertEqual(Data(url.path.utf8), Data(path.utf8))
            return fingerprint
        }
        let first = try XCTUnwrap(AssistantLocalImage(path: path, validating: validate))
        var calls = [Proc.Image]()
        for peer in [primary, worker, worker, primary, worker, primary] {
            let result = first.checkedHash(of: peer, path: path, executable: item, runningPath: path) { actual, name in
                calls.append(actual)
                XCTAssertEqual(Data(name.utf8), Data(path.utf8))
                return fingerprint
            }
            XCTAssertEqual(result, fingerprint)
        }
        XCTAssertEqual(calls, [primary, worker, worker, primary, worker, primary])
        XCTAssertEqual(fullChecks, 1)
        let second = try XCTUnwrap(AssistantLocalImage(path: path, validating: validate))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(check(second), fingerprint)
        XCTAssertEqual(fullChecks, 2)
    }

    func testLocalImageRejectsAbsentOrInvalidStaticProof() {
        for invalid: String? in [nil, "", "invalid", String(repeating: "g", count: 40)] {
            XCTAssertNil(AssistantLocalImage(path: path) { _ in invalid })
        }
    }

    func testLocalImagePrimaryProofCannotReplaceMissingOrDifferentWorkerProof() throws {
        let image = try acquire()
        XCTAssertEqual(check(image), fingerprint)
        for proof: String? in [nil, String(repeating: "cd", count: 20)] {
            XCTAssertNil(image.checkedHash(of: worker, path: path, executable: item, runningPath: path) { peer, _ in
                peer == self.primary ? self.fingerprint : proof
            })
        }
    }

    func testLocalImageRefusesChangeDuringStaticCheck() {
        var checked = false
        XCTAssertNil(AssistantLocalImage(path: path) { url in
            checked = true
            XCTAssertEqual(chmod(url.path, 0o500), 0)
            return fingerprint
        })
        XCTAssertTrue(checked)
    }

    func testLocalImageRefusesChangeDuringDynamicCheck() throws {
        let image = try acquire()
        var checked = false
        XCTAssertNil(image.checkedHash(of: worker, path: path, executable: item, runningPath: path) { _, name in
            checked = true
            XCTAssertEqual(chmod(name, 0o500), 0)
            return fingerprint
        })
        XCTAssertTrue(checked)
        XCTAssertEqual(RunnerBinding.plain(path), item)
        XCTAssertNil(check(image))
    }

    func testLocalImageSameSizeWriteInPlace() throws {
        let image = try acquire()
        let writer = try FileHandle(forWritingTo: file)
        try writer.write(contentsOf: Data([4, 3, 2, 1]))
        try writer.close()
        XCTAssertEqual(try Data(contentsOf: file).count, bytes.count)
        XCTAssertEqual(RunnerBinding.plain(path), item)
        XCTAssertNil(check(image))
    }

    func testLocalImageIdenticalReplacementRequiresNewSession() throws {
        let image = try acquire()
        let other = file.appendingPathExtension("other")
        try writeFixture(other)
        XCTAssertEqual(rename(other.path, path), 0)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let replacement = try XCTUnwrap(RunnerBinding.plain(path))
        XCTAssertNotEqual(item, replacement)
        XCTAssertNil(check(image))
        item = replacement
        XCTAssertNil(check(image))
        XCTAssertEqual(check(try acquire()), fingerprint)
    }

    func testLocalImageMissingEntryRefusesBeforeDynamicProof() throws {
        let image = try acquire()
        try files.removeItem(at: file)
        XCTAssertNil(image.checkedHash(of: primary, path: path, executable: item, runningPath: path) { _, _ in
            XCTFail("Missing path reached the peer check")
            return fingerprint
        })
        XCTAssertNil(AssistantLocalImage(path: path) { _ in fingerprint })
    }

    func testLocalImageRequiresOriginalAndResolvedPaths() throws {
        let image = try acquire()
        let alias = file.deletingLastPathComponent().path + "/./sample"
        XCTAssertEqual(RunnerBinding.plain(alias), item)
        XCTAssertNil(image.checkedHash(of: primary, path: alias, executable: item, runningPath: path) { _, _ in fingerprint })
        XCTAssertNil(image.checkedHash(of: primary, path: path, executable: item, runningPath: alias) { _, _ in fingerprint })
    }

    func testLocalImageResolvedPathChangeWithSameFile() throws {
        let root = file.deletingLastPathComponent()
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        let moved = root.appendingPathComponent("moved", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let nested = folder.appendingPathComponent("sample")
        try files.moveItem(at: file, to: nested)
        file = nested
        let image = try acquire()
        XCTAssertEqual(check(image), fingerprint)
        try files.moveItem(at: folder, to: moved)
        try files.createSymbolicLink(at: folder, withDestinationURL: moved)
        XCTAssertEqual(RunnerBinding.plain(path), item)
        let resolved = moved.appendingPathComponent("sample").path
        XCTAssertNil(image.checkedHash(of: primary, path: path, executable: item, runningPath: resolved) { _, _ in
            fingerprint
        })
    }

    func testLocalImageLegacyFileGuards() throws {
        let image = try acquire()
        let link = file.appendingPathExtension("link")
        try files.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertNil(RunnerBinding.plain(link.path))
        XCTAssertNil(AssistantLocalImage(path: link.path) { _ in fingerprint })
        try files.removeItem(at: link)
        try files.linkItem(at: file, to: link)
        XCTAssertNil(RunnerBinding.plain(path))
        XCTAssertNil(check(image))
        XCTAssertNil(AssistantLocalImage(path: path) { _ in fingerprint })
        try files.removeItem(at: link)
        for mode: mode_t in [0o600, 0o720, 0o702] {
            XCTAssertEqual(chmod(path, mode), 0)
            XCTAssertNil(AssistantLocalImage(path: path) { _ in fingerprint })
        }
    }

    func testLocalImageStampRejectsForeignOwnerAndTracksBothNanoseconds() throws {
        var original = stat()
        XCTAssertEqual(lstat(path, &original), 0)
        let stamp = try XCTUnwrap(AssistantLocalImage.Stamp(original))
        var changed = original
        changed.st_uid ^= 1
        XCTAssertNil(AssistantLocalImage.Stamp(changed))
        changed = original
        changed.st_ctimespec.tv_nsec ^= 1
        XCTAssertNotEqual(try XCTUnwrap(AssistantLocalImage.Stamp(changed)), stamp)
        changed = original
        changed.st_mtimespec.tv_nsec ^= 1
        XCTAssertNotEqual(try XCTUnwrap(AssistantLocalImage.Stamp(changed)), stamp)
    }
}
