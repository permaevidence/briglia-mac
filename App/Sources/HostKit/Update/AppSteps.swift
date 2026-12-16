import Foundation
import Darwin
import StarterCore

extension OwnerUpdates.Wanted {
    var valid: Bool {
        OwnerUpdates.bounded(id) != nil && OwnerUpdates.bounded(offerID) != nil && stepGen >= 0
    }

    /// The CLI may stop advertising wanted once it has accepted the claim.
    public func current(in updates: OwnerUpdates) -> Bool? {
        guard updates.generation != nil else { return nil }
        if let wanted = updates.appStepWanted, wanted != self { return false }
        guard let active = updates.active else { return updates.explicitlyIdle == true ? false : nil }
        guard active.id == id, active.outcome == nil else { return false }
        let apps = active.steps.filter { $0.kind == .app }
        guard apps.count == 1, let app = apps.first, let gen = app.stepGen else { return nil }
        guard gen == stepGen, !app.terminal else { return false }
        switch app.state {
        case .wanted: return updates.appStepWanted == self ? true : nil
        case .claimed, .authorized: return updates.appStepWanted == nil ? true : nil
        default: return nil
        }
    }
}

public extension OwnerUpdates.Step {
    var terminal: Bool { [.done, .failed, .cancelled, .revoked, .superseded].contains(state) }
}

public enum AppAuthorization: Codable, Equatable, Sendable {
    case authorized, wait, refused(String)

    public static let waitLimit: Double = 10 * 60

    static func parse(_ result: Result<UpdateWire.Object, AppSocket.Failure>) -> Self {
        guard case .success(let reply) = result, reply["error"] == nil else { return .wait }
        if let raw = reply["refused"] {
            guard Tri.bool(reply["ok"]) != true, let code = raw as? String, code.utf8.count <= 128,
                  JSONValue.matches(code, "^[a-z][a-z0-9_]*$"),
                  !["busy", "unavailable", "not_known", "unknown", "unknown_authority", "authority_unknown",
                    "uncertain", "request_unreadable", "not_managed", "unmanaged", "retry"].contains(code)
            else { return .wait }
            return .refused(code)
        }
        return Tri.bool(reply["ok"]) == true ? .authorized : .wait
    }
}

/// A connection's authenticated image, never a PID supplied by a caller.
struct AppClaimant: Codable, Equatable, Sendable {
    let process: ProcessIdentity
    let version: UInt32
    var startUsec: UInt64?

    private static func microseconds(_ pid: Int32, seconds: Int) -> UInt64? {
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size,
              Int(bsd.pbi_start_tvsec) == seconds else { return nil }
        return UInt64(bsd.pbi_start_tvusec)
    }

    static func read(_ connection: NSXPCConnection) -> Self? {
        // Foundation has no Swift declaration for the connection's auditToken.
        // Ask the connection itself, synchronously on its message queue. There
        // is deliberately no fallback to looking up processIdentifier alone.
        let selector = NSSelectorFromString("auditToken")
        guard connection.responds(to: selector), let method = connection.method(for: selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> audit_token_t
        let token = unsafeBitCast(method, to: Getter.self)(connection, selector).val
        let pid = Int32(bitPattern: token.5)
        guard pid > 1, pid == connection.processIdentifier, token.1 == getuid(),
              let p = Proc.identity(of: pid), p.boot != Proc.unknownBoot,
              let usec = microseconds(pid, seconds: p.startTime),
              Proc.image(of: pid)?.version == token.7 else { return nil }
        return Self(process: p, version: token.7, startUsec: usec)
    }

    func gone(lookup: (Int32) -> Proc.Lookup = Proc.info, boot: String = Proc.boot) -> Bool {
        guard process.pid > 1, process.startTime > 0, boot != Proc.unknownBoot, process.boot != Proc.unknownBoot else { return false }
        if boot != process.boot { return true }
        switch lookup(process.pid) {
        case .gone: return true
        case .found(let current):
            if current.startTime != process.startTime { return true }
            guard let startUsec, let now = Self.microseconds(process.pid, seconds: process.startTime) else { return false }
            return now != startUsec
        case .cannotTell: return false
        }
    }
}

public struct AppStepClaim: Codable, Equatable, Sendable {
    public let step: OwnerUpdates.Wanted
    public let claim: String
    public let digest: String
    public let pair: UpdateIdentity.Pair

    public func accepts(_ manifest: AppManifest) -> Bool {
        manifest.digest == digest && manifest.appCDHash == pair.app && manifest.starterCDHash == pair.starter
    }

