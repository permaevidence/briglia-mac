import Foundation

// What the starter observes on a pass (§5.1) and the timers it keeps only in
// memory (§5: they start again when a new starter process begins).

public enum ProcessState: Equatable, Sendable {
    case alive(stopped: Bool)
    case gone
    case cannotTell

    public var isAlive: Bool { if case .alive = self { return true } else { return false } }
}

public enum OwnerKind: String, Sendable { case host, supervised, terminalDaemon = "terminal_daemon", terminalChat = "terminal_chat" }

/// The reply to `host_status` (§4.2), as far as the rules need it.
public struct HostStatus: Equatable, Sendable {
    public var instanceID: String
    public var pid: Int32
    public var startTime: Int
    public var ownerKind: OwnerKind
    public var taskActive: Bool
    public var admissionOpen: Bool
    /// nil: the owner could not read it (`not_known`). Never taken for "no" or "none".
    public var chat: Bool?
    public var telegram: Bool?
    public var phonesPaired: Int?
    public var phoneSwitchSaved: Bool?
    public var pairingOpen: Bool
    public var pairingSerial: Int
    /// The ids of the paired phones (the owner's `phone` status), read only while a pairing start needs them.
    /// nil: not read, or the owner could not read its list ("not known"): never "none".
    public var phoneIDs: [String]?

    public init(instanceID: String, pid: Int32, startTime: Int, ownerKind: OwnerKind = .host, taskActive: Bool = false,
                admissionOpen: Bool = true, telegram: Bool? = false, phonesPaired: Int? = 0, phoneSwitchSaved: Bool? = false,
                pairingOpen: Bool = false, pairingSerial: Int = 0, phoneIDs: [String]? = nil, chat: Bool? = false) {
        self.chat = chat
        self.instanceID = instanceID; self.pid = pid; self.startTime = startTime; self.ownerKind = ownerKind
        self.taskActive = taskActive; self.admissionOpen = admissionOpen; self.telegram = telegram
        self.phonesPaired = phonesPaired; self.phoneSwitchSaved = phoneSwitchSaved
        self.pairingOpen = pairingOpen; self.pairingSerial = pairingSerial; self.phoneIDs = phoneIDs
    }

    public func isProcess(_ p: ProcessIdentity) -> Bool { pid == p.pid && startTime == p.startTime }
}

/// The stored facts of `setup-api discover` (§4.5); nil is "not known".
public struct Facts: Equatable, Sendable {
    public var chat: Bool?
    public var telegram: Bool?
    public var phonesPaired: Int?
    public var phoneSwitchSaved: Bool?
    /// The receipt of the Telegram pairing session (§4.6), and whether it could be read: an unreadable receipt is not
    /// "no receipt".
    public var telegramPairOperation: String?
    public var telegramPairOperationKnown: Bool
    public init(telegram: Bool?, phonesPaired: Int?, phoneSwitchSaved: Bool?, telegramPairOperation: String? = nil,
                telegramPairOperationKnown: Bool = true, chat: Bool? = false) {
        self.chat = chat
        self.telegram = telegram; self.phonesPaired = phonesPaired; self.phoneSwitchSaved = phoneSwitchSaved
        self.telegramPairOperation = telegramPairOperation
        self.telegramPairOperationKnown = telegramPairOperationKnown
    }
}

/// The search of §5.2 for a child that was spawned suspended and never recorded.
public enum SuspendedListing: Equatable, Sendable {
    /// The listing was complete and every candidate's environment was read:
    /// the stopped processes of the adopted executable that carry the nonce.
    case complete([ProcessIdentity])
    case incomplete
}

public struct Observations: Equatable, Sendable {
    public var now: Int
    public var shuttingDown: Bool
    public var intent: Stored<Intent>
    public var exit: Stored<ExitRecord>
    /// The process of the launch record, when the record has one.
    public var recorded: ProcessState?
    /// Whether this starter process spawned the recorded child.
    public var spawnedByThisStarter: Bool
    /// Only looked at for a record in `launching`.
    public var suspended: SuspendedListing?
    /// The instance the current launch's child last answered `host_status` with, as this starter saw it
    /// (nil when this starter never saw that launch answer).
    public var ownInstance: String?
    /// The process of the pending operation's target, when it is not the starter's own.
    public var target: ProcessState?
    /// Whoever answers `host_status` on the socket.
    public var answering: HostStatus?
    public var leaseHeld: Bool
    public var leaseLabel: String?
    public var facts: Facts?
    /// This boot's session id: part of the identity of a process the starter did not launch.
    public var boot: String
    /// A supervisor for several assistants holds its lock (§11).
    public var supervisor: Bool
    /// The lease could not be looked at (its file could not be opened for a reason other than
    /// "not there"): neither "held" nor "free" is known.
    public var leaseNotKnown: Bool
    /// The supervisor's lock could not be looked at: neither "one runs" nor "none runs" is known.
    public var supervisorNotKnown: Bool
    /// Proof for this pass only. Never applies to a Terminal handover or
    /// pairing launch, or to an answering supervised primary.
    public var ownedExtras = false
    public var checkingSupervisor = false
    /// Only the recorded, orphaned host daemon may be asked to hand over.
    /// This never proves anything about a supervisor.
    public var inheritedHost = false
    public var extrasStop: ExtrasStop = .unneeded
    public enum ExtrasStop: Sendable { case unneeded, checking, incomplete, confirmed }

