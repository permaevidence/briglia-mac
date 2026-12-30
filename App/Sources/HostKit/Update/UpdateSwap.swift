import Darwin
import Foundation
import Security
import StarterCore

/// The swap transaction (Beta B design §8.6, §18 N8): the staged app exchanged with the installed one in one rename,
/// proved by the new starter and the new window before anything else, and swapped back when a proof fails. Its record,
/// `update.json`, is written before each step; `update.lock` serializes whoever acts on it. Recovery decides by what is
/// actually at the two paths, never by the recorded phase alone.
public struct UpdateTransaction: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        /// Written before the exchange.
        case prepared
        /// Written before the proofs (the exchange happened).
        case exchanged
        /// Written before the switch: proofs A and B passed.
        case verified
        /// Written before waiting for the new starter (proof C).
        case switched
        case complete
        /// The previous copy is installed again (no exchange, or a completed swap-back).
        case rolledBack = "rolled_back"
        /// Neither copy could be told to be one of the two: nothing is touched, the user downloads the app again.
        case damaged
    }

    /// One build: its two CDHashes (the new one's from the signed manifest, the previous one's as read from the installed
    /// copy before the exchange), with its version and sequence.
    public struct Build: Codable, Equatable, Sendable {
        public var appCDHash: String
        public var starterCDHash: String
        public var version: String
        public var sequence: Int
        public init(appCDHash: String, starterCDHash: String, version: String, sequence: Int) {
            self.appCDHash = appCDHash; self.starterCDHash = starterCDHash; self.version = version; self.sequence = sequence
        }
        public var pair: UpdateIdentity.Pair { .init(app: appCDHash, starter: starterCDHash) }
    }

    public var schema = 1
    public var txn: String
    public var intent_id: String?
    public var step_gen: Int?
    var expiredBeforeExchange: Bool?
    /// A newer copy was put in its place by hand. The app is in order, however this update ended.
    var overtaken: Bool?

    /// An adoption change can retire a claim while this app's filesystem
    /// transaction still needs recovery. It must finish before another swap.
    public func belongsToArchivedStep(_ paths: HostPaths) -> Bool {
        guard let intent_id, let step_gen,
              let old = AppSteps.archive(paths, key: txn).read().value else { return false }
        return old.record.txn == txn && old.record.step.id == intent_id && old.record.step.stepGen == step_gen
            && old.journal?.txn == txn
    }

    func awaitingReceipt(_ paths: HostPaths) -> Bool {
        guard intent_id != nil || step_gen != nil, AppSteps.receipt(paths).read().value != txn else { return false }
        // An abandoned installation cannot acknowledge a receipt here.
        // Keep its final journal alongside the claim, even if recovery
        // completed after the adoption changed. Callers hold update.lock.
        let archive = AppSteps.archive(paths, key: txn)
        guard !unfinished, belongsToArchivedStep(paths), let old = archive.read().value else { return true }
        if old.journal == self { return false }
        return !archive.store(.init(record: old.record, failure: old.failure, journal: self, receipt: old.receipt))
    }
    /// Older journals always have a previous build. A replacement has only the filesystem entry instead.
    public var previous: Build!
    public var replacement: PlacementObject?
    public var ambiguousPrevious: Bool?
    /// Superseding a damaged ordinary transaction must not give its unknown contents to the next sweep.
    var retained: [UpdateStaging.Kept]?
    public var new: Build
    /// The installed app's path (the app's own, bound at recovery), and where the other copy was when the record was
    /// made (for the log only: the other copy is found by `stagingName` and `appName`).
    public var installed: String
    public var other: String
    public var phase: Phase
    public var started: Date
    /// Swap-backs done for this transaction (§18 N8 bounds them).
    public var swapBacks = 0
    /// Proof C's five minutes start when the window first misses both starters while the item is enabled.
    public var switchedAt: Date?
    /// The run already in progress before asking for the switch belongs to the previous starter.
    public var starterRuns: Int?
    /// A window can disappear on either side of the launchd request. Charge
    /// the attempt before sending it, even if its delivery will never be known.
    public var starterRestarts: Int?
    public var starterRestartAt: Date?
    /// Set before a bounded swap-back so a window can finish the registration after an interruption.
    public var restoreStarter: Bool?
    /// The restored window saw an enabled item and may already have unregistered it.
    public var registrationStarted: Bool?
    /// The staging folder holding the other copy: its name in this installation's `update-staging`, its device (only
    /// recorded, `UpdateStaging.disk`) and inode, and the app's name inside its `unpacked` (round 1, finding 4). The other
    /// copy is only ever there.
    public var stagingName = ""
    public var stagingDevice: Int64 = -1
    public var stagingInode: UInt64 = 0
    public var appName = ""

    public var unfinished: Bool { ![.complete, .rolledBack, .damaged].contains(phase) }
    /// Its staging folder is kept: while the transaction is unfinished, and once damaged (it may hold the only copy left)
    /// until a repair accounts for it (round 1, finding 5).
    public var protectsStaging: Bool { unfinished || (phase == .damaged && overtaken != true) }
}

/// `update.json`, beside `update.lock` in the app's support folder.
public enum UpdateTransactionFile {
    public static func url(_ paths: HostPaths) -> URL { paths.support.appendingPathComponent("update.json") }
    public static func read(_ paths: HostPaths) -> Stored<UpdateTransaction> {
        let record = JSONFile.read(UpdateTransaction.self, at: url(paths))
        if case .value(let t) = record, (t.previous == nil) == (t.replacement == nil) { return .notKnown }
        return record
    }
    @discardableResult public static func write(_ t: UpdateTransaction, _ paths: HostPaths) -> Bool {
        let saved = JSONFile.write(t, to: url(paths))
        #if DRIVER
        if saved { VMRun.interrupt(t.phase.rawValue) }
        #endif
        return saved
    }
}

/// What is at a path: a bundle's two CDHashes, nothing, or something that cannot be told.
public enum UpdateIdentity {
    public struct Pair: Codable, Equatable, Sendable {
        public var app: String
        public var starter: String
        public init(app: String, starter: String) { self.app = app; self.starter = starter }
    }

    public enum Look: Equatable, Sendable {
        case pair(Pair)
        case absent
        case unknown
    }

