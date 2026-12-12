import Foundation

public enum Lang: String, CaseIterable, Sendable {
    case en, it
    public static var preferred: Lang {
        for code in Locale.preferredLanguages {
            if code.hasPrefix("it") { return .it }
            if code.hasPrefix("en") { return .en }
        }
        return .en
    }
}

/// Every sentence is written once, in both languages, where it is used.
/// `{name}` is the assistant's name as the CLI reports it.
public struct L: Equatable, Sendable {
    public var lang: Lang
    public var name: String
    public init(_ lang: Lang, name: String = "Briglia") { self.lang = lang; self.name = name }

    public func callAsFunction(_ en: String, _ it: String) -> String {
        (lang == .it ? it : en).replacingOccurrences(of: "{name}", with: name)
    }
}
