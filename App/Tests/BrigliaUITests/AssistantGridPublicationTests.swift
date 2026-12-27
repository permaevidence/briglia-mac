import Combine
import Foundation
import HostKit
import XCTest
@testable import BrigliaUI

private enum Sample {
    static let executable = "/synthetic/bin/cli"
    static let hash = String(repeating: "a1", count: 20)
    static let installation = "local-é"
    static let lookalike = "local-e\u{301}"
}

@MainActor
final class AssistantGridPublicationTests: XCTestCase {
    private var global: [Action] = []

    private func model() -> AppModel {
        let model = AppModel(outside: AppOutside(
            send: { _, _ in XCTFail("Unexpected starter request") },
            cli: { _, _, _ in XCTFail("Unexpected solo CLI call") },
            updates: .inert, now: { Date(timeIntervalSince1970: 1000) }))
        let root = model.supportFolder
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        model.lang = .en
        model.background = .enabled
        model.onboarding.termsAccepted = Onboarding.termsVersion
        model.onboarding.warningAccepted = Onboarding.warningVersion
        model.onboarding.setupCompleted = true
        model.snapshot = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: true) {
            $0.adoption?.executable = Sample.executable
            $0.adoption?.dataRoot = "/synthetic/data-é"
        }
        model.mainWindow(visible: true)
        return model
    }

    private func view(_ model: AppModel) -> MainWindowView {
        MainWindowView(face: model.face, lang: model.lang, question: model.question, model: model,
                       assistants: model.assistantGridInput, perform: { [weak self] in self?.global.append($0) })
    }

    private func waitFor(_ event: XCTestExpectation) async throws {
        let result = await XCTWaiter.fulfillment(of: [event], timeout: 30)
        XCTAssertEqual(result, .completed)
        if result != .completed { throw CancellationError() }
    }

    func testGridPublicationWorkerRevocationClearsTheDisplay() async throws {
        let m = model()
        let proof = try displayEvidence(m)
        let good = displayCapture(displayLine([displayRow(1), displayRow(2)]))
        let owner = try bindDisplay(m)
        XCTAssertTrue(try XCTUnwrap(owner.nextDisplayRead())(good, proof))
        let delayed = try XCTUnwrap(owner.nextDisplayRead())
        let cleared = XCTestExpectation(description: "Model cleared its display")
        let removal = m.objectWillChange.first().sink { _ in cleared.fulfill() }
        defer { removal.cancel() }
        DispatchQueue.global().async { owner.revoke() }
        try await waitFor(cleared)
        XCTAssertNil(m.assistantGridInput)
        XCTAssertFalse(owner.current)
        XCTAssertFalse(delayed(good, proof))
        XCTAssertNil(m.assistantGridInput)
    }

    func testGridPublicationDestinationSurvivesGapsAndReacquiresOriginal() throws {
        let m = model()
        let original = try XCTUnwrap(m.snapshot)
        let proof = try displayEvidence(m)
        let good = displayCapture(displayLine([displayRow(1), displayRow(2)]))
        let first = try bindDisplay(m)
        XCTAssertTrue(try XCTUnwrap(first.nextDisplayRead())(good, proof))
        let delayed = try XCTUnwrap(first.nextDisplayRead())
        first.revoke()
        m.snapshot = nil
        m.mainWindow(visible: false)
        var moved = original
        moved.adoption?.executable = "/synthetic/other"
        m.snapshot = moved
        m.mainWindow(visible: true)
        XCTAssertNil(m.beginAssistantGrid())
        m.snapshot?.pass = 42
        XCTAssertNil(m.beginAssistantGrid())
        m.snapshot = original
        let replacement = try bindDisplay(m)
        XCTAssertTrue(try XCTUnwrap(replacement.nextDisplayRead())(good, proof))
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
        XCTAssertFalse(delayed(good, proof))
        XCTAssertTrue(replacement.current)
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
    }

    func testGridPublicationPathsAreComparedExactly() throws {
        let m = model()
        let executable = "/synthetic/bin/cli-é"
        let root = "/synthetic/data-é"
        let otherExecutable = "/synthetic/bin/cli-e\u{301}"
        let otherRoot = "/synthetic/data-e\u{301}"
        m.snapshot?.adoption?.executable = executable
        let original = try XCTUnwrap(m.snapshot)
        for (path, data) in [(executable, otherRoot), (otherExecutable, root)] {
            let first = try XCTUnwrap(m.beginAssistantGrid())
            var changed = original
            changed.adoption?.executable = path
            changed.adoption?.dataRoot = data
            XCTAssertEqual(changed.adoption, original.adoption)
            XCTAssertFalse(path.utf8.elementsEqual(executable.utf8) && data.utf8.elementsEqual(root.utf8))
            m.snapshot = changed
            XCTAssertFalse(first.current)
            XCTAssertNil(m.beginAssistantGrid())
            m.snapshot = original
        }
        XCTAssertNotNil(m.beginAssistantGrid())
    }

    private func displayRow(_ index: Int, name: String? = nil, ai: String? = nil, effort: String? = nil) -> String {
        let ids = ["default", "work", "home", "4", "a-b", "a6", "a7", "a8"]
        let characters = ["bree", "ginger", "tofu", "domino", "rigatoni", "hugo", "mango", "verdi"]
        let id = ids[index - 1]
        let generation = "00000000-0000-4000-8000-00000000000\(index)"
        let encoded = Data((name ?? (index == 1 ? "Bree" : id)).utf8).base64EncodedString()
        let model = ai.map { #""ai_b64":"\#(Data($0.utf8).base64EncodedString())","# } ?? ""
        let level = effort.map { #""effort":"\#($0)","# } ?? ""
        return #"{\#(model)"character":"\#(characters[index - 1])",\#(level)"generation":"\#(generation)","id":"\#(id)","name_b64":"\#(encoded)"}"#
    }

    private func displayLine(_ rows: [String], revision: Int = 1, pin: String = Sample.hash) -> Data {
        let list = rows.joined(separator: ",")
        let json = #"{"members":[\#(list)],"ok":true,"responder_cdhash":"\#(pin)","revision":\#(revision),"schema":1}"#
        return Data((json + "\n").utf8)
    }

    private func displayCapture(_ output: Data, executable: String = Sample.executable, hash: String = Sample.hash,
                                profile: String = "default", arguments: [String] = ["setup-api", "assistant-roster"],
                                input: Data? = nil, status: Int32 = 0) -> AssistantDisplayRoster.Capture {
        .init(executable: executable, processCDHash: hash, profileID: profile, arguments: arguments,
              input: input, status: status, output: output)
    }

    private func displayEvidence(_ model: AppModel, installation: String = Sample.installation,
                                 hash: String = Sample.hash) throws -> AssistantDisplayRoster.Evidence {
        .init(adoption: try XCTUnwrap(model.snapshot?.adoption), installationID: installation, installedCDHash: hash)
    }

    private func bindDisplay(_ model: AppModel) throws -> AssistantGridPublication {
        let owner = try XCTUnwrap(model.beginAssistantGrid())
        XCTAssertTrue(owner.bindDisplayOnly(adoptedExecutable: Sample.executable, expectedCDHash: Sample.hash,
                                            installationID: Sample.installation, computer: "Desk"))
        return owner
    }

    func testGridDisplayCanonicalSoloPreservesOriginalProvider() throws {
        let example = #"{"members":[{"character":"bree","generation":"00000000-0000-4000-8000-000000000001","id":"default","name_b64":"QnJlZQ=="}],"ok":true,"responder_cdhash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","revision":1,"schema":1}"#
        let pin = String(repeating: "a", count: 40)
        let line = Data((example + "\n").utf8)
        XCTAssertEqual(line, displayLine([displayRow(1)], pin: pin))
        let roster = try XCTUnwrap(AssistantDisplayRoster(line: line, expectedCDHash: pin))
        XCTAssertEqual(roster.revision, 1)
        XCTAssertEqual(roster.members.map(\.name), ["Bree"])
        XCTAssertNil(AssistantDisplayRoster(line: line, expectedCDHash: Sample.hash))

        let m = model()
        let owner = try bindDisplay(m)
        let proof = try displayEvidence(m)
        let solo = try XCTUnwrap(owner.nextDisplayRead())
        XCTAssertFalse(solo(displayCapture(displayLine([displayRow(1)])), proof))
        XCTAssertNil(m.assistantGridInput)
        XCTAssertNil(view(m).grid)
        view(m).providerPressed()
        XCTAssertEqual(global, [.chooseRoute])
        let two = [displayRow(1), displayRow(2)]
        XCTAssertFalse(try XCTUnwrap(owner.nextDisplayRead())(displayCapture(displayLine(two)), proof))
        XCTAssertNil(m.assistantGridInput)
        XCTAssertTrue(try XCTUnwrap(owner.nextDisplayRead())(displayCapture(displayLine(two, revision: 2)), proof))
        XCTAssertEqual(view(m).grid?.snapshot.rows.count, 2)
    }

    func testGridDisplayTwoAndEightWithoutPhoneOrActions() throws {
        let m = model()
        m.snapshot?.owner = Screenshots.owner(telegram: false, phones: [])
        m.snapshot?.installationID = "unrelated"
        let owner = try bindDisplay(m)
        let proof = try displayEvidence(m)
        let exact = "e\u{301} / ???"
        let marks = String(repeating: "\u{301}", count: 12)
        let long = String(repeating: "e" + marks, count: 40) + marks
        XCTAssertEqual(long.count, 40)
        XCTAssertEqual(long.utf8.count, 1024)
        let two = [displayRow(1, name: exact), displayRow(2, name: long)]
        let eight = two + [8, 4, 6, 3, 5, 7].map { displayRow($0) }
        let ids = ["default", "work", "a8", "4", "a6", "home", "a-b", "a7"]
        let characters: [AssistantCharacter] = [.bree, .ginger, .verdi, .domino, .hugo, .tofu, .rigatoni, .mango]
        for rows in [two, eight] {
            m.lang = rows.count == 2 ? .en : .it
            let capture = displayCapture(displayLine(rows, revision: rows.count))
            XCTAssertTrue(try XCTUnwrap(owner.nextDisplayRead())(capture, proof))
            let rendered = view(m)
            let input = try XCTUnwrap(rendered.grid)
            let grid = input.snapshot
            XCTAssertEqual(grid.computer, "Desk")
            XCTAssertTrue(grid.installationID.utf8.elementsEqual(Sample.installation.utf8))
            XCTAssertEqual(grid.rows.count, rows.count)
            XCTAssertEqual(grid.rows.map(\.id.profileID), Array(ids.prefix(rows.count)))
            XCTAssertEqual(grid.rows.map(\.character), Array(characters.prefix(rows.count)))
            XCTAssertEqual(grid.rows.first?.id.generation, "00000000-0000-4000-8000-000000000001")
            XCTAssertTrue(try XCTUnwrap(grid.rows.first).name.utf8.elementsEqual(exact.utf8))
            XCTAssertTrue(try XCTUnwrap(grid.rows.dropFirst().first).name.utf8.elementsEqual(long.utf8))
            XCTAssertFalse(grid.canCreate)
            XCTAssertFalse(grid.canManagePhones)
            var denied: [AssistantGridAction] = [.phones(installationID: Sample.installation),
                                                .newAssistant(installationID: Sample.installation)]
            for row in grid.rows {
                XCTAssertTrue(row.id.installationID.utf8.elementsEqual(Sample.installation.utf8))
                XCTAssertEqual(row.state, .unavailable)
                XCTAssertEqual(row.provider, "")
                XCTAssertFalse(row.canChooseProvider)
                XCTAssertFalse(row.canRetry)
                XCTAssertFalse(row.canOpenSettings)
                denied += [.provider(row.id), .settings(row.id), .retry(row.id)]
            }
            for action in denied {
                XCTAssertFalse(grid.allows(action))
                input.perform(action)
            }
            XCTAssertNil(m.routeSession)
            XCTAssertNil(m.question)
            XCTAssertTrue(global.isEmpty)
        }
    }

    func testGridDisplayNamesEachAssistantsAIAndFollowsItsChange() throws {
        let m = model()
        let owner = try bindDisplay(m)
        let proof = try displayEvidence(m)
        func read(_ rows: [String]) throws -> Bool {
            try XCTUnwrap(owner.nextDisplayRead())(displayCapture(displayLine(rows)), proof)
        }
        func shown() -> [String]? { m.assistantGridInput?.snapshot.rows.map(\.provider) }
        let main = displayRow(1, ai: "DeepSeek V4.1 Flash", effort: "high")
        XCTAssertTrue(try read([main, displayRow(2, ai: "Café 5", effort: "default"), displayRow(3)]))
        XCTAssertEqual(shown(), ["DeepSeek V4.1 Flash · High", "Café 5", ""])
        // The first assistant's name comes from the list, too. Only without one does its status say it.
        XCTAssertNil(try XCTUnwrap(view(m).tiles).knownProvider(at: 0))

        // Another AI does not raise the revision, but it replaces the old name.
        m.lang = .it
        let changed = displayRow(2, ai: "GPT-6 Sol", effort: "xhigh")
        XCTAssertTrue(try read([main, changed, displayRow(3)]))
        XCTAssertEqual(shown(), ["DeepSeek V4.1 Flash · Alto", "GPT-6 Sol · Molto alto", ""])

        // Everything else still needs a new revision.
        XCTAssertFalse(try read([main, displayRow(2, name: "Office", ai: "Other"), displayRow(3)]))
        XCTAssertEqual(shown()?[1], "GPT-6 Sol · Molto alto")

        // A label that cannot be shown costs its own row the name, never the list.
        let odd = displayRow(2, ai: "a\nb", effort: "high")
        XCTAssertTrue(try read([displayRow(1), odd, displayRow(3, ai: String(repeating: "a", count: 201))]))
        XCTAssertEqual(shown(), ["", "", ""])
        XCTAssertEqual(try XCTUnwrap(view(m).tiles).knownProvider(at: 0), m.face.provider)
    }

    func testGridDisplayOfANewerCLIKeepsTheListAndReadsWhatItKnows() throws {
        let m = model()
        let owner = try bindDisplay(m)
        func change(_ row: String, _ old: String, _ new: String) -> String {
            XCTAssertTrue(row.contains(old), old)
            return row.replacingOccurrences(of: old, with: new)
        }
        let rows = [
            change(displayRow(1, ai: "DeepSeek V4.1 Flash", effort: "high"), #""id":"#, #""mood":{"level":[1,2]},"id":"#),
            change(displayRow(2, ai: "GPT-7", effort: "ultra"), "ginger", "otter"),
            change(displayRow(3), #""character":"tofu""#, #""ai_b64":null,"effort":7,"character":"badger""#),
            change(displayRow(4), #""character":"domino","#, ""),
            change(displayRow(5), "rigatoni", "bree")
        ]
        let line = change(String(decoding: displayLine(rows), as: UTF8.self), #""schema":1"#,
                          #""schema":1, "groups":[{"name":"caf\u00e9"}]"#)
        XCTAssertTrue(try XCTUnwrap(owner.nextDisplayRead())(displayCapture(Data(line.utf8)), displayEvidence(m)))
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot.rows
        XCTAssertEqual(shown.map(\.id.profileID), ["default", "work", "home", "4", "a-b"])
        XCTAssertEqual(shown.map(\.character), [.bree, .unknown, .unknown, .unknown, .bree])
        XCTAssertEqual(shown.map(\.provider), ["DeepSeek V4.1 Flash · High", "GPT-7 · ultra", "", "", ""])
        // It has no picture of its own and is never offered.
        XCTAssertFalse(AssistantCharacter.allCases.contains(.unknown))

        // What the app needs still has to be right.
        for (old, new) in [(#""id":"work","#, ""), (#""id":"work""#, #""id":7"#), (#""generation":"#, #""era":"#),
                           (#""name_b64":"#, #""name":"#)] {
            let bad = change(line, old, new)
            XCTAssertNil(AssistantDisplayRoster(line: Data(bad.utf8), expectedCDHash: Sample.hash), old)
        }
    }

    func testGridDisplayRejectsMalformedOrFailedReplies() throws {
        let rows = [displayRow(1), displayRow(2, name: "???")]
        let line = displayLine(rows)
        let text = String(decoding: line, as: UTF8.self)
        XCTAssertTrue(text.contains("Pz8/"))
        XCTAssertNotNil(AssistantDisplayRoster(line: line, expectedCDHash: Sample.hash))
        XCTAssertEqual(AssistantDisplayRoster.maxBytes, 16_384)
        let maximum = displayLine(rows, revision: 9_007_199_254_740_991)
        XCTAssertEqual(AssistantDisplayRoster(line: maximum, expectedCDHash: Sample.hash)?.revision, 9_007_199_254_740_991)
        let changes = [
            (#""ok":true"#, #""ok":false"#), (#""ok":true"#, #""ok":1"#),
            (#""ok":true"#, #""ok":true,"ok":true"#),
            (#""schema":1"#, #""schema":2"#), (#""schema":1"#, #""schema":true"#),
            (#""revision":1"#, #""revision":1.0"#), (#""revision":1"#, #""revision":1e0"#),
            (#""revision":1"#, #""revision":true"#), (#""revision":1"#, #""revision":"1""#),
            (#""revision":1"#, #""revision":0"#), (#""revision":1"#, #""revision":9007199254740992"#),
            (#""schema":1"#, #""schema":1,"#), (#""id":"work""#, #""id":"work","id":"work""#),
            ("QnJlZQ==", "QnJlZR=="), ("QnJlZQ==", "QnJlZQ"),
            ("QnJlZQ==", "/w=="), ("Pz8/", "Pz8_"),
            (#""responder_cdhash":"\#(Sample.hash)","#, ""),
            (Sample.hash, Sample.hash.uppercased()), (Sample.hash, String(repeating: "b", count: 40))
        ]
        for (original, replacement) in changes {
            let bad = Data(text.replacingOccurrences(of: original, with: replacement).utf8)
            XCTAssertNotEqual(bad, line, original)
            XCTAssertNil(AssistantDisplayRoster(line: bad, expectedCDHash: Sample.hash), replacement)
        }
        let noLF = Data(line.dropLast())
        var malformed: [Data] = []
        malformed.append(Data())
        malformed.append(noLF)
        malformed.append(line + line)
        malformed.append(Data([0xff]) + line)
        malformed.append(Data([0xef, 0xbb, 0xbf]) + line)
        malformed.append(Data(repeating: 32, count: 16_385 - line.count) + line)
        for bad in malformed {
            XCTAssertNil(AssistantDisplayRoster(line: bad, expectedCDHash: Sample.hash))
        }
        for pin in ["", Sample.hash.uppercased(), String(Sample.hash.dropLast()), Sample.hash + "0",
                    String(repeating: "x", count: 40)] {
            XCTAssertNil(AssistantDisplayRoster(line: displayLine(rows, pin: pin), expectedCDHash: pin))
        }
    }

    func testGridDisplayRejectsInvalidMembersAndNames() {
        let main = displayRow(1)
        let work = displayRow(2)
        let home = displayRow(3)
        func rejected(_ rows: [String], line: UInt = #line) {
            XCTAssertNil(AssistantDisplayRoster(line: displayLine(rows), expectedCDHash: Sample.hash), line: line)
        }
        rejected([])
        rejected([work])
        rejected([work, main])
        rejected([main, work, home.replacingOccurrences(of: "home", with: "work")])
        rejected((1...8).map { displayRow($0) } + [work])
        rejected([main, work.replacingOccurrences(of: "000000000002", with: "000000000001")])
        rejected([main, work.replacingOccurrences(of: "000000000002", with: "00000000000A")])
        rejected([main, work.replacingOccurrences(of: "000000000002", with: "short")])
        for id in ["", "default", "all", "shared", "profiles", "-work", "w_1", "Work", "é", "a/b",
                   String(repeating: "a", count: 25)] {
            rejected([main, work.replacingOccurrences(of: "work", with: id)])
        }
        let limit = work.replacingOccurrences(of: "work", with: "0" + String(repeating: "-", count: 23))
        XCTAssertNotNil(AssistantDisplayRoster(line: displayLine([main, limit]), expectedCDHash: Sample.hash))
        for name in ["", "  ", " a", "a\u{a0}", "a\tb", "a\0b", "a\nb", "a\u{2028}b", "CoNfiRm", "bREE",
                     String(repeating: "a", count: 41), "a" + String(repeating: "\u{301}", count: 512)] {
            rejected([main, displayRow(2, name: name)])
        }
        rejected([displayRow(1, name: "É"), displayRow(2, name: "e\u{301}")])
    }

    func testGridDisplayRequiresPinnedAdoptionAndProcessEvidence() throws {
        let m = model()
        let owner = try bindDisplay(m)
        let proof = try displayEvidence(m)
        let line = displayLine([displayRow(1), displayRow(2)])
        let good = displayCapture(line)
        let other = String(repeating: "b", count: 40)
        XCTAssertEqual(AssistantDisplayRoster.arguments, ["setup-api", "assistant-roster"])
        let invalid: [AssistantDisplayRoster.Capture?] = [
            nil, displayCapture(line, status: 1), displayCapture(line, executable: "/synthetic/other"),
            displayCapture(line, hash: ""), displayCapture(line, hash: other), displayCapture(line, profile: "work"),
            displayCapture(line, arguments: ["--profile", "default", "setup-api", "assistant-roster"]),
            displayCapture(line, arguments: ["setup-api", "assistant-roster", "--json"]),
            displayCapture(line, arguments: ["setup-api", "status"]),
            displayCapture(line, input: Data()), displayCapture(line, input: Data("{}".utf8)),
            displayCapture(displayLine([displayRow(1), displayRow(2)], pin: other))
        ]
        for capture in invalid {
            let read = try XCTUnwrap(owner.nextDisplayRead())
            XCTAssertFalse(read(capture, proof))
            XCTAssertFalse(read(good, proof))
            XCTAssertNil(m.assistantGridInput)
        }
        XCTAssertFalse(try XCTUnwrap(owner.nextDisplayRead())(good, nil))
        XCTAssertFalse(try XCTUnwrap(owner.nextDisplayRead())(good, displayEvidence(m, installation: Sample.lookalike)))
        XCTAssertFalse(try XCTUnwrap(owner.nextDisplayRead())(good, displayEvidence(m, hash: other)))
        let changes: [(inout Snapshot.AdoptionFacts) -> Void] = [
            { $0.executable = "/synthetic/other" }, { $0.dataRoot = "/synthetic/data-e\u{301}" },
            { $0.hostedConsent.toggle() }, { $0.hostedEstablished.toggle() }, { $0.permissionsPassed = nil },
            { $0.permissionsPassed = "less" }, { $0.unconfirmedPromotionFrom = "partial" }, { $0.cliVersion = nil }
        ]
        for change in changes {
            var adoption = proof.adoption
            change(&adoption)
            let changed = AssistantDisplayRoster.Evidence(adoption: adoption, installationID: Sample.installation,
                                                          installedCDHash: Sample.hash)
            XCTAssertFalse(try XCTUnwrap(owner.nextDisplayRead())(good, changed))
            XCTAssertNil(m.assistantGridInput)
        }
        XCTAssertTrue(try XCTUnwrap(owner.nextDisplayRead())(good, proof))
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
        XCTAssertFalse(try XCTUnwrap(owner.nextDisplayRead())(good, nil))
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
    }

    func testGridDisplayExecutableMustMatchExactBytesThroughout() throws {
        let m = model()
        let path = "/synthetic/bin/cli-é"
        let lookalike = "/synthetic/bin/cli-e\u{301}"
        XCTAssertEqual(path, lookalike)
        m.snapshot?.adoption?.executable = path
        let owner = try XCTUnwrap(m.beginAssistantGrid())
        XCTAssertFalse(owner.bindDisplayOnly(adoptedExecutable: lookalike, expectedCDHash: Sample.hash,
                                             installationID: Sample.installation, computer: "Desk"))
        XCTAssertTrue(owner.bindDisplayOnly(adoptedExecutable: path, expectedCDHash: Sample.hash,
                                            installationID: Sample.installation, computer: "Desk"))
        let proof = try displayEvidence(m)
        var other = proof.adoption
        other.executable = lookalike
        let changed = AssistantDisplayRoster.Evidence(adoption: other, installationID: Sample.installation,
                                                      installedCDHash: Sample.hash)
        let line = displayLine([displayRow(1), displayRow(2)])
        let correct = displayCapture(line, executable: path)
        let wrong = displayCapture(line, executable: lookalike)
        XCTAssertFalse(try XCTUnwrap(owner.nextDisplayRead())(wrong, proof))
        XCTAssertFalse(try XCTUnwrap(owner.nextDisplayRead())(correct, changed))
        XCTAssertNil(m.assistantGridInput)
        XCTAssertTrue(try XCTUnwrap(owner.nextDisplayRead())(correct, proof))
    }

    func testGridDisplayOnlyLatestReadCanPublishOnce() throws {
        let m = model()
        let owner = try bindDisplay(m)
        let proof = try displayEvidence(m)
        let rows = [displayRow(1), displayRow(2)]
        let older = try XCTUnwrap(owner.nextDisplayRead())
        let latest = try XCTUnwrap(owner.nextDisplayRead())
        let good = displayCapture(displayLine(rows))
        XCTAssertFalse(older(good, proof))
        XCTAssertFalse(latest(nil, proof))
        XCTAssertFalse(latest(good, proof))
        XCTAssertNil(m.assistantGridInput)
        let stale = try XCTUnwrap(owner.nextDisplayRead())
        let fresh = try XCTUnwrap(owner.nextDisplayRead())
        XCTAssertTrue(fresh(good, proof))
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
        let later = displayCapture(displayLine(rows + [displayRow(3)], revision: 2))
        XCTAssertFalse(fresh(later, proof))
        XCTAssertFalse(stale(later, proof))
        XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
        XCTAssertTrue(try XCTUnwrap(owner.nextDisplayRead())(later, proof))
        XCTAssertEqual(view(m).grid?.snapshot.rows.count, 3)
    }

    func testGridDisplayKeepsLastGoodOnPartialOrConflictingObservation() throws {
        let m = model()
        let owner = try bindDisplay(m)
        let proof = try displayEvidence(m)
        let main = displayRow(1)
        let work = displayRow(2, name: "é")
        let home = displayRow(3)
        let rows = [main, work, home]
        let good = displayCapture(displayLine(rows, revision: 5))
        XCTAssertTrue(try XCTUnwrap(owner.nextDisplayRead())(good, proof))
        XCTAssertTrue(try XCTUnwrap(owner.nextDisplayRead())(good, proof))
        let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
        let replacement = work.replacingOccurrences(of: "000000000002", with: "000000000004")
        let ignored = [
            Data(), Data(good.output.dropLast()), displayLine(rows, revision: 4),
            displayLine([main, home, work], revision: 5),
            displayLine([main, displayRow(2, name: "e\u{301}"), home], revision: 5),
            displayLine([main, replacement, home], revision: 5),
            displayLine([main], revision: 6), displayLine([main, home], revision: 6),
            displayLine([main, work, work], revision: 6),
            displayLine([main, replacement, home], revision: 6),
            displayLine([main, work.replacingOccurrences(of: "work", with: "other"), home], revision: 6),
            displayLine([main, displayRow(4), home, displayRow(5)], revision: 6),
            displayLine(rows, revision: 6, pin: String(repeating: "b", count: 40))
        ]
        for line in ignored {
            XCTAssertFalse(try XCTUnwrap(owner.nextDisplayRead())(displayCapture(line), proof))
            XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
        }
        let updated = displayLine([main, home, displayRow(2, name: "Office")], revision: 6)
        XCTAssertTrue(try XCTUnwrap(owner.nextDisplayRead())(displayCapture(updated), proof))
        XCTAssertEqual(m.assistantGridInput?.snapshot.rows.map(\.name), ["Bree", "home", "Office"])
        owner.revoke()
        XCTAssertNil(m.assistantGridInput)
        let fresh = try bindDisplay(m)
        let changed = displayCapture(displayLine([main, replacement]))
        XCTAssertTrue(try XCTUnwrap(fresh.nextDisplayRead())(changed, proof))
        XCTAssertEqual(m.assistantGridInput?.snapshot.rows.last?.id.generation, "00000000-0000-4000-8000-000000000004")
    }

    func testGridDisplayCloseLossReplacementAndRevocation() throws {
        let m = model()
        let original = try XCTUnwrap(m.snapshot)
        let proof = try displayEvidence(m)
        let good = displayCapture(displayLine([displayRow(1), displayRow(2)]))
        let losses: [(AppModel, AssistantGridPublication) -> Void] = [
            { model, _ in model.mainWindow(visible: false) }, { model, _ in model.snapshot = nil },
            { model, _ in model.snapshot?.recordsReadable = false },
            { model, _ in model.snapshot?.owner?.admissionOpen = false },
            { model, _ in model.snapshot?.adoption?.permissionsPassed = "partial" },
            { model, _ in model.snapshot?.adoption?.dataRoot = "/synthetic/data-e\u{301}" },
            { model, _ in model.background = .unknown }, { _, owner in owner.revoke() },
            { model, _ in XCTAssertNotNil(model.beginAssistantGrid()) }
        ]
        for lose in losses {
            let owner = try bindDisplay(m)
            XCTAssertTrue(try XCTUnwrap(owner.nextDisplayRead())(good, proof))
            let old = try XCTUnwrap(m.assistantGridInput)
            let pending = try XCTUnwrap(owner.nextDisplayRead())
            lose(m, owner)
            XCTAssertFalse(owner.current)
            XCTAssertNil(owner.nextDisplayRead())
            XCTAssertNil(m.assistantGridInput)
            m.snapshot = original
            m.background = .enabled
            m.mainWindow(visible: true)
            let fresh = try bindDisplay(m)
            XCTAssertTrue(try XCTUnwrap(fresh.nextDisplayRead())(good, proof))
            let shown = try XCTUnwrap(m.assistantGridInput).snapshot.publication
            owner.revoke()
            XCTAssertFalse(pending(good, proof))
            old.perform(.provider(try XCTUnwrap(old.snapshot.rows.last).id))
            XCTAssertTrue(m.assistantGridInput?.snapshot.publication === shown)
        }
    }

    func testGridDisplayBindsOnceToExactFacts() throws {
        let m = model()
        let owner = try XCTUnwrap(m.beginAssistantGrid())
        XCTAssertNil(owner.nextDisplayRead())
        for (path, hash, installation, label) in [
            ("/synthetic/other", Sample.hash, Sample.installation, "Desk"),
            (Sample.executable, Sample.hash.uppercased(), Sample.installation, "Desk"),
            (Sample.executable, "", Sample.installation, "Desk"),
            (Sample.executable, Sample.hash, "", "Desk"),
            (Sample.executable, Sample.hash, Sample.installation, " \n\t")
        ] {
            XCTAssertFalse(owner.bindDisplayOnly(adoptedExecutable: path, expectedCDHash: hash,
                                                 installationID: installation, computer: label))
            XCTAssertNil(owner.nextDisplayRead())
        }
        func attempt(_ publication: AssistantGridPublication) -> Bool {
            publication.bindDisplayOnly(adoptedExecutable: Sample.executable, expectedCDHash: Sample.hash,
                                        installationID: Sample.installation, computer: "Desk")
        }
        XCTAssertTrue(attempt(owner))
        XCTAssertFalse(attempt(owner))
        let proof = try displayEvidence(m)
        let good = displayCapture(displayLine([displayRow(1), displayRow(2)]))
        XCTAssertTrue(try XCTUnwrap(owner.nextDisplayRead())(good, proof))
        let delayed = try XCTUnwrap(owner.nextDisplayRead())
        owner.revoke()
        XCTAssertFalse(attempt(owner))
        XCTAssertFalse(delayed(good, proof))
        let fresh = try bindDisplay(m)
        XCTAssertTrue(try XCTUnwrap(fresh.nextDisplayRead())(good, proof))
    }

    func testGridDisplayReadDoesNotRetainPublicationOrModel() throws {
        var m: AppModel? = model()
        weak var weakModel = m
        var owner: AssistantGridPublication? = try bindDisplay(XCTUnwrap(m))
        weak var weakOwner = owner
        let read = try XCTUnwrap(owner?.nextDisplayRead())
        let proof = try displayEvidence(XCTUnwrap(m))
        owner = nil
        m = nil
        XCTAssertNil(weakModel)
        XCTAssertNil(weakOwner)
        XCTAssertFalse(read(displayCapture(displayLine([displayRow(1), displayRow(2)])), proof))
    }
}
