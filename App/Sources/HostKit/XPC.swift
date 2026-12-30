import CryptoKit
import Foundation
import StarterCore

// A malformed optional extension must not prevent decoding the owner or
// the rest of an older or newer starter's reply.
private extension KeyedDecodingContainer {
    func decodeIfPresent(_ type: AssistantDisplayActivity.Type, forKey key: Key) throws -> AssistantDisplayActivity? {
        try? decode(type, forKey: key)
    }
}

/// The starter's current view, as the app receives it (design §12). The app
/// computes the window from it; the starter never sends words.
public struct Snapshot: Codable, Equatable, Sendable {
    public struct Extras: Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable {
            case checking, running, stopping, down, incomplete, foreign, unavailable
            /// The assistants from Terminal finish their work. Then they go on here.
            case leaving
        }
        public struct Row: Codable, Equatable, Sendable {
            public let profile: String
            public let generation: String
            public let enabled: Bool
            public let state: String
            public let canRetry: Bool
            // Comparison only. Older starters omit it and retain display support.
            var workerDigest: String? = nil

            static func digest(profile: String, generation: String, instance: String, fingerprint: String) -> String {
                AdoptionDigest.of([profile, generation, instance, fingerprint].joined(separator: "\0"))
            }
        }
        public let state: State
        public let ownedSupervisor: Bool
        public let rows: [Row]
        /// Identifies a displayed observation. Never a runner instance or a credential.
        public let revision: String?
        /// With all of them off: when the last look that said so began, on the clock of `ownerObservedAt`.
        public var lookedAt: Double? = nil
    }

    public var extras: Extras?
    /// What became of the last "Try again" for one assistant, by the revision it was pressed on.
    public struct ExtraRetry: Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable { case checking, notSent, uncertain, delivered }
        public let revision: String
        public internal(set) var state: State
    }

    public var extraRetry: ExtraRetry?
    /// How often First could not be started beside the running others under this On. It is tried again.
    public var startTries: Int?
    public struct AdoptionFacts: Codable, Equatable, Sendable {
        /// Filled only on the starter's private update snapshot.
        var adoptionID: String?
        public var executable: String
        public var dataRoot: String
        public var hostedConsent: Bool
        public var hostedEstablished: Bool
        public var permissionsPassed: String?
        /// Previous decision while the readable "full" still needs a directory flush.
        public var unconfirmedPromotionFrom: String?
        public var cliVersion: String?
        public init(executable: String, dataRoot: String, hostedConsent: Bool, hostedEstablished: Bool, permissionsPassed: String?, cliVersion: String?) {
            self.executable = executable; self.dataRoot = dataRoot; self.hostedConsent = hostedConsent
            self.hostedEstablished = hostedEstablished; self.permissionsPassed = permissionsPassed; self.cliVersion = cliVersion
        }
    }
    public struct Pending: Codable, Equatable, Sendable {
        public var id: String
        public var kind: String
        public var phase: String
        public var whenIdle: Bool
        public var cancelling: Bool
        public var decision: String?
        /// Seconds the current attempt has been without an answer (0 when decided or not sent).
        public var unanswered: Int
        public var targetOwned: Bool?
        /// A pairing start: the app's first heartbeat arrived, and the child's phone ids before its first code were
        /// taken. Only then may the window ask the child for a code (Beta B design §6.1 items 1 and 4).
        public var acknowledged: Bool = false
        public var baselineTaken: Bool = false
        /// A hand-over to the next build that gets no answer from the engine for a minute, or can't even ask it. "Busy" is one.
        var stuckHandover: Bool { kind == "switch" && decision != QuitDecision.busy.rawValue && unanswered >= 60 }
        public init(id: String, kind: String, phase: String, whenIdle: Bool = false, cancelling: Bool = false, decision: String? = nil,
                    unanswered: Int = 0, targetOwned: Bool? = nil, acknowledged: Bool = false, baselineTaken: Bool = false) {
            self.id = id; self.kind = kind; self.phase = phase; self.whenIdle = whenIdle; self.cancelling = cancelling
            self.decision = decision; self.unanswered = unanswered; self.targetOwned = targetOwned
            self.acknowledged = acknowledged; self.baselineTaken = baselineTaken
        }
    }
    /// The last operation a pass ended, and the state it ended in. The window's question or
    /// message about a refusal is about this operation, not about whatever the view says later.
    public struct Outcome: Codable, Equatable, Sendable {
        public var id: String
        public var kind: String
        public var whenIdle: Bool
        public var targetOwned: Bool?
        public var targetInstance: String?
        public var condition: String?
        public var view: String
        public var detail: String?
        public var at: Int
        public init(id: String, kind: String, whenIdle: Bool = false, targetOwned: Bool? = nil, targetInstance: String? = nil,
                    condition: String? = nil, view: String, detail: String? = nil, at: Int) {
            self.id = id; self.kind = kind; self.whenIdle = whenIdle; self.targetOwned = targetOwned
            self.targetInstance = targetInstance; self.condition = condition; self.view = view; self.detail = detail; self.at = at
        }
    }
    public struct Launch: Codable, Equatable, Sendable {
        public var phase: String
        public var purpose: String
        public var hold: String?
        public var crashes: Int
        /// With `not_ready`: it had answered before, so it did start.
        public var answered: Bool?
        public init(phase: String, purpose: String = "ordinary", hold: String? = nil, crashes: Int = 0, answered: Bool? = nil) {
            self.phase = phase; self.purpose = purpose; self.hold = hold; self.crashes = crashes; self.answered = answered
        }
    }

    public var build: String
    public var at: Int
    /// The window state the last pass ended with, and its detail.
    public var view: String
    public var viewDetail: String?
    public var recordsReadable: Bool
    public var adoption: AdoptionFacts?
    public var desired: String?
    public var intentCounter: Int?
    public var launch: Launch?
    public var pending: Pending?
    /// Who answers `host_status` now.
    public var owner: OwnerStatus?
    /// Driver.monotonicSeconds() at the start of this pass's host_status read.
    /// Reading the published snapshot again leaves this timestamp unchanged.
    public var ownerObservedAt: Double?
    var displayActivity: AssistantDisplayActivity?
    /// What the first assistant says of the others while a restart or an update waits. Nothing is checked about them
    /// then: this is for the window's words only, and nothing may be decided on it.
    public internal(set) var waitingActivity: AssistantDisplayActivity?

    /// Presentation only. Recheck at use, then compare the entire ordered
    /// list, main generation and revision with the independently read roster.
    public func displayActivity(at now: Double) -> AssistantDisplayActivity? {
        guard let displayActivity, let starter, !starter.isEmpty, let pass, pass > 0, begun == pass,
              displayActivity.matches(self, now: now) else { return nil }
        return displayActivity
    }
    /// The one that answers is the starter's own child.
    public var ownerIsOwnChild: Bool
    /// The lifecycle flag includes inherited launches. Management also requires actual parentage.
    public var ownerParentedHere: Bool?
    public var updates: OwnerUpdates? { owner?.updates }
    public var engineSubmissionID: String?
    public var lastGeneration: Int?
    public var installationID: String?
    public var engineSubmissionRefused: Bool?
    public var failedEngineCheck: EngineCheckBoundary?
    public var engineCheckUnreadable: Bool?
    var updateSettlement: UpdateSettlement?
    public var settledUpdate: OwnerUpdates.Intent? {
        guard let result = updateSettlement, result.executable == adoption?.executable,
              result.dataRoot == adoption?.dataRoot, result.generation == updates?.generation,
              result.intent.outcome != nil else { return nil }
        return result.intent
    }
    public var appStepInProgress: OwnerUpdates.Wanted?
    /// A pass with no adoption observes no owner or lease. Confirm
    /// absence separately, on both reads of the adoption record.
    public var adoptionAbsent: Bool?
    public var leaseHeld: Bool
    public var leaseLabel: String?
    /// The stored facts, as last read while nothing answered.
    public var stored: Discovered?
    /// When the starter read these facts. Passes that reuse the discovery share this value.
    public var storedAt: Date?
    public var toolFolders: ToolFolders?
    public var toolFoldersChanged: Bool
    public var sweepNotExamined: Int
    public var lastError: String?
    public var shuttingDown: Bool
    public var outcome: Outcome?
    /// The lease could not be looked at: neither "held" nor "free" is known.
    public var leaseNotKnown: Bool = false
    /// Something answers on the socket and does not know `host_status`: a Briglia too old to manage.
    public var ownerOutdated: Bool = false
    /// The starter process this came from. A new starter numbers its passes from 1 again.
    public var starter: String?
    /// The pass whose observation this is: its number among the passes this starter began. Passes are numbered as
    /// their observation begins, so a higher number began later, whatever any clock says.
    public var pass: Int?
    /// How many passes this starter had begun when it read this snapshot out for a reply. A pass with a higher number
    /// began after that reply was made.
    public var begun: Int?
    /// The pass looked at the owner and the lease of the installation `adoption` names. Without it (no adoption when
    /// the pass looked, or another one by the time it published), the owner and lease fields are their defaults and
    /// say nothing about any Briglia.
    public var observed: Bool?

    public static func empty(at: Int) -> Snapshot {
        Snapshot(build: Flavor.build, at: at, view: "not_known", viewDetail: nil, recordsReadable: true, adoption: nil, desired: nil,
                 intentCounter: nil, launch: nil, pending: nil, owner: nil, ownerIsOwnChild: false, leaseHeld: false, leaseLabel: nil,
                 stored: nil, toolFolders: nil, toolFoldersChanged: false, sweepNotExamined: 0, lastError: nil, shuttingDown: false)
    }
}

