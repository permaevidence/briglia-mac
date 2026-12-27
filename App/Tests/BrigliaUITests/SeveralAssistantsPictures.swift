#if DEBUG
import AppKit
import Foundation
import os
import SwiftUI
import XCTest
@testable import BrigliaUI
import ChatTestSupport
@testable import HostKit

/// Assistants that exist only here: what the starter and Briglia would say about them. The first is the first assistant.
private final class Team: Sendable {
    typealias Object = [String: Any]

    struct Mate: Sendable {
        var name: String
        var character: String
        var ai = "DeepSeek V4.1 Flash"
        /// What it does, and how Briglia's runner lists it.
        var level = "free"
        var runner = "running"
    }

    enum Moment {
        case on, old, off, starting, crash, turningOff, waitsForRestart, waitsForUpdate, readyForUpdate, terminal, moving, cannotCheck, notAllOff
    }

    static let key = String(repeating: "b", count: 64)
    static let instance = String(repeating: "a", count: 32)
    static let hash = String(repeating: "ab", count: 20)
    static let executable = "/synthetic/bin/engine"
    static let root = "/synthetic/data"
    static let computer = "MacBook Pro di Anna"

    let mates: [Mate]
    let busy: Bool
    let permissions: String
    let told: Bool
    /// The answer to a request of this type: a result code, "error:<reason>", "hold" (until `release`) or "lost".
    let answers: [String: String]
    let release = DispatchSemaphore(value: 0)

    init(_ mates: [Mate], busy: Bool = false, permissions: String = "full", told: Bool = true, answers: [String: String] = [:]) {
        self.mates = mates
        self.busy = busy
        self.permissions = permissions
        self.told = told
        self.answers = answers
    }

    var several: Bool { mates.count > 1 }
    func id(_ i: Int) -> String { i == 0 ? "default" : "extra-\(i)" }
    func generation(_ i: Int) -> String { "00000000-0000-4000-8000-00000000000\(i)" }

    // MARK: what the starter says

    func snapshot(_ moment: Moment = .on, pass: Int = 1) throws -> Snapshot {
        var s = Snapshot.empty(at: 1000)
        s.starter = "starter"
        s.pass = pass
        s.begun = pass
        s.observed = true
        s.adoptionAbsent = false
        s.adoption = .init(executable: Self.executable, dataRoot: Self.root, hostedConsent: true,
                           hostedEstablished: true, permissionsPassed: permissions, cliVersion: "1.0")
        s.view = "running"
        s.desired = "running"
        s.intentCounter = 4
        s.launch = .init(phase: "running")
        s.leaseHeld = true
        s.ownerIsOwnChild = true
        s.ownerParentedHere = true
        s.ownerObservedAt = Driver.monotonicSeconds()
        s.lastGeneration = 4
        let terminal = moment == .terminal
        let supervised = several && ![.terminal, .moving, .cannotCheck].contains(moment)
        s.owner = try owner(kind: terminal ? "terminal_chat" : "host", runner: moment != .old, supervisor: supervised)
        if several {
            s.extras = extras(.running)
            s.displayActivity = AssistantDisplayActivity([
                "schema": 1, "main_generation": generation(0), "revision": 41,
                "extras": mates.indices.dropFirst().map { ["id": id($0), "generation": generation($0), "state": mates[$0].level] }
            ] as Object)
            XCTAssertNotNil(s.displayActivity)
        }
        switch moment {
        case .on, .old: break
        case .off:
            try end(&s, view: "off", launch: .init(phase: "ended"), extras: .down)
            s.desired = "stopped"
            s.intentCounter = 5
        case .starting:
            try end(&s, view: "starting", launch: .init(phase: "starting"), extras: .down)
        case .crash:
            try end(&s, view: "starting", launch: .init(phase: "ended", crashes: 1), extras: .running)
        case .turningOff:
            s.pending = .init(id: "stop", kind: "stop", phase: "handover", targetOwned: true)
            s.view = "turning_off"
            s.desired = "stopped"
        case .waitsForRestart:
            s.pending = .init(id: "restart", kind: "restart", phase: "handover", whenIdle: true, decision: "busy", targetOwned: true)
            s.view = "waiting_idle"
            wait(&s)
        case .waitsForUpdate, .readyForUpdate:
            s.owner?.updates?.explicitlyIdle = nil
            s.owner?.updates?.active = OwnerUpdates.Intent.parse([
                "id": "update", "waiting_for": "free", "steps": [["kind": "cli", "state": moment == .readyForUpdate ? "accepted" : "waiting"]]
            ] as Object)
            XCTAssertNotNil(s.owner?.updates?.active)
            wait(&s)
        case .terminal:
            s.ownerIsOwnChild = false
            s.ownerParentedHere = false
            s.view = "another_owner"
            if several { s.extras = .init(state: .unavailable, ownedSupervisor: false, rows: [], revision: nil) }
        case .moving:
            s.extras = .init(state: .leaving, ownedSupervisor: false, rows: [], revision: nil)
        case .cannotCheck:
            s.extras = .init(state: .unavailable, ownedSupervisor: false, rows: [], revision: nil)
        case .notAllOff:
            try end(&s, view: "needs_attention", launch: .init(phase: "ended"), extras: .incomplete)
            s.viewDetail = "extras"
            s.desired = "stopped"
            s.intentCounter = 5
        }
        return s
    }

