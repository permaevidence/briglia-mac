import Darwin
import Foundation
import StarterCore

/// What is remembered of the runner. It is kept until there is proof against
/// it: "could not look just now" is no proof. It is never a launch permit, and
/// every command is checked afresh just before it is sent.
struct RunnerLifecycle {
    // Keep the full snapshot out of line, including in retries and display
    // observations. Replacing a scope still leaves earlier values intact.
    indirect enum Scope: Equatable {
        case standard(RunnerContext, RunnerBinding.Local)

        init(context: RunnerContext, local: RunnerBinding.Local) {
            self = .standard(context, local)
        }

        var standardContext: RunnerContext? {
            switch self {
            case .standard(let context, _): return context
            }
        }

        var local: RunnerBinding.Local {
            switch self {
            case .standard(_, let local): return local
            }
        }

        var intent: Intent {
            switch self {
            case .standard(let context, _): return context.intent
            }
        }

        /// Everything that says which runner this is. The choice, a recorded
        /// operation and the update report's number move while it stays the same.
        func sameRunner(as other: Self) -> Bool {
            guard case .standard(let a, let x) = self, case .standard(let b, let y) = other else { return false }
            return a.adoption.adoptionID == b.adoption.adoptionID && a.adoption.executable == b.adoption.executable &&
                a.adoption.dataRoot == b.adoption.dataRoot && a.mainGeneration == b.mainGeneration && a.cdhash == b.cdhash &&
                a.ordinaryVersion == b.ordinaryVersion && a.ownership == b.ownership && a.suspended == b.suspended &&
                a.owner?.instance == b.owner?.instance && a.owner?.image == b.owner?.image &&
                x.support == y.support && x.data == y.data && x.host == y.host && x.lock == y.lock &&
                x.sameProgram(as: y) && x.primary == y.primary
        }

        mutating func setSupervisor(_ active: Bool) {
            switch self {
            case .standard(var context, let local):
                context.supervisor = active
                self = .standard(context, local)
            }
        }
    }

    var scope: Scope?
    var reply: RunnerReply?
    var revision: String?
    var armed: String?
    var nextCheck = 0.0
    /// Checks in a row without an answer. They make the next ones rarer and never end them.
    var failures = 0
    var mutations = 0
    var confirming = false
    /// The CLI said clearly that this runner is not ours, or refused it at launch.
    var ended = false
    var incompleteLaunch: RunnerAction?
    var requiresCheck = false
    /// When the last look that found all of them off began.
    var lookedAt: Double?
    /// With all of them off, the app asked for one more look.
    var lookWanted = false

    var idleForDisplay: Bool {
        failures == 0 && mutations == 0 && !confirming && incompleteLaunch == nil
    }

    func sameDisplayStatus(as original: Self) -> Bool {
        scope == original.scope && reply == original.reply && revision == original.revision &&
            armed == original.armed && nextCheck == original.nextCheck && requiresCheck == original.requiresCheck &&
            idleForDisplay && original.idleForDisplay
    }

    var exhausted: Bool { ended || (mutations >= 3 && !confirming) }

    /// The last check was answered. A reply kept through a failed one is only shown, never acted on.
    var answered: Bool { failures == 0 && !confirming }

    /// The CLI said that all are off, as chosen. Nothing is left to do.
    var settledOff: Bool { scope?.intent.desired == .stopped && reply?.confirmedDown == true && answered }

    var instance: String? {
        switch reply {
        case .running(let id, _), .stopping(let id, _): return id
        default: return nil
        }
    }

    var rows: [RunnerRow] {
        switch reply {
        case .running(_, let rows), .stopping(_, let rows), .unknown(let rows),
             .absent(let rows), .stopped(let rows): return rows
        default: return []
        }
    }

    /// The CLI's start on an active endpoint only changes its armed
    /// counter. Only retry can unpark a worker. An unqualified unknown
    /// has no rows and grants no authority, even for a recovery drain.
    func next(now: Double, canStart: Bool) -> RunnerAction? {
        if settledOff { return lookWanted ? .status() : nil }
        guard let intent = scope?.intent, !exhausted else { return nil }
        if now >= nextCheck { return .status() }
        guard answered else { return nil }
        if intent.desired == .stopped {
            if let instance { return .stop(instance: instance) }
            if case .unknown(let rows) = reply, !rows.isEmpty { return .drain }
            if reply == .terminal(leaving: false) { return .drain }
        } else if canStart {
            switch reply {
            case .running(let id, let rows) where armed != id && rows.contains(where: { $0.enabled }):
                return .start
            case .absent(let rows), .unknown(let rows):
                if rows.contains(where: { $0.enabled }) { return .start }
            default: break
            }
        }
        return nil
    }

