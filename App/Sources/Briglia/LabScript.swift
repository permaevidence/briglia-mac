#if LAB || DRIVER
import SwiftUI
import AppKit
import BrigliaUI
import HostKit
#if DRIVER
import Combine
#endif

/// Lab builds only: the real app driven by a small script instead of a hand
/// on the mouse, so that a whole story (setup, On, Off, the move) can be run
/// through the real starter and the real XPC connection and photographed,
/// on a Mac nobody sits at. This file does not exist in a release build.
///
///   "Briglia Lab" --lab-script <file> --lab-out <folder>
///
/// One command per line: `setup <event> [value]`, `press <action>`, `banner <action>`,
/// `answer yes <action>|no`, `settings <pane>`, `wait <seconds> <view|row|setup>=<value>`,
/// `shot <name>`, `sleep <seconds>`, `quit`.
///
/// **A story names what it expects to press** (`press stop`, `banner move`, `answer yes start`;
/// the names are `Action.kind`). The script presses only that: anything else on screen is not
/// pressed and the line is BAD. **Nothing that opens System Settings is ever pressed**, whatever
/// the story names (REFUSED). Behind that, a lab build opens nothing outside the app at all
/// (`Outside`), and every opening it refused is written here as REFUSED too.
@MainActor
final class LabScript {
    let model: AppModel
    let out: URL
    var lines: [String]

    #if DRIVER
    // Record publications synchronously. A page that comes and goes between
    // two waits must still count, including a premature Done or pairing request.
    private var vmSetupTrace = [String]()
    private var photographedUpdate: Action?
    private var observations = Set<AnyCancellable>()

    private func observeSetup() {
        // Placement consumes a completed leave before deciding which window to show.
        model.$placing.combineLatest(model.$onboarding).filter { !$0.0 }.map { pair in
            let record = pair.1
            return !record.setupCompleted || record.termsAccepted < AppOnboarding.termsVersion ||
                record.warningAccepted < AppOnboarding.warningVersion
        }.removeDuplicates().sink { [weak self] required in
            self?.vmSetupTrace.append(required ? "setup" : "main")
        }.store(in: &observations)
        model.$setup.map { $0.name }.removeDuplicates().sink { [weak self] page in
            guard let self else { return }
            switch page {
            case "email", "done":
                if VMStory.holds("provider", "routerActive", on: model) { vmSetupTrace.append("routerActive") }
            case "permissions", "assistant", "openrouter-key", "openrouter-skip", "provider-choice", "provider-details", "move": break
            default: return
            }
            vmSetupTrace.append(page)
        }.store(in: &observations)
        model.$pairingWanted.filter { $0 }.sink { [weak self] _ in
            self?.vmSetupTrace.append("pair")
        }.store(in: &observations)
        model.$pairingScreen.compactMap { $0 }.sink { [weak self] _ in
            self?.vmSetupTrace.append("pair")
        }.store(in: &observations)
    }
    #endif

