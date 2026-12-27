import Combine
import Foundation

/// Retain one panel for the entire presentation.
/// Never share or reuse a registration, even after an identical reconnect.
/// Keep current a pure, synchronous lookup and capture the owner weakly in
/// every closure, including the picker. Revalidate on every input change.
/// On loss of admission, replacement or disconnect, retire the lifetime
/// synchronously on the originating queue and invalidate the panel on main.
///
/// Follow-ups identify the original Session by identity. Independently
/// authorize every refresh or reconciliation, even after dismissal. Never
/// publish the request, log it, replay it here or update a replacement sheet.
@MainActor
final class AssistantCreationPanel: ObservableObject {
    typealias Draft = AssistantCreationDraft
    typealias Exchange = AssistantCreationExchange
    typealias Executor = AssistantCreationExecutor
    typealias FollowUp = @MainActor @Sendable (Exchange.Session, Exchange.Request) -> Void

    enum Phase: Equatable, Sendable {
        case editing, submitting, unavailable, applied, refused(Exchange.Failure), unconfirmed, closed

        var active: Bool { self == .editing || self == .submitting }
    }

    let draft: Draft
    let presentPicker: Draft.PresentPicker
    private(set) var phase = Phase.editing
    /// Create found no fresh status. Nothing was sent and the form stays.
    private(set) var waiting = false
    /// The new assistant, once the computer has confirmed it.
    private(set) var created: (profile: String, generation: String)?
    private var keeps = true
    /// Nothing is kept after Cancel, or once the assistant may exist.
    var typed: AssistantTyped? { keeps && phase != .submitting ? draft.typed : nil }
    private let lifetime: Executor.Lifetime
    private let exchange: Exchange
    private let lookup: Exchange.Current
    private let onRefresh: FollowUp
    private let onReconcile: FollowUp
    private var observation: AnyCancellable?
    private var gridDismissal: (@MainActor (AssistantCreationPanel) -> Void)?
    private var creating = false
    private var notifying = false
    @Published private var notificationToggle = false

    convenience init?(local: AssistantLocalCreation.Prepared, presentPicker: @escaping Draft.PresentPicker,
                      onRefresh: @escaping FollowUp, onReconcile: @escaping FollowUp) {
        self.init(input: local.input, lifetime: local.lifetime, current: local.current, transport: local.transport,
                  presentPicker: presentPicker, onRefresh: onRefresh, onReconcile: onReconcile)
    }

    init?(input: Draft.Input, lifetime: Executor.Lifetime, current: @escaping Exchange.Current,
          transport: @escaping Exchange.Transport, presentPicker: @escaping Draft.PresentPicker,
          onRefresh: @escaping FollowUp, onReconcile: @escaping FollowUp) {
        // A failed observation is permanent, including one made by a draft
        // edit or a picker return between the owner's change notifications.
        var reading = false
        let lookup: Exchange.Current = {
            guard !reading, !lifetime.isRetired, !Task.isCancelled else {
                lifetime.retire()
                return nil
            }
            reading = true
            defer { reading = false }
            guard let grant = current(), grant.session === lifetime.session,
                  grant.admitted, grant.supportsComputerV1, grant.supportsPickerV2,
                  grant.input.picker.binding == lifetime.session.primary,
                  input.matches(grant.input), !lifetime.isRetired, !Task.isCancelled else {
                lifetime.retire()
                return nil
            }
            return grant
        }
        guard let draft = Draft(input, current: { lookup()?.input }),
              let exchange = Exchange(draft: draft, session: lifetime.session,
                                      current: lookup, transport: transport) else {
            lifetime.retire()
            return nil
        }
        self.draft = draft
        self.exchange = exchange
        self.lifetime = lifetime
        self.lookup = lookup
        self.presentPicker = presentPicker
        self.onRefresh = onRefresh
        self.onReconcile = onReconcile
        observation = draft.objectWillChange.sink { [weak self] _ in
            guard let self, self.draft.state == .invalidated || self.draft.state == .cancelled else { return }
            self.invalidate()
        }
    }

