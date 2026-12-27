import Darwin
import Foundation
import os

/// One hosted primary across preparation, optional host reads and submission.
package struct AssistantCreationHost: Sendable {
    package struct Primary: Equatable, Sendable {
        private let starter: String
        private let intent: Int
        fileprivate let adoption: Snapshot.AdoptionFacts
        fileprivate let pid: Int32
        fileprivate let started: Int
        fileprivate let instance: String
        fileprivate let image: Int
        fileprivate let mainGeneration: String?

        package init?(_ s: Snapshot, now: Double) {
            guard s.owner?.supervisor != true || s.extras?.ownedSupervisor == true else { return nil }
            self.init(checkingPrimary: s, now: now)
        }

        private init?(checkingPrimary s: Snapshot, now: Double) {
            guard let starter = s.starter, !starter.isEmpty, let pass = s.pass, pass > 0,
                  let begun = s.begun, begun >= pass, AssistantDisplayActivity.fresh(s.ownerObservedAt, now: now),
                  s.recordsReadable, s.observed == true, s.adoptionAbsent != true, !s.shuttingDown,
                  s.view == "running", s.desired == "running", s.pending == nil, s.lastError == nil,
                  s.launch?.phase == "running", s.launch?.purpose == "ordinary", s.launch?.hold == nil,
                  s.ownerIsOwnChild, s.ownerParentedHere == true, !s.ownerOutdated, s.stored == nil,
                  s.leaseHeld, !s.leaseNotKnown, let intent = s.intentCounter, intent > 0,
                  let a = s.adoption, a.hostedEstablished, a.hostedConsent, a.unconfirmedPromotionFrom == nil,
                  let permission = a.permissionsPassed, ["full", "partial", "less"].contains(permission),
                  Self.absolute(a.executable), Self.absolute(a.dataRoot),
                  let owner = s.owner, owner.ownerKind == "host", !owner.tty, owner.hostAPI == 1,
                  owner.mode == "full", owner.admissionOpen, owner.intentCounter == intent,
                  owner.dataRoot?.utf8.elementsEqual(a.dataRoot.utf8) == true,
                  owner.pid > 1, owner.startTime > 0, RunnerAction.id(owner.instanceID),
                  let image = owner.image, image > 0, s.extras?.state != .foreign,
                  s.engineSubmissionID == nil, s.appStepInProgress == nil,
                  owner.updates?.active == nil, owner.updates?.activeUnreadable != true,
                  owner.updates?.appStepWanted == nil,
                  owner.updates?.executable.map({ $0.utf8.elementsEqual(a.executable.utf8) }) != false
            else { return nil }
            self.starter = starter
            self.intent = intent
            adoption = a
            pid = owner.pid
            started = owner.startTime
            instance = owner.instanceID
            self.image = image
            mainGeneration = owner.runner?.mainGeneration
        }

        private static func absolute(_ path: String) -> Bool {
            path.hasPrefix("/") && !path.hasSuffix("/") && !path.utf8.contains(0) &&
                !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        }

        package func matches(_ s: Snapshot, now: Double) -> Bool {
            guard let other = Self(s, now: now), other == self else { return false }
            return adoption.executable.utf8.elementsEqual(other.adoption.executable.utf8) &&
                adoption.dataRoot.utf8.elementsEqual(other.adoption.dataRoot.utf8)
        }

        /// The same first assistant, however old this reading is by now.
        package func stands(in s: Snapshot) -> Bool { matches(s, now: s.ownerObservedAt ?? 0) }

        package enum Removal: Equatable, Sendable { case provisional, removed }

        // A missing runner answer during removal can describe the same
        // primary. Never return a Primary or confer supervisor ownership.
        package func removal(_ s: Snapshot, now: Double, revision: Int,
                             survivors: [(id: String, generation: String)]) -> Removal? {
            guard let other = Self(checkingPrimary: s, now: now), other == self,
                  starter.utf8.elementsEqual(other.starter.utf8),
                  adoption.executable.utf8.elementsEqual(other.adoption.executable.utf8),
                  adoption.dataRoot.utf8.elementsEqual(other.adoption.dataRoot.utf8),
                  adoption.adoptionID.map({ Data($0.utf8) }) == other.adoption.adoptionID.map({ Data($0.utf8) }),
                  adoption.cliVersion.map({ Data($0.utf8) }) == other.adoption.cliVersion.map({ Data($0.utf8) }),
                  s.pass == s.begun, s.adoptionAbsent == false,
                  let owner = s.owner, owner.registry == true, owner.runnerAdvertised == true,
                  let supervisor = owner.supervisor, let runner = owner.runner, runner.api == 1,
                  let mainGeneration, runner.mainGeneration == mainGeneration,
                  let updates = owner.updates, updates.explicitlyIdle == true,
                  updates.executable?.utf8.elementsEqual(adoption.executable.utf8) == true,
                  updates.generation != nil, updates.generation == s.lastGeneration else { return nil }
            guard let hasExtras = runner.hasExtras else {
                // The runner is remembered while the list is being rewritten.
                guard let extras = s.extras, extras.revision == nil, s.displayActivity == nil,
                      extras.state == .checking || (extras.state == .unavailable && !extras.ownedSupervisor && extras.rows.isEmpty)
                else { return nil }
                return .provisional
            }
            guard hasExtras == !survivors.isEmpty else { return nil }
            if let extras = s.extras {
                guard extras.ownedSupervisor == supervisor, extras.state == (supervisor ? .running : .down),
                      supervisor ? extras.revision.map(RunnerAction.id) == true : extras.revision == nil,
                      extras.rows.count == survivors.count, extras.rows.allSatisfy({ row in
                          if row.state == "elsewhere" { return !row.canRetry }
                          if !supervisor { return !row.canRetry && row.state == (row.enabled ? "stopped" : "disabled") }
                          return ["starting", "running", "waiting", "parked", "stopped", "disabled", "stopping"].contains(row.state)
                      }), survivors.allSatisfy({ member in
                          extras.rows.contains { $0.profile == member.id && $0.generation == member.generation }
                      }) else { return nil }
            } else if supervisor || hasExtras { return nil }
            if s.displayActivity != nil {
                guard let activity = s.displayActivity(at: now), activity.revision == revision,
                      activity.extras.elementsEqual(survivors, by: {
                          $0.id == $1.id && $0.generation == $1.generation
                      }) else { return nil }
            }
            return .removed
        }
    }

    struct Pin: Equatable, Sendable {
        let process: TransportPeer
        let executable: ItemIdentity
        let root: ItemIdentity
        private let installation: AssistantLocalImage
        let hash: String

        init?(_ primary: Primary) {
            self.init(path: primary.adoption.executable, dataRoot: primary.adoption.dataRoot,
                      pid: primary.pid, started: primary.started, installation: nil)
        }

        func unchanged(_ primary: Primary) -> Bool {
            unchanged(path: primary.adoption.executable, dataRoot: primary.adoption.dataRoot,
                      pid: primary.pid, started: primary.started)
        }

        func unchanged(path: String, dataRoot: String, pid: Int32, started: Int) -> Bool {
            Self(path: path, dataRoot: dataRoot, pid: pid, started: started, installation: installation) == self
        }

        func worker(path: String, dataRoot: String, peer: TransportPeer) -> Pin? {
            guard peer.image.pid != process.image.pid,
                  let pin = Self(path: path, dataRoot: dataRoot, pid: peer.image.pid,
                                 started: peer.startTime, installation: installation),
                  pin.process == peer, pin.executable == executable, pin.hash == hash, pin.root != root else { return nil }
            return pin
        }

        private init?(path: String, dataRoot: String, pid: Int32, started: Int, installation: AssistantLocalImage?) {
            guard let image = Proc.image(of: pid), case .found(let info) = Proc.info(pid),
                  !info.stopped, info.ppid > 1, info.startTime == started,
                  let process = TransportPeer(info, image: image, uid: getuid()),
                  Finder.pathProblem(path, home: FileManager.default.homeDirectoryForCurrentUser) == nil,
                  let executable = RunnerBinding.plain(path), let root = RunnerBinding.dataFolder(dataRoot),
                  let runningPath = Proc.executable(of: pid), runningPath.utf8.elementsEqual(Driver.resolved(path).utf8),
                  let installation = installation ?? AssistantLocalImage(path: path, validating: UpdateIdentity.cdhash),
                  let hash = installation.checkedHash(of: image, path: path, executable: executable,
                                                      runningPath: runningPath, dynamic: Spawn.cdhash(of:runningFile:)),
                  RunnerBinding.plain(path) == executable, Proc.image(of: pid) == image else { return nil }
            self.process = process
            self.executable = executable
            self.root = root
            self.installation = installation
            self.hash = hash
        }
    }

    private let primary: Primary
    private let peer: Peer
    private enum Peer: Sendable {
        case installed(Pin)
        #if DEBUG
        case synthetic(Reply)
        #endif
    }

    package init?(_ primary: Primary) {
        guard !Thread.isMainThread, let pin = Pin(primary) else { return nil }
        self.primary = primary
        peer = .installed(pin)
    }

    #if DEBUG
    package typealias Reply = @Sendable ([String: Any], @Sendable () -> Bool) -> [String: Any]?
    static let syntheticWorkerFingerprint = String(repeating: "ab", count: 20)
    package init(_ primary: Primary, testing reply: @escaping Reply) {
        self.primary = primary
        peer = .synthetic(reply)
    }
    #endif

    private enum Request {
        case prepare
        case hosts(Data)
        case create(Data, String, Data)
        case prepareDeletion
        case change(String, Data, DeletionReceipt?)
        case pickerRead(Data)
        case pickerHosts(Data)
        case pickerChoose(Data, (@Sendable (DispatchTime) -> Void)?)
    }

    /// Seconds for a whole request. At their end the connection closes. Briglia takes that as a withdrawal and
    /// undoes a change that isn't final yet. Stopping an assistant or asking OpenRouter takes longer than a look.
    package static func limit(_ type: String) -> Double {
        ["assistant_create_prepare", "assistant_delete_prepare", "assistant_picker_read"].contains(type) ? 15 : 45
    }

    private func request(_ request: Request, worker: PickerWorker? = nil, active: @escaping @Sendable () -> Bool,
                         lostOwner: (@Sendable () -> Void)? = nil,
                         refused: (DeletionFailure) -> Void = { _ in }) -> [String: Any]? {
        guard !Thread.isMainThread, active() else { return nil }
        let ref = UpdateNotice.freshID()
        let type: String
        var receipt: DeletionReceipt?
        var choiceWritten: (@Sendable (DispatchTime) -> Void)?
        var object: [String: Any] = ["ref": ref, "instance_id": primary.instance, "image": primary.image]
        switch request {
        case .prepare:
            type = "assistant_create_prepare"
        case .prepareDeletion:
            type = "assistant_delete_prepare"
        case .change(let action, let operation, let pending):
            guard pending?.begin() != false else { return nil }
            receipt = pending
            type = "assistant_" + action
            object["operation"] = operation.base64EncodedString()
        case .pickerRead(let query):
            type = "assistant_picker_read"
            object["query"] = query.base64EncodedString()
        case .pickerHosts(let query):
            type = "assistant_picker_hosts"
            object["query"] = query.base64EncodedString()
        case .pickerChoose(let operation, let written):
            choiceWritten = written
            type = "assistant_picker_choose"
            object["operation"] = operation.base64EncodedString()
        case .hosts(let query):
            type = "assistant_create_hosts"
            object["query"] = query.base64EncodedString()
        case .create(let operation, let basis, let main):
            type = "assistant_create"
            object["operation"] = operation.base64EncodedString()
            object["basis"] = basis
            object["main"] = main.base64EncodedString()
        }
        if let worker {
            switch request {
            case .pickerRead, .pickerHosts, .pickerChoose:
                object["instance_id"] = worker.endpoint.instance
                object["image"] = worker.endpoint.image
            default: return nil
            }
        }
        object["type"] = type
        let expected = type + "_result"
        let limit = Self.limit(type)
        let receiving: @Sendable () -> Bool = { [receipt] in receipt?.receiving ?? active() }
        let reply: [String: Any]?
        switch peer {
        case .installed(let pin):
            let socket: URL
            let destination: Pin
            if let worker {
                guard let checked = worker.endpoint.pin else { return nil }
                socket = DataRoot(worker.endpoint.root).socket
                destination = checked
            } else {
                socket = DataRoot(primary.adoption.dataRoot).socket
                destination = pin
            }
            func unchanged() -> Bool {
                pin.unchanged(primary) && worker?.endpoint.unchanged(path: primary.adoption.executable) != false
            }
            guard active() else { return nil }
            let result = AppSocket.request(
                object, on: socket, expecting: expected, ref: ref, limit: limit,
                verifyPeer: { fd in
                    guard active(), let info = AppSocket.peer(fd), !info.stopped,
                          info.pid == destination.process.image.pid, info.startTime == destination.process.startTime,
                          info.ppid == destination.process.parent else { return false }
                    return Proc.image(of: info.pid) == destination.process.image
                }, didWrite: { end in
                    receipt?.written(until: end)
                    choiceWritten?(end)
                }, beforeWrite: { _, connected, _ in
                    connected == destination.process && active() && unchanged() && active()
                })
            guard case .success(let answer) = result else {
                if let lostOwner, active(), case .failure(let failure) = result,
                   failure.reason == .wrongPeer || !unchanged() { lostOwner() }
                return nil
            }
            guard receiving() else { return nil }
            guard unchanged() else { lostOwner?(); return nil }
            reply = answer
        #if DEBUG
        case .synthetic(let answer):
            if receipt != nil || choiceWritten != nil {
                guard active(), let end = TransportWrite.deadline(limit) else { return nil }
                // The in-memory peer receives a whole request in one call.
                receipt?.written(until: end)
                choiceWritten?(end)
            }
            reply = answer(object, receiving)
        #endif
        }
        guard receiving(), let reply, JSONValue.string(reply["type"]) == expected,
              JSONValue.string(reply["ref"]) == ref, let ok = JSONValue.bool(reply["ok"]) else { return nil }
        guard ok else {
            // A reason comes only before anything was started. "unavailable" gives none:
            // it can also follow a change.
            if let failure = JSONValue.string(reply["error"]).flatMap(DeletionFailure.init(rawValue:)) { refused(failure) }
            return nil
        }
        return reply
    }

    private static func bytes(_ value: Any?, limit: Int) -> Data? {
        guard let text = JSONValue.string(value), text.utf8.count <= (limit + 2) / 3 * 4,
              let data = Data(base64Encoded: text), (1...limit).contains(data.count),
              data.base64EncodedString().utf8.elementsEqual(text.utf8) else { return nil }
        return data
    }

    package func hosts(query: Data, active: @escaping @Sendable () -> Bool) -> Data? {
        guard (1...2048).contains(query.count), let reply = request(.hosts(query), active: active) else { return nil }
        return Self.bytes(reply["hosts"], limit: 20_000)
    }

    package func create(operation: Data, basis: String, main: Data, active: @escaping @Sendable () -> Bool,
                        refused: (DeletionFailure) -> Void = { _ in }) -> Data? {
        guard (1...4096).contains(operation.count), UpdateProducts.isDigest(basis), (1...1024).contains(main.count),
              let reply = request(.create(operation, basis, main), active: active, refused: refused) else { return nil }
        return Self.bytes(reply["result"], limit: 4096)
    }

    package struct Directory: Sendable {
        package let computer: String
        package let key: String
        package let revision: Int
        package let members: [[String: String]]
        package let picker: Data
    }

    package func prepare(active: @escaping @Sendable () -> Bool,
                         refused: (DeletionFailure) -> Void = { _ in }) -> Directory? {
        guard let reply = request(.prepare, active: active, refused: refused),
              let data = Self.bytes(reply["directory"], limit: 20_000),
              let picker = Self.bytes(reply["picker"], limit: 20_000),
              let roster = directory(data, deleting: false) else { return nil }
        return Directory(computer: roster.computer, key: roster.key, revision: roster.revision,
                         members: roster.members, picker: picker)
    }

    package struct Roster: Sendable {
        package let computer: String
        package let key: String
        package let revision: Int
        package let members: [[String: String]]
    }

    private func directory(_ data: Data, deleting: Bool) -> Roster? {
        guard Self.compact(data), let directory = JSONShape.hostObject(data),
              OwnerActivity.count(directory["v"]) == 1, JSONValue.bool(directory["complete"]) == true,
              let canCreate = JSONValue.bool(directory["can_create"]),
              let key = JSONValue.string(directory["key"]), UpdateProducts.isDigest(key),
              let revision = OwnerActivity.count(directory["revision"]), (1..<9_007_199_254_740_991).contains(revision),
              let name = JSONValue.string(directory["name"]), (1...256).contains(name.utf8.count),
              name.trimmingCharacters(in: .whitespacesAndNewlines) == name,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }),
              let entries = directory["entries"] as? [[String: Any]], (1...8).contains(entries.count) else { return nil }
        // Everything read from a row is text. What a newer CLI adds to it stays unread.
        let rows = entries.map { row in row.compactMapValues { JSONValue.string($0) } }
        guard let first = rows.first, first["id"] == "default", first["key"] == key,
              primary.mainGeneration.map({ first["generation"] == $0 }) != false else { return nil }
        if canCreate {
            guard rows.count < 8, directory["reason"] == nil else { return nil }
        } else {
            guard deleting, JSONValue.string(directory["reason"]) != "full" || rows.count == 8 else { return nil }
        }
        // The draft checks names, profile IDs and generations together. Check keys here before projecting away optional keys.
        var keys = Set<String>()
        for value in rows.compactMap({ $0["key"] }) {
            guard UpdateProducts.isDigest(value), keys.insert(value).inserted else { return nil }
        }
        return Roster(computer: name, key: key, revision: revision, members: rows)
    }

    // Bound nesting before Foundation. hostObject also rejects duplicate
    // fields, trailing commas and non-integers while allowing 16-digit revisions.
    private static func compact(_ data: Data) -> Bool {
        var quoted = false, escaped = false, depth = 0
        for byte in data {
            guard byte >= 0x20 else { return false }
            if quoted {
                if escaped { escaped = false }
                else if byte == 0x5c { escaped = true }
                else if byte == 0x22 { quoted = false }
                continue
            }
            switch byte {
            case 0x20: return false
            case 0x22: quoted = true
            case 0x7b, 0x5b: depth += 1
            case 0x7d, 0x5d: depth -= 1
            default: break
            }
            guard (0...16).contains(depth) else { return false }
        }
        return !quoted && depth == 0
    }
}

