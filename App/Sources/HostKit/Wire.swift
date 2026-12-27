import Foundation
import StarterCore

extension Finder {
    /// The first CLI with the Mac chat contract. An unreadable version cannot establish either answer.
    package static func supportsChat(_ version: String) -> Bool? {
        let number = String(version.prefix { $0 != "-" && $0 != "+" })
        guard UpdateProducts.isVersion(number) else { return nil }
        return isAtLeast(number, "0.2.88")
    }
}

extension Snapshot {
    package var hasChat: Bool {
        guard let version = owner?.version ?? stored?.version else { return false }
        return Finder.supportsChat(version) == true
    }
}

/// What Briglia says about itself, decoded. Anything it reports as
/// "not_known" stays unknown here (nil); it never becomes false or zero.
public struct Display: Codable, Equatable, Sendable {
    public var assistantName: String?
    public var provider: String?
    public var model: String?
    public var telegramBot: String?
    public var telegramKnown: Bool
    public var phones: [String]?
    /// The first assistant's character; nil when the CLI does not say (an older one).
    public var character: String?

    public init(assistantName: String? = nil, provider: String? = nil, model: String? = nil, telegramBot: String? = nil,
                telegramKnown: Bool = false, phones: [String]? = nil, character: String? = nil) {
        self.assistantName = assistantName; self.provider = provider; self.model = model; self.character = character
        self.telegramBot = telegramBot; self.telegramKnown = telegramKnown; self.phones = phones
    }

    init(_ object: [String: Any]?) {
        func text(_ key: String) -> String? {
            guard let s = object?[key] as? String, s != "not_known", !s.isEmpty else { return nil }
            return s
        }
        assistantName = text("assistant_name"); provider = text("provider"); model = text("model")
        telegramBot = text("telegram_bot"); character = text("assistant_character")
        telegramKnown = object.map { ($0["telegram_bot"] as? String) != "not_known" && $0.keys.contains("telegram_bot") } ?? false
        phones = object?["phones"] as? [String]
    }
}

/// What Briglia says about its own email address (AgentMail). The key itself
/// never leaves the CLI: at most its last four characters are reported, and
/// no more than four are ever kept here, whatever arrives.
public struct EmailFacts: Codable, Equatable, Sendable {
    public var provider: String?
    public var last4: String?
    public var inbox: String?
    public init(provider: String? = nil, last4: String? = nil, inbox: String? = nil) { self.provider = provider; self.last4 = last4; self.inbox = inbox }

    /// nil when the block is missing or its key state is "not_known".
    static func decode(_ any: Any?) -> EmailFacts? {
        guard let o = any as? [String: Any], o.keys.contains("agentmail_key_last4") else { return nil }
        let raw = o["agentmail_key_last4"] as? String
        if raw == "not_known" { return nil }
        let inbox = o["agentmail_inbox"] as? String
        return EmailFacts(provider: o["provider"] as? String, last4: raw.map { String($0.suffix(4)) }, inbox: inbox == "not_known" ? nil : inbox)
    }
}

enum Tri {
    /// A Bool, or nil for "not_known" and for anything that is not a Bool.
    static func bool(_ any: Any?) -> Bool? {
        if any is String { return nil }
        if let n = any as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        return nil
    }
    static func int(_ any: Any?) -> Int? {
        if any is String { return nil }
        if let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.intValue }
        return nil
    }
}

/// The running Briglia's own last look at its landing folder (~/Documents/Briglia, where it keeps the projects it
/// works on), as the CLI defines it: `host_status` only, from CLI 0.2.76 on. nil is "not known": the key missing,
/// `not_known`, or a value this app does not know.
public enum Landing: String, Codable, Equatable, Sendable {
    /// Its look worked (it made the folder if it was missing).
    case available
    /// macOS has not answered its question yet (asked more than 3 seconds ago).
    case waiting
    /// macOS refused (it looks again every 60 seconds).
    case notAllowed = "not_allowed"
}

