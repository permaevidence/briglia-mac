import Foundation
import HostKit

/// What the user can ask for from the window. The app turns each into one
/// request to the starter (or into opening something); the window model
/// never does anything by itself.
public enum Action: Equatable, Sendable {
    case none
    /// A press of On: the first-start prompt comes first until the install is established.
    case start
    case stop(instance: String?, confirmed: Bool)
    /// Off while a task runs: ask once, then `stop(confirmed: true)`.
    case askBusy(instance: String?)
    case turnOffAnyway(id: String)
    case cancel(id: String)
    case retry
    /// The CLI could not record that its tools are wanted: asked for again (B2b round 2, note).
    case setUpToolsAgain
    case showDetails
    case move(instance: String)
    case moveWhenIdle(instance: String)
    case openFullSettings
    case openLoginItems
    case giveAccess
    case keepAwake(Bool)
    case pair
    case addProvider
    case openSetup
    /// The app asks macOS for the Documents folder now (its window is in front).
    case allowDocuments
    /// System Settings › Privacy & Security › Files and Folders.
    case openDocumentsSettings
    /// The background item is missing after setup (Beta B design §4.2): register it once, by hand. Never automatic.
    case registerAgain
    /// "Stop using the app" (Beta B design §7.1), confirmed: the leave is recorded, then Off.
    case stopUsingApp
    /// The leave's Off did not come, or a step could not be saved: ask again.
    case leaveTryAgain
    /// The footer's "Update available": the notice, asked over the main window (Beta B design §8.5).
    case showUpdate
    /// [Update] on the notice: a new check bound to this release, then the install (§8.5 "On [Update]"). `serial` names
    /// the notice the question came from: [Later] applies to it alone, and the question goes when it is no longer shown.
    case installUpdate(digest: String, serial: Int)
    /// Retry opening the installed copy after an exchange.
    case openAgain
    /// Give up leaving while Off is still being asked for (nothing has been unregistered yet).
    case leaveCancel
    /// Look again at what is left (or read the record again).
    case leaveCheckAgain
    /// The result sheet again.
    case showLeaveResult
    /// The leave is finished: forget it, and quit the app.
    case leaveQuit
    /// The leave is finished: forget it, and set the app up again.
    case leaveSetUpAgain
}

extension Action {
    /// The action's name without its details. A lab story names the action it expects before it
    /// presses anything, and nothing else is pressed. Every action has its own name.
    public var kind: String {
        switch self {
        case .none: return "none"
        case .start: return "start"
        case .stop: return "stop"
        case .askBusy: return "askBusy"
        case .turnOffAnyway: return "turnOffAnyway"
        case .cancel: return "cancel"
        case .retry: return "retry"
        case .setUpToolsAgain: return "setUpToolsAgain"
        case .showDetails: return "showDetails"
        case .move: return "move"
        case .moveWhenIdle: return "moveWhenIdle"
        case .openFullSettings: return "openFullSettings"
        case .openLoginItems: return "openLoginItems"
        case .giveAccess: return "giveAccess"
        case .keepAwake: return "keepAwake"
        case .pair: return "pair"
        case .addProvider: return "addProvider"
        case .openSetup: return "openSetup"
        case .allowDocuments: return "allowDocuments"
        case .openDocumentsSettings: return "openDocumentsSettings"
        case .registerAgain: return "registerAgain"
        case .stopUsingApp: return "stopUsingApp"
        case .leaveTryAgain: return "leaveTryAgain"
        case .leaveCancel: return "leaveCancel"
        case .leaveCheckAgain: return "leaveCheckAgain"
        case .showLeaveResult: return "showLeaveResult"
        case .leaveQuit: return "leaveQuit"
        case .leaveSetUpAgain: return "leaveSetUpAgain"
        case .showUpdate: return "showUpdate"
        case .installUpdate: return "installUpdate"
        case .openAgain: return "openAgain"
        }
    }
}

public enum ButtonLook: String, Equatable, Sendable {
    case on, off, outlined, dimmed, pulsingOn = "pulsing_on", pulsingOff = "pulsing_off", attention
}

public struct Banner: Equatable, Sendable {
    public enum Icon: String, Sendable { case terminal, folder, clock, warning, person, sparkle }
    public var icon: Icon
    public var text: String
    public var button: String?
    public var action: Action
    public var secondary: [(String, Action)] { extra.map { ($0.label, $0.action) } }
    public struct Extra: Equatable, Sendable { public var label: String; public var action: Action }
    public var extra: [Extra] = []
}

/// The whole face of the main window (plan §21.4), as plain values.
public struct MainFace: Equatable, Sendable {
    /// The row of the plan's table that matched, for tests and for the screenshot names.
    public var row: String
    public var name: String
    public var button: ButtonLook
    public var buttonLabel: String
    public var press: Action
    public var title: String
    public var line: String
    /// A small action beside the line ("· Cancel" on a waiting move).
    public var lineAction: Banner.Extra?
    public var banner: Banner?
    public var provider: String
    public var talk: String
    /// The quiet footer line, only when there is news (plan §21.4 item 6): "Update available".
    public var footer: String?
    /// What pressing the footer does.
    public var footerAction: Action? = nil
}

