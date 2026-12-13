import Foundation
import Darwin
import StarterCore

/// Where everything is. The starter's own records live in its support
/// folder; the intent, the exit record and the tool-folder record live in
/// the CLI's data root, which the adoption names.
public struct HostPaths: Equatable, Sendable {
    public var support: URL
    public init(support: URL) { self.support = support }

    public static func standard(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> HostPaths {
        HostPaths(support: Flavor.supportFolder(home: home).appendingPathComponent("host"))
    }

    public var adoption: URL { support.appendingPathComponent("adoption.json") }
    public var launch: URL { support.appendingPathComponent("launch.json") }
    public var pending: URL { support.appendingPathComponent("pending.json") }
    public var toolFolders: URL { support.appendingPathComponent("tool-folders.json") }
    /// The operations a `cancel` arrived for, stored as each arrives (Beta B design §6.1 item 2).
    public var withdrawn: URL { support.appendingPathComponent("withdrawn.json") }
    /// The update checks' monotonic records (design §18 N6) and the lock every update step takes (§8.6).
    public var updateRecords: URL { support.appendingPathComponent("update-records.json") }
    public var updateRecordsBackup: URL { support.appendingPathComponent("update-records.backup.json") }
    public var updateLock: URL { support.appendingPathComponent("update.lock") }
    /// The last update check's result, for the window (design §8.3 "Recorded notices").
    public var logs: URL { support.appendingPathComponent("logs") }
    public var childLog: URL { logs.appendingPathComponent("briglia.log") }
    public var starterLog: URL { logs.appendingPathComponent("starter.log") }
}

/// The files of the host contract inside the CLI's data root.
public struct DataRoot: Equatable, Sendable {
    public var url: URL
    public init(_ path: String) { url = URL(fileURLWithPath: path) }
    public var host: URL { url.appendingPathComponent("host") }
    public var intent: URL { host.appendingPathComponent("intent.json") }
    public var intentLock: URL { host.appendingPathComponent("intent.lock") }
    public var exit: URL { host.appendingPathComponent("exit.json") }
    public var lastPath: URL { host.appendingPathComponent("last-path.json") }
    public var lease: URL { url.appendingPathComponent("instance.lock") }
    public var socket: URL { url.appendingPathComponent("app-chat.sock") }
}

/// Owner-only JSON files, written by "temporary file in the same folder,
/// flush, rename over, flush the folder". A file that cannot be read or
/// decoded is "not known"; only a confirmed "no such file" is absence.
public enum JSONFile {
    public static func read<T: Decodable & Equatable & Sendable>(_ type: T.Type, at url: URL) -> Stored<T> {
        // Never through a link, and only a plain file: a leftover link would make this read another file.
        // Never waiting on anything but a file: a pipe opens at once, and is then refused as not a file.
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 { return errno == ENOENT ? .absent : .notKnown }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return .notKnown }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; return .notKnown }
            if n == 0 { break }
            data.append(buffer, count: n)
            if data.count > 4 << 20 { return .notKnown }
        }
        guard let value = try? JSONDecoder().decode(T.self, from: data) else { return .notKnown }
        return .value(value)
    }

    @discardableResult
    public static func write<T: Encodable>(_ value: T, to url: URL) -> Bool {
        write(value, to: url, flushFolder: syncFolder)
    }

    static func write<T: Encodable>(_ value: T, to url: URL, flushFolder: (URL) -> Bool) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return false }
        return writeData(data, to: url, flushFolder: flushFolder)
    }

    @discardableResult
    public static func writeData(_ data: Data, to url: URL) -> Bool {
        writeData(data, to: url, flushFolder: syncFolder)
    }

    private static func writeData(_ data: Data, to url: URL, flushFolder: (URL) -> Bool) -> Bool {
        let folder = url.deletingLastPathComponent()
        guard ensureFolder(folder) else { return false }
        let temp = folder.appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UInt32.random(in: 0 ..< .max)).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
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
        if ok, fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 { ok = false }
        if close(fd) != 0 { ok = false }
        if ok, rename(temp.path, url.path) != 0 { ok = false }
        if !ok { unlink(temp.path); return false }
        // The new file is visible now; it is durable only once the folder is flushed too.
        return flushFolder(folder)
    }

    /// True when the file is gone afterwards (also when it was never there).
    @discardableResult
    public static func remove(_ url: URL) -> Bool {
        if unlink(url.path) != 0, errno != ENOENT { return false }
        syncFolder(url.deletingLastPathComponent())
        return true
    }

    public static func ensureFolder(_ folder: URL) -> Bool {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir) { return isDir.boolValue }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return true
        } catch { return false }
    }

    @discardableResult
    static func syncFolder(_ folder: URL) -> Bool {
        let fd = open(folder.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return fsync(fd) == 0
    }
}