    /// App-owned pre-exchange outcome. This also survives a disabled starter.
    /// The starter alone changes the claim. A matching journal always wins.
    public func finish(_ failure: AppStepFailure, paths: HostPaths) -> Bool {
        guard let hold = UpdateLockHold.take(paths, limit: 1) else { return false }
        defer { hold.release() }
        let files = AppSteps(paths: paths)
        let stored = files.file.read()
        guard !stored.isNotKnown else { return false }
        guard let record = stored.value, record.grant == self else { return true }
        let journal = UpdateTransactionFile.read(paths)
        guard !journal.isNotKnown else { return false }
        if let txn = record.txn, journal.value?.txn == txn { return true }
        return files.failure.store(.init(claim: claim, failure: failure))
    }
}

public enum AppStepFailure: Codable, Equatable, Sendable {
    case failed(String), expired, superseded, notOpened
}

struct StepFailureRecord: Codable, Equatable, Sendable {
    let claim: String
    let failure: AppStepFailure
}

struct AppStepRecord: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable, CaseIterable {
        case wanted, claimed, authorizing, exchanging, released, done, rolledBack = "rolled_back"
        case damaged, superseded, notOpened = "not_opened", expired, failed
        var terminal: Bool { ![.wanted, .claimed, .authorizing, .exchanging].contains(self) }
    }
    let executable: String
    let dataRoot: String
    let step: OwnerUpdates.Wanted
    let grant: AppStepClaim?
    let peer: AppClaimant?
    var state: State
    var txn: String?
    var outcome: String?
    // A reservation survives a lost reply. It is not proof of authorization.
    var authorized: Bool?
    var refusal: String?
    // Monotonic seconds, scoped to this record's single reserved txn.
    var authorizeDeadline: Double?

    mutating func expireAuthorization(at now: Double) -> Bool {
        guard let authorizeDeadline, now >= authorizeDeadline else { return false }
        refusal = "authorize_wait"
        end(.failed("authorize_wait"))
        return true
    }

    var valid: Bool {
        guard step.valid, !executable.isEmpty, !dataRoot.isEmpty else { return false }
        if let txn {
            guard UUID(uuidString: txn)?.uuidString.lowercased() == txn else { return false }
        } else if [.authorizing, .exchanging, .done, .rolledBack, .damaged].contains(state) { return false }
        guard let grant else {
            return peer == nil && txn == nil && (state == .notOpened || state == .superseded)
        }
        guard let peer, peer.process.pid > 1, peer.process.startTime > 0 else { return false }
        return grant.step == step && JSONValue.matches(grant.claim, "^[a-f0-9]{32}$") &&
            JSONValue.matches(grant.digest, "^[a-f0-9]{64}$") &&
            UpdateProducts.isCDHash(grant.pair.app) && UpdateProducts.isCDHash(grant.pair.starter)
    }

    func matches(_ s: Snapshot) -> Bool {
        s.adoption?.dataRoot == dataRoot && s.adoption?.executable == executable
    }

    static func failureCode(_ raw: String) -> String {
        let parts = raw.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let code = parts.map { part in
            String(decoding: part.utf8.prefix(24).map { byte -> UInt8 in
                switch byte {
                case 48...57, 97...122: return byte
                case 65...90: return byte + 32
                default: return 95
                }
            }, as: UTF8.self)
        }
        return code.contains("") || code.isEmpty ? "failed" : code.joined(separator: ":")
    }

    var wire: UpdateWire.Object {
        let bound = authorized == true || [.exchanging, .done, .rolledBack, .damaged].contains(state)
        let sent: State = state == .expired && !bound ? .failed : state
        let code = sent == .failed ? Self.failureCode(outcome ?? state.rawValue) : sent.rawValue
        let transaction = state == .authorizing || state == .exchanging || (bound && state.terminal) ? txn : nil
        return ["id": step.id, "step_gen": step.stepGen, "state": sent.rawValue,
                "txn": transaction as Any? ?? NSNull(), "outcome": code]
    }

    mutating func end(_ failure: AppStepFailure) {
        switch failure {
        case .failed(let code): state = .failed; outcome = code
        case .expired: state = .expired; outcome = "expired"
        case .notOpened: state = .notOpened; outcome = "not_opened"
        case .superseded: state = .superseded; outcome = "superseded"
        }
    }

