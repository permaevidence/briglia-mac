import Foundation
import Darwin

/// One request on Briglia's app socket: connect, check that the peer is this
/// user, send one JSON line, read lines until the one that answers it.
/// Everything else the socket sends (the greeting, history, live events) is
/// skipped. Nothing here keeps a connection.
public enum AppSocket {
    public enum Failure: Error, Equatable {
        case noSocket, refused, wrongPeer, timeout, closed, tooLong
        /// The peer answered this very request with a refusal (`nack`): it does not know the request, or could not do it.
        case unsupported
        case unsupportedCondition
    }

    static func peer(_ fd: Int32) -> Proc.Info? {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, 0 /* SOL_LOCAL */, LOCAL_PEERPID, &pid, &size) == 0,
              size == MemoryLayout<pid_t>.size, pid > 1, case .found(let info) = Proc.info(pid),
              !info.zombie, info.uid == getuid() else { return nil }
        return info
    }

    public static func request(_ object: [String: Any], on socket: URL, expecting type: String, ref: String,
                               limit seconds: Double, verifyPeer: ((Int32) -> Bool)? = nil) -> Result<[String: Any], Failure> {
        var delivery = TransportFailure.notSent
        return exchange(object, on: socket, expecting: type, ref: ref, limit: seconds,
                        policy: .ordinary(verifyPeer), delivery: &delivery)
    }

    struct CheckedFailure: Error, Equatable {
        let reason: Failure
        let delivery: TransportFailure
    }

    private enum Policy {
        case ordinary(((Int32) -> Bool)?)
        case checked((Int32) -> Bool, (Int32, TransportPeer, TransportWrite.Progress) -> Bool)
    }

    /// Both checks are required. The descriptor is borrowed only for the
    /// synchronous check. Finish verification on the calling worker.
    @available(*, noasync)
    static func request(_ object: [String: Any], on socket: URL, expecting type: String, ref: String,
                        limit seconds: Double, verifyPeer: @escaping (Int32) -> Bool,
                        didWrite: ((DispatchTime) -> Void)? = nil,
                        beforeWrite: @escaping (Int32, TransportPeer, TransportWrite.Progress) -> Bool)
        -> Result<[String: Any], CheckedFailure> {
        var delivery = TransportFailure.notSent
        return exchange(object, on: socket, expecting: type, ref: ref, limit: seconds,
                        policy: .checked(verifyPeer, beforeWrite), delivery: &delivery, didWrite: didWrite)
            .mapError { CheckedFailure(reason: $0, delivery: delivery) }
    }

    private static func connectedPeer(_ fd: Int32, uid: uid_t) -> TransportPeer? {
        var user: uid_t = 0, group: gid_t = 0
        guard getuid() == uid, getpeereid(fd, &user, &group) == 0, user == uid,
              let info = peer(fd), let image = Proc.image(of: info.pid) else { return nil }
        return TransportPeer(info, image: image, uid: uid)
    }

    private static func exchange(_ object: [String: Any], on socket: URL, expecting type: String, ref: String,
                                 limit seconds: Double, policy: Policy, delivery: inout TransportFailure,
                                 didWrite: ((DispatchTime) -> Void)? = nil)
        -> Result<[String: Any], Failure> {
        guard let deadline = TransportWrite.deadline(seconds) else { return .failure(.timeout) }
        let originalUID = getuid()
        let path = socket.path
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { return .failure(.tooLong) }
        // Only a real socket file: connecting through a link (a leftover one) would reach another Briglia's socket.
        var st = stat()
        guard lstat(path, &st) == 0 else { return .failure(errno == ENOENT ? .noSocket : .refused) }
        guard st.st_mode & S_IFMT == S_IFSOCK else { return .failure(.refused) }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.refused) }
        defer { close(fd) }
        var one: Int32 = 1
        let flags = fcntl(fd, F_GETFL)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, flags >= 0,
              fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return .failure(.refused) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8))
        }
        // The limit is for the whole request: connecting and sending count, not only the wait for the answer.
        func wait(_ events: Int32, watching original: TransportPeer? = nil) -> Failure? {
            while true {
                let remaining = TransportWrite.milliseconds(until: deadline)
                guard remaining > 0 else { return .timeout }
                var p = pollfd(fd: fd, events: Int16(events), revents: 0)
                // An inherited descriptor can stay open after its owner exits.
                let ready = poll(&p, 1, original == nil ? remaining : min(100, remaining))
                if ready < 0 && errno != EINTR { return events == POLLIN ? .closed : .timeout }
                guard DispatchTime.now() < deadline else { return .timeout }
                if let original {
                    guard connectedPeer(fd, uid: originalUID) == original else { return .wrongPeer }
                    guard DispatchTime.now() < deadline else { return .timeout }
                    if events == POLLOUT, p.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { return .closed }
                }
                if ready > 0 { return nil }
                if ready == 0 && original == nil { return .timeout }
            }
        }
        guard DispatchTime.now() < deadline else { return .failure(.timeout) }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) } }
        if connected != 0 {
            guard errno == EINPROGRESS || errno == EAGAIN else { return .failure(errno == ENOENT ? .noSocket : .refused) }
            if let failure = wait(POLLOUT) { return .failure(failure) }
            var problem: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &problem, &size) == 0, problem == 0 else { return .failure(.refused) }
        }

        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(), uid == originalUID else { return .failure(.wrongPeer) }

        var body = object
        body["ref"] = ref
        guard var line = try? JSONSerialization.data(withJSONObject: body) else { return .failure(.refused) }
        line.append(0x0A)
        // No request bytes have been written yet. Check this connection,
        // even if another socket at the same path was verified a moment ago.
        guard DispatchTime.now() < deadline else { return .failure(.timeout) }
        let original: TransportPeer?
        switch policy {
        case .ordinary(let verifyPeer):
            original = nil
            if let verifyPeer, !verifyPeer(fd) { return .failure(.wrongPeer) }
        case .checked(let verifyPeer, _):
            guard let peer = connectedPeer(fd, uid: originalUID), DispatchTime.now() < deadline,
                  verifyPeer(fd) else { return .failure(.wrongPeer) }
            original = peer
        }
        guard DispatchTime.now() < deadline else { return .failure(.timeout) }
        #if DRIVER && B7_GUEST
        // All app and starter requests share this write boundary, including
        // unsupported verbs. Never send an unrecorded frame during V9f.
        if VMRun.vmSocketEnabled {
            guard VMRun.vmSocketRecord(body) else { return .failure(.refused) }
        }
        #endif
        var input = TransportWrite(line)
        while input.state != .complete {
            let state = input.attempt(on: fd, until: deadline) { actual, progress in
                switch policy {
                case .ordinary: return true
                case .checked(let verifyPeer, let beforeWrite):
                    guard let original, actual == fd, verifyPeer(actual) else { return false }
                    return original.unchanged(until: deadline, reading: { connectedPeer(actual, uid: originalUID) }) {
                        beforeWrite(actual, original, progress)
                    }
                }
            }
            delivery = input.failure
            switch state {
            case .complete, .ready: break
            case .wait:
                if let failure = wait(POLLOUT, watching: original) { return .failure(failure) }
            case .timeout: return .failure(.timeout)
            case .vetoed: return .failure(.wrongPeer)
            case .closed: return .failure(.closed)
            }
        }

        // The entire checked line, including its delimiter, has left this descriptor.
        didWrite?(deadline)

        func finish(_ reply: [String: Any]) -> Result<[String: Any], Failure> {
            if let original, connectedPeer(fd, uid: originalUID) != original { return .failure(.wrongPeer) }
            guard DispatchTime.now() < deadline else { return .failure(.timeout) }
            return .success(reply)
        }

        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            if let failure = wait(POLLIN, watching: original) { return .failure(failure) }
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR || errno == EAGAIN { continue }; return .failure(.closed) }
            if n == 0 { return .failure(.closed) }
            pending.append(buffer, count: n)
            if pending.count > 8 << 20 { return .failure(.tooLong) }
            while let newline = pending.firstIndex(of: 0x0A) {
                guard DispatchTime.now() < deadline else { return .failure(.timeout) }
                let lineData = pending.subdata(in: pending.startIndex..<newline)
                pending.removeSubrange(pending.startIndex...newline)
                guard let reply = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else { continue }
                guard "\(reply["ref"] ?? "")" == ref else { continue }
                if reply["type"] as? String == type {
                    if type == "host_status_result" { return finish(hostReply(reply, line: lineData)) }
                    return finish(reply)
                }
                if type == "quit_result", object["type"] as? String == "quit",
                   object["condition"] as? String == "update_ready",
                   reply["ref"] as? String == ref, reply["type"] as? String == "error" {
                    if reply["attempt"] == nil, reply["message"] as? String == "quit: condition must be idle or confirmed" {
                        return .failure(.unsupportedCondition)
                    }
                    return .failure(.refused)
                }
                if reply["type"] as? String == "nack" { return .failure(.unsupported) }
                if type.hasPrefix("upgrade_") || type == "host_updates_report_result" || type == "command_result" {
                    return .failure(.unsupported)
                }
            }
        }
    }

    // Check the original bytes. Dictionary decoding alone loses repeated
    // members, including escaped spellings and duplicates inside a row.
    static func hostReply(_ reply: [String: Any], line: Data) -> [String: Any] {
        guard JSONShape.hostObject(line) == nil else { return reply }
        var legacy = reply
        var facts = legacy["assistants"] as? [String: Any]
        facts?["runner_api"] = nil
        legacy["assistants"] = facts
        legacy["intent_counter"] = nil
        legacy["display_activity"] = nil
        return legacy
    }
}

/// The running Briglia's own settings page (its browser menu), asked for over the socket. The CLI
/// answers `menu` with an `ack` that carries the link; only a loopback http link is ever returned.
public enum MenuLink {
    public static func ask(on socket: URL, limit: Double = 5) -> URL? {
        let ref = "menu-\(UInt32.random(in: 0 ..< .max))"
        guard case .success(let reply) = AppSocket.request(["type": "menu"], on: socket, expecting: "ack", ref: ref, limit: limit),
              let link = reply["url"] as? String, let url = URL(string: link), url.scheme == "http",
              url.host == "127.0.0.1" || url.host == "localhost" else { return nil }
        return url
    }
}
