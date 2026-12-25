import Foundation

// What an XPC request or an answer from Briglia does to the pending record
// (§12). Each returns the record to store, or a refusal; the next pass acts.
// A request never launches, signals or writes the intent: it only records
// what the user asked for, against what the starter itself last observed.

public enum RequestResult: Equatable, Sendable {
    case record(PendingOperation)
    /// The pending record is removed (only "Leave it off").
    case clear
    case refused(WindowState)
    /// Nothing changes (a second press while the first is in flight; `retry()` with nothing to retry).
    case nothing
}

public enum Requests {
    /// The starter's own child, as the launch record has it and the kernel still shows it.
    static func ownChild(_ records: Records, _ obs: Observations) -> ProcessIdentity? {
        guard let l = records.launch.value, l.phase == .running, obs.recorded?.isAlive == true else { return nil }
        return l.process
    }

    /// A launch record the starter still has to finish or watch (§5.2).
    static func launchInFlight(_ records: Records, _ obs: Observations) -> Bool {
        guard let l = records.launch.value else { return false }
        switch l.phase {
        case .launching, .spawned: return true
        case .running: return obs.recorded != .gone
        case .ended: return false
        }
    }

    /// The Briglia that answers, as a target, and whether it is the starter's own child.
    static func answeringTarget(_ records: Records, _ obs: Observations) -> Target? {
        guard let a = obs.answering else { return nil }
        if let own = ownChild(records, obs), a.isProcess(own) {
            return Target(process: own, instanceID: a.instanceID, owned: true)
        }
        return Target(process: ProcessIdentity(pid: a.pid, startTime: a.startTime, boot: obs.boot),
                      instanceID: a.instanceID, owned: false)
    }

    static func unreadable(_ records: Records, _ obs: Observations) -> Bool {
        records.adoption.isNotKnown || records.launch.isNotKnown || records.pending.isNotKnown || obs.intent.isNotKnown
    }

    // MARK: start, retry

    /// `start()`: a `start` operation, with nothing of the starter's running.
    public static func start(_ records: Records, _ obs: Observations, fresh: Fresh) -> RequestResult {
        if unreadable(records, obs) { return .refused(.needsAttention("records")) }
        guard records.adoption.value != nil else { return .refused(.off) }
        if records.pending != .absent { return .nothing }
        // While the supervisor is only being checked, the press is kept: the start rule waits for the answer.
        if obs.primaryBlocked && !obs.checkingSupervisor { return .refused(.supervised) }
        if launchInFlight(records, obs) { return .nothing }
        if obs.answering != nil { return .refused(.anotherOwner) }
        // Someone holds the lease and does not answer yet (a Briglia in Terminal that is starting or
        // between two images): no start is recorded against it.
        if obs.leaseNotKnown { return .refused(.notKnown) }
        if obs.leaseHeld { return .refused(.oneMoment(leaseLabel: obs.leaseLabel)) }
        return .record(PendingOperation(id: fresh.operationID, kind: .start, phase: .starting,
                                        counterAtRecord: obs.intent.value?.counter ?? 0, at: obs.now))
    }

    /// `retry()` (§12): unreadable records are only read again; a hold or
    /// "Needs repair" in the current generation becomes a `start` operation
    /// (a new generation); anything else is nothing.
    public static func retry(_ records: Records, _ obs: Observations, fresh: Fresh) -> RequestResult {
        if unreadable(records, obs) { return .nothing }
        guard records.adoption.value != nil, records.pending == .absent, !launchInFlight(records, obs) else { return .nothing }
        guard let i = obs.intent.value, i.desired == .running else { return .nothing }
        switch Evidence.decide(counter: i.counter, launch: records.launch.value, exit: obs.exit, leaseHeld: obs.leaseHeld, now: obs.now) {
        case .hold, .needsRepair:
            return start(records, obs, fresh: fresh)
        default:
            return .nothing
        }
    }

    // MARK: stop

