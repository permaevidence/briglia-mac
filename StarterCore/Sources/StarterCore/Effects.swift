import Foundation

// What a pass asks the driver to do. Effects are carried out in order; one
// that fails stops the rest, and the next pass decides again from what is
// then stored. A rule never assumes an effect worked: it looks.

public enum Effect: Equatable, Sendable {
    case writeLaunch(LaunchRecord)
    case writePending(PendingOperation?)
    case writeAdoption(Adoption)
    /// Compare-and-write under the intent lock (§3.1). `expectedCounter` nil:
    /// write unless the file already carries this operation with this value.
    case writeIntent(Desired, operation: String, expectedCounter: Int?)
    /// §5.2 steps 1–6 for a new launch.
    case launch(purpose: LaunchPurpose, op: String?, nonce: String, intentCounter: Int, crashes: [CrashEntry])
    /// §5.2 step 6 for a child this starter process spawned and has not resumed.
    case resume(ProcessIdentity)
    /// SIGKILL a child that never ran, and see it gone.
    case killSuspended(ProcessIdentity)
    /// §6.5: SIGTERM, then SIGKILL of the group, each after an identity check.
    case forcedEnd(ProcessIdentity)
    /// §9: take the lease, sweep, write `swept`.
    case sweep(nonce: String)
    case sendQuit(Attempt, to: Target, stop: Bool, condition: StopCondition)
    case sendQuitCancel(Attempt, to: Target)
    /// §1.1 source 1a: read the `PATH` of a Briglia in Terminal before a hand-over can end it.
    case capturePath(Target)
    /// `switch`: the starter exits so that launchd starts the new build's starter.
    case exitStarter
}

/// What the window is told; the app turns it into words (plan §21.4).
public enum WindowState: Equatable, Sendable {
    case off
    case starting
    case running
    case turningOff
    case anotherOwner
    /// §11: run by a supervisor together with other assistants; the app only shows it.
    case supervised
    case oneMoment(leaseLabel: String?)
    case needsAttention(String)
    case needsRepair(String)
    case notKnown
    /// A start was asked for and a check of §7.1 is missing.
    case needs(StartNeed)
    /// A conditional Off met a task: the app asks the question.
    case busyAsk
    case didNotAnswer
    case couldNotSave
    case stale
    case handingOver
    /// A move, restart or switch waits for the task in progress to end.
    case waitingIdle
    case telegramSession
    case pairing
    case pairingInterrupted
    /// The hand-over was accepted after the pairing was cancelled: Briglia in Terminal is off, nothing was launched.
    case pairingCancelled
}

public struct PassResult: Equatable, Sendable {
    public var effects: [Effect]
    public var view: WindowState
    public init(_ effects: [Effect], _ view: WindowState) { self.effects = effects; self.view = view }
}

extension WindowState {
    /// A stable name and an optional detail, for sending the state to the app.
    public var code: (name: String, detail: String?) {
        switch self {
        case .off: return ("off", nil)
        case .starting: return ("starting", nil)
        case .running: return ("running", nil)
        case .turningOff: return ("turning_off", nil)
        case .anotherOwner: return ("another_owner", nil)
        case .supervised: return ("supervised", nil)
        case .oneMoment(let label): return ("one_moment", label)
        case .needsAttention(let why): return ("needs_attention", why)
        case .needsRepair(let why): return ("needs_repair", why)
        case .notKnown: return ("not_known", nil)
        case .needs(let need): return ("needs", need.rawValue)
        case .busyAsk: return ("busy_ask", nil)
        case .didNotAnswer: return ("did_not_answer", nil)
        case .couldNotSave: return ("could_not_save", nil)
        case .stale: return ("stale", nil)
        case .handingOver: return ("handing_over", nil)
        case .waitingIdle: return ("waiting_idle", nil)
        case .telegramSession: return ("telegram_session", nil)
        case .pairing: return ("pairing", nil)
        case .pairingInterrupted: return ("pairing_interrupted", nil)
        case .pairingCancelled: return ("pairing_cancelled", nil)
        }
    }
}
