import SwiftUI
import HostKit

/// The big button: the largest thing in the window and the only filled colour.
public struct PowerButton: View {
    var look: ButtonLook
    var label: String
    var size: CGFloat = 132
    var defaultAction: Bool
    var action: () -> Void
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(look: ButtonLook, label: String, size: CGFloat = 132, defaultAction: Bool = true, action: @escaping () -> Void) {
        self.defaultAction = defaultAction
        self.look = look; self.label = label; self.size = size; self.action = action
    }

    private var filled: Bool { look == .on || look == .pulsingOn }
    private var pulsing: Bool { look == .pulsingOn || look == .pulsingOff }

    public var body: some View {
        let compact = size <= 46
        Button(action: action) {
            ZStack {
                if filled || look == .outlined {
                    let halo = size + (compact ? 10 : 26)
                    Circle().fill(Theme.halo).frame(width: halo, height: halo)
                        .scaleEffect(pulsing && pulse ? 1.06 : 1)
                }
                Circle()
                    .fill(filled ? Theme.chestnut : Theme.surface)
                    .overlay(Circle().strokeBorder(ring, lineWidth: look == .outlined ? 2.5 : (look == .attention ? 2 : 1)))
                    .shadow(color: .black.opacity(filled ? 0.16 : 0.07), radius: filled ? 10 : 6, y: 3)
                    .frame(width: size, height: size)
                Image(systemName: "power")
                    .font(.system(size: compact ? 20 : size * 0.33, weight: compact ? .semibold : .medium))
                    .foregroundStyle(symbol)
            }
            .frame(width: size + (compact ? 10 : 30), height: size + (compact ? 10 : 30))
            .opacity(look == .dimmed ? 0.55 : (pulsing && pulse ? 0.78 : 1))
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(defaultAction ? .defaultAction : nil)
        .accessibilityLabel(label)
        .onAppear {
            guard pulsing, !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { pulse = true }
        }
    }

    private var ring: Color {
        switch look {
        case .outlined: return Theme.chestnut
        case .attention: return Theme.warn
        case .on, .pulsingOn: return .clear
        default: return Theme.line
        }
    }
    private var symbol: Color {
        switch look {
        case .on, .pulsingOn: return Theme.onChestnut
        case .outlined: return Theme.chestnut
        default: return Theme.faint
        }
    }
}

public struct Card<Content: View>: View {
    var padding: CGFloat
    @ViewBuilder var content: Content
    public init(padding: CGFloat = 14, @ViewBuilder content: () -> Content) { self.padding = padding; self.content = content() }
    public var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
    }
}

/// The filled chestnut button, its quiet sibling, and the red one that deletes. Unlike the system's, they keep their
/// colour while another window is in front.
public struct Pill: ButtonStyle {
    var filled: Bool
    var small: Bool
    var danger: Bool
    @Environment(\.isEnabled) private var enabled
    public init(filled: Bool = true, small: Bool = false, danger: Bool = false) {
        self.filled = filled; self.small = small; self.danger = danger
    }
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.body(small ? 11.5 : 12.5, weight: .semibold))
            .lineLimit(1)
            // A red one names the assistant, and a long name wraps.
            .fixedSize(horizontal: !danger, vertical: false)
            .foregroundStyle(danger ? Color.white : filled ? Theme.onChestnut : Theme.ink)
            .padding(.horizontal, small ? 11 : 16)
            .padding(.vertical, small ? 5 : 8)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(danger ? Theme.danger : filled ? Theme.chestnut : Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(filled ? .clear : Theme.line, lineWidth: 1))
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}

public struct LinkStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(Theme.body(12, weight: .medium)).foregroundStyle(Theme.chestnut).opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// A switch drawn by the app, so that it looks the same in a screenshot and on screen.
public struct Switch: View {
    @Binding var isOn: Bool
    var label: String
    var enabled = true
    public init(isOn: Binding<Bool>, label: String, enabled: Bool = true) { _isOn = isOn; self.label = label; self.enabled = enabled }
    public var body: some View {
        Button { if enabled { isOn.toggle() } } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule().fill(isOn ? Theme.chestnut : Theme.line).frame(width: 34, height: 20)
                Circle().fill(.white).frame(width: 16, height: 16).padding(2).shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
            }
            .opacity(enabled ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "1" : "0")
        .accessibilityAddTraits(.isButton)
    }
}

