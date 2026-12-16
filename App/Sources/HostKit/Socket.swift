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
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8))
        }
        // The limit is for the whole request: connecting and sending count, not only the wait for the answer.
        let deadline = Date().addingTimeInterval(seconds)
        func wait(_ events: Int32) -> Bool {
            while true {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { return false }
                var p = pollfd(fd: fd, events: Int16(events), revents: 0)
                let ready = poll(&p, 1, Int32(max(1, remaining * 1000)))
                if ready > 0 { return true }
                if ready == 0 { return false }
                if errno != EINTR { return false }
            }
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) } }
        if connected != 0 {
            guard errno == EINPROGRESS || errno == EAGAIN else { return .failure(errno == ENOENT ? .noSocket : .refused) }
            guard wait(POLLOUT) else { return .failure(.timeout) }
            var problem: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &problem, &size) == 0, problem == 0 else { return .failure(.refused) }
        }

        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { return .failure(.wrongPeer) }

        var body = object
        body["ref"] = ref
        guard var line = try? JSONSerialization.data(withJSONObject: body) else { return .failure(.refused) }
        line.append(0x0A)
        // No request bytes have been written yet. Check this connection,
        // even if another socket at the same path was verified a moment ago.
        if let verifyPeer, !verifyPeer(fd) { return .failure(.wrongPeer) }
        #if DRIVER && B7_GUEST
        // All app and starter requests share this write boundary, including
        // unsupported verbs. Never send an unrecorded frame during V9f.
        if VMRun.vmSocketEnabled {
            guard VMRun.vmSocketRecord(body) else { return .failure(.refused) }
        }
        #endif
        var timedOut = false
        let sent = line.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN { if wait(POLLOUT) { continue }; timedOut = true; return false }
                    return false
                }
                offset += n
            }
            return true
        }
        guard sent else { return .failure(timedOut ? .timeout : .closed) }

        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return .failure(.timeout) }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&p, 1, Int32(max(1, remaining * 1000)))
            if ready < 0 { if errno == EINTR { continue }; return .failure(.closed) }
            if ready == 0 { return .failure(.timeout) }
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR || errno == EAGAIN { continue }; return .failure(.closed) }
            if n == 0 { return .failure(.closed) }
            pending.append(buffer, count: n)
            if pending.count > 8 << 20 { return .failure(.tooLong) }
            while let newline = pending.firstIndex(of: 0x0A) {
                let lineData = pending.subdata(in: pending.startIndex..<newline)
                pending.removeSubrange(pending.startIndex...newline)
                guard let reply = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else { continue }
                guard "\(reply["ref"] ?? "")" == ref else { continue }
                if reply["type"] as? String == type { return .success(reply) }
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
