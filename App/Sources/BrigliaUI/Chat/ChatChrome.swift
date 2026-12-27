import SwiftUI

extension ChatScreen {
    var canCreate: Bool { allowsCreation && assistants.count < AssistantGridSnapshot.capacity }

    func powerLabel(_ l: L) -> String {
        if notice.power == .start { return l("Turn on Briglia", "Accendi Briglia") }
        return assistants.count > 1 ? l("Turn all assistants off", "Spegni tutti gli assistenti")
            : l("Turn Briglia off", "Spegni Briglia")
    }
}

struct ChatIcon: View {
    let symbol: String
    let label: String
    var fill: Color = .clear
    var ink: Color = Theme.soft
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                .foregroundStyle(ink).frame(width: 28, height: 28)
                .background(fill, in: Circle()).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(label).help(label)
    }
}

struct ChatColumn: View {
    let screen: ChatScreen
    let l: L
    let scale: CGFloat
    let close: () -> Void
    let choose: (AssistantTarget) -> Void
    let send: (ChatEvent) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                Spacer()
                ChatIcon(symbol: "sidebar.left", label: l("Hide assistants", "Nascondi assistenti"), action: close)
                if screen.canCreate {
                    ChatIcon(symbol: "plus", label: l("New assistant", "Nuovo assistente")) { send(.newAssistant) }
                }
            }
            .padding(.horizontal, 10).frame(height: 52)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(screen.assistants) { assistant in
                            row(assistant).id(assistant.id)
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                }
                .onChange(of: screen.selected.target, initial: true) { _, target in reader.scrollTo(target) }
            }
            Rectangle().fill(Theme.line).frame(height: 0.5)
            HStack(spacing: 10) {
                if let action = screen.notice.power {
                    let off = action == .start
                    ChatIcon(symbol: "power", label: screen.powerLabel(l),
                             fill: off ? Theme.surface : Theme.chestnut, ink: off ? Theme.soft : Theme.onChestnut) {
                        send(.perform(action))
                    }
                    .accessibilityValue(screen.notice.title + " " + screen.notice.line)
                    Text(screen.notice.showStatus || screen.notice.moving ? screen.notice.title :
                            off ? l("Briglia is off", "Briglia è spento") : l("Briglia is on", "Briglia è acceso"))
                        .font(Theme.body(12.5 * scale))
                        .help(screen.notice.line)
                }
                Spacer(minLength: 0)
                ChatIcon(symbol: "gearshape", label: l("Settings", "Impostazioni")) { send(.settings) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
    }

    private func preview(_ assistant: ChatScreen.Assistant) -> String {
        if assistant.state == .failed || assistant.state == .starting { return assistant.state.label(l) }
        if assistant.hidden || (assistant.id == screen.selected.target && screen.field == .privacy) {
            return l("This conversation is hidden", "Questa conversazione è nascosta")
        }
        if assistant.recording { return l("Recording…", "Registrazione…") }
        if assistant.state == .working { return l("Working…", "Al lavoro…") }
        return assistant.preview
    }

    private func row(_ assistant: ChatScreen.Assistant) -> some View {
        let selected = assistant.id == screen.selected.target
        let line = preview(assistant)
        return Button { choose(assistant.id) } label: {
            HStack(spacing: 10) {
                Mascot(size: 38, character: assistant.character).opacity(assistant.state == .off || assistant.state == .starting ? 0.55 : 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(verbatim: assistant.name).font(Theme.body(13.5 * scale, weight: .semibold))
                            .lineLimit(scale > 1.1 ? 2 : 1).help(assistant.name)
                        Spacer(minLength: 0)
                        Text(verbatim: assistant.time).font(Theme.body(11 * scale)).foregroundStyle(Theme.soft)
                            .fixedSize()
                    }
                    HStack(spacing: 5) {
                        Text(verbatim: line).font(Theme.body(12 * scale)).lineLimit(1).help(line)
                            .foregroundStyle(assistant.state == .working ? Theme.chestnut : Theme.soft)
                        Spacer(minLength: 0)
                        badge(assistant.unread).fixedSize()
                    }
                }
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            .background(selected ? Theme.dynamic(0xE9E1D4, 0x2F2925) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(assistant.state.label(l))
    }

    @ViewBuilder private func badge(_ unread: ChatScreen.Assistant.Unread) -> some View {
        switch unread {
        case .none: EmptyView()
        case .dot:
            Circle().fill(Theme.chestnut).frame(width: 9, height: 9)
                .accessibilityLabel(l("Unread messages", "Messaggi non letti"))
        case .count, .overflow:
            let number = badgeText(unread)
            Text(verbatim: number).font(Theme.body(10.5 * scale, weight: .bold)).foregroundStyle(Theme.onChestnut)
                .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                .background(Theme.chestnut, in: Capsule())
                .accessibilityLabel(l("\(number) unread", "\(number) da leggere"))
        }
    }

    private func badgeText(_ unread: ChatScreen.Assistant.Unread) -> String {
        if case .count(let value) = unread, value <= 99 { return String(value) }
        return "99+"
    }
}

struct ChatHeader: View {
    let screen: ChatScreen
    let l: L
    let scale: CGFloat
    let pinned: Bool
    let open: () -> Void
    let stop: () -> Void
    let send: (ChatEvent) -> Void

    var body: some View {
        HStack(spacing: 10) {
            if !pinned {
                ChatIcon(symbol: "sidebar.left", label: l("Show assistants", "Mostra assistenti"), action: open)
                    .padding(.leading, 60)
            }
            if let assistant = screen.assistant {
                Mascot(size: 28, character: assistant.character)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        identity(assistant)
                        Spacer(minLength: 0)
                        provider
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) { identity(assistant) }
                        provider
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Spacer()
                provider
            }
            menu
        }
        .padding(.horizontal, 16).padding(.vertical, 8).frame(minHeight: 52)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 0.5) }
    }

    private var provider: some View {
        Button { send(.provider(screen.selected.target)) } label: {
            HStack(spacing: 8) {
                Text(verbatim: screen.ai).font(Theme.body(12.5 * scale))
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.down").font(.system(size: 11))
            }
        }
        .foregroundStyle(Theme.soft).buttonStyle(.plain)
        .disabled(!screen.allowsProvider)
        .accessibilityLabel(l("Choose AI", "Scegli AI")).accessibilityValue(screen.ai).help(screen.ai)
    }

    @ViewBuilder private func identity(_ assistant: ChatScreen.Assistant) -> some View {
        Text(verbatim: assistant.name).font(Theme.body(14 * scale, weight: .semibold))
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader).help(assistant.name)
        let status = screen.notice.status(assistant.state, connecting: screen.field == .waiting, l)
        HStack(spacing: 5) {
            Circle().fill(status == assistant.state.label(l) ? dot(assistant.state) : Theme.faint)
                .frame(width: 6, height: 6)
            Text(status).font(Theme.body(12 * scale)).foregroundStyle(Theme.soft)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func dot(_ state: ChatScreen.Assistant.State) -> Color {
        switch state {
        case .ready: return Theme.ok
        case .working: return Theme.chestnut
        case .failed: return Theme.warn
        case .unavailable, .starting, .off: return Theme.faint
        }
    }

    private var menu: some View {
        Menu {
            let target = screen.selected.target
            Button(l("Settings for {name}…", "Impostazioni di {name}…")) { send(.assistantSettings(target)) }
                .disabled(!screen.allowsSettings)
            Button(l("iPhone and Telegram…", "iPhone e Telegram…")) { send(.perform(screen.notice.phones)) }
            if screen.assistants.first?.id != target {
                Button(l("Delete…", "Elimina…"), role: .destructive) { send(.delete(target)) }
                    .disabled(!screen.allowsSettings)
            }
            if !pinned {
                Divider()
                if screen.canCreate {
                    Button(l("New assistant", "Nuovo assistente")) { send(.newAssistant) }
                }
                if let action = screen.notice.power {
                    Button(screen.powerLabel(l)) { send(.perform(action)) }
                        .help(screen.notice.title + " " + screen.notice.line)
                }
                Button(l("Settings…", "Impostazioni…")) { send(.settings) }
            }
            // Stopping is a very big thing, so it is only here, last, and asks first.
            if screen.canStop {
                Divider()
                Button(l("Stop all of {name}'s work…", "Interrompi tutto il lavoro di {name}…"), action: stop)
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 16)).frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(l("More options", "Altre opzioni"))
    }
}

