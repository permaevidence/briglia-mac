import Foundation
import Darwin
import StarterCore

public struct DriverConfig: Sendable {
    public var paths: HostPaths
    public var home: URL
    /// The fixed places the starter looks for Briglia in.
    public var places: [String]
    public var minimumVersion: String
    /// Lab and test builds only: private storage roots for the child.
    public var extraEnvironment: [String: String]
    /// This starter's own executable, for the access probe's fresh child.
    public var starterExecutable: String
    public var socketLimit: Double = 2
    public var updaterConfigured = false
    // Absent in unsupported builds and ordinary stand-in configurations.
    var runnerParent: (@Sendable () -> Bool)?
    var runnerPin: @Sendable (URL) -> String? = { Driver.verifiedRunnerPin($0) }
    public var openForUpdate: (@Sendable (@escaping (Bool) -> Void) -> Void)?
    public var forcedKillAfter: Double = 20
    /// How long one pass of the sweep waits for what it ended to be gone before it looks again.
    public var sweepSettle: Double = 2
    /// The only data root this starter may adopt (a lab or tester build's own); nil: whatever `discover` reports.
    public var expectedDataRoot: String?
    /// The child's PATH gets the standard folders that exist (release builds only; see `Flavor.addsStandardFolders`).
    public var standardFolders = true
    /// "Read from my shell" is allowed (release builds only).
    public var readsShell = true
    /// Asked before every pass and every request: a lab or tester build whose root, or a folder it uses, has become
    /// a link acts on nothing (see `Flavor.rootProblem`). nil: nothing to check (a release build).
    public var rootCheck: (@Sendable () -> String?)?
    public var exitStarter: @Sendable () -> Void

    public init(paths: HostPaths, home: URL, places: [String], minimumVersion: String, extraEnvironment: [String: String] = [:],
                starterExecutable: String, exitStarter: @escaping @Sendable () -> Void = { exit(0) }) {
        self.paths = paths; self.home = home; self.places = places; self.minimumVersion = minimumVersion
        self.extraEnvironment = extraEnvironment; self.starterExecutable = starterExecutable; self.exitStarter = exitStarter
    }

    // The exchange moves the running executable. Only the current transaction can
    // name its second location. The journal's "other" string is for logging only.
    static func liveStarter(_ path: String, hash: String, updater: UpdateSwapper?,
                            runningHash: (String) -> String?) -> Bool {
        if runningHash(path) == hash { return true }
        guard let updater, let t = UpdateTransactionFile.read(updater.paths).value,
              t.schema == 1, t.unfinished, t.replacement == nil,
              t.previous?.starterCDHash == hash,
              URL(fileURLWithPath: t.installed).appendingPathComponent(UpdateStagedCheck.starterPath).path == path,
              case .open(let folder) = updater.openUnpacked(t) else { return false }
        defer { close(folder) }
        guard let base = UpdateSwapper.folderPath(folder) else { return false }
        let moved = URL(fileURLWithPath: base).appendingPathComponent(t.appName)
            .appendingPathComponent(UpdateStagedCheck.starterPath).path
        return Driver.resolved(moved).utf8.elementsEqual(moved.utf8) && runningHash(moved) == hash
            && UpdateTransactionFile.read(updater.paths).value?.txn == t.txn
    }

    /// The configuration of the real starter (and, in a lab build, of the lab's).
    public static func standard(starterExecutable: String, updatePolicy: UpdatePolicy? = nil) -> DriverConfig {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let extra = Flavor.privateRoots(home: home)
        var config = DriverConfig(paths: .standard(home: home), home: home, places: Finder.fixedPlaces(home: home),
                                  minimumVersion: CLIRelease.minimumVersion, extraEnvironment: extra, starterExecutable: starterExecutable)
        config.expectedDataRoot = Flavor.expectedDataRoot(home: home)
        config.standardFolders = Flavor.addsStandardFolders
        config.readsShell = Flavor.readsShell
        let paths = config.paths
        let updater = updatePolicy.map { UpdateSwapper(paths: paths, policy: $0, proofs: .system()) }
        let original = Proc.image(of: getpid()).flatMap { Spawn.cdhash(of: $0, runningFile: starterExecutable) }
        config.runnerParent = {
            guard let original, let image = Proc.image(of: getpid()),
                  liveStarter(starterExecutable, hash: original, updater: updater, runningHash: {
                      Spawn.cdhash(of: image, runningFile: $0)
                  }) else { return false }
            return Proc.image(of: getpid()) == image
        }
        if let policy = updatePolicy {
            config.updaterConfigured = !policy.releaseKeys.isEmpty && policy.bundleID == Flavor.bundleID && policy.starterID == Flavor.hostLabel
        }
        if Flavor.isLab { config.rootCheck = { Flavor.rootProblem(home: home) } }
        return config
    }
}

/// The starter's engine: it reads the stored records, observes, runs one
/// pass of the rules and carries out what the pass asks, in order. An effect
/// that fails stops the rest; the next pass decides again from what is then
/// stored. Every method runs on `queue`, except `snapshot`.
public final class Driver: @unchecked Sendable {
    public let config: DriverConfig
    public let queue = DispatchQueue(label: "briglia.host.driver")
    // Never wait on runnerIO from the driver queue.
    let runnerIO = DispatchQueue(label: "briglia.host.runner", qos: .userInitiated)
    var runnerInFlight = false
    var extras = RunnerLifecycle()
    var preparedRunner: RunnerLaunch?
    // Only the starter that actually resumed this daemon can use its launch.
    var resumedRunner: RunnerLaunch?
    /// A start made to connect a phone. Once On is decided it goes on as the ordinary one.
    var pairingRunner: String?
    /// The launch that could not be told about other assistants: an older Briglia, or a check that failed just then.
    private var launchedWithoutRunner: String?
    /// The On such a launch was already made again for, and when its check is tried next.
    var runnerRepair = (counter: 0, failures: 0, next: 0.0)
    /// The runner that clearly refused First, or that is another one.
    var rejectedRunner: RunnerContext?
    var startTries = StartTries()
    /// Each try starts a process and reads the program's fingerprint again. The last pause repeats.
    var startPauses = [5.0, 10, 20, 30]
    /// Whether the last runner request left this Mac app at all.
    var runnerSent = false
    /// Whether the last answer that counts came from a runner of another list of assistants.
    var runnerNamesAnotherList = false
    var extraRetry: Snapshot.ExtraRetry?
    var runnerCapabilities: ([String: Any]) -> [String]? = { $0["capabilities"] as? [String] }
    /// Tests configure the stand-in's next reply before starting the child.
    var beforeRunner: ((RunnerAction) -> Void)?
    /// Tests only: called on the worker once an answer is there, before it reaches the queue.
    var afterRunner: ((RunnerAction) -> Void)?

    let updates: HostUpdates
    let engineChecks: EngineChecks
    private var timers = Timers()
    private var offRequest: OffRequest?
    private var spawnedHere = Set<Int32>()
    private var forcedSince: [Int32: Date] = [:]
    private var exitSources: [Int32: DispatchSourceProcess] = [:]
    private(set) var shuttingDown = false
    private var lastError: String?
    private var sweepNotExamined = 0
    private var sweepFailedAt: Date?
    var discovered: (at: Date, value: Discovered?)?
    private(set) var discoveryAdoption: Adoption?
    /// Looks at the stored facts in a row that got no answer.
    private(set) var failedDiscoveries = 0
    private var stoppedDiscovery: Intent?
    /// Remember failures too. Ordinary passes must never spin on a failed directory flush.
    private var promotionFlush: (executable: String, dataRoot: String, succeeded: Bool)?
    /// Tests can fail the final flush after the real rename.
    var flushAccessFolder: (URL) -> Bool = JSONFile.syncFolder
    /// Unique ids of what the living daemon has started (design §20, containment), per launch nonce.
    /// Tests only: called between the spawn of a suspended child and the last look before it is let run.
    var beforeResume: (() -> Void)?
    /// Tests only: called when a pass has looked at the owner and the lease, before anything is decided or published.
    var afterLook: (() -> Void)?
    /// Tests only: a suspended child the test spawned itself counts as spawned by this starter.
    func noteSpawnedHere(_ pid: Int32) { spawnedHere.insert(pid) }
    /// The instance the current launch's child last answered `host_status` with (finding 4 of review round 2).
    private var ownAnswered: (nonce: String, instance: String)?
    /// Who works, as the first assistant last told it, and when.
    private var lastTold: (at: Double, activity: AssistantDisplayActivity)?
    /// When the app last said its pairing window is open, noted as the message arrives (any thread), so that a
    /// launch that is being prepared on the driver's queue can still see it.
    /// The latest `pairingAlive` per operation, stamped once on arrival from the monotonic clock (Beta B design §6.1 item 3).
    private var pairingAliveAt: [String: Double] = [:]
    /// The first heartbeat's arrival per operation, on the clock of the operation's `at` (seconds since 1970): an
    /// acknowledgement counts only when the first one came within its limit of `at`, the same deadline the rules end an
    /// unacknowledged start by, also across a restart.
    private var firstBeatAt: [String: Int] = [:]
    /// The operations a `cancel` arrived for, noted on arrival (§6.1 item 2). Sticky for this process.
    private var withdrawnOps: Set<String> = []
    /// The withdrawals this process noted, in arrival order (the newest last): stored in that order, so trimming the store
    /// never drops the newest.
    private var withdrawnOrder: [String] = []
    /// Tests only: every store of the withdrawals fails before anything is written (the stored file stays as it was).
    var withdrawalStoresFail = false
    /// The stored withdrawals could not be read: every pairing start counts as withdrawn until they can (never "none").
    private var withdrawalsUnreadable = false
    /// A withdrawal is known here but could not be stored yet: the store is tried again (next cancel, next pass).
    private var withdrawalsNotStored = false
    /// One step at a time against a withdrawal (Beta B design §6.1 item 2): `noteWithdrawn` takes it, and so does each
    /// irreversible step of a pairing start together with its last check (the hand-over's `quit`, the resume of its
    /// child, the promotion's intent write). A withdrawal that arrives during such a step is ordered after it.
    private let actionGate = NSLock()
    /// Tests only: called inside the gate, after a step's last check and before its action.
    var afterLastCheck: (() -> Void)?
    /// Tests only: called in a pairing hand-over's `send`, after the look for a supervisor and before the gate is taken.
    var afterSupervisorLook: (() -> Void)?
    /// The last operation a pass ended, with the state it ended in.
    private var lastOutcome: Snapshot.Outcome?
    private var ownerOutdated = false
    private let flagLock = NSLock()
    private var terminatingFlag = false
    private var candidates: [Finder.Candidate] = []
    private var lastAppContact = Date.distantPast
    private var timer: DispatchSourceTimer?
    private let snapshotLock = NSLock()
    private var published = Snapshot.empty(at: 0)
    /// This starter process, as the app tells starters apart.
    public let starterID = String(format: "%016llx", UInt64.random(in: 0 ... .max))
    /// Passes whose observation has begun, under `snapshotLock`. The first is 1.
    private var passesBegun = 0
    private var log: (String) -> Void

    public init(config: DriverConfig, log: @escaping (String) -> Void = { _ in }) {
        self.config = config
        updates = HostUpdates(paths: config.paths, configured: { config.updaterConfigured })
        engineChecks = EngineChecks(paths: config.paths)
        self.log = log
        // Withdrawals stored by an earlier starter process are still withdrawals (sticky across a crash).
        switch JSONFile.read([String].self, at: config.paths.withdrawn) {
        case .absent: withdrawnOps = []
        case .value(let ids): withdrawnOps = Set(ids); withdrawnOrder = Array(ids.suffix(64))
        case .notKnown: withdrawalsUnreadable = true
        }
        guard let open = config.openForUpdate else { return }
        updates.steps.wake = { [weak self] answer in
            open { [weak self] opened in self?.queue.async { answer(opened) } }
        }
    }

    // MARK: reading

    /// Tests only: the time the rules go by.
    var clock: (() -> Int)?
    func now() -> Int { clock?() ?? Int(Date().timeIntervalSince1970) }

    func readRecords() -> Records {
        var adoption = JSONFile.read(Adoption.self, at: config.paths.adoption)
        // A lab or tester build manages only its own install, also on a record it did not just write (a stale or
        // copied one): an adoption that names another data root or another executable is not acted on.
        if let a = adoption.value, !adoptionIsOwn(a) { adoption = .notKnown }
        return Records(adoption: adoption,
                       launch: JSONFile.read(LaunchRecord.self, at: config.paths.launch),
                       pending: JSONFile.read(PendingOperation.self, at: config.paths.pending))
    }

    /// Always true in a release build (no expected data root); in a lab or tester build, its own root and executable only.
    func adoptionIsOwn(_ a: Adoption) -> Bool {
        guard let expected = config.expectedDataRoot else { return true }
        return Flavor.dataRootFits(a.dataRoot, expected: expected) && config.places.contains(a.executable)
    }

    /// A signal goes to a recorded process only when it is this starter's own launch, as the sweep decides it: it runs
    /// the adopted executable, which still passes the path rules (a plain file, for a lab or tester build exactly its
    /// own), and it started with this launch's marker. A launch record that names another program, the same program
    /// started some other way (in Terminal, by its own script) or a PID taken by another program is never acted on.
    func isThisLaunch(_ p: ProcessIdentity) -> Bool {
        let records = readRecords()
        guard let adoption = records.adoption.value, Finder.pathProblem(adoption.executable, home: config.home) == nil,
              let nonce = records.launch.value?.nonce, !nonce.isEmpty,
              let running = Proc.executable(of: p.pid), running == Driver.resolved(adoption.executable),
              Proc.environment(of: p.pid)?["BRIGLIA_HOST_NONCE"] == nonce else { return false }
        return true
    }

