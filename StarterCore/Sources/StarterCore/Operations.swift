import Foundation

// §7.2: the hand-over step shared by move, telegram, pairing, restart and
// switch, and the kinds that are a hand-over followed by something simple.

enum HandoverOutcome {
    case result(PassResult)
    /// The target is gone and the hand-over counts as accepted: the kind's next phase.
    case next
}

enum Operations {
    static let handoverSilence = 60

    /// The state of the operation's target: the starter's own child, or a Briglia it did not launch.
    static func targetState(_ target: Target, _ c: Context) -> ProcessState {
        if target.owned { return c.launch?.process == target.process ? (c.obs.recorded ?? .gone) : .gone }
        return c.obs.target ?? .cannotTell
    }

    /// §6.3: the starter's own child wrote, as it left, that it left for this attempt. That is its
    /// acceptance, whatever became of the reply.
    static func acceptedAtExit(_ attempt: Attempt, _ c: Context) -> Bool {
        guard let exit = c.obs.exit.value, let launch = c.launch, exit.nonce == launch.nonce else { return false }
        return exit.requestID == attempt.id && (exit.reason == .stop || exit.reason == .handover)
    }

    static func handover(_ op: PendingOperation, _ target: Target, _ c: Context, _ timers: inout Timers,
                         refusal: () -> WindowState?) -> HandoverOutcome {
        let state = targetState(target, c)
        var decision = op.attempt?.decision
        // An acceptance the child recorded as it left counts like the reply that was lost.
        if state == .gone, target.owned, let attempt = op.attempt, acceptedAtExit(attempt, c) { decision = .accepted }

        if state == .cannotTell { return .result(PassResult([], .notKnown)) }

        if state == .gone {
            // This row comes first: someone else runs now.
            if let a = c.obs.answering, !a.isProcess(target.process) {
                return .result(PassResult([.writePending(nil)], .anotherOwner))
            }
            // The pairing launch that would follow is cancelled whatever became of the hand-over (§19, 2a).
            if op.cancelling, op.kind == .pairing { return .result(PassResult([.writePending(nil)], .pairingCancelled)) }
            // The child's exit record cannot be read just now, and here it would decide (it may carry the
            // acceptance whose reply was lost): the operation stays until it can.
            if target.owned, op.attempt != nil, decision == nil, c.obs.exit.isNotKnown {
                return .result(Starter.unknown("exit-op:\(op.id)", c.now, &timers, "exit"))
            }
            switch decision {
            case .accepted?:
                // Known to be accepted, also when a cancel came after it: what was promised follows.
                return .next
            case nil:
                // Unresolved. While cancelling, the user's last word was "do not".
                return op.cancelling ? .result(PassResult([.writePending(nil)], .notKnown)) : .next
            default:
                return .result(PassResult([.writePending(nil)], .notKnown))
            }
        }

        // The target is alive.
        guard let attempt = op.attempt else {
            // Cancelled before anything was asked of anyone.
            if op.cancelling { return .result(PassResult([.writePending(nil)], .notKnown)) }
            if let why = refusal() { return .result(PassResult([.writePending(nil)], why)) }
            let (new, seqWrite) = c.newAttempt()
            var next = op
            next.attempt = new
            let capture: [Effect] = target.owned ? [] : [.capturePath(target)]
            return .result(PassResult(capture + [seqWrite, .writePending(next)], .handingOver))
        }

        // Cancelling takes precedence over sending the attempt again.
        if op.cancelling {
            switch decision {
            case .accepted?:
                return .result(PassResult([], .handingOver))            // carried out or reported once it is gone
            case nil:
                let send: [Effect] = due("cancel:\(attempt.id)", every: 5, now: c.now, &timers) ? [.sendQuitCancel(attempt, to: target)] : []
                return .result(PassResult(send, .didNotAnswer))
            default:
                return .result(PassResult([.writePending(nil)], .notKnown))
            }
        }

        switch decision {
        case nil:
            let send: [Effect] = due("send:\(attempt.id)", every: 5, now: c.now, &timers)
                ? [.sendQuit(attempt, to: target, stop: false, condition: .idle)] : []
            let silent = timers.elapsed("silence:\(attempt.id)", now: c.now) >= handoverSilence
            return .result(PassResult(send, silent ? .didNotAnswer : .handingOver))
        case .accepted?, .closing?:
            // Waits until the target is gone, without a limit.
            return .result(PassResult([], .handingOver))
        case .busy?:
            guard op.whenIdle else { return .result(PassResult([.writePending(nil)], .busyAsk)) }
            // A definite refusal ends the attempt: a new one when Briglia is idle.
            if let a = c.obs.answering, a.isProcess(target.process), !a.taskActive, a.admissionOpen,
               due("idle:\(op.id)", every: 5, now: c.now, &timers) {
                let (new, seqWrite) = c.newAttempt()
                var next = op
                next.attempt = new
                return .result(PassResult([seqWrite, .writePending(next)], .waitingIdle))
            }
            return .result(PassResult([], .waitingIdle))
        case .superseded?:
            if op.supersededOnce { return .result(PassResult([], .needsAttention("superseded"))) }
            let (new, seqWrite) = c.newAttempt()
            var next = op
            next.attempt = new
            next.supersededOnce = true
            return .result(PassResult([seqWrite, .writePending(next)], .handingOver))
        case .stale?, .cancelled?, .intentWriteFailed?:
            return .result(PassResult([.writePending(nil)], .stale))
        }
    }

