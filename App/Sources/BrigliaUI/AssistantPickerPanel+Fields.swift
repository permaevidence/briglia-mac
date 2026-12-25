import HostKit
import SwiftUI

extension AssistantPickerPanel {
    /// Only transient text lives here. Every proposed choice belongs to the
    /// draft. Opening the text field retires even an already displayed Apply.
    @MainActor
    final class Editor: ObservableObject {
        final class Entry {
            let text: String?
            init(_ text: String? = nil) { self.text = text }
        }

        let panel: Presentation
        let draft: Draft?
        @Published fileprivate var entry = Entry()

        init(_ panel: Presentation) {
            self.panel = panel
            draft = Draft(panel.session, for: panel.request)
        }

        var display: Display? {
            guard let draft, let menu = draft.menu else { return nil }
            return Display(editor: self, draft: draft, menu: menu, entry: entry)
        }
    }

    @MainActor
    struct Display {
        let editor: Editor
        let draft: Draft
        let menu: Draft.Menu
        let entry: Editor.Entry

        private var current: Bool {
            editor.entry === entry && menu.canEdit && draft.menu?.canEdit == true
        }

        var canApply: Bool { entry.text == nil && menu.canApply && current }

        @discardableResult
        func apply() -> Task<Void, Never>? {
            guard canApply, let control = draft.choiceControl(for: menu), current else { return nil }
            return editor.panel.session.submit(control, using: editor.panel.choice)
        }

        func select(_ edit: Draft.Edit) {
            guard current, entry.text == nil, draft.select(edit, from: menu) else { return }
            editor.entry = Editor.Entry()
        }

        func anotherModel() {
            guard current, entry.text == nil, menu.provider?.id == "openrouter" else { return }
            editor.entry = Editor.Entry("")
        }

        func type(_ text: String) {
            guard current, entry.text != nil else { return }
            editor.entry = Editor.Entry(text)
        }

        /// Each letter makes a new entry, so the next one goes to that and not to the drawn one.
        var text: Binding<String> {
            Binding(get: { editor.entry.text ?? "" }, set: { editor.display?.type($0) })
        }

        func back() {
            guard current, entry.text != nil else { return }
            editor.entry = Editor.Entry()
        }

        var canLookUp: Bool {
            guard current, menu.provider?.id == "openrouter",
                  let id = entry.text ?? menu.proposedModel else { return false }
            return (entry.text != nil || !menu.loading) && draft.picker.hostQuery(model: id) != nil
        }

        @discardableResult
        func lookUp() -> Task<Void, Never>? {
            guard canLookUp, let id = entry.text ?? menu.proposedModel,
                  let job = draft.loadHosts(for: id, from: menu, read: editor.panel.readHosts) else { return nil }
            if editor.entry === entry { editor.entry = Editor.Entry() }
            return job
        }
    }

    struct Fields: View {
        let display: Display
        let l: L
        private var menu: Draft.Menu { display.menu }
        private var picker: Snapshot { display.draft.picker }
        private var router: Bool { menu.provider?.id == "openrouter" }
        private enum Field {
            case provider, model, effort, host

            var shortcut: KeyEquivalent {
                switch self {
                case .provider: return "1"
                case .model: return "2"
                case .effort: return "3"
                case .host: return "4"
                }
            }
        }
        @State private var expanded: Field?
        @FocusState private var typing: Bool

        init(display: Display, l: L) {
            self.display = display
            self.l = l
        }

        func effort(_ level: String) -> String {
            l.effort(level)
        }

        func host(_ value: Snapshot.Host, model: Snapshot.Model?) -> String {
            let rows = menu.listing?.model?.id == model?.id ? menu.listing?.rows ?? [] : []
            switch value {
            case .automatic: return l.hostAutomatic
            case .remembered: return l.hostRemembered
            case .preset:
                guard let row = rows.first(where: { $0.slug == model?.preset }) else { return l.hostRecommended }
                return row.name + " · " + l.hostRecommended
            case .company(let slug):
                guard let row = rows.first(where: { $0.slug == slug }) else {
                    return l("Chosen company", "Azienda scelta")
                }
                return row.degraded ? row.name + l.hostSlower : row.name
            }
        }

        func summary(_ choice: Snapshot.Selection?) -> String {
            guard let choice else { return l("Unknown", "Sconosciuta") }
            let provider = picker.providers.first { $0.id == choice.provider }
            let model = provider?.models.first { $0.id == choice.model }
            var parts = [provider?.label ?? l("Unavailable provider", "Fornitore non disponibile"),
                         model?.label ?? l("Unlisted model", "Modello non in elenco"), effort(choice.effort)]
            // The usual case needs no word here; its field below names it.
            if let value = choice.host, value != .automatic { parts.append(host(value, model: model)) }
            return parts.joined(separator: " · ")
        }