    /// The story and the folder this run reads and writes, from the command line. The tester build takes them
    /// only inside its own root (`support/runs`) and, without `--lab-out`, writes a dated folder there.
    static func files() -> (script: String, out: String)? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--lab-script"), args.count > i + 1 else { return nil }
        #if TESTER
        let base = Flavor.labRoot().appendingPathComponent("support/runs").path
        let fallback = base + "/" + ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        #else
        let fallback = NSTemporaryDirectory()
        #endif
        let out = args.firstIndex(of: "--lab-out").flatMap { args.count > $0 + 1 ? args[$0 + 1] : nil } ?? fallback
        return (args[i + 1], out)
    }

    /// Why this run may not go on (the tester build: a story or an output folder outside its root); nil when it may.
    static func argumentsProblem() -> String? {
        guard let files = files() else { return nil }
        #if TESTER
        let base = Flavor.labRoot().appendingPathComponent("support/runs").path
        guard LabPaths.inside(files.script, base: base), LabPaths.inside(files.out, base: base) else {
            return "the tester build reads its story and writes its results only under \(base)"
        }
        #endif
        _ = files
        return nil
    }

    init?(model: AppModel) {
        guard Self.argumentsProblem() == nil, let files = Self.files(),
              let text = try? String(contentsOfFile: files.script, encoding: .utf8) else { return nil }
        self.model = model
        out = URL(fileURLWithPath: files.out)
        lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        #if DRIVER
        guard !lines.isEmpty, lines.allSatisfy({ VMStory.accepts($0) }) else {
            log("BAD invalid VM story")
            exit(64)
        }
        log("VM story launched")
        observeSetup()
        #endif
        model.refusedOpening = { [weak self] opening in
            #if DRIVER
            if case .link(let url) = opening {
                self?.log(VMStory.refusedIssuer(url) ? "browser refused (local sign-in address redacted)" : "REFUSED link (redacted)")
                return
            }
            #endif
            self?.log("REFUSED open \(opening): a lab build opens nothing outside the app")
        }
    }

    /// A story presses only what it named, and never anything that opens System Settings.
    private func pressable(_ action: Action, expected: String, what: String, line: String) -> Bool {
        if let page = Outside.systemSettingsPage(of: action) {
            log("REFUSED \(line): \(what) opens System Settings (\(page.absoluteString)); a lab story never presses it")
            return false
        }
        guard action.kind == expected else {
            log("BAD \(line): \(what) does \(action.kind), not \(expected); nothing was pressed")
            return false
        }
        log("ok \(line) → \(action)")
        return true
    }

    func log(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        // Never through a link: a leftover link named lab.log would make the run append to another file.
        let fd = open(out.appendingPathComponent("lab.log").path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let text = "\(stamp) \(line)\n"
        _ = text.withCString { Darwin.write(fd, $0, strlen($0)) }
    }

    func run() {
        guard !lines.isEmpty else { log("END"); return NSApp.terminate(nil) }
        let line = lines.removeFirst()
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        let next: () -> Void = { [weak self] in DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self?.run() } }
        switch parts[0] {
        #if DRIVER
        case "assert":
            // Observe once. Waiting here could let a later publication hide a stale display.
            guard holds(parts[1]) else { log("BAD \(line)"); exit(65) }
            if line == "assert provider=routerSelected" { vmSetupTrace.append("routerSelected") }
            log("ok \(line)")
            run()
        case "vm":
            if line == "vm openrouter" { vmSetupTrace.append("openrouter") }
            guard VMStory.perform(line, on: model) else { log("BAD VM action"); exit(65) }
            if line == "vm showUpdateNotice" { photographedUpdate = VMStory.rowAction(model) }
            log("ok vm \(parts[1])")
            next()
        case "hold":
            guard let limit = Double(parts[1]) else { log("BAD \(line)"); return next() }
            hold(parts[2], since: Date(), for: limit, line: line)
        case "power":
            // The first look comes before the press, and nothing is missed in between.
            var power = VMPower(on: parts[2] == "start")
            let says = power.look(at: model), face = model.face
            log("before: " + (says ?? ""))
            guard let limit = Double(parts[1]), pressable(face.press, expected: parts[2], what: "the button of row \(face.row)", line: line)
            else { exit(65) }
            model.perform(face.press)
            watch(power, since: Date(), for: limit, line: line)
        #endif
        case "setup":
            guard parts.count > 1, let event = setupEvent(parts[1], parts.count > 2 ? parts[2] : nil) else { log("BAD \(line)"); return next() }
            model.setup(event)
            log("ok \(line)")
            next()
        case "press":
            guard parts.count > 1 else { log("BAD \(line): name the action the button is expected to do"); return next() }
            let face = model.face
            if pressable(face.press, expected: parts[1], what: "the button of row \(face.row)", line: line) { model.perform(face.press) }
            next()
        case "banner":
            guard parts.count > 1 else { log("BAD \(line): name the action the banner is expected to do"); return next() }
            guard let banner = model.face.banner else { log("NO BANNER for \(line)"); return next() }
            if pressable(banner.action, expected: parts[1], what: "the banner \"\(banner.text)\"", line: line) { model.perform(banner.action) }
            next()
        case "answer":
            #if DRIVER
            if line == "answer yes installUpdate", let displayed = photographedUpdate {
                guard displayed == VMStory.rowAction(model) else { log("BAD changed update"); exit(65) }
                photographedUpdate = nil
                model.perform(displayed)
                log("ok \(line)")
                return next()
            }
            #endif
            guard let question = model.question else { log("NO QUESTION for \(line)"); return next() }
            guard parts.count > 1, parts[1] == "yes" || parts[1] == "no" else { log("BAD \(line): yes <action> or no"); return next() }
            if parts[1] == "no" {
                log("ok \(line): Cancel on \"\(question.title)\"")
                model.answer(nil)
            } else if parts.count < 3 {
                log("BAD \(line): name the action the question's yes is expected to do")
            } else if pressable(question.action, expected: parts[2], what: "the question \"\(question.title)\"", line: line) {
                model.answer(question.action)
            }
            next()
        case "settings":
            // `settings open`, `settings <pane>`, or a settings event: agentMailEdit, agentMailKey <k>, agentMailSave, agentMailRemove, readShell.
            guard parts.count > 1 else { log("BAD \(line)"); return next() }
            switch parts[1] {
            case "open": NotificationCenter.default.post(name: LabScript.openSettings, object: nil)
            case "agentMailEdit": model.settings(.agentMailEdit)
            case "agentMailKey": model.settings(.agentMailKey(parts.count > 2 ? parts[2] : ""))
            case "agentMailSave": model.settings(.agentMailSave)
            case "agentMailRemove": model.settings(.agentMailRemove)
            case "readShell": model.settings(.readShell)
            case "keepAwakeOff": model.settings(.keepAwake(false))
            case "keepAwakeOn": model.settings(.keepAwake(true))
            default:
                if let pane = SettingsPane(rawValue: parts[1]) { model.settings(.pane(pane)) } else { log("BAD \(line)") }
            }
            log("ok \(line.hasPrefix("settings agentMailKey") ? "settings agentMailKey ••••" : line)")
            next()
        case "sleep":
            DispatchQueue.main.asyncAfter(deadline: .now() + (Double(parts.count > 1 ? parts[1] : "1") ?? 1)) { [weak self] in self?.run() }
        case "wait":
            guard parts.count > 2, let limit = Double(parts[1]) else { log("BAD \(line)"); return next() }
            wait(until: Date().addingTimeInterval(limit), condition: parts[2], line: line)
        case "shot":
            shot(parts.count > 1 ? parts[1] : "shot")
            next()
        case "quit":
            #if DRIVER
            log("vmSetupTrace " + vmSetupTrace.joined(separator: " "))
            #endif
            log("END")
            #if DRIVER
            // The same call as Quit in both menus. macOS refuses it while a page is open that doesn't allow it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                self?.log("BAD quit: still open after 10 s")
                exit(66)
            }
            #endif
            NSApp.terminate(nil)
        default:
            log("BAD \(line)")
            next()
        }
    }

    private func setupEvent(_ name: String, _ value: String?) -> SetupEvent? {
        switch name {
        case "acceptTerms": return .acceptTerms(true)
        case "understood": return .understood(true)
        case "next": return .next
        case "back": return .back
        case "lessAccess": return .lessAccess
        case "lessAccessConfirmed": return .lessAccessConfirmed
        case "keepAwake": return .keepAwake(value != "off")
        case "assistantSave": return .assistantSave
        case "assistantSkip": return .assistantSkip
        case "emailYes": return .emailYes
        case "emailSkip": return .emailSkip
        case "emailKey": return .emailKey(value ?? "")
        case "emailSave": return .emailSave
        case "moveNow": return .moveNow
        case "moveWhenIdle": return .moveWhenIdle
        case "notNow": return .notNow
        case "finish": return .finish
        case "allowDocuments": return .allowDocuments
        case "language": return .language(value == "it" ? .it : .en)
        default: return nil
        }
    }

    private func holds(_ condition: String) -> Bool {
        #if DRIVER
        guard !model.placing else { return false }
        #endif
        let pair = condition.split(separator: "=", maxSplits: 1).map(String.init)
        guard pair.count == 2 else { return false }
        switch pair[0] {
        case "view": return model.snapshot?.view == pair[1]
        case "row": return !model.needsSetup && model.face.row == pair[1]
        case "setup": return model.needsSetup && model.setup.name == pair[1]
        case "question": return (model.question != nil) == (pair[1] == "yes")
        case "access": if case .permissions(let p) = model.setup { return p.access?.rawValue == pair[1] } else { return false }
        case "mail": return model.settings.agentMail.status == pair[1] || (pair[1] == "none" && model.settings.agentMail.last4 == nil && model.settings.agentMail.known)
            || (pair[1] == "saved" && model.settings.agentMail.last4 != nil)
        case "awake": return model.settings.keepAwakeState == pair[1]
        case "banner": return (model.face.banner != nil) == (pair[1] == "yes")
        #if !DRIVER
        case "found": if case .fullAccess(let f, _) = model.setup { return "\(f)".hasPrefix(pair[1]) } else { return false }
        #endif
        case "adopted": return (model.snapshot?.adoption != nil) == (pair[1] == "yes")
        case "background": return model.background.rawValue == pair[1]
        case "documents": return model.documents.rawValue == pair[1]
        default:
            #if DRIVER
            return VMStory.holds(pair[0], pair[1], on: model)
            #else
            return false
            #endif
        }
    }

    private func wait(until deadline: Date, condition: String, line: String) {
        #if DRIVER
        if condition == "restoredStarter=off" {
            Task {
                let ready = await VMStory.restoredStarterIsOff(on: model)
                checked(ready && Date() <= deadline, until: deadline, condition: condition, line: line)
            }
            return
        }
        #endif
        checked(holds(condition), until: deadline, condition: condition, line: line)
    }

    private func checked(_ ready: Bool, until deadline: Date, condition: String, line: String) {
        if ready {
            #if DRIVER
            if condition.hasPrefix("notice="), let serial = model.updateNotice?.serial {
                log("published notice \(serial) attempt \(model.vmCheckAttempt)")
            }
            #endif
            log("ok \(line)")
            return run()
        }
        if Date() > deadline {
            #if DRIVER
            log("TIMEOUT \(line) (setup \(model.setup.name) row \(model.face.row) update \(model.updateNotice?.failure ?? "-"))")
            exit(66)
            #else
            log("TIMEOUT \(line) (view \(model.snapshot?.view ?? "-") row \(model.needsSetup ? "setup:" + model.setup.name : model.face.row) error \(model.snapshot?.lastError ?? "-"))")
            return run()
            #endif
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.wait(until: deadline, condition: condition, line: line) }
    }

    #if DRIVER
    private func watch(_ power: VMPower, since start: Date, for limit: Double, line: String) {
        var power = power
        let passed = Date().timeIntervalSince(start)
        if let says = power.look(at: model) { log(String(format: "after %.1f s: ", passed) + says) }
        guard power.isOver || passed >= limit else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.watch(power, since: start, for: limit, line: line) }
            return
        }
        guard power.isOver, power.faults == 0 else { log("BAD \(line): \(power.isOver ? "" : "not over, ")\(power.faults) faults"); exit(65) }
        log("ok \(line): over")
        run()
    }

    /// Unlike `wait`: true from now on until the time is over. Every change is logged, also an allowed one.
    private func hold(_ condition: String, since start: Date, for limit: Double, line: String, faults: Int = 0, held: Bool = true, said: String? = nil) {
        let field = String(condition.prefix(while: { $0 != "=" })), passed = Date().timeIntervalSince(start)
        let says = VMStory.vmAssistantSays(field, on: model), fine = holds(condition)
        if says != said || fine != held { log(String(format: "after %.1f s: ", passed) + field + "=" + says + (fine ? "" : " (a fault)")) }
        let faults = faults + (held && !fine ? 1 : 0)
        guard passed >= limit else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.hold(condition, since: start, for: limit, line: line, faults: faults, held: fine, said: says)
            }
            return
        }
        guard faults == 0 else { log("BAD \(line): \(faults) faults"); exit(65) }
        log("ok \(line)")
        run()
    }
    #endif

    static let openSettings = Notification.Name("briglia.lab.openSettings")

    /// The real window's own content, drawn by the app itself: no screen recording is involved.
    /// Select by exact title. Only the VM driver can also photograph the iPhone consent page.
    private func shot(_ name: String) {
        // A picture's name is a file name, never a path.
        guard LabPaths.plainName(name) else { return log("BAD shot name \(name)") }
        #if DRIVER
        guard VMStory.canPhotograph(model, forShot: name),
              let wanted = VMStory.windowTitle(forShot: name, pairing: model.pairingScreen) else {
            log("BAD sensitive window"); exit(67)
        }
        #else
        let wanted = name.hasPrefix("settings") ? Flavor.appName + " Settings" : Flavor.appName
        #endif
        let windows = NSApp.windows.filter { $0.isVisible && $0.contentView != nil && !($0 is NSPanel) && $0.title == wanted }
        // "form-…" is the open form, which is a window of its own.
        let window = name.hasPrefix("form-") ? windows.first?.attachedSheet : windows.first
        guard let view = window?.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return log("NO WINDOW for shot \(name)") }
        view.cacheDisplay(in: view.bounds, to: rep)
        #if DRIVER
        // Drawing can finish a pending SwiftUI layout. Check the mounted controls again before writing.
        guard VMStory.canPhotograph(model, forShot: name) else { log("BAD shot \(name)"); exit(67) }
        #endif
        if let png = rep.representation(using: .png, properties: [:]) {
            // Written beside it and renamed into place: a leftover link of that name is replaced, never followed.
            try? png.write(to: out.appendingPathComponent(name + ".png"), options: .atomic)
            log("shot \(name)")
        }
    }
}
#endif