    /// The bundle at `app`: its own CDHash and its starter's, each read from a signature that validates (a copy whose
    /// contents no longer match its signature is not that build).
    public static func at(_ app: URL, starterPath: String = UpdateStagedCheck.starterPath) -> Look {
        var st = stat()
        if lstat(app.path, &st) != 0 { return errno == ENOENT ? .absent : .unknown }
        guard st.st_mode & S_IFMT == S_IFDIR, let appHash = cdhash(app), let starterHash = cdhash(app.appendingPathComponent(starterPath))
        else { return .unknown }
        return .pair(Pair(app: appHash, starter: starterHash))
    }

    /// The CDHash of the code at `url`, once its signature validates (nil otherwise).
    public static func cdhash(_ url: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        let flags = SecCSFlags(rawValue: UInt32(kSecCSStrictValidate) | UInt32(kSecCSCheckAllArchitectures) | UInt32(kSecCSCheckNestedCode))
        guard SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)), &info) == errSecSuccess,
              let dict = info as? [String: Any], let unique = dict[kSecCodeInfoUnique as String] as? Data else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
    }
}

/// Proofs A and B (§8.6): the new starter and the new window, each started as a child of the updater. Tests stand in.
public struct UpdateProofs: Sendable {
    /// Proof A: the new bundle's starter, `--selftest`, exits 0.
    public var starter: @Sendable (_ app: URL) -> Bool
    /// Proof B: the new window, `--update-verify <txn>`: alive while its live image is checked (the new app CDHash and
    /// the app requirement), then it reports the transaction-bound result and exits 0.
    public var window: @Sendable (_ app: URL, _ txn: String, _ expectedAppCDHash: String, _ requirement: String) -> Bool
    public init(starter: @escaping @Sendable (URL) -> Bool, window: @escaping @Sendable (URL, String, String, String) -> Bool) {
        self.starter = starter; self.window = window
    }

    public static let limit: TimeInterval = 60
}

/// What recovery found (§8.6 "Recovery: by what is actually at both paths").
public enum UpdateRecovery: Equatable, Sendable {
    /// No unfinished transaction of this installation, or `update.lock` is held by a live updater (recovery never acts
    /// then), or a step to retry at the next start.
    case nothing
    /// The exchange happened: continue from the proofs.
    case proofsAgain
    /// The previous copy is installed: the other copy is removed after it is checked, and the transaction is rolled back.
    case rolledBack
    /// Proofs passed: waiting for the new starter (proof C), the previous copy kept.
    case awaitingStarter
    /// Neither copy is one of the two: nothing is touched.
    case damaged

    /// The decision, from the record and what is at the two paths (the recorded phase only tells which stage).
    public static func decide(_ t: UpdateTransaction, installed: UpdateIdentity.Look, other: UpdateIdentity.Look) -> UpdateRecovery {
        guard t.unfinished else { return .nothing }
        guard let build = t.previous else { return .damaged } // A replacement needs the filesystem identity too.
        let new = t.new.pair, previous = build.pair
        switch (installed, other) {
        case (.pair(new), .pair(previous)), (.pair(new), .absent) where t.phase == .switched:
            // The exchange happened (whatever phase was written). Once proofs A and B passed, only proof C is left.
            return t.phase == .verified || t.phase == .switched ? .awaitingStarter : .proofsAgain
        case (.pair(previous), .pair(new)), (.pair(previous), .absent):
            return .rolledBack
        default:
            return .damaged
        }
    }
}

/// A rename's outcome, with its durability (round 1, finding 8): `unsure` is a rename that happened while flushing its
/// folders failed, so a power loss could still undo it. No terminal phase is recorded on it: recovery decides later by
/// what is at the two paths.
public enum ExchangeResult: Equatable, Sendable { case failed, done, unsure, expired }

/// Runs the swap (§8.6) for a checked staged copy, proves it, and swaps back when a proof fails; and recovers an
/// unfinished one at a later start. The caller of `swap` holds `update.lock` (from the final check, §18 N6) and shows it
/// by passing the hold; `recover` takes it itself and does nothing while a live updater holds it.
public final class UpdateSwapper: @unchecked Sendable {
    public let paths: HostPaths
    public let policy: UpdatePolicy
    public let proofs: UpdateProofs
    let now: () -> Date
    var identity: @Sendable (URL) -> UpdateIdentity.Look = { UpdateIdentity.at($0) }
    var isThisProcess: @Sendable (String, String) -> Bool = { UpdateProofs.thisProcess($0, $1) }
    /// Tests only: stops at a named point, as if the app were killed there.
    var stopAt: ((String) -> Bool)?

    public init(paths: HostPaths, policy: UpdatePolicy, proofs: UpdateProofs, now: @escaping () -> Date = Date.init) {
        self.paths = paths; self.policy = policy; self.proofs = proofs; self.now = now
    }

    public enum Result: Equatable, Sendable {
        /// Proofs A and B passed and "verified" is recorded: the switch follows.
        case verified(txn: String)
        /// The previous copy is installed again (a proof failed, or the exchange did not happen), and that is recorded.
        case rolledBack(String)
        /// Neither copy could be told to be one of the two: nothing more is touched.
        case damaged
        /// Nothing was replaced, or what was done is left for recovery to finish (the record says what is unfinished).
        case failed(String)
    }

    private func stops(_ point: String) -> Bool { stopAt?(point) ?? false }

    /// The swap of `staged` with the app at `installed` (the app's own bundle). `running` is the installed build's version
    /// and sequence (the CDHashes are read from the installed copy itself).
    public func swap(_ staged: StagedUpdate, installed: URL, runningVersion: String, runningSequence: Int, holding lock: UpdateLockHold) -> Result {
        exchange(staged, installed: installed, running: (runningVersion, runningSequence), damaged: nil, holding: lock)
    }

    public func swap(_ staged: StagedUpdate, installed: URL, holding lock: UpdateLockHold,
                     step: OwnerUpdates.Wanted, txn: String, beforeDeadline: () -> Bool) -> Result {
        guard step.valid, UUID(uuidString: txn)?.uuidString.lowercased() == txn else { return .failed("record") }
        return exchange(staged, installed: installed, running: (policy.buildVersion, policy.buildSequence),
                        damaged: nil, holding: lock, reservation: (step, txn), fresh: beforeDeadline)
    }

