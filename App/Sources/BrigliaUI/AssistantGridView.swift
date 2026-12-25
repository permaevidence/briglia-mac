import AppKit
import HostKit
import SwiftUI

struct AssistantGridView: View {
    let input: AssistantGridInput
    let face: MainFace
    let lang: Lang
    let perform: (Action) -> Void
    let openSettings: () -> Void
    var localCreation: (() -> Void)? = nil
    var localSettings: [Int: () -> Void] = [:]
    /// The same pages as `localSettings`, also for a press that comes while the status is a little too old.
    var gears: [Int: () -> Void] = [:]
    var localProvider: (() -> Void)? = nil
    var extraProviders: [Int: () -> Void] = [:]
    /// Like `gears`, for the AI.
    var pickers: [Int: () -> Void] = [:]
    var localPhones: (() -> Void)? = nil
    var localRetry: ((AssistantGridAction) -> Void)? = nil
    /// Behind an open question the tiles are not read.
    var asking = false
    /// How high the messages above the tiles are.
    var noticed: (CGFloat) -> Void = { _ in }

    private var snapshot: AssistantGridSnapshot { input.snapshot }
    private var l: L { L(lang) }

    // Schedule a redraw only when evidence can expire between publications.
    // Dates wake the UI. The decision itself always uses the monotonic clock.
    private var expirations: [Date] {
        let now = Driver.monotonicSeconds()
        let date = Date()
        let deadlines = snapshot.rows.compactMap { row -> Date? in
            guard let time = row.state.current(at: now).observedAt else { return nil }
            return date.addingTimeInterval(time + BreeObservation.shownAge - now + 0.01)
        }
        return [date] + deadlines.sorted()
    }

