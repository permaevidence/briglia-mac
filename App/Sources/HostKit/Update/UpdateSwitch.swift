import Foundation
import StarterCore

/// What the window can learn about the starter. Each request gets a fresh connection with exactly the requirement
/// supplied here. Losing a reply is evidence of neither a different build nor a failed launch.
public struct UpdateStarter: Sendable {
    public var enabled: @Sendable () async -> Bool
    public var request: @Sendable (String, HostRequest) async -> HostReply?
    public var launches: @Sendable () -> Launches?
    public var restore: @Sendable () async -> Bool
    package typealias Roster = (revision: Int, generations: [String: String])
    package var roster: @Sendable (Snapshot) -> Roster? = { _ in nil }
    var status: @Sendable (Snapshot) -> [String: Any]? = { UpdateStarter.liveStatus($0) }
    var makeWay: @Sendable (Snapshot) -> MakeWay = { UpdateStarter.liveMakeWay($0) }
    /// The first assistant as the starter launched it. A signal to the starter reaches no other process.
    var launched: @Sendable (HostPaths) -> (first: ProcessIdentity, gone: Bool)? = { paths in
        JSONFile.read(LaunchRecord.self, at: paths.launch).value?.process.map { ($0, Proc.state(of: $0) == .gone) }
    }
    var tools = UpdateTools.system
    #if DRIVER
    var injectMismatch: @Sendable () -> Bool = { VMRun.take("proof_c") }
    #endif

    public init(enabled: @escaping @Sendable () async -> Bool,
                request: @escaping @Sendable (String, HostRequest) async -> HostReply?,
                launches: @escaping @Sendable () -> Launches?, restore: @escaping @Sendable () async -> Bool) {
        self.enabled = enabled; self.request = request; self.launches = launches; self.restore = restore
    }

    // The displaced starter has forgotten the runner. Its published snapshot
    // can identify First, but even a new XPC connection can return old activity.
    private static func liveStatus(_ s: Snapshot) -> [String: Any]? {
        ask(s, ["type": "host_status", "display_activity_api": 1], expecting: "host_status_result", limit: 2)
    }

    enum MakeWay { case accepted, busy, notKnown }

    /// Where the displaced starter doesn't ask, or asks for less, the window puts the question to the first assistant itself.
    /// Only the engine knows all of its work: commands and agents in the background, messages still to be sent.
    /// After its yes it takes in nothing new and ends by itself. A signal then only joins that.
    private static func liveMakeWay(_ s: Snapshot) -> MakeWay {
        guard let owner = s.owner, canAnswer(owner) else { return .notKnown }
        let attempt = Attempt(id: UpdateNotice.freshID(), seq: Int(Date().timeIntervalSince1970 * 1000))
        guard let reply = ask(s, ["type": "quit", "attempt": attempt.id, "seq": attempt.seq, "instance_id": owner.instanceID,
                                  "intent": "handover", "condition": "update_ready"], expecting: "quit_result", limit: 6),
              let decision = Driver.quitDecision(reply, attempt: attempt) else { return .notKnown }
        switch decision {
        case .accepted, .closing: return .accepted
        case .busy: return .busy
        default: return .notKnown
        }
    }

    static func canAnswer(_ owner: OwnerStatus) -> Bool {
        owner.ownerKind == "host" && owner.capabilities?.contains("unified_updates") == true
    }

    private static func ask(_ s: Snapshot, _ body: [String: Any], expecting type: String, limit: Double) -> [String: Any]? {
        guard let a = s.adoption, let owner = s.owner, let image = Proc.image(of: owner.pid),
              Spawn.cdhash(of: image, runningFile: a.executable) != nil else { return nil }
        let result = AppSocket.request(body, on: DataRoot(a.dataRoot).socket, expecting: type, ref: UpdateNotice.freshID(),
            limit: limit, verifyPeer: { fd in
                guard let peer = AppSocket.peer(fd), !peer.stopped, peer.pid == owner.pid,
                      peer.startTime == owner.startTime, peer.ppid > 1 else { return false }
                return Proc.image(of: peer.pid) == image
            })
        // An answer about work must come from what still runs. After its yes the engine may be gone already.
        guard case .success(let reply) = result, type == "quit_result" || Proc.image(of: owner.pid) == image else { return nil }
        return reply
    }