    /// Every signal of the starter to its own launch: the image is read, the launch is checked, the same image is read
    /// again, and the signal is delivered to that image only (as the sweep's). A group has no image: its leader is the
    /// process just checked, and `Proc.signal` checks its identity once more.
    @discardableResult
    /// `quiet`: a failed check is not reported (the follow-up to a signal its group already received).
    func signalRecorded(_ p: ProcessIdentity, _ sig: Int32, group: Bool = false, quiet: Bool = false) -> Bool {
        guard let image = Proc.image(of: p.pid), isThisLaunch(p), Proc.state(of: p).isAlive, Proc.image(of: p.pid) == image else {
            // A child that has already ended is not a refusal. Only a live process that fails the checks is.
            if !quiet, Proc.state(of: p).isAlive { log("not signalled: pid \(p.pid) is not this starter's own launch") }
            return false
        }
        return group ? Proc.signal(p, sig, group: true) : Proc.signal(image, sig)
    }

    /// The stored tool folders. Unreadable is not "none": nothing is launched, captured over or rewritten on it.
    func storedToolFolders() -> Stored<ToolFolders> { JSONFile.read(ToolFolders.self, at: config.paths.toolFolders) }

    /// For the helper calls that only ask Briglia something (`--version`, `discover`): the standard folders do.
    func toolFolders() -> ToolFolders { storedToolFolders().value ?? ToolFolders() }

    static func resolved(_ path: String) -> String {
        realpath(path, nil).map { p -> String in defer { free(p) }; return String(cString: p) } ?? path
    }

