import Foundation

/// The last full answer of the hosted first assistant. A pass that could not
/// check everything, and shows nothing against it, leaves it standing. It keeps
/// the time it was read, so what needs a fresh answer still expires.
package struct CheckedAnswer: Sendable {
    private var last: Snapshot?
    /// The last full answer, while the newest pass could not check everything.
    package private(set) var held: Snapshot?

    package init() {}

    package mutating func take(_ s: Snapshot?) {
        held = nil
        guard let s else { last = nil; return }
        let time = s.ownerObservedAt ?? 0
        if AssistantCreationHost.Primary(s, now: time) != nil,
           s.displayActivity(at: time) != nil || last?.displayActivity == nil {
            last = s
        } else if let last, Self.stands(last, through: s) {
            held = last
        } else {
            last = nil
        }
    }

    /// Fills in only what the newest pass could not say, then compares as usual.
    /// Anything it did say and that differs is proof.
    private static func stands(_ old: Snapshot, through s: Snapshot) -> Bool {
        guard let time = old.ownerObservedAt, let primary = AssistantCreationHost.Primary(old, now: time),
              let known = old.owner, s.displayActivity == nil,
              s.extras?.ownedSupervisor == old.extras?.ownedSupervisor else { return false }
        if let new = s.extras, let extras = old.extras {
            guard new.state == extras.state || new.state == .running || new.state == .checking,
                  new.rows.elementsEqual(extras.rows, by: { $0.profile == $1.profile && $0.generation == $1.generation })
            else { return false }
        }
        var filled = s
        filled.ownerObservedAt = time
        if var owner = s.owner {
            // A runner that has only just come up is still being proven.
            if owner.supervisor == nil || (known.supervisor == false && s.extras?.state == .checking) {
                owner.supervisor = known.supervisor
            }
            if owner.runner == nil || (owner.runner?.hasExtras == nil &&
                (owner.runner?.mainGeneration ?? known.runner?.mainGeneration) == known.runner?.mainGeneration) {
                owner.runner = known.runner
            }
            guard owner.supervisor == known.supervisor, owner.runner == known.runner,
                  owner.registry == nil || owner.registry == known.registry,
                  owner.updates?.generation == nil || owner.updates?.generation == known.updates?.generation
            else { return false }
            filled.owner = owner
        } else {
            filled.owner = known
            filled.ownerIsOwnChild = true
            filled.ownerParentedHere = true
            filled.stored = nil
            filled.adoption?.cliVersion = old.adoption?.cliVersion
            if ["starting", "not_known", "one_moment"].contains(s.view) { filled.view = "running" }
        }
        return primary.stands(in: filled)
    }
}
