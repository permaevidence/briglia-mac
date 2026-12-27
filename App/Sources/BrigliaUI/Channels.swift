import Foundation
import HostKit

/// "Talk to {name} from", after setup (owner, Telegram msg 9486: "It should be easy and clean"; design §6.5): the paired
/// iPhones and the Telegram bot, in the pairing window, each removable there. Only the CLI's own operations are used:
/// - the running Briglia removes a phone over its socket by pairing (`unpair_checked`) or, on older versions, by short id;
/// - the bot is removed with `setup-api telegram-remove` or the older `apply`. A running Briglia refuses any change of
///   its bot, so the bot is removed only while Briglia is off: a running one this app started is turned off first, and
///   on again afterwards unless the bot was the last way to talk to it;
/// - changing the bot is B4's Telegram pairing, as it is (its first page says which bot it replaces).
///
/// The last way to talk to a running Briglia (the starter's own rule: Telegram, or a paired phone with the phone app
/// on) is removed only with Briglia turned off as part of it, after the user confirmed exactly that.
public struct ChannelList: Equatable, Sendable {
    public struct Phone: Equatable, Sendable {
        /// The running Briglia's id for it; nil when only the stored names are known (then it cannot be removed here).
        public var id: String?
        public var name: String
        public var pairedAt: Int?
        /// Only the running Briglia can name a pairing. A phone paired again gets a different value.
        public var pairing: String?
        /// A removal by short id could reach another phone: its id (the first characters of its
        /// key) is another listed phone's too (round 1, finding 5), or another listed phone is named like it (without case;
        /// the CLI's `unpair` falls back to a name when no id matches, should this phone go meanwhile; round 2, finding 3).
        public var shared: Bool
        public init(id: String?, name: String, pairedAt: Int? = nil, pairing: String? = nil, shared: Bool = false) {
            self.id = id; self.name = name; self.pairedAt = pairedAt; self.pairing = pairing; self.shared = shared
        }
    }

    public enum Running: Equatable, Sendable {
        /// Nothing runs, and nothing is about to start.
        case off
        /// It runs: started by this app, or elsewhere (in Terminal). By the instance that answers.
        case own(instance: String)
        case outside(instance: String)
        /// Starting, stopping, or something else on its way: nothing is offered until it settles.
        case changing
    }

    /// nil: not known.
    public var phones: [Phone]?
    public var telegram: Bool?
    /// "@handle", when known.
    public var bot: String?
    /// The phone app's switch, as saved.
    public var phoneAppOn: Bool?
    /// The running Briglia's phone link is up (only then can it remove a phone).
    public var phoneAppRunning: Bool
    /// Only the owner answering on the socket can offer removal by pairing.
    public var checksPairings = false
    public var chat = false
    public var running: Running
    public var taskActive: Bool
    /// Removed phones still to be told to erase their chat.
    public var eraseOwed: Int

    public init(phones: [Phone]? = nil, telegram: Bool? = nil, bot: String? = nil, phoneAppOn: Bool? = nil, phoneAppRunning: Bool = false,
                running: Running = .changing, taskActive: Bool = false, eraseOwed: Int = 0) {
        self.phones = phones; self.telegram = telegram; self.bot = bot; self.phoneAppOn = phoneAppOn
        self.phoneAppRunning = phoneAppRunning; self.running = running; self.taskActive = taskActive; self.eraseOwed = eraseOwed
    }

    /// At least one way to talk to it is known to exist: the window shows the list (otherwise B4's first choice).
    public var hasAny: Bool { telegram == true || !(phones ?? []).isEmpty }

    var instance: String? {
        switch running {
        case .own(let i), .outside(let i): return i
        default: return nil
        }
    }
}

/// What the starter's rule needs to start Briglia, and so what removing one way leaves (Pass/Checks: Telegram, or a paired
/// phone with the phone app on). nil: it cannot be told now (a fact not known), and nothing is removed then.
public enum ChannelRules {
    public static func hasChannel(telegram: Bool, phones: Int, phoneAppOn: Bool) -> Bool { telegram || (phones >= 1 && phoneAppOn) }

    /// Removing one phone leaves no way to talk to it.
    public static func lastAfterRemovingPhone(_ list: ChannelList) -> Bool? {
        if list.chat { return false }
        guard let telegram = list.telegram, let phones = list.phones, let on = list.phoneAppOn else { return nil }
        return !hasChannel(telegram: telegram, phones: phones.count - 1, phoneAppOn: on)
    }

    /// The stored facts establish that nothing is left to talk to Briglia through (true), that a way is left (false), or
    /// neither (nil). Partial facts count when they settle it (round 3, finding 2): no Telegram, and the phone app off or no
    /// phone paired, is nothing left whatever the other fact is.
    public static func nothingLeft(telegram: Bool?, phones: Int?, phoneAppOn: Bool?) -> Bool? {
        if telegram == true { return false }
        if let phones, phones >= 1, phoneAppOn == true { return false }
        if telegram == false, phoneAppOn == false || phones == 0 { return true }
        return nil
    }

