import SwiftUI

extension AssistantCreationSheet {
    private typealias Option = (label: String, edit: AssistantPickerDraft.Edit)

    func alternate(_ menu: Draft.Menu) -> some View {
        Card(padding: 10) {
            VStack(alignment: .leading, spacing: 10) {
                if let entry = menu.entry {
                    modelEntry(menu, entry: entry)
                } else {
                    fields(menu)
                }
                if draft.request != nil {
                    Text(l("Choosing a company…", "Scelta dell'azienda…"))
                } else if draft.pickerFailed {
                    Text(l("Choice unavailable. Try again or choose another option.",
                           "Scelta non disponibile. Riprova o scegli un’altra opzione."))
                        .foregroundStyle(Theme.chestnut)
                } else if menu.choice == draft.effectiveMain, menu.entry == nil {
                    Text(l("Choose a different AI or select “Same AI as {name}”.",
                           "Scegli un'altra AI o seleziona “Stessa AI di {name}”."))
                        .foregroundStyle(Theme.soft)
                }
            }
            .font(Theme.body())
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func fields(_ menu: Draft.Menu) -> some View {
        let providers = draft.input.picker.providers
        let models = menu.provider.models
        let providerName = { (row: Draft.Snapshot.Provider) in
            providers.contains { $0.id != row.id && $0.label == row.label } ? row.label + " · " + row.id : row.label
        }
        let modelName = { (row: Draft.Snapshot.Model) in
            models.contains { $0.id != row.id && $0.label == row.label } ? row.label + " · " + row.id : row.label
        }
        field(menu, l("Provider", "Fornitore"), providerName(menu.provider),
              providers.map { (providerName($0), .provider($0.id)) })
        field(menu, l("Model", "Modello"), modelName(menu.model),
              models.map { (modelName($0), .model($0.id)) })
        field(menu, l("Thinking effort", "Impegno di ragionamento"), effort(menu.choice.effort),
              menu.model.efforts.map { (effort($0), .effort($0)) })
        if let host = menu.choice.host {
            field(menu, l("Hosted by", "Ospitato da"), hostLabel(host, in: menu),
                  menu.hosts.map { (hostLabel($0, in: menu), .host($0)) })
            Button(l("Choose a company…", "Scegli un'azienda…")) {
                draft.openPicker(from: menu, present: presentPicker)
            }
            .buttonStyle(LinkStyle()).focusable()
            Button(l("Another model…", "Un altro modello…")) {
                draft.enterModel("", from: menu)
            }
            .buttonStyle(LinkStyle()).focusable()
        }
    }

    private func field(_ menu: Draft.Menu, _ title: String, _ value: String, _ options: [Option]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(Theme.body(12)).foregroundStyle(Theme.soft)
            Menu {
                ForEach(options.indices, id: \.self) { index in
                    Button {
                        draft.select(options[index].edit, from: menu)
                    } label: {
                        Text(verbatim: options[index].label)
                    }
                }
            } label: {
                Text(verbatim: value)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(Text(verbatim: value))
            .help(value)
        }
    }

    /// Like the name. Each letter makes a new menu, so the next one goes to that and not to the drawn one.
    var modelText: Binding<String> {
        Binding(get: { draft.menu?.entry ?? "" }, set: { text in
            if let menu = draft.menu, menu.entry != nil { draft.enterModel(text, from: menu) }
        })
    }

    private func modelEntry(_ menu: Draft.Menu, entry: String) -> some View {
        let valid = draft.input.picker.hostQuery(model: entry) != nil
        let label = l("OpenRouter model ID", "ID modello OpenRouter")
        return VStack(alignment: .leading, spacing: 8) {
            Text(label)
            TextField(label, text: modelText)
                .textFieldStyle(.roundedBorder)
                .submitScope()
            if !entry.isEmpty && !valid {
                Text(l.modelExample).foregroundStyle(Theme.chestnut)
            }
            HStack {
                Button(l("Back", "Indietro")) { draft.enterModel(nil, from: menu) }
                    .buttonStyle(LinkStyle()).focusable()
                Spacer()
                Button(l("Look up model", "Cerca modello")) {
                    draft.openPicker(from: menu, present: presentPicker)
                }
                .buttonStyle(Pill(filled: false, small: true)).disabled(!valid)
            }
        }
    }

    private func hostLabel(_ host: Draft.Snapshot.Host, in menu: Draft.Menu) -> String {
        let rows = menu.listing?.rows ?? []
        switch host {
        case .automatic: return l.hostAutomatic
        case .preset:
            guard let slug = menu.model.preset else { return l.hostRecommended }
            return (rows.first { $0.slug == slug }?.name ?? slug) + " · " + l.hostRecommended
        case .remembered: return l.hostRemembered
        case .company(let slug):
            guard let row = rows.first(where: { $0.slug == slug }) else { return slug }
            return row.degraded ? row.name + l.hostSlower : row.name
        }
    }

    private func effort(_ level: String) -> String { l.effort(level) }
}
