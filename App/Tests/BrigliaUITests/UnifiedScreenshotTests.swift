import AppKit
import SwiftUI
import XCTest
@testable import BrigliaUI

@MainActor
final class UnifiedScreenshotTests: XCTestCase {
    func testPairedFixturesUseTheSameRowAndFitAtTheMeasuredHeight() throws {
        _ = NSApplication.shared
        let states = ["offered", "engine", "security", "pending-check", "waiting", "off", "checking", "accepted",
                      "deciding", "installing", "restart-pending", "wanted", "claimed", "authorized", "authorizing",
                      "exchanging", "done", "partial", "superseded", "failed", "legacy", "legacy-offer", "terminal",
                      "terminal-offer", "check-failed", "not-saved", "damaged"]
        let shots = Screenshots.all.filter { $0.name.hasPrefix("014-") }
        let names = states.flatMap { ["014-row-" + $0, "014-settings-" + $0] } + ["014-settings-advanced"]
        XCTAssertEqual(shots.map(\.name).sorted(), names.sorted())
        let advanced = try XCTUnwrap(shots.first { $0.name == "014-settings-advanced" })
        XCTAssertEqual(advanced.settingsInput?.pane, .advanced)
        XCTAssertEqual(advanced.settingsInput?.version, "0.2.84")
        XCTAssertEqual(advanced.settingsInput?.needsNewerHost, true)
        for lang in [Lang.en, .it] {
            for scheme in [ColorScheme.light, .dark] {
                XCTAssertEqual(NSHostingView(rootView: advanced.view(lang).environment(\.colorScheme, scheme)).fittingSize, SettingsView.size)
                for state in states {
                    let shot = try XCTUnwrap(shots.first { $0.name == "014-row-" + state })
                    let card = try XCTUnwrap(shots.first { $0.name == "014-settings-" + state })
                    let settings = try XCTUnwrap(card.settingsInput)
                    let face = WindowModel.face(try XCTUnwrap(shot.input), lang: lang)
                    let row = try XCTUnwrap(face.update, state)
                    XCTAssertEqual(row, settings.unified?.row(L(lang, name: settings.name)), state)
                    XCTAssertNotEqual(face.updateAction?.kind, "showUpdate")
                    XCTAssertEqual(settings.pane, .general)
                    XCTAssertEqual(NSHostingView(rootView: card.view(lang).environment(\.colorScheme, scheme)).fittingSize, SettingsView.size)
                    let window = MainWindowView(face: face, lang: lang)
                    XCTAssertEqual(window.breeSide, 128)
                    let content = window.contents.frame(width: 380).fixedSize(horizontal: false, vertical: true)
                    let required = NSHostingView(rootView: content.environment(\.colorScheme, scheme)).fittingSize
                    let actual = NSHostingView(rootView: shot.view(lang).environment(\.colorScheme, scheme)).fittingSize
                    XCTAssertEqual(actual.width, 380, state)
                    XCTAssertEqual(actual.height, max(600, ceil(required.height)), accuracy: 1, state)
                }
            }
        }
    }
}
