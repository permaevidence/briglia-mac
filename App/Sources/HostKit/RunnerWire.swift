import Foundation
import StarterCore

/// Only version one has defined semantics here. A fresh installation can
/// positively report no extras without having created a registry yet.
public struct RunnerFacts: Codable, Equatable, Sendable {
    public let api: Int
    public let mainGeneration: String?
    public let hasExtras: Bool?

    static func decode(_ o: [String: Any]) -> Self? {
        guard OwnerActivity.count(o["runner_api"]) == 1 else { return nil }
        let extras = Tri.bool(o["has_extras"])
        let main = o["main_generation"] as? String
        guard o["has_extras"] == nil || extras != nil,
              o["main_generation"] == nil || RunnerAction.uuid(main) else { return nil }
        switch Tri.bool(o["registry"]) {
        case .some(true):
            guard main != nil || extras == nil else { return nil }
        case .some(false):
            guard main == nil, extras != true else { return nil }
        case nil:
            guard main == nil, extras == nil else { return nil }
        }
        return Self(api: 1, mainGeneration: main, hasExtras: extras)
    }

    /// Briglia's own runner, started from Terminal, says so. It ends when it is asked to. `supervisor` can say
    /// anything beside it: a newer Briglia reports false, because app 0.1.5 gives up On and Off on true.
    static func inTerminal(_ o: [String: Any]) -> Bool {
        Tri.bool(o["own_runner"]) == true
    }

    static func supervisor(_ o: [String: Any]) -> Bool? {
        inTerminal(o) ? false : Tri.bool(o["supervisor"])
    }
}

/// Starter-only. No owner, raw command or response crosses XPC.
enum RunnerAction: Equatable, Sendable {
    case status(instance: String? = nil)
    case start
    case stop(instance: String)
    case drain
    case retry(instance: String, profile: String, generation: String)

    var verb: String {
        switch self {
        case .status: return "status"
        case .start: return "start"
        case .stop: return "stop"
        case .drain: return "drain"
        case .retry: return "retry"
        }
    }

    var instance: String? {
        switch self {
        case .status(let id): return id
        case .stop(let id), .retry(let id, _, _): return id
        case .start, .drain: return nil
        }
    }

