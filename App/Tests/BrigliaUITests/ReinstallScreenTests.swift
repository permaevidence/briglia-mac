import XCTest
import HostKit
@testable import BrigliaUI

/// Beta B design §3.5 and §18 N4: the friendly reinstall screen. Copying never touches the real pasteboard here, and
/// [Check again] never looks at the real places (the model's seams stand in).
@MainActor
final class ReinstallScreenTests: XCTestCase {
    final class Seen: @unchecked Sendable {
        var copied: [String] = []
        var found: [Finder.Candidate] = []
        var looks = 0
        var evidence: InstalledEvidence = .notKnown("not set")
        var verified: [String] = []
        /// What the starter is asked, and the candidates its discovery answers.
        var requests: [HostRequest] = []
        var starterCandidates: [Finder.Candidate] = []
        /// The installed CLI as taken again before its adoption.
        var fingerprintNow: InstalledFingerprint?
        /// The starter's discovery answers held until the test lets them go; the answer to `adopt`.
        var holdFind = false
        var heldFinds: [(HostReply?) -> Void] = []
        var adoptReply = HostReply(code: "ok")
        /// The answer to the permissions decision (nil: "ok").
        var permissionsReply: HostReply?
    }

    func model(_ seen: Seen, reason: SetupScreen.Reinstall.Reason = .broken) -> AppModel {
        let m = AppModel(outside: AppOutside(send: { request, reply in
            seen.requests.append(request)
            if request == .findBriglia, seen.holdFind { return seen.heldFinds.append(reply) }
            if case .adopt = request { return reply(seen.adoptReply) }
            if case .setPermissionsFor = request, let answer = seen.permissionsReply { return reply(answer) }
            reply(request == .findBriglia ? HostReply(code: "ok", candidates: seen.starterCandidates) : HostReply(code: "ok"))
        }, copyText: { seen.copied.append($0) }, findBriglia: { _ in seen.looks += 1; return seen.found },
           verifyInstall: { candidate in seen.verified.append(candidate.path); return seen.evidence },
           fingerprintCLI: { _ in seen.fingerprintNow }))
        m.setup = .reinstall(.init(command: ReinstallCommand.line, reason: reason, details: ["~/.local/share/briglia"]))
        return m
    }

    func fingerprint(_ path: String, _ key: String = "briglia|file|abc|1") -> InstalledFingerprint {
        InstalledFingerprint(binary: path, folder: (path as NSString).deletingLastPathComponent, keys: [key])
    }

