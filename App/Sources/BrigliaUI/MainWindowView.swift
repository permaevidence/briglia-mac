import HostKit
import SwiftUI

/// The main window (plan §21.4): the assistant, the button, the state in
/// words, an optional update, at most one banner and the two settings rows.
public struct MainWindowView: View {
    var face: MainFace
    var lang: Lang
    var question: Question?
    var model: AppModel?
    private let creation: AssistantCreationPanel?
    private let deletion: AssistantLocalDeletion?
    private let localPicker: AssistantLocalPicker?
    private let localRequest: AssistantPickerSession.Request?
    let assistants: AssistantGridInput?
    var breeSide = BreeTile.defaultSide
    var previewFrame: CGImage?
    var perform: (Action) -> Void
    var answer: (Action?) -> Void
    var openSettings: () -> Void
    @State private var notices: CGFloat = 0

    public init(face: MainFace, lang: Lang, question: Question? = nil, model: AppModel? = nil,
                assistants: AssistantGridInput? = nil, perform: @escaping (Action) -> Void = { _ in },
                answer: @escaping (Action?) -> Void = { _ in }, openSettings: @escaping () -> Void = {}) {
        self.model = model
        self.creation = model?.localEntry?.panel
        self.deletion = model?.localEntry?.deletion
        self.localPicker = model?.localEntry?.picker
        self.localRequest = localPicker?.panel?.request
        self.assistants = assistants
        self.face = face; self.lang = lang; self.question = question; self.perform = perform; self.answer = answer; self.openSettings = openSettings
    }