    /// The last look before the old starter is ended. Only the engine's own yes counts, and only for the process that said it.
    /// `nil` for `s`: the first assistant was gone already, and still has to be.
    func mayEnd(_ s: (Snapshot, Roster?)?, _ paths: HostPaths) -> MakeWay {
        func undisturbed() -> Bool { JSONFile.read(PendingOperation.self, at: paths.pending) == .absent }
        guard undisturbed() else { return .busy }
        guard let (s, roster) = s else { return launched(paths)?.gone == true ? .accepted : .notKnown }
        switch work(s, roster: roster).state {
        case .working: return .busy
        case .notKnown: return .notKnown
        case .idle: break
        }
        let answer = makeWay(s)
        guard answer == .accepted else { return answer }
        // The answer can take seconds. An Off recorded meanwhile goes first, and a new first assistant has to be asked itself.
        guard undisturbed(), let first = launched(paths)?.first, s.owner?.core.isProcess(first) == true else { return .notKnown }
        return .accepted
    }

    enum Work { case idle, working, notKnown }

    /// What the assistants do now. `updating`: the engine is being updated, or takes nothing new. Without a roster no
    /// others run beside the first one.
    func work(_ s: Snapshot, roster: Roster?) -> (state: Work, updating: Bool) {
        guard let first = s.owner, let reply = status(s),
              reply["error"] == nil, reply["refused"] == nil,
              reply["ok"] == nil || JSONValue.bool(reply["ok"]) == true,
              let owner = OwnerStatus.decode(reply), owner.ownerKind == "host", owner.pid == first.pid,
              owner.startTime == first.startTime, owner.instanceID == first.instanceID,
              (owner.image ?? 0) > 0, owner.image == first.image, owner.dataRoot == s.adoption?.dataRoot,
              (owner.supervisor == true) == (roster != nil), owner.runner == first.runner, let state = owner.activity?.state,
              let task = JSONValue.bool((reply["task"] as? [String: Any])?["active"]) else { return (.notKnown, false) }
        let updating = !owner.admissionOpen || owner.updates.map { $0.explicitlyIdle != true } == true
        // The report about the others is optional and can be missing. Work of the first one is known without it.
        if state == .working || task { return (.working, updating) }
        guard let roster else { return (state == .idle ? .idle : .notKnown, updating) }
        guard let activity = AssistantDisplayActivity(reply["display_activity"]),
              activity.mainGeneration == owner.runner?.mainGeneration,
              activity.mainGeneration == roster.generations["default"], activity.revision == roster.revision,
              activity.extras.count + 1 == roster.generations.count,
              activity.extras.allSatisfy({ roster.generations[$0.id] == $0.generation }) else { return (.notKnown, updating) }
        if activity.extras.contains(where: { $0.word == "working" }) { return (.working, updating) }
        // The display maps unrecognised words to off. Here they must block.
        return (activity.extras.allSatisfy { ["free", "off", "failed"].contains($0.word) } ? .idle : .notKnown, updating)
    }

    /// The run already in progress at the switch belongs to the baseline. A subsequent run still starting or
    /// answering cannot be counted as failed. An unknown job state gives no evidence at all.
    public struct Launches: Sendable, Equatable {
        public let runs: Int
        public let ended: Int

        public static func read(using tools: UpdateTools) -> Launches? {
            let job = tools.run("/bin/launchctl", ["print", "gui/\(getuid())/\(Flavor.hostLabel)"], 5)
            guard job.status == 0 else { return nil }
            let lines = job.output.components(separatedBy: "\n")
            guard let stateLine = lines.first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("state = ") }) else { return nil }
            let indent = String(stateLine.prefix(while: { $0.isWhitespace }))
            func field(_ name: String) -> String? {
                let prefix = indent + name + " = "
                let values = lines.filter { $0.hasPrefix(prefix) }
                guard values.count == 1 else { return nil }
                return String(values[0].dropFirst(prefix.count))
            }
            guard let count = field("runs"), let runs = Int(count), runs >= 0, let state = field("state") else { return nil }
            switch state {
            case "running" where runs > 0: return Launches(runs: runs, ended: runs - 1)
            case "waiting", "spawn scheduled", "not running":
                guard field("pid") == nil else { return nil }
                return Launches(runs: runs, ended: runs)
            default: return nil
            }
        }
    }
}

