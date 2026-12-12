import Darwin
import Foundation
import StarterCore

/// The app's own install of the CLI (Beta B design §3.3, §3.5, §18 N1–N3): one transaction, its phase, and everything
/// it made with each item's identity. Owner-only, in the app's support folder. It is written before each step that
/// makes something, so on a later launch everything the install made is recognized as ours, and nothing else is.
public struct InstallJournal: Codable, Equatable, Sendable {
    public enum Phase: Int, Codable, Comparable, Sendable {
        /// Step 1: the Mac had no trace of Briglia.
        case started = 1
        /// Step 3 begins: the trust store may be read and made from here on (§18 N3).
        case trustIntent = 2
        /// Step 3 done: the release's sequence stored as the floor.
        case accepted = 3
        /// Step 4: the staging folder may exist from here on.
        case staging = 4
        /// Step 5: the authenticated archive's entries recorded, before anything is unpacked (§18 N2).
        case listed = 5
        /// Step 5 done: the unpacked entries' hashes recorded.
        case staged = 6
        /// Step 6 done: the staged CLI's `bundle-check` and version passed.
        case checked = 7
        /// Step 7, under the placement lock: the bundle, then the binary, renamed into place.
        case placing = 8
        /// Step 7 done: both placed, with the hashes of the staged copy.
        case placed = 9
        /// Step 8 done.
        case complete = 10

        public static func < (a: Phase, b: Phase) -> Bool { a.rawValue < b.rawValue }
    }

    /// The release this install takes, from the authenticated manifest.
    public struct Release: Codable, Equatable, Sendable {
        public var version: String
        public var sequence: Int
        public var url: String
        public var sha256: String
        public var size: Int64
    }

    /// One entry of the archive, by its path inside it.
    public struct Entry: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case file, folder }
        public var path: String
        public var kind: Kind
        /// Recorded once unpacked (§18 N2): a file's SHA-256, size and permission bits.
        public var sha256: String?
        public var size: Int64?
        public var mode: UInt16?
        /// The identity of `briglia` and of the bundle folder as unpacked: a rename keeps it, so the placed items are
        /// recognized as ours by it.
        public var identity: ItemIdentity?
    }

    /// 2 since B2a round 2: a journal of an earlier schema is an install this version did not begin (its staged
    /// release may not have every entry a release has), and is not carried on (round 2, finding 6).
    public static let currentSchema = 2
    public var schema = InstallJournal.currentSchema
    public var txn: String
    public var phase: Phase
    public var started: Date
    /// Written before the first read of the trust store: from then on the data root may exist, and is ours while it
    /// holds only the trust store's files (§18 N3).
    public var trustIntent = false
    /// Written before the staging folder is made: from then on it may exist, and is ours (empty, until its identity is
    /// recorded).
    public var stagingIntent = false
    /// Set when the install stopped for good because something not ours appeared (§3.5): a later run starts afresh, and
    /// only on a clean Mac.
    public var abandoned: Date?
    public var release: Release?
    /// `~/.local/bin` as opened at the start: everything is made, renamed and removed in this folder.
    public var binFolder: ItemIdentity?
    /// The data root the trust store made (nil until known; its intent alone makes it ours while it holds only the
    /// trust store's files, §18 N3).
    public var dataRoot: ItemIdentity?
    /// `.briglia-staging-<txn>` in `binFolder`, and `unpacked` in it (nil until made). An `unpacked` whose identity was
    /// not recorded yet is ours only while it is empty: `tar` runs only once its identity is journaled.
    public var staging: ItemIdentity?
    public var unpacked: ItemIdentity?
    /// The downloaded archive, once its signed size and SHA-256 matched (round 1, finding 3): removed only while it is
    /// that same file with that content. Before that, a file at its name in our staging folder is ours by its place.
    public var archive: ItemIdentity?
    public var entries: [Entry]?
    public var completed: Date?
    /// Set when the install completed but its staging folder could not all be removed (something not ours in it, or a
    /// changed file): what is left is not ours to remove.
    public var stagingLeft: Bool?
    /// What became of the tools once the install completed (plan §21.7; B2b round 1, note 4). nil on a complete journal:
    /// still owed, asked for again at the next launch.
    public var tools: ToolsDuty?

    public init(txn: String, started: Date) {
        self.txn = txn; self.phase = .started; self.started = started
    }

    public var stagingName: String { ".briglia-staging-" + txn }

    /// The archive's file name inside the staging folder.
    public static let archiveName = "briglia-macos-arm64.tar.gz"

    /// Whether this journal is over: a later run starts a new install (on a clean Mac only).
    public var isOver: Bool { phase == .complete || abandoned != nil }

    /// The items this transaction made, for the clean check (§3.1, "our own traces don't count"), keyed by path.
    public func owned(home: URL) -> [String: OwnedItem] {
        var ours: [String: OwnedItem] = [:]
        let bin = CLIPaths.binFolder(home: home).path
        if trustIntent {
            ours[CLIPaths.dataRoot(home: home).path] = OwnedItem(identity: dataRoot, children: CLIPaths.trustStoreNames,
                                                                  childPrefixes: [CLIPaths.trustTempPrefix], plainChildren: true)
        }
        if stagingIntent {
            ours[bin + "/" + stagingName] = OwnedItem(identity: staging, children: staging == nil ? [] : nil)
        }
        for entry in entries ?? [] where !entry.path.contains("/") {
            guard let identity = entry.identity, entry.path == CLIPaths.binaryName || entry.path == CLIPaths.bundleName else { continue }
            ours[bin + "/" + entry.path] = OwnedItem(identity: identity)
        }
        return ours
    }
}

