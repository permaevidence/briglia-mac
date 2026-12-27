import Foundation
import HostKit

extension ChatModel {
    func restore(_ chat: Conversation) {
        let target = chat.member.assistant.id
        outbox.load(target) { [weak self, weak chat] saved in
            guard let self, let chat, self.chats[target] === chat else { return }
            self.objectWillChange.send()
            guard let saved else {
                chat.field = .unavailable
                chat.issue = Self.storageError
                return
            }
            chat.ready = true
            chat.pad = saved.pad
            chat.clip = saved.entries.first { $0.recording != nil && $0.order == 0 }
            chat.entries = saved.entries.filter { $0.id != chat.clip?.id }
            chat.slow = Set(saved.entries.map(\.id) + saved.pad.copying.map(\.id))
            if let state = chat.deferred {
                chat.deferred = nil
                self.receive(state, in: chat)
            }
        }
    }

    nonisolated static func storageError(_ l: L) -> String {
        l("Couldn’t save changes. Check the available disk space.", "Non ho potuto salvare le modifiche. Controlla lo spazio disponibile.")
    }

    func save(_ chat: Conversation, then: (@MainActor (Bool) -> Void)? = nil) {
        chat.draftSave?.cancel()
        chat.draftSave = nil
        guard chat.ready else { return }
        // A later edit may have overtaken the question or an earlier save.
        // Filter every snapshot, including saves triggered by a read mark.
        var pad = chat.pad
        for i in pad.drafts.indices where !pad.drafts[i].confirmed &&
            (pad.drafts[i].sensitive || CallbackPaste.looksLikeCallback(pad.drafts[i].text)) {
            pad.drafts[i].text = ""
        }
        pad.drafts.removeAll { $0.isEmpty && $0.returning == nil }
        chat.saveRevision += 1
        let revision = chat.saveRevision
        outbox.save(pad) { [weak self, weak chat] ok in
            guard let self, let chat else { return }
            if !ok, chat.saveRevision == revision {
                self.objectWillChange.send()
                chat.issue = Self.storageError
            }
            then?(ok)
        }
    }

    /// Every write reaches the disk itself. While someone types, one
    /// after each short pause is enough.
    func saveSoon(_ chat: Conversation) {
        chat.draftSave?.cancel()
        chat.draftSave = Task { [weak self, weak chat] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self, let chat else { return }
            self.save(chat)
        }
    }

    /// The app is ending. The last words typed are saved first.
    func flush() {
        endRecording()
        for chat in chats.values where chat.draftSave != nil { save(chat) }
        outbox.flush()
    }

    func markRead(_ chat: Conversation) {
        guard let epoch = chat.epoch else { return }
        chat.pad.readEpoch = epoch
        chat.pad.seen = chat.seen
        notifications?.clear(chat.member.assistant.id)
        save(chat)
    }

    func clearNotes() {
        for chat in chats.values {
            chat.notes = []
            chat.continuations = []
            chat.noteSession = UUID()
        }
    }

    func discardAll(_ chat: Conversation, keepReadMark: Bool = false) {
        discardRecording(chat)
        notifications?.clear(chat.member.assistant.id)
        chat.voicePresses = []
        chat.checkingVoice = nil
        chat.micIssue = nil
        chat.retry?.cancel()
        chat.retry = nil
        chat.outstanding = nil
        chat.copying = nil
        chat.preparingFiles = [:]
        chat.recovering = nil
        chat.prompt = nil
        chat.issue = nil
        chat.pad.drafts = []
        chat.pad.copying = []
        if !keepReadMark {
            chat.pad.seen = nil
            chat.pad.readEpoch = nil
            chat.seen = nil
            chat.beganReading = false
        }
        save(chat)
        for entry in chat.entries { remove(entry, chat) }
        chat.entries = []
        chat.acknowledged = []
        chat.slow = []
    }

