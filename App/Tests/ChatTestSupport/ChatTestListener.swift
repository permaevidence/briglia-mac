import Darwin
import Foundation

/// A local listener driven by the test. Only the test can advance the
/// server to another line, close the stream or answer a request.
open class ChatTestListener {
    package let url = URL(fileURLWithPath: "/tmp/chat-\(UUID().uuidString).sock")
    private var listener: Int32 = -1
    private var client: Int32 = -1
    private var pending = Data()

    package init(listen: Bool = true) throws {
        if listen { try openListener() }
    }

    deinit {
        hangUp()
        if listener >= 0 { close(listener) }
        unlink(url.path)
    }

    package func openListener() throws {
        unlink(url.path)
        listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(url.path.utf8)) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0, Darwin.listen(listener, 8) == 0 else { throw POSIXError(.EADDRINUSE) }
    }

    /// GitHub's shared Macs need several times as long as a real one.
    package static let slow: Double = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == nil ? 1 : 5
    /// A short wait only lets the window catch up. From 0.3 s on, the test
    /// means that length itself, for example an interruption.
    package static func pause(_ seconds: Double) -> Double { seconds < 0.3 ? seconds * slow : seconds }
    /// How long the main thread may be busy at once.
    package static let smoothMS: Double = slow == 1 ? 50 : 500

    /// Milliseconds. Only a busy Mac needs them.
    private static let patience: Int32 = 10_000

    private func ready(_ fd: Int32, timeout: Int32 = 0) -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&p, 1, timeout) > 0
    }

    package var hasConnection: Bool { ready(listener) }
    package var hasRequest: Bool { !pending.isEmpty || ready(client) }

    /// The app gives up a connection that stays silent, and then macOS refuses
    /// to set its options. Like the CLI, go on to the next one.
    /// `leaving`: the app is expected to turn this peer away at once.
    package func accept(leaving: Bool = false) throws {
        hangUp()
        while ready(listener, timeout: Self.patience) {
            client = Darwin.accept(listener, nil, nil)
            var one: Int32 = 1
            var limit = timeval(tv_sec: 10, tv_usec: 0)
            guard client >= 0 else { throw POSIXError(.ENOTCONN) }
            if setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0,
               setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size)) == 0 { return }
            hangUp()
            if leaving { return }
        }
        throw POSIXError(.ETIMEDOUT)
    }

    package func hangUp() {
        if client >= 0 { close(client) }
        client = -1
        pending = Data()
    }

    package func send(_ bytes: Data) throws {
        try bytes.withUnsafeBytes { (data: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < data.count {
                let sent = Darwin.write(client, data.baseAddress!.advanced(by: offset), data.count - offset)
                guard sent > 0 else { throw POSIXError(.EPIPE) }
                offset += sent
            }
        }
    }

    package func line(_ object: [String: Any]) throws {
        try send(JSONSerialization.data(withJSONObject: object) + Data([10]))
    }

    package func readRequest() throws -> [String: Any] {
        while pending.firstIndex(of: 10) == nil {
            guard ready(client, timeout: Self.patience) else { throw POSIXError(.ETIMEDOUT) }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let n = Darwin.read(client, &buffer, buffer.count)
            guard n > 0 else { throw POSIXError(.ECONNRESET) }
            pending.append(contentsOf: buffer.prefix(n))
        }
        guard let end = pending.firstIndex(of: 10) else { throw POSIXError(.EINVAL) }
        guard let object = try JSONSerialization.jsonObject(with: pending[..<end]) as? [String: Any]
        else { throw POSIXError(.EINVAL) }
        pending.removeSubrange(...end)
        return object
    }

    /// Answer a management connection without disturbing the live stream.
    package func answer(type: String, handled: Bool = true, lines: [String] = [], disconnect: Bool = false) throws -> [String: Any] {
        let saved = client
        let buffered = pending
        client = -1
        defer { hangUp(); client = saved; pending = buffered }
        try accept()
        let request = try readRequest()
        guard let ref = request["ref"] as? String else { throw POSIXError(.EINVAL) }
        if !disconnect { try line(["type": type, "handled": handled, "ref": ref, "lines": lines]) }
        return request
    }

    package func submitAnswer(_ request: [String: Any], _ outcome: String, state: String? = nil,
                              notice: String? = nil, code: String? = nil, retry: Bool = false, file: Int? = nil) throws {
        guard request["type"] as? String == "submit", let ref = request["ref"] as? String,
              let id = request["id"] as? String, UUID(uuidString: id) != nil else { throw POSIXError(.EINVAL) }
        let stored = ["accepted", "queued", "held", "already"].contains(outcome)
        var answer: [String: Any] = ["type": stored ? "ack" : "nack", "ref": ref, "id": id, "outcome": outcome]
        answer["state"] = state
        answer["notice"] = notice
        if !stored {
            answer["code"] = code ?? "unknown"
            answer["retry"] = retry
            answer["file"] = file
            answer["error"] = "Example for logs."
        }
        try line(answer)
    }

    package func page(_ ref: String, _ messages: [[String: Any]], next: String? = nil) throws {
        var answer: [String: Any] = ["type": "history_page", "ref": ref, "messages": messages]
        answer["next"] = next
        try line(answer)
    }

    package func refuse(_ ref: String, _ code: String) throws {
        try line(["type": "nack", "ref": ref, "code": code, "error": "Refused"])
    }
}
