import Foundation
import Darwin

/// Briglia's instance lease (`<data root>/instance.lock`), as the starter
/// uses it: "held or free" by a try that is released at once, the label its
/// holder wrote (for wording only), and held for the whole of a sweep.
public enum Lease {
    public struct Look: Equatable, Sendable {
        public var held: Bool
        public var label: String?
        /// The lease could not be looked at: neither "held" nor "free" is known.
        public var notKnown = false
    }

    public static func look(_ root: DataRoot) -> Look { look(at: root.lease.path) }

    static func look(at path: String) -> Look {
        let fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)                // a link is never looked through
        guard fd >= 0 else {
            // No file: nothing ever held it. Any other refusal (permissions, I/O) is not "free".
            return errno == ENOENT ? Look(held: false, label: nil) : Look(held: false, label: nil, notKnown: true)
        }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return Look(held: false, label: nil)
        }
        guard errno == EWOULDBLOCK else { return Look(held: false, label: nil, notKnown: true) }
        return Look(held: true, label: label(fd))
    }

    private static func label(_ fd: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 128)
        let n = pread(fd, &buffer, buffer.count, 0)
        guard n > 0, let text = String(bytes: buffer[0..<n], encoding: .utf8) else { return nil }
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "\n" })
        return parts.count >= 2 ? String(parts[1]) : nil
    }

    /// The lease, taken without waiting and kept until `release()`. Nil when someone holds it.
    public static func take(_ root: DataRoot) -> FileLock? {
        FileLock(root.lease, exclusive: true, blocking: false, createFolder: true)
    }
}
