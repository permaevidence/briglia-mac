import AppKit
import SwiftUI

extension Screenshots {
    static var chatShots: [Shot] {
        let states = ["several", "one", "working", "new", "off", "failed", "privacy", "old-cli",
                      "unavailable", "notice", "update", "files", "long-names", "eight", "offer", "offer-small", "small", "largest-text", "stop-question", "slow-start", "slow-start-access"]
        let sending = ["sending-chips", "sending-active", "sending-retry", "sending-refused", "sending-waiting",
                       "sending-held", "sending-command", "sending-signin", "sending-missing"]
        let voice = ["voice-recording", "voice-transcribing", "voice-failed", "voice-no-provider", "voice-refused"]
        return (states + sending + voice + ["history-gap", "history-loading", "history-failed"] + ["more-cut", "more-next", "more-working"]).map { state in
            let size = state.hasSuffix("small") ? ChatWindowView.minimum : ChatWindowView.standard
            return Shot(name: state.hasPrefix("more-") || state.hasPrefix("voice-") || state.hasPrefix("history-") || state.hasPrefix("sending-") ? state : "chat-" + state, size: size, view: { lang in
                let screen = chatScreen(state, lang)
                return AnyView(ChatWindowView(screen: screen, lang: lang, previewTyping: true, previewStop: state == "stop-question", sound: chatSound, send: { _ in })
                    .environment(\.dynamicTypeSize, state == "largest-text" ? .accessibility5 : .large)
                    .frame(width: size.width, height: size.height))
            })
        }
    }

    private static var chatSound: ChatSound {
        let sound = ChatSound()
        for i in 0..<90 {
            let t = Double(i)
            sound.show(23, max(0.04, 0.42 + 0.3 * sin(t * 0.9) * sin(t * 0.17) + 0.16 * sin(t * 2.3)))
        }
        return sound
    }