    /// The caller has just rechecked damage and eligibility under this hold. There is no previous build to trust.
    func replace(_ staged: StagedUpdate, installed: URL, damaged: PlacementObject, holding lock: UpdateLockHold,
                 fresh: () -> Bool) -> Result {
        exchange(staged, installed: installed, running: nil, damaged: damaged, holding: lock, fresh: fresh)
    }

    private func exchange(_ staged: StagedUpdate, installed: URL, running: (String, Int)?, damaged: PlacementObject?,
                          holding lock: UpdateLockHold, reservation: (step: OwnerUpdates.Wanted, txn: String)? = nil,
                          fresh check: () -> Bool = { true }) -> Result {
        // The hold is this installation's, and this swap uses it alone from the record's first read to its last write
        // (round 2, finding 2): a second swap on the same hold, or a hold of another support folder, does nothing.
        guard lock.claim(for: paths) else { return .failed("lock") }
        defer { lock.unclaim() }
        let record = UpdateTransactionFile.read(paths)
        guard !record.isNotKnown else { return .failed("record_unreadable") }
        if record.value?.awaitingReceipt(paths) == true { return .failed("unfinished") }
        var retained = record.value?.retained ?? []
        if let earlier = record.value, earlier.protectsStaging {
            guard damaged != nil, earlier.installed == installed.path else { return .failed("unfinished") }
            if earlier.replacement == nil {
                retained.append(.init(name: earlier.stagingName, device: earlier.stagingDevice, inode: earlier.stagingInode))
            }
        }
        let previous: UpdateTransaction.Build?
        if let running {
            guard case .pair(let pair) = identity(installed) else { return .failed("installed_unknown") }
            previous = .init(appCDHash: pair.app, starterCDHash: pair.starter, version: running.0, sequence: running.1)
        } else {
            guard let damaged, PlacementObject.at(installed) == damaged,
                  staged.folder.deletingLastPathComponent().path == UpdateStaging.placementRoot(installed).path else {
                return .failed("installed_changed")
            }
            previous = nil
        }
        guard staged.staging.stillHere() else { return .failed("staging_moved") }
        let m = staged.manifest
        var t = UpdateTransaction(txn: reservation?.txn ?? UUID().uuidString.lowercased(), previous: previous, replacement: damaged,
                                  new: .init(appCDHash: m.appCDHash, starterCDHash: m.starterCDHash, version: m.version, sequence: m.sequence),
                                  installed: installed.path, other: staged.app.path, phase: .prepared, started: now())
        t.intent_id = reservation?.step.id
        t.step_gen = reservation?.step.stepGen
        t.retained = retained.isEmpty ? nil : retained
        t.stagingName = staged.staging.name
        t.stagingDevice = staged.staging.device
        t.stagingInode = staged.staging.inode
        t.appName = staged.app.lastPathComponent
        guard UpdateTransactionFile.write(t, paths) else { return .failed("record") }
        // A self-copy has no general staging sweep. From the first durable record, recovery
        // alone can decide which of two identically signed directories is safe to remove.
        if damaged != nil { staged.staging.transferToTransaction() }
        if stops("prepared") { return .failed("stopped") }
        // Immediately before the exchange: the staged copy is still the manifest's build, and the installed one still the
        // recorded previous build (round 1, finding 1). Nothing has moved yet when either is not.
        func unchanged() -> Bool {
            if let damaged { return PlacementObject.at(installed) == damaged }
            guard let previous else { return false }
            return identity(installed) == .pair(previous.pair)
        }
        // Signature validation and the prepared write can outlast the decision.
        func fresh() -> Bool {
            let valid = check()
            if !valid, reservation != nil { t.expiredBeforeExchange = true }
            return valid
        }
        guard staged.staging.stillHere(), identity(staged.app) == .pair(t.new.pair), unchanged(), fresh() else {
            t.phase = .rolledBack
            if UpdateTransactionFile.write(t, paths), damaged != nil { _ = cleanReplacement(t) }
            return .failed(t.expiredBeforeExchange == true ? "expired" : "staged_changed")
        }
        // From here the staging folder is the transaction's: its record keeps it, and discarding the staged copy no
        // longer removes it (round 1, finding 3).
        staged.staging.transferToTransaction()
        // The exchange: one rename that swaps the staged app and the installed one, relative to their open folders.
        switch staged.staging.exchangeUnpacked(staged.app.lastPathComponent, with: installed, intoEmptyPath: damaged == .absent,
                                               beforeRename: { reservation == nil || check() }) {
        case .expired:
            t.expiredBeforeExchange = true
            t.phase = .rolledBack
            UpdateTransactionFile.write(t, paths)
            return .failed("expired")
        case .failed:
            t.phase = .rolledBack
            if UpdateTransactionFile.write(t, paths), damaged != nil { _ = cleanReplacement(t) }
            return .failed("exchange")
        case .unsure:
            // Done, but not surely lasting: "prepared" stays, and recovery decides by what is at the two paths.
            return .failed("durability")
        case .done:
            break
        }
        #if DRIVER
        VMRun.interrupt("swapped")
        #endif
        if stops("swapped") { return .failed("stopped") }
        t.phase = .exchanged
        guard UpdateTransactionFile.write(t, paths) else { return .failed("record") }
        if stops("exchanged") { return .failed("stopped") }
        return prove(&t)
    }

    /// Proofs A and B on what is installed now; a failure swaps back. "verified" counts only once it is recorded
    /// (round 1, note): the switch may follow only a durable record.
    func prove(_ t: inout UpdateTransaction) -> Result {
        let app = URL(fileURLWithPath: t.installed)
        func isNew(_ record: UpdateTransaction) -> Bool {
            if let damaged = record.replaced {
                guard let object = PlacementObject.at(app), object != damaged else { return false }
            }
            return identity(app) == .pair(record.new.pair)
        }
        guard isNew(t) else { return swapBack(&t, reason: "identity") }
        guard proofs.starter(app) else { return swapBack(&t, reason: "proof_a") }
        #if DRIVER
        VMRun.proved("A")
        #endif
        if t.replacement != nil, !isNew(t) { return swapBack(&t, reason: "identity") }
        guard proofs.window(app, t.txn, t.new.appCDHash, policy.appRequirement) else { return swapBack(&t, reason: "proof_b") }
        #if DRIVER
        VMRun.proved("B")
        #endif
        if t.replacement != nil, !isNew(t) { return swapBack(&t, reason: "identity") }
        t.phase = .verified
        guard UpdateTransactionFile.write(t, paths) else { return .failed("record") }
        return .verified(txn: t.txn)
    }

