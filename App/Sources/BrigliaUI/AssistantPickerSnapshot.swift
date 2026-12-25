import Foundation
import HostKit

/// One complete, read-only picker_v2 record for a grid row.
public struct AssistantPickerSnapshot: Sendable {
    /// The caller supplies the identity independently of all picker replies.
    public struct Binding: Equatable, Sendable {
        public let target: AssistantTarget
        public let computerKey: String
        private let key: String?

        /// Legacy keyed callers must see an invalid key for a local extra.
        public var assistantKey: String { key ?? "" }
        var isLocalExtra: Bool { key == nil }

        public init(target: AssistantTarget, computerKey: String, assistantKey: String) {
            self.target = target
            self.computerKey = computerKey
            key = assistantKey
        }

        /// Local scope alone grants no authority. The owner must independently
        /// verify the live installation, registry entry and worker at each use.
        init?(localExtra target: AssistantTarget, computerKey: String) {
            self.target = target
            self.computerKey = computerKey
            key = nil
            guard validIdentity else { return nil }
        }

        var validIdentity: Bool {
            let id = target.profileID
            guard !target.installationID.isEmpty, AssistantPickerSnapshot.hex(computerKey),
                  JSONValue.matches(id, "^[a-z0-9][a-z0-9-]{0,23}$"),
                  !["all", "shared", "profiles"].contains(id) else { return false }
            if let key {
                return AssistantPickerSnapshot.token(target.generation) && AssistantPickerSnapshot.hex(key) &&
                    (id == "default") == (key == computerKey)
            }
            guard id != "default", !target.installationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  target.generation.utf8.count == 36, let uuid = UUID(uuidString: target.generation) else { return false }
            return uuid.uuidString.lowercased().utf8.elementsEqual(target.generation.utf8)
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.target.installationID.utf8.elementsEqual(rhs.target.installationID.utf8),
                  lhs.target.profileID.utf8.elementsEqual(rhs.target.profileID.utf8),
                  lhs.target.generation.utf8.elementsEqual(rhs.target.generation.utf8),
                  lhs.computerKey.utf8.elementsEqual(rhs.computerKey.utf8) else { return false }
            switch (lhs.key, rhs.key) {
            case (nil, nil): return true
            case let (a?, b?): return a.utf8.elementsEqual(b.utf8)
            default: return false
            }
        }

        // Only used after validation. The installation stays local.
        var wireTarget: String {
            let suffix = key.map { #","key":"\#($0)""# } ?? ""
            return #"{"id":"\#(target.profileID)","generation":"\#(target.generation)"\#(suffix)}"#
        }

        func matchesScope(_ object: [String: Any]) -> Bool {
            guard let computer = JSONValue.string(object["computer"]), computer.utf8.elementsEqual(computerKey.utf8),
                  let row = JSONValue.dictionary(object["target"]),
                  let id = JSONValue.string(row["id"]), id.utf8.elementsEqual(target.profileID.utf8),
                  let generation = JSONValue.string(row["generation"]),
                  generation.utf8.elementsEqual(target.generation.utf8) else { return false }
            guard let key else { return row["key"] == nil }
            return JSONValue.string(row["key"])?.utf8.elementsEqual(key.utf8) == true
        }
    }

    public enum Host: Equatable, Sendable {
        case automatic, preset, remembered, company(String)

        fileprivate init?(_ value: Any?) {
            guard let text = value as? String, JSONValue.matches(text, "^[a-z0-9._-]{1,64}$") else { return nil }
            switch text {
            case "automatic": self = .automatic
            case "default": self = .preset
            case "remembered": self = .remembered
            case "off", "auto", "none", "clear", "forget": return nil
            default: self = .company(text)
            }
        }
    }

    public struct Model: Identifiable, Equatable, Sendable {
        public let id: String
        public let label: String
        public let efforts: [String]
        public let defaultEffort: String
        public let host: Host?
        public let preset: String?
    }