    static func moved(_ op: PendingOperation, to phase: OperationPhase) -> PendingOperation {
        var next = op
        next.phase = phase
        next.attempt = nil
        next.cancelling = false
        return next
    }

    /// move, telegram, restart, switch.
    static func pass(_ op: PendingOperation, _ c: Context, _ timers: inout Timers) -> PassResult {
        if op.phase != .starting, IntentRules.newerDecided(c.obs.intent, than: op) {
            return PassResult([.writePending(nil)], .notKnown)
        }
        switch (op.kind, op.phase) {
        case (.move, .handover), (.telegram, .handover):
            guard let target = op.target else { return PassResult([.writePending(nil)], .stale) }
            let outcome = handover(op, target, c, &timers) {
                guard op.kind == .move else { return nil }
                return Checks.mayStartOrdinary(c.adoption, running: c.obs.answering, facts: c.obs.facts).map { .needs($0) }
            }
            if case .result(let r) = outcome { return r }
            return PassResult([.writePending(moved(op, to: op.kind == .move ? .starting : .session))], .handingOver)

        case (.telegram, .session):
            // A receipt that could not be read decides nothing: neither that it is there nor that it is not.
            guard let facts = c.obs.facts, facts.telegramPairOperationKnown else { return PassResult([], .notKnown) }
            if facts.telegramPairOperation == op.id {
                return PassResult([.writePending(moved(op, to: .starting))], .starting)
            }
            return PassResult([], .telegramSession)

        case (.move, .starting), (.telegram, .starting):
            return StartRule.pass(op, c, &timers)

        case (.restart, .handover), (.switch, .handover):
            guard let target = op.target else {
                // Nothing of the starter's runs: the next phase at once.
                return op.kind == .switch ? PassResult([.writePending(moved(op, to: .exiting)), .exitStarter], .notKnown)
                                          : PassResult([.writePending(nil)], .notKnown)
            }
            if case .result(let r) = handover(op, target, c, &timers, refusal: { nil }) { return r }
            if op.kind == .switch {
                return PassResult([.writePending(moved(op, to: .exiting)), .exitStarter], .notKnown)
            }
            // restart: cleared; the launch gate follows the intent.
            return PassResult([.writePending(nil)], .starting)

        case (.restart, .relaunch):
            return PassResult([.writePending(nil)], .starting)

        case (.switch, .exiting):
            // Only a later starter finds this phase: it is the one the operation waited for.
            return PassResult([.writePending(nil)], .notKnown)

        default:
            return PassResult([], .needsAttention("operation phase"))
        }
    }
}

/// §7.2 `pairing` and §7.3: an iPhone pairing start, its promotion and its end.
enum PairingRules {
    static let heartbeatLimit = Starter.pairingHeartbeatLimit
    static let noCodeLimit = 30
    static let overallLimit = 1800
    static let endingGrace = 20

    static func preconditions(_ c: Context) -> StartNeed? {
        if c.intent?.desired == .running { return .notKnown }
        if !c.adoption.hostedConsent { return .consent }
        if c.adoption.permissionsPassed == nil { return .permissions }
        guard let saved = c.obs.answering.map(\.phoneSwitchSaved) ?? c.obs.facts?.phoneSwitchSaved else { return .notKnown }
        return saved ? nil : .channel
    }

    static func ending(_ op: PendingOperation) -> PendingOperation {
        var next = Operations.moved(op, to: .ending)
        next.cancelling = false
        return next
    }

    /// Beta B design §6.1 item 1: the app answers the reply that carried the operation id with its first heartbeat.
    /// Until it does, nothing is asked of anyone and nothing is launched; without it, the operation ends.
    static let acknowledgeLimit = Starter.pairingAcknowledgeLimit

    /// The app's pairing window is gone: no heartbeat for the limit, counted from the latest one's arrival
    /// (§6.1 item 3). A starter that has heard none for this operation waits the limit from its first look (§7.4).
    static func appSilent(_ op: PendingOperation, _ c: Context, _ timers: inout Timers) -> Bool {
        if let age = c.obs.heartbeatAge { return age >= heartbeatLimit }
        return timers.elapsed("firstlook:\(op.id)", now: c.now) >= heartbeatLimit
    }