    /// True from the moment the starter was told to end (any thread).
    public var terminating: Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        return terminatingFlag
    }

    /// The small environment of design §1, without `PATH`.
    func baseEnvironment() -> [String: String] {
        let own = ProcessInfo.processInfo.environment
        var env: [String: String] = [:]
        env["HOME"] = config.home.path
        env["USER"] = own["USER"] ?? NSUserName()
        env["LOGNAME"] = own["LOGNAME"] ?? NSUserName()
        env["TMPDIR"] = own["TMPDIR"] ?? NSTemporaryDirectory()
        env["LANG"] = own["LANG"] ?? "en_US.UTF-8"
        for (k, v) in config.extraEnvironment { env[k] = v }
        return env
    }

    func environment(for adoption: Adoption, nonce: String?, folders: ToolFolders? = nil) -> [String: String] {
        var env = baseEnvironment()
        env["PATH"] = (folders ?? toolFolders()).assemble(executable: adoption.executable, home: config.home.path, standard: config.standardFolders)
        env["BRIGLIA_HOST"] = Flavor.hostContract
        env["BRIGLIA_HOST_FEATURES"] = "unified_updates,host_api_max=\(Flavor.hostAPIMax)"
        if let nonce { env["BRIGLIA_HOST_NONCE"] = nonce }
        return env
    }

    func hostStatus(_ root: DataRoot, connected: ((Int32) -> Bool)? = nil) -> OwnerStatus? {
        readHostStatus(root, display: nil, connected: connected).owner
    }

    /// `asking`: who works is asked for also where nothing can be proven about it, for the window's words.
    private func readHostStatus(_ root: DataRoot, display: AssistantDisplayObservation?, asking: Bool = false,
                                connected: ((Int32) -> Bool)?)
        -> (owner: OwnerStatus?, activity: AssistantDisplayActivity?, told: AssistantDisplayActivity?) {
        let ref = "hs-\(UInt32.random(in: 0 ..< .max))"
        var request = AssistantDisplayObservation.request(display)
        if asking { request["display_activity_api"] = 1 }
        switch AppSocket.request(request, on: root.socket, expecting: "host_status_result", ref: ref,
                                 limit: config.socketLimit, verifyPeer: connected) {
        case .success(let reply):
            ownerOutdated = false
            return (OwnerStatus.decode(reply), display?.read(reply), asking ? AssistantDisplayActivity(reply["display_activity"]) : nil)
        case .failure(let failure):
            // A Briglia that answers "I do not know this request" is running, and too old to be managed (plan §21.4 row 12).
            ownerOutdated = failure == .unsupported
            return (nil, nil, nil)
        }
    }

    /// The ids of the phones the answering owner has paired (its `phone` status), or nil: not answered, or a list
    /// it could not read.
    func phoneIDs(_ root: DataRoot) -> [String]? {
        let ref = "ph-\(UInt32.random(in: 0 ..< .max))"
        guard case .success(let reply) = AppSocket.request(["type": "phone", "action": "status"], on: root.socket, expecting: "phone_result",
                                                            ref: ref, limit: config.socketLimit),
              reply["ok"] as? Bool == true, let status = reply["status"] as? [String: Any], status["known"] as? Bool == true,
              let phones = status["phones"] as? [[String: Any]] else { return nil }
        var ids: [String] = []
        for phone in phones {
            guard let id = phone["id"] as? String, !id.isEmpty else { return nil }
            ids.append(id)
        }
        return ids
    }

    /// `setup-api discover`. A rule that will look at the facts gets an answer at most two seconds
    /// old; the window's own display is content with an older one.
    func discover(_ adoption: Adoption, fresh: Bool = false, maxAge: Double = 2) -> Discovered? {
        if discoveryAdoption != adoption { discovered = nil; discoveryAdoption = adoption; failedDiscoveries = 0 }
        // The first looks without an answer are repeated soon.
        let age = failedDiscoveries > 0 && failedDiscoveries < 3 ? min(maxAge, 2) : maxAge
        if !fresh, let d = discovered, Date().timeIntervalSince(d.at) < age { return d.value }
        // An executable that breaks the path rules is never run, not even to be asked.
        if let problem = Finder.pathProblem(adoption.executable, home: config.home) {
            lastError = "executable:\(problem)"
            discovered = (Date(), nil)
            return nil
        }
        if lastError?.hasPrefix("executable:") == true, lastError != "executable:version" { lastError = nil }
        let result = Spawn.capture(executable: adoption.executable, arguments: ["setup-api", "discover"],
                                   environment: environment(for: adoption, nonce: nil), limit: 10)
        let value = result.flatMap { $0.status == 0 ? Discovered.decode($0.output) : nil }
        failedDiscoveries = value == nil ? failedDiscoveries + 1 : 0
        discovered = (Date(), value)
        return value
    }

    /// The search of design §5.2 for a child that was spawned suspended and never recorded.
    func listSuspended(nonce: String, executable: String) -> SuspendedListing {
        SuspendedSearch.list(nonce: nonce, executables: [Driver.resolved(executable), executable], table: .real)
    }

    struct Seen {
        /// The pass's number, taken before anything was looked at.
        var pass: Int
        var records: Records
        var obs: Observations
        var owner: OwnerStatus?
        var peerImage: Proc.Image?
        var verifiedInstallation = false
        var reportAdoptionID: String?
        var ownerObservedAt: Double?
        var displayActivity: (observation: AssistantDisplayObservation, value: AssistantDisplayActivity)?
        var waitingActivity: AssistantDisplayActivity?
        var stored: Discovered?
        var storedAt: Date?
        var extras: Snapshot.Extras?
        /// This pass could look at the extras. Only then may it ask the runner for anything.
        var extrasChecked = false
    }

    /// The next pass's number, taken as its observation begins.
    private func beginPass() -> Int {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        passesBegun += 1
        return passesBegun
    }

    // Queue-local checks only. The existing observeExtras pass supplies the
    // installation and process proof. Recheck the selected path at publication.
    private var displayAvailable: Bool {
        guard let scope = extras.scope, scope.standardContext != nil else { return false }
        return !runnerInFlight && preparedRunner == nil && rejectedRunner == nil &&
            forcedSince.isEmpty && lastError == nil && !ownerOutdated && !shuttingDown && !terminating
    }

    func observe(forRequest: Bool = false, observeActivity: Bool = false) -> Seen {
        let pass = beginPass()
        var records = readRecords()
        var obs = Observations(now: now(), shuttingDown: shuttingDown, boot: Proc.boot)
        obs.asleep = Self.asleepSeconds()
        guard var adoption = records.adoption.value else {
            return Seen(pass: pass, records: records, obs: obs, owner: nil, stored: nil)
        }
        let root = DataRoot(adoption.dataRoot)
        obs.intent = IntentFile.read(root)
        obs.exit = JSONFile.read(ExitRecord.self, at: root.exit)
        if let launch = records.launch.value {
            if let p = launch.process {
                obs.recorded = Proc.state(of: p)
                obs.spawnedByThisStarter = ordinaryChild(p.pid)
            }
            if launch.phase == .launching { obs.suspended = listSuspended(nonce: launch.nonce, executable: adoption.executable) }
        }
        if let target = records.pending.value?.target, !target.owned { obs.target = Proc.state(of: target.process) }
        if let pending = records.pending.value {
            obs.heartbeatAge = heartbeatAge(pending.id)
            obs.withdrawn = isWithdrawn(pending.id)
            obs.acknowledgedInTime = acknowledgedInTime(pending.id, at: pending.at) == true
            obs.heldAttempt = offRequest.flatMap { $0.held && !$0.asked ? $0.attempt : nil }
        }
        let ownAlive = records.launch.value?.phase == .running && obs.recorded?.isAlive == true
        let ownerObservedAt = Driver.monotonicSeconds()
        let display = AssistantDisplayObservation(ordinary: observeActivity, forRequest: forRequest, pass: pass,
            records: records, obs: obs, answered: ownAnswered, lifecycle: extras, now: ownerObservedAt,
            available: displayAvailable)
        var peer: Proc.Info?
        var image: Proc.Image?
        let (owner, activity, told) = readHostStatus(root, display: display,
                                                     asking: observeActivity && !forRequest && ownAlive && extras.scope != nil) { fd in
            peer = AppSocket.peer(fd)
            if let peer { image = Proc.image(of: peer.pid) }
            return true // Ordinary lifecycle observations retain their existing contract.
        }
        var sameInstall = false
        var needsID = false
        if !terminating, let peer, let owner, peer.pid == owner.pid, peer.startTime == owner.startTime,
           Proc.executable(of: peer.pid) == Driver.resolved(adoption.executable),
           image == nil || Proc.image(of: peer.pid) == image {
            sameInstall = true
            let ownChild = records.launch.value?.process.map { owner.core.isProcess($0) } == true
            needsID = ownChild && owner.capabilities?.contains("unified_updates") == true
            updates.observeGeneration(adoption, owner: owner, ownChild: ownChild)
        }
        var reportAdoptionID: String?
        if !terminating {
            let prepareRunner = config.runnerParent != nil && adoption.adoptionID == nil &&
                obs.intent.value?.desired == .running && !ownAlive && owner == nil &&
                discover(adoption)?.runner != nil && runnerAvailable()
            if updates.prepareAdoption(&adoption, needsID: needsID || prepareRunner), needsID {
                reportAdoptionID = adoption.adoptionID
            }
            records.adoption = .value(adoption)
        }
        obs.answering = owner?.core
        // A Terminal process may predate an upgrade or downgrade. A move
        // launches the installed executable, so ask that copy about chat.
        if owner != nil, !adoption.hostedEstablished, forRequest || records.pending.value?.kind == .move {
            // A move can wait long for a task to end. The launch asks once more.
            obs.answering?.chat = discover(adoption, fresh: forRequest, maxAge: 5)?.facts.chat
        }
        // A pairing start with its child ready needs the child's phone ids (the baseline, then a new phone): read
        // from the child's own `phone` status. A list it cannot read stays "not known".
        if let pending = records.pending.value, pending.kind == .pairing, pending.phase == .code, ownAlive, obs.answering != nil {
            obs.answering?.phoneIDs = phoneIDs(root)
        }
        if let launch = records.launch.value {
            if ownAlive, let p = launch.process, let core = owner?.core, core.isProcess(p) { ownAnswered = (launch.nonce, core.instanceID) }
            obs.ownInstance = ownAnswered?.nonce == launch.nonce ? ownAnswered?.instance : nil
        }
        var stored: Discovered?
        if let owner {
            stoppedDiscovery = nil
            obs.leaseHeld = true
            // Whoever answers says whether a supervisor runs, now; what it could not read stays unknown.
            if let supervisor = owner.supervisor { obs.supervisor = supervisor } else { obs.supervisorNotKnown = true }
        } else {
            if ownAlive {
                // The starter's own child is starting or restarting in place: it holds the lease or is about
                // to take it. The lease is not tried now, so that the try can never be what the child meets.
                obs.leaseHeld = true
            } else {
                let look = Lease.look(root)
                obs.leaseHeld = look.held
                obs.leaseLabel = look.label
                obs.leaseNotKnown = look.notKnown
            }
            // The stored facts, and whether a supervisor runs, are asked for when a rule may act on them:
            // a request, a pending operation, a launch that may follow. For the window alone, rarely.
            let mayLaunch = obs.intent.value?.desired == .running && !ownAlive
            var fresh: Discovered?
            if config.runnerParent != nil, let intent = obs.intent.value, intent.desired == .stopped,
               !ownAlive, stoppedDiscovery != intent {
                stoppedDiscovery = intent
                fresh = discover(adoption, fresh: true)
            } else if forRequest || records.pending.value != nil {
                fresh = discover(adoption, fresh: !adoption.hostedEstablished)
            } else if mayLaunch {
                fresh = discover(adoption, maxAge: records.launch.value?.hold == nil ? 5 : 60)
            } else if config.runnerParent != nil, obs.intent.value?.desired == .stopped,
                      discovered == nil || discoveryAdoption != adoption ||
                      (extras.requiresCheck && extras.scope != nil && !extras.exhausted && extras.reply?.confirmedDown != true) {
                fresh = discover(adoption, maxAge: 15)
            } else if Date().timeIntervalSince(lastAppContact) < 3 {
                fresh = discover(adoption, maxAge: 15)
            } else if let d = discovered, Date().timeIntervalSince(d.at) < 60 {
                fresh = d.value
            }
            obs.facts = fresh?.facts
            // A missing or unreadable answer is "not known", never "no supervisor".
            if let supervisor = fresh?.supervisor { obs.supervisor = supervisor } else { obs.supervisorNotKnown = true }
            stored = fresh ?? discovered?.value          // the window may show an older one
        }
        let storedAt = stored == nil ? nil : discovered?.at
        afterLook?()
        if sameInstall, let owner, owner.ownerKind == "host", owner.runner?.mainGeneration != nil,
           owner.runner?.hasExtras != nil, owner.hostAPI == 1,
           owner.capabilities?.contains("unified_updates") == true,
           let p = records.launch.value?.process, ownAlive, owner.core.isProcess(p),
           case .found(let info) = Proc.info(p.pid), info.ppid == 1, info.startTime == p.startTime,
           runnerAvailable(), isThisLaunch(p), records == readRecords() {
            obs.inheritedHost = true
        }
        var seen = Seen(pass: pass, records: records, obs: obs, owner: owner, peerImage: sameInstall ? image : nil,
                    verifiedInstallation: sameInstall, reportAdoptionID: reportAdoptionID, ownerObservedAt: ownerObservedAt,
                    stored: stored, storedAt: storedAt)
        observeExtras(&seen)
        if let display, let activity, displayAvailable, display.matchesPeer(peer, parent: getpid()),
           display.accepts(activity, seen: seen, lifecycle: extras, now: Self.monotonicSeconds()) {
            seen.displayActivity = (display, activity)
        }
        if let told { lastTold = (ownerObservedAt, told) }
        // One answer that leaves it out changes nothing.
        if sameInstall, let owner, records.pending.value?.whenIdle == true || owner.updates.map({ $0.explicitlyIdle != true }) == true,
           let last = lastTold, last.activity.mainGeneration == owner.runner?.mainGeneration,
           AssistantDisplayActivity.fresh(last.at, now: ownerObservedAt) {
            seen.waitingActivity = last.activity
        }
        return seen
    }

    func makeFresh(_ adoption: Adoption?) -> Fresh {
        func hex() -> String { String(format: "%016llx%016llx", UInt64.random(in: 0 ... .max), UInt64.random(in: 0 ... .max)) }
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        return Fresh(nonce: hex(), operationID: hex(), attemptID: hex(), seq: max(ms, (adoption?.lastSeq ?? 0) + 1))
    }

    // MARK: one pass

    public func tick() {
        // Control requests and runner callbacks also drive immediate passes.
        // Only the ordinary polling path opts into display observations.
        tick(observeActivity: false)
    }

    private func tick(observeActivity: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        // A lab or tester build acts on nothing while its root, or a folder it uses, has become a link (a restore
        // during a run): no record is read, no socket asked, nothing launched or signalled.
        if let problem = config.rootCheck?() {
            if lastError != "root" { log("not acting: \(problem)") }
            lastError = "root"
            // The window shows "needs attention" from nothing read through the link, and the passes go on (without
            // reading the records either), so that the starter acts again as soon as the link is gone.
            var s = Snapshot.empty(at: now())
            s.pass = beginPass()
            let code = WindowState.needsAttention("root").code
            s.view = code.name
            s.viewDetail = code.detail
            s.recordsReadable = false
            s.lastError = lastError
            s.shuttingDown = shuttingDown || terminating
            snapshotLock.lock()
            published = s
            snapshotLock.unlock()
            scheduleNext(after: Date().timeIntervalSince(lastAppContact) < 5 ? 1 : 5)
            return
        }
        if lastError == "root" { lastError = nil; log("acting again: the root is plain") }
        if terminating { return }
        settleWithdrawals()
        completePass(observe(observeActivity: observeActivity))
    }

    private func completePass(_ seen: Seen) {
        let fresh = makeFresh(seen.records.adoption.value)
        let result = Starter.pass(seen.records, seen.obs, timers: &timers, fresh: fresh)
        // The window already records a leave before asking for Stop. Observe
        // that record here, before any quit or signal, including after a crash.
        var updateFacts = updateSnapshot(seen, view: result.view.code.name)
        if !terminating {
            let leave = JSONFile.read(AppLeaveRecord.self, at: config.paths.leave)
            if let adoption = seen.records.adoption.value, updateFacts.observed == true, !leave.isNotKnown {
                let matching = leave.value.flatMap { $0.executable == adoption.executable && $0.dataRoot == adoption.dataRoot ? $0.started : nil }
                updates.poll(&updateFacts, adoption: adoption, leave: matching, limit: config.socketLimit,
                             verifiedInstallation: seen.verifiedInstallation)
                if matching == nil, !shuttingDown, !terminating {
                    if config.updaterConfigured, seen.verifiedInstallation {
                        updates.steps.dispatch(updateFacts, connected: Date().timeIntervalSince(lastAppContact) < 5,
                                               now: Self.monotonicSeconds())
                    }
                    if result.effects.isEmpty {
                        recoverParentage(seen, snapshot: updateFacts)
                        restartForRunner(seen, snapshot: updateFacts)
                    }
                }
            } else if updateFacts.adoptionAbsent == true || leave.value != nil {
                updates.invalidate()
            }
        }
        var failed = false
        for effect in result.effects {
            if !execute(effect) { failed = true; break }
            #if DRIVER && B7_GUEST && V9_GUEST
            if case .writeLaunch(let ended) = effect, ended.phase == .ended,
               seen.records.launch.value?.phase == .running, seen.obs.recorded == .gone {
                V9Interruption.ended(ended, seen: seen)
            }
            #endif
        }
        if !failed, result.effects.contains(where: { if case .sweep = $0 { return true } else { return false } }) { sweepFailedAt = nil }
        // An operation this pass ended is remembered with the state it ended in: the window's
        // question or message is about that operation, also when it is shown a moment later.
        if let before = seen.records.pending.value, readRecords().pending.value?.id != before.id {
            let code = result.view.code
            lastOutcome = Snapshot.Outcome(id: before.id, kind: before.kind.rawValue, whenIdle: before.whenIdle,
                                           targetOwned: before.target?.owned, targetInstance: before.target?.instanceID,
                                           condition: before.condition?.rawValue, view: code.name, detail: code.detail, at: now())
        }
        reconcileExtras(seen, idle: result.effects.isEmpty && !failed, watching: Date().timeIntervalSince(lastAppContact) < 5)
        publish(view: result.view, seen: seen, updateFacts: updateFacts)
        reschedule(busy: !result.effects.isEmpty)
    }

    /// The file was flushed before rename. After a starter restart, confirm the
    /// directory entry once before trusting a promotion inherited from disk.
    private func unconfirmedPromotion(from a: Adoption) -> String? {
        guard a.permissionsPassed == "full", let previous = a.permissionsBeforeFull else { return nil }
        if promotionFlush?.executable != a.executable || promotionFlush?.dataRoot != a.dataRoot {
            promotionFlush = (a.executable, a.dataRoot, flushAccessFolder(config.paths.support))
        }
        return promotionFlush?.succeeded == true ? nil : previous
    }

    // Called synchronously only after publication has matched this scope
    // to the original observation. Include the local recheck in its age.
    private func resumedForDisplay(_ display: AssistantDisplayObservation) -> Bool {
        guard let scope = extras.scope, scope == display.prior.scope,
              let current = scope.standardContext, current.ordinary,
              runnerLocal(current.adoption, intent: current.intent) == scope.local,
              matchesResumedRunner(current, local: scope.local) else { return false }
        let now = Self.monotonicSeconds()
        return !terminating && now < extras.nextCheck && AssistantDisplayActivity.fresh(display.observedAt, now: now)
    }

    private func publish(view: WindowState, seen: Seen, updateFacts: Snapshot) {
        // What is shown is what is stored now, after the pass's effects.
        let records = readRecords()
        var s = Snapshot.empty(at: now())
        s.pass = seen.pass
        let code = view.code
        s.view = code.name
        s.viewDetail = code.detail
        var intentReadable = !seen.obs.intent.isNotKnown
        var currentIntent: Stored<Intent> = .absent
        if let a = records.adoption.value {
            s.adoption = .init(executable: a.executable, dataRoot: a.dataRoot, hostedConsent: a.hostedConsent,
                               hostedEstablished: a.hostedEstablished, permissionsPassed: a.permissionsPassed,
                               cliVersion: seen.owner?.version ?? seen.stored?.version)
            s.adoption?.unconfirmedPromotionFrom = unconfirmedPromotion(from: a)
            currentIntent = IntentFile.read(DataRoot(a.dataRoot))
            let intent = Driver.intentFacts(observed: seen.obs.intent, now: currentIntent)
            s.desired = intent.desired
            s.intentCounter = intent.counter
            intentReadable = intent.readable
        }
        s.recordsReadable = !(records.adoption.isNotKnown || records.launch.isNotKnown || records.pending.isNotKnown) && intentReadable
        // The owner and lease fields are this installation's only when the pass looked at it, and it is still the one
        // adopted: a pass without an adoption looks at nothing and leaves them at their defaults.
        s.adoptionAbsent = seen.records.adoption == .absent && records.adoption == .absent
        if seen.records.adoption.isNotKnown { s.recordsReadable = false }
        if let looked = seen.records.adoption.value, let a = records.adoption.value {
            s.observed = looked.executable == a.executable && looked.dataRoot == a.dataRoot
        } else {
            s.observed = false
        }
        if let l = records.launch.value {
            s.launch = .init(phase: l.phase.rawValue, purpose: l.purpose.rawValue, hold: l.hold?.rawValue, crashes: l.crashes.count,
                             answered: l.answered)
            if let owner = seen.owner, let p = l.process, l.phase == .running { s.ownerIsOwnChild = owner.core.isProcess(p) }
        }
        if let p = records.pending.value {
            var unanswered = 0
            if let a = p.attempt, a.decision == nil, let since = timers.firstSeen["silence:\(a.id)"] { unanswered = max(0, now() - since) }
            s.pending = .init(id: p.id, kind: p.kind.rawValue, phase: p.phase.rawValue, whenIdle: p.whenIdle, cancelling: p.cancelling,
                              decision: p.attempt?.decision?.rawValue, unanswered: unanswered, targetOwned: p.target?.owned,
                              acknowledged: p.acknowledged == true, baselineTaken: p.phoneBaseline != nil)
        }
        if s.observed == true {
            if records == seen.records, intentReadable, s.intentCounter == seen.obs.intent.value?.counter {
                s.extras = seen.extras
            } else if seen.extras != nil {
                // Something was recorded after the look. What is known of the others still stands.
                if extras.scope != nil {
                    s.extras = extras.snapshot(stopping: currentIntent.value?.desired == .stopped, busy: true, checked: false)
                }
                if s.view == "off" { s.view = "not_known" }
            }
            s.extraRetry = extraRetry
            if seen.owner == nil, records.pending.value.map({ $0.kind == .start }) ?? true, startsLater(currentIntent.value) {
                // While the runner says nothing at all, no new try is made. Then the looks without an answer count.
                s.startTries = max(startTries.count, extras.failures)
            }
            s.ownerParentedHere = updateFacts.ownerParentedHere
            s.lastGeneration = updateFacts.lastGeneration
            s.engineSubmissionID = updateFacts.engineSubmissionID
            s.installationID = updateFacts.installationID
            s.engineSubmissionRefused = updateFacts.engineSubmissionRefused
            s.updateSettlement = updateFacts.updateSettlement
            s.appStepInProgress = updateFacts.appStepInProgress
        }
        s.owner = seen.owner
        s.ownerObservedAt = seen.ownerObservedAt
        s.waitingActivity = seen.waitingActivity
        engineChecks.observe(&s, verified: seen.verifiedInstallation)
        s.leaseHeld = seen.obs.leaseHeld
        s.leaseLabel = seen.obs.leaseLabel
        s.stored = seen.stored
        s.storedAt = seen.storedAt
        let folders = JSONFile.read(ToolFolders.self, at: config.paths.toolFolders).value
        s.toolFolders = folders
        s.toolFoldersChanged = folders?.changed() ?? false
        s.sweepNotExamined = sweepNotExamined
        s.lastError = lastError
        s.outcome = lastOutcome
        s.leaseNotKnown = seen.obs.leaseNotKnown
        s.ownerOutdated = ownerOutdated
        s.shuttingDown = shuttingDown || terminating
        if let (display, activity) = seen.displayActivity, displayAvailable, let report = display.context.owner {
            var displaySnapshot = s
            displaySnapshot.starter = starterID
            s.displayActivity = display.publication(activity, seen: seen, snapshot: displaySnapshot, records: records,
                intent: currentIntent, lifecycle: extras, now: Self.monotonicSeconds(),
                confirmed: updates.confirmedRunnerReport(display.context.adoption, process: display.process, owner: report),
                resumed: resumedForDisplay(display))
        }
        snapshotLock.lock()
        published = s
        snapshotLock.unlock()
    }

    /// The saved choice as a snapshot shows it: what is stored now (after the pass's effects) and whether it could be
    /// read, both from that one read. A choice the pass itself could not read is not readable either, so "no choice
    /// saved" is said only of a read that found none.
    static func intentFacts(observed: Stored<Intent>, now: Stored<Intent>) -> (desired: String?, counter: Int?, readable: Bool) {
        (now.value?.desired.rawValue, now.value?.counter, !observed.isNotKnown && !now.isNotKnown)
    }

    /// The last published view, with this starter's name and the number of passes it has begun as it is read out. Safe
    /// from any thread; it marks the app as looking.
    public func snapshot() -> Snapshot {
        snapshotLock.lock()
        var s = published
        s.starter = starterID
        s.begun = passesBegun
        snapshotLock.unlock()
        if s.displayActivity != nil, terminating || s.displayActivity(at: Self.monotonicSeconds()) == nil {
            s.displayActivity = nil
        }
        return s
    }

    /// Seconds on a clock that keeps counting during sleep and is never set (an app asleep is an app silent).
    public static func monotonicSeconds() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000 }

    /// How long this Mac has slept since it started: one clock counts during sleep, the other stands still.
    static func asleepSeconds() -> Double {
        let awake = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let all = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        return Double(all > awake ? all - awake : 0) / 1_000_000_000
    }

    /// The app's pairing window is open (design §7.3). Safe from any thread: the starter notes it as the
    /// message arrives, before the request waits its turn on the driver's queue, and keeps that arrival time.
    public func notePairingAlive(_ id: String) {
        let at = Driver.monotonicSeconds()
        flagLock.lock()
        pairingAliveAt[id] = at
        if firstBeatAt[id] == nil { firstBeatAt[id] = now() }
        if pairingAliveAt.count > 8, let oldest = pairingAliveAt.min(by: { $0.value < $1.value })?.key { pairingAliveAt[oldest] = nil }
        if firstBeatAt.count > 8, let oldest = firstBeatAt.min(by: { $0.value < $1.value })?.key { firstBeatAt[oldest] = nil }
        flagLock.unlock()
    }

    /// Whether the operation's first heartbeat arrived within the acknowledgement's limit of its `at` (nil: none has
    /// arrived in this process).
    func acknowledgedInTime(_ id: String, at: Int) -> Bool? {
        flagLock.lock()
        defer { flagLock.unlock() }
        guard let first = firstBeatAt[id] else { return nil }
        return first - at < Starter.pairingAcknowledgeLimit
    }

    /// A `cancel` arrived for this operation (§6.1 item 2). Safe from any thread, noted before the request waits its
    /// turn, and ordered against the irreversible steps (`actionGate`): every later check sees it. It is stored as it
    /// arrives, so that a starter that dies before its queue writes the cancel leaves it to the next one; a store that
    /// fails is remembered and tried again, and an unreadable store is never overwritten.
    public func noteWithdrawn(_ id: String) {
        actionGate.lock()
        defer { actionGate.unlock() }
        flagLock.lock()
        let new = !withdrawnOps.contains(id)
        withdrawnOps.insert(id)
        if new {
            withdrawnOrder.append(id)
            if withdrawnOrder.count > 64 { withdrawnOrder.removeFirst(withdrawnOrder.count - 64) }
        }
        let store = new || withdrawalsNotStored
        flagLock.unlock()
        if store { storeWithdrawals() }
    }

    /// The withdrawals, merged with what is stored and written back in arrival order (the newest last; the last 32 are
    /// kept, so the newest never goes). Under `actionGate`, or on the driver's queue. A store that cannot be read is left
    /// as it is: it is still "not known".
    private func storeWithdrawals() {
        flagLock.lock()
        let mine = withdrawnOrder
        let failing = withdrawalStoresFail
        flagLock.unlock()
        let ok: Bool
        switch JSONFile.read([String].self, at: config.paths.withdrawn) {
        case .notKnown:
            ok = false
        case .absent, .value:
            var stored = JSONFile.read([String].self, at: config.paths.withdrawn).value ?? []
            stored.removeAll { mine.contains($0) }
            stored.append(contentsOf: mine)
            if stored.count > 32 { stored.removeFirst(stored.count - 32) }
            ok = !failing && JSONFile.write(stored, to: config.paths.withdrawn)
        }
        flagLock.lock()
        withdrawalsNotStored = !ok
        flagLock.unlock()
    }

    /// On every pass: a store that failed is tried again, and stored withdrawals that could not be read are read again.
    private func settleWithdrawals() {
        flagLock.lock()
        let unreadable = withdrawalsUnreadable, notStored = withdrawalsNotStored
        flagLock.unlock()
        if unreadable, case .value(let ids) = JSONFile.read([String].self, at: config.paths.withdrawn) {
            flagLock.lock()
            withdrawnOps.formUnion(ids)
            withdrawnOrder = Array((ids.filter { !withdrawnOrder.contains($0) } + withdrawnOrder).suffix(64))
            withdrawalsUnreadable = false
            flagLock.unlock()
        } else if unreadable, case .absent = JSONFile.read([String].self, at: config.paths.withdrawn) {
            flagLock.lock()
            withdrawalsUnreadable = false
            flagLock.unlock()
        }
        if notStored {
            actionGate.lock()
            storeWithdrawals()
            actionGate.unlock()
        }
    }

    func isWithdrawn(_ id: String) -> Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        return withdrawalsUnreadable || withdrawnOps.contains(id)
    }

    /// Whether withdrawals known here could not be stored yet (tests).
    var withdrawalsStored: Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        return !withdrawalsNotStored
    }

    /// Seconds since the latest heartbeat for this operation arrived; nil when none has in this process.
    func heartbeatAge(_ id: String) -> Int? {
        flagLock.lock()
        defer { flagLock.unlock() }
        return pairingAliveAt[id].map { Int(Driver.monotonicSeconds() - $0) }
    }

    /// Tests only: the latest heartbeat for this operation arrived this many seconds earlier than it did.
    func ageHeartbeat(_ id: String, by seconds: Double) {
        flagLock.lock()
        pairingAliveAt[id] = pairingAliveAt[id].map { $0 - seconds }
        flagLock.unlock()
    }

    private func pairingAlive(_ id: String) -> Bool {
        heartbeatAge(id).map { $0 < Starter.pairingHeartbeatLimit } ?? false
    }

    /// The app is looking: passes run every second for a while.
    public func noteAppContact() {
        queue.async {
            let idle = Date().timeIntervalSince(self.lastAppContact) >= 5
            self.lastAppContact = Date()
            if idle, !self.shuttingDown { self.tick(observeActivity: true) }
        }
    }

    // MARK: the clock

    public func start() {
        queue.async {
            self.tick()
        }
    }

    /// The next pass, without reading anything (see the root check in `tick`).
    private func scheduleNext(after seconds: Double) {
        timer?.cancel()
        guard !shuttingDown else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + seconds)
        t.setEventHandler { [weak self] in self?.tick(observeActivity: true) }
        t.resume()
        timer = t
    }

    private func reschedule(busy: Bool) {
        timer?.cancel()
        guard !shuttingDown else { return }
        let records = readRecords()
        let watching = Date().timeIntervalSince(lastAppContact) < 5
        let inProgress = busy || records.pending.value != nil
            || records.launch.value.map({ $0.phase != .ended || $0.owesSweep }) == true && published.view != "running"
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + (watching || inProgress ? 1 : 5))
        t.setEventHandler { [weak self] in self?.tick(observeActivity: true) }
        t.resume()
        timer = t
    }

    private func watchExit(_ pid: Int32) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        source.setEventHandler { [weak self] in
            var status: Int32 = 0
            waitpid(pid, &status, WNOHANG)
            self?.exitSources[pid]?.cancel()
            self?.exitSources[pid] = nil
            self?.forcedSince[pid] = nil
            if self?.shuttingDown == false { self?.tick() }
        }
        exitSources[pid] = source
        source.resume()
    }

    // MARK: effects

    private func fail(_ what: String) -> Bool {
        if lastError != what { log("effect failed: \(what)") }
        lastError = what
        return false
    }

    private func ordinaryChild(_ pid: Int32) -> Bool {
        spawnedHere.contains(pid)
    }

    func execute(_ effect: Effect) -> Bool {
        if shuttingDown || terminating { return false }
        switch effect {
        case .writeLaunch(let record):
            return JSONFile.write(record, to: config.paths.launch) || fail("could_not_save")
        case .writePending(let op):
            if let op { return JSONFile.write(op, to: config.paths.pending) || fail("could_not_save") }
            return JSONFile.remove(config.paths.pending) || fail("could_not_save")
        case .writeAdoption(let adoption):
            return JSONFile.write(adoption, to: config.paths.adoption) || fail("could_not_save")
        case .writeIntent(let desired, let operation, let expected):
            guard let adoption = readRecords().adoption.value else { return false }
            // A pairing start's promotion is refused, under the intent's lock, once its withdrawal has arrived or its window
            // has not been heard from within the limit (§6.1 items 2 and 3), and the check and the write are one step
            // against a withdrawal (`actionGate`). Only a pairing start's: a move accepted before its cancel arrived is
            // still carried out (design §6.3).
            let pendingNow = readRecords().pending
            // A running intent is written only for the operation that asks for it, read now: its own readable record.
            // Every rule that writes one does so with that operation pending (a start, a promotion, a Stop put back). An
            // unreadable record, none, or another operation's may hide a pairing start's, whose checks below must not be
            // skipped; nothing is written, and the next pass decides again.
            if desired == .running, pendingNow.value?.id != operation { return false }
            let promotion = desired == .running && pendingNow.value?.kind == .pairing
            let veto: () -> Bool = {
                guard promotion else { return false }
                let refused = self.isWithdrawn(operation) || !self.pairingAlive(operation)
                if !refused { self.afterLastCheck?() }
                return refused
            }
            if promotion { actionGate.lock() }
            let written = IntentFile.write(DataRoot(adoption.dataRoot), desired: desired, operation: operation, expectedCounter: expected,
                                           now: now(), veto: veto)
            if promotion { actionGate.unlock() }
            switch written {
            case .write, .alreadyDone, .superseded:
                if lastError == "could_not_save" { lastError = nil }
                // Off is saved: a start that waited for the tool folders waits no more, and its message goes with it.
                if desired == .stopped, lastError == "tool_folders" { lastError = nil }
                // The new phone may have asked for the assistants before On was decided. It asks again after a report.
                if promotion { updates.reportAgain() }
                return true
            case .notKnown:
                return fail("could_not_save")
            }
        case .launch(let purpose, let op, let nonce, let counter, let crashes):
            return launch(purpose: purpose, op: op, nonce: nonce, counter: counter, crashes: crashes)
        case .resume(let p):
            guard ordinaryChild(p.pid), Proc.state(of: p) == .alive(stopped: true) else { return false }
            // A child left suspended (its resume failed, or the starter was interrupted) is let run only through
            // the same last look as any launch: a Stop decided since, or a pairing window closed since, ends it.
            let records = readRecords()
            guard let adoption = records.adoption.value, let record = records.launch.value,
                  record.process == p, record.phase == .spawned, !record.neverRan else { return false }
            // What is already decided comes first: an Off that can be read ends the child now, whatever else
            // is not known. Only a launch that is still wanted asks about a supervisor (design §11: one may
            // have appeared since the launch was prepared); not known, the child stays suspended and the
            // next pass asks again.
            func stillWanted() -> Bool {
                launchStillWanted(adoption, purpose: record.purpose, op: record.op, counter: record.intentCounter) && !terminating
            }
            var wanted = stillWanted()
            if wanted {
                if preparedRunner != nil && runnerInFlight { return false }
                beforeResume?()
                if let plan = preparedRunner {
                    if validSuspension(plan, process: p, record: record),
                       let current = discover(adoption, fresh: true),
                       checkedRunnerLaunch(adoption, intent: plan.intent, nonce: record.nonce, discovery: current,
                                           suspended: p, expected: plan.instance) == plan {
                        if plan.instance != nil {
                            challengeSuspended(plan, process: p, record: record)
                            return false
                        }
                        if resumeApproved(plan, process: p, record: record) { preparedRunner = nil; return true }
                    }
                    if plan.instance != nil { startLater(record.intentCounter) }
                    wanted = false
                } else {
                    guard let supervisor = discover(adoption, fresh: true)?.supervisor else { return false }
                    let features = Proc.environment(of: p.pid)?["BRIGLIA_HOST_FEATURES"]
                    // Connecting a phone runs no other assistants yet, so it needs no plan.
                    wanted = !supervisor && (record.purpose == .pairing || features?.split(separator: ",").contains("runner_v1") != true)
                }
            }
            // The last look and the resume are one step against a withdrawal (`actionGate`), as for a launch.
            actionGate.lock()
            if wanted { wanted = stillWanted() }
            if wanted, readRecords().launch == .value(record) {
                afterLastCheck?()
                let resumed = signalRecorded(p, SIGCONT)
                actionGate.unlock()
                return resumed
            }
            actionGate.unlock()
            preparedRunner = nil
            rejectSuspended(record)
            return false
        case .killSuspended(let p):
            // Only ever a child that has not run one instruction.
            guard Proc.state(of: p) == .alive(stopped: true) else { return Proc.state(of: p) == .gone }
            signalRecorded(p, SIGKILL)
            return Proc.waitGone(p, seconds: 3)
        case .forcedEnd(let p):
            return forcedEnd(p)
        case .sweep(let nonce):
            return sweep(nonce: nonce)
        case .sendQuit(let attempt, let target, let stop, let condition):
            // A `quit` to a Briglia the starter did not launch goes out only for the pending operation it belongs to, read
            // now: an unreadable record (it may be a pairing start's) or another operation sends nothing. A pairing start's
            // hand-over has its last check in `send`, after the look for a supervisor, held through the request.
            let records = readRecords()
            var pairing: String?
            if !target.owned {
                guard let op = records.pending.value, op.attempt?.id == attempt.id else { return false }
                if op.kind == .pairing, op.phase == .handover { pairing = op.id }
            }
            let update = !stop && target.owned && records.pending.value?.attempt?.id == attempt.id &&
                records.pending.value?.updateHandover == true
            send(Self.quitBody(attempt, target: target, stop: stop, condition: condition),
                 expecting: "quit_result", attempt: attempt, target: target, toCancel: false, pairing: pairing, update: update)
            return true
        case .sendQuitCancel(let attempt, let target):
            send(["type": "quit_cancel", "attempt": attempt.id, "seq": attempt.seq],
                 expecting: "quit_cancel_result", attempt: attempt, target: target, toCancel: true)
            return true
        case .capturePath(let target):
            return capturePath(target)
        case .exitStarter:
            log("exiting for the new starter")
            config.exitStarter()
            return false
        }
    }

    func rejectSuspended(_ original: LaunchRecord) {
        guard let p = original.process, Proc.state(of: p) == .alive(stopped: true),
              readRecords().launch == .value(original) else { return }
        signalRecorded(p, SIGKILL)
        var record = original
        record.neverRan = true
        JSONFile.write(record, to: config.paths.launch)
        if Proc.waitGone(p, seconds: 3) {
            record.phase = .ended
            JSONFile.write(record, to: config.paths.launch)
        }
    }

    func resumeApproved(_ plan: RunnerLaunch, process: ProcessIdentity, record: LaunchRecord) -> Bool {
        actionGate.lock()
        defer { actionGate.unlock() }
        afterLastCheck?()
        guard preparedRunner == plan, ordinaryChild(process.pid),
              validSuspension(plan, process: process, record: record),
              plan.local.records.pending.value?.kind != .stop, !terminating else { return false }
        guard signalRecorded(process, SIGCONT) else { return false }
        resumedRunner = plan
        startTries = StartTries()
        return true
    }

    /// Design §5.2, steps 1 to 6.
    private func launch(purpose: LaunchPurpose, op: String?, nonce: String, counter: Int, crashes: [CrashEntry]) -> Bool {
        let records = readRecords()
        guard let adoption = records.adoption.value else { return false }
        let intent = IntentFile.read(DataRoot(adoption.dataRoot))
        switch purpose {
        case .ordinary:
            guard intent.value?.desired == .running, intent.value?.counter == counter else { return false }
        case .pairing:
            guard let p = records.pending.value, p.kind == .pairing, p.phase == .launching, p.id == op, !p.cancelling,
                  intent.value?.desired != .running, !intent.isNotKnown, !IntentRules.newerDecided(intent, than: p) else { return false }
        }
        if let l = records.launch.value, l.phase != .ended { return false }
        if let problem = Finder.pathProblem(adoption.executable, home: config.home) { return fail("executable:\(problem)") }
        // The user's tool folders are part of what is launched: an unreadable record is not "none".
        // The environment is built from one successful read, never from a second one that may fail.
        var stored = storedToolFolders()
        if stored.isNotKnown { return fail("tool_folders") }
        // No source 1 stored yet: the CLI's own record of the folders it ran with is taken in here, whichever
        // request led to this launch. If it exists and cannot be read or saved, nothing is launched without it.
        if (stored.value ?? ToolFolders()).ran.at == nil {
            guard adoptRecordedPath(adoption) else { return fail("tool_folders") }
            stored = storedToolFolders()
            if stored.isNotKnown { return fail("tool_folders") }
        }
        var env = environment(for: adoption, nonce: nonce, folders: stored.value ?? ToolFolders())
        guard let version = Finder.version(of: adoption.executable, environment: environment(for: adoption, nonce: nil)),
              Finder.isAtLeast(version, config.minimumVersion) else { return fail("executable:version") }
        guard let current = discover(adoption, fresh: true) else { return fail("discover") }
        if purpose == .ordinary, !adoption.hostedEstablished {
            guard current.version == version,
                  Checks.mayStartOrdinary(adoption, running: nil, facts: current.facts) == nil else { return false }
        }
        var plan: RunnerLaunch?
        if purpose == .ordinary, let intent = intent.value, current.runner != nil,
           current.version.utf8.elementsEqual(version.utf8),
           current.supervisor == false || records.pending == .absent || records.pending.value?.kind == .start {
            plan = checkedRunnerLaunch(adoption, intent: intent, nonce: nonce, discovery: current)
        }
        guard current.supervisor == false || plan?.instance != nil else {
            // The runner had just answered, or this launch wasn't decided. The check can fail for a moment.
            if current.supervisor == true, purpose == .ordinary, extras.instance != nil { startLater(counter) }
            return false
        }
        guard readRecords() == records, config.rootCheck?() == nil else { return false }
        let pairs = purpose == .pairing && current.runner != nil && runnerAvailable()
        if plan != nil || pairs { env["BRIGLIA_HOST_FEATURES"]?.append(",runner_v1") }
        if lastError == "discover" || lastError == "tool_folders" { lastError = nil }
        if terminating { return false }

        var record = LaunchRecord(nonce: nonce, phase: .launching, purpose: purpose, op: op, intentCounter: counter, crashes: crashes)
        guard JSONFile.write(record, to: config.paths.launch) else { return fail("could_not_save") }
        rotateLog()
        switch Spawn.suspended(executable: adoption.executable, arguments: ["daemon"], environment: env, output: config.paths.childLog,
                               workingDirectory: config.home.path) {
        case .failure(let failure):
            record.phase = .ended
            record.neverRan = true
            JSONFile.write(record, to: config.paths.launch)
            return fail("spawn:\(failure.what)")
        case .success(let identity):
            spawnedHere.insert(identity.pid)
            watchExit(identity.pid)
            record.phase = .spawned
            record.process = identity
            record.unique = Proc.unique(of: identity.pid)?.id
            /// The child has run nothing: it is ended, and the record says so when it can be written.
            func neverRuns(_ why: String?) -> Bool {
                signalRecorded(identity, SIGKILL)
                // "Never ran" is stored first, so that no later pass resumes this child. "Ended" is written only
                // once the child is known to be gone: until then the record stays recoverable, and the next
                // pass ends the suspended child (found by its record, or by its nonce) before it says so (§5.2).
                record.neverRan = true
                JSONFile.write(record, to: config.paths.launch)
                if Proc.waitGone(identity, seconds: 3) {
                    record.phase = .ended
                    JSONFile.write(record, to: config.paths.launch)
                }
                return why.map { fail($0) } ?? false
            }
            guard JSONFile.write(record, to: config.paths.launch) else { return neverRuns("could_not_save") }
            // The starter was told to end while this launch was being prepared: nothing is resumed.
            if terminating { return neverRuns(nil) }
            plan?.local.records.launch = .value(record)
            preparedRunner = plan
            guard execute(.resume(identity)) else { return false }
            record.phase = .running
            guard JSONFile.write(record, to: config.paths.launch) else { return fail("could_not_save") }
            #if DRIVER && B7_GUEST && V9_GUEST
            V9Interruption.launched(record)
            #endif
            if lastError?.hasPrefix("executable") == true || lastError?.hasPrefix("spawn") == true { lastError = nil }
            startTries = StartTries()
            pairingRunner = pairs ? nonce : nil
            launchedWithoutRunner = plan == nil && !pairs ? nonce : nil
            runnerRepair = (plan == nil ? runnerRepair.counter : 0, 0, 0)
            log("launched pid \(identity.pid) purpose \(purpose.rawValue)")
            return true
        }
    }

    /// Whether a launch is still what was decided, looked at afresh: the intent's generation, and for a
    /// pairing launch the operation and the app's open window. Asked at the point that lets a child run,
    /// on every path that resumes one (the launch itself, and the recovery of a child left suspended).
    private func launchStillWanted(_ adoption: Adoption, purpose: LaunchPurpose, op: String?, counter: Int) -> Bool {
        let records = readRecords()
        // An Off that is recorded and has not written `stopped` yet is a decision already: nothing is let run under it.
        // A record that cannot be read may be one: nothing is let run on "cannot tell" either.
        if records.adoption != .value(adoption) || config.rootCheck?() != nil ||
            records.pending.isNotKnown || records.pending.value?.kind == .stop { return false }
        let intent = IntentFile.read(DataRoot(adoption.dataRoot))
        switch purpose {
        case .ordinary:
            return intent.value?.desired == .running && intent.value?.counter == counter
        case .pairing:
            guard let p = records.pending.value, p.kind == .pairing, p.phase == .launching, p.id == op, !p.cancelling,
                  p.acknowledged == true, !isWithdrawn(p.id),
                  intent.value?.desired != .running, !intent.isNotKnown, !IntentRules.newerDecided(intent, than: p) else { return false }
            return pairingAlive(p.id)
        }
    }

    private func rotateLog() {
        let log = config.paths.childLog
        if let size = (try? FileManager.default.attributesOfItem(atPath: log.path))?[.size] as? Int, size > 5 << 20 {
            let old = log.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: log, to: old)
        }
    }

    /// Design §6.5: SIGTERM to the child; after 20 s, SIGKILL to its group. Each after an identity check.
    private func forcedEnd(_ p: ProcessIdentity) -> Bool {
        guard readRecords().launch.value?.process == p, p.pid > 1 else { return false }
        guard Proc.state(of: p).isAlive else { return true }
        if let since = forcedSince[p.pid] {
            if Date().timeIntervalSince(since) >= config.forcedKillAfter {
                // The group only through its leader's checks: the leader must still be the recorded child.
                // The leader is in that group, so it is already ending when it is signalled on its own (in case it
                // left the group): that it is gone or going then is no refusal, and nothing is reported.
                if signalRecorded(p, SIGKILL, group: true) { signalRecorded(p, SIGKILL, quiet: true) }
            }
        } else {
            forcedSince[p.pid] = Date()
            signalRecorded(p, SIGCONT)                          // a stopped child could not act on the request
            signalRecorded(p, SIGTERM)
        }
        return true
    }

    /// Design §9. The sweep stays owed when the lease cannot be taken.
    private func sweep(nonce: String) -> Bool {
        let records = readRecords()
        guard let adoption = records.adoption.value, var launch = records.launch.value, launch.nonce == nonce, launch.owesSweep else { return false }
        if let p = launch.process, Proc.state(of: p) != .gone { return false }
        if let failed = sweepFailedAt, Date().timeIntervalSince(failed) < 30 { return false }
        guard let lease = Lease.take(DataRoot(adoption.dataRoot)) else { return false }
        defer { lease.unlock() }
        // A lab or tester build's launches all carry its own data root in the environment they started with.
        let dataHome = config.expectedDataRoot == nil ? nil : config.extraEnvironment["XDG_DATA_HOME"]
        let dead = Sweep.Launch(nonce: nonce, daemon: launch.process, unique: launch.unique, briglia: Driver.resolved(adoption.executable),
                                dataHome: dataHome)
        let outcome = Sweep.run(dead, settle: config.sweepSettle, stop: { [weak self] in self?.terminating ?? true }, table: .real)
        if terminating { return false }
        sweepNotExamined = outcome.notSwept
        log("sweep of launch \(nonce.prefix(8)): ended \(outcome.ended), left alone \(outcome.notSwept) (started by it, or changed meanwhile: not this launch's by their own marker, or not examinable)\(outcome.clean ? "" : outcome.listingFailed ? ", the process listing failed" : ", not finished")")
        guard outcome.clean else {
            sweepFailedAt = Date()
            return fail("sweep_failed")
        }
        if lastError == "sweep_failed" { lastError = nil }
        launch.swept = true
        return JSONFile.write(launch, to: config.paths.launch) || fail("could_not_save")
    }

    static func quitBody(_ attempt: Attempt, target: Target, stop: Bool, condition: StopCondition) -> [String: Any] {
        ["type": "quit", "attempt": attempt.id, "seq": attempt.seq, "instance_id": target.instanceID,
         "intent": stop ? "stop" : "handover", "condition": condition.rawValue]
    }

    // Transport correlation and peer checks belong to the caller.
    static func quitDecision(_ reply: [String: Any], attempt: Attempt) -> QuitDecision? {
        guard reply["attempt"] as? String == attempt.id else { return nil }
        return QuitWire.decision(reply)
    }

    /// The request of an Off to our own first assistant. It waits until the other assistants' runner has been
    /// looked at, but not for long: a first assistant that answers must be asked, not ended by force.
    private struct OffRequest {
        let attempt: String
        /// Since when only the look itself has been waited for.
        var since: Double?
        var held = false
        var asked = false
    }
    static let offWaits = 10.0

    private func waitsForRunner(_ attempt: Attempt) -> Bool {
        var request = offRequest.flatMap { $0.attempt == attempt.id ? $0 : nil } ?? OffRequest(attempt: attempt.id)
        defer { offRequest = request }
        let now = Self.monotonicSeconds()
        // A command that is on its way ends by itself.
        if !runnerInFlight, request.since == nil { request.since = now }
        request.held = runnerInFlight || (!extras.exhausted && now - (request.since ?? now) < Self.offWaits)
        return request.held
    }

    /// `pairing`: the pairing start whose hand-over this `quit` is. Its last check (a withdrawal that has arrived, a window
    /// not heard from within the limit) comes after the look for a supervisor, and the gate (`actionGate`) is held from that
    /// check through the request: a withdrawal that arrives meanwhile is ordered after it, and the hand-over step then
    /// cancels what was asked (`quit_cancel`).
    private func send(_ body: [String: Any], expecting type: String, attempt: Attempt, target: Target, toCancel: Bool,
                      pairing: String? = nil, update: Bool = false, challenged: RunnerLifecycle.Scope? = nil) {
        let records = readRecords()
        guard let adoption = records.adoption.value, Proc.state(of: target.process).isAlive else { return }
        let root = DataRoot(adoption.dataRoot)
        let intent = IntentFile.read(root)
        let image = Proc.image(of: target.process.pid)
        func sameTarget(_ owner: OwnerStatus) -> Bool {
            owner.instanceID == target.instanceID && owner.core.isProcess(target.process) && owner.ownerKind != "supervised"
        }
        let off = target.owned && !toCancel && !update && body["intent"] as? String == "stop"
        if off, offRequest?.attempt == attempt.id { offRequest?.held = false }
        var unchecked = false
        // Design §11 at the decision itself: a quit goes to a Briglia the starter did not launch only when it is
        // known, now, that no supervisor runs the assistants. Whoever answers says it; otherwise it is asked afresh.
        if !target.owned, !toCancel {
            guard let owner = hostStatus(root), sameTarget(owner), owner.supervisor == false else { return }
            afterSupervisorLook?()
            guard discover(adoption, fresh: true)?.supervisor == false,
                  let latest = hostStatus(root), sameTarget(latest), latest.supervisor == false else { return }
        } else if target.owned, !toCancel, challenged == nil, config.runnerParent != nil,
                  let owner = hostStatus(root), owner.supervisor != false {
            guard sameTarget(owner), owner.ownerKind == "host", isThisLaunch(target.process),
                  records.launch.value?.process == target.process,
                  case .found(let info) = Proc.info(target.process.pid) else { return }
            unchecked = off && !waitsForRunner(attempt)
            guard unchecked || (owner.supervisor == true && owner.runner?.mainGeneration != nil) else { return }
            // A reparented daemon cannot participate in runner control.
            // Recover only this recorded daemon, then probe with a free lease.
            if info.ppid != 1, !unchecked {
                guard info.ppid == getpid(), !runnerInFlight, !extras.exhausted, let scope = extras.scope,
                      let context = scope.standardContext, scope.local.records == records, context.supervisor == true,
                      !update || RunnerContext.Owner.reported(owner, now: now()),
                      context.owner == RunnerContext.Owner(owner), context.intent == intent.value,
                      runnerBinding(context)?.local == scope.local else { return }
                runner(.status(), for: context) { [weak self] answer in
                    guard let self, self.runnerBinding(context)?.local == scope.local,
                          self.extras.scope == scope else { return }
                    switch answer {
                    case .running, .stopping: break
                    // Asked again with the next attempt, as long as it takes.
                    default: return self.extras.receive(answer, action: .status(), now: Self.monotonicSeconds())
                    }
                    self.send(body, expecting: type, attempt: attempt, target: target, toCancel: false,
                              pairing: pairing, update: update, challenged: scope)
                }
                return
            }
        }
        let gated = pairing != nil
        if gated { actionGate.lock() }
        defer { if gated { actionGate.unlock() } }
        if let pairing {
            guard !isWithdrawn(pairing), pairingAlive(pairing) else { return }
            afterLastCheck?()
        }
        func ask(_ object: UpdateWire.Object) -> Result<UpdateWire.Object, AppSocket.Failure> {
            if !toCancel && target.owned {
                if let challenged {
                    guard let context = challenged.standardContext,
                          case .hosted(_, let peerImage, let process, let nonce) = challenged.local.primary,
                          process == target.process, peerImage == image,
                          case .success(let raw) = AppSocket.request(["type": "host_status"], on: root.socket,
                              expecting: "host_status_result", ref: UpdateNotice.freshID(), limit: config.socketLimit,
                              verifyPeer: { fd in
                                  guard let peer = AppSocket.peer(fd), peer.pid == process.pid,
                                        peer.startTime == process.startTime, peer.ppid == getpid() else { return false }
                                  return Proc.image(of: peer.pid) == peerImage
                              }),
                          (raw["owner"] as? [String: Any])?["nonce"] as? String == nonce,
                          let latest = OwnerStatus.decode(raw), sameTarget(latest), latest.supervisor == true,
                          latest.runner?.mainGeneration == context.mainGeneration,
                          latest.runner?.hasExtras == context.hasExtras,
                          latest.hostAPI == 1, latest.registry == true,
                          latest.capabilities?.contains("unified_updates") == true,
                          latest.dataRoot?.utf8.elementsEqual(adoption.dataRoot.utf8) == true,
                          latest.updates?.executable?.utf8.elementsEqual(adoption.executable.utf8) == true,
                          latest.intentCounter == context.intent.counter,
                          context.ordinaryVersion.map({ latest.version.utf8.elementsEqual($0.utf8) }) ?? true,
                          (context.ordinary && !update) || RunnerContext.Owner.reported(latest, now: now()),
                          latest.ownerKind == "host", RunnerContext.Owner(latest) == context.owner,
                          runnerBinding(context)?.local == challenged.local else { return .failure(.wrongPeer) }
                } else if config.runnerParent != nil {
                    if let latest = hostStatus(root) {
                        guard sameTarget(latest), latest.ownerKind == "host",
                              unchecked || latest.supervisor == false || (latest.supervisor == true &&
                                latest.runner?.mainGeneration != nil && inherited(target, records: records))
                        else { return .failure(.wrongPeer) }
                    } else if update || extrasOutstanding(adoption) { return .failure(.wrongPeer) }
                }
            }
            if off {
                if offRequest?.attempt != attempt.id { offRequest = OffRequest(attempt: attempt.id) }
                offRequest?.asked = true
            }
            return AppSocket.request(object, on: root.socket, expecting: type,
                              ref: "q-\(UInt32.random(in: 0 ..< .max))", limit: config.socketLimit) { fd in
                guard let peer = AppSocket.peer(fd), peer.pid == target.process.pid, peer.startTime == target.process.startTime,
                      image != nil, Proc.image(of: peer.pid) == image, self.readRecords() == records,
                      self.config.rootCheck?() == nil, !self.terminating else { return false }
                if let challenged {
                    guard let context = challenged.standardContext, peer.ppid == getpid(),
                          self.runnerBinding(context)?.local == challenged.local else { return false }
                }
                return toCancel || (!intent.isNotKnown && IntentFile.read(root) == intent)
            }
        }
        let answer: Result<UpdateWire.Object, AppSocket.Failure>
        if update {
            guard let owner = hostStatus(root), owner.instanceID == target.instanceID, owner.core.isProcess(target.process),
                  owner.updates?.executable.map({ $0 == adoption.executable }) ?? true,
                  owner.dataRoot.map({ $0 == adoption.dataRoot }) ?? true,
                  readRecords().launch.value?.process == target.process, isThisLaunch(target.process) else { return }
            answer = Self.updateQuit(body, capable: owner.capabilities?.contains("unified_updates") == true, ask: ask)
        } else { answer = ask(body) }
        guard case .success(let reply) = answer, let decision = Self.quitDecision(reply, attempt: attempt) else { return }
        // The answer is stored against the operation as it is now.
        guard let op = readRecords().pending.value else { return }
        let next = Requests.decision(decision, attempt: attempt.id, toCancel: toCancel, op)
        if next != op { JSONFile.write(next, to: config.paths.pending) }
    }

    private func inherited(_ target: Target, records: Records) -> Bool {
        guard target.owned, records.launch.value?.process == target.process, isThisLaunch(target.process),
              case .found(let info) = Proc.info(target.process.pid) else { return false }
        return info.ppid == 1 && info.startTime == target.process.startTime
    }

    /// Design §1.1, source 1a: the `PATH` of that one process, nothing else. False when the hand-over
    /// must not go on: the stored folders cannot be read, the capture cannot be saved, or there is no
    /// source at all for the folders the Briglia in Terminal used.
    private func capturePath(_ target: Target) -> Bool {
        let stored = storedToolFolders()
        if stored.isNotKnown { return fail("tool_folders") }
        var folders = stored.value ?? ToolFolders()
        // Gone already: nothing to read; the pass sees that it is gone.
        guard Proc.state(of: target.process).isAlive else { return true }
        // Only the Briglia that answers on the adopted install's own socket, as this very process and instance, is read
        // (a stale or copied operation could name any process); a lab or tester build's, only one that started with
        // its data home.
        guard let adoption = readRecords().adoption.value, let owner = hostStatus(DataRoot(adoption.dataRoot)),
              owner.pid == target.process.pid, owner.instanceID == target.instanceID else {
            return fail("tool_folders")
        }
        // One reading of its environment, between two readings of its image: the data home and the PATH are of
        // the same program, the one that answered.
        let image = Proc.image(of: target.process.pid)
        let environment = Proc.environment(of: target.process.pid)
        guard image != nil, Proc.image(of: target.process.pid) == image, startedWithOwnDataHome(environment) else { return fail("tool_folders") }
        if let path = environment?["PATH"] {
            folders.recordRan(path: path, from: "live", at: now())
        } else if folders.ran.at == nil {
            // Its environment cannot be read: the CLI's own record (source 1b).
            guard let adoption = readRecords().adoption.value,
                  let record = JSONFile.read(ToolFolders.CLIRecord.self, at: DataRoot(adoption.dataRoot).lastPath).value else {
                return fail("tool_folders")
            }
            folders.recordRan(path: record.entries.joined(separator: ":"), from: "record", at: record.at)
        } else {
            return true                                     // an earlier capture stands
        }
        guard JSONFile.write(folders, to: config.paths.toolFolders) else { return fail("could_not_save") }
        if lastError == "tool_folders" { lastError = nil }
        return true
    }

    /// A lab or tester build: an environment a process started with carries the build's own data home. Always true
    /// in a release build.
    func startedWithOwnDataHome(_ environment: [String: String]?) -> Bool {
        guard config.expectedDataRoot != nil, let home = config.extraEnvironment["XDG_DATA_HOME"] else { return true }
        return environment?["XDG_DATA_HOME"] == home
    }

    /// Source 1b: the CLI's own record, read when a start finds no stored source 1. False when the folders
    /// the Briglia in Terminal used may be lost by going on: the stored folders or the CLI's record cannot be
    /// read (which is not "there is none"), or the record cannot be saved.
    private func adoptRecordedPath(_ adoption: Adoption) -> Bool {
        let stored = storedToolFolders()
        if stored.isNotKnown { return false }
        var folders = stored.value ?? ToolFolders()
        guard folders.ran.at == nil else { return true }
        switch JSONFile.read(ToolFolders.CLIRecord.self, at: DataRoot(adoption.dataRoot).lastPath) {
        case .absent: return true                                   // this Briglia never wrote one: nothing to lose
        case .notKnown: return false
        case .value(let record):
            folders.recordRan(path: record.entries.joined(separator: ":"), from: "record", at: record.at)
            return JSONFile.write(folders, to: config.paths.toolFolders)
        }
    }

    // MARK: requests (design §12)

    public func handle(_ request: HostRequest) -> HostReply { handle(request, claimant: nil) }

    func handle(_ request: HostRequest, claimant: AppClaimant?) -> HostReply {
        dispatchPrecondition(condition: .onQueue(queue))
        lastAppContact = Date()
        if shuttingDown || terminating { return HostReply(code: "refused", refusal: "shutting_down", snapshot: snapshot()) }
        if config.rootCheck?() != nil { return HostReply(code: "refused", refusal: "needs_attention", refusalDetail: "root", snapshot: snapshot()) }
        func apply(_ result: RequestResult) -> HostReply {
            switch result {
            case .record(let op):
                guard JSONFile.write(op, to: config.paths.pending) else { return HostReply(code: "error", refusal: "could_not_save", snapshot: snapshot()) }
                tick()
                // A saved cancel was carried out, whatever state the operation ended in.
                if op.cancelling { return HostReply(code: "recorded", snapshot: snapshot()) }
                // The first pass may already have ended it with a reason the user must see now.
                let refusals: Set<String> = ["needs", "another_owner", "supervised", "stale", "busy_ask", "could_not_save", "not_known"]
                if let outcome = lastOutcome, outcome.id == op.id, refusals.contains(outcome.view) {
                    return HostReply(code: "refused", refusal: outcome.view, refusalDetail: outcome.detail, snapshot: snapshot())
                }
                return HostReply(code: "recorded", snapshot: snapshot())
            case .clear:
                guard JSONFile.remove(config.paths.pending) else { return HostReply(code: "error", refusal: "could_not_save", snapshot: snapshot()) }
                tick()
                return HostReply(code: "recorded", snapshot: snapshot())
            case .nothing:
                tick()
                return HostReply(code: "nothing", snapshot: snapshot())
            case .refused(let why):
                let code = why.code
                return HostReply(code: "refused", refusal: code.name, refusalDetail: code.detail, snapshot: snapshot())
            }
        }
        switch request {
        case .snapshot:
            return HostReply(code: "ok", snapshot: snapshot())
        case .lookAtOthers:
            // As long as they aren't all off, they are looked at anyway.
            if extras.settledOff { extras.lookWanted = true }
            return HostReply(code: "ok", snapshot: snapshot())
        case .claimAppStep, .authorizeAppStep:
            return handleStep(request, claimant: claimant)
        case .unifiedUpdate, .deferEngine, .confirmLocalUpdate, .cancelUpdate, .checkBoth:
            let answer = updateRequest(request)
            if answer == .saved || answer == .cancelled || answer == .offerChanged { tick() }
            var reply = HostReply(code: answer.replyCode, snapshot: snapshot())
            reply.update = answer
            return reply
        case .findBriglia:
            candidates = findBriglia(in: config.places)
            return HostReply(code: "ok", snapshot: snapshot(), candidates: candidates)
        case .adopt(let index, let replace):
            return adopt(index: index, replace: replace)
        case .setConsent:
            return updateAdoption { $0.hostedConsent = true }
        case .setPermissionsFor(let value, let expected):
            // Only for the install the app decided it for, always named: a record naming another one is refused, on the
            // very read that is written (B2a round 4, finding 2; round 5, finding 2).
            return updateAdoption(expect: expected) { $0.permissionsPassed = value }
        case .start:
            let seen = observe(forRequest: true)
            let result = Requests.start(seen.records, seen.obs, fresh: makeFresh(seen.records.adoption.value))
            // Only a start that is recorded touches the stored folders; one that would lose them is not recorded.
            if case .record = result, let a = seen.records.adoption.value, !adoptRecordedPath(a) {
                _ = fail("tool_folders")
                return HostReply(code: "error", refusal: "tool_folders", snapshot: snapshot())
            }
            return apply(result)
        case .retry:
            // Only the pause is over: the window goes on saying that First is started, with Off.
            (startTries.count, startTries.next) = (min(1, startTries.count), 0)
            if !runnerInFlight && (extras.exhausted || !extras.answered || extras.scope == nil) {
                rejectedRunner = nil
                extras.lookAgain()
                discovered = nil
            }
            let seen = observe(forRequest: true)
            lastError = nil
            sweepFailedAt = nil
            let again = Requests.retry(seen.records, seen.obs, fresh: makeFresh(seen.records.adoption.value))
            if case .record = again, let a = seen.records.adoption.value, !adoptRecordedPath(a) {
                _ = fail("tool_folders")
                return HostReply(code: "error", refusal: "tool_folders", snapshot: snapshot())
            }
            return apply(again)
        case .retryExtra:
            return retryExtra(request)
        case .stop(let instance, let confirmed):
            let seen = observe(forRequest: true)
            if instance == nil, seen.owner == nil, seen.obs.intent.value?.desired == .stopped,
               seen.obs.extrasStop == .incomplete, !runnerInFlight {
                extras.lookAgain()
                discovered = nil
                tick()
                return HostReply(code: "recorded", snapshot: snapshot())
            }
            return apply(Requests.stop(instance: instance, condition: confirmed ? .confirmed : .idle, seen.records, seen.obs,
                                       fresh: makeFresh(seen.records.adoption.value)))
        case .stopAnyway(let id):
            let seen = observe(forRequest: true)
            return apply(Requests.stopAnyway(id: id, seen.records, seen.obs, fresh: makeFresh(seen.records.adoption.value)))
        case .beginMove(let instance, let whenIdle):
            let seen = observe(forRequest: true)
            return apply(Requests.beginMove(instance: instance, whenIdle: whenIdle, seen.records, seen.obs, fresh: makeFresh(seen.records.adoption.value)))
        case .beginTelegram, .beginPairing, .pairInstead:
            // Not in this version (plan §21, milestone list): the first test copy has no pairing screens, and the
            // app never sends these. The engine behind them stays below, unreachable, until those screens are
            // built; it must be switched on again and reviewed again before any build that offers pairing.
            guard Driver.pairingFromTheApp else {
                return HostReply(code: "refused", refusal: "not_in_this_version", snapshot: snapshot())
            }
            return pairingRequest(request)
        case .beginRestart(let instance, let whenIdle):
            let seen = observe(forRequest: true)
            return apply(Requests.beginRestart(instance: instance, whenIdle: whenIdle, seen.records, seen.obs, fresh: makeFresh(seen.records.adoption.value)))
        case .beginSwitch:
            let seen = observe(forRequest: true)
            let proposed = Requests.beginSwitch(seen.records, seen.obs, fresh: makeFresh(seen.records.adoption.value))
            let journal = UpdateTransactionFile.read(config.paths)
            guard !journal.isNotKnown else { return HostReply(code: "error") }
            if case .record(var op) = proposed, let t = journal.value, t.intent_id != nil, t.unfinished {
                op.updateHandover = true
                return apply(.record(op))
            }
            return apply(proposed)
        case .sessionEnded:
            discovered = nil
            tick()
            return HostReply(code: "ok", snapshot: snapshot())
        case .pairingAlive(let id):
            // Its arrival was noted already (`Service`); the first one for an operation is its acknowledgement, when it
            // arrived within the limit (counted from its arrival, not from when the queue got to it).
            let records = readRecords()
            if let pending = records.pending.value, pending.id == id, acknowledgedInTime(id, at: pending.at) == true,
               case .record(let op) = Requests.pairingAlive(id: id, records) {
                guard JSONFile.write(op, to: config.paths.pending) else { return HostReply(code: "error", refusal: "could_not_save") }
                tick()
            }
            return HostReply(code: "ok")
        case .cancel(let id):
            return apply(Requests.cancel(id: id, readRecords()))
        case .probeAccess:
            if let staged = AccessProbe.staged(home: config.home) { return HostReply(code: "ok", probe: AccessProbe.classify(staged)) }
            let report = AccessProbe.run(executable: config.starterExecutable, home: config.home.path, environment: baseEnvironment())
            return HostReply(code: "ok", probe: report)
        case .readShellPath:
            // A lab or tester build never runs the user's login shell (its startup files, in the real home).
            guard config.readsShell else { return HostReply(code: "refused", refusal: "not_in_this_build", snapshot: snapshot()) }
            // What cannot be read is never replaced by a new reading.
            let stored = storedToolFolders()
            if stored.isNotKnown { return HostReply(code: "error", refusal: "tool_folders", snapshot: snapshot()) }
            let shell = ShellReading.loginShell()
            let result = ShellReading.read(shell: shell, home: config.home.path, baseEnvironment: baseEnvironment())
            var folders = stored.value ?? ToolFolders()
            folders.recordShell(result, shellPath: shell, at: now())
            guard JSONFile.write(folders, to: config.paths.toolFolders) else {
                return HostReply(code: "error", refusal: "could_not_save", snapshot: snapshot())
            }
            tick()
            return HostReply(code: "ok", snapshot: snapshot(), shellResult: folders.shell.lastResult, shellEntries: folders.shell.entries.count)
        }
    }

    /// Pairing from the app (Beta B design §6.1): on.
    static let pairingFromTheApp = true

    /// The engine behind pairing from the app (design §7.3). Unreachable while `pairingFromTheApp` is false.
    private func pairingRequest(_ request: HostRequest) -> HostReply {
        func apply(_ result: RequestResult) -> HostReply {
            switch result {
            case .record(let op):
                guard JSONFile.write(op, to: config.paths.pending) else { return HostReply(code: "error", refusal: "could_not_save", snapshot: snapshot()) }
                tick()
                return HostReply(code: "recorded", snapshot: snapshot())
            case .clear, .nothing:
                tick()
                return HostReply(code: "nothing", snapshot: snapshot())
            case .refused(let why):
                // A stale refusal comes from this request's own look, which may be newer than the last view published:
                // a pass first, so the reply shows what caused it (the window's intro is made again from that).
                if why == .stale { tick() }
                let code = why.code
                return HostReply(code: "refused", refusal: code.name, refusalDetail: code.detail, snapshot: snapshot())
            }
        }
        switch request {
        case .beginTelegram(let instance, let seenCounter):
            let seen = observe(forRequest: true)
            return apply(Requests.beginTelegram(instance: instance, seenCounter: seenCounter, seen.records, seen.obs,
                                                fresh: makeFresh(seen.records.adoption.value)))
        case .beginPairing(let instance):
            // No heartbeat is seeded: the operation waits for the app's first one, its acknowledgement (§6.1 item 1).
            let seen = observe(forRequest: true)
            return apply(Requests.beginPairing(instance: instance, seen.records, seen.obs, fresh: makeFresh(seen.records.adoption.value)))
        case .pairInstead(let id):
            let seen = observe(forRequest: true)
            return apply(Requests.pairInstead(id: id, seen.records, seen.obs, fresh: makeFresh(seen.records.adoption.value)))
        default:
            return HostReply(code: "refused", refusal: "not_in_this_version", snapshot: snapshot())
        }
    }

    private func updateAdoption(expect: String? = nil, _ change: (inout Adoption) -> Void) -> HostReply {
        guard var adoption = readRecords().adoption.value else { return HostReply(code: "refused", refusal: "off", snapshot: snapshot()) }
        // Checked again on the record that is written (the same read).
        if let expect, AdoptionDigest.of(adoption.executable) != expect { return HostReply(code: "refused", refusal: "stale", snapshot: snapshot()) }
        let previous = adoption.permissionsPassed
        change(&adoption)
        let saved: Bool
        if expect != nil, adoption.permissionsPassed == "full", previous == "partial" || previous == "less" {
            adoption.permissionsBeforeFull = previous
            saved = JSONFile.write(adoption, to: config.paths.adoption, flushFolder: flushAccessFolder)
            promotionFlush = (adoption.executable, adoption.dataRoot, saved)
        } else if expect != nil, previous == "full", adoption.permissionsPassed == "full", adoption.permissionsBeforeFull != nil {
            // A bound retry of a visible promotion only owes the directory flush.
            saved = flushAccessFolder(config.paths.support)
            promotionFlush = (adoption.executable, adoption.dataRoot, saved)
        } else {
            if adoption.permissionsPassed != "full" { adoption.permissionsBeforeFull = nil }
            saved = JSONFile.write(adoption, to: config.paths.adoption)
        }
        guard saved else { return HostReply(code: "error", refusal: "could_not_save", snapshot: snapshot()) }
        tick()
        return HostReply(code: "ok", snapshot: snapshot())
    }

    private func findBriglia(in places: [String]) -> [Finder.Candidate] {
        Finder.find(places: places, home: config.home, minimumVersion: config.minimumVersion,
                    environment: baseEnvironment().merging(["PATH": ToolFolders.systemFolders.joined(separator: ":")]) { a, _ in a })
    }

    /// Design §8.1 step 3: the starter checks the candidate again and writes the adoption. Nothing is launched.
    private func adopt(index: Int, replace: Bool) -> HostReply {
        guard candidates.indices.contains(index) else { return HostReply(code: "refused", refusal: "stale", snapshot: snapshot()) }
        let candidate = candidates[index]
        func needsRepair(_ reason: String) -> HostReply {
            HostReply(code: "refused", refusal: "needs_repair", refusalDetail: reason, snapshot: snapshot())
        }
        guard candidate.rejected == nil, !candidate.tooOld else { return needsRepair(candidate.rejected ?? "too_old") }
        guard let current = findBriglia(in: [candidate.path]).first else { return needsRepair("missing") }
        guard current.rejected == nil, !current.tooOld else { return needsRepair(current.rejected ?? "too_old") }
        let records = readRecords()
        if records.adoption.isNotKnown || records.launch.isNotKnown || records.pending.isNotKnown {
            return HostReply(code: "refused", refusal: "needs_attention", refusalDetail: "records", snapshot: snapshot())
        }
        if var existing = records.adoption.value {
            if existing.executable == candidate.path {
                guard updates.prepareAdoption(&existing, needsID: true) else {
                    return HostReply(code: "error", refusal: "could_not_save", snapshot: snapshot())
                }
                return HostReply(code: "ok", snapshot: snapshot())
            }
            // Nothing of the adopted install may be unfinished: no launch in flight, no sweep owed.
            let unfinished = records.launch.value.map { $0.phase != .ended || $0.owesSweep } ?? false
            guard replace, !unfinished, records.pending == .absent, !extrasOutstanding(existing) else {
                return HostReply(code: "refused", refusal: "another_owner", refusalDetail: "adopted", snapshot: snapshot())
            }
        }
        var probe = Adoption(executable: candidate.path, dataRoot: "")
        guard let found = discover(probe, fresh: true), found.hostAPI >= Flavor.minimumHostAPI, let root = found.dataRoot, root.hasPrefix("/") else {
            return HostReply(code: "refused", refusal: "needs_repair", refusalDetail: "discover", snapshot: snapshot())
        }
        // A lab or tester build adopts only its own install: a data root that is not the expected one is never recorded.
        guard Flavor.dataRootFits(root, expected: config.expectedDataRoot) else {
            return HostReply(code: "refused", refusal: "needs_repair", refusalDetail: "data_root", snapshot: snapshot())
        }
        probe.dataRoot = root
        probe.adoptionID = UpdateNotice.freshID()
        guard updates.adoptionFile.store(probe) else { return HostReply(code: "error", refusal: "could_not_save", snapshot: snapshot()) }
        // A record that cannot be taken in now does not stop the adoption: the launch itself takes it in, or refuses.
        _ = adoptRecordedPath(probe)
        updates.invalidate()
        tick()
        return HostReply(code: "ok", snapshot: snapshot())
    }

    // MARK: the starter being ended (design §8.3)

    /// The starter was told to end. Callable from any thread, and it does not wait for the pass in
    /// flight: from this moment no effect spawns, resumes, sweeps, sends or writes, and the running
    /// child gets its SIGTERM now, not after whatever the pass was doing.
    public func beginShutdown() {
        flagLock.lock()
        terminatingFlag = true
        flagLock.unlock()
        if let launch = JSONFile.read(LaunchRecord.self, at: config.paths.launch).value, let p = launch.process,
           launch.phase == .running, Proc.state(of: p).isAlive {
            signalRecorded(p, SIGCONT)
            signalRecorded(p, SIGTERM)
        }
    }

    /// On the queue, after the pass in flight: waits for the child up to `seconds`. A child that was
    /// spawned and never resumed has run nothing and is ended. Writes nothing to the intent.
    public func shutDown(wait seconds: Double = 20) {
        dispatchPrecondition(condition: .onQueue(queue))
        beginShutdown()
        shuttingDown = true
        timer?.cancel()
        guard var launch = readRecords().launch.value, let p = launch.process, Proc.state(of: p).isAlive else { return }
        switch launch.phase {
        case .spawned:
            if Proc.state(of: p) == .alive(stopped: true) {
                launch.neverRan = true
                JSONFile.write(launch, to: config.paths.launch)
                signalRecorded(p, SIGKILL)
                _ = Proc.waitGone(p, seconds: 3)
            }
        case .running:
            signalRecorded(p, SIGCONT)
            signalRecorded(p, SIGTERM)
            _ = Proc.waitGone(p, seconds: seconds)
        case .launching, .ended:
            break
        }
    }
}