    /// Removing the bot leaves no way to talk to it.
    public static func lastAfterRemovingBot(_ list: ChannelList) -> Bool? {
        if list.chat { return false }
        guard let phones = list.phones, let on = list.phoneAppOn else { return nil }
        return !hasChannel(telegram: false, phones: phones.count, phoneAppOn: on)
    }

    /// The running Briglia's phone list (its `phone` status), or nil: no answer, not `ok`, or a list it could not read.
    static func phones(_ answer: [String: Any]?) -> (phones: [ChannelList.Phone], eraseOwed: Int)? {
        guard let answer, answer["ok"] as? Bool == true, let status = answer["status"] as? [String: Any],
              status["known"] as? Bool == true, let list = status["phones"] as? [[String: Any]] else { return nil }
        var phones: [ChannelList.Phone] = []
        for entry in list {
            guard let id = entry["id"] as? String, !id.isEmpty else { return nil }
            let name = (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            phones.append(.init(id: id, name: name, pairedAt: (entry["paired_at"] as? NSNumber).map { Int($0.doubleValue) },
                                pairing: pairing(entry["pairing"])))
        }
        for i in phones.indices {
            guard let id = phones[i].id else { continue }
            let others = phones.indices.filter { $0 != i }
            if others.contains(where: { phones[$0].id == id || phones[$0].name.caseInsensitiveCompare(id) == .orderedSame }) { phones[i].shared = true }
        }
        return (phones, (status["erase_owed"] as? NSNumber)?.intValue ?? 0)
    }

    private static func pairing(_ field: Any?) -> String? {
        guard let value = field as? String, value.utf8.count == 32,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return value
    }

    /// A checked removal must still name the same pairing. For plain unpair, both lists must
    /// rule out another phone that the same short id could reach.
    static func phoneProblem(_ phone: ChannelList.Phone, in phones: [ChannelList.Phone], byPairing pairing: String?) -> String? {
        let matches: [ChannelList.Phone]
        if let pairing {
            matches = phones.filter { $0.pairing == pairing }
            if matches.isEmpty, phones.contains(where: { $0.id == phone.id && $0.pairing == nil }) { return "briglia_changed" }
        } else {
            matches = phones.filter { $0.id == phone.id }
            if phone.shared || matches.count > 1 || matches.first?.shared == true { return "shared_id" }
        }
        guard matches.count == 1, let current = matches.first, current.id == phone.id,
              current.name == phone.name, current.pairedAt == phone.pairedAt else { return "gone" }
        return nil
    }

    /// The stored bot's masked token (`setup-api status`), when it can tell one bot from another: the CLI shows the
    /// token's first five and last four characters ("12345…wxyz"; a short one is only "•••", and tells nothing).
    static func botToken(_ telegram: [String: Any]?) -> String? {
        guard telegram?["configured"] as? Bool == true, let token = telegram?["masked_token"] as? String, token.contains("…") else { return nil }
        return token
    }

    /// The stored bot is the one a question was asked about (round 2, finding 1): by its masked token, which must be the
    /// one read before the question was shown. Its @handle is a name the CLI keeps for display and does not update when
    /// the token is replaced, so it never identifies the bot; two handles that are both known and differ still say that
    /// it is another one.
    static func sameBot(_ telegram: [String: Any]?, token: String, handle: String?) -> Bool {
        guard let stored = botToken(telegram), stored == token else { return false }
        func plain(_ s: String?) -> String? {
            guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
            return (s.hasPrefix("@") ? String(s.dropFirst()) : s).lowercased()
        }
        if let a = plain(telegram?["bot_username"] as? String), let b = plain(handle), a != b { return false }
        return true
    }
}

/// How the bot is removed: Briglia is off (`now`); it runs here and turns off for a moment (`pause`); or the bot is the
/// last way to talk to it, which then stays off (`turnOff`).
public enum BotRemoval: String, Equatable, Sendable { case now, pause, turnOff }

public enum ChannelWork: Equatable, Sendable {
    case removingPhone(String)
    case turningOff
    case checkingBot
    case removingBot
}

public enum ChannelDone: Equatable, Sendable {
    case phoneRemoved(name: String, erase: Bool, turningOff: Bool)
    /// `startingAgain`: Briglia was on and starts again; `off`: it stays off (the bot was its last way).
    case botRemoved(startingAgain: Bool, off: Bool)
}

public enum ChannelScreen: Equatable, Sendable {
    case list
    /// Keep the exact row through confirmation, including the pairing and the user's erase choice.
    /// The CLI can require a turn-off confirmation even when the list still shows another phone.
    case confirmPhone(phone: ChannelList.Phone, turnOff: Bool, erase: Bool, cliLast: Bool = false)
    /// The bot's removal to confirm: the bot saved now, by its masked token (bound to the question); its cached @handle is
    /// never shown as its identity (round 3, finding 1).
    case confirmBot(how: BotRemoval)
    case working(ChannelWork)
    case done(ChannelDone)
    /// It was not done (or not known to be): a code the window words, and the CLI's own words when it gave them.
    case failed(code: String, message: String?)
    /// A plain removal left a running Briglia no way to talk to it (another way was removed at the same moment; the CLI's
    /// `unpair` cannot be told how many must stay; round 1, finding 4). Briglia is not turned off unasked: the user
    /// chooses, here.
    case noWayLeft(phone: String)
    /// Briglia, turned off here for the bot's removal, is not turned on again: what is stored leaves no way to talk to it
    /// (round 2, finding 2). `removedHere`: the bot was removed by this removal; otherwise it went elsewhere meanwhile.
    case staysOff(removedHere: Bool)
}

public enum ChannelEvent: Equatable, Sendable {
    case removePhone(id: String, pairing: String? = nil)
    case setErase(Bool)
    case confirmPhone
    case removeBot
    case confirmBot
    /// On `noWayLeft`: turn Briglia off now (its confirmed Off).
    case turnOff
    /// Back to the list (from a question or a result).
    case back
}

/// The list and the removals (owned by the model, so a removal under way outlives the window).
@MainActor
final class ChannelDesk {
    struct Port {
        var snapshot: () -> Snapshot?
        /// A `phone` request (action and fields) to whatever answers on this socket, and its answer (nil: none).
        var phone: (_ action: [String: Any], _ socket: URL, _ then: @escaping ([String: Any]?) -> Void) -> Void
        /// The setup-api verb and its request. An older binary refuses the guarded verb before acting.
        var apply: (_ body: [String: Any], _ operation: String, _ then: @escaping ([String: Any]?) -> Void) -> Void
        /// `setup-api status` (the stored settings: the bot's handle and masked token) and `setup-api discover` (the stored
        /// facts: phones paired, the phone switch), read now; nil: no answer.
        var status: (_ then: @escaping ([String: Any]?) -> Void) -> Void
        var discover: (_ then: @escaping (Discovered?) -> Void) -> Void
        /// Withdraws the starter's pending operation with this id.
        var cancel: (_ id: String) -> Void
        /// The app's own Off, for this instance (`confirmed`: whatever it is doing), and its own On.
        var stop: (_ instance: String?, _ confirmed: Bool) -> Void
        var start: () -> Void
        var now: () -> Int
    }

