import Foundation
import StarterCore

/// What the window's looks for a leftover starter found.
public enum LeftoverLook: Equatable, Sendable {
    /// The installed build answers, or there is nothing the window can do.
    case settled
    /// Nothing to show. Look again.
    case later
    /// The installed build is about to take over.
    case restarting
    case waitingForIdle
    /// It did not take over. Only a restart of the Mac does it now.
    case restartMac
}

/// What one window remembers between those looks.
public final class LeftoverMemory: @unchecked Sendable {
    static let tries = 3, pause: TimeInterval = 30, answerBound: TimeInterval = 60
    var installed: String?
    /// The starter that was asked to hand over by itself, and the one that was ended.
    var asked: String?
    var ended: String?
    var endedAt: Date?
    var count = 0
    var silentSince: Date?
    /// Since when it can't be found out whether they are free, or the first assistant doesn't answer.
    var unsureSince: Date?
    /// The last question to the first assistant whether it can end, and whether it had work left.
    var questionAt: Date?
    var busy = false
    public init() {}

    func unsure(_ now: Date, _ look: LeftoverLook) -> LeftoverLook {
        let since = unsureSince ?? now
        unsureSince = since
        return now.timeIntervalSince(since) < Self.answerBound ? look : .restartMac
    }
}

extension UpdateSwapper {
    /// An app dragged into Applications leaves its predecessor's starter running, and no record says so. That starter no
    /// longer finds its own file there and stops recognising the other assistants: the window shows the first one alone,
    /// without its chat. launchd starts the installed build as soon as the old one has ended.
    public func leftoverPass(installed: URL, starter: UpdateStarter, memory m: LeftoverMemory) async -> LeftoverLook {
        guard let hold = UpdateLockHold.take(paths, limit: 0) else { return .later }
        defer { hold.release() }
        let journal = UpdateTransactionFile.read(paths)
        guard !journal.isNotKnown else { return .later }
        // An update under way hands over by its own rules.
        guard journal.value?.unfinished != true, await starter.enabled() else { return .settled }
        if m.installed == nil, case .pair(let build) = identity(installed) { m.installed = build.starter }
        guard let hash = m.installed, UpdateProducts.isCDHash(hash) else { return .settled }

        let host = Flavor.peerRequirement(identifier: Flavor.hostLabel)
        if await starter.request(host + " and cdhash H\"\(hash)\"", .snapshot) != nil { return .settled }
        let other = host + " and !(cdhash H\"\(hash)\")"
        guard let reply = await starter.request(other, .snapshot) else {
            // Neither build answers: it may be starting, or not be running at all.
            let since = m.silentSince ?? now()
            m.silentSince = since
            guard now().timeIntervalSince(since) < LeftoverMemory.answerBound else { return m.ended == nil ? .settled : .restartMac }
            return m.ended == nil ? .later : .restarting
        }
        m.silentSince = nil
        guard reply.code == "ok", let s = reply.snapshot, s.recordsReadable, !s.shuttingDown else { return m.unsure(now(), .later) }
        // Another starter of another build came up: launchd starts a different copy of the app. Ending it again is no use.
        if let last = m.ended ?? m.asked, s.starter ?? "" != last { return .settled }

        let several = s.owner?.runner?.hasExtras == true && s.owner?.supervisor == true
        if let pending = s.pending {
            if pending.kind == "stop" {
                // An Off can wait for what the old starter no longer sees.
                if several { return await endLeftover(s, .several, starter, other, m, hold) }
                return s.owner == nil && s.desired == "running" ? m.unsure(now(), .later) : .later
            }
            // A hand-over it recorded before the app was replaced can be stuck: it no longer finds the way to the others.
            if pending.stuckHandover { return m.unsure(now(), .later) }
            m.unsureSince = nil
            return .later
        }
        let id = s.starter ?? ""
        // Asked once. Afterwards it was cancelled, and it stays that way until the window opens again.
        guard m.asked != id else { return .settled }
        // The old starter would ask a running engine only whether it is idle, and a command in the background would be cut
        // off. The window asks for the same as in an update.
        if let owner = s.owner, s.ownerIsOwnChild, UpdateStarter.canAnswer(owner) {
            return await endLeftover(s, several ? .several : .alone, starter, other, m, hold)
        }
        // Not seen doesn't mean that it doesn't run: one missed answer, and the old starter would find it again right after.
        if s.desired == "running", s.owner == nil || (!s.ownerIsOwnChild && s.launch != nil) {
            guard starter.launched(paths)?.gone == true else { return m.unsure(now(), .later) }
            // It may not start the first one again beside others it can't see.
            if s.owner == nil { return await endLeftover(s, .gone, starter, other, m, hold) }
        }
        // Off, an engine from before the question, or one that somebody else started: the old starter makes way by itself.
        let answer = await starter.request(other, .beginSwitch)
        if answer?.code == "recorded" {
            m.asked = id
            return .later
        }
        return answer?.code == "refused" && answer?.refusal == "supervised" ? .later : m.unsure(now(), .later)
    }