extension Driver {
    /// M2's claim path: a leave record for this installation, or one that cannot be read, refuses the claim.
    private func leaving(_ a: Adoption) -> Date? {
        let leave = JSONFile.read(AppLeaveRecord.self, at: config.paths.leave)
        if leave.isNotKnown { return Date.distantPast }
        guard let value = leave.value, value.executable == a.executable, value.dataRoot == a.dataRoot else { return nil }
        return value.started
    }

    private func updateSnapshot(_ seen: Seen, view: String) -> Snapshot {
        var s = Snapshot.empty(at: now())
        updates.exchange = { _, _, _ in .failure(.wrongPeer) }
        let records = readRecords()
        if seen.records.adoption == .absent, records.adoption == .absent {
            s.adoptionAbsent = true
            s.recordsReadable = !records.launch.isNotKnown && !records.pending.isNotKnown
            return s
        }
        guard let a = seen.records.adoption.value, let current = records.adoption.value,
              current.executable == a.executable, current.dataRoot == a.dataRoot, current.adoptionID == a.adoptionID else {
            if !terminating, !seen.records.adoption.isNotKnown, !records.adoption.isNotKnown { updates.invalidate() }
            s.recordsReadable = false
            return s
        }
        s.adoption = .init(executable: a.executable, dataRoot: a.dataRoot, hostedConsent: a.hostedConsent,
                           hostedEstablished: a.hostedEstablished, permissionsPassed: a.permissionsPassed, cliVersion: seen.owner?.version)
        s.adoption?.adoptionID = seen.reportAdoptionID
        s.observed = true
        s.owner = seen.owner
        s.view = view
        if view == "off", seen.obs.extrasStop == .incomplete || seen.obs.extrasStop == .checking ||
           (seen.extras != nil && (seen.obs.supervised || seen.obs.supervisorNotKnown ||
                                    seen.obs.intent != IntentFile.read(DataRoot(a.dataRoot)))) {
            s.view = "not_known"
        }
        s.desired = seen.obs.intent.value?.desired.rawValue
        s.recordsReadable = !seen.obs.intent.isNotKnown && !seen.records.launch.isNotKnown && !seen.records.pending.isNotKnown
            && !records.launch.isNotKnown && !records.pending.isNotKnown
        if let p = records.pending.value {
            s.pending = .init(id: p.id, kind: p.kind.rawValue, phase: p.phase.rawValue)
        }
        s.leaseHeld = seen.obs.leaseHeld
        s.leaseNotKnown = seen.obs.leaseNotKnown
        s.ownerOutdated = ownerOutdated
        s.ownerParentedHere = false
        if let owner = seen.owner, let launch = seen.records.launch.value, launch.phase == .running,
           let process = launch.process, owner.core.isProcess(process), seen.obs.recorded?.isAlive == true {
            s.ownerIsOwnChild = true
            if case .found(let info) = Proc.info(process.pid) {
                s.ownerParentedHere = info.ppid == getpid() && info.startTime == process.startTime
            }
            if s.ownerParentedHere == true, seen.verifiedInstallation, let image = seen.peerImage,
               UpdateRoute(s, enabled: true).asksEngine, owner.image != nil {
                // Capture evidence from this pass only. A replacement socket,
                // exec in place, or new launch must answer a new host_status.
                updates.exchange = { [weak self] body, socket, limit in
                    guard let self, socket == DataRoot(a.dataRoot).socket else { return .failure(.wrongPeer) }
                    return UpdateWire.send(body, socket, limit) { fd in
                        guard let peer = AppSocket.peer(fd), peer.pid == owner.pid, peer.startTime == owner.startTime,
                              peer.ppid == getpid(), !self.terminating, self.config.rootCheck?() == nil else { return false }
                        let current = self.readRecords()
                        guard let adopted = current.adoption.value, adopted.executable == a.executable,
                              adopted.dataRoot == a.dataRoot, let running = current.launch.value,
                              running.phase == .running, running.nonce == launch.nonce, running.process == process,
                              Proc.state(of: process).isAlive, self.isThisLaunch(process) else { return false }
                        if body["type"] as? String == "host_updates_report" {
                            guard self.updates.leaveReconciled, let id = adopted.adoptionID,
                                  body["adoption_id"] as? String == id,
                                  self.updates.adoptionFile.read() == .value(adopted) else { return false }
                        }
                        if body["type"] as? String == "upgrade_request",
                           JSONFile.read(AppLeaveRecord.self, at: self.config.paths.leave) != .absent { return false }
                        if body["type"] as? String == "command" {
                            guard adopted == a, self.updates.leaveReconciled,
                                  JSONFile.read(AppLeaveRecord.self, at: self.config.paths.leave) == .absent else { return false }
                        }
                        return Proc.image(of: peer.pid) == image
                    }
                }
            }
        }
        return s
    }

