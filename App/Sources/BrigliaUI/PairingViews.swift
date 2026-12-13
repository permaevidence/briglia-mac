import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

/// The pairing window (plan §7.6, Beta B design §6.2): iPhone or Telegram, then the code to scan, or to copy as text.
/// It follows the setup window's pages: a centred serif title, the content below it, Back at the bottom left and the
/// main button at the bottom right. A page that only reports something (paired, ended, failed) centres a badge, the
/// title and the sentence, with its buttons on the same bottom row.
public struct PairingView: View {
    var screen: PairingScreen
    var lang: Lang
    var name: String
    /// The Telegram token as it is typed: drawn as dots only (`SecretField`), so no picture of the window shows it.
    @Binding var token: String
    var send: (PairingEvent) -> Void
    var close: () -> Void
    /// The first page's list of what Briglia talks through, once there is one (design §6.5); nil: B4's first choice.
    var channels: ChannelsPage?
    var channel: (ChannelEvent) -> Void

    public init(screen: PairingScreen, lang: Lang, name: String, token: Binding<String> = .constant(""),
                send: @escaping (PairingEvent) -> Void, close: @escaping () -> Void,
                channels: ChannelsPage? = nil, channel: @escaping (ChannelEvent) -> Void = { _ in }) {
        self.screen = screen; self.lang = lang; self.name = name; self._token = token; self.send = send; self.close = close
        self.channels = channels; self.channel = channel
    }

    public var body: some View {
        let l = L(lang, name: name)
        ZStack {
            Theme.paper
            VStack(spacing: 0) { page(l) }
                .padding(.horizontal, 32).padding(.top, 40).padding(.bottom, 26)        // the top clears the window's buttons
        }
        .frame(width: Theme.pairingSize.width, height: Theme.pairingSize.height)
    }

