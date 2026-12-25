import Combine
import Foundation
import HostKit

/// An intention only. The recipient must independently authorize creation and
/// recheck the roster, main binding, effective route and choices at commit.
struct AssistantCreationProposal: Equatable, Sendable {
    enum AI: Equatable, Sendable {
        case sameAsMain
        case different(AssistantPickerSnapshot.Selection)
    }

    let rosterRevision: Int
    let binding: AssistantPickerSnapshot.Binding
    let basis: String
    let effectiveMain: AssistantPickerSnapshot.Selection
    let name: String
    let character: AssistantCharacter
    let ai: AI

    // Value equality remains useful to proposal-only clients. Only the
    // issuing draft can recognize a copy of its actual handoff.
    fileprivate final class Issue: Sendable {}
    fileprivate let issue = Issue()

    init(rosterRevision: Int, binding: AssistantPickerSnapshot.Binding, basis: String,
         effectiveMain: AssistantPickerSnapshot.Selection, name: String, character: AssistantCharacter, ai: AI) {
        self.rosterRevision = rosterRevision
        self.binding = binding
        self.basis = basis
        self.effectiveMain = effectiveMain
        self.name = name
        self.character = character
        self.ai = ai
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rosterRevision == rhs.rosterRevision && lhs.binding == rhs.binding &&
            lhs.basis == rhs.basis && lhs.effectiveMain == rhs.effectiveMain &&
            lhs.name == rhs.name && lhs.character == rhs.character && lhs.ai == rhs.ai
    }
}

extension AssistantCharacter {
    var suggestedName: String { rawValue.capitalized }
}

/// What was typed in a form that closed by itself, for the next time it opens.
struct AssistantTyped: Equatable {
    var name: String?
    var character: AssistantCharacter?
    /// Another AI than the first assistant's, and the hosts it was chosen from.
    var ai: AssistantPickerSnapshot.Selection?
    var hosts: AssistantPickerSnapshot.Hosts?
}

/// Own one draft per sheet. Supply a pure lookup of independently authorized,
/// complete inputs. Return nil during refresh or loss of admission and call
/// revalidate() immediately on changes, even when the display looks identical.
@MainActor
final class AssistantCreationDraft: ObservableObject {
    typealias Snapshot = AssistantPickerSnapshot
    typealias Proposal = AssistantCreationProposal
    typealias Current = @MainActor () -> Input?

    struct Input: Sendable {
        let grid: AssistantGridSnapshot
        let rosterRevision: Int
        let picker: Snapshot

        func matches(_ other: Input?) -> Bool {
            guard let other else { return false }
            return grid.publication === other.grid.publication && other.grid.canCreate &&
                rosterRevision == other.rosterRevision && picker.binding == other.picker.binding &&
                picker.basis == other.picker.basis && picker.current == other.picker.current &&
                picker.providers == other.picker.providers && picker.change == other.picker.change
        }

        fileprivate var available: [AssistantCharacter] {
            let target = picker.binding.target
            guard rosterRevision >= 0, grid.allows(.newAssistant(installationID: grid.installationID)),
                  !grid.computer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !grid.installationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let main = grid.rows.first?.id, main.profileID == "default",
                  target.profileID == main.profileID, target.generation.utf8.elementsEqual(main.generation.utf8),
                  target.installationID.utf8.elementsEqual(main.installationID.utf8) else { return [] }

            var profiles: Set<String> = ["all", "shared", "profiles"]
            var generations = Set<String>()
            var names = Set<String>()
            var occupied = Set<AssistantCharacter>()
            for row in grid.rows {
                guard row.id.installationID.utf8.elementsEqual(grid.installationID.utf8),
                      JSONValue.matches(row.id.profileID, "^[a-z0-9][a-z0-9-]{0,23}$"),
                      JSONValue.matches(row.id.generation, "^[A-Za-z0-9._-]{1,64}$"),
                      profiles.insert(row.id.profileID).inserted,
                      generations.insert(row.id.generation.lowercased()).inserted,
                      row.name == row.name.trimmingCharacters(in: .whitespacesAndNewlines),
                      NameIssue.check(row.name, taken: names) == nil else { return [] }
                names.insert(row.name.lowercased())
                occupied.insert(row.character)
            }
            return AssistantCharacter.allCases.filter { !occupied.contains($0) }
        }
    }

