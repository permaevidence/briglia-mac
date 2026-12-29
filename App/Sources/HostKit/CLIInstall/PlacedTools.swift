import Darwin
import Foundation
import StarterCore

/// The release an install of this app's own completed (Beta B design §3.3 step 8): the tools are asked of it only
/// (B2b round 1, finding 2).
public struct PlacedRelease: Codable, Equatable, Sendable {
    public var version: String
    public var sequence: Int
    public init(version: String, sequence: Int) { self.version = version; self.sequence = sequence }
}

/// What starting a `setup-api` operation on the CLI this app's install placed found (B2b round 1, finding 2).
public enum PlacedStart: Equatable, Sendable {
    /// The release the journal completed is in place, unchanged, and the operation was started on its binary, under the
    /// placement lock.
    case started
    /// A live writer held the placement lock the whole wait: nothing was started.
    case busy
    /// What is in place is not what the journal completed (an install over it, a changed file, `~/.local/bin` moved),
    /// or the journal is not that complete install: nothing was started.
    case changed([String])
    /// A look failed, or the child could not be started: nothing was started.
    case notKnown(String)
}

/// What the app still owes of the tools after its own install completed (plan §21.7). The CLI records the setup layer
/// as wanted before it asks for any pack; once it has, Briglia's first start finishes whatever is left, so the app's
/// part ends there.
public enum ToolsDuty: String, Codable, Equatable, Sendable {
    /// The CLI said it recorded the setup layer as wanted (`marked`).
    case marked
    /// The install changed after it completed (an update or a reinstall over it, found by a later launch): the tools
    /// are that install's own business, as for any install the app adopts.
    case handedOver = "handed_over"
}

/// A `setup-api` child of this app's own (plan §21.7): the app ends it at a normal quit; a child that outlives a crash
/// of the app finishes or fails by itself.
public protocol SetupChildHandle: AnyObject, Sendable {
    /// Waits for the child to end (bounded) and returns its one reply object (nil: none, or the limit was reached and
    /// the child ended).
    func waitForReply() -> [String: Any]?
    /// A normal quit of the app: the child is asked to end (SIGTERM). The CLI finishes or undoes its own pack work.
    func end()
}

/// The production child: `briglia setup-api <operation>` with the request on stdin and its reply on stdout.
public final class SetupChild: SetupChildHandle, @unchecked Sendable {
    private let process: Process
    private let out: Pipe
    private let limit: TimeInterval
    private let maxBytes: Int

    private init(process: Process, out: Pipe, limit: TimeInterval, maxBytes: Int) {
        self.process = process; self.out = out; self.limit = limit; self.maxBytes = maxBytes
    }

    /// Started now (nil: it could not be). The request is written to its stdin before this returns.
    public static func start(executable: String, operation: String, body: [String: Any], environment: [String: String],
                             limit: TimeInterval = 3600, maxBytes: Int = 1 << 20) -> SetupChild? {
        guard let input = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["setup-api", operation]
        process.environment = environment
        let out = Pipe(), stdin = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = stdin
        do { try process.run() } catch { return nil }
        // A child that ends before it reads its request never kills the app with SIGPIPE.
        let writer = stdin.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? writer.write(contentsOf: input)
        try? writer.close()
        return SetupChild(process: process, out: out, limit: limit, maxBytes: maxBytes)
    }

    public func waitForReply() -> [String: Any]? {
        var collected = Data()
        let group = DispatchGroup()
        group.enter()
        let reader = out.fileHandleForReading, maxBytes = self.maxBytes
        DispatchQueue.global().async {
            while let chunk = try? reader.read(upToCount: 65536), !chunk.isEmpty {
                if collected.count < maxBytes { collected.append(chunk.prefix(maxBytes - collected.count)) }
            }
            group.leave()
        }
        // One limit for all of it, as `Spawn.capture`: a child that closes its output and never ends is given up too.
        let deadline = Date().addingTimeInterval(limit)
        func giveUp() -> [String: Any]? {
            process.terminate()
            usleep(200_000)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            _ = group.wait(timeout: .now() + 2)
            return nil
        }
        if group.wait(timeout: .now() + limit) == .timedOut { return giveUp() }
        while process.isRunning {
            if Date() >= deadline { return giveUp() }
            usleep(10_000)
        }
        return (try? JSONSerialization.jsonObject(with: collected)) as? [String: Any]
    }

    public func end() {
        if process.isRunning { process.terminate() }
    }
}

