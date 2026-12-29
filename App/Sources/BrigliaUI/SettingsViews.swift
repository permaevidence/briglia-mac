import SwiftUI
import HostKit

public enum SettingsPane: String, CaseIterable, Sendable { case general, channels, providers, keys, permissions, advanced }

/// Everything the Settings window shows, as plain values.
public struct SettingsState: Equatable, Sendable {
    public var pane: SettingsPane
    public var name: String
    // General
    public var keepAwake: Bool
    /// `working`, `off`, `failed`, `could_not_check`, `starts_when_on`.
    public var keepAwakeState: String
    public var keepAwakeEditable: Bool
    public var laptop: Bool
    public var version: String?
    // iPhone & Telegram
    public var channels = ChannelList()
    // API keys
    public var agentMail: AgentMail
    // Permissions
    public var access: AccessProbe.State?
    public var unavailable: [String]
    public var background: BackgroundItem
    // Advanced
    public var toolFolders: ToolFolders?
    public var toolFoldersChanged: Bool
    public var shellResult: String?
    public var canRestart: Bool
    /// The Documents folder, as the app last found it (full access covers it).
    public var documents: DocumentsAccess
    /// "Stop using the app": the leave's phase while one is under way or finished (`not_known` when its record cannot be
    /// read), and whether one can be begun now (the adopted Briglia is known and none is under way).
    public var leaving: String?
    public var canLeave: Bool
    /// There are several assistants, and "Stop using the app" is about all of them.
    var others = false
    /// The names of those still open in a Terminal window of their own at the end of it.
    var stillOpen: [String] = []
    // Providers (Beta B design §5, plan §21.5)
    public var providers = ProvidersPane()
    // Updates (Beta B design §8.3–§8.5)
    /// This app's own version.
    public var appVersion: String
    /// The last check's result, the starter's or the window's.
    public var update: UpdateNotice?
    public var updateChecking: Bool
    public var updateInstalling = false
    public var updateReopening = false
    public var keptPrevious = false
    /// The release offered now (checked less than a day ago, above every build that ran here), and its digest.
    public var updateOffered: String?
    public var updateDigest: String?
    public var updateSelection: UpdateSelection?
    public var updateMessage: String?
    /// The last check could not begin (its order could not be had): Settings says the check failed.
    public var updateCouldNotCheck: Bool
    public var updateUpToDate = false
    public var updateEngineOnly = false
    var unified: UnifiedUpdate?
    var engineCheckedAt: Date?
    var needsNewerHost = false

    func updateRow(_ l: L) -> UpdateRow? {
        leaving == nil ? unified?.row(l) : nil
    }

    public struct AgentMail: Equatable, Sendable {
        /// The last four characters of the saved key, or nil when none is saved. Unknown: `known == false`.
        public var last4: String?
        public var known: Bool
        public var inbox: String?
        public var editing: Bool
        public var key: String
        /// nil, `checking` (can still be cancelled), `saving`, `rejected`, `failed`, `saved_now`, `saved_idle`, `saved_unchecked`, `saved_unchecked_idle`,
        /// `removing`, `removed`, `removed_idle`.
        public var status: String?
        public var assistantOn: Bool
        public init(last4: String? = nil, known: Bool = true, inbox: String? = nil, editing: Bool = false, key: String = "", status: String? = nil,
                    assistantOn: Bool = false) {
            self.last4 = last4; self.known = known; self.inbox = inbox; self.editing = editing; self.key = key; self.status = status
            self.assistantOn = assistantOn
        }
    }

