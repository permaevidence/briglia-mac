import Foundation

// §5.2: what a pass does with an unfinished launch record, and §5.3's
// evidence rule for an ordinary launch.

public enum LaunchStep: Equatable, Sendable {
    /// The record is `running` or `ended`: nothing to finish.
    case none
    case effects([Effect])
    /// Nothing may be launched; look again. After 60 s: Needs attention.
    case notKnown
}

public enum LaunchRules {
    public static func unfinished(_ record: LaunchRecord, _ obs: Observations) -> LaunchStep {
        var ended = record
        ended.phase = .ended
        ended.endedAt = obs.now
        var neverRan = ended
        neverRan.neverRan = true

        switch record.phase {
        case .running, .ended:
            return .none

        case .launching:
            guard case .complete(let found)? = obs.suspended else { return .notKnown }
            if let first = found.first {
                // One per pass; the record is rewritten only when none is left.
                return .effects(found.count == 1 ? [.killSuspended(first), .writeLaunch(neverRan)] : [.killSuspended(first)])
            }
            return .effects([.writeLaunch(neverRan)])

        case .spawned:
            guard let process = record.process, let state = obs.recorded else { return .notKnown }
            switch state {
            case .cannotTell:
                return .notKnown
            case .gone:
                return .effects([.writeLaunch(record.neverRan ? neverRan : ended)])
            case .alive(stopped: false):
                if record.neverRan { return .effects([.killSuspended(process), .writeLaunch(neverRan)]) }
                var running = record
                running.phase = .running
                return .effects([.writeLaunch(running)])
            case .alive(stopped: true):
                if obs.spawnedByThisStarter, !record.neverRan {
                    var running = record
                    running.phase = .running
                    return .effects([.resume(process), .writeLaunch(running)])
                }
                // An earlier starter's suspended child is never resumed. The
                // mark is stored first, so a death in between still reads
                // as "never ran".
                var marked = record
                marked.neverRan = true
                return .effects([.writeLaunch(marked), .killSuspended(process), .writeLaunch(neverRan)])
            }
        }
    }
}

public enum Evidence: Equatable, Sendable {
    case launch
    /// Store this record (a crash entry, or a hold), then decide again.
    case record(LaunchRecord)
    case wait
    case waitForLease
    case hold(Hold)
    case needsRepair(String)
    case notKnown

    /// One step for each crash of the last ten minutes; the fifth is the hold.
    public static let backoff = [2, 5, 15, 60]
    public static let crashLimit = 5
    public static let crashWindow = 600

    /// G4. `launch` is the latest launch record, already established as ended.
    public static func decide(counter: Int, launch: LaunchRecord?, exit: Stored<ExitRecord>,
                              leaseHeld: Bool, now: Int) -> Evidence {
        guard let l = launch, l.intentCounter == counter, !l.neverRan else { return .launch }
        if let h = l.hold { return .hold(h) }
        if exit.isNotKnown { return .notKnown }
        if let e = exit.value, e.nonce == l.nonce {
            switch e.reason {
            case .startFailed: return .needsRepair("start_failed")
            case .reexec: return .needsRepair("reexec")
            case .leaseHeld, .pairingWait: return leaseHeld ? .waitForLease : .launch
            case .signal, .handover: return .launch
            case .stop: return .notKnown
            }
        }
        // No exit record for this launch: a crash, counted once per nonce.
        guard let entry = l.crashes.first(where: { $0.nonce == l.nonce }) else {
            // Older crashes count for nothing any more, so the list does not keep them.
            var r = l
            r.crashes = l.crashes.filter { now - $0.at < crashWindow } + [CrashEntry(nonce: l.nonce, at: now)]
            return .record(r)
        }
        let recent = l.crashes.filter { entry.at - $0.at < crashWindow }
        if recent.count >= crashLimit {
            var r = l
            r.hold = .crashLoop
            return .record(r)
        }
        let delay = backoff[min(recent.count - 1, backoff.count - 1)]
        return now >= entry.at + delay ? .launch : .wait
    }
}
