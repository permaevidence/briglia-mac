import Combine
import Foundation
import HostKit

/// One local pick. The transport must independently verify the original
/// binding and live caller grant at the destination, including after any
/// suspension and before disclosure. It must never retry a lost submission.
struct AssistantPickerChoice: Sendable {
    typealias Binding = AssistantPickerSnapshot.Binding
    typealias Transport = @MainActor @Sendable (_ request: Request, _ captured: Binding) async throws -> Data
    private static let maximumBytes = 4_096
    fileprivate let transport: Transport

    init(transport: @escaping Transport) {
        self.transport = transport
    }

    enum Code: String, Sendable {
        case applied, pending, stale, conflict, unavailable, invalid, busy, revoked, failed, expired
        case nameTaken = "name_taken"
        case characterTaken = "character_taken"
        case stopFailed = "stop_failed"
        case updateHost = "update_host"
        case full
    }

    /// Nothing was changed: it never left, or Briglia refused it before
    /// starting. The same choice can be applied again.
    enum Refusal: Error, Sendable {
        case notAnswering, busy, phoneReset

        init?(_ failure: AssistantCreationHost.DeletionFailure?) {
            switch failure {
            case .busy?: self = .busy
            case .phoneReset?: self = .phoneReset
            default: return nil
            }
        }

        func text(_ l: L) -> String {
            switch self {
            case .notAnswering: return l.notAnswering
            case .busy: return l.computerBusy
            case .phoneReset: return l.phoneReset
            }
        }
    }

    enum Outcome: Equatable, Sendable {
        case receipt(Code)
        /// Looked up afterwards: the pick had no effect.
        case notChanged
        /// The owner may already have admitted, staged or applied this pick.
        case unknown

        /// Briglia decides these codes before it writes anything.
        var changedNothing: Bool {
            [.notChanged, .receipt(.stale), .receipt(.conflict), .receipt(.invalid), .receipt(.busy), .receipt(.revoked)].contains(self)
        }
        /// Says what became of the pick. Everything else has to be looked up.
        var clear: Bool { changedNothing || self == .receipt(.applied) || self == .receipt(.pending) }
    }

    /// There was no clear answer, but the AI page says what became of the pick.
    struct LookedUp: Error, Sendable { let outcome: Outcome }

    struct Request: Equatable, Sendable {
        let operationID: UUID
        let profileArguments: [String]
        let input: Data

        // Only constructed after session admission against the exact menu.
        // The snapshot and listing restrict all values to wire tokens except
        // the printable ASCII model, which may contain quotes and backslashes.
        fileprivate init?(_ snapshot: AssistantPickerSnapshot, selection: AssistantPickerSnapshot.Selection,
                          operationID: UUID) {
            let binding = snapshot.binding
            let target = binding.target
            let host: String?
            switch selection.host {
            case .automatic: host = "automatic"
            case .preset: host = "default"
            case .remembered: host = "remembered"
            case .company(let slug): host = slug
            case nil: host = nil
            }
            guard (selection.provider == "openrouter") == (host != nil) else { return nil }
            let model = selection.model.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let suffix = host.map { #","host":"\#($0)""# } ?? ""
            let row = binding.wireTarget
            let fields = #"{"provider":"\#(selection.provider)","model":"\#(model)","effort":"\#(selection.effort)"\#(suffix)}"#
            let choice = #"{"basis":"\#(snapshot.basis)","selection":\#(fields)}"#
            let json = #"{"v":2,"action":"pick","op_id":"\#(operationID.uuidString)","computer":"\#(binding.computerKey)","target":\#(row),"choice":\#(choice)}"#
            let bytes = Data(json.utf8)
            guard bytes.count <= AssistantPickerChoice.maximumBytes,
                  bytes.allSatisfy({ $0 > 0x20 && $0 < 0x7f }) else { return nil }
            input = bytes
            self.operationID = operationID
            profileArguments = target.profileID == "default" ? [] : ["--profile", target.profileID]
        }
    }

