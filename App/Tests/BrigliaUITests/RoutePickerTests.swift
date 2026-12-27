import AppKit
import SwiftUI
import XCTest
@testable import BrigliaUI
import ChatTestSupport
@testable import HostKit

extension ProvidersTests {
    private typealias Object = [String: Any]
    private var basis: String { "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" }

    // The shared example, plus a retired model and a configured server with
    // its own singleton choice. No credentials or endpoint addresses.
    private func routes(model: String = "vendor/current", effort: String = "high", active: Bool = true) -> Object {
        let options: [Object] = [
            ["id": "vendor/current", "label": "Current", "efforts": ["low", "high"], "default_effort": "high"],
            ["id": "vendor/other", "label": "Other", "efforts": ["default", "low"], "default_effort": "default"],
            ["id": "Retired/Custom:v1", "label": "Other", "efforts": ["low", "extreme"], "default_effort": "extreme"]
        ]
        let server: Object = ["id": "server:desk", "model": "local:7B", "effort": "default",
                              "models": [["id": "local:7B", "label": "Local", "efforts": ["default"], "default_effort": "default"]]]
        var picker: Object = ["basis": basis, "providers": [["id": "openrouter", "model": model, "effort": effort,
                                                            "models": options] as Object, server]]
        if active { picker["active"] = "openrouter" }
        var status = Self.status(servers: [["id": "desk", "name": "On my Mac", "model": "local:7B", "active": false]],
                                 active: active ? "openrouter" : nil)
        var providers = status["providers"] as! Object
        providers["profiles"] = ["openrouter": ["configured": true, "model": model, "effort": effort] as Object]
        status["providers"] = providers
        status["capabilities"] = (status["capabilities"] as! [String]) + ["route_picker_v1"]
        status["route_picker"] = picker
        return status
    }

    private func openRoutes(_ cli: CLI, status: Object? = nil) -> AppModel {
        cli.status = status ?? routes()
        let m = model(cli)
        m.onboarding.setupCompleted = true
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)
        pressProvider(m)
        return m
    }

    private func pressProvider(_ m: AppModel) {
        let window = MainWindowView(face: m.face, lang: m.lang, model: m, perform: m.perform)
        XCTAssertEqual(window.face.providerAction.kind, "chooseRoute")
        window.providerPressed()
    }

    private func sendRoute(_ event: RouteEvent, _ m: AppModel, file: StaticString = #filePath, line: UInt = #line) {
        guard let id = m.routeSession?.id, let panel = m.routePanel else { return XCTFail("No panel", file: file, line: line) }
        m.route(event, session: id, displayed: panel)
    }

    func testMainRouteDraftUsesSavedChoicesAndOnlyAdvertisedDefaults() throws {
        let cli = CLI()
        let m = openRoutes(cli, status: routes(model: "Retired/Custom:v1", effort: "extreme"))
        XCTAssertEqual(m.routeSession?.draft?.choice, .init(provider: "openrouter", model: "Retired/Custom:v1", effort: "extreme"))
        XCTAssertEqual(m.routePanel?.canApply, false)
        sendRoute(.apply, m)
        sendRoute(.select(.model, "vendor/current"), m)
        XCTAssertEqual(m.routeSession?.draft?.choice?.effort, "high", "the default is not the first effort")
        sendRoute(.select(.effort, "low"), m)
        sendRoute(.select(.model, "vendor/other"), m)
        XCTAssertEqual(m.routeSession?.draft?.choice?.effort, "low")
        sendRoute(.select(.effort, "unsupported"), m)
        sendRoute(.select(.model, "Other"), m)
        sendRoute(.select(.provider, "missing"), m)
        XCTAssertEqual(m.routeSession?.draft?.choice, .init(provider: "openrouter", model: "vendor/other", effort: "low"))
        sendRoute(.select(.provider, "server:desk"), m)
        sendRoute(.select(.effort, "low"), m)
        XCTAssertEqual(m.routeSession?.draft?.choice, .init(provider: "server:desk", model: "local:7B", effort: "default"))
        XCTAssertEqual(m.routePanel?.canApply, true)
        sendRoute(.select(.provider, "openrouter"), m)
        XCTAssertEqual(m.routeSession?.draft?.choice, m.routeSession?.draft?.picker.current)
        XCTAssertEqual(m.routePanel?.canApply, false)
        sendRoute(.dismiss, m)
        XCTAssertNil(m.routePanel)
        XCTAssertEqual(cli.calls.map(\.operation), ["status"])
        XCTAssertTrue(openRows().isEmpty)
        XCTAssertFalse(m.settingsWanted)
    }

    func testRouteNoActiveRequiresAnExplicitProviderAndManageDoesNotAdd() {
        let cli = CLI()
        let m = openRoutes(cli, status: routes(active: false))
        XCTAssertNil(m.routeSession?.draft?.choice)
        XCTAssertEqual(m.routePanel?.canApply, false)
        sendRoute(.apply, m)
        sendRoute(.select(.provider, "server:desk"), m)
        XCTAssertEqual(m.routePanel?.canApply, true)
        sendRoute(.manage, m)
        XCTAssertNil(m.routePanel)
        XCTAssertEqual(m.settings.pane, .providers)
        XCTAssertTrue(m.settingsWanted)
        XCTAssertNil(m.settings.providers.sheet)
        XCTAssertTrue(cli.ops("apply").isEmpty)
    }

    func testRouteLoadingReadFailureOldCLIAndEmptyAdd() {
        let cli = CLI()
        cli.hold.insert("status")
        let m = openRoutes(cli)
        XCTAssertEqual(m.routePanel, .reading)
        sendRoute(.apply, m)
        cli.held.removeFirst().reply(nil)
        XCTAssertEqual(m.routePanel, .failed)
        cli.hold.removeAll()
        cli.status["capabilities"] = Array(ProviderStatus.savingCapabilities)
        sendRoute(.refresh, m)
        XCTAssertEqual(m.routePanel, .legacy)
        XCTAssertNil(m.settings.providers.status?.routePicker)
        sendRoute(.apply, m)
        sendRoute(.manage, m)
        XCTAssertNil(m.settings.providers.sheet)
        XCTAssertTrue(m.settings.providers.status?.canSave == true)

        cli.status = Self.status()
        pressProvider(m)
        XCTAssertEqual(m.routePanel, .legacyEmpty)
        sendRoute(.dismiss, m)
        cli.status["capabilities"] = (cli.status["capabilities"] as! [String]) + ["route_picker_v1"]
        cli.status["route_picker"] = ["providers": [] as [Object], "basis": basis] as Object
        m.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(mode: "setup"), own: true)
        XCTAssertEqual(m.face.banner?.action, .addProvider)
        pressProvider(m)
        XCTAssertEqual(m.routePanel, .empty)
        sendRoute(.add, m)
        XCTAssertNil(m.routePanel)
        XCTAssertEqual(m.settings.providers.sheet?.page, .choose)
        XCTAssertEqual(m.settings.providers.sheet?.first, true)
        XCTAssertTrue(cli.ops("apply").isEmpty)
    }

    func testRouteMalformedExtensionDoesNotBreakSettingsOrPermitApply() throws {
        let good = routes()
        let original = good["route_picker"] as! Object
        let rows = original["providers"] as! [Object]
        let options = rows[0]["models"] as! [Object]
        let data = try JSONSerialization.data(withJSONObject: good)
        let decoded = try JSONSerialization.jsonObject(with: data) as! Object
        let parsed = try XCTUnwrap(ProviderStatus.parse(decoded)?.routePicker)
        XCTAssertEqual(parsed.providers.first?.models.map(\.id), ["vendor/current", "vendor/other", "Retired/Custom:v1"])
        var bad: [Object] = []
        func replace(_ key: String, _ value: Any) {
            var picker = original
            picker[key] = value
            bad.append(picker)
        }
        for value in [basis.uppercased(), String(basis.dropLast()), String(repeating: "g", count: 64)] { replace("basis", value) }
        replace("active", NSNull())
        replace("active", "server:desk")
        replace("providers", rows + rows)
        replace("providers", [rows[1]])
        for (key, value) in [("model", "unknown"), ("effort", "low"), ("id", "custom"), ("id", "server:")] {
            var row = rows[0]
            row[key] = value
            replace("providers", [row])
        }
        let invalid: [Object] = [["id": ""], ["label": NSNull()], ["label": " "], ["efforts": [] as [String]],
                                 ["efforts": ["high", "high"]], ["efforts": ["high", ""]], ["default_effort": "medium"]]
        for patch in invalid {
            var row = rows[0]
            row["models"] = [options[0].merging(patch) { _, value in value }]
            replace("providers", [row])
        }
        var duplicate = rows[0]
        duplicate["models"] = options + options
        replace("providers", [duplicate])
        let cli = CLI()
        let m = openRoutes(cli)
        for picker in bad {
            cli.status["route_picker"] = picker
            sendRoute(.refresh, m)
            XCTAssertEqual(m.routePanel, .failed)
            XCTAssertEqual(m.settings.providers.status?.count, 2)
            sendRoute(.apply, m)
        }
        cli.status = good
        cli.status["settings_pending"] = [NSNull()]
        sendRoute(.refresh, m)
        XCTAssertEqual(m.routePanel, .failed)
        sendRoute(.apply, m)
        XCTAssertTrue(cli.ops("apply").isEmpty)
    }

    func testRouteOfANewerCLIOffersWhatThisAppKnows() throws {
        var status = routes()
        var picker = status["route_picker"] as! Object
        var rows = picker["providers"] as! [Object]
        let options = rows[0]["models"] as! [Object]
        rows[0]["models"] = options.map { $0.merging(["price": [0.5, 2]]) { _, new in new } }
        rows[0]["badge"] = ["text": "new"]
        rows.append(["id": "northstar", "model": "vendor/current", "effort": "high", "models": options])
        picker["providers"] = rows
        picker["hint"] = NSNull()
        status["route_picker"] = picker
        let known = try XCTUnwrap(ProviderStatus.parse(routes())?.routePicker)
        XCTAssertEqual(ProviderStatus.parse(status)?.routePicker, known)
        // It is never offered as something else when it is the one in use.
        picker["active"] = "northstar"
        status["route_picker"] = picker
        XCTAssertNil(ProviderStatus.parse(status)?.routePicker)

        let id = try XCTUnwrap(RouteRequestID.make())
        let request = ProviderRequest(id: id, what: "route_picker", sent: Date(), row: "openrouter")
        let results: [(String, ProviderOutcome)] = [("applied", .applied), ("scheduled", .noAnswer)]
        for (state, outcome) in results {
            for result in [false, true] {
                let reply: Object = ["ok": true, "request_id": id, "state": state, "took": 0.2]
                XCTAssertEqual(request.routeOutcome(reply, result: result), outcome)
            }
        }
        let closed: Object = ["ok": true, "request_id": id, "state": "unknown", "admission_closed": true, "took": 0.2]
        XCTAssertEqual(request.routeOutcome(closed, result: true), .notConfirmed)
    }

    func testRouteApplySendsJustTheDisplayedTupleOnceAndWaitsForFreshConfirmation() throws {
        let cli = CLI()
        let m = openRoutes(cli)
        sendRoute(.select(.model, "vendor/other"), m)
        let id = try XCTUnwrap(m.routeSession?.id)
        let displayed = try XCTUnwrap(m.routePanel)
        cli.hold = ["apply", "status"]
        sendRoute(.apply, m)
        XCTAssertEqual(m.routePanel, .sending)
        m.route(.apply, session: id, displayed: displayed)
        sendRoute(.apply, m)
        let request = try XCTUnwrap(openRows().first)
        XCTAssertEqual(request.row, "openrouter")
        XCTAssertTrue(request.id.hasPrefix("mac-"))
        XCTAssertTrue(RouteRequestID.valid(request.id))
        assertCLIRequests(cli.ops("apply"), [["request_id": request.id, "accept_pending": true,
            "route_picker": ["basis": basis, "provider": "openrouter", "model": "vendor/other", "effort": "default"]]])
        XCTAssertFalse(String(decoding: try Data(contentsOf: m.providerRequestsFile), as: UTF8.self).contains("vendor/other"))
        cli.held.removeFirst().reply(["ok": true, "state": "applied"])
        XCTAssertEqual(m.routePanel, .reading)
        var confirmed = routes(model: "vendor/other", effort: "default")
        var picker = confirmed["route_picker"] as! Object
        picker["basis"] = String(repeating: "b", count: 64)
        confirmed["route_picker"] = picker
        cli.held.removeFirst().reply(confirmed)
        guard case .applied(let draft)? = m.routePanel else { return XCTFail("Missing fresh confirmation") }
        XCTAssertEqual(draft.choice?.model, "vendor/other")
        XCTAssertEqual(draft.picker.basis, picker["basis"] as? String)
        XCTAssertEqual(cli.calls.map(\.operation), ["status", "apply", "status"])
        XCTAssertTrue(openRows().isEmpty)
    }

    func testRouteReadOvertakenDismissedAndReopenedCannotSubmit() throws {
        let cli = CLI()
        cli.hold = ["status"]
        let m = openRoutes(cli)
        let older = cli.held.removeFirst()
        sendRoute(.dismiss, m)
        pressProvider(m)
        older.reply(cli.status)
        XCTAssertEqual(m.routePanel, .reading)
        cli.held.removeFirst().reply(cli.status)
        sendRoute(.select(.provider, "server:desk"), m)
        let id = try XCTUnwrap(m.routeSession?.id)
        let displayed = try XCTUnwrap(m.routePanel)
        m.loadProviders()
        XCTAssertEqual(m.routePanel, .changed)
        m.route(.apply, session: id, displayed: displayed)
        cli.held.removeFirst().reply(routes(model: "vendor/other", effort: "low"))
        sendRoute(.apply, m)
        cli.hold.removeAll()
        sendRoute(.refresh, m)
        sendRoute(.select(.provider, "server:desk"), m)
        XCTAssertEqual(m.routePanel, displayed)
        m.route(.apply, session: id, displayed: displayed)
        let currentID = try XCTUnwrap(m.routeSession?.id)
        sendRoute(.select(.provider, "openrouter"), m)
        m.route(.apply, session: currentID, displayed: displayed)
        m.snapshot?.adoption?.dataRoot = "/different"
        m.snapshot?.adoption?.dataRoot = Screenshots.snap(view: "off").adoption!.dataRoot
        XCTAssertEqual(m.routePanel, .changed)
        sendRoute(.apply, m)
        sendRoute(.refresh, m)
        sendRoute(.select(.provider, "server:desk"), m)
        cli.answers["apply"] = { _ in ["ok": false, "error": ["code": "busy"]] }
        m.settings(.provider(.use("server:desk")))
        XCTAssertEqual(m.routePanel, .changed)
        sendRoute(.apply, m)
        XCTAssertEqual(cli.ops("apply").count, 1)
        XCTAssertNotNil(cli.ops("apply").first?["server"], "only the intervening Settings action was sent")
    }

    func testRouteServerReadbackUsesStableIDAndSwitchRestoresTheSavedModel() {
        let cli = CLI()
        let m = openRoutes(cli)
        sendRoute(.select(.provider, "server:desk"), m)
        var servers = cli.status["providers"] as! Object
        servers["active"] = "local"
        servers["active_server"] = "desk"
        servers["servers"] = [["id": "desk", "name": "On my Mac", "model": "local:7B", "active": true] as Object]
        cli.status["providers"] = servers
        var picker = cli.status["route_picker"] as! Object
        picker["active"] = "server:desk"
        picker["basis"] = String(repeating: "d", count: 64)
        cli.status["route_picker"] = picker
        cli.answers["apply"] = { _ in ["ok": true, "state": "applied"] }
        sendRoute(.apply, m)
        guard case .applied(let draft)? = m.routePanel else { return XCTFail("Missing server confirmation") }
        XCTAssertEqual(draft.provider?.name, "On my Mac")
        XCTAssertEqual(draft.choice?.provider, "server:desk")
        sendRoute(.dismiss, m)
        pressProvider(m)
        XCTAssertEqual(m.routeSession?.draft?.choice, draft.choice)
        sendRoute(.select(.provider, "openrouter"), m)
        XCTAssertEqual(m.routeSession?.draft?.choice, .init(provider: "openrouter", model: "vendor/current", effort: "high"))
        m.mainWindow(visible: false)
        XCTAssertNil(m.routeSession)
        XCTAssertEqual(cli.ops("apply").count, 1)
    }

    func testRouteOpeningDoesNotResumeOrCancelSignIn() {
        let cli = CLI()
        let m = openRoutes(cli)
        sendRoute(.dismiss, m)
        XCTAssertTrue(DaemonSignInFile.write(.init(pending: "earlier", expiresAt: nil), m.daemonSignInFile))
        pressProvider(m)
        XCTAssertEqual(m.routePanel, .busy)
        sendRoute(.apply, m)
        sendRoute(.dismiss, m)
        XCTAssertEqual(cli.calls.map(\.operation), ["status", "status"])
        XCTAssertEqual(DaemonSignInFile.read(m.daemonSignInFile)?.pending, "earlier")
    }
}

