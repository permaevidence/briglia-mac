import Foundation
import HostKit
import StarterCore

extension ChatGPTAccount {
    var switchEvent: ProviderEvent? {
        if email != nil { return .differentAccount(self) }
        return offersRecovery ? .recoverAccount(self) : nil
    }
}

/// Sign in with ChatGPT in the app (Beta B design §5.1, plan §21.5.2, §18 N10). Who owns the attempt is learned from
/// what comes back: a running Briglia answers a forwarded request at once (`owner: daemon`); with Briglia off, the app's
/// own `setup-api subscription` child owns it and announces the address on its standard error before the browser opens.
public struct SignIn: Equatable, Sendable {
    /// Also catch percent-escaped names, case variants and hints in fragments.
    static func containsHint(_ text: String) -> Bool {
        guard let decoded = text.removingPercentEncoding?.lowercased() else { return true }
        return decoded.contains("login_hint") || decoded.contains("id_token_hint")
    }

    static func acceptsAddress(_ url: URL, immediate: Bool = true) -> Bool {
        if containsHint(url.absoluteString) {
            guard immediate, !url.absoluteString.contains("#"), url.user == nil, url.password == nil,
                  let endpoint = url.absoluteString.split(separator: "?", maxSplits: 1).first else { return false }
            return endpoint == "https://auth.openai.com/api/accounts/authorize"
                || endpoint == "https://auth.openai.com:443/api/accounts/authorize"
        }
        #if DRIVER
        if url.absoluteString.hasPrefix("http://127.0.0.1:47393/api/accounts/authorize?") { return true }
        #endif
        return url.scheme == "https"
    }

    /// The two owners receive the same decision. Only the app's own child uses wait mode.
    struct BrowserStart: Equatable, Sendable {
        let account: ChatGPTAccount?
        let different: Bool

        init(_ account: ChatGPTAccount? = nil) {
            self.account = account
            different = false
        }

        fileprivate init(switching account: ChatGPTAccount) {
            self.account = account
            different = true
        }

        func matches(_ current: ChatGPTAccount?, assistant: String?) -> Bool {
            guard account == current else { return false }
            return !different || account?.canSwitch(for: assistant) == true
        }

        func request(wait: Bool) -> [String: Any] {
            var body: [String: Any] = ["action": "siwc_start", "mode": "browser"]
            if wait { body["wait"] = true }
            if let account {
                body["opens_link"] = true
                if different {
                    body["new"] = true
                    if let confirmation = account.confirmation { body["switch_confirmation"] = confirmation }
                }
            }
            return body
        }

