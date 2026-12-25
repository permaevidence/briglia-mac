#if DRIVER
import AppKit
import HostKit

/// The stories with several assistants (V10): what the window says, and the presses a person can make.
/// Every name and value is listed here, so a story cannot type text of its own.
extension VMStory {
    private static let vmNames = ["Vera", "Work", "Studio"]
    static let vmAssistantMarks = ["labAdded", "workBack", "runnerBack", "workBroken", "workMended", "workBusy", "updateHeld"]

    static func vmAssistantAccepts(_ args: [String]) -> Bool {
        switch (args.first ?? "", args.count) {
        case ("openAssistant", 2), ("openAI", 2), ("retryAssistant", 2), ("typeName", 2): return vmNames.contains(args[1])
        case ("pickCharacter", 2): return ["ginger", "tofu"].contains(args[1])
        case (let verb, 1): return ["newAssistant", "formClose", "passwordAccepted", "toFront"].contains(verb)
        default: return false
        }
    }

    static func vmAssistantPerform(_ args: [String], on model: AppModel) -> Bool {
        let value = args.count > 1 ? args[1] : ""
        let entry = model.localEntry
        var setupPage = false
        if model.needsSetup, case .assistant = model.setup { setupPage = true }
        switch args[0] {
        case "newAssistant":
            guard let open = model.newAssistantMenuAction else { return false }
            open({})
        case "openAssistant":
            guard let open = vmOpener(value, on: model) else { return false }
            open()
            return entry?.deletion != nil
        case "openAI":
            guard let open = vmOpener(value, ai: true, on: model) else { return false }
            open()
            return entry?.picker != nil
        case "retryAssistant":
            guard let input = model.assistantGridInput, let row = input.snapshot.rows.first(where: { $0.name == value }),
                  input.snapshot.allows(.retry(row.id)), let retry = model.windowRetry(for: input) else { return false }
            retry(.retry(row.id))
        case "typeName":
            if setupPage { model.setup(.assistantName(value)) }
            else if let form = entry?.panel, form.phase == .editing { form.draft.rename(value) }
            else if let form = entry?.deletion, form.phase == .review { form.name = value }
            else { return false }
        case "pickCharacter":
            guard let character = AssistantCharacter(rawValue: value) else { return false }
            if setupPage { model.setup(.assistantCharacter(character)) }
            else if let form = entry?.panel, form.phase == .editing { form.draft.pick(character) }
            else if let form = entry?.deletion, form.phase == .review { form.pick(character) }
            else { return false }
        case "toFront":
            // What a click into the window does: the list is read again.
            model.becameActive()
        case "passwordAccepted":
            AssistantLocalDeletion.vmPasswordAccepted = true
        case "formClose":
            // A form may already have closed itself.
            _ = entry?.panel?.close()
            entry?.deletion?.close()
            entry?.picker?.close()
        default: return false
        }
        return true
    }

    /// The buttons that send something. A press without a fresh status sends nothing and the form stays,
    /// so a story waits for the press to be taken ("wait 20 press=save"), as a person would press again.
    private static func vmPress(_ button: String, on model: AppModel) -> Bool {
        switch button {
        case "create":
            guard let form = model.localEntry?.panel else { return false }
            return form.create(from: form.draft.display) != nil
        case "save":
            // On a late status the page keeps the press and goes on by itself, also before the next look here.
            guard let form = model.localEntry?.deletion else { return false }
            if form.canSave { form.save() }
            return form.saving
        case "delete":
            guard let form = model.localEntry?.deletion, form.canDelete else { return false }
            if form.phase == .review { form.requestAuthentication(model.l) }
            return form.phase != .review
        case "confirm":
            guard let form = model.localEntry?.deletion else { return false }
            if form.phase == .confirm { form.confirm() }
            return form.phase != .confirm
        case "highEffort":
            // Choosing and applying go through the panel's own draft, as its buttons do.
            guard let panel = model.localEntry?.picker?.panel else { return false }
            let editor = AssistantPickerPanel.Editor(panel)
            editor.display?.select(.effort("high"))
            return editor.display?.apply() != nil
        default: return false
        }
    }

