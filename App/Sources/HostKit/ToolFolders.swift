import Foundation
import Darwin

/// The `PATH` the starter gives Briglia (design §1.1): the folder of the
/// adopted executable, then the newer of "the PATH the assistant last ran
/// with outside the app" and "a reading from the user's shell", then the
/// older one's entries, then the standard tool folders that exist.
public struct ToolFolders: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var p: String
        /// Whether the folder existed when it was recorded.
        public var e: Bool
        public init(p: String, e: Bool) { self.p = p; self.e = e }
    }
    public struct Ran: Codable, Equatable, Sendable {
        public var entries: [Entry] = []
        /// `live` (read from the running Terminal Briglia) or `record` (the CLI's own record).
        public var from: String?
        public var at: Int?
    }
    public struct Shell: Codable, Equatable, Sendable {
        public var entries: [Entry] = []
        public var shell: String?
        /// The date of the last successful reading.
        public var at: Int?
        public var lastResult: String?
        public var lastTry: Int?
        enum CodingKeys: String, CodingKey { case entries, shell, at, lastResult = "last_result", lastTry = "last_try" }
    }
    public var schema = 1
    public var ran = Ran()
    public var shell = Shell()
    /// Only the number of dropped entries is stored, never their text.
    public var dropped = 0
    public init() {}

    // MARK: cleaning

    public static let maxEntries = 64
    public static let maxBytes = 8192
    public static let maxEntryBytes = 1024

    /// How a folder is judged; injected so the rule is testable without real folders.
    public struct Probe: Sendable {
        /// A folder exists.
        public var exists: @Sendable (String) -> Bool
        /// Anyone can write to it and it has no sticky bit.
        public var openToAll: @Sendable (String) -> Bool
        /// The folder holds a `briglia` that would run: a file (also through a link) with an execute bit.
        public var providesBriglia: @Sendable (String) -> Bool
        public init(exists: @escaping @Sendable (String) -> Bool, openToAll: @escaping @Sendable (String) -> Bool,
                    providesBriglia: @escaping @Sendable (String) -> Bool = Probe.brigliaIn) {
            self.exists = exists; self.openToAll = openToAll; self.providesBriglia = providesBriglia
        }
        /// The real check: what the shell would find for a bare `briglia` in that folder.
        public static let brigliaIn: @Sendable (String) -> Bool = { folder in
            var st = stat()
            guard stat(folder + "/briglia", &st) == 0 else { return false }
            return st.st_mode & S_IFMT == S_IFREG && st.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH) != 0
        }
        public static let real = Probe(
            exists: { path in var isDir: ObjCBool = false; return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue },
            openToAll: { path in
                var st = stat()
                guard stat(path, &st) == 0 else { return false }
                return st.st_mode & S_IWOTH != 0 && st.st_mode & S_ISVTX == 0
            })
    }

    public static func clean(_ path: String, probe: Probe = .real) -> (entries: [Entry], dropped: Int) {
        var kept: [Entry] = []
        var seen = Set<String>()
        var dropped = 0
        var bytes = 0
        for raw in path.split(separator: ":", omittingEmptySubsequences: false) {
            let entry = String(raw)
            let ok = entry.hasPrefix("/") && entry.utf8.count <= maxEntryBytes
                && !entry.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
                && !probe.openToAll(entry)
            if !ok { dropped += 1; continue }
            if seen.contains(entry) { continue }                // a duplicate is not a dropped entry
            if kept.count >= maxEntries || bytes + entry.utf8.count + 1 > maxBytes { dropped += 1; continue }
            seen.insert(entry)
            bytes += entry.utf8.count + 1
            kept.append(Entry(p: entry, e: probe.exists(entry)))
        }
        return (kept, dropped)
    }

    // MARK: assembling

    public static func standardFolders(home: String) -> [String] {
        [".local/bin", "bin"].map { home + "/" + $0 } + ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"]
            + [".pyenv/shims", ".rbenv/shims", ".volta/bin", ".cargo/bin", ".bun/bin", ".deno/bin", "go/bin"].map { home + "/" + $0 }
    }
    public static let systemFolders = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    /// `standard: false` (lab and tester builds): no standard folder is added, only the executable's own folder,
    /// the recorded folders (except one that holds a `briglia`) and the system's.
    public func assemble(executable: String, home: String, probe: Probe = .real, standard: Bool = true) -> String {
        var out: [String] = []
        var seen = Set<String>()
        func add(_ p: String) { if seen.insert(p).inserted { out.append(p) } }
        add((executable as NSString).deletingLastPathComponent)
        let shellNewer = (shell.at ?? Int.min) > (ran.at ?? Int.min)
        let first = shellNewer ? shell.entries : ran.entries
        let second = shellNewer ? ran.entries : shell.entries
        for e in first + second {
            // A lab or tester build: no folder that provides a bare `briglia` (the real install's command), also
            // when a stored reading holds it (a copied record, an earlier shell reading).
            if !standard, probe.providesBriglia(e.p) { continue }
            add(e.p)
        }
        if standard { for p in Self.standardFolders(home: home) where probe.exists(p) { add(p) } }
        for p in Self.systemFolders { add(p) }
        return out.joined(separator: ":")
    }

    /// An entry that existed when it was recorded no longer exists.
    public func changed(probe: Probe = .real) -> Bool {
        (ran.entries + shell.entries).contains { $0.e && !probe.exists($0.p) }
    }

    // MARK: sources

    /// Source 1a or 1b. Only a newer reading replaces a stored one.
    public mutating func recordRan(path: String, from: String, at: Int, probe: Probe = .real) {
        if let have = ran.at, have >= at { return }
        let cleaned = Self.clean(path, probe: probe)
        ran = Ran(entries: cleaned.entries, from: from, at: at)
        dropped += cleaned.dropped
    }

    /// Source 2. A reading that fails changes nothing but its own result and date.
    public mutating func recordShell(_ result: ShellReading.Result, shellPath: String, at: Int, probe: Probe = .real) {
        shell.lastTry = at
        shell.shell = shellPath
        switch result {
        case .path(let path):
            let cleaned = Self.clean(path, probe: probe)
            shell.entries = cleaned.entries
            shell.at = at
            shell.lastResult = "ok"
            dropped += cleaned.dropped
        case .failed(let why):
            shell.lastResult = why.rawValue
        }
    }

    /// The CLI's own record of the `PATH` it last ran with outside the app (`<data root>/host/last-path.json`).
    public struct CLIRecord: Codable, Equatable, Sendable {
        public var schema: Int
        public var entries: [String]
        public var at: Int
        public init(schema: Int = 1, entries: [String], at: Int) { self.schema = schema; self.entries = entries; self.at = at }
    }
}

