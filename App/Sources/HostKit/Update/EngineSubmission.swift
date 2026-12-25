import Darwin
import Foundation
import StarterCore

/// Only the starter's serial queue changes these files. Remember the generation
/// and spent ids across starts, never an unused admission or a displayed selection.
struct EngineSelection: Codable, Equatable, Sendable {
    let executable: String
    let dataRoot: String
    var generation: Int?
    // Keep the original set readable. Pre-timestamp ids conservatively
    // receive a full validity window when first read by this build.
    var spent: Set<String> = []
    private var spentAt: [String: Int]?
    private var blockedUntil: Int?
    static let capacity = 256
    static let lifetime = 24 * 3600

    mutating func observe(generation observed: Int?, now: Int) {
        if let observed, observed != generation {
            spent.removeAll()
            blockedUntil = nil
            generation = observed
        }
        var times = [String: Int]()
        for id in spent {
            let when = spentAt?[id] ?? now
            if when > now - Self.lifetime { times[id] = when }
        }
        if times.count > Self.capacity {
            // An oversized legacy set cannot be truncated safely.
            blockedUntil = now + Self.lifetime
            times.removeAll()
        }
        if let until = blockedUntil, until <= now { blockedUntil = nil }
        spent = Set(times.keys)
        spentAt = times
    }

    mutating func spend(_ id: String, now: Int) -> Bool {
        observe(generation: nil, now: now)
        // Never evict a still-live id to make room for a replay.
        guard blockedUntil == nil, spent.count < Self.capacity, spent.insert(id).inserted else { return false }
        spentAt?[id] = now
        return true
    }

    init(_ adoption: Adoption) {
        executable = adoption.executable
        dataRoot = adoption.dataRoot
    }

    func matches(_ a: Adoption) -> Bool { executable == a.executable && dataRoot == a.dataRoot }
}

/// A durable instruction takes precedence over the submission file.
/// A refusal stays visible after clearing, until a new admission or click.
enum EngineDisposition: Codable, Equatable, Sendable {
    case discard
    case refused(installationID: String)
    case renew(recordID: String, rejected: String)
}

/// One submission at a time. Reserve a sparse, owner-only file before saving
/// one. If the normal journal can't be published, shrinking the file records
/// the action without allocating a temporary file or writing any data blocks.
/// A discard can override either other action. Re-arm only after reconciliation.
struct EngineRecovery {
    enum State: off_t { case discard = 0, refused, renew, ready }
    let paths: HostPaths
    private let name = "engine-recovery"

    init(paths: HostPaths) { self.paths = paths }

    func read() -> Stored<State> {
        guard let folder = UpdateStaging.openFolder(paths.support.path) else { return .notKnown }
        defer { close(folder) }
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .absent : .notKnown }
        defer { close(fd) }
        guard let value = state(fd) else { return .notKnown }
        return .value(value)
    }

    private func state(_ fd: Int32) -> State? {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
              st.st_nlink == 1, st.st_mode & 0o7777 == 0o600 else { return nil }
        return State(rawValue: st.st_size)
    }

    func set(_ value: State) -> Bool {
        guard let folder = UpdateStaging.openFolder(paths.support.path, create: value == .ready) else { return false }
        defer { close(folder) }
        var fd = openat(folder, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT, value == .ready, let created = CLIInstaller.makeFile(folder, name) { fd = created }
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard let prior = state(fd), value == .ready || value.rawValue <= prior.rawValue else { return false }
        return ftruncate(fd, value.rawValue) == 0 && fsync(fd) == 0 && fsync(folder) == 0 && read() == .value(value)
    }
}

struct EngineSubmission: Codable, Equatable, Sendable {
    let recordID: String
    let executable: String
    let dataRoot: String
    let binaryHash: String
    let generation: String
    var requestID: String?

    // The selection is always explicitly null, even after saving an admission id.
    struct CurrentSelection: Codable, Equatable, Sendable {
        init() {}
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            guard value.decodeNil() else {
                throw DecodingError.dataCorruptedError(in: value, debugDescription: "Expected null selection")
            }
        }
        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            try value.encodeNil()
        }
    }
    var token = CurrentSelection()

    static func identity(executable: String, dataRoot: String, hash: String) -> String {
        AdoptionDigest.of([executable, dataRoot, hash].joined(separator: "\0"))
    }

    var installationID: String { Self.identity(executable: executable, dataRoot: dataRoot, hash: binaryHash) }

    static func hash(_ path: String) -> String? {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return InstallFS.hash(fd)?.sha256
    }
}