        func childInput() -> Data? {
            // Keep the original child input byte for byte for older installations.
            guard account != nil else { return Data(#"{"action":"siwc_start","wait":true,"mode":"browser"}"#.utf8) }
            return try? JSONSerialization.data(withJSONObject: request(wait: true))
        }

        func instruction(_ l: L) -> String? {
            if different {
                return l("Sign in with the ChatGPT account you want to use.", "Accedi con l'account ChatGPT che vuoi usare.")
            }
            guard let email = account?.email else { return nil }
            return l("Briglia will sign in as {email}.", "Briglia accederà come {email}.")
                .replacingOccurrences(of: "{email}", with: email)
        }
    }

    var start = BrowserStart()
    private(set) var proposal: ChatGPTAccount?

    /// A confirmation consumes the proposal it was drawn for. A changed list cannot turn
    /// a shared switch into an unconfirmed solo switch, or a switch into a default login.
    mutating func select(_ event: ProviderEvent, current: ChatGPTAccount?, assistant: String? = nil) -> BrowserStart? {
        guard phase == nil || phase == "ended" else { return nil }
        switch event {
        case .signIn where proposal == nil:
            return BrowserStart(current)
        case .savedAccount(let shown) where proposal == nil && shown == current:
            return BrowserStart(shown)
        case .differentAccount(let shown), .recoverAccount(let shown):
            guard proposal == nil, shown == current, shown.switchEvent == event,
                  shown.canSwitch(for: assistant) else { return nil }
            if shown.confirmation != nil {
                proposal = shown
                return nil
            }
            return BrowserStart(switching: shown)
        case .confirmAccountSwitch(let shown):
            defer { proposal = nil }
            guard proposal == shown, shown == current, shown.confirmation != nil,
                  shown.canSwitch(for: assistant) else { return nil }
            return BrowserStart(switching: shown)
        case .cancelSignIn:
            proposal = nil
            return nil
        default: return nil
        }
    }

    func awaitingRestart() -> SignIn {
        var blank = SignIn()
        blank.attempt = attempt
        blank.start = start
        return blank
    }

    static var statusRequest: [String: Any] { ["action": "siwc_status"] }

    func pasteRequest(named: Bool) -> [String: Any]? {
        guard owner == .daemon, phase == "waiting", !paste.isEmpty, !Self.containsHint(paste) else { return nil }
        if named, let daemonPending {
            return ["action": "siwc_paste_attempt", "text": paste, "pending": daemonPending]
        }
        return ["action": "siwc_paste", "text": paste]
    }

    // A daemon marker is durable. A malformed response must never put account data there.
    func acceptsPending(_ value: String?) -> Bool {
        guard let value else { return true }
        guard let decoded = value.removingPercentEncoding, !decoded.contains("@"), !decoded.contains("://"),
              !Self.containsHint(value) else { return false }
        if let confirmation = start.account?.confirmation, decoded.contains(confirmation) { return false }
        return true
    }

    func lateAdvice(_ l: L, assistant: String? = nil) -> String? {
        guard late, phase == "waiting", !start.different, start.account?.canSwitch(for: assistant) == true else { return nil }
        return l("If ChatGPT refuses this account, choose Cancel, then Use a different account.",
                 "Se ChatGPT rifiuta questo account, scegli Annulla, poi Usa un altro account.")
    }

    /// Account-aware errors may echo private setup fields. Use the localized outcome instead.
    func safeMessage(_ text: String?) -> String? {
        guard start.account == nil, let text, let decoded = text.removingPercentEncoding,
              !Self.containsHint(text), !decoded.contains("://"), !decoded.contains("@"),
              decoded.range(of: "(?i)[0-9a-f]{64}|switch_confirmation|(?:access|refresh|id)_token",
                            options: .regularExpression) == nil else { return nil }
        return text
    }

    public enum Owner: String, Equatable, Sendable { case daemon, child }
    /// The attempt this sheet shows (0: none). Every answer, poll and ending belongs to the attempt it was asked for: one
    /// of an earlier attempt changes nothing on a later one (B3b round 1, finding 3).
    public var attempt = 0
    /// nil, `starting`, `waiting`, `finishing`, `cancelling`, or `ended`.
    public var phase: String?
    public var owner: Owner?
    /// When the attempt runs out (seconds since 1970).
    public var expiresAt: Int?
    /// The browser did not bring the user back within 20 s: the paste field (daemon) or [Start again] (child).
    public var late = false
    public var paste = ""
    /// The final answer, as the CLI gave it (or, for an attempt whose outcome could not be learned, the app's own pair).
    public var state: String?
    public var outcome: String?
    public var message: String?
    /// [Start again] was pressed: a new attempt begins once this one is known to be cancelled.
    public var restarting = false
    /// The app's own child of this attempt has not given its final answer yet; when it does, that answer is shown.
    public var awaitingChild = false
    /// Its answer won't replace the recording failure, but another child must wait for it to exit.
    var stoppingUnrecordedChild = false
    /// A running Briglia's attempt asked about with no answer, in a row (given up as "not known" after three).
    public var misses = 0
    /// The running Briglia's own id for the attempt this sheet follows (its `pending`, when it gave one): a status naming
    /// another is another attempt, never this one (B3b round 2, finding 2).
    public var daemonPending: String?
    /// The wait-mode child's authorize event identifies the attempt its final answer must name.
    var childPending: String?
    /// The official ChatGPT login was in the list this attempt began from.
    public var signedInBefore: Bool?
    /// The record of the running Briglia's attempt this sheet wrote (only that record is ever removed with it; round 3,
    /// note).
    public var daemonRecord: DaemonSignInRecord?
    /// The verdict shown was withdrawn: a later reply named another attempt as the running one, so it may have been that
    /// attempt's (round 4, note). Nothing restores it.
    public var withdrawn = false
    public init() {}

    /// The sentence for a final answer: both its `state` and its `outcome` (plan §21.5.2). nil: an unknown pair, shown
    /// with the CLI's own message and never as success.
    public static func sentence(state: String?, outcome: String?, l: L, inSetup: Bool = false,
                                needsProviderCheck: Bool = false, childEnding: Bool = false) -> (text: String, success: Bool, again: Bool)? {
        switch (state, outcome) {
        case ("done"?, "signed_in"?):
            return (l("Signed in. {name} now uses ChatGPT.", "Accesso effettuato. {name} ora usa ChatGPT."), true, false)
        case ("done"?, "pending"?):
            return (l("Signed in. {name} is busy with a task and switches to ChatGPT when it finishes.",
                      "Accesso effettuato. {name} sta svolgendo un lavoro e passerà a ChatGPT quando avrà finito."), true, false)
        case ("done"?, "saved"?), ("cancelled"?, "saved"?):
            // The list cannot switch to it (its Use is in the full settings): the user is sent there (round 1, note).
            return (l("Signed in, but {name} did not switch to ChatGPT. To use it, open the full settings.",
                      "Accesso effettuato, ma {name} non è passato a ChatGPT. Per usarlo, apri le impostazioni complete."), true, false)
        case ("done"?, "plan_usage_off"?):
            if inSetup && needsProviderCheck {
                return (l("Briglia needs permission to use your ChatGPT plan. Choose Check again before signing in to grant permission.",
                          "Per usare ChatGPT devi consentire a Briglia di usare il tuo piano. Scegli Controlla di nuovo prima di accedere per dare il consenso."),
                        false, true)
            }
            return (l("You signed in without allowing Briglia to use your plan, so ChatGPT cannot be used yet. Sign in again and allow it.",
                      "Hai effettuato l'accesso senza consentire a Briglia di usare il tuo piano, quindi ChatGPT non si può ancora usare. Accedi di nuovo e consentilo."),
                    false, true)
        case ("failed"?, "refused"?):
            return (l("The sign-in was not saved.", "L'accesso non è stato salvato."), false, true)
        case ("failed"?, "error"?):
            if inSetup && needsProviderCheck {
                return (l("Briglia couldn’t confirm that your ChatGPT sign-in was saved. Choose Check again to read the provider settings or Done to return to provider selection.",
                          "Briglia non è riuscito a confermare il salvataggio dell’accesso a ChatGPT. Scegli Controlla di nuovo per leggere le impostazioni del fornitore o Fine per tornare alla scelta del fornitore."),
                        false, true)
            }
            if inSetup {
                return (l("Briglia couldn’t confirm that your ChatGPT sign-in was saved. Sign in again or choose Done to return to provider selection.",
                          "Briglia non è riuscito a confermare il salvataggio dell’accesso a ChatGPT. Accedi di nuovo o scegli Fine per tornare alla scelta del fornitore."),
                        false, true)
            }
            return (l("Briglia could not confirm that the sign-in was saved. If ChatGPT is not in the list, sign in again.",
                      "Briglia non è riuscito a confermare che l'accesso sia stato salvato. Se ChatGPT non è nell'elenco, accedi di nuovo."), false, true)
        case ("failed"?, "expired"?):
            return (l("The sign-in took too long. Try again.", "L'accesso ha richiesto troppo tempo. Riprova."), false, true)
        case ("cancelled"?, "cancelled"?), ("failed"?, "browser_error"?), ("failed"?, "browser_failed"?):
            return (l("ChatGPT did not complete the sign-in. If you use a Business workspace, it may not allow outside apps.",
                      "ChatGPT non ha completato l'accesso. Se usi uno spazio di lavoro Business, potrebbe non ammettere app esterne."), false, true)
        case ("unknown"?, "still_running"?):
            // The app's own child did not end when told to (round 1, finding 4): no new attempt beside it.
            if inSetup {
                return (l("Briglia couldn’t confirm that the ChatGPT sign-in stopped. You can finish it in your browser or let it expire at {t}.",
                          "Briglia non è riuscito a confermare l’interruzione dell’accesso a ChatGPT. Puoi completarlo nel browser o lasciarlo scadere alle {t}."),
                        false, false)
            }
            return (l("Briglia could not confirm that the sign-in stopped. If you finish it in your browser, ChatGPT appears in the list; otherwise it ends by itself at {t}.",
                      "Briglia non è riuscito a confermare che l'accesso si sia fermato. Se lo completi nel browser, ChatGPT compare nell'elenco; altrimenti termina da solo alle {t}."),
                    false, false)
        case ("unknown"?, "not_recorded"?):
            if inSetup && childEnding {
                return (l("Briglia couldn’t record the sign-in. Wait for this attempt to stop or choose Done to return to provider selection.",
                          "Briglia non è riuscito a registrare l’accesso. Attendi che il tentativo termini o scegli Fine per tornare alla scelta del fornitore."),
                        false, false)
            }
            if inSetup && needsProviderCheck {
                return (l("Briglia couldn’t record the sign-in. Choose Check again to see if you can retry.",
                          "Briglia non è riuscito a registrare l’accesso. Scegli Controlla di nuovo per verificare se puoi riprovare."),
                        false, true)
            }
            return (l("Briglia for Mac could not keep track of the sign-in, so it did not start it. Try again.",
                      "Briglia per Mac non è riuscito a tenere traccia dell'accesso, quindi non l'ha avviato. Riprova."), false, true)
        default:
            return nil
        }
    }

    public static let finalStates: Set<String> = ["done", "failed", "cancelled"]

    /// The ending of an attempt whose outcome could not be learned: "could not confirm that the sign-in was saved".
    public static func notKnown() -> [String: Any] { ["state": "failed", "outcome": "error"] }
}

/// The app's own sign-in child, recorded before the address is shown (and only then is the browser opened), so that after
/// a reopen it can be recognized (N10) and cancelled, or left to end by itself.
public struct SignInChildRecord: Codable, Equatable, Sendable {
    public var identity: ProcessIdentity
    /// The kernel's unique id of the process (never used twice within a boot: a reused PID has another).
    public var unique: UInt64
    public var imageVersion: UInt32
    public var expiresAt: Int
    public init(identity: ProcessIdentity, unique: UInt64, imageVersion: UInt32, expiresAt: Int) {
        self.identity = identity; self.unique = unique; self.imageVersion = imageVersion; self.expiresAt = expiresAt
    }