    /// The previous copy put back, only while its recorded identity is still what is at the other copy's place in this
    /// installation's staging folder; repeated, a swap-back that finds the previous copy installed does nothing more.
    func swapBack(_ t: inout UpdateTransaction, reason: String) -> Result {
        let installed = URL(fileURLWithPath: t.installed)
        if let damaged = t.replaced { return undoReplacement(&t, damaged, reason: reason) }
        if UpdateIdentity.at(installed) == .pair(t.previous.pair) { return finishRollback(&t, reason: reason) }
        guard UpdateIdentity.at(installed) == .pair(t.new.pair), otherLook(t) == .pair(t.previous.pair) else {
            t.phase = .damaged
            UpdateTransactionFile.write(t, paths)
            return .damaged
        }
        switch exchangeBack(t) {
        case .failed, .expired:
            // Nothing moved: the record stays unfinished, and the next start tries again by what is there.
            return .failed("swap_back")
        case .unsure:
            return .failed("durability")
        case .done:
            break
        }
        t.swapBacks += 1
        return finishRollback(&t, reason: reason)
    }

    /// "rolled back" recorded, then this transaction's own staging folder removed (round 1, finding 5): no other.
    func finishRollback(_ t: inout UpdateTransaction, reason: String) -> Result {
        t.phase = .rolledBack
        guard UpdateTransactionFile.write(t, paths) else { return .failed("record") }
        removeOwnStaging(t)
        return .rolledBack(reason)
    }

    /// At a start of the app or the starter, with `installed` its own bundle: an unfinished transaction of this
    /// installation (its installed path is this one's; round 1, finding 4), with `update.lock` free, is carried on from
    /// what is actually at the two paths. A record of another installation is left as it is. Verification children never
    /// get here (they exit before anything else).
    public func recover(installed: URL) -> UpdateRecovery {
        guard let hold = UpdateLockHold.take(paths, limit: 0) else { return .nothing }
        defer { hold.release() }
        guard hold.claim(for: paths) else { return .nothing }
        defer { hold.unclaim() }
        return recoverLocked(installed: installed)
    }

    /// The window keeps the same lock from recovery through its first look for proof C.
    func recover(installed: URL, holding hold: UpdateLockHold) -> UpdateRecovery? {
        guard hold.claim(for: paths) else { return nil }
        defer { hold.unclaim() }
        return recoverLocked(installed: installed)
    }

    private func recoverLocked(installed: URL) -> UpdateRecovery {
        guard case .value(var t) = UpdateTransactionFile.read(paths), t.unfinished, t.installed == installed.path else { return .nothing }
        let decision = recoveryDecision(t)
        // What recovery acts on is made lasting first (round 2, finding 1, and the note on the "verified" write): the record
        // it read, and both folders a rename of this swap touched. A flush that fails leaves everything as it is (the
        // record unfinished, both copies kept) for the next start.
        if decision != .nothing, decision != .damaged, !durable(t) { return .nothing }
        switch decision {
        case .nothing, .awaitingStarter:
            return decision
        case .proofsAgain:
            switch prove(&t) {
            case .verified: return .awaitingStarter
            case .rolledBack: return .rolledBack
            case .damaged: return .damaged
            case .failed: return .nothing
            }
        case .rolledBack:
            return finishRollback(&t, reason: "recovered") == .rolledBack("recovered") ? .rolledBack : .nothing
        case .damaged:
            t.phase = .damaged
            UpdateTransactionFile.write(t, paths)
            return .damaged
        }
    }