    mutating func receive(_ answer: RunnerReply, action: RunnerAction, now: Double) {
        // All were off. Such a look only says who is open in a Terminal of its own. Without an answer, or with one
        // that doesn't fit, nothing changes and nothing is done. Discovery notices a new runner.
        if settledOff, action.verb == "status", !answer.confirmedDown { return }
        // A runner that appears after a start without an answer is that start. It is not sent again.
        let launched = confirming && instance == nil && scope?.intent.desired == .running
        revision = nil
        if answer == .refused(.incomplete), action == .start || action == .drain {
            incompleteLaunch = action
        }
        if action == .start || action == .drain || action.verb == "stop" { mutations += 1 }
        func unanswered() {
            failures += 1
            nextCheck = now + Double(1 << min(5, failures))
        }
        switch answer {
        case .running(let id, _):
            incompleteLaunch = nil
            if action == .start || launched { armed = id }
            if armed == id { mutations = 0 }
            scope?.setSupervisor(true)
            revision = UpdateNotice.freshID()
        case .stopping:
            scope?.setSupervisor(true)
            if scope?.intent.desired == .running {
                reply = answer
                confirming = false
                return unanswered()
            }
        case .stopped, .absent:
            scope?.setSupervisor(false)
            armed = nil
        case .unknown(let children) where !children.isEmpty && action.verb == "status":
            armed = nil
        case .terminal:
            // It ends by itself: at an Off, or once nobody works after a move from Terminal.
            scope?.setSupervisor(false)
            armed = nil
            if action.verb != "status" { incompleteLaunch = nil }
        case .foreign:
            armed = nil
            ended = true
        default:
            // No answer. What was known stays; only a check may follow. Asked
            // for one instance, "stale" is an answer: it is not that one.
            if answer == .refused(.stale), action.verb == "status", action.instance != nil { (reply, armed) = (nil, nil) }
            if case .status = action { return unanswered() }
            confirming = true
            nextCheck = now + Double(1 << min(5, failures))
            return
        }
        reply = answer
        confirming = false
        failures = 0
        nextCheck = now + (answer == .terminal(leaving: true) ? 2 : 10)
    }

    /// The same runner under a new choice, operation or report number.
    mutating func move(to next: Scope) {
        let decided = next.intent != scope?.intent
        if exhausted || (decided && instance == nil) {
            self = Self(scope: next, requiresCheck: true)
            return
        }
        if decided {
            (armed, incompleteLaunch) = (nil, nil)
            (mutations, failures, confirming) = (0, 0, false)
        }
        if decided || next.standardContext?.owner != scope?.standardContext?.owner { (revision, nextCheck) = (nil, 0) }
        scope = next
    }

    /// Asked for by the user: check at once, with nothing forgotten.
    mutating func lookAgain() {
        if exhausted || scope == nil { self = Self() } else { (failures, nextCheck) = (0, 0) }
    }

    func retry(profile: String, generation: String, revision expected: String) -> RunnerAction? {
        guard expected == revision else { return nil }
        return retryTarget(profile: profile, generation: generation)
    }

    private func retryTarget(profile: String, generation: String) -> RunnerAction? {
        guard case .running(let instance, let children) = reply,
              armed == instance, scope?.intent.desired == .running,
              children.contains(where: { $0.profile == profile && $0.generation == generation &&
                                          $0.enabled && $0.state == .parked }) else { return nil }
        return .retry(instance: instance, profile: profile, generation: generation)
    }

    /// `checked`: this pass could look, and found the same runner.
    func snapshot(stopping: Bool, busy: Bool, checked: Bool = true) -> Snapshot.Extras {
        let state: Snapshot.Extras.State
        if reply == .foreign { state = .foreign }
        else if stopping && reply?.confirmedDown == true && answered { state = checked ? .down : .checking }
        else if exhausted || scope == nil {
            // Nothing more is tried by itself: no rows that would look alive.
            state = stopping ? .incomplete : .unavailable
            if !stopping { return .init(state: state, ownedSupervisor: false, rows: [], revision: nil) }
        }
        else if failures >= 3 && (stopping || instance == nil) { state = stopping ? .incomplete : .unavailable }
        else if stopping { state = .stopping }
        else if !checked || !answered { state = .checking }
        else if case .terminal = reply { state = .leaving }
        else if case .running = reply { state = .running }
        else if reply?.confirmedDown == true { state = .down }
        else { state = .checking }
        let rev = busy || state != .running ? nil : revision
        return .init(state: state, ownedSupervisor: instance != nil, rows: rows.map { row in
            var result = Snapshot.Extras.Row(profile: row.profile, generation: row.generation, enabled: row.enabled,
                state: row.state.rawValue,
                canRetry: rev.map { retry(profile: row.profile, generation: row.generation, revision: $0) != nil } ?? false)
            if rev != nil, armed == instance, let context = scope?.standardContext,
               context.supervisor == true, context.owner != nil, context.ownership.map(UpdateProducts.isDigest) == true,
               UpdateProducts.isCDHash(context.cdhash),
               row.enabled, row.state == .running, let worker = row.instance, RunnerAction.id(worker) {
                result.workerDigest = Snapshot.Extras.Row.digest(profile: row.profile, generation: row.generation,
                                                                instance: worker, fingerprint: context.cdhash)
            }
            return result
        }, revision: rev, lookedAt: state == .down ? lookedAt : nil)
    }
}

/// The starts of First beside the running others that got no clear answer under one On.
struct StartTries {
    var counter = 0
    var count = 0
    var next = 0.0
}