    mutating func apply(_ journal: UpdateTransaction) -> Bool {
        guard journal.txn == txn, journal.intent_id == step.id, journal.step_gen == step.stepGen,
              let grant else { return false }
        authorized = true
        switch journal.phase {
        case .complete: state = journal.new.pair == grant.pair ? .done : .damaged
        case .rolledBack: state = journal.expiredBeforeExchange == true ? .expired : .rolledBack
        case .damaged: state = .damaged
        default: state = .exchanging
        }
        outcome = state.terminal ? state.rawValue : nil
        return true
    }

    func settled(_ updates: OwnerUpdates) -> Bool {
        if let active = updates.active, active.id == step.id {
            if active.outcome != nil { return true }
            let apps = active.steps.filter { $0.kind == .app }
            guard apps.count == 1, let app = apps.first, let gen = app.stepGen else { return false }
            return (gen == step.stepGen && app.terminal) || (gen > step.stepGen && app.state == .wanted)
        }
        guard updates.appStepWanted != step else { return false }
        return updates.active != nil || updates.explicitlyIdle == true
    }
}

/// Starter queue only. Recovery never blocks an app that is waiting for its
/// authorization under update.lock. No held descriptor crosses a socket call.
final class AppSteps {
    struct Archive: Codable, Equatable, Sendable {
        let record: AppStepRecord
        let failure: StepFailureRecord?
        let journal: UpdateTransaction?
        let receipt: String?
    }

    static func archive(_ paths: HostPaths, key: String) -> EngineFile<Archive> {
        EngineFile(paths: paths, name: "app-step-archive-\(AdoptionDigest.of(key)).json")
    }

    func isolatePreviousAdoption(_ s: Snapshot) {
        guard s.observed == true, s.adoption != nil else { return }
        if offeredReport?.matches(s) == false { offeredReport = nil; launch = nil }
        guard let old = file.read().value, !old.matches(s),
              let hold = UpdateLockHold.take(paths, limit: 0) else { return }
        defer { hold.release() }
        let journal = UpdateTransactionFile.read(paths)
        if !journal.isNotKnown { _ = localRecord(s, journal: journal.value) }
    }

    // Under update.lock, copy the old evidence durably before vacating the
    // claim slot. The live journal stays in place for normal swap recovery.
    private func localRecord(_ s: Snapshot, journal: UpdateTransaction?) -> Stored<AppStepRecord> {
        let stored = file.read()
        guard let old = stored.value, !old.matches(s) else { return stored }
        let ended = failure.read()
        let receipt = Self.receipt(paths).read()
        guard old.valid, !ended.isNotKnown, !receipt.isNotKnown else { return .notKnown }
        let matching = journal.flatMap { $0.txn == old.txn ? $0 : nil }
        let key = old.txn ?? old.grant?.claim ?? [old.executable, old.dataRoot, old.step.id, String(old.step.stepGen)].joined(separator: "\0")
        let archive = Archive(record: old, failure: ended.value?.claim == old.grant?.claim ? ended.value : nil,
                              journal: matching, receipt: receipt.value == old.txn ? receipt.value : nil)
        guard Self.archive(paths, key: key).store(archive), file.store(nil) else { return .notKnown }
        if archive.failure != nil { failure.store(nil) }
        launch = nil
        return .absent
    }

    let paths: HostPaths
    var file: EngineFile<AppStepRecord>
    let failure: EngineFile<StepFailureRecord>
    var clock: () -> Double = Driver.monotonicSeconds
    var gone: (AppClaimant) -> Bool = { $0.gone() }
    var wake: ((@escaping (Bool) -> Void) -> Void)?
    private var launch: (step: OwnerUpdates.Wanted, deadline: Double, refused: Bool)?
    private var recoveryHintAt = -Double.infinity
    private(set) var offeredReport: AppStepRecord?

    init(paths: HostPaths) {
        self.paths = paths
        file = EngineFile(paths: paths, name: "app-step.json")
        failure = EngineFile(paths: paths, name: "app-step-failure.json")
    }

    static func receipt(_ paths: HostPaths) -> EngineFile<String> {
        EngineFile(paths: paths, name: "app-step-recorded.json")
    }

    private func blocksClaim(_ journal: UpdateTransaction?) -> Bool {
        guard let journal else { return false }
        if journal.unfinished { return !journal.belongsToArchivedStep(paths) }
        return journal.awaitingReceipt(paths)
    }

