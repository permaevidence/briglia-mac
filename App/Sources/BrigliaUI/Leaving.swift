import Foundation
import HostKit

public typealias LeaveRecord = AppLeaveRecord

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
    /// There are several assistants, and the leave is about all of them.
    public var others: Bool = false
    /// The names of those that are still open in a Terminal window of their own.
    var open: [String] = []
    public init(phase: LeaveRecord.Phase?, stuck: Bool = false, waitingForStarter: Bool = false, cannotTell: Bool = false,
                notSaved: Bool = false, left: [String] = [], others: Bool = false) {
        self.phase = phase; self.stuck = stuck; self.waitingForStarter = waitingForStarter; self.cannotTell = cannotTell
        self.notSaved = notSaved; self.left = left; self.others = others
    }
}

/// What verification looks at. Each answer is nil when it cannot be told; nil never counts as "gone".
public struct LeaveChecks: Sendable {
    public var labelLoaded: @Sendable () -> Bool?
    public var starterRunning: @Sendable () -> Bool?
    public var brigliaRunning: @Sendable () -> Bool?
    /// An assistant besides the first one was positively found running.
    public var othersRunning: @Sendable () -> Bool
    public init(labelLoaded: @escaping @Sendable () -> Bool?, starterRunning: @escaping @Sendable () -> Bool?, brigliaRunning: @escaping @Sendable () -> Bool?,
                othersRunning: @escaping @Sendable () -> Bool = { false }) {
        self.labelLoaded = labelLoaded; self.starterRunning = starterRunning; self.brigliaRunning = brigliaRunning
        self.othersRunning = othersRunning
    }
}

/// The process table as verification reads it. `.real` is the kernel; tests give a made-up one.
public struct LeaveProcessTable: Sendable {
    public var pids: @Sendable () -> [Int32]?
    /// Whose a process is (`.gone` for a PID that is no process now).
    public var owner: @Sendable (Int32) -> Proc.Owner
    public var executable: @Sendable (Int32) -> String?
    /// The name it was started under, which stays when its program's file does not (`.gone` for one that has ended).
    public var command: @Sendable (Int32) -> Proc.Command
    /// The environment it started with; nil when it cannot be read (an empty one is hidden, not "without").
    public var environment: @Sendable (Int32) -> [String: String]?
    /// The arguments it started with; nil when they cannot be read.
    public var arguments: @Sendable (Int32) -> [String]?
    public var me: UInt32
    public init(pids: @escaping @Sendable () -> [Int32]?, owner: @escaping @Sendable (Int32) -> Proc.Owner,
                executable: @escaping @Sendable (Int32) -> String?, command: @escaping @Sendable (Int32) -> Proc.Command = { _ in .cannotTell },
                environment: @escaping @Sendable (Int32) -> [String: String]?,
                arguments: @escaping @Sendable (Int32) -> [String]? = { _ in nil }, me: UInt32) {
        self.pids = pids; self.owner = owner; self.executable = executable; self.command = command; self.environment = environment
        self.arguments = arguments; self.me = me
    }
    public static let real = LeaveProcessTable(pids: { Proc.allPIDs() }, owner: { Proc.owner(of: $0) }, executable: { Proc.executable(of: $0) },
                                               command: { Proc.command(of: $0) }, environment: { Proc.environment(of: $0) },
                                               arguments: { Proc.startedWith($0)?.arguments }, me: getuid())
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

    /// Who goes on in a Terminal window of its own.
    static func stillOpen(_ l: L, _ open: [String]) -> String? {
        if open == ["?"] {
            return l("An assistant may still be open in its own Terminal window.",
                     "Un assistente potrebbe essere ancora in una sua finestra del Terminale.")
        }
        return open.isEmpty ? nil : WindowModel.openLine(open, l)
    }

    /// What came of the assistants. One in a Terminal window of its own goes on, and is named.
    static func doneLine(_ l: L, others: Bool, open: [String]) -> String {
        if let still = stillOpen(l, open) {
            return still + " " + l("None of your assistants will start when you log in.", "Nessuno dei tuoi assistenti partirà quando accedi.")
        }
        return others ? l("Your assistants are off and won't start when you log in.", "I tuoi assistenti sono spenti e non partiranno quando accedi.")
            : l("{name} is off and won't start when you log in.", "{name} è spento e non partirà quando accedi.")
    }

    /// How to go on in Terminal, with the install's actual path, quoted as Terminal needs it.
    static func terminalCommands(path: String, l: L, others: Bool = false) -> [Question.Command] {
        let p = shellQuoted(path)
        return [others ? .init(text: l("To keep all your assistants listening, type this in Terminal:",
                                       "Per tenere in ascolto tutti i tuoi assistenti, scrivi questo nel Terminale:"), line: p + " daemon --all")
                    : .init(text: l("To keep {name} listening, type this in Terminal:",
                                    "Per tenere {name} in ascolto, scrivi questo nel Terminale:"), line: p + " daemon"),
                .init(text: l("For a chat with {name}:", "Per una chat con {name}:"), line: p)]
    }

    /// Whether a process of this table runs `executable` (and, with `marker`, carries it in its start environment):
    /// true when one is positively found; nil when any candidate could not be told apart; false only when every
    /// process was told apart. Another user's process, and one that has ended, are told apart; so is a program whose
    /// file is gone while it runs, by its name or its start environment.
    static func running(_ executable: String, marker: String?, in table: LeaveProcessTable) -> Bool? {
        guard let pids = table.pids() else { return nil }
        let name = Proc.commandName(executable)
        func another(_ pid: Int32, _ path: String?) -> Bool {
            let command = table.command(pid)
            // Ours under another file name was moved aside by an update while it runs. Any other path is another program's.
            if let path, command != .name(name) || Proc.commandName(path) == name { return true }
            return Proc.surelyAnother(than: executable, command: command,
                                      carries: marker.flatMap { m in table.environment(pid).map { $0[m] != nil } })
        }
        var unknown = false
        for pid in pids {
            switch table.owner(pid) {
            case .gone: continue
            case .uid(let u) where u != table.me: continue
            case .cannotTell: unknown = true; continue
            case .uid: break
            }
            let path = table.executable(pid)
            guard path == executable else {
                if !another(pid, path) { unknown = true }
                continue
            }
            guard let marker else { return true }
            guard let env = table.environment(pid) else { unknown = true; continue }
            if env[marker] != nil { return true }
        }
        return unknown ? nil : false
    }

    /// Whether another assistant than the first one runs from `executable`. Only a positive find counts. Briglia's
    /// runner starts each of them with a life of its own: without the app's marker, with its own, and by name.
    static func othersRunning(_ executable: String, in table: LeaveProcessTable) -> Bool {
        (table.pids() ?? []).contains { pid in
            guard case .uid(table.me) = table.owner(pid), table.executable(pid) == executable,
                  let env = table.environment(pid), env["BRIGLIA_SUPERVISED"] == "1" else { return false }
            let arguments = table.arguments(pid) ?? []
            let named = arguments.count > 2 && arguments[1] == "--profile" ? arguments[2] : env["BRIGLIA_PROFILE"]
            return named?.isEmpty == false && named != "default"
        }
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
                           brigliaRunning: { running(briglia, marker: "BRIGLIA_HOST", in: table) },
                           othersRunning: { othersRunning(briglia, in: table) })
    }
}
