import CryptoKit
import Darwin
import Foundation
import StarterCore

/// What the Installing screen shows (Beta B design §2.4): "Downloading Briglia · Checking its signature · Installing".
public enum CLIInstallStep: String, Equatable, Sendable { case downloading, checking, installing }

/// How an install ended.
public enum CLIInstallOutcome: Equatable, Sendable {
    /// Placed and settled (§3.3 step 8).
    case installed(version: String, sequence: Int)
    /// Briglia, or its predecessor, already left something on this Mac (§3.1): nothing was done. The friendly screen.
    case notClean([String])
    /// Whether the Mac is clean, or what is there now, could not be told (§18 N1): nothing more was done. The friendly
    /// screen.
    case notKnown(String)
    /// Something not ours appeared during our own install (§3.5): our staging was removed, nothing else touched. The
    /// friendly screen, whose [Check again] then needs the evidence of §18 N2.
    case interference([String])
    /// A live writer held a lock the install needs the whole wait (the shared placement lock, or this install's own
    /// journal held by another copy of the app; §2.4): try again in 30 s.
    case writerBusy
    /// A step failed; nothing of anyone else's was touched, and a retry continues or starts again. The code names it.
    case failed(String)
}

/// The CLI release this app installs at least, and the floor compiled into it (Beta B design §3.2–§3.3).
public enum CLIRelease {
    /// The CLI's own embedded release sequence at the pinned verifier commit: never accept a lower one.
    public static let compiledFloor = 134
    /// The oldest CLI this app's screens work with.
    public static let minimumVersion = "0.2.80"
    /// The setup tools' installed size, from the pack table of the CLI this app requires (v0.2.80: ripgrep, python,
    /// fonts and ffmpeg for macos-arm64), for the consent screen before the CLI exists (plan §21.3).
    public static let setupToolsBytes: Int64 = 571_441_770
    /// The free space the install asks for (plan §7.2: "about 2 GB").
    public static let neededFreeBytes: Int64 = 2_000_000_000
}

/// What the Installing screen says of an install that stopped (plan §7.3's rows).
public enum CLIInstallProblem {
    /// The engine's code, and the free space measured after it (nil: not known).
    public static func of(_ code: String, freeBytes: Int64?) -> String {
        if let free = freeBytes, free < CLIRelease.neededFreeBytes, ["download", "unpack", "folder", "journal", "trust_store", "place"].contains(code) {
            return "disk_full"
        }
        switch code {
        case "manifest_fetch", "download": return "offline"
        case "manifest_invalid", "no_platform", "too_old", "rollback", "sha256", "list", "entries", "superseded", "bundle_check", "version":
            return "refused"
        default: return "failed"
        }
    }
}

/// An installed CLI as the evidence compared it: the binary as found, the folder it is really in, and the comparison's
/// keys (the binary and every bundle entry, by path, kind, size and content).
public struct InstalledFingerprint: Equatable, Sendable {
    public var binary: String
    public var folder: String
    public var keys: Set<String>
    public init(binary: String, folder: String, keys: Set<String>) { self.binary = binary; self.folder = folder; self.keys = keys }
}

/// What [Check again] knows, after interference, about an installed CLI (§18 N2, round 1, finding 2).
public enum InstalledEvidence: Equatable, Sendable {
    /// The binary and every bundle file are, file by file, the authenticated archive of the version it reports; the
    /// adoption is bound to exactly this install (round 2, finding 2).
    case oneRelease(version: String, fingerprint: InstalledFingerprint)
    /// They are not (what differs, for the details).
    case differs([String])
    /// It could not be told (the network, a look that failed): the friendly screen stays.
    case notKnown(String)
}

/// The app's own install of the CLI (Beta B design §3.3 steps 1–8 and §3.5), on a Mac with no trace of Briglia.
/// Everything it makes is journaled first; everything is made, renamed and removed relative to folders it holds open,
/// reached through no link below the home folder; nothing of anyone else's is ever removed or written over.
public final class CLIInstaller: @unchecked Sendable {
    /// What the install needs from the world; the tests replace each part.
    struct World {
        var home: URL
        var paths: HostPaths
        var policy: ReleasePolicy
        var compiledFloor: Int
        var minimumVersion: String
        var fetchEnvelope: () async throws -> Data
        /// One release's own signed manifest (its immutable release), for the evidence of §18 N2.
        var fetchVersionEnvelope: (_ version: String) async throws -> Data
        /// Downloads `url`, at most `size` bytes (the install writes it into a file it made itself, B2a round 2,
        /// finding 1).
        var download: (_ url: URL, _ size: Int64) async throws -> Data
        var tools: ToolRun
        var processes: () -> [String]?
        var settle: TimeInterval
        var lockWait: TimeInterval
        var now: () -> Date
        /// Tests only: stops the run at a named point, as if the app were killed there (nothing is cleaned up).
        var stopAt: ((String) -> Bool)? = nil
        /// Tests only: stands in for taking the shared placement lock (as `InstallPlacementLock.acquire`), for a file
        /// system without `flock`.
        var lockAcquire: ((URL, TimeInterval) throws -> InstallPlacementLock?)? = nil
        var trustFile: URL { CLIPaths.trustFile(home: home) }
    }

    let world: World
    /// One install at a time in this app; `InstallJournalLock` covers other copies of the app.
    private static let running = NSLock()
    private static var inFlight = false
    static let unpackLimit: TimeInterval = 300
    static let checkLimit: TimeInterval = 120
    static let maxEntries = 20_000
    /// A candidate superseded by a newer acceptance is given up and the manifest fetched again, at most this often per
    /// run (round 1, finding 6).
    static let supersededRetries = 2

    init(world: World) { self.world = world }