    /// This transaction's `unpacked`, inside its staging folder in this installation's `update-staging`: each step opened
    /// through no link, the staging folder checked by its recorded inode and by being on the disk of `update-staging` (round 2,
    /// finding 4: identification and the swap-back reach the other copy the same way).
    enum Unpacked { case open(Int32), absent, unknown }
    func openUnpacked(_ t: UpdateTransaction) -> Unpacked {
        guard !t.stagingName.isEmpty, !t.appName.isEmpty, !t.stagingName.contains("/"), !t.appName.contains("/") else { return .unknown }
        guard ![".", ".."].contains(t.stagingName), ![".", ".."].contains(t.appName) else { return .unknown }
        guard let root = stagingRoot(t) else {
            if t.replacement != nil, PlacementObject.at(UpdateStaging.placementRoot(URL(fileURLWithPath: t.installed))) == .absent {
                return .absent
            }
            return .unknown
        }
        defer { close(root) }
        let folder = openat(root, t.stagingName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return errno == ENOENT ? .absent : .unknown }
        defer { close(folder) }
        var st = stat()
        guard fstat(folder, &st) == 0, Int64(st.st_dev) == UpdateStaging.disk(of: root), UInt64(st.st_ino) == t.stagingInode else { return .unknown }
        let unpacked = openat(folder, "unpacked", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard unpacked >= 0 else { return errno == ENOENT ? .absent : .unknown }
        return .open(unpacked)
    }

    /// What is at the other copy's place, reached as `openUnpacked` reaches it: the app there must be a real folder (a
    /// link in its place, or on the way, is not the other copy).
    func otherLook(_ t: UpdateTransaction) -> UpdateIdentity.Look {
        let unpacked: Int32
        switch openUnpacked(t) {
        case .absent: return .absent
        case .unknown: return .unknown
        case .open(let fd): unpacked = fd
        }
        defer { close(unpacked) }
        var st = stat()
        guard fstatat(unpacked, t.appName, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT ? .absent : .unknown }
        guard st.st_mode & S_IFMT == S_IFDIR, let base = Self.folderPath(unpacked) else { return .unknown }
        return identity(URL(fileURLWithPath: base).appendingPathComponent(t.appName))
    }

    /// The path of an open folder, as the system names it now.
    static func folderPath(_ fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
        return String(cString: buffer)
    }

    /// The swap-back's rename: the other copy and the installed app trade places, relative to their folders.
    func exchangeBack(_ t: UpdateTransaction) -> ExchangeResult {
        guard case .open(let unpacked) = openUnpacked(t) else { return .failed }
        defer { close(unpacked) }
        let installed = URL(fileURLWithPath: t.installed)
        let parent = open(installed.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { return .failed }
        defer { close(parent) }
        return UpdateStaging.swapEntries(unpacked, t.appName, parent, installed.lastPathComponent)
    }

    /// The record and both folders a rename of this swap touched, flushed: the support folder, the installed app's folder,
    /// and this transaction's `unpacked` when it is still there. False when any flush fails or a folder cannot be opened.
    func durable(_ t: UpdateTransaction) -> Bool {
        guard let support = UpdateStaging.openFolder(paths.support.path) else { return false }
        defer { close(support) }
        let installed = URL(fileURLWithPath: t.installed)
        let parent = open(installed.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { return false }
        defer { close(parent) }
        var ok = UpdateStaging.syncFolder(support) && UpdateStaging.syncFolder(parent)
        switch openUnpacked(t) {
        case .open(let unpacked):
            ok = UpdateStaging.syncFolder(unpacked) && ok
            close(unpacked)
        case .absent: break
        case .unknown:
            // No rollback to a previous build is possible after a replacement. An ambiguous
            // staging path is kept and reported at proof C, never followed.
            if t.replacement == nil || identity(installed) != .pair(t.new.pair) { ok = false }
        }
        return ok
    }

    /// After proof C only, the previous copy may go. A rollback may remove only the new one.
    func removeOwnStaging(_ t: UpdateTransaction) {
        if t.replacement != nil {
            _ = cleanReplacement(t)
            return
        }
        let expected = t.phase == .complete ? t.previous.pair : t.new.pair
        switch otherLook(t) {
        case .pair(expected), .absent: break
        default: return
        }
        guard let root = UpdateStaging.openRoot(paths, create: false) else { return }
        defer { close(root) }
        guard let disk = UpdateStaging.disk(of: root) else { return }
        _ = UpdateStaging.removeTree(root, t.stagingName, expect: (disk, t.stagingInode))
    }
}

extension UpdateProofs {
    /// Whether the running program is that build, whatever is at its path now.
    static func thisProcess(_ hash: String, _ requirement: String) -> Bool {
        guard let image = Proc.image(of: getpid()) else { return false }
        return liveImage(image, expectedCDHash: hash, requirement: requirement)
    }

    /// The real proofs: the new bundle's own programs, each run under a guard (the updater's own program, `ProofGuard`) with
    /// a fixed environment, bounded by a deadline nothing extends. The guard's program is looked up as each guard starts:
    /// after the exchange the updater's old path names the new program, while the running file has moved with the previous
    /// copy (round 5, note). Without a guard program, no proof runs (it fails).
    public static func system(guardProgram: @escaping @Sendable () -> String? = { ProofGuard.ownProgram() }) -> UpdateProofs {
        UpdateProofs(
            starter: { app in starterExit(app, checkBackground: false, guardProgram: guardProgram()) == 0 },
            window: { app, txn, expected, requirement in
                guard let guardProgram = guardProgram() else { return false }
                return UpdateProofs.verifyWindow(app.appendingPathComponent("Contents/MacOS/Briglia"), arguments: ["--update-verify", txn] + UpdateProofs.within(),
                                                 txn: txn, expectedCDHash: expected, requirement: requirement, guardProgram: guardProgram)
            })
    }

    static func starterExit(_ app: URL, checkBackground: Bool, guardProgram: String?) -> Int32? {
        guard let guardProgram else { return nil }
        let arguments = ["--selftest"] + within() + (checkBackground ? ["--check-background"] : [])
        let child = ProofChild(app.appendingPathComponent(UpdateStagedCheck.starterPath).path, arguments,
                               limit: limit, guardProgram: guardProgram)
        guard child.start(input: nil, output: nil) else { return nil }
        return child.waitExit()
    }

    /// The deadline the child keeps by itself (round 2, finding 5): `--within <seconds>`, the proof's own limit. The child
    /// ends itself then, and at once when its updater is gone (`ProofDeadline`), whatever becomes of the updater.
    static func within(_ limit: TimeInterval = UpdateProofs.limit) -> [String] { ["--within", String(Int(limit.rounded(.up)))] }

    /// Proof B: the child says `ready <txn>`, stays alive while its live image (by audit token) is checked against the
    /// expected CDHash and the requirement, is told `checked`, says `ok <txn>`, and exits 0, all before its deadline. A
    /// child that ends early is a failed proof, never a broken pipe (round 1, finding 6); one that outlives the deadline is
    /// killed and fails it, whatever the check was doing (finding 7). The child is ended before this returns.
    static func verifyWindow(_ executable: URL, arguments: [String], txn: String, expectedCDHash: String, requirement: String,
                             limit: TimeInterval = UpdateProofs.limit, guardProgram: String) -> Bool {
        var toChild: [Int32] = [-1, -1], fromChild: [Int32] = [-1, -1]
        guard pipe(&toChild) == 0 else { return false }
        guard pipe(&fromChild) == 0 else { close(toChild[0]); close(toChild[1]); return false }
        for fd in [toChild[1], fromChild[0]] { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        // A write to a child that has gone answers EPIPE here, never a signal: without that, no child is started.
        guard fcntl(toChild[1], F_SETNOSIGPIPE, 1) == 0 else {
            for fd in toChild + fromChild { close(fd) }
            return false
        }
        let child = ProofChild(executable.path, arguments, limit: limit, guardProgram: guardProgram)
        let started = child.start(input: toChild[0], output: fromChild[1])
        close(toChild[0]); close(fromChild[1])
        defer { close(toChild[1]) }
        guard started else { close(fromChild[0]); return false }
        let lines = LineReader(FileHandle(fileDescriptor: fromChild[0], closeOnDealloc: true))
        func fail() -> Bool { child.end(); return false }
        guard lines.next(until: child.deadline) == "ready \(txn)" else { return fail() }
        // The live image, while the child is alive: the one its guard started and reported (PID and image version, read
        // again here by audit token), its CDHash and the app requirement.
        guard let image = child.proofImage(), liveImage(image, expectedCDHash: expectedCDHash, requirement: requirement),
              !child.expired, DispatchTime.now() < child.deadline else { return fail() }
        guard writeAll(toChild[1], "checked\n") else { return fail() }
        guard lines.next(until: child.deadline) == "ok \(txn)" else { return fail() }
        return child.waitExit() == 0
    }

    /// The whole line written, or false (a closed reader is EPIPE, not a signal: the descriptor has `F_SETNOSIGPIPE`).
    static func writeAll(_ fd: Int32, _ text: String) -> Bool {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR { continue }; return false }
            offset += n
        }
        return true
    }

    /// The running code of `image`, by its audit token: valid, satisfying `requirement`, with the expected CDHash.
    static func liveImage(_ image: Proc.Image, expectedCDHash: String, requirement: String) -> Bool {
        guard image.token.count == 8 else { return false }
        let tokenData = image.token.withUnsafeBufferPointer { Data(buffer: $0) }
        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit: tokenData] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return false }
        var req: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess, let req,
              SecCodeCheckValidity(code, [], req) == errSecSuccess else { return false }
        // The running code's own signing information (a dynamic code object, which the call also takes): its CDHash as
        // the kernel loaded it, not whatever is on disk now.
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation) | UInt32(kSecCSDynamicInformation))
        guard SecCodeCopySigningInformation(unsafeBitCast(code, to: SecStaticCode.self), flags, &info) == errSecSuccess,
              let dict = info as? [String: Any], let unique = dict[kSecCodeInfoUnique as String] as? Data else { return false }
        return unique.map { String(format: "%02x", $0) }.joined() == expectedCDHash
    }

    /// Reads lines from a pipe on a thread of its own; `next` gives the next one only while the deadline has not passed.
    final class LineReader: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        private var lines: [String] = []
        private var ended = false
        private let arrived = DispatchSemaphore(value: 0)

        init(_ handle: FileHandle) {
            Thread.detachNewThread { [self] in
                while true {
                    let chunk = handle.availableData
                    lock.lock()
                    if chunk.isEmpty { ended = true; lock.unlock(); arrived.signal(); break }
                    buffer.append(chunk)
                    while let nl = buffer.firstIndex(of: 0x0A) {
                        lines.append(String(decoding: buffer[buffer.startIndex ..< nl], as: UTF8.self))
                        buffer.removeSubrange(buffer.startIndex ... nl)
                    }
                    if buffer.count > 1 << 16 { buffer.removeAll() }
                    lock.unlock()
                    arrived.signal()
                }
            }
        }

        /// The next line, or nil when the deadline has passed (a line already queued included), or the pipe ended.
        func next(until deadline: DispatchTime) -> String? {
            while true {
                if DispatchTime.now() >= deadline { return nil }
                lock.lock()
                if !lines.isEmpty { let line = lines.removeFirst(); lock.unlock(); return line }
                let over = ended
                lock.unlock()
                if over { return nil }
                if arrived.wait(timeout: deadline) == .timedOut { return nil }
            }
        }
    }
}

