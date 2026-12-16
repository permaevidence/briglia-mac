import AppKit
import QuartzCore
import SwiftUI

/// The live tile and the offscreen still/frame share their geometry.
struct BreeTile: View {
    static let defaultSide: CGFloat = 128
    @MainActor private static var sources: [Bool: (folder: URL, source: BreeSource)] = [:]

    @MainActor
    static func sharedSource(dark: Bool) -> BreeSource? {
        guard let folder = Resources.folder else { return nil }
        if let hit = sources[dark], hit.folder == folder { return hit.source }
        let source = BreeSource(folder: folder, dark: dark, fallback: {
            Resources.image(dark ? "bree-still-dark" : "bree-still")?
                .cgImage(forProposedRect: nil, context: nil, hints: nil)
        })
        sources[dark] = (folder, source)
        return source
    }

    @Environment(\.colorScheme) private var colorScheme
    var side: CGFloat
    var model: AppModel?
    var image: CGImage?
    var source: @MainActor (Bool) -> BreeSource? = { BreeTile.sharedSource(dark: $0) }

    var body: some View {
        let dark = colorScheme == .dark
        Group {
            if let model {
                BreePlayback(model: model, dark: dark, source: source)
            } else if let image = image ?? source(dark)?.still {
                Image(decorative: image, scale: 2).resizable().interpolation(.high)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

private struct BreePlayback: NSViewRepresentable {
    @ObservedObject var model: AppModel
    let dark: Bool
    let source: @MainActor (Bool) -> BreeSource?

    func makeNSView(context: Context) -> PlaybackView { PlaybackView(dark: dark, source: source) }

    func updateNSView(_ view: PlaybackView, context: Context) {
        view.model = model
        view.select(dark: dark)
        view.refresh()
    }

    static func dismantleNSView(_ view: PlaybackView, coordinator: ()) {
        view.model = nil
        view.reset()
    }
}

final class PlaybackView: NSView {
    weak var model: AppModel?
    private let source: @MainActor (Bool) -> BreeSource?
    private var dark: Bool
    private var displayed: BreeFrames.Pair?
    private var resting: BreeFrames.Pair?
    private(set) var motion = BreeMotion()
    private var frames: BreeFrames?
    private(set) var link: CADisplayLink?

    init(dark: Bool, source: @escaping @MainActor (Bool) -> BreeSource?) {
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
        guard visible, let model else { reset(); return }
        refresh(model.breeObservation(unoccluded: true), reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func refresh(_ observation: BreeObservation, reduceMotion: Bool,
                 makeFrames: (BreeSource) -> BreeFrames = { $0.playback() }) {
        motion.observe(observation, reduceMotion: reduceMotion)
        guard motion.needsTick else { stop(); return }
        guard link == nil, let source = source(dark) else { return }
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
        guard visible, let model else { reset(); return }
        present(at: clock.targetTimestamp) { model.breeObservation(unoccluded: true) }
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
            stop()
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
        motion = BreeMotion()
        stop()
    }

    private func stop() {
        guard let link else { return }
        link.invalidate()
        self.link = nil
        frames = nil
        show(nil)
    }
}