extension ProvidersTests {
    func testRouteBlocksCompetingWorkAndUnrecordableRequests() throws {
        let cli = CLI()
        var pending = routes()
        pending["settings_pending"] = [["ticket": "somebody-else", "state": "waiting"]]
        let m = openRoutes(cli, status: pending)
        XCTAssertEqual(m.routePanel, .busy)
        sendRoute(.apply, m)
        sendRoute(.cancelChange("somebody-else"), m)
        cli.status = routes()
        sendRoute(.refresh, m)
        sendRoute(.select(.provider, "server:desk"), m)
        m.provider(.add)
        XCTAssertEqual(m.routePanel, .busy)
        sendRoute(.apply, m)
        m.provider(.close)
        sendRoute(.refresh, m)
        sendRoute(.select(.model, "vendor/other"), m)
        try Data("unreadable".utf8).write(to: m.providerRequestsFile)
        sendRoute(.apply, m)
        XCTAssertEqual(m.routePanel, .refused)
        sendRoute(.refresh, m)
        XCTAssertEqual(m.routePanel, .failed)
        XCTAssertEqual(try Data(contentsOf: m.providerRequestsFile), Data("unreadable".utf8))
        XCTAssertTrue(cli.ops("apply").isEmpty)
        XCTAssertTrue(cli.ops("cancel").isEmpty)
    }

    func testRouteBusyAndStaleRefusalsRequireFreshExplicitChoices() throws {
        let cli = CLI()
        let m = openRoutes(cli)
        for code in ["busy", "stale", "invalid_value"] {
            cli.answers["apply"] = { _ in ["ok": false, "error": ["code": code]] }
            sendRoute(.select(.provider, "server:desk"), m)
            sendRoute(.apply, m)
            XCTAssertEqual(m.routePanel, .refused)
            sendRoute(.apply, m)
            XCTAssertTrue(openRows().isEmpty)
            sendRoute(.refresh, m)
            XCTAssertEqual(m.routePanel?.canApply, false)
            XCTAssertEqual(m.routeSession?.draft?.choice?.provider, "openrouter")
        }
        let ids = cli.ops("apply").compactMap { $0["request_id"] as? String }
        XCTAssertEqual(ids.count, 3)
        XCTAssertEqual(Set(ids).count, 3)
        for request in ids {
            let expected: Object = ["request_id": request, "accept_pending": true,
                                   "route_picker": ["basis": basis, "provider": "server:desk", "model": "local:7B", "effort": "default"]]
            assertCLIRequests(cli.ops("apply").filter { $0["request_id"] as? String == request }, [expected])
        }
    }

    func testRouteLostReplyChecksByIDAndPendingResultWinsOnlyAfterReadback() throws {
        let cli = CLI()
        let m = openRoutes(cli)
        sendRoute(.select(.model, "vendor/other"), m)
        sendRoute(.apply, m)
        XCTAssertEqual(m.routePanel, .checking)
        let request = try XCTUnwrap(openRows().first?.id)
        sendRoute(.apply, m)
        let pending: Object = ["ticket": "wait", "request_id": request, "state": "waiting"]
        cli.status["settings_pending"] = [pending]
        cli.answers["result"] = { _ in ["ok": true, "state": "pending", "ticket": "wait"] }
        sendRoute(.refresh, m)
        XCTAssertEqual(openRows().first?.ticket, "wait")
        XCTAssertEqual(m.routePanel, .waiting(cancelTicket: "wait"))
        sendRoute(.apply, m)
        cli.status = routes(model: "vendor/other", effort: "default")
        cli.answers["result"] = { _ in ["ok": true, "state": "applied"] }
        sendRoute(.refresh, m)
        guard case .applied(let draft)? = m.routePanel else { return XCTFail("Did not confirm after pending") }
        XCTAssertEqual(draft.choice?.model, "vendor/other")
        XCTAssertTrue(openRows().isEmpty)
        XCTAssertGreaterThanOrEqual(cli.ops("result").count, 2)
        for body in cli.ops("result") { assertCLIRequests([body], [["request_id": request]]) }
        XCTAssertEqual(cli.ops("apply").count, 1)
    }

    func testRouteCancelOnlyTheConfirmedWaitingTicketOnce() {
        let cli = CLI()
        let m = openRoutes(cli)
        cli.answers["apply"] = { body in
            cli.status["settings_pending"] = [["state": "waiting", "ticket": "ours", "request_id": body["request_id"]!]]
            return ["ok": true, "state": "pending", "ticket": "ours"]
        }
        cli.answers["result"] = { _ in ["ok": true, "state": "pending", "ticket": "ours"] }
        sendRoute(.select(.effort, "low"), m)
        sendRoute(.apply, m)
        XCTAssertEqual(m.routePanel, .waiting(cancelTicket: "ours"))
        cli.hold = ["cancel"]
        sendRoute(.cancelChange("theirs"), m)
        sendRoute(.cancelChange("ours"), m)
        XCTAssertEqual(m.routePanel, .cancelling)
        sendRoute(.cancelChange("ours"), m)
        assertCLIRequests(cli.ops("cancel"), [["ticket": "ours"]])
        cli.status = routes()
        cli.held.removeFirst().reply(["ok": true, "state": "cancelled"])
        XCTAssertEqual(m.routePanel, .cancelled)
        XCTAssertTrue(openRows().isEmpty)
        sendRoute(.refresh, m)
        XCTAssertEqual(m.routePanel?.canApply, false)
        XCTAssertEqual(cli.ops("apply").count, 1)
    }

