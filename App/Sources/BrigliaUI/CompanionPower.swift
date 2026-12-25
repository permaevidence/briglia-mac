import Foundation
import HostKit

/// Interpret the starter's proof for presentation only. The driver still
/// checks the installation, intent and actual processes at each operation.
enum CompanionPower {
    case supervised, terminal, checking, unavailable, running, stopping, incomplete, off

    static func fresh(_ s: Snapshot, now: Double) -> Bool {
        guard s.recordsReadable, s.observed == true, s.adoptionAbsent != true,
              !s.shuttingDown, !s.ownerOutdated, !s.leaseNotKnown,
              let a = s.adoption, !a.executable.isEmpty, !a.dataRoot.isEmpty,
              let starter = s.starter, !starter.isEmpty, let pass = s.pass, pass > 0,
              let begun = s.begun, begun >= pass else { return false }
        return BreeObservation.isFresh(observedAt: s.ownerObservedAt, now: now)
    }

    /// How long an answer of our own first assistant is enough for an Off.
    static let answerStands = 30.0

    /// Off needs only our own first assistant, not the others and not its update report. Its last answer
    /// may be a little old: the starter looks at everything again before it sends anything.
    static func offPossible(_ s: Snapshot, enabled: Bool, now: Double) -> Bool {
        guard enabled, let at = s.ownerObservedAt, at <= now, now - at <= answerStands, fresh(s, now: at),
              let extras = s.extras, let owner = s.owner, !owner.instanceID.isEmpty, owner.ownerKind == "host",
              s.ownerIsOwnChild, s.ownerParentedHere == true, s.desired == "running", s.pending == nil else { return false }
        return extras.state == .checking || extras.state == .unavailable ||
            resolve(s, enabled: enabled, now: at, reported: false) == .running
    }

    /// Our own first assistant stopped unexpectedly and is started again after a wait.
    static func startsAgain(_ s: Snapshot) -> Bool {
        guard s.pending == nil, s.desired == "running", let launch = s.launch else { return false }
        return launch.phase == "ended" && launch.crashes > 0 && launch.hold == nil && (s.view == "starting" || s.view == "one_moment")
    }

    /// Our own first assistant is started while the others run: after a crash, a restart or an update of this app.
    static func startsBeside(_ s: Snapshot) -> Bool {
        guard s.owner == nil, !s.ownerOutdated, s.desired == "running", s.pending.map({ $0.kind == "start" }) ?? true,
              let extras = s.extras, extras.state != .foreign, extras.ownedSupervisor || s.stored?.supervisor == true,
              s.view != "supervised", s.view != "another_owner", s.launch?.hold == nil else { return false }
        return s.launch?.phase != "running" || s.view == "starting"
    }

    /// It could not be started yet, because nothing clear is known about the runner of the others. It is tried again.
    static func startsLater(_ s: Snapshot) -> Bool {
        (s.startTries ?? 0) > 0 && startsBeside(s)
    }

