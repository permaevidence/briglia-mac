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

    var notAnswering: String {
        self("Briglia isn’t answering right now. Try again in a moment.",
             "Briglia non risponde in questo momento. Riprova tra poco.")
    }

    var restartFirst: String {
        self("This assistant still runs the previous version. Turn Briglia off and on again, then try again.",
             "Questo assistente usa ancora la versione precedente. Spegni e riaccendi Briglia, poi riprova.")
    }

    var phoneReset: String {
        self("Reset the phone link again in the full settings, then try again.",
             "Azzera di nuovo il collegamento con i telefoni nelle impostazioni complete, poi riprova.")
    }

    var computerBusy: String {
        self("The computer is busy. Try again in a moment.", "Il computer è occupato. Riprova tra poco.")
    }

    var nameTaken: String {
        self("This name is already in use. Choose another one.", "Questo nome è già in uso. Scegline un altro.")
    }

    var characterTaken: String {
        self("This character is already in use. Choose another one.", "Questo personaggio è già in uso. Scegline un altro.")
    }

    var creationUnconfirmed: String {
        self("The new assistant isn't confirmed yet. Check the assistant list before you create another one.",
             "Il nuovo assistente non è ancora confermato. Controlla l'elenco degli assistenti prima di crearne un altro.")
    }

    var aiUnreadable: String {
        self("The AI settings can't be read right now.", "Al momento non è possibile leggere le impostazioni dell'AI.")
    }

    var modelExample: String {
        self("Copy the model's name from openrouter.ai, for example deepseek/deepseek-v4.1-flash-1214.",
             "Copia il nome del modello da openrouter.ai, per esempio deepseek/deepseek-v4.1-flash-1214.")
    }

    // The company that runs a model for OpenRouter, in the iPhone's words.
    var hostAutomatic: String { self("Automatic · OpenRouter", "Automatica · OpenRouter") }
    var hostRecommended: String { self("Recommended", "Consigliata") }
    var hostRemembered: String { self("Remembered choice", "Scelta memorizzata") }
    var hostSlower: String { self(" · slower than usual", " · più lento del solito") }

    // Display translations only. The order, supported values and default
    // always come from the selected model, including future effort IDs.
    func effort(_ id: String) -> String {
        let l = self
        switch id {
        case "default": return l("Provider default", "Predefinito del fornitore")
        case "none": return l("None", "Nessuno")
        case "minimal": return l("Minimal", "Minimo")
        case "low": return l("Low", "Basso")
        case "medium": return l("Medium", "Medio")
        case "high": return l("High", "Alto")
        case "xhigh": return l("Extra high", "Molto alto")
        case "max": return l("Maximum", "Massimo")
        default: return id
        }
    }
}
