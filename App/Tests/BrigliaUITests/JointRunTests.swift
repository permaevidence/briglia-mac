#if DEBUG
import Foundation
import XCTest
@testable import BrigliaUI
@testable import HostKit

/// The Mac's half of a joint run: the app's own engine with a real Briglia in a home made for this one run. It turns
/// Briglia on, makes the assistants the run asks for, hands over a pairing code, and once the iPhone has finished it
/// compares the list and turns everything off. Without such a home it is skipped, so it never reaches a real Briglia.
/// In some runs Briglia ran in a Terminal before and the iPhone is connected already. In one the user stops using the app,
/// and the test ends there. In two, 0.2.86 had started the other assistants before the update.
@MainActor
final class JointRunTests: XCTestCase {
    private struct Stop: Error { let text: String }

    private struct Lab {
        let home: String, image: String, exchange: URL
        /// "First bree": the name and the character.
        let made: [String], after: [String]
        /// How many of them run at the end. One that the user turned off is still in the list.
        let running: Int
        /// What the app finds: "" (nothing was ever started), "off" (assistants, but nothing runs any more), "terminal" (they
        /// run without the app), "beside" (the same, and it stays like that) or "restarted" (the app was used before, and the
        /// Mac has restarted).
        let finds: String
        /// The window's chat is open during the whole run.
        let chats: Bool
        /// Seconds the iPhone's part may take. The script gives up earlier and says so.
        let limit: Double
        let environment: [String: String]
        var data: String { home + "/.local/share/briglia" }
        var support: URL { URL(fileURLWithPath: home + "/Support") }
        /// In some runs the user keeps these folders elsewhere, with a link in the old place.
        var linked: Bool {
            [home + "/.local/share", data].contains { (try? FileManager.default.destinationOfSymbolicLink(atPath: $0)) != nil }
        }

        init() throws {
            let all = ProcessInfo.processInfo.environment
            guard let home = all["HOME"], let image = all["JOINT_IMAGE"], let exchange = all["JOINT_EXCHANGE"],
                  home.range(of: "^/Users/Shared/bp-[A-F0-9]{8}-[A-F0-9]{3}/home$", options: .regularExpression) != nil,
                  all["CFFIXED_USER_HOME"] == home,
                  image.hasPrefix(home + "/"), exchange.hasPrefix(home + "/"),
                  FileManager.default.homeDirectoryForCurrentUser.path == home else {
                throw XCTSkip("Only in a joint run with an iPhone.")
            }
            self.home = home
            self.image = image
            self.exchange = URL(fileURLWithPath: exchange)
            func list(_ key: String) -> [String] { (all[key] ?? "").split(separator: ",").map(String.init) }
            made = list("JOINT_CREATE")
            after = list("JOINT_AFTER")
            running = all["JOINT_RUNNING"].flatMap(Int.init) ?? after.count
            finds = all["JOINT_FINDS"] ?? ""
            chats = all["JOINT_CHAT"] == "1"
            limit = all["JOINT_LIMIT"].flatMap(Double.init) ?? 330
            environment = all.filter { $0.key.hasPrefix("BRIGLIA_") || $0.key.hasPrefix("XDG_") || $0.key == "CFFIXED_USER_HOME" }
        }

        /// The CLI's commands as the window runs them, with this lab's folders.
        var cli: [String: String] {
            environment.merging(["HOME": home, "TMPDIR": home + "/tmp/", "USER": NSUserName(), "LOGNAME": NSUserName(), "LANG": "en_US.UTF-8",
                                 "PATH": "/usr/bin:/bin", "BRIGLIA_HOST": Flavor.hostContract]) { _, new in new }
        }
        /// How the window reads its list.
        var reader: AssistantDisplayCapture.Capture {
            let environment = cli
            return { call, admit in
                Spawn.captureChecked(executable: call.executable, arguments: call.arguments, environment: environment, input: call.input,
                                     limit: call.limit, maxBytes: call.maxBytes) { admit(Spawn.cdhash(of: $0, runningFile: call.executable)) }
            }
        }

        func driver() throws -> Driver {
            let starter = try XCTUnwrap(Proc.executable(of: getpid()))
            var config = DriverConfig.standard(starterExecutable: Driver.resolved(starter))
            config.paths = HostPaths(support: support)
            config.home = URL(fileURLWithPath: home)
            config.places = [image]
            // The app that people have insists on no folder. A test build does, and never on one behind a link.
            config.expectedDataRoot = linked ? nil : data
            config.standardFolders = false
            config.readsShell = false
            config.exitStarter = {}
            config.extraEnvironment = environment
            return Driver(config: config)
        }
    }

    /// Which Briglia the window reads its list from. The app itself reads that from the user's own folders.
    private struct ListReader: AssistantDisplayRead.Origin {
        let executable: String, dataRoot: String, installedCDHash: String

        init?(_ driver: Driver) {
            guard let adoption = driver.snapshot().adoption,
                  let hash = UpdateIdentity.cdhash(URL(fileURLWithPath: adoption.executable)) else { return nil }
            executable = adoption.executable
            dataRoot = adoption.dataRoot
            installedCDHash = hash
        }

        func matches(_ facts: Snapshot.AdoptionFacts?) -> Bool { facts?.executable == executable && facts?.dataRoot == dataRoot }
        func revalidate() -> Bool { UpdateIdentity.cdhash(URL(fileURLWithPath: executable)) == installedCDHash }
    }

    /// The user stopped using the app: this test has nothing more to do.
    private var left = false
    /// New assistant pages that didn't end as they should. The run goes on, so the log says it of every page.
    private var pages: [String] = []

