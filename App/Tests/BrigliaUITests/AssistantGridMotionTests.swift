import XCTest
@testable import BrigliaUI

final class AssistantGridMotionTests: XCTestCase {
    private typealias Grid = AssistantGridSnapshot
    private typealias State = Grid.State
    private typealias Level = Grid.ExtraLevel

    private func sample(_ level: Level, at time: Double = 10) -> BreeObservation {
        State(extra: level, observedAt: time, now: time).observation
    }

    private func clock() -> BreeMotion {
        BreeMotion(counts: .init(start: 2, typing: 3, returning: 2))
    }

    private func grid(_ states: [State]) throws -> Grid {
        let rows = states.enumerated().map { index, state in
            let id = AssistantTarget(installationID: "desktop", profileID: index == 0 ? "default" : "p\(index)",
                                     generation: "g\(index)")
            return Grid.Row(id: id, name: id.profileID, character: AssistantCharacter.allCases[index],
                            provider: "", state: state, canChooseProvider: false, canOpenSettings: false, canRetry: true)
        }
        return try XCTUnwrap(Grid(computer: "Desktop", rows: rows, canCreate: false, canManagePhones: false))
    }

    func testGridMotionInvalidAndUnknownSamplesStayUnavailable() {
        let invalid: [(Double?, Double)] = [
            (nil, 10), (-1, 0), (-1, -1), (.nan, 10), (.infinity, 10), (-Double.infinity, 10),
            (10, .nan), (10, .infinity), (10, -Double.infinity), (10, 9.99), (10, 25.01)
        ]
        for level in [Level.working, .free, .off] {
            for (time, now) in invalid {
                let state = State(extra: level, observedAt: time, now: now)
                XCTAssertEqual(state, .unavailable)
                XCTAssertEqual(state.current(at: 10), .unavailable)
                XCTAssertNil(state.observedAt)
                XCTAssertEqual(sample(level).shown(observedAt: time, now: now), .unavailable)
            }
        }
        XCTAssertEqual(State(extra: .unknown, observedAt: 10, now: 10), .unavailable)
        XCTAssertNil(Level(rawValue: "running"))
    }

    func testGridMotionOriginalDeadlineAndLocalizedLabels() {
        let cases: [(Level, String, String)] = [
            (.working, "Working", "Al lavoro"), (.free, "Ready", "Pronto"), (.off, "Off", "Spento")
        ]
        for (level, english, italian) in cases {
            let state = State(extra: level, observedAt: 10, now: 12)
            let current = state.current(at: 25)
            XCTAssertEqual(current.observedAt, 10)
            XCTAssertEqual(current.label(L(.en)), english)
            XCTAssertEqual(current.label(L(.it)), italian)
            XCTAssertEqual(current.displaysOff, level == .off)
            XCTAssertEqual(current.ready, level == .free)
            XCTAssertEqual(current.observation.working, level == .working)
            let expired = current.current(at: 25.0001)
            XCTAssertEqual(expired, .unavailable)
            XCTAssertFalse(expired.displaysOff)
            XCTAssertNil(expired.observedAt)
            XCTAssertEqual(expired.label(L(.it)), "Non raggiungibile")
        }
    }

    func testGridMotionSummaryAndOffAuthority() throws {
        let main = BreeActivity(instance: "main", image: 1, started: 4, working: true)
        let mixed = try grid([.activity(main, observedAt: 10), .extra(.working, observedAt: 11),
                              .extra(.free, observedAt: 12), .extra(.free, observedAt: 12.5),
                              .extra(.unknown, observedAt: 12), .extra(.off, observedAt: 12)])
        XCTAssertEqual(mixed.summary(at: 12.5, L(.it)), "2 al lavoro")
        XCTAssertEqual(mixed.summary(at: 25.5, L(.en)), "1 working")
        XCTAssertEqual(mixed.summary(at: 26.5, L(.it)), "2 pronti")
        XCTAssertEqual(mixed.summary(at: 27.25, L(.en)), "1 ready")
        XCTAssertEqual(mixed.summary(at: 28, L(.en)), "None ready")
        XCTAssertEqual(mixed.rows.count, 6)

        let sampled = try grid([.off, .extra(.off, observedAt: 10)])
        let target = sampled.rows[1].id
        XCTAssertEqual(sampled.summary(at: 10, L(.en)), "None ready")
        XCTAssertNotEqual(sampled.rows[1].state.current(at: 10), .off)
        XCTAssertFalse(sampled.allows(.retry(target)))
        XCTAssertFalse(sampled.allows(.provider(target)))
        XCTAssertFalse(sampled.allows(.settings(target)))
        XCTAssertEqual(try grid([.off, .off]).summary(at: 10, L(.en)), "All off")
        XCTAssertTrue(try grid([.off, .failed]).allows(.retry(target)))
    }

    func testGridMotionFirstWorkingLoopsOncePerSegmentAndFreeWindsDown() {
        var motion = clock()
        for level in [Level.free, .unknown, .free, .off, .free] {
            motion.observe(sample(level))
            XCTAssertFalse(motion.needsTick)
        }
        motion.observe(sample(.working))
        XCTAssertTrue(motion.needsTick)
        for segment in [BreeMotion.Segment.start, .typing, .typing] {
            for index in 0..<(segment == .start ? 2 : 3) {
                motion.observe(sample(.working, at: 11))
                XCTAssertEqual(motion.advance(), .init(segment: segment, index: index))
                XCTAssertEqual(motion.pendingStarts, 0)
                XCTAssertEqual(motion.rate, 1)
            }
        }
        motion.observe(sample(.free, at: 12))
        XCTAssertEqual(motion.advance().segment, .return)
        XCTAssertGreaterThan(motion.rate, 1)
        motion.observe(sample(.free, at: 13))
        XCTAssertEqual(motion.advance().segment, .return)
        XCTAssertEqual(motion.advance(), .still)
        XCTAssertFalse(motion.needsTick)
    }