    private func extras(_ state: Snapshot.Extras.State) -> Snapshot.Extras {
        let on = state == .running
        return .init(state: state, ownedSupervisor: on, rows: mates.indices.dropFirst().map {
            var row = Snapshot.Extras.Row(profile: id($0), generation: generation($0), enabled: true,
                                          state: on || mates[$0].runner == "elsewhere" ? mates[$0].runner : "stopped",
                                          canRetry: on && mates[$0].runner == "parked")
            // Without it the window can't reach the assistant, and its AI is grey.
            if row.state == "running" {
                row.workerDigest = Snapshot.Extras.Row.digest(profile: row.profile, generation: row.generation,
                                                              instance: String(repeating: "\($0)", count: 32), fingerprint: Self.hash)
            }
            return row
        }, revision: on ? Self.instance : nil)
    }

    /// The starter checks nothing about the others. The first one tells what they do, unless `told` is false.
    private func wait(_ s: inout Snapshot) {
        guard several else { return }
        s.waitingActivity = told ? s.displayActivity : nil
        s.displayActivity = nil
        s.extras = s.extras.map { .init(state: $0.state, ownedSupervisor: $0.ownedSupervisor, rows: $0.rows, revision: nil) }
    }

    /// No first assistant answers.
    private func end(_ s: inout Snapshot, view: String, launch: Snapshot.Launch, extras state: Snapshot.Extras.State) throws {
        s.owner = nil
        s.ownerIsOwnChild = false
        s.ownerParentedHere = false
        s.leaseHeld = false
        s.view = view
        s.launch = launch
        s.displayActivity = nil
        let stored: Object = ["ok": true, "host_api": 1, "version": "1.0", "data_root": Self.root, "provider_configured": true,
                              "name_configured": true, "telegram_configured": true, "phones_paired": 1, "phone_switch_saved": true,
                              "keep_awake": true, "assistants": runner(supervisor: false), "display": display]
        s.stored = try XCTUnwrap(Discovered.decode(try JSONSerialization.data(withJSONObject: stored)))
        s.storedAt = Date(timeIntervalSince1970: 999)
        if several { s.extras = extras(state) }
    }

    private func runner(supervisor: Bool) -> Object {
        var facts: Object = ["runner_api": 1, "registry": several, "has_extras": several, "supervisor": supervisor]
        if several { facts["main_generation"] = generation(0) }
        return facts
    }

    private var display: Object {
        ["assistant_name": mates[0].name, "provider": "OpenRouter", "model": mates[0].ai, "telegram_bot": "@anna_bot",
         "phones": ["iPhone di Anna"], "character": mates[0].character]
    }