    func testRouteCannotCancelAMismatchedApplyingOrMalformedTicketAndReportsLostCancellation() throws {
        let cli = CLI()
        let m = openRoutes(cli)
        cli.answers["apply"] = { _ in ["ok": true, "state": "pending", "ticket": "ours"] }
        cli.answers["result"] = { _ in ["ok": true, "state": "pending", "ticket": "ours"] }
        sendRoute(.select(.effort, "low"), m)
        sendRoute(.apply, m)
        let request = try XCTUnwrap(openRows().first?.id)
        for (id, state) in [("another", "waiting"), (request, "applying"), (request, "unknown")] {
            cli.status["settings_pending"] = [["ticket": "ours", "request_id": id, "state": state]]
            sendRoute(.refresh, m)
            XCTAssertEqual(m.routePanel, .waiting(cancelTicket: nil))
            sendRoute(.cancelChange("ours"), m)
        }
        XCTAssertTrue(cli.ops("cancel").isEmpty)
        cli.status["settings_pending"] = [["ticket": "ours", "request_id": request, "state": "waiting"]]
        sendRoute(.refresh, m)
        sendRoute(.cancelChange("ours"), m)
        XCTAssertEqual(m.routePanel, .cancelFailed)
        XCTAssertEqual(openRows().first?.id, request)
        cli.answers["result"] = { _ in ["ok": true, "state": "cancelled"] }
        cli.status = routes()
        sendRoute(.refresh, m)
        XCTAssertEqual(m.routePanel, .cancelled)
        XCTAssertTrue(openRows().isEmpty)
        XCTAssertEqual(cli.ops("cancel").count, 1)
        XCTAssertEqual(cli.ops("apply").count, 1)
    }

    func testRouteImmediateRecoveryCannotBeOverwrittenByOriginalPendingCallback() {
        let cli = CLI()
        let m = openRoutes(cli)
        cli.answers["apply"] = { _ in ["ok": true, "state": "pending", "ticket": "t"] }
        cli.answers["result"] = { _ in ["ok": true, "state": "applied"] }
        sendRoute(.select(.effort, "low"), m)
        sendRoute(.apply, m)
        XCTAssertEqual(m.routePanel, .unconfirmed, "the fresh tuple still differs")
        XCTAssertTrue(openRows().isEmpty)
        XCTAssertEqual(cli.ops("apply").count, 1)
    }

    func testRouteNewPanelNeverConfirmsAnEarlierSubmission() {
        let cli = CLI()
        let m = openRoutes(cli)
        cli.hold = ["apply"]
        sendRoute(.select(.effort, "low"), m)
        sendRoute(.apply, m)
        sendRoute(.dismiss, m)
        pressProvider(m)
        XCTAssertEqual(m.routePanel, .busy)
        cli.status = routes(effort: "low")
        cli.held.removeFirst().reply(["ok": true, "state": "applied"])
        XCTAssertEqual(m.routePanel, .changed)
        sendRoute(.refresh, m)
        XCTAssertEqual(m.routeSession?.draft?.choice?.effort, "low")
        XCTAssertEqual(m.routePanel?.canApply, false)
        XCTAssertEqual(cli.ops("apply").count, 1)
    }
}

@MainActor
final class RoutePanelLayoutTests: XCTestCase {
    func testPanelAndItsVisibleContentFitInBothLanguagesAndAppearances() {
        _ = NSApplication.shared
        let examples = Screenshots.routeExamples
        let shots = Screenshots.all.filter { $0.name.hasPrefix("selector-") }
        XCTAssertEqual(shots.map(\.name), ["selector-current", "selector-models", "selector-long-labels", "selector-fixed", "selector-waiting"])
        for lang in Lang.allCases {
            for scheme in [ColorScheme.light, .dark] {
                for (shot, example) in zip(shots, examples) {
                    let view = RoutePanelView(panel: example.panel, l: L(lang, name: "Bree"), expanded: example.field, send: { _ in })
                    let size = NSHostingView(rootView: shot.view(lang).environment(\.colorScheme, scheme)).fittingSize
                    XCTAssertEqual(size, RoutePanelView.size)
                    XCTAssertLessThanOrEqual(size.width, Theme.mainSize.width)
                    // Measure without the fixed outer frame or ScrollView. An
                    // overflowing footer or a clipped last row must fail here.
                    let width = size.width - 2 * RoutePanelView.inset
                    let footer = NSHostingView(rootView: view.footer.fixedSize().environment(\.colorScheme, scheme)).fittingSize
                    let header = NSHostingView(rootView: view.header.fixedSize().environment(\.colorScheme, scheme)).fittingSize
                    XCTAssertLessThanOrEqual(footer.width, width, shot.name)
                    XCTAssertLessThanOrEqual(header.width, width, shot.name)
                    let content = view.content.frame(width: width - 18).fixedSize(horizontal: false, vertical: true)
                    let body = NSHostingView(rootView: content.environment(\.colorScheme, scheme)).fittingSize
                    XCTAssertGreaterThan(body.height, 40, shot.name)
                    XCTAssertLessThanOrEqual(body.height + header.height + footer.height + 2 * RoutePanelView.inset + 28 + 6,
                                             size.height, shot.name)
                    if example.name == "long-labels" { XCTAssertGreaterThan(body.height, 130, "both long IDs must wrap") }
                }
            }
        }
    }
}

extension ProvidersTests {
    private func profileRoutes(_ id: String, active: Bool, model: String, effort: String,
                               remembered: Object, echoes: Object) -> Object {
        var status = routes()
        var config = status["providers"] as! Object
        var profiles = config["profiles"] as! Object
        profiles[id] = remembered.merging(["configured": true]) { _, new in new }
        config["profiles"] = profiles
        var picker = status["route_picker"] as! Object
        var rows = picker["providers"] as! [Object]
        let options: [Object] = ["runtime", "stored"].map {
            ["id": $0, "label": $0, "efforts": ["low", "high"], "default_effort": "high"]
        }
        let row: Object = ["id": id, "model": model, "effort": effort, "models": options]
        rows.append(row.merging(echoes) { _, value in value })
        picker["providers"] = rows
        if active { config["active"] = id; picker["active"] = id }
        status["providers"] = config
        status["route_picker"] = picker
        return status
    }