/// Visible turns in just one CLI process image. A bad block must not lose the rest of the status.
public struct OwnerActivity: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case idle, working }
    public let state: State
    public let since: Int
    public let turnsStarted: Int
    public let turnsFinished: Int

    package static func count(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)),
              let n = number as? Int, n >= 0 else { return nil }
        return n
    }

    static func decode(_ value: Any?) -> Self? {
        guard let o = value as? [String: Any], let raw = o["state"] as? String, let state = State(rawValue: raw),
              let since = count(o["since"]), let started = count(o["turns_started"]), let finished = count(o["turns_finished"]),
              started - finished == (state == .working ? 1 : 0) else { return nil }
        return Self(state: state, since: since, turnsStarted: started, turnsFinished: finished)
    }
}

/// The reply to `host_status` (design §4.2).
public struct OwnerStatus: Codable, Equatable, Sendable {
    public var sequence: Int?
    public var dataRoot: String? = nil
    public var updates: OwnerUpdates? = nil
    public var instanceID: String
    public var pid: Int32
    public var startTime: Int
    public var ownerKind: String
    public var tty: Bool
    public var hostAPI: Int
    public var version: String
    public var mode: String
    public var taskActive: Bool
    public var image: Int?
    public var activity: OwnerActivity?
    public var admissionOpen: Bool
    /// nil: the owner answered `not_known` (it could not read its store). Never "no" or "none".
    public var telegram: Bool?
    public var phonesPaired: Int?
    public var phoneSwitchSaved: Bool?
    public var phoneSwitchRunning: Bool
    public var pairingOpen: Bool
    public var pairingSerial: Int
    /// The saved choice as the owner read it; nil when it could not read it (never "on" by default).
    public var keepAwakeWanted: Bool?
    public var keepAwakeHeld: Bool
    public var keepAwakeConfirmed: String
    public var registry: Bool?
    /// nil: not known. Nothing is launched and no `quit` is sent to a Briglia in Terminal on it.
    /// Briglia's own runner from Terminal does not count: it makes way for the app's (`terminalRunner`).
    public var supervisor: Bool?
    public var display: Display
    public var email: EmailFacts?
    public var landing: Landing? = nil
    /// What this running owner understands. The installed CLI may already be newer.
    public var capabilities: [String]? = nil
    public var runner: RunnerFacts? = nil
    public var intentCounter: Int? = nil
    /// nil: this Briglia is from before the app could look after several assistants.
    package var runnerAdvertised: Bool? = nil
    /// The other assistants are run by the runner that Briglia starts in Terminal.
    package var terminalRunner: Bool? = nil

    public static func decode(_ o: [String: Any]) -> OwnerStatus? {
        guard let instance = o["instance_id"] as? String, let pid = Tri.int(o["pid"]), let pid32 = Int32(exactly: pid),
              let start = Tri.int(o["start_time"]),
              let owner = o["owner"] as? [String: Any], let kind = owner["kind"] as? String else { return nil }
        let channels = o["channels"] as? [String: Any] ?? [:]
        let pairing = channels["pairing"] as? [String: Any] ?? [:]
        let awake = o["keep_awake"] as? [String: Any] ?? [:]
        let assistants = o["assistants"] as? [String: Any] ?? [:]
        return OwnerStatus(
            sequence: OwnerActivity.count(o["sequence"]), dataRoot: o["data_root"] as? String, updates: OwnerUpdates.parse(o["updates"]),
            instanceID: instance, pid: pid32, startTime: start, ownerKind: kind, tty: Tri.bool(owner["tty"]) ?? false,
            hostAPI: Tri.int(o["host_api"]) ?? 0, version: o["version"] as? String ?? "", mode: o["mode"] as? String ?? "full",
            taskActive: Tri.bool((o["task"] as? [String: Any])?["active"]) ?? false,
            image: OwnerActivity.count(o["image"]), activity: OwnerActivity.decode(o["activity"]),
            admissionOpen: (o["admission"] as? String ?? "open") == "open",
            telegram: Tri.bool(channels["telegram"]), phonesPaired: Tri.int(channels["phones_paired"]),
            phoneSwitchSaved: Tri.bool(channels["phone_switch_saved"]),
            phoneSwitchRunning: Tri.bool(channels["phone_switch_running"]) ?? false,
            pairingOpen: Tri.bool(pairing["open"]) ?? false, pairingSerial: Tri.int(pairing["serial"]) ?? 0,
            keepAwakeWanted: Tri.bool(awake["wanted"]), keepAwakeHeld: Tri.bool(awake["held"]) ?? false,
            keepAwakeConfirmed: awake["confirmed"] as? String ?? "unknown",
            registry: Tri.bool(assistants["registry"]), supervisor: RunnerFacts.supervisor(assistants),
            display: Display(o["display"] as? [String: Any]), email: EmailFacts.decode(o["email"]),
            landing: (o["landing"] as? String).flatMap(Landing.init(rawValue:)), capabilities: o["capabilities"] as? [String],
            runner: RunnerFacts.decode(assistants), intentCounter: OwnerActivity.count(o["intent_counter"]),
            runnerAdvertised: OwnerActivity.count(assistants["runner_api"]) == 1 ? true : nil,
            terminalRunner: RunnerFacts.inTerminal(assistants) ? true : nil)
    }