public enum UpdateSwitchResult: Equatable, Sendable {
    case done, waiting, waitingForIdle, damaged, reopen, keptPrevious, replacementFailed
    /// It can't be found out whether the old starter may end. A restart of the Mac does it.
    case restartMac
}

/// What one window remembers between its passes.
public final class SwitchMemory: @unchecked Sendable {
    /// Right after an update of the engine the old starter may only need a moment to find the other assistants again.
    static let patience: TimeInterval = 20
    static let answerBound: TimeInterval = 60
    var refusedSince: Date?
    var unsureSince: Date?
    var handedOverSince: Date?
    /// The engine's last answer.
    var busy = false
    public init() {}

    /// The old starter has recorded the hand-over and asks the engine by itself. "Busy" can take as long as it wants: the
    /// engine has work, which is not always seen. But it can also be unable to ask, or get no answer.
    func handedOver(_ pending: Snapshot.Pending?, _ now: Date) -> UpdateSwitchResult {
        refusedSince = nil
        if pending?.stuckHandover == true { return unsure(now, .waiting) }
        unsureSince = nil
        // Something the user asked for goes first.
        guard pending?.kind ?? "switch" == "switch" else { return .waiting }
        let since = handedOverSince ?? now
        handedOverSince = since
        return now.timeIntervalSince(since) < Self.answerBound ? .waiting : .waitingForIdle
    }

    func unsure(_ now: Date, _ result: UpdateSwitchResult = .waitingForIdle) -> UpdateSwitchResult {
        let since = unsureSince ?? now
        unsureSince = since
        return now.timeIntervalSince(since) < Self.answerBound ? result : .restartMac
    }
}

extension UpdateSwapper {
    /// Only a normal starter in its enclosing app recovers. A starter moved out by its own failed proof yields
    /// to launchd, which starts the restored copy. Proof C belongs to the window.
    public func starterStart(executable: URL) -> UpdateRecovery {
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard app.pathExtension == "app", app.appendingPathComponent(UpdateStagedCheck.starterPath).path == executable.path
        else { return .nothing }
        let result = recover(installed: app)
        // launchd may try again after a failed proof. Never start the driver in the damaged object,
        // or in a replacement which has yet to pass A and B while the updater holds the lock.
        if let t = UpdateTransactionFile.read(paths).value, t.installed == app.path, t.replacement != nil,
           ![.verified, .switched, .complete].contains(t.phase) {
            if t.phase == .rolledBack, t.replaced != PlacementObject.at(app) { return result }
            return result == .rolledBack ? .rolledBack : .damaged
        }
        return result
    }

    /// One pass at launch or from the window's poll. Nobody waits for idle under the lock. A busy lock (for example
    /// while the starter recovers) leaves the window a pass to make later. Only the file lock spans an await.
    public func windowPass(installed: URL, starter: UpdateStarter, memory: SwitchMemory) async -> UpdateSwitchResult {
        guard let hold = UpdateLockHold.take(paths, limit: 0) else { return .waiting }
        defer { hold.release() }
        closeOvertaken(installed, holding: hold)
        guard let recovery = recover(installed: installed, holding: hold) else { return .waiting }
        if recovery == .damaged { return .damaged }
        guard case .value(var t) = UpdateTransactionFile.read(paths), t.installed == installed.path else { return .done }
        if t.overtaken == true { return t.phase == .rolledBack && t.restoreStarter == true ? await restore(&t, starter) : .done }
        // A starter may already have found the damage and made the record final.
        if t.phase == .damaged { return .damaged }
        if t.phase == .complete {
            if t.replacement != nil {
                guard durable(t) else { return .waiting }
                return finishReplacement(&t)
            }
            // Power may have gone after "complete" but before the last identity check and removal.
            if otherLook(t) == .pair(t.previous.pair), UpdateIdentity.at(installed) == .pair(t.new.pair), durable(t) {
                removeOwnStaging(t)
            }
            return .done
        }
        if t.phase == .rolledBack {
            if t.replacement != nil {
                _ = cleanReplacement(t)
                return recovery == .rolledBack || t.replaced == PlacementObject.at(installed) ? .replacementFailed : .done
            }
            if t.restoreStarter == true { return await restore(&t, starter) }
            return recovery == .rolledBack && t.swapBacks > 0 ? .reopen : .done
        }
        guard recovery == .awaitingStarter else { return .waiting }
        return await proveStarter(&t, starter, memory, holding: hold)
    }