    static func id(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func uuid(_ value: String?) -> Bool {
        guard let value, value.utf8.count == 36, let parsed = UUID(uuidString: value) else { return false }
        return parsed.uuidString.lowercased() == value.lowercased()
    }

    static func extra(_ profile: String) -> Bool {
        !["default", "all", "shared", "profiles"].contains(profile)
            && JSONValue.matches(profile, #"^[a-z0-9][a-z0-9-]{0,23}\z"#)
    }

    func valid(for intent: Intent, main: String) -> Bool {
        guard intent.schema == 1, intent.counter > 0, Self.uuid(main),
              instance.map(Self.id) != false else { return false }
        switch self {
        case .status: return true
        case .start: return intent.desired == .running
        case .stop, .drain: return intent.desired == .stopped
        case .retry(_, let profile, let generation):
            return intent.desired == .running && Self.extra(profile) && Self.uuid(generation)
                && generation.lowercased() != main.lowercased()
        }
    }
}

struct RunnerRow: Equatable, Sendable {
    enum State: String, Sendable {
        case starting, running, waiting, parked, stopped, elsewhere, disabled, stopping, unknown
    }
    let profile: String
    let generation: String
    let enabled: Bool
    let state: State
    let instance: String?
}

enum RunnerReply: Equatable, Sendable {
    enum Failure: String, Sendable { case invalid, stale, busy, unavailable, incomplete }

    case running(instance: String, children: [RunnerRow])
    case stopping(instance: String, children: [RunnerRow])
    case stopped([RunnerRow])
    case absent([RunnerRow])
    /// Briglia's own runner from Terminal looks after the assistants. `leaving`: an Off has told it to end them.
    case terminal(leaving: Bool)
    case foreign
    case unknown([RunnerRow])
    case refused(Failure)
    case unsupported
    case superseded
    case uncertain

    /// A shutdown conclusion concerns only the extras. The primary has
    /// separate lease and exit evidence.
    var confirmedDown: Bool {
        switch self {
        case .stopped, .absent: return true
        default: return false
        }
    }
}

/// Values pinned by the starter for one decision. The hash must be supplied
/// from the trusted installation, never learned from a request or its answer.
struct RunnerContext: Equatable, Sendable {
    let adoption: Adoption
    let mainGeneration: String
    let intent: Intent
    let cdhash: String
    var suspended: ProcessIdentity?
    var hasExtras: Bool?
    var supervisor: Bool?
    var owner: Owner?
    var ownership: String?
    // Local to a lifecycle decision. Legacy callers have no launch scope.
    var ordinaryVersion: String?

    var ordinary: Bool {
        ordinaryVersion?.isEmpty == false && hasExtras != nil &&
            supervisor != nil && ownership != nil
    }

    struct Owner: Equatable, Sendable {
        let instance: String
        let image: Int
        let generation: Int

        init?(_ owner: OwnerStatus) {
            guard let image = owner.image, let generation = owner.updates?.generation else { return nil }
            self.instance = owner.instanceID
            self.image = image
            self.generation = generation
        }

        static func reported(_ owner: OwnerStatus, now: Int) -> Bool {
            guard owner.updates?.managed == true, let at = owner.updates?.hostReportAt else { return false }
            return at <= now && now - at < 86_400
        }
    }
}

struct RunnerRequest: CustomStringConvertible, CustomDebugStringConvertible {
    let context: RunnerContext
    let action: RunnerAction
    let id: String
    private let owner: String

    var description: String { "RunnerRequest(\(action.verb))" }
    var debugDescription: String { description }

    init(context: RunnerContext, action: RunnerAction, id: String, owner: String) {
        self.context = context
        self.action = action
        self.id = id
        self.owner = owner
    }

    func owned(by value: String) -> Bool { owner == value }

    func input() -> Data? {
        guard action.valid(for: context.intent, main: context.mainGeneration), RunnerAction.id(id),
              RunnerAction.id(owner), id != owner, action.instance != owner else { return nil }
        var body: [String: Any] = [
            "v": 1, "action": action.verb, "request_id": id, "owner": owner,
            "main_generation": context.mainGeneration, "counter": context.intent.counter,
            "data_root": context.adoption.dataRoot
        ]
        body["instance"] = action.instance
        if case .retry(_, let profile, let generation) = action {
            body["profile"] = profile
            body["generation"] = generation
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
              data.count <= 16_384 else { return nil }
        return data
    }

    /// A good answer to this very request, for another list of assistants: that runner is not this one.
    func namesAnotherList(_ bytes: Data) -> Bool {
        guard bytes.count <= 16_384, let o = JSONShape.hostObject(bytes),
              o["responder_cdhash"] as? String == context.cdhash,
              OwnerActivity.count(o["v"]) == 1, o["request_id"] as? String == id, Tri.bool(o["ok"]) == true,
              let main = o["main_generation"] as? String, RunnerAction.uuid(main) else { return false }
        return main != context.mainGeneration
    }

    /// The CLI reserves exit 64 for transport errors. A barrier can exit
    /// 75 even after writing an answer. Neither confirms a mutation.
    func decode(_ bytes: Data, exit: Int32, supervisor: Bool?, hasExtras: Bool?, primary: String? = nil) -> RunnerReply {
        guard exit == 0, bytes.count <= 16_384, let o = JSONShape.hostObject(bytes),
              o["responder_cdhash"] as? String == context.cdhash,
              OwnerActivity.count(o["v"]) == 1, o["request_id"] as? String == id,
              let ok = Tri.bool(o["ok"]) else { return .uncertain }
        if !ok {
            guard let code = o["code"] as? String, let failure = RunnerReply.Failure(rawValue: code) else { return .uncertain }
            return .refused(failure)
        }
        guard o["code"] == nil, o["main_generation"] as? String == context.mainGeneration,
              OwnerActivity.count(o["counter"]) == context.intent.counter,
              let state = o["state"] as? String, let children = o["children"] as? [[String: Any]],
              children.count <= 7 else { return .uncertain }

        var instances: Set<String> = [owner, id]
        if let primary { instances.insert(primary) }
        let active = state == "running" || state == "stopping"
        let instance = o["instance"] as? String
        if active {
            guard let instance, RunnerAction.id(instance), instances.insert(instance).inserted,
                  action.instance == nil || action.instance == instance else { return .uncertain }
        } else {
            guard o["instance"] == nil else { return .uncertain }
            if let expected = action.instance { instances.insert(expected) }
        }

        var rows = [RunnerRow]()
        var profiles = Set<String>()
        var generations: Set<String> = [context.mainGeneration.lowercased()]
        for child in children {
            guard let profile = child["profile"] as? String, RunnerAction.extra(profile),
                  profiles.insert(profile).inserted,
                  let generation = child["generation"] as? String, RunnerAction.uuid(generation),
                  generations.insert(generation.lowercased()).inserted,
                  let enabled = Tri.bool(child["enabled"]), let raw = child["state"] as? String else { return .uncertain }
            // A state this app does not know is one the CLI could not tell, never a failed answer.
            let status = RunnerRow.State(rawValue: raw) ?? .unknown
            var worker: String?
            if status == .running || status == .stopping {
                guard let id = child["instance"] as? String, RunnerAction.id(id), instances.insert(id).inserted
                else { return .uncertain }
                worker = id
            } else if child["instance"] != nil && status != .unknown { return .uncertain }
            guard !enabled || status != .disabled,
                  enabled || ![.parked, .waiting, .stopped].contains(status) else { return .uncertain }
            rows.append(RunnerRow(profile: profile, generation: generation, enabled: enabled, state: status, instance: worker))
        }

        switch action {
        case .stop: guard state == "stopped" else { return .uncertain }
        case .drain: guard ["stopped", "absent", "independent", "leaving"].contains(state) else { return .uncertain }
        case .start: guard active || ["foreign", "unknown", "independent", "leaving"].contains(state) else { return .uncertain }
        case .retry: guard active || state == "foreign" || state == "unknown" else { return .uncertain }
        case .status: guard state != "stopped" else { return .uncertain }
        }
        if state == "independent" || state == "leaving" {
            return rows.isEmpty ? .terminal(leaving: state == "leaving") : .uncertain
        }
        if state == "foreign" { return rows.isEmpty ? .foreign : .uncertain }
        if state == "unknown" {
            // Only vacancies with authenticated survivors carry rows.
            if rows.isEmpty { return .unknown([]) }
            guard supervisor == false, hasExtras == true,
                  rows.allSatisfy({ [.stopped, .disabled, .starting, .running, .stopping, .elsewhere].contains($0.state) }),
                  rows.contains(where: { [.starting, .running, .stopping].contains($0.state) })
            else { return .uncertain }
            return .unknown(rows)
        }
        guard hasExtras == !rows.isEmpty else { return .uncertain }
        if active, let instance {
            guard supervisor == true else { return .uncertain }
            if case .retry(_, let name, let generation) = action {
                guard rows.contains(where: { $0.profile == name && $0.generation == generation && $0.enabled })
                else { return .uncertain }
            }
            return state == "running" ? .running(instance: instance, children: rows) : .stopping(instance: instance, children: rows)
        }
        // One that is open in a Terminal of its own is not the runner's, and stays.
        guard supervisor == false,
              rows.allSatisfy({ $0.state == .elsewhere || $0.state == ($0.enabled ? .stopped : .disabled) })
        else { return .uncertain }
        switch state {
        case "absent": return .absent(rows)
        case "stopped": return .stopped(rows)
        default: return .uncertain
        }
    }
}