    @ViewBuilder private func page(_ l: L) -> some View {
        switch screen {
        case .choose where channels?.shown == true:
            ChannelPageView(page: channels!, l: l, send: channel, pair: send, close: close)
        case .choose:
            Spacer(minLength: 0)
            title(l("How do you want to talk to {name}?", "Come vuoi parlare con {name}?"))
            HStack(alignment: .top, spacing: 12) {
                choice(symbol: "iphone", title: l("Briglia for iPhone", "Briglia per iPhone"),
                       line: l("Private, end\u{2011}to\u{2011}end encrypted", "Privato, con crittografia end\u{2011}to\u{2011}end"), l: l) { send(.iphone) }   // never broken at a hyphen
                choice(symbol: "paperplane", title: "Telegram",
                       line: l("Any phone or computer with Telegram", "Qualsiasi telefono o computer con Telegram"), l: l) { send(.telegram) }
            }
            .fixedSize(horizontal: false, vertical: true)                        // both cards as tall as the taller one
            .padding(.top, 22)
            Text(l("You can add the other one later.", "Potrai aggiungere l'altro più tardi."))
                .font(Theme.body(12)).foregroundStyle(Theme.soft).padding(.top, 14)
            Spacer(minLength: 0)
        case .telegram(let t):
            telegramPage(t, l)
        case .iphoneConsent:
            report(badge("iphone", fill: Theme.cream, tint: Theme.chestnut),
                   title: l("Pair your iPhone", "Abbina il tuo iPhone"),
                   text: l("{name} will start to create a pairing code. Once you pair your iPhone, {name} stays on in the background and starts when you log in. If you cancel before pairing, it turns off.",
                           "{name} si avvia per creare un codice di abbinamento. Dopo aver abbinato il tuo iPhone, {name} resta in funzione in background e si avvia quando accedi. Se annulli prima dell’abbinamento, si spegne."))
            bar {
                back(l)
                Spacer()
                Button(l("Continue", "Continua")) { send(.confirmIPhone) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            }
        case .iphoneStarting:
            Spacer(minLength: 0)
            ProgressView().controlSize(.regular).frame(width: 64, height: 64)
            title(l("Pair your iPhone", "Abbina il tuo iPhone")).padding(.top, 16)
            sentence(l("Getting a code from {name}…", "Richiesta di un codice a {name}…"))
            Spacer(minLength: 0)
            bar { back(l); Spacer() }
        case .iphoneCode(let code, let left):
            title(l("Pair your iPhone", "Abbina il tuo iPhone"))
            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 0) {
                    steps(l)
                    HStack(alignment: .top, spacing: 16) {
                        QRImage(payload: code.payload)
                            .frame(width: 168, height: 168)
                            .accessibilityLabel(l("Pairing code", "Codice di abbinamento"))
                        VStack(alignment: .leading, spacing: 0) {
                            Text(l("Valid for \(PairingView.clock(left))", "Valido per \(PairingView.clock(left))"))
                                .font(Theme.body(12.5, weight: .medium)).monospacedDigit().foregroundStyle(Theme.ink)
                            Text(l("Works once", "Si usa una volta sola")).font(Theme.body(12)).foregroundStyle(Theme.soft).padding(.top, 3)
                            Button(l("New code", "Nuovo codice")) { send(.newCode) }.buttonStyle(Pill(filled: false, small: true)).padding(.top, 10)
                        }
                        .padding(.top, 4)
                    }
                    .padding(.top, 12)
                    Text(l("No camera? Copy this code into the Briglia app on your iPhone instead.",
                           "Niente fotocamera? Copia questo codice nell'app Briglia sul tuo iPhone."))
                        .font(Theme.body(12)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true).padding(.top, 12)
                    Button(l("Copy code", "Copia codice")) { send(.copyCode) }.buttonStyle(Pill(filled: false, small: true)).padding(.top, 7)
                }
            }
            .padding(.top, 16)
            Spacer(minLength: 0)
            bar {
                back(l)
                Spacer()
                ProgressView().controlSize(.small)
                Text(l("Waiting for your iPhone…", "In attesa del tuo iPhone…")).font(Theme.body(12)).foregroundStyle(Theme.soft)
            }
        case .iphoneEnded(let why):
            report(badge(why == .expired ? "clock" : "arrow.triangle.2.circlepath", fill: Theme.cream, tint: Theme.chestnut),
                   title: why == .expired ? l("This code has expired", "Questo codice è scaduto")
                        : why == .untracked ? l("This code is no longer followed here", "Questo codice non è più seguito qui")
                        : l("This code is no longer valid", "Questo codice non è più valido"),
                   text: why == .untracked
                        ? l("{name} lost track of its number, so it is not shown any more. Get a new code to pair your iPhone.",
                            "{name} non ne conosce più il numero, quindi non viene più mostrato. Chiedi un nuovo codice per abbinare il tuo iPhone.")
                        : l("Get a new code to pair your iPhone.", "Chiedi un nuovo codice per abbinare il tuo iPhone."))
            bar {
                back(l)
                Spacer()
                Button(l("New code", "Nuovo codice")) { send(.newCode) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            }
        case .iphonePaired(let phone):
            report(badge("checkmark", fill: Theme.ok, tint: Theme.paper), title: l("All set", "Tutto pronto"),
                   text: phone.isEmpty ? l("Your iPhone is paired with {name}.", "Il tuo iPhone è abbinato a {name}.")
                                       : l("Paired with \"\(phone)\".", "Abbinato a \"\(phone)\"."),
                   detail: l("Say hello from the Briglia app on your iPhone.", "Salutalo dall'app Briglia sul tuo iPhone."))
            bar {
                Spacer()
                Button(l("Done", "Fine")) { close() }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            }
        case .failed(let why):
            report(badge("exclamationmark.triangle", fill: Theme.warnBackground, tint: Theme.warn),
                   title: l("Pairing did not finish", "Abbinamento non completato"),
                   text: PairingWords.failure(why, l: l))
            bar {
                Spacer()
                Button(l("Close", "Chiudi")) { close() }.buttonStyle(Pill(filled: false))
                Button(l("Try again", "Riprova")) { send(.tryAgain) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: Telegram (plan §7.6, 6b)

    private func tg(_ e: TelegramEvent) { send(.tg(e)) }

    @ViewBuilder private func telegramPage(_ t: TelegramScreen, _ l: L) -> some View {
        let heading = l("Pair Telegram", "Abbina Telegram")
        switch t {
        case .intro(let start, let bot):
            report(badge("paperplane", fill: Theme.cream, tint: Theme.chestnut), title: heading,
                   text: start == .stopped
                       ? l("When your Telegram bot is paired, {name} turns on in the background and starts when you log in. If you cancel, it stays off.",
                           "Quando il tuo bot Telegram è abbinato, {name} si accende in background e si avvia quando accedi. Se annulli, resta spento.")
                       : start == .terminal
                       ? l("To pair Telegram, {name} stops in its Terminal window. When pairing is done it starts again here, in the background.",
                           "Per abbinare Telegram, {name} si ferma nella finestra del Terminale. Ad abbinamento concluso riparte qui, in background.")
                       : l("While you pair Telegram, {name} is off. It starts again when you finish, or if you cancel.",
                           "Mentre abbini Telegram, {name} è spento. Riparte quando hai finito, o se annulli."),
                   detail: bot.map { l("It talks to \($0) now. A new bot takes its place.", "Ora parla con \($0). Un nuovo bot prende il suo posto.") })
            bar {
                back(l)
                Spacer()
                Button(start == .terminal ? l("Stop and pair", "Ferma e abbina") : l("Continue", "Continua")) { tg(.begin) }
                    .buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            }
        case .preparing(let stopping):
            Spacer(minLength: 0)
            ProgressView().controlSize(.regular).frame(width: 64, height: 64)
            title(heading).padding(.top, 16)
            sentence(stopping ? l("Stopping {name}…", "Arresto di {name}…") : l("One moment…", "Un momento…"))
            Spacer(minLength: 0)
            bar { back(l); Spacer() }
        case .token(let checking, let problem):
            title(heading)
            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(l("1. In Telegram, open @BotFather and send /newbot. Choose a name, then a username ending in \u{201C}bot\u{201D}.",
                           "1. In Telegram, apri @BotFather e invia /newbot. Scegli un nome, poi un nome utente che finisca con \u{201C}bot\u{201D}."))
                        .font(Theme.body(12.5)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                    Button(l("Open BotFather", "Apri BotFather")) { tg(.openBotFather) }.buttonStyle(Pill(filled: false, small: true)).padding(.top, 7)
                    Text(l("2. BotFather gives you a token. Paste it here:", "2. BotFather ti dà un token. Incollalo qui:"))
                        .font(Theme.body(12.5)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true).padding(.top, 14)
                    SecretField(text: $token, placeholder: "123456789:AA…").padding(.top, 7).disabled(checking)
                    if let problem {
                        Text(TelegramWords.problem(problem, l: l)).font(Theme.body(11.5)).foregroundStyle(Theme.warn)
                            .fixedSize(horizontal: false, vertical: true).padding(.top, 7)
                    }
                }
            }
            .padding(.top, 16)
            Spacer(minLength: 0)
            bar {
                back(l)
                Spacer()
                if checking {
                    ProgressView().controlSize(.small)
                    Text(l("Checking…", "Verifica…")).font(Theme.body(12)).foregroundStyle(Theme.soft)
                } else {
                    Button(l("Continue", "Continua")) { tg(.submitToken) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
                        .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        case .waiting(let bot, let timedOut):
            title(heading)
            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.ok)
                        Text(bot.map { l("Found your bot: \($0)", "Bot trovato: \($0)") } ?? l("Found your bot.", "Bot trovato."))
                            .font(Theme.body(12.5, weight: .medium)).foregroundStyle(Theme.ink)
                    }
                    Text(l("3. Open your bot and press Start.", "3. Apri il tuo bot e premi Avvia."))
                        .font(Theme.body(12.5)).foregroundStyle(Theme.ink).padding(.top, 12)
                    Button(l("Open my bot", "Apri il mio bot")) { tg(.openBot) }.buttonStyle(Pill(filled: false, small: true)).padding(.top, 7)
                        .disabled(bot == nil)
                    if timedOut {
                        Text(l("No message yet. Send any message to your bot, then press Keep waiting.",
                               "Nessun messaggio ancora. Manda un messaggio al tuo bot, poi premi Continua ad attendere."))
                            .font(Theme.body(12)).foregroundStyle(Theme.soft).fixedSize(horizontal: false, vertical: true).padding(.top, 14)
                    }
                }
            }
            .padding(.top, 16)
            Spacer(minLength: 0)
            bar {
                back(l)
                Spacer()
                if timedOut {
                    Button(l("Keep waiting", "Continua ad attendere")) { tg(.keepWaiting) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
                } else {
                    ProgressView().controlSize(.small)
                    Text(l("Waiting for your first message…", "In attesa del tuo primo messaggio…")).font(Theme.body(12)).foregroundStyle(Theme.soft)
                }
            }
        case .candidate(let bot, let person):
            report(badge("person", fill: Theme.cream, tint: Theme.chestnut), title: l("Is this you?", "Sei tu?"),
                   text: bot.map { l("\u{201C}\(person)\u{201D} wrote to \($0).", "\u{201C}\(person)\u{201D} ha scritto a \($0).") }
                       ?? l("\u{201C}\(person)\u{201D} wrote to your bot.", "\u{201C}\(person)\u{201D} ha scritto al tuo bot."),
                   detail: l("Only this person will be able to talk to {name} on Telegram.", "Solo questa persona potrà parlare con {name} su Telegram."))
            bar {
                back(l)
                Spacer()
                Button(l("No", "No")) { tg(.notMe) }.buttonStyle(Pill(filled: false))
                Button(l("Yes, pair", "Sì, abbina")) { tg(.thisIsMe) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            }
        case .saving:
            Spacer(minLength: 0)
            ProgressView().controlSize(.regular).frame(width: 64, height: 64)
            title(heading).padding(.top, 16)
            sentence(l("Saving…", "Salvataggio…"))
            Spacer(minLength: 0)
            bar { Spacer() }
        case .paired(let bot, let on):
            report(badge("checkmark", fill: Theme.ok, tint: Theme.paper), title: l("All set", "Tutto pronto"),
                   text: bot.map { l("Telegram is paired with \($0).", "Telegram è abbinato a \($0).") } ?? l("Telegram is paired.", "Telegram è abbinato."),
                   detail: on ? l("Say hello to your bot on Telegram.", "Salutalo su Telegram, scrivendo al tuo bot.")
                              : l("{name} is starting…", "{name} si sta avviando…"))
            bar {
                Spacer()
                Button(l("Done", "Fine")) { close() }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            }
        case .notFinished(let startsAgain, let terminal):
            report(badge("exclamationmark.triangle", fill: Theme.warnBackground, tint: Theme.warn),
                   title: l("Telegram pairing was not finished", "L'abbinamento di Telegram non è stato completato"),
                   text: startsAgain == true ? l("{name} stays off until you choose.", "{name} resta spento finché non scegli.") : l("{name} is off.", "{name} è spento."),
                   detail: terminal ? l("You can also start it again in Terminal as before.", "Puoi anche riavviarlo nel Terminale come prima.") : nil)
            // The third choice on its own line, so the row below keeps its two buttons whole in every language. It is
            // offered only when the saved choice it follows can be read.
            if let startsAgain {
                Button(startsAgain ? l("Start {name} again", "Riavvia {name}") : l("Leave it off", "Lascialo spento")) { tg(.leave) }
                    .buttonStyle(LinkStyle()).fixedSize().padding(.bottom, 16)
            }
            bar {
                Spacer()
                Button(l("Pair an iPhone instead", "Abbina un iPhone")) { tg(.pairIPhoneInstead) }.buttonStyle(Pill(filled: false))
                Button(l("Continue pairing", "Continua l'abbinamento")) { tg(.continuePairing) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            }
        case .failed(let why):
            report(badge("exclamationmark.triangle", fill: Theme.warnBackground, tint: Theme.warn),
                   title: l("Pairing did not finish", "Abbinamento non completato"), text: TelegramWords.problem(why, l: l))
            bar {
                Spacer()
                Button(l("Close", "Chiudi")) { close() }.buttonStyle(Pill(filled: false))
                Button(l("Try again", "Riprova")) { tg(.tryAgain) }.buttonStyle(Pill()).keyboardShortcut(.defaultAction)
            }
        }
    }

    private func title(_ text: String) -> some View {
        Text(text).font(Theme.title(20)).foregroundStyle(Theme.ink).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }

    private func sentence(_ text: String) -> some View {
        Text(text).font(Theme.body(12.5)).foregroundStyle(Theme.soft).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true).padding(.top, 8)
    }

    /// A page that reports one thing: the badge, the title and the sentence, centred between the top and the bottom row.
    @ViewBuilder private func report(_ badge: some View, title text: String, text line: String, detail: String? = nil) -> some View {
        Spacer(minLength: 0)
        badge
        title(text).padding(.top, 16)
        sentence(line)
        if let detail { sentence(detail).padding(.top, -2) }
        Spacer(minLength: 0)
    }

    private func badge(_ symbol: String, fill: Color, tint: Color) -> some View {
        ZStack {
            Circle().fill(fill)
            Image(systemName: symbol).font(.system(size: 25, weight: .medium)).foregroundStyle(tint)
        }
        .frame(width: 64, height: 64)
        .accessibilityHidden(true)
    }

    /// The bottom row, as on the setup pages: Back on the left, the main button on the right.
    private func bar<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) { content() }.frame(minHeight: 30)
    }

    private func back(_ l: L) -> some View {
        Button(l("Back", "Indietro")) { send(.back) }.buttonStyle(LinkStyle())
    }

    private func steps(_ l: L) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(l("1. Install Briglia on your iPhone.", "1. Installa Briglia sul tuo iPhone."))
            Text(l("2. Open it: Pair, or Settings › Assistants › Pair another assistant.",
                   "2. Aprilo: Abbina, oppure Impostazioni › Assistenti › Abbina un altro assistente."))
            Text(l("3. Scan this code:", "3. Inquadra questo codice:"))
        }
        .font(Theme.body(12.5)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
    }

    private func choice(symbol: String, title: String, line: String, l: L, action: @escaping () -> Void) -> some View {
        Card(padding: 18) {
            VStack(spacing: 0) {
                ZStack {
                    Circle().fill(Theme.cream)
                    Image(systemName: symbol).font(.system(size: 21, weight: .regular)).foregroundStyle(Theme.chestnut)
                }
                .frame(width: 48, height: 48)
                .accessibilityHidden(true)
                Text(title).font(Theme.body(13.5, weight: .semibold)).foregroundStyle(Theme.ink).padding(.top, 12)
                Text(line).font(Theme.body(11.5)).foregroundStyle(Theme.soft).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                Spacer(minLength: 14)
                Button(l("Choose", "Scegli"), action: action).buttonStyle(Pill(small: true))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// m:ss
    static func clock(_ seconds: Int) -> String {
        let s = max(0, seconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// The QR code, drawn in the app from the payload (never fetched, never written to a file).
struct QRImage: View {
    var payload: String
    var body: some View {
        if let image = QRImage.render(payload) {
            Image(nsImage: image).interpolation(.none).resizable().scaledToFit()
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white))
        } else {
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.sunken)
        }
    }

    static func render(_ payload: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
