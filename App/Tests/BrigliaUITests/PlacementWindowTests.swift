import XCTest
@testable import BrigliaUI
@testable import HostKit

extension UpdateWindowTests {
    func testAHealthyInstalledCopyIsOpenedAndThisCopyQuitsWithoutReplacingIt() async throws {
        try XCTSkipIf(Flavor.isLab, "The lab refuses every opening.")
        var outside = AppOutside()
        var opened: [Opening] = [], quits = 0
        outside.workspace = { opened.append($0); return true }
        outside.quit = { quits += 1 }
        outside.background = { XCTFail("no setup or polling"); return .unknown }
        let w = world(outside: outside) { u in
            let app = u.installed
            u.placement = { request in
                XCTAssertEqual(request, .inspect)
                return .open(app)
            }
        }
        w.model.startWatching()
        try await settle { quits == 1 }
        XCTAssertEqual(opened, [.application(w.paths.support.appendingPathComponent("Installed/Briglia.app"))])
        XCTAssertEqual(quits, 1)
        XCTAssertTrue(w.checks.bound.isEmpty)
        XCTAssertTrue(w.model.reached.isEmpty)
    }

    func testAFailedOpeningOffersOpenAgainAndQuit() async throws {
        try XCTSkipIf(Flavor.isLab, "The lab refuses every opening.")
        var outside = AppOutside()
        var opened: [Opening] = [], quits = 0
        outside.workspace = { opened.append($0); return false }
        outside.quit = { quits += 1 }
        let w = world(outside: outside) { u in
            let app = u.installed
            u.placement = { _ in .open(app) }
        }
        let m = w.model
        m.lang = .en
        m.startWatching()
        try await settle { m.question != nil }
        XCTAssertEqual(m.question?.confirm, "Open again")
        XCTAssertEqual(m.question?.cancel, "Quit")
        XCTAssertEqual(quits, 0)
        m.placementAction()
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(Set(opened.map { $0.url.path }).count, 1)
        m.answer(nil)
        XCTAssertEqual(quits, 1)
        XCTAssertTrue(w.checks.bound.isEmpty)
    }

    func testOfflineNothingIsReplacedAndTryAgainIsOffered() async throws {
        let pressed = Switch()
        var outside = AppOutside()
        outside.workspace = { _ in XCTFail("nothing to open"); return false }
        let w = world(outside: outside) { u in
            let app = u.installed
            u.placement = { request in
                if request == .inspect { return .replace(app) }
                XCTAssertEqual(request, .replace(app))
                pressed.on = true
                return .ineligible(app)
            }
        }
        let m = w.model
        m.startWatching()
        try await settle { m.placement != nil }
        XCTAssertFalse(pressed.on)
        let prompt = try XCTUnwrap(m.placement)
        XCTAssertEqual(PlacementView.message(prompt, L(.en)).button, "Replace the damaged app")
        XCTAssertEqual(PlacementView.message(prompt, L(.it)).button, "Sostituisci l’app danneggiata")
        m.placementAction()
        try await settle { m.placement != nil }
        XCTAssertTrue(pressed.on)
        let refused = try XCTUnwrap(m.placement)
        XCTAssertEqual(PlacementView.message(refused, L(.en)).button, "Try again")
        XCTAssertEqual(PlacementView.message(refused, L(.it)).button, "Riprova")
        pressed.on = false
        m.placementAction()
        try await settle { pressed.on }
        XCTAssertTrue(pressed.on)
        XCTAssertTrue(w.checks.bound.isEmpty)
    }

    private func blocked(_ result: PlacementResult) async throws {
        var outside = AppOutside()
        outside.send = { _, _ in XCTFail("no starter") }
        outside.background = { XCTFail("no registration"); return .unknown }
        outside.workspace = { _ in XCTFail("no opening"); return false }
        outside.power = { _ in XCTFail("no setup assertion") }
        let w = world(outside: outside) { u in u.placement = { _ in result } }
        let m = w.model
        m.startWatching()
        try await settle { m.placement == result }
        m.setupWindow(visible: true)
        m.setup(.acceptTerms(true))
        m.setup(.next)
        m.settings(.checkForUpdates)
        m.poll()
        m.prepareToQuit()
        XCTAssertTrue(m.placing)
        XCTAssertEqual(m.placement, result)
        XCTAssertTrue(w.checks.bound.isEmpty)
        XCTAssertTrue(m.reached.isEmpty)
        XCTAssertEqual(m.onboarding.termsAccepted, 0)
    }

    func testAWithdrawnBuildSaysSoAndStartsNothing() async throws {
        try await blocked(.withdrawn)
        let en = PlacementView.message(.withdrawn, L(.en))
        XCTAssertNil(en.button)
        XCTAssertEqual(en.text, "This version of Briglia for Mac was withdrawn. Download the current version from briglia.dev.")
        XCTAssertTrue(PlacementView.message(.withdrawn, L(.it)).text.contains("ritirata"))
    }

    func testANotPromotedBuildDoesNotEnableSetup() async throws {
        try await blocked(.notPromoted)
        XCTAssertTrue(PlacementView.message(.notPromoted, L(.en)).text.contains("not been released"))
        XCTAssertTrue(PlacementView.message(.notPromoted, L(.it)).text.contains("non è stata pubblicata"))
    }

    func testAnOfflineWindowChecksAgainAndOnlyThenStartsWatching() async throws {
        let online = Switch()
        let w = world { u in u.placement = { _ in online.on ? .installed : .offline } }
        let m = w.model
        m.startWatching()
        try await settle { m.placement == .offline }
        XCTAssertEqual(m.placement, .offline)
        let waiting = try XCTUnwrap(m.placement)
        XCTAssertEqual(PlacementView.message(waiting, L(.en)).text, "Connect to the internet to set up Briglia.")
        XCTAssertEqual(PlacementView.message(waiting, L(.it)).text, "Connettiti a internet per configurare Briglia.")
        m.setup(.acceptTerms(true))
        XCTAssertEqual(m.setup, .welcome(accepted: false))
        XCTAssertTrue(w.checks.bound.isEmpty)
        online.on = true
        w.clock.now = Self.t0.addingTimeInterval(31)
        m.poll()
        try await settle { !m.placing && !w.checks.bound.isEmpty }
        XCTAssertFalse(m.placing)
        m.setup(.acceptTerms(true))
        XCTAssertEqual(m.setup, .welcome(accepted: true))
        XCTAssertEqual(w.checks.bound, [nil])
    }
}
