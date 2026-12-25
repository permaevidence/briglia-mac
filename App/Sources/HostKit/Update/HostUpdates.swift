import Foundation
import Darwin
import StarterCore

enum UpdateWire {
    typealias Object = [String: Any]
    typealias Exchange = (Object, URL, Double) -> Result<Object, AppSocket.Failure>

    private static func transport(_ body: Object, _ socket: URL, _ limit: Double, verify: ((Int32) -> Bool)?) -> Result<Object, AppSocket.Failure> {
        guard let type = body["type"] as? String else { return .failure(.unsupported) }
        return AppSocket.request(body, on: socket, expecting: type + "_result", ref: UpdateNotice.freshID(), limit: limit,
                                 verifyPeer: verify)
    }

    static func send(_ body: Object, _ socket: URL, _ limit: Double, verify: @escaping (Int32) -> Bool) -> Result<Object, AppSocket.Failure> {
        transport(body, socket, limit, verify: verify)
    }

    static func request(id: String, token: String?, generation: String, offerID: String?) -> Object {
        let epoch: Any = Int(generation).map { $0 as Any } ?? "none"
        return ["type": "upgrade_request", "origin": "app", "id": id, "generation": epoch,
                "token": token as Any? ?? NSNull(), "offer_id": offerID as Any? ?? NSNull()]
    }

    /// Transport errors and malformed replies are indeterminate. In particular
    /// they must not consume a saved submission after a lost admission reply.
    static func answer(_ result: Result<Object, AppSocket.Failure>, get: Bool = false) -> (UpdateAnswer, definitive: Bool) {
        switch result {
        case .failure(.unsupported): return (.unsupported, false)
        case .failure: return (.failed, false)
        case .success(let reply):
            if let code = reply["refused"] as? String {
                return (.refusal(code), !["request_unreadable", "busy", "not_known", "uncertain", ""].contains(code))
            }
            if get {
                guard reply["refused"] == nil, reply["error"] == nil,
                      reply["ok"] == nil || Tri.bool(reply["ok"]) == true,
                      let item = reply["intent"] as? Object, item["steps"] is [Any] else { return (.failed, false) }
            }
            guard get || Tri.bool(reply["ok"]) == true, var intent = OwnerUpdates.Intent.parse(reply["intent"]),
                  !intent.steps.isEmpty || intent.outcome == .upToDate else { return (.failed, false) }
            if reply["app_step"] as? String == "not_included" { intent.appStepNotIncluded = true }
            if reply["cli_step"] as? String == "not_included" { intent.cliStepNotIncluded = true }
            return (.accepted(intent), true)
        }
    }

    static func get(id: String, generation: Int, on socket: URL, limit: Double, exchange: Exchange) -> UpdateAnswer {
        let body: Object = ["type": "upgrade_get", "id": id, "generation": generation]
        return answer(exchange(body, socket, limit), get: true).0
    }

    // Direct private stand-in probe. The driver always supplies its verified exchange.
    static func get(id: String, generation: Int, on socket: URL, limit: Double) -> UpdateAnswer {
        get(id: id, generation: generation, on: socket, limit: limit) { transport($0, $1, $2, verify: nil) }
    }
}

/// One driver's report history. All calls run on its queue. No update lock,
/// snapshot lock or submission descriptor survives until exchange.
final class HostUpdates {
    let records: UpdateRecordsAccess
    let steps: AppSteps
    var adoptionFile: EngineFile<Adoption>
    var submission: EngineFile<EngineSubmission>
    var pendingHistory = [String: UpdateHistory]()
    var syncHistory: (Int32) -> Int32 = fsync
    private var history: EngineFile<EngineSelection>
    private var selection: EngineSelection?
    private var persisted: EngineSelection?
    var disposition: EngineFile<EngineDisposition>
    private let recovery: EngineRecovery
    private var retry: EngineDisposition?
    var exchange: UpdateWire.Exchange = { _, _, _ in .failure(.wrongPeer) }
    var wallTime: () -> Int = { Int(Date().timeIntervalSince1970) }
    var clock: () -> Double {
        get { steps.clock }
        set { steps.clock = newValue }
    }
    var configured: () -> Bool
    private var last: (body: Data, when: Double, available: Bool, generation: Int, pid: Int32, start: Int,
                       executable: String, dataRoot: String)?
    // Avoid re-hashing a large stopped executable on every idle poll. A
    // submission always rechecks content immediately before transmission.
    private var checkedBinary: (path: String, file: stat, hash: String)?
    private var leaving: (started: Date, instance: String, image: Int, generation: Int)?