    /// The app's window is open in this starter process now: a heartbeat for the operation reached this process within
    /// the limit. Every irreversible step of a pairing start (the hand-over's `quit`, the launch, the promotion) waits
    /// for it: a starter that has just restarted does not act for a window it has not heard from (§6.1 items 2 and 3).
    static func alive(_ c: Context) -> Bool { c.obs.heartbeatAge.map { $0 < heartbeatLimit } ?? false }

    /// Not acknowledged yet: wait, or end without having launched or asked anything (§6.1 item 1). A cancel (or a
    /// withdrawal that has arrived) before the acknowledgement ends it at once: nothing was asked of anyone. A first
    /// heartbeat that arrived in time is an acknowledgement on its way: while its window is heard from, the start waits for
    /// the acknowledgement to be written (each heartbeat's handling writes it again) and is not ended at the limit; once
    /// the window is silent, the limit applies. Nothing goes on before the acknowledgement is written.
    static func unacknowledged(_ op: PendingOperation, _ c: Context, _ timers: inout Timers) -> PassResult? {
        guard op.acknowledged != true else { return nil }
        if op.cancelling || c.obs.withdrawn { return PassResult([.writePending(nil)], .oneMoment(leaseLabel: nil)) }
        if c.obs.acknowledgedInTime, !appSilent(op, c, &timers) { return PassResult([], .pairing) }
        return c.now - op.at >= acknowledgeLimit ? PassResult([.writePending(nil)], .pairingInterrupted) : PassResult([], .pairing)
    }

    /// The hand-over is withdrawn (`cancelling`, so that what was asked of the Briglia in Terminal is cancelled) when its
    /// withdrawal has arrived, its window went silent, something newer was decided, or its overall limit passed.
    static func handoverWithdrawn(_ op: PendingOperation, _ c: Context, _ timers: inout Timers) -> PassResult? {
        guard !op.cancelling, c.obs.withdrawn || appSilent(op, c, &timers) || IntentRules.newerDecided(c.obs.intent, than: op)
                || c.now - op.at >= overallLimit else { return nil }
        return PassResult([.writePending(Requests.cancel(op))], .handingOver)
    }

    /// A pairing start's own deadlines, before any wait of the generic steps (a supervisor that is not known, a held
    /// lease): the acknowledgement's, and in `handover` the withdrawal, silence, a newer decision, the overall limit.
    static func deadlines(_ op: PendingOperation, _ c: Context, _ timers: inout Timers) -> PassResult? {
        // Only the phases before anything was launched wait for the acknowledgement: a start further on had it.
        guard op.phase == .handover || op.phase == .launching else { return nil }
        if let waiting = unacknowledged(op, c, &timers) { return waiting }
        guard op.phase == .handover else { return nil }
        // A withdrawn hand-over whose Briglia in Terminal is known to be gone ends here, asking no one (the hand-over
        // step's own rule, before any wait for a supervisor that cannot be told).
        if op.cancelling, let target = op.target, Operations.targetState(target, c) == .gone {
            if let a = c.obs.answering, !a.isProcess(target.process) { return PassResult([.writePending(nil)], .anotherOwner) }
            return PassResult([.writePending(nil)], .pairingCancelled)
        }
        return handoverWithdrawn(op, c, &timers)
    }