    public init(pane: SettingsPane, name: String, keepAwake: Bool = true, keepAwakeState: String = "working", keepAwakeEditable: Bool = true,
                laptop: Bool = false, version: String? = nil, agentMail: AgentMail = AgentMail(), access: AccessProbe.State? = .full,
                unavailable: [String] = [], background: BackgroundItem = .enabled, toolFolders: ToolFolders? = nil,
                toolFoldersChanged: Bool = false, shellResult: String? = nil, canRestart: Bool = false, documents: DocumentsAccess = .unknown,
                leaving: String? = nil, canLeave: Bool = false, appVersion: String = Flavor.displayVersion(), update: UpdateNotice? = nil,
                updateChecking: Bool = false, updateOffered: String? = nil, updateDigest: String? = nil, updateCouldNotCheck: Bool = false) {
        self.pane = pane; self.name = name; self.keepAwake = keepAwake; self.keepAwakeState = keepAwakeState
        self.keepAwakeEditable = keepAwakeEditable; self.laptop = laptop; self.version = version; self.agentMail = agentMail
        self.access = access; self.unavailable = unavailable; self.background = background; self.toolFolders = toolFolders
        self.toolFoldersChanged = toolFoldersChanged; self.shellResult = shellResult; self.canRestart = canRestart
        self.documents = documents
        self.leaving = leaving; self.canLeave = canLeave
        self.appVersion = appVersion; self.update = update; self.updateChecking = updateChecking; self.updateOffered = updateOffered
        self.updateDigest = updateDigest; self.updateCouldNotCheck = updateCouldNotCheck
    }
}

public enum SettingsEvent: Equatable, Sendable {
    case pane(SettingsPane), keepAwake(Bool), language(Lang)
    /// Settings › iPhone & Telegram: the pairing window, on its list or on one of its two ways.
    case channels(PairingStart)
    case agentMailEdit, agentMailKey(String), agentMailSave, agentMailCancel, agentMailRemove, openAgentMail
    /// The Settings window was closed.
    case closed
    case openPrivacySettings, openLoginItems
    case allowDocuments, openDocumentsSettings
    case readShell, restart, openFullSettings, showLog
    /// Settings › Advanced › Stop using the app: the question is asked over the main window (Beta B design §7.1).
    case stopUsingApp
    /// Settings › Providers.
    case provider(ProviderEvent)
    /// The Settings window appeared.
    case opened
    /// Settings › General › Updates (Beta B design §8.5). [Update] carries the release it showed.
    case checkForUpdates, installUpdate(digest: String?, selection: UpdateSelection? = nil), cancelUpdate(id: String)
}

public struct SettingsView: View {
    var state: SettingsState
    var lang: Lang
    var send: (SettingsEvent) -> Void
    var checkReference: Date?
    public static let size = CGSize(width: 600, height: 430)