extension Driver {
    /// "Busy", no answer or a late one says nothing about whose runner it is. First is started again after a pause,
    /// and only once a new look has found the runner. What was known of the others stands.
    func startLater(_ counter: Int) {
        if startTries.counter != counter { startTries = StartTries(counter: counter) }
        startTries.next = Self.monotonicSeconds() + (startPauses.isEmpty ? 0 : startPauses[min(startTries.count, startPauses.count - 1)])
        startTries.count += 1
        if extras.scope?.intent.counter == counter { (extras.failures, extras.nextCheck) = (max(1, extras.failures), 0) }
    }

    func startsLater(_ intent: Intent?) -> Bool {
        startTries.count > 0 && intent?.desired == .running && intent?.counter == startTries.counter && !extras.exhausted
    }

    /// Local image continuity only. The installer verifies the release.
    static func verifiedRunnerPin(_ url: URL) -> String? {
        UpdateIdentity.cdhash(url)
    }

    // Outstanding work survives a starter restart and failed discovery. This
    // marker conveys no authority. The CLI must prove vacancy all over again.
    func obligation(_ a: Adoption, expectedFolder: ItemIdentity? = nil) -> EngineFile<RunnerObligation> {
        let key = AdoptionDigest.of(a.executable + "\0" + a.dataRoot)
        return EngineFile(paths: config.paths, name: "extras-\(key).json", canonical: true, expectedFolder: expectedFolder)
    }

    struct RunnerObligation: Codable, Equatable, Sendable {
        let generation: String
        let ownership: String
    }

    func extrasOutstanding(_ a: Adoption) -> Bool {
        (runnerInFlight && !extras.settledOff) || obligation(a).read() != .absent
    }

    /// Also while the user stops using the app: its Off has to end the other assistants too.
    func runnerAvailable() -> Bool {
        config.runnerParent?() == true && !terminating &&
            config.rootCheck?() == nil && updates.leaveReconciled
    }

    func installedPin(_ a: Adoption) -> String? {
        guard Finder.pathProblem(a.executable, home: config.home) == nil,
              let file = RunnerBinding.plain(a.executable), let stamp = RunnerBinding.stamp(a.executable),
              let hash = config.runnerPin(URL(fileURLWithPath: a.executable)), UpdateProducts.isCDHash(hash),
              RunnerBinding.plain(a.executable) == file, let after = RunnerBinding.stamp(a.executable),
              stamp.tv_sec == after.tv_sec, stamp.tv_nsec == after.tv_nsec else { return nil }
        return hash
    }

    // Both suspension and later commands must name the same direct daemon.
    // A pid, a lease or the presence of runner_v1 alone cannot prove this.
    func runnerChild(_ launch: RunnerLaunch, process: ProcessIdentity, image: Proc.Image) -> Bool {
        guard let a = launch.local.records.adoption.value,
              let record = launch.local.records.launch.value, record.process == process,
              record.nonce == launch.nonce, record.purpose == .ordinary, !record.neverRan,
              case .found(let info) = Proc.info(process.pid), info.uid == getuid(), info.ppid == getpid(),
              info.startTime == process.startTime, info.pgid == process.pid, !info.zombie,
              let unique = Proc.unique(of: process.pid), unique.id == record.unique,
              unique.parent == Proc.unique(of: getpid())?.id,
              let start = Proc.startedWith(process.pid), start.arguments == [a.executable, "daemon"],
              start.environment["BRIGLIA_HOST"] == Flavor.hostContract,
              start.environment["BRIGLIA_HOST_NONCE"] == launch.nonce,
              start.environment["BRIGLIA_HOST_FEATURES"] == "unified_updates,host_api_max=\(Flavor.hostAPIMax),runner_v1",
              start.environment["BRIGLIA_SUPERVISED"] == nil, startedWithOwnDataHome(start.environment),
              Spawn.cdhash(of: image, runningFile: a.executable) == launch.hash,
              Proc.image(of: process.pid) == image else { return false }
        return true
    }

    func matchesResumedRunner(_ context: RunnerContext, local: RunnerBinding.Local) -> Bool {
        guard case .hosted(_, let image, let process, let nonce) = local.primary,
              let launch = resumedRunner, launch.nonce == nonce, launch.hash == context.cdhash,
              let version = context.ordinaryVersion, launch.version.utf8.elementsEqual(version.utf8),
              launch.local.records.adoption.value?.adoptionID == context.adoption.adoptionID,
              launch.local.support == local.support, launch.local.data == local.data,
              launch.local.host == local.host, launch.local.lock == local.lock,
              launch.local.executable == local.executable,
              launch.local.seconds == local.seconds, launch.local.nanos == local.nanos,
              var running = launch.local.records.launch.value else { return false }
        running.phase = .running
        guard local.records.launch == .value(running), launch.intent.counter <= context.intent.counter,
              launch.facts.mainGeneration.map({ $0 == context.mainGeneration }) ?? true,
              launch.ownership.map({ $0 == context.ownership }) ?? true else { return false }
        return runnerChild(launch, process: process, image: image)
    }