/// The intent file's lock and the starter's compare-and-write (design §3.1).
public enum IntentFile {
    public static func read(_ root: DataRoot) -> Stored<Intent> {
        guard let lock = FileLock(root.intentLock, exclusive: false, createFolder: false) else {
            // The lock file exists but could not be opened or taken in time: not known.
            // No lock file at all: nothing of the host contract was ever written here, or only the intent by hand.
            return access(root.intentLock.path, F_OK) == 0 ? .notKnown : JSONFile.read(Intent.self, at: root.intent)
        }
        defer { lock.unlock() }
        return JSONFile.read(Intent.self, at: root.intent)
    }

    /// The comparison and the write are one step under the lock.
    /// `veto` is asked under the lock, right before the decision: true refuses the write as superseded (a pairing
    /// start's promotion whose withdrawal has arrived, Beta B design §6.1 item 2).
    public static func write(_ root: DataRoot, desired: Desired, operation: String, expectedCounter: Int?, writer: String = "starter",
                             now: Int, veto: () -> Bool = { false }) -> IntentWrite {
        guard let lock = FileLock(root.intentLock, exclusive: true, createFolder: true) else { return .notKnown }
        defer { lock.unlock() }
        if veto() { return .superseded }
        let current = JSONFile.read(Intent.self, at: root.intent)
        let decision = IntentRules.starterWrite(current: current, desired: desired, operation: operation,
                                                expectedCounter: expectedCounter, now: now)
        if case .write(var intent) = decision {
            intent.writer = writer
            return JSONFile.write(intent, to: root.intent) ? .write(intent) : .notKnown
        }
        return decision
    }

    /// The CLI's side, for the stand-in CLI and the tests: every accepted stop is a new generation.
    public static func cliStop(_ root: DataRoot, requestID: String, now: Int) -> IntentWrite {
        guard let lock = FileLock(root.intentLock, exclusive: true, createFolder: true) else { return .notKnown }
        defer { lock.unlock() }
        let decision = IntentRules.cliStopWrite(current: JSONFile.read(Intent.self, at: root.intent), requestID: requestID, now: now)
        if case .write(let intent) = decision { return JSONFile.write(intent, to: root.intent) ? decision : .notKnown }
        return decision
    }
}

/// An advisory `flock` on a file, released on `unlock()` (or when the process ends).
public final class FileLock {
    private var fd: Int32
    /// `blocking` waits for the lock, but never for longer than `limit` seconds: the other side of
    /// the intent's lock is another program, and the starter's one queue must not hang on it.
    public init?(_ url: URL, exclusive: Bool, blocking: Bool = true, limit: Double = 3, createFolder: Bool) {
        if createFolder, !JSONFile.ensureFolder(url.deletingLastPathComponent()) { return nil }
        fd = open(url.path, (createFolder ? O_CREAT : 0) | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd < 0 { return nil }
        let op = (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB
        let deadline = Date().addingTimeInterval(blocking ? limit : 0)
        while flock(fd, op) != 0 {
            if errno == EINTR { continue }
            if errno == EWOULDBLOCK, Date() < deadline { usleep(10_000); continue }
            close(fd); fd = -1
            return nil
        }
    }
    public func unlock() {
        if fd >= 0 { flock(fd, LOCK_UN); close(fd); fd = -1 }
    }
    deinit { unlock() }
}
