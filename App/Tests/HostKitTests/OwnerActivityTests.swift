import XCTest
import HostKit

final class OwnerActivityTests: XCTestCase {
    let host: [String: Any] = ["instance_id": "a", "pid": 42, "start_time": 10, "image": 3, "owner": ["kind": "host"]]
    let working: [String: Any] = ["state": "working", "since": 100, "turns_started": 4, "turns_finished": 3]

    func testActivitySurvivesTheSnapshotCodec() throws {
        for busy in [true, false] {
            var reply = host
            var activity = working
            if !busy { activity["state"] = "idle"; activity["turns_finished"] = 4 }
            reply["activity"] = activity
            let bytes = try JSONSerialization.data(withJSONObject: reply)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let owner = try XCTUnwrap(OwnerStatus.decode(json))
            XCTAssertEqual(owner.image, 3)
            XCTAssertEqual(owner.activity?.state, busy ? .working : .idle)
            XCTAssertEqual(owner.activity?.since, 100)
            XCTAssertEqual(owner.activity?.turnsStarted, 4)
            XCTAssertEqual(owner.activity?.turnsFinished, busy ? 3 : 4)
            XCTAssertFalse(owner.taskActive)
            let data = try JSONEncoder().encode(owner)
            XCTAssertEqual(try JSONDecoder().decode(OwnerStatus.self, from: data), owner)
        }
    }

    func testMissingOrInvalidActivityDoesNotLoseTheOwner() throws {
        var reply = host
        var bad: [Any?] = [nil, NSNull(), "working", ["state": "working"]]
        for (field, value) in [("state", "idle"), ("state", "busy"), ("since", true), ("since", -1),
                               ("turns_started", "4"), ("turns_started", 4.5), ("turns_finished", 5),
                               ("turns_finished", 2), ("turns_finished", -1)] as [(String, Any)] {
            var activity = working
            activity[field] = value
            bad.append(activity)
        }
        for block in bad {
            reply["activity"] = block
            let owner = try XCTUnwrap(OwnerStatus.decode(reply))
            XCTAssertNil(owner.activity)
            XCTAssertEqual(owner.instanceID, "a")
        }
    }
}
