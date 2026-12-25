import Foundation
import StarterCore

/// Presentation only. The directory revision and order belong to the separate
/// display roster. This observation cannot establish membership or a target.
public struct AssistantDisplayActivity: Equatable, Sendable, Codable {
    public enum State: String, Sendable { case working, free, off, failed, unknown }

    public struct Row: Equatable, Sendable {
        public let id: String
        public let generation: String
        /// As the CLI wrote it. One this app does not know reads as off, and proves nothing about the runner.
        let word: String
        public var state: State { State(rawValue: word) ?? .off }
    }

    public let mainGeneration: String
    public let revision: Int
    public let extras: [Row]

    // Only the starter can finish this observation, after rechecking the
    // resumed launch. Keep the display pins with the sample so they expire
    // together. No nonce, launch credentials or runner authority cross XPC.
    fileprivate struct Ordinary: Codable, Equatable, Sendable {
        var starter: String?
        let pass: Int
        let observedAt: Double
        let version: String
        let pid: Int32
        let start: Int
        let instance: String
        let image: Int
        let generation: Int
        let counter: Int
        let executable: String
        let root: String
        let permissions: String?
        let main: String
        let revision: Int
        let runnerRevision: String?
    }

    fileprivate var ordinary: Ordinary?

    private static func generation(_ value: Any?) -> String? {
        guard let text = value as? String, RunnerAction.uuid(text), text == text.lowercased() else { return nil }
        return text
    }

    init?(_ value: Any?) {
        guard let object = value as? [String: Any],
              OwnerActivity.count(object["schema"]) == 1,
              let main = Self.generation(object["main_generation"]),
              let revision = OwnerActivity.count(object["revision"]), (1...9_007_199_254_740_991).contains(revision),
              let entries = object["extras"] as? [Any], (1...7).contains(entries.count) else { return nil }
        var ids = Set<String>()
        var generations: Set<String> = [main]
        var rows = [Row]()
        for entry in entries {
            guard let row = entry as? [String: Any],
                  let id = row["id"] as? String, id.utf8.count <= 24, RunnerAction.extra(id), ids.insert(id).inserted,
                  let generation = Self.generation(row["generation"]), generations.insert(generation).inserted else { return nil }
            rows.append(Row(id: id, generation: generation, word: row["state"] as? String ?? ""))
        }
        mainGeneration = main
        self.revision = revision
        extras = rows
    }

    // Keep the original byte representation for managed and older samples.
    // Only a published ordinary sample has the additional XPC envelope.
    private struct Publication: Codable {
        let activity: Data
        let ordinary: Ordinary
    }

    // Carry the small, validated JSON object as bytes inside XPC.
    // Keyed Codable decoding would accept 1.0 as Int and lose duplicate keys.
    public func encode(to encoder: Encoder) throws {
        let object: [String: Any] = [
            "schema": 1, "main_generation": mainGeneration, "revision": revision,
            "extras": extras.map { ["id": $0.id, "generation": $0.generation, "state": $0.word] }
        ]
        var container = encoder.singleValueContainer()
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        if let ordinary {
            try container.encode(Publication(activity: data, ordinary: ordinary))
        } else {
            try container.encode(data)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let publication: Publication?
        let data: Data
        if let legacy = try? container.decode(Data.self) {
            publication = nil
            data = legacy
        } else {
            let published = try container.decode(Publication.self)
            publication = published
            data = published.activity
        }
        guard data.count <= 2048, let object = JSONShape.hostObject(data), let value = Self(object) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid display activity")
        }
        self = value
        ordinary = publication?.ordinary
    }

    static func fresh(_ observedAt: Double?, now: Double) -> Bool {
        guard let observedAt, observedAt.isFinite, observedAt >= 0, now.isFinite else { return false }
        return (0...2.5).contains(now - observedAt)
    }

    // Runner rows need not be in directory order. Require a bijection and
    // retain the socket's order for the later independent roster comparison.
    func matches(_ checked: Snapshot.Extras, supervisor: Bool) -> Bool {
        guard checked.rows.count == extras.count, checked.ownedSupervisor == supervisor,
              checked.state == (supervisor ? .running : .down),
              supervisor ? checked.revision.map(RunnerAction.id) == true : checked.revision == nil else { return false }
        return extras.allSatisfy { entry in
            guard let row = checked.rows.first(where: { $0.profile == entry.id && $0.generation == entry.generation })
            else { return false }
            // The runner could not tell, or said it in a word of a newer CLI. That contradicts nothing.
            if supervisor && row.state == "unknown" { return true }
            // Open in a Terminal of its own: it is not the runner's.
            if row.state == "elsewhere" { return !row.canRetry }
            guard ["starting", "running", "waiting", "parked", "stopped", "disabled", "stopping"].contains(row.state)
            else { return false }
            if !supervisor && (row.state != (row.enabled ? "stopped" : "disabled") || row.canRetry) { return false }
            switch State(rawValue: entry.word) {
            case .working?, .free?: return row.enabled && row.state == "running"
            case .off?, .failed?: return row.state != "running"
            case .unknown?, nil: return true
            }
        }
    }