    func claim(_ step: OwnerUpdates.Wanted, peer: AppClaimant, snapshot s: Snapshot) -> AppStepClaim? {
        guard step.valid, UpdateRoute(s, enabled: true) == .unified, let a = s.adoption,
              let updates = s.updates, updates.generation != nil, step.current(in: updates) == true,
              let hold = UpdateLockHold.take(paths, limit: 0) else { return nil }
        defer { hold.release() }
        let journal = UpdateTransactionFile.read(paths)
        guard !journal.isNotKnown else { return nil }
        let old = localRecord(s, journal: journal.value)
        guard !old.isNotKnown, !blocksClaim(journal.value),
              let notice = HostUpdates.offer(UpdateNoticeStore.view(UpdateRecordsFile(paths: paths, holding: hold)), now: Date()),
              notice.offerID == step.offerID, let digest = notice.digest, let app = notice.appCDHash,
              let starter = notice.starterCDHash else { return nil }
        if let existing = old.value {
            guard updates.active?.steps.contains(where: { $0.kind == .app && $0.state == .authorized }) != true,
                  existing.valid, existing.matches(s), existing.step == step, existing.peer == peer,
                  existing.state == .claimed, existing.txn == nil,
                  existing.grant?.digest == digest else { return nil }
            return existing.grant
        }
        guard updates.appStepWanted == step else { return nil }
        let grant = AppStepClaim(step: step, claim: UpdateNotice.freshID(), digest: digest,
                                 pair: .init(app: app, starter: starter))
        let record = AppStepRecord(executable: a.executable, dataRoot: a.dataRoot, step: step,
                                   grant: grant, peer: peer, state: .claimed)
        guard record.valid, file.store(record) else { return nil }
        launch = nil
        return grant
    }

    func authorize(_ step: OwnerUpdates.Wanted, claim: String, txn: String, peer: AppClaimant,
                   snapshot s: Snapshot, limit: Double, report: (AppStepRecord) -> Void = { _ in },
                   exchange: UpdateWire.Exchange) -> AppAuthorization {
        guard UpdateRoute(s, enabled: true) == .unified, let updates = s.updates,
              let generation = updates.generation else { return .wait }
        let stored = file.read()
        guard !stored.isNotKnown else { return .wait }
        if let record = stored.value, !record.valid { return .wait }
        let ended = failure.read()
        guard !ended.isNotKnown else { return .wait }
        if ended.value?.claim == claim { return .refused("stale_claim") }
        guard var record = stored.value, record.matches(s), record.step == step, record.grant?.claim == claim,
              peer == record.peer else { return .refused("stale_claim") }
        guard record.txn == nil || record.txn == txn else { return .refused("different_txn") }
        if let code = record.refusal { return .refused(code) }
        guard let current = step.current(in: updates) else { return .wait }
        guard current, !record.state.terminal else { return .refused("stale_claim") }
        if record.state == .exchanging || updates.active?.steps.contains(where: { $0.kind == .app && $0.state == .authorized }) == true {
            guard record.txn == txn else { return .refused("stale_claim") }
            record.authorized = true
        }
        record.txn = txn
        if record.expireAuthorization(at: clock()) {
            return file.store(record) ? .refused("authorize_wait") : .wait
        }
        record.state = .authorizing
        guard file.store(record) else { return .wait }
        report(record)
        let body: UpdateWire.Object = ["type": "upgrade_authorize", "id": step.id, "step_gen": step.stepGen,
                                       "offer_id": step.offerID, "claim": claim, "txn": txn, "generation": generation]
        // The report itself can consume the rest of the window. Never send
        // another authorization after expiry or exchange on a late answer.
        let remaining = record.authorizeDeadline.map { min(limit, $0 - clock()) } ?? limit
        let answer: AppAuthorization = remaining > 0
            ? .parse(exchange(body, DataRoot(record.dataRoot).socket, remaining)) : .wait
        let answeredAt = clock()
        if answer == .authorized { record.authorized = true }
        if record.expireAuthorization(at: answeredAt) {
            return file.store(record) ? .refused("authorize_wait") : .wait
        }
        switch answer {
        case .authorized:
            record.authorizeDeadline = nil
            record.state = .exchanging
        case .refused(let code):
            record.refusal = code
            switch code {
            case "superseded": record.end(.superseded)
            case "not_opened": record.end(.notOpened)
            case "expired": record.end(.expired)
            default: record.end(.failed(code))
            }
        case .wait:
            if record.authorizeDeadline == nil { record.authorizeDeadline = answeredAt + AppAuthorization.waitLimit }
            record.state = .claimed
        }
        guard file.store(record) else { return .wait }
        return answer
    }

