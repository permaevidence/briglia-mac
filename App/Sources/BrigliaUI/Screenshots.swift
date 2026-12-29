import SwiftUI
import AppKit
import HostKit

/// Every window state, drawn from fixed values, in both languages and both
/// appearances: the owner reaches this Mac remotely, so the pictures are how
/// the screens are looked at. No Briglia runs and no secret exists here.
@MainActor
public enum Screenshots {
    public struct Shot {
        public var name: String
        public var size: CGSize
        public var view: (Lang) -> AnyView
        /// For a main-window picture: what it was drawn from.
        public var input: WindowInput?
        var settingsInput: SettingsState?
        var question: ((L) -> Question)?
    }

    // MARK: fixtures

    static func owner(kind: String = "host", task: Bool = false, mode: String = "full", awake: Bool = true, confirmed: String = "yes",
                      telegram: Bool = true, phones: [String] = ["Matteo's iPhone"], supervisor: Bool = false, last4: String? = nil,
                      landing: String? = nil) -> OwnerStatus {
        OwnerStatus.decode([
            "instance_id": "i1", "pid": 4242, "start_time": 100, "host_api": 1, "version": "0.2.76",
            "owner": ["kind": kind, "tty": kind == "terminal_chat"] as [String: Any], "mode": mode, "task": ["active": task] as [String: Any], "admission": "open",
            "channels": ["telegram": telegram, "phones_paired": phones.count, "phone_switch_saved": true, "phone_switch_running": true,
                         "pairing": ["open": false, "serial": 0] as [String: Any]] as [String: Any],
            "keep_awake": ["wanted": awake, "held": awake && confirmed == "yes", "confirmed": confirmed] as [String: Any],
            "assistants": ["registry": supervisor, "supervisor": supervisor] as [String: Any],
            "display": ["assistant_name": "Bree", "provider": (mode == "setup" ? NSNull() : "OpenRouter") as Any,
                        "model": (mode == "setup" ? NSNull() : "DeepSeek V4.1 Flash") as Any,
                        "telegram_bot": telegram ? "@bree_bot" : NSNull() as Any, "phones": phones] as [String: Any],
            "email": ["provider": last4 == nil ? "none" : "agentmail", "agentmail_key_last4": last4 ?? NSNull() as Any,
                      "agentmail_inbox": last4 == nil ? NSNull() : "bree@agentmail.to" as Any] as [String: Any],
            "landing": (landing ?? NSNull()) as Any,
        ] as [String: Any])!
    }

    static func stored(provider: Bool = true, telegram: Bool = true, phones: [String] = ["Matteo's iPhone"], awake: Bool = true, last4: String? = nil) -> Discovered {
        let o: [String: Any] = [
            "ok": true, "host_api": 1, "version": "0.2.76", "data_root": "/Users/matteo/.local/share/briglia",
            "provider_configured": provider, "name_configured": true, "telegram_configured": telegram, "phones_paired": phones.count,
            "phone_switch_saved": true, "keep_awake": awake, "telegram_pair_operation": NSNull(),
            "assistants": ["registry": false, "supervisor": false] as [String: Any],
            "display": ["assistant_name": "Bree", "provider": provider ? "OpenRouter" : NSNull() as Any, "model": provider ? "DeepSeek V4.1 Flash" : NSNull() as Any,
                        "telegram_bot": telegram ? "@bree_bot" : NSNull() as Any, "phones": phones] as [String: Any],
            "email": ["provider": last4 == nil ? "none" : "agentmail", "agentmail_key_last4": last4 ?? NSNull() as Any, "agentmail_inbox": NSNull()] as [String: Any],
        ]
        return Discovered.decode(try! JSONSerialization.data(withJSONObject: o))!
    }

    static func snap(view: String, detail: String? = nil, owner: OwnerStatus? = nil, own: Bool = false, desired: String? = "running",
                     established: Bool = true, permissions: String? = "full", change: (inout Snapshot) -> Void = { _ in }) -> Snapshot {
        var s = Snapshot.empty(at: 1_796_650_000)
        s.view = view
        s.viewDetail = detail
        s.adoption = .init(executable: "/Users/matteo/.local/bin/briglia", dataRoot: "/Users/matteo/.local/share/briglia", hostedConsent: true,
                           hostedEstablished: established, permissionsPassed: permissions, cliVersion: "0.2.76")
        s.desired = desired
        s.owner = owner
        s.ownerIsOwnChild = own
        s.leaseHeld = owner != nil
        s.observed = true                         // the pass looked at the installation it names
        if owner == nil { s.stored = stored() }
        change(&s)
        return s
    }

    static func main(_ name: String, _ snapshot: Snapshot?, background: BackgroundItem = .enabled, since: Int = 0,
                     documents: DocumentsAccess = .allowed, update: String? = nil, installing: Bool = false, toolsFailed: Bool = false,
                     question: ((L) -> Question)? = nil) -> Shot {
        var input = WindowInput(snapshot: snapshot, background: background, sameViewFor: since, documents: documents)
        input.toolsFailed = toolsFailed
        if update != nil || installing {
            input.update = UnifiedUpdate(selection: UpdateSelection(snapshot: snapshot, enabled: false, offerID: update),
                                         digest: update.map { _ in String(repeating: "d", count: 64) },
                                         installing: installing, now: snapshot?.at ?? 0)
        }
        return Shot(name: "main-" + name, size: Theme.mainSize, view: { lang in
            let face = WindowModel.face(input, lang: lang)
            return AnyView(MainWindowView(face: face, lang: lang, question: question?(L(lang, name: face.name))))
        }, input: input, question: question)
    }