/// The closed list of calls (design §12). No call carries a path, an
/// argument for a program, or an environment value.
public enum HostRequest: Codable, Equatable, Sendable {
    case snapshot
    case findBriglia
    case adopt(index: Int, replace: Bool)
    case setConsent
    /// `adoption`: the SHA-256 of the executable path the decision is for (`AdoptionDigest`), always; the starter refuses
    /// it (`stale`) for a record that names another (B2a round 4, finding 2). Never a path itself. A case of its own, not
    /// the earlier `setPermissionsPassed`: a starter of an earlier build cannot decode it and writes nothing, where it
    /// would have ignored the digest (round 5, finding 1). The earlier case is gone: this starter cannot decode it either.
    case setPermissionsFor(String, adoption: String)
    case start
    case retry
    case retryExtra(profile: String, generation: String, revision: String)
    /// With all assistants off: look once whether one is open in a Terminal of its own. It starts and stops nothing.
    case lookAtOthers
    case beginMove(instance: String, whenIdle: Bool)
    /// `intentCounter`: the intent's counter the window's intro was made from (nil: no intent).
    case beginTelegram(instance: String?, intentCounter: Int?)
    case beginPairing(instance: String?)
    case beginRestart(instance: String, whenIdle: Bool)
    case beginSwitch
    case sessionEnded(id: String)
    case pairingAlive(id: String)
    case pairInstead(id: String)
    case cancel(id: String)
    case stop(instance: String?, confirmed: Bool)
    case stopAnyway(id: String)
    case probeAccess
    case readShellPath
    case unifiedUpdate(token: String, generation: String, offerID: String?)
    case deferEngine(generation: String, offerID: String, installationID: String? = nil)
    case confirmLocalUpdate(route: UpdateRoute)
    case cancelUpdate(id: String)
    case checkBoth
    case claimAppStep(OwnerUpdates.Wanted)
    case authorizeAppStep(OwnerUpdates.Wanted, claim: String, txn: String)