    public var primaryBlocked: Bool {
        supervised && !(ownedExtras && supervisor && !supervisorNotKnown &&
            (answering == nil || answering?.ownerKind == .host))
    }
    /// Seconds since the latest `pairingAlive` for the pending operation reached this starter process, counted from its
    /// arrival on the monotonic clock (Beta B design §6.1 item 3). nil: none has arrived in this process.
    public var heartbeatAge: Int?
    /// A `cancel` for the pending operation reached this starter process (recorded on arrival, §6.1 item 2), whether
    /// or not the queue has written it yet. Sticky. Also true while the stored withdrawals cannot be read.
    public var withdrawn: Bool
    /// The app's first heartbeat for the pending operation arrived within the acknowledgement's limit, counted on the
    /// monotonic clock from when this starter process first saw the operation; the queue may not have written the
    /// acknowledgement yet.
    public var acknowledgedInTime: Bool
    /// The attempt whose request has not gone out yet, because the other assistants' runner is looked at first.
    public var heldAttempt: String?
    /// Seconds this Mac has slept since it started.
    public var asleep = 0.0

    public init(now: Int, shuttingDown: Bool = false, intent: Stored<Intent> = .absent, exit: Stored<ExitRecord> = .absent,
                recorded: ProcessState? = nil, spawnedByThisStarter: Bool = false, suspended: SuspendedListing? = nil,
                target: ProcessState? = nil, answering: HostStatus? = nil, leaseHeld: Bool = false,
                leaseLabel: String? = nil, facts: Facts? = nil, boot: String = "", supervisor: Bool = false,
                leaseNotKnown: Bool = false, supervisorNotKnown: Bool = false, heartbeatAge: Int? = nil, withdrawn: Bool = false,
                acknowledgedInTime: Bool = false) {
        self.now = now; self.shuttingDown = shuttingDown; self.intent = intent; self.exit = exit
        self.recorded = recorded; self.spawnedByThisStarter = spawnedByThisStarter; self.suspended = suspended
        self.target = target; self.answering = answering; self.leaseHeld = leaseHeld
        self.leaseLabel = leaseLabel; self.facts = facts; self.boot = boot; self.supervisor = supervisor
        self.leaseNotKnown = leaseNotKnown; self.supervisorNotKnown = supervisorNotKnown
        self.heartbeatAge = heartbeatAge; self.withdrawn = withdrawn; self.acknowledgedInTime = acknowledgedInTime
    }

    /// §11: the default assistant is run by a supervisor together with others,
    /// or one holds its lock. The starter then launches nothing and sends no `quit`.
    public var supervised: Bool { supervisor || answering?.ownerKind == .supervised }

    /// Whether anything may be launched, or a `quit` sent to a Briglia the starter did not
    /// launch, on what this pass knows about a supervisor: only when its absence is known.
    public var supervisorSettled: Bool { supervised || !supervisorNotKnown }
}

/// Timers that are not stored. `elapsed` starts a timer the first time its
/// key is asked for.
public struct Timers: Equatable, Sendable {
    public private(set) var firstSeen: [String: Int] = [:]
    private var asleep = 0.0
    public init() {}

    /// Nobody can answer while the Mac sleeps, so every limit starts again afterwards.
    mutating func wake(asleep seconds: Double, now: Int) {
        guard seconds > asleep + 1 else { return }
        asleep = seconds
        for key in firstSeen.keys { firstSeen[key] = now }
    }

    public mutating func elapsed(_ key: String, now: Int) -> Int {
        if let t = firstSeen[key] { return now - t }
        firstSeen[key] = now
        return 0
    }
    public mutating func restart(_ key: String, now: Int) { firstSeen[key] = now }
    public mutating func clear(_ key: String) { firstSeen[key] = nil }
}

/// Values the driver makes fresh for each pass; a pass uses each at most once.
public struct Fresh: Equatable, Sendable {
    public var nonce: String
    public var operationID: String
    public var attemptID: String
    public var seq: Int
    public init(nonce: String, operationID: String, attemptID: String, seq: Int) {
        self.nonce = nonce; self.operationID = operationID; self.attemptID = attemptID; self.seq = seq
    }
}
