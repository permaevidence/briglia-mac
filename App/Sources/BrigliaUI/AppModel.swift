import SwiftUI
import AppKit
import Combine
import ServiceManagement
import IOKit.pwr_mgt
import HostKit
import StarterCore

public typealias Onboarding = AppOnboarding

/// The connection to the starter. Each side checks the other's code identity.
final class HostClient {
    private var connection: NSXPCConnection?
    private let requirement: String

    init(requirement: String = Flavor.peerRequirement(identifier: Flavor.hostLabel)) {
        self.requirement = requirement
    }

    /// Proof C and the hand-over each use a fresh, pinned connection. No ordinary snapshot can answer either.
    @MainActor static func pinned(_ requirement: String, _ request: HostRequest) async -> HostReply? {
        let client = HostClient(requirement: requirement)
        return await withCheckedContinuation { reply in
            client.send(request, timeout: 3) { answer in
                client.connection?.invalidate()
                reply.resume(returning: answer)
            }
        }
    }

    private func proxy(_ onError: @escaping () -> Void) -> HostXPC? {
        if connection == nil {
            let c = NSXPCConnection(machServiceName: Flavor.machService)
            c.remoteObjectInterface = NSXPCInterface(with: HostXPC.self)
            c.setCodeSigningRequirement(requirement)
            c.invalidationHandler = { [weak self] in self?.connection = nil }
            c.interruptionHandler = { [weak self] in self?.connection = nil }
            c.resume()
            connection = c
        }
        return connection?.remoteObjectProxyWithErrorHandler { _ in onError() } as? HostXPC
    }

