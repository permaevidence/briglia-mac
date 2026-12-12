import XCTest
@testable import BrigliaUI

extension ProvidersTests {
    private var image: String { String(repeating: "abc01234", count: 5) }
    private var otherImage: String { String(repeating: "def56789", count: 5) }

    /// The pane opens on an older list. Only the read made for this key says who must answer.
    private func server(_ cli: CLI, responder: Any?, advertised: Bool = true, code: String? = nil) -> AppModel {
        let launched = code ?? image
        let m = model(cli, code: { launched })
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.server))
        m.provider(.serverName("Home"))
        m.provider(.serverAddress("https://example.test/v1"))
        m.provider(.model("sample"))
        m.provider(.key("made-up-key"))
        if advertised {
            let capabilities = cli.status["capabilities"] as! [String]
            cli.status["capabilities"] = capabilities + ["responder_cdhash"]
        }
        cli.status["responder_cdhash"] = responder
        cli.calls.removeAll()
        return m
    }

    private func checkSave(_ cli: CLI, advertised: Bool) throws {
        let code = image
        var success: [String: Any] = ["ok": true]
        if advertised { success["responder_cdhash"] = code }
        cli.answers["probe"] = { _ in success }
        cli.answers["apply"] = { _ in success }
        let m = server(cli, responder: advertised ? code : nil, advertised: advertised)
        m.provider(.saveServer)
        XCTAssertEqual(m.settings.providers.sheet?.saved, true)
        XCTAssertEqual(cli.calls.prefix(3).map(\.operation), ["status", "probe", "apply"])
        assertCLIRequests(Array(cli.ops("status").prefix(1)), [[:]])
        assertCLIRequests(cli.ops("probe"), [["kind": "custom", "api_key": "made-up-key", "base_url": "https://example.test/v1", "model": "sample"]])
        let id = try XCTUnwrap(cli.ops("apply").first?["request_id"] as? String)
        XCTAssertTrue(id.hasPrefix("mac-"))
        let section: [String: Any] = ["action": "save", "name": "Home", "base_url": "https://example.test/v1",
                                      "model": "sample", "api_key": "made-up-key", "activate": true]
        assertCLIRequests(cli.ops("apply"), [["request_id": id, "server": section]])
        XCTAssertTrue(openRows().isEmpty)
    }

    func testAMatchingResponderLetsKeyedCallsProceed() throws {
        try checkSave(CLI(), advertised: true)
    }

    func testADifferentResponderSendsNothingKeyed() {
        let cli = CLI()
        let m = server(cli, responder: otherImage)
        m.provider(.lookForModels)
        XCTAssertEqual(m.settings.providers.sheet?.status, "not_checkable")
        m.provider(.saveServer)
        XCTAssertEqual(m.settings.providers.sheet?.status, "not_checkable")
        XCTAssertEqual(cli.calls.map(\.operation), ["status", "status"])
        assertCLIRequests(cli.ops("status"), [[:], [:]])
        XCTAssertTrue(openRows().isEmpty)
    }

    func testAReadDuringSignInRecoveryCannotReplaceTheLearningReply() {
        let cli = CLI()
        let m = server(cli, responder: otherImage)
        // The learning read finds an earlier sign-in. Its final triggers another read before the first returns.
        XCTAssertTrue(DaemonSignInFile.write(.init(pending: "earlier", expiresAt: nil), m.daemonSignInFile))
        cli.answers["subscription"] = { _ in
            cli.status = Self.status()
            return ["owner": "daemon", "state": "done", "outcome": "signed_in"]
        }
        m.provider(.saveServer)
        XCTAssertEqual(cli.calls.map(\.operation), ["status", "subscription", "status"])
        XCTAssertTrue(openRows().isEmpty)
    }

    func testAnAdvertisedButMissingResponderSendsNothingKeyed() {
        for bad in [nil, NSNull(), 1234, image.uppercased(), String(image.dropLast()), image + "0", String(repeating: "g", count: 40)] as [Any?] {
            let cli = CLI()
            // Even equal strings cannot establish the code unless they are valid CDHashes.
            let m = server(cli, responder: bad, code: bad as? String)
            m.provider(.saveServer)
            XCTAssertEqual(m.settings.providers.sheet?.status, "not_checkable")
            XCTAssertEqual(cli.calls.map(\.operation), ["status"])
        }
    }

    func testWithoutTheCapabilityKeyedCallsAreAsToday() throws {
        try checkSave(CLI(), advertised: false)
    }

    func testAKeyedProbeWithNoReplySaysTheServerIsUnreachable() {
        let cli = CLI()
        let m = server(cli, responder: image)
        cli.answers["probe"] = { _ in nil }
        m.provider(.saveServer)
        XCTAssertEqual(cli.calls.map(\.operation), ["status", "probe"])
        XCTAssertEqual(m.settings.providers.sheet?.status, "unreachable")
        XCTAssertTrue(openRows().isEmpty)
    }

    func testAKeyedSaveWithNoReplyIsAskedAboutByItsRequestIDAndNeverResent() throws {
        let cli = CLI()
        let code = image
        let m = server(cli, responder: code)
        cli.answers["probe"] = { _ in ["ok": true, "responder_cdhash": code] }
        cli.answers["apply"] = { _ in nil }
        cli.answers["result"] = { _ in ["ok": true, "state": "applied"] }
        m.provider(.saveServer)
        let id = try XCTUnwrap(cli.ops("apply").first?["request_id"] as? String)
        XCTAssertEqual(cli.ops("apply").count, 1)
        assertCLIRequests(cli.ops("result"), [["request_id": id]])
        XCTAssertEqual(m.settings.providers.sheet?.saved, true)
        XCTAssertTrue(openRows().isEmpty)
    }

    func testAKeyedReplyFromAnotherCodeIsNeverShownAsSaved() {
        for responder in [nil, otherImage] as [String?] {
            let cli = CLI()
            let m = server(cli, responder: image)
            let code = image
            cli.answers["probe"] = { _ in ["ok": true, "responder_cdhash": code] }
            cli.answers["apply"] = { _ in
                var answer: [String: Any] = ["ok": true, "state": "applied"]
                answer["responder_cdhash"] = responder
                return answer
            }
            m.provider(.saveServer)
            XCTAssertEqual(cli.ops("apply").count, 1)
            XCTAssertEqual(m.settings.providers.sheet?.status, "not_confirmed")
            XCTAssertEqual(m.settings.providers.sheet?.saved, false)
            XCTAssertEqual(m.settings.providers.sheet?.key, "")
            XCTAssertTrue(openRows().isEmpty)
        }
    }

    func testAKeyedProbeMustNameTheSameResponderBeforeShowingModelsOrSaving() {
        let cli = CLI()
        let m = server(cli, responder: image)
        let other = otherImage
        cli.answers["probe"] = { _ in ["ok": true, "models": ["sample"], "responder_cdhash": other] }
        m.provider(.lookForModels)
        assertCLIRequests(cli.ops("probe"), [["kind": "models", "api_key": "made-up-key", "base_url": "https://example.test/v1"]])
        XCTAssertNil(m.settings.providers.sheet?.serverModels)
        XCTAssertEqual(m.settings.providers.sheet?.status, "cli_changed")
        cli.answers["probe"] = { _ in ["ok": true] }
        m.provider(.saveServer)
        XCTAssertEqual(m.settings.providers.sheet?.status, "cli_changed")
        XCTAssertTrue(cli.ops("apply").isEmpty)
    }

    func testAnUnkeyedServerNeedsNoResponder() {
        let cli = CLI()
        let m = server(cli, responder: nil)
        m.provider(.key(""))
        cli.answers["probe"] = { _ in ["ok": true] }
        cli.answers["apply"] = { _ in ["ok": true] }
        m.provider(.saveServer)
        assertCLIRequests(cli.ops("probe"), [["kind": "local", "base_url": "https://example.test/v1", "model": "sample"]])
        XCTAssertEqual(m.settings.providers.sheet?.saved, true)
    }
}
