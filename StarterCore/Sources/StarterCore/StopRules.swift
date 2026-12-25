import Foundation

// §6: Off. Every Stop is a recorded operation; which of the three forms it
// takes follows from its target: none (§6.2), the starter's own child
// (§6.1), a Briglia the starter did not launch (§6.4).

enum StopRules {
    static func pass(_ op: PendingOperation, _ c: Context, _ timers: inout Timers) -> PassResult {
        guard let target = op.target else { return noRecipient(op, c) }
        return target.owned ? own(op, target, c, &timers) : outside(op, target, c, &timers)
    }

    private static func answers(_ c: Context, as target: Target) -> Bool {
        guard let a = c.obs.answering else { return false }
        return a.isProcess(target.process) && a.instanceID == target.instanceID
    }

    private static func withNewAttempt(_ op: PendingOperation, _ c: Context) -> [Effect] {
        let (attempt, seqWrite) = c.newAttempt()
        var next = op
        next.attempt = attempt
        next.phase = .sent
        return [seqWrite, .writePending(next)]
    }

    private static func send(_ op: PendingOperation, _ attempt: Attempt, _ target: Target, _ c: Context,
                             _ timers: inout Timers) -> [Effect] {
        due("send:\(attempt.id)", every: 2, now: c.now, &timers)
            ? [.sendQuit(attempt, to: target, stop: true, condition: op.condition ?? .confirmed)] : []
    }

    private static func cancel(_ attempt: Attempt, _ target: Target, _ c: Context, _ timers: inout Timers) -> [Effect] {
        due("cancel:\(attempt.id)", every: 5, now: c.now, &timers) ? [.sendQuitCancel(attempt, to: target)] : []
    }

    /// The target answers `host_status` right now, with its admission open: it has accepted no quit.
    private static func answersOpen(_ target: Target, _ c: Context) -> Bool {
        guard let a = c.obs.answering, a.isProcess(target.process) else { return false }
        return a.admissionOpen
    }

    /// The target answers `host_status` right now, with its admission closed: it is shutting down.
    private static func answersClosing(_ target: Target, _ c: Context) -> Bool {
        guard let a = c.obs.answering, a.isProcess(target.process) else { return false }
        return !a.admissionOpen
    }

    // MARK: §6.1

