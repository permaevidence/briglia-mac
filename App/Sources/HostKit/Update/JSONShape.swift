import Foundation

/// What every update document (an envelope, a state, an eligibility answer, a manifest) must be beyond valid JSON,
/// exactly as the update authority checks it (`authority/src/authority.js`, `jsonShapeError`; Beta B design §19):
/// - **plain UTF-8 text**, no byte-order mark;
/// - **no object repeats a member name**: JSON readers disagree on which occurrence wins, so the authority and this
///   app could read the same signed bytes differently;
/// - **every number is a plain integer of at most 15 digits** (no fraction, exponent, sign on zero or leading zero),
///   so every reader gets exactly the digits that were signed.
///
/// It reads the bytes of what is also parsed as JSON (`JSONValue.object`), so it only has to tell those three things.
public enum JSONShape {
    public enum Problem: String, Error, Sendable {
        case notText = "not_text"
        case duplicateMember = "duplicate_member"
        case numberForm = "number_form"
    }

    public static func problem(_ data: Data) -> Problem? {
        problem(data, host: false)
    }

    // Host intent counters use the full positive Int range. Keep the
    // update authority's 15-digit rule separate and unchanged.
    package static func hostObject(_ data: Data) -> [String: Any]? {
        guard problem(data, host: true) == nil else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func problem(_ data: Data, host: Bool) -> Problem? {
        let bytes = [UInt8](data)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) || String(data: data, encoding: .utf8) == nil
            || (host && bytes.contains(0)) { return .notText }
        /// One open object: the member names seen so far (as UTF-16, compared exactly as the authority compares them)
        /// and whether the next string is a member name. An open array is nil.
        final class Frame { var names = Set<[UInt16]>(); var expectName = true }
        var stack: [Frame?] = []
        let n = bytes.count
        var i = 0
        while i < n {
            let ch = bytes[i]
            if ch == 0x22 {                                     // a string: to its closing quote, escapes skipped whole
                var j = i + 1
                while j < n, bytes[j] != 0x22 { j += bytes[j] == 0x5C ? 2 : 1 }
                if let top = stack.last, let frame = top, frame.expectName {
                    guard j < n, let name = (try? JSONSerialization.jsonObject(with: Data(bytes[i ... j]), options: [.fragmentsAllowed])) as? String
                    else { return .duplicateMember }
                    let units = Array(name.utf16)
                    if frame.names.contains(units) { return .duplicateMember }
                    frame.names.insert(units)
                    frame.expectName = false
                }
                i = j + 1
                continue
            }
            if ch == 0x2D || (0x30 ... 0x39).contains(ch) {    // a number: the whole token
                var j = i + 1
                while j < n, numberBytes.contains(bytes[j]) { j += 1 }
                let token = bytes[i ..< j]
                if host {
                    let text = String(decoding: token, as: UTF8.self)
                    guard token.count <= 20, let value = Int(text), String(value) == text else { return .numberForm }
                } else if !isIntegerToken(token) { return .numberForm }
                i = j
                continue
            }
            switch ch {
            case 0x7B: stack.append(Frame())                    // {
            case 0x5B: stack.append(nil)                        // [
            case 0x7D, 0x5D: _ = stack.popLast()                // } ]
            case 0x2C:
                // Foundation also accepts a trailing comma.
                if host {
                    var j = i + 1
                    while j < n, [9, 10, 13, 32].contains(bytes[j]) { j += 1 }
                    if j == n || bytes[j] == 0x7D || bytes[j] == 0x5D { return .notText }
                }
                if let top = stack.last, let frame = top { frame.expectName = true }
            default: break
            }
            i += 1
        }
        return nil
    }

    private static let numberBytes = Set("0123456789+-.eE".utf8)

    /// `0`, or an optional minus and 1 to 15 digits without a leading zero (the authority's `INTEGER_TOKEN`).
    static func isIntegerToken<C: Collection>(_ token: C) -> Bool where C.Element == UInt8 {
        var digits = Array(token)
        if digits == [0x30] { return true }
        if digits.first == 0x2D { digits.removeFirst() }
        guard let first = digits.first, (0x31 ... 0x39).contains(first), digits.count <= 15 else { return false }
        return digits.allSatisfy { (0x30 ... 0x39).contains($0) }
    }
}

/// Strict readers for values out of `JSONSerialization`, which bridges JSON `true` to a number and back: a field
/// is read only as the JSON type it has.
public enum JSONValue {
    /// The document's top-level object, after the shape check.
    public static func object(_ data: Data) -> [String: Any]? {
        guard JSONShape.problem(data) == nil,
              let value = try? JSONSerialization.jsonObject(with: data, options: []) else { return nil }
        return value as? [String: Any]
    }

    public static func string(_ v: Any?) -> String? {
        guard let v, !(v is NSNumber), !(v is NSNull) else { return nil }
        return v as? String
    }

    /// A JSON integer (never a boolean), within 15 digits.
    public static func int(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let type = String(cString: n.objCType)
        guard ["q", "l", "i", "s", "c", "Q", "L", "I", "S", "C"].contains(type) else { return nil }
        let value = n.int64Value
        guard abs(value) <= 999_999_999_999_999 else { return nil }
        return Int(value)
    }

    /// A JSON boolean (never a number).
    public static func bool(_ v: Any?) -> Bool? {
        guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    public static func isNull(_ v: Any?) -> Bool { v is NSNull }

    public static func array(_ v: Any?) -> [Any]? { v as? [Any] }

    public static func dictionary(_ v: Any?) -> [String: Any]? { v as? [String: Any] }

    /// Exactly these member names, no more and no fewer.
    public static func hasExactly(_ object: [String: Any], _ names: Set<String>) -> Bool { Set(object.keys) == names }

    /// A UTC time to the second (`2026-12-09T18:00:00Z`) that reads back exactly: no impossible dates.
    public static func time(_ v: Any?) -> Date? {
        guard let text = string(v), text.utf8.count == 20,
              text.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$", options: .regularExpression) != nil,
              let date = isoFormatter.date(from: text), isoFormatter.string(from: date) == text else { return nil }
        return date
    }

    public static func timeText(_ date: Date) -> String { isoFormatter.string(from: date) }

    /// `ISO8601DateFormatter` is safe to share between threads.
    nonisolated(unsafe) private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    /// The pattern matches the whole text: `$` alone would also match before a final line break.
    public static func matches(_ text: String, _ pattern: String) -> Bool {
        guard let range = text.range(of: pattern, options: .regularExpression) else { return false }
        return range == text.startIndex ..< text.endIndex
    }
}