    func testGridMotionExpiryAtStillIntroTypingAndReturnBoundaries() {
        let state = State(extra: .working, observedAt: 10, now: 10)
        let live = state.observation
        let expired = { live.shown(observedAt: state.observedAt, now: 25.001) }
        var waiting = clock()
        waiting.observe(live)
        XCTAssertEqual(waiting.advance(recheck: expired), .still)
        XCTAssertFalse(waiting.needsTick)
        waiting.observe(live)
        waiting.observe(sample(.free))
        XCTAssertFalse(waiting.needsTick)

        for enterLoop in [false, true] {
            var motion = clock()
            motion.observe(live)
            XCTAssertEqual(motion.advance().segment, .start)
            XCTAssertEqual(motion.advance().segment, .start)
            if enterLoop {
                let first = motion.advance { live.shown(observedAt: state.observedAt, now: 25) }
                XCTAssertEqual(first.segment, .typing)
                motion.advance()
                motion.advance()
            }
            XCTAssertEqual(motion.advance(recheck: expired).segment, .return)
            XCTAssertGreaterThan(motion.rate, 1)
            let renewed = sample(.working, at: 13)
            motion.observe(renewed)
            motion.observe(renewed)
            XCTAssertEqual(motion.advance().segment, .return)
            let end = motion.advance { renewed.shown(observedAt: 13, now: 29) }
            XCTAssertEqual(end, .still)
            XCTAssertFalse(motion.needsTick)
        }
    }

    func testGridMotionReturnUsesOnlyLatestLevel() {
        for level in [Level.working, .free, .off, .unknown] {
            var motion = clock()
            motion.observe(sample(.working))
            motion.advance()
            motion.observe(sample(.off))
            XCTAssertEqual(motion.advance().segment, .start)
            XCTAssertEqual(motion.advance().segment, .return)
            for next in [Level.working, .free, .working, .working, level] {
                motion.observe(sample(next))
                XCTAssertEqual(motion.pendingStarts, 0)
            }
            XCTAssertEqual(motion.advance().segment, .return)
            XCTAssertEqual(motion.advance().segment, level == .working ? .start : .still)
            XCTAssertEqual(motion.rate, 1)
        }
    }

    func testGridMotionFailedPlaybackWaitsForConfirmedTransition() {
        for transition in [Level.free, .off] {
            var motion = clock()
            motion.observe(sample(.working))
            if transition == .off {
                motion.advance()
                motion.observe(.unavailable)
            }
            motion.playbackFailed()
            XCTAssertEqual(motion.frame, .still)
            motion.observe(.unavailable)
            motion.resetPlayback()
            motion.observe(sample(.working), reduceMotion: true)
            for time in [11.0, 12, 13] {
                let live = sample(.working, at: time)
                motion.observe(live)
                XCTAssertTrue(live.working)
                XCTAssertFalse(motion.needsTick)
            }
            motion.observe(sample(transition, at: 14))
            XCTAssertFalse(motion.needsTick)
            motion.observe(sample(.working, at: 15))
            XCTAssertEqual(motion.advance(), .init(segment: .start, index: 0))
        }
    }

    func testGridMotionIndependentClocksAndReducedMotion() {
        var a = clock()
        var b = clock()
        let live = sample(.working)
        a.observe(live)
        b.observe(live)
        XCTAssertEqual(a.advance(at: 10)?.segment, .start)
        XCTAssertEqual(b.advance(at: 10.02)?.segment, .start)
        XCTAssertEqual(a.advance(at: 10.05)?.index, 1)
        XCTAssertNil(b.advance(at: 10.05))
        b.observe(live, reduceMotion: true)
        XCTAssertTrue(live.working)
        XCTAssertEqual(b.frame, .still)
        XCTAssertFalse(b.needsTick)
        XCTAssertEqual(a.advance(at: 10.1)?.segment, .typing)
        b.observe(sample(.free))
        XCTAssertFalse(b.needsTick)
        b.observe(live)
        XCTAssertEqual(b.advance().segment, .start)
        b.playbackFailed()
        XCTAssertEqual(a.advance(at: 10.15)?.index, 1)
        XCTAssertFalse(b.needsTick)
    }

    func testGridMotionMainStillCatchesUpBeforeLiveTurn() {
        var motion = clock()
        let idle = BreeActivity(instance: "main", image: 1, started: 3, working: false)
        let live = BreeActivity(instance: "main", image: 1, started: 6, working: true)
        motion.observe(idle)
        motion.observe(.unavailable)
        motion.observe(live)
        motion.observe(live)
        XCTAssertEqual(motion.pendingStarts, 2)
        XCTAssertEqual((0..<4).map { _ in motion.advance().segment }, [.start, .start, .return, .return])
        XCTAssertEqual((0..<3).map { _ in motion.advance().segment }, [.start, .start, .typing])
        XCTAssertEqual(motion.pendingStarts, 0)
        XCTAssertEqual(motion.rate, 1)
    }
}