/// The journal's file, in the app's support folder reached through no link (B2a round 2, finding 4), read without ever
/// waiting on anything but a plain file (finding 7).
public enum InstallJournalFile {
    public static let name = "cli-install.json"
    public static func url(_ paths: HostPaths) -> URL { paths.support.appendingPathComponent(name) }

    /// The support folder, opened through no link (made owner-only with `create`).
    static func support(_ paths: HostPaths, home: URL, create: Bool) -> Int32? {
        InstallFS.openFolder(paths.support.path, home: home.path, create: create)
    }

    public static func read(_ paths: HostPaths, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Stored<InstallJournal> {
        // No support folder is no journal only when the walk itself found a part missing through real folders; a link on
        // the way, or anything else, is not known (B2a round 3, finding 5).
        let folder: Int32
        switch InstallFS.openFolderChecked(paths.support.path, home: home.path, create: false) {
        case .missing: return .absent
        case .refused: return .notKnown
        case .open(let fd): folder = fd
        }
        defer { close(folder) }
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 { return errno == ENOENT ? .absent : .notKnown }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return .notKnown }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR || errno == EAGAIN { continue }; return .notKnown }
            if n == 0 { break }
            data.append(buffer, count: n)
            if data.count > 4 << 20 { return .notKnown }
        }
        guard let journal = try? JSONDecoder().decode(InstallJournal.self, from: data) else { return .notKnown }
        return .value(journal)
    }

    /// Written whole: a temporary file in the folder, flushed, renamed over, the folder flushed.
    @discardableResult
    public static func write(_ journal: InstallJournal, _ paths: HostPaths, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(journal), let folder = support(paths, home: home, create: true) else { return false }
        defer { close(folder) }
        let temp = ".\(name).\(getpid()).\(UInt32.random(in: 0 ..< .max)).tmp"
        let fd = openat(folder, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        var ok = data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 { if errno == EINTR { continue }; return false }
                offset += n
            }
            return true
        }
        ok = ok && InstallFS.sync(fd)
        if close(fd) != 0 { ok = false }
        ok = ok && renameat(folder, temp, folder, name) == 0
        if !ok { unlinkat(folder, temp, 0); return false }
        return InstallFS.sync(folder)
    }

    /// What the app's own install record says at a launch (the resume rule, design §2.6): none (absent, or complete); an
    /// install of ours that did not finish (it is carried on or undone, §3.5); one given up after interference, or of
    /// another schema (the friendly screen, with evidence, §18 N2); or not readable.
    public enum State: Equatable, Sendable { case nothing, unfinished, abandoned, notKnown }

    public static func state(_ paths: HostPaths, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> State {
        switch InstallJournalFile.read(paths, home: home) {
        case .absent: return .nothing
        case .notKnown: return .notKnown
        case .value(let journal):
            if journal.abandoned != nil || journal.schema != InstallJournal.currentSchema { return .abandoned }
            return journal.isOver ? .nothing : .unfinished
        }
    }
}

extension CLIInstaller {
    /// Whether [Check again] needs the evidence of one release (§18 N2): the app's own install stopped for interference,
    /// or it is unfinished with something of ours perhaps placed and not shown complete (B2a round 2, finding 3), or its
    /// journal cannot be read (then the evidence is asked for).
    public static func needsEvidence(_ paths: HostPaths, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        switch InstallJournalFile.read(paths, home: home) {
        case .absent: return false
        case .notKnown: return true
        case .value(let journal):
            return journal.abandoned != nil || journal.schema != InstallJournal.currentSchema || (!journal.isOver && journal.phase >= .placing)
        }
    }
}

/// Where the CLI keeps what the install touches: its defaults without XDG variables (§3.1).
public enum CLIPaths {
    public static let binaryName = "briglia"
    public static let bundleName = "briglia-cli_briglia.bundle"
    /// The archive's only other entries; they are not placed. A release holds both (its packaging step), so an archive
    /// without either is not a release's (round 1, finding 9).
    public static let otherEntries: Set<String> = ["LICENSE", "THIRD_PARTY_NOTICES.md"]
    public static let platform = "macos-arm64"
    public static let manifestURL = URL(string: "https://github.com/permaevidence/briglia-cli/releases/latest/download/manifest.sig.json")!
    /// One release's own signed manifest (its immutable release), for the evidence of §18 N2.
    public static func manifestURL(version: String) -> URL {
        URL(string: "https://github.com/permaevidence/briglia-cli/releases/download/v\(version)/manifest.sig.json")!
    }
    public static let repository = "permaevidence/briglia-cli"

    public static func binFolder(home: URL) -> URL { home.appendingPathComponent(".local/bin") }
    public static func dataRoot(home: URL) -> URL { home.appendingPathComponent(".local/share/briglia") }
    public static func trustFile(home: URL) -> URL { dataRoot(home: home).appendingPathComponent("release_trust.json") }

    /// What the trust store makes in the data root: its file and its lock; a store's temporary file starts with
    /// `trustTempPrefix`.
    public static let trustStoreNames: Set<String> = ["release_trust.json", "release_trust.json.lock"]
    public static let trustTempPrefix = ".release_trust.json.app-"
}
