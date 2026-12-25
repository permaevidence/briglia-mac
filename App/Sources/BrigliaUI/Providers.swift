import Foundation
import HostKit

/// Setup-only information. The address can outlive a configured ChatGPT profile.
/// Keep the display independent of whether the CLI supplied a usable switch proposal.
public struct ChatGPTAccount: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let email: String?
    private let accountIsNull: Bool
    private(set) var names: [String] = []
    private(set) var confirmation: String?
    // nil means incomplete evidence. A valid solo reply can have no names at all.
    private var switchRequired: Bool?
    var offersRecovery: Bool { accountIsNull && switchRequired == true }
    var canSwitch: Bool { canSwitch(for: nil) }

    func canSwitch(for assistant: String?) -> Bool {
        guard let switchRequired, email != nil || offersRecovery else { return false }
        // A required singleton is meaningful only in the independently discovered
        // assistant's context. Never use the proposal itself as the source of that name.
        guard let assistant else { return !switchRequired || names.count > 1 }
        return names.isEmpty || names.contains { $0.utf8.elementsEqual(assistant.utf8) }
    }

    public var description: String { "ChatGPT account (private)" }
    public var debugDescription: String { description }

    init?(_ json: [String: Any]) {
        guard JSONValue.bool(json["siwc_account_v1"]) == true else { return nil }
        accountIsNull = JSONValue.isNull(json["chatgpt_account"])
        email = JSONValue.string(json["chatgpt_account"]).flatMap { Self.validEmail($0) ? $0 : nil }
        guard email != nil || accountIsNull, JSONValue.bool(json["ok"]) == true,
              let required = JSONValue.bool(json["chatgpt_switch_required"]),
              let affected = json["chatgpt_shared_with"] as? [String], affected.count <= 8,
              affected.allSatisfy(Self.validName),
              Set(affected.map { $0.lowercased() }).count == affected.count else { return }
        if required {
            guard !affected.isEmpty, let value = JSONValue.string(json["chatgpt_switch_confirmation"]), value.utf8.count == 64,
                  value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return }
            confirmation = value
        } else {
            guard affected.count <= 1, JSONValue.isNull(json["chatgpt_switch_confirmation"]) else { return }
        }
        switchRequired = required
        names = affected
    }

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 40 && name.utf8.count <= 1024 && name.lowercased() != "confirm"
            && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }

    private static func validEmail(_ address: String) -> Bool {
        guard address.utf8.count <= 254,
              address.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else { return false }
        let parts = address.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...64).contains(parts[0].utf8.count),
              !parts[0].hasPrefix("."), !parts[0].hasSuffix("."), !address.contains(".."),
              parts[0].unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || ".!#$%&'*+-/=?^_\u{60}{|}~".unicodeScalars.contains($0) })
        else { return false }
        let labels = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        return labels.count > 1 && labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" }
        }
    }

    // Swift String equality folds canonically equivalent spellings. Consent binds the exact display in order.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.accountIsNull == rhs.accountIsNull && lhs.switchRequired == rhs.switchRequired
            && (lhs.email ?? "").utf8.elementsEqual((rhs.email ?? "").utf8) && lhs.confirmation == rhs.confirmation
            && lhs.names.elementsEqual(rhs.names, by: { $0.utf8.elementsEqual($1.utf8) })
    }
}

/// What the CLI reports about AI providers (`setup-api status`, Beta B design §5, plan §21.5), as plain values. The
/// app shows only this: it never keeps a key, a model or a provider list of its own.
public struct ProviderStatus: Equatable, Sendable {
    public enum HostChoice: Equatable, Sendable { case automatic, pinned([String]), notKnown }

