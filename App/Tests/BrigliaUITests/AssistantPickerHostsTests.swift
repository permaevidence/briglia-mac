import Foundation
import XCTest
@testable import BrigliaUI

final class AssistantPickerHostsTests: XCTestCase {
    private typealias Picker = AssistantPickerSnapshot
    private let computer = String(repeating: "0123456789abcdef", count: 4)
    private let assistant = String(repeating: "fedcba9876543210", count: 4)
    private let basis = String(repeating: "1234567890abcdef", count: 4)
    private let other = String(repeating: "e", count: 64)
    private let knownQuery = #"{"v":2,"computer":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","target":{"id":"work","generation":"Work.1","key":"fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"},"basis":"1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef","model":"lab/K"}"#
    private let known = #"{"id":"lab/K","label":"Known","efforts":["low","high"],"default_effort":"high","host":"saved","preset":"fireworks"}"#
    private let manual = #"{"id":"lab/new","label":"New","efforts":["none","xhigh"],"default_effort":"none","host":"automatic"}"#
    private let row = #"{"slug":"north","name":"North AI","degraded":false}"#

    private func binding(_ installation: String = "local/caf\u{e9}", id: String = "work", generation: String = "Work.1",
                         main: String? = nil, key: String? = nil) -> Picker.Binding {
        let target = AssistantTarget(installationID: installation, profileID: id, generation: generation)
        return .init(target: target, computerKey: main ?? computer, assistantKey: key ?? assistant)
    }

    private func snapshot(_ scope: Picker.Binding? = nil, revision: String? = nil,
                          router: Bool = true, advertised: String? = nil) throws -> Picker {
        let scope = scope ?? binding()
        let target = #"{"id":"\#(scope.target.profileID)","generation":"\#(scope.target.generation)","key":"\#(scope.assistantKey)"}"#
        let plain = #"{"id":"openai","label":"OpenAI","model":"base","effort":"low","models":[{"id":"base","label":"Base","efforts":["low"],"default_effort":"low"}]}"#
        let remembered = #"{"id":"old","label":"Old","efforts":["default"],"default_effort":"default","host":"remembered"}"#
        let provider = #"{"id":"openrouter","label":"OpenRouter","model":"old","effort":"default","models":[\#(remembered),\#(advertised ?? known)]}"#
        let providers = router ? "\(plain),\(provider)" : plain
        let json = #"{"v":2,"computer":"\#(scope.computerKey)","target":\#(target),"basis":"\#(revision ?? basis)","providers":[\#(providers)],"active":"openai"}"#
        return try XCTUnwrap(Picker(Data(json.utf8), captured: scope, current: scope))
    }

    private func success(_ rows: String = "", model: String? = nil, query: String? = nil) -> String {
        #"{"query":\#(query ?? knownQuery),"model":\#(model ?? known),"rows":[\#(rows)]}"#
    }

    private func read(_ json: String, on picker: Picker, for query: Picker.HostQuery) -> Picker.Hosts? {
        picker.hosts(Data(json.utf8), for: query, current: picker.binding, proposedModel: query.model)
    }

    private func choice(_ host: Picker.Host?, model: String = "lab/K", effort: String = "high",
                        provider: String = "openrouter") -> Picker.Selection {
        .init(provider: provider, model: model, effort: effort, host: host)
    }

