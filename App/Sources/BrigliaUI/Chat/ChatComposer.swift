import AppKit
import SwiftUI

struct ChatComposer: View {
    let screen: ChatScreen
    let l: L
    let scale: CGFloat
    let focus: Int
    let maxHeight: CGFloat
    var sound: ChatSound?
    let send: (ChatEvent) -> Void
    @State private var composing = false

    private func input(_ event: ChatEvent.Input) { send(.input(screen.selected, event)) }

    var body: some View {
        Group {
            switch screen.field {
            case .write:
                VStack(spacing: 6) {
                    if let issue = screen.micIssue { explanation(issue).font(Theme.body(12 * scale)) }
                    if let clip = screen.recording { recording(clip) }
                    else { editor }
                }
            case .waiting:
                EmptyView()
            case .off:
                if let power = screen.notice.power, power == .start {
                    Button { send(.perform(power)) } label: {
                        Label(l("Turn on Briglia", "Accendi Briglia"), systemImage: "power")
                            .font(Theme.body(14.5 * scale, weight: .semibold)).foregroundStyle(Theme.onChestnut)
                            .padding(.horizontal, 34).padding(.vertical, 10).frame(minHeight: 42)
                            .background(Theme.chestnut, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            case .failed:
                replacement(l("Didn't start", "Non si è avviato"), l("Try again", "Riprova")) {
                    send(.retry(screen.selected.target))
                }
                .disabled(!screen.allowsRetry)
            case .privacy:
                replacement(l("This conversation is hidden", "Questa conversazione è nascosta"),
                            l("Show conversation", "Mostra conversazione")) { input(.show) }
            case .oldCLI:
                let update = screen.notice.update?.button
                replacement(l("Update Briglia to chat here", "Aggiorna Briglia per scrivere qui"),
                            update?.title ?? l("Update", "Aggiorna")) {
                    send(.perform(.update(update?.command ?? .check)))
                }
                .disabled(update?.disabled == true)
            case .unavailable:
                replacement(l("Chat isn't available right now", "La chat non è disponibile al momento"),
                            l("Try again", "Riprova")) { input(.reconnect) }
            }
        }
        .frame(maxWidth: 640)
        .onChange(of: screen.field) { composing = false }
    }

    private func replacement(_ reason: String, _ title: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 9) {
            Text(reason).font(Theme.body(13 * scale)).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(title, action: action).buttonStyle(Pill())
        }
    }

    @ViewBuilder private func explanation(_ issue: ChatScreen.MicIssue) -> some View {
        switch issue {
        case .provider:
            Text(l("Choose a voice provider in Settings before recording.", "Scegli un fornitore per la voce nelle Impostazioni prima di registrare."))
            Button(l("Open Providers", "Apri Fornitori")) { input(.providers) }.buttonStyle(.plain).foregroundStyle(Theme.chestnut)
        case .refused:
            Text(l("Allow Briglia to use the microphone to record voice messages.", "Consenti a Briglia di usare il microfono per registrare messaggi vocali."))
            Button(l("Open System Settings", "Apri Impostazioni di Sistema")) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
            }.buttonStyle(.plain).foregroundStyle(Theme.chestnut)
        case .unavailable:
            Text(l("Couldn’t start recording. Try again.", "Non ho potuto avviare la registrazione. Riprova."))
        case .checking:
            Text(l("Preparing to record…", "Preparazione della registrazione…"))
        case .busy:
            Text(l("A recording is in progress in another chat.", "È in corso una registrazione in un’altra chat."))
        }
    }

    private func recording(_ clip: ChatScreen.Recording) -> some View {
        HStack(spacing: 10) {
            ChatIcon(symbol: "xmark", label: l("Discard", "Elimina")) { input(.discardRecording(clip.id)) }
            Circle().fill(clip.active ? Theme.warn : Theme.soft).frame(width: 8, height: 8)
                .accessibilityLabel(clip.active ? l("Recording", "Registrazione") : l("Stopped", "Interrotta"))
            if clip.active, let sound { Live(sound: sound, l: l, scale: scale) }
            else { Level(seconds: clip.seconds, levels: [], l: l, scale: scale) }
            ChatIcon(symbol: "arrow.up", label: l("Send", "Invia"), fill: Theme.chestnut, ink: Theme.onChestnut) {
                input(.sendRecording(clip.id))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(Theme.surface, in: Capsule())
        .overlay { Capsule().strokeBorder(Theme.line, lineWidth: 0.75) }
    }

    private struct Live: View {
        @ObservedObject var sound: ChatSound
        let l: L
        let scale: Double
        var body: some View { Level(seconds: sound.seconds, levels: sound.levels, l: l, scale: scale) }
    }

    private struct Level: View {
        let seconds: Int
        let levels: [Double]
        let l: L
        let scale: Double
        var body: some View {
            Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                .font(Theme.body(14 * scale)).monospacedDigit()
            // The newest at the right end, the time before it as dots.
            Canvas { context, size in
                // All in Double: Swift before 6.4 finds a mix with CGFloat ambiguous.
                let tall = Double(size.height), step = 4.0, count = max(0, Int(Double(size.width) / step))
                let shown = Array(levels.suffix(count)), quiet = count - shown.count
                for i in 0..<count {
                    let height: Double = i < quiet ? 2 : max(2, shown[i - quiet] * tall)
                    let bar = CGRect(x: Double(i) * step, y: (tall - height) / 2, width: 2, height: height)
                    context.fill(Path(roundedRect: bar, cornerRadius: 1), with: .color(i < quiet ? Theme.line : Theme.chestnut))
                }
            }
            .frame(height: 22).frame(maxWidth: .infinity)
            .accessibilityElement()
            .accessibilityLabel(l("Microphone level", "Livello del microfono"))
            .accessibilityValue("\(Int((levels.last ?? 0) * 100)) %")
        }
    }

    private var editor: some View {
        let prompt = l("Message {name}", "Scrivi a {name}")
        return VStack(spacing: 5) {
            if !screen.files.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(screen.files) { file in card(file) }
                    }
                    .padding(.horizontal, 4).padding(.top, 6)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                ChatIcon(symbol: "plus", label: l("Attach files", "Allega file"), action: chooseFiles)
                ChatEditor(draft: screen.draft, label: prompt, scale: scale, focus: focus, maxHeight: maxHeight,
                           report: input, submit: submit, composing: $composing)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .leading) {
                        if screen.draft.isEmpty && !composing {
                            Text(prompt).font(Theme.body(13.5 * scale)).foregroundStyle(Theme.faint)
                                .lineLimit(1).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                ChatIcon(symbol: "mic", label: l("Voice message", "Messaggio vocale")) { input(.microphone) }
                if screen.canSend && !composing {
                    ChatIcon(symbol: "arrow.up", label: l("Send", "Invia"), fill: Theme.chestnut, ink: Theme.onChestnut) {
                        submit(screen.draft)
                    }
                }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.line, lineWidth: 0.75) }
        .shadow(color: .black.opacity(0.06), radius: 2, y: 1)
    }

    private func submit(_ text: String) {
        guard !composing, !screen.preparingFiles, !screen.files.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        input(.send(text, screen.files))
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK { input(.attach(panel.urls)) }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            panel.begin(completionHandler: finish)
        }
    }

    private func card(_ file: ChatScreen.Attachment) -> some View {
        let remove = l("Remove \(file.name)", "Rimuovi \(file.name)")
        return HStack(spacing: 8) {
            if let bytes = file.thumbnail, let image = NSImage(data: bytes) {
                Image(nsImage: image).resizable().scaledToFill().frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6)).accessibilityHidden(true)
            } else {
                Image(systemName: "doc.text").font(.system(size: 24)).foregroundStyle(Theme.chestnut)
                    .accessibilityHidden(true)
            }
            Text(verbatim: file.name).font(Theme.body(12 * scale)).lineLimit(2).truncationMode(.middle)
                .frame(maxWidth: 170).help(file.name)
        }
        .padding(.horizontal, 10).padding(.vertical, 6).frame(minHeight: 50)
        .background(Theme.sunken, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line) }
        .overlay(alignment: .topTrailing) {
            Button { input(.remove(file.id)) } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.paper).frame(width: 18, height: 18).background(Theme.soft, in: Circle())
            }
            .buttonStyle(.plain).accessibilityLabel(remove).help(remove).offset(x: 4, y: -5)
        }
    }
}
