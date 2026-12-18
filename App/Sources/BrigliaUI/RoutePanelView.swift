import SwiftUI

extension L {
    var routeWarning: String {
        self("OpenRouter may use a different host. The host preference was skipped, removed, or left unverified.",
             "OpenRouter potrebbe usare un altro host. La preferenza per l’host è stata ignorata o rimossa, oppure non è stato possibile verificarla.")
    }
}

struct RouteSheet: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if let id = model.routeSession?.id, let panel = model.routePanel {
            RoutePanelView(panel: panel, l: model.l, routingWarning: model.routeSession?.routingWarning == true) { event in
                model.route(event, session: id, displayed: panel)
            }
            .id(id)
        }
    }
}

struct RoutePanelView: View {
    static let size = CGSize(width: 370, height: 410)
    static let inset: CGFloat = 18
    let panel: RoutePanel
    let l: L
    let routingWarning: Bool
    @State private var expanded: RouteDraft.Field?
    @State private var returningTo: RouteDraft.Field?
    @FocusState private var focusedField: RouteDraft.Field?
    @FocusState private var focusedOption: String?
    let send: (RouteEvent) -> Void

    init(panel: RoutePanel, l: L, expanded: RouteDraft.Field? = nil, routingWarning: Bool = false,
         send: @escaping (RouteEvent) -> Void) {
        self.panel = panel
        self.l = l
        self.routingWarning = routingWarning
        self._expanded = State(initialValue: expanded)
        self.send = send
    }

    private struct Option: Identifiable {
        let id: String
        let label: String
        var detail: String?
    }

    private func title(_ field: RouteDraft.Field) -> String {
        switch field {
        case .provider: return l("Provider", "Fornitore")
        case .model: return l("Model", "Modello")
        case .effort: return l("Thinking effort", "Impegno di ragionamento")
        }
    }

    // Display translations only. The order, supported values and default
    // always come from the selected model, including future effort IDs.
    func effort(_ id: String) -> String {
        switch id {
        case "default": return l("Provider default", "Predefinito del fornitore")
        case "none": return l("None", "Nessuno")
        case "minimal": return l("Minimal", "Minimo")
        case "low": return l("Low", "Basso")
        case "medium": return l("Medium", "Medio")
        case "high": return l("High", "Alto")
        case "xhigh": return l("Extra high", "Molto alto")
        case "max": return l("Maximum", "Massimo")
        default: return id
        }
    }

    private func options(_ field: RouteDraft.Field, _ draft: RouteDraft) -> [Option] {
        switch field {
        case .provider:
            return draft.picker.providers.map { provider in
                let duplicate = draft.picker.providers.contains { $0.id != provider.id && $0.name == provider.name }
                return Option(id: provider.id, label: provider.name, detail: duplicate ? provider.id : nil)
            }
        case .model:
            return (draft.provider?.models ?? []).map { Option(id: $0.id, label: $0.label, detail: $0.label == $0.id ? nil : $0.id) }
        case .effort:
            return (draft.model?.efforts ?? []).map { Option(id: $0, label: effort($0)) }
        }
    }

    private func selection(_ field: RouteDraft.Field, _ draft: RouteDraft) -> String? {
        switch field {
        case .provider: return draft.choice?.provider
        case .model: return draft.choice?.model
        case .effort: return draft.choice?.effort
        }
    }

