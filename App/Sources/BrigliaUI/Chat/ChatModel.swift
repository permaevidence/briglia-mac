import AppKit
import Combine
import Foundation
import HostKit

@MainActor
final class ChatModel: ObservableObject {
    struct Member {
        var assistant: ChatScreen.Assistant
        let ai: String
        let endpoint: ChatEndpoint?
    }

    @MainActor final class Conversation {
        var member: Member
        var session: ChatSession?
        var endpoint: ChatEndpoint?
        var grace: Task<Void, Never>?
        var page: ChatPage?
        var preparing: ChatPage.Version?
        var field = ChatScreen.Field.waiting
        var work: ChatScreen.Work?
        var failure: ChatEvent.Input?
        var epoch: Int?
        var first: Int?
        var pad: ChatOutbox.Pad
        var clip: ChatOutbox.Entry?
        var micIssue: ChatScreen.MicIssue?
        var voicePresses: Set<String> = []
        var checkingVoice: String?
        var announced: Set<String> = []
        var entries: [ChatOutbox.Entry] = []
        var ready = false
        var deferred: ChatState?
        var epochs: ChatState.Epochs?
        var commands: [String] = []
        var greeting: UUID?
        var prompt: ChatScreen.Prompt?
        var issue: ((L) -> String)?
        var notes: [(L) -> String] = []
        var continuations: [String] = []
        /// The "Show more" that was pressed, until its part is here.
        var more: (left: Int, state: ChatRow.More)?
        var noteSession = UUID()
        var preparingFiles: [UUID: Int] = [:]
        var copying: String?
        var outstanding: String?
        var retry: Task<Void, Never>?
        var slow: Set<String> = []
        var acknowledged: [ChatRow] = []
        var held = false
        var recovering: String?
        var saveRevision = 0
        var draftSave: Task<Void, Never>?
        var checking: UUID?
        var input: ChatOutbox.Draft? {
            get { pad.drafts.first }
            set {
                if !pad.drafts.isEmpty { pad.drafts.removeFirst() }
                if let newValue, !newValue.isEmpty { pad.drafts.insert(newValue, at: 0) }
            }
        }
        var beganReading = false
        var seen: String?
        var unread = ChatScreen.Assistant.Unread.none
        var dimWhenOff = false
        var connected = false

        init(_ member: Member) {
            self.member = member
            pad = ChatOutbox.Pad(member.assistant.id)
        }

        var id: ChatScreen.ID { .init(target: member.assistant.id, epoch: epoch ?? -1) }

        func hide() {
            preparing = nil
            page = nil
            work = nil
            failure = nil
            unread = .none
        }

        func disconnect() {
            deferred = nil
            outstanding = nil
            if let session, !session.stopKeeping(first) { hide() }
            session = nil
            endpoint = nil
            connected = false
            preparing = nil
        }

        func cancelGrace() {
            grace?.cancel()
            grace = nil
        }
    }

    let objectWillChange = ObservableObjectPublisher()
    /// Everything that happened here, except the roster that comes every
    /// second. The window is drawn again when this moves, even if it then
    /// shows the same as before: a sent text has to leave the editor.
    private(set) var changes = 0
    private var counting: AnyCancellable?
    private var root: String?
    private var order: [AssistantTarget] = []
    private(set) var hasRoster = false
    private var retained: [AssistantTarget] = []
    private(set) var chats: [AssistantTarget: Conversation] = [:]
    private var selected: AssistantTarget?
    /// Made just now, and not in the list yet.
    private var expected: (profile: String, generation: String)?
    private var identityGrace: Task<Void, Never>?
    private var identityOverdue = false
    private var column: Bool?
    private let defaults: UserDefaults?
    private static let preference = "chat.selection"
    private static let columnPreference = "chat.column"