    public init(state: SettingsState, lang: Lang, send: @escaping (SettingsEvent) -> Void = { _ in }) {
        self.state = state; self.lang = lang; self.send = send
    }
    private var l: L { L(lang, name: state.name) }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                tab(.general, "gearshape", l("General", "Generali"))
                tab(.channels, "iphone", l("iPhone & Telegram", "iPhone e Telegram"))
                tab(.providers, "sparkles", l("Providers", "Fornitori"))
                tab(.keys, "key", l("API keys", "Chiavi API"))
                tab(.permissions, "lock.shield", l("Permissions", "Permessi"))
                tab(.advanced, "wrench.and.screwdriver", l("Advanced", "Avanzate"))
            }
            .padding(.top, 14).padding(.bottom, 10)
            Rectangle().fill(Theme.line).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch state.pane {
                    case .general: general
                    case .channels: ChannelsPaneView(list: state.channels, l: l) { send(.channels($0)) }
                    case .providers: ProvidersPaneView(pane: state.providers, lang: lang, name: state.name) { send(.provider($0)) }
                    case .keys: keys
                    case .permissions: permissions
                    case .advanced: advanced
                    }
                }
                .padding(22)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Theme.paper)
        .onAppear { send(.opened) }
        .overlay {
            if let sheet = state.providers.sheet {
                ZStack {
                    Theme.dim
                    ScrollView {
                        ProviderSheetView(sheet: sheet, status: state.providers.status, canRestart: state.providers.canRestart,
                                          signInAssistant: state.providers.signInAssistant, signInBlocked: state.providers.signInBlocked,
                                          lang: lang, name: state.name) { send(.provider($0)) }
                            .padding(20)
                    }
                    .frame(width: 440, height: 380)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.paper))
                    .overlay(alignment: .topTrailing) {
                        if !sheet.busy {
                            Button { send(.provider(.close)) } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)) }
                                .buttonStyle(.plain).foregroundStyle(Theme.soft).padding(12)
                        }
                    }
                }
            }
        }
    }

    private func tab(_ pane: SettingsPane, _ symbol: String, _ title: String) -> some View {
        Button { send(.pane(pane)) } label: {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 17))
                Text(title).font(Theme.body(11, weight: .medium)).lineLimit(1).fixedSize()
            }
            .foregroundStyle(state.pane == pane ? Theme.chestnut : Theme.soft)
            .padding(.horizontal, 6).frame(minWidth: 84).frame(height: 46)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(state.pane == pane ? Theme.cream : .clear))
            // Without it a click between the icon and the word does nothing.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func heading(_ text: String) -> some View { Text(text).font(Theme.body(13, weight: .semibold)).foregroundStyle(Theme.ink) }

    /// A check's time, short, in this Mac's own way.
    /// A time in the window's own language, with this Mac's region for its order and clock.
    static func when(_ date: Date, lang: Lang) -> String {
        let region = Locale.current.region?.identifier ?? (lang == .it ? "IT" : "GB")
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: Locale(identifier: "\(lang.rawValue)_\(region)")))
    }
    private func note(_ text: String, warn: Bool = false) -> some View {
        Text(text).font(Theme.body(11.5)).foregroundStyle(warn ? Theme.warn : Theme.soft).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: General

    @ViewBuilder private var general: some View {
        updatesCard
        Card {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    heading(l("Keep this Mac awake while {name} is on", "Tieni attivo questo Mac mentre {name} è acceso"))
                    Spacer()
                    Switch(isOn: Binding(get: { state.keepAwake }, set: { send(.keepAwake($0)) }),
                           label: l("Keep this Mac awake while {name} is on", "Tieni attivo questo Mac mentre {name} è acceso"), enabled: state.keepAwakeEditable)
                }
                switch state.keepAwakeState {
                case "working": note(l("Working", "Attivo"))
                case "off": note(l("Off. This Mac may go to sleep while {name} is on, and {name} stops until it wakes.",
                                   "Disattivato. Questo Mac potrebbe andare in stop mentre {name} è acceso, e {name} si ferma finché non si riattiva."))
                case "failed": note(l("Could not turn on", "Attivazione non riuscita"), warn: true)
                case "starts_when_on": note(l("Starts when {name} is turned on", "Si attiva quando accendi {name}"))
                case "not_saved": note(l("The change could not be saved. Try again.", "Non è stato possibile salvare la modifica. Riprova."), warn: true)
                default: note(l("Could not check", "Verifica non riuscita"))
                }
                if !state.keepAwakeEditable { note(l("Update Briglia to change this.", "Aggiorna Briglia per modificare questa opzione.")) }
                if state.laptop {
                    note(l("On a MacBook, closing the lid can still put it to sleep, and {name} with it. Keeping it awake with the lid closed needs power and an external display.",
                           "Su un MacBook, chiudere lo schermo può comunque mandarlo in stop, e {name} con lui. Per tenerlo attivo a schermo chiuso servono l'alimentazione e un monitor esterno."))
                }
            }
        }
        Card {
            HStack {
                heading(l("Language", "Lingua"))
                Spacer()
                ForEach(Lang.allCases, id: \.self) { code in
                    Button(code == .en ? "English" : "Italiano") { send(.language(code)) }.buttonStyle(Pill(filled: code == lang, small: true))
                }
            }
        }
    }

    enum UpdateStatusLine {
        case row(UpdateRow)
        case note(String, warn: Bool = false)
        case checked(String, help: String)

        var text: String {
            switch self {
            case .row(let row): return row.line
            case .note(let text, _), .checked(let text, _): return text
            }
        }
    }

    private func checked(_ part: String, _ date: Date?) -> UpdateStatusLine {
        let when = date.map { date in
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = Locale(identifier: lang.rawValue)
            return formatter.localizedString(for: date, relativeTo: checkReference ?? Date())
        }
        let text = when.map { l("Last checked \($0)", "Ultimo controllo \($0)") } ?? l("Not checked yet.", "Non ancora controllato.")
        return .checked("\(part) · \(text)", help: date.map { Self.when($0, lang: lang) } ?? text)
    }

    // Every status below the version and Check now, in display order.
    var updateStatusLines: [UpdateStatusLine] {
        var lines: [UpdateStatusLine] = []
        let row = state.updateRow(l)
        if let row { lines.append(.row(row)) }
        if state.leaving == nil && state.unified?.damaged == true {
            lines.append(.note(Questions.updateDamaged(l).text, warn: true))
        }
        if state.leaving == nil && state.unified?.checkFailed == true && row?.line != l.checkFailed {
            lines.append(.note(l.checkFailed, warn: true))
        }
        if let update = state.update, update.kind == .offer, let version = update.version {
            lines.append(.note(l("The last check found version \(version).", "L'ultimo controllo ha trovato la versione \(version).")))
        }
        lines.append(checked(l("App", "App"), state.update?.checkedAt))
        lines.append(checked(l("Engine", "Motore"), state.engineCheckedAt))
        if state.keptPrevious {
            lines.append(.note(l("Briglia kept the previous copy because it could not confirm its identity.",
                                 "Briglia ha conservato la copia precedente perché non ha potuto verificarne l’identità."), warn: true))
        }
        if state.update?.clockBehind == true {
            lines.append(.note(l("Check this Mac's date and time.", "Controlla la data e l'ora di questo Mac."), warn: true))
        }
        return lines
    }

    var updatesCard: some View {
        let lines = updateStatusLines
        return Card {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        heading(l("Updates", "Aggiornamenti"))
                        Text(l.macVersion(state.appVersion)).font(Theme.title(17)).foregroundStyle(Theme.ink)
                    }
                    Spacer()
                    if state.leaving == nil {
                        Button(state.updateChecking ? l("Checking…", "Controllo…") : l("Check now", "Controlla ora")) { send(.checkForUpdates) }
                            .buttonStyle(Pill(filled: false))
                            .disabled(state.updateChecking || state.updateInstalling || state.updateReopening || state.unified?.busy == true)
                    }
                }
                ForEach(lines.indices, id: \.self) { index in
                    switch lines[index] {
                    case .row(let row): UpdateRowView(row: row) { send($0.event) }
                    case .note(let text, let warn): note(text, warn: warn)
                    case .checked(let text, let help): note(text).help(help)
                    }
                }
            }
        }
    }

    // MARK: API keys

    @ViewBuilder private var keys: some View {
        let mail = state.agentMail
        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    heading("AgentMail")
                    Spacer()
                    if !mail.known { note(l("Not known yet", "Non ancora noto")) }
                    else if let last4 = mail.last4 {
                        Text("••••\u{2009}\(last4)").font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.soft)
                    } else { note(l("Not added", "Non aggiunta")) }
                }
                note(l("{name}'s own email address. With its own inbox it never reads or sends from your real email.",
                       "L'indirizzo email di {name}. Con una casella tutta sua non legge e non invia mai dalla tua vera email."))
                if let inbox = mail.inbox, mail.last4 != nil { note(inbox) }
                if mail.editing {
                    SecretField(text: Binding(get: { mail.key }, set: { send(.agentMailKey($0)) }), placeholder: "am_…")
                        .disabled(mail.status == "checking" || mail.status == "saving")
                    HStack {
                        Button(l("Get a key at agentmail.to ›", "Ottieni una chiave su agentmail.to ›")) { send(.openAgentMail) }.buttonStyle(LinkStyle())
                        Spacer()
                        // While the save itself runs it can no longer be withdrawn.
                        Button(l("Cancel", "Annulla")) { send(.agentMailCancel) }.buttonStyle(Pill(filled: false, small: true)).disabled(mail.status == "saving")
                        Button(l("Save", "Salva")) { send(.agentMailSave) }.buttonStyle(Pill(small: true))
                            .disabled(mail.key.count < 8 || mail.status == "checking" || mail.status == "saving")
                    }
                } else if mail.known {
                    HStack {
                        Spacer()
                        if mail.last4 != nil {
                            Button(l("Remove", "Rimuovi")) { send(.agentMailRemove) }.buttonStyle(Pill(filled: false, small: true)).disabled(mail.status == "removing")
                            Button(l("Replace", "Sostituisci")) { send(.agentMailEdit) }.buttonStyle(Pill(small: true)).disabled(mail.status == "removing")
                        } else {
                            Button(l("Add", "Aggiungi")) { send(.agentMailEdit) }.buttonStyle(Pill(small: true))
                        }
                    }
                }
                switch mail.status {
                case "checking": note(l("Checking the key…", "Verifica della chiave…"))
                case "rejected": note(l("AgentMail did not accept this key.", "AgentMail non ha accettato questa chiave."), warn: true)
                case "failed": note(l("The change could not be saved. Try again.", "Non è stato possibile salvare la modifica. Riprova."), warn: true)
                case "saved_now": note(l("Saved. {name} uses it from now on.", "Salvata. {name} la usa da subito."))
                case "saved_idle": note(l("Saved. {name} starts using it as soon as it is idle.", "Salvata. {name} inizierà a usarla appena sarà libero."))
                case "saved_unchecked": note(l("Saved. AgentMail could not be reached to check it once more; {name} tries again by itself.",
                                               "Salvata. Non è stato possibile raggiungere AgentMail per un'ulteriore verifica; {name} riproverà da solo."))
                case "saved_unchecked_idle": note(l("Saved. {name} starts using it as soon as it is idle. AgentMail could not be reached to check it once more; {name} tries again by itself.",
                                                    "Salvata. {name} inizierà a usarla appena sarà libero. Non è stato possibile raggiungere AgentMail per un'ulteriore verifica; {name} riproverà da solo."))
                case "saving": note(l("Saving…", "Salvataggio…"))
                case "removing": note(l("Removing…", "Rimozione…"))
                case "removed": note(l("Removed.", "Rimossa."))
                case "removed_idle": note(l("It will be removed as soon as {name} is idle. Until then {name} still uses this address.",
                                            "Sarà rimossa appena {name} sarà libero. Fino ad allora {name} usa ancora questo indirizzo."))
                default: EmptyView()
                }
            }
        }
        note(l("Keys go straight into Briglia's own storage on this Mac. This app shows only their last four characters and never keeps them. Your AI provider's keys are in the full settings for now.",
               "Le chiavi vanno direttamente nell'archivio di Briglia su questo Mac. Questa app mostra solo gli ultimi quattro caratteri e non le conserva. Le chiavi del tuo fornitore di AI per ora sono nelle impostazioni complete."))
        Button(l("Open full settings", "Apri impostazioni complete")) { send(.openFullSettings) }.buttonStyle(Pill(filled: false, small: true))
    }

    // MARK: Permissions

    @ViewBuilder private var permissions: some View {
        Card {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    heading(l("Access to your files", "Accesso ai tuoi file"))
                    Spacer()
                    switch state.access {
                    case .full?: note(l("Full access", "Accesso completo"))
                    case .partial?: note(l("Some protected folders", "Alcune cartelle protette"))
                    case .notDetected?: note(l("Not detected yet", "Non ancora rilevato"))
                    case .couldNotCheck?: note(l("Could not check", "Verifica non riuscita"), warn: true)
                    case nil: note(l("Checking…", "Verifica…"))
                    }
                }
                note(l("With full access Briglia can reach your protected folders without macOS asking about each one.",
                       "Con l'accesso completo Briglia può raggiungere le tue cartelle protette senza che macOS chieda per ciascuna."))
                if !state.unavailable.isEmpty { note(l("Not available now: ", "Non disponibili ora: ") + state.unavailable.joined(separator: " · ")) }
                if state.access != .full {
                    HStack { Spacer(); Button(l("Give full access", "Concedi accesso completo")) { send(.openPrivacySettings) }.buttonStyle(Pill(small: true)) }
                }
            }
        }
        Card {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    heading(l("Documents folder", "Cartella Documenti"))
                    Spacer()
                    if state.access == .full {
                        note(l("Covered by full access", "Coperta dall'accesso completo"))
                    } else {
                        switch state.documents {
                        case .allowed: note(l("Allowed", "Consentita"))
                        case .refused: note(l("Not allowed", "Non consentita"), warn: true)
                        case .asking: note(l("Waiting for your answer…", "In attesa della tua risposta…"))
                        case .unknown: note(l("Not asked yet", "Non ancora chiesta"))
                        }
                    }
                }
                note(l("Where Briglia keeps the projects it works on: Documents › Briglia.",
                       "Dove Briglia tiene i progetti su cui lavora: Documenti › Briglia."))
                if state.access != .full, state.documents == .unknown {
                    HStack { Spacer(); Button(l("Allow…", "Consenti…")) { send(.allowDocuments) }.buttonStyle(Pill(small: true)) }
                } else if state.access != .full, state.documents == .refused {
                    note(l("Under Files and Folders, turn on Documents for Briglia.", "In File e cartelle, attiva Documenti per Briglia."))
                    HStack { Spacer(); Button(l("Open System Settings", "Apri Impostazioni di Sistema")) { send(.openDocumentsSettings) }.buttonStyle(Pill(small: true)) }
                }
            }
        }
        Card {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    heading(l("Run in the background", "Esecuzione in background"))
                    Spacer()
                    note(state.background == .enabled ? l("Allowed", "Consentita")
                         : (state.background == .requiresApproval ? l("Turned off in System Settings", "Disattivata in Impostazioni di Sistema") : l("Checking…", "Verifica…")),
                         warn: state.background == .requiresApproval)
                }
                if state.background == .requiresApproval {
                    HStack { Spacer(); Button(l("Open Login Items", "Apri Elementi login")) { send(.openLoginItems) }.buttonStyle(Pill(small: true)) }
                }
            }
        }
    }

    // MARK: Advanced

    var terminalProgramsSummary: String {
        let folders = state.toolFolders
        let count = (folders?.ran.entries.count ?? 0) + (folders?.shell.entries.count ?? 0)
        if count == 0 {
            return l("{name} looks for programs in the standard folders.", "{name} cerca i programmi nelle cartelle standard.")
        }
        let folderCount = count == 1 ? l("\(count) folder", "\(count) cartella") : l("\(count) folders", "\(count) cartelle")
        return l("{name} uses the same programs you have in Terminal (\(folderCount)).",
                 "{name} usa gli stessi programmi che hai nel Terminale (\(folderCount)).")
    }

    @ViewBuilder private var advanced: some View {
        if state.version != nil || state.needsNewerHost {
            Card {
                VStack(alignment: .leading, spacing: 7) {
                    if let version = state.version { heading(l.engineVersion(version)) }
                    if state.needsNewerHost { note(l.needsNewerHost) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        Card {
            VStack(alignment: .leading, spacing: 7) {
                heading(l("Programs from Terminal", "Programmi del Terminale"))
                note(terminalProgramsSummary)
                note(l("Installed something new? Refresh the list.", "Hai installato qualcosa di nuovo? Aggiorna l’elenco."))
                if state.toolFoldersChanged { note(l("Briglia can’t find some folders on the list.", "Briglia non trova alcune cartelle dell’elenco.")) }
                switch state.shellResult {
                case nil: EmptyView()
                case "ok"?: note(l("List refreshed. {name} will use it next time it starts.", "Elenco aggiornato. {name} lo userà al prossimo avvio."))
                case "not_saved"?: note(l("Briglia couldn’t save the new list. Nothing changed. Try again.",
                                          "Briglia non è riuscito a salvare il nuovo elenco. Non è cambiato nulla. Riprova."), warn: true)
                case "unsupported_shell"?: note(l("Refreshing the list only works with zsh or bash.", "Puoi aggiornare l’elenco solo con zsh o bash."), warn: true)
                default: note(l("Briglia couldn’t refresh the list. Try again.", "Briglia non è riuscito ad aggiornare l’elenco. Riprova."), warn: true)
                }
                Text(l("Refreshing runs your shell’s start-up files once, just like opening a new Terminal window. Briglia keeps only the list of folders.",
                       "Quando aggiorni l’elenco, Briglia esegue una volta i file di avvio della shell, come quando apri una nuova finestra del Terminale. Conserva solo l’elenco delle cartelle."))
                    .font(Theme.body(10.5)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    if state.canRestart { Button(l("Restart {name}", "Riavvia {name}")) { send(.restart) }.buttonStyle(Pill(filled: false, small: true)) }
                    Button(l("Refresh list", "Aggiorna elenco")) { send(.readShell) }.buttonStyle(Pill(small: true))
                }
            }
        }
        Card {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    heading(l("Full settings", "Impostazioni complete"))
                    note(l("Providers, phones, Telegram and everything else, in the browser.", "Fornitori, telefoni, Telegram e tutto il resto, nel browser."))
                }
                Spacer()
                Button(l("Open", "Apri")) { send(.openFullSettings) }.buttonStyle(Pill(filled: false, small: true))
            }
        }
        Card {
            HStack {
                heading(l("Show the log", "Mostra il registro"))
                Spacer()
                Button(l("Open", "Apri")) { send(.showLog) }.buttonStyle(Pill(filled: false, small: true))
            }
        }
        Card {
            VStack(alignment: .leading, spacing: 7) {
                heading(l("Stop using the app", "Smetti di usare l'app"))
                switch state.leaving {
                case nil:
                    note(state.others
                         ? l("Turns your assistants off and stops them from starting when you log in. Their memory, settings and keys stay on this Mac, and they still work from Terminal.",
                             "Spegne i tuoi assistenti e impedisce loro di partire quando accedi. Memoria, impostazioni e chiavi restano su questo Mac, e funzionano ancora dal Terminale.")
                         : l("Turns {name} off and stops it from starting when you log in. Its memory, settings and keys stay on this Mac, and it still works from Terminal.",
                           "Spegne {name} e gli impedisce di partire quando accedi. Memoria, impostazioni e chiavi restano su questo Mac, e funziona ancora dal Terminale."))
                case "done"?:
                    note(l("Done.", "Fatto.") + " " + LeaveRules.doneLine(l, others: state.others, open: state.stillOpen))
                case "failed"?, "not_known"?:
                    note(l("Not finished. The main window says what is left.", "Non concluso. La finestra principale dice che cosa resta."), warn: true)
                default:
                    note(l("Under way. The main window shows how it goes.", "In corso. La finestra principale mostra come procede."))
                }
                HStack {
                    Spacer()
                    Button(l("Stop using the app…", "Smetti di usare l'app…")) { send(.stopUsingApp) }
                        .buttonStyle(Pill(filled: false, small: true)).disabled(!state.canLeave)
                }
            }
        }
    }
}