    private func handleStep(_ request: HostRequest, claimant: AppClaimant?) -> HostReply {
        var reply = HostReply(code: "refused")
        guard let claimant, request.withinBounds, config.updaterConfigured else { return reply }
        let seen = observe()
        guard seen.verifiedInstallation, let adoption = seen.records.adoption.value, leaving(adoption) == nil,
              !terminating, !shuttingDown else { return reply }
        let s = updateSnapshot(seen, view: snapshot().view)
        guard s.desired == "running", s.owner?.image != nil else { return reply }
        switch request {
        case .claimAppStep(let step):
            guard let claim = updates.steps.claim(step, peer: claimant, snapshot: s) else { return reply }
            // Publish claimed before the window can ask for authorization.
            let result = updates.report(s, limit: config.socketLimit)
            guard result == .sent || result == .skipped, updates.steps.offeredReport?.grant == claim,
                  updates.steps.offeredReport?.state == .claimed else { return reply }
            reply.appClaim = claim
        case .authorizeAppStep(let step, let claim, let txn):
            reply.authorization = updates.steps.authorize(step, claim: claim, txn: txn, peer: claimant,
                                                          snapshot: s, limit: config.socketLimit,
                                                          report: { updates.authorizing($0, snapshot: s, limit: config.socketLimit) },
                                                          exchange: updates.exchange)
        default: return reply
        }
        reply.code = "ok"
        return reply
    }

