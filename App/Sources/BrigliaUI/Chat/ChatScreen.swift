import Foundation

/// One publication from the owner of the conversations. An empty array of
/// rows means a new chat. After a cold start while off, supply no previews.
struct ChatScreen: Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let target: AssistantTarget
        let epoch: Int
    }

    struct Assistant: Identifiable, Equatable, Sendable {
        enum State: Equatable, Sendable {
            case ready, working, starting, off, failed, unavailable

            func label(_ l: L) -> String {
                switch self {
                case .ready: return l("Ready", "Pronto")
                case .working: return l("Working", "Al lavoro")
                case .starting: return l("Starting…", "Avvio…")
                case .off: return l("Off", "Spento")
                case .failed: return l("Didn't start", "Non si è avviato")
                case .unavailable: return l("Not available", "Non disponibile")
                }
            }
        }

        enum Unread: Equatable, Sendable { case none, count(Int), dot, overflow }

        let id: AssistantTarget
        var name: String
        var character: AssistantCharacter
        var state: State = .ready
        var time = ""
        var preview = ""
        var unread: Unread = .none
        var hidden = false
        var recording = false
    }

    enum Field: Equatable, Sendable { case write, off, failed, privacy, oldCLI, unavailable, waiting }

    struct Work: Equatable, Sendable {
        var since: Date?
        var now: Date

        func label(_ l: L) -> String {
            guard let since else { return l("Working", "Al lavoro") }
            let seconds = max(0, Int(now.timeIntervalSince(since)))
            let minutes = seconds / 60
            let time = (minutes > 0 ? "\(minutes) min " : "") + "\(seconds % 60) s"
            return l("Working for \(time)", "Al lavoro da \(time)")
        }
    }

    struct Attachment: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        var thumbnail: Data?
    }

    var assistants: [Assistant]
    var selected: ID
    var ai: String
    var notice: ChatNotice
    var rows: [ChatRow] = []
    var page: ChatPage?
    /// What "Show more" under a cut answer does now. Nil: this CLI has no such command.
    var more: ChatRow.More? = .ready
    var failure: String?
    var allowsCreation = true
    var allowsSettings = true
    var allowsProvider = true
    var allowsRetry = true
    var work: Work?
    private var replacement: Field = .write
    var field: Field {
        get { assistant?.hidden == true && replacement == .write ? .privacy : replacement }
        set { replacement = newValue }
    }
    enum Prompt: Equatable, Sendable { case signin, command, unknown, stop }
    struct Recording: Equatable, Sendable {
        let id: String
        let seconds: Int
        let active: Bool
    }
    enum MicIssue: Equatable, Sendable { case provider, refused, unavailable, checking, busy }
    var recording: Recording?
    var micIssue: MicIssue?
    var prompt: Prompt?
    var note: String?
    var issue: String?
    var held = 0
    var preparingFiles = false
    var savedDraft = false
    var draft = ""
    var files: [Attachment] = []
    var showsColumn: Bool

    init(assistants: [Assistant], selected: ID, ai: String, notice: ChatNotice) {
        self.assistants = assistants
        self.selected = selected
        self.ai = ai
        self.notice = notice
        showsColumn = assistants.count > 1
    }

    var assistant: Assistant? { assistants.first { $0.id == selected.target } }
    var canStop: Bool { work != nil && field == .write }
    var canSend: Bool { !preparingFiles && (!files.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
}

enum ChatEvent: Equatable {
    case select(AssistantTarget), column(Bool), newAssistant, settings
    case assistantSettings(AssistantTarget), delete(AssistantTarget), retry(AssistantTarget)
    case provider(AssistantTarget), seen(ChatScreen.ID, String), older(ChatScreen.ID)
    case perform(Action), answer(Action?)
    case input(ChatScreen.ID, Input)

    enum Input: Equatable {
        case run, asMessage, cancel, providers, discardHeld, switchDraft, dropFailed
        case sendRecording(String), discardRecording(String)
        case outgoing(String, ChatRow.Action), more(Int)
        case edit(String), attach([URL]), picture(Data), remove(String)
        case send(String, [ChatScreen.Attachment]), microphone, stop, show, reconnect
    }
}

/// Keep the original requests, including operation ids, installation
/// selections and conditional stops. The window never infers an action
/// from the appearance of the power button.
struct ChatNotice: Equatable, Sendable {
    let title: String
    let line: String
    let lineAction: Banner.Extra?
    let primary: Banner.Extra?
    let power: Action?
    let banner: Banner?
    let question: Question?
    let update: UpdateRow?
    let provider: Action
    let phones = Action.pair
    let showStatus: Bool
    /// "Starting…", "Turning off…" or "Checking…", with nothing to add. The
    /// header says so, because a strip would push the conversation down.
    let moving: Bool
    private let starting: Bool
    let hint: String?

    init(_ face: MainFace, question: Question? = nil) {
        title = face.title
        line = face.line
        lineAction = face.lineAction
        banner = face.banner
        update = face.update?.onlyCheckFailed == true ? nil : face.update
        self.question = question
        provider = face.providerAction
        hint = face.hint
        switch face.press {
        case .start, .stop, .askBusy:
            power = face.press
            primary = nil
        case .none:
            power = nil
            primary = nil
        default:
            power = nil
            // Some repairs have their only button title in the banner.
            if let banner = face.banner, banner.action == face.press, banner.button != nil {
                primary = nil
            } else {
                primary = .init(label: face.buttonLabel, action: face.press)
            }
        }
        starting = face.row == "7"
        moving = ["3", "7", "16"].contains(face.row) && face.line.isEmpty && face.lineAction == nil && primary == nil
        // As in the grid, ordinary on/busy/off descriptions belong to the
        // power control. Keep exceptional lines, including a waiting Cancel.
        showStatus = !moving && (primary != nil || !["5", "6", "15"].contains(face.row) || face.lineAction != nil ||
            face.partlyOff || (face.hint != nil && face.row != "15"))
    }

    /// The words beside the assistant's name. One that already works says so
    /// while the others are still starting.
    func status(_ state: ChatScreen.Assistant.State, connecting: Bool = false, _ l: L) -> String {
        if connecting, state == .unavailable, !moving { return l("Connecting…", "Connessione…") }
        guard moving, state != .failed, !starting || (state != .ready && state != .working) else { return state.label(l) }
        return title
    }
}
