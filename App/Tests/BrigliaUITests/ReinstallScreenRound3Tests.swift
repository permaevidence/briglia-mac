import XCTest
import HostKit
import StarterCore
@testable import BrigliaUI

/// B2a review round 3, findings 3 and 4: an adoption attempt is bound to the evidence it began with, and only an
/// adoption of the verified install opens the next step.
extension ReinstallScreenTests {
    private func verified(_ seen: Seen) async throws -> AppModel {
        seen.found = [try candidate("0.2.80", at: "/x/briglia")]
        seen.evidence = .oneRelease(version: "0.2.80", fingerprint: fingerprint("/x/briglia"))
        seen.starterCandidates = [try candidate("0.2.80", at: "/a/briglia"), try candidate("0.2.80", at: "/x/briglia")]
        seen.fingerprintNow = fingerprint("/x/briglia")
        let m = model(seen, reason: .interference)
        m.setup(.checkAgain)
        await waitUntil { if case .reinstall = m.setup { return false }; return true }
        m.setup(.understood(true))
        return m
    }

    /// Finding 3: two attempts on their way (Next, Back, Next); one finds the install changed and asks for the evidence
    /// again. The other's discovery answer, coming afterwards, adopts nothing.
    func testAnAdoptionAttemptGivenUpAdoptsNothingWhenItsAnswerComes() async throws {
        let seen = Seen()
        let m = try await verified(seen)
        seen.holdFind = true
        m.setup(.next)                                       // the first attempt, waiting for the starter
        m.setup(.back)                                       // a new look; the first attempt is given up
        await waitUntil { if case .fullAccess(.installed, _) = m.setup { return true }; return false }
        m.setup(.understood(true))
        m.setup(.next)                                       // the second attempt
        XCTAssertEqual(seen.heldFinds.count, 2)
        // The second one's answer: the install changed since its evidence; back to the reinstall screen.
        seen.fingerprintNow = fingerprint("/x/briglia", "briglia|file|changed|2")
        seen.heldFinds.removeLast()(HostReply(code: "ok", candidates: seen.starterCandidates))
        await waitUntil { if case .reinstall = m.setup { return true }; return false }
        // The first one's answer comes now: nothing is adopted.
        seen.heldFinds.removeFirst()(HostReply(code: "ok", candidates: seen.starterCandidates))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(seen.requests.contains { if case .adopt = $0 { return true }; return false }, "no adoption from a given-up attempt")
        guard case .reinstall = m.setup else { return XCTFail("left the reinstall screen") }
    }

    /// Finding 4: the starter keeps another install it had adopted (a restored record) and refuses the verified one: that
    /// other adoption never counts (round 4: the screen goes back to the reinstall screen), nothing is recorded, and only
    /// an adoption of the verified install, by this app's own request, counts.
    func testAnotherInstallsAdoptionDoesNotOpenThePermissionsStep() async throws {
        let seen = Seen()
        let m = try await verified(seen)
        seen.adoptReply = HostReply(code: "refused", refusal: "another_owner", refusalDetail: "adopted")
        var other = Screenshots.snap(view: "off", desired: "stopped")
        other.adoption = .init(executable: "/a/briglia", dataRoot: "/a/data", hostedConsent: true, hostedEstablished: false,
                               permissionsPassed: nil, cliVersion: "0.2.80")
        m.snapshot = other
        m.setup(.next)
        await waitUntil { if case .reinstall = m.setup { return true }; return false }
        XCTAssertFalse(m.adoptionCounts, "an adoption of another path is not the verified install's")
        XCTAssertFalse(seen.requests.contains { if case .setPermissionsFor = $0 { return true }; return false }, "nothing recorded")
        // The verified install adopted by this app's own request (Check again, then Next), and the starter's record naming
        // it: then it counts.
        var mine = other
        mine.adoption?.executable = "/x/briglia"
        seen.adoptReply = HostReply(code: "ok")
        m.snapshot = mine
        m.setup(.checkAgain)
        await waitUntil { if case .fullAccess(.installed, _) = m.setup { return true }; return false }
        m.setup(.understood(true))
        m.setup(.next)
        await waitUntil { m.adoptionCounts }
        XCTAssertTrue(m.adoptionCounts)
    }
}