    func testAssistantPickerHostsExactQueryAndEscapes() throws {
        let picker = try snapshot()
        let query = try XCTUnwrap(picker.hostQuery(model: "lab/K"))
        XCTAssertEqual(query.input, Data(knownQuery.utf8))
        XCTAssertEqual(query.binding, binding())
        XCTAssertEqual(query.basis, basis)
        XCTAssertEqual(query.model, "lab/K")
        XCTAssertEqual(picker.current?.model, "base")
        XCTAssertEqual(picker.providers.last?.selectedModel.id, "old")

        let proposed = #"lab/\"A\B""#
        let escaped = #"lab/\\\"A\\B\""#
        let custom = try XCTUnwrap(picker.hostQuery(model: proposed))
        let expected = knownQuery.replacingOccurrences(of: "lab/K", with: escaped)
        XCTAssertEqual(custom.input, Data(expected.utf8))
        let metadata = manual.replacingOccurrences(of: "lab/new", with: escaped)
        let result = read(success(model: metadata, query: expected), on: picker, for: custom)
        XCTAssertEqual(result?.model?.id, proposed)
        XCTAssertNotNil(picker.hostQuery(model: String(repeating: "z", count: 300)))
        for invalid in ["", " ", "lab/K ", "x\ny", "a://b", "lab?x", "#x", "lab/\u{212A}", String(repeating: "z", count: 301)] {
            XCTAssertNil(picker.hostQuery(model: invalid))
        }
    }

    func testAssistantPickerHostsSavedPoliciesAndListedCompanies() throws {
        let picker = try snapshot()
        let query = try XCTUnwrap(picker.hostQuery(model: "lab/K"))
        let rows = row + #",{"slug":"south","name":"Sud","degraded":true}"#
        let listing = try XCTUnwrap(read(success(rows), on: picker, for: query))
        XCTAssertEqual(listing.query, query)
        XCTAssertNil(listing.failure)
        XCTAssertEqual(listing.model, picker.providers.last?.models.last)
        XCTAssertEqual(listing.rows.map(\.slug), ["north", "south"])
        XCTAssertEqual(listing.rows.map(\.name), ["North AI", "Sud"])
        XCTAssertEqual(listing.rows.map(\.degraded), [false, true])
        for host in [Picker.Host.automatic, .preset, .company("saved")] {
            XCTAssertTrue(picker.accepts(choice(host)))
            XCTAssertTrue(picker.accepts(choice(host, effort: "low"), listing: listing))
        }
        for slug in ["north", "south"] {
            XCTAssertFalse(picker.accepts(choice(.company(slug))))
            XCTAssertTrue(picker.accepts(choice(.company(slug)), listing: listing))
        }
        for invalid in [choice(nil), choice(.remembered), choice(.company("foreign")), choice(.company("fireworks")),
                        choice(.company("automatic")), choice(.company("North")), choice(.automatic, effort: "xhigh"),
                        choice(.preset, effort: "High"), choice(.automatic, model: "lab/\u{212A}")] {
            XCTAssertFalse(picker.accepts(invalid))
            XCTAssertFalse(picker.accepts(invalid, listing: listing))
        }
        let old = choice(.remembered, model: "old", effort: "default")
        XCTAssertTrue(picker.accepts(old))
        XCTAssertFalse(picker.accepts(old, listing: listing))
        XCTAssertFalse(picker.accepts(choice(.preset, model: "old", effort: "default")))
        XCTAssertFalse(picker.accepts(choice(.company("north"), model: "old", effort: "default"), listing: listing))
    }

