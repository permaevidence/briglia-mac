import Foundation
import HostKit

/// Scope is the installation's stable identifier. A replacement using the
/// same profile ID must have a different generation, even after a restart.
public struct AssistantTarget: Hashable, Sendable {
    public let installationID: String
    public let profileID: String
    public let generation: String

    public init(installationID: String, profileID: String, generation: String) {
        self.installationID = installationID
        self.profileID = profileID
        self.generation = generation
    }
}

public enum AssistantGridAction: Equatable, Sendable {
    case provider(AssistantTarget)
    case settings(AssistantTarget)
    case retry(AssistantTarget)
    case phones(installationID: String)
    case newAssistant(installationID: String)
}

public struct AssistantGridSnapshot: Sendable {
    public static let capacity = 8

    // Copies of one publication share identity, even with no visible changes
    // between two reads of the roster.
    final class Publication: Sendable {}
    let publication = Publication()

    public enum ExtraLevel: String, Sendable {
        case working, free, off, failed, unknown
    }

    public enum State: Equatable, Sendable {
        /// Preserve the original Driver.monotonicSeconds() read time across
        /// publications. Both working and ready claims need a recent sample.
        case activity(BreeActivity, observedAt: Double?)
        /// A sampled off level describes just this tile, never group power.
        case extra(ExtraLevel, observedAt: Double?)
        /// A confirmed group stop expires with the starter's observation.
        case groupOff(observedAt: Double)
        case unavailable
        case checking
        case starting
        case stopping
        case off
        case failed
        /// It runs, started from Terminal and not by the app.
        case terminal
        /// It runs. Whether it works isn't known while a restart or an update waits.
        case on

        /// Use after checking the owner and the entire roster including revision
        /// and generations. Pass the original pre-request monotonic time and the
        /// current time on that same clock. Reject future samples at the join so
        /// a later redraw cannot make them valid. Never retime on publication.
        public init(extra level: ExtraLevel, observedAt: Double?, now: Double) {
            self = State.extra(level, observedAt: observedAt).current(at: now)
        }

        func current(at now: Double) -> Self {
            switch self {
            case .activity(let sample, let time):
                guard !sample.instance.isEmpty, sample.image >= 0, sample.started >= 0,
                      BreeObservation.isShown(observedAt: time, now: now) else { return .unavailable }
            case .extra(_, let time):
                guard observation.shown(observedAt: time, now: now) != .unavailable else { return .unavailable }
            case .groupOff(let time):
                guard time >= 0, BreeObservation.isShown(observedAt: time, now: now) else { return .unavailable }
            default: break
            }
            return self
        }

        var observation: BreeObservation {
            switch self {
            case .activity(let sample, _): return .activity(sample)
            case .extra(.working, _): return .extra(working: true)
            case .extra(.free, _), .extra(.off, _), .extra(.failed, _): return .extra(working: false)
            case .extra(.unknown, _), .unavailable, .checking: return .unavailable
            case .starting, .stopping, .off, .groupOff, .failed, .terminal, .on: return .inactive
            }
        }

        var observedAt: Double? {
            switch self {
            case .activity(_, let time), .extra(_, let time): return time
            case .groupOff(let time): return time
            default: return nil
            }
        }

        var ready: Bool {
            switch self {
            case .activity(let sample, _): return !sample.working
            case .extra(.free, _): return true
            default: return false
            }
        }

        var isGroupOff: Bool {
            if case .groupOff = self { return true }
            return false
        }

        var didNotStart: Bool {
            if case .extra(.failed, _) = self { return true }
            return self == .failed
        }

        var displaysOff: Bool {
            if case .extra(.off, _) = self { return true }
            return self == .off || isGroupOff
        }