public enum BackgroundItem: String, Equatable, Sendable { case enabled, requiresApproval, notRegistered, notFound, unknown }

public struct WindowInput: Equatable, Sendable {
    public var snapshot: Snapshot?
    public var background: BackgroundItem
    /// Seconds the snapshot's view has been what it is (for the bounds of rows 7, 13 and 16).
    public var sameViewFor: Int
    /// The Documents folder, as the app last found it, and whether full access covers it.
    public var documents: DocumentsAccess
    public var fullAccess: Bool
    /// Setup was finished once, and "Stop using the app" is not under way or done (Beta B design §4.2, §7.1):
    /// only then is a background item that is not registered a fault the window offers to repair.
    public var registrationExpected: Bool
    /// "Stop using the app", under way or finished (Beta B design §7.1).
    public var leave: LeaveFace?
    /// The pairing window is open (it carries a Telegram pairing the starter keeps, if there is one).
    public var pairingWindowOpen: Bool
    /// The CLI could not record that its tools are wanted (plan §21.7; B2b round 2, note): said, with [Try again].
    public var toolsNotMarked: Bool
    /// A release this app may offer now (Beta B design §8.5): the notice's, checked less than a day ago, not put off.
    public var updateVersion: String?
    public var installing: Bool
    public init(snapshot: Snapshot?, background: BackgroundItem = .enabled, sameViewFor: Int = 0,
                documents: DocumentsAccess = .allowed, fullAccess: Bool = false, registrationExpected: Bool = false, leave: LeaveFace? = nil,
                pairingWindowOpen: Bool = false, updateVersion: String? = nil, installing: Bool = false, toolsNotMarked: Bool = false) {
        self.snapshot = snapshot; self.background = background; self.sameViewFor = sameViewFor
        self.documents = documents; self.fullAccess = fullAccess; self.registrationExpected = registrationExpected; self.leave = leave
        self.pairingWindowOpen = pairingWindowOpen; self.updateVersion = updateVersion
        self.installing = installing; self.toolsNotMarked = toolsNotMarked
    }
    /// macOS's question about the Documents folder may be open: the app has no answer of its own and full
    /// access does not cover it. A Briglia started by the app waits, frozen, on that question (measured on a
    /// clean Mac), so it is the likely cause when a start does not answer.
    public var documentsQuestionOpen: Bool { !fullAccess && (documents == .unknown || documents == .asking) }
}

public enum WindowModel {
    public static let waitBound = 30

    public static func name(_ s: Snapshot?) -> String {
        s?.owner?.display.assistantName ?? s?.stored?.display.assistantName ?? "Briglia"
    }

    public static func face(_ input: WindowInput, lang: Lang) -> MainFace {
        var base = stateFace(input, lang: lang)
        // Plan §21.4 item 6: a quiet footer, only when there is news. It opens the notice (Beta B design §8.5).
        if input.installing {
            base.footer = L(lang).installingUpdate
        } else if input.updateVersion != nil {
            base.footer = L(lang, name: base.name)("Update available", "Aggiornamento disponibile")
            base.footerAction = .showUpdate
        }
        guard let leave = input.leave else { return base }
        return leaving(base, leave, L(lang, name: name(input.snapshot)))
    }