    public struct Provider: Identifiable, Equatable, Sendable {
        public let id: String
        public let label: String
        public let models: [Model]
        public let selectedModel: Model
        public let effort: String

        public var selection: Selection {
            Selection(provider: id, model: selectedModel.id, effort: effort, host: selectedModel.host)
        }
    }

    public struct Selection: Equatable, Sendable {
        public let provider: String
        public let model: String
        public let effort: String
        public let host: Host?
    }

    public struct Change: Equatable, Sendable {
        public enum Status: String, Sendable { case pending, applied, stale, failed }
        public let operationID: String
        public let status: Status
        public let selection: Selection
    }

    public let binding: Binding
    public let basis: String
    public let providers: [Provider]
    public let active: Provider?
    public let change: Change?
    /// There is a last change, but in a state this app does not know.
    let unreadChange: Bool

    /// Even an applied receipt may predate the effective route in this snapshot.
    public var current: Selection? { active?.selection }
    public var pending: Selection? { change?.status == .pending ? change?.selection : nil }

    /// Supply only the compact inner object and independently re-read the binding
    /// at delivery. An absent active row leaves the current selection unknown.
    public init?(_ data: Data, captured: Binding, current: Binding) {
        guard captured == current, captured.validIdentity,
              Self.compact(data), let root = JSONValue.object(data),
              JSONValue.int(root["v"]) == 2, captured.matchesScope(root),
              let basis = root["basis"] as? String, Self.hex(basis),
              let rows = root["providers"] as? [Object], rows.count <= 32 else { return nil }

        var providers: [Provider] = []
        var total = 0
        for row in rows {
            guard let provider = Self.provider(row), !providers.contains(where: { $0.id == provider.id }) else { return nil }
            total += provider.models.count
            guard total <= 128 else { return nil }
            providers.append(provider)
        }
        if let value = root["active"] {
            guard let name = value as? String,
                  let active = providers.first(where: { $0.id.utf8.elementsEqual(name.utf8) }) else { return nil }
            self.active = active
        } else {
            active = nil
        }
        if let value = root["change"] {
            guard let row = value as? Object, let word = JSONValue.string(row["status"]) else { return nil }
            // A status this app does not know says nothing about the choice.
            let status = Change.Status(rawValue: word)
            let read = status.flatMap { Self.change(row, $0) }
            guard status == nil || read != nil else { return nil }
            change = read
            unreadChange = read == nil
        } else {
            change = nil
            unreadChange = false
        }
        self.binding = captured
        self.basis = basis
        self.providers = providers
    }

    /// What became of a pick made on the page that showed `earlier`. Briglia
    /// answers no read while it works on one, and it names the last one that it
    /// applied or keeps waiting. Nil: another change came after it, or its state is new here.
    func outcome(of operation: UUID, since earlier: AssistantPickerSnapshot) -> AssistantPickerChoice.Outcome? {
        guard let last = change, last.operationID == operation.uuidString else {
            return change == earlier.change && !unreadChange && !earlier.unreadChange ? .notChanged : nil
        }
        switch last.status {
        case .applied: return .receipt(.applied)
        case .pending: return .receipt(.pending)
        case .failed, .stale: return current == last.selection ? .receipt(.applied) : .notChanged
        }
    }

    private typealias Object = [String: Any]

    private static func hex(_ text: String) -> Bool { JSONValue.matches(text, "^[0-9a-f]{64}$") }
    private static func token(_ text: String) -> Bool { JSONValue.matches(text, "^[A-Za-z0-9._-]{1,64}$") }
    // The CLI names its providers and levels. One that is new here works by its own word.
    private static func providerID(_ text: String) -> Bool { JSONValue.matches(text, "^(server:)?[A-Za-z0-9._-]{1,64}$") }
    private static func level(_ text: String) -> Bool { JSONValue.matches(text, "^[a-z0-9_-]{1,32}$") }

    private static func modelID(_ text: String) -> Bool {
        (1...300).contains(text.utf8.count) && text.utf8.allSatisfy { (33...126).contains($0) }
            && !text.contains("://") && !text.contains("?") && !text.contains("#")
    }