    public struct Row: Equatable, Sendable, Identifiable {
        public enum Kind: Equatable, Sendable {
            case openrouter
            /// The official Sign in with ChatGPT login, or the older device-code one made on this computer.
            case chatgpt(official: Bool)
            case openai
            case opencode
            /// A saved server (by its id), or a custom/local profile not bound to one.
            case server(id: String?)
        }
        /// "openrouter", "chatgpt", "openai", "opencode", "server:<id>", "custom", "local".
        public var id: String
        public var kind: Kind
        public var name: String?
        public var model: String?
        public var maskedKey: String?
        public var effort: String?
        public var inUse: Bool
        public var host: HostChoice?
        public var hostNames: [String]
        /// As the CLI reports it; nil when it does not say (then a save here could not keep it, and none is offered).
        public var textOnly: Bool? = nil
    }

    /// A change Briglia saved but applies when its current task ends (H11).
    public struct Waiting: Equatable, Sendable {
        public var ticket: String
        public var requestID: String?
        public var what: String
        public var applying: Bool
    }

    public enum Pending: Equatable, Sendable { case list([Waiting]), notKnown }

    public struct SetupDefault: Equatable, Sendable {
        public var model: String
        public var hostName: String?
        public var presetHostPin: Bool
    }

    public var rows: [Row]
    var openRouter: Row? { rows.first { $0.id == "openrouter" } }
    var chatGPTInUse: Bool { rows.contains { $0.id == "chatgpt" && $0.inUse } }
    var activeServer: Row? {
        rows.first { row in
            if case .server = row.kind { return row.inUse }
            return false
        }
    }
    public var active: String?
    public var capabilities: Set<String>
    /// The process that wrote this status may be different from the one the app launched.
    public var responderCDHash: String?
    public var pending: Pending
    public var setupDefault: SetupDefault?
    public var serversDamaged: Bool
    /// Where voice and images go: "openai" (a saved OpenAI key wins), "openrouter", or nil.
    public var mediaVia: String?
    /// An OpenRouter key is saved, and serves voice and images whatever the main provider (§21.5.2a): the CLI's
    /// `media.openai_key_optional` (v0.2.79: true only once an OpenRouter key is saved).
    public var mediaOptional: Bool = false
    /// The CLI routes voice and images through an OpenRouter key at all (it reports `media.openai_key_optional`, true or
    /// false): without it, the optional key after ChatGPT is not offered (B3b round 1, note).
    public var mediaSupported: Bool = false
    public var chatgptRoute: String?
    public var chatgptPlanState: String?
    var chatgptAccount: ChatGPTAccount?
    /// The CLI says this is a new installation whose first assistant can still be chosen. An older CLI says nothing.
    var assistantNew = false
    // A broken optional extension must leave the ordinary Settings pane usable.
    var routePicker: RoutePicker?
    // The ordinary list is tolerant of partial rows. Selector recovery needs
    // every ticket and state intact, independently of the optional picker.
    var routePending: [Waiting]?

    /// What each screen needs from the CLI (H11; a screen whose capability is missing is not shown).
    public static let savingCapabilities: Set<String> = ["request_id", "settings_result", "settings_cancel", "settings_pending"]
    public var canSave: Bool { Self.savingCapabilities.isSubset(of: capabilities) }
    public var canAddServer: Bool { canSave && capabilities.contains("key_address_rule") && capabilities.contains("server_models") }
    public var canAddOpenRouter: Bool { canSave && capabilities.contains("openrouter_setup_default") && setupDefault != nil }

    /// Any provider at all (the app's own "only provider" rule counts these).
    public var count: Int { rows.count }

