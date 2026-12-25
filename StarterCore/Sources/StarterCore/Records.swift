import Foundation

// Stored records of the Beta A lifecycle design (§3). Field names in JSON
// are the design's; a reader that cannot decode a file reports `.notKnown`,
// never `.absent`.

/// A stored file as a reader finds it.
public enum Stored<T: Equatable & Sendable>: Equatable, Sendable {
    case absent
    case value(T)
    case notKnown

    public var value: T? { if case .value(let v) = self { return v } else { return nil } }
    public var isNotKnown: Bool { self == .notKnown }
}

public enum Desired: String, Codable, Sendable { case running, stopped }

/// `<data root>/host/intent.json` (§3.1).
public struct Intent: Codable, Equatable, Sendable {
    public var schema: Int = 1
    public var desired: Desired
    public var counter: Int
    public var writer: String
    public var requestID: String?
    public var at: Int

    public init(desired: Desired, counter: Int, writer: String, requestID: String?, at: Int) {
        self.desired = desired; self.counter = counter; self.writer = writer
        self.requestID = requestID; self.at = at
    }
    enum CodingKeys: String, CodingKey { case schema, desired, counter, writer, requestID = "request_id", at }
}

public struct ProcessIdentity: Codable, Equatable, Hashable, Sendable {
    public var pid: Int32
    public var startTime: Int
    public var boot: String
    public init(pid: Int32, startTime: Int, boot: String) { self.pid = pid; self.startTime = startTime; self.boot = boot }
    enum CodingKeys: String, CodingKey { case pid, startTime = "start_time", boot }
}

public enum LaunchPhase: String, Codable, Sendable { case launching, spawned, running, ended }
public enum LaunchPurpose: String, Codable, Sendable { case ordinary, pairing }
public enum Hold: String, Codable, Sendable { case notReady = "not_ready", crashLoop = "crash_loop" }

public struct CrashEntry: Codable, Equatable, Sendable {
    public var nonce: String
    public var at: Int
    public init(nonce: String, at: Int) { self.nonce = nonce; self.at = at }
}

/// `launch.json` (§3.2): the latest launch.
public struct LaunchRecord: Codable, Equatable, Sendable {
    public var schema: Int = 1
    public var nonce: String
    public var phase: LaunchPhase
    public var purpose: LaunchPurpose
    public var op: String?
    public var process: ProcessIdentity?
    public var intentCounter: Int
    public var neverRan: Bool
    public var swept: Bool
    public var hold: Hold?
    public var crashes: [CrashEntry]
    /// The kernel's unique id of the daemon (never reused within a boot): what its children keep
    /// as their parent's id after it is gone. For the sweep only; the rules do not look at it.
    public var unique: UInt64?
    /// When a pass found the daemon gone. Nothing that started later can be of its own process group.
    public var endedAt: Int?
    /// Written with `hold: not_ready`: it had answered before, so it did start.
    public var answered: Bool?

    public init(nonce: String, phase: LaunchPhase, purpose: LaunchPurpose = .ordinary, op: String? = nil,
                process: ProcessIdentity? = nil, intentCounter: Int, neverRan: Bool = false,
                swept: Bool = false, hold: Hold? = nil, crashes: [CrashEntry] = [], unique: UInt64? = nil, endedAt: Int? = nil) {
        self.nonce = nonce; self.phase = phase; self.purpose = purpose; self.op = op
        self.process = process; self.intentCounter = intentCounter; self.neverRan = neverRan
        self.swept = swept; self.hold = hold; self.crashes = crashes; self.unique = unique; self.endedAt = endedAt
    }
    enum CodingKeys: String, CodingKey {
        case schema, nonce, phase, purpose, op, process, intentCounter = "intent_counter"
        case neverRan = "never_ran", swept, hold, crashes, unique, endedAt = "ended_at", answered
    }

    /// An ended launch whose containment has not completed (§9).
    public var owesSweep: Bool { phase == .ended && !swept && !neverRan }
}

/// One decision of a `quit` attempt (§4.3).
public enum QuitDecision: String, Codable, Sendable {
    case accepted
    case busy                       // refused · busy:<which>
    case closing                    // refused · closing
    case intentWriteFailed = "intent_write_failed"
    case cancelled                  // refused · cancelled
    case stale
    case superseded
}

public struct Attempt: Codable, Equatable, Sendable {
    public var id: String
    public var seq: Int
    public var decision: QuitDecision?
    public init(id: String, seq: Int, decision: QuitDecision? = nil) { self.id = id; self.seq = seq; self.decision = decision }
}

public enum OperationKind: String, Codable, Sendable { case start, move, telegram, pairing, restart, `switch`, stop }

public enum OperationPhase: String, Codable, Sendable {
    case recorded, sent, ending              // stop; `ending` also pairing
    case starting                            // start, and the last phase of move and telegram
    case handover, session, launching, code  // move, telegram, pairing
    case relaunch, exiting                   // restart, switch
}