    /// How long a removal waits for Briglia to turn off before it gives up (nothing removed then).
    static let offLimit = 60
    /// How often the window's list asks the running Briglia for its phones.
    static let readEvery = 3

    private(set) var screen: ChannelScreen = .list { didSet { if screen != oldValue { changed?() } } }
    private(set) var list = ChannelList() { didSet { if list != oldValue { changed?() } } }
    var changed: (() -> Void)?
    private let port: Port

    /// The running Briglia's phone list, by the instance that gave it.
    private var phoneList: (instance: String, phones: [ChannelList.Phone], eraseOwed: Int)?
    private var reading = false
    /// When the running Briglia was last asked for its phones (nil: not yet, or asked to read again now).
    private var lastRead: Int?
    /// The window shows the list: it is kept fresh.
    var visible = false {
        didSet {
            guard visible != oldValue else { return }
            if visible { lastRead = nil; refresh() } else if job == nil { screen = .list }
        }
    }

    /// The removal under way. Every answer belongs to one attempt; a later one makes it late, and it does nothing.
    private enum Job: Equatable {
        case phone(attempt: Int)
        /// The bot's stored settings read before its question is shown: the question is bound to its masked token.
        case botAsking(attempt: Int)
        /// Briglia, turned off for the removal, about to be turned on again: the stored facts read first.
        case turningOnAgain(attempt: Int)
        /// The bot: its stored settings read again before anything is done.
        case botChecking(attempt: Int, how: BotRemoval)
        /// The bot: Briglia asked to turn off at `since` (by this instance), then the removal, then On again for `pause`.
        /// `token`: the bot's masked token as read at confirmation, which must still be the stored one before the removal.
        case botWaitingForOff(attempt: Int, how: BotRemoval, instance: String, since: Int, token: String)
        case botRechecking(attempt: Int, how: BotRemoval)
        case botRemoving(attempt: Int, how: BotRemoval)
    }
    private var job: Job?
    private var attempt = 0
    /// What the bot's question showed, bound to it (round 1, finding 1): the bot's handle, the installation (its data
    /// root), the running instance, and the bot's masked token as read before the question was shown (round 2, finding 1).
    /// Evidence that changes sends the window back to the list, before anything is done.
    private struct BotQuestion: Equatable {
        var bot: String?
        var root: String?
        var instance: String?
        var token: String
        var cliLast = false
    }
    private var botQuestion: BotQuestion?
    /// A pause refused by the CLI, kept until the follow-up question can be shown.
    private var lastWayBot: BotQuestion?
    /// The instance a phone was just removed from, for `noWayLeft`'s Off.
    private var noWayInstance: String?

