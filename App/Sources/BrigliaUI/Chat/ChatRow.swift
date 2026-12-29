import Foundation
import HostKit

struct ChatRow: Identifiable, Equatable, Sendable {
    enum Sender: Sendable { case user, assistant }
    enum History: Equatable, Sendable {
        case gap(start: Date, end: Date)
        case loading, failed
    }

    struct File: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case document
            case picture(pixels: CGSize?)
        }

        let name: String
        var kind: Kind = .document
        var url: URL?
        var missing = false
    }

    let id: String
    let sender: Sender
    var text: String
    let date: Date
    var files: [File] = []
    var voice = false
    var queued = false
    var history: History?
    /// The answer ends where the CLI cut it.
    var cut = false
    /// This many of its characters are left. Nil: none, or a newer answer took their place.
    var left: Int?
    /// What its "Show more" does right now.
    enum More: Equatable, Sendable { case ready, busy, over }
    enum Action: Hashable, Sendable { case retry, transcribe, discard, edit, removeFile }
    enum Delivery: Equatable, Sendable {
        case transcribing, transcriptionFailed(charged: Bool)
        case sending, waiting, behind, retry(uncertain: Bool, reason: ChatDelay? = nil), refused(file: String?)
        var actions: [Action] {
            switch self {
            case .sending: return []
            case .transcribing: return [.discard]
            case .transcriptionFailed: return [.transcribe, .discard]
            case .waiting, .behind: return [.discard]
            case .retry: return [.retry, .discard]
            case .refused(let name): return name == nil ? [.edit, .discard] : [.edit, .removeFile, .discard]
            }
        }
    }
    var delivery: Delivery?

    static func rows(from state: ChatState) -> [ChatRow] {
        guard state.link == .connected, !state.privacy, state.epochs?.isUnsettled == false else { return [] }
        var rows: [ChatRow] = []
        if state.history != .idle {
            rows.append(ChatRow(id: "history", sender: .assistant, text: "", date: .distantPast,
                                history: state.history == .failed ? .failed : .loading))
        }
        rows.append(contentsOf: state.rows.compactMap { ChatRow($0) })
        return rows
    }
}

extension ChatRow {
    init?(_ item: ChatState.Row) {
        switch item {
        case .message(let message):
            // A turn that only wrote files has nothing to show here.
            if !message.voice, message.files.isEmpty, message.text.allSatisfy(\.isWhitespace) { return nil }
            let files = message.files.map {
                File(name: $0.name, kind: $0.picture ? .picture(pixels: $0.pixels) : .document, url: $0.url, missing: $0.url == nil)
            }
            self.init(id: message.id, sender: message.role == .user ? .user : .assistant,
                      text: message.text, date: message.date, files: files,
                      voice: message.voice, queued: message.queued)
        case .gap(let id, let start, let end):
            self.init(id: "gap-" + id, sender: .assistant, text: "", date: start,
                      history: .gap(start: start, end: end))
        }
    }
}
