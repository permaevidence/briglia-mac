import AppKit
import HostKit
import QuartzCore
import SwiftUI

/// The live tile and the offscreen still/frame share their geometry.
struct BreeTile: View {
    static let defaultSide: CGFloat = 128
    // By the name of the still picture, which says both the character and the appearance.
    @MainActor private static var sources: [String: (folder: URL, source: BreeSource)] = [:]

    @MainActor
    static func sharedSource(dark: Bool, character: AssistantCharacter = .bree) -> BreeSource? {
        guard let folder = Resources.folder else { return nil }
        let still = character.resource(.still, dark: dark)
        if let hit = sources[still], hit.folder == folder { return hit.source }
        let source = BreeSource(folder: folder, character: character, dark: dark, fallback: {
            Resources.image((still as NSString).deletingPathExtension)?
                .cgImage(forProposedRect: nil, context: nil, hints: nil)
        })
        sources[still] = (folder, source)
        return source
    }

    @Environment(\.colorScheme) private var colorScheme
    var side: CGFloat
    var model: AppModel?
    var image: CGImage?
    var character = AssistantCharacter.bree
    var source: (@MainActor (Bool) -> BreeSource?)?

    private var pictures: @MainActor (Bool) -> BreeSource? {
        if let source { return source }
        let character = character
        return { BreeTile.sharedSource(dark: $0, character: character) }
    }