/// The reading of the user's shell (design §1.1, source 2): only on the
/// user's press, once, without a terminal, bounded in time and in output.
public enum ShellReading {
    public enum Why: String, Sendable { case timeout, overflow, noMarkers = "no_markers", failed, unsupportedShell = "unsupported_shell" }
    public enum Result: Equatable, Sendable {
        case path(String)
        case failed(Why)
    }
    public static let limitSeconds = 10.0
    public static let maxOutput = 64 * 1024

    public static func loginShell() -> String {
        guard let pw = getpwuid(getuid()), let shell = pw.pointee.pw_shell else { return "" }
        return String(cString: shell)
    }

    public static func read(shell: String = loginShell(), home: String, baseEnvironment: [String: String],
                            limit: Double = limitSeconds) -> Result {
        let name = (shell as NSString).lastPathComponent
        guard shell.hasPrefix("/"), name == "zsh" || name == "bash" else { return .failed(.unsupportedShell) }
        let a = "BRIGLIA-PATH-\(UInt64.random(in: 0 ..< .max))-A", b = "BRIGLIA-PATH-\(UInt64.random(in: 0 ..< .max))-B"
        var env = baseEnvironment.filter { ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"].contains($0.key) }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["TERM"] = "dumb"

        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return .failed(.failed) }
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, fds[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addchdir_np(&actions, home)
        let command = "printf '%s%s%s' '\(a)' \"$PATH\" '\(b)'"
        let words: [String] = [shell, "-l", "-i", "-c", command]
        let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for p in argv + envp { free(p) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, shell, &actions, &attr, argv, envp)
        close(fds[1])
        guard rc == 0 else { close(fds[0]); return .failed(.failed) }
        defer {
            // The shell's session is ended, whatever it was doing; there is no second run.
            if pid > 1 {
                kill(-pid, SIGKILL)
                kill(pid, SIGKILL)
            }
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            close(fds[0])
        }

        let deadline = Date().addingTimeInterval(limit)
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var overflow = false
        func extracted() -> String? {
            guard let text = String(data: collected, encoding: .utf8) ?? String(data: collected, encoding: .isoLatin1),
                  let start = text.range(of: a), let end = text.range(of: b, range: start.upperBound..<text.endIndex) else { return nil }
            return String(text[start.upperBound..<end.lowerBound])
        }
        while true {
            if let path = extracted() { return .path(path) }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return .failed(.timeout) }
            var p = pollfd(fd: fds[0], events: Int16(POLLIN), revents: 0)
            let ready = poll(&p, 1, Int32(max(1, remaining * 1000)))
            if ready < 0 { if errno == EINTR { continue }; return .failed(.failed) }
            if ready == 0 { return .failed(.timeout) }
            let n = Darwin.read(fds[0], &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; return .failed(.failed) }
            if n == 0 { return overflow ? .failed(.overflow) : .failed(.noMarkers) }
            if collected.count + n > maxOutput {
                overflow = true                                 // read up to the limit, then drained and discarded
                collected.append(buffer, count: max(0, maxOutput - collected.count))
                if extracted() == nil { return .failed(.overflow) }
            } else {
                collected.append(buffer, count: n)
            }
        }
    }
}