    init(paths: HostPaths, configured: @escaping () -> Bool, records: UpdateRecordsAccess? = nil) {
        self.configured = configured
        steps = AppSteps(paths: paths)
        adoptionFile = EngineFile(paths: paths, name: paths.adoption.lastPathComponent)
        self.records = records ?? UpdateRecordsFile(paths: paths, lockLimit: 0.05)
        submission = EngineFile(paths: paths, name: "engine-submission.json")
        history = EngineFile(paths: paths, name: "engine-selection.json")
        disposition = EngineFile(paths: paths, name: "engine-disposition.json")
        recovery = EngineRecovery(paths: paths)
    }

    func observeGeneration(_ a: Adoption, owner: OwnerStatus, ownChild: Bool) {
        if last?.generation != owner.updates?.generation { last = nil }
        guard let u = owner.updates, u.generation != nil,
              ownChild || (u.executable == a.executable && owner.dataRoot == a.dataRoot),
              u.executable.map({ $0 == a.executable }) ?? true,
              owner.dataRoot.map({ $0 == a.dataRoot }) ?? true else { return }
        remember(a, updates: u)
    }

    private func remember(_ a: Adoption, updates: OwnerUpdates?) {
        if selection?.matches(a) != true {
            // Keep the first installation's existing history in place. A
            // different installation cannot consume or overwrite its ids.
            history = EngineFile(paths: submission.paths, name: "engine-selection.json")
            var stored = history.read()
            if let first = stored.value, !first.matches(a) {
                let key = AdoptionDigest.of(a.executable + "\0" + a.dataRoot)
                history = EngineFile(paths: submission.paths, name: "engine-selection-\(key).json")
                stored = history.read()
            }
            guard !stored.isNotKnown, stored.value?.matches(a) != false else { selection = nil; return }
            persisted = stored.value
            selection = persisted ?? EngineSelection(a)
        }
        guard var current = selection else { return }
        current.observe(generation: updates?.generation, now: wallTime())
        selection = current
        guard current.generation != nil, current != persisted else { return }
        if history.store(current) { persisted = current }
    }

    private func spend(_ id: String) -> Bool {
        guard var current = selection, current.spend(id, now: wallTime()), history.store(current) else { return false }
        selection = current
        persisted = current
        return true
    }

    /// The sidecar is written and read back before deleting the submission
    /// or replacing a rejected token. Until both files agree a new starter
    /// must finish this operation before it can admit anything.
    @discardableResult
    private func apply(_ action: EngineDisposition) -> Bool {
        retry = action
        var marked = disposition.read() == .value(action)
        if !marked {
            // Write the decision into already reserved space first. In
            // particular, a failed temporary-file write must never expose
            // a rejected id as an ordinary lost-reply retry on restart.
            let state: EngineRecovery.State
            switch action {
            case .discard: state = .discard
            case .renew: state = .renew
            case .refused: state = .refused
            }
            if recovery.set(state) { retry = nil }
            marked = disposition.store(action)
        }
        if marked { retry = nil }
        // Keep the identity in the submission until we can publish it.
        if case .refused = action, !marked { return false }
        switch action {
        case .discard, .refused:
            guard submission.store(nil) else { return false }
        case .renew(let recordID, let rejected):
            let stored = submission.pending()
            guard !stored.isNotKnown else { return false }
            if var saved = stored.value, saved.recordID == recordID, saved.requestID == rejected {
                saved.requestID = nil
                guard submission.store(saved) else { return false }
            }
        }
        // Never confirm an operation while its journal failed to publish.
        guard marked else { return false }
        if case .refused = action { return true }
        return disposition.store(nil)
    }

    /// The next poll reports even if nothing changed. Briglia then tells its phones to read again what they show.
    func reportAgain() { last = nil }

    func invalidate() {
        last = nil
        if retry == nil, disposition.read() == .absent, submission.pending() == .absent { return }
        apply(.discard)
    }

    private var completedLeave: URL { submission.paths.leave.appendingPathExtension("completed") }

    var leaveReconciled: Bool { JSONFile.read(AppLeaveRecord.self, at: completedLeave) == .absent }

