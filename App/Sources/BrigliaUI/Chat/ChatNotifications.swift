import AppKit
import HostKit
import UserNotifications

@MainActor
protocol ChatNotifications: AnyObject {
    var clicked: ((ChatScreen.ID) -> Void)? { get set }
    func allowed() async -> Bool
    func post(_ id: ChatScreen.ID, title: String, body: String)
    /// Read, hidden or deleted: what macOS still shows of this chat goes away.
    func clear(_ target: AssistantTarget)
}

@MainActor
final class MacChatNotifications: NSObject, ChatNotifications, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private var permission: Task<Bool, Never>?
    var clicked: ((ChatScreen.ID) -> Void)?

    override init() {
        super.init()
        center.delegate = self
    }

    func allowed() async -> Bool {
        if let permission { return await permission.value }
        let request = Task { [center] in
            (try? await center.requestAuthorization(options: [.alert])) == true
        }
        permission = request
        return await request.value
    }

    func post(_ id: ChatScreen.ID, title: String, body: String) {
        guard let data = try? JSONEncoder().encode(id.target) else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = ["target": data, "epoch": id.epoch]
        content.threadIdentifier = Self.thread(id.target)
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil),
                   withCompletionHandler: nil)
    }

    private nonisolated static func thread(_ target: AssistantTarget) -> String { "chat-\(target.profileID)-\(target.generation)" }

    func clear(_ target: AssistantTarget) {
        let thread = Self.thread(target)
        center.getDeliveredNotifications { shown in
            let old = shown.filter { $0.request.content.threadIdentifier == thread }.map(\.request.identifier)
            if !old.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: old) }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let data = info["target"] as? Data, let epoch = info["epoch"] as? Int,
              let target = try? JSONDecoder().decode(AssistantTarget.self, from: data) else { return }
        await MainActor.run { self.clicked?(.init(target: target, epoch: epoch)) }
    }
}

extension ChatModel {
    func announce(_ state: ChatState, _ chat: Conversation) {
        guard let notifications else { return }
        let id = chat.id
        let greeting = state.greeting
        let privateMode = state.privacy
        for message in state.announcements where chat.announced.insert(message.id).inserted {
            guard !front(id.target) else { continue }
            Task { [weak self, weak chat] in
                guard await notifications.allowed(), let self, let chat,
                      self.chats[id.target] === chat, chat.greeting == greeting, chat.connected,
                      !self.front(id.target), !chat.held else { return }
                let line = (message.text ?? "").prefix(121).prefix { !$0.isNewline }
                let preview = String(line.prefix(120)) + (line.count > 120 ? "…" : "")
                notifications.post(id, title: chat.member.assistant.name,
                                   body: privateMode || chat.field == .privacy ? "" : preview)
            }
        }
    }

    func open(_ id: ChatScreen.ID) {
        openWindow?()
        guard hasRoster, let chat = chats[id.target], let epochs = chat.epochs, !chat.held,
              (epochs.first...epochs.last).contains(id.epoch) else { return }
        handle(.select(id.target)) { _ in }
    }
}