    static func pass(_ op: PendingOperation, _ c: Context, _ timers: inout Timers) -> PassResult {
        let mine = c.launch?.op == op.id
        let childAlive = mine && c.ownAlive
        let childReady = mine && c.ownReady

        switch op.phase {
        case .handover:
            guard let target = op.target else { return PassResult([.writePending(nil)], .stale) }
            if let waiting = unacknowledged(op, c, &timers) { return waiting }
            // §7.3 and §7.2 before the next hand-over action: a withdrawal that has arrived, an app that is gone, a
            // newer decision or the overall limit withdraws the request to the Briglia in Terminal like a closed window.
            if let withdrawn = handoverWithdrawn(op, c, &timers) { return withdrawn }
            // Nothing is asked of the Briglia in Terminal for a window this starter process has not heard from lately.
            guard op.cancelling || alive(c) else { return PassResult([], .handingOver) }
            let outcome = Operations.handover(op, target, c, &timers) { preconditions(c).map { .needs($0) } }
            if case .result(let r) = outcome { return r }
            return PassResult([.writePending(Operations.moved(op, to: .launching))], .pairing)

        case .launching:
            if let waiting = unacknowledged(op, c, &timers) { return waiting }
            if op.cancelling || c.obs.withdrawn || appSilent(op, c, &timers) || IntentRules.newerDecided(c.obs.intent, than: op)
                || c.now - op.at >= overallLimit {
                let next: PendingOperation? = mine ? ending(op) : nil
                return PassResult([.writePending(next)], .off)
            }
            if mine {
                if childReady { return PassResult([.writePending(Operations.moved(op, to: .code))], .pairing) }
                if childAlive {
                    if timers.elapsed("ready:\(c.launch?.nonce ?? "")", now: c.now) >= Starter.readinessLimit {
                        return PassResult([.writePending(ending(op))], .pairing)
                    }
                    return PassResult([], .pairing)
                }
                // That launch ended, or never ran under an earlier starter.
                return Starter.payDebts(c) ?? PassResult([.writePending(nil)], .pairingInterrupted)
            }
            if c.ownAlive { return PassResult([], .pairing) }
            if let need = preconditions(c) { return PassResult([.writePending(nil)], .needs(need)) }
            return Starter.gate(c, op: op, purpose: .pairing, &timers)

        case .code:
            // (1) The promotion already committed: finish all of it.
            if IntentRules.carries(c.obs.intent, operation: op.id, .running) {
                var effects: [Effect] = []
                if var l = c.launch, mine {
                    l.purpose = .ordinary
                    l.op = nil
                    l.intentCounter = c.intent?.counter ?? l.intentCounter
                    effects.append(.writeLaunch(l))
                }
                if !c.adoption.hostedEstablished {
                    var a = c.adoption
                    a.hostedEstablished = true
                    effects.append(.writeAdoption(a))
                }
                return PassResult(effects + [.writePending(nil)], .running)
            }
            if IntentRules.newerDecided(c.obs.intent, than: op) { return PassResult([.writePending(ending(op))], .turningOff) }
            // (2) The child is gone.
            guard childAlive else { return Starter.payDebts(c) ?? PassResult([.writePending(nil)], .off) }
            // (3) The lifetime rules of §7.3, and a withdrawal that has arrived.
            var over = op.cancelling || c.obs.withdrawn || appSilent(op, c, &timers) || c.now - op.at >= overallLimit
            if let a = c.obs.answering, childReady {
                // The no-code limit runs also while the baseline is awaited: a child that never opens a code ends.
                if a.pairingOpen { timers.restart("nocode:\(op.id)", now: c.now) }
                else if timers.elapsed("nocode:\(op.id)", now: c.now) >= noCodeLimit { over = true }
                // (3a) Before the first code is shown, the phone ids the child has are the baseline (Beta B design §6.1
                // item 4). A list that cannot be read is no baseline: no code is shown and nothing promotes.
                if !over, op.phoneBaseline == nil {
                    guard let ids = a.phoneIDs else { return PassResult([], .pairing) }
                    var next = op
                    next.phoneBaseline = ids
                    return PassResult([.writePending(next)], .pairing)
                }
                // (4) A new phone (an id not in the baseline) paired: promote, or end. A Mac with a phone paired
                // earlier does not count; a list that cannot be read promotes nothing.
                // The promotion is asked only for a window this starter process has heard from lately (§6.1 item 3).
                if !over, alive(c), let base = op.phoneBaseline, let ids = a.phoneIDs, ids.contains(where: { !base.contains($0) }) {
                    // A switch the owner could not read is looked at again; it neither promotes nor ends.
                    guard let saved = a.phoneSwitchSaved else { return PassResult([], .pairing) }
                    if saved, c.adoption.hostedConsent, c.adoption.permissionsPassed != nil {
                        return PassResult([.writeIntent(.running, operation: op.id, expectedCounter: op.counterAtRecord)], .pairing)
                    }
                    return PassResult([.writePending(ending(op))], .needs(.channel))
                }
            }
            return over ? PassResult([.writePending(ending(op))], .turningOff) : PassResult([], .pairing)

        case .ending:
            guard childAlive, let p = c.launch?.process else {
                return Starter.payDebts(c) ?? PassResult([.writePending(nil)], .off)
            }
            guard childReady, let a = c.obs.answering else { return PassResult([.forcedEnd(p)], .turningOff) }
            guard let attempt = op.attempt else {
                let (new, seqWrite) = c.newAttempt()
                var next = op
                next.attempt = new
                return PassResult([seqWrite, .writePending(next)], .turningOff)
            }
            if timers.elapsed("ending:\(op.id)", now: c.now) >= endingGrace { return PassResult([.forcedEnd(p)], .turningOff) }
            let target = Target(process: p, instanceID: a.instanceID, owned: true)
            let send: [Effect] = attempt.decision == nil && due("send:\(attempt.id)", every: 2, now: c.now, &timers)
                ? [.sendQuit(attempt, to: target, stop: true, condition: .confirmed)] : []
            return PassResult(send, .turningOff)

        default:
            return PassResult([], .needsAttention("pairing phase"))
        }
    }
}