/// Offers its content a height and then takes only what the content uses.
/// A frame with a maximum height would keep the rest as an empty gap.
private struct AtMost: Layout {
    let height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(.init(width: proposal.width, height: height)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(width: bounds.width, height: height))
    }
}

struct ChatStrip: View {
    let notice: ChatNotice
    let l: L
    let scale: CGFloat
    let limit: CGFloat
    let perform: (Action) -> Void

    var body: some View {
        if notice.showStatus || notice.update != nil || notice.banner != nil {
            AtMost(height: limit) {
                ViewThatFits(in: .vertical) {
                    contents.fixedSize(horizontal: false, vertical: true)
                    ScrollView { contents }.frame(height: limit)
                }
            }
        }
    }

    // A leave in progress can replace the banner that supplied the
    // original label for a repair.
    private func title(_ primary: Banner.Extra) -> String {
        if !primary.label.isEmpty { return primary.label }
        switch primary.action {
        case .registerAgain: return l("Register again", "Registra di nuovo")
        case .allowDocuments: return l("Allow…", "Consenti…")
        default: return l("Try again", "Riprova")
        }
    }

    private var contents: some View {
        VStack(alignment: .leading, spacing: 6) {
            if notice.showStatus {
                Text(notice.title).font(Theme.body(13 * scale, weight: .semibold))
                if !notice.line.isEmpty { Text(notice.line).font(Theme.body(12.5 * scale)).foregroundStyle(Theme.soft) }
                if let action = notice.primary {
                    Button(title(action)) { perform(action.action) }.buttonStyle(Pill(small: true))
                }
                if let action = notice.lineAction {
                    Button(action.label) { perform(action.action) }.buttonStyle(LinkStyle())
                }
            }
            if let hint = notice.hint, notice.showStatus {
                Text(hint).font(Theme.body(12 * scale)).foregroundStyle(Theme.soft)
            }
            if let update = notice.update {
                UpdateRowView(row: update) { perform(.update($0)) }
                    .padding(10).background(Theme.cream, in: RoundedRectangle(cornerRadius: 10))
            }
            if let banner = notice.banner { BannerView(banner, wrapActions: true, oneRow: true, perform: perform) }
        }
        .frame(maxWidth: 640, alignment: .leading).frame(maxWidth: .infinity)
        .padding(.horizontal, 20).padding(.vertical, 8)
    }
}