    static func own(_ op: PendingOperation, _ target: Target, _ c: Context, _ timers: inout Timers) -> PassResult {
        // The recorded child is the launch record's process; anything else is gone.
        let state: ProcessState = c.launch?.process == target.process ? (c.obs.recorded ?? .gone) : .gone
        if state == .cannotTell { return PassResult([], .notKnown) }
        let intentStopped = c.intent?.desired == .stopped

        switch op.phase {
        case .recorded:
            if op.condition == .confirmed {
                if !intentStopped {
                    return PassResult([.writeIntent(.stopped, operation: op.id, expectedCounter: nil)], .turningOff)
                }
            } else if let a = c.obs.answering, a.isProcess(target.process), a.instanceID != target.instanceID {
                // The same process, another image: what the user pressed Off on is gone.
                return PassResult([.writePending(nil)], .stale)
            }
            // A conditional Stop is sent also to a child that is silent right now: the CLI decides
            // idle or busy itself, and the user's condition travels with the request.
            return PassResult(withNewAttempt(op, c), .turningOff)

        case .sent:
            guard let attempt = op.attempt else { return PassResult(withNewAttempt(op, c), .turningOff) }
            var ending = op
            ending.phase = .ending
            // §6.3: the intent file carries this attempt id. Once the child is gone, that is its acceptance,
            // whatever became of its reply.
            let acceptedOnFile = IntentRules.carries(c.obs.intent, operation: attempt.id, .stopped)
            /// The Stop did not happen (a refusal, a settled cancel). If the file shows the refused write of this
            /// attempt (`stopped`, visible although it could not be made durable), it is put back first: left as
            /// it is, the standing rule would read it as a decision and stop the child, or keep Briglia off,
            /// without the user's answer. A confirmed Stop's own `stopped` is the starter's and stays.
            func cleared(_ view: WindowState) -> PassResult {
                let back: [Effect] = acceptedOnFile && op.condition != .confirmed
                    ? [.writeIntent(.running, operation: op.id, expectedCounter: c.intent?.counter)] : []
                return PassResult(back + [.writePending(nil)], view)
            }
            guard state.isAlive else {
                // Gone. What is known of the attempt decides, before anything is written: first what the child
                // wrote as it left, then the decision that was stored, and only then the file.
                if Operations.acceptedAtExit(attempt, c) { return PassResult([.writePending(ending)], .turningOff) }
                switch attempt.decision {
                case .accepted?, .closing?:
                    return PassResult([.writePending(ending)], .turningOff)
                case .cancelled?, .stale?, .busy?:
                    // The CLI's definite "no" (a cancel that was settled, a busy refusal): the Stop did
                    // not happen, and the child's end is not it.
                    return cleared(.notKnown)
                case .intentWriteFailed?, .superseded?:
                    // A confirmed Stop whose `stopped` the starter itself stored is done; otherwise it did not happen.
                    if op.condition == .confirmed, intentStopped { return PassResult([.writePending(ending)], .turningOff) }
                    return cleared(.notKnown)
                case nil:
                    if acceptedOnFile { return PassResult([.writePending(ending)], .turningOff) }
                    // Unresolved. While a cancel was pending, the user's last word was "do not"; but first
                    // the child's exit record must have been read, since it may carry its acceptance.
                    if op.cancelling, c.obs.exit.isNotKnown { return Starter.unknown("exit-op:\(op.id)", c.now, &timers, "exit") }
                    if op.cancelling { return PassResult([.writePending(nil)], .notKnown) }
                    return PassResult([.writePending(ending)], .turningOff)
                }
            }
            if let decision = attempt.decision {
                switch decision {
                case .accepted, .closing:
                    return PassResult([.writePending(ending)], .turningOff)
                case .busy:
                    return cleared(.busyAsk)
                case .intentWriteFailed:
                    // The CLI could not store its own generation. A confirmed Stop whose `stopped`
                    // the starter itself stored goes on by the forced path; a conditional one asks.
                    if op.condition == .confirmed, intentStopped {
                        ending.forced = true
                        return PassResult([.forcedEnd(target.process), .writePending(ending)], .turningOff)
                    }
                    return cleared(.couldNotSave)
                case .stale, .cancelled:
                    return cleared(.stale)
                case .superseded:
                    if op.supersededOnce { return PassResult([], .needsAttention("superseded")) }
                    var again = op
                    again.supersededOnce = true
                    return PassResult(withNewAttempt(again, c), .turningOff)
                }
            }
            // Alive and undecided, and the file carries the attempt. That alone is not acceptance: a write
            // that became visible and could not be made durable was refused, and the file looks the same.
            // It is acceptance only on evidence that the child is closing: it answers right now with its
            // admission closed (an accepted quit closes admission at once). A child that answers with its
            // admission open refused; one that does not answer says nothing. In both cases the same
            // attempt is asked again, and the CLI answers with the decision it kept.
            if acceptedOnFile, answersClosing(target, c) { return PassResult([.writePending(ending)], .turningOff) }
            if op.cancelling { return PassResult(cancel(attempt, target, c, &timers), .didNotAnswer) }
            // The recorded attempt is sent before the clock is looked at.
            let sending = send(op, attempt, target, c, &timers)
            // Nobody is silent who has not been asked yet.
            if c.obs.heldAttempt == attempt.id { timers.restart("silence:\(attempt.id)", now: c.now) }
            if timers.elapsed("silence:\(attempt.id)", now: c.now) >= Starter.silenceLimit {
                if op.condition == .confirmed {
                    ending.forced = true
                    return PassResult([.forcedEnd(target.process), .writePending(ending)], .turningOff)
                }
                return PassResult(sending, .didNotAnswer)
            }
            return PassResult(sending, .turningOff)

        case .ending:
            if state.isAlive {
                // An acceptance that was read from the file, never from a reply, is withdrawn when the
                // CLI shows that it did not accept: the attempt is asked again.
                if op.forced != true, let attempt = op.attempt, attempt.decision == nil, answersOpen(target, c) {
                    var back = op
                    back.phase = .sent
                    return PassResult([.writePending(back)], .turningOff)
                }
                // A forced end that was started goes on at every pass (its second step is the
                // driver's, 20 s after the first); otherwise the graceful shutdown has its time.
                if op.forced == true || timers.elapsed("ending:\(op.id)", now: c.now) >= Starter.silenceLimit {
                    return PassResult([.forcedEnd(target.process)], .turningOff)
                }
                return PassResult([], .turningOff)
            }
            if !intentStopped {
                return PassResult([.writeIntent(.stopped, operation: op.id, expectedCounter: nil)], .turningOff)
            }
            if let debt = Starter.payDebts(c) { return debt }
            return PassResult([.writePending(nil)], .off)

        default:
            return PassResult([], .needsAttention("stop phase"))
        }
    }