    func testRouteProfileEchoesAreIndependentExactAndRequiredOnlyForDifferences() throws {
        func parse(_ ordinary: Object, _ echoes: Object) -> RoutePicker? {
            ProviderStatus.parse(profileRoutes("opencode", active: true, model: "runtime", effort: "low",
                                               remembered: ordinary, echoes: echoes))?.routePicker
        }
        let both: Object = ["model": "stored", "effort": "minimal"]
        let echoes: Object = ["profile_model": "stored", "profile_effort": "minimal"]
        XCTAssertNotNil(parse(both, echoes))
        XCTAssertNotNil(parse(["model": "stored"], ["profile_model": "stored"]))
        XCTAssertNotNil(parse(["effort": "minimal"], ["profile_effort": "minimal"]))
        XCTAssertNotNil(parse([:], [:]))
        XCTAssertNotNil(parse(["model": "", "effort": ""], [:]))
        XCTAssertNil(parse(["model": NSNull()], [:]))
        XCTAssertNil(parse(["effort": 1], [:]))
        XCTAssertNil(parse(["model": "runtime"], ["profile_model": "runtime"]))
        XCTAssertNil(parse(["effort": "low"], ["profile_effort": "low"]))
        XCTAssertNil(parse([:], ["profile_effort": NSNull()]))
        XCTAssertNil(parse([:], ["profile_model": "stored"]))
        XCTAssertNil(parse(["model": "é"], ["profile_model": "e\u{301}"]))
        for key in ["profile_model", "profile_effort"] {
            var patch = echoes
            patch.removeValue(forKey: key)
            XCTAssertNil(parse(both, patch))
            for invalid in [NSNull(), 1, "", "wrong"] as [Any] {
                patch[key] = invalid
                XCTAssertNil(parse(both, patch))
            }
        }
        let status = profileRoutes("opencode", active: true, model: "runtime", effort: "low",
                                   remembered: both, echoes: echoes)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: status), as: UTF8.self)
        XCTAssertNotNil(RoutePicker.decodeReply(Data(text.utf8)).flatMap(ProviderStatus.parse)?.routePicker)
        let repeated = text.replacingOccurrences(of: #""profile_model":"stored""#,
                                                 with: #""profile_\u006dodel":"stored","profile_model":"stored""#)
        XCTAssertNotEqual(text, repeated)
        let ordinary = try XCTUnwrap(RoutePicker.decodeReply(Data(repeated.utf8)).flatMap(ProviderStatus.parse))
        XCTAssertNil(ordinary.routePicker)
        XCTAssertTrue(ordinary.canSave)
    }

    func testRouteEffectiveDraftActivationAndDivergentReadback() throws {
        for id in ["opencode", "openai", "chatgpt"] {
            let cli = CLI()
            func status(_ active: Bool, _ effort: String) -> Object {
                profileRoutes(id, active: active, model: "runtime", effort: effort,
                              remembered: ["model": "stored", "effort": "minimal"],
                              echoes: ["profile_model": "stored", "profile_effort": "minimal"])
            }
            let m = openRoutes(cli, status: status(false, "low"))
            sendRoute(.select(.provider, id), m)
            XCTAssertEqual(m.routeSession?.draft?.choice, .init(provider: id, model: "runtime", effort: "low"))
            sendRoute(.select(.effort, "minimal"), m)
            cli.status = status(true, "low")
            cli.answers["apply"] = { _ in ["ok": true, "state": "applied"] }
            sendRoute(.apply, m)
            guard case .applied(let current)? = m.routePanel else { return XCTFail(id) }
            XCTAssertEqual(current.choice, .init(provider: id, model: "runtime", effort: "low"))
            sendRoute(.refresh, m)
            XCTAssertEqual(m.routeSession?.draft?.choice, current.choice)
            XCTAssertEqual(m.routePanel?.canApply, false)
            sendRoute(.select(.effort, "high"), m)
            // The profile now matches the submission, but the runtime has changed.
            cli.status = profileRoutes(id, active: true, model: "stored", effort: "high",
                                       remembered: ["model": "runtime", "effort": "high"], echoes: ["profile_model": "runtime"])
            sendRoute(.apply, m)
            XCTAssertEqual(m.routePanel, .unconfirmed)
            XCTAssertEqual(cli.ops("apply").count, 2)
            for (call, effort) in zip(cli.ops("apply"), ["low", "high"]) {
                let request = try XCTUnwrap(call["request_id"] as? String)
                assertCLIRequests([call], [["request_id": request, "accept_pending": true,
                    "route_picker": ["basis": basis, "provider": id, "model": "runtime", "effort": effort]]])
            }
        }
    }

    func testRouteIneligibleActiveRequiresExplicitHealthySelection() {
        var status = routes()
        var picker = status["route_picker"] as! Object
        let rows = picker["providers"] as! [Object]
        picker.removeValue(forKey: "active")
        status["route_picker"] = picker
        XCTAssertNil(ProviderStatus.parse(status)?.routePicker, "ordinary active is still eligible")
        picker["providers"] = [rows[1]]
        status["route_picker"] = picker
        let cli = CLI()
        let m = openRoutes(cli, status: status)
        guard case .ready(let draft)? = m.routePanel else { return XCTFail("healthy option was lost") }
        XCTAssertNil(draft.choice)
        XCTAssertEqual(draft.picker.providers.map(\.id), ["server:desk"])
        sendRoute(.apply, m)
        XCTAssertTrue(cli.ops("apply").isEmpty)
        sendRoute(.select(.provider, "server:desk"), m)
        XCTAssertTrue(m.routePanel?.canApply == true)
        for bad in ["server:desk", "openrouter", NSNull()] as [Any] {
            picker["active"] = bad
            status["route_picker"] = picker
            XCTAssertNil(ProviderStatus.parse(status)?.routePicker)
        }
    }

    func testRouteCoordinatorCLIStatuses() throws {
        guard let directory = ProcessInfo.processInfo.environment["SELECTOR_FIXTURE_DIR"] else {
            throw XCTSkip("Coordinator supplies four isolated setup-api status replies")
        }
        XCTAssertFalse(directory.isEmpty)
        // The two round-two directories have the same four file names.
        // The independent GLM sample distinguishes the two sets.
        var glmModel: String?
        for name in ["luna", "glm", "divergent", "legacy"] {
            let file = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(name + ".json")
            let data = try Data(contentsOf: file)
            XCTAssertLessThanOrEqual(data.count, 1 << 20, name)
            let json = try XCTUnwrap(RoutePicker.decodeReply(data), name)
            let status = try XCTUnwrap(ProviderStatus.parse(json), name)
            XCTAssertTrue(status.canSave, name)
            let picker = try XCTUnwrap(status.routePicker, name)
            var draft = RouteDraft(picker)
            let active = try XCTUnwrap(draft.choice, name)
            XCTAssertNil(draft.change)
            if name == "divergent" {
                XCTAssertEqual(active.provider, "opencode")
                let remembered = try XCTUnwrap(status.rows.first { $0.id == "opencode" }?.model)
                let wire = try XCTUnwrap(json["route_picker"] as? Object)
                let rows = try XCTUnwrap(wire["providers"] as? [Object])
                let row = try XCTUnwrap(rows.first { $0["id"] as? String == "opencode" })
                XCTAssertEqual(row["profile_model"] as? String, remembered)
                XCTAssertNotEqual(active.model, remembered)
                XCTAssertEqual(active.model, row["model"] as? String)
                let glm = try XCTUnwrap(glmModel)
                if glm.contains("flash") {
                    XCTAssertEqual(active.model, glm)
                    XCTAssertEqual(remembered, "gpt-5.6-luna")
                } else {
                    XCTAssertEqual(active.model, "gpt-5.6-luna")
                    XCTAssertTrue(remembered.contains("glm") && (remembered.contains("flash") || remembered == glm))
                }
                let providers = try XCTUnwrap(json["providers"] as? Object)
                let profiles = try XCTUnwrap(providers["profiles"] as? Object)
                let ordinary = try XCTUnwrap(profiles["opencode"] as? Object)
                let effort = try XCTUnwrap(ordinary["effort"] as? String)
                XCTAssertEqual(status.rows.first { $0.id == "opencode" }?.effort, effort)
                XCTAssertEqual(active.effort, row["effort"] as? String)
                XCTAssertEqual(row["profile_effort"] as? String, active.effort == effort ? nil : effort)
                XCTAssertTrue(try XCTUnwrap(draft.model).efforts.contains(active.effort))
            } else {
                XCTAssertEqual(active.provider, "openrouter", name)
                XCTAssertTrue(status.openRouter?.inUse == true)
                XCTAssertEqual(active.model, draft.model?.id)
                if name == "legacy" {
                    if try XCTUnwrap(glmModel).contains("flash") {
                        XCTAssertEqual(active.model, "deepseek/deepseek-v4.1-flash-1214")
                    } else {
                        XCTAssertTrue(active.model.hasPrefix("google/gemini-"))
                    }
                    if let ordinary = status.openRouter?.model, !ordinary.isEmpty {
                        XCTAssertEqual(active.model, ordinary)
                    }
                    XCTAssertTrue(try XCTUnwrap(draft.model).efforts.contains(active.effort))
                    continue
                }
                draft.select(.provider, id: "opencode")
                XCTAssertEqual(draft.choice?.provider, "opencode")
                let effort = name == "luna" ? "low" : "high"
                XCTAssertEqual(draft.choice?.effort, effort)
                let model = try XCTUnwrap(draft.model)
                XCTAssertTrue(model.efforts.contains(effort))
                XCTAssertFalse(model.efforts.contains(name == "luna" ? "minimal" : "medium"))
                let profile = try XCTUnwrap(status.rows.first { $0.id == "opencode" })
                XCTAssertEqual(profile.effort, name == "luna" ? "minimal" : "medium")
                if name == "luna" {
                    XCTAssertEqual(model.id, "gpt-5.6-luna")
                } else {
                    XCTAssertTrue(model.id.contains("glm") && (model.id.contains("flash") || model.id.contains("5.3")))
                    glmModel = model.id
                }
                XCTAssertNotNil(draft.change)
            }
        }
    }
}

extension ProvidersTests {
    private func submitLow(_ cli: CLI) -> AppModel {
        let m = openRoutes(cli)
        sendRoute(.select(.effort, "low"), m)
        sendRoute(.apply, m)
        return m
    }

    func testRouteDelayedCommitSurvivesLostReplyReopenAndRelaunch() throws {
        let cli = CLI()
        cli.hold = ["result"]
        let m = submitLow(cli)
        let request = try XCTUnwrap(openRows().first)
        let journal = String(decoding: try Data(contentsOf: m.providerRequestsFile), as: UTF8.self)
        XCTAssertFalse(journal.contains("vendor/current"))
        XCTAssertFalse(journal.contains(try XCTUnwrap(m.snapshot?.adoption?.dataRoot)))
        sendRoute(.refresh, m)
        sendRoute(.apply, m)
        XCTAssertEqual(cli.held.count, 1)
        cli.held.removeFirst().reply(["ok": true, "state": "uncertain", "in_flight": true])
        XCTAssertEqual(m.routePanel, .checking)
        XCTAssertEqual(cli.ops("result").count, 1)
        cli.hold = []
        cli.answers["result"] = { _ in ["ok": true, "state": "uncertain", "in_flight": true] }
        sendRoute(.dismiss, m)
        pressProvider(m)
        XCTAssertEqual(m.routePanel, .checking)
        XCTAssertEqual(m.routeSession?.request, request.id)
        sendRoute(.apply, m)
        sendRoute(.dismiss, m)
        let reopened = openRoutes(cli)
        XCTAssertEqual(reopened.routePanel, .checking)
        XCTAssertEqual(openRows(), [request])
        XCTAssertTrue(reopened.providerChangeBlocked)
        cli.status = routes(effort: "low")
        cli.answers["result"] = { _ in ["ok": true, "state": "applied"] }
        cli.hold = ["status"]
        sendRoute(.refresh, reopened)
        cli.held.removeFirst().reply(cli.status)
        XCTAssertEqual(reopened.routePanel, .reading)
        cli.held.removeFirst().reply(cli.status)
        guard case .applied(let draft)? = reopened.routePanel else { return XCTFail("Missing fresh recovery") }
        XCTAssertEqual(draft.choice?.effort, "low")
        XCTAssertFalse(reopened.providerChangeBlocked)
        XCTAssertTrue(openRows().isEmpty)
        XCTAssertEqual(cli.ops("apply").count, 1)
        XCTAssertEqual(cli.ops("result").count, 4)
        for body in cli.ops("result") { assertCLIRequests([body], [["request_id": request.id]]) }
    }

    func testRouteUncertainApplyAndResultRecoverOnlyOriginalPendingTicket() throws {
        let cli = CLI()
        cli.answers["apply"] = { _ in ["ok": false, "error": ["code": "uncertain"]] }
        cli.answers["result"] = { _ in ["ok": true, "state": "uncertain", "in_flight": true] }
        let m = submitLow(cli)
        let request = try XCTUnwrap(openRows().first)
        XCTAssertEqual(m.routePanel, .checking)
        cli.status["settings_pending"] = [["request_id": request.id, "ticket": "original", "state": "waiting"]]
        cli.answers["result"] = { _ in ["ok": true, "state": "pending", "ticket": "original"] }
        sendRoute(.refresh, m)
        XCTAssertEqual(m.routePanel, .waiting(cancelTicket: "original"))
        sendRoute(.dismiss, m)
        cli.answers["result"] = { _ in ["ok": true, "state": "pending", "ticket": "replacement"] }
        let reopened = openRoutes(cli, status: cli.status)
        XCTAssertEqual(openRows().first?.ticket, "original")
        sendRoute(.cancelChange("replacement"), reopened)
        XCTAssertTrue(cli.ops("cancel").isEmpty)
        cli.hold = ["result"]
        sendRoute(.cancelChange("original"), reopened)
        XCTAssertEqual(reopened.routePanel, .cancelling)
        sendRoute(.cancelChange("original"), reopened)
        cli.hold = []
        cli.held.removeFirst().reply(["ok": true, "state": "uncertain", "in_flight": true])
        XCTAssertEqual(reopened.routePanel, .cancelFailed)
        XCTAssertEqual(openRows().first?.ticket, "original")
        cli.status = routes()
        cli.answers["result"] = { _ in ["ok": true, "state": "cancelled"] }
        sendRoute(.refresh, reopened)
        XCTAssertEqual(reopened.routePanel, .cancelled)
        XCTAssertTrue(openRows().isEmpty)
        assertCLIRequests(cli.ops("cancel"), [["ticket": "original"]])
        XCTAssertEqual(cli.ops("apply").count, 1)
        for body in cli.ops("result") { assertCLIRequests([body], [["request_id": request.id]]) }
    }

