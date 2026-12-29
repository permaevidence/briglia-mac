import SwiftUI
import HostKit

extension L {
    var openRouterKeyTitle: String { self("OpenRouter API key", "Chiave API di OpenRouter") }
    var openRouterMedia: String {
        self("Briglia needs an OpenRouter key to transcribe voice notes, generate images and use other media features, even if your main provider is ChatGPT or a custom server.",
             "A Briglia serve una chiave OpenRouter per trascrivere le note vocali, generare immagini e usare le altre funzioni multimediali, anche se scegli ChatGPT o un server personalizzato come fornitore principale.")
    }
    var skipKey: String { self("Skip for now", "Salta per ora") }
    var skipKeyWarning: String {
        self("Voice transcription and image generation won’t work until you add an OpenRouter key in Settings → Providers.",
             "La trascrizione delle note vocali e la generazione di immagini non funzioneranno finché non aggiungi una chiave OpenRouter in Impostazioni → Fornitori.")
    }
    var providerJournalWarning: String {
        self("Briglia can’t read the record of pending changes. An earlier change may still take effect. You can continue setup without making another change. Check Settings → Providers later. Briglia needs a working provider to answer you.",
             "Briglia non riesce a leggere il registro delle modifiche in sospeso. Una modifica precedente potrebbe ancora avere effetto. Puoi proseguire senza fare altre modifiche. Controlla più tardi in Impostazioni → Fornitori. A Briglia serve un fornitore funzionante per risponderti.")
    }
    var providerQuestion: String { self("Which provider?", "Quale fornitore?") }
    var providerCheckFailed: String {
        self("Briglia couldn’t read your provider settings. Try again to check for a working provider before continuing setup.",
             "Briglia non è riuscito a leggere le impostazioni dei fornitori. Riprova per verificare se hai un fornitore funzionante prima di continuare la configurazione.")
    }
    var setupSaveUnconfirmed: String {
        self("Briglia couldn’t confirm the save. Choose Done to check the provider settings again.",
             "Briglia non è riuscito a confermare il salvataggio. Scegli Fine per ricontrollare le impostazioni del fornitore.")
    }
}

extension ProvidersPane {
    func canRetrySetupCheck(_ step: SetupScreen.ProviderStep) -> Bool {
        guard step == .key || step == .choose, readFailed, !open, let sheet else { return false }
        return !sheet.busy && !sheet.ended && !sheet.saved && sheet.pendingRequest == nil
    }
}

/// What the setup window shows. Every screen is a plain value, so each one
/// can be drawn for a screenshot exactly as it appears in use.
public enum SetupScreen: Equatable, Sendable {
    case welcome(accepted: Bool)
    /// The second consent, on a Mac that already has Briglia.
    case fullAccess(found: Found, understood: Bool)
    case permissions(Permissions)
    case checkingProviders
    case provider(ProviderStep)
    public enum ProviderStep: Equatable, Sendable { case key, skipWarning, choose, details }
    /// The first assistant of a new installation: its character and name.
    case assistant(Assistant)
    case email(Email)
    case move(busy: Bool, problem: String?)
    case done(Done)
    /// Briglia's files on this Mac are missing, damaged, or not this app's to install over (Beta B design §3.5).
    case reinstall(Reinstall)
    /// Installing Briglia on a Mac with no trace of it (Beta B design §2.4, plan §7.3), or carrying on with this app's own
    /// install that did not finish (§2.6, §3.5).
    case installing(Installing)

    public struct Installing: Equatable, Sendable {
        /// The step under way, and the steps done.
        public var step: CLIInstallStep?
        public var done: [CLIInstallStep]
        /// Briglia is placed and checked: the next screen follows by itself.
        public var installed: Bool
        /// The install runs now.
        public var running: Bool
        /// What stopped it:
        /// - `offline`: no answer from the release channel (tried again by itself every 30 s);
        /// - `refused`: the download or the release could not be verified (nothing was installed);
        /// - `disk_full`: not enough free space;
        /// - `writer_busy`: another program on this Mac holds Briglia's install lock (tried again by itself);
        /// - `failed`: anything else (the code is in the details);
        /// - `interrupted`: an install of this app's own did not finish ([Repair] carries it on or undoes it).
        public var problem: String?
        /// For "Show details": the install's own code, and what it found.
        public var details: [String]
        public var showDetails: Bool
        /// Free space when it was last measured, and the space Briglia needs (for `disk_full`).
        public var freeBytes: Int64?
        public init(step: CLIInstallStep? = nil, done: [CLIInstallStep] = [], installed: Bool = false, running: Bool = false,
                    problem: String? = nil, details: [String] = [], showDetails: Bool = false, freeBytes: Int64? = nil) {
            self.step = step; self.done = done; self.installed = installed; self.running = running; self.problem = problem
            self.details = details; self.showDetails = showDetails; self.freeBytes = freeBytes
        }
    }

    public struct Reinstall: Equatable, Sendable {
        /// Why the screen is shown. After interference in the app's own install, [Check again] adopts only with the
        /// evidence of one release (§18 N2; B2a round 1, finding 2); for every other broken state, a healthy install
        /// found by D1 is adopted (§3.5).
        public enum Reason: String, Equatable, Sendable { case broken, interference }
        public var reason: Reason
        /// The one line to paste (§18 N4).
        public var command: String
        public var copied: Bool
        /// [Check again] is looking.
        public var checking: Bool
        /// It looked, and found no Briglia it can start yet.
        public var stillBroken: Bool
        /// What was found, for the details.
        public var details: [String]
        public var showDetails: Bool
        public init(command: String, reason: Reason = .broken, copied: Bool = false, checking: Bool = false, stillBroken: Bool = false,
                    details: [String] = [], showDetails: Bool = false) {
            self.command = command; self.reason = reason; self.copied = copied; self.checking = checking; self.stillBroken = stillBroken
            self.details = details; self.showDetails = showDetails
        }
    }

    public enum Found: Equatable, Sendable {
        case looking
        /// `problem`: `could_not_save` when the acceptance could not be saved (nothing was adopted; B2b round 3).
        case installed(version: String, problem: String? = nil)
        /// A Mac with no trace of Briglia (§3.1): the app installs it. `toolsBytes`: the setup tools' size (the pack table
        /// shipped with the app's required CLI version); `freeBytes`: the free space measured (nil: not known);
        /// `problem`: `could_not_save` when the acceptance could not be saved (nothing was installed).
        case install(toolsBytes: Int64, freeBytes: Int64?, problem: String? = nil)
        /// This app's own install did not finish (§2.6, §3.5), and the current warning is not accepted and saved yet: its
        /// [Repair] is offered only after this consent (B2b round 1, finding 1).
        case resume(problem: String? = nil)
        case tooOld(version: String)
        case unmanageable(path: String, reason: String)
    }

    public struct Permissions: Equatable, Sendable {
        public var access: AccessProbe.State?
        public var unavailable: [String]
        public var background: BackgroundItem
        public var keepAwake: Bool
        /// `working`, `off`, `failed`, `checking`.
        public var keepAwakeState: String
        public var laptop: Bool
        /// The starter has adopted the install. Until then nothing is recorded and the next step stays closed.
        public var adopted: Bool
        public var lessAccessSheet: Bool
        /// Why this step cannot go on: `starter`, `background`, `not_found`, `discover`, `could_not_save`, …
        public var problem: String?
        /// The Documents folder, as the app last found it (full access covers it).
        public var documents: DocumentsAccess
        public init(access: AccessProbe.State?, unavailable: [String] = [], background: BackgroundItem, keepAwake: Bool, keepAwakeState: String,
                    laptop: Bool, adopted: Bool = true, lessAccessSheet: Bool = false, problem: String? = nil, documents: DocumentsAccess = .unknown) {
            self.access = access; self.unavailable = unavailable; self.background = background; self.keepAwake = keepAwake
            self.keepAwakeState = keepAwakeState; self.laptop = laptop; self.adopted = adopted; self.lessAccessSheet = lessAccessSheet
            self.problem = problem; self.documents = documents
        }
    }

    public struct Assistant: Equatable, Sendable {
        public var character: AssistantCharacter
        public var name: String
        /// nil, `saving`, `failed`.
        public var status: String?
        public init(character: AssistantCharacter = .bree, name: String? = nil, status: String? = nil) {
            self.character = character; self.name = name ?? character.suggestedName; self.status = status
        }
        /// What is saved, or nil while the name cannot be used.
        var savedName: String? {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return AssistantCreationDraft.NameIssue.check(trimmed, taken: []) == nil ? trimmed : nil
        }
    }

