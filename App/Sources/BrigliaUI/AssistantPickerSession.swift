import Combine
import Foundation

/// One grid panel. The owner supplies local evidence independently of the
/// picker reply and calls revalidate() whenever that evidence changes.
@MainActor
public final class AssistantPickerSession: ObservableObject {
    public typealias Binding = AssistantPickerSnapshot.Binding
    public typealias Read = @Sendable (Binding) async throws -> Data
    public typealias HostQuery = AssistantPickerSnapshot.HostQuery
    public typealias Hosts = AssistantPickerSnapshot.Hosts
    public typealias HostRead = @Sendable (HostQuery) async throws -> Data

    public struct Context: Sendable {
        public let grid: AssistantGridSnapshot
        public let binding: Binding
        public let supportsPickerV2: Bool
        public let admitted: Bool

        public init(grid: AssistantGridSnapshot, binding: Binding, supportsPickerV2: Bool, admitted: Bool) {
            self.grid = grid
            self.binding = binding
            self.supportsPickerV2 = supportsPickerV2
            self.admitted = admitted
        }

        fileprivate func allows(_ action: AssistantGridAction) -> Bool {
            guard case .provider(let target) = action, supportsPickerV2, admitted,
                  grid.rows.count > 1, grid.allows(action),
                  Self.matches(binding.target, target),
                  grid.rows.allSatisfy({ $0.id.installationID.utf8.elementsEqual(target.installationID.utf8) })
            else { return false }
            return grid.rows.contains { $0.canChooseProvider && Self.matches($0.id, target) }
        }

        // Grid equality alone allows canonically equivalent Unicode strings.
        private static func matches(_ lhs: AssistantTarget, _ rhs: AssistantTarget) -> Bool {
            lhs.installationID.utf8.elementsEqual(rhs.installationID.utf8) &&
                lhs.profileID.utf8.elementsEqual(rhs.profileID.utf8) &&
                lhs.generation.utf8.elementsEqual(rhs.generation.utf8)
        }
    }

    /// Capture this with the displayed refresh control. Even another read
    /// of the same binding gets a distinct identity.
    public final class Request: Sendable {
        public let binding: Binding
        fileprivate let action: AssistantGridAction

        fileprivate init(_ action: AssistantGridAction, binding: Binding) {
            self.action = action
            self.binding = binding
        }
    }

    public enum State {
        case closed, unavailable
        case loading(Request), failed(Request)
        case ready(Request, AssistantPickerSnapshot)

        public var request: Request? {
            switch self {
            case .closed, .unavailable: return nil
            case .loading(let request), .failed(let request), .ready(let request, _): return request
            }
        }

        public var snapshot: AssistantPickerSnapshot? {
            guard case .ready(_, let snapshot) = self else { return nil }
            return snapshot
        }
    }

    public enum HostState: Sendable {
        case idle
        case loading(HostQuery), failed(HostQuery)
        /// Includes wire failures. An empty success still has model metadata.
        case received(Hosts)
    }

    // Equal queries can belong to distinct attempts, even on one ready menu.
    final class HostAttempt: Sendable {}

    @Published public private(set) var state: State = .closed
    @Published public private(set) var hostState: HostState = .idle
    private let localExtra: Binding?
    private let current: @MainActor (AssistantTarget) -> Context?
    private let read: Read
    private var task: Task<Void, Never>?
    private(set) var hostAttempt = HostAttempt()
    private var hostTask: Task<Void, Never>?
    let choiceSubmission = ChoiceSubmission()

    /// current is a synchronous lookup in the latest local roster and
    /// authority. read must address only the supplied binding.
    public init(current: @escaping @MainActor (AssistantTarget) -> Context?, read: @escaping Read) {
        localExtra = nil
        self.current = current
        self.read = read
    }

    /// Keep a local session pinned to one extra. The ordinary grid and
    /// setup transports remain keyed even with a matching supplied context.
    init?(localExtra: Binding, current: @escaping @MainActor (AssistantTarget) -> Context?, read: @escaping Read) {
        guard localExtra.isLocalExtra else { return nil }
        self.localExtra = localExtra
        self.current = current
        self.read = read
    }

    deinit {
        task?.cancel()
        hostTask?.cancel()
    }

    private func acceptsScope(_ binding: Binding) -> Bool {
        if let localExtra { return binding == localExtra }
        return !binding.isLocalExtra
    }

    @discardableResult
    public func open(_ action: AssistantGridAction, shown: Context) -> Task<Void, Never>? {
        guard shown.allows(action), shown.binding.validIdentity, acceptsScope(shown.binding) else {
            invalidate()
            return nil
        }
        return start(Request(action, binding: shown.binding))
    }

    @discardableResult
    public func refresh(_ displayed: Request) -> Task<Void, Never>? {
        guard state.request === displayed else { return nil }
        return start(Request(displayed.action, binding: displayed.binding))
    }

