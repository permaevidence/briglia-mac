import Accelerate
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

/// Each reader has one caller. Copy the small BGRA raster so neither the
/// display layer nor the lookahead holds on to the decoder's pixel pool.
final class BreeDecoder {
    enum Failure: Error { case unreadable, badFrame }
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private let tables: [[UInt8]]?
    private static let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

    static let side = 288
    /// The background of the light films is a shade or two off the window's paper, a faint square around the character.
    /// Nearly white values move by at most 3, so the edge becomes the paper itself and the character stays as it is.
    /// Up and down alike: macOS 15 decodes the films a shade lighter than macOS 27.
    /// In the order of the pixels: blue, green, red. The light stills are corrected the same way in their files.
    static let light: [[UInt8]] = [247, 250, 251].map { (paper: Int) in
        (0...255).map { (value: Int) -> UInt8 in
            if value > paper + 3 || value < paper - 19 { return UInt8(value) }
            return UInt8(value >= paper - 3 ? paper : value + (value - paper + 19) * 3 / 16)
        }
    }

    init(folder: URL, character: AssistantCharacter = .bree, segment: BreeMotion.Segment,
         dark: Bool = false, skipping: Int = 0) throws {
        guard folder.isFileURL, segment != .still, (0..<character.counts[segment]).contains(skipping)
        else { throw Failure.unreadable }
        let asset = AVURLAsset(url: folder.appendingPathComponent(character.resource(segment, dark: dark)))
        guard let track = asset.tracks(withMediaType: .video).first,
              track.naturalSize == CGSize(width: CGFloat(Self.side), height: CGFloat(Self.side))
        else { throw Failure.unreadable }
        tables = dark ? nil : Self.light
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.unreadable }
        reader.add(output)
        guard reader.startReading() else { throw Failure.unreadable }
        // Recovery only. Count samples from the beginning so even an inter-frame
        // restart lands exactly on the missing sample. Don't copy skipped rasters.
        for _ in 0..<skipping {
            guard output.copyNextSampleBuffer() != nil else { throw Failure.badFrame }
        }
    }

    deinit { reader.cancelReading() }

    func next(reusing cached: CGImage? = nil) throws -> CGImage? {
        guard let sample = output.copyNextSampleBuffer() else {
            guard reader.status == .completed else { throw Failure.unreadable }
            return nil
        }
        // Advance the new reader past sample zero even when its raster is
        // already cached, so the next tick gets sample one.
        if let cached { return cached }
        let rowBytes = Self.side * 4
        guard let pixel = CMSampleBufferGetImageBuffer(sample),
              CVPixelBufferGetWidth(pixel) == Self.side, CVPixelBufferGetHeight(pixel) == Self.side,
              CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetBytesPerRow(pixel) >= rowBytes,
              CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { throw Failure.badFrame }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        let height = CVPixelBufferGetHeight(pixel)
        // Decoder row alignment varies. Retain exactly 288 × 288 × 4 bytes.
        guard let bytes = CVPixelBufferGetBaseAddress(pixel),
              let data = CFDataCreateMutable(nil, rowBytes * height) else { throw Failure.badFrame }
        CFDataSetLength(data, rowBytes * height)
        var film = vImage_Buffer(data: bytes, height: vImagePixelCount(height), width: vImagePixelCount(Self.side),
                                 rowBytes: CVPixelBufferGetBytesPerRow(pixel))
        var copy = vImage_Buffer(data: CFDataGetMutableBytePtr(data), height: film.height, width: film.width, rowBytes: rowBytes)
        // Without a table a value is only copied.
        guard vImageTableLookUp_ARGB8888(&film, &copy, tables?[0], tables?[1], tables?[2], nil,
                                         vImage_Flags(kvImageDoNotTile)) == kvImageNoError,
              let provider = CGDataProvider(data: data) else { throw Failure.badFrame }
        let info = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        guard let image = CGImage(width: CVPixelBufferGetWidth(pixel), height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: rowBytes, space: Self.rgb, bitmapInfo: info, provider: provider,
                                  decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { throw Failure.badFrame }
        return image
    }
}