/// The guard of one proof (B6 part 2b-ii-a round 4, findings 1–4). A proof's child is never the updater's own: the
/// updater starts its own program (the very file it runs from) as the guard, in a process group of its own, and the guard
/// starts the proof's program as its child in that group. The guard ends the whole group (the child and itself) at the
/// proof's deadline, or at once when the updater is gone, from a watch on a thread of its own that is armed before the
/// child exists. So a child stalled anywhere (its first launch, its loader, before any entry point of ours) is ended on
/// time whatever becomes of the updater, with or without a starter running, and nothing is written down or looked for
/// afterwards. The deadline is the updater's own, on the same monotonic clock (`DispatchTime`'s, `CLOCK_UPTIME_RAW`),
/// never a wall clock. The updater keeps its own watchdog on the group; the child keeps its own alarm (`ProofDeadline`).
public enum ProofGuard {
    public static let mode = "--proof-guard"
    /// The guard's exit when the child could not be started, or did not exit by itself.
    public static let failed: Int32 = 71

    /// The program the updater runs from (its running image's file, by `proc_pidpath`): the guard of its proofs. nil when
    /// it cannot be had (then no proof runs).
    public static func ownProgram() -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(getpid(), &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = String(cString: buffer)
        return path.hasPrefix("/") ? path : nil
    }

    /// The guard's arguments: the deadline (`DispatchTime` nanoseconds), the updater's PID, the proof's program and its
    /// arguments.
    static func arguments(deadline: DispatchTime, updater: pid_t, executable: String, _ arguments: [String]) -> [String] {
        [mode, String(deadline.uptimeNanoseconds), String(updater), executable] + arguments
    }

