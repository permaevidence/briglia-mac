import SwiftUI
import HostKit

/// The "Add a provider" flow (plan §21.5): the chooser, then OpenRouter or your own server. The same flow is the
/// Provider step of setup. The key typed here stays in this value only: it is sent on `setup-api`'s input and cleared.
public struct ProviderSheet: Equatable, Sendable {
    public enum Page: Equatable, Sendable { case choose, openrouter, server, chatgpt, voiceImages }
    public var page: Page = .choose
    /// The first provider on this Mac: it is saved as the one in use, OpenRouter with the CLI's quick-setup model.
    public var first: Bool = false
    /// Replacing the key of the saved OpenRouter provider (its model stays).
    public var replacing: Bool = false
    public var key: String = ""
    /// nil, `checking`, `saving`, `looking`, or an error code (`refused`, `no_credit`, `offline`, `save_failed`, ...).
    public var status: String?
    /// The CLI's own words for an error, shown in the details.
    public var reason: String?
    public var model: String?
    public var otherModel: String = ""
    public var serverName: String = ""
    public var serverAddress: String = ""
    public var serverModels: [String]?
    public var useResponses: Bool = false
    /// After a save, from a fresh read only: "The key works. Model: {model}, hosted by {host}." (OpenRouter).
    public var savedModel: String?
    public var savedHost: ProviderStatus.HostChoice?
    public var savedHostNames: [String] = []
    public var saved: Bool = false
    /// The save whose confirmation made this sheet saved: a later read's model and host are shown only for it (B3a round
    /// 3, finding 2).
    public var savedFor: String?
    /// A save whose reply never came: its id, asked about by [Check again]; Save stays off meanwhile.
    public var pendingRequest: String?
    /// An earlier setup save this initial key form is reconciling after a relaunch.
    var recoveringRequest: String?
    /// Briglia could not confirm whether this sheet's save was made: the form is over for the rest of its life (only
    /// Done), whatever is typed into it afterwards (round 2, finding 2).
    public var ended: Bool = false
    /// The OpenRouter key added after Sign in with ChatGPT (§21.5.2a): saved without becoming the one in use.
    public var afterChatGPT: Bool = false
    /// After that save, from the read that follows it (B3b round 1, note): `readBack` nil while it runs, `done` or
    /// `failed`, or in setup `conflict` for a settled save with different settings.
    public var readBack: String?
    public var mediaVia: String?
    public var chatgptInUse: Bool?
    public var signIn = SignIn()
    public init(page: Page = .choose, first: Bool = false, replacing: Bool = false) { self.page = page; self.first = first; self.replacing = replacing }

    public var busy: Bool {
        status == "checking" || status == "saving" || status == "looking"
            || ["starting", "finishing", "cancelling"].contains(signIn.phase ?? "")
    }
    var needsSetupReadBack: Bool { saved && page != .server && readBack != "done" }
    var canRetryReadBack: Bool { readBack == "failed" || readBack == "conflict" }
    // The voice and images offer (including Skip) belongs only to an unsubmitted form.
    var canGoBackInSetup: Bool { !busy && pendingRequest == nil && !(afterChatGPT && (saved || ended)) }
    /// The model the save will name.
    public var chosenModel: String? {
        if model == ProviderSheet.otherModelTag { return otherModel.trimmingCharacters(in: .whitespaces).isEmpty ? nil : otherModel.trimmingCharacters(in: .whitespaces) }
        return model
    }
    public static let otherModelTag = "\u{0}other"
}

public enum ProviderEvent: Equatable, Sendable {
    case add, close, back, refresh
    case choose(ProviderSheet.Page)
    case openOpenRouter
    case key(String), model(String?), otherModel(String)
    case saveOpenRouter, checkSaved
    case serverName(String), serverAddress(String), quickFill(String), lookForModels, responses(Bool), saveServer
    /// Rows of the pane.
    case use(String), remove(String), replaceKey(String)
    case cancelChange(String, request: ProviderRequest? = nil)
    case restart, openFullSettings
    /// Sign in with ChatGPT (plan §21.5.2) and the optional OpenRouter key after it (§21.5.2a).
    case signIn, cancelSignIn, signInLate, signInPaste(String), sendPaste, startAgain
    case savedAccount(ChatGPTAccount), differentAccount(ChatGPTAccount), recoverAccount(ChatGPTAccount)
    case confirmAccountSwitch(ChatGPTAccount)
    case addVoiceKey, skipVoiceKey
    /// A sign-in child left by an earlier run of the app: cancelled, if it can be told to be that child.
    case cancelEarlierSignIn
}

/// The Providers pane (plan §21.5): what the CLI reports, and what can be done with it here.
public struct ProvidersPane: Equatable, Sendable {
    /// nil until read; `readFailed` when it could not be.
    public var status: ProviderStatus?
    public var readFailed = false
    /// Row ids whose change has no known outcome yet ("Checking…"), and the ids of adds not in the list yet.
    public var checking: Set<String> = []
    public var adding: [String] = []
    /// A change was sent or settled and no list was read since; or a change is open (sent, unanswered or waiting).
    public var stale = false
    public var open = false
    /// The app's own record of open changes could not be read: no change is offered until it can be (round 2, finding 4).
    public var journalUnreadable = false
    /// Only the journal error offers deferral. Keep checking a known unanswered
    /// request by its id and let any save or sign-in already under way finish.
    var canDeferProviderSetup: Bool {
        guard journalUnreadable, let sheet, !sheet.busy, sheet.pendingRequest == nil,
              !sheet.ended, sheet.signIn.phase == nil, sheet.page != .voiceImages else { return false }
        return !sheet.saved || (sheet.needsSetupReadBack && sheet.canRetryReadBack)
    }
    var needsProviderCheck: Bool { stale || open || status?.canSave != true }
    var signInAssistant: String?
    var signInBlocked: Bool { needsProviderCheck || readFailed }
    func restartChoice(wanted: Int?) -> SignIn.BrowserStart? {
        guard let wanted, wanted != 0, let sheet, sheet.page == .chatgpt,
              sheet.signIn.attempt == wanted, sheet.signIn.phase == nil, sheet.signIn.proposal == nil,
              !signInBlocked, sheet.signIn.start.matches(status?.chatgptAccount, assistant: signInAssistant) else { return nil }
        return sheet.signIn.start
    }
    var setupSignInRetry: ProviderEvent? {
        if sheet?.signIn.stoppingUnrecordedChild == true { return nil }
        return needsProviderCheck || sheet?.status == "earlier_sign_in" ? .refresh : .signIn
    }
    var canReselectProvider: Bool {
        guard let sheet, sheet.afterChatGPT, sheet.saved, sheet.readBack == "conflict" else { return false }
        return !needsProviderCheck && (status?.openRouter == nil || status?.chatGPTInUse != true)
    }
    /// Tickets whose cancellation is under way.
    public var cancelling: Set<String> = []
    var routeRequest: ProviderRequest?
    var routeStatusCurrent = false

    func concernsRoute(_ ticket: String) -> Bool {
        guard let routeRequest else { return false }
        if routeRequest.ticket == ticket { return true }
        guard case .list(let rows)? = status?.pending else { return false }
        return rows.contains { $0.ticket == ticket && $0.requestID == routeRequest.id }
    }

