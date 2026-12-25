import Foundation
import XCTest
import StarterCore
@testable import HostKit

final class RunnerWireTests: XCTestCase {
    let main = "00000000-0000-0000-0000-000000000001"
    let extra = "00000000-0000-0000-0000-000000000002"
    let code = String(repeating: "a", count: 40)
    let id = String(repeating: "b", count: 32)
    let runner = String(repeating: "c", count: 32)
    let worker = String(repeating: "d", count: 32)
    let secret = String(repeating: "e", count: 32)

    func request(_ action: RunnerAction, desired: Desired = .running) -> RunnerRequest {
        let context = RunnerContext(adoption: Adoption(executable: "/fake/bin/standin", dataRoot: "/fake/data"),
                                    mainGeneration: main, intent: Intent(desired: desired, counter: 9, writer: "starter",
                                                                         requestID: nil, at: 1), cdhash: code)
        return RunnerRequest(context: context, action: action, id: id, owner: secret)
    }

    var row: [String: Any] {
        ["profile": "work", "generation": extra, "enabled": true, "state": "running", "instance": worker]
    }

    var active: [String: Any] {
        ["v": 1, "request_id": id, "counter": 9, "ok": true, "main_generation": main, "responder_cdhash": code,
         "state": "running", "instance": runner, "children": [row]]
    }

    func testOldDiscoveryAndOwnerKeepTheirFieldsAndFreshInstallHasNoGeneration() throws {
        func discovery(_ facts: [String: Any]) throws -> Discovered {
            let input: [String: Any] = ["host_api": 1, "ok": true, "assistants": facts]
            return try XCTUnwrap(Discovered.decode(JSONSerialization.data(withJSONObject: input)))
        }
        let legacy: [String: Any] = ["registry": true, "supervisor": false]
        XCTAssertNil(try discovery(legacy).runner)
        XCTAssertEqual(try discovery(legacy).supervisor, false)
        var owner: [String: Any] = ["owner": ["kind": "host"], "pid": 42, "start_time": 30,
                                    "instance_id": runner, "assistants": legacy]
        XCTAssertEqual(OwnerStatus.decode(owner)?.registry, true)
        XCTAssertNil(OwnerStatus.decode(owner)?.runner)
        let fresh = try discovery(["registry": false, "supervisor": false, "runner_api": 1, "has_extras": false])
        XCTAssertEqual(fresh.runner?.hasExtras, false)
        XCTAssertNil(fresh.runner?.mainGeneration)
        var facts: [String: Any] = ["registry": true, "supervisor": "not_known", "runner_api": 1, "main_generation": main]
        XCTAssertNil(try discovery(facts).supervisor)
        XCTAssertNil(try discovery(facts).runner?.hasExtras)
        facts["has_extras"] = true
        owner["assistants"] = facts
        owner["intent_counter"] = 9
        XCTAssertEqual(OwnerStatus.decode(owner)?.runner, try discovery(facts).runner)
        XCTAssertEqual(OwnerStatus.decode(owner)?.runner?.mainGeneration, main)
        XCTAssertEqual(OwnerStatus.decode(owner)?.intentCounter, 9)
        owner["intent_counter"] = true
        XCTAssertNil(OwnerStatus.decode(owner)?.intentCounter)
        for (key, bad) in [("runner_api", true), ("runner_api", 2), ("has_extras", 0),
                           ("main_generation", "bad"), ("registry", false)] as [(String, Any)] {
            var broken = facts
            broken[key] = bad
            XCTAssertNil(try discovery(broken).runner)
        }
        let duplicate = #"{"ok":true,"host_api":1,"assistants":{"registry":false,"runner_api":1,"runner_\u0061pi":1,"has_extras":false}}"#
        XCTAssertNil(Discovered.decode(Data(duplicate.utf8))?.runner)
    }

