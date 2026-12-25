import Darwin
import Foundation
import StarterCore

/// Bounded, read-only observations of the trust record and local adoption.
enum CLIProofFiles {
    private struct Stamp: Equatable, Sendable {
        let identity: ItemIdentity
        let size: Int64
        let mode: mode_t
        let changed, changedNS, modified, modifiedNS: Int

        init?(_ st: stat) {
            let kind = st.st_mode & S_IFMT
            guard st.st_uid == getuid(), st.st_mode & 0o6022 == 0,
                  kind == S_IFDIR || (kind == S_IFREG && st.st_nlink == 1 && st.st_size >= 0) else { return nil }
            identity = ItemIdentity(device: Int64(st.st_dev), inode: UInt64(st.st_ino), type: UInt32(kind), owner: st.st_uid)
            size = st.st_size
            mode = st.st_mode
            changed = st.st_ctimespec.tv_sec
            changedNS = st.st_ctimespec.tv_nsec
            modified = st.st_mtimespec.tv_sec
            modifiedNS = st.st_mtimespec.tv_nsec
        }

        static func of(_ fd: Int32) -> Stamp? {
            var st = stat()
            return fstat(fd, &st) == 0 ? Stamp(st) : nil
        }

        static func at(_ fd: Int32, _ name: String) -> Stamp? {
            var st = stat()
            return fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 ? Stamp(st) : nil
        }
    }

    /// The caller checks the descriptor and the directory entry again after use.
    private static func readRecord(_ fd: Int32, size: Int64) -> Data? {
        guard size > 0, size <= 1 << 20 else { return nil }
        var result = Data(count: Int(size))
        let complete = result.withUnsafeMutableBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.read(fd, raw.baseAddress! + offset, min(65536, raw.count - offset))
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
        var byte: UInt8 = 0
        guard complete, Darwin.read(fd, &byte, 1) == 0 else { return nil }
        return result
    }

    private static func record(_ folder: Int32, _ name: String) -> (Data, Stamp)? {
        guard let before = Stamp.at(folder, name), before.mode & S_IFMT == S_IFREG,
              before.size > 0, before.size <= 1 << 20 else { return nil }
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard Stamp.of(fd) == before, let bytes = readRecord(fd, size: before.size),
              Stamp.of(fd) == before, Stamp.at(folder, name) == before,
              JSONShape.hostObject(bytes) != nil else { return nil }
        return (bytes, before)
    }

    // ReleaseTrustStore.readFile has no byte limit. Use its parser on the same
    // atomic record, read through the pinned data directory, without a lock or write.
    static func floor(home: URL, expectedRoot: ItemIdentity? = nil) -> ReleaseTrustStore.Floor {
        let root = CLIPaths.dataRoot(home: home).path
        let name = CLIPaths.trustFile(home: home).lastPathComponent
        guard let folder = UpdateStaging.openFolder(root, home: "/") else { return .unreadable("data root") }
        defer { close(folder) }
        guard let stamp = Stamp.of(folder), expectedRoot == nil || stamp.identity == expectedRoot else {
            return .unreadable("data root")
        }
        let result: ReleaseTrustStore.Floor
        if InstallFS.look(folder, name) == .absent {
            result = .absent
        } else {
            guard let (bytes, _) = record(folder, name), let state = ReleaseTrustStore.parse(bytes) else {
                return .unreadable("trust record")
            }
            let domain = ReleasePolicy.production(repository: CLIPaths.repository).trustDomain
            result = state.domains[domain].map { .value($0) } ?? .absent
        }
        guard RunnerBinding.directory(root) == stamp.identity else { return .unreadable("data root changed") }
        return result
    }

    struct Ownership: Equatable, Sendable {
        private let adoption: Adoption
        private let support: ItemIdentity
        private let data: ItemIdentity
        private let recordStamp: Stamp
        private let binary, bundle, bin: Stamp

        /// This build's own installation. A lab build has a private one and
        /// never names the release's places.
        static func executable(home: URL) -> URL {
            Flavor.onlyExecutable(home: home).map { URL(fileURLWithPath: $0, isDirectory: false) }
                ?? CLIPaths.binFolder(home: home).appendingPathComponent(CLIPaths.binaryName, isDirectory: false)
        }