    /// What the rules need of it.
    public var core: HostStatus {
        HostStatus(instanceID: instanceID, pid: pid, startTime: startTime, ownerKind: OwnerKind(rawValue: ownerKind) ?? .terminalDaemon,
                   taskActive: taskActive, admissionOpen: admissionOpen, telegram: telegram, phonesPaired: phonesPaired,
                   phoneSwitchSaved: phoneSwitchSaved, pairingOpen: pairingOpen, pairingSerial: pairingSerial,
                   chat: Finder.supportsChat(version))
    }
}

/// The answer of `setup-api discover` (design §4.5): stored facts only.
public struct Discovered: Codable, Equatable, Sendable {
    public var hostAPI: Int
    public var version: String
    public var dataRoot: String?
    public var providerConfigured: Bool?
    public var nameConfigured: Bool?
    public var telegram: Bool?
    public var phonesPaired: Int?
    public var phoneSwitchSaved: Bool?
    public var keepAwake: Bool?
    public var telegramPairOperation: String?
    /// The receipt could be read (`telegram_pair_operation` present and not `not_known`): only then does its absence
    /// say that no pairing was saved.
    public var telegramPairOperationKnown: Bool
    public var registry: Bool?
    public var supervisor: Bool?
    public var display: Display
    public var email: EmailFacts?
    public var runner: RunnerFacts? = nil
    var runnerAdvertised: Bool? = nil

    public static func decode(_ data: Data) -> Discovered? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], Tri.bool(o["ok"]) == true,
              let api = Tri.int(o["host_api"]) else { return nil }
        let assistants = o["assistants"] as? [String: Any] ?? [:]
        let receipt = o["telegram_pair_operation"] as? String
        return Discovered(hostAPI: api, version: o["version"] as? String ?? "", dataRoot: o["data_root"] as? String,
                          providerConfigured: Tri.bool(o["provider_configured"]), nameConfigured: Tri.bool(o["name_configured"]),
                          telegram: Tri.bool(o["telegram_configured"]), phonesPaired: Tri.int(o["phones_paired"]),
                          phoneSwitchSaved: Tri.bool(o["phone_switch_saved"]), keepAwake: Tri.bool(o["keep_awake"]),
                          telegramPairOperation: receipt == "not_known" ? nil : receipt,
                          telegramPairOperationKnown: o.keys.contains("telegram_pair_operation") && receipt != "not_known",
                          registry: Tri.bool(assistants["registry"]), supervisor: RunnerFacts.supervisor(assistants),
                          display: Display(o["display"] as? [String: Any]), email: EmailFacts.decode(o["email"]),
                          runner: assistants["runner_api"] != nil && JSONShape.hostObject(data) != nil
                              ? RunnerFacts.decode(assistants) : nil,
                          runnerAdvertised: OwnerActivity.count(assistants["runner_api"]) == 1 ? true : nil)
    }

    public var facts: Facts {
        Facts(telegram: telegram, phonesPaired: phonesPaired, phoneSwitchSaved: phoneSwitchSaved, telegramPairOperation: telegramPairOperation,
              telegramPairOperationKnown: telegramPairOperationKnown, chat: Finder.supportsChat(version))
    }
}

