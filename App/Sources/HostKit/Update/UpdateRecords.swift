import Foundation

/// The update checks' monotonic records (design §8.3 step 1, §8.5, §18 N6): owner-only files in the support folder,
/// shared by the window and the starter, read and written only under `update.lock`. Every value only ever rises or
/// grows: a check that would lower one is refused instead.
///
/// `schema` stays 1. Its first fields (`stateFloors`, `retiredKeys`, `releaseFloor`) are always required: a copy that
/// lacks one is not a record of this Mac's history. A field added later is read as empty when a copy lacks it (an
/// older build wrote it), and an older build reads past it. A copy with any other schema is a newer build's: it is
/// never overwritten, and the check fails closed.
public struct UpdateRecords: Codable, Equatable, Sendable {
    /// An authority key some product's accepted state listed as retired, and that product.
    public struct RetiredKey: Codable, Equatable, Hashable, Sendable {
        /// nil: stored by part 1's first writer, before retirements carried their product. Such a key still never signs
        /// an answer; it is held against no product in particular.
        public var product: String?
        public var keyID: String
        public var publicKeyHex: String
        public init(product: String?, keyID: String, publicKeyHex: String) {
            self.product = product; self.keyID = keyID; self.publicKeyHex = publicKeyHex
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            product = try c.decodeIfPresent(String.self, forKey: .product)
            keyID = try c.decode(String.self, forKey: .keyID)
            publicKeyHex = try c.decode(String.self, forKey: .publicKeyHex)
        }
        /// The same key by its id or by its material.
        public func names(_ key: UpdateKey) -> Bool { keyID == key.keyID || publicKeyHex == key.publicKeyHex }
    }

    public var schema = 1
    /// Per product: the highest state sequence any check accepted.
    public var stateFloors: [String: Int] = [:]
    /// Every retirement an accepted state listed, with its product. A retired key never signs an answer again, and is
    /// never active again in that product or any product after it in the chain (§19).
    public var retiredKeys: [RetiredKey] = []
    /// The highest release sequence of a build of this app that has run here (§8.5): an offer must be above it.
    public var releaseFloor = 0
    /// Added in part 2a: the last ticket handed to a check as it began. A check's result is published only while no
    /// check that began after it has published (`UpdateNoticeStore`).
    public var checkSerial = 0
    /// Added in part 2a: the last check's result as published, for the window (§8.3 "Recorded notices"). Kept here so
    /// that it, the ticket and the release floor are read and changed together. It is the window's to show, not part of
    /// the history above: one that cannot be read is dropped, never a reason to refuse the records.
    public var notice: UpdateNotice?

    public struct EngineNotice: Codable, Equatable, Sendable {
        public let id: String
        public let version: String
        public let security: OwnerUpdates.Security
        public let firstSeen: Int
    }
    public var engineNotices: [EngineNotice] = []

    mutating func record(_ notices: [OwnerUpdates.Notice], at now: Int) {
        for notice in notices.suffix(32) where !engineNotices.contains(where: { $0.id == notice.id }) {
            engineNotices.append(.init(id: notice.id, version: notice.version, security: notice.security, firstSeen: now))
        }
        engineNotices = Array(engineNotices.suffix(32))
    }

    public init() {}

    /// The first fields are required (missing or null: the copy does not decode). Fields added later will be read with
    /// `decodeIfPresent`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decode(Int.self, forKey: .schema)
        stateFloors = try c.decode([String: Int].self, forKey: .stateFloors)
        retiredKeys = try c.decode([RetiredKey].self, forKey: .retiredKeys)
        releaseFloor = try c.decode(Int.self, forKey: .releaseFloor)
        checkSerial = try c.decodeIfPresent(Int.self, forKey: .checkSerial) ?? 0
        engineNotices = try c.decodeIfPresent([EngineNotice].self, forKey: .engineNotices) ?? []
        notice = (try? c.decodeIfPresent(UpdateNotice.self, forKey: .notice)) ?? nil
    }

    /// Retired anywhere: never accepted to sign an answer.
    public func isRetired(_ key: UpdateKey) -> Bool { retiredKeys.contains { $0.names(key) } }

    /// Every retired key's id and material, for checking many keys at once.
    public func retiredNames() -> (ids: Set<String>, material: Set<String>) {
        (Set(retiredKeys.map(\.keyID)), Set(retiredKeys.map(\.publicKeyHex)))
    }

    /// The floor for `product`: what was stored, and never below the build's own (`compiled`).
    public func stateFloor(_ product: String, compiled: Int) -> Int { max(stateFloors[product] ?? 0, compiled) }

    /// Both together: every floor at its higher value, every retirement kept.
    public func merged(with other: UpdateRecords) -> UpdateRecords {
        var r = self
        for (product, floor) in other.stateFloors { r.stateFloors[product] = max(r.stateFloors[product] ?? 0, floor) }
        var seen = Set(r.retiredKeys)
        for entry in other.retiredKeys where seen.insert(entry).inserted { r.retiredKeys.append(entry) }
        r.releaseFloor = max(r.releaseFloor, other.releaseFloor)
        r.checkSerial = max(r.checkSerial, other.checkSerial)
        // The primary is written first. A torn write may leave older entries only in the backup.
        let ids = Set(engineNotices.map(\.id))
        r.engineNotices = Array((other.engineNotices.filter { !ids.contains($0.id) } + engineNotices).suffix(32))
        r.notice = UpdateNotice.later(of: r.notice, other.notice)
        return r
    }
}

