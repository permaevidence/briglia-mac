import Foundation
import Darwin
import StarterCore

/// After a crash (design §9, §20.3): end what the dead daemon started, and
/// touch nothing that belongs to a live instance or to anyone else. The
/// caller has established that the daemon is gone and holds the lease for
/// the whole sweep.
///
/// One rule: a process is signalled only when its OWN environment, read at
/// that moment, carries this launch's nonce. The nonce is read again right
/// before the signal, together with the process's identity (PID, start
/// time, kernel unique id); any change, or a read that fails, and the
/// process is left alone and counted. There is one signal, SIGKILL.
///
/// The read and the signal are about one image of the process (design
/// §20.5): the kernel's version of the image is read before and after the
/// marker, and the signal is sent to that version. A process that becomes
/// another program in between (an `exec`) is not reached by it: the kernel
/// refuses the signal, and the process is counted as left alone.
///
/// Nothing is inferred from another process: not from the parent that
/// started it, not from a process group, not from what the starter saw
/// earlier. Leaving a helper behind after a crash is acceptable; ending
/// another assistant's work or an unrelated program is not.
///
/// Known limit (design §20.3): macOS does not let even the same user read
/// the environment of Apple's own programs (`/bin/zsh`, `sleep`, `curl`,
/// `git`…). Such helpers of the dead daemon are never signalled; they run
/// until they finish by themselves, and are counted in the log when the
/// daemon started them directly. A clean Off is not affected: there
/// Briglia ends its own work.
public enum Sweep {
    public struct Outcome: Equatable, Sendable {
        /// Nothing that carries the nonce remains.
        public var clean: Bool
        /// Processes that were signalled and are gone.
        public var ended: Int
        /// Seen and left alone: what the dead daemon started that does not carry the nonce or cannot be
        /// examined, and what changed between the look and the signal.
        public var notSwept: Int
        public var listingFailed: Bool
    }

    /// The process table the sweep works on. The real one is the kernel's;
    /// the rules are tested on a made-up one, so that no test of them can
    /// ever signal a real process.
    public struct Table {
        public var boot: String
        public var me: Int32
        public var uid: UInt32
        public var pids: () -> [Int32]?
        public var info: (Int32) -> Proc.Lookup
        public var startedWith: (Int32) -> (arguments: [String], environment: [String: String])?
        public var executableOf: (Int32) -> String?
        /// The kernel's unique id of a process and of the parent that started it.
        public var uniqueOf: (Int32) -> Proc.Unique?
        /// The image a PID is right now (it changes with every `exec`), or nil when it cannot be read.
        public var imageOf: (Int32) -> Proc.Image?
        /// A signal to one image; false when it did not reach it (the process is another image by now, or gone).
        public var signal: (Proc.Image, Int32) -> Bool
        public var pause: (Double) -> Void

        public static let real = Table(boot: Proc.boot, me: getpid(), uid: getuid(), pids: Proc.allPIDs, info: Proc.info,
                                       startedWith: Proc.startedWith, executableOf: Proc.executable, uniqueOf: Proc.unique,
                                       imageOf: Proc.image, signal: Proc.signal,
                                       pause: { usleep(UInt32($0 * 1_000_000)) })
    }

    /// The dead launch, as stored.
    public struct Launch: Sendable {
        public var nonce: String
        public var daemon: ProcessIdentity?
        /// The daemon's unique id, stored when it was spawned. Only for counting what it started.
        public var unique: UInt64?
        /// The adopted Briglia executable (resolved), to tell an independent Briglia by its arguments.
        public var briglia: String
        /// A lab or tester build's data home (`XDG_DATA_HOME`): every process of its launches started with it.
        /// nil in a release build.
        public var dataHome: String?

        public init(nonce: String, daemon: ProcessIdentity?, unique: UInt64? = nil, briglia: String = "", dataHome: String? = nil) {
            self.nonce = nonce; self.daemon = daemon; self.unique = unique; self.briglia = briglia; self.dataHome = dataHome
        }
    }