    func testRouteTerminalUncertaintyAndUnknownRequireExplicitEvidence() throws {
        for terminal in ["uncertain", "unknown"] {
            let cli = CLI()
            cli.answers["apply"] = { _ in ["ok": true, "state": "uncertain", "in_flight": false] }
            cli.answers["result"] = { _ in ["ok": true, "state": "unknown"] }
            let m = submitLow(cli)
            XCTAssertEqual(m.routePanel, .checking, "unknown may precede admission")
            var request = try XCTUnwrap(openRows().first)
            request.sent = Date(timeIntervalSinceNow: -600)
            XCTAssertTrue(ProviderRequestsFile.write([request], m.providerRequestsFile))
            let unresolved: [Object] = [
                ["ok": true, "state": "uncertain"], ["ok": true, "state": "uncertain", "in_flight": 0],
                ["ok": true, "state": "uncertain", "in_flight": true], ["ok": true, "state": "pending"],
                ["ok": true, "state": "pending", "ticket": ""], ["ok": true, "state": "unsupported"],
                ["ok": false, "error": ["code": "settings_unreadable"]],
                ["ok": true, "state": "applied", "request_id": "someone-else"]
            ]
            for reply in unresolved {
                cli.answers["result"] = { _ in reply }
                let count = cli.ops("result").count
                sendRoute(.refresh, m)
                XCTAssertEqual(cli.ops("result").count, count + 1)
                XCTAssertEqual(m.routePanel, .checking)
                XCTAssertEqual(openRows(), [request])
                sendRoute(.apply, m)
            }
            cli.status = routes(effort: "low")
            var last: Object = ["ok": true, "state": terminal]
            if terminal == "uncertain" { last["in_flight"] = false }
            cli.answers["result"] = { _ in last }
            var reads = cli.ops("status").count
            sendRoute(.refresh, m)
            if terminal == "unknown" {
                XCTAssertEqual(cli.ops("status").count, reads + 1)
                XCTAssertEqual(m.routePanel, .checking)
                XCTAssertEqual(openRows(), [request])
                XCTAssertTrue(m.providerChangeBlocked)
                cli.answers["result"] = { _ in
                    ["ok": true, "state": "unknown", "request_id": request.id, "admission_closed": true]
                }
                reads = cli.ops("status").count
                sendRoute(.refresh, m)
            }
            XCTAssertEqual(cli.ops("status").count, reads + 2)
            XCTAssertEqual(m.routePanel, .unconfirmed)
            XCTAssertTrue(openRows().isEmpty)
            XCTAssertFalse(m.providerChangeBlocked)
            sendRoute(.refresh, m)
            XCTAssertEqual(m.routeSession?.draft?.choice?.effort, "low")
            XCTAssertEqual(cli.ops("apply").count, 1)
        }
    }

    func testRouteRefusalAndOwnerRestartOnApplyAndRecovery() {
        let unsupported: Object = ["ok": false, "error": ["code": "owner_protocol_unsupported"]]
        let cases: [(Object?, Object?, RoutePanel)] = [
            (unsupported, nil, .restart),
            (nil, unsupported, .restart),
            (nil, ["ok": true, "state": "refused", "code": "owner_protocol_unsupported"], .restart),
            (nil, ["ok": true, "state": "refused", "code": "stale"], .refused)
        ]
        for (immediate, final, expected) in cases {
            let cli = CLI()
            cli.answers["apply"] = { _ in immediate }
            cli.answers["result"] = { _ in ["ok": true, "state": "uncertain", "in_flight": true] }
            let m = submitLow(cli)
            if let final {
                XCTAssertEqual(m.routePanel, .checking)
                cli.answers["result"] = { _ in final }
                sendRoute(.refresh, m)
            }
            XCTAssertEqual(m.routePanel, expected)
            if expected == .restart { XCTAssertEqual(m.settings.providers.notice, "restart_needed") }
            XCTAssertTrue(openRows().isEmpty)
            XCTAssertFalse(m.providerChangeBlocked)
            XCTAssertEqual(cli.ops("apply").count, 1)
        }
    }

    func testRouteStaleCallbacksAndUnreadableOrMalformedJournalCannotSettle() throws {
        let cli = CLI()
        cli.hold = ["result"]
        let m = submitLow(cli)
        let record = try XCTUnwrap(openRows().first)
        let root = try XCTUnwrap(m.snapshot?.adoption?.dataRoot)
        m.snapshot?.adoption?.dataRoot = "/other"
        sendRoute(.refresh, m)
        XCTAssertEqual(cli.ops("result").count, 1)
        m.snapshot?.adoption?.dataRoot = root
        cli.held.removeFirst().reply(["ok": true, "state": "refused"])
        XCTAssertEqual(openRows(), [record])
        sendRoute(.refresh, m)
        let late = cli.held.removeFirst()
        var invalid = record
        invalid.ticket = ""
        for bytes in [Data("{".utf8), try JSONEncoder().encode([invalid]), try JSONEncoder().encode([record, record])] {
            try bytes.write(to: m.providerRequestsFile)
            XCTAssertNil(ProviderRequestsFile.read(m.providerRequestsFile))
            sendRoute(.dismiss, m)
            pressProvider(m)
            XCTAssertEqual(m.routePanel, .failed)
            sendRoute(.apply, m)
            XCTAssertEqual(try Data(contentsOf: m.providerRequestsFile), bytes)
        }
        late.reply(["ok": true, "state": "applied"])
        XCTAssertNil(ProviderRequestsFile.read(m.providerRequestsFile))
        XCTAssertEqual(cli.ops("result").count, 2)
        XCTAssertTrue(ProviderRequestsFile.write([record], m.providerRequestsFile))
        cli.hold = []
        cli.answers["result"] = { _ in ["ok": true, "state": "applied"] }
        sendRoute(.refresh, m)
        XCTAssertEqual(m.routePanel, .unconfirmed, "the current effort still differs")
        XCTAssertTrue(openRows().isEmpty)
        XCTAssertEqual(cli.ops("apply").count, 1)
    }
}

extension ProvidersTests {
    func testRouteIDVectorTimebaseAndExactBytes() throws {
        let boot = "00000000-1234-5678-90ab-0123456789ab"
        let expected = "mac-r3-0000000012345678-0000000000000550-0123456789abcdef"
        let id = try XCTUnwrap(RouteRequestID.encode(boot: boot, ticks: 1_000_750_000_000,
                                                     numer: 1, denom: 1, nonce: 0x0123456789abcdef))
        XCTAssertEqual(Array(id.utf8), Array(expected.utf8))
        XCTAssertTrue(RouteRequestID.valid(id))
        XCTAssertEqual(RouteRequestID.encode(boot: boot.uppercased(), ticks: 24_018_000_000,
                                             numer: 125, denom: 3, nonce: 0x0123456789abcdef), expected)
        // The intermediate product needs more than 64 bits. Both timebase
        // factors cancel, leaving 1000 seconds plus a fraction.
        XCTAssertEqual(RouteRequestID.encode(boot: boot, ticks: 1_000_999_999_999,
                                             numer: .max, denom: .max, nonce: 0x0123456789abcdef), expected)
        XCTAssertNil(RouteRequestID.encode(boot: boot, ticks: .max, numer: .max, denom: 1, nonce: 0))
        XCTAssertNil(RouteRequestID.encode(boot: boot, ticks: 1, numer: 1, denom: 0, nonce: 0))
        XCTAssertNil(RouteRequestID.encode(boot: boot, ticks: 1, numer: 0, denom: 1, nonce: 0))
        for bad in ["", "unknown-boot", boot + "\n", String(boot.dropLast()) + "z"] {
            XCTAssertNil(RouteRequestID.encode(boot: bad, ticks: 0, numer: 1, denom: 1, nonce: 0))
        }
        for bad in [id + "\n", id + "0", String(id.dropFirst()), String(id.dropLast()), id.uppercased(),
                    id.replacingOccurrences(of: "5678-", with: "5678_"),
                    id.replacingOccurrences(of: "0550-", with: "0550:"),
                    id.replacingOccurrences(of: "r3-", with: "r3_"),
                    id.replacingOccurrences(of: "0550", with: "０550"),
                    id.replacingOccurrences(of: "0550", with: "0g50"),
                    String(id.dropLast()) + "F", "mac-0123456789abcdef"] {
            XCTAssertFalse(RouteRequestID.valid(bad))
        }
        XCTAssertTrue(JSONValue.matches(ProviderRequest.newID(), "^mac-[0-9a-f]{16}$"))
    }

    func testRouteUnavailableDeadlineNeverSendsOrJournals() {
        let cli = CLI()
        let m = openRoutes(cli)
        m.routeRequestID = { nil }
        sendRoute(.select(.effort, "low"), m)
        sendRoute(.apply, m)
        XCTAssertEqual(m.routePanel, .failed)
        XCTAssertTrue(openRows().isEmpty)
        XCTAssertEqual(cli.calls.map(\.operation), ["status"])
        sendRoute(.refresh, m)
        XCTAssertEqual(m.routeSession?.draft?.choice?.effort, "high")
        XCTAssertFalse(m.providerChangeBlocked)
    }

    func testRouteAgedUnknownSurvivesRelaunchAndRejectsConflictingProof() throws {
        let cli = CLI()
        cli.answers["result"] = { _ in ["ok": true, "state": "unknown"] }
        let m = submitLow(cli)
        var record = try XCTUnwrap(openRows().first)
        record.sent = Date(timeIntervalSinceNow: -600)
        XCTAssertTrue(ProviderRequestsFile.write([record], m.providerRequestsFile))
        sendRoute(.refresh, m)
        XCTAssertEqual(m.routePanel, .checking)
        XCTAssertEqual(openRows(), [record])
        sendRoute(.dismiss, m)
        let reopened = openRoutes(cli, status: routes(effort: "low"))
        XCTAssertEqual(reopened.routePanel, .checking)
        XCTAssertEqual(openRows(), [record])
        let proof: Object = ["ok": true, "state": "unknown", "request_id": record.id, "admission_closed": true]
        XCTAssertEqual(record.routeOutcome(proof, result: false), .noAnswer)
        let patches: [Object] = [
            ["ok": false], ["ok": 1], ["request_id": NSNull()], ["request_id": record.id + "0"],
            ["admission_closed": 1], ["admission_closed": 0], ["admission_closed": false],
            ["admission_closed": NSNull()], ["admission_closed": "true"], ["ticket": "other"],
            ["in_flight": true], ["in_flight": false], ["error": ["code": "owner_protocol_unsupported"]],
            ["code": "uncertain"], ["applied": ["route_picker"]], ["state": "applied"],
            ["state": "uncertain", "in_flight": false], ["state": "pending", "ticket": "other"]
        ]
        let duplicate = #"{"ok":true,"state":"unknown","request_id":"\#(record.id)","admission_closed":false,"admission_\u0063losed":true}"#
        XCTAssertNil(RoutePicker.decodeReply(Data(duplicate.utf8), selector: true))
        let missing: Object = ["ok": true, "state": "unknown", "admission_closed": true]
        for reply in [missing] + patches.map({ proof.merging($0) { _, value in value } }) {
            cli.answers["result"] = { _ in reply }
            let count = cli.calls.count
            sendRoute(.refresh, reopened)
            sendRoute(.apply, reopened)
            reopened.provider(.use("server:desk"))
            XCTAssertEqual(cli.calls.dropFirst(count).map(\.operation), ["status", "result"])
            XCTAssertEqual(reopened.routePanel, .checking)
            XCTAssertTrue(reopened.providerChangeBlocked)
            XCTAssertEqual(openRows(), [record])
        }
        cli.answers["result"] = { _ in proof }
        sendRoute(.refresh, reopened)
        XCTAssertEqual(reopened.routePanel, .unconfirmed)
        XCTAssertEqual(reopened.settings.providers.notice, "not_confirmed")
        XCTAssertTrue(openRows().isEmpty)
        XCTAssertFalse(reopened.providerChangeBlocked)
        XCTAssertEqual(cli.ops("apply").count, 1)
        for body in cli.ops("result") { assertCLIRequests([body], [["request_id": record.id]]) }
        reopened.provider(.add)
        XCTAssertEqual(reopened.settings.providers.sheet?.page, .choose)
    }