        func label(_ l: L) -> String {
            switch self {
            case .activity, .extra(.working, _), .extra(.free, _):
                return ready ? l("Ready", "Pronto") : l("Working", "Al lavoro")
            case .extra(.unknown, _), .unavailable: return l("Not reachable", "Non raggiungibile")
            case .checking: return l("Checking…", "Verifica…")
            case .starting: return l("Starting…", "Avvio…")
            case .stopping: return l("Turning off…", "Spegnimento…")
            case .off, .groupOff, .extra(.off, _): return l("Off", "Spento")
            case .failed, .extra(.failed, _): return l("Didn't start", "Non si è avviato")
            case .terminal: return l("In Terminal", "Nel Terminale")
            case .on: return l("On", "Acceso")
            }
        }
    }

    public struct Row: Identifiable, Sendable {
        public let id: AssistantTarget
        public let name: String
        public let character: AssistantCharacter
        public let provider: String
        public fileprivate(set) var state: State
        public let canChooseProvider: Bool
        public let canOpenSettings: Bool
        public fileprivate(set) var canRetry: Bool

        public init(id: AssistantTarget, name: String, character: AssistantCharacter, provider: String,
                    state: State, canChooseProvider: Bool, canOpenSettings: Bool, canRetry: Bool) {
            self.id = id
            self.name = name
            self.character = character
            self.provider = provider
            self.state = state
            self.canChooseProvider = canChooseProvider
            self.canOpenSettings = canOpenSettings
            self.canRetry = canRetry
        }
    }

    public let installationID: String
    public let computer: String
    public fileprivate(set) var rows: [Row]
    public let canCreate: Bool
    public let canManagePhones: Bool

    /// Supply one complete, ordered roster. Keep the last known membership
    /// on a partial read and mark the affected observations unavailable.
    public init?(computer: String, rows: [Row], canCreate: Bool, canManagePhones: Bool) {
        guard let scope = rows.first?.id.installationID, !scope.isEmpty, rows.count <= Self.capacity,
              rows.allSatisfy({ $0.id.installationID == scope && !$0.id.profileID.isEmpty && !$0.id.generation.isEmpty }),
              Set(rows.map(\.id.profileID)).count == rows.count else { return nil }
        self.installationID = scope
        self.computer = computer
        self.rows = rows
        self.canCreate = canCreate
        self.canManagePhones = canManagePhones
    }

    func summary(at now: Double, _ l: L, checkingOff: Bool = false) -> String {
        let states = rows.map { $0.state.current(at: now) }
        let working = states.filter { $0.observation.working }.count
        if working > 0 { return l("\(working) working", "\(working) al lavoro") }
        let ready = states.filter(\.ready).count
        if states.contains(.on) {
            let on = states.filter { $0 == .on || $0.ready }.count
            return on == states.count ? l("All on", "Tutti accesi") : l("\(on) on", on == 1 ? "1 acceso" : "\(on) accesi")
        }
        if ready > 0 { return l("\(ready) ready", ready == 1 ? "1 pronto" : "\(ready) pronti") }
        if states.allSatisfy({ $0 == .off }) || states.allSatisfy(\.isGroupOff) {
            return checkingOff ? l("Checking…", "Verifica…") : l("All off", "Tutti spenti")
        }
        let terminal = states.filter { $0 == .terminal }.count
        if terminal > 0 { return l("\(terminal) in Terminal", "\(terminal) nel Terminale") }
        return l("None ready", "Nessuno pronto")
    }

    /// The assistants known before, while nothing was read again. Nothing can be pressed on them yet.
    func beingChecked(asKnown: Bool = false, keeping: (AssistantTarget) -> Bool) -> AssistantGridInput? {
        let kept = rows.filter { $0.id.profileID == "default" || keeping($0.id) }.map {
            Row(id: $0.id, name: $0.name, character: $0.character, provider: $0.provider, state: asKnown ? $0.state : .checking,
                canChooseProvider: false, canOpenSettings: false, canRetry: false)
        }
        guard kept.count > 1, let list = Self(computer: computer, rows: kept, canCreate: false, canManagePhones: false)
        else { return nil }
        return AssistantGridInput(displayOnly: list, rosterRevision: 0)
    }