    public func revalidate() {
        if let request = state.request { _ = validatedBinding(for: request) }
    }

    public func invalidate() {
        task?.cancel()
        task = nil
        resetHosts()
        state = .unavailable
    }

    public func dismiss() {
        task?.cancel()
        task = nil
        resetHosts()
        state = .closed
    }

    private func validatedBinding(for request: Request, attempt: HostAttempt? = nil) -> Binding? {
        guard state.request === request else { return nil }
        if let attempt, attempt !== hostAttempt { return nil }
        let context = current(request.binding.target)
        // A local lookup can itself cause a new selection or dismissal.
        guard state.request === request else { return nil }
        if let attempt, attempt !== hostAttempt { return nil }
        guard let context, context.binding == request.binding, context.allows(request.action) else {
            invalidate()
            return nil
        }
        return context.binding
    }

    private func start(_ request: Request) -> Task<Void, Never>? {
        guard !Task.isCancelled else { return nil }
        task?.cancel()
        task = nil
        resetHosts()
        state = .loading(request)
        guard validatedBinding(for: request) != nil else { return nil }
        let work = Task { [weak self, read] in
            // Recheck after the scheduling gap. Never hold the panel over
            // a suspension, even if the reader ignores cancellation.
            guard self?.validatedBinding(for: request) != nil else { return }
            let snapshot = await Self.fetch(request, read: read) { [weak self] in
                self?.validatedBinding(for: request)
            }
            guard let self, self.validatedBinding(for: request) != nil else { return }
            self.task = nil
            if Task.isCancelled {
                self.state = .unavailable
            } else if let snapshot {
                self.state = .ready(request, snapshot)
            } else {
                self.state = .failed(request)
            }
        }
        task = work
        return work
    }

    private nonisolated static func fetch(_ request: Request, read: Read,
                                           current: @MainActor @Sendable () -> Binding?) async -> AssistantPickerSnapshot? {
        guard !Task.isCancelled, let data = try? await read(request.binding),
              !Task.isCancelled, let binding = await current() else { return nil }
        return AssistantPickerSnapshot(data, captured: request.binding, current: binding)
    }

    /// Supply the displayed request and the proposed OpenRouter model on every edit.
    /// An invalid proposal also retires the previous listing.
    @discardableResult
    public func loadHosts(_ displayed: Request, proposedModel: String,
                          read: @escaping HostRead) -> Task<Void, Never>? {
        guard state.request === displayed, let snapshot = state.snapshot, !Task.isCancelled,
              validatedBinding(for: displayed, attempt: hostAttempt) != nil else { return nil }
        guard let query = snapshot.hostQuery(model: proposedModel) else {
            resetHosts()
            return nil
        }
        cancelHostRead()
        let attempt = hostAttempt
        let work = Task<Void, Never> { [weak self] in
            let data: Data? = await withTaskCancellationHandler {
                guard self?.validatedBinding(for: displayed, attempt: attempt) != nil,
                      !Task.isCancelled else { return nil }
                return try? await read(query)
            } onCancel: { [weak self] in
                // A suspended reader may ignore cancellation indefinitely.
                Task { @MainActor [weak self] in
                    self?.finishHosts(nil, for: displayed, attempt: attempt, query: query)
                }
            }
            self?.finishHosts(data, for: displayed, attempt: attempt, query: query)
        }
        hostTask = work
        hostState = .loading(query)
        return work
    }

    /// Call when leaving OpenRouter or removing the proposal.
    public func clearHosts(_ displayed: Request) {
        guard state.request === displayed, state.snapshot != nil else { return }
        resetHosts()
    }

    /// Local menu validation only. Never accept a listing supplied by another panel.
    public func accepts(_ choice: AssistantPickerSnapshot.Selection, for displayed: Request) -> Bool {
        guard state.request === displayed, let snapshot = state.snapshot,
              validatedBinding(for: displayed, attempt: hostAttempt) != nil else { return false }
        switch hostState {
        case .idle: return snapshot.accepts(choice)
        case .received(let listing): return snapshot.accepts(choice, listing: listing)
        case .loading, .failed: return false
        }
    }

    private func cancelHostRead() {
        hostAttempt = HostAttempt()
        hostTask?.cancel()
        hostTask = nil
    }

    private func resetHosts() {
        cancelHostRead()
        if case .idle = hostState { return }
        hostState = .idle
    }

    private func finishHosts(_ data: Data?, for displayed: Request, attempt: HostAttempt, query: HostQuery) {
        guard case .loading(let proposal) = hostState,
              let binding = validatedBinding(for: displayed, attempt: attempt),
              let snapshot = state.snapshot else { return }
        hostTask = nil
        if let data, let listing = snapshot.hosts(data, for: query, current: binding, proposedModel: proposal.model),
           !Task.isCancelled {
            hostState = .received(listing)
        } else {
            hostState = .failed(query)
        }
    }
}
