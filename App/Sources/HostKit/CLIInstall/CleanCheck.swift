import Darwin
import Foundation
import StarterCore

/// What a file system item is, by `lstat` alone: enough to tell, on a later launch, whether an item the app's own
/// install made is still the same one (Beta B design §3.1, "our own traces don't count").
public struct ItemIdentity: Codable, Equatable, Hashable, Sendable {
    public let device: Int64
    public let inode: UInt64
    /// `S_IFMT` bits: a folder, a file or a link.
    public let type: UInt32
    public let owner: UInt32

    public init(device: Int64, inode: UInt64, type: UInt32, owner: UInt32) {
        self.device = device; self.inode = inode; self.type = type; self.owner = owner
    }

    public enum Look: Equatable, Sendable {
        case absent
        case item(ItemIdentity)
        /// The look itself failed (not "absent"): `EACCES`, `EIO`, …
        case notKnown(Int32)
    }

    /// The item at `path`, never following a final link.
    public static func of(_ path: String) -> Look {
        var st = stat()
        guard lstat(path, &st) == 0 else { return errno == ENOENT || errno == ENOTDIR ? .absent : .notKnown(errno) }
        return .item(ItemIdentity(device: Int64(st.st_dev), inode: UInt64(st.st_ino), type: UInt32(st.st_mode) & UInt32(S_IFMT), owner: st.st_uid))
    }
}

/// An item the app's own install made, as its journal recorded it.
/// - `identity`: the item only with this identity. nil when the journal recorded the intent to make it but not yet its
///   identity (the app may have stopped in between): then any identity, but see `children`.
/// - `children`: for a folder, the names it may hold (nil: any). The data root the trust store made may hold only the
///   trust store's file, its lock and its temporary file (§18 N3); a store replaces the trust file itself, which is why
///   that file's identity is not kept.
public struct OwnedItem: Equatable, Sendable {
    public let identity: ItemIdentity?
    public let children: Set<String>?
    public let childPrefixes: [String]
    /// Its children must each be a plain file of this user's (the data root: the trust store's own files, never a link,
    /// which its lock's open would follow; rounds 1 and 2, finding 5).
    public let plainChildren: Bool
    public init(identity: ItemIdentity?, children: Set<String>? = nil, childPrefixes: [String] = [], plainChildren: Bool = false) {
        self.identity = identity; self.children = children; self.childPrefixes = childPrefixes; self.plainChildren = plainChildren
    }

    /// Whether `names` are all a folder of this kind may hold.
    func allows(_ names: [String]) -> Bool {
        guard let children else { return true }
        return names.allSatisfy { name in children.contains(name) || childPrefixes.contains { name.hasPrefix($0) } }
    }
}

/// Beta B design §3.1 and §18 N1: does this Mac have any trace of Briglia or its predecessor? The app installs the CLI
/// only on a Mac with none. Everything is looked at by `lstat`, before anything is created or opened, and nothing is run.
/// A look that fails (other than "absent") is "not known", which means no install: the friendly screen.
public enum CleanCheck {
    public enum Result: Equatable, Sendable {
        case clean
        /// What was found (paths, or "a running briglia"), for the details.
        case traces([String])
        case notKnown(String)
    }

    /// The places of §3.1 and N1, under `home` (the CLI's defaults without XDG variables, which the app's CLI processes
    /// use), and Beta A's fixed place outside it. The predecessor's: its binary and bundle, its two roots, its staged
    /// upgrade, and the CLI's identity-migration journal and lock. (Its `~/Documents/AdaCLI` is not looked at: the
    /// Documents folder is behind a macOS question, and the official installer handles a migration anyway.)
    public static func places(home: URL) -> [String] {
        let h = home.path
        return [h + "/.local/bin/briglia", h + "/.local/bin/briglia-cli_briglia.bundle",
                h + "/.local/share/briglia", h + "/.config/briglia", h + "/.local/share/briglia-shared",
                h + "/.local/bin/ada", h + "/.local/bin/ada-cli_ada.bundle", h + "/.local/bin/.ada-upgrade-staged-bin",
                h + "/.local/bin/.ada-upgrade-staged-bundle", h + "/.config/ada", h + "/.local/share/ada",
                h + "/.local/state/briglia-migrate", h + "/.local/state/briglia-migrate.lock",
                "/usr/local/bin/briglia"]
    }

    /// The shared placement lock: a free one is neither a trace nor a writer (N1); whether a writer holds it is the
    /// Installing screen's question (§2.4), not this one's. Only a plain file of this user's is a lock file: a link, a
    /// folder or anything else at that name is a `.briglia-*` entry like any other (round 1, finding 8).
    public static let placementLockName = ".briglia-install.lock"

    /// A plain file of this user's.
    public static func isPlainOwnFile(_ id: ItemIdentity) -> Bool { id.type == UInt32(S_IFREG) && id.owner == getuid() }