    /// `stop(instance, condition)`: the starter chooses the form from what exists (§6).
    /// A Stop replaces any other operation; a second Stop while one is in flight changes
    /// nothing, unless it is the user's confirmation of a conditional one.
    ///
    /// `instance` is what the window showed when the user pressed: the Briglia that answered
    /// then, or nil when nothing did (a start, a backoff). The Stop that is recorded never
    /// reaches further than that press: an Off on a Briglia that answered stays bound to it and
    /// keeps its condition also when it is silent now, and an Off pressed while nothing answered
    /// never becomes a `quit` to a Briglia the starter did not launch.
    public static func stop(instance: String?, condition: StopCondition, _ records: Records, _ obs: Observations,
                            fresh: Fresh) -> RequestResult {
        if unreadable(records, obs) { return .refused(.needsAttention("records")) }
        guard records.adoption.value != nil else { return .refused(.off) }
        let inherited = obs.inheritedHost && obs.answering?.ownerKind == .host && answeringTarget(records, obs)?.owned == true
        // A press while the supervisor is only being checked is kept: the quit itself waits for the answer.
        if (obs.primaryBlocked && !inherited && !obs.checkingSupervisor) || (obs.supervised && answeringTarget(records, obs)?.owned == false) {
            return .refused(.supervised)
        }
        if let current = records.pending.value, current.kind == .stop {
            if condition == .confirmed, current.condition == .idle, current.target?.owned == true {
                // The confirmation is of the Stop that is pending: of the same Briglia the question was about.
                // One that names no Briglia, or another one, confirms nothing here ("Turn off anyway" on the
                // pending Stop itself goes by the operation's id).
                guard let instance else { return .nothing }
                if instance != current.target?.instanceID { return .refused(.stale) }
                return stopAnyway(id: current.id, records, obs, fresh: fresh)
            }
            return .nothing
        }
        let counter = obs.intent.value?.counter ?? 0
        func bound(_ target: Target) -> RequestResult {
            .record(PendingOperation(id: fresh.operationID, kind: .stop, phase: .recorded, counterAtRecord: counter,
                                     target: target, condition: condition, at: obs.now))
        }
        let answering = answeringTarget(records, obs)
        if let instance {
            // The window showed a Briglia that answered.
            if let target = answering {
                return instance == target.instanceID ? bound(target) : .refused(.stale)
            }
            // It does not answer now. The starter's own child keeps this Stop with the user's
            // condition (the CLI itself decides idle or busy when the request reaches it), but only
            // when it is the Briglia the window showed: this starter saw this very launch answer
            // with that instance. A child launched since (after a crash) never answered with it,
            // and is not what the user pressed Off on. A Briglia the starter did not launch cannot
            // be identified without its answer.
            if let own = ownChild(records, obs), obs.ownInstance == instance {
                return bound(Target(process: own, instanceID: instance, owned: true))
            }
            return .refused(.stale)
        }
        // The window showed nothing that answered. The starter's own child that became ready
        // meanwhile gets the request; a Briglia the starter did not launch is never its target.
        if let target = answering, target.owned { return bound(target) }
        // §6.2: a launch before readiness, a backoff, an operation with nothing ready.
        if obs.intent.value?.desired != .running, records.pending == .absent, !launchInFlight(records, obs) {
            return .refused(answering == nil ? .off : .anotherOwner)
        }
        return .record(PendingOperation(id: fresh.operationID, kind: .stop, phase: .recorded, counterAtRecord: counter,
                                        condition: .confirmed, at: obs.now))
    }

    /// `stopAnyway(id)`: "Turn off anyway" on a Stop of the starter's own child. A confirmed
    /// Stop replaces the conditional one; its attempt has a higher `seq`, so the old attempt
    /// can never take effect afterwards, and if it had been accepted the new one meets `closing`.
    public static func stopAnyway(id: String, _ records: Records, _ obs: Observations, fresh: Fresh) -> RequestResult {
        if unreadable(records, obs) { return .refused(.needsAttention("records")) }
        guard let current = records.pending.value, current.id == id, current.kind == .stop,
              let target = current.target, target.owned else { return .nothing }
        if current.condition == .confirmed { return .nothing }
        return .record(PendingOperation(id: fresh.operationID, kind: .stop, phase: .recorded,
                                        counterAtRecord: obs.intent.value?.counter ?? 0,
                                        target: target, condition: .confirmed, at: obs.now))
    }

    // MARK: the operations of §7.2

    private static func begin(_ records: Records, _ obs: Observations, primary: Bool = false) -> RequestResult? {
        if unreadable(records, obs) { return .refused(.needsAttention("records")) }
        guard records.adoption.value != nil else { return .refused(.off) }
        if records.pending != .absent { return .nothing }
        if (primary ? obs.primaryBlocked : obs.supervised) { return .refused(.supervised) }
        return nil
    }

