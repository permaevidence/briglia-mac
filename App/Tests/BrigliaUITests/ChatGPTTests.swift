import XCTest
import HostKit
import StarterCore
@testable import BrigliaUI

/// Beta B design §5.1, plan §21.5.2 and §21.5.2a, §18 N10: Sign in with ChatGPT in the app, against stand-ins for
/// `setup-api subscription`, for the app's own child and for the kernel. No browser opens and nothing is signalled.
@MainActor
final class ChatGPTTests: XCTestCase {
    final class Fake {
        var calls: [(operation: String, body: [String: Any])] = []
        var answers: [String: ([String: Any]) -> [String: Any]?] = [:]
        /// The providers' status as the CLI reports it (nil: the read fails).
        var status: [String: Any]? = ChatGPTTests.status()
        var opened: [Opening] = []
        var session: Session?
        var sessions: [Session] = []
        var authorize: (@MainActor (URL, Int) -> Void)?
        var authorizePending: String?
        var ended: (@MainActor ([String: Any]?) -> Void)?
        var endedOf: [@MainActor ([String: Any]?) -> Void] = []
        /// The kernel as the tests stand in for it: the recorded child's state, and what its PID shows now.
        var state: ProcessState = .alive(stopped: false)
        var observed: ObservedChild? = ChatGPTTests.seen
        var signalled: [SignInChildRecord] = []
        /// `siwc_status` answers held until the test lets them go.
        var holdStatus = false
        var heldStatus: [([String: Any]?) -> Void] = []
        var quitCalls: [[String: Any]] = []
        var quitAnswer: [String: Any]?
        /// Answers at quit by action (before `quitAnswer`).
        var quitAnswers: [String: [String: Any]] = [:]
        /// `siwc_paste` answers held until the test lets them go.
        var holdPaste = false
        var heldPaste: [([String: Any]?) -> Void] = []
        /// Reads of the providers held until the test lets them go.
        var holdReads = false
        var heldReads: [([String: Any]?) -> Void] = []
        func subscription(_ action: String) -> [[String: Any]] { calls.filter { $0.operation == "subscription" && $0.body["action"] as? String == action }.map(\.body) }
    }

    nonisolated static let seen = ObservedChild(boot: "test-boot", startTime: 7, unique: 99, imageVersion: 3)

    final class Session: SignInSession {
        var cancelled = 0
        func cancel() { cancelled += 1 }
        /// What the kernel shows for the child now (nil: it cannot be read).
        var seen: ObservedChild? = ChatGPTTests.seen
        func capture() -> (identity: ProcessIdentity, seen: ObservedChild)? {
            seen.map { (ProcessIdentity(pid: 4242, startTime: $0.startTime, boot: $0.boot), $0) }
        }
    }