    /// An update of Briglia replaces the program inside the process that was launched here. It is still that
    /// launch once the process runs exactly what is installed now. A start made to connect a phone becomes the
    /// ordinary launch when On is decided: `runnerChild` asks for that record.
    @inline(never)
    private func followLaunch(_ local: RunnerBinding.Local, intent: Intent, hash: String, version: String) {
        guard case .hosted(_, let image, let process, let nonce) = local.primary else { return }
        var launch: RunnerLaunch
        if let known = resumedRunner, known.nonce == nonce {
            guard known.hash != hash else { return }
            launch = known
            (launch.hash, launch.version) = (hash, version)
            (launch.local.executable, launch.local.seconds, launch.local.nanos) = (local.executable, local.seconds, local.nanos)
        } else {
            guard pairingRunner == nonce else { return }
            launch = RunnerLaunch(nonce: nonce, intent: intent, hash: hash,
                                  facts: RunnerFacts(api: 1, mainGeneration: nil, hasExtras: nil),
                                  local: local, instance: nil, ownership: nil, version: version)
        }
        if runnerChild(launch, process: process, image: image) { resumedRunner = launch }
    }

    private enum Look {
        /// Nothing to remember here, or already decided for this pass.
        case settled
        /// Something could not be read, or did not fit together, just now.
        case unknown
        /// Read, and really another process, installation, program, folder or registry.
        case changed
        case found(RunnerLifecycle.Scope)
    }

    func observeExtras(_ seen: inout Seen) {
        switch lookAtExtras(&seen) {
        case .settled: return
        case .unknown: break
        case .changed: extras = RunnerLifecycle(requiresCheck: true)
        case .found(let scope):
            if extras.scope?.sameRunner(as: scope) == false { extras = RunnerLifecycle(requiresCheck: true) }
            if let context = scope.standardContext, runnerBinding(context)?.local == scope.local, follow(scope) {
                seen.extrasChecked = true
                if rejectedRunner == context { extras = RunnerLifecycle(scope: scope, ended: true) }
                else if !runnerInFlight { rejectedRunner = nil }
            }
        }
        showExtras(&seen)
        if extras.scope == nil, startedBeforeTheRunner(seen) {
            seen.extras = .init(state: .foreign, ownedSupervisor: false, rows: [], revision: nil)
        } else if extras.scope == nil, seen.owner == nil, seen.obs.supervisor, startsLater(seen.obs.intent.value) {
            // Nothing could be read just now. That is no refusal either.
            seen.obs.checkingSupervisor = true
        }
    }

    /// Briglia was started here while its version knew no runner of this app, as 0.2.86, and was updated in place.
    /// Nothing of this app's is noted either, so the runner beside it is not ours. It can't be asked: only a Briglia
    /// started with `runner_v1` can prove that. What can't be read says nothing.
    private func startedBeforeTheRunner(_ seen: Seen) -> Bool {
        guard let owner = seen.owner, owner.supervisor == true, owner.ownerKind == "host",
              let a = seen.records.adoption.value, obligation(a).read() == .absent,
              let process = seen.records.launch.value?.process, owner.core.isProcess(process), isThisLaunch(process),
              let started = Proc.environment(of: process.pid) else { return false }
        return started["BRIGLIA_HOST_FEATURES"]?.split(separator: ",").contains("runner_v1") != true
    }

    /// Whether the memory now speaks of what this pass saw.
    @inline(never)
    private func follow(_ scope: RunnerLifecycle.Scope) -> Bool {
        guard let kept = extras.scope, let old = kept.standardContext, let new = scope.standardContext else {
            // A request on its way still belongs to what was forgotten.
            if !runnerInFlight { extras = RunnerLifecycle(scope: scope, requiresCheck: true) }
            return !runnerInFlight
        }
        if kept == scope { return true }
        // A start or stop may change the observed supervisor before its
        // answer reaches this queue. Don't issue another command in the gap.
        if runnerInFlight { return false }
        if !extras.confirming, old.supervisor != new.supervisor || old.hasExtras != new.hasExtras {
            // The CLI says that a runner came or went.
            extras = RunnerLifecycle(scope: scope, requiresCheck: true)
        } else {
            extras.move(to: scope)
        }
        return true
    }

    /// Proof, in what this pass could read, that the remembered runner is over.
    private func replaced(_ scope: RunnerLifecycle.Scope, by seen: Seen) -> Bool {
        guard case .hosted(_, _, let process, _) = scope.local.primary, let kept = scope.standardContext?.owner else {
            return seen.owner != nil
        }
        if Proc.state(of: process) == .gone { return true }
        if let owner = seen.owner, !owner.core.isProcess(process) || owner.instanceID != kept.instance ||
            owner.image.map({ $0 != kept.image }) == true { return true }
        guard let path = seen.records.adoption.value?.executable, let file = RunnerBinding.plain(path),
              let stamp = RunnerBinding.stamp(path) else { return false }
        return file != scope.local.executable || stamp.tv_sec != scope.local.seconds || stamp.tv_nsec != scope.local.nanos
    }