    /// The production install: the CLI's own release channel and verifier, this user's home folder.
    public static func production(paths: HostPaths, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> CLIInstaller {
        #if DRIVER && B7_GUEST
        let base = "http://127.0.0.1:47391/cli"
        let production = ReleasePolicy.production(repository: CLIPaths.repository)
        let key = ReleaseKey(keyId: VMRun.cliID, publicKeyHex: VMRun.cliPin)!
        let policy = ReleasePolicy(keys: [key], channel: production.channel,
            artifactURLPrefix: base + "/download/v{version}/", acceptsDevVersions: true)
        precondition(policy.trustDomain != production.trustDomain &&
                     !production.keys.contains { $0.keyId == key.keyId || $0.publicKey == key.publicKey })
        func manifest(_ folder: String) async throws -> Data {
            try await BoundedHTTP.fetchData(url: URL(string: "\(base)/\(folder)/manifest.sig.json")!, maxBytes: 128 * 1024)
        }
        return CLIInstaller(world: World(home: home, paths: paths, policy: policy, compiledFloor: CLIRelease.compiledFloor,
            minimumVersion: CLIRelease.minimumVersion, fetchEnvelope: { try await manifest("latest/download") },
            fetchVersionEnvelope: { try await manifest("download/v" + $0) },
            download: { try await BoundedHTTP.fetchData(url: $0, maxBytes: Int($1), timeout: 600) },
            tools: .system, processes: CleanCheck.runningExecutables, settle: 5, lockWait: 5, now: Date.init,
            stopAt: { VMRun.interrupt("cli-" + $0); return false }))
        #else
        CLIInstaller(world: World(
            home: home, paths: paths, policy: .production(repository: CLIPaths.repository), compiledFloor: CLIRelease.compiledFloor,
            minimumVersion: CLIRelease.minimumVersion,
            fetchEnvelope: { try await BoundedHTTP.fetchData(url: CLIPaths.manifestURL, maxBytes: 128 * 1024, timeout: 60) },
            fetchVersionEnvelope: { version in
                try await BoundedHTTP.fetchData(url: CLIPaths.manifestURL(version: version), maxBytes: 128 * 1024, timeout: 60)
            },
            download: { url, size in try await BoundedHTTP.fetchData(url: url, maxBytes: Int(size), timeout: 600) },
            tools: .system, processes: CleanCheck.runningExecutables, settle: 5, lockWait: 5, now: Date.init))
        #endif
    }

    var home: URL { world.home }
    var binPath: String { CLIPaths.binFolder(home: home).path }

    /// Installs, or carries on with this app's own unfinished install (§3.5). A second run while one is under way in this
    /// app is refused (`busy`); one under way in another copy of the app is a live writer (`writerBusy`).
    public func run(progress: @escaping @Sendable (CLIInstallStep) -> Void = { _ in }) async -> CLIInstallOutcome {
        guard Self.begin() else { return .failed("busy") }
        defer { Self.end() }
        // The journal is this app's, in every copy of it: one owner covers its first read, the run and any recovery
        // (round 1, finding 10).
        let owner: InstallJournalLock
        switch InstallJournalLock.take(world.paths, home: home, wait: world.lockWait) {
        case .held(let lock): owner = lock
        case .busy: return .writerBusy
        case .failed(let why): return .notKnown(why)
        }
        defer { owner.release() }
        var outcome = await runOnce(progress)
        var retries = 0
        while outcome == .failed("superseded"), retries < Self.supersededRetries {
            retries += 1
            outcome = await runOnce(progress)
        }
        return outcome
    }

    private static func begin() -> Bool {
        running.lock(); defer { running.unlock() }
        guard !inFlight else { return false }
        inFlight = true
        return true
    }

    private static func end() { running.lock(); inFlight = false; running.unlock() }

    func runOnce(_ progress: @escaping @Sendable (CLIInstallStep) -> Void) async -> CLIInstallOutcome {
        switch InstallJournalFile.read(world.paths, home: home) {
        case .notKnown: return .notKnown("journal")
        case .value(var journal) where !journal.isOver:
            // Begun by an earlier version of the app: not carried on (B2a round 2, finding 6).
            guard journal.schema == InstallJournal.currentSchema else {
                return stopForInterference(&journal, nil, ["an install begun by an earlier version of this app"])
            }
            return await resume(journal, progress)
        case .value, .absent: return await fresh(progress)
        }
    }

    // MARK: Step 1

    func fresh(_ progress: @escaping @Sendable (CLIInstallStep) -> Void) async -> CLIInstallOutcome {
        switch CleanCheck.look(home: home, processes: world.processes) {
        case .traces(let found): return .notClean(found)
        case .notKnown(let why): return .notKnown(why)
        case .clean: break
        }
        var journal = InstallJournal(txn: UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12).description,
                                     started: world.now())
        guard save(journal) else { return .failed("journal") }
        return await fromStep2(&journal, progress)
    }

    func save(_ journal: InstallJournal) -> Bool { InstallJournalFile.write(journal, world.paths, home: home) }

    /// Tests only: true when the run is to stop here.
    func stops(_ point: String) -> Bool { world.stopAt?(point) ?? false }

    // MARK: Steps 2–3

    func fromStep2(_ journal: inout InstallJournal, _ progress: @escaping @Sendable (CLIInstallStep) -> Void) async -> CLIInstallOutcome {
        progress(.downloading)
        // Step 2: the signed manifest, authenticated by the shared verifier against the production policy.
        let raw: Data
        do { raw = try await world.fetchEnvelope() } catch { return .failed("manifest_fetch") }
        let manifest: ReleaseSigning.Manifest
        do { manifest = try ReleaseSigning.verifyEnvelope(raw, policy: world.policy, now: world.now()) } catch { return .failed("manifest_invalid") }
        guard let platform = manifest.platforms[CLIPaths.platform], let url = URL(string: platform.url) else { return .failed("no_platform") }
        guard Finder.isAtLeast(manifest.version, world.minimumVersion) else { return .failed("too_old") }
        // Step 3: the floor, read three ways before anything is downloaded; then the sequence stored as the CLI does at
        // acceptance. The intent first: from here on the trust store's folder may exist, and is ours (§18 N3).
        journal.trustIntent = true
        journal.phase = max(journal.phase, .trustIntent)
        guard save(journal) else { return .failed("journal") }
        if stops("trustIntent") { return .failed("stopped") }
        if let refusal = floorAllows(manifest.sequence) { return refusal }
        // The store makes and checks the data root through our own folder rule: below the home folder through no link,
        // and only ours (its recorded identity, or, before that, only the trust store's own plain files).
        let made = TrustRoot()
        if stops("storing") { return .failed("stopped") }
        let committed: Int
        do { committed = try trustStore(expected: journal.dataRoot, made: made).store(manifest.sequence, domain: world.policy.trustDomain) }
        catch let refused as TrustRootRefused { return stopForInterference(&journal, nil, [refused.what]) }
        catch { return .failed("trust_store") }
        if stops("stored") { return .failed("stopped") }
        if journal.dataRoot == nil, let identity = made.identity { journal.dataRoot = identity }
        // What is on disk now may be higher than this release: another writer accepted a newer one meanwhile. This
        // candidate is superseded: nothing is downloaded, and the run fetches the manifest again (round 1, finding 6).
        guard committed <= manifest.sequence else {
            guard save(journal) else { return .failed("journal") }
            return .failed("superseded")
        }
        journal.release = .init(version: manifest.version, sequence: manifest.sequence, url: url.absoluteString, sha256: platform.sha256,
                                size: platform.size)
        journal.phase = .accepted
        guard save(journal) else { return .failed("journal") }
        if stops("accepted") { return .failed("stopped") }
        return await fromStep4(&journal, progress)
    }

    /// nil when `sequence` is at least the floor (compiled and stored, read now); otherwise why not.
    func floorAllows(_ sequence: Int) -> CLIInstallOutcome? {
        let stored = ReleaseTrustStore.floor(at: world.trustFile, for: world.policy.trustDomain)
        if stored.unreadableReason != nil { return .failed("floor_unreadable") }
        let floor = max(world.compiledFloor, stored.sequence ?? 0)
        return sequence >= floor ? nil : .failed("rollback")
    }

    /// The data root the store made or checked, as it found it.
    final class TrustRoot: @unchecked Sendable { var identity: ItemIdentity? }

    /// The data root is not ours (round 1, finding 5): another writer's, a link, or holding more than the trust store.
    struct TrustRootRefused: Error { let what: String }

    /// The shared trust store, with the app's own folder rule and atomic write. `expected`: the data root's identity as
    /// the journal recorded it (nil until known).
    func trustStore(expected: ItemIdentity?, made: TrustRoot = TrustRoot()) -> ReleaseTrustStore {
        let home = self.home.path
        return ReleaseTrustStore(fileURL: world.trustFile, prepareDirectory: { _ in
            let root = try Self.openTrustRoot(home: home, expected: expected, create: true)
            made.identity = InstallFS.identity(of: root)
            close(root)
        }, writeAtomically: { data, file in
            let folder = try Self.openTrustRoot(home: home, expected: made.identity ?? expected, create: false)
            defer { close(folder) }
            let temp = CLIPaths.trustTempPrefix + String(UInt32.random(in: 0 ..< .max))
            let fd = openat(folder, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw ReleaseTrustStore.LockError(message: "cannot write \(file.path)") }
            var ok = fchmod(fd, 0o600) == 0
            ok = ok && data.withUnsafeBytes { raw -> Bool in
                var offset = 0
                while offset < raw.count {
                    let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if n < 0 { if errno == EINTR { continue }; return false }
                    offset += n
                }
                return true
            }
            ok = ok && InstallFS.sync(fd)
            if close(fd) != 0 { ok = false }
            ok = ok && renameat(folder, temp, folder, file.lastPathComponent) == 0
            if !ok { unlinkat(folder, temp, 0); throw ReleaseTrustStore.LockError(message: "cannot write \(file.path)") }
            _ = InstallFS.sync(folder)
        })
    }