    var language = Lang.en
    let outbox: ChatOutbox
    var recorder: ChatRecorder = Microphone()
    var checkVoice: (@escaping @MainActor (Bool?) -> Void) -> Void = { $0(nil) }
    var voiceKnown = false
    var recording: String?
    let sound = ChatSound()
    var pendingMic: UUID?
    var meter: Task<Void, Never>?
    var notifications: ChatNotifications? {
        didSet { notifications?.clicked = { [weak self] in self?.open($0) } }
    }
    var isFront: @MainActor (NSWindow?) -> Bool = { NSApp.isActive && $0?.isKeyWindow == true && $0?.isVisible == true }
    func front(_ target: AssistantTarget) -> Bool { target == selected && isFront(window) }
    weak var window: NSWindow?
    var openWindow: (() -> Void)?

    init(defaults: UserDefaults? = nil, outbox: ChatOutbox? = nil) {
        self.defaults = defaults
        column = defaults?.object(forKey: Self.columnPreference) as? Bool
        self.outbox = outbox ?? ChatOutbox(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("Chat-" + UUID().uuidString, isDirectory: true))
        counting = objectWillChange.sink { [weak self] in self?.changes += 1 }
    }

    func turningOff(_ requested: Bool) {
        if requested { endRecording() }
        for chat in chats.values where chat.field != .off { chat.dimWhenOff = requested }
    }

    func invalidate(root: String, generation: String?, gone: (AssistantTarget) -> Bool) {
        defer { self.root = root }
        if self.root != root || (generation != nil && generation != order.first?.installationID) {
            if !order.isEmpty { update([]) }
        } else if order.contains(where: gone) {
            update(order.filter { !gone($0) }.compactMap { chats[$0]?.member })
        }
    }

    /// The starter can already see a new process before we have its
    /// directory. A dimmed conversation must disappear at that point.
    func runningAgain(_ runs: (AssistantTarget) -> Bool) {
        for (target, chat) in chats where chat.field == .off && runs(target) {
            objectWillChange.send()
            chat.hide()
            chat.field = .waiting
            chat.dimWhenOff = false
            waitForConnection(chat)
        }
    }

    func off() {
        update(order.compactMap { target in
            guard var row = chats[target]?.member.assistant else { return nil }
            row.state = .off
            return Member(assistant: row, ai: chats[target]?.member.ai ?? "", endpoint: nil)
        })
    }