    // Release discovery temporaries before the ordinary
    // binding recheck walks the installation and process evidence again.
    @inline(never)
    private func lookAtExtras(_ seen: inout Seen) -> Look {
        guard let a = seen.records.adoption.value else { extras = RunnerLifecycle(); return .settled }
        let marker = obligation(a).read()
        guard config.runnerParent != nil || marker != .absent else { extras = RunnerLifecycle(); return .settled }
        let kept = extras.scope
        let intent = seen.obs.intent.value
        guard intent != nil || (kept != nil && seen.obs.intent.isNotKnown) else {
            extras = RunnerLifecycle()
            if marker != .absent {
                seen.extras = .init(state: .incomplete, ownedSupervisor: false, rows: [], revision: nil)
                seen.obs.extrasStop = .incomplete
            }
            return .settled
        }
        let stopped = (intent ?? kept?.intent)?.desired == .stopped
        let known = seen.owner?.runnerAdvertised ?? (seen.owner == nil ? seen.stored?.runnerAdvertised : nil)
        let facts = seen.owner == nil ? seen.stored?.runner : seen.owner?.runner
        let registry = seen.owner == nil ? seen.stored?.registry : seen.owner?.registry
        // A no-registry installation can acquire its first extra without
        // restarting. Continue using the ordinary host_status on every tick.
        guard marker != .absent || (known == true && registry != false) || (known == nil && kept != nil) else {
            extras = RunnerLifecycle()
            return .settled
        }
        let supervised = seen.obs.supervisor
        // An older Briglia was put back. It starts no other assistants, and what is noted about them waits here.
        if known == nil, seen.owner != nil || seen.stored != nil, !supervised, !seen.obs.supervisorNotKnown {
            extras = RunnerLifecycle()
            return .settled
        }
        // Not yet possible through a link to the program. The first assistant goes on and off as if it were alone.
        if marker == .absent, !Driver.resolved(a.executable).utf8.elementsEqual(a.executable.utf8) {
            extras = RunnerLifecycle()
            return .settled
        }
        seen.extras = Snapshot.Extras(state: stopped ? .incomplete : .unavailable,
                                      ownedSupervisor: false, rows: [], revision: nil)
        if stopped { seen.obs.extrasStop = .incomplete }
        // A dormant starter need not refresh discovery indefinitely. Keep
        // the exhausted attempt budget across a gap in observations. A
        // request always refreshes discovery before considering any action.
        if stopped, seen.obs.supervisorNotKnown, let kept, kept.intent == intent, kept.local.records == seen.records,
           extras.exhausted || extras.reply?.confirmedDown == true {
            // All were off, and one look without an answer doesn't change that. It is only being checked.
            return extras.exhausted || failedDiscoveries >= 3 ? .settled : .unknown
        }
        let main = facts?.mainGeneration
        if let old = kept?.local.records.adoption.value, old.executable != a.executable || old.dataRoot != a.dataRoot ||
            (a.adoptionID != nil && old.adoptionID != a.adoptionID) { return .changed }
        if !runnerAvailable() || registry == false { return .changed }
        // First is ready beside them and waits for the runner's word. What was known of them stands until then.
        if seen.records.launch.value?.phase == .spawned { return preparedRunner?.instance == nil ? .changed : .unknown }
        if let main, main != kept?.standardContext?.mainGeneration ?? main || main != marker.value?.generation ?? main {
            return .changed
        }
        // The list of assistants is being changed: look at the runner again right after.
        if seen.owner != nil, main == nil || facts?.hasExtras == nil { extras.nextCheck = 0 }
        // The one from Terminal has ended: the app's can start.
        if case .terminal? = extras.reply, let owner = seen.owner, owner.terminalRunner != true { extras.nextCheck = 0 }
        let missing = kept.map { replaced($0, by: seen) } == true ? Look.changed : .unknown
        guard let intent, !marker.isNotKnown, registry == true, let main, let hasExtras = facts?.hasExtras,
              !seen.obs.supervisorNotKnown, !seen.obs.leaseNotKnown,
              let local = runnerLocal(a, intent: intent), local.records == seen.records else { return missing }
        if !hasExtras && !supervised && marker == .absent {
            extras = RunnerLifecycle()
            seen.extras = nil
            seen.obs.extrasStop = .unneeded
            return .settled
        }
        var owner: RunnerContext.Owner?
        switch local.primary {
        case .hosted(_, let image, let p, _):
            guard let actual = seen.owner, seen.verifiedInstallation, image == seen.peerImage,
                  actual.core.isProcess(p), actual.ownerKind == "host",
                  actual.hostAPI == 1, actual.intentCounter == intent.counter,
                  actual.capabilities?.contains("unified_updates") == true,
                  actual.updates?.executable?.utf8.elementsEqual(a.executable.utf8) == true,
                  actual.dataRoot?.utf8.elementsEqual(a.dataRoot.utf8) == true,
                  RunnerAction.id(actual.instanceID), (actual.image ?? 0) > 0,
                  let report = RunnerContext.Owner(actual), seen.reportAdoptionID == a.adoptionID
            else { return missing }
            owner = report
        case .vacant:
            guard seen.owner == nil, !seen.obs.leaseHeld, seen.stored?.dataRoot == a.dataRoot else { return missing }
        }
        let cached = kept?.local.sameProgram(as: local) == true ? kept?.standardContext?.cdhash : nil
        guard let hash = cached ?? installedPin(a), let version = seen.owner?.version ?? seen.stored?.version,
              !version.isEmpty else { return missing }
        followLaunch(local, intent: intent, hash: hash, version: version)
        var context = RunnerContext(adoption: a, mainGeneration: main, intent: intent, cdhash: hash,
                                    hasExtras: hasExtras, supervisor: supervised, owner: owner, ordinaryVersion: version)
        guard let store = RunnerStore(paths: config.paths, context: context),
              store.ownership != nil || store.reserve(.status()) != nil,
              let witness = store.ownership else { return missing }
        if let marker = marker.value, marker.ownership != witness { return .changed }
        context.ownership = witness
        return .found(.init(context: context, local: local))
    }