    private func value(_ option: Option?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(option?.label ?? l("Choose a provider…", "Scegli un fornitore…"))
                .font(Theme.body(13, weight: .semibold)).foregroundStyle(Theme.ink)
            if let detail = option?.detail {
                Text(detail).font(Theme.body(11)).foregroundStyle(Theme.soft)
            }
        }
        .multilineTextAlignment(.leading)
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func field(_ field: RouteDraft.Field, _ draft: RouteDraft, confirmed: Bool) -> some View {
        let list = options(field, draft)
        let selected = list.first { $0.id == selection(field, draft) }
        let fixed = list.count == 1 && selected != nil
        let label = title(field)
        let row = Card(padding: 11) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(label).font(Theme.body(11.5)).foregroundStyle(Theme.soft)
                    Spacer()
                    if fixed {
                        Text(l("Fixed", "Fisso")).font(Theme.body(11)).foregroundStyle(Theme.soft)
                    } else if !confirmed {
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 11)).foregroundStyle(Theme.chestnut)
                    }
                }
                value(selected)
            }
            .contentShape(Rectangle())
        }
        if fixed || confirmed {
            row.accessibilityElement(children: .combine)
        } else {
            Button { expanded = field } label: { row }
                .buttonStyle(.plain)
                .focusable()
                .focused($focusedField, equals: field)
                .onMoveCommand { direction in
                    if direction == .down { expanded = field }
                }
                .onAppear {
                    if returningTo == field { focusedField = field; returningTo = nil }
                }
                .accessibilityLabel(label)
                .accessibilityValue([selected?.label ?? l("Choose a provider…", "Scegli un fornitore…"), selected?.detail]
                    .compactMap { $0 }.joined(separator: ", "))
                .keyboardShortcut(field == .provider ? "1" : field == .model ? "2" : "3", modifiers: .command)
                .id(field)
        }
    }

    private func back() {
        returningTo = expanded
        focusedOption = nil
        expanded = nil
    }

    /// Keep long, nearly identical IDs on separate wrapping lines. Only this
    /// part scrolls. Back, Cancel and Apply stay outside the scrolling region.
    @ViewBuilder private func choices(_ draft: RouteDraft, confirmed: Bool) -> some View {
        if let expanded, !confirmed {
            let list = options(expanded, draft)
            ForEach(list) { option in
                let selected = option.id == selection(expanded, draft)
                Button {
                    send(.select(expanded, option.id))
                    back()
                } label: {
                    Card(padding: 11) {
                        HStack {
                            value(option)
                            if selected { Image(systemName: "checkmark").foregroundStyle(Theme.chestnut) }
                        }.contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .focusable()
                .focused($focusedOption, equals: option.id)
                .keyboardShortcut(focusedOption == option.id ? .defaultAction : nil)
                .onMoveCommand { direction in
                    guard let index = list.firstIndex(where: { $0.id == option.id }),
                          direction == .up || direction == .down else { return }
                    let next = index + (direction == .down ? 1 : -1)
                    if list.indices.contains(next) { focusedOption = list[next].id }
                }
                .onAppear {
                    if selected || (draft.choice == nil && option.id == list.first?.id) { focusedOption = option.id }
                }
                .id(option.id)
            }
        } else {
            field(.provider, draft, confirmed: confirmed)
            if draft.choice != nil {
                field(.model, draft, confirmed: confirmed)
                field(.effort, draft, confirmed: confirmed)
            }
        }
    }

    private var message: String {
        switch panel {
        case .reading: return l("Reading providers…", "Lettura dei fornitori…")
        case .failed: return l("Couldn’t read the choices. Try again or open Settings.", "Impossibile leggere le opzioni. Riprova o apri le impostazioni.")
        case .changed: return l("Settings changed. Read the choices again before applying.", "Le impostazioni sono cambiate. Rileggi le opzioni prima di applicare.")
        case .busy: return l("Another change or sign-in is open. Check it in Providers.", "È in corso una modifica o un accesso. Controlla in Fornitori.")
        case .legacy, .legacyEmpty: return l("Update the Briglia engine to switch here. You can still manage providers or open full settings.",
                               "Aggiorna il motore di Briglia per cambiare da qui. Puoi comunque gestire i fornitori o aprire le impostazioni complete.")
        case .empty: return l("No providers available here yet.", "Ancora nessun fornitore disponibile qui.")
        case .sending: return l("Applying…", "Applicazione in corso…")
        case .checking: return l("The change is still unconfirmed. Wait a few minutes, then check the original request again.",
                                 "La modifica non è ancora confermata. Attendi qualche minuto, poi ricontrolla la richiesta iniziale.")
        case .waiting: return l("Change pending. It will take effect when {name} finishes the current task.",
                                "Modifica in attesa. Si applicherà quando {name} avrà finito il lavoro in corso.")
        case .cancelling: return l("Cancelling the change…", "Annullamento della modifica…")
        case .cancelFailed: return l("Couldn’t confirm the cancellation. Check the pending change again.",
                                     "Impossibile confermare l’annullamento. Ricontrolla la modifica in attesa.")
        case .refused: return l("Couldn’t apply this change. Read the latest choices and try again.",
                                "Impossibile applicare la modifica. Rileggi le opzioni aggiornate e riprova.")
        case .restart: return l("Restart Briglia before trying again.", "Riavvia Briglia prima di riprovare.")
        case .cancelled: return l("Change cancelled.", "Modifica annullata.")
        case .unconfirmed: return l("Couldn’t confirm the change. Check the current settings.", "Impossibile confermare la modifica. Controlla le impostazioni attuali.")
        case .ready, .applied: return ""
        }
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            if routingWarning {
                Text(l.routeWarning).font(Theme.body()).foregroundStyle(Theme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch panel {
            case .ready(let draft): choices(draft, confirmed: false)
            case .applied(let draft): choices(draft, confirmed: true)
            default:
                Text(message).font(Theme.body()).foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                switch panel {
                case .empty, .legacyEmpty:
                    Button(l("Add a provider", "Aggiungi un fornitore")) { send(.add) }.buttonStyle(Pill())
                case .reading, .sending, .cancelling:
                    ProgressView().controlSize(.small)
                default:
                    if case .waiting(let ticket?) = panel {
                        Button(l("Cancel the change", "Annulla la modifica")) { send(.cancelChange(ticket)) }
                            .buttonStyle(Pill(filled: false))
                    }
                    Button(l("Check again", "Controlla di nuovo")) { send(.refresh) }.buttonStyle(Pill(filled: false))
                }
                if panel == .legacy || panel == .legacyEmpty || panel == .failed || panel == .empty {
                    Button(l("Open full settings", "Apri le impostazioni complete")) { send(.fullSettings) }.buttonStyle(LinkStyle())
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var editing: Bool {
        if case .ready = panel { return true }
        return false
    }

    var header: some View {
        let heading: String
        if let expanded, editing { heading = title(expanded) }
        else if case .applied = panel { heading = l("Now in use", "Ora in uso") }
        else { heading = l("Provider and model", "Fornitore e modello") }
        return Text(heading).font(Theme.title(19)).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
    }

    var footer: some View {
        HStack(spacing: 10) {
            if expanded != nil && editing {
                Button(l("Back", "Indietro")) { back() }.buttonStyle(Pill(filled: false)).keyboardShortcut(.cancelAction)
                Spacer()
            } else {
                Button(l("Manage providers…", "Gestisci fornitori…")) { send(.manage) }.buttonStyle(LinkStyle())
                Spacer(minLength: 0)
                Button(editing ? l("Cancel", "Annulla") : l("Close", "Chiudi")) { send(.dismiss) }
                    .buttonStyle(Pill(filled: false)).keyboardShortcut(.cancelAction)
                if editing {
                    Button(l("Apply", "Applica")) { send(.apply) }.buttonStyle(Pill())
                        .keyboardShortcut(.defaultAction).disabled(!panel.canApply)
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header.frame(maxWidth: .infinity)
            ScrollViewReader { proxy in
                ScrollView {
                    content.padding(.horizontal, 2).padding(.vertical, 3)
                }
                .onChange(of: focusedOption) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
                .onChange(of: expanded) { previous, current in
                    if let previous, current == nil { proxy.scrollTo(previous) }
                }
            }
            footer
        }
        .padding(Self.inset)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Theme.paper)
        .tint(Theme.chestnut)
    }
}
