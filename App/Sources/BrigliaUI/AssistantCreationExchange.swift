import Foundation
import HostKit

/// One sheet and one authenticated local caller. The owner must retain the
/// draft and exchange through delivery, return fresh independent evidence
/// synchronously, and invalidate on disconnect, replacement or dismissal.
/// Even a failed attachment consumes the draft's single exchange slot.
/// An identical reconnect needs a new session and a new sheet.
@MainActor
final class AssistantCreationExchange {
    typealias Draft = AssistantCreationDraft
    typealias Proposal = AssistantCreationProposal
    typealias Current = @MainActor () -> Grant?

    /// The bridge must authenticate the destination and caller again, check
    /// admission through commit and disclosure, and serialize creation with
    /// changes to the main AI. In particular, inheritance has no wire basis.
    /// Only request.input is the inner message. All other context stays local.
    typealias Transport = @MainActor @Sendable (Request, Session) async throws -> Data

    final class Session: Sendable {
        let callerID: String
        let primary: AssistantPickerSnapshot.Binding

        init(callerID: String, primary: AssistantPickerSnapshot.Binding) {
            self.callerID = callerID
            self.primary = primary
        }
    }

    struct Grant {
        let session: Session
        let input: Draft.Input
        let admitted: Bool
        let supportsComputerV1: Bool
        let supportsPickerV2: Bool
    }

    enum Failure: String, Error, Sendable {
        case stale, conflict, unavailable, invalid, busy, revoked, failed, expired, full
        case nameTaken = "name_taken"
        case characterTaken = "character_taken"
        case stopFailed = "stop_failed"
        case updateHost = "update_host"
        case phoneReset = "phone_reset"

        init(_ failure: AssistantCreationHost.DeletionFailure) { self = Self(rawValue: failure.rawValue) ?? .failed }
    }

    /// Nothing left this Mac. The same form can send again.
    struct NotSent: Error {}

    enum Outcome: Equatable, Sendable {
        case applied(id: String, generation: String, revision: Int)
        case rejected(Failure)
        case unconfirmed
    }

    enum State: Equatable {
        case ready, invalidated
        case submitting(UUID)
        case finished(UUID, Outcome)
    }

    private weak var draft: Draft?
    private let session: Session
    private let current: Current
    private let transport: Transport
    private var checking = false
    private var task: Task<Void, Never>?
    private(set) var state = State.ready
    // Keep the exact operation after dispatch, including on loss of the reply.
    // Reconciliation requires separate authorization. There is no retry here.
    private(set) var operation: Request?

    init?(draft: Draft, session: Session, current: @escaping Current, transport: @escaping Transport) {
        self.draft = draft
        self.session = session
        self.current = current
        self.transport = transport
        guard draft.attach(self), authorized(nil) else { return nil }
    }

    private var active: Bool {
        switch state {
        case .ready, .submitting: return true
        case .invalidated, .finished: return false
        }
    }

    private func authorized(_ proposal: Proposal?) -> Bool {
        guard active, !checking, !Task.isCancelled, let draft else { return false }
        checking = true
        defer { checking = false }
        guard let grant = current(), grant.session === session, !session.callerID.isEmpty,
              grant.admitted, grant.supportsComputerV1, grant.supportsPickerV2,
              grant.input.picker.binding == session.primary,
              draft.input.matches(grant.input), draft.permits(self, proposal: proposal),
              active, !Task.isCancelled else { return false }
        return true
    }

    func revalidate() {
        guard active, !checking else { return }
        if !authorized(nil) { invalidate() }
    }

    func invalidate() {
        guard active else { return }
        if let operation {
            state = .finished(operation.operationID, .unconfirmed)
        } else {
            state = .invalidated
        }
        task?.cancel()
        task = nil
    }

    /// The independent owner can accept the handoff synchronously. Reserve
    /// the slot before any lookup and repeat admission after the scheduling gap.
    @discardableResult
    func submit(_ proposal: Proposal, operationID: UUID = UUID()) -> Task<Void, Never>? {
        guard state == .ready, !checking else { return nil }
        state = .submitting(operationID)
        guard authorized(proposal), let draft,
              let request = Request(proposal, captured: draft.input, operationID: operationID) else {
            invalidate()
            return nil
        }

        let roster = draft.input.grid
        let work = Task { @MainActor [weak self, transport, session] in
            guard self?.authorized(proposal) == true, self?.draft != nil else {
                self?.invalidate()
                return
            }
            self?.operation = request
            var data: Data?
            var refusal: Failure?
            do { data = try await transport(request, session) } catch is NotSent {
                self?.takeBack(operationID)
                return
            } catch { refusal = error as? Failure }
            guard let self, self.authorized(proposal) else {
                self?.invalidate()
                return
            }
            let outcome = refusal.map(Outcome.rejected) ?? data.map { request.decode($0, binding: session.primary, roster: roster) }
            self.state = .finished(operationID, Task.isCancelled ? .unconfirmed : outcome ?? .unconfirmed)
            self.task = nil
        }
        task = work
        return work
    }

