import AppKit
import SwiftUI

struct ChatWindowView: View {
    static let minimum = CGSize(width: 520, height: 480)
    static let standard = CGSize(width: 1000, height: 680)

    let screen: ChatScreen
    let lang: Lang
    var previewTyping = false
    /// For pictures and tests: the question is open from the start.
    var previewStop = false
    var sound: ChatSound?
    let send: (ChatEvent) -> Void
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var overlayOpen = false
    @State private var stopping: ChatScreen.ID?
    @State private var focus = 0
    @State private var topHeight: CGFloat = 52
    @State private var noteHeight: CGFloat = 18

    private var l: L { L(lang, name: screen.assistant?.name ?? "Briglia") }
    private var asking: Bool { stopping != nil || screen.notice.question != nil || screen.prompt != nil }

    // The Mac also has a system text size preference, independent of the
    // SwiftUI environment supplied to a preview or a picture.
    private var scale: CGFloat {
        let sizes = DynamicTypeSize.allCases.filter { $0 > .large && $0 <= textSize }
        return max(NSFont.preferredFont(forTextStyle: .body, options: [:]).pointSize / 13, 1 + CGFloat(sizes.count) * 0.09)
    }

    #if DEBUG
    static var drawings = 0
    #endif

    var body: some View {
        #if DEBUG
        let _ = { Self.drawings += 1 }()
        #endif
        ZStack {
            window.disabled(asking).accessibilityHidden(asking)
            if asking { question }
        }
        .onChange(of: screen.selected) { stopping = nil; overlayOpen = false }
        .onChange(of: screen.canStop) { if !screen.canStop { stopping = nil } }
        .onAppear { if previewStop { askToStop() } }
        .onChange(of: screen.notice.question) { stopping = nil }
        .frame(minWidth: Self.minimum.width, idealWidth: Self.standard.width, maxWidth: .infinity,
               minHeight: Self.minimum.height, idealHeight: Self.standard.height, maxHeight: .infinity)
        .background(Theme.paper)
        .foregroundStyle(Theme.ink)
    }