    /// The data root, opened: `~/.local/share` reached through no link (made if missing, as the CLI makes it), then the
    /// data root made owner-only if absent. An existing one must be ours: the identity the journal recorded, or (not yet
    /// recorded) a folder of this user's holding only the trust store's own plain files (§18 N3). Its state file and
    /// lock must be absent or plain files: the shared store opens its lock by path, which would follow a link there.
    static func openTrustRoot(home: String, expected: ItemIdentity?, create: Bool) throws -> Int32 {
        let rootPath = home + "/.local/share/briglia"
        let share: Int32
        switch InstallFS.openBelowHome(home, [".local", "share"], create: create ? 0o755 : nil) {
        case .folder(let fd): share = fd
        case .notAFolder(let what): throw TrustRootRefused(what: what)
        case .absent: throw ReleaseTrustStore.LockError(message: "\(home)/.local/share is missing")
        case .failed(let why): throw ReleaseTrustStore.LockError(message: why)
        }
        defer { close(share) }
        var madeNow = false
        if create {
            if mkdirat(share, "briglia", 0o700) == 0 {
                _ = fchmodat(share, "briglia", 0o700, AT_SYMLINK_NOFOLLOW)
                madeNow = true
            } else if errno != EEXIST {
                throw ReleaseTrustStore.LockError(message: "cannot make \(rootPath): \(String(cString: strerror(errno)))")
            }
        }
        guard case .item(let seen) = InstallFS.look(share, "briglia") else {
            throw ReleaseTrustStore.LockError(message: "\(rootPath) is missing")
        }
        guard seen.type == UInt32(S_IFDIR), seen.owner == getuid(), let root = InstallFS.open(share, "briglia") else {
            throw TrustRootRefused(what: rootPath)
        }
        guard let id = InstallFS.identity(of: root), id == seen, expected == nil || id == expected else {
            close(root)
            throw TrustRootRefused(what: rootPath)
        }
        if !madeNow {
            guard let names = InstallFS.names(in: root) else {
                close(root)
                throw ReleaseTrustStore.LockError(message: "cannot list \(rootPath)")
            }
            for name in names {
                guard CLIPaths.trustStoreNames.contains(name) || name.hasPrefix(CLIPaths.trustTempPrefix),
                      case .item(let child) = InstallFS.look(root, name), child.type == UInt32(S_IFREG), child.owner == getuid() else {
                    close(root)
                    throw TrustRootRefused(what: rootPath)
                }
            }
        }
        return root
    }

    // MARK: Steps 4–6

    enum BinFolder {
        case folder(Int32)
        /// There is none (and none was to be made).
        case absent
        /// Not the folder this install may use: a link, a file, another user's, or not the one the install began in.
        case notOurs(String)
        case failed(String)
    }

    /// `~/.local/bin`, reached through no link below the home folder (made if missing and `create`), and, once the
    /// journal recorded it, that same folder (round 1, finding 4). Nothing is made or locked in it before this.
    func openBin(_ journal: inout InstallJournal, create: Bool) -> BinFolder {
        switch InstallFS.openBelowHome(home.path, [".local", "bin"], create: create ? 0o755 : nil) {
        case .folder(let fd):
            guard let identity = InstallFS.identity(of: fd) else { close(fd); return .failed("\(binPath): no identity") }
            if let recorded = journal.binFolder, recorded != identity {
                close(fd)
                return .notOurs("\(binPath) is not the folder the install began in")
            }
            journal.binFolder = identity
            return .folder(fd)
        case .notAFolder(let what): return .notOurs("\(what) is a link, a file or another user's folder")
        case .absent: return .absent
        case .failed(let why): return .failed(why)
        }
    }

    func fromStep4(_ journal: inout InstallJournal, _ progress: @escaping @Sendable (CLIInstallStep) -> Void) async -> CLIInstallOutcome {
        guard let release = journal.release, let url = URL(string: release.url) else { return .failed("journal") }
        let bin: Int32
        switch openBin(&journal, create: true) {
        case .folder(let fd): bin = fd
        case .notOurs(let what): return stopForInterference(&journal, nil, [what])
        case .absent, .failed: return .failed("folder")
        }
        defer { close(bin) }
        // The staging folder: its intent journaled first, then made owner-only, then its identity journaled.
        journal.stagingIntent = true
        journal.phase = .staging
        guard save(journal) else { return .failed("journal") }
        guard let staging = InstallFS.makeFolder(bin, journal.stagingName, mode: 0o700), let stagingID = InstallFS.identity(of: staging) else {
            return .failed("folder")
        }
        defer { close(staging) }
        if stops("made") { return .failed("stopped") }
        journal.staging = stagingID
        guard save(journal) else { return .failed("journal") }
        if stops("staging") { return .failed("stopped") }
        // Step 4: the archive, bounded by its signed size, written into a file the install made itself in the staging
        // folder, whose identity is journaled before its first byte (B2a round 2, finding 1); then hashed again.
        guard let archive = Self.makeFile(staging, InstallJournal.archiveName) else { return undoStaging(&journal, bin, "folder") }
        defer { close(archive) }
        guard let archiveID = InstallFS.identity(of: archive) else { return undoStaging(&journal, bin, "folder") }
        journal.archive = archiveID
        guard save(journal) else { return .failed("journal") }
        if stops("archive") { return .failed("stopped") }
        // The download is checked whole, in memory, before its first byte is written (B2a round 3, finding 1): the file
        // holds nothing until it holds the signed bytes. A write that fails, or bytes that do not read back as signed,
        // are taken out again while the install still holds the very file it made.
        do {
            let data = try await world.download(url, release.size)
            guard Int64(data.count) == release.size else { return undoStaging(&journal, bin, "download") }
            progress(.checking)
            guard Self.sha256(data) == release.sha256 else { return undoStaging(&journal, bin, "sha256") }
            guard Self.writeAll(archive, data), InstallFS.sync(archive) else {
                _ = ftruncate(archive, 0)
                return undoStaging(&journal, bin, "download")
            }
        } catch { return undoStaging(&journal, bin, "download") }
        guard let read = InstallFS.hash(archive), read.sha256 == release.sha256, read.size == release.size else {
            _ = ftruncate(archive, 0)
            return undoStaging(&journal, bin, "sha256")
        }
        // Step 5: the archive's entries, from the authenticated archive itself, journaled before anything is unpacked.
        guard lseek(archive, 0, SEEK_SET) == 0 else { return undoStaging(&journal, bin, "list") }
        guard let entries = listArchive(archive) else { return undoStaging(&journal, bin, "entries") }
        journal.entries = entries
        journal.phase = .listed
        guard save(journal) else { return .failed("journal") }
        if stops("listed") { return .failed("stopped") }
        guard let unpacked = InstallFS.makeFolder(staging, "unpacked", mode: 0o700), let unpackedID = InstallFS.identity(of: unpacked) else {
            return undoStaging(&journal, bin, "folder")
        }
        defer { close(unpacked) }
        journal.unpacked = unpackedID
        guard save(journal) else { return .failed("journal") }
        guard lseek(archive, 0, SEEK_SET) == 0, let unpackedPath = InstallFS.path(of: unpacked), InstallFS.leads(unpackedPath, to: unpackedID) else {
            return undoStaging(&journal, bin, "moved")
        }
        let ran = world.tools.run(.init(program: "/usr/bin/tar",
                                        arguments: ["-x", "-z", "-f", "-", "-C", unpackedPath, "--no-same-owner", "--no-acls", "--no-xattrs",
                                                    "--no-fflags", "--no-mac-metadata"],
                                        input: archive, limit: Self.unpackLimit))
        guard InstallFS.leads(unpackedPath, to: unpackedID) else { return undoStaging(&journal, bin, "moved") }
        guard ran.status == 0 else { return undoStaging(&journal, bin, "unpack") }
        if stops("unpacked") { return .failed("stopped") }
        _ = fchmodat(unpacked, CLIPaths.binaryName, 0o755, AT_SYMLINK_NOFOLLOW)
        // What was unpacked is exactly what was listed: plain files and folders only.
        guard let walked = InstallFS.walk(unpacked), Self.matches(walked, listed: entries) else { return undoStaging(&journal, bin, "entries") }
        journal.entries = walked
        journal.phase = .staged
        guard save(journal) else { return .failed("journal") }
        if stops("staged") { return .failed("stopped") }
        return await fromStep6(&journal, bin: bin, progress)
    }

