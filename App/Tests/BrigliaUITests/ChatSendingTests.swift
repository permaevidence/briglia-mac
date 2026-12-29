#if DEBUG
import AppKit
import ChatTestSupport
import SwiftUI
import XCTest
@testable import BrigliaUI
@testable import HostKit

@MainActor
private final class SendLab {
    let a: AssistantServer
    let app = AppModel(outside: .init())
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var box: URL { folder.appendingPathComponent("Chat", isDirectory: true) }
    var chat: ChatModel
    var screen: ChatScreen { chat.screen(face: app.face, question: nil, lang: .en) }

    init() throws {
        a = try AssistantServer("Desk")
        chat = ChatModel(outbox: ChatOutbox(root: folder.appendingPathComponent("Chat", isDirectory: true)))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func close() {
        chat.update([])
        a.hangUp()
        try? FileManager.default.removeItem(at: folder)
    }

    func reopen() {
        chat.update([])
        a.hangUp()
        chat = ChatModel(outbox: ChatOutbox(root: box))
    }

    func input(_ input: ChatEvent.Input) {
        chat.handle(.input(screen.selected, input)) { _ in XCTFail("Unexpected management action") }
    }

    func send(_ text: String) {
        input(.edit(text))
        input(.send(text, screen.files))
    }

    func wait(_ seconds: Double = 15, _ condition: () -> Bool) throws {
        let until = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() >= until { throw POSIXError(.ETIMEDOUT) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
    }

    func settle(_ delay: Double = 0.1) { RunLoop.current.run(until: Date().addingTimeInterval(ChatTestListener.pause(delay))) }

    func hello(first: Int = 6, last: Int? = nil, unsettled: Bool = false, history: [[String: Any]] = [],
               privacy: Bool = false, next: String? = nil) throws {
        chat.update([a.member])
        try wait { a.hasConnection }
        try a.accept()
        var greeting: [String: Any] = [
            "type": "hello", "chat": 1, "target": ["profile": "default", "generation": "one"],
            "epochs": ["first": first, "last": last ?? first, "unsettled": unsettled] as [String: Any],
            "commands": ["/continue", "/show", "/stop", "/upgrade"], "history": history, "turn_active": false,
            "images_dir": folder.path, "documents_dir": folder.path, "status": "Ready", "privacy": privacy
        ]
        greeting["next"] = next
        try a.line(greeting)
        if !unsettled {
            try wait { self.screen.field == (privacy ? .privacy : .write) && self.screen.selected.epoch == (last ?? first) }
        }
    }

    /// The app sends again after 1, 5, 15 and then every 60 s. On a busy Mac a
    /// cut can cost one attempt more, so wait for longer than the longest pause.
    func request(_ timeout: Double = 75) throws -> [String: Any] {
        try wait(timeout) { self.a.hasRequest }
        let request = try a.readRequest()
        XCTAssertEqual(request["type"] as? String, "submit")
        XCTAssertEqual(request["target"] as? [String: String], ["profile": "default", "generation": "one"])
        return request
    }

    func event(_ request: [String: Any], queued: Bool = false) throws -> [String: Any] {
        var message = a.message(try XCTUnwrap(request["text"] as? String), user: true)
        message["id"] = try XCTUnwrap(request["id"] as? String)
        message["queued"] = queued
        return message
    }

    func files(_ count: Int) throws -> [URL] {
        try (0..<count).map {
            let url = folder.appendingPathComponent("quote-\($0).txt")
            try Data("file \($0)".utf8).write(to: url)
            return url
        }
    }

    func attach(_ urls: [URL]) throws {
        let expected = screen.files.count + urls.count
        input(.attach(urls))
        try wait { self.screen.files.count == expected }
    }

    var items: [URL] {
        (try? FileManager.default.contentsOfDirectory(at: box, includingPropertiesForKeys: nil)) ?? []
    }

    func checkDisk(excludes text: String) throws {
        let files = try XCTUnwrap(FileManager.default.enumerator(at: box, includingPropertiesForKeys: nil))
        for case let file as URL in files {
            if let bytes = try? Data(contentsOf: file) {
                XCTAssertNil(bytes.range(of: Data(text.utf8)), file.lastPathComponent)
            }
        }
    }
}

@MainActor
final class ChatSendingTests: XCTestCase {
    func testLostBeforeDuringAndAfterStorageKeepsOneIDAndOneRow() throws {
        let lab = try SendLab()
        defer { lab.close() }
        try lab.hello()
        lab.a.hangUp()
        lab.send("Once")
        try lab.wait { lab.screen.rows.count == 1 }
        let id = try XCTUnwrap(lab.screen.rows.first?.id)
        try lab.hello(last: 7)
        let first = try lab.request()
        XCTAssertEqual(first["id"] as? String, id)
        XCTAssertEqual(first["epoch"] as? Int, 6)
        XCTAssertNil(first["confirmed_text"])
        lab.a.hangUp()
        try lab.hello(last: 8)
        let second = try lab.request()
        XCTAssertEqual(second["id"] as? String, id)
        XCTAssertNotEqual(first["ref"] as? String, second["ref"] as? String)
        let event = try lab.event(second)
        try lab.a.line(event)
        lab.settle()
        XCTAssertEqual(lab.screen.rows.map(\.id), [id])
        lab.a.hangUp()
        lab.reopen()
        try lab.hello(last: 9, history: [event])
        let repeated = try lab.request()
        XCTAssertEqual(repeated["id"] as? String, id)
        XCTAssertEqual(repeated["epoch"] as? Int, 6)
        try lab.a.submitAnswer(repeated, "already", state: "conversation")
        try lab.wait { !lab.items.contains { $0.lastPathComponent == id } }
        XCTAssertEqual(lab.screen.rows.map(\.id), [id])
        lab.reopen()
        try lab.hello(last: 9, history: [event])
        lab.settle()
        XCTAssertEqual(lab.screen.rows.map(\.id), [id])
        XCTAssertFalse(lab.a.hasRequest)
    }

    func testAckTableAndEventInEitherOrderWithHistoryInFlight() throws {
        let lab = try SendLab()
        defer { lab.close() }
        try lab.hello(next: "older")
        lab.chat.handle(.older(lab.screen.selected)) { _ in XCTFail() }
        try lab.wait { lab.a.hasRequest }
        let page = try lab.a.readRequest()
        let examples = [("accepted", ""), ("queued", ""), ("held", ""), ("already", "conversation"),
                        ("already", "queued"), ("already", "held")]
        var ids: [String] = []
        for (i, example) in examples.enumerated() {
            lab.send("text \(i)")
            let request = try lab.request()
            let id = try XCTUnwrap(request["id"] as? String)
            ids.append(id)
            let queued = example.0 == "queued" || example.1 == "queued"
            let message = try lab.event(request, queued: queued)
            if i == 0 {
                var stale = request
                stale["ref"] = page["ref"]
                try lab.a.submitAnswer(stale, "refused", code: "malformed")
                try lab.a.page(try XCTUnwrap(page["ref"] as? String), [])
                lab.settle()
                XCTAssertNil(lab.screen.rows.last?.delivery)
            }
            if i.isMultiple(of: 2) {
                try lab.a.line(message)
                try lab.wait { lab.screen.page?.index[id] != nil }
                XCTAssertEqual(lab.screen.rows.filter { $0.id == id }.count, 1)
            }
            let notice = example.0 == "held" || example.1 == "held" ? "Held safely \(i)" : nil
            try lab.a.submitAnswer(request, example.0, state: example.1.isEmpty ? nil : example.1, notice: notice)
            try lab.wait { !lab.items.contains { $0.lastPathComponent == id } }
            XCTAssertEqual(lab.screen.rows.filter { $0.id == id }.count, 1)
            if let notice { XCTAssertTrue(lab.screen.note?.contains(notice) == true) }
            if !i.isMultiple(of: 2) { try lab.a.line(message); lab.settle() }
            XCTAssertEqual(Set(lab.screen.rows.map(\.id)), Set(ids))
            XCTAssertEqual(lab.screen.rows.count, ids.count)
            XCTAssertEqual(lab.screen.rows.first { $0.id == id }?.queued, queued)
        }
    }

    func testPermanentRefusalsRemoveOnlyNamedFileAndChangeID() throws {
        let lab = try SendLab()
        defer { lab.close() }
        try lab.hello()
        for code in ["malformed", "empty", "future"] {
            lab.send(code)
            let request = try lab.request()
            try lab.a.submitAnswer(request, "refused", code: code)
            try lab.wait { lab.screen.rows.last?.delivery?.actions == [.edit, .discard] }
            lab.input(.outgoing(try XCTUnwrap(request["id"] as? String), .discard))
            XCTAssertTrue(lab.screen.rows.isEmpty)
        }
        let files = try lab.files(3)
        try lab.attach(files)
        lab.send("Three")
        let first = try lab.request()
        let id = try XCTUnwrap(first["id"] as? String)
        try lab.a.submitAnswer(first, "refused", code: "file", file: 1)
        try lab.wait { lab.screen.rows.last?.delivery == .refused(file: files[1].lastPathComponent) }
        XCTAssertEqual(lab.screen.rows.last?.delivery?.actions, [.edit, .removeFile, .discard])
        let record = lab.box.appendingPathComponent(id).appendingPathComponent("entry.json")
        try lab.wait {
            guard let bytes = try? Data(contentsOf: record) else { return false }
            return (try? JSONDecoder().decode(ChatOutbox.Entry.self, from: bytes))?.file == 1
        }
        lab.reopen()
        try lab.hello()
        XCTAssertEqual(lab.screen.rows.last?.delivery, .refused(file: files[1].lastPathComponent))
        lab.input(.outgoing(id, .removeFile))
        try lab.wait { lab.screen.draft == "Three" && lab.screen.rows.isEmpty }
        XCTAssertEqual(lab.screen.files.map(\.name), ["quote-0.txt", "quote-2.txt"])
        lab.send("Edited")
        let second = try lab.request()
        XCTAssertNotEqual(second["id"] as? String, id)
        let paths = try XCTUnwrap(second["attachments"] as? [String])
        XCTAssertEqual(try paths.map { try String(contentsOfFile: $0, encoding: .utf8) }, ["file 0", "file 2"])
    }

    func testSlowCopyAndTemporaryAnswersNeverOvertake() throws {
        let lab = try SendLab()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); lab.close() }
        lab.chat.outbox.beforeCopy = { if $0.text == "First" { gate.wait() } }
        try lab.hello()
        try lab.attach(lab.files(1))
        lab.send("First")
        lab.send("Second")
        lab.settle()
        XCTAssertFalse(lab.a.hasRequest)
        XCTAssertEqual(lab.screen.rows.map(\.text), ["First", "Second"], "a pressed message shows while its file is copied")
        XCTAssertNil(lab.screen.issue)
        gate.signal()
        var first = try lab.request()
        XCTAssertEqual(first["text"] as? String, "First")
        let id = try XCTUnwrap(first["id"] as? String)
        let copy = try XCTUnwrap((first["attachments"] as? [String])?.first)
        try lab.wait { lab.screen.rows.count == 2 }
        XCTAssertEqual(lab.screen.rows.map(\.text), ["First", "Second"])
        XCTAssertNil(lab.screen.rows.first?.delivery)
        XCTAssertFalse(lab.a.hasRequest)
        try lab.wait { lab.screen.rows.first?.delivery == .sending }
        XCTAssertFalse(lab.a.hasRequest)
        for (i, code) in ["busy", "unknown", "disk", "history", "future"].enumerated() {
            try lab.a.submitAnswer(first, code == "unknown" ? "uncertain" : "refused", code: code, retry: true)
            if i >= 2 {
                try lab.wait { lab.screen.rows.first?.delivery == .retry(uncertain: true, reason: ChatDelay(rawValue: code)) }
                lab.settle()
                XCTAssertEqual(lab.screen.rows.first?.delivery?.actions, [.retry, .discard])
                XCTAssertEqual(lab.screen.rows.last?.delivery, .behind)
                XCTAssertTrue(FileManager.default.fileExists(atPath: copy))
                XCTAssertFalse(lab.a.hasRequest)
                lab.input(.outgoing(id, .retry))
            }
            first = try lab.request()
            XCTAssertEqual(first["id"] as? String, id)
        }
        try lab.a.submitAnswer(first, "accepted")
        let second = try lab.request()
        XCTAssertEqual(second["text"] as? String, "Second")
        try lab.wait { !FileManager.default.fileExists(atPath: copy) }
    }

