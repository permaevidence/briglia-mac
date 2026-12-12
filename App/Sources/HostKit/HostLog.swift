import Foundation
import Darwin

/// The starter's own log: owner-only, rotated, and never a key, a token or a socket payload.
public final class HostLog: @unchecked Sendable {
    private let file: URL
    private let lock = NSLock()
    public init(file: URL) {
        self.file = file
        _ = JSONFile.ensureFolder(file.deletingLastPathComponent())
    }
    public func write(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size > 2 << 20 {
            let old = file.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: file, to: old)
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
        // Never through a link: a leftover link would make the starter append to another file.
        let fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        // A plain file with one name: a hard link left by a backup or a restore would share the writes.
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else { close(fd); return }
        let text = "\(stamp) \(line.prefix(500))\n"
        _ = text.withCString { Darwin.write(fd, $0, strlen($0)) }
        close(fd)
    }
}
