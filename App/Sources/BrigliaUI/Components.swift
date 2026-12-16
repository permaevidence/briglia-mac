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
        Button(action: action) {
            ZStack {
                if filled || look == .outlined {
                    Circle().fill(Theme.halo).frame(width: size + 26, height: size + 26)
                        .scaleEffect(pulsing && pulse ? 1.06 : 1)
                }
                Circle()
                    .fill(filled ? Theme.chestnut : Theme.surface)
                    .overlay(Circle().strokeBorder(ring, lineWidth: look == .outlined ? 2.5 : (look == .attention ? 2 : 1)))
                    .shadow(color: .black.opacity(filled ? 0.16 : 0.07), radius: filled ? 10 : 6, y: 3)
                    .frame(width: size, height: size)
                Image(systemName: "power")
                    .font(.system(size: size * 0.33, weight: .medium))
                    .foregroundStyle(symbol)
            }
            .frame(width: size + 30, height: size + 30)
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

/// The filled chestnut button, and its quiet sibling.
public struct Pill: ButtonStyle {
    var filled: Bool
    var small: Bool
    @Environment(\.isEnabled) private var enabled
    public init(filled: Bool = true, small: Bool = false) { self.filled = filled; self.small = small }
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.body(small ? 11.5 : 12.5, weight: .semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(filled ? Theme.onChestnut : Theme.ink)
            .padding(.horizontal, small ? 11 : 16)
            .padding(.vertical, small ? 5 : 8)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(filled ? Theme.chestnut : Theme.surface))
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
    public init(_ banner: Banner, perform: @escaping (Action) -> Void) { self.banner = banner; self.perform = perform }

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

    public var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(Theme.warn).frame(width: 16)
                Text(banner.text).font(Theme.body(12.5)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                ForEach(banner.extra, id: \.label) { extra in
                    Button(extra.label) { perform(extra.action) }.buttonStyle(Pill(filled: false, small: true))
                }
                if let button = banner.button {
                    Button(button) { perform(banner.action) }.buttonStyle(Pill(small: true))
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.warnBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.warnLine, lineWidth: 1))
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
}

public struct QuestionSheet: View {
    var question: Question
    var answer: (Action?) -> Void
    public init(_ question: Question, answer: @escaping (Action?) -> Void) { self.question = question; self.answer = answer }
    public var body: some View {
        VStack(spacing: 10) {
            Mascot(size: 44)
            Text(question.title).font(Theme.body(13.5, weight: .semibold)).foregroundStyle(Theme.ink).multilineTextAlignment(.center)
            Text(question.text).font(Theme.body(12)).foregroundStyle(Theme.soft).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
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
}
