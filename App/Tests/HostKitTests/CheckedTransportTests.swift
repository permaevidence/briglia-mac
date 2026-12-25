import Darwin
import Foundation
import XCTest
@testable import HostKit

final class CheckedTransportTests: XCTestCase {
    private let frame = Data([0, 65, 255, 10])
    private enum Setup: Error { case failed }

    private func withChannel(socket: Bool = false, _ body: (Int32, Int32) throws -> Void) throws {
        var ends: [Int32] = [-1, -1]
        let result = socket ? socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) : pipe(&ends)
        guard result == 0 else { throw Setup.failed }
        defer { for fd in ends { close(fd) } }
        for fd in ends {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Setup.failed }
        }
        if socket {
            var one: Int32 = 1
            guard setsockopt(ends[1], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
            else { throw Setup.failed }
        } else {
            guard fcntl(ends[1], F_SETNOSIGPIPE, 1) == 0 else { throw Setup.failed }
        }
        try body(ends[0], ends[1])
    }

    private func received(_ fd: Int32) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<512 {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 && errno == EAGAIN { return data }
            guard n > 0 else { XCTFail("Unexpected channel closure or read error"); return data }
            data.append(buffer, count: n)
        }
        XCTFail("Unexpected input volume")
        return data
    }

    private func firstTwo(_ fd: Int32, _ address: UnsafeRawPointer, _ count: Int) -> Int {
        Darwin.write(fd, address, min(2, count))
    }

    func testFirstVetoIsTerminalWithoutInput() throws {
        try withChannel { reader, writer in
            var pump = TransportWrite(frame)
            let end = DispatchTime.now() + 5
            XCTAssertEqual(pump.attempt(on: writer, until: end) { fd, progress in
                XCTAssertEqual(fd, writer)
                XCTAssertEqual(progress.bytesSent, 0)
                return false
            }, .vetoed)
            XCTAssertEqual(pump.attempt(on: writer, until: end) { _, _ in XCTFail(); return true }, .vetoed)
            XCTAssertEqual(pump.failure, .notSent)
            XCTAssertTrue(received(reader).isEmpty)
        }
    }

    func testVetoAfterPrefixNeverReplaysOrFinishesFrame() throws {
        try withChannel(socket: true) { reader, writer in
            var pump = TransportWrite(frame)
            let end = DispatchTime.now() + 5
            var offsets: [Int] = []
            func approve(_ fd: Int32, _ progress: TransportWrite.Progress) -> Bool {
                XCTAssertEqual(fd, writer)
                offsets.append(progress.bytesSent)
                return progress.bytesSent == 0
            }
            XCTAssertEqual(pump.attempt(on: writer, until: end, write: firstTwo, check: approve), .ready)
            XCTAssertEqual(pump.attempt(on: writer, until: end, check: approve), .vetoed)
            XCTAssertEqual(pump.attempt(on: writer, until: end, check: approve), .vetoed)
            XCTAssertEqual(offsets, [0, 2])
            XCTAssertEqual(pump.failure, .uncertain(bytesSent: 2))
            XCTAssertEqual(received(reader), frame.prefix(2))
        }
    }

    func testSocketCompletionUsesActualDescriptorAndOnlyUnsentSuffix() throws {
        try withChannel(socket: true) { reader, writer in
            var pump = TransportWrite(frame)
            let end = DispatchTime.now() + 5
            var offsets: [Int] = []
            func approve(_ fd: Int32, _ progress: TransportWrite.Progress) -> Bool {
                XCTAssertEqual(fd, writer)
                XCTAssertEqual(progress.deadline, end)
                XCTAssertGreaterThan(progress.remaining, 0)
                XCTAssertEqual(progress.totalBytes, frame.count)
                offsets.append(progress.bytesSent)
                return true
            }
            XCTAssertEqual(pump.attempt(on: writer, until: end, write: firstTwo, check: approve), .ready)
            XCTAssertEqual(pump.attempt(on: writer, until: end, check: approve), .complete)
            XCTAssertEqual(pump.attempt(on: writer, until: end, check: approve), .complete)
            XCTAssertEqual(offsets, [0, 2])
            XCTAssertEqual(received(reader), frame)
            // A response failure after a complete send also precludes replay.
            XCTAssertEqual(pump.failure, .uncertain(bytesSent: frame.count))
        }
    }

    func testNilAndEmptyInputNeverEnterWriteCheck() throws {
        try withChannel { reader, writer in
            for input: Data? in [nil, Data()] {
                var pump = TransportWrite(input)
                XCTAssertEqual(pump.attempt(on: writer, until: .now() + 5) { _, _ in
                    XCTFail("No input to check")
                    return false
                }, .complete)
                XCTAssertEqual(pump.failure, .notSent)
            }
            XCTAssertTrue(received(reader).isEmpty)
        }
    }

    func testZeroWriteStopsImmediately() throws {
        try withChannel { reader, writer in
            var pump = TransportWrite(frame)
            var checks = 0
            let state = pump.attempt(on: writer, until: .now() + 5, write: { _, _, _ in 0 }) { _, _ in
                checks += 1
                return true
            }
            XCTAssertEqual(state, .closed)
            XCTAssertEqual(checks, 1)
            XCTAssertEqual(pump.attempt(on: writer, until: .now() + 5) { _, _ in XCTFail(); return true }, .closed)
            XCTAssertTrue(received(reader).isEmpty)
        }
    }

    func testClosedSocketAfterPrefixIsTerminalAndUncertain() throws {
        try withChannel(socket: true) { reader, writer in
            var pump = TransportWrite(frame)
            let end = DispatchTime.now() + 5
            XCTAssertEqual(pump.attempt(on: writer, until: end, write: firstTwo) { _, _ in true }, .ready)
            XCTAssertEqual(received(reader), frame.prefix(2))
            guard shutdown(writer, SHUT_WR) == 0 else { throw Setup.failed }
            XCTAssertEqual(pump.attempt(on: writer, until: end) { _, _ in true }, .closed)
            XCTAssertEqual(pump.failure, .uncertain(bytesSent: 2))
            XCTAssertEqual(pump.attempt(on: writer, until: end) { _, _ in XCTFail(); return true }, .closed)
        }
    }

    func testInterruptedWriteRequiresRenewedCheckAtSameOffset() throws {
        try withChannel { reader, writer in
            var pump = TransportWrite(frame)
            let end = DispatchTime.now() + 5
            var offsets: [Int] = []
            func approve(_ fd: Int32, _ progress: TransportWrite.Progress) -> Bool {
                offsets.append(progress.bytesSent)
                return offsets.count < 3
            }
            XCTAssertEqual(pump.attempt(on: writer, until: end, write: firstTwo, check: approve), .ready)
            XCTAssertEqual(pump.attempt(on: writer, until: end, write: { _, _, _ in
                errno = EINTR
                return -1
            }, check: approve), .ready)
            XCTAssertEqual(pump.attempt(on: writer, until: end, check: approve), .vetoed)
            XCTAssertEqual(offsets, [0, 2, 2])
            XCTAssertEqual(received(reader), frame.prefix(2))
        }
    }

    func testFullNonblockingPipeRequiresFreshCheckAfterPoll() throws {
        try withChannel { reader, writer in
            let block = Data(repeating: 7, count: 4096)
            var filled = 0
            for _ in 0..<256 {
                let n = block.withUnsafeBytes { Darwin.write(writer, $0.baseAddress!, $0.count) }
                if n < 0 && errno == EAGAIN { break }
                guard n > 0 else { throw Setup.failed }
                filled += n
            }
            XCTAssertGreaterThan(filled, 0)
            var pump = TransportWrite(block)
            let end = DispatchTime.now() + 5
            var checks = 0
            func approve(_ fd: Int32, _ progress: TransportWrite.Progress) -> Bool {
                checks += 1
                XCTAssertEqual(progress.bytesSent, 0)
                return checks == 1
            }
            XCTAssertEqual(pump.attempt(on: writer, until: end, check: approve), .wait)
            XCTAssertEqual(received(reader).count, filled)
            var p = pollfd(fd: writer, events: Int16(POLLOUT), revents: 0)
            XCTAssertEqual(poll(&p, 1, 100), 1)
            XCTAssertNotEqual(p.revents & Int16(POLLOUT), 0)
            XCTAssertEqual(pump.attempt(on: writer, until: end, check: approve), .vetoed)
            XCTAssertEqual(checks, 2)
            XCTAssertEqual(pump.failure, .notSent)
            XCTAssertTrue(received(reader).isEmpty)
        }
    }

    func testWouldBlockThenInterruptThenCompletionChecksEachAttempt() throws {
        try withChannel(socket: true) { reader, writer in
            var pump = TransportWrite(frame)
            let end = DispatchTime.now() + 5
            var checks = 0
            func approve(_ fd: Int32, _ progress: TransportWrite.Progress) -> Bool {
                checks += 1
                return fd == writer && progress.bytesSent == 0
            }
            for error in [EAGAIN, EINTR] {
                let state = pump.attempt(on: writer, until: end, write: { _, _, _ in
                    errno = error
                    return -1
                }, check: approve)
                XCTAssertEqual(state, error == EAGAIN ? .wait : .ready)
            }
            XCTAssertEqual(pump.attempt(on: writer, until: end, check: approve), .complete)
            XCTAssertEqual(checks, 3)
            XCTAssertEqual(received(reader), frame)
        }
    }

    func testExpiredDeadlineNeverEntersCheck() throws {
        try withChannel { reader, writer in
            var pump = TransportWrite(frame)
            let past = DispatchTime(uptimeNanoseconds: 1)
            XCTAssertEqual(TransportWrite.milliseconds(until: past), 0)
            XCTAssertEqual(pump.attempt(on: writer, until: past) { _, _ in XCTFail(); return true }, .timeout)
            XCTAssertEqual(pump.failure, .notSent)
            XCTAssertTrue(received(reader).isEmpty)
        }
    }

    func testDeadlineDuringCallbackStopsAtPrefix() throws {
        try withChannel { reader, writer in
            var pump = TransportWrite(frame)
            let end = DispatchTime.now() + 0.2
            XCTAssertEqual(pump.attempt(on: writer, until: end, write: firstTwo) { _, _ in true }, .ready)
            var entered = false
            let state = pump.attempt(on: writer, until: end) { _, progress in
                entered = true
                XCTAssertEqual(progress.bytesSent, 2)
                // No signaller. Wait exactly through the supplied deadline.
                _ = DispatchSemaphore(value: 0).wait(timeout: progress.deadline)
                XCTAssertEqual(progress.remaining, 0)
                return true
            }
            XCTAssertTrue(entered)
            XCTAssertEqual(state, .timeout)
            XCTAssertEqual(pump.failure, .uncertain(bytesSent: 2))
            XCTAssertEqual(received(reader), frame.prefix(2))
        }
    }

    // Comparison inputs only. No transport accepts a caller-supplied peer.
    private func peer(start: Int = 50, version: UInt32 = 4, zombie: Bool = false, uid: uid_t = 501) -> TransportPeer? {
        let info = Proc.Info(pid: 70, startTime: start, stopped: false, zombie: zombie, uid: uid, pgid: 20, ppid: 10)
        let image = Proc.Image(pid: 70, version: version, token: [0, uid, 0, uid, 0, 70, 0, version])
        return TransportPeer(info, image: image, uid: 501)
    }

    func testChangedOrExitedPeerDuringCallbackVetoesActualWrite() throws {
        let initial = try XCTUnwrap(peer())
        try withChannel(socket: true) { reader, writer in
            for replacement in [peer(start: 51), peer(version: 5), peer(zombie: true), nil] {
                var observed: TransportPeer? = initial
                var pump = TransportWrite(frame)
                let end = DispatchTime.now() + 5
                let state = pump.attempt(on: writer, until: end) { fd, _ in
                    XCTAssertEqual(fd, writer)
                    return initial.unchanged(until: end, reading: { observed }) {
                        observed = replacement
                        return true
                    }
                }
                XCTAssertEqual(state, .vetoed)
                XCTAssertEqual(pump.failure, .notSent)
            }
            XCTAssertTrue(received(reader).isEmpty)
        }
    }

    func testChangedPeerBetweenWritesCannotReceiveSuffix() throws {
        let original = try XCTUnwrap(peer())
        try withChannel(socket: true) { reader, writer in
            var pump = TransportWrite(frame)
            let end = DispatchTime.now() + 5
            var observed: TransportPeer? = original
            var checks = 0
            func validate(_ fd: Int32, _ progress: TransportWrite.Progress) -> Bool {
                original.unchanged(until: end, reading: { observed }) {
                    checks += 1
                    return true
                }
            }
            XCTAssertEqual(pump.attempt(on: writer, until: end, write: firstTwo, check: validate), .ready)
            observed = peer(version: 6)
            XCTAssertEqual(pump.attempt(on: writer, until: end, check: validate), .vetoed)
            XCTAssertEqual(checks, 1)
            XCTAssertEqual(pump.failure, .uncertain(bytesSent: 2))
            XCTAssertEqual(received(reader), frame.prefix(2))
        }
    }

    func testInvalidIdentitiesFailClosed() {
        XCTAssertNil(peer(start: 0))
        XCTAssertNil(peer(version: 0))
        XCTAssertNil(peer(zombie: true))
        XCTAssertNil(peer(uid: 502))
        let info = Proc.Info(pid: 70, startTime: 50, stopped: false, zombie: false, uid: 501, pgid: 20, ppid: 10)
        XCTAssertNil(TransportPeer(info, image: Proc.Image(pid: 70, version: 4), uid: 501))
    }

    func testInvalidLimitsAreRefused() {
        for limit in [0.0, -1, .nan, .infinity, Double.greatestFiniteMagnitude] {
            XCTAssertNil(TransportWrite.deadline(limit))
        }
        XCTAssertNotNil(TransportWrite.deadline(5))
    }

    func testOrdinaryDefaultAndTrailingClosureCallsRemainAvailable() {
        // Type-check the public calls without opening a socket or spawning.
        let capture: (String) -> (status: Int32, output: Data)? = { path in
            Spawn.captureChecked(executable: path, arguments: [], environment: [:], input: nil, limit: 1) { _ in false }
        }
        typealias Request = (URL) -> Result<[String: Any], AppSocket.Failure>
        let simple: Request = { url in AppSocket.request([:], on: url, expecting: "ack", ref: "a", limit: 1) }
        let verified: Request = { url in
            AppSocket.request([:], on: url, expecting: "ack", ref: "b", limit: 1) { _ in false }
        }
        _ = (capture, simple, verified)
    }
}