    var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-chatgpt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let f = folder!
        addTeardownBlock { try? FileManager.default.removeItem(at: f) }
    }

    nonisolated static func status(chatgpt: Bool = false, openrouter: Bool = false, via: String? = nil) -> [String: Any] {
        var profiles: [String: Any] = ["openrouter": ["configured": openrouter, "model": "deepseek/deepseek-v4.1-flash-1017"]]
        if chatgpt { profiles["chatgpt"] = ["configured": true, "endpoint": "https://api.openai.com/v1", "model": "gpt-6.2-sol"] }
        // As v0.2.79 reports it: `openai_key_optional` is true only once an OpenRouter key is saved.
        var media: [String: Any] = ["image_backend": "openRouter", "openai_key_optional": openrouter]
        if let via { media["via"] = via }
        return ["ok": true, "schema": 2, "providers": ["profiles": profiles, "servers": [], "active": chatgpt ? "chatgpt" : nil as Any?],
                "settings_pending": [], "media": media,
                "capabilities": ["request_id", "settings_result", "settings_cancel", "settings_pending", "key_address_rule", "server_models",
                                 "openrouter_setup_default"],
                "openrouter_setup_default": ["model": "deepseek/deepseek-v4.1-flash-1017", "host_name": "Together", "apply_fields": ["preset_host_pin": true]]]
    }

    func model(_ fake: Fake, lab: Bool = false, startLimit: Double = 30, stopLimit: Double = 30) -> AppModel {
        AppModel(outside: AppOutside(cli: { body, operation, then in
            fake.calls.append((operation, body))
            if operation == "status" {
                if fake.holdReads { return fake.heldReads.append(then) }
                return then(fake.status)
            }
            if operation == "subscription", body["action"] as? String == "siwc_status", fake.holdStatus { return fake.heldStatus.append(then) }
            if operation == "subscription", fake.holdPaste, ["siwc_paste", "siwc_paste_attempt"].contains(body["action"] as? String ?? "") {
                return fake.heldPaste.append(then)
            }
            then(fake.answers[operation]?(body) ?? nil)
        }, onboardingFile: folder.appendingPathComponent("onboarding.json"), workspace: { fake.opened.append($0); return true }, lab: lab,
        signIn: { authorize, ended in
            fake.authorize = { [weak fake] url, expires in authorize(url, expires, fake?.authorizePending) }
            fake.ended = ended; fake.endedOf.append(ended)
            let s = Session(); fake.session = s; fake.sessions.append(s); return s
        }, signInPoll: 0.01, signInLate: 0.05, signInStartLimit: startLimit, signInStopLimit: stopLimit, earlierPoll: 0.02,
        childState: { _ in fake.state }, observeChild: { _ in fake.observed }, signalChild: { fake.signalled.append($0) },
        cliNow: { body, operation in
            fake.quitCalls.append(body)
            return fake.quitAnswers[body["action"] as? String ?? ""] ?? fake.quitAnswer
        }))
    }

    func open(_ m: AppModel) {
        m.settings(.pane(.providers))
        m.provider(.add)
        m.provider(.choose(.chatgpt))
    }

    func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        var tries = 0
        while !condition(), tries < 3000 {
            tries += 1
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    var recordFile: URL { folder.appendingPathComponent("chatgpt-signin.json") }

    // MARK: Briglia on: the daemon owns the attempt

    func testWithBrigliaOnTheDaemonOwnsTheSignInAndItsOutcomeIsSaid() async {
        let fake = Fake()
        var asked = 0
        fake.answers["subscription"] = { body in
            switch body["action"] as? String {
            case "siwc_start"?:
                return ["ok": true, "owner": "daemon", "type": "siwc_result", "state": "waiting",
                        "url": "https://auth.openai.com/api/accounts/authorize?x=1", "expires_at": 1_900_000_000]
            case "siwc_status"?:
                asked += 1
                if asked < 2 { return ["ok": true, "owner": "daemon", "state": "waiting"] }
                fake.status = ChatGPTTests.status(chatgpt: true)
                return ["ok": true, "owner": "daemon", "state": "done", "outcome": "signed_in"]
            default: return nil
            }
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        XCTAssertEqual(fake.opened, [.link(URL(string: "https://auth.openai.com/api/accounts/authorize?x=1")!)])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.owner, .daemon)
        XCTAssertNil(fake.session, "no child of the app")
        await waitUntil { m.settings.providers.sheet?.page == .voiceImages }
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "signed_in")
        XCTAssertEqual(m.settings.providers.sheet?.page, .voiceImages, "then the optional OpenRouter key")
    }

    func testThePasteFieldIsTheDaemonsAndItsTextIsSentOnce() async {
        let fake = Fake()
        fake.answers["subscription"] = { body in
            switch body["action"] as? String {
            case "siwc_start"?: return ["ok": true, "owner": "daemon", "state": "waiting", "url": "https://auth.openai.com/a", "expires_at": 1_900_000_000]
            case "siwc_status"?: return ["ok": true, "owner": "daemon", "state": "waiting"]
            case "siwc_paste"?: return ["ok": true, "owner": "daemon", "state": "done", "outcome": "pending"]
            default: return nil
            }
        }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        await waitUntil { m.settings.providers.sheet?.signIn.late == true }
        m.provider(.signInPaste("http://localhost:1455/auth/callback?code=made-up&state=s"))
        fake.holdPaste = true
        m.provider(.sendPaste)
        XCTAssertEqual(fake.subscription("siwc_paste").first?["text"] as? String, "http://localhost:1455/auth/callback?code=made-up&state=s")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.paste, "", "cleared as it is sent, while its answer is awaited")
        XCTAssertEqual(fake.heldPaste.count, 1)
        fake.heldPaste.removeFirst()(["ok": true, "owner": "daemon", "state": "done", "outcome": "pending"])
        XCTAssertEqual(m.settings.providers.sheet?.signIn.paste, "", "never kept or shown again")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "pending")
    }

    func testAnOlderRunningBrigliaAsksForARestart() {
        let fake = Fake()
        fake.answers["subscription"] = { _ in ["ok": false, "error": ["code": "owner_protocol_unsupported", "message": "older"]] }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        XCTAssertEqual(m.settings.providers.sheet?.status, "restart_needed")
        XCTAssertNil(fake.session)
    }

    // MARK: Briglia off: the app's own child owns the attempt

    func testWithBrigliaOffTheAppsChildOwnsItAndIsRecordedFirst() {
        let fake = Fake()
        fake.answers["subscription"] = { _ in ["ok": false, "error": ["code": "no_owner", "message": "No Briglia owns a ChatGPT sign-in right now."]] }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        XCTAssertNotNil(fake.session, "the child started")
        fake.authorize?(URL(string: "https://auth.openai.com/b")!, 1_900_000_000)
        let record = SignInChildFile.read(recordFile)
        XCTAssertEqual(record?.identity.pid, 4242, "recorded before the address is shown")
        XCTAssertEqual(record?.imageVersion, 3)
        XCTAssertEqual(record?.unique, 99, "with the kernel's unique id")
        XCTAssertEqual(fake.opened.count, 1)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.owner, .child)
        fake.status = Self.status(chatgpt: true)
        fake.ended?(["ok": true, "owner": "this_process", "state": "done", "outcome": "signed_in"])
        XCTAssertNil(SignInChildFile.read(recordFile), "gone with the child")
        XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "signed_in")
    }

    func testCancelEndsTheChildPolitelyAndAnUnknownAnswerIsNeverSuccess() {
        let fake = Fake()
        fake.answers["subscription"] = { _ in ["ok": false, "error": ["code": "no_owner"]] }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        fake.authorize?(URL(string: "https://auth.openai.com/b")!, 1_900_000_000)
        m.provider(.cancelSignIn)
        XCTAssertEqual(fake.session?.cancelled, 1)
        fake.ended?(["ok": false, "state": "cancelled", "outcome": "cancelled"])
        XCTAssertEqual(SignIn.sentence(state: "cancelled", outcome: "cancelled", l: L(.en))?.success, false)
        XCTAssertNil(SignIn.sentence(state: "done", outcome: "something_new", l: L(.en)), "an unknown pair is never success")
        XCTAssertNil(SignIn.sentence(state: "done", outcome: nil, l: L(.en)))
        XCTAssertNotEqual(m.settings.providers.sheet?.page, .voiceImages)
    }

    func testBrigliaStartedDuringTheWaitIsSaid() {
        let fake = Fake()
        fake.answers["subscription"] = { _ in ["ok": false, "error": ["code": "no_owner"]] }
        let m = model(fake)
        open(m)
        m.provider(.signIn)
        fake.authorize?(URL(string: "https://auth.openai.com/b")!, 1_900_000_000)
        fake.ended?(["ok": false, "owner": "this_process", "state": "failed", "outcome": "refused",
                     "message": "Briglia started while you were signing in, so this sign-in wasn't saved."])
        let s = m.settings.providers.sheet?.signIn
        XCTAssertEqual(SignIn.sentence(state: s?.state, outcome: s?.outcome, l: L(.en))?.again, true)
        XCTAssertEqual(s?.message, "Briglia started while you were signing in, so this sign-in wasn't saved.")
    }

    // MARK: After a reopen (N10)

    var earlierRecord: SignInChildRecord {
        SignInChildRecord(identity: ProcessIdentity(pid: 4242, startTime: 7, boot: "test-boot"), unique: 99, imageVersion: 3,
                          expiresAt: Int(Date().timeIntervalSince1970) + 300)
    }

    /// Round 1, note: the comparison is the record's own, against what the kernel shows: the same PID after an `exec`
    /// (another image version), a reused PID (another start time and unique id), or nothing readable is never that child.
    func testAnEarlierChildIsCancelledOnlyWhenItIsExactlyTheRecordedImage() {
        let record = earlierRecord
        SignInChildFile.write(record, recordFile)
        let exec = ObservedChild(boot: "test-boot", startTime: 7, unique: 99, imageVersion: 4)
        let reused = ObservedChild(boot: "test-boot", startTime: 8, unique: 100, imageVersion: 3)
        for seen in [exec, reused, nil] as [ObservedChild?] {
            let fake = Fake()
            fake.observed = seen
            let m = model(fake)
            m.settings(.pane(.providers))
            XCTAssertEqual(m.settings.providers.earlierSignIn, record.expiresAt)
            XCTAssertFalse(m.settings.providers.earlierSignInCancellable, "not provably that child: it ends by itself")
            m.provider(.cancelEarlierSignIn)
            XCTAssertEqual(fake.signalled, [], "nothing sent without proof")
        }
        let fake = Fake()
        let m = model(fake)
        m.settings(.pane(.providers))
        XCTAssertTrue(m.settings.providers.earlierSignInCancellable)
        m.provider(.cancelEarlierSignIn)
        XCTAssertEqual(fake.signalled, [record])
    }

    func testAnEarlierChildThatEndedIsReconciledFromTheList() {
        SignInChildFile.write(earlierRecord, recordFile)
        let fake = Fake()
        fake.state = .gone
        fake.status = Self.status(chatgpt: true)
        let m = model(fake)
        m.settings(.pane(.providers))
        XCTAssertNil(m.settings.providers.earlierSignIn)
        XCTAssertEqual(m.settings.providers.earlierSignInNote, "signed_in")
        XCTAssertNil(SignInChildFile.read(recordFile))
        XCTAssertEqual(fake.calls.filter { $0.operation == "status" }.count, 2, "judged from a read begun after it was seen gone")
    }

    // MARK: §21.5.2a

    func testTheOptionalOpenRouterKeyIsSavedWithoutBecomingTheOneInUse() {
        let fake = Fake()
        fake.status = Self.status(chatgpt: true)
        fake.answers["probe"] = { _ in ["ok": true] }
        fake.answers["apply"] = { _ in fake.status = ChatGPTTests.status(chatgpt: true, openrouter: true, via: "openai"); return ["ok": true] }
        let m = model(fake)
        m.settings(.pane(.providers))
        m.provider(.add)
        m.settings.providers.sheet?.page = .voiceImages
        m.provider(.addVoiceKey)
        m.provider(.key("sk-or-v1-made-up-for-tests"))
        m.provider(.saveOpenRouter)
        let section = fake.calls.first { $0.operation == "apply" }?.body["provider"] as? [String: Any]
        XCTAssertEqual(section?["activate"] as? Bool, false, "ChatGPT stays the one in use")
        XCTAssertEqual(m.settings.providers.sheet?.saved, true)
        XCTAssertEqual(m.settings.providers.sheet?.readBack, "done")
        XCTAssertEqual(m.settings.providers.sheet?.mediaVia, "openai", "an OpenAI key the install has wins for voice and images")
        XCTAssertEqual(m.settings.providers.sheet?.chatgptInUse, true, "said only once the read shows it")
    }
}
