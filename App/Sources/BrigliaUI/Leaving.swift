import Foundation
import HostKit

/// "Stop using the app" (Beta B design §7.1): one recorded operation. Its phase lives in the app's support folder
/// (`leave.json`), outside the starter, so the window can finish it after the starter is gone, and a crash resumes it.
///
/// 1. stopping: Off through the normal Stop, decided only on what the starter observed after the leave was recorded
///    (or after [Try again]). Nothing advances until such an observation shows that Off settled. An Off that is
///    already true is done at once.
/// 2. unregistering: the background item is unregistered.
/// 3. verifying: launchd no longer knows the label, no starter of this bundle runs, no Briglia it started runs.
/// 4. done (the result sheet: how to use Briglia in Terminal) or failed (the sheet names what is left).
public struct LeaveRecord: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case stopping, unregistering, verifying, done, failed }
    public var phase: Phase
    public var started: Date
    /// When the current phase began (verification's bound is measured from here).
    public var phaseAt: Date
    /// The adopted Briglia, as it was when the user pressed: the result sheet names its path, and verification looks
    /// for a Briglia started from it by this app.
    public var executable: String
    /// Its data root, as it was when the user pressed (nil in a record written before it was kept). Off is decided only
    /// on a pass that looked at this installation.
    public var dataRoot: String?
    /// Off was asked for (a Stop sent, or the busy question shown, by the leave or by the user's own press while the
    /// leave waits for Off) and has not been asked again since. A leave found in this state, also after the app quit,
    /// asks again only on [Try again]: the user may have said no. A stopping record that does not say (written before
    /// this was kept) counts as asked.
    public var offAsked: Bool = false
    /// macOS did not confirm the unregister (no answer within the bound, or a refusal): said with what is left.
    public var unregisterUnconfirmed: Bool = false
    /// What is left when verification failed: facts such as "label" (still there) or "label?" (could not be told);
    /// words are made when shown, in the language of the moment.
    public var left: [String] = []
    public init(phase: Phase, started: Date, phaseAt: Date, executable: String, dataRoot: String? = nil, offAsked: Bool = false,
                unregisterUnconfirmed: Bool = false, left: [String] = []) {
        self.phase = phase; self.started = started; self.phaseAt = phaseAt; self.executable = executable; self.dataRoot = dataRoot
        self.offAsked = offAsked; self.unregisterUnconfirmed = unregisterUnconfirmed; self.left = left
    }
    enum CodingKeys: String, CodingKey { case phase, started, phaseAt, executable, dataRoot, offAsked, unregisterUnconfirmed, left }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        phase = try c.decode(Phase.self, forKey: .phase)
        started = try c.decode(Date.self, forKey: .started)
        phaseAt = try c.decode(Date.self, forKey: .phaseAt)
        executable = try c.decode(String.self, forKey: .executable)
        dataRoot = try c.decodeIfPresent(String.self, forKey: .dataRoot)
        // Whether Off was asked cannot be told from an older stopping record: as asked, so only [Try again] asks again.
        offAsked = try c.decodeIfPresent(Bool.self, forKey: .offAsked) ?? (phase == .stopping)
        unregisterUnconfirmed = try c.decodeIfPresent(Bool.self, forKey: .unregisterUnconfirmed) ?? false
        left = try c.decodeIfPresent([String].self, forKey: .left) ?? []
    }
}

/// What the main window needs to know about a leave under way or finished.
public struct LeaveFace: Equatable, Sendable {
    /// nil: `leave.json` exists and cannot be read.
    public var phase: LeaveRecord.Phase?
    /// The Off this leave asked for ended without Off (a busy question cancelled, a refusal, a lost reply), or it was
    /// asked before the app last quit: only [Try again] asks again.
    public var stuck: Bool = false
    /// No starter answers, so Off cannot be asked yet.
    public var waitingForStarter: Bool = false
    /// The app cannot tell that the Briglia it manages now is the one the leave was for (another installation was
    /// adopted, none is, or the record does not say which): nothing is asked or unregistered; Cancel, then a new leave.
    public var cannotTell: Bool = false
    /// The next step could not be saved: nothing more is done until [Try again].
    public var notSaved: Bool = false
    /// What is left, in words.
    public var left: [String] = []
    public init(phase: LeaveRecord.Phase?, stuck: Bool = false, waitingForStarter: Bool = false, cannotTell: Bool = false,
                notSaved: Bool = false, left: [String] = []) {
        self.phase = phase; self.stuck = stuck; self.waitingForStarter = waitingForStarter; self.cannotTell = cannotTell
        self.notSaved = notSaved; self.left = left
    }
}

