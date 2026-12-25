#if DRIVER
import XCTest
@testable import BrigliaUI
@testable import HostKit

@MainActor
final class VMStoryTests: XCTestCase {
    private var folder: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Lab")
    }

    func testEveryGuestStoryParsesAndHasPictures() throws {
        let stories = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("b7_") && $0.pathExtension == "lab" }
        XCTAssertFalse(stories.isEmpty)
        for file in stories {
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
            XCTAssertTrue(lines.contains { $0.hasPrefix("shot ") }, file.lastPathComponent)
            if file.lastPathComponent == "b7_5_v1_01_scratch.lab" {
                let permissions = try XCTUnwrap(lines.firstIndex(of: "setup lessAccessConfirmed"))
                XCTAssertEqual(Array(lines[permissions...].prefix(11)), [
                    "setup lessAccessConfirmed", "wait 45 setup=openrouter-key", "wait 45 provider=ready",
                    "wait 45 provider=routerKeyRendered", "shot openrouter-key",
                    "vm routerFile /Users/bri/vmapp/private/router", "vm routerSave", "wait 150 setup=provider-choice",
                    "shot provider-choice", "vm openrouter", "wait 45 setup=email",
                ])
                XCTAssertEqual(lines.filter { $0 == "vm routerSave" }.count, 1)
                let ready = try XCTUnwrap(lines.firstIndex(of: "wait 900 packs=ready"))
                XCTAssertEqual(Array(lines[ready...].prefix(10)), [
                    "wait 900 packs=ready", "shot done", "settings open", "settings general", "wait 60 updateCheck=ready",
                    "vm checkForUpdates", "wait 75 notice=up_to_date", "settings providers",
                    "wait 45 provider=routerActive", "shot settings-provider",
                ])
            }
            if file.lastPathComponent == "b7_1_v4a_05_recover.lab" {
                let press = try XCTUnwrap(lines.firstIndex(of: "vm checkForUpdates"))
                XCTAssertEqual(Array(lines[..<press].suffix(3)), [
                    "wait 60 updateCheck=ready", "assert updateDisplay=clean", "shot settings-after-update",
                ])
            }
            if file.lastPathComponent == "b7_1_v4a_06_restored.lab" {
                XCTAssertEqual(lines, [
                    "wait 90 transaction=rolled_back", "wait 10 version=1.0.1", "wait 60 updateCheck=ready",
                    "wait 60 background=enabled", "wait 60 restoredStarter=off", "wait 60 row=15", "shot previous", "quit",
                ])
            }
            for (i, line) in lines.enumerated() {
                XCTAssertTrue(VMStory.accepts(line), "\(file.lastPathComponent), command \(i + 1)")
            }
        }
    }

    func testV1PhotographsIPhoneConsentBeforeContinue() throws {
        let story = folder.appendingPathComponent("b7_5_v1_01_scratch.lab")
        let lines = try String(contentsOf: story, encoding: .utf8).split(separator: "\n").map(String.init)
        let pair = try XCTUnwrap(lines.firstIndex(of: "vm pair"))
        XCTAssertEqual(Array(lines[pair...]), [
            "vm pair", "wait 45 pairing=choose", "vm iphone", "wait 45 pairing=consent",
            "shot pairing-consent", "vm iphoneContinue", "wait 120 pairing=code", "vm simulateScan",
            "wait 180 pairing=paired", "vm pairedDone", "wait 120 row=6", "shot on",
            "wait 240 guest=answered", "wait 120 row=6", "shot answered", "quit",
        ])
    }

    func testOnlyIPhoneConsentCanBePhotographedInThePairingWindow() {
        let name = "pairing-consent"
        XCTAssertEqual(VMStory.windowTitle(forShot: name, pairing: .iphoneConsent), Flavor.appName + " Pairing")
        let code = PairingCode(payload: "fixture", serial: 1, expiresAt: 600)
        let other: [PairingScreen?] = [nil, .choose, .iphoneStarting, .iphoneCode(code, secondsLeft: 600),
                                       .iphonePaired(name: "phone"), .telegram(.token(checking: false, problem: nil))]
        for screen in other {
            XCTAssertNil(VMStory.windowTitle(forShot: name, pairing: screen))
        }
        XCTAssertEqual(VMStory.windowTitle(forShot: "pairing-consent-extra", pairing: .iphoneConsent), Flavor.appName)
        XCTAssertEqual(VMStory.windowTitle(forShot: "settings-provider", pairing: nil), Flavor.appName + " Settings")
    }

    func testV1RepairAndInterferenceRequireDistinctOutcomes() throws {
        let start = ["wait 60 install=interrupted", "shot interrupted", "vm repair"]
        for (story, outcome) in [("03_repair", ["wait 400 adopted=yes", "shot resumed"]),
                                 ("04_interference", ["wait 120 reinstall=interference", "shot undone"])] {
            let file = folder.appendingPathComponent("b7_5_v1_" + story + ".lab")
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
            XCTAssertEqual(lines, start + outcome + ["quit"])
        }
    }

    func testAssistantStepsTakeOnlyTheNamesAndCharactersOfTheStories() {
        for line in ["vm newAssistant", "vm formClose", "vm passwordAccepted", "vm toFront", "vm typeName Vera", "vm openAssistant Work",
                     "vm openAI Studio", "vm retryAssistant Work", "vm pickCharacter tofu",
                     "hold 10 page=deleted", "hold 300 tiles=Vera:Ready,Work:Ready",
                     "power 120 stop", "power 180 start"] {
            XCTAssertTrue(VMStory.accepts(line), line)
        }
        for line in ["vm typeName", "vm typeName Bree", "vm typeName Vera Work", "vm openAssistant work", "vm openAI",
                     "vm pickCharacter bree", "vm newAssistant Work", "vm passwordAccepted synthetic",
                     "hold page=deleted", "hold 10 row=6", "hold 0 page=deleted", "hold 10 page=was deleted",
                     "power stop", "power 120 retry", "power 0 stop"] {
            XCTAssertFalse(VMStory.accepts(line), line)
        }
    }

    func testOffAndOnGoOneWayOnEveryTile() {
        func watched(on: Bool, _ looks: String?...) -> (faults: Int, over: Bool) {
            var power = VMPower(on: on)
            for look in looks { _ = power.look(look) }
            return (power.faults, power.isOver)
        }
        let ready = "Vera:Ready,Work:Ready,above:2 ready", off = "Vera:Off,Work:Off,above:All off"
        let stopping = "Vera:Turning off…,Work:Turning off…,above:Turning off…"
        let starting = "Vera:Starting…,Work:Starting…,above:Starting…", one = "Vera:Ready,Work:Starting…,above:1 ready"
        XCTAssertTrue(watched(on: false, ready, stopping, stopping, "Vera:Off,Work:Turning off…,above:Turning off…", off) == (0, true))
        XCTAssertTrue(watched(on: true, off, starting, one, "Vera:Working,Work:Ready,above:1 working", ready) == (0, true))
        XCTAssertTrue(watched(on: false, ready, stopping) == (0, false))
        // What app 0.1.5 and later ones did: the other window, words that aren't true, and a step back.
        XCTAssertTrue(watched(on: false, ready, stopping, nil, off) == (1, true))
        XCTAssertTrue(watched(on: true, off, starting, "Vera:Not reachable,Work:Not reachable,above:None ready", ready) == (1, true))
        XCTAssertTrue(watched(on: true, off, "Vera:Checking…,Work:Checking…,above:Checking…", starting, ready) == (1, true))
        XCTAssertTrue(watched(on: true, off, starting, one, starting, ready) == (1, true))
        XCTAssertFalse(watched(on: false, ready, off).over) // "Turning off…" never showed.
        XCTAssertEqual(watched(on: true, ready).faults, 1)
    }

    func testNoInlineKeysOrUnboundedWaits() {
        for line in ["vm routerFile", "vm routerFile literal", "vm routerFile /tmp/key",
                     "vm serverFile /Users/bri/vmapp/private/router", "vm telegramFile ../token",
                     "vm routerFile /Users/bri/vmapp/private/router extra", "vm pasteCallback text",
                     "settings agentMailKey text", "setup emailKey text", "wait inf row=6",
                     "wait -1 row=15", "shot ../escape", "vm install unexpected",
                     "assert", "assert updateDisplay=unknown", "assert updateDisplay=clean extra"] {
            XCTAssertFalse(VMStory.accepts(line))
        }
        XCTAssertTrue(VMStory.accepts("vm routerFile /Users/bri/vmapp/private/router"))
        XCTAssertFalse(SignIn.acceptsAddress(URL(string: "http://127.0.0.1:47394/api/accounts/authorize?x")!))
        XCTAssertTrue(SignIn.acceptsAddress(URL(string: "http://127.0.0.1:47393/api/accounts/authorize?x")!))
    }

    func testLegacyRowRequiresTheMainWindowAndTheHostedOwner() {
        let model = AppModel(outside: AppOutside())
        model.background = .enabled
        let hosted = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)
        model.snapshot = hosted
        func legacy() -> Bool { VMStory.holds("updateRow", "legacy", on: model) }
        XCTAssertFalse(legacy())
        model.onboarding.termsAccepted = Onboarding.termsVersion
        model.onboarding.warningAccepted = Onboarding.warningVersion
        model.onboarding.setupCompleted = true
        for language in [Lang.en, .it] {
            model.lang = language
            XCTAssertTrue(legacy())
            XCTAssertFalse(VMStory.holds("updateRow", "legacy-offer", on: model))
            XCTAssertFalse(VMStory.holds("updateRow", "unknown", on: model))
            XCTAssertNil(VMStory.rowAction(model))
        }
        model.snapshot?.ownerIsOwnChild = false
        XCTAssertFalse(legacy())
        model.snapshot = hosted
        model.snapshot?.owner?.capabilities = ["unified_updates"]
        XCTAssertFalse(legacy())
        model.snapshot = Screenshots.snap(view: "off", desired: "stopped")
        XCTAssertFalse(legacy())
        XCTAssertTrue(VMStory.accepts("assert updateRow=legacy-offer"))
        XCTAssertFalse(VMStory.accepts("assert updateRow=legacy-offer extra"))
        XCTAssertEqual(VMStory.windowTitle(forShot: "legacy", pairing: nil), Flavor.appName)
    }

    func testV9RequiresManagedParentAndWaitingCancelForThisIntent() {
        let model = AppModel(outside: AppOutside())
        model.background = .enabled
        model.onboarding.termsAccepted = Onboarding.termsVersion
        model.onboarding.warningAccepted = Onboarding.warningVersion
        model.onboarding.setupCompleted = true
        var child = Screenshots.owner(task: true)
        child.version = "0.2.84"
        child.sequence = 9101
        child.capabilities = ["unified_updates"]
        let active: [String: Any] = ["id": "waiting", "waiting_for": "free", "steps": [
            ["kind": "cli", "state": "waiting"], ["kind": "app", "state": "wanted"]]]
        child.updates = OwnerUpdates.parse(["schema": 1, "generation": 0, "managed": true, "active": active] as [String: Any])
        model.snapshot = Screenshots.snap(view: "running", owner: child, own: true) { $0.ownerParentedHere = true }
        func row(_ value: String) -> Bool { VMStory.holds("updateRow", "v9-" + value, on: model) }
        for language in [Lang.en, .it] {
            model.lang = language
            XCTAssertTrue(row("managed"))
            XCTAssertTrue(row("waiting"))
            XCTAssertEqual(model.face.update?.button?.command, .cancel(id: "waiting"))
            for other in ["both", "partial", "done", "off", "saved", "installed", "unknown"] {
                XCTAssertFalse(row(other))
            }
        }
        model.snapshot?.ownerParentedHere = false
        XCTAssertFalse(row("waiting"))
        model.snapshot?.ownerParentedHere = true
        model.snapshot?.owner?.updates?.managed = false
        XCTAssertFalse(row("managed"))
        model.snapshot?.owner?.updates?.managed = true
        model.snapshot?.owner?.updates?.active?.waitingFor = nil
        XCTAssertFalse(row("waiting"))
        model.snapshot?.owner?.sequence = 9102
        XCTAssertFalse(row("managed"))
        model.snapshot = Screenshots.snap(view: "off", desired: "stopped")
        XCTAssertFalse(row("saved"))
        model.snapshot?.engineSubmissionID = "saved"
        XCTAssertTrue(row("saved"))
        XCTAssertFalse(row("off"))
    }

    func testV9CommandsAreClosedAndRequireThePhotographedSelection() throws {
        let model = AppModel(outside: AppOutside())
        for verb in ["v9HoldProviderTurn", "v9SubmitPhoneRequest", "v9WaitingObserved"] {
            XCTAssertTrue(VMStory.accepts("vm " + verb))
            XCTAssertFalse(VMStory.accepts("vm " + verb + " extra"))
            XCTAssertFalse(VMStory.perform("vm " + verb, on: model))
        }
        XCTAssertFalse(VMStory.accepts("assert updateRow=v9-done"))
        XCTAssertFalse(VMStory.accepts("assert updateRow=v9-both extra"))
        for (story, expected) in [("a_both", "both"), ("b_busy", "both"), ("d_off", "off"),
                                  ("e_partial", "both"), ("e_retry", "partial")] {
            let file = folder.appendingPathComponent("b7_9_v9" + story + ".lab")
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
            let presses = lines.indices.filter { lines[$0] == "answer yes installUpdate" }
            XCTAssertEqual(presses.count, 1)
            let press = try XCTUnwrap(presses.first)
            XCTAssertEqual(Array(lines[..<press].suffix(3)), ["vm showUpdateNotice", "shot v9-" + expected,
                                                             "assert updateRow=v9-" + expected])
        }
    }

    func testV9PhoneConsentPrecedesPairingAndOnlyThePhoneRequestsAnUpdate() throws {
        let file = folder.appendingPathComponent("b7_9_v9c_phone.lab")
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
        let scan = try XCTUnwrap(lines.firstIndex(of: "vm simulateScan"))
        XCTAssertEqual(Array(lines[..<scan].suffix(4)), ["wait 45 pairing=consent", "shot pairing-consent",
                                                         "vm iphoneContinue", "wait 120 pairing=code"])
        let submit = try XCTUnwrap(lines.firstIndex(of: "vm v9SubmitPhoneRequest"))
        XCTAssertTrue(lines[..<submit].contains("wait 180 pairing=paired"))
        XCTAssertEqual(lines.filter { $0 == "vm v9SubmitPhoneRequest" }.count, 1)
        XCTAssertFalse(lines.contains("answer yes installUpdate"))
        XCTAssertEqual(Array(lines[submit...].prefix(6)), ["vm v9SubmitPhoneRequest", "wait 60 updateRow=v9-waiting",
            "shot v9-waiting", "assert updateRow=v9-waiting", "vm v9WaitingObserved", "wait 210 guest=v9-resumed"])
    }

    func testV9StoriesRejectExtraInstallPathsAndOutOfOrderCommands() throws {
        let click = "answer yes installUpdate"
        let hold = "vm v9HoldProviderTurn", submit = "vm v9SubmitPhoneRequest", observed = "vm v9WaitingObserved"
        func install(_ row: String) -> [String] {
            ["vm showUpdateNotice", "shot v9-" + row, "assert updateRow=v9-" + row, click]
        }
        let waiting = ["wait 60 updateRow=v9-waiting", "shot v9-waiting", "assert updateRow=v9-waiting", observed]
        let managed = "wait 90 updateRow=v9-managed", offer = "wait 90 updateRow=v9-both"
        let busy = [managed, offer, "wait 20 updateRow=v9-both", hold, "wait 35 guest=v9-provider-busy"]
        let phone = [managed, "vm pairedDone", offer, "shot v9-phone", "assert updateRow=v9-both", submit]
        let expected: [String: [String]] = [
            "a_both": [managed, offer] + install("both"),
            "a_recover": ["wait 240 updateRow=v9-installed", "wait 120 updateRow=v9-done", "shot v9-done"],
            "b_busy": busy + install("both") + waiting,
            "c_phone": phone + waiting + ["wait 210 guest=v9-resumed", managed, "shot v9-resumed"],
            "d_off": ["wait 90 updateRow=v9-off"] + install("off"),
            "d_saved": ["wait 90 updateRow=v9-saved", "shot v9-saved"],
            "d_start": ["wait 90 updateRow=v9-saved", "wait 600 updateRow=v9-installed", "shot v9-installed"],
            "e_partial": [managed, offer] + install("both") + ["wait 120 updateRow=v9-partial", "shot v9-partial"],
            "e_retry": ["wait 120 updateRow=v9-installed", "wait 90 updateRow=v9-partial"] + install("partial")
        ]
        for (story, order) in expected {
            let file = folder.appendingPathComponent("b7_9_v9" + story + ".lab")
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            func valid(_ input: [String]) -> Bool {
                input.filter { line in
                    line.hasPrefix("vm v9") || line.hasPrefix("shot v9-") || line.contains("updateRow=") ||
                    line.contains("guest=v9-") ||
                    line == "vm pairedDone" || line == "vm showUpdateNotice" ||
                    line.hasSuffix(" installUpdate") || line == "vm installFromSettings" || line == "vm install"
                } == order
            }
            XCTAssertTrue(valid(lines), story)
            for extra in ["vm installFromSettings", "vm install", "press installUpdate", "banner installUpdate",
                          click, hold, submit, observed] {
                var changed = lines
                changed.insert(extra, at: lines.firstIndex(of: click) ?? lines.startIndex)
                XCTAssertFalse(valid(changed), "\(story) \(extra)")
            }
            for i in lines.indices where [hold, submit, observed, click].contains(lines[i]) {
                var doubled = lines
                doubled.insert(lines[i], at: i)
                XCTAssertFalse(valid(doubled), story)
                var early = lines
                early.remove(at: i)
                early.insert(lines[i], at: 0)
                XCTAssertFalse(valid(early), story)
            }
        }
    }

    func testLatestSkipsOnlyTheEmptyRenderedKeyPage() {
        let model = AppModel(outside: AppOutside())
        let line = "vm skipSetupRouterKey"
        XCTAssertFalse(VMStory.accepts(line + " extra"))
        XCTAssertFalse(VMStory.perform(line, on: model))
        model.setup = .provider(.key)
        model.settings.providers.status = ProviderStatus.parse(ProvidersTests.status())
        model.settings.providers.sheet = ProviderSheet(page: .openrouter, first: true)
        VMStory.vmRouterKeyMounted = false
        defer { VMStory.vmRouterKeyMounted = false }
        XCTAssertFalse(VMStory.perform(line, on: model))
        VMStory.vmRouterKeyMounted = true
        XCTAssertTrue(VMStory.perform(line, on: model))
        XCTAssertEqual(model.setup, .provider(.skipWarning))
        XCTAssertFalse(VMStory.perform(line, on: model))
    }

    func testSocketRecordDistinguishesBothUpgradePathsWithoutKeepingPayloads() {
        XCTAssertEqual(VMRun.vmSocketCategory(["type": "host_status"]), "host_status")
        XCTAssertEqual(VMRun.vmSocketCategory(["type": "upgrade_request", "token": "private"]), "upgrade_request")
        XCTAssertEqual(VMRun.vmSocketCategory(["type": "command", "line": "/upgrade check"]), "slash-upgrade")
        XCTAssertEqual(VMRun.vmSocketCategory(["type": "send", "text": "/upgrade"]), "slash-upgrade")
        XCTAssertEqual(VMRun.vmSocketCategory(["type": "phone", "text": "/UPGRADE"]), "slash-upgrade")
        XCTAssertEqual(VMRun.vmSocketCategory(["type": "private"]), "other")
    }

    func testLatestWaitsForTheSavedSetupServerToBeActive() {
        let model = AppModel(outside: AppOutside())
        model.setup = .provider(.details)
        model.settings.providers.sheet = ProviderSheet(page: .server, first: true)
        func active() -> Bool { VMStory.holds("provider", "setupServerActive", on: model) }
        func status(_ inUse: Bool) -> ProviderStatus? {
            ProviderStatus.parse(ProvidersTests.status(servers: [
                ["id": "srv-0123abcd", "name": "Guest", "model": "vm-model", "active": inUse]
            ], active: "local"))
        }
        model.settings.providers.status = status(true)
        XCTAssertFalse(active())
        model.settings.providers.sheet?.saved = true
        XCTAssertTrue(active())
        model.settings.providers.status = status(false)
        XCTAssertFalse(active())
        model.settings.providers.status = status(true)
        model.settings.providers.stale = true
        XCTAssertFalse(active())
    }

    func testInputRequiresAnOwnerOnlyRegularFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let link = file.appendingPathExtension("link")
        defer { try? FileManager.default.removeItem(at: link); try? FileManager.default.removeItem(at: file) }
        let value = UUID().uuidString
        try Data(value.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(VMStory.input(file.path), value)
        XCTAssertNil(VMStory.input(file.path, limit: 3))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertNil(VMStory.input(link.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertNil(VMStory.input(file.path))
    }

    func testTerminalCommandRequiresBothExactCommandsOnTheResultSheet() {
        let path = "/Users/bri/.local/bin/briglia"
        XCTAssertTrue(VMStory.accepts("vm terminalCommand"))
        XCTAssertFalse(VMStory.accepts("vm terminalCommand " + path))
        for language in [Lang.en, .it] {
            let sheet = Questions.leaveDone(L(language), path: path)
            XCTAssertEqual(VMStory.terminalCommand(sheet), path)
            XCTAssertNil(VMStory.terminalCommand(Questions.leaveDone(L(language), path: "/usr/local/bin/briglia")))
            let several = Questions.leaveDone(L(language), path: path, others: true)
            XCTAssertEqual(several.commands.map(\.line), [path + " daemon --all", path])
            var changed = sheet
            changed.commands[1].line = path + " chat"
            XCTAssertNil(VMStory.terminalCommand(changed))
            changed.commands = sheet.commands
            changed.commands[0].line = path
            XCTAssertNil(VMStory.terminalCommand(changed))
            changed.commands = []
            XCTAssertNil(VMStory.terminalCommand(changed))
            changed = sheet
            changed.action = .none
            XCTAssertNil(VMStory.terminalCommand(changed))
        }
    }

    func testRouterKeyPhotographRequiresOnlyTheMountedKeyField() throws {
        VMStory.vmRouterKeyMounted = false
        VMStory.vmRouterPickerMounted = false
        VMStory.vmRouterModelFieldMounted = false
        defer {
            VMStory.vmRouterKeyMounted = false
            VMStory.vmRouterPickerMounted = false
            VMStory.vmRouterModelFieldMounted = false
        }
        let model = AppModel(outside: AppOutside())
        model.setup = .provider(.key)
        model.settings.providers.status = ProviderStatus.parse(ProvidersTests.status())
        model.settings.providers.sheet = ProviderSheet(page: .openrouter, first: true)
        func check(_ expected: Bool, line: UInt = #line) {
            XCTAssertEqual(VMStory.holds("provider", "routerKeyRendered", on: model), expected, line: line)
            XCTAssertEqual(VMStory.canPhotograph(model, forShot: "openrouter-key"), expected, line: line)
        }
        XCTAssertTrue(VMStory.holds("provider", "ready", on: model))
        check(false)
        _ = try returnEvents(on: model.setup, providers: model.settings.providers) {
            XCTAssertTrue(VMStory.vmRouterKeyMounted)
            check(true)

            // Same mounted key and ready sheet, but either model control invalidates the shot.
            VMStory.vmRouterPickerMounted = true
            check(false)
            VMStory.vmRouterPickerMounted = false
            VMStory.vmRouterModelFieldMounted = true
            check(false)
            VMStory.vmRouterModelFieldMounted = false
            check(true)
            model.provider(.key("fixture"))
            check(false)
        }
    }

    func testV8RequiresMountedChooserEvenWithReadySheet() throws {
        VMStory.vmRouterDefault = nil
        defer { VMStory.vmRouterDefault = nil }
        let model = AppModel(outside: AppOutside())
        func rendered(_ value: String) -> Bool { VMStory.holds("provider", value, on: model) }

        // After the first save OpenRouter is already active, even before the chooser appears.
        model.setup = .provider(.choose)
        model.settings.providers.status = ProviderStatus.parse(ProvidersTests.status(rows: true, active: "openrouter"))
        model.settings.providers.sheet = ProviderSheet(first: true)
        XCTAssertTrue(VMStory.holds("provider", "ready", on: model))
        XCTAssertFalse(rendered("chooserRendered"))
        let events = try returnEvents(on: model.setup, providers: model.settings.providers) {
            XCTAssertTrue(rendered("chooserRendered"))
        }
        XCTAssertEqual(events, [.provider(.choose(.openrouter))])
    }

    func testSavedRouterIsSelectedOnlyOnTheReadySetupChooser() throws {
        VMStory.vmRouterDefault = nil
        defer { VMStory.vmRouterDefault = nil }
        XCTAssertTrue(VMStory.accepts("assert provider=routerSelected"))
        XCTAssertFalse(VMStory.accepts("assert provider=routerSelected extra"))
        let model = AppModel(outside: AppOutside())
        func selected() -> Bool { VMStory.holds("provider", "routerSelected", on: model) }
        model.settings.providers.status = ProviderStatus.parse(ProvidersTests.status(rows: true))
        model.settings.providers.sheet = ProviderSheet(first: true)
        XCTAssertFalse(selected())
        model.setup = .provider(.choose)
        XCTAssertFalse(VMStory.holds("provider", "chooserRendered", on: model))
        XCTAssertFalse(selected())
        // Same saved profile, same ready chooser, no default button.
        VMStory.vmRouterDefault = false
        XCTAssertTrue(VMStory.holds("provider", "chooserRendered", on: model))
        XCTAssertTrue(VMStory.holds("provider", "ready", on: model))
        XCTAssertFalse(selected())
        VMStory.vmRouterDefault = nil
        let events = try returnEvents(on: model.setup, providers: model.settings.providers) {
            XCTAssertTrue(selected())
        }
        XCTAssertEqual(events, [.provider(.choose(.openrouter))])
        VMStory.vmRouterDefault = true
        model.settings.providers.stale = true
        XCTAssertFalse(selected())
        model.settings.providers.stale = false
        model.settings.providers.status = ProviderStatus.parse(ProvidersTests.status())
        XCTAssertFalse(selected())
        model.settings.providers.status = ProviderStatus.parse(ProvidersTests.status(rows: true, active: "openrouter"))
        XCTAssertFalse(selected())
    }

    func testReinstallRequiresTheSameNamedServerInSettings() {
        let binding = "srv-0123abcd"
        let carrier: [String: Any] = ["configured": true, "model": "vm-model", "endpoint": "http://127.0.0.1:47393/v1"]
        func matches(_ id: String?, model: String = "vm-model") -> Bool {
            var providers: [String: Any] = ["active": "local", "profiles": ["local": carrier]]
            if let id {
                providers["active_server"] = id
                providers["servers"] = [["id": id, "model": model, "active": true, "keyed": false] as [String: Any]]
            }
            let status = ProviderStatus.parse(["ok": true, "providers": providers])
            return VMStory.localActive(status, binding: binding)
        }
        XCTAssertTrue(matches(binding))
        XCTAssertFalse(matches(nil))
        XCTAssertFalse(matches("srv-ffffffff"))
        XCTAssertFalse(matches(binding, model: "changed"))
    }

    func testInstallAndProviderActionsRequireTheirScreens() {
        let model = AppModel(outside: AppOutside())
        XCTAssertFalse(VMStory.perform("vm install", on: model))
        XCTAssertFalse(VMStory.perform("vm repair", on: model))
        XCTAssertFalse(VMStory.perform("vm showUpdateNotice", on: model))
        XCTAssertFalse(VMStory.perform("vm simulateScan", on: model))
        XCTAssertFalse(VMStory.perform("vm iphoneContinue", on: model))
        XCTAssertEqual(VMStory.pairingState(.iphoneConsent), "consent")
        XCTAssertFalse(VMStory.perform("vm telegramStart", on: model))
        XCTAssertFalse(VMStory.perform("vm telegramAccept", on: model))
        XCTAssertFalse(VMStory.perform("vm newCode", on: model))
        XCTAssertFalse(VMStory.perform("vm pasteCallback", on: model))
        XCTAssertFalse(VMStory.perform("vm stopUsingApp", on: model))
        XCTAssertFalse(VMStory.perform("vm details", on: model))
        model.setup = .fullAccess(found: .installed(version: "0.2.80-dev"), understood: true)
        XCTAssertFalse(VMStory.holds("found", "install", on: model))
        XCTAssertTrue(VMStory.holds("found", "installed", on: model))
        XCTAssertFalse(VMStory.perform("vm install", on: model))
        model.setup = .installing(.init(problem: "interrupted"))
        XCTAssertTrue(VMStory.holds("install", "interrupted", on: model))
        XCTAssertTrue(VMStory.perform("vm details", on: model))
        guard case .installing(let screen) = model.setup else { return XCTFail("lost Installing") }
        XCTAssertTrue(screen.showDetails)
        XCTAssertFalse(VMStory.perform("vm tryAgain", on: model))
        model.settings.providers.status = ProviderStatus.parse(ProvidersTests.status())
        XCTAssertTrue(VMStory.perform("vm providerAdd", on: model))
        XCTAssertTrue(VMStory.perform("vm server", on: model))
        XCTAssertEqual(model.settings.providers.sheet?.serverAddress, "http://127.0.0.1:47393/v1")
        XCTAssertFalse(VMStory.perform("vm chatgpt", on: model))
        model.provider(.key(UUID().uuidString))
        XCTAssertFalse(VMStory.canPhotograph(model, forShot: "settings-provider"))
        XCTAssertTrue(VMStory.perform("vm providerClose", on: model))
        XCTAssertTrue(VMStory.canPhotograph(model, forShot: "settings-provider"))
        XCTAssertEqual(VMStory.pairingState(.iphonePaired(name: "Sim")), "paired")
        XCTAssertEqual(VMStory.pairingState(.telegram(.candidate(bot: nil, name: "Guest"))), "candidate")
    }
}

extension UpdateWindowTests {
    func testVMStoryV9OneOffClickExcludesSecondClickAndSettingsInstall() async throws {
        var outside = AppOutside()
        var sent = [HostRequest]()
        outside.send = { request, reply in sent.append(request); reply(nil) }
        let w = world(outside: outside)
        let m = try await offering(w)
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        m.background = .enabled
        var off = Screenshots.snap(view: "off", desired: "stopped")
        off.installationID = "installation"
        m.take(off)
        XCTAssertTrue(VMStory.holds("updateRow", "v9-off", on: m))
        let shown = m.updateSelection
        let request = try XCTUnwrap(shown.request)
        XCTAssertEqual(VMStory.rowAction(m), .update(.install(digest: Self.digest, selection: shown)))
        XCTAssertEqual(m.settings.updateRow(m.l)?.button?.command, .install(digest: Self.digest, selection: shown))
        let first = m.installUpdate(Self.digest, displayed: shown)
        XCTAssertNil(VMStory.rowAction(m))
        XCTAssertFalse(VMStory.perform("vm installFromSettings", on: m))
        let repeated = await m.installUpdate(Self.digest, displayed: shown).value
        XCTAssertEqual(repeated, .busy)
        _ = await first.value
        XCTAssertEqual(sent.filter { $0 == request }.count, 1)
        XCTAssertTrue(w.stages.staged.isEmpty)
    }

    func testVMStoryV9RejectsWrongPhaseOnValidOfferAndWaitingRows() async throws {
        let w = world()
        let m = try await offering(w)
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        m.background = .enabled
        var child = Screenshots.owner(phones: [])
        child.version = "0.2.84"
        child.sequence = 9101
        child.capabilities = ["unified_updates"]
        let cli: [String: Any] = ["check": "ok", "eligible": true, "checked_at": 1_796_650_000,
                                  "latest": ["version": "0.2.85", "sequence": 9102] as [String: Any]]
        child.updates = OwnerUpdates.parse(["schema": 1, "managed": true, "generation": 0, "active": NSNull(),
                                             "token": "selection", "cli": cli] as [String: Any])
        m.take(Screenshots.snap(view: "running", owner: child, own: true) { $0.ownerParentedHere = true })
        XCTAssertTrue(VMStory.holds("updateRow", "v9-both", on: m))
        XCTAssertEqual(m.settings.updateRow(m.l)?.button?.command, m.face.update?.button?.command)
        var writes = [String]()
        func perform(_ line: String) -> Bool {
            VMStory.perform(line, on: m, v9Write: { writes.append($0); return true })
        }
        XCTAssertFalse(perform("vm v9WaitingObserved"))
        XCTAssertFalse(perform("vm v9SubmitPhoneRequest"))
        XCTAssertTrue(perform("vm v9HoldProviderTurn"))
        m.snapshot?.owner?.phonesPaired = 1
        XCTAssertTrue(perform("vm v9SubmitPhoneRequest"))
        XCTAssertEqual(writes, ["v9-hold", "v9-submit"])
        let displayed = try XCTUnwrap(VMStory.rowAction(m))
        let active: [String: Any] = ["id": "request", "waiting_for": "free", "steps": [
            ["kind": "cli", "state": "waiting"], ["kind": "app", "state": "wanted"]]]
        child.phonesPaired = 1
        child.updates = OwnerUpdates.parse(["schema": 1, "generation": 0, "managed": true, "active": active] as [String: Any])
        m.take(Screenshots.snap(view: "running", owner: child, own: true) { $0.ownerParentedHere = true })
        XCTAssertTrue(VMStory.holds("updateRow", "v9-waiting", on: m))
        XCTAssertEqual(m.settings.updateRow(m.l)?.button?.command, .cancel(id: "request"))
        XCTAssertNotEqual(VMStory.rowAction(m), displayed)
        XCTAssertNil(VMStory.rowAction(m))
        for line in ["vm v9HoldProviderTurn", "vm v9SubmitPhoneRequest", "vm showUpdateNotice", "vm installFromSettings"] {
            XCTAssertFalse(perform(line), line)
        }
        XCTAssertTrue(perform("vm v9WaitingObserved"))
        XCTAssertEqual(writes, ["v9-hold", "v9-submit", "v9-observed"])
    }

    func testVMStoryLegacyOfferNeedsTheCurrentAppOnlyButton() async throws {
        var outside = AppOutside()
        outside.background = { .enabled }
        let w = world(outside: outside)
        let m = w.model
        m.background = .enabled
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        m.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true)
        _ = try await offering(w)
        func offered() -> Bool { VMStory.holds("updateRow", "legacy-offer", on: m) }
        XCTAssertTrue(offered())
        XCTAssertFalse(VMStory.holds("updateRow", "legacy", on: m))
        XCTAssertNil(m.updateSelection.request)
        m.snapshot?.ownerIsOwnChild = false
        XCTAssertNotNil(VMStory.rowAction(m))
        XCTAssertFalse(offered())
        m.snapshot?.ownerIsOwnChild = true
        m.question = Questions.updateFailed(m.l)
        XCTAssertFalse(offered())
        m.question = nil
        XCTAssertTrue(offered())
        m.updateLater(serial: try XCTUnwrap(m.updateNotice?.serial))
        XCTAssertFalse(offered())
    }

    func testVMStoryCachedOffCannotProveTheRestoredStarterAnswers() async throws {
        @MainActor final class Peer {
            var reply: HostReply?
            var calls = 0
            func answer() -> HostReply? { calls += 1; return reply }
        }
        let peer = Peer()
        let hash = String(repeating: "a", count: 40)
        let expected = Flavor.peerRequirement(identifier: Flavor.hostLabel) + " and cdhash H\"\(hash)\""
        var o = AppOutside()
        o.background = { .enabled }
        o.updateRequest = { requirement, request in
            XCTAssertEqual(requirement, expected)
            XCTAssertEqual(request, .snapshot)
            return await peer.answer()
        }
        let m = world(outside: o).model
        let journal = UpdateTransactionFile.url(m.installPaths)
        defer { try? FileManager.default.removeItem(at: m.supportFolder) }
        let previous = UpdateTransaction.Build(appCDHash: String(repeating: "d", count: 40), starterCDHash: hash,
                                               version: Flavor.releaseVersion, sequence: Flavor.releaseSequence)
        let new = UpdateTransaction.Build(appCDHash: String(repeating: "b", count: 40),
                                          starterCDHash: String(repeating: "c", count: 40), version: "1.0.2", sequence: 2)
        var t = UpdateTransaction(txn: "rollback", previous: previous, new: new, installed: "/app", other: "/other",
                                  phase: .rolledBack, started: Self.t0, swapBacks: 1, restoreStarter: true)
        XCTAssertTrue(JSONFile.write(t, to: journal))
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        var off = Snapshot.empty(at: 1)
        off.view = "off"
        off.observed = true
        off.starter = "displaced"
        m.take(off)
        m.refreshBackground()
        m.startUpdates()
        try await settle { VMStory.holds("updateCheck", "ready", on: m) }
        XCTAssertFalse(m.needsSetup)
        XCTAssertEqual(m.face.row, "15")

        off.starter = "restored"
        peer.reply = HostReply(code: "ok", snapshot: off)
        let early = await VMStory.restoredStarterIsOff(on: m)
        XCTAssertFalse(early)
        XCTAssertEqual(peer.calls, 0)
        t.restoreStarter = nil
        XCTAssertTrue(JSONFile.write(t, to: journal))

        var starting = off
        starting.view = "starting"
        var busy = off
        busy.leaseHeld = true
        let unusable: [HostReply?] = [nil, HostReply(code: "ok"), HostReply(code: "error", snapshot: off),
                                     HostReply(code: "ok", snapshot: starting), HostReply(code: "ok", snapshot: busy)]
        for reply in unusable {
            peer.reply = reply
            let accepted = await VMStory.restoredStarterIsOff(on: m)
            XCTAssertFalse(accepted)
            XCTAssertEqual(m.face.row, "15")
        }
        peer.reply = HostReply(code: "ok", snapshot: off)
        let accepted = await VMStory.restoredStarterIsOff(on: m)
        XCTAssertTrue(accepted)
        peer.reply = nil
        let reused = await VMStory.restoredStarterIsOff(on: m)
        XCTAssertFalse(reused)
        XCTAssertEqual(peer.calls, unusable.count + 2)
    }

    func testVMStoryRecoveryRechecksAfterTheStarterSupersedesLaunch() async throws {
        let switched = Switch()
        let w = world { updates in
            updates.windowPass = { _ in switched.on ? .done : .waiting }
        }
        let m = w.model
        XCTAssertFalse(VMStory.holds("updateCheck", "ready", on: m))
        m.startUpdates()
        try await settle { m.updateNotice != nil && !m.updateChecking }
        XCTAssertTrue(m.settings.updateInstalling)
        XCTAssertFalse(VMStory.holds("updateCheck", "ready", on: m))
        XCTAssertFalse(VMStory.holds("updateDisplay", "clean", on: m))

        let starter = publishElsewhere(w, Self.upToDate())
        switched.on = true
        w.clock.now = Self.t0.addingTimeInterval(6)
        try await settle { m.poll(); return m.settings.update == starter && !m.settings.updateInstalling }
        XCTAssertEqual(m.settings.update, starter)
        XCTAssertFalse(VMStory.holds("notice", "up_to_date", on: m))
        XCTAssertTrue(VMStory.holds("updateCheck", "ready", on: m))
        XCTAssertTrue(VMStory.holds("updateDisplay", "clean", on: m))
        XCTAssertEqual(w.checks.bound, [nil])

        w.checks.hold = true
        XCTAssertTrue(VMStory.perform("vm checkForUpdates", on: m))
        try await settle { w.checks.waiting == 1 }
        XCTAssertFalse(VMStory.holds("updateCheck", "ready", on: m))
        XCTAssertFalse(VMStory.holds("notice", "up_to_date", on: m))
        w.checks.release()
        try await settle { !m.updateChecking }
        XCTAssertEqual(m.vmCheckAttempt, 2)
        XCTAssertGreaterThan(try XCTUnwrap(m.settings.update?.serial), starter.serial)
        XCTAssertTrue(VMStory.holds("notice", "up_to_date", on: m))
        XCTAssertFalse(VMStory.holds("updateDisplay", "clean", on: m), "too late after Check now")
    }

    func testVMStoryRecoveryRejectsStaleSettingsEvenWithoutAFooterOffer() async throws {
        let w = world()
        let m = w.model
        _ = w.records.update { $0.releaseFloor = 2 }
        m.startUpdates()
        try await settle { VMStory.holds("updateCheck", "ready", on: m) }
        XCTAssertTrue(VMStory.holds("updateDisplay", "clean", on: m))
        let fresh = try XCTUnwrap(m.settings.update)
        m.settings.update?.checkedAt = Self.t0.addingTimeInterval(-60)
        XCTAssertFalse(VMStory.holds("updateDisplay", "clean", on: m))
        m.settings.update = fresh
        m.settings.updateOffered = "1.0.2"
        XCTAssertFalse(VMStory.holds("updateDisplay", "clean", on: m))
        m.settings.updateOffered = nil
        m.settings.updateDigest = Self.digest
        XCTAssertFalse(VMStory.holds("updateDisplay", "clean", on: m))
        m.settings.updateDigest = nil

        checkCardOffer(m, visible: false)
        m.settings.unified?.digest = Self.digest
        checkCardOffer(m, visible: true)
        XCTAssertNil(m.face.update)
        XCTAssertNil(m.settings.updateOffered)
        XCTAssertNil(m.settings.updateDigest)
        XCTAssertFalse(VMStory.holds("updateDisplay", "clean", on: m), "stale card action alone")
        m.settings.unified?.digest = nil
        checkCardOffer(m, visible: false)
        XCTAssertTrue(VMStory.holds("updateDisplay", "clean", on: m))

        let before = Self.t0.addingTimeInterval(-60)
        let old = publishElsewhere(w, Self.upToDate(at: before))
        m.poll()
        try await settle { m.settings.update == old }
        XCTAssertEqual(m.settings.update, old)
        XCTAssertFalse(VMStory.holds("updateDisplay", "clean", on: m), "new ticket with a pre-launch time")
        for sequence in [1, 2] {
            let installed = publishElsewhere(w, Self.offer("1.0.\(sequence)", sequence: sequence, at: before))
            m.poll()
            try await settle { m.updateNotice == installed }
            XCTAssertEqual(m.updateNotice, installed)
            XCTAssertNil(m.face.updateAction)
            XCTAssertNil(m.settings.update)
            XCTAssertTrue(VMStory.holds("updateDisplay", "clean", on: m))
            m.settings.update = installed
            XCTAssertFalse(VMStory.holds("updateDisplay", "clean", on: m))
        }
        m.settings.update = fresh
        XCTAssertFalse(VMStory.holds("updateDisplay", "clean", on: m), "unrelated result")
        XCTAssertEqual(w.checks.bound, [nil])
    }

    func testVMStoryNeedsTheWindowsOwnNewlyPublishedCheck() async throws {
        let gate = Gate()
        let w = world(change: { updates in
            let view = updates.view
            updates.view = { gate.pass(); return view() }
        })
        let m = w.model
        let previous = publishElsewhere(w, Self.upToDate())
        gate.arm()
        w.checks.hold = true
        m.startUpdates()
        try await settle { m.updateNotice != nil }
        XCTAssertFalse(m.updateChecking)
        XCTAssertEqual(m.updateNotice?.serial, previous.serial)
        XCTAssertFalse(VMStory.holds("notice", "up_to_date", on: m))
        gate.open()
        try await settle { w.checks.waiting == 1 }
        XCTAssertEqual(m.updateNotice?.serial, previous.serial)
        XCTAssertFalse(VMStory.holds("notice", "up_to_date", on: m))
        w.checks.release()
        try await settle { !m.updateChecking }
        XCTAssertTrue(VMStory.holds("notice", "up_to_date", on: m))
        let first = try XCTUnwrap(m.updateNotice?.serial)
        XCTAssertEqual(m.vmCheckAttempt, 1)
        XCTAssertGreaterThan(first, previous.serial)
        XCTAssertTrue(VMStory.perform("vm checkForUpdates", on: m))
        XCTAssertFalse(VMStory.holds("notice", "up_to_date", on: m))
        try await settle { !m.updateChecking }
        XCTAssertTrue(VMStory.holds("notice", "up_to_date", on: m))
        XCTAssertGreaterThan(try XCTUnwrap(m.updateNotice?.serial), first)
        XCTAssertEqual(m.vmCheckAttempt, 2)

        w.checks.hold = true
        XCTAssertTrue(VMStory.perform("vm checkForUpdates", on: m))
        try await settle { w.checks.waiting == 1 }
        let other = publishElsewhere(w, Self.upToDate())
        w.checks.release()
        try await settle { !m.updateChecking }
        XCTAssertEqual(m.updateNotice?.serial, other.serial)
        XCTAssertFalse(VMStory.holds("notice", "up_to_date", on: m))
    }

    func testVMStoryRejectsAReusedTicketEvenIfPublicationReportsSuccess() async throws {
        let w = world(change: { $0.ticket = { 1 } })
        let m = w.model
        let previous = publishElsewhere(w, Self.upToDate())
        XCTAssertEqual(previous.serial, 1)
        m.startUpdates()
        try await settle { !w.checks.bound.isEmpty && !m.updateChecking }
        XCTAssertEqual(w.checks.bound.count, 1)
        XCTAssertFalse(m.settings.updateCouldNotCheck)
        XCTAssertFalse(VMStory.holds("notice", "up_to_date", on: m))
    }

    func testVMStoryRejectsMissingTicketAndFailedPublicationEvenWithAnIdenticalNotice() async throws {
        for missingTicket in [true, false] {
            let fail = Switch()
            let w = world(change: { updates in
                let ticket = updates.ticket, publish = updates.publish
                updates.ticket = { fail.on && missingTicket ? nil : ticket() }
                updates.publish = { fail.on ? .failed : publish($0) }
            })
            let m = w.model
            let baseline = publishElsewhere(w, Self.upToDate())
            fail.on = true
            m.startUpdates()
            try await settle { m.settings.updateCouldNotCheck }
            XCTAssertTrue(m.settings.updateCouldNotCheck)
            XCTAssertEqual(m.updateNotice?.serial, baseline.serial)
            XCTAssertFalse(VMStory.holds("notice", "up_to_date", on: m))
            fail.on = false
            XCTAssertTrue(VMStory.perform("vm checkForUpdates", on: m))
            try await settle { !m.updateChecking }
            XCTAssertTrue(VMStory.holds("notice", "up_to_date", on: m))
            fail.on = true
            XCTAssertTrue(VMStory.perform("vm checkForUpdates", on: m))
            try await settle { !m.updateChecking }
            XCTAssertTrue(m.settings.updateCouldNotCheck)
            XCTAssertFalse(VMStory.holds("notice", "up_to_date", on: m))
        }
    }

    func testVMStorySettingsButtonRechecksTheOfferedDigest() async throws {
        let w = world()
        let m = try await offering(w)
        XCTAssertTrue(VMStory.perform("vm installFromSettings", on: m))
        try await settle { w.checks.bound.last == Self.digest && !m.updateInstalling }
        XCTAssertEqual(w.checks.bound.last, Self.digest)
        w.checks.answer = { _ in Self.upToDate() }
        XCTAssertTrue(VMStory.perform("vm checkForUpdates", on: m))
        try await settle { VMStory.holds("notice", "up_to_date", on: m) }
        XCTAssertFalse(VMStory.perform("vm showUpdateNotice", on: m))
        XCTAssertFalse(VMStory.perform("vm installFromSettings", on: m))
    }

    func testVMStoryV9OffersAndSettlementFollowTheSameInstallation() async throws {
        let w = world()
        let m = try await offering(w)
        m.onboarding.termsAccepted = Onboarding.termsVersion
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.onboarding.setupCompleted = true
        m.background = .enabled
        func row(_ value: String) -> Bool { VMStory.holds("updateRow", "v9-" + value, on: m) }
        m.snapshot = Screenshots.snap(view: "off", desired: "stopped")
        XCTAssertFalse(row("off"))
        m.snapshot?.installationID = "installation"
        XCTAssertTrue(row("off"))
        XCTAssertFalse(row("both"))
        var child = Screenshots.owner()
        child.version = "0.2.84"
        child.sequence = 9101
        child.capabilities = ["unified_updates"]
        let latest: [String: Any] = ["version": "0.2.85", "sequence": 9102]
        let cli: [String: Any] = ["check": "ok", "eligible": true, "latest": latest, "checked_at": 1_796_650_000]
        child.updates = OwnerUpdates.parse(["schema": 1, "managed": true, "generation": 0, "active": NSNull(),
                                             "token": "selection", "cli": cli] as [String: Any])
        m.snapshot = Screenshots.snap(view: "running", owner: child, own: true) { $0.ownerParentedHere = true }
        XCTAssertTrue(row("both"))
        m.snapshot?.owner?.updates?.cli?.eligible = false
        XCTAssertFalse(row("both"))
        m.snapshot?.owner?.updates?.cli?.eligible = true
        m.snapshot?.owner?.version = "0.2.85"
        m.snapshot?.owner?.sequence = 9102
        XCTAssertTrue(row("installed"))
        XCTAssertFalse(row("both"))
        XCTAssertFalse(row("partial"))
        let a = try XCTUnwrap(m.snapshot?.adoption)
        func settleIntent(_ failed: Bool) throws {
            let steps = [["kind": "cli", "state": "done", "outcome": "done"],
                         ["kind": "app", "state": failed ? "failed" : "done", "outcome": failed ? "rolled_back" : "done"]]
            let body: [String: Any] = ["id": "request", "steps": steps, "updated": 1_796_650_000,
                                       "outcome": failed ? "partial" : "done"]
            let intent = try XCTUnwrap(OwnerUpdates.Intent.parse(body))
            m.snapshot?.updateSettlement = UpdateSettlement(executable: a.executable, dataRoot: a.dataRoot,
                                                           generation: 0, intent: intent)
        }
        try settleIntent(true)
        XCTAssertTrue(row("partial"))
        XCTAssertFalse(row("done"))
        m.snapshot?.owner?.updates?.generation = 1
        XCTAssertFalse(row("partial"))
        m.snapshot?.owner?.updates?.generation = 0
        try settleIntent(false)
        XCTAssertFalse(row("done"))
        w.checks.answer = { _ in Self.upToDate() }
        m.checkForUpdates()
        try await settle { !m.updateChecking }
        XCTAssertTrue(row("done"))
        XCTAssertFalse(row("partial"))
    }

    func testVMStoryNoticeUsesCurrentOfferAndLaterHidesIt() async throws {
        let w = world()
        let m = try await offering(w)
        XCTAssertTrue(VMStory.holds("offer", "1.0.2", on: m))
        XCTAssertFalse(VMStory.holds("updateDisplay", "clean", on: m))
        XCTAssertTrue(VMStory.perform("vm showUpdateNotice", on: m))
        XCTAssertNil(m.question)
        XCTAssertTrue(VMStory.holds("action", "installUpdate", on: m))
        XCTAssertEqual(VMStory.rowAction(m), .update(.install(digest: Self.digest, selection: m.updateSelection)))
        checkCardOffer(m, visible: true)
        m.updateLater(serial: try XCTUnwrap(m.updateNotice?.serial))
        XCTAssertNil(VMStory.rowAction(m))
        checkCardOffer(m, visible: false)
        XCTAssertFalse(VMStory.perform("vm installFromSettings", on: m))
    }
}
#endif
