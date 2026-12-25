import AppKit
import HostKit
import SwiftUI

struct AssistantLocalDeletionSheet: View {
    @ObservedObject var panel: AssistantLocalDeletion
    let lang: Lang
    private var l: L { L(lang) }

    var warning: String {
        l("Deleting this assistant stops its current task and permanently deletes its private memory, reminders, automations and settings from this computer. You can’t undo this.",
          "L’eliminazione interrompe il lavoro in corso e cancella definitivamente da questo computer la memoria privata, i promemoria, le automazioni e le impostazioni dell’assistente. Non puoi annullare questa operazione.")
    }

    var kept: String {
        l("What it wrote to your other assistants stays, and so do your files, accounts and the chats on your phones.",
          "Quello che ha scritto agli altri assistenti resta, e restano anche i tuoi file, gli account e le chat sui tuoi telefoni.")
    }

    var deleteLabel: String { l("Delete ", "Elimina ") + panel.row.name }

    var message: String? {
        if panel.saving { return savingMessage }
        switch panel.phase {
        case .loading: return l("Checking assistant…", "Verifica dell’assistente…")
        case .review: return nil
        case .authenticating: return l("Confirm with Touch ID or your password…", "Conferma con Touch ID o con la password…")
        case .confirm: return l("Confirm permanent deletion.", "Conferma l’eliminazione definitiva.")
        case .checking: return l("Checking the assistant list…", "Verifica dell’elenco degli assistenti…")
        case .submitting: return l("Deleting… If you close now, check the assistant list.",
                                   "Eliminazione in corso… Se chiudi ora, controlla l’elenco degli assistenti.")
        case .unavailable: return l("Settings unavailable. Check the assistant list.",
                                    "Impostazioni non disponibili. Controlla l’elenco degli assistenti.")
        case .denied: return l("You didn't confirm. Nothing was deleted.",
                               "Non hai confermato. Non è stato eliminato nulla.")
        case .applied: return L(lang, name: panel.row.name)("{name} was deleted.", "{name} è stato eliminato.")
        case .refused(.stopFailed): return l("Couldn’t stop the assistant. Nothing was deleted.",
                                             "Impossibile fermare l’assistente. Non è stato eliminato nulla.")
        case .refused(.stale), .refused(.conflict):
            return l("The assistant list changed. Nothing was deleted.",
                     "L’elenco degli assistenti è cambiato. Non è stato eliminato nulla.")
        case .refused(.busy): return l.computerBusy
        case .refused(.phoneReset): return l.phoneReset
        case .refused(.restartFirst): return l.restartFirst
        case .refused: return l("The assistant couldn't be deleted. Close this page and try again.",
                                "Non è stato possibile eliminare l'assistente. Chiudi questa pagina e riprova.")
        case .unconfirmed:
            return L(lang, name: panel.row.name)(
                "The deletion isn't confirmed yet. If {name} is still in the list, delete it again.",
                "L'eliminazione non è ancora confermata. Se {name} è ancora nell'elenco, eliminalo di nuovo.")
        case .closed: return nil
        }
    }

    var hint: String? {
        if panel.waiting { return l.notAnswering }
        guard panel.phase == .confirm, panel.listChanged else { return nil }
        return l("The assistant list changed. Nothing was deleted. Check the name, then confirm again.",
                 "L’elenco degli assistenti è cambiato. Non è stato eliminato nulla. Controlla il nome, poi conferma di nuovo.")
    }

    private var savingMessage: String? {
        switch panel.phase {
        case .submitting: return l("Saving… If you close now, the change may still go through.",
                                   "Salvataggio… Se chiudi ora, la modifica potrebbe comunque riuscire.")
        case .applied: return l("Saved.", "Salvato.")
        case .refused(.nameTaken): return l.nameTaken
        case .refused(.characterTaken): return l.characterTaken
        case .refused(.stale), .refused(.conflict):
            return l("The assistant list changed. Nothing was saved.",
                     "L’elenco degli assistenti è cambiato. Non è stato salvato nulla.")
        case .refused(.busy): return l.computerBusy
        case .refused(.phoneReset): return l.phoneReset
        case .refused(.restartFirst): return l.restartFirst
        case .refused: return l("Nothing was changed. Close this page and try again.",
                                "Non è cambiato nulla. Chiudi questa pagina e riprova.")
        case .closed: return nil
        default: return l("The change couldn’t be confirmed. Check the assistant list.",
                          "Modifica non confermata. Controlla l’elenco degli assistenti.")
        }
    }

    private var done: Bool { panel.phase == .applied }

    /// What has left can't be cancelled any more, only left alone.
    var leaveLabel: String {
        panel.phase.finished || panel.phase == .submitting ? l("Close", "Chiudi") : l("Cancel", "Annulla")
    }