    func testDraftCopyOpenRequestAndReplacement() throws {
        let lab = try SendLab()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); lab.close() }
        lab.chat.outbox.beforeCopy = { if $0.text == "copy" { gate.wait() } }
        try lab.hello()
        lab.send("open")
        _ = try lab.request()
        lab.send("waiting")
        try lab.wait { lab.screen.rows.count == 2 }
        try lab.attach(lab.files(1))
        lab.send("copy")
        lab.input(.edit("draft"))
        try lab.wait { lab.items.contains { $0.lastPathComponent.hasPrefix(".copy-") } }
        try lab.a.line(["type": "history_reset"])
        try lab.hello(first: 7)
        gate.signal()
        lab.settle(0.3)
        XCTAssertTrue(lab.screen.rows.isEmpty && lab.screen.draft.isEmpty && lab.screen.files.isEmpty)
        XCTAssertFalse(lab.a.hasRequest)
        XCTAssertTrue(lab.items.allSatisfy { $0.pathExtension == "json" })
        lab.reopen()
        try lab.hello(first: 7)
        XCTAssertTrue(lab.screen.rows.isEmpty && lab.screen.draft.isEmpty)
        XCTAssertFalse(lab.a.hasRequest)
    }

    func testUnsettledThenRaisedLastPrivacyOffAndSettledReplacement() throws {
        let lab = try SendLab()
        defer { lab.close() }
        try lab.hello()
        lab.send("Unsent")
        let first = try lab.request()
        try lab.a.submitAnswer(first, "refused", code: "unsettled", retry: true)
        try lab.wait { lab.screen.held == 1 }
        try lab.hello(last: 7, unsettled: true)
        lab.settle()
        XCTAssertTrue(lab.screen.rows.isEmpty && !lab.a.hasRequest)
        try lab.a.line(["type": "history_reset"])
        try lab.hello(last: 8, privacy: true)
        XCTAssertTrue(lab.screen.rows.isEmpty && !lab.a.hasRequest)
        try lab.a.status()
        try lab.hello(last: 8)
        let valid = try lab.request()
        XCTAssertEqual(first["id"] as? String, valid["id"] as? String)
        XCTAssertEqual(valid["epoch"] as? Int, 6)
        lab.chat.turningOff(true)
        lab.chat.update([lab.a.off])
        XCTAssertEqual(lab.screen.rows.first?.delivery, .waiting)
        XCTAssertEqual(lab.screen.rows.first?.delivery?.actions, [.discard])
        lab.reopen()
        lab.chat.update([lab.a.member])
        try lab.a.accept()
        try lab.a.line(["type": "hello", "version": "0.2.87"])
        try lab.wait { lab.screen.field == .oldCLI }
        XCTAssertTrue(lab.screen.rows.isEmpty)
        lab.reopen()
        try lab.hello(last: 9)
        let request = try lab.request()
        XCTAssertEqual(request["id"] as? String, first["id"] as? String)
        try lab.a.submitAnswer(request, "refused", code: "replaced")
        try lab.hello(first: 10)
        XCTAssertTrue(lab.screen.rows.isEmpty)
        XCTAssertFalse(lab.a.hasRequest)
    }

    func testSwitchAndRecreateDuringCopy() throws {
        for replace in [false, true] {
            let lab = try SendLab()
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal(); lab.close() }
            let other = try AssistantServer("Home", profile: "home", generation: "two")
            lab.chat.outbox.beforeCopy = { _ in gate.wait() }
            try lab.hello()
            lab.chat.update([lab.a.member, other.member])
            try other.hello(["Home"])
            let large = try lab.files(1)
            let file = try FileHandle(forWritingTo: large[0])
            try file.truncate(atOffset: 80 * 1024 * 1024)
            try file.close()
            try lab.attach(large)
            lab.send("Desk")
            try lab.wait { lab.items.contains { $0.lastPathComponent.hasPrefix(".copy-") } }
            lab.chat.handle(.select(other.target)) { _ in XCTFail() }
            try lab.wait { lab.screen.rows.last?.text == "Home" }
            let new = try AssistantServer("New", generation: "three")
            if replace {
                lab.chat.update([new.member, other.member])
                try new.hello([])
            }
            gate.signal()
            if replace {
                lab.settle(0.3)
                XCTAssertFalse(new.hasRequest)
                XCTAssertFalse(lab.items.contains { UUID(uuidString: $0.lastPathComponent) != nil })
            } else {
                let request = try lab.request()
                XCTAssertEqual(request["text"] as? String, "Desk")
            }
            XCTAssertFalse(other.hasRequest)
            XCTAssertEqual(lab.screen.rows.map(\.text), ["Home"])
        }
    }

    func testCommandsStopChoicesAndConnectionEnd() throws {
        let lab = try SendLab()
        defer { lab.close() }
        try lab.hello()
        lab.send("/show")
        try lab.wait { lab.a.hasConnection }
        let show = try lab.a.answer(type: "command_result", lines: ["First", "Last"])
        XCTAssertEqual(show["type"] as? String, "command")
        XCTAssertEqual(show["line"] as? String, "/show")
        try lab.wait { lab.screen.note == "First\nLast" }
        XCTAssertTrue(lab.screen.rows.isEmpty)
        lab.send("/STOP@bree")
        XCTAssertEqual(lab.screen.prompt, .stop)
        XCTAssertFalse(lab.a.hasConnection)
        lab.input(.cancel)
        lab.send("/stop doesn't seem to work")
        XCTAssertEqual(lab.screen.prompt, .command)
        lab.input(.run)
        XCTAssertEqual(lab.screen.prompt, .stop)
        XCTAssertFalse(lab.a.hasConnection)
        lab.input(.cancel)
        lab.send("/stop doesn't seem to work")
        lab.input(.asMessage)
        let sentence = try lab.request()
        XCTAssertEqual(sentence["text"] as? String, "/stop doesn't seem to work")
        lab.send("/upgrade check")
        XCTAssertEqual(lab.screen.prompt, .command)
        lab.input(.run)
        try lab.wait { lab.a.hasConnection }
        let command = try lab.a.answer(type: "command_result", disconnect: true)
        XCTAssertEqual(command["line"] as? String, "/upgrade check")
        try lab.wait { lab.screen.note?.contains("The connection ended before the answer arrived.") == true }
        try lab.a.submitAnswer(sentence, "accepted")
        lab.send("/unlisted")
        XCTAssertEqual(lab.screen.prompt, .unknown)
        XCTAssertEqual(lab.screen.draft, "/unlisted")
        lab.input(.asMessage)
        let unknown = try lab.request()
        XCTAssertEqual(unknown["text"] as? String, "/unlisted")
        try lab.a.submitAnswer(unknown, "accepted")
        lab.send("/stop\n/show")
        let lines = try lab.request()
        XCTAssertEqual(lines["text"] as? String, "/stop\n/show")
        try lab.a.submitAnswer(lines, "accepted")
        try lab.attach(lab.files(1))
        lab.send("/")
        let file = try lab.request()
        XCTAssertEqual(file["text"] as? String, "/")
        try lab.a.submitAnswer(file, "accepted")
        lab.settle()
        XCTAssertFalse(lab.a.hasConnection)
        lab.reopen()
        try lab.hello()
        lab.settle()
        XCTAssertNil(lab.screen.note)
        XCTAssertFalse(lab.a.hasConnection || lab.a.hasRequest)
    }

    func testShowMoreAsksForItsOwnAnswerOnce() throws {
        func notice(_ left: Int) -> String {
            "\n\n[MESSAGE TRUNCATED — \(left) more characters. Send /continue to receive the next part.]"
        }
        let lab = try SendLab()
        defer { lab.close() }
        try lab.hello(history: [lab.a.message("One tw" + notice(5150))])
        try lab.wait { lab.screen.rows.count == 1 }
        XCTAssertEqual(lab.screen.more, .ready)
        lab.input(.more(12))
        lab.settle()
        XCTAssertFalse(lab.a.hasConnection, "a button of another answer")
        lab.input(.more(5150))
        XCTAssertEqual(lab.screen.more, .busy)
        lab.input(.more(5150))
        try lab.wait { lab.a.hasConnection }
        let part = CutAnswer.continued + "o three" + notice(900)
        let request = try lab.a.answer(type: "command_result", lines: [part])
        XCTAssertEqual(request["line"] as? String, "/continue 5150")
        lab.settle()
        XCTAssertFalse(lab.a.hasConnection, "asked once")
        try lab.a.line(lab.a.message(part))
        try lab.wait { lab.screen.rows.first?.text == "One two three" }
        XCTAssertEqual(lab.screen.rows.count, 1)
        XCTAssertEqual(lab.screen.rows.first?.left, 900)
        try lab.wait { lab.screen.more == .ready }
        XCTAssertNil(lab.screen.note)

        // Typed, it does the same and leaves no second copy.
        lab.send("/continue")
        try lab.wait { lab.a.hasConnection }
        let last = CutAnswer.continued + " four" + notice(80)
        try lab.a.line(lab.a.message(last))
        try lab.wait { lab.screen.rows.first?.text == "One two three four" }
        _ = try lab.a.answer(type: "command_result", lines: [last])
        lab.settle()
        XCTAssertNil(lab.screen.note)

        lab.input(.more(80))
        try lab.wait { lab.a.hasConnection }
        _ = try lab.a.answer(type: "command_result", lines: ["The rest of that answer is no longer kept."])
        try lab.wait { lab.screen.more == .over }
        try lab.a.line(lab.a.message("Another answer" + notice(70)))
        try lab.wait { lab.screen.rows.count == 2 }
        XCTAssertEqual(lab.screen.rows.map(\.left), [nil, 70])
        try lab.wait { lab.screen.more == .ready }
        lab.input(.more(70))
        try lab.wait { lab.a.hasConnection }
        _ = try lab.a.answer(type: "command_result", disconnect: true)
        try lab.wait { lab.screen.more == .ready }
        XCTAssertEqual(lab.screen.rows.last?.left, 70, "it can be asked again")
    }

    func testCallbackCannotReachDraftAndConfirmationSurvivesRestart() throws {
        let lab = try SendLab()
        defer { lab.close() }
        try lab.hello()
        try lab.attach(lab.files(1))
        let text = "/show http://localhost/auth/callback?%2563ode=ExampleOnly"
        lab.input(.edit(text))
        lab.settle(0.8)                                                  // past the pause after typing
        try lab.checkDisk(excludes: "ExampleOnly")
        lab.input(.send(text, lab.screen.files))
        XCTAssertEqual(lab.screen.prompt, .signin)
        XCTAssertEqual(lab.screen.files.count, 1)
        XCTAssertEqual(lab.screen.draft, text)
        lab.settle()
        try lab.checkDisk(excludes: "ExampleOnly")
        XCTAssertFalse(lab.a.hasRequest || lab.a.hasConnection)
        lab.input(.asMessage)
        let request = try lab.request()
        XCTAssertEqual(request["confirmed_text"] as? Bool, true)
        XCTAssertEqual(request["text"] as? String, text)
        lab.reopen()
        try lab.hello()
        let repeatRequest = try lab.request()
        XCTAssertEqual(repeatRequest["id"] as? String, request["id"] as? String)
        XCTAssertEqual(repeatRequest["confirmed_text"] as? Bool, true)
        try lab.a.submitAnswer(repeatRequest, "accepted")
        lab.send("UnrecognizedAddress")
        let missed = try lab.request()
        lab.input(.edit("newer"))
        try lab.a.submitAnswer(missed, "signin", code: "signin")
        try lab.wait { lab.screen.prompt == .signin && lab.screen.draft == "UnrecognizedAddress" }
        lab.settle()
        try lab.checkDisk(excludes: "UnrecognizedAddress")
        XCTAssertTrue(lab.screen.savedDraft)
        lab.input(.asMessage)
        let confirmed = try lab.request()
        XCTAssertEqual(confirmed["confirmed_text"] as? Bool, true)
        XCTAssertEqual(lab.screen.draft, "newer")
    }

    func testValidationAndEncodingLimitCopyFailureAndNoSpace() throws {
        let lab = try SendLab()
        defer { lab.close() }
        lab.chat.outbox.beforeCopy = { if $0.text == "Full" { throw POSIXError(.ENOSPC) } }
        try lab.hello()
        let empty = lab.folder.appendingPathComponent("empty.txt")
        try Data().write(to: empty)
        let big = lab.folder.appendingPathComponent("big.txt")
        try Data().write(to: big)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: 100 * 1024 * 1024 + 1)
        try handle.close()
        let missing = lab.folder.appendingPathComponent("gone")
        lab.input(.attach([lab.folder, missing, empty, big]))
        try lab.wait { lab.screen.issue != nil }
        for file in [lab.folder, missing, empty, big] {
            XCTAssertTrue(lab.screen.issue?.contains(file.lastPathComponent) == true)
        }
        XCTAssertTrue(lab.screen.files.isEmpty)
        let tooLong = String(repeating: "\"", count: 524_288)
        lab.send(tooLong)
        XCTAssertEqual(lab.screen.draft, tooLong)
        XCTAssertEqual(lab.screen.issue, "This message is too long to send.")
        let files = try lab.files(1)
        try lab.attach(files)
        lab.send("Full")
        try lab.wait { lab.screen.draft == "Full" && lab.screen.issue != nil }
        XCTAssertEqual(lab.screen.files.map(\.name), ["quote-0.txt"])
        try FileManager.default.removeItem(at: files[0])
        lab.send("Gone")
        try lab.wait { lab.screen.draft == "Gone" && lab.screen.issue?.contains("quote-0.txt") == true }
        XCTAssertEqual(lab.screen.files.map(\.name), ["quote-0.txt"])
        XCTAssertFalse(lab.a.hasRequest)
    }

    func testClipboardPNGAndDraftEpochAcrossRestart() throws {
        let lab = try SendLab()
        defer { lab.close() }
        try lab.hello()
        let image = try XCTUnwrap(NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?.tiffRepresentation)
        lab.input(.picture(image))
        try lab.wait { lab.screen.files.first?.thumbnail != nil }
        lab.input(.edit("Saved draft"))
        lab.chat.flush()                                                 // the app ends right after the last key
        lab.reopen()
        try lab.hello(last: 8)
        XCTAssertEqual(lab.screen.draft, "Saved draft")
        XCTAssertEqual(lab.screen.files.count, 1)
        lab.send("Caption")
        let request = try lab.request()
        XCTAssertEqual(request["epoch"] as? Int, 6)
        let path = try XCTUnwrap((request["attachments"] as? [String])?.first)
        XCTAssertTrue(path.hasSuffix(".png"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)).prefix(8), Data([137,80,78,71,13,10,26,10]))
        lab.chat.flush()
        for file in [lab.box] + lab.items + [URL(fileURLWithPath: path)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let mode = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
            XCTAssertEqual(mode, (attributes[.type] as? FileAttributeType) == .typeDirectory ? 0o700 : 0o600)
        }
    }

    func testCrashBeforeAndAfterPublishingDirectory() throws {
        for published in [false, true] {
            let lab = try SendLab()
            defer { lab.close() }
            let outbox = lab.chat.outbox
            var draft = ChatOutbox.Draft(target: lab.a.target, epoch: 6)
            draft.text = "Recover"
            draft.files = try lab.files(1).map { ChatOutbox.Source($0) }
            var pad = ChatOutbox.Pad(lab.a.target)
            pad.copying = [draft]
            var saved = false
            outbox.save(pad) { saved = $0 }
            try lab.wait { saved }
            let partial = lab.box.appendingPathComponent(".copy-" + draft.id)
            if published {
                var ready = false
                outbox.store(draft) { if case .success = $0 { ready = true } }
                try lab.wait { ready }
                try FileManager.default.removeItem(at: draft.files[0].url)
            } else {
                try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: false)
                try Data("unfinished".utf8).write(to: partial.appendingPathComponent("entry.json"))
            }
            lab.reopen()
            try lab.hello()
            let request = try lab.request()
            XCTAssertEqual(request["id"] as? String, draft.id)
            XCTAssertEqual(lab.screen.rows.map(\.text), ["Recover"])
            let copy = try XCTUnwrap((request["attachments"] as? [String])?.first)
            XCTAssertEqual(try String(contentsOfFile: copy, encoding: .utf8), "file 0")
            XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
            try lab.a.submitAnswer(request, "queued")
            try lab.wait { !FileManager.default.fileExists(atPath: copy) }
            lab.reopen()
            try lab.hello(history: [lab.event(request, queued: true)])
            lab.settle()
            XCTAssertEqual(lab.screen.rows.map(\.id), [draft.id])
            XCTAssertTrue(lab.screen.draft.isEmpty)
            XCTAssertFalse(lab.a.hasRequest)
        }
    }

    func testLinkedAndLockedFilesAreCopiedAndTheOriginalsStayAsTheyWere() throws {
        let lab = try SendLab()
        defer { lab.close() }
        try lab.hello()
        let files = try lab.files(2)
        let link = lab.folder.appendingPathComponent("linked.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: files[0])
        XCTAssertEqual(chmod(files[0].path, 0o644), 0)
        XCTAssertEqual(chflags(files[1].path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(files[1].path, 0) }
        try lab.attach([link, files[1]])
        lab.send("Two")
        let request = try lab.request()
        let copies = try XCTUnwrap(request["attachments"] as? [String])
        XCTAssertEqual(copies.map { ($0 as NSString).lastPathComponent }, ["linked.txt", "quote-1.txt"])
        for (i, path) in copies.enumerated() {
            var info = stat()
            XCTAssertEqual(lstat(path, &info), 0)
            XCTAssertEqual(info.st_mode, S_IFREG | 0o600, path)
            XCTAssertEqual(info.st_flags & UInt32(UF_IMMUTABLE), 0)
            XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "file \(i)")
        }
        var original = stat()
        XCTAssertEqual(stat(files[0].path, &original), 0)
        XCTAssertEqual(original.st_mode & 0o777, 0o644)
        try lab.a.submitAnswer(request, "accepted")
        try lab.wait { !FileManager.default.fileExists(atPath: copies[1]) }
    }

    func testOnlyAConfirmedListDeletesAnotherAssistantsUnsentMessage() throws {
        let lab = try SendLab()
        defer { lab.close() }
        let other = try AssistantServer("Home", profile: "home", generation: "two")
        try lab.hello()
        lab.chat.update([lab.a.member, other.member])
        try other.hello([])
        lab.chat.handle(.select(other.target)) { _ in XCTFail() }
        try lab.wait { lab.screen.selected.target == other.target && lab.screen.field == .write }
        lab.send("Keep")
        try lab.wait { other.hasRequest }
        let id = try XCTUnwrap(other.readRequest()["id"] as? String)
        lab.chat.update([lab.a.member], confirmed: false)
        lab.settle(0.3)
        XCTAssertTrue(lab.items.contains { $0.lastPathComponent == id })
        lab.chat.update([lab.a.member])
        try lab.wait { !lab.items.contains { $0.lastPathComponent == id } }
    }

    func testDamagedFilesDoNotCloseTheChat() throws {
        let lab = try SendLab()
        defer { lab.close() }
        try lab.hello()
        lab.input(.edit("Draft"))
        lab.chat.flush()
        let pad = try XCTUnwrap(lab.items.first { $0.pathExtension == "json" })
        lab.reopen()
        try Data("{".utf8).write(to: pad)
        let broken = lab.box.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: false)
        try Data("{".utf8).write(to: broken.appendingPathComponent("entry.json"))
        try lab.hello()
        lab.send("Works")
        XCTAssertEqual(try lab.request()["text"] as? String, "Works")
        XCTAssertTrue(FileManager.default.fileExists(atPath: broken.path))
    }

    func testRosterPauseHeldDiscardAndReadMarkRecovery() throws {
        let lab = try SendLab()
        defer { lab.close() }
        try lab.hello(history: [lab.a.message("Read")])
        try lab.a.line(lab.a.message("Next"))
        try lab.wait { lab.screen.assistant?.unread == .count(1) }
        lab.chat.handle(.seen(lab.screen.selected, "Next")) { _ in XCTFail() }
        lab.chat.update(nil)
        lab.send("Hold this")
        try lab.wait { lab.screen.rows.last?.text == "Hold this" }
        lab.settle()
        XCTAssertFalse(lab.a.hasRequest)
        lab.chat.update([lab.a.member])
        let request = try lab.request()
        let id = try XCTUnwrap(request["id"] as? String)
        lab.reopen()
        try lab.hello(history: ["Read", "Next", "Later"].map { lab.a.message($0) })
        XCTAssertEqual(lab.screen.assistant?.unread, .count(1))
        let repeated = try lab.request()
        XCTAssertEqual(repeated["id"] as? String, id)
        try lab.a.submitAnswer(repeated, "refused", code: "unsettled", retry: true)
        try lab.wait { lab.screen.held == 1 }
        lab.input(.discardHeld)
        try lab.wait { !lab.items.contains { $0.lastPathComponent == id } }
        try lab.hello(last: 7)
        lab.settle()
        XCTAssertTrue(lab.screen.rows.isEmpty)
        XCTAssertFalse(lab.a.hasRequest)
    }

    func testRefusedRowKeepsTheReadingPointAndEditReturnsToEditor() throws {
        let server = try AssistantServer("Desk")
        let window = try LiveChatFixture()
        defer { window.close() }
        window.chat.update([server.member])
        try server.hello((1...60).map { "Line \($0)" })
        try window.until { window.screen.rows.count == 60 }
        window.settle()
        let list = try XCTUnwrap(window.views(ConversationList.self).first)
        let anchor = try XCTUnwrap(window.views(NSHostingView<MessageView>.self).first { $0.rootView.row.text == "Line 30" })
        list.scroll.contentView.scroll(to: NSPoint(x: 0, y: anchor.frame.minY - 5))
        list.scroll.reflectScrolledClipView(list.scroll.contentView)
        window.settle()
        let y = anchor.convert(anchor.bounds, to: nil).maxY
        window.send(.input(window.screen.selected, .edit("Try this")))
        window.settle()
        try window.press("Send")
        try window.until { server.hasRequest }
        let request = try server.readRequest()
        try server.submitAnswer(request, "refused", code: "malformed")
        try window.until { window.screen.rows.last?.delivery == .refused(file: nil) }
        window.settle()
        XCTAssertTrue(anchor.window === window.window)
        XCTAssertEqual(anchor.convert(anchor.bounds, to: nil).maxY, y, accuracy: 1)
        list.jump.performClick(nil)
        window.settle()
        let row = try XCTUnwrap(window.views(NSHostingView<MessageView>.self).first { $0.rootView.row.text == "Try this" })
        try window.press("Edit", in: row)
        try window.until { window.views(ChatTextView.self).first?.string == "Try this" && window.screen.rows.count == 60 }
        XCTAssertFalse(server.hasRequest)
    }

    func testSendingScreenshots() throws {
        _ = NSApplication.shared
        let shots = Screenshots.all.filter { $0.name.hasPrefix("sending-") }
        XCTAssertEqual(shots.count, 9)
        for lang in Lang.allCases {
            for dark in [false, true] {
                var rendered = Set<Data>()
                for shot in shots {
                    try autoreleasepool {
                        let data = try XCTUnwrap(Screenshots.render(shot.view(lang), size: shot.size, dark: dark))
                        XCTAssertTrue(rendered.insert(data).inserted, "Indistinguishable delivery states at " + shot.name)
                        if let path = ProcessInfo.processInfo.environment["BRIGLIA_SHOTS"], !path.isEmpty {
                            let folder = URL(fileURLWithPath: path).appendingPathComponent(lang.rawValue)
                                .appendingPathComponent(dark ? "dark" : "light")
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            try data.write(to: folder.appendingPathComponent(shot.name + ".png"))
                        }
                        let image = try XCTUnwrap(NSBitmapImageRep(data: data))
                        XCTAssertGreaterThanOrEqual(image.pixelsWide, Int(shot.size.width))
                        XCTAssertGreaterThanOrEqual(image.pixelsHigh, Int(shot.size.height))
                    }
                }
            }
        }
    }
}
#endif
