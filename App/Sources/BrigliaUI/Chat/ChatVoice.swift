import Darwin
import Foundation
import HostKit

/// Time and level while recording. Ten times a second, so only the bar that shows them looks at it, not the whole window.
@MainActor
final class ChatSound: ObservableObject {
    @Published private(set) var seconds = 0
    /// The last moments, oldest first. The bar shows as many as fit.
    @Published private(set) var levels: [Double] = []

    func begin() {
        seconds = 0
        levels = []
    }

    func show(_ seconds: Int, _ level: Double) {
        if self.seconds != seconds { self.seconds = seconds }
        levels.append(level)
        if levels.count > 400 { levels.removeFirst(200) }
    }
}

extension ChatModel {
    func beginRecording(_ chat: Conversation, _ id: ChatScreen.ID) {
        guard hasRoster, chat.field == .write, chat.connected, chat.clip == nil, !chat.held else { return }
        objectWillChange.send()
        guard recording == nil, pendingMic == nil else {
            if chat.micIssue != .checking { chat.micIssue = .busy }
            return
        }
        let ticket = UUID()
        pendingMic = ticket
        chat.micIssue = .checking
        // Reading the providers takes about a second. Once there was one, speaking doesn't wait for that any more.
        if voiceKnown {
            checkVoice { [weak self] available in if available == false { self?.voiceKnown = false } }
            return openMicrophone(chat, id, ticket)
        }
        checkVoice { [weak self, weak chat] available in
            guard let self, let chat, self.pendingMic == ticket else { return }
            self.objectWillChange.send()
            guard available == true else {
                self.pendingMic = nil
                chat.micIssue = available == false ? .provider : .unavailable
                return
            }
            self.voiceKnown = true
            self.openMicrophone(chat, id, ticket)
        }
    }

    private func openMicrophone(_ chat: Conversation, _ id: ChatScreen.ID, _ ticket: UUID) {
        recorder.permission { [weak self, weak chat] granted in
            guard let self, let chat, self.pendingMic == ticket else { return }
            self.objectWillChange.send()
            self.pendingMic = nil
            chat.micIssue = nil
            guard granted else { chat.micIssue = .refused; return }
            guard self.hasRoster, self.chats[id.target] === chat, chat.connected, chat.field == .write,
                  let epochs = chat.epochs, !chat.held, (epochs.first...epochs.last).contains(id.epoch) else { return }
            do {
                let entry = try self.outbox.beginRecording(target: id.target, epoch: id.epoch)
                chat.clip = entry
                guard let file = entry.recording else { throw ChatOutbox.Problem.save }
                try self.recorder.start(file) { [weak self] in
                    guard let self, self.recording == entry.id else { return }
                    self.endRecording()
                }
                self.recording = entry.id
                self.sound.begin()
                self.meter = Task { [weak self, weak chat] in
                    while true {
                        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                        guard let self, let chat, self.recording == entry.id else { return }
                        self.sample(chat, file: file)
                    }
                }
            } catch {
                self.discardRecording(chat)
                chat.micIssue = .unavailable
            }
        }
    }

    private func sample(_ chat: Conversation, file: URL) {
        let reading = recorder.sample()
        let seconds = max(chat.clip?.duration ?? 0, reading.seconds)
        chat.clip?.duration = seconds
        sound.show(seconds, reading.level)
        // Leave room for the packet table written when the M4A is closed.
        var info = stat()
        if !reading.running || stat(file.path, &info) != 0 ||
            info.st_size + Int64(seconds * 180 + 65536) >= 50 * 1024 * 1024 {
            endRecording(chat)
        }
    }

    func endRecording(_ only: Conversation? = nil) {
        for chat in chats.values where only == nil || only === chat {
            if chat.micIssue == .checking {
                pendingMic = nil
                chat.micIssue = nil
                objectWillChange.send()
            }
            guard let recording, chat.clip?.id == recording else { continue }
            objectWillChange.send()
            self.recording = nil
            meter?.cancel()
            meter = nil
            recorder.stop()
            for other in chats.values where other.micIssue == .busy { other.micIssue = nil }
            if let clip = chat.clip { outbox.revise(clip) { _ in } }
        }
    }

