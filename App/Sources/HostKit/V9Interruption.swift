#if DRIVER && (DEBUG || (B7_GUEST && V9_GUEST))
import Darwin
import Foundation
import StarterCore

/// Only the disposable V9 build supplies the kernel observations and delivery.
/// The offline driver tests exercise the same decision with inert images.
public enum V9Interruption {
    static let app = "/Users/bri/Applications/Briglia VM.app"
    static let host = app + "/Contents/MacOS/BrigliaHost"
    static let bin = "/Users/bri/.local/bin/briglia"
    static let data = "/Users/bri/.local/share/briglia"

    struct Stamp: Codable, Equatable, Sendable {
        var process: ProcessIdentity
        var unique: UInt64
        var version: UInt32
    }
    struct Launch: Codable, Equatable, Sendable {
        var starter: Stamp
        var daemon: Stamp
        var nonce: String
    }
    struct Sample {
        var stamp: Stamp
        var image: Proc.Image
        var parent: Int32
        var parentUnique: UInt64
        var uid: UInt32
        var executable: String
        var loaded: String
        var installed: String

        func matches(_ expected: Stamp, _ path: String, _ user: UInt32) -> Bool {
            stamp == expected && stamp.process.pid > 1 && stamp.process.startTime > 0 &&
            stamp.unique != 0 && image.pid == stamp.process.pid && image.version == stamp.version &&
            uid == user && executable == path && !installed.isEmpty && loaded == installed
        }
    }

    // Only the two images captured here can ever reach deliver. In particular
    // an exec of the same file during either recheck is still a different image.
    static func interrupt(_ launch: Launch, user: UInt32, endDaemon: Bool,
                          record: () -> LaunchRecord?, sample: (Int32) -> Sample?,
                          answering: (Proc.Image) -> Bool, deliver: (Proc.Image) -> Bool,
                          gone: (Int32) -> Bool, pause: () -> Void) -> String? {
        let s = launch.starter, d = launch.daemon
        func current() -> Bool {
            guard let r = record() else { return false }
            return r.phase == .running && !r.neverRan && !launch.nonce.isEmpty && r.nonce == launch.nonce &&
                r.process == d.process && r.unique == d.unique
        }
        func child(_ parent: Int32) -> Proc.Image? {
            guard let a = sample(d.process.pid), a.matches(d, bin, user),
                  a.parent == parent, a.parentUnique == s.unique else { return nil }
            return a.image
        }
        func parent() -> Proc.Image? {
            guard let a = sample(s.process.pid), a.matches(s, host, user), a.parent == 1 else { return nil }
            return a.image
        }
        guard user != 0, s.process.pid != d.process.pid, s.unique != d.unique,
              s.process.boot == d.process.boot, d.process.boot != Proc.unknownBoot,
              current(), let starter = parent(), let daemon = child(s.process.pid),
              answering(daemon), current(), child(s.process.pid) == daemon, parent() == starter,
              current(), deliver(starter) else { return nil }

        // launchd may already have ended the child. Never interpret a live
        // replacement, failed audit lookup or permission error as disappearance.
        for _ in 0..<300 {
            if gone(s.process.pid) {
                if gone(d.process.pid) { return endDaemon ? "exited" : nil }
                guard current(), child(1) == daemon else { return nil }
                if !endDaemon { return "orphan" }
                guard current(), child(1) == daemon, deliver(daemon) else { return nil }
                for _ in 0..<750 {
                    if gone(d.process.pid) { return "delivered" }
                    pause()
                }
                return nil
            }
            pause()
        }
        return nil
    }

    struct Request: Codable, Equatable, Sendable {
        let scenario: String
        let id: String
        let generation: Int
        let instance: String
        let image: Int
        let nonce: String

        func matches(_ owner: OwnerStatus, _ launch: Launch) -> Bool {
            owner.pid == launch.daemon.process.pid && owner.startTime == launch.daemon.process.startTime &&
            owner.instanceID == instance && owner.image == image && image > 0 &&
            owner.ownerKind == "host" && owner.version == "0.2.84" && owner.sequence == 9101 &&
            owner.dataRoot == V9Interruption.data && owner.updates?.executable == V9Interruption.bin && owner.phonesPaired == 1 &&
            owner.updates?.generation == generation && owner.updates?.active?.id == id &&
            owner.updates?.active?.origin == .phone && owner.updates?.active?.waitingFor == .free &&
            nonce == launch.nonce
        }
    }