    private func showExtras(_ seen: inout Seen) {
        guard let scope = extras.scope else { return }
        let stopped = (seen.obs.intent.value ?? scope.intent).desired == .stopped
        let supervised = seen.obs.supervisor
        // Age takes away only the permission to act. A new check gives it back.
        let expired = extras.instance != nil && Self.monotonicSeconds() >= extras.nextCheck
        let view = extras.snapshot(stopping: stopped, busy: !seen.extrasChecked || expired || runnerInFlight ||
                                    seen.records.pending != .absent || seen.owner?.updates?.explicitlyIdle != true ||
                                    seen.owner?.admissionOpen != true,
                                   checked: seen.extrasChecked || (stopped && !supervised && !seen.obs.supervisorNotKnown))
        seen.extras = view
        seen.obs.ownedExtras = supervised && view.ownedSupervisor &&
            (seen.owner != nil || (seen.extrasChecked && !expired && extras.answered))
        // With Briglia on, a supervisor beside assistants that were ours a moment ago is our own start on its way.
        seen.obs.checkingSupervisor = supervised && !seen.obs.ownedExtras &&
            (seen.owner == nil ? !extras.exhausted : view.state == .checking && !view.rows.isEmpty)
        if stopped {
            if view.state == .down { seen.obs.extrasStop = .confirmed }
            else if view.state == .foreign && supervised { seen.obs.extrasStop = .unneeded }
            else if view.state == .stopping || view.state == .checking { seen.obs.extrasStop = .checking }
        }
    }

    private func currentExtras(_ scope: RunnerLifecycle.Scope) -> Bool {
        guard let context = scope.standardContext else { return false }
        return runnerBinding(context)?.local == scope.local
    }

    func reconcileExtras(_ seen: Seen, idle: Bool, watching: Bool) {
        guard idle, seen.extrasChecked, !runnerInFlight, let scope = extras.scope, seen.records == scope.local.records,
              seen.obs.intent == .value(scope.intent), currentExtras(scope),
              seen.records.pending == .absent || (seen.obs.supervisor && seen.owner == nil &&
                seen.records.pending.value?.kind == .start) else { return }
        let stopped = scope.intent.desired == .stopped
        // Let the primary stop decision, exit and containment settle first.
        if stopped && seen.owner != nil { return }
        // The next look belongs to the next try, so that it is fresh then.
        if seen.owner == nil, startsLater(scope.intent), Self.monotonicSeconds() < startTries.next { return }
        let canStart = !stopped && seen.owner?.admissionOpen == true && seen.owner?.updates?.explicitlyIdle == true &&
            seen.records.pending == .absent && seen.records.launch.value?.purpose == .ordinary
        guard stopped || canStart || (seen.obs.supervisor && seen.owner == nil) else { return }
        guard let action = extras.next(now: Self.monotonicSeconds(), canStart: canStart) else { return }
        if seen.records.pending != .absent && action.verb != "status" { return }
        // A healthy armed runner owns its own monitoring. A crash changes
        // the supervisor fact, invalidating the scope on the next tick.
        if !watching, canStart, action.verb == "status", case .running(let id, _) = extras.reply,
           extras.armed == id { return }
        runExtras(action, scope: scope)
    }

