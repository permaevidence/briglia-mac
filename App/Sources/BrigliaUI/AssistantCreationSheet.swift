import SwiftUI

/// Use a fresh panel per opening. The proposal-only initializer retains its
/// original immediate dismissal and leaves delivery to its caller.
struct AssistantCreationSheet: View {
    typealias Draft = AssistantCreationDraft
    typealias Panel = AssistantCreationPanel

    private enum Path {
        case proposal(@MainActor (AssistantCreationProposal) -> Void)
        case submission(Panel)
    }

    @ObservedObject private(set) var draft: Draft
    let lang: Lang
    let presentPicker: Draft.PresentPicker
    /// What the list behind this page says about the new assistant, once it is there.
    var state: AssistantGridSnapshot.State?
    /// Opens the form anew, as it was filled in.
    var again: (() -> Void)?
    private let path: Path
    /// An old reading must not turn a ready assistant into one that starts.
    @State private var wasReady = false
    @Environment(\.dismiss) private var dismiss

    init(draft: Draft, lang: Lang, presentPicker: @escaping Draft.PresentPicker,
         onProposal: @escaping @MainActor (AssistantCreationProposal) -> Void) {
        self.draft = draft
        self.lang = lang
        self.presentPicker = presentPicker
        path = .proposal(onProposal)
    }

    init(panel: Panel, lang: Lang, state: AssistantGridSnapshot.State? = nil, again: (() -> Void)? = nil) {
        draft = panel.draft
        self.lang = lang
        self.state = state
        self.again = again
        presentPicker = panel.presentPicker
        path = .submission(panel)
    }

    @discardableResult
    func create(from shown: Draft.Display, dismiss: () -> Void) -> Task<Void, Never>? {
        switch path {
        case .proposal(let send):
            draft.create(from: shown) { proposal in
                send(proposal)
                dismiss()
            }
            return nil
        case .submission(let panel):
            return panel.create(from: shown)
        }
    }

    func close(dismiss: () -> Void) {
        switch path {
        case .proposal: draft.cancel()
        case .submission(let panel):
            guard panel.close() else { return }
        }
        dismiss()
    }

    func disappeared() {
        close(dismiss: {})
    }

    var l: L { L(lang, name: draft.mainName) }
    var nameText: Binding<String> {
        Binding(get: { draft.name }, set: { draft.rename($0) })
    }
    var sameLabel: String { l("Same AI as {name}", "Stessa AI di {name}") }
    var warning: String {
        l("Give each assistant its own area, such as work, health or personal matters. They have separate memories and can write to each other, but if two of them work on the same files, one can undo the other's changes.",
          "Dai a ogni assistente un ambito diverso, come lavoro, salute o questioni personali. Hanno memorie separate e possono scriversi, ma se due lavorano sugli stessi file, uno può annullare le modifiche dell'altro.")
    }

    var body: some View {
        switch path {
        case .proposal:
            form(.editing).onAppear { draft.revalidate() }
        case .submission(let panel):
            Presented(panel: panel, content: form)
                .onAppear { panel.revalidate() }
                .id(ObjectIdentifier(panel))
        }
    }

    private struct Presented<Content: View>: View {
        @ObservedObject var panel: Panel
        let content: @MainActor (Panel.Phase) -> Content

        var body: some View { content(panel.phase) }
    }

    func message(_ phase: Panel.Phase) -> String? {
        switch phase {
        case .editing, .closed: return nil
        case .submitting: return l("Creating assistant…", "Creazione dell’assistente…")
        case .applied: return created()
        case .unavailable:
            return l("Nothing was sent. Close this page and start again.",
                     "Non è stato inviato nulla. Chiudi questa pagina e ricomincia.")
        case .unconfirmed: return l.creationUnconfirmed
        case .refused(let failure): return Self.reason(failure, l)
        }
    }

    private var ready: Bool { state.map { $0.ready || $0.observation.working || $0 == .on } == true }

    func created(wasReady: Bool = false) -> String {
        let l = L(lang, name: draft.trimmed)
        if ready || wasReady { return l("{name} is ready.", "{name} è pronto.") }
        if state?.didNotStart == true {
            return l("{name} was created but didn't start.", "{name} è stato creato, ma non si è avviato.")
        }
        return l("{name} was created and is starting.", "{name} è stato creato e si sta avviando.")
    }

    var hint: String? {
        guard case .submission(let panel) = path, panel.waiting else { return nil }
        return l.notAnswering
    }