    public func allows(_ action: AssistantGridAction) -> Bool {
        switch action {
        case .provider(let id): return rows.contains { $0.id == id && $0.canChooseProvider }
        case .settings(let id): return rows.contains { $0.id == id && $0.canOpenSettings }
        case .retry(let id): return rows.contains { $0.id == id && $0.state.didNotStart && $0.canRetry }
        case .phones(let scope): return scope == installationID && canManagePhones
        case .newAssistant(let scope): return scope == installationID && canCreate && rows.count < Self.capacity
        }
    }
}

/// The recipient must revalidate the captured target against current host
/// membership and permissions before acting, including on panel submission.
public struct AssistantGridInput {
    public private(set) var snapshot: AssistantGridSnapshot
    var displayOnly: Bool { rosterRevision != nil }
    private let rosterRevision: Int?
    private let send: (AssistantGridAction) -> Void

    init(displayOnly snapshot: AssistantGridSnapshot, rosterRevision: Int) {
        self.snapshot = snapshot
        self.rosterRevision = rosterRevision
        self.send = { _ in }
    }

    public init(snapshot: AssistantGridSnapshot, send: @escaping (AssistantGridAction) -> Void) {
        self.snapshot = snapshot
        self.rosterRevision = nil
        self.send = send
    }

    private func matchesWindowMain(_ generation: String) -> Bool {
        guard rosterRevision != nil, !snapshot.canCreate, !snapshot.canManagePhones,
              snapshot.rows.allSatisfy({ !$0.canChooseProvider && !$0.canOpenSettings && !$0.canRetry }),
              let main = snapshot.rows.first?.id, main.profileID == "default" else { return false }
        return generation == snapshot.installationID && generation == main.generation
    }

    /// Called only for CompanionPower.off. The down runner has no revision.
    /// Match every stopped or disabled row against the checked display order.
    func projectingWindowDown(from status: Snapshot, now: Double) -> Self {
        guard let generation = status.stored?.runner?.mainGeneration, matchesWindowMain(generation),
              let extras = status.extras, !extras.rows.isEmpty,
              snapshot.rows.dropFirst().elementsEqual(extras.rows, by: {
                  $0.id.profileID == $1.profile && $0.id.generation == $1.generation
              }), let time = status.ownerObservedAt else { return self }
        let state = AssistantGridSnapshot.State.groupOff(observedAt: time).current(at: now)
        var result = self
        for index in snapshot.rows.indices {
            let elsewhere = index > 0 && extras.rows[index - 1].state == "elsewhere"
            result.snapshot.rows[index].state = elsewhere && state != .unavailable ? .terminal : state
        }
        return result
    }

    /// Both a refresh hint and a projection require the same complete,
    /// ordered membership in the independently discovered installation.
    private func matchingWindowActivity(from status: Snapshot, now: Double, kept: Bool = false)
        -> (activity: AssistantDisplayActivity, rosterRevision: Int)? {
        guard let rosterRevision, let activity = status.displayActivity(at: now),
              matchesWindowMain(activity.mainGeneration),
              // After one was added or deleted, the new list and the first status that knows it don't come together.
              kept && activity.revision != rosterRevision || snapshot.rows.dropFirst().elementsEqual(activity.extras, by: {
                  $0.id.profileID == $1.id && $0.id.generation == $1.generation
              }) else { return nil }
        return (activity, rosterRevision)
    }

    /// The list and this status have different numbers: one was read a moment before the other.
    func isUneven(with status: Snapshot) -> Bool {
        matchingWindowActivity(from: status, now: status.ownerObservedAt ?? 0, kept: true).map { $0.activity.revision != $0.rosterRevision } == true
    }

    func newerWindowRevision(from status: Snapshot, now: Double) -> Int? {
        guard let (activity, revision) = matchingWindowActivity(from: status, now: now),
              activity.revision > revision else { return nil }
        return activity.revision
    }