    var body: some View {
        let dark = colorScheme == .dark
        Group {
            if let model {
                // Another character is another view, with its own clips and clock.
                BreePlayback(model: model, character: character, dark: dark, source: pictures).id(character)
            } else if let image = image ?? pictures(dark)?.still {
                Image(decorative: image, scale: 2).resizable().interpolation(.high)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

private struct BreePlayback: NSViewRepresentable {
    @ObservedObject var model: AppModel
    let character: AssistantCharacter
    let dark: Bool
    let source: @MainActor (Bool) -> BreeSource?

    func makeNSView(context: Context) -> PlaybackView {
        // The single-assistant window already shows its state in words.
        PlaybackView(dark: dark, character: character, marksFallback: false, source: source)
    }

    func updateNSView(_ view: PlaybackView, context: Context) {
        view.observation = { [weak model] in model?.breeObservation(unoccluded: true) ?? .unavailable }
        view.select(dark: dark)
        view.refresh()
    }

    static func dismantleNSView(_ view: PlaybackView, coordinator: ()) {
        view.observation = nil
        view.reset()
    }
}

/// Supply the computer-scoped profile ID and generation as a stable ID.
/// A replacement assistant or changed character gets a fresh native view,
/// including a new counter baseline, clock and pair of resting images.
struct CharacterTile<ID: Hashable>: View {
    let id: ID
    let character: AssistantCharacter
    let side: CGFloat
    let observation: BreeObservation
    let observedAt: Double?
    @Environment(\.colorScheme) private var colorScheme

    private struct Key: Hashable {
        let id: ID
        let character: AssistantCharacter
    }

    var body: some View {
        Group {
            if character == .unknown {
                Image(systemName: "pawprint.circle.fill").resizable().foregroundStyle(Theme.soft).padding(side / 5)
            } else {
                CharacterPlayback(character: character, dark: colorScheme == .dark,
                                  observation: observation, observedAt: observedAt)
            }
        }
        .id(Key(id: id, character: character))
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

private struct CharacterPlayback: NSViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let character: AssistantCharacter
    let dark: Bool
    let observation: BreeObservation
    let observedAt: Double?

    func makeNSView(context: Context) -> PlaybackView {
        PlaybackView(character: character, dark: dark, folder: Resources.folder)
    }

    func updateNSView(_ view: PlaybackView, context: Context) {
        view.reduceMotion = reduceMotion
        view.observation = {
            observation.shown(observedAt: observedAt, now: Driver.monotonicSeconds())
        }
        view.select(dark: dark)
        view.refresh()
    }

    static func dismantleNSView(_ view: PlaybackView, coordinator: ()) {
        view.observation = nil
        view.reset()
    }
}

final class PlaybackView: NSView {
    var reduceMotion = false
    var observation: (@MainActor () -> BreeObservation)?
    private let character: AssistantCharacter
    private let marksFallback: Bool
    private let source: @MainActor (Bool) -> BreeSource?
    private var dark: Bool
    private var displayed: BreeFrames.Pair?
    private var resting: BreeFrames.Pair?
    private(set) var motion: BreeMotion
    private var frames: BreeFrames?
    private(set) var link: CADisplayLink?
    private var workingMark: CALayer?
    var showsWorkingMark: Bool { workingMark != nil }

    convenience init(character: AssistantCharacter, dark: Bool, folder: URL?) {
        var sources: [Bool: BreeSource] = [:]
        self.init(dark: dark, character: character) { appearance in
            guard let folder else { return nil }
            if let source = sources[appearance] { return source }
            let source = BreeSource(folder: folder, character: character, dark: appearance, mode: .group)
            sources[appearance] = source
            return source
        }
    }

    init(dark: Bool, character: AssistantCharacter = .bree, marksFallback: Bool = true,
         source: @escaping @MainActor (Bool) -> BreeSource?) {
        self.character = character
        self.marksFallback = marksFallback
        motion = BreeMotion(counts: character.counts)
        self.dark = dark
        self.source = source
        super.init(frame: .zero)
        layer = CALayer()
        wantsLayer = true
        show(nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(changed(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        select(dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
    }

    func select(dark: Bool) {
        guard dark != self.dark else { return }
        self.dark = dark
        // Change the raster in the same transaction as the paper, without
        // touching the clock, either reader, or the prefetched successors.
        updateContents()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reset()
        let center = NotificationCenter.default
        center.removeObserver(self)
        guard let window else { return }
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
            center.addObserver(self, selector: #selector(changed(_:)), name: name, object: window)
        }
        refresh()
    }

    @objc private func changed(_ note: Notification) {
        if note.name == NSWindow.willCloseNotification { reset() }
        else { refresh() }
    }

    private var visible: Bool {
        guard let window else { return false }
        return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    func refresh() {
        guard visible, let observation else { reset(); return }
        refresh(observation(), reduceMotion: reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func refresh(_ observation: BreeObservation, reduceMotion: Bool,
                 makeFrames: (BreeSource) -> BreeFrames = { $0.playback() }) {
        motion.observe(observation, reduceMotion: reduceMotion)
        guard motion.needsTick else { stop(markWorking: observation.working); return }
        guard link == nil else { return }
        guard let source = source(dark), source.character == character, source.hasClips else {
            motion.playbackFailed()
            stop(markWorking: observation.working)
            return
        }
        markWorking(false)
        frames = makeFrames(source)
        let clock = displayLink(target: self, selector: #selector(tick(_:)))
        // Request enough refreshes for the fastest part, up to the display
        // rate. BreeMotion chooses which refreshes need a new source frame.
        if let maximum = window?.screen?.maximumFramesPerSecond, maximum > 0 {
            let hz = Float(maximum)
            let fastest = Float(Double(BreeMotion.fps) * BreeMotion.windDownRate)
            clock.preferredFrameRateRange = CAFrameRateRange(minimum: min(fastest, hz), maximum: hz, preferred: hz)
        }
        link = clock
        clock.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ clock: CADisplayLink) {
        guard clock === link else { return }
        guard visible, let observation else { reset(); return }
        present(at: clock.targetTimestamp) { observation() }
    }

    func present(at time: Double, recheck: @escaping () -> BreeObservation) {
        guard let frames else { return }
        var proposed = motion
        guard let frame = proposed.advance(at: time, recheck: recheck) else { return }
        if frame == .still { motion = proposed; stop(); return }
        // Commit the clock and ramp only when both rasters are ready.
        do {
            guard let pair = try frames.take(frame) else { return }
            show(pair)
        } catch {
            proposed.playbackFailed()
            stop(markWorking: recheck().working)
        }
        motion = proposed
    }

    func show(_ pair: BreeFrames.Pair?) {
        // Even a first appearance change on the last tick of 03 can return
        // to the matching still without opening a reader on the main thread.
        if let pair, pair.frame.segment == .start, pair.frame.index == 0 { resting = pair }
        displayed = pair
        updateContents()
    }

    private func updateContents() {
        let image = (displayed ?? resting)?.image(dark: dark) ?? source(dark)?.still
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = image
        CATransaction.commit()
    }

    func reset() {
        motion.resetPlayback()
        stop()
    }

    private func stop(markWorking working: Bool = false) {
        markWorking(working)
        guard let link else { return }
        link.invalidate()
        self.link = nil
        frames = nil
        show(nil)
    }

    // Keep work visible without a running display link or animated spinner.
    private func markWorking(_ working: Bool) {
        guard marksFallback, working != showsWorkingMark else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if working {
            let dot = CALayer()
            dot.backgroundColor = NSColor.controlAccentColor.cgColor
            dot.cornerRadius = 4
            dot.frame = CGRect(x: bounds.maxX - 10, y: 2, width: 8, height: 8)
            dot.autoresizingMask = [.layerMinXMargin]
            layer?.addSublayer(dot)
            workingMark = dot
        } else {
            workingMark?.removeFromSuperlayer()
            workingMark = nil
        }
    }
}