    // MARK: §6.2

    static func noRecipient(_ op: PendingOperation, _ c: Context) -> PassResult {
        let intentStopped = c.intent?.desired == .stopped
        switch op.phase {
        case .recorded:
            if !intentStopped {
                return PassResult([.writeIntent(.stopped, operation: op.id, expectedCounter: nil)], .turningOff)
            }
            var ending = op
            ending.phase = .ending
            return PassResult([.writePending(ending)], .turningOff)

        case .ending:
            if c.ownAlive, let p = c.launch?.process {
                if c.ownReady, let a = c.obs.answering {
                    // It became ready meanwhile: it gets its graceful request.
                    var graceful = op
                    graceful.target = Target(process: p, instanceID: a.instanceID, owned: true)
                    graceful.condition = .confirmed
                    graceful.phase = .recorded
                    return PassResult([.writePending(graceful)], .turningOff)
                }
                return PassResult([.forcedEnd(p)], .turningOff)
            }
            if let debt = Starter.payDebts(c) { return debt }
            return PassResult([.writePending(nil)], .off)

        default:
            return PassResult([], .needsAttention("stop phase"))
        }
    }

    // MARK: §6.4

    static func outside(_ op: PendingOperation, _ target: Target, _ c: Context, _ timers: inout Timers) -> PassResult {
        let state = c.obs.target ?? .cannotTell
        if state == .cannotTell { return PassResult([], .notKnown) }

        /// The Off took effect on the recorded target: record it once.
        func tookEffect() -> PassResult {
            if c.intent?.desired == .running {
                return PassResult([.writeIntent(.stopped, operation: op.id, expectedCounter: c.intent?.counter)], .turningOff)
            }
            return PassResult([.writePending(nil)], .off)
        }

        switch op.phase {
        case .recorded:
            if state == .gone { return tookEffect() }
            if !answers(c, as: target) { return PassResult([.writePending(nil)], .stale) }
            return PassResult(withNewAttempt(op, c), .turningOff)

        case .sent:
            guard let attempt = op.attempt else { return PassResult(withNewAttempt(op, c), .turningOff) }
            if state == .gone {
                // An Off that is known to have been accepted took effect, also when a cancel came after it.
                // Unresolved while cancelling, the user's last word was "do not": nothing is written.
                let known = attempt.decision == .accepted || attempt.decision == .closing
                return (op.cancelling && !known) ? PassResult([.writePending(nil)], .notKnown) : tookEffect()
            }
            if let decision = attempt.decision {
                switch decision {
                case .accepted:
                    // §6.4: a known acceptance is recorded at once; the window shows the owner until it is gone.
                    return tookEffect()
                case .closing:
                    // Someone else's shutdown: stays until the recorded process is gone.
                    return PassResult([], .turningOff)
                case .busy:
                    return PassResult([.writePending(nil)], .busyAsk)
                case .cancelled:
                    return PassResult([.writePending(nil)], .notKnown)
                case .stale, .superseded, .intentWriteFailed:
                    return PassResult([.writePending(nil)], .stale)
                }
            }
            if op.cancelling { return PassResult(cancel(attempt, target, c, &timers), .didNotAnswer) }
            let sending = send(op, attempt, target, c, &timers)
            let silent = timers.elapsed("silence:\(attempt.id)", now: c.now) >= Starter.silenceLimit
            return PassResult(sending, silent ? .didNotAnswer : .turningOff)

        default:
            return PassResult([], .needsAttention("stop phase"))
        }
    }
}