    /// The window keeps adoption.json when leaving. A poll can precede
    /// explicit readoption, so rotate before consuming the completed leave.
    /// Prepare the record before Starter.pass copies it into any write effects.
    func prepareAdoption(_ a: inout Adoption, needsID: Bool) -> Bool {
        let left = JSONFile.read(AppLeaveRecord.self, at: completedLeave)
        guard !left.isNotKnown else { return false }
        if left.value != nil {
            last = nil
            guard apply(.discard) else { return false }
        }
        let returning = left.value.map {
            $0.executable == a.executable && ($0.dataRoot == nil || $0.dataRoot == a.dataRoot)
        } == true
        if returning || needsID {
            guard adoptionFile.read() == .value(a) else { return false }
        }
        if returning || (needsID && a.adoptionID == nil) {
            var updated = a
            updated.adoptionID = UpdateNotice.freshID()
            guard adoptionFile.store(updated) else { return false }
            a = updated
        }
        return left.value == nil || JSONFile.remove(completedLeave)
    }

    private func reconciled() -> Stored<EngineSubmission> {
        guard leaveReconciled else { return .notKnown }
        if let retry, !apply(retry) { return .notKnown }
        let marker = disposition.read()
        let reserve = recovery.read()
        guard !marker.isNotKnown, !reserve.isNotKnown else { return .notKnown }
        var action = marker.value
        if let state = reserve.value, state != .ready {
            let stored = submission.pending()
            guard !stored.isNotKnown else { return .notKnown }
            // A later leave or cancellation always supersedes renewal.
            if let saved = stored.value, action != .discard {
                switch state {
                case .discard: action = .discard
                case .refused: action = .refused(installationID: saved.installationID)
                case .renew:
                    if let id = saved.requestID { action = .renew(recordID: saved.recordID, rejected: id) }
                case .ready: break
                }
            }
        }
        if let action, !apply(action) { return .notKnown }
        let stored = submission.pending()
        // Re-arm only after the old id has gone. This also protects records
        // inherited from a starter that didn't yet reserve recovery space.
        if stored.value != nil, reserve != .value(.ready), !recovery.set(.ready) { return .notKnown }
        return stored
    }

    private func read(_ notices: [OwnerUpdates.Notice], now: Int) -> (UpdateView?, [String]) {
        guard let stored = records.update({ r -> UpdateRecords in
            if !notices.isEmpty { r.record(notices, at: now) }
            return r
        }) else { return (nil, []) }
        guard !notices.isEmpty else { return (UpdateView(stored), []) }
        guard let confirmed = records.update({ $0 }) else { return (nil, []) }
        let ack = confirmed.engineNotices.filter { saved in
            notices.contains { $0.id == saved.id && $0.version == saved.version && $0.security == saved.security }
        }
        return (UpdateView(confirmed), ack.map(\.id))
    }

    static func offer(_ view: UpdateView?, now: Date, forReport: Bool = false) -> UpdateNotice? {
        // A ticket suspends admission. Only publication changes the confirmed report.
        guard let view, let n = forReport ? view.notice : view.current,
              n.offerID != nil, n.hostAPI != nil, n.appCDHash != nil, n.starterCDHash != nil,
              n.offered(now: now, floor: max(view.floor, Flavor.releaseSequence), buildVersion: Flavor.releaseVersion) != nil
        else { return nil }
        return n
    }

    func matches(_ id: String?) -> Bool {
        guard let view = UpdateNoticeStore.view(records) else { return false }
        return Self.offer(view, now: Date())?.offerID == id
    }

    enum ReportResult { case sent, skipped, stale, unsupported, failed }

