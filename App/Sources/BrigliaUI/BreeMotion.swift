import HostKit

/// Only these wire values can select bundled resources. Neither a display
/// name nor a character identifies the assistant that owns the clock.
public enum AssistantCharacter: String, CaseIterable, Sendable {
    case bree, ginger, tofu, domino, rigatoni, hugo, mango, verdi
    /// One that only a newer CLI knows. It has no pictures here and is never offered or sent.
    case unknown

    public static let allCases: [Self] = [.bree, .ginger, .tofu, .domino, .rigatoni, .hugo, .mango, .verdi]

    static func named(_ word: String?) -> Self { word.flatMap(Self.init(rawValue:)) ?? .unknown }

    var counts: BreeMotion.Counts {
        switch self {
        case .bree, .ginger, .tofu, .domino, .rigatoni, .hugo, .mango, .verdi, .unknown:
            return .init(start: 96, typing: 88, returning: 96)
        }
    }

    func resource(_ segment: BreeMotion.Segment, dark: Bool) -> String {
        let suffix = dark ? "-dark" : ""
        let ext = segment == .still ? "png" : "mp4"
        return "\(rawValue)-\(segment.rawValue)\(suffix).\(ext)"
    }

    /// The head alone, without a background.
    var head: String { self == .bree || self == .unknown ? "mascot-head" : rawValue + "-head" }
}

/// One sample from the window's existing snapshot. Never use taskActive, which covers different work.
public struct BreeActivity: Equatable, Sendable {
    let instance: String
    let image: Int
    let started: Int
    let working: Bool

    public init(instance: String, image: Int, started: Int, working: Bool) {
        self.instance = instance
        self.image = image
        self.started = started
        self.working = working
    }

    public init?(_ owner: OwnerStatus?) {
        guard let owner, owner.mode == "full", !owner.instanceID.isEmpty,
              let image = owner.image, let activity = owner.activity else { return nil }
        self.init(instance: owner.instanceID, image: image, started: activity.turnsStarted, working: activity.state == .working)
    }
}

enum BreeObservation: Equatable {
    case unavailable
    case inactive
    case activity(BreeActivity)
    case extra(working: Bool)

    var working: Bool {
        switch self {
        case .activity(let sample): return sample.working
        case .extra(let working): return working
        case .unavailable, .inactive: return false
        }
    }

    static let maxAge = 2.5
    /// What is shown stays this long while the app only waits for the next answer: a look at everything can take ten
    /// seconds while assistants are created. Nothing is sent on it.
    static let shownAge = 15.0

    static func isShown(observedAt: Double?, now: Double) -> Bool {
        guard let observedAt else { return false }
        return (0...shownAge).contains(now - observedAt)
    }

    /// The moment by which to judge what is shown: while an answer is still shown, it counts as when it came.
    static func shownAt(_ observedAt: Double?, now: Double) -> Double {
        observedAt.flatMap { isShown(observedAt: $0, now: now) ? $0 : nil } ?? now
    }