    private static func display(_ text: String, max: Int) -> Bool {
        (1...max).contains(text.utf8.count) && text.trimmingCharacters(in: .whitespacesAndNewlines) == text
            && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }

    private static func provider(_ row: Object) -> Provider? {
        guard let id = row["id"] as? String, providerID(id),
              let label = row["label"] as? String, display(label, max: 128),
              let selected = row["model"] as? String, let effort = row["effort"] as? String,
              let options = row["models"] as? [Object], (1...64).contains(options.count) else { return nil }
        let models = options.compactMap { model($0, openRouter: id == "openrouter") }
        guard models.count == options.count, Set(models.map(\.id)).count == models.count,
              let choice = models.first(where: { $0.id.utf8.elementsEqual(selected.utf8) }),
              choice.efforts.contains(effort) else { return nil }
        return Provider(id: id, label: label, models: models, selectedModel: choice, effort: effort)
    }

    private static func model(_ row: Object, openRouter: Bool) -> Model? {
        let host = Host(row["host"])
        guard let id = row["id"] as? String, modelID(id),
              let label = row["label"] as? String, display(label, max: 256),
              let levels = row["efforts"] as? [String], levels.count <= 16,
              Set(levels).count == levels.count, levels.allSatisfy(level),
              let fallback = row["default_effort"] as? String, levels.contains(fallback),
              (openRouter ? host != nil : row["host"] == nil) else { return nil }
        if let preset = row["preset"] {
            guard openRouter, case .company(_)? = Host(preset) else { return nil }
        } else if host == .preset { return nil }
        return Model(id: id, label: label, efforts: levels, defaultEffort: fallback,
                     host: host, preset: row["preset"] as? String)
    }

    // A requested selection can outlive its listing or refer to a manually
    // entered model. Validate its shape independently of the current menu.
    private static func change(_ row: Object, _ status: Change.Status) -> Change? {
        guard let operation = row["op_id"] as? String, token(operation),
              let choice = row["selection"] as? Object,
              let provider = choice["provider"] as? String, providerID(provider),
              let model = choice["model"] as? String, modelID(model),
              let effort = choice["effort"] as? String, level(effort) else { return nil }
        let host = Host(choice["host"])
        guard (provider == "openrouter") == (choice["host"] != nil), choice["host"] == nil || host != nil else { return nil }
        return Change(operationID: operation, status: status,
                      selection: Selection(provider: provider, model: model, effort: effort, host: host))
    }

    // JSONValue checks UTF-8, duplicate names (including escapes) and integer
    // syntax. Bound nesting before Foundation and exclude its trailing commas.
    static func compact(_ data: Data) -> Bool {
        guard data.count <= 20_000 else { return false }
        var depth = 0, quoted = false, escaped = false, comma = false
        for byte in data {
            guard byte >= 0x20 else { return false }
            if quoted {
                if escaped { escaped = false }
                else if byte == 0x5c { escaped = true }
                else if byte == 0x22 { quoted = false }
                continue
            }
            switch byte {
            case 0x20: return false
            case 0x22: quoted = true
            case 0x7b, 0x5b:
                depth += 1
                if depth > 16 { return false }
            case 0x7d, 0x5d:
                guard !comma, depth > 0 else { return false }
                depth -= 1
            default: break
            }
            comma = byte == 0x2c
        }
        return !quoted && depth == 0
    }
}

extension AssistantPickerSnapshot {
    public struct HostQuery: Equatable, Sendable {
        public let binding: Binding
        public let basis: String
        public let model: String

        fileprivate init(snapshot: AssistantPickerSnapshot, model: String) {
            binding = snapshot.binding
            basis = snapshot.basis
            self.model = model
        }