    static func vmAssistantHolds(_ field: String, _ value: String, on model: AppModel) -> Bool {
        switch field {
        case "press": return vmPress(value, on: model)
        case "assistants": return vmAssistantStates(model) == value
        case "form": return vmAssistantForm(model) == value
        case "ready":
            if value == "newAssistant" {
                // The menu has it on its own terms, so the button in the window has to be there too.
                let window = MainWindowView(face: model.face, lang: model.lang, model: model, assistants: model.assistantGridInput)
                return model.newAssistantMenuAction != nil && (window.tiles?.createAction != nil || window.offersNewAssistant)
            }
            return vmOpener(value, on: model) != nil &&
                (model.assistantGridInput == nil || vmOpener(value, ai: true, on: model) != nil)
        case "effort": // "Studio:High", from the AI line of that tile.
            let words = value.split(separator: ":").map(String.init)
            guard words.count == 2, let rows = model.assistantGridInput?.snapshot.rows else { return false }
            return rows.contains { $0.name == words[0] && $0.provider.hasSuffix(" · " + words[1]) }
        case "line": // The whole sentence, as the window has it.
            return value == "restart" && model.face.line == WindowModel.otherRunner(L(model.lang, name: model.face.name))
        case "page": return vmAssistantPage(model) == value
        case "tiles": // "Working" appears only when the assistant itself answers that it works. That is no fault.
            return vmAssistantTiles(model)?.replacingOccurrences(of: ":Working", with: ":Ready") == value
        case "offers": // "On" and "New assistant", in the window and in the menu bar.
            // Off without a question. While the status is a moment too old, the button would ask first.
            if value == "stop" { return model.face.press.kind == "stop" }
            return value == "nothing" && model.face.press.kind != "start" && !model.offersNewAssistant && model.newAssistantMenuAction == nil
        case "engine": return model.snapshot?.ownerIsOwnChild == true && model.snapshot?.owner?.version == value
        case "window":
            // The forms open only from a window in front. Ask macOS for it until it is.
            guard value == "front" else { return false }
            if NSApp.isActive, NSApp.keyWindow != nil { return true }
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first { $0.title == Flavor.appName && $0.isVisible }?.makeKeyAndOrderFront(nil)
            return false
        default: return false
        }
    }

    /// Every assistant as the window shows it, the first one first: "Vera:on,Work:off".
    static func vmAssistantStates(_ model: AppModel, at now: Double = Driver.monotonicSeconds()) -> String? {
        guard !model.needsSetup, model.question == nil else { return nil }
        guard let grid = model.assistantGridInput?.snapshot, grid.rows.count > 1 else {
            guard model.snapshot?.extras?.rows.isEmpty != false,
                  let state = ["6": "on", "15": "off"][model.face.row] else { return nil }
            return model.face.name + ":" + state
        }
        return grid.rows.map { row in
            let state = row.state.current(at: now)
            if state.didNotStart { return row.name + (grid.allows(.retry(row.id)) ? ":retry" : ":failed") }
            if state.displaysOff { return row.name + ":off" }
            if state == .terminal { return row.name + ":terminal" }
            if state.ready || state == .on { return row.name + ":on" }
            return row.name + (state.observedAt != nil && state.observation != .unavailable ? ":working" : ":unknown")
        }.joined(separator: ",")
    }

    static func vmAssistantForm(_ model: AppModel) -> String {
        if let form = model.localEntry?.panel {
            switch form.phase {
            case .editing: return "new"
            case .submitting: return "sending"
            case .applied: return "done"
            default: return "failed"
            }
        }
        if let form = model.localEntry?.deletion {
            switch form.phase {
            case .loading: return "loading"
            case .review: return "settings"
            case .authenticating: return "password"
            case .confirm: return "confirm"
            case .checking, .submitting: return "sending"
            case .applied: return "done"
            default: return "failed"
            }
        }
        if let panel = model.localEntry?.picker?.panel {
            switch panel.session.choiceState {
            case .idle: return AssistantPickerPanel.Editor(panel).display?.menu.canEdit == true ? "ai" : "loading"
            case .busy, .submitting: return "sending"
            // The tile, read again after closing, tells which AI is in use.
            case .requiresRefresh(_, .receipt(.applied)), .requiresRefresh(_, .receipt(.pending)): return "done"
            case .requiresRefresh: return "failed"
            }
        }
        return "none"
    }