    /// Bounds on what a call may carry.
    public var withinBounds: Bool {
        func ok(_ s: String?) -> Bool { (s?.utf8.count ?? 0) <= 128 }
        switch self {
        case .retryExtra(let profile, let generation, let revision):
            return RunnerAction.extra(profile) && RunnerAction.uuid(generation) && RunnerAction.id(revision)
        case .adopt(let index, _): return (0..<16).contains(index)
        case .setPermissionsFor(let v, let a):
            return ["full", "partial", "less"].contains(v) && a.count == 64 && a.allSatisfy { "0123456789abcdef".contains($0) }
        case .beginMove(let i, _), .beginRestart(let i, _): return ok(i)
        case .beginTelegram(let i, _), .beginPairing(let i): return ok(i)
        case .sessionEnded(let id), .pairingAlive(let id), .pairInstead(let id), .cancel(let id), .stopAnyway(let id): return ok(id)
        case .stop(let i, _): return ok(i)
        case .unifiedUpdate(let token, let generation, let offerID):
            return ok(token) && ok(generation) && ok(offerID)
        case .deferEngine(let generation, let offerID, let installationID):
            return ok(generation) && ok(offerID) && ok(installationID)
        case .confirmLocalUpdate(let route): return route.isLocal || route == .off
        case .cancelUpdate(let id): return ok(id)
        case .claimAppStep(let step): return step.valid
        case .authorizeAppStep(let step, let claim, let txn):
            return step.valid && JSONValue.matches(claim, "^[0-9a-f]{32}$") &&
                UUID(uuidString: txn)?.uuidString.lowercased() == txn
        default: return true
        }
    }
}