    var body: some View {
        VStack(spacing: 16) {
            if done {
                if panel.saving {
                    AssistantEnding(character: panel.character, title: panel.name, text: message)
                } else {
                    AssistantEnding(character: panel.row.character, title: message ?? "")
                }
            } else {
                Text(l("Assistant settings", "Impostazioni dell’assistente"))
                    .font(Theme.body(14, weight: .semibold)).accessibilityAddTraits(.isHeader)
                ScrollView {
                    if panel.phase == .review { editor } else { status }
                }
                .scrollBounceBehavior(.basedOnSize)
                // Each page begins at its top.
                .id(panel.phase == .review)
                // Beside the buttons. Inside, it can be out of sight.
                if let hint {
                    Text(verbatim: hint).font(Theme.body(12.5)).foregroundStyle(Theme.warn)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 12) {
                if !done {
                    Button(leaveLabel) { panel.close() }
                        .buttonStyle(Pill(filled: false)).keyboardShortcut(.cancelAction)
                }
                Spacer(minLength: 0)
                if done {
                    DoneButton(l: l) { panel.close() }
                } else if panel.phase == .review {
                    Button(l("Save", "Salva")) { panel.save() }
                        .buttonStyle(Pill()).keyboardShortcut(.defaultAction).disabled(!panel.canSave || panel.pressing != nil)
                } else if panel.phase == .confirm {
                    Button(role: .destructive) { panel.confirm() } label: {
                        Text(verbatim: deleteLabel).lineLimit(nil).multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .buttonStyle(Pill(danger: true)).disabled(panel.pressing != nil)
                    .accessibilityLabel(Text(verbatim: deleteLabel))
                }
            }
        }
        .font(Theme.body(14)).foregroundStyle(Theme.ink)
        .padding(20)
        .frame(minWidth: 340, idealWidth: 460, minHeight: 340, idealHeight: 530)
        .background(Theme.paper)
        .background { SheetWindow(panel: panel).allowsHitTesting(false) }
        .onDisappear { panel.close() }
    }

    private var status: some View {
        VStack(spacing: 12) {
            AssistantStill(character: panel.saving ? panel.character : panel.row.character, side: 92)
            Text(verbatim: panel.saving ? panel.name : panel.row.name).font(Theme.title(25).weight(.semibold))
            if let computer = panel.computer {
                Text(verbatim: computer).foregroundStyle(Theme.soft)
            }
            if !panel.phase.finished && !panel.saving && panel.computer != nil {
                Card {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(verbatim: warning)
                        Text(verbatim: kept).foregroundStyle(Theme.soft)
                    }
                    .multilineTextAlignment(.leading)
                }
            }
            if let message {
                Text(verbatim: message).font(Theme.body(14, weight: .medium))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
    }

    var nameText: Binding<String> {
        Binding(get: { panel.name }, set: { panel.name = $0 })
    }

    private var editor: some View {
        VStack(spacing: 14) {
            if let computer = panel.computer {
                Text(verbatim: computer).font(Theme.body(14, weight: .semibold)).foregroundStyle(Theme.soft)
            }
            AssistantIdentityFields(l: l, characters: panel.characters, character: panel.character,
                                    name: nameText, issue: panel.nameIssue,
                                    pick: { panel.pick($0) })
            if panel.canDelete {
                Button(role: .destructive) { panel.requestAuthentication(l) } label: {
                    Label(l("Delete assistant…", "Elimina assistente…"), systemImage: "trash")
                }
                .buttonStyle(Pill(danger: true)).disabled(panel.pressing != nil)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(4)
    }

    private struct SheetWindow: NSViewRepresentable {
        let panel: AssistantLocalDeletion

        func makeNSView(context: Context) -> Observer {
            let view = Observer(frame: .zero)
            view.panel = panel
            return view
        }
        func updateNSView(_ view: Observer, context: Context) {}

        final class Observer: NSView {
            weak var panel: AssistantLocalDeletion?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                let center = NotificationCenter.default
                center.removeObserver(self)
                guard let panel else { return }
                guard let window, panel.window == nil || panel.window === window else { return panel.close() }
                panel.window = window
                for name in [NSWindow.willCloseNotification, NSWindow.willBeginSheetNotification,
                             NSWindow.didResignKeyNotification, NSWindow.didMiniaturizeNotification] {
                    center.addObserver(self, selector: #selector(lost(_:)), name: name, object: window)
                }
            }

            @objc private func lost(_ note: Notification) {
                guard note.name == NSWindow.didResignKeyNotification else { panel?.close(); return }
                panel?.lostFocus()
            }
        }
    }
}