    func testJointRun() async throws {
        let lab = try Lab()
        let driver = try lab.driver()
        // As the open window does all the time: without it the engine looks less often.
        let window = Task {
            while !Task.isCancelled {
                driver.noteAppContact()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        let ages = Task { await self.watchAges(driver) }
        defer {
            window.cancel()
            ages.cancel()
        }
        var troubles: [String] = []
        do {
            if lab.finds == "restarted" { driver.start() } else { try await takeOver(driver, lab) }
            switch lab.finds {
            case "beside":
                break
            case "restarted":
                try await afterRestart(driver, lab)
            case "terminal":
                try await move(driver, lab)
            case "off":
                try await turnOn(driver, count: lab.running)
            default:
                try await turnOn(driver, count: 1)
                if lab.chats { try await chatAlone(driver, lab) }
                for assistant in lab.made { try await create(assistant, driver, lab) }
                if lab.chats { try await chatWithSeveral(driver, lab) }
                try await publishCode(driver, lab)
            }
            try await waitForPhone(driver, lab)
            if lab.chats { try await chatAfterThePhone(driver, lab) }
            if !left {
                try await wait("the Mac's list showing " + lab.after.joined(separator: ", "), 60, driver) {
                    await self.list(driver).sorted() == lab.after.sorted() && self.running(driver) == lab.running
                }
                try await compareAI(driver, lab)
            }
        } catch {
            troubles.append((error as? Stop)?.text ?? "The test itself: \(error)")
        }
        closeChat()
        do {
            if !left { try await turnOff(driver) }
        } catch {
            troubles.append((error as? Stop)?.text ?? "The test itself: \(error)")
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            driver.queue.async {
                driver.shutDown(wait: 20)
                done.resume()
            }
        }
        ages.cancel()
        let seen = await ages.value
        note(seen.words)
        if seen.silences > 0 { troubles.append("The tiles would have said \"Not reachable\" \(seen.silences) times") }
        for trouble in troubles + pages { XCTFail(trouble) }
    }

    /// How long the window's gears are off while several assistants run, only because the status is too old. It looks as the
    /// window does: a new status each second, and at its age at any moment. The log says it. `silences`: how often it was so
    /// old that the tiles would say "Not reachable", though nothing was wrong. Only the signed app shows these words itself.
    private func watchAges(_ driver: Driver) async -> (words: String, silences: Int) {
        struct Ages {
            var total = 0.0, gaps: [Double] = [], open = false, silences = 0, silent = false
            mutating func add(_ step: Double, age: Double) {
                let old = age > BreeObservation.maxAge
                total += step
                if old, open { gaps[gaps.count - 1] += step } else if old { gaps.append(step) }
                open = old
                if age > BreeObservation.shownAge, !silent { silences += 1 }
                silent = age > BreeObservation.shownAge
            }
            mutating func pause() { (open, silent) = (false, false) }
            var words: String {
                String(format: "too old for %.1f of %.1f seconds, %d times, at most %.1f seconds",
                       gaps.reduce(0, +), total, gaps.count, gaps.max() ?? 0)
            }
        }
        var answer = CheckedAnswer(), shown = Snapshot?.none
        var asked = 0.0, last = Driver.monotonicSeconds()
        var several = Ages(), emptied = Ages()
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
            let now = Driver.monotonicSeconds()
            if now - asked >= 1 {
                shown = driver.snapshot()
                answer.take(shown)
                asked = now
            }
            let step = now - last
            last = now
            guard let s = answer.held ?? shown, let time = s.ownerObservedAt, AssistantCreationHost.Primary(s, now: time) != nil else {
                several.pause()
                emptied.pause()
                continue
            }
            if s.displayActivity(at: time) != nil { several.add(step, age: now - time) } else { several.pause() }
            if s.owner?.runner?.hasExtras == false, s.extras != nil { emptied.add(step, age: now - time) } else { emptied.pause() }
        }
        return ("the gears' status with several running: \(several.words), \(several.silences) times too old for the tiles; "
            + "with First alone after a deletion: \(emptied.words)", several.silences)
    }

    // MARK: steps

    private func takeOver(_ driver: Driver, _ lab: Lab) async throws {
        // Somebody who had stopped using the app opens it again.
        if !lab.finds.isEmpty { _ = app(driver, lab) }
        driver.start()
        let found = await ask(driver, .findBriglia)
        guard found.code == "ok", found.candidates?.count == 1 else { throw Stop(text: "Finding Briglia: \(found.candidates?.count ?? 0) found") }
        for request in [HostRequest.adopt(index: 0, replace: false), .setConsent, .setPermissionsFor("full", adoption: AdoptionDigest.of(lab.image))] {
            let reply = await ask(driver, request)
            guard reply.code == "ok" else { throw Stop(text: "Taking over Briglia: \(reply.code) \(reply.refusal ?? "")") }
        }
    }

    /// Setup's step for a Briglia that runs in a Terminal. What the app knows meanwhile is noted, once for each change.
    private func move(_ driver: Driver, _ lab: Lab) async throws {
        var instance: String?
        try await wait("the app seeing the Briglia in the Terminal", 60, driver) {
            let now = driver.snapshot()
            if !now.ownerIsOwnChild { instance = now.owner?.instanceID }
            return instance != nil
        }
        let reply = await ask(driver, .beginMove(instance: instance ?? "", whenIdle: false))
        guard reply.code == "recorded" else { throw Stop(text: "Moving into the app: \(reply.code) \(reply.refusal ?? "")") }
        var said = ""
        func has(_ file: String) -> Bool { FileManager.default.fileExists(atPath: lab.exchange.appendingPathComponent(file).path) }
        func look() throws {
            let now = words(driver.snapshot())
            if now != said {
                FileHandle.standardError.write(Data("Joint fact: during the move: \(now)\n".utf8))
                said = now
            }
            // The iPhone's test ends early only when it failed.
            if has("done") { throw Stop(text: "The iPhone's part: it failed") }
        }
        try await wait("the move: First running under the app", 120, driver) {
            try look()
            return driver.snapshot().ownerIsOwnChild
        }
        // The others are at work until the iPhone's test lets them finish, so this can't be missed.
        try await wait("the app saying that the others finish in the Terminal", 40, driver) {
            try look()
            return driver.snapshot().extras?.state == .leaving
        }
        guard FileManager.default.createFile(atPath: lab.exchange.appendingPathComponent("fact-first-moved").path, contents: nil) else {
            throw Stop(text: "The test itself: no word for the iPhone")
        }
        // In one scenario Off comes before that.
        try await wait("the move: \(lab.running) running under the app", 300, driver) {
            try look()
            return self.running(driver) == lab.running || has("please-mac-off")
        }
    }

    /// The button On. Afterwards this many assistants run.
    private func turnOn(_ driver: Driver, count: Int) async throws {
        let reply = await ask(driver, .start)
        guard reply.code == "recorded" else { throw Stop(text: "On: \(reply.code) \(reply.refusal ?? "")") }
        try await wait("On: \(count) running", 75 + 20 * Double(count - 1), driver) { self.running(driver) == count }
    }

    /// What was there before New assistant. `deleted`: First alone, and the part that ran the deleted one is still on with
    /// nobody in it. `offAndOn`: the same, but everything was turned off and on in between.
    private enum Before: String {
        case any = "as it is", deleted = "right after the deletion", offAndOn = "after the deletion and Off and On"
    }

    /// New assistant with the window's own button and page. Only the signed app gets the word that lets it say "... is
    /// ready.". Here the page has to be open still, and say that it was created, when the assistant runs and is in the list.
    private func create(_ assistant: String, _ driver: Driver, _ lab: Lab, start: Before = .any) async throws {
        let words = assistant.split(separator: " ").map(String.init)
        guard words.count == 2, let character = AssistantCharacter(rawValue: words[1]) else { throw Stop(text: "The test itself: \(assistant)") }
        let name = words[0]
        if start != .any {
            try await wait("the app knowing that First is alone again", 60, driver) {
                let now = driver.snapshot()
                return now.extras?.rows.isEmpty != false && now.owner?.runner?.hasExtras == false && self.running(driver) == 1
            }
        }
        let before = driver.snapshot(), count = running(driver)
        note("before New assistant for \(name) (\(start.rawValue)): \(self.words(before))")
        guard start != .deleted || (before.extras?.state == .running && before.extras?.ownedSupervisor == true) else {
            throw Stop(text: "The window after the last deletion: the part that runs the others is off, so this run shows nothing")
        }
        let app = window(driver, lab)
        app.opensPagesForTesting()
        app.enableWindowDisplayForTesting(acquire: { ListReader(driver) }, capture: lab.reader)
        app.mainWindow(visible: true)
        defer { app.mainWindow(visible: false) }
        func shown() -> MainWindowView {
            MainWindowView(face: app.face, lang: app.lang, question: app.question, model: app, assistants: app.assistantGridInput)
        }
        // As often as the open window does.
        var polled = Date.distantPast
        func look() {
            guard Date().timeIntervalSince(polled) >= 1 else { return }
            polled = Date()
            app.poll()
        }
        var said: [String: String] = [:]
        func tell(_ what: String, _ now: String) {
            guard said[what] != now else { return }
            said[what] = now
            note("\(what): \(now)")
        }
        // What may have arrived is never sent again.
        var sent: Date?, told = "", ending = ""
        let good = ["\(name) is ready.", "\(name) was created and is starting."]
        try await wait("New assistant in the window for \(name), up to its end", 200, driver) {
            look()
            if let question = app.question {
                self.note("the window asks: \(question.title) \(question.text)")
                if sent != nil { told = question.title }
                app.question = nil
            }
            if sent != nil {
                let s = app.snapshot, list = s?.owner?.runner?.hasExtras.map { $0 ? "others" : "nobody else" } ?? "nothing about others"
                let runner = s?.extras.map { "\($0.state.rawValue)\($0.ownedSupervisor ? "" : ", not proven to be the app's")" } ?? "none"
                tell("Briglia's status", "the list says \(list), runner \(runner), page \(app.localEntry?.panel.map { "\($0.phase)" } ?? "closed")")
            }
            guard let page = app.localEntry?.panel else {
                if sent != nil {
                    ending = told.isEmpty ? "its page closed without a word" : told
                    return true
                }
                // The tiles have the button at their bottom, the window of First alone has its own.
                let window = shown(), tiles = window.tiles
                let offered = tiles != nil || window.offersNewAssistant, press = tiles == nil ? window.newAssistant : tiles?.createAction
                tell("the window", "New assistant \(!offered ? "is missing" : press == nil ? "is there and can't be pressed" : "can be pressed")")
                if offered, app.localEntry?.preparation == nil { press?() }
                return false
            }
            switch page.phase {
            case .editing:
                // Without a fresh status nothing is sent, and the page stays.
                page.draft.pick(character)
                page.draft.rename(name)
                sent = page.create(from: page.draft.display) == nil ? nil : Date()
            case .submitting, .applied, .unconfirmed:
                ending = AssistantCreationSheet(panel: page, lang: app.lang, state: shown().listed(name)).message(page.phase) ?? ""
                tell("the page", ending)
                if page.phase == .unconfirmed { return true }
                if good.contains(ending), self.running(driver) == count + 1, shown().listed(name) != nil,
                   await self.list(driver).contains(assistant), app.localEntry?.panel === page { return true }
                guard let sent, Date().timeIntervalSince(sent) > 120 else { return false }
                ending = "after two minutes still: \(ending)"
                return true
            case .refused(let why) where why == .busy || why == .stale:
                self.note("New assistant in the window: refused (\(why.rawValue)), once more")
                sent = nil
                app.localEntry?.again(page)
            default:
                throw Stop(text: "New assistant in the window: \(page.phase)")
            }
            return false
        }
        note("the end of New assistant (\(start.rawValue)): \(ending)")
        if !good.contains(ending) { pages.append("New assistant for \(name) (\(start.rawValue)): \(ending)") }
        app.localEntry?.panel?.close()
        // It was created, whatever the page said.
        try await wait("\(name) running in the Mac's list, and in the window's", 120, driver) {
            look()
            guard self.running(driver) == count + 1, shown().tiles != nil, shown().listed(name) != nil else { return false }
            return await self.list(driver).contains(assistant)
        }
        guard driver.snapshot().owner?.instanceID == before.owner?.instanceID else {
            throw Stop(text: "New assistant in the window: First was turned off and on in between")
        }
    }

    private func publishCode(_ driver: Driver, _ lab: Lab) async throws {
        let socket = DataRoot(lab.data).socket
        var code: String?
        try await wait("the pairing code", 30, driver) {
            code = await Task.detached { () -> String? in
                guard case .success(let answer) = AppSocket.request(["type": "phone", "action": "pair"], on: socket, expecting: "phone_result",
                                                                    ref: UUID().uuidString, limit: 5) else { return nil }
                return answer["payload"] as? String
            }.value
            return code != nil
        }
        let part = lab.exchange.appendingPathComponent("pairing-code.part")
        try Data((code ?? "").utf8).write(to: part)
        chmod(part.path, 0o600)
        try FileManager.default.moveItem(at: part, to: lab.exchange.appendingPathComponent("pairing-code"))
    }

    private func waitForPhone(_ driver: Driver, _ lab: Lab) async throws {
        let result = lab.exchange.appendingPathComponent("done")
        try await wait("the iPhone's part", lab.limit, driver) {
            let files = try FileManager.default.contentsOfDirectory(atPath: lab.exchange.path).sorted()
            for wish in files where wish.hasPrefix("please-mac-") {
                // What was granted stays granted, also when the app is opened again and this test runs a second time.
                let answer: String = "did-" + wish.dropFirst("please-".count)
                if files.contains(answer) { continue }
                try await self.grant(String(wish.dropFirst("please-mac-".count)), driver, lab)
                guard FileManager.default.createFile(atPath: lab.exchange.appendingPathComponent(answer).path, contents: nil) else {
                    throw Stop(text: "The test itself: no answer for \(wish)")
                }
            }
            return self.left || FileManager.default.fileExists(atPath: result.path)
        }
        if left { return }
        guard try String(contentsOf: result, encoding: .utf8) == "PASS" else { throw Stop(text: "The iPhone's part: it failed") }
    }

    /// What the iPhone's test wants done in the Mac app: "off", "still-off", "on-3" (three run afterwards), "running-3",
    /// "leave", "beside" and "too-early" (see `beside`), "name" or "ai" (of the added assistant), "new" (Home, once the last
    /// added one was deleted), "make-Garden" (the same) and "make-off-Garden" (after Off and On), "more-Garden-domino" (one
    /// more beside the others).
    private func grant(_ wish: String, _ driver: Driver, _ lab: Lab) async throws {
        let count = wish.split(separator: "-").last.flatMap { Int($0) }
        if wish.hasPrefix("off") {
            try await turnOff(driver)
        } else if wish == "still-off" {
            try await staysOff(driver)
        } else if wish == "leave" {
            try await leave(driver, lab)
        } else if wish == "beside" || wish == "too-early" {
            try await beside(driver, lab, pressed: wish == "too-early")
        } else if wish == "name" {
            try await rename(driver, to: "Studio", .tofu)
        } else if wish == "ai" {
            try await chooseAI(driver, model: "deepseek/deepseek-v4.1-flash-1214", effort: "high")
        } else if wish == "new" {
            try await create("Home tofu", driver, lab, start: .deleted)
        } else if wish.hasPrefix("make-"), let name = wish.split(separator: "-").last {
            try await create("\(name) tofu", driver, lab, start: wish.hasPrefix("make-off-") ? .offAndOn : .deleted)
        } else if wish.hasPrefix("more-") {
            try await create(wish.split(separator: "-").dropFirst().joined(separator: " "), driver, lab)
        } else if wish.hasPrefix("on-"), let count {
            try await turnOn(driver, count: count)
        } else if wish.hasPrefix("running-"), let count {
            try await wait("\(count) running", 90, driver) { self.running(driver) == count }
        } else {
            throw Stop(text: "The test itself: nobody knows \(wish)")
        }
    }

    /// The iPhone leaves what it shows as each assistant's AI when the scenario is about that.
    private func compareAI(_ driver: Driver, _ lab: Lab) async throws {
        guard let left = try? Data(contentsOf: lab.exchange.appendingPathComponent("shown-ai")) else { return }
        let phone = try JSONDecoder().decode([String: String].self, from: left)
        var mac: [String: String] = [:]
        do {
            try await wait("the Mac showing the same AI as the iPhone", 40, driver) {
                mac = await self.shownAI(lab)
                return mac == phone
            }
        } catch {
            throw Stop(text: "The assistants' AI: the Mac shows \(mac), the iPhone \(phone)")
        }
    }

    private func turnOff(_ driver: Driver) async throws {
        var said = ""
        try await wait("Off: the request", 30, driver) {
            let now = driver.snapshot()
            if now.view == "off" { return true }
            let reply = await self.ask(driver, .stop(instance: now.owner?.instanceID, confirmed: true))
            let answer = [reply.code, reply.refusal].compactMap { $0 }.joined(separator: " ")
            if answer != said {
                said = answer
                self.note("Off: \(answer)")
            }
            // Beside somebody else's runner the app may not turn First off. Asking again changes nothing.
            if reply.refusal == "supervised", driver.snapshot().extras?.state == .foreign {
                throw Stop(text: "Off: refused beside another program's runner")
            }
            return reply.code == "recorded"
        }
        try await wait("Off: everything stopped", 60, driver) {
            let now = driver.snapshot()
            return now.view == "off" && now.owner == nil && !now.leaseHeld
        }
    }

    /// Nobody presses anything. The app looks at Briglia twice more, and its window shows every assistant as off.
    private func staysOff(_ driver: Driver) async throws {
        var last = driver.snapshot().storedAt, looks = 0
        try await wait("Off: every assistant still off when the app looks again", 90, driver) {
            let now = driver.snapshot()
            if now.owner != nil || now.view == "running" { throw Stop(text: "Off: Briglia is on again by itself (\(self.words(now)))") }
            guard now.extras != nil, CompanionPower.resolve(now, enabled: true, now: Driver.monotonicSeconds()) == .off,
                  now.storedAt != last else { return false }
            last = now.storedAt
            looks += 1
            return looks == 2
        }
    }

    /// "Stop using the app" as the user presses it, up to the page that names the command for the Terminal.
    private func leave(_ driver: Driver, _ lab: Lab) async throws {
        let app = window(driver, lab)
        try await wait("Leaving: the button", 30, driver) {
            app.poll()
            return app.settings.canLeave && self.running(driver) == lab.running
        }
        app.settings(.stopUsingApp)
        guard app.question?.action == .stopUsingApp else { throw Stop(text: "Leaving: the app didn't ask first") }
        app.answer(.stopUsingApp)
        try await wait("Leaving: everything off, and nothing of the app left", 150, driver) {
            app.poll()
            if let question = app.question, case .stop = question.action {
                FileHandle.standardError.write(Data("Joint fact: the app asked before Off: \(question.title)\n".utf8))
                app.answer(question.action)
            }
            return app.leave?.phase == .done || app.leave?.phase == .failed
        }
        guard app.leave?.phase == .done else { throw Stop(text: "Leaving: still there: \(app.leave?.left ?? [])") }
        guard app.leave?.executable == lab.image, app.question?.commands.first?.line.hasSuffix(" daemon --all") == true else {
            throw Stop(text: "Leaving: the last page doesn't say how all assistants are started in Terminal")
        }
        left = true
    }

    /// 0.2.86's own runner still has the others. The window says that the Mac has to be restarted, and until then it offers
    /// nothing that can't work. The engine looks three times and asks for no runner of its own. `pressed`: the user presses On
    /// all the same.
    private func beside(_ driver: Driver, _ lab: Lab, pressed: Bool) async throws {
        if pressed {
            let reply = await ask(driver, .start)
            note("On before the restart: \(reply.code) \(reply.refusal ?? "")")
            guard ["refused", "nothing"].contains(reply.code) else { throw Stop(text: "On before the restart: \(reply.code)") }
        }
        let app = window(driver, lab)
        var said = "", last: Double?, looks = 0
        try await wait("the window saying that the Mac has to be restarted", 30, driver) {
            app.poll()
            let face = app.face
            let now = [face.title, face.line, face.banner?.text, app.question?.title].compactMap { $0 }.filter { !$0.isEmpty }
                .joined(separator: " | ")
            if now != said {
                said = now
                self.note("the window before the restart: \(now)")
            }
            guard let at = app.snapshot?.ownerObservedAt, at != last else { return false }
            last = at
            let right = face.title == "First runs together with your other assistants" &&
                face.line == "Your other assistants were not started by this app. Restart this Mac, then turn First on here."
            guard right || looks > 0 else { return false }
            let creates = self.offersNewAssistant(app)
            guard [.none, .openFullSettings].contains(face.press), !creates else {
                throw Stop(text: "The window before the restart: it offers \(creates ? "New assistant" : "\(face.press)")")
            }
            if right { looks += 1 }
            return looks == 3
        }
        // Whatever the engine asks of a runner, it writes down first.
        for file in try FileManager.default.contentsOfDirectory(at: lab.support, includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasPrefix("runner-") {
            guard try JSONDecoder().decode(RunnerStore.Ledger.self, from: Data(contentsOf: file)).pending.isEmpty else {
                throw Stop(text: "Before the restart: the app wanted a runner of its own")
            }
        }
    }

    /// The Mac has restarted. What was on in the app comes back by itself, otherwise the user presses On, as the window said.
    /// Then the window offers everything again.
    private func afterRestart(_ driver: Driver, _ lab: Lab) async throws {
        try await wait("the app reading what it had saved", 30, driver) {
            let now = driver.snapshot()
            return now.observed == true && now.recordsReadable && now.adoption != nil
        }
        if driver.snapshot().desired == "running" {
            note("after the restart First starts by itself")
            try await wait("after the restart: \(lab.running) running", 120, driver) { self.running(driver) == lab.running }
        } else {
            note("after the restart On is pressed")
            try await turnOn(driver, count: lab.running)
        }
        let app = window(driver, lab)
        try await wait("the window offering Off and New assistant again", 30, driver) {
            app.poll()
            guard case .stop = app.face.press else { return false }
            return self.offersNewAssistant(app)
        }
    }

    /// The Mac's list, as the pages of one assistant take it.
    private struct Listed { let primary: AssistantCreationHost.Primary, grid: AssistantGridSnapshot, revision: Int }

    private func listed(_ driver: Driver, refused: @MainActor (String) -> Void = { _ in }) async -> Listed? {
        let now = driver.snapshot(), time = Driver.monotonicSeconds()
        guard let primary = AssistantCreationHost.Primary(now, now: time) else {
            let age = now.ownerObservedAt.map { String(format: "%.1f seconds old", time - $0) } ?? "missing"
            refused("the app can't say that First is its own; First's last answer: \(age); \(words(now))")
            return nil
        }
        let (read, reason) = await Task.detached { () -> (AssistantCreationHost.Roster?, AssistantCreationHost.DeletionFailure?) in
            var reason: AssistantCreationHost.DeletionFailure?
            let read = AssistantCreationHost(primary)?.prepareDeletion(active: { true }, refused: { reason = $0 })
            return (read, reason)
        }.value
        guard let read, let rows = AssistantLocalCreation.rows(read.members, installationID: "joint"), rows.count == 2,
              let grid = AssistantGridSnapshot(computer: read.computer, rows: rows, canCreate: false, canManagePhones: false) else {
            refused(read == nil ? "Briglia gives no list: \(reason?.rawValue ?? "no reason")" : "the list doesn't have two assistants")
            return nil
        }
        return Listed(primary: primary, grid: grid, revision: read.revision)
    }

    /// The time of the last answer while First is still the same one, and on the AI page of another assistant this one too.
    /// An open page goes by it. As in the app, a pass that couldn't check everything leaves the last full answer standing.
    private func seen(_ driver: Driver, _ primary: AssistantCreationHost.Primary,
                      _ worker: AssistantCreationHost.PickerRow? = nil) -> Double? {
        let now = driver.snapshot()
        lastAnswer.take(now)
        let shown = lastAnswer.held ?? now
        return primary.stands(in: shown) && worker?.stands(in: shown) != false ? shown.ownerObservedAt : nil
    }
    private var lastAnswer = CheckedAnswer()

    /// The settings page of the added assistant, as the window opens it. A page that closed before anything was sent is opened
    /// again, as a person would. The log says how long each part took: once this took 13 seconds and nothing said where.
    private func rename(_ driver: Driver, to name: String, _ character: AssistantCharacter) async throws {
        var open: AssistantLocalDeletion?, answered: Double?
        pageRefusals = 0
        let asked = Driver.monotonicSeconds()
        try await wait("its settings page in the app", 60, driver) {
            if let page = open, page.phase.finished {
                self.pageRefused("it closed\(page.ended ? " by itself" : ""): \(page.phase); \(self.words(driver.snapshot()))")
                open = nil
            }
            if open == nil {
                self.fact("its settings page: the list is asked for")
                guard let list = await self.listed(driver, refused: { self.pageRefused($0) }) else { return false }
                self.fact("its settings page: the list is there, the page asks for its own")
                let page = AssistantLocalDeletion(rows: list.grid.rows, index: 1, revision: list.revision, primary: list.primary,
                                                  now: { Driver.monotonicSeconds() }, live: false,
                                                  current: { self.seen(driver, list.primary) }, dismiss: {}, refresh: {
                                                      answered = Driver.monotonicSeconds()
                                                      self.fact("Save: Briglia's answer is there")
                                                  })
                page.open()
                open = page
            }
            open?.revalidate()
            return open?.phase == .review
        }
        let page = try XCTUnwrap(open)
        let opened = Driver.monotonicSeconds()
        fact("its settings page: open")
        page.name = name
        page.pick(character)
        guard page.canSave else { throw Stop(text: "Its settings page in the app: the name or the character isn't accepted") }
        try await wait("Save on that page", 30, driver) {
            page.revalidate()
            page.save()
            self.fact(page.saving ? "Save: sent" : "Save: nothing sent yet, \(page.waiting ? "no fresh status" : "\(page.phase)")")
            return page.saving
        }
        let sent = Driver.monotonicSeconds()
        try await wait("the new name being confirmed in the app", 60, driver) {
            page.revalidate()
            guard page.phase.finished else { return false }
            self.fact("Save: \(page.phase)")
            if page.phase != .applied { throw Stop(text: "The new name in the app: \(page.phase)") }
            return true
        }
        let confirmed = answered ?? Driver.monotonicSeconds()
        try await wait("the new name in the app's list", 60, driver) {
            await self.list(driver).contains("\(name) \(character.rawValue)")
        }
        let parts = [opened - asked, sent - opened, confirmed - sent, Driver.monotonicSeconds() - confirmed].map { String(format: "%.1f", $0) }
        note("the new name, in seconds: page open after \(parts[0]) (\(pageRefusals) refusals), Save sent after \(parts[1]), "
            + "Briglia's answer after \(parts[2]), in the list after \(parts[3])")
    }

    private var pageRefusals = 0
    private func pageRefused(_ why: String) {
        pageRefusals += 1
        fact("its settings page: refusal \(pageRefusals): \(why)")
    }

    /// The AI page of the added assistant, as the window opens it.
    private func chooseAI(_ driver: Driver, model: String, effort: String) async throws {
        var open: AssistantLocalPicker?, editor: AssistantPickerPanel.Editor?
        try await wait("its AI page in the app", 60, driver) {
            if open == nil {
                guard let list = await self.listed(driver),
                      let row = AssistantCreationHost.PickerRow(driver.snapshot(), index: 1, revision: list.revision,
                                                                now: Driver.monotonicSeconds()) else { return false }
                let page = AssistantLocalPicker(now: { Driver.monotonicSeconds() }, live: false, lang: .en, parent: nil,
                                                current: { self.seen(driver, list.primary, row) }, dismiss: {
                                                    if open?.ended == true { self.note("its AI page closed by itself") }
                                                    open = nil
                                                }, changed: {},
                                                unavailable: { self.note("its AI page can't be read just now: \($0.map { "\($0)" } ?? "no reason")") })
                open = page
                page.open(primary: list.primary, installationID: "joint", shown: list.grid, revision: list.revision, worker: row)
            }
            open?.revalidate()
            editor = open?.panel.map { AssistantPickerPanel.Editor($0) }
            return editor?.display?.menu.canEdit == true
        }
        let form = try XCTUnwrap(editor)
        form.display?.select(.model(model))
        form.display?.select(.effort(effort))
        guard let shown = form.display, shown.canApply, shown.menu.model?.id == model, shown.menu.effort == effort else {
            throw Stop(text: "Its AI page in the app: the model or the effort isn't offered")
        }
        try await wait("Apply on that page", 30, driver) {
            open?.revalidate()
            return form.display?.apply() != nil
        }
        var refusals = 0
        try await wait("the new AI being confirmed in the app", 60, driver) {
            open?.revalidate()
            // The choice may have been made all the same, so it isn't sent again.
            guard open != nil else { throw Stop(text: "The new AI in the app: its page closed before the answer") }
            switch form.panel.session.choiceState {
            case .requiresRefresh(_, .receipt(.applied)), .requiresRefresh(_, .receipt(.pending)): return true
            case .requiresRefresh(_, let answer): throw Stop(text: "The new AI in the app: \(answer)")
            case .idle:
                // Refused before anything was sent: the page says so and offers Apply again.
                let words = form.panel.message ?? "no message"
                if form.display?.apply() != nil {
                    refusals += 1
                    self.note("the new AI: refused \(refusals) times, Apply again: \(words)")
                }
                return false
            default: return false
            }
        }
        open?.close()
    }

    /// The pages of the assistants open under the same condition.
    private func offersNewAssistant(_ app: AppModel) -> Bool {
        AssistantLocalEntry(model: app, creation: AssistantLocalCreation()).action() != nil
    }

    /// The app with its setup done, in English.
    private func window(_ driver: Driver, _ lab: Lab) -> AppModel {
        let app = self.app(driver, lab)
        app.lang = .en
        app.onboarding.termsAccepted = Onboarding.termsVersion
        app.onboarding.warningAccepted = Onboarding.warningVersion
        app.onboarding.setupCompleted = true
        return app
    }

    /// The app itself, without its window. It talks to this engine as to the background part. macOS's share is played here:
    /// it ends the background part once the app gives it up.
    private func app(_ driver: Driver, _ lab: Lab) -> AppModel {
        final class Item { var state = BackgroundItem.enabled }
        let item = Item()
        let look = LeaveRules.live(executable: lab.image)
        return AppModel(outside: AppOutside(
            send: { request, reply in
                // A look at macOS's permissions needs the app's own background part.
                if request == .probeAccess { return reply(nil) }
                driver.queue.async {
                    let answer = driver.handle(request)
                    DispatchQueue.main.async { reply(answer) }
                }
            },
            background: { item.state },
            unregister: { done in
                driver.queue.async {
                    driver.shutDown(wait: 20)
                    DispatchQueue.main.async {
                        item.state = .notRegistered
                        done(true)
                    }
                }
            },
            leaveFile: HostPaths(support: lab.support).leave,
            leaveChecks: LeaveChecks(labelLoaded: { false }, starterRunning: { false }, brigliaRunning: look.brigliaRunning,
                                     othersRunning: look.othersRunning),
            onboardingFile: lab.support.appendingPathComponent("joint-app.json")))
    }

    // MARK: the chat in the Mac's window

    private var chatWindow: AppModel?
    private var chatPolls: Task<Void, Never>?
    /// What was sent on the Mac, to whom, and what stood in that conversation at the last look.
    private var written: [(name: String, text: String)] = []
    private var stood: [String: [String]] = [:]
    private static let chatAnswer = "Nothing is planned today."

    /// The window with its chat, as the app opens it. It stays open and looks once a second, like the real one.
    private func openChat(_ driver: Driver, _ lab: Lab) {
        let app = window(driver, lab)
        app.enableWindowDisplayForTesting(acquire: { ListReader(driver) }, capture: lab.reader)
        app.followChatForTesting(nil)
        app.mainWindow(visible: true)
        chatWindow = app
        chatPolls = Task {
            while !Task.isCancelled {
                app.poll()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func closeChat() {
        chatPolls?.cancel()
        chatWindow?.mainWindow(visible: false)
        chatWindow = nil
    }

    private func screen() throws -> ChatScreen {
        guard let app = chatWindow else { throw Stop(text: "The test itself: the chat isn't open") }
        return app.chat.screen(face: app.face, question: app.question, lang: .en)
    }

    private func conversation(_ name: String) throws -> ChatModel.Conversation? {
        guard let id = try screen().assistants.first(where: { $0.name == name })?.id else { return nil }
        return chatWindow?.chat.chats[id]
    }

    private func rows(_ name: String) throws -> [ChatRow] { try conversation(name)?.page?.rows.filter { $0.history == nil } ?? [] }

    private func chatReady(_ names: [String], _ driver: Driver) async throws {
        for name in names {
            try await wait("the Mac's chat with \(name) being open", 60, driver) {
                guard let chat = try self.conversation(name) else { return false }
                return chat.field == .write && chat.page != nil && chat.connected
            }
        }
    }

    private func write(_ text: String, to name: String, file: URL? = nil, _ driver: Driver) async throws {
        guard let app = chatWindow, let id = try conversation(name)?.member.assistant.id else { throw Stop(text: "The test itself: no chat with \(name)") }
        func input(_ what: ChatEvent.Input) throws {
            app.chat.handle(.input(try screen().selected, what)) { _ in XCTFail("The chat asked for something else than sending") }
        }
        app.chat.handle(.select(id)) { _ in }
        if let file {
            try input(.attach([file]))
            try await wait("the file beside the text for \(name)", 10, driver) { try self.screen().files.count == 1 }
        }
        try input(.edit(text))
        try input(.send(text, try screen().files))
        written.append((name, text))
    }

    /// The message is in the conversation once, the assistant has it, and nothing waits on the Mac any more.
    private func arrived(_ text: String, _ name: String) throws -> Bool {
        let own = try rows(name).filter { $0.sender == .user && $0.text == text }
        guard own.count <= 1 else { throw Stop(text: "\(name)'s chat on the Mac: \(own.count) times \"\(text)\"") }
        let left = try conversation(name)?.entries.count
        return own.first.map { !$0.queued && $0.delivery == nil } == true && left == 0
    }

    private func answers(_ name: String) throws -> Int { try rows(name).filter { $0.sender == .assistant && $0.text == Self.chatAnswer }.count }

    /// One assistant, before there is any list of assistants on this computer.
    private func chatAlone(_ driver: Driver, _ lab: Lab) async throws {
        openChat(driver, lab)
        try await chatReady(["First"], driver)
        let text = "Written on the Mac, First, when you were alone."
        try await write(text, to: "First", driver)
        try await wait("First's answer on the Mac", 40, driver) { try self.arrived(text, "First") && self.answers("First") == 1 }
    }

    private func chatWithSeveral(_ driver: Driver, _ lab: Lab) async throws {
        let names = ["First"] + lab.made.map { String($0.split(separator: " ")[0]) }
        try await chatReady(names, driver)
        guard try rows("First").count == 2 else { throw Stop(text: "First's chat on the Mac after New assistant: \(try rows("First").count) messages instead of 2") }

        // While Work is at work a second message with a file waits for it.
        let slow = "Take your time, Work.", more = "And what does this say?"
        try await write(slow, to: "Work", driver)
        try await wait("Work being at work", 40, driver) { FileManager.default.fileExists(atPath: lab.exchange.appendingPathComponent("asked-Work").path) }
        let file = URL(fileURLWithPath: lab.home).appendingPathComponent("tmp/Quote for the roof.txt")
        try Data("The roof costs 1,840 euros.".utf8).write(to: file)
        try await write(more, to: "Work", file: file, driver)
        try await wait("the second message waiting for Work", 20, driver) {
            try self.rows("Work").contains { $0.text == more && $0.queued } && self.conversation("Work")?.entries.isEmpty == true
        }
        // The other chat goes on meanwhile.
        let beside = "Written on the Mac, First, while Work is busy."
        try await write(beside, to: "First", driver)
        try await wait("First's answer while Work is busy", 40, driver) { try self.arrived(beside, "First") && self.answers("First") == 2 }
        guard FileManager.default.createFile(atPath: lab.exchange.appendingPathComponent("please-answer-Work").path, contents: nil) else {
            throw Stop(text: "The test itself: no word for the AI")
        }
        try await wait("Work's answers on the Mac", 60, driver) {
            try self.arrived(slow, "Work") && self.arrived(more, "Work") && self.answers("Work") >= 1 && self.conversation("Work")?.work == nil
        }
        let kept = try rows("Work").first { $0.text == more }?.files.first
        guard kept?.name.hasSuffix("txt") == true, let url = kept?.url, try Data(contentsOf: url) == Data(contentsOf: file) else {
            throw Stop(text: "Work's chat on the Mac: the file isn't there as it was sent")
        }
        try apart(names)

        for name in names { stood[name] = try rows(name).map(\.id) }
        try await turnOff(driver)
        try await turnOn(driver, count: names.count)
        try await chatReady(names, driver)
        for name in names where try rows(name).map(\.id) != stood[name] {
            throw Stop(text: "\(name)'s chat on the Mac after Off and On: \(try rows(name).count) messages instead of \(stood[name]?.count ?? 0), or in another order")
        }
    }

    /// Nobody's message is in somebody else's chat.
    private func apart(_ names: [String]) throws {
        for (name, text) in written {
            for other in names where other != name {
                guard try rows(other).contains(where: { $0.text == text }) else { continue }
                throw Stop(text: "\(other)'s chat on the Mac shows what was written to \(name)")
            }
        }
    }

    /// What was written on the iPhone and what was written here are in the same conversation, each once.
    private func chatAfterThePhone(_ driver: Driver, _ lab: Lab) async throws {
        let names = ["First"] + lab.made.map { String($0.split(separator: " ")[0]) }.filter { name in lab.after.contains { $0.hasPrefix(name + " ") } }
        // The iPhone's test turns Home off at the end.
        try await chatReady(names.filter { $0 != "Home" }, driver)
        for name in names where name != "Home" {
            let here = written.filter { $0.name == name }.map(\.text)
            for round in 1...3 {
                let there = "Round \(round), \(name)?"
                try await wait("the iPhone's \"\(there)\" in the Mac's chat", 30, driver) {
                    try self.rows(name).filter { $0.text.hasPrefix(there) && $0.sender == .user }.count == 1
                }
            }
            for text in here where try !arrived(text, name) { throw Stop(text: "\(name)'s chat on the Mac: \"\(text)\" isn't there once") }
            let all = try rows(name)
            guard Array(all.map(\.id).prefix(stood[name]?.count ?? 0)) == stood[name] else {
                throw Stop(text: "\(name)'s chat on the Mac: what stood there before the iPhone came has changed")
            }
            guard Set(all.map(\.id)).count == all.count else {
                throw Stop(text: "\(name)'s chat on the Mac: a message twice")
            }
            note("\(name)'s chat on the Mac has \(all.count) messages, \(here.count) of them written here")
        }
        try apart(names)
    }

    // MARK: what the Mac app shows

    /// The assistants as the settings page reads them. With First alone the window has no such list.
    private func list(_ driver: Driver) async -> [String] {
        let now = driver.snapshot()
        let rows = await Task.detached { () -> [String]? in
            guard let primary = AssistantCreationHost.Primary(now, now: Driver.monotonicSeconds()), let host = AssistantCreationHost(primary),
                  let roster = host.prepareDeletion(active: { true }) else { return nil }
            return roster.members.map { "\($0["name"] ?? "") \($0["character"] ?? "")" }
        }.value
        if let rows { return rows }
        guard let first = now.owner?.display, now.extras?.rows.isEmpty != false else { return [] }
        return ["\(first.assistantName ?? "") \(first.character ?? "bree")"]
    }

    /// Each assistant's AI as the window reads it from the CLI: the same command, the same reader.
    private func shownAI(_ lab: Lab) async -> [String: String] {
        let image = lab.image, given = lab.cli
        return await Task.detached { () -> [String: String] in
            guard let hash = UpdateIdentity.cdhash(URL(fileURLWithPath: image)),
                  let reply = Spawn.captureChecked(executable: image, arguments: AssistantDisplayRoster.arguments, environment: given, input: nil,
                                                   limit: 15, maxBytes: AssistantDisplayRoster.maxBytes,
                                                   check: { Spawn.cdhash(of: $0, runningFile: image) == hash }),
                  reply.status == 0, let roster = AssistantDisplayRoster(line: reply.output, expectedCDHash: hash) else { return [:] }
            var shown: [String: String] = [:]
            for member in roster.members { shown[member.name] = "\(member.ai ?? "nothing"), \(member.effort ?? "nothing")" }
            return shown
        }.value
    }

    /// How many assistants the app itself sees running. None while it cannot say that they are its own.
    private func running(_ driver: Driver) -> Int {
        let now = driver.snapshot()
        guard now.view == "running", now.pending == nil, AssistantCreationHost.Primary(now, now: Driver.monotonicSeconds()) != nil else { return 0 }
        return 1 + (now.extras?.rows.filter { $0.state == "running" }.count ?? 0)
    }

    private func words(_ now: Snapshot) -> String {
        let extras = now.extras.map { "assistants \($0.state.rawValue)\($0.ownedSupervisor ? "" : ", not under this app's control"): "
            + $0.rows.map { "\($0.profile) \($0.state)" }.joined(separator: ", ") }
        return ([now.view, now.viewDetail, now.lastError, extras] as [String?]).compactMap { $0 }.joined(separator: "; ")
    }

    /// What was seen without judging it. The script prints it with the result.
    private func note(_ text: String) { FileHandle.standardError.write(Data("Joint fact: app noted: \(text)\n".utf8)) }

    /// Only for the log, with the time as the iPhone's test writes it.
    private func fact(_ text: String) {
        FileHandle.standardError.write(Data("Joint fact: \(Date().formatted(.iso8601.time(includingFractionalSeconds: true))) \(text)\n".utf8))
    }

    // MARK: running

    private func ask(_ driver: Driver, _ request: HostRequest) async -> HostReply {
        await withCheckedContinuation { reply in
            driver.queue.async { reply.resume(returning: driver.handle(request)) }
        }
    }

    /// Looks four times a second. The step is announced first, for a run that ends without a result.
    private func wait(_ step: String, _ seconds: Double, _ driver: Driver, until done: () async throws -> Bool) async throws {
        FileHandle.standardError.write(Data("Joint step: \(step)\n".utf8))
        fact("the step begins: " + step)
        let end = Date().addingTimeInterval(seconds)
        while try await !done() {
            guard Date() < end else { throw Stop(text: "\(step): not after \(Int(seconds)) seconds (\(words(driver.snapshot())))") }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }
}
#endif
