import XCTest
@testable import BrigliaUI
import HostKit

final class BreeMotionTests: XCTestCase {
    typealias Segment = BreeMotion.Segment
    private var plan = BreeMotion()

    private func sample(_ started: Int, working: Bool = false, image: Int = 1, instance: String = "cli") -> BreeActivity {
        BreeActivity(instance: instance, image: image, started: started, working: working)
    }

    private func expect(_ segment: Segment, _ range: Range<Int>? = nil, file: StaticString = #filePath, line: UInt = #line) {
        for index in range ?? (0..<segment.count) {
            XCTAssertEqual(plan.advance(), .init(segment: segment, index: index), file: file, line: line)
        }
    }

    private func expectWindDown(_ segment: Segment, from first: Int, line: UInt = #line) {
        var previousRate = 1.0
        var steps = 0
        for part in [segment, .return] {
            for index in (part == segment ? first : 0)..<part.count {
                XCTAssertEqual(plan.advance(), .init(segment: part, index: index), line: line)
                steps += 1
                if steps < BreeMotion.rampFrames {
                    XCTAssertGreaterThan(plan.rate, previousRate, line: line)
                    XCTAssertLessThan(plan.rate, 2, line: line)
                } else {
                    XCTAssertEqual(plan.rate, 2, line: line)
                }
                previousRate = plan.rate
            }
        }
        expect(.still, line: line)
        XCTAssertFalse(plan.needsTick, line: line)
        XCTAssertEqual(plan.rate, 1, line: line)
    }

    func testQuickReplySpeedsUpRemainingIntroAndReturn() {
        plan.observe(sample(1, working: true))
        expect(.start, 0..<12)
        XCTAssertEqual(plan.rate, 1)
        plan.observe(sample(1))
        expectWindDown(.start, from: 12)
    }

    func testWindDownInSecondTypingLoopContinuesAcrossReturnBoundary() {
        for first in [32, 86] {
            plan.observe(sample(1, working: true))
            expect(.start)
            expect(.typing)
            expect(.typing, 0..<first)
            XCTAssertEqual(plan.rate, 1)
            plan.observe(sample(1))
            expectWindDown(.typing, from: first)
        }
    }

    func testMissedTurnSpeedsUpEntireIntroAndReturn() {
        plan.observe(sample(7))
        plan.observe(sample(8))
        expectWindDown(.start, from: 0)
    }

    func testSeveralMissedTurnsShareOneQuickCycleEvenAcrossAMissingPoll() {
        for missing in [false, true] {
            plan = BreeMotion()
            plan.observe(sample(10))
            if missing { plan.observe(nil) }
            plan.observe(sample(12))
            plan.observe(sample(12))
            expectWindDown(.start, from: 0)
        }
    }

    func testInterveningQuickRepliesFinishBeforeTheObservedWorkingTurn() {
        for started in [12, 15] {
            plan = BreeMotion()
            plan.observe(sample(10))
            plan.observe(sample(started, working: true))
            expect(.start)
            XCTAssertEqual(plan.rate, 2)
            plan.observe(sample(started, working: true))
            expect(.return)
            expect(.start)
            XCTAssertEqual(plan.rate, 1)
            expect(.typing)
            plan.observe(sample(started))
            expect(.return)
            expect(.still)
            XCTAssertFalse(plan.needsTick)
        }
    }

    func testWorkingRestartDuringReturnDoesNotConsumeAnAlreadyQueuedQuickReply() {
        plan.observe(sample(10))
        plan.observe(sample(11))
        expect(.start)
        expect(.return, 0..<20)
        plan.observe(sample(12))
        plan.observe(sample(13, working: true))
        plan.observe(sample(13, working: true))
        expect(.return, 20..<96)
        expect(.start)
        expect(.return)
        XCTAssertEqual(plan.rate, 2)
        expect(.start, 0..<12)
        XCTAssertEqual(plan.rate, 1)
        plan.observe(sample(13))
        expectWindDown(.start, from: 12)
    }