    func reconcile(_ chat: Conversation, _ epochs: ChatState.Epochs) {
        let valid = epochs.first...epochs.last
        chat.checkingVoice = nil
        if let clip = chat.clip, !valid.contains(clip.epoch) { discardRecording(chat) }
        let before = chat.pad
        chat.preparingFiles = chat.preparingFiles.filter { valid.contains($0.value) }
        chat.pad.drafts.removeAll { !valid.contains($0.epoch) }
        chat.pad.copying.removeAll { !valid.contains($0.epoch) }
        if !chat.pad.copying.contains(where: { $0.id == chat.copying }) { chat.copying = nil }
        if let read = chat.pad.readEpoch {
            if valid.contains(read) {
                chat.seen = chat.pad.seen
                chat.beganReading = true
            } else {
                chat.pad.readEpoch = nil
                chat.pad.seen = nil
                chat.seen = nil
                chat.beganReading = false
            }
        }
        if before != chat.pad { save(chat) }
        for entry in chat.entries where !valid.contains(entry.epoch) {
            remove(entry, chat)
            chat.voicePresses.remove(entry.id)
            chat.slow.remove(entry.id)
        }
        if let head = chat.entries.first, !valid.contains(head.epoch) {
            chat.retry?.cancel()
            chat.retry = nil
            chat.outstanding = nil
            chat.recovering = nil
        }
        chat.entries.removeAll { !valid.contains($0.epoch) }
        if before.drafts.first?.id != chat.input?.id { chat.prompt = nil }
        if chat.input?.sensitive == true, chat.input?.confirmed != true, chat.input?.text.isEmpty == false {
            chat.prompt = .signin
        }
        preparePreviews(chat)
    }

    func remove(_ entry: ChatOutbox.Entry, _ chat: Conversation) {
        outbox.discard(entry) { [weak self, weak chat] ok in
            guard let self, let chat, !ok else { return }
            self.objectWillChange.send()
            chat.issue = Self.storageError
        }
    }

    func enqueue(_ chat: Conversation, _ draft: ChatOutbox.Draft) {
        guard outbox.fits(draft) else {
            chat.prompt = nil
            chat.issue = { ChatOutbox.Problem.tooLong.label($0) }
            return
        }
        var next = draft
        next.order = max(chat.entries.last?.order ?? 0, chat.pad.copying.last?.order ?? 0) + 1
        next.date = Date()
        chat.pad.copying.append(next)
        chat.input = nil
        chat.prompt = nil
        chat.issue = nil
        chat.notes = []
        chat.continuations = []
        let id = next.id
        Task { [weak self, weak chat] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, let chat, chat.entries.contains(where: { $0.id == id }) ||
                    chat.pad.copying.contains(where: { $0.id == id }) else { return }
            self.objectWillChange.send()
            chat.slow.insert(id)
        }
        startCopy(chat)
        if chat.copying != next.id { save(chat) }
    }

    private func startCopy(_ chat: Conversation) {
        guard chat.copying == nil, !chat.held, let draft = chat.pad.copying.first else { return }
        chat.copying = draft.id
        save(chat) { [weak self, weak chat] ok in
            guard let self, let chat, chat.copying == draft.id else { return }
            guard ok else { return self.copied(.failure(.save), draft, chat) }
            self.outbox.store(draft) { [weak self, weak chat] result in
                guard let self, let chat else { return }
                guard chat.copying == draft.id else {
                    if case .success(let entry) = result { self.remove(entry, chat) }
                    return
                }
                self.copied(result, draft, chat)
            }
        }
    }

    private func copied(_ result: Result<ChatOutbox.Entry, ChatOutbox.Problem>, _ draft: ChatOutbox.Draft,
                        _ chat: Conversation) {
        objectWillChange.send()
        chat.copying = nil
        chat.pad.copying.removeFirst()
        switch result {
        case .success(let entry):
            chat.entries.append(entry)
            chat.entries.sort { $0.order < $1.order }
            save(chat)
            startCopy(chat)
            pump(chat)
        case .failure(let problem):
            // Later presses cannot pass a failed first copy. Bring them
            // back as separate drafts ahead of whatever is being typed.
            for item in [draft] + chat.pad.copying { chat.slow.remove(item.id) }
            chat.pad.drafts.insert(contentsOf: [draft] + chat.pad.copying, at: 0)
            chat.pad.copying = []
            chat.prompt = nil
            chat.issue = { problem.label($0) }
            save(chat)
            pump(chat)
        }
    }