    private func matches(_ owner: OwnerStatus, executable: String, root: String, counter: Int, at: Int) -> Bool {
        guard owner.ownerKind == "host", !owner.tty, owner.mode == "full", owner.admissionOpen,
              owner.pid > 1, owner.startTime > 0, RunnerAction.id(owner.instanceID), (owner.image ?? 0) > 0,
              owner.intentCounter == counter, counter > 0, owner.hostAPI == 1, owner.registry == true,
              owner.capabilities?.contains("unified_updates") == true, owner.runnerAdvertised == true,
              owner.runner == RunnerFacts(api: 1, mainGeneration: mainGeneration, hasExtras: true),
              owner.dataRoot?.utf8.elementsEqual(root.utf8) == true,
              let updates = owner.updates, updates.schema == 1, updates.generation != nil,
              updates.explicitlyIdle == true, updates.active == nil, updates.activeUnreadable != true,
              updates.appStepWanted == nil,
              updates.executable?.utf8.elementsEqual(executable.utf8) == true
        else { return false }
        if let ordinary {
            return updates.managed == false && updates.hostReportAt == nil && at >= owner.startTime &&
                !ordinary.version.isEmpty && ordinary.version != "not_known" &&
                owner.version.utf8.elementsEqual(ordinary.version.utf8) &&
                owner.pid == ordinary.pid && owner.startTime == ordinary.start &&
                owner.instanceID == ordinary.instance && owner.image == ordinary.image &&
                updates.generation == ordinary.generation && counter == ordinary.counter &&
                executable.utf8.elementsEqual(ordinary.executable.utf8) && root.utf8.elementsEqual(ordinary.root.utf8) &&
                mainGeneration == ordinary.main && revision == ordinary.revision
        }
        guard updates.managed == true, let reported = updates.hostReportAt,
              reported >= owner.startTime, reported <= at, at - reported < 86_400 else { return false }
        return true
    }

    func matches(_ snapshot: Snapshot, now: Double) -> Bool {
        guard Self.fresh(snapshot.ownerObservedAt, now: now),
              snapshot.observed == true, snapshot.recordsReadable, snapshot.adoptionAbsent == false,
              !snapshot.shuttingDown, !snapshot.ownerOutdated, snapshot.lastError == nil,
              snapshot.view == "running", snapshot.desired == "running", snapshot.pending == nil,
              snapshot.launch?.phase == "running", snapshot.launch?.purpose == "ordinary", snapshot.launch?.hold == nil,
              snapshot.ownerIsOwnChild, snapshot.ownerParentedHere == true, snapshot.leaseHeld, !snapshot.leaseNotKnown,
              snapshot.stored == nil, snapshot.engineSubmissionID == nil, snapshot.appStepInProgress == nil,
              let a = snapshot.adoption, a.hostedEstablished, a.hostedConsent,
              a.unconfirmedPromotionFrom == nil, let counter = snapshot.intentCounter,
              let owner = snapshot.owner, snapshot.lastGeneration == owner.updates?.generation,
              matches(owner, executable: a.executable, root: a.dataRoot, counter: counter, at: snapshot.at),
              let supervisor = owner.supervisor, let checked = snapshot.extras else { return false }
        if let ordinary {
            guard let starter = ordinary.starter, !starter.isEmpty, starter == snapshot.starter,
                  snapshot.pass == ordinary.pass, snapshot.ownerObservedAt == ordinary.observedAt,
                  a.cliVersion?.utf8.elementsEqual(ordinary.version.utf8) == true,
                  a.permissionsPassed == ordinary.permissions, checked.revision == ordinary.runnerRevision,
                  snapshot.engineSubmissionRefused != true, snapshot.engineCheckUnreadable != true,
                  snapshot.failedEngineCheck == nil, snapshot.updateSettlement == nil else { return false }
        }
        return matches(checked, supervisor: supervisor)
    }

    fileprivate func matches(_ owner: OwnerStatus, context: RunnerContext, at: Int) -> Bool {
        matches(owner, executable: context.adoption.executable, root: context.adoption.dataRoot,
                counter: context.intent.counter, at: at)
    }
}

/// The ordinary pass can ask only on the strength of the preceding standard
/// observation. Keep its exact scope until observeExtras has checked it again.
struct AssistantDisplayObservation {
    let pass: Int
    let observedAt: Double
    let prior: RunnerLifecycle
    let context: RunnerContext
    let image: Proc.Image
    let process: ProcessIdentity
    let nonce: String