    func canCancel(_ ticket: String) -> Bool {
        guard !cancelling.contains(ticket), !journalUnreadable else { return false }
        guard concernsRoute(ticket), let request = routeRequest else { return true }
        guard routeStatusCurrent, !stale, !readFailed, request.ticket == ticket,
              let rows = status?.routePending else { return false }
        let matches = rows.filter { $0.requestID == request.id }
        return matches.count == 1 && matches[0].ticket == ticket && !matches[0].applying
    }

    func cancelEvent(_ ticket: String) -> ProviderEvent {
        .cancelChange(ticket, request: concernsRoute(ticket) ? routeRequest : nil)
    }
    /// Said once: `not_confirmed`, `restart_needed`, `applying_now`, `already_applied`, or `refused:<code>`. Any new
    /// notice forgets which change the previous one was about.
    public var notice: String? { didSet { noticeRequest = nil } }
    /// The change a waiting notice (`still_waiting`, `cancel_not_confirmed`) is about: a final answer for that change
    /// clears it (B3a round 4, finding 1). Set after the notice it belongs to.
    public var noticeRequest: String?
    public var noticeMessage: String?
    public var sheet: ProviderSheet?
    /// The app runs Briglia itself (a restart can be offered).
    public var canRestart = false
    /// A sign-in an earlier run of the app showed is still open until this time (seconds since 1970): its owner (the app's
    /// own earlier child, or a running Briglia), whether it is past that time or finishing (it may still be saving), and
    /// whether it can be cancelled from here (a child only when it is provably that child; N10).
    public var earlierSignIn: Int?
    public var earlierSignInOwner: SignIn.Owner?
    public var earlierSignInEnding = false
    public var earlierSignInCancellable = false
    /// What became of an earlier sign-in: `signed_in`, `ended` (outcome unknown), or `not_confirmed` when the
    /// running owner could not cancel it by name.
    public var earlierSignInNote: String?
    public init() {}
}