    private func runExtras(_ action: RunnerAction, scope: RunnerLifecycle.Scope) {
        guard !runnerInFlight, scope == extras.scope, currentExtras(scope),
              let context = scope.standardContext, let witness = context.ownership else { return }
        let file = obligation(context.adoption)
        let marker = RunnerObligation(generation: context.mainGeneration, ownership: witness)
        let prior = file.read()
        let asked = Self.monotonicSeconds()
        // With all of them off, a look leaves nothing behind that would have to be finished.
        let onlyLooking = extras.settledOff
        extras.lookWanted = false
        guard prior == .value(marker) || (prior == .absent && (onlyLooking || file.store(marker, replacing: prior))) else {
            return extras.receive(.uncertain, action: .status(), now: Self.monotonicSeconds())
        }
        runner(action, for: context) { [weak self] answer in
            guard let self, !self.terminating, self.config.rootCheck?() == nil else { return }
            if case .retry = action { self.extraRetry?.state = self.retryOutcome(answer) }
            if self.extras.scope == scope {
                if let pending = self.extras.incompleteLaunch, case .status = action,
                   let store = self.runnerBinding(context)?.store,
                   store.retireLaunch(pending, after: answer) {
                    self.extras.incompleteLaunch = nil
                }
                // What was never sent is only a check without an answer.
                self.extras.receive(answer, action: self.runnerSent ? action : .status(), now: Self.monotonicSeconds())
                if answer.confirmedDown { self.extras.lookedAt = asked }
                if answer.confirmedDown || (answer == .foreign && prior == .absent) {
                    _ = file.store(nil, replacing: .value(marker))
                }
            }
            if !onlyLooking { self.discovered = nil }
            self.queue.async { self.tick() }
        }
    }

    private func retryOutcome(_ answer: RunnerReply) -> Snapshot.ExtraRetry.State {
        switch answer {
        case .running: return .delivered
        case .refused(.invalid), .refused(.stale), .refused(.busy): return .notSent
        default: return runnerSent ? .uncertain : .notSent
        }
    }

    func retryExtra(_ request: HostRequest) -> HostReply {
        let seen = observe(forRequest: true)
        guard case .retryExtra(let profile, let generation, let revision) = request,
              request.withinBounds, !runnerInFlight, let scope = extras.scope,
              seen.extras?.revision == revision, seen.records.pending == .absent,
              seen.owner?.admissionOpen == true, seen.owner?.updates?.explicitlyIdle == true,
              let action = extras.retry(profile: profile, generation: generation, revision: revision),
              currentExtras(scope) else {
            return HostReply(code: "refused", refusal: "stale", snapshot: snapshot())
        }
        // Consume the displayed revision once. Require a second, targeted
        // observation before dispatch, even if the cached row was recent.
        guard let context = scope.standardContext else { return HostReply(code: "error", snapshot: snapshot()) }
        extras.revision = nil
        extraRetry = .init(revision: revision, state: .checking)
        runner(.status(instance: action.instance), for: context) { [weak self] answer in
            guard let self, !self.terminating else { return }
            // Nothing was sent so far. Only the good answer below sends it, once.
            self.extraRetry?.state = .notSent
            guard self.extras.scope == scope else { return self.queue.async { self.tick() } }
            self.extras.receive(answer, action: .status(instance: action.instance), now: Self.monotonicSeconds())
            if let fresh = self.extras.revision,
               self.extras.retry(profile: profile, generation: generation, revision: fresh) == action,
               self.runnerBinding(context)?.local == scope.local {
                self.extras.revision = nil
                self.runExtras(action, scope: scope)
                if self.runnerInFlight { self.extraRetry?.state = .checking }
            } else {
                self.queue.async { self.tick() }
            }
        }
        return HostReply(code: runnerInFlight ? "recorded" : "error", snapshot: snapshot())
    }
}

/// Only an ordinary direct daemon can inherit runner_v1. Keep the same
/// evidence through the suspended launch, including a failed first resume.
struct RunnerLaunch: Equatable {
    let nonce: String
    let intent: Intent
    var hash: String
    let facts: RunnerFacts
    var local: RunnerBinding.Local
    let instance: String?
    let ownership: String?
    var version = ""
}

extension Driver {
    func checkedRunnerLaunch(_ a: Adoption, intent: Intent, nonce: String, discovery: Discovered,
                             suspended: ProcessIdentity? = nil, expected: String? = nil) -> RunnerLaunch? {
        // Both the initial plan and the suspended recheck require a synchronous pin.
        let marker = obligation(a).read()
        guard !marker.isNotKnown, marker.value.map({ $0.generation == discovery.runner?.mainGeneration }) ?? true,
              discovery.hostAPI == 1, !discovery.version.isEmpty,
              let facts = discovery.runner, let supervisor = discovery.supervisor,
              facts.hasExtras != nil, discovery.registry == (facts.mainGeneration != nil),
              !supervisor || facts.mainGeneration != nil, intent.desired == .running,
              RunnerAction.id(nonce), runnerAvailable(), UpdateNoticeStore.view(updates.records) != nil,
              let local = runnerLocal(a, intent: intent, suspended: suspended), case .vacant = local.primary,
              let hash = installedPin(a) else { return nil }

        let instance = suspended == nil ? extras.instance : expected
        if supervisor {
            guard let instance, RunnerAction.id(instance) else { return nil }
            if suspended == nil {
                guard let scope = extras.scope, let context = scope.standardContext, scope.local == local, context.intent == intent,
                      !runnerInFlight, !extras.exhausted, extras.answered, Self.monotonicSeconds() < extras.nextCheck,
                      context.mainGeneration == facts.mainGeneration, context.cdhash == hash,
                      context.ordinaryVersion == discovery.version,
                      context.hasExtras == facts.hasExtras, context.supervisor == true,
                      case .running = extras.reply else { return nil }
            }
        }
        guard let checked = checkedDiscovery(a, hash: hash), checked.runner == facts,
              checked.version.utf8.elementsEqual(discovery.version.utf8),
              checked.supervisor == supervisor, checked.registry == discovery.registry,
              runnerLocal(a, intent: intent, suspended: suspended) == local else { return nil }
        var ownership: String?
        if let main = facts.mainGeneration {
            let context = RunnerContext(adoption: a, mainGeneration: main, intent: intent, cdhash: hash,
                                        suspended: suspended)
            guard let binding = runnerBinding(context), binding.local == local,
                  binding.store.reserve(.status()) != nil, let witness = binding.store.ownership else { return nil }
            if let prior = marker.value, prior.ownership != witness { return nil }
            if supervisor && suspended == nil && extras.scope?.standardContext?.ownership != witness { return nil }
            ownership = witness
        }
        return RunnerLaunch(nonce: nonce, intent: intent, hash: hash, facts: facts, local: local,
                            instance: supervisor ? instance : nil, ownership: ownership, version: discovery.version)
    }

