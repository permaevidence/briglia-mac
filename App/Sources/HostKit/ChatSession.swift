import Foundation
import os

/// One owner per running assistant. Only the single pending publication
/// crosses from the connection queue to the main actor.
public final class ChatSession: @unchecked Sendable {
    private let connection: ChatConnection
    private let receive: @MainActor (ChatState) -> Void
    private struct Delivery {
        var stopped = false
        var scheduled = false
        var earliest = DispatchTime.now()
        var pending: ChatState?
        var announcements: [ChatState.Announcement] = []
        var visibleEpoch: Int?
    }
    private let delivery = OSAllocatedUnfairLock(initialState: Delivery())

    private var state: ChatState
    private var index: [String: Int] = [:]
    private var images = ""
    private var documents = ""
    private var previous: ChatState?
    // The wire only echoes ref. Each greeting and disconnect retires the
    // outstanding ref before another target or epoch can supply a page.
    private var request: String?
    private var submission: (ref: String, id: String, finish: @MainActor (ChatSubmission) -> Void)?
    private var transcription: (ref: String, id: String, finish: @MainActor (Transcription) -> Void)?
    private var voiceDeadline: DispatchWorkItem?
    private var submitDeadline: DispatchWorkItem?
    private var deadline: DispatchWorkItem?
    private var emptyPages = 0
    private var restarting = false

    public convenience init(target: AssistantTarget, socket: URL, verifyPeer: @escaping (Int32) -> Bool,
                            receive: @escaping @MainActor (ChatState) -> Void) {
        self.init(target: target, socket: socket, clock: ChatClock(), verifyPeer: verifyPeer, receive: receive)
    }

    init(target: AssistantTarget, socket: URL, clock: ChatClock, verifyPeer: @escaping (Int32) -> Bool,
         receive: @escaping @MainActor (ChatState) -> Void) {
        state = ChatState(target: target)
        self.receive = receive
        connection = ChatConnection(url: socket, target: target, clock: clock, verifyPeer: verifyPeer)
        connection.start { [weak self] update in self?.accept(update) }
    }

    deinit {
        deadline?.cancel()
        connection.stop()
    }

    @MainActor public func stop() { _ = stopKeeping(nil) }

    /// Off can overtake a pending publication. Never dim an earlier
    /// conversation if the connection already withdrew it.
    @MainActor package func stopKeeping(_ epoch: Int?) -> Bool {
        let keep = delivery.withLock {
            $0.stopped = true
            $0.pending = nil
            return $0.visibleEpoch != nil && $0.visibleEpoch == epoch
        }
        connection.stop()
        connection.queue.async { [weak self] in
            self?.previous = nil
            self?.clear()
        }
        return keep
    }

    public func retryConnection() {
        connection.queue.async { [weak self] in
            guard let self, self.state.link == .unreachable || self.state.epochs?.isUnsettled == true else { return }
            self.connection.reconnect()
        }
    }