public enum QuitWire {
    /// The decision carried by a `quit_result` or `quit_cancel_result`.
    public static func decision(_ reply: [String: Any]) -> QuitDecision? {
        switch reply["decision"] as? String {
        case "accepted": return .accepted
        case "stale": return .stale
        case "superseded": return .superseded
        case "cancelled": return .cancelled
        case "refused":
            let reason = reply["reason"] as? String ?? ""
            if reason.hasPrefix("busy") { return .busy }
            switch reason {
            case "closing": return .closing
            case "intent_write_failed": return .intentWriteFailed
            case "cancelled": return .cancelled
            default: return nil
            }
        default: return nil
        }
    }
}

/// Schema 1 only. Parse members independently at the socket boundary. XPC carries
/// these closed values, never command output, explanations or unrecognised codes.
public struct OwnerUpdates: Codable, Equatable, Sendable {
    public enum Security: String, Codable, Sendable { case critical, fixes, none, unknown }
    public enum Check: String, Codable, Sendable { case ok, failed, off, none }
    public enum State: String, Codable, Sendable, CaseIterable {
        case pendingCheck = "pending_check", waiting, checking, accepted, deciding, installing
        case wanted, claimed, authorized
        case restartPending = "restart_pending", done, failed, cancelled, revoked, superseded, unknown
    }
    public enum Outcome: String, Codable, Sendable, CaseIterable {
        case upToDate = "up_to_date", done, busyReturn = "busy_return", offline, olderFeed = "older_feed"
        case trustRefused = "trust_refused", manifestInvalid = "manifest_invalid", noBuild = "no_build", unwritable
        case needsNewerHost = "needs_newer_host", revoked, cancelledUser = "cancelled_user", cancelledStop = "cancelled_stop"
        case wiped, stuckRecovery = "stuck_recovery", unknownOutcome = "unknown_outcome", terminalOwner = "terminal_owner"
        case superseded, prerequisiteFailed = "prerequisite_failed", notStarted = "not_started", hostGone = "host_gone", expired
        case failed, partial, cancelled