    /// Discovery itself is read-only. Validate both the direct image and
    /// responder against the local installation before offering management.
    private func checkedDiscovery(_ a: Adoption, hash: String) -> Discovered? {
        guard let result = Spawn.captureChecked(executable: a.executable, arguments: ["setup-api", "discover"],
                    environment: environment(for: a, nonce: nil), input: nil, limit: 10, check: { image in
                        Spawn.cdhash(of: image, runningFile: a.executable) == hash
                    }), result.status == 0, let object = JSONShape.hostObject(result.output),
              object["responder_cdhash"] as? String == hash, OwnerActivity.count(object["host_api"]) == 1,
              runnerCapabilities(object)?.contains("unified_updates") == true,
              let checked = Discovered.decode(result.output),
              checked.dataRoot?.utf8.elementsEqual(a.dataRoot.utf8) == true else { return nil }
        return checked
    }

    /// Whether a Briglia started now would be told about other assistants: what `checkedRunnerLaunch` asks for first.
    func runnerCheckWorks(_ a: Adoption, intent: Intent, owner: OwnerStatus) -> Bool {
        let marker = obligation(a).read()
        guard !marker.isNotKnown, marker.value.map({ $0.generation == owner.runner?.mainGeneration }) ?? true,
              let facts = owner.runner, facts.hasExtras != nil, owner.registry == (facts.mainGeneration != nil),
              runnerAvailable(), UpdateNoticeStore.view(updates.records) != nil, runnerLocal(a, intent: intent) != nil,
              let hash = installedPin(a), let found = checkedDiscovery(a, hash: hash) else { return false }
        return found.runner == facts && found.registry == owner.registry
    }

    func validSuspension(_ launch: RunnerLaunch, process: ProcessIdentity, record: LaunchRecord) -> Bool {
        guard launch.nonce == record.nonce, record.phase == .spawned, record.process == process,
              let adoption = launch.local.records.adoption.value, runnerAvailable(),
              let image = Proc.image(of: process.pid),
              runnerChild(launch, process: process, image: image),
              runnerLocal(adoption, intent: launch.intent, suspended: process) == launch.local else { return false }
        if let main = launch.facts.mainGeneration {
            guard let witness = launch.ownership else { return false }
            let context = RunnerContext(adoption: adoption, mainGeneration: main, intent: launch.intent,
                                        cdhash: launch.hash, suspended: process, ownership: witness)
            return runnerBinding(context)?.local == launch.local
        }
        return launch.ownership == nil && launch.instance == nil
    }

    /// The starter never waits on the worker queue. The final targeted
    /// challenge runs with the new primary still suspended and lease-free.
    func challengeSuspended(_ launch: RunnerLaunch, process: ProcessIdentity, record: LaunchRecord) {
        guard !runnerInFlight, let instance = launch.instance, let main = launch.facts.mainGeneration,
              let adoption = launch.local.records.adoption.value else { return }
        let context = RunnerContext(adoption: adoption, mainGeneration: main, intent: launch.intent,
                                    cdhash: launch.hash, suspended: process, hasExtras: launch.facts.hasExtras,
                                    supervisor: true, ownership: launch.ownership, ordinaryVersion: launch.version)
        runner(.status(instance: instance), for: context) { [weak self] answer in
            guard let self, !self.terminating, self.config.rootCheck?() == nil,
                  self.preparedRunner == launch, self.readRecords().launch == .value(record) else { return }
            if case .running(let current, _) = answer, current == instance,
               self.validSuspension(launch, process: process, record: record),
               self.resumeApproved(launch, process: process, record: record) {
                var running = record
                running.phase = .running
                JSONFile.write(running, to: self.config.paths.launch)
            } else {
                if answer == .foreign || answer == .refused(.stale) || self.runnerNamesAnotherList {
                    var rejected = context
                    rejected.suspended = nil
                    self.rejectedRunner = rejected
                    self.startTries = StartTries()
                } else {
                    self.startLater(record.intentCounter)
                }
                self.rejectSuspended(record)
            }
            self.preparedRunner = nil
            self.discovered = nil
            self.queue.async { self.tick() }
        }
    }
}