    /// The successor is not the daemon's parent. Use the existing durable
    /// restart operation and let the normal launch gate follow current intent.
    func recoverParentage(_ seen: Seen, snapshot s: Snapshot, lookup: (Int32) -> Proc.Lookup = Proc.info) {
        guard s.ownerIsOwnChild, s.ownerParentedHere == false, let owner = s.owner,
              owner.capabilities?.contains("unified_updates") == true, let a = s.adoption,
              owner.updates?.executable.map({ $0 == a.executable }) ?? true,
              owner.dataRoot.map({ $0 == a.dataRoot }) ?? true,
              seen.records.pending == .absent, seen.obs.intent.value?.desired == .running,
              let process = seen.records.launch.value?.process, case .found(let info) = lookup(process.pid),
              info.ppid == 1, info.startTime == process.startTime, isThisLaunch(process),
              case .record(var op) = Requests.beginRestart(instance: owner.instanceID, whenIdle: true, seen.records,
                                                          seen.obs, fresh: makeFresh(seen.records.adoption.value)),
              readRecords().pending == .absent else { return }
        op.updateHandover = true
        if JSONFile.write(op, to: config.paths.pending) {
            #if DRIVER && B7_GUEST && V9_GUEST
            V9Interruption.persisted(op, seen: seen)
            #endif
        }
    }

