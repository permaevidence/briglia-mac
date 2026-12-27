import QuartzCore
import SwiftUI
import XCTest
@testable import BrigliaUI

/// Just after macOS has started, its first film can come without a picture. A second reader then gets one.
func checkThatFilmsCanBeRead(in folder: URL) throws {
    func picture() -> CGImage? { try? BreeDecoder(folder: folder, segment: .start).next() }
    _ = try XCTUnwrap(picture() ?? picture(), "macOS gave no picture of a film, twice in a row")
}

final class BreeFramesTests: XCTestCase {
    private let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")

    override func setUpWithError() throws { try checkThatFilmsCanBeRead(in: folder) }

    private func assertSameBitmap(_ image: CGImage, _ reference: CGImage) throws {
        XCTAssertEqual(image.width, reference.width)
        XCTAssertEqual(image.height, reference.height)
        XCTAssertEqual(image.bitmapInfo, reference.bitmapInfo)
        XCTAssertEqual(image.bitsPerPixel, reference.bitsPerPixel)
        XCTAssertEqual(image.colorSpace?.name as String?, reference.colorSpace?.name as String?)
        // Compare only pixels. The two providers may pad their rows differently.
        func pixels(_ image: CGImage) throws -> Data {
            let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
            let width = image.width * image.bitsPerPixel / 8
            var result = Data()
            for row in 0..<image.height {
                let offset = row * image.bytesPerRow
                result.append(bytes[offset..<(offset + width)])
            }
            return result
        }
        XCTAssertEqual(try pixels(image), try pixels(reference))
    }

    @MainActor
    func testStillAndFirstPlannedTickUseTheSameStartBitmap() throws {
        try checkStart(dark: false)
        try checkStart(dark: true)
    }

    @MainActor
    private func checkStart(dark: Bool) throws {
        let source = BreeSource(folder: folder, dark: dark)
        let still = try XCTUnwrap(source.still)
        let decoder = try BreeDecoder(folder: folder, segment: .start, dark: dark)
        let zero = try XCTUnwrap(try decoder.next())
        XCTAssertEqual(still.colorSpace?.name as String?, CGColorSpace.sRGB as String)
        try assertSameBitmap(still, zero)

        var plan = BreeMotion()
        plan.observe(BreeActivity(instance: "test", image: 1, started: 1, working: true))
        let playback = source.playback()
        playback.drain()
        let first = plan.advance()
        XCTAssertEqual(first, .init(segment: .start, index: 0))
        let tick = try XCTUnwrap(playback.take(first)).image(dark: dark)
        XCTAssertTrue(tick === still)
        try assertSameBitmap(tick, zero)
        let second = try XCTUnwrap(playback.take(plan.advance())).image(dark: dark)
        try assertSameBitmap(second, XCTUnwrap(try decoder.next()))

        let tile = BreeTile(side: 128, model: nil, image: nil) { requestedDark in
            XCTAssertEqual(requestedDark, dark)
            return source
        }
        let scheme: ColorScheme = dark ? .dark : .light
        let bare = Image(decorative: tick, scale: 2).resizable().interpolation(.high).frame(width: 128, height: 128)
        try assertSameBitmap(render(tile, scheme), render(bare, scheme))
    }

