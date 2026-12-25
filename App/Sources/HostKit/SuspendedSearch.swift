import Foundation
import Darwin
import StarterCore

/// The search for a child that was spawned suspended and never recorded (design §5.2): this user's
/// stopped processes that run Briglia's executable and carry the launch nonce.
///
/// A listing is complete only when every process was either shown to be somebody else's, by the owner the
/// kernel gives for every PID, or looked at in full. A refused read is never taken for "another user's":
/// the kernel refuses some reads also for this user's own processes, and the child may be one of them.
/// A program without a path (its file is gone) is somebody else's only by its name or its marker.
public enum SuspendedSearch {
    public struct Table {
        public var uid: UInt32
        public var pids: () -> [Int32]?
        public var ownerOf: (Int32) -> Proc.Owner
        public var info: (Int32) -> Proc.Lookup
        public var executableOf: (Int32) -> String?
        public var commandOf: (Int32) -> Proc.Command
        public var environmentOf: (Int32) -> [String: String]?
        public var boot: String

        public static let real = Table(uid: getuid(), pids: Proc.allPIDs, ownerOf: Proc.owner(of:), info: Proc.info,
                                       executableOf: Proc.executable, commandOf: Proc.command(of:), environmentOf: Proc.environment,
                                       boot: Proc.boot)
    }

    public static func list(nonce: String, executables: Set<String>, table: Table) -> SuspendedListing {
        guard let pids = table.pids() else { return .incomplete }
        var found: [ProcessIdentity] = []
        for pid in pids where pid > 1 {
            switch table.ownerOf(pid) {
            case .gone: continue
            case .cannotTell: return .incomplete
            // Positive evidence that it is not the child, which the starter spawned as this user.
            case .uid(let owner): if owner != table.uid { continue }
            }
            // One of this user's own: anything about it that cannot be read may hide the one looked for.
            let info: Proc.Info
            switch table.info(pid) {
            case .found(let i): info = i
            case .gone: continue
            case .cannotTell: return .incomplete
            }
            guard info.stopped else { continue }
            guard let path = table.executableOf(pid) else {
                let command = table.commandOf(pid), carries = table.environmentOf(pid).map { $0["BRIGLIA_HOST_NONCE"] == nonce }
                if executables.allSatisfy({ Proc.surelyAnother(than: $0, command: command, carries: carries) }) { continue }
                return .incomplete
            }
            guard executables.contains(path) else { continue }
            guard let env = table.environmentOf(pid) else { return .incomplete }
            if env["BRIGLIA_HOST_NONCE"] == nonce { found.append(ProcessIdentity(pid: pid, startTime: info.startTime, boot: table.boot)) }
        }
        return .complete(found)
    }
}
