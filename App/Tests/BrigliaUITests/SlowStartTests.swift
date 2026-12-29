import SwiftUI
import XCTest
@testable import HostKit
@testable import BrigliaUI

/// A Briglia that does not start says why, or where to look, and what is missing on this Mac.
@MainActor
final class SlowStartTests: XCTestCase {
    private func starting(_ permissions: String? = "full", provider: Bool = true) -> Snapshot {
        Screenshots.snap(view: "starting", permissions: permissions) {
            $0.launch = .init(phase: "running")
            $0.stored = Screenshots.stored(provider: provider)
        }
    }
    private func face(_ s: Snapshot, _ seconds: Int, documents: DocumentsAccess = .allowed, lang: Lang = .en) -> MainFace {
        WindowModel.face(WindowInput(snapshot: s, sameViewFor: seconds, documents: documents), lang: lang)
    }

    func testASlowStartSaysWhatIsMissing() {
        let early = face(starting("less"), 19)
        XCTAssertEqual(early.row, "7")
        XCTAssertEqual(early.line, "")
        XCTAssertNil(early.banner)

        let less = face(starting("less"), 20)
        XCTAssertEqual(less.row, "7")
        XCTAssertEqual(less.line, "Bree is taking longer than usual to start.")
        XCTAssertEqual(less.banner?.action, .giveAccess)
        XCTAssertEqual(less.banner?.extra.last?.action, .showDetails)
        XCTAssertTrue(ChatNotice(less).showStatus, "the chat window shows it too")
        XCTAssertEqual(ChatNotice(less).banner, less.banner)

        XCTAssertEqual(face(starting(provider: false), 20).banner?.action, .addProvider)
        // Nothing is missing: the way out is on the button, because the chat window has Off only in a menu.
        let plain = face(starting(), 20)
        XCTAssertEqual(plain.banner?.action, .stop(instance: nil, confirmed: false))
        XCTAssertEqual(plain.banner?.extra.map(\.action), [.showDetails])
        XCTAssertEqual(plain.line, less.line)
        // macOS's own question comes first.
        XCTAssertEqual(face(starting("less"), 20, documents: .unknown).banner?.action, .allowDocuments)
    }

    /// The start was asked for and no program is there yet.
    func testAStartWithoutAProgramSaysSoToo() {
        var s = starting("less")
        s.launch = nil
        s.pending = .init(id: "s", kind: "start", phase: "recorded")
        XCTAssertEqual(face(s, 5).line, "")
        let slow = face(s, 25)
        XCTAssertEqual(slow.row, "7")
        XCTAssertEqual(slow.banner?.action, .giveAccess)
    }

    /// An offer is nothing that is missing.
    func testAnOfferIsNotAReason() {
        var input = WindowInput(snapshot: starting(), sameViewFor: 25)
        input.offersPhone = true
        input.snapshot?.stored?.version = "0.2.88"
        input.snapshot?.stored?.telegram = false
        input.snapshot?.stored?.phonesPaired = 0
        XCTAssertEqual(WindowModel.face(input, lang: .en).banner?.action, .stop(instance: nil, confirmed: false))
    }

    func testAFailedStartNamesTheMissingAccess() {
        for (view, detail) in [("needs_attention", "not_ready"), ("needs_attention", "crash_loop"), ("needs_repair", nil)] as [(String, String?)] {
            let less = face(Screenshots.snap(view: view, detail: detail, permissions: "less"), 0)
            XCTAssertEqual(less.row, "2", view)
            XCTAssertEqual(less.banner?.action, .retry)
            XCTAssertEqual(less.banner?.extra.map(\.action), [.giveAccess, .showDetails])
            XCTAssertEqual(less.banner?.text.contains("Full access"), true)
            let full = face(Screenshots.snap(view: view, detail: detail), 0)
            XCTAssertEqual(full.banner?.extra.map(\.action), [.showDetails])
        }
    }

    func testALongMomentSaysSo() {
        let s = Screenshots.snap(view: "starting") { $0.pending = .init(id: "s", kind: "switch", phase: "exiting") }
        XCTAssertNil(face(s, 29).banner)
        let long = face(s, 30)
        XCTAssertEqual(long.row, "8")
        XCTAssertEqual(long.line, "This is taking longer than usual.")
        XCTAssertEqual(long.banner?.action, .stop(instance: nil, confirmed: false))
    }

    func testToolsThatFailedAreShownBeforeTheAccess() {
        var input = WindowInput(snapshot: Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true, permissions: "less"))
        input.toolsFailed = true
        XCTAssertEqual(WindowModel.face(input, lang: .en).banner?.action, .setUpToolsAgain)
        input.toolsFailed = false
        XCTAssertEqual(WindowModel.face(input, lang: .en).banner?.action, .giveAccess)
    }

    func testMissingPictures() throws {
        _ = NSApplication.shared
        let names = ["main-10b-starting-slow", "main-10c-starting-slow-no-access", "main-05c-banner-tools-failed", "setup-06g-chat-missing", "setup-06h-chat-loading"]
        let shots = Screenshots.all.filter { names.contains($0.name) }
        XCTAssertEqual(shots.count, names.count)
        for shot in shots {
            for lang in Lang.allCases {
                for dark in [false, true] {
                    let data = try XCTUnwrap(Screenshots.render(AnyView(shot.view(lang)), size: shot.size, dark: dark), shot.name)
                    guard let path = ProcessInfo.processInfo.environment["BRIGLIA_SHOTS"], !path.isEmpty else { continue }
                    let folder = URL(fileURLWithPath: path).appendingPathComponent(lang.rawValue).appendingPathComponent(dark ? "dark" : "light")
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try data.write(to: folder.appendingPathComponent(shot.name + ".png"))
                }
            }
        }
    }
}
