#if DEBUG
import AppKit
import Combine
import XCTest
import ChatTestSupport
@testable import BrigliaUI
@testable import HostKit

@MainActor
private final class FileRecorder: ChatRecorder {
    var permitted = true
    var file: URL?
    var interrupt: (@MainActor () -> Void)?
    var running = false
    func permission(_ reply: @escaping @MainActor (Bool) -> Void) { reply(permitted) }
    func start(_ file: URL, interrupted: @escaping @MainActor () -> Void) throws {
        try Data("audio".utf8).write(to: file)
        self.file = file
        interrupt = interrupted
        running = true
    }
    func sample() -> (seconds: Int, level: Double, running: Bool) { (14, 0.6, running) }
    func stop() { running = false; interrupt = nil }
}

@MainActor
private final class Notices: ChatNotifications {
    var clicked: ((ChatScreen.ID) -> Void)?
    var granted = true
    var prompted = false
    var shown: [(id: ChatScreen.ID, title: String, body: String)] = []
    func allowed() async -> Bool { prompted = true; return granted }
    func post(_ id: ChatScreen.ID, title: String, body: String) { shown.append((id, title, body)) }
    var cleared: [AssistantTarget] = []
    func clear(_ target: AssistantTarget) { cleared.append(target) }
}

@MainActor
private final class VoiceLab {
    let a: AssistantServer
    let mic = FileRecorder()
    let notices = Notices()
    let app = AppModel(outside: .init())
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var chat: ChatModel
    var screen: ChatScreen { chat.screen(face: app.face, question: nil, lang: .en) }
    var front = false
    var opened = false

    init() throws {
        a = try AssistantServer("Desk")
        chat = ChatModel(outbox: ChatOutbox(root: folder))
        connect()
        try greet()
    }

    func connect() {
        chat.recorder = mic
        chat.checkVoice = { $0(true) }
        chat.notifications = notices
        chat.isFront = { [weak self] _ in self?.front == true }
        chat.openWindow = { [weak self] in self?.opened = true }
        chat.update([a.member])
    }

    func greet(epoch: Int = 6, last: Int? = nil, history: [String] = []) throws {
        try wait { a.hasConnection }
        try a.hello(history, epoch: epoch, last: last)
        try wait { screen.field == .write && screen.selected.epoch == (last ?? epoch) && chat.chats[a.target]?.connected == true }
    }

    func close() {
        chat.flush()
        chat.update([])
        a.hangUp()
        try? FileManager.default.removeItem(at: folder)
    }

    func restart(history: [String] = []) throws {
        chat.flush()
        chat.update([])
        a.hangUp()
        chat = ChatModel(outbox: ChatOutbox(root: folder))
        connect()
        try greet(history: history)
    }