    static func chatScreen(_ state: String, _ lang: Lang = .en) -> ChatScreen {
        let l = L(lang)
        let now = Calendar.current.date(bySettingHour: 10, minute: 42, second: 0, of: Date()) ?? Date()
        let names = ["Bree", l("Work", "Lavoro"), l("Health", "Salute"), l("Travel", "Viaggi"),
                     "Studio", l("Home", "Casa"), l("Books", "Libri"), l("Music", "Musica")]
        let previews = [
            l("Here is the draft. Shall I send it?", "Ecco la bozza. La invio?"),
            l("The offer is ready to send.", "L’offerta è pronta per l’invio."),
            l("Your week looks good. One thing…", "La settimana è tranquilla. Solo una cosa…"),
            l("Two trains fit your plan.", "Ci sono due treni che vanno bene."),
            l("The logo files are in the folder.", "I file del logo sono nella cartella."),
            l("I made a shopping list.", "Ho fatto la lista della spesa."),
            l("The library closes at six.", "La biblioteca chiude alle sei."),
            l("Rehearsal is on Friday.", "Le prove sono venerdì.")
        ]
        let count = state == "one" || state.hasPrefix("offer") || state.hasPrefix("slow-start") ? 1 : state == "eight" ? 8 : state == "new" ? 2 : 5
        let times = ["10:42", "10:40", "9:15", l("Yesterday", "Ieri"), l("Tuesday", "Martedì"),
                     l("Monday", "Lunedì"), "12/12", "10/12"]
        var assistants = (0..<count).map { index in
            ChatScreen.Assistant(id: AssistantTarget(installationID: "sample", profileID: "a\(index)", generation: "g1"),
                                 name: names[index], character: AssistantCharacter.allCases[index],
                                 state: (state == "off" || state == "sending-waiting") ? .off : index == 1 ? .working : .ready,
                                 time: times[index], preview: previews[index], unread: index == 2 ? .count(2) : .none)
        }
        let index = ["working", "stop-question", "new", "failed"].contains(state) ? 1 : 0
        let selected = ChatScreen.ID(target: assistants[index].id, epoch: 1)
        if state == "eight" {
            assistants[4].unread = .overflow
            assistants[6].unread = .dot
        }
        let snapshot = (state == "off" || state == "sending-waiting") ? snap(view: "off", desired: "stopped")
            : snap(view: "running", owner: owner(task: ["working", "stop-question"].contains(state)), own: true,
                   permissions: state == "notice" ? "less" : "full")
        var input = WindowInput(snapshot: snapshot)
        if state.hasPrefix("slow-start") {
            // The first start after setup, with nothing said yet.
            input = WindowInput(snapshot: snap(view: "starting", permissions: state == "slow-start" ? "full" : "less") {
                $0.launch = .init(phase: "running")
            }, sameViewFor: 25, documents: .allowed)
        }
        if state == "update" {
            input = main("sample", snapshot, update: "1.0.2").input ?? input
        }
        if state.hasPrefix("offer") {
            // An app that was set up without an iPhone and without Telegram.
            input.snapshot?.owner?.telegram = false
            input.snapshot?.owner?.phonesPaired = 0
            input.snapshot?.owner?.version = "0.2.88"
            input.offersPhone = true
        }
        let notice = ChatNotice(WindowModel.face(input, lang: lang))
        var screen = ChatScreen(assistants: assistants, selected: selected, ai: "GPT-6.2 Astra · " + l.effort("high"), notice: notice)
        func row(_ number: Int, _ sender: ChatRow.Sender, _ text: String) -> ChatRow {
            ChatRow(id: String(number), sender: sender, text: text, date: now.addingTimeInterval(Double(number - 4) * 60))
        }
        screen.rows = [
            row(0, .user, l("Compare the three solar quotes in my Documents folder and tell me which one is best.",
                            "Confronta i tre preventivi per il fotovoltaico nella cartella Documenti e dimmi qual è il migliore.")),
            row(2, .assistant, l("""
                **Fronius is the best of the three.**

                1. **Fronius**, €1,840. A 10-year warranty and the best fit for the shade on the east roof.
                2. **Huawei**, €1,590. Extending the 5-year warranty costs another €210.
                3. **SunTech**, €1,720. No monitoring app, and the installer is 90 km away.

                Over ten years Fronius comes out about €300 ahead of Huawei.
                """, """
                **Fronius è il migliore dei tre.**

                1. **Fronius**, 1.840 €. Garanzia di 10 anni e resa migliore con l’ombra sul tetto a est.
                2. **Huawei**, 1.590 €. Estendere la garanzia di 5 anni costa altri 210 €.
                3. **SunTech**, 1.720 €. Nessuna app di monitoraggio e l’installatore è a 90 km.

                In dieci anni con Fronius risparmi circa 300 € rispetto a Huawei.
                """)),
            row(3, .user, l("Perfect. Write to Fronius and ask when they can come.",
                            "Perfetto. Scrivi a Fronius e chiedi quando possono venire.")),
            row(4, .assistant, previews[0])
        ]
        screen.rows[1].files = [.init(name: l("Solar quotes compared.pdf", "Confronto preventivi.pdf"))]
        screen.rows[2].voice = true
        switch state {
        case "more-cut", "more-next", "more-working":
            let first = l("""
            **Your heating options for the Durantini flat**

            I compared four ways to replace the boiler. The short version: an air-to-water heat pump costs the most today and the least over ten years.

            ## 1. Condensing boiler
            The cheapest to install, about €2,400 with the flue. It keeps you on gas, and gas is what made last winter expensive. Nothing else in the flat has to change, and the work takes one day.

            ## 2. Air-to-water heat pump
            About €7,800 before the tax deduction. The radiators can stay if the water runs at 50 degrees, which is enough for this flat because the windows are new. The outdoor unit fits on the courtyard balcony, but the building has to be told first.

            ## 3. Air-to-air units
            About €4,200 for three rooms. Quick to install and they also cool in summer. Hot water would need its own electric boiler, so the
            """, """
            **Le opzioni di riscaldamento per l’appartamento di via dei Durantini**

            Ho confrontato quattro modi per sostituire la caldaia. In breve: la pompa di calore aria-acqua oggi costa di più e in dieci anni costa meno.

            ## 1. Caldaia a condensazione
            La più economica da installare, circa 2.400 € con la canna fumaria. Resti però legato al gas, che lo scorso inverno ha pesato di più. Nell’appartamento non cambia altro e il lavoro dura un giorno.

            ## 2. Pompa di calore aria-acqua
            Circa 7.800 € prima della detrazione. I termosifoni possono restare se l’acqua arriva a 50 gradi, che qui bastano perché le finestre sono nuove. L’unità esterna sta sul balcone del cortile, ma prima va avvisato il condominio.

            ## 3. Climatizzatori aria-aria
            Circa 4.200 € per tre stanze. Si installano in fretta e d’estate rinfrescano. Per l’acqua calda serve però uno scaldabagno elettrico, quindi il
            """)
            let next = l("""
            saving is smaller than it looks at first.

            ## 4. Hybrid system
            About €6,100. A small heat pump does most of the work and the boiler helps on the coldest days. It makes sense in houses with old windows, less so here.

            ## What changes the result
            - **The deduction.** It covers half of the cost over ten years, but only with a bank transfer made for it.
            - **The electricity contract.** With 3 kW the heat pump and the oven can't run together. Going to 4.5 kW costs about €9 a month.
            - **The tenants.** If they pay the bills, the
            """, """
            risparmio è minore di quanto sembra.

            ## 4. Sistema ibrido
            Circa 6.100 €. Una piccola pompa di calore fa quasi tutto e la caldaia aiuta nei giorni più freddi. Ha senso con finestre vecchie, meno in questo caso.

            ## Che cosa cambia il risultato
            - **La detrazione.** Copre metà della spesa in dieci anni, ma solo con il bonifico dedicato.
            - **Il contratto della luce.** Con 3 kW pompa di calore e forno non vanno insieme. Passare a 4,5 kW costa circa 9 € al mese.
            - **Gli inquilini.** Se pagano loro le bollette, il
            """)
            func left(_ count: Int) -> String { "\n\n[MESSAGE TRUNCATED — \(count) more characters. Send /continue to receive the next part.]" }
            var open: Int?
            screen.rows = []
            for item in [row(0, .user, l("What are my options for the heating in the Durantini flat?", "Quali opzioni ho per il riscaldamento dell’appartamento di via dei Durantini?")),
                         row(2, .assistant, first + " " + left(5_090))]
                + (state == "more-next" ? [row(3, .assistant, CutAnswer.continued + next + left(1_240))] : []) {
                _ = CutAnswer.add(item, to: &screen.rows, open: &open)
            }
            if state == "more-working" {
                screen.rows.append(row(4, .user, l("Thanks, that's enough. Write to the building manager about the outdoor unit.", "Grazie, mi basta così. Scrivi all’amministratore per l’unità esterna.")))
                screen.assistants[0].state = .working
                screen.work = .init(since: now.addingTimeInterval(-12), now: now)
            }
        case "voice-recording":
            screen.assistants[0].recording = true
            screen.recording = .init(id: "recording", seconds: 23, active: true)
        case "voice-no-provider": screen.micIssue = .provider
        case "voice-refused": screen.micIssue = .refused
        case "voice-transcribing", "voice-failed":
            var pending = row(5, .user, "")
            pending.voice = true
            pending.delivery = state == "voice-transcribing" ? .transcribing : .transcriptionFailed(charged: true)
            screen.rows.append(pending)
        case "history-gap", "history-loading", "history-failed":
            var label = row(0, .assistant, "")
            label.history = state == "history-gap" ? .gap(start: now.addingTimeInterval(-172800), end: now)
                : state == "history-loading" ? .loading : .failed
            screen.rows = [label] + Array(screen.rows.suffix(2))
        case "working", "stop-question":
            screen.ai = "DeepSeek V4.1 Flash · " + l.effort("high")
            screen.work = .init(since: now.addingTimeInterval(-80), now: now)
            screen.draft = l("Also mark the ones older than 60 days", "Segna anche quelle di oltre 60 giorni fa")
            screen.rows = [
                row(1, .user, l("Go through the invoices from November and make a table with what is still unpaid.",
                                "Controlla le fatture di novembre e fai una tabella con quelle ancora da pagare.")),
                row(2, .assistant, l("I found 34 invoices. I'm checking them against the bank statement now.",
                                     "Ho trovato 34 fatture. Le sto confrontando con l’estratto conto."))
            ]
        case "new":
            screen.rows = []
            screen.assistants[1].name = "Ginger"
            screen.assistants[1].state = .ready
            screen.assistants[1].time = l("Now", "Ora")
            screen.assistants[1].preview = l("Ready", "Pronto")
        case "slow-start", "slow-start-access":
            screen.rows = []
            screen.assistants[0].state = .starting
            screen.assistants[0].preview = ""
            screen.assistants[0].time = ""
            screen.field = .waiting
        case "off": screen.field = .off
        case "failed":
            screen.assistants[1].state = .failed
            screen.field = .failed
            screen.rows = []
        case "privacy":
            screen.assistants[0].hidden = true
            screen.field = .privacy
        case "unavailable", "old-cli":
            screen.assistants[0].state = .unavailable
            screen.field = state == "old-cli" ? .oldCLI : .unavailable
            screen.rows = []
        case "sending-active", "sending-retry", "sending-refused", "sending-waiting":
            var pending = row(5, .user, l("Please check the attached quote.", "Controlla il preventivo allegato."))
            let file = l("Solar panels.pdf", "Pannelli solari.pdf")
            pending.files = [.init(name: file)]
            switch state {
            case "sending-active": pending.delivery = .sending
            case "sending-retry": pending.delivery = .retry(uncertain: false, reason: .history)
            case "sending-refused": pending.delivery = .refused(file: file)
            default:
                screen.field = .off
                pending.delivery = .waiting
            }
            screen.rows.append(pending)
        case "sending-held":
            screen.rows = []
            screen.held = 1
            screen.field = .unavailable
            screen.assistants[0].preview = ""
        case "sending-command":
            screen.note = l("The conversation is visible.", "La conversazione è visibile.")
        case "sending-signin":
            screen.draft = "http://localhost/auth/callback?code=example"
            screen.prompt = .signin
        case "sending-missing":
            screen.rows[3].files = [.init(name: l("Draft.pdf", "Bozza.pdf"), missing: true)]
        case "files", "sending-chips":
            screen.files = [.init(id: "photo", name: l("Roof east.jpg", "Tetto est.jpg"),
                                  thumbnail: Resources.image("tofu-still")?.tiffRepresentation),
                            .init(id: "pdf", name: l("Quote Huawei.pdf", "Preventivo Huawei.pdf"))]
            screen.draft = l("Does this change your answer?", "Questo cambia la tua risposta?")
        case "long-names":
            screen.assistants[0].name = l("Bree for the Milan office", "Bree per l’ufficio di Milano")
            screen.assistants[1].name = l("Administrative department", "Dipartimento amministrativo")
            screen.ai = "DeepSeek V4.1 Flash · OpenRouter · " + l.effort("xhigh")
        default: break
        }
        return screen
    }
}

/// An offscreen window has no display link. Show the middle of the same
/// typing clip the visible window plays.
struct TypingPreview: View {
    let character: AssistantCharacter
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        BreeTile(side: ChatWorking.height, image: frame(), character: character)
    }

    private func frame() -> CGImage? {
        guard let folder = Resources.folder,
              let decoder = try? BreeDecoder(folder: folder, character: character, segment: .typing,
                                             dark: scheme == .dark, skipping: character.counts.typing / 2)
        else { return nil }
        return try? decoder.next()
    }
}