    public struct Email: Equatable, Sendable {
        public var entering: Bool
        public var key: String
        /// nil, `checking` (can still be left), `saving` (the save itself runs), `rejected`, `failed`,
        /// `saved_unchecked` / `saved_unchecked_idle` (saved; AgentMail could not be reached to check it once more).
        public var status: String?
        public init(entering: Bool = false, key: String = "", status: String? = nil) { self.entering = entering; self.key = key; self.status = status }
    }

    /// What setup leaves open. The last page lists it.
    public enum Missing: Equatable, Sendable {
        /// Full access was not given; `some`: a few protected folders can be opened.
        case access(some: Bool)
        case background, provider, tools
        /// Nothing to do: they are still being downloaded.
        case toolsLoading
    }

    public struct Done: Equatable, Sendable {
        /// `on` (hosted and running), `moving` (the move was asked for and is not done), `terminal` (still in its Terminal window),
        /// `supervised` (`daemon --all` runs it with the others), `other_runner` (another program does), `off`.
        public var state: String
        /// The saved choice; nil when it is not known (then the screen says nothing about sleep).
        public var keepAwake: Bool?
        public var laptop: Bool
        public var chat: Bool
        /// Older installations may still need pairing before the first start.
        public var noChannel: Bool
        /// Off, and ready to chat here: the page's button turns it on.
        public var turnsOn: Bool { chat && state == "off" }
        public var missing: [Missing]
        /// The step for the access is saved by the background item: that one comes first.
        var canGiveAccess: Bool { !missing.contains(.background) }
        var almostReady: Bool { missing.contains { $0 != .toolsLoading } }
        public init(state: String, keepAwake: Bool?, laptop: Bool, noChannel: Bool = false, chat: Bool = false, missing: [Missing] = []) {
            self.chat = chat; self.missing = missing
            self.state = state; self.keepAwake = keepAwake; self.laptop = laptop; self.noChannel = noChannel
        }

        /// Where it runs, when this app does not run it. Beside others, the words of the main window.
        func runsOutside(_ l: L) -> String? {
            switch state {
            case "terminal":
                return l("{name} keeps running in its Terminal window and stops when that window closes. You can move it to the background from this app at any time.",
                         "{name} resta in esecuzione nella finestra del Terminale e si ferma quando la chiudi. Puoi spostarlo in background da questa app quando vuoi.")
            case "supervised": return WindowModel.runsTogether(l) + ". " + WindowModel.startedOutside(l)
            case "other_runner": return WindowModel.runsTogether(l) + ". " + WindowModel.otherRunner(l)
            default: return nil
            }
        }
    }

    public var name: String {
        switch self {
        case .welcome: return "welcome"
        case .fullAccess: return "full-access"
        case .permissions: return "permissions"
        case .checkingProviders: return "checking-providers"
        case .provider(let step):
            switch step {
            case .key: return "openrouter-key"
            case .skipWarning: return "openrouter-skip"
            case .choose: return "provider-choice"
            case .details: return "provider-details"
            }
        case .assistant: return "assistant"
        case .email: return "email"
        case .move: return "move"
        case .done: return "done"
        case .reinstall: return "reinstall"
        case .installing: return "installing"
        }
    }
}

public enum SetupEvent: Equatable, Sendable {
    case acceptTerms(Bool), understood(Bool), next, back, language(Lang)
    case openTerms, openPrivacySettings, openLoginItems
    /// The app asks macOS for the Documents folder now (its window is in front); the page for it in System Settings.
    case allowDocuments, openDocumentsSettings
    case keepAwake(Bool), lessAccess, lessAccessConfirmed, lessAccessCancelled
    case provider(ProviderEvent), skipOpenRouter, deferProviderSetup, reselectProvider
    case assistantCharacter(AssistantCharacter), assistantName(String), assistantSave, assistantSkip
    case emailYes, emailSkip, emailKey(String), emailSave, openAgentMail
    case moveNow, moveWhenIdle, notNow, finish
    /// The friendly reinstall screen (Beta B design §3.5); `toggleDetails` serves the Installing screen too.
    case copyCommand, checkAgain, toggleDetails
    /// The consent's [Install Briglia] on a Mac with no trace of it; the Installing screen's [Try again] and [Repair].
    case install, tryAgain, repair
    /// The last step of an install without a working channel: setup ends, and Briglia's full settings open.
    case openFullSettings
    /// The same step: setup ends, and the pairing window opens (Beta B design §6).
    case pair
    /// The last step says what being on means, so its button is the consent too: setup ends, and Briglia starts.
    case turnOn
    /// The last step lists what is missing: back to the step for the access; the tools asked for again.
    case giveAccess, toolsAgain
}

extension SetupScreen {
    struct Primary {
        let event: SetupEvent
        let enabled: Bool
        let shortcut = KeyboardShortcut.defaultAction
    }

    /// Clicks and Return share the same action and every consent and availability check.
    var primary: Primary? {
        switch self {
        case .welcome(let accepted):
            return Primary(event: .next, enabled: accepted)
        case .fullAccess(let found, let understood):
            return Primary(event: found.isConsentToInstall ? .install : .next, enabled: understood && found.canContinue)
        case .permissions(let p):
            return Primary(event: .next, enabled: !p.lessAccessSheet && p.adopted && (p.access == .full || p.access == .partial))
        case .checkingProviders: return nil
        case .provider(.skipWarning): return Primary(event: .next, enabled: true)
        case .provider: return nil // The shared provider pages own their primary shortcuts.
        case .assistant(let a):
            return Primary(event: .assistantSave, enabled: a.status != "saving" && a.savedName != nil)
        case .email(let e):
            if !e.entering || e.status?.hasPrefix("saved") == true { return Primary(event: .emailSkip, enabled: true) }
            return Primary(event: .emailSave, enabled: e.key.count >= 8 && e.status != "checking" && e.status != "saving")
        case .move(let busy, _):
            return Primary(event: busy ? .moveWhenIdle : .moveNow, enabled: true)
        case .done(let d):
            return Primary(event: d.turnsOn ? .turnOn : !d.chat && d.noChannel ? .pair : .finish, enabled: true)
        case .reinstall(let r):
            return Primary(event: .checkAgain, enabled: !r.checking)
        case .installing(let i):
            guard !i.running, !i.installed, let problem = i.problem, problem != "writer_busy" else { return nil }
            return Primary(event: problem == "interrupted" ? .repair : .tryAgain, enabled: true)
        }
    }
}