    enum NameIssue {
        case empty, tooLong, invalidCharacter, reserved, taken

        static func check(_ name: String, taken: Set<String>) -> Self? {
            guard !name.isEmpty else { return .empty }
            guard name.utf8.count <= 1024, name.count <= 40 else { return .tooLong }
            guard !name.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
            }) else { return .invalidCharacter }
            let key = name.lowercased()
            if key == "confirm" { return .reserved }
            return taken.contains(key) ? .taken : nil
        }
    }

    enum State { case editing, invalidated, cancelled, handedOff }
    final class Display {}
    @Published private var notification = false
    private(set) var display = Display()

    private final class Publication {
        var cancelled = false
    }
    private var publishing: Publication?
    private var attached = false
    private weak var exchange: AssistantCreationExchange?
    private var issued: Proposal.Issue?

    let input: Input
    let mainName: String
    let mainModel: Snapshot.Model
    let effectiveMain: Snapshot.Selection
    let freeCharacters: [AssistantCharacter]
    private let taken: Set<String>
    private let current: Current
    private var editedName = false
    private var busy = false
    private(set) var state = State.editing
    private(set) var name: String
    private(set) var character: AssistantCharacter
    private(set) var menu: Menu?
    private(set) var request: PickerRequest?
    private(set) var pickerFailed = false

    init?(_ input: Input, current: @escaping Current) {
        let free = input.available
        guard let first = free.first, let main = input.grid.rows.first,
              let active = input.picker.active, input.picker.accepts(active.selection),
              input.matches(current()) else { return nil }
        self.input = input
        self.current = current
        mainName = main.name
        mainModel = active.selectedModel
        effectiveMain = active.selection
        freeCharacters = free
        taken = Set(input.grid.rows.map { $0.name.lowercased() })
        character = first
        name = first.suggestedName
    }

    var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var nameIssue: NameIssue? { NameIssue.check(trimmed, taken: taken) }

    var canCreate: Bool {
        guard state == .editing, request == nil, !pickerFailed, nameIssue == nil,
              freeCharacters.contains(character) else { return false }
        guard let menu else { return true }
        return menu.entry == nil && menu.choice != effectiveMain &&
            input.picker.accepts(menu.choice, listing: menu.listing)
    }

    // Retire the displayed controls before notifying synchronous observers.
    private func changed() {
        display = Display()
        let publication = Publication()
        publishing = publication
        notification.toggle()
        publishing = nil
        if publication.cancelled { cancel() }
    }

    // Guard the lookup as well as the handoff against synchronous reentry.
    private func update(_ body: () -> Void) {
        guard state == .editing, !busy else { return }
        busy = true
        defer { busy = false }
        guard input.matches(current()), !Task.isCancelled else {
            if state == .editing { finish(.invalidated) }
            return
        }
        guard state == .editing else { return }
        body()
    }

    func revalidate() {
        guard publishing == nil else { return }
        update {}
        exchange?.revalidate()
    }

    private func finish(_ terminal: State) {
        state = terminal
        request = nil
        exchange?.invalidate()
        changed()
    }

    func cancel() {
        // A synchronous observer can retire the sheet. Defer that transition
        // until the published setter has returned, including during handoff.
        if let publishing {
            publishing.cancelled = true
            return
        }
        if state == .editing { finish(.cancelled) }
        else if state == .handedOff { exchange?.invalidate() }
    }

    // Bind before the click. A proposal-only handoff cannot later be upgraded
    // to a submission by constructing a matching proposal or a new caller.
    func attach(_ owner: AssistantCreationExchange) -> Bool {
        guard state == .editing, !busy, !attached else { return false }
        attached = true
        exchange = owner
        return true
    }

    func permits(_ owner: AssistantCreationExchange, proposal: Proposal?) -> Bool {
        guard exchange === owner, publishing == nil, input.matches(current()) else { return false }
        guard let proposal else { return state == .editing || state == .handedOff }
        guard state == .handedOff, issued === proposal.issue else { return false }
        switch proposal.ai {
        case .sameAsMain:
            return menu == nil && input.picker.accepts(effectiveMain)
        case .different(let choice):
            guard let menu, menu.choice == choice, choice != effectiveMain else { return false }
            return input.picker.accepts(choice, listing: menu.listing)
        }
    }

    /// Nothing was sent: the form is open again as it was.
    func takeBack(_ owner: AssistantCreationExchange) -> Bool {
        guard state == .handedOff, exchange === owner, !busy, publishing == nil else { return false }
        state = .editing
        issued = nil
        changed()
        return true
    }

    func rename(_ text: String) {
        update {
            guard request == nil else { return }
            editedName = true
            name = text
            changed()
        }
    }

    func pick(_ value: AssistantCharacter) {
        update {
            guard request == nil, freeCharacters.contains(value) else { return }
            character = value
            if !editedName { name = value.suggestedName }
            changed()
        }
    }

    var typed: AssistantTyped? {
        guard editedName || character != freeCharacters.first || menu != nil else { return nil }
        return .init(name: editedName && !trimmed.isEmpty ? name : nil, character: character, ai: menu?.choice, hosts: menu?.listing)
    }

    func restore(_ typed: AssistantTyped) {
        if let character = typed.character { pick(character) }
        if let name = typed.name { rename(name) }
        guard let ai = typed.ai else { return }
        update {
            if let menu = Menu(input.picker, choice: ai, listing: typed.hosts) ?? Menu(input.picker, choice: ai) { replaceMenu(menu) }
        }
    }

    func create(from shown: Display, send: (Proposal) -> Void) {
        update {
            guard display === shown, canCreate else { return }
            let proposal = Proposal(rosterRevision: input.rosterRevision, binding: input.picker.binding,
                                    basis: input.picker.basis, effectiveMain: effectiveMain,
                                    name: trimmed, character: character,
                                    ai: menu.map { .different($0.choice) } ?? .sameAsMain)
            state = .handedOff
            issued = proposal.issue
            send(proposal)
            changed()
        }
    }
}

