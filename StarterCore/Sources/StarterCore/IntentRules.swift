import Foundation

// The intent file's two writers (§3.1, §4.3), as pure decisions. The caller
// holds the intent lock around "read, decide, write".

public enum IntentWrite: Equatable, Sendable {
    case write(Intent)
    /// The file already carries this id with this value.
    case alreadyDone
    /// The counter is not the expected one: something newer was decided.
    case superseded
    case notKnown
}

public enum IntentRules {
    /// The starter's compare-and-write.
    public static func starterWrite(current: Stored<Intent>, desired: Desired, operation: String,
                                    expectedCounter: Int?, now: Int) -> IntentWrite {
        if current.isNotKnown { return .notKnown }
        let existing = current.value
        if let e = existing, e.requestID == operation, e.desired == desired { return .alreadyDone }
        let counter = existing?.counter ?? 0
        if let expected = expectedCounter, expected != counter { return .superseded }
        return .write(Intent(desired: desired, counter: counter + 1, writer: "starter", requestID: operation, at: now))
    }

    /// A hosted CLI accepting a stop: always a new generation, also over an
    /// existing `stopped`; only a repeat of the same id writes nothing.
    public static func cliStopWrite(current: Stored<Intent>, requestID: String, now: Int) -> IntentWrite {
        if current.isNotKnown { return .notKnown }
        let existing = current.value
        if let e = existing, e.requestID == requestID, e.desired == .stopped { return .alreadyDone }
        return .write(Intent(desired: .stopped, counter: (existing?.counter ?? 0) + 1, writer: "cli", requestID: requestID, at: now))
    }

    /// Whether the intent was written by `operation` with `desired`.
    public static func carries(_ intent: Stored<Intent>, operation: String, _ desired: Desired) -> Bool {
        guard let i = intent.value else { return false }
        return i.requestID == operation && i.desired == desired
    }

    /// Something newer than the operation's own request was decided (§7.2).
    public static func newerDecided(_ intent: Stored<Intent>, than op: PendingOperation) -> Bool {
        guard let i = intent.value else { return false }
        return i.counter > op.counterAtRecord && i.requestID != op.id
    }
}