    static func reason(_ failure: AssistantCreationExchange.Failure, _ l: L) -> String {
        switch failure {
        case .nameTaken: return l.nameTaken
        case .characterTaken: return l.characterTaken
        case .full:
            return l("This computer already has eight assistants. To create another one, delete one first.",
                     "Su questo computer ci sono già otto assistenti. Per crearne un altro, prima eliminane uno.")
        case .stale, .conflict:
            return l("Something changed on the computer in the meantime. Close this page and start again.",
                     "Nel frattempo è cambiato qualcosa sul computer. Chiudi questa pagina e ricomincia.")
        case .busy: return l.computerBusy
        case .phoneReset: return l.phoneReset
        case .revoked: return l("Creation is no longer allowed.", "La creazione non è più consentita.")
        // This app can do it. Briglia was started before it could be told so.
        case .updateHost: return l("Turn Briglia off and on again, then try again.", "Spegni e riaccendi Briglia, poi riprova.")
        // These don't rule out that the assistant was created.
        case .expired, .unavailable: return l.creationUnconfirmed
        case .invalid, .failed, .stopFailed:
            return l("The assistant wasn't created. Close this page and try again.",
                     "L'assistente non è stato creato. Chiudi questa pagina e riprova.")
        }
    }

    private func form(_ phase: Panel.Phase) -> some View {
        let shown = draft.display
        return VStack(spacing: 14) {
            if phase == .applied {
                AssistantEnding(character: draft.character, title: created(wasReady: wasReady),
                                text: state?.didNotStart == true && !wasReady ? l("Try again in the list of assistants.",
                                                                                  "Riprova dall'elenco degli assistenti.") : nil)
                    .onChange(of: ready, initial: true) { if $1 { wasReady = true } }
            } else if phase != .editing || draft.state == .invalidated {
                VStack(spacing: 14) { header }.padding(4)
                VStack(spacing: 14) { status(phase) }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(spacing: 14) {
                            header
                            if let hint {
                                Text(verbatim: hint).font(Theme.body(14, weight: .medium))
                                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                            }
                            Group {
                                AssistantIdentityFields(l: l, characters: draft.freeCharacters, character: draft.character,
                                                        name: nameText, issue: draft.nameIssue,
                                                        pick: { draft.pick($0) })
                                aiOptions(shown) { scroll.scrollTo(Self.otherAI, anchor: .bottom) }
                            }
                            .disabled(draft.state != .editing || draft.request != nil)
                            Text(verbatim: warning)
                                .font(Theme.body()).foregroundStyle(Theme.soft)
                                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(4)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            HStack {
                if phase != .applied {
                    Button(phase == .editing ? l("Cancel", "Annulla") : l("Close", "Chiudi")) {
                        close { dismiss() }
                    }
                    .buttonStyle(Pill(filled: false)).keyboardShortcut(.cancelAction)
                }
                Spacer()
                if phase == .editing {
                    Button(l("Create", "Crea")) {
                        create(from: shown) { dismiss() }
                    }
                    .buttonStyle(Pill()).keyboardShortcut(.defaultAction)
                    .disabled(!draft.canCreate)
                } else if phase == .applied {
                    DoneButton(l: l) { close { dismiss() } }
                } else if phase == .refused(.busy), let again {
                    Button(l("Try again", "Riprova"), action: again)
                        .buttonStyle(Pill()).keyboardShortcut(.defaultAction)
                }
            }
        }
        .font(Theme.body(14))
        .foregroundStyle(Theme.ink)
        .padding(18)
        .frame(minWidth: 300, idealWidth: 460, minHeight: 320, idealHeight: Self.height)
        .background(Theme.paper)
        .tint(Theme.chestnut)
        .onDisappear { disappeared() }
    }

    @ViewBuilder private var header: some View {
        Text(verbatim: draft.input.grid.computer)
            .font(Theme.body(14, weight: .semibold)).foregroundStyle(Theme.soft)
        Text(l("New assistant", "Nuovo assistente"))
            .font(Theme.title(26).weight(.semibold)).accessibilityAddTraits(.isHeader)
    }

    /// One sentence in the middle of the page.
    @ViewBuilder private func status(_ phase: Panel.Phase) -> some View {
        if phase == .submitting, let text = message(phase) {
            ProgressView { Text(verbatim: text) }
                .accessibilityLabel(Text(verbatim: text))
            Text(l("If you close now, creation may still finish. Check the list before trying again.",
                   "Se chiudi ora, la creazione potrebbe comunque riuscire. Controlla l’elenco prima di riprovare."))
                .foregroundStyle(Theme.soft)
        } else if let text = message(phase) {
            Text(verbatim: text).font(Theme.body(14, weight: .medium)).fixedSize(horizontal: false, vertical: true)
        } else if phase == .editing {
            Text(l("Creation unavailable. Close this sheet and try again.",
                   "Creazione non disponibile. Chiudi questa finestra e riprova."))
        }
    }

    /// Everything up to the explanation fits without scrolling.
    static let height: CGFloat = 690
    private static let otherAI = "other AI"

    /// `reveal`: the choices for another AI open below the edge.
    @ViewBuilder private func aiOptions(_ shown: Draft.Display, reveal: @escaping () -> Void) -> some View {
        let menu = draft.menu
        Card(padding: 10) {
            Button {
                if let menu { draft.sameAsMain(from: menu) }
            } label: {
                HStack {
                    Image(systemName: menu == nil ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(Theme.chestnut)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: sameLabel).font(Theme.body(14, weight: .medium))
                        Text(verbatim: draft.mainModel.label).foregroundStyle(Theme.soft)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).focusable()
            .accessibilityLabel(Text(verbatim: sameLabel))
            .accessibilityValue(Text(verbatim: draft.mainModel.label))
            .accessibilityAddTraits(menu == nil ? .isSelected : [])
        }
        if let menu {
            alternate(menu).id(Self.otherAI)
                .onAppear { DispatchQueue.main.async(execute: reveal) }
        } else {
            Button(l("Choose a different AI", "Scegli un'altra AI")) { draft.chooseDifferent(from: shown) }
                .buttonStyle(LinkStyle()).focusable()
        }
    }
}

/// A character standing still, on the window's own background.
struct AssistantStill: View {
    let character: AssistantCharacter
    let side: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let file = character.resource(.still, dark: scheme == .dark)
        if let image = Resources.image((file as NSString).deletingPathExtension) {
            Image(nsImage: image).resizable().interpolation(.high)
                .frame(width: side, height: side).accessibilityHidden(true)
        }
    }
}

/// The last page after an assistant was created, changed or deleted.
struct AssistantEnding: View {
    let character: AssistantCharacter
    let title: String
    var text: String?

    var body: some View {
        VStack(spacing: 14) {
            AssistantStill(character: character, side: 128)
            Text(verbatim: title).font(Theme.title(22).weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            if let text { Text(verbatim: text).font(Theme.body(14)).fixedSize(horizontal: false, vertical: true) }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { LetsQuit() }
    }

    /// macOS doesn't quit the app or restart while a page is open, unless the page's window allows it.
    private struct LetsQuit: NSViewRepresentable {
        func makeNSView(context: Context) -> Helper { Helper(frame: .zero) }
        func updateNSView(_ view: Helper, context: Context) {}

        final class Helper: NSView {
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                window?.preventsApplicationTerminationWhenModal = false
            }
        }
    }
}

/// The only button of a last page. Esc presses it too.
struct DoneButton: View {
    let l: L
    let action: () -> Void

    var body: some View {
        Button(l("Done", "Fine"), action: action)
            .buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            .background {
                Button("", action: action).buttonStyle(.plain).keyboardShortcut(.cancelAction)
                    .opacity(0).accessibilityHidden(true)
            }
    }
}

/// Name and character, as in New assistant and in each assistant's settings.
struct AssistantIdentityFields: View {
    let l: L
    let characters: [AssistantCharacter]
    let character: AssistantCharacter
    /// Reads what is saved, not what was drawn last. Otherwise a letter that comes before the next drawing can get lost.
    let name: Binding<String>
    let issue: AssistantCreationDraft.NameIssue?
    let pick: (AssistantCharacter) -> Void

    var body: some View {
        VStack(spacing: 14) {
            pictures
            nameField
        }
    }

    private var pictures: some View {
        VStack(spacing: 8) {
            Text(l("Choose a character", "Scegli un personaggio")).foregroundStyle(Theme.soft)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { characterButtons }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 6)], spacing: 6) {
                    characterButtons
                }
            }
        }
    }

    private var characterButtons: some View {
        ForEach(characters, id: \.self) { value in
            let selected = value == character
            Button {
                pick(value)
            } label: {
                VStack(spacing: 2) {
                    AssistantStill(character: value, side: 64)
                    Text(verbatim: value.suggestedName).font(Theme.body(12, weight: .medium))
                }
                .frame(width: 72, height: 90)
                // No fill: the pictures carry the window's own background and would show as a square on another colour.
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(selected ? Theme.chestnut : .clear, lineWidth: 1.5))
                .overlay(alignment: .topTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Theme.onChestnut, Theme.chestnut).font(.system(size: 18))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable()
            .accessibilityLabel(Text(verbatim: value.suggestedName))
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    private var nameField: some View {
        let label = l("Name", "Nome")
        return Card(padding: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(label).font(Theme.body(14, weight: .medium))
                    TextField(label, text: name)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(label)
                }
                if let issue {
                    Text(message(issue)).font(Theme.body(12)).foregroundStyle(Theme.chestnut)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func message(_ issue: AssistantCreationDraft.NameIssue) -> String {
        switch issue {
        case .empty: return l("Enter a name.", "Inserisci un nome.")
        case .tooLong:
            return l("Use at most 40 characters.", "Usa al massimo 40 caratteri.")
        case .invalidCharacter:
            return l("The name must be on one line, without special characters.",
                     "Il nome deve stare su una riga, senza caratteri speciali.")
        case .reserved: return l("“confirm” is reserved. Choose another name.", "“confirm” è riservato. Scegli un altro nome.")
        case .taken: return l.nameTaken
        }
    }
}