        public var input: Data {
            // Only the printable ASCII model can contain quotes or backslashes.
            let escaped = model.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let row = binding.wireTarget
            return Data(#"{"v":2,"computer":"\#(binding.computerKey)","target":\#(row),"basis":"\#(basis)","model":"\#(escaped)"}"#.utf8)
        }

        fileprivate func matches(_ value: Any?) -> Bool {
            func same(_ field: Any?, _ expected: String) -> Bool {
                JSONValue.string(field)?.utf8.elementsEqual(expected.utf8) == true
            }
            guard let query = value as? Object, JSONValue.int(query["v"]) == 2,
                  binding.matchesScope(query) else { return false }
            return same(query["basis"], basis) && same(query["model"], model)
        }
    }

    public struct Hosts: Equatable, Sendable {
        public enum Failure: String, Sendable { case unavailable, timeout, stale, invalid }

        public struct Row: Equatable, Sendable {
            public let slug: String
            public let name: String
            public let degraded: Bool
        }

        public let query: HostQuery
        public let model: Model?
        public let rows: [Row]
        public let failure: Failure?

        fileprivate init?(_ data: Data, for query: HostQuery, saved: Model?) {
            guard AssistantPickerSnapshot.compact(data), let root = JSONValue.object(data),
                  query.matches(root["query"]) else { return nil }
            self.query = query
            if let value = root["failure"] {
                guard root["rows"] == nil, let word = JSONValue.string(value),
                      let failure = Failure(rawValue: word) else { return nil }
                self.failure = failure
                model = nil
                rows = []
                return
            }

            guard let metadata = root["model"] as? Object,
                  let model = AssistantPickerSnapshot.model(metadata, openRouter: true),
                  model.id == query.model, saved == nil || saved == model,
                  let records = root["rows"] as? [Object], records.count <= 40 else { return nil }
            var rows: [Row] = []
            var slugs = Set<String>()
            for record in records {
                guard case let .company(slug)? = Host(record["slug"]),
                      slugs.insert(slug).inserted, let name = JSONValue.string(record["name"]),
                      AssistantPickerSnapshot.display(name, max: 64),
                      let degraded = JSONValue.bool(record["degraded"]) else { return nil }
                rows.append(Row(slug: slug, name: name, degraded: degraded))
            }
            self.model = model
            self.rows = rows
            failure = nil
        }
    }

    private var openRouter: Provider? { providers.first { $0.id == "openrouter" } }

    /// A valid manual proposal can be absent from the saved menu.
    public func hostQuery(model: String) -> HostQuery? {
        guard openRouter != nil, Self.modelID(model) else { return nil }
        return HostQuery(snapshot: self, model: model)
    }

    /// Call on the latest snapshot with the independently refreshed binding and proposal.
    /// A rejected reply returns nil. A matching failure keeps its wire reason.
    public func hosts(_ data: Data, for query: HostQuery, current: Binding, proposedModel: String) -> Hosts? {
        guard current == binding, hostQuery(model: proposedModel) == query else { return nil }
        let saved = openRouter?.models.first { $0.id == query.model }
        return Hosts(data, for: query, saved: saved)
    }

    /// Checks the complete choice against this menu only. A write requires fresh authorization.
    public func accepts(_ choice: Selection, listing: Hosts? = nil) -> Bool {
        guard let provider = providers.first(where: { $0.id.utf8.elementsEqual(choice.provider.utf8) }),
              (provider.id == "openrouter") == (choice.host != nil) else { return false }
        let saved = provider.models.first { $0.id.utf8.elementsEqual(choice.model.utf8) }
        if let listing {
            guard provider.id == "openrouter", hostQuery(model: choice.model) == listing.query,
                  listing.failure == nil, saved == nil || saved == listing.model else { return false }
        }
        guard let model = saved ?? listing?.model, model.efforts.contains(choice.effort) else { return false }
        switch choice.host {
        case nil, .automatic: return true
        case .preset: return model.preset != nil
        case .remembered: return model.host == .remembered
        case .company(let slug):
            return model.host == choice.host || listing?.rows.contains(where: { $0.slug == slug }) == true
        }
    }
}