    func send(_ request: HostRequest, timeout: TimeInterval = 30, reply: @escaping (HostReply?) -> Void) {
        var answered = false
        let once: (HostReply?) -> Void = { r in
            DispatchQueue.main.async {
                if answered { return }
                answered = true
                reply(r)
            }
        }
        guard let proxy = proxy({ once(nil) }) else { return once(nil) }
        proxy.request(HostXPCCodec.encode(request)) { data in once(HostXPCCodec.decodeReply(data)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { once(nil) }
    }
}

/// What the app model reaches outside itself: the starter (XPC), the adopted CLI (`setup-api`), launchd's
/// background item, the system's power requests, its own small file. The app itself (`init()`) uses the real one for
/// a field that is nil; any other model (a test's) gets a stand-in that reaches nothing for every field it was not
/// given (`inertWhereMissing`), so no model made outside the app can touch any of them.
struct AppOutside {
    var send: ((HostRequest, @escaping (HostReply?) -> Void) -> Void)?
    var cli: ((_ body: [String: Any], _ operation: String, _ then: @escaping ([String: Any]?) -> Void) -> Void)?
    /// The code a `setup-api` call's process runs as (tests stand in for it; nil: the process's own CDHash, read from its
    /// image before it has run).
    var cliCode: (() -> String?)?
    var background: (() -> BackgroundItem)?
    /// Stands in for the slow answer of SMAppService's status in tests. Called off the main thread by the poll.
    var backgroundStatus: (@Sendable () -> BackgroundItem)?
    /// Stands in for SMAppService's register() in tests.
    var register: (() -> Void)?
    /// Stands in for SMAppService's unregister(); calls back with whether macOS said yes.
    var unregister: ((@escaping (Bool) -> Void) -> Void)?
    /// "Stop using the app": where its record lives, and what verification looks at.
    var leaveFile: URL?
    var leaveChecks: LeaveChecks?
    /// Stands in for quitting the app.
    var quit: (() -> Void)?
    var heldByBriglia: ((String?) -> Bool?)?
    /// Called with true when the model takes its own keep-awake request, false when it gives it up.
    var power: ((Bool) -> Void)?
    /// The running Briglia's answer to "give me the link to your settings page".
    var menuLink: (() -> URL?)?
    var onboardingFile: URL?
    /// Stands in for the system when the app opens something outside itself (tests record it here).
    var workspace: ((Opening) -> Bool)?
    /// An accepted application opening can still fail, or never answer. By default the stand-in answers at once.
    var applicationReply: ((@escaping (Bool) -> Void) -> Void)?
    /// Launch arguments delivered to a stand-in replacement on successful startup.
    var successor: (([String]) -> Void)?
    /// Makes this model refuse every opening, as a lab build does. It can only add the refusal:
    /// a lab build refuses whatever this says.
    var lab = false
    /// A `phone` request (its action and fields) to whatever answers on a socket: the pairing window's (§6.2).
    var phone: (([String: Any], URL, @escaping ([String: Any]?) -> Void) -> Void)?
    /// The same request, answered before it returns (bounded): only for the app's last moments, as it quits.
    var phoneNow: (([String: Any], URL) -> [String: Any]?)?
    /// Copies a pairing code as text, until it expires (seconds since 1970).
    var copy: ((String, Int) -> Void)?
    /// Takes the copied code off the pasteboard, if it is still what the pasteboard holds.
    var uncopy: (() -> Void)?
    /// Copies plain text (the reinstall command, Beta B design §3.5).
    var copyText: ((String) -> Void)?
    /// Discovery at first run and on [Check again]. Tests never look at the real places.
    var findBriglia: ((_ minimumVersion: String) -> [Finder.Candidate])?
    /// The install of the CLI on a clean Mac (Beta B design §3.3), its clean check (§3.1), the free space, and how long the
    /// Installing screen waits before it tries again by itself (tests stand in for each; nil: the real ones).
    var installCLI: ((_ progress: @escaping @Sendable (CLIInstallStep) -> Void) async -> CLIInstallOutcome)?
    /// The file at the install destination on relaunch. Tests never inspect the user's binary.
    var setupBinaryIdentity: ((String) -> ItemIdentity.Look)?
    var cleanCheck: (() -> CleanCheck.Result)?
    var freeBytes: (() -> Int64?)?
    var installRetry: Double?
    /// How long the Installing screen shows "installed" before the next screen (tests make it short).
    var installAdvance: Double?
    /// Delay before the second setup status read and, for automatic checks, the final timeout.
    var providerCheckInterval: TimeInterval = 2
    /// `packs.setup` on the CLI this app's own install completed, and on nothing else (B2b round 1, finding 2): what the
    /// bound start found, and the child it started. Tests stand in, and see the release it is bound to.
    var startTools: (@Sendable (PlacedRelease) -> (outcome: PlacedStart, child: SetupChildHandle?))?
    /// How long the tools' start waits before it tries again after a writer held the placement lock (tests make it short).
    var toolsRetry: Double?
    /// Stands in for writing the app's own small file (tests: a write that makes the file readable and still fails at
    /// the folder's flush, B2b round 3).
    var writeOnboarding: ((Onboarding, URL) -> Bool)?
    /// The look after D1 for a broken install (§3.5): the found CLI's `bundle-check` (true: passed, false: failed, nil: no
    /// answer). Tests stand in; nothing found by a test ever runs.
    var bundleCheck: (@Sendable (String) -> Bool?)?
    /// The evidence of §18 N2 for a found Briglia (its release fetched and compared file by file), which [Check again]
    /// needs after interference: tests never reach the network or the real places.
    var verifyInstall: ((Finder.Candidate) async -> InstalledEvidence)?
    /// The installed CLI taken again before its adoption, to compare with its evidence (tests stand in).
    var fingerprintCLI: ((String) -> InstalledFingerprint?)?
    /// A `setup-api telegram-pair` session of the adopted Briglia (Beta A design §4.6): the app's own child.
    var telegram: ((_ deliver: @escaping @MainActor (TelegramPairMessage) -> Void,
                    _ ended: @escaping @MainActor (Int32?) -> Void) -> TelegramSession?)?
    /// The app's own Sign in with ChatGPT child (Beta B design §5.1): tests stand in for it.
    var signIn: ((_ authorize: @escaping @MainActor (URL, Int, String?) -> Void, _ ended: @escaping @MainActor ([String: Any]?) -> Void) -> SignInSession?)?
    /// How often a daemon's attempt is asked about, when the browser counts as late, how long the app's child may take to
    /// give its address and to end once told to, and how often an earlier running Briglia's attempt is asked about (tests
    /// make them short).
    var signInPoll: Double?
    var signInLate: Double?
    var signInStartLimit: Double?
    var signInStopLimit: Double?
    var earlierPoll: Double?
    /// A recorded sign-in child of an earlier run (N10): whether it still runs, what the kernel shows for its PID now, and
    /// the signal to that exact image. Tests stand in for the kernel; the comparison itself is always the record's own.
    var childState: ((ProcessIdentity) -> ProcessState)?
    var observeChild: ((Int32) -> ObservedChild?)?
    var signalChild: ((SignInChildRecord) -> Void)?
    /// A `setup-api` call answered before it returns (bounded): only for the app's last moments, as it quits.
    var cliNow: ((_ body: [String: Any], _ operation: String) -> [String: Any]?)?
    /// The update checks (Beta B design §8.3–§8.5).
    var updates: AppUpdates?
    var updateRequest: (@Sendable (String, HostRequest) async -> HostReply?)?
    var starterLaunches: (@Sendable () -> UpdateStarter.Launches?)?
    /// This Mac's clock (tests set it).
    var now: (@Sendable () -> Date)?

    /// Every field left nil gets a stand-in that reaches nothing: no reply from the starter, no CLI, the background
    /// item not known, nothing registered or unregistered, verification that cannot tell, no quit, no power request,
    /// no settings link, nothing opened. The small files stay nil: the model keeps them in its own private folder.
    func inertWhereMissing() -> AppOutside {
        var o = self
        if o.send == nil { o.send = { _, reply in reply(nil) } }
        if o.cli == nil { o.cli = { _, _, then in then(nil) } }
        if o.cliCode == nil { o.cliCode = { "the tests' CLI" } }
        if o.background == nil, o.backgroundStatus == nil { o.background = { .unknown } }
        if o.register == nil { o.register = {} }
        if o.unregister == nil { o.unregister = { done in done(false) } }
        if o.leaveChecks == nil { o.leaveChecks = LeaveChecks(labelLoaded: { nil }, starterRunning: { nil }, brigliaRunning: { nil }) }
        if o.quit == nil { o.quit = {} }
        if o.heldByBriglia == nil { o.heldByBriglia = { _ in nil } }
        if o.power == nil { o.power = { _ in } }
        if o.menuLink == nil { o.menuLink = { nil } }
        if o.workspace == nil { o.workspace = { _ in false } }
        if o.phone == nil { o.phone = { _, _, then in then(nil) } }
        if o.phoneNow == nil { o.phoneNow = { _, _ in nil } }
        if o.copyText == nil { o.copyText = { _ in } }
        if o.findBriglia == nil { o.findBriglia = { _ in [] } }
        if o.verifyInstall == nil { o.verifyInstall = { _ in .notKnown("not looked at") } }
        if o.fingerprintCLI == nil { o.fingerprintCLI = { _ in nil } }
        if o.copy == nil { o.copy = { _, _ in } }
        if o.uncopy == nil { o.uncopy = {} }
        if o.telegram == nil { o.telegram = { _, _ in nil } }
        if o.cliNow == nil { o.cliNow = { _, _ in nil } }
        // Nothing installs, nothing looks at the real home folder or measures the real disk.
        if o.installCLI == nil { o.installCLI = { _ in .failed("tests") } }
        if o.setupBinaryIdentity == nil { o.setupBinaryIdentity = { _ in .absent } }
        if o.cleanCheck == nil { o.cleanCheck = { .notKnown("tests") } }
        if o.freeBytes == nil { o.freeBytes = { nil } }
        if o.startTools == nil { o.startTools = { _ in (.notKnown("tests"), nil) } }
        if o.bundleCheck == nil { o.bundleCheck = { _ in true } }
        if o.updates == nil { o.updates = .inert }
        if o.updateRequest == nil { o.updateRequest = { _, _ in nil } }
        if o.starterLaunches == nil { o.starterLaunches = { nil } }
        return o
    }
}

/// The app's update work (Beta B design §8.3–§8.5): the build noted as run, the update records (with the notice, the
/// tickets and the release floor), and the checks. Every step may wait on `update.lock` or the network, so the window
/// calls them only from `UpdateDesk`, off the main thread.
struct AppUpdates: Sendable {
    /// This build noted as run; the records as that same change left them (nil: it could not be stored).
    var noteRunning: @Sendable () -> UpdateView?
    var view: @Sendable () -> UpdateView?
    var ticket: @Sendable () -> Int?
    /// The check itself (the network): nothing stored.
    var check: @Sendable (_ bound: String?) async -> UpdateCheckReport
    var publish: @Sendable (UpdateNotice) -> UpdateNoticeStore.Published
    var later: @Sendable (_ serial: Int) -> UpdateNoticeStore.Marked
    /// §8.5 "On [Update]" steps 2–4 for the release a bound check named: download, unpack beside the app, check.
    var stage: @Sendable (AppManifest) async -> Result<StagedUpdate, UpdateStageFailure> = { _ in
        .failure(UpdateStageFailure(why: .staging("none"), leftover: nil))
    }
    /// A staged copy removed (false: something of it is left, which a later cleanup removes).
    var discard: @Sendable (StagedUpdate) -> Bool = { $0.discard() }
    /// Staging folders of ours left over from an earlier [Update], removed.
    var cleanUp: @Sendable () -> Void = {}
    /// The wait before [Check now] tries a second time.
    var pause: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    var paths: HostPaths?
    var installed: URL = Bundle.main.bundleURL
    var monotonic: @Sendable () -> Double = { Driver.monotonicSeconds() }
    var finalCheck: @Sendable (String, UpdateRecordsFile) async -> UpdateCheckReport = { _, _ in
        UpdateCheckReport(outcome: .couldNotCheck(.records), clockBehind: false)
    }
    var swap: @Sendable (StagedUpdate, UpdateLockHold) -> UpdateSwapper.Result = { _, _ in .failed("none") }
    var swapStep: @Sendable (StagedUpdate, UpdateLockHold, OwnerUpdates.Wanted, String, Double) -> UpdateSwapper.Result =
        { _, _, _, _, _ in .failed("none") }
    var stillInstalled: @Sendable () -> Bool = { true }
    var placement: (@Sendable (PlacementRequest) async -> PlacementResult)?
    var windowPass: @Sendable (UpdateStarter) async -> UpdateSwitchResult = { _ in .done }
    var leftoverPass: @Sendable (UpdateStarter) async -> LeftoverLook = { _ in .settled }

    /// The real work: the build's policy over the network, and the records beside the starter's. The policy (a lab
    /// build reads a file) and what it drives are made on first use, which is always on the desk, never on the main
    /// thread.
    static func real(paths: HostPaths, includePlacement: Bool = false, policy: @escaping @Sendable () -> UpdatePolicy = { .current }) -> AppUpdates {
        let records = UpdateRecordsFile(paths: paths)
        let parts = Parts(records: records, paths: paths, policy: policy)
        var u = store(records: records, noteRunning: { parts.made.checker.noteRunningView() },
                      check: { await parts.made.checker.check(boundTo: $0) })
        u.stage = { await parts.made.installer.stage($0) }
        u.cleanUp = { UpdateStaging.cleanUp(paths) }
        u.paths = paths
        let installed = u.installed
        if includePlacement {
            u.placement = { request in
                let (checker, installer) = parts.made
                let swapper = UpdateSwapper(paths: paths, policy: checker.policy, proofs: .system())
                let placement = AppPlacement(source: installed, bundleVersion: installer.runningBundleVersion,
                                             system: URL(fileURLWithPath: "/Applications"),
                                             personal: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
                                             checker: checker, swapper: swapper, tools: installer.tools)
                return await placement.run(request)
            }
        }
        u.finalCheck = { digest, held in
            let checker = parts.made.checker
            return await UpdateChecker(policy: checker.policy, transport: checker.transport, records: held).check(boundTo: digest)
        }
        u.swap = { staged, hold in
            let policy = parts.made.checker.policy
            let swapper = UpdateSwapper(paths: paths, policy: policy, proofs: .system())
            return swapper.swap(staged, installed: installed, runningVersion: policy.buildVersion, runningSequence: policy.buildSequence, holding: hold)
        }
        let executable = Bundle.main.executablePath
        u.stillInstalled = {
            guard let executable else { return false }
            return Proc.executable(of: getpid()) == executable && FileManager.default.fileExists(atPath: executable)
        }
        let monotonic = u.monotonic
        u.swapStep = { staged, hold, step, txn, deadline in
            let swapper = UpdateSwapper(paths: paths, policy: parts.made.checker.policy, proofs: .system())
            return swapper.swap(staged, installed: installed, holding: hold, step: step, txn: txn,
                                beforeDeadline: { monotonic() <= deadline })
        }
        let passes = SwitchMemory()
        u.windowPass = { starter in
            let swapper = UpdateSwapper(paths: paths, policy: parts.made.checker.policy, proofs: .system())
            return await swapper.windowPass(installed: installed, starter: starter, memory: passes)
        }
        let memory = LeftoverMemory()
        u.leftoverPass = { starter in
            let swapper = UpdateSwapper(paths: paths, policy: parts.made.checker.policy, proofs: .system())
            return await swapper.leftoverPass(installed: installed, starter: starter, memory: memory)
        }
        return u
    }

    /// The checker and the installer, made once, on first use.
    final class Parts: @unchecked Sendable {
        private let lock = NSLock()
        private let records: UpdateRecordsAccess
        private let paths: HostPaths
        private let policy: @Sendable () -> UpdatePolicy
        private var _made: (checker: UpdateChecker, installer: UpdateInstaller)?
        init(records: UpdateRecordsAccess, paths: HostPaths, policy: @escaping @Sendable () -> UpdatePolicy) {
            self.records = records; self.paths = paths; self.policy = policy
        }

        var made: (checker: UpdateChecker, installer: UpdateInstaller) {
            lock.lock(); defer { lock.unlock() }
            if let _made { return _made }
            #if DRIVER && B7_GUEST
            // B7 test copies are Developer ID signed locally. Stapling is exercised in V4b.
            var p = policy()
            p.requireNotarization = false
            #else
            let p = policy()
            #endif
            let transport = URLSessionUpdateTransport(allowLoopbackHTTP: Flavor.allowsLoopbackUpdates)
            let bundle = Bundle.main
            let running = Int(bundle.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? Int.max
            let made = (UpdateChecker(policy: p, transport: transport, records: records),
                        UpdateInstaller(policy: p, transport: transport, tools: .system, installed: bundle.bundleURL, runningBundleVersion: running,
                                        paths: paths))
            _made = made
            return made
        }
    }

    /// The real store in `records` around any check (the app's, or a test's made-up one).
    static func store(records: UpdateRecordsAccess, noteRunning: @escaping @Sendable () -> UpdateView?,
                      check: @escaping @Sendable (String?) async -> UpdateCheckReport) -> AppUpdates {
        AppUpdates(noteRunning: noteRunning,
                   view: { UpdateNoticeStore.view(records) },
                   ticket: { UpdateNoticeStore.ticket(records) },
                   check: check,
                   publish: { UpdateNoticeStore.publish($0, records) },
                   later: { UpdateNoticeStore.later(serial: $0, records) })
    }

    /// Reaches nothing: no records, so no check can begin.
    static let inert = AppUpdates(noteRunning: { nil }, view: { nil }, ticket: { nil },
                                  check: { _ in UpdateCheckReport(outcome: .couldNotCheck(.noReleaseKey), clockBehind: false) },
                                  publish: { _ in .failed }, later: { _ in .failed })
}

/// The window's update work, off the main thread. Every step on the records runs here one at a time (a check's network
/// part runs alongside, and its result is published back here), and each answer carries a stamp in the order the steps
/// ran, so the window never applies an older look at the records over a newer one.
actor UpdateDesk {
    struct Check: Sendable {
        let stamp: Int
        let notice: UpdateNotice
        let published: UpdateNoticeStore.Published
        /// The release this check offers (with its manifest), if it offers one.
        let offer: UpdateOffer?
    }

    let updates: AppUpdates
    private var stamp = 0
    init(_ updates: AppUpdates) { self.updates = updates }

    func next() -> Int {
        stamp += 1
        return stamp
    }

    func noteRunning() -> (stamp: Int, view: UpdateView?) { let v = updates.noteRunning(); return (next(), v) }
    func view() -> (stamp: Int, view: UpdateView?) { let v = updates.view(); return (next(), v) }
    func publish(_ n: UpdateNotice) -> (stamp: Int, published: UpdateNoticeStore.Published) { let r = updates.publish(n); return (next(), r) }
    func later(serial: Int) -> (stamp: Int, marked: UpdateNoticeStore.Marked) { let r = updates.later(serial); return (next(), r) }

    /// A check from its ticket to its published result; nil when no ticket could be had (the check never began).
    /// `twice`: one that got no answer is tried once more before it counts as failed.
    func check(bound: String?, twice: Bool = false) async -> Check? {
        guard let serial = updates.ticket() else { return nil }
        var report = await updates.check(bound)
        if twice, UpdateNotice(report, serial: serial).unanswered {
            await updates.pause(3)
            report = await updates.check(bound)
        }
        var notice = UpdateNotice(report, serial: serial)
        notice.keepsOffer = bound == nil
        let published = updates.publish(notice)
        // Publication can retain a previous id for the same signed manifest.
        if case .published(let view) = published, let stored = view.notice {
            return Check(stamp: next(), notice: stored, published: published, offer: report.offer)
        }
        return Check(stamp: next(), notice: notice, published: published, offer: report.offer)
    }

    func stage(_ manifest: AppManifest) async -> Result<StagedUpdate, UpdateStageFailure> { await updates.stage(manifest) }
    /// The staged copy removed (what cannot be removed now is a leftover, which a later cleanup removes).
    func discard(_ staged: StagedUpdate) { _ = updates.discard(staged) }
    func cleanUp() { updates.cleanUp() }
}

private extension Snapshot.AdoptionFacts {
    func sameInstallation(as other: Snapshot.AdoptionFacts?) -> Bool {
        executable == other?.executable && dataRoot == other?.dataRoot
    }
}

private extension Snapshot {
    var setupProviderConfigured: Bool? {
        if let owner { return owner.mode == "setup" ? false : nil }
        return stored?.providerConfigured
    }
}

private extension ProviderStatus {
    var hasSetupProvider: Bool { openRouter?.inUse == true || chatGPTInUse || activeServer != nil }
}

// Count independent facts in the order take() accepts them. A stopped CLI's
// discovery can span many passes, even across a missing snapshot. The date
// identifies that discovery, never the order of two replies.
struct ProviderEvidence {
    private var discovery: (starter: String?, storedAt: Date?, configured: Bool)?
    private var ownerPoll: (starter: String?, pass: Int?, at: Int)?
    private(set) var revision = 0
    private(set) var lastLoss = 0
    private(set) var positiveFallback = false

    mutating func observe(_ snapshot: Snapshot?) {
        guard let snapshot, let configured = snapshot.setupProviderConfigured else { return }
        if snapshot.owner == nil {
            let fact = (snapshot.starter, snapshot.storedAt, configured)
            if let discovery, discovery == fact { return }
            discovery = fact
        } else {
            // A live owner is polled on every pass, independently of the cache.
            let poll = (snapshot.starter, snapshot.pass, snapshot.pass == nil ? snapshot.at : 0)
            if let ownerPoll, ownerPoll == poll { return }
            ownerPoll = poll
        }
        revision += 1
        positiveFallback = configured
        if !configured { lastLoss = revision }
    }

    mutating func read(_ status: ProviderStatus, after observation: Int) {
        // A subsequent failure cannot revive a discovery the CLI contradicted.
        if !status.hasSetupProvider, observation == revision { positiveFallback = false }
    }
}

@MainActor
public final class AppModel: ObservableObject {
    @Published public var snapshot: Snapshot? {
        didSet {
            lastAnswer.take(snapshot)
            noteOthers()
            settings.providers.signInAssistant = signInAssistant
            revalidateAssistantGrid()
            settleRetryNotice()
            if oldValue?.extras != nil || snapshot?.extras != nil {
                let time = companionClock
                if AssistantRetryBasis(oldValue, now: time) != AssistantRetryBasis(snapshot, now: time) {
                    retryEpoch += 1
                }
            }
            if oldValue?.adoption != snapshot?.adoption {
                routeAdoptionGeneration += 1
                settings.providers.routeStatusCurrent = false
                if routeSession != nil { routeSession?.invalidated = true }
            }
        }
    }
    /// A pass that could not check everything changes nothing that is open. Whether something
    /// can be pressed still depends on the time of the last full answer.
    private var lastAnswer = CheckedAnswer()
    private var checkedSnapshot: Snapshot? { lastAnswer.held ?? snapshot }
    /// The last full answer while the app only waits for the next one, then the newest pass as it is.
    private var shownSnapshot: Snapshot? {
        let now = companionClock
        guard let held = lastAnswer.held, BreeObservation.isShown(observedAt: held.ownerObservedAt, now: now) else { return snapshot }
        // Once it is no longer fresh, a newer pass that says by itself that all is on counts more.
        if !BreeObservation.isFresh(observedAt: held.ownerObservedAt, now: now), let s = snapshot,
           CompanionPower.resolve(s, enabled: background == .enabled, now: now) == .running { return s }
        return held
    }
    @Published public var background: BackgroundItem = .unknown {
        didSet {
            if background != oldValue { retryEpoch += 1 }
            revalidateAssistantGrid()
        }
    }
    @Published public var question: Question? {
        didSet {
            localEntry?.revalidate()
            gridPublication?.revalidate()
            if question != nil {
                routeSession = nil
                retryEpoch += 1
                if question?.action.isPowerRequest == true {
                    questionTarget = (CompanionTarget(shownSnapshot), snapshot?.extras != nil)
                } else {
                    questionTarget = nil
                }
            } else {
                questionTarget = nil
                resumeWindowDisplay()
                if unprovenChange {
                    unprovenChange = false
                    refreshWindowDisplay(.focus)
                }
            }
        }
    }
    /// A form went away while its change was still on the way. Another question
    /// comes first. After either one the list is read again, to show what happened.
    func askAboutUnprovenChange() {
        unprovenChange = true
        if question == nil && !gridQuitting { question = Questions.unproven(l) }
    }
    private var unprovenChange = false

    /// A page about the assistants closed by itself. What the person opened instead needs no explanation.
    func sayPageClosed(of row: AssistantGridSnapshot.Row?, unchanged: Bool) {
        guard !windowIsNeeded else { return }
        question = Questions.pageClosed(L(lang, name: row?.name ?? name), gone: row.map { isGone($0.id) } == true,
                                        updating: isUpdating, unchanged: unchanged)
    }

    /// A question or something the person opened comes before a page about the assistants.
    var windowIsNeeded: Bool {
        question != nil || routeSession != nil || pairingWanted || pairingFlow != nil || settingsWanted || mailBusy ||
            settings.providers.sheet != nil || gridQuitting || showsLeave
    }

    /// The last full answer no longer names this assistant. What can't be read just now is not gone.
    func isGone(_ id: AssistantTarget) -> Bool {
        guard id.profileID != "default", let s = checkedSnapshot else { return false }
        if s.owner?.runner?.hasExtras == false { return true }
        guard let extras = s.extras, extras.state == .running || extras.state == .down else { return false }
        return !extras.rows.contains { $0.profile == id.profileID && $0.generation == id.generation }
    }

    /// Something is really being updated, beyond a look for news.
    var isUpdating: Bool {
        installing || reopening || cancellingUpdate || stepInFlight || updatingStep != nil || updateOperation != nil ||
            updateDamaged || snapshot?.owner?.updates?.active != nil || snapshot?.engineSubmissionID != nil ||
            snapshot?.appStepInProgress != nil
    }
    private var questionTarget: (target: CompanionTarget?, hadExtras: Bool)?
    private var retryEpoch = 0
    private var cancellingOperation: String?
    private var submittedRevisions = Set<String>()
    /// The last "Try again" for one assistant, until it is running or another Briglia answers.
    @Published private var retryNotice: (target: CompanionTarget, worker: AssistantTarget, revision: String,
                                         state: Snapshot.ExtraRetry.State)?
    @Published private var companionRequest: HostRequest?
    private var submittedPowerPass: (starter: String, pass: Int, request: HostRequest)?
    private var awaitingPower: Bool {
        if companionRequest != nil { return true }
        guard let last = submittedPowerPass, let s = snapshot, s.extras != nil,
              s.starter == last.starter, let pass = s.pass else { return false }
        return pass <= last.pass
    }
    private var companionClock: Double { outside.updates?.monotonic() ?? Driver.monotonicSeconds() }
    @Published public var lang: Lang
    @Published public var onboarding: Onboarding {
        didSet { revalidateAssistantGrid() }
    }
    @Published public var setup: SetupScreen = .welcome(accepted: false)
    @Published public var settings = SettingsState(pane: .general, name: "Briglia") {
        didSet { if settings.providers.sheet != nil || mailBusy { localEntry?.revalidate() } }
    }
    @Published public var notice: String?
    /// The last update check's result (Beta B design §8.5), the starter's or the window's own.
    @Published public private(set) var updateNotice: UpdateNotice?
    /// A plain update check of the window's is under way.
    @Published public private(set) var updateChecking = false
    @Published private(set) var updateAnswer: UpdateAnswer?
    @Published private var cancellingUpdate = false {
        didSet { localEntry?.revalidate() }
    }
    private var supersededShown: String?
    private var appOnlyPress: (offer: String, generation: Int, intent: String)?
    private var updateReplyPass: (starter: String, pass: Int)?
    // Admission ids are chosen by the starter. Until an active id appears,
    // distinguish a new settlement from one already visible at the click.
    private struct UpdateOperation {
        let installation: Snapshot.AdoptionFacts?
        let generation: Int?
        let cancelID: String?
        let previousSettlement: String?

        init(_ snapshot: Snapshot?, cancelID: String? = nil) {
            installation = snapshot?.adoption
            generation = snapshot?.updates?.generation
            self.cancelID = cancelID
            previousSettlement = snapshot?.settledUpdate?.id
        }

        func superseded(by new: Snapshot) -> Bool {
            guard let updates = new.updates, let epoch = updates.generation else { return false }
            guard installation?.sameInstallation(as: new.adoption) == true, epoch == generation else { return true }
            guard updates.activeUnreadable != true else { return false }
            if updates.active != nil { return true }
            if cancelID != nil && updates.explicitlyIdle == true { return true }
            guard updates.explicitlyIdle == true, let settled = new.settledUpdate else { return false }
            return settled.id != previousSettlement
        }
    }
    private var updateOperation: UpdateOperation? {
        didSet { localEntry?.revalidate() }
    }
    private var explicitAppCheckFailed = false
    private var explicitAppCheckSerial: Int?
    private struct EngineCheckBoundary: Codable, Equatable, Sendable {
        let executable, dataRoot, instance: String
        let pid: Int32
        let start: Int
        let image: Int?
        var checkedAt: Int

        init?(_ s: Snapshot?) {
            guard let a = s?.adoption, let owner = s?.owner else { return nil }
            executable = a.executable
            dataRoot = a.dataRoot
            instance = owner.instanceID
            pid = owner.pid
            start = owner.startTime
            image = owner.image
            checkedAt = owner.updates?.cli?.checkedAt ?? -1
        }

        func matches(_ s: Snapshot?) -> Bool {
            guard var other = Self(s) else { return false }
            other.checkedAt = checkedAt
            return self == other
        }
    }
    private var failedEngineCheck: EngineCheckBoundary?
    private var engineCheckUnreadable = false
    private var engineCheckNeedsSave = false
    private var engineCheckFile: URL { onboardingFile.appendingPathExtension("engine-check") }

    private func saveEngineCheck(_ failure: EngineCheckBoundary) {
        failedEngineCheck = failure
        engineCheckNeedsSave = !JSONFile.write(failure, to: engineCheckFile)
            || JSONFile.read(EngineCheckBoundary.self, at: engineCheckFile) != .value(failure)
        if !engineCheckNeedsSave { engineCheckUnreadable = false }
    }

    private func observeEngineCheck(_ s: Snapshot?) {
        if engineCheckNeedsSave, let failedEngineCheck {
            saveEngineCheck(failedEngineCheck)
        } else if engineCheckUnreadable {
            let record = JSONFile.read(EngineCheckBoundary.self, at: engineCheckFile)
            failedEngineCheck = record.value
            engineCheckUnreadable = record.isNotKnown
        }
        guard let failed = failedEngineCheck, failed.matches(s),
              s?.failedEngineCheck == nil, s?.engineCheckUnreadable != true,
              UpdateRoute(s, enabled: background == .enabled).asksEngine,
              let cli = s?.updates?.cli, cli.check == .ok, cli.latestUnreadable != true,
              cli.eligible != nil, cli.eligible != true || cli.latest != nil,
              let checked = cli.checkedAt, checked > failed.checkedAt else { return }
        if JSONFile.remove(engineCheckFile) {
            failedEngineCheck = nil
            engineCheckNeedsSave = false
        }
    }

    var updateSelection: UpdateSelection { selection(for: updateOffered()?.digest) }

    private func selection(for digest: String?) -> UpdateSelection {
        UpdateSelection(snapshot: snapshot, enabled: background == .enabled, offerID: digest == nil ? nil : updateNotice?.offerID)
    }

    private var updateMessage: String? {
        let selection = updateSelection
        let saved = snapshot?.engineSubmissionID != nil
        guard selection.offerID != nil || saved || updateAnswer != nil || selection.route == .legacy || selection.route == .terminal
        else { return nil }
        if updateAnswer == .upToDate {
            return updateCheckFailed || settingsUpdate?.kind == .couldNotCheck ? l.checkFailed : nil
        }
        return l.updateMessage(updateAnswer, route: selection.route, saved: saved)
    }
    /// An [Update] is under way, from its first bound check through the exchange.
    @Published public private(set) var updateInstalling = false {
        didSet { localEntry?.revalidate() }
    }
    /// Drives the main window even if the app was running only in the menu bar.
    @Published public private(set) var updatingStep: OwnerUpdates.Wanted? {
        didSet { localEntry?.revalidate() }
    }
    private var presentUpdateWindow: (() -> Void)?

    private static let showAfterUpdate = "--show-update-window"

    public func connectUpdateWindow(arguments: [String] = CommandLine.arguments,
                                    open: @escaping (String) -> Void, activate: @escaping () -> Void) {
        presentUpdateWindow = {
            open("main")
            activate()
        }
        if live {
            chat.openWindow = presentUpdateWindow
            if chat.notifications == nil { chat.notifications = MacChatNotifications() }
            chat.checkVoice = { [weak self] reply in
                self?.readProviders(pin: nil) { result in
                    guard case .status(let status, _) = result else { return reply(nil) }
                    reply(status.mediaVia == "openai" || status.mediaVia == "openrouter")
                }
            }
        }
        if updatingStep != nil || arguments.contains(Self.showAfterUpdate) { presentUpdateWindow?() }
    }

    private(set) var stepInFlight = false {
        didSet { localEntry?.revalidate() }
    }
    private var stepWork: StepWork?
    private var finishedStep: OwnerUpdates.Wanted?
    private var pendingClaim: OwnerUpdates.Wanted?
    @Published private var switchingUpdate = false {
        didSet { localEntry?.revalidate() }
    }
    private var switchWaitsForIdle = false
    /// A starter of another build than the installed one (the app was replaced by hand), as last looked at.
    private var leftover = LeftoverLook.settled
    private var switchInFlight = false
    private var nextSwitchPass = Date.distantPast
    private var switchBackground: BackgroundItem?
    private var updateDamaged = false
    private enum InstalledCopy: Equatable { case updated, updatedStep, restored, placed(URL) }
    @Published public private(set) var placing = false {
        didSet { revalidateAssistantGrid() }
    }
    @Published public private(set) var placement: PlacementResult?
    private var placementStarted = false
    private var retryPlacementAt: Date?
    private var copyToOpen: InstalledCopy?
    private var reopening: Bool { copyToOpen != nil }
    private var openingAttempt: UUID?
    private var openingDeadline: Double?
    private var installing: Bool { updateInstalling || switchingUpdate }
    /// The Documents folder as the app last found it. A question that was open when the app quit is not an answer.
    @Published public private(set) var documents: DocumentsAccess = .unknown
    /// The look at the Documents folder (it blocks while macOS asks). Only the app itself (`init()`) looks at a real
    /// folder: a model made any other way (tests) gets this stand-in, so no test can make macOS ask on this Mac.
    var documentsCheck: @Sendable (String) -> DocumentsAccess = { _ in .unknown }

    private let client = HostClient()
    private var timer: Timer?
    private var updatesStarted = false
    /// When the window checks next: at `updatePace` after its last check, or a minute after one that could not begin.
    private var nextUpdateCheck: Date?
    private var updatePace = UpdatePace()
    /// The last check could not begin (no ticket: the update records cannot be had). Nothing is offered meanwhile.
    private var updateNoTicket = false
    /// This build is noted as run in the update records (until then it is tried again, and nothing is offered).
    private var updateNoted = false
    private var lastNoteAttempt: Date?
    /// The records as last looked at: the notice, the floor and the last ticket handed out, from one change (nil: not
    /// looked at yet, or the last look failed). Nothing is offered without it.
    private var updateView: UpdateView?
    /// The ticket of the window's first check: only a check that began since may offer a release, so whatever was
    /// left unsaved before the app last quit cannot bring an offer back.
    private var updateLaunchSerial: Int?
    #if DRIVER
    // Only the window's own successfully published plain check can satisfy a story.
    public private(set) var vmCheckAttempt = 0
    private var vmPublishedSerial: Int?
    var vmCheckedNotice: UpdateNotice? {
        guard updateNoted, !updateChecking, !installing, !updateCheckFailed, updateUnsaved == nil,
              let current = updateView?.current, current.serial == vmPublishedSerial,
              current == updateNotice, current == settings.update else { return nil }
        return current
    }

    /// Before Check now, the starter can own the displayed result. Check the actual
    /// Settings notice (including its Last checked time) independently of ownership.
    var vmRecoveryNoticeIsClean: Bool {
        guard vmCheckAttempt == 1, updateNoted, let view = updateView, view.floor >= Flavor.releaseSequence,
              !updateChecking, !settings.updateChecking, !settings.updateInstalling, !settings.updateReopening,
              !settings.updateCouldNotCheck else { return false }
        guard let shown = settings.update else {
            // An installed offer can remain in the records without appearing in Settings.
            guard let stored = view.notice else { return true }
            guard stored.kind == .offer, let sequence = stored.sequence else { return false }
            return sequence <= view.floor
        }
        guard let first = updateLaunchSerial, let launch = lastNoteAttempt else { return false }
        return shown == view.notice && shown == updateNotice && shown.kind != .offer &&
            shown.serial >= first && shown.checkedAt >= launch && shown.checkedAt <= now()
    }
    #endif
    /// A result, or a [Later], that could not be saved yet: nothing is offered until it is (the poll saves it again).
    private var updateUnsaved: UnsavedUpdate?
    /// The stamp of the newest look at the records applied.
    private var updateStamp = 0
    private var updateReading = false
    private var updateSaving = false
    /// Why the last [Update] could not be installed (for the log and Settings' details).
    private(set) var updateFailure: String?
    private lazy var desk = UpdateDesk(outside.updates ?? AppUpdates.real(paths: HostPaths.standard(), includePlacement: !Flavor.isLab))
    var now: @Sendable () -> Date { outside.now ?? { Date() } }
    private var viewSince = Date()
    private var endingSince: Date?
    private var lastView = ""
    private var probe: AccessProbe.Report?
    @Published private(set) var mainWindowVisible = false {
        didSet { if !mainWindowVisible { revalidateAssistantGrid() } }
    }
    private var returningFromAccess = false
    private var accessReturnQueued = false
    private var accessCheckWanted = false
    private var checkingAccess = false
    /// The last confirmed decision for the installation whose promotion still needs acknowledgement.
    private var pendingAccessSave: Snapshot.AdoptionFacts?
    private var nextAccessCheck = Date.distantPast
    private var setupAssertion: IOPMAssertionID = 0
    private var lessAccessChosen = false
    /// The outcome (an operation the starter ended) that was already turned into a question.
    private var handledOutcome: String?
    private let appStarted = Int(Date().timeIntervalSince1970)
    /// Setup: why the install is not adopted yet, and why a choice could not be stored.
    private var adoptProblem: String?
    private var savingProblem: String?
    private var adopting = false
    private var lastAdoptTry = Date.distantPast
    /// Adoption attempts, numbered: Back, a new look, the evidence asked again and a failed comparison each begin a new
    /// number, and an answer for an older one does nothing (B2a round 3, finding 3).
    private var adoptGeneration = 0
    /// The path this app's own `adopt` was accepted for, in the current attempt (round 3, finding 4).
    private var adoptedPath: String?
    /// The setup window is in front of the user (the view says so).
    private var setupVisible = false
    /// The saved keep-awake choice as the adopted Briglia last said it; nil when it is not known.
    private var setupKeepAwake: Bool?
    /// What the switch shows while a change is being saved. Never used for power management.
    private var keepAwakeProposed: Bool?
    private var keepAwakeConfirmedAt = Date.distantPast
    /// The move operation setup asked for, whose outcome setup still has to hear.
    private var setupMove: String?
    /// Setup asked the starter for a move and its reply (or the lack of one) has not come yet.
    private var setupMoveAsked = false
    /// Settings was left while the AgentMail save itself ran: whatever comes back, the key does not stay in the model.
    private var mailLeftWhileSaving = false
    private var keepAwakeSaving = false
    private var keepAwakeNotSavedUntil = Date.distantPast
    /// One number per AgentMail edit: a check that returns for an edit the user left saves nothing.
    private var mailEdit = 0
    let home = FileManager.default.homeDirectoryForCurrentUser
    /// The app's support folder; for a model made outside the app, a private temporary one.
    let supportFolder: URL
    let onboardingFile: URL
    private var pendingRegistration: PendingRegistration?
    /// The app itself (see `init(outside:live:)`).
    let live: Bool

    // "Stop using the app" (Beta B design §7.1): one recorded operation, its phase in `leave.json`.
    @Published public private(set) var leave: LeaveRecord? {
        didSet { revalidateAssistantGrid() }
    }
    /// `leave.json` exists and cannot be read: nothing more is done until it can.
    @Published public private(set) var leaveNotKnown = false {
        didSet { revalidateAssistantGrid() }
    }
    /// The next step could not be saved: nothing more is done until [Try again].
    private var leaveNotSaved = false
    /// A Stop request of the leave is on its way.
    private var leaveStopInFlight = false
    /// The unregister and the look of verification under way, since when (each is bounded by `leaveVerifyBound`).
    private var leaveUnregisterStarted: Date?
    private var leaveVerifyStarted: Date?
    /// Every request to the starter gets the next number, in the order it is sent; the shown snapshot came with this one.
    private var asked = 0
    private var shownAsk = 0
    /// Off is decided only on a pass the starter began after the leave was recorded, or after [Try again] (or after this
    /// model was made, for a leave found on disk): `leaveAsked` requests had been sent by then. A reply to a later
    /// request says how many passes its starter had begun when it answered (`leaveBegun`, by starter); only a pass with
    /// a higher number decides. No clock decides anything.
    private var leaveAsked = 0
    private var leaveBegun: [String: Int] = [:]
    /// The others count as off only by a look that began after this.
    private var leaveSince = 0.0
    /// All were off, and that look was waited for from this moment on (bounded by `leaveVerifyBound`).
    private var leaveLookStarted: Date?
    let leaveFile: URL
    /// How long verification waits for launchd and the processes before it names what is left.
    var leaveVerifyBound = LeaveRules.verifyBound

    let outside: AppOutside

    public convenience init() {
        self.init(outside: AppOutside(), live: true)
        #if !TESTER
        if Bundle.main.bundleIdentifier == Flavor.bundleID, !CommandLine.arguments.contains("--screenshots") {
            watchesChat = true
            windowRead = { $0.readDisplay(computer: $1) }
            localEntry = AssistantLocalEntry(model: self, creation: AssistantLocalCreation())
        }
        #endif
        documentsCheck = { DocumentsAccess.ask(home: $0) }
        // Give access can also leave from Settings, with the main window closed.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.becameActive() }
        }
        // The menu says it too when one is still open in Terminal.
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.menuOpened() }
        }
        // However the app ends (Quit, a logout): what pairing left open is closed first (Beta B design §6.2).
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.prepareToQuit() }
        }
    }

    /// `live`: the app itself. Only it uses the app's support folder, launchd, the process table and quitting; a model
    /// made any other way (tests) keeps its small files in a private temporary folder unless it is given its own.
    init(outside: AppOutside, live: Bool = false) {
        self.outside = live ? outside : outside.inertWhereMissing()
        self.live = live
        // A model made outside the app keeps its files in a private folder of its own, named through no link (the
        // install's journal is only ever reached through none).
        let support = live ? Flavor.supportFolder()
                           : AppModel.realTemporaryDirectory().appendingPathComponent("briglia-model-\(UUID().uuidString)", isDirectory: true)
        supportFolder = support
        let paths = HostPaths(support: support.appendingPathComponent("host"))
        onboardingFile = outside.onboardingFile ?? paths.onboarding
        let failure = JSONFile.read(EngineCheckBoundary.self, at: onboardingFile.appendingPathExtension("engine-check"))
        failedEngineCheck = failure.value
        engineCheckUnreadable = failure.isNotKnown
        let stored = JSONFile.read(Onboarding.self, at: onboardingFile).value ?? Onboarding()
        onboarding = stored
        lang = stored.language.flatMap(Lang.init(rawValue:)) ?? Lang.preferred
        if let d = stored.documents.flatMap(DocumentsAccess.init(rawValue:)), d.answered { documents = d }
        if stored.termsAccepted >= Onboarding.termsVersion { setup = .fullAccess(found: .looking, understood: false) }
        // A model given its own small file (a test's) keeps its leave record beside it.
        leaveFile = outside.leaveFile ?? outside.onboardingFile.map { $0.appendingPathExtension("leave") }
            ?? paths.leave
        // The lab and tester must stay in their private roots. A test can supply a placement desk.
        placing = live ? !Flavor.isLab : outside.updates?.placement != nil
        if !placing { resumeLeave() }
    }

    private func resumeLeave() {
        readLeave()
        // A leave that finished before this launch: the app is set up again, from adoption (§7.1, "On reopening later").
        if leave?.phase == .done { finishLeave() }
    }

    public var name: String { WindowModel.name(snapshot) }
    public var l: L { L(lang, name: name) }
    public var laptop: Bool {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return String(cString: model).contains("Book")
    }

    public var needsSetup: Bool {
        !onboarding.setupCompleted || onboarding.termsAccepted < Onboarding.termsVersion || onboarding.warningAccepted < Onboarding.warningVersion
    }

    /// A leave is under way or finished, or its record cannot be read: the main window shows it, whatever setup says
    /// (its recovery must not depend on the app's own small file).
    public var showsLeave: Bool { leave != nil || leaveNotKnown }

    public var face: MainFace {
        var input = WindowInput(snapshot: snapshotWithConfirmedAccess, background: background, sameViewFor: Int(Date().timeIntervalSince(viewSince)),
                                documents: documentsShown, fullAccess: fullAccess,
                                registrationExpected: onboarding.setupCompleted && leave == nil && !leaveNotKnown,
                                leave: leaveFace, pairingWindowOpen: pairingFlow != nil, toolsNotMarked: toolsSetup == "marker_failed")
        input.toolsFailed = toolsMissing
        input.endingFor = endingSince.map { Int(now().timeIntervalSince($0)) } ?? 0
        input.update = unifiedUpdate
        input.othersRunning = othersRunning
        if snapshot?.extras != nil { input.monotonicNow = companionClock }
        input.openInTerminal = openInTerminal
        input.turning = turning
        input.offersPhone = onboarding.phoneOfferClosed != true && !showsLeave
        var result = WindowModel.face(input, lang: lang)
        if switchingUpdate, !showsLeave, result.row == "1", result.update != nil {
            result.title = l.updatingBriglia
            result.update = nil
            result.line = switchWaitsForIdle ? l.waitingForAssistants : ""
            result.press = .none
            result.buttonLabel = ""
        }
        if leftover == .restartMac, !showsLeave, result.row == "1" {
            result.title = l.restartMac
            result.line = l.restartMacWhy
            result.update = nil
            result.press = .none
            result.buttonLabel = ""
        }
        // The message above the assistants stays meanwhile, so that they don't move.
        if turning != nil, result.banner == nil, let s = input.snapshot { result.banner = WindowModel.banners(s, input, l, terminal: false) }
        if let notice = retryNotice, notice.target == CompanionTarget(shownSnapshot), !showsLeave {
            let outcome = snapshot?.extraRetry
            let state = outcome?.revision == notice.revision ? outcome?.state : notice.state
            if let state, let text = Self.retryMessage(state, lang: lang) {
                if let banner = result.banner { result.banner?.text = banner.text + " " + text }
                else { result.banner = Banner(icon: .warning, text: text, action: .none) }
            }
        }
        if awaitingPower, result.press.isPowerRequest {
            result.press = .none
            result.buttonLabel = ""
        }
        return result
    }

    /// Who is open in a Terminal window of its own. While the app is being left, the list with the names is gone.
    private var openInTerminal: [String] {
        snapshot?.extras?.rows.filter { $0.state == "elsewhere" }.map { row in
            assistantGridInput?.snapshot.rows.first { $0.id.profileID == row.profile }?.name ?? leave?.names[row.profile] ?? row.profile
        } ?? []
    }

    /// Full access, as the last access probe found it: it covers the Documents folder.
    var fullAccess: Bool { probe?.state == .full }

    /// What is shown: the app's own answer when it has one (or its question is open); otherwise what the app's own
    /// running Briglia found (the same question, for the same app); otherwise not asked yet. Another owner's look
    /// (a Briglia in Terminal) is another app's answer, and is not shown as this one's.
    var documentsShown: DocumentsAccess {
        if documents != .unknown { return documents }
        guard let s = snapshot, s.ownerIsOwnChild else { return documents }
        switch s.owner?.landing {
        case .available?: return .allowed
        case .notAllowed?: return .refused
        case .waiting?, nil: return documents
        }
    }

    // MARK: the Documents folder

    /// The app asks macOS for the Documents folder now: only on the user's press, with the app's window in
    /// front, never by itself. The look blocks while macOS asks, so it runs off the main thread.
    func askDocuments() {
        guard documents != .asking, !fullAccess else { return }
        documents = .asking
        showDocuments()
        let check = documentsCheck, home = self.home.path
        DispatchQueue.global().async {
            let answer = check(home)
            DispatchQueue.main.async { self.rememberDocuments(answer) }
        }
    }

    /// A remembered answer is read again without asking (macOS already has one); nothing is looked at otherwise.
    func refreshDocuments() {
        guard documents.answered else { return }
        let check = documentsCheck, home = self.home.path
        DispatchQueue.global().async {
            let answer = check(home)
            DispatchQueue.main.async { if self.documents.answered { self.rememberDocuments(answer) } }
        }
    }

    private func rememberDocuments(_ answer: DocumentsAccess) {
        documents = answer
        if onboarding.documents != answer.rawValue, answer.answered { onboarding.documents = answer.rawValue; save() }
        showDocuments()
    }

    private func showDocuments() {
        if case .permissions(var p) = setup { p.documents = documentsShown; setup = .permissions(p) }
        settings.documents = documentsShown
    }

    @discardableResult private func save() -> Bool {
        let saved = outside.writeOnboarding.map { $0(onboarding, onboardingFile) } ?? JSONFile.write(onboarding, to: onboardingFile)
        // Every save carries the current intent, including a finished leave's reset.
        if saved { pendingRegistration = nil }
        else { pendingRegistration?.markCurrentRecord() }
        return saved
    }

    // MARK: watching the starter

    func schedulePoll() -> Timer {
        let timer = Timer(fire: Date(timeIntervalSinceNow: 1), interval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        // Keep the existing single poll running alongside the display link during menu tracking.
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    public func startWatching() {
        timer?.invalidate()
        timer = schedulePoll()
        if placing {
            if !placementStarted { place(.inspect) }
            return
        }
        watchInstalled()
    }

    private func watchInstalled() {
        refreshBackground()
        poll()
        if needsSetup, case .fullAccess = setup { lookForBriglia() }
        recoverTools()
        startUpdates()
    }

    /// Only a decision for an installed copy admits the usual launch. In particular a pending
    /// leave, tools, a setup assertion and the starter never run behind the placement screen.
    private func place(_ request: PlacementRequest) {
        placementStarted = true
        placement = nil
        retryPlacementAt = nil
        Task { [weak self] in
            guard let self else { return }
            let result = await desk.place(request)
            switch result {
            case .installed:
                resumeLeave()
                placing = false
                watchInstalled()
            case .open(let app):
                openInstalledApp(.placed(app))
            case .offline, .busy:
                placement = result
                retryPlacementAt = now().addingTimeInterval(result == .busy ? 5 : 30)
            default: placement = result
            }
        }
    }

    public func placementAction() {
        guard placing, let placement else { return }
        switch placement {
        case .move(let target): place(.move(target))
        case .replace(let target), .ineligible(let target): place(.replace(target))
        case .open: answer(.openAgain)
        case .offline, .busy, .moveFailed, .notPromoted, .unverified: place(.inspect)
        default: break
        }
    }

    public func quitPlacement() {
        guard placing else { return }
        openingAttempt = nil
        openingDeadline = nil
        quitApp()
    }

    // MARK: updates (Beta B design §8.3–§8.5)

    enum UnsavedUpdate: Equatable {
        case result(UpdateNotice)
        case later(serial: Int)
        var serial: Int {
            switch self {
            case .result(let n): return n.serial
            case .later(let serial): return serial
            }
        }
    }

    private var updateRoute: UpdateRoute { UpdateRoute(snapshot, enabled: background == .enabled) }

    private var engineBehind: Bool {
        guard updateRoute.asksEngine, let cli = snapshot?.updates?.cli, cli.eligible == true,
              let latest = cli.latest else { return false }
        return snapshot?.owner?.sequence.map { latest.sequence > $0 } ?? true
    }

    /// Covers a normal engine offer as well as a refused submission,
    /// an excluded join and a retry with a current engine selection.
    private var engineOnlyAction: Bool {
        guard let button = unifiedUpdate.row(l)?.button, !button.disabled,
              case .install(nil, let selection) = button.command else { return false }
        return selection.route.asksEngine && selection.request != nil
    }

    private var unifiedUpdate: UnifiedUpdate {
        let offer = updateOffered()
        let selection = selection(for: offer?.digest)
        let updates = selection.route.asksEngine ? snapshot?.updates : nil
        let intent = updates?.active ?? (updates?.explicitlyIdle == true ? snapshot?.settledUpdate : nil)
        let dispatched = updates.map { u in
            if u.appStepWanted?.current(in: u) == true { return true }
            guard let step = snapshot?.appStepInProgress, let active = u.active, active.id == step.id else { return false }
            return active.steps.contains { $0.kind == .app && $0.state == .wanted && $0.stepGen == step.stepGen }
        } ?? false
        let unknown = selection.route.asksEngine && (updates?.generation == nil || updates?.activeUnreadable == true)
        let engineAdded = appOnlyPress.map {
            $0.offer == selection.offerID && $0.generation == selection.generation && $0.intent == intent?.id && engineBehind
        } ?? false
        let current = selection.route == .unified && updates?.explicitlyIdle == true &&
            (updates?.cli?.latest == nil || snapshot?.owner?.sequence != nil) &&
            snapshot?.settledUpdate != nil && updateAnswer == nil && updateUpToDate
        return UnifiedUpdate(selection: selection, digest: offer?.digest,
                             engineOffered: engineBehind, security: updates?.cli?.latest?.security,
                             intent: intent, unreadable: unknown,
                             answer: updateAnswer, saved: snapshot?.engineSubmissionID != nil,
                             installing: installing, appStep: updatingStep != nil || dispatched,
                             busy: cancellingUpdate || updateChecking || installing || stepInFlight || reopening || showsLeave,
                             damaged: updateDamaged,
                             checkFailed: updateCheckFailed && !engineNotCheckedYet || settingsUpdate?.kind == .couldNotCheck || checkNowFailed,
                             checkNowFailed: checkNowFailed,
                             checksCurrent: current,
                             now: Int(now().timeIntervalSince1970),
                             changedAlreadyShown: supersededShown != nil && supersededShown == intent?.id,
                             waitsForAll: snapshot?.othersMayWork == true,
                             switching: switchingUpdate, waitsForIdle: switchWaitsForIdle, restartMac: leftover == .restartMac,
                             engineAdded: engineAdded)
    }

    // The request can return a newer intent alongside the last published
    // (pre-request) snapshot. A repeat of that pass carries no new evidence.
    private func recordUpdateReply(_ reply: HostReply?) {
        guard let answer = reply?.update else { return }
        switch answer {
        case .accepted, .cancelled: break
        default: return
        }
        let baseline = reply?.snapshot ?? snapshot
        if let starter = baseline?.starter, let pass = baseline?.pass {
            if let current = snapshot, let id = current.starter,
               id != starter || (current.pass ?? 0) > pass { return }
            updateReplyPass = (starter, pass)
        }
        updateAnswer = answer
    }

    private func observeUpdate(_ new: Snapshot?) {
        guard let new, new.observed == true else { return }
        if let boundary = updateReplyPass {
            guard let starter = new.starter, let pass = new.pass,
                  starter != boundary.starter || pass > boundary.pass else { return }
            updateReplyPass = nil
        }
        if let id = new.starter, id == snapshot?.starter, let pass = new.pass, pass == snapshot?.pass { return }
        let previous = snapshot?.updates?.active ?? snapshot?.settledUpdate
        let sameGeneration = updateRoute.asksEngine && UpdateRoute(new, enabled: background == .enabled).asksEngine &&
            new.updates?.generation != nil && new.updates?.generation == snapshot?.updates?.generation &&
            new.adoption?.sameInstallation(as: snapshot?.adoption) == true
        let changed = previous?.outcome == .superseded || (previous?.outcome != nil &&
            previous?.steps.contains(where: { $0.state == .superseded || $0.outcome == .superseded }) == true)
        supersededShown = sameGeneration && changed ? previous?.id : nil

        // A poll may also beat the transport timeout. Retire the operation
        // now so a late missing reply cannot reinstate its failure.
        if UpdateRoute(new, enabled: background == .enabled).asksEngine,
           updateOperation?.superseded(by: new) == true {
            updateOperation = nil
            if updateAnswer == .failed { updateAnswer = nil }
        }

        // A reply bridges the gap to the next owner observation. It must not
        // mask later progress, a cancellation or a fresh offer.
        switch updateAnswer {
        case .offerChanged?, .staleGeneration?, .cancelled?, .accepted?: updateAnswer = nil
        case .notSaved? where new.owner != nil && !installing: updateAnswer = nil
        case .failed? where new.engineSubmissionRefused == true: updateAnswer = nil
        default: break
        }
    }

    // Keep an explicit failure ahead of offers without treating incomplete
    // passive engine data as a failed Check now.
    private var checkNowFailed: Bool {
        if updateNoTicket { return true }
        if let serial = explicitAppCheckSerial {
            if case .result(let notice)? = updateUnsaved, notice.serial == serial { return true }
            if let notice = settingsUpdate, notice.serial == serial, notice.checkFailed { return true }
        }
        guard updateRoute.asksEngine else { return false }
        return explicitAppCheckFailed || snapshot?.failedEngineCheck != nil || failedEngineCheck?.matches(snapshot) == true
    }

    private var updateCheckFailed: Bool {
        if updateNoTicket { return true }
        if case .result? = updateUnsaved { return true }
        let route = updateRoute
        let blocked = engineCheckUnreadable || snapshot?.engineCheckUnreadable == true || snapshot?.failedEngineCheck != nil
        if route == .unavailable { return blocked || explicitAppCheckFailed || failedEngineCheck != nil }
        guard route.asksEngine else { return false }
        guard !blocked, !explicitAppCheckFailed, failedEngineCheck?.matches(snapshot) != true,
              let cli = snapshot?.updates?.cli, cli.check == .ok,
              cli.checkedAt != nil, cli.eligible != nil, cli.latestUnreadable != true,
              cli.eligible != true || cli.latest != nil else { return true }
        return false
    }

    /// A new engine has no check of its own in its first minutes. That is
    /// not a failure, but it does not make Briglia up to date either.
    private var engineNotCheckedYet: Bool {
        if case .result? = updateUnsaved { return false }
        guard !updateNoTicket, updateRoute.asksEngine, !engineCheckUnreadable, !explicitAppCheckFailed,
              failedEngineCheck?.matches(snapshot) != true, snapshot?.engineCheckUnreadable != true,
              snapshot?.failedEngineCheck == nil, let cli = snapshot?.updates?.cli else { return false }
        return cli.check == OwnerUpdates.Check.none && cli.checkedAt == nil && cli.latest == nil && cli.latestUnreadable != true
    }

    private var updateUpToDate: Bool {
        guard updateNoted, let first = updateLaunchSerial, updateUnsaved == nil, !installing, !reopening,
              !updateDamaged, !updateChecking, !updateCheckFailed, updateRoute != .unavailable, !engineBehind,
              !updateRoute.asksEngine || !UnifiedUpdate.needsNewerHost(snapshot?.updates, sequence: snapshot?.owner?.sequence),
              snapshot?.updates?.active == nil, snapshot?.updates?.activeUnreadable != true,
              let current = updateView?.current, current.serial >= first, current == settingsUpdate else { return false }
        return current.kind == .upToDate || current.kind == .waiting
    }

    /// The release offered now, the same for the row and Settings: the stored notice's while
    /// it is current (no check that began after it is still to publish, and none of the window's own is running), from
    /// a check that began since the window's first one, above every build that ran here, with nothing left unsaved.
    func updateOffered() -> (version: String, digest: String)? {
        guard !switchingUpdate, !updateDamaged, !reopening, updateRoute != .unavailable else { return nil }
        guard updateNoted, !updateNoTicket, !updateChecking, !updateInstalling, updateUnsaved == nil,
              let v = updateView, let n = v.current, let first = updateLaunchSerial, n.serial >= first else { return nil }
        return n.offered(now: now(), floor: max(v.floor, Flavor.releaseSequence), buildVersion: Flavor.releaseVersion)
    }

    /// The final check before a swap records an offer for the build now running. Hide that
    /// result and its time together, while keeping the history of newer offers put off with Later.
    private var settingsUpdate: UpdateNotice? {
        guard let view = updateView else { return settings.update } // Keep the last display on a failed read.
        guard let notice = view.notice, notice.kind == .offer else { return view.notice }
        guard let sequence = notice.sequence, sequence > max(view.floor, Flavor.releaseSequence),
              let version = notice.version, UpdateProducts.isNewer(version, than: Flavor.releaseVersion) else { return nil }
        return notice
    }

    /// At launch: this build noted as run, the records looked at, and one check of the window's. All of it off the main
    /// thread.
    func startUpdates() {
        guard !placing, !updatesStarted else { return }
        updatesStarted = true
        switchInFlight = true
        lastNoteAttempt = now()
        Task { [weak self] in
            guard let self else { return }
            await self.switchPass()
            guard !self.reopening, !self.placing else { return }
            // Staging folders an earlier [Update] could not remove.
            await self.desk.cleanUp()
            self.notedRunning(await self.desk.noteRunning())
            self.viewed(await self.desk.view())
            self.checkForUpdates()
        }
    }

    /// This build noted as run: offers are enabled only with the records as that same change left them (a floor raised
    /// meanwhile included), applied in the desk's order.
    private func notedRunning(_ r: (stamp: Int, view: UpdateView?)) {
        guard let v = r.view else { return updateShown() }
        updateNoted = true
        adopt(v, stamp: r.stamp)
    }

    /// This build noted as run again (from the poll, until it is). The task ends once its answer is applied.
    @discardableResult
    func noteRunningAgain() -> Task<Void, Never> {
        lastNoteAttempt = now()
        return Task { [weak self] in
            guard let self else { return }
            self.notedRunning(await self.desk.noteRunning())
        }
    }

    /// A look at the records. A failed one leaves them unknown (nothing is offered); the notice last seen stays for
    /// Settings to describe.
    private func viewed(_ r: (stamp: Int, view: UpdateView?)) {
        guard let v = r.view else {
            if r.stamp > updateStamp {
                updateStamp = r.stamp
                updateView = nil
            }
            return updateShown()
        }
        adopt(v, stamp: r.stamp)
    }

    /// The records as one change left them, applied only if no newer look has been applied. What was waiting to be
    /// saved and is now stored, or overtaken by a later check's notice, is no longer waiting.
    func adopt(_ v: UpdateView, stamp: Int) {
        guard stamp > updateStamp else { return updateShown() }
        updateStamp = stamp
        updateView = v
        updateNotice = v.notice
        if let n = v.notice {
            switch updateUnsaved {
            case .result(let r)? where n.serial >= r.serial: updateUnsaved = nil
            case .later(let serial)? where n.serial > serial || (n.serial == serial && n.later): updateUnsaved = nil
            default: break
            }
        }
        updateShown()
    }

    /// Refresh the card when an offer or a settled result ages out, even without a new snapshot.
    private func updateShown() {
        let offered = updateOffered()
        if settings.update != settingsUpdate || settings.updateChecking != updateChecking || settings.updateInstalling != installing
            || settings.updateCouldNotCheck != (updateCheckFailed && !engineNotCheckedYet) || settings.updateOffered != offered?.version
            || settings.updateDigest != offered?.digest || settings.updateReopening != reopening
            || settings.updateEngineOnly != engineOnlyAction || settings.updateUpToDate != updateUpToDate
            || settings.unified?.busy != unifiedUpdate.busy || settings.unified?.row(l) != unifiedUpdate.row(l) {
            refreshSettings()
        }
    }

    /// A check's end. One that could not begin is tried again soon; one that could not be saved is kept until it is,
    /// and nothing is offered meanwhile.
    private func checked(_ c: UpdateDesk.Check?) {
        guard let c else {
            updateNoTicket = true
            nextUpdateCheck = now().addingTimeInterval(UpdateSchedule.noteRetry)
            return updateShown()
        }
        updateNoTicket = false
        nextUpdateCheck = now().addingTimeInterval(updatePace.next(after: c.notice, now: now()))
        // The first ticket (or a lower one, if the records were started again since) marks what may offer.
        if updateLaunchSerial.map({ c.notice.serial < $0 }) ?? true { updateLaunchSerial = c.notice.serial }
        switch c.published {
        case .published(let v), .superseded(let v): adopt(v, stamp: c.stamp)
        case .failed:
            // Kept to be saved, unless what is already waiting belongs to a later check.
            if (updateUnsaved?.serial ?? 0) <= c.notice.serial { updateUnsaved = .result(c.notice) }
            updateShown()
        }
    }

    /// One plain check of the window's own (at launch, once a day, [Check now]).
    public func checkForUpdates(explicit: Bool = false) {
        guard !placing else { return }
        guard !updateChecking, !updateInstalling, !reopening, !cancellingUpdate else { return }
        #if DRIVER
        let previous = max(updateView?.checkSerial ?? 0, updateNotice?.serial ?? 0)
        vmCheckAttempt += 1
        vmPublishedSerial = nil
        #endif
        let boundary = explicit && updateSelection.route.asksEngine ? EngineCheckBoundary(snapshot) : nil
        if explicit && updateReplyPass == nil { updateAnswer = nil }
        updateChecking = true
        nextUpdateCheck = now().addingTimeInterval(UpdateSchedule.interval)
        updateShown()
        Task { [weak self] in
            guard let self else { return }
            let desk = self.desk
            async let app = desk.check(bound: nil, twice: explicit)
            if var boundary {
                // Until the starter's own boundary arrives, keep a lower
                // bound even if the request or the answer is lost.
                let sentAt = Int(self.now().timeIntervalSince1970)
                boundary.checkedAt = max(boundary.checkedAt, self.snapshot?.at ?? -1)
                let answer = await self.askForUpdate(.checkBoth)
                self.explicitAppCheckFailed = false
                if answer != .checked {
                    if answer == nil { boundary.checkedAt = max(boundary.checkedAt, sentAt) }
                    // The starter may have observed a later baseline than
                    // the last window poll before the handled command.
                    if boundary.matches(self.snapshot) {
                        boundary.checkedAt = max(boundary.checkedAt, self.snapshot?.updates?.cli?.checkedAt ?? -1,
                                                 self.snapshot?.failedEngineCheck?.floor ?? -1)
                    }
                    if self.failedEngineCheck?.matches(self.snapshot) == true, boundary.matches(self.snapshot) {
                        boundary.checkedAt = max(boundary.checkedAt, self.failedEngineCheck?.checkedAt ?? -1)
                    }
                    self.saveEngineCheck(boundary)
                }
            }
            let c = await app
            if explicit { self.explicitAppCheckSerial = c?.notice.serial }
            if explicit, let c, case .superseded = c.published, c.notice.checkFailed {
                self.explicitAppCheckFailed = true
            }
            self.updateChecking = false
            self.checked(c)
            #if DRIVER
            if let c, case .published(let view) = c.published, c.notice.serial > previous,
               view.current == c.notice {
                self.vmPublishedSerial = c.notice.serial
            }
            #endif
        }
    }

    /// [Later] on exactly the notice the question was about: nothing is offered from that moment, and the mark is saved
    /// (a later check's notice is left as it is).
    func updateLater(serial: Int) {
        guard updateUnsaved == nil, let n = updateNotice, n.serial == serial, !n.later else { return }
        updateUnsaved = .later(serial: serial)
        updateShown()
        Task { [weak self] in
            guard let self else { return }
            self.marked(await self.desk.later(serial: serial), serial: serial)
        }
    }

    private func marked(_ r: (stamp: Int, marked: UpdateNoticeStore.Marked), serial: Int) {
        guard case .done(let v) = r.marked else { return updateShown() }
        if updateUnsaved == .later(serial: serial) { updateUnsaved = nil }
        adopt(v, stamp: r.stamp)
    }

    private func askForUpdate(_ request: HostRequest) async -> UpdateAnswer? {
        await withCheckedContinuation { reply in
            self.request(request) { response in
                if case .unifiedUpdate = request { self.recordUpdateReply(response) }
                reply.resume(returning: response?.update)
            }
        }
    }

    func cancelUpdate(id: String) {
        guard let button = unifiedUpdate.row(l)?.button, !button.disabled, button.command == .cancel(id: id) else { return }
        cancellingUpdate = true
        updateOperation = UpdateOperation(snapshot, cancelID: id)
        refreshSettings()
        request(.cancelUpdate(id: id)) { [weak self] reply in
            guard let self else { return }
            self.cancellingUpdate = false
            switch reply?.update {
            case .accepted?, .cancelled?: self.recordUpdateReply(reply)
            case .failed?, nil:
                if self.updateOperation != nil { self.updateAnswer = .failed }
            default: self.updateAnswer = reply?.update
            }
            if self.updateAnswer != .failed { self.updateOperation = nil }
            self.refreshSettings()
        }
    }

    /// A nil digest is an engine-only selection. Local installs still run
    /// both digest-bound checks and can never be a fallback for admission.
    @discardableResult
    func installUpdate(_ digest: String?, displayed: UpdateSelection? = nil) -> Task<InstallOutcome, Never> {
        guard !installing, !updateChecking, !updateDamaged, !reopening, !stepInFlight, !cancellingUpdate,
              !showsLeave else { return Task { .busy } }
        let shown = displayed ?? updateSelection
        guard updateOffered()?.digest == digest, shown.offerID == updateSelection.offerID,
              digest != nil || (engineOnlyAction && shown.request != nil),
              digest == nil || shown.offerID != nil || !shown.route.asksEngine,
              shown.route == updateSelection.route || (shown.route.asksEngine && updateSelection.route.asksEngine) else {
            updateAnswer = .offerChanged
            refreshSettings()
            return Task { .changed }
        }
        updateAnswer = nil
        updateReplyPass = nil
        appOnlyPress = nil
        updateOperation = shown.route.asksEngine ? UpdateOperation(snapshot) : nil
        updateFailure = nil
        let confirmLocal = shown.route.isLocal && background == .enabled
        updateInstalling = true
        updateShown()
        return Task {
            if let request = shown.request {
                var answer = await self.askForUpdate(request)
                if shown.route == .off, answer == nil {
                    // A missing answer grants no permission. Re-observe the
                    // route, then retry the same idempotent save once so the
                    // starter also checks the displayed installation and offer.
                    let confirmation = await self.askForUpdate(.confirmLocalUpdate(route: .off))
                    if confirmation == .offerChanged || (self.updateRoute != .off && self.updateRoute != .unavailable) {
                        answer = .offerChanged
                    } else if confirmation == .localConfirmed, self.updateRoute == .off {
                        answer = await self.askForUpdate(request)
                    }
                }
                if shown.route == .off, answer != .offerChanged, self.updateRoute != .off {
                    answer = self.updateRoute == .unavailable ? .failed : .offerChanged
                }
                // An admission was applied synchronously with its reply.
                // A poll may already have superseded it before this task resumes.
                if let answer, case .accepted(let intent) = answer {
                    if !shown.engineVersionKnown, let offer = shown.offerID, let generation = shown.generation {
                        self.appOnlyPress = (offer, generation, intent.id)
                    }
                    self.updateOperation = nil
                    self.updateInstalling = false
                    self.refreshSettings()
                    return .admission(answer)
                }
                let result = answer ?? .failed
                if result != .failed || !shown.route.asksEngine || self.updateOperation != nil {
                    self.updateAnswer = result
                }
                if result != .failed { self.updateOperation = nil }
                guard shown.route == .off, self.updateAnswer == .saved || self.updateAnswer == .notSaved else {
                    self.updateInstalling = false
                    self.refreshSettings()
                    return .admission(result)
                }
                self.refreshSettings()
            } else if confirmLocal || (shown.route.isLocal && self.background == .enabled) {
                let confirmation = await self.askForUpdate(.confirmLocalUpdate(route: shown.route))
                guard confirmation == .localConfirmed, self.updateRoute == shown.route else {
                    self.updateAnswer = .offerChanged
                    self.updateInstalling = false
                    self.refreshSettings()
                    return .changed
                }
            } else if shown.route.asksEngine || shown.route == .unavailable || shown.route == .off {
                self.updateAnswer = .failed
                self.updateInstalling = false
                self.refreshSettings()
                return .admission(.failed)
            }
            guard let digest else {
                self.updateInstalling = false
                self.refreshSettings()
                return .changed
            }
            if let id = shown.offerID, await self.desk.view().view?.current?.offerID != id {
                self.updateInstalling = false
                self.updateAnswer = .offerChanged
                self.refreshSettings()
                return .changed
            }
            let c = await self.desk.check(bound: digest)
            self.updateInstalling = false
            self.checked(c)
            if self.updateNotice?.offerID != shown.offerID {
                self.updateAnswer = .offerChanged
                self.refreshSettings()
            }
            guard let c, case .published = c.published, let offer = c.offer, offer.manifest.digest == digest,
                  self.updateNotice?.offerID == shown.offerID, self.updateOffered()?.digest == digest else {
                self.checkForUpdates()
                if case .failed(let reason) = UpdateDesk.failure(c) { return .failed(reason) }
                return .changed
            }
            self.updateInstalling = true
            self.updateShown()
            let staged = await self.desk.stage(offer.manifest)
            var result: UpdateSwapper.Result?
            if case .success(let s) = staged {
                let (check, swapped) = await self.desk.finish(s, digest: digest, offerID: shown.offerID, now: self.now)
                self.checked(check)
                if case .swap(let value)? = swapped { result = value }
            }
            if case .success(let s) = staged { await self.desk.discard(s) }
            self.updateInstalling = false
            switch staged {
            case .success:
                switch result {
                case .verified?: self.openInstalledApp(.updated)
                case .damaged?: self.showUpdateDamage()
                case .rolledBack(let why)?, .failed(let why)?:
                    self.updateFailure = why
                    self.question = Questions.updateFailed(self.l)
                case nil: self.checkForUpdates()
                }
            case .failure(let f):
                self.updateFailure = f.why.code
                self.question = Questions.updateFailed(self.l)
            }
            self.updateShown()
            if let result { return .swap(result) }
            if let failure = self.updateFailure { return .failed(failure) }
            return .changed
        }
    }

    private struct StepWork {
        let grant: AppStepClaim
        var staged: StagedUpdate?
        var txn: String?
        var authorizeDeadline: Double?
        var failure: AppStepFailure?
        var attemptedSwap = false
        var delay = 1.0
        var retryAt = 0.0
    }

    /// One attempt per poll. The first check and staging run once. Every retry
    /// takes a new lock, repeats the final check and reuses the reserved UUID.
    func pullAppStep() {
        guard updatesStarted, !stepInFlight, !switchInFlight, !switchingUpdate, !reopening,
              !updateDamaged, !placing, !updateChecking, updateNoted else { return }
        if let work = stepWork {
            guard desk.updates.monotonic() >= work.retryAt else { return }
            stepInFlight = true
            Task { await runStep(work) }
            return
        }
        guard !updateInstalling, !showsLeave, background == .enabled,
              UpdateRoute(snapshot, enabled: true) == .unified,
              let updates = snapshot?.updates, let wanted = updates.appStepWanted ?? pendingClaim,
              wanted != finishedStep, wanted.current(in: updates) == true else { return }
        // A claim reply can be lost after the starter has reported claimed.
        pendingClaim = wanted
        stepInFlight = true
        request(.claimAppStep(wanted)) { [weak self] reply in
            guard let self else { return }
            guard reply?.code == "ok", let grant = reply?.appClaim, grant.step == wanted else {
                self.stepInFlight = false
                return
            }
            self.pendingClaim = nil
            self.updatingStep = wanted
            self.presentUpdateWindow?()
            self.updateInstalling = true
            self.updateFailure = nil
            self.updateShown()
            let work = StepWork(grant: grant)
            self.stepWork = work
            Task { await self.runStep(work) }
        }
    }

    private func stepInterruption() -> AppAuthorization? {
        refreshBackground()
        if showsLeave { return .refused("cancelled_stop") }
        if background == .unknown { return .wait }
        if background != .enabled || !desk.updates.stillInstalled() { return .refused("not_opened") }
        return nil
    }

    private func authorizeStep(_ request: HostRequest, deadline: Double?) async -> AppAuthorization {
        if let deadline, desk.updates.monotonic() >= deadline { return .refused("authorize_wait") }
        if let answer = stepInterruption() { return answer }
        let reply: HostReply? = await withCheckedContinuation { continuation in
            sendToStarter(request) { value, _ in continuation.resume(returning: value) }
        }
        if let answer = stepInterruption() { return answer }
        if let deadline, desk.updates.monotonic() >= deadline { return .refused("authorize_wait") }
        guard reply?.code == "ok" else { return .wait }
        return reply?.authorization ?? .wait
    }

    private func runStep(_ initial: StepWork) async {
        defer { stepInFlight = false }
        var work = initial
        let grant = work.grant
        func retry() {
            work.retryAt = desk.updates.monotonic() + work.delay
            if let deadline = work.authorizeDeadline, work.failure == nil { work.retryAt = min(work.retryAt, deadline) }
            work.delay = min(30, work.delay * 2)
            stepWork = work
        }
        // Unknown background status defers the decision. Keep any real
        // failure until we can classify it, without doing the work again.
        func dispatchKnown() -> Bool {
            switch stepInterruption() {
            case .wait?: return false
            case .refused(let code)?: work.failure = code == "not_opened" ? .notOpened : .failed(code)
            default: break
            }
            return true
        }
        // Also bound a lost XPC reply or a missing observation that keeps
        // the window from reaching the starter again.
        if work.failure == nil, let deadline = work.authorizeDeadline, desk.updates.monotonic() >= deadline {
            work.failure = .failed("authorize_wait")
        }
        if work.failure == nil {
            guard dispatchKnown() else { return retry() }
            if work.failure == nil {
                guard UpdateRoute(snapshot, enabled: true) == .unified, let updates = snapshot?.updates,
                      let current = grant.step.current(in: updates) else { return retry() }
                if !current { work.failure = .failed("stale_claim") }
            }
        }
        if work.failure == nil, work.staged == nil {
            let check = await desk.check(bound: grant.digest)
            checked(check)
            if let check, case .published(let view) = check.published,
               view.current?.offerID == grant.step.offerID, let offer = check.offer, grant.accepts(offer.manifest) {
                guard dispatchKnown() else { return retry() }
                if work.failure == nil {
                    switch await desk.stage(offer.manifest) {
                    case .success(let copy): work.staged = copy
                    case .failure(let failure): work.failure = .failed(failure.why.code)
                    }
                    guard dispatchKnown() else { return retry() }
                }
            } else { work.failure = UpdateDesk.failure(check) }
        }
        var result: UpdateSwapper.Result?
        if let staged = work.staged, work.failure == nil {
            let attempt = StepAttempt(claim: grant, reserved: work.txn) { [weak self, deadline = work.authorizeDeadline] request in
                await self?.authorizeStep(request, deadline: deadline) ?? .wait
            }
            let (check, finish) = await desk.finish(staged, digest: grant.digest, offerID: grant.step.offerID,
                                                   now: now, step: attempt)
            if let check { checked(check) }
            switch finish {
            case .waiting(let txn)?:
                work.txn = txn
                if txn != nil, work.authorizeDeadline == nil {
                    work.authorizeDeadline = desk.updates.monotonic() + AppAuthorization.waitLimit
                }
                guard dispatchKnown(), work.failure != nil else { return retry() }
            case .ended(let reason)?: work.failure = reason
            case .swap(let swapped)?:
                result = swapped
                work.attemptedSwap = true
                if case .failed(let reason) = swapped { work.failure = .failed(reason) }
            case nil: work.failure = UpdateDesk.failure(check)
            }
            if !work.attemptedSwap, !dispatchKnown() { return retry() }
        }
        if let staged = work.staged { await desk.discard(staged); work.staged = nil }
        if work.failure != nil, !work.attemptedSwap, !dispatchKnown() { return retry() }
        if let failure = work.failure {
            guard await desk.record(failure, for: grant) else { return retry() }
            if case .failed(let code) = failure { updateFailure = code }
        }
        finishedStep = grant.step
        stepWork = nil
        updateInstalling = false
        updatingStep = nil
        switch result {
        case .verified?: openInstalledApp(.updatedStep)
        case .damaged?: showUpdateDamage()
        case .rolledBack(let reason)?: updateFailure = reason
        default: break
        }
        updateShown()
    }

    private func showUpdateDamage() {
        updateDamaged = true
        question = Questions.updateDamaged(l)
    }

    /// A placement can wait for macOS confirmation beyond the deadline. Only the current
    /// request may act on a reply, even when two requests name the same app.
    private func openInstalledApp(_ copy: InstalledCopy) {
        copyToOpen = copy
        let attempt = UUID()
        openingAttempt = attempt
        let target: URL
        if case .placed(let app) = copy {
            target = app
            placement = nil
        } else { target = desk.updates.installed }
        let finish: (Bool) -> Void = { [weak self] opened in
            guard let self, self.openingAttempt == attempt else { return }
            self.openingAttempt = nil
            self.openingDeadline = nil
            if opened { self.quitApp() }
            else if case .placed(let app) = copy {
                self.placement = .open(app)
                self.question = Questions.placementOpening(self.l)
            } else { self.question = Questions.openAgain(self.l, restored: copy == .restored) }
        }
        let arguments = copy == .updatedStep ? [Self.showAfterUpdate] : []
        if open(.application(target), arguments: arguments, launched: finish) {
            if openingAttempt == attempt { openingDeadline = desk.updates.monotonic() + 10 }
        } else if placing { finish(false) }
    }

    private func checkOpeningDeadline() {
        guard let deadline = openingDeadline, desk.updates.monotonic() >= deadline, let copy = copyToOpen else { return }
        openingDeadline = nil
        if case .placed = copy {
            placement = .waitingForLaunch
        } else {
            openingAttempt = nil
            question = Questions.openAgain(l, restored: copy == .restored)
        }
    }

    var updateRequest: @Sendable (String, HostRequest) async -> HostReply? {
        outside.updateRequest ?? { requirement, request in await HostClient.pinned(requirement, request) }
    }

    /// Recovery first, then one look for the authenticated starter. A pending hand-over, a disabled item or a
    /// missed reply is revisited by the ordinary window poll. Off and all other controls stay responsive.
    private func switchPass() async {
        var starter = UpdateStarter(
            enabled: { [weak self] in await self?.starterEnabled() ?? false },
            request: updateRequest,
            launches: outside.starterLaunches ?? { UpdateStarter.Launches.read(using: .system) },
            restore: { [weak self] in await self?.restoreStarter() ?? false })
        if live {
            let environment = cliEnvironment()
            starter.roster = { AssistantDisplayCapture.switchRoster($0, environment: environment) }
        }
        let result = await desk.windowPass(starter)
        leftover = result == .done ? await desk.leftoverPass(starter) : result == .restartMac ? .restartMac : .settled
        switchInFlight = false
        switchWaitsForIdle = result == .waitingForIdle || leftover == .waitingForIdle
        switchingUpdate = result == .waiting || result == .restartMac || leftover == .restarting || switchWaitsForIdle
        switchBackground = background
        nextSwitchPass = now().addingTimeInterval(5)
        switch result {
        case .damaged, .replacementFailed:
            if await desk.isReplacement() {
                updateDamaged = true
                placementStarted = true
                placement = result == .damaged ? .damaged : .replacementFailed
                placing = true
            } else { showUpdateDamage() }
        case .keptPrevious: settings.keptPrevious = true
        case .reopen:
            // Even a build rolled back on its first opening has run here. Keep its release floor.
            if !updateNoted { notedRunning(await desk.noteRunning()) }
            openInstalledApp(.restored)
        case .done, .waiting, .waitingForIdle, .restartMac: break
        }
        updateShown()
    }

    private func starterEnabled() -> Bool {
        refreshBackground()
        return background == .enabled && !showsLeave
    }

    /// Only a rollback of an enabled item may replace the registration. The starter it starts reads the intent
    /// afresh, including an Off while the old one waited for idle or while macOS was unregistering it.
    private func restoreStarter() async -> Bool {
        refreshBackground()
        guard !showsLeave, background != .requiresApproval else { return true }
        if background == .enabled {
            guard await unregisterForRestore() else { return false }
            refreshBackground()
            guard !showsLeave else { return false }
        }
        // After a failed registration the next pass can start here with no item to remove.
        if background == .notRegistered { registerAgain() }
        return background == .enabled || background == .requiresApproval
    }

    private func unregisterForRestore() async -> Bool {
        await withCheckedContinuation { reply in
            var answered = false
            let finish: (Bool) -> Void = { ok in
                guard !answered else { return }
                answered = true
                reply.resume(returning: ok)
            }
            unregister(finish)
            DispatchQueue.main.asyncAfter(deadline: .now() + LeaveRules.verifyBound) { finish(false) }
        }
    }

    /// From the poll: the records looked at again (others' checks, the floor), anything unsaved saved again, the build
    /// noted again until it is, and the window's own daily check. None of it on the main thread.
    private func pollUpdates() {
        checkOpeningDeadline()
        let t = now()
        if updateRoute == .appOnly, updateAnswer == .offerChanged || updateAnswer == .staleGeneration {
            updateAnswer = nil
        }
        if switchingUpdate || leftover == .later || leftover == .restartMac, !switchInFlight,
           t >= nextSwitchPass || switchBackground != background {
            switchInFlight = true
            Task { [weak self] in await self?.switchPass() }
        }
        pullAppStep()
        if stepInFlight { return }
        // The last bound check can be waiting on the network with the lock held. Do not queue a read of
        // that same lock ahead of the desk's continuation.
        guard !updateInstalling, !switchInFlight, !reopening else { return }
        if !updateNoted, t.timeIntervalSince(lastNoteAttempt ?? .distantPast) >= UpdateSchedule.noteRetry { noteRunningAgain() }
        if !updateReading {
            updateReading = true
            Task { [weak self] in
                guard let self else { return }
                let r = await self.desk.view()
                self.updateReading = false
                self.viewed(r)
            }
        }
        if let unsaved = updateUnsaved, !updateSaving {
            updateSaving = true
            Task { [weak self] in
                guard let self else { return }
                switch unsaved {
                case .result(let n):
                    let r = await self.desk.publish(n)
                    self.updateSaving = false
                    switch r.published {
                    case .published(let v), .superseded(let v):
                        if self.updateUnsaved == unsaved { self.updateUnsaved = nil }
                        self.adopt(v, stamp: r.stamp)
                    case .failed: self.updateShown()
                    }
                case .later(let serial):
                    let r = await self.desk.later(serial: serial)
                    self.updateSaving = false
                    self.marked(r, serial: serial)
                }
            }
        }
        if !updateChecking, let next = nextUpdateCheck, t >= next { checkForUpdates() }
        updateShown()
    }

    private var agent: SMAppService { SMAppService.agent(plistName: Flavor.agentPlistName) }

    public func refreshBackground() {
        if let made = outside.background { background = made(); return }
        backgroundReads += 1
        background = readBackground()()
    }

    /// macOS answers through another process, and that can take a tenth of a second. The poll asks every second,
    /// so it never waits for the answer: the conversation would stop under the fingers each time.
    func pollBackground() {
        guard outside.background == nil else { return refreshBackground() }
        revalidateAssistantGrid()
        guard !backgroundLooking else { return }
        backgroundLooking = true
        let reads = backgroundReads, read = readBackground()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = read()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.backgroundLooking = false
                    // A direct read since then is the newer one.
                    guard reads == self.backgroundReads, found != self.background else { return }
                    self.background = found
                }
            }
        }
    }

    private func readBackground() -> @Sendable () -> BackgroundItem {
        if let made = outside.backgroundStatus { return made }
        reached.insert("launchd")
        return {
            switch SMAppService.agent(plistName: Flavor.agentPlistName).status {
            case .enabled: .enabled
            case .requiresApproval: .requiresApproval
            case .notRegistered: .notRegistered
            case .notFound: .notFound
            @unknown default: .unknown
            }
        }
    }
    private var backgroundLooking = false
    private var backgroundReads = 0

    /// Registering the background item starts nothing and takes nothing over: the starter
    /// has no stored intent, so it only answers (plan §21.2 rule 3).
    private func registerBackgroundItem() {
        refreshBackground()
        if background == .enabled || background == .requiresApproval { rememberRegistration() }
        guard live, outside.background == nil, background == .notRegistered || background == .notFound else { return }
        reached.insert("launchd")
        do { try agent.register(); rememberRegistration() } catch { notice = "background item: \(error.localizedDescription)" }
        refreshBackground()
    }

    private func rememberRegistration() {
        guard !onboarding.setupCompleted else { return }
        if onboarding.registrationRequested != true {
            pendingRegistration = PendingRegistration(onboardingFile)
            onboarding.registrationRequested = true
        }
        retryRegistrationSave()
    }

    private func retryRegistrationSave() {
        if pendingRegistration != nil { save() }
    }

    /// Reopening setup alone does not unregister the background item.
    private func reopenSetup() {
        if onboarding.setupCompleted {
            onboarding.registrationRequested = true
            resetProviderSetup()
        }
        onboarding.setupCompleted = false
        save()
    }

    public static func backgroundItemStatus() -> String {
        switch SMAppService.agent(plistName: Flavor.agentPlistName).status {
        case .enabled: return "enabled"
        case .requiresApproval: return "requires_approval"
        case .notRegistered: return "not_registered"
        case .notFound: return "not_found"
        @unknown default: return "unknown"
        }
    }

    /// Removes the background item again (the lab's teardown; later, Uninstall).
    public static func unregisterBackgroundItem() {
        try? SMAppService.agent(plistName: Flavor.agentPlistName).unregister()
    }

    func poll() {
        retryRegistrationSave()
        if placing {
            checkOpeningDeadline()
            if let retryPlacementAt, now() >= retryPlacementAt { place(.inspect) }
            return
        }
        pollBackground()
        // Others' checks are read as they land; the window checks once a day itself (Beta B design §8.5).
        if updatesStarted { pollUpdates() }
        // The pairing window's own deadlines and the ledger's withdrawals do not wait for anything below.
        pairingFlow?.tick()
        ledger.tick()
        // The consent on a clean Mac shows the free space as it is now (B2b round 1, note 6).
        refreshFreeSpace()
        channelDesk.tick()
        guard onboarding.warningAccepted >= Onboarding.warningVersion || showsLeave else { return }
        // Tools still owed wait for the current warning accepted and saved (B2b round 2, finding 1).
        recoverTools()
        guard background == .enabled else {
            // Without its background item the starter does not run: what it last said is no longer evidence.
            if snapshot != nil { take(nil) }
            lookForOthers()
            tickSetup()
            advanceLeave()
            return
        }
        if othersRunning { othersRunning = false }
        sendToStarter(.snapshot) { [weak self] reply, asked in
            guard let self else { return }
            self.take(reply?.snapshot, asked: asked)
            self.advanceLeave()
        }
        if windowOnScreen { lookAtOthers(every: 30) }
        tickSetup()
        advanceLeave()
    }

    private var windowOnScreen: Bool { mainWindowVisible && localEntry?.onScreen != false }

    /// Without the window on screen, one look when a menu opens is enough.
    func menuOpened() {
        if !windowOnScreen { lookAtOthers(every: 5) }
    }

    /// With all of them off, the starter looks at the others only when it is asked. Meanwhile one can be opened or closed
    /// in a Terminal of its own.
    private var othersAskedAt: Double?
    private func lookAtOthers(every seconds: Double) {
        guard snapshot?.extras?.state == .down else { return }
        let now = companionClock
        if let othersAskedAt, now - othersAskedAt < seconds { return }
        othersAskedAt = now
        sendToStarter(.lookAtOthers) { _, _ in }
    }

    /// Turned off in System Settings, the background part ends with the first assistant. The others may go on, and only
    /// a look at the processes can tell. The first one, still ending, is not one of them.
    @Published private(set) var othersRunning = false
    private var lookingForOthers = false
    private func lookForOthers() {
        guard background == .requiresApproval, !lookingForOthers,
              let executable = JSONFile.read(Adoption.self, at: installPaths.adoption).value?.executable else { return }
        lookingForOthers = true
        let look = processChecks(executable).othersRunning
        DispatchQueue.global().async { [weak self] in
            let found = look()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lookingForOthers = false
                let others = found && self.background == .requiresApproval
                if self.othersRunning != others { self.othersRunning = others }
            }
        }
    }

    /// Only the app itself looks at launchd and the process table; a model without stand-ins learns nothing ("not known").
    private func processChecks(_ executable: String) -> LeaveChecks {
        if let made = outside.leaveChecks { return made }
        guard live else { return LeaveChecks(labelLoaded: { nil }, starterRunning: { nil }, brigliaRunning: { nil }) }
        reached.insert("processes")
        return LeaveRules.live(executable: executable)
    }

    /// Every request to the starter goes through here, and gets the next number as it is sent.
    private func sendToStarter(_ r: HostRequest, reply: @escaping (HostReply?, Int) -> Void) {
        asked += 1
        let n = asked
        if let made = outside.send { return made(r) { reply($0, n) } }
        reached.insert("starter")
        client.send(r) { reply($0, n) }
    }

    private func held(_ executable: String?) -> Bool? {
        if let made = outside.heldByBriglia { return made(executable) }
        reached.insert("power")
        return KeepAwake.heldByBriglia(executable: executable)
    }

    /// What this model reached of the system itself (launchd, the starter, the process table, power, an opening, the
    /// CLI, a quit), by kind. Only the app itself ever does: any other model has a stand-in for each (tests check it).
    var reached: Set<String> = []
    /// The app's own sign-in child while it runs (Beta B design §5.1), the attempt it belongs to, and its record (only that
    /// record is ever removed with it).
    var signInSession: SignInSession?
    var signInSessionAttempt = 0
    var signInChildRecord: SignInChildRecord?
    /// The number of the latest sign-in attempt begun (every answer is bound to its own; B3b round 1, finding 3).
    var signInAttempt = 0
    /// An earlier child seen gone at the read with this number: what it left is said only from a read begun after it.
    var earlierChildGoneSeq: Int?
    /// An earlier running Briglia's attempt is being asked about; its next look is already armed.
    var earlierDaemonAsking = false
    var earlierDaemonPollArmed = false
    /// Once the recorded attempt was asked to cancel by name, further looks are status reads only.
    var earlierDaemonNamed: DaemonSignInRecord?
    /// The running Briglia's earlier attempt whose ending was already judged in this launch (once each).
    var earlierDaemonSettled: DaemonSignInRecord?
    /// [Start again] confirmed the cancel of this attempt while the list was not fresh: the new attempt begins on that
    /// sheet once a read succeeds (B3b round 2, finding 1). Bound to the attempt, so a sheet closed meanwhile never starts.
    var signInRestartWanted: Int?
    /// An ending nobody was shown, to be said from a read of the providers numbered after `seq` (B3b round 2, finding 3);
    /// `sayEnded`: say neutrally that it ended when ChatGPT is not signed in then.
    var earlierEnding: (seq: Int, sayEnded: Bool)?

    /// A snapshot (or none) as the starter's reply to the request numbered `asked`; without a number, as the reply to a
    /// request sent now (the app's own evidence that nothing answers, or a test's). It is shown only when it is newer
    /// than the one shown: from the same starter, by the number of its pass; otherwise, by the order the requests were
    /// sent. No clock decides.
    func take(_ new: Snapshot?, asked given: Int? = nil) {
        let n: Int
        if let given { n = given } else { asked += 1; n = asked }
        noteLeaveBaseline(new, asked: n)
        if let new, let old = snapshot, let id = new.starter, id == old.starter, let p = new.pass, let q = old.pass {
            if p < q { return }
        } else if n < shownAsk {
            return
        }
        shownAsk = max(shownAsk, n)
        if let new, new.view != lastView { lastView = new.view; viewSince = Date() }
        if let new { endingSince = new.pending?.kind == "stop" || new.extras?.state == .stopping ? endingSince ?? now() : nil }
        if let pendingAccessSave, let new, new.recordsReadable, new.observed == true,
           !pendingAccessSave.sameInstallation(as: new.adoption) {
            self.pendingAccessSave = nil
            // A Settings-only retry queued before this poll belongs to the old install.
            if !mainWindowVisible { accessCheckWanted = false }
        }
        // A fresh window can inherit an unflushed rename from an earlier app process.
        if var adoption = new?.adoption, adoption.permissionsPassed == "full",
           let previous = adoption.unconfirmedPromotionFrom, previous == "partial" || previous == "less" {
            adoption.permissionsPassed = previous
            pendingAccessSave = adoption
        }
        let lastLoss = providerEvidence.lastLoss
        providerEvidence.observe(new)
        observeEngineCheck(new)
        observeUpdate(new)
        if updateAnswer == .saved, new?.engineSubmissionID == nil,
           snapshot?.engineSubmissionID != nil || new?.engineSubmissionRefused == true { updateAnswer = nil }
        snapshot = new
        noteSaidOfOthers(new)
        if needsSetup, providerEvidence.lastLoss != lastLoss, currentProviderStatus?.hasSetupProvider == true {
            settings.providers.stale = true
            // The chooser needs an actionable list. Elsewhere recheck at the
            // finish guard, so a lagging starter never forces a second setup.
            if inProviderSetup { loadProviders() }
        }
        refreshSettings()
        reactToView()
        checkAccessIfWanted()
        refreshWindowDisplay(firstAIChanged() ? .focus : .observation)
    }

    /// Whether the first assistant's AI is another one than its last status said,
    /// for example because it was changed on the phone. The list names it too.
    private func firstAIChanged() -> Bool {
        guard windowWork == nil, question == nil, localEntry?.deletion == nil, localEntry?.picker == nil,
              let display = snapshot?.owner?.display, let provider = display.provider, let model = display.model
        else { return false }
        let last = firstAI
        firstAI = [provider, model]
        return last != nil && last != firstAI
    }
    private var firstAI: [String]?

    func request(_ r: HostRequest, then: ((HostReply?) -> Void)? = nil) {
        let conflict: Bool
        switch r {
        case .beginRestart, .beginMove, .beginPairing, .beginTelegram, .beginSwitch: conflict = localEntry != nil
        default: conflict = localEntry != nil && r.isCompanionOperation
        }
        if conflict {
            localPowerRequests += 1
            if let starter = snapshot?.starter, let pass = snapshot?.pass {
                localActionPass = (starter, pass)
            }
            localEntry?.revalidate()
        }
        let track = snapshot?.extras != nil && r.isCompanionOperation
        let starter = snapshot?.starter
        let pass = snapshot?.pass
        if track {
            companionRequest = r
            noteOthers()
            retryEpoch += 1
        }
        sendToStarter(r) { [weak self] reply, asked in
            if let s = reply?.snapshot { self?.take(s, asked: asked) }
            if track, let self, self.companionRequest == r {
                self.companionRequest = nil
                if reply?.code == "recorded" || reply?.code == "nothing" || reply == nil, let starter, let pass,
                   self.snapshot?.starter == starter, self.snapshot?.pass == pass {
                    // A reply may carry the last publication from before
                    // the request. Do not spend the same press twice.
                    self.submittedPowerPass = (starter, pass, r)
                }
            }
            if conflict { self?.localPowerRequests -= 1 }
            then?(reply)
        }
    }

    // MARK: the main window

    private(set) var localEntry: AssistantLocalEntry?
    private(set) lazy var chat = ChatModel(defaults: live ? .standard : nil,
        outbox: live ? ChatOutbox(root: supportFolder.appendingPathComponent("Chat", isDirectory: true)) : nil)
    private var watchesChat = false
    #if DEBUG
    private var testEndpoints: [String: ChatEndpoint]? = [:]
    /// Nil: a real Briglia in a home made for the test, found as the app finds it.
    func followChatForTesting(_ endpoints: [String: ChatEndpoint]?) {
        guard !live else { return }
        watchesChat = true
        testEndpoints = endpoints
        refreshChat()
    }
    #endif
    private var soloIdentity: (AssistantCreationHost.Primary, String)?
    private var readingSolo: Task<Void, Never>?
    private var nextSoloRead = 0.0
    private var localPowerRequests = 0
    private var localActionPass: (starter: String, pass: Int)?

    /// What an open form and its buttons go by.
    var localCreationSnapshot: Snapshot? { forLocalForms(checkedSnapshot) }
    /// The newest pass as it is. A deletion shows there first.
    var latestCreationSnapshot: Snapshot? { forLocalForms(snapshot) }

    private func forLocalForms(_ shown: Snapshot?) -> Snapshot? {
        // Even a solo Stop can return the pass from before the request.
        if let last = localActionPass, shown?.starter == last.starter,
           let pass = shown?.pass, pass <= last.pass { return nil }
        guard !gridQuitting, !placing, !needsSetup, !showsLeave, background == .enabled,
              question == nil, routeSession == nil, !pairingWanted, pairingFlow == nil, snapshot?.owner?.pairingOpen != true,
              !settingsWanted, !mailBusy, settings.providers.sheet == nil, providerInFlight.isEmpty,
              !awaitingPower, localPowerRequests == 0,
              !installing, !reopening, !cancellingUpdate, !stepInFlight,
              updatingStep == nil, updateOperation == nil, !updateDamaged,
              gridPublication == nil || gridPublication === windowPublication else { return nil }
        return shown
    }

    package var newAssistantMenuAction: (@MainActor (() -> Void) -> Void)? {
        // With eight there is no room for another.
        guard (snapshot?.extras?.rows.count ?? 0) + 1 < AssistantGridSnapshot.capacity,
              let start = localEntry?.action() else { return nil }
        guard needsNewerBriglia else { return start }
        return { [weak self] show in
            show()
            guard let self, self.question == nil else { return }
            self.question = Questions.updateFirst(self.l)
        }
    }

    /// The same as it is pressed: when the status is only a moment too old, the page opens with the next one.
    package var newAssistantPress: (@MainActor (() -> Void) -> Void)? {
        guard (snapshot?.extras?.rows.count ?? 0) + 1 < AssistantGridSnapshot.capacity, localEntry?.onlyOld != nil else { return nil }
        let ready = newAssistantMenuAction
        return { [weak self] show in
            if let ready { ready(show) } else if let start = self?.newAssistantMenuAction { return start(show) }
            guard let entry = self?.localEntry, entry.tooOld else { return }
            show()
            entry.create { [weak self] in
                guard let start = self?.newAssistantMenuAction else { return false }
                start({})
                return true
            }
        }
    }

    /// Why "New assistant" is grey in the menu bar. nil: the state at the top of the menu says it.
    package var newAssistantHint: String? {
        guard newAssistantPress == nil else { return nil }
        if (snapshot?.extras?.rows.count ?? 0) + 1 >= AssistantGridSnapshot.capacity { return l("8 of 8 assistants", "8 assistenti su 8") }
        if question != nil || routeSession != nil || pairingFlow != nil || settings.providers.sheet != nil ||
            localEntry?.panel != nil || localEntry?.deletion != nil || localEntry?.picker != nil {
            return l("First finish what is open", "Prima completa ciò che è aperto")
        }
        return face.hint
    }

    /// A Briglia from before several assistants answers.
    var needsNewerBriglia: Bool {
        guard let owner = checkedSnapshot?.owner else { return false }
        return owner.runner == nil && owner.runnerAdvertised != true
    }

    /// Whether the one-assistant window shows the button at all: the last reading allows it. A Briglia that is too old
    /// for it says so when it is pressed. An old reading or an open form only disables it, so the window does not jump.
    var offersNewAssistant: Bool {
        guard localEntry != nil, let s = checkedSnapshot, s.owner?.runner != nil || needsNewerBriglia,
              let time = s.ownerObservedAt else { return false }
        return AssistantCreationHost.Primary(s, now: time) != nil
    }

    func newAssistantFooter(for input: AssistantGridInput) -> (() -> Void)? {
        let shown = input.snapshot.publication
        guard localEntry?.visible == true, let owner = windowPublication, owner.current, gridInput?.snapshot.publication === shown,
              let start = newAssistantPress else { return nil }
        return { [weak self, weak owner] in
            guard let self, self.localEntry?.visible == true, let owner, owner.current, self.windowPublication === owner,
                  self.gridInput?.snapshot.publication === shown else { return }
            start({})
        }
    }

    // The automatic display keeps its revision private. Its activity join only
    // projects a sample onto the raw rows for an exact ordered revision match.
    // This is a display precondition. Only the socket supplies a write basis.
    // Without a time, it says whether the last full answer still shows this list.
    func deletionRevision(for shown: AssistantGridSnapshot, now: Double? = nil) -> Int? {
        guard windowPublication?.current == true, let input = gridInput,
              input.snapshot.publication === shown.publication, shown.rows.count > 1,
              let s = localCreationSnapshot, let now = now ?? s.ownerObservedAt, let activity = s.displayActivity(at: now),
              input.snapshot.rows.allSatisfy({ $0.state == .unavailable }),
              input.projectingWindowActivity(from: s, now: now).snapshot.rows.contains(where: {
                  $0.state.observedAt != nil
              }) else { return nil }
        return activity.revision
    }

    func refreshAfterDeletion(of shown: AssistantGridSnapshot, primary: AssistantCreationHost.Primary,
                              now: @escaping @Sendable () -> Double) {
        guard let owner = windowPublication, owner.current, gridInput?.snapshot.publication === shown.publication,
              mainWindowVisible, !gridQuitting else { return }
        refreshAfterCreation { [weak self, weak owner] in
            guard let self, let owner, owner.current, self.windowPublication === owner,
                  let s = self.localCreationSnapshot, primary.matches(s, now: now()) else { return false }
            return self.gridInput?.snapshot.publication === shown.publication
        }
        refreshWindowDisplay(.focus)
    }

    /// The AI panel has closed. The list names each assistant's AI, so read it again.
    func refreshAfterPicker(of shown: AssistantGridSnapshot) {
        guard windowPublication?.current == true, gridInput?.snapshot.publication === shown.publication,
              mainWindowVisible, !gridQuitting else { return }
        refreshWindowDisplay(.focus)
    }

    func refreshAfterCreation(whileCurrent: @escaping @MainActor () -> Bool) {
        sendToStarter(.snapshot) { [weak self] reply, asked in
            guard let self, asked > self.shownAsk, whileCurrent(), reply?.code == "ok",
                  let next = reply?.snapshot else { return }
            self.take(next, asked: asked)
        }
    }

    #if DEBUG
    // No onboarding, recovery or file reads for the synthetic window.
    init(localCreationReply: @escaping AssistantCreationHost.Reply, now: @escaping @Sendable () -> Double,
         send: @escaping (HostRequest, @escaping (HostReply?) -> Void) -> Void) {
        live = false
        outside = AppOutside(send: send).inertWhereMissing()
        let support = URL(fileURLWithPath: "/synthetic", isDirectory: true)
        supportFolder = support
        onboardingFile = support.appendingPathComponent("onboarding", isDirectory: false)
        leaveFile = support.appendingPathComponent("leave", isDirectory: false)
        onboarding = Onboarding()
        lang = .en
        localEntry = AssistantLocalEntry(model: self, creation: .init(now: now, testing: localCreationReply), now: now)
        localEntry?.testingReply = localCreationReply
    }

    /// In a joint run: the window's pages, with Briglia's own connection.
    func opensPagesForTesting() { localEntry = AssistantLocalEntry(model: self, creation: AssistantLocalCreation()) }
    #endif

    private func permitsCompanionAction(_ action: Action) -> Bool {
        let current = face
        switch action {
        case .stop(let instance, true):
            // Both the busy question and channel removal can confirm a
            // primary stop. Neither can upgrade it to another instance.
            guard let instance, shownSnapshot?.owner?.instanceID == instance else { return false }
            return current.press == .askBusy(instance: instance) ||
                current.press == .stop(instance: instance, confirmed: false)
        case .turnOffAnyway:
            return current.banner?.action == action
        case .retry:
            return current.press == action || current.banner?.action == action ||
                current.banner?.secondary.contains { $0.1 == action } == true
        default:
            return current.press == action
        }
    }

    private var retryBasis: AssistantRetryBasis? {
        guard !placing, !needsSetup, !showsLeave, background == .enabled,
              question == nil, routeSession == nil, pairingFlow == nil, !awaitingPower,
              !installing, !reopening, !updateChecking, !cancellingUpdate, !stepInFlight,
              updatingStep == nil, updateOperation == nil, !updateDamaged else { return nil }
        return AssistantRetryBasis(snapshot, now: companionClock)
    }

    private func settleRetryNotice() {
        guard let notice = retryNotice, let current = CompanionTarget(snapshot),
              current.intent != nil, current.instance != nil, current.main != nil else { return }
        let parked = snapshot?.extras?.rows.contains {
            $0.profile == notice.worker.profileID && $0.generation == notice.worker.generation && $0.enabled && $0.state == "parked"
        } == true
        if current != notice.target || (snapshot?.extras?.state == .running && !parked) { retryNotice = nil }
    }

    static func retryMessage(_ state: Snapshot.ExtraRetry.State, lang: Lang) -> String? {
        let l = L(lang)
        switch state {
        case .checking, .delivered: return nil
        case .notSent:
            return l("The retry wasn’t sent. Try again when the button returns.",
                     "La richiesta non è stata inviata. Riprova quando ricompare il pulsante.")
        case .uncertain:
            return l("Briglia couldn’t confirm the retry. Check the assistant’s status.",
                     "Briglia non ha potuto confermare il nuovo tentativo. Controlla lo stato dell’assistente.")
        }
    }

    /// Bind when rendering the grid. The caller must independently verify a
    /// complete, main-first roster for the supplied pass and installation
    /// on both reads. Neither runner rows nor the updater's optional binary
    /// identity establish computer membership. No roster means no handler.
    public func assistantRetryHandler(installationID: String, revision: String,
                                      currentRoster: @escaping (Snapshot) -> AssistantGridSnapshot?) -> ((AssistantGridAction) -> Void)? {
        let epoch = retryEpoch
        guard let shown = retryBasis, let s = snapshot, !submittedRevisions.contains(revision),
              let grid = currentRoster(s), shown.matches(grid, installationID: installationID, revision: revision)
        else { return nil }
        return { [weak self] action in
            guard let self, case .retry(let id) = action, grid.allows(action),
                  id.installationID.utf8.elementsEqual(installationID.utf8),
                  self.retryEpoch == epoch, self.retryBasis == shown,
                  let s = self.snapshot, let current = currentRoster(s), current.allows(action),
                  current.rows.first?.id == grid.rows.first?.id,
                  shown.matches(current, installationID: installationID, revision: revision),
                  shown.extras.rows.contains(where: {
                      $0.profile == id.profileID && $0.generation == id.generation &&
                      $0.enabled && $0.state == "parked" && $0.canRetry
                  }) else { return }
            let request = HostRequest.retryExtra(profile: id.profileID, generation: id.generation, revision: revision)
            // The caller's roster lookup may itself publish a new snapshot.
            guard request.withinBounds, self.retryEpoch == epoch, self.retryBasis == shown,
                  self.submittedRevisions.insert(revision).inserted else { return }
            self.retryNotice = (shown.target, id, revision, .checking)
            self.request(request) { [weak self] reply in
                guard let self, self.retryNotice?.revision == revision, reply?.code != "recorded" else { return }
                self.retryNotice?.state = reply == nil ? .uncertain : .notSent
            }
        }
    }

    /// "Try again" in the automatic list. The list on screen is the roster.
    func windowRetry(for input: AssistantGridInput) -> ((AssistantGridAction) -> Void)? {
        let shown = input.snapshot
        guard let revision = snapshot?.extras?.revision else { return nil }
        return assistantRetryHandler(installationID: shown.installationID, revision: revision) { [weak self] _ in
            guard let grid = self?.assistantGridInput?.snapshot, grid.publication === shown.publication else { return nil }
            return grid
        }
    }

    private var canRecheckAccess: Bool { !placing && !needsSetup && !showsLeave }

    /// The others as last known: whether there are any, and which of them have no part in an On or Off.
    private var othersKnown = false
    private var apart: [String: AssistantGridSnapshot.State] = [:]
    private func noteOthers() {
        let rows = snapshot?.extras?.rows ?? []
        othersKnown = (snapshot?.owner?.runner ?? snapshot?.stored?.runner)?.hasExtras ?? (othersKnown || !rows.isEmpty)
        if !rows.isEmpty {
            apart = [:]
            for row in rows {
                apart[row.generation] = row.state == "elsewhere" ? .terminal : row.state == "parked" ? .failed : row.enabled ? nil : .off
            }
        }
        guard let s = checkedSnapshot else { return }
        if let at = s.ownerObservedAt, s.displayActivity(at: at) != nil { told = s }
        if gridInput != nil || closedGrid == nil {
            unevenSince = told.flatMap { gridInput?.isUneven(with: $0) } == true ? unevenSince ?? companionClock : nil
        }
        if let on = powerAsked(s) {
            turned = (on, companionClock + Double(WindowModel.waitBound), false)
        } else if s.extras != nil, let last = turned {
            // Refused or taken back: nothing is on its way. One status can still be from before the press.
            if last.done, s.desired == (last.on ? "stopped" : "running") { turned = nil }
            else {
                // Worked out first: `turning` reads `turned`, and Swift ends the app when that happens during the change.
                let done = turning == nil || powerShown(s) == .running
                turned?.done = done
            }
        }
    }

    /// Several assistants are on their way: on (true) or off (false). It only says what is shown.
    private var turning: Bool? {
        guard othersKnown, !showsLeave, checkedSnapshot?.waits != true else { return nil }
        guard let s = checkedSnapshot, s.extras != nil else {
            // Nothing could be read just now. What was going on a moment ago still is.
            guard let turned, !turned.done, companionClock < turned.until, background == .enabled, !needsNewerBriglia else { return nil }
            return turned.on
        }
        if let on = powerAsked(s) { return on }
        // Then each one has a while to say its own word. The runner is asked every ten seconds.
        guard let turned, companionClock < turned.until, s.pending == nil,
              s.desired == (turned.on ? "running" : "stopped") else { return nil }
        return (turned.on ? s.ownerIsOwnChild : [.stopping, .checking].contains(powerShown(s))) ? turned.on : nil
    }
    private var turned: (on: Bool, until: Double, done: Bool)?

    /// On or Off is under way, or was a moment ago.
    private var powerMoves: Bool {
        turning != nil || (othersKnown && turned.map { companionClock < $0.until } == true)
    }

    /// An On or Off that isn't done yet. The first one alone, after a crash or beside the others, isn't meant.
    private func powerAsked(_ s: Snapshot) -> Bool? {
        guard !CompanionPower.startsAgain(s), !CompanionPower.startsBeside(s) else { return nil }
        switch companionRequest ?? (awaitingPower ? submittedPowerPass?.request : nil) {
        case .start: return true
        case .stop, .stopAnyway: return false
        default: break
        }
        if let pending = s.pending { return ["start": true, "stop": false][pending.kind] }
        if s.desired == "stopped" { return s.view == "turning_off" ? false : nil }
        return s.desired == "running" && s.owner == nil && s.view == "starting" ? true : nil
    }

    private func powerShown(_ s: Snapshot) -> CompanionPower? {
        CompanionPower.resolve(s, enabled: background == .enabled, now: BreeObservation.shownAt(s.ownerObservedAt, now: companionClock))
    }

    private var gridInput: AssistantGridInput?
    /// Since when the list and the status don't fit together, because one was changed, added or deleted. For a while the
    /// tiles keep their words then.
    private var unevenSince: Double?
    /// The last status that said how each one is.
    private var told: Snapshot?
    /// When each one that is new in the list came into it.
    private var joined: [AssistantTarget: Double] = [:]

    private func accept(_ input: AssistantGridInput) {
        if let before = gridInput?.snapshot ?? closedGrid?.list {
            for row in input.snapshot.rows where !before.rows.contains(where: { $0.id == row.id }) { joined[row.id] = companionClock }
        }
        closedGrid = nil
        gridInput = input
        refreshChat()
    }

    /// The list and the status don't fit together just now, and one of them is read again. The tiles keep their words then,
    /// and a press on a gear waits.
    var isListUneven: Bool {
        guard BreeObservation.isShown(observedAt: unevenSince ?? companionClock, now: companionClock) else { return false }
        guard let gridInput else { return closedGrid != nil && unevenSince != nil }
        return told.map { gridInput.isUneven(with: $0) } == true
    }

    /// After one was added, no status says how they are until their runner is asked again, which can take 10 seconds. The
    /// last one that did counts until then, for as long as it is shown.
    private func projectingWords(_ list: AssistantGridInput, from status: Snapshot, now: Double) -> AssistantGridInput {
        let clock = companionClock
        let kept = BreeObservation.isShown(observedAt: unevenSince ?? clock, now: clock)
        var (source, time) = (status, now)
        if kept, status.extras?.state == .running, status.displayActivity(at: now) == nil, let told, let at = told.ownerObservedAt,
           BreeObservation.isShown(observedAt: at, now: clock), list.isUneven(with: told) { (source, time) = (told, at) }
        return list.projectingWindowActivity(from: source, now: time, newest: snapshot, kept: kept)
            .startingAtFirst { [joined] id in joined[id].map { clock - $0 < Double(WindowModel.waitBound) } == true }
    }
    public var assistantGridInput: AssistantGridInput? {
        guard let turning else { return readGrid }
        return readGrid?.turning(turning, first: snapshot?.owner == nil ? checkedSnapshot : snapshot, apart: apart, now: companionClock)
    }

    private var readGrid: AssistantGridInput? {
        // current checks the exact adoption and window eligibility. Keep the
        // accepted roster untouched so each poll stands on its own evidence.
        guard let publication = gridPublication, publication.current, let gridInput else { return reopenedGrid }
        if publication === windowPublication, question == nil, routeSession == nil, let s = startsBeside {
            return gridInput.projectingWindowStart(from: s)
        }
        guard let (status, now, power) = windowDisplaySource(for: publication) else { return gridInput }
        switch power {
        case .running:
            return status.waits && status.extras?.state != .leaving ? gridInput.projectingWindowWaiting(from: status, now: now, said: saidOfOthers ?? [:])
                : projectingWords(gridInput, from: status, now: now)
        case .off: return gridInput.projectingWindowDown(from: status, now: now)
        // "Can't check the other assistants. First is on.": its tile says so too.
        default:
            return status.extras?.state == .unavailable && CompanionPower.offPossible(status, enabled: background == .enabled, now: now)
                ? gridInput.projectingWindowFirst(from: status, now: now) : gridInput
        }
    }

    /// The first assistant's last word about each other one while something waits. It falls silent before the wait ends.
    private var saidOfOthers: [String: AssistantDisplayActivity.State]?
    private func noteSaidOfOthers(_ s: Snapshot?) {
        guard let s else { return }
        // Only an answer says that the wait is over.
        guard s.waits else { if s.owner != nil { saidOfOthers = nil }; return }
        var said = saidOfOthers ?? [:]
        for one in s.waitingActivity?.extras ?? [] where one.state != .unknown { said[one.generation] = one.state }
        saidOfOthers = said
    }

    /// An answer is missing while something waits: the list stays as last known until it has been read again, but
    /// not longer than until the window says that Briglia is not answering.
    private var silentUntil = 0.0
    private func keepSilentList() {
        guard let gridInput, let publication = windowPublication else { return }
        if powerMoves || startsBeside != nil {
            closedGrid = (publication.adoption, gridInput.snapshot, powerMoves)
            return
        }
        guard let s = snapshot else { return }
        guard s.owner == nil, let said = saidOfOthers else {
            // Another one was created: like in a reopened window, the list stays until the new one is read.
            if matchesGridAdoption(publication.adoption), windowHints?.main == gridInput.snapshot.rows.first?.id.generation {
                closedGrid = (publication.adoption, gridInput.snapshot, false)
                unevenSince = unevenSince ?? companionClock
                silentUntil = 0
            }
            return
        }
        let now = companionClock
        silentUntil = now + Double(WindowModel.waitBound)
        closedGrid = (publication.adoption, gridInput.projectingWindowWaiting(from: s, now: now, said: said).snapshot, false)
    }

    /// The first assistant is started while the others go on: the list stays however long that takes.
    private var startsBeside: Snapshot? { checkedSnapshot.flatMap { CompanionPower.startsBeside($0) ? $0 : nil } }

    /// The list of the window that was closed. The reopened one shows it as being checked until its own first read.
    /// `turned`: it had to be read again during an On or Off, and stays until that is done or failed.
    private var closedGrid: (adoption: Snapshot.AdoptionFacts, list: AssistantGridSnapshot, turned: Bool)?
    private var reopenedGrid: AssistantGridInput? { reopenedList ?? heldList }

    /// The last known list. One that is just being taken away still counts.
    private var keptGrid: (adoption: Snapshot.AdoptionFacts, list: AssistantGridSnapshot, turned: Bool)? {
        if let closedGrid { return closedGrid }
        guard powerMoves, let publication = windowPublication, let gridInput else { return nil }
        return (publication.adoption, gridInput.snapshot, true)
    }

    /// The rule for On and Off: whatever takes the list away, the last known one stays, with nothing on it to press.
    /// Only another installation, someone else who runs them or a deletion ends that.
    private var heldList: AssistantGridInput? {
        let s = snapshot
        guard powerMoves, showsGrid, let kept = keptGrid,
              s?.adoption.map({ kept.adoption.sameInstallation(as: $0) }) ?? (s?.adoptionAbsent != true),
              windowHints?.main.map({ $0 == kept.list.rows.first?.id.generation }) ?? true,
              s?.extras?.state != .foreign, s?.view != "supervised", s?.view != "another_owner", !needsNewerBriglia
        else { return nil }
        return kept.list.beingChecked { !isGone($0) }
    }

    private var reopenedList: AssistantGridInput? {
        if let closedGrid = keptGrid, mainWindowVisible, gridPublication === windowPublication,
           let s = snapshot, closedGrid.adoption.sameInstallation(as: s.adoption) {
            // Each one has its own word after On, also while the list is read again.
            if turning ?? closedGrid.turned, let (status, now, shown) = windowDisplaySource(for: windowPublication), shown == .running {
                return closedGrid.list.beingChecked { !isGone($0) }?
                    .projectingWindowActivity(from: status, now: now, newest: s, kept: true)
            }
            let list = closedGrid.list.beingChecked(asKnown: true) { !isGone($0) }
            let power = turning == nil && closedGrid.turned ? powerShown(s) : nil
            if power == .incomplete { return list }
            if power == .off { return list?.projectingWindowDown(from: s, now: companionClock) }
        }
        guard let closedGrid, gridPublication === windowPublication, let adoption = gridAdoption,
              GridDestination(executable: adoption.executable, dataRoot: adoption.dataRoot).matches(closedGrid.adoption)
        else { return nil }
        if let s = startsBeside, s.stored?.runner?.mainGeneration.map({ $0 == closedGrid.list.rows.first?.id.generation }) ?? true {
            return closedGrid.list.beingChecked(asKnown: true) { _ in true }?.projectingWindowStart(from: s)
        }
        if companionClock < silentUntil, snapshot?.desired == "running" { return closedGrid.list.beingChecked(asKnown: true) { _ in true } }
        guard let hints = windowHints, hints.main == nil || hints.main == closedGrid.list.rows.first?.id.generation,
              let extras = snapshot?.extras else { return nil }
        let listed = extras.state == .running || extras.state == .down
        let checking = closedGrid.list.beingChecked { id in
            !listed || hints.rows.contains(.init(profile: id.profileID, generation: id.generation))
        }
        // Only another list is being read. In a window that was closed, nothing is known yet.
        guard let list = checking, unevenSince != nil, let (status, now, power) = windowDisplaySource(for: windowPublication),
              power == .running, !status.waits else { return checking }
        return projectingWords(list, from: status, now: now)
    }

    private func windowDisplaySource(for publication: AssistantGridPublication?) -> (Snapshot, Double, CompanionPower)? {
        guard publication === windowPublication, question == nil, routeSession == nil,
              !awaitingPower, let shown = checkedSnapshot, shown.pending == nil || shown.waits else { return nil }
        // For the words only. What can be pressed on a tile goes by the real age.
        let now = BreeObservation.shownAt(shown.ownerObservedAt, now: companionClock)
        guard let power = CompanionPower.resolve(shown, enabled: background == .enabled, now: now) else { return nil }
        return (shown, now, power)
    }
    private var gridPublication: AssistantGridPublication?
    private var gridQuitting = false

    struct GridDestination {
        let executable: String
        let dataRoot: String

        func matches(_ adoption: Snapshot.AdoptionFacts) -> Bool {
            executable.utf8.elementsEqual(adoption.executable.utf8) &&
                dataRoot.utf8.elementsEqual(adoption.dataRoot.utf8)
        }
    }

    // Only the destination survives revocation.
    private var gridDestination: GridDestination?

    private var showsGrid: Bool {
        (mainWindowVisible || watchesChat) && !gridQuitting && !placing && !needsSetup && !showsLeave && background == .enabled
    }

    // Eligibility only. The updater's optional installation ID and the
    // runner's rows cannot identify or authorize the grid's membership.
    private var gridAdoption: Snapshot.AdoptionFacts? {
        guard showsGrid, let s = checkedSnapshot, s.recordsReadable, s.observed == true, !s.shuttingDown, s.adoptionAbsent != true,
              s.owner?.mode != "setup", s.owner?.admissionOpen != false,
              let adoption = s.adoption, !adoption.executable.isEmpty, !adoption.dataRoot.isEmpty else { return nil }
        return adoption
    }

    private func matchesGridAdoption(_ expected: Snapshot.AdoptionFacts) -> Bool {
        guard let adoption = gridAdoption, adoption == expected else { return false }
        return GridDestination(executable: expected.executable, dataRoot: expected.dataRoot).matches(adoption)
    }

    private func revalidateAssistantGrid() {
        localEntry?.revalidate()
        if let attempt = windowAttempt,
           !matchesGridAdoption(attempt.adoption) || !attempt.hints.stands(through: windowHints) {
            windowAttempt = nil
            keepSilentList()
            windowPublication?.revoke()
        }
        gridPublication?.revalidate()
        refreshChat()
    }

    // Runner observations can invalidate a display, never populate it.
    private struct WindowHints: Equatable {
        struct Row: Hashable {
            let profile: String
            let generation: String
        }
        let main: String?
        let rows: Set<Row>

        /// A pass that got no answer about the assistants, and names no other ones, changes nothing.
        func stands(through new: Self?) -> Bool {
            guard let new else { return false }
            return new == self || (new.main == nil && (new.rows.isEmpty || new.rows == rows))
        }
    }

    private var windowHints: WindowHints? {
        guard let s = checkedSnapshot, let a = s.adoption, a.hostedConsent, a.hostedEstablished,
              let extras = s.extras, extras.state != .foreign,
              !s.ownerOutdated, !s.leaseNotKnown, s.view != "supervised", s.view != "another_owner",
              (s.owner?.supervisor != true && s.stored?.supervisor != true) || extras.ownedSupervisor ||
                (extras.state == .checking && !extras.rows.isEmpty)
        else { return nil }
        if let owner = s.owner {
            guard s.ownerIsOwnChild, owner.ownerKind == "host" else { return nil }
        } else if s.leaseHeld { return nil }
        return WindowHints(main: s.owner?.runner?.mainGeneration ?? s.stored?.runner?.mainGeneration,
                           rows: Set(extras.rows.map { .init(profile: $0.profile, generation: $0.generation) }))
    }

    private var windowRead: (@MainActor (AssistantGridPublication, String) -> Task<Bool, Never>?)?
    private weak var windowPublication: AssistantGridPublication?
    private var deferredWindowInput: AssistantGridInput?
    // Remember even a rejected discovery. Only a new observation or focus, and
    // one repeat after a while, can spend another attempt. The worker outlives
    // a closed reservation.
    private var windowAttempt: (adoption: Snapshot.AdoptionFacts, hints: WindowHints, computer: String)?
    private var highestWindowRevisionAttempt = 0
    /// A read brought no list: when to read once more by itself, on the poll of the open window.
    private var windowReadAgainAt: Double?
    static let windowReadAgainAfter = 30.0
    private var windowWork: Task<Void, Never>?

    #if DEBUG
    func enableWindowDisplayForTesting(acquire: @escaping @Sendable () -> (any AssistantDisplayRead.Origin)?,
                                       capture: @escaping AssistantDisplayCapture.Capture) {
        guard !live, windowRead == nil else { return }
        windowRead = { $0.readDisplayForTesting(computer: $1, acquire: acquire, capture: capture) }
    }

    var windowWorkForTesting: Task<Void, Never>? { windowWork }
    #endif

    private enum WindowRefresh { case initial, observation, focus }

    private func refreshWindowDisplay(_ reason: WindowRefresh = .initial) {
        guard let read = windowRead, windowWork == nil, question == nil, routeSession == nil,
              gridPublication == nil || gridPublication === windowPublication else { return }
        var again = false
        if windowAttempt != nil, reason == .observation, gridInput == nil, let at = windowReadAgainAt {
            guard companionClock >= at else { return }
            again = true
        } else if windowAttempt != nil, reason != .focus {
            // Spend a hint once, even if the checked read fails or falls short.
            // A newer hint during a read must qualify again on a later poll.
            guard reason == .observation, let gridInput, let publication = gridPublication, publication.current,
                  let (status, now, power) = windowDisplaySource(for: publication), power == .running,
                  BreeObservation.isFresh(observedAt: status.ownerObservedAt, now: companionClock),
                  let revision = gridInput.newerWindowRevision(from: status, now: now),
                  revision > highestWindowRevisionAttempt else { return }
            highestWindowRevisionAttempt = revision
        }
        guard let owner = reserveWindowDisplay(), let computer = windowAttempt?.computer,
              let work = read(owner, computer) else { return }
        windowReadAgainAt = nil
        windowWork = Task { @MainActor [weak self, again] in
            _ = await work.value
            guard let self else { return }
            self.windowWork = nil
            // A replacement or reopened window may now need its first read.
            self.refreshWindowDisplay()
            if !again, self.windowWork == nil, self.windowAttempt != nil, self.gridInput == nil, self.deferredWindowInput == nil {
                self.windowReadAgainAt = self.companionClock + Self.windowReadAgainAfter
            }
            // Without an answer, nothing is said to be checked any longer.
            if self.mainWindowVisible, self.closedGrid != nil, self.startsBeside == nil, !self.powerMoves, self.windowWork == nil, self.deferredWindowInput == nil {
                self.closedGrid = nil
                self.objectWillChange.send()
            }
        }
    }

    func reserveWindowDisplay() -> AssistantGridPublication? {
        guard gridPublication == nil || gridPublication === windowPublication,
              let adoption = gridAdoption, let hints = windowHints,
              let owner = gridPublication ?? beginAssistantGrid(), owner.current else { return nil }
        let computer = windowAttempt?.computer ?? l("This Mac", "Questo Mac")
        windowPublication = owner
        windowAttempt = (adoption, hints, computer)
        return owner
    }

    private func resumeWindowDisplay() {
        guard let input = deferredWindowInput, question == nil, routeSession == nil,
              windowPublication?.current == true else { return }
        deferredWindowInput = nil
        accept(input)
    }

    /// The first reservation pins both paths. Even at that same destination
    /// a replacement or reacquisition needs a distinct publication.
    func beginAssistantGrid() -> AssistantGridPublication? {
        guard let adoption = gridAdoption, gridDestination?.matches(adoption) != false else { return nil }
        gridPublication?.revoke()
        // Revocation can synchronously notify observers.
        guard gridPublication == nil, matchesGridAdoption(adoption),
              gridDestination?.matches(adoption) != false else { return nil }
        if gridDestination == nil {
            gridDestination = GridDestination(executable: adoption.executable, dataRoot: adoption.dataRoot)
        }
        return reserveAssistantGrid(adoption)
    }

    private func reserveAssistantGrid(_ adoption: Snapshot.AdoptionFacts) -> AssistantGridPublication {
        let publication = AssistantGridPublication(model: self, adoption: adoption) { [weak self] owner, input in
            guard let self, self.gridPublication === owner else { return }
            guard let input else {
                // Every loss of the list comes through here. Off, for one, writes into the record that a read relies on,
                // which ends one that is under way. The list is kept and read again as soon as possible.
                if self.windowPublication === owner, self.gridInput != nil, self.powerMoves {
                    self.keepSilentList()
                    self.windowAttempt = nil
                }
                self.gridPublication = nil
                self.windowPublication = nil
                self.highestWindowRevisionAttempt = 0
                self.deferredWindowInput = nil
                self.gridInput = nil
                self.localEntry?.deletion?.revalidate()
                self.localEntry?.revalidatePicker()
                self.objectWillChange.send()
                return
            }
            // An observer can close, replace or publish synchronously. A
            // @Published setter would still store the superseded input.
            let previous = self.gridInput?.snapshot.publication
            self.objectWillChange.send()
            guard owner.current, self.gridInput?.snapshot.publication === previous else { return }
            if self.windowPublication === owner, self.question != nil || self.routeSession != nil {
                self.deferredWindowInput = input
            } else {
                self.accept(input)
                self.localEntry?.deletion?.revalidate()
                self.localEntry?.revalidatePicker()
            }
        }
        gridPublication = publication
        return publication
    }

    func acceptsAssistantGrid(_ publication: AssistantGridPublication) -> Bool {
        gridPublication === publication && matchesGridAdoption(publication.adoption)
    }

    deinit { gridPublication?.revoke() }

    /// Opening and gaining focus can happen together, before even the first starter snapshot.
    /// The next poll serves both access checks. Display can already have an eligible observation.
    public func mainWindow(visible: Bool) {
        if !visible {
            if watchesChat { chat.endRecording(); chat.clearNotes() }
            if !watchesChat, windowRead != nil, let publication = windowPublication, publication.current, let gridInput {
                closedGrid = (publication.adoption, gridInput.snapshot, false)
                unevenSince = nil
            }
            localEntry?.retire()
            deferredWindowInput = nil
            routeSession = nil
        }
        mainWindowVisible = visible
        accessCheckWanted = visible && canRecheckAccess
        if visible {
            othersAskedAt = nil
            localEntry?.windowChanged()
            refreshWindowDisplay()
        }
    }

    /// poll() already asks for a snapshot once a second. HostService calls
    /// Driver.noteAppContact(), keeping host_status on the same cadence.
    func breeObservation(unoccluded: Bool, at now: Double = Driver.monotonicSeconds()) -> BreeObservation {
        guard mainWindowVisible, unoccluded else { return .unavailable }
        if needsSetup { return .inactive }
        guard let s = shownSnapshot, s.recordsReadable else { return .unavailable }
        if s.view == "off" || (s.observed == true && s.owner?.mode == "setup") { return .inactive }
        guard !placing, !showsLeave, background == .enabled, s.observed == true, !s.shuttingDown,
              ["running", "another_owner", "waiting_idle", "supervised"].contains(s.view),
              s.pending?.kind != "stop", s.pending?.kind != "pairing", let activity = BreeActivity(s.owner)
        else { return .unavailable }
        // Never renew on XPC receipt.
        return BreeObservation.activity(activity).shown(observedAt: s.ownerObservedAt, now: now)
    }

    public func becameActive() {
        guard mainWindowVisible || returningFromAccess || (pendingAccessSave != nil && !checkingAccess) else { return }
        // Once back from Settings, only starting the check consumes this return.
        if returningFromAccess && canRecheckAccess { accessReturnQueued = true }
        returningFromAccess = false
        accessCheckWanted = canRecheckAccess
        othersAskedAt = nil
        // Returning from system authentication can restore key status. Keep
        // the sheet's publication, while ordinary revision checks continue.
        if localEntry?.deletion == nil && localEntry?.picker == nil { refreshWindowDisplay(.focus) }
    }

    /// A poll can see the rename even when flushing the directory failed. Keep the
    /// latest pass intact, but use the confirmed decision for both the banner and retry.
    private var snapshotWithConfirmedAccess: Snapshot? {
        guard let pendingAccessSave, var shown = shownSnapshot, pendingAccessSave.sameInstallation(as: shown.adoption),
              shown.adoption?.permissionsPassed == "full" else { return shownSnapshot }
        shown.adoption?.permissionsPassed = pendingAccessSave.permissionsPassed
        return shown
    }

    /// The app can check its own child or a stopped installation it manages. A Terminal
    /// owner, supervisor or unidentified lease holder has its own access.
    private var accessTarget: Snapshot.AdoptionFacts? {
        guard canRecheckAccess, background == .enabled, adoptionCounts,
              let s = snapshotWithConfirmedAccess, s.recordsReadable, s.observed == true, !s.shuttingDown,
              let a = s.adoption, a.hostedConsent, let saved = a.permissionsPassed,
              saved == "partial" || saved == "less" || saved == "full",
              s.view != "supervised", s.owner?.ownerKind != "supervised", s.owner?.supervisor != true, s.stored?.supervisor != true,
              s.ownerIsOwnChild || (s.owner == nil && !s.ownerOutdated && !s.leaseHeld && !s.leaseNotKnown)
        else { return nil }
        if s.extras != nil {
            let power = CompanionPower.resolve(s, enabled: true, now: companionClock)
            guard power == .off || power == .running else { return nil }
        }
        return a
    }

    private func checkAccessIfWanted() {
        guard accessCheckWanted || accessReturnQueued, !checkingAccess, now() >= nextAccessCheck, let target = accessTarget else { return }
        accessCheckWanted = false
        accessReturnQueued = false
        checkingAccess = true
        nextAccessCheck = now().addingTimeInterval(3)

        // The starter runs a fresh __probe child. Only its positive answer can change a decision.
        sendToStarter(.probeAccess) { [weak self] reply, _ in
            guard let self else { return }
            guard reply?.code == "ok", let report = reply?.probe, report.state != .couldNotCheck,
                  let current = self.accessTarget, target.sameInstallation(as: current) else {
                self.checkingAccess = false
                return
            }
            guard report.state == .full, current.permissionsPassed != "full" else {
                self.probe = report
                self.refreshSettings()
                self.checkingAccess = false
                return
            }
            // Mark it pending before sending, since a poll can overtake the save reply.
            self.pendingAccessSave = current
            self.sendToStarter(.setPermissionsFor("full", adoption: AdoptionDigest.of(target.executable))) { [weak self] saved, asked in
                guard let self else { return }
                defer { self.checkingAccess = false }
                guard saved?.code == "ok", let updated = saved?.snapshot, updated.adoption?.permissionsPassed == "full",
                      updated.adoption?.unconfirmedPromotionFrom == nil,
                      target.sameInstallation(as: updated.adoption), target.sameInstallation(as: self.accessTarget) else { return }
                self.pendingAccessSave = nil
                self.probe = report
                self.take(updated, asked: asked)
                // A newer pass may already be showing the saved record.
                if self.settings.access != report.state { self.refreshSettings() }
            }
        }
    }

    /// An operation the starter ended with a reason becomes the matching question, about that
    /// operation: its kind and its target, not whatever the window shows a moment later.
    private func reactToView() {
        guard question == nil, let o = snapshot?.outcome, o.id != handledOutcome else { return }
        // Setup asked for a move and has not heard the starter's reply yet: the outcome may be that move's.
        // It is kept for when the reply (or its absence) has said whose it is.
        if needsSetup, setupMoveAsked, o.kind == "move" { return }
        // The outcome of the move setup itself asked for is heard whenever it is seen (the Mac may have slept meanwhile).
        if needsSetup, let mine = setupMove, o.kind == "move", o.id == mine || mine == "?" { handledOutcome = o.id; setupOutcome(o); return }
        let now = Int(Date().timeIntervalSince1970)
        guard o.at >= appStarted - 1, now - o.at < 60 else { handledOutcome = o.id; return }
        handledOutcome = o.id
        if needsSetup { setupOutcome(o); return }
        present(view: o.view, detail: o.detail, kind: o.kind, instance: o.targetInstance)
    }

    /// During setup the screens say it themselves. A move that the starter recorded and Briglia then
    /// refused (a task had started) comes back to the move step with its choice, by the operation's id.
    private func setupOutcome(_ o: Snapshot.Outcome) {
        guard o.kind == "move", let mine = setupMove, o.id == mine || mine == "?" else { return }
        setupMove = nil
        switch o.view {
        case "busy_ask":
            setup = .move(busy: true, problem: nil)
        case "stale", "another_owner":
            afterEmail()                                        // what was shown is gone: decide again from what is there now
        case "supervised":
            setup = .move(busy: false, problem: "supervised")
        case "needs", "could_not_save", "not_known", "needs_attention":
            setup = .move(busy: false, problem: o.detail ?? o.view)
        default:
            if case .move = setup { finishScreen() }            // it went through
        }
    }

    private func present(view: String, detail: String?, kind: String, instance: String?, anyway: String? = nil) {
        guard !needsSetup || showsLeave else { return } // setup's own screens say it (a leave's are the main window's)
        if kind == "stop", ["busy_ask", "could_not_save", "no_answer", "supervised"].contains(view) {
            chat.turningOff(false)
        }
        switch (view, detail) {
        case ("needs", "channel"?): question = Questions.noChannel(l)
        case ("needs", "not_known"?): question = Questions.notKnown(l)
        case ("needs", "permissions"?): reopenSetup(); setup = permissionsScreen()
        case ("needs", "consent"?): question = Questions.firstStart(l)
        case ("busy_ask", _):
            // A Stop's busy question, during a leave, is the leave's Off asked: saved as asked before it is shown, so a
            // decline stays a decline (also when the question comes from a Stop the starter had already recorded).
            if kind == "stop" { guard leaveOffNoted() else { return }; question = busyQuestion(instance) }
            else if kind == "move", let instance { question = Questions.moveBusy(l, instance: instance) }
        case ("could_not_save", _):
            // A Stop is asked again only bound to what it was about: the pending operation ("Turn off anyway"),
            // or the Briglia the refused Stop named. Without either, nothing can be confirmed from here. During a leave,
            // this question is the leave's Off asked as well.
            if kind == "stop", anyway != nil || instance != nil {
                guard leaveOffNoted() else { return }
                question = Questions.couldNotSave(l, instance: instance, anyway: anyway)
            }
            else { question = Questions.notSaved(l, again: kind == "start" ? .start : nil) }
        case ("tool_folders", _):
            question = Questions.toolFolders(l)
        case ("no_answer", _):
            question = Questions.noAnswer(l)
        case ("supervised", _) where ["start", "stop", "move", "restart"].contains(kind):
            question = Questions.othersNotChecked(l)
        default: break
        }
    }

    /// A request whose refusal the user must see. A refusal of an operation that was recorded
    /// arrives with the snapshot (its outcome); one that never became an operation is presented here.
    private func ask(_ r: HostRequest, kind: String, instance: String?, anyway: String? = nil, done: (() -> Void)? = nil) {
        request(r) { [weak self] reply in
            if kind == "stop", reply?.code == "refused" || reply?.code == "error" {
                self?.chat.turningOff(false)
            }
            done?()
            guard let self, self.question == nil else { return }
            // No reply at all (the starter is not there, or the message was lost): that is said too.
            guard let reply else { return self.present(view: "no_answer", detail: nil, kind: kind, instance: instance) }
            if reply.code == "refused" || reply.code == "error", let view = reply.refusal {
                self.present(view: view, detail: reply.refusalDetail, kind: kind, instance: instance, anyway: anyway)
            }
        }
    }

    /// The consent is stored before the request it belongs to; a consent that could not be stored is said, and nothing follows.
    private func withConsent(kind: String, then: @escaping () -> Void) {
        request(.setConsent) { [weak self] reply in
            guard let self else { return }
            guard let reply else { return self.present(view: "no_answer", detail: nil, kind: kind, instance: nil) }
            guard reply.code == "ok" else { return self.present(view: reply.refusal ?? "could_not_save", detail: reply.refusalDetail, kind: kind, instance: nil) }
            then()
        }
    }

    /// A press on something shown from a status that is a moment too old. It counts once the next one is there.
    private(set) var waitingPress: Task<Void, Never>?
    /// Without a next status, the window itself says before this is over that it is checking.
    static let longestWait = 13.0
    private func onNextStatus(_ then: @escaping @MainActor (AppModel) -> Void) {
        waitingPress = Task { @MainActor [weak self] in
            for _ in 0..<Int(Self.longestWait * 10) {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self else { return }
                if self.snapshot?.extras != nil, !self.face.awaitsStatus, !self.face.asksByAge { return then(self) }
            }
        }
    }

    public func perform(_ action: Action) {
        waitingPress?.cancel()
        localEntry?.picker?.close()
        localEntry?.deletion?.close()
        if localEntry?.panel?.phase == .applied { localEntry?.panel?.close() }
        guard !placing || action == .openAgain else { return }
        if action.isPowerRequest {
            guard !awaitingPower else { return }
            if snapshot?.extras != nil {
                guard question == nil else { return }
                if face.awaitsStatus { return onNextStatus { $0.perform(action) } }
                if case .askBusy(let instance) = action, face.asksByAge, face.press == action {
                    // The next status says whether one works. Only then Off has to ask.
                    return onNextStatus {
                        let off = Action.stop(instance: instance, confirmed: false)
                        $0.perform($0.face.press == off ? off : action)
                    }
                }
                guard permitsCompanionAction(action) else {
                    // Since the button was drawn, one began to work or its status became too old. Off asks first then.
                    if case .stop(let instance, false) = action, face.press == .askBusy(instance: instance) { perform(face.press) }
                    return
                }
            }
        }
        switch action {
        case .none:
            break
        case .update(let command):
            settings(command.event)
        case .openAgain:
            if let copyToOpen, openingDeadline == nil { openInstalledApp(copyToOpen) }
        case .start:
            pressOn()
        case .stop(let instance, let confirmed):
            guard leaveOffNoted() else { return }
            sendStop(.stop(instance: instance, confirmed: confirmed), instance: instance)
        case .askBusy(let instance):
            guard leaveOffNoted() else { return }
            question = busyQuestion(instance)
        case .turnOffAnyway(let id):
            guard leaveOffNoted() else { return }
            sendStop(.stopAnyway(id: id), instance: nil, anyway: id)
        case .cancel(let id):
            if snapshot?.extras != nil {
                guard cancellingOperation != id, snapshot?.pending?.id == id,
                      snapshot?.pending?.cancelling == false else { return }
                cancellingOperation = id
                request(.cancel(id: id)) { [weak self] _ in
                    if self?.cancellingOperation == id { self?.cancellingOperation = nil }
                }
            } else {
                request(.cancel(id: id))
            }
        case .retry:
            request(.retry)
        case .setUpToolsAgain:
            retryTools()
        case .pair:
            // The pairing window (Beta B design §6): the view layer opens it.
            openPairing(.list)
        case .connectPhone:
            openPairing(.iphone)
        case .closePhoneOffer:
            onboarding.phoneOfferClosed = true
            save()
        case .chooseRoute:
            openRoutePicker()
        case .addProvider:
            // Settings › Providers, with the "Add a provider" sheet (plan §21.5).
            settings.pane = .providers
            settingsWanted = true
            loadProviders { [weak self] _ in
                guard let self, self.settings.providers.status?.canSave == true else { return }
                if self.settings.providers.sheet == nil { self.provider(.add) }
            }
        case .showDetails, .openFullSettings:
            action == .showDetails ? showLog() : openFullSettings()
        case .move(let instance):
            question = Questions.move(l, instance: instance)
        case .moveWhenIdle(let instance):
            withConsent(kind: "move") { [weak self] in self?.ask(.beginMove(instance: instance, whenIdle: true), kind: "move", instance: instance) }
        case .openLoginItems, .giveAccess, .openDocumentsSettings:
            // One table says which page each opens: the lab's script refuses by the same one.
            if let page = Outside.systemSettingsPage(of: action) {
                let opened = open(.link(page))
                if action == .giveAccess, opened, canRecheckAccess { returningFromAccess = true }
            }
        case .allowDocuments:
            askDocuments()
        case .keepAwake(let on):
            setKeepAwake(on)
        case .openSetup:
            reopenSetup()
        case .registerAgain:
            registerAgain()
        case .stopUsingApp:
            beginLeave()
        case .leaveTryAgain:
            leaveTryAgain()
        case .leaveCancel:
            cancelLeave()
        case .leaveCheckAgain:
            if leaveNotKnown { readLeave() } else if leave?.phase == .failed { moveLeave(to: .verifying) }
        case .showLeaveResult:
            showLeaveResult()
        case .leaveQuit:
            if finishLeave() { quitApp() }
        case .leaveSetUpAgain:
            if finishLeave() { lookForBriglia() }
        }
    }

    private func busyQuestion(_ instance: String?) -> Question {
        guard let s = snapshot, !s.firstIsAlone || s.work(at: companionClock) == .unknown else {
            var question = Questions.busy(l, instance: instance)
            question.character = face.character
            return question
        }
        let working = assistantGridInput?.snapshot.rows.filter { $0.state.observation.working } ?? []
        var question = Questions.busy(l, instance: instance, working: working.map(\.name), certain: s.work(at: companionClock) != .unknown)
        if working.count == 1 { question.character = working[0].character }
        return question
    }

    /// Every Stop request goes through here, so that a leave knows its Off is on its way.
    private func sendStop(_ r: HostRequest, instance: String?, anyway: String? = nil) {
        if leave?.phase == .stopping { leaveStopInFlight = true }
        chat.turningOff(true)
        ask(r, kind: "stop", instance: instance, anyway: anyway) { [weak self] in self?.leaveStopInFlight = false }
    }

    /// While a leave waits for Off, every Off asked (by the leave itself, or by the user's own press of the power
    /// button, a question's answer, Turn off anyway) is saved as asked before it is sent or its question shown: a
    /// declined question then stays declined, and only [Try again] asks again. Nothing is asked when that cannot be
    /// saved. Without a leave waiting for Off, nothing is noted.
    private func leaveOffNoted() -> Bool {
        guard var record = leave, record.phase == .stopping, !leaveNotKnown else { return true }
        if record.offAsked { return true }
        record.offAsked = true
        guard JSONFile.write(record, to: leaveFile) else { leaveNotSaved = true; refreshSettings(); return false }
        leave = record
        return true
    }

    // MARK: pairing from the app (Beta B design §6)

    /// The pairing window's screen while it is open; nil while it is closed.
    @Published public private(set) var pairingScreen: PairingScreen?
    /// Something asked for the pairing window (the view layer opens it, then sets this back).
    @Published public var pairingWanted = false {
        didSet { localEntry?.revalidate() }
    }
    /// The Settings window is to be opened (the view layer opens it).
    @Published public var settingsWanted = false {
        didSet { localEntry?.revalidate() }
    }
    @Published var routeSession: RouteSession? {
        didSet {
            localEntry?.revalidate()
            if routeSession != nil { gridPublication?.revalidate() }
            else { resumeWindowDisplay() }
        }
    }
    var routeRequestID: () -> String? = RouteRequestID.make
    var routeCancelIntent: ProviderRequest?
    private(set) var routeAdoptionGeneration = 0
    /// Provider requests whose outcome is being asked for right now, and those whose own `apply` is still running here
    /// (Beta B design §5.1, H11); a count of changes sent or settled, so that only a list read after them is fresh.
    var providerAsking: Set<String> = []
    var providerInFlight: Set<String> = [] {
        didSet { localEntry?.revalidate() }
    }
    /// Changes whose final outcome is known here (applied, cancelled, refused, …), whether or not the app's record of
    /// them could be updated: a later "still waiting" for one of them is older than that outcome and says nothing
    /// (B3a round 4, finding 1).
    var providerSettled: Set<String> = []
    /// Changes said as "could not confirm" whose record could not be tidied: asked about again only at a read the user
    /// begins (the pane opened, Read again), never by the read that follows that answer itself (B3a round 5: no loop).
    var providerUncertain: Set<String> = []
    var providerChanges = 0
    /// Reads of the providers, numbered as they begin; the highest whose answer was used (round 2, finding 1).
    var providerReadSeq = 0
    var providerReadApplied = 0
    /// The pairing window's flow ended at the user's choice: the view layer closes the window, then sets this back.
    @Published public var pairingDismissWanted = false
    private var pairingFlow: PairingFlow? {
        didSet { localEntry?.revalidate() }
    }

    /// What Briglia talks through, on the pairing window's first page (design §6.5), while the window is open.
    @Published public private(set) var channelsPage: ChannelsPage?
    /// The list and its removals: owned here, so that a removal under way outlives the window.
    private(set) lazy var channelDesk: ChannelDesk = {
        let desk = ChannelDesk(port: .init(
            snapshot: { [weak self] in self?.snapshot },
            phone: { [weak self] action, socket, then in
                guard let self else { return then(nil) }
                self.phone(action, on: socket, then: then)
            },
            apply: { [weak self] body, operation, then in
                guard let self else { return then(nil) }
                self.apply(body, operation: operation, then: then)
            },
            status: { [weak self] then in
                guard let self else { return then(nil) }
                self.apply([:], operation: "status", limit: 30, then: then)
            },
            discover: { [weak self] then in
                guard let self else { return then(nil) }
                self.apply([:], operation: "discover", limit: 15) { reply in
                    then(reply.flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap(Discovered.decode))
                }
            },
            cancel: { [weak self] id in self?.perform(.cancel(id: id)) },
            stop: { [weak self] instance, confirmed in self?.perform(.stop(instance: instance, confirmed: confirmed)) },
            start: { [weak self] in self?.perform(.start) },
            now: { Int(Date().timeIntervalSince1970) }))
        desk.changed = { [weak self, weak desk] in
            guard let self, let desk, self.channelsPage != nil else { return }
            self.channelsPage = ChannelsPage(list: desk.list, screen: desk.screen, busy: desk.busy)
        }
        return desk
    }()

    /// The pairing window, on its first page or already on one of the two ways. A pairing under way there stays.
    private func openPairing(_ start: PairingStart) {
        if let flow = pairingFlow { begin(start, in: flow) } else { pairingStart = start }
        pairingWanted = true
    }
    private var pairingStart = PairingStart.list

    private func begin(_ start: PairingStart, in flow: PairingFlow) {
        guard flow.screen == .choose, !channelDesk.busy else { return }
        switch start {
        case .list: break
        case .iphone: flow.handle(.iphone)
        case .telegram: flow.handle(.telegram)
        }
    }

    /// What the user does on the list.
    public func channel(_ event: ChannelEvent) {
        channelDesk.handle(event)
    }

    /// The pairing window opened: a new flow, from the choice.
    public func pairingOpened() {
        channelsPage = ChannelsPage(list: channelDesk.list, screen: channelDesk.screen, busy: channelDesk.busy)
        channelDesk.visible = true
        pairingFlow?.close()
        let flow = PairingFlow(port: .init(
            starter: { [weak self] r, then in
                guard let self else { return then(nil) }
                self.request(r) { then($0) }
            },
            phone: { [weak self] action, socket, then in
                guard let self else { return then(nil) }
                self.phone(action, on: socket, then: then)
            },
            snapshot: { [weak self] in self?.snapshot },
            now: { Int(Date().timeIntervalSince1970) },
            ledger: ledger,
            session: { [weak self] deliver, ended in self?.telegramSession(deliver, ended) },
            open: { [weak self] url in self?.open(.link(url)) }))
        flow.changed = { [weak self, weak flow] in
            guard let self, let flow, self.pairingFlow === flow else { return }
            self.pairingScreen = flow.screen
        }
        flow.finished = { [weak self, weak flow] in
            guard let self, let flow, self.pairingFlow === flow else { return }
            self.pairingDismissWanted = true
        }
        pairingFlow = flow
        pairingScreen = flow.screen
        // A Telegram pairing the starter keeps (not finished, or still handing over) is taken up where it is.
        flow.resumeStored()
        begin(pairingStart, in: flow)
        pairingStart = .list
        pairingScreen = flow.screen
    }

    /// The Telegram token as it is typed (the pairing window's field). It goes to the session's input when submitted and
    /// is cleared then, and when the window closes; it is never stored or logged.
    @Published public var telegramToken = ""

    private func telegramSession(_ deliver: @escaping @MainActor (TelegramPairMessage) -> Void,
                                 _ ended: @escaping @MainActor (Int32?) -> Void) -> TelegramSession? {
        if let made = outside.telegram { return made(deliver, ended) }
        guard let executable = snapshot?.adoption?.executable, Finder.pathProblem(executable, home: home) == nil else { return nil }
        reached.insert("cli")
        // The session's keeper is the starter's own program, in this app's bundle.
        let keeper = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/BrigliaHost").path
        return TelegramPairChild.start(keeper: keeper, executable: executable, environment: cliEnvironment(), queue: .main,
                                       deliver: { message in MainActor.assumeIsolated { deliver(message) } },
                                       ended: { code in MainActor.assumeIsolated { ended(code) } })
    }

    /// What this app issued for pairing that no window follows any more (codes, pairing starts): withdrawn and seen
    /// through, from the poll, for as long as the app runs (`PairingLedger`).
    private(set) lazy var ledger = PairingLedger(port: .init(
        starter: { [weak self] r, then in
            guard let self else { return then(nil) }
            self.request(r) { then($0) }
        },
        phone: { [weak self] action, socket, then in
            guard let self else { return then(nil) }
            self.phone(action, on: socket, then: then)
        },
        phoneNow: { [weak self] action, socket in self?.phoneNow(action, on: socket) },
        now: { Int(Date().timeIntervalSince1970) }))
    static let cancelRetryEvery = TimeInterval(PairingLedger.retryEvery)

    /// The pairing starts whose withdrawal no starter has confirmed yet (tests).
    var cancelsAwaitingConfirmation: Set<String> { Set(ledger.starts) }

    /// The app is ending (Quit, a logout): the pairing window's attempt ends, every code still owed is withdrawn before
    /// the app goes (each answer awaited, bounded), each pairing start's cancel goes once more, and a copied code is
    /// taken off the pasteboard if it is still there.
    func prepareToQuit() {
        if watchesChat { chat.flush() }
        gridQuitting = true
        revalidateAssistantGrid()
        retryRegistrationSave()
        guard !placing else { return }
        // A sign-in ends with the app (plan §21.5.2), by its owner: the app's own child gets a polite stop (it answers
        // "cancelled"); a running Briglia's attempt is cancelled with an answer awaited before the app exits (bounded).
        // One whose cancellation is not confirmed stays recorded, and is asked about at the next launch.
        quitSignIn()
        signInSession?.cancel()
        signInSession = nil
        channelDesk.quitting()
        pairingFlow?.close()
        pairingFlow = nil
        ledger.quitting()
        uncopyCode()
        // The app ends its own children when it quits (plan §21.7, B2b round 1, note 9): the tools child is asked to end;
        // the CLI finishes or undoes its pack work, and the tools, still owed, are asked for again at the next launch.
        toolsQuitting = true
        // A start under way is given a moment to hand over the child it may be making, which is then ended (round 3,
        // note); one that makes no child in that time makes none after the quit was seen.
        toolsLaunch?.end(waiting: 2)
        toolsChild?.end()
        toolsChild = nil
    }

    /// The pairing window closed: whatever it began is withdrawn.
    public func pairingClosed() {
        channelDesk.visible = false
        channelsPage = nil
        pairingFlow?.close()
        pairingFlow = nil
        pairingScreen = nil
        pairingDismissWanted = false
        telegramToken = ""
    }

    public func pairing(_ event: PairingEvent) {
        guard let flow = pairingFlow else { return }
        if event == .copyCode {
            if let code = flow.currentCode { copyCode(code) }
            return
        }
        if event == .tg(.submitToken) {
            // The token leaves the model here, for the session's input only.
            let token = telegramToken
            telegramToken = ""
            return flow.submitTelegramToken(token)
        }
        flow.handle(event)
    }

    /// A `phone` request to whatever answers on the socket. Only the app itself reaches it; any other model has a stand-in.
    private func phone(_ action: [String: Any], on socket: URL, then: @escaping ([String: Any]?) -> Void) {
        if let made = outside.phone { return made(action, socket, then) }
        reached.insert("briglia")
        var object = action
        object["type"] = "phone"
        let ref = "pair-\(UInt32.random(in: 0 ..< .max))"
        DispatchQueue.global().async {
            var answer: [String: Any]?
            if case .success(let reply) = AppSocket.request(object, on: socket, expecting: "phone_result", ref: ref, limit: 10) { answer = reply }
            DispatchQueue.main.async { then(answer) }
        }
    }

    /// The same request, answered before it returns: only as the app quits. Bounded, so quitting is never held up long.
    private func phoneNow(_ action: [String: Any], on socket: URL) -> [String: Any]? {
        if let made = outside.phoneNow { return made(action, socket) }
        reached.insert("briglia")
        var object = action
        object["type"] = "phone"
        if case .success(let reply) = AppSocket.request(object, on: socket, expecting: "phone_result",
                                                         ref: "quit-\(UInt32.random(in: 0 ..< .max))", limit: 1.5) { return reply }
        return nil
    }

    /// The pasteboard's count right after this app put a code on it: it is still the app's own copy while the count is
    /// unchanged.
    private var copiedCount: Int?

    /// The code as text, for an iPhone without a camera: marked concealed (clipboard history leaves it out), and taken
    /// off the pasteboard when it runs out or the app quits, if it is still what the pasteboard holds.
    private func copyCode(_ code: PairingCode) {
        if let made = outside.copy { return made(code.payload, code.expiresAt) }
        reached.insert("pasteboard")
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let board = NSPasteboard.general
        board.clearContents()
        board.declareTypes([.string, concealed], owner: nil)
        board.setString(code.payload, forType: .string)
        board.setString("", forType: concealed)
        let count = board.changeCount
        copiedCount = count
        let left = max(0, Double(code.expiresAt) - Date().timeIntervalSince1970)
        DispatchQueue.main.asyncAfter(deadline: .now() + left) { [weak self] in
            if NSPasteboard.general.changeCount == count { NSPasteboard.general.clearContents() }
            if self?.copiedCount == count { self?.copiedCount = nil }
        }
    }

    private func uncopyCode() {
        if let made = outside.uncopy { return made() }
        guard let count = copiedCount else { return }
        reached.insert("pasteboard")
        if NSPasteboard.general.changeCount == count { NSPasteboard.general.clearContents() }
        copiedCount = nil
    }

    // MARK: Stop using the app (Beta B design §7.1)

    /// Settings › Advanced: the question first, over the main window.
    func askStopUsingApp() {
        guard leave == nil, !leaveNotKnown, !needsSetup, snapshot?.adoption != nil else { return }
        question = Questions.stopUsingApp(l, others: hasOthers)
    }

    /// What the window shows of a leave.
    var leaveFace: LeaveFace? {
        if leaveNotKnown { return LeaveFace(phase: nil) }
        guard let leave else { return nil }
        var face = LeaveFace(phase: leave.phase, stuck: leaveStuck, waitingForStarter: leave.phase == .stopping && snapshot == nil,
                             cannotTell: leaveCannotTell, notSaved: leaveNotSaved, left: LeaveRules.describe(leave.left, l: l), others: leave.others)
        face.open = leave.open
        return face
    }

    private var hasOthers: Bool { snapshot?.extras?.rows.isEmpty == false }

    /// The Off this leave asked for ended without Off (a busy question cancelled, a refusal, a lost reply), or was
    /// asked before the app last quit: only [Try again] asks again.
    var leaveStuck: Bool {
        guard let leave, leave.phase == .stopping, leave.offAsked, !leaveStopInFlight, question == nil,
              snapshot?.pending?.kind != "stop" else { return false }
        return !(leaveSnapshotFresh && offSettled(for: leave))
    }

    private func offSettled(for leave: LeaveRecord) -> Bool {
        guard LeaveRules.offSettled(snapshot, leave: leave) else { return false }
        guard let s = snapshot, s.extras != nil else { return true }
        return CompanionPower.resolve(s, enabled: background == .enabled, now: companionClock) == .off
    }

    /// The Briglia the starter looked at is the leave's own installation (and the leave knows which one that is): the pass
    /// looked at it (`observed`), so its owner facts are that installation's, not an earlier one's.
    var leaveInstallationMatches: Bool {
        guard let leave, let s = snapshot, s.observed == true, let a = s.adoption else { return false }
        return LeaveRules.installation(a, is: leave)
    }

    /// Off cannot be asked or decided for this leave: its record does not say which installation it is for, or a pass
    /// since the leave looked at another one (or at none).
    var leaveCannotTell: Bool {
        guard let leave, leave.phase == .stopping else { return false }
        return leave.dataRoot == nil || (leaveSnapshotFresh && !leaveInstallationMatches)
    }

    /// The snapshot shown comes from a pass the starter began after the leave was recorded (or [Try again] was pressed):
    /// its number is higher than the passes its starter had begun when it answered a request sent after that moment.
    var leaveSnapshotFresh: Bool {
        guard let s = snapshot, let id = s.starter, let pass = s.pass, let begun = leaveBegun[id] else { return false }
        return pass > begun
    }

    /// From now on, Off is decided only on passes begun after a request sent from now on has been answered.
    private func leaveObserveAfresh() {
        leaveAsked = asked
        leaveBegun = [:]
        leaveSince = companionClock
        leaveLookStarted = nil
        othersAskedAt = nil
    }

    /// A reply to a request sent after the leave (or [Try again]) says how many passes its starter had begun: each of
    /// those may have looked before that moment.
    private func noteLeaveBaseline(_ s: Snapshot?, asked n: Int) {
        guard n > leaveAsked, let s, let id = s.starter, let begun = s.begun else { return }
        leaveBegun[id] = min(leaveBegun[id] ?? begun, begun)
    }

    private func readLeave() {
        switch JSONFile.read(LeaveRecord.self, at: leaveFile) {
        case .absent: leave = nil; leaveNotKnown = false
        case .value(let record): leave = record; leaveNotKnown = false; leaveSince = companionClock
        case .notKnown: leaveNotKnown = true
        }
        refreshSettings()
    }

    /// The confirmed press: recorded first, with the adopted Briglia's path, then Off, decided on what the starter
    /// observes from now on.
    private func beginLeave() {
        guard leave == nil, !leaveNotKnown, let adoption = snapshot?.adoption else { return }
        let now = Date()
        var record = LeaveRecord(phase: .stopping, started: now, phaseAt: now, executable: adoption.executable, dataRoot: adoption.dataRoot,
                                 others: hasOthers)
        for row in assistantGridInput?.snapshot.rows ?? [] { record.names[row.id.profileID] = row.name }
        guard JSONFile.write(record, to: leaveFile) else { question = Questions.leaveNotSaved(l); return }
        leave = record
        leaveNotSaved = false
        leaveObserveAfresh()
        refreshSettings()
        advanceLeave()
    }

    /// [Try again]: Off may be asked once more (saved first), on what the starter observes from now on.
    private func leaveTryAgain() {
        leaveNotSaved = false
        guard var record = leave else { return }
        if record.phase == .stopping, record.offAsked {
            record.offAsked = false
            guard JSONFile.write(record, to: leaveFile) else { leaveNotSaved = true; return }
            leave = record
        }
        leaveObserveAfresh()
        advanceLeave()
    }

    /// One step, when its time has come. Called on every poll, and after each answer.
    func advanceLeave() {
        guard var record = leave, !leaveNotKnown, !leaveNotSaved else { return }
        switch record.phase {
        case .stopping:
            // Nothing is decided on an observation from before the leave (or [Try again]): the starter is asked
            // afresh on every poll, and its next pass answers.
            guard leaveSnapshotFresh else { return }
            if offSettled(for: record) {
                // Since the last look, one may have been opened in a Terminal window of its own. A starter that has only
                // just begun knows nothing yet about the others. Looks that keep failing don't hold up the leave.
                let looked = snapshot?.extras.map { ($0.lookedAt ?? 0) >= leaveSince } ?? (!record.others || snapshot?.stored != nil)
                let started = leaveLookStarted ?? Date()
                leaveLookStarted = started
                guard looked || Date().timeIntervalSince(started) >= leaveVerifyBound else { return lookAtOthers(every: 5) }
                let open = openInTerminal
                return moveLeave(to: .unregistering, open: looked || !open.isEmpty ? open : ["?"])
            }
            // Off is asked for once, the normal way: saved as asked first, so that a quit app does not ask again by
            // itself. Not while a Stop is under way, or a question is open.
            guard !record.offAsked, !leaveStopInFlight, question == nil, snapshot?.pending?.kind != "stop" else { return }
            // Off is asked only of the leave's own installation: never of another one adopted meanwhile.
            guard leaveInstallationMatches else { return }
            // On a status that is a moment too old, the next poll decides whether to ask first.
            if snapshot?.isIdleButOld(at: companionClock) == true { return }
            guard leaveOffNoted() else { return }
            let owner = snapshot?.owner
            if let s = snapshot, s.work(at: companionClock) != .idle { question = busyQuestion(owner?.instanceID); return }
            sendStop(.stop(instance: owner?.instanceID, confirmed: false), instance: owner?.instanceID)
        case .unregistering:
            unregisterForLeave()
        case .verifying:
            verifyLeave()
        case .done, .failed:
            break
        }
    }

    /// The next phase is saved before it is acted on; a phase that cannot be saved stops the leave where it is.
    private func moveLeave(to phase: LeaveRecord.Phase, left: [String] = [], unregisterUnconfirmed: Bool? = nil,
                           open: [String]? = nil) {
        guard var record = leave else { return }
        record.phase = phase
        record.phaseAt = Date()
        record.left = left
        if let unregisterUnconfirmed { record.unregisterUnconfirmed = unregisterUnconfirmed }
        if let open { record.open = open }
        guard JSONFile.write(record, to: leaveFile) else { leaveNotSaved = true; return }
        leave = record
        refreshSettings()
        if (phase == .done || phase == .failed), question == nil { showLeaveResult() }
        advanceLeave()
    }

    /// Unregistering, bounded: an answer that does not come within the bound counts as unconfirmed, and verification
    /// looks at what is actually there.
    private func unregisterForLeave() {
        if let started = leaveUnregisterStarted {
            if Date().timeIntervalSince(started) >= leaveVerifyBound {
                leaveUnregisterStarted = nil
                moveLeave(to: .verifying, unregisterUnconfirmed: true)
            }
            return
        }
        let began = Date()
        leaveUnregisterStarted = began
        let done: (Bool) -> Void = { [weak self] ok in
            // An answer to an unregister already given up on changes nothing. One that comes before the next poll gives
            // up on it is a real answer, and is taken.
            guard let self, self.leaveUnregisterStarted == began else { return }
            self.leaveUnregisterStarted = nil
            // Whatever macOS answered, verification looks at what is actually there and names what is left.
            if self.leave?.phase == .unregistering { self.moveLeave(to: .verifying, unregisterUnconfirmed: !ok) }
        }
        unregister(done)
    }

    private func unregister(_ done: @escaping (Bool) -> Void) {
        if let made = outside.unregister { return made(done) }
        // Only the app itself reaches launchd.
        guard live else { return done(false) }
        reached.insert("launchd")
        agent.unregister { error in DispatchQueue.main.async { done(error == nil) } }
    }

    /// One look at a time, each bounded: a look that does not come back within the bound counts as "could not tell"
    /// for all three, and the leave says so with [Check again].
    private func verifyLeave() {
        guard let record = leave, record.phase == .verifying else { return }
        if let started = leaveVerifyStarted {
            if Date().timeIntervalSince(started) >= leaveVerifyBound {
                leaveVerifyStarted = nil
                moveLeave(to: .failed, left: ["label?", "starter?", "briglia?"] + (record.unregisterUnconfirmed ? ["unregister"] : []))
            }
            return
        }
        let began = Date()
        leaveVerifyStarted = began
        let checks = processChecks(record.executable)
        DispatchQueue.global().async { [weak self] in
            let label = checks.labelLoaded(), starter = checks.starterRunning(), briglia = checks.brigliaRunning()
            DispatchQueue.main.async { [weak self] in
                // A look already given up on changes nothing. One that comes before the next poll gives up on it is a
                // real answer, and is taken.
                guard let self, self.leaveVerifyStarted == began else { return }
                self.leaveVerifyStarted = nil
                guard let now = self.leave, now.phase == .verifying, now.phaseAt == record.phaseAt else { return }
                let left = LeaveRules.left(label: label, starter: starter, briglia: briglia)
                if left.isEmpty { self.moveLeave(to: .done) }
                else if Date().timeIntervalSince(now.phaseAt) >= self.leaveVerifyBound {
                    self.moveLeave(to: .failed, left: left + (now.unregisterUnconfirmed ? ["unregister"] : []))
                }
            }
        }
    }

    private func showLeaveResult() {
        guard let leave else { return }
        switch leave.phase {
        case .done: question = Questions.leaveDone(l, path: leave.executable, others: leave.others, open: leave.open)
        case .failed: question = Questions.leaveLeft(l, left: leave.left)
        default: break
        }
    }

    /// Only while Off is still being asked for: nothing has been unregistered yet.
    private func cancelLeave() {
        guard leave?.phase == .stopping else { return }
        guard removeLeaveFile() else { leaveNotSaved = true; return }
        leave = nil
        leaveNotSaved = false
        refreshSettings()
    }

    /// A finished leave is forgotten: first setup is due again (from adoption; the terms stay accepted), and only once
    /// that is saved does the record go. A step that fails keeps the leave on screen, with its actions, to try again;
    /// a launch that finds the record finishes it again.
    @discardableResult
    private func finishLeave() -> Bool {
        guard leave?.phase == .done || leave?.phase == .failed else { return false }
        let before = onboarding
        onboarding.setupCompleted = false
        onboarding.registrationRequested = false
        onboarding.providerSetupPending = nil
        guard save() else {
            onboarding = before
            leaveNotSaved = true
            if question == nil { question = Questions.leaveNotFinished(l) }
            return false
        }
        guard AppLeaveRecord.finish(at: leaveFile) else {
            leaveNotSaved = true
            if question == nil { question = Questions.leaveNotFinished(l) }
            return false
        }
        leave = nil
        installedForSetup = false
        resetProviderSetup()
        leaveNotSaved = false
        if onboarding.termsAccepted >= Onboarding.termsVersion { setup = .fullAccess(found: .looking, understood: false) }
        refreshSettings()
        return true
    }

    private func removeLeaveFile() -> Bool { unlink(leaveFile.path) == 0 || errno == ENOENT }

    /// [Register again] (§4.2): one registration by hand, then the status as macOS reports it. A user who turned
    /// the item off in System Settings sees `.requiresApproval` instead, and only ever "Open Login Items".
    func registerAgain() {
        refreshBackground()
        guard background == .notRegistered else { return }
        // Only the app itself (no stand-in for the background item) reaches launchd.
        if let register = outside.register { register() }
        else if live { reached.insert("launchd"); do { try agent.register() } catch { notice = "background item: \(error.localizedDescription)" } }
        refreshBackground()
        if background == .enabled || background == .requiresApproval { rememberRegistration() }
    }

    /// A nil answer is the secondary button, including [Quit].
    public func answer(_ action: Action?) {
        let asked = question
        let target = questionTarget
        question = nil
        guard let action else {
            if asked?.action == .openAgain { quitApp() }
            return
        }
        if action.isPowerRequest, snapshot?.extras != nil, face.awaitsStatus {
            return onNextStatus { $0.answered(action, asked: asked, target: target) }
        }
        answered(action, asked: asked, target: target)
    }

    private func answered(_ action: Action, asked: Question?, target: (target: CompanionTarget?, hadExtras: Bool)?) {
        if action.isPowerRequest, target?.hadExtras == true || snapshot?.extras != nil {
            guard snapshot?.extras != nil, asked?.action == action,
                  let original = target?.target, original == CompanionTarget(shownSnapshot),
                  !awaitingPower, permitsCompanionAction(action) else {
                // It was started anew while the question was open. The answer was about the one before, so Off is asked again.
                if case .stop = action, asked?.action == action, target?.target?.sameBriglia(as: CompanionTarget(shownSnapshot)) == true {
                    switch face.press {
                    case .stop, .askBusy: perform(face.press)
                    default: break
                    }
                }
                return
            }
        }
        switch action {
        case .start:
            // "Turn on": the consent, then the start itself.
            withConsent(kind: "start") { [weak self] in
                guard let self else { return }
                if target?.hadExtras == true || self.snapshot?.extras != nil {
                    guard self.snapshot?.extras != nil, let original = target?.target, original == CompanionTarget(self.shownSnapshot),
                          self.face.press == .start else { return }
                }
                self.start()
            }
        case .move(let instance):
            withConsent(kind: "move") { [weak self] in self?.ask(.beginMove(instance: instance, whenIdle: false), kind: "move", instance: instance) }
        default:
            _ = asked
            perform(action)
        }
    }

    /// A press of On (plan §21.2.3): until the install is established, the prompt comes first.
    private func pressOn() {
        if snapshot?.adoption?.hostedEstablished == true { return start() }
        question = Questions.firstStart(l)
    }

    private func start() { ask(.start, kind: "start", instance: nil) }

    // MARK: opening things

    /// A lab build refuses every opening (see `Outside`); a test may ask for the same refusal.
    private var refusesOpenings: Bool { Flavor.isLab || outside.lab }
    /// Told of every opening the model refused (a lab build's script writes it into its log).
    public var refusedOpening: ((Opening) -> Void)?

    /// Whether this opening is refused here; a refusal is reported.
    private func refuses(_ opening: Opening) -> Bool {
        guard Outside.mayOpen(opening, lab: refusesOpenings) else {
            refusedOpening?(opening)
            return true
        }
        return false
    }

    /// Everything the app opens outside itself: System Settings, the browser, Terminal, Finder.
    @discardableResult
    func open(_ opening: Opening, arguments: [String] = [], launched: ((Bool) -> Void)? = nil) -> Bool {
        #if DRIVER
        if CommandLine.arguments.contains("--lab-script") {
            if case .application = opening { VMRun.handoff() }
            refusedOpening?(opening)
            return false
        }
        #endif
        if refuses(opening) { return false }
        let configuration: NSWorkspace.OpenConfiguration?
        if case .application = opening {
            let launch = NSWorkspace.OpenConfiguration()
            launch.createsNewApplicationInstance = true
            launch.arguments = arguments
            configuration = launch
        } else { configuration = nil }
        if let made = outside.workspace {
            let opened = made(opening)
            if opened, let launched, let reply = outside.applicationReply, let configuration {
                let successor = outside.successor
                reply { success in
                    if success && configuration.createsNewApplicationInstance { successor?(configuration.arguments) }
                    launched(success)
                }
            } else { launched?(opened) }
            return opened
        }
        reached.insert("workspace")
        return Outside.bySystem(opening, configuration: configuration, launched: launched)
    }

    private func quitApp() {
        if let quit = outside.quit { quit() } else if live { reached.insert("quit"); NSApp.terminate(nil) }
    }

    func open(_ url: String) { if let u = URL(string: url) { open(.link(u)) } }

    /// The starter's log. A model made outside the app names one in its own private folder: nothing of the app's real
    /// support folder is looked at.
    var starterLog: URL { AppModel.starterLog(live: live, home: home, support: supportFolder) }

    /// One line in the same log, so that it can be found on somebody's own Mac. Fixed words only.
    func note(_ line: String) {
        if live { HostLog(file: starterLog).write("app: " + line) }
    }

    static func starterLog(live: Bool, home: URL, support: URL) -> URL {
        live ? HostPaths.standard(home: home).starterLog
             : support.appendingPathComponent("logs", isDirectory: true).appendingPathComponent("starter.log", isDirectory: false)
    }

    public func showLog() {
        open(.reveal(starterLog))
    }

    /// The browser menu: the running Briglia's own link, or `briglia menu` in a Terminal window when it is off.
    public func openFullSettings() {
        guard let adoption = snapshot?.adoption else { return }
        if snapshot?.owner != nil {
            let socket = DataRoot(adoption.dataRoot).socket
            let opened: (URL?) -> Void = { [weak self] link in
                guard let self else { return }
                if let link, self.open(.link(link)) { return }
                if self.question == nil { self.question = Questions.couldNotOpen(self.l) }
            }
            if let made = outside.menuLink { opened(made()); return }
            reached.insert("briglia")
            DispatchQueue.global().async {
                let link = MenuLink.ask(on: socket)
                DispatchQueue.main.async { opened(link) }
            }
            return
        }
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("Briglia settings.command")
        // A lab build writes no script either: run by Terminal, it would start the CLI outside the lab's own roots.
        if refuses(.terminal(script)) { return }
        let quoted = "'" + adoption.executable.replacingOccurrences(of: "'", with: "'\\''") + "'"
        // The page runs in Terminal, but Briglia runs in this app: this record says which files the app may open.
        let record = "'" + installPaths.adoption.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        try? "#!/bin/zsh\nexport BRIGLIA_MENU_APP_RECORD=\(record)\nexec \(quoted) menu\n".write(to: script, atomically: true, encoding: .utf8)
        chmod(script.path, 0o700)
        open(.terminal(script))
    }

    // MARK: settings that go through the CLI (`setup-api apply`, the secret on stdin only)

    func cliEnvironment() -> [String: String] {
        var env = ["HOME": home.path, "USER": NSUserName(), "LOGNAME": NSUserName(), "TMPDIR": NSTemporaryDirectory(),
                   "LANG": "en_US.UTF-8", "PATH": ToolFolders.systemFolders.joined(separator: ":"), "BRIGLIA_HOST": Flavor.hostContract]
        for (k, v) in Flavor.privateRoots(home: home) { env[k] = v }
        return env
    }

    /// The CLI's answer when a call was not started because its process was not the code the call is pinned to: nothing
    /// was sent (B3a round 3, finding 4).
    static let notThatCLI: [String: Any] = ["ok": false, "schema": 2,
                                            "error": ["code": "cli_changed", "message": "Briglia changed meanwhile; nothing was sent."]]

    /// Runs `setup-api apply` (or another `setup-api` operation) with the request on stdin. The answer is the parsed object, or nil.
    /// With a `pin`, the process is started suspended and its code (its CDHash, read from its image before it has run one
    /// instruction, and only when that image is the adopted file itself) is learned, or must be the pinned one; a process
    /// of other code is ended unrun and never sees the request: the answer is then `notThatCLI` (B3a round 3, finding 4;
    /// round 4, finding 2).
    func apply(_ body: [String: Any], operation: String = "apply", limit: Double = 60, pin: CodePin? = nil, selector: Bool = false,
               then: @escaping ([String: Any]?) -> Void) {
        // A launcher can pass the image check and hand the request on. Check the answer too when the learning
        // read promised it. A save may already have taken effect, so it cannot be called a refusal.
        let answered: ([String: Any]?) -> Void = { reply in
            // A lost save reply still needs the ordinary lookup by request id.
            guard let reply, let pin, pin.checkResponder else { return then(reply) }
            guard let code = CodePin.responder(in: reply), code == pin.cdhash else {
                if operation == "probe" { return then(Self.notThatCLI) }
                return then(["ok": false, "error": ["code": "uncertain"]])
            }
            then(reply)
        }
        if let made = outside.cli {
            if let pin, !pin.admits(outside.cliCode?() ?? nil) { return then(Self.notThatCLI) }
            return made(body, operation, answered)
        }
        reached.insert("cli")
        guard let executable = snapshot?.adoption?.executable, Finder.pathProblem(executable, home: home) == nil,
              let input = try? JSONSerialization.data(withJSONObject: body) else { return then(nil) }
        let strictReply = selector || body["route_picker"] != nil
        let env = cliEnvironment()
        DispatchQueue.global().async {
            var refused = false
            let result: (status: Int32, output: Data)?
            if let pin {
                result = Spawn.captureChecked(executable: executable, arguments: ["setup-api", operation], environment: env, input: input,
                                              limit: limit) { image in
                    // Only the code of the adopted file itself counts (round 4, finding 2), never a launcher's interpreter.
                    let admitted = pin.admits(Spawn.cdhash(of: image, runningFile: executable))
                    refused = !admitted
                    return admitted
                }
            } else {
                result = Spawn.capture(executable: executable, arguments: ["setup-api", operation], environment: env, input: input, limit: limit)
            }
            if refused { return DispatchQueue.main.async { then(Self.notThatCLI) } }
            let object = result.flatMap { RoutePicker.decodeReply($0.output, selector: strictReply) }
            DispatchQueue.main.async { answered(object) }
        }
    }

    /// One `setup-api` call answered before this returns, bounded by `limit`: only for the app's last moments (quitting).
    func applyNow(_ body: [String: Any], operation: String, limit: Double = 5) -> [String: Any]? {
        if let made = outside.cliNow { return made(body, operation) }
        reached.insert("cli")
        guard let executable = snapshot?.adoption?.executable, Finder.pathProblem(executable, home: home) == nil,
              let input = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        let result = Spawn.capture(executable: executable, arguments: ["setup-api", operation], environment: cliEnvironment(), input: input, limit: limit)
        return result.flatMap { (try? JSONSerialization.jsonObject(with: $0.output)) as? [String: Any] }
    }

    public func setKeepAwake(_ on: Bool) {
        guard !keepAwakeSaving else { return }
        let before = settings.keepAwake
        keepAwakeSaving = true
        settings.keepAwake = on
        // The switch shows what is being saved; power management and the last screen go by the confirmed choice only.
        keepAwakeProposed = on
        savingProblem = nil
        if case .permissions(var p) = setup { p.keepAwake = on; p.keepAwakeState = "checking"; p.problem = nil; setup = .permissions(p) }
        apply(["keep_awake": ["enabled": on]]) { [weak self] answer in
            guard let self else { return }
            self.keepAwakeSaving = false
            self.keepAwakeProposed = nil
            if answer?["ok"] as? Bool == true {
                // Saved: this is the confirmed choice now, also before the next snapshot repeats it. Without the
                // starter's snapshot there is no adopted Briglia to check against, and nothing is confirmed.
                if self.snapshot?.adoption != nil {
                    self.setupKeepAwake = on
                    self.keepAwakeConfirmedAt = Date()
                }
                self.updateSetupAssertion()
                self.request(.sessionEnded(id: "settings"))
            } else {
                // Not saved (also: nothing adopted yet). The switch goes back to what is stored, and the screen says so.
                self.settings.keepAwake = before
                self.savingProblem = "could_not_save"
                self.keepAwakeNotSavedUntil = Date().addingTimeInterval(10)
                self.settings.keepAwakeState = "not_saved"
            }
        }
    }

    /// The key is checked with the CLI's own AgentMail probe first: `apply` would save a key
    /// AgentMail refuses. `stillWanted` is asked after the check: an edit the user has left
    /// (Skip, Cancel, another pane, the window closed) saves nothing. From `committing` on, the
    /// save itself runs and can no longer be withdrawn. A first key is a change the running
    /// assistant takes at its next idle point; the CLI says which happened, and the window repeats it.
    private func saveAgentMail(key: String, stillWanted: @escaping () -> Bool, committing: @escaping () -> Void, then: @escaping (String) -> Void) {
        apply(["kind": "agentmail", "api_key": key], operation: "probe", limit: 45) { [weak self] probe in
            guard let self, let probe else { return then("failed") }
            guard probe["ok"] as? Bool == true else { return then(probe["reason_code"] as? String == "refused" ? "rejected" : "failed") }
            guard stillWanted() else { return then("cancelled") }
            committing()
            self.apply(["email_calendar": ["provider": "agentmail", "api_key": key, "install_cli": true], "accept_pending": true], limit: 600) { [weak self] answer in
                self?.request(.sessionEnded(id: "settings"))
                guard let answer, answer["ok"] as? Bool == true else { return then("failed") }
                // Two facts, both kept. The CLI checks the key once more as it saves: if AgentMail could not be
                // reached then, the key is saved all the same and the CLI says so. And a running assistant
                // may take the change only at its next idle point.
                let warnings = answer["warnings"] as? [String] ?? []
                let unchecked = warnings.contains(where: { $0.hasPrefix("agentmail: could not") })
                let pending = answer["state"] as? String == "pending"
                then(unchecked ? (pending ? "saved_unchecked_idle" : "saved_unchecked") : (pending ? "saved_idle" : "saved_now"))
            }
        }
    }

    // MARK: the Settings window

    private func refreshSettings() {
        settings.name = name
        settings.channels = ChannelDesk.make(snapshot, phoneList: nil)
        settings.update = settingsUpdate
        settings.updateChecking = updateChecking
        settings.updateInstalling = installing
        settings.updateReopening = reopening
        settings.updateCouldNotCheck = updateCheckFailed && !engineNotCheckedYet
        settings.updateUpToDate = updateUpToDate
        settings.updateEngineOnly = engineOnlyAction
        let offered = updateOffered()
        settings.updateOffered = offered?.version
        settings.updateDigest = offered?.digest
        settings.updateSelection = updateSelection
        settings.updateMessage = updateMessage
        settings.unified = unifiedUpdate
        let updates = updateRoute.asksEngine ? snapshot?.updates : nil
        settings.engineCheckedAt = updates?.cli?.checkedAt.map { Date(timeIntervalSince1970: Double($0)) }
        let settled = updates?.explicitlyIdle == true ? snapshot?.settledUpdate : nil
        settings.needsNewerHost = UnifiedUpdate.needsNewerHost(updates, sequence: snapshot?.owner?.sequence,
                                                              settled: settled?.settledRecently(at: unifiedUpdate.now) == true ? settled : nil)
        let installed = snapshot?.ownerIsOwnChild == true ? snapshot?.owner?.version : nil
        settings.version = [installed, snapshot?.adoption?.cliVersion].compactMap { $0 }.first(where: UpdateProducts.isVersion)
        settings.leaving = leaveNotKnown ? "not_known" : leave?.phase.rawValue
        settings.canLeave = leave == nil && !leaveNotKnown && snapshot?.adoption != nil
        settings.others = leave?.others ?? hasOthers
        settings.stillOpen = leave?.open ?? []
        guard let s = snapshot else { return }
        let owner = s.owner
        settings.laptop = laptop
        if keepAwakeSaving {
            // The switch shows the choice being saved until the CLI has answered.
        } else if let owner {
            let wanted = owner.keepAwakeWanted
            if let wanted { settings.keepAwake = wanted }
            settings.keepAwakeState = wanted == nil ? "could_not_check" : wanted == false ? "off" : (owner.keepAwakeConfirmed == "yes" && owner.keepAwakeHeld ? "working"
                : (owner.keepAwakeConfirmed == "no" ? "failed" : "could_not_check"))
        } else if let saved = s.stored?.keepAwake {
            settings.keepAwake = saved
            settings.keepAwakeState = saved ? "starts_when_on" : "off"
        }
        if Date() < keepAwakeNotSavedUntil { settings.keepAwakeState = "not_saved" }
        let email = owner?.email ?? s.stored?.email
        if !settings.agentMail.editing {
            settings.agentMail.known = email != nil
            settings.agentMail.last4 = email?.last4
            settings.agentMail.inbox = email?.inbox
        }
        settings.agentMail.assistantOn = owner != nil
        settings.background = background
        settings.toolFolders = s.toolFolders
        settings.toolFoldersChanged = s.toolFoldersChanged
        settings.canRestart = s.ownerIsOwnChild
        if let probe { settings.access = probe.state; settings.unavailable = probe.unavailable }
        settings.documents = documentsShown
    }

    public func settings(_ event: SettingsEvent) {
        localEntry?.picker?.close()
        localEntry?.deletion?.close()
        guard !placing else { return }
        switch event {
        case .checkForUpdates:
            checkForUpdates(explicit: true)
        case .cancelUpdate(let id):
            cancelUpdate(id: id)
        case .installUpdate(let digest, let selection):
            installUpdate(digest, displayed: selection)
        case .pane(let pane):
            if pane != .keys { leaveAgentMailEdit() }
            settings.pane = pane
            if pane == .providers { loadProviders() }
            if pane == .permissions {
                request(.probeAccess) { [weak self] r in self?.probe = r?.probe; self?.refreshSettings() }
                refreshDocuments()
            }
        case .closed:
            leaveAgentMailEdit()
            guard !inProviderSetup else { return }
            // A sign-in on the sheet is cancelled by its owner as the window goes (plan §21.5.2), also while it starts or
            // finishes (B3b round 2, note): only a provider save in flight keeps the sheet, to show its outcome.
            if let sheet = settings.providers.sheet {
                let signingIn = sheet.signIn.attempt != 0 && ["starting", "waiting", "finishing", "cancelling"].contains(sheet.signIn.phase ?? "")
                let saving = ["checking", "saving", "looking"].contains(sheet.status ?? "")
                if signingIn || !saving { abandonSignIn() }
                if !saving { settings.providers.sheet = nil }
            }
        case .channels(let start):
            openPairing(start)
        case .provider(let event):
            if !inProviderSetup { provider(event) }
        case .opened:
            // The Settings window came back: what the providers pane shows is read again, and no change is offered on
            // the list it still shows until that read answers (round 2, finding 1).
            if settings.pane == .providers { loadProviders() }
        case .keepAwake(let on): setKeepAwake(on)
        case .language(let code): lang = code; onboarding.language = code.rawValue; save()
        case .agentMailEdit:
            guard !mailBusy else { return }
            mailEdit += 1
            settings.agentMail.editing = true; settings.agentMail.key = ""; settings.agentMail.status = nil
        case .agentMailKey(let key):
            guard !mailBusy else { return }
            settings.agentMail.key = String(key.prefix(200))
        case .agentMailCancel:
            leaveAgentMailEdit()
        case .agentMailSave:
            guard settings.agentMail.editing, settings.agentMail.status != "checking", !mailBusy else { return }
            let key = settings.agentMail.key
            let edit = mailEdit
            settings.agentMail.status = "checking"
            saveAgentMail(key: key,
                          stillWanted: { [weak self] in self?.mailEdit == edit && self?.settings.agentMail.editing == true },
                          committing: { [weak self] in self?.settings.agentMail.status = "saving" }) { [weak self] status in
                guard let self else { return }
                let left = self.mailLeftWhileSaving
                self.mailLeftWhileSaving = false
                if status.hasPrefix("saved") {
                    // The save ran: it is said, whatever the user looks at now.
                    self.mailEdit += 1
                    self.settings.agentMail.editing = false; self.settings.agentMail.key = ""; self.settings.agentMail.status = status
                } else if left {
                    // The pane or the window was left while the save ran, and it failed: the key does not stay behind.
                    self.mailEdit += 1
                    self.settings.agentMail.editing = false; self.settings.agentMail.key = ""; self.settings.agentMail.status = status
                } else if self.mailEdit == edit, status != "cancelled" {
                    self.settings.agentMail.status = status
                }
            }
        case .agentMailRemove:
            guard !mailBusy, !settings.agentMail.editing else { return }
            settings.agentMail.status = "removing"
            apply(["email_calendar": ["provider": "none", "remove_credentials": true], "accept_pending": true]) { [weak self] answer in
                // A running assistant may take the removal only at its next idle point: then the old inbox is still in use, and that is what is said.
                let ok = answer?["ok"] as? Bool == true
                self?.settings.agentMail.status = !ok ? "failed" : (answer?["state"] as? String == "pending" ? "removed_idle" : "removed")
                self?.request(.sessionEnded(id: "settings"))
            }
        case .openAgentMail: open("https://agentmail.to")
        case .openPrivacySettings: perform(.giveAccess)
        case .openLoginItems: perform(.openLoginItems)
        case .allowDocuments: perform(.allowDocuments)
        case .openDocumentsSettings: perform(.openDocumentsSettings)
        case .readShell:
            request(.readShellPath) { [weak self] r in
                // "Read" is said only when the reading was stored.
                self?.settings.shellResult = r?.code == "ok" ? (r?.shellResult ?? "failed") : (r?.refusal == "could_not_save" ? "not_saved" : "failed")
            }
        case .restart:
            if let instance = snapshot?.owner?.instanceID { request(.beginRestart(instance: instance, whenIdle: true)) }
        case .openFullSettings: openFullSettings()
        case .showLog: showLog()
        case .stopUsingApp: askStopUsingApp()
        }
    }

    /// The save itself runs (or a removal): it can no longer be withdrawn, and nothing else is begun meanwhile.
    var mailBusy: Bool { settings.agentMail.status == "saving" || settings.agentMail.status == "removing" }

    /// Cancel, another pane, the window closed: an unsubmitted key does not stay in the model, and a
    /// check still under way saves nothing when it returns.
    private func leaveAgentMailEdit() {
        guard !mailBusy else {
            if settings.agentMail.status == "saving" { mailLeftWhileSaving = true }
            return
        }
        mailEdit += 1
        if settings.agentMail.editing || !settings.agentMail.key.isEmpty {
            settings.agentMail.editing = false; settings.agentMail.key = ""; settings.agentMail.status = nil
        }
    }

    // MARK: setup

    // Install identity only decides whether to retain the pending install record.
    private var installedForSetup = false
    private var setupBinary: String { CLIPaths.binFolder(home: home).appendingPathComponent(CLIPaths.binaryName).path }

    nonisolated private static func matchesSetupInstall(_ path: String, paths: HostPaths, home: URL,
                                                        identify: (String) -> ItemIdentity.Look) -> Bool {
        guard let journal = InstallJournalFile.read(paths, home: home).value,
              journal.schema == InstallJournal.currentSchema, journal.phase == .complete, journal.abandoned == nil,
              let placed = journal.entries?.first(where: { $0.path == CLIPaths.binaryName })?.identity else { return false }
        return identify(path) == .item(placed)
    }

    enum ProviderSteps: Int { case skipped = 0, chooser = 1, keyAndChooser = 2 }
    // Only pages actually offered as steps belong to the route. An unknown
    // result can borrow the key page for Try again without adding either step.
    var providerStepsUsed = ProviderSteps.skipped
    var providerSetupDeferred = false
    /// The first assistant's page as it was left; nil until it is shown. Only a new installation is asked.
    private var assistantPage: SetupScreen.Assistant?
    private var assistantStep: Int { assistantPage != nil || settings.providers.status?.assistantNew == true ? 1 : 0 }
    private(set) var providerCheck = 0
    var providerEvidence = ProviderEvidence()
    struct ProviderDecision {
        let target: Snapshot.AdoptionFacts
        let retrying: SetupScreen.ProviderStep?
        let resume: ((AppModel) -> Void)?
    }
    var providerDecision: ProviderDecision?

    private func resetProviderSetup() {
        providerCheck += 1
        providerDecision = nil
        providerStepsUsed = .skipped
        providerSetupDeferred = false
        assistantPage = nil
    }

    public var setupSteps: Int {
        let steps = 5 + assistantStep
        // Keep the key page's progress indicator while a first check is unknown.
        if setup == .provider(.key), providerStepsUsed == .skipped { return steps + ProviderSteps.keyAndChooser.rawValue }
        return steps + providerStepsUsed.rawValue
    }
    public var setupStep: Int {
        switch setup {
        case .welcome: return 0
        case .fullAccess, .reinstall, .installing: return 1
        case .permissions, .checkingProviders: return 2
        case .provider(.key), .provider(.skipWarning): return 3
        case .provider: return setupSteps - 3 - assistantStep
        case .assistant: return setupSteps - 3
        case .email, .move: return setupSteps - 2
        case .done: return setupSteps - 1
        }
    }

    /// D1: files only, then `briglia --version`, which writes nothing and probes no tool.
    private func copyText(_ text: String) {
        if let made = outside.copyText { return made(text) }
        reached.insert("pasteboard")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The install the evidence of §18 N2 was taken for: the only one adopted after interference (B2a round 2, finding 2).
    var verifiedCLI: InstalledFingerprint?
    /// The number of the latest install run (Beta B design §2.4): a step or ending of an earlier run changes nothing.
    var installRun = 0
    /// The tools' child this app started (ended at a normal quit; plan §21.7, B2b round 1, note 9), and the start under
    /// way, whose child a quit ends even before the window knows it (round 2, note).
    private var toolsChild: SetupChildHandle?
    private var toolsLaunch: ToolsLaunch?
    private var toolsQuitting = false
    /// The look at the warning's file for owed tools, at most every 5 s in the app itself.
    private var toolsRecoveryCheckedAt = Date.distantPast
    /// The install D1 found and the consent shows (its bundle-check runs after the consent).
    private var foundCLI: String?
    /// The tools' start is under way, its waits for a writer included: the next screen waits for its decision.
    private(set) var toolsStarting = false
    private var toolsTries = 0
    private var toolsRecoveryLooked = false
    private var freeSpaceLooking = false
    /// A save of the current acceptance succeeded in this launch (see `warningLasting`).
    private var acceptanceLasting = false
    /// The app looks at most every 5 s (the system's figure counts purgeable space, which takes a moment to compute).
    private var freeSpaceLookedAt = Date.distantPast
    /// The setup tools asked for after the install (nil: not asked): `starting`; `waiting` (another install holds the
    /// placement lock); `running`; `ready`; `failed` (marked, a tool failed; or no answer); `marker_failed` (the CLI could
    /// not record the setup layer as wanted); `not_started`; `handed_over` (a later launch found the install changed);
    /// `installing` (the running Briglia goes on with them).
    @Published var toolsSetup: String?

    /// A tool could not be installed, now or before this launch.
    var toolsMissing: Bool { toolsSetup == "failed" || (toolsSetup == nil && onboarding.toolsFailed == true) }
    var toolsLoading: Bool { ["starting", "waiting", "running", "installing"].contains(toolsSetup) }

    private func noteToolsFailed(_ failed: Bool) {
        guard (onboarding.toolsFailed == true) != failed else { return }
        onboarding.toolsFailed = failed ? true : nil
        save()
    }

    /// The starter's adoption counts for setup only when, after interference, it is the install the evidence was taken
    /// for: adopted by this app's own request in the current attempt, and the starter's record names that very path (B2a
    /// round 3, finding 4). Without evidence, any adoption counts, as before.
    var adoptionCounts: Bool {
        guard let adoption = snapshot?.adoption else { return false }
        guard let bound = verifiedCLI else { return true }
        return adoptedPath == bound.binary && adoption.executable == bound.binary
    }

    /// Every adoption attempt still on its way is given up (its answers do nothing).
    private func newAdoptAttempt() {
        adoptGeneration += 1
        resetProviderSetup()
        adopting = false
        adoptedPath = nil
    }

    /// The temporary folder by its real path (`/var` is a link to `/private/var`).
    static func realTemporaryDirectory() -> URL {
        let tmp = FileManager.default.temporaryDirectory
        guard let real = realpath(tmp.path, nil) else { return tmp }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real), isDirectory: true)
    }

    /// Where the app's own install of the CLI keeps its journal: the app's real support folder only for the app itself.
    var installPaths: HostPaths { live ? HostPaths.standard(home: home) : HostPaths(support: supportFolder.appendingPathComponent("host")) }

    private func cliDiscovery() -> () -> [Finder.Candidate] {
        let home = self.home
        let places = Finder.fixedPlaces(home: home)
        let env = cliEnvironment()
        let find = outside.findBriglia ?? { minimum in
            Finder.find(places: places, home: home, minimumVersion: minimum, environment: env)
        }
        return { find(CLIRelease.minimumVersion) }
    }

    /// [Check again] on the reinstall screen (§3.5): Beta A's discovery again; a healthy install goes on to its adoption.
    /// After interference in the app's own install (this screen's reason, or its journal abandoned), only with the
    /// evidence of one release: the binary and every bundle file are, file by file, the authenticated archive of the
    /// version it reports (§18 N2). Otherwise the screen stays, with what differs in its details.
    private func checkReinstalled() {
        guard case .reinstall(let shown) = setup else { return }
        let find = cliDiscovery()
        let home = self.home
        let paths = installPaths
        let byReason = shown.reason == .interference
        let verify = outside.verifyInstall ?? { candidate in
            await CLIInstaller.production(paths: paths, home: home).evidence(binary: candidate.path, version: candidate.version ?? "")
        }
        verifiedCLI = nil
        newAdoptAttempt()
        Task.detached {
            // The journal is read here, off the window's thread, and never waits on anything but a plain file (B2a round 2,
            // finding 7).
            let needsEvidence = byReason || CLIInstaller.needsEvidence(paths, home: home)
            let found = find()
            let good = found.first(where: { $0.rejected == nil && !$0.tooOld })
            var evidence: InstalledEvidence?
            if let good, needsEvidence { evidence = await verify(good) }
            // A binary that does not answer is still broken (§3.5); its bundle-check, when it answers, waits for the
            // second consent (B2b round 2, note).
            let broken = needsEvidence ? nil : Self.brokenAfterD1(found)
            await MainActor.run {
                guard case .reinstall(var r) = self.setup, r.checking else { return }
                if let broken {
                    r.checking = false; r.stillBroken = true; r.details = broken; self.setup = .reinstall(r)
                    return
                }
                self.foundCLI = good?.path
                switch (good, evidence) {
                case (.some(let g), .none):
                    self.setup = .fullAccess(found: .installed(version: g.version ?? ""), understood: false)
                case (.some(let g), .some(.oneRelease(_, let fingerprint))):
                    // Adopted later only as exactly this install (B2a round 2, finding 2).
                    self.verifiedCLI = fingerprint
                    self.setup = .fullAccess(found: .installed(version: g.version ?? ""), understood: false)
                case (_, .some(.differs(let what))):
                    r.checking = false; r.stillBroken = true; r.details = what; self.setup = .reinstall(r)
                case (_, .some(.notKnown(let why))):
                    r.checking = false; r.stillBroken = true; r.details = [why]; self.setup = .reinstall(r)
                default:
                    r.checking = false; r.stillBroken = true; self.setup = .reinstall(r)
                }
            }
        }
    }

    /// The broken state of §3.5 that D1 itself tells (B2b round 1, note 5): with none to take and none too old, a binary
    /// that does not answer `--version` at all. nil: not broken this way (the details otherwise).
    nonisolated static func brokenAfterD1(_ found: [Finder.Candidate]) -> [String]? {
        if found.contains(where: { ($0.rejected == nil && !$0.tooOld) || $0.tooOld }) { return nil }
        if let mute = found.first(where: { $0.rejected == "no_version" }) { return ["\(mute.path) did not answer"] }
        return nil
    }

    /// The broken state only the install's own `bundle-check` tells, looked at after the second consent (B2b round 2,
    /// note): it fails, or does not answer. nil: not broken this way.
    nonisolated static func brokenAfterConsent(_ path: String, bundleCheck: (String) -> Bool?) -> [String]? {
        switch bundleCheck(path) {
        case true?: return nil
        case false?: return ["\(path): its bundle-check failed"]
        case nil: return ["\(path): its bundle-check did not answer"]
        }
    }

    private func lookForBriglia() {
        let find = cliDiscovery()
        let home = self.home
        let paths = installPaths
        let bound = verifiedCLI != nil
        // A build for tests never offers the install (B2b round 1, note 7): it does not look at the real home folder.
        let clean: () -> CleanCheck.Result = refusesInstall ? { .notKnown("a test build of this app does not install Briglia") }
            : outside.cleanCheck ?? { CleanCheck.look(home: home) }
        let free = freeSpace
        DispatchQueue.global().async {
            // The resume rule (§2.6): an install of this app's own that did not finish is carried on or undone (§3.5).
            let record: InstallJournalFile.State = bound ? .nothing : InstallJournalFile.state(paths, home: home)
            // After interference in the app's own install, only an install with the evidence of one release is adopted:
            // without it, the friendly screen asks for it (§18 N2).
            let needsEvidence = record != .unfinished && !bound && CLIInstaller.needsEvidence(paths, home: home)
            let found = needsEvidence || record == .unfinished ? [] : find()
            // Nothing found: only a Mac with no trace of Briglia is installed on (§3.1, §18 N1).
            let check: CleanCheck.Result? = record == .nothing && !needsEvidence && found.isEmpty ? clean() : nil
            let space = check == .clean ? free() : nil
            let broken = Self.brokenAfterD1(found)
            DispatchQueue.main.async {
                guard case .fullAccess(_, let understood) = self.setup else { return }
                if record == .unfinished {
                    // Carried on or undone only once the current warning is accepted and saved (B2b round 1, finding 1).
                    self.setup = self.warningLasting() ? .installing(.init(problem: "interrupted"))
                                                   : .fullAccess(found: .resume(problem: nil), understood: understood)
                    return
                }
                if needsEvidence {
                    self.setup = .reinstall(.init(command: ReinstallCommand.line, reason: .interference))
                    return
                }
                if let broken {
                    // A binary that does not answer, or whose bundle-check fails: the friendly screen (§3.5).
                    self.setup = .reinstall(.init(command: ReinstallCommand.line, reason: .broken, details: broken))
                    return
                }
                let result: SetupScreen.Found
                if let good = found.first(where: { $0.rejected == nil && !$0.tooOld }) {
                    self.foundCLI = good.path
                    result = .installed(version: good.version ?? "")
                }
                else if let old = found.first(where: { $0.tooOld }) { result = .tooOld(version: old.version ?? "") }
                else if let bad = found.first { result = .unmanageable(path: bad.path, reason: bad.rejected ?? "") }
                else {
                    switch check ?? .notKnown("not looked at") {
                    case .clean: result = .install(toolsBytes: CLIRelease.setupToolsBytes, freeBytes: space)
                    case .traces(let what):
                        // Briglia, or its predecessor, left something here: never installed over (the friendly screen).
                        self.setup = .reinstall(.init(command: ReinstallCommand.line, reason: .broken, details: what))
                        return
                    case .notKnown(let why):
                        self.setup = .reinstall(.init(command: ReinstallCommand.line, reason: .broken, details: [why]))
                        return
                    }
                }
                self.setup = .fullAccess(found: result, understood: understood)
            }
        }
    }

    /// The adopted install's own `bundle-check`, run after the second consent (B2b round 2, note; before it only `--version`
    /// runs): a failing or silent one goes to the friendly screen (§3.5), a passing one on to adoption. An install taken
    /// with the evidence of one release (which compares every file) needs none.
    private func checkFoundBundle(version: String) {
        installedForSetup = false
        let proceed = { [weak self] in
            guard let self else { return }
            // The acceptance saved, or the consent again with what went wrong (B2b round 3, finding): nothing is adopted,
            // and no owed tools are released, on an answer that was not saved.
            guard self.recordWarning() else {
                return self.setup = .fullAccess(found: .installed(version: version, problem: "could_not_save"), understood: true)
            }
            self.registerBackgroundItem()
            self.newAdoptAttempt()
            self.setup = self.permissionsScreen()
            self.adoptWhenTheStarterAnswers(attempt: 0)
        }
        guard verifiedCLI == nil, let path = foundCLI else { return proceed() }
        setup = .fullAccess(found: .looking, understood: true)
        let env = cliEnvironment()
        let bundleCheck = outside.bundleCheck ?? { Finder.bundleCheck($0, environment: env) }
        let pending = onboarding.providerSetupPending == true && !onboarding.setupCompleted && path == setupBinary
        let paths = installPaths, home = self.home
        let identify = outside.setupBinaryIdentity ?? ItemIdentity.of
        DispatchQueue.global().async { [weak self] in
            let broken = Self.brokenAfterConsent(path, bundleCheck: bundleCheck)
            let resumeProviders = pending && Self.matchesSetupInstall(path, paths: paths, home: home, identify: identify)
            DispatchQueue.main.async {
                guard let self, case .fullAccess(.looking, true) = self.setup else { return }
                if let broken { return self.setup = .reinstall(.init(command: ReinstallCommand.line, reason: .broken, details: broken)) }
                self.installedForSetup = resumeProviders
                proceed()
            }
        }
    }

    /// The free space of the home folder's volume (nil: not known).
    var freeSpace: () -> Int64? {
        if let made = outside.freeBytes { return made }
        let home = self.home
        return { (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage }
    }

    // MARK: installing the CLI on a clean Mac (Beta B design §2.4, §3.3, §3.5)

    /// The current warning is accepted, and that acceptance is saved: read back from its file (B2b round 1, finding 1).
    var warningSaved: Bool {
        onboarding.warningAccepted >= Onboarding.warningVersion
            && (JSONFile.read(Onboarding.self, at: onboardingFile).value?.warningAccepted ?? 0) >= Onboarding.warningVersion
    }

    /// The current warning accepted, and saved. When the save fails, nothing is taken as accepted (the poll, the install).
    private func recordWarning() -> Bool {
        let before = onboarding.warningAccepted
        onboarding.warningAccepted = Onboarding.warningVersion
        if save(), warningSaved { acceptanceLasting = true; return true }
        onboarding.warningAccepted = before
        return false
    }

    /// The current warning accepted and saved, and that save known to last: a save of the app's small file in this
    /// launch succeeded, its folder flushed (B2b round 4). An acceptance only read from disk, perhaps left by a save whose
    /// folder flush failed before the app was quit, is saved again first; until that succeeds, nothing that needs the
    /// acceptance runs (an install, a Repair, the tools), and it is tried again later.
    func warningLasting() -> Bool {
        guard warningSaved else { return false }
        if acceptanceLasting { return true }
        guard save() else { return false }
        acceptanceLasting = warningSaved
        return acceptanceLasting
    }

    /// A build of the app for tests (the lab or the tester flavour) never installs Briglia, nor offers to (B2b round 1,
    /// note 7): its private home folder is not there yet, and the real one is not its to install in.
    var refusesInstall: Bool { Flavor.isLab || outside.lab }

    /// One install run at a time; every step and ending belongs to its run. Nothing runs without the current warning
    /// accepted and saved (B2b round 1, finding 1): the window goes back to the consent.
    private func startInstall() {
        guard case .installing(var i) = setup, !i.running else { return }
        guard warningLasting(), !refusesInstall else {
            setup = .fullAccess(found: .looking, understood: false)
            return lookForBriglia()
        }
        // Cover a quit even between the journal reaching .complete and installEnded.
        // Repair of an interrupted install goes through this same entry.
        if onboarding.providerSetupPending != true {
            onboarding.providerSetupPending = true
            guard save() else {
                onboarding.providerSetupPending = nil
                i.problem = "failed"
                i.details = ["journal"]
                setup = .installing(i)
                return
            }
        }
        installRun += 1
        let run = installRun
        i.running = true; i.problem = nil; i.details = []; i.step = nil; i.done = []
        setup = .installing(i)
        let paths = installPaths, home = self.home
        let install: (_ progress: @escaping @Sendable (CLIInstallStep) -> Void) async -> CLIInstallOutcome
        if refusesInstall {
            install = { _ in .notKnown("a test build of this app does not install Briglia") }
        } else if let made = outside.installCLI {
            install = made
        } else {
            reached.insert("install")
            install = { progress in await CLIInstaller.production(paths: paths, home: home).run(progress: progress) }
        }
        Task { [weak self] in
            let outcome = await install { step in Task { @MainActor [weak self] in self?.installStep(step, run) } }
            self?.installEnded(outcome, run)
        }
    }

    private func installStep(_ step: CLIInstallStep, _ run: Int) {
        guard run == installRun, case .installing(var i) = setup, i.running else { return }
        let order: [CLIInstallStep] = [.downloading, .checking, .installing]
        if let previous = i.step, previous != step {
            let at = order.firstIndex(of: step) ?? 0, was = order.firstIndex(of: previous) ?? 0
            if at < was {
                // Back to an earlier step within the run (a superseded release fetched again): the steps from it on are
                // not done (B2b round 1, note 8).
                i.done.removeAll { (order.firstIndex(of: $0) ?? 0) >= at }
            } else if !i.done.contains(previous) {
                i.done.append(previous)
            }
        }
        i.step = step
        setup = .installing(i)
    }

    private func installEnded(_ outcome: CLIInstallOutcome, _ run: Int) {
        guard run == installRun, case .installing(var i) = setup else { return }
        i.running = false
        switch outcome {
        case .installed(let version, let sequence):
            i.installed = true; i.step = nil; i.done = [.downloading, .checking, .installing]
            setup = .installing(i)
            // The tools carry on in the background (plan §21.7): asked for now, of the release just placed and checked,
            // and of nothing else (B2b round 1, finding 2).
            toolsTries = 0
            startTools(PlacedRelease(version: version, sequence: sequence), fresh: true)
            advanceAfterInstall(run)
        case .writerBusy:
            // Another program holds Briglia's install lock: this app waits, and tries again by itself.
            i.problem = "writer_busy"
            setup = .installing(i)
            retryInstall(run, when: "writer_busy")
        case .failed(let code):
            let free = freeSpace()
            i.problem = CLIInstallProblem.of(code, freeBytes: free)
            i.freeBytes = free
            i.details = [code]
            setup = .installing(i)
            if i.problem == "offline" { retryInstall(run, when: "offline") }
        case .notClean(let found):
            setup = .reinstall(.init(command: ReinstallCommand.line, reason: .broken, details: found))
        case .notKnown(let why):
            setup = .reinstall(.init(command: ReinstallCommand.line, reason: .broken, details: [why]))
        case .interference(let found):
            setup = .reinstall(.init(command: ReinstallCommand.line, reason: .interference, details: found))
        }
    }

    /// Tried again by itself after the wait, only while the screen still shows that run stopped for that reason.
    private func retryInstall(_ run: Int, when problem: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (outside.installRetry ?? 30)) { [weak self] in
            guard let self, run == self.installRun, case .installing(let i) = self.setup, !i.running, i.problem == problem else { return }
            self.startInstall()
        }
    }

    /// The next screen follows by itself once "installed" was shown a moment and the tools' start is decided: a change
    /// found there goes to the interference screen instead (B2b round 1, finding 2). The starter then adopts this
    /// install, as on a Mac that already had one.
    private func advanceAfterInstall(_ run: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (outside.installAdvance ?? 1.2)) { [weak self] in
            guard let self, run == self.installRun, case .installing(let shown) = self.setup, shown.installed else { return }
            if self.toolsStarting { return self.advanceAfterInstall(run) }
            self.installedForSetup = true
            self.registerBackgroundItem()
            self.newAdoptAttempt()
            self.setup = self.permissionsScreen()
            self.adoptWhenTheStarterAnswers(attempt: 0)
        }
    }

    /// How often the tools' start tries again while a writer holds the placement lock, before the tools are left owed
    /// for the next launch.
    static let toolsTriesLimit = 3

    /// `packs.setup` (no fields) on the CLI this app's own install placed and checked, and on nothing else (B2b round 1,
    /// finding 2): it records the setup layer as wanted, so that Briglia's first start finishes what an interrupted run
    /// leaves, and installs it. `fresh`: the install completed in this launch (a change found then is interference);
    /// otherwise a later launch asks again for tools still owed (note 4), and a changed install hands them over.
    private func startTools(_ release: PlacedRelease, fresh: Bool) {
        guard !toolsStarting, toolsChild == nil, !toolsQuitting else { return }
        // Only with the current warning accepted and saved, for every start, a retry and a later launch's included (B2b
        // round 2, finding 1): otherwise the tools stay owed.
        guard warningLasting() else { toolsSetup = "not_started"; return }
        toolsStarting = true
        toolsSetup = "starting"
        let launch = ToolsLaunch()
        toolsLaunch = launch
        let start = toolsStarter(launch)
        DispatchQueue.global().async { [weak self] in
            let started = start(release)
            // A quit while the child was being made ends it here, before the window ever has it (round 2, note); a quit
            // waits for this, bounded (round 3, note).
            if let child = started.child { launch.made(child) } else { launch.finished() }
            DispatchQueue.main.async { self?.toolsStarted(started.outcome, started.child, release, fresh: fresh) }
            guard let child = started.child, started.outcome == .started else { return }
            let reply = child.waitForReply()
            DispatchQueue.main.async { self?.toolsEnded(reply, child, release) }
        }
    }

    /// The bound start of `packs.setup` (tests stand in; a build for tests starts nothing).
    private func toolsStarter(_ launch: ToolsLaunch) -> @Sendable (PlacedRelease) -> (outcome: PlacedStart, child: SetupChildHandle?) {
        if refusesInstall { return { _ in (.notKnown("a test build of this app does not install Briglia"), nil) } }
        if let made = outside.startTools { return made }
        reached.insert("tools")
        let installer = CLIInstaller.production(paths: installPaths, home: home)
        let env = cliEnvironment()
        return { release in
            var child: SetupChild?
            let outcome = installer.startPlaced(release) { path in
                // A quit seen here makes no child (round 3, note).
                guard !launch.isEnded else { return false }
                child = SetupChild.start(executable: path, operation: "packs.setup", body: [:], environment: env)
                return child != nil
            }
            return (outcome, outcome == .started ? child : nil)
        }
    }

    private func toolsStarted(_ outcome: PlacedStart, _ child: SetupChildHandle?, _ release: PlacedRelease, fresh: Bool) {
        toolsLaunch = nil
        if toolsQuitting {
            // Quitting: nothing more is started, and a child made meanwhile was ended (still owed, for the next launch).
            child?.end()
            toolsStarting = false
            return
        }
        switch outcome {
        case .started:
            toolsStarting = false
            toolsChild = child
            toolsSetup = "running"
        case .busy:
            // Another install holds the placement lock: tried again by itself, a few times; then the tools stay owed,
            // and the next launch asks for them again.
            guard toolsTries < Self.toolsTriesLimit else { toolsStarting = false; toolsSetup = "not_started"; return }
            toolsTries += 1
            toolsSetup = "waiting"
            DispatchQueue.main.asyncAfter(deadline: .now() + (outside.toolsRetry ?? 5)) { [weak self] in
                guard let self, self.toolsStarting, !self.toolsQuitting else { return }
                self.toolsStarting = false
                self.startTools(release, fresh: fresh)
            }
        case .changed(let found):
            toolsStarting = false
            toolsSetup = "not_started"
            if fresh {
                // Not the install this app just completed: nothing is asked of it, and the change goes to the interference
                // screen, whose [Check again] adopts only with the evidence of one release (§18 N2).
                noteChangedAfterInstall(release)
                if case .installing(let shown) = setup, shown.installed {
                    setup = .reinstall(.init(command: ReinstallCommand.line, reason: .interference, details: found))
                }
            } else {
                // A later launch: the install was updated or installed over since. Its tools are its own business, as for
                // any install the app adopts.
                toolsSetup = "handed_over"
                noteToolsFailed(false)
                recordTools(.handedOver, release)
            }
        case .notKnown:
            toolsStarting = false
            toolsSetup = "not_started"                  // still owed: asked for again at the next launch
        }
    }

    /// The tools child ended. Once the CLI said it recorded the setup layer as wanted, Briglia's first start finishes
    /// whatever is left and this app's part is over (plan §21.7). A mark the CLI could not write is told apart from a
    /// tool that failed (B2b round 1, note 4); either way the tools stay owed until a mark is confirmed.
    private func toolsEnded(_ reply: [String: Any]?, _ child: SetupChildHandle, _ release: PlacedRelease) {
        if toolsChild === child { toolsChild = nil }
        let code = (reply?["error"] as? [String: Any])?["code"] as? String
        if reply?["marked"] as? Bool == true {
            let open = (reply?["packs"] as? [[String: Any]] ?? []).filter { $0["outcome"] as? String != "ready" }
            if reply?["ok"] as? Bool == true { toolsSetup = "ready" }
            else if !open.isEmpty, open.allSatisfy({ $0["outcome"] as? String == "installing" }) { toolsSetup = "installing" }
            else { toolsSetup = "failed" }
            // One still under way is looked at again at the next launch.
            noteToolsFailed(toolsSetup != "ready")
            recordTools(.marked, release)
        } else if code == "setup_marker_failed" {
            toolsSetup = "marker_failed"
        } else if !toolsQuitting {
            toolsSetup = "failed"
            noteToolsFailed(true)
        } else {
            toolsSetup = "failed"
        }
        note("tools: \(toolsSetup ?? "")")
    }

    /// Tools this app still owes for its own install (plan §21.7, B2b round 1, note 4): asked for again, of that release
    /// only, once per launch.
    private func recoverTools() {
        guard !toolsRecoveryLooked, !refusesInstall, !toolsQuitting, onboarding.warningAccepted >= Onboarding.warningVersion,
              Date().timeIntervalSince(toolsRecoveryCheckedAt) >= (live ? 5 : 0) else { return }
        toolsRecoveryCheckedAt = Date()
        // Deferred while the acceptance is not saved; looked at again at the next poll (B2b round 2, finding 1).
        guard warningLasting() else { return }
        toolsRecoveryLooked = true
        askOwedTools()
    }

    /// [Try again] on the tools banner (B2b round 2, note): the tools still owed, asked for again through the same bound
    /// start.
    func retryTools() {
        guard toolsChild == nil, !toolsStarting else { return }
        askOwedTools()
    }

    private func askOwedTools() {
        let paths = installPaths, home = self.home, failed = onboarding.toolsFailed == true
        DispatchQueue.global().async { [weak self] in
            let owed = CLIInstaller.toolsOwed(paths, home: home, failed: failed)
            guard case .value(let release) = owed else {
                // The install they belonged to is gone: nothing can be tried again for it.
                if failed, case .absent = owed { DispatchQueue.main.async { self?.noteToolsFailed(false) } }
                return
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.toolsTries = 0
                self.startTools(release, fresh: false)
            }
        }
    }

    private func recordTools(_ duty: ToolsDuty, _ release: PlacedRelease) {
        let paths = installPaths, home = self.home
        DispatchQueue.global().async { CLIInstaller.noteTools(duty, of: release, paths, home: home) }
    }

    private func noteChangedAfterInstall(_ release: PlacedRelease) {
        let installer = CLIInstaller.production(paths: installPaths, home: home)
        DispatchQueue.global().async { installer.noteChangedAfterCompletion(release) }
    }

    /// The free space on the consent screen, measured again while it shows (B2b round 1, note 6): space freed as the
    /// screen asks opens the install, and space used up meanwhile closes it. One look at a time.
    private func refreshFreeSpace() {
        guard case .fullAccess(.install(let tools, _, let problem), _) = setup, !freeSpaceLooking,
              Date().timeIntervalSince(freeSpaceLookedAt) >= (live ? 5 : 0) else { return }
        freeSpaceLooking = true
        freeSpaceLookedAt = Date()
        let free = freeSpace
        DispatchQueue.global().async { [weak self] in
            let now = free()
            DispatchQueue.main.async {
                guard let self else { return }
                self.freeSpaceLooking = false
                guard case .fullAccess(.install(tools, let was, problem), let understood) = self.setup, was != now else { return }
                self.setup = .fullAccess(found: .install(toolsBytes: tools, freeBytes: now, problem: problem), understood: understood)
            }
        }
    }

    func permissionsScreen() -> SetupScreen {
        let adopted = adoptionCounts
        return .permissions(.init(access: probe?.state, unavailable: probe?.unavailable ?? [], background: background,
                                  keepAwake: keepAwakeProposed ?? setupKeepAwake ?? false,
                                  keepAwakeState: keepAwakeProposed == nil && setupKeepAwake == false ? "off" : "checking",
                                  laptop: laptop, adopted: adopted, problem: adopted ? savingProblem : adoptProblem, documents: documentsShown))
    }

    /// The setup window came to the front, or left it (closed, or setup finished).
    public func setupWindow(visible: Bool) {
        guard !placing else { return }
        setupVisible = visible
        if !visible, inProviderSetup { closeSetupProviderWindow() }
        // The window was closed on the email step: a check under way saves nothing when it returns, and the
        // key that was typed does not stay in the model. Only the save itself, once it runs, is waited for.
        if !visible, case .email(var e) = setup {
            if e.status == "saving" {
                e.key = ""                                      // the save has its input already; it is waited for
            } else {
                mailEdit += 1
                e.key = ""; e.status = e.status?.hasPrefix("saved") == true ? e.status : nil
            }
            setup = .email(e)
        }
        updateSetupAssertion()
    }

    /// During setup the app holds the keep-awake request itself, and only: while its window is in
    /// front of the user, after the second consent, when the saved choice is known to be "on", and
    /// while no process of the adopted Briglia holds one.
    private func updateSetupAssertion() {
        let wanted = needsSetup && setupVisible && onboarding.warningAccepted >= Onboarding.warningVersion && setupKeepAwake == true
            && held(snapshot?.adoption?.executable) != true
        if wanted { takeSetupAssertion() } else { releaseSetupAssertion() }
    }

    /// The setup window's own tick: the adoption, the access probe, the background item, the keep-awake row, the last screen.
    private func tickSetup() {
        // The saved choice, once the adopted Briglia has said it. A change being saved is not overwritten.
        // The confirmed choice is what the adopted Briglia says is saved, now. Without the starter's answer (or
        // with one that cannot say) it is not known, and nothing is held on a remembered value. A choice just
        // saved stands for a moment, until the snapshot has caught up with it.
        let saved = snapshot?.owner?.keepAwakeWanted ?? snapshot?.stored?.keepAwake
        let justConfirmed = Date().timeIntervalSince(keepAwakeConfirmedAt) < 3
        if snapshot == nil || saved == nil {
            // Also while a save runs, and also right after one: nothing is held on what cannot be checked.
            setupKeepAwake = nil
        } else if let saved, !keepAwakeSaving, !justConfirmed {
            setupKeepAwake = saved
        }
        updateSetupAssertion()
        guard needsSetup else { return }
        switch setup {
        case .permissions(var p):
            p.documents = documentsShown
            request(.probeAccess) { [weak self] r in
                guard let self, let report = r?.probe else { return }
                self.probe = report
                if case .permissions(var p) = self.setup { p.access = report.state; p.unavailable = report.unavailable; self.setup = .permissions(p) }
            }
            p.background = background
            p.adopted = adoptionCounts
            if p.adopted {
                adoptProblem = nil
                p.problem = savingProblem
            } else {
                p.problem = background == .requiresApproval ? "background" : adoptProblem
                // Adoption is tried again by itself (Login Items approved meanwhile, the starter up now), not more than every five seconds.
                // Not while the starter keeps another install it adopted (only the verified one may be adopted, and its
                // discovery would run every candidate again; B2a round 4, finding 1): the reinstall screen said so.
                if !adopting, background == .enabled, Date().timeIntervalSince(lastAdoptTry) >= 5,
                   !(verifiedCLI != nil && snapshot?.adoption != nil) { adoptWhenTheStarterAnswers(attempt: 0) }
            }
            if let proposed = keepAwakeProposed {
                p.keepAwake = proposed                          // being saved: nothing is claimed yet
                p.keepAwakeState = "checking"
            } else if let awake = setupKeepAwake {
                let held = held(snapshot?.adoption?.executable)
                p.keepAwake = awake
                p.keepAwakeState = !awake ? "off" : ((held == true || setupAssertion != 0) ? "working" : (setupVisible ? "failed" : "checking"))
            } else {
                p.keepAwake = false
                p.keepAwakeState = "checking"
            }
            setup = .permissions(p)
        case .move(_, "no_answer"?):
            // The move whose reply was lost shows up as the starter's pending operation: it is under way.
            if let p = snapshot?.pending, p.kind == "move" { setupMove = p.id; finishScreen() }
        case .done(var d):
            // The last screen says what is, now: a move that was asked for is "moving" until it is done.
            d.state = doneState()
            d.keepAwake = setupKeepAwake                        // nil when it is not known: the screen then says nothing about sleep
            d.chat = snapshot?.hasChat == true
            d.noChannel = knownWithoutChannel()
            d.missing = missingAfterSetup()
            setup = .done(d)
        default:
            break
        }
    }

    /// Whether the app holds its own keep-awake request right now.
    var holdsSetupAssertion: Bool { setupAssertion != 0 }

    private func takeSetupAssertion() {
        guard setupAssertion == 0 else { return }
        if let made = outside.power { setupAssertion = 1; made(true); return }
        reached.insert("power")
        var id: IOPMAssertionID = 0
        if IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                       "Briglia setup" as CFString, &id) == kIOReturnSuccess { setupAssertion = id }
    }
    private func releaseSetupAssertion() {
        if let made = outside.power { if setupAssertion != 0 { setupAssertion = 0; made(false) }; return }
        if setupAssertion != 0 { IOPMAssertionRelease(setupAssertion); setupAssertion = 0 }
    }

    private func afterPermissions() {
        guard let target = snapshot?.adoption else { return }
        if onboarding.providerSetupPending != nil, !installedForSetup || target.executable != setupBinary {
            onboarding.providerSetupPending = nil
            save()
        }
        checkProviders(for: target)
    }

    private func checkProviders(for target: Snapshot.AdoptionFacts, retrying step: SetupScreen.ProviderStep? = nil,
                                resume: ((AppModel) -> Void)? = nil) {
        providerCheck += 1
        providerDecision = ProviderDecision(target: target, retrying: step, resume: resume)
        providerSetupDeferred = false
        settings.providers.sheet = nil
        setup = .checkingProviders
        loadProviders(retry: false)
    }

    private func stillAdopted(_ decision: ProviderDecision) -> Bool {
        guard adoptionCounts, decision.target.sameInstallation(as: snapshot?.adoption) else {
            providerDecision = nil
            settings.providers.sheet = nil
            setup = permissionsScreen()
            return false
        }
        return true
    }

    enum ProviderRead {
        case status(ProviderStatus, after: Int)
        case overtaken, failed
    }

    // Every status command, including the second command of a bounded check,
    // starts from the independent evidence available when it actually begins.
    private func readProviderStatus(pin: CodePin?, then: @escaping (ProviderRead) -> Void) {
        let observation = providerEvidence.revision
        apply([:], operation: "status", limit: 30, pin: pin) { [weak self] reply in
            guard let self else { return }
            guard let status = reply.flatMap(ProviderStatus.parse) else { return then(.failed) }
            if self.needsSetup, status.hasSetupProvider, observation < self.providerEvidence.lastLoss {
                return then(.overtaken)
            }
            then(.status(status, after: observation))
        }
    }

    // Both calls belong to one list read. The first valid answer wins, even after
    // the retry starts. Neither process can publish anything once the check ends.
    func readProviders(pin: CodePin?, then: @escaping (ProviderRead) -> Void) {
        guard setup == .checkingProviders, let decision = providerDecision, pin == nil else {
            return readProviderStatus(pin: pin, then: then)
        }
        let check = providerCheck
        let seq = providerReadSeq
        let current = { [weak self] () -> AppModel? in
            guard let self, self.providerCheck == check, self.providerReadSeq == seq, self.setup == .checkingProviders else { return nil }
            return self.stillAdopted(decision) ? self : nil
        }
        var retryStarted = false
        var failures = 0
        let answer: (ProviderRead) -> Void = { result in
            guard current() != nil else { return }
            if case .status = result { return then(result) }
            if case .overtaken = result, !retryStarted { return then(.failed) }
            failures += 1
            if failures == 2 { then(.failed) }
        }
        readProviderStatus(pin: nil, then: answer)
        DispatchQueue.main.asyncAfter(deadline: .now() + outside.providerCheckInterval) {
            guard let model = current() else { return }
            retryStarted = true
            model.readProviderStatus(pin: nil, then: answer)
            // Try again lets the commands reach their own limit. Two failures
            // still return to recovery immediately, and either success wins.
            guard decision.retrying == nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + model.outside.providerCheckInterval) {
                if current() != nil { then(.failed) }
            }
        }
    }

    // A fresh list distinguishes a saved key from the main provider. The starter
    // can lag a just-confirmed save, so use its facts only without a current list.
    private var currentProviderStatus: ProviderStatus? {
        let pane = settings.providers
        return pane.stale || pane.readFailed ? nil : pane.status
    }

    private var hasSetupProvider: Bool {
        currentProviderStatus?.hasSetupProvider ?? (providerEvidence.positiveFallback && snapshot?.setupProviderConfigured == true)
    }

    // The decision belongs to setup, not to the callback that started it.
    // Earlier sign-in recovery can require a newer list before we may route.
    func resolveProviderDecision() {
        // A failed refresh of a real step offers the same recovery as a failed
        // initial check. A later successful refresh can resolve either one.
        if case .provider(let step) = setup, settings.providers.canRetrySetupCheck(step), let target = snapshot?.adoption {
            providerDecision = ProviderDecision(target: target, retrying: step, resume: nil)
            return
        }
        guard let decision = providerDecision,
              setup == .checkingProviders || (inProviderSetup && currentProviderStatus != nil),
              stillAdopted(decision) else { return }
        if hasSetupProvider {
            providerDecision = nil
            if let resume = decision.resume, setup == .checkingProviders { return resume(self) }
            return afterProviderSetup()
        }
        guard currentProviderStatus != nil else {
            settings.providers.readFailed = true
            if decision.retrying == .choose { return showProviderChoice() }
            return showProviderKey()
        }
        beginProviderSetup(choosing: currentProviderStatus?.openRouter != nil, reload: false)
    }

    func afterProviderSetup() {
        providerDecision = nil
        if inProviderSetup { settings.providers.sheet = nil }
        guard assistantPage != nil || currentProviderStatus?.assistantNew == true else { return emailStep() }
        setup = .assistant(assistantPage ?? .init())
    }

    private func afterAssistant(_ page: SetupScreen.Assistant) {
        assistantPage = .init(character: page.character, name: page.name)
        emailStep()
    }

    private func emailStep() {
        // The step is offered when it is known that no key is saved. Unknown is not "none": the step is
        // then left for later (Settings has the same row), and it is not marked as seen.
        if !onboarding.emailStepSeen, let email = snapshot?.owner?.email ?? snapshot?.stored?.email, email.last4 == nil {
            mailEdit += 1
            setup = .email(.init())
            return
        }
        afterEmail(seen: false)
    }

    private func backToProviders() {
        if providerStepsUsed != .skipped { return beginProviderSetup(choosing: true) }
        setup = permissionsScreen()
    }

    private func afterEmail(seen: Bool = true) {
        if seen { onboarding.emailStepSeen = true; save() }
        if let owner = snapshot?.owner, snapshot?.ownerIsOwnChild == false, owner.ownerKind != "supervised" {
            guard readyToFinishSetup(resume: { $0.afterEmail(seen: false) }) else { return }
            setup = .move(busy: owner.taskActive, problem: nil)
            return
        }
        finishScreen()
    }

    private func doneState() -> String {
        if snapshot?.ownerIsOwnChild == true { return "on" }
        if let p = snapshot?.pending, p.kind == "move" { return "moving" }
        if let owner = snapshot?.owner {
            guard owner.ownerKind == "supervised" else { return "terminal" }
            return owner.supervisor == true ? "supervised" : "other_runner"
        }
        return snapshot?.view == "starting" ? "moving" : "off"
    }

    // Recheck the same condition on entry and on every action that leaves setup.
    private func readyToFinishSetup(resume: @escaping (AppModel) -> Void) -> Bool {
        guard providerSetupDeferred || hasSetupProvider else {
            if currentProviderStatus == nil, adoptionCounts, let target = snapshot?.adoption {
                checkProviders(for: target, resume: resume)
            } else {
                beginProviderSetup(choosing: currentProviderStatus?.openRouter != nil)
            }
            return false
        }
        return true
    }

    private func finishScreen() {
        guard readyToFinishSetup(resume: { $0.finishScreen() }) else { return }
        setup = .done(.init(state: doneState(), keepAwake: setupKeepAwake, laptop: laptop, noChannel: knownWithoutChannel(), chat: snapshot?.hasChat == true,
                            missing: missingAfterSetup()))
    }

    /// The access as the last page last knew it.
    private var accessAtSetup: String?

    /// What setup leaves open, in the order it matters.
    private func missingAfterSetup() -> [SetupScreen.Missing] {
        var open: [SetupScreen.Missing] = []
        if background == .requiresApproval { open.append(.background) }
        if providerSetupDeferred { open.append(.provider) }
        // Without its background item the starter says nothing, and what was given is still what was given.
        if let known = snapshotWithConfirmedAccess?.adoption?.permissionsPassed { accessAtSetup = known }
        switch accessAtSetup {
        case "less"?: open.append(.access(some: false))
        case "partial"?: open.append(.access(some: true))
        default: break
        }
        if toolsMissing || toolsSetup == "marker_failed" { open.append(.tools) } else if toolsLoading { open.append(.toolsLoading) }
        return open
    }

    /// It is known that the adopted install has no working channel (design §7.1 check `channel`, §20.6): no Telegram,
    /// and no paired phone with the saved switch on. The facts are the running Briglia's, else the stored ones, as
    /// the window's banner reads them. Not known is not "none": then this is false.
    func knownWithoutChannel() -> Bool {
        if snapshot?.hasChat == true { return false }
        let owner = snapshot?.owner
        let telegram: Bool? = owner != nil ? owner?.telegram : snapshot?.stored?.telegram
        let phones: Int? = owner != nil ? owner?.phonesPaired : snapshot?.stored?.phonesPaired
        let saved: Bool? = owner != nil ? owner?.phoneSwitchSaved : snapshot?.stored?.phoneSwitchSaved
        guard let telegram, let phones, let saved else { return false }
        return !telegram && !(phones >= 1 && saved)
    }

    public func setup(_ event: SetupEvent) {
        guard !placing else { return }
        switch (event, setup) {
        case (.language(let code), _):
            lang = code; onboarding.language = code.rawValue; save()
        case (.acceptTerms(let on), .welcome):
            setup = .welcome(accepted: on)
        case (.openTerms, _):
            open("https://briglia.dev/terms")
        case (.next, .welcome(true)):
            onboarding.termsAccepted = Onboarding.termsVersion; save()
            setup = .fullAccess(found: .looking, understood: false)
            lookForBriglia()
        case (.understood(let on), .fullAccess(let found, _)):
            setup = .fullAccess(found: found, understood: on)
        case (.back, .fullAccess):
            setup = .welcome(accepted: true)
        case (.next, .fullAccess(.installed(let version, _), true)):
            // The second consent. Only now is anything of Briglia's asked or registered, its bundle-check included (B2b
            // round 2, note: before the consent, only `--version` runs). The acceptance is saved once that check passed,
            // and only a saved one goes on (round 3): the consent stays until then.
            checkFoundBundle(version: version)
        case (.back, .permissions):
            newAdoptAttempt()
            setup = .fullAccess(found: .looking, understood: true)
            lookForBriglia()
        case (.openPrivacySettings, _):
            perform(.giveAccess)
        case (.openLoginItems, _):
            perform(.openLoginItems)
        case (.giveAccess, .done):
            // The step itself says how it is done.
            setup = permissionsScreen()
        case (.toolsAgain, .done):
            perform(.setUpToolsAgain)
        case (.allowDocuments, _):
            perform(.allowDocuments)
        case (.openDocumentsSettings, _):
            perform(.openDocumentsSettings)
        case (.keepAwake(let on), .permissions):
            setKeepAwake(on)
        case (.lessAccess, .permissions(var p)):
            p.lessAccessSheet = true; setup = .permissions(p)
        case (.lessAccessCancelled, .permissions(var p)):
            p.lessAccessSheet = false; setup = .permissions(p)
        case (.lessAccessConfirmed, .permissions(var p)):
            p.lessAccessSheet = false; setup = .permissions(p)
            recordPermissions("less")
        case (.next, .permissions(let p)):
            recordPermissions(p.access == .full ? "full" : "partial")
        case (.provider(let event), .provider):
            provider(event)
        case (.tryAgain, .provider(let step)):
            guard settings.providers.canRetrySetupCheck(step), providerInFlight.isEmpty else { return }
            guard adoptionCounts, let target = snapshot?.adoption else { setup = permissionsScreen(); return }
            checkProviders(for: target, retrying: step)
        case (.back, .provider):
            provider(.back)
        case (.reselectProvider, .provider(.details)):
            guard settings.providers.canReselectProvider, !providerChangeBlocked,
                  let id = settings.providers.sheet?.savedFor, providerSettled.contains(id) else { return }
            showProviderChoice()
        case (.deferProviderSetup, .provider(let step)):
            guard step != .skipWarning, settings.providers.canDeferProviderSetup, providerInFlight.isEmpty else { return }
            // If the record became readable, return to normal reconciliation.
            // Otherwise leave it intact and keep all changes blocked in Settings.
            guard ProviderRequestsFile.read(providerRequestsFile) == nil else { return provider(.refresh) }
            providerSetupDeferred = true
            afterProviderSetup()
        case (.skipOpenRouter, .provider(.key)):
            guard !settings.providers.canRetrySetupCheck(.key),
                  let sheet = settings.providers.sheet, !sheet.busy, sheet.pendingRequest == nil,
                  !sheet.saved, !sheet.ended else { return }
            setup = .provider(.skipWarning)
        case (.next, .provider(.skipWarning)):
            showProviderChoice()
        case (.assistantCharacter(let character), .assistant(let a)) where a.status != "saving":
            setup = .assistant(.init(character: character))
        case (.assistantName(let name), .assistant(var a)) where a.status != "saving":
            a.name = String(name.prefix(200)); a.status = nil; setup = .assistant(a)
        case (.assistantSave, .assistant(var a)):
            guard a.status != "saving", let name = a.savedName else { return }
            a.status = "saving"; setup = .assistant(a)
            apply(["assistant": ["name": name, "character": a.character.rawValue]], limit: 30) { [weak self] answer in
                guard let self else { return }
                self.request(.sessionEnded(id: "settings"))         // the window's name and picture are read again
                guard case .assistant(var a) = self.setup, a.status == "saving" else { return }
                if answer?["ok"] as? Bool == true { return self.afterAssistant(a) }
                a.status = "failed"; self.setup = .assistant(a)
            }
        case (.assistantSkip, .assistant(let a)) where a.status != "saving":
            afterAssistant(a)
        case (.back, .assistant(let a)) where a.status != "saving":
            assistantPage = .init(character: a.character, name: a.name)
            backToProviders()
        case (.emailYes, .email(var e)):
            e.entering = true; setup = .email(e)
        case (.emailKey(let key), .email(var e)):
            e.key = String(key.prefix(200)); e.status = nil; setup = .email(e)
        case (.openAgentMail, _):
            open("https://agentmail.to")
        case (.emailSave, .email(var e)):
            guard e.status != "checking", e.status != "saving" else { return }
            let edit = mailEdit
            e.status = "checking"; setup = .email(e)
            saveAgentMail(key: e.key,
                          stillWanted: { [weak self] in
                              // Skip or Back during the check: nothing is saved.
                              guard let self, self.mailEdit == edit, case .email = self.setup else { return false }
                              return true
                          },
                          committing: { [weak self] in
                              guard let self, case .email(var e) = self.setup else { return }
                              e.status = "saving"; self.setup = .email(e)
                          }) { [weak self] status in
                guard let self, status != "cancelled" else { return }
                guard case .email(var e) = self.setup, self.mailEdit == edit else { return }
                if status == "saved_now" || status == "saved_idle" {
                    e.key = ""; self.setup = .email(e); self.afterEmail()
                } else if status.hasPrefix("saved") {
                    // Saved, and AgentMail could not be reached to check it once more: that is said before the next step.
                    e.key = ""; e.status = status; self.setup = .email(e)
                } else {
                    // The save failed. If the window was closed meanwhile, the key does not stay behind in the model.
                    if !self.setupVisible { e.key = ""; e.status = nil } else { e.status = status }
                    self.setup = .email(e)
                }
            }
        case (.install, .fullAccess(let found, true)):
            switch found {
            case .install(let tools, let free, _) where found.canContinue:
                // The consent on a clean Mac: only now is anything installed, and only once the acceptance is saved (B2b
                // round 1, finding 1).
                guard recordWarning() else {
                    return setup = .fullAccess(found: .install(toolsBytes: tools, freeBytes: free, problem: "could_not_save"), understood: true)
                }
                setup = .installing(.init(freeBytes: free))
                startInstall()
            case .resume:
                // This app's own install that did not finish: its [Repair] is offered once the current warning is accepted
                // and saved (B2b round 1, finding 1).
                guard recordWarning() else { return setup = .fullAccess(found: .resume(problem: "could_not_save"), understood: true) }
                setup = .installing(.init(problem: "interrupted"))
            default:
                return
            }
        case (.tryAgain, .installing), (.repair, .installing):
            startInstall()
        case (.toggleDetails, .installing(var i)):
            i.showDetails.toggle(); setup = .installing(i)
        case (.copyCommand, .reinstall(var r)):
            copyText(r.command)
            r.copied = true; setup = .reinstall(r)
        case (.toggleDetails, .reinstall(var r)):
            r.showDetails.toggle(); setup = .reinstall(r)
        case (.checkAgain, .reinstall(var r)):
            guard !r.checking else { return }
            r.checking = true; r.stillBroken = false; setup = .reinstall(r)
            checkReinstalled()
        case (.emailSkip, .email(let e)):
            guard e.status != "saving" else { return }       // the save itself runs: it is waited for
            mailEdit += 1
            afterEmail()
        case (.back, .email(let e)):
            guard e.status != "saving" else { return }
            mailEdit += 1
            if let assistantPage { setup = .assistant(assistantPage) } else { backToProviders() }
        case (.moveNow, .move), (.moveWhenIdle, .move):
            guard let instance = snapshot?.owner?.instanceID else { return afterEmail() }
            let whenIdle = event == .moveWhenIdle
            request(.setConsent) { [weak self] consent in
                guard let self else { return }
                guard consent?.code == "ok" else { self.setup = .move(busy: whenIdle, problem: "could_not_save"); return }
                self.setupMoveAsked = true
                self.request(.beginMove(instance: instance, whenIdle: whenIdle)) { [weak self] reply in
                    guard let self else { return }
                    self.setupMoveAsked = false
                    // Whatever is decided here, an outcome that arrived before this reply is looked at again.
                    defer { self.reactToView() }
                    switch (reply?.code, reply?.refusal) {
                    case ("recorded"?, _), ("nothing"?, _):
                        // "Moving" until the snapshot shows it done. Briglia may still refuse (a task started
                        // meanwhile): that outcome comes back to this step by the operation's id, or, when the
                        // operation has ended by the time of the reply, as the move's outcome whatever its id.
                        self.setupMove = reply?.snapshot?.pending?.id ?? "?"
                        self.finishScreen()
                    case ("refused"?, "busy_ask"?):
                        self.setup = .move(busy: true, problem: nil)
                    case ("refused"?, "stale"?), ("refused"?, "another_owner"?):
                        self.afterEmail()                                   // what was shown is gone: decide again from what is there now
                    default:
                        // No reply at all: the starter may have recorded the move. Its outcome is still setup's to
                        // hear, whatever its id turns out to be, and nothing is claimed meanwhile.
                        if reply == nil { self.setupMove = "?" }
                        self.setup = .move(busy: whenIdle, problem: reply == nil ? "no_answer" : (reply?.refusalDetail ?? reply?.refusal ?? "starter"))
                    }
                }
            }
        case (.notNow, .move):
            finishScreen()
        case (.finish, .done), (.openFullSettings, .done), (.pair, .done), (.turnOn, .done):
            completeSetup(event)
        default:
            break
        }
    }

    /// Setup is complete only for an install the starter has adopted, with its permissions decision stored.
    private func completeSetup(_ action: SetupEvent) {
        guard adoptionCounts, let adoption = snapshot?.adoption, adoption.permissionsPassed != nil else { setup = permissionsScreen(); return }
        guard readyToFinishSetup(resume: { model in
            model.finishScreen()
            model.setup(action)
        }) else { return }
        installedForSetup = false
        providerSetupDeferred = false
        onboarding.providerSetupPending = nil
        onboarding.setupCompleted = true; save()
        updateSetupAssertion()
        if action == .openFullSettings { openFullSettings() }
        if action == .pair { pairingWanted = true }
        // Only what the page said. When something else runs by now, the window offers what is possible.
        if action == .turnOn, doneState() == "off", face.press == .start {
            withConsent(kind: "start") { [weak self] in self?.start() }
        }
    }

    /// The permissions decision is stored by the starter, for an adopted install; the next step follows only then.
    private func recordPermissions(_ value: String) {
        guard adoptionCounts else { return }                    // the screen says why; its buttons are off
        // Every decision is bound to one install: the one this window shows, which after interference is the verified one
        // (`adoptionCounts`). The starter refuses it for a record naming another (round 4, finding 2), and only a reply for
        // the current attempt, whose adoption is that same install, moves on (round 5, finding 2).
        let generation = adoptGeneration
        guard let target = snapshot?.adoption?.executable else { return }
        request(.setPermissionsFor(value, adoption: AdoptionDigest.of(target))) { [weak self] reply in
            guard let self, generation == self.adoptGeneration, case .permissions = self.setup else { return }
            // The window, too, still shows that install (a newer poll may show another; round 6 note).
            if reply?.code == "ok", self.adoptionCounts, reply?.snapshot?.adoption?.executable == target,
               self.snapshot?.adoption?.executable == target {
                self.savingProblem = nil
                self.afterPermissions()
            } else {
                self.savingProblem = reply == nil ? "starter" : "could_not_save"
                if case .permissions(var p) = self.setup { p.problem = self.savingProblem; self.setup = .permissions(p) }
            }
        }
    }

    /// Design §8.1: the starter looks for the executable itself and the app only names its choice.
    /// What comes back is kept: an install that could not be adopted is said on the screen, and the
    /// steps after it stay closed.
    private func adoptWhenTheStarterAnswers(attempt: Int, generation given: Int? = nil, bound captured: InstalledFingerprint?? = nil) {
        // Each attempt keeps the number and the evidence it began with, through its retries (B2a round 3, finding 3).
        let generation = given ?? adoptGeneration
        let bound = captured ?? verifiedCLI
        guard generation == adoptGeneration else { return }
        adopting = true
        lastAdoptTry = Date()
        request(.findBriglia) { [weak self] reply in
            guard let self, generation == self.adoptGeneration else { return }
            guard let candidates = reply?.candidates else {
                // The starter is not up yet (launchd has just been told about it).
                if attempt < 30 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.adoptWhenTheStarterAnswers(attempt: attempt + 1, generation: generation, bound: .some(bound))
                    }
                } else {
                    self.adopting = false
                    self.adoptProblem = "starter"
                }
                return
            }
            // After interference, only the install whose evidence was taken (B2a round 2, finding 2).
            guard let index = candidates.firstIndex(where: { candidate in
                guard candidate.rejected == nil, !candidate.tooOld, let version = candidate.version,
                      Finder.isAtLeast(version, CLIRelease.minimumVersion) else { return false }
                return bound == nil || candidate.path == bound?.binary
            }) else {
                self.adopting = false
                self.adoptProblem = "not_found"
                return
            }
            let path = candidates[index].path
            let adopt = { [weak self] in
                guard let self, generation == self.adoptGeneration else { return }
                self.request(.adopt(index: index, replace: false)) { [weak self] reply in
                    guard let self, generation == self.adoptGeneration else { return }
                    self.adopting = false
                    self.lastAdoptTry = Date()
                    self.adoptProblem = reply?.code == "ok" ? nil : (reply?.refusalDetail ?? reply?.refusal ?? "starter")
                    if reply?.code == "ok" { self.adoptedPath = path }
                    // The starter keeps another install it adopted: the verified one cannot be adopted from here, and
                    // nothing is tried again by itself (round 4, finding 1). The reinstall screen says so.
                    if let bound, reply?.refusal == "another_owner" {
                        self.newAdoptAttempt()
                        self.setup = .reinstall(.init(command: ReinstallCommand.line, reason: .interference, stillBroken: true,
                                                      details: [self.l("Briglia for Mac is still set up for another Briglia on this Mac, so \(bound.binary) was not taken. Check again.",
                                                                       "Briglia per Mac è ancora configurato per un altro Briglia su questo Mac, quindi \(bound.binary) non è stato preso. Controlla di nuovo.")]))
                    }
                }
            }
            guard let bound else { return adopt() }
            // Taken again now: an install that changed since its evidence is not adopted, and the evidence is asked again.
            let take = self.outside.fingerprintCLI ?? { CLIInstaller.fingerprint(binary: $0) }
            Task.detached {
                let now = take(bound.binary)
                await MainActor.run {
                    guard generation == self.adoptGeneration else { return }
                    guard now == bound else {
                        self.newAdoptAttempt()
                        self.verifiedCLI = nil
                        self.setup = .reinstall(.init(command: ReinstallCommand.line, reason: .interference, stillBroken: true,
                                                      details: [self.l("Briglia changed after it was checked. Check again.",
                                                                       "Briglia è cambiato dopo il controllo. Controlla di nuovo.")]))
                        return
                    }
                    adopt()
                }
            }
        }
    }
}