    @MainActor
    private func render<V: View>(_ view: V, _ scheme: ColorScheme) throws -> CGImage {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, scheme))
        renderer.scale = 2
        return try XCTUnwrap(renderer.cgImage)
    }

    // Let AppKit and SwiftUI supply the same wrapper layers and clipping defaults
    // as the live tile, independently of any styling in BreeTile or PlaybackView.
    private struct BarePlayback: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    @MainActor
    private func playback(in view: NSView) -> PlaybackView? {
        if let playback = view as? PlaybackView { return playback }
        for child in view.subviews {
            if let found = playback(in: child) { return found }
        }
        return nil
    }

    @MainActor
    private func playbackLayers(from view: NSView, through host: NSView) throws
        -> (layers: [CALayer], reachesHost: Bool) {
        let root = try XCTUnwrap(host.layer)
        var layers: [CALayer] = []
        func collect(from start: CALayer?) {
            var next = start
            while let layer = next, !layers.contains(where: { $0 === layer }) {
                layers.append(layer)
                if layer === root { break }
                next = layer.superlayer
            }
        }

        collect(from: try XCTUnwrap(view.layer))
        let reachesHost = layers.last === root
        // Offscreen, the represented view's layer tree can end below the host.
        // Resume at enclosing views so disconnected wrappers are checked too.
        var ancestor = view
        while layers.last !== root {
            ancestor = try XCTUnwrap(ancestor.superview, "Expected the view inside its host")
            collect(from: ancestor.layer)
        }
        return (layers, reachesHost)
    }

    @MainActor
    private func assertUnadorned(_ layer: CALayer, like bare: CALayer, _ location: String) {
        // Even a layer with no visible shadow has a default radius and color.
        XCTAssertEqual(layer.shadowOpacity, 0, location)
        XCTAssertEqual(layer.shadowRadius, bare.shadowRadius, location)
        XCTAssertEqual(layer.shadowColor, bare.shadowColor, location)
        XCTAssertEqual(layer.shadowOffset, bare.shadowOffset, location)
        XCTAssertNil(layer.shadowPath, location)
        XCTAssertEqual(layer.borderWidth, 0, location)
        XCTAssertEqual(layer.borderColor, bare.borderColor, location)
        XCTAssertEqual(layer.cornerRadius, 0, location)
        XCTAssertNil(layer.mask, location)
        XCTAssertEqual(layer.masksToBounds, bare.masksToBounds, location)
        XCTAssertEqual(layer.backgroundColor, bare.backgroundColor, location)
    }

    @MainActor
    func testTileLeavesTransparentPixelsClearAndLiveLayerUnadorned() throws {
        _ = NSApplication.shared
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 288, height: 288, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.clear(CGRect(x: 0, y: 0, width: 288, height: 288))
        let clear = try XCTUnwrap(bitmap.makeImage())
        let light = BreeSource(folder: folder)
        let dark = BreeSource(folder: folder, dark: true)
        let bareView = NSView(frame: .zero)
        bareView.layer = CALayer()
        bareView.wantsLayer = true
        // Check the initializer's writes before AppKit can resynchronize the
        // layer with the view during sizing, appearance changes or layout.
        let initial = PlaybackView(dark: false) { $0 ? dark : light }
        assertUnadorned(try XCTUnwrap(initial.layer), like: try XCTUnwrap(bareView.layer), "PlaybackView.init")

        let model = AppModel(outside: AppOutside())
        let live = BreeTile(side: 128, model: model, image: nil) { $0 ? dark : light }
        let reference = BarePlayback(view: bareView).frame(width: 128, height: 128).accessibilityHidden(true)
        let host = NSHostingView(rootView: live.frame(width: 288, height: 288))
        let bareHost = NSHostingView(rootView: reference.frame(width: 288, height: 288))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 576, height: 288),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        let hosts: [NSView] = [host, bareHost]
        for (index, child) in hosts.enumerated() {
            child.frame = CGRect(x: index * 288, y: 0, width: 288, height: 288)
            child.wantsLayer = true
            content.addSubview(child)
        }
        for source in [light, dark, light] {
            let scheme: ColorScheme = source.dark ? .dark : .light
            let tile = BreeTile(side: 128, model: nil, image: clear) { _ in source }
            let bare = Image(decorative: clear, scale: 2).resizable().interpolation(.high).frame(width: 128, height: 128)
            try assertSameBitmap(render(tile, scheme), render(bare, scheme))
            window.appearance = NSAppearance(named: source.dark ? .darkAqua : .aqua)
            host.layoutSubtreeIfNeeded()
            bareHost.layoutSubtreeIfNeeded()
            content.displayIfNeeded()
            let view = try XCTUnwrap(playback(in: host))
            view.select(dark: source.dark)
            let (layers, reachesHost) = try playbackLayers(from: view, through: host)
            let controls = try playbackLayers(from: bareView, through: bareHost).layers
            let still = try XCTUnwrap(source.still)
            XCTAssertTrue((layers[0].contents as AnyObject?) === still)
            XCTAssertEqual(layers.count, controls.count, "Unexpected wrapper around the live tile")
            for (depth, pair) in zip(layers, controls).enumerated() {
                assertUnadorned(pair.0, like: pair.1, "\(scheme) layer \(depth)")
            }

            // The opaque 128-point still occupies [80, 208) in the clear host.
            // Check that it rendered and that the pixels just outside stay clear.
            bitmap.clear(CGRect(x: 0, y: 0, width: 288, height: 288))
            if reachesHost {
                try XCTUnwrap(host.layer).render(in: bitmap)
            } else {
                // Rendering the host alone would omit the detached playback layer.
                let frame = view.convert(view.bounds, to: host)
                bitmap.saveGState()
                bitmap.translateBy(x: frame.minX, y: frame.minY)
                layers[0].render(in: bitmap)
                bitmap.restoreGState()
            }
            let pixels = NSBitmapImageRep(cgImage: try XCTUnwrap(bitmap.makeImage()))
            XCTAssertEqual(try XCTUnwrap(pixels.colorAt(x: 144, y: 144)).alphaComponent, 1)
            for edge in [79, 208] {
                XCTAssertEqual(try XCTUnwrap(pixels.colorAt(x: edge, y: 144)).alphaComponent, 0)
                XCTAssertEqual(try XCTUnwrap(pixels.colorAt(x: 144, y: edge)).alphaComponent, 0)
            }
        }
    }

    func testIdleReadsOnceAndReleasesTheReader() throws {
        var reads = 0
        weak var reader: BreeDecoder?
        func fallback() -> CGImage? {
            XCTFail("The PNG should only be loaded if decoding fails")
            return nil
        }
        let source = BreeSource(folder: folder, fallback: fallback) { decoder in
            reader = decoder
            reads += 1
            return try decoder.next()
        }
        let still = try XCTUnwrap(source.still)
        for _ in 0..<100 { XCTAssertTrue(source.still === still) }
        XCTAssertEqual(reads, 1)
        XCTAssertNil(reader)
    }

    func testFailedDecodeUsesFallbackOnlyForTheStill() throws {
        let fallback = try XCTUnwrap(try BreeDecoder(folder: folder, segment: .return).next())
        let source = BreeSource(folder: folder, fallback: { fallback }) { _ in throw BreeDecoder.Failure.badFrame }
        XCTAssertTrue(source.still === fallback)
        let playback = source.playback()
        playback.drain()
        let start = try XCTUnwrap(playback.take(.init(segment: .start, index: 0))).light
        XCTAssertFalse(start === fallback)
        try assertSameBitmap(start, XCTUnwrap(try BreeDecoder(folder: folder, segment: .start).next()))
    }

    func testRealVideosDecodeToThePlannedCounts() throws {
        try checkCounts(dark: false)
        try checkCounts(dark: true)
    }

    private func checkCounts(dark: Bool) throws {
        for (segment, expected) in [(BreeMotion.Segment.start, 96), (.typing, 88), (.return, 96)] {
            let decoder = try BreeDecoder(folder: folder, segment: segment, dark: dark)
            var count = 0
            while let image = try decoder.next() {
                XCTAssertEqual(image.width, 288)
                XCTAssertEqual(image.height, 288)
                count += 1
            }
            XCTAssertEqual(count, expected)
            XCTAssertEqual(segment.count, expected)
        }
    }

    @MainActor
    func testLastFrameAppearanceChangeKeepsBothExitsReadyWithoutDraining() throws {
        let light = BreeSource(folder: folder)
        let dark = BreeSource(folder: folder, dark: true)
        var loads = 0
        let view = PlaybackView(dark: false) { useDark in
            loads += 1
            return useDark ? dark : light
        }
        let frames = light.playback()
        let sequence: [BreeMotion.Segment] = [.start, .typing, .typing, .return, .start, .return]
        var showingDark = false
        var restingDark: CGImage?
        view.select(dark: showingDark)
        let initialLoads = loads
        frames.drain()
        for segment in sequence {
            for index in 0..<segment.count {
                if index > 0 { frames.drain() }
                let pair = try XCTUnwrap(frames.take(.init(segment: segment, index: index)))
                view.show(pair)
                if index == 0 {
                    if segment == .start { restingDark = pair.dark }
                    XCTAssertTrue((view.layer?.contents as AnyObject?) === pair.image(dark: showingDark))
                    let reference = try BreeDecoder(folder: folder, segment: segment, dark: showingDark)
                    try assertSameBitmap(pair.image(dark: showingDark), XCTUnwrap(try reference.next()))
                }
                if index == segment.count - 1 {
                    showingDark.toggle()
                    view.select(dark: showingDark)
                    XCTAssertTrue((view.layer?.contents as AnyObject?) === pair.image(dark: showingDark))
                    for exit in segment.successors { XCTAssertTrue(frames.prefetched(exit)) }
                    // Next operation is take(0). No drain or decoder startup at the join.
                }
            }
        }
        view.select(dark: true)
        view.show(nil)
        XCTAssertEqual(loads, initialLoads, "Even 03 → still must not request a new source")
        let still = try XCTUnwrap(restingDark)
        XCTAssertTrue((view.layer?.contents as AnyObject?) === still)
        try assertSameBitmap(still, XCTUnwrap(dark.still))
    }

    func testEachExitAlreadyHasItsFirstFrameBeforeTheLastTick() throws {
        let assets = BreeSource(folder: folder)
        let source = assets.playback()
        source.drain()
        // Exercise both forks, including the independent cursor for the loop.
        for segment in [BreeMotion.Segment.start, .typing, .typing, .return, .start, .return] {
            for index in 0..<segment.count {
                // Drain only work scheduled on earlier ticks, never at a join.
                if index > 0 { source.drain() }
                if index == segment.count - 1 {
                    for next in segment.successors { XCTAssertTrue(source.prefetched(next), "\(segment) → \(next)") }
                }
                let frame = BreeMotion.Frame(segment: segment, index: index)
                let pair = try XCTUnwrap(source.take(frame))
                if segment == .start && index == 0 { XCTAssertTrue(pair.light === assets.still) }
            }
        }
    }

    func testFailedTypingReadPreservesBufferedPairsAndResumesAtTheMissingSample() throws {
        let retrying = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        var injected = false // accessed only on the decoder queue
        let frames = BreeFrames(source: BreeSource(folder: folder)) { decoder, frame, dark, cached in
            let image = try decoder.next(reusing: cached)
            if frame == .init(segment: .typing, index: 24), dark {
                if !injected {
                    injected = true
                    throw BreeDecoder.Failure.badFrame // both readers already consumed sample 24
                }
                retrying.signal()
                _ = resume.wait(timeout: .now() + 10)
            }
            return image
        }
        for index in 0..<96 {
            frames.drain()
            _ = try XCTUnwrap(frames.take(.init(segment: .start, index: index)))
        }
        let light = try BreeDecoder(folder: folder, segment: .typing)
        let dark = try BreeDecoder(folder: folder, segment: .typing, dark: true)
        for index in 0..<88 {
            let frame = BreeMotion.Frame(segment: .typing, index: index)
            if index == 21 {
                XCTAssertEqual(retrying.wait(timeout: .now() + 40), .success)
            }
            if index == 24 {
                XCTAssertNil(try frames.take(frame), "Hold the committed frame while the missing pair is unavailable")
                resume.signal()
            }
            // 21...23 must still be consumable while recovery is blocked.
            if !(21...23).contains(index) { frames.drain() }
            let pair = try XCTUnwrap(frames.take(frame))
            try assertSameBitmap(pair.light, XCTUnwrap(try light.next()))
            try assertSameBitmap(pair.dark, XCTUnwrap(try dark.next()))
        }
        _ = try XCTUnwrap(frames.take(.init(segment: .return, index: 0)))
    }

    @MainActor
    func testPersistentFailureStopsPlaybackUntilAnotherTurn() throws {
        _ = NSApplication.shared
        let source = BreeSource(folder: folder)
        let still = try XCTUnwrap(source.still)
        let working = BreeObservation.activity(.init(instance: "cli", image: 1, started: 1, working: true))
        let idle = BreeObservation.activity(.init(instance: "cli", image: 1, started: 1, working: false))
        let next = BreeObservation.activity(.init(instance: "cli", image: 1, started: 2, working: true))
        for fault in [BreeMotion.Frame(segment: .start, index: 0), .init(segment: .return, index: 12)] {
            let view = PlaybackView(dark: false) { _ in source }
            defer { view.reset() }
            weak var playback: BreeFrames?
            weak var failedReader: BreeDecoder?
            let exhausted = DispatchSemaphore(value: 0)
            var attempts = 0
            view.refresh(working, reduceMotion: false) { source in
                let frames = BreeFrames(source: source) { decoder, frame, dark, cached in
                    if frame == fault && dark { // even a fault in the unused appearance
                        failedReader = decoder
                        attempts += 1
                        if attempts == 1 + BreeFrames.retryDelays.count { exhausted.signal() }
                        throw BreeDecoder.Failure.badFrame
                    }
                    return try decoder.next(reusing: cached)
                }
                playback = frames
                return frames
            }
            XCTAssertNotNil(view.link)
            var time = 0.0
            if fault.segment == .return {
                for index in 0..<96 {
                    playback?.drain()
                    view.present(at: time) { working }
                    XCTAssertEqual(view.motion.frame, .init(segment: .start, index: index))
                    time += 1
                }
                view.refresh(idle, reduceMotion: false)
                for index in 0..<fault.index {
                    playback?.drain()
                    view.present(at: time) { idle }
                    XCTAssertEqual(view.motion.frame, .init(segment: .return, index: index))
                    time += 1
                }
            }
            XCTAssertEqual(exhausted.wait(timeout: .now() + 40), .success)
            playback?.drain()
            XCTAssertEqual(attempts, 1 + BreeFrames.retryDelays.count)
            XCTAssertNil(failedReader)
            let current = fault.segment == .start ? working : idle
            view.present(at: time) { current }
            XCTAssertNil(view.link)
            XCTAssertNil(playback)
            XCTAssertEqual(view.motion.frame, .still)
            XCTAssertFalse(view.motion.needsTick)
            XCTAssertTrue((view.layer?.contents as AnyObject?) === still)

            view.refresh(.unavailable, reduceMotion: false)
            view.refresh(current, reduceMotion: false)
            XCTAssertNil(view.link, "Repeated observations must not reopen the failed stream")
            view.refresh(next, reduceMotion: false) { source in
                let fresh = source.playback()
                playback = fresh
                return fresh
            }
            playback?.drain()
            view.present(at: time + 1) { next }
            XCTAssertNotNil(view.link)
            XCTAssertEqual(view.motion.frame, .init(segment: .start, index: 0))
            XCTAssertEqual(view.motion.rate, 1)
        }
    }

    #if !TESTER
    @MainActor
    func testMainWindowResolvesAndRendersBreeFromAppResources() throws {
        let prior = Resources.folder
        defer { Resources.folder = prior }
        Resources.folder = folder
        let shot = try XCTUnwrap(Screenshots.all.first { $0.name == "main-01-on" })
        for dark in [false, true] {
            let still = try XCTUnwrap(BreeTile.sharedSource(dark: dark)?.still)
            XCTAssertGreaterThan(still.width, 0)
            XCTAssertGreaterThan(still.height, 0)
            let (left, top, side) = try breeBounds(dark: dark)
            let view = Screenshots.framed(shot.view(.en), size: shot.size, dark: dark)
            let window = NSBitmapImageRep(cgImage: try Screenshots.renderWindow(view, dark: dark))
            let paper = try rgb(window, left + 1, top + 1)
            var contrast = 0
            for y in stride(from: 4, to: side, by: 8) {
                for x in stride(from: 4, to: side, by: 8) {
                    let pixel = try rgb(window, left + x, top + y)
                    for (a, b) in zip(pixel, paper) { contrast = max(contrast, abs(a - b)) }
                }
            }
            XCTAssertGreaterThan(contrast, 32, "Blank Bree tile, dark=\(dark)")
        }
    }

    @MainActor
    func testScreenshotsRequireBothStillsBeforeRendering() throws {
        let prior = Resources.folder
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer {
            Resources.folder = prior
            try? FileManager.default.removeItem(at: scratch)
        }
        let out = scratch.appendingPathComponent("shots")
        for name in ["bree-still", "bree-still-dark"] {
            Resources.folder = scratch
            XCTAssertThrowsError(try Screenshots.writeAll(to: out, only: "main-01-on")) { error in
                XCTAssertEqual((error as? Screenshots.MissingStill)?.name, name)
                let message = String(describing: error)
                XCTAssertTrue(message.contains(name + ".png"))
                XCTAssertTrue(message.contains("BRIGLIA_UI_RESOURCES"))
                XCTAssertFalse(message.contains("\n"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
            try FileManager.default.copyItem(at: folder.appendingPathComponent(name + ".png"),
                                             to: scratch.appendingPathComponent(name + ".png"))
        }
        Resources.folder = folder
        XCTAssertEqual(try Screenshots.writeAll(to: out, only: "main-01-on"), Lang.allCases.count * 2)
    }

    @MainActor
    private func rgb(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> [Int] {
        let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        return [color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) }
    }

    @MainActor
    private func breeBounds(dark: Bool) throws -> (left: Int, top: Int, side: Int) {
        // Locate the square independently of the layout and the artwork.
        let side = BreeTile.defaultSide
        let marker = try render(Color(red: 0, green: 1, blue: 0).frame(width: side, height: side), .light)
        let guide = NSBitmapImageRep(cgImage: try Screenshots.renderComparisonFrame(marker, dark: dark))
        let center = guide.pixelsWide / 2
        let top = try XCTUnwrap(try (0..<guide.pixelsHigh).first { y in
            let pixel = try rgb(guide, center, y)
            return pixel[0] < 32 && pixel[1] > 220
        })
        return (center - marker.width / 2, top, marker.width)
    }

    @MainActor
    func testMidIntroSwitchImmediatelyMatchesWindowPaperAtTheSameIndex() throws {
        let light = BreeSource(folder: folder)
        let dark = BreeSource(folder: folder, dark: true)
        let view = PlaybackView(dark: false) { $0 ? dark : light }
        let frames = light.playback()
        for index in 0..<24 {
            frames.drain()
            view.show(try XCTUnwrap(frames.take(.init(segment: .start, index: index))))
        }
        frames.drain()
        let pair = try XCTUnwrap(frames.take(.init(segment: .start, index: 24)))
        view.show(pair)
        for isDark in [false, true, false] {
            view.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            view.viewDidChangeEffectiveAppearance()
            let contents = pair.image(dark: isDark)
            XCTAssertTrue((view.layer?.contents as AnyObject?) === contents)
            let reference = try BreeDecoder(folder: folder, segment: .start, dark: isDark)
            for _ in 0..<24 { _ = try reference.next() }
            try assertSameBitmap(contents, XCTUnwrap(try reference.next()))
            let (left, top, side) = try breeBounds(dark: isDark)
            let window = NSBitmapImageRep(cgImage: try Screenshots.renderComparisonFrame(contents, dark: isDark))
            for x in [left, left + side - 1] {
                for y in [top, top + side - 1] {
                    let paper = try rgb(window, x == left ? x - 1 : x + 1, y)
                    let corner = try rgb(window, x, y)
                    for (a, b) in zip(corner, paper) { XCTAssertLessThanOrEqual(abs(a - b), 1) }
                }
            }
        }
    }

    @MainActor
    func testFramedWindowShowsPaperImmediatelyOutsideBree() throws {
        for dark in [false, true] {
            let (left, top, side) = try breeBounds(dark: dark)
            let still = try XCTUnwrap(BreeSource(folder: folder, dark: dark).still)
            let window = NSBitmapImageRep(cgImage: try Screenshots.renderComparisonFrame(still, dark: dark))
            let swatch = try Screenshots.renderWindow(Theme.paper.frame(width: 1, height: 1), dark: dark)
            let paper = try rgb(NSBitmapImageRep(cgImage: swatch), 0, 0)
            perimeter: for i in 0..<side {
                for (x, y) in [(left - 1, top + i), (left + side, top + i),
                               (left + i, top - 1), (left + i, top + side)] {
                    let pixel = try rgb(window, x, y)
                    if zip(pixel, paper).contains(where: { abs($0.0 - $0.1) > 1 }) {
                        XCTFail("dark=\(dark) at (\(x), \(y)): expected paper \(paper), got \(pixel)")
                        break perimeter
                    }
                }
            }
        }
    }

    @MainActor
    func testPreviewHoldsAndCompleteIterations() {
        XCTAssertEqual(Screenshots.animationFPS(quick: false), 24)
        let timeline = Screenshots.animationTimeline()
        var expected: [BreeMotion.Frame] = []
        func play(_ segment: BreeMotion.Segment, times: Int = 1) {
            for _ in 0..<times {
                for index in 0..<segment.count { expected.append(.init(segment: segment, index: index)) }
            }
        }
        play(.still, times: 36)
        play(.start); play(.return)
        play(.still, times: 24)
        play(.start); play(.typing, times: 3); play(.return)
        play(.still, times: 36)
        XCTAssertEqual(timeline.count, 744)
        XCTAssertEqual(timeline, expected)
    }

    @MainActor
    func testQuickPreviewShowsBothRepliesAt48FPS() {
        XCTAssertEqual(Screenshots.animationFPS(quick: true), 48)
        let timeline = Screenshots.animationTimeline(quick: true)
        var expected: [BreeMotion.Frame] = []
        func hold(_ count: Int) {
            expected.append(contentsOf: repeatElement(.still, count: count))
        }
        func play(_ part: BreeMotion.Segment, heldTwice: Int = 0) {
            for index in 0..<part.count {
                let frame = BreeMotion.Frame(segment: part, index: index)
                expected.append(frame)
                if index < heldTwice { expected.append(frame) }
            }
        }
        // At 48 fps the six-frame ramp adds two held samples after work ends.
        hold(48)
        play(.start, heldTwice: 12 + 2) // 0.5 s of observed work
        play(.return)
        hold(72)
        play(.start, heldTwice: 96)
        play(.typing, heldTwice: 88)
        play(.typing, heldTwice: 32 + 2) // 9 s of work ends inside loop two
        play(.return)
        hold(48)
        XCTAssertEqual(timeline, expected)
    }
    #endif
}
