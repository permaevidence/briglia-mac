import Foundation
import HostKit
import os

extension AssistantGridPublication {
    /// Explicit local display only. Each read checks the adopted CLI's
    /// discovery before requesting a roster, even on the same reservation.
    func readDisplay(computer: String) -> Task<Bool, Never>? {
        guard let request = AssistantDisplayRead(computer: computer, backend: .installed) else { return nil }
        return captureDisplay(using: request)
    }

    /// One explicit display request on this reservation. The caller must
    /// already know the stable installation ID independently of the roster.
    func readDisplay(installationID: String, computer: String) -> Task<Bool, Never>? {
        guard let request = AssistantDisplayRead(installationID: installationID, computer: computer,
                                                backend: .installed) else { return nil }
        return captureDisplay(using: request)
    }

    #if DEBUG
    func readDisplayForTesting(computer: String,
                               acquire: @escaping @Sendable () -> (any AssistantDisplayRead.Origin)?,
                               capture: @escaping AssistantDisplayCapture.Capture) -> Task<Bool, Never>? {
        guard let request = AssistantDisplayRead(computer: computer, backend: .testing(acquire, capture))
        else { return nil }
        return captureDisplay(using: request)
    }

    func readDisplayForTesting(installationID: String, computer: String,
                               acquire: @escaping @Sendable () -> (any AssistantDisplayRead.Origin)?,
                               capture: @escaping AssistantDisplayCapture.Capture) -> Task<Bool, Never>? {
        guard let request = AssistantDisplayRead(installationID: installationID, computer: computer,
                                                backend: .testing(acquire, capture)) else { return nil }
        return captureDisplay(using: request)
    }
    #endif
}

extension AssistantDisplayOrigin: AssistantDisplayRead.Origin {}

/// Retained by exactly one publication, including while its first read is
/// pending. A refresh keeps both the observation and the roster baseline.
@MainActor
final class AssistantDisplayRead {
    protocol Origin: Sendable {
        var executable: String { get }
        var dataRoot: String { get }
        var installedCDHash: String { get }
        func matches(_ facts: Snapshot.AdoptionFacts?) -> Bool
        func revalidate() -> Bool
    }

    fileprivate enum Backend: Sendable {
        case installed
        #if DEBUG
        case testing(@Sendable () -> (any Origin)?, AssistantDisplayCapture.Capture)
        #endif

        func acquire() -> (any Origin)? {
            switch self {
            case .installed: return AssistantDisplayOrigin.acquire()
            #if DEBUG
            case .testing(let acquire, _): return acquire()
            #endif
            }
        }
    }

    private let initialScope: AssistantDisplayRoster.Scope
    private let computer: String
    private let backend: Backend
    private var source: Source?

    fileprivate init?(installationID: String? = nil, computer: String, backend: Backend) {
        guard installationID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true,
              !computer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        initialScope = installationID.map(AssistantDisplayRoster.Scope.explicit) ?? .adopted
        self.computer = computer
        self.backend = backend
    }

    var live: Bool {
        #if DEBUG
        if case .testing = backend { return false }
        #endif
        return true
    }

    func sameScope(as other: AssistantDisplayRead) -> Bool {
        live == other.live && initialScope.matches(other.initialScope) &&
            computer.utf8.elementsEqual(other.computer.utf8)
    }