/// The system's own list of power requests, by process (design §10): whether
/// a process of the adopted Briglia executable holds an idle-sleep request.
public enum KeepAwake {
    /// true or false when the system could be asked; nil when it could not.
    public static func heldByBriglia(executable: String?) -> Bool? {
        guard let executable else { return false }
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess, let byProcess = unmanaged?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return nil }
        let wanted = (executable as NSString).resolvingSymlinksInPath
        for (pid, assertions) in byProcess {
            guard let path = Proc.executable(of: pid.int32Value), path == wanted || path == executable else { continue }
            if assertions.contains(where: { ($0[kIOPMAssertionTypeKey] as? String) == (kIOPMAssertPreventUserIdleSystemSleep as String) }) { return true }
        }
        return false
    }
}

extension AppModel {
    private func chatEndpoint(_ s: Snapshot, target: AssistantTarget, index: Int, now: Double) -> ChatEndpoint? {
        #if DEBUG
        if !live, let testEndpoints { return testEndpoints[target.generation] }
        #endif
        return ChatEndpoint(s, target: target, index: index, now: now)
    }

    var chatStartFailed: Bool {
        guard let s = checkedSnapshot, s.owner == nil else { return false }
        return (s.view == "needs_attention" && ["not_ready", "crash_loop"].contains(s.viewDetail ?? "")) ||
            (s.view == "needs_repair" && s.viewDetail != "reexec")
    }