public struct SetupView: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var pageFocused: Bool
    var screen: SetupScreen
    var step: Int
    var steps: Int
    var lang: Lang
    var name: String
    var providers: ProvidersPane
    var send: (SetupEvent) -> Void

    public init(screen: SetupScreen, step: Int, steps: Int, lang: Lang, name: String = "Briglia",
                providers: ProvidersPane = .init(), send: @escaping (SetupEvent) -> Void = { _ in }) {
        self.providers = providers
        self.screen = screen; self.step = step; self.steps = steps; self.lang = lang; self.name = name; self.send = send
    }

    private var l: L { L(lang, name: name) }

    public var body: some View {
        ZStack {
            Theme.paper
            VStack(spacing: 0) {
                ZStack {
                    HStack(spacing: 6) {
                        ForEach(0..<steps, id: \.self) { i in
                            Circle().fill(i <= step ? Theme.chestnut : Theme.line).frame(width: i == step ? 6 : 5, height: i == step ? 6 : 5)
                        }
                    }
                    if case .welcome = screen {
                        HStack(spacing: 5) {
                            Spacer()
                            ForEach(Lang.allCases, id: \.self) { code in
                                Button(code.rawValue.uppercased()) { send(.language(code)) }
                                    .buttonStyle(.plain)
                                    .font(Theme.body(10.5, weight: code == lang ? .bold : .regular))
                                    .foregroundStyle(code == lang ? Theme.ink : Theme.faint)
                            }
                        }
                    }
                }
                .padding(.top, 30).padding(.horizontal, 40)

                content.padding(.horizontal, 44).padding(.top, 22)
                Spacer(minLength: 0)
            }
            if case .permissions(let p) = screen, p.lessAccessSheet {
                Theme.dim
                QuestionSheet(Question(title: l("Continue with less access?", "Continuare con meno accesso?"),
                                       text: p.access == .partial
                                           ? l("Without full access Briglia cannot open many of your folders, and macOS may ask you about each one. If you allowed only some folders, that is fine: continue. You can change this later from Briglia's window.",
                                               "Senza accesso completo Briglia non può aprire molte delle tue cartelle, e macOS potrebbe chiederti un permesso per ciascuna. Se hai consentito solo alcune cartelle, va bene: continua. Potrai cambiarlo più tardi dalla finestra di Briglia.")
                                           : l("{name} then can't open many of your files, for example in Mail, Messages and Safari. macOS may also ask about Documents, Desktop and Downloads, and {name} waits for your answer. You can give the access later from Briglia's window.",
                                               "{name} non potrà aprire molti dei tuoi file, per esempio in Mail, Messaggi e Safari. macOS potrebbe anche chiederti di Documenti, Scrivania e Download, e {name} aspetta la tua risposta. Potrai dare l'accesso più tardi dalla finestra di Briglia."),
                                       detail: p.adopted ? l("In Terminal, Briglia may have been able to open more of your files than it will here.",
                                                             "Nel Terminale Briglia poteva forse aprire più file di quanti ne potrà aprire qui.") : nil,
                                       confirm: l("Continue", "Continua"), cancel: l("Back", "Indietro"), action: .none)) { answer in
                    send(answer == nil ? .lessAccessCancelled : .lessAccessConfirmed)
                }
            }
        }
        .frame(width: Theme.setupSize.width, height: Theme.setupSize.height)
        .background(SetupWindowPosition())
        .focusable()
        .focusEffectDisabled()
        .focused($pageFocused)
        .onAppear { pageFocused = true }
        .onKeyPress(keys: [.return], phases: .down) { key in
            guard key.modifiers.isEmpty, isEnabled, let primary = screen.primary, primary.enabled else { return .ignored }
            send(primary.event)
            return .handled
        }
    }

    @ViewBuilder private var content: some View {
        switch screen {
        case .welcome(let accepted): welcome(accepted)
        case .fullAccess(let found, let understood): fullAccess(found, understood)
        case .permissions(let p): permissions(p)
        case .checkingProviders:
            ProgressView(l("Checking…", "Verifica…")).controlSize(.small)
        case .provider(let step): providerPage(step)
        case .assistant(let a): assistant(a)
        case .email(let e): email(e)
        case .move(let busy, let problem): move(busy, problem)
        case .done(let d): done(d)
        case .reinstall(let r): reinstall(r)
        case .installing(let i): installing(i)
        }
    }

    @ViewBuilder private func providerPage(_ step: SetupScreen.ProviderStep) -> some View {
        if step == .skipWarning {
            VStack(alignment: .leading, spacing: 16) {
                Text(l("Continue without a key?", "Continuare senza chiave?")).font(Theme.title(22)).foregroundStyle(Theme.ink)
                Text(l.skipKeyWarning).font(Theme.body(13)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                Spacer()
                footer(primary: l("Continue", "Continua"))
            }
        } else if let sheet = providers.sheet {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if sheet.needsSetupReadBack {
                        providerRead(failed: sheet.canRetryReadBack)
                    } else if providers.canRetrySetupCheck(step) {
                        Text(l.providerCheckFailed).font(Theme.body()).foregroundStyle(Theme.warn)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button(l("Back", "Indietro")) { send(.back) }.buttonStyle(LinkStyle())
                            Spacer()
                            Button(l("Try again", "Riprova")) { send(.tryAgain) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
                        }
                    } else if !sheet.busy, sheet.pendingRequest == nil, !sheet.ended, !sheet.saved,
                              sheet.signIn.phase == nil, sheet.page != .voiceImages,
                              providers.needsProviderCheck {
                        providerRead(failed: providers.readFailed || providers.open || !providers.stale)
                    } else if step == .key, providers.status?.openRouter != nil, !sheet.busy, sheet.pendingRequest == nil, !sheet.ended {
                        Text(l.openRouterKeyTitle).font(Theme.title(22)).foregroundStyle(Theme.ink)
                        Text(l("Your OpenRouter key is saved.", "La tua chiave OpenRouter è salvata.")).font(Theme.body())
                        HStack {
                            Button(l("Back", "Indietro")) { send(.back) }.buttonStyle(LinkStyle())
                            Spacer()
                            Button(l("Continue", "Continua")) { send(.provider(.close)) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
                        }
                    } else {
                        ProviderSheetView(sheet: sheet, status: providers.status, canRestart: providers.canRestart,
                                          setupStep: step, signInRetry: providers.setupSignInRetry,
                                          signInAssistant: providers.signInAssistant, signInBlocked: providers.signInBlocked,
                                          lang: lang, name: name) { send(.provider($0)) }
                        if step == .key, sheet.pendingRequest == nil, !sheet.ended {
                            Button(l.skipKey) { send(.skipOpenRouter) }.buttonStyle(LinkStyle()).disabled(sheet.busy)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 30)
            }
        }
    }

    @ViewBuilder private func providerRead(failed: Bool) -> some View {
        if failed {
            if providers.canReselectProvider {
                Text(providers.status?.openRouter == nil
                     ? l("The current settings don’t show a saved OpenRouter key. You can choose your main provider again.",
                         "Nelle impostazioni attuali non risulta una chiave OpenRouter salvata. Puoi scegliere di nuovo il fornitore principale.")
                     : l("OpenRouter is configured, but ChatGPT isn’t the main provider. You can choose your main provider again.",
                         "OpenRouter è configurato, ma ChatGPT non è il fornitore principale. Puoi scegliere di nuovo il fornitore principale."))
                    .font(Theme.body()).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                Button(l("Choose main provider", "Scegli il fornitore principale")) {
                    send(.reselectProvider)
                }.buttonStyle(Pill(filled: false))
            } else if providers.canDeferProviderSetup {
                Text(l.providerJournalWarning).font(Theme.body()).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                if providers.status?.openRouter == nil {
                    Text(l.skipKeyWarning).font(Theme.body(13)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                }
                Button(l("Continue without changing providers", "Continua senza modificare i fornitori")) {
                    send(.deferProviderSetup)
                }.buttonStyle(Pill(filled: false))
            } else {
                Text(l("Briglia could not confirm the provider settings. Check again in a moment.",
                       "Briglia non è riuscito a confermare le impostazioni del fornitore. Controlla di nuovo tra poco."))
                    .font(Theme.body()).foregroundStyle(Theme.warn)
            }
            HStack {
                if providers.sheet?.canGoBackInSetup == true {
                    Button(l("Back", "Indietro")) { send(.back) }.buttonStyle(LinkStyle())
                }
                Spacer()
                Button(l("Check again", "Controlla di nuovo")) { send(.provider(.refresh)) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            }
        } else {
            ProgressView(l("Reading providers…", "Lettura dei fornitori…")).controlSize(.small)
        }
    }

    @ViewBuilder private func primaryButton(_ title: String) -> some View {
        if let primary = screen.primary {
            Button(title) { send(primary.event) }
                .keyboardShortcut(primary.shortcut)
                .buttonStyle(Pill())
                .disabled(!primary.enabled)
        }
    }

    private func footer(back: Bool = true, primary: String, secondary: (String, SetupEvent)? = nil) -> some View {
        HStack {
            if back { Button(l("Back", "Indietro")) { send(.back) }.buttonStyle(LinkStyle()) }
            Spacer()
            if let secondary { Button(secondary.0) { send(secondary.1) }.buttonStyle(Pill(filled: false)) }
            primaryButton(primary)
        }
        .padding(.bottom, 34)
    }

    private func check(_ on: Bool, _ text: String, _ event: SetupEvent) -> some View {
        Button { send(event) } label: {
            HStack(alignment: .top, spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4, style: .continuous).fill(on ? Theme.chestnut : Theme.surface)
                    RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(on ? .clear : Theme.faint, lineWidth: 1)
                    if on { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.onChestnut) }
                }
                .frame(width: 15, height: 15).padding(.top, 1)
                Text(text).font(Theme.body(12.5)).foregroundStyle(Theme.ink).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(on ? "1" : "0")
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("·").font(Theme.body(12.5, weight: .bold)).foregroundStyle(Theme.faint)
            Text(text).font(Theme.body(12)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 1 · Welcome and terms

    var welcomeTermsBullets: [String] {
        [
            l("Briglia is free and provided as is, with no warranty.", "Briglia è gratuito e fornito così com'è, senza garanzia."),
            l("Perma Evidence SA and the developers are not responsible for what it does on your Mac or for costs at the services you connect.",
              "Perma Evidence SA e gli sviluppatori non sono responsabili di ciò che fa sul tuo Mac né dei costi presso i servizi che colleghi."),
            l("The source code is available to inspect.", "Il codice sorgente è disponibile per essere esaminato.")
        ]
    }

    private func welcome(_ accepted: Bool) -> some View {
        VStack(spacing: 0) {
            Mascot(size: 76)
            Text(l("Welcome to Briglia", "Benvenuto in Briglia")).font(Theme.title(23)).foregroundStyle(Theme.ink).padding(.top, 12)
            Text(l("An assistant that lives on this Mac and remembers.\nChat here, on your iPhone or on Telegram.",
                   "Un assistente che vive su questo Mac e ricorda.\nScrivigli qui, dal tuo iPhone o su Telegram."))
                .font(Theme.body(12.5)).foregroundStyle(Theme.soft).multilineTextAlignment(.center).padding(.top, 8)
            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(l("Terms, in short", "I termini, in breve")).font(Theme.body(12.5, weight: .semibold)).foregroundStyle(Theme.ink)
                    ForEach(welcomeTermsBullets, id: \.self) { bullet($0) }
                    HStack { Spacer(); Button(l("Read the terms ›", "Leggi i termini ›")) { send(.openTerms) }.buttonStyle(LinkStyle()) }
                }
            }
            .padding(.top, 20)
            check(accepted, l("I have read and accept the terms", "Ho letto e accetto i termini"), .acceptTerms(!accepted)).padding(.top, 16)
            Spacer(minLength: 12)
            footer(back: false, primary: l("Continue", "Continua"))
        }
    }

    // MARK: 2 · Full access, on a Mac that already has Briglia

    private func fullAccess(_ found: SetupScreen.Found, _ understood: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Spacer()
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.warn)
                Text(l("Briglia will have full access to this Mac", "Briglia avrà accesso completo a questo Mac")).font(Theme.title(19)).foregroundStyle(Theme.ink)
                Spacer()
            }
            VStack(alignment: .leading, spacing: 9) {
                Text(l("Briglia acts on its own. It runs commands, reads, changes and deletes files, uses the internet, and sends messages and email with the accounts you connect. It keeps working while you are away.",
                       "Briglia agisce da solo. Esegue comandi, legge, modifica ed elimina file, usa internet e invia messaggi ed email con gli account che colleghi. Continua a lavorare mentre non ci sei."))
                Text(l("It does not ask before each action.", "Non chiede prima di ogni azione.")).font(Theme.body(12.5, weight: .semibold))
                Text(l("Use a Mac, or a user account, without things you cannot afford to lose or expose. Keep backups. It spends money at your AI provider; set a limit there.",
                       "Usa un Mac, o un account utente, senza cose che non puoi permetterti di perdere o esporre. Fai dei backup. Spende denaro presso il tuo fornitore di AI; imposta lì un limite."))
            }
            .font(Theme.body(12)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.warnBackground))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.warnLine, lineWidth: 1))
            .padding(.top, 14)

            Card { foundCard(found) }.padding(.top, 14)

            if found.isConsentToInstall || found.canContinue {
                // The third fact of §2.3 (B2b round 1, note 3).
                Text(l("Briglia is free and provided as is, without warranties. As far as the law allows, Perma Evidence SA is not liable for lost data, for costs at the services you connect, or for other damage from its use.",
                       "Briglia è gratuito ed è fornito così com'è, senza garanzie. Nei limiti consentiti dalla legge, Perma Evidence SA non risponde della perdita di dati, dei costi presso i servizi che colleghi né di altri danni derivanti dal suo uso."))
                    .font(Theme.body(11)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10).padding(.horizontal, 4)
            }
            if found.problem == "could_not_save" {
                Text(found.isConsentToInstall
                     ? l("Your answer could not be saved, so nothing was installed. Try again.",
                         "Non è stato possibile salvare la tua risposta, quindi non è stato installato nulla. Riprova.")
                     : l("Your answer could not be saved, so nothing was changed. Try again.",
                         "Non è stato possibile salvare la tua risposta, quindi non è stato modificato nulla. Riprova."))
                    .font(Theme.body(12, weight: .medium)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }

            Spacer(minLength: 10)
            if found.canContinue {
                check(understood, l("I understand that Briglia has full access to this Mac and acts without asking",
                                    "Ho capito che Briglia ha accesso completo a questo Mac e agisce senza chiedere"), .understood(!understood))
                    .padding(.bottom, 16)
            }
            if case .install = found {
                footer(primary: l("Install Briglia", "Installa Briglia"))
            } else {
                footer(primary: l("Continue", "Continua"))
            }
        }
    }

    @ViewBuilder private func foundCard(_ found: SetupScreen.Found) -> some View {
        switch found {
        case .looking:
            Text(l("Looking for Briglia on this Mac…", "Ricerca di Briglia su questo Mac…")).font(Theme.body(12.5)).foregroundStyle(Theme.soft)
        case .installed(let version, _):
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.sunken).frame(width: 30, height: 30)
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.ok)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(l("Briglia is already on this Mac", "Briglia è già su questo Mac")).font(Theme.body(12.5, weight: .semibold)).foregroundStyle(Theme.ink)
                    Text(l("Version \(version). Its settings, its memory and your paired phones stay exactly as they are. Nothing is installed or copied.",
                           "Versione \(version). Le impostazioni, la memoria e i telefoni abbinati restano esattamente come sono. Non viene installato né copiato nulla."))
                    Text(l("This app only adds a window, an on/off button and running in the background.",
                           "Questa app aggiunge solo una finestra, un pulsante di accensione e l'esecuzione in background."))
                }
                .font(Theme.body(12)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true)
            }
        case .resume:
            notice(l("An installation of Briglia did not finish", "Un'installazione di Briglia non è terminata"),
                   l("This app began installing Briglia and was interrupted. Next, Repair finishes that installation, or undoes what it began. Nothing else on this Mac is changed.",
                     "Questa app aveva iniziato a installare Briglia ed è stata interrotta. Poi, Ripara completa quell'installazione, oppure annulla ciò che aveva iniziato. Nient'altro su questo Mac viene modificato."))
        case .install(let toolsBytes, let freeBytes, _):
            // Plan §21.3's install list, in the home folder.
            VStack(alignment: .leading, spacing: 6) {
                Text(l("This will be installed in your home folder:", "Verrà installato nella tua cartella Inizio:"))
                    .font(Theme.body(12.5, weight: .semibold)).foregroundStyle(Theme.ink)
                bullet(l("Briglia, the assistant itself", "Briglia, l'assistente vero e proprio"))
                bullet(l("Its tools (Python and a few helpers), about {size}", "I suoi strumenti (Python e alcuni programmi di supporto), circa {size}")
                        .replacingOccurrences(of: "{size}", with: Self.size(toolsBytes, l.lang)))
                bullet(l("Later, only when a task needs them: more tools, and the Google Chrome and LibreOffice apps if you don't have them",
                         "Più avanti, solo quando servono: altri strumenti e le app Google Chrome e LibreOffice, se non le hai"))
                Text(l("No password needed.", "Non serve nessuna password.")).font(Theme.body(12)).foregroundStyle(Theme.soft).padding(.top, 2)
                if let freeBytes, freeBytes < CLIRelease.neededFreeBytes {
                    Text(l("Briglia needs about {need} free. This Mac has {free}.", "A Briglia servono circa {need} liberi. Questo Mac ne ha {free}.")
                            .replacingOccurrences(of: "{need}", with: Self.size(CLIRelease.neededFreeBytes, l.lang))
                            .replacingOccurrences(of: "{free}", with: Self.size(freeBytes, l.lang, down: true)))
                        .font(Theme.body(12, weight: .medium)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                }
            }
        case .tooOld(let version):
            notice(l("Update Briglia to manage it from here", "Aggiorna Briglia per gestirlo da qui"),
                   l("Version \(version) is older than this app can manage. Send /upgrade to your assistant, or run “briglia upgrade” in Terminal, then open this app again.",
                     "La versione \(version) è più vecchia di quanto questa app possa gestire. Invia /upgrade al tuo assistente, oppure esegui “briglia upgrade” nel Terminale, poi riapri questa app."))
        case .unmanageable(let path, _):
            notice(l("Briglia is installed in a place this app cannot manage safely", "Briglia è installato in una posizione che questa app non può gestire in sicurezza"),
                   l("\(path)\nThis version of the app cannot repair this installation. Install Briglia again with the command on briglia.dev, then open this app again.",
                     "\(path)\nQuesta versione dell'app non può riparare questa installazione. Installa di nuovo Briglia con il comando su briglia.dev, poi riapri questa app."))
        }
    }

    private func notice(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(Theme.body(12.5, weight: .semibold)).foregroundStyle(Theme.ink)
            Text(text).font(Theme.body(12)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// A size as people read it: "0.6 GB", "1.8 GB", "120 GB", "250 MB" (Italian with a decimal comma). Below 10 GB it keeps
    /// a tenth, so the free space near the threshold reads as it is (B2b round 1, note 6); `down` rounds down (the free
    /// space is never shown above what it is).
    static func size(_ bytes: Int64, _ lang: Lang, down: Bool = false) -> String {
        let gb = Double(bytes) / 1_000_000_000
        let text: String
        if gb >= 10 { text = String(format: "%.0f GB", down ? gb.rounded(.down) : gb.rounded()) }
        else if gb >= 0.1 {
            let tenths = (down ? (gb * 10).rounded(.down) : (gb * 10).rounded()) / 10
            text = tenths == tenths.rounded() ? String(format: "%.0f GB", tenths) : String(format: "%.1f GB", tenths)
        }
        else { text = String(format: "%.0f MB", (Double(bytes) / 1_000_000).rounded()) }
        return lang == .it ? text.replacingOccurrences(of: ".", with: ",") : text
    }

    // MARK: 2b · Installing (Beta B design §2.4, plan §7.3)

    private func installing(_ i: SetupScreen.Installing) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack { Spacer(); Text(l("Installing Briglia", "Installazione di Briglia")).font(Theme.title(21)).foregroundStyle(Theme.ink); Spacer() }
            Card {
                VStack(alignment: .leading, spacing: 11) {
                    installRow(.downloading, l("Downloading Briglia", "Download di Briglia"), i)
                    installRow(.checking, l("Checking its signature", "Verifica della firma"), i)
                    installRow(.installing, l("Installing", "Installazione"), i)
                    HStack(spacing: 10) {
                        Image(systemName: i.installed ? "circle.dotted" : "circle").font(.system(size: 12)).foregroundStyle(Theme.faint).frame(width: 16)
                        Text(l("Tools (continues in the background)", "Strumenti (continua in background)")).font(Theme.body(12.5)).foregroundStyle(Theme.soft)
                    }
                }
            }
            .padding(.top, 18)
            if i.installed {
                Text(l("Briglia is installed. The tools will finish on their own.", "Briglia è installato. Gli strumenti finiranno da soli."))
                    .font(Theme.body(12.5)).foregroundStyle(Theme.ink).padding(.top, 14)
            } else if let problem = i.problem {
                Text(installProblem(problem, i)).font(Theme.body(12.5, weight: .medium))
                    .foregroundStyle(problem == "writer_busy" || problem == "offline" ? Theme.ink : Theme.warn)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 14)
            }
            if !i.details.isEmpty {
                Button(i.showDetails ? l("Hide details", "Nascondi dettagli") : l("Show details", "Mostra dettagli")) { send(.toggleDetails) }
                    .buttonStyle(LinkStyle()).padding(.top, 8)
                if i.showDetails {
                    Text(i.details.joined(separator: "\n")).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.soft)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                }
            }
            Spacer(minLength: 10)
            if let primary = screen.primary {
                footer(back: false, primary: primary.event == .repair ? l("Repair", "Ripara") : l("Try again", "Riprova"))
            } else {
                Color.clear.frame(height: 30).padding(.bottom, 34)
            }
        }
    }

    private func installRow(_ step: CLIInstallStep, _ text: String, _ i: SetupScreen.Installing) -> some View {
        let done = i.done.contains(step) || i.installed
        let now = !done && i.step == step && i.running
        return HStack(spacing: 10) {
            Group {
                if done { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.ok) }
                else if now { ProgressView().controlSize(.small) }
                else { Image(systemName: "circle").font(.system(size: 12)).foregroundStyle(Theme.faint) }
            }
            .frame(width: 16)
            Text(text).font(Theme.body(12.5, weight: now ? .semibold : .regular)).foregroundStyle(done || now ? Theme.ink : Theme.soft)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? l("done", "fatto") : now ? l("under way", "in corso") : "")
    }

    private func installProblem(_ problem: String, _ i: SetupScreen.Installing) -> String {
        switch problem {
        case "offline":
            return l("No internet connection. Briglia will try again when you are back online.",
                     "Nessuna connessione a internet. Briglia riproverà quando sarai di nuovo online.")
        case "refused":
            return l("The download could not be verified, so nothing was installed. Try again later; if it happens again, write to us.",
                     "Non è stato possibile verificare il download, quindi non è stato installato nulla. Riprova più tardi; se succede di nuovo, scrivici.")
        case "disk_full":
            let free = i.freeBytes ?? 0
            let missing = max(CLIRelease.neededFreeBytes - free, 100_000_000)
            return l("Not enough free space. Free about {x} and try again.", "Spazio libero insufficiente. Libera circa {x} e riprova.")
                .replacingOccurrences(of: "{x}", with: Self.size(missing, l.lang))
        case "writer_busy":
            return l("Briglia is being installed by another program on this Mac. This app will continue when it has finished.",
                     "Briglia viene installato da un altro programma su questo Mac. Questa app continuerà quando avrà finito.")
        case "interrupted":
            return l("Briglia's installation was interrupted.", "L'installazione di Briglia è stata interrotta.")
        default:
            return l("Briglia could not be installed. Try again; if it happens again, write to us.",
                     "Non è stato possibile installare Briglia. Riprova; se succede di nuovo, scrivici.")
        }
    }

    // MARK: 3 · Permissions

    private func status(_ text: String, good: Bool?) -> some View {
        HStack(spacing: 4) {
            if good == true { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)) }
            else if good == nil { Image(systemName: "circle.dotted").font(.system(size: 10)) }
            else { Image(systemName: "exclamationmark.circle").font(.system(size: 10)) }
            Text(text)
        }
        .font(Theme.body(11.5, weight: .medium))
        .foregroundStyle(good == true ? Theme.ok : (good == nil ? Theme.soft : Theme.warn))
    }

    private func permissionRow<Extra: View>(_ symbol: String, _ title: String, _ line: String, status: some View, @ViewBuilder extra: () -> Extra) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.cream).frame(width: 30, height: 30)
                Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(Theme.chestnut)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(Theme.body(12.5, weight: .semibold)).foregroundStyle(Theme.ink)
                    Spacer()
                    status
                }
                Text(line).font(Theme.body(12)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true)
                extra()
            }
        }
        .padding(.vertical, 12)
    }

    private func permissions(_ p: SetupScreen.Permissions) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack { Spacer(); Text(l("Let {name} work on this Mac", "Permetti a {name} di lavorare su questo Mac")).font(Theme.title(19)).foregroundStyle(Theme.ink); Spacer() }
            Card(padding: 0) {
                VStack(spacing: 0) {
                    permissionRow("folder", l("Access to your files", "Accesso ai tuoi file"),
                                  l("So {name} can read and organise your files.", "Così {name} può leggere e organizzare i tuoi file."),
                                  status: accessStatus(p.access)) {
                        if p.access == .partial {
                            Text(l("Briglia can access the protected folders you allowed. Other protected folders may remain unavailable.",
                                   "Briglia può accedere alle cartelle protette che hai consentito. Altre cartelle protette potrebbero restare non disponibili."))
                                .font(Theme.body(11.5)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true)
                            if !p.unavailable.isEmpty {
                                Text(l("Not available now: ", "Non disponibili ora: ") + p.unavailable.joined(separator: " · ")).font(Theme.body(11.5)).foregroundStyle(Theme.soft)
                            }
                            Button(l("Give full access · recommended", "Concedi accesso completo · consigliato")) { send(.openPrivacySettings) }.buttonStyle(Pill(small: true))
                        } else if p.access != .full {
                            Button(l("Open System Settings", "Apri Impostazioni di Sistema")) { send(.openPrivacySettings) }.buttonStyle(Pill(small: true)).padding(.top, 2)
                            Text(l("Under Full Disk Access, turn on Briglia. This window notices by itself. macOS may ask for your password or Touch ID.",
                                   "In Accesso completo al disco, attiva Briglia. Questa finestra se ne accorge da sola. macOS potrebbe chiederti la password o il Touch ID."))
                                .font(Theme.body(11.5)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Rectangle().fill(Theme.line).frame(height: 1)
                    permissionRow("doc.text", l("Documents folder", "Cartella Documenti"),
                                  l("So {name} can keep the projects it works on in Documents › Briglia.",
                                    "Così {name} può tenere in Documenti › Briglia i progetti su cui lavora."),
                                  status: documentsStatus(p.documents, fullAccess: p.access == .full)) {
                        documentsActions(p.documents, fullAccess: p.access == .full)
                    }
                    Rectangle().fill(Theme.line).frame(height: 1)
                    permissionRow("clock", l("Run in the background", "Esecuzione in background"),
                                  l("So {name} keeps working when this window is closed, and starts when you log in.",
                                    "Così {name} continua a lavorare quando questa finestra è chiusa e si avvia quando accedi."),
                                  status: backgroundStatus(p.background)) {
                        if p.background == .requiresApproval {
                            Button(l("Open Login Items", "Apri Elementi login")) { send(.openLoginItems) }.buttonStyle(Pill(small: true))
                        }
                    }
                    Rectangle().fill(Theme.line).frame(height: 1)
                    permissionRow("sun.max", l("Keep this Mac awake", "Tieni attivo questo Mac"),
                                  p.keepAwakeState == "checking" && !p.keepAwake ? l("Reading what is saved…", "Lettura dell'impostazione salvata…")
                                  : p.keepAwake ? l("So {name} can work while you are away. This Mac does not go to sleep by itself while {name} is on.",
                                                  "Così {name} può lavorare anche quando non ci sei. Questo Mac non va in stop da solo mentre {name} è acceso.")
                                              : l("This Mac may go to sleep while {name} is on, and {name} stops until it wakes.",
                                                  "Questo Mac potrebbe andare in stop mentre {name} è acceso, e {name} si ferma finché non si riattiva."),
                                  status: HStack(spacing: 8) {
                                      keepAwakeStatus(p)
                                      Switch(isOn: Binding(get: { p.keepAwake }, set: { send(.keepAwake($0)) }), label: l("Keep this Mac awake", "Tieni attivo questo Mac"),
                                             enabled: p.adopted && !(p.keepAwakeState == "checking" && !p.keepAwake))
                                  }) {
                        if p.laptop {
                            Text(l("On a MacBook, closing the lid can still put it to sleep, and {name} with it. Keeping it awake with the lid closed needs power and an external display.",
                                   "Su un MacBook, chiudere lo schermo può comunque mandarlo in stop, e {name} con lui. Per tenerlo attivo a schermo chiuso servono l'alimentazione e un monitor esterno."))
                                .font(Theme.body(11.5)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 14)
            }
            .padding(.top, 14)
            if let problem = permissionsProblem(p) {
                Text(problem).font(Theme.body(11.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
            }
            Button(l("Continue with less access ›", "Continua con meno accesso ›")) { send(.lessAccess) }.buttonStyle(LinkStyle()).padding(.top, 12)
                .opacity(p.access == .full || !p.adopted ? 0 : 1).disabled(!p.adopted)
            Spacer(minLength: 8)
            footer(primary: l("Continue", "Continua"))
        }
    }

    private func accessStatus(_ state: AccessProbe.State?) -> some View {
        switch state {
        case .full?: return status(l("Full access", "Accesso completo"), good: true)
        case .partial?: return status(l("Some protected folders", "Alcune cartelle protette"), good: true)
        case .notDetected?: return status(l("Not detected yet", "Non ancora rilevato"), good: nil)
        case .couldNotCheck?: return status(l("Could not check", "Verifica non riuscita"), good: false)
        case nil: return status(l("Checking…", "Verifica…"), good: nil)
        }
    }
    /// Full access covers the Documents folder: nothing is asked then.
    private func documentsStatus(_ d: DocumentsAccess, fullAccess: Bool) -> some View {
        if fullAccess { return status(l("Covered by full access", "Coperta dall'accesso completo"), good: true) }
        switch d {
        case .allowed: return status(l("Allowed", "Consentita"), good: true)
        case .refused: return status(l("Not allowed", "Non consentita"), good: false)
        case .asking: return status(l("Waiting for your answer…", "In attesa della tua risposta…"), good: nil)
        case .unknown: return status(l("Not asked yet", "Non ancora chiesta"), good: nil)
        }
    }

    @ViewBuilder private func documentsActions(_ d: DocumentsAccess, fullAccess: Bool) -> some View {
        if !fullAccess {
            switch d {
            case .unknown:
                Button(l("Allow…", "Consenti…")) { send(.allowDocuments) }.buttonStyle(Pill(small: true)).padding(.top, 2)
                Text(l("macOS asks once. Choose Allow.", "macOS lo chiede una volta. Scegli Consenti."))
                    .font(Theme.body(11.5)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
            case .asking:
                Text(l("Answer the question macOS is showing.", "Rispondi alla domanda che macOS sta mostrando."))
                    .font(Theme.body(11.5)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
            case .refused:
                Button(l("Open System Settings", "Apri Impostazioni di Sistema")) { send(.openDocumentsSettings) }.buttonStyle(Pill(small: true)).padding(.top, 2)
                Text(l("Under Files and Folders, turn on Documents for Briglia.", "In File e cartelle, attiva Documenti per Briglia."))
                    .font(Theme.body(11.5)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
            case .allowed:
                EmptyView()
            }
        }
    }

    private func backgroundStatus(_ item: BackgroundItem) -> some View {
        switch item {
        case .enabled: return status(l("Allowed", "Consentita"), good: true)
        case .requiresApproval: return status(l("Turned off in System Settings", "Disattivata in Impostazioni di Sistema"), good: false)
        default: return status(l("Checking…", "Verifica…"), good: nil)
        }
    }
    private func keepAwakeStatus(_ p: SetupScreen.Permissions) -> some View {
        switch p.keepAwakeState {
        case "working": return status(l("Working", "Attivo"), good: true)
        case "off": return status(l("Off", "Disattivato"), good: nil)
        case "failed": return status(l("Could not turn on", "Attivazione non riuscita"), good: false)
        default: return status(l("Checking…", "Verifica…"), good: nil)
        }
    }

    /// Why the step cannot go on, in words. Nothing is said while the adoption is simply still under way.
    private func permissionsProblem(_ p: SetupScreen.Permissions) -> String? {
        switch p.problem {
        case nil: return nil
        case "background"?: return l("Allow Briglia in Login Items first. Then this step goes on by itself.", "Prima consenti Briglia in Elementi login. Poi questo passaggio prosegue da solo.")
        case "starter"?: return l("Briglia's background part is not answering yet. This window keeps trying.", "La parte in background di Briglia non risponde ancora. Questa finestra continua a provare.")
        case "could_not_save"?: return l("Briglia could not save this. Try again.", "Briglia non è riuscito a salvare. Riprova.")
        case "not_found"?: return l("Briglia was not found on this Mac any more.", "Briglia non è più stato trovato su questo Mac.")
        default: return l("Briglia on this Mac could not be checked. This window keeps trying; updating Briglia may help.", "Non è stato possibile verificare Briglia su questo Mac. Questa finestra continua a provare; aggiornare Briglia può aiutare.")
        }
    }

    // MARK: 4 · The first assistant's character and name (new installations)

    private func assistant(_ a: SetupScreen.Assistant) -> some View {
        VStack(spacing: 0) {
            Text(l("Choose your assistant", "Scegli il tuo assistente")).font(Theme.title(20)).foregroundStyle(Theme.ink)
                .multilineTextAlignment(.center)
            Text(l("Pick a character and a name. You can change both later.", "Scegli un personaggio e un nome. Potrai cambiarli in seguito."))
                .font(Theme.body(12.5)).foregroundStyle(Theme.soft).multilineTextAlignment(.center).padding(.top, 10)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                ForEach(AssistantCharacter.allCases, id: \.self) { character(for: $0, selected: $0 == a.character) }
            }
            .padding(.top, 20)
            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 9) {
                    Text(l("Name", "Nome")).font(Theme.body(12.5, weight: .semibold)).foregroundStyle(Theme.ink)
                    TextField(l("Name", "Nome"), text: Binding(get: { a.name }, set: { send(.assistantName($0)) }))
                        .textFieldStyle(.roundedBorder)
                    if a.status == "failed" {
                        Text(l("This could not be saved. Try again, or skip it for now.", "Non è stato possibile salvare. Riprova, oppure salta per ora."))
                            .font(Theme.body(11.5)).foregroundStyle(Theme.warn)
                    } else if a.savedName == nil {
                        Text(l("Write a name of up to 40 characters.", "Scrivi un nome di al massimo 40 caratteri."))
                            .font(Theme.body(11.5)).foregroundStyle(Theme.warn)
                    }
                }
            }
            .padding(.top, 18)
            Spacer(minLength: 10)
            footer(primary: l("Continue", "Continua"), secondary: a.status == "saving" ? nil : (l("Skip", "Salta"), SetupEvent.assistantSkip))
        }
        .disabled(a.status == "saving")
    }

    private func character(for character: AssistantCharacter, selected: Bool) -> some View {
        let still = character.resource(.still, dark: colorScheme == .dark)
        return Button { send(.assistantCharacter(character)) } label: {
            VStack(spacing: 4) {
                if let image = Resources.image((still as NSString).deletingPathExtension) {
                    Image(nsImage: image).resizable().interpolation(.high).frame(width: 76, height: 76).accessibilityHidden(true)
                }
                Text(verbatim: character.suggestedName).font(Theme.body(12, weight: .medium)).foregroundStyle(Theme.ink)
            }
            .padding(.vertical, 8).frame(maxWidth: .infinity)
            // No fill: the pictures carry the window's own background and would show as a square on another colour.
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(selected ? Theme.chestnut : .clear, lineWidth: 1.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: character.suggestedName))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: 5 · Its own email address (AgentMail), optional

    private func email(_ e: SetupScreen.Email) -> some View {
        VStack(spacing: 0) {
            ZStack {
                Circle().fill(Theme.cream).frame(width: 64, height: 64)
                Image(systemName: "envelope").font(.system(size: 24)).foregroundStyle(Theme.chestnut)
            }
            Text(l("Give {name} its own email address?", "Dare a {name} un indirizzo email tutto suo?")).font(Theme.title(20)).foregroundStyle(Theme.ink)
                .multilineTextAlignment(.center).padding(.top, 14)
            Text(l("With its own inbox, {name} never reads or sends from your real email. It works like an employee with a company address, kept separate from your accounts.",
                   "Con una casella tutta sua, {name} non legge e non invia mai dalla tua vera email. Funziona come un dipendente con un indirizzo aziendale, separato dai tuoi account."))
                .font(Theme.body(12.5)).foregroundStyle(Theme.soft).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
            if e.entering {
                Card(padding: 16) {
                    VStack(alignment: .leading, spacing: 9) {
                        Text(l("AgentMail key", "Chiave AgentMail")).font(Theme.body(12.5, weight: .semibold)).foregroundStyle(Theme.ink)
                        SecretField(text: Binding(get: { e.key }, set: { send(.emailKey($0)) }), placeholder: "am_…")
                            .disabled(e.status == "checking" || e.status == "saving" || e.status?.hasPrefix("saved") == true)
                        HStack {
                            Button(l("Get a key at agentmail.to ›", "Ottieni una chiave su agentmail.to ›")) { send(.openAgentMail) }.buttonStyle(LinkStyle())
                            Spacer()
                            switch e.status {
                            case "checking": Text(l("Checking the key…", "Verifica della chiave…")).font(Theme.body(11.5)).foregroundStyle(Theme.soft)
                            case "saving": Text(l("Saving…", "Salvataggio…")).font(Theme.body(11.5)).foregroundStyle(Theme.soft)
                            case "rejected": Text(l("AgentMail did not accept this key.", "AgentMail non ha accettato questa chiave.")).font(Theme.body(11.5)).foregroundStyle(Theme.warn)
                            case "failed": Text(l("The key could not be saved. Try again.", "Non è stato possibile salvare la chiave. Riprova.")).font(Theme.body(11.5)).foregroundStyle(Theme.warn)
                            case "saved_unchecked", "saved_unchecked_idle": Text(l("Saved.", "Salvata.")).font(Theme.body(11.5)).foregroundStyle(Theme.soft)
                            default: EmptyView()
                            }
                        }
                        if e.status?.hasPrefix("saved_unchecked") == true {
                            Text((e.status == "saved_unchecked_idle" ? l("{name} starts using it as soon as it is idle. ", "{name} inizierà a usarla appena sarà libero. ") : "")
                                 + l("AgentMail could not be reached to check the key once more. {name} tries again by itself.",
                                     "Non è stato possibile raggiungere AgentMail per un'ulteriore verifica della chiave. {name} riproverà da solo."))
                                .font(Theme.body(11.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text(l("The key goes straight into Briglia's own storage on this Mac. This app does not keep it.",
                                   "La chiave va direttamente nell'archivio di Briglia su questo Mac. Questa app non la conserva."))
                                .font(Theme.body(11.5)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.top, 20)
            }
            Spacer(minLength: 10)
            if e.entering, e.status?.hasPrefix("saved") == true {
                footer(primary: l("Continue", "Continua"))
            } else if e.entering {
                footer(primary: l("Save", "Salva"), secondary: e.status == "saving" ? nil : (l("Skip", "Salta"), SetupEvent.emailSkip))
            } else {
                HStack {
                    Button(l("Back", "Indietro")) { send(.back) }.buttonStyle(LinkStyle())
                    Spacer()
                    Button(l("Yes, set it up", "Sì, configuralo")) { send(.emailYes) }.buttonStyle(Pill(filled: false))
                    primaryButton(l("Skip", "Salta"))
                }
                .padding(.bottom, 34)
            }
        }
    }

    // MARK: 6 · Run it in the background (a Briglia that runs in Terminal)

    private func moveProblem(_ problem: String?) -> String? {
        switch problem {
        case nil: return nil
        case "channel"?: return l("Update Briglia to chat here, or pair an iPhone or Telegram in the full settings.",
                                  "Aggiorna Briglia per scrivere qui oppure abbina un iPhone o Telegram nelle impostazioni complete.")
        case "not_known"?: return l("Briglia could not read its pairing data. Nothing was changed. Try again in a moment.", "Briglia non è riuscito a leggere i dati di abbinamento. Non è stato cambiato nulla. Riprova tra poco.")
        case "could_not_save"?: return l("Briglia could not save this. Nothing was changed. Try again.", "Briglia non è riuscito a salvare. Non è stato cambiato nulla. Riprova.")
        case "supervised"?: return WindowModel.otherRunner(l)
        case "no_answer"?: return l("This app could not confirm whether the move was started. This window shows it as soon as it is known.",
                                    "Questa app non ha potuto confermare se lo spostamento è iniziato. Questa finestra lo mostra appena si sa.")
        default: return l("That did not work. Nothing was changed. Try again.", "Non ha funzionato. Non è stato cambiato nulla. Riprova.")
        }
    }

    private func move(_ busy: Bool, _ problem: String?) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 22) {
                VStack(spacing: 6) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.sunken).frame(width: 56, height: 56)
                        Image(systemName: "terminal").font(.system(size: 22)).foregroundStyle(Theme.soft)
                    }
                    Text(l("Terminal window", "Finestra del Terminale")).font(Theme.body(10.5)).foregroundStyle(Theme.soft)
                }
                Image(systemName: "arrow.right").foregroundStyle(Theme.faint)
                VStack(spacing: 6) {
                    Mascot(size: 56)
                    Text(l("Background", "Background")).font(Theme.body(10.5)).foregroundStyle(Theme.soft)
                }
            }
            .padding(.top, 20)
            Text(l("Run {name} in the background?", "Eseguire {name} in background?")).font(Theme.title(21)).foregroundStyle(Theme.ink).padding(.top, 22)
            Text(busy ? l("{name} is in the middle of something. It will move when it is idle.", "{name} è nel mezzo di un lavoro. Si sposterà quando sarà libero.")
                      : l("Right now {name} runs in a Terminal window and stops when that window closes. This app can keep it running in the background and start it when you log in.",
                          "Ora {name} è in esecuzione in una finestra del Terminale e si ferma quando la chiudi. Questa app può tenerlo in funzione in background e avviarlo quando accedi."))
                .font(Theme.body(12.5)).foregroundStyle(Theme.ink).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.top, 14)
            Text(l("{name} restarts once. Your conversation is kept. It keeps the tool folders it used in Terminal; other settings your Terminal adds are not carried over.",
                   "{name} si riavvia una volta. La conversazione resta. Mantiene le cartelle degli strumenti che usava nel Terminale; le altre impostazioni aggiunte dal Terminale non vengono trasferite."))
                .font(Theme.body(11.5)).foregroundStyle(Theme.soft).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.top, 12)
            if let text = moveProblem(problem) {
                Text(text).font(Theme.body(11.5)).foregroundStyle(Theme.warn).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
            }
            Spacer(minLength: 10)
            HStack {
                Spacer()
                Button(busy ? l("Cancel", "Annulla") : l("Not now", "Non ora")) { send(.notNow) }.buttonStyle(Pill(filled: false))
                primaryButton(busy ? l("Move when idle", "Sposta quando è libero") : l("Run in the background", "Esegui in background"))
                Spacer()
            }
            .padding(.bottom, 34)
        }
    }

    // MARK: Reinstall (§3.5)

    private func reinstall(_ r: SetupScreen.Reinstall) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(l("Briglia needs to be reinstalled", "Briglia va reinstallato")).font(Theme.title(21)).foregroundStyle(Theme.ink)
            (Text(l("Some of Briglia's files on this Mac are missing or damaged, so this app can't start it. Reinstalling fixes this. ",
                    "Alcuni file di Briglia su questo Mac mancano o sono danneggiati, quindi questa app non può avviarlo. Reinstallarlo risolve il problema. "))
             + Text(l("Your memory and settings are kept.", "La memoria e le impostazioni restano.")).bold())
                .font(Theme.body(12.5)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true).padding(.top, 12)
            VStack(alignment: .leading, spacing: 8) {
                Text(r.command).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Theme.ink)
                    .textSelection(.enabled).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(r.copied ? l("Copied", "Copiato") : l("Copy command", "Copia comando")) { send(.copyCommand) }.buttonStyle(Pill(filled: false))
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.sunken))
            .padding(.top, 14)
            Text(l("Open Terminal (Applications › Utilities › Terminal), paste with ⌘V, press Return, and wait until it says it has finished. Then come back here.",
                   "Apri Terminale (Applicazioni › Utility › Terminale), incolla con ⌘V, premi Invio e aspetta che dica di aver finito. Poi torna qui."))
                .font(Theme.body(11.5)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true).padding(.top, 12)
            if r.stillBroken {
                Text(l("Briglia still can't be started. When the command has finished, check again.",
                       "Briglia non si può ancora avviare. Quando il comando ha finito, controlla di nuovo."))
                    .font(Theme.body(11.5)).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
            }
            if !r.details.isEmpty {
                Button(r.showDetails ? l("Hide details", "Nascondi dettagli") : l("Show details", "Mostra dettagli")) { send(.toggleDetails) }
                    .buttonStyle(LinkStyle()).padding(.top, 10)
                if r.showDetails {
                    Text(r.details.joined(separator: "\n")).font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.faint)
                        .textSelection(.enabled).lineLimit(6).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                }
            }
            Spacer(minLength: 10)
            HStack {
                Spacer()
                primaryButton(r.checking ? l("Checking…", "Controllo…") : l("Check again", "Controlla di nuovo"))
            }
            .padding(.bottom, 34)
        }
    }

    // MARK: 6 · Done

    private func tick(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.ok).padding(.top, 2)
            Text(text).font(Theme.body(12)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// What setup left open, each with what it means and the way to finish it.
    private func stillMissing(_ d: SetupScreen.Done) -> some View {
        let missing = d.missing
        return Card(padding: 16) {
            VStack(alignment: .leading, spacing: 13) {
                Text(missing == [.toolsLoading] ? l("Still going on", "Ancora in corso") : l("Still missing", "Manca ancora"))
                    .font(Theme.body(12.5, weight: .semibold)).foregroundStyle(Theme.ink)
                ForEach(Array(missing.enumerated()), id: \.offset) { _, item in
                    switch item {
                    case .access(let some):
                        openItem(some ? l("{name} can open only some of your folders.", "{name} può aprire solo alcune delle tue cartelle.")
                                      : l("{name} has no access to many of your files.", "{name} non ha accesso a molti dei tuoi file."),
                                 d.canGiveAccess ? l("Give access…", "Concedi l'accesso…") : nil, .giveAccess)
                    case .background:
                        openItem(l("Briglia is not allowed to run in the background. Without that, {name} cannot start.",
                                   "Briglia non è autorizzato a funzionare in background. Senza, {name} non può avviarsi."),
                                 l("Open Login Items", "Apri Elementi login"), .openLoginItems)
                    case .provider:
                        openItem(l("{name} has no AI provider yet and cannot answer. Add one from Briglia's window.",
                                   "{name} non ha ancora un fornitore di AI e non può rispondere. Aggiungilo dalla finestra di Briglia."), nil, nil)
                    case .tools:
                        openItem(l("The tools for documents, audio and video could not be installed.", "Non è stato possibile installare gli strumenti per documenti, audio e video."),
                                 l("Try again", "Riprova"), .toolsAgain)
                    case .toolsLoading:
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "arrow.down").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.soft).padding(.top, 2)
                            Text(l("The tools for documents, audio and video are still being downloaded. You don't have to wait.",
                                   "Gli strumenti per documenti, audio e video sono ancora in download. Non serve aspettare."))
                                .font(Theme.body(12)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func openItem(_ text: String, _ button: String?, _ event: SetupEvent?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.warn).padding(.top, 2)
            Text(text).font(Theme.body(12)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let button, let event {
                Button(button) { send(event) }.buttonStyle(Pill(filled: false, small: true)).fixedSize()
            }
        }
    }

    private func done(_ d: SetupScreen.Done) -> some View {
        VStack(spacing: 0) {
            PowerButton(look: d.state == "on" ? .on : (d.state == "moving" ? .pulsingOn : (d.state == "off" ? .off : .outlined)), label: "", size: 84, defaultAction: false) {}
                .allowsHitTesting(false).padding(.top, 14)
            Text(d.noChannel ? l("One step left", "Manca un passo")
                 : d.state == "off" ? (d.almostReady ? l("{name} is almost ready", "{name} è quasi pronto") : l("{name} is ready", "{name} è pronto"))
                 : d.state == "moving" ? l("{name} is moving to the background…", "{name} sta passando in background…")
                 : l("{name} is on", "{name} è acceso")).font(Theme.title(23)).foregroundStyle(Theme.ink).padding(.top, 12)
            Text(d.noChannel ? l("Update Briglia to chat here, or pair your iPhone or Telegram.", "Aggiorna Briglia per scrivere qui oppure abbina il tuo iPhone o Telegram.")
                 : d.chat ? l("You can also pair your iPhone or Telegram.", "Puoi anche abbinare il tuo iPhone o Telegram.")
                 : d.state == "off" ? l("Turn it on from Briglia's window whenever you like.", "Accendilo dalla finestra di Briglia quando vuoi.")
                 : d.state == "moving" ? l("It restarts once. This takes a moment; you can close this window.", "Si riavvia una volta. Ci vuole un momento; puoi chiudere questa finestra.")
                 : l("Update Briglia to chat on this Mac.", "Aggiorna Briglia per scrivere da questo Mac."))
                .font(Theme.body(12.5)).foregroundStyle(Theme.soft).padding(.top, 8)
            if !d.missing.isEmpty { stillMissing(d).padding(.top, 20) }
            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 11) {
                    if let outside = d.runsOutside(l) {
                        tick(outside)
                    } else {
                        tick(d.state == "on" ? l("It keeps working when you close this window.", "Continua a lavorare quando chiudi questa finestra.")
                                             : l("Once it is on, it keeps working when you close the window.", "Una volta acceso, continua a lavorare quando chiudi la finestra."))
                        tick(d.state == "on" ? l("It starts by itself when you log in to this Mac.", "Si avvia da solo quando accedi a questo Mac.")
                                             : l("Once it is on, it starts by itself when you log in to this Mac.", "Una volta acceso, si avvia da solo quando accedi a questo Mac."))
                    }
                    if let awake = d.keepAwake {
                        tick(awake ? l("This Mac stays awake while {name} is on.", "Questo Mac resta attivo mentre {name} è acceso.")
                                   : l("This Mac may go to sleep while {name} is on.", "Questo Mac potrebbe andare in stop mentre {name} è acceso."))
                    }
                    if d.laptop, d.keepAwake == true {
                        tick(l("On a MacBook, closing the lid can still put it to sleep, and {name} with it.", "Su un MacBook, chiudere lo schermo può comunque mandarlo in stop, e {name} con lui."))
                    }
                }
            }
            .padding(.top, d.missing.isEmpty ? 24 : 12)
            Spacer(minLength: 10)
            HStack(spacing: 10) {
                Spacer()
                if d.chat {
                    Button(l("Pair iPhone or Telegram…", "Abbina iPhone o Telegram…")) { send(.pair) }.buttonStyle(Pill(filled: false))
                    primaryButton(d.turnsOn ? l("Turn on and chat", "Accendi e scrivi") : l("Open chat", "Apri chat"))
                } else if d.noChannel {
                    Button(l("Later", "Più tardi")) { send(.finish) }.buttonStyle(Pill(filled: false))
                    primaryButton(l("Pair…", "Abbina…"))
                } else {
                    primaryButton(l("Done", "Fine"))
                }
            }
            .padding(.bottom, 34)
        }
    }
}

extension SetupScreen.Found {
    var canContinue: Bool {
        switch self {
        case .installed, .resume: return true
        // Free space not known is not "too little": the install itself then says what it meets.
        case .install(_, let free, _): return (free ?? .max) >= CLIRelease.neededFreeBytes
        default: return false
        }
    }

    /// The consent to an install by this app (a fresh one, or carrying on its own): the as-is paragraph is on it (§2.3).
    var isConsentToInstall: Bool {
        switch self {
        case .install, .resume: return true
        default: return false
        }
    }

    var problem: String? {
        switch self {
        case .install(_, _, let problem), .resume(let problem), .installed(_, let problem): return problem
        default: return nil
        }
    }
}

/// A field for a secret: its characters are never shown, and the view draws
/// only dots, so that a screenshot of it can never contain the value.
public struct SecretField: View {
    @Binding var text: String
    var placeholder: String
    public init(text: Binding<String>, placeholder: String) { _text = text; self.placeholder = placeholder }
    public var body: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.paper)
            RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.line, lineWidth: 1)
            SecureField(placeholder, text: $text).textFieldStyle(.plain).font(Theme.body(12.5)).padding(.horizontal, 10)
        }
        .frame(height: 30)
    }
}