    func testRouteLegacyTicketNeverUsesAdmissionProof() throws {
        let cli = CLI()
        let m = model(cli)
        let record = ProviderRequest(id: "mac-0123456789abcdef", what: "route_picker",
                                     sent: Date(timeIntervalSinceNow: -600), row: "openrouter", ticket: "old")
        XCTAssertTrue(ProviderRequestsFile.write([record], m.providerRequestsFile))
        cli.answers["result"] = { _ in ["ok": true, "state": "unknown"] }
        let reopened = openRoutes(cli)
        XCTAssertEqual(openRows(), [record])
        cli.answers["result"] = { _ in
            ["ok": true, "state": "unknown", "request_id": record.id, "admission_closed": true]
        }
        sendRoute(.refresh, reopened)
        XCTAssertEqual(openRows(), [record])
        XCTAssertTrue(reopened.providerChangeBlocked)
        XCTAssertEqual(reopened.routePanel, .waiting(cancelTicket: nil))
        cli.answers["result"] = { _ in ["ok": true, "state": "uncertain", "in_flight": false] }
        sendRoute(.refresh, reopened)
        XCTAssertEqual(reopened.routePanel, .unconfirmed)
        XCTAssertFalse(reopened.providerChangeBlocked)
        XCTAssertTrue(cli.ops("apply").isEmpty)
    }

    func testRouteClosureAndOrphanRequireFreshReadablePendingList() throws {
        for orphan in [false, true] {
            let cli = CLI()
            cli.hold = ["result"]
            let m = submitLow(cli)
            let record = try XCTUnwrap(openRows().first)
            let terminal: Object = orphan
                ? ["ok": true, "request_id": record.id, "state": "uncertain", "in_flight": false]
                : ["ok": true, "request_id": record.id, "state": "unknown", "admission_closed": true]
            cli.hold = ["status"]
            cli.held.removeFirst().reply(terminal)
            XCTAssertEqual(openRows(), [record])
            XCTAssertTrue(m.providerChangeBlocked)
            XCTAssertEqual(cli.held.count, 1)
            cli.held.removeFirst().reply(nil)
            XCTAssertEqual(m.routePanel, .checking)
            XCTAssertEqual(openRows(), [record])
            cli.hold = []
            cli.answers["result"] = { _ in terminal }
            let pendingLists: [[Any]] = [
                [NSNull()], [["ticket": "active", "state": "waiting", "request_id": record.id]],
                [["ticket": "active", "state": "applying", "request_id": record.id]],
                [["ticket": "unidentified", "state": "waiting"]]
            ]
            for pending in pendingLists {
                cli.status["settings_pending"] = pending
                let before = cli.calls.count
                sendRoute(.refresh, m)
                XCTAssertEqual(cli.calls.dropFirst(before).map(\.operation), ["status", "result", "status"])
                XCTAssertEqual(openRows(), [record])
                XCTAssertEqual(m.routePanel, .checking)
                sendRoute(.apply, m)
            }
            cli.status = routes(effort: orphan ? "low" : "high")
            sendRoute(.refresh, m)
            XCTAssertEqual(m.routePanel, .unconfirmed)
            XCTAssertTrue(openRows().isEmpty)
            XCTAssertFalse(m.providerChangeBlocked)
            XCTAssertEqual(m.settings.providers.status?.routePicker?.current?.effort, orphan ? "low" : "high")
            XCTAssertEqual(cli.ops("apply").count, 1)
        }
    }

    func testRouteClosureReadCannotReleaseChangedRecordOrAdoption() throws {
        let cli = CLI()
        let m = submitLow(cli)
        var record = try XCTUnwrap(openRows().first)
        cli.answers["result"] = { body in
            ["ok": true, "schema": 2, "request_id": body["request_id"]!, "state": "unknown", "admission_closed": true]
        }
        cli.hold = ["status"]
        sendRoute(.refresh, m)
        cli.held.removeFirst().reply(cli.status)
        XCTAssertEqual(m.routePanel, .reading)
        record.ticket = "admitted"
        XCTAssertTrue(ProviderRequestsFile.write([record], m.providerRequestsFile))
        cli.held.removeFirst().reply(cli.status)
        XCTAssertEqual(openRows(), [record])
        XCTAssertTrue(m.providerChangeBlocked)
        sendRoute(.dismiss, m)
        pressProvider(m)
        cli.held.removeFirst().reply(cli.status)
        let root = try XCTUnwrap(m.snapshot?.adoption?.dataRoot)
        m.snapshot?.adoption?.dataRoot = "/other"
        m.snapshot?.adoption?.dataRoot = root
        cli.held.removeFirst().reply(cli.status)
        XCTAssertEqual(m.routePanel, .changed)
        XCTAssertEqual(openRows(), [record])
        XCTAssertTrue(m.providerChangeBlocked)
        XCTAssertEqual(cli.ops("apply").count, 1)
        XCTAssertTrue(cli.held.isEmpty)
    }
}

extension ProvidersTests {
    func testRouteCancelDuringHeldLookupFromPanelAndSettings() throws {
        for settings in [false, true] {
            for lost in [false, true] {
                let cli = CLI()
                cli.hold = ["result", "cancel"]
                let m = pendingPinChange(cli, pin: nil)
                let record = try XCTUnwrap(openRows().first)
                XCTAssertEqual(record.ticket, "later")
                XCTAssertEqual(cli.held.count, 1)
                let lookup = cli.held.removeFirst()
                assertCLIRequests([lookup.body], [["request_id": record.id]])
                XCTAssertEqual(m.routePanel, .waiting(cancelTicket: "later"))
                if settings {
                    // Only the optional extension is broken. The ordinary
                    // pending list still identifies the waiting request.
                    cli.status["route_picker"] = NSNull()
                    m.settings(.pane(.providers))
                    XCTAssertNil(m.settings.providers.status?.routePicker)
                    XCTAssertEqual(m.routePanel, .waiting(cancelTicket: nil))
                    XCTAssertTrue(m.settings.providers.canCancel("later"))
                    m.settings(.provider(m.settings.providers.cancelEvent("later")))
                } else {
                    sendRoute(.cancelChange("later"), m)
                }
                XCTAssertEqual(m.routePanel, .cancelling)
                XCTAssertFalse(m.settings.providers.canCancel("later"))
                sendRoute(.cancelChange("later"), m)
                m.settings(.provider(.cancelChange("later")))
                XCTAssertTrue(cli.ops("cancel").isEmpty)
                cli.hold.insert("status")
                lookup.reply(lost ? nil : ["ok": true, "request_id": record.id, "state": "pending", "ticket": "later"])
                XCTAssertEqual(m.routePanel, .cancelling)
                XCTAssertTrue(cli.ops("cancel").isEmpty)
                XCTAssertEqual(cli.held.count, 1)
                cli.hold.remove("status")
                cli.held.removeFirst().reply(cli.status)
                XCTAssertEqual(m.routePanel, .cancelling)
                m.settings(.provider(m.settings.providers.cancelEvent("later")))
                assertCLIRequests(cli.ops("cancel"), [["ticket": "later"]])
                XCTAssertEqual(openRows(), [record])
                cli.status = routes()
                cli.held.removeFirst().reply(["ok": true, "state": "cancelled", "ticket": "later", "request_id": record.id])
                XCTAssertEqual(m.routePanel, .cancelled)
                XCTAssertTrue(openRows().isEmpty)
                XCTAssertFalse(m.providerChangeBlocked)
                XCTAssertEqual(cli.ops("apply").count, 1)
                XCTAssertEqual(cli.ops("result").count, 1)
                XCTAssertTrue(cli.held.isEmpty)
            }
        }
    }

    func testRouteHeldCancelRejectsReplacementApplyingStaleOwnershipAndFailedRead() throws {
        for scenario in ["replacement", "differentID", "applying", "badState", "differentTicket", "staleReceipt",
                         "adoption", "lostStatus", "failedLookup", "alreadyApplied"] {
            let cli = CLI()
            cli.hold = ["result"]
            let m = pendingPinChange(cli, pin: nil)
            var record = try XCTUnwrap(openRows().first)
            let lookup = cli.held.removeFirst()
            let click = m.settings.providers.cancelEvent("later")
            m.settings(.provider(click))
            XCTAssertEqual(m.routePanel, .cancelling)
            var reply: Object = ["ok": true, "request_id": record.id, "state": "pending", "ticket": "later"]
            switch scenario {
            case "replacement":
                cli.status["settings_pending"] = [["request_id": record.id, "ticket": "replacement", "state": "waiting"]]
            case "differentID":
                cli.status["settings_pending"] = [["request_id": "someone-else", "ticket": "later", "state": "waiting"]]
            case "applying", "badState":
                cli.status["settings_pending"] = [["request_id": record.id, "ticket": "later", "state": scenario]]
            case "differentTicket":
                reply["ticket"] = "replacement"
            case "staleReceipt":
                record.route = RouteReceipt(root: try XCTUnwrap(m.snapshot?.adoption?.dataRoot),
                                            choice: .init(provider: "openrouter", model: "vendor/other", effort: "low"))
                XCTAssertTrue(ProviderRequestsFile.write([record], m.providerRequestsFile))
            case "adoption":
                let root = try XCTUnwrap(m.snapshot?.adoption?.dataRoot)
                m.snapshot?.adoption?.dataRoot = "/other"
                m.snapshot?.adoption?.dataRoot = root
            case "lostStatus":
                cli.answers["status"] = { _ in nil }
            case "failedLookup":
                reply = ["ok": false, "error": ["code": "settings_unreadable"]]
            default:
                cli.status = routes(effort: "low")
                reply = ["ok": true, "request_id": record.id, "state": "applied"]
            }
            lookup.reply(reply)
            XCTAssertTrue(m.settings.providers.cancelling.isEmpty, scenario)
            XCTAssertTrue(cli.ops("cancel").isEmpty, scenario)
            XCTAssertEqual(cli.ops("result").count, 1, scenario)
            XCTAssertEqual(cli.ops("apply").count, 1, scenario)
            if scenario == "alreadyApplied" {
                guard case .applied? = m.routePanel else { return XCTFail("Missing actual outcome") }
                XCTAssertTrue(openRows().isEmpty)
                continue
            }
            XCTAssertEqual(openRows(), [record], scenario)
            XCTAssertEqual(m.settings.providers.notice, "cancel_not_confirmed", scenario)
            if scenario == "adoption" {
                XCTAssertEqual(m.routePanel, .changed)
            } else {
                XCTAssertEqual(m.routePanel, .cancelFailed, scenario)
            }
            if scenario == "replacement" {
                XCTAssertFalse(m.settings.providers.canCancel("replacement"))
                m.provider(.cancelChange("replacement"))
            } else if scenario == "staleReceipt" {
                m.settings(.provider(click))
            }
            XCTAssertTrue(cli.ops("cancel").isEmpty, scenario)
            XCTAssertTrue(ProviderRequestsFile.write([], m.providerRequestsFile))
        }
    }