    // Only absence calls for another poll. Pin both records across the marker
    // read, since the result itself is just a string without a launch nonce.
    static func waitForInterruption(replacement: Stamp, once: () -> Bool,
                                    request: () -> Request?, launch: () -> Launch?,
                                    interrupted: () -> Stored<String>, now: () -> Double,
                                    pause: (Double) -> Void) -> String? {
        let deadline = now() + 20
        guard once(), let cut = request(), cut.scenario == "daemon_ended",
              cut.generation >= 0, cut.image > 0,
              [cut.id, cut.instance, cut.nonce].allSatisfy({ JSONValue.matches($0, "^[0-9a-f]{32}$") }),
              let original = launch(), original.nonce == cut.nonce else { return nil }
        let stamps = [original.starter, original.daemon, replacement]
        let boot = replacement.process.boot
        guard !boot.isEmpty, boot != Proc.unknownBoot,
              stamps.allSatisfy({ $0.process.boot == boot && $0.process.pid > 1 &&
                                  $0.process.startTime > 0 && $0.unique != 0 }),
              Set(stamps.map { $0.process.pid }).count == 3, Set(stamps.map(\.unique)).count == 3,
              original.starter.process.startTime <= original.daemon.process.startTime,
              original.daemon.process.startTime <= replacement.process.startTime else { return nil }

        while now() < deadline {
            let result = interrupted()
            guard once(), request() == cut, launch() == original else { return nil }
            let remaining = deadline - now()
            guard remaining > 0 else { return nil }
            switch result {
            case .absent: pause(min(0.02, remaining))
            case .value(let value) where value == "delivered" || value == "exited": return value
            default: return nil
            }
        }
        return nil
    }

    #if B7_GUEST && V9_GUEST
    static let paths = HostPaths.standard()
    static func file(_ name: String) -> URL { VMRun.root.appendingPathComponent(name) }
    static var enabled: Bool {
        NSUserName() == "bri" && NSHomeDirectory() == "/Users/bri" && getuid() == geteuid() &&
        Flavor.releaseSequence == 1 && Proc.boot != Proc.unknownBoot &&
        FileManager.default.fileExists(atPath: file("v9-relays").path)
    }
    static func stamp(_ pid: Int32) -> Stamp? {
        guard let image = Proc.image(of: pid), let p = Proc.identity(of: pid),
              let u = Proc.unique(of: pid), Proc.image(of: pid) == image else { return nil }
        return Stamp(process: p, unique: u.id, version: image.version)
    }
    static func launched(_ record: LaunchRecord) {
        guard enabled, let starter = stamp(getpid()), let p = record.process, let daemon = stamp(p.pid),
              daemon.process == p, daemon.unique == record.unique else { return }
        JSONFile.write(Launch(starter: starter, daemon: daemon, nonce: record.nonce), to: file("v9-launch"))
    }

    // Keep launchd's replacement out of orphan recovery until run() has
    // observed both originals gone. No outcome grants or records success.
    public static func waitBeforeRecovery() {
        guard enabled, getppid() == 1, Proc.executable(of: getpid()) == host,
              let replacement = stamp(getpid()) else { return }
        _ = waitForInterruption(replacement: replacement, once: {
            var st = stat()
            return enabled && lstat(file("v9-once").path, &st) == 0 &&
                st.st_mode & S_IFMT == S_IFDIR && st.st_uid == getuid()
        }, request: { JSONFile.read(Request.self, at: file("v9-cut")).value }, launch: {
            guard let original = JSONFile.read(Launch.self, at: file("v9-launch")).value,
                  let record = JSONFile.read(LaunchRecord.self, at: paths.launch).value,
                  record.phase == .running, !record.neverRan, record.nonce == original.nonce,
                  record.process == original.daemon.process, record.unique == original.daemon.unique else { return nil }
            return original
        }, interrupted: { JSONFile.read(String.self, at: file("v9-interrupted")) },
           now: Driver.monotonicSeconds, pause: { usleep(useconds_t($0 * 1_000_000)) })
    }