    static func decode(_ data: Data, binding: Binding, operationID: UUID) -> Outcome {
        func matches(_ value: Any?, _ expected: String) -> Bool {
            JSONValue.string(value)?.utf8.elementsEqual(expected.utf8) == true
        }
        guard data.count <= maximumBytes, AssistantPickerSnapshot.compact(data),
              let root = JSONValue.object(data), JSONValue.int(root["v"]) == 2,
              matches(root["action"], "pick"), matches(root["op_id"], operationID.uuidString),
              binding.matchesScope(root),
              let word = JSONValue.string(root["code"]), let code = Code(rawValue: word),
              word.utf8.elementsEqual(code.rawValue.utf8) else { return .unknown }
        return .receipt(code)
    }
}

extension AssistantPickerSession {
    /// Capture with Apply. Repeating the same model lookup also retires the control.
    struct ChoiceControl: Sendable {
        fileprivate let request: Request
        fileprivate let attempt: HostAttempt
        fileprivate let selection: AssistantPickerSnapshot.Selection
    }

    enum ChoiceState: Equatable, Sendable {
        case idle, busy
        case submitting(UUID)
        /// The displayed snapshot is historical. Only a new read can tell
        /// which choice is effective, even for an applied receipt.
        case requiresRefresh(UUID, AssistantPickerChoice.Outcome)
    }

    @MainActor
    final class ChoiceSubmission {
        // Keep the reservation through synchronous lookups and across panel
        // changes until the one transport call actually returns.
        fileprivate var busy = false
        fileprivate weak var consumed: Request?
        fileprivate var state: ChoiceState = .idle
    }

    var choiceState: ChoiceState {
        if let consumed = choiceSubmission.consumed, consumed === state.request {
            return choiceSubmission.state
        }
        return choiceSubmission.busy ? .busy : .idle
    }

    func choiceControl(for displayed: Request, selection: AssistantPickerSnapshot.Selection) -> ChoiceControl? {
        guard choiceState == .idle, case .ready(let request, let snapshot) = state,
              request === displayed, snapshot.pending == nil else { return nil }
        switch hostState {
        case .idle, .received: return ChoiceControl(request: request, attempt: hostAttempt, selection: selection)
        case .loading, .failed: return nil
        }
    }

    private func admits(_ control: ChoiceControl) -> Bool {
        // Check the current binding even if an edit also retired the listing
        // while the transport was suspended.
        accepts(control.selection, for: control.request) && control.attempt === hostAttempt
    }

    /// A fresh ID per tap, fixed before dispatch. No write path exists
    /// without an explicitly supplied local transport.
    @discardableResult
    func submit(_ control: ChoiceControl, using adapter: AssistantPickerChoice,
                operationID: UUID = UUID()) -> Task<Void, Never>? {
        let slot = choiceSubmission
        guard !Task.isCancelled, !slot.busy, choiceState == .idle else { return nil }
        slot.busy = true
        guard admits(control), let snapshot = state.snapshot, snapshot.pending == nil,
              let request = AssistantPickerChoice.Request(snapshot, selection: control.selection, operationID: operationID)
        else {
            slot.busy = false
            return nil
        }

        let displayed = control.request
        slot.consumed = displayed
        slot.state = .submitting(operationID)
        objectWillChange.send()
        return Task { @MainActor [weak self] in
            defer {
                slot.busy = false
                self?.objectWillChange.send()
            }
            // No actor hop between the final check and transport entry.
            guard self?.admits(control) == true, !Task.isCancelled else {
                slot.consumed = nil
                slot.state = .idle
                return
            }
            let binding = displayed.binding
            var outcome: AssistantPickerChoice.Outcome?
            do {
                let data = try await adapter.transport(request, binding)
                outcome = AssistantPickerChoice.decode(data, binding: binding, operationID: operationID)
            } catch is AssistantPickerChoice.Refusal {
                slot.consumed = nil
                slot.state = .idle
                return
            } catch let found as AssistantPickerChoice.LookedUp {
                outcome = found.outcome
            } catch {}
            guard let self else { return }
            let deliver = self.admits(control) && !Task.isCancelled
            guard self.state.request === displayed else { return }
            slot.state = .requiresRefresh(operationID, deliver ? (outcome ?? .unknown) : .unknown)
        }
    }
}