    func testRouteSettingsCancelNeedsExactWaitingEvidenceWhenPickerIsBroken() throws {
        let cli = CLI()
        let m = pendingPinChange(cli, pin: nil)
        let record = try XCTUnwrap(openRows().first)
        cli.status["route_picker"] = ["broken": true]
        let waiting = ["request_id": record.id, "ticket": "later", "state": "waiting"]
        for list in [[waiting, waiting], [["ticket": "later", "state": "waiting"]],
                     [["request_id": record.id, "ticket": "later", "state": "applying"]],
                     [["request_id": "other", "ticket": "later", "state": "waiting"]]] {
            cli.status["settings_pending"] = list
            m.settings(.pane(.providers))
            XCTAssertFalse(m.settings.providers.canCancel("later"))
            m.provider(.cancelChange("later"))
            XCTAssertTrue(cli.ops("cancel").isEmpty)
        }
        cli.status["settings_pending"] = [waiting]
        m.settings(.provider(.refresh))
        XCTAssertTrue(m.settings.providers.canCancel("later"))
        cli.answers["cancel"] = { _ in ["ok": true, "state": "cancelled", "ticket": "later"] }
        cli.status = routes()
        m.settings(.provider(m.settings.providers.cancelEvent("later")))
        assertCLIRequests(cli.ops("cancel"), [["ticket": "later"]])
        XCTAssertTrue(openRows().isEmpty)
        XCTAssertEqual(m.routePanel, .cancelled)
    }

    func testRouteDuplicatePickerDoesNotHideUnambiguousSettingsTicket() throws {
        let cli = CLI()
        let m = pendingPinChange(cli, pin: nil)
        let record = try XCTUnwrap(openRows().first)
        let json = String(decoding: try JSONSerialization.data(withJSONObject: cli.status), as: UTF8.self)
        let broken = json.replacingOccurrences(of: #""basis":"#, with: #""basis":"other","basis":"#)
        XCTAssertNotEqual(json, broken)
        cli.status = try XCTUnwrap(RoutePicker.decodeReply(Data(broken.utf8)))
        m.settings(.pane(.providers))
        XCTAssertNil(m.settings.providers.status?.routePicker)
        XCTAssertTrue(m.settings.providers.canCancel("later"))
        for ambiguous in [
            broken.replacingOccurrences(of: #""ticket":"#, with: #""t\u0069cket":"other","ticket":"#),
            broken.replacingOccurrences(of: #""settings_pending":"#, with: #""settings_pending":[],"settings_pending":"#)
        ] {
            XCTAssertNotEqual(ambiguous, broken)
            cli.status = try XCTUnwrap(RoutePicker.decodeReply(Data(ambiguous.utf8)))
            m.settings(.provider(.refresh))
            XCTAssertFalse(m.settings.providers.canCancel("later"))
            XCTAssertNil(m.settings.providers.status?.routePending)
            XCTAssertEqual(openRows(), [record])
        }
        XCTAssertTrue(cli.ops("cancel").isEmpty)
    }
}

extension ProvidersTests {
    func testMainFaceUsesEffectiveOwnerAndStoredModelAcrossEffortEdits() throws {
        for (running, remembered, before, after) in [
            ("glm-flash", "gpt-5.6-luna", "high", "low"),
            ("gpt-5.6-luna", "glm-flash", "low", "high")
        ] {
            func status(_ effort: String) -> Object {
                let profile: Object = ["model": remembered, "effort": "minimal"]
                var json = profileRoutes("opencode", active: true, model: running, effort: effort, remembered: profile,
                                         echoes: ["profile_model": remembered, "profile_effort": "minimal"])
                var picker = json["route_picker"] as! Object
                var rows = picker["providers"] as! [Object]
                rows[rows.count - 1]["models"] = [running, remembered].map { id -> Object in
                    ["id": id, "label": id, "efforts": ["low", "high"], "default_effort": "high"]
                }
                picker["providers"] = rows
                json["route_picker"] = picker
                return json
            }
            let cli = CLI()
            let m = openRoutes(cli, status: status(before))
            func checkFreshHost(_ effort: String) throws {
                let current = try XCTUnwrap(m.settings.providers.status?.routePicker?.current)
                XCTAssertEqual(current, .init(provider: "opencode", model: running, effort: effort))
                XCTAssertEqual(m.settings.providers.status?.rows.first { $0.inUse }?.model, remembered)
                let display = ["provider": "OpenCode", "model": running]
                let discovery: Object = ["ok": true, "host_api": 1, "provider_configured": true, "display": display]
                let stored = try XCTUnwrap(Discovered.decode(try JSONSerialization.data(withJSONObject: discovery)))
                m.snapshot = Screenshots.snap(view: "off") { $0.stored = stored }
                XCTAssertEqual(m.face.provider, "OpenCode · " + running)
                let owner = try XCTUnwrap(OwnerStatus.decode([
                    "instance_id": "test", "pid": 42, "start_time": 100, "owner": ["kind": "host"], "display": display
                ]))
                m.snapshot = Screenshots.snap(view: "running", owner: owner, own: true) {
                    $0.stored = stored
                    $0.stored?.display.model = remembered
                }
                XCTAssertEqual(m.face.provider, "OpenCode · " + running, "the owner supersedes an older discovery")
            }
            try checkFreshHost(before)
            sendRoute(.select(.effort, after), m)
            cli.status = status(after)
            cli.answers["apply"] = { body in
                ["ok": true, "request_id": body["request_id"]!, "applied": ["route_picker"]]
            }
            sendRoute(.apply, m)
            guard case .applied(let draft)? = m.routePanel else { return XCTFail("Missing effort readback") }
            XCTAssertEqual(draft.choice, .init(provider: "opencode", model: running, effort: after))
            let id = try XCTUnwrap(cli.ops("apply").first?["request_id"] as? String)
            assertCLIRequests(cli.ops("apply"), [["request_id": id, "accept_pending": true,
                "route_picker": ["basis": basis, "provider": "opencode", "model": running, "effort": after]]])
            sendRoute(.dismiss, m)
            try checkFreshHost(after)
        }
    }
}

extension ProvidersTests {
    func testRoutePinWarningsSurviveDeferredSettlementWithoutNamingAHost() throws {
        for deferred in [false, true] {
            let cli = CLI()
            cli.answers["apply"] = { body in
                if deferred {
                    cli.status["settings_pending"] = [["request_id": body["request_id"]!, "ticket": "later", "state": "waiting"]]
                    return ["ok": true, "state": "pending", "ticket": "later", "host_pin_released": true]
                }
                cli.status = self.routes(effort: "low")
                return ["ok": true, "state": "applied", "preset_host_unavailable": true]
            }
            cli.answers["result"] = { _ in ["ok": true, "state": "pending", "ticket": "later"] }
            var m = submitLow(cli)
            XCTAssertTrue(m.routeSession?.routingWarning == true)
            if deferred {
                XCTAssertEqual(openRows().first?.route?.routingWarning, true)
                sendRoute(.dismiss, m)
                cli.answers["result"] = { _ in ["ok": true, "state": "applied"] }
                m = openRoutes(cli, status: routes(effort: "low"))
            }
            guard case .applied = m.routePanel else { return XCTFail("missing readback") }
            XCTAssertTrue(m.routeSession?.routingWarning == true)
            XCTAssertEqual(m.settings.providers.notice, "route_warning")
            XCTAssertEqual(cli.ops("apply").count, 1)
        }
        XCTAssertFalse(RouteReceipt.warnsAboutRouting(["host_pin_released": false, "host_name": "Example"]))
        XCTAssertTrue(RouteReceipt.warnsAboutRouting(["state": "applied", "pin_released": true]))
        XCTAssertNotEqual(L(.en).routeWarning, L(.it).routeWarning)
        XCTAssertEqual(RoutePanelView(panel: .reading, l: L(.it), send: { _ in }).effort("max"), "Massimo")
        XCTAssertEqual(RoutePanelView(panel: .reading, l: L(.en), send: { _ in }).effort("max"), "Maximum")
    }
}

extension RoutePanelLayoutTests {
    func testMountedRouteLongListScrollFocusReturnAndBack() throws {
        _ = NSApplication.shared
        // Put both nearly identical IDs far beyond the initial viewport.
        let prefix = String(repeating: "long-model-revision-", count: 6)
        var models: [RoutePicker.Model] = []
        if let directory = ProcessInfo.processInfo.environment["SELECTOR_FIXTURE_DIR"] {
            let file = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("luna.json")
            let json = try XCTUnwrap(RoutePicker.decodeReply(Data(contentsOf: file)))
            let picker = try XCTUnwrap(ProviderStatus.parse(json)?.routePicker)
            models = try XCTUnwrap(picker.providers.first { $0.id == "opencode" }?.models)
        }
        models += (0..<48).map { index in
            RoutePicker.Model(id: prefix + String(index), label: "OpenCode · Extended context",
                              efforts: ["low", "max"], defaultEffort: "low")
        }
        let current = RoutePicker.Choice(provider: "opencode", model: models[models.count - 2].id, effort: "max")
        let provider = RoutePicker.Provider(id: current.provider, name: "OpenCode", saved: current, models: models)
        let draft = RouteDraft(.init(basis: String(repeating: "c", count: 64), providers: [provider], current: current))
        var selected: [String] = []
        var escapedPanel = false
        let view = RoutePanelView(panel: .ready(draft), l: L(.it), expanded: .model) { event in
            if case .select(.model, let id) = event { selected.append(id) }
            if case .dismiss = event { escapedPanel = true }
        }
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: RoutePanelView.size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        // As in the app, the window is in front before the list opens. Coming to the front
        // later, macOS would give the keyboard to the first row instead of the chosen one.
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        until(5) { window.isKeyWindow }
        window.contentView = host
        func layout() {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(ChatTestListener.pause(0.1)))
        }
        /// A slow Mac needs longer for the same step. The caller checks the result.
        func until(_ seconds: TimeInterval = 20, _ done: () -> Bool) {
            let end = ProcessInfo.processInfo.systemUptime + seconds
            while !done(), ProcessInfo.processInfo.systemUptime < end {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
        }
        func scroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let found = scroll(in: child) { return found }
            }
            return nil
        }
        func waitForDocument(stableFor duration: TimeInterval = 0,
                             matching: (CGFloat, CGFloat) -> Bool) -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + 20
            var readySince: TimeInterval?
            while true {
                let now = ProcessInfo.processInfo.systemUptime
                let remaining = deadline - now
                guard remaining > 0 else { return false }
                // SwiftUI can replace the scroll view during either transition.
                if let list = scroll(in: host), !list.isHiddenOrHasHiddenAncestor,
                   let document = list.documentView, !document.isHiddenOrHasHiddenAncestor,
                   !list.documentVisibleRect.isEmpty, list.contentView.bounds.height > 0,
                   document.bounds.height > 0,
                   matching(document.bounds.height, list.contentView.bounds.height) {
                    let start = readySince ?? now
                    if now - start >= duration { return true }
                    readySince = start
                } else {
                    readySince = nil
                }
                RunLoop.current.run(until: Date().addingTimeInterval(min(0.01, remaining)))
            }
        }
        func timeoutDetails() -> String {
            let currentList = scroll(in: host)
            let height = currentList?.documentView?.bounds.height
            let rect = currentList.map { NSStringFromRect($0.documentVisibleRect) } ?? "nil"
            let responderClass = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            return "documentHeight=\(height.map { String(describing: $0) } ?? "nil") visibleRect=\(rect) "
                + "firstResponder=\(responderClass) selectedCount=\(selected.count) escapedPanel=\(escapedPanel)"
        }
        // Direct, in-process AppKit dispatch exclusively to this private host.
        func key(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                          context: nil, characters: text, charactersIgnoringModifiers: text,
                                          isARepeat: false, keyCode: code))
        }
        layout()
        XCTAssertEqual(host.bounds.size, RoutePanelView.size)
        let list = try XCTUnwrap(scroll(in: host))
        let document = try XCTUnwrap(list.documentView)
        XCTAssertGreaterThan(document.bounds.height, list.bounds.height * 10)
        XCTAssertLessThanOrEqual(document.bounds.width, list.bounds.width + 1)
        until { list.documentVisibleRect.midY > document.bounds.midY }
        XCTAssertGreaterThan(list.documentVisibleRect.midY, document.bounds.midY)
        let responder = try XCTUnwrap(window.firstResponder)
        responder.keyDown(with: try key("\u{f701}", 125, [.function, .numericPad]))
        layout()
        until { list.documentVisibleRect.maxY >= document.bounds.maxY - 5 }
        XCTAssertGreaterThanOrEqual(list.documentVisibleRect.maxY, document.bounds.maxY - 5)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\r", 36)))
        layout()
        XCTAssertEqual(selected, [try XCTUnwrap(models.last).id])
        // Wait for the short panel and focus to settle after Return before sending Command-2.
        guard waitForDocument(stableFor: 0.35, matching: { height, viewport in
            guard height <= viewport, let focused = window.firstResponder as? NSView else { return false }
            return focused === host || focused.isDescendant(of: host)
        }) else {
            return XCTFail("Short route panel and host focus did not stabilize within 20 seconds after Return (\(timeoutDetails()))")
        }
        XCTAssertTrue(window.performKeyEquivalent(with: try key("2", 19, .command)))
        layout()
        // SwiftUI can mount the full list before it scrolls to the focused option, so Escape must wait for both.
        // Require focus to stay inside the host while the scrolled list settles.
        guard waitForDocument(stableFor: 0.35, matching: { height, viewport in
            guard height > viewport * 10, let currentList = scroll(in: host),
                  let content = currentList.documentView else { return false }
            guard let focused = window.firstResponder as? NSView,
                  focused === host || focused.isDescendant(of: host) else { return false }
            return currentList.documentVisibleRect.midY > content.bounds.midY
        }) else {
            return XCTFail("Command-2 did not mount the long model list within 20 seconds (\(timeoutDetails()))")
        }
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\u{1b}", 53)))
        layout()
        XCTAssertFalse(escapedPanel)
        XCTAssertEqual(selected.count, 1)
        // The host can be first responder before SwiftUI restores field focus.
        guard waitForDocument(stableFor: 0.35, matching: { height, viewport in
            guard height <= viewport, let focused = window.firstResponder as? NSView else { return false }
            return focused === host || focused.isDescendant(of: host)
        }) else {
            return XCTFail("Short route panel and host focus did not stabilize within 20 seconds after Escape (\(timeoutDetails()))")
        }
        // Back must have returned focus to Model. Down reopens the focused
        // field without a field shortcut, and Return selects its current ID.
        let field = try XCTUnwrap(window.firstResponder)
        field.keyDown(with: try key("\u{f701}", 125, [.function, .numericPad]))
        layout()
        // SwiftUI can replace the scroll view as the model list reopens.
        func modelListReady() -> Bool {
            guard let scrollView = scroll(in: host), !scrollView.isHiddenOrHasHiddenAncestor,
                  let content = scrollView.documentView, !content.isHiddenOrHasHiddenAncestor,
                  scrollView.bounds.height > 0 else { return false }
            return content.bounds.height > scrollView.bounds.height * 10
                && scrollView.documentVisibleRect.midY > content.bounds.midY
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        while !modelListReady() {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else {
                return XCTFail("Model list did not reopen and scroll into its lower half within 20 seconds (\(timeoutDetails()))")
            }
            RunLoop.current.run(until: Date().addingTimeInterval(min(0.01, remaining)))
        }
        XCTAssertEqual(selected.count, 1, "Reopening the model list must not select another model")
        XCTAssertFalse(escapedPanel, "Reopening the model list must not dismiss the panel")
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\r", 36)))
        layout()
        XCTAssertEqual(selected.last, current.model)
        XCTAssertEqual(selected.count, 2)
    }
}

