import AppKit
import QuartzCore
import XCTest
@testable import BrigliaUI

final class CharacterAnimationTests: XCTestCase {
    private let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")

    override func setUpWithError() throws { try checkThatFilmsCanBeRead(in: resources) }

    // Deliberately use the same process counters in different views. No
    // dictionary keyed by process or artwork should mediate these samples.
    private func sample(_ started: Int, working: Bool = false) -> BreeObservation {
        .activity(.init(instance: "cli", image: 1, started: started, working: working))
    }

    func testResourceNamesAreClosedAndMatchBothAppearances() {
        let names = ["bree", "ginger", "tofu", "domino", "rigatoni", "hugo", "mango", "verdi"]
        XCTAssertEqual(AssistantCharacter.allCases.map(\.rawValue), names)
        for invalid in ["", "Bree", "../bree", "fox", "verdi-dark", "mango "] {
            XCTAssertNil(AssistantCharacter(rawValue: invalid))
        }
        var files = Set<String>()
        for character in AssistantCharacter.allCases {
            for dark in [false, true] {
                let suffix = dark ? "-dark" : ""
                for (segment, count) in [(BreeMotion.Segment.start, 96), (.typing, 88), (.return, 96), (.still, 1)] {
                    let ext = segment == .still ? "png" : "mp4"
                    let file = character.resource(segment, dark: dark)
                    XCTAssertEqual(file, "\(character.rawValue)-\(segment.rawValue)\(suffix).\(ext)")
                    XCTAssertTrue(files.insert(file).inserted)
                    XCTAssertEqual(character.counts[segment], count)
                    XCTAssertEqual(segment.count, count)
                }
            }
        }
        XCTAssertEqual(files.count, 64)
        XCTAssertEqual(BreeMotion.fps, 24)
    }

