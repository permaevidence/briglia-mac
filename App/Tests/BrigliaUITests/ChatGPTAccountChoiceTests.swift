import Foundation
import XCTest
@testable import BrigliaUI

/// In-memory provider replies, sheet actions and browser requests. No application or workspace is opened.
final class ChatGPTAccountChoiceTests: XCTestCase {
    private let proof = String(repeating: "09af", count: 16)
    private let address = "person+setup@example.test"
    private let names = ["Home", "Studio", "Travel"]

    private func status() -> [String: Any] {
        ["ok": true, "providers": ["profiles": [String: Any]()],
         "capabilities": ProviderStatus.savingCapabilities.sorted(),
         "siwc_account_v1": true, "chatgpt_account": address, "chatgpt_switch_required": true,
         "chatgpt_shared_with": names, "chatgpt_switch_confirmation": proof]
    }

    private func account(_ fields: [String: Any]) throws -> ChatGPTAccount {
        try XCTUnwrap(ProviderStatus.parse(fields)?.chatgptAccount)
    }

    private func confirmed(_ shown: ChatGPTAccount) throws -> SignIn.BrowserStart {
        var s = SignIn()
        XCTAssertNil(s.select(.differentAccount(shown), current: shown))
        XCTAssertEqual(s.proposal?.names, names)
        let start = try XCTUnwrap(s.select(.confirmAccountSwitch(shown), current: shown))
        XCTAssertNil(s.proposal)
        XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: shown))
        return start
    }

    private func checkRequests(_ start: SignIn.BrowserStart, fields: [String: Any],
                               file: StaticString = #filePath, line: UInt = #line) {
        var daemon: [String: Any] = ["action": "siwc_start", "mode": "browser"]
        daemon.merge(fields) { _, value in value }
        var child = daemon
        child["wait"] = true
        guard let input = start.childInput(),
              let body = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] else {
            return XCTFail("Missing child input", file: file, line: line)
        }
        assertCLIRequests([start.request(wait: false), body], [daemon, child], file: file, line: line)
    }

    func testAccountChoiceLegacyAndStrictStandaloneFlag() throws {
        let flags: [Any?] = [nil, false, 1, 1.0, "true", NSNull()]
        for flag in flags {
            var json = status()
            json["siwc_account_v1"] = flag
            json["version"] = "99.99.99"
            let parsed = try XCTUnwrap(ProviderStatus.parse(json))
            XCTAssertNil(parsed.chatgptAccount)
            XCTAssertEqual(parsed.capabilities, ProviderStatus.savingCapabilities)
            var s = SignIn()
            let start = try XCTUnwrap(s.select(.signIn, current: parsed.chatgptAccount))
            XCTAssertNil(start.instruction(L(.en)))
            checkRequests(start, fields: [:])
            XCTAssertEqual(start.childInput(), Data(#"{"action":"siwc_start","wait":true,"mode":"browser"}"#.utf8))
        }
        let duplicate = Data(#"{"siwc_account_v1":false,"siwc_account_v1":true,"ok":true,"providers":{"profiles":{}}}"#.utf8)
        let decoded = try XCTUnwrap(RoutePicker.decodeReply(duplicate))
        XCTAssertNil(ProviderStatus.parse(decoded)?.chatgptAccount)
    }

    func testAccountChoiceNoSavedAccountStillOpensLocalLink() throws {
        var json = status()
        json["chatgpt_account"] = NSNull()
        let shown = try account(json)
        var s = SignIn()
        XCTAssertNil(shown.email)
        XCTAssertNil(s.select(.differentAccount(shown), current: shown))
        let start = try XCTUnwrap(s.select(.signIn, current: shown))
        XCTAssertNil(start.instruction(L(.it)))
        checkRequests(start, fields: ["opens_link": true])
    }

    func testAccountChoiceSignedOutDefaultAndLateAdvice() throws {
        let parsed = try XCTUnwrap(ProviderStatus.parse(status()))
        XCTAssertTrue(parsed.rows.isEmpty)
        XCTAssertEqual(parsed.capabilities, ProviderStatus.savingCapabilities)
        let shown = try XCTUnwrap(parsed.chatgptAccount)
        var s = SignIn()
        let start = try XCTUnwrap(s.select(.savedAccount(shown), current: shown))
        checkRequests(start, fields: ["opens_link": true])
        XCTAssertEqual(start.instruction(L(.en)), "Briglia will sign in as \(address).")
        s.start = start
        s.phase = "waiting"
        XCTAssertEqual(s.start.instruction(L(.it)), "Briglia accederà come \(address).")
        XCTAssertNil(s.lateAdvice(L(.en)))
        s.late = true
        XCTAssertTrue(s.lateAdvice(L(.en))?.contains("Cancel, then Use a different account") == true)
        XCTAssertTrue(s.lateAdvice(L(.it))?.contains("Annulla, poi Usa un altro account") == true)
        XCTAssertNil(s.select(.differentAccount(shown), current: shown))
    }

    func testAccountChoiceSoloNeedsNoApproval() throws {
        var json = status()
        json["chatgpt_shared_with"] = ["Home"]
        json["chatgpt_switch_required"] = false
        json["chatgpt_switch_confirmation"] = NSNull()
        let shown = try account(json)
        var s = SignIn()
        let start = try XCTUnwrap(s.select(.differentAccount(shown), current: shown))
        XCTAssertNil(s.proposal)
        XCTAssertTrue(start.matches(shown, assistant: "Home"))
        XCTAssertFalse(start.matches(shown, assistant: "Studio"))
        checkRequests(start, fields: ["opens_link": true, "new": true])
    }

    func testAccountChoiceActiveProfileAndExactDisplayedNames() throws {
        var json = status()
        json["providers"] = ["active": "chatgpt", "profiles": ["chatgpt": ["configured": true]]] as [String: Any]
        json["chatgpt_shared_with"] = ["Home", "Caf\u{e9}"]
        let parsed = try XCTUnwrap(ProviderStatus.parse(json))
        XCTAssertTrue(parsed.chatGPTInUse)
        let shown = try XCTUnwrap(parsed.chatgptAccount)
        XCTAssertEqual(shown.email, address)
        var s = SignIn()
        XCTAssertNil(s.select(.differentAccount(shown), current: shown))
        json["chatgpt_shared_with"] = ["Home", "Cafe\u{301}"]
        let changed = try account(json)
        XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: changed))
        XCTAssertNil(s.proposal)
    }

    func testAccountChoiceSharedConfirmationIsSingleUseAndCancelSendsNothing() throws {
        let shown = try account(status())
        var s = SignIn()
        XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: shown))
        XCTAssertNil(s.select(.differentAccount(shown), current: shown))
        XCTAssertEqual(s.proposal?.names, names)
        XCTAssertNil(s.select(.signIn, current: shown))
        XCTAssertNil(s.select(.cancelSignIn, current: shown))
        XCTAssertNil(s.proposal)
        XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: shown))
        let start = try confirmed(shown)
        XCTAssertTrue(start.matches(shown, assistant: "Home"))
        XCTAssertFalse(start.matches(shown, assistant: "Missing"))
        checkRequests(start, fields: ["opens_link": true, "new": true, "switch_confirmation": proof])
        s.start = start
        s.phase = "waiting"
        s.late = true
        XCTAssertEqual(s.start.instruction(L(.en)), "Sign in with the ChatGPT account you want to use.")
        XCTAssertEqual(s.start.instruction(L(.it)), "Accedi con l'account ChatGPT che vuoi usare.")
        XCTAssertNil(s.lateAdvice(L(.en)))
    }

    func testAccountChoiceRejectsIncompleteOrUnsafeEvidence() throws {
        let bad: [String: [Any?]] = [
            "chatgpt_account": [nil, 1, "", "person", "a@@b.test", "@b.test", "a@b.test\n", "a@\u{202e}b.test"],
            "chatgpt_switch_required": [nil, 1, 0, "true", false, NSNull()],
            "chatgpt_shared_with": [nil, NSNull(), [String](), ["Home"], ["Home", ""], ["Home", "home"],
                                    ["Home", " Studio"], ["Home", "A\nB"], ["Home", "A\u{202e}B"],
                                    ["Home", 7] as [Any], (1...9).map { "Name\($0)" }],
            "chatgpt_switch_confirmation": [nil, NSNull(), 1, "", proof.uppercased(), String(proof.dropLast()),
                                            proof + "0", String(repeating: "g", count: 64)]
        ]
        for (field, values) in bad {
            for value in values {
                var json = status()
                json[field] = value
                let shown = try account(json)
                var s = SignIn()
                XCTAssertFalse(shown.canSwitch, field)
                XCTAssertNil(s.select(.differentAccount(shown), current: shown))
                XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: shown))
            }
        }
        var solo = status()
        solo["chatgpt_switch_required"] = false
        solo["chatgpt_shared_with"] = ["Home"]
        XCTAssertFalse(try account(solo).canSwitch)
        solo.removeValue(forKey: "chatgpt_switch_confirmation")
        XCTAssertFalse(try account(solo).canSwitch)
    }

    func testAccountChoiceStaleDisplayOrChangedProposalCannotStart() throws {
        let shown = try account(status())
        let start = try confirmed(shown)
        let changes: [(String, Any)] = [
            ("chatgpt_shared_with", ["Studio", "Home", "Travel"]),
            ("chatgpt_shared_with", ["Home", "Studio"]),
            ("chatgpt_account", "other@example.test"),
            ("chatgpt_switch_confirmation", String(repeating: "1", count: 64)),
            ("siwc_account_v1", false)
        ]
        for (key, value) in changes {
            var json = status()
            json[key] = value
            let changed = try XCTUnwrap(ProviderStatus.parse(json)).chatgptAccount
            var s = SignIn()
            XCTAssertNil(s.select(.differentAccount(shown), current: changed))
            XCTAssertNil(s.select(.savedAccount(shown), current: changed))
            XCTAssertNil(s.select(.differentAccount(shown), current: shown))
            XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: changed))
            XCTAssertFalse(start.matches(changed, assistant: "Home"))
        }
    }

    func testAccountChoiceImmediateDelayedRestartAndFreshPage() throws {
        var pane = ProvidersPane()
        pane.status = try XCTUnwrap(ProviderStatus.parse(status()))
        let shown = try XCTUnwrap(pane.status?.chatgptAccount)
        var previous = SignIn()
        previous.attempt = 8
        previous.start = try confirmed(shown)
        previous.phase = "cancelling"
        previous.owner = .child
        previous.restarting = true
        pane.sheet = ProviderSheet(page: .chatgpt)
        pane.sheet?.signIn = previous.awaitingRestart()
        let wanted = previous.attempt
        let immediate = try XCTUnwrap(pane.restartChoice(wanted: wanted))
        XCTAssertNil(pane.restartChoice(wanted: wanted - 1))
        checkRequests(immediate, fields: ["opens_link": true, "new": true, "switch_confirmation": proof])

        pane.stale = true
        XCTAssertNil(pane.restartChoice(wanted: wanted))
        let refresh: ([String: Any]) -> SignIn.BrowserStart? = { reply in
            pane.status = ProviderStatus.parse(reply)
            pane.stale = false
            guard let start = pane.restartChoice(wanted: wanted),
                  start.matches(pane.status?.chatgptAccount, assistant: "Home") else { return nil }
            return start
        }
        XCTAssertEqual(refresh(status()), immediate)
        var changed = status()
        changed["chatgpt_shared_with"] = names + ["Garden"]
        XCTAssertNil(refresh(changed))
        pane.sheet = ProviderSheet(page: .chatgpt)
        XCTAssertNil(refresh(status()))
        XCTAssertNil(pane.sheet?.signIn.proposal)
        let fresh = try XCTUnwrap(pane.sheet?.signIn.select(.signIn, current: shown))
        checkRequests(fresh, fields: ["opens_link": true])
    }

    func testAccountChoicePasteAndDiagnosticsDoNotCarrySwitchData() throws {
        let shown = try account(status())
        var s = SignIn()
        s.start = try confirmed(shown)
        s.owner = .daemon
        s.phase = "waiting"
        s.daemonPending = "A"
        s.paste = "callback"
        assertCLIRequests([SignIn.statusRequest, try XCTUnwrap(s.pasteRequest(named: false)), try XCTUnwrap(s.pasteRequest(named: true))],
                          [["action": "siwc_status"], ["action": "siwc_paste", "text": "callback"],
                           ["action": "siwc_paste_attempt", "text": "callback", "pending": "A"]])
        s.paste = "https://auth.openai.com/api/accounts/authorize?login%5Fhint=private"
        XCTAssertNil(s.pasteRequest(named: true))
        for privateText in [address, proof, s.paste, "id-" + proof, "person%40example.test"] {
            XCTAssertFalse(s.acceptsPending(privateText))
            XCTAssertNil(s.safeMessage(privateText))
            XCTAssertNil(SignIn().safeMessage(privateText))
            XCTAssertFalse(String(reflecting: shown).contains(privateText))
        }
        XCTAssertTrue(s.acceptsPending("A"))
        XCTAssertEqual(SignIn().safeMessage("Could not start."), "Could not start.")
    }

    func testAccountChoiceHintsOnlyAtImmediateAuthorizeEndpoint() throws {
        func accepts(_ value: String, immediate: Bool = true) throws -> Bool {
            SignIn.acceptsAddress(try XCTUnwrap(URL(string: value)), immediate: immediate)
        }
        let path = "/api/accounts/authorize"
        for key in ["login_hint", "id_token_hint", "LOGIN%5fhint", "%69d_token_hint"] {
            let query = "?state=example&\(key)=private"
            let allowed = "https://auth.openai.com" + path + query
            XCTAssertTrue(try accepts(allowed))
            XCTAssertTrue(try accepts("https://auth.openai.com:443" + path + query))
            XCTAssertFalse(try accepts(allowed, immediate: false))
            XCTAssertFalse(try accepts(allowed + "#fragment"))
            for origin in ["http://auth.openai.com", "https://auth.openai.com.example.test",
                           "https://user@auth.openai.com", "https://auth.openai.com:444", "http://127.0.0.1:47393"] {
                XCTAssertFalse(try accepts(origin + path + query))
            }
            XCTAssertFalse(try accepts("https://auth.openai.com/other" + query))
            XCTAssertFalse(try accepts("https://auth.openai.com" + path + "/" + query))
        }
        XCTAssertFalse(try accepts("https://example.test/a#login_hint=private"))
        XCTAssertTrue(try accepts("https://example.test/legacy?state=example", immediate: false))
        XCTAssertFalse(try accepts("http://example.test/legacy"))
    }

    func testAccountChoiceCLISoloEmptyListAndEarlierNamedSolo() throws {
        let data = Data(#"""
        {"ok":true,"providers":{"profiles":{}},"siwc_account_v1":true,
         "chatgpt_account":"person+setup@example.test","chatgpt_switch_required":false,
         "chatgpt_shared_with":[],"chatgpt_switch_confirmation":null}
        """#.utf8)
        var json = try XCTUnwrap(RoutePicker.decodeReply(data))
        let solo = try account(json)
        XCTAssertTrue(solo.canSwitch)
        XCTAssertEqual(solo.email, address)
        XCTAssertEqual(solo.switchEvent, .differentAccount(solo))
        var s = SignIn()
        let ordinary = try XCTUnwrap(s.select(.savedAccount(solo), current: solo, assistant: "Home"))
        checkRequests(ordinary, fields: ["opens_link": true])
        let start = try XCTUnwrap(s.select(.differentAccount(solo), current: solo, assistant: "Home"))
        XCTAssertNil(s.proposal)
        XCTAssertTrue(start.matches(solo, assistant: "Home"))
        checkRequests(start, fields: ["opens_link": true, "new": true])

        json["chatgpt_shared_with"] = ["Home"]
        let named = try account(json)
        XCTAssertFalse(start.matches(named, assistant: "Home"))
        XCTAssertNil(s.select(.differentAccount(named), current: named, assistant: "Studio"))
        let earlier = try XCTUnwrap(s.select(.differentAccount(named), current: named, assistant: "Home"))
        XCTAssertFalse(earlier.matches(named, assistant: "Studio"))
        checkRequests(earlier, fields: ["opens_link": true, "new": true])
    }

    func testAccountChoiceEmptyListCannotMaskIncompleteOrRequiredEvidence() throws {
        var json = status()
        json["chatgpt_switch_required"] = false
        json["chatgpt_shared_with"] = [String]()
        json["chatgpt_switch_confirmation"] = NSNull()
        let solo = try account(json)
        let bad: [String: [Any?]] = [
            "chatgpt_switch_required": [nil, NSNull(), 0, true],
            "chatgpt_shared_with": [nil, NSNull(), ["Home", "Studio"]],
            "chatgpt_switch_confirmation": [nil, "", proof]
        ]
        for (field, values) in bad {
            for value in values {
                var broken = json
                broken[field] = value
                let changed = try account(broken)
                XCTAssertNotEqual(changed, solo, field)
                XCTAssertFalse(changed.canSwitch(for: "Home"), field)
                var s = SignIn()
                XCTAssertNil(s.select(.differentAccount(solo), current: changed, assistant: "Home"))
                XCTAssertNil(s.select(.differentAccount(changed), current: changed, assistant: "Home"))
                XCTAssertNil(s.proposal)
            }
        }
        json["chatgpt_account"] = NSNull()
        let first = try account(json)
        XCTAssertNil(first.switchEvent)
        var s = SignIn()
        XCTAssertNil(s.select(.recoverAccount(first), current: first, assistant: "Home"))
        XCTAssertNil(s.proposal)
        checkRequests(try XCTUnwrap(s.select(.signIn, current: first)), fields: ["opens_link": true])
        json.removeValue(forKey: "chatgpt_account")
        XCTAssertNotEqual(first, try account(json))
        json.removeValue(forKey: "siwc_account_v1")
        let legacy = try XCTUnwrap(ProviderStatus.parse(json))
        XCTAssertNil(legacy.chatgptAccount)
        checkRequests(try XCTUnwrap(s.select(.signIn, current: legacy.chatgptAccount)), fields: [:])
    }

    func testAccountChoiceRequiredSingletonNeedsExactInitiatorAtEachStep() throws {
        let initiator = "Caf\u{e9}"
        var json = status()
        json["chatgpt_shared_with"] = [initiator]
        let shown = try account(json)
        XCTAssertFalse(shown.canSwitch)
        XCTAssertTrue(shown.canSwitch(for: initiator))
        var s = SignIn()
        let wrong: [String?] = [nil, "", "Studio", "caf\u{e9}", "Cafe\u{301}"]
        for assistant in wrong {
            XCTAssertFalse(shown.canSwitch(for: assistant))
            XCTAssertNil(s.select(.differentAccount(shown), current: shown, assistant: assistant))
            XCTAssertNil(s.proposal)
            XCTAssertNil(s.select(.differentAccount(shown), current: shown, assistant: initiator))
            XCTAssertEqual(s.proposal?.names, [initiator])
            XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: shown, assistant: assistant))
            XCTAssertNil(s.proposal)
            XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: shown, assistant: initiator))
        }
        XCTAssertNil(s.select(.differentAccount(shown), current: shown, assistant: initiator))
        let start = try XCTUnwrap(s.select(.confirmAccountSwitch(shown), current: shown, assistant: initiator))
        XCTAssertTrue(start.matches(shown, assistant: initiator))
        for assistant in wrong { XCTAssertFalse(start.matches(shown, assistant: assistant)) }
        checkRequests(start, fields: ["opens_link": true, "new": true, "switch_confirmation": proof])
        json["chatgpt_switch_required"] = false
        json["chatgpt_switch_confirmation"] = NSNull()
        XCTAssertFalse(start.matches(try account(json), assistant: initiator))
    }

    func testAccountChoiceCLINullRecoveryRequiresOneExplicitConfirmation() throws {
        let data = Data("""
        {"ok":true,"providers":{"profiles":{"chatgpt":{"configured":false}}},
         "siwc_account_v1":true,"chatgpt_account":null,"chatgpt_switch_required":true,
         "chatgpt_shared_with":["Home","Studio","Travel","Garden","Work","Books","Music","Art"],
         "chatgpt_switch_confirmation":"\(proof)"}
        """.utf8)
        let shown = try account(XCTUnwrap(RoutePicker.decodeReply(data)))
        XCTAssertNil(shown.email)
        let action = try XCTUnwrap(shown.switchEvent)
        XCTAssertEqual(action, .recoverAccount(shown))
        var s = SignIn()
        XCTAssertNil(s.select(.differentAccount(shown), current: shown, assistant: "Studio"))
        XCTAssertNil(s.proposal)
        for event in [ProviderEvent.signIn, .savedAccount(shown)] {
            let ordinary = try XCTUnwrap(s.select(event, current: shown, assistant: "Studio"))
            XCTAssertNil(ordinary.instruction(L(.en)))
            checkRequests(ordinary, fields: ["opens_link": true])
        }
        XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: shown, assistant: "Studio"))
        XCTAssertNil(s.select(action, current: shown, assistant: "Studio"))
        XCTAssertEqual(s.proposal?.names, names + ["Garden", "Work", "Books", "Music", "Art"])
        XCTAssertNil(s.select(action, current: shown, assistant: "Studio"))
        XCTAssertNil(s.select(.signIn, current: shown))
        XCTAssertNil(s.select(.cancelSignIn, current: shown))
        XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: shown, assistant: "Studio"))

        s.phase = "ended"
        XCTAssertNil(s.select(action, current: shown, assistant: "Studio"))
        let start = try XCTUnwrap(s.select(.confirmAccountSwitch(shown), current: shown, assistant: "Studio"))
        XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: shown, assistant: "Studio"))
        checkRequests(start, fields: ["opens_link": true, "new": true, "switch_confirmation": proof])
        XCTAssertFalse(start.matches(shown, assistant: "Other"))
        s.start = start
        XCTAssertFalse(s.acceptsPending(proof))
        XCTAssertNil(s.safeMessage(proof))
        XCTAssertFalse(String(reflecting: action).contains(proof))
        XCTAssertFalse(String(reflecting: start).contains(proof))
    }

    func testAccountChoiceNullRecoveryRejectsInvalidAccountAndUncertainProof() throws {
        var json = status()
        json["chatgpt_account"] = NSNull()
        let shown = try account(json)
        let bad: [String: [Any?]] = [
            "chatgpt_account": [nil, 0, false, "", "invalid", "a@b.test\n"],
            "chatgpt_switch_required": [nil, 1, NSNull(), false],
            "chatgpt_shared_with": [nil, NSNull(), [String](), ["Home", "home"], (1...9).map { "A\($0)" }],
            "chatgpt_switch_confirmation": [nil, NSNull(), "", proof.uppercased(), proof + "0", String(proof.dropLast())]
        ]
        for (field, values) in bad {
            for value in values {
                var broken = json
                broken[field] = value
                let changed = try account(broken)
                XCTAssertNotEqual(shown, changed, field)
                XCTAssertNil(changed.switchEvent, field)
                XCTAssertFalse(changed.canSwitch(for: "Home"), field)
                var s = SignIn()
                XCTAssertNil(s.select(.recoverAccount(changed), current: changed, assistant: "Home"))
                XCTAssertNil(s.proposal)
                XCTAssertNil(s.select(.recoverAccount(shown), current: shown, assistant: "Home"))
                XCTAssertEqual(s.proposal, shown)
                XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: changed, assistant: "Home"))
                XCTAssertNil(s.proposal)
            }
        }
    }

    func testAccountChoiceSingletonRecoveryRechecksRestartAndChangedEvidence() throws {
        var json = status()
        json["chatgpt_account"] = NSNull()
        json["chatgpt_shared_with"] = ["Home"]
        let shown = try account(json)
        let action = try XCTUnwrap(shown.switchEvent)
        var s = SignIn()
        XCTAssertNil(s.select(action, current: shown))
        XCTAssertNil(s.proposal)
        XCTAssertNil(s.select(action, current: shown, assistant: "Home"))
        XCTAssertEqual(s.proposal?.names, ["Home"])
        let confirmed = try XCTUnwrap(s.select(.confirmAccountSwitch(shown), current: shown, assistant: "Home"))
        s.start = confirmed
        s.attempt = 5
        var pane = ProvidersPane()
        pane.status = ProviderStatus.parse(json)
        pane.sheet = ProviderSheet(page: .chatgpt)
        pane.sheet?.signIn = s.awaitingRestart()
        XCTAssertNil(pane.restartChoice(wanted: s.attempt))
        pane.signInAssistant = "Studio"
        XCTAssertNil(pane.restartChoice(wanted: s.attempt))
        pane.signInAssistant = "Home"
        let restart = try XCTUnwrap(pane.restartChoice(wanted: s.attempt))
        checkRequests(restart, fields: ["opens_link": true, "new": true, "switch_confirmation": proof])
        pane.stale = true
        XCTAssertNil(pane.restartChoice(wanted: s.attempt))
        pane.stale = false
        pane.readFailed = true
        XCTAssertNil(pane.restartChoice(wanted: s.attempt))
        pane.readFailed = false
        XCTAssertEqual(pane.restartChoice(wanted: s.attempt), restart)
        let changes: [(String, Any)] = [
            ("chatgpt_account", address), ("chatgpt_shared_with", ["Home", "Studio"]),
            ("chatgpt_switch_confirmation", String(repeating: "a", count: 64)),
            ("chatgpt_switch_required", false), ("siwc_account_v1", false)
        ]
        for (field, value) in changes {
            var fresh = json
            fresh[field] = value
            pane.status = ProviderStatus.parse(fresh)
            let changed = pane.status?.chatgptAccount
            XCTAssertNil(pane.restartChoice(wanted: s.attempt), field)
            XCTAssertFalse(restart.matches(changed, assistant: "Home"), field)
            XCTAssertNil(s.select(action, current: shown, assistant: "Home"))
            XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: changed, assistant: "Home"))
            XCTAssertNil(s.proposal)
        }
    }

    func testAccountChoiceUncertainStatusNeverBecomesSoloOrRecovery() throws {
        var json = status()
        json["chatgpt_shared_with"] = [String]()
        json["chatgpt_switch_confirmation"] = NSNull()
        for value in [address as Any, NSNull()] {
            json["chatgpt_account"] = value
            let shown = try account(json)
            XCTAssertFalse(shown.canSwitch(for: "Home"))
            var s = SignIn()
            XCTAssertNil(s.select(.differentAccount(shown), current: shown, assistant: "Home"))
            XCTAssertNil(s.select(.recoverAccount(shown), current: shown, assistant: "Home"))
            XCTAssertNil(s.proposal)
            XCTAssertNil(s.select(.confirmAccountSwitch(shown), current: shown, assistant: "Home"))
            let ordinary = try XCTUnwrap(s.select(.signIn, current: shown, assistant: "Home"))
            checkRequests(ordinary, fields: ["opens_link": true])
            json["chatgpt_switch_required"] = false
            let solo = try account(json)
            XCTAssertFalse(ordinary.matches(solo, assistant: "Home"))
            json["chatgpt_switch_required"] = true
        }
    }
}