    static func setup(_ name: String, _ screen: SetupScreen, step: Int) -> Shot {
        Shot(name: "setup-" + name, size: Theme.setupSize, view: { lang in AnyView(SetupView(screen: screen, step: step, steps: 5, lang: lang, name: "Bree")) })
    }

    static func providerSetup(_ name: String, _ step: SetupScreen.ProviderStep, page: ProviderSheet.Page,
                              keySaved: Bool = false, error: String? = nil) -> Shot {
        var pane = providersShot(ProviderSheet(page: page, first: true)).providers
        pane.status?.rows.removeAll { !keySaved || $0.id != "openrouter" }
        pane.status?.active = keySaved ? "openrouter" : nil
        pane.status?.mediaVia = keySaved ? "openrouter" : nil
        if step == .key {
            // Show the empty prompt first and the masked key still in the field after a refusal.
            pane.sheet?.key = error == nil ? "" : "fixture-key"
        }
        pane.sheet?.status = error
        let index = step == .key || step == .skipWarning ? 3 : 4
        return Shot(name: "setup-" + name, size: Theme.setupSize, view: { lang in
            AnyView(SetupView(screen: .provider(step), step: index, steps: 7, lang: lang, name: "Bree", providers: pane))
        })
    }

    /// The Providers pane as a CLI would report it: OpenRouter in use, and one server.
    static func providersShot(_ sheet: ProviderSheet?, waiting: Bool = false) -> SettingsState {
        var state = SettingsState(pane: .providers, name: "Bree")
        state.providers.status = ProviderStatus(
            rows: [.init(id: "openrouter", kind: .openrouter, model: "deepseek/deepseek-v4.1-flash-1017", maskedKey: "sk-or…wxyz", effort: "high",
                         inUse: true, host: .pinned(["together"]), hostNames: ["Together"]),
                   .init(id: "server:srv-1", kind: .server(id: "srv-1"), name: "LM Studio", model: "qwen3-coder", inUse: false, hostNames: [])],
            active: "openrouter", capabilities: ProviderStatus.savingCapabilities.union(["key_address_rule", "server_models", "openrouter_setup_default"]),
            pending: .list(waiting ? [.init(ticket: "t1", requestID: "mac-1", what: "AI model", applying: false)] : []),
            setupDefault: .init(model: "deepseek/deepseek-v4.1-flash-1017", hostName: "Together", presetHostPin: true),
            serversDamaged: false, mediaVia: "openrouter", chatgptRoute: nil, chatgptPlanState: nil)
        state.providers.sheet = sheet
        return state
    }

    static func channelsSettings(_ list: ChannelList) -> SettingsState {
        var state = SettingsState(pane: .channels, name: "Bree")
        state.channels = list
        return state
    }

    static func settings(_ name: String, _ state: SettingsState) -> Shot {
        var card = state
        if card.unified == nil {
            card.unified = UnifiedUpdate(selection: UpdateSelection(snapshot: nil, enabled: false, offerID: state.update?.offerID),
                                         digest: state.updateDigest, installing: state.updateInstalling,
                                         checkFailed: state.update?.kind == .couldNotCheck, now: 1_796_650_000)
            card.updateUpToDate = state.update?.kind == .upToDate
        }
        let title = name.hasPrefix("014-") ? name : "settings-" + name
        return Shot(name: title, size: SettingsView.size, view: { lang in
            var view = SettingsView(state: card, lang: lang)
            view.checkReference = Date(timeIntervalSince1970: 1_796_651_200)
            return AnyView(view)
        }, settingsInput: card)
    }

    static func pairing(_ name: String, _ screen: PairingScreen, token: String = "") -> Shot {
        Shot(name: "pairing-" + name, size: Theme.pairingSize,
             view: { lang in AnyView(PairingView(screen: screen, lang: lang, name: "Bree", token: .constant(token), send: { _ in }, close: {})) })
    }

    static func channels(_ name: String, _ page: ChannelsPage) -> Shot {
        Shot(name: "pairing-" + name, size: Theme.pairingSize,
             view: { lang in AnyView(PairingView(screen: .choose, lang: lang, name: "Bree", send: { _ in }, close: {}, channels: page)) })
    }

    /// The channel list's fixed values (design §6.5): an iPhone and a bot.
    static func channelList(running: ChannelList.Running = .own(instance: "i1"), ids: Bool = true, telegram: Bool? = true) -> ChannelList {
        ChannelList(phones: [.init(id: ids ? "c91f5fde" : nil, name: "Matteo's iPhone", pairedAt: ids ? 1_796_800_000 : nil)],
                    telegram: telegram, bot: telegram == true ? "@bree_bot" : nil, phoneAppOn: true, phoneAppRunning: running != .off,
                    running: running)
    }

