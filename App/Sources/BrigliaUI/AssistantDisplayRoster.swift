import Foundation
import HostKit

/// A presentation observation only. No member establishes a link, permission,
/// picker target or removal. Never use the revision as a basis for a write.
struct AssistantDisplayRoster: Sendable {
    static let arguments = ["setup-api", "assistant-roster"]
    static let maxBytes = 16_384

    struct Member: Sendable {
        let id: String
        let generation: String
        let character: AssistantCharacter
        let name: String
        /// The model it uses and how hard that thinks. nil when the CLI could not say.
        let ai: String?
        let effort: String?

        func isSame(as other: Self) -> Bool {
            id == other.id && generation == other.generation && character == other.character
                && name.utf8.elementsEqual(other.name.utf8)
        }

        func provider(_ l: L) -> String {
            guard let ai else { return "" }
            guard let effort, effort != "default", effort != "none" else { return ai }
            return ai + " · " + l.effort(effort)
        }
    }

    let members: [Member]
    let revision: Int

    static func validPin(_ value: String) -> Bool {
        value.utf8.count == 40 && UpdateProducts.isCDHash(value)
    }

    /// A newer CLI can say more than this app reads: only what is needed here can refuse the list.
    init?(line: Data, expectedCDHash: String) {
        guard Self.validPin(expectedCDHash), line.count <= Self.maxBytes, line.last == 0x0a,
              let reply = JSONShape.hostObject(line),
              JSONValue.bool(reply["ok"]) == true, OwnerActivity.count(reply["schema"]) == 1,
              let revision = OwnerActivity.count(reply["revision"]), (1...9_007_199_254_740_991).contains(revision),
              JSONValue.string(reply["responder_cdhash"])?.utf8.elementsEqual(expectedCDHash.utf8) == true,
              let rows = reply["members"] as? [[String: Any]],
              (1...AssistantGridSnapshot.capacity).contains(rows.count) else { return nil }

        var ids: Set<String> = ["all", "shared", "profiles"]
        var generations = Set<String>()
        var names: Set<String> = ["confirm"]
        var members: [Member] = []
        for row in rows {
            guard let id = JSONValue.string(row["id"]), JSONValue.matches(id, "^[a-z0-9][a-z0-9-]{0,23}$"),
                  ids.insert(id).inserted, members.isEmpty == (id == "default"),
                  let generation = JSONValue.string(row["generation"]), generation.utf8.count == 36,
                  UUID(uuidString: generation)?.uuidString.lowercased() == generation,
                  generations.insert(generation).inserted,
                  let encoded = JSONValue.string(row["name_b64"]),
                  let bytes = Data(base64Encoded: encoded), (1...1024).contains(bytes.count),
                  bytes.base64EncodedString() == encoded,
                  let name = String(data: bytes, encoding: .utf8), name.utf8.elementsEqual(bytes),
                  name.count <= 40, name.trimmingCharacters(in: .whitespacesAndNewlines) == name,
                  !name.unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                  }), names.insert(name.lowercased()).inserted else { return nil }
            members.append(Member(id: id, generation: generation,
                                  character: .named(JSONValue.string(row["character"])), name: name,
                                  ai: Self.ai(JSONValue.string(row["ai_b64"])), effort: JSONValue.string(row["effort"])))
        }
        self.members = members
        self.revision = revision
    }

    /// Only a label. One that cannot be shown leaves the list as it is.
    private static func ai(_ encoded: String?) -> String? {
        guard let bytes = encoded.flatMap({ Data(base64Encoded: $0) }), (1...200).contains(bytes.count),
              let label = String(data: bytes, encoding: .utf8),
              !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !label.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
              }) else { return nil }
        return label
    }

    private func follows(_ previous: Self) -> Bool {
        // An assistant's AI can change without a new revision. Nothing else can.
        if revision == previous.revision {
            return members.count == previous.members.count
                && zip(members, previous.members).allSatisfy { $0.isSame(as: $1) }
        }
        // A shorter or substituted list cannot prove that a member went away.
        return revision > previous.revision && previous.members.allSatisfy { old in
            members.contains { $0.id == old.id && $0.generation == old.generation }
        }
    }

    /// The capture source must independently verify the running child at the
    /// adopted file and supply its actual invocation. Pass nil on any failure.
    struct Capture: Sendable {
        let executable: String
        let processCDHash: String
        let profileID: String
        let arguments: [String]
        let input: Data?
        let status: Int32
        let output: Data
    }

    /// Discovery starts with only the local adoption and code identity.
    /// Only a checked discover reply may supply the missing display scope.
    enum Scope: Sendable {
        case adopted
        case explicit(String)
        case discovered(AssistantDisplayDiscovery)

        func matches(_ other: Self) -> Bool {
            switch (self, other) {
            case (.adopted, .adopted): return true
            case let (.explicit(a), .explicit(b)): return a.utf8.elementsEqual(b.utf8)
            case let (.discovered(a), .discovered(b)):
                return a.mainGeneration.utf8.elementsEqual(b.mainGeneration.utf8)
            default: return false
            }
        }
    }

    /// Re-read independently at completion, never from the roster or updater.
    struct Evidence: Sendable {
        let adoption: Snapshot.AdoptionFacts
        let scope: Scope
        let installedCDHash: String

        init(adoption: Snapshot.AdoptionFacts, scope: Scope, installedCDHash: String) {
            self.adoption = adoption
            self.scope = scope
            self.installedCDHash = installedCDHash
        }

        init(adoption: Snapshot.AdoptionFacts, installationID: String, installedCDHash: String) {
            self.init(adoption: adoption, scope: .explicit(installationID), installedCDHash: installedCDHash)
        }

        func matches(_ expected: Self) -> Bool {
            adoption == expected.adoption &&
                adoption.executable.utf8.elementsEqual(expected.adoption.executable.utf8) &&
                adoption.dataRoot.utf8.elementsEqual(expected.adoption.dataRoot.utf8) &&
                scope.matches(expected.scope) &&
                installedCDHash.utf8.elementsEqual(expected.installedCDHash.utf8)
        }
    }

    typealias Completion = @MainActor (Capture?, Evidence?) -> Bool

    enum Observation {
        case unavailable
        case revoke
        case display(AssistantGridInput)
    }

    struct Binding {
        let pin: Evidence
        private let installationID: String
        private let computer: String
        private var previous: AssistantDisplayRoster?

        init?(adoption: Snapshot.AdoptionFacts, adoptedExecutable: String, expectedCDHash: String,
              installationID: String, computer: String) {
            self.init(pin: Evidence(adoption: adoption, installationID: installationID, installedCDHash: expectedCDHash),
                      adoptedExecutable: adoptedExecutable, computer: computer)
        }

        init?(pin: Evidence, adoptedExecutable: String, computer: String) {
            let installationID: String
            switch pin.scope {
            case .adopted: return nil
            case .explicit(let id): installationID = id
            case .discovered(let discovery): installationID = discovery.mainGeneration
            }
            guard adoptedExecutable.utf8.elementsEqual(pin.adoption.executable.utf8),
                  adoptedExecutable.hasPrefix("/"), !adoptedExecutable.hasSuffix("/"),
                  !adoptedExecutable.utf8.contains(0),
                  !adoptedExecutable.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
                  AssistantDisplayRoster.validPin(pin.installedCDHash),
                  !installationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !computer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            self.pin = pin
            self.installationID = installationID
            self.computer = computer
        }

        mutating func observe(_ capture: Capture?, current: Evidence?, l: L) -> Observation {
            guard let current, current.matches(pin),
                  let capture, capture.status == 0, capture.profileID == "default", capture.input == nil,
                  capture.arguments.elementsEqual(AssistantDisplayRoster.arguments,
                                                  by: { $0.utf8.elementsEqual($1.utf8) }),
                  capture.executable.utf8.elementsEqual(pin.adoption.executable.utf8),
                  capture.processCDHash.utf8.elementsEqual(pin.installedCDHash.utf8),
                  let roster = AssistantDisplayRoster(line: capture.output, expectedCDHash: pin.installedCDHash)
            else { return .unavailable }
            if case .discovered = pin.scope {
                // Check even a stale revision before considering continuity.
                guard let main = roster.members.first, main.generation.utf8.elementsEqual(installationID.utf8)
                else { return .revoke }
                if roster.members.count == 1, let previous, previous.members.count > 1 { return .revoke }
            }
            guard previous.map({ roster.follows($0) }) ?? true else { return .unavailable }
            previous = roster
            guard roster.members.count > 1 else { return .unavailable }
            let rows = roster.members.map { member in
                AssistantGridSnapshot.Row(
                    id: AssistantTarget(installationID: installationID, profileID: member.id, generation: member.generation),
                    name: member.name, character: member.character, provider: member.provider(l),
                    state: .unavailable, canChooseProvider: false, canOpenSettings: false, canRetry: false)
            }
            guard let grid = AssistantGridSnapshot(computer: computer, rows: rows, canCreate: false,
                                                   canManagePhones: false) else { return .unavailable }
            return .display(AssistantGridInput(displayOnly: grid, rosterRevision: roster.revision))
        }
    }
}