    /// What the open page says at its end: "Work was deleted.", "Work is ready.". "none" once it is closed.
    private static func vmAssistantPage(_ model: AppModel) -> String {
        guard NSApp.windows.contains(where: { $0.title == Flavor.appName && $0.isVisible && $0.attachedSheet != nil })
        else { return "none" }
        if let form = model.localEntry?.deletion, form.phase == .applied { return form.saving ? "saved" : "deleted" }
        guard let form = model.localEntry?.panel, form.phase == .applied else { return "none" }
        let name = form.draft.trimmed
        let window = MainWindowView(face: model.face, lang: .en, model: model, assistants: model.assistantGridInput)
        let said = AssistantCreationSheet(panel: form, lang: .en, state: window.listed(name)).created()
        return said == name + " is ready." ? "ready" : "created"
    }

    /// The words on every tile, as the window draws them: "Vera:Ready,Work:Ready". The colours follow the words.
    /// With `summary`, the word above them comes last: ",above:2 ready". nil: the window for one assistant.
    static func vmAssistantTiles(_ model: AppModel, summary: Bool = false, at now: Double = Driver.monotonicSeconds()) -> String? {
        guard let input = model.assistantGridInput, input.snapshot.rows.count > 1 else { return nil }
        let tiles = AssistantGridView(input: input, face: model.face, lang: .en, perform: { _ in }, openSettings: {},
                                      asking: model.question != nil)
        return input.snapshot.rows.map { $0.name + ":" + tiles.shown($0, at: now).label(L(.en)) }.joined(separator: ",") +
            (summary ? ",above:" + tiles.summary(at: now) : "")
    }

    /// For the log of `hold`: only our own words and the names of the stories.
    public static func vmAssistantSays(_ field: String, on model: AppModel) -> String {
        switch field {
        case "tiles": return vmAssistantTiles(model) ?? "no tiles"
        case "page": return vmAssistantPage(model)
        default: return vmAssistantForm(model)
        }
    }

    private static func vmOpener(_ name: String, ai: Bool = false, on model: AppModel) -> (() -> Void)? {
        if let input = model.assistantGridInput, input.snapshot.rows.count > 1 {
            guard let index = input.snapshot.rows.firstIndex(where: { $0.name == name }) else { return nil }
            return ai ? model.localEntry?.provider(for: input, lang: model.lang, index: index)
                      : model.localEntry?.settings(for: input.snapshot)[index]
        }
        guard !ai, model.face.name == name else { return nil }
        return model.localEntry?.settings(name: name, character: model.face.character)
    }
}

/// One Off or On with several assistants, as `power` in a story watches it. Every tile and the word above them go
/// one way, step by step, and the window for one assistant never shows in between.
public struct VMPower {
    private let steps: [String]
    private var reached = [String: Int]()
    private var last: String?
    public private(set) var faults = 0
    public var isOver: Bool { !reached.isEmpty && reached.values.allSatisfy { $0 == steps.count - 1 } }

    public init(on: Bool) { steps = on ? ["Off", "Starting…", "Ready"] : ["Ready", "Turning off…", "Off"] }

    @MainActor public mutating func look(at model: AppModel) -> String? { look(VMStory.vmAssistantTiles(model, summary: true)) }

    /// The line for the log, or nil when nothing has changed. Allowed changes are logged as well.
    mutating func look(_ shown: String?) -> String? {
        let says = shown ?? "the window for one assistant"
        guard says != last else { return nil }
        last = says
        var fine = shown != nil
        for part in (shown ?? "").split(separator: ",") {
            let pair = part.split(separator: ":").map(String.init)
            var word = pair.last ?? ""
            // "2 ready", "1 working" and "Working" are the same step as "Ready".
            if word.lowercased().hasSuffix("ready") && word != "None ready" || word.lowercased().hasSuffix("working") { word = "Ready" }
            if word == "All off" { word = "Off" }
            let before = reached[pair[0]]
            guard let step = steps.firstIndex(of: word), before.map({ step == $0 || step == $0 + 1 }) ?? (step == 0) else {
                fine = false
                continue
            }
            reached[pair[0]] = step
        }
        if !fine { faults += 1 }
        return says + (fine ? "" : " (a fault)")
    }
}
#endif