/// A start of the tools under way (B2b round 2, note): the child, once made, is kept here at once, so a normal quit ends
/// it even before the window has it; a child made after the quit is ended as soon as it is made.
public final class ToolsLaunch: @unchecked Sendable {
    private let lock = NSLock()
    private var child: SetupChildHandle?
    private var ended = false
    private var underWay = true
    private let over = DispatchSemaphore(value: 0)
    public init() {}
    /// The app quits: a start that sees this makes no child.
    public var isEnded: Bool { lock.lock(); defer { lock.unlock() }; return ended }
    /// The child was made.
    public func made(_ made: SetupChildHandle) {
        lock.lock()
        underWay = false
        guard !ended else { lock.unlock(); made.end(); over.signal(); return }
        child = made
        lock.unlock()
        over.signal()
    }
    /// The start ended with no child.
    public func finished() {
        lock.lock()
        underWay = false
        lock.unlock()
        over.signal()
    }
    /// The app quits: the child, if one is made within `limit` seconds, is ended (B2b round 3, note: the app does not go
    /// away while a child is being made, and a start that sees the quit makes none).
    public func end(waiting limit: TimeInterval) {
        lock.lock()
        ended = true
        let made = child
        let waiting = underWay
        lock.unlock()
        if let made { return made.end() }
        if waiting { _ = over.wait(timeout: .now() + limit) }
    }
}

private extension InstallJournal {
    // A previous app may have completed an install below this app's minimum.
    var supportedRelease: Release? {
        guard let release, Finder.isAtLeast(release.version, CLIRelease.minimumVersion) else { return nil }
        return release
    }
}

extension CLIInstaller {
    /// Starts an operation on the CLI this app's own completed install placed (B2b round 1, finding 2), and on nothing
    /// else: the journal is complete for `release` and was never given up; `~/.local/bin` is the folder it recorded;
    /// and, under the shared placement lock, the binary and the bundle there are the items it placed, with every path,
    /// kind, size, mode and hash it recorded. `start` gets the binary's path while the lock is still held, so the child
    /// is made under it (the lock's file is not inherited); the lock is released once `start` returns.
    public func startPlaced(_ release: PlacedRelease, _ start: (String) -> Bool) -> PlacedStart {
        var journal: InstallJournal
        switch InstallJournalFile.read(world.paths, home: home) {
        case .notKnown: return .notKnown("journal")
        case .absent: return .changed(["no install of this app's is recorded"])
        case .value(let saved): journal = saved
        }
        // A journal of another schema needs the evidence of one release (§18 N2), as at the look for Briglia (B2b round 2,
        // note): it never vouches for what is placed.
        guard journal.schema == InstallJournal.currentSchema, journal.phase == .complete, journal.abandoned == nil,
              let recorded = journal.supportedRelease, recorded.version == release.version, recorded.sequence == release.sequence else {
            return .changed(["no supported, completed install of release \(release.version) is recorded"])
        }
        let bin: Int32
        switch openBin(&journal, create: false) {
        case .folder(let fd): bin = fd
        case .notOurs(let what): return .changed([what])
        case .absent: return .changed(["\(binPath) is gone"])
        case .failed(let why): return .notKnown(why)
        }
        defer { close(bin) }
        let lock: InstallPlacementLock
        switch takePlacementLock(bin) {
        case .held(let held?): lock = held
        case .held(nil):
            // This folder's file system has no `flock`: the official installer then places without it, so nothing
            // could keep a placement out while the child is made. Nothing is started; the tools stay owed (B2b round 2,
            // finding 2).
            return .notKnown("the placement lock is not available in \(binPath)")
        case .busy: return .busy
        case .notOurs(let what): return .changed([what])
        case .failed(let why): return .notKnown(why)
        }
        defer { lock.release() }
        switch placedIntact(journal, bin) {
        case .notKnown(let why): return .notKnown(why)
        case .changed(let found): return .changed(found)
        case .intact: break
        }
        let program = binPath + "/" + CLIPaths.binaryName
        if let problem = Finder.pathProblem(program, home: home) { return .changed(["\(program): \(problem)"]) }
        return start(program) ? .started : .notKnown("the operation could not be started")
    }

    /// The binary and the bundle in `bin` are the items this transaction placed, unchanged: the same identities, and
    /// every path, kind, size, mode and hash recorded for them (the release's other entries stayed in the staging
    /// folder, which is gone once the install completed).
    func placedIntact(_ journal: InstallJournal, _ bin: Int32) -> Reconciled {
        guard let recorded = journal.entries, Self.layoutComplete(recorded) else { return .notKnown("journal") }
        let names = [CLIPaths.bundleName, CLIPaths.binaryName]
        let expected = recorded.filter { names.contains($0.path) || $0.path.hasPrefix(CLIPaths.bundleName + "/") }
        var now: [InstallJournal.Entry] = []
        for name in names {
            guard let ours = recorded.first(where: { $0.path == name })?.identity else { return .notKnown("journal") }
            switch InstallFS.look(bin, name) {
            case .item(let found) where found == ours:
                switch placedWalk(bin, name, identity: found) {
                case .entries(let entries): now += entries
                case .changed(let what): return .changed(what)
                case .notKnown(let why): return .notKnown(why)
                }
            case .item: return .changed(["\(binPath)/\(name)"])
            case .absent: return .changed(["\(binPath)/\(name) is missing"])
            case .notKnown: return .notKnown("\(name) could not be looked at")
            }
        }
        return Self.same(now, expected) ? .intact([:]) : .changed(["the placed files changed"])
    }