public struct BannerView: View {
    var banner: Banner
    var perform: (Action) -> Void
    var wrapActions: Bool
    var oneRow: Bool
    public init(_ banner: Banner, wrapActions: Bool = false, oneRow: Bool = false, perform: @escaping (Action) -> Void) {
        self.banner = banner
        self.oneRow = oneRow
        self.wrapActions = wrapActions
        self.perform = perform
    }

    private var symbol: String {
        switch banner.icon {
        case .terminal: return "terminal"
        case .folder: return "folder"
        case .clock: return "clock"
        case .warning: return "exclamationmark.triangle"
        case .person: return "iphone"
        case .sparkle: return "sparkles"
        }
    }

    private var tint: Color { banner.calm ? Theme.chestnut : Theme.warn }

    @ViewBuilder private var actions: some View {
        ForEach(banner.extra, id: \.label) { extra in
            Button(extra.label) { perform(extra.action) }.buttonStyle(Pill(filled: false, small: true))
        }
        if let button = banner.button {
            Button(button) { perform(banner.action) }.buttonStyle(Pill(small: true))
        }
    }

    public var body: some View {
        Group {
            if oneRow {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 9) {
                        Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(tint).frame(width: 16)
                        Text(banner.text).font(Theme.body(12.5)).foregroundStyle(Theme.ink).lineLimit(1)
                        Spacer(minLength: 8)
                        actions
                    }
                    stacked
                }
            } else {
                stacked
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(banner.calm ? Theme.cream : Theme.warnBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(banner.calm ? Theme.line : Theme.warnLine, lineWidth: 1))
    }

    private var stacked: some View {
        VStack(alignment: .trailing, spacing: 8) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(tint).frame(width: 16)
                Text(banner.text).font(Theme.body(12.5)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            if wrapActions {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions }
                    VStack(alignment: .trailing, spacing: 8) { actions }
                }
            } else {
                HStack(spacing: 8) { actions }
            }
        }
    }
}

/// A question asked over the window (Off while a task runs; the first start; the move).
public struct Question: Equatable, Sendable {
    public var title: String
    public var text: String
    public var detail: String?
    public var confirm: String
    public var cancel: String
    public var action: Action
    public var alternatives: [Banner.Extra] = []
    /// The one assistant that the question names.
    var character: AssistantCharacter?
    /// For Terminal: what each command is for, and the command itself.
    var commands: [Command] = []
    struct Command: Equatable, Sendable { var text: String; var line: String }
}

/// A command to copy into Terminal, whole. One too long for the line breaks only before "daemon".
private struct CommandText: View {
    let line: String
    var body: some View {
        let path = line.components(separatedBy: " daemon")[0]
        ViewThatFits(in: .horizontal) {
            Text(verbatim: line).fixedSize()
            // Only as wide as the path, so that the rest goes below it.
            Text(verbatim: path + ".\n.").fixedSize().hidden().overlay(alignment: .topLeading) { Text(verbatim: line) }
            Text(verbatim: line).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Theme.ink).textSelection(.enabled)
    }
}

public struct QuestionSheet: View {
    var question: Question
    var answer: (Action?) -> Void
    public init(_ question: Question, answer: @escaping (Action?) -> Void) { self.question = question; self.answer = answer }
    public var body: some View {
        VStack(spacing: 10) {
            Mascot(size: 44, character: question.character ?? .bree)
            Text(question.title).font(Theme.body(13.5, weight: .semibold)).foregroundStyle(Theme.ink).multilineTextAlignment(.center)
            if !question.text.isEmpty { sentence(question.text) }
            ForEach(question.commands, id: \.line) { command in
                VStack(spacing: 4) {
                    sentence(command.text)
                    CommandText(line: command.line)
                }
            }
            if let detail = question.detail {
                Text(detail).font(Theme.body(11.5)).foregroundStyle(Theme.faint).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 7) {
                HStack(spacing: 8) {
                    Button(question.cancel) { answer(nil) }.buttonStyle(Pill(filled: false)).keyboardShortcut(.cancelAction)
                    if !question.confirm.isEmpty {
                        Button(question.confirm) { answer(question.action) }.buttonStyle(Pill())
                    }
                }
                ForEach(question.alternatives, id: \.label) { alt in
                    Button(alt.label) { answer(alt.action) }.buttonStyle(Pill(filled: false))
                }
            }
            .padding(.top, 6)
        }
        .padding(20)
        .frame(width: 316)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
        .compositingGroup()
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
    }

    private func sentence(_ text: String) -> some View {
        Text(text).font(Theme.body(12)).foregroundStyle(Theme.soft).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}