    /// Someone whose update got stuck downloads the next version and puts it in Applications by hand. The record knows
    /// neither of its programs, but it is this window's own build, genuine and newer than both: the app is in order, and a
    /// starter that still runs is a leftover one. How the update itself ended stays true, because the engine is told so:
    /// it is done only if the exchange surely happened. The other copy stays until the next update, it may be running.
    private func closeOvertaken(_ installed: URL, holding hold: UpdateLockHold) {
        guard case .value(var t) = UpdateTransactionFile.read(paths), t.installed == installed.path, t.replacement == nil,
              t.overtaken != true, t.unfinished || t.phase == .damaged || t.restoreStarter == true, let previous = t.previous,
              policy.buildSequence > max(t.new.sequence, previous.sequence),
              case .pair(let pair) = identity(installed), pair != t.new.pair, pair != previous.pair,
              isThisProcess(pair.app, policy.appRequirement), hold.claim(for: paths) else { return }
        defer { hold.unclaim() }
        if t.unfinished {
            switch otherLook(t) {
            case .pair(t.new.pair): t.phase = .rolledBack
            case .pair(previous.pair): t.phase = .complete
            default: t.phase = t.phase == .verified || t.phase == .switched ? .complete : .damaged
            }
        }
        t.overtaken = true
        _ = UpdateTransactionFile.write(t, paths)
    }