    // Caller holds update.lock. Preserve the journal's replacement guard
    // until the original CLI has settled or forgotten this intent.
    private func retire(_ archive: EngineFile<Archive>, current: UpdateTransaction?) {
        if let current {
            guard !current.unfinished, Self.receipt(paths).store(current.txn) else { return }
        }
        archive.store(nil)
    }

    private func retireUnknown(_ record: AppStepRecord) {
        guard let txn = record.txn, let hold = UpdateLockHold.take(paths, limit: 0) else { return }
        defer { hold.release() }
        let archive = Self.archive(paths, key: txn)
        let journal = UpdateTransactionFile.read(paths)
        guard !journal.isNotKnown, let old = archive.read().value, old.record.grant == record.grant,
              old.record.dataRoot == record.dataRoot, old.record.txn == txn else { return }
        retire(archive, current: journal.value.flatMap { $0.txn == txn ? $0 : nil })
    }

    // Scan under update.lock, including archives whose live journal has since
    // been replaced. Never restore a grant to the claim slot or dispatch it.
    private func archivedOutcomes(root: String, updates: OwnerUpdates, journal: UpdateTransaction?,
                                  live: AppStepRecord?) -> [AppStepRecord] {
        guard updates.generation != nil, let folder = UpdateStaging.openFolder(paths.support.path) else { return [] }
        defer { close(folder) }
        guard let names = UpdateStaging.names(in: folder) else { return [] }
        var outcomes = [AppStepRecord]()
        for name in names where name.hasPrefix("app-step-archive-") && name.hasSuffix(".json") {
            let archive = EngineFile<Archive>(paths: paths, name: name)
            guard let saved = archive.read().value, saved.record.dataRoot == root,
                  saved.record.valid, saved.record != live else { continue }
            var r = saved.record
            if let txn = r.txn {
                guard txn != live?.txn, Self.archive(paths, key: txn).name == name,
                      saved.receipt == nil || saved.receipt == txn else { continue }
            }
            let current = journal.flatMap { $0.txn == r.txn ? $0 : nil }
            if let t = current ?? saved.journal {
                guard r.apply(t), !t.unfinished else { continue }
            } else if [.done, .rolledBack, .damaged].contains(r.state) {
                // A cached state alone cannot prove an exchange.
                continue
            }
            if r.settled(updates) {
                retire(archive, current: current)
                continue
            }
            guard r.txn != nil, let grant = r.grant,
                  r.step.current(in: updates) == true,
                  updates.active?.steps.contains(where: { $0.kind == .app && $0.state == .authorized }) == true
            else { continue }
            if !r.state.terminal {
                if let ended = saved.failure, ended.claim == grant.claim { r.end(ended.failure) }
                else if let peer = r.peer, gone(peer) { r.state = .released }
                else { continue }
            }
            r.authorized = true
            outcomes.append(r)
        }
        return outcomes
    }

