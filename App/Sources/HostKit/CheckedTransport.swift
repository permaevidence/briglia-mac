import Darwin
import Foundation

/// A failed exchange can still have delivered the entire command. Neither
/// outcome authorizes a retry.
enum TransportFailure: Error, Equatable {
    case notSent
    case uncertain(bytesSent: Int)
}

/// Pin the kernel image as well as the process. A PID and start second
/// alone would miss an exec. This comparison supplies no signing authority.
struct TransportPeer: Equatable {
    let image: Proc.Image
    let startTime: Int
    let uid: uid_t
    let parent: pid_t

    init?(_ info: Proc.Info, image: Proc.Image, uid: uid_t) {
        guard info.pid > 1, info.pid == image.pid, info.startTime > 0, image.version != 0,
              !info.zombie, info.uid == uid, image.token.count == 8,
              image.token[5] == UInt32(info.pid), image.token[7] == image.version,
              image.token[1] == uid else { return nil }
        self.image = image
        startTime = info.startTime
        self.uid = uid
        parent = info.ppid
    }

    /// A slow decision must not outlive the peer it was made for.
    func unchanged(until deadline: DispatchTime, reading: () -> TransportPeer?, during check: () -> Bool) -> Bool {
        guard DispatchTime.now() < deadline, reading() == self, DispatchTime.now() < deadline,
              check(), DispatchTime.now() < deadline else { return false }
        return reading() == self && DispatchTime.now() < deadline
    }
}

/// One frame, one offset. Readiness is only permission to try the check.
/// The caller owns polling so a pipe can drain stdout at the same time.
struct TransportWrite {
    struct Progress {
        let bytesSent: Int
        let totalBytes: Int
        let deadline: DispatchTime

        var remaining: TimeInterval {
            let now = DispatchTime.now().uptimeNanoseconds
            let end = deadline.uptimeNanoseconds
            return end > now ? Double(end - now) / 1e9 : 0
        }
    }

    enum State: Equatable {
        case ready, wait, complete, vetoed, timeout, closed
    }

    private let bytes: Data
    private(set) var state: State
    private(set) var bytesSent = 0
    var failure: TransportFailure {
        bytesSent == 0 ? .notSent : .uncertain(bytesSent: bytesSent)
    }

    init(_ input: Data?) {
        bytes = input ?? Data()
        state = bytes.isEmpty ? .complete : .ready
    }

    static func deadline(_ seconds: Double) -> DispatchTime? {
        guard seconds.isFinite, seconds > 0, seconds < Double(Int.max) / 1e9 else { return nil }
        let end = DispatchTime.now() + seconds
        return end < .distantFuture && DispatchTime.now() < end ? end : nil
    }

    static func milliseconds(until deadline: DispatchTime) -> Int32 {
        let now = DispatchTime.now().uptimeNanoseconds
        let end = deadline.uptimeNanoseconds
        guard now < end else { return 0 }
        return Int32(clamping: 1 + (end - now - 1) / 1_000_000)
    }

    /// Only this standalone byte pump accepts a syscall operation. Neither
    /// transport exposes it or accepts a substitute for kernel identity.
    @discardableResult
    mutating func attempt(on fd: Int32, until deadline: DispatchTime,
                          write: (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) },
                          check: (Int32, Progress) -> Bool) -> State {
        guard state == .ready || state == .wait else { return state }
        let progress = Progress(bytesSent: bytesSent, totalBytes: bytes.count, deadline: deadline)
        state = bytes.withUnsafeBytes { raw -> State in
            let address = raw.baseAddress! + progress.bytesSent
            let count = raw.count - progress.bytesSent
            guard DispatchTime.now() < deadline else { return .timeout }
            let allowed = check(fd, progress)
            guard DispatchTime.now() < deadline else { return .timeout }
            guard allowed else { return .vetoed }
            let n = write(fd, address, count)
            if n < 0 {
                let error = errno
                if error == EINTR { return .ready }
                if error == EAGAIN { return .wait }
                return .closed
            }
            guard n > 0, n <= count else { return .closed }
            bytesSent += n
            return n == count ? .complete : .ready
        }
        if DispatchTime.now() >= deadline { state = .timeout }
        return state
    }
}
