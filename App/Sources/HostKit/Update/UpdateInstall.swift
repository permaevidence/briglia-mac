import Foundation
import StarterCore
import Security

/// Why an update could not be staged (design §8.5 "On [Update]" steps 2–4). The window says only "The update could
/// not be installed. Your current version keeps working."; the code is for the log.
public enum UpdateInstallFailure: Error, Equatable, Sendable {
    /// The owner-only staging folder beside the installed app could not be made.
    case staging(String)
    /// The zip did not arrive whole: the transport's failure, or `size`, or `sha256`.
    case download(String)
    /// The zip did not unpack into exactly the one app bundle.
    case unpack(String)
    /// The staged app failed one of its checks (`info`, `bundle_id`, `version`, `bundle_version`, `codesign`,
    /// `requirement_app`, `requirement_starter`, `cdhash_app`, `cdhash_starter`, `notarization`).
    case staged(String)

    public var code: String {
        switch self {
        case .staging(let why): return "staging:" + why
        case .download(let why): return "download:" + why
        case .unpack(let why): return "unpack:" + why
        case .staged(let why): return "staged:" + why
        }
    }
}

/// A staging that failed, and its folder if that could not be removed: it stays in `update-staging`, unlocked, and the
/// next cleanup removes it (`UpdateStaging.cleanUp`).
public struct UpdateStageFailure: Error, Equatable, Sendable {
    public let why: UpdateInstallFailure
    public let leftover: URL?
    public init(why: UpdateInstallFailure, leftover: URL?) { self.why = why; self.leftover = leftover }
}

/// The programs a staged copy is unpacked and checked with: only what every Mac has (`ditto`, `codesign`, `spctl`),
/// never developer tools. Each runs with a fixed environment and no input, and is bounded in time by its own end: past
/// the limit it gets SIGTERM, then SIGKILL, and the run counts as failed. What it prints is drained apart from that,
/// up to 1 MiB of each stream.
public struct UpdateTools: Sendable {
    public typealias Ran = (status: Int32, output: String, errors: String)
    /// Its exit status, standard output and standard error; status -1 when it could not run or did not end in time.
    public var run: @Sendable (_ program: String, _ arguments: [String], _ limit: TimeInterval) -> Ran

    var signature: @Sendable (URL, String) -> (satisfies: Bool, cdhash: String?) = {
        UpdateStagedCheck.signature($0, requirement: $1)
    }

    public init(run: @escaping @Sendable (_ program: String, _ arguments: [String], _ limit: TimeInterval) -> Ran) { self.run = run }

    public static let system = UpdateTools { program, arguments, limit in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "LC_ALL": "C"]
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do { try process.run() } catch { return (-1, "", "") }
        let output = PipeReader(out.fileHandleForReading), errors = PipeReader(err.fileHandleForReading)
        var late = false
        if ended.wait(timeout: .now() + limit) == .timedOut {
            late = true
            process.terminate()
            if ended.wait(timeout: .now() + 5) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = ended.wait(timeout: .now() + 5)
            }
        }
        // What it printed: a pipe something it started still holds open is not waited for long.
        _ = output.done.wait(timeout: .now() + 2)
        _ = errors.done.wait(timeout: .now() + 2)
        if late || process.isRunning { return (-1, output.text, errors.text) }
        return (process.terminationStatus, output.text, errors.text)
    }

    /// Reads a pipe to its end on a thread of its own, keeping at most 1 MiB.
    final class PipeReader: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var data = Data()
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }

        init(_ handle: FileHandle) {
            Thread.detachNewThread { [self] in
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    lock.lock()
                    if data.count < 1 << 20 { data.append(chunk.prefix((1 << 20) - data.count)) }
                    lock.unlock()
                }
                done.signal()
            }
        }
    }
}

/// An app staged for the swap (§8.6): checked, in a staging folder of ours that it holds locked until it is discarded.
public struct StagedUpdate: Equatable, Sendable {
    public let staging: UpdateStaging
    public let app: URL
    public let manifest: AppManifest
    public var folder: URL { staging.folder }

