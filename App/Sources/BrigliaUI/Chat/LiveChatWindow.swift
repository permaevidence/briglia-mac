import AppKit
import HostKit
import SwiftUI

public struct LiveChatWindow: View {
    @ObservedObject private var model: AppModel
    @ObservedObject private var chat: ChatModel
    @State private var newest = Offers()

    /// The window isn't drawn again for every publication. What is pressed
    /// there still uses the offers of the newest one.
    @MainActor private final class Offers {
        var perform: (ChatEvent) -> Void = { _ in }
    }

    public init(model: AppModel) {
        self.model = model
        chat = model.chat
    }

    public var body: some View {
        let grid = model.assistantGridInput.flatMap { $0.snapshot.rows.count > 1 ? $0 : nil }
        let face = model.face
        let actions = ChatActions(model: model, grid: grid, face: face)
        let sheets = WindowSheets(model: model, lang: model.lang, grid: grid)
        let screen = actions.enabled(chat.screen(face: face, question: model.question, lang: model.lang,
                                                updating: model.isUpdating, legacy: model.needsNewerBriglia,
                                                failed: model.chatStartFailed))
        let _ = { newest.perform = actions.perform }()
        Drawn(changes: chat.changes, screen: screen, lang: model.lang, sound: chat.sound) { [weak chat, newest] event in
            chat?.handle(event, management: { newest.perform($0) })
        }
        .equatable()
        .disabled(sheets.localPicker != nil)
        .accessibilityHidden(sheets.localPicker != nil)
        .modifier(sheets)
        .background {
            if model.live { ChatWindowFrame(chat: chat).allowsHitTesting(false) }
        }
    }
}

/// The app asks for its status every second. Laying out the whole window
/// each time costs more than everything else, also while it is closed.
private struct Drawn: View, Equatable {
    let changes: Int
    let screen: ChatScreen
    let lang: Lang
    let sound: ChatSound
    let send: (ChatEvent) -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.changes == b.changes && a.lang == b.lang && a.screen == b.screen
    }

    var body: some View { ChatWindowView(screen: screen, lang: lang, sound: sound, send: send) }
}

/// Capture the offers of this publication, including the ones that wait
/// for fresher evidence. No tile index survives a change of publication.
@MainActor
struct ChatActions {
    let model: AppModel
    private var create: (() -> Void)?
    private var settings: [AssistantTarget: () -> Void] = [:]
    private var providers: [AssistantTarget: () -> Void] = [:]
    private var retries: [AssistantTarget: () -> Void] = [:]
    private var soloSettings: (() -> Void)?
    private let solo: Bool

    init(model: AppModel, grid: AssistantGridInput?, face: MainFace) {
        self.model = model
        solo = grid == nil
        guard model.question == nil else { return }
        guard let grid else {
            if let press = model.newAssistantPress { create = { press({}) } }
            if !face.hasExtras && !model.needsNewerBriglia {
                soloSettings = model.localEntry?.gear(name: face.name, character: face.character)
            }
            return
        }
        create = model.newAssistantFooter(for: grid)
        let entry = model.localEntry
        let gears = entry?.gears(for: grid.snapshot) ?? [:]
        let immediate = entry?.settings(for: grid.snapshot) ?? [:]
        let pickers = entry?.pickers(for: grid, lang: model.lang) ?? [:]
        let retry = model.windowRetry(for: grid)
        for (index, row) in grid.snapshot.rows.enumerated() {
            settings[row.id] = gears[index] ?? immediate[index]
            providers[row.id] = pickers[index] ?? entry?.provider(for: grid, lang: model.lang, index: index)
            if let retry, grid.snapshot.allows(.retry(row.id)) { retries[row.id] = { retry(.retry(row.id)) } }
        }
    }

    func enabled(_ value: ChatScreen) -> ChatScreen {
        var screen = value
        let target = screen.selected.target
        let first = target.profileID == "default"
        screen.allowsCreation = create != nil
        screen.allowsSettings = settings[target] != nil || (first && soloSettings != nil)
        screen.allowsProvider = providers[target] != nil || (first && solo)
        screen.allowsRetry = retries[target] != nil || first
        return screen
    }

    func perform(_ event: ChatEvent) {
        switch event {
        case .settings: model.settingsWanted = true
        case .newAssistant: create?()
        case .assistantSettings(let target), .delete(let target):
            if let open = settings[target] { open() }
            else if target.profileID == "default" { soloSettings?() }
        case .provider(let target):
            if let open = providers[target] { open() }
            else if solo, target.profileID == "default" { model.perform(.chooseRoute) }
        case .retry(let target):
            if target.profileID == "default" { model.perform(.retry) }
            else { retries[target]?() }
        case .perform(let action): model.perform(action)
        case .answer(let action): model.answer(action)
        case .input(_, .providers):
            model.settings.pane = .providers
            model.settingsWanted = true
        case .input(_, .reconnect): model.retryChatDisplay()
        case .input, .select, .column, .seen, .older: break
        }
    }
}

/// The named SwiftUI window is also used for the fixed-size setup and
/// leaving pages. Only the chat owns this saved frame.
private struct ChatWindowFrame: NSViewRepresentable {
    let chat: ChatModel
    func makeNSView(context: Context) -> Observer {
        let view = Observer(frame: .zero)
        view.chat = chat
        return view
    }
    func updateNSView(_ view: Observer, context: Context) {}

    final class Observer: NSView {
        weak var chat: ChatModel?
        private let name = "BrigliaChat"
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            chat?.window = window
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                if !window.styleMask.contains(.fullScreen), !window.setFrameUsingName(self.name) {
                    window.setContentSize(ChatWindowView.standard)
                    window.center()
                }
                center.addObserver(self, selector: #selector(self.closing(_:)), name: NSWindow.willCloseNotification, object: window)
                for note in [NSWindow.didMoveNotification, NSWindow.didEndLiveResizeNotification] {
                    center.addObserver(self, selector: #selector(self.saveFrame), name: note, object: window)
                }
            }
        }

        @objc private func closing(_ note: Notification) {
            chat?.endRecording()
            saveFrame()
        }

        @objc private func saveFrame() {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            window.saveFrame(usingName: name)
        }
    }
}