    func discardRecording(_ chat: Conversation) {
        endRecording(chat)
        guard let clip = chat.clip else { return }
        objectWillChange.send()
        chat.clip = nil
        remove(clip, chat)
    }

    func sendRecording(_ chat: Conversation) {
        guard chat.field == .write, !chat.held else { return }
        endRecording(chat)
        guard var entry = chat.clip else { return }
        objectWillChange.send()
        chat.clip = nil
        entry.order = max(chat.entries.last?.order ?? 0, chat.pad.copying.last?.order ?? 0) + 1
        entry.charged = false
        guard outbox.commitRecording(entry) else {
            entry.order = 0
            chat.clip = entry
            chat.issue = Self.storageError
            return
        }
        chat.entries.append(entry)
        chat.voicePresses.insert(entry.id)
        pump(chat)
    }

    /// The permission to make one provider request lives only in memory.
    /// On disk the entry already warns of a possible charge before the socket write.
    func transcribe(_ entry: ChatOutbox.Entry, _ chat: Conversation, _ session: ChatSession) {
        let pressed = chat.voicePresses.remove(entry.id) != nil
        guard pressed || chat.checkingVoice != entry.id else { return }
        chat.checkingVoice = entry.id
        let token = UUID().uuidString
        chat.outstanding = token
        outbox.transcript(entry) { [weak self, weak chat, weak session] text in
            guard let self, let chat, self.awaits(entry, chat, token) else { return }
            if let text { return self.finishVoice(.text(text), entry, chat, token) }
            guard pressed, let session, chat.session === session else {
                chat.outstanding = nil
                self.objectWillChange.send()
                return
            }
            var marked = entry
            marked.charged = true
            let started = marked
            self.outbox.revise(started) { [weak self, weak chat, weak session] ok in
                guard let self, let chat, self.awaits(entry, chat, token) else { return }
                guard ok, let session, chat.session === session, self.hasRoster, chat.connected, chat.field == .write else {
                    if !ok { chat.issue = Self.storageError }
                    return self.finishVoice(.refused("unavailable", charged: false), entry, chat, token)
                }
                chat.entries[0] = started
                session.transcribe(started) { [weak self, weak chat] answer in
                    guard let self, let chat, chat.outstanding == token else { return }
                    if case .lost = answer {
                        self.outbox.transcript(entry) { [weak self, weak chat] text in
                            guard let self, let chat else { return }
                            self.finishVoice(text.map(Transcription.text) ?? .lost, entry, chat, token)
                        }
                    } else {
                        self.finishVoice(answer, entry, chat, token)
                    }
                }
            }
        }
    }

    /// The recording can be discarded while its text is on the way. What stands behind it goes out then.
    private func awaits(_ entry: ChatOutbox.Entry, _ chat: Conversation, _ token: String) -> Bool {
        guard chat.outstanding == token else { return false }
        if chat.entries.first?.id == entry.id { return true }
        chat.outstanding = nil
        pump(chat)
        return false
    }

    private func finishVoice(_ answer: Transcription, _ original: ChatOutbox.Entry, _ chat: Conversation, _ token: String) {
        guard awaits(original, chat, token) else { return }
        objectWillChange.send()
        var entry = original
        switch answer {
        case .text(let text) where !text.allSatisfy(\.isWhitespace):
            entry.text = text
        case .refused("replaced", _):
            chat.connected = false
            chat.hide()
            chat.field = .waiting
            discardAll(chat)
            return
        case .refused(let code, let charged):
            entry.charged = original.charged == true || charged
            if code == "provider" { chat.micIssue = .provider }
            if code == "unsettled" {
                chat.held = true
                chat.connected = false
                chat.hide()
                chat.field = .unavailable
            }
        default: entry.charged = true
        }
        chat.entries[0] = entry
        outbox.revise(entry) { [weak self, weak chat] ok in
            guard let self, let chat, chat.outstanding == token else { return }
            self.objectWillChange.send()
            chat.outstanding = nil
            // Discarded during this write, which may have come last.
            if !chat.entries.contains(where: { $0.id == entry.id }) { self.outbox.discard(entry) { _ in } }
            else if !ok { chat.issue = Self.storageError }
            self.pump(chat)
        }
    }
}