    init(port: Port) { self.port = port }

    /// Busy with a removal (the window's other choices wait).
    var busy: Bool { job != nil }

    // MARK: the list

    func tick() {
        refresh()
        advance()
        if visible, job == nil, screen == .failed(code: "now_last_on_again", message: nil),
           lastWayBot != nil, case .own = list.running, list.telegram == true {
            readBotForQuestion(afterRestart: true)
        }
    }

    func refresh() {
        let s = port.snapshot()
        var next = Self.make(s, phoneList: phoneList)
        // The phone list belongs to the instance that gave it: another one (a restart) reads its own.
        if let owner = s?.owner, phoneList?.instance != owner.instanceID { phoneList = nil; next = Self.make(s, phoneList: nil) }
        if s?.owner == nil { phoneList = nil }
        list = next
        guard visible || job != nil, let owner = s?.owner, owner.phoneSwitchRunning, let root = s?.adoption?.dataRoot, !reading,
              lastRead.map({ port.now() - $0 >= Self.readEvery }) ?? true else { return }
        reading = true
        lastRead = port.now()
        let instance = owner.instanceID
        port.phone(["action": "status"], DataRoot(root).socket) { [weak self] answer in
            guard let self else { return }
            self.reading = false
            guard self.port.snapshot()?.owner?.instanceID == instance, let read = ChannelRules.phones(answer) else { return }
            self.phoneList = (instance, read.phones, read.eraseOwed)
            self.list = Self.make(self.port.snapshot(), phoneList: self.phoneList)
        }
    }

    /// The list from the starter's snapshot, and the running Briglia's own phone list when it gave one.
    static func make(_ s: Snapshot?, phoneList: (instance: String, phones: [ChannelList.Phone], eraseOwed: Int)?) -> ChannelList {
        var l = ChannelList()
        guard let s else { return l }
        let owner = s.owner
        let display = owner?.display ?? s.stored?.display
        l.chat = s.hasChat
        l.telegram = owner != nil ? owner?.telegram : s.stored?.telegram
        l.bot = l.telegram == true ? display?.telegramBot : nil
        l.phoneAppOn = owner != nil ? owner?.phoneSwitchSaved : s.stored?.phoneSwitchSaved
        l.phoneAppRunning = owner?.phoneSwitchRunning ?? false
        l.checksPairings = owner?.capabilities?.contains("unpair_checked") == true
        l.taskActive = owner?.taskActive ?? false
        if let owner, let read = phoneList, read.instance == owner.instanceID {
            l.phones = read.phones
            l.eraseOwed = read.eraseOwed
        } else if let names = display?.phones {
            l.phones = names.map { ChannelList.Phone(id: nil, name: $0) }
        }
        if let owner, s.observed == true {
            l.running = s.ownerIsOwnChild ? .own(instance: owner.instanceID) : .outside(instance: owner.instanceID)
        } else if s.observed == true, s.recordsReadable, !s.leaseNotKnown, s.desired != "running", s.pending == nil, !s.leaseHeld,
                  s.launch.map({ $0.phase == "ended" }) ?? true {
            // Off only from records and a lease that could be read (round 1, note): what cannot be read is not "off".
            l.running = .off
        } else {
            l.running = .changing
        }
        return l
    }

    // MARK: what the user does

    func handle(_ event: ChannelEvent) {
        switch event {
        case .removePhone(let id, let pairing):
            guard job == nil, screen == .list, list.instance != nil, list.phoneAppRunning,
                  let last = ChannelRules.lastAfterRemovingPhone(list),
                  let phone = list.phones?.first(where: { $0.id == id && $0.pairing == pairing }) else { return }
            if list.checksPairings {
                guard phone.pairing != nil else { return screen = .failed(code: "briglia_changed", message: nil) }
            } else if phone.shared { return }
            screen = .confirmPhone(phone: phone, turnOff: last, erase: false)
        case .setErase(let on):
            guard job == nil, case .confirmPhone(let phone, let turnOff, _, let cliLast) = screen else { return }
            screen = .confirmPhone(phone: phone, turnOff: turnOff, erase: on, cliLast: cliLast)
        case .confirmPhone:
            guard job == nil, case .confirmPhone(let phone, let turnOff, let erase, let cliLast) = screen else { return }
            removePhone(phone, erase: erase, confirmedTurnOff: turnOff, cliLast: cliLast)
        case .removeBot:
            guard job == nil, screen == .list, list.telegram == true else { return }
            switch list.running {
            case .outside: return screen = .failed(code: "terminal", message: nil)
            case .changing: return
            case .off, .own: break
            }
            readBotForQuestion()
        case .confirmBot:
            guard job == nil, case .confirmBot(let how) = screen, let question = botQuestion else { return }
            removeBot(how, question)
        case .turnOff:
            guard job == nil, case .noWayLeft = screen, let instance = noWayInstance else { return }
            noWayInstance = nil
            port.stop(instance, true)
            screen = .list
        case .back:
            guard job == nil else { return }
            screen = .list
            botQuestion = nil
            noWayInstance = nil
            lastRead = nil
            refresh()
        }
    }