    public static var all: [Shot] {
        let on = owner()
        let terminal = owner(kind: "terminal_chat")
        var folders = ToolFolders()
        folders.recordRan(path: "/opt/homebrew/bin:/Users/matteo/.nvm/versions/node/v22/bin:/usr/bin", from: "live", at: 1,
                          probe: .init(exists: { _ in true }, openToAll: { _ in false }))
        var refreshed = ToolFolders()
        refreshed.recordShell(.path("/opt/homebrew/bin"), shellPath: "/bin/zsh", at: 2,
                              probe: .init(exists: { _ in true }, openToAll: { _ in false }))
        let shots: [Shot] = [
            // The main window, row by row (plan §21.4).
            main("01-on", snap(view: "running", owner: on, own: true)),
            main("01b-on-documents-waiting", snap(view: "running", owner: owner(landing: "waiting"), own: true), documents: .unknown),
            main("01c-on-documents-not-allowed", snap(view: "running", owner: owner(landing: "not_allowed"), own: true), documents: .unknown),
            main("02-off", snap(view: "off", desired: "stopped")),
            main("02b-off-never-started", snap(view: "off", desired: nil, established: false)),
            main("03-busy", snap(view: "running", owner: owner(task: true), own: true)),
            main("03b-busy-ask-before-off", snap(view: "running", owner: owner(task: true), own: true), question: { Questions.busy($0, instance: "i1") }),
            main("04-in-terminal", snap(view: "another_owner", owner: terminal, established: false)),
            main("04b-move-question", snap(view: "another_owner", owner: terminal, established: false), question: { Questions.move($0, instance: "i1") }),
            main("04c-move-waits-for-idle", snap(view: "waiting_idle", owner: owner(kind: "terminal_chat", task: true), established: false) {
                $0.pending = .init(id: "m", kind: "move", phase: "handover", whenIdle: true, decision: "busy", targetOwned: false)
            }),
            main("05-banner-less-access", snap(view: "running", owner: on, own: true, permissions: "less")),
            main("05c-banner-tools-failed", snap(view: "running", owner: on, own: true), toolsFailed: true),
            main("06-started-outside", snap(view: "another_owner", owner: owner(kind: "terminal_daemon"))),
            main("07-keep-awake-off", snap(view: "running", owner: owner(awake: false, confirmed: "no"), own: true)),
            main("07b-keep-awake-failed", snap(view: "running", owner: owner(awake: true, confirmed: "no"), own: true)),
            main("08-no-provider", snap(view: "running", owner: owner(mode: "setup"), own: true)),
            main("09-nothing-paired", snap(view: "running", owner: owner(telegram: false, phones: []), own: true)),
            main("10-starting", snap(view: "starting") { $0.launch = .init(phase: "running"); $0.stored = nil }),
            main("10b-starting-slow", snap(view: "starting") { $0.launch = .init(phase: "running") }, since: 25),
            main("10c-starting-slow-no-access", snap(view: "starting", permissions: "less") { $0.launch = .init(phase: "running") }, since: 25),
            main("11-turning-off", snap(view: "turning_off", owner: on, own: true) { $0.pending = .init(id: "x", kind: "stop", phase: "ending", targetOwned: true) }),
            main("11b-did-not-answer", snap(view: "did_not_answer", owner: nil) {
                $0.launch = .init(phase: "running")
                $0.pending = .init(id: "x", kind: "stop", phase: "sent", unanswered: 31, targetOwned: true)
            }),
            main("12-pairing", snap(view: "pairing", owner: owner(telegram: false, phones: []), own: true, desired: "stopped", established: false) {
                $0.pending = .init(id: "p", kind: "pairing", phase: "code")
            }),
            main("13-one-moment", snap(view: "starting", desired: "running") { $0.pending = .init(id: "s", kind: "switch", phase: "exiting") }),
            main("14-stopped-unexpectedly", snap(view: "starting") { $0.launch = .init(phase: "ended", crashes: 1) }),
            main("15-needs-attention-did-not-start", snap(view: "needs_attention", detail: "not_ready") { $0.launch = .init(phase: "ended", hold: "not_ready") }),
            main("15b-needs-attention-keeps-stopping", snap(view: "needs_attention", detail: "crash_loop") { $0.launch = .init(phase: "ended", hold: "crash_loop", crashes: 5) }),
            main("15c-needs-attention-records", snap(view: "needs_attention", detail: "records") { $0.recordsReadable = false }),
            main("15d-did-not-answer-documents", snap(view: "needs_attention", detail: "not_ready") { $0.launch = .init(phase: "ended", hold: "not_ready") },
                 documents: .unknown),
            main("15e-starting-documents", snap(view: "starting") { $0.launch = .init(phase: "running") }, since: 25, documents: .unknown),
            main("15f-did-not-answer", snap(view: "needs_attention", detail: "not_ready") { $0.launch = .init(phase: "ended", hold: "not_ready", answered: true) }),
            main("16-with-other-assistants", snap(view: "supervised", owner: owner(kind: "supervised", supervisor: true))),
            main("17-lease-held", snap(view: "one_moment", detail: "menu-pairing") { $0.leaseHeld = true; $0.leaseLabel = "menu-pairing" }),
            main("18-background-item-off", nil, background: .requiresApproval),
            main("19-checking", nil),
            main("22-older-briglia", snap(view: "one_moment", desired: "stopped") { $0.leaseHeld = true; $0.ownerOutdated = true; $0.stored = nil }),
            main("23-hand-over-not-answering", snap(view: "did_not_answer") { $0.leaseHeld = true; $0.pending = .init(id: "m", kind: "move", phase: "handover") }),
            main("24-could-not-save-question", snap(view: "running", owner: on, own: true), question: { Questions.couldNotSave($0, instance: "i1") }),
            main("26-telegram-not-finished", snap(view: "telegram_session", desired: "stopped") {
                $0.pending = .init(id: "t", kind: "telegram", phase: "session", targetOwned: false)
                $0.stored = stored(telegram: false)
            }),
            main("25-pairing-not-known", snap(view: "off", desired: "stopped") {
                var unread = stored(telegram: false, phones: [])
                unread.phonesPaired = nil
                unread.display.phones = nil
                $0.stored = unread
            }),
            main("20-first-start-question", snap(view: "off", desired: nil, established: false), question: { Questions.firstStart($0) }),
            // The one-click row replaces the old footer and its confirmation.
            main("27-update-available", snap(view: "running", owner: on, own: true), update: "1.0.2"),
            // [Update] under way, its endings that need the user, and damage (Beta B design §8.5–§8.6, part 2b-ii-b).
            main("29-update-installing", snap(view: "running", owner: on, own: true), installing: true),
            main("30-update-open-again", snap(view: "running", owner: on, own: true), question: { Questions.openAgain($0, restored: false) }),
            main("30b-update-open-again-restored", snap(view: "running", owner: on, own: true), question: { Questions.openAgain($0, restored: true) }),
            main("31-update-damaged", snap(view: "running", owner: on, own: true), question: { Questions.updateDamaged($0) }),
            main("21-no-channel-question", snap(view: "off", desired: nil, established: false) { $0.stored = stored(telegram: false, phones: []) },
                 question: { Questions.noChannel($0) }),

            // Setup on a Mac that already has Briglia.
            setup("01-welcome", .welcome(accepted: false), step: 0),
            setup("01b-welcome-accepted", .welcome(accepted: true), step: 0),
            setup("02-already-on-this-mac", .fullAccess(found: .installed(version: "0.2.76"), understood: true), step: 1),
            // A clean Mac (Beta B design §2.3–§2.4, plan §7.2–§7.3).
            setup("02b-install", .fullAccess(found: .install(toolsBytes: CLIRelease.setupToolsBytes, freeBytes: 120_000_000_000), understood: true), step: 1),
            setup("02c-install-low-space", .fullAccess(found: .install(toolsBytes: CLIRelease.setupToolsBytes, freeBytes: 1_300_000_000), understood: true), step: 1),
            // Near the threshold, the free space keeps its tenth (B2b round 1, note 6), and a failed save of the answer (finding 1).
            setup("02c2-install-near-threshold", .fullAccess(found: .install(toolsBytes: CLIRelease.setupToolsBytes, freeBytes: 1_960_000_000), understood: false), step: 1),
            setup("02c3-install-not-saved", .fullAccess(found: .install(toolsBytes: CLIRelease.setupToolsBytes, freeBytes: 120_000_000_000, problem: "could_not_save"),
                                                        understood: true), step: 1),
            // This app's own install that did not finish, before the warning is accepted again (B2b round 1, finding 1).
            setup("02c4-resume-consent", .fullAccess(found: .resume(), understood: true), step: 1),
            setup("02d-installing", .installing(.init(step: .checking, done: [.downloading], running: true)), step: 1),
            setup("02e-installed", .installing(.init(done: [.downloading, .checking, .installing], installed: true)), step: 1),
            setup("02f-install-offline", .installing(.init(problem: "offline", details: ["manifest_fetch"])), step: 1),
            setup("02g-install-refused", .installing(.init(done: [.downloading], problem: "refused", details: ["sha256"], showDetails: true)), step: 1),
            setup("02h-install-disk-full", .installing(.init(done: [.downloading], problem: "disk_full", details: ["download"], freeBytes: 900_000_000)), step: 1),
            setup("02i-install-writer-busy", .installing(.init(problem: "writer_busy")), step: 1),
            setup("02j-install-interrupted", .installing(.init(problem: "interrupted")), step: 1),
            setup("02c-update-first", .fullAccess(found: .tooOld(version: "0.2.74"), understood: false), step: 1),
            setup("02d-cannot-manage", .fullAccess(found: .unmanageable(path: "/usr/local/bin/briglia", reason: "outside_home"), understood: false), step: 1),
            setup("03-permissions-not-detected", .permissions(.init(access: .notDetected, background: .enabled, keepAwake: true, keepAwakeState: "working", laptop: true)), step: 2),
            setup("03b-permissions-full", .permissions(.init(access: .full, background: .enabled, keepAwake: true, keepAwakeState: "working", laptop: false)), step: 2),
            setup("03c-permissions-some-folders", .permissions(.init(access: .partial, unavailable: ["Mail", "Safari"], background: .enabled, keepAwake: true, keepAwakeState: "working", laptop: false)), step: 2),
            setup("03d-permissions-less-access", .permissions(.init(access: .notDetected, background: .enabled, keepAwake: true, keepAwakeState: "working", laptop: false, lessAccessSheet: true)), step: 2),
            setup("03e-permissions-keep-awake-off-background-off", .permissions(.init(access: .couldNotCheck, background: .requiresApproval, keepAwake: false, keepAwakeState: "off", laptop: false)), step: 2),
            setup("03g-permissions-documents-allowed", .permissions(.init(access: .notDetected, background: .enabled, keepAwake: true, keepAwakeState: "working",
                                                                          laptop: false, documents: .allowed)), step: 2),
            setup("03h-permissions-documents-asking", .permissions(.init(access: .notDetected, background: .enabled, keepAwake: true, keepAwakeState: "working",
                                                                         laptop: false, documents: .asking)), step: 2),
            setup("03i-permissions-documents-refused", .permissions(.init(access: .notDetected, background: .enabled, keepAwake: true, keepAwakeState: "working",
                                                                          laptop: false, documents: .refused)), step: 2),
            setup("03f-permissions-not-adopted-yet", .permissions(.init(access: nil, background: .enabled, keepAwake: false, keepAwakeState: "checking",
                                                                        laptop: false, adopted: false, problem: "starter")), step: 2),
            providerSetup("03j-openrouter-key", .key, page: .openrouter),
            providerSetup("03k-openrouter-refused", .key, page: .openrouter, error: "refused"),
            providerSetup("03l-openrouter-skip", .skipWarning, page: .openrouter),
            providerSetup("03m-provider-choice", .choose, page: .choose, keySaved: true),
            providerSetup("03n-provider-choice-skipped", .choose, page: .choose),
            providerSetup("03o-provider-openrouter", .details, page: .openrouter),
            providerSetup("03p-provider-chatgpt", .details, page: .chatgpt, keySaved: true),
            providerSetup("03q-provider-server", .details, page: .server, keySaved: true),
            providerSetup("03r-provider-voice-images", .details, page: .voiceImages),
            setup("03s-assistant", .assistant(.init()), step: 3),
            setup("03t-assistant-chosen", .assistant(.init(character: .ginger, name: "Zenzero", status: "failed")), step: 3),
            setup("04-own-email-address", .email(.init()), step: 3),
            setup("04b-own-email-key", .email(.init(entering: true, key: "am_fixture_0000", status: nil)), step: 3),
            setup("04c-own-email-key-refused", .email(.init(entering: true, key: "am_fixture_0000", status: "rejected")), step: 3),
            setup("05-run-in-the-background", .move(busy: false, problem: nil), step: 3),
            setup("05b-run-in-the-background-busy", .move(busy: true, problem: nil), step: 3),
            setup("05c-run-in-the-background-no-channel", .move(busy: false, problem: "channel"), step: 3),
            setup("06-chat", .done(.init(state: "off", keepAwake: true, laptop: false, chat: true)), step: 4),
            setup("06g-chat-missing", .done(.init(state: "off", keepAwake: true, laptop: false, chat: true, missing: [.access(some: false), .tools])), step: 4),
            setup("06h-chat-loading", .done(.init(state: "off", keepAwake: true, laptop: true, chat: true, missing: [.toolsLoading])), step: 4),
            setup("06-done-on", .done(.init(state: "on", keepAwake: true, laptop: false)), step: 4),
            setup("06d-done-moving", .done(.init(state: "moving", keepAwake: true, laptop: false)), step: 4),
            setup("06b-done-still-in-terminal", .done(.init(state: "terminal", keepAwake: true, laptop: true)), step: 4),
            setup("06f-done-with-other-assistants", .done(.init(state: "supervised", keepAwake: true, laptop: false)), step: 4),
            setup("06c-done-off", .done(.init(state: "off", keepAwake: false, laptop: false)), step: 4),
            setup("06e-done-no-channel", .done(.init(state: "off", keepAwake: true, laptop: false, noChannel: true)), step: 4),
            // Beta B design §3.5: the friendly reinstall screen.
            setup("07-reinstall", .reinstall(.init(command: ReinstallCommand.line)), step: 1),
            setup("07b-reinstall-copied-details", .reinstall(.init(command: ReinstallCommand.line, copied: true, details: ["~/.local/share/briglia"],
                                                                   showDetails: true)), step: 1),
            setup("07c-reinstall-still-broken", .reinstall(.init(command: ReinstallCommand.line, copied: true, stillBroken: true)), step: 1),

            // Settings.
            settings("01-general", SettingsState(pane: .general, name: "Bree", keepAwake: true, keepAwakeState: "working", laptop: true, version: "0.2.76")),
            // Updates (Beta B design §8.5): offered, could not check (and this Mac's clock behind), up to date.
            settings("01d-general-update-offered", SettingsState(pane: .general, name: "Bree", version: "0.2.76", appVersion: "1.0.1",
                                                                 update: UpdateNotice(serial: 1, kind: .offer, checkedAt: Date(timeIntervalSince1970: 1_796_650_000),
                                                                                      version: "1.0.2", sequence: 2, digest: String(repeating: "d", count: 64)),
                                                                 updateOffered: "1.0.2", updateDigest: String(repeating: "d", count: 64))),
            settings("01e-general-update-could-not-check", SettingsState(pane: .general, name: "Bree", version: "0.2.76", appVersion: "1.0.1",
                                                                         update: UpdateNotice(serial: 1, kind: .couldNotCheck, checkedAt: Date(timeIntervalSince1970: 1_796_650_000),
                                                                                              failure: "network:unreachable", clockBehind: true))),
            settings("01f-general-up-to-date", SettingsState(pane: .general, name: "Bree", version: "0.2.76", appVersion: "1.0.2",
                                                             update: UpdateNotice(serial: 1, kind: .upToDate, checkedAt: Date(timeIntervalSince1970: 1_796_650_000)))),
            settings("01g-general-update-installing", {
                var s = SettingsState(pane: .general, name: "Bree", version: "0.2.76", appVersion: "1.0.1")
                s.updateInstalling = true
                return s
            }()),
            settings("01b-general-keep-awake-off", SettingsState(pane: .general, name: "Bree", keepAwake: false, keepAwakeState: "off", version: "0.2.76")),
            settings("01c-general-starts-when-on", SettingsState(pane: .general, name: "Bree", keepAwake: true, keepAwakeState: "starts_when_on", version: "0.2.76")),
            settings("05-iphone-telegram-none", channelsSettings(ChannelList(phones: [], telegram: false))),
            settings("05b-iphone-telegram-both", channelsSettings(ChannelList(phones: [.init(id: nil, name: "Matteo's iPhone")], telegram: true, bot: "@bree_bot"))),
            settings("02-api-keys-none", SettingsState(pane: .keys, name: "Bree")),
            settings("02b-api-keys-adding", SettingsState(pane: .keys, name: "Bree", agentMail: .init(editing: true, key: "am_fixture_0000"))),
            settings("02c-api-keys-saved", SettingsState(pane: .keys, name: "Bree", agentMail: .init(last4: "x7Qd", inbox: "bree@agentmail.to", status: "saved_idle", assistantOn: true))),
            settings("02e-api-keys-removal-waiting", SettingsState(pane: .keys, name: "Bree", agentMail: .init(last4: "x7Qd", inbox: "bree@agentmail.to", status: "removed_idle", assistantOn: true))),
            settings("02d-api-keys-refused", SettingsState(pane: .keys, name: "Bree", agentMail: .init(editing: true, key: "am_fixture_0000", status: "rejected"))),
            settings("03-permissions", SettingsState(pane: .permissions, name: "Bree", access: .partial, unavailable: ["Mail"], background: .enabled)),
            settings("04-advanced", SettingsState(pane: .advanced, name: "Bree", toolFolders: folders, canRestart: true)),
            settings("04b-advanced-standard", SettingsState(pane: .advanced, name: "Bree")),
            settings("04c-advanced-refreshed", SettingsState(pane: .advanced, name: "Bree", toolFolders: refreshed, shellResult: "ok", canRestart: true)),
            settings("04d-advanced-changed", SettingsState(pane: .advanced, name: "Bree", toolFolders: folders, toolFoldersChanged: true)),
            settings("04e-advanced-not-saved", SettingsState(pane: .advanced, name: "Bree", toolFolders: folders, shellResult: "not_saved")),
            settings("04f-advanced-unsupported", SettingsState(pane: .advanced, name: "Bree", shellResult: "unsupported_shell")),
            settings("04g-advanced-failed", SettingsState(pane: .advanced, name: "Bree", toolFolders: folders, shellResult: "failed")),
            // Providers (Beta B design §5, plan §21.5). Made-up values; the masked key is not a real one.
            settings("05-providers", providersShot(nil)),
            settings("05b-providers-waiting-change", providersShot(nil, waiting: true)),
            settings("05i-providers-earlier-signin-not-confirmed", { var s = providersShot(nil); s.providers.earlierSignInNote = "not_confirmed"; return s }()),
            settings("05c-add-choose", providersShot(ProviderSheet(first: false))),
            settings("05d-add-openrouter", providersShot(ProviderSheet(page: .openrouter, first: true))),
            settings("05e-add-openrouter-refused", providersShot({ var s = ProviderSheet(page: .openrouter, first: true); s.status = "refused"; return s }())),
            settings("05f-add-openrouter-saved", providersShot({ var s = ProviderSheet(page: .openrouter, first: true); s.saved = true
                s.savedModel = "deepseek/deepseek-v4.1-flash-1017"; s.savedHost = .pinned(["together"]); s.savedHostNames = ["Together"]; return s }())),
            settings("05g-add-server", providersShot({ var s = ProviderSheet(page: .server); s.serverName = "Ollama"
                s.serverAddress = "http://localhost:11434/v1"; s.serverModels = ["llama3", "qwen"]; s.model = "llama3"; return s }())),
            settings("05h-add-server-insecure", providersShot({ var s = ProviderSheet(page: .server); s.serverName = "Far"
                s.serverAddress = "http://203.0.113.9/v1"; s.status = "insecure_address"; return s }())),
            // Pairing from the app (Beta B design §6.2). The code is a made-up value, never a real one.
            pairing("01-choose", .choose),
            pairing("02-starting", .iphoneStarting),
            pairing("03-code", .iphoneCode(PairingCode(payload: "briglia://pair?v=1&fixture=screenshot", serial: 1, expiresAt: 0), secondsLeft: 581)),
            pairing("04-expired", .iphoneEnded(.expired)),
            pairing("04b-replaced", .iphoneEnded(.ended)),
            pairing("04c-untracked", .iphoneEnded(.untracked)),
            pairing("05-paired", .iphonePaired(name: "Matteo's iPhone")),
            pairing("06-failed-phone-app-off", .failed("phone_app_off")),
            pairing("06b-failed-interrupted", .failed("interrupted")),
            // Telegram (plan §7.6 6b). The token field draws dots only; its text here is a made-up value.
            pairing("10-telegram-intro-off", .telegram(.intro(.stopped, bot: nil))),
            pairing("10b-telegram-intro-terminal", .telegram(.intro(.terminal, bot: nil))),
            pairing("10c-telegram-intro-hosted", .telegram(.intro(.hosted, bot: "@bree_old_bot"))),
            pairing("11-telegram-stopping", .telegram(.preparing(stopping: true))),
            pairing("12-telegram-token", .telegram(.token(checking: false, problem: nil)), token: "123456789:fixture-not-a-token"),
            pairing("12b-telegram-token-refused", .telegram(.token(checking: false, problem: "token_refused")), token: "123456789:fixture"),
            pairing("13-telegram-waiting", .telegram(.waiting(bot: "@bree_bot", timedOut: false))),
            pairing("13b-telegram-no-message-yet", .telegram(.waiting(bot: "@bree_bot", timedOut: true))),
            pairing("14-telegram-is-this-you", .telegram(.candidate(bot: "@bree_bot", name: "Matteo"))),
            pairing("15-telegram-paired-starting", .telegram(.paired(bot: "@bree_bot", on: false))),
            pairing("15b-telegram-paired", .telegram(.paired(bot: "@bree_bot", on: true))),
            pairing("16-telegram-not-finished-terminal", .telegram(.notFinished(startsAgain: false, terminal: true))),
            pairing("16b-telegram-not-finished-hosted", .telegram(.notFinished(startsAgain: true, terminal: false))),
            pairing("17-telegram-failed-scan", .telegram(.failed("scan_failed"))),
            // What it talks through, after setup (design §6.5).
            channels("20-channels-on", .init(list: channelList())),
            channels("20b-channels-off", .init(list: channelList(running: .off, ids: false))),
            channels("20c-channels-no-telegram", .init(list: channelList(telegram: false))),
            channels("20d-channels-many", .init(list: {
                var l = channelList()
                l.phones = (1...8).map { .init(id: String(format: "%08x", 0x1000 * $0), name: "iPhone \($0)", pairedAt: 1_796_800_000) }
                l.phones?[2].shared = true
                l.phones?[5].shared = true
                return l
            }())),
            channels("21-remove-phone", .init(list: channelList(), screen: .confirmPhone(phone: .init(id: "c91f5fde", name: "Matteo's iPhone", pairedAt: nil),
                                                                                        turnOff: false, erase: false))),
            channels("21b-remove-last-phone", .init(list: channelList(telegram: false),
                                                     screen: .confirmPhone(phone: .init(id: "c91f5fde", name: "Matteo's iPhone", pairedAt: nil), turnOff: true, erase: true))),
            channels("22-remove-bot-pause", .init(list: channelList(), screen: .confirmBot(how: .pause))),
            channels("22b-remove-bot-last", .init(list: channelList(), screen: .confirmBot(how: .turnOff))),
            channels("22c-remove-bot-off", .init(list: channelList(running: .off, ids: false), screen: .confirmBot(how: .now))),
            channels("23-removing-bot", .init(list: channelList(), screen: .working(.removingBot), busy: true)),
            channels("24-phone-removed", .init(list: channelList(), screen: .done(.phoneRemoved(name: "Matteo's iPhone", erase: false, turningOff: false)))),
            channels("24b-phone-removed-erase-off", .init(list: channelList(), screen: .done(.phoneRemoved(name: "Matteo's iPhone", erase: true, turningOff: true)))),
            channels("25-bot-removed", .init(list: channelList(), screen: .done(.botRemoved(startingAgain: true, off: false)))),
            channels("26-failed-terminal", .init(list: channelList(running: .outside(instance: "t1")), screen: .failed(code: "terminal", message: nil))),
            channels("26b-failed-busy", .init(list: channelList(), screen: .failed(code: "busy", message: nil))),
            channels("26c-failed-bot-changed", .init(list: channelList(), screen: .failed(code: "bot_changed_on_again", message: nil))),
            channels("27-no-way-left", .init(list: channelList(telegram: false), screen: .noWayLeft(phone: "iPad"))),
            channels("28-stays-off", .init(list: channelList(running: .off, ids: false, telegram: false), screen: .staysOff(removedHere: true))),
            channels("28b-stays-off-changed", .init(list: channelList(running: .off, ids: false, telegram: false), screen: .staysOff(removedHere: false))),
            channels("29-shared-or-named-id", .init(list: channelList(), screen: .failed(code: "shared_id", message: nil))),
            // CLI 0.2.80 (B-cli080): removal by the CLI's own pairing id, its answers, and its last-way verdict.
            channels("30-shared-ids-by-pairing", .init(list: {
                var l = channelList()
                l.checksPairings = true
                l.phones = [.init(id: "c91f5fde", name: "Matteo's iPhone", pairedAt: 1_796_800_000, pairing: "0f1e2d3c4b5a69788796a5b4c3d2e1f0", shared: true),
                            .init(id: "c91f5fde", name: "iPad", pairedAt: 1_796_810_000, pairing: "a0b1c2d3e4f5061728394a5b6c7d8e9f", shared: true)]
                return l
            }())),
            channels("30b-remove-phone-cli-says-last", .init(list: channelList(), screen: .confirmPhone(phone: .init(id: "c91f5fde", name: "Matteo's iPhone", pairedAt: nil),
                                                                                                    turnOff: true, erase: false, cliLast: true))),
            channels("30c-failed-unavailable", .init(list: channelList(), screen: .failed(code: "unavailable", message: nil))),
            channels("30d-failed-briglia-changed", .init(list: channelList(), screen: .failed(code: "briglia_changed", message: nil))),
            channels("30e-failed-now-last-on-again", .init(list: channelList(), screen: .failed(code: "now_last_on_again", message: nil))),
        ]
        return shots + unifiedShots + routeShots + chatShots
    }