    /// Whether `seen` is exactly this child: the same boot, start time and unique id (not a process that reused the PID)
    /// and the very image recorded (not one `exec`ed since under the same PID). Nothing seen: not this child.
    public func matches(_ seen: ObservedChild?) -> Bool {
        // A boot whose id could not be read is no proof of the same boot (B3b round 2, finding 4): the unique id is
        // unique only within one.
        guard let seen, identity.boot != Proc.unknownBoot, seen.boot != Proc.unknownBoot else { return false }
        return seen.boot == identity.boot && seen.startTime == identity.startTime && seen.unique == unique && seen.imageVersion == imageVersion
    }
}

/// A process as the kernel shows it now, to compare with a record. Every part is read for the same process (its start
/// time read again after the others); nil when any part cannot be read.
public struct ObservedChild: Equatable, Sendable {
    public var boot: String
    public var startTime: Int
    public var unique: UInt64
    public var imageVersion: UInt32
    public init(boot: String, startTime: Int, unique: UInt64, imageVersion: UInt32) {
        self.boot = boot; self.startTime = startTime; self.unique = unique; self.imageVersion = imageVersion
    }

    public static func of(_ pid: Int32) -> ObservedChild? {
        guard let before = Proc.identity(of: pid), before.boot != Proc.unknownBoot, let unique = Proc.unique(of: pid)?.id,
              let image = Proc.image(of: pid), Proc.identity(of: pid) == before else { return nil }
        return ObservedChild(boot: before.boot, startTime: before.startTime, unique: unique, imageVersion: image.version)
    }
}

/// A running Briglia's attempt that this app showed (§21.5.2, "the app dies during the wait"): asked about at the next look.
public struct DaemonSignInRecord: Codable, Equatable, Sendable {
    /// The CLI's pending sign-in id (not a secret), when it gave one.
    public var pending: String?
    public var expiresAt: Int?
    public init(pending: String?, expiresAt: Int?) { self.pending = pending; self.expiresAt = expiresAt }
}

public enum DaemonSignInFile {
    public static func read(_ url: URL) -> DaemonSignInRecord? { JSONFile.read(DaemonSignInRecord.self, at: url).value }
    @discardableResult public static func write(_ record: DaemonSignInRecord, _ url: URL) -> Bool { JSONFile.write(record, to: url) }
    @discardableResult public static func remove(_ url: URL) -> Bool { JSONFile.remove(url) }
}

/// One running sign-in child of the app.
public protocol SignInSession: AnyObject {
    /// Ends the attempt: SIGTERM to the app's own child.
    func cancel()
    /// The child as the kernel shows it now, read while it is the app's own (nil: could not be read, or it has ended).
    func capture() -> (identity: ProcessIdentity, seen: ObservedChild)?
}

/// The real child receives the browser start in wait mode on standard input.
/// Its standard error is read from the first byte for the one `siwc_authorize` line; its standard output holds the final
/// object.
final class SignInChild: SignInSession, @unchecked Sendable {
    private let process = Process()
    private let lock = NSLock()
    private var errors = Data()
    private var output = Data()
    private var announced = false