    @discardableResult
    func report(_ s: Snapshot, force: Bool = false, leave: Date? = nil, limit: Double) -> ReportResult {
        guard UpdateRoute(s, enabled: true).asksEngine, let owner = s.owner, let image = owner.image,
              let a = s.adoption else { return .skipped }
        guard let generation = owner.updates?.generation else { last = nil; return .failed }
        guard let adoptionID = a.adoptionID, JSONValue.matches(adoptionID, "^[0-9a-f]{32}$") else {
            last = nil
            return .failed
        }
        if last?.generation != generation { last = nil }
        if let leave {
            if leaving?.started == leave, leaving?.instance == owner.instanceID, leaving?.image == image,
               leaving?.generation == generation { return .skipped }
            leaving = (leave, owner.instanceID, image, generation)
        } else { leaving = nil }
        let (view, ack) = read(owner.updates?.notices ?? [], now: s.at)
        // During the final check the app holds update.lock across authorization.
        // Lock contention must not revoke management under its feet.
        if leave == nil, view == nil, steps.file.read().value != nil {
            guard let probe = UpdateLockHold.take(steps.paths, limit: 0) else { return .failed }
            probe.release()
        }
        let current = view?.notice
        var app: UpdateWire.Object = ["version": Flavor.releaseVersion, "sequence": Flavor.releaseSequence,
                                      "offer": NSNull(), "checked_at": NSNull(), "check": "none"]
        if let current, let checked = Int(exactly: current.checkedAt.timeIntervalSince1970.rounded(.down)) {
            app["checked_at"] = checked
            app["check"] = current.kind == .couldNotCheck ? "failed" : "ok"
        }
        let verified = Self.offer(view, now: Date(), forReport: true)
        if let n = verified, let id = n.offerID, let version = n.version,
           let sequence = n.sequence, let api = n.hostAPI {
            app["offer"] = ["offer_id": id, "version": version, "sequence": sequence, "host_api": api] as UpdateWire.Object
        }
        let updater = leave != nil ? "leaving" : (view != nil && configured() ? "ok" : "unavailable")
        let launch: UpdateWire.Object = ["instance_id": owner.instanceID, "image": image]
        let body: UpdateWire.Object = ["type": "host_updates_report", "launch": launch, "updater": updater,
                                       "adoption_id": adoptionID,
                                       "generation": generation,
                                       "host_api_max": Flavor.hostAPIMax, "app": app,
                                       "steps": steps.report(s, current: verified, view: view, limit: min(limit, 2), exchange: exchange),
                                       "notices_acked": ack]
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return .failed }
        if !force, let last, last.body == data, last.pid == owner.pid, last.start == owner.startTime,
           last.executable == a.executable, last.dataRoot == a.dataRoot, clock() - last.when < 3600 { return .skipped }
        last = nil
        let sent = clock()
        let result = exchange(body, DataRoot(a.dataRoot).socket, min(limit, 2))
        if case .failure(.unsupported) = result { return .unsupported }
        guard case .success(let response) = result else { return .failed }
        if response["refused"] as? String == "stale_image" { return .stale }
        guard response["refused"] == nil, Tri.bool(response["ok"]) == true else { return .failed }
        last = (data, sent, updater == "ok", generation, owner.pid, owner.startTime, a.executable, a.dataRoot)
        return .sent
    }

    /// A managed bit alone cannot bind an observed daemon to this adoption.
    func confirmedRunnerReport(_ adoption: Adoption, process: ProcessIdentity, owner: RunnerContext.Owner) -> Bool {
        guard let last, last.available, last.pid == process.pid, last.start == process.startTime,
              last.generation == owner.generation, last.executable == adoption.executable,
              last.dataRoot == adoption.dataRoot, let id = adoption.adoptionID,
              let body = (try? JSONSerialization.jsonObject(with: last.body)) as? UpdateWire.Object,
              body["adoption_id"] as? String == id, let launch = body["launch"] as? UpdateWire.Object,
              launch["instance_id"] as? String == owner.instance, launch["image"] as? Int == owner.image
        else { return false }
        return true
    }

    /// The app is holding update.lock. Reuse only the last confirmed report
    /// for this image and offer, without trying to acquire the app's lock or
    /// advancing checked_at. A later poll always publishes the new decision.
    func authorizing(_ record: AppStepRecord, snapshot s: Snapshot, limit: Double) {
        guard let prior = last, prior.available, record.matches(s), let owner = s.owner,
              prior.pid == owner.pid, prior.start == owner.startTime,
              prior.executable == record.executable, prior.dataRoot == record.dataRoot,
              prior.generation == owner.updates?.generation,
              var body = (try? JSONSerialization.jsonObject(with: prior.body)) as? UpdateWire.Object,
              let adoptionID = s.adoption?.adoptionID, body["adoption_id"] as? String == adoptionID,
              let launch = body["launch"] as? UpdateWire.Object,
              launch["instance_id"] as? String == owner.instanceID, launch["image"] as? Int == owner.image,
              let app = body["app"] as? UpdateWire.Object, let offer = app["offer"] as? UpdateWire.Object,
              offer["offer_id"] as? String == record.step.offerID else { last = nil; return }
        body["steps"] = [record.wire]
        last = nil
        _ = exchange(body, DataRoot(record.dataRoot).socket, min(limit, 2))
    }

    /// Called once per observed pass, before any stop effect. A failed or
    /// stale report leaves last empty. The next poll starts with host_status.
    func poll(_ s: inout Snapshot, adoption: Adoption, leave: Date?, limit: Double, verifiedInstallation: Bool = true) {
        let route = UpdateRoute(s, enabled: true)
        s.updateSettlement = nil
        s.appStepInProgress = nil
        s.engineSubmissionRefused = nil
        s.engineSubmissionID = nil
        s.installationID = nil
        var pending: EngineSubmission?
        if leave != nil {
            invalidate()
        } else {
            if verifiedInstallation, let owner = s.owner {
                observeGeneration(adoption, owner: owner, ownChild: s.ownerIsOwnChild)
            }
            remember(adoption, updates: nil)
            s.lastGeneration = selection?.generation
            let stored = reconciled()
            let needsIdentity = route == .off || stored != .absent || disposition.read() != .absent
            if needsIdentity, let hash = binaryHash(adoption.executable) {
                s.installationID = EngineSubmission.identity(executable: adoption.executable, dataRoot: adoption.dataRoot, hash: hash)
            }
            if let saved = stored.value {
                if saved.executable != adoption.executable || saved.dataRoot != adoption.dataRoot ||
                    s.installationID.map({ $0 != saved.installationID }) == true {
                    invalidate()
                } else {
                    if s.installationID != nil { pending = saved }
                    s.engineSubmissionID = saved.recordID
                }
            } else if stored == .absent, let observed = s.installationID,
                      case .value(.refused(let identity)) = disposition.read() {
                if identity == observed { s.engineSubmissionRefused = true }
                else { invalidate() }
            }
        }
        guard route.asksEngine, verifiedInstallation, s.owner?.image != nil else {
            steps.isolatePreviousAdoption(s)
            last = nil
            return
        }
        let result = report(s, leave: leave, limit: limit)
        if leave == nil {
            if let r = steps.offeredReport, r.matches(s), [.claimed, .authorizing, .exchanging].contains(r.state) {
                s.appStepInProgress = r.step
            }
            s.updateSettlement = settlement(in: s, limit: limit)
        }
        guard leave == nil, route == .unified, var pending, result == .sent || result == .skipped,
              last?.available == true, selection != nil else { return }
        guard let hash = EngineSubmission.hash(adoption.executable) else { return }
        guard hash == pending.binaryHash else {
            invalidate()
            s.engineSubmissionID = nil
            return
        }

        // Bind once, on a managed poll. A retry uses the confirmed id even
        // when this poll advertises a different token or no token at all.
        if pending.requestID == nil {
            guard let fresh = s.updates?.upgradeToken, JSONValue.matches(fresh, "^[0-9a-f]{32}$"),
                  selection?.spent.contains(fresh) == false else { return }
            pending.requestID = fresh
            guard submission.store(pending) else { return }
        }
        // The report exchange may have taken seconds. Recheck the record
        // even on lost-reply retries, where we didn't need to bind a new id.
        guard reconciled() == .value(pending),
              let id = pending.requestID, JSONValue.matches(id, "^[0-9a-f]{32}$"),
              selection?.spent.contains(id) == true || spend(id) else { return }
        let body = UpdateWire.request(id: id, token: nil, generation: pending.generation, offerID: nil)
        let reply = exchange(body, DataRoot(adoption.dataRoot).socket, limit)
        if case .success(let response) = reply, let code = response["refused"] as? String,
           ["invalid_token", "expired", "unknown"].contains(code) {
            // Only a definitive rejection of the admission id permits a new
            // one. Wait for the next host_status and never reuse a spent id.
            apply(.renew(recordID: pending.recordID, rejected: id))
            return
        }
        let answer = UpdateWire.answer(reply)
        guard answer.definitive else { return }
        if case .accepted(let intent) = answer.0, intent.cliStepNotIncluded != true {
            track(intent.id, in: s)
            s.updateSettlement = nil
            guard apply(.discard) else { return }
        } else {
            guard apply(.refused(installationID: pending.installationID)) else { return }
            s.engineSubmissionRefused = true
        }
        s.engineSubmissionID = nil
    }

    private func binaryHash(_ path: String) -> String? {
        var file = stat()
        guard lstat(path, &file) == 0, file.st_mode & S_IFMT == S_IFREG else { return nil }
        if let checked = checkedBinary, checked.path == path,
           file.st_dev == checked.file.st_dev, file.st_ino == checked.file.st_ino, file.st_size == checked.file.st_size,
           file.st_ctimespec.tv_sec == checked.file.st_ctimespec.tv_sec,
           file.st_ctimespec.tv_nsec == checked.file.st_ctimespec.tv_nsec { return checked.hash }
        guard let hash = EngineSubmission.hash(path) else { return nil }
        checkedBinary = (path, file, hash)
        return hash
    }

    func deferEngine(_ a: Adoption, generation: String, installationID: String? = nil,
                     stillAdopted: () -> Bool = { true }) -> UpdateAnswer {
        // C2 interprets the bare Off submission's "none" as epoch zero.
        func epoch(_ value: String) -> String { value == "none" ? "0" : value }
        remember(a, updates: nil)
        guard selection != nil else { return .notSaved }
        guard epoch(generation) == String(selection?.generation ?? 0) else { return .offerChanged }
        let existing = reconciled()
        guard !existing.isNotKnown else { return .notSaved }
        let currentHash = EngineSubmission.hash(a.executable)
        guard stillAdopted() else { return .offerChanged }
        guard let hash = currentHash else { return .notSaved }
        if let installationID, installationID != EngineSubmission.identity(executable: a.executable, dataRoot: a.dataRoot, hash: hash) {
            return .offerChanged
        }
        if let saved = existing.value {
            // Never replace an outstanding request or retarget its admission
            // id. A conflict affects the engine save alone.
            guard saved.executable == a.executable, saved.dataRoot == a.dataRoot, saved.binaryHash == hash,
                  epoch(saved.generation) == epoch(generation) else { return .notSaved }
            return .saved
        }
        let record = EngineSubmission(recordID: UUID().uuidString, executable: a.executable, dataRoot: a.dataRoot,
                                      binaryHash: hash, generation: generation)
        guard disposition.store(nil), recovery.set(.ready), submission.store(record) else { return .notSaved }
        return .saved
    }

    func request(_ s: Snapshot, adoption: Adoption, generation: String, token: String, offerID: String?, limit: Double) -> UpdateAnswer {
        let route = UpdateRoute(s, enabled: true)
        guard route.asksEngine else { return .unsupported }
        guard reconciled() == .absent else { return .unreadable }
        if route == .reportFirst {
            let result = report(s, force: true, limit: limit)
            guard result == .sent else { return result == .unsupported ? .unsupported : .failed }
        }
        guard matches(offerID) else { return .offerChanged }
        guard let epoch = Int(generation), epoch >= 0, String(epoch) == generation,
              let id = s.updates?.upgradeToken, JSONValue.matches(id, "^[0-9a-f]{32}$") else { return .failed }
        remember(adoption, updates: s.updates)
        guard spend(id) else { return .failed }
        let body = UpdateWire.request(id: id, token: token, generation: generation, offerID: offerID)
        let answer = UpdateWire.answer(exchange(body, DataRoot(adoption.dataRoot).socket, limit)).0
        if case .accepted(let intent) = answer {
            if intent.cliStepNotIncluded == true {
                if let hash = EngineSubmission.hash(adoption.executable) {
                    let identity = EngineSubmission.identity(executable: adoption.executable, dataRoot: adoption.dataRoot, hash: hash)
                    apply(.refused(installationID: identity))
                }
                return .failed
            }
            track(intent.id, in: s)
            if disposition.read() != .absent { apply(.discard) }
        }
        return answer
    }

    func cancel(_ id: String, snapshot s: Snapshot, limit: Double) -> UpdateAnswer {
        var intentID = id
        let stored = reconciled()
        guard !stored.isNotKnown else { return .unreadable }
        if let saved = stored.value, saved.recordID == id || saved.requestID == id {
            guard apply(.discard) else { return .failed }
            // An admission reply may have been lost while the admitted
            // intent is already visible. Cancel that intent too.
            guard let issued = saved.requestID else { return .cancelled }
            guard let active = s.updates?.active, active.id == issued || active.aliases?.contains(issued) == true
            else { return .failed }
            intentID = active.id
        }
        guard UpdateRoute(s, enabled: true).asksEngine, let a = s.adoption, let generation = s.updates?.generation,
              let active = s.updates?.active, active.id == intentID else { return .failed }
        track(active.id, in: s)
        // The fresh look can beat publication. Return the unchanged intent
        // just as upgrade_cancel would, without sending a late cancellation.
        guard active.canCancel else { return .accepted(active) }
        let body: UpdateWire.Object = ["type": "upgrade_cancel", "id": intentID, "generation": generation]
        let answer = UpdateWire.answer(exchange(body, DataRoot(a.dataRoot).socket, limit)).0
        if case .accepted(let intent) = answer, intent.id != active.id { track(intent.id, in: s) }
        return answer
    }
}