/// Immutable resources only. Each call to playback creates new cursors.
struct BreeSource {
    enum Mode { case single, group }
    fileprivate let folder: URL
    fileprivate let startFrame: CGImage?
    fileprivate let mode: Mode
    let character: AssistantCharacter
    let dark: Bool
    let still: CGImage?
    let hasClips: Bool

    init(folder: URL, character: AssistantCharacter = .bree, dark: Bool = false, mode: Mode = .single,
         fallback: () -> CGImage? = { nil },
         read: (BreeDecoder) throws -> CGImage? = { try $0.next() }) {
        self.folder = folder
        self.character = character
        self.dark = dark
        self.mode = mode
        hasClips = folder.isFileURL && [BreeMotion.Segment.start, .typing, .return].allSatisfy { segment in
            [false, true].allSatisfy { appearance in
                let url = folder.appendingPathComponent(character.resource(segment, dark: appearance))
                return FileManager.default.isReadableFile(atPath: url.path)
            }
        }

        func png() -> CGImage? {
            let url = folder.appendingPathComponent(character.resource(.still, dark: dark))
            guard url.isFileURL, let data = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(data, 0, nil) as? [String: Any],
                  properties[kCGImagePropertyPixelWidth as String] as? Int == BreeDecoder.side,
                  properties[kCGImagePropertyPixelHeight as String] as? Int == BreeDecoder.side else { return nil }
            return CGImageSourceCreateImageAtIndex(data, 0, nil)
        }
        // Avoid opening eight movie readers on the main thread at idle.
        // Single-window Bree keeps her exact first-video-frame still.
        if mode == .group, let image = png() {
            startFrame = nil
            still = image
        } else {
            startFrame = try? read(BreeDecoder(folder: folder, character: character, segment: .start, dark: dark))
            still = startFrame ?? fallback() ?? png()
        }
    }

    func playback() -> BreeFrames {
        BreeFrames(source: self)
    }
}

/// Single consumer. Each segment iteration has its own cursor, including
/// typing → typing. Both appearances travel together through lookahead
/// and both possible exits. At most 4 + 2 + 2 pairs are buffered.
final class BreeFrames {
    typealias Segment = BreeMotion.Segment
    typealias Read = (BreeDecoder, BreeMotion.Frame, Bool, CGImage?) throws -> CGImage?
    static let retryDelays = [0.01, 0.02, 0.04, 0.08, 0.16]

    struct Pair {
        let frame: BreeMotion.Frame
        let light: CGImage
        let dark: CGImage

        func image(dark: Bool) -> CGImage { dark ? self.dark : light }
    }

    // Share scheduling capacity only. Each player owns its requests, retries,
    // readers and buffers, even if another tile uses the very same artwork.
    private static let workers = (0..<4).map {
        DispatchQueue(label: "Character.decode.\($0)", qos: .userInitiated, autoreleaseFrequency: .workItem)
    }
    private let queue: DispatchQueue
    private let source: BreeSource
    private let read: Read
    private let lookahead = 4
    private let candidateDepth = 2
    private var current: Stream?
    private var ready: [Segment: Stream] = [:]
    private var index = 0

    init(source: BreeSource, read: @escaping Read = { decoder, _, _, cached in try decoder.next(reusing: cached) }) {
        self.source = source
        self.read = read
        let slot = AssistantCharacter.allCases.firstIndex(of: source.character) ?? 0
        let target = source.mode == .group ? Self.workers[slot % Self.workers.count] : nil
        queue = DispatchQueue(label: "Character.frames.\(source.character.rawValue)", qos: .userInitiated,
                              autoreleaseFrequency: .workItem, target: target)
        if source.hasClips { prepare(.start) }
    }

    private func prepare(_ segment: Segment) {
        let stream = Stream(queue: queue, source: source, segment: segment, read: read)
        ready[segment] = stream
        enqueue(min(candidateDepth, source.character.counts[segment]), stream: stream)
    }