extension AssistantCreationHost {
    package enum Picker: Sendable {
        case read, hosts, choose
    }

    package struct PickerWorker: Sendable {
        fileprivate let host: AssistantCreationHost
        fileprivate let row: PickerRow
        fileprivate let roster: Roster
        fileprivate let endpoint: WorkerEndpoint
        package var profile: String { row.profile }

        fileprivate var target: [String: String] {
            var result = ["id": profile, "generation": row.generation]
            result["key"] = row.member(in: roster)?["key"]
            return result
        }

        // The socket roster can publish a key without replacing a tile.
        // Never follow such a change, even on a manual refresh. The rest of
        // the list can change. Nil: one of the two gives no answer just now.
        fileprivate func current(active: @escaping @Sendable () -> Bool, refused: (DeletionFailure) -> Void) -> Bool? {
            guard active(), let fresh = host.prepareDeletion(active: active, refused: refused) else { return nil }
            guard row.accepts(fresh, primary: host.primary), fresh.key == roster.key,
                  row.member(in: fresh)?["key"] == row.member(in: roster)?["key"] else { return false }
            var silent = false
            let now = host.workerStatus(row, expected: endpoint, active: active, silent: { silent = true })
            return silent ? nil : now == endpoint
        }

        package func picker(_ verb: Picker, input: Data, active: @escaping @Sendable () -> Bool,
                            lostOwner: @escaping @Sendable () -> Void,
                            didWrite: @escaping @Sendable (DispatchTime) -> Void,
                            refused: (DeletionFailure) -> Void = { _ in }) -> Data? {
            host.sendPicker(verb, input: input, computer: roster.key, worker: self,
                            active: active, lostOwner: lostOwner, didWrite: didWrite, refused: refused)
        }
    }