    /// The window while "Stop using the app" is under way or finished (Beta B design §7.1). While Off is being asked
    /// for, the face is the state's own, with the leave's banner, and On is not offered.
    static func leaving(_ base: MainFace, _ leave: LeaveFace, _ l: L) -> MainFace {
        var f = base
        f.lineAction = nil
        f.footer = nil
        f.footerAction = nil
        let cancel = Banner.Extra(label: l("Cancel", "Annulla"), action: .leaveCancel)
        guard let phase = leave.phase else {
            f.row = "24"; f.button = .attention; f.press = .none; f.buttonLabel = ""
            f.title = l("Stopping using the app could not be checked", "Non si riesce a verificare l'abbandono dell'app")
            f.line = l("Its record cannot be read. Nothing more is done until it can.", "Il suo registro non si legge. Non si fa altro finché non si potrà.")
            f.banner = Banner(icon: .warning, text: l("Check the app's record again.", "Verifica di nuovo il registro dell'app."),
                              button: l("Check again", "Verifica di nuovo"), action: .leaveCheckAgain)
            return f
        }
        let notSaved = Banner(icon: .warning, text: l("The app could not save this step, so it did nothing more.", "L'app non è riuscita a salvare questo passaggio, quindi non ha fatto altro."),
                              button: l("Try again", "Riprova"), action: .leaveTryAgain)
        switch phase {
        case .stopping:
            if case .start = f.press { f.press = .none; f.buttonLabel = "" }
            if leave.notSaved {
                var b = notSaved; b.extra = [cancel]; f.banner = b
            } else if leave.cannotTell {
                f.banner = Banner(icon: .warning, text: l("The app can't tell whether this is the Briglia you chose to stop using. Cancel, then choose Stop using the app again in Settings › Advanced.",
                                                          "L'app non riesce a capire se questo è il Briglia che hai scelto di non usare più. Annulla, poi scegli di nuovo Smetti di usare l'app in Impostazioni › Avanzate."),
                                  button: l("Cancel", "Annulla"), action: .leaveCancel)
            } else if leave.stuck {
                f.banner = Banner(icon: .warning, text: l("{name} was not turned off, so the app is still in use.", "{name} non è stato spento, quindi l'app è ancora in uso."),
                                  button: l("Try again", "Riprova"), action: .leaveTryAgain, extra: [cancel])
            } else if leave.waitingForStarter {
                f.banner = Banner(icon: .clock, text: l("Stopping using the app: waiting for Briglia's background part to answer.",
                                                        "Abbandono dell'app: in attesa che risponda la parte in background di Briglia."),
                                  button: nil, action: .none, extra: [cancel])
            } else {
                f.banner = Banner(icon: .clock, text: l("Stopping using the app: turning {name} off first.", "Abbandono dell'app: prima si spegne {name}."),
                                  button: nil, action: .none, extra: [cancel])
            }
            return f
        case .unregistering, .verifying:
            f.row = "21"; f.button = .pulsingOff; f.press = .none; f.buttonLabel = ""
            f.title = l("Stopping using the app…", "Abbandono dell'app…")
            f.line = l("Making sure nothing is left running.", "Verifica che non resti nulla in esecuzione.")
            f.banner = leave.notSaved ? notSaved : nil
            return f
        case .done:
            f.row = "22"; f.button = .off; f.press = .none; f.buttonLabel = ""
            f.title = l("You stopped using the app", "Hai smesso di usare l'app")
            f.line = l("{name} is off and won't start when you log in.", "{name} è spento e non partirà quando accedi.")
            f.banner = Banner(icon: .terminal, text: l("{name} still works from Terminal.", "{name} funziona ancora dal Terminale."),
                              button: l("Show how", "Mostra come"), action: .showLeaveResult,
                              extra: [Banner.Extra(label: l("Set up the app again", "Configura di nuovo l'app"), action: .leaveSetUpAgain)])
            return f
        case .failed:
            f.row = "23"; f.button = .attention; f.press = .none; f.buttonLabel = ""
            f.title = l("Something is still running", "Qualcosa è ancora in esecuzione")
            f.line = leave.left.first ?? ""
            f.banner = Banner(icon: .warning, text: l("The app could not finish stopping.", "L'app non è riuscita a finire l'abbandono."),
                              button: l("Check again", "Verifica di nuovo"), action: .leaveCheckAgain,
                              extra: [Banner.Extra(label: l("Show details", "Mostra dettagli"), action: .showLeaveResult)])
            return f
        }
    }