    /// Called only on a fresh own-child observation. Return nil on any
    /// uncertainty, including an unreadable journal or an unreadable claim.
    private func reconcile(_ s: Snapshot, current: UpdateNotice?, view: UpdateView?,
                           archives: inout [AppStepRecord]) -> AppStepRecord? {
        guard let a = s.adoption, let updates = s.updates,
              let hold = UpdateLockHold.take(paths, limit: 0) else { return nil }
        var released = false
        defer {
            hold.release()
            if released { UpdateStaging.cleanUp(paths) }
        }
        let journal = UpdateTransactionFile.read(paths)
        guard !journal.isNotKnown else { return nil }
        let stored = localRecord(s, journal: journal.value)
        guard !stored.isNotKnown else { return nil }
        archives = archivedOutcomes(root: a.dataRoot, updates: updates, journal: journal.value, live: stored.value)
        if var r = stored.value {
            guard r.matches(s), r.valid else { return nil }
            if r.txn == nil, let t = journal.value, t.intent_id == r.step.id, t.step_gen == r.step.stepGen,
               !t.belongsToArchivedStep(paths) { return nil }
            let before = r
            if r.txn != nil, r.step.current(in: updates) == true,
               updates.active?.steps.contains(where: { $0.kind == .app && $0.state == .authorized }) == true {
                r.authorized = true
                if !r.state.terminal { r.state = .exchanging }
            }
            if let t = journal.value, t.txn == r.txn {
                guard r.apply(t) else { return nil }
            } else if !r.state.terminal {
                guard let peer = r.peer, let grant = r.grant, grant.step == r.step else { return nil }
                let ended = failure.read()
                guard !ended.isNotKnown else { return nil }
                if let result = ended.value, result.claim == grant.claim {
                    r.end(result.failure)
                } else if r.expireAuthorization(at: clock()) {
                    released = true
                } else if gone(peer) {
                    // Releasing an unanswered reservation would advance step_gen
                    // and restart its clock on each window relaunch. Keep the
                    // original peer binding for this boot only. Monotonic
                    // deadlines from an earlier boot are no longer comparable.
                    if r.authorizeDeadline == nil || r.authorized == true || r.settled(updates)
                        || peer.process.boot != Proc.boot {
                        r.state = .released
                        released = true
                    }
                }
            }
            if r != before {
                guard file.store(r) else { return nil }
            }
            // A live claimant can lose its grant reply. An ended step with
            // no reservation and no matching journal can no longer exchange.
            let neverReserved = r.txn == nil && r.authorized != true
            if (r.state.terminal || neverReserved) && r.settled(updates) {
                if let t = journal.value, t.txn == r.txn {
                    guard !t.unfinished, Self.receipt(paths).store(t.txn) else { return nil }
                }
                guard file.store(nil) else { return nil }
                failure.store(nil)
            } else { return r }
        }
        guard !blocksClaim(journal.value),
              let wanted = updates.appStepWanted, wanted.current(in: updates) == true, view != nil else { return nil }
        var r = AppStepRecord(executable: a.executable, dataRoot: a.dataRoot, step: wanted,
                              grant: nil, peer: nil, state: .wanted)
        if current?.offerID != wanted.offerID {
            guard view?.current != nil else { return nil } // a check is in flight
            r.end(.superseded)
        } else if let launch, launch.step == wanted, launch.refused {
            r.end(.notOpened)
        }
        if r.state.terminal && !file.store(r) { return nil }
        return r
    }

    func report(_ s: Snapshot, current: UpdateNotice?, view: UpdateView?, limit: Double,
                exchange: UpdateWire.Exchange) -> [UpdateWire.Object] {
        var archives = [AppStepRecord]()
        let record = reconcile(s, current: current, view: view, archives: &archives)
        offeredReport = record
        // C2 projects authorized but hides the txn. Only for that exact active
        // step, replay its binding after dropping the lock. A different claim
        // or txn is refused. This answer never grants permission to exchange.
        for r in archives {
            guard let generation = s.updates?.generation, let txn = r.txn, let grant = r.grant else { continue }
            let request: UpdateWire.Object = ["type": "upgrade_authorize", "generation": generation,
                "id": r.step.id, "step_gen": r.step.stepGen, "offer_id": r.step.offerID,
                "claim": grant.claim, "txn": txn]
            let reply = exchange(request, DataRoot(r.dataRoot).socket, limit)
            if AppAuthorization.parse(reply) == .authorized { return [r.wire] }
            if case .success(let answer) = reply, answer["error"] == nil, Tri.bool(answer["ok"]) == false,
               answer["refused"] as? String == "unknown" { retireUnknown(r) }
        }
        return record.map { [$0.wire] } ?? []
    }

    /// The hint contains no request or authority. A successful launch still
    /// needs a snapshot poll within 30 seconds. Callbacks run on the driver queue.
    func dispatch(_ s: Snapshot, connected: Bool, now: Double) {
        // A crash after prepared needs the existing recovery and proof C.
        // Failure to reopen here is never a pre-exchange launch failure.
        if !connected, UpdateRoute(s, enabled: true).asksEngine, let r = offeredReport, r.matches(s),
           r.state == .exchanging, let txn = r.txn, let t = UpdateTransactionFile.read(paths).value,
           t.txn == txn, t.unfinished, now - recoveryHintAt >= 30, let wake {
            recoveryHintAt = now
            wake { _ in }
            return
        }
        guard let updates = s.updates, updates.generation != nil, let step = updates.appStepWanted, step.current(in: updates) == true,
              UpdateRoute(s, enabled: true) == .unified, offeredReport?.matches(s) == true,
              offeredReport?.step == step, offeredReport?.state == .wanted, !connected, let wake else {
            if connected || s.updates?.appStepWanted != launch?.step { launch = nil }
            return
        }
        if launch?.step == step {
            if let deadline = launch?.deadline, now >= deadline { launch?.refused = true }
            return
        }
        launch = (step, now + 30, false)
        wake { [weak self] opened in
            if !opened, self?.launch?.step == step { self?.launch?.refused = true }
        }
    }
}