    private func takeBack(_ id: UUID) {
        guard state == .submitting(id) else { return }
        operation = nil
        guard authorized(nil), let draft else { return invalidate() }
        task = nil
        state = .ready
        if !draft.takeBack(self) { invalidate() }
    }

    struct Request: Equatable, Sendable {
        let operationID: UUID
        let input: Data
        let revision: Int
        let basis: String
        let effectiveMain: AssistantPickerSnapshot.Selection

        static let maximumBytes = 4_096

        fileprivate init?(_ proposal: Proposal, captured: Draft.Input, operationID: UUID) {
            let binding = captured.picker.binding
            let target = binding.target
            guard target.profileID == "default", binding.assistantKey == binding.computerKey,
                  binding == proposal.binding, captured.rosterRevision == proposal.rosterRevision,
                  (1..<9_007_199_254_740_991).contains(captured.rosterRevision),
                  captured.picker.basis == proposal.basis, let main = captured.picker.current,
                  main == proposal.effectiveMain else { return nil }

            // Match the compact member order of AssistantOperation.json. Encode
            // complete strings, including quotes, without altering Unicode bytes.
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            func quoted(_ value: String) throws -> String {
                String(decoding: try encoder.encode(value), as: UTF8.self)
            }
            do {
                let key = try quoted(binding.computerKey)
                let row = #"{"id":"default","generation":\#(try quoted(target.generation)),"key":\#(key)}"#
                var text = #"{"v":1,"action":"create","op_id":"\#(operationID.uuidString)","computer":\#(key),"target":\#(row)"#
                text += #","revision":\#(proposal.rosterRevision),"name":\#(try quoted(proposal.name))"#
                text += #","character":\#(try quoted(proposal.character.rawValue))"#
                switch proposal.ai {
                case .sameAsMain: break
                case .different(let choice):
                    let host: String?
                    switch choice.host {
                    case .automatic: host = "automatic"
                    case .preset: host = "default"
                    case .remembered: host = "remembered"
                    case .company(let slug): host = slug
                    case nil: host = nil
                    }
                    guard (choice.provider == "openrouter") == (host != nil) else { return nil }
                    text += #","choice":{"basis":\#(try quoted(proposal.basis)),"selection":{"provider":\#(try quoted(choice.provider))"#
                    text += #","model":\#(try quoted(choice.model)),"effort":\#(try quoted(choice.effort))"#
                    if let host { text += #","host":\#(try quoted(host))"# }
                    text += "}}"
                }
                text += "}"
                guard text.utf8.count <= Self.maximumBytes else { return nil }
                input = Data(text.utf8)
            } catch { return nil }
            self.operationID = operationID
            revision = captured.rosterRevision
            basis = captured.picker.basis
            effectiveMain = main
        }
    }
}

extension AssistantCreationExchange.Request {
    fileprivate func decode(_ data: Data, binding: AssistantPickerSnapshot.Binding,
                            roster: AssistantGridSnapshot) -> AssistantCreationExchange.Outcome {
        guard data.count <= Self.maximumBytes, AssistantPickerSnapshot.compact(data),
              let root = JSONShape.hostObject(data), OwnerActivity.count(root["v"]) == 1,
              JSONValue.string(root["action"]) == "create",
              JSONValue.string(root["op_id"]) == operationID.uuidString,
              JSONValue.string(root["computer"]) == binding.computerKey,
              let code = JSONValue.string(root["code"]),
              let target = JSONValue.dictionary(root["target"]),
              let id = JSONValue.string(target["id"]),
              let generation = JSONValue.string(target["generation"]) else { return .unconfirmed }

        if code == "applied" {
            guard OwnerActivity.count(root["revision"]) == revision + 1,
                  JSONValue.matches(id, "^[a-z0-9][a-z0-9-]{0,23}$"),
                  !["default", "all", "shared", "profiles"].contains(id),
                  generation.utf8.count == 36, UUID(uuidString: generation)?.uuidString.lowercased() == generation,
                  !roster.rows.contains(where: {
                      $0.id.profileID == id || $0.id.generation.lowercased() == generation
                  }) else { return .unconfirmed }
            return .applied(id: id, generation: generation, revision: revision + 1)
        }

        guard root["revision"] == nil, id == binding.target.profileID,
              generation == binding.target.generation, JSONValue.string(target["key"]) == binding.assistantKey,
              let failure = AssistantCreationExchange.Failure(rawValue: code),
              // These don't rule out that the assistant was created.
              failure != .unavailable, failure != .expired else { return .unconfirmed }
        return .rejected(failure)
    }
}