    private func proveStarter(_ t: inout UpdateTransaction, _ starter: UpdateStarter, _ m: SwitchMemory,
                              holding hold: UpdateLockHold) async -> UpdateSwitchResult {
        guard await starter.enabled() else { return waitDisabled(&t) }

        let new = t.new.starterCDHash, old = t.previous?.starterCDHash
        guard UpdateProducts.isCDHash(new), old.map({ UpdateProducts.isCDHash($0) }) ?? (t.replacement != nil) else { return .damaged }
        let host = Flavor.peerRequirement(identifier: Flavor.hostLabel)
        let current = host + " and cdhash H\"\(new)\""
        let previous = old.map { host + " and cdhash H\"\($0)\"" }
        #if DRIVER
        // Make the real, authenticated reply observable only on the neither-build
        // probe when injecting a mismatch. All other observations stay live.
        let request = starter.request
        let currentReply = await request(current, .snapshot)
        let injectedMismatch = currentReply != nil && starter.injectMismatch()
        var starter = starter
        starter.request = { requirement, operation in
            if requirement == current && operation == .snapshot { return injectedMismatch ? nil : currentReply }
            let reply = await request(requirement, operation)
            if injectedMismatch && operation == .snapshot && requirement.hasPrefix(host + " and !(") { return currentReply }
            return reply
        }
        #endif
        // Authentication first. Even without a hand-over (a logout, for instance), this is proof C.
        if await starter.request(current, .snapshot) != nil {
            #if DRIVER
            VMRun.proved("C")
            #endif
            guard await starter.enabled() else { return waitDisabled(&t) }
            guard hold.claim(for: paths) else { return .waiting }
            defer { hold.unclaim() }
            guard markSwitched(&t) else { return .waiting }
            return complete(&t)
        }

        if let previous, old != new, let reply = await starter.request(previous, .snapshot) {
            // A missed reply on an earlier pass may have been transient. The old starter still has time to
            // finish its task, however long that takes.
            if t.starterRestarts != 3 || reply.snapshot?.pending != nil {
                if t.switchedAt != nil, !markSwitched(&t) { return .waiting }
            }
            guard reply.code == "ok", let snapshot = reply.snapshot, snapshot.recordsReadable else { return m.unsure(now(), .waiting) }
            guard snapshot.pending == nil else { return m.handedOver(snapshot.pending, now()) }
            // The starter can exit before the reply. Save the baseline before asking, and pin the request too.
            if t.starterRuns == nil, let runs = starter.launches()?.runs {
                t.starterRuns = runs
                guard UpdateTransactionFile.write(t, paths) else { return .waiting }
            }
            guard await starter.enabled() else { return waitDisabled(&t) }
            // Only this specific refusal can lead to a restart. A missing
            // reply always leaves the job alone.
            let answer = await starter.request(previous, .beginSwitch)
            if answer?.code == "recorded" { _ = markSwitched(&t) }
            if answer?.code == "recorded" || answer?.snapshot?.pending != nil { return m.handedOver(answer?.snapshot?.pending, now()) }
            m.handedOverSince = nil
            // The first assistant has ended, perhaps after a yes that this window missed. Beside others it can't see the
            // old starter may not start it again. While it is gone there is nothing to interrupt.
            let ended = snapshot.owner == nil && starter.launched(paths)?.gone == true
            guard answer?.code == "refused", needsRestart(t.previous.version), ended || answer?.refusal == "supervised" else {
                m.refusedSince = nil
                return m.unsure(now(), .waiting)
            }
            let since = m.refusedSince ?? now()
            m.refusedSince = since
            guard now().timeIntervalSince(since) >= SwitchMemory.patience else { return .waiting }
            return await restartPrevious(&t, starter, previous, snapshot, ended: ended, m, holding: hold)
        }

        // Two missed replies do not establish a mismatch. The answering image must positively exclude both hashes.
        let neither = old.map { host + " and !(cdhash H\"\(new)\" or cdhash H\"\($0)\")" }
            ?? (host + " and !(cdhash H\"\(new)\")")
        let mismatch = await starter.request(neither, .snapshot) != nil
        guard await starter.enabled() else { return waitDisabled(&t) }
        // The window may have been closed throughout the hand-over. Keep the pre-request count, but give
        // proof C five minutes from the first observed absence. An unreadable count cannot extend that wait.
        let observed = now()
        let since = t.switchedAt ?? observed
        let expired = observed.timeIntervalSince(since) >= 300
        let launches = mismatch || expired ? nil : starter.launches()
        guard markSwitched(&t, since: since, baseline: launches?.runs) else { return .waiting }
        let failed = launches.map { $0.ended - max(0, t.starterRuns ?? $0.runs) >= 3 } ?? false
        guard mismatch || failed || expired else { return .waiting }
        guard await starter.enabled() else { return waitDisabled(&t) }
        // A replacement has no trusted starter to switch back to, even for an identical version.
        if t.replacement != nil {
            t.phase = .damaged
            UpdateTransactionFile.write(t, paths)
            return .damaged
        }
        #if DRIVER
        if injectedMismatch && mismatch { VMRun.proved("C mismatch rollback") }
        #endif
        return await failedProof(&t, starter, reason: failed ? "starter_launches" : "proof_c", holding: hold)
    }

    private func needsRestart(_ version: String) -> Bool {
        #if DRIVER
        if version == "1.0.1" { return true }
        #endif
        // Every starter since 0.1.6 looks after other assistants, and so can refuse because of them. Since 0.1.8 it
        // still knows itself after the exchange. But an update of the engine right before makes it forget them, and
        // the exchange can come before it has found them again.
        return UpdateProducts.isVersion(version) && version.compare("0.1.6", options: .numeric) != .orderedAscending
    }