    func awaitingIdentity(_ running: Bool) {
        guard running, order.isEmpty else {
            identityGrace?.cancel()
            identityGrace = nil
            identityOverdue = false
            return
        }
        guard identityGrace == nil else { return }
        identityGrace = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.objectWillChange.send()
            self?.identityOverdue = true
        }
    }

    /// `confirmed`: a running Briglia vouches for the list. Only then may what was written for an assistant that's
    /// missing from it be deleted.
    func update(_ roster: [Member]?, confirmed: Bool = true) {
        let resume = !hasRoster
        hasRoster = roster?.isEmpty == false
        guard let roster, !roster.isEmpty || !order.isEmpty else { return }
        defer {
            if resume { for chat in chats.values { pump(chat) } }
        }
        let before = changes
        objectWillChange.send()
        changes = before
        awaitingIdentity(false)
        order = roster.map { $0.assistant.id }
        for target in chats.keys where !order.contains(target) {
            if let chat = chats[target] { endRecording(chat) }
            let removed = chats.removeValue(forKey: target)
            if let removed {
                if !roster.isEmpty, confirmed { discardAll(removed) }
                else if removed.draftSave != nil { save(removed) }
            }
            removed?.cancelGrace()
            removed?.disconnect()
        }
        if confirmed, retained != order, !order.isEmpty {
            retained = order
            outbox.retain(Set(order))
        }
        if selected == nil, let saved = defaults?.stringArray(forKey: Self.preference) {
            selected = order.first { [$0.profileID, $0.generation] == saved }
        }
        if let selected, !order.contains(selected) {
            self.selected = order.first
            remember()
        }
        if selected == nil { selected = order.first }
        showExpected()
        for member in roster {
            let target = member.assistant.id
            let chat: Conversation
            if let current = chats[target] {
                chat = current
            } else {
                chat = Conversation(member)
                chats[target] = chat
                restore(chat)
            }
            if member.endpoint == nil {
                let state = member.assistant.state
                if state == .unavailable, chat.member.assistant.state != .starting,
                   chat.session != nil || chat.field == .off || chat.field == .failed { continue }
                // It says so. What is on the screen stays until the new process answers.
                if state == .starting, chat.session != nil || chat.field == .off {
                    chat.member.assistant.state = state
                    continue
                }
            }
            chat.member = member
            switch member.assistant.state {
            case .off, .failed:
                endRecording(chat)
                chat.cancelGrace()
                chat.disconnect()
                let off = member.assistant.state == .off
                if !off || !chat.dimWhenOff { chat.hide() }
                chat.work = nil
                chat.failure = nil
                chat.field = off ? .off : .failed
            case .unavailable, .starting, .ready, .working:
                if chat.field == .off || chat.field == .failed {
                    chat.hide()
                    chat.dimWhenOff = false
                    chat.field = .waiting
                }
                guard let endpoint = member.endpoint else {
                    if chat.session == nil { waitForConnection(chat) }
                    continue
                }
                guard chat.endpoint != endpoint else { continue }
                chat.disconnect()
                waitForConnection(chat)
                chat.endpoint = endpoint
                chat.session = ChatSession(target: target, socket: endpoint.socket, verifyPeer: endpoint.verifyPeer) {
                    [weak self, weak chat] state in
                    guard let self, let chat else { return }
                    self.receive(state, in: chat)
                }
            }
        }
    }

    /// After the page for a new assistant: its conversation, as soon as it is
    /// in the list. Whoever has chosen or written meanwhile stays there.
    func show(_ profile: String, _ generation: String) {
        expected = (profile, generation)
        objectWillChange.send()
        showExpected()
    }

    private func showExpected() {
        guard let new = expected, let target = order.first(where: {
            $0.profileID == new.profile && $0.generation.lowercased() == new.generation.lowercased()
        }) else { return }
        expected = nil
        selected = target
        remember()
    }

    private func remember() {
        guard let selected else { return }
        defaults?.set([selected.profileID, selected.generation], forKey: Self.preference)
    }

    private func waitForConnection(_ chat: Conversation) {
        guard chat.grace == nil, chat.field != .unavailable else { return }
        chat.grace = Task { [weak self, weak chat] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, let chat, !chat.connected else { return }
            self.objectWillChange.send()
            chat.grace = nil
            self.endRecording(chat)
            chat.field = .unavailable
            chat.work = nil
        }
    }

    func receive(_ state: ChatState, in chat: Conversation) {
        guard chat.ready else {
            var pending = state
            if let old = chat.deferred, old.greeting == state.greeting {
                pending.announcements.insert(contentsOf: old.announcements, at: 0)
            }
            chat.deferred = pending
            return
        }
        chat.connected = state.link == .connected
        guard chat.connected, let epochs = state.epochs else {
            if state.concealed || (chat.first != nil && state.lastGreeting != nil && state.lastGreeting != chat.first) {
                objectWillChange.send()
                chat.cancelGrace()
                endRecording(chat)
                chat.hide()
                chat.field = state.link == .oldCLI ? .oldCLI : .unavailable
            } else {
                waitForConnection(chat)
            }
            return
        }

        chat.cancelGrace()
        chat.epochs = epochs
        chat.commands = state.commands
        chat.held = epochs.isUnsettled
        if epochs.isUnsettled {
            endRecording(chat)
            objectWillChange.send()
            chat.hide()
            chat.field = .unavailable
            return
        }
        if let old = chat.epoch, chat.first != epochs.first || !(epochs.first...epochs.last).contains(old) {
            objectWillChange.send()
            chat.hide()
            chat.prompt = nil
            chat.issue = nil
            chat.notes = []
            chat.continuations = []
            chat.more = nil
            chat.acknowledged = []
            chat.announced = []
            chat.seen = nil
            chat.beganReading = false
            chat.field = .waiting
        }
        if chat.greeting != state.greeting {
            objectWillChange.send()
            chat.greeting = state.greeting
            reconcile(chat, epochs)
        }
        chat.first = epochs.first
        chat.epoch = epochs.last
        announce(state, chat)
        if state.privacy {
            endRecording(chat)
            if chat.field != .privacy { notifications?.clear(chat.member.assistant.id) }
            objectWillChange.send()
            chat.hide()
            chat.field = .privacy
            return
        }
        pump(chat)
        let work = state.turnActive ? ChatScreen.Work(since: state.turnStarted, now: chat.work?.now ?? Date()) : nil
        if chat.page == nil {
            chat.work = work
        } else if chat.work != work || chat.field != .write {
            objectWillChange.send()
            chat.work = work
            chat.field = .write
            chat.failure = nil
        }
        let version = ChatPage.Version(state)
        if chat.page?.version == version {
            chat.preparing = nil
            return
        }
        guard chat.preparing != version else { return }
        chat.preparing = version
        let previous = chat.page
        Task { [weak self, weak chat] in
            let page = await Task.detached(priority: .userInitiated) { ChatPage(state, previous: previous) }.value
            guard let self, let chat, chat.preparing == version else { return }
            self.objectWillChange.send()
            chat.preparing = nil
            if chat.connected && chat.page == nil {
                chat.field = .write
                chat.failure = nil
            }
            chat.page = page
            chat.acknowledged.removeAll { page.index[$0.id] != nil }
            chat.continuations.removeAll { page.parts.contains($0) }
            if let more = chat.more, page.open.flatMap({ page.rows[$0].left }) != more.left { chat.more = nil }
            self.pump(chat)
            if !chat.beganReading {
                chat.beganReading = page.greetingLastID != nil || page.version.cursor == nil
                chat.seen = page.greetingLastID
                if chat.beganReading { self.markRead(chat) }
            }
            if let written = page.lastUser, chat.seen != written,
               (page.index[written] ?? -1) > (chat.seen.flatMap { page.index[$0] } ?? -1) {
                chat.beganReading = true
                chat.seen = written
                self.markRead(chat)
            }
            chat.unread = page.unread(after: chat.seen)
        }
    }

    func screen(face: MainFace, question: Question?, lang: Lang, updating: Bool = false,
                legacy: Bool = false, failed: Bool = false) -> ChatScreen {
        language = lang
        let l = L(lang)
        let active = selected.flatMap { chats[$0] }
        var assistants = order.compactMap { target -> ChatScreen.Assistant? in
            guard let chat = chats[target] else { return nil }
            var row = chat.member.assistant
            row.hidden = chat.field == .privacy
            row.unread = chat.unread
            row.recording = recording != nil && chat.clip?.id == recording
            if chat.page != nil && chat.work != nil { row.state = .working }
            if let page = chat.page, let last = page.last {
                row.preview = page.preview(l)
                row.time = Self.time(last.date, l)
            }
            return row
        }
        // A management or cold Off screen can precede the first checked
        // identity. This placeholder never enters the session dictionary.
        let placeholder = AssistantTarget(installationID: "", profileID: "default", generation: "")
        if assistants.isEmpty {
            assistants = [.init(id: placeholder, name: face.name, character: face.character,
                                state: face.press == .start ? .off : failed ? .failed : .unavailable)]
        }
        let id = active?.id ?? .init(target: placeholder, epoch: -1)
        var ai = active?.member.ai ?? ""
        if ai.isEmpty { ai = id.target.profileID == "default" ? face.provider : l("Provider", "Fornitore") }
        var result = ChatScreen(assistants: assistants, selected: id, ai: ai, notice: ChatNotice(face, question: question))
        result.showsColumn = column ?? (assistants.count > 1)
        result.field = active?.field ?? (face.press == .start ? .off : legacy ? .oldCLI : identityOverdue ? .unavailable : .waiting)
        if failed, id.target.profileID == "default", result.field == .unavailable || result.field == .waiting {
            result.field = .failed
        }
        // Neither is a fault, and trying again would change nothing.
        if result.field == .unavailable, updating || active?.member.assistant.state == .starting { result.field = .waiting }
        // The notice above speaks of the update that brings the chat, with its Cancel.
        if result.field == .oldCLI, updating || face.update?.canBeCancelled == true { result.field = .waiting }
        result.page = active?.page
        result.rows = active?.page?.rows ?? []
        if result.page != nil { result.work = active?.work }
        if let active {
            result.more = !active.commands.contains("/continue") ? nil : active.more?.state
                ?? (active.connected && active.work == nil && result.field == .write ? .ready : .busy)
        }
        if let active { present(active, in: &result, l: L(lang, name: active.member.assistant.name)) }
        if let failure = active?.failure {
            result.failure = failure == .stop
                ? l("Couldn’t confirm that work stopped.", "Non ho potuto confermare l’interruzione del lavoro.")
                : l("Couldn’t show the conversation.", "Non ho potuto mostrare la conversazione.")
        }
        return result
    }

    private static func time(_ date: Date, _ l: L) -> String {
        let style = Date.FormatStyle(locale: Locale(identifier: l("en_US", "it_IT")))
        if Calendar.current.isDateInToday(date) { return date.formatted(style.hour().minute()) }
        if Calendar.current.isDateInYesterday(date) { return l("Yesterday", "Ieri") }
        return date.formatted(style.day().month(.twoDigits))
    }

    func handle(_ event: ChatEvent, management: (ChatEvent) -> Void) {
        switch event {
        case .select(let target):
            guard chats[target] != nil else { return }
            objectWillChange.send()
            expected = nil
            selected = target
            remember()
        case .column(let shown):
            objectWillChange.send()
            column = shown
            defaults?.set(shown, forKey: Self.columnPreference)
        case .seen(let id, let last):
            guard selected == id.target, let chat = chats[id.target], chat.id == id,
                  chat.page?.last?.id == last, chat.seen != last else { return }
            if chat.unread != .none { objectWillChange.send() }
            chat.beganReading = true
            chat.seen = last
            markRead(chat)
            chat.unread = .none
        case .older(let id):
            guard let chat = chats[id.target], chat.id == id, chat.field == .write else { return }
            chat.session?.older()
        case .input(let id, let input):
            expected = nil
            if input == .reconnect, order.isEmpty, id.target.generation.isEmpty {
                management(event)
                return
            }
            if let chat = chats[id.target], chat.id != id {
                guard let epochs = chat.epochs, (epochs.first...epochs.last).contains(id.epoch) else { return }
                switch input {
                case .attach, .picture, .dropFailed, .edit, .send: compose(input, id, chat, management)
                case .sendRecording(let key) where chat.clip?.id == key: sendRecording(chat)
                case .discardRecording(let key) where chat.clip?.id == key: discardRecording(chat)
                default: break
                }
                return
            }
            guard let chat = chats[id.target], chat.id == id else { return }
            switch input {
            case .reconnect:
                if !chat.ready { restore(chat) }
                else if let session = chat.session { session.retryConnection() }
                else { management(event) }
            case .stop, .show:
                guard input == .show ? chat.field == .privacy : chat.field == .write && chat.work != nil else { return }
                request(input, chat, id)
            case .microphone: beginRecording(chat, id)
            case .discardRecording(let key), .sendRecording(let key):
                guard chat.clip?.id == key else { return }
                if input == .discardRecording(key) { discardRecording(chat) }
                else { sendRecording(chat) }
            case .providers where chat.micIssue == .provider:
                objectWillChange.send()
                chat.micIssue = nil
                management(event)
            default:
                compose(input, id, chat, management)
            }
        case .provider(let target), .assistantSettings(let target), .retry(let target), .delete(let target):
            guard chats[target] != nil || (order.isEmpty && target.generation.isEmpty) else { return }
            management(event)
        case .newAssistant, .settings, .perform, .answer:
            management(event)
        }
    }

    private func request(_ input: ChatEvent.Input, _ chat: Conversation, _ id: ChatScreen.ID) {
        guard chat.connected, let endpoint = chat.endpoint else {
            objectWillChange.send()
            chat.failure = input
            return
        }
        let show = input == .show
        Task { [weak self, weak chat] in
            let ok = await Task.detached(priority: .userInitiated) { endpoint.request(show: show) }.value
            guard let self, let chat, chat.id == id, chat.endpoint == endpoint,
                  !show || chat.field == .privacy else { return }
            self.objectWillChange.send()
            chat.failure = ok ? nil : input
        }
    }
}
