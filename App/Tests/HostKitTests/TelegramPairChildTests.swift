import XCTest
import Darwin
@testable import HostKit

/// The app's side of `setup-api telegram-pair` (Beta A design §4.6), against the stand-in: the lines in order and before
/// the end, the token on standard input only, the end of input as a cancel, and a signal only while the child lives.
final class TelegramPairChildTests: LabCase {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [TelegramPairMessage] = []
        private var status: Int32??
        func add(_ m: TelegramPairMessage) { lock.lock(); all.append(m); lock.unlock() }
        func end(_ code: Int32?) { lock.lock(); status = .some(code); lock.unlock() }
        var messages: [TelegramPairMessage] { lock.lock(); defer { lock.unlock() }; return all }
        var ended: Int32?? { lock.lock(); defer { lock.unlock() }; return status }
        /// The messages at the moment the end was reported.
        var atEnd: [TelegramPairMessage] = []
    }

    private func environment() -> [String: String] {
        ["HOME": lab.home.path, "PATH": "/usr/bin:/bin", "XDG_DATA_HOME": lab.dataHome.path, "XDG_CONFIG_HOME": lab.configHome.path]
    }

    private func start(_ box: Box, grace: Double = 0.5) -> TelegramPairChild? {
        let queue = DispatchQueue(label: "telegram-test")
        return TelegramPairChild.start(keeper: Lab.keeper.path, executable: lab.executable, environment: environment(), grace: grace,
                                       queue: queue, deliver: { box.add($0) }, ended: { code in box.atEnd = box.messages; box.end(code) })
    }

    /// The stand-in's own process, as it noted it.
    private var sessionPID: pid_t? { (temperObject["tg_session_pid"] as? NSNumber).map { pid_t($0.int32Value) } }
    /// Alive, by signal 0 (which sends nothing).
    private func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    private func wait(_ what: String, _ seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() >= deadline { return XCTFail("timed out: \(what)", file: file, line: line) }
            usleep(20_000)
        }
    }

    private var temperText: String {
        (try? String(contentsOf: lab.data.url.appendingPathComponent("fake.json"), encoding: .utf8)) ?? ""
    }
    private var temperObject: [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(contentsOf: lab.data.url.appendingPathComponent("fake.json")))) as? [String: Any] ?? [:]
    }

    func testAPairingInOrderEndsWithItsReceiptAndEveryLineComesBeforeTheEnd() throws {
        let box = Box()
        guard let child = start(box) else { return XCTFail("not started") }
        XCTAssertTrue(child.send(["op": "token", "operation": "op-1", "token": "123456:SECRET-token-value"]))
        wait("the bot") { box.messages.contains(.bot("@fake_bot")) }
        XCTAssertEqual(Lease.look(lab.data).label, "menu-pairing", "the session holds the lease from the accepted token")
        XCTAssertTrue(child.send(["op": "wait"]))
        wait("a candidate") { box.messages.contains(.candidate(name: "Tester", chat: "4242")) }
        XCTAssertTrue(child.send(["op": "confirm"]))
        wait("the end") { box.ended != nil }
        XCTAssertEqual(box.ended, .some(0))
        XCTAssertEqual(box.atEnd.last, .paired, "every line is delivered before the end is reported")
        XCTAssertEqual(temperObject["telegram_pair_operation"] as? String, "op-1", "the receipt is this operation's")
        XCTAssertFalse(temperText.contains("SECRET"), "the token went on standard input only")
        XCTAssertTrue(child.hasEnded)
        XCTAssertFalse(child.send(["op": "wait"]), "nothing is written to a child that has gone")
    }

    func testTheEndOfInputIsACancelAndNothingIsSaved() throws {
        let box = Box()
        guard let child = start(box) else { return XCTFail("not started") }
        child.send(["op": "token", "operation": "op-2", "token": "123456:token"])
        wait("the bot") { box.messages.contains(.bot("@fake_bot")) }
        child.end()
        wait("the end") { box.ended != nil }
        XCTAssertEqual(box.ended, .some(0))
        XCTAssertEqual(temperObject["tg_ended_by"] as? String, "end_of_input")
        XCTAssertNil(temperObject["telegram_pair_operation"] as? String, "nothing was saved")
        XCTAssertNotEqual(Lease.look(lab.data).label, "menu-pairing", "the lease went with the child")
    }

    func testAChildBusyInItsSaveGetsSIGTERMFromItsKeeperAfterTheGrace() throws {
        lab.temper(["tg_slow_save": 30])
        let box = Box()
        guard let child = start(box) else { return XCTFail("not started") }
        child.send(["op": "token", "operation": "op-3", "token": "123456:token"])
        wait("the bot") { box.messages.contains(.bot("@fake_bot")) }
        child.send(["op": "wait"])
        wait("a candidate") { box.messages.contains { if case .candidate = $0 { return true }; return false } }
        child.send(["op": "confirm"])
        usleep(300_000)                                           // the stand-in is in its (slow) save now
        child.end()
        wait("the end") { box.ended != nil }
        XCTAssertEqual(box.ended, .some(143), "ended by its SIGTERM handler, from its keeper")
        XCTAssertEqual(temperObject["tg_ended_by"] as? String, "SIGTERM")
        XCTAssertNil(temperObject["telegram_pair_operation"] as? String)
    }

    /// Review round 1, finding 3: the bound on the session's end does not depend on the app. A child blocked in its save
    /// that SIGTERM does not end (as a CLI waiting on the settings lock) is ended by its keeper's SIGKILL after the app's
    /// side did nothing but close its ends, which is what the system does when the app is gone: no timer of the app's
    /// runs, and its object is let go at once.
    func testTheSessionsEndIsBoundedWithoutTheApp() throws {
        lab.temper(["tg_slow_save": 60, "tg_ignore_term": true])
        let box = Box()
        var child = start(box)
        guard child != nil else { return XCTFail("not started") }
        child?.send(["op": "token", "operation": "op-5", "token": "123456:token"])
        wait("the bot") { box.messages.contains(.bot("@fake_bot")) }
        XCTAssertEqual(Lease.look(lab.data).label, "menu-pairing", "the session holds the lease")
        child?.send(["op": "wait"])
        wait("a candidate") { box.messages.contains { if case .candidate = $0 { return true }; return false } }
        child?.send(["op": "confirm"])
        usleep(300_000)
        guard let pid = sessionPID else { return XCTFail("the stand-in did not note its pid") }
        child?.end()
        child = nil
        wait("the session's child is gone", 6) { !self.alive(pid) }
        wait("the end", 6) { box.ended != nil }
        XCTAssertEqual(box.ended, .some(137), "SIGKILL, after SIGTERM was ignored")
        XCTAssertNotEqual(Lease.look(lab.data).label, "menu-pairing", "the lease went with it")
        XCTAssertNil(temperObject["telegram_pair_operation"] as? String, "nothing saved")
    }

    func testARefusedTokenKeepsTheSessionOpen() throws {
        lab.temper(["tg_refuse": "token_refused"])
        let box = Box()
        guard let child = start(box) else { return XCTFail("not started") }
        child.send(["op": "token", "operation": "op-4", "token": "123456:token"])
        wait("the refusal") { box.messages.contains(.refused(code: "token_refused", message: "refused by the stand-in")) }
        XCTAssertTrue(box.ended == nil, "the session stays open after a refused token")
        child.end()
        wait("the end") { box.ended != nil }
    }

    func testTheLinesAreReadAsTheCLIWritesThem() {
        func m(_ s: String) -> TelegramPairMessage { TelegramPairMessage.parse(Data(s.utf8)) }
        XCTAssertEqual(m(#"{"ok":true,"bot":"@a_bot"}"#), .bot("@a_bot"))
        XCTAssertEqual(m(#"{"ok":true,"bot":null}"#), .bot(nil))
        XCTAssertEqual(m(#"{"ok":false,"code":"running"}"#), .refused(code: "running", message: nil))
        XCTAssertEqual(m(#"{"ok":false,"code":"token_refused","message":"Unauthorized"}"#), .refused(code: "token_refused", message: "Unauthorized"))
        XCTAssertEqual(m(#"{"event":"candidate","name":"Ann","user":"77"}"#), .candidate(name: "Ann", chat: "77"))
        XCTAssertEqual(m(#"{"event":"timeout"}"#), .timeout)
        XCTAssertEqual(m(#"{"ok":true,"paired":true}"#), .paired)
        XCTAssertEqual(m(#"{"ok":true,"cancelled":true}"#), .cancelled)
        XCTAssertEqual(m(#"{"ok":false}"#), .other)
        XCTAssertEqual(m(#"{"event":"candidate","name":"Ann"}"#), .other)
        XCTAssertEqual(m("not json"), .other)
    }
}
