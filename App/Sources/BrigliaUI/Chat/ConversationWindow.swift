/// All messages stay available by id. Only the slice in 'shown' needs views.
struct ConversationWindow {
    static let pageSize = 60
    static let capacity = 400

    private var rows: [ChatRow] = []
    private var index: [ChatRow.ID: Int] = [:]
    private var range = 0..<0
    private var hasOlder: Bool

    var shown: ArraySlice<ChatRow> { rows[range] }
    var needsHistory: Bool { range.lowerBound == 0 && hasOlder }
    var canShowOlder: Bool { range.lowerBound > 0 }
    var canShowNewer: Bool { range.upperBound < rows.count }

    init(_ messages: [ChatRow], hasOlder: Bool = false) {
        self.hasOlder = hasOlder
        receive(messages, following: true)
    }

    init(_ page: ChatPage, including messages: [ChatRow]? = nil) {
        rows = page.rows
        index = page.index
        hasOlder = page.hasOlder
        if let messages, messages.count > rows.count {
            for i in rows.count..<messages.count { index[messages[i].id] = i }
            rows = messages
        }
        jumpToLatest()
    }

    func matchesTail(_ messages: [ChatRow], from start: Int) -> Bool {
        rows.count == messages.count && rows.dropFirst(start).elementsEqual(messages.dropFirst(start))
    }

    func matches(_ messages: [ChatRow]) -> Bool { rows == messages }

    /// Keep the loaded page around the same messages when the window gets
    /// a complete publication instead of an incremental delivery.
    mutating func replace(_ messages: [ChatRow], following: Bool, page: ChatPage? = nil) {
        let old = shown
        self = page.map { ConversationWindow($0, including: messages) } ?? ConversationWindow(messages, hasOlder: hasOlder)
        // A loading label disappears when the page arrives. Anchor the
        // slice on the first surviving message instead of jumping to latest.
        if let first = old.first(where: { $0.history == nil && index[$0.id] != nil }),
           let start = index[first.id] {
            let end = following ? rows.count : min(rows.count, start + old.count)
            range = max(start, end - Self.capacity)..<end
        }
    }

    /// Keep a reader's slice even if a large batch arrives. The next downward
    /// scroll can reach the new rows exactly like rows previously released.
    mutating func receive(_ messages: [ChatRow], following: Bool) {
        let wasEmpty = rows.isEmpty
        let previousCount = rows.count
        for row in messages {
            if let i = index[row.id] {
                rows[i] = row
            } else {
                index[row.id] = rows.count
                rows.append(row)
            }
        }
        if wasEmpty {
            jumpToLatest()
        } else if following && rows.count > previousCount {
            range = max(range.lowerBound, rows.count - Self.capacity)..<rows.count
        }
    }

    /// History can arrive after the reader has moved away. Cache it without
    /// moving either edge. A live edit wins over a stale copy in the archive.
    mutating func prepend(_ page: [ChatRow], hasOlder: Bool) {
        self.hasOlder = hasOlder
        var seen = Set<ChatRow.ID>()
        let older = page.filter { index[$0.id] == nil && seen.insert($0.id).inserted }
        guard !older.isEmpty else { return }
        rows.insert(contentsOf: older, at: 0)
        index = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.id, $0.offset) })
        range = (range.lowerBound + older.count)..<(range.upperBound + older.count)
    }

    mutating func showOlder(_ count: Int = ConversationWindow.pageSize) {
        let start = max(0, range.lowerBound - count)
        range = start..<min(range.upperBound, start + Self.capacity)
    }

    mutating func showNewer(_ count: Int = ConversationWindow.pageSize) {
        let end = min(rows.count, range.upperBound + count)
        range = max(range.lowerBound, end - Self.capacity)..<end
    }

    mutating func jumpToLatest() {
        range = max(0, rows.count - Self.pageSize)..<rows.count
    }
}