    package func pinWorker(_ row: PickerRow, roster: Roster,
                           active: @escaping @Sendable () -> Bool) -> PickerWorker? {
        guard !Thread.isMainThread, row.accepts(roster, primary: primary),
              let endpoint = workerStatus(row, expected: nil, active: active) else { return nil }
        return PickerWorker(host: self, row: row, roster: roster, endpoint: endpoint)
    }

    func verifiesChatPeer(_ peer: Proc.Info, for row: PickerRow) -> Bool {
        guard let endpoint = workerStatus(row, expected: nil, active: { true }) else { return false }
        return peer.pid == endpoint.pid && peer.startTime == endpoint.started
    }

    private func workerStatus(_ row: PickerRow, expected: WorkerEndpoint?, active: @escaping @Sendable () -> Bool,
                              silent: () -> Void = {}) -> WorkerEndpoint? {
        guard active() else { return nil }
        let endpoint: WorkerEndpoint?
        switch peer {
        case .installed(let pin):
            guard let root = WorkerEndpoint.installedRoot(primaryDataRoot: primary.adoption.dataRoot,
                                                          profile: row.profile) else { return nil }
            endpoint = WorkerEndpoint.read(row: row, root: root, path: primary.adoption.executable,
                                           primary: primary, installed: pin, expected: expected, active: active,
                                           silent: silent)
        #if DEBUG
        case .synthetic(let reply):
            guard RunnerAction.extra(row.profile) else { return nil }
            let root = primary.adoption.dataRoot + "/profiles/" + row.profile
            let ref = UpdateNotice.freshID()
            guard let status = reply(["type": "host_status", "ref": ref], active) else { silent(); return nil }
            endpoint = WorkerEndpoint(status, ref: ref, row: row, root: root, fingerprint: Self.syntheticWorkerFingerprint,
                                      pin: nil)
        #endif
        }
        guard let endpoint, endpoint.pid != primary.pid, endpoint.instance != primary.instance, active() else { return nil }
        return endpoint
    }