    private func owner(kind: String, runner known: Bool, supervisor: Bool) throws -> OwnerStatus {
        let updates: Object = ["schema": 1, "managed": true, "generation": 4, "host_report_at": 999,
                               "executable": Self.executable, "active": NSNull(),
                               "cli": ["check": "ok", "checked_at": 990, "latest": NSNull(), "eligible": false] as Object]
        let status: Object = [
            "instance_id": Self.instance, "pid": 88, "start_time": 50, "image": 3, "host_api": 1, "version": "1.0",
            "owner": ["kind": kind, "tty": kind != "host"] as Object, "task": ["active": busy],
            "activity": ["state": busy ? "working" : "idle", "since": 90,
                         "turns_started": 9, "turns_finished": busy ? 8 : 9] as Object,
            "intent_counter": 4, "data_root": Self.root, "mode": "full", "admission": "open",
            "capabilities": ["unified_updates"], "updates": updates,
            "channels": ["telegram": true, "phones_paired": 1, "phone_switch_saved": true, "phone_switch_running": true] as Object,
            "keep_awake": ["wanted": true, "held": true, "confirmed": "yes"] as Object,
            "assistants": known ? runner(supervisor: supervisor) : ["registry": false, "supervisor": false],
            "display": display
        ]
        return try XCTUnwrap(OwnerStatus.decode(status))
    }

    // MARK: what Briglia says

    /// The list of the assistants, as the window reads it.
    @MainActor
    func publish(_ model: AppModel) throws {
        let owner = try XCTUnwrap(model.reserveWindowDisplay())
        let adoption = try XCTUnwrap(model.snapshot?.adoption)
        XCTAssertTrue(owner.bindDisplayOnly(adoptedExecutable: adoption.executable, expectedCDHash: Self.hash,
                                            installationID: generation(0), computer: Self.computer))
        let members = mates.indices.map { i in
            ["character": mates[i].character, "generation": generation(i), "id": id(i), "effort": "high",
             "name_b64": Data(mates[i].name.utf8).base64EncodedString(), "ai_b64": Data(mates[i].ai.utf8).base64EncodedString()]
        }
        let line = try json(["members": members, "ok": true, "responder_cdhash": Self.hash, "revision": 41, "schema": 1])
        let finish = try XCTUnwrap(owner.nextDisplayRead())
        XCTAssertTrue(finish(.init(executable: adoption.executable, processCDHash: Self.hash, profileID: "default",
                                   arguments: AssistantDisplayRoster.arguments, input: nil, status: 0, output: line + [10]),
                             .init(adoption: adoption, installationID: generation(0), installedCDHash: Self.hash)))
    }

    private func json(_ object: Object) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private func directory() throws -> Data {
        let entries = mates.indices.map { i in
            var row = ["id": id(i), "generation": generation(i), "character": mates[i].character, "name": mates[i].name, "state": "free"]
            if i == 0 { row["key"] = Self.key }
            return row
        }
        var body: Object = ["v": 1, "complete": true, "key": Self.key, "revision": 41, "name": Self.computer,
                            "can_create": mates.count < 8, "entries": entries]
        if mates.count == 8 { body["reason"] = "full" }
        return try json(body)
    }

    private func picker() throws -> Data {
        func model(_ id: String, _ label: String, host: Bool = false) -> Object {
            var row: Object = ["id": id, "label": label, "efforts": ["low", "medium", "high"], "default_effort": "high"]
            if host { row["host"] = "automatic" }
            return row
        }
        let router: Object = ["id": "openrouter", "label": "OpenRouter", "model": "deepseek/v4.1-flash", "effort": "high",
                              "models": [model("deepseek/v4.1-flash", "DeepSeek V4.1 Flash", host: true)]]
        let chatgpt: Object = ["id": "chatgpt", "label": "ChatGPT", "model": "gpt-6.2-astra", "effort": "high",
                               "models": [model("gpt-6.2-astra", "GPT-6.2 Astra"), model("gpt-6.2-sol", "GPT-6.2 Sol")]]
        return try json(["v": 2, "computer": Self.key, "basis": String(repeating: "c", count: 64), "providers": [router, chatgpt],
                         "target": ["id": "default", "generation": generation(0), "key": Self.key], "active": "openrouter"])
    }