    /// `reported`: the first assistant's update report must be there too.
    static func resolve(_ s: Snapshot, enabled: Bool, now: Double, reported: Bool = true) -> Self? {
        guard let extras = s.extras else { return nil }
        let owner = s.owner
        let supervisor = owner == nil ? s.stored?.supervisor : owner?.supervisor
        // A runner remembered as ours, or not looked at yet, is being checked. Any other belongs to someone else.
        let ours = (extras.ownedSupervisor || extras.state == .checking) && (owner == nil || s.ownerIsOwnChild)
        let blocked: Self = (supervisor == true || s.stored?.supervisor == true) && !ours ? .supervised : .checking
        if s.view == "supervised" || owner?.ownerKind == "supervised" || extras.state == .foreign {
            return .supervised
        }
        if startsLater(s) { return .checking }
        guard enabled, fresh(s, now: now), let a = s.adoption else { return blocked }

        if let owner {
            // A standalone Terminal primary cannot prove ownership of a
            // runner. Preserve its normal move / hand-over, never a mixed one.
            guard s.stored == nil, s.leaseHeld, owner.hostAPI == 1, !owner.instanceID.isEmpty,
                  owner.dataRoot?.utf8.elementsEqual(a.dataRoot.utf8) == true else { return blocked }
            if !s.ownerIsOwnChild {
                guard ["terminal_chat", "terminal_daemon"].contains(owner.ownerKind),
                      s.ownerParentedHere != true, supervisor == false, !extras.ownedSupervisor,
                      s.view == "another_owner" || s.pending != nil,
                      extras.state == .unavailable || extras.state == .incomplete,
                      extras.rows.isEmpty, extras.revision == nil else { return blocked }
                return .terminal
            }
        }

        guard let counter = s.intentCounter, counter > 0,
              a.hostedEstablished || (a.hostedConsent && a.permissionsPassed != nil),
              let supervisor else { return blocked }
        if let owner {
            guard s.ownerParentedHere == true, owner.ownerKind == "host", !owner.tty,
                  s.launch?.phase == "running", s.launch?.purpose == "ordinary", s.launch?.hold == nil,
                  owner.intentCounter == counter, owner.registry == true, owner.runner?.api == 1,
                  let main = owner.runner?.mainGeneration, let hasExtras = owner.runner?.hasExtras,
                  owner.capabilities?.contains("unified_updates") == true,
                  owner.updates?.executable?.utf8.elementsEqual(a.executable.utf8) == true,
                  let image = owner.image, image > 0, owner.pid > 0, owner.startTime > 0
            else { return blocked }
            if reported {
                guard owner.updates?.managed == true, owner.updates?.generation != nil,
                      let at = owner.updates?.hostReportAt, at >= 0, at <= s.at, s.at - at < 86_400 else { return blocked }
            }
            if s.desired == "stopped" { return .stopping }
            guard s.desired == "running" else { return blocked }
            switch extras.state {
            case .running:
                guard supervisor, extras.ownedSupervisor,
                      extras.consistent(main: main, hasExtras: hasExtras),
                      extras.rows.allSatisfy({ ["starting", "running", "waiting", "parked", "stopped",
                                                "disabled", "stopping", "elsewhere"].contains($0.state) })
                else { return blocked }
            case .down:
                // The primary may be on while all workers are disabled.
                guard !supervisor, extras.consistent(main: main, hasExtras: hasExtras),
                      extras.confirmedDown else { return blocked }
            case .leaving:
                guard !supervisor, hasExtras else { return blocked }
            case .checking: return .checking
            case .unavailable: return supervisor ? .supervised : .unavailable
            default: return blocked
            }
            guard owner.admissionOpen, s.lastError == nil,
                  (s.view == "running" && s.pending == nil) ||
                    (s.view == "waiting_idle" && s.pending?.phase == "handover" &&
                     s.pending?.targetOwned == true && s.pending?.cancelling == false)
            else { return .checking }
            return .running
        }

        guard !s.ownerIsOwnChild, s.ownerParentedHere != true, !s.leaseHeld,
              s.launch == nil || s.launch?.phase == "ended",
              let stored = s.stored, stored.hostAPI == 1, stored.registry == true,
              stored.dataRoot?.utf8.elementsEqual(a.dataRoot.utf8) == true,
              stored.runner?.api == 1, let main = stored.runner?.mainGeneration,
              let hasExtras = stored.runner?.hasExtras, s.storedIsRecent
        else { return blocked }
        if s.desired == "running", extras.state == .checking { return .checking }
        guard s.desired == "stopped" else { return blocked }
        switch extras.state {
        case .down where !supervisor && extras.confirmedDown && extras.consistent(main: main, hasExtras: hasExtras) &&
            s.view == "off" && s.pending == nil && s.lastError == nil:
            return .off
        case .incomplete where s.view == "needs_attention" && s.viewDetail == "extras" &&
            s.pending == nil && s.lastError == nil:
            // Retry asks the driver to observe again. Even an outstanding
            // obligation with no surviving ownership proof can need this.
            return .incomplete
        case .stopping, .checking: return .stopping
        default: return blocked
        }
    }
}

extension Snapshot {
    /// What starts and stops the others can stay on after the last of them was deleted. Nobody else is there only
    /// when its list is empty and Briglia says so too. While the first assistant is down, a recent look says it.
    var firstIsAlone: Bool {
        guard let extras else { return true }
        let facts = owner == nil ? (storedIsRecent ? stored?.runner : nil) : owner?.runner
        return extras.rows.isEmpty && facts?.hasExtras == false
    }

    var storedIsRecent: Bool { storedAt.map { (-1...15).contains(Double(at) - $0.timeIntervalSince1970) } == true }

    enum Work { case idle, unknown, running }

    /// Off turns all of them off, so a task of any of them counts. One that can't be read may have one.
    func work(at now: Double) -> Work {
        if owner?.taskActive == true { return .running }
        guard let extras else { return .idle }
        if extras.state == .leaving || (extras.rows.isEmpty && owner?.runner?.hasExtras != false) { return .unknown }
        // One that is open in a Terminal of its own goes on after Off.
        let read = (displayActivity(at: now)?.extras ?? []).filter { entry in
            !extras.rows.contains { $0.profile == entry.id && $0.state == "elsewhere" }
        }
        if read.contains(where: { $0.state == .working }) { return .running }
        let unread = extras.rows.contains { row in
            guard !row.atRest else { return false }
            return !read.contains { $0.id == row.profile && $0.generation == row.generation && $0.state != .unknown }
        }
        return unread ? .unknown : .idle
    }

    /// Nobody was working when this status was read, and only its age leaves that open. The next one says it.
    func isIdleButOld(at now: Double) -> Bool {
        work(at: now) == .unknown && work(at: BreeObservation.shownAt(ownerObservedAt, now: now)) == .idle
    }

    /// A restart waits for work to end, or an update is under way. The starter then checks nothing about the others.
    var waits: Bool {
        if pending != nil { return WindowModel.waitingLine(pending, L(.en)) != nil }
        guard let updates else { return false }
        return updates.explicitlyIdle != true || updates.appStepWanted != nil || engineSubmissionID != nil || appStepInProgress != nil
    }

