import HostKit
import SwiftUI

/// Mount one presentation after session.open using the same captured context.
/// Observe the session, replace on each new request and unmount on invalidation.
/// Use dismiss() for external close events too. It discards local edits and
/// cancels reads, but cannot undo a choice already sent.
/// The owner must revalidate on roster/authority changes and compare the
/// callback's request by identity before changing the presented sheet.
/// Both injected transports must enforce the captured binding at delivery.
struct AssistantPickerPanel: View {
    typealias Session = AssistantPickerSession
    typealias Draft = AssistantPickerDraft
    typealias Snapshot = AssistantPickerSnapshot

    @MainActor
    struct Presentation {
        let session: Session
        let request: Session.Request
        let l: L
        let computer: String
        let readHosts: Session.HostRead
        let choice: AssistantPickerChoice
        private let onDismiss: (Session.Request) -> Void
        private let onRefresh: (Session.Request) -> Void
        // A local window must reserve refresh and revoke before dismissal.
        // Session publication can synchronously reenter either button.
        struct Window {
            let current: () -> Bool
            let reserveRefresh: () -> Bool
            /// Why the last request of this kind changed nothing.
            let refusal: (AssistantCreationHost.Picker) -> AssistantPickerChoice.Refusal?
        }
        var window: Window?

        init?(session: Session, request: Session.Request, shown: Session.Context, lang: Lang,
              readHosts: @escaping Session.HostRead, transport: @escaping AssistantPickerChoice.Transport,
              onDismiss: @escaping (Session.Request) -> Void, onRefresh: @escaping (Session.Request) -> Void) {
            let target = request.binding.target
            guard session.state.request === request, shown.binding == request.binding,
                  shown.supportsPickerV2, shown.admitted, shown.grid.rows.count > 1,
                  shown.grid.rows.allSatisfy({ $0.id.installationID.utf8.elementsEqual(target.installationID.utf8) }),
                  let row = shown.grid.rows.first(where: {
                      $0.id.profileID.utf8.elementsEqual(target.profileID.utf8) &&
                      $0.id.generation.utf8.elementsEqual(target.generation.utf8)
                  }), row.canChooseProvider, !row.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            self.session = session
            self.request = request
            self.l = L(lang, name: row.name)
            self.computer = shown.grid.computer
            self.readHosts = readHosts
            self.choice = AssistantPickerChoice(transport: transport)
            self.onDismiss = onDismiss
            self.onRefresh = onRefresh
        }

        var title: String { l("AI for {name}", "AI per {name}") }
        var subtitle: String {
            let scope = l("Only for {name}", "Solo per {name}")
            return computer.isEmpty ? scope : scope + " · " + computer
        }
        var current: Bool { session.state.request === request && window?.current() != false }

        var canRefresh: Bool {
            guard current else { return false }
            switch session.choiceState {
            case .busy, .submitting: return false
            case .idle, .requiresRefresh: break
            }
            switch session.state {
            case .ready, .failed: return true
            default: return false
            }
        }

        @discardableResult
        func refresh() -> Task<Void, Never>? {
            guard canRefresh, window?.reserveRefresh() != false else { return nil }
            guard let job = session.refresh(request) else {
                if window != nil { onDismiss(request) }
                return nil
            }
            // Notify the owner about the retired request synchronously.
            // No completion callback may replace a subsequent presentation.
            onRefresh(request)
            return job
        }

        func dismiss() {
            guard current else { return }
            if window == nil { session.dismiss() }
            onDismiss(request)
        }