    private enum First { case several, alone, gone }

    private func endLeftover(_ before: Snapshot, _ first: First, _ starter: UpdateStarter, _ requirement: String,
                             _ m: LeftoverMemory, _ hold: UpdateLockHold) async -> LeftoverLook {
        if let at = m.endedAt, now().timeIntervalSince(at) < LeftoverMemory.pause { return .restarting }
        guard m.count < LeftoverMemory.tries else { return .restartMac }
        var asked: (Snapshot, UpdateStarter.Roster?)?
        switch first {
        case .several: if let (s, roster) = await sameRunners(starter, requirement, before) { asked = (s, roster) }
        case .alone: if let s = await sameFirst(starter, requirement, before), s.owner?.supervisor != true { asked = (s, nil) }
        case .gone: break
        }
        guard first == .gone || (asked != nil && asked?.0.pending == before.pending) else { return m.unsure(now(), .waitingForIdle) }
        guard await starter.enabled() else { return .settled }
        if let (s, roster) = asked {
            let started = Driver.monotonicSeconds()
            let work = starter.work(s, roster: roster)
            guard work.state != .notKnown, AssistantDisplayActivity.fresh(started, now: Driver.monotonicSeconds()) else {
                return m.unsure(now(), .waitingForIdle)
            }
            // An update of the engine waits for the same moment. It goes first.
            guard work.state == .idle, !work.updating else {
                m.unsureSince = nil
                return .waitingForIdle
            }
        }
        guard hold.claim(for: paths) else { return .later }
        defer { hold.unclaim() }
        let recorded = JSONFile.read(PendingOperation.self, at: paths.pending)
        guard before.pending == nil ? recorded == .absent : recorded.value?.id == before.pending?.id else { return .later }
        // An Off is the user's own wish. It only waits for what the old starter can no longer see.
        if before.pending == nil {
            if let at = m.questionAt, now().timeIntervalSince(at) < LeftoverMemory.pause {
                return m.busy ? .waitingForIdle : m.unsure(now(), .waitingForIdle)
            }
            let answer = starter.mayEnd(asked, paths)
            m.questionAt = now()
            m.busy = answer == .busy
            guard answer == .accepted else {
                if answer == .notKnown { return m.unsure(now(), .waitingForIdle) }
                m.unsureSince = nil
                return .waitingForIdle
            }
            m.questionAt = nil
        }
        m.unsureSince = nil
        m.ended = before.starter
        m.endedAt = now()
        m.count += 1
        // Its normal shutdown ends the first assistant, which the installed build starts again. The others go on.
        _ = starter.tools.run("/bin/launchctl", ["kill", "SIGTERM", "gui/\(getuid())/\(Flavor.hostLabel)"], 5)
        return .restarting
    }
}