    /// What a process's own environment says, read now.
    enum Mark: Equatable {
        /// It was read and carries this launch's nonce.
        case ours
        /// It was read and does not (another launch's, none at all), or the process is an independent Briglia.
        case notOurs
        /// It cannot be read (the kernel hides it, as for Apple's programs; or the read failed).
        case notExaminable
    }

    /// One process the sweep will signal, with the identity it had when it was looked at.
    struct Target: Hashable {
        var pid: Int32
        var start: Int
        var unique: UInt64
    }

    /// An independent Briglia is never in a sweep: a supervised member, one for another assistant, a supervisor.
    /// The arguments count only for Briglia itself: `git fetch --all` is nobody's supervisor.
    static func independent(arguments: [String], environment: [String: String], isBriglia: Bool) -> Bool {
        if environment["BRIGLIA_SUPERVISED"] == "1" { return true }
        if let profile = environment["BRIGLIA_PROFILE"], !profile.isEmpty { return true }
        if isBriglia, arguments.contains("--profile") || arguments.contains("--all") { return true }
        return false
    }

    /// The environment was read: an empty one is a hidden one (the kernel's answer for Apple's programs) or a cleared one.
    static func readable(_ environment: [String: String]) -> Bool { !environment.isEmpty }

    static func mark(_ pid: Int32, _ launch: Launch, _ table: Table) -> Mark {
        // Its arguments and environment as it was started with, and the program it runs. Without either,
        // nothing can be said: a Briglia that is somebody's supervisor is told by its program and arguments.
        guard let started = table.startedWith(pid), let executable = table.executableOf(pid) else { return .notExaminable }
        let isBriglia = !launch.briglia.isEmpty && executable == launch.briglia
        if independent(arguments: started.arguments, environment: started.environment, isBriglia: isBriglia) { return .notOurs }
        guard readable(started.environment) else { return .notExaminable }
        // A lab or tester build's own launches all started with its data home: a process that did not is another install's.
        if let home = launch.dataHome, started.environment["XDG_DATA_HOME"] != home { return .notOurs }
        return started.environment["BRIGLIA_HOST_NONCE"] == launch.nonce ? .ours : .notOurs
    }

    /// One look at the table: every process of this user (never the sweeper itself, never PID 0 or 1, never
    /// a zombie) whose own environment carries the nonce; and how many the dead daemon started that do not,
    /// or that cannot be examined.
    static func look(_ launch: Launch, _ table: Table) -> (targets: [Target], leftAlone: Set<Int32>)? {
        guard let pids = table.pids() else { return nil }
        var targets: [Target] = []
        var leftAlone = Set<Int32>()
        for pid in pids where pid > 0 {
            guard pid > 1, pid != table.me, case .found(let info) = table.info(pid), info.uid == table.uid, !info.zombie else { continue }
            let unique = table.uniqueOf(pid)
            let startedByTheDaemon = launch.unique != nil && unique?.parent == launch.unique
            // Only the process's own marker counts: nothing is taken over from the process that started it.
            switch mark(pid, launch, table) {
            case .ours:
                // Its identity must be complete, to be checked again before each signal, and its image readable:
                // a signal can only be bound to an image that can be read. Otherwise it is left, and counted.
                if let unique, table.imageOf(pid) != nil {
                    targets.append(Target(pid: pid, start: info.startTime, unique: unique.id))
                } else {
                    leftAlone.insert(pid)
                }
            case .notOurs, .notExaminable:
                if startedByTheDaemon { leftAlone.insert(pid) }
            }
        }
        return (targets, leftAlone)
    }

    /// Right before a signal: still the same process (PID, start time, unique id), and its own environment,
    /// read again now, still carries the nonce. All of it is read about ONE image of the process: the image
    /// is read first and again last, and only when both are the same is it the one the signal may go to.
    static func confirm(_ t: Target, _ launch: Launch, _ table: Table) -> Proc.Image? {
        guard let image = table.imageOf(t.pid) else { return nil }
        guard case .found(let i) = table.info(t.pid), i.startTime == t.start, !i.zombie else { return nil }
        guard table.uniqueOf(t.pid)?.id == t.unique else { return nil }
        guard mark(t.pid, launch, table) == .ours else { return nil }
        guard table.imageOf(t.pid) == image else { return nil }
        return image
    }