    static var unifiedShots: [Shot] {
        let states = ["offered", "engine", "security", "pending-check", "waiting", "off",
                      "checking", "accepted", "deciding", "installing", "restart-pending",
                      "wanted", "claimed", "authorized", "authorizing", "exchanging",
                      "done", "partial", "superseded", "failed", "legacy", "legacy-offer",
                      "terminal", "terminal-offer", "check-failed", "not-saved", "damaged"]
        var pictures: [Shot] = []
        for state in states {
            let terminal = state.hasPrefix("terminal")
            let legacy = state.hasPrefix("legacy")
            let off = state == "off" || state == "not-saved"
            let appOffer = state == "offered" || state.hasSuffix("-offer") || state == "partial"
            let engine = state == "engine" || state == "security"
            let starter = state == "authorizing" || state == "exchanging"
            var child = owner(kind: terminal ? "terminal_chat" : "host", task: state == "waiting")
            child.sequence = 84
            child.version = "0.2.84"
            child.capabilities = legacy ? [] : ["unified_updates"]
            let time = 1_796_650_000
            var cli: [String: Any] = ["check": state == "check-failed" ? "failed" : "ok", "eligible": engine,
                                      "checked_at": time - 600, "latest": NSNull()]
            if engine {
                cli["latest"] = ["sequence": 85, "version": "0.2.85", "security": state == "security" ? "fixes" : "none"] as [String: Any]
            }
            var wire: [String: Any] = ["schema": 1, "managed": true, "generation": 2, "token": "fixture", "cli": cli]
            let code = state.replacingOccurrences(of: "-", with: "_")
            let settled = ["done", "partial", "superseded", "failed"].contains(state)
            var result: OwnerUpdates.Intent?
            if OwnerUpdates.State(rawValue: code) != nil || settled {
                let app = ["wanted", "claimed", "authorized"].contains(state)
                let step = ["kind": app ? "app" : "cli", "state": state == "partial" ? "done" : code]
                var steps = [step]
                if settled { steps[0]["outcome"] = step["state"] }
                if state == "partial" { steps.append(["kind": "app", "state": "failed", "outcome": "failed"]) }
                var intent: [String: Any] = ["id": "fixture", "steps": steps, "updated": time]
                if state == "waiting" { intent["waiting_for"] = "free" }
                if settled {
                    intent["outcome"] = state == "superseded" ? "failed" : code
                    result = OwnerUpdates.Intent.parse(intent)
                    wire["active"] = NSNull()
                } else { wire["active"] = intent }
            }
            child.updates = legacy ? nil : OwnerUpdates.parse(wire)
            let snapshot = snap(view: off ? "off" : terminal ? "another_owner" : "running",
                                owner: off ? nil : child, own: !terminal && !off, desired: off ? "stopped" : "running") {
                $0.adoption?.cliVersion = "0.2.84"
                if state == "off" { $0.engineSubmissionID = "fixture" }
            }
            let selection = UpdateSelection(snapshot: snapshot, enabled: true, offerID: appOffer ? "fixture" : nil)
            let digest = appOffer ? String(repeating: "d", count: 64) : nil
            let facts = UnifiedUpdate(selection: selection, digest: digest, engineOffered: engine,
                                      security: snapshot.updates?.cli?.latest?.security, intent: snapshot.updates?.active ?? result,
                                      answer: state == "not-saved" ? .notSaved : nil, saved: snapshot.engineSubmissionID != nil,
                                      installing: starter, appStep: starter || state == "wanted", damaged: state == "damaged",
                                      checkFailed: state == "check-failed", checksCurrent: state == "done", now: time)
            var input = WindowInput(snapshot: snapshot)
            input.update = facts
            pictures.append(Shot(name: "014-row-" + state, size: Theme.mainSize, view: { lang in
                AnyView(MainWindowView(face: WindowModel.face(input, lang: lang), lang: lang))
            }, input: input))
            var notice = UpdateNotice(serial: 1, kind: appOffer ? .offer : .upToDate, checkedAt: Date(timeIntervalSince1970: Double(time)),
                                      version: appOffer ? "0.1.5" : nil, digest: digest)
            notice.offerID = selection.offerID
            var card = SettingsState(pane: .general, name: "Bree", version: "0.2.84", appVersion: "0.1.4", update: notice,
                                     updateOffered: notice.version, updateDigest: digest)
            card.unified = facts
            card.updateInstalling = starter
            card.engineCheckedAt = snapshot.updates?.cli?.checkedAt.map { Date(timeIntervalSince1970: Double($0)) }
            pictures.append(settings("014-settings-" + state, card))
        }
        var advanced = SettingsState(pane: .advanced, name: "Bree", version: "0.2.84")
        advanced.needsNewerHost = true
        pictures.append(settings("014-settings-advanced", advanced))
        return pictures
    }

