import HostKit

/// One sample from the window's existing snapshot. Never use taskActive, which covers different work.
struct BreeActivity: Equatable {
    let instance: String
    let image: Int
    let started: Int
    let working: Bool

    init(instance: String, image: Int, started: Int, working: Bool) {
        self.instance = instance
        self.image = image
        self.started = started
        self.working = working
    }

    init?(_ owner: OwnerStatus?) {
        guard let owner, owner.mode == "full", !owner.instanceID.isEmpty,
              let image = owner.image, let activity = owner.activity else { return nil }
        self.init(instance: owner.instanceID, image: image, started: activity.turnsStarted, working: activity.state == .working)
    }
}

enum BreeObservation: Equatable {
    case unavailable
    case inactive
    case activity(BreeActivity)
}

/// Observations can change the pace mid-segment. Only a boundary can change
/// the segment during normal playback. Reduce Motion and unrecoverable
/// decoding errors fall back to the still immediately.
struct BreeMotion {
    static let fps = 24
    static let windDownRate = 2.0
    static let rampFrames = 6

    enum Segment: String {
        case still, start, typing, `return`

        var count: Int {
            switch self {
            case .still: return 1
            case .start, .return: return 96
            case .typing: return 88
            }
        }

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

    private(set) var frame = Frame.still
    private var last: BreeActivity?
    private var working = false
    private var failedTurn = false
    // Only the newest turn can still be working. Earlier starts must each
    // finish 01 → 03 before that turn can take over the clock and loop.
    private(set) var pendingStarts = 0
    private var playingWork: Bool { working && pendingStarts == 0 }
    private var frameStart: Double?
    private var rampStep = 0
    var rate: Double { 1 + (Self.windDownRate - 1) * Double(rampStep) / Double(Self.rampFrames) }
    var needsTick: Bool { frame != .still || pendingStarts > 0 }

    mutating func observe(_ sample: BreeActivity?, reduceMotion: Bool = false) {
        observe(sample.map(BreeObservation.activity) ?? .unavailable, reduceMotion: reduceMotion)
    }

    mutating func observe(_ observation: BreeObservation, reduceMotion: Bool = false) {
        guard !reduceMotion else { self = Self(); return }
        guard case .activity(let sample) = observation else {
            // A missing poll ends work evidence only. Off or setup also
            // cancels unstarted cycles, never a committed frame.
            working = false
            if observation == .inactive {
                last = nil
                pendingStarts = 0
            }
            return
        }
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

    /// Keep the counter baseline so a cached working poll cannot reopen
    /// broken readers. A later turn can try again with a fresh frame source.
    mutating func playbackFailed() {
        let baseline = last
        self = Self()
        last = baseline
        failedTurn = true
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
        if frame.index + 1 < frame.segment.count {
            frame = Frame(segment: frame.segment, index: frame.index + 1)
        } else {
            // A display link can reach a boundary even when no new snapshot
            // arrived. Recheck the age of the same observation at decision time.
            if let recheck { observe(recheck()) }
            let next: Segment
            switch frame.segment {
            case .still, .return:
                next = pendingStarts > 0 ? .start : .still
                if next == .start { pendingStarts -= 1 }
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
