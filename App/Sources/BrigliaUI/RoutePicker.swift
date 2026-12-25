import Foundation
import HostKit

/// The nonsecret, ordered choices of one setup-api status reply.
struct RoutePicker: Equatable, Sendable {
    struct Choice: Equatable, Sendable {
        let provider: String
        let model: String
        let effort: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.provider.utf8.elementsEqual(rhs.provider.utf8) && lhs.model.utf8.elementsEqual(rhs.model.utf8) &&
                lhs.effort.utf8.elementsEqual(rhs.effort.utf8)
        }
    }

    struct Provider: Equatable, Sendable, Identifiable {
        let id: String
        let name: String
        // The effective runtime tuple when active, otherwise the CLI's
        // normalized saved choice. Never substitute the Settings profile.
        let saved: Choice
        let models: [Model]
    }

    struct Model: Equatable, Sendable, Identifiable {
        let id: String
        let label: String
        let efforts: [String]
        let defaultEffort: String
    }

    let basis: String
    let providers: [Provider]
    let current: Choice?

    // Foundation collapses repeated member names before the picker sees
    // them. In valid JSON each colon outside a string contributes exactly
    // one dictionary entry, even for escaped spellings of the same key.
    // Ordinary status can contain noninteger numbers.
    static func decodeReply(_ data: Data, selector: Bool = false) -> [String: Any]? {
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        guard selector || object["route_picker"] != nil || object["settings_pending"] != nil
                || object["siwc_account_v1"] != nil else { return object }
        func members(_ value: Any) -> Int {
            if let map = value as? [String: Any] { return map.values.reduce(map.count) { $0 + members($1) } }
            if let list = value as? [Any] { return list.reduce(0) { $0 + members($1) } }
            return 0
        }
        var quoted = false, escaped = false, count = 0
        for byte in data {
            if escaped { escaped = false }
            else if byte == 0x5c { escaped = true }
            else if byte == 0x22 { quoted.toggle() }
            else if !quoted && byte == 0x3a { count += 1 }
        }
        if count != members(object) {
            if selector { return nil }
            // An ambiguity confined to the picker must not hide an ordinary
            // waiting ticket. Check the root and pending subtree separately.
            if let pending = object["settings_pending"],
               !uniquePending(data, rootCount: object.count, nestedCount: members(pending)) {
                object.removeValue(forKey: "settings_pending")
            }
            object.removeValue(forKey: "route_picker")
            // Never opt into account switching from ambiguous setup evidence.
            object.removeValue(forKey: "siwc_account_v1")
        }
        return object
    }

    // Called only for already parsed JSON with a duplicate somewhere.
    // Compare the counts before and after Foundation collapsed the names.
    private static func uniquePending(_ data: Data, rootCount: Int, nestedCount: Int) -> Bool {
        var depth = 0, root = 0, nested = 0
        var start: Data.Index?
        var escaped = false, inPending = false
        var key: Data?
        for i in data.indices {
            let byte = data[i]
            if let opening = start {
                if escaped { escaped = false }
                else if byte == 0x5c { escaped = true }
                else if byte == 0x22 {
                    if depth == 1 { key = data[opening...i] }
                    start = nil
                }
                continue
            }
            switch byte {
            case 0x22: start = i
            case 0x7b, 0x5b: depth += 1
            case 0x7d, 0x5d: depth -= 1
            case 0x3a where depth == 1:
                guard let key, let name = (try? JSONSerialization.jsonObject(with: key, options: .fragmentsAllowed)) as? String
                else { return false }
                root += 1
                inPending = name == "settings_pending"
            case 0x3a where inPending: nested += 1
            default: break
            }
        }
        return root == rootCount && nested == nestedCount
    }

    // Keep opaque values exactly as supplied. Reject ambiguous identities, partial
    // lists and contradictions instead of repairing the snapshot on the Mac.
    static func parse(_ json: [String: Any], status: ProviderStatus) -> RoutePicker? {
        typealias Object = [String: Any]
        func valid(_ text: String) -> Bool {
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                text.rangeOfCharacter(from: .controlCharacters) == nil && !text.contains("://")
        }
        func agrees(_ ordinary: Any?, _ effective: String, _ echoed: Any?) -> Bool {
            guard let ordinary else { return echoed == nil }
            guard let value = ordinary as? String else { return false }
            if value.isEmpty || value.utf8.elementsEqual(effective.utf8) { return echoed == nil }
            guard valid(value), let echo = echoed as? String else { return false }
            return value.utf8.elementsEqual(echo.utf8)
        }
        guard JSONValue.bool(json["ok"]) == true, !status.serversDamaged,
              let configuration = json["providers"] as? Object,
              let profiles = configuration["profiles"] as? Object,
              Set(status.rows.map(\.id)).count == status.rows.count,
              let pending = json["settings_pending"] as? [Object],
              case .list(let waiting) = status.pending, pending.count == waiting.count,
              pending.allSatisfy({ ["waiting", "applying"].contains($0["state"] as? String ?? "") }),
              waiting.allSatisfy({ valid($0.ticket) }), Set(waiting.map(\.ticket)).count == waiting.count,
              let picker = json["route_picker"] as? Object,
              let basis = picker["basis"] as? String, basis.utf8.count == 64,
              basis.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let list = picker["providers"] as? [Object] else { return nil }

        let active = picker["active"] as? String
        let inUse = status.rows.filter(\.inUse)
        guard picker["active"] == nil || active != nil, inUse.count <= 1,
              configuration["active"] == nil || status.active.map(valid) == true else { return nil }
        if let active {
            guard inUse.first?.id.utf8.elementsEqual(active.utf8) == true else { return nil }
        }
        var providers: [Provider] = []
        var ids = Set<String>()
        for item in list {
            guard let id = item["id"] as? String, valid(id), ids.insert(id).inserted else { return nil }
            // A kind of provider this app does not know has no row to compare with. It is not offered.
            if !id.hasPrefix("server:"), !["openrouter", "chatgpt", "openai", "opencode", "custom", "local"].contains(id) { continue }
            guard let row = status.rows.first(where: { $0.id.utf8.elementsEqual(id.utf8) }),
                  let model = item["model"] as? String, let effort = item["effort"] as? String,
                  let choices = item["models"] as? [Object] else { return nil }
            let name: String
            let ordinary: Object
            // A server has a stable row identity, independent of the
            // custom/local profile that happens to be active.
            if case .server(let key?) = row.kind {
                guard valid(key), let servers = configuration["servers"] as? [Object],
                      let server = servers.first(where: { $0["id"] as? String == key }),
                      server["active"] == nil || JSONValue.bool(server["active"]) != nil else { return nil }
                ordinary = server
            } else {
                guard let profile = profiles[id] as? Object, JSONValue.bool(profile["configured"]) == true else { return nil }
                ordinary = profile
            }
            guard agrees(ordinary["model"], model, item["profile_model"]),
                  agrees(ordinary["effort"], effort, item["profile_effort"]) else { return nil }
            switch row.kind {
            case .openrouter: name = "OpenRouter"
            case .chatgpt: name = "ChatGPT"
            case .openai: name = "OpenAI"
            case .opencode: name = "OpenCode"
            case .server(_?):
                name = row.name.flatMap { valid($0) ? $0 : nil } ?? id
            case .server(nil): return nil
            }
            var models: [Model] = []
            var modelIDs = Set<String>()
            for option in choices {
                guard let key = option["id"] as? String, valid(key), modelIDs.insert(key).inserted,
                      let label = option["label"] as? String, valid(label),
                      let efforts = option["efforts"] as? [String], efforts.allSatisfy(valid),
                      Set(efforts).count == efforts.count, let fallback = option["default_effort"] as? String,
                      efforts.contains(where: { $0.utf8.elementsEqual(fallback.utf8) }) else { return nil }
                models.append(Model(id: key, label: label, efforts: efforts, defaultEffort: fallback))
            }
            guard let saved = models.first(where: { $0.id.utf8.elementsEqual(model.utf8) }),
                  saved.efforts.contains(where: { $0.utf8.elementsEqual(effort.utf8) }) else { return nil }
            providers.append(Provider(id: id, name: name, saved: Choice(provider: id, model: model, effort: effort), models: models))
        }
        let current = active.flatMap { id in providers.first { $0.id.utf8.elementsEqual(id.utf8) }?.saved }
        if active != nil {
            guard current != nil else { return nil }
        } else if let id = inUse.first?.id, ids.contains(id) {
            // Omission is intentional only for an ineligible active route.
            return nil
        }
        return RoutePicker(basis: basis, providers: providers, current: current)
    }
}

