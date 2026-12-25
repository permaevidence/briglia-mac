import Foundation
import Darwin
import StarterCore

/// A CLI timestamp has whole-second precision. An observation in the
/// request's second cannot prove that the engine checked after the request.
public struct EngineCheckBoundary: Codable, Equatable, Sendable {
    struct Scope: Codable, Equatable, Hashable, Sendable {
        let executable, dataRoot, instance: String
        let pid: Int32
        let start: Int
        let image: Int?

        init?(_ s: Snapshot) {
            guard let a = s.adoption, let owner = s.owner else { return nil }
            executable = a.executable
            dataRoot = a.dataRoot
            instance = owner.instanceID
            pid = owner.pid
            start = owner.startTime
            image = owner.image
        }

        var name: String {
            Self.name(executable: executable, dataRoot: dataRoot, instance: instance, pid: pid, start: start, image: image)
        }

        static func name(executable: String, dataRoot: String, instance: String, pid: Int32, start: Int, image: Int?) -> String {
            let key = [executable, dataRoot, instance, String(pid), String(start), image.map(String.init) ?? "-"]
            return "engine-check-" + AdoptionDigest.of(key.joined(separator: "\0")) + ".json"
        }
    }

    let scope: Scope
    public let observation: OwnerUpdates.CLI?
    public let requestedAt: Int
    public let monotonic: Double
    // Preserve a stronger previous boundary across clock rollback or a
    // temporarily unreadable CLI store, without changing what this check saw.
    var previous: Int?
    public var floor: Int { max(requestedAt, observation?.checkedAt ?? -1, previous ?? -1) }

    public func matches(_ s: Snapshot) -> Bool { Scope(s) == scope }

    func succeeded(in s: Snapshot) -> Bool {
        guard matches(s), UpdateRoute(s, enabled: true).asksEngine,
              let observed = s.ownerObservedAt, observed > monotonic,
              let cli = s.updates?.cli, cli.check == .ok, cli.latestUnreadable != true,
              cli.eligible != nil, cli.eligible != true || cli.latest != nil,
              let checked = cli.checkedAt else { return false }
        return checked > floor
    }
}

/// Accessed only on the driver's queue. A different owner cannot consume
/// a failure or displace one whose publication is still pending.
final class EngineChecks {
    struct Request {
        let wall, monotonic: Double
    }

    let paths: HostPaths
    var syncPublication: (Int32) -> Int32 = fsync
    var wallTime: () -> Double = { Date().timeIntervalSince1970 }
    var wait: (Double) -> Void = { seconds in
        _ = DispatchSemaphore(value: 0).wait(timeout: .now() + seconds)
    }
    private var pending = [EngineCheckBoundary.Scope: EngineCheckBoundary]()

    init(paths: HostPaths) { self.paths = paths }

    func file(_ scope: EngineCheckBoundary.Scope) -> EngineFile<EngineCheckBoundary> {
        EngineFile(paths: paths, name: scope.name, syncPublication: syncPublication)
    }

    // On the starter's driver queue, before the final host_status read.
    // Spend only the remainder of this second on a single monotonic timeout.
    // A clock rollback or a future stored floor must never extend the wait.
    func acceptRequest() -> Request {
        let request = Request(wall: wallTime(), monotonic: Driver.monotonicSeconds())
        wait(request.wall.rounded(.down) + 1 - request.wall)
        return request
    }

    func begin(_ s: Snapshot, request: Request? = nil) -> EngineCheckBoundary? {
        guard let scope = EngineCheckBoundary.Scope(s) else { return nil }
        let prior = pending[scope] ?? file(scope).read().value
        return EngineCheckBoundary(scope: scope, observation: s.updates?.cli,
                                   requestedAt: Int(request?.wall ?? wallTime()),
                                   monotonic: request?.monotonic ?? Driver.monotonicSeconds(), previous: prior?.floor)
    }

    // Keep the command unresolved until a fresh pass proves success.
    func record(_ boundary: EngineCheckBoundary) {
        pending[boundary.scope] = file(boundary.scope).store(boundary) ? nil : boundary
    }

    func observe(_ s: inout Snapshot, verified: Bool) {
        guard let scope = EngineCheckBoundary.Scope(s), UpdateRoute(s, enabled: true).asksEngine else { return }
        let storage = file(scope)
        let stored = storage.read()
        s.engineCheckUnreadable = stored.isNotKnown || stored.value.map { $0.scope != scope } == true
        s.failedEngineCheck = pending[scope] ?? stored.value
        guard s.engineCheckUnreadable == false, var failure = s.failedEngineCheck else { return }
        if let prior = stored.value, prior != failure {
            failure.previous = max(prior.floor, failure.previous ?? -1)
            s.failedEngineCheck = failure
        }
        if verified, failure.succeeded(in: s), storage.store(nil) {
            pending[scope] = nil
            s.failedEngineCheck = nil
        } else if pending[scope] != nil {
            record(failure)
        }
    }
}
