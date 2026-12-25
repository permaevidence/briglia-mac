import Darwin
import Foundation

/// A damaged bundle can have the very same signature as its replacement. Even then the two
/// directory entries are different. A link or an unreadable path is never evidence of absence.
public enum PlacementObject: Codable, Equatable, Sendable {
    case absent
    case directory(device: Int64, inode: UInt64)

    static func at(_ url: URL) -> PlacementObject? {
        entry(AT_FDCWD, url.path)
    }

    static func entry(_ parent: Int32, _ name: String) -> PlacementObject? {
        var st = stat()
        guard fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT ? .absent : nil }
        guard st.st_mode & S_IFMT == S_IFDIR else { return nil }
        return .directory(device: Int64(st.st_dev), inode: UInt64(st.st_ino))
    }
}

extension UpdateTransaction {
    /// `replacement` with the number its disk has now (`UpdateStaging.disk`): the damaged copy was in the folder that holds
    /// `installed`, and it is put aside on that folder's disk.
    var replaced: PlacementObject? {
        guard case .directory(_, let inode)? = replacement,
              let folder = UpdateStaging.openFolder(URL(fileURLWithPath: installed).deletingLastPathComponent().path) else { return replacement }
        defer { close(folder) }
        return UpdateStaging.disk(of: folder).map { .directory(device: $0, inode: inode) } ?? replacement
    }
}

extension UpdateSwapper {
    /// The installed path is bound by the caller. Never take a staging root from the journal's log path.
    func stagingRoot(_ t: UpdateTransaction) -> Int32? {
        if t.replacement == nil { return UpdateStaging.openRoot(paths, create: false) }
        return UpdateStaging.openRoot(UpdateStaging.placementRoot(URL(fileURLWithPath: t.installed)), create: false)
    }

    func recoveryDecision(_ t: UpdateTransaction) -> UpdateRecovery {
        let app = URL(fileURLWithPath: t.installed)
        guard let damaged = t.replaced else {
            return UpdateRecovery.decide(t, installed: identity(app), other: otherLook(t))
        }
        guard let here = PlacementObject.at(app) else { return .damaged }
        // Check the inode FIRST. The user may be replacing this exact version after a failed self-test.
        if here == damaged || here == .absent {
            switch otherLook(t) {
            case .absent: return .rolledBack
            case .pair(let pair) where pair == t.new.pair: return .rolledBack
            default: return .damaged
            }
        }
        guard identity(app) == .pair(t.new.pair) else { return .damaged }
        return t.phase == .verified || t.phase == .switched ? .awaitingStarter : .proofsAgain
    }

    /// Undo A or B only. The damaged directory goes back to its place but is never launched.
    /// When the path was empty the reverse rename must leave it empty again.
    func undoReplacement(_ t: inout UpdateTransaction, _ damaged: PlacementObject, reason: String) -> Result {
        let app = URL(fileURLWithPath: t.installed)
        guard identity(app) == .pair(t.new.pair), PlacementObject.at(app) != damaged,
              case .open(let unpacked) = openUnpacked(t) else { return markDamage(&t) }
        defer { close(unpacked) }
        guard let parent = UpdateStaging.openFolder(app.deletingLastPathComponent().path) else { return .failed("swap_back") }
        defer { close(parent) }
        guard PlacementObject.entry(unpacked, t.appName) == damaged else { return markDamage(&t) }
        let result = damaged == .absent
            ? UpdateStaging.swapEntries(parent, app.lastPathComponent, unpacked, t.appName, intoEmptyPath: true)
            : UpdateStaging.swapEntries(unpacked, t.appName, parent, app.lastPathComponent)
        switch result {
        case .failed, .expired: return .failed("swap_back")
        case .unsure: return .failed("durability")
        case .done:
            guard PlacementObject.at(app) == damaged else { return markDamage(&t) }
            t.swapBacks += 1
            return finishRollback(&t, reason: reason)
        }
    }

    private func markDamage(_ t: inout UpdateTransaction) -> Result {
        t.phase = .damaged
        UpdateTransactionFile.write(t, paths)
        return .damaged
    }

    /// Only the checked new copy after a rollback, or the exact damaged directory after C.
    /// Never recursively sweep a placement folder which could contain another object.
    func cleanReplacement(_ t: UpdateTransaction) -> Bool {
        guard let damaged = t.replaced, t.phase == .complete || t.phase == .rolledBack,
              let root = stagingRoot(t) else { return false }
        defer { close(root) }
        let unpacked: Int32
        switch openUnpacked(t) {
        case .absent: return PlacementObject.entry(root, t.stagingName) == .absent
        case .unknown: return false
        case .open(let fd): unpacked = fd
        }
        defer { close(unpacked) }
        guard let entry = PlacementObject.entry(unpacked, t.appName) else { return false }
        if case .directory(let device, let inode) = entry {
            if t.phase == .complete {
                guard entry == damaged else { return false }
            } else {
                guard entry != damaged, otherLook(t) == .pair(t.new.pair) else { return false }
            }
            guard UpdateStaging.removeTree(unpacked, t.appName, expect: (device, inode)) else { return false }
        }
        guard let disk = UpdateStaging.disk(of: root),
              PlacementObject.entry(root, t.stagingName) == .directory(device: disk, inode: t.stagingInode) else { return false }
        let folder = openat(root, t.stagingName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return false }
        defer { close(folder) }
        guard unlinkat(folder, "unpacked", AT_REMOVEDIR) == 0 else { return false }
        _ = unlinkat(folder, UpdateStaging.lockName, 0)
        return unlinkat(root, t.stagingName, AT_REMOVEDIR) == 0
    }

    /// A completed journal can outlive cleanup. Keep the warning across subsequent window launches.
    func finishReplacement(_ t: inout UpdateTransaction) -> UpdateSwitchResult {
        if t.ambiguousPrevious == true { return .keptPrevious }
        guard identity(URL(fileURLWithPath: t.installed)) == .pair(t.new.pair) else { return .damaged }
        if cleanReplacement(t) { return .done }
        t.ambiguousPrevious = true
        UpdateTransactionFile.write(t, paths)
        return .keptPrevious
    }
}
