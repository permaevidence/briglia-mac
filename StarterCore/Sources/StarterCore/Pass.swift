import Foundation

// §5.3: one pass. Steps are taken in order; a step either ends the pass or
// lets it continue. Every rule is stated on stored facts and current
// observations, so a new starter process applies the same rule.

public enum StartNeed: String, Sendable { case consent, permissions, channel, notKnown = "not_known" }

public struct Records: Equatable, Sendable {
    public var adoption: Stored<Adoption>
    public var launch: Stored<LaunchRecord>
    public var pending: Stored<PendingOperation>
    public init(adoption: Stored<Adoption>, launch: Stored<LaunchRecord> = .absent, pending: Stored<PendingOperation> = .absent) {
        self.adoption = adoption; self.launch = launch; self.pending = pending
    }
}

public enum Checks {
    /// §7.1. nil is "ok".
    public static func mayStartOrdinary(_ a: Adoption, running: HostStatus?, facts: Facts?) -> StartNeed? {
        if a.hostedEstablished { return nil }
        if !a.hostedConsent { return .consent }
        if a.permissionsPassed == nil { return .permissions }
        let telegram: Bool?, phones: Int?, saved: Bool?, chat: Bool?
        if let r = running {
            chat = r.chat
            telegram = r.telegram; phones = r.phonesPaired; saved = r.phoneSwitchSaved
        } else {
            chat = facts?.chat
            telegram = facts?.telegram; phones = facts?.phonesPaired; saved = facts?.phoneSwitchSaved
        }
        if chat == true || telegram == true { return nil }
        if let p = phones, let s = saved, p >= 1, s { return nil }
        if chat == nil || telegram == nil || phones == nil || saved == nil { return .notKnown }
        return .channel
    }
}

/// What the rules of one pass share.
struct Context {
    var adoption: Adoption
    var launch: LaunchRecord?
    var obs: Observations
    var fresh: Fresh
    /// The starter's own daemon is alive (its launch record is `running`).
    var ownAlive: Bool
    /// It also answers `host_status`.
    var ownReady: Bool

    var intent: Intent? { obs.intent.value }
    var now: Int { obs.now }

    /// A new attempt, with the stored sequence number moved on.
    func newAttempt() -> (Attempt, Effect) {
        var a = adoption
        a.lastSeq = fresh.seq
        return (Attempt(id: fresh.attemptID, seq: fresh.seq), .writeAdoption(a))
    }
}

/// True the first time and then once every `every` seconds.
func due(_ key: String, every: Int, now: Int, _ timers: inout Timers) -> Bool {
    guard let first = timers.firstSeen[key] else { timers.restart(key, now: now); return true }
    if now - first >= every { timers.restart(key, now: now); return true }
    return false
}

public enum Starter {
    public static let readinessLimit = 90
    public static let unknownLimit = 60
    /// Seconds without the app's heartbeat after which its pairing window counts as closed (§7.3).
    public static let pairingHeartbeatLimit = 10
    /// The app's first heartbeat must reach the starter within this many seconds of the pairing start (Beta B §6.1 item 1).
    public static let pairingAcknowledgeLimit = 10
    public static let silenceLimit = 30

    public static func pass(_ records: Records, _ obs: Observations, timers: inout Timers, fresh: Fresh) -> PassResult {
        timers.wake(asleep: obs.asleep, now: obs.now)
        var result = primaryPass(records, obs, timers: &timers, fresh: fresh)
        // Finish the primary operation normally, including any owed sweep.
        // An incomplete extras stop remains retryable after that record clears.
        if result.view == .off || (result.view == .supervised && obs.intent.value?.desired == .stopped &&
                                    obs.answering == nil && !obs.leaseHeld) {
            switch obs.extrasStop {
            case .unneeded, .confirmed: break
            case .checking: result.view = .turningOff
            case .incomplete: result.view = .needsAttention("extras")
            }
        }
        return result
    }

