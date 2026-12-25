import Darwin
import Foundation

/// One host's static check. Keep the inode open for the entire observation.
/// A match still requires the current running code of the particular peer.
final class AssistantLocalImage: Equatable, Sendable {
    struct Stamp: Equatable, Sendable {
        let item: ItemIdentity
        let mode: mode_t
        let size: Int64
        let changed, changedNS, modified, modifiedNS: Int

        init?(_ st: stat) {
            guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_uid == getuid(),
                  st.st_mode & S_IXUSR != 0, st.st_mode & 0o022 == 0, st.st_size > 0 else { return nil }
            item = ItemIdentity(device: Int64(st.st_dev), inode: UInt64(st.st_ino),
                                type: UInt32(S_IFREG), owner: st.st_uid)
            mode = st.st_mode
            size = st.st_size
            changed = st.st_ctimespec.tv_sec
            changedNS = st.st_ctimespec.tv_nsec
            modified = st.st_mtimespec.tv_sec
            modifiedNS = st.st_mtimespec.tv_nsec
        }
    }

    private struct Observation: Equatable, Sendable {
        let path, resolved: Data
        let stamp: Stamp

        init?(_ path: String, fd: Int32) {
            guard let real = realpath(path, nil) else { return nil }
            defer { free(real) }
            var file = stat(), entry = stat()
            guard let resolved = String(validatingCString: real),
                  InstallFS.path(of: fd)?.utf8.elementsEqual(resolved.utf8) == true,
                  access(path, R_OK) == 0, lstat(path, &entry) == 0, let stamp = Stamp(entry),
                  fstat(fd, &file) == 0, Stamp(file) == stamp else { return nil }
            self.path = Data(path.utf8)
            self.resolved = Data(resolved.utf8)
            self.stamp = stamp
        }
    }

    private let fd: Int32
    private let original: Observation
    private let hash: String

    init?(path: String, validating: (URL) -> String?) {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: false)
        guard url.path.utf8.elementsEqual(path.utf8), let before = Observation(path, fd: fd),
              let hash = validating(url),
              UpdateProducts.isCDHash(hash), Observation(path, fd: fd) == before else {
            close(fd)
            return nil
        }
        self.fd = fd
        original = before
        self.hash = hash
    }

    deinit { close(fd) }

    static func == (lhs: AssistantLocalImage, rhs: AssistantLocalImage) -> Bool { lhs === rhs }

    func checkedHash(of image: Proc.Image, path: String, executable: ItemIdentity, runningPath: String,
                     dynamic: (Proc.Image, String) -> String?) -> String? {
        guard original.path.elementsEqual(path.utf8), original.resolved.elementsEqual(runningPath.utf8),
              original.stamp.item == executable, Observation(path, fd: fd) == original,
              let current = dynamic(image, path), current == hash, Observation(path, fd: fd) == original
        else { return nil }
        return current
    }
}