    // The UI's typed requests own the model and choice validation. Check the
    // exact destination again here, against the prepared primary, before I/O.
    package func picker(_ verb: Picker, input: Data, computer: String,
                        active: @escaping @Sendable () -> Bool, lostOwner: @escaping @Sendable () -> Void,
                        didWrite: (@Sendable (DispatchTime) -> Void)? = nil,
                        refused: (DeletionFailure) -> Void = { _ in }) -> Data? {
        sendPicker(verb, input: input, computer: computer, worker: nil,
                   active: active, lostOwner: lostOwner, didWrite: didWrite, refused: refused)
    }

    private func sendPicker(_ verb: Picker, input: Data, computer: String, worker: PickerWorker?,
                            active: @escaping @Sendable () -> Bool, lostOwner: @escaping @Sendable () -> Void,
                            didWrite: (@Sendable (DispatchTime) -> Void)?,
                            refused: (DeletionFailure) -> Void) -> Data? {
        let limit: Int
        let call: Request
        switch verb {
        case .read: limit = 1024; call = .pickerRead(input)
        case .hosts: limit = 2048; call = .pickerHosts(input)
        case .choose: limit = 4096; call = .pickerChoose(input, didWrite)
        }
        guard !Thread.isMainThread, active(), let main = primary.mainGeneration,
              UpdateProducts.isDigest(computer), (1...limit).contains(input.count),
              Self.compact(input), let root = JSONShape.hostObject(input), JSONValue.int(root["v"]) == 2,
              JSONValue.string(root["computer"]) == computer,
              let target = root["target"] as? [String: String] else { return nil }
        if let worker {
            guard target == worker.target else { return nil }
        } else {
            guard target == ["id": "default", "generation": main, "key": computer] else { return nil }
        }
        switch verb {
        case .read:
            guard root.count == 3 else { return nil }
        case .hosts:
            guard root.count == 5, let basis = JSONValue.string(root["basis"]), UpdateProducts.isDigest(basis),
                  JSONValue.string(root["model"]) != nil else { return nil }
        case .choose:
            guard root.count == 6, JSONValue.string(root["action"]) == "pick",
                  let id = JSONValue.string(root["op_id"]), UUID(uuidString: id)?.uuidString == id,
                  let choice = JSONValue.dictionary(root["choice"]), choice.count == 2,
                  let basis = JSONValue.string(choice["basis"]), UpdateProducts.isDigest(basis),
                  let selection = choice["selection"] as? [String: String],
                  let provider = selection["provider"], selection["model"] != nil, selection["effort"] != nil,
                  (selection["host"] != nil) == (provider == "openrouter"),
                  selection.count == (provider == "openrouter" ? 4 : 3) else { return nil }
        }
        func sameWorker(_ refused: (DeletionFailure) -> Void) -> Bool? {
            guard let worker else { return true }
            let same = worker.current(active: active, refused: refused)
            if same == false, active() { lostOwner() }
            return same
        }
        guard sameWorker(refused) == true else { return nil }
        let reply = request(call, worker: worker, active: active, lostOwner: lostOwner, refused: refused)
        // The answer counts unless something speaks against it. A check that
        // gets no answer or is refused says nothing about what was sent.
        guard sameWorker({ _ in }) != false, let reply,
              let bytes = Self.bytes(reply["result"], limit: verb == .choose ? 4096 : 20_000),
              active() else { return nil }
        // Keep the compact bytes intact for the scoped snapshot, listing or
        // operation decoder. No transport error is a negative receipt.
        return bytes
    }
}