extension EngineFile where Value == EngineSubmission {
    /// Build 1's id could be locally generated. Only discard a recognized
    /// old record, with the same file and directory checks as a normal clear.
    func pending() -> Stored<EngineSubmission> {
        let current = read()
        guard current.isNotKnown else { return current }
        let old = EngineFile<BuildOneSubmission>(paths: paths, name: name)
        guard old.read().value != nil, old.store(nil) else { return .notKnown }
        return .absent
    }
}

private struct BuildOneSubmission: Codable, Equatable, Sendable {
    let id: String
    let executable: String
    let dataRoot: String
    let binaryHash: String
    let generation: String
    let token: String
}

/// No path from a request reaches the filesystem. Check the directory again
/// after publication, so a detached directory never confirms a submission.
struct EngineFile<Value: Codable & Equatable & Sendable> {
    let paths: HostPaths
    let name: String
    // Private runner records have one spelling. Reject duplicate, unknown
    // and missing fields even when a permissive decoder could read them.
    var canonical = false
    var strictJSON = false
    var expectedFolder: ItemIdentity?
    var syncPublication: (Int32) -> Int32 = fsync
    var remove: (Int32, String) -> Int32 = { unlinkat($0, $1, 0) }

    private func encode(_ value: Value) -> Data? {
        let encoder = JSONEncoder()
        if canonical { encoder.outputFormatting = [.sortedKeys] }
        return try? encoder.encode(value)
    }

    private func read(in folder: Int32) -> Stored<Value> {
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .absent : .notKnown }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
              st.st_nlink == 1, st.st_mode & 0o7777 == 0o600, st.st_size > 0, st.st_size <= 1 << 20 else { return .notKnown }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while data.count <= st.st_size {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            if count < 0 { return .notKnown }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        guard data.count == st.st_size, let value = try? JSONDecoder().decode(Value.self, from: data) else { return .notKnown }
        if strictJSON || canonical {
            guard (!canonical || encode(value) == data), JSONShape.hostObject(data) != nil,
                  let identity = InstallFS.identity(of: fd),
                  InstallFS.look(folder, name) == .item(identity) else { return .notKnown }
        }
        return .value(value)
    }

    private func openFolder(create: Bool = false) -> Int32? {
        guard let expectedFolder else { return UpdateStaging.openFolder(paths.support.path, create: create) }
        guard let fd = UpdateStaging.openFolder(paths.support.path, home: "/") else { return nil }
        var st = stat()
        guard InstallFS.identity(of: fd) == expectedFolder, fstat(fd, &st) == 0,
              st.st_uid == getuid(), st.st_mode & 0o077 == 0 else { close(fd); return nil }
        return fd
    }

    func read() -> Stored<Value> {
        guard let folder = openFolder() else { return .notKnown }
        defer { close(folder) }
        return read(in: folder)
    }

    @discardableResult
    func store(_ value: Value?) -> Bool {
        store(value, replacing: nil)
    }

    func store(_ value: Value?, replacing expected: Stored<Value>?) -> Bool {
        guard let folder = openFolder(create: value != nil) else { return false }
        defer { close(folder) }
        let before = read(in: folder)
        guard !before.isNotKnown, expected == nil || expected == before else { return false }
        guard let value else {
            if before == .absent { return true }
            return remove(folder, name) == 0 && fsync(folder) == 0 && read() == .absent
        }
        let temp = ".\(name).\(UpdateNotice.freshID())"
        guard let bytes = encode(value), bytes.count <= 1 << 20,
              let fd = CLIInstaller.makeFile(folder, temp) else { return false }
        defer { close(fd); unlinkat(folder, temp, 0) }
        func privateTemp() -> Bool {
            guard canonical else { return true }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
                  st.st_nlink == 1, st.st_uid == getuid(), st.st_mode & 0o7777 == 0o600,
                  let identity = InstallFS.identity(of: fd) else { return false }
            return InstallFS.look(folder, temp) == .item(identity)
        }
        // Keep the previous record at the temporary name until confirmation.
        // A failed admission-id save must leave the Off click retryable.
        let flags = before == .absent ? UInt32(RENAME_EXCL) : UInt32(RENAME_SWAP)
        guard privateTemp(), CLIInstaller.writeAll(fd, bytes), fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0,
              read(in: folder) == before, privateTemp(),
              renameatx_np(folder, temp, folder, name, flags) == 0 else { return false }
        guard syncPublication(folder) == 0, read() == .value(value) else {
            if read(in: folder) == .value(value) {
                if before == .absent { _ = unlinkat(folder, name, 0) }
                else { _ = renameat(folder, temp, folder, name) }
                _ = fsync(folder)
            }
            return false
        }
        return true
    }
}