    init?(ordinary: Bool, forRequest: Bool, pass: Int, records: Records, obs: Observations,
          answered: (nonce: String, instance: String)?, lifecycle: RunnerLifecycle,
          now: Double, available: @autoclosure () -> Bool) {
        guard ordinary, !forRequest, let scope = lifecycle.scope, let context = scope.standardContext,
              context.hasExtras == true, context.suspended == nil, context.ownership.map(UpdateProducts.isDigest) == true,
              UpdateProducts.isCDHash(context.cdhash), RunnerAction.uuid(context.mainGeneration),
              context.mainGeneration == context.mainGeneration.lowercased(),
              let report = context.owner, RunnerAction.id(report.instance), report.image > 0,
              case .hosted(_, let image, let process, let nonce) = scope.local.primary,
              image.pid == process.pid, process.pid > 1, process.startTime > 0, process.boot == obs.boot,
              !obs.boot.isEmpty, obs.boot != Proc.unknownBoot,
              RunnerAction.id(nonce), answered?.nonce == nonce, answered?.instance == report.instance,
              records == scope.local.records, records.pending == .absent,
              let a = records.adoption.value, Self.matches(a, context.adoption),
              a.schema == 1, a.hostedEstablished, a.hostedConsent, a.adoptionID.map(RunnerAction.id) == true,
              let intent = obs.intent.value, Self.sameIntent(intent, context.intent),
              intent.schema == 1, intent.counter > 0, intent.desired == .running,
              let launch = records.launch.value, launch.schema == 1, launch.phase == .running,
              launch.purpose == .ordinary, launch.hold == nil, !launch.neverRan, !launch.swept, launch.endedAt == nil,
              launch.process == process, launch.nonce == nonce, launch.intentCounter == intent.counter,
              obs.recorded == .alive(stopped: false), obs.spawnedByThisStarter, !obs.shuttingDown,
              !obs.exit.isNotKnown, obs.exit.value?.nonce != nonce,
              lifecycle.idleForDisplay, (1...7).contains(lifecycle.rows.count),
              lifecycle.nextCheck.isFinite, now < lifecycle.nextCheck,
              let supervisor = context.supervisor, pass > 0, now.isFinite, now >= 0 else { return nil }
        if supervisor {
            guard case .running(let id, _) = lifecycle.reply, RunnerAction.id(id), id != report.instance, lifecycle.armed == id,
                  lifecycle.revision.map(RunnerAction.id) == true else { return nil }
        } else {
            guard lifecycle.reply?.confirmedDown == true, lifecycle.armed == nil else { return nil }
        }
        guard available() else { return nil }
        self.pass = pass
        observedAt = now
        prior = lifecycle
        self.context = context
        self.image = image
        self.process = process
        self.nonce = nonce
    }

    private static func sameIntent(_ a: Intent, _ b: Intent) -> Bool {
        a == b && a.writer.utf8.elementsEqual(b.writer.utf8) &&
            a.requestID.map { Array($0.utf8) } == b.requestID.map { Array($0.utf8) }
    }

    private static func matches(_ a: Adoption, _ b: Adoption) -> Bool {
        a == b && a.executable.utf8.elementsEqual(b.executable.utf8) && a.dataRoot.utf8.elementsEqual(b.dataRoot.utf8)
    }

    static func request(_ observation: Self?) -> [String: Any] {
        var request: [String: Any] = ["type": "host_status"]
        if observation != nil { request["display_activity_api"] = 1 }
        return request
    }

    func matchesPeer(_ peer: Proc.Info?, parent: Int32) -> Bool {
        guard let peer, !peer.stopped, peer.ppid == parent, peer.startTime == process.startTime,
              let uid = prior.scope?.local.support.owner else { return false }
        return TransportPeer(peer, image: image, uid: uid) != nil
    }