    func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.18 * ChatTestListener.slow)) }

    func wait(_ condition: () -> Bool) throws {
        let until = Date().addingTimeInterval(20)
        while !condition() {
            if Date() >= until { throw POSIXError(.ETIMEDOUT) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
    }

    func event(_ event: ChatEvent) { chat.handle(event) { _ in XCTFail("Unexpected management action") } }
    func input(_ input: ChatEvent.Input) { event(.input(screen.selected, input)) }

    func record() throws -> String {
        input(.microphone)
        return try XCTUnwrap(screen.recording?.id)
    }

    func read(_ type: String) throws -> [String: Any] {
        try wait { a.hasRequest }
        let request = try a.readRequest()
        XCTAssertEqual(request["type"] as? String, type)
        XCTAssertEqual(request["target"] as? [String: String], ["profile": "default", "generation": "one"])
        XCTAssertEqual(request["epoch"] as? Int, 6)
        return request
    }

    func send() throws -> [String: Any] {
        let id = try record()
        input(.sendRecording(id))
        let request = try read("transcribe")
        XCTAssertEqual(request["id"] as? String, id)
        XCTAssertEqual(request["path"] as? String, mic.file?.path)
        return request
    }

    func sidecar(_ request: [String: Any], wrong: String? = nil) throws {
        let file = try XCTUnwrap(mic.file).deletingPathExtension().appendingPathExtension("transcript.json")
        var saved = request
        saved["text"] = "/stop"
        if wrong == "id" { saved["id"] = UUID().uuidString }
        if wrong == "epoch" { saved["epoch"] = 7 }
        if wrong == "target" { saved["target"] = ["profile": "default", "generation": "two"] }
        try JSONSerialization.data(withJSONObject: saved).write(to: file, options: .atomic)
    }

    func message(_ text: String) -> [String: Any] {
        var message = a.message(text)
        message["for"] = "app"
        return message
    }
}

@MainActor
final class ChatVoiceTests: XCTestCase {
    func testProviderDenialDiscardAndInterruption() throws {
        let w = try VoiceLab()
        defer { w.close() }
        w.chat.checkVoice = { $0(false) }
        w.input(.microphone)
        XCTAssertEqual(w.screen.micIssue, .provider)
        XCTAssertNil(w.mic.file)
        w.chat.checkVoice = { $0(true) }
        w.mic.permitted = false
        w.input(.microphone)
        XCTAssertEqual(w.screen.micIssue, .refused)
        XCTAssertNil(w.mic.file)
        w.mic.permitted = true
        for reason in ["discard", "sleep", "call", "limit", "close", "off"] {
            let id = try w.record()
            let file = try XCTUnwrap(w.mic.file)
            XCTAssertEqual(file.lastPathComponent, "recording.m4a")
            XCTAssertEqual(file.deletingLastPathComponent().lastPathComponent, id)
            try w.wait { w.screen.recording?.seconds == 14 }
            XCTAssertEqual(w.chat.sound.levels.last, 0.6)
            XCTAssertEqual(w.chat.sound.seconds, 14)
            switch reason {
            case "sleep": w.mic.interrupt?()
            case "call": w.mic.running = false
            case "limit":
                let handle = try FileHandle(forWritingTo: file)
                try handle.truncate(atOffset: 50 * 1024 * 1024)
                try handle.close()
            case "close": w.chat.endRecording()
            case "off":
                w.chat.off()
                XCTAssertFalse(w.mic.running)
                try w.restart()
            default: break
            }
            if reason != "discard" {
                try w.wait { w.screen.recording?.active == false }
                XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            }
            w.input(.discardRecording(id))
            w.chat.flush()
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
            XCTAssertNil(w.screen.recording)
            XCTAssertFalse(w.a.hasRequest)
        }
    }

    func testSwitchWhileRecordingKeepsFirstTargetAndEpoch() throws {
        let w = try VoiceLab()
        defer { w.close() }
        let b = try AssistantServer("Travel", profile: "travel", generation: "two")
        w.chat.update([w.a.member, b.member])
        try b.hello([], epoch: 42)
        let id = try w.record()
        w.event(.select(b.target))
        try w.wait { w.screen.selected.epoch == 42 }
        XCTAssertTrue(w.screen.assistants[0].recording)
        XCTAssertNil(w.screen.recording)
        w.a.hangUp()
        try w.wait { w.a.hasConnection }
        try w.a.hello([], epoch: 6, last: 9)
        try w.wait { w.chat.chats[w.a.target]?.epoch == 9 }
        w.event(.select(w.a.target))
        XCTAssertEqual(w.screen.recording?.id, id)
        let press = ChatEvent.input(w.screen.selected, .sendRecording(id))
        w.event(.select(b.target))
        w.event(press)
        let request = try w.read("transcribe")
        XCTAssertEqual(request["id"] as? String, id)
        XCTAssertFalse(b.hasRequest)
    }

    func testWipeAndRecreationDuringRecording() throws {
        let w = try VoiceLab()
        defer { w.close() }
        _ = try w.record()
        let old = try XCTUnwrap(w.mic.file)
        w.a.hangUp()
        try w.greet(epoch: 7)
        w.chat.flush()
        XCTAssertNil(w.screen.recording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        _ = try w.record()
        let next = try XCTUnwrap(w.mic.file)
        let b = try AssistantServer("Desk", generation: "other")
        w.chat.update([b.member])
        try b.hello([], epoch: 7)
        try w.wait { w.screen.field == .write }
        w.chat.flush()
        XCTAssertFalse(w.mic.running)
        XCTAssertNil(w.screen.recording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: next.path))
        XCTAssertFalse(b.hasRequest)
    }

    func testTranscriptHoldsLaterTextAndOnlySubmitRepeats() throws {
        let w = try VoiceLab()
        defer { w.close() }
        let r = try w.send()
        w.input(.send("later", []))
        try w.wait { w.screen.rows.last?.text == "later" }
        w.settle()
        XCTAssertFalse(w.a.hasRequest)
        XCTAssertEqual(w.screen.rows.first?.delivery, .transcribing)
        try w.a.line(["type": "transcript", "ref": try XCTUnwrap(r["ref"]), "id": try XCTUnwrap(r["id"]), "text": "/stop"])
        let first = try w.read("submit")
        XCTAssertEqual(first["text"] as? String, "/stop")
        XCTAssertEqual(first["voice"] as? Bool, true)
        XCTAssertEqual(first["id"] as? String, r["id"] as? String)
        try w.a.submitAnswer(first, "refused", code: "busy", retry: true)
        let repeatSend = try w.read("submit")
        XCTAssertEqual(repeatSend["id"] as? String, first["id"] as? String)
        try w.a.submitAnswer(repeatSend, "accepted")
        let later = try w.read("submit")
        XCTAssertEqual(later["text"] as? String, "later")
        XCTAssertNil(later["voice"])
        w.chat.flush()
        let file = try XCTUnwrap(w.mic.file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
    }

    func testDiscardWhileTranscribingLetsTheNextOneGo() throws {
        let w = try VoiceLab()
        defer { w.close() }
        let r = try w.send(), id = try XCTUnwrap(r["id"] as? String)
        let folder = try XCTUnwrap(w.mic.file).deletingLastPathComponent()
        w.input(.send("later", []))
        try w.wait { w.screen.rows.last?.text == "later" }
        XCTAssertEqual(w.screen.rows.first?.delivery?.actions, [.discard])
        w.input(.outgoing(id, .discard))
        let later = try w.read("submit")
        XCTAssertEqual(later["text"] as? String, "later")
        // Its text comes all the same.
        try w.a.line(["type": "transcript", "ref": try XCTUnwrap(r["ref"]), "id": id, "text": "too late"])
        try w.a.submitAnswer(later, "accepted")
        w.settle()
        w.chat.flush()
        XCTAssertFalse(w.a.hasRequest)
        XCTAssertFalse(w.screen.rows.contains { $0.text == "too late" || $0.voice })
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let next = try w.send()
        XCTAssertNotEqual(next["id"] as? String, id)
    }

    func testOnlyTheFirstRecordingWaitsForTheProviders() throws {
        let w = try VoiceLab()
        defer { w.close() }
        var waiting: [@MainActor (Bool?) -> Void] = []
        w.chat.checkVoice = { waiting.append($0) }
        w.input(.microphone)
        XCTAssertEqual(w.screen.micIssue, .checking)
        XCTAssertNil(w.screen.recording)
        waiting.removeFirst()(true)
        w.input(.discardRecording(try XCTUnwrap(w.screen.recording?.id)))
        w.input(.discardRecording(try w.record()))
        // The provider was removed meanwhile: the next press says so.
        waiting.removeFirst()(false)
        w.input(.microphone)
        XCTAssertNil(w.screen.recording)
        waiting.removeFirst()(false)
        XCTAssertEqual(w.screen.micIssue, .provider)
    }

    /// The level comes ten times a second. The window itself isn't drawn again for that.
    func testTheLevelDoesNotRedrawTheWindow() throws {
        let w = try VoiceLab()
        defer { w.close() }
        _ = try w.record()
        try w.wait { w.chat.sound.seconds == 14 }
        w.settle()
        var redrawn = 0
        let watch = w.chat.objectWillChange.sink { redrawn += 1 }
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        watch.cancel()
        XCTAssertEqual(redrawn, 0)
        XCTAssertEqual(w.screen.recording?.seconds, 14)
    }

    func testLostAnswerWithAndWithoutMatchingSavedText() throws {
        for wrong in [nil, "missing", "id", "target", "epoch"] as [String?] {
            let w = try VoiceLab()
            defer { w.close() }
            let r = try w.send()
            if wrong != "missing" { try w.sidecar(r, wrong: wrong) }
            w.a.hangUp()
            try w.greet()
            if wrong == nil {
                let sent = try w.read("submit")
                XCTAssertEqual(sent["text"] as? String, "/stop")
                XCTAssertEqual(sent["voice"] as? Bool, true)
            } else {
                try w.wait { w.screen.rows.first?.delivery == .transcriptionFailed(charged: true) }
                w.settle()
                XCTAssertFalse(w.a.hasRequest)
                w.input(.outgoing(try XCTUnwrap(r["id"] as? String), .transcribe))
                let retry = try w.read("transcribe")
                XCTAssertEqual(retry["id"] as? String, r["id"] as? String)
                XCTAssertNotEqual(retry["ref"] as? String, r["ref"] as? String)
            }
        }
    }

    func testRestartBeforeSendDuringTranscriptionAndDuringSubmit() throws {
        let w = try VoiceLab()
        defer { w.close() }
        let id = try w.record()
        try w.restart()
        XCTAssertEqual(w.screen.recording?.id, id)
        XCTAssertFalse(w.a.hasRequest)
        w.input(.sendRecording(id))
        let r = try w.read("transcribe")
        try w.restart()
        try w.wait { w.screen.rows.first?.delivery == .transcriptionFailed(charged: true) }
        w.settle()
        XCTAssertFalse(w.a.hasRequest)
        try w.sidecar(r)
        try w.restart()
        let request = try w.read("submit")
        XCTAssertEqual(request["voice"] as? Bool, true)
        XCTAssertEqual(request["text"] as? String, "/stop")
        try w.restart()
        let repeated = try w.read("submit")
        XCTAssertEqual(repeated["id"] as? String, id)
        try w.a.submitAnswer(repeated, "already", state: "conversation")
        try w.wait { !FileManager.default.fileExists(atPath: w.mic.file?.path ?? "") }
        try w.restart()
        w.settle()
        XCTAssertFalse(w.a.hasRequest)
    }

    func testRefusalChargeSurvivesRestartAndDiscard() throws {
        for charged in [true, false] {
            let w = try VoiceLab()
            defer { w.close() }
            let r = try w.send()
            let id = try XCTUnwrap(r["id"] as? String)
            try w.a.line(["type": "nack", "ref": try XCTUnwrap(r["ref"]), "id": id, "outcome": "refused",
                          "code": "failed", "error": "Failed", "charged": charged, "retry": false])
            try w.wait { w.screen.rows.first?.delivery == .transcriptionFailed(charged: charged) }
            try w.restart()
            try w.wait { w.screen.rows.first?.delivery == .transcriptionFailed(charged: charged) }
            let delivery = try XCTUnwrap(w.screen.rows.first?.delivery)
            XCTAssertEqual(delivery.actions, [.transcribe, .discard])
            XCTAssertEqual(delivery.label(L(.en)).contains("This may be charged again."), charged)
            w.settle()
            XCTAssertFalse(w.a.hasRequest)
            w.input(.outgoing(id, .discard))
            w.chat.flush()
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(w.mic.file).path))
        }
    }

    func testNotificationsFrontOtherClosedDuplicatePrivacyAndClick() throws {
        let w = try VoiceLab()
        defer { w.close() }
        w.front = true
        try w.a.line(w.message("in front"))
        try w.wait { w.screen.rows.last?.text == "in front" }
        XCTAssertFalse(w.notices.prompted)
        let b = try AssistantServer("Travel", profile: "travel", generation: "two")
        w.chat.update([w.a.member, b.member])
        try b.hello([], epoch: 9)
        w.event(.select(b.target))
        try w.wait { w.screen.field == .write }
        let line = w.message("First line\nHidden line")
        try w.a.line(line)
        try w.a.line(line)
        try w.wait { w.notices.shown.count == 1 }
        XCTAssertEqual(w.notices.shown.first?.body, "First line")
        XCTAssertEqual(w.notices.shown.first?.title, "Desk")
        w.front = false
        w.notices.clicked?(try XCTUnwrap(w.notices.shown.first?.id))
        XCTAssertTrue(w.opened)
        XCTAssertEqual(w.screen.selected.target, w.a.target)
        try w.a.line(w.a.message("phone"))
        var user = w.message("me")
        user["role"] = "user"
        try w.a.line(user)
        try w.a.line(w.message(String(repeating: "a", count: 160)))
        try w.wait { w.notices.shown.count == 2 }
        XCTAssertEqual(w.notices.shown.last?.body, String(repeating: "a", count: 120) + "…")
        try w.a.status(true)
        try w.a.line(w.message("private"))
        try w.wait { w.notices.shown.count == 3 }
        XCTAssertEqual(w.notices.shown.last?.body, "")
        // Hidden now: nothing of this chat stays in macOS's list.
        XCTAssertEqual(w.notices.cleared.last, w.a.target)
        w.opened = false
        w.chat.update([b.member])
        w.notices.clicked?(try XCTUnwrap(w.notices.shown.last?.id))
        XCTAssertTrue(w.opened)
        XCTAssertEqual(w.screen.selected.target, b.target)
    }

    func testNoNotificationFromHistoryAfterReconnectOrWhenDenied() throws {
        let w = try VoiceLab()
        defer { w.close() }
        try w.a.line(w.message("once"))
        try w.wait { w.notices.shown.count == 1 }
        w.a.hangUp()
        try w.wait { w.a.hasConnection }
        try w.a.accept()
        try w.a.line(["type": "hello", "chat": 1, "target": ["profile": "default", "generation": "one"],
                      "epochs": ["first": 6, "last": 6], "history": [w.message("history")], "next": "older",
                      "status": "Ready", "images_dir": "", "documents_dir": "", "privacy": false, "turn_active": false])
        let page = try w.read("history")
        try w.a.page(try XCTUnwrap(page["ref"] as? String), [w.message("once")])
        try w.a.line(w.message("once"))
        try w.a.line(w.message("history"))
        try w.wait { w.screen.rows.last?.text == "once" || w.screen.rows.last?.text == "history" }
        w.settle()
        XCTAssertEqual(w.notices.shown.count, 1)
        w.notices.granted = false
        try w.a.line(w.message("denied"))
        try w.wait { w.screen.rows.last?.text == "denied" }
        w.settle()
        XCTAssertEqual(w.notices.shown.count, 1)
    }

    func testUserFromElsewhereMarksReadAndWorkingUsesStart() throws {
        let w = try VoiceLab()
        defer { w.close() }
        try w.a.line(w.a.message("one"))
        try w.wait { w.screen.assistants[0].unread == .count(1) }
        // Opening the chat cleared once already.
        w.notices.cleared = []
        try w.a.line(w.a.message("from phone", user: true))
        try w.a.line(w.a.message("two"))
        try w.wait { w.screen.rows.count == 3 }
        XCTAssertEqual(w.screen.assistants[0].unread, .count(1))
        XCTAssertTrue(w.notices.cleared.contains(w.a.target))
        try w.restart(history: ["one", "from phone", "two"])
        XCTAssertEqual(w.screen.assistants[0].unread, .count(1))
        try w.a.status()
        try w.wait { w.screen.work != nil }
        XCTAssertEqual(w.screen.work?.label(L(.en)), "Working")
        try w.a.status(started: 100)
        try w.wait { w.screen.work?.since != nil }
        var work = try XCTUnwrap(w.screen.work)
        work.now = Date(timeIntervalSince1970: 180)
        XCTAssertEqual(work.label(L(.en)), "Working for 1 min 20 s")
        XCTAssertEqual(work.label(L(.it)), "Al lavoro da 1 min 20 s")
    }

    func testVoiceAndSetupPictures() throws {
        _ = NSApplication.shared
        let shots = Screenshots.all.filter { $0.name.hasPrefix("voice-") || $0.name == "setup-06-chat" }
        XCTAssertEqual(shots.count, 6)
        for lang in Lang.allCases {
            for dark in [false, true] {
                var rendered = Set<Data>()
                for shot in shots {
                    try autoreleasepool {
                        let data = try XCTUnwrap(Screenshots.render(shot.view(lang), size: shot.size, dark: dark))
                        XCTAssertTrue(rendered.insert(data).inserted, shot.name)
                        let image = try XCTUnwrap(NSBitmapImageRep(data: data))
                        XCTAssertGreaterThanOrEqual(image.pixelsWide, Int(shot.size.width))
                        if let path = ProcessInfo.processInfo.environment["BRIGLIA_SHOTS"], !path.isEmpty {
                            let folder = URL(fileURLWithPath: path).appendingPathComponent(lang.rawValue)
                                .appendingPathComponent(dark ? "dark" : "light")
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            try data.write(to: folder.appendingPathComponent(shot.name + ".png"))
                        }
                    }
                }
            }
        }
    }
}
#endif