    private func restartPrevious(_ t: inout UpdateTransaction, _ starter: UpdateStarter, _ previous: String, _ before: Snapshot,
                                 ended: Bool, _ m: SwitchMemory, holding hold: UpdateLockHold) async -> UpdateSwitchResult {
        let started = Driver.monotonicSeconds()
        var asked: (Snapshot, UpdateStarter.Roster?)?
        if ended { m.unsureSince = nil } else {
            guard before.owner?.runner?.hasExtras == true, before.owner?.supervisor == true,
                  let (s, roster) = await sameRunners(starter, previous, before), s.pending == nil else { return m.unsure(now()) }
            let work = starter.work(s, roster: roster).state
            guard work == .idle else {
                if t.switchedAt != nil { _ = markSwitched(&t) }
                if work == .notKnown { return m.unsure(now()) }
                m.unsureSince = nil
                return .waitingForIdle
            }
            asked = (s, roster)
        }
        guard await starter.enabled() else { return waitDisabled(&t) }
        // On a slow Mac an answer can always come too late to rely on.
        guard AssistantDisplayActivity.fresh(started, now: Driver.monotonicSeconds()),
              JSONFile.read(PendingOperation.self, at: paths.pending) == .absent else { return m.unsure(now()) }
        let attempts = t.starterRestarts ?? 0
        let observed = now()
        if attempts >= 3 {
            let since = t.switchedAt ?? observed
            guard markSwitched(&t, since: since), observed.timeIntervalSince(since) >= 300 else { return .waiting }
            return await failedProof(&t, starter, reason: "proof_c", holding: hold)
        }
        guard attempts >= 0, t.starterRestartAt.map({ observed.timeIntervalSince($0) >= 30 }) ?? (attempts == 0) else {
            return m.unsureSince != nil ? m.unsure(observed) : m.busy ? .waitingForIdle : .waiting
        }
        guard hold.claim(for: paths) else { return .waiting }
        defer { hold.unclaim() }
        t.starterRestarts = attempts + 1
        t.starterRestartAt = observed
        t.phase = .switched
        t.switchedAt = attempts == 2 ? observed : nil
        guard UpdateTransactionFile.write(t, paths), stopAt?("restartRequested") != true else { return .waiting }
        // A directory flush can take time. If work began meanwhile, or the engine still has some of its own, it is left alone.
        let answer = starter.mayEnd(asked, paths)
        m.busy = answer == .busy
        guard answer == .accepted else {
            // Nothing was ended, so it doesn't count. A lost answer may have been a yes: then the first assistant is gone soon.
            t.starterRestarts = attempts == 0 ? nil : attempts
            t.switchedAt = nil
            _ = UpdateTransactionFile.write(t, paths)
            if answer == .notKnown { return m.unsure(observed) }
            m.unsureSince = nil
            return .waitingForIdle
        }
        m.unsureSince = nil
        // KeepAlive starts the installed build after the old starter's normal
        // shutdown. Only its recorded child receives SIGTERM. Proof C still
        // requires a separate authenticated reply, whatever launchctl says.
        _ = starter.tools.run("/bin/launchctl", ["kill", "SIGTERM", "gui/\(getuid())/\(Flavor.hostLabel)"], 5)
        return .waiting
    }

    /// A second reading of the same starter with the same assistants, and the list they must match to count as idle.
    func sameRunners(_ starter: UpdateStarter, _ requirement: String, _ before: Snapshot) async -> (Snapshot, UpdateStarter.Roster)? {
        guard before.ownerIsOwnChild, let roster = starter.roster(before),
              let s = await sameFirst(starter, requirement, before), s.owner?.supervisor == true else { return nil }
        return (s, roster)
    }

    /// The same starter with the same first assistant.
    func sameFirst(_ starter: UpdateStarter, _ requirement: String, _ before: Snapshot) async -> Snapshot? {
        guard let id = before.starter, !id.isEmpty, before.ownerIsOwnChild, before.ownerParentedHere == true,
              let reply = await starter.request(requirement, .snapshot), reply.code == "ok", let s = reply.snapshot,
              s.starter == id, s.observed == true, s.recordsReadable, !s.shuttingDown,
              s.adoption == before.adoption, s.adoption != nil, s.ownerIsOwnChild, s.ownerParentedHere == true,
              s.owner?.instanceID == before.owner?.instanceID, s.owner?.runner == before.owner?.runner else { return nil }
        return s
    }