    /// `newest`: a later pass that couldn't check the others. What the first one says of itself there counts.
    /// `kept`: the list is just being read again, or its number and the one of the status don't fit yet. Those
    /// that are in both say how they are, but nothing can be pressed.
    func projectingWindowActivity(from status: Snapshot, now: Double, newest: Snapshot? = nil, kept: Bool = false) -> Self {
        if status.extras?.state == .leaving, let main = status.owner?.runner?.mainGeneration, matchesWindowMain(main) {
            var result = self
            result.snapshot.rows[0].state = Self.main(status, now: now)
            for index in snapshot.rows.indices.dropFirst() { result.snapshot.rows[index].state = .terminal }
            return result
        }
        guard let (activity, revision) = matchingWindowActivity(from: status, now: now, kept: kept),
              kept || activity.revision == revision else { return self }

        // A value copy keeps the publication, targets and action closure.
        // Use the pre-request time for both the join and the grid timeline.
        let observedAt = status.ownerObservedAt
        var result = self
        result.snapshot.rows[0].state = Self.main(status, now: now)
        if let newest, let time = newest.ownerObservedAt, time > now, newest.owner?.instanceID == status.owner?.instanceID {
            let first = Self.main(newest, now: time)
            if first != .unavailable { result.snapshot.rows[0].state = first }
        }
        for index in snapshot.rows.indices.dropFirst() {
            let id = snapshot.rows[index].id
            // This one is new, or its start has failed since: its runner may know that already.
            let later = kept ? (newest ?? status).extras?.rows.first { $0.profile == id.profileID && $0.generation == id.generation } : nil
            guard let extra = activity.extras.first(where: { $0.id == id.profileID && $0.generation == id.generation }) else {
                switch later?.state {
                case "starting": result.snapshot.rows[index].state = .starting
                case "parked": result.snapshot.rows[index].state = .failed
                case "elsewhere": result.snapshot.rows[index].state = .terminal
                default: result.snapshot.rows[index].state = .checking
                }
                continue
            }
            if activity.revision != revision, later?.state == "parked", extra.state != .failed {
                result.snapshot.rows[index].state = .failed
                continue
            }
            guard let level = AssistantGridSnapshot.ExtraLevel(rawValue: extra.state.rawValue) else { return self }
            let runner = status.extras?.rows.first { $0.profile == extra.id && $0.generation == extra.generation }
            result.snapshot.rows[index].state = Self.extra(level, runner, observedAt: observedAt, now: now)
            // Briglia is still trying by itself until it gives up on this one.
            result.snapshot.rows[index].canRetry = activity.revision == revision && level == .failed && runner.map {
                $0.enabled && $0.state == "parked" && $0.canRetry
            } == true
        }
        return result
    }

    /// One that has just been added is still starting when it can't be reached yet.
    func startingAtFirst(_ isNew: (AssistantTarget) -> Bool) -> Self {
        var result = self
        for index in snapshot.rows.indices.dropFirst() where isNew(snapshot.rows[index].id) {
            let state = snapshot.rows[index].state
            if state != .checking, state.observation == .unavailable { result.snapshot.rows[index].state = .starting }
        }
        return result
    }

    /// While a restart or an update waits, the starter doesn't ask after each one. The first assistant answers for
    /// itself and says what the others do. Where it doesn't, they are as they were last known: `said` is its last word
    /// about each one (by generation), and the starter's own list is from before the wait.
    func projectingWindowWaiting(from status: Snapshot, now: Double, said: [String: AssistantDisplayActivity.State]) -> Self {
        if let main = status.owner?.runner?.mainGeneration, !matchesWindowMain(main) { return self }
        var result = projectingWindowFirst(from: status, now: now)
        for index in snapshot.rows.indices.dropFirst() {
            let id = snapshot.rows[index].id
            let runner = status.extras?.rows.first { $0.profile == id.profileID && $0.generation == id.generation }
            let level = status.told(id.profileID, id.generation).flatMap { AssistantGridSnapshot.ExtraLevel(rawValue: $0.rawValue) }
            result.snapshot.rows[index].state = level.map { Self.extra($0, runner, observedAt: status.ownerObservedAt, now: now) }
                ?? Self.lastKnown(said[id.generation], runner?.state)
        }
        return result
    }