    private static func primaryPass(_ records: Records, _ obs: Observations, timers: inout Timers, fresh: Fresh) -> PassResult {
        // Step 1.
        if obs.shuttingDown { return PassResult([], .notKnown) }

        // Step 2.
        if records.adoption.isNotKnown || records.launch.isNotKnown || records.pending.isNotKnown || obs.intent.isNotKnown {
            return PassResult([], .needsAttention("records"))
        }
        guard let adoption = records.adoption.value else { return PassResult([], .off) }
        let launch = records.launch.value

        // Step 3: the unfinished launch record, then the recorded process.
        if let l = launch {
            let key = "launch-unknown:\(l.nonce)"
            switch LaunchRules.unfinished(l, obs) {
            case .effects(let e):
                return PassResult(e, .starting)
            case .notKnown:
                return unknown(key, obs.now, &timers, "launch")
            case .none:
                break
            }
            if l.phase == .running {
                switch obs.recorded {
                case .gone?:
                    var ended = l
                    ended.phase = .ended
                    ended.endedAt = obs.now
                    return PassResult([.writeLaunch(ended)], .notKnown)
                case .cannotTell?, nil:
                    return unknown(key, obs.now, &timers, "process")
                case .alive?:
                    timers.clear(key)
                    // A held launch whose child is alive is ended before any
                    // operation's rule can see that child as ready.
                    if let h = l.hold, let p = l.process {
                        return PassResult([.forcedEnd(p)], .needsAttention(h.rawValue))
                    }
                }
            }
        }

        // Step 4 is the observation itself.
        let ownAlive = launch?.phase == .running && obs.recorded?.isAlive == true
        let ownReady: Bool = {
            guard ownAlive, let p = launch?.process, let a = obs.answering else { return false }
            return a.isProcess(p)
        }()
        let c = Context(adoption: adoption, launch: launch, obs: obs, fresh: fresh, ownAlive: ownAlive, ownReady: ownReady)

        // Step 5: the pending operation.
        if let op = records.pending.value {
            // A pairing start's own deadlines come before any wait below (Beta B design §6.1 item 1, §7.3).
            if op.kind == .pairing, let r = PairingRules.deadlines(op, c, &timers) { return r }
            // A withdrawn hand-over that its target, still running, answered with a definite "no" (a cancel it confirmed,
            // a refusal) has nothing left to ask of anyone: it is cleared here, as the hand-over step would, before any
            // wait for a supervisor that cannot be told. (A target that cannot be told decides nothing; a gone one is
            // the hand-over step's, and a pairing start's deadlines above.)
            if op.phase == .handover, op.cancelling, let decided = op.attempt?.decision, decided != .accepted,
               let target = op.target, Operations.targetState(target, c).isAlive {
                return PassResult([.writePending(nil)], .notKnown)
            }
            // §11 at the decision, not only at the request: while a supervisor runs the assistants
            // (or that is not known), nothing is asked of a Briglia the starter did not launch.
            if let target = op.target, !target.owned, op.kind == .stop || op.phase == .handover {
                if obs.supervised { return PassResult([.writePending(nil)], .supervised) }
                // Not known is looked at again, and after a minute it is said: the operation stays, and the window
                // has its Cancel. A cancel of something nobody was asked for yet is taken at once.
                if !obs.supervisorSettled {
                    if op.cancelling, op.attempt == nil { return PassResult([.writePending(nil)], .notKnown) }
                    return unknown("supervisor-unknown:\(op.id)", obs.now, &timers, "assistants")
                }
                timers.clear("supervisor-unknown:\(op.id)")
            }
            switch op.kind {
            case .stop:
                return StopRules.pass(op, c, &timers)
            case .start:
                return StartRule.pass(op, c, &timers)
            case .move, .telegram, .restart, .switch:
                return Operations.pass(op, c, &timers)
            case .pairing:
                return PairingRules.pass(op, c, &timers)
            }
        }

        // Steps 6 and 7.
        return standing(c, &timers)
    }

    static func unknown(_ key: String, _ now: Int, _ timers: inout Timers, _ what: String) -> PassResult {
        timers.elapsed(key, now: now) >= unknownLimit ? PassResult([], .needsAttention(what)) : PassResult([], .notKnown)
    }