/// A draft belongs to just one snapshot. An absent active provider requires
/// an explicit choice, even when only one provider is available.
struct RouteDraft: Equatable {
    let picker: RoutePicker
    private(set) var choice: RoutePicker.Choice?

    init(_ picker: RoutePicker) {
        self.picker = picker
        choice = picker.current
    }

    var provider: RoutePicker.Provider? { picker.providers.first { $0.id == choice?.provider } }
    var model: RoutePicker.Model? { provider?.models.first { $0.id == choice?.model } }

    enum Field: Hashable { case provider, model, effort }

    mutating func select(_ field: Field, id: String) {
        switch field {
        case .provider:
            guard id != choice?.provider, let next = picker.providers.first(where: { $0.id == id }) else { return }
            choice = next.saved
        case .model:
            guard let provider, let choice, let next = provider.models.first(where: { $0.id == id }) else { return }
            let effort = next.efforts.first { $0.utf8.elementsEqual(choice.effort.utf8) } ?? next.defaultEffort
            self.choice = .init(provider: provider.id, model: next.id, effort: effort)
        case .effort:
            guard let choice, let effort = model?.efforts.first(where: { $0 == id }) else { return }
            self.choice = .init(provider: choice.provider, model: choice.model, effort: effort)
        }
    }

    var change: [String: Any]? {
        guard let choice, choice != picker.current, model?.efforts.contains(choice.effort) == true else { return nil }
        return ["accept_pending": true, "route_picker": ["basis": picker.basis, "provider": choice.provider,
                                                       "model": choice.model, "effort": choice.effort]]
    }
}