    /// "Run in the background" on a Briglia the starter did not launch.
    public static func beginMove(instance: String, whenIdle: Bool, _ records: Records, _ obs: Observations,
                                 fresh: Fresh) -> RequestResult {
        if let refusal = begin(records, obs) { return refusal }
        guard let target = answeringTarget(records, obs), !target.owned, target.instanceID == instance else { return .refused(.stale) }
        let adoption = records.adoption.value!
        if !adoption.hostedConsent { return .refused(.needs(.consent)) }
        if let need = Checks.mayStartOrdinary(adoption, running: obs.answering, facts: obs.facts) { return .refused(.needs(need)) }
        return .record(PendingOperation(id: fresh.operationID, kind: .move, phase: .handover,
                                        counterAtRecord: obs.intent.value?.counter ?? 0, whenIdle: whenIdle,
                                        target: target, at: obs.now))
    }

    /// "Stop and pair" on a running Briglia, or "Pair Telegram" with nothing running. `seenCounter`: the intent's counter
    /// the window's intro was made from (nil: it saw no intent). What the intro promised (Off stays off; On starts again)
    /// depends on the saved choice, so a different one now is `stale`, and the window shows the intro again.
    public static func beginTelegram(instance: String?, seenCounter: Int?, _ records: Records, _ obs: Observations,
                                     fresh: Fresh) -> RequestResult {
        if let refusal = begin(records, obs) { return refusal }
        guard !obs.intent.isNotKnown, obs.intent.value?.counter == seenCounter else { return .refused(.stale) }
        let adoption = records.adoption.value!
        if !adoption.hostedConsent { return .refused(.needs(.consent)) }
        if adoption.permissionsPassed == nil { return .refused(.needs(.permissions)) }
        let counter = obs.intent.value?.counter ?? 0
        if let target = answeringTarget(records, obs) {
            guard target.instanceID == instance else { return .refused(.stale) }
            return .record(PendingOperation(id: fresh.operationID, kind: .telegram, phase: .handover,
                                            counterAtRecord: counter, target: target, at: obs.now))
        }
        if instance != nil { return .refused(.stale) }
        if launchInFlight(records, obs) { return .nothing }
        return .record(PendingOperation(id: fresh.operationID, kind: .telegram, phase: .session, counterAtRecord: counter, at: obs.now))
    }

    /// An iPhone pairing start: no Briglia can issue a code (§7.2 `pairing`).
    public static func beginPairing(instance: String?, _ records: Records, _ obs: Observations, fresh: Fresh) -> RequestResult {
        if let refusal = begin(records, obs) { return refusal }
        let adoption = records.adoption.value!
        if obs.intent.value?.desired == .running { return .refused(.needs(.notKnown)) }
        if !adoption.hostedConsent { return .refused(.needs(.consent)) }
        if adoption.permissionsPassed == nil { return .refused(.needs(.permissions)) }
        guard let saved = obs.answering.map(\.phoneSwitchSaved) ?? obs.facts?.phoneSwitchSaved else { return .refused(.needs(.notKnown)) }
        if !saved { return .refused(.needs(.channel)) }
        let counter = obs.intent.value?.counter ?? 0
        if let target = answeringTarget(records, obs) {
            // The starter's own child can issue the code itself, or needs a restart first: never a pairing start.
            guard !target.owned, target.instanceID == instance else { return .refused(.stale) }
            return .record(PendingOperation(id: fresh.operationID, kind: .pairing, phase: .handover,
                                            counterAtRecord: counter, target: target, at: obs.now, acknowledged: false))
        }
        if instance != nil { return .refused(.stale) }
        if launchInFlight(records, obs) { return .nothing }
        return .record(PendingOperation(id: fresh.operationID, kind: .pairing, phase: .launching, counterAtRecord: counter, at: obs.now,
                                        acknowledged: false))
    }