public struct HostReply: Codable, Equatable, Sendable {
    /// `recorded`, `nothing`, `refused`, `ok`, `error`.
    public var code: String
    /// For a refusal: the window state the request was refused with, and its detail.
    public var refusal: String?
    public var refusalDetail: String?
    public var snapshot: Snapshot?
    public var candidates: [Finder.Candidate]?
    public var probe: AccessProbe.Report?
    public var shellResult: String?
    public var shellEntries: Int?
    public var update: UpdateAnswer?
    public var appClaim: AppStepClaim?
    public var authorization: AppAuthorization?

    public init(code: String, refusal: String? = nil, refusalDetail: String? = nil, snapshot: Snapshot? = nil,
                candidates: [Finder.Candidate]? = nil, probe: AccessProbe.Report? = nil, shellResult: String? = nil, shellEntries: Int? = nil) {
        self.code = code; self.refusal = refusal; self.refusalDetail = refusalDetail; self.snapshot = snapshot
        self.candidates = candidates; self.probe = probe; self.shellResult = shellResult; self.shellEntries = shellEntries
    }
}

/// The one XPC method: a bounded, encoded `HostRequest` in, a `HostReply` out.
@objc public protocol HostXPC {
    func request(_ data: Data, reply: @escaping (Data) -> Void)
}

public enum HostXPCCodec {
    public static let maxRequestBytes = 4096
    public static func encode<T: Encodable>(_ value: T) -> Data { (try? JSONEncoder().encode(value)) ?? Data() }
    public static func decodeRequest(_ data: Data) -> HostRequest? {
        guard data.count <= maxRequestBytes, let r = try? JSONDecoder().decode(HostRequest.self, from: data), r.withinBounds else { return nil }
        if case .retryExtra = r {
            guard let object = JSONShape.hostObject(data), object.count == 1,
                  let fields = object["retryExtra"] as? [String: Any],
                  Set(fields.keys) == ["profile", "generation", "revision"] else { return nil }
        }
        return r
    }
    public static func decodeReply(_ data: Data) -> HostReply? { try? JSONDecoder().decode(HostReply.self, from: data) }
}

/// Which adopted install a request is for, without carrying its path: the SHA-256 of the executable path, as lowercase
/// hex (B2a round 4, finding 2).
public enum AdoptionDigest {
    public static func of(_ executable: String) -> String {
        SHA256.hash(data: Data(executable.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