    private var window: some View {
        GeometryReader { proxy in
            let narrow = proxy.size.width < 720
            let pinned = !narrow && screen.showsColumn
            let over = narrow && overlayOpen
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    if pinned { column { send(.column(false)) } }
                    chat(pinned: pinned, height: proxy.size.height) {
                        if narrow { overlayOpen = true } else { send(.column(true)) }
                    }
                    .disabled(over)
                    .accessibilityHidden(over)
                }
                if over {
                    Theme.dim.onTapGesture { overlayOpen = false }
                    column { overlayOpen = false }
                        .shadow(color: .black.opacity(0.16), radius: 12, x: 4)
                }
            }
            .onChange(of: narrow) { overlayOpen = false }
            .background(ChatKeys(handle: shortcut).allowsHitTesting(false))
        }
    }

    private func column(close: @escaping () -> Void) -> some View {
        ChatColumn(screen: screen, l: l, scale: scale, close: close, choose: choose, send: send)
            .frame(width: 248)
            .background(Theme.sunken)
            .overlay(alignment: .trailing) { Rectangle().fill(Theme.line).frame(width: 0.5) }
    }

    private func chat(pinned: Bool, height: CGFloat, open: @escaping () -> Void) -> some View {
        // Leave room for the last message even when a notice and the file
        // cards are both visible. The field scrolls sooner in a short window.
        let cards: CGFloat = screen.files.isEmpty ? 0 : 78
        let reserved: CGFloat = screen.work != nil ? 180 : 80
        let editorHeight = max(28, height - topHeight - cards - reserved - 50)
        return VStack(spacing: 0) {
            VStack(spacing: 0) {
                ChatHeader(screen: screen, l: l, scale: scale, pinned: pinned, open: open, stop: askToStop, send: send)
                if let failure = screen.failure {
                    Text(failure).font(Theme.body(12 * scale)).foregroundStyle(Theme.soft).lineLimit(1).padding(.top, 6)
                }
                ChatStrip(notice: screen.notice, l: l, scale: scale, limit: height * 0.25) { send(.perform($0)) }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topHeight = $0 }
            if let assistant = screen.assistant {
                conversation(assistant)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(screen.field == .off ? 0.55 : 1)
                    .padding(.bottom, 10)
                if let note = screen.note {
                    ScrollView {
                        Text(verbatim: note).font(Theme.body(12 * scale)).foregroundStyle(Theme.soft)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { noteHeight = $0 }
                    }
                    // As high as the note itself. Only a long one scrolls.
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxWidth: 640).frame(height: min(noteHeight, 112, height * 0.18))
                    .padding(.bottom, 8)
                    .padding(.horizontal, 24)
                }
                if screen.held > 0 {
                    HStack {
                        Text(screen.held == 1
                             ? l("1 unsent message is held back", "1 messaggio non inviato è sospeso")
                             : l("\(screen.held) unsent messages are held back", "\(screen.held) messaggi non inviati sono sospesi"))
                        Button(l("Discard", "Elimina")) { send(.input(screen.selected, .discardHeld)) }
                            .buttonStyle(.plain).foregroundStyle(Theme.chestnut)
                    }.font(Theme.body(12 * scale)).padding(.bottom, 8)
                }
                if let issue = screen.issue {
                    Text(verbatim: issue).font(Theme.body(12 * scale)).foregroundStyle(Theme.soft)
                        .multilineTextAlignment(.center).padding(.horizontal, 24)
                }
                if screen.savedDraft {
                    Button(l("Switch drafts", "Cambia bozza")) { send(.input(screen.selected, .switchDraft)) }
                        .buttonStyle(.plain).foregroundStyle(Theme.chestnut)
                }
                ChatComposer(screen: screen, l: l, scale: scale, focus: focus, maxHeight: editorHeight, sound: sound, send: send)
                    .id(screen.selected)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24).padding(.top, 6).padding(.bottom, 18)
            } else {
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.paper)
        .modifier(ChatDrop(id: screen.selected, enabled: screen.field == .write && !asking && !overlayOpen, send: send))
    }

    @ViewBuilder private func conversation(_ assistant: ChatScreen.Assistant) -> some View {
        if screen.field == .privacy || assistant.hidden {
            Image(systemName: "lock").font(.system(size: 36)).foregroundStyle(Theme.faint).accessibilityHidden(true)
        } else if screen.rows.isEmpty && screen.page?.hasOlder != true && (screen.work == nil || screen.field != .write) {
            ViewThatFits(in: .vertical) {
                welcome(assistant, side: 190)
                ScrollView { welcome(assistant, side: 96).frame(maxWidth: .infinity) }
            }
        } else {
            ChatConversation(rows: screen.rows, l: l, scale: scale, character: assistant.character,
                             work: screen.field == .write ? screen.work : nil, previewTyping: previewTyping,
                             page: screen.page, more: screen.work == nil ? screen.more : screen.more.map { _ in .busy }, id: screen.selected, send: send)
                .id(screen.selected).id(lang)
        }
    }

    private func welcome(_ assistant: ChatScreen.Assistant, side: CGFloat) -> some View {
        VStack(spacing: 5) {
            BreeTile(side: side, character: assistant.character)
            if screen.field == .write {
                Text(l("{name} is ready", "{name} è pronto")).font(Theme.title(24 * scale)).padding(.top, 5)
                Text(l("Write or say what you need.", "Scrivi o di’ cosa ti serve."))
                    .font(Theme.body(13 * scale)).foregroundStyle(Theme.soft)
            }
        }
        .multilineTextAlignment(.center).padding(.horizontal, 20).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var question: some View {
        ZStack {
            Theme.dim
            if let question = screen.notice.question {
                ViewThatFits(in: .vertical) {
                    QuestionSheet(question) { send(.answer($0)) }.fixedSize()
                    ScrollView { QuestionSheet(question) { send(.answer($0)) }.fixedSize().frame(maxWidth: .infinity) }
                }
            } else if let prompt = screen.prompt, prompt != .stop {
                VStack(spacing: 14) {
                    if prompt == .signin {
                        Text(l("This looks like a sign-in address. It belongs in Settings, Providers.",
                               "Sembra un indirizzo di accesso. Va inserito in Impostazioni, Fornitori."))
                        Button(l("Open Providers", "Apri Fornitori")) { send(.input(screen.selected, .providers)) }
                            .buttonStyle(Pill())
                    } else {
                        Text(prompt == .unknown ? l("Unknown command", "Comando sconosciuto") :
                             l("Run this command?", "Eseguire questo comando?"))
                        ScrollView {
                            Text(verbatim: screen.draft).textSelection(.enabled)
                        }.frame(maxHeight: 140)
                        if prompt == .command {
                            Button(l("Run command", "Esegui comando")) { send(.input(screen.selected, .run)) }
                                .buttonStyle(Pill())
                        }
                    }
                    Button(l("Send as a message", "Invia come messaggio")) { send(.input(screen.selected, .asMessage)) }
                        .buttonStyle(Pill(filled: false))
                    Button(l("Cancel", "Annulla")) { send(.input(screen.selected, .cancel)) }
                        .buttonStyle(.plain).keyboardShortcut(.cancelAction)
                }
                .font(Theme.body(14 * scale)).multilineTextAlignment(.center)
                .padding(22).frame(width: 380)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
            } else if screen.prompt == .stop || (stopping == screen.selected && screen.canStop) {
                VStack(spacing: 14) {
                    Text(l("Stop all of {name}'s work?", "Interrompere tutto il lavoro di {name}?"))
                        .font(Theme.body(14 * scale, weight: .semibold)).multilineTextAlignment(.center)
                    HStack {
                        Button(l("Cancel", "Annulla")) {
                            stopping = nil
                            if screen.prompt == .stop { send(.input(screen.selected, .cancel)) }
                        }
                            .buttonStyle(Pill(filled: false)).keyboardShortcut(.cancelAction)
                        // No Return for this one. It ends everything the assistant is doing.
                        Button(l("Stop", "Interrompi")) {
                            stopping = nil
                            send(.input(screen.selected, screen.prompt == .stop ? .run : .stop))
                        }.buttonStyle(Pill())
                    }
                }
                .padding(22).frame(width: 350)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    private func askToStop() {
        if screen.canStop && !asking { stopping = screen.selected }
    }

    private func choose(_ target: AssistantTarget) {
        overlayOpen = false
        focus += 1
        send(.select(target))
    }

    private func shortcut(_ key: String) -> Bool {
        guard !asking else { return false }
        switch key {
        case "n" where screen.canCreate: send(.newAssistant)
        case ",": send(.settings)
        case "P": send(.perform(screen.notice.phones))
        case "\u{1b}" where overlayOpen: overlayOpen = false
        case "\u{1b}":
            guard let clip = screen.recording else { return false }
            send(.input(screen.selected, .discardRecording(clip.id)))
        default:
            guard let n = Int(key), (1...8).contains(n), n <= screen.assistants.count else { return false }
            choose(screen.assistants[n - 1].id)
        }
        return true
    }
}

private struct ChatKeys: NSViewRepresentable {
    let handle: (String) -> Bool

    func makeNSView(context: Context) -> Keys { Keys(frame: .zero) }
    func updateNSView(_ view: Keys, context: Context) {
        view.handle = context.environment.isEnabled ? handle : nil
    }

    final class Keys: NSView {
        var handle: ((String) -> Bool)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard let window, window.windowNumber == event.windowNumber, window.attachedSheet == nil,
                  event.type == .keyDown, !event.isARepeat, !isHiddenOrHasHiddenAncestor,
                  let key = event.charactersIgnoringModifiers?.lowercased() else {
                return super.performKeyEquivalent(with: event)
            }
            if flags == [.command, .shift], key == "p" { return handle?("P") == true }
            if flags == [.command] || (flags.isEmpty && key == "\u{1b}") { return handle?(key) == true }
            return super.performKeyEquivalent(with: event)
        }
    }
}