    func pump(_ chat: Conversation) {
        guard hasRoster, chat.ready, !chat.held, chat.field == .write, chat.connected, let session = chat.session,
              let epochs = chat.epochs, !epochs.isUnsettled else { return }
        startCopy(chat)
        guard chat.retry == nil, chat.outstanding == nil, chat.recovering == nil,
              let head = chat.entries.first, (epochs.first...epochs.last).contains(head.epoch) else { return }
        guard head.refusal == nil, (chat.pad.copying.first?.order ?? Int.max) > head.order else { return }
        if head.needsText { return transcribe(head, chat, session) }
        let token = UUID().uuidString
        chat.outstanding = token
        session.submit(head) { [weak self, weak chat] result in
            guard let self, let chat, chat.outstanding == token else { return }
            self.objectWillChange.send()
            chat.outstanding = nil
            // Discard can arrive during an automatic repeat. Wait for
            // that request to settle before starting the next one.
            guard chat.entries.first?.id == head.id else { return self.pump(chat) }
            self.answer(result, chat)
        }
    }

    private func answer(_ result: ChatSubmission, _ chat: Conversation) {
        var entry = chat.entries[0]
        switch result {
        case .stored(let queued, let notice):
            // Until the event is laid out, keep the same row and id. The
            // durable message and its attachments now belong to the CLI.
            if chat.page?.index[entry.id] == nil {
                var row = row(entry)
                row.queued = queued
                row.files = row.files.map { .init(name: $0.name) }
                chat.acknowledged.append(row)
            }
            if let notice, !notice.isEmpty { chat.notes.append { _ in notice } }
            finish(entry, chat)
            return
        case .replaced:
            chat.connected = false
            chat.hide()
            chat.field = .waiting
            discardAll(chat)
            return
        case .unsettled:
            chat.held = true
            chat.connected = false
            chat.hide()
            chat.field = .unavailable
            return
        case .signin:
            chat.entries[0].refusal = "signin"
            recover(entry, chat, signin: true)
            return
        case .refused(let code, let file):
            entry.refusal = code
            if code == "file", let file, entry.files.indices.contains(file) { entry.file = file }
        case .unanswered, .retry:
            entry.reason = nil
            if case .retry(let uncertain, let reason) = result {
                if uncertain { entry.uncertain = true }
                entry.reason = reason
            }
            let delay = [1, 5, 15, 60][min(3, entry.failures)]
            entry.failures += 1
            chat.retry = Task { [weak self, weak chat] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, let chat, chat.entries.first?.id == entry.id else { return }
                chat.retry = nil
                self.pump(chat)
            }
        }
        chat.entries[0] = entry
        outbox.revise(entry) { [weak self, weak chat] ok in
            guard let self, let chat, !ok else { return }
            self.objectWillChange.send()
            chat.issue = Self.storageError
        }
    }

    private func finish(_ entry: ChatOutbox.Entry, _ chat: Conversation) {
        if entry.id == chat.entries.first?.id {
            chat.retry?.cancel()
            chat.retry = nil
        }
        chat.entries.removeAll { $0.id == entry.id }
        chat.slow.remove(entry.id)
        chat.voicePresses.remove(entry.id)
        remove(entry, chat)
        pump(chat)
    }

    func outgoing(_ id: String, _ action: ChatRow.Action, _ chat: Conversation) {
        guard chat.recovering == nil, let entry = chat.entries.first(where: { $0.id == id }),
              delivery(entry, chat)?.actions.contains(action) == true else { return }
        switch action {
        case .transcribe:
            chat.voicePresses.insert(entry.id)
            pump(chat)
        case .retry:
            chat.retry?.cancel()
            chat.retry = nil
            pump(chat)
        case .discard:
            let transcribing = entry.needsText && chat.entries.first?.id == entry.id && chat.outstanding != nil
            finish(entry, chat)
            if transcribing { chat.session?.dropTranscription() }
        case .edit, .removeFile:
            recover(entry, chat, skipping: action == .removeFile ? entry.file : nil, signin: entry.refusal == "signin")
        }
    }

    private func recover(_ entry: ChatOutbox.Entry, _ chat: Conversation, skipping: Int? = nil, signin: Bool = false) {
        guard chat.recovering == nil else { return }
        chat.recovering = entry.id
        outbox.recover(entry, skipping: skipping, signin: signin) { [weak self, weak chat] result in
            guard let self, let chat, chat.recovering == entry.id else { return }
            self.objectWillChange.send()
            guard var draft = result else {
                chat.recovering = nil
                chat.issue = Self.storageError
                return
            }
            draft.sensitive = signin
            if signin { draft.confirmed = false }
            chat.pad.drafts.insert(draft, at: 0)
            chat.prompt = signin ? .signin : nil
            self.preparePreviews(chat)
            self.save(chat) { [weak self, weak chat] ok in
                guard let self, let chat, chat.recovering == entry.id else { return }
                self.objectWillChange.send()
                chat.recovering = nil
                if ok || signin { self.finish(entry, chat) }
                else if chat.input == draft { chat.input = nil }
            }
        }
    }

