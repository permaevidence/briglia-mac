import XCTest
@testable import BrigliaUI

/// Isolation review of the tester build: where a scripted run may read its story and write its results, what a
/// picture may be called, and where the app takes its images from.
final class LabPathsTests: XCTestCase {
    func testARunsFilesMustLieInsideItsBaseAlsoThroughLinksAndDots() throws {
        let fm = FileManager.default
        let tmp: String = { guard let c = realpath(NSTemporaryDirectory(), nil) else { return NSTemporaryDirectory() }; defer { free(c) }; return String(cString: c) }()
        let top = URL(fileURLWithPath: tmp).appendingPathComponent("lp-\(UUID().uuidString)")
        addTeardownBlock { try? fm.removeItem(at: top) }
        let base = top.appendingPathComponent("root/support/runs")
        let outside = top.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        XCTAssertTrue(LabPaths.inside(base.path + "/day0/story.lab", base: base.path), "a file not yet written, inside")
        XCTAssertTrue(LabPaths.inside(base.path, base: base.path))
        XCTAssertFalse(LabPaths.inside(outside.path + "/story.lab", base: base.path))
        XCTAssertFalse(LabPaths.inside(base.path + "/../../../elsewhere/x", base: base.path), "dots that lead out")
        XCTAssertFalse(LabPaths.inside(base.path + "-other/x", base: base.path), "a sibling with the same beginning")
        XCTAssertFalse(LabPaths.inside("relative/story.lab", base: base.path))
        // A leftover link inside the base that leads out.
        try fm.createSymbolicLink(at: base.appendingPathComponent("out"), withDestinationURL: outside)
        XCTAssertFalse(LabPaths.inside(base.path + "/out/pictures", base: base.path))
        // A base that is itself a leftover link: both sides would resolve to the same place outside.
        let linkedBase = top.appendingPathComponent("root/support/runs-link")
        try fm.createSymbolicLink(at: linkedBase, withDestinationURL: outside)
        XCTAssertFalse(LabPaths.inside(linkedBase.path + "/day0/story.lab", base: linkedBase.path))
        // `..` after a linked folder: the kernel takes the parent of the link's destination, a textual check would
        // take the base. Any `.` or `..` is refused, also when it would stay inside (isolation review round 3).
        XCTAssertFalse(LabPaths.inside(base.path + "/out/../day0/story.lab", base: base.path), "dots after a link")
        XCTAssertFalse(LabPaths.inside(base.path + "/day0/../day1/story.lab", base: base.path), "dots that stay inside")
        XCTAssertFalse(LabPaths.inside(base.path + "/./day0/story.lab", base: base.path))
        XCTAssertFalse(LabPaths.inside(base.path + "/day0/story.lab", base: base.path + "/x/.."), "a base with dots")
        XCTAssertTrue(LabPaths.inside(base.path + "/day0/story.lab", base: base.path), "control: the same file, plainly")
    }

    func testAPicturesNameIsAPlainFileName() {
        XCTAssertTrue(LabPaths.plainName("01-on"))
        XCTAssertTrue(LabPaths.plainName("settings-02-keys_none.v2"))
        XCTAssertFalse(LabPaths.plainName("../../x"))
        XCTAssertFalse(LabPaths.plainName("a/b"))
        XCTAssertFalse(LabPaths.plainName(".hidden"))
        XCTAssertFalse(LabPaths.plainName(""))
        XCTAssertFalse(LabPaths.plainName("na\u{0}me"))
    }

    func testALabOrTesterBuildTakesItsImagesOnlyFromItsOwnBundle() {
        let bundle = URL(fileURLWithPath: "/Applications/Briglia Test.app/Contents/Resources")
        let env = ["BRIGLIA_UI_RESOURCES": "/Users/x/.local/share/briglia"]
        XCTAssertEqual(Resources.folder(environment: env, lab: true, bundle: bundle), bundle, "an inherited variable is not followed")
        XCTAssertEqual(Resources.folder(environment: env, lab: false, bundle: bundle)?.path, "/Users/x/.local/share/briglia",
                       "a test or the screenshot run of a release build may name another folder")
        XCTAssertEqual(Resources.folder(environment: [:], lab: false, bundle: bundle), bundle)
    }
}