    func testRestartKeepsReturnFastThenStartsAtNormalSpeed() {
        plan.observe(sample(1, working: true))
        expect(.start, 0..<12)
        plan.observe(sample(1))
        expect(.start, 12..<96)
        expect(.return, 0..<40)
        XCTAssertEqual(plan.rate, 2)
        plan.observe(sample(2, working: true))
        for index in 40..<96 {
            XCTAssertEqual(plan.advance(), .init(segment: .return, index: index))
            XCTAssertEqual(plan.rate, 2)
        }
        for index in 0..<96 {
            XCTAssertEqual(plan.advance(), .init(segment: .start, index: index))
            XCTAssertEqual(plan.rate, 1)
        }
        expect(.typing)
        XCTAssertEqual(plan.rate, 1)
    }

    func testDisplayClockPresentsEveryFastFrameOnceInOrder() {
        let expected = [Segment.start, .return].flatMap { part in
            (0..<part.count).map { BreeMotion.Frame(segment: part, index: $0) }
        }
        for hz in [48, 60, 120] {
            plan = BreeMotion()
            plan.observe(sample(0))
            plan.observe(sample(1))
            var shown: [BreeMotion.Frame] = []
            var end: Double?
            for tick in 0..<(5 * hz) {
                let time = Double(tick) / Double(hz)
                if tick % hz == 0 { plan.observe(sample(1)) }
                guard let frame = plan.advance(at: time) else { continue }
                if frame == .still { end = time; break }
                shown.append(frame)
            }
            XCTAssertEqual(shown, expected)
            // 192 frames at 48 fps plus about 38 ms for the ramp.
            XCTAssertEqual(end ?? 0, 4.038, accuracy: 1 / Double(hz))
        }
    }

    func testDelayedDisplayTickNeverSkipsOrBurstsToCatchUp() {
        plan.observe(sample(0))
        plan.observe(sample(1))
        XCTAssertEqual(plan.advance(at: 0), BreeMotion.Frame(segment: .start, index: 0))
        XCTAssertEqual(plan.advance(at: 1), BreeMotion.Frame(segment: .start, index: 1))
        XCTAssertNil(plan.advance(at: 1.001))
        XCTAssertEqual(plan.advance(at: 1.04), BreeMotion.Frame(segment: .start, index: 2))
    }

    func testIdleAndUnknownNeverStartEvenWithATask() {
        for owner in [nil, OwnerStatus.decode(["instance_id": "a", "image": 1, "pid": 42, "start_time": 10,
                                              "owner": ["kind": "host"], "task": ["active": true], "activity": "bad"])] {
            plan.observe(BreeActivity(owner))
            expect(.still)
        }
        for _ in 0..<50 {
            plan.observe(sample(7))
            expect(.still)
            XCTAssertFalse(plan.needsTick)
        }
        plan.observe(nil)
        expect(.still)
    }

    func testMissingPollKeepsCounterAndRestartButCannotSustainTyping() {
        plan.observe(sample(10))
        plan.observe(nil)
        plan.observe(sample(11))
        expect(.start)
        expect(.return, 0..<20)
        plan.observe(sample(12, working: true))
        plan.observe(nil)
        expect(.return, 20..<96)
        expect(.start)
        expect(.return)
        expect(.still)
        plan.observe(nil)
        plan.observe(sample(25, image: 2))
        expect(.still)
    }

    func testMissingPollDuringWorkFinishesSegmentWithoutLooping() {
        plan.observe(sample(1, working: true))
        expect(.start, 0..<50)
        plan.observe(nil)
        expect(.start, 50..<96)
        expect(.return)
        expect(.still)
    }

    func testFreshEvidenceForTheSameTurnAfterAMissingPollResumesOnlyOnce() {
        plan.observe(sample(1, working: true))
        expect(.start)
        plan.observe(nil)
        expect(.return, 0..<20)
        plan.observe(sample(1, working: true))
        plan.observe(sample(1, working: true))
        expect(.return, 20..<96)
        expect(.start)
        expect(.typing)
        plan.observe(sample(1))
        expect(.return)
        expect(.still)
    }

    func testStopInThirdLoopFinishesThatLoopAndReturns() {
        plan.observe(sample(1, working: true))
        expect(.start)
        expect(.typing)
        expect(.typing)
        expect(.typing, 0..<44)
        plan.observe(sample(1))
        expect(.typing, 44..<88)
        expect(.return)
        expect(.still)
        XCTAssertFalse(plan.needsTick)
    }