        static func parse(_ raw: Any?) -> Self? {
            guard let raw, !(raw is NSNull) else { return nil }
            return Self(rawValue: raw as? String ?? "") ?? .failed
        }
    }
    public struct Step: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case app, cli }
        public var kind: Kind?
        public var state: State
        public var outcome: Outcome?
        public var stepGen: Int?

        init(_ value: Any) {
            let item = value as? [String: Any]
            kind = (item?["kind"] as? String).flatMap(Kind.init(rawValue:))
            state = State(rawValue: item?["state"] as? String ?? "") ?? .unknown
            outcome = Outcome.parse(item?["outcome"])
            // Partial and cancelled are aggregate intent results only.
            if outcome == .partial || outcome == .cancelled { outcome = .failed }
            stepGen = OwnerActivity.count(item?["step_gen"])
        }
    }
    public struct Intent: Codable, Equatable, Sendable {
        public enum Origin: String, Codable, Sendable { case terminal, telegram, phone, app }
        public enum Wait: String, Codable, Sendable { case free, brigliaOn = "briglia_on", host }
        public var id: String
        public var aliases: [String]?
        public var steps: [Step]
        public var outcome: Outcome?
        public var waitingFor: Wait?
        public var origin: Origin?
        public var created: Int?
        public var updated: Int?
        public var recipients: Int?
        public var appStepNotIncluded: Bool?
        public var cliStepNotIncluded: Bool?
        public var canCancel: Bool {
            guard outcome == nil else { return false }
            // Only surviving work participates. A decision, authorization
            // or unrecognized live step vetoes cancellation of the intent.
            let remaining = steps.filter { !$0.terminal }
            return !remaining.isEmpty && remaining.allSatisfy { step in
                switch step.state {
                case .pendingCheck, .waiting, .checking, .accepted: return step.kind == .cli
                case .wanted, .claimed: return step.kind == .app
                default: return false
                }
            }
        }

        public static func parse(_ raw: Any?) -> Self? {
            guard let item = raw as? [String: Any], let id = OwnerUpdates.bounded(item["id"]) else { return nil }
            let steps = (item["steps"] as? [Any] ?? []).map(Step.init)
            var wait = (item["waiting_for"] as? String).flatMap(Wait.init(rawValue:))
            // A ready update (accepted) may still wait for the other assistants.
            if wait == .free && !steps.contains(where: { $0.state == .waiting || $0.state == .accepted }) { wait = nil }
            let aliases = (item["aliases"] as? [Any])?.compactMap { OwnerUpdates.bounded($0) }
            return Self(id: id, aliases: aliases, steps: steps, outcome: Outcome.parse(item["outcome"]), waitingFor: wait,
                        origin: (item["origin"] as? String).flatMap(Origin.init(rawValue:)),
                        created: OwnerActivity.count(item["created"]), updated: OwnerActivity.count(item["updated"]),
                        recipients: OwnerActivity.count(item["recipients"]),
                        appStepNotIncluded: (item["app_step"] as? String).map { $0 == "not_included" })
        }
    }
    public struct Latest: Codable, Equatable, Sendable {
        public var version: String
        public var sequence: Int
        public var security: Security
    }
    public struct CLI: Codable, Equatable, Sendable {
        public var latest: Latest?
        public var check: Check?
        public var checkedAt: Int?
        public var eligible: Bool?
        public var latestUnreadable: Bool?
    }
    public struct Wanted: Codable, Equatable, Sendable {
        public var id: String
        public var stepGen: Int
        public var offerID: String
    }
    public struct Notice: Codable, Equatable, Sendable {
        public var id: String
        public var version: String
        public var security: Security
    }

    public let schema: Int
    public var managed: Bool?
    public var generation: Int?
    public var token: String?
    public var upgradeToken: String?
    public var checkEnabled: Bool?
    public var executable: String?
    public var cli: CLI?
    public var active: Intent?
    public var activeUnreadable: Bool?
    public var appStepWanted: Wanted?
    // A missing or malformed member never acknowledges a retained receipt.
    public internal(set) var explicitlyIdle: Bool?
    public var notices: [Notice]
    public var hostReportAt: Int?

    static func bounded(_ raw: Any?) -> String? {
        guard let s = raw as? String, !s.isEmpty, s.utf8.count <= 128, s != "not_known" else { return nil }
        return s
    }

    public static func parse(_ raw: Any?) -> Self? {
        guard let o = raw as? [String: Any], OwnerActivity.count(o["schema"]) == 1 else { return nil }
        func security(_ item: [String: Any]) -> Security {
            Security(rawValue: item["security"] as? String ?? "") ?? .unknown
        }
        var result = Self(schema: 1, managed: Tri.bool(o["managed"]), generation: OwnerActivity.count(o["generation"]),
                          token: bounded(o["token"]), upgradeToken: bounded(o["upgrade_token"]),
                          checkEnabled: Tri.bool(o["check_enabled"]), executable: o["executable"] as? String,
                          active: Intent.parse(o["active"]), notices: [], hostReportAt: OwnerActivity.count(o["host_report_at"]))
        if o["active"] is NSNull { result.explicitlyIdle = true }
        if let active = o["active"], !(active is NSNull), result.active == nil { result.activeUnreadable = true }
        if let info = o["cli"] as? [String: Any] {
            var cli = CLI(check: (info["check"] as? String).flatMap(Check.init(rawValue:)),
                          checkedAt: OwnerActivity.count(info["checked_at"]), eligible: Tri.bool(info["eligible"]))
            if let latest = info["latest"] as? [String: Any], let version = bounded(latest["version"]),
               let sequence = OwnerActivity.count(latest["sequence"]) {
                cli.latest = Latest(version: version, sequence: sequence, security: security(latest))
            }
            if cli.latest == nil, !(info["latest"] is NSNull) { cli.latestUnreadable = true }
            result.cli = cli
        }
        if let step = o["app_step_wanted"] as? [String: Any], let id = bounded(step["id"]),
           let gen = OwnerActivity.count(step["step_gen"]), let offer = bounded(step["offer_id"]) {
            result.appStepWanted = Wanted(id: id, stepGen: gen, offerID: offer)
        }
        for case let item as [String: Any] in o["notices"] as? [Any] ?? [] {
            guard let id = bounded(item["id"]), let version = bounded(item["version"]),
                  let code = item["security"] as? String, let level = Security(rawValue: code) else { continue }
            result.notices.append(Notice(id: id, version: version, security: level))
        }
        return result
    }
}