    /// Read the stored bot before showing either question. After a refused pause the new question
    /// belongs to the restarted instance, but only for the same installation and bot.
    private func readBotForQuestion(afterRestart: Bool = false) {
        attempt += 1
        let mine = attempt
        job = .botAsking(attempt: mine)
        screen = .working(.checkingBot)
        port.status { [weak self] reply in
            guard let self, self.job == .botAsking(attempt: mine) else { return }
            self.job = nil
            self.refresh()
            guard let reply else { return self.screen = .failed(code: "bot_not_read", message: nil) }
            let telegram = reply["telegram"] as? [String: Any]
            guard telegram?["configured"] as? Bool == true, self.list.telegram == true else {
                return self.screen = .failed(code: "bot_changed", message: nil)
            }
            guard let token = ChannelRules.botToken(telegram) else { return self.screen = .failed(code: "bot_not_identified", message: nil) }
            guard ChannelRules.sameBot(telegram, token: token, handle: self.list.bot) else { return self.screen = .failed(code: "bot_changed", message: nil) }
            self.askAboutBot(token: token, afterRestart: afterRestart)
        }
    }

    private func askAboutBot(token: String, afterRestart: Bool) {
        let root = port.snapshot()?.adoption?.dataRoot
        let cliLast = !list.chat && lastWayBot?.token == token && lastWayBot?.root == root && lastWayBot?.bot == list.bot
        if !cliLast { lastWayBot = nil }
        if afterRestart {
            guard cliLast else { return screen = .failed(code: "bot_changed", message: nil) }
            guard case .own = list.running else { return screen = .list }
        }
        switch list.running {
        case .off:
            lastWayBot = nil
            botQuestion = BotQuestion(bot: list.bot, root: root, instance: nil, token: token)
            screen = .confirmBot(how: .now)
        case .own(let instance):
            guard let listedLast = ChannelRules.lastAfterRemovingBot(list) else { return screen = .list }
            let last = cliLast || listedLast
            // Turned off for a moment only when it is not working on something (it would stop that).
            if !last, list.taskActive { return screen = .failed(code: "busy", message: nil) }
            botQuestion = BotQuestion(bot: list.bot, root: root, instance: instance, token: token, cliLast: cliLast)
            lastWayBot = nil
            screen = .confirmBot(how: last ? .turnOff : .pause)
        case .outside:
            screen = .failed(code: "terminal", message: nil)
        case .changing:
            screen = .list
        }
    }

    // MARK: a phone

