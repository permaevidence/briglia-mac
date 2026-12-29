import Foundation

/// The CLI cuts a long answer after about 3,850 characters, so that it
/// doesn't fill the conversation, and writes how many are left. The rest is
/// sent only when somebody asks for it, as a message of its own.
enum CutAnswer {
    static let continued = "[…continued]\n"
    private static let notice = "\n\n[MESSAGE TRUNCATED — "
    private static let end = " more characters. Send /continue to receive the next part.]"

    /// The text up to the cut, to its last character, and how many
    /// characters are left. Nil: not a cut answer.
    static func read(_ text: String) -> (text: String, left: Int)? {
        guard text.hasSuffix(end), let start = text.range(of: notice, options: .backwards) else { return nil }
        let digits = text[start.upperBound...].dropLast(end.count)
        guard (1...9).contains(digits.utf8.count), digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let left = Int(digits), left > 0 else { return nil }
        return (String(text[..<start.lowerBound]), left)
    }

    /// Adds a message to the ones shown. A part that was asked for goes on in
    /// its answer; the next answer ends what can be asked for. `open` is the
    /// answer that has more, and the result is where the message is now.
    static func add(_ row: ChatRow, to rows: inout [ChatRow], open: inout Int?) -> Int {
        guard row.sender == .assistant, row.history == nil, !row.text.isEmpty else {
            rows.append(row)
            return rows.count - 1
        }
        var row = row
        let read = read(row.text)
        if let read { row.text = read.text }
        row.cut = read != nil
        row.left = read?.left
        if row.text.hasPrefix(continued) {
            let part = String(row.text.dropFirst(continued.count))
            if let i = open {
                rows[i].text += part
                rows[i].cut = row.cut
                rows[i].left = row.left
                if !row.cut { open = nil }
                return i
            }
            // The beginning isn't loaded.
            row.text = "…" + part
        }
        if let i = open { rows[i].left = nil }
        open = row.cut ? rows.count : nil
        rows.append(row)
        return rows.count - 1
    }
}
