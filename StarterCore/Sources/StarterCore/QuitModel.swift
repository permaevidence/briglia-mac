import Foundation

// The CLI side of `quit` and `quit_cancel` (§4.3): the latest-attempt rule.
// The CLI implements the same table; this model is what the starter's tests
// run against, and the reference for the CLI's own tests.

public struct QuitRequest: Equatable, Sendable {
    public var attempt: String
    public var seq: Int
    public var instanceID: String
    public var stop: Bool            // false: hand-over
    public var condition: StopCondition
    public init(attempt: String, seq: Int, instanceID: String, stop: Bool, condition: StopCondition) {
        self.attempt = attempt; self.seq = seq; self.instanceID = instanceID; self.stop = stop; self.condition = condition
    }
}

public struct QuitModel: Equatable, Sendable {
    public let instanceID: String
    public let hosted: Bool
    public var taskActive = false
    public var restartRefused = false       // a storage stall, archiving, a blocking prune
    public var intentWritable = true
    /// A real store for the generation an accepted stop writes (the stand-in CLI sets it); nil: `intentWritable` decides.
    /// The stop is accepted only when this returns true.
    public var store: (@Sendable (Intent) -> Bool)?
    public private(set) var acceptedAttempt: String?
    public private(set) var latest: (seq: Int, attempt: String, decision: QuitDecision)?
    public var intent: Stored<Intent>

    public init(instanceID: String, hosted: Bool, intent: Stored<Intent> = .absent) {
        self.instanceID = instanceID; self.hosted = hosted; self.intent = intent
    }

    public static func == (a: QuitModel, b: QuitModel) -> Bool {
        a.instanceID == b.instanceID && a.hosted == b.hosted && a.taskActive == b.taskActive
            && a.acceptedAttempt == b.acceptedAttempt && a.intent == b.intent
            && a.latest?.seq == b.latest?.seq && a.latest?.decision == b.latest?.decision
    }

    public var closing: Bool { acceptedAttempt != nil }

    public mutating func quit(_ r: QuitRequest, now: Int) -> QuitDecision {
        if let l = latest {
            if r.seq < l.seq { return .superseded }
            if r.seq == l.seq { return l.decision }
        }
        let d = decide(r, now: now)
        latest = (r.seq, r.attempt, d)
        return d
    }

    private mutating func decide(_ r: QuitRequest, now: Int) -> QuitDecision {
        if r.instanceID != instanceID { return .stale }
        if closing { return .closing }
        if !r.stop, taskActive || restartRefused { return .busy }
        if r.stop, r.condition == .idle, taskActive { return .busy }
        if hosted, r.stop {
            switch IntentRules.cliStopWrite(current: intent, requestID: r.attempt, now: now) {
            case .write(let i):
                // An accepted stop is always a durable new generation. A write that fails is a
                // refusal, also over an existing `stopped`: an acceptance that left the counter
                // where it was could lose to a promotion prepared against that counter.
                guard store?(i) ?? intentWritable else { return .intentWriteFailed }
                intent = .value(i)
            case .alreadyDone: break
            case .superseded, .notKnown: return .intentWriteFailed
            }
        }
        acceptedAttempt = r.attempt
        return .accepted
    }

    /// `accepted`, `cancelled`, or `superseded` for a cancel older than the kept attempt.
    public mutating func cancel(attempt: String, seq: Int) -> QuitDecision {
        if let l = latest {
            if seq < l.seq { return .superseded }
            if seq == l.seq, l.decision == .accepted { return .accepted }
        }
        latest = (seq, attempt, .cancelled)
        return .cancelled
    }

    /// The in-place re-exec: the kept attempt is lost. Never after an accepted quit (§4.1).
    public mutating func reexec() -> Bool {
        if closing { return false }
        latest = nil
        return true
    }
}