    /// Something about to be sent waits here for a fresh reading. Nil from the
    /// form means that it is no longer allowed. False: nothing may be sent.
    @MainActor static func awaitFresh(now: @Sendable () -> Double, reading: @MainActor () -> Double?) async -> Bool {
        for _ in 0..<80 {
            guard !Task.isCancelled, let time = reading() else { return false }
            if isFresh(observedAt: time, now: now()) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Use the original monotonic read time even when a snapshot is
    /// republished or the display reaches a boundary between polls.
    static func isFresh(observedAt: Double?, now: Double) -> Bool {
        guard let observedAt else { return false }
        return (0...maxAge).contains(now - observedAt)
    }

    func shown(observedAt: Double?, now: Double) -> Self {
        if case .extra = self {
            // Free and off also need evidence, including at a clip boundary.
            guard let observedAt, observedAt.isFinite, observedAt >= 0, now.isFinite else { return .unavailable }
        } else if !working {
            return self
        }
        guard Self.isShown(observedAt: observedAt, now: now) else { return .unavailable }
        return self
    }
}

/// Observations can change the pace mid-segment. Only a boundary can change
/// the segment during normal playback. Reduce Motion and unrecoverable
/// decoding errors fall back to the still immediately.
struct BreeMotion {
    static let fps = 24
    static let windDownRate = 2.0
    static let rampFrames = 6

    struct Counts {
        let start: Int
        let typing: Int
        let returning: Int

        subscript(segment: Segment) -> Int {
            switch segment {
            case .still: return 1
            case .start: return start
            case .typing: return typing
            case .return: return returning
            }
        }
    }

    enum Segment: String {
        case still, start, typing, `return`

        // The original single-character preview uses Bree's addresses.
        var count: Int { AssistantCharacter.bree.counts[self] }

        var successors: [Segment] {
            switch self {
            case .still, .return: return [.start]
            case .start, .typing: return [.typing, .return]
            }
        }
    }

    struct Frame: Equatable {
        let segment: Segment
        let index: Int
        static let still = Frame(segment: .still, index: 0)
    }

    private let counts: Counts
    private(set) var frame = Frame.still
    private var last: BreeActivity?
    private var working = false
    private var failedTurn = false
    // Extras have no turns to enqueue. Loss of evidence winds down playback,
    // but cannot establish a new task after a decoder failure.
    private enum ExtraPlayback { case idle, working, interrupted, failed }
    private var extra = ExtraPlayback.idle
    // Only the newest turn can still be working. Earlier starts must each
    // finish 01 → 03 before that turn can take over the clock and loop.
    private(set) var pendingStarts = 0
    private var playingWork: Bool { extra == .working || (working && pendingStarts == 0) }
    private var frameStart: Double?
    private var rampStep = 0
    var rate: Double { 1 + (Self.windDownRate - 1) * Double(rampStep) / Double(Self.rampFrames) }
    var needsTick: Bool { frame != .still || pendingStarts > 0 || extra == .working }

    init(counts: Counts = AssistantCharacter.bree.counts) {
        self.counts = counts
    }

    mutating func observe(_ sample: BreeActivity?, reduceMotion: Bool = false) {
        observe(sample.map(BreeObservation.activity) ?? .unavailable, reduceMotion: reduceMotion)
    }

    mutating func observe(_ observation: BreeObservation, reduceMotion: Bool = false) {
        switch observation {
        case .extra, .inactive:
            // Neither level samples nor inactive tiles can carry a turn queue.
            last = nil
            pendingStarts = 0
            working = false
            if observation == .extra(working: true) {
                if extra != .failed { extra = .working }
            } else {
                extra = .idle
            }
        case .unavailable:
            // Missing evidence leaves the main assistant's queued turns intact.
            working = false
            if extra == .working { extra = .interrupted }
        case .activity(let sample):
            extra = .idle
            if !reduceMotion { observeTurn(sample) }
        }
        if reduceMotion { resetPlayback() }
    }

    private mutating func observeTurn(_ sample: BreeActivity) {
        working = sample.working
        defer { last = sample }
        if let last, last.instance == sample.instance, last.image == sample.image {
            let starts = sample.started - last.started
            // Work can be confirmed again after a missing poll sent us into
            // 03. Resume it once, unless already queued or unable to decode.
            if starts == 0 && (pendingStarts > 0 || failedTurn) { return }
            // All completed starts between this pair of observations share
            // one quick cycle. A live turn at the end is a separate start.
            if starts > (working ? 1 : 0) { pendingStarts += 1 }
        } else {
            pendingStarts = 0
        }
        failedTurn = false
        if working && (frame.segment == .still || frame.segment == .return || pendingStarts > 0) {
            pendingStarts += 1
        }
    }

    /// Visibility and Reduce Motion changes do not prove a new work interval.
    mutating func resetPlayback() {
        let failed = extra == .failed
        self = Self(counts: counts)
        if failed { extra = .failed }
    }

    /// Keep the counter baseline or the failed extra interval so a cached
    /// working poll cannot reopen broken readers.
    mutating func playbackFailed() {
        let baseline = last
        let failedExtra = extra != .idle
        self = Self(counts: counts)
        last = baseline
        failedTurn = true
        if failedExtra { extra = .failed }
    }

    /// Sample at a display or preview presentation time. Carry fractional time
    /// across refreshes, but after a stall show just the next frame and rebase.
    mutating func advance(at time: Double, recheck: (() -> BreeObservation)? = nil) -> Frame? {
        var start = time
        if let frameStart {
            let cadence = Double(Self.fps) * rate
            let elapsed = (time - frameStart) * cadence
            guard elapsed >= 1 - 0.000001 else { return nil }
            if elapsed < 2 { start = frameStart + 1 / cadence }
        }
        let next = advance(recheck: recheck)
        frameStart = next == .still ? nil : start
        return next
    }

    @discardableResult
    mutating func advance(recheck: (() -> BreeObservation)? = nil) -> Frame {
        if frame.index + 1 < counts[frame.segment] {
            frame = Frame(segment: frame.segment, index: frame.index + 1)
        } else {
            // A display link can reach a boundary even when no new snapshot
            // arrived. Recheck the age of the same observation at decision time.
            if let recheck { observe(recheck()) }
            let next: Segment
            switch frame.segment {
            case .still, .return:
                next = pendingStarts > 0 || extra == .working ? .start : .still
                if pendingStarts > 0 { pendingStarts -= 1 }
            case .start, .typing:
                next = playingWork ? .typing : .return
            }
            frame = Frame(segment: next, index: 0)
        }
        // A restart during 03 waits for its last fast frame. Only the new
        // working intro returns to 1×. Repeated idle polls never reset the ramp.
        if frame == .still || (playingWork && frame.segment != .return) {
            rampStep = 0
        } else {
            rampStep = min(Self.rampFrames, rampStep + 1)
        }
        return frame
    }
}