    /// The readiness limit of §5.2 step 7: the hold is stored before the child is ended.
    static func awaitReadiness(_ c: Context, _ timers: inout Timers) -> PassResult {
        guard let l = c.launch, let p = l.process else { return PassResult([], .notKnown) }
        if timers.elapsed("ready:\(l.nonce)", now: c.now) >= readinessLimit {
            var held = l
            held.hold = .notReady
            if timers.firstSeen["answered:\(l.nonce)"] != nil { held.answered = true }
            return PassResult([.writeLaunch(held), .forcedEnd(p)], .needsAttention(Hold.notReady.rawValue))
        }
        return PassResult([], .starting)
    }

    /// Step 6: no operation is pending.
    static func standing(_ c: Context, _ timers: inout Timers) -> PassResult {
        if c.ownAlive, let l = c.launch, let p = l.process {
            guard c.ownReady, let a = c.obs.answering else { return awaitReadiness(c, &timers) }
            // The limit counts from the last time it answered.
            timers.restart("ready:\(l.nonce)", now: c.now)
            timers.restart("answered:\(l.nonce)", now: c.now)
            if c.intent?.desired != .running || l.purpose == .pairing {
                let stop = PendingOperation(id: c.fresh.operationID, kind: .stop, phase: .recorded,
                                            counterAtRecord: c.intent?.counter ?? 0,
                                            target: Target(process: p, instanceID: a.instanceID, owned: true),
                                            condition: .confirmed, at: c.now)
                return PassResult([.writePending(stop)], .turningOff)
            }
            return PassResult([], .running)
        }
        guard c.intent?.desired == .running else {
            if c.obs.primaryBlocked { return PassResult([], .supervised) }
            if c.obs.answering != nil { return PassResult([], .anotherOwner) }
            // "Off" is claimed only when nobody holds the lease: a holder that does not answer is a
            // Briglia that is starting or between two images, a settings commit, a pairing session.
            if c.obs.leaseNotKnown { return PassResult([], .notKnown) }
            if c.obs.leaseHeld { return PassResult([], .oneMoment(leaseLabel: c.obs.leaseLabel)) }
            return payDebts(c) ?? PassResult([], .off)
        }
        return gate(c, op: nil, purpose: .ordinary, &timers)
    }

    /// G2 alone: an owed sweep, for rules that end in Off.
    static func payDebts(_ c: Context) -> PassResult? {
        guard let l = c.launch, l.owesSweep else { return nil }
        if c.obs.leaseHeld { return PassResult([], .oneMoment(leaseLabel: c.obs.leaseLabel)) }
        return PassResult([.sweep(nonce: l.nonce)], .oneMoment(leaseLabel: nil))
    }