    /// A start that couldn't be told about other assistants is made again when Briglia is idle, as soon as it can be: an
    /// updated Briglia knows about them, or a check that failed then works now. Asked for once after each On: the person
    /// can cancel it, and Off and On does the same.
    private func restartForRunner(_ seen: Seen, snapshot s: Snapshot) {
        let time = Self.monotonicSeconds()
        guard let nonce = launchedWithoutRunner, let launch = seen.records.launch.value, launch.nonce == nonce,
              launch.purpose == .ordinary, time >= runnerRepair.next, let intent = seen.obs.intent.value,
              runnerRepair.counter != intent.counter, let adoption = seen.records.adoption.value,
              s.ownerIsOwnChild, s.ownerParentedHere == true, let owner = s.owner,
              owner.runnerAdvertised == true, owner.capabilities?.contains("unified_updates") == true, runnerAvailable(),
              owner.updates?.explicitlyIdle == true, owner.updates?.appStepWanted == nil,
              s.appStepInProgress == nil, s.engineSubmissionID == nil,
              case .record(let op) = Requests.beginRestart(instance: owner.instanceID, whenIdle: true, seen.records,
                                                          seen.obs, fresh: makeFresh(adoption)) else { return }
        // Without this, the new start would only be like the old one. It reads the whole program: rarer each time.
        guard runnerCheckWorks(adoption, intent: intent, owner: owner) else {
            runnerRepair.next = Self.monotonicSeconds() + min(300, 10 * pow(2, Double(runnerRepair.failures)))
            runnerRepair.failures += 1
            return
        }
        guard readRecords().pending == .absent, JSONFile.write(op, to: config.paths.pending) else { return }
        launchedWithoutRunner = nil
        runnerRepair.counter = intent.counter
    }