extension ProvidersTests {
    func testRouteImmediatePinWarningsWithMatchingReadback() {
        for result in ["default_skipped", "preset_skipped", "released", "kept_unverified", "hosts_unreadable"] {
            let cli = CLI()
            let m = openRoutes(cli)
            sendRoute(.select(.effort, "low"), m)
            cli.status = routes(effort: "low")
            cli.answers["apply"] = { body in
                ["ok": true, "applied": ["route_picker"], "request_id": body["request_id"]!,
                 "openrouter_host_pin": ["result": result, "host_name": "Example", "reason": "Example"]]
            }
            sendRoute(.apply, m)
            guard case .applied(let draft)? = m.routePanel else { return XCTFail(result) }
            XCTAssertEqual(draft.choice, .init(provider: "openrouter", model: "vendor/current", effort: "low"))
            XCTAssertEqual(m.routeSession?.routingWarning, true, result)
            XCTAssertEqual(m.settings.providers.notice, "route_warning")
            XCTAssertTrue(cli.ops("result").isEmpty)
            XCTAssertTrue(openRows().isEmpty)
        }
    }

    func testRoutePinRequiresExactNestedResultOrExplicitBoolean() {
        for result in ["unchanged", "kept", "pinned_default", "pinned_preset", "unknown", "not_released",
                       "host_pin_released", "preset_skipped_again", "RELEASED", "released ", ""] {
            let pin = ["result": result, "reason": "released", "host_name": "preset_skipped"]
            XCTAssertFalse(RouteReceipt.warnsAboutRouting(["openrouter_host_pin": pin]), result)
            XCTAssertFalse(RouteReceipt.warnsAboutRouting(["openrouter_host_pin": pin, "pin_released": true]), result)
        }
        let malformed: [Any] = [NSNull(), "released", [["result": "released"]], ["reason": "released"],
                                ["result": NSNull()], ["result": true], ["result": 1], ["result": ["released"]]]
        for pin in malformed {
            XCTAssertFalse(RouteReceipt.warnsAboutRouting(["openrouter_host_pin": pin]))
        }
        XCTAssertFalse(RouteReceipt.warnsAboutRouting([
            "code": "host_pin_released", "warning": "host_unavailable", "warnings": ["host_pin_skipped"],
            "message": "The host pin was released", "host_pin": "released", "host_pin_not_released": true,
            "pin_released": 1, "preset_host_unavailable": "true", "host_pin_released": false
        ]))
    }

    private func pendingPinChange(_ cli: CLI, pin: Object?) -> AppModel {
        cli.answers["apply"] = { [weak cli] body in
            let id = body["request_id"]!
            cli?.status["settings_pending"] = [["request_id": id, "ticket": "later", "state": "waiting"]]
            var reply: Object = ["ok": true, "applied": ["route_picker"], "request_id": id,
                                 "state": "pending", "ticket": "later"]
            reply["openrouter_host_pin"] = pin
            return reply
        }
        cli.answers["result"] = { body in
            ["ok": true, "request_id": body["request_id"]!, "state": "pending", "ticket": "later"]
        }
        return submitLow(cli)
    }

    func testRoutePendingPinWarningSurvivesReopenWithoutInferringMissingPin() throws {
        for warned in [true, false] {
            let cli = CLI()
            let m = pendingPinChange(cli, pin: warned ? ["result": "kept_unverified", "pins": ["Example"],
                                                       "reason": "Example", "host_name": "Example"] : nil)
            let record = try XCTUnwrap(openRows().first)
            XCTAssertEqual(m.routePanel, .waiting(cancelTicket: "later"))
            XCTAssertEqual(m.routeSession?.routingWarning, warned)
            XCTAssertEqual(record.route?.routingWarning, warned)
            let journal = String(decoding: try Data(contentsOf: m.providerRequestsFile), as: UTF8.self)
            XCTAssertFalse(journal.contains("Example"))
            sendRoute(.dismiss, m)
            cli.answers["result"] = { body in
                ["ok": true, "request_id": body["request_id"]!, "state": "applied"]
            }
            let reopened = openRoutes(cli, status: routes(effort: "low"))
            guard case .applied(let draft)? = reopened.routePanel else { return XCTFail("Missing readback") }
            XCTAssertEqual(draft.choice, .init(provider: "openrouter", model: "vendor/current", effort: "low"))
            XCTAssertEqual(reopened.routeSession?.routingWarning, warned)
            XCTAssertEqual(reopened.settings.providers.notice, warned ? "route_warning" : nil)
            XCTAssertEqual(cli.ops("apply").count, 1)
            XCTAssertEqual(cli.ops("result").last?["request_id"] as? String, record.id)
            XCTAssertTrue(openRows().isEmpty)
        }
    }

    func testRoutePendingPinWarningClearsOnRefusalOrCancellation() {
        for cancel in [false, true] {
            let cli = CLI()
            let m = pendingPinChange(cli, pin: ["result": "released"])
            XCTAssertEqual(m.routeSession?.routingWarning, true)
            XCTAssertEqual(openRows().first?.route?.routingWarning, true)
            cli.status = routes()
            if cancel {
                cli.answers["cancel"] = { _ in ["ok": true, "state": "cancelled", "ticket": "later"] }
                sendRoute(.cancelChange("later"), m)
                XCTAssertEqual(m.routePanel, .cancelled)
            } else {
                cli.answers["result"] = { body in
                    ["ok": true, "request_id": body["request_id"]!, "state": "refused", "code": "stale"]
                }
                sendRoute(.refresh, m)
                XCTAssertEqual(m.routePanel, .refused)
            }
            XCTAssertEqual(m.routeSession?.routingWarning, false)
            XCTAssertNotEqual(m.settings.providers.notice, "route_warning")
            XCTAssertTrue(openRows().isEmpty)
        }
    }

    func testRouteIgnoresPinWarningsForOtherProviders() {
        for id in ["opencode", "openai", "chatgpt"] {
            let cli = CLI()
            let m = openRoutes(cli, status: profileRoutes(id, active: false, model: "runtime", effort: "low",
                                                         remembered: [:], echoes: [:]))
            sendRoute(.select(.provider, id), m)
            cli.status = profileRoutes(id, active: true, model: "runtime", effort: "low", remembered: [:], echoes: [:])
            cli.answers["apply"] = { body in
                ["ok": true, "applied": ["route_picker"], "request_id": body["request_id"]!,
                 "openrouter_host_pin": ["result": "released"]]
            }
            sendRoute(.apply, m)
            guard case .applied(let draft)? = m.routePanel else { return XCTFail(id) }
            XCTAssertEqual(draft.choice?.provider, id)
            XCTAssertEqual(m.routeSession?.routingWarning, false)
            XCTAssertNotEqual(m.settings.providers.notice, "route_warning")
        }
    }
}
