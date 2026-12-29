import Foundation
import HostKit

/// Prepared away from the main actor. The list shares these two buffers
/// and only moves its range of laid-out messages when a page changes.
final class ChatPage: Equatable, Sendable {
    struct Version: Equatable, Sendable {
        let base: UUID
        let count: Int
        let history: ChatState.History
        let cursor: String?

        init(_ state: ChatState) {
            base = state.rowBase
            count = state.rows.count
            history = state.history
            cursor = state.next
        }
    }

    let version: Version
    let rows: [ChatRow]
    let index: [String: Int]
    private let replies: [Int]
    /// The answer whose rest can still be asked for.
    let open: Int?
    /// The parts that are here already, as the CLI sent them.
    let parts: Set<String>
    let last: ChatRow?
    let lastUser: String?
    let preview: String
    let greetingLastID: String?
    var hasOlder: Bool { version.cursor != nil && version.history == .idle }

    static func == (lhs: ChatPage, rhs: ChatPage) -> Bool { lhs === rhs }

    init(_ state: ChatState, previous: ChatPage?) {
        version = Version(state)
        var rows: [ChatRow]
        var positions: [String: Int]
        var totals: [Int]
        var open: Int?
        var parts: Set<String>
        let new: [ChatRow]
        if let previous, previous.version.base == state.rowBase,
           previous.version.history == state.history, previous.version.count <= state.rows.count {
            rows = previous.rows
            positions = previous.index
            totals = previous.replies
            open = previous.open
            parts = previous.parts
            new = state.rows.dropFirst(previous.version.count).compactMap { ChatRow($0) }
        } else {
            rows = []
            positions = [:]
            totals = []
            parts = []
            new = ChatRow.rows(from: state)
        }
        rows.reserveCapacity(rows.count + new.count)
        positions.reserveCapacity(rows.count + new.count)
        totals.reserveCapacity(rows.count + new.count)
        for row in new {
            let count = rows.count
            if row.sender == .assistant, row.text.hasPrefix(CutAnswer.continued) { parts.insert(row.text) }
            positions[row.id] = CutAnswer.add(row, to: &rows, open: &open)
            guard rows.count > count else { continue }
            totals.append((totals.last ?? 0) + (row.history == nil && row.sender == .assistant ? 1 : 0))
        }
        self.rows = rows
        self.open = open
        self.parts = parts
        index = positions
        replies = totals
        let last = rows.last { $0.history == nil }
        self.last = last
        lastUser = rows.last { $0.sender == .user }?.id
        greetingLastID = state.greetingLastID
        let text = String((last?.text ?? "").prefix(512))
        let plain = MessageBlock.parse(text).flatMap { block -> [String] in
            switch block {
            case .bullets(let strings), .numbered(let strings): return strings
            case .code(let s), .heading(let s), .paragraph(let s): return [s]
            }
        }.joined(separator: " ")
        preview = String(MessageBlock.inline(plain).characters).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    func preview(_ l: L) -> String {
        if !preview.isEmpty { return preview }
        if last?.voice == true { return l("Recording", "Registrazione") }
        guard let file = last?.files.first else { return "" }
        if case .picture = file.kind { return l("Picture", "Immagine") }
        return file.name
    }

    func unread(after id: String?) -> ChatScreen.Assistant.Unread {
        guard last != nil, var count = replies.last else { return .none }
        if let id {
            guard let i = index[id] else { return .dot }
            count -= replies[i]
        }
        if count > 99 { return .overflow }
        return count == 0 ? .none : .count(count)
    }
}