/// B2a review round 4: the starter keeps another install it adopted; nothing is tried again by itself, and the decision
/// on permissions is bound to the verified install.
extension ReinstallScreenTests {
    func testAnotherAdoptionSendsTheScreenBackAndNothingIsTriedAgain() async throws {
        let seen = Seen()
        seen.found = [try candidate("0.2.80", at: "/x/briglia")]
        seen.evidence = .oneRelease(version: "0.2.80", fingerprint: fingerprint("/x/briglia"))
        seen.starterCandidates = [try candidate("0.2.80", at: "/a/briglia"), try candidate("0.2.80", at: "/x/briglia")]
        seen.fingerprintNow = fingerprint("/x/briglia")
        seen.adoptReply = HostReply(code: "refused", refusal: "another_owner", refusalDetail: "adopted")
        let m = model(seen, reason: .interference)
        m.setup(.checkAgain)
        await waitUntil { if case .reinstall = m.setup { return false }; return true }
        var other = Screenshots.snap(view: "off", desired: "stopped")
        other.adoption = .init(executable: "/a/briglia", dataRoot: "/a/data", hostedConsent: true, hostedEstablished: false,
                               permissionsPassed: nil, cliVersion: "0.2.80")
        m.snapshot = other
        m.setup(.understood(true))
        m.setup(.next)
        await waitUntil { if case .reinstall = m.setup { return true }; return false }
        guard case .reinstall(let r) = m.setup else { return XCTFail("not sent back") }
        XCTAssertTrue(r.stillBroken)
        let finds = seen.requests.filter { $0 == .findBriglia }.count
        // The window's own timer: its ticks run the setup step (round 5, test note), and none asks the starter to look.
        m.onboarding.warningAccepted = Onboarding.warningVersion
        m.setupWindow(visible: true)
        for _ in 0..<3 {
            m.poll()
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(seen.requests.filter { $0 == .findBriglia }.count, finds, "no discovery by itself")
    }

    func testThePermissionsDecisionIsBoundToTheVerifiedInstall() async throws {
        let seen = Seen()
        seen.found = [try candidate("0.2.80", at: "/x/briglia")]
        seen.evidence = .oneRelease(version: "0.2.80", fingerprint: fingerprint("/x/briglia"))
        seen.starterCandidates = [try candidate("0.2.80", at: "/x/briglia")]
        seen.fingerprintNow = fingerprint("/x/briglia")
        let m = model(seen, reason: .interference)
        m.setup(.checkAgain)
        await waitUntil { if case .reinstall = m.setup { return false }; return true }
        var mine = Screenshots.snap(view: "off", desired: "stopped")
        mine.adoption = .init(executable: "/x/briglia", dataRoot: "/x/data", hostedConsent: true, hostedEstablished: false,
                              permissionsPassed: nil, cliVersion: "0.2.80")
        m.snapshot = mine
        m.setup(.understood(true))
        m.setup(.next)
        await waitUntil { m.adoptionCounts }
        guard case .permissions = m.setup else { return XCTFail("not on the permissions step") }
        m.setup(.next)
        await waitUntil { seen.requests.contains { if case .setPermissionsFor = $0 { return true }; return false } }
        let sent = seen.requests.compactMap { r -> String? in if case .setPermissionsFor(_, let a) = r { return a }; return nil }.first
        XCTAssertEqual(sent, AdoptionDigest.of("/x/briglia"), "for the verified install, by its digest")
    }

    /// Round 5, finding 2: without interference (no verified install), the decision is bound to the install the window
    /// shows; a reply whose adoption names another install does not move on.
    func testAnOrdinaryPermissionsDecisionIsBoundToTheShownInstall() async throws {
        let seen = Seen()
        seen.found = [try candidate("0.2.80", at: "/b/briglia")]
        seen.starterCandidates = [try candidate("0.2.80", at: "/b/briglia")]
        let m = model(seen)
        m.setup(.checkAgain)
        await waitUntil { if case .fullAccess = m.setup { return true }; return false }
        XCTAssertNil(m.verifiedCLI, "the ordinary repair path: no evidence taken")
        var shown = Screenshots.snap(view: "off", desired: "stopped")
        shown.adoption = .init(executable: "/b/briglia", dataRoot: "/b/data", hostedConsent: true, hostedEstablished: false,
                               permissionsPassed: nil, cliVersion: "0.2.80")
        m.snapshot = shown
        m.setup(.understood(true))
        m.setup(.next)
        await waitUntil { if case .permissions = m.setup { return true }; return false }
        guard case .permissions = m.setup else { return XCTFail("not on the permissions step") }
        // The starter answers "ok" with a snapshot whose adoption is another install (a record restored meanwhile).
        var other = shown
        other.adoption?.executable = "/a/briglia"
        seen.permissionsReply = HostReply(code: "ok", snapshot: other)
        m.setup(.next)
        await waitUntil { seen.requests.contains { if case .setPermissionsFor = $0 { return true }; return false } }
        let sent = seen.requests.compactMap { r -> String? in if case .setPermissionsFor(_, let a) = r { return a }; return nil }.first
        XCTAssertEqual(sent, AdoptionDigest.of("/b/briglia"), "for the install the window shows, by its digest")
        try await Task.sleep(nanoseconds: 100_000_000)
        guard case .permissions(let p) = m.setup else { return XCTFail("moved on for another install's record") }
        XCTAssertEqual(p.problem, "could_not_save")
    }
}