    /// The sweep's one signal (design §20.5). After a crash a leftover of the dead launch is ended at once:
    /// SIGKILL cannot be blocked, caught or left pending by any program, so nothing can carry it over into a
    /// program the process becomes afterwards. (A polite SIGTERM can: blocked, it waits, also across an `exec`.)
    /// The cost is that such a helper cannot tidy up. Off, restart and hand-over are not this path: there
    /// Briglia ends its own work.
    static let endSignal: Int32 = SIGKILL

    /// The one signal, to the image that was confirmed right then. True when the kernel delivered it.
    static func send(_ t: Target, _ launch: Launch, _ table: Table) -> Bool {
        guard let image = confirm(t, launch, table) else { return false }
        return table.signal(image, endSignal)
    }

    /// `settle`: how long one pass waits for what it signalled to be gone before it looks again.
    public static func run(_ launch: Launch, settle: Double = 2, passes: Int = 5, stop: () -> Bool = { false }, table: Table) -> Outcome {
        // A sweep is for one launch; without its nonce there is nothing it may look for.
        guard !launch.nonce.isEmpty else { return Outcome(clean: false, ended: 0, notSwept: 0, listingFailed: true) }
        // After a restart of the Mac nothing of that launch can be alive.
        if let daemon = launch.daemon, daemon.boot != table.boot { return Outcome(clean: true, ended: 0, notSwept: 0, listingFailed: false) }

        func alive(_ t: Target) -> Bool {
            if case .found(let i) = table.info(t.pid), i.startTime == t.start, !i.zombie { return true }
            return false
        }
        var signalled = Set<Target>()
        var skipped = Set<Target>()
        /// What the last pass could not signal: not confirmed right then, or the kernel refused the signal.
        var refused = Set<Target>()
        var leftAlone = Set<Int32>()
        /// Known to be gone: no such process, or the PID is another process by now. "Cannot tell" is not gone.
        func gone(_ t: Target) -> Bool {
            switch table.info(t.pid) {
            case .gone: return true
            case .found(let i): return i.startTime != t.start || i.zombie
            case .cannotTell: return false
            }
        }
        func outcome(clean: Bool, listingFailed: Bool = false) -> Outcome {
            // Ended: signalled and known to be gone. Left alone: what the look counted, and what could not be
            // signalled and still lives. One process is one, also when both say it.
            Outcome(clean: clean, ended: signalled.filter(gone).count,
                    notSwept: leftAlone.union(skipped.filter(alive).map(\.pid)).count, listingFailed: listingFailed)
        }

        for _ in 0..<passes {
            if stop() { return outcome(clean: false) }
            guard let seen = look(launch, table) else { return outcome(clean: false, listingFailed: true) }
            leftAlone = seen.leftAlone
            if seen.targets.isEmpty { return outcome(clean: true) }
            refused = []
            // Each signal only while the starter is not told to end, and only to a process that is confirmed right then.
            for t in seen.targets {
                if stop() { return outcome(clean: false) }
                if send(t, launch, table) { signalled.insert(t) } else { skipped.insert(t); refused.insert(t) }
            }
            // Nothing was signalled: what remains is left alone and counted. It does not hold up the next start.
            if refused.count == seen.targets.count { return outcome(clean: true) }
            var waited = 0.0
            while waited < settle, !stop(), seen.targets.contains(where: { !refused.contains($0) && alive($0) }) { table.pause(0.05); waited += 0.05 }
        }
        // The last look decides; a listing that fails here is a failed sweep, never a clean one. What still
        // carries the nonce after a signal that was DELIVERED to it is not ended: the sweep is not done.
        // Anything else that carries it now (it could not be signalled, or it is seen for the first time in
        // this look) is left alone and counted, and does not hold up the next start.
        guard let last = look(launch, table) else { return outcome(clean: false, listingFailed: true) }
        leftAlone = last.leftAlone.union(last.targets.filter { !signalled.contains($0) }.map(\.pid))
        return outcome(clean: !last.targets.contains(where: signalled.contains))
    }
}