    private func row(_ entry: ChatOutbox.Entry) -> ChatRow {
        ChatRow(id: entry.id, sender: .user, text: entry.text, date: entry.date,
                files: entry.files.map { .init(name: $0.lastPathComponent, url: $0) }, voice: entry.recording != nil)
    }

    private func delivery(_ entry: ChatOutbox.Entry, _ chat: Conversation) -> ChatRow.Delivery? {
        if chat.field == .off { return .waiting }
        if entry.needsText {
            if chat.entries.first?.id == entry.id, chat.outstanding != nil { return .transcribing }
            if chat.voicePresses.contains(entry.id) { return .behind }
            return .transcriptionFailed(charged: entry.charged != false)
        }
        if entry.refusal != nil {
            if let i = entry.file, entry.files.indices.contains(i) { return .refused(file: entry.files[i].lastPathComponent) }
            return .refused(file: nil)
        }
        if entry.failures >= 3 { return .retry(uncertain: entry.uncertain, reason: entry.reason) }
        if let head = chat.entries.first, head.id != entry.id, head.needsText || head.refusal != nil || head.failures >= 3 { return .behind }
        return chat.slow.contains(entry.id) ? .sending : nil
    }

    func present(_ chat: Conversation, in screen: inout ChatScreen, l: L) {
        if chat.held {
            screen.held = chat.entries.count + chat.pad.copying.count + chat.pad.drafts.count + (chat.clip == nil ? 0 : 1)
            return
        }
        if !chat.ready { screen.issue = chat.issue?(l); return }
        if screen.field == .write {
            screen.micIssue = chat.micIssue
            if let clip = chat.clip {
                screen.recording = .init(id: clip.id, seconds: clip.duration ?? 0, active: recording == clip.id)
            }
            screen.draft = chat.input?.text ?? ""
            screen.files = (chat.input?.files ?? []).map { .init(id: $0.id, name: $0.name, thumbnail: $0.thumbnail) }
            screen.savedDraft = chat.pad.drafts.count > 1
            screen.preparingFiles = !chat.preparingFiles.isEmpty
            screen.prompt = chat.prompt
            screen.issue = chat.issue?(l)
            if let slow = chat.checking, chat.preparingFiles[slow] != nil, screen.issue == nil {
                screen.issue = l("Checking files…", "Controllo i file…")
            }
        }
        guard screen.page != nil else {
            // When a stop elsewhere concealed the conversation, still
            // offer deletion without redisplaying any of its content.
            if chat.epoch != nil, screen.field == .off {
                screen.rows = chat.entries.map {
                    ChatRow(id: $0.id, sender: .user, text: "", date: $0.date, delivery: .waiting)
                }
            }
            return
        }
        let notes = chat.notes.map { $0(l) } + chat.continuations
        if !notes.isEmpty { screen.note = notes.joined(separator: "\n") }
        for item in chat.acknowledged where screen.page?.index[item.id] == nil { screen.rows.append(item) }
        let start = screen.rows.count
        for entry in chat.entries where screen.page?.index[entry.id] == nil && (entry.refusal != "signin" || chat.recovering == nil) {
            var item = row(entry)
            item.delivery = delivery(entry, chat)
            screen.rows.append(item)
        }
        // A press of Send shows at once, also while its files are copied.
        for draft in chat.pad.copying {
            screen.rows.append(ChatRow(id: draft.id, sender: .user, text: draft.text, date: draft.date,
                                       files: draft.files.map { .init(name: $0.name) },
                                       delivery: chat.slow.contains(draft.id) ? .sending : nil))
        }
        if !chat.pad.copying.isEmpty, chat.entries.contains(where: { $0.recording != nil }) {
            let orders = Dictionary(uniqueKeysWithValues: chat.entries.map { ($0.id, $0.order) } + chat.pad.copying.map { ($0.id, $0.order) })
            screen.rows[start...].sort { (orders[$0.id] ?? 0) < (orders[$1.id] ?? 0) }
        }
    }
}
