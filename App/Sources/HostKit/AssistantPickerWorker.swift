import Foundation

extension AssistantCreationHost {
    /// The position belongs to the displayed directory. Runner order can
    /// differ, so join the selected row by both ID and generation.
    package struct PickerRow: Equatable, Sendable {
        package let index: Int
        let revision: Int
        let profile: String
        let generation: String
        private let digest: String
        private let primary: Primary

        package init?(_ s: Snapshot, index: Int, revision: Int, now: Double) {
            guard index > 0, let primary = Primary(s, now: now),
                  let activity = s.displayActivity(at: now), activity.revision == revision,
                  activity.extras.indices.contains(index - 1),
                  let extras = s.extras, extras.ownedSupervisor, extras.state == .running,
                  s.owner?.supervisor == true
            else { return nil }
            let member = activity.extras[index - 1]
            guard member.state == .working || member.state == .free,
                  let row = extras.rows.first(where: { $0.profile == member.id && $0.generation == member.generation }),
                  row.enabled, row.state == "running", !row.canRetry,
                  let digest = row.workerDigest, digest.utf8.count == 64, UpdateProducts.isDigest(digest)
            else { return nil }
            self.index = index
            self.revision = revision
            self.primary = primary
            profile = member.id
            generation = member.generation
            self.digest = digest
        }

        package func matches(_ s: Snapshot, now: Double) -> Bool {
            Self(s, index: index, revision: revision, now: now) == self
        }

        /// For a page that is open: the same assistant still runs in the same process, as far as this pass can say.
        /// The list's number and the other assistants don't count. The assistant itself is asked before anything is sent.
        package func stands(in s: Snapshot) -> Bool {
            guard let extras = s.extras, extras.state == .running || extras.state == .checking,
                  let row = extras.rows.first(where: { $0.profile == profile && $0.generation == generation })
            else { return false }
            return (row.state == "running" || row.state == "unknown") && (row.workerDigest ?? digest) == digest
        }

        func member(in roster: Roster) -> [String: String]? {
            roster.members.first { $0["id"] == profile && $0["generation"] == generation }
        }

        func accepts(_ roster: Roster, primary: Primary) -> Bool {
            guard self.primary == primary, RunnerAction.extra(profile), let state = member(in: roster)?["state"]
            else { return false }
            return state == "free" || state == "working"
        }

        func matches(instance: String, fingerprint: String) -> Bool {
            RunnerAction.id(instance) &&
                digest == Snapshot.Extras.Row.digest(profile: profile, generation: generation,
                                                     instance: instance, fingerprint: fingerprint)
        }
    }

    /// A protocol image is an opaque worker value. Keep the kernel image
    /// pinned separately, including across reads for the same panel.
    struct WorkerEndpoint: Equatable, Sendable {
        let root: String
        let instance: String
        let image: Int
        let pid: Int32
        let started: Int
        let pin: Pin?

        // The CLI stores extras beside the pinned primary. Reject ambiguous
        // components instead of normalizing the path before the peer check.
        static func installedRoot(primaryDataRoot: String, profile: String) -> String? {
            guard RunnerAction.extra(profile), primaryDataRoot.hasPrefix("/"), primaryDataRoot.hasSuffix("/briglia"),
                  primaryDataRoot.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }) else { return nil }
            let parts = primaryDataRoot.utf8.dropFirst().split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            guard parts.allSatisfy({ !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) })
            else { return nil }
            return primaryDataRoot + "-profiles/" + profile
        }

        init?(_ reply: [String: Any], ref: String, row: PickerRow, root: String, fingerprint: String, pin: Pin?) {
            guard JSONValue.string(reply["type"]) == "host_status_result", JSONValue.string(reply["ref"]) == ref,
                  reply["error"] == nil, reply["refused"] == nil,
                  reply["ok"] == nil || JSONValue.bool(reply["ok"]) == true,
                  OwnerActivity.count(reply["host_api"]) == 1, JSONValue.string(reply["mode"]) == "full",
                  JSONValue.string(reply["admission"]) == "open",
                  let owner = JSONValue.dictionary(reply["owner"]), JSONValue.string(owner["kind"]) == "supervised",
                  JSONValue.bool(owner["tty"]) == false,
                  JSONValue.string(reply["data_root"])?.utf8.elementsEqual(root.utf8) == true,
                  let instance = JSONValue.string(reply["instance_id"]),
                  row.matches(instance: instance, fingerprint: fingerprint),
                  let image = OwnerActivity.count(reply["image"]), image > 0,
                  let number = OwnerActivity.count(reply["pid"]), let pid = Int32(exactly: number), pid > 1,
                  let started = OwnerActivity.count(reply["start_time"]), started > 0 else { return nil }
            if let pin {
                guard pin.process.image.pid == pid, pin.process.startTime == started else { return nil }
            }
            self.root = root
            self.instance = instance
            self.image = image
            self.pid = pid
            self.started = started
            self.pin = pin
        }

        func unchanged(path: String) -> Bool {
            guard let pin else { return false }
            return pin.unchanged(path: path, dataRoot: root, pid: pid, started: started)
        }

        static func read(row: PickerRow, root: String, path: String, primary: Primary, installed: Pin,
                         expected: WorkerEndpoint?, active: @escaping @Sendable () -> Bool,
                         silent: () -> Void) -> WorkerEndpoint? {
            guard active(), installed.unchanged(primary) else { return nil }
            let ref = UpdateNotice.freshID()
            var checked: Pin?
            let response = AppSocket.request(["type": "host_status"], on: DataRoot(root).socket,
                expecting: "host_status_result", ref: ref, limit: 5, verifyPeer: { fd in
                    guard active(), let info = AppSocket.peer(fd), !info.stopped,
                          info.pid != installed.process.image.pid else { return false }
                    return expected == nil || (info.pid == expected?.pid && info.startTime == expected?.started)
                }, beforeWrite: { _, peer, _ in
                    guard active(), let pin = installed.worker(path: path, dataRoot: root, peer: peer),
                          expected == nil || expected?.pin == pin,
                          installed.unchanged(primary), active() else { return false }
                    checked = pin
                    return true
                })
            if case .failure(let failure) = response, failure.reason != .wrongPeer { silent() }
            guard case .success(let reply) = response, active(), let checked,
                  let endpoint = Self(reply, ref: ref, row: row, root: root, fingerprint: checked.hash, pin: checked),
                  endpoint.unchanged(path: path), installed.unchanged(primary), active() else { return nil }
            return endpoint
        }
    }
}