    static func stateFace(_ input: WindowInput, lang: Lang) -> MainFace {
        let s = input.snapshot
        let l = L(lang, name: name(s))
        let display = s?.owner?.display ?? s?.stored?.display
        let on = l("{name} is on", "{name} è acceso")

        var provider = l("Not known yet", "Non ancora noto")
        if let p = display?.provider { provider = [p, display?.model].compactMap { $0 }.joined(separator: " · ") }
        else if s?.owner?.mode == "setup" || s?.stored?.providerConfigured == false { provider = l("Not set up", "Non configurato") }

        // "Not paired yet" is said only when both the phones and Telegram are known; what is known to
        // exist is shown; anything else is "not known yet".
        var talk = l("Turn {name} on to see its phones", "Accendi {name} per vedere i telefoni")
        let telegramConfigured: Bool? = s?.owner != nil ? s?.owner?.telegram : s?.stored?.telegram
        if s?.owner != nil || s?.stored != nil {
            var places = display?.phones ?? []
            if telegramConfigured == true { places.append("Telegram") }
            if !places.isEmpty { talk = places.joined(separator: " · ") }
            else if display?.phones != nil, telegramConfigured == false { talk = l("Not paired yet", "Non ancora abbinato") }
            else if s?.owner != nil { talk = l("Not known yet", "Non ancora noto") }
        }

        func face(_ row: String, _ button: ButtonLook, _ title: String, _ line: String, press: Action = .none, banner: Banner? = nil,
                  lineAction: Banner.Extra? = nil) -> MainFace {
            // The label says what the press does, whatever the ring looks like.
            let label: String
            switch press {
            case .start: label = l("Turn {name} on", "Accendi {name}")
            case .stop, .askBusy, .turnOffAnyway: label = l("Turn {name} off", "Spegni {name}")
            case .cancel: label = l("Cancel", "Annulla")
            case .retry: label = l("Try again", "Riprova")
            case .showDetails: label = l("Show details", "Mostra dettagli")
            case .openFullSettings: label = l("Open full settings", "Apri impostazioni complete")
            case .openLoginItems: label = l("Open Login Items", "Apri Elementi login")
            default: label = ""
            }
            return MainFace(row: row, name: l.name, button: button, buttonLabel: label, press: press, title: title, line: line,
                            lineAction: lineAction, banner: banner, provider: provider, talk: talk, footer: nil)
        }

        // Row 14: the background item is turned off in System Settings. launchd has then ended the starter,
        // so nothing tells the app what runs: with no snapshot the window says what it knows (the app may
        // not run in the background) and claims neither "on" nor "off".
        func notAllowed(known: Bool) -> MainFace {
            face("14", .dimmed,
                 known ? l("{name} is off", "{name} è spento") : l("Briglia cannot run in the background", "Briglia non può funzionare in background"),
                 known ? l("Briglia is not allowed to run in the background.", "Briglia non è autorizzato a funzionare in background.")
                       : l("It is turned off in System Settings.", "È disattivato in Impostazioni di Sistema."),
                 press: .openLoginItems,
                 banner: Banner(icon: .clock, text: l("Allow Briglia to run in the background.", "Consenti a Briglia di funzionare in background."),
                                button: l("Open Login Items", "Apri Elementi login"), action: .openLoginItems))
        }
        guard let s else {
            switch input.background {
            case .requiresApproval:
                return notAllowed(known: false)
            case .notFound:
                // The app's own bundle lacks its background part: nothing in the app can repair that (§4.2).
                return face("19", .dimmed, l("This copy of the app is damaged", "Questa copia dell'app è danneggiata"),
                            l("Download Briglia for Mac again from briglia.dev.", "Scarica di nuovo Briglia per Mac da briglia.dev."))
            case .notRegistered where input.registrationExpected:
                return face("20", .dimmed, l("Briglia can't start by itself", "Briglia non può avviarsi da solo"),
                            l("Its background part is not registered.", "La sua parte in background non è registrata."),
                            press: .registerAgain,
                            banner: Banner(icon: .clock, text: l("Register Briglia's background part again.", "Registra di nuovo la parte in background di Briglia."),
                                           button: l("Register again", "Registra di nuovo"), action: .registerAgain))
            default:
                return face("16", .dimmed, l("Checking…", "Verifica…"), "")
            }
        }
        let owner = s.owner
        let instance = owner?.instanceID
        let pending = s.pending

        // Row 1: run by a supervisor together with other assistants. It wins over everything below.
        if s.view == "supervised" || owner?.ownerKind == "supervised" || owner?.supervisor == true || s.stored?.supervisor == true {
            return face("1", .dimmed, l("{name} runs together with your other assistants", "{name} è in esecuzione insieme agli altri tuoi assistenti"),
                        l("Manage them in the full settings.", "Gestiscili dalle impostazioni complete."), press: .openFullSettings)
        }

        // Row 2: needs attention or repair, or a wait that has passed its bound.
        if let attention = attention(s, input, l) {
            return face("2", .attention, l("{name} needs your attention", "{name} richiede la tua attenzione"), attention.text,
                        press: attention.banner.action, banner: attention.banner)
        }

        // Row 3: the starter is turning something off.
        if pending?.kind == "stop" {
            if s.view == "did_not_answer", let id = pending?.id {
                var banner = Banner(icon: .warning, text: l("{name} did not answer.", "{name} non ha risposto."),
                                    button: pending?.targetOwned == true ? l("Turn off anyway", "Spegni comunque") : nil,
                                    action: pending?.targetOwned == true ? .turnOffAnyway(id: id) : .none)
                banner.extra = [Banner.Extra(label: l("Cancel", "Annulla"), action: .cancel(id: id))]
                return face("3", .pulsingOff, l("Turning off…", "Spegnimento…"), "", banner: banner)
            }
            return face("3", .pulsingOff, l("Turning off…", "Spegnimento…"), "")
        }

        // Row 3a: a pairing start, whether its child is starting or ready.
        if pending?.kind == "pairing", let id = pending?.id {
            return face("3a", .pulsingOn, l("Pairing your iPhone…", "Abbinamento dell'iPhone…"),
                        l("{name} is on only to show the code. It turns off again if you cancel.",
                          "{name} è acceso solo per mostrare il codice. Si spegne di nuovo se annulli."),
                        press: .cancel(id: id))
        }

        // Rows 4–6: the starter's own child is ready.
        if let owner, s.ownerIsOwnChild {
            let banner = banners(s, input, l, terminal: false)
            // A waiting operation is part of the state on whichever row applies: its Cancel is never hidden.
            let waiting = waitingLine(pending, l)
            if owner.mode == "setup" {
                return face("4", .on, l("{name} is on, but cannot think yet", "{name} è acceso, ma non può ancora pensare"),
                            waiting?.0 ?? l("It needs an AI provider.", "Ha bisogno di un fornitore di AI."),
                            press: .stop(instance: instance, confirmed: false), banner: banner, lineAction: waiting?.1)
            }
            if owner.taskActive {
                return face("5", .on, on, waiting?.0 ?? l("Busy with a task right now.", "In questo momento sta svolgendo un lavoro."),
                            press: .askBusy(instance: instance), banner: banner, lineAction: waiting?.1)
            }
            return face("6", .on, on, waiting?.0 ?? l("Working in the background. You can close this window.", "Lavora in background. Puoi chiudere questa finestra."),
                        press: .stop(instance: instance, confirmed: false), banner: banner, lineAction: waiting?.1)
        }

        // Rows 10 and 11: another ready owner answers.
        if let owner {
            let terminal = owner.ownerKind == "terminal_chat" || (owner.ownerKind == "terminal_daemon" && owner.tty)
            var waiting = waitingLine(pending, l)
            let handing = pending.map { ["move", "telegram", "restart", "switch"].contains($0.kind) } ?? false
            // A hand-over whose answer does not come: said, with its Cancel.
            if waiting == nil, handing, s.view == "did_not_answer", let p = pending, !p.cancelling {
                waiting = (l("{name} did not answer.", "{name} non ha risposto."), Banner.Extra(label: l("Cancel", "Annulla"), action: .cancel(id: p.id)))
            }
            let line = waiting?.0 ?? (terminal ? l("In a Terminal window.", "In una finestra del Terminale.")
                                               : l("Started outside this app.", "Avviato fuori da questa app."))
            let press: Action = owner.taskActive ? .askBusy(instance: instance) : .stop(instance: instance, confirmed: false)
            return face(terminal ? "10" : "11", handing && waiting == nil ? .pulsingOn : .outlined, on, line, press: press,
                        banner: banners(s, input, l, terminal: terminal && pending == nil), lineAction: waiting?.1)
        }

        // A hand-over that was asked of a Briglia which does not answer right now: nothing can be
        // pressed but the operation's own Cancel, and that stays in sight.
        if let p = pending, p.phase == "handover", p.kind != "stop" {
            let waiting = waitingLine(p, l)
            let cancel = Banner.Extra(label: l("Cancel", "Annulla"), action: .cancel(id: p.id))
            return face("13", .dimmed, l("One moment…", "Un momento…"),
                        waiting?.0 ?? l("{name} is not answering right now.", "{name} non risponde in questo momento."),
                        lineAction: p.cancelling ? nil : (waiting?.1 ?? cancel))
        }

        // Row 12: a Briglia runs that does not know this app's questions (an older version).
        if s.ownerOutdated, pending == nil {
            return face("12", .dimmed, l("Briglia is running", "Briglia è in esecuzione"),
                        l("Update Briglia to manage it from here.", "Aggiorna Briglia per gestirlo da qui."))
        }

        // Row 7: the starter launched its child and it is not ready yet.
        if s.view == "starting", let launch = s.launch, launch.phase != "ended" {
            // Still starting after a while, with macOS's question about the Documents folder possibly open: that question.
            if input.sameViewFor >= 20, input.documentsQuestionOpen {
                let q = documentsQuestion(l("{name} is not answering yet.", "{name} non risponde ancora."), input, l)
                return face("7", .pulsingOn, l("Starting…", "Avvio…"), q.text, press: .stop(instance: nil, confirmed: false), banner: q.banner)
            }
            return face("7", .pulsingOn, l("Starting…", "Avvio…"), "", press: .stop(instance: nil, confirmed: false))
        }

        // Row 9: the child ended unexpectedly; the backoff or the clean-up is running.
        if pending == nil, s.desired == "running", let launch = s.launch, launch.phase == "ended", launch.crashes > 0, launch.hold == nil,
           s.view == "starting" || s.view == "one_moment" {
            return face("9", .pulsingOff, l("{name} stopped unexpectedly", "{name} si è fermato in modo inatteso"),
                        l("Starting it again…", "Riavvio in corso…"), press: .stop(instance: nil, confirmed: false))
        }

        // Rows 25 and 26 (Beta B design §6.3, plan §21.2.1): a Telegram pairing the starter keeps, with Briglia stopped for
        // it. While the pairing window carries it, that is said; a session that no window carries was not finished, and
        // its three choices are in the pairing window.
        if let p = pending, p.kind == "telegram", !p.cancelling, p.phase == "session" || p.phase == "handover" {
            if input.pairingWindowOpen {
                return face("26", .dimmed, l("Pairing Telegram…", "Abbinamento di Telegram…"),
                            l("Finish it in the pairing window.", "Completalo nella finestra di abbinamento."))
            }
            if p.phase == "session" {
                return face("25", .off, l("Telegram pairing was not finished", "L'abbinamento di Telegram non è stato completato"),
                            s.desired == "running" ? l("{name} stays off until you choose.", "{name} resta spento finché non scegli.")
                                                   : l("{name} is off.", "{name} è spento."),
                            lineAction: Banner.Extra(label: l("Continue…", "Continua…"), action: .pair))
            }
        }

        // Row 8: another operation the starter owns, with no child of its own running.
        if pending != nil || s.view == "starting" {
            let again = s.desired == "running" ? l("{name} starts again by itself.", "{name} riparte da solo.") : ""
            return face("8", .pulsingOn, l("One moment…", "Un momento…"), again, press: .stop(instance: nil, confirmed: false))
        }

        if input.background == .requiresApproval { return notAllowed(known: s.view == "off") }

        // Row 13: the lease is held and no ready owner answers. "Off" is never said over a held lease.
        if s.view == "one_moment" || s.leaseHeld {
            let detail = s.leaseLabel == "menu-pairing" ? l("Telegram is being connected in the full settings.", "Telegram è in fase di collegamento nelle impostazioni complete.") : ""
            return face("13", .dimmed, l("One moment…", "Un momento…"), detail)
        }

        // Row 15: nothing runs.
        if !s.leaseNotKnown, s.view == "off" || s.view == "busy_ask" || s.view == "stale" || s.view == "needs" || s.view == "could_not_save"
            || s.view == "pairing_interrupted" || s.view == "pairing_cancelled" {
            let line = s.desired == "stopped" && s.adoption?.hostedEstablished == true
                ? l("It stays off until you turn it on.", "Resta spento finché non lo accendi.")
                : l("Turn it on to talk to it.", "Accendilo per parlargli.")
            return face("15", .off, l("{name} is off", "{name} è spento"), line, press: .start, banner: banners(s, input, l, terminal: false, off: true))
        }

        return face("16", .dimmed, l("Checking…", "Verifica…"), "")
    }