/// The pages of the flow, for both setup and the Settings sheet.
struct ProviderSheetView: View {
    var sheet: ProviderSheet
    var status: ProviderStatus?
    var canRestart: Bool = false
    var setupStep: SetupScreen.ProviderStep? = nil
    var signInRetry: ProviderEvent? = .signIn
    var signInAssistant: String? = nil
    var signInBlocked = false
    var lang: Lang
    var name: String
    var send: (ProviderEvent) -> Void
    private var l: L { L(lang, name: name) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch sheet.page {
            case .choose: choose
            case .openrouter: openrouter
            case .server: server
            case .chatgpt: chatgpt
            case .voiceImages: voiceImages
            }
        }
    }

    private func choice(_ title: String, _ text: String, _ page: ProviderSheet.Page, enabled: Bool = true) -> some View {
        let selected = setupStep == .choose && page == .openrouter && status?.openRouter != nil
        let disabled = !enabled || sheet.busy || sheet.pendingRequest != nil || sheet.ended
        return Button { send(.choose(page)) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(Theme.body(13, weight: .semibold)).foregroundStyle(enabled ? Theme.ink : Theme.faint)
                Text(text).font(Theme.body(11.5)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(selected ? Theme.chestnut : Theme.line, lineWidth: selected ? 2 : 1))
            .overlay(alignment: .topTrailing) {
                if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.chestnut).padding(10) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .keyboardShortcut(selected && !disabled ? .defaultAction : nil)
        .disabled(disabled)
        #if DRIVER
        // Observe the actual button values when SwiftUI mounts the chooser.
        .onChange(of: selected && !disabled, initial: true) { _, isDefault in
            if setupStep == .choose && page == .openrouter {
                // A later refresh cannot repair an initially absent default.
                VMStory.vmRouterDefault = (VMStory.vmRouterDefault ?? true) && isDefault
            }
        }
        .onDisappear {
            if setupStep == .choose && page == .openrouter { VMStory.vmRouterDefault = nil }
        }
        #endif
    }

    @ViewBuilder private var choose: some View {
        let choosing = setupStep == .choose
        let useSavedKey = choosing && status?.openRouter != nil
        let keepChatGPT = choosing && status?.chatGPTInUse == true
        let server = choosing ? status?.activeServer : nil
        Text(choosing ? l.providerQuestion : l("Add a provider", "Aggiungi un fornitore")).font(Theme.title(19)).foregroundStyle(Theme.ink)
        VStack(spacing: 8) {
            choice(choosing && !useSavedKey ? "OpenRouter" : l("OpenRouter · Recommended", "OpenRouter · Consigliato"),
                   useSavedKey ? l("Use the key you saved.", "Usa la chiave che hai salvato.") :
                       l("One key, many models. You pay for what you use.", "Una chiave, molti modelli. Paghi quello che usi."),
                   .openrouter, enabled: useSavedKey || status?.canAddOpenRouter == true)
            choice(choosing && !keepChatGPT ? l("ChatGPT sign-in", "Accesso a ChatGPT") : "ChatGPT",
                   keepChatGPT ? l("Continue with ChatGPT.", "Continua con ChatGPT.") :
                       l("Use your ChatGPT subscription. You sign in with your browser.", "Usa il tuo abbonamento ChatGPT. Accedi con il browser."),
                   .chatgpt, enabled: status?.capabilities.contains("request_id") == true)
            choice(choosing ? l("Custom server", "Server personalizzato") : l("Your own server", "Il tuo server"),
                   server == nil ? l("A model running on your computer or your network.", "Un modello che gira sul tuo computer o nella tua rete.") :
                       l("Continue with {server}.", "Continua con {server}.")
                           .replacingOccurrences(of: "{server}", with: server?.name ?? l("the current server", "il server attuale")),
                   .server, enabled: server != nil || status?.canAddServer == true)
        }
        .padding(.top, 12)
        if choosing {
            if sheet.busy { ProgressView().controlSize(.small).padding(.top, 10) }
            if let text = openRouterError {
                error(sheet.status == "save_failed" || sheet.status == "full_settings"
                      ? l("Briglia could not switch to OpenRouter.", "Briglia non è riuscito a passare a OpenRouter.") : text).padding(.top, 8)
            }
            HStack {
                Button(l("Back", "Indietro")) { send(.back) }.buttonStyle(LinkStyle()).disabled(sheet.busy || sheet.pendingRequest != nil)
                Spacer()
                if sheet.pendingRequest != nil {
                    Button(l("Check again", "Controlla di nuovo")) { send(.checkSaved) }.buttonStyle(Pill()).disabled(sheet.busy).keyboardShortcut(.defaultAction)
                } else if sheet.ended {
                    Button(l("Done", "Fine")) { send(.close) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
                }
            }.padding(.top, 12)
        }
        Text(l("You can add several and switch between them whenever you like.", "Puoi aggiungerne più di uno e passare dall'uno all'altro quando vuoi."))
            .font(Theme.body(11.5)).foregroundStyle(Theme.soft).padding(.top, 10)
        if status != nil, status?.canSave != true {
            Text(l("Update Briglia to add providers here.", "Aggiorna Briglia per aggiungere fornitori da qui."))
                .font(Theme.body(11.5)).foregroundStyle(Theme.warn).padding(.top, 6)
        }
    }

    private func field(_ placeholder: String, _ text: String, secure: Bool = false, _ event: @escaping (String) -> ProviderEvent) -> some View {
        Group {
            if secure {
                SecureField(placeholder, text: Binding(get: { text }, set: { send(event($0)) }))
            } else {
                TextField(placeholder, text: Binding(get: { text }, set: { send(event($0)) }))
            }
        }
        .textFieldStyle(.roundedBorder).font(Theme.body(12.5)).disabled(sheet.busy || sheet.ended)
    }

    private func error(_ text: String) -> some View {
        Text(text).font(Theme.body(11.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: OpenRouter (plan §21.5.1)

    var showsOpenRouterModelPicker: Bool { setupStep == nil && !sheet.replacing }
    var showsOpenRouterSave: Bool { setupStep == nil || status != nil }

    var canSaveOpenRouter: Bool {
        guard !sheet.busy, !sheet.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if setupStep != nil { return status?.setupDefault != nil }
        if sheet.replacing { return true }
        if sheet.model == ProviderSheet.otherModelTag { return sheet.chosenModel != nil }
        return sheet.chosenModel != nil || status?.setupDefault != nil
    }

    private var saveUnconfirmed: String {
        if setupStep != nil { return l.setupSaveUnconfirmed }
        return l("Briglia could not confirm whether the change was saved. The list shows what is saved now.",
                 "Briglia non è riuscito a confermare se la modifica è stata salvata. L'elenco mostra cosa è salvato ora.")
    }

    private var openRouterError: String? {
        switch sheet.status {
        case "refused"?: return l("OpenRouter refused this key. Check that you copied all of it.", "OpenRouter ha rifiutato questa chiave. Controlla di averla copiata tutta.")
        case "no_credit"?: return l("This key has no credit left at OpenRouter. Add credit there, then try again.",
                                    "Questa chiave non ha più credito su OpenRouter. Aggiungi credito e riprova.")
        case "offline"?: return l("Briglia could not reach OpenRouter. Check the internet connection.", "Briglia non è riuscito a raggiungere OpenRouter. Controlla la connessione a internet.")
        case "save_failed"?: return l("The key works, but Briglia could not save it. Try again.", "La chiave funziona, ma Briglia non è riuscito a salvarla. Riprova.")
        case "not_confirmed"?: return saveUnconfirmed
        case "unanswered"?: return l("Briglia has not answered yet. Check again in a moment.", "Briglia non ha ancora risposto. Controlla di nuovo tra poco.")
        case "restart_needed"?: return canRestart ? l("Restart Briglia to save this.", "Riavvia Briglia per salvare.")
                                                  : l("Restart Briglia to save this: turn it off and on again.", "Riavvia Briglia per salvare: spegnilo e riaccendilo.")
        case "check_failed"?: return l("The key could not be checked.", "Non è stato possibile verificare la chiave.")
        case "full_settings"?: return l("Replace this key in the full settings.", "Sostituisci questa chiave nelle impostazioni complete.")
        case "change_open"?: return l("Another change is still open. Wait for it, then try again.", "Un'altra modifica è ancora aperta. Aspetta che finisca, poi riprova.")
        default: return nil
        }
    }

    /// Whether the form is over: an outcome that cannot be confirmed.
    private var formEnded: Bool { sheet.ended }

    private func hostWords() -> String {
        switch sheet.savedHost {
        case .automatic?: return l("OpenRouter's choice", "la scelta di OpenRouter")
        case .pinned?: return sheet.savedHostNames.isEmpty ? l("a host not named", "un fornitore non indicato") : sheet.savedHostNames.joined(separator: ", ")
        case .notKnown?, nil: return l("a host Briglia could not read", "un fornitore che Briglia non ha potuto leggere")
        }
    }

    /// What the optional key after ChatGPT does, said only from the read that followed its save (B3b round 1, note).
    private var afterChatGPTWords: String {
        var words = [l("The key works.", "La chiave funziona.")]
        switch sheet.readBack {
        case nil:
            words.append(l("Reading what Briglia uses now…", "Lettura di ciò che Briglia usa ora…"))
        case "failed"?:
            words.append(l("Briglia could not read what it uses now; the list shows it once it can.",
                           "Briglia non è riuscito a leggere cosa usa ora; l'elenco lo mostra appena può."))
        default:
            if sheet.chatgptInUse == true { words.append(l("ChatGPT stays the one in use.", "ChatGPT resta quello in uso.")) }
            switch sheet.mediaVia {
            case "openai"?: words.append(l("Voice and images use your OpenAI key.", "Voce e immagini usano la tua chiave OpenAI."))
            case "openrouter"?: words.append(l("Voice and images use OpenRouter.", "Voce e immagini usano OpenRouter."))
            default: break
            }
        }
        return words.joined(separator: " ")
    }

    @ViewBuilder private var openrouter: some View {
        if setupStep == .key {
            Text(l.openRouterKeyTitle).font(Theme.title(22)).foregroundStyle(Theme.ink)
            Text(l.openRouterMedia).font(Theme.body(13)).foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
        } else {
            Text(sheet.replacing ? l("Replace the OpenRouter key", "Sostituisci la chiave OpenRouter") : "OpenRouter").font(Theme.title(19)).foregroundStyle(Theme.ink)
        }
        if sheet.saved, sheet.afterChatGPT {
            Text(afterChatGPTWords).font(Theme.body(12.5)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true).padding(.top, 12)
            HStack { Spacer(); Button(l("Done", "Fine")) { send(.close) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction) }.padding(.top, 14)
        } else if sheet.saved {
            Group {
                if let model = sheet.savedModel {
                    Text(l("The key works. Model: {model}, hosted by {host}.", "La chiave funziona. Modello: {model}, ospitato da {host}.")
                            .replacingOccurrences(of: "{model}", with: model).replacingOccurrences(of: "{host}", with: hostWords()))
                } else {
                    Text(l("The key works and is saved.", "La chiave funziona ed è salvata."))
                }
            }
            .font(Theme.body(12.5)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true).padding(.top, 12)
            Text(l("Set a credit limit for this key at OpenRouter.", "Imposta un limite di credito per questa chiave su OpenRouter."))
                .font(Theme.body(11.5)).foregroundStyle(Theme.soft).padding(.top, 8)
            HStack { Spacer(); Button(l("Done", "Fine")) { send(.close) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction) }.padding(.top, 14)
        } else {
            HStack(spacing: 8) {
                Text(l("Create a key at openrouter.ai/keys, then paste it here.", "Crea una chiave su openrouter.ai/keys, poi incollala qui."))
                    .font(Theme.body(12)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(l("Open openrouter.ai", "Apri openrouter.ai")) { send(.openOpenRouter) }.buttonStyle(Pill(filled: false, small: true))
            }
            .padding(.top, 12)
            field(l("Paste the key", "Incolla la chiave"), sheet.key, secure: true) { .key($0) }.padding(.top, 10)
                #if DRIVER
                .onAppear { if setupStep == .key { VMStory.vmRouterKeyMounted = true } }
                .onDisappear { if setupStep == .key { VMStory.vmRouterKeyMounted = false } }
                #endif
            if showsOpenRouterModelPicker {
                Picker(l("Model", "Modello"), selection: Binding(get: { sheet.model ?? status?.setupDefault?.model }, set: { send(.model($0)) })) {
                    if let model = status?.setupDefault?.model { Text(model).tag(Optional(model)) }
                    Text(l("Another model…", "Un altro modello…")).tag(Optional(ProviderSheet.otherModelTag))
                }
                .font(Theme.body(12)).disabled(sheet.busy || sheet.ended).padding(.top, 8)
                #if DRIVER
                .onAppear { if setupStep == .key { VMStory.vmRouterPickerMounted = true } }
                .onDisappear { if setupStep == .key { VMStory.vmRouterPickerMounted = false } }
                #endif
                if sheet.model == ProviderSheet.otherModelTag {
                    field(l("Type the model's exact identifier as your provider lists it.", "Scrivi l'identificativo esatto del modello come lo indica il fornitore."),
                          sheet.otherModel) { .otherModel($0) }.padding(.top, 6)
                        #if DRIVER
                        .onAppear { if setupStep == .key { VMStory.vmRouterModelFieldMounted = true } }
                        .onDisappear { if setupStep == .key { VMStory.vmRouterModelFieldMounted = false } }
                        #endif
                }
            }
            Text(sheet.status == "checking" ? l("Checking the key…", "Verifica della chiave…")
                 : sheet.status == "saving" ? l("Saving…", "Salvataggio…") : l("Nothing is saved unless the key works.", "Se la chiave non funziona, non viene salvato nulla."))
                .font(Theme.body(11.5)).foregroundStyle(Theme.soft).padding(.top, 8)
            if let text = openRouterError { error(text).padding(.top, 6) }
            HStack {
                Button(l("Back", "Indietro")) { send(.back) }.buttonStyle(LinkStyle()).disabled(sheet.busy || sheet.pendingRequest != nil || sheet.ended)
                Spacer()
                if sheet.status == "restart_needed", canRestart { Button(l("Restart Briglia", "Riavvia Briglia")) { send(.restart) }.buttonStyle(Pill(filled: false)) }
                if sheet.pendingRequest != nil {
                    Button(l("Check again", "Controlla di nuovo")) { send(.checkSaved) }.buttonStyle(Pill()).disabled(sheet.busy).keyboardShortcut(.defaultAction)
                } else if formEnded {
                    Button(l("Done", "Fine")) { send(.close) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
                } else if showsOpenRouterSave {
                    Button(l("Check and save", "Verifica e salva")) { send(.saveOpenRouter) }.buttonStyle(Pill())
                        .disabled(!canSaveOpenRouter)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.top, 14)
        }
    }

    // MARK: ChatGPT (plan §21.5.2)

    private func time(_ seconds: Int) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: lang == .it ? "it_IT" : "en_US")
        f.timeStyle = .short
        f.dateStyle = .none
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
    }

    private var canSwitchAccount: Bool {
        !signInBlocked && status?.chatgptAccount?.canSwitch(for: signInAssistant) == true
    }

    private func differentAccount(_ action: ProviderEvent) -> some View {
        Button(l("Use a different account", "Usa un altro account")) { send(action) }
            .buttonStyle(LinkStyle()).disabled(sheet.busy || !canSwitchAccount)
    }

    @ViewBuilder private func confirmSwitch(_ proposal: ChatGPTAccount) -> some View {
        let current = canSwitchAccount && proposal == status?.chatgptAccount
        Text(l("Switch the ChatGPT account for these assistants?", "Cambiare l'account ChatGPT per questi assistenti?"))
            .font(Theme.body(13, weight: .semibold)).foregroundStyle(Theme.ink).padding(.top, 12)
        VStack(alignment: .leading, spacing: 4) {
            ForEach(proposal.names.indices, id: \.self) { index in
                Text(verbatim: "• " + proposal.names[index]).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(Theme.body(12.5)).foregroundStyle(Theme.ink).padding(.top, 8)
        Text(l("New work uses the new account. Each assistant keeps its own model and thinking effort.",
               "I nuovi lavori useranno il nuovo account. Ogni assistente mantiene il proprio modello e il proprio impegno di ragionamento."))
            .font(Theme.body(12.5)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
        if !current { accountChanged }
        HStack {
            Button(l("Cancel", "Annulla")) { send(.cancelSignIn) }.buttonStyle(Pill(filled: false)).keyboardShortcut(.cancelAction)
            Spacer()
            Button(l("Switch account", "Cambia account")) { send(.confirmAccountSwitch(proposal)) }
                .buttonStyle(Pill()).disabled(!current || sheet.busy)
        }
        .padding(.top, 14)
    }

    private var accountChanged: some View {
        Text(l("The account or assistant list could not be verified. Check again before changing accounts.",
               "Non è stato possibile verificare l'account o l'elenco degli assistenti. Controlla di nuovo prima di cambiare account."))
            .font(Theme.body(12)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true).padding(.top, 8)
    }

    @ViewBuilder private func accountInstruction(_ choice: SignIn.BrowserStart) -> some View {
        if let sentence = choice.instruction(l) {
            Text(verbatim: sentence).font(Theme.body(12.5, weight: .semibold)).foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
        }
    }

    @ViewBuilder private var chatgpt: some View {
        let s = sheet.signIn
        let account = status?.chatgptAccount
        Text("ChatGPT").font(Theme.title(19)).foregroundStyle(Theme.ink)
        if let proposal = s.proposal {
            confirmSwitch(proposal)
        } else if s.phase == "ended" {
            if let said = SignIn.sentence(state: s.state, outcome: s.outcome, l: l, inSetup: setupStep != nil,
                                          needsProviderCheck: signInRetry == .refresh, childEnding: s.stoppingUnrecordedChild) {
                Text(said.text.replacingOccurrences(of: "{t}", with: s.expiresAt.map(time) ?? "—"))
                    .font(Theme.body(12.5)).foregroundStyle(said.success ? Theme.ink : Theme.warn).fixedSize(horizontal: false, vertical: true).padding(.top, 12)
                if s.outcome == "refused", let m = s.message { Text(m).font(Theme.body(11)).foregroundStyle(Theme.soft).padding(.top, 4) }
                if said.again, signInRetry == .signIn, let account, let action = account.switchEvent {
                    accountInstruction(SignIn.BrowserStart(account))
                    differentAccount(action).padding(.top, 6)
                }
                HStack {
                    if s.outcome == "saved" { Button(l("Open full settings", "Apri le impostazioni complete")) { send(.openFullSettings) }.buttonStyle(LinkStyle()) }
                    Spacer()
                    if said.again, let signInRetry {
                        Button(signInRetry == .refresh ? l("Check again", "Controlla di nuovo") : l("Sign in again", "Accedi di nuovo")) {
                            if signInRetry == .signIn, let account { send(.savedAccount(account)) }
                            else { send(signInRetry) }
                        }.buttonStyle(Pill(filled: false))
                    }
                    Button(l("Done", "Fine")) { send(.close) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
                }
                .padding(.top, 14)
            } else {
                Text(s.message ?? l("Briglia could not start the sign-in.", "Briglia non è riuscito ad avviare l'accesso."))
                    .font(Theme.body(12.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true).padding(.top, 12)
                HStack {
                    if signInRetry == .signIn, let account, account.offersRecovery, let action = account.switchEvent {
                        differentAccount(action)
                    }
                    Spacer()
                    Button(l("Done", "Fine")) { send(.close) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
                }
                .padding(.top, 14)
            }
        } else if s.phase == "waiting" || s.phase == "finishing" || s.phase == "cancelling" {
            if s.phase == "waiting" { accountInstruction(s.start) }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(s.phase == "cancelling" ? (s.restarting ? l("Starting again…", "Si ricomincia…") : l("Stopping the sign-in…", "Interruzione dell'accesso…"))
                     : l("Finish signing in in your browser.", "Completa l'accesso nel browser."))
                    .font(Theme.body(12.5)).foregroundStyle(Theme.ink)
            }
            .padding(.top, 12)
            if let until = s.expiresAt {
                Text(l("Open until {t}.", "Aperto fino alle {t}.").replacingOccurrences(of: "{t}", with: time(until))).font(Theme.body(11)).foregroundStyle(Theme.soft).padding(.top, 4)
            }
            if s.late {
                if canSwitchAccount, s.start.account == account, let advice = s.lateAdvice(l, assistant: signInAssistant) {
                    Text(advice).font(Theme.body(12)).foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
                }
                if s.owner == .daemon {
                    Text(s.start.account == nil
                         ? l("Browser didn't bring you back? Copy the address it stopped on and paste it here.",
                             "Il browser non ti ha riportato qui? Copia l'indirizzo su cui si è fermato e incollalo qui.")
                         : l("Browser didn't bring you back? Copy the address of the page it stopped on, after you signed in, and paste it here.",
                             "Il browser non ti ha riportato qui? Dopo l'accesso, copia l'indirizzo della pagina su cui si è fermato e incollalo qui."))
                        .font(Theme.body(11.5)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
                    HStack {
                        SecureField(l("The address", "L'indirizzo"), text: Binding(get: { s.paste }, set: { send(.signInPaste($0)) }))
                            .textFieldStyle(.roundedBorder).font(Theme.body(12))
                        let canSend = !s.paste.isEmpty && !sheet.busy
                        Button(l("Send", "Invia")) { send(.sendPaste) }.buttonStyle(Pill(small: true))
                            .disabled(!canSend)
                            .keyboardShortcut(setupStep != nil && canSend ? .defaultAction : nil)
                    }
                    .padding(.top, 6)
                } else {
                    HStack {
                        Text(l("Browser didn't bring you back?", "Il browser non ti ha riportato qui?")).font(Theme.body(11.5)).foregroundStyle(Theme.ink)
                        Button(l("Start again", "Ricomincia")) { send(.startAgain) }.buttonStyle(Pill(filled: false, small: true)).disabled(sheet.busy)
                    }
                    .padding(.top, 10)
                }
            }
            HStack { Spacer(); Button(l("Cancel", "Annulla")) { send(.cancelSignIn) }.buttonStyle(Pill(filled: false)).disabled(s.phase == "cancelling") }.padding(.top, 14)
        } else {
            Text(l("Use the ChatGPT plan you already have.", "Usa il piano ChatGPT che hai già.")).font(Theme.body(12.5)).foregroundStyle(Theme.ink).padding(.top, 10)
            VStack(alignment: .leading, spacing: 4) {
                Text(l("1  Click Sign in. Your browser opens.", "1  Fai clic su Accedi. Si apre il browser."))
                Text(l("2  Sign in to ChatGPT and allow Briglia.", "2  Accedi a ChatGPT e consenti l'accesso a Briglia."))
                Text(l("3  You come back here on your own.", "3  Torni qui da solo."))
            }
            .font(Theme.body(12)).foregroundStyle(Theme.ink).padding(.top, 8)
            Text(l("After you sign in, Briglia uses ChatGPT.", "Dopo l'accesso, Briglia usa ChatGPT.")).font(Theme.body(12, weight: .semibold)).foregroundStyle(Theme.ink).padding(.top, 8)
            accountInstruction(s.phase == "starting" ? s.start : SignIn.BrowserStart(account))
            HStack {
                Button(l("Back", "Indietro")) { send(.back) }.buttonStyle(LinkStyle()).disabled(sheet.busy)
                Spacer()
                if let action = account?.switchEvent, s.phase == nil { differentAccount(action) }
                Button(s.phase == "starting" ? l("Starting…", "Avvio…") : l("Sign in with ChatGPT", "Accedi con ChatGPT")) {
                    if let account { send(.savedAccount(account)) } else { send(.signIn) }
                }.buttonStyle(Pill()).disabled(sheet.busy).keyboardShortcut(.defaultAction)
            }
            .padding(.top, 12)
            Text(l("For personal ChatGPT plans. Some Business workspaces don't allow outside apps; if yours refuses, use another provider.",
                   "Per i piani ChatGPT personali. Alcuni spazi di lavoro Business non ammettono app esterne; se il tuo rifiuta, usa un altro fornitore."))
                .font(Theme.body(11)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
            if sheet.status == "account_changed" || (sheet.status == nil && s.phase == nil && account?.switchEvent != nil && !canSwitchAccount) {
                accountChanged
                Button(l("Check again", "Controlla di nuovo")) { send(.refresh) }.buttonStyle(LinkStyle()).padding(.top, 6)
            } else if sheet.status == "restart_needed" {
                HStack {
                    Text(l("Restart Briglia to sign in from here.", "Riavvia Briglia per accedere da qui.")).font(Theme.body(11.5)).foregroundStyle(Theme.warn)
                    Button(l("Restart Briglia", "Riavvia Briglia")) { send(.restart) }.buttonStyle(Pill(filled: false, small: true))
                }
                .padding(.top, 6)
            } else if sheet.status == "earlier_sign_in" {
                Text(l("A sign-in started earlier has not ended yet. Try again once it has ended.",
                       "Un accesso avviato prima non è ancora terminato. Riprova quando sarà terminato."))
                    .font(Theme.body(11.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
            }
        }
    }

    // MARK: After Sign in with ChatGPT (plan §21.5.2a)

    @ViewBuilder private var voiceImages: some View {
        Text(l("Voice notes and images", "Note vocali e immagini")).font(Theme.title(19)).foregroundStyle(Theme.ink)
        Text(l("ChatGPT covers chat. To also transcribe voice notes and create images, add an OpenRouter key.",
               "ChatGPT copre la chat. Per trascrivere le note vocali e creare immagini, aggiungi una chiave OpenRouter."))
            .font(Theme.body(12.5)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true).padding(.top, 12)
        HStack {
            Spacer()
            Button(l("Add key", "Aggiungi chiave")) { send(.addVoiceKey) }.buttonStyle(Pill(filled: false))
            Button(l("Skip", "Salta")) { send(.skipVoiceKey) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
        }
        .padding(.top, 14)
    }

    // MARK: Your own server (plan §21.5.3)

    private var serverError: String? {
        switch sheet.status {
        case "unreachable"?: return l("Briglia could not reach that address. Check that it starts with http:// or https:// and that the server is running.",
                                      "Briglia non è riuscito a raggiungere quell'indirizzo. Controlla che inizi con http:// o https:// e che il server sia acceso.")
        case "no_models"?: return l("The server answered and lists no model.", "Il server ha risposto ma non elenca nessun modello.")
        case "model"?: return l("That model is not available with this key or at this address.", "Quel modello non è disponibile con questa chiave o a questo indirizzo.")
        case "servers_full"?: return l("Briglia has as many servers as it keeps. Remove one first.", "Briglia ha già tutti i server che può tenere. Rimuovine uno prima.")
        case "insecure_address"?: return l("This address is not https and not on your network, so the key was not sent.",
                                           "Questo indirizzo non è https e non è nella tua rete, quindi la chiave non è stata inviata.")
        case "name"?: return l("Give the server a name that no other provider uses.", "Dai al server un nome che nessun altro fornitore usa.")
        case "save_failed"?: return l("The server works, but Briglia could not save it. Try again.", "Il server funziona, ma Briglia non è riuscito a salvarlo. Riprova.")
        case "invalid"?: return (sheet.reason.map { l("Briglia did not save the server: {r}", "Briglia non ha salvato il server: {r}").replacingOccurrences(of: "{r}", with: $0) })
            ?? l("Briglia did not save the server.", "Briglia non ha salvato il server.")
        case "not_confirmed"?: return saveUnconfirmed
        case "unanswered"?: return l("Briglia has not answered yet. Check again in a moment.", "Briglia non ha ancora risposto. Controlla di nuovo tra poco.")
        case "update_needed"?: return l("Update Briglia to send a key to a server from here.", "Aggiorna Briglia per inviare una chiave a un server da qui.")
        case "cli_changed"?: return l("Briglia was updated meanwhile, so the key was not sent. Try again.",
                                      "Nel frattempo Briglia è stato aggiornato, quindi la chiave non è stata inviata. Riprova.")
        case "not_checkable"?: return l("This Briglia starts through a launcher the app cannot check, so the key was not sent. Add the server in full settings.",
                                        "Questo Briglia si avvia tramite un lanciatore che l'app non può verificare, quindi la chiave non è stata inviata. Aggiungi il server nelle impostazioni complete.")
        case "change_open"?: return l("Another change is still open. Wait for it, then try again.", "Un'altra modifica è ancora aperta. Aspetta che finisca, poi riprova.")
        case "restart_needed"?: return canRestart ? l("Restart Briglia to save this.", "Riavvia Briglia per salvare.")
                                                  : l("Restart Briglia to save this: turn it off and on again.", "Riavvia Briglia per salvare: spegnilo e riaccendilo.")
        default: return nil
        }
    }

    @ViewBuilder private var server: some View {
        Text(l("Your own server", "Il tuo server")).font(Theme.title(19)).foregroundStyle(Theme.ink)
        if sheet.saved {
            Text(l("The server is saved.", "Il server è salvato.")).font(Theme.body(12.5)).foregroundStyle(Theme.ink).padding(.top, 12)
            HStack { Spacer(); Button(l("Done", "Fine")) { send(.close) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction) }.padding(.top, 14)
        } else {
            Text(l("For a model you run yourself, for example with Ollama or LM Studio.", "Per un modello che gestisci tu, per esempio con Ollama o LM Studio."))
                .font(Theme.body(12)).foregroundStyle(Theme.ink).padding(.top, 8)
            field(l("Name · Home server", "Nome · Server di casa"), sheet.serverName) { .serverName($0) }.padding(.top, 8)
            HStack(spacing: 6) {
                field(l("Address · http://localhost:11434/v1", "Indirizzo · http://localhost:11434/v1"), sheet.serverAddress) { .serverAddress($0) }
                Button("Ollama") { send(.quickFill("ollama")) }.buttonStyle(Pill(filled: false, small: true)).disabled(sheet.busy || sheet.ended)
                Button("LM Studio") { send(.quickFill("lmstudio")) }.buttonStyle(Pill(filled: false, small: true)).disabled(sheet.busy || sheet.ended)
            }
            .padding(.top, 6)
            field(l("Key, if the server needs one", "Chiave, se il server ne chiede una"), sheet.key, secure: true) { .key($0) }.padding(.top, 6)
            Text(l("A key is only sent to an https address or to one on your own network.", "Una chiave viene inviata solo a un indirizzo https o a uno della tua rete."))
                .font(Theme.body(10.5)).foregroundStyle(Theme.soft).padding(.top, 4)
            HStack(spacing: 8) {
                Button(sheet.status == "looking" ? l("Looking…", "Ricerca…") : l("Look for the server's models", "Cerca i modelli del server")) { send(.lookForModels) }
                    .buttonStyle(Pill(filled: false, small: true))
                    .disabled(sheet.busy || sheet.ended || sheet.serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let models = sheet.serverModels {
                    Text(l("The server answered with {n} models.", "Il server ha risposto con {n} modelli.").replacingOccurrences(of: "{n}", with: "\(models.count)"))
                        .font(Theme.body(11)).foregroundStyle(Theme.soft)
                }
            }
            .padding(.top, 8)
            Picker(l("Model", "Modello"), selection: Binding(get: { sheet.model }, set: { send(.model($0)) })) {
                ForEach(sheet.serverModels ?? [], id: \.self) { Text($0).tag(Optional($0)) }
                Text(l("Another model…", "Un altro modello…")).tag(Optional(ProviderSheet.otherModelTag))
            }
            .font(Theme.body(12)).disabled(sheet.busy || sheet.ended).padding(.top, 6)
            if sheet.model == ProviderSheet.otherModelTag || (sheet.serverModels ?? []).isEmpty && sheet.model == nil {
                field(l("Type the model's exact identifier as your provider lists it.", "Scrivi l'identificativo esatto del modello come lo indica il fornitore."),
                      sheet.otherModel) { .otherModel($0) }.padding(.top, 6)
            }
            Toggle(l("Use the Responses API (needs a key)", "Usa la Responses API (serve una chiave)"),
                   isOn: Binding(get: { sheet.useResponses }, set: { send(.responses($0)) }))
                .font(Theme.body(11.5)).disabled(sheet.busy || sheet.ended || sheet.key.isEmpty).padding(.top, 6)
            if let text = serverError { error(text).padding(.top, 6) }
            HStack {
                Button(l("Back", "Indietro")) { send(.back) }.buttonStyle(LinkStyle()).disabled(sheet.busy || sheet.pendingRequest != nil || sheet.ended)
                Spacer()
                Text(sheet.status == "checking" ? l("Checking the server…", "Verifica del server…") : sheet.status == "saving" ? l("Saving…", "Salvataggio…")
                     : l("Briglia checks the server before saving it.", "Briglia verifica il server prima di salvarlo."))
                    .font(Theme.body(10.5)).foregroundStyle(Theme.soft)
                if sheet.status == "restart_needed", canRestart { Button(l("Restart Briglia", "Riavvia Briglia")) { send(.restart) }.buttonStyle(Pill(filled: false)) }
                if sheet.pendingRequest != nil {
                    Button(l("Check again", "Controlla di nuovo")) { send(.checkSaved) }.buttonStyle(Pill()).disabled(sheet.busy).keyboardShortcut(.defaultAction)
                } else if formEnded {
                    Button(l("Done", "Fine")) { send(.close) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
                } else {
                    Button(l("Save the server", "Salva il server")) { send(.saveServer) }.buttonStyle(Pill())
                        .disabled(sheet.busy || sheet.serverName.trimmingCharacters(in: .whitespaces).isEmpty
                                  || sheet.serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || (sheet.chosenModel ?? (sheet.model == nil && !sheet.otherModel.trimmingCharacters(in: .whitespaces).isEmpty ? sheet.otherModel : nil)) == nil)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.top, 12)
        }
    }
}

/// The pane's contents.
struct ProvidersPaneView: View {
    var pane: ProvidersPane
    var lang: Lang
    var name: String
    var send: (ProviderEvent) -> Void
    private var l: L { L(lang, name: name) }

    private func title(_ row: ProviderStatus.Row) -> String {
        switch row.kind {
        case .openrouter: return "OpenRouter"
        case .chatgpt(let official): return official ? "ChatGPT" : l("ChatGPT (older sign-in made on this computer)", "ChatGPT (accesso precedente fatto su questo computer)")
        case .openai: return "OpenAI"
        case .opencode: return "OpenCode"
        case .server: return row.name ?? (row.id == "local" ? l("Local server", "Server locale") : l("Custom server", "Server personalizzato"))
        }
    }

    private func last4(_ masked: String?) -> String? {
        guard let masked else { return nil }
        if let dots = masked.range(of: "…") { return String(masked[dots.upperBound...]) }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let s = pane.status {
                if case .list(let waiting) = s.pending, !waiting.isEmpty {
                    ForEach(waiting, id: \.ticket) { w in
                        Card {
                            HStack {
                                Text(w.applying ? l("A change ({what}) is being applied now.", "Una modifica ({what}) viene applicata ora.").replacingOccurrences(of: "{what}", with: w.what)
                                                : l("A change ({what}) is waiting. It applies when the current task is finished.",
                                                    "Una modifica ({what}) è in attesa. Si applica quando il lavoro in corso è finito.").replacingOccurrences(of: "{what}", with: w.what))
                                    .font(Theme.body(12)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                if !w.applying {
                                    Button(l("Cancel the change", "Annulla la modifica")) { send(pane.cancelEvent(w.ticket)) }.buttonStyle(Pill(filled: false, small: true))
                                        .disabled(!pane.canCancel(w.ticket))
                                }
                            }
                        }
                    }
                }
                if s.serversDamaged {
                    Card {
                        HStack {
                            Text(l("Briglia could not read its list of servers.", "Briglia non è riuscito a leggere il suo elenco di server.")).font(Theme.body(12)).foregroundStyle(Theme.warn)
                            Spacer()
                            Button(l("Open the full settings", "Apri le impostazioni complete")) { send(.openFullSettings) }.buttonStyle(Pill(filled: false, small: true))
                        }
                    }
                }
                ForEach(pane.adding, id: \.self) { _ in
                    Card {
                        HStack {
                            Text(l("A provider being added: Briglia has not confirmed it yet.", "Un fornitore in aggiunta: Briglia non l'ha ancora confermato."))
                                .font(Theme.body(12)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button(l("Check again", "Controlla di nuovo")) { send(.refresh) }.buttonStyle(Pill(filled: false, small: true))
                        }
                    }
                }
                ForEach(s.rows) { row in rowCard(row, s) }
                if s.rows.isEmpty {
                    Text(l("No provider yet.", "Ancora nessun fornitore.")).font(Theme.body(12)).foregroundStyle(Theme.soft)
                }
                HStack {
                    Button(l("Add a provider", "Aggiungi un fornitore")) { send(.add) }.buttonStyle(Pill()).disabled(!s.canSave || blocked)
                    Spacer()
                    Button(l("Open the full settings", "Apri le impostazioni complete")) { send(.openFullSettings) }.buttonStyle(LinkStyle())
                }
                if !s.canSave {
                    Text(l("Update Briglia to change providers here.", "Aggiorna Briglia per cambiare i fornitori da qui.")).font(Theme.body(11.5)).foregroundStyle(Theme.warn)
                }
                // A list shown from an earlier read is not one to change things on (round 2, finding 1).
                if pane.readFailed {
                    HStack {
                        Text(l("Briglia's providers could not be read just now.", "Non è stato possibile leggere i fornitori di Briglia proprio ora."))
                            .font(Theme.body(11.5)).foregroundStyle(Theme.warn)
                        Spacer()
                        Button(l("Read again", "Rileggi")) { send(.refresh) }.buttonStyle(Pill(filled: false, small: true))
                    }
                }
                if pane.journalUnreadable {
                    HStack {
                        Text(l("This app could not read its own record of open changes, so it offers none until it can.",
                               "Questa app non è riuscita a leggere il proprio elenco di modifiche aperte, quindi non ne propone finché non ci riesce."))
                            .font(Theme.body(11.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(l("Read again", "Rileggi")) { send(.refresh) }.buttonStyle(Pill(filled: false, small: true))
                    }
                }
            } else if pane.readFailed {
                Text(l("Briglia's providers could not be read.", "Non è stato possibile leggere i fornitori di Briglia.")).font(Theme.body(12)).foregroundStyle(Theme.warn)
            } else {
                Text(l("Reading…", "Lettura…")).font(Theme.body(12)).foregroundStyle(Theme.soft)
            }
            if let until = pane.earlierSignIn {
                Card {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(pane.earlierSignInEnding
                             ? l("A sign-in started earlier is finishing. It may still be saved.", "Un accesso iniziato prima sta terminando. Potrebbe ancora essere salvato.")
                             : l("A sign-in started earlier is still open in your browser until {t}. Finish it there, or cancel it.",
                                 "Un accesso iniziato prima è ancora aperto nel browser fino alle {t}. Completalo lì, oppure annullalo.")
                                .replacingOccurrences(of: "{t}", with: Self.time(until, lang)))
                            .font(Theme.body(12)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                        if pane.earlierSignInCancellable {
                            HStack { Spacer(); Button(l("Cancel", "Annulla")) { send(.cancelEarlierSignIn) }.buttonStyle(Pill(filled: false, small: true)) }
                        } else if pane.earlierSignInOwner == .child, !pane.earlierSignInEnding {
                            Text(l("It ends by itself at {t}.", "Termina da solo alle {t}.").replacingOccurrences(of: "{t}", with: Self.time(until, lang)))
                                .font(Theme.body(11.5)).foregroundStyle(Theme.soft)
                        }
                    }
                }
            }
            if let note = pane.earlierSignInNote {
                Text(note == "not_confirmed" ? l("Briglia could not confirm that the earlier sign-in stopped.",
                                                 "Briglia non è riuscito a confermare che l'accesso precedente si sia fermato.")
                     : note == "signed_in" ? l("You are signed in to ChatGPT.", "Hai effettuato l'accesso a ChatGPT.")
                                         : l("A sign-in started earlier has ended. If ChatGPT is not in the list, sign in again.",
                                             "Un accesso iniziato prima è terminato. Se ChatGPT non è nell'elenco, accedi di nuovo."))
                    .font(Theme.body(11.5)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true)
            }
            if let notice = pane.notice { noticeText(notice).padding(.top, 2) }
        }
    }

    static func time(_ seconds: Int, _ lang: Lang) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: lang == .it ? "it_IT" : "en_US")
        f.timeStyle = .short
        f.dateStyle = .none
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
    }

    @ViewBuilder private func noticeText(_ notice: String) -> some View {
        switch notice {
        case "route_warning":
            Text(l.routeWarning).font(Theme.body(11.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
        case "not_confirmed":
            Text(l("Briglia could not confirm whether the change was saved. The settings below are as they are now.",
                   "Briglia non è riuscito a confermare se la modifica è stata salvata. Le impostazioni qui sotto sono quelle di adesso."))
                .font(Theme.body(11.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
        case "restart_needed" where !pane.canRestart:
            Text(l("Restart Briglia to save this: turn it off and on again.", "Riavvia Briglia per salvare: spegnilo e riaccendilo."))
                .font(Theme.body(11.5)).foregroundStyle(Theme.warn)
        case "restart_needed":
            HStack {
                Text(l("Restart Briglia to save this.", "Riavvia Briglia per salvare.")).font(Theme.body(11.5)).foregroundStyle(Theme.warn)
                if pane.canRestart { Button(l("Restart Briglia", "Riavvia Briglia")) { send(.restart) }.buttonStyle(Pill(filled: false, small: true)) }
            }
        case "already_applied":
            Text(l("The change was already applied.", "La modifica era già stata applicata.")).font(Theme.body(11.5)).foregroundStyle(Theme.soft)
        case "applying_now":
            Text(l("The change is being applied now.", "La modifica viene applicata ora.")).font(Theme.body(11.5)).foregroundStyle(Theme.soft)
        case "no_longer_waiting":
            Text(l("The change is no longer waiting. The list shows what is saved now.", "La modifica non è più in attesa. L'elenco mostra cosa è salvato ora."))
                .font(Theme.body(11.5)).foregroundStyle(Theme.soft)
        case "still_waiting":
            Text(l("The change was not cancelled: it is still waiting.", "La modifica non è stata annullata: è ancora in attesa."))
                .font(Theme.body(11.5)).foregroundStyle(Theme.soft)
        case "cancel_not_confirmed":
            Text(l("Briglia could not confirm the cancellation. The list shows what is waiting now.",
                   "Briglia non è riuscito a confermare l'annullamento. L'elenco mostra cosa è in attesa ora."))
                .font(Theme.body(11.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
        default:
            Text(l("Briglia did not make the change: {reason}", "Briglia non ha fatto la modifica: {reason}")
                    .replacingOccurrences(of: "{reason}", with: pane.noticeMessage ?? String(notice.dropFirst("refused:".count))))
                .font(Theme.body(11.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// No change is offered while one is open, or before the list is read again after one.
    private var blocked: Bool { pane.stale || pane.open }

    private func rowCard(_ row: ProviderStatus.Row, _ s: ProviderStatus) -> some View {
        let checking = pane.checking.contains(row.id)
        let only = s.rows.count <= 1
        let canUse: Bool = {
            switch row.kind {
            case .chatgpt, .opencode: return false
            case .server(let id): return id != nil
            // Saved again exactly as it is: only when the CLI reports its model and text-only setting.
            default: return row.model != nil && row.textOnly != nil
            }
        }()
        return Card {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(title(row)).font(Theme.body(13, weight: .semibold)).foregroundStyle(Theme.ink)
                    if row.inUse { Text(l("In use", "In uso")).font(Theme.body(10.5, weight: .semibold)).foregroundStyle(Theme.chestnut) }
                    Spacer()
                    if checking { Text(l("Checking…", "Controllo…")).font(Theme.body(11)).foregroundStyle(Theme.soft) }
                    else if !row.inUse && canUse { Button(l("Use", "Usa")) { send(.use(row.id)) }.buttonStyle(Pill(filled: false, small: true)).disabled(!s.canSave || blocked) }
                }
                if let model = row.model { Text(l("Model: {m}", "Modello: {m}").replacingOccurrences(of: "{m}", with: model)).font(Theme.body(11.5)).foregroundStyle(Theme.soft) }
                if let effort = row.effort { Text(l("Thinking effort: {e}", "Impegno di ragionamento: {e}").replacingOccurrences(of: "{e}", with: effort)).font(Theme.body(11.5)).foregroundStyle(Theme.soft) }
                if case .openrouter = row.kind, let host = row.host {
                    Text(hostText(host, row.hostNames)).font(Theme.body(11.5)).foregroundStyle(Theme.soft)
                }
                if let four = last4(row.maskedKey) {
                    Text(l("Key ending in {k}", "Chiave che termina con {k}").replacingOccurrences(of: "{k}", with: four)).font(Theme.body(11.5)).foregroundStyle(Theme.soft)
                }
                if case .chatgpt = row.kind {
                    Text(l("To switch to it or sign out, use the full settings.", "Per passare a questo o uscire, usa le impostazioni complete."))
                        .font(Theme.body(11)).foregroundStyle(Theme.faint)
                }
                if case .chatgpt(false) = row.kind {
                    Text(l("Made earlier with the older sign-in. It keeps working; new sign-ins use the official one.",
                           "Fatto in precedenza con il vecchio accesso. Continua a funzionare; i nuovi accessi usano quello ufficiale."))
                        .font(Theme.body(11)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    if case .openrouter = row.kind {
                        Button(l("Replace the key", "Sostituisci la chiave")) { send(.replaceKey(row.id)) }.buttonStyle(Pill(filled: false, small: true))
                            .disabled(checking || !s.canSave || blocked)
                    }
                    Spacer()
                    Button(l("Remove", "Rimuovi")) { send(.remove(row.id)) }.buttonStyle(Pill(filled: false, small: true))
                        .disabled(checking || row.inUse || only || !s.canSave || blocked || { if case .chatgpt = row.kind { return true }; return false }())
                }
                if row.inUse && !only {
                    Text(l("Use another provider first, then remove this one.", "Usa prima un altro fornitore, poi rimuovi questo.")).font(Theme.body(10.5)).foregroundStyle(Theme.faint)
                } else if only {
                    Text(l("This is the only provider. Add another one before removing it.", "Questo è l'unico fornitore. Aggiungine un altro prima di rimuoverlo."))
                        .font(Theme.body(10.5)).foregroundStyle(Theme.faint)
                }
            }
        }
    }

    private func hostText(_ host: ProviderStatus.HostChoice, _ names: [String]) -> String {
        switch host {
        case .automatic: return l("Hosted by: OpenRouter chooses", "Ospitato da: sceglie OpenRouter")
        case .pinned: return l("Hosted by: {h}", "Ospitato da: {h}").replacingOccurrences(of: "{h}", with: names.isEmpty ? "?" : names.joined(separator: ", "))
        case .notKnown: return l("Hosted by: not known", "Ospitato da: non noto")
        }
    }
}