    func testOnlyAGoodAnswerToThisRequestNamesAnotherList() throws {
        let poll = request(.status(instance: runner))
        func names(_ change: [String: Any?]) throws -> Bool {
            var answer = active
            for (key, value) in change { answer[key] = value }
            return poll.namesAnotherList(try JSONSerialization.data(withJSONObject: answer))
        }
        XCTAssertFalse(try names([:]))
        XCTAssertTrue(try names(["main_generation": extra]))
        let unclear: [[String: Any?]] = [["main_generation": "bad"], ["main_generation": nil], ["main_generation": extra, "ok": false],
                                         ["main_generation": extra, "request_id": worker], ["main_generation": extra, "v": 2],
                                         ["main_generation": extra, "responder_cdhash": String(repeating: "f", count: 40)]]
        for change in unclear { XCTAssertFalse(try names(change), "\(change)") }
        XCTAssertFalse(poll.namesAnotherList(Data("{".utf8)))
    }

    func testStrictMatchingAndDuplicateKeysIncludingEscapes() throws {
        let poll = request(.status(instance: runner))
        func parse(_ o: [String: Any]) throws -> RunnerReply {
            poll.decode(try JSONSerialization.data(withJSONObject: o), exit: 0, supervisor: true, hasExtras: true)
        }
        let child = RunnerRow(profile: "work", generation: extra, enabled: true, state: .running, instance: worker)
        XCTAssertEqual(try parse(active), .running(instance: runner, children: [child]))
        for key in active.keys {
            var invalid = active
            invalid[key] = nil
            XCTAssertEqual(try parse(invalid), .uncertain, key)
        }
        let bad: [(String, Any)] = [
            ("v", true), ("counter", false), ("counter", 10), ("ok", 1), ("request_id", worker),
            ("main_generation", extra), ("instance", worker), ("instance", secret), ("instance", runner.uppercased()),
            ("children", [row, row]), ("children", []), ("responder_cdhash", String(repeating: "0", count: 40)),
            ("state", "unrecognized"), ("code", "busy")
        ]
        for (key, value) in bad {
            var invalid = active
            invalid[key] = value
            XCTAssertEqual(try parse(invalid), .uncertain, key)
        }
        let badChild: [(String, Any)] = [
            ("profile", "default"), ("profile", "all"), ("profile", "../work"), ("profile", String(repeating: "a", count: 25)),
            ("generation", main), ("generation", ""), ("enabled", 1), ("state", "stopped"),
            ("instance", NSNull()), ("instance", runner), ("instance", secret)
        ]
        for (key, value) in badChild {
            var invalid = row
            invalid[key] = value
            var envelope = active
            envelope["children"] = [invalid]
            XCTAssertEqual(try parse(envelope), .uncertain, key)
        }
        for key in row.keys {
            var invalid = row
            invalid[key] = nil
            var envelope = active
            envelope["children"] = [invalid]
            XCTAssertEqual(try parse(envelope), .uncertain, key)
        }
        let data = try JSONSerialization.data(withJSONObject: active)
        let text = String(decoding: data, as: UTF8.self)
        for hostile in [
            text.replacingOccurrences(of: #""counter":"#, with: #""counter":9,"c\u006funter":"#),
            text.replacingOccurrences(of: #""enabled":"#, with: #""enabled":true,"enabled":"#),
            text.replacingOccurrences(of: #""counter":9"#, with: #""counter":9e0"#),
            String(text.dropLast()) + ",}", text + text, "{"
        ] {
            XCTAssertEqual(poll.decode(Data(hostile.utf8), exit: 0, supervisor: true, hasExtras: true), .uncertain)
        }
        for exit: Int32 in [64, 75] {
            XCTAssertEqual(poll.decode(data, exit: exit, supervisor: true, hasExtras: true), .uncertain)
        }
        XCTAssertEqual(poll.decode(data, exit: 0, supervisor: false, hasExtras: true), .uncertain)
        XCTAssertEqual(poll.decode(data, exit: 0, supervisor: true, hasExtras: true, primary: runner), .uncertain)
        XCTAssertEqual(poll.decode(data, exit: 0, supervisor: true, hasExtras: true, primary: worker), .uncertain)
    }

    func testAnswerOfANewerRunnerKeepsWhatIsKnown() throws {
        let poll = request(.status(instance: runner))
        var resting = row
        resting["profile"] = "home"
        resting["generation"] = "00000000-0000-0000-0000-000000000003"
        resting["state"] = "resting"
        resting["instance"] = secret + "?"
        var known = row
        known["since"] = ["at": 5]
        var answer = active
        answer["children"] = [known, resting]
        answer["mood"] = ["calm"]
        XCTAssertEqual(poll.decode(try JSONSerialization.data(withJSONObject: answer), exit: 0, supervisor: true, hasExtras: true),
                       .running(instance: runner, children: [
                           RunnerRow(profile: "work", generation: extra, enabled: true, state: .running, instance: worker),
                           RunnerRow(profile: "home", generation: "00000000-0000-0000-0000-000000000003", enabled: true,
                                     state: .unknown, instance: nil)
                       ]))
        // A state that is not known never says that the assistants are down.
        answer["state"] = "absent"
        answer["instance"] = nil
        answer["children"] = [resting]
        XCTAssertFalse(request(.status(), desired: .stopped).decode(
            try JSONSerialization.data(withJSONObject: answer), exit: 0, supervisor: false, hasExtras: true).confirmedDown)
        let refusal: [String: Any] = ["ok": false, "code": "stale", "v": 1, "request_id": id, "responder_cdhash": code,
                                      "retry_after": 5]
        XCTAssertEqual(poll.decode(try JSONSerialization.data(withJSONObject: refusal), exit: 0, supervisor: true, hasExtras: true),
                       .refused(.stale))
    }

    func testShutdownRequiresExactVacancyAndCorroboration() throws {
        let poll = request(.status(), desired: .stopped)
        let stop = request(.stop(instance: runner), desired: .stopped)
        var reply = active
        reply["instance"] = nil
        reply["state"] = "absent"
        func decode(_ request: RunnerRequest, _ supervisor: Bool?, _ extras: Bool?) throws -> RunnerReply {
            request.decode(try JSONSerialization.data(withJSONObject: reply), exit: 0, supervisor: supervisor, hasExtras: extras)
        }
        XCTAssertFalse(try decode(poll, false, true).confirmedDown)
        var down = row
        down["instance"] = nil
        down["state"] = "stopped"
        reply["children"] = [down]
        XCTAssertTrue(try decode(poll, false, true).confirmedDown)
        XCTAssertFalse(try decode(poll, true, true).confirmedDown)
        XCTAssertFalse(try decode(poll, nil, true).confirmedDown)
        XCTAssertFalse(try decode(poll, false, nil).confirmedDown)
        XCTAssertFalse(try decode(stop, false, true).confirmedDown)
        reply["state"] = "stopped"
        XCTAssertTrue(try decode(stop, false, true).confirmedDown)
        reply["children"] = []
        XCTAssertFalse(try decode(stop, false, true).confirmedDown)
        reply["state"] = "unknown"
        XCTAssertEqual(try decode(poll, false, false), .unknown([]))
        XCTAssertFalse(try decode(stop, false, false).confirmedDown)
        reply["state"] = "foreign"
        XCTAssertEqual(try decode(poll, true, true), .foreign)
        reply["instance"] = runner
        XCTAssertEqual(try decode(poll, true, true), .uncertain)
    }

    func testTheRunnerFromTerminalIsNotAStrangers() throws {
        let facts: [String: Any] = ["registry": true, "supervisor": true, "runner_api": 1, "main_generation": main,
                                    "has_extras": true, "own_runner": true]
        func read(_ facts: [String: Any]) throws -> (OwnerStatus, Discovered) {
            let discovery: [String: Any] = ["host_api": 1, "ok": true, "assistants": facts]
            return (try XCTUnwrap(OwnerStatus.decode(["owner": ["kind": "terminal_chat"], "pid": 42, "start_time": 30,
                                                      "instance_id": runner, "assistants": facts])),
                    try XCTUnwrap(Discovered.decode(JSONSerialization.data(withJSONObject: discovery))))
        }
        // Whatever `supervisor` says beside it.
        for value in [true, false, "not_known"] as [Any] {
            var beside = facts
            beside["supervisor"] = value
            let own = try read(beside)
            XCTAssertEqual(own.0.supervisor, false)
            XCTAssertEqual(own.0.terminalRunner, true)
            XCTAssertEqual(own.1.supervisor, false)
        }
        // An older Briglia doesn't say so. Then the runner stays somebody else's.
        for value in [nil, false, "yes", 1] as [Any?] {
            var other = facts
            other["own_runner"] = value
            let seen = try read(other)
            XCTAssertEqual(seen.0.supervisor, true)
            XCTAssertNil(seen.0.terminalRunner)
            XCTAssertEqual(seen.1.supervisor, true)
        }

        var reply = active
        reply["instance"] = nil
        reply["children"] = [Any]()
        func decode(_ action: RunnerAction, _ state: String, _ desired: Desired = .running) throws -> RunnerReply {
            reply["state"] = state
            return request(action, desired: desired).decode(try JSONSerialization.data(withJSONObject: reply), exit: 0,
                                                            supervisor: false, hasExtras: true)
        }
        XCTAssertEqual(try decode(.status(), "independent"), .terminal(leaving: false))
        XCTAssertEqual(try decode(.start, "independent"), .terminal(leaving: false))
        XCTAssertEqual(try decode(.drain, "leaving", .stopped), .terminal(leaving: true))
        XCTAssertFalse(try decode(.drain, "leaving", .stopped).confirmedDown)
        XCTAssertEqual(try decode(.stop(instance: runner), "leaving", .stopped), .uncertain)
        reply["children"] = [row]
        XCTAssertEqual(try decode(.status(), "independent"), .uncertain)
        // One that is open in a Terminal of its own does not hold up the others.
        var open = row
        open["instance"] = nil
        open["state"] = "elsewhere"
        reply["children"] = [open]
        XCTAssertTrue(try decode(.status(), "absent", .stopped).confirmedDown)
    }

    func testOnlyBoundRetryAndMatchingRefusal() throws {
        let retry = request(.retry(instance: runner, profile: "work", generation: extra))
        let encoded = try XCTUnwrap(retry.input())
        XCTAssertEqual(JSONValue.object(encoded)?["generation"] as? String, extra)
        XCTAssertNil(request(.retry(instance: runner, profile: "shared", generation: extra)).input())
        XCTAssertNil(request(.retry(instance: runner, profile: "work", generation: main)).input())
        XCTAssertNil(request(.start, desired: .stopped).input())
        XCTAssertNil(request(.drain).input())
        XCTAssertNil(request(.stop(instance: secret), desired: .stopped).input())
        let other = request(.retry(instance: runner, profile: "other", generation: extra))
        XCTAssertEqual(other.decode(try JSONSerialization.data(withJSONObject: active), exit: 0,
                                    supervisor: true, hasExtras: true), .uncertain)
        var refusal: [String: Any] = ["ok": false, "code": "stale", "v": 1, "request_id": id, "responder_cdhash": code]
        func parse() throws -> RunnerReply {
            retry.decode(try JSONSerialization.data(withJSONObject: refusal), exit: 0, supervisor: true, hasExtras: true)
        }
        XCTAssertEqual(try parse(), .refused(.stale))
        refusal["request_id"] = nil
        XCTAssertEqual(try parse(), .uncertain)
        refusal["request_id"] = id
        refusal["code"] = "unrecognized"
        XCTAssertEqual(try parse(), .uncertain)
    }
}
