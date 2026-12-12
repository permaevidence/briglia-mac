import XCTest
import HostKit
@testable import BrigliaUI

/// Beta B design §5 and plan §21.5: providers in the app, against a stand-in for `setup-api` (no Briglia runs). Keys
/// here are made-up values; the open-requests file lives in the test's own folder.
@MainActor
final class ProvidersTests: XCTestCase {
    /// The stand-in CLI: answers each operation as the test says, and records every call.
    final class CLI {
        var calls: [(operation: String, body: [String: Any])] = []
        /// nil answer: the reply is lost.
        var answers: [String: ([String: Any]) -> [String: Any]?] = [:]
        var status: [String: Any] = ProvidersTests.status()
        /// Operations whose replies are held until the test lets them go.
        var hold: Set<String> = []
        var held: [(body: [String: Any], reply: ([String: Any]?) -> Void)] = []
        func ops(_ name: String) -> [[String: Any]] { calls.filter { $0.operation == name }.map(\.body) }
    }

    var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-providers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let f = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: f) }
    }

    func model(_ cli: CLI, code: (() -> String?)? = nil) -> AppModel {
        let m = AppModel(outside: AppOutside(cli: { body, operation, then in
            cli.calls.append((operation, body))
            if cli.hold.contains(operation) { return cli.held.append((body, then)) }
            if operation == "status", cli.answers["status"] == nil { return then(cli.status) }
            // B1's rule: a `custom` probe needs a key (a keyless server is `local`).
            if operation == "probe", body["kind"] as? String == "custom", body["api_key"] == nil {
                return then(["ok": false, "schema": 2, "error": ["code": "missing_field", "message": "api_key"]])
            }
            then(cli.answers[operation]?(body) ?? nil)
        }, cliCode: code, onboardingFile: folder.appendingPathComponent("onboarding.json")))
        return m
    }

    nonisolated static func status(rows openRouter: Bool = false, servers: [[String: Any]] = [], active: String? = nil,
                       pending: [[String: Any]] = [], capabilities: [String]? = nil) -> [String: Any] {
        var profiles: [String: Any] = ["opencode": ["configured": false], "custom": ["configured": false], "local": ["configured": false],
                                       "openrouter": ["configured": false]]
        if openRouter {
            profiles["openrouter"] = ["configured": true, "model": "deepseek/deepseek-v4.1-flash-1017", "masked_key": "sk-or…wxyz", "effort": "high",
                                      "host": ["choice": "pinned", "pins": ["together"], "names": ["Together"]]]
        }
        var providers: [String: Any] = ["profiles": profiles, "servers": servers]
        if let active { providers["active"] = active }
        return ["ok": true, "schema": 2, "providers": providers, "settings_pending": pending,
                "capabilities": capabilities ?? ["request_id", "settings_result", "settings_cancel", "settings_pending", "key_address_rule",
                                                 "server_models", "openrouter_setup_default"],
                "openrouter_setup_default": ["model": "deepseek/deepseek-v4.1-flash-1017", "host": "together", "host_name": "Together",
                                             "apply_fields": ["preset_host_pin": true]]]
    }

    func openRows() -> [ProviderRequest] { ProviderRequestsFile.read(folder.appendingPathComponent("provider-requests.json")) ?? [] }

    // MARK: what the CLI reports

    func testTheStatusIsReadAsTheCLIReportsIt() throws {
        var s = Self.status(rows: true, servers: [["id": "srv-1", "name": "LM Studio", "endpoint": "http://localhost:1234/v1", "model": "qwen",
                                                   "text_only": false, "keyed": false, "active": true]], active: "local",
                            pending: [["ticket": "t1", "request_id": "mac-1", "what": "AI model", "category": "ai", "since": "x", "state": "waiting"]])
        var providers = s["providers"] as! [String: Any]
        var profiles = providers["profiles"] as! [String: Any]
        profiles["chatgpt"] = ["configured": true, "endpoint": "https://chatgpt.com/backend-api/codex/responses", "model": "gpt-6.2-sol"]
        providers["profiles"] = profiles
        providers["active_server"] = "srv-1"
        s["providers"] = providers
        let status = try XCTUnwrap(ProviderStatus.parse(s))
        XCTAssertEqual(status.rows.map(\.id), ["openrouter", "chatgpt", "server:srv-1"])
        XCTAssertEqual(status.rows[0].hostNames, ["Together"])
        XCTAssertEqual(status.rows[1].kind, .chatgpt(official: false), "the older sign-in is named apart")
        XCTAssertTrue(status.rows[2].inUse)
        XCTAssertEqual(status.pending, .list([.init(ticket: "t1", requestID: "mac-1", what: "AI model", applying: false)]))
        XCTAssertTrue(status.canAddOpenRouter && status.canAddServer)
        let old = try XCTUnwrap(ProviderStatus.parse(Self.status(capabilities: ["settings_result"])))
        XCTAssertFalse(old.canSave, "an older CLI: no saving here")
        XCTAssertNil(ProviderStatus.parse(["ok": false]))
    }

    // MARK: OpenRouter (plan §21.5.1)

    func testTheFirstOpenRouterKeyIsCheckedThenSavedWithTheCLIsModelAndHost() {
        let cli = CLI()
        cli.answers["probe"] = { _ in ["ok": true, "schema": 2] }
        cli.answers["apply"] = { _ in cli.status = Self.status(rows: true, active: "openrouter"); return ["ok": true, "applied": ["provider"]] }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.openrouter))
        m.provider(.key("sk-or-v1-made-up-for-tests"))
        m.provider(.saveOpenRouter)
        let apply = cli.ops("apply")
        XCTAssertEqual(apply.count, 1)
        let section = apply[0]["provider"] as? [String: Any]
        XCTAssertEqual(section?["model"] as? String, "deepseek/deepseek-v4.1-flash-1017")
        XCTAssertEqual(section?["preset_host_pin"] as? Bool, true)
        XCTAssertEqual(section?["activate"] as? Bool, true, "the first provider is the one in use")
        XCTAssertNotNil(apply[0]["request_id"] as? String)
        XCTAssertEqual(cli.ops("probe").first?["kind"] as? String, "openrouter", "checked before it is saved")
        let sheet = m.settings.providers.sheet
        XCTAssertEqual(sheet?.saved, true)
        XCTAssertEqual(sheet?.savedModel, "deepseek/deepseek-v4.1-flash-1017")
        XCTAssertEqual(sheet?.savedHost, .pinned(["together"]))
        XCTAssertEqual(sheet?.savedHostNames, ["Together"])
        XCTAssertEqual(sheet?.key, "", "the key does not stay in the model")
        XCTAssertEqual(openRows(), [], "nothing left open")
    }

    func testARefusedKeyIsNeverSaved() {
        let cli = CLI()
        cli.answers["probe"] = { _ in ["ok": false, "schema": 2, "reason": "endpoint returned HTTP 401 — [key] invalid"] }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.openrouter))
        m.provider(.key("sk-or-v1-made-up-for-tests"))
        m.provider(.saveOpenRouter)
        XCTAssertEqual(m.settings.providers.sheet?.status, "refused")
        XCTAssertEqual(cli.ops("apply").count, 0)
        XCTAssertEqual(AppModel.openRouterProblem(["ok": false, "reason": "endpoint returned HTTP 402 — no credit"]), "no_credit")
        XCTAssertEqual(AppModel.openRouterProblem(["ok": false, "reason": "endpoint unreachable: offline"]), "offline")
    }

    /// H11: a lost reply is asked about by its id, never sent again; a waiting change shows, and can be cancelled.
    func testALostReplyIsAskedAboutByItsIdAndNeverSentAgain() {
        let cli = CLI()
        cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "endpoint": "http://localhost:11434/v1", "model": "llama",
                                                        "keyed": false, "active": false]], active: "openrouter")
        cli.answers["apply"] = { _ in nil }
        var asked: [String] = []
        cli.answers["result"] = { body in
            asked.append(body["request_id"] as? String ?? "")
            cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": false]], active: "openrouter",
                                     pending: [["ticket": "t9", "request_id": body["request_id"] ?? "", "what": "AI model", "state": "waiting"]])
            return ["ok": true, "schema": 2, "state": "pending", "ticket": "t9", "request_id": body["request_id"] ?? ""]
        }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.use("server:srv-1"))
        XCTAssertEqual(cli.ops("apply").count, 1, "sent once")
        let id = cli.ops("apply")[0]["request_id"] as? String
        XCTAssertEqual(asked.first, id)
        XCTAssertEqual(openRows().first?.ticket, "t9", "kept until it ends, with its ticket")
        guard case .list(let waiting)? = m.settings.providers.status?.pending else { return XCTFail("no waiting change shown") }
        XCTAssertEqual(waiting.first?.ticket, "t9")
        cli.answers["cancel"] = { _ in cli.status = Self.status(rows: true, active: "openrouter"); return ["ok": true, "state": "cancelled", "ticket": "t9"] }
        m.provider(.cancelChange("t9"))
        XCTAssertEqual(cli.ops("cancel").first?["ticket"] as? String, "t9")
        XCTAssertEqual(openRows(), [])
        XCTAssertEqual(cli.ops("apply").count, 1, "never sent again")
    }

    func testAnUnansweredChangeStaysCheckingAcrossAReopen() {
        let cli = CLI()
        cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": false]], active: "openrouter")
        cli.answers["apply"] = { _ in nil }
        cli.answers["result"] = { _ in nil }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.use("server:srv-1"))
        XCTAssertEqual(m.settings.providers.checking, ["server:srv-1"])
        XCTAssertEqual(openRows().count, 1)
        // Opened again: the row still says "Checking…", and the outcome is asked for; Briglia cannot tell.
        cli.answers["result"] = { _ in ["ok": true, "schema": 2, "state": "uncertain"] }
        let again = model(cli)
        again.settings(.pane(.providers))
        XCTAssertEqual(again.settings.providers.notice, "not_confirmed")
        XCTAssertEqual(again.settings.providers.checking, [])
        XCTAssertEqual(openRows(), [])
        XCTAssertEqual(cli.ops("apply").count, 1, "never sent again")
    }

    func testAnOlderRunningBrigliaAsksForARestart() {
        let cli = CLI()
        cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": false]], active: "openrouter")
        cli.answers["apply"] = { _ in ["ok": false, "error": ["code": "owner_protocol_unsupported", "message": "older"]] }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.use("server:srv-1"))
        XCTAssertEqual(m.settings.providers.notice, "restart_needed")
        XCTAssertEqual(openRows(), [])
        m.provider(.use("server:srv-1"))
        let ids = cli.ops("apply").compactMap { $0["request_id"] as? String }
        XCTAssertEqual(ids.count, 2)
        XCTAssertNotEqual(ids[0], ids[1], "the next press is a new request")
    }

    /// The app's own rule: never the provider in use, never the only one (plan §21.5).
    func testTheProviderInUseAndTheOnlyOneAreNeverRemoved() {
        let cli = CLI()
        cli.status = Self.status(rows: true, active: "openrouter")
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.remove("openrouter"))
        XCTAssertEqual(cli.ops("apply").count, 0)
        // The only one, even when not in use.
        cli.status = Self.status(rows: true)
        m.settings(.pane(.providers))
        m.provider(.remove("openrouter"))
        XCTAssertEqual(cli.ops("apply").count, 0, "the only provider")
        cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": false]], active: "openrouter")
        cli.answers["apply"] = { _ in ["ok": true] }
        m.settings(.pane(.providers))
        m.provider(.remove("openrouter"))
        XCTAssertEqual(cli.ops("apply").count, 0, "in use")
        cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": false],
                                                       ["id": "srv-2", "name": "Work", "model": "qwen", "active": false]], active: "openrouter")
        m.settings(.pane(.providers))
        cli.hold = ["status"]
        m.provider(.remove("server:srv-1"))
        XCTAssertEqual((cli.ops("apply").first?["server"] as? [String: Any])?["action"] as? String, "remove")
        // Round 1, finding 3: no second removal before a fresh list (the status read after the first is held).
        m.provider(.remove("server:srv-2"))
        XCTAssertEqual(cli.ops("apply").count, 1, "one change at a time, counted on a fresh list")
    }

    /// Round 1, finding 1: an address that is only spaces sends nothing (the CLI would take it as absent).
    func testABlankAddressSendsNothing() {
        let cli = CLI()
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.server))
        m.provider(.serverName("Blank"))
        m.provider(.serverAddress("   "))
        m.provider(.key("made-up-key"))
        m.provider(.responses(true))
        m.provider(.otherModel("m"))
        m.provider(.model(ProviderSheet.otherModelTag))
        m.provider(.lookForModels)
        m.provider(.saveServer)
        XCTAssertEqual(cli.ops("probe").count, 0)
        XCTAssertEqual(cli.ops("apply").count, 0)
    }

    /// Round 1, finding 2: Use saves the provider exactly as the CLI reports it; without its text-only setting known,
    /// Use is not sent.
    func testUseKeepsEverySettingTheCLIReports() {
        let cli = CLI()
        var s = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": true]], active: "local")
        var providers = s["providers"] as! [String: Any]
        var profiles = providers["profiles"] as! [String: Any]
        var openrouter = profiles["openrouter"] as! [String: Any]
        openrouter["effort"] = "low"; openrouter["text_only"] = true
        profiles["openrouter"] = openrouter; providers["profiles"] = profiles; providers["active_server"] = "srv-1"; s["providers"] = providers
        cli.status = s
        cli.answers["apply"] = { _ in ["ok": true] }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.use("openrouter"))
        let section = cli.ops("apply").first?["provider"] as? [String: Any]
        XCTAssertEqual(section?["effort"] as? String, "low")
        XCTAssertEqual(section?["text_only"] as? Bool, true)
        XCTAssertEqual(section?["activate"] as? Bool, true)
        openrouter["text_only"] = nil
        profiles["openrouter"] = openrouter; providers["profiles"] = profiles; s["providers"] = providers
        cli.status = s
        let other = model(cli)
        other.settings(.pane(.providers))
        other.provider(.use("openrouter"))
        XCTAssertEqual(cli.ops("apply").count, 1, "not sent without the text-only setting")
    }

    /// Round 1, finding 4: a change whose own reply is still to come is not asked about, and nothing else is offered.
    func testAChangeStillBeingSentIsNotAskedAbout() {
        let cli = CLI()
        cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": false]], active: "openrouter")
        let m = model(cli)
        m.settings(.pane(.providers))
        cli.hold = ["apply"]
        m.provider(.use("server:srv-1"))
        m.provider(.refresh)
        XCTAssertEqual(cli.ops("result").count, 0, "its reply is still to come")
        m.provider(.use("server:srv-1"))
        XCTAssertEqual(cli.ops("apply").count, 1)
        cli.hold = []
        cli.held.first?.reply(["ok": true])
        XCTAssertEqual(openRows(), [])
    }

    /// Round 1, finding 5: an add whose reply never came is checked by its own id, never saved again.
    func testAnUnansweredAddIsCheckedByItsOwnId() {
        let cli = CLI()
        cli.answers["probe"] = { _ in ["ok": true] }
        cli.answers["apply"] = { _ in nil }
        cli.answers["result"] = { _ in nil }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.openrouter))
        m.provider(.key("sk-or-v1-made-up-for-tests"))
        m.provider(.saveOpenRouter)
        XCTAssertEqual(m.settings.providers.sheet?.status, "unanswered")
        let id = cli.ops("apply").first?["request_id"] as? String
        XCTAssertEqual(m.settings.providers.sheet?.pendingRequest, id)
        m.provider(.key("sk-or-v1-made-up-for-tests"))
        m.provider(.saveOpenRouter)
        XCTAssertEqual(cli.ops("apply").count, 1, "never saved again")
        cli.answers["result"] = { _ in cli.status = ProvidersTests.status(rows: true, active: "openrouter"); return ["ok": true, "state": "applied"] }
        m.provider(.checkSaved)
        XCTAssertEqual(cli.ops("result").last?["request_id"] as? String, id)
        XCTAssertEqual(m.settings.providers.sheet?.saved, true)
    }

    /// Round 1, finding 6: `not_found` only says the ticket no longer waits; the change's own id tells what happened.
    func testACancelThatFindsNoTicketAsksByTheChangesId() {
        let cli = CLI()
        cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": false]], active: "openrouter")
        cli.answers["apply"] = { body in ["ok": true, "state": "pending", "ticket": "t5", "request_id": body["request_id"] ?? ""] }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.use("server:srv-1"))
        cli.answers["cancel"] = { _ in ["ok": false, "error": ["code": "not_found"]] }
        cli.answers["result"] = { _ in ["ok": true, "state": "applied"] }
        m.provider(.cancelChange("t5"))
        XCTAssertEqual(cli.ops("result").last?["request_id"] as? String, cli.ops("apply").first?["request_id"] as? String)
        XCTAssertNotEqual(m.settings.providers.notice, "already_applied")
        XCTAssertNil(m.settings.providers.notice, "said by the change's own outcome, never as 'no longer waiting'")
        XCTAssertEqual(openRows(), [])
    }

    /// Round 1, finding 7: routing the CLI cannot report is never said as OpenRouter's choice.
    func testAHostTheCLICannotReadIsNotSaidAsAutomatic() {
        let cli = CLI()
        cli.answers["probe"] = { _ in ["ok": true] }
        cli.answers["apply"] = { _ in
            var s = ProvidersTests.status(rows: true, active: "openrouter")
            var providers = s["providers"] as! [String: Any]
            var profiles = providers["profiles"] as! [String: Any]
            var openrouter = profiles["openrouter"] as! [String: Any]
            openrouter["host"] = ["choice": "not_known"]
            profiles["openrouter"] = openrouter; providers["profiles"] = profiles; s["providers"] = providers
            cli.status = s
            return ["ok": true]
        }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.openrouter))
        m.provider(.key("sk-or-v1-made-up-for-tests"))
        m.provider(.saveOpenRouter)
        XCTAssertEqual(m.settings.providers.sheet?.savedHost, .notKnown)
    }

    /// Round 1, finding 8: an unreadable list of open requests is never replaced.
    func testAnUnreadableRequestListIsLeftAsItIs() throws {
        let cli = CLI()
        cli.status = Self.status(rows: true, servers: [["id": "srv-1", "name": "Home", "model": "llama", "active": false]], active: "openrouter")
        let m = model(cli)
        m.settings(.pane(.providers))
        cli.hold = ["apply"]
        m.provider(.use("server:srv-1"))
        let file = folder.appendingPathComponent("provider-requests.json")
        try Data("not json".utf8).write(to: file)
        cli.hold = []
        cli.held.first?.reply(["ok": true])
        XCTAssertEqual(try Data(contentsOf: file), Data("not json".utf8), "left as it is")
    }

    /// Round 1, finding 9: a key goes to a server only after the CLI that will receive it is asked again.
    func testAKeyGoesToAServerOnlyAfterAFreshCheckOfTheRule() {
        let cli = CLI()
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.server))
        m.provider(.serverAddress("https://example.test/v1"))
        m.provider(.key("made-up-key"))
        cli.status = Self.status(capabilities: ["request_id", "settings_result", "settings_cancel", "settings_pending", "server_models"])
        m.provider(.lookForModels)
        XCTAssertEqual(m.settings.providers.sheet?.status, "update_needed")
        XCTAssertEqual(cli.ops("probe").count, 0)
    }

    // MARK: Your own server (plan §21.5.3)

    func testAServerIsCheckedByTheCLIBeforeItIsSaved() {
        let cli = CLI()
        cli.answers["probe"] = { body in
            body["kind"] as? String == "models" ? ["ok": true, "schema": 2, "models": ["llama3", "qwen"]] : ["ok": true, "schema": 2]
        }
        cli.answers["apply"] = { _ in ["ok": true] }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.server))
        m.provider(.quickFill("ollama"))
        m.provider(.lookForModels)
        XCTAssertEqual(m.settings.providers.sheet?.serverModels, ["llama3", "qwen"])
        m.provider(.saveServer)
        XCTAssertEqual(cli.ops("probe").map { $0["kind"] as? String }, ["models", "local"], "a keyless server is checked as local")
        let server = cli.ops("apply").first?["server"] as? [String: Any]
        XCTAssertEqual(server?["name"] as? String, "Ollama")
        XCTAssertEqual(server?["base_url"] as? String, "http://localhost:11434/v1")
        XCTAssertEqual(server?["model"] as? String, "llama3")
        XCTAssertEqual(server?["activate"] as? Bool, true, "the first provider on this Mac")
        XCTAssertEqual(m.settings.providers.sheet?.saved, true)
    }

    func testAKeyForADisallowedAddressIsRefusedByTheCLIAndNothingIsSaved() {
        let cli = CLI()
        cli.answers["probe"] = { _ in ["ok": false, "schema": 2, "error": ["code": "insecure_address", "message": "not sent"]] }
        let m = model(cli)
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.server))
        m.provider(.serverName("Far"))
        m.provider(.serverAddress("http://203.0.113.9/v1"))
        m.provider(.key("made-up-key"))
        m.provider(.otherModel("m"))
        m.provider(.model(ProviderSheet.otherModelTag))
        m.provider(.saveServer)
        XCTAssertEqual(m.settings.providers.sheet?.status, "insecure_address")
        XCTAssertEqual(cli.ops("apply").count, 0)
    }
}