public enum StopCondition: String, Codable, Sendable { case idle, confirmed }

public struct Target: Codable, Equatable, Sendable {
    public var process: ProcessIdentity
    public var instanceID: String
    public var owned: Bool
    public init(process: ProcessIdentity, instanceID: String, owned: Bool) {
        self.process = process; self.instanceID = instanceID; self.owned = owned
    }
    enum CodingKeys: String, CodingKey { case process, instanceID = "instance_id", owned }
}

/// `pending.json` (§3.2): at most one operation in progress.
public struct PendingOperation: Codable, Equatable, Sendable {
    public var schema: Int = 1
    public var id: String
    public var kind: OperationKind
    public var phase: OperationPhase
    public var counterAtRecord: Int
    public var whenIdle: Bool
    public var cancelling: Bool
    public var target: Target?
    public var condition: StopCondition?
    public var attempt: Attempt?
    public var supersededOnce: Bool
    /// An app transaction's switch or a successor recovering its hosted child.
    public var updateHandover: Bool?
    /// The forced path of §6.5 was started for this Stop: every later pass continues it.
    public var forced: Bool?
    public var at: Int
    /// A pairing start (Beta B design §6.1 item 1): the app answered the reply that carried this id with its first
    /// heartbeat. Until then nothing is asked of anyone and nothing is launched; nil (an older record) is "not yet".
    public var acknowledged: Bool?
    /// A pairing start (§6.1 item 4): the phone ids the pairing child had before its first code was shown. Only a
    /// phone id not in it promotes. nil: not taken yet, and no code may be shown.
    public var phoneBaseline: [String]?

    public init(id: String, kind: OperationKind, phase: OperationPhase, counterAtRecord: Int,
                whenIdle: Bool = false, cancelling: Bool = false, target: Target? = nil,
                condition: StopCondition? = nil, attempt: Attempt? = nil, supersededOnce: Bool = false,
                forced: Bool? = nil, at: Int, acknowledged: Bool? = nil, phoneBaseline: [String]? = nil) {
        self.id = id; self.kind = kind; self.phase = phase; self.counterAtRecord = counterAtRecord
        self.whenIdle = whenIdle; self.cancelling = cancelling; self.target = target
        self.condition = condition; self.attempt = attempt; self.supersededOnce = supersededOnce
        self.forced = forced; self.at = at; self.acknowledged = acknowledged; self.phoneBaseline = phoneBaseline
    }
    enum CodingKeys: String, CodingKey {
        case schema, id, kind, phase, counterAtRecord = "counter_at_record", whenIdle = "when_idle"
        case cancelling, target, condition, attempt, supersededOnce = "superseded_once", forced, at
        case acknowledged, phoneBaseline = "phone_baseline", updateHandover = "update_handover"
    }
}

public enum ExitReason: String, Codable, Sendable {
    case stop, handover, signal, pairingWait = "pairing_wait", leaseHeld = "lease_held"
    case startFailed = "start_failed", reexec
}

/// `<data root>/host/exit.json` (§3.3), written by a hosted CLI.
public struct ExitRecord: Codable, Equatable, Sendable {
    public var schema: Int = 1
    public var nonce: String
    public var reason: ExitReason
    public var requestID: String?
    public var intentCounter: Int?
    public init(nonce: String, reason: ExitReason, requestID: String? = nil, intentCounter: Int? = nil) {
        self.nonce = nonce; self.reason = reason; self.requestID = requestID; self.intentCounter = intentCounter
    }
    enum CodingKeys: String, CodingKey { case schema, nonce, reason, requestID = "request_id", intentCounter = "intent_counter" }
}

/// The lifecycle part of `adoption.json` (§3.2). The tool-folder lists live
/// beside it and are not needed by the rules.
public struct Adoption: Codable, Equatable, Sendable {
    public var schema: Int = 1
    /// Absent on records written before 0.1.4.
    public var adoptionID: String?
    public var executable: String
    public var dataRoot: String
    public var hostedConsent: Bool
    public var hostedEstablished: Bool
    public var permissionsPassed: String?
    /// Replaced in the same rename as a promotion. A new starter can recover the
    /// previous decision if it cannot confirm the directory entry yet.
    public var permissionsBeforeFull: String?
    public var lastSeq: Int

    public init(executable: String, dataRoot: String, hostedConsent: Bool = false, hostedEstablished: Bool = false,
                permissionsPassed: String? = nil, lastSeq: Int = 0) {
        self.executable = executable; self.dataRoot = dataRoot; self.hostedConsent = hostedConsent
        self.hostedEstablished = hostedEstablished; self.permissionsPassed = permissionsPassed; self.lastSeq = lastSeq
    }
    enum CodingKeys: String, CodingKey {
        case schema, adoptionID = "adoption_id", executable, dataRoot = "data_root", hostedConsent, hostedEstablished
        case permissionsPassed, permissionsBeforeFull, lastSeq = "last_seq"
    }
}