    func projectingWindowFirst(from status: Snapshot, now: Double) -> Self {
        if let main = status.owner?.runner?.mainGeneration, !matchesWindowMain(main) { return self }
        var result = self
        let first = Self.main(status, now: now)
        result.snapshot.rows[0].state = first == .unavailable ? .on : first
        return result
    }

    /// The first assistant is started while the others go on, or could not start: they are as the starter last knew them.
    func projectingWindowStart(from status: Snapshot) -> Self {
        if let main = status.stored?.runner?.mainGeneration, !matchesWindowMain(main) { return self }
        var result = self
        result.snapshot.rows[0].state = ["needs_repair", "needs_attention"].contains(status.view) ? .failed : .starting
        for index in snapshot.rows.indices.dropFirst() {
            let row = snapshot.rows[index]
            let runner = status.extras?.rows.first { $0.profile == row.id.profileID && $0.generation == row.id.generation }
            guard runner != nil || row.state == .unavailable else { continue }
            result.snapshot.rows[index].state = Self.lastKnown(nil, runner?.state)
        }
        return result
    }

    /// Each one is on its way until it has a word of its own. After On that is the first one, long before the runner's
    /// word about the others fits to theirs, and also while the list is read again.
    func turning(_ on: Bool, first status: Snapshot?, apart: [String: AssistantGridSnapshot.State], now: Double) -> Self {
        var result = on ? status.map { projectingWindowFirst(from: $0, now: now) } ?? self : self
        for index in snapshot.rows.indices {
            let state = result.snapshot.rows[index].state.current(at: now)
            if state == .terminal || (on ? state.ready || state.observation.working || state.didNotStart : state.displaysOff) { continue }
            result.snapshot.rows[index].state = apart[snapshot.rows[index].id.generation] ?? (on ? .starting : .stopping)
        }
        return result
    }

    private static func lastKnown(_ said: AssistantDisplayActivity.State?, _ runner: String?) -> AssistantGridSnapshot.State {
        // Like `extra`: one in a Terminal of its own is there, and one that is starting looks off until it can answer.
        if let said, runner != "elsewhere", said != .off || runner != "starting" {
            switch said {
            case .free, .working: return .on
            case .off: return .off
            case .failed: return .failed
            case .unknown: break
            }
        }
        switch runner {
        case "running": return .on
        case "starting", "waiting": return .starting
        case "stopping": return .stopping
        case "elsewhere": return .terminal
        case "stopped", "disabled": return .off
        case "parked": return .failed
        default: return .checking
        }
    }

    private static func extra(_ level: AssistantGridSnapshot.ExtraLevel, _ runner: Snapshot.Extras.Row?,
                              observedAt: Double?, now: Double) -> AssistantGridSnapshot.State {
        // Until it can answer, one that is starting looks off or not reachable.
        if runner?.state == "starting", level == .off || level == .unknown { return .starting }
        return runner?.state == "elsewhere" ? .terminal : .init(extra: level, observedAt: observedAt, now: now)
    }

    private static func main(_ status: Snapshot, now: Double) -> AssistantGridSnapshot.State {
        BreeActivity(status.owner).map {
            AssistantGridSnapshot.State.activity($0, observedAt: status.ownerObservedAt).current(at: now)
        } ?? .unavailable
    }

    @MainActor
    func perform(_ action: AssistantGridAction) {
        guard snapshot.allows(action) else { return }
        send(action)
    }
}