/// Where the records live, and how a change to them is made.
public protocol UpdateRecordsAccess: AnyObject, Sendable {
    /// Runs `change` on the records as stored now, under `update.lock`, and stores what it leaves. nil when the lock
    /// could not be taken in time or the records could not be read or stored: the check then fails closed.
    func update<T>(_ change: (inout UpdateRecords) -> T) -> T?
}

/// The records, kept as two copies written one after the other (`update-records.json`, then
/// `update-records.backup.json`), each atomically. A read takes every copy that decodes and merges them (each floor at
/// its higher value, every retirement kept), so a copy that no longer decodes loses nothing the other holds, and the
/// next change writes both again. Nothing is ever reset: a copy that cannot be read, or no copy that decodes when one
/// exists, fails the check closed and is left as it is.
///
/// `holding` is set when the caller already holds `update.lock` (the final check before a swap, §18 N6); otherwise each
/// change takes it for its own short read-modify-write.
public final class UpdateRecordsFile: UpdateRecordsAccess, @unchecked Sendable {
    /// Larger than the largest records the checks can store (see `UpdateCheckTests`), and never written past.
    public static let maxBytes = 16 << 20

    public let paths: HostPaths
    private let holding: UpdateLockHold?
    private let lockLimit: Double

    public init(paths: HostPaths, holding: UpdateLockHold? = nil, lockLimit: Double = 10) {
        self.paths = paths; self.holding = holding; self.lockLimit = lockLimit
    }

    public func update<T>(_ change: (inout UpdateRecords) -> T) -> T? {
        var taken: UpdateLockHold?
        if holding == nil {
            guard let hold = UpdateLockHold.take(paths, limit: lockLimit) else { return nil }
            taken = hold
        }
        defer { taken?.release() }
        guard case .records(var records, let complete) = Self.read(paths) else { return nil }
        let before = records
        let result = change(&records)
        if records != before || !complete {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(records), data.count <= Self.maxBytes,
                  JSONFile.writeData(data, to: paths.updateRecords), JSONFile.writeData(data, to: paths.updateRecordsBackup) else { return nil }
        }
        return result
    }

    public enum ReadResult: Equatable {
        /// `complete`: both copies decoded to the same records (nothing to write back).
        case records(UpdateRecords, complete: Bool)
        case unreadable
    }

    enum Copy: Equatable {
        case absent, records(UpdateRecords), undecodable, unreadable
        /// Another schema: a newer build's records. Never overwritten.
        case otherSchema
    }

    /// Under the lock only.
    public static func read(_ paths: HostPaths) -> ReadResult {
        let copies = [readCopy(paths.updateRecords), readCopy(paths.updateRecordsBackup)]
        if copies.contains(.unreadable) || copies.contains(.otherSchema) { return .unreadable }
        let decoded = copies.compactMap { copy -> UpdateRecords? in if case .records(let r) = copy { return r }; return nil }
        if decoded.isEmpty {
            // No copy at all: a fresh Mac. A copy that exists but does not decode: fail closed, keep it.
            return copies.allSatisfy { $0 == .absent } ? .records(UpdateRecords(), complete: true) : .unreadable
        }
        let merged = decoded.dropFirst().reduce(decoded[0]) { $0.merged(with: $1) }
        return .records(merged, complete: decoded.count == 2 && decoded[0] == decoded[1])
    }