    func reply(_ request: Object, active: @Sendable () -> Bool) -> Object? {
        guard active(), let type = request["type"] as? String, let ref = request["ref"] as? String else { return nil }
        var code = answers[type] ?? "applied"
        if code == "hold" {
            _ = release.wait(timeout: .now() + 10)
            code = "lost"
        }
        if code == "lost" { return nil }
        if code.hasPrefix("error:") {
            return ["type": type + "_result", "ref": ref, "ok": false, "error": String(code.dropFirst(6))]
        }
        var reply: Object = ["type": type + "_result", "ref": ref, "ok": true]
        do {
            switch type {
            case "assistant_create_prepare":
                reply["directory"] = try directory().base64EncodedString()
                reply["picker"] = try picker().base64EncodedString()
            case "assistant_delete_prepare":
                reply["directory"] = try directory().base64EncodedString()
            case "assistant_picker_read":
                reply["result"] = try picker().base64EncodedString()
            default:
                let bytes = (request["operation"] as? String).flatMap { Data(base64Encoded: $0) }
                guard let operation = bytes.flatMap({ JSONValue.object($0) }), let id = operation["op_id"] as? String else { return nil }
                let created: Object = ["id": "new", "generation": generation(9)]
                let action = String(type.dropFirst("assistant_".count))
                var result: Object = ["v": 1, "action": action, "op_id": id, "computer": Self.key, "code": code,
                                      "target": action == "create" && code == "applied" ? created : operation["target"] ?? NSNull()]
                if action == "create", code != "applied" { result["target"] = ["id": "default", "generation": generation(0), "key": Self.key] }
                if code == "applied" { result["revision"] = 42 }
                reply["result"] = try json(result).base64EncodedString()
            }
        } catch { return nil }
        return reply
    }
}

/// Pictures of everything that several assistants brought or changed, for a person to look at. Fixed values only: no
/// Briglia runs, nothing is signed in and no window comes on the screen. Only with a folder in BRIGLIA_SHOTS.
/// The characters stand still: nothing plays in a window that is not on the screen.
@MainActor
final class SeveralAssistantsPictures: XCTestCase {
    private typealias Mate = Team.Mate
    private static let looks: [(Lang, Bool)] = [(.en, false), (.en, true), (.it, false), (.it, true)]

    private let bree = Mate(name: "Bree", character: "bree")
    private let work = Mate(name: "Lavoro", character: "ginger", ai: "GPT-6.2 Astra")
    private lazy var two = [bree, work]
    private lazy var eight = [bree, work, Mate(name: "Tofu", character: "tofu"), Mate(name: "Domino", character: "domino"),
                              Mate(name: "Casa, spesa e vacanze di famiglia", character: "rigatoni", ai: "OpenRouter · DeepSeek V4.1 Flash"),
                              Mate(name: "Hugo", character: "hugo"), Mate(name: "Mango", character: "mango"),
                              Mate(name: "Verdi", character: "verdi")]

    // MARK: drawing

    private func root() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["BRIGLIA_SHOTS"] else { throw XCTSkip("Only with a folder in BRIGLIA_SHOTS.") }
        _ = NSApplication.shared
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func save(_ png: Data, _ name: String, _ lang: Lang, dark: Bool) throws {
        let folder = try root().appendingPathComponent(lang.rawValue).appendingPathComponent(dark ? "dark" : "light")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(to: folder.appendingPathComponent(name + ".png"))
    }

    /// As `Screenshots.render`, with the characters: their player draws only on a screen.
    private func picture<V: View>(_ view: V, dark: Bool) throws -> Data {
        let hosting = NSHostingView(rootView: view)
        hosting.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = hosting.appearance
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(ChatTestListener.pause(0.05)))
        func players(_ view: NSView) -> [PlaybackView] { (view as? PlaybackView).map { [$0] } ?? view.subviews.flatMap(players) }
        for player in players(hosting) {
            let still = try XCTUnwrap(player.layer?.contents, "A character without a picture")
            let shown = NSImageView(frame: player.bounds)
            shown.image = NSImage(cgImage: still as! CGImage, size: player.bounds.size)
            shown.imageScaling = .scaleAxesIndependently
            player.addSubview(shown)
        }
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    /// A page over the window: no window buttons.
    private func page<V: View>(_ view: V, width: CGFloat, height: CGFloat, dark: Bool) -> some View {
        view.frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(28)
            .background(Theme.dynamic(0xD9D2C7, 0x1B1918))
            .environment(\.colorScheme, dark ? .dark : .light)
    }