    private func enqueue(_ count: Int, stream: Stream) {
        for _ in 0..<count {
            queue.async { [weak stream] in stream?.read() }
        }
    }

    /// The offscreen renderer and tests can run faster than real time.
    /// Only those callers wait for work already requested.
    func drain() { queue.sync {} }

    func prefetched(_ segment: Segment) -> Bool { ready[segment]?.hasImage == true }

    /// nil holds the last good image. Only the selected stream can end
    /// playback, and only after all of its good pairs have been displayed.
    func take(_ frame: BreeMotion.Frame) throws -> Pair? {
        guard source.hasClips else { throw BreeDecoder.Failure.unreadable }
        let segment = frame.segment
        let count = source.character.counts[segment]
        let image: Pair
        if frame.index == 0 {
            guard let next = ready[segment], let first = try next.pop() else { return nil }
            image = first
            current = next
            ready.removeAll()
            index = 1
            enqueue(min(count, lookahead + 1) - min(count, candidateDepth), stream: next)
        } else {
            guard let current, current.segment == segment, frame.index == index,
                  let next = try current.pop() else { return nil }
            image = next
            index += 1
            if index + lookahead <= count { enqueue(1, stream: current) }
        }
        // In a group, queue the exits behind the last read of this segment.
        // The current pair of readers can retire before either exit opens.
        let lead = source.mode == .group ? lookahead : BreeMotion.fps
        if index == max(1, count - lead) {
            for next in segment.successors { prepare(next) }
        }
        return image
    }

    private final class Stream {
        private let queue: DispatchQueue
        private let source: BreeSource
        let segment: Segment
        private let next: Read
        private let lock = NSLock()
        private var images: [Pair] = []
        private var failed = false

        // Worker only. The next missing pair follows every successful read,
        // including frames still waiting for the display link.
        private var readers: (light: BreeDecoder, dark: BreeDecoder)?
        private var decoded = 0
        private var pending = 0
        private var retries = 0

        init(queue: DispatchQueue, source: BreeSource, segment: Segment, read: @escaping Read) {
            self.queue = queue
            self.source = source
            self.segment = segment
            self.next = read
        }

        // Releasing an unused candidate can tear down a reader. Keep that
        // work off the display link, too.
        deinit {
            if let readers { queue.async { [readers] in withExtendedLifetime(readers) {} } }
        }

        var hasImage: Bool { lock.withLock { !images.isEmpty } }

        func read() {
            pending += 1
            if retries == 0 { fill() }
        }

        private func fill() {
            while pending > 0 {
                do {
                    if readers == nil {
                        readers = try (BreeDecoder(folder: source.folder, character: source.character,
                                                   segment: segment, skipping: decoded),
                                       BreeDecoder(folder: source.folder, character: source.character,
                                                   segment: segment, dark: true, skipping: decoded))
                    }
                    let frame = BreeMotion.Frame(segment: segment, index: decoded)
                    let cached = segment == .start && decoded == 0 ? source.startFrame : nil
                    guard let readers,
                          let light = try next(readers.light, frame, false, source.dark ? nil : cached),
                          let dark = try next(readers.dark, frame, true, source.dark ? cached : nil)
                    else { throw BreeDecoder.Failure.badFrame }
                    lock.withLock { images.append(Pair(frame: frame, light: light, dark: dark)) }
                    decoded += 1
                    pending -= 1
                    retries = 0
                    if decoded == source.character.counts[segment] { self.readers = nil }
                } catch {
                    // Either reader may already have consumed this sample.
                    // Keep the FIFO intact and retry the pair off the display link.
                    readers = nil
                    guard retries < BreeFrames.retryDelays.count else {
                        lock.withLock { failed = true }
                        return
                    }
                    let delay = BreeFrames.retryDelays[retries]
                    retries += 1
                    queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.fill() }
                    return
                }
            }
        }

        func pop() throws -> Pair? {
            try lock.withLock {
                if !images.isEmpty { return images.removeFirst() }
                if failed { throw BreeDecoder.Failure.unreadable }
                return nil
            }
        }
    }
}
