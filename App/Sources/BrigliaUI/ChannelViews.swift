import SwiftUI

/// What the pairing window's first page shows once there is a way to talk to Briglia (design §6.5): the list, and each
/// removal's question, progress and result, in the setup pages' own look.
public struct ChannelsPage: Equatable, Sendable {
    public var list: ChannelList
    public var screen: ChannelScreen
    public var busy: Bool
    public init(list: ChannelList, screen: ChannelScreen = .list, busy: Bool = false) { self.list = list; self.screen = screen; self.busy = busy }

    /// The list is shown (instead of B4's first choice) once a way to talk to Briglia is known, and while a removal's
    /// question, progress or result is on screen.
    public var shown: Bool { list.hasAny || screen != .list }
}

/// Settings › iPhone & Telegram: what is connected, and the way to the pairing window, where it is all done.
struct ChannelsPaneView: View {
    var list: ChannelList
    var l: L
    var open: (PairingStart) -> Void

    var body: some View {
        block("iPhone", l("Chat with your assistants from your iPhone. One code connects all of them.",
                          "Scrivi ai tuoi assistenti dal tuo iPhone. Un solo codice li collega tutti.")) {
            if let phones = list.phones {
                ForEach(Array(phones.enumerated()), id: \.offset) { index, phone in
                    if index > 0 { Divider().overlay(Theme.line) }
                    ChannelRow(symbol: "iphone", title: phone.name, line: l("Connected", "Collegato")) {
                        Button(l("Manage…", "Gestisci…")) { open(.list) }.buttonStyle(Pill(filled: false, small: true))
                            .accessibilityLabel(l("Manage", "Gestisci") + " " + phone.name)
                    }
                }
                if !phones.isEmpty { Divider().overlay(Theme.line) }
                ChannelRow(symbol: phones.isEmpty ? "iphone" : "plus",
                           title: phones.isEmpty ? l("No iPhone connected", "Nessun iPhone collegato") : l("Another iPhone", "Un altro iPhone"),
                           line: phones.isEmpty ? l("Takes about a minute", "Ci vuole circa un minuto") : "") {
                    Button(l("Connect…", "Collega…")) { open(.iphone) }.buttonStyle(Pill(filled: phones.isEmpty, small: true))
                        .accessibilityLabel(l("Connect an iPhone", "Collega un iPhone"))
                }
            } else {
                ChannelRow(symbol: "iphone", title: "iPhone", line: l("Not known yet", "Non ancora noto")) { EmptyView() }
            }
        }
        block("Telegram", l("Write to {name} in Telegram, through a bot of your own.",
                            "Scrivi a {name} su Telegram, tramite un bot tutto tuo.")) {
            switch list.telegram {
            case true?:
                ChannelRow(symbol: "paperplane", title: list.bot ?? "Telegram", line: l("Connected", "Collegato")) {
                    Button(l("Manage…", "Gestisci…")) { open(.list) }.buttonStyle(Pill(filled: false, small: true))
                        .accessibilityLabel(l("Manage Telegram", "Gestisci Telegram"))
                }
            case false?:
                ChannelRow(symbol: "paperplane", title: l("Not connected", "Non collegato"), line: "") {
                    Button(l("Connect…", "Collega…")) { open(.telegram) }.buttonStyle(Pill(filled: false, small: true))
                        .accessibilityLabel(l("Connect Telegram", "Collega Telegram"))
                }
            case nil:
                ChannelRow(symbol: "paperplane", title: "Telegram", line: l("Not known yet", "Non ancora noto")) { EmptyView() }
            }
        }
    }

