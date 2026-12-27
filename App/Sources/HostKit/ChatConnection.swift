import Darwin
import Foundation
import os

struct ChatClock {
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
    var schedule: (DispatchQueue, Double, DispatchWorkItem) -> Void = { queue, delay, work in
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

/// All socket and session work shares one serial queue. Idle assistants have
/// no blocked reader. A write source exists only while a write would block.
final class ChatConnection {
    enum Update {
        case event(ChatWire.Event)
        case disconnected(ChatState.Link)
        case wrongTarget
    }

    private final class Socket {
        let fd: Int32
        var peer: Proc.Info?
        var image: Proc.Image?
        var greetedAt: Double?
        var input = Data()
        var output = Data()

        init(_ fd: Int32) { self.fd = fd }
        deinit { close(fd) }
    }

    let queue = DispatchQueue(label: "Briglia.Chat", qos: .userInitiated)
    let clock: ChatClock
    private let path: String
    private let target: ChatWire.Target
    private let verifyPeer: (Int32) -> Bool
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    private var active: Bool { stopped.withLock { !$0 } }
    private var report: ((Update) -> Void)?
    private var socket: Socket?
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var timer: DispatchWorkItem?
    private var failures = 0
    private var oldPeer: (Proc.Info, Proc.Image?)?

    init(url: URL, target: AssistantTarget, clock: ChatClock, verifyPeer: @escaping (Int32) -> Bool) {
        path = url.path
        self.target = ChatWire.Target(target)
        self.clock = clock
        self.verifyPeer = verifyPeer
    }

    func start(_ report: @escaping (Update) -> Void) {
        queue.async {
            guard self.active else { return }
            self.report = report
            self.connect()
        }
    }

    func stop() {
        stopped.withLock { $0 = true }
        queue.async {
            self.report = nil
            self.disconnect()
        }
    }

    private func disconnect() {
        timer?.cancel()
        timer = nil
        reader?.cancel()
        reader = nil
        writer?.cancel()
        writer = nil
        if let socket {
            shutdown(socket.fd, SHUT_RDWR)
            if let start = socket.greetedAt, clock.now() - start >= 10 { failures = 0 }
        }
        socket = nil
    }

    private func after(_ seconds: Double, _ action: @escaping (ChatConnection) -> Void) {
        timer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.report != nil else { return }
            action(self)
        }
        timer = work
        clock.schedule(queue, seconds, work)
    }

    private func failed(_ reason: Update = .disconnected(.unreachable)) {
        disconnect()
        guard active else { return }
        report?(reason)
        let delays = [0.5, 1, 2, 5, 10]
        let delay = delays[min(failures, delays.count - 1)]
        failures += 1
        after(delay) { $0.connect() }
    }

    func reconnect() {
        guard report != nil, oldPeer == nil else { return }
        disconnect()
        connect()
    }

    private func connect() {
        guard active else { return }
        if let (peer, image) = oldPeer {
            // Check the process without opening another management connection.
            let unchanged: Bool
            switch Proc.info(peer.pid) {
            case .gone: unchanged = false
            case .cannotTell: unchanged = true
            case .found(let current):
                let sameImage = image == nil || (Proc.image(of: peer.pid) ?? image) == image
                unchanged = !current.zombie && current.startTime == peer.startTime && sameImage
            }
            if unchanged {
                after(10) { $0.connect() }
                return
            }
            oldPeer = nil
            failures = 0
        }

        var address = sockaddr_un()
        var st = stat()
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path),
              lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFSOCK else { return failed() }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return failed() }
        let stream = Socket(fd)
        socket = stream
        var one: Int32 = 1
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { return failed() }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        after(10) { $0.failed() }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == 0 {
            connected(stream)
        } else if errno == EINPROGRESS || errno == EAGAIN {
            waitForWrite(stream)
        } else {
            failed()
        }
    }

    private func connected(_ stream: Socket) {
        let fd = stream.fd
        var problem: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        var uid: uid_t = 0, gid: gid_t = 0
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &problem, &size) == 0, problem == 0,
              getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
              let peer = AppSocket.peer(fd), verifyPeer(fd), active else { return failed() }
        stream.peer = peer
        stream.image = Proc.image(of: peer.pid)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, self.socket === stream else { return }
            self.read(stream)
        }
        // Both sources must finish cancellation before the fd can be reused.
        source.setCancelHandler { withExtendedLifetime(stream) {} }
        reader = source
        source.resume()
    }

    private func waitForWrite(_ stream: Socket) {
        let source = DispatchSource.makeWriteSource(fileDescriptor: stream.fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, self.socket === stream else { return }
            self.writer?.cancel()
            self.writer = nil
            if stream.peer == nil { self.connected(stream) }
            else { self.flush(stream) }
        }
        source.setCancelHandler { withExtendedLifetime(stream) {} }
        writer = source
        source.resume()
    }

    func history(ref: String, epoch: Int, cursor: String?) {
        guard active else { return }
        let request = ChatWire.History(ref: ref, target: target, epoch: epoch, cursor: cursor)
        guard var line = try? JSONEncoder().encode(request) else { return failed() }
        line.append(10)
        send(line)
    }

    func send(_ line: Data) {
        guard active else { return }
        guard let stream = socket, stream.greetedAt != nil else { return failed() }
        stream.output.append(line)
        if writer == nil { flush(stream) }
    }

    private func flush(_ stream: Socket) {
        while !stream.output.isEmpty && active {
            let count = stream.output.withUnsafeBytes { Darwin.write(stream.fd, $0.baseAddress, $0.count) }
            if count > 0 { stream.output.removeFirst(count) }
            else if count < 0 && errno == EINTR { continue }
            else if count < 0 && errno == EAGAIN { return waitForWrite(stream) }
            else { return failed() }
        }
    }

    private func read(_ stream: Socket) {
        var bytes = [UInt8](repeating: 0, count: 65536)
        let count = Darwin.read(stream.fd, &bytes, bytes.count)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else { return failed() }
        var rest = bytes.prefix(count)
        while !rest.isEmpty, socket === stream, active {
            let end = rest.firstIndex(of: 10) ?? rest.endIndex
            guard stream.input.count + rest.distance(from: rest.startIndex, to: end) <= 8 * 1024 * 1024
            else { return failed() }
            stream.input.append(contentsOf: rest[..<end])
            guard end < rest.endIndex else { return }
            guard let event = try? ChatWire.decode(stream.input) else { return failed() }
            guard active else { return }
            stream.input = Data()
            rest = rest[(end + 1)...]
            switch event {
            case .oldCLI:
                guard stream.greetedAt == nil, let peer = stream.peer else { return failed() }
                oldPeer = (peer, stream.image)
                disconnect()
                report?(.disconnected(.oldCLI))
                after(10) { $0.connect() }
                return
            case .hello(let hello):
                guard hello.target == target else { return failed(.wrongTarget) }
                guard stream.greetedAt == nil else { return failed() }
                timer?.cancel()
                timer = nil
                stream.greetedAt = clock.now()
            default:
                guard stream.greetedAt != nil else { return failed() }
                if case .unknown = event { continue }
            }
            report?(.event(event))
        }
    }
}