extension AssistantCreationHost {
    package func prepareDeletion(active: @escaping @Sendable () -> Bool,
                                 refused: (DeletionFailure) -> Void = { _ in }) -> Roster? {
        guard let reply = request(.prepareDeletion, active: active, refused: refused),
              let bytes = Self.bytes(reply["directory"], limit: 20_000),
              let roster = directory(bytes, deleting: true),
              primary.mainGeneration != nil || roster.members.count == 1 else { return nil }
        // The window also compares every field with its validated display roster.
        for (index, row) in roster.members.enumerated() {
            guard let id = row["id"], index == 0 || RunnerAction.extra(id),
                  let generation = row["generation"], RunnerAction.uuid(generation),
                  generation == generation.lowercased(), row["name"] != nil else { return nil }
        }
        return roster
    }

    package enum DeletionFailure: String, Error, Sendable {
        case stale, conflict, invalid, busy, revoked, failed, full
        case nameTaken = "name_taken"
        case characterTaken = "character_taken"
        case stopFailed = "stop_failed"
        case updateHost = "update_host"
        case phoneReset = "phone_reset"
        /// It still runs the version from before an update.
        case restartFirst = "restart_first"
    }

    package enum DeletionResult: Sendable, Equatable {
        case applied, refused(DeletionFailure), unconfirmed
    }