    private func block<Rows: View>(_ title: String, _ note: String, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Theme.body(13, weight: .semibold)).foregroundStyle(Theme.ink)
            Text(note).font(Theme.body(12)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0, content: rows)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One iPhone or the bot, in the pairing window and in Settings.
struct ChannelRow<Trailing: View>: View {
    let symbol: String
    let title: String
    let line: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Theme.cream)
                Image(systemName: symbol).font(.system(size: 15, weight: .regular)).foregroundStyle(Theme.chestnut)
            }
            .frame(width: 34, height: 34)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.body(13, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
                if !line.isEmpty { Text(line).font(Theme.body(11.5)).foregroundStyle(Theme.soft).lineLimit(1).truncationMode(.middle) }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }
}

struct ChannelPageView: View {
    var page: ChannelsPage
    var l: L
    var send: (ChannelEvent) -> Void
    var pair: (PairingEvent) -> Void
    var close: () -> Void

    var body: some View {
        switch page.screen {
        case .list:
            listPage
        case .confirmPhone(let phone, let turnOff, let erase, _):
            Spacer(minLength: 0)
            badge("iphone", fill: Theme.warnBackground, tint: Theme.warn)
            title(l("Remove “{p}”?", "Rimuovere “{p}”?").replacingOccurrences(of: "{p}", with: phone.name)).padding(.top, 14)
            sentence(l("It can no longer talk to {name}. Its chat stays on the phone, unless you erase it.",
                       "Non potrà più parlare con {name}. La chat resta sul telefono, a meno che tu non la cancelli."))
            HStack(alignment: .top, spacing: 10) {
                // The switch is this question's own (round 1, finding 3): off for every new question.
                Switch(isOn: Binding(get: { erase }, set: { send(.setErase($0)) }), label: l("Also erase the chat on that phone", "Cancella anche la chat su quel telefono"))
                VStack(alignment: .leading, spacing: 3) {
                    Text(l("Also erase the chat on that phone", "Cancella anche la chat su quel telefono"))
                        .font(Theme.body(12.5, weight: .medium)).foregroundStyle(Theme.ink)
                    Text(l("For a lost phone: it is erased the next time the phone is online. Briglia keeps trying for 30 days.",
                           "Per un telefono perso: viene cancellata la prossima volta che il telefono è online. Briglia ci riprova per 30 giorni."))
                        .font(Theme.body(11.5)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.sunken))
            .padding(.top, 16)
            if turnOff { lastWay(l("Removing this phone turns {name} off and stops its work. Update Briglia to chat here, or pair again.",
                                   "Rimuovendo questo telefono, {name} si spegne e il lavoro si interrompe. Aggiorna Briglia per scrivere qui oppure ripeti l’abbinamento.")) }
            Spacer(minLength: 0)
            bar {
                Button(l("Cancel", "Annulla")) { send(.back) }.buttonStyle(Pill(filled: false)).keyboardShortcut(.cancelAction)
                Spacer()
                Button(turnOff ? l("Remove and turn off", "Rimuovi e spegni") : l("Remove", "Rimuovi")) { send(.confirmPhone) }
                    .buttonStyle(Pill())
            }
        case .confirmBot(let how):
            Spacer(minLength: 0)
            badge("paperplane", fill: Theme.warnBackground, tint: Theme.warn)
            title(l("Remove the Telegram bot?", "Rimuovere il bot Telegram?")).padding(.top, 14)
            sentence(Self.botQuestion(l))
            switch how {
            case .pause:
                sentence(l("To remove it, {name} turns off for a moment and then starts again.",
                           "Per rimuoverlo, {name} si spegne per un momento e poi si riavvia."))
            case .turnOff:
                lastWay(l("Removing this bot turns {name} off and stops its work. Update Briglia to chat here, or pair again.",
                          "Rimuovendo questo bot, {name} si spegne e il lavoro si interrompe. Aggiorna Briglia per scrivere qui oppure ripeti l’abbinamento."))
            case .now:
                if ChannelRules.lastAfterRemovingBot(page.list) != false {
                    sentence(l("Update Briglia to chat here, or pair again.",
                               "Aggiorna Briglia per scrivere qui oppure ripeti l’abbinamento."))
                }
            }
            Spacer(minLength: 0)
            bar {
                Button(l("Cancel", "Annulla")) { send(.back) }.buttonStyle(Pill(filled: false)).keyboardShortcut(.cancelAction)
                Spacer()
                Button(how == .turnOff ? l("Remove and turn off", "Rimuovi e spegni") : l("Remove", "Rimuovi")) { send(.confirmBot) }
                    .buttonStyle(Pill())
            }
        case .working(let work):
            Spacer(minLength: 0)
            ProgressView().controlSize(.regular).frame(width: 64, height: 64)
            title(workTitle(work)).padding(.top, 16)
            Spacer(minLength: 0)
            bar { Spacer() }
        case .done(let done):
            Spacer(minLength: 0)
            badge("checkmark", fill: Theme.cream, tint: Theme.ok)
            doneText(done)
            Spacer(minLength: 0)
            bar {
                Spacer()
                Button(l("Done", "Fine")) { send(.back) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            }
        case .noWayLeft(let phone):
            Spacer(minLength: 0)
            badge("exclamationmark.triangle", fill: Theme.warnBackground, tint: Theme.warn)
            title(l("Pairings changed", "Abbinamenti modificati")).padding(.top, 14)
            sentence(l("“{p}” was removed along with the last other pairing. Turn {name} off, update Briglia or pair again.",
                       "“{p}” è stato rimosso insieme all’ultimo altro abbinamento. Spegni {name}, aggiorna Briglia oppure ripeti l’abbinamento.")
                        .replacingOccurrences(of: "{p}", with: phone))
            Spacer(minLength: 0)
            bar {
                Button(l("Back", "Indietro")) { send(.back) }.buttonStyle(Pill(filled: false)).keyboardShortcut(.cancelAction)
                Spacer()
                Button(l("Turn off", "Spegni")) { send(.turnOff) }.buttonStyle(Pill())
            }
        case .staysOff(let removedHere):
            Spacer(minLength: 0)
            badge("exclamationmark.triangle", fill: Theme.warnBackground, tint: Theme.warn)
            title(l("{name} stays off", "{name} resta spento")).padding(.top, 14)
            sentence(removedHere
                     ? l("The bot was removed and the paired phones changed. Update Briglia or pair again.",
                         "Il bot è stato rimosso e i telefoni abbinati sono cambiati. Aggiorna Briglia oppure ripeti l’abbinamento.")
                     : l("The bot and the paired phones changed. Update Briglia or pair again.",
                         "Il bot e i telefoni abbinati sono cambiati. Aggiorna Briglia oppure ripeti l’abbinamento."))
            Spacer(minLength: 0)
            bar {
                Spacer()
                Button(l("Pair…", "Abbina…")) { send(.back) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            }
        case .failed(let code, let message):
            Spacer(minLength: 0)
            badge("exclamationmark.triangle", fill: Theme.warnBackground, tint: Theme.warn)
            title(code == "unknown_outcome" || code.hasPrefix("bot_unknown") || code == "no_answer"
                  ? l("Not known yet", "Non ancora noto") : l("Not removed", "Non rimosso")).padding(.top, 14)
            sentence(Self.problem(code, message, l: l))
            Spacer(minLength: 0)
            bar {
                Spacer()
                Button(l("Back", "Indietro")) { send(.back) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: the list

    @ViewBuilder private var listPage: some View {
        let list = page.list
        title(l("Talk to {name} from", "Parla con {name} da"))
        sentence(l("Each one works on its own. Remove one here, or add another.",
                   "Ognuno funziona da solo. Rimuovine uno qui, o aggiungine un altro."))
        Card(padding: 0) {
            // Up to 16 phones: past five rows the list scrolls, and the buttons below stay in view (round 1, note).
            if (list.phones?.count ?? 0) > 5 {
                ScrollView(.vertical) { channelRows }.frame(height: 240)
            } else {
                channelRows
            }
        }
        .padding(.top, 18)
        VStack(alignment: .leading, spacing: 4) {
            ForEach(notes, id: \.self) { note in
                Text(note).font(Theme.body(11.5)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 10)
        Spacer(minLength: 0)
        bar {
            Button(l("Pair an iPhone", "Abbina un iPhone")) { pair(.iphone) }.buttonStyle(Pill(filled: false)).disabled(page.busy)
            Spacer()
            Button(l("Done", "Fine")) { close() }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder private var channelRows: some View {
        let list = page.list
        VStack(spacing: 0) {
            if let phones = list.phones {
                ForEach(Array(phones.enumerated()), id: \.offset) { index, phone in
                    if index > 0 { Divider().overlay(Theme.line) }
                    row(symbol: "iphone", title: phone.name, line: pairedLine(phone)) {
                        Button(l("Remove…", "Rimuovi…")) { if let id = phone.id { send(.removePhone(id: id, pairing: phone.pairing)) } }
                            .buttonStyle(Pill(filled: false, small: true)).disabled(!canRemove(phone))
                    }
                }
            } else {
                row(symbol: "iphone", title: l("iPhone", "iPhone"), line: l("Not known yet", "Non ancora noto")) { EmptyView() }
            }
            Divider().overlay(Theme.line)
            if list.telegram == true {
                row(symbol: "paperplane", title: "Telegram", line: list.bot ?? l("Paired", "Abbinato")) {
                    HStack(spacing: 6) {
                        Button(l("Change…", "Cambia…")) { pair(.telegram) }.buttonStyle(Pill(filled: false, small: true)).disabled(page.busy)
                        Button(l("Remove…", "Rimuovi…")) { send(.removeBot) }.buttonStyle(Pill(filled: false, small: true)).disabled(!canRemoveBot)
                    }
                }
            } else if list.telegram == false {
                row(symbol: "paperplane", title: "Telegram", line: l("Not paired", "Non abbinato")) {
                    Button(l("Pair…", "Abbina…")) { pair(.telegram) }.buttonStyle(Pill(filled: false, small: true)).disabled(page.busy)
                }
            } else {
                row(symbol: "paperplane", title: "Telegram", line: l("Not known yet", "Non ancora noto")) { EmptyView() }
            }
        }
    }

    private func canRemove(_ phone: ChannelList.Phone) -> Bool {
        let list = page.list
        guard !page.busy, phone.id != nil, list.phoneAppRunning, ChannelRules.lastAfterRemovingPhone(list) != nil else { return false }
        guard list.checksPairings ? phone.pairing != nil : !phone.shared else { return false }
        switch list.running {
        case .own, .outside: return true
        default: return false
        }
    }

    private var canRemoveBot: Bool {
        let list = page.list
        guard !page.busy, list.telegram == true else { return false }
        switch list.running {
        case .off, .outside: return true                    // in Terminal: the page says how
        case .own: return ChannelRules.lastAfterRemovingBot(list) != nil
        case .changing: return false
        }
    }

    /// Why something cannot be done now, under the list.
    private var notes: [String] {
        let list = page.list
        var out: [String] = []
        let phones = list.phones ?? []
        switch list.running {
        case .off where !phones.isEmpty:
            out.append(l("Turn {name} on to remove a phone: the running {name} tells the phone.",
                         "Accendi {name} per rimuovere un telefono: è {name} acceso ad avvisare il telefono."))
        case .changing:
            out.append(l("{name} is starting or stopping. Wait a moment.", "{name} si sta avviando o spegnendo. Attendi un momento."))
        case .own, .outside:
            if !phones.isEmpty, !list.phoneAppRunning {
                out.append(l("The iPhone app is off on this Mac: turn it on in full settings to remove a phone.",
                             "L'app per iPhone è spenta su questo Mac: accendila nelle impostazioni complete per rimuovere un telefono."))
            } else if phones.contains(where: { $0.id == nil }) {
                out.append(l("Reading the list…", "Lettura dell'elenco…"))
            }
        default:
            break
        }
        if list.checksPairings, phones.contains(where: { $0.id != nil && $0.pairing == nil }) {
            out.append(Self.problem("briglia_changed", nil, l: l))
        } else if !list.checksPairings, phones.contains(where: \.shared) {
            // The full settings remove a phone by the same id, so they are not offered for it (round 2, note).
            out.append(l("Briglia cannot tell some of these phones apart, so it does not remove them one at a time. To remove them, reset the phone link in the full settings: every phone is removed, an erase still owed to a removed phone is no longer sent, and you pair again the ones you keep.",
                         "Briglia non riesce a distinguere alcuni di questi telefoni, quindi non li rimuove uno alla volta. Per rimuoverli, reimposta il collegamento dei telefoni nelle impostazioni complete: vengono rimossi tutti i telefoni, una cancellazione ancora dovuta a un telefono rimosso non viene più inviata, e abbini di nuovo quelli che tieni."))
        }
        if list.eraseOwed > 0 {
            out.append(l("{n} removed phone(s) will erase their chat when next online.",
                         "{n} telefoni rimossi cancelleranno la chat appena saranno online.").replacingOccurrences(of: "{n}", with: String(list.eraseOwed)))
        }
        return out
    }

    private func pairedLine(_ phone: ChannelList.Phone) -> String {
        guard let at = phone.pairedAt, at > 0 else { return l("iPhone", "iPhone") }
        let f = DateFormatter()
        f.locale = Locale(identifier: l.lang == .it ? "it_IT" : "en_US")
        f.setLocalizedDateFormatFromTemplate("d MMMM")
        return l("Paired {d}", "Abbinato il {d}").replacingOccurrences(of: "{d}", with: f.string(from: Date(timeIntervalSince1970: TimeInterval(at))))
    }

    private func row<Trailing: View>(symbol: String, title: String, line: String, @ViewBuilder trailing: @escaping () -> Trailing) -> some View {
        ChannelRow(symbol: symbol, title: title, line: line, trailing: trailing)
    }

    // MARK: words

    private func workTitle(_ work: ChannelWork) -> String {
        switch work {
        case .removingPhone(let phone): return l("Removing “{p}”…", "Rimozione di “{p}”…").replacingOccurrences(of: "{p}", with: phone)
        case .turningOff: return l("Turning {name} off…", "Spegnimento di {name}…")
        case .checkingBot: return l("Checking the Telegram bot…", "Controllo del bot Telegram…")
        case .removingBot: return l("Removing the Telegram bot…", "Rimozione del bot Telegram…")
        }
    }

    @ViewBuilder private func doneText(_ done: ChannelDone) -> some View {
        switch done {
        case .phoneRemoved(let phone, let erase, let turningOff):
            title(l("Removed “{p}”", "“{p}” rimosso").replacingOccurrences(of: "{p}", with: phone)).padding(.top, 14)
            sentence(erase ? l("It is told to erase its chat the next time it is online. Briglia keeps trying for 30 days.",
                               "Gli viene chiesto di cancellare la chat la prossima volta che è online. Briglia ci riprova per 30 giorni.")
                           : l("Its chat stays readable on that phone.", "La chat resta leggibile su quel telefono."))
            if turningOff {
                sentence(l("{name} is turning off. Update Briglia to chat here, or pair again.",
                           "{name} si sta spegnendo. Aggiorna Briglia per scrivere qui oppure ripeti l’abbinamento."))
            }
        case .botRemoved(let startingAgain, let off):
            title(l("Telegram bot removed", "Bot Telegram rimosso")).padding(.top, 14)
            sentence(startingAgain ? l("{name} is starting again.", "{name} si sta riavviando.")
                     : off ? l("{name} is off. Update Briglia to chat here, or pair again.",
                               "{name} è spento. Aggiorna Briglia per scrivere qui oppure ripeti l’abbinamento.")
                     : l("{name} no longer answers on Telegram.", "{name} non risponde più su Telegram."))
        }
    }

    /// The bot's question: the bot saved now, never named by the @handle the list shows, which the CLI keeps for display and
    /// does not update when the bot is replaced in the full settings (round 3, finding 1).
    static func botQuestion(_ l: L) -> String {
        l("The Telegram bot saved in {name}'s settings is removed, and {name} stops answering on Telegram. You can pair a bot again later.",
          "Il bot Telegram salvato nelle impostazioni di {name} viene rimosso e {name} smette di rispondere su Telegram. Potrai abbinare di nuovo un bot più tardi.")
    }

    static func problem(_ code: String, _ message: String?, l: L) -> String {
        let reason = message.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        switch code {
        case "busy":
            return l("{name} is working on something. Remove the bot when it is done: removing it turns {name} off for a moment.",
                     "{name} sta lavorando a qualcosa. Rimuovi il bot quando ha finito: per rimuoverlo {name} si spegne per un momento.")
        case "terminal":
            return l("Briglia is running in Terminal. Quit it there, then remove the bot here.",
                     "Briglia è in esecuzione nel Terminale. Chiudilo lì, poi rimuovi il bot qui.")
        case "not_running":
            return l("{name} is not running. Turn it on to remove a phone.", "{name} non è in esecuzione. Accendilo per rimuovere un telefono.")
        case "no_answer":
            return l("{name} did not answer. Look at the list again: the phone may already be removed.",
                     "{name} non ha risposto. Guarda di nuovo l'elenco: il telefono potrebbe essere già stato rimosso.")
        case "briglia_changed":
            return l("Briglia changed meanwhile. Nothing was removed.", "Briglia è cambiato nel frattempo. Non è stato rimosso nulla.")
        case "unavailable":
            return l("The phone app is off in Briglia, so it cannot remove the phone now.",
                     "L'app per iPhone è spenta in Briglia, quindi al momento non è possibile rimuovere il telefono.")
        case "gone":
            return l("That phone is no longer paired.", "Quel telefono non è più abbinato.")
        case "shared_id":
            return l("Briglia cannot tell this phone apart from another one, so it does not remove it alone. To remove it, reset the phone link in the full settings: every phone is removed, an erase still owed to a removed phone is no longer sent, and you pair again the ones you keep.",
                     "Briglia non riesce a distinguere questo telefono da un altro, quindi non lo rimuove da solo. Per rimuoverlo, reimposta il collegamento dei telefoni nelle impostazioni complete: vengono rimossi tutti i telefoni, una cancellazione ancora dovuta a un telefono rimosso non viene più inviata, e abbini di nuovo quelli che tieni.")
        case "bot_not_read":
            return l("Briglia could not read the saved Telegram bot, so nothing was removed. Try again in a moment.",
                     "Briglia non è riuscito a leggere il bot Telegram salvato, quindi non è stato rimosso nulla. Riprova tra poco.")
        case "bot_not_identified":
            return l("Briglia cannot tell which Telegram bot is saved, so it does not remove it from here. Remove it in the full settings.",
                     "Briglia non riesce a capire quale bot Telegram è salvato, quindi non lo rimuove da qui. Rimuovilo nelle impostazioni complete.")
        case "not_known_on_again":
            return l("Briglia could not check what else {name} can be reached through, so the bot was kept. {name} is starting again.",
                     "Briglia non è riuscito a verificare in quale altro modo si può raggiungere {name}, quindi il bot è stato tenuto. {name} si sta riavviando.")
        case "bot_changed":
            return l("The Telegram bot changed meanwhile, so nothing was removed. Look at the list again.",
                     "Il bot Telegram è cambiato nel frattempo, quindi non è stato rimosso nulla. Guarda di nuovo l'elenco.")
        case "bot_changed_on_again":
            return l("The Telegram bot changed meanwhile, so nothing was removed. {name} is starting again.",
                     "Il bot Telegram è cambiato nel frattempo, quindi non è stato rimosso nulla. {name} si sta riavviando.")
        case "now_last_on_again":
            return l("The phone pairings changed. The bot was kept and {name} is starting again.",
                     "Gli abbinamenti dei telefoni sono cambiati. Il bot è stato mantenuto e {name} si sta riavviando.")
        case "did_not_stop_on_again":
            return l("{name} did not turn off in time, so the bot was not removed. {name} stays on.",
                     "{name} non si è spento in tempo, quindi il bot non è stato rimosso. {name} resta acceso.")
        case "not_known":
            return l("What {name} can be reached through is not known right now. Try again in a moment.",
                     "Non è noto in questo momento come raggiungere {name}. Riprova tra poco.")
        case "did_not_stop":
            return l("{name} did not turn off, so the bot was not removed.", "{name} non si è spento, quindi il bot non è stato rimosso.")
        case "turned_on":
            return l("{name} was turned on again, so the bot was not removed.", "{name} è stato riacceso, quindi il bot non è stato rimosso.")
        case "bot_not_removed_on_again", "bot_unknown_on_again":
            let first = code == "bot_unknown_on_again"
                ? l("{name} did not say whether the bot was removed. Look at the list again.", "{name} non ha detto se il bot è stato rimosso. Guarda di nuovo l'elenco.")
                : reason.map { l("The bot was not removed: {r}.", "Il bot non è stato rimosso: {r}.").replacingOccurrences(of: "{r}", with: $0) }
                    ?? l("The bot was not removed.", "Il bot non è stato rimosso.")
            return first + " " + l("{name} is starting again.", "{name} si sta riavviando.")
        case "bot_not_removed_off", "bot_unknown_off":
            let first = code == "bot_unknown_off"
                ? l("{name} did not say whether the bot was removed. Look at the list again.", "{name} non ha detto se il bot è stato rimosso. Guarda di nuovo l'elenco.")
                : reason.map { l("The bot was not removed: {r}.", "Il bot non è stato rimosso: {r}.").replacingOccurrences(of: "{r}", with: $0) }
                    ?? l("The bot was not removed.", "Il bot non è stato rimosso.")
            return first + " " + l("{name} is off: turn it on again from the main window.", "{name} è spento: riaccendilo dalla finestra principale.")
        case "bot_unknown":
            return l("{name} did not say whether the bot was removed. Look at the list again.", "{name} non ha detto se il bot è stato rimosso. Guarda di nuovo l'elenco.")
        case "unknown_outcome":
            return l("Briglia could not confirm the removal. Look at the list again in a moment.",
                     "Briglia non è riuscito a confermare la rimozione. Guarda di nuovo l'elenco tra poco.")
        default:
            return reason.map { l("It was not removed: {r}", "Non è stato rimosso: {r}").replacingOccurrences(of: "{r}", with: $0) }
                ?? l("It was not removed.", "Non è stato rimosso.")
        }
    }

    // MARK: the pairing window's look

    private func title(_ text: String) -> some View {
        Text(text).font(Theme.title(20)).foregroundStyle(Theme.ink).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }

    private func sentence(_ text: String) -> some View {
        Text(text).font(Theme.body(12.5)).foregroundStyle(Theme.soft).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true).padding(.top, 8)
    }

    private func lastWay(_ text: String) -> some View {
        Text(text).font(Theme.body(12, weight: .medium)).foregroundStyle(Theme.warn).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true).padding(.top, 12)
    }

    private func badge(_ symbol: String, fill: Color, tint: Color) -> some View {
        ZStack {
            Circle().fill(fill)
            Image(systemName: symbol).font(.system(size: 25, weight: .medium)).foregroundStyle(tint)
        }
        .frame(width: 64, height: 64)
        .accessibilityHidden(true)
    }

    private func bar<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) { content() }.frame(minHeight: 30)
    }
}