    public init(staging: UpdateStaging, app: URL, manifest: AppManifest) { self.staging = staging; self.app = app; self.manifest = manifest }

    public static func == (a: StagedUpdate, b: StagedUpdate) -> Bool { a.folder == b.folder && a.app == b.app && a.manifest == b.manifest }

    /// The staged copy removed, and its lock released; false when something of it is still there (then it is a
    /// leftover, which the next cleanup removes).
    @discardableResult
    public func discard() -> Bool {
        let gone = staging.remove()
        staging.release()
        return gone
    }
}

/// The staging folders of ours (§8.5 step 3): each a `briglia-update-XXXXXX` folder inside `update-staging`, which is in
/// the app's support folder, owner-only, and must be on the installed app's volume.
///
/// Everything here goes through folder descriptors, never through a path that could lead elsewhere: `update-staging` is
/// opened part by part with no link below the user's home folder; a staging folder is made, opened, written and removed
/// relative to descriptors held from then on; and removing one first checks that the entry is still the folder that was
/// made (its device and inode). The system's tools take a path: before and after each, the path is checked to lead,
/// through no link, to that same folder. Whoever stages holds an exclusive lock on the folder's `.lock` while the folder
/// is in use. A folder whose lock is free, or which has no lock file at all and is older than a few minutes, is a
/// leftover of a staging that ended; the window and the starter remove such folders when they clean up. Nothing outside
/// `update-staging` is ever touched, and no list of paths is kept anywhere.
public final class UpdateStaging: @unchecked Sendable {
    public static let prefix = "briglia-update-"
    public static let lockName = ".lock"
    /// A folder without a lock file is left alone this long (its staging may be making the lock right now).
    public static let unlockedGrace: TimeInterval = 300

    /// The folder, by path, for the tools that unpack and check it.
    public let folder: URL
    let name: String
    let device: Int64
    let inode: UInt64
    private let guardLock = NSLock()
    private var rootFD: Int32
    private let createdRoot: PlacementObject?
    private var folderFD: Int32
    private var lockFD: Int32
    /// Once the swap's exchange begins, the folder is the transaction's (its record keeps it until the transaction ends):
    /// discarding the staged copy no longer removes it (B6 part 2b-ii-a round 1, finding 3).
    private var transferred = false
    /// Tests can advance the decision clock after both opens have returned.
    var afterExchangeOpen: ((Int32, Int32) -> Void)?

    init(folder: URL, name: String, device: Int64, inode: UInt64, rootFD: Int32, folderFD: Int32, lockFD: Int32,
         createdRoot: PlacementObject? = nil) {
        self.createdRoot = createdRoot
        self.folder = folder; self.name = name; self.device = device; self.inode = inode
        self.rootFD = rootFD; self.folderFD = folderFD; self.lockFD = lockFD
    }

    /// A stand-in that holds nothing and removes nothing (tests of the window).
    public convenience init(standIn folder: URL) {
        self.init(folder: folder, name: folder.lastPathComponent, device: -1, inode: 0, rootFD: -1, folderFD: -1, lockFD: -1)
    }

    deinit { release() }

    /// The lock given up (the folder may then be cleaned up), and the descriptors closed.
    public func release() {
        guardLock.lock(); defer { guardLock.unlock() }
        for fd in [lockFD, folderFD, rootFD] where fd >= 0 { close(fd) }
        lockFD = -1; folderFD = -1; rootFD = -1
    }

    /// A new file `name` in the folder, for a download.
    func target(_ name: String) -> DownloadTarget { DownloadTarget(folder: folderFD, name: name) }

    /// A file of the folder removed (by its name in the folder, never through a link).
    func unlink(_ name: String) { _ = unlinkat(folderFD, name, 0) }