    func testStopDuringIntroSkipsTypingAndRestartWaitsForReturn() {
        plan.observe(sample(1, working: true))
        expect(.start, 0..<9)
        plan.observe(sample(1))
        expect(.start, 9..<96)
        expect(.return, 0..<90)
        plan.observe(sample(2, working: true))
        expect(.return, 90..<96)
        expect(.start)
        expect(.typing)
        plan.observe(nil)
        expect(.return)
        expect(.still)
    }

    func testCounterJumpSkipsTypingEvenAcrossRepeatedIdlePolls() {
        plan.observe(sample(10))
        plan.observe(sample(11))
        for index in 0..<96 {
            plan.observe(sample(11))
            expect(.start, index..<(index + 1))
        }
        expect(.return)
        expect(.still)
        expect(.still)
    }

    func testLatestObservationAtTheIntroBoundaryDecidesWhetherToType() {
        plan.observe(sample(3))
        plan.observe(sample(4))
        expect(.start)
        plan.observe(sample(5, working: true))
        expect(.typing)
        plan.observe(sample(5))
        expect(.return, 0..<72)
        plan.observe(sample(6))
        expect(.return, 72..<96)
        expect(.start)
        plan.observe(sample(7))
        expect(.return)
        expect(.start)
        expect(.return)
        expect(.still)
    }

    func testDistinctQuickRepliesDuringIntroAndTypingWaitForTheOutro() {
        for duringTyping in [false, true] {
            plan = BreeMotion()
            plan.observe(sample(10))
            plan.observe(sample(11, working: duringTyping))
            if duringTyping { expect(.start) }
            let segment: Segment = duringTyping ? .typing : .start
            expect(segment, 0..<40)
            plan.observe(sample(11))
            plan.observe(sample(12))
            plan.observe(sample(12))
            expect(segment, 40..<segment.count)
            expect(.return)
            expect(.start)
            expect(.return)
            expect(.still)
        }
    }

    func testBaselineIsPerInstanceAndImage() {
        plan.observe(sample(1))
        plan.observe(sample(5, image: 2))
        expect(.still)
        plan.observe(sample(10, image: 2, instance: "new"))
        expect(.still)
        plan.observe(sample(0, image: 3, instance: "new"))
        expect(.still)
        plan.observe(sample(1, image: 3, instance: "new"))
        expect(.start)
    }

    func testReduceMotionImmediatelyDropsPlaybackAndDoesNotReplayMissedTurns() {
        plan.observe(sample(1, working: true))
        expect(.start, 0..<41)
        plan.observe(sample(1, working: true), reduceMotion: true)
        XCTAssertEqual(plan.frame, .still)
        XCTAssertFalse(plan.needsTick)
        plan.observe(sample(3), reduceMotion: true)
        expect(.still)
        plan.observe(sample(4))
        expect(.still)
        plan.observe(sample(5, working: true))
        expect(.start)
    }

    func testRandomObservationsCanOnlyChangeSegmentsAtBoundaries() {
        var seed: UInt64 = 0xBEE
        var started = 0, image = 0
        var working = false
        for _ in 0..<50_000 {
            seed = seed &* 6364136223846793005 &+ 1
            switch seed >> 58 {
            case 0: image += 1; started = 0; working = false
            case 1: working = false
            case 2: if !working { working = true; started += 1 }
            case 3: if !working { started += 1 }
            default: break
            }
            let previous = plan.frame
            let previousRate = plan.rate
            let observation: BreeActivity? = seed >> 58 == 4 ? nil : sample(started, working: working, image: image)
            plan.observe(observation)
            let next = plan.advance()
            // Work queued behind a quick reply belongs to a later 01.
            let currentWork = observation?.working == true && plan.pendingStarts == 0
            if next == .still || (next.segment != .return && currentWork) {
                XCTAssertEqual(plan.rate, 1)
            } else {
                XCTAssertGreaterThanOrEqual(plan.rate, previousRate)
                XCTAssertLessThanOrEqual(plan.rate, 2)
            }
            if previous.index + 1 < previous.segment.count {
                XCTAssertEqual(next, .init(segment: previous.segment, index: previous.index + 1))
            } else {
                XCTAssertEqual(next.index, 0)
                switch previous.segment {
                case .still, .return: XCTAssertTrue(next.segment == .still || next.segment == .start)
                case .start, .typing: XCTAssertEqual(next.segment, currentWork ? .typing : .return)
                }
            }
        }
    }
}