    public static func run() -> Bool {
        guard enabled, FileManager.default.currentDirectoryPath == "/Users/bri/vmapp",
              Proc.executable(of: getpid()) == app + "/Contents/MacOS/Briglia",
              let me = Proc.image(of: getpid()), case .pair(let pair) = UpdateIdentity.at(URL(fileURLWithPath: app)),
              UpdateProofs.liveImage(me, expectedCDHash: pair.app, requirement: UpdatePolicy.current.appRequirement),
              let launch = JSONFile.read(Launch.self, at: file("v9-launch")).value,
              let request = JSONFile.read(Request.self, at: file("v9-cut")).value,
              ["starter_killed_daemon_alive", "daemon_ended"].contains(request.scenario),
              request.nonce == launch.nonce, mkdir(file("v9-once").path, 0o700) == 0 else { return false }

        func record() -> LaunchRecord? {
            guard let a = JSONFile.read(Adoption.self, at: paths.adoption).value,
                  a.executable == bin, a.dataRoot == data, a.hostedConsent,
                  JSONFile.read(PendingOperation.self, at: paths.pending) == .absent,
                  JSONFile.read(Launch.self, at: file("v9-launch")).value == launch else { return nil }
            return JSONFile.read(LaunchRecord.self, at: paths.launch).value
        }
        func sample(_ pid: Int32) -> Sample? {
            let starter = pid == launch.starter.process.pid
            let path = starter ? host : bin
            var st = stat()
            guard let image = Proc.image(of: pid), let identity = stamp(pid),
                  case .found(let info) = Proc.info(pid), !info.zombie, !info.stopped,
                  let unique = Proc.unique(of: pid), let exe = Proc.executable(of: pid),
                  exe == path, Driver.resolved(path) == path, lstat(path, &st) == 0,
                  st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(), st.st_nlink == 1,
                  let loaded = Spawn.cdhash(of: image, runningFile: path),
                  let installed = UpdateIdentity.cdhash(URL(fileURLWithPath: path)) else { return nil }
            if starter {
                guard installed == pair.starter, UpdateProofs.liveImage(image, expectedCDHash: pair.starter,
                                             requirement: UpdatePolicy.current.starterRequirement) else { return nil }
            } else {
                guard InstallFS.hash(AT_FDCWD, bin)?.sha256 == "B7_V9_DAEMON_SHA256",
                      let start = Proc.startedWith(pid), start.arguments == [bin, "daemon"],
                      start.environment["BRIGLIA_HOST_NONCE"] == launch.nonce else { return nil }
            }
            guard Proc.image(of: pid) == image else { return nil }
            return Sample(stamp: identity, image: image, parent: info.ppid, parentUnique: unique.parent,
                          uid: info.uid, executable: exe, loaded: loaded, installed: installed)
        }
        func answering(_ image: Proc.Image) -> Bool {
            let result = AppSocket.request(["type": "host_status"], on: DataRoot(data).socket,
                                           expecting: "host_status_result", ref: "v9-cut", limit: 4) { fd in
                AppSocket.peer(fd)?.pid == image.pid && Proc.image(of: image.pid) == image
            }
            guard case .success(let reply) = result, let o = OwnerStatus.decode(reply),
                  (reply["owner"] as? [String: Any])?["nonce"] as? String == request.nonce,
                  o.updates?.managed == true else { return false }
            return request.matches(o, launch)
        }
        guard let result = interrupt(launch, user: getuid(), endDaemon: request.scenario == "daemon_ended",
                                     record: record, sample: sample, answering: answering,
                                     deliver: { image in
                                         if image.pid == launch.starter.process.pid {
                                             let d = launch.daemon
                                             guard Proc.image(of: d.process.pid)?.version == d.version,
                                                   Proc.unique(of: d.process.pid)?.parent == launch.starter.unique
                                             else { return false }
                                         }
                                         return Proc.image(of: image.pid) == image && Proc.signal(image, SIGKILL)
                                     }, gone: { Proc.owner(of: $0) == .gone },
                                     pause: { usleep(20_000) }) else { return false }
        return JSONFile.write(result, to: file("v9-interrupted"))
    }

    // All details stay in private/. Record the successful decision
    // for the original launch, before the next pass can replace pending.json.
    struct Restart: Codable {
        let writer: Stamp
        let daemon: Stamp
        let instance: String
        let image: Int
        let id: String
        let operation: PendingOperation
    }
    static func persisted(_ op: PendingOperation, seen: Driver.Seen) {
        guard enabled, let request = JSONFile.read(Request.self, at: file("v9-cut")).value,
              let original = JSONFile.read(Launch.self, at: file("v9-launch")).value,
              let owner = seen.owner, request.matches(owner, original),
              let writer = stamp(getpid()), let peer = seen.peerImage, peer.pid == owner.pid,
              let record = seen.records.launch.value, record.nonce == request.nonce,
              record.unique == original.daemon.unique, record.process == original.daemon.process,
              JSONFile.read(PendingOperation.self, at: paths.pending).value == op,
              case .found(let info) = Proc.info(owner.pid), info.ppid == 1,
              let daemon = stamp(owner.pid), daemon == original.daemon,
              Proc.image(of: owner.pid) == peer, let image = owner.image, let id = owner.updates?.active?.id else { return }
        JSONFile.write(Restart(writer: writer, daemon: daemon, instance: owner.instanceID, image: image,
                               id: id, operation: op), to: file("v9-restart"))
    }
    struct End: Codable {
        let writer: Stamp
        let record: LaunchRecord
        let pending: PendingOperation?
        let exit: ExitRecord?
    }
    static func ended(_ record: LaunchRecord, seen: Driver.Seen) {
        guard enabled, let request = JSONFile.read(Request.self, at: file("v9-cut")).value,
              record.nonce == request.nonce, let p = record.process, Proc.owner(of: p.pid) == .gone,
              !seen.records.pending.isNotKnown, let writer = stamp(getpid()),
              JSONFile.read(LaunchRecord.self, at: paths.launch).value == record else { return }
        JSONFile.write(End(writer: writer, record: record, pending: seen.records.pending.value,
                           exit: seen.obs.exit.value), to: file("v9-ended"))
    }
    #endif
}
#endif