        var message: String? {
            guard current else { return l.aiUnreadable }
            switch session.state {
            case .loading: return l("Reading providers…", "Lettura dei fornitori…")
            case .failed:
                return window?.refusal(.read)?.text(l) ??
                    l("Couldn’t read the choices. Try again.", "Impossibile leggere le opzioni. Riprova.")
            case .ready(_, let picker):
                switch session.choiceState {
                case .busy: return l("Another change is in progress.", "È in corso un’altra modifica.")
                case .submitting: return l("Sending the change…", "Invio della modifica…")
                case .requiresRefresh(_, let outcome):
                    switch outcome {
                    case _ where outcome.changedNothing:
                        return l("The AI wasn't changed. Refresh and choose again.",
                                 "L'AI non è cambiata. Aggiorna e scegli di nuovo.")
                    case .unknown:
                        return l("The change may have gone through. Refresh to check before trying again.",
                                 "La modifica potrebbe essere riuscita. Aggiorna per verificare prima di riprovare.")
                    case .receipt(.applied):
                        return l("Saved. Refresh to see what’s in use.",
                                 "Salvato. Aggiorna per vedere cosa è in uso.")
                    case .receipt(.pending):
                        return l("Change pending. Refresh to check when it takes effect.",
                                 "Modifica in attesa. Aggiorna per verificare quando sarà attiva.")
                    case .receipt, .notChanged:
                        return l("Couldn’t confirm the change. Refresh the choices.",
                                 "Impossibile confermare la modifica. Aggiorna le opzioni.")
                    }
                case .idle:
                    if let refusal = window?.refusal(.choose) { return refusal.text(l) }
                }
                switch picker.change?.status {
                case .pending:
                    return l("The change will take effect when {name} finishes the current task.",
                             "La modifica si applicherà quando {name} avrà finito il lavoro in corso.")
                case .failed, .stale:
                    return l("The previous change didn’t take effect.", "La modifica precedente non è stata applicata.")
                default: return nil
                }
            default: return nil
            }
        }
    }

    private let panel: Presentation
    @ObservedObject private var session: Session

    init(_ panel: Presentation) {
        self.panel = panel
        session = panel.session
    }

    var body: some View {
        Group {
            if panel.current, case .ready = session.state {
                Ready(panel: panel).id(ObjectIdentifier(panel.request))
            } else {
                Sheet(panel: panel, session: session, display: nil)
            }
        }
        .padding(RoutePanelView.inset)
        .frame(minWidth: 280, idealWidth: RoutePanelView.size.width,
               minHeight: 240, idealHeight: RoutePanelView.size.height)
        .background(Theme.paper)
        .tint(Theme.chestnut)
    }

    // Create the draft once when this request becomes ready. A host lookup
    // can make constructing another draft impossible until the next read.
    private struct Ready: View {
        let panel: Presentation
        @StateObject private var editor: Editor

        init(panel: Presentation) {
            self.panel = panel
            _editor = StateObject(wrappedValue: Editor(panel))
        }

        var body: some View {
            if let draft = editor.draft {
                Content(panel: panel, session: panel.session, editor: editor, draft: draft)
            } else {
                Sheet(panel: panel, session: panel.session, display: nil)
            }
        }
    }

    private struct Content: View {
        let panel: Presentation
        @ObservedObject var session: Session
        @ObservedObject var editor: Editor
        @ObservedObject var draft: Draft

        var body: some View {
            Sheet(panel: panel, session: session, display: editor.display)
        }
    }

    private struct Sheet: View {
        let panel: Presentation
        @ObservedObject var session: Session
        let display: Display?
        private var l: L { panel.l }

        var body: some View {
            VStack(spacing: 12) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(verbatim: panel.title).font(Theme.title(19)).accessibilityAddTraits(.isHeader)
                        Text(verbatim: panel.subtitle).font(Theme.body(12)).foregroundStyle(Theme.soft)
                        if let message = panel.message {
                            Text(verbatim: message).font(Theme.body(weight: .medium))
                        }
                        if let display {
                            Fields(display: display, l: l)
                        } else if panel.current, case .ready = session.state {
                            Text(l.aiUnreadable + l(" Refresh to try again.", " Aggiorna per riprovare."))
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(2)
                }
                .scrollBounceBehavior(.basedOnSize)
                footer
            }
            .foregroundStyle(Theme.ink)
        }

        private var footer: some View {
            let editing = display?.menu.canEdit == true && display?.draft.picker.providers.isEmpty == false
            return HStack(spacing: 8) {
                if panel.canRefresh {
                    Button(l("Refresh", "Aggiorna")) { panel.refresh() }
                        .buttonStyle(LinkStyle()).keyboardShortcut("r", modifiers: .command)
                }
                Spacer(minLength: 0)
                Button(editing ? l("Cancel", "Annulla") : l("Close", "Chiudi")) { panel.dismiss() }
                    .buttonStyle(Pill(filled: false)).keyboardShortcut(.cancelAction)
                    .disabled(!panel.current)
                if let display, editing {
                    // Return in the model field must never activate Apply.
                    Button(l("Apply", "Applica")) { display.apply() }
                        .buttonStyle(Pill()).disabled(!display.canApply)
                }
            }
        }
    }
}
