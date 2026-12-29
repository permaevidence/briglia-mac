import AppKit
import SwiftUI

struct ChatConversation: NSViewRepresentable {
    let rows: [ChatRow]
    let l: L
    let scale: CGFloat
    let character: AssistantCharacter
    let work: ChatScreen.Work?
    let previewTyping: Bool
    let page: ChatPage?
    let more: ChatRow.More?
    let id: ChatScreen.ID
    let send: (ChatEvent) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> ConversationList {
        let list = ConversationList(frame: .zero, rows: rows, l: l, page: page, requestOlder: { [send, id] in
            send(.older(id))
        })
        list.outgoing = { [send, id] key, action in send(.input(id, .outgoing(key, action))) }
        list.more = more
        list.showMore = { [send, id] in send(.input(id, .more($0))) }
        if page != nil { list.seen = { [send, id] in send(.seen(id, $0)) } }
        return list
    }

    func updateNSView(_ list: ConversationList, context: Context) {
        let working = work.map {
            ChatWorking(character: character, label: $0.label(l), scale: scale, reduceMotion: reduceMotion, preview: previewTyping,
                        since: page == nil ? nil : $0.since, l: l)
        }
        list.more = more
        list.display(rows, scale: scale, working: working, publication: page)
    }
}

struct ChatWorking: View, Equatable {
    let character: AssistantCharacter
    let label: String
    let scale: CGFloat
    let reduceMotion: Bool
    let preview: Bool
    let since: Date?
    let l: L
    static let height: CGFloat = 92

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if reduceMotion {
                    BreeTile(side: Self.height, character: character)
                } else if preview {
                    TypingPreview(character: character)
                } else {
                    TypingFilm(character: character).id(character)
                }
            }
            .frame(width: Self.height, height: Self.height)
            .accessibilityHidden(true)
            Group {
                if let since {
                    TimelineView(.periodic(from: .now, by: 1)) { tick in
                        Text(ChatScreen.Work(since: since, now: tick.date).label(l))
                    }
                } else {
                    Text(label)
                }
            }
            .font(Theme.body(12.5 * scale)).monospacedDigit().foregroundStyle(Theme.soft)
            Spacer(minLength: 0)
        }
        .frame(height: Self.height)
    }
}

private struct TypingFilm: NSViewRepresentable {
    let character: AssistantCharacter
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> PlaybackView {
        PlaybackView(dark: scheme == .dark, character: character, marksFallback: false) {
            BreeTile.sharedSource(dark: $0, character: character)
        }
    }

    func updateNSView(_ view: PlaybackView, context: Context) {
        view.observation = { .extra(working: true) }
        view.select(dark: scheme == .dark)
        view.refresh()
    }

    static func dismantleNSView(_ view: PlaybackView, coordinator: ()) {
        view.observation = nil
        view.reset()
    }
}
