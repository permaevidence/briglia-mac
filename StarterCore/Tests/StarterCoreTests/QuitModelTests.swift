import XCTest
@testable import StarterCore

/// §4.3: the latest-attempt rule, and the intent a hosted CLI writes.
final class QuitModelTests: XCTestCase {
    func request(_ attempt: String, _ seq: Int, stop: Bool = true, _ condition: StopCondition = .idle, instance: String = "i1") -> QuitRequest {
        QuitRequest(attempt: attempt, seq: seq, instanceID: instance, stop: stop, condition: condition)
    }

    func testBusyStopWritesNothing() {
        var cli = QuitModel(instanceID: "i1", hosted: true, intent: intent(.running, 7))
        cli.taskActive = true
        XCTAssertEqual(cli.quit(request("a", 1), now: 0), .busy)
        XCTAssertEqual(cli.intent, intent(.running, 7))
        XCTAssertFalse(cli.closing)
    }

    func testSameAttemptAgainReturnsItsOneDecision() {
        var cli = QuitModel(instanceID: "i1", hosted: true, intent: intent(.running, 7))
        cli.taskActive = true
        XCTAssertEqual(cli.quit(request("a", 1), now: 0), .busy)
        cli.taskActive = false
        XCTAssertEqual(cli.quit(request("a", 1), now: 1), .busy, "the same attempt never decides twice")
        XCTAssertEqual(cli.quit(request("b", 2), now: 2), .accepted, "a new attempt after the refusal is decided afresh")
        XCTAssertEqual(cli.quit(request("a", 1), now: 3), .superseded)
    }

    func testAcceptedStopIsANewGenerationAlsoOverStopped() {
        var cli = QuitModel(instanceID: "i1", hosted: true, intent: intent(.stopped, 7))
        XCTAssertEqual(cli.quit(request("a", 1, .confirmed), now: 0), .accepted)
        XCTAssertEqual(cli.intent.value?.counter, 8)
        XCTAssertEqual(cli.intent.value?.requestID, "a")
        XCTAssertEqual(cli.quit(request("a", 1, .confirmed), now: 1), .accepted)
        XCTAssertEqual(cli.intent.value?.counter, 8, "a repeat of the same stop writes nothing")
    }

    func testIntentWriteFailure() {
        var cli = QuitModel(instanceID: "i1", hosted: true, intent: intent(.running, 7))
        cli.intentWritable = false
        XCTAssertEqual(cli.quit(request("a", 1), now: 0), .intentWriteFailed)
        XCTAssertFalse(cli.closing)
        var durable = QuitModel(instanceID: "i1", hosted: true, intent: intent(.stopped, 8, by: "op"))
        durable.intentWritable = false
        // Also over an existing `stopped`: an accepted stop is always a new generation, so a refusal.
        XCTAssertEqual(durable.quit(request("b", 2, .confirmed), now: 0), .intentWriteFailed)
        XCTAssertFalse(durable.closing)
        XCTAssertEqual(durable.intent, intent(.stopped, 8, by: "op"), "the counter a promotion would compare against is unchanged, and nothing was accepted")
        // The same request asking again after its write: nothing to write, accepted.
        var repeated = QuitModel(instanceID: "i1", hosted: true, intent: intent(.stopped, 8, by: "b", writer: "cli"))
        repeated.intentWritable = false
        XCTAssertEqual(repeated.quit(request("b", 2, .confirmed), now: 0), .accepted)
    }

    func testStaleClosingAndHandover() {
        var cli = QuitModel(instanceID: "i1", hosted: false)
        XCTAssertEqual(cli.quit(request("a", 1, instance: "other"), now: 0), .stale)
        cli.taskActive = true
        XCTAssertEqual(cli.quit(request("b", 2, stop: false), now: 0), .busy)
        cli.taskActive = false
        XCTAssertEqual(cli.quit(request("c", 3, stop: false), now: 0), .accepted)
        XCTAssertEqual(cli.intent, .absent, "a Briglia in Terminal writes no intent")
        XCTAssertEqual(cli.quit(request("d", 4), now: 0), .closing)
        XCTAssertFalse(cli.reexec(), "no re-exec after an accepted quit")
    }

    func testCancel() {
        var cli = QuitModel(instanceID: "i1", hosted: false)
        XCTAssertEqual(cli.cancel(attempt: "a", seq: 5), .cancelled)
        XCTAssertEqual(cli.quit(request("a", 5), now: 0), .cancelled, "the late original is refused")
        XCTAssertEqual(cli.quit(request("b", 6), now: 0), .accepted)
        XCTAssertEqual(cli.cancel(attempt: "b", seq: 6), .accepted)
        XCTAssertEqual(cli.cancel(attempt: "a", seq: 5), .superseded, "an old cancel cannot replace a newer decision")
        XCTAssertTrue(cli.closing)
    }

    func testReexecForgetsUndecidedAttempts() {
        var cli = QuitModel(instanceID: "i1", hosted: true, intent: intent(.running, 7))
        cli.taskActive = true
        XCTAssertEqual(cli.quit(request("a", 1), now: 0), .busy)
        XCTAssertTrue(cli.reexec())
        cli.taskActive = false
        XCTAssertEqual(cli.quit(request("a", 1), now: 1), .accepted, "the same attempt is decided afresh by the new image")
    }
}
