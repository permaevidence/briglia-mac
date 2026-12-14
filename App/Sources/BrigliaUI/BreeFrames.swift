import AVFoundation
import CoreGraphics
import Foundation

/// Each reader has one caller. Copy the small BGRA raster so neither the
/// display layer nor the lookahead holds on to the decoder's pixel pool.
final class BreeDecoder {
    enum Failure: Error { case unreadable, badFrame }
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private static let rgb = CGColorSpace(name: CGColorSpace.sRGB)!

    init(folder: URL, segment: BreeMotion.Segment, dark: Bool = false, skipping: Int = 0) throws {
        let suffix = dark ? "-dark" : ""
        let asset = AVURLAsset(url: folder.appendingPathComponent("bree-\(segment.rawValue)\(suffix).mp4"))
        guard let track = asset.tracks(withMediaType: .video).first else { throw Failure.unreadable }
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
        guard let pixel = CMSampleBufferGetImageBuffer(sample),
              CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { throw Failure.badFrame }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(pixel)
        let height = CVPixelBufferGetHeight(pixel)
        guard let bytes = CVPixelBufferGetBaseAddress(pixel),
              let data = CFDataCreate(nil, bytes.assumingMemoryBound(to: UInt8.self), stride * height),
              let provider = CGDataProvider(data: data) else { throw Failure.badFrame }
        let info = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        guard let image = CGImage(width: CVPixelBufferGetWidth(pixel), height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: stride, space: Self.rgb, bitmapInfo: info, provider: provider,
                                  decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { throw Failure.badFrame }
        return image
    }
}

/// Idle holds just the first raster. Release its reader immediately and
/// create the lookahead buffers only when a turn actually starts.
struct BreeSource {
    fileprivate let folder: URL
    fileprivate let startFrame: CGImage?
    let dark: Bool
    let still: CGImage?

    init(folder: URL, dark: Bool = false, fallback: () -> CGImage? = { nil },
         read: (BreeDecoder) throws -> CGImage? = { try $0.next() }) {
        self.folder = folder
        self.dark = dark
        startFrame = try? read(BreeDecoder(folder: folder, segment: .start, dark: dark))
        still = startFrame ?? fallback()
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

    private let queue = DispatchQueue(label: "Bree.frames", qos: .userInitiated, autoreleaseFrequency: .workItem)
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
        prepare(.start)
    }

    private func prepare(_ segment: Segment) {
        let stream = Stream(queue: queue, source: source, segment: segment, read: read)
        ready[segment] = stream
        enqueue(candidateDepth, stream: stream)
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
        let segment = frame.segment
        if frame.index == 0 {
            guard let next = ready[segment], let image = try next.pop() else { return nil }
            current = next
            ready.removeAll()
            index = 1
            enqueue(lookahead - (candidateDepth - 1), stream: next)
            return image
        }
        guard let current, current.segment == segment, frame.index == index, let image = try current.pop() else { return nil }
        index += 1
        if index + lookahead <= segment.count { enqueue(1, stream: current) }
        if index == segment.count - BreeMotion.fps {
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
                        readers = try (BreeDecoder(folder: source.folder, segment: segment, skipping: decoded),
                                       BreeDecoder(folder: source.folder, segment: segment, dark: true, skipping: decoded))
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
                    if decoded == segment.count { self.readers = nil }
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