    var body: some View {
        let preferred = snapshot.preferredSize
        let minimum = AssistantGridSnapshot.minimumGridSize
        GeometryReader { proxy in
            let layout = AssistantGridLayout(count: snapshot.rows.count, size: proxy.size)
            TimelineView(.explicit(expirations)) { _ in
                let now = Driver.monotonicSeconds()
                VStack(spacing: 0) {
                    header(now: now)
                    ScrollView(.vertical) {
                        layout {
                            notices(now: now).onGeometryChange(for: CGFloat.self) { $0.size.height } action: { noticed($0) }
                            ForEach(Array(snapshot.rows.enumerated()), id: \.element.id) { index, row in
                                AssistantCell(input: input, row: row, state: shown(row, at: now),
                                              lang: lang, layout: layout, index: index,
                                              localSettings: settingsAction(at: index), localProvider: providerAction(at: index),
                                              knownProvider: knownProvider(at: index),
                                              localRetry: localRetry, why: face.hint)
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    footer
                }
                .padding(.horizontal, layout.inset)
            }
        }
        .frame(minWidth: minimum.width, idealWidth: preferred.width, maxWidth: .infinity,
               minHeight: minimum.height, idealHeight: preferred.height, maxHeight: .infinity)
    }

    /// While all of them start, stop or are being checked, none can be read. That is no fault of a single one.
    private var together: AssistantGridSnapshot.State? {
        if asking { return .checking }
        switch face.row {
        case "3": return .stopping
        case "7": return .starting
        // After a crash of the first one, the line above says what happens. The others can't be asked meanwhile.
        case "9", "16": return .checking
        // On or Off was pressed, and the answer isn't there yet.
        case "5", "6", "15": return face.press == .none ? .checking : nil
        default: return nil
        }
    }

    func shown(_ row: AssistantGridSnapshot.Row, at now: Double) -> AssistantGridSnapshot.State {
        let state = row.state.current(at: now)
        return state == .unavailable ? together ?? state : state
    }

    func summary(at now: Double) -> String {
        // One that is off by itself, runs in Terminal or didn't start has no part in it.
        let states = snapshot.rows.map { shown($0, at: now) }.filter { ![.off, .terminal, .failed].contains($0) }
        if let first = states.first, [.checking, .starting, .stopping].contains(first),
           states.allSatisfy({ $0 == first }) { return first.label(l) }
        return snapshot.summary(at: now, l, checkingOff: face.hasExtras && face.row != "15")
    }

    func settingsAction(at index: Int) -> (() -> Void)? { gears[index] ?? localSettings[index] }

    func providerAction(at index: Int) -> (() -> Void)? {
        guard snapshot.rows.indices.contains(index), snapshot.rows.first?.id.profileID == "default" else { return nil }
        return pickers[index] ?? (index == 0 ? localProvider : extraProviders[index])
    }

    /// The first assistant's AI, in the words of the one-assistant window. nil: only the row can say it.
    func knownProvider(at index: Int) -> String? {
        guard index == 0, let main = snapshot.rows.first, main.provider.isEmpty, main.id.profileID == "default" else { return nil }
        return face.provider
    }

    private var powerLabel: String {
        switch face.press {
        case .start: return l("Turn all assistants on", "Accendi tutti gli assistenti")
        case .stop, .askBusy, .turnOffAnyway: return l("Turn all assistants off", "Spegni tutti gli assistenti")
        default: return face.buttonLabel.isEmpty ? face.title : face.buttonLabel
        }
    }

    private func header(now: Double) -> some View {
        let status = [face.title, face.line].filter { !$0.isEmpty }.joined(separator: " · ")
        let summary = summary(at: now)
        return VStack(spacing: 0) {
            Text("Briglia").font(Theme.body(14, weight: .semibold)).foregroundStyle(Theme.ink)
                .frame(maxWidth: .infinity).frame(height: 46)
                .overlay(alignment: .trailing) {
                    Button(action: openSettings) {
                        Image(systemName: "gearshape").font(.system(size: 16)).foregroundStyle(Theme.soft)
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(l("Settings", "Impostazioni"))
                    .help(l("Settings", "Impostazioni"))
                }
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(l("Assistants", "Assistenti")).font(Theme.title(27).weight(.semibold))
                        .foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                    HStack(spacing: 5) {
                        Text(verbatim: snapshot.computer).lineLimit(1).truncationMode(.tail)
                        Text("·").accessibilityHidden(true)
                        Text(summary).fixedSize()
                    }
                    .font(Theme.body(12.5)).foregroundStyle(Theme.soft)
                    .help(snapshot.computer)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(snapshot.computer + ", " + summary)
                    if let hint = face.hint {
                        Text(hint).font(Theme.body(12)).foregroundStyle(Theme.soft).lineLimit(1).minimumScaleFactor(0.8)
                    }
                }
                Spacer(minLength: 0)
                PowerButton(look: face.button, label: powerLabel, size: 46) {
                    perform(face.press)
                }
                .disabled(face.press == .none)
                .help(powerLabel + "\n" + status)
                .accessibilityValue(status)
            }
            .frame(height: AssistantGridLayout.header - 47)
            rule
        }
    }

    /// The header or a tile already says the same as the line above them.
    func isSaid(at now: Double) -> Bool {
        guard !asking, face.line.isEmpty, let state = together else { return false }
        return summary(at: now) == state.label(l) || snapshot.rows.contains { shown($0, at: now) == state }
    }

    func notices(now: Double) -> some View {
        let said = isSaid(at: now)
        return VStack(spacing: 0) {
            // The ordinary on, busy and off rows are already represented by
            // the power state, its full description and each tile's status.
            if !["5", "6", "15"].contains(face.row) && !said || face.lineAction != nil {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(face.title).font(Theme.body(13, weight: .semibold)).foregroundStyle(Theme.ink)
                        if !face.line.isEmpty {
                            Text(face.line).font(Theme.body(12.5)).foregroundStyle(Theme.soft)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let action = face.lineAction {
                        Button(action.label) { perform(action.action) }.buttonStyle(LinkStyle()).fixedSize()
                    }
                }
                .padding(.vertical, 8)
            }
            if let update = face.update {
                UpdateRowView(row: update) { perform(.update($0)) }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(Theme.cream, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.vertical, 5)
            }
            if let banner = face.banner {
                BannerView(banner, wrapActions: true, perform: perform).padding(.vertical, 5)
            }
        }
    }

    private var rule: some View {
        Rectangle().fill(Theme.line).frame(height: 1).accessibilityHidden(true)
    }

    var createAction: (() -> Void)? {
        if let localCreation { return localCreation }
        let create = AssistantGridAction.newAssistant(installationID: snapshot.installationID)
        guard snapshot.allows(create) else { return nil }
        return { input.perform(create) }
    }

    var phonesAction: (() -> Void)? {
        if let localPhones { return localPhones }
        let phones = AssistantGridAction.phones(installationID: snapshot.installationID)
        guard snapshot.allows(phones) else { return nil }
        return { input.perform(phones) }
    }

    private var footer: some View {
        let create = createAction
        let phones = phonesAction
        let openPhones: () -> Void = { phones?() }
        return VStack(spacing: 0) {
            rule
            HStack(spacing: 8) {
                if snapshot.rows.count == AssistantGridSnapshot.capacity {
                    Label(l("8 of 8 assistants", "8 assistenti su 8"), systemImage: "person.2")
                } else {
                    NewAssistantButton(l: l, action: create, why: face.hint)
                }
                Spacer(minLength: 0)
                Button(action: openPhones) {
                    HStack(spacing: 6) {
                        Label(l("Phones", "Telefoni"), systemImage: "iphone")
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 32).contentShape(Rectangle())
                }
                .background { PhonesShortcut(action: openPhones).allowsHitTesting(false) }
                .disabled(phones == nil)
            }
            .buttonStyle(.plain).labelStyle(.titleAndIcon)
            .font(Theme.body(13, weight: .medium)).foregroundStyle(Theme.soft)
            .frame(height: AssistantGridLayout.footer - 1)
        }
    }
}

/// The same button at the bottom left of the grid and of the one-assistant window.
struct NewAssistantButton: View {
    let l: L
    let action: (() -> Void)?
    var why: String? = nil

    var body: some View {
        let hint = action == nil ? why ?? "" : ""
        Button { action?() } label: {
            Label(l("New assistant", "Nuovo assistente"), systemImage: "plus")
                .foregroundStyle(Theme.chestnut).frame(minHeight: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain).labelStyle(.titleAndIcon).font(Theme.body(13, weight: .medium))
        .disabled(action == nil).help(hint).accessibilityHint(hint)
        .keyboardShortcut("n", modifiers: .command)
    }
}

// Match the shifted character in the window's key-equivalent pass. Keep this
// inside the button's disabled scope and register the shortcut only here.
private struct PhonesShortcut: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> KeyView { KeyView(frame: .zero) }

    func updateNSView(_ view: KeyView, context: Context) {
        view.action = context.environment.isEnabled ? action : nil
    }

    final class KeyView: NSView {
        var action: (() -> Void)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard let action, let window, event.windowNumber == window.windowNumber, window.attachedSheet == nil,
                  !isHiddenOrHasHiddenAncestor, event.type == .keyDown,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift],
                  event.charactersIgnoringModifiers?.lowercased() == "p" else {
                return super.performKeyEquivalent(with: event)
            }
            if !event.isARepeat { action() }
            return true
        }
    }
}

