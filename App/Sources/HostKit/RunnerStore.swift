import Darwin
import Foundation
import StarterCore

/// The starter's private support directory, never the CLI data directory.
/// Each scope gets its own immutable capability. Returning to the same
/// scope after a crash must still establish the same ownership.
struct RunnerStore {
    struct Ledger: Codable, Equatable, Sendable {
        let scope: String
        let owner: String
        var counter: Int
        var desired: Desired
        var pending: [String: String] = [:]

        func valid(for key: String) -> Bool {
            scope == key && RunnerAction.id(owner) && counter > 0 && pending.count <= 64
                && Set(pending.values).count == pending.count
                && pending.allSatisfy { UpdateProducts.isDigest($0.key) && RunnerAction.id($0.value) && $0.value != owner }
        }
    }

    private let file: EngineFile<Ledger>
    private let scope: String
    private let context: RunnerContext
    private let support: ItemIdentity

    init?(paths: HostPaths, context: RunnerContext) {
        let a = context.adoption
        guard let id = a.adoptionID, RunnerAction.id(id), RunnerAction.uuid(context.mainGeneration),
              a.dataRoot.hasPrefix("/"), !a.dataRoot.utf8.contains(0),
              RunnerBinding.dataFolder(a.dataRoot) != nil,
              let folder = UpdateStaging.openRoot(paths.support, create: false) else { return nil }
        defer { close(folder) }
        guard let identity = InstallFS.identity(of: folder) else { return nil }
        support = identity
        scope = Self.scope(id, root: a.dataRoot, generation: context.mainGeneration)
        file = EngineFile(paths: paths, name: "runner-\(scope).json", canonical: true, expectedFolder: identity)
        self.context = context
    }

    /// Only what a restart of the Mac leaves alone: a disk can get another number then.
    static func scope(_ id: String, root: String, generation: String) -> String {
        AdoptionDigest.of([id, root, generation].joined(separator: "\0"))
    }

    private func named() -> Bool {
        guard let folder = UpdateStaging.openRoot(file.paths.support, create: false) else { return false }
        defer { close(folder) }
        return InstallFS.identity(of: folder) == support
    }

    // All fields have already passed the closed ASCII grammars. A status
    // poll has the same id even across restarts or interleaved observations
    // of different instances. No token material enters the observation id.
    private func key(_ action: RunnerAction) -> String {
        Self.key(action, scope: scope, context: context)
    }

    static func key(_ action: RunnerAction, scope: String, context: RunnerContext) -> String {
        key(action, scope: scope, counter: context.intent.counter)
    }

    private static func key(_ action: RunnerAction, scope: String, counter: Int) -> String {
        var parts = ["runner-v1", scope, String(counter), action.verb, action.instance ?? ""]
        if case .retry(_, let profile, let generation) = action { parts += [profile, generation] }
        return AdoptionDigest.of(parts.joined(separator: "\0"))
    }

    /// Called only on the driver queue. Persist before any possible delivery.
    func reserve(_ action: RunnerAction) -> RunnerRequest? {
        let intent = context.intent
        guard action.valid(for: intent, main: context.mainGeneration), named() else { return nil }
        let prior = file.read()
        var ledger: Ledger
        switch prior {
        case .notKnown: return nil
        case .absent:
            ledger = Ledger(scope: scope, owner: UpdateNotice.freshID(), counter: intent.counter, desired: intent.desired)
        case .value(let stored):
            guard stored.valid(for: scope), stored.counter <= intent.counter else { return nil }
            ledger = stored
            if ledger.counter < intent.counter {
                ledger.counter = intent.counter
                ledger.desired = intent.desired
                ledger.pending.removeAll()
            }
        }
        guard ledger.desired == intent.desired, action.instance != ledger.owner else { return nil }
        let operation = key(action)
        let id: String
        if case .status = action {
            id = String(operation.prefix(32))
        } else {
            id = ledger.pending[operation] ?? UpdateNotice.freshID()
            ledger.pending[operation] = id
        }
        guard id != ledger.owner, ledger.valid(for: scope), named(),
              prior == .value(ledger) || file.store(ledger, replacing: prior),
              file.read() == .value(ledger), named() else { return nil }
        return RunnerRequest(context: context, action: action, id: id, owner: ledger.owner)
    }

    func current(_ request: RunnerRequest) -> Bool {
        guard named(), let ledger = file.read().value, ledger.valid(for: scope),
              context == request.context, ledger.counter == context.intent.counter, ledger.desired == context.intent.desired,
              request.owned(by: ledger.owner), named() else { return false }
        if case .status = request.action { return true }
        return ledger.pending[key(request.action)] == request.id
    }

    /// Local continuity check only. Never sent to a child or published.
    var ownership: String? {
        guard named(), let ledger = file.read().value, ledger.valid(for: scope),
              ledger.counter == context.intent.counter, ledger.desired == context.intent.desired,
              named() else { return nil }
        return AdoptionDigest.of(scope + ledger.owner)
    }

    /// A replay of a spawn bound to a vanished launch returns incomplete.
    /// Only a subsequent verified vacancy can retire that reservation. A
    /// timeout alone, an ordinary poll, or a retry of a worker never does.
    func retireLaunch(_ action: RunnerAction, after status: RunnerReply) -> Bool {
        guard action == .start || action == .drain, let witness = context.ownership,
              ownership == witness, let prior = file.read().value else { return false }
        switch status {
        case .absent: break
        case .unknown(let rows) where !rows.isEmpty: break
        default: return false
        }
        var ledger = prior
        guard ledger.pending.removeValue(forKey: key(action)) != nil else { return false }
        return ownership == witness && file.store(ledger, replacing: .value(prior)) && ownership == witness
    }

    /// A timeout, stale observation or ambiguous acknowledgement never
    /// spends the request id. Status polls cannot consume mutation receipts.
    func finish(_ request: RunnerRequest, reply: RunnerReply) -> RunnerReply {
        guard current(request) else { return .superseded }
        if case .status = request.action { return reply }
        switch reply {
        case .running, .stopped, .absent, .terminal, .foreign, .refused(.invalid), .refused(.stale):
            guard let prior = file.read().value, request.owned(by: prior.owner),
                  prior.counter == context.intent.counter, prior.valid(for: scope) else { return .uncertain }
            var ledger = prior
            guard ledger.pending.removeValue(forKey: key(request.action)) == request.id,
                  named(), file.store(ledger, replacing: .value(prior)), named() else { return .uncertain }
        default: break
        }
        return reply
    }
}