    func candidate(_ version: String, at path: String) throws -> Finder.Candidate {
        try JSONDecoder().decode(Finder.Candidate.self, from: Data(#"{"path":"\#(path)","version":"\#(version)","tooOld":false}"#.utf8))
    }

    func candidate(_ version: String, tooOld: Bool = false) throws -> Finder.Candidate {
        try JSONDecoder().decode(Finder.Candidate.self, from: Data(#"{"path":"/x/briglia","version":"\#(version)","tooOld":\#(tooOld)}"#.utf8))
    }

    func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        var tries = 0
        while !condition(), tries < 3000 {
            tries += 1
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testCopyPutsTheOneLineCommandOnThePasteboard() {
        let seen = Seen()
        let m = model(seen)
        m.setup(.copyCommand)
        XCTAssertEqual(seen.copied, [ReinstallCommand.line])
        guard case .reinstall(let r) = m.setup else { return XCTFail() }
        XCTAssertTrue(r.copied)
        m.setup(.toggleDetails)
        guard case .reinstall(let shown) = m.setup else { return XCTFail() }
        XCTAssertTrue(shown.showDetails)
    }

    func testCheckAgainStaysWhileNothingHealthyIsFound() async throws {
        let seen = Seen()
        seen.found = [try candidate("0.2.74", tooOld: true)]
        let m = model(seen)
        m.setup(.checkAgain)
        await waitUntil { if case .reinstall(let r) = m.setup { return !r.checking }; return true }
        guard case .reinstall(let r) = m.setup else { return XCTFail("left the screen") }
        XCTAssertTrue(r.stillBroken)
        XCTAssertEqual(seen.looks, 1)
    }

    func testCheckAgainGoesOnToAdoptAHealthyInstall() async throws {
        let seen = Seen()
        seen.found = [try candidate("0.2.80")]
        let m = model(seen)
        m.setup(.checkAgain)
        await waitUntil { if case .reinstall = m.setup { return false }; return true }
        XCTAssertEqual(m.setup, .fullAccess(found: .installed(version: "0.2.80"), understood: false))
        XCTAssertEqual(seen.verified, [], "no evidence asked for a broken state other than interference")
    }

    func testAnOlderStarterCannotOfferAnOutdatedCandidateForAdoption() async throws {
        let seen = Seen()
        seen.found = [try candidate("0.2.80")]
        // Both marked acceptable by a starter that was still using an earlier minimum.
        seen.starterCandidates = [try candidate("0.2.79", at: "/a/briglia"), try candidate("0.2.80")]
        let m = model(seen)
        m.setup(.checkAgain)
        await waitUntil { if case .reinstall = m.setup { return false }; return true }
        m.setup(.understood(true))
        m.setup(.next)
        await waitUntil { seen.requests.contains { if case .adopt = $0 { return true }; return false } }
        XCTAssertFalse(seen.requests.contains(.adopt(index: 0, replace: false)))
        XCTAssertTrue(seen.requests.contains(.adopt(index: 1, replace: false)))
    }

    /// §18 N2 (round 1, finding 2): after interference, a version answer is not evidence. A matching version with one
    /// mismatched bundle file stays on this screen, with what differs in the details; only the evidence of one release
    /// goes on to the adoption.
    func testAfterInterferenceOnlyTheEvidenceOfOneReleaseLeavesTheScreen() async throws {
        let seen = Seen()
        seen.found = [try candidate("0.2.80")]
        seen.evidence = .differs(["~/.local/bin/briglia-cli_briglia.bundle/BundledSkills/skill.md"])
        let m = model(seen, reason: .interference)
        m.setup(.checkAgain)
        await waitUntil { if case .reinstall(let r) = m.setup { return !r.checking }; return true }
        guard case .reinstall(let r) = m.setup else { return XCTFail("left the screen on a version alone") }
        XCTAssertTrue(r.stillBroken)
        XCTAssertEqual(r.reason, .interference, "the reason is kept")
        XCTAssertEqual(r.details, ["~/.local/bin/briglia-cli_briglia.bundle/BundledSkills/skill.md"])
        XCTAssertEqual(seen.verified, ["/x/briglia"])
        // Not known (no network): it stays too.
        seen.evidence = .notKnown("the release 0.2.80 could not be fetched")
        m.setup(.checkAgain)
        await waitUntil { if case .reinstall(let r) = m.setup { return !r.checking }; return true }
        guard case .reinstall = m.setup else { return XCTFail("left the screen without evidence") }
        // The evidence of one release: on to the adoption.
        seen.evidence = .oneRelease(version: "0.2.80", fingerprint: fingerprint("/x/briglia"))
        m.setup(.checkAgain)
        await waitUntil { if case .reinstall = m.setup { return false }; return true }
        XCTAssertEqual(m.setup, .fullAccess(found: .installed(version: "0.2.80"), understood: false))
    }

    /// B2a round 2, finding 2: the adoption is bound to the install whose evidence was taken. With another Briglia first
    /// among the starter's own candidates, the verified one is adopted; one that changed since is not, and the evidence is
    /// asked again.
    func testAfterInterferenceTheAdoptionIsBoundToTheVerifiedInstall() async throws {
        let seen = Seen()
        seen.found = [try candidate("0.2.80", at: "/x/briglia")]
        let bound = fingerprint("/x/briglia")
        seen.evidence = .oneRelease(version: "0.2.80", fingerprint: bound)
        seen.starterCandidates = [try candidate("0.2.80", at: "/a/briglia"), try candidate("0.2.80", at: "/x/briglia")]
        seen.fingerprintNow = bound
        let m = model(seen, reason: .interference)
        m.setup(.checkAgain)
        await waitUntil { if case .reinstall = m.setup { return false }; return true }
        XCTAssertEqual(m.setup, .fullAccess(found: .installed(version: "0.2.80"), understood: false))
        m.setup(.understood(true))
        m.setup(.next)
        await waitUntil { seen.requests.contains { if case .adopt = $0 { return true }; return false } }
        XCTAssertTrue(seen.requests.contains(.adopt(index: 1, replace: false)), "the verified install, not the first one found")
        XCTAssertFalse(seen.requests.contains(.adopt(index: 0, replace: false)))
        // Changed since its evidence: not adopted; the evidence is asked again.
        let again = Seen()
        again.found = seen.found
        again.evidence = seen.evidence
        again.starterCandidates = seen.starterCandidates
        again.fingerprintNow = fingerprint("/x/briglia", "briglia|file|changed|2")
        let m2 = model(again, reason: .interference)
        m2.setup(.checkAgain)
        await waitUntil { if case .reinstall = m2.setup { return false }; return true }
        m2.setup(.understood(true))
        m2.setup(.next)
        await waitUntil { if case .reinstall = m2.setup { return true }; return false }
        guard case .reinstall(let r) = m2.setup else { return XCTFail("adopted a changed install") }
        XCTAssertEqual(r.reason, .interference)
        XCTAssertTrue(r.stillBroken)
        XCTAssertFalse(again.requests.contains { if case .adopt = $0 { return true }; return false })
    }

    /// The app's own install journal, abandoned for interference, asks for the evidence even on a screen shown for
    /// another reason (a relaunch after the interference).
    func testAnAbandonedInstallJournalAsksForTheEvidenceToo() async throws {
        let seen = Seen()
        seen.found = [try candidate("0.2.80")]
        seen.evidence = .differs(["~/.local/bin/briglia"])
        let m = model(seen)
        var journal = InstallJournal(txn: "abc", started: Date())
        journal.abandoned = Date()
        XCTAssertTrue(InstallJournalFile.write(journal, m.installPaths))
        m.setup(.checkAgain)
        await waitUntil { if case .reinstall(let r) = m.setup { return !r.checking }; return true }
        guard case .reinstall(let r) = m.setup else { return XCTFail("adopted without evidence") }
        XCTAssertTrue(r.stillBroken)
        XCTAssertEqual(seen.verified, ["/x/briglia"])
    }
}