    func testAssistantPickerHostsManualModelNeedsItsOwnSuccess() throws {
        let picker = try snapshot()
        let query = try XCTUnwrap(picker.hostQuery(model: "lab/new"))
        let expected = knownQuery.replacingOccurrences(of: "lab/K", with: "lab/new")
        XCTAssertEqual(query.input, Data(expected.utf8))
        let json = success(row, model: manual, query: expected)
        let listing = try XCTUnwrap(read(json, on: picker, for: query))
        XCTAssertEqual(listing.model?.efforts, ["none", "xhigh"])
        XCTAssertEqual(listing.model?.defaultEffort, "none")
        let proposed = choice(.company("north"), model: "lab/new", effort: "xhigh")
        XCTAssertFalse(picker.accepts(proposed))
        XCTAssertTrue(picker.accepts(proposed, listing: listing))
        XCTAssertTrue(picker.accepts(choice(.automatic, model: "lab/new", effort: "none"), listing: listing))
        XCTAssertFalse(picker.accepts(choice(.automatic, model: "lab/new", effort: "high"), listing: listing))
        XCTAssertFalse(picker.accepts(choice(.company("north")), listing: listing))
        for host in [Picker.Host.preset, .remembered, .company("saved")] {
            XCTAssertFalse(picker.accepts(choice(host, model: "lab/new", effort: "xhigh"), listing: listing))
        }
        XCTAssertNil(read(success(row, query: expected), on: picker, for: query))
        XCTAssertNil(read(success(row, model: manual), on: picker, for: query))
        for replacement in ["", #","host":"default""#, #","host":"auto""#, #","host":null"#] {
            let invalid = json.replacingOccurrences(of: #","host":"automatic""#, with: replacement)
            XCTAssertNil(read(invalid, on: picker, for: query))
        }
    }

    func testAssistantPickerHostsFailuresAndEmptySuccess() throws {
        let picker = try snapshot()
        let query = try XCTUnwrap(picker.hostQuery(model: "lab/K"))
        let empty = try XCTUnwrap(read(success(), on: picker, for: query))
        XCTAssertNil(empty.failure)
        XCTAssertNotNil(empty.model)
        XCTAssertTrue(empty.rows.isEmpty)
        XCTAssertTrue(picker.accepts(choice(.company("saved")), listing: empty))
        XCTAssertFalse(picker.accepts(choice(.company("north")), listing: empty))
        let failures: [(String, Picker.Hosts.Failure)] = [
            ("unavailable", .unavailable), ("timeout", .timeout), ("stale", .stale), ("invalid", .invalid)
        ]
        for (word, reason) in failures {
            let json = #"{"query":\#(knownQuery),"failure":"\#(word)"}"#
            let reply = try XCTUnwrap(read(json, on: picker, for: query))
            XCTAssertEqual(reply.failure, reason)
            XCTAssertNil(reply.model)
            XCTAssertTrue(reply.rows.isEmpty)
            XCTAssertFalse(picker.accepts(choice(.automatic), listing: reply))
            XCTAssertFalse(picker.accepts(choice(.company("saved")), listing: reply))
            XCTAssertNil(read(json.replacingOccurrences(of: basis, with: other), on: picker, for: query))
        }
        for fields in [#""failure":"unknown""#, #""failure":null"#, #""failure":true"#,
                       #""failure":"timeout","rows":[]"#, #""failure":"invalid","failure":"invalid""#] {
            XCTAssertNil(read(#"{"query":\#(knownQuery),\#(fields)}"#, on: picker, for: query))
        }
    }

    func testAssistantPickerHostsRejectStaleDeliveryAndReuse() throws {
        let picker = try snapshot()
        let query = try XCTUnwrap(picker.hostQuery(model: "lab/K"))
        let json = success(row)
        let data = Data(json.utf8)
        let listing = try XCTUnwrap(read(json, on: picker, for: query))
        let proposed = choice(.company("north"))
        XCTAssertTrue(picker.accepts(proposed, listing: listing))
        for current in [binding("elsewhere"), binding("local/cafe\u{301}"), binding(id: "home"),
                        binding(generation: "Work.2"), binding(key: other), binding(main: other),
                        binding(id: "default", key: computer)] {
            XCTAssertNil(picker.hosts(data, for: query, current: current, proposedModel: query.model))
            let changed = try snapshot(current)
            XCTAssertNil(read(json, on: changed, for: query))
            XCTAssertFalse(changed.accepts(proposed, listing: listing))
        }
        for model in ["lab/new", "lab/k", "lab/\u{212A}", ""] {
            XCTAssertNil(picker.hosts(data, for: query, current: picker.binding, proposedModel: model))
        }
        let different = known.replacingOccurrences(of: "saved", with: "changed")
        for changed in [try snapshot(revision: other), try snapshot(advertised: different), try snapshot(router: false)] {
            XCTAssertNil(read(json, on: changed, for: query))
            XCTAssertFalse(changed.accepts(proposed, listing: listing))
        }
        for field in [computer, assistant, basis, "work", "Work.1", "lab/K"] {
            let foreign = knownQuery.replacingOccurrences(of: field, with: field.count == 64 ? other : "other")
            XCTAssertNil(read(success(row, query: foreign), on: picker, for: query))
        }
    }

    func testAssistantPickerHostsUnsupportedScopesAndLegacyPicker() throws {
        let plain = try snapshot(router: false)
        XCTAssertNil(plain.hostQuery(model: "base"))
        XCTAssertNil(plain.hostQuery(model: "lab/new"))
        let current = try XCTUnwrap(plain.current)
        XCTAssertTrue(plain.accepts(current))
        XCTAssertFalse(plain.accepts(choice(.automatic, model: "base", effort: "low", provider: "openai")))
        XCTAssertFalse(plain.accepts(choice(nil, model: "base", effort: "high", provider: "openai")))
        XCTAssertFalse(plain.accepts(choice(nil, model: "base", effort: "low", provider: "chatgpt")))
        let picker = try snapshot()
        let query = try XCTUnwrap(picker.hostQuery(model: "lab/K"))
        let listing = try XCTUnwrap(read(success(row), on: picker, for: query))
        XCTAssertTrue(picker.accepts(current))
        XCTAssertFalse(picker.accepts(current, listing: listing))

        let provider = #"{"id":"openai","model":"base","effort":"custom","models":[{"id":"base","label":"Base","efforts":["custom"],"default_effort":"custom"}]}"#
        let legacy = #"{"basis":"\#(basis)","active":"openai","providers":[\#(provider)]}"#
        let config = #"{"active":"openai","profiles":{"openai":{"configured":true,"model":"base","effort":"custom"}},"servers":[]}"#
        let json = #"{"ok":true,"capabilities":["route_picker_v1"],"providers":\#(config),"settings_pending":[],"route_picker":\#(legacy)}"#
        let reply = try XCTUnwrap(RoutePicker.decodeReply(Data(json.utf8)))
        XCTAssertEqual(ProviderStatus.parse(reply)?.routePicker?.current?.effort, "custom")
        XCTAssertNil(read(json, on: picker, for: query))
        XCTAssertNil(read(legacy, on: picker, for: query))
    }

    func testAssistantPickerHostsRejectMalformedRepliesAndChangedMetadata() throws {
        let picker = try snapshot()
        let query = try XCTUnwrap(picker.hostQuery(model: "lab/K"))
        let json = success(row)
        XCTAssertNotNil(read(json, on: picker, for: query))
        let edits: [(String, String)] = [
            (#""v":2"#, #""v":2.0"#), (#""v":2"#, #""v":2e0"#), (#""v":2"#, #""v":"2""#),
            (#""v":2"#, #""v":true"#), (#""v":2"#, #""v":1"#), (#""v":2"#, #""v":2,"\u0076":2"#),
            (#""query":"#, #""query":null,"query":"#), (#""key":"#, #""other":"#),
            (#""model":"lab/K""#, #""model":"lab/\u212A""#), ("Work.1", #"Work.1\n"#),
            (#""rows":"#, #""failure":"invalid","rows":"#),
            (#""rows":"#, #""rows":[],"rows":"#), (#""rows":"#, #""rows": "#),
            (#"[\#(row)]"#, "null"), (#"[\#(row)]"#, "{}"), (#"[\#(row)]"#, "[null]"),
            (#"[\#(row)]"#, "[\(row),]"), (known, "null"), ("Known", "Changed"),
            ("saved", "different"), ("fireworks", "another"), (#","preset":"fireworks""#, ""),
            (#""low","high""#, #""high","low""#), (#""low","high""#, #""high","high""#),
            (#""default_effort":"high""#, #""default_effort":"low""#),
            (#""host":"saved""#, #""host":"saved","\u0068ost":"saved""#),
            (#""slug":"north""#, #""slug":"north","slug":"north""#),
            (#""degraded":false"#, #""degraded":false,"\u0064egraded":true"#)
        ]
        for (index, edit) in edits.enumerated() {
            let changed = json.replacingOccurrences(of: edit.0, with: edit.1)
            XCTAssertNotEqual(changed, json, "Missing edit \(index)")
            XCTAssertNil(read(changed, on: picker, for: query), "Accepted edit \(index)")
        }
        var newer = json
        for (old, new) in [(#""query":{"#, #""query":{"installation":"local","#), (#""target":{"#, #""target":{"extra":0,"#),
                           (#""rows":"#, #""extra":1,"rows":"#), (#""label":"Known""#, #""label":"Known","extra":false"#),
                           (#""name":"North AI""#, #""name":"North AI","extra":false"#)] {
            XCTAssertTrue(newer.contains(old), old)
            newer = newer.replacingOccurrences(of: old, with: new)
        }
        XCTAssertEqual(read(newer, on: picker, for: query), read(json, on: picker, for: query))
        for invalid in [" " + json, json + "\n", String(json.dropLast()) + ",}", #"{"hosts":\#(json)}"#,
                        #"{"query":\#(knownQuery)}"#, #"{"query":\#(knownQuery),"model":\#(known)}"#] {
            XCTAssertNil(read(invalid, on: picker, for: query))
        }
        XCTAssertNil(picker.hosts(Data([0xff]), for: query, current: picker.binding, proposedModel: query.model))
    }

    func testAssistantPickerHostsCompanyRowsAndBounds() throws {
        let picker = try snapshot()
        let query = try XCTUnwrap(picker.hostQuery(model: "lab/K"))
        func listing(_ rows: String) -> Picker.Hosts? {
            read(success(rows), on: picker, for: query)
        }
        for flag in ["0", "1", "null", #""false""#, "[]", "{}"] {
            XCTAssertNil(listing(row.replacingOccurrences(of: "false", with: flag)))
        }
        XCTAssertNil(listing(row.replacingOccurrences(of: #","degraded":false"#, with: "")))
        for slug in ["", "auto", "automatic", "default", "remembered", "off", "clear", "none", "forget",
                     "North", "two words", "a/b", String(repeating: "a", count: 65)] {
            XCTAssertNil(listing(row.replacingOccurrences(of: "north", with: slug)))
        }
        for name in ["", " Leading", "Trailing ", #"New\nLine"#, #"A\u0000B"#, String(repeating: "é", count: 33)] {
            XCTAssertNil(listing(row.replacingOccurrences(of: "North AI", with: name)))
        }
        let duplicate = row.replacingOccurrences(of: "North AI", with: "Other")
        XCTAssertNil(listing("\(row),\(duplicate)"))
        let name = String(repeating: "é", count: 32)
        let rows = (0...40).map { index in
            #"{"slug":"co-\#(index)","name":"\#(name)","degraded":false}"#
        }
        XCTAssertEqual(listing(rows.prefix(40).joined(separator: ","))?.rows.count, 40)
        XCTAssertNil(listing(rows.joined(separator: ",")))

        // Escaping keeps every decoded field in bounds while exceeding the compact byte limit.
        let escaped = String(repeating: #"\u0061"#, count: 62)
        let large = (0..<40).map { index in
            #"{"slug":"\#(escaped)\#(index)","name":"\#(escaped)","degraded":true}"#
        }.joined(separator: ",")
        XCTAssertEqual(listing(large.replacingOccurrences(of: #"\u0061"#, with: "a"))?.rows.count, 40)
        XCTAssertGreaterThan(success(large).utf8.count, 20_000)
        XCTAssertNil(listing(large))
    }
}
