import Combine

/// Observe alongside the session. Capture one Menu with the displayed controls,
/// including Apply. A new ready request needs a new draft.
@MainActor
final class AssistantPickerDraft: ObservableObject {
    typealias Picker = AssistantPickerSnapshot
    typealias Session = AssistantPickerSession

    enum Edit {
        case provider(String), model(String), effort(String), host(Picker.Host)
    }

    // Keep explicit choices across retries, even if a replacement listing
    // withdraws one. Only a new model starts with its returned defaults.
    fileprivate final class Proposal {
        let attempt: Session.HostAttempt
        let provider: Picker.Provider?
        let modelID: String?
        let effort: String?
        let host: Picker.Host?

        init(_ attempt: Session.HostAttempt, provider: Picker.Provider?, modelID: String?,
             effort: String?, host: Picker.Host?) {
            self.attempt = attempt
            self.provider = provider
            self.modelID = modelID
            self.effort = effort
            self.host = host
        }
    }

    struct Menu {
        fileprivate let proposal: Proposal
        var provider: Picker.Provider? { proposal.provider }
        var proposedModel: String? { proposal.modelID }
        let model: Picker.Model?
        let listing: Picker.Hosts?
        let loading: Bool
        let hosts: [Picker.Host]
        let effort: String?
        let host: Picker.Host?
        let choice: Picker.Selection?
        let canEdit: Bool
        let canApply: Bool
    }

    let request: Session.Request
    let picker: Picker
    private let session: Session
    @Published private var proposal: Proposal
    private var startingLookup = false

    init?(_ session: Session, for displayed: Session.Request) {
        guard case .ready(let request, let picker) = session.state, request === displayed,
              case .idle = session.hostState else { return nil }
        self.session = session
        self.request = request
        self.picker = picker
        proposal = Proposal(session.hostAttempt, provider: picker.active, modelID: picker.current?.model,
                            effort: picker.current?.effort, host: picker.current?.host)
    }

    /// The effective and pending choices stay in picker.current and picker.pending.
    /// Resolve only the local proposal against the session's current attempt.
    var menu: Menu? {
        guard session.state.request === request, session.hostAttempt === proposal.attempt else { return nil }
        var listing: Picker.Hosts?
        var model: Picker.Model?
        var loading = false
        switch session.hostState {
        case .idle:
            if let id = proposal.modelID {
                model = proposal.provider?.models.first { $0.id.utf8.elementsEqual(id.utf8) }
            }
        case .loading: loading = true
        case .failed: break
        case .received(let result):
            guard proposal.modelID?.utf8.elementsEqual(result.query.model.utf8) == true else { return nil }
            listing = result
            model = result.model
        }

        let hosts = hostOptions(model, listing: listing)
        let host = (proposal.host ?? model?.host).flatMap { value in hosts.first { $0 == value } }
        let effort = (proposal.effort ?? model?.defaultEffort).flatMap { level in
            model?.efforts.first { $0 == level }
        }
        var choice: Picker.Selection?
        if let provider = proposal.provider, let model, let effort {
            let candidate = Picker.Selection(provider: provider.id, model: model.id, effort: effort, host: host)
            if picker.accepts(candidate, listing: listing) { choice = candidate }
        }
        let editable = picker.pending == nil && session.choiceState == .idle
        return Menu(proposal: proposal, model: model, listing: listing, loading: loading,
                    hosts: hosts, effort: effort, host: host, choice: choice, canEdit: editable,
                    canApply: editable && choice != nil && choice != picker.current)
    }

    private func hostOptions(_ model: Picker.Model?, listing: Picker.Hosts?) -> [Picker.Host] {
        guard let model, let saved = model.host else { return [] }
        var options = [saved]
        for policy in [Picker.Host.automatic, .preset] where policy != saved {
            let candidate = Picker.Selection(provider: "openrouter", model: model.id,
                                             effort: model.defaultEffort, host: policy)
            if picker.accepts(candidate, listing: listing) { options.append(policy) }
        }
        for row in listing?.rows ?? [] where saved != .company(row.slug) {
            options.append(.company(row.slug))
        }
        return options
    }

    private func current(_ displayed: Menu) -> Bool {
        guard !Task.isCancelled, !startingLookup, displayed.canEdit, proposal === displayed.proposal,
              let menu, menu.canEdit else { return false }
        return displayed.loading == menu.loading
    }

    @discardableResult
    func select(_ edit: Edit, from shown: Menu) -> Bool {
        guard current(shown) else { return false }
        session.revalidate()
        guard current(shown) else { return false }
        var provider = shown.provider
        var modelID = shown.proposedModel
        var effort = proposal.effort ?? shown.effort
        var host = proposal.host ?? shown.host
        switch edit {
        case .provider(let id):
            guard let next = picker.providers.first(where: { $0.id.utf8.elementsEqual(id.utf8) }),
                  next.id != provider?.id else { return false }
            provider = next
            modelID = next.selectedModel.id
            effort = next.effort
            host = next.selectedModel.host
        case .model(let id):
            guard let next = provider?.models.first(where: { $0.id.utf8.elementsEqual(id.utf8) }),
                  modelID?.utf8.elementsEqual(next.id.utf8) != true else { return false }
            modelID = next.id
            effort = next.efforts.first { $0 == shown.effort } ?? next.defaultEffort
            host = next.host
        case .effort(let id):
            guard let level = shown.model?.efforts.first(where: { $0 == id }),
                  level != shown.effort else { return false }
            effort = level
        case .host(let value):
            guard shown.hosts.contains(value), value != shown.host else { return false }
            host = value
        }
        // Only edits within the same successful listing still need its rows.
        if provider?.id != shown.provider?.id || modelID != shown.listing?.model?.id {
            session.clearHosts(request)
        }
        proposal = Proposal(session.hostAttempt, provider: provider, modelID: modelID, effort: effort, host: host)
        return true
    }

    /// Also used to refresh hosts for a saved model. Invalid input retires
    /// the previous listing and leaves the proposal incomplete.
    @discardableResult
    func loadHosts(for id: String, from shown: Menu, read: @escaping Session.HostRead) -> Task<Void, Never>? {
        guard current(shown), shown.provider?.id == "openrouter" else { return nil }
        // The session's synchronous settings lookup can call back into this
        // draft before loadHosts has installed its new attempt.
        startingLookup = true
        defer { startingLookup = false }
        let job = session.loadHosts(request, proposedModel: id, read: read)
        guard session.state.request === request, session.hostAttempt !== shown.proposal.attempt else { return nil }
        if job == nil {
            guard case .idle = session.hostState, picker.hostQuery(model: id) == nil else { return nil }
        }
        let same = shown.proposedModel?.utf8.elementsEqual(id.utf8) == true
        proposal = Proposal(session.hostAttempt, provider: shown.provider, modelID: id,
                            effort: same ? proposal.effort ?? shown.effort : nil,
                            host: same ? proposal.host ?? shown.host : nil)
        return job
    }

    /// Resolve only at the tap, then submit synchronously through the session.
    func choiceControl(for shown: Menu) -> Session.ChoiceControl? {
        guard shown.canApply, current(shown), let choice = shown.choice,
              session.accepts(choice, for: request), current(shown) else { return nil }
        return session.choiceControl(for: request, selection: choice)
    }
}