    public static func parse(_ json: [String: Any]) -> ProviderStatus? {
        guard json["ok"] as? Bool == true, let providers = json["providers"] as? [String: Any],
              let profiles = providers["profiles"] as? [String: Any] else { return nil }
        let active = providers["active"] as? String
        let activeServer = providers["active_server"] as? String
        var rows: [Row] = []
        func profile(_ key: String) -> [String: Any]? {
            guard let p = profiles[key] as? [String: Any], p["configured"] as? Bool == true else { return nil }
            return p
        }
        if let p = profile("openrouter") {
            var host: HostChoice?
            var names: [String] = []
            if let h = p["host"] as? [String: Any] {
                switch h["choice"] as? String {
                case "automatic": host = .automatic
                case "pinned": host = .pinned(h["pins"] as? [String] ?? []); names = h["names"] as? [String] ?? []
                default: host = .notKnown
                }
            }
            rows.append(Row(id: "openrouter", kind: .openrouter, model: p["model"] as? String, maskedKey: p["masked_key"] as? String,
                            effort: p["effort"] as? String, inUse: active == "openrouter", host: host, hostNames: names,
                            textOnly: p["text_only"] as? Bool))
        }
        // ChatGPT: active "chatgpt" with no configured profile is a login that is not usable now; it is not a row.
        if let p = profile("chatgpt") {
            let official = (p["endpoint"] as? String) != "https://chatgpt.com/backend-api/codex/responses"
            rows.append(Row(id: "chatgpt", kind: .chatgpt(official: official), model: p["model"] as? String, effort: p["effort"] as? String,
                            inUse: active == "chatgpt", hostNames: []))
        }
        if let p = profile("openai") {
            rows.append(Row(id: "openai", kind: .openai, model: p["model"] as? String, maskedKey: p["masked_key"] as? String,
                            effort: p["effort"] as? String, inUse: active == "openai", hostNames: [], textOnly: p["text_only"] as? Bool))
        }
        if let p = profile("opencode") {
            rows.append(Row(id: "opencode", kind: .opencode, model: p["model"] as? String, maskedKey: p["masked_key"] as? String,
                            effort: p["effort"] as? String, inUse: active == "opencode", hostNames: []))
        }
        let damaged = providers["servers_damaged"] as? Bool == true
        var boundProfiles = Set<String>()
        for case let s as [String: Any] in providers["servers"] as? [Any] ?? [] {
            guard let id = s["id"] as? String else { continue }
            let inUse = s["active"] as? Bool == true || activeServer == id
            if inUse, let a = active { boundProfiles.insert(a) }
            rows.append(Row(id: "server:" + id, kind: .server(id: id), name: s["name"] as? String, model: s["model"] as? String,
                            maskedKey: s["masked_key"] as? String, effort: s["effort"] as? String, inUse: inUse, hostNames: [],
                            textOnly: s["text_only"] as? Bool))
        }
        // A custom or local profile in use without a saved server (set up in full settings or by an older CLI).
        for key in ["custom", "local"] where !boundProfiles.contains(key) {
            guard let p = profile(key), active == key, activeServer == nil else { continue }
            rows.append(Row(id: key, kind: .server(id: nil), model: p["model"] as? String, maskedKey: p["masked_key"] as? String,
                            effort: p["effort"] as? String, inUse: true, hostNames: []))
        }
        var pending = Pending.notKnown
        if let list = json["settings_pending"] as? [Any] {
            pending = .list(list.compactMap { item in
                guard let w = item as? [String: Any], let ticket = w["ticket"] as? String else { return nil }
                return Waiting(ticket: ticket, requestID: w["request_id"] as? String, what: w["what"] as? String ?? "",
                               applying: w["state"] as? String == "applying")
            })
        }
        var setupDefault: SetupDefault?
        if let d = json["openrouter_setup_default"] as? [String: Any], let model = d["model"] as? String {
            let fields = d["apply_fields"] as? [String: Any] ?? [:]
            setupDefault = SetupDefault(model: model, hostName: d["host_name"] as? String, presetHostPin: fields["preset_host_pin"] as? Bool == true)
        }
        var status = ProviderStatus(rows: rows, active: active, capabilities: Set(json["capabilities"] as? [String] ?? []),
                              responderCDHash: CodePin.responder(in: json), pending: pending,
                              setupDefault: setupDefault, serversDamaged: damaged,
                              mediaVia: (json["media"] as? [String: Any])?["via"] as? String,
                              mediaOptional: (json["media"] as? [String: Any])?["openai_key_optional"] as? Bool == true,
                              mediaSupported: (json["media"] as? [String: Any])?["openai_key_optional"] is Bool,
                              chatgptRoute: json["chatgpt_route"] as? String, chatgptPlanState: json["chatgpt_plan_state"] as? String)
        status.chatgptAccount = ChatGPTAccount(json)
        status.assistantNew = (json["identity"] as? [String: Any])?["assistant_new"] as? Bool == true
        if JSONValue.bool(json["ok"]) == true, status.canSave,
           let items = json["settings_pending"] as? [[String: Any]],
           case .list(let rows) = pending, items.count == rows.count,
           Set(rows.map(\.ticket)).count == rows.count,
           rows.allSatisfy({ ProviderRequest.validTicket($0.ticket) }),
           items.allSatisfy({ item in
               ["waiting", "applying"].contains(item["state"] as? String ?? "") &&
                   (item["request_id"] == nil || (item["request_id"] as? String).map(ProviderRequest.validTicket) == true)
           }) {
            status.routePending = rows
        }
        if status.capabilities.contains("route_picker_v1") {
            status.routePicker = RoutePicker.parse(json, status: status)
        }
        return status
    }
}