    // OwnerStatus deliberately has legacy defaults. Require explicit facts
    // for the display extension without changing any of those defaults.
    func read(_ reply: [String: Any]) -> AssistantDisplayActivity? {
        guard let value = reply["display_activity"], reply["type"] as? String == "host_status_result",
              reply["error"] == nil, reply["refused"] == nil, reply["ok"] == nil || Tri.bool(reply["ok"]) == true,
              reply["mode"] as? String == "full", reply["admission"] as? String == "open",
              let owner = reply["owner"] as? [String: Any], owner["kind"] as? String == "host",
              owner["nonce"] as? String == nonce, Tri.bool(owner["tty"]) == false,
              OwnerActivity.count(reply["pid"]) == Int(process.pid),
              OwnerActivity.count(reply["start_time"]) == process.startTime,
              OwnerActivity.count(reply["host_api"]) == 1,
              var activity = AssistantDisplayActivity(value), activity.mainGeneration == context.mainGeneration,
              let updates = reply["updates"] as? [String: Any], let managed = Tri.bool(updates["managed"])
        else { return nil }
        if !managed {
            // The tolerant owner decoder also maps malformed reports and
            // app steps to nil. Require their actual absence on this reply.
            guard context.ordinary, let version = context.ordinaryVersion, version != "not_known",
                  (reply["version"] as? String)?.utf8.elementsEqual(version.utf8) == true,
                  updates["host_report_at"] == nil || updates["host_report_at"] is NSNull,
                  updates["app_step_wanted"] == nil || updates["app_step_wanted"] is NSNull,
                  updates["active"] is NSNull, let pin = context.owner else { return nil }
            activity.ordinary = .init(pass: pass, observedAt: observedAt, version: version,
                pid: process.pid, start: process.startTime, instance: pin.instance, image: pin.image,
                generation: pin.generation, counter: context.intent.counter, executable: context.adoption.executable,
                root: context.adoption.dataRoot, permissions: context.adoption.permissionsPassed,
                main: context.mainGeneration, revision: activity.revision, runnerRevision: prior.revision)
        }
        return activity
    }

    func accepts(_ value: AssistantDisplayActivity, seen: Driver.Seen, lifecycle: RunnerLifecycle, now: Double) -> Bool {
        let obs = seen.obs
        guard seen.pass == pass, seen.ownerObservedAt == observedAt,
              AssistantDisplayActivity.fresh(observedAt, now: now), now < prior.nextCheck,
              lifecycle.sameDisplayStatus(as: prior), let scope = lifecycle.scope,
              let current = scope.standardContext, current == context, seen.records == scope.local.records,
              let a = seen.records.adoption.value, Self.matches(a, context.adoption),
              let intent = obs.intent.value, Self.sameIntent(intent, context.intent),
              seen.verifiedInstallation, seen.peerImage == image, seen.reportAdoptionID == a.adoptionID,
              seen.stored == nil, !obs.shuttingDown, !obs.inheritedHost,
              obs.recorded == .alive(stopped: false), obs.spawnedByThisStarter, obs.leaseHeld, !obs.leaseNotKnown,
              !obs.supervisorNotKnown, !obs.checkingSupervisor, obs.ownedExtras == obs.supervisor,
              obs.supervisor == context.supervisor, let owner = seen.owner, obs.answering == owner.core,
              obs.ownInstance == owner.instanceID, owner.core.isProcess(process),
              RunnerContext.Owner(owner) == context.owner, owner.supervisor == obs.supervisor,
              value.mainGeneration == context.mainGeneration, value.matches(owner, context: context, at: obs.now),
              let checked = seen.extras, checked == lifecycle.snapshot(stopping: false, busy: false)
        else { return false }
        if let version = context.ordinaryVersion {
            guard current.ordinary, current.ordinaryVersion?.utf8.elementsEqual(version.utf8) == true,
                  owner.version.utf8.elementsEqual(version.utf8) else { return false }
        }
        if let ordinary = value.ordinary {
            guard context.ordinary, ordinary.starter == nil, ordinary.pass == pass, ordinary.observedAt == observedAt,
                  ordinary.runnerRevision == checked.revision, ordinary.permissions == a.permissionsPassed,
                  Self.matches(current.adoption, a), Self.sameIntent(current.intent, intent),
                  obs.boot == process.boot, !obs.exit.isNotKnown, obs.exit.value?.nonce != nonce else { return false }
        }
        return value.matches(checked, supervisor: obs.supervisor)
    }

    func publication(_ value: AssistantDisplayActivity, seen: Driver.Seen, snapshot: Snapshot,
                     records: Records, intent: Stored<Intent>, lifecycle: RunnerLifecycle,
                     now: Double, confirmed: @autoclosure () -> Bool,
                     resumed: @autoclosure () -> Bool = false) -> AssistantDisplayActivity? {
        guard let current = intent.value, Self.sameIntent(current, context.intent),
              records == seen.records, let a = records.adoption.value, Self.matches(a, context.adoption),
              snapshot.pass == pass, snapshot.ownerObservedAt == observedAt, snapshot.owner == seen.owner,
              snapshot.extras == seen.extras, snapshot.adoption?.executable.utf8.elementsEqual(a.executable.utf8) == true,
              snapshot.adoption?.dataRoot.utf8.elementsEqual(a.dataRoot.utf8) == true,
              snapshot.adoption?.permissionsPassed == a.permissionsPassed,
              accepts(value, seen: seen, lifecycle: lifecycle, now: now) else { return nil }
        if value.ordinary != nil {
            var published = value
            published.ordinary?.starter = snapshot.starter
            guard published.matches(snapshot, now: now), resumed() else { return nil }
            return published
        }
        guard value.matches(snapshot, now: now), confirmed() else { return nil }
        return value
    }
}