    /// Whether the item at `path` is a lock file the placement lock can use: a plain file of this user's.
    public static func isLockFile(_ look: ItemIdentity.Look) -> Bool {
        guard case .item(let id) = look else { return false }
        return id.type == UInt32(S_IFREG) && id.owner == getuid()
    }

    /// The folders the install makes things in, below the home folder (round 1, finding 4): each must be absent or a
    /// real folder of this user's. A link there would lead the install outside `~/.local/bin` and the data root.
    public static func installFolders(home: URL) -> [String] {
        [home.path + "/.local", home.path + "/.local/bin", home.path + "/.local/share"]
    }

    /// - `ours`: items this app's own install recorded; one still there with that identity (and, for a folder, nothing
    ///   in it but what was recorded) is not a trace.
    /// - `extraPlaces`: further fixed places (the CLI's identity-migration journal).
    /// - `processes`: the executable paths of running processes (nil: the listing failed).
    /// - `ownFolders`: folders of ours whose programs (the staged CLI running its checks) are not a running Briglia.
    public static func look(home: URL, ours: [String: OwnedItem] = [:], extraPlaces: [String] = [],
                            processes: () -> [String]? = CleanCheck.runningExecutables, ownFolders: [String] = []) -> Result {
        var found: [String] = []
        func consider(_ path: String) -> String? {
            switch ItemIdentity.of(path) {
            case .absent: return nil
            case .notKnown(let e): return "\(path): \(String(cString: strerror(e)))"
            case .item(let identity):
                guard let owned = ours[path], owned.identity == nil || owned.identity == identity else { found.append(path); return nil }
                guard owned.children != nil else { return nil }
                // A folder of ours: only what it may hold (never through a link: a link here is not ours).
                guard identity.type == UInt32(S_IFDIR) else { found.append(path); return nil }
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return "\(path): not listable" }
                if !owned.allows(names) { found.append(path); return nil }
                if owned.plainChildren {
                    for name in names {
                        switch ItemIdentity.of(path + "/" + name) {
                        // A plain file of this user's, as the trust store's own folder rule requires (B2a round 2, finding 5).
                        case .item(let child) where isPlainOwnFile(child): continue
                        case .notKnown(let e): return "\(path)/\(name): \(String(cString: strerror(e)))"
                        default: found.append(path); return nil
                        }
                    }
                }
                return nil
            }
        }
        // The folders the install would make things in: absent, or real folders of this user's.
        for path in installFolders(home: home) {
            switch ItemIdentity.of(path) {
            case .absent: continue
            case .notKnown(let e): return .notKnown("\(path): \(String(cString: strerror(e)))")
            case .item(let id):
                guard id.type == UInt32(S_IFDIR), id.owner == getuid() else {
                    return .notKnown("\(path) is a link, a file or another user's folder: the app installs only into folders of your own")
                }
            }
        }
        for path in places(home: home) + extraPlaces {
            if let unknown = consider(path) { return .notKnown(unknown) }
        }
        // Any staging entry of the CLI's own installer or upgrades in ~/.local/bin.
        let bin = home.appendingPathComponent(".local/bin").path
        switch ItemIdentity.of(bin) {
        case .absent: break
        case .notKnown(let e): return .notKnown("\(bin): \(String(cString: strerror(e)))")
        case .item:
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: bin) else { return .notKnown("\(bin): not listable") }
            for name in names.sorted() where name.hasPrefix(".briglia-") {
                if name == placementLockName, isLockFile(ItemIdentity.of(bin + "/" + name)) { continue }
                if let unknown = consider(bin + "/" + name) { return .notKnown(unknown) }
            }
        }
        guard let running = processes() else { return .notKnown("the process list could not be read") }
        let own = ownFolders.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        if running.contains(where: { path in (path as NSString).lastPathComponent == "briglia" && !own.contains { path.hasPrefix($0) } }) {
            found.append("a running briglia")
        }
        return found.isEmpty ? .clean : .traces(found)
    }

    /// Every running process's executable path, from a read-only listing (nil: the listing failed, or a live process's
    /// program could not be told; round 1, finding 7). A process whose path cannot be read is named by the kernel's
    /// process table instead (its command name, compared as a path's last part is); one that ended meanwhile is left out.
    public static func runningExecutables() -> [String]? {
        runningExecutables(pids: Proc.allPIDs, path: Proc.executable(of:), command: Proc.command(of:))
    }

    static func runningExecutables(pids: () -> [Int32]?, path: (Int32) -> String?, command: (Int32) -> Proc.Command) -> [String]? {
        guard let all = pids() else { return nil }
        var programs: [String] = []
        for pid in all {
            if let p = path(pid) { programs.append(p); continue }
            switch command(pid) {
            case .gone: continue
            case .name(let name): programs.append(name)
            case .cannotTell: return nil
            }
        }
        return programs
    }
}
