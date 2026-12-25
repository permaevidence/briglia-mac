import CryptoKit
import Darwin
import Foundation

/// The install's file system steps (Beta B design §3.3, §18 N2): each names an entry in a folder held open, never a
/// path that could lead elsewhere, and none follows a link.
enum InstallFS {
    /// A folder `name` in `parent`, opened through no link.
    static func open(_ parent: Int32, _ name: String) -> Int32? {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        return fd >= 0 ? fd : nil
    }

    static func identity(of fd: Int32) -> ItemIdentity? {
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        return ItemIdentity(device: Int64(st.st_dev), inode: UInt64(st.st_ino), type: UInt32(st.st_mode) & UInt32(S_IFMT), owner: st.st_uid)
    }

    /// `name` in `parent`, not followed if it is a link.
    static func look(_ parent: Int32, _ name: String) -> ItemIdentity.Look {
        var st = stat()
        guard fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT ? .absent : .notKnown(errno) }
        return .item(ItemIdentity(device: Int64(st.st_dev), inode: UInt64(st.st_ino), type: UInt32(st.st_mode) & UInt32(S_IFMT), owner: st.st_uid))
    }

    /// A new folder `name` in `parent` (it must not exist), set to `mode` whatever the umask, and opened.
    static func makeFolder(_ parent: Int32, _ name: String, mode: mode_t) -> Int32? {
        guard mkdirat(parent, name, mode) == 0 else { return nil }
        _ = fchmodat(parent, name, mode, AT_SYMLINK_NOFOLLOW)
        return open(parent, name)
    }

    /// A folder below the home folder, as the install may use it (round 1, finding 4).
    enum Below: Equatable {
        case folder(Int32)
        /// A part is missing (and was not to be made).
        case absent
        /// A part is a link, a file, or a folder of another user's: the install would be led elsewhere. The path.
        case notAFolder(String)
        /// A look or an open failed.
        case failed(String)
    }

    /// The folder `parts` below `home`, each part opened through no link and made (with `create`'s mode) when it is
    /// missing and `create` is given. `home` itself is the user's: links above it are the system's and are followed.
    /// Each part must be a real folder of this user's, so nothing the install makes, locks or renames there can be led
    /// outside `~/.local/bin` or the data root.
    static func openBelowHome(_ home: String, _ parts: [String], create: mode_t?) -> Below {
        var current = Darwin.open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard current >= 0 else { return .failed("\(home): \(String(cString: strerror(errno)))") }
        var path = home
        for part in parts {
            path += "/" + part
            var made = false
            while true {
                switch look(current, part) {
                case .absent:
                    guard let mode = create, !made else { close(current); return .absent }
                    made = true
                    if mkdirat(current, part, mode) != 0, errno != EEXIST {
                        let code = errno
                        close(current)
                        return .failed("\(path): \(String(cString: strerror(code)))")
                    }
                    continue
                case .notKnown(let code):
                    close(current)
                    return .failed("\(path): \(String(cString: strerror(code)))")
                case .item(let seen):
                    guard seen.type == UInt32(S_IFDIR), seen.owner == getuid() else { close(current); return .notAFolder(path) }
                    guard let next = open(current, part) else {
                        let code = errno
                        close(current)
                        return code == ELOOP || code == ENOTDIR ? .notAFolder(path) : .failed("\(path): \(String(cString: strerror(code)))")
                    }
                    close(current)
                    // The folder opened is the one looked at (not one swapped in between).
                    guard identity(of: next) == seen else { close(next); return .notAFolder(path) }
                    current = next
                }
                break
            }
        }
        return .folder(current)
    }

    /// The folder at `path`, with no link below `home` (the home folder, and what is above it, are the system's), or none
    /// at all for a path outside it. With `create`, missing parts are made owner-only. The last part must be a folder of
    /// this user's. For the app's own support folder (B2a round 2, finding 4).
    static func openFolder(_ path: String, home: String, create: Bool) -> Int32? {
        if case .open(let fd) = openFolderChecked(path, home: home, create: create) { return fd }
        return nil
    }

    /// What the walk of `openFolder` found (B2a round 3, finding 5): the folder, open; a part that is surely missing,
    /// reached through real folders only (`missing`); or anything else, a link on the way included (`refused`).
    enum OpenedFolder { case open(Int32), missing, refused }

    static func openFolderChecked(_ path: String, home: String, create: Bool) -> OpenedFolder {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        guard path.hasPrefix("/"), !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return .refused }
        let below = home.count > 1 && path.hasPrefix(home + "/")
        var fd = Darwin.open(below ? home : "/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return .refused }
        let rest = below ? String(path.dropFirst(home.count + 1)).split(separator: "/").map(String.init) : parts
        for part in rest {
            var next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0, errno == ENOENT, create, mkdirat(fd, part, 0o700) == 0 || errno == EEXIST {
                next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            let failure = errno
            close(fd)
            guard next >= 0 else { return failure == ENOENT ? .missing : .refused }
            fd = next
        }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid() else { close(fd); return .refused }
        return .open(fd)
    }

    /// The folder's own path as the system knows it now (`F_GETPATH`): no link in it. For the programs that take a
    /// path (`tar -C`, the staged CLI); each use is checked against the folder held open.
    static func path(of fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
        return String(cString: buffer)
    }

    /// `path` is, without following a final link, the folder with `identity`.
    static func leads(_ path: String, to identity: ItemIdentity?) -> Bool {
        guard let identity else { return false }
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return self.identity(of: fd) == identity
    }

    /// The names in the folder `fd` (its descriptor is left open), read from its start; nil when the listing failed
    /// part way, so a partial listing never stands for a complete one (round 1, notes).
    static func names(in fd: Int32, limit: Int = .max) -> [String]? {
        let copy = dup(fd)
        guard copy >= 0, let dir = fdopendir(copy) else { if copy >= 0 { close(copy) }; return nil }
        defer { closedir(dir) }
        // A duplicate shares the original's position: start from the beginning.
        rewinddir(dir)
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { return nil }
                break
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if name != "." && name != ".." {
                guard names.count < limit else { return nil }
                names.append(name)
            }
        }
        return names
    }

    /// A regular file's SHA-256, size and permission bits, read through no link and without waiting on anything else.
    static func hash(_ parent: Int32, _ name: String) -> (sha256: String, size: Int64, mode: UInt16)? {
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return hash(fd)
    }

    /// The same, for an open descriptor read from its start.
    static func hash(_ fd: Int32) -> (sha256: String, size: Int64, mode: UInt16)? {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, lseek(fd, 0, SEEK_SET) == 0 else { return nil }
        var hasher = SHA256()
        var size: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            hasher.update(data: buffer[0 ..< n])
            size += Int64(n)
        }
        let sha = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (sha, size, UInt16(st.st_mode & 0o7777))
    }

    /// What a walk found.
    enum Walked: Equatable {
        case entries([InstallJournal.Entry])
        /// Something that is neither a plain file nor a folder (a link, a pipe…): a change, not a read failure (B2a
        /// round 2, finding 3). Its path.
        case wrongKind(String)
        /// A look, a listing or a read failed.
        case unreadable
    }

    /// Every entry under the folder `fd`, by path relative to it, with each file's hash and each entry's identity.
    static func walkChecked(_ fd: Int32, prefix: String = "") -> Walked {
        guard let names = names(in: fd) else { return .unreadable }
        var entries: [InstallJournal.Entry] = []
        for name in names.sorted() {
            let path = prefix.isEmpty ? name : prefix + "/" + name
            guard case .item(let id) = look(fd, name) else { return .unreadable }
            switch Int32(id.type) {
            case Int32(S_IFREG):
                guard let h = hash(fd, name) else { return .unreadable }
                entries.append(.init(path: path, kind: .file, sha256: h.sha256, size: h.size, mode: h.mode, identity: id))
            case Int32(S_IFDIR):
                guard let sub = open(fd, name) else { return .unreadable }
                defer { close(sub) }
                var st = stat()
                guard fstat(sub, &st) == 0 else { return .unreadable }
                entries.append(.init(path: path, kind: .folder, mode: UInt16(st.st_mode & 0o7777), identity: id))
                switch walkChecked(sub, prefix: path) {
                case .entries(let inner): entries += inner
                case let other: return other
                }
            default:
                return .wrongKind(path)
            }
        }
        return .entries(entries)
    }

    /// The same, nil for anything but plain files and folders that could all be read.
    static func walk(_ fd: Int32, prefix: String = "") -> [InstallJournal.Entry]? {
        if case .entries(let all) = walkChecked(fd, prefix: prefix) { return all }
        return nil
    }

    static func depth(_ e: InstallJournal.Entry) -> Int { e.path.split(separator: "/").count }

    /// Removes recorded entries under the folder `fd`, deepest first, each only while it is the very item the journal
    /// recorded (B2a rounds 1 and 2, finding 3/1): reached through folders that are each the recorded ones, with its
    /// recorded identity, and, for a file, the recorded size, permission bits and SHA-256. An entry recorded without an
    /// identity (an interrupted unpack: only its listing was journaled) is not shown to be ours, and stays. Nothing
    /// unrecorded is touched, so a folder holding something else stays (§18 N2). Only a folder of ours, by its identity,
    /// is made writable by us first. True when every recorded entry is gone.
    @discardableResult
    static func removeRecorded(_ fd: Int32, _ entries: [InstallJournal.Entry]) -> Bool {
        let byPath = Dictionary(entries.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        // The folders a path goes through, each checked against its record (when it has one).
        func openParent(_ parts: [String]) -> Int32?? {
            var current = fd
            var walked: [String] = []
            for part in parts.dropLast() {
                walked.append(part)
                switch look(current, part) {
                case .absent: if current != fd { close(current) }; return .some(nil)   // gone: nothing of it left here
                case .notKnown: if current != fd { close(current) }; return nil
                case .item(let id):
                    let record = byPath[walked.joined(separator: "/")]
                    guard id.type == UInt32(S_IFDIR), id.owner == getuid(), record?.identity == nil || record?.identity == id,
                          let next = open(current, part), identity(of: next) == id else {
                        if current != fd { close(current) }
                        return nil
                    }
                    if current != fd { close(current) }
                    current = next
                }
            }
            return .some(current)
        }
        // Folders of ours (by identity) made writable by us first, outermost first, so what is inside can be removed.
        for entry in entries.filter({ $0.kind == .folder && $0.identity != nil }).sorted(by: { depth($0) < depth($1) }) {
            let parts = entry.path.split(separator: "/").map(String.init)
            guard case .some(.some(let parent)) = openParent(parts) else { continue }
            defer { if parent != fd { close(parent) } }
            guard let folder = open(parent, parts.last!) else { continue }
            if identity(of: folder) == entry.identity { _ = fchmod(folder, mode_t(entry.mode ?? 0o700) | 0o700) }
            close(folder)
        }
        var gone = true
        for entry in entries.sorted(by: { depth($0) > depth($1) }) {
            let parts = entry.path.split(separator: "/").map(String.init)
            guard case .some(let opened) = openParent(parts) else { gone = false; continue }
            guard let parent = opened else { continue }
            defer { if parent != fd { close(parent) } }
            let name = parts.last!
            switch look(parent, name) {
            case .absent: continue
            case .notKnown: gone = false
            case .item(let id):
                if let recorded = entry.identity {
                    // The same item, unchanged: anything else at this name is not ours.
                    guard id == recorded else { gone = false; continue }
                    if entry.kind == .file {
                        guard let h = hash(parent, name), h.sha256 == entry.sha256, h.size == entry.size, h.mode == entry.mode else {
                            gone = false; continue
                        }
                        if unlinkat(parent, name, 0) != 0, errno != ENOENT { gone = false }
                    } else if unlinkat(parent, name, AT_REMOVEDIR) != 0, errno != ENOENT {
                        gone = false
                    }
                } else {
                    // Nothing shows that this transaction made it: left where it is.
                    gone = false
                }
            }
        }
        return gone
    }

    /// The listing's entries with the folders it implies (a listed `a/b/c` implies `a` and `a/b`), as `tar` makes them.
    static func withImpliedFolders(_ listed: [InstallJournal.Entry]) -> [InstallJournal.Entry] {
        var seen = Set(listed.map(\.path))
        var all = listed
        for entry in listed {
            var parts = entry.path.split(separator: "/").map(String.init)
            while parts.count > 1 {
                parts.removeLast()
                let folder = parts.joined(separator: "/")
                if seen.insert(folder).inserted { all.append(.init(path: folder, kind: .folder)) }
            }
        }
        return all
    }

    static func sync(_ fd: Int32) -> Bool { fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 }
}