    /// "Restart {name}" on the starter's own ready child (new tool folders, a saved phone switch).
    public static func beginRestart(instance: String, whenIdle: Bool, _ records: Records, _ obs: Observations,
                                    fresh: Fresh) -> RequestResult {
        if let refusal = begin(records, obs, primary: true) {
            guard refusal == .refused(.supervised), obs.inheritedHost, obs.answering?.ownerKind == .host,
                  whenIdle else { return refusal }
        }
        guard let target = answeringTarget(records, obs), target.owned, target.instanceID == instance else { return .refused(.stale) }
        guard obs.intent.value?.desired == .running else { return .refused(.stale) }
        return .record(PendingOperation(id: fresh.operationID, kind: .restart, phase: .handover,
                                        counterAtRecord: obs.intent.value?.counter ?? 0, whenIdle: whenIdle,
                                        target: target, at: obs.now))
    }

    /// A new app build needs a new starter (plan §5.5). Always "when idle".
    public static func beginSwitch(_ records: Records, _ obs: Observations, fresh: Fresh) -> RequestResult {
        if let refusal = begin(records, obs, primary: true) { return refusal }
        let counter = obs.intent.value?.counter ?? 0
        if let target = answeringTarget(records, obs), target.owned {
            return .record(PendingOperation(id: fresh.operationID, kind: .switch, phase: .handover, counterAtRecord: counter,
                                            whenIdle: true, target: target, at: obs.now))
        }
        // A child that is not ready yet has no instance to bind to: the app asks again.
        if launchInFlight(records, obs) { return .nothing }
        return .record(PendingOperation(id: fresh.operationID, kind: .switch, phase: .handover, counterAtRecord: counter,
                                        whenIdle: true, at: obs.now))
    }

    // MARK: changes to a pending operation

    /// `cancel(id)`, the pairing window closed, or the app silent during a hand-over.
    public static func cancel(_ op: PendingOperation) -> PendingOperation {
        var next = op
        next.cancelling = true
        return next
    }

    /// `cancel(id)` as the starter receives it.
    public static func cancel(id: String, _ records: Records) -> RequestResult {
        guard let op = records.pending.value, op.id == id else { return .nothing }
        switch (op.kind, op.phase) {
        case (.telegram, .session):
            return .clear                       // "Leave it off": nothing was asked of anyone
        case (.start, _), (.move, .starting), (.telegram, .starting), (.switch, .exiting), (.restart, .relaunch),
             (.pairing, .ending):
            return .nothing                     // past the point where a cancel means anything; Off is the way out
        case (.stop, _):
            // Recorded, and nothing asked of anyone yet (it waits, for instance, for what is not known about
            // the other assistants): withdrawn at once.
            // (A confirmed Stop of the starter's own child has already stored `stopped`: it is not withdrawn like this.)
            if let target = op.target, op.phase == .recorded, op.attempt == nil, !target.owned || op.condition != .confirmed { return .clear }
            guard op.target != nil, op.phase == .sent, op.attempt?.decision == nil else { return .nothing }
            return .record(cancel(op))
        default:
            return op.cancelling ? .nothing : .record(cancel(op))
        }
    }

    /// `pairingAlive(id)`: the app's heartbeat while its pairing window is open (§7.3). The driver notes each one's
    /// arrival itself; the first one for an operation is its acknowledgement (Beta B design §6.1 item 1), recorded.
    public static func pairingAlive(id: String, _ records: Records) -> RequestResult {
        guard let op = records.pending.value, op.id == id, op.kind == .pairing, op.acknowledged != true else { return .nothing }
        var next = op
        next.acknowledged = true
        return .record(next)
    }

    /// "Pair an iPhone instead" on a Telegram pairing that was not finished (plan §21.2.1).
    public static func pairInstead(id: String, _ records: Records, _ obs: Observations, fresh: Fresh) -> RequestResult {
        guard let op = records.pending.value, op.id == id, op.kind == .telegram, op.phase == .session else { return .nothing }
        var without = records
        without.pending = .absent
        return beginPairing(instance: nil, without, obs, fresh: fresh)
    }

    /// The answer to a `quit` (or, with `toCancel`, to a `quit_cancel`) for the current attempt.
    public static func decision(_ decision: QuitDecision, attempt id: String, toCancel: Bool = false,
                                _ op: PendingOperation) -> PendingOperation {
        guard var attempt = op.attempt, attempt.id == id else { return op }
        // A decision is kept; only the answer to a cancel may settle an undecided attempt as cancelled.
        if attempt.decision == nil || (toCancel && attempt.decision != .accepted) { attempt.decision = decision }
        var next = op
        next.attempt = attempt
        return next
    }
}