    /// A waiting operation is part of the state, not a banner (plan §21.4).
    static func waitingLine(_ pending: Snapshot.Pending?, _ l: L) -> (String, Banner.Extra)? {
        guard let p = pending, p.whenIdle, p.decision == "busy" || p.decision == nil else { return nil }
        let cancel = Banner.Extra(label: l("Cancel", "Annulla"), action: .cancel(id: p.id))
        switch p.kind {
        case "move": return (l("Moves to the background when it is idle.", "Passerà in background quando sarà libero."), cancel)
        case "restart": return (l("Restarts when it is idle.", "Si riavvierà quando sarà libero."), cancel)
        case "switch": return (l("Switches to the new version of the app when it is idle.", "Passerà alla nuova versione dell'app quando sarà libero."), cancel)
        default: return nil
        }
    }

    /// A start that does not answer while macOS's question about the Documents folder may be open: the
    /// question is the likely cause, and the app can ask it itself, in front of the user.
    static func documentsQuestion(_ head: String, _ input: WindowInput, _ l: L) -> (text: String, banner: Banner) {
        let text = head + " " + l("macOS may be waiting for you to allow the Documents folder.",
                                  "macOS potrebbe aspettare che tu consenta la cartella Documenti.")
        if input.documents == .asking {
            return (text, Banner(icon: .folder, text: l("Answer the question macOS is showing.", "Rispondi alla domanda che macOS sta mostrando."),
                                 button: nil, action: .none))
        }
        var b = Banner(icon: .folder, text: l("macOS asks once. Choose Allow.", "macOS lo chiede una volta. Scegli Consenti."),
                       button: l("Allow…", "Consenti…"), action: .allowDocuments)
        b.extra = [Banner.Extra(label: l("Try again", "Riprova"), action: .retry), Banner.Extra(label: l("Show details", "Mostra dettagli"), action: .showDetails)]
        return (text, b)
    }