    /// Step 6: the staged CLI checks its own bundle and names the manifest's version; its files are rechecked first.
    func fromStep6(_ journal: inout InstallJournal, bin: Int32, _ progress: @escaping @Sendable (CLIInstallStep) -> Void) async -> CLIInstallOutcome {
        progress(.checking)
        guard let release = journal.release else { return .failed("journal") }
        guard let staged = openStaged(journal, bin) else { return stopForInterference(&journal, bin, ["the staging folder changed"]) }
        defer { staged.close() }
        switch reconcile(journal, staged, bin) {
        case .notKnown(let why): return .notKnown(why)
        case .changed(let found): return stopForInterference(&journal, bin, found)
        case .intact(let spots):
            guard spots.values.allSatisfy({ $0 == .staged }) else { return stopForInterference(&journal, bin, ["placed before it was checked"]) }
        }
        guard let unpackedPath = InstallFS.path(of: staged.unpacked), InstallFS.leads(unpackedPath, to: journal.unpacked) else {
            return undoStaging(&journal, bin, "moved")
        }
        let program = unpackedPath + "/" + CLIPaths.binaryName
        let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home.path, "LANG": "C", "LC_ALL": "C"]
        let check = world.tools.run(.init(program: program, arguments: ["bundle-check"], environment: environment, limit: Self.checkLimit))
        guard check.status == 0 else { return undoStaging(&journal, bin, "bundle_check") }
        let version = world.tools.run(.init(program: program, arguments: ["--version"], environment: environment, limit: Self.checkLimit))
        guard version.status == 0, version.output.trimmingCharacters(in: .whitespacesAndNewlines) == release.version else {
            return undoStaging(&journal, bin, "version")
        }
        journal.phase = .checked
        guard save(journal) else { return .failed("journal") }
        if stops("checked") { return .failed("stopped") }
        return await fromStep7(&journal, bin: bin, progress)
    }

    // MARK: Steps 7–8

    enum PlacementLockTake {
        /// Held (nil: this folder's file system has no `flock`, so no writer can lock there; placed without it, as the
        /// CLI does).
        case held(InstallPlacementLock?)
        /// A live writer held it the whole wait.
        case busy
        /// The entry at the lock's name is not a lock file of this user's, or `~/.local/bin` moved meanwhile.
        case notOurs(String)
        case failed(String)
    }

    /// The shared placement lock in the folder `bin` holds open (round 1, finding 8): only a plain lock file of this
    /// user's, or none (the lock makes it), is used; anything else there stops the install, never as "busy".
    func takePlacementLock(_ bin: Int32) -> PlacementLockTake {
        let name = InstallPlacementLock.fileName
        let look = InstallFS.look(bin, name)
        switch look {
        case .absent: break
        case .notKnown(let e): return .failed("\(binPath)/\(name): \(String(cString: strerror(e)))")
        case .item: guard CleanCheck.isLockFile(look) else { return .notOurs("\(binPath)/\(name) is not a lock file") }
        }
        let held: InstallPlacementLock?
        do {
            let acquire = world.lockAcquire ?? { try InstallPlacementLock.acquire(in: $0, timeout: $1) }
            guard let taken = try acquire(CLIPaths.binFolder(home: home), world.lockWait) else { return .busy }
            held = taken
        } catch let failure as InstallPlacementLock.Failure where failure.lockingUnsupported {
            held = nil
        } catch {
            return .failed(error.localizedDescription)
        }
        // The lock is taken by path: that path still leads to the folder held open.
        var unused = InstallJournal(txn: "", started: Date())
        unused.binFolder = InstallFS.identity(of: bin)
        switch openBin(&unused, create: false) {
        case .folder(let fd):
            close(fd)
            return .held(held)
        case .notOurs(let what):
            held?.release()
            return .notOurs(what)
        case .absent:
            held?.release()
            return .notOurs("\(binPath) is gone")
        case .failed(let why):
            held?.release()
            return .failed(why)
        }
    }

    func fromStep7(_ journal: inout InstallJournal, bin: Int32, _ progress: @escaping @Sendable (CLIInstallStep) -> Void) async -> CLIInstallOutcome {
        progress(.installing)
        let lock: InstallPlacementLock?
        switch takePlacementLock(bin) {
        case .held(let held): lock = held
        case .busy: return .writerBusy
        case .notOurs(let what): return stopForInterference(&journal, bin, [what])
        case .failed(let why): return .notKnown(why)
        }
        // Step 7 under the lock; released once "placed" is journaled (§3.3), before the settling time.
        let stopped = place(&journal, bin: bin)
        lock?.release()
        if let stopped { return stopped }
        return await settle(&journal, bin: bin)
    }

    /// Step 7 under the placement lock: nil once both items are placed, checked and "placed" is journaled.
    func place(_ journal: inout InstallJournal, bin: Int32) -> CLIInstallOutcome? {
        guard let release = journal.release else { return .failed("journal") }
        // §3.1 again, ours excepted, and the floor read now.
        if let stop = interference(journal) { return stop }
        if let refusal = floorAllows(release.sequence) {
            guard refusal == .failed("rollback") else { return refusal }
            // Once placing has begun, a floor that rose meanwhile means this release cannot be finished: what is placed
            // stays, and the official installer is the way on (§3.5).
            if journal.phase >= .placing {
                return stopForInterference(&journal, bin, ["a newer Briglia release was accepted while this one was being placed"])
            }
            // Before placing, the candidate is superseded: our verified staging is given up and the run fetches the
            // manifest again (round 1, finding 6).
            return undoStaging(&journal, bin, "superseded")
        }
        guard let staged = openStaged(journal, bin) else { return stopForInterference(&journal, bin, ["the staging folder changed"]) }
        defer { staged.close() }
        // Every entry where this transaction has it, as recorded, before anything more is placed (round 1, finding 1).
        let spots: [String: Spot]
        switch reconcile(journal, staged, bin) {
        case .notKnown(let why): return .notKnown(why)
        case .changed(let found): return stopForInterference(&journal, bin, found)
        case .intact(let found): spots = found
        }
        if journal.phase < .placing {
            guard spots.values.allSatisfy({ $0 == .staged }) else { return stopForInterference(&journal, bin, ["placed before placing began"]) }
            journal.phase = .placing
            guard save(journal) else { return .failed("journal") }
            if stops("placing") { return .failed("stopped") }
        }
        // The bundle, then the binary: each an exclusive rename into an absent place, so a late writer is never written
        // over (§18 N2). One already placed by this transaction is not placed again.
        for name in [CLIPaths.bundleName, CLIPaths.binaryName] where spots[name] != .placed {
            if stops("renaming:" + name) { return .failed("stopped") }
            if renameatx_np(staged.unpacked, name, bin, name, UInt32(RENAME_EXCL)) != 0 {
                switch errno {
                case EEXIST: return stopForInterference(&journal, bin, ["\(binPath)/\(name)"])
                case ENOENT: return stopForInterference(&journal, bin, ["the staged \(name) is missing"])
                default: return .failed("place")
                }
            }
            if stops("placed:" + name) { return .failed("stopped") }
        }
        guard InstallFS.sync(bin), InstallFS.sync(staged.unpacked) else { return .failed("place") }
        switch reconcile(journal, staged, bin) {
        case .notKnown(let why): return .notKnown(why)
        case .changed(let found): return stopForInterference(&journal, bin, found)
        case .intact(let now):
            guard now.values.allSatisfy({ $0 == .placed }) else { return stopForInterference(&journal, bin, ["placed files changed"]) }
        }
        if journal.phase < .placed {
            journal.phase = .placed
            guard save(journal) else { return .failed("journal") }
            if stops("placed") { return .failed("stopped") }
        }
        return nil
    }

    /// Step 8, after the lock is released: a settling time, one more look, and the journal says complete.
    func settle(_ journal: inout InstallJournal, bin: Int32) async -> CLIInstallOutcome {
        guard let release = journal.release else { return .failed("journal") }
        guard Finder.isAtLeast(release.version, world.minimumVersion) else { return .failed("too_old") }
        if stops("settling") { return .failed("stopped") }
        try? await Task.sleep(nanoseconds: UInt64(world.settle * 1_000_000_000))
        if let stop = interference(journal) { return stop }
        guard let staged = openStaged(journal, bin) else { return stopForInterference(&journal, bin, ["the staging folder changed"]) }
        let settled = reconcile(journal, staged, bin)
        staged.close()
        switch settled {
        case .notKnown(let why): return .notKnown(why)
        case .changed(let found): return stopForInterference(&journal, bin, found)
        case .intact(let spots):
            guard spots.values.allSatisfy({ $0 == .placed }) else { return stopForInterference(&journal, bin, ["placed files changed"]) }
        }
        journal.phase = .complete
        journal.completed = world.now()
        guard save(journal) else { return .failed("journal") }
        if !removeStaging(journal, bin) {
            // Complete: what is left in the staging folder is not ours to remove (recorded for the details).
            journal.stagingLeft = true
            _ = save(journal)
        }
        return .installed(version: release.version, sequence: release.sequence)
    }

    // MARK: §3.5 resume

    func resume(_ saved: InstallJournal, _ progress: @escaping @Sendable (CLIInstallStep) -> Void) async -> CLIInstallOutcome {
        var journal = saved
        if journal.phase < .staging {
            // Nothing made in ~/.local/bin yet (perhaps the trust store): the clean check again, ours excepted, then
            // from the manifest again.
            if let stop = interference(journal) { return stop }
            return await fromStep2(&journal, progress)
        }
        // ~/.local/bin through no link, and the folder the install began in, before anything is made or locked in it
        // (round 1, finding 4).
        let bin: Int32
        switch openBin(&journal, create: false) {
        case .folder(let fd): bin = fd
        case .notOurs(let what): return stopForInterference(&journal, nil, [what])
        case .failed(let why): return .notKnown(why)
        case .absent:
            // No ~/.local/bin at all: nothing of ours is left there (the trust store is elsewhere), so, once nothing
            // foreign is found, from the manifest again.
            if let stop = interference(journal) { return stop }
            journal.binFolder = nil
            resetStaging(&journal)
            journal.phase = journal.trustIntent ? .accepted : .started
            guard save(journal) else { return .failed("journal") }
            return await fromStep2(&journal, progress)
        }
        defer { close(bin) }
        // With the placement lock held, what is at each journaled place is compared with the journal.
        var held: InstallPlacementLock?
        switch takePlacementLock(bin) {
        case .held(let lock): held = lock
        case .busy: return .writerBusy
        case .notOurs(let what): return stopForInterference(&journal, bin, [what])
        case .failed(let why): return .notKnown(why)
        }
        defer { held?.release() }
        if let stop = interference(journal) { return stop }
        if journal.phase < .staged {
            // Interrupted before or inside the unpacking: our staging removed entry by entry, on the evidence the journal
            // holds, then from the manifest again. Something not ours left in it is the other writer's (§3.5).
            guard removeStaging(journal, bin) else {
                return stopForInterference(&journal, bin, ["the staging folder holds something that is not ours"])
            }
            resetStaging(&journal)
            journal.phase = .accepted
            guard save(journal) else { return .failed("journal") }
            held?.release(); held = nil
            return await fromStep2(&journal, progress)
        }
        // A previous app could accept a release that still meets the sequence floor but is now
        // too old. Check before running even its staged bundle-check or finishing a placement.
        guard let release = journal.release else { return .failed("journal") }
        let tooOld = !Finder.isAtLeast(release.version, world.minimumVersion)
        if journal.phase < .placing || tooOld {
            guard let staged = openStaged(journal, bin) else { return stopForInterference(&journal, bin, ["the staging folder changed"]) }
            let now = reconcile(journal, staged, bin)
            staged.close()
            switch now {
            case .notKnown(let why): return .notKnown(why)
            case .changed(let found): return stopForInterference(&journal, bin, found)
            case .intact(let spots):
                // Only a wholly staged release can be discarded and fetched again. As for a
                // raised floor, never undo or overwrite anything already placed.
                guard spots.values.allSatisfy({ $0 == .staged }) else {
                    let reason = tooOld ? "the placed Briglia release is too old for this app" : "placed before placing began"
                    return stopForInterference(&journal, bin, [reason])
                }
            }
            if tooOld { return undoStaging(&journal, bin, "superseded") }
            held?.release(); held = nil
            return await fromStep6(&journal, bin: bin, progress)
        }
        // Placing or placed: the floor re-read first (§18 N2), every entry reconciled, then the rest placed and checked;
        // the lock released before the settling time.
        progress(.installing)
        let stopped = place(&journal, bin: bin)
        held?.release(); held = nil
        if let stopped { return stopped }
        return await settle(&journal, bin: bin)
    }

    // MARK: Helpers

    /// Something not ours where the install works (§3.1 again, ours excepted): our staging removed, the journal over.
    func interference(_ journal: InstallJournal) -> CLIInstallOutcome? {
        var j = journal
        let staging = binPath + "/" + journal.stagingName
        var ownFolders = [staging]
        if let real = realpath(staging, nil) { ownFolders.append(String(cString: real)); free(real) }
        switch CleanCheck.look(home: home, ours: journal.owned(home: home), processes: world.processes, ownFolders: ownFolders) {
        case .clean: return nil
        case .notKnown(let why): return .notKnown(why)
        case .traces(let found):
            var unused = journal
            switch openBin(&unused, create: false) {
            case .folder(let fd):
                defer { close(fd) }
                return stopForInterference(&j, fd, found)
            default:
                return stopForInterference(&j, nil, found)
            }
        }
    }

    /// §3.5: nothing of the other writer's undone; our staging removed (only what is ours in it); the trust store kept.
    func stopForInterference(_ journal: inout InstallJournal, _ bin: Int32?, _ found: [String]) -> CLIInstallOutcome {
        if let bin, journal.binFolder == InstallFS.identity(of: bin) { removeStaging(journal, bin) }
        journal.abandoned = world.now()
        _ = save(journal)
        return .interference(found)
    }

    func resetStaging(_ journal: inout InstallJournal) {
        journal.stagingIntent = false
        journal.staging = nil
        journal.unpacked = nil
        journal.archive = nil
        journal.entries = nil
    }

    /// A step failed before placing: our staging removed, and the journal back to "accepted", so a retry fetches a fresh
    /// manifest. A staging folder that cannot all be removed holds something that is not ours: the install stops there
    /// (§3.5), rather than failing the same way on every retry.
    func undoStaging(_ journal: inout InstallJournal, _ bin: Int32, _ code: String) -> CLIInstallOutcome {
        guard removeStaging(journal, bin) else {
            return stopForInterference(&journal, bin, ["the staging folder holds something that is not ours"])
        }
        resetStaging(&journal)
        journal.phase = .accepted
        _ = save(journal)
        return .failed(code)
    }

    /// Our staging folder removed entry by entry (§18 N2), each only on the evidence the journal holds for it (round 1,
    /// finding 3): the folder itself by its recorded identity, or, before that was recorded, only while empty; the
    /// archive by its recorded identity and content, or by its place before that; `unpacked` by its recorded identity,
    /// or only while empty; its entries as `InstallFS.removeRecorded` says. Anything else, and the folders holding it,
    /// stay. True when it is gone.
    @discardableResult
    func removeStaging(_ journal: InstallJournal, _ bin: Int32) -> Bool {
        guard journal.stagingIntent else { return true }
        let there: ItemIdentity
        switch InstallFS.look(bin, journal.stagingName) {
        case .absent: return true
        case .notKnown: return false
        case .item(let id): there = id
        }
        // A folder whose identity was not recorded yet is not shown to be ours, empty or not (B2a round 3, finding 2): it
        // stays, and the install stops at the friendly screen.
        guard let made = journal.staging, made == there else { return false }
        guard there.type == UInt32(S_IFDIR), there.owner == getuid(), let staging = InstallFS.open(bin, journal.stagingName) else { return false }
        defer { close(staging) }
        guard InstallFS.identity(of: staging) == there else { return false }
        var gone = removeArchive(journal, staging)
        gone = removeUnpacked(journal, staging) && gone
        guard gone, unlinkat(bin, journal.stagingName, AT_REMOVEDIR) == 0 || errno == ENOENT else { return false }
        _ = InstallFS.sync(bin)
        return true
    }

    /// The archive in our staging folder: only the file the install made (its identity, journaled before its first byte),
    /// and only while what it holds is shown to be the install's (B2a round 3, finding 1): nothing yet (the download is
    /// written in one go, after it arrived whole), or exactly the signed archive (its signed size and SHA-256). Anything
    /// else in it (bytes restored in place, a write cut short) is not shown to be ours, and stays.
    func removeArchive(_ journal: InstallJournal, _ staging: Int32) -> Bool {
        let name = InstallJournal.archiveName
        switch InstallFS.look(staging, name) {
        case .absent: return true
        case .notKnown: return false
        case .item(let id):
            guard let recorded = journal.archive, id == recorded else { return false }
            let fd = openat(staging, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return errno == ENOENT }
            let read = InstallFS.identity(of: fd) == recorded ? InstallFS.hash(fd) : nil
            close(fd)
            guard let read else { return false }
            let empty = read.size == 0
            let signed = journal.release.map { read.sha256 == $0.sha256 && read.size == $0.size } ?? false
            guard empty || signed else { return false }
            return unlinkat(staging, name, 0) == 0 || errno == ENOENT
        }
    }

    /// SHA-256 of bytes in memory, as hex.
    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// A new plain file `name` in `folder` (it must not exist), owner-only, opened for reading and writing.
    static func makeFile(_ folder: Int32, _ name: String) -> Int32? {
        let fd = openat(folder, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        _ = fchmod(fd, 0o600)
        return fd
    }

    /// All of `data` written to `fd` from its start.
    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        guard lseek(fd, 0, SEEK_SET) == 0 else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 { if errno == EINTR { continue }; return false }
                offset += n
            }
            return true
        }
    }

    /// `unpacked` and its recorded entries.
    func removeUnpacked(_ journal: InstallJournal, _ staging: Int32) -> Bool {
        switch InstallFS.look(staging, "unpacked") {
        case .absent: return true
        case .notKnown: return false
        case .item(let id):
            guard id.type == UInt32(S_IFDIR), id.owner == getuid() else { return false }
            // Without a recorded identity nothing shows `unpacked` is ours, empty or not (B2a round 3, finding 2).
            guard let recorded = journal.unpacked, id == recorded, let unpacked = InstallFS.open(staging, "unpacked") else { return false }
            defer { close(unpacked) }
            guard InstallFS.identity(of: unpacked) == recorded else { return false }
            // Recorded with identities once the unpack finished. Before that, nothing in it shows it is ours: an entry
            // found there stays (and so does the staging folder: the install stops at the friendly screen).
            guard InstallFS.removeRecorded(unpacked, journal.entries ?? []) else { return false }
            return unlinkat(staging, "unpacked", AT_REMOVEDIR) == 0 || errno == ENOENT
        }
    }

    /// The staging folder and its `unpacked`, open.
    struct Staged {
        let staging: Int32
        let unpacked: Int32
        func close() { Darwin.close(staging); Darwin.close(unpacked) }
    }

    /// The staging folder and its `unpacked`, opened through no link and checked against the journal.
    func openStaged(_ journal: InstallJournal, _ bin: Int32) -> Staged? {
        guard let staging = InstallFS.open(bin, journal.stagingName) else { return nil }
        guard InstallFS.identity(of: staging) == journal.staging, let unpacked = InstallFS.open(staging, "unpacked") else { close(staging); return nil }
        guard InstallFS.identity(of: unpacked) == journal.unpacked else { close(staging); close(unpacked); return nil }
        return Staged(staging: staging, unpacked: unpacked)
    }

    /// Where a placed item is.
    enum Spot: Equatable { case staged, placed }

    /// What `reconcile` found.
    enum Reconciled: Equatable {
        /// Every recorded entry, where this transaction has it, unchanged; each placed item's spot.
        case intact([String: Spot])
        /// Something differs (the details say what).
        case changed([String])
        /// A look failed.
        case notKnown(String)
    }

    /// Every recorded entry, wherever this transaction has it now (§18 N2; round 1, finding 1): `briglia` and the bundle
    /// each in exactly one of `unpacked` and `~/.local/bin`, with its recorded identity; every file and folder, wherever
    /// it is, with the recorded path, kind, size, permission bits and SHA-256; and the staging folder holding nothing
    /// but the archive and `unpacked`.
    func reconcile(_ journal: InstallJournal, _ staged: Staged, _ bin: Int32) -> Reconciled {
        guard let recorded = journal.entries else { return .notKnown("journal") }
        // The recorded release has every entry a release has, each of its kind (B2a round 2, finding 6).
        guard Self.layoutComplete(recorded) else { return .changed(["the staged release is not a complete release"]) }
        let stagingPath = binPath + "/" + journal.stagingName
        guard let top = InstallFS.names(in: staged.staging) else { return .notKnown("\(stagingPath) could not be read") }
        let foreign = top.filter { $0 != InstallJournal.archiveName && $0 != "unpacked" }.sorted()
        if !foreign.isEmpty { return .changed(foreign.map { stagingPath + "/" + $0 }) }
        var now: [InstallJournal.Entry]
        switch InstallFS.walkChecked(staged.unpacked) {
        case .entries(let all): now = all
        case .wrongKind(let path): return .changed(["\(stagingPath)/unpacked/\(path)"])
        case .unreadable: return .notKnown("\(stagingPath)/unpacked could not be read")
        }
        var spots: [String: Spot] = [:]
        for name in [CLIPaths.bundleName, CLIPaths.binaryName] {
            guard let ours = recorded.first(where: { $0.path == name })?.identity else { return .notKnown("journal") }
            switch (InstallFS.look(staged.unpacked, name), InstallFS.look(bin, name)) {
            case (.item(let s), .absent) where s == ours:
                spots[name] = .staged
            case (.absent, .item(let p)) where p == ours:
                spots[name] = .placed
                // The placed item's contents, as the tools' start reads them too (B2b round 1, finding 2).
                switch placedWalk(bin, name, identity: p) {
                case .entries(let found): now += found
                case .changed(let what): return .changed(what)
                case .notKnown(let why): return .notKnown(why)
                }
            case (.notKnown, _), (_, .notKnown):
                return .notKnown("\(name) could not be looked at")
            case (.absent, .absent):
                return .changed(["the staged \(name) is missing"])
            default:
                return .changed(["\(binPath)/\(name)"])
            }
        }
        return Self.same(now, recorded) ? .intact(spots) : .changed(["the staged files changed"])
    }

    /// Two walks agree on every path, kind, size, mode and hash (identities of nested items are not compared).
    static func same(_ a: [InstallJournal.Entry], _ b: [InstallJournal.Entry]) -> Bool {
        func key(_ e: InstallJournal.Entry) -> String { "\(e.path)|\(e.kind.rawValue)|\(e.sha256 ?? "")|\(e.size ?? -1)|\(e.mode ?? 0)" }
        return Set(a.map(key)) == Set(b.map(key)) && a.count == b.count
    }

    /// The authenticated archive's listing, read from its start twice: `tar -t` for the names (`validEntries`), then
    /// `tar -tv` for each entry's kind, line for line. Only plain files and folders pass, so a link, a hard link, a
    /// device, a FIFO or a socket is refused before anything is unpacked: an unpack that differs from its listing leaves
    /// entries nothing shows are ours, and those stay (B2a round 2, finding 1). nil otherwise.
    func listArchive(_ archive: Int32) -> [InstallJournal.Entry]? {
        let names = world.tools.run(.init(program: "/usr/bin/tar", arguments: ["-t", "-z", "-f", "-"], input: archive, limit: Self.unpackLimit))
        guard names.status == 0, let entries = Self.validEntries(names.output), lseek(archive, 0, SEEK_SET) == 0 else { return nil }
        let kinds = world.tools.run(.init(program: "/usr/bin/tar", arguments: ["-t", "-v", "-z", "-f", "-"], input: archive,
                                          limit: Self.unpackLimit))
        guard kinds.status == 0, Self.plainKinds(kinds.output, entries), lseek(archive, 0, SEEK_SET) == 0 else { return nil }
        return entries
    }

    /// A verbose listing (`tar -tv`, one line per entry in archive order, each starting with the entry's mode string)
    /// that shows exactly `entries`' kinds: `-` for a file (and not " link to " another entry), `d` for a folder.
    static func plainKinds(_ verbose: String, _ entries: [InstallJournal.Entry]) -> Bool {
        let lines = verbose.split(separator: "\n", omittingEmptySubsequences: true)
        guard lines.count == entries.count else { return false }
        for (line, entry) in zip(lines, entries) {
            switch (line.first, entry.kind) {
            case ("-", .file): guard !line.contains(" link to ") else { return false }
            case ("d", .folder): break
            default: return false
            }
        }
        return true
    }

    /// The archive's listing (`tar -t`), checked: relative paths with no `.`, `..` or empty part; at the top only
    /// `briglia` (a file), the bundle (a folder) and the two text files, all four present (a release's packaging makes
    /// each); nothing else. nil otherwise.
    static func validEntries(_ listing: String) -> [InstallJournal.Entry]? {
        var entries: [InstallJournal.Entry] = []
        var seen = Set<String>()
        for line in listing.split(separator: "\n", omittingEmptySubsequences: true) {
            var path = String(line)
            if path.hasPrefix("./") { path.removeFirst(2) }
            let folder = path.hasSuffix("/")
            if folder { path.removeLast() }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !path.isEmpty, !path.hasPrefix("/"), path.utf8.count <= 1024,
                  !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
            let top = String(parts[0])
            switch top {
            case CLIPaths.binaryName: guard parts.count == 1, !folder else { return nil }
            case CLIPaths.bundleName: guard parts.count > 1 || folder else { return nil }
            default: guard CLIPaths.otherEntries.contains(top), parts.count == 1, !folder else { return nil }
            }
            guard seen.insert(path).inserted else { return nil }
            entries.append(.init(path: path, kind: folder ? .folder : .file))
        }
        guard entries.count <= maxEntries, seen.contains(CLIPaths.binaryName), CLIPaths.otherEntries.isSubset(of: seen),
              seen.contains(where: { $0 == CLIPaths.bundleName || $0.hasPrefix(CLIPaths.bundleName + "/") }) else { return nil }
        return entries
    }

    /// Every entry a release has, each of its kind: `briglia` a file, the bundle a folder, `LICENSE` and
    /// `THIRD_PARTY_NOTICES.md` files; nothing else at the top.
    static func layoutComplete(_ entries: [InstallJournal.Entry]) -> Bool {
        var top: [String: InstallJournal.Entry.Kind] = [:]
        for entry in entries where !entry.path.contains("/") { top[entry.path] = entry.kind }
        var wanted: [String: InstallJournal.Entry.Kind] = [CLIPaths.binaryName: .file, CLIPaths.bundleName: .folder]
        for other in CLIPaths.otherEntries { wanted[other] = .file }
        return top == wanted
    }

    /// What was unpacked is exactly the listing: each listed path with its kind, and folders the listing implies.
    static func matches(_ walked: [InstallJournal.Entry], listed: [InstallJournal.Entry]) -> Bool {
        var expected: [String: InstallJournal.Entry.Kind] = [:]
        for entry in InstallFS.withImpliedFolders(listed) where expected[entry.path] == nil { expected[entry.path] = entry.kind }
        guard walked.count == expected.count else { return false }
        for entry in walked where expected[entry.path] != entry.kind { return false }
        guard walked.first(where: { $0.path == CLIPaths.binaryName })?.kind == .file,
              walked.first(where: { $0.path == CLIPaths.bundleName })?.kind == .folder else { return false }
        return true
    }

    // MARK: §18 N2: [Check again] after interference

    private enum EvidenceRelease {
        case verified(ReleaseSigning.Manifest, ReleaseSigning.Manifest.Platform, URL)
        case refused(InstalledEvidence)
    }

    private static func evidenceRelease(_ raw: Data, version: String, policy: ReleasePolicy, now: Date,
                                        compiledFloor: Int, floor: @autoclosure () -> ReleaseTrustStore.Floor) -> EvidenceRelease {
        let manifest: ReleaseSigning.Manifest
        do { manifest = try ReleaseSigning.verifyEnvelope(raw, policy: policy, now: now) }
        catch { return .refused(.differs(["the release \(version) is not a signed Briglia release"])) }
        guard manifest.version == version else { return .refused(.differs(["the signed release \(version) names \(manifest.version)"])) }
        guard let platform = manifest.platforms[CLIPaths.platform], let url = URL(string: platform.url) else {
            return .refused(.differs(["the release \(version) has no macOS build"]))
        }
        let stored = floor()
        if let why = stored.unreadableReason { return .refused(.notKnown("the update record could not be read: \(why)")) }
        guard manifest.sequence >= max(compiledFloor, stored.sequence ?? 0) else {
            return .refused(.differs(["the release \(version) is older than one already accepted"]))
        }
        return .verified(manifest, platform, url)
    }

    static func matchesArchive(_ data: Data, platform: ReleaseSigning.Manifest.Platform) -> Bool {
        Int64(data.count) == platform.size && sha256(data) == platform.sha256
    }

    #if arch(arm64) && !LAB && !DRIVER
    // Independent of installer instances, including their test worlds and download closures.
    static func offlineRelease(_ envelope: Data, archive: Data, version: String) -> ReleaseSigning.Manifest? {
        let policy = ReleasePolicy.production(repository: CLIPaths.repository)
        guard case .verified(let manifest, let platform, _) = evidenceRelease(
            envelope, version: version, policy: policy, now: Date(), compiledFloor: CLIRelease.compiledFloor,
            floor: CLIProofFiles.floor(home: FileManager.default.homeDirectoryForCurrentUser)),
              matchesArchive(archive, platform: platform) else { return nil }
        return manifest
    }
    #endif

    /// The evidence [Check again] needs after interference (§18 N2): the release the binary reports, fetched and
    /// verified as in steps 2–5 (its own signed manifest under the production policy, at least the floor, its archive by
    /// signed size and SHA-256, exactly the CLI's entries), unpacked into a scratch folder of the app's own, and compared,
    /// file by file, with the installed binary and every file of the bundle beside it. Nothing outside the app's own
    /// support folder is written; the floor is read, not stored (the installer that placed this release stored it).
    public func evidence(binary: String, version: String) async -> InstalledEvidence {
        let raw: Data
        do { raw = try await world.fetchVersionEnvelope(version) } catch { return .notKnown("the release \(version) could not be fetched") }
        let platform: ReleaseSigning.Manifest.Platform
        let url: URL
        switch Self.evidenceRelease(raw, version: version, policy: world.policy, now: world.now(),
                                    compiledFloor: world.compiledFloor,
                                    floor: ReleaseTrustStore.floor(at: world.trustFile, for: world.policy.trustDomain)) {
        case .refused(let result): return result
        case .verified(_, let build, let location): platform = build; url = location
        }
        // The archive, in a scratch folder of the app's own (its support folder reached through no link). Everything the
        // evidence makes there is recorded as it is made, and only that is removed afterwards (B2a round 2, finding 1).
        guard let support = InstallJournalFile.support(world.paths, home: home, create: true) else { return .notKnown("the app's folder could not be opened") }
        defer { close(support) }
        let name = "cli-evidence-" + String(UInt32.random(in: 0 ..< .max), radix: 16)
        guard let scratch = InstallFS.makeFolder(support, name, mode: 0o700), let scratchID = InstallFS.identity(of: scratch) else {
            return .notKnown("a scratch folder could not be made")
        }
        var made: [InstallJournal.Entry] = []
        defer {
            close(scratch)
            Self.removeScratch(support, name, scratchID, made)
        }
        guard let archive = Self.makeFile(scratch, InstallJournal.archiveName), let archiveID = InstallFS.identity(of: archive) else {
            return .notKnown("a scratch file could not be made")
        }
        defer { close(archive) }
        // Recorded as made, empty: a check that fails before its bytes are written leaves it empty, and it is removed
        // (round 3, note on the evidence's scratch folder); bytes are written only once checked whole in memory.
        made.append(.init(path: InstallJournal.archiveName, kind: .file, sha256: Self.sha256(Data()), size: 0, mode: 0o600, identity: archiveID))
        do {
            let data = try await world.download(url, platform.size)
            guard Self.matchesArchive(data, platform: platform) else {
                return .differs(["the release \(version) did not download as signed"])
            }
            guard Self.writeAll(archive, data) else { _ = ftruncate(archive, 0); return .notKnown("a scratch file could not be written") }
        } catch { return .notKnown("the release \(version) could not be downloaded") }
        guard let read = InstallFS.hash(archive), read.sha256 == platform.sha256, read.size == platform.size, lseek(archive, 0, SEEK_SET) == 0 else {
            _ = ftruncate(archive, 0)
            return .differs(["the release \(version) did not download as signed"])
        }
        made[0].sha256 = read.sha256; made[0].size = read.size; made[0].mode = read.mode
        guard let entries = listArchive(archive) else { return .differs(["the release \(version) is not the CLI's archive"]) }
        guard let unpacked = InstallFS.makeFolder(scratch, "unpacked", mode: 0o700), let unpackedID = InstallFS.identity(of: unpacked) else {
            return .notKnown("a scratch folder could not be made")
        }
        defer { close(unpacked) }
        made.append(.init(path: "unpacked", kind: .folder, mode: 0o700, identity: unpackedID))
        guard lseek(archive, 0, SEEK_SET) == 0, let unpackedPath = InstallFS.path(of: unpacked), InstallFS.leads(unpackedPath, to: unpackedID) else {
            return .notKnown("the scratch folder moved")
        }
        let ran = world.tools.run(.init(program: "/usr/bin/tar",
                                        arguments: ["-x", "-z", "-f", "-", "-C", unpackedPath, "--no-same-owner", "--no-acls", "--no-xattrs",
                                                    "--no-fflags", "--no-mac-metadata"],
                                        input: archive, limit: Self.unpackLimit))
        guard ran.status == 0, InstallFS.leads(unpackedPath, to: unpackedID), let walked = InstallFS.walk(unpacked),
              Self.matches(walked, listed: entries) else {
            return .notKnown("the release \(version) could not be unpacked")
        }
        made += walked.map { var e = $0; e.path = "unpacked/" + e.path; return e }
        // File by file: the binary's content, and every bundle entry (path, kind, size, content), nothing more or less.
        guard let installed = Self.fingerprint(binary: binary) else { return .notKnown("\(binary) could not be read") }
        let release = Self.keys(walked)
        let differs = installed.keys.symmetricDifference(release).map { installed.folder + "/" + String($0.split(separator: "|")[0]) }
        return differs.isEmpty ? .oneRelease(version: version, fingerprint: installed) : .differs(Array(Set(differs)).sorted())
    }

    /// The comparison's keys: the binary and every bundle entry, by path, kind, size and content.
    static func keys(_ entries: [InstallJournal.Entry]) -> Set<String> {
        Set(entries.filter { $0.path == CLIPaths.binaryName || $0.path.hasPrefix(CLIPaths.bundleName + "/") }
            .map { "\($0.path)|\($0.kind.rawValue)|\($0.sha256 ?? "")|\($0.size ?? -1)" })
    }

    /// The installed CLI at `binary` (a fixed place may be a link: followed for the binary only) and the bundle beside
    /// it, as the evidence compares them; nil when it cannot be read. Taken again before adoption: an install that changed
    /// since its evidence is not adopted (B2a round 2, finding 2).
    public static func fingerprint(binary: String) -> InstalledFingerprint? {
        guard let real = realpath(binary, nil) else { return nil }
        let realBinary = String(cString: real)
        free(real)
        let folderPath = (realBinary as NSString).deletingLastPathComponent
        let folder = Darwin.open(folderPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { return nil }
        defer { close(folder) }
        guard let h = InstallFS.hash(folder, (realBinary as NSString).lastPathComponent) else { return nil }
        var entries: [InstallJournal.Entry] = [.init(path: CLIPaths.binaryName, kind: .file, sha256: h.sha256, size: h.size)]
        if let bundle = InstallFS.open(folder, CLIPaths.bundleName) {
            defer { close(bundle) }
            switch InstallFS.walkChecked(bundle, prefix: CLIPaths.bundleName) {
            case .entries(let inner): entries += inner
            case .wrongKind(let path): entries.append(.init(path: path, kind: .file, sha256: "not a plain file or folder"))
            case .unreadable: return nil
            }
        }
        return InstalledFingerprint(binary: binary, folder: folderPath, keys: keys(entries))
    }

    /// The evidence's scratch folder, by its identity: only what the evidence recorded as it made it is removed (by
    /// identity and content); anything else there, and the folder with it, stays.
    static func removeScratch(_ support: Int32, _ name: String, _ identity: ItemIdentity, _ made: [InstallJournal.Entry]) {
        guard case .item(let there) = InstallFS.look(support, name), there == identity, let scratch = InstallFS.open(support, name) else { return }
        defer { close(scratch) }
        guard InstallFS.identity(of: scratch) == identity, InstallFS.removeRecorded(scratch, made) else { return }
        _ = unlinkat(support, name, AT_REMOVEDIR)
    }
}