        static func dataRoot(home: URL) -> String {
            Flavor.expectedDataRoot(home: home) ?? CLIPaths.dataRoot(home: home).path
        }

        /// Start from the local record alone. Ownership must have observed
        /// the very same directory and file as this first bounded read.
        static func readForDisplay(home: URL) -> (adoption: Adoption, owner: Self)? {
            guard !Thread.isMainThread else { return nil }
            let paths = HostPaths.standard(home: home)
            guard let host = UpdateStaging.openFolder(paths.support.path, home: "/") else { return nil }
            defer { close(host) }
            guard let folder = Stamp.of(host), folder.mode & 0o077 == 0,
                  InstallFS.path(of: host)?.utf8.elementsEqual(paths.support.path.utf8) == true,
                  let (bytes, stamp) = CLIProofFiles.record(host, paths.adoption.lastPathComponent),
                  stamp.mode & 0o7777 == 0o600,
                  let adoption = try? JSONDecoder().decode(Adoption.self, from: bytes),
                  let owner = Self(home: home, adoption: adoption),
                  owner.support == folder.identity, owner.recordStamp == stamp else { return nil }
            return (adoption, owner)
        }

        init?(home: URL, adoption a: Adoption) {
            let paths = HostPaths.standard(home: home)
            let program = Self.executable(home: home)
            let folder = program.deletingLastPathComponent(), path = program.path
            guard a.schema == 1, let id = a.adoptionID, RunnerAction.id(id),
                  a.hostedEstablished || (a.hostedConsent && a.permissionsPassed != nil),
                  a.executable.utf8.elementsEqual(path.utf8),
                  a.dataRoot.utf8.elementsEqual(Self.dataRoot(home: home).utf8),
                  let data = RunnerBinding.dataFolder(a.dataRoot),
                  let host = UpdateStaging.openFolder(paths.support.path, home: "/") else { return nil }
            defer { close(host) }
            guard let support = Stamp.of(host), support.mode & 0o077 == 0,
                  let (bytes, record) = CLIProofFiles.record(host, paths.adoption.lastPathComponent),
                  record.mode & 0o7777 == 0o600,
                  let current = try? JSONDecoder().decode(Adoption.self, from: bytes), current == a,
                  current.executable.utf8.elementsEqual(a.executable.utf8),
                  current.dataRoot.utf8.elementsEqual(a.dataRoot.utf8),
                  RunnerBinding.directory(paths.support.path) == support.identity,
                  let fd = UpdateStaging.openFolder(folder.path, home: "/") else { return nil }
            defer { close(fd) }
            guard let bin = Stamp.of(fd), let binary = Stamp.at(fd, program.lastPathComponent),
                  binary.mode & S_IFMT == S_IFREG, binary.mode & S_IXUSR != 0,
                  let bundle = Stamp.at(fd, CLIPaths.bundleName), bundle.mode & S_IFMT == S_IFDIR,
                  InstallFS.path(of: fd)?.utf8.elementsEqual(folder.path.utf8) == true,
                  Finder.pathProblem(path, home: home) == nil,
                  RunnerBinding.directory(folder.path) == bin.identity else { return nil }
            adoption = a
            self.support = support.identity
            self.data = data
            recordStamp = record
            self.bin = bin
            self.binary = binary
            self.bundle = bundle
        }

        func current(home: URL, adoption a: Adoption) -> Bool {
            a == adoption && Ownership(home: home, adoption: a) == self
        }

        func matches(_ local: RunnerBinding.Local) -> Bool {
            guard let a = local.records.adoption.value, a == adoption,
                  a.executable.utf8.elementsEqual(adoption.executable.utf8),
                  a.dataRoot.utf8.elementsEqual(adoption.dataRoot.utf8) else { return false }
            return support == local.support && data == local.data && binary.identity == local.executable
                && binary.changed == local.seconds && binary.changedNS == local.nanos
        }
    }
}
