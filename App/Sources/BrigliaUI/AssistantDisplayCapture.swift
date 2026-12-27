import Foundation
import HostKit
import os

/// One local display observation. The binding supplies every destination
/// and code pin. Only the suspended child can supply the running hash.
struct AssistantDisplayCapture: Sendable {
    // The old starter can lose every row after the exchange. Read the complete
    // list independently so a partial activity answer cannot look idle.
    static func switchRoster(_ s: Snapshot, environment: [String: String]) -> UpdateStarter.Roster? {
        guard let a = s.adoption, let call = Call(executable: a.executable, cliEnvironment: environment),
              let homePath = environment["HOME"], let pid = s.owner?.pid, let image = Proc.image(of: pid) else { return nil }
        let home = URL(fileURLWithPath: homePath, isDirectory: true)
        guard Finder.fixedPlaces(home: home).contains(a.executable), Finder.pathProblem(a.executable, home: home) == nil,
              let hash = UpdateIdentity.cdhash(URL(fileURLWithPath: a.executable)),
              Spawn.cdhash(of: image, runningFile: a.executable) == hash,
              let reply = Spawn.captureChecked(executable: call.executable, arguments: call.arguments,
                  environment: call.environment, input: nil, limit: call.limit, maxBytes: call.maxBytes,
                  check: { Spawn.cdhash(of: $0, runningFile: call.executable) == hash }),
              reply.status == 0, let list = AssistantDisplayRoster(line: reply.output, expectedCDHash: hash)
        else { return nil }
        return (list.revision, Dictionary(uniqueKeysWithValues: list.members.map { ($0.id, $0.generation) }))
    }

    typealias Evidence = AssistantDisplayRoster.Evidence
    final class Generation: Sendable {}

    /// Supply an independent, atomic in-memory observation, readable immediately
    /// on any queue. Keep one generation per continuous adoption. On any loss,
    /// synchronously revoke the publication and never reuse that generation,
    /// even if identical facts return. The caller owns the source.
    protocol Source: AnyObject, Sendable {
        func current() -> (generation: Generation, evidence: Evidence)?
    }

    enum Command: Sendable { case discover, roster }

    struct Call: Sendable {
        let executable: String
        let environment: [String: String]
        let arguments: [String]
        let input: Data? = nil
        let limit: Double
        let maxBytes: Int