    enum PlacedWalk: Equatable {
        case entries([InstallJournal.Entry])
        case changed([String])
        case notKnown(String)
    }

    /// What a placed item of this transaction holds now: the binary with its hash, or the bundle folder and everything in
    /// it. Something of another kind in the placed bundle is a change, never only "not known" (B2a round 2, finding 3):
    /// the install stops for interference, and [Check again] then needs the evidence.
    func placedWalk(_ bin: Int32, _ name: String, identity: ItemIdentity) -> PlacedWalk {
        if name == CLIPaths.binaryName {
            guard let h = InstallFS.hash(bin, name) else { return .notKnown("\(binPath)/\(name) could not be read") }
            return .entries([.init(path: name, kind: .file, sha256: h.sha256, size: h.size, mode: h.mode, identity: identity)])
        }
        guard let folder = InstallFS.open(bin, name) else { return .notKnown("\(binPath)/\(name) could not be opened") }
        defer { close(folder) }
        var st = stat()
        guard fstat(folder, &st) == 0 else { return .notKnown("\(binPath)/\(name) could not be read") }
        switch InstallFS.walkChecked(folder, prefix: name) {
        case .entries(let inner):
            return .entries([.init(path: name, kind: .folder, mode: UInt16(st.st_mode & 0o7777), identity: identity)] + inner)
        case .wrongKind(let path): return .changed(["\(binPath)/\(path)"])
        case .unreadable: return .notKnown("\(binPath)/\(name) could not be read")
        }
    }

    /// The install completed, and what is in place changed before its tools were asked for (B2b round 1, finding 2):
    /// recorded like interference during the install (§18 N2), so that [Check again] adopts only with the evidence of one
    /// release. False when it could not be recorded (the window still shows the interference screen).
    @discardableResult
    public func noteChangedAfterCompletion(_ release: PlacedRelease) -> Bool {
        guard case .held(let owner) = InstallJournalLock.take(world.paths, home: home, wait: world.lockWait) else { return false }
        defer { owner.release() }
        guard case .value(var journal) = InstallJournalFile.read(world.paths, home: home), journal.phase == .complete,
              journal.abandoned == nil, let recorded = journal.supportedRelease,
              recorded.version == release.version, recorded.sequence == release.sequence else { return false }
        journal.abandoned = world.now()
        return save(journal)
    }

    /// The release whose tools this app still owes (plan §21.7: an app that went away before the CLI recorded the setup
    /// layer as wanted asks again at its next launch): its own complete install, never given up, whose tools were
    /// neither confirmed recorded nor handed over (B2b round 1, note 4). Absent: none owed.
    /// `failed`: one of them could not be installed. Then a recorded wish is not enough either.
    public static func toolsOwed(_ paths: HostPaths, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                 failed: Bool = false) -> Stored<PlacedRelease> {
        switch InstallJournalFile.read(paths, home: home) {
        case .absent: return .absent
        case .notKnown: return .notKnown
        case .value(let journal):
            guard journal.schema == InstallJournal.currentSchema, journal.phase == .complete,
                  journal.abandoned == nil, journal.tools == nil || (failed && journal.tools == .marked),
                  let release = journal.supportedRelease else { return .absent }
            return .value(PlacedRelease(version: release.version, sequence: release.sequence))
        }
    }

    /// Records what became of the tools of `release` (only on the journal of that complete install), under the journal's
    /// own lock. False when it could not be recorded: they are then still owed, and asked for again at the next launch
    /// (the operation is safe to repeat).
    @discardableResult
    public static func noteTools(_ duty: ToolsDuty, of release: PlacedRelease, _ paths: HostPaths,
                                 home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        guard case .held(let owner) = InstallJournalLock.take(paths, home: home, wait: 2) else { return false }
        defer { owner.release() }
        guard case .value(var journal) = InstallJournalFile.read(paths, home: home), journal.phase == .complete,
              let recorded = journal.supportedRelease, recorded.version == release.version, recorded.sequence == release.sequence else { return false }
        journal.tools = duty
        return InstallJournalFile.write(journal, paths, home: home)
    }
}