    static func updateQuit(_ ordinary: UpdateWire.Object, capable: Bool,
                           ask: (UpdateWire.Object) -> Result<UpdateWire.Object, AppSocket.Failure>)
        -> Result<UpdateWire.Object, AppSocket.Failure> {
        guard capable else { return ask(ordinary) }
        var body = ordinary
        body["condition"] = "update_ready"
        let result = ask(body)
        if case .failure(.unsupportedCondition) = result { return ask(ordinary) }
        return result
    }

    private func updateRequest(_ request: HostRequest) -> UpdateAnswer {
        let previous = snapshot()
        if case .cancelUpdate = request { settleWithdrawals() }
        let check: (request: EngineChecks.Request, adoption: Adoption)?
        if case .checkBoth = request {
            guard UpdateRoute(previous, enabled: true).asksEngine else { return .checkFailed }
            // The public snapshot omits the adoption ID. Pin it across the
            // wait, then obtain all socket and command evidence afresh.
            guard let adoption = updates.adoptionFile.read().value,
                  JSONFile.read(AppLeaveRecord.self, at: config.paths.leave) == .absent else { return .offerChanged }
            check = (engineChecks.acceptRequest(), adoption)
            guard !terminating, config.rootCheck?() == nil else { return .offerChanged }
        } else {
            check = nil
        }
        let seen = observe()
        let s = updateSnapshot(seen, view: previous.view)
        let route = UpdateRoute(s, enabled: true)
        if case .confirmLocalUpdate(let displayed) = request {
            if displayed == .off, route == .unavailable { return .failed }
            guard !terminating, displayed.isLocal || displayed == .off, displayed == route,
                  JSONFile.read(AppLeaveRecord.self, at: config.paths.leave) == .absent else { return .offerChanged }
            return .localConfirmed
        }
        guard let a = seen.records.adoption.value, a.executable == previous.adoption?.executable,
              a.dataRoot == previous.adoption?.dataRoot, JSONFile.read(AppLeaveRecord.self, at: config.paths.leave) == .absent,
              !terminating, s.observed == true
        else { return .offerChanged }
        switch request {
        case .deferEngine(let generation, let offerID, let identity):
            guard route == .off, UpdateRoute(previous, enabled: true) == .off, seen.records.pending == .absent,
                  previous.installationID == nil || identity == previous.installationID, updates.matches(offerID) else { return .offerChanged }
            guard let identity else { return .notSaved }
            return updates.deferEngine(a, generation: generation, installationID: identity) {
                guard let current = self.readRecords().adoption.value else { return false }
                return current.executable == a.executable && current.dataRoot == a.dataRoot
                    && JSONFile.read(AppLeaveRecord.self, at: self.config.paths.leave) == .absent
            }
        case .unifiedUpdate(let token, let generation, let id):
            guard seen.verifiedInstallation, seen.peerImage != nil else { return .failed }
            return updates.request(s, adoption: a, generation: generation, token: token, offerID: id, limit: config.socketLimit)
        case .cancelUpdate(let id):
            let answer = updates.cancel(id, snapshot: s, limit: config.socketLimit)
            // Publish the exact pass that displaced the displayed intent.
            // Missing or unreadable active data does not establish absence.
            if answer == .failed || answer == .unreadable, let u = s.updates,
               u.explicitlyIdle == true || u.active.map({ $0.id != id }) == true {
                completePass(seen)
            }
            return answer
        case .checkBoth:
            guard route.asksEngine, let check, check.adoption == a,
                  let boundary = engineChecks.begin(s, request: check.request), boundary.matches(previous) else { return .checkFailed }
            let root = DataRoot(a.dataRoot)
            let command: UpdateWire.Object = ["type": "command", "line": "/upgrade check"]
            // A stalled or rolled-back clock leaves a normal unresolved check.
            let result = Int(engineChecks.wallTime()) > boundary.requestedAt
                ? updates.exchange(command, root.socket, 20) : .failure(.timeout)
            engineChecks.record(boundary)
            // Even a transport failure (no refresh pass) must be visible
            // immediately to a window reading the published snapshot.
            snapshotLock.lock()
            if boundary.matches(published) { published.failedEngineCheck = boundary }
            snapshotLock.unlock()
            // command_result only says whether the command was handled. Read
            // the actual result from the same owner, never parse its text.
            guard case .success(let reply) = result,
                  Tri.bool(reply["handled"]) == true, reply["refused"] == nil else { return .checkFailed }
            tick()
            let refreshed = snapshot()
            guard refreshed.engineCheckUnreadable == false, refreshed.failedEngineCheck == nil,
                  boundary.succeeded(in: refreshed) else { return .checkFailed }
            return .checked
        default: return .failed
        }
    }
}