    /// Step 7: the launch gate. An operation that wants the launch stays
    /// pending through every wait; G1, a hold and "Needs repair" clear it.
    static func gate(_ c: Context, op: PendingOperation?, purpose: LaunchPurpose, _ timers: inout Timers) -> PassResult {
        let clear: [Effect] = op == nil ? [] : [.writePending(nil)]
        // §11, then G1.
        let ordinary = purpose == .ordinary && (op == nil || op?.kind == .start || op?.kind == .restart)
        if ordinary && c.obs.checkingSupervisor { return PassResult([], .notKnown) }
        if (ordinary ? c.obs.primaryBlocked : c.obs.supervised) { return PassResult(clear, .supervised) }
        if c.obs.answering != nil { return PassResult(clear, .anotherOwner) }
        // What is not known is looked at again: nothing is launched on it. After a minute it is said.
        if !c.obs.supervisorSettled || c.obs.leaseNotKnown {
            return unknown("gate-unknown", c.now, &timers, c.obs.leaseNotKnown ? "lease" : "assistants")
        }
        timers.clear("gate-unknown")
        // Someone holds the lease and does not answer (a Briglia that is starting, a settings commit,
        // a pairing session): nothing is launched into a held lease; it is looked at again.
        if c.obs.leaseHeld { return PassResult([], .oneMoment(leaseLabel: c.obs.leaseLabel)) }
        // G2.
        if let debt = payDebts(c) { return debt }
        let counter = c.intent?.counter ?? 0
        // G3. Nothing is launched for a pairing window this starter process has not heard from lately (Beta B §6.1):
        // what comes before (the supervisor, the lease, an owed sweep) is carried out all the same.
        if purpose == .pairing {
            guard PairingRules.alive(c) else { return PassResult([], .pairing) }
            return PassResult([.launch(purpose: .pairing, op: op?.id, nonce: c.fresh.nonce, intentCounter: counter, crashes: [])], .starting)
        }
        // G4.
        switch Evidence.decide(counter: counter, launch: c.launch, exit: c.obs.exit, leaseHeld: c.obs.leaseHeld, now: c.now) {
        case .launch:
            let carried = (c.launch?.intentCounter == counter) ? (c.launch?.crashes ?? []) : []
            return PassResult([.launch(purpose: .ordinary, op: op?.id, nonce: c.fresh.nonce, intentCounter: counter, crashes: carried)], .starting)
        case .record(let r):
            return PassResult([.writeLaunch(r)], .starting)
        case .wait:
            return PassResult([], .starting)
        case .waitForLease:
            return PassResult([], .oneMoment(leaseLabel: c.obs.leaseLabel))
        case .hold(let h):
            return PassResult(clear, .needsAttention(h.rawValue))
        case .needsRepair(let why):
            return PassResult(clear, .needsRepair(why))
        case .notKnown:
            let key = "exit-unknown:\(c.launch?.nonce ?? "")"
            return timers.elapsed(key, now: c.now) >= 10 ? PassResult([], .needsAttention("exit")) : PassResult([], .notKnown)
        }
    }
}

/// §7.2 `start`: a press of On or "Try again". One phase, `starting`.
enum StartRule {
    static func pass(_ op: PendingOperation, _ c: Context, _ timers: inout Timers) -> PassResult {
        if IntentRules.newerDecided(c.obs.intent, than: op) {
            return PassResult([.writePending(nil)], .notKnown)
        }
        if !IntentRules.carries(c.obs.intent, operation: op.id, .running) {
            // Nothing is decided for a Mac where another Briglia answers right now: no intent is
            // written that would start one under the app the moment the other leaves (G1, earlier).
            if op.kind == .start && c.obs.checkingSupervisor { return PassResult([], .notKnown) }
            if (op.kind == .start ? c.obs.primaryBlocked : c.obs.supervised) {
                return PassResult([.writePending(nil)], .supervised)
            }
            if c.obs.answering != nil, !c.ownReady { return PassResult([.writePending(nil)], .anotherOwner) }
            // Nor while someone who does not answer yet holds the lease: it may be exactly that.
            if !c.ownAlive {
                // The same bounded wait as the launch gate's: after a minute the window says what is not known.
                if !c.obs.supervisorSettled || c.obs.leaseNotKnown {
                    return Starter.unknown("gate-unknown", c.now, &timers, c.obs.leaseNotKnown ? "lease" : "assistants")
                }
                timers.clear("gate-unknown")
                if c.obs.leaseHeld { return PassResult([], .oneMoment(leaseLabel: c.obs.leaseLabel)) }
            }
            if let need = Checks.mayStartOrdinary(c.adoption, running: c.obs.answering, facts: c.obs.facts) {
                return PassResult([.writePending(nil)], .needs(need))
            }
            return PassResult([.writeIntent(.running, operation: op.id, expectedCounter: op.counterAtRecord)], .starting)
        }
        if c.ownAlive {
            guard c.launch?.op == op.id else { return PassResult([], .starting) }
            guard c.ownReady else { return Starter.awaitReadiness(c, &timers) }
            // The only completion: readiness of the operation's own launch.
            var established = c.adoption
            established.hostedEstablished = true
            let write: [Effect] = established == c.adoption ? [] : [.writeAdoption(established)]
            return PassResult(write + [.writePending(nil)], .running)
        }
        return Starter.gate(c, op: op, purpose: .ordinary, &timers)
    }
}