    // MARK: the model behind a window

    private func model(_ team: Team, _ lang: Lang, _ moment: Team.Moment = .on) throws -> AppModel {
        let model = AppModel(localCreationReply: { team.reply($0, active: $1) }, now: { Driver.monotonicSeconds() },
                             send: { request, reply in if request == .probeAccess { reply(nil) } })
        model.background = .enabled
        model.onboarding.termsAccepted = Onboarding.termsVersion
        model.onboarding.warningAccepted = Onboarding.warningVersion
        model.onboarding.setupCompleted = true
        model.lang = lang
        model.snapshot = try team.snapshot(team.several ? .on : moment)
        model.mainWindow(visible: true)
        if team.several {
            try team.publish(model)
            if moment != .on { model.snapshot = try team.snapshot(moment, pass: 2) }
            // The starter names no others then, so the window reads the list again.
            if [.moving, .cannotCheck].contains(moment) { try team.publish(model) }
        }
        return model
    }

    private func window(_ model: AppModel, _ face: MainFace? = nil) -> MainWindowView {
        MainWindowView(face: face ?? model.face, lang: model.lang, question: model.question, model: model,
                       assistants: model.assistantGridInput)
    }

    /// The main window. A reading counts for 2.5 seconds, so a picture that took longer is drawn again.
    private func draw(_ name: String, _ team: Team, _ moment: Team.Moment = .on, update: Bool = false,
                      then: (AppModel) throws -> Void = { _ in }) throws {
        for (lang, dark) in Self.looks {
            for attempt in 1...5 {
                let start = Driver.monotonicSeconds()
                let model = try model(team, lang, moment)
                try then(model)
                var face = model.face
                if update {
                    face.update = UnifiedUpdate(selection: UpdateSelection(snapshot: model.snapshot, enabled: false, offerID: "1.0.2"),
                                                digest: String(repeating: "d", count: 64), installing: false, now: 1000).row(model.l)
                }
                let view = window(model, face)
                var size = view.grid?.snapshot.preferredSize ?? NSHostingView(rootView: view).fittingSize
                if let tiles = view.tiles {
                    let notices = tiles.notices(now: Driver.monotonicSeconds()).frame(width: size.width - 48)
                    size.height += tiles.input.snapshot.missingHeight(notices: NSHostingView(rootView: notices).fittingSize.height, in: size)
                }
                let png = try picture(Screenshots.framed(AnyView(view), size: size, dark: dark), dark: dark)
                if Driver.monotonicSeconds() - start > 2.3 {
                    XCTAssertLessThan(attempt, 5, "\(name) never fitted into one reading")
                    continue
                }
                try save(png, name, lang, dark: dark)
                break
            }
        }
    }

    // MARK: the pictures