    // One exchange can spend this once. Only the transport can publish the
    // write boundary, and only the correlated result can supply a revision.
    package final class DeletionReceipt: Sendable {
        private enum Phase: Sendable {
            case ready, writing, sent(DispatchTime, Int?), revoked
        }
        private struct State: Sendable {
            var phase = Phase.ready
            var until: Double?
            /// The password's end. Once the request has left, only its answer matters.
            var sendBefore = Double.infinity

            func maySend(at time: Double) -> Bool { time < (until ?? -Double.infinity) && time < sendBefore }
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        private let now: @Sendable () -> Double

        package init(now: @escaping @Sendable () -> Double) { self.now = now }

        package func observe(until: Double, sendBefore: Double = .infinity) -> Bool {
            state.withLock {
                let time = now()
                switch $0.phase {
                case .revoked: return false
                // The request has left. Only its answer matters now, however old a status gets meanwhile.
                case .sent: return true
                case .ready, .writing: break
                }
                guard time < ($0.until ?? .infinity), time < until, time < sendBefore else { return false }
                $0.until = until
                $0.sendBefore = sendBefore
                return true
            }
        }

        fileprivate func begin() -> Bool {
            state.withLock {
                guard case .ready = $0.phase, $0.maySend(at: now()) else { return false }
                $0.phase = .writing
                return true
            }
        }

        fileprivate func written(until end: DispatchTime) {
            state.withLock {
                guard case .writing = $0.phase else { return }
                $0.phase = .sent(end, nil)
            }
        }

        fileprivate func applied(_ revision: Int) {
            state.withLock {
                guard case .sent(let end, nil) = $0.phase else { return }
                $0.phase = .sent(end, revision)
            }
        }

        package var mayWrite: Bool {
            state.withLock {
                switch $0.phase {
                case .ready, .writing: return $0.maySend(at: now())
                case .sent, .revoked: return false
                }
            }
        }

        package var receiving: Bool {
            state.withLock {
                guard case .sent(let end, _) = $0.phase else { return false }
                return DispatchTime.now() < end
            }
        }

        /// Nothing has begun to leave.
        package var unsent: Bool {
            state.withLock { if case .ready = $0.phase { return true } else { return false } }
        }

        // Consume once, after the main actor has rechecked the sheet. Once
        // the roster changes only an exact positive receipt can settle it.
        package func finish(_ result: DeletionResult, requiring revision: Int?) -> DeletionResult {
            state.withLock { state in
                let sent = state.phase
                state.phase = .revoked
                guard case .sent(let end, let value) = sent, !Task.isCancelled, DispatchTime.now() < end
                else { return .unconfirmed }
                if result == .applied && value == nil { return .unconfirmed }
                if let revision, result != .applied || value != revision { return .unconfirmed }
                // The list was another one, so nothing was started. Another press can send again.
                if result == .refused(.stale) { state = .init() }
                return result
            }
        }

        /// An open page that has sent nothing can wait out a gap in the status.
        package func restart() {
            state.withLock { if case .ready = $0.phase { $0.until = nil } }
        }

        package func revoke() { state.withLock { $0.phase = .revoked } }
    }

    package func delete(from roster: Roster, index: Int, receipt: DeletionReceipt? = nil,
                        active: @escaping @Sendable () -> Bool) -> DeletionResult {
        guard index > 0, roster.members.indices.contains(index),
              let name = roster.members[index]["name"].flatMap(Self.quoted) else { return .unconfirmed }
        return change("delete", #","confirmed_name":\#(name)"#, from: roster, index: index, receipt: receipt, active: active)
    }

    /// Pass only what changes. Any assistant, the first one included.
    package func edit(from roster: Roster, index: Int, name: String?, character: String?,
                      receipt: DeletionReceipt? = nil, active: @escaping @Sendable () -> Bool) -> DeletionResult {
        var fields = ""
        if let name {
            guard let name = Self.quoted(name) else { return .unconfirmed }
            fields += #","name":\#(name)"#
        }
        if let character { fields += #","character":"\#(character)""# }
        guard !fields.isEmpty else { return .unconfirmed }
        return change("edit", fields, from: roster, index: index, receipt: receipt, active: active)
    }

    private static func quoted(_ text: String) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(text)).map { String(decoding: $0, as: UTF8.self) }
    }

    private func change(_ action: String, _ fields: String, from roster: Roster, index: Int, receipt: DeletionReceipt?,
                        active: @escaping @Sendable () -> Bool) -> DeletionResult {
        guard roster.members.indices.contains(index),
              primary.mainGeneration.map({ roster.members.first?["generation"] == $0 }) ?? (roster.members.count == 1)
        else { return .unconfirmed }
        let row = roster.members[index]
        guard let id = row["id"], index == 0 ? id == "default" : RunnerAction.extra(id),
              let generation = row["generation"] else { return .unconfirmed }
        let op = UUID().uuidString
        var target = ["id": id, "generation": generation]
        var text = #"{"v":1,"action":"\#(action)","op_id":"\#(op)","computer":"\#(roster.key)","target":{"id":"\#(id)","generation":"\#(generation)""#
        if let key = row["key"] {
            target["key"] = key
            text += #","key":"\#(key)""#
        }
        text += #"},"revision":\#(roster.revision)\#(fields)}"#
        guard text.utf8.count <= 4096 else { return .unconfirmed }
        var refusal: DeletionFailure?
        guard let reply = request(.change(action, Data(text.utf8), receipt), active: active, refused: { refusal = $0 })
        else { return refusal.map(DeletionResult.refused) ?? .unconfirmed }
        guard let bytes = Self.bytes(reply["result"], limit: 4096), Self.compact(bytes),
              let result = JSONShape.hostObject(bytes), OwnerActivity.count(result["v"]) == 1,
              JSONValue.string(result["action"]) == action, JSONValue.string(result["op_id"]) == op,
              JSONValue.string(result["computer"]) == roster.key,
              let returned = JSONValue.dictionary(result["target"]),
              target.allSatisfy({ JSONValue.string(returned[$0.key]) == $0.value }),
              let code = JSONValue.string(result["code"]) else { return .unconfirmed }
        if code == "applied" {
            guard let revision = OwnerActivity.count(result["revision"]),
                  revision > roster.revision, revision <= 9_007_199_254_740_991 else { return .unconfirmed }
            receipt?.applied(revision)
            return .applied
        }
        // Expired, unavailable and a code of a newer CLI cannot rule out a committed operation.
        guard result["revision"] == nil, let failure = DeletionFailure(rawValue: code) else { return .unconfirmed }
        return .refused(failure)
    }
}