    /// `<deadline> <updater> <program> <arguments…>` (after `mode`). Never returns: the guard exits with the child's own
    /// exit code once the child exits by itself, `failed` when it could not start it or the child ended by a signal, and
    /// is ended with its group at the deadline or when the updater is gone.
    public static func run(_ arguments: [String]) -> Never {
        guard arguments.count >= 3, let deadline = UInt64(arguments[0]), let updater = pid_t(arguments[1]), updater > 1 else { _exit(failed) }
        // A pipe whose reader is gone (its updater ended) makes a write fail here, never ends the guard by a signal (B6
        // round 5, finding 1). The child gets every signal back at its default (`POSIX_SPAWN_SETSIGDEF`).
        signal(SIGPIPE, SIG_IGN)
        // Descriptor 3 is the updater's report pipe only when it was given one: nothing opened here may be taken for it.
        let reportGiven = fcntl(3, F_GETFD) != -1
        if reportGiven { _ = fcntl(3, F_SETNOSIGPIPE, 1) }
        // A process group of its own, or nothing at all: ending the group must never reach anyone else.
        _ = setpgid(0, 0)
        guard getpgrp() == getpid() else { _exit(failed) }
        // The updater, watched from here on. One that has already gone (this process then has another parent) starts
        // nothing.
        let queue = kqueue()
        guard queue >= 0 else { _exit(failed) }
        var change = kevent(ident: UInt(updater), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                            fflags: NOTE_EXIT, data: 0, udata: nil)
        guard kevent(queue, &change, 1, nil, 0, nil) == 0, getppid() == updater else { _exit(failed) }
        Thread.detachNewThread { watch(queue: queue, updater: updater, deadline: deadline) }
        // The proof's program, in this group: standard input and output as the updater gave them, standard error to
        // `/dev/null`, nothing else (descriptor 3, the report, is not the child's), every signal at its default.
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { _exit(failed) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var none = sigset_t(); sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        var all = sigset_t(); sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { _exit(failed) }
        posix_spawn_file_actions_addinherit_np(&actions, 0)
        posix_spawn_file_actions_addinherit_np(&actions, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let program = arguments[2]
        let childArguments: [String] = [program] + Array(arguments.dropFirst(3))
        let environment: [String] = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C", "LC_ALL=C"]
        let argv: [UnsafeMutablePointer<CChar>?] = childArguments.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) } + [nil]
        var child: pid_t = 0
        let rc = posix_spawn(&child, program, &actions, &attr, argv, envp)
        guard rc == 0, child > 0 else { _exit(failed) }
        // Reported to the updater on descriptor 3, then closed: the child and the version of its image (the guard is its
        // parent and has not reaped it, so the PID is still the child's).
        if reportGiven {
            let version = Proc.image(of: child).map { String($0.version) } ?? "-"
            let line = Array("child \(child) \(version)\n".utf8)
            let written = line.withUnsafeBytes { write(3, $0.baseAddress, $0.count) }
            close(3)
            // Not written: the updater is gone (or its pipe is). The proof has no one left to report to: the group ends.
            if written != line.count { kill(0, SIGKILL); _exit(failed) }
        }
        // The proof's pipes are the child's alone now: their ends close when the child's do.
        let null = open("/dev/null", O_RDWR)
        if null >= 0 { _ = dup2(null, 0); _ = dup2(null, 1); if null > 2 { close(null) } }
        var status: Int32 = 0
        while waitpid(child, &status, 0) == -1 { if errno != EINTR { _exit(failed) } }
        _exit((status & 0x7f) == 0 ? (status >> 8) & 0xff : failed)
    }

    /// The guard's watch: at the deadline, at the updater's end, or when the watch itself fails, the whole group ends.
    private static func watch(queue: Int32, updater: pid_t, deadline: UInt64) -> Never {
        while true {
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            if now >= deadline || getppid() != updater { break }
            let wait = min(deadline - now, 1_000_000_000)
            var timeout = timespec(tv_sec: Int(wait / 1_000_000_000), tv_nsec: Int(wait % 1_000_000_000))
            var event = kevent()
            let n = kevent(queue, nil, 0, &event, 1, &timeout)
            if n > 0 { break }                                  // the updater has ended
            if n < 0, errno != EINTR { break }                  // no watch: the group ends rather than run unwatched
        }
        kill(0, SIGKILL)                                        // this group only: the child, and the guard itself
        _exit(failed)
    }
}

/// The deadline a proof's child keeps by itself (B6 part 2b-ii-a round 2, finding 5). The updater's watchdog lives in the
/// updater; if the updater ends (a crash), its child must not run on. So the child, as the first thing it does, asks the
/// system to end it at the deadline (`alarm`: SIGALRM, whose default ends the process; the spawn reset every signal to
/// its default and unblocked them all), and ends itself at once when its updater is gone (the updater's exit, by kqueue;
/// a parent already gone is seen as launchd's PID, or as the kqueue refusing it). `--within <seconds>` is the proof's
/// limit, never more than `UpdateProofs.limit`; without it, `UpdateProofs.limit`.
public enum ProofDeadline {
    public static let exitCode: Int32 = 70

    public static func arm(_ arguments: [String]) {
        let given = arguments.firstIndex(of: "--within").flatMap { i in i + 1 < arguments.count ? UInt32(arguments[i + 1]) : nil }
        let cap = UInt32(UpdateProofs.limit.rounded(.up))
        signal(SIGALRM, SIG_DFL)
        alarm(max(1, min(given ?? cap, cap)))
        let parent = getppid()
        guard parent > 1 else { _exit(exitCode) }
        let queue = kqueue()
        guard queue >= 0 else { return }                    // the alarm still holds
        var change = kevent(ident: UInt(parent), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                            fflags: NOTE_EXIT, data: 0, udata: nil)
        guard kevent(queue, &change, 1, nil, 0, nil) == 0 else { _exit(exitCode) }
        Thread.detachNewThread {
            var event = kevent()
            while kevent(queue, nil, 0, &event, 1, nil) == -1, errno == EINTR {}
            _exit(exitCode)
        }
    }

    #if DEBUG
    /// Tests only (never in a release build): the proof child stalls after arming, as a child stuck in its proof would.
    public static func stallForTests() {
        guard ProcessInfo.processInfo.environment["BRIGLIA_TEST_PROOF_STALL"] == "1" else { return }
        while true { pause() }
    }
    #endif
}

/// A proof's child (round 1, finding 7; round 4): run under its guard (`ProofGuard`), which the updater starts with a fixed
/// environment as the leader of a process group of its own, bounded by a monotonic deadline that nothing extends. The
/// guard ends the group at that deadline, or when the updater is gone; the updater's own watchdog ends the group at the
/// same deadline whatever the verifier is doing, and the proof then fails. The guard is the updater's own child: its end
/// is awaited without reaping it (`waitid` with `WNOWAIT`), and only while it is not reaped (so its PID, the group's id,
/// cannot be anyone else's) is the group signalled, under one lock. Before the guard is reaped, whatever is left of its
/// group is ended too (a guard that crashed leaves no child behind).
final class ProofChild: @unchecked Sendable {
    let executable: String
    let arguments: [String]
    let deadline: DispatchTime
    let guardProgram: String
    /// The guard's PID: the id of the proof's process group.
    private(set) var pid: pid_t = 0
    private let lock = NSLock()
    private var exitedFlag = false
    private var expiredFlag = false
    /// The guard's exit status as `waitpid` gave it (the child's own exit code passed on); nil when it could not be had.
    private var status: Int32?
    private let reaped = DispatchSemaphore(value: 0)
    private var watchdog: DispatchSourceTimer?
    /// The guard's report: the child's PID and image version.
    private var report: UpdateProofs.LineReader?