    func testMainWindow() throws {
        _ = try root()
        try draw("10-one-on", Team([bree]))
        try draw("11-one-off", Team([bree]), .off)
        try draw("12-one-working", Team([bree], busy: true))
        try draw("13-one-banner-and-update", Team([bree], permissions: "less"), update: true)
        try draw("14-one-before-the-restart", Team([bree], busy: true), .waitsForRestart)
        try draw("14b-one-before-the-update", Team([bree], busy: true), .waitsForUpdate)
        try draw("15-one-starting", Team([bree]), .starting)
        try draw("16-one-crash", Team([bree]), .crash)
        try draw("17-one-in-terminal", Team([bree]), .terminal)
        try draw("18-one-older-briglia", Team([bree]), .old)
        try draw("19-one-update-first", Team([bree]), .old) { model in
            try XCTUnwrap(model.newAssistantMenuAction)({})
            XCTAssertNotNil(model.question)
        }
        try draw("20-two-on", Team(two))
        try draw("21-two-off", Team(two), .off)
        try draw("22-two-working", Team([bree, with(work, "working")], busy: true))
        try draw("23-two-banner-and-update", Team(two, permissions: "less"), update: true)
        try draw("24-two-before-the-restart", Team([bree, with(work, "working")], busy: true), .waitsForRestart)
        try draw("24b-two-before-the-restart-not-told", Team([bree, with(work, "working")], busy: true, told: false), .waitsForRestart)
        try draw("24c-two-before-the-update", Team([bree, with(work, "working")], busy: true), .waitsForUpdate)
        try draw("24d-two-before-the-update-only-the-first", Team(two, busy: true), .waitsForUpdate)
        try draw("24e-two-before-the-update-not-told", Team([bree, with(work, "working")], told: false), .waitsForUpdate)
        try draw("24f-two-update-ready-and-waiting", Team([bree, with(work, "working")], told: false), .readyForUpdate)
        try draw("25-two-starting", Team(two), .starting)
        try draw("26-two-turning-off", Team(two), .turningOff)
        try draw("27-two-crash", Team(two), .crash)
        try draw("28-two-one-starts", Team([bree, with(work, "unknown", "starting")]))
        try draw("29-two-did-not-start", Team([bree, with(work, "failed", "parked")]))
        try draw("30-two-one-in-terminal", Team([bree, with(work, "unknown", "elsewhere")]))
        try draw("31-two-off-one-in-terminal", Team([bree, with(work, "unknown", "elsewhere")]), .off)
        try draw("32-two-first-in-terminal", Team(two), .terminal)
        try draw("33-two-moving-from-terminal", Team(two, busy: true), .moving)
        try draw("34-two-cannot-check", Team(two), .cannotCheck)
        try draw("35-two-not-all-off", Team(two), .notAllOff)
        try draw("36-two-one-turned-off", Team([bree, with(work, "off", "stopped")]))
        try draw("37-two-not-reachable", Team([bree, with(work, "unknown")]))
        try draw("40-eight-on", Team(eight))
        try draw("41-eight-mixed", Team([bree, with(work, "working"), with(eight[2], "failed", "parked"), eight[3],
                                         with(eight[4], "working"), with(eight[5], "unknown", "elsewhere"),
                                         with(eight[6], "unknown", "starting"), with(eight[7], "off", "stopped")], busy: true))
        try draw("42-eight-off", Team(eight), .off)
        try draw("43-eight-banner-and-update", Team(eight, permissions: "less"), update: true)
        try draw("44-three", Team(Array(eight.prefix(3))))
    }

    private func with(_ mate: Mate, _ level: String, _ runner: String = "running") -> Mate {
        var mate = mate
        mate.level = level
        mate.runner = runner
        return mate
    }

    func testQuestions() throws {
        _ = try root()
        func off(_ model: AppModel) throws {
            model.perform(model.face.press)
            XCTAssertNotNil(model.question)
        }
        func leave(_ model: AppModel) throws {
            model.settings(.stopUsingApp)
            XCTAssertNotNil(model.question)
        }
        try draw("50-off-one-works", Team([bree], busy: true), then: off)
        try draw("51-off-two-one-works", Team([bree, with(work, "working")]), then: off)
        try draw("52-off-two-both-work", Team([bree, with(work, "working")], busy: true), then: off)
        try draw("53-off-two-not-known", Team([bree, with(work, "unknown")]), then: off)
        try draw("54-off-eight-one-works", Team([bree, with(work, "working")] + eight.dropFirst(2)), then: off)
        try draw("55-leave-one", Team([bree]), then: leave)
        try draw("56-leave-two", Team(two), then: leave)
        // While the app is being left, the window shows no list.
        var goesOn = LeaveFace(phase: .done, others: true)
        goesOn.open = [work.name]
        var notKnown = goesOn
        notKnown.open = ["?"]
        let steps: [(String, Team, Team.Moment, LeaveFace)] = [
            ("57-leaving-one", Team([bree]), .turningOff, LeaveFace(phase: .stopping)),
            ("58-leaving-two", Team(two), .turningOff, LeaveFace(phase: .stopping, others: true)),
            ("59-leaving-two-not-off", Team(two), .on, LeaveFace(phase: .stopping, stuck: true, others: true)),
            ("60-leaving-two-checking", Team(two), .off, LeaveFace(phase: .verifying, others: true)),
            ("61-left-two", Team(two), .off, LeaveFace(phase: .done, others: true)),
            ("62-left-one-still-in-terminal", Team(two), .off, goesOn),
            ("63-left-not-known", Team(two), .off, notKnown)
        ]
        for (name, team, moment, leave) in steps {
            for (lang, dark) in Self.looks {
                let input = WindowInput(snapshot: try team.snapshot(moment), leave: leave)
                let face = WindowModel.face(input, lang: lang)
                let done = leave.phase == .done ? Questions.leaveDone(L(lang, name: bree.name), path: "/Users/anna/.local/bin/briglia", others: leave.others, open: leave.open) : nil
                let view = MainWindowView(face: face, lang: lang, question: done)
                let size = NSHostingView(rootView: view).fittingSize
                try save(picture(Screenshots.framed(AnyView(view), size: size, dark: dark), dark: dark), name, lang, dark: dark)
            }
        }
    }