struct AssistantCell: View {
    let input: AssistantGridInput
    let row: AssistantGridSnapshot.Row
    let state: AssistantGridSnapshot.State
    let lang: Lang
    let layout: AssistantGridLayout
    let index: Int
    var localSettings: (() -> Void)? = nil
    var localProvider: (() -> Void)? = nil
    var knownProvider: String? = nil
    var localRetry: ((AssistantGridAction) -> Void)? = nil
    /// Why settings and AI are grey.
    var why: String? = nil

    private var l: L { L(lang, name: row.name) }
    private var number: KeyEquivalent { KeyEquivalent(Character(String(index + 1))) }

    var body: some View {
        GeometryReader { proxy in
            let side = layout.side(cellHeight: proxy.size.height)
            VStack(spacing: 0) {
                CharacterTile(id: row.id, character: row.character, side: side,
                              observation: state.observation, observedAt: state.observedAt)
                    // Discard any playing clip immediately on a confirmed stop.
                    .id(state.isGroupOff)
                    .opacity(state.displaysOff || state.didNotStart ? 0.5 : 1)
                settings
                status
                provider
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .frame(maxHeight: .infinity)
        }
        .overlay(alignment: .leading) {
            if index % layout.columns != 0 {
                Rectangle().fill(Theme.line).frame(width: 1).padding(.vertical, 14)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottom) {
            if index / layout.columns < layout.lines - 1 {
                Rectangle().fill(Theme.line).frame(height: 1).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }

    var settingsLabel: String { l("Settings for {name}", "Impostazioni di {name}") }

    var settings: some View {
        let action = AssistantGridAction.settings(row.id)
        let closed = localSettings == nil && !input.snapshot.allows(action)
        let hint = closed ? why : nil
        return Button {
            if let localSettings { localSettings() } else { input.perform(action) }
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: row.name).font(Theme.title(18).weight(.semibold))
                    .foregroundStyle(state.displaysOff ? Theme.soft : Theme.ink)
                    .lineLimit(1).truncationMode(.tail)
                Image(systemName: "gearshape").font(.system(size: 11)).foregroundStyle(Theme.soft)
            }
            .frame(maxWidth: .infinity).frame(height: AssistantGridLayout.nameHeight).contentShape(Rectangle())
        }
        .accessibilityLabel(settingsLabel).accessibilityHint(hint ?? "").help(hint ?? settingsLabel)
        .keyboardShortcut(number, modifiers: .command)
        .disabled(closed)
    }

    private var color: Color {
        if state.observation.working { return Theme.chestnut }
        if state.ready || state == .on { return Theme.ok }
        return state.didNotStart ? Theme.warn : Theme.soft
    }

    private var status: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                Text(state.label(l))
                if state.didNotStart { Text(l("Not started", "Non avviato")) }
            }
            .foregroundStyle(color)
            .accessibilityLabel(row.name + ", " + state.label(l))
            let action = AssistantGridAction.retry(row.id)
            if state.didNotStart, input.snapshot.allows(action) {
                let label = l("Try starting {name} again", "Riprova ad avviare {name}")
                Button(l("Try again", "Riprova")) {
                    if let localRetry { localRetry(action) } else { input.perform(action) }
                }
                    .buttonStyle(LinkStyle()).fixedSize().accessibilityLabel(label).help(label)
                    .keyboardShortcut(number, modifiers: [.command, .control])
                    .disabled(localRetry == nil && input.displayOnly)
            }
        }
        .font(Theme.body(12, weight: .medium)).frame(height: AssistantGridLayout.statusHeight)
    }

    private var provider: some View {
        let action = AssistantGridAction.provider(row.id)
        let label = l("AI for {name}", "AI per {name}")
        let value = knownProvider ?? (row.provider.isEmpty ? l("Provider", "Fornitore") : row.provider)
        let closed = localProvider == nil && !input.snapshot.allows(action)
        let hint = closed ? why : nil
        return Button {
            if let localProvider { localProvider() } else { input.perform(action) }
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: value).font(Theme.body(12)).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(Theme.soft)
            .frame(maxWidth: .infinity).frame(height: AssistantGridLayout.providerHeight).contentShape(Rectangle())
        }
        .accessibilityLabel(label).accessibilityValue(value).accessibilityHint(hint ?? "")
        .help(label + "\n" + value + (hint.map { "\n" + $0 } ?? ""))
        .keyboardShortcut(number, modifiers: [.command, .option])
        .disabled(closed)
    }
}