    // MARK: drawing

    static func framed(_ view: AnyView, size: CGSize, dark: Bool) -> some View {
        let margin: CGFloat = 28
        return ZStack {
            LinearGradient(colors: [Theme.dynamic(0xE9E4DC, 0x2A2725), Theme.dynamic(0xD9D2C7, 0x1B1918)], startPoint: .top, endPoint: .bottom)
            ZStack(alignment: .topLeading) {
                view
                HStack(spacing: 7) {
                    Circle().fill(Color(red: 1, green: 0.37, blue: 0.34)).frame(width: 11, height: 11)
                    Circle().fill(Color(red: 1, green: 0.74, blue: 0.18)).frame(width: 11, height: 11)
                    Circle().fill(Color(red: 0.16, green: 0.78, blue: 0.25)).frame(width: 11, height: 11)
                }
                .padding(.leading, 14).padding(.top, 13)
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5))
            // Only the window outline should cast a shadow, including in ImageRenderer.
            .compositingGroup()
            .shadow(color: .black.opacity(dark ? 0.55 : 0.25), radius: 22, y: 12)
        }
        .frame(width: size.width + 2 * margin, height: size.height + 2 * margin)
        .environment(\.colorScheme, dark ? .dark : .light)
    }

    /// A view as a picture, in a window frame like the real one, without ever putting a window on screen.
    public static func render(_ view: AnyView, size: CGSize, dark: Bool) -> Data? {
        let framed = Self.framed(view, size: size, dark: dark)
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: framed)
        hosting.appearance = appearance
        let frame = NSRect(origin: .zero, size: hosting.fittingSize)
        hosting.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    struct MissingStill: Error, CustomStringConvertible {
        let name: String
        var description: String { "Could not load \(name).png. For a local build set BRIGLIA_UI_RESOURCES to App/Resources." }
    }

    /// Writes `<out>/<lang>/<light|dark>/<name>.png` for every state. Returns how many were written.
    @discardableResult
    public static func writeAll(to out: URL, only: String? = nil) throws -> Int {
        for name in ["bree-still", "bree-still-dark"] {
            guard Resources.image(name)?.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil
            else { throw MissingStill(name: name) }
        }
        _ = NSApplication.shared
        var written = 0
        for shot in all where only == nil || shot.name.contains(only!) {
            for lang in Lang.allCases {
                for dark in [false, true] {
                    let folder = out.appendingPathComponent(lang.rawValue).appendingPathComponent(dark ? "dark" : "light")
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let view = shot.view(lang)
                    let size = shot.input == nil ? shot.size : NSHostingView(rootView: view).fittingSize
                    guard let png = render(view, size: size, dark: dark) else { continue }
                    do { try png.write(to: folder.appendingPathComponent(shot.name + ".png")); written += 1 } catch {}
                }
            }
        }
        #if !TESTER
        written += writeComparisons(to: out, only: only)
        #endif
        return written
    }
}