    static func attention(_ s: Snapshot, _ input: WindowInput, _ l: L) -> (text: String, banner: Banner)? {
        let tryAgain = l("Try again", "Riprova")
        // The reason is the line under the title; the banner offers what can be done about it.
        func banner(_ text: String, _ button: String?, _ action: Action) -> (String, Banner) {
            if action == .showDetails {
                return (text, Banner(icon: .warning, text: l("The details say what Briglia found.", "I dettagli dicono che cosa ha trovato Briglia."), button: button, action: action))
            }
            var b = Banner(icon: .warning, text: l("Nothing was lost. Try again, or look at the details.", "Non è andato perso nulla. Riprova, oppure guarda i dettagli."),
                           button: button, action: action)
            b.extra = [Banner.Extra(label: l("Show details", "Mostra dettagli"), action: .showDetails)]
            return (text, b)
        }
        if s.lastError == "root" {
            // A lab or tester build whose own folder has become a link acts on nothing until it is gone (the starter
            // reads nothing through it); the details name the folder.
            return banner(l("Briglia's folder is reached through a link, so Briglia does nothing until that is fixed.",
                            "La cartella di Briglia passa per un collegamento, quindi Briglia non fa nulla finché non viene sistemata."),
                          l("Show details", "Mostra dettagli"), .showDetails)
        }
        if !s.recordsReadable || (s.view == "needs_attention" && s.viewDetail == "records") {
            return banner(l("Briglia could not read its own records.", "Briglia non è riuscito a leggere i propri dati."), tryAgain, .retry)
        }
        if s.lastError == "sweep_failed" {
            return banner(l("Briglia could not clean up after a crash.", "Briglia non è riuscito a fare pulizia dopo un arresto anomalo."), tryAgain, .retry)
        }
        if let error = s.lastError, error.hasPrefix("executable") {
            return banner(l("Briglia's program on this Mac cannot be started safely.", "Il programma di Briglia su questo Mac non può essere avviato in sicurezza."),
                          l("Show details", "Mostra dettagli"), .showDetails)
        }
        if s.lastError == "could_not_save" {
            return banner(l("Briglia could not save the change.", "Briglia non è riuscito a salvare la modifica."), tryAgain, .retry)
        }
        if s.lastError == "tool_folders" {
            // Nothing is started without the tool folders Briglia used in Terminal. While a start waits for
            // them it keeps trying by itself; the way out is Off. That holds for a start the user asked for and
            // just as much for the one the starter makes by itself after a crash, where nothing is pending:
            // the saved choice "on" is what keeps trying then, and Off is what withdraws it.
            let text = l("Briglia could not read the tool folders {name} used in Terminal, so it has not started it.",
                         "Briglia non è riuscito a leggere le cartelle degli strumenti che {name} usava nel Terminale, quindi non l'ha avviato.")
            guard s.pending != nil || s.desired == "running" else { return banner(text, tryAgain, .retry) }
            var b = Banner(icon: .warning, text: l("Briglia keeps trying.", "Briglia continua a provare."),
                           button: l("Turn off", "Spegni"), action: .stop(instance: nil, confirmed: false))
            b.extra = [Banner.Extra(label: l("Show details", "Mostra dettagli"), action: .showDetails)]
            return (text, b)
        }
        switch (s.view, s.viewDetail) {
        case ("needs_attention", "not_ready"):
            if input.documentsQuestionOpen { return documentsQuestion(l("{name} did not answer.", "{name} non ha risposto."), input, l) }
            return banner(l("{name} did not start.", "{name} non si è avviato."), tryAgain, .retry)
        case ("needs_attention", "crash_loop"):
            return banner(l("{name} keeps stopping.", "{name} continua a fermarsi."), tryAgain, .retry)
        case ("needs_attention", "assistants"):
            // What is not known about the other assistants; while something waits for it, it can be withdrawn.
            let text = l("Briglia could not check whether your other assistants are running, so it has not gone on.",
                         "Briglia non è riuscito a verificare se gli altri tuoi assistenti sono in esecuzione, quindi non ha proseguito.")
            guard let p = s.pending else { return banner(text, tryAgain, .retry) }
            // A cancel withdraws only what nobody was asked for yet: a hand-over before its first request, a
            // Stop of a Briglia in Terminal that is still only recorded. Past that (the Briglia in Terminal has
            // already left, a start is on its way), the way out is Off.
            let withdrawable = p.phase == "handover" || (p.kind == "stop" && p.phase == "recorded" && p.targetOwned == false)
            // An Off that is already on its way cannot be asked for a second time, and is not withdrawn here:
            // it goes on by itself once the other assistants can be checked. The banner says so and offers no
            // button the starter would not act on.
            if p.kind == "stop", !withdrawable {
                return banner(text + " " + l("It will turn {name} off as soon as it can check.", "Spegnerà {name} appena potrà verificare."),
                              l("Show details", "Mostra dettagli"), .showDetails)
            }
            var b = Banner(icon: .warning, text: l("Briglia keeps checking.", "Briglia continua a verificare."),
                           button: withdrawable ? l("Cancel", "Annulla") : l("Turn off", "Spegni"),
                           action: withdrawable ? .cancel(id: p.id) : .stop(instance: nil, confirmed: false))
            b.extra = [Banner.Extra(label: l("Show details", "Mostra dettagli"), action: .showDetails)]
            return (text, b)
        case ("needs_attention", _):
            return banner(l("Something about {name} could not be checked.", "Non è stato possibile verificare lo stato di {name}."), tryAgain, .retry)
        case ("needs_repair", "reexec"):
            return banner(l("Briglia stopped in the middle of a restart or an update.", "Briglia si è fermato durante un riavvio o un aggiornamento."), tryAgain, .retry)
        case ("needs_repair", _):
            return banner(l("{name} could not start.", "{name} non è riuscito ad avviarsi."), tryAgain, .retry)
        default:
            break
        }
        // A wait of rows 13 and 16 that has passed its bound.
        if input.sameViewFor >= waitBound, s.owner == nil, s.pending == nil, !s.ownerOutdated, s.view == "one_moment" || s.view == "not_known" {
            return banner(l("Briglia is not answering.", "Briglia non risponde."), l("Show details", "Mostra dettagli"), .showDetails)
        }
        return nil
    }