    /// Re-read the list before removing the confirmed phone. Only the user's answer to the turn-off
    /// question allows removing the last way, even when the owner and the list disagree.
    private func removePhone(_ phone: ChannelList.Phone, erase: Bool, confirmedTurnOff: Bool, cliLast: Bool) {
        guard let id = phone.id else { return }
        let name = phone.name
        guard let s = port.snapshot(), let owner = s.owner, let root = s.adoption?.dataRoot else { return screen = .failed(code: "not_running", message: nil) }
        attempt += 1
        let mine = attempt
        job = .phone(attempt: mine)
        screen = .working(.removingPhone(name))
        let socket = DataRoot(root).socket
        let instance = owner.instanceID
        port.phone(["action": "status"], socket) { [weak self] answer in
            guard let self, self.job == .phone(attempt: mine) else { return }
            guard let now = self.port.snapshot(), now.owner?.instanceID == instance, let read = ChannelRules.phones(answer) else {
                self.job = nil
                return self.screen = .failed(code: "no_answer", message: nil)
            }
            self.phoneList = (instance, read.phones, read.eraseOwed)
            self.list = Self.make(now, phoneList: self.phoneList)
            let checked = self.list.checksPairings
            let pairing = checked ? phone.pairing : nil
            if checked, pairing == nil {
                self.job = nil
                return self.screen = .failed(code: "briglia_changed", message: nil)
            }
            if let problem = ChannelRules.phoneProblem(phone, in: read.phones, byPairing: pairing) {
                self.job = nil
                return self.screen = .failed(code: problem, message: nil)
            }
            guard let listedLast = ChannelRules.lastAfterRemovingPhone(self.list) else {
                self.job = nil
                return self.screen = .failed(code: "not_known", message: nil)
            }
            let last = !self.list.chat && (cliLast || listedLast)
            // Now the last way, and the user did not confirm turning Briglia off: asked again (the switch kept).
            if last, !confirmedTurnOff {
                self.job = nil
                return self.screen = .confirmPhone(phone: phone, turnOff: true, erase: erase)
            }
            let chat = self.list.chat
            var request: [String: Any]
            if let pairing {
                request = ["action": "unpair_checked", "pairing": pairing, "erase": erase]
                if !chat { request["keep_a_way"] = !confirmedTurnOff }
            } else {
                request = ["action": "unpair", "phone": id, "erase": erase]
            }
            self.port.phone(request, socket) { [weak self] reply in
                guard let self, self.job == .phone(attempt: mine) else { return }
                self.job = nil
                self.lastRead = nil
                guard let reply else { return self.screen = .failed(code: "no_answer", message: nil) }
                if checked {
                    // A different owner may have answered. Only a JSON true confirms it understood the guard.
                    guard let mark = reply["checked"] as? NSNumber, CFGetTypeID(mark) == CFBooleanGetTypeID(), mark.boolValue else {
                        return self.screen = .failed(code: "briglia_changed", message: nil)
                    }
                    switch reply["code"] as? String {
                    case "last_way"?:
                        if chat { return self.screen = .failed(code: "briglia_changed", message: nil) }
                        return self.screen = .confirmPhone(phone: phone, turnOff: true, erase: erase, cliLast: true)
                    case "gone"?: return self.screen = .failed(code: "gone", message: nil)
                    case "unavailable"?: return self.screen = .failed(code: "unavailable", message: nil)
                    default: break
                    }
                }
                guard reply["ok"] as? Bool == true else {
                    return self.screen = .failed(code: reply["code"] as? String ?? "refused", message: reply["message"] as? String)
                }
                // What is left, as the CLI answers it (another way may have gone, or come, meanwhile); a reply without its
                // list is asked about in the stored facts. Briglia is turned off only when what is left is known to be
                // nothing (round 2, note): never on the decision made before.
                let decide: (Bool?) -> Void = { [weak self] noneLeft in
                    guard let self else { return }
                    switch (last, noneLeft) {
                    case (true, true?):
                        // The last way gone, as the user confirmed: Briglia turns off (whatever it is doing).
                        self.port.stop(instance, true)
                        self.screen = .done(.phoneRemoved(name: name, erase: erase, turningOff: true))
                    case (false, true?):
                        // Another way went at the same moment: never turned off unasked; the user chooses.
                        self.noWayInstance = instance
                        self.screen = .noWayLeft(phone: name)
                    default:
                        self.screen = .done(.phoneRemoved(name: name, erase: erase, turningOff: false))
                    }
                    self.refresh()
                }
                if chat { return decide(false) }
                if let after = ChannelRules.phones(reply), let telegram = self.list.telegram, let on = self.list.phoneAppOn {
                    self.phoneList = (instance, after.phones, after.eraseOwed)
                    return decide(!ChannelRules.hasChannel(telegram: telegram, phones: after.phones.count, phoneAppOn: on))
                }
                self.job = .phone(attempt: mine)
                self.port.discover { [weak self] facts in
                    guard let self, self.job == .phone(attempt: mine) else { return }
                    self.job = nil
                    guard let facts, let telegram = facts.telegram, let phones = facts.phonesPaired, let on = facts.phoneSwitchSaved else { return decide(nil) }
                    decide(!ChannelRules.hasChannel(telegram: telegram, phones: phones, phoneAppOn: on))
                }
            }
        }
    }

    // MARK: the bot

    /// The question's evidence first (round 1, finding 1): the same installation, Telegram still paired with the bot it
    /// named, the same running instance; then the bot's stored settings read now, with the masked token the question was
    /// bound to (round 2, finding 1). Anything else goes back to the list, or says so, before anything is stopped or
    /// removed. That token is read again right before the removal.
    private func removeBot(_ how: BotRemoval, _ question: BotQuestion) {
        refresh()
        guard port.snapshot()?.adoption?.dataRoot == question.root, list.telegram == true, list.bot == question.bot else {
            botQuestion = nil
            return screen = .list
        }
        switch (how, list.running) {
        case (.now, .off): break
        case (.pause, .own(let i)), (.turnOff, .own(let i)):
            guard i == question.instance, let last = ChannelRules.lastAfterRemovingBot(list),
                  (question.cliLast || last) == (how == .turnOff) else {
                botQuestion = nil
                return screen = .list
            }
            if how == .pause, list.taskActive { return screen = .failed(code: "busy", message: nil) }
        default:
            botQuestion = nil
            return screen = .list
        }
        attempt += 1
        let mine = attempt
        job = .botChecking(attempt: mine, how: how)
        screen = .working(.checkingBot)
        port.status { [weak self] reply in
            guard let self, self.job == .botChecking(attempt: mine, how: how) else { return }
            let telegram = reply?["telegram"] as? [String: Any]
            guard ChannelRules.sameBot(telegram, token: question.token, handle: question.bot) else {
                self.job = nil
                return self.screen = .failed(code: reply == nil ? "bot_not_read" : "bot_changed", message: nil)
            }
            let token = question.token
            self.refresh()
            switch how {
            case .now:
                guard self.list.running == .off else { self.job = nil; return self.screen = .list }
                self.job = .botRemoving(attempt: mine, how: .now)
                self.sendBotRemoval(mine, .now, token: token, status: reply)
            case .pause, .turnOff:
                guard case .own(let instance) = self.list.running, instance == question.instance else { self.job = nil; return self.screen = .list }
                self.job = .botWaitingForOff(attempt: mine, how: how, instance: instance, since: self.port.now(), token: token)
                self.screen = .working(.turningOff)
                self.port.stop(instance, how == .turnOff)
            }
        }
    }