    static func readCopy(_ url: URL) -> Copy {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 { return errno == ENOENT ? .absent : .unreadable }
        defer { close(fd) }
        // Only a regular file is a copy: anything else (a pipe, a device) is not known, and is never written over.
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return .unreadable }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; return .unreadable }
            if n == 0 { break }
            data.append(buffer, count: n)
            // Too large to look at, so its schema is not known either: never overwritten.
            if data.count > maxBytes { return .unreadable }
        }
        // The schema first: a newer build's copy must fail the whole read, never give way to the other copy.
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let schema = JSONValue.int(object["schema"]),
           schema != 1 { return .otherSchema }
        guard let records = try? JSONDecoder().decode(UpdateRecords.self, from: data), records.schema == 1 else { return .undecodable }
        return .records(records)
    }
}

/// `update.lock`, held: by one check's commit of the records, or through an install from its final check to the end of
/// the swap (§8.6, §18 N6). The lock file is reached through the support folder opened through no link (the folder the
/// cleanup takes it in), and the hold remembers that folder. One operation at a time uses a hold (B6 part 2b-ii-a round 2,
/// finding 2): `claim` admits a swap or a recovery only for the installation whose support folder holds the lock, and
/// only while no other operation uses it; `release` waits for the operation using it to end.
public final class UpdateLockHold: @unchecked Sendable {
    private var fd: Int32
    private let device: Int64
    private let inode: UInt64
    private let operation = NSLock()
    private let state = NSLock()
    private var released = false

    private init(fd: Int32, device: Int64, inode: UInt64) { self.fd = fd; self.device = device; self.inode = inode }

    public static func take(_ paths: HostPaths, limit: Double) -> UpdateLockHold? {
        guard let support = UpdateStaging.openFolder(paths.support.path, create: true) else { return nil }
        defer { close(support) }
        var folder = stat()
        guard fstat(support, &folder) == 0 else { return nil }
        let fd = openat(support, paths.updateLock.lastPathComponent, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        var file = stat()
        guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG else { close(fd); return nil }
        let deadline = Date().addingTimeInterval(max(0, limit))
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            if errno == EWOULDBLOCK, Date() < deadline { usleep(10_000); continue }
            close(fd)
            return nil
        }
        return UpdateLockHold(fd: fd, device: Int64(folder.st_dev), inode: UInt64(folder.st_ino))
    }

    /// The hold, for one operation of the installation at `paths`: false while another operation uses it, once it is
    /// released, or when `paths`' support folder (reached through no link) is not the folder the lock was taken in.
    func claim(for paths: HostPaths) -> Bool {
        guard operation.try() else { return false }
        state.lock()
        let gone = released
        state.unlock()
        var st = stat()
        let here = UpdateStaging.openFolder(paths.support.path).map { fd -> Bool in
            defer { close(fd) }
            return fstat(fd, &st) == 0 && Int64(st.st_dev) == device && UInt64(st.st_ino) == inode
        } ?? false
        guard !gone, here else { operation.unlock(); return false }
        return true
    }

    func unclaim() { operation.unlock() }

    /// Released once; while an operation uses the hold, after it ends.
    public func release() {
        operation.lock()
        defer { operation.unlock() }
        state.lock(); defer { state.unlock() }
        guard !released else { return }
        released = true
        if fd >= 0 { flock(fd, LOCK_UN); close(fd); fd = -1 }
    }

    deinit { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
}

/// In memory, for tests and the lab's checks.
public final class UpdateRecordsMemory: UpdateRecordsAccess, @unchecked Sendable {
    private let guardLock = NSLock()
    public private(set) var records: UpdateRecords
    /// A test makes the records unreadable or unstorable.
    public var failing = false
    /// Runs before each change, under the records' lock (a test changes what another check stored meanwhile).
    public var beforeChange: ((inout UpdateRecords, Int) -> Void)?
    private var changes = 0

    public init(_ records: UpdateRecords = UpdateRecords()) { self.records = records }

    public func update<T>(_ change: (inout UpdateRecords) -> T) -> T? {
        guardLock.lock(); defer { guardLock.unlock() }
        guard !failing else { return nil }
        changes += 1
        beforeChange?(&records, changes)
        return change(&records)
    }

    public func set(_ change: (inout UpdateRecords) -> Void) {
        guardLock.lock(); defer { guardLock.unlock() }
        change(&records)
    }
}
