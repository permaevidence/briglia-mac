#if DRIVER
import AppKit
import Darwin
import HostKit

/// The VM vocabulary is deliberately closed. Never echo a rejected line or file contents.
@MainActor
public enum VMStory {
    static var vmRouterKeyMounted = false
    static var vmRouterPickerMounted = false
    static var vmRouterModelFieldMounted = false
    // nil until the setup choice appears. A rendered false must fail immediately.
    static var vmRouterDefault: Bool?

    public static func accepts(_ line: String) -> Bool {
        let words = line.split(separator: " ").map(String.init)
        guard let command = words.first, words.joined(separator: " ") == line else { return false }
        let name = words.dropFirst().first ?? ""
        switch command {
        case "quit": return words.count == 1
        case "assert": return words == ["assert", "updateDisplay=clean"] || words == ["assert", "provider=routerSelected"]
            || words == ["assert", "updateRow=legacy-offer"]
            || (words.count == 2 && ["updateRow=v9-both", "updateRow=v9-off", "updateRow=v9-partial",
                                       "updateRow=v9-waiting"].contains(name))
        case "wait": return words.count == 3 && seconds(name) && words[2].contains("=")
        case "hold": return words.count == 3 && seconds(name) && ["form", "page", "tiles"].contains { words[2].hasPrefix($0 + "=") }
        case "power": return words.count == 3 && seconds(name) && ["stop", "start"].contains(words[2])
        case "sleep": return words.count == 2 && seconds(name)
        case "shot": return words.count == 2 && LabPaths.plainName(name)
        case "answer": return words == ["answer", "no"] || (words.count == 3 && name == "yes")
        case "press", "banner": return words.count == 2
        case "settings": return words.count == 2 && (SettingsPane(rawValue: name) != nil ||
            ["open", "keepAwakeOff", "keepAwakeOn"].contains(name))
        case "setup":
            if name == "keepAwake" { return words.count == 3 && ["on", "off"].contains(words[2]) }
            return words.count == 2 && ["acceptTerms", "understood", "next", "back", "lessAccess", "lessAccessConfirmed",
                "assistantSave", "assistantSkip", "emailSkip", "moveNow", "moveWhenIdle", "notNow", "finish"].contains(name)
        case "vm": return allowed(Array(words.dropFirst()))
        default: return false
        }
    }

    private static func seconds(_ word: String) -> Bool {
        guard let value = Double(word) else { return false }
        return value > 0 && value <= 1800
    }

    private static func allowed(_ args: [String]) -> Bool {
        guard let verb = args.first else { return false }
        if vmAssistantAccepts(args) { return true }
        if args.count == 2 {
            switch verb {
            case "routerFile": return args[1] == VMRun.root.appendingPathComponent("router").path
            case "telegramFile": return args[1] == VMRun.root.appendingPathComponent("telegram").path
            case "serverFile": return args[1] == VMRun.root.appendingPathComponent("server").path
            default: return false
            }
        }
        return args.count == 1 && [
            "v9HoldProviderTurn", "v9SubmitPhoneRequest", "v9WaitingObserved",
            "checkForUpdates", "showUpdateNotice", "installFromSettings", "copyCommand", "checkAgain",
            "install", "repair", "tryAgain", "details", "providerAdd", "providerClose", "openrouter", "skipSetupRouterKey",
            "server", "serverModels", "serverSave", "routerSave", "chatgpt", "signIn", "cancelSignIn",
            "cancelEarlier", "pasteCallback", "voiceKey", "interruptChild", "pair", "iphone", "iphoneContinue", "simulateScan",
            "newCode", "pairedDone", "telegram", "telegramBegin", "telegramStart", "telegramAccept", "telegramReject",
            "telegramWait", "stopUsingApp", "terminalCommand"
        ].contains(verb)
    }