/// A change the app sent with its own request id (H11), kept until its outcome is known: after a lost reply, or after
/// the app was closed and opened again, the outcome is asked for by that id, and the change is never sent again blindly.
/// Only the id, what it was and when are kept: never a key or any other value the change carried.
public struct ProviderRequest: Codable, Equatable, Sendable {
    public var id: String
    /// What the change was, for the window ("openrouter", "server", "use", "remove", "model", ...).
    public var what: String
    public var sent: Date
    /// The pane's row it concerns ("Checking…" there until the outcome is known).
    public var row: String?
    /// Set once Briglia answered "waiting": the ticket that cancels it.
    public var ticket: String?
    /// Keep setup's outcome with its request across a relaunch. Older records lack this field.
    public var fromSetup: Bool?
    // Older entries have no receipt. They can still be queried, but cannot
    // establish a matching readback after relaunch.
    var route: RouteReceipt?

    var isRoute: Bool { what == "route_picker" }

    public static func newID() -> String {
        "mac-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
    }
}

/// The app's small file of open requests, in its support folder.
public enum ProviderRequestsFile {
    public static func read(_ url: URL) -> [ProviderRequest]? {
        switch JSONFile.read([ProviderRequest].self, at: url) {
        case .value(let list):
            if list.contains(where: { $0.isRoute || $0.route != nil || $0.id.hasPrefix("mac-r3-") }) {
                guard list.count == 1, list[0].validRouteRecord else { return nil }
            }
            return list
        case .absent: return []
        case .notKnown: return nil
        }
    }

    @discardableResult
    public static func write(_ list: [ProviderRequest], _ url: URL) -> Bool {
        list.isEmpty ? JSONFile.remove(url) : JSONFile.write(list, to: url)
    }
}

/// What became of a change, from its reply or from asking by its id (H11).
public enum ProviderOutcome: Equatable, Sendable {
    case applied
    /// Saved, and applied when the current task ends; the ticket cancels it.
    case waiting(ticket: String)
    /// Refused or failed: the CLI's code and its message.
    case refused(code: String, message: String?)
    case cancelled
    /// Briglia cannot tell whether it was saved (H11 `uncertain`): said once, and the settings shown as they are.
    case notConfirmed
    /// The running Briglia is older than this request needs: restart it, then try again (a new id).
    case restartNeeded
    /// No answer at all, and asking by id gave none either: shown as "Checking…" until an answer comes.
    case noAnswer

    /// The change's last word: applied, cancelled, refused, or a restart needed. Waiting, no answer and "could not confirm"
    /// are not: a definitive answer may still follow them (B3a round 5, finding 3).
    public var isDefinitive: Bool {
        switch self {
        case .applied, .cancelled, .refused, .restartNeeded: return true
        case .waiting, .noAnswer, .notConfirmed: return false
        }
    }