extension AssistantCreationDraft {
    // The existing panel requires a live, writable provider session. Keep
    // these menus local, using the same typed edits and snapshot validator.
    final class Menu {
        let provider: Snapshot.Provider
        let model: Snapshot.Model
        let choice: Snapshot.Selection
        let listing: Snapshot.Hosts?
        let entry: String?

        fileprivate init?(_ picker: Snapshot, choice: Snapshot.Selection,
                          listing: Snapshot.Hosts? = nil, entry: String? = nil) {
            guard picker.accepts(choice, listing: listing),
                  let provider = picker.providers.first(where: { $0.id == choice.provider }),
                  let model = listing?.model ?? provider.models.first(where: { $0.id == choice.model })
            else { return nil }
            self.provider = provider
            self.model = model
            self.choice = choice
            self.listing = listing
            self.entry = entry
        }

        var hosts: [Snapshot.Host] {
            guard let saved = model.host else { return [] }
            var options = [saved]
            if saved != .automatic { options.append(.automatic) }
            if saved != .preset, model.preset != nil { options.append(.preset) }
            for row in listing?.rows ?? [] where saved != .company(row.slug) {
                options.append(.company(row.slug))
            }
            return options
        }

        fileprivate func editing(_ edit: AssistantPickerDraft.Edit, in picker: Snapshot) -> Menu? {
            let next: Snapshot.Selection
            switch edit {
            case .provider(let id):
                guard let row = picker.providers.first(where: { $0.id.utf8.elementsEqual(id.utf8) }),
                      row.id != provider.id else { return nil }
                return Menu(picker, choice: row.selection)
            case .model(let id):
                guard let row = provider.models.first(where: { $0.id.utf8.elementsEqual(id.utf8) }),
                      row.id != model.id else { return nil }
                let effort = row.efforts.contains(choice.effort) ? choice.effort : row.defaultEffort
                return Menu(picker, choice: .init(provider: provider.id, model: row.id, effort: effort, host: row.host))
            case .effort(let level):
                next = .init(provider: provider.id, model: model.id, effort: level, host: choice.host)
            case .host(let host):
                guard hosts.contains(host) else { return nil }
                next = .init(provider: provider.id, model: model.id, effort: choice.effort, host: host)
            }
            return next == choice ? nil : Menu(picker, choice: next, listing: listing)
        }
    }