    static func start(executable: String, environment: [String: String], choice: SignIn.BrowserStart,
                      authorize: @escaping @MainActor (URL, Int, String?) -> Void,
                      ended: @escaping @MainActor ([String: Any]?) -> Void) -> SignInChild? {
        guard let inputData = choice.childInput() else { return nil }
        let child = SignInChild()
        let p = child.process
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = ["setup-api", "subscription"]
        p.environment = environment
        let input = Pipe(), out = Pipe(), err = Pipe()
        p.standardInput = input
        p.standardOutput = out
        p.standardError = err
        err.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; return }
            child.lock.lock()
            child.errors.append(chunk)
            var lines: [Data] = []
            while let nl = child.errors.firstIndex(of: 0x0A) {
                lines.append(child.errors[child.errors.startIndex ..< nl])
                child.errors.removeSubrange(child.errors.startIndex ... nl)
            }
            if child.errors.count > 1 << 20 { child.errors.removeAll() }
            child.lock.unlock()
            for line in lines {
                guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], o["event"] as? String == "siwc_authorize",
                      let text = o["url"] as? String, let url = URL(string: text), SignIn.acceptsAddress(url),
                      let expires = (o["expires_at"] as? NSNumber)?.intValue else { continue }
                child.lock.lock()
                let first = !child.announced
                child.announced = true
                child.lock.unlock()
                let pending = o["pending"] as? String
                if first { DispatchQueue.main.async { authorize(url, expires, pending) } }
            }
        }
        out.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; return }
            child.lock.lock()
            if child.output.count < 1 << 20 { child.output.append(chunk) }
            child.lock.unlock()
        }
        p.terminationHandler = { _ in
            // What it printed last is its final object (a newer CLI may print more lines before it).
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                child.lock.lock()
                let text = String(decoding: child.output, as: UTF8.self)
                child.lock.unlock()
                let last = text.split(separator: "\n").last.map { Data($0.utf8) }
                let object = last.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
                DispatchQueue.main.async { ended(object) }
            }
        }
        do { try p.run() } catch { return nil }
        input.fileHandleForWriting.write(inputData)
        try? input.fileHandleForWriting.close()
        return child
    }

    func cancel() {
        // The app's own child, while it is its parent: a polite stop, which the CLI answers with "cancelled".
        if process.isRunning { process.terminate() }
    }

    func capture() -> (identity: ProcessIdentity, seen: ObservedChild)? {
        guard process.isRunning else { return nil }
        let pid = process.processIdentifier
        guard let seen = ObservedChild.of(pid) else { return nil }
        return (ProcessIdentity(pid: pid, startTime: seen.startTime, boot: seen.boot), seen)
    }
}

/// The record file of the sign-in child, beside the onboarding file.
public enum SignInChildFile {
    public static func read(_ url: URL) -> SignInChildRecord? { JSONFile.read(SignInChildRecord.self, at: url).value }
    /// Absent, read, or there and not readable (round 3, note): only "absent" says there is none.
    public static func look(_ url: URL) -> Stored<SignInChildRecord> { JSONFile.read(SignInChildRecord.self, at: url) }
    @discardableResult public static func write(_ record: SignInChildRecord, _ url: URL) -> Bool { JSONFile.write(record, to: url) }
    @discardableResult public static func remove(_ url: URL) -> Bool { JSONFile.remove(url) }
}
