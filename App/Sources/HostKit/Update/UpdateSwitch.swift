import Foundation

/// What the window can learn about the starter. Each request gets a fresh connection with exactly the requirement
/// supplied here. Losing a reply is evidence of neither a different build nor a failed launch.
public struct UpdateStarter: Sendable {
    public var enabled: @Sendable () async -> Bool
    public var request: @Sendable (String, HostRequest) async -> HostReply?
    public var launches: @Sendable () -> Launches?
    public var restore: @Sendable () async -> Bool
    #if DRIVER
    var injectMismatch: @Sendable () -> Bool = { VMRun.take("proof_c") }
    #endif

    public init(enabled: @escaping @Sendable () async -> Bool,
                request: @escaping @Sendable (String, HostRequest) async -> HostReply?,
                launches: @escaping @Sendable () -> Launches?, restore: @escaping @Sendable () async -> Bool) {
        self.enabled = enabled; self.request = request; self.launches = launches; self.restore = restore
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
    case done, waiting, damaged, reopen, keptPrevious, replacementFailed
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
            if t.phase == .rolledBack, t.replacement != PlacementObject.at(app) { return result }
            return result == .rolledBack ? .rolledBack : .damaged
        }
        return result
    }

    /// One pass at launch or from the window's poll. Nobody waits for idle under the lock. A busy lock (for example
    /// while the starter recovers) leaves the window a pass to make later. Only the file lock spans an await.
    public func windowPass(installed: URL, starter: UpdateStarter) async -> UpdateSwitchResult {
        guard let hold = UpdateLockHold.take(paths, limit: 0) else { return .waiting }
        defer { hold.release() }
        guard let recovery = recover(installed: installed, holding: hold) else { return .waiting }
        if recovery == .damaged { return .damaged }
        guard case .value(var t) = UpdateTransactionFile.read(paths), t.installed == installed.path else { return .done }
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
                return recovery == .rolledBack || t.replacement == PlacementObject.at(installed) ? .replacementFailed : .done
            }
            if t.restoreStarter == true { return await restore(&t, starter) }
            return recovery == .rolledBack && t.swapBacks > 0 ? .reopen : .done
        }
        guard recovery == .awaitingStarter else { return .waiting }
        return await proveStarter(&t, starter, holding: hold)
    }

    private func proveStarter(_ t: inout UpdateTransaction, _ starter: UpdateStarter, holding hold: UpdateLockHold) async -> UpdateSwitchResult {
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
            if t.switchedAt != nil, !markSwitched(&t) { return .waiting }
            guard let snapshot = reply.snapshot, snapshot.recordsReadable, snapshot.pending == nil else { return .waiting }
            // The starter can exit before the reply. Save the baseline before asking, and pin the request too.
            if t.starterRuns == nil, let runs = starter.launches()?.runs {
                t.starterRuns = runs
                guard UpdateTransactionFile.write(t, paths) else { return .waiting }
            }
            guard await starter.enabled() else { return waitDisabled(&t) }
            // A lost reply, "nothing" or a refusal leaves both copies. Next pass authenticates again and asks
            // again only if the previous starter still answers with no pending operation.
            if await starter.request(previous, .beginSwitch)?.code == "recorded" {
                _ = markSwitched(&t)
            }
            return .waiting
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
        switch rollbackStarter(&t, reason: failed ? "starter_launches" : "proof_c", holding: hold) {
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
        guard UpdateIdentity.at(URL(fileURLWithPath: t.installed)) == .pair(t.previous.pair) else { return .damaged }
        // SMAppService resolves the agent in the caller's bundle. The displaced window has
        // lost that bundle. Leave restoreStarter on disk for the restored build, even on retry.
        guard policy.buildSequence == t.previous.sequence, policy.buildVersion == t.previous.version else { return .reopen }
        // Record eligibility before unregistering. A failed register can leave the item
        // absent even across a window restart. An item disabled before recovery stays so.
        if t.registrationStarted != true, await starter.enabled() {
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