/// The app's own install journal, held by one process at a time (round 1, finding 10): its first read, the run and any
/// recovery. Another copy of the app holding it is a live writer (`writerBusy`). Its file is made in the support folder
/// reached through no link (round 2, finding 4).
final class InstallJournalLock {
    enum Taken {
        case held(InstallJournalLock)
        case busy
        case failed(String)
    }

    private var fd: Int32
    private init(fd: Int32) { self.fd = fd }
    deinit { release() }

    static let name = "cli-install.lock"
    static func url(_ paths: HostPaths) -> URL { paths.support.appendingPathComponent(name) }

    static func take(_ paths: HostPaths, home: URL, wait: TimeInterval) -> Taken {
        guard let support = InstallJournalFile.support(paths, home: home, create: true) else {
            return .failed("the app's folder could not be reached through no link")
        }
        defer { close(support) }
        let fd = openat(support, name, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .failed("the install's lock could not be opened: \(String(cString: strerror(errno)))") }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { close(fd); return .failed("the install's lock is not a plain file") }
        let deadline = Date().addingTimeInterval(wait)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return .held(InstallJournalLock(fd: fd)) }
            let code = errno
            if code == EINTR { continue }
            guard code == EWOULDBLOCK else {
                close(fd)
                return .failed("the install's lock could not be taken: \(String(cString: strerror(code)))")
            }
            if Date() >= deadline { close(fd); return .busy }
            usleep(50_000)
        }
    }

    func release() {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }
}