    private func replaceMenu(_ next: Menu?) {
        menu = next
        pickerFailed = false
        changed()
    }

    func chooseDifferent(from shown: Display) {
        update {
            guard display === shown, request == nil, menu == nil,
                  let initial = Menu(input.picker, choice: effectiveMain) else { return }
            replaceMenu(initial)
        }
    }

    func sameAsMain(from shown: Menu) {
        update {
            guard menu === shown, request == nil else { return }
            replaceMenu(nil)
        }
    }

    func select(_ edit: AssistantPickerDraft.Edit, from shown: Menu) {
        update {
            guard request == nil, menu === shown, shown.entry == nil,
                  let next = shown.editing(edit, in: input.picker) else { return }
            replaceMenu(next)
        }
    }

    func enterModel(_ text: String?, from shown: Menu) {
        update {
            guard request == nil, menu === shown, shown.provider.id == "openrouter",
                  let next = Menu(input.picker, choice: shown.choice, listing: shown.listing, entry: text)
            else { return }
            replaceMenu(next)
        }
    }

    /// The presenter may only offer local choices for this OpenRouter query.
    /// Return the original request by identity, including on cancellation.
    /// No main-assistant Apply control or transport belongs in this flow.
    final class PickerRequest {
        let input: Input
        let query: Snapshot.HostQuery
        let initial: Snapshot.Selection?

        fileprivate init(_ input: Input, query: Snapshot.HostQuery, shown: Menu) {
            self.input = input
            self.query = query
            initial = query.model == shown.choice.model ? shown.choice : nil
        }
    }

    enum PickerResult {
        case cancelled, unavailable
        case selected(Snapshot.Selection, Snapshot.Hosts)
    }

    typealias ReturnChoice = @MainActor (PickerRequest, PickerResult) -> Void
    typealias PresentPicker = @MainActor (PickerRequest, @escaping ReturnChoice) -> Void

    func openPicker(from shown: Menu, present: PresentPicker) {
        var opening: PickerRequest?
        update {
            guard request == nil, menu === shown, shown.provider.id == "openrouter",
                  let query = input.picker.hostQuery(model: shown.entry ?? shown.model.id) else { return }
            opening = PickerRequest(input, query: query, shown: shown)
            request = opening
            changed()
        }
        guard let opening else { return }
        // Publishing the pending state can synchronously retire this sheet
        // or its grant. Check again before giving the presenter any work.
        revalidate()
        guard request === opening else { return }
        present(opening) { [weak self] returned, result in
            guard returned === opening else { return }
            self?.receive(result, for: opening)
        }
    }

    private func receive(_ result: PickerResult, for opening: PickerRequest) {
        guard request === opening else { return }
        update {
            guard request === opening, let shown = menu else { return }
            request = nil
            switch result {
            case .cancelled: break
            case .unavailable: pickerFailed = true
            case .selected(let choice, let listing):
                guard listing.query == opening.query, choice.model.utf8.elementsEqual(opening.query.model.utf8),
                      let next = Menu(input.picker, choice: choice, listing: listing) else {
                    pickerFailed = true
                    break
                }
                replaceMenu(next)
                return
            }
            // Even a cancelled attempt retires the controls that opened it.
            guard let restored = Menu(input.picker, choice: shown.choice, listing: shown.listing, entry: shown.entry)
            else { return finish(.invalidated) }
            menu = restored
            changed()
        }
    }
}
