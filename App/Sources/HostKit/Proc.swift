import Foundation
import Darwin
import StarterCore

/// What the kernel says about processes: identity (PID, start time, this
/// boot), whether one is stopped, its group, its executable and, when it
/// may be read, its environment. Never the lease and never the socket
/// decide whether a process is alive.
public enum Proc {
    public struct Info: Equatable, Sendable {
        public var pid: Int32
        public var startTime: Int
        public var stopped: Bool
        public var zombie: Bool
        public var uid: UInt32
        public var pgid: Int32
        public var ppid: Int32
    }

    /// This boot's session id (`unknownBoot` when the kernel would not say).
    public static let boot: String = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return unknownBoot }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return unknownBoot }
        return String(cString: buffer)
    }()
    /// What `boot` is when the boot's id could not be read: never evidence that two observations share a boot.
    public static let unknownBoot = "unknown-boot"

    public enum Lookup: Equatable, Sendable {
        case found(Info)
        case gone
        case cannotTell
    }

    public static func info(_ pid: Int32) -> Lookup {
        guard pid > 0 else { return .gone }
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        errno = 0
        let n = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size)
        if n == size {
            return .found(Info(pid: pid, startTime: Int(bsd.pbi_start_tvsec), stopped: bsd.pbi_status == 4 /* SSTOP */,
                               zombie: bsd.pbi_status == 5 /* SZOMB */, uid: bsd.pbi_uid, pgid: Int32(bsd.pbi_pgid), ppid: Int32(bsd.pbi_ppid)))
        }
        if errno == ESRCH { return .gone }
        // A process of another user answers EPERM: it is not ours, which for a recorded child means "gone and the PID reused".
        if errno == EPERM { return kill(pid, 0) != 0 && errno == ESRCH ? .gone : .cannotTell }
        return .cannotTell
    }

    /// Whose a process is, read from the kernel's process table entry (`sysctl` `KERN_PROC_PID`), which the
    /// kernel gives for every PID, also for another user's. Measured on this Mac (macOS 27): all 702 listed
    /// PIDs answered; a PID that is no process answers success with nothing (not `ESRCH`).
    public enum Owner: Equatable, Sendable {
        /// The effective user id. `login` (started for this user's Terminal) has this user as its real id
        /// and root as its effective one, and its other details are refused to this user.
        case uid(UInt32)
        case gone
        case cannotTell
    }

    public static func owner(of pid: Int32) -> Owner {
        guard pid > 0 else { return .gone }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var entry = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        errno = 0
        guard sysctl(&mib, 4, &entry, &size, nil, 0) == 0 else { return errno == ESRCH ? .gone : .cannotTell }
        if size == 0 { return .gone }
        guard size == MemoryLayout<kinfo_proc>.stride, entry.kp_proc.p_pid == pid else { return .cannotTell }
        return .uid(entry.kp_eproc.e_ucred.cr_uid)
    }

    /// A process's command name from the kernel's process table (`sysctl` `KERN_PROC_PID`, which answers for every
    /// PID): what is left to name a live process whose executable path cannot be read (round 1 of B2a, finding 7).
    public enum Command: Equatable, Sendable {
        case name(String)
        /// No such process, or one that has ended (a zombie runs nothing).
        case gone
        case cannotTell
    }

    public static func command(of pid: Int32) -> Command {
        guard pid > 0 else { return .gone }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var entry = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        errno = 0
        guard sysctl(&mib, 4, &entry, &size, nil, 0) == 0 else { return errno == ESRCH ? .gone : .cannotTell }
        if size == 0 { return .gone }
        guard size == MemoryLayout<kinfo_proc>.stride, entry.kp_proc.p_pid == pid else { return .cannotTell }
        if entry.kp_proc.p_stat == 5 /* SZOMB */ { return .gone }
        let name = withUnsafePointer(to: entry.kp_proc.p_comm) {
            $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: entry.kp_proc.p_comm)) { String(cString: $0) }
        }
        return name.isEmpty ? .cannotTell : .name(name)
    }

    /// The name the kernel gives a process that is started from `program`: the file's own, also when it is started
    /// through a link, cut to 16 bytes. It stays when the file is renamed, replaced or deleted (measured on macOS 27).
    public static func commandName(_ program: String) -> String {
        String(decoding: (program as NSString).lastPathComponent.utf8.prefix(16), as: UTF8.self)
    }

    /// Whether a live process without a path is surely not `program` started by us. A program whose file was deleted or
    /// replaced while it runs has no path any more, as a browser after its update; one that has ended has none either.
    /// Another name is another program's, also with our mark: the tools that Briglia starts inherit it.
    /// `carries`: whether it started with our mark; nil when that cannot be read, or there is none to look for.
    public static func surelyAnother(than program: String, command: Command, carries: Bool?) -> Bool {
        switch command {
        case .gone: return true
        case .name(let name) where name != commandName(program): return true
        default: return carries == false
        }
    }

    /// The state of a recorded process: alive only with the same start time, in this boot. A boot whose id could not be
    /// read, now or when it was recorded, tells nothing either way (B3b round 2, finding 4).
    public static func state(of identity: ProcessIdentity) -> ProcessState {
        if identity.boot == unknownBoot || boot == unknownBoot { return .cannotTell }
        if identity.boot != boot { return .gone }
        switch info(identity.pid) {
        case .gone: return .gone
        case .cannotTell: return .cannotTell
        case .found(let i):
            if i.startTime != identity.startTime || i.zombie { return .gone }
            return .alive(stopped: i.stopped)
        }
    }

    public static func identity(of pid: Int32) -> ProcessIdentity? {
        guard case .found(let i) = info(pid), !i.zombie else { return nil }
        return ProcessIdentity(pid: pid, startTime: i.startTime, boot: boot)
    }

    public static func executable(of pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return n > 0 ? String(cString: buffer) : nil
    }

    /// Every PID the kernel lists, or nil when the listing failed or could not be completed.
    public static func allPIDs() -> [Int32]? { allPIDs(listing: { proc_listallpids($0, $1) }) }

    /// `listing` is `proc_listallpids` (a buffer and its size in bytes; the number of PIDs it wrote). A listing that
    /// fills its buffer may have been cut short by processes started meanwhile, so it is taken again with more room;
    /// one that still fills it after a few tries is "not known", never a complete list.
    static func allPIDs(listing: (UnsafeMutableRawPointer?, Int32) -> Int32) -> [Int32]? {
        let estimate = listing(nil, 0)
        guard estimate > 0 else { return nil }
        var room = Int(estimate) + 256
        for _ in 0..<4 {
            guard room < 1 << 24 else { return nil }
            var pids = [Int32](repeating: 0, count: room)
            let n = pids.withUnsafeMutableBytes { listing($0.baseAddress, Int32($0.count)) }
            guard n > 0 else { return nil }
            if Int(n) < room { return Array(pids.prefix(Int(n))).filter { $0 > 0 } }
            room = Int(n) * 2 + 256
        }
        return nil
    }

    /// The arguments and the environment a process started with, or nil when
    /// they cannot be read (which is never the same as "does not carry the variable").
    public static func startedWith(_ pid: Int32) -> (arguments: [String], environment: [String: String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        func nextString() -> String? {
            guard index < size else { return nil }
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            let s = String(decoding: buffer[start..<index], as: UTF8.self)
            index += 1
            return s
        }
        guard nextString() != nil else { return nil }          // the executable path
        while index < size, buffer[index] == 0 { index += 1 }  // padding
        var arguments: [String] = []
        for _ in 0..<max(0, Int(argc)) {
            guard let a = nextString() else { return nil }
            arguments.append(a)
        }
        var env: [String: String] = [:]
        while let entry = nextString(), !entry.isEmpty {
            guard let eq = entry.firstIndex(of: "=") else { continue }
            env[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
        }
        return (arguments, env)
    }

    /// The environment of a process, or nil when it cannot be known. For Apple's own programs the
    /// kernel answers with the arguments and an EMPTY environment, even to the same user: an empty
    /// environment is therefore "hidden or cleared", never "read and found without the variable".
    public static func environment(of pid: Int32) -> [String: String]? {
        guard let env = startedWith(pid)?.environment, !env.isEmpty else { return nil }
        return env
    }

    /// The kernel's unique id of a process, and of the parent that started it.
    public struct Unique: Equatable, Sendable {
        public var id: UInt64
        public var parent: UInt64
        public init(id: UInt64, parent: UInt64) { self.id = id; self.parent = parent }
    }

    /// Unique ids (`PROC_PIDUNIQIDENTIFIERINFO`). A unique id is never used twice within a boot, and a
    /// process keeps the unique id of the parent that STARTED it also after that parent is gone and
    /// launchd has taken the process over (measured on macOS 27: an orphaned `/bin/sleep` still named
    /// its dead parent's unique id while its parent PID read 1). It can be read for any process of
    /// the same user, also for Apple's own programs, whose environment cannot. nil when it cannot be read.
    public static func unique(of pid: Int32) -> Unique? {
        // struct proc_uniqidentifierinfo: uuid[16], uniqueid, puniqueid, idversion, reserve2, reserve3, reserve4.
        var info: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0)
        let size = Int32(MemoryLayout.size(ofValue: info))
        let n = withUnsafeMutablePointer(to: &info) { proc_pidinfo(pid, 17 /* PROC_PIDUNIQIDENTIFIERINFO */, 0, $0, size) }
        guard n == size, info.2 != 0 else { return nil }
        return Unique(id: info.2, parent: info.3)
    }

    public static func waitGone(_ identity: ProcessIdentity, seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if state(of: identity) == .gone { return true }
            usleep(20_000)
        }
        return state(of: identity) == .gone
    }

    /// One image of one process: the PID together with the kernel's version of it, which changes with every
    /// `exec` (and is never used twice). What was read about a process is about one image only when the
    /// image read before and after is the same.
    public struct Image: Hashable, Sendable {
        public var pid: Int32
        public var version: UInt32
        /// The kernel's audit token of the image, as read; empty for a made-up one.
        var token: [UInt32]
        public init(pid: Int32, version: UInt32) { self.pid = pid; self.version = version; token = [] }
        init(pid: Int32, version: UInt32, token: [UInt32]) { self.pid = pid; self.version = version; self.token = token }
    }

    /// The image a PID is right now, or nil when it cannot be read (then nothing may be said about the process).
    public static func image(of pid: Int32) -> Image? {
        guard pid > 1 else { return nil }
        var name: mach_port_name_t = 0
        guard task_name_for_pid(mach_task_self_, pid, &name) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, name) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(name, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let v = token.val
        // val[5] is the PID, val[7] the version of this image.
        guard Int32(bitPattern: v.5) == pid else { return nil }
        return Image(pid: pid, version: v.7, token: [v.0, v.1, v.2, v.3, v.4, v.5, v.6, v.7])
    }

    /// A signal to one image of a process. The kernel itself compares the version when it delivers: a
    /// process that has become another program since (or a PID that is another process) does not get it,
    /// and the call says so. Measured on this Mac (macOS 27.0.1): the token read before an `exec` answers
    /// "no such process" afterwards and the new program lives on; the current token delivers.
    public static func signal(_ image: Image, _ sig: Int32) -> Bool {
        guard image.pid > 1, image.token.count == 8 else { return false }
        let t = image.token
        var token = audit_token_t(val: (t[0], t[1], t[2], t[3], t[4], t[5], t[6], t[7]))
        return proc_signal_with_audittoken(&token, sig) == 0
    }

    /// A signal to a process only while it is still the recorded one.
    @discardableResult
    public static func signal(_ identity: ProcessIdentity, _ sig: Int32, group: Bool = false) -> Bool {
        // Never PID 0 or 1, in either form: `kill(-1, …)` would reach every process of the user.
        guard identity.pid > 1, state(of: identity).isAlive else { return false }
        return kill(group ? -identity.pid : identity.pid, sig) == 0
    }
}