    func testNewAssistant() async throws {
        _ = try root()
        /// `mate`: how the list behind the page shows the new one.
        func form(_ name: String, _ team: Team, mate: Mate? = nil,
                  then: (AssistantCreationPanel) async throws -> Void = { _ in }) async throws {
            for (lang, dark) in Self.looks {
                let model = try model(team, lang)
                try XCTUnwrap(model.newAssistantMenuAction)({})
                await model.localEntry?.preparation?.value
                let panel = try XCTUnwrap(model.localEntry?.panel, name)
                try await then(panel)
                var state: AssistantGridSnapshot.State?
                if let mate { state = try XCTUnwrap(window(self.model(Team([bree, mate]), lang)).listed(mate.name)) }
                try save(picture(page(AssistantCreationSheet(panel: panel, lang: lang, state: state, again: {}), width: 460,
                                      height: AssistantCreationSheet.height, dark: dark), dark: dark),
                         name, lang, dark: dark)
                team.release.signal()
            }
        }
        func create(_ panel: AssistantCreationPanel) async throws {
            panel.draft.rename(work.name)
            await (try XCTUnwrap(panel.create(from: panel.draft.display))).value
        }
        try await form("70-new", Team([bree]))
        try await form("71-new-name-taken", Team(two)) { $0.draft.rename("lavoro") }
        try await form("72-new-other-ai", Team([bree])) { panel in
            panel.draft.pick(.tofu)
            panel.draft.chooseDifferent(from: panel.draft.display)
        }
        try await form("73-new-eighth", Team(Array(eight.prefix(7))))
        try await form("74-new-creating", Team([bree], answers: ["assistant_create": "hold"])) { panel in
            XCTAssertNotNil(panel.create(from: panel.draft.display))
            for _ in 0..<3000 where panel.phase != .submitting { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(panel.phase, .submitting)
        }
        try await form("75-new-created", Team([bree]), mate: work, then: create)
        try await form("75b-new-created-starting", Team([bree]), then: create)
        try await form("75c-new-created-did-not-start", Team([bree]), mate: with(work, "failed", "parked"), then: create)
        try await form("76-new-busy", Team([bree], answers: ["assistant_create": "error:busy"]), then: create)
        try await form("77-new-not-confirmed", Team([bree], answers: ["assistant_create": "lost"]), then: create)
    }

    func testAssistantSettings() async throws {
        _ = try root()
        typealias Finish = @MainActor @Sendable (Bool) -> Void
        func form(_ name: String, _ team: Team, _ index: Int = 1,
                  then: (AssistantLocalDeletion, L, @escaping () -> Finish?) async throws -> Void = { _, _, _ in }) async throws {
            for (lang, dark) in Self.looks {
                let model = try model(team, lang)
                var answer: Finish?
                model.localEntry?.testingAuthentication = { _, finish in answer = finish; return {} }
                let view = window(model)
                try XCTUnwrap(team.several ? view.tiles?.localSettings[index] : view.assistantSettings, name)()
                let panel = try XCTUnwrap(model.localEntry?.deletion, name)
                await panel.work?.value
                try await then(panel, model.l, { answer })
                try save(picture(page(AssistantLocalDeletionSheet(panel: panel, lang: lang), width: 460, height: 530, dark: dark), dark: dark),
                         name, lang, dark: dark)
                team.release.signal()
            }
        }
        func delete(_ panel: AssistantLocalDeletion, _ l: L, _ answer: () -> Finish?) async throws {
            panel.requestAuthentication(l)
            try XCTUnwrap(answer())(true)
            panel.confirm()
            await panel.work?.value
        }
        try await form("80-settings-of-the-only-one", Team([bree]), 0)
        try await form("81-settings-of-the-first", Team(two), 0)
        try await form("82-settings-of-another", Team(two))
        try await form("83-settings-of-one-of-eight", Team(eight), 4)
        try await form("84-settings-name-taken", Team(two)) { panel, _, _ in panel.name = "bree" }
        try await form("85-settings-saved", Team(two)) { panel, _, _ in
            panel.name = "Ufficio"
            panel.save()
            await panel.work?.value
        }
        try await form("86-delete-touch-id", Team(two)) { panel, l, _ in panel.requestAuthentication(l) }
        try await form("87-delete-confirm", Team(two)) { panel, l, answer in
            panel.requestAuthentication(l)
            try XCTUnwrap(answer())(true)
        }
        try await form("88-delete-confirm-long-name", Team(eight), 4) { panel, l, answer in
            panel.requestAuthentication(l)
            try XCTUnwrap(answer())(true)
        }
        try await form("89-delete-refused", Team(two)) { panel, l, answer in
            panel.requestAuthentication(l)
            try XCTUnwrap(answer())(false)
        }
        try await form("90-deleted", Team(two), then: delete)
        try await form("91-delete-did-not-stop", Team(two, answers: ["assistant_delete": "stop_failed"]), then: delete)
        try await form("92-delete-not-confirmed", Team(two, answers: ["assistant_delete": "lost"]), then: delete)
        try await form("92b-delete-list-changed", Team(two, answers: ["assistant_delete": "stale"]), then: delete)
    }

    func testAISettings() async throws {
        _ = try root()
        for (lang, dark) in Self.looks {
            let model = try model(Team(two), lang)
            try XCTUnwrap(window(model).tiles?.providerAction(at: 0))()
            let picker = try XCTUnwrap(model.localEntry?.picker)
            await picker.work?.value
            await picker.initialRead?.value
            let size = RoutePanelView.size
            try save(picture(page(AssistantLocalPicker.Sheet(owner: picker), width: size.width, height: size.height, dark: dark), dark: dark),
                     "95-ai", lang, dark: dark)
        }
    }

    func testSetupAndAccounts() throws {
        _ = try root()
        var shots = Screenshots.all.filter { ["setup-03s-assistant", "setup-03t-assistant-chosen"].contains($0.name) }
        XCTAssertEqual(shots.count, 2)
        shots.append(Screenshots.setup("03u-assistant-without-name", .assistant(.init(character: .hugo, name: "")), step: 3))
        shots.append(Screenshots.setup("03v-assistant-saving", .assistant(.init(character: .hugo, status: "saving")), step: 3))
        func account(_ names: [String], switches: Bool) throws -> ChatGPTAccount {
            try XCTUnwrap(ChatGPTAccount(["ok": true, "siwc_account_v1": true, "chatgpt_account": "anna@example.test",
                                          "chatgpt_switch_required": switches, "chatgpt_shared_with": names,
                                          "chatgpt_switch_confirmation": switches ? String(repeating: "e", count: 64) as Any : NSNull()]))
        }
        for (name, names, asking) in [("account-one", ["Bree"], false), ("account-two", ["Bree", "Lavoro"], false),
                                      ("account-switch-two", ["Bree", "Lavoro"], true),
                                      ("account-switch-eight", eight.map(\.name), true)] {
            let shown = try account(names, switches: names.count > 1)
            var sheet = ProviderSheet(page: .chatgpt)
            if asking {
                XCTAssertNil(sheet.signIn.select(.differentAccount(shown), current: shown))
                XCTAssertNotNil(sheet.signIn.proposal)
            }
            var state = Screenshots.providersShot(sheet)
            state.providers.status?.chatgptAccount = shown
            shots.append(Screenshots.settings(name, state))
        }
        for shot in shots {
            for (lang, dark) in Self.looks {
                try save(picture(Screenshots.framed(shot.view(lang), size: shot.size, dark: dark), dark: dark), shot.name, lang, dark: dark)
            }
        }
    }
}
#endif