    package func submit(_ entry: ChatOutbox.Entry, finish: @escaping @MainActor (ChatSubmission) -> Void) {
        connection.queue.async { [weak self] in
            guard let self, self.submission == nil, self.visible, self.state.target == entry.target,
                  let epochs = self.state.epochs, (epochs.first...epochs.last).contains(entry.epoch),
                  !self.delivery.withLock({ $0.stopped }) else {
                DispatchQueue.main.async { finish(.unanswered) }
                return
            }
            let ref = UUID().uuidString
            guard let line = try? entry.request(ref).line() else {
                DispatchQueue.main.async { finish(.refused("malformed", nil)) }
                return
            }
            self.submission = (ref, entry.id, finish)
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.submission?.ref == ref else { return }
                self.reset()
                self.publish()
            }
            self.submitDeadline = timeout
            self.connection.clock.schedule(self.connection.queue, 120, timeout)
            self.connection.send(line)
        }
    }

    package func transcribe(_ entry: ChatOutbox.Entry, finish: @escaping @MainActor (Transcription) -> Void) {
        connection.queue.async { [weak self] in
            guard let self, self.transcription == nil, self.visible, self.state.target == entry.target,
                  let epochs = self.state.epochs, (epochs.first...epochs.last).contains(entry.epoch),
                  !self.delivery.withLock({ $0.stopped }), let path = entry.recording?.path else {
                DispatchQueue.main.async { finish(.refused("unavailable", charged: false)) }
                return
            }
            let ref = UUID().uuidString
            let request = ChatWire.Transcribe(ref: ref, id: entry.id, target: .init(entry.target), epoch: entry.epoch, path: path)
            guard var line = try? JSONEncoder().encode(request) else {
                DispatchQueue.main.async { finish(.refused("file", charged: false)) }
                return
            }
            self.transcription = (ref, entry.id, finish)
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.transcription?.ref == ref else { return }
                self.reset()
                self.publish()
            }
            self.voiceDeadline = timeout
            // The CLI itself gives the provider five minutes, and a long recording has to be sent there first.
            self.connection.clock.schedule(self.connection.queue, 660, timeout)
            line.append(10)
            self.connection.send(line)
        }
    }

    /// Its recording was discarded. A later answer finds nobody waiting.
    package func dropTranscription() {
        connection.queue.async { [weak self] in self?.finishVoice(.lost) }
    }

    private func finishVoice(_ result: Transcription) {
        guard let pending = transcription else { return }
        transcription = nil
        voiceDeadline?.cancel()
        voiceDeadline = nil
        DispatchQueue.main.async { pending.finish(result) }
    }

    private func complete(_ result: ChatSubmission) {
        guard let pending = submission else { return }
        submission = nil
        submitDeadline?.cancel()
        submitDeadline = nil
        DispatchQueue.main.async { pending.finish(result) }
    }

    public func older() {
        connection.queue.async { [weak self] in
            guard let self, self.visible, self.state.history != .loading,
                  self.state.next != nil || self.restarting else { return }
            self.emptyPages = 0
            self.fetch()
        }
    }

    private var visible: Bool {
        state.link == .connected && !state.privacy && state.epochs?.isUnsettled == false
    }

    private func publish() {
        let when: DispatchTime? = delivery.withLock {
            guard !$0.stopped else { return nil }
            if visible || state.concealed { $0.visibleEpoch = visible ? state.epochs?.first : nil }
            $0.pending = state
            guard !$0.scheduled else { return nil }
            $0.scheduled = true
            return $0.earliest
        }
        guard let when else { return }
        DispatchQueue.main.asyncAfter(deadline: when) { [weak self] in
            guard let self else { return }
            let value = self.delivery.withLock { box -> ChatState? in
                box.scheduled = false
                box.earliest = .now() + .milliseconds(50)
                // An incoming line can still be building the next snapshot.
                // Keep its notifications until there is a state to publish.
                guard var snapshot = box.pending else { return nil }
                box.pending = nil
                snapshot.announcements = box.announcements
                box.announcements = []
                return snapshot
            }
            if let value { self.receive(value) }
        }
    }

    private func accept(_ update: ChatConnection.Update) {
        // Release the queued snapshot before mutating the array, even if the
        // main actor hasn't caught up. Never enqueue a copy per live event.
        let stopped = delivery.withLock {
            $0.pending = nil
            return $0.stopped
        }
        guard !stopped else { return }
        defer { publish() }
        switch update {
        case .wrongTarget:
            previous = nil
            clear()
            state.concealed = true
        case .disconnected(let link):
            if visible { previous = state }
            clear()
            state.link = link
            if link == .oldCLI { state.concealed = true }
        case .event(let event):
            switch event {
            case .hello(let hello):
                greet(hello)
            case .status(let status):
                if state.privacy && !status.privacy {
                    reset()
                    return
                }
                if status.privacy { hide() }
                state.status = status.status
                state.activity = status.activity
                state.turnActive = status.turn_active
                state.turnStarted = status.turn_started.map(Date.init(timeIntervalSince1970:))
            case .message(let message):
                if state.link == .connected, state.epochs?.isUnsettled == false, message.role == .assistant,
                   message.for == "app", index[message.id] == nil {
                    let notice = ChatState.Announcement(id: message.id, text: state.privacy ? nil : message.text)
                    delivery.withLock { $0.announcements.append(notice) }
                }
                if visible { append(message.row(imagesDir: images, documentsDir: documents)) }
            case .reset:
                reset()
            case .page(let page):
                if visible, request == page.ref { prepend(page) }
            case .refusal(let refusal):
                if visible, request == refusal.ref { refused(refusal.code) }
            case .transcript(let answer):
                guard let pending = transcription, pending.ref == answer.ref, pending.id == answer.id else { return }
                finishVoice(.text(answer.text))
            case .answer(let answer):
                if let pending = transcription, pending.ref == answer.ref, pending.id == answer.id {
                    finishVoice(.refused(answer.code ?? "failed", charged: answer.charged ?? true))
                    if answer.code == "replaced" || answer.code == "unsettled" { reset() }
                    return
                }
                guard let pending = submission, pending.ref == answer.ref, pending.id == answer.id else { return }
                let result = answer.result
                complete(result)
                if result == .replaced || result == .unsettled { reset() }
            case .oldCLI, .unknown:
                break
            }
        }
    }

    private func clear() {
        delivery.withLock { $0.announcements = [] }
        finishVoice(.lost)
        complete(.unanswered)
        cancelRequest()
        let concealed = state.concealed
        let first = state.epochs?.first ?? state.lastGreeting
        state = ChatState(target: state.target)
        state.concealed = concealed
        state.lastGreeting = first
        images = ""
        documents = ""
        index = [:]
        emptyPages = 0
        restarting = false
    }

    private func reset() {
        previous = nil
        clear()
        state.concealed = true
        connection.reconnect()
    }

    private func hide() {
        previous = nil
        cancelRequest()
        state.concealed = true
        state.privacy = true
        state.status = ""
        state.activity = nil
        state.rows = []
        state.next = nil
        index = [:]
    }

    private func greet(_ hello: ChatWire.Hello) {
        clear()
        state.link = .connected
        state.epochs = hello.epochs
        state.commands = hello.commands ?? []
        state.privacy = hello.privacy
        state.status = hello.status
        state.turnActive = hello.turn_active
        state.turnStarted = hello.turn_started.map(Date.init(timeIntervalSince1970:))
        state.concealed = !visible
        state.lastGreeting = hello.epochs.first
        state.greetingLastID = hello.history.last(where: \.displayed)?.id
        let saved = previous
        previous = nil
        guard visible else { return }
        images = hello.images_dir
        documents = hello.documents_dir
        state.next = hello.next
        for message in hello.history {
            append(message.row(imagesDir: images, documentsDir: documents))
        }

        guard hello.next != nil, let saved, let epochs = saved.epochs,
              epochs.first == hello.epochs.first, epochs.last <= hello.epochs.last,
              !saved.rows.isEmpty else { return }
        if let first = hello.history.first, let overlap = saved.rows.firstIndex(where: { row in
            if case .message(let old) = row { return !old.queued && old.id == first.id }
            return false
        }) {
            if overlap > 0 { retainPrefix(saved.rows[..<overlap], next: saved.next) }
        } else {
            // A cursor is opaque. Only the first page behind it can confirm
            // that the previous tail is the immediate predecessor.
            previous = saved
            fetch()
        }
    }

    private func retainPrefix(_ prefix: ArraySlice<ChatState.Row>, next: String?) {
        let older = prefix.filter { row in
            guard case .message(let message) = row else { return true }
            return !message.queued && index[message.id] == nil
        }
        state.rowBase = UUID()
        state.rows.insert(contentsOf: older, at: 0)
        state.next = next
        reindex()
    }

    private func reindex(from start: Int = 0) {
        for i in start..<state.rows.count {
            if case .message(let message) = state.rows[i] { index[message.id] = i }
        }
    }

    private func append(_ message: ChatState.Message) {
        if let i = index[message.id], case .message(let old) = state.rows[i] {
            state.rowBase = UUID()
            if old.queued == message.queued {
                state.rows[i] = .message(message)
                return
            }
            guard old.queued else { return }
            state.rows.remove(at: i)
            reindex(from: i)
        }
        // The CLI stores waiting messages after the delivered list. A final
        // delivery goes at the end of that list, before any remaining queue.
        var position = state.rows.endIndex
        if !message.queued {
            while position > 0, case .message(let tail) = state.rows[position - 1], tail.queued {
                position -= 1
            }
        }
        if position != state.rows.endIndex { state.rowBase = UUID() }
        state.rows.insert(.message(message), at: position)
        reindex(from: position)
    }

    private func cancelRequest() {
        deadline?.cancel()
        deadline = nil
        request = nil
        state.history = .idle
    }

    private func fetch() {
        guard visible, let epochs = state.epochs, request == nil else { return }
        let ref = UUID().uuidString
        request = ref
        state.history = .loading
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.request == ref else { return }
            self.refused("unavailable")
            self.publish()
        }
        deadline = work
        connection.clock.schedule(connection.queue, 30, work)
        connection.history(ref: ref, epoch: epochs.last, cursor: state.next)
        publish()
    }

    private func prepend(_ page: ChatWire.Page) {
        cancelRequest()
        if let saved = previous {
            previous = nil
            let delivered = saved.rows.lastIndex { row in
                if case .message(let message) = row { return !message.queued }
                return false
            }
            if let delivered, case .message(let tail) = saved.rows[delivered],
               page.messages.last?.id == tail.id {
                retainPrefix(saved.rows[...delivered], next: saved.next)
            }
            return
        }

        // An empty greeting can still have archived messages. Those
        // predate the first live reply, even if they arrive afterwards.
        if state.greetingLastID == nil {
            state.greetingLastID = page.messages.last(where: \.displayed)?.id
        }
        var rows: [ChatState.Row] = []
        if let gap = page.gap {
            rows.append(.gap(id: page.ref, start: Date(timeIntervalSince1970: gap.start),
                             end: Date(timeIntervalSince1970: gap.end)))
        }
        var seen = Set<String>()
        for message in page.messages where index[message.id] == nil && seen.insert(message.id).inserted {
            rows.append(.message(message.row(imagesDir: images, documentsDir: documents)))
        }
        state.rowBase = UUID()
        state.rows.insert(contentsOf: rows, at: 0)
        reindex()
        state.next = page.next
        restarting = false
        if page.messages.isEmpty, page.next != nil {
            emptyPages += 1
            if emptyPages < 20 { fetch() }
        }
    }

    private func refused(_ code: String) {
        cancelRequest()
        switch code {
        case "busy":
            state.history = .loading
            let work = DispatchWorkItem { [weak self] in self?.fetch() }
            deadline = work
            connection.clock.schedule(connection.queue, 1, work)
        case "cursor" where !restarting:
            previous = nil
            state.rowBase = UUID()
            state.rows = []
            index = [:]
            state.next = nil
            restarting = true
            emptyPages = 0
            fetch()
        case "privacy":
            hide()
        case "replaced":
            reset()
        default:
            previous = nil
            state.history = .failed
        }
    }
}