    func retryChatDisplay() {
        nextSoloRead = 0
        refreshChat()
        refreshWindowDisplay(.focus)
    }

    /// Follow the very same display publication even with the window shut.
    /// The starter can invalidate an identity before its replacement is read.
    private func refreshChat() {
        guard watchesChat else { return }
        guard !gridQuitting, !placing, !needsSetup, !showsLeave, snapshot?.adoptionAbsent != true else {
            soloIdentity = nil
            chat.awaitingIdentity(false)
            chat.update([])
            return
        }
        guard let s = checkedSnapshot, s.recordsReadable, s.observed == true,
              let adoption = s.adoption else { chat.update(nil); return }
        let runner = s.owner?.runner ?? s.stored?.runner
        let generation = runner?.mainGeneration
        let now = companionClock
        chat.invalidate(root: adoption.dataRoot, generation: generation, gone: isGone)
        let current = face
        let off = current.press == .start || powerShown(s) == .off
        if needsNewerBriglia {
            soloIdentity = nil
            chat.awaitingIdentity(false)
            chat.update([])
            return
        }
        chat.awaitingIdentity(!off && s.owner != nil)
        chat.runningAgain { target in
            if target.profileID == "default" { return s.owner != nil }
            return s.extras?.rows.contains {
                $0.profile == target.profileID && $0.generation == target.generation &&
                    ($0.state == "running" || $0.state == "elsewhere")
            } == true
        }
        if let grid = assistantGridInput?.snapshot, generation == nil || grid.rows.first?.id.generation == generation,
           !grid.rows.contains(where: { isGone($0.id) }) {
            soloIdentity = nil
            let members = grid.rows.enumerated().map { index, row -> ChatModel.Member in
                let state = row.state.current(at: now)
                let endpoint = chatEndpoint(s, target: row.id, index: index, now: now)
                let level: ChatScreen.Assistant.State
                if state == .terminal { level = .unavailable }
                else if state == .starting, endpoint == nil { level = .starting }
                else if off || state.displaysOff { level = .off }
                else if state.didNotStart { level = .failed }
                else if state.observation.working { level = .working }
                else if state.ready || endpoint != nil { level = .ready }
                else { level = .unavailable }
                return .init(assistant: .init(id: row.id, name: row.name, character: row.character, state: level),
                             ai: row.provider, endpoint: endpoint)
            }
            chat.update(members)
            return
        }
        if off {
            soloIdentity = nil
            chat.off()
            return
        }
        guard runner?.hasExtras == false else { chat.update(nil); return }
        let first: String
        if let generation {
            first = generation
        } else {
            // Before the first addition there is no registry. The very
            // same directory as the solo settings sheet has its identity.
            var real = live
            #if DEBUG
            real = live || testEndpoints == nil
            #endif
            guard real, let primary = AssistantCreationHost.Primary(s, now: now) else { chat.update(nil); return }
            guard let known = soloIdentity, known.0 == primary else {
                chat.update(nil)
                if readingSolo == nil, now >= nextSoloRead {
                    readingSolo = Task { [weak self] in
                        let id = await Task.detached(priority: .userInitiated) { () -> String? in
                            guard let host = AssistantCreationHost(primary),
                                  let roster = host.prepareDeletion(active: { true }), roster.members.count == 1
                            else { return nil }
                            return roster.members[0]["generation"]
                        }.value
                        guard let self else { return }
                        self.readingSolo = nil
                        guard let latest = self.checkedSnapshot, primary.stands(in: latest) else { return }
                        guard let id else { self.nextSoloRead = self.companionClock + 5; return }
                        self.soloIdentity = (primary, id)
                        self.refreshChat()
                    }
                }
                return
            }
            first = known.1
        }
        let target = AssistantTarget(installationID: first, profileID: "default", generation: first)
        let endpoint = chatEndpoint(s, target: target, index: 0, now: now)
        let state: ChatScreen.Assistant.State = endpoint == nil ? .unavailable :
            (s.owner?.taskActive == true ? .working : .ready)
        // The stored answer can be from before another assistant was added.
        chat.update([.init(assistant: .init(id: target, name: current.name, character: current.character, state: state),
                           ai: current.provider, endpoint: endpoint)], confirmed: s.owner?.runner?.hasExtras == false)
    }
}
