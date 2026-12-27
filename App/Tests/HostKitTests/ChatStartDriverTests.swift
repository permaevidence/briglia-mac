import XCTest
@testable import HostKit
import StarterCore

final class ChatStartDriverTests: LabCase {
    func testFreshDiscoveryOverridesCachedChatOnDowngradeAndUpgrade() {
        lab.temper(["version": "0.2.88"])
        lab.adopt()
        XCTAssertEqual(lab.tick().stored?.version, "0.2.88")
        lab.temper(["version": "0.2.87"])
        XCTAssertEqual(lab.ask(.start).refusalDetail, "channel")
        XCTAssertNil(lab.launch)
        XCTAssertEqual(lab.intent, .absent)
        lab.temper(["version": "0.2.88"])
        XCTAssertEqual(lab.ask(.start).code, "recorded")
        let running = lab.until("started with Mac chat alone") { $0.view == "running" && $0.pending == nil }
        XCTAssertEqual(running.owner?.version, "0.2.88")
        XCTAssertTrue(running.ownerIsOwnChild)
    }

    func testMoveUsesInstalledVersionInsteadOfTerminalVersion() throws {
        lab.temper(["version": "0.2.87"])
        lab.adopt()
        try lab.startOutside()
        let terminal = lab.until("old terminal") { $0.view == "another_owner" }
        let instance = try XCTUnwrap(terminal.owner?.instanceID)
        XCTAssertEqual(lab.ask(.beginMove(instance: instance, whenIdle: false)).refusalDetail, "channel")
        lab.temper(["version": "0.2.88"])
        XCTAssertEqual(lab.ask(.beginMove(instance: instance, whenIdle: false)).code, "recorded")
        let moved = lab.until("moved to the installed CLI", 20) { $0.view == "running" && $0.pending == nil }
        XCTAssertTrue(moved.ownerIsOwnChild)
        XCTAssertEqual(moved.owner?.version, "0.2.88")
    }
}