    /// At most one banner, in the plan's order.
    /// What the running Briglia said about Documents › Briglia (CLI 0.2.76 `landing`): nothing while it is not known.
    static func documentsBanner(_ landing: Landing?, _ input: WindowInput, _ l: L) -> Banner? {
        switch landing {
        case .waiting?:
            if input.documents == .asking {
                return Banner(icon: .folder, text: l("Answer the question macOS is showing about your Documents folder.",
                                                     "Rispondi alla domanda che macOS sta mostrando sulla cartella Documenti."), button: nil, action: .none)
            }
            return Banner(icon: .folder, text: l("macOS is asking about your Documents folder. {name} keeps the projects it works on there.",
                                                 "macOS ti sta chiedendo della cartella Documenti. {name} ci tiene i progetti su cui lavora."),
                          button: l("Allow…", "Consenti…"), action: .allowDocuments)
        case .notAllowed?:
            return Banner(icon: .folder, text: l("{name} cannot use Documents › Briglia. Turn on Documents for Briglia under Files and Folders; if this stays, turn {name} off and on again.",
                                                 "{name} non può usare Documenti › Briglia. Attiva Documenti per Briglia in File e cartelle; se resta così, spegni e riaccendi {name}."),
                          button: l("Open System Settings", "Apri Impostazioni di Sistema"), action: .openDocumentsSettings)
        case .available?, nil:
            return nil
        }
    }