    /// The removal waits for Briglia to be off, within the limit (checked first, also when Off is seen late; round 1, note);
    /// it gives up (nothing removed) when another Briglia answers meanwhile. A pause given up is withdrawn: its pending Off
    /// cancelled, and On asked for.
    private func advance() {
        guard case .botWaitingForOff(let mine, let how, let instance, let since, let token) = job else { return }
        if port.now() - since >= Self.offLimit {
            // Not off within the limit: nothing is removed, and the Off asked for it is withdrawn (it was for the removal).
            return turnOnAgain(mine, removedHere: false, failure: "did_not_stop_on_again")
        }
        switch list.running {
        case .off:
            job = .botRechecking(attempt: mine, how: how)
            recheckBeforeRemoval(mine, how, token: token)
        case .own(let now) where now == instance:
            break
        case .changing:
            break
        case .own, .outside:
            // Turned on again meanwhile (by the user, or elsewhere): nothing is removed.
            job = nil
            screen = .failed(code: "turned_on", message: nil)
        }
    }

    /// Right before the removal, with Briglia off: the bot is still the one confirmed (its masked token, and its handle),
    /// and, for a pause, removing it still leaves a way to talk to Briglia, from the stored facts read now (round 1,
    /// finding 2). Otherwise nothing is removed, and a Briglia turned off for this is turned on again when a way to talk
    /// to it is left (round 2, finding 2).
    private func recheckBeforeRemoval(_ mine: Int, _ how: BotRemoval, token: String) {
        let question = botQuestion
        port.status { [weak self] reply in
            guard let self, self.job == .botRechecking(attempt: mine, how: how) else { return }
            let telegram = reply?["telegram"] as? [String: Any]
            guard ChannelRules.sameBot(telegram, token: token, handle: question?.bot) else {
                return self.turnOnAgain(mine, removedHere: false, failure: "bot_changed_on_again")
            }
            guard how == .pause else {
                self.job = .botRemoving(attempt: mine, how: how)
                return self.sendBotRemoval(mine, how, token: token, status: reply)
            }
            self.port.discover { [weak self] facts in
                guard let self, self.job == .botRechecking(attempt: mine, how: how) else { return }
                if facts?.telegram == false {
                    // The bot went elsewhere meanwhile: nothing is removed here; the facts read are kept for the decision
                    // to turn it on again, partial ones included (round 3, finding 2).
                    return self.turnOnAgain(mine, removedHere: false, failure: "bot_changed_on_again", facts: .read(facts))
                }
                if let facts, Finder.supportsChat(facts.version) == true {
                    self.job = .botRemoving(attempt: mine, how: .pause)
                    return self.sendBotRemoval(mine, .pause, token: token, status: reply, chat: true)
                }
                guard let facts, let phones = facts.phonesPaired, let on = facts.phoneSwitchSaved else {
                    // What else talks to it cannot be told: the bot is kept.
                    return self.turnOnAgain(mine, removedHere: false, failure: "not_known_on_again", facts: .read(facts))
                }
                guard ChannelRules.hasChannel(telegram: false, phones: phones, phoneAppOn: on) else {
                    // The bot became the last way: it is kept.
                    return self.turnOnAgain(mine, removedHere: false, failure: "now_last_on_again", facts: .read(facts))
                }
                self.job = .botRemoving(attempt: mine, how: .pause)
                self.sendBotRemoval(mine, .pause, token: token, status: reply, chat: false)
            }
        }
    }