    /// The names in `sub`, a folder inside the staging folder (nil: not a real folder, or unreadable).
    func names(in sub: String) -> [String]? {
        let fd = openat(folderFD, sub, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return Self.names(in: fd)
    }

    /// Whether `sub/item` inside the staging folder is a real folder.
    func isFolder(_ sub: String, _ item: String) -> Bool {
        let fd = openat(folderFD, sub, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        return fstatat(fd, item, &st, AT_SYMLINK_NOFOLLOW) == 0 && st.st_mode & S_IFMT == S_IFDIR
    }

    /// From the swap's exchange on, the folder is the transaction's.
    func transferToTransaction() {
        guardLock.lock(); defer { guardLock.unlock() }
        transferred = true
    }

    /// The swap's exchange (§8.6): `name` in `unpacked` and the installed app trade places in one rename, relative to
    /// the held staging folder and the installed app's folder. Both are on one volume (checked when the folder was made).
    func exchangeUnpacked(_ name: String, with installed: URL, intoEmptyPath: Bool = false,
                          beforeRename: () -> Bool = { true }) -> ExchangeResult {
        guardLock.lock(); defer { guardLock.unlock() }
        guard folderFD >= 0 else { return .failed }
        let unpacked = openat(folderFD, "unpacked", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard unpacked >= 0 else { return .failed }
        defer { close(unpacked) }
        let parent = open(installed.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { return .failed }
        defer { close(parent) }
        afterExchangeOpen?(unpacked, parent)
        return Self.swapEntries(unpacked, name, parent, installed.lastPathComponent, intoEmptyPath: intoEmptyPath,
                                beforeRename: beforeRename)
    }

    /// Flushes a folder (tests make it fail, B6 part 2b-ii-a round 1, finding 8).
    nonisolated(unsafe) static var syncFolder: (Int32) -> Bool = { fd in fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 }

    /// Two entries trade places in one rename (`RENAME_SWAP`), relative to their folders; then both folders are flushed.
    /// `unsure` when the rename happened and a flush failed: not surely lasting.
    static func swapEntries(_ a: Int32, _ nameA: String, _ b: Int32, _ nameB: String, intoEmptyPath: Bool = false,
                            beforeRename: () -> Bool = { true }) -> ExchangeResult {
        let flags = intoEmptyPath ? UInt32(RENAME_EXCL) : UInt32(RENAME_SWAP)
        guard beforeRename() else { return .expired }
        guard renameatx_np(a, nameA, b, nameB, flags) == 0 else { return .failed }
        let first = syncFolder(a), second = syncFolder(b)
        return first && second ? .done : .unsure
    }

    /// The staging folder a swap's record keeps (§8.6): by its name and by its device and inode, so that it is kept also
    /// under another spelling of its name (round 2, finding 3: a case-only change on a case-insensitive volume).
    struct Kept: Codable, Equatable, Sendable { let name: String; let device: Int64; let inode: UInt64 }

    /// The number of the disk that an open folder is on now. macOS gives the disks new numbers at each start of the Mac, and
    /// a record outlives a restart, so a recorded number is compared with nothing: a recorded item has its inode and is on
    /// the disk of the folder it has to be in, just opened.
    static func disk(of folder: Int32) -> Int64? {
        var st = stat()
        return fstat(folder, &st) == 0 ? Int64(st.st_dev) : nil
    }

    /// The staging folder kept by a swap's record (§8.6): while the transaction is unfinished, and once it is damaged.
    /// nil when there is none; `.notKnown` when the record cannot be read (then cleanup does nothing at all).
    static func protectedByTransaction(_ paths: HostPaths) -> Stored<Kept> {
        switch UpdateTransactionFile.read(paths) {
        case .absent: return .absent
        case .notKnown: return .notKnown
        case .value(let t):
            // After "complete" only the window's final identity check may remove a remaining previous copy.
            // Once a newer copy was put in by hand, the old starter may still run from it.
            guard t.protectsStaging || t.phase == .complete || t.overtaken == true else { return .absent }
            guard !t.stagingName.isEmpty else { return .notKnown }
            return .value(Kept(name: t.stagingName, device: t.stagingDevice, inode: t.stagingInode))
        }
    }

    /// The folder's path still leads, through no link below the home folder, to the folder that was made.
    public func stillHere() -> Bool {
        guard device >= 0, let fd = Self.openFolder(folder.path) else { return false }
        defer { close(fd) }
        var st = stat()
        return fstat(fd, &st) == 0 && Int64(st.st_dev) == device && UInt64(st.st_ino) == inode
    }

    /// The staging folder removed, relative to the `update-staging` it was made in, and only while the entry there is
    /// still the folder that was made. True when nothing of it is left. Once the folder is a swap transaction's, nothing
    /// is removed here: true only when the transaction already removed it.
    public func remove() -> Bool {
        guardLock.lock(); defer { guardLock.unlock() }
        guard rootFD >= 0 else { return false }
        if transferred {
            var st = stat()
            return fstatat(rootFD, name, &st, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
        }
        return Self.removeTree(rootFD, name, expect: (device, inode))
    }

    public static func root(_ paths: HostPaths) -> URL { paths.support.appendingPathComponent("update-staging") }

    /// Opens the folder at `path`, following no link below the user's home folder (the home folder itself, and what is
    /// above it, are where the system keeps them); a path outside the home folder may have no link at all. With
    /// `create`, the last part alone is made (0700) when it is missing. nil otherwise.
    static func openFolder(_ path: String, create: Bool = false,
                           home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                           didCreate: (Int32, String) -> Void = { _, _ in }) -> Int32? {
        let all = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        guard path.hasPrefix("/"), !all.isEmpty, !all.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        var fd: Int32
        var parts: [String]
        if home.count > 1, path.hasPrefix(home + "/") {
            fd = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            parts = String(path.dropFirst(home.count + 1)).split(separator: "/").map(String.init)
        } else {
            fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            parts = all
        }
        guard fd >= 0 else { return nil }
        for (i, part) in parts.enumerated() {
            var next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0, errno == ENOENT, create, i == parts.count - 1, mkdirat(fd, part, 0o700) == 0 {
                didCreate(fd, part)
                // Ours: owner-only and usable whatever the umask.
                _ = fchmodat(fd, part, 0o700, AT_SYMLINK_NOFOLLOW)
                next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            close(fd)
            guard next >= 0 else { return nil }
            fd = next
        }
        return fd
    }

    /// `update-staging`, opened (and made, with `create`) through no link; it must be this user's and owner-only.
    static func openRoot(_ paths: HostPaths, create: Bool) -> Int32? {
        openRoot(root(paths), create: create)
    }

    static func openRoot(_ folder: URL, create: Bool, didCreate: (Int32, String) -> Void = { _, _ in }) -> Int32? {
        guard let fd = openFolder(folder.path, create: create, didCreate: didCreate) else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_mode & 0o077 == 0 else { close(fd); return nil }
        return fd
    }

    /// A new staging folder, locked by this process.
    public static func make(_ paths: HostPaths, beside installed: URL) -> Result<UpdateStaging, UpdateInstallFailure> {
        make(in: root(paths), beside: installed)
    }

    /// The support folder may be on a different volume. A placement stages beside its destination,
    /// outside the ordinary updater's sweep, even when the destination does not exist yet.
    static func placementRoot(_ installed: URL) -> URL {
        installed.deletingLastPathComponent().appendingPathComponent(".briglia-placement-\(getuid())", isDirectory: true)
    }

    /// Only after a move. Keep the root descriptor open for the identity check and let
    /// the kernel refuse a nonempty directory or a link, including a late substitution.
    func removeEmptyPlacementRoot(for installed: URL, parent: Int32) {
        guardLock.lock(); defer { guardLock.unlock() }
        let name = Self.placementRoot(installed).lastPathComponent
        guard let createdRoot, createdRoot != .absent, !transferred, rootFD >= 0,
              PlacementObject.entry(rootFD, ".") == createdRoot,
              PlacementObject.entry(parent, name) == createdRoot else { return }
        _ = unlinkat(parent, name, AT_REMOVEDIR)
    }

    static func make(in root: URL, beside installed: URL) -> Result<UpdateStaging, UpdateInstallFailure> {
        var createdRoot: PlacementObject?
        guard let rootFD = openRoot(root, create: true, didCreate: { createdRoot = PlacementObject.entry($0, $1) }) else {
            return .failure(.staging("mode"))
        }
        var here = stat(), there = stat()
        guard stat(installed.path, &here) == 0, fstat(rootFD, &there) == 0, here.st_dev == there.st_dev else {
            close(rootFD)
            return .failure(.staging("volume"))
        }
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        for _ in 0 ..< 16 {
            let name = prefix + String((0 ..< 6).map { _ in letters.randomElement()! })
            if mkdirat(rootFD, name, 0o700) != 0 {
                if errno == EEXIST { continue }
                close(rootFD)
                return .failure(.staging("folder"))
            }
            _ = fchmodat(rootFD, name, 0o700, AT_SYMLINK_NOFOLLOW)
            let folderFD = openat(rootFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            var st = stat()
            guard folderFD >= 0, fstat(folderFD, &st) == 0, st.st_uid == getuid(), st.st_mode & 0o077 == 0 else {
                if folderFD >= 0 { close(folderFD) }
                _ = removeTree(rootFD, name)
                close(rootFD)
                return .failure(.staging("mode"))
            }
            let lockFD = openat(folderFD, lockName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lockFD >= 0, fchmod(lockFD, 0o600) == 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
                if lockFD >= 0 { close(lockFD) }
                close(folderFD)
                _ = removeTree(rootFD, name, expect: (Int64(st.st_dev), UInt64(st.st_ino)))
                close(rootFD)
                return .failure(.staging("lock"))
            }
            return .success(UpdateStaging(folder: root.appendingPathComponent(name), name: name, device: Int64(st.st_dev),
                                          inode: UInt64(st.st_ino), rootFD: rootFD, folderFD: folderFD, lockFD: lockFD,
                                          createdRoot: createdRoot))
        }
        close(rootFD)
        return .failure(.staging("folder"))
    }

    /// Removes every staging folder of ours that nobody holds. Returns how many are left (nil: `update-staging` is not
    /// ours to look in, or an updater holds `update.lock` now, and nothing was touched). The decision and the removals
    /// are made holding `update.lock`, so a swap's record is never read before an updater writes it and acted on after
    /// (B6 part 2b-ii-a round 1, finding 2).
    @discardableResult
    public static func cleanUp(_ paths: HostPaths, now: Date = Date()) -> Int? {
        // update.lock, in the support folder reached through no link (nothing is made through a link), and only when no
        // updater holds it.
        guard let support = openFolder(paths.support.path) else { return nil }
        defer { close(support) }
        let updateLock = openat(support, paths.updateLock.lastPathComponent, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard updateLock >= 0 else { return nil }
        defer { close(updateLock) }
        guard flock(updateLock, LOCK_EX | LOCK_NB) == 0 else { return nil }
        defer { _ = flock(updateLock, LOCK_UN) }
        guard let rootFD = openRoot(paths, create: false) else {
            // Nothing to clean only when the support folder is reached through no link and update-staging is surely
            // absent in it; anything else (a link on the way, another owner) is not ours to look in.
            guard let parent = openFolder(paths.support.path) else { return nil }
            defer { close(parent) }
            var st = stat()
            return fstatat(parent, "update-staging", &st, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT ? 0 : nil
        }
        defer { close(rootFD) }
        // The staging folder of an unfinished swap holds the other copy: never taken. Without its record, nothing is.
        let protected: Kept?
        switch protectedByTransaction(paths) {
        case .notKnown: return nil
        case .absent: protected = nil
        case .value(let kept): protected = kept
        }
        let retained = UpdateTransactionFile.read(paths).value?.retained ?? []
        guard let names = names(in: rootFD) else { return nil }
        var left = 0
        for name in names where name.hasPrefix(prefix) && name.count == prefix.count + 6 {
            if name == protected?.name { left += 1; continue }
            var st = stat()
            // Not looked at: what cannot be looked at stays.
            guard fstatat(rootFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { left += 1; continue }
            if retained.contains(where: { $0.name == name || $0.inode == UInt64(st.st_ino) }) {
                left += 1
                continue
            }
            // The kept folder under another spelling of its name is kept too.
            if let protected, UInt64(st.st_ino) == protected.inode { left += 1; continue }
            // Ours only: a real folder of this user that nobody else can enter (a restored folder of that name is not).
            guard st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid(), st.st_mode & 0o077 == 0 else {
                left += 1
                continue
            }
            let entryFD = openat(rootFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard entryFD >= 0 else { left += 1; continue }
            var opened = stat()
            let same = fstat(entryFD, &opened) == 0 && opened.st_dev == st.st_dev && opened.st_ino == st.st_ino
            let lockFD = same ? openat(entryFD, lockName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) : -1
            // Only a lock file that is surely not there lets the age decide; any other failure to open it keeps the folder.
            let noLock = same && lockFD < 0 && errno == ENOENT
            var removable = false
            if lockFD >= 0 {
                // Free: its staging has ended (it is removed below while the lock is held here).
                removable = flock(lockFD, LOCK_EX | LOCK_NB) == 0
            } else if noLock {
                // No lock file at all: only once it is clearly old.
                removable = now.timeIntervalSince1970 - Double(st.st_mtimespec.tv_sec) > unlockedGrace
            }
            // Removed only while the entry is still the folder whose lock was looked at.
            if !(removable && removeTree(rootFD, name, expect: (Int64(st.st_dev), UInt64(st.st_ino)))) { left += 1 }
            if lockFD >= 0 { close(lockFD) }
            close(entryFD)
        }
        return left
    }

    /// Removes `name` in the folder `parent` and everything in it, through descriptors only: a link is removed as a link,
    /// never followed, and a folder inside that we own is made writable by us before its entries are removed. With
    /// `expect`, only a folder with that device and inode is removed. True when nothing is left there.
    static func removeTree(_ parent: Int32, _ name: String, expect: (Int64, UInt64)? = nil) -> Bool {
        var st = stat()
        guard fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        if let expect, Int64(st.st_dev) != expect.0 || UInt64(st.st_ino) != expect.1 { return false }
        guard st.st_mode & S_IFMT == S_IFDIR else {
            guard expect == nil else { return false }
            return unlinkat(parent, name, 0) == 0 || errno == ENOENT
        }
        // A folder of ours that its owner cannot read or enter (unpacked that way): made usable through its parent,
        // never through a link, before it is opened.
        if st.st_uid == getuid(), st.st_mode & 0o700 != 0o700 { _ = fchmodat(parent, name, 0o700, AT_SYMLINK_NOFOLLOW) }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        // The folder opened is the one looked at.
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == st.st_dev, opened.st_ino == st.st_ino else { close(fd); return false }
        if opened.st_uid == getuid() { _ = fchmod(fd, 0o700) }
        var ok = true
        if let children = names(in: fd) {
            for child in children where !removeTree(fd, child) { ok = false }
        } else {
            ok = false
        }
        close(fd)
        guard ok else { return false }
        return unlinkat(parent, name, AT_REMOVEDIR) == 0 || errno == ENOENT
    }

    /// The names in the folder `fd` (its own descriptor is left open).
    /// nil also when the listing ended with an error: a partial listing is never taken for the whole folder.
    static func names(in fd: Int32) -> [String]? {
        let copy = dup(fd)
        guard copy >= 0, let dir = fdopendir(copy) else { if copy >= 0 { close(copy) }; return nil }
        defer { closedir(dir) }
        // A copy of a descriptor shares its position: from the start, whatever an earlier listing read.
        rewinddir(dir)
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readEntry(dir) else { return errno == 0 ? names : nil }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
    }

    /// Reads the next entry of a folder (tests make it fail part way).
    nonisolated(unsafe) static var readEntry: (UnsafeMutablePointer<DIR>) -> UnsafeMutablePointer<dirent>? = { readdir($0) }
}

/// §8.5 "On [Update]" steps 2–4 for a release a bound check has just named current: download its zip, unpack it beside
/// the installed app, and check the staged copy. Nothing is replaced here (the swap is §8.6). On any failure the
/// staging folder is removed; if that fails, the failure names it, to be removed later.
public struct UpdateInstaller: Sendable {
    public let policy: UpdatePolicy
    public let transport: UpdateTransport
    public let tools: UpdateTools
    /// The installed app: its volume holds the staging folder, so the swap is a rename.
    public let installed: URL
    /// The running build's `CFBundleVersion`: the staged one must be above it.
    public let runningBundleVersion: Int
    /// The app's support folder: `update-staging` is in it.
    public let paths: HostPaths
    /// Removes a staging folder of ours (tests make it fail).
    public var remove: @Sendable (UpdateStaging) -> Bool = { $0.remove() }

    public init(policy: UpdatePolicy, transport: UpdateTransport, tools: UpdateTools, installed: URL, runningBundleVersion: Int, paths: HostPaths) {
        self.policy = policy; self.transport = transport; self.tools = tools; self.installed = installed
        self.runningBundleVersion = runningBundleVersion; self.paths = paths
    }

    public static let unpackLimit: TimeInterval = 300
    public static let checkLimit: TimeInterval = 120

    public func stage(_ manifest: AppManifest) async -> Result<StagedUpdate, UpdateStageFailure> {
        let staging: UpdateStaging
        switch UpdateStaging.make(paths, beside: installed) {
        case .success(let s): staging = s
        case .failure(let why): return .failure(UpdateStageFailure(why: why, leftover: nil))
        }
        let folder = staging.folder
        func fail(_ why: UpdateInstallFailure) -> Result<StagedUpdate, UpdateStageFailure> {
            let removed = remove(staging)
            staging.release()
            return .failure(UpdateStageFailure(why: why, leftover: removed ? nil : folder))
        }
        // Step 2: the zip named by the manifest, bounded by its signed size, with its SHA-256, written into the folder
        // through its descriptor.
        let zipName = policy.zipName(manifest.version)
        let zip = folder.appendingPathComponent(zipName)
        switch await transport.download(manifest.zip.url, to: staging.target(zipName), maxBytes: manifest.zip.size,
                                        redirectHosts: policy.manifestRedirectHosts) {
        case .failure(let f): return fail(.download(f.rawValue))
        case .success(let d):
            guard d.bytes == manifest.zip.size else { return fail(.download("size")) }
            guard d.sha256 == manifest.zip.sha256 else { return fail(.download("sha256")) }
        }
        // Step 3: unpacked into the owner-only folder: exactly the one app bundle, a real folder. The tool takes a path,
        // so the path is checked to lead to our folder before and after it runs.
        let unpacked = folder.appendingPathComponent("unpacked")
        guard staging.stillHere() else { return fail(.staging("moved")) }
        let unpackedOK = tools.run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path], Self.unpackLimit).status == 0
        guard staging.stillHere() else { return fail(.staging("moved")) }
        guard unpackedOK else { return fail(.unpack("ditto")) }
        staging.unlink(zipName)
        let app = unpacked.appendingPathComponent(policy.appBundleName)
        guard staging.names(in: "unpacked") == [policy.appBundleName], staging.isFolder("unpacked", policy.appBundleName)
        else { return fail(.unpack("contents")) }
        // Step 4: the staged copy's checks, and the path still leads to what was checked.
        let why = UpdateStagedCheck.check(app: app, manifest: manifest, policy: policy, runningBundleVersion: runningBundleVersion, tools: tools)
        guard staging.stillHere() else { return fail(.staging("moved")) }
        if let why { return fail(.staged(why)) }
        return .success(StagedUpdate(staging: staging, app: app, manifest: manifest))
    }
}

/// §8.5 step 4: the staged app is this release of this app, signed by us, notarized, and newer than what runs.
public enum UpdateStagedCheck {
    /// The starter inside the bundle (the background item's program, §4).
    public static let starterPath = "Contents/MacOS/BrigliaHost"
    /// The largest Info.plist read.
    public static let maxInfoBytes = 1 << 20

    /// nil when every check passes; otherwise the first that failed.
    public static func check(app: URL, manifest: AppManifest, policy: UpdatePolicy, runningBundleVersion: Int, tools: UpdateTools) -> String? {
        verify(app, manifest: manifest, policy: policy, tools: tools) { $0 > runningBundleVersion }
    }

    /// For a self-copy the bundle version has to stay exactly the same. Only an ordinary update must
    /// be newer.
    static func verify(_ app: URL, manifest: AppManifest?, policy: UpdatePolicy, tools: UpdateTools,
                       versionAllowed: (Int) -> Bool) -> String? {
        guard let data = info(app),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return "info" }
        guard plist["CFBundleIdentifier"] as? String == policy.bundleID else { return "bundle_id" }
        guard let version = plist["CFBundleShortVersionString"] as? String, !version.isEmpty,
              manifest == nil || version == manifest?.version else { return "version" }
        guard let text = plist["CFBundleVersion"] as? String, text.allSatisfy(\.isASCII), text.allSatisfy(\.isNumber),
              let bundleVersion = Int(text), versionAllowed(bundleVersion) else { return "bundle_version" }
        return signatures(app, manifest: manifest, policy: policy, tools: tools, assess: true)
    }

    /// The installed copy can be older. Its health needs both requirements and a deep verification,
    /// without any comparison to this build's release or a fresh Gatekeeper assessment.
    static func signatures(_ app: URL, manifest: AppManifest?, policy: UpdatePolicy, tools: UpdateTools, assess: Bool) -> String? {
        // The whole bundle's signatures, as the system's own tool sees them.
        guard tools.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], UpdateInstaller.checkLimit).status == 0 else { return "codesign" }
        // Each executable: its designated requirement, and its CDHash as the manifest records it.
        let appSignature = tools.signature(app, policy.appRequirement)
        guard appSignature.satisfies else { return "requirement_app" }
        let starterSignature = tools.signature(app.appendingPathComponent(starterPath), policy.starterRequirement)
        guard starterSignature.satisfies else { return "requirement_starter" }
        if let manifest {
            guard appSignature.cdhash == manifest.appCDHash else { return "cdhash_app" }
            guard starterSignature.cdhash == manifest.starterCDHash else { return "cdhash_starter" }
        }
        // Notarized: offline, the ticket stapled to the app answers. spctl's structured verdict, its source exactly.
        if assess && policy.requireNotarization {
            let assessed = tools.run("/usr/sbin/spctl", ["--assess", "--type", "execute", "--raw", app.path], UpdateInstaller.checkLimit)
            guard assessed.status == 0, notarized(assessed.output) else { return "notarization" }
        }
        return nil
    }

    /// `Contents/Info.plist` of the staged bundle, opened through no link at any step, a regular file of at most
    /// `maxInfoBytes`, read without ever waiting on anything but the file (nil otherwise).
    static func info(_ app: URL) -> Data? {
        let bundle = open(app.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard bundle >= 0 else { return nil }
        defer { close(bundle) }
        let contents = openat(bundle, "Contents", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard contents >= 0 else { return nil }
        defer { close(contents) }
        let fd = openat(contents, "Info.plist", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= maxInfoBytes else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while data.count <= maxInfoBytes {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { return data }
            data.append(buffer, count: n)
        }
        return nil
    }

    /// spctl's `--raw` verdict: accepted, and its authority's source is exactly "Notarized Developer ID".
    static func notarized(_ raw: String) -> Bool {
        guard let plist = (try? PropertyListSerialization.propertyList(from: Data(raw.utf8), format: nil)) as? [String: Any],
              plist["assessment:verdict"] as? Bool == true,
              let authority = plist["assessment:authority"] as? [String: Any],
              authority["assessment:authority:source"] as? String == "Notarized Developer ID" else { return false }
        return true
    }

    /// Whether the code at `url` is validly signed and satisfies `requirement`, and its CDHash (lowercase hex).
    public static func signature(_ url: URL, requirement: String) -> (satisfies: Bool, cdhash: String?) {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return (false, nil) }
        var req: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess, let req else { return (false, nil) }
        let flags = SecCSFlags(rawValue: UInt32(kSecCSStrictValidate) | UInt32(kSecCSCheckAllArchitectures))
        let satisfies = SecStaticCodeCheckValidity(code, flags, req) == errSecSuccess
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)), &info) == errSecSuccess,
              let dict = info as? [String: Any], let unique = dict[kSecCodeInfoUnique as String] as? Data else { return (satisfies, nil) }
        return (satisfies, unique.map { String(format: "%02x", $0) }.joined())
    }
}