    init(_ executable: String, _ arguments: [String], limit: TimeInterval, guardProgram: String) {
        self.executable = executable
        self.arguments = arguments
        self.guardProgram = guardProgram
        deadline = .now() + limit
    }

    /// Ended by the watchdog at the deadline (its proof has failed).
    var expired: Bool { lock.lock(); defer { lock.unlock() }; return expiredFlag }

    /// Starts the guard and, through it, the child, with `input` and `output` as the child's standard input and output
    /// (nil: `/dev/null`); standard error goes to `/dev/null`. False when the guard could not start.
    func start(input: Int32?, output: Int32?) -> Bool {
        var reportPipe: [Int32] = [-1, -1]
        guard pipe(&reportPipe) == 0 else { return false }
        _ = fcntl(reportPipe[0], F_SETFD, FD_CLOEXEC)
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { close(reportPipe[0]); close(reportPipe[1]); return false }
        defer { posix_spawnattr_destroy(&attr) }
        // The guard leads a process group of its own from its first instruction (its PID is the group's id).
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)
        var none = sigset_t(); sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        var all = sigset_t(); sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { close(reportPipe[0]); close(reportPipe[1]); return false }
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let input { posix_spawn_file_actions_adddup2(&actions, input, 0) } else { posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) }
        if let output { posix_spawn_file_actions_adddup2(&actions, output, 1) } else { posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0) }
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        if reportPipe[1] == 3 { posix_spawn_file_actions_addinherit_np(&actions, 3) } else { posix_spawn_file_actions_adddup2(&actions, reportPipe[1], 3) }
        let guardArguments = [guardProgram] + ProofGuard.arguments(deadline: deadline, updater: getpid(), executable: executable, arguments)
        let argv: [UnsafeMutablePointer<CChar>?] = guardArguments.map { strdup($0) } + [nil]
        let environment: [String] = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C", "LC_ALL=C"]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup($0) } + [nil]
        var guardPID: pid_t = 0
        let rc = posix_spawn(&guardPID, guardProgram, &actions, &attr, argv, envp)
        for p in argv + envp { free(p) }
        close(reportPipe[1])
        guard rc == 0, guardPID > 0 else { close(reportPipe[0]); return false }
        pid = guardPID
        report = UpdateProofs.LineReader(FileHandle(fileDescriptor: reportPipe[0], closeOnDealloc: true))
        // The reaper: the guard's end is marked under the lock, its group ended, and only then is it reaped.
        Thread.detachNewThread { [self] in
            // Only the guard's end counts: a report of anything else is waited past. The lock is taken only once the end
            // is known, and the reaping under it never blocks.
            var ended = false
            while true {
                var info = siginfo_t()
                if waitid(P_PID, id_t(guardPID), &info, WEXITED | WNOWAIT) == -1 {
                    if errno == EINTR { continue }
                    break                                       // no such child of ours: nothing more to wait for
                }
                if info.si_pid == guardPID, [CLD_EXITED, CLD_KILLED, CLD_DUMPED].contains(info.si_code) { ended = true; break }
                usleep(10_000)
            }
            var raw: Int32 = 0
            lock.lock()
            exitedFlag = true
            var got: pid_t = -1
            if ended {
                // Not reaped yet, so the group's id is still the guard's alone: whatever is left in it ends now.
                _ = killpg(guardPID, SIGKILL)
                repeat { got = waitpid(guardPID, &raw, WNOHANG) } while got == -1 && errno == EINTR
            }
            // Only a status `waitpid` gave for the guard counts: none at all fails the proof.
            status = got == guardPID ? raw : nil
            lock.unlock()
            reaped.signal()
        }
        // The updater's own watchdog: at the deadline, whatever else is happening, the whole group.
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: deadline)
        timer.setEventHandler { [weak self] in self?.kill(expiring: true) }
        timer.resume()
        watchdog = timer
        return true
    }

    /// The child as its guard reported it, read again now by its PID: its image (with the audit token every later check
    /// uses), only while it is still the very image reported (same version), before the deadline. nil otherwise.
    func proofImage() -> Proc.Image? {
        guard let line = report?.next(until: deadline) else { return nil }
        let parts = line.split(separator: " ")
        guard parts.count == 3, parts[0] == "child", let child = pid_t(parts[1]), child > 1, let version = UInt32(parts[2]),
              let image = Proc.image(of: child), image.version == version else { return nil }
        return image
    }

    /// Tests only: the updater's watchdog is lost; only the guard is left to end the group.
    func loseWatchdogForTests() { watchdog?.cancel() }

    /// SIGKILL to the whole group, only while the guard is not yet reaped (the group's id is still its own).
    private func kill(expiring: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard pid > 0, !exitedFlag else { return }
        if expiring { expiredFlag = true }
        _ = killpg(pid, SIGKILL)
    }

    /// Ended now if it still runs (SIGKILL cannot be caught). True once the guard is reaped; false when that did not happen
    /// within 5 s (a stuck kernel state): the updater is not held up for ever, and the reaper goes on waiting. Every
    /// caller has already failed its proof (round 2, finding 5: its return says whether reaping finished, nothing more).
    @discardableResult
    func end() -> Bool {
        kill(expiring: false)
        guard reaped.wait(timeout: .now() + 5) == .success else { return false }
        reaped.signal()                                     // reaped stays signalled for any later wait
        watchdog?.cancel()
        return true
    }

    /// The child's exit status, passed on by its guard, once it exits on its own before the deadline; nil when it did not
    /// (it is ended then), when the watchdog ended it, or when the status could not be had.
    func waitExit() -> Int32? {
        if reaped.wait(timeout: deadline) == .timedOut { end(); return nil }
        reaped.signal()
        watchdog?.cancel()
        lock.lock(); defer { lock.unlock() }
        guard !expiredFlag, let raw = status else { return nil }
        guard (raw & 0x7f) == 0 else { return nil }
        let code = (raw >> 8) & 0xff
        return code == ProofGuard.failed ? nil : code
    }
}