        init?(executable: String, cliEnvironment env: [String: String], command: Command = .roster) {
            func absolute(_ path: String) -> Bool {
                path.hasPrefix("/") && !path.utf8.contains(0) &&
                    !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
            }
            guard absolute(executable), !executable.hasSuffix("/"),
                  let home = env["HOME"], absolute(home),
                  let tmp = env["TMPDIR"], absolute(tmp),
                  let user = env["USER"], let login = env["LOGNAME"], user.utf8.elementsEqual(login.utf8),
                  env["LANG"] == "en_US.UTF-8", env["BRIGLIA_HOST"] == Flavor.hostContract,
                  env["PATH"] == ToolFolders.systemFolders.joined(separator: ":"),
                  env.keys.allSatisfy({ $0.utf8.allSatisfy { $0 < 128 } }),
                  env.values.allSatisfy({ !$0.isEmpty && !$0.utf8.contains(0) }) else { return nil }
            // Empty in a release build.
            let roots = Flavor.privateRoots(home: URL(fileURLWithPath: home, isDirectory: true))
            guard roots.allSatisfy({ env[$0.key]?.utf8.elementsEqual($0.value.utf8) == true }) else { return nil }
            let keys: Set<String> = ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "PATH", "BRIGLIA_HOST"]
            guard Set(env.keys) == keys.union(roots.keys) else { return nil }
            self.executable = executable
            environment = env
            switch command {
            case .discover:
                arguments = ["setup-api", "discover"]
                limit = 10
                maxBytes = AssistantDisplayDiscovery.maxBytes
            case .roster:
                arguments = AssistantDisplayRoster.arguments
                limit = 15
                maxBytes = AssistantDisplayRoster.maxBytes
            }
        }
    }

    typealias Installed = @Sendable (Call) -> String?
    typealias Capture = @Sendable (Call, @Sendable (String?) -> Bool) -> (status: Int32, output: Data)?

    let generation: Generation
    private weak var source: (any Source)?
    private let environment: [String: String]
    private let installed: Installed
    private let capture: Capture

    init(cliEnvironment: [String: String], source: any Source, generation: Generation,
         installed: @escaping Installed = { call in
             guard let home = call.environment["HOME"],
                   Finder.pathProblem(call.executable, home: URL(fileURLWithPath: home, isDirectory: true)) == nil
             else { return nil }
             return UpdateIdentity.cdhash(URL(fileURLWithPath: call.executable, isDirectory: false))
         }, capture: @escaping Capture = { call, admit in
             Spawn.captureChecked(executable: call.executable, arguments: call.arguments,
                                  environment: call.environment, input: call.input,
                                  limit: call.limit, maxBytes: call.maxBytes) { image in
                 admit(Spawn.cdhash(of: image, runningFile: call.executable))
             }
         }) {
        environment = cliEnvironment
        self.source = source
        self.generation = generation
        self.installed = installed
        self.capture = capture
    }

    private func current(_ pin: Evidence) -> Evidence? {
        guard let live = source?.current(), live.generation === generation,
              live.evidence.matches(pin) else { return nil }
        return live.evidence
    }

    @MainActor
    var canPublish: Bool { source != nil && !Task.isCancelled }

    @MainActor
    func read(binding: AssistantDisplayRoster.Binding, active: @escaping @Sendable () -> Bool,
              finish: AssistantDisplayRoster.Completion) async -> Bool {
        let result = await checked(.roster, pin: binding.pin, active: active) { $0 }
        return finish(result?.value, result?.evidence)
    }

    @MainActor
    func discover(pin: Evidence, active: @escaping @Sendable () -> Bool) async -> AssistantDisplayDiscovery? {
        let result = await checked(.discover, pin: pin, active: active) { capture in
            AssistantDisplayDiscovery(output: capture.output, status: capture.status,
                                      expectedCDHash: capture.processCDHash, dataRoot: pin.adoption.dataRoot)
        }
        return result?.value
    }

    @MainActor
    private func checked<Value: Sendable>(_ command: Command, pin: Evidence, active: @escaping @Sendable () -> Bool,
                                          decode: @escaping @Sendable (AssistantDisplayRoster.Capture) -> Value?)
        async -> (value: Value, evidence: Evidence)? {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let result: Value? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = run(command, pin: pin) { active() && !cancelled.withLock { $0 } }
                    continuation.resume(returning: result.flatMap(decode))
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        guard let result, !Task.isCancelled, active(), let evidence = current(pin),
              canPublish, active() else { return nil }
        return (result, evidence)
    }

    private enum Proof: Sendable {
        case waiting, checking, accepted(String), rejected
    }

    private func run(_ command: Command, pin: Evidence,
                     active: @escaping @Sendable () -> Bool) -> AssistantDisplayRoster.Capture? {
        guard active(), AssistantDisplayRoster.validPin(pin.installedCDHash),
              let call = Call(executable: pin.adoption.executable, cliEnvironment: environment, command: command)
        else { return nil }
        let code = CodePin.require(pin.installedCDHash, checkResponder: true)
        @Sendable func valid() -> Bool {
            active() && code.admits(installed(call)) && active() && current(pin) != nil && active()
        }
        guard valid() else { return nil }
        let proof = OSAllocatedUnfairLock(initialState: Proof.waiting)
        let reply = capture(call) { hash in
            // A second callback poisons the entire attempt, including while
            // the first is checking independent evidence outside the lock.
            guard proof.withLock({ state in
                guard case .waiting = state else {
                    state = .rejected
                    return false
                }
                state = .checking
                return true
            }), let hash, code.admits(hash) else { return false }
            guard valid() else {
                proof.withLock { $0 = .rejected }
                return false
            }
            return proof.withLock { state in
                guard case .checking = state, active() else { return false }
                state = .accepted(hash)
                return true
            }
        }
        // A launch, image or command failure must not mask an installation
        // change. Never retry a rejected check or accept an unproven reply.
        let outcome = proof.withLock { $0 }
        if case .rejected = outcome { return nil }
        guard valid(), case let .accepted(hash) = outcome,
              let reply, reply.status == 0, reply.output.count <= call.maxBytes else { return nil }
        return .init(executable: call.executable, processCDHash: hash, profileID: "default",
                     arguments: call.arguments, input: call.input, status: reply.status, output: reply.output)
    }
}