    /// Only the status that just checked the question's mask while Briglia was off tells us which verb to send.
    private func sendBotRemoval(_ mine: Int, _ how: BotRemoval, token: String, status: [String: Any]?, chat: Bool? = nil) {
        screen = .working(.removingBot)
        let guarded = (status?["capabilities"] as? [String])?.contains("telegram_remove") == true
        let supportsChat = chat ?? (status?["version"] as? String).flatMap(Finder.supportsChat) ?? list.chat
        var body: [String: Any] = guarded ? ["expect_masked_token": token] : ["telegram": ["remove": true]]
        if guarded && !supportsChat { body["keep_a_way"] = how == .pause }
        port.apply(body, guarded ? "telegram-remove" : "apply") { [weak self] reply in
            guard let self, self.job == .botRemoving(attempt: mine, how: how) else { return }
            let question = self.botQuestion
            self.botQuestion = nil
            let ok = reply?["ok"] as? Bool == true
            let error = reply?["error"] as? [String: Any]
            if guarded, !ok, let code = error?["code"] as? String {
                if how == .pause, code == "bot_changed" || code == "last_way" {
                    if code == "last_way" { self.lastWayBot = question }
                    return self.turnOnAgain(mine, removedHere: false, failure: code == "bot_changed" ? "bot_changed_on_again" : "now_last_on_again")
                }
                if code == "bot_changed" {
                    self.job = nil
                    self.screen = .failed(code: "bot_changed", message: nil)
                    return self.refresh()
                }
            }
            // A lost reply is "not known" (the bot may be gone), in words for the bot (round 1, note).
            let suffix = how == .pause ? "_on_again" : how == .turnOff ? "_off" : ""
            let failure = (reply == nil ? "bot_unknown" : "bot_not_removed") + suffix
            let message = error?["message"] as? String ?? reply?["message"] as? String
            // Turned off for a moment only: on again, whether or not the bot went, when a way to talk to it is left.
            if how == .pause {
                return self.turnOnAgain(mine, removedHere: ok, failure: ok ? nil : failure, message: message)
            }
            self.job = nil
            self.screen = ok ? .done(.botRemoved(startingAgain: false, off: how == .turnOff)) : .failed(code: failure, message: message)
            self.refresh()
        }
    }

    /// The stored facts a decision to turn Briglia on again uses: read now, or just read.
    enum Facts { case toRead, read(Discovered?) }

    /// Briglia, turned off here for the bot's removal, is turned on again (its Off withdrawn first while still pending: a
    /// Start does nothing then) only when the stored facts leave a way to talk to it: Telegram, or a paired phone with the
    /// phone app on (round 2, finding 2). Facts that establish nothing is left keep it off, and pairing is offered; facts
    /// that cannot be read leave it as it was before, on. A Briglia that never turned off needs nothing. `failure`: what
    /// is said once it is on again (nil: the bot was removed).
    private func turnOnAgain(_ mine: Int, removedHere: Bool, failure: String?, message: String? = nil, facts: Facts = .toRead) {
        withdrawPendingOff()
        job = .turningOnAgain(attempt: mine)
        let decide: (Discovered?) -> Void = { [weak self] facts in
            guard let self, self.job == .turningOnAgain(attempt: mine) else { return }
            self.job = nil
            self.refresh()
            // Kept off only when it is off, and nothing is left to talk to it through (a Briglia that never turned off is
            // asked for On all the same: as before, that changes nothing).
            let stillOn: Bool
            switch self.list.running {
            case .own, .outside: stillOn = true
            default: stillOn = false
            }
            if !stillOn, let facts, Finder.supportsChat(facts.version) != true, ChannelRules.nothingLeft(telegram: facts.telegram, phones: facts.phonesPaired, phoneAppOn: facts.phoneSwitchSaved) == true {
                return self.screen = .staysOff(removedHere: removedHere)
            }
            self.port.start()
            self.screen = failure.map { .failed(code: $0, message: message) } ?? .done(.botRemoved(startingAgain: true, off: false))
            self.refresh()
        }
        switch facts {
        case .read(let known): decide(known)
        case .toRead: port.discover(decide)
        }
    }

    /// A pending Off this window asked for is withdrawn (a Start would do nothing while it is pending).
    private func withdrawPendingOff() {
        if let pending = port.snapshot()?.pending, pending.kind == "stop" { port.cancel(pending.id) }
    }

    /// The app is quitting: a Briglia this window turned off only for a moment is turned on again (its Off withdrawn if it
    /// is still pending: a Start would do nothing then; round 1, note), unless the stored facts the starter last read say
    /// nothing is left to talk to it through (round 2, finding 2; at quit nothing more can be read).
    func quitting() {
        switch job {
        case .botWaitingForOff(_, .pause, _, _, _)?, .botRechecking(_, .pause)?, .botRemoving(_, .pause)?, .turningOnAgain?:
            job = nil
            withdrawPendingOff()
            if let facts = port.snapshot()?.stored, Finder.supportsChat(facts.version) != true,
               ChannelRules.nothingLeft(telegram: facts.telegram, phones: facts.phonesPaired, phoneAppOn: facts.phoneSwitchSaved) == true {
                return
            }
            port.start()
        default:
            break
        }
    }
}
