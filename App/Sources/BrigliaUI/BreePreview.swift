#if !TESTER
import AppKit
import HostKit
import SwiftUI

extension Screenshots {
    private static func onWindow(side: CGFloat? = nil, image: CGImage? = nil) -> MainWindowView {
        let input = WindowInput(snapshot: snap(view: "running", owner: owner(), own: true), background: .enabled)
        var window = MainWindowView(face: WindowModel.face(input, lang: .en), lang: .en)
        window.breeSide = side ?? BreeTile.defaultSide
        window.previewFrame = image
        return window
    }

    private enum PreviewError: Error { case missingResources, missingFrame, renderFailed }

    static func renderWindow<V: View>(_ view: V, dark: Bool) throws -> CGImage {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.displayScale, 2))
        renderer.scale = 2
        var image: CGImage?
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance { image = renderer.cgImage }
        guard let image else { throw PreviewError.renderFailed }
        return image
    }

    // Render each window under its own AppKit drawing appearance before joining
    // them. Theme colours resolve dynamically against that appearance.
    private static func writePNG(_ windows: [CGImage], to file: URL) throws {
        guard let first = windows.first else { throw PreviewError.renderFailed }
        let image: CGImage
        if windows.count == 1 {
            image = first
        } else {
            guard let context = CGContext(data: nil, width: first.width * windows.count, height: first.height,
                                          bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw PreviewError.renderFailed }
            for (index, window) in windows.enumerated() {
                context.draw(window, in: CGRect(x: index * first.width, y: 0, width: first.width, height: first.height))
            }
            guard let pair = context.makeImage() else { throw PreviewError.renderFailed }
            image = pair
        }
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw PreviewError.renderFailed }
        try data.write(to: file)
    }

    static func renderComparisonFrame(_ image: CGImage, dark: Bool) throws -> CGImage {
        try renderWindow(framed(AnyView(onWindow(image: image)), size: Theme.mainSize, dark: dark), dark: dark)
    }

    static func writeComparisons(to out: URL, only: String?) -> Int {
        var count = 0
        for dark in [false, true] {
            let name = "main-anim-stills-" + (dark ? "dark" : "light")
            if let only, !name.contains(only) { continue }
            do {
                guard let folder = Resources.folder, let still = BreeTile.sharedSource(dark: dark)?.still
                else { throw PreviewError.missingResources }
                let reader = try BreeDecoder(folder: folder, segment: .typing, dark: dark)
                for _ in 0..<(BreeMotion.Segment.typing.count / 2) { _ = try reader.next() }
                guard let typing = try reader.next() else { throw PreviewError.missingFrame }
                let windows = try [still, typing].map { try renderComparisonFrame($0, dark: dark) }
                try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                try writePNG(windows, to: out.appendingPathComponent(name + ".png"))
                count += 1
            } catch {
                print("Could not write \(name): \(error)")
            }
        }
        return count
    }

    public static func animationFPS(quick: Bool) -> Int {
        quick ? 48 : BreeMotion.fps
    }

    /// Keep the original frame-by-frame preview. The quick preview samples
    /// the live clock, including repeated addresses while a frame is held.
    static func animationTimeline(quick: Bool = false) -> [BreeMotion.Frame] {
        let fps = animationFPS(quick: quick)
        var plan = BreeMotion()
        var result: [BreeMotion.Frame] = []
        func observe(_ started: Int, working: Bool) {
            plan.observe(BreeActivity(instance: "preview", image: 1, started: started, working: working))
        }
        func ticks(_ count: Int) {
            for _ in 0..<count {
                if quick {
                    let time = Double(result.count) / Double(fps)
                    result.append(plan.advance(at: time) ?? plan.frame)
                } else {
                    result.append(plan.advance())
                }
            }
        }
        func settle(hold: Int) {
            while plan.needsTick { ticks(1) }
            // The first still after 03 already counts toward the pause.
            ticks(hold - 1)
        }
        observe(0, working: false)
        ticks(quick ? fps : 3 * fps / 2)
        if quick {
            observe(1, working: true)
            ticks(fps / 2)
        }
        observe(1, working: false)
        settle(hold: quick ? 3 * fps / 2 : fps)
        observe(2, working: true)
        ticks((quick ? 9 : 12) * fps)
        observe(2, working: false)
        settle(hold: quick ? fps : 3 * fps / 2)
        return result
    }

    public enum AnimationAppearance: String { case light, dark, both }

    public static func writeAnimation(to out: URL, side: CGFloat?, appearance: AnimationAppearance,
                                      quick: Bool = false) throws -> Int {
        _ = NSApplication.shared
        let modes = appearance == .both ? [false, true] : [appearance == .dark]
        let sources = try modes.map { dark -> BreeSource in
            guard let source = BreeTile.sharedSource(dark: dark), source.still != nil
            else { throw PreviewError.missingResources }
            return source
        }
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let timeline = animationTimeline(quick: quick)
        var playback: BreeFrames?
        var pair: BreeFrames.Pair?
        for (number, frame) in timeline.enumerated() {
            try autoreleasepool {
                if frame == .still {
                    playback = nil
                    pair = nil
                } else if pair?.frame != frame {
                    if playback == nil { playback = sources.first?.playback() }
                    playback?.drain()
                    pair = try playback?.take(frame)
                    guard pair != nil else { throw PreviewError.missingFrame }
                }
                let windows = try sources.map { source -> CGImage in
                    guard let image = pair?.image(dark: source.dark) ?? source.still else { throw PreviewError.missingFrame }
                    return try renderWindow(onWindow(side: side, image: image), dark: source.dark)
                }
                try writePNG(windows, to: out.appendingPathComponent(String(format: "%05d.png", number)))
            }
        }
        return timeline.count
    }
}
#endif