    static func input(_ path: String, limit: Int = 500) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
              st.st_mode & 0o077 == 0, st.st_size > 0, st.st_size <= limit else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(st.st_size))
        let count = buffer.count
        guard read(fd, &buffer, count) == count, buffer.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return String(decoding: buffer, as: UTF8.self)
    }

    public static func refusedIssuer(_ url: URL) -> Bool {
        guard url.absoluteString.hasPrefix("http://127.0.0.1:47393/api/accounts/authorize?") else { return false }
        // The guest fake browser consumes this privately. Never put it in a story or report.
        return savePrivate(url.absoluteString, "authorize")
    }

    private static func savePrivate(_ value: String, _ file: String) -> Bool {
        do {
            try Data(value.utf8).write(to: VMRun.root.appendingPathComponent(file), options: .atomic)
            return true
        } catch { return false }
    }

    public static func canPhotograph(_ model: AppModel, forShot name: String) -> Bool {
        if name == "openrouter-key", !holds("provider", "routerKeyRendered", on: model) { return false }
        let sheet = model.settings.providers.sheet
        return sheet?.key.isEmpty != false && sheet?.signIn.paste.isEmpty != false && model.telegramToken.isEmpty
    }

    /// Only this exact shot may target Pairing, and only before Continue can request a code.
    public static func windowTitle(forShot name: String, pairing: PairingScreen?) -> String? {
        if name == "pairing-consent" {
            return pairing == .iphoneConsent ? Flavor.appName + " Pairing" : nil
        }
        return name.hasPrefix("settings") ? Flavor.appName + " Settings" : Flavor.appName
    }

    static func terminalCommand(_ question: Question?) -> String? {
        guard let question, question.action == .leaveQuit else { return nil }
        let path = "/Users/bri/.local/bin/briglia"
        return question.commands.map(\.line) == [path + " daemon", path] ? path : nil
    }

    /// Existing driver stories pause to photograph the offer before clicking.
    /// No question is opened and the driver never reconstructs a selection.
    public static func rowAction(_ model: AppModel) -> Action? {
        guard model.question == nil, let button = model.face.update?.button, !button.disabled,
              case .install = button.command else { return nil }
        return .update(button.command)
    }

    public static func perform(_ line: String, on model: AppModel) -> Bool {
        perform(line, on: model, v9Write: { savePrivate("", $0) })
    }

    static func perform(_ line: String, on model: AppModel, v9Write: (String) -> Bool) -> Bool {
        guard accepts(line), line.hasPrefix("vm "), !model.placing else { return false }
        let args = line.split(separator: " ").dropFirst().map(String.init)
        let sheet = model.settings.providers.sheet
        let pairing = model.pairingScreen
        switch args[0] {
        case "v9HoldProviderTurn", "v9SubmitPhoneRequest", "v9WaitingObserved":
            let observed = args[0] == "v9WaitingObserved"
            guard holds("updateRow", observed ? "v9-waiting" : "v9-both", on: model) else { return false }
            if args[0] == "v9SubmitPhoneRequest" && model.snapshot?.owner?.phonesPaired != 1 { return false }
            let file = observed ? "v9-observed" : (args[0] == "v9HoldProviderTurn" ? "v9-hold" : "v9-submit")
            return v9Write(file)
        case "checkForUpdates":
            guard !model.updateChecking, !model.settings.updateInstalling else { return false }
            model.settings(.checkForUpdates)
            return model.updateChecking
        case "showUpdateNotice":
            return rowAction(model) != nil
        case "installFromSettings":
            guard let digest = model.settings.updateDigest, model.updateOffered()?.digest == digest,
                  let button = model.settings.updateRow(model.l)?.button, !button.disabled,
                  case .install(let shown, _) = button.command, digest == shown else { return false }
            model.settings(button.command.event)
        case "copyCommand":
            guard case .reinstall(let r) = model.setup else { return false }
            model.setup(.copyCommand)
            return NSPasteboard.general.string(forType: .string) == r.command
        case "checkAgain":
            guard case .reinstall(let r) = model.setup, r.copied, !r.checking else { return false }
            model.setup(.checkAgain)
        case "install":
            guard case .fullAccess(let found, true) = model.setup, found.canContinue else { return false }
            switch found { case .install, .resume: model.setup(.install); default: return false }
        case "repair", "tryAgain":
            guard case .installing(let i) = model.setup, !i.running, i.problem != nil,
                  (i.problem == "interrupted") == (args[0] == "repair") else { return false }
            model.setup(args[0] == "repair" ? .repair : .tryAgain)
        case "details":
            switch model.setup {
            case .installing, .reinstall: model.setup(.toggleDetails)
            default: return false
            }
        case "providerAdd":
            guard !model.providerChangeBlocked, sheet == nil else { return false }
            model.provider(.add)
        case "providerClose":
            guard sheet?.busy == false else { return false }
            model.provider(.close)
        case "skipSetupRouterKey":
            guard holds("provider", "routerKeyRendered", on: model) else { return false }
            model.setup(.skipOpenRouter)
            return model.setup == .provider(.skipWarning)
        case "chatgpt", "server", "openrouter":
            guard sheet?.page == .choose else { return false }
            model.provider(.choose(args[0] == "chatgpt" ? .chatgpt : args[0] == "server" ? .server : .openrouter))
            if args[0] == "server" {
                model.provider(.serverName("Guest"))
                model.provider(.serverAddress("http://127.0.0.1:47393/v1"))
                model.provider(.model("vm-model"))
            }
        case "routerFile", "serverFile":
            guard sheet?.page == (args[0] == "routerFile" ? .openrouter : .server),
                  sheet?.busy == false, let key = input(args[1]) else { return false }
            guard !FileManager.default.fileExists(atPath: VMRun.root.appendingPathComponent("telegram-probe").path)
            else { return false }
            model.provider(.key(key))
            return model.settings.providers.sheet?.key == key
        case "serverModels", "serverSave":
            guard sheet?.page == .server else { return false }
            model.provider(args[0] == "serverSave" ? .saveServer : .lookForModels)
        case "routerSave":
            guard sheet?.page == .openrouter, sheet?.key.isEmpty == false else { return false }
            model.provider(.saveOpenRouter)
        case "signIn":
            guard sheet?.page == .chatgpt, !model.providerChangeBlocked else { return false }
            model.provider(.signIn)
        case "cancelSignIn":
            guard sheet?.signIn.phase == "waiting" else { return false }
            model.provider(.cancelSignIn)
        case "interruptChild":
            guard sheet?.signIn.owner == .child, sheet?.signIn.phase == "waiting" else { return false }
            kill(getpid(), SIGKILL)
            return false
        case "cancelEarlier":
            guard model.settings.providers.earlierSignInCancellable else { return false }
            model.provider(.cancelEarlierSignIn)
        case "pasteCallback":
            guard sheet?.signIn.owner == .daemon, sheet?.signIn.late == true,
                  let callback = input(VMRun.root.appendingPathComponent("callback").path, limit: 4000) else { return false }
            model.provider(.signInPaste(callback))
            model.provider(.sendPaste)
        case "voiceKey":
            guard sheet?.page == .voiceImages else { return false }
            model.provider(.addVoiceKey)
        case "pair":
            if model.needsSetup {
                guard case .done(let d) = model.setup, d.noChannel else { return false }
                model.setup(.pair)
            } else { model.perform(.pair) }
        case "iphone", "telegram":
            guard pairing == .choose else { return false }
            model.pairing(args[0] == "iphone" ? .iphone : .telegram)
        case "iphoneContinue":
            guard pairing == .iphoneConsent else { return false }
            model.pairing(.confirmIPhone)
        case "newCode":
            guard ["code", "ended"].contains(pairingState(pairing)) else { return false }
            model.pairing(.newCode)
        case "simulateScan":
            guard case .iphoneCode(let code, _)? = pairing else { return false }
            return savePrivate(code.payload, "phone-code")
        case "pairedDone":
            guard pairingState(pairing) == "paired" || pairingState(pairing) == "telegramPaired" else { return false }
            model.pairingDismissWanted = true
        case "telegramBegin":
            guard case .telegram(.intro)? = pairing, savePrivate("", "telegram-probe") else { return false }
            model.pairing(.tg(.begin))
        case "telegramFile":
            guard case .telegram(.token(false, _))? = pairing, let token = input(args[1]) else { return false }
            model.telegramToken = token
            model.pairing(.tg(.submitToken))
        case "telegramStart":
            guard case .telegram(.waiting)? = pairing else { return false }
            return savePrivate("", "telegram-candidate")
        case "telegramAccept", "telegramReject":
            guard case .telegram(.candidate)? = pairing else { return false }
            model.pairing(.tg(args[0] == "telegramAccept" ? .thisIsMe : .notMe))
        case "telegramWait":
            guard case .telegram(.waiting(_, true))? = pairing else { return false }
            model.pairing(.tg(.keepWaiting))
        case "stopUsingApp":
            guard model.settings.canLeave else { return false }
            model.settings(.stopUsingApp)
        case "terminalCommand":
            guard model.settings.leaving == "done", let command = terminalCommand(model.question) else { return false }
            return savePrivate(command, "terminal-command")
        default: return vmAssistantPerform(args, on: model)
        }
        return true
    }

    /// The ordinary poll can still show the displaced starter's last reply. Probe only
    /// after registration has finished, on a fresh connection pinned to the previous build.
    public static func restoredStarterIsOff(on model: AppModel) async -> Bool {
        guard holds("updateCheck", "ready", on: model), model.background == .enabled,
              let transaction = UpdateTransactionFile.read(model.installPaths).value,
              transaction.phase == .rolledBack, transaction.restoreStarter == nil, transaction.registrationStarted == nil,
              let previous = transaction.previous, previous.version == Flavor.releaseVersion,
              previous.sequence == Flavor.releaseSequence, UpdateProducts.isCDHash(previous.starterCDHash)
        else { return false }
        let requirement = Flavor.peerRequirement(identifier: Flavor.hostLabel) + " and cdhash H\"\(previous.starterCDHash)\""
        guard let reply = await model.updateRequest(requirement, .snapshot), reply.code == "ok",
              let snapshot = reply.snapshot, snapshot.observed == true, snapshot.recordsReadable,
              !snapshot.shuttingDown, snapshot.view == "off", snapshot.desired != "running",
              model.background == .enabled, UpdateTransactionFile.read(model.installPaths).value == transaction
        else { return false }
        return WindowModel.face(WindowInput(snapshot: snapshot), lang: model.lang).row == "15"
    }

    static func localActive(_ status: ProviderStatus?, binding: String) -> Bool {
        guard let status, status.active == "local", !status.serversDamaged, status.count == 1,
              let row = status.activeServer else { return false }
        return row.id == "server:" + binding && row.model == "vm-model"
    }

    static func vmUnifiedRow(_ condition: String, on model: AppModel) -> Bool {
        guard !model.needsSetup, model.question == nil, !model.placing, let snapshot = model.snapshot else { return false }
        let selection = model.updateSelection
        let row = model.face.update
        let l = L(model.lang, name: model.face.name)
        func offered() -> Bool {
            guard let offer = model.updateOffered(), offer.version == "1.0.2",
                  selection.offerID != nil, selection.request != nil else { return false }
            return rowAction(model) == .update(.install(digest: offer.digest, selection: selection))
        }
        switch condition {
        case "updateRow=v9-off":
            return selection.route == .off && selection.installationID != nil && snapshot.engineSubmissionID == nil &&
                row?.button?.title == l.updateBriglia && offered()
        case "updateRow=v9-saved":
            return selection.route == .off && snapshot.engineSubmissionID != nil &&
                row?.line == l.offSubmission && row?.button == nil
        default: break
        }
        guard selection.route == .unified, snapshot.ownerParentedHere == true,
              let owner = snapshot.owner, owner.ownerKind == "host", let updates = owner.updates else { return false }
        let original = owner.version == "0.2.84" && owner.sequence == 9101
        let upgraded = owner.version == "0.2.85" && owner.sequence == 9102
        switch condition {
        case "updateRow=v9-managed": return original
        case "updateRow=v9-installed": return upgraded && updates.explicitlyIdle == true
        case "updateRow=v9-both":
            return original && updates.explicitlyIdle == true && updates.cli?.check == .ok &&
                updates.cli?.eligible == true && updates.cli?.latest?.version == "0.2.85" &&
                updates.cli?.latest?.sequence == 9102 && row?.button?.title == l.updateBriglia && offered()
        case "updateRow=v9-waiting":
            guard original, let intent = updates.active, intent.waitingFor == .free,
                  intent.steps.map(\.state) == [.waiting, .wanted], intent.canCancel,
                  let button = row?.button, !button.disabled, button.command == .cancel(id: intent.id) else { return false }
            return row?.line == l("The update will finish when {name} is free.", "L'aggiornamento si completerà quando {name} avrà finito il lavoro in corso.")
        case "updateRow=v9-partial":
            guard upgraded, updates.explicitlyIdle == true, let intent = snapshot.settledUpdate,
                  intent.outcome == .partial, intent.steps.map(\.state) == [.done, .failed],
                  row?.button?.title == l("Try again", "Riprova"), offered() else { return false }
            return row?.line == l("Briglia's engine was updated, but Briglia for Mac couldn't be.",
                                  "Il motore di Briglia è stato aggiornato, ma Briglia per Mac no.")
        case "updateRow=v9-done":
            return upgraded && updates.explicitlyIdle == true && snapshot.settledUpdate?.outcome == .done &&
                row?.line == l.brigliaCurrent && row?.button == nil
        default: return false
        }
    }

    public static func holds(_ field: String, _ value: String, on model: AppModel) -> Bool {
        guard !model.placing else { return false }
        let pane = model.settings.providers
        let sheet = pane.sheet
        switch field {
        case "found": // Exact names keep "install" distinct from "installed".
            guard case .fullAccess(let found, _) = model.setup else { return false }
            switch found {
            case .install: return value == "install" && found.canContinue
            case .installed: return value == "installed"
            case .resume: return value == "resume"
            default: return false
            }
        case "reinstall":
            guard case .reinstall(let r) = model.setup else { return false }
            return r.reason.rawValue == value || (value == "copied" && r.copied)
        case "install":
            guard case .installing(let i) = model.setup else { return false }
            return i.step?.rawValue == value || i.problem == value || (value == "installed" && i.installed)
        case "packs": return model.toolsSetup == value
        case "setupAwake":
            guard case .permissions(let p) = model.setup else { return false }
            return p.keepAwakeState == value
        case "provider":
            switch value {
            case "ready": return !model.providerChangeBlocked
            case "routerKeyRendered":
                return vmRouterKeyMounted && !vmRouterPickerMounted && !vmRouterModelFieldMounted &&
                    model.needsSetup && model.setup == .provider(.key) && !model.providerChangeBlocked &&
                    sheet?.page == .openrouter && sheet?.key.isEmpty == true
            case "chooserRendered":
                return vmRouterDefault != nil && model.needsSetup && model.setup == .provider(.choose) && sheet?.page == .choose
            case "routerSelected":
                guard vmRouterDefault == true, model.needsSetup, model.setup == .provider(.choose), let sheet, sheet.page == .choose,
                      sheet.key.isEmpty, !sheet.busy, sheet.pendingRequest == nil, !sheet.ended else { return false }
                return !model.providerChangeBlocked && !pane.readFailed && pane.status?.openRouter?.inUse == false
            case "localActive":
                guard let id = input(VMRun.root.appendingPathComponent("vmLocalBinding").path) else { return false }
                return !model.needsSetup && model.settings.pane == .providers && !model.providerChangeBlocked &&
                    !pane.readFailed && sheet == nil && localActive(pane.status, binding: id)
            case "routerActive": return !model.providerChangeBlocked && sheet == nil && pane.status?.openRouter?.inUse == true
            case "setupServerActive":
                // Server saves refresh the list directly. Only the key page sets readBack.
                guard model.needsSetup, model.setup == .provider(.details), let sheet, sheet.page == .server,
                      sheet.saved, !sheet.busy, sheet.pendingRequest == nil, !model.providerChangeBlocked,
                      !pane.readFailed, let active = pane.status?.activeServer else { return false }
                return active.name == "Guest" && active.model == "vm-model"
            case "saved": return sheet?.saved == true && sheet?.readBack == "done"
            case "router": return sheet?.saved == true && sheet?.readBack == "done" &&
                pane.status?.rows.contains(where: { $0.id == "openrouter" && $0.inUse }) == true
            case "models": return sheet?.serverModels?.contains("vm-model") == true
            case "voice": return sheet?.page == .voiceImages
            default: return sheet?.status == value
            }
        case "media": return sheet?.readBack == "done" && sheet?.mediaVia == value && sheet?.chatgptInUse == true
        case "signin":
            switch value {
            case "earlier": return pane.earlierSignInOwner == .child && pane.earlierSignInCancellable
            case "gone": return pane.earlierSignIn == nil && pane.earlierSignInNote == "ended"
            case "paste": return sheet?.signIn.owner == .daemon && sheet?.signIn.late == true
            case "child", "daemon": return sheet?.signIn.phase == "waiting" && sheet?.signIn.owner?.rawValue == value
            default: return sheet?.signIn.phase == "ended" && sheet?.signIn.outcome == value
            }
        case "pairing": return pairingState(model.pairingScreen) == value
        case "guest":
            if ["guest=v9-provider-busy", "guest=v9-resumed"].contains(field + "=" + value) {
                return FileManager.default.fileExists(atPath: VMRun.root.appendingPathComponent(value).path)
            }
            guard ["reinstalled", "answered", "awakeBeforeOffChecked", "awakeOffChecked"].contains(value) ||
                vmAssistantMarks.contains(value) else { return false }
            return FileManager.default.fileExists(atPath: VMRun.root.appendingPathComponent(value).path)
        case "leave": return model.settings.leaving == value
        case "offer": return model.updateOffered()?.version == value && rowAction(model) != nil
        case "updateRow":
            if value.hasPrefix("v9-") { return vmUnifiedRow(field + "=" + value, on: model) }
            let selection = model.updateSelection
            guard !model.needsSetup, model.question == nil, selection.route == .legacy,
                  selection.request == nil, let row = model.face.update, !row.warning,
                  let line = model.l.updateMessage(nil, route: .legacy, saved: false),
                  !line.isEmpty, row.line == line else { return false }
            switch field + "=" + value {
            case "updateRow=legacy":
                return model.updateOffered() == nil && row.button == nil
            case "updateRow=legacy-offer":
                guard let offer = model.updateOffered(), selection.offerID != nil,
                      let button = row.button, button.title == model.l.updateBriglia else { return false }
                return rowAction(model) == .update(.install(digest: offer.digest, selection: selection))
            default: return false
            }
        case "updateCheck":
            // Wait past launch, even if the starter now owns the latest notice.
            return value == "ready" && model.vmCheckAttempt > 0 && !model.updateChecking &&
                !model.settings.updateInstalling && !model.settings.updateReopening
        case "updateDisplay":
            let settings = model.settings
            let face = model.face
            let card = settings.updateRow(model.l)
            return value == "clean" && settings.pane == .general && model.vmRecoveryNoticeIsClean &&
                model.updateOffered() == nil && settings.updateOffered == nil && settings.updateDigest == nil &&
                card?.line == nil && card?.button?.command == nil &&
                face.update == nil && face.updateAction == nil
        case "notice":
            guard let notice = model.vmCheckedNotice, notice.kind != .offer,
                  model.updateOffered() == nil, model.settings.updateDigest == nil, model.face.updateAction == nil
            else { return false }
            if value == "network:state" { return notice.failure?.hasPrefix("network:state_") == true }
            return notice.kind.rawValue == value || notice.failure == value
        case "failure": return model.updateFailure == value
        case "version": return Flavor.releaseVersion == value
        case "action": return (model.question?.action ?? rowAction(model))?.kind == value
        case "transaction":
            return UpdateTransactionFile.read(model.installPaths).value?.phase.rawValue == value
        default: return vmAssistantHolds(field, value, on: model)
        }
    }

    static func pairingState(_ screen: PairingScreen?) -> String {
        switch screen {
        case nil: return "closed"
        case .choose?: return "choose"
        case .iphoneConsent?: return "consent"
        case .iphoneStarting?: return "starting"
        case .iphoneCode?: return "code"
        case .iphoneEnded?: return "ended"
        case .iphonePaired?: return "paired"
        case .failed?: return "failed"
        case .telegram(let state)?:
            switch state {
            case .intro: return "intro"
            case .preparing: return "preparing"
            case .token: return "token"
            case .waiting: return "waiting"
            case .candidate: return "candidate"
            case .saving: return "saving"
            case .paired: return "telegramPaired"
            case .notFinished: return "notFinished"
            case .failed: return "failed"
            }
        }
    }
}
#endif