    /// The intrinsic stack is also measured by the layout tests at the window width.
    var contents: some View {
        let l = L(lang, name: face.name)
        let compact = face.banner != nil || face.update != nil
        let creates = offersNewAssistant
        // During an update and until a waiting restart, the button waits in its place and says so.
        let later = creates || face.hasExtras || !["5", "6"].contains(face.row) ? nil : face.hint
        return VStack(spacing: 0) {
            HStack {
                Spacer()
                Button(action: openSettings) {
                    Image(systemName: "gearshape").font(.system(size: 14)).foregroundStyle(Theme.soft)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(l("Settings", "Impostazioni"))
            }
            .padding(.horizontal, 16).padding(.top, 12)

            BreeTile(side: breeSide, model: model, image: previewFrame, character: face.character)
                .padding(.top, compact ? -14 : 2)
            Group {
                if creates && model?.needsNewerBriglia != true { nameButton } else { Text(face.name).font(Theme.title(19)).foregroundStyle(Theme.ink) }
            }
            .padding(.top, compact ? 4 : 8)

            PowerButton(look: face.button, label: face.buttonLabel) { perform(face.press) }
                .disabled(face.hasExtras && face.press == .none)
                .padding(.top, compact ? 4 : 12)

            Text(face.title).font(Theme.title(21)).foregroundStyle(Theme.ink).multilineTextAlignment(.center)
                .padding(.top, compact ? 5 : 14).padding(.horizontal, 24)
                .accessibilityAddTraits(.isHeader)
            if !face.line.isEmpty || face.lineAction != nil {
                HStack(spacing: 4) {
                    Text(face.line).font(Theme.body(12.5)).foregroundStyle(Theme.soft).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if let action = face.lineAction {
                        Text("·").foregroundStyle(Theme.faint)
                        Button(action.label) { perform(action.action) }.buttonStyle(LinkStyle())
                    }
                }
                .padding(.top, 8).padding(.horizontal, 30)
            }

            if let update = face.update {
                UpdateRowView(row: update) { perform(.update($0)) }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(Theme.cream, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.horizontal, 22).padding(.top, 12)
            }

            Spacer(minLength: 10)

            VStack(spacing: 12) {
                if let banner = face.banner { BannerView(banner, perform: perform) }
                Card(padding: 0) {
                    VStack(spacing: 0) {
                        row(l("Provider", "Fornitore"), face.provider, action: providerPressed)
                        Rectangle().fill(Theme.line).frame(height: 1).padding(.horizontal, 14)
                        row(l("Talk to it from", "Gli parli da"), face.talk) { perform(.pair) }
                    }
                }
            }
            .padding(.horizontal, 22).padding(.bottom, creates || later != nil ? 6 : 22)
            if creates || later != nil {
                HStack(spacing: 10) {
                    NewAssistantButton(l: l, action: creates ? newAssistant : nil).fixedSize()
                    if let later {
                        Text(later).font(Theme.body(12)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22).padding(.bottom, 8)
            }
        }
    }

    func providerPressed() { perform(face.providerAction) }

    /// Name and character of the only assistant, opened from its name as on a tile.
    var assistantSettings: (() -> Void)? {
        guard question == nil, !face.hasExtras else { return nil }
        return model?.localEntry?.gear(name: face.name, character: face.character)
    }

    private var nameButton: some View {
        let l = L(lang, name: face.name)
        let label = l("Settings for {name}", "Impostazioni di {name}")
        let action = assistantSettings
        return Button { action?() } label: {
            HStack(spacing: 5) {
                Text(face.name).font(Theme.title(19)).foregroundStyle(Theme.ink)
                Image(systemName: "gearshape").font(.system(size: 11)).foregroundStyle(Theme.soft)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(label).help(label)
        .keyboardShortcut("1", modifiers: .command)
        .disabled(action == nil)
    }

    var offersNewAssistant: Bool { !face.hasExtras && model?.offersNewAssistant == true }

    /// The menu bar's "New assistant", from a window that is already open.
    var newAssistant: (() -> Void)? {
        guard let start = model?.newAssistantPress else { return nil }
        return { start({}) }
    }

    var grid: AssistantGridInput? {
        guard let assistants, assistants.snapshot.rows.count > 1 else { return nil }
        return assistants
    }

    var tiles: AssistantGridView? {
        guard let grid else { return nil }
        let settings = question == nil ? model?.localEntry?.settings(for: grid.snapshot) : nil
        let provider = question == nil ? model?.localEntry?.provider(for: grid, lang: lang) : nil
        var extras: [Int: () -> Void] = [:]
        if provider != nil {
            for index in grid.snapshot.rows.indices.dropFirst() {
                extras[index] = model?.localEntry?.provider(for: grid, lang: lang, index: index)
            }
        }
        return AssistantGridView(input: grid, face: face, lang: lang, perform: perform, openSettings: openSettings,
                                 localCreation: model?.newAssistantFooter(for: grid), localSettings: settings ?? [:],
                                 gears: question == nil ? model?.localEntry?.gears(for: grid.snapshot) ?? [:] : [:],
                                 localProvider: provider, extraProviders: extras,
                                 pickers: question == nil ? model?.localEntry?.pickers(for: grid, lang: lang) ?? [:] : [:],
                                 // The same pairing page as "Talk to it from" in the one-assistant window.
                                 localPhones: model == nil ? nil : { perform(.pair) },
                                 localRetry: model?.windowRetry(for: grid), asking: question != nil,
                                 noticed: { notices = $0 })
    }

    var localPickerPresented: Binding<Bool> {
        let entry = model?.localEntry
        return Binding(get: { [weak entry, weak localPicker, localRequest] in
            localRequest != nil && entry?.picker === localPicker && localPicker?.panel?.request === localRequest
        }, set: { [weak entry, weak localPicker, localRequest] presented in
            guard !presented, let localPicker, entry?.picker === localPicker,
                  localPicker.panel?.request === localRequest else { return }
            localPicker.close()
        })
    }

    var deletionPresented: Binding<Bool> {
        let entry = model?.localEntry
        return Binding(get: { [weak entry, weak deletion] in
            deletion != nil && entry?.deletion === deletion
        }, set: { [weak entry, weak deletion] presented in
            if !presented, let deletion, entry?.deletion === deletion { deletion.close() }
        })
    }

    /// What the list says about the assistant of this name.
    func listed(_ name: String) -> AssistantGridSnapshot.State? {
        grid?.snapshot.rows.first { $0.name == name }?.state.current(at: Driver.monotonicSeconds())
    }

    var creationPresented: Binding<Bool> {
        let entry = model?.localEntry
        let panel = creation
        return Binding(get: { [weak entry, weak panel] in
            panel != nil && entry?.panel === panel
        }, set: { [weak entry, weak panel] presented in
            if !presented, let panel, entry?.panel === panel { panel.close() }
        })
    }

    public var body: some View {
        let session = model?.routeSession?.id
        // Keep one sheet presenter mounted across the first solo-to-grid change.
        ZStack {
            if let tiles {
                tiles.disabled(question != nil || localPicker != nil)
                    .accessibilityHidden(question != nil || localPicker != nil)
            } else {
                MainWindowFit { contents }
                    .disabled(face.hasExtras && question != nil)
                    .accessibilityHidden(face.hasExtras && question != nil)
            }
        }
        .background(Theme.paper)
        .background {
            if let entry = model?.localEntry { LocalCreationWindow(entry: entry).allowsHitTesting(false) }
            if model?.live == true { GridWindowSize(grid: grid?.snapshot, notices: notices).allowsHitTesting(false) }
        }
        .overlay {
            if let question {
                Theme.dim
                if grid != nil {
                    ViewThatFits(in: .vertical) {
                        QuestionSheet(question, answer: answer).fixedSize()
                        ScrollView(.vertical) {
                            QuestionSheet(question, answer: answer).fixedSize()
                                .frame(maxWidth: .infinity)
                        }
                    }
                } else {
                    QuestionSheet(question, answer: answer)
                }
            }
        }
        .sheet(isPresented: Binding(get: { session != nil }, set: { presented in
            if !presented, let model, model.routeSession?.id == session { model.routeSession = nil }
        })) {
            if let model { RouteSheet(model: model) }
        }
        // A form that waits for the old page to be gone opens then.
        .sheet(isPresented: creationPresented, onDismiss: { model?.localEntry?.windowChanged() }) {
            if let creation {
                AssistantCreationSheet(panel: creation, lang: lang, state: listed(creation.draft.trimmed),
                                       again: { model?.localEntry?.again(creation) })
            }
        }
        .sheet(isPresented: deletionPresented) {
            if let deletion {
                AssistantLocalDeletionSheet(panel: deletion, lang: lang)
                    .id(ObjectIdentifier(deletion))
            }
        }
        .sheet(isPresented: localPickerPresented) {
            if let localPicker {
                AssistantLocalPicker.Sheet(owner: localPicker).id(ObjectIdentifier(localPicker))
            }
        }
    }

    private func row(_ title: String, _ value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title).font(Theme.body(12.5, weight: .semibold)).foregroundStyle(Theme.ink)
                Spacer(minLength: 8)
                Text(value).font(Theme.body(12.5)).foregroundStyle(Theme.soft).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.faint)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Keep the usual size and the rows pinned to the bottom. If translated copy,
/// a banner and an update row need more room, add just the measured excess.
private struct MainWindowFit: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let base = Theme.mainSize
        let needed = subviews[0].sizeThatFits(ProposedViewSize(width: base.width, height: nil))
        return CGSize(width: base.width, height: max(base.height, ceil(needed.height)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

/// The same compact control in both windows. VoiceOver gets one element,
/// with the status as its label and the button title as its value.
struct UpdateRowView: View {
    let row: UpdateRow
    let send: (UpdateCommand) -> Void

    private var line: some View {
        Text(row.line).font(Theme.body(12.5)).foregroundStyle(row.warning ? Theme.warn : Theme.ink)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        if let button = row.button {
            HStack(spacing: 10) {
                line
                Button(button.title) { send(button.command) }
                    .buttonStyle(Pill(small: true))
                    .keyboardShortcut(nil)
            }
            .accessibilityRepresentation {
                Button(button.title) { send(button.command) }
                    .accessibilityLabel(row.line)
                    .accessibilityValue(button.title)
                    .disabled(button.disabled)
            }
            .disabled(button.disabled)
        } else {
            line
        }
    }
}

public enum Questions {
    /// The exchange is finished. Only opening the installed copy needs another try.
    public static func openAgain(_ l: L, restored: Bool) -> Question {
        let title = restored
            ? l("The previous version of Briglia for Mac was restored.", "Briglia per Mac è tornato alla versione precedente.")
            : l("Briglia for Mac was updated.", "Briglia per Mac è stato aggiornato.")
        return Question(title: title, text: l("Open it again to finish.", "Riaprilo per completare l'operazione."),
                        confirm: l("Open again", "Riapri"), cancel: l("Quit", "Esci"), action: .openAgain)
    }

    /// Neither copy could be identified. The window offers no further operation on them.
    public static func updateDamaged(_ l: L) -> Question {
        Question(title: l("The app's update was interrupted and could not be finished.",
                          "L'aggiornamento dell'app si è interrotto e non è stato possibile completarlo."),
                 text: l("Download Briglia for Mac again from briglia.dev.", "Scarica di nuovo Briglia per Mac da briglia.dev."),
                 confirm: "", cancel: l("Close", "Chiudi"), action: .none)
    }

    /// A form about the assistants went away while its change was on the way, for example because Briglia was turned off.
    static func unproven(_ l: L) -> Question {
        Question(title: l("The change couldn't be confirmed.", "La modifica non è confermata."),
                 text: l("Check the assistant list before trying again.",
                         "Controlla l'elenco degli assistenti prima di riprovare."),
                 confirm: "", cancel: l("Close", "Chiudi"), action: .none)
    }

    /// A page about the assistants had to close by itself.
    static func pageClosed(_ l: L, gone: Bool, updating: Bool, unchanged: Bool) -> Question {
        let reason = gone
            ? l("{name} is no longer in the assistant list.", "{name} non è più nell'elenco degli assistenti.")
            : updating
            ? l("Briglia is being updated. Open the page again after the update.",
                "Briglia si sta aggiornando. Riapri la pagina dopo l'aggiornamento.")
            : l("Briglia was turned off or started again, or is busy with something else. Open the page again when it is on.",
                "Briglia è stato spento o riavviato, oppure sta facendo altro. Riapri la pagina quando è acceso.")
        return Question(title: l("This page was closed.", "Questa pagina è stata chiusa."),
                        text: reason + (unchanged ? l(" Nothing was changed.", " Non è cambiato nulla.") : ""),
                        confirm: "", cancel: l("Close", "Chiudi"), action: .none)
    }

    /// §8.5: any step of [Update] failed.
    public static func updateFailed(_ l: L) -> Question {
        Question(title: l("The update could not be installed.", "Non è stato possibile installare l'aggiornamento."),
                 text: l("Your current version keeps working.", "La versione attuale continua a funzionare."),
                 confirm: l("OK", "OK"), cancel: l("Close", "Chiudi"), action: .none)
    }

    public static func updateFirst(_ l: L) -> Question {
        Question(title: l("Update Briglia first.", "Prima aggiorna Briglia."),
                 text: l("After the update you can add other assistants here.", "Dopo l'aggiornamento potrai aggiungere qui altri assistenti."),
                 detail: l("You find the update in Settings.", "Trovi l'aggiornamento nelle Impostazioni."),
                 confirm: "", cancel: l("Close", "Chiudi"), action: .none)
    }

    /// Off while a task runs asks once (plan §21.4).
    public static func busy(_ l: L, instance: String?) -> Question {
        Question(title: l("{name} is in the middle of a task.", "{name} sta svolgendo un lavoro."),
                 text: l("Turn it off anyway? The task stops.", "Spegnerlo comunque? Il lavoro si interrompe."),
                 confirm: l("Turn off", "Spegni"), cancel: l("Cancel", "Annulla"), action: .stop(instance: instance, confirmed: true))
    }

    /// The same for several assistants, which Off turns off together. `working`: the names, where the list knows them.
    /// `certain`: false when one of them could not be read.
    static func busy(_ l: L, instance: String?, working: [String], certain: Bool) -> Question {
        var q = busy(L(l.lang, name: working.first ?? l.name), instance: instance)
        if working.count != 1 {
            q.title = certain || !working.isEmpty ? l("There is work in progress.", "C'è un lavoro in corso.")
                : l("An assistant may still be working.", "Un assistente potrebbe essere ancora al lavoro.")
        }
        q.text = l("Turn all assistants off anyway? Work in progress stops.",
                   "Spegnere comunque tutti gli assistenti? Il lavoro in corso si interrompe.")
        return q
    }

    /// A first press of On on an adopted install whose checks are satisfied (plan §21.2.3).
    public static func firstStart(_ l: L) -> Question {
        Question(title: l("Turn Briglia on in the background?", "Accendere Briglia in background?"),
                 text: l("This app keeps it running in the background and starts it when you log in. You talk to it from your iPhone or Telegram.",
                         "Questa app lo tiene in funzione in background e lo avvia quando accedi. Gli parli dal tuo iPhone o da Telegram."),
                 confirm: l("Turn on", "Accendi"), cancel: l("Cancel", "Annulla"), action: .start)
    }

    public static func noChannel(_ l: L) -> Question {
        Question(title: l("No way to talk to Briglia yet", "Ancora nessun modo per parlare con Briglia"),
                 text: l("Briglia has no phone or Telegram to talk through, and in the background there is no Terminal window to talk in.",
                         "Briglia non ha un telefono né Telegram con cui parlare, e in background non c'è una finestra del Terminale in cui farlo."),
                 detail: l("Pair your iPhone or Telegram first.", "Prima abbina il tuo iPhone o Telegram."),
                 confirm: l("Pair…", "Abbina…"), cancel: l("Cancel", "Annulla"), action: .pair)
    }

    public static func notKnown(_ l: L) -> Question {
        Question(title: l("Briglia could not read its pairing data", "Briglia non è riuscito a leggere i dati di abbinamento"),
                 text: l("Nothing was started. Try again in a moment.", "Non è stato avviato nulla. Riprova tra poco."),
                 confirm: l("Try again", "Riprova"), cancel: l("Cancel", "Annulla"), action: .start)
    }

    /// A conditional Off that Briglia could not store: the user may confirm it, and then the starter stores it itself.
    /// `anyway`: the pending Stop this is about ("Turn off anyway" that could not be saved); it is confirmed by that
    /// operation's id. Otherwise the confirmation names the Briglia the refused Stop was about.
    public static func couldNotSave(_ l: L, instance: String?, anyway: String? = nil) -> Question {
        Question(title: l("{name} could not save that it should turn off.", "{name} non è riuscito a salvare che deve spegnersi."),
                 text: l("It is still on. Turn it off anyway? A task in progress stops.", "È ancora acceso. Spegnerlo comunque? Un lavoro in corso si interrompe."),
                 confirm: l("Turn off anyway", "Spegni comunque"), cancel: l("Cancel", "Annulla"),
                 action: anyway.map { .turnOffAnyway(id: $0) } ?? .stop(instance: instance, confirmed: true))
    }

    /// The starter could not store the request (a first On, a move). Nothing was started or changed.
    public static func notSaved(_ l: L, again: Action?) -> Question {
        Question(title: l("Briglia could not save this", "Briglia non è riuscito a salvare"),
                 text: l("Nothing was changed. This Mac's disk may be full, or Briglia's folder cannot be written.",
                         "Non è stato modificato nulla. Il disco di questo Mac potrebbe essere pieno, oppure la cartella di Briglia non è scrivibile."),
                 confirm: again == nil ? l("OK", "OK") : l("Try again", "Riprova"), cancel: l("Close", "Chiudi"), action: again ?? .none)
    }

    /// A start that would have lost the tool folders {name} used in Terminal.
    public static func toolFolders(_ l: L) -> Question {
        Question(title: l("{name} was not turned on", "{name} non è stato acceso"),
                 text: l("Briglia could not read the tool folders {name} used in Terminal. Nothing was started, so that they are not lost.",
                         "Briglia non è riuscito a leggere le cartelle degli strumenti che {name} usava nel Terminale. Non è stato avviato nulla, per non perderle."),
                 confirm: l("Try again", "Riprova"), cancel: l("Close", "Chiudi"), action: .start)
    }

    /// Nothing was done, because it can't be told who runs the other assistants.
    static func othersNotChecked(_ l: L) -> Question {
        Question(title: l("Nothing was changed", "Non è stato modificato nulla"),
                 text: l("Briglia can't check the other assistants right now. Try again in a moment. If that doesn't help, restart this Mac.",
                         "Al momento Briglia non riesce a controllare gli altri assistenti. Riprova tra un momento. Se non basta, riavvia questo Mac."),
                 confirm: "", cancel: l("Close", "Chiudi"), action: .none)
    }

    /// The app's background part gave no answer to a request.
    public static func noAnswer(_ l: L) -> Question {
        Question(title: l("Briglia's background part did not answer", "La parte in background di Briglia non ha risposto"),
                 text: l("This app could not confirm whether your request was carried out. The window shows what {name} is doing now.",
                         "Questa app non ha potuto confermare se la richiesta è stata eseguita. La finestra mostra che cosa sta facendo {name} adesso."),
                 confirm: l("OK", "OK"), cancel: l("Close", "Chiudi"), action: .none)
    }

    public static func couldNotOpen(_ l: L) -> Question {
        Question(title: l("The full settings did not open", "Le impostazioni complete non si sono aperte"),
                 text: l("{name} did not give this app the link to its settings page.", "{name} non ha fornito a questa app il collegamento alla pagina delle impostazioni."),
                 confirm: l("Try again", "Riprova"), cancel: l("Close", "Chiudi"), action: .openFullSettings)
    }

    /// The move (plan §21.2.1).
    public static func move(_ l: L, instance: String) -> Question {
        Question(title: l("Run {name} in the background?", "Eseguire {name} in background?"),
                 text: l("Right now it runs in a Terminal window and stops when that window closes. This app can keep it running in the background and start it when you log in.",
                         "Ora è in esecuzione in una finestra del Terminale e si ferma quando la chiudi. Questa app può tenerlo in funzione in background e avviarlo quando accedi."),
                 detail: l("{name} restarts once. Your conversation is kept. From then on you talk to it from your iPhone or Telegram, not in that window. It keeps the tool folders it used in Terminal; other settings your Terminal adds are not carried over.",
                           "{name} si riavvia una volta. La conversazione resta. Da quel momento gli parli dal tuo iPhone o da Telegram, non in quella finestra. Mantiene le cartelle degli strumenti che usava nel Terminale; le altre impostazioni aggiunte dal Terminale non vengono trasferite."),
                 confirm: l("Run in the background", "Esegui in background"), cancel: l("Not now", "Non ora"), action: .move(instance: instance))
    }

    public static func moveBusy(_ l: L, instance: String) -> Question {
        Question(title: l("{name} is in the middle of something.", "{name} è nel mezzo di un lavoro."),
                 text: l("It will move when it is idle.", "Si sposterà quando sarà libero."),
                 confirm: l("Move when idle", "Sposta quando è libero"), cancel: l("Cancel", "Annulla"), action: .moveWhenIdle(instance: instance))
    }

    // MARK: Stop using the app (Beta B design §7.1)

    public static func stopUsingApp(_ l: L, others: Bool = false) -> Question {
        Question(title: l("Stop using the app?", "Smettere di usare l'app?"),
                 text: others
                    ? l("Your assistants will be turned off and will no longer start when you log in. Their memory, settings and keys stay on this Mac. You can use them from Terminal, or open this app again later.",
                        "I tuoi assistenti verranno spenti e non partiranno più quando accedi. Memoria, impostazioni e chiavi restano su questo Mac. Puoi usarli dal Terminale, o riaprire questa app più avanti.")
                    : l("{name} will be turned off and will no longer start when you log in. Its memory, settings and keys stay on this Mac. You can use it from Terminal, or open this app again later.",
                         "{name} verrà spento e non partirà più quando accedi. Memoria, impostazioni e chiavi restano su questo Mac. Puoi usarlo dal Terminale, o riaprire questa app più avanti."),
                 confirm: l("Stop using the app", "Smetti di usare l'app"), cancel: l("Cancel", "Annulla"), action: .stopUsingApp)
    }

    /// The leave could not even be recorded: nothing was done.
    public static func leaveNotSaved(_ l: L) -> Question {
        Question(title: l("Nothing was changed", "Non è stato modificato nulla"),
                 text: l("The app could not save that you are stopping using it, so it did nothing. This Mac's disk may be full.",
                         "L'app non è riuscita a salvare che smetti di usarla, quindi non ha fatto nulla. Il disco di questo Mac potrebbe essere pieno."),
                 confirm: l("Try again", "Riprova"), cancel: l("Close", "Chiudi"), action: .stopUsingApp)
    }

    /// The finished leave could not be put away (the app's small file, or its record, could not be written).
    public static func leaveNotFinished(_ l: L) -> Question {
        Question(title: l("The app could not finish this", "L'app non è riuscita a concludere"),
                 text: l("You stopped using the app, but it could not save that. This Mac's disk may be full. Try again.",
                         "Hai smesso di usare l'app, ma non è riuscita a salvarlo. Il disco di questo Mac potrebbe essere pieno. Riprova."),
                 confirm: l("OK", "OK"), cancel: l("Close", "Chiudi"), action: .none)
    }

    /// The result sheet: done, with the install's actual path. It lies over the window's own line, so it says itself
    /// who is still open.
    public static func leaveDone(_ l: L, path: String, others: Bool = false, open: [String] = []) -> Question {
        Question(title: l("You stopped using the app", "Hai smesso di usare l'app"), text: LeaveRules.stillOpen(l, open) ?? "",
                 detail: l("To remove this app, drag it to the Trash.", "Per rimuovere questa app, trascinala nel Cestino."),
                 confirm: l("Quit the app", "Esci dall'app"), cancel: l("Close", "Chiudi"), action: .leaveQuit,
                 commands: LeaveRules.terminalCommands(path: path, l: l, others: others))
    }

    /// The result sheet: what is left, with its action ("label", "starter", "briglia").
    public static func leaveLeft(_ l: L, left: [String]) -> Question {
        var q = Question(title: l("Something is still running", "Qualcosa è ancora in esecuzione"),
                         text: LeaveRules.describe(left, l: l).joined(separator: "\n\n"),
                         confirm: l("Check again", "Verifica di nuovo"), cancel: l("Close", "Chiudi"), action: .leaveCheckAgain)
        if left.contains("label") { q.alternatives = [Banner.Extra(label: l("Open Login Items", "Apri Elementi login"), action: .openLoginItems)] }
        return q
    }
}
