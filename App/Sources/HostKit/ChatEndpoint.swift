import Foundation
import os

/// A worker's PID isn't in the window snapshot. Use the same host_status
/// check against the runner's instance digest as the worker's AI picker.
package struct ChatEndpoint: Equatable, Sendable {
    package let socket: URL
    private let pid: Int32
    private let started: Int
    private let instance: String
    private let image: Int?
    private let worker: AssistantCreationHost.PickerRow?

    private let connected = OSAllocatedUnfairLock(initialState: Proc.Info?.none)

    #if DEBUG
    package init(socket: URL, owner: OwnerStatus) {
        self.socket = socket
        pid = owner.pid
        started = owner.startTime
        instance = owner.instanceID
        image = owner.image
        worker = nil
    }

    #endif

    package init?(_ snapshot: Snapshot, target: AssistantTarget, index: Int, now: Double) {
        guard let root = snapshot.adoption?.dataRoot, let owner = snapshot.owner,
              owner.mode == "full", owner.admissionOpen,
              owner.dataRoot.map({ $0 == root }) != false,
              owner.runner?.mainGeneration.map({ $0 == target.installationID }) != false else { return nil }
        pid = owner.pid
        started = owner.startTime
        instance = owner.instanceID
        image = owner.image
        if index == 0 {
            guard target.profileID == "default", target.generation == target.installationID else { return nil }
            socket = DataRoot(root).socket
            worker = nil
        } else {
            guard let revision = snapshot.displayActivity(at: now)?.revision,
                  let row = AssistantCreationHost.PickerRow(snapshot, index: index, revision: revision, now: now),
                  row.profile == target.profileID, row.generation == target.generation,
                  let path = AssistantCreationHost.WorkerEndpoint.installedRoot(primaryDataRoot: root, profile: row.profile)
            else { return nil }
            socket = DataRoot(path).socket
            worker = row
        }
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.socket == rhs.socket && lhs.pid == rhs.pid && lhs.started == rhs.started &&
            lhs.instance == rhs.instance && lhs.image == rhs.image && lhs.worker?.digest == rhs.worker?.digest
    }

    package func verifyPeer(_ fd: Int32) -> Bool {
        guard let peer = AppSocket.peer(fd), !peer.stopped else { return false }
        if let worker {
            guard let host = AssistantCreationHost(worker.primary), host.verifiesChatPeer(peer, for: worker)
            else { return false }
        } else if peer.pid != pid || peer.startTime != started { return false }
        connected.withLock { $0 = peer }
        return true
    }

    package enum CommandResult: Sendable { case lines([String]), unknown, ended, tooLong }

    package func command(_ line: String) -> CommandResult {
        let ref = UUID().uuidString
        let body = ["type": "command", "line": line, "ref": ref]
        guard let bytes = try? JSONSerialization.data(withJSONObject: body), bytes.count < 1 << 20 else {
            return .tooLong
        }
        guard let expected = connected.withLock({ $0 }),
              case .success(let reply) = AppSocket.request(body, on: socket, expecting: "command_result",
                  ref: ref, limit: 120, verifyPeer: { fd in
                      guard let peer = AppSocket.peer(fd), !peer.stopped else { return false }
                      return peer.pid == expected.pid && peer.startTime == expected.startTime
                  }) else { return .ended }
        guard JSONValue.bool(reply["handled"]) == true else { return .unknown }
        return .lines(reply["lines"] as? [String] ?? [])
    }

    package func request(show: Bool) -> Bool {
        guard let expected = connected.withLock({ $0 }) else { return false }
        let body = show ? ["type": "command", "line": "/show"] : ["type": "stop"]
        guard case .success(let reply) = AppSocket.request(body, on: socket,
            expecting: show ? "command_result" : "ack", ref: UUID().uuidString, limit: 10, verifyPeer: { fd in
                guard let peer = AppSocket.peer(fd), !peer.stopped else { return false }
                return peer.pid == expected.pid && peer.startTime == expected.startTime
            })
        else { return false }
        return !show || JSONValue.bool(reply["handled"]) == true
    }
}