    func testResourcesContainExactlyTheCharacterSetsAndOriginalIcons() throws {
        var expected: Set<String> = ["app-icon.png"]
        for character in AssistantCharacter.allCases {
            // The head stands on sheets of every colour.
            expected.insert(character.head + ".png")
            let head = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: resources.appendingPathComponent(character.head + ".png"))))
            XCTAssertEqual(head.colorAt(x: 0, y: 0)?.alphaComponent, 0, character.head)
            for dark in [false, true] {
                for segment in [BreeMotion.Segment.still, .start, .typing, .return] {
                    expected.insert(character.resource(segment, dark: dark))
                }
            }
        }
        let files = try FileManager.default.contentsOfDirectory(at: resources,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        let assets = files.filter { $0.lastPathComponent != ".DS_Store" }
        XCTAssertEqual(assets.map(\.lastPathComponent).sorted(), expected.sorted())
        for file in assets {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            XCTAssertEqual(values.isRegularFile, true, file.lastPathComponent)
            XCTAssertEqual(values.isSymbolicLink, false, file.lastPathComponent)
        }
    }

    func testEveryCharacterLoadsItsRealStillAndDecodesBothAppearancesToTheEnd() throws {
        for character in AssistantCharacter.allCases {
            for dark in [false, true] {
                let name = character.resource(.still, dark: dark)
                let source = BreeSource(folder: resources, character: character, dark: dark, mode: .group, read: { _ in
                    XCTFail("Unexpected video fallback for " + name)
                    return nil
                })
                XCTAssertTrue(source.hasClips, name)
                let still = try XCTUnwrap(source.still, name)
                XCTAssertEqual(still.width, 288, name)
                XCTAssertEqual(still.height, 288, name)

                for (segment, count) in [(BreeMotion.Segment.start, 96), (.typing, 88), (.return, 96)] {
                    try autoreleasepool {
                        let file = character.resource(segment, dark: dark)
                        let decoder = try BreeDecoder(folder: resources, character: character, segment: segment, dark: dark)
                        for index in 0..<count {
                            let frame = try XCTUnwrap(try decoder.next(), "\(file) frame \(index)")
                            XCTAssertEqual(frame.width, 288, file)
                            XCTAssertEqual(frame.height, 288, file)
                        }
                        XCTAssertNil(try decoder.next(), file)
                    }
                }
            }
        }
    }

    /// No square around a character in light mode, standing or moving.
    func testEveryLightPictureEndsInTheWindowsOwnColour() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        func edge(_ image: CGImage) throws -> [[UInt8]] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 288, height: 288, bitsPerComponent: 8, bytesPerRow: 288 * 4,
                                                  space: space, bitmapInfo: info))
            defer { withExtendedLifetime(context) {} }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 288, height: 288))
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            var points: [[UInt8]] = []
            for i in 0..<288 {
                for (x, y) in [(i, 0), (i, 287), (0, i), (287, i)] {
                    let at = (y * 288 + x) * 4
                    points.append([bytes[at], bytes[at + 1], bytes[at + 2]])
                }
            }
            return points
        }
        let paper: [UInt8] = [0xF7, 0xFA, 0xFB]
        for character in AssistantCharacter.allCases {
            let source = BreeSource(folder: resources, character: character, mode: .group)
            XCTAssertTrue(try edge(XCTUnwrap(source.still)).allSatisfy { $0 == paper }, character.rawValue)
            for segment in [BreeMotion.Segment.start, .typing, .return] {
                let decoder = try BreeDecoder(folder: resources, character: character, segment: segment)
                let shown = try edge(XCTUnwrap(try decoder.next()))
                // The compression leaves single points a little off.
                let same = shown.filter { (point: [UInt8]) -> Bool in
                    (0..<3).allSatisfy { (i: Int) -> Bool in abs(Int(point[i]) - Int(paper[i])) <= 1 }
                }
                XCTAssertGreaterThan(same.count, shown.count * 95 / 100, character.resource(segment, dark: false))
            }
        }
    }

    func testEightClocksWithQuickRepliesWorkFailureAndAStaleSample() {
        var clocks = AssistantCharacter.allCases.map { BreeMotion(counts: $0.counts) }
        let working = sample(11, working: true)
        for index in clocks.indices {
            clocks[index].observe(sample(10))
            clocks[index].observe(index.isMultiple(of: 2) ? sample(11) : working)
            XCTAssertEqual(clocks[index].advance(at: Double(index)), BreeMotion.Frame(segment: .start, index: 0))
        }
        clocks[0].observe(sample(12))
        clocks[1].playbackFailed()
        clocks[1].observe(working)
        clocks[2].observe(.inactive)
        clocks[3].observe(working, reduceMotion: true)
        XCTAssertEqual(clocks.map(\.pendingStarts), [1, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(clocks.map(\.needsTick), [true, false, true, false, true, true, true, true])
        XCTAssertNil(clocks[5].advance(at: 5.02))
        XCTAssertEqual(clocks[6].advance(at: 6.04), BreeMotion.Frame(segment: .start, index: 1))
        XCTAssertEqual(clocks[4].frame.index, 0)
        XCTAssertEqual(clocks[7].frame.index, 0)
        for index in [4, 5, 7] {
            for _ in 1..<96 { clocks[index].advance() }
        }
        XCTAssertEqual(clocks[4].rate, 2)
        XCTAssertEqual(clocks[5].rate, 1)
        XCTAssertEqual(clocks[4].advance().segment, .return)
        XCTAssertEqual(clocks[5].advance { working.shown(observedAt: 100, now: 115) }.segment, .typing)
        XCTAssertEqual(clocks[7].advance { working.shown(observedAt: 100, now: 116) }.segment, .return)
        XCTAssertEqual(working.shown(observedAt: nil, now: 100), .unavailable)
        XCTAssertEqual(working.shown(observedAt: 101, now: 100), .unavailable)
        XCTAssertEqual(sample(11).shown(observedAt: nil, now: 100), sample(11))
    }

    func testCustomSegmentLengthsSurviveFailureAndReduceMotion() {
        var clock = BreeMotion(counts: .init(start: 2, typing: 3, returning: 4))
        clock.observe(sample(1, working: true))
        clock.playbackFailed()
        clock.observe(sample(2, working: true))
        XCTAssertEqual((0..<5).map { _ in clock.advance().segment }, [.start, .start, .typing, .typing, .typing])
        clock.observe(sample(2))
        XCTAssertEqual((0..<5).map { _ in clock.advance().segment }, [.return, .return, .return, .return, .still])
        clock.observe(sample(3, working: true), reduceMotion: true)
        clock.observe(sample(4))
        XCTAssertFalse(clock.needsTick)
        clock.observe(sample(5))
        XCTAssertEqual((0..<7).map { _ in clock.advance().segment },
                       [.start, .start, .return, .return, .return, .return, .still])
    }

    func testDefaultSourceStillUsesBreeVideoZeroForBothAppearances() throws {
        for dark in [false, true] {
            let source = BreeSource(folder: resources, dark: dark)
            XCTAssertEqual(source.character, .bree)
            let still = try XCTUnwrap(source.still)
            let playback = source.playback()
            playback.drain()
            let pair = try XCTUnwrap(playback.take(.init(segment: .start, index: 0)))
            XCTAssertTrue(pair.image(dark: dark) === still)
        }
    }

    @MainActor
    func testSingleWindowReduceMotionLeavesTheOriginalBareStill() throws {
        _ = NSApplication.shared
        let source = BreeSource(folder: resources)
        let still = try XCTUnwrap(source.still)
        let view = PlaybackView(dark: false, marksFallback: false) { _ in source }
        defer { view.reset() }
        view.refresh(sample(1, working: true), reduceMotion: true)
        XCTAssertNil(view.link)
        XCTAssertFalse(view.showsWorkingMark)
        XCTAssertTrue((view.layer?.contents as AnyObject?) === still)
    }

    // Exercise the real resolver without depending on an asset import.
    // There are no bree-* files in the destination, even as a fallback.
    private func fixture(_ slug: String, omitting: String? = nil) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        for suffix in ["", "-dark"] {
            for file in ["start\(suffix).mp4", "typing\(suffix).mp4", "return\(suffix).mp4", "still\(suffix).png"]
                where file != omitting {
                try FileManager.default.copyItem(at: resources.appendingPathComponent("bree-" + file),
                                                 to: folder.appendingPathComponent(slug + "-" + file))
            }
        }
        return folder
    }

    func testGroupUsesPNGAtRestAndBoundedPairedLookaheadThroughLoopAndReturn() throws {
        let folder = try fixture("ginger")
        let source = BreeSource(folder: folder, character: .ginger, mode: .group, read: { _ in
            XCTFail("An idle group tile with a still should not read a video frame")
            return nil
        })
        XCTAssertTrue(source.hasClips)
        XCTAssertEqual(source.still?.width, 288)
        XCTAssertNil(BreeSource(folder: folder, character: .tofu, mode: .group).still)
        var reads = 0 // Inspected only after draining all requested work.
        let frames = BreeFrames(source: source) { decoder, _, _, cached in
            reads += 1
            return try decoder.next(reusing: cached)
        }
        frames.drain()
        XCTAssertEqual(reads, 4)
        for segment in [BreeMotion.Segment.start, .typing, .typing, .return] {
            for index in 0..<source.character.counts[segment] {
                let frame = BreeMotion.Frame(segment: segment, index: index)
                let pair = try XCTUnwrap(frames.take(frame))
                XCTAssertEqual(pair.frame, frame)
                XCTAssertFalse(pair.light === pair.dark)
                frames.drain()
                if segment == .start {
                    // Four pairs ahead until the last four are queued.
                    // Two more pairs per possible exit, never a full clip.
                    let expectedPairs = index < 91 ? index + 5 : 96 + 2 + 2
                    XCTAssertEqual(reads, 2 * expectedPairs)
                }
            }
            for exit in segment.successors { XCTAssertTrue(frames.prefetched(exit)) }
        }
    }

    @MainActor
    func testSameArtworkHasIndependentReadersClocksAppearanceAndReduceMotion() throws {
        _ = NSApplication.shared
        let folder = try fixture("mango")
        let source = BreeSource(folder: folder, character: .mango, mode: .group)
        let quick = PlaybackView(dark: false, character: .mango) { _ in source }
        let live = PlaybackView(dark: false, character: .mango) { _ in source }
        defer { quick.reset(); live.reset() }
        quick.select(dark: false)
        live.select(dark: false)
        let idle = sample(11)
        let working = sample(11, working: true)
        weak var first: BreeFrames?
        weak var second: BreeFrames?
        quick.refresh(sample(10), reduceMotion: false)
        quick.refresh(idle, reduceMotion: false) { source in
            let frames = source.playback()
            first = frames
            return frames
        }
        live.refresh(working, reduceMotion: false) { source in
            let frames = source.playback()
            second = frames
            return frames
        }
        XCTAssertNotNil(quick.link)
        XCTAssertNotNil(live.link)
        XCTAssertFalse(quick.link === live.link)
        XCTAssertFalse(first === second)
        first?.drain()
        second?.drain()
        quick.present(at: 0) { idle }
        live.present(at: 10) { working }
        quick.present(at: 0.04) { idle }
        XCTAssertEqual(quick.motion.frame, .init(segment: .start, index: 1))
        XCTAssertEqual(live.motion.frame, .init(segment: .start, index: 0))
        let light = try XCTUnwrap(live.layer?.contents as AnyObject?)
        quick.select(dark: true)
        XCTAssertTrue((live.layer?.contents as AnyObject?) === light)
        live.select(dark: true)
        XCTAssertFalse((live.layer?.contents as AnyObject?) === light)
        live.refresh(working, reduceMotion: true)
        XCTAssertNil(second)
        XCTAssertNil(live.link)
        XCTAssertTrue(live.showsWorkingMark)
        XCTAssertEqual(live.motion.frame, .still)
        XCTAssertNotNil(first)
        XCTAssertNotNil(quick.link)
        XCTAssertFalse(quick.showsWorkingMark)
        first?.drain()
        quick.present(at: 0.08) { idle }
        XCTAssertEqual(quick.motion.frame, .init(segment: .start, index: 2))
        live.refresh(idle, reduceMotion: false)
        XCTAssertFalse(live.showsWorkingMark)
        XCTAssertNil(live.link)
    }

    @MainActor
    func testMissingDarkExitKeepsCharacterStillAndMarkWithoutStartingReaders() throws {
        _ = NSApplication.shared
        let folder = try fixture("tofu", omitting: "return-dark.mp4")
        let source = BreeSource(folder: folder, character: .tofu, mode: .group)
        XCTAssertFalse(source.hasClips)
        XCTAssertThrowsError(try source.playback().take(.init(segment: .start, index: 0)))
        let view = PlaybackView(character: .tofu, dark: false, folder: folder)
        defer { view.reset() }
        view.select(dark: false)
        let light = try XCTUnwrap(view.layer?.contents as AnyObject?)
        for _ in 0..<2 {
            view.refresh(sample(1, working: true), reduceMotion: false) { source in
                XCTFail("A missing clip should not start playback")
                return source.playback()
            }
            XCTAssertNil(view.link)
            XCTAssertFalse(view.motion.needsTick)
            XCTAssertTrue(view.showsWorkingMark)
            XCTAssertTrue((view.layer?.contents as AnyObject?) === light)
        }
        view.select(dark: true)
        XCTAssertNotNil(view.layer?.contents)
        XCTAssertFalse((view.layer?.contents as AnyObject?) === light)
        view.refresh(.inactive, reduceMotion: false)
        XCTAssertFalse(view.showsWorkingMark)
        XCTAssertNil(view.link)
    }
}