    /// What the first assistant says of another one while something waits.
    func told(_ profile: String, _ generation: String) -> AssistantDisplayActivity.State? {
        waitingActivity?.extras.first { $0.id == profile && $0.generation == generation }?.state
    }

    /// An update waits until all of them are free. True as long as one of the others isn't known to be.
    var othersMayWork: Bool {
        guard let rows = extras?.rows, !rows.isEmpty else { return owner?.runner?.hasExtras == true }
        return rows.contains { !$0.atRest && told($0.profile, $0.generation) != .free }
    }
}

private extension Snapshot.Extras.Row {
    var atRest: Bool { ["waiting", "parked", "stopped", "disabled", "elsewhere"].contains(state) }
}

private extension Snapshot.Extras {
    func consistent(main: String, hasExtras: Bool) -> Bool {
        guard hasExtras == !rows.isEmpty, rows.count < AssistantGridSnapshot.capacity,
              Set(rows.map(\.profile)).count == rows.count,
              Set([main.lowercased()] + rows.map { $0.generation.lowercased() }).count == rows.count + 1
        else { return false }
        return rows.allSatisfy { !$0.profile.isEmpty && !$0.generation.isEmpty }
    }

    var confirmedDown: Bool {
        state == .down && !ownedSupervisor && revision == nil &&
            rows.allSatisfy { !$0.canRetry && ($0.state == "elsewhere" || $0.state == ($0.enabled ? "stopped" : "disabled")) }
    }
}

extension Action {
    var isPowerRequest: Bool {
        switch self {
        case .start, .stop, .askBusy, .turnOffAnyway, .retry: return true
        default: return false
        }
    }
}

extension HostRequest {
    var isCompanionOperation: Bool {
        switch self {
        case .start, .stop, .stopAnyway, .retry, .retryExtra, .setConsent: return true
        default: return false
        }
    }
}

/// Scope a question to the installation and the primary it was about.
/// Consent can change between the question and its acknowledgement.
struct CompanionTarget: Equatable {
    let starter: String?
    let executable: Data
    let root: Data
    let installation: String?
    let intent: Int?
    let instance: String?
    let image: Int?
    let main: String?

    /// The same Briglia, whether or not it was started anew meanwhile.
    func sameBriglia(as other: CompanionTarget?) -> Bool {
        guard let other else { return false }
        return executable == other.executable && root == other.root && installation == other.installation && main == other.main
    }

    init?(_ s: Snapshot?) {
        guard let s, let adoption = s.adoption else { return nil }
        starter = s.starter
        executable = Data(adoption.executable.utf8)
        root = Data(adoption.dataRoot.utf8)
        installation = s.installationID
        intent = s.intentCounter
        instance = s.owner?.instanceID
        image = s.owner?.image
        main = s.owner?.runner?.mainGeneration ?? s.stored?.runner?.mainGeneration
    }
}

/// A pass number alone would invalidate a button on every poll. Keep the
/// facts that must survive a refresh, including the *displayed* revision.
struct AssistantRetryBasis: Equatable {
    let target: CompanionTarget
    let adoption: Snapshot.AdoptionFacts
    let pid: Int32
    let started: Int
    let generation: Int
    let extras: Snapshot.Extras

    init?(_ snapshot: Snapshot?, now: Double) {
        guard let s = snapshot, let adoption = s.adoption, let owner = s.owner,
              s.pending == nil, s.view == "running", s.engineSubmissionID == nil, s.appStepInProgress == nil,
              owner.updates?.explicitlyIdle == true, owner.updates?.active == nil,
              owner.updates?.activeUnreadable != true, owner.updates?.appStepWanted == nil,
              let generation = owner.updates?.generation, let target = CompanionTarget(s),
              let extras = s.extras, extras.state == .running, let revision = extras.revision,
              extras.rows.contains(where: {
                  $0.enabled && $0.state == "parked" && $0.canRetry &&
                      HostRequest.retryExtra(profile: $0.profile, generation: $0.generation, revision: revision).withinBounds
              }),
              CompanionPower.resolve(s, enabled: true, now: now) == .running else { return nil }
        self.target = target
        self.adoption = adoption
        pid = owner.pid
        started = owner.startTime
        self.generation = generation
        self.extras = extras
    }

    func matches(_ roster: AssistantGridSnapshot, installationID: String, revision: String) -> Bool {
        guard extras.revision == revision, roster.installationID.utf8.elementsEqual(installationID.utf8),
              !roster.computer.isEmpty, roster.rows.allSatisfy({ !$0.name.isEmpty }),
              roster.rows.first?.id.generation == target.main,
              roster.rows.count == extras.rows.count + 1,
              Set(roster.rows.map { $0.id.generation.lowercased() }).count == roster.rows.count
        else { return false }
        let members = Set(roster.rows.dropFirst().map(\.id))
        return members == Set(extras.rows.map {
            AssistantTarget(installationID: installationID, profileID: $0.profile, generation: $0.generation)
        })
    }
}