    deinit {
        lifetime.retire()
        guard phase.active else { return }
        // Backstop for an owner dropped without an explicit dismissal.
        let retire: @MainActor @Sendable () -> Void = { [draft, exchange, lifetime, onReconcile] in
            exchange.invalidate()
            draft.cancel()
            if let operation = exchange.operation { onReconcile(lifetime.session, operation) }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { retire() }
        } else {
            Task { @MainActor in retire() }
        }
    }

    func revalidate() {
        guard phase.active else { return }
        if lookup() == nil { invalidate() }
    }

    /// Transfer one fresh presentation. Expose only the lifetime for
    /// synchronous revocation.
    func attachToGrid(onDismiss: @escaping @MainActor (AssistantCreationPanel) -> Void) -> Executor.Lifetime? {
        guard gridDismissal == nil else { return nil }
        guard phase == .editing, draft.state == .editing, !creating, !lifetime.isRetired else {
            close()
            return nil
        }
        gridDismissal = onDismiss
        return lifetime
    }

    func invalidate() {
        guard phase.active else { return }
        finish(exchange.operation == nil ? .unavailable : .unconfirmed)
    }

    @discardableResult
    func close() -> Bool {
        guard phase != .closed else { return false }
        finish(.closed)
        return true
    }

    @discardableResult
    func create(from shown: Draft.Display) -> Task<Void, Never>? {
        guard phase == .editing, !creating, draft.display === shown, draft.canCreate else { return nil }
        creating = true
        defer { creating = false }
        var submission: Task<Void, Never>?
        draft.create(from: shown) { proposal in
            submission = exchange.submit(proposal)
        }
        // A busy draft can decline a reentrant edit. Only a genuine handoff
        // consumes this presentation. An observer may already have closed it.
        guard phase == .editing, draft.state == .handedOff else { return nil }
        guard let submission, case .submitting(let id) = exchange.state else {
            invalidate()
            return nil
        }
        phase = .submitting
        waiting = false
        notify()
        revalidate()
        return Task { @MainActor [weak self] in
            await withTaskCancellationHandler {
                await submission.value
            } onCancel: {
                submission.cancel()
            }
            self?.complete(id)
        }
    }

    private func complete(_ id: UUID) {
        guard phase == .submitting else { return }
        if exchange.state == .ready, lookup() != nil {
            waiting = true
            phase = .editing
            return notify()
        }
        guard case .finished(id, let outcome) = exchange.state,
              exchange.operation?.operationID == id, lookup() != nil else {
            invalidate()
            return
        }
        guard phase == .submitting else { return }
        switch outcome {
        case .applied(let profile, let generation, _):
            created = (profile, generation)
            finish(.applied)
        case .rejected(let failure): finish(.refused(failure))
        case .unconfirmed: finish(.unconfirmed)
        }
    }

    private func finish(_ next: Phase) {
        let active = phase.active
        if next == .applied || next == .unconfirmed || (next == .closed && phase == .editing) { keeps = false }
        phase = next
        lifetime.retire()
        exchange.invalidate()
        draft.cancel()
        if active, let operation = exchange.operation {
            switch next {
            case .applied, .refused: onRefresh(lifetime.session, operation)
            default: onReconcile(lifetime.session, operation)
            }
        }
        notify()
    }

    // Reserve the transition before calling synchronous observers. A nested
    // close takes effect immediately without recursively publishing changes.
    private func notify() {
        guard !notifying else { return }
        notifying = true
        notificationToggle.toggle()
        notifying = false
        // A synchronous observer can close during the notification above.
        // Keep receipts and ambiguous outcomes visible until explicit close.
        if phase == .closed || phase == .unavailable { gridDismissal?(self) }
    }
}