    /// The outcome of an `apply` reply (nil: no reply).
    public static func of(apply reply: [String: Any]?) -> ProviderOutcome {
        guard let reply else { return .noAnswer }
        if reply["ok"] as? Bool == true {
            switch reply["state"] as? String {
            case "pending"?: return (reply["ticket"] as? String).map { .waiting(ticket: $0) } ?? .notConfirmed
            case "cancelled"?: return .cancelled
            case "uncertain"?: return .notConfirmed
            default: return .applied
            }
        }
        let error = reply["error"] as? [String: Any]
        let code = error?["code"] as? String ?? (reply["code"] as? String) ?? "error"
        switch code {
        case "uncertain": return .notConfirmed
        case "owner_protocol_unsupported": return .restartNeeded
        default: return .refused(code: code, message: error?["message"] as? String)
        }
    }

    /// The outcome of `setup-api result {request_id}` (nil: no reply). A reply that is not a result (the CLI answered and
    /// cannot tell) is "not confirmed": said once, and the settings shown as they are.
    public static func of(result reply: [String: Any]?) -> ProviderOutcome {
        guard let reply else { return .noAnswer }
        guard reply["ok"] as? Bool == true else {
            // Briglia's record could not be read just now: asked again later, the id kept.
            if (reply["error"] as? [String: Any])?["code"] as? String == "settings_unreadable" { return .noAnswer }
            return .notConfirmed
        }
        switch reply["state"] as? String {
        case "applied"?: return .applied
        case "pending"?: return (reply["ticket"] as? String).map { .waiting(ticket: $0) } ?? .notConfirmed
        case "cancelled"?: return .cancelled
        case "refused"?, "partial"?: return .refused(code: reply["code"] as? String ?? (reply["state"] as? String ?? "refused"),
                                                     message: reply["message"] as? String)
        case "uncertain"?: return .notConfirmed
        // Never seen, or aged out of Briglia's record: whatever it did is in the settings now.
        case "unknown"?: return .notConfirmed
        default: return .noAnswer
        }
    }
}

/// The code a `setup-api` call runs as (B3a round 3, finding 4): `learn` records the CDHash of the process that answers
/// a call; `require` lets a call run only in a process of that code, checked before the process has run. The code
/// counts only when the process runs the adopted file itself (round 4, finding 2): a launcher script's process runs its
/// interpreter, and then no code is known.
public final class CodePin: @unchecked Sendable {
    private let lock = NSLock()
    private var hash: String?
    private var unknown = false
    public let required: Bool
    let checkResponder: Bool
    private init(hash: String?, required: Bool, checkResponder: Bool = false) {
        self.hash = hash; self.required = required; self.checkResponder = checkResponder
    }

    public static func learn() -> CodePin { CodePin(hash: nil, required: false) }
    public static func require(_ hash: String, checkResponder: Bool = false) -> CodePin {
        CodePin(hash: hash, required: true, checkResponder: checkResponder)
    }

    /// Only the CLI's full, lowercase, 20-byte CDHash can be compared with the image we admitted.
    static func responder(in reply: [String: Any]) -> String? {
        guard let value = reply["responder_cdhash"] as? String, value.utf8.count == 40,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return value
    }

    public var cdhash: String? { lock.lock(); defer { lock.unlock() }; return hash }
    /// Learning met a process whose code could not be known (a launcher, or code that cannot be read): nothing that
    /// carries a key may follow this read.
    public var learnedNothing: Bool { lock.lock(); defer { lock.unlock() }; return unknown || hash == nil }

    /// Whether a process of code `seen` (nil: not known) may run the call. Required: only that very code. Learning: the
    /// call runs (it carries no key) and its code is recorded; when it is not known, nothing is, and every keyed call
    /// after it is refused.
    public func admits(_ seen: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if required { return seen != nil && seen == hash }
        guard let seen, !unknown else { unknown = true; hash = nil; return true }
        if let hash, hash != seen { unknown = true; self.hash = nil; return true }
        hash = seen
        return true
    }
}