    static func banners(_ s: Snapshot, _ input: WindowInput, _ l: L, terminal: Bool, off: Bool = false) -> Banner? {
        let owner = s.owner
        if owner?.mode == "setup" || (owner == nil && s.stored?.providerConfigured == false) {
            return Banner(icon: .sparkle, text: l("{name} needs an AI provider to think.", "{name} ha bisogno di un fornitore di AI per pensare."),
                          button: l("Add a provider", "Aggiungi un fornitore"), action: .addProvider)
        }
        // macOS's Documents question on the screen now (the app's own Briglia asked it): explained there and then,
        // before the standing nudge below (seen on the virtual Mac: "Give access" hid it while the question was up).
        if let owner, s.ownerIsOwnChild, !input.fullAccess, owner.landing == .waiting, let banner = documentsBanner(owner.landing, input, l) {
            return banner
        }
        // Without that record, Briglia's first start does not finish its tools (plan §21.7): said, with a way to try again.
        if input.toolsNotMarked {
            return Banner(icon: .warning, text: l("Briglia could not record that it needs its tools, so they are not set up.",
                                                  "Briglia non è riuscito a registrare che gli servono i suoi strumenti, quindi non sono installati."),
                          button: l("Try again", "Riprova"), action: .setUpToolsAgain)
        }
        if let passed = s.adoption?.permissionsPassed, passed != "full", s.adoption?.hostedConsent == true {
            return Banner(icon: .folder, text: l("{name} cannot open some of your folders.", "{name} non può aprire alcune tue cartelle."),
                          button: l("Give access", "Concedi l'accesso"), action: .giveAccess)
        }
        if terminal, let instance = owner?.instanceID {
            return Banner(icon: .terminal, text: l("{name} stops when its Terminal window closes.", "{name} si ferma quando chiudi la finestra del Terminale."),
                          button: l("Run in the background", "Esegui in background"), action: .move(instance: instance))
        }
        if let owner, owner.keepAwakeWanted == true, owner.keepAwakeConfirmed == "no" {
            return Banner(icon: .clock, text: l("{name} could not keep this Mac awake.", "{name} non è riuscito a tenere attivo questo Mac."),
                          button: l("Details", "Dettagli"), action: .showDetails)
        }
        // The Documents folder, as the app's own Briglia found it (another owner's answer is another app's: the app
        // cannot change it). Without full access, macOS asks there once per app.
        if let owner, s.ownerIsOwnChild == true, !input.fullAccess, let banner = documentsBanner(owner.landing, input, l) { return banner }
        // "No working channel" only when the pairing state is known.
        let telegram: Bool? = owner != nil ? owner?.telegram : s.stored?.telegram
        let phones: Int? = owner != nil ? owner?.phonesPaired : s.stored?.phonesPaired
        let saved: Bool? = owner != nil ? owner?.phoneSwitchSaved : s.stored?.phoneSwitchSaved
        if let telegram, let phones, let saved, !telegram, !(phones >= 1 && saved) {
            if phones >= 1 {
                // The switch is in Briglia's full settings: that is where the button goes (the pairing window cannot turn
                // it on).
                return Banner(icon: .person, text: l("The phone app is switched off.", "L'app per il telefono è disattivata."),
                              button: l("Open full settings", "Apri impostazioni complete"), action: .openFullSettings)
            }
            return Banner(icon: .person, text: l("Pair your iPhone or Telegram to talk to {name}.", "Abbina il tuo iPhone o Telegram per parlare con {name}."),
                          button: l("Pair", "Abbina"), action: .pair)
        }
        if let owner, owner.keepAwakeWanted == false, !off {
            return Banner(icon: .clock, text: l("This Mac may go to sleep while {name} is on.", "Questo Mac potrebbe andare in stop mentre {name} è acceso."),
                          button: l("Keep it awake", "Tienilo attivo"), action: .keepAwake(true))
        }
        return nil
    }

    /// The menu-bar item says the same as the window, in one line.
    public static func menuState(_ face: MainFace) -> String { face.line.isEmpty ? face.title : face.title + " · " + face.line }
}