        private func line(_ label: String, _ detail: String) -> some View {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: label).font(Theme.body(11.5)).foregroundStyle(Theme.soft)
                Text(verbatim: detail).font(Theme.body(weight: .semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }

        var body: some View {
            let historical = display.editor.panel.session.choiceState != .idle
            line(historical ? l("Last read", "Ultima lettura") : l("In use", "In uso"), summary(picker.current))
            if let pending = picker.pending {
                line(l("Pending", "In attesa"), summary(pending))
            }
            if picker.providers.isEmpty {
                Text(l("No providers available.", "Nessun fornitore disponibile."))
            } else if menu.canEdit {
                if display.entry.text != nil {
                    customModel
                } else {
                    choices
                }
            }
        }

        struct Option {
            let label: String
            let selected: Bool
            let edit: Draft.Edit
        }

        var providers: [Option] {
            picker.providers.map { Option(label: $0.label, selected: menu.provider?.id == $0.id, edit: .provider($0.id)) }
        }

        var models: [Option] {
            (menu.provider?.models ?? []).map {
                Option(label: $0.label, selected: menu.proposedModel == $0.id, edit: .model($0.id))
            }
        }

        var efforts: [Option] {
            (menu.model?.efforts ?? []).map { Option(label: effort($0), selected: menu.effort == $0, edit: .effort($0)) }
        }

        var hosts: [Option] {
            menu.hosts.map { Option(label: host($0, model: menu.model), selected: menu.host == $0, edit: .host($0)) }
        }

        private func field(_ field: Field, _ title: String, _ options: [Option], fallback: String? = nil) -> some View {
            let selected = options.first(where: \.selected)
            let value = selected?.label ?? fallback ?? l("Choose…", "Scegli…")
            let fixed = options.count == 1 && selected != nil
            return Card(padding: 10) {
                if fixed {
                    line(title, value)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Button { expanded = expanded == field ? nil : field } label: {
                            HStack {
                                line(title, value)
                                Image(systemName: expanded == field ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 11)).foregroundStyle(Theme.chestnut)
                            }.contentShape(Rectangle())
                        }
                        .accessibilityLabel(Text(verbatim: title))
                        .accessibilityValue(Text(verbatim: value))
                        .accessibilityHint(expanded == field ? l("Hide options", "Nascondi opzioni") :
                                           l("Show options", "Mostra opzioni"))
                        .keyboardShortcut(field.shortcut, modifiers: .command)
                        .focusable()
                        if expanded == field {
                            ForEach(options.indices, id: \.self) { index in
                                optionButton(options[index])
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .multilineTextAlignment(.leading)
                }
            }
        }

        private func optionButton(_ option: Option) -> some View {
            Button {
                display.select(option.edit)
                expanded = nil
            } label: {
                HStack {
                    Text(verbatim: option.label).font(Theme.body()).frame(maxWidth: .infinity, alignment: .leading)
                    if option.selected { Image(systemName: "checkmark").foregroundStyle(Theme.chestnut) }
                }
                .padding(.vertical, 5).contentShape(Rectangle())
            }
            .accessibilityLabel(Text(verbatim: option.label))
            .accessibilityAddTraits(option.selected ? .isSelected : [])
            .focusable()
        }

        @ViewBuilder private var choices: some View {
            field(.provider, l("Provider", "Fornitore"), providers)
            if menu.provider != nil {
                field(.model, l("Model", "Modello"), models, fallback: menu.model?.label)
                if router {
                    Button(l("Another model…", "Un altro modello…")) {
                        expanded = nil
                        display.anotherModel()
                    }
                    .buttonStyle(LinkStyle())
                }
                if menu.model != nil {
                    field(.effort, l("Thinking effort", "Impegno di ragionamento"), efforts)
                    if router { field(.host, l("Hosted by", "Ospitato da"), hosts) }
                }
                if router { listing }
            }
        }

        var hostMessage: String? {
            if menu.loading { return l("Loading…", "Caricamento…") }
            if menu.model == nil {
                return display.editor.panel.window?.refusal(.hosts)?.text(l) ??
                    l("The model can't be read right now.", "Al momento non è possibile leggere il modello.")
            }
            if menu.listing?.rows.isEmpty == true { return l("No companies listed.", "Nessuna azienda in elenco.") }
            return nil
        }

        @ViewBuilder private var listing: some View {
            if let hostMessage { Text(verbatim: hostMessage).font(Theme.body(12)) }
            if !menu.loading {
                Button(menu.model == nil ? l("Try again", "Riprova") : l("Show companies", "Mostra le aziende")) {
                    expanded = nil
                    display.lookUp()
                }
                .buttonStyle(LinkStyle())
                .disabled(!display.canLookUp)
            }
        }

        private var customModel: some View {
            let label = l.modelExample
            return VStack(alignment: .leading, spacing: 8) {
                Text(label)
                TextField(label, text: display.text)
                    .textFieldStyle(.roundedBorder)
                    .focused($typing)
                    .onAppear { typing = true }
                    .onSubmit { typing = false }
                    .submitScope()
                if display.entry.text?.isEmpty == false && !display.canLookUp {
                    Text(l("Check the model name.", "Controlla il nome del modello.")).foregroundStyle(Theme.warn)
                }
                HStack {
                    Button(l("Back", "Indietro")) { display.back() }.buttonStyle(LinkStyle())
                    Spacer()
                    Button(l("Look up model", "Cerca modello")) { display.lookUp() }
                        .buttonStyle(Pill(filled: false, small: true))
                        .disabled(!display.canLookUp)
                }
            }
        }
    }
}
