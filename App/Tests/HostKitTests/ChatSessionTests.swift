import Darwin
import Foundation
import XCTest
@testable import HostKit

private extension ChatState {
    var messages: [Message] {
        rows.compactMap {
            if case .message(let message) = $0 { return message }
            return nil
        }
    }

    var ids: [String] { messages.map(\.id) }
}

@MainActor
final class ChatSessionTests: XCTestCase {
    private var states: [ChatState] = []
    private var last: ChatState? { states.last }

    private func start(_ server: ChatTestServer, verify: @escaping (Int32) -> Bool = {
        AppSocket.peer($0)?.pid == getpid() && !Thread.isMainThread
    }) -> ChatSession {
        ChatSession(target: server.target, socket: server.url, clock: server.clock.clock, verifyPeer: verify) {
            [weak self] value in
            self?.states.append(value)
        }
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) throws {
        let end = Date().addingTimeInterval(10)
        while !condition() {
            if Date() >= end {
                XCTFail("Expected observation did not arrive", file: file, line: line)
                throw POSIXError(.ETIMEDOUT)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.001))
        }
    }

    private func message(_ id: Int, queued: Bool = false) -> ChatObject {
        ["type": "message", "id": String(id), "queued": queued, "text": "row \(id)",
         "role": "user", "ts": 5000 - id]
    }

    private func status(_ text: String, privacy: Bool = false) -> ChatObject {
        ["type": "status", "privacy": privacy, "status": text, "turn_active": true,
         "turn_started": 42, "activity": "Reading"]
    }

    private func hello(_ server: ChatTestServer, _ ids: [Int], next: String? = "more",
                       first: Int = 4, last: Int = 6) throws {
        var hello = try server.fixture(0)
        hello["history"] = ids.map { message($0) }
        hello["next"] = next
        hello["epochs"] = ["first": first, "last": last]
        try server.accept()
        try server.line(hello)
        try until { self.last?.link == .connected && self.last?.ids.last == ids.last.map { String($0) } }
    }

    func testSharedContract() throws {
        let server = try ChatTestServer()
        var kinds: [String] = [], recordings: [String] = []
        var answers: [ChatSubmission] = [], messages: [ChatState.Message] = [], meant: [String?] = []
        for line in server.lines {
            switch try ChatWire.decode(line) {
            case .hello(let hello):
                XCTAssertEqual(hello.target, ChatWire.Target(server.target))
                XCTAssertEqual(hello.epochs.first, 4)
                kinds.append(hello.epochs.isUnsettled ? "unsettled" : hello.next == nil ? "all" : "more")
            case .page(let page):
                XCTAssertEqual(page.ref, "h")
                kinds.append(page.gap != nil ? "gap" : page.next == nil ? "first" : "page")
            case .reset: kinds.append("reset")
            case .refusal(let refusal): kinds.append(refusal.code)
            case .answer(let answer):
                XCTAssertEqual(answer.ref, "r1")
                if let charged = answer.charged { recordings.append((answer.code ?? "") + (charged ? " charged" : "")) }
                else { answers.append(answer.result) }
            case .transcript(let transcript): recordings.append(transcript.text)
            case .message(let message):
                messages.append(message.row(imagesDir: "/images", documentsDir: "/documents"))
                meant.append(message.for)
            default: XCTFail("Unrecognised contract line: " + String(decoding: line, as: UTF8.self))
            }
        }
        XCTAssertEqual(kinds, ["all", "more", "unsettled", "page", "first", "gap", "reset",
                               "malformed", "replaced", "privacy", "busy", "cursor", "unavailable"])
        let held = "Your message is saved. I’ll answer when I can read the conversation again."
        XCTAssertEqual(answers, [
            .stored(queued: false, notice: nil), .stored(queued: false, notice: nil),
            .stored(queued: true, notice: nil), .stored(queued: true, notice: nil),
            .stored(queued: false, notice: held), .stored(queued: false, notice: held),
            .refused("malformed", nil), .replaced, .unsettled, .refused("empty", nil), .refused("file", 0),
            .retry(uncertain: false, reason: .history), .retry(uncertain: false),
            .retry(uncertain: false, reason: .disk), .retry(uncertain: true), .signin])
        XCTAssertEqual(recordings, ["Hello", "malformed", "replaced", "unsettled", "file", "provider",
                                    "failed charged", "empty charged", "disk charged"])
        XCTAssertEqual(messages.map(\.text), ["Ciao\n\nThe report", "Hello"])
        XCTAssertEqual(messages.map(\.voice), [false, true])
        XCTAssertEqual(messages.first?.files, [ChatState.File("ada-1.png", directory: "/images", picture: true),
                                               ChatState.File("report.pdf", directory: "/documents")])
        XCTAssertEqual(meant, ["app", nil])
        let chat = start(server)
        defer { chat.stop() }
        try server.greet(1)
        try until { last?.messages.first?.queued == true }
        let cursor = try XCTUnwrap(last?.next)
        chat.older()
        var page = try server.fixture(4)
        page["ref"] = try server.request(cursor: cursor)
        try server.line(page)
        try until { last?.next == nil }
        XCTAssertEqual(last?.messages.map(\.text), ["Hello", "Ciao"])
    }

    func testFiveThousandWithLiveArrivals() throws {
        let server = try ChatTestServer()
        let chat = start(server)
        defer { chat.stop() }
        try hello(server, Array(4800..<5000), next: "4800")
        var live = 5000
        for end in stride(from: 4800, to: 0, by: -60) {
            chat.older()
            chat.older()
            let ref = try server.request(cursor: String(end))
            try server.line(message(live))
            live += 1
            let start = end - 60
            let page = (start..<end).map { message($0) }
            try server.page(ref, page, next: start == 0 ? nil : String(start))
            try until { server.clock.waits.isEmpty }
            XCTAssertFalse(server.hasRequest)
        }
        try until { last?.history == .idle && last?.next == nil }
        XCTAssertEqual(last?.ids, (0..<live).map { String($0) })
        chat.older()
        try server.line(status("done"))
        try until { last?.status == "done" }
        XCTAssertFalse(server.hasRequest)
    }

    func testDuplicatesAndQueuedDelivery() throws {
        let server = try ChatTestServer()
        let chat = start(server)
        defer { chat.stop() }
        try hello(server, [3])
        chat.older()
        let ref = try server.request(cursor: "more")
        try server.line(message(4, queued: true))
        try server.line(message(5, queued: true))
        try server.line(message(6))
        try server.page(ref, [message(1), message(1), message(2), message(3)])
        try until { last?.next == nil }
        XCTAssertEqual(last?.ids, ["1", "2", "3", "6", "4", "5"])
        try server.line(message(5))
        var edit = message(3)
        edit["text"] = "Edited"
        try server.line(edit)
        try server.line(status("Working"))
        try until { last?.status == "Working" }
        XCTAssertEqual(last?.ids, ["1", "2", "3", "6", "5", "4"])
        XCTAssertEqual(last?.messages.filter(\.queued).map(\.id), ["4"])
        XCTAssertEqual(last?.messages.first { $0.id == "3" }?.text, "Edited")
        XCTAssertEqual(last?.turnStarted, Date(timeIntervalSince1970: 42))
        XCTAssertEqual(last?.activity, "Reading")
        XCTAssertEqual(last?.turnActive, true)
    }

    func testLatePagesAndReset() throws {
        let server = try ChatTestServer()
        let chat = start(server)
        defer { chat.stop() }
        try hello(server, [3])
        chat.older()
        let first = try server.request(cursor: "more")
        try server.send(Data(#"{"type":"history_page","messages":[{"type":"message"}"#.utf8))
        server.hangUp()
        try until { last?.link == .unreachable && server.clock.waits == [0.5] }
        server.clock.advance(0.5)
        try hello(server, [3, 4])
        chat.older()
        let second = try server.request(cursor: "more")
        XCTAssertNotEqual(first, second)
        try server.page(first, [message(999)])
        try server.line(status("after late page"))
        try until { last?.status == "after late page" }
        XCTAssertEqual(last?.history, .loading)
        XCTAssertEqual(last?.ids, ["3", "4"])
        states.removeAll()
        try server.send(server.lines[6] + Data([10]))
        try until { last?.link == .unreachable }
        XCTAssertTrue(states.allSatisfy { $0.rows.isEmpty })
        try hello(server, [10], first: 7, last: 7)
        chat.older()
        let fresh = try server.request(cursor: "more", epoch: 7)
        try server.page(second, [message(3)])
        try server.page(fresh, [message(9)])
        try until { last?.history == .idle && last?.next == nil }
        XCTAssertEqual(last?.ids, ["9", "10"])
        XCTAssertTrue(states.allSatisfy { Set($0.ids).isSubset(of: ["9", "10"]) })
    }

    func testPrivacyAndUnsettled() throws {
        let server = try ChatTestServer()
        let chat = start(server)
        defer { chat.stop() }
        try hello(server, [3])
        chat.older()
        let ref = try server.request(cursor: "more")
        try until { last?.history == .loading }
        states.removeAll()
        try server.line(status("hidden", privacy: true))
        try server.page(ref, [message(2)])
        try server.line(message(4))
        try until { last?.privacy == true }
        try server.line(status("visible"))
        try server.greet(2)
        try until { last?.epochs?.isUnsettled == true }
        try server.line(message(5))
        try server.line(status("still unsettled"))
        try until { last?.status == "still unsettled" }
        XCTAssertTrue(states.allSatisfy { $0.rows.isEmpty && $0.next == nil })
        try server.send(server.lines[6] + Data([10]))
        try hello(server, [7], first: 7, last: 7)
        XCTAssertTrue(states.allSatisfy { $0.rows.isEmpty || ($0.ids == ["7"] && $0.epochs?.first == 7) })
    }

    func testGreetingOverlapContinuationAndReplacement() throws {
        let server = try ChatTestServer()
        let chat = start(server)
        defer { chat.stop() }
        try hello(server, [3, 4])
        chat.older()
        try server.page(server.request(cursor: "more"), [message(1), message(2)], next: "older")
        try until { last?.next == "older" }
        func reconnect(_ delay: Double) throws {
            server.hangUp()
            try until { last?.link == .unreachable && server.clock.waits == [delay] }
            server.clock.advance(delay)
        }
        try reconnect(0.5)
        try hello(server, [4, 5], last: 7)
        XCTAssertEqual(last?.ids, ["1", "2", "3", "4", "5"])
        XCTAssertEqual(last?.next, "older")
        try reconnect(1)
        try hello(server, [6, 7], last: 7)
        try server.page(server.request(cursor: "more", epoch: 7), [message(4), message(5)])
        try until { last?.history == .idle }
        XCTAssertEqual(last?.ids, (1...7).map { String($0) })
        try reconnect(2)
        try hello(server, [10], last: 7)
        try server.page(server.request(cursor: "more", epoch: 7), [message(9)])
        try until { last?.history == .idle }
        XCTAssertEqual(last?.ids, ["10"])
        chat.older()
        try server.page(server.request(cursor: "more", epoch: 7), [message(9)], next: "discard")
        try until { last?.next == "discard" }
        try reconnect(5)
        states.removeAll()
        try hello(server, [10, 11], first: 8, last: 8)
        XCTAssertEqual(last?.next, "more")
        XCTAssertTrue(states.allSatisfy { $0.ids == ["10", "11"] })
    }

    func testRefusalsTimeoutAndRetry() throws {
        let server = try ChatTestServer()
        let chat = start(server)
        defer { chat.stop() }
        try hello(server, [3])
        chat.older()
        try server.refuse(server.request(cursor: "more"), "busy")
        try until { server.clock.waits == [1] }
        server.clock.advance(0.5)
        XCTAssertFalse(server.hasRequest)
        server.clock.advance(0.5)
        try server.refuse(server.request(cursor: "more"), "unavailable")
        try until { last?.history == .failed }
        chat.older()
        let expired = try server.request(cursor: "more")
        try until { last?.history == .loading }
        server.clock.advance(29)
        XCTAssertEqual(server.clock.waits, [1])
        server.clock.advance(1)
        try until { last?.history == .failed }
        chat.older()
        let ref = try server.request(cursor: "more")
        try server.page(expired, [message(99)])
        try server.refuse(ref, "cursor")
        let newest = try server.request(cursor: nil)
        try until { last?.rows.isEmpty == true && last?.history == .loading }
        try server.page(newest, [message(5)], next: "again")
        try until { last?.ids == ["5"] }
        chat.older()
        try server.refuse(server.request(cursor: "again"), "privacy")
        try until { last?.privacy == true }
        XCTAssertEqual(last?.rows, [])
        try server.line(status("open"))
        try hello(server, [6])
        chat.older()
        try server.refuse(server.request(cursor: "more"), "replaced")
        try until { last?.link == .unreachable }
        XCTAssertEqual(last?.rows, [])
        try hello(server, [10], first: 9, last: 9)
        XCTAssertTrue(states.allSatisfy { !$0.ids.contains("99") })
    }

    func testGapAndTwentyEmptyPages() throws {
        let server = try ChatTestServer()
        let chat = start(server)
        defer { chat.stop() }
        try hello(server, [3], next: "0")
        chat.older()
        var gap = try server.fixture(5)
        gap["ref"] = try server.request(cursor: "0")
        gap["next"] = "1"
        try server.line(gap)
        for i in 1..<20 {
            try server.page(server.request(cursor: String(i)), [], next: String(i + 1))
        }
        try until { last?.next == "20" && last?.history == .idle }
        XCTAssertFalse(server.hasRequest)
        chat.older()
        try server.page(server.request(cursor: "20"), [message(1)])
        try until { last?.next == nil }
        let rows = try XCTUnwrap(last?.rows)
        XCTAssertEqual(rows.count, 3)
        guard rows.count == 3, case .gap(_, let start, let end) = rows[1] else { return XCTFail("Missing gap") }
        XCTAssertEqual(start.timeIntervalSince1970, 10)
        XCTAssertEqual(end.timeIntervalSince1970, 20)
        XCTAssertEqual(last?.ids, ["1", "3"])
    }

    func testWrongTargetAndMalformedGreeting() throws {
        let server = try ChatTestServer()
        let chat = start(server)
        defer { chat.stop() }
        var wrongProfile = try server.fixture(0)
        wrongProfile["target"] = ["profile": "another", "generation": server.target.generation]
        var wrongGeneration = try server.fixture(0)
        wrongGeneration["target"] = ["profile": "default", "generation": "new"]
        var badEpochs = try server.fixture(0)
        badEpochs["epochs"] = ["first": 6, "last": 4]
        for (line, delay) in zip([wrongProfile, wrongGeneration, badEpochs, message(1)], [0.5, 1, 2, 5]) {
            try server.accept()
            try server.line(line)
            try until { !states.isEmpty }
            XCTAssertEqual(last?.link, .unreachable)
            XCTAssertTrue(states.allSatisfy { $0.rows.isEmpty })
            try until { server.clock.waits == [delay] }
            states.removeAll()
            server.clock.advance(delay)
        }
        try server.greet()
        try server.line(["type": "future", "weird": 5])
        var extra = message(3)
        extra["future"] = ["unknown": true]
        try server.line(extra)
        try until { last?.messages.last?.id == "3" }
        XCTAssertEqual(last?.messages.count, 3)
        try server.line(["type": "message", "id": "missing-fields"])
        try until { last?.link == .unreachable }
    }

    func testPeerVetoAndOversizeLine() throws {
        let server = try ChatTestServer()
        let refused = start(server) { _ in false }
        try server.accept(leaving: true)
        try until { last?.link == .unreachable }
        XCTAssertTrue(states.allSatisfy { $0.rows.isEmpty })
        refused.stop()
        states.removeAll()
        let chat = start(server)
        defer { chat.stop() }
        try server.greet()
        try until { last?.link == .connected }
        try server.send(Data(repeating: 32, count: 8 * 1024 * 1024 + 1))
        try until { last?.link == .unreachable }
    }

    func testMalformedPageIsNeverPartlyVisible() throws {
        let server = try ChatTestServer()
        let chat = start(server)
        defer { chat.stop() }
        try hello(server, [3])
        chat.older()
        let ref = try server.request(cursor: "more")
        var damaged = message(2)
        damaged["ts"] = "yesterday"
        try server.page(ref, [message(1), damaged])
        try until { last?.link == .unreachable }
        XCTAssertTrue(states.allSatisfy { $0.rows.isEmpty || ($0.ids == ["3"] && $0.next == "more") })
    }

    func testPublicationsAreRateLimited() throws {
        let server = try ChatTestServer()
        var times: [Double] = []
        let chat = ChatSession(target: server.target, socket: server.url, clock: server.clock.clock,
                               verifyPeer: { AppSocket.peer($0)?.pid == getpid() }) { value in
            times.append(ProcessInfo.processInfo.systemUptime)
            self.states.append(value)
        }
        defer { chat.stop() }
        try hello(server, [0])
        for id in 1...4 {
            try server.line(message(id))
            try until { last?.ids.last == String(id) }
        }
        for (start, end) in zip(times, times.dropFirst()) {
            XCTAssertGreaterThanOrEqual(end - start, 0.049)
        }
        XCTAssertEqual(last?.ids, ["0", "1", "2", "3", "4"])
    }

    func testDisconnectsAndBackoff() throws {
        let server = try ChatTestServer()
        let chat = start(server)
        defer { chat.stop() }
        for delay in [0.5, 1, 2, 5, 10, 10] {
            states.removeAll()
            try server.greet()
            if delay == 1 { try server.send(Data(#"{"type":"mess"#.utf8)) }
            server.hangUp()
            try until { last?.link == .unreachable && server.clock.waits == [delay] }
            server.clock.advance(delay - 0.25)
            XCTAssertFalse(server.hasConnection)
            server.clock.advance(0.25)
        }
        try server.greet()
        try until { last?.link == .connected }
        server.clock.advance(10)
        server.hangUp()
        try until { last?.link == .unreachable }
        XCTAssertEqual(server.clock.waits, [0.5])
    }

    func testOldCLIWaitsForAnotherProcess() throws {
        let server = try ChatTestServer(listen: false)
        // The peer must have a different kernel identity. Keep its listener
        // open until asked to exit, so any second connection is observable.
        let old = Process(), input = Pipe(), output = Pipe()
        old.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        old.arguments = ["-B", "-c", #"""
        import socket, sys, select
        s = socket.socket(socket.AF_UNIX)
        s.bind(sys.argv[1])
        s.listen(8)
        print("ready", flush=True)
        client, _ = s.accept()
        client.sendall(b'{"type":"hello","protocol":1}\n')
        client.recv(1)  # a real CLI stays; after hanging up macOS no longer knows who it was
        client.close()
        sys.stdin.readline()
        sys.exit(1 if select.select([s], [], [], 0)[0] else 0)
        """#, server.url.path]
        old.standardInput = input
        old.standardOutput = output
        try old.run()
        defer { if old.isRunning { old.terminate() } }
        let ready = output.fileHandleForReading.availableData
        XCTAssertEqual(String(decoding: ready, as: UTF8.self), "ready\n")
        let pid = old.processIdentifier
        let chat = start(server) { fd in
            guard let peer = AppSocket.peer(fd) else { return false }
            return peer.pid == pid || peer.pid == getpid()
        }
        defer { chat.stop() }
        try until { last?.link == .oldCLI && server.clock.waits == [10] }
        for _ in 0..<4 { server.clock.advance(10) }
        try input.fileHandleForWriting.write(contentsOf: Data([10]))
        old.waitUntilExit()
        XCTAssertEqual(old.terminationStatus, 0, "Asked the same old CLI to greet again")
        try server.openListener()
        server.clock.advance(10)
        try server.greet()
        try until { last?.link == .connected }
        XCTAssertEqual(last?.messages.map(\.text), ["Hello", "Ciao"])
    }

    func testFilesAndImageHeader() throws {
        let server = try ChatTestServer()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try image.write(to: folder.appendingPathComponent("header.png"))
        var greeting = try server.fixture(0)
        greeting["images_dir"] = folder.path
        let chat = start(server)
        defer { chat.stop() }
        try server.accept()
        try server.line(greeting)
        var file = message(3)
        file["images"] = ["header.png", "gone.png", "x/y", "a..b"]
        file["documents"] = ["my file.pdf", "../other"]
        file["generated"] = ["/elsewhere/notes"]
        file["voice"] = true
        try server.line(file)
        try until { last?.messages.last?.voice == true }
        let files = try XCTUnwrap(last?.messages.last?.files)
        XCTAssertEqual(files.map(\.name), ["header.png", "gone.png", "x/y", "a..b", "my file.pdf", "../other"])
        XCTAssertEqual(files.map { $0.url?.path }, [folder.path + "/header.png", folder.path + "/gone.png",
                                                   nil, nil, "/documents/my file.pdf", nil])
        XCTAssertEqual(files.first?.pixels, CGSize(width: 1, height: 1))
        XCTAssertTrue(files.dropFirst().allSatisfy { $0.pixels == nil })
    }

    func testStopDuringConnectReadAndWait() throws {
        let server = try ChatTestServer()
        func descriptors() -> Int {
            (0..<getdtablesize()).reduce(0) { count, fd in
                count + (fcntl(fd, F_GETFD) >= 0 ? 1 : 0)
            }
        }
        // Warm up the main queue and the process checks before counting.
        let warm = start(server)
        try server.greet()
        try until { last?.link == .connected }
        warm.stop()
        server.hangUp()
        RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        let baseline = descriptors()
        for phase in ["connect", "read", "wait"] {
            states.removeAll()
            let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
            let chat = start(server) { _ in
                if phase == "connect" {
                    entered.signal()
                    return resume.wait(timeout: .now() + 1) == .success
                }
                return true
            }
            try server.greet()
            if phase == "connect" {
                XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
            } else {
                try until { last?.link == .connected }
                if phase == "read" {
                    try server.line(message(22))
                    try server.send(Data(#"{"type":"status""#.utf8))
                } else {
                    server.hangUp()
                    try until { last?.link == .unreachable }
                }
            }
            let count = states.count
            chat.stop()
            resume.signal()
            try until { server.clock.waits.isEmpty }
            server.clock.advance(60)
            server.hangUp()
            RunLoop.current.run(until: Date().addingTimeInterval(0.06))
            XCTAssertEqual(states.count, count, phase)
            XCTAssertFalse(server.hasConnection, phase)
            XCTAssertEqual(descriptors(), baseline, phase)
        }
    }

    func testBusyMainActorGetsOneLatestSnapshot() throws {
        func residentBytes() throws -> UInt64 {
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { throw POSIXError(.EIO) }
            return info.resident_size
        }
        let server = try ChatTestServer()
        let chat = start(server)
        defer { chat.stop() }
        try hello(server, [0])
        states.removeAll()
        var bytes = Data()
        for i in 1...2000 {
            bytes.append(try JSONSerialization.data(withJSONObject: message(i)))
            bytes.append(10)
        }
        let before = try residentBytes()
        try server.send(bytes)
        Thread.sleep(forTimeInterval: 1)
        // A retained array for each publication would hold two million rows.
        XCTAssertLessThan(try residentBytes(), before + 64 * 1024 * 1024)
        try until { last?.rows.count == 2001 }
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(last?.ids, (0...2000).map { String($0) })
    }

    func testEightAssistantsHaveIndependentStreams() throws {
        let servers = try (0..<8).map { _ in try ChatTestServer() }
        var latest: [Int: ChatState] = [:]
        let chats = servers.enumerated().map { i, server in
            let target = AssistantTarget(installationID: "test", profileID: "assistant-\(i)", generation: "g\(i)")
            return ChatSession(target: target, socket: server.url, clock: server.clock.clock,
                               verifyPeer: { AppSocket.peer($0)?.pid == getpid() }) { latest[i] = $0 }
        }
        defer { for chat in chats { chat.stop() } }
        for (i, server) in servers.enumerated() {
            var greeting = try server.fixture(0)
            greeting["target"] = ["profile": "assistant-\(i)", "generation": "g\(i)"]
            greeting["history"] = [message(i)]
            try server.accept()
            try server.line(greeting)
        }
        try until { latest.count == 8 }
        for i in 0..<8 {
            XCTAssertEqual(latest[i]?.ids, [String(i)])
            XCTAssertEqual(latest[i]?.target.profileID, "assistant-\(i)")
        }
    }
}