/// What verification looks at. Each answer is nil when it cannot be told; nil never counts as "gone".
public struct LeaveChecks: Sendable {
    public var labelLoaded: @Sendable () -> Bool?
    public var starterRunning: @Sendable () -> Bool?
    public var brigliaRunning: @Sendable () -> Bool?
    public init(labelLoaded: @escaping @Sendable () -> Bool?, starterRunning: @escaping @Sendable () -> Bool?, brigliaRunning: @escaping @Sendable () -> Bool?) {
        self.labelLoaded = labelLoaded; self.starterRunning = starterRunning; self.brigliaRunning = brigliaRunning
    }
}

/// The process table as verification reads it. `.real` is the kernel; tests give a made-up one.
public struct LeaveProcessTable: Sendable {
    public var pids: @Sendable () -> [Int32]?
    /// Whose a process is (`.gone` for a PID that is no process now).
    public var owner: @Sendable (Int32) -> Proc.Owner
    public var executable: @Sendable (Int32) -> String?
    /// The environment it started with; nil when it cannot be read (an empty one is hidden, not "without").
    public var environment: @Sendable (Int32) -> [String: String]?
    public var me: UInt32
    public init(pids: @escaping @Sendable () -> [Int32]?, owner: @escaping @Sendable (Int32) -> Proc.Owner,
                executable: @escaping @Sendable (Int32) -> String?, environment: @escaping @Sendable (Int32) -> [String: String]?, me: UInt32) {
        self.pids = pids; self.owner = owner; self.executable = executable; self.environment = environment; self.me = me
    }
    public static let real = LeaveProcessTable(pids: { Proc.allPIDs() }, owner: { Proc.owner(of: $0) }, executable: { Proc.executable(of: $0) },
                                               environment: { Proc.environment(of: $0) }, me: getuid())
}

public enum LeaveRules {
    /// How long verification may wait for launchd and the processes to go, and how long one look or the unregister
    /// may take, before the leave says what is left (with [Check again]).
    public static let verifyBound: TimeInterval = 20

    /// Off has settled for the leave's installation: the pass looked at it (the one the leave recorded, executable and
    /// data root, still adopted), every record could be read, the starter says off with nothing pending, the saved
    /// choice is "stopped" (or no choice was ever saved: an install never turned on), no owner answers, and the lease is
    /// known to be free. A busy question, a refusal or a lost reply never get here; neither does a pass that looked at no
    /// installation, a record that could not be read (an unreadable pending Stop is not "nothing pending"), or a leave
    /// that does not know its data root (a record written before it was kept).
    public static func offSettled(_ s: Snapshot?, leave: LeaveRecord) -> Bool {
        guard let s, s.observed == true, let a = s.adoption, installation(a, is: leave) else { return false }
        let saidOff = s.desired == "stopped" || s.desired == nil
        return s.recordsReadable && s.view == "off" && s.pending == nil && saidOff && s.owner == nil && !s.leaseHeld && !s.leaseNotKnown
    }

    /// The adoption is the leave's own installation: its executable and its data root. A leave that does not know its
    /// data root cannot tell, and is never matched.
    public static func installation(_ a: Snapshot.AdoptionFacts, is leave: LeaveRecord) -> Bool {
        guard let root = leave.dataRoot else { return false }
        return a.executable == leave.executable && a.dataRoot == root
    }

    /// What is left (empty: clean). Each fact must be known to be gone: "not known" counts as left, and says so.
    public static func left(label: Bool?, starter: Bool?, briglia: Bool?) -> [String] {
        var out: [String] = []
        func add(_ fact: String, _ v: Bool?) { if v == true { out.append(fact) } else if v == nil { out.append(fact + "?") } }
        add("label", label)
        add("starter", starter)
        add("briglia", briglia)
        return out
    }

