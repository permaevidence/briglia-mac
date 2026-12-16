import Foundation
import StarterCore

struct UpdateSettlement: Codable, Equatable, Sendable {
    let executable, dataRoot: String
    let generation: Int
    let intent: OwnerUpdates.Intent
}

extension OwnerUpdates.Intent {
    public func settledRecently(at now: Int) -> Bool {
        guard outcome != nil, let updated, updated >= 0, updated <= now else { return false }
        return now - updated < 3600
    }
}

/// One writer, the starter. Keep the ids across both window and starter
/// restarts, including an admission that never appeared in host_status.
struct UpdateHistory: Codable, Equatable, Sendable {
    static let capacity = 4
    static let attemptLimit = 4
    struct Lookup: Codable, Equatable, Sendable {
        let id: String
        var attempts = 0
    }
    let executable, dataRoot: String
    let generation: Int
    var pending: [Lookup] = []
    var settled: OwnerUpdates.Intent?

    mutating func track(_ id: String) {
        guard pending.first?.id != id else { return }
        pending.removeAll { $0.id == id }
        pending = [Lookup(id: id)] + Array(pending.prefix(Self.capacity - 1))
        settled = nil
    }
}

extension HostUpdates {
    private func history(in s: Snapshot) -> (EngineFile<UpdateHistory>, UpdateHistory)? {
        guard let a = s.adoption, let generation = s.updates?.generation else { return nil }
        let key = AdoptionDigest.of(a.executable + "\0" + a.dataRoot)
        let file = EngineFile<UpdateHistory>(paths: submission.paths, name: "update-history-\(key).json",
                                             syncPublication: syncHistory)
        // Only unconfirmed writes take precedence over disk. Once confirmed,
        // an unreadable record must never fall back to a cached success.
        let empty = UpdateHistory(executable: a.executable, dataRoot: a.dataRoot, generation: generation)
        if let prior = pendingHistory[file.name] ?? file.read().value {
            guard prior.executable == a.executable, prior.dataRoot == a.dataRoot, prior.pending.count <= UpdateHistory.capacity,
                  prior.pending.allSatisfy({ (0..<UpdateHistory.attemptLimit).contains($0.attempts) && OwnerUpdates.bounded($0.id) != nil })
            else { return nil }
            if prior.generation == generation { return (file, prior) }
            pendingHistory[file.name] = file.store(nil) ? nil : empty
        }
        return (file, empty)
    }

    @discardableResult
    private func publishHistory(_ next: UpdateHistory, to file: EngineFile<UpdateHistory>) -> Bool {
        let confirmed = file.store(next)
        pendingHistory[file.name] = confirmed ? nil : next
        return confirmed
    }

    func track(_ id: String, in s: Snapshot) {
        guard let (file, prior) = history(in: s) else { return }
        var next = prior
        next.track(id)
        if next != prior || pendingHistory[file.name] != nil { publishHistory(next, to: file) }
    }

    func settlement(in s: Snapshot, limit: Double) -> UpdateSettlement? {
        guard let updates = s.updates, updates.activeUnreadable != true,
              updates.active != nil || updates.explicitlyIdle == true,
              let (file, prior) = history(in: s) else { return nil }
        var next = prior
        let active = updates.active?.id
        if let active { next.track(active) }
        // A replacement stays in front. Fetch at most one disappeared id
        // per pass, through the same owner/peer check as the report.
        if let index = next.pending.firstIndex(where: { $0.id != active }) {
            let id = next.pending[index].id
            if index == 0 { next.settled = nil }
            let beforeAttempt = next
            next.pending[index].attempts += 1
            if next.pending[index].attempts >= UpdateHistory.attemptLimit { next.pending.removeSubrange(index...) }
            guard file.store(next) else {
                // No lookup was sent. Keep the new tracking order without
                // spending an attempt on a failed publication.
                pendingHistory[file.name] = beforeAttempt
                return nil
            }
            pendingHistory[file.name] = nil
            let answer = UpdateWire.get(id: id, generation: next.generation, on: DataRoot(next.dataRoot).socket,
                                        limit: min(limit, 2), exchange: exchange)
            guard case .accepted(let result) = answer, result.id == id,
                  result.outcome != nil, result.updated != nil else { return nil }
            // An older retry must never overwrite a newer conclusion.
            next.pending = Array(next.pending.prefix(index))
            next.settled = result
            guard publishHistory(next, to: file) else { return nil }
        } else if next != prior || pendingHistory[file.name] != nil {
            guard publishHistory(next, to: file) else { return nil }
        }
        guard let intent = next.settled else { return nil }
        guard intent.settledRecently(at: wallTime()) else {
            next.settled = nil
            publishHistory(next, to: file)
            return nil
        }
        return UpdateSettlement(executable: next.executable, dataRoot: next.dataRoot,
                                generation: next.generation, intent: intent)
    }
}