    private func failedProof(_ t: inout UpdateTransaction, _ starter: UpdateStarter, reason: String,
                             holding hold: UpdateLockHold) async -> UpdateSwitchResult {
        switch rollbackStarter(&t, reason: reason, holding: hold) {
        case .rolledBack: return await restore(&t, starter)
        case .damaged: return .damaged
        case .failed, .verified: return .waiting
        }
    }

    /// Claim the lock again after the last reply. Save the registration still owed before the
    /// exchange so even recovery of a swap-back whose phase write was lost knows to finish it.
    private func rollbackStarter(_ t: inout UpdateTransaction, reason: String, holding hold: UpdateLockHold) -> Result {
        guard hold.claim(for: paths) else { return .failed("lock") }
        defer { hold.unclaim() }
        t.restoreStarter = true
        guard UpdateTransactionFile.write(t, paths) else { return .failed("record") }
        return swapBack(&t, reason: reason)
    }

    /// The user's choice stands. Neither time nor launches across a disable or an unregister count together.
    private func waitDisabled(_ t: inout UpdateTransaction) -> UpdateSwitchResult {
        _ = markSwitched(&t, disabled: true)
        return .waiting
    }

    private func markSwitched(_ t: inout UpdateTransaction, since: Date? = nil, baseline: Int? = nil, disabled: Bool = false) -> Bool {
        let before = t
        t.phase = .switched
        t.switchedAt = since
        if let baseline { t.starterRuns = min(t.starterRuns ?? baseline, baseline) }
        if disabled { t.starterRuns = nil }
        return t == before || UpdateTransactionFile.write(t, paths)
    }

    /// The peer may have taken time to answer. Check both places again before making the record final, then
    /// check the previous copy and the folder once more in removeOwnStaging.
    private func complete(_ t: inout UpdateTransaction) -> UpdateSwitchResult {
        guard recoveryDecision(t) == .awaitingStarter else {
            t.phase = .damaged
            UpdateTransactionFile.write(t, paths)
            return .damaged
        }
        t.phase = .complete
        guard UpdateTransactionFile.write(t, paths) else { return .waiting }
        if t.replacement != nil { return finishReplacement(&t) }
        removeOwnStaging(t)
        return .done
    }

    /// No intent is saved or replayed. The restored starter reads the current one on its own first pass.
    private func restore(_ t: inout UpdateTransaction, _ starter: UpdateStarter) async -> UpdateSwitchResult {
        guard t.overtaken == true || UpdateIdentity.at(URL(fileURLWithPath: t.installed)) == .pair(t.previous.pair) else { return .damaged }
        // SMAppService resolves the agent in the caller's bundle. The displaced window has
        // lost that bundle. Leave restoreStarter on disk for the restored build, even on retry.
        guard t.overtaken == true || (policy.buildSequence == t.previous.sequence && policy.buildVersion == t.previous.version)
        else { return .reopen }
        // While an old starter still runs, registering it again would end it without asking its assistants. launchd starts
        // the newer copy as soon as it has ended, and `leftoverPass` ends it with the question.
        if t.overtaken == true, await starter.enabled(), starter.launches().map({ $0.ended < $0.runs }) ?? true { t.registrationStarted = false }
        // Record eligibility before unregistering. A failed register can leave the item
        // absent even across a window restart. An item disabled before recovery stays so.
        else if t.registrationStarted != true, await starter.enabled() {
            t.registrationStarted = true
            guard UpdateTransactionFile.write(t, paths) else { return .waiting }
        }
        if t.registrationStarted == true, !(await starter.restore()) { return .waiting }
        t.registrationStarted = nil
        t.restoreStarter = nil
        guard UpdateTransactionFile.write(t, paths) else { return .waiting }
        return .done
    }
}