    /// What is left, in words, each with what to do about it.
    public static func describe(_ left: [String], l: L) -> [String] {
        left.map { fact in
            switch fact {
            case "label":
                return l("The background item is still registered. Open System Settings › General › Login Items and turn off Briglia.",
                         "L'elemento in background è ancora registrato. Apri Impostazioni di Sistema › Generali › Elementi login e disattiva Briglia.")
            case "label?":
                return l("The app could not check whether its background item is still registered. Check again, or look in System Settings › General › Login Items.",
                         "L'app non ha potuto verificare se l'elemento in background è ancora registrato. Verifica di nuovo, o guarda in Impostazioni di Sistema › Generali › Elementi login.")
            case "starter":
                return l("Briglia's background part is still running. Restart this Mac to end it.",
                         "La parte in background di Briglia è ancora in esecuzione. Riavvia questo Mac per terminarla.")
            case "starter?":
                return l("The app could not check whether Briglia's background part is still running. Check again, or restart this Mac.",
                         "L'app non ha potuto verificare se la parte in background di Briglia è ancora in esecuzione. Verifica di nuovo, o riavvia questo Mac.")
            case "briglia":
                return l("{name}, started by this app, is still running. Restart this Mac to end it.",
                         "{name}, avviato da questa app, è ancora in esecuzione. Riavvia questo Mac per terminarlo.")
            case "briglia?":
                return l("The app could not check whether {name}, started by this app, is still running. Check again, or restart this Mac.",
                         "L'app non ha potuto verificare se {name}, avviato da questa app, è ancora in esecuzione. Verifica di nuovo, o riavvia questo Mac.")
            case "unregister":
                return l("macOS did not confirm that the background item was removed.", "macOS non ha confermato la rimozione dell'elemento in background.")
            default:
                return l("Something could not be checked. Check again.", "Qualcosa non si è potuto verificare. Verifica di nuovo.")
            }
        }
    }

    /// A path as it is typed in Terminal: as it is when it needs no quoting, otherwise in single quotes.
    public static func shellQuoted(_ path: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+~@%")
        if !path.isEmpty, path.unicodeScalars.allSatisfy({ safe.contains($0) }) { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The result sheet's lines, with the install's actual path, quoted as Terminal needs it.
    public static func terminalLines(path: String, l: L) -> [String] {
        let p = shellQuoted(path)
        return [l("To use {name} in Terminal, open Terminal and type `\(p)` for a chat, or `\(p) daemon` to keep it listening.",
                  "Per usare {name} nel Terminale, apri Terminale e scrivi `\(p)` per una chat, oppure `\(p) daemon` perché resti in ascolto."),
                l("To remove this app, drag it to the Trash.", "Per rimuovere questa app, trascinala nel Cestino.")]
    }

    /// Whether a process of this table runs `executable` (and, with `marker`, carries it in its start environment):
    /// true when one is positively found; nil when any candidate could not be told apart; false only when every
    /// process was told apart. Another user's process, and a PID that is gone, are told apart.
    static func running(_ executable: String, marker: String?, in table: LeaveProcessTable) -> Bool? {
        guard let pids = table.pids() else { return nil }
        var unknown = false
        for pid in pids {
            switch table.owner(pid) {
            case .gone: continue
            case .uid(let u) where u != table.me: continue
            case .cannotTell: unknown = true; continue
            case .uid: break
            }
            guard let path = table.executable(pid) else {
                // Our own process whose program cannot be read: unless it is gone by now, it is not told apart.
                if case .gone = table.owner(pid) { continue }
                unknown = true
                continue
            }
            guard path == executable else { continue }
            guard let marker else { return true }
            guard let env = table.environment(pid) else { unknown = true; continue }
            if env[marker] != nil { return true }
        }
        return unknown ? nil : false
    }

    /// `launchctl print`, bounded: 0 is a loaded service, 113 ("Could not find service") an unknown one; anything
    /// else, or no answer within 5 s, is "not known".
    static func labelLoaded(_ label: String) -> Bool? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["print", "gui/\(getuid())/\(label)"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return nil }
        guard done.wait(timeout: .now() + 5) == .success else { p.terminate(); return nil }
        switch p.terminationStatus { case 0: return true; case 113: return false; default: return nil }
    }

    /// The real checks: launchctl for the label; the process table for this bundle's starter, and for a Briglia run
    /// from `executable` whose start environment carries the host contract (only a starter gives it one, so a Briglia
    /// the user starts in Terminal is not counted).
    public static func live(executable: String, table: LeaveProcessTable = .real) -> LeaveChecks {
        let starter = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/BrigliaHost").resolvingSymlinksInPath().path
        let briglia = URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
        return LeaveChecks(labelLoaded: { labelLoaded(Flavor.hostLabel) },
                           starterRunning: { running(starter, marker: nil, in: table) },
                           brigliaRunning: { running(briglia, marker: "BRIGLIA_HOST", in: table) })
    }
}