    func prepare(adoption: Snapshot.AdoptionFacts, active: @escaping @Sendable () -> Bool,
                 revoke: @escaping @Sendable () -> Void) async -> Bool {
        if source != nil { return current }
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let origin: (any Origin)? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { [backend] in
                    guard active(), !cancelled.withLock({ $0 }) else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let origin = backend.acquire()
                    if origin == nil { revoke() }
                    continuation.resume(returning: origin)
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        // Even if cancelled during acquisition, never sample a second origin
        // on this reservation. Only a subsequent explicit read may use it.
        guard active(), let origin else { return false }
        let pin = AssistantDisplayRoster.Evidence(adoption: adoption, scope: initialScope,
                                                 installedCDHash: origin.installedCDHash)
        source = Source(origin: origin, pin: pin, active: active, revoke: revoke)
        return current
    }

    var current: Bool { source?.current() != nil }

    func confirmScope(using adapter: AssistantDisplayCapture) async -> Bool {
        guard let source, adapter.generation === source.generation else { return false }
        guard case .adopted = initialScope else { return true }
        let discovery = await adapter.discover(pin: source.pin, active: source.active)
        // A cancelled attempt has no answer. A completed failure, including
        // loss of the offer on refresh, retires this observation permanently.
        guard !Task.isCancelled, source.active() else { return false }
        guard let discovery, source.confirm(discovery) else {
            source.revoke()
            return false
        }
        return true
    }

    func binding() -> AssistantDisplayRoster.Binding? {
        guard let source else { return nil }
        let binding = AssistantDisplayRoster.Binding(pin: source.pin, adoptedExecutable: source.origin.executable,
                                                     computer: computer)
        if binding == nil { source.revoke() }
        return binding
    }

    func adapter(cliEnvironment: [String: String]) -> AssistantDisplayCapture? {
        guard let source else { return nil }
        switch backend {
        case .installed:
            // Use the adapter's checked suspended child and actual image hash.
            return AssistantDisplayCapture(cliEnvironment: cliEnvironment, source: source,
                                           generation: source.generation, installed: { call in
                guard let home = call.environment["HOME"],
                      Finder.pathProblem(call.executable, home: URL(fileURLWithPath: home, isDirectory: true)) == nil
                else {
                    source.revoke()
                    return nil
                }
                return source.installed(call)
            })
        #if DEBUG
        case .testing(_, let capture):
            return AssistantDisplayCapture(cliEnvironment: cliEnvironment, source: source,
                                           generation: source.generation, installed: { source.installed($0) },
                                           capture: capture)
        #endif
        }
    }

    private final class Source: AssistantDisplayCapture.Source {
        let generation = AssistantDisplayCapture.Generation()
        let origin: any Origin
        private let evidence: OSAllocatedUnfairLock<AssistantDisplayRoster.Evidence>
        var pin: AssistantDisplayRoster.Evidence { evidence.withLock { $0 } }
        let active: @Sendable () -> Bool
        let revoke: @Sendable () -> Void

        init(origin: any Origin, pin: AssistantDisplayRoster.Evidence,
             active: @escaping @Sendable () -> Bool, revoke: @escaping @Sendable () -> Void) {
            self.origin = origin
            evidence = OSAllocatedUnfairLock(initialState: pin)
            self.active = active
            self.revoke = revoke
        }

        // Only the first successful discovery can add a scope. Thereafter
        // every worker observes the same immutable identity, even after a
        // failed or cancelled roster request.
        func confirm(_ discovery: AssistantDisplayDiscovery) -> Bool {
            evidence.withLock { pin in
                let scope = AssistantDisplayRoster.Scope.discovered(discovery)
                if case .adopted = pin.scope {
                    pin = .init(adoption: pin.adoption, scope: scope, installedCDHash: pin.installedCDHash)
                }
                return pin.scope.matches(scope)
            }
        }

        // Publication admission closes synchronously on any queue. Never
        // hold its lock across origin checks, revocation or file inspection.
        func current() -> (generation: AssistantDisplayCapture.Generation, evidence: AssistantDisplayRoster.Evidence)? {
            guard active() else { return nil }
            let pin = self.pin
            guard origin.matches(pin.adoption),
                  origin.executable.utf8.elementsEqual(pin.adoption.executable.utf8),
                  origin.dataRoot.utf8.elementsEqual(pin.adoption.dataRoot.utf8),
                  origin.installedCDHash.utf8.elementsEqual(pin.installedCDHash.utf8) else {
                revoke()
                return nil
            }
            return active() ? (generation, pin) : nil
        }

        func installed(_ call: AssistantDisplayCapture.Call) -> String? {
            guard active() else { return nil }
            guard call.executable.utf8.elementsEqual(origin.executable.utf8), origin.revalidate() else {
                revoke()
                return nil
            }
            return active() ? pin.installedCDHash : nil
        }
    }
}
