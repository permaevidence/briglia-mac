import Foundation
import XCTest
@testable import BrigliaUI

final class AssistantPickerSnapshotTests: XCTestCase {
    private typealias Picker = AssistantPickerSnapshot
    private typealias Binding = Picker.Binding
    private let computer = String(repeating: "ab", count: 32)
    private let assistant = String(repeating: "cd", count: 32)
    private let other = String(repeating: "ef", count: 32)
    private let flash = "deepseek/deepseek-v4.1-flash-1214"
    private let chat = #"{"id":"chatgpt","label":"ChatGPT","model":"gpt-5.2","effort":"xhigh","models":[{"id":"gpt-5.2","label":"GPT 5.2","efforts":["low","medium","high","xhigh"],"default_effort":"medium"}]}"#

    private func binding(_ installation: String = "office/01", id: String = "work", generation: String = "Work.2",
                         mainKey: String? = nil, key: String? = nil) -> Binding {
        let target = AssistantTarget(installationID: installation, profileID: id, generation: generation)
        return Binding(target: target, computerKey: mainKey ?? computer, assistantKey: key ?? assistant)
    }

    private func record(_ scope: Binding, active: String? = "chatgpt", status: String? = nil,
                        refreshed: Bool = false, providers: String? = nil) -> String {
        let old = "deepseek/deepseek-v4.1-flash-1017"
        let first = #"{"id":"\#(old)","label":"Flash 1017","efforts":["default","low"],"default_effort":"default","host":"remembered"}"#
        let next = #"{"id":"\#(flash)","label":"Flash 1214","efforts":["low","high"],"default_effort":"high","host":"\#(refreshed ? "together" : "default")","preset":"fireworks"}"#
        let router = #"{"id":"openrouter","label":"OpenRouter","model":"\#(refreshed ? flash : old)","effort":"\#(refreshed ? "high" : "low")","models":[\#(first),\#(next)]}"#
        let target = #"{"id":"\#(scope.target.profileID)","generation":"\#(scope.target.generation)","key":"\#(scope.assistantKey)"}"#
        let basis = String(repeating: refreshed ? "3" : (scope.target.profileID == "default" ? "1" : "2"), count: 64)
        let rows = providers ?? "\(chat),\(router)"
        var json = #"{"v":2,"computer":"\#(scope.computerKey)","target":\#(target),"basis":"\#(basis)","providers":[\#(rows)]"#
        if let active { json += #","active":"\#(active)""# }
        if let status {
            let request = #"{"provider":"openrouter","model":"\#(flash)","effort":"high","host":"together"}"#
            json += #","change":{"op_id":"pick_7","status":"\#(status)","selection":\#(request)}"#
        }
        return json + "}"
    }

    private func read(_ json: String, _ scope: Binding) -> Picker? {
        Picker(Data(json.utf8), captured: scope, current: scope)
    }

    func testAssistantPickerSnapshotPendingWorkRefreshLeavesMainUnchanged() throws {
        let main = binding(id: "default", generation: "Main.1", key: computer)
        let work = binding()
        let before = try XCTUnwrap(read(record(main), main))
        let waiting = try XCTUnwrap(read(record(work, status: "pending"), work))
        XCTAssertEqual(waiting.binding, work)
        XCTAssertEqual(waiting.current, .init(provider: "chatgpt", model: "gpt-5.2", effort: "xhigh", host: nil))
        XCTAssertEqual(waiting.change?.operationID, "pick_7")
        XCTAssertEqual(waiting.change?.status, .pending)
        XCTAssertEqual(waiting.pending, .init(provider: "openrouter", model: flash, effort: "high", host: .company("together")))
        XCTAssertNil(read(record(work, status: "pending"), main))
        XCTAssertNil(read(record(main), work))

        let refreshed = try XCTUnwrap(read(record(work, active: "openrouter", status: "applied", refreshed: true), work))
        XCTAssertNotEqual(refreshed.basis, waiting.basis)
        XCTAssertEqual(refreshed.change?.operationID, waiting.change?.operationID)
        XCTAssertEqual(refreshed.change?.status, .applied)
        XCTAssertNil(refreshed.pending)
        XCTAssertEqual(refreshed.current, waiting.pending)
        XCTAssertEqual(refreshed.active?.selectedModel.label, "Flash 1214")
        XCTAssertEqual(refreshed.active?.selectedModel.preset, "fireworks")
        let after = try XCTUnwrap(read(record(main), main))
        XCTAssertEqual(after.current, before.current)
        XCTAssertEqual(after.current, waiting.current)
        XCTAssertEqual(after.basis, before.basis)
        XCTAssertNil(after.change)
    }

    func testAssistantPickerSnapshotReceiptsNeverOverrideActiveOrInventPending() throws {
        let work = binding()
        for status in [Picker.Change.Status.applied, .failed, .stale] {
            let json = record(work, status: status.rawValue, providers: chat)
            let result = try XCTUnwrap(read(json, work))
            XCTAssertEqual(result.change?.status, status)
            XCTAssertEqual(result.change?.selection.model, flash)
            XCTAssertEqual(result.current?.provider, "chatgpt")
            XCTAssertNil(result.pending)
        }
        let missing = try XCTUnwrap(read(record(work, active: nil, status: "applied", providers: chat), work))
        XCTAssertNil(missing.active)
        XCTAssertNil(missing.current)
        XCTAssertNil(missing.pending)
        let empty = try XCTUnwrap(read(record(work, active: nil, providers: ""), work))
        XCTAssertTrue(empty.providers.isEmpty)
        XCTAssertNil(empty.current)
    }

    func testAssistantPickerSnapshotSameNameAcrossComputersAndRecreatedTarget() throws {
        let work = binding()
        let remote = binding("office/02", mainKey: other, key: computer)
        func row(_ scope: Binding) -> AssistantGridSnapshot.Row {
            .init(id: scope.target, name: "Work", character: .ginger, provider: "ChatGPT", state: .off,
                  canChooseProvider: true, canOpenSettings: false, canRetry: false)
        }
        XCTAssertEqual(row(work).name, row(remote).name)
        let json = record(work)
        XCTAssertEqual(try XCTUnwrap(read(record(remote), remote)).binding.target, row(remote).id)
        for changed in [remote, binding("office/02"), binding(id: "work-2"), binding(generation: "Work.3"),
                        binding(mainKey: other), binding(key: other)] {
            XCTAssertNil(Picker(Data(json.utf8), captured: work, current: changed))
            XCTAssertNil(Picker(Data(record(changed).utf8), captured: work, current: changed))
        }
        for foreign in [remote, binding(id: "work-2"), binding(generation: "work.2"),
                        binding(mainKey: other), binding(key: other)] {
            XCTAssertNil(read(json, foreign))
        }
        let composed = binding("caf\u{e9}")
        XCTAssertNil(Picker(Data(json.utf8), captured: composed, current: binding("cafe\u{301}")))
        for invalid in [binding(""), binding(id: "default"), binding(key: computer), binding(id: "shared"),
                        binding(id: "-work"), binding(generation: "two words"), binding(key: assistant.uppercased()),
                        binding(mainKey: "abcd")] {
            XCTAssertNil(read(record(invalid), invalid))
        }
    }

    func testAssistantPickerSnapshotEffortsAndInactiveHostPolicies() throws {
        let work = binding()
        let json = record(work)
        let result = try XCTUnwrap(read(json, work))
        XCTAssertEqual(result.providers.map(\.id), ["chatgpt", "openrouter"])
        XCTAssertEqual(result.active?.selectedModel.efforts, ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(result.active?.selectedModel.defaultEffort, "medium")
        let router = try XCTUnwrap(result.providers.last)
        XCTAssertEqual(router.selection.host, .remembered)
        XCTAssertEqual(router.models.last?.host, .preset)
        XCTAssertEqual(router.models.last?.preset, "fireworks")
        XCTAssertEqual(router.models.last?.efforts, ["low", "high"])
        XCTAssertEqual(router.models.last?.defaultEffort, "high")
        let automatic = json.replacingOccurrences(of: "remembered", with: "automatic")
        XCTAssertEqual(try XCTUnwrap(read(automatic, work)).providers.last?.selection.host, .automatic)
        let server = #"{"id":"server:Lab_1","label":"On my Mac","model":"Custom/K:7B","effort":"none","models":[{"id":"Custom/K:7B","label":"Custom","efforts":["none","minimal","max"],"default_effort":"max"}]}"#
        let custom = record(work, active: "server:Lab_1", providers: server)
        XCTAssertEqual(try XCTUnwrap(read(custom, work)).current?.effort, "none")
        XCTAssertNil(read(custom.replacingOccurrences(of: #""model":"Custom/K"#, with: #""model":"Custom/\u212A"#), work))
        let manual = record(work, status: "pending")
            .replacingOccurrences(of: #""model":"\#(flash)""#, with: #""model":"vendor/new""#)
        XCTAssertEqual(try XCTUnwrap(read(manual, work)).pending?.model, "vendor/new")
    }

    func testAssistantPickerSnapshotRejectsMalformedAndAmbiguousRecords() {
        let work = binding()
        let json = record(work, status: "pending")
        let edits: [(String, String)] = [
            (#""v":2"#, #""v":2.0"#), (#""v":2"#, #""v":2e0"#), (#""v":2"#, #""v":true"#),
            (#""v":2"#, #""v":"2""#), (#""v":2"#, #""v":1"#),
            (#""v":2"#, #""v":2,"\u0076":2"#), (#""key":"#, #""other":"#),
            (#""label":"ChatGPT""#, #""label":"ChatGPT","label":"ChatGPT""#),
            (#""label":"ChatGPT""#, #""label":" ChatGPT""#), ("Flash 1214", #"Flash\n1214"#),
            (#""low","medium""#, #"null,"medium""#),
            (#""host":"remembered""#, #""host":"remembered","\u0068ost":"automatic""#),
            (#""active":"chatgpt""#, #""active":null"#), (#""active":"chatgpt""#, #""active":"ChatGPT""#),
            ("pick_7", "bad id"), (#""host":"together""#, #""host":null"#),
            (#","host":"together""#, ""), (#""provider":"openrouter""#, #""provider":"openai""#),
            (#""model":"gpt-5.2""#, #""model":"GPT-5.2""#), ("gpt-5.2", "model?extra"),
            (#""effort":"xhigh""#, #""effort":"max""#), ("xhigh", "too high"), ("xhigh", "medium"),
            (#""default_effort":"medium""#, #""default_effort":"max""#),
            (#""host":"remembered""#, #""host":false"#), (#","host":"remembered""#, ""),
            (#""label":"GPT 5.2""#, #""label":"GPT 5.2","host":"automatic""#),
            (#","preset":"fireworks""#, ""), ("fireworks", "automatic"), ("fireworks", "Fireworks"),
            (#""preset":"fireworks""#, #""preset":null"#), ("remembered", "none"), ("remembered", "clear"),
            ("remembered", "off"), ("remembered", "auto"), ("remembered", "forget"),
            (String(repeating: "2", count: 64), "short"), ("ChatGPT", String(repeating: "é", count: 65)),
            ("Flash 1017", String(repeating: "a", count: 257)), ("gpt-5.2", String(repeating: "a", count: 301))
        ]
        for (index, edit) in edits.enumerated() {
            let changed = json.replacingOccurrences(of: edit.0, with: edit.1)
            XCTAssertTrue(changed != json, "Missing edit \(index)")
            XCTAssertNil(read(changed, work), "Accepted edit \(index)")
        }
        XCTAssertNil(read(record(work, providers: "\(chat),\(chat)"), work))
        XCTAssertNil(read(json.replacingOccurrences(of: flash, with: "deepseek/deepseek-v4.1-flash-1017"), work))
        XCTAssertNil(read(String(json.dropLast()) + ",}", work))
        XCTAssertNil(read(" " + json, work))
        XCTAssertNil(read(#"{"picker":\#(json)}"#, work))
        XCTAssertNil(Picker(Data([0xff, 0x00]), captured: work, current: work))
    }

    func testAssistantPickerSnapshotOfANewerCLI() throws {
        let work = binding()
        var json = record(work, status: "pending")
        let edits = [
            (#""v":2"#, #""v":2,"extra":[{"a":1}]"#), (#""target":{"#, #""target":{"name":"Work","#),
            (#""label":"ChatGPT""#, #""label":"ChatGPT","url":"other""#),
            (#""default_effort":"medium""#, #""default_effort":"medium","x":false"#),
            (#""change":{"#, #""change":{"message":"unexpected","#), (#""selection":{"#, #""selection":{"other":0,"#),
            ("xhigh", "extreme"), (#""id":"chatgpt""#, #""id":"claude""#), (#""active":"chatgpt""#, #""active":"claude""#)
        ]
        for (old, new) in edits {
            XCTAssertTrue(json.contains(old), old)
            json = json.replacingOccurrences(of: old, with: new)
        }
        let result = try XCTUnwrap(read(json, work))
        XCTAssertEqual(result.current?.provider, "claude")
        XCTAssertEqual(result.current?.effort, "extreme")
        XCTAssertEqual(L(.en).effort("extreme"), "extreme")
        XCTAssertEqual(result.pending?.provider, "openrouter")
        // A status this app does not know is neither waiting nor done.
        let other = try XCTUnwrap(read(json.replacingOccurrences(of: "pending", with: "waiting"), work))
        XCTAssertNil(other.change)
        XCTAssertEqual(other.current, result.current)
    }

    func testAssistantPickerSnapshotByteAndRowLimits() {
        let work = binding()
        func server(_ index: Int, models: Int, label: String = "M") -> String {
            let options = (0..<models).map { i in
                #"{"id":"m\#(i)","label":"\#(label)","efforts":["low"],"default_effort":"low"}"#
            }.joined(separator: ",")
            return #"{"id":"server:s\#(index)","label":"Server","model":"m0","effort":"low","models":[\#(options)]}"#
        }
        func rows(_ counts: [Int]) -> String {
            let list = counts.enumerated().map { server($0.offset, models: $0.element) }.joined(separator: ",")
            return record(work, active: nil, providers: list)
        }
        XCTAssertNotNil(read(rows([64, 64]), work))
        XCTAssertNil(read(rows([64, 64, 1]), work))
        XCTAssertNil(read(rows([65]), work))
        XCTAssertNotNil(read(rows(Array(repeating: 1, count: 32)), work))
        XCTAssertNil(read(rows(Array(repeating: 1, count: 33)), work))
        // Fill the model labels evenly and put the remainder in the provider label.
        let padding = 20_000 - rows([64]).utf8.count
        let large = server(0, models: 64, label: String(repeating: "x", count: 1 + padding / 64))
        let limit = record(work, active: nil, providers: large)
            .replacingOccurrences(of: "Server", with: "Server" + String(repeating: "y", count: padding % 64))
        XCTAssertEqual(limit.utf8.count, 20_000)
        XCTAssertNotNil(read(limit, work))
        XCTAssertNil(read(limit.replacingOccurrences(of: "Server", with: "Servers"), work))
    }

    func testAssistantPickerSnapshotLegacyRouteRemainsIndependent() throws {
        let basis = String(repeating: "a", count: 64)
        let old = #"{"id":"openai","model":"custom","effort":"extreme","models":[{"id":"custom","label":"Custom","efforts":["extreme"],"default_effort":"extreme"}]}"#
        let picker = #"{"basis":"\#(basis)","active":"openai","providers":[\#(old)]}"#
        let profiles = #"{"openai":{"configured":true,"model":"custom","effort":"extreme"}}"#
        let status = #"{"ok":true,"capabilities":["route_picker_v1"],"providers":{"active":"openai","profiles":\#(profiles),"servers":[]},"settings_pending":[],"route_picker":\#(picker)}"#
        let data = Data(status.utf8)
        let scope = binding(id: "default", generation: "Main.1", key: computer)
        XCTAssertNil(Picker(data, captured: scope, current: scope))
        XCTAssertNil(read(picker, scope))
        let reply = try XCTUnwrap(RoutePicker.decodeReply(data))
        let ordinary = try XCTUnwrap(ProviderStatus.parse(reply))
        let legacy = try XCTUnwrap(ordinary.routePicker)
        XCTAssertEqual(legacy.current, .init(provider: "openai", model: "custom", effort: "extreme"))
    }
}
