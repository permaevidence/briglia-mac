import XCTest
import CryptoKit
@testable import HostKit

/// Beta B design §8.2–§8.5, §18 N6–N7, §19: the update checks against a made-up authority, with keys made for each test.
/// Nothing here reaches the network or the real support folder.
final class UpdateCheckTests: XCTestCase {
    // MARK: keys, time, the made-up authority

    struct Signer {
        let key = Curve25519.Signing.PrivateKey()
        let prefix: String
        var id: String { "\(prefix)-\(key.publicKey.rawRepresentation.hex.prefix(16))" }
        var update: UpdateKey { UpdateKey(keyID: id, publicKeyHex: key.publicKey.rawRepresentation.hex)! }
        func sign(_ payload: Data, channel: String) -> Data { try! UpdateEnvelope.sign(payload, channel: channel, keyID: id, with: key) }
        var entry: [String: Any] { ["key_id": id, "public_key": key.publicKey.rawRepresentation.hex, "status": "active"] }
        var retiredEntry: [String: Any] { ["key_id": id, "public_key": key.publicKey.rawRepresentation.hex, "status": "retired"] }
    }

    /// A clock for the checker, moved by the made-up authority while it answers.
    final class Clocks: @unchecked Sendable {
        private let lock = NSLock()
        private var _wall = UpdateCheckTests.t0
        private var _mono = 5_000.0
        var wall: Date { get { lock.lock(); defer { lock.unlock() }; return _wall } set { lock.lock(); _wall = newValue; lock.unlock() } }
        var mono: Double { get { lock.lock(); defer { lock.unlock() }; return _mono } set { lock.lock(); _mono = newValue; lock.unlock() } }
    }

    static let t0 = Date(timeIntervalSince1970: 1_796_650_000)
    static let published = t0.addingTimeInterval(-5 * 3600)
    static let authority = URL(string: "https://authority.test")!
    static let manifestURL = URL(string: "https://github.com/permaevidence/briglia-mac/releases/latest/download/macapp-manifest.sig.json")!
    static let prefix = "https://github.com/permaevidence/briglia-mac/releases/download/v{version}/"

    /// The authority and the manifest host, made up: what each read returns, and every request it got.
    final class World: UpdateTransport, @unchecked Sendable {
        struct Request { let method: String; let url: URL; let hosts: Set<String>; let body: Data? }
        private let lock = NSLock()
        var states: [String: Data] = [:]
        var stateStatus: [String: Int] = [:]
        var manifest: Data?
        /// The answer to an eligibility request (its JSON), as an envelope; nil answers 503.
        var answer: (([String: Any]) -> Data?)?
        /// Runs while the eligibility request is out (a commit lands, the clock moves).
        var duringPost: (() -> Void)?
        private var _requests: [Request] = []
        var requests: [Request] { lock.lock(); defer { lock.unlock() }; return _requests }
        func note(_ r: Request) { lock.lock(); _requests.append(r); lock.unlock() }

        /// Release artifacts by address; a download of anything else is unreachable.
        var artifacts: [URL: Data] = [:]

        /// Runs as a download starts (a test moves folders under it).
        var duringDownload: (() -> Void)?

        func download(_ url: URL, to target: DownloadTarget, maxBytes: Int64, redirectHosts: Set<String>) async -> Result<UpdateDownload, UpdateHTTPFailure> {
            note(Request(method: "DOWNLOAD", url: url, hosts: redirectHosts, body: nil))
            guard let body = artifacts[url] else { return .failure(.unreachable) }
            duringDownload?()
            guard let sink = DownloadSink(target: target, limit: maxBytes) else { return .failure(.file) }
            guard sink.append(body) else { sink.abandon(); return .failure(sink.writeFailed ? .file : .tooLarge) }
            guard let done = sink.finish() else { return .failure(.file) }
            return .success(done)
        }

        func get(_ url: URL, maxBytes: Int, redirectHosts: Set<String>) async -> Result<UpdateHTTPResponse, UpdateHTTPFailure> {
            note(Request(method: "GET", url: url, hosts: redirectHosts, body: nil))
            if url == UpdateCheckTests.manifestURL {
                guard let manifest else { return .success(UpdateHTTPResponse(status: 404, body: Data())) }
                return .success(UpdateHTTPResponse(status: 200, body: manifest))
            }
            let parts = url.pathComponents
            guard parts.count == 4, parts[1] == "v1", parts[2] == "state" else { return .failure(.unreachable) }
            if let status = stateStatus[parts[3]] { return .success(UpdateHTTPResponse(status: status, body: Data())) }
            guard let body = states[parts[3]] else { return .success(UpdateHTTPResponse(status: 404, body: Data(#"{"error":"no_state"}"#.utf8))) }
            return .success(UpdateHTTPResponse(status: 200, body: body))
        }

        func post(_ url: URL, json body: Data, maxBytes: Int) async -> Result<UpdateHTTPResponse, UpdateHTTPFailure> {
            note(Request(method: "POST", url: url, hosts: [], body: body))
            duringPost?()
            guard let request = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  let envelope = answer?(request) else { return .success(UpdateHTTPResponse(status: 503, body: Data())) }
            return .success(UpdateHTTPResponse(status: 200, body: envelope))
        }
    }

    var release = Signer(prefix: "briglia-mac-release-v1")
    var answerKey = Signer(prefix: "briglia-update-authority-v1")
    let clocks = Clocks()

    func policy(keys: [UpdateKey]? = nil, buildSequence: Int = 1, buildVersion: String = "1.0.1", stateFloor: Int = 1) -> UpdatePolicy {
        UpdatePolicy(product: "briglia-mac", manifestChannel: "briglia-mac", releaseKeys: keys ?? [release.update], authority: Self.authority,
                     manifestURL: Self.manifestURL, artifactPrefixTemplate: Self.prefix, stateFloor: stateFloor, buildSequence: buildSequence,
                     buildVersion: buildVersion, teamID: "D3NH2BPWCU", bundleID: "com.permaevidence.briglia.mac",
                     starterID: "com.permaevidence.briglia.mac.host")
    }

    func checker(_ world: World, records: UpdateRecordsAccess = UpdateRecordsMemory(), policy p: UpdatePolicy? = nil) -> UpdateChecker {
        var c = UpdateChecker(policy: p ?? policy(), transport: world, records: records)
        let clocks = self.clocks
        c.wallClock = { clocks.wall }
        c.monotonic = { clocks.mono }
        c.macOS = MacOSVersion(major: 15, minor: 2, patch: 0)
        return c
    }

    static func time(_ d: Date) -> String { JSONValue.timeText(d) }
    static func cd(_ n: Int) -> String { String(format: "%040x", n) }

    /// A manifest for release `sequence` (version 1.0.<sequence>) and its signed envelope; `change` edits its JSON first.
    func manifest(_ sequence: Int, change: (inout [String: Any]) -> Void = { _ in }) -> (envelope: Data, digest: String, app: String, starter: String) {
        let version = "1.0.\(sequence)"
        let base = Self.prefix.replacingOccurrences(of: "{version}", with: version)
        var m: [String: Any] = [
            "schema": 1, "channel": "briglia-mac", "sequence": sequence, "version": version, "published": Self.time(Self.published),
            "expires": Self.time(Self.t0.addingTimeInterval(30 * 86_400)),
            "platforms": ["macos-arm64-zip": ["url": base + "Briglia-\(version).zip", "sha256": String(repeating: "a", count: 64), "size": 12_345_678],
                          "macos-arm64-dmg": ["url": base + "Briglia-\(version).dmg", "sha256": String(repeating: "b", count: 64), "size": 23_456_789]],
            "team_id": "D3NH2BPWCU", "bundle_id": "com.permaevidence.briglia.mac", "starter_id": "com.permaevidence.briglia.mac.host",
            "app_cdhash": Self.cd(1000 + sequence), "starter_cdhash": Self.cd(2000 + sequence), "min_macos": "14.0", "host_api": 1,
        ]
        change(&m)
        let payload = try! JSONSerialization.data(withJSONObject: m, options: [.sortedKeys])
        return (release.sign(payload, channel: "briglia-mac"), payload.sha256Hex, m["app_cdhash"] as! String, m["starter_cdhash"] as! String)
    }

    /// A promotion for `sequence`, its digest that of `manifest(sequence)` unless given.
    func promotion(_ sequence: Int, digest: String? = nil) -> [String: Any] {
        let m = manifest(sequence)
        return ["sequence": sequence, "manifest_sha256": digest ?? m.digest, "app_cdhash": m.app, "starter_cdhash": m.starter]
    }

    func stateJSON(product: String = "briglia-mac", sequence: Int, promoted: [[String: Any]] = [], current: [String: Any]? = nil,
                   currentNewest: Bool = true, withdrawn: [[String: Any]] = [], keys: [[String: Any]]? = nil,
                   previous: String? = nil, next: String? = nil, highest: Int? = nil) -> [String: Any] {
        var cur: Any = NSNull()
        if let current { cur = current } else if currentNewest, let last = promoted.last,
                                                !withdrawn.contains(where: { ($0["manifest_sha256"] as! String) == (last["manifest_sha256"] as! String) }) {
            let seq = last["sequence"] as! Int
            cur = ["manifest_sha256": last["manifest_sha256"]!, "sequence": seq, "version": "1.0.\(seq)", "published": Self.time(Self.published)]
        }
        return ["schema": 1, "product": product, "sequence": sequence, "issued": Self.time(Self.published), "current": cur,
                "highest_promoted_sequence": highest ?? ((promoted.last?["sequence"] as? Int) ?? 0), "promoted": promoted, "withdrawn": withdrawn,
                "authority_keys": keys ?? [answerKey.entry], "previous_product": previous as Any? ?? NSNull(), "next_product": next as Any? ?? NSNull()]
    }

    func signState(_ s: [String: Any], by signer: Signer? = nil) -> Data {
        let payload = try! JSONSerialization.data(withJSONObject: s, options: [.sortedKeys])
        return (signer ?? release).sign(payload, channel: UpdateEnvelope.stateChannel)
    }

    /// The authority's answer to `request` (its own rules, `authority.js` `eligibility`), signed with `by`.
    func answer(_ request: [String: Any], stateSequence: Int, reason: String = "ok", by signer: Signer? = nil,
                change: (inout [String: Any]) -> Void = { _ in }) -> Data {
        var a: [String: Any] = [
            "schema": 1, "product": request["product"]!, "kind": request["kind"]!, "manifest_sha256": request["manifest_sha256"]!,
            "sequence": request["sequence"]!, "version": request["version"]!, "nonce": request["nonce"]!,
            "client_bundle_id": (request["client"] as! [String: Any])["bundle_id"]!, "state_sequence": stateSequence,
            "eligible": reason == "ok", "reason": reason,
            "published": ["ok", "too_new"].contains(reason) ? Self.time(Self.published) : NSNull(),
            "eligible_at": ["ok", "too_new"].contains(reason) ? Self.time(Self.published.addingTimeInterval(4 * 3600)) : NSNull(),
            "issued_at": Self.time(Self.t0), "expires_at": Self.time(Self.t0.addingTimeInterval(300)),
        ]
        change(&a)
        let payload = try! JSONSerialization.data(withJSONObject: a, options: [.sortedKeys])
        return (signer ?? answerKey).sign(payload, channel: UpdateEnvelope.answerChannel)
    }

    /// One product with releases 1 and 2 promoted, 2 current; this build is release 1.
    func oneProduct(_ world: World, stateSequence: Int = 5) {
        world.states["briglia-mac"] = signState(stateJSON(sequence: stateSequence, promoted: [promotion(1), promotion(2)]))
        world.manifest = manifest(2).envelope
        world.answer = { self.answer($0, stateSequence: stateSequence) }
    }

    func offer(_ r: UpdateCheckReport, file: StaticString = #filePath, line: UInt = #line) -> UpdateOffer? {
        guard case .offer(let o) = r.outcome else { XCTFail("no offer: \(r.outcome)", file: file, line: line); return nil }
        return o
    }

    func failure(_ r: UpdateCheckReport) -> String? {
        if case .couldNotCheck(let f) = r.outcome { return f.code }
        return nil
    }

    // MARK: the whole check

    func testACurrentNewerEligibleReleaseIsOfferedAndEachReadIsAsTheDesignSays() async throws {
        let world = World()
        oneProduct(world)
        let report = await checker(world).check()
        let o = try XCTUnwrap(offer(report))
        XCTAssertEqual(o.manifest.version, "1.0.2")
        XCTAssertEqual(o.manifest.digest, manifest(2).digest)
        XCTAssertEqual(o.product, "briglia-mac")
        XCTAssertEqual(o.stateSequence, 5)
        XCTAssertEqual(o.decideBefore, clocks.mono + 300, "five minutes from sending the request, on the monotonic clock")
        XCTAssertFalse(report.clockBehind)
        let r = world.requests
        XCTAssertEqual(r.map(\.method), ["GET", "GET", "POST"])
        XCTAssertEqual(r[0].url.absoluteString, "https://authority.test/v1/state/briglia-mac")
        XCTAssertTrue(r[0].hosts.isEmpty, "the authority's reads never follow a redirect")
        XCTAssertEqual(r[1].hosts, UpdatePolicy.githubRedirectHosts, "the manifest's read only to GitHub's download hosts")
        XCTAssertEqual(r[2].url.absoluteString, "https://authority.test/v1/eligibility?product=briglia-mac")
        let body = try XCTUnwrap(r[2].body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(Set(body.keys), ["product", "kind", "manifest_sha256", "sequence", "version", "nonce", "client"])
        XCTAssertEqual(body["kind"] as? String, "update")
        XCTAssertTrue(UpdateChecker.isCanonicalNonce(body["nonce"] as? String ?? ""), "32 random bytes, base64url")
        // A second check asks with a new nonce.
        _ = await checker(world).check()
        let nonces = world.requests.filter { $0.method == "POST" }.compactMap { ($0.body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["nonce"] as? String }
        XCTAssertEqual(Set(nonces).count, 2)
    }

    func testABuildWithoutAReleaseKeyAsksNothing() async {
        let world = World()
        oneProduct(world)
        let report = await checker(world, policy: policy(keys: [])).check()
        XCTAssertEqual(failure(report), "no_release_key")
        XCTAssertTrue(world.requests.isEmpty)
        XCTAssertNil(UpdatePolicy.release.releaseKeys.first, "the release build has no key until B8: every check fails closed")
    }

    func testOnlyANewerReleaseIsOfferedAndNothingElseIsAsked() async {
        // The floor: a build with a higher sequence has run here.
        let world = World()
        oneProduct(world)
        let records = UpdateRecordsMemory()
        records.set { $0.releaseFloor = 2 }
        let report = await checker(world, records: records).check()
        XCTAssertEqual(report.outcome, .upToDate)
        XCTAssertEqual(world.requests.map(\.method), ["GET"], "no manifest, no question")
        // This build is already release 2.
        let w2 = World()
        oneProduct(w2)
        let report1 = await checker(w2, policy: policy(buildSequence: 2, buildVersion: "1.0.2")).check()
        XCTAssertEqual(report1.outcome, .upToDate)
        // A higher sequence that is not a newer version.
        let w3 = World()
        oneProduct(w3)
        let report2 = await checker(w3, policy: policy(buildVersion: "1.0.9")).check()
        XCTAssertEqual(report2.outcome, .upToDate)
        // A release this Mac cannot run.
        let w4 = World()
        oneProduct(w4)
        w4.manifest = manifest(2) { $0["min_macos"] = "16.0" }.envelope
        w4.states["briglia-mac"] = signState(stateJSON(sequence: 5, promoted: [promotion(1), ["sequence": 2, "manifest_sha256": manifest(2) { $0["min_macos"] = "16.0" }.digest,
                                                                                               "app_cdhash": Self.cd(1002), "starter_cdhash": Self.cd(2002)]]))
        let report3 = await checker(w4).check()
        XCTAssertEqual(report3.outcome, .upToDate)
        XCTAssertFalse(w4.requests.contains { $0.method == "POST" })
    }

    func testNoteRunningRaisesTheReleaseFloorOnly() {
        let records = UpdateRecordsMemory()
        records.set { $0.releaseFloor = 9 }
        XCTAssertTrue(checker(World(), records: records, policy: policy(buildSequence: 4)).noteRunning())
        XCTAssertEqual(records.records.releaseFloor, 9, "never lowered")
        XCTAssertTrue(checker(World(), records: records, policy: policy(buildSequence: 12)).noteRunning())
        XCTAssertEqual(records.records.releaseFloor, 12)
    }

    // MARK: the state

    func testAStateBelowThisMacsFloorIsRefused() async {
        let world = World()
        oneProduct(world, stateSequence: 5)
        let records = UpdateRecordsMemory()
        records.set { $0.stateFloors["briglia-mac"] = 6 }
        let report = await checker(world, records: records).check()
        XCTAssertEqual(failure(report), "floor:briglia-mac")
        XCTAssertFalse(world.requests.contains { $0.method == "POST" })
        // The build's own compiled-in floor holds on a fresh Mac too.
        let fresh = World()
        oneProduct(fresh, stateSequence: 5)
        let report4 = await checker(fresh, policy: policy(stateFloor: 7)).check()
        XCTAssertEqual(failure(report4), "floor:briglia-mac")
    }

    func testFloorsAndRetirementsAreStoredOnlyUpwards() async {
        let world = World()
        let old = answerKey
        answerKey = Signer(prefix: "briglia-update-authority-v1")
        world.states["briglia-mac"] = signState(stateJSON(sequence: 8, promoted: [promotion(1), promotion(2)], keys: [old.retiredEntry, answerKey.entry]))
        world.manifest = manifest(2).envelope
        world.answer = { self.answer($0, stateSequence: 8) }
        let records = UpdateRecordsMemory()
        _ = await checker(world, records: records).check()
        XCTAssertEqual(records.records.stateFloors["briglia-mac"], 8)
        XCTAssertEqual(records.records.retiredKeys, [UpdateRecords.RetiredKey(product: "briglia-mac", keyID: old.id, publicKeyHex: old.key.publicKey.rawRepresentation.hex)])
        // An older state now: refused, and nothing lowered.
        world.states["briglia-mac"] = signState(stateJSON(sequence: 7, promoted: [promotion(1), promotion(2)], keys: [answerKey.entry]))
        let report5 = await checker(world, records: records).check()
        XCTAssertEqual(failure(report5), "floor:briglia-mac")
        XCTAssertEqual(records.records.stateFloors["briglia-mac"], 8)
        XCTAssertEqual(records.records.retiredKeys.count, 1)
    }

    /// §18 N6: another check raised the floor while this one fetched: its older state is refused at the commit.
    func testAFloorRaisedMeanwhileRefusesTheOlderState() async {
        let world = World()
        oneProduct(world, stateSequence: 5)
        let records = UpdateRecordsMemory()
        records.beforeChange = { r, n in if n == 2 { r.stateFloors["briglia-mac"] = 6 } }     // the commit's read
        let report = await checker(world, records: records).check()
        XCTAssertEqual(failure(report), "floor:briglia-mac")
        XCTAssertEqual(records.records.stateFloors["briglia-mac"], 6, "the other check's floor stays")
        XCTAssertFalse(world.requests.contains { $0.method == "POST" })
    }

    func testRecordsThatCannotBeReadOrStoredFailClosed() async {
        let world = World()
        oneProduct(world)
        let records = UpdateRecordsMemory()
        records.failing = true
        let report6 = await checker(world, records: records).check()
        XCTAssertEqual(failure(report6), "records")
        XCTAssertTrue(world.requests.isEmpty)
    }

    func testAStateSignedOtherwiseOrForAnotherProductIsRefused() async {
        // Signed with another key.
        let world = World()
        oneProduct(world)
        world.states["briglia-mac"] = signState(stateJSON(sequence: 5, promoted: [promotion(1), promotion(2)]), by: Signer(prefix: "briglia-mac-release-v1"))
        let report7 = await checker(world).check()
        XCTAssertEqual(failure(report7), "envelope:state:unknown_key")
        // Signed by the release key on the answer channel.
        let payload = try! JSONSerialization.data(withJSONObject: stateJSON(sequence: 5, promoted: [promotion(1), promotion(2)]))
        world.states["briglia-mac"] = release.sign(payload, channel: UpdateEnvelope.answerChannel)
        let report8 = await checker(world).check()
        XCTAssertEqual(failure(report8), "envelope:state:wrong_channel")
        // Another product's state served under this one's name.
        world.states["briglia-mac"] = signState(stateJSON(product: "briglia-mac-staging", sequence: 5, promoted: [promotion(1), promotion(2)]))
        let report9 = await checker(world).check()
        XCTAssertEqual(failure(report9), "state:product")
        // Not served at all.
        world.states["briglia-mac"] = nil
        let report10 = await checker(world).check()
        XCTAssertEqual(failure(report10), "network:state_404")
    }

    func testTheStateIsReadAsStrictlyAsTheAuthorityWroteIt() async {
        let world = World()
        oneProduct(world)
        func check(_ s: [String: Any]) async -> String? {
            world.states["briglia-mac"] = signState(s)
            return failure(await checker(world).check())
        }
        var extra = stateJSON(sequence: 5, promoted: [promotion(1), promotion(2)])
        extra["extra"] = 1
        let r1 = await check(extra)
        XCTAssertEqual(r1, "state:fields")
        let r2 = await check(stateJSON(sequence: 5, promoted: [promotion(2), promotion(1)]))
        XCTAssertEqual(r2, "state:promoted_order")
        let r3 = await check(stateJSON(sequence: 5, promoted: [promotion(1), promotion(2, digest: manifest(1).digest)]))
        XCTAssertEqual(r3, "state:promoted_digest_repeated")
        // `current` must be the newest promotion.
        let p1 = promotion(1)
        let r4 = await check(stateJSON(sequence: 5, promoted: [p1, promotion(2)],
                                       current: ["manifest_sha256": p1["manifest_sha256"]!, "sequence": 1, "version": "1.0.1", "published": Self.time(Self.published)]))
        XCTAssertEqual(r4, "state:current_not_newest")
        // No active authority key.
        let r5 = await check(stateJSON(sequence: 5, promoted: [promotion(1), promotion(2)], keys: [answerKey.retiredEntry]))
        XCTAssertEqual(r5, "state:no_active_key")
        // A boolean where a number goes.
        var flag = stateJSON(sequence: 5, promoted: [promotion(1), promotion(2)])
        flag["schema"] = true
        let r6 = await check(flag)
        XCTAssertEqual(r6, "state:schema")
    }

    /// §8.5, §18 N6: a release the state lists as withdrawn anywhere in the chain is never offered.
    func testAWithdrawalAnywhereInTheChainIsRefused() async {
        let world = World()
        let p2 = promotion(2)
        // The first product withdrew release 2 and closed; the successor (wrongly) makes it current again.
        world.states["briglia-mac"] = signState(stateJSON(sequence: 9, promoted: [promotion(1), p2],
                                                          withdrawn: [["version": "1.0.2", "sequence": 2, "manifest_sha256": p2["manifest_sha256"]!, "reason": "bad build"]],
                                                          next: "briglia-mac-g2"))
        world.states["briglia-mac-g2"] = signState(stateJSON(product: "briglia-mac-g2", sequence: 1, promoted: [p2], previous: "briglia-mac", highest: 2))
        world.manifest = manifest(2).envelope
        world.answer = { self.answer($0, stateSequence: 1) }
        let report = await checker(world).check()
        XCTAssertEqual(failure(report), "state:current_withdrawn")
        XCTAssertFalse(world.requests.contains { $0.method == "POST" })
    }

    // MARK: the chain (§19)

    func testTheChainIsFollowedToTheLastProductWhichAnswers() async throws {
        let world = World()
        world.states["briglia-mac"] = signState(stateJSON(sequence: 3, promoted: [promotion(1)], next: "briglia-mac-g2"))
        world.states["briglia-mac-g2"] = signState(stateJSON(product: "briglia-mac-g2", sequence: 2, promoted: [promotion(2)], previous: "briglia-mac", highest: 2))
        world.manifest = manifest(2).envelope
        world.answer = { self.answer($0, stateSequence: 2) }
        let records = UpdateRecordsMemory()
        let report11 = await checker(world, records: records).check()
        let o = try XCTUnwrap(offer(report11))
        XCTAssertEqual(o.product, "briglia-mac-g2")
        XCTAssertEqual(world.requests.last?.url.absoluteString, "https://authority.test/v1/eligibility?product=briglia-mac-g2")
        XCTAssertEqual(records.records.stateFloors, ["briglia-mac": 3, "briglia-mac-g2": 2], "each product its own floor")
    }

    func testTheChainRefusesAWrongLinkACycleAndTooManySteps() async {
        // The successor does not name the product it was reached from.
        let w1 = World()
        w1.states["briglia-mac"] = signState(stateJSON(sequence: 3, promoted: [promotion(1)], next: "briglia-mac-g2"))
        w1.states["briglia-mac-g2"] = signState(stateJSON(product: "briglia-mac-g2", sequence: 2, promoted: [promotion(2)], previous: "briglia-mac-other", highest: 2))
        let report12 = await checker(w1).check()
        XCTAssertEqual(failure(report12), "chain:previous_product")
        // A cycle.
        let w2 = World()
        w2.states["briglia-mac"] = signState(stateJSON(sequence: 3, promoted: [promotion(1)], previous: "briglia-mac-g2", next: "briglia-mac-g2"))
        w2.states["briglia-mac-g2"] = signState(stateJSON(product: "briglia-mac-g2", sequence: 2, promoted: [promotion(2)], previous: "briglia-mac",
                                                          next: "briglia-mac", highest: 2))
        let report13 = await checker(w2).check()
        XCTAssertEqual(failure(report13), "chain:cycle")
        // 33 products, each closed: one more step than the limit.
        let w3 = World()
        let names = ["briglia-mac"] + (2 ... 34).map { "briglia-mac-g\($0)" }
        for (i, name) in names.enumerated() {
            w3.states[name] = signState(stateJSON(product: name, sequence: 1, previous: i == 0 ? nil : names[i - 1], next: names[i + 1 < names.count ? i + 1 : i - 1]))
        }
        let report14 = await checker(w3).check()
        XCTAssertEqual(failure(report14), "chain:too_long")
        XCTAssertEqual(w3.requests.count, UpdateChecker.chainLimit + 1, "at most 32 steps")
    }

    // MARK: the manifest

    func testTheManifestMustBeExactlyTheCurrentReleaseAndThisApps() async {
        func check(_ change: (inout [String: Any]) -> Void, keepDigest: Bool = false) async -> String? {
            let world = World()
            let changed = manifest(2, change: change)
            let digest = keepDigest ? manifest(2).digest : changed.digest
            world.states["briglia-mac"] = signState(stateJSON(sequence: 5, promoted: [promotion(1), ["sequence": 2, "manifest_sha256": digest,
                                                                                                          "app_cdhash": Self.cd(1002), "starter_cdhash": Self.cd(2002)]]))
            world.manifest = changed.envelope
            world.answer = { self.answer($0, stateSequence: 5) }
            return failure(await checker(world).check())
        }
        let notCurrent = await check({ $0["host_api"] = 2 }, keepDigest: true)
        XCTAssertEqual(notCurrent, "manifest:not_current", "another manifest than the one the state names")
        let identity = await check({ $0["app_cdhash"] = Self.cd(7) })
        XCTAssertEqual(identity, "manifest:identity", "the identities the promotion records")
        let team = await check({ $0["team_id"] = "AAAAAAAAAA" })
        XCTAssertEqual(team, "manifest:team_id")
        let bundle = await check({ $0["bundle_id"] = "com.example.other" })
        XCTAssertEqual(bundle, "manifest:bundle_id")
        let outside = await check({
            var p = $0["platforms"] as! [String: Any]
            p["macos-arm64-zip"] = ["url": "https://example.com/Briglia-1.0.2.zip", "sha256": String(repeating: "a", count: 64), "size": 5]
            $0["platforms"] = p
        })
        XCTAssertEqual(outside, "manifest:platforms", "an artifact outside the release")
        let extra = await check({ $0["security"] = ["x": 1] })
        XCTAssertEqual(extra, "manifest:fields")
        let expired = await check({ $0["expires"] = Self.time(Self.t0.addingTimeInterval(-1)) })
        XCTAssertEqual(expired, "manifest:expired")
        // Signed for the wrong channel.
        let world = World()
        oneProduct(world)
        let payload = try! JSONSerialization.data(withJSONObject: [String: Any](), options: [])
        world.manifest = release.sign(payload, channel: "briglia-mac-staging")
        let report15 = await checker(world).check()
        XCTAssertEqual(failure(report15), "envelope:manifest:wrong_channel")
    }

    // MARK: the answer (§8.3 steps 2–4)

    func testTheAnswerMustEchoThisChecksRequestAndState() async {
        func check(_ change: @escaping (inout [String: Any]) -> Void) async -> String? {
            let world = World()
            oneProduct(world)
            world.answer = { self.answer($0, stateSequence: 5, change: change) }
            return failure(await checker(world).check())
        }
        let r1 = await check { $0["nonce"] = Data(repeating: 9, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: "") }
        XCTAssertEqual(r1, "answer:echo")
        let r2 = await check { $0["manifest_sha256"] = String(repeating: "c", count: 64) }
        XCTAssertEqual(r2, "answer:echo")
        let r3 = await check { $0["sequence"] = 3 }
        XCTAssertEqual(r3, "answer:echo")
        let r4 = await check { $0["client_bundle_id"] = "com.example.other" }
        XCTAssertEqual(r4, "answer:echo")
        let r5 = await check { $0["product"] = "briglia-mac-g2" }
        XCTAssertEqual(r5, "answer:echo")
        let r6 = await check { $0["eligible"] = true; $0["reason"] = "too_new" }
        XCTAssertEqual(r6, "answer:eligible_reason")
    }

    /// §18 N6: a withdrawal committed between this check's GET and its POST: the answer names the newer state.
    func testAStateChangeBetweenTheGetAndThePostRefusesTheAnswer() async {
        let world = World()
        oneProduct(world, stateSequence: 5)
        world.answer = { self.answer($0, stateSequence: 6) }
        let report16 = await checker(world).check()
        XCTAssertEqual(failure(report16), "answer:state_sequence")
        world.answer = { self.answer($0, stateSequence: 6, reason: "withdrawn") }
        let report17 = await checker(world).check()
        XCTAssertNotNil(failure(report17))
    }

    func testTheAnswerKeyMustBeActiveInTheStateFetchedNowAndNeverRetiredBefore() async {
        // Signed by a key the fetched state lists as retired (a fresh Mac that never saw it active).
        let world = World()
        let old = answerKey
        let new = Signer(prefix: "briglia-update-authority-v1")
        world.states["briglia-mac"] = signState(stateJSON(sequence: 5, promoted: [promotion(1), promotion(2)], keys: [old.retiredEntry, new.entry]))
        world.manifest = manifest(2).envelope
        world.answer = { self.answer($0, stateSequence: 5, by: old) }
        let report18 = await checker(world).check()
        XCTAssertEqual(failure(report18), "envelope:answer:unknown_key")
        // Signed by a key the state does not list at all.
        world.answer = { self.answer($0, stateSequence: 5, by: Signer(prefix: "briglia-update-authority-v1")) }
        let report19 = await checker(world).check()
        XCTAssertEqual(failure(report19), "envelope:answer:unknown_key")
        // A key this Mac stored as retired, which a state now lists as active again.
        let records = UpdateRecordsMemory()
        records.set { $0.retiredKeys = [UpdateRecords.RetiredKey(product: "briglia-mac", keyID: old.id, publicKeyHex: old.key.publicKey.rawRepresentation.hex)] }
        world.states["briglia-mac"] = signState(stateJSON(sequence: 6, promoted: [promotion(1), promotion(2)], keys: [old.entry]))
        world.answer = { self.answer($0, stateSequence: 6, by: old) }
        let report20 = await checker(world, records: records).check()
        XCTAssertEqual(failure(report20), "state:retired_key_active")
        XCTAssertNil(records.records.stateFloors["briglia-mac"], "nothing stored from a refused state")
    }

    func testAnAnswerOlderThanFiveMinutesDecidesNothing() async {
        let world = World()
        oneProduct(world)
        let clocks = self.clocks
        world.duringPost = { clocks.mono += 301 }
        let report21 = await checker(world).check()
        XCTAssertEqual(failure(report21), "answer:expired")
        // The answer's own validity may not exceed five minutes either.
        let w2 = World()
        oneProduct(w2)
        w2.answer = { self.answer($0, stateSequence: 5) { $0["expires_at"] = Self.time(Self.t0.addingTimeInterval(301)) } }
        let report22 = await checker(w2).check()
        XCTAssertEqual(failure(report22), "answer:validity")
    }

    func testTheWaitIsTheAuthoritysAndThisMacsClockOnlyDelays() async {
        // The authority says too new.
        let w1 = World()
        oneProduct(w1)
        w1.answer = { self.answer($0, stateSequence: 5, reason: "too_new") }
        let report23 = await checker(w1).check()
        XCTAssertEqual(report23.outcome, .waiting(eligibleAt: Self.published.addingTimeInterval(4 * 3600)))
        // Eligible by the authority's clock, but this Mac's clock is before `eligible_at`: no offer yet.
        let w2 = World()
        oneProduct(w2)
        clocks.wall = Self.published.addingTimeInterval(3 * 3600)
        let early = await checker(w2).check()
        XCTAssertEqual(early.outcome, .waiting(eligibleAt: Self.published.addingTimeInterval(4 * 3600)))
        // More than a day behind the authority: said so.
        clocks.wall = Self.t0.addingTimeInterval(-2 * 86_400)
        let behind = await checker(w2).check()
        XCTAssertTrue(behind.clockBehind)
        // A clock ahead never makes an offer early: the authority decides the wait.
        clocks.wall = Self.t0.addingTimeInterval(86_400)
        w2.answer = { self.answer($0, stateSequence: 5, reason: "too_new") }
        if case .offer = await checker(w2).check().outcome { XCTFail("offered before the authority's wait ended") }
    }

    func testAnUpdateClickIsBoundToItsRelease() async {
        let world = World()
        oneProduct(world)
        let bound = await checker(world).check(boundTo: manifest(2).digest)
        XCTAssertNotNil(offer(bound))
        let report24 = await checker(world).check(boundTo: String(repeating: "d", count: 64))
        XCTAssertEqual(failure(report24), "not_current")
        // Withdrawn and replaced by nothing: the click finds nothing to install.
        let p2 = promotion(2)
        world.states["briglia-mac"] = signState(stateJSON(sequence: 6, promoted: [promotion(1), p2], currentNewest: false,
                                                          withdrawn: [["version": "1.0.2", "sequence": 2, "manifest_sha256": p2["manifest_sha256"]!, "reason": "bad build"]]))
        let report25 = await checker(world).check(boundTo: manifest(2).digest)
        XCTAssertEqual(failure(report25), "not_current")
        let report26 = await checker(world).check()
        XCTAssertEqual(report26.outcome, .upToDate)
    }

    // MARK: the self check (§18 N7)

    func testTheSelfCheckFindsThisBuildAmongThePromotedAndRefusesAWithdrawnOne() async {
        let world = World()
        let p1 = promotion(1)
        world.states["briglia-mac"] = signState(stateJSON(sequence: 3, promoted: [p1, promotion(2)],
                                                          withdrawn: [["version": "1.0.1", "sequence": 1, "manifest_sha256": p1["manifest_sha256"]!, "reason": "bad build"]],
                                                          next: "briglia-mac-g2"))
        world.states["briglia-mac-g2"] = signState(stateJSON(product: "briglia-mac-g2", sequence: 2, promoted: [promotion(3)], previous: "briglia-mac", highest: 3))
        let c = checker(world)
        let promoted = await c.selfCheck(appCDHash: Self.cd(1002))
        XCTAssertEqual(promoted, .promoted)
        let later = await c.selfCheck(appCDHash: Self.cd(1003))
        XCTAssertEqual(later, .promoted)
        let withdrawn = await c.selfCheck(appCDHash: Self.cd(1001))
        XCTAssertEqual(withdrawn, .withdrawn)
        let candidate = await c.selfCheck(appCDHash: Self.cd(4242))
        XCTAssertEqual(candidate, .notPromoted, "a candidate before tap 2")
        world.states["briglia-mac-g2"] = nil
        let offline = await c.selfCheck(appCDHash: Self.cd(1002))
        XCTAssertEqual(offline, .couldNotCheck(.network("state_404")))
    }

    // MARK: the authority's own envelopes

    /// The update authority's own code made these (authority/tools/swift-fixtures.mjs): a closed product, its successor
    /// with the current release past its wait, the signed manifest, and the authority's answer for a fixed nonce.
    func testTheAuthoritysOwnEnvelopesVerifyHere() async throws {
        let f = UpdateAuthorityFixture.self
        let world = World()
        world.states[f.first] = Data(f.firstState.utf8)
        world.states[f.second] = Data(f.secondState.utf8)
        world.manifest = Data(f.manifest.utf8)
        let answer = Data(f.answer.utf8)
        world.answer = { _ in answer }
        let key = try XCTUnwrap(UpdateKey(keyID: f.releaseKeyID, publicKeyHex: f.releaseKeyHex))
        var c = checker(world, policy: policy(keys: [key], buildSequence: 1, buildVersion: f.buildVersion))
        c.nonce = { f.nonce }
        let issued = try XCTUnwrap(JSONValue.time(f.issuedAt))
        let clocks = self.clocks
        clocks.wall = issued.addingTimeInterval(1)
        c.wallClock = { clocks.wall }
        let report27 = await c.check()
        let o = try XCTUnwrap(offer(report27))
        XCTAssertEqual(o.product, f.second)
        XCTAssertEqual(o.manifest.digest, f.manifestDigest)
        XCTAssertEqual(o.manifest.version, "1.0.2")
    }

    // MARK: envelopes and the documents' shape

    func testEnvelopesAreReadStrictly() throws {
        let payload = Data(#"{"a":1}"#.utf8)
        let good = release.sign(payload, channel: "c")
        XCTAssertEqual(try UpdateEnvelope.authenticate(good, channel: "c", keys: [release.update]).get().payload, payload)
        var e = try XCTUnwrap(JSONSerialization.jsonObject(with: good) as? [String: Any])
        func with(_ change: (inout [String: Any]) -> Void) -> Data {
            var copy = e
            change(&copy)
            return try! JSONSerialization.data(withJSONObject: copy, options: [.sortedKeys])
        }
        func reason(_ d: Data) -> UpdateEnvelope.Failure? {
            if case .failure(let f) = UpdateEnvelope.authenticate(d, channel: "c", keys: [release.update]) { return f }
            return nil
        }
        XCTAssertEqual(reason(with { $0["extra"] = "x" }), .malformed)
        XCTAssertEqual(reason(with { $0["format"] = "other" }), .unsupportedFormat)
        XCTAssertEqual(reason(with { $0["channel"] = "d" }), .wrongChannel)
        XCTAssertEqual(reason(with { $0["keyId"] = "someone-else" }), .unknownKey)
        // Not canonical base64: a trailing bit set where the encoding has none (64 bytes end in one character and "==").
        let sig = e["signature"] as! String
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        let last = alphabet.firstIndex(of: sig.dropLast(2).last!)!
        let flipped = String(sig.dropLast(3)) + String(alphabet[last | 1]) + "=="
        XCTAssertEqual(reason(with { $0["signature"] = flipped }), .malformedSignature)
        XCTAssertEqual(reason(with { $0["payload"] = Data(#"{"a":2}"#.utf8).base64EncodedString() }), .badSignature)
        // Too large: the whole envelope, and the payload.
        let big = Data(repeating: 0x20, count: UpdateEnvelope.maxPayloadBytes + 1)
        XCTAssertEqual(reason(release.sign(big, channel: "c")), .payloadTooLarge)
        XCTAssertEqual(reason(Data(repeating: 0x20, count: UpdateEnvelope.maxEnvelopeBytes + 1)), .tooLarge)
        // A repeated member in the envelope itself.
        let text = String(data: good, encoding: .utf8)!.replacingOccurrences(of: #"{"channel":"c""#, with: #"{"channel":"c","channel":"c""#)
        XCTAssertEqual(reason(Data(text.utf8)), .malformed)
        e = [:]
    }

    func testTheDocumentShapeIsTheAuthoritys() {
        func p(_ s: String) -> JSONShape.Problem? { JSONShape.problem(Data(s.utf8)) }
        XCTAssertNil(p(#"{"a":1,"b":{"a":2},"c":[{"a":3},{"a":4}]}"#), "the same name in different objects")
        XCTAssertEqual(p(#"{"a":1,"a":2}"#), .duplicateMember)
        XCTAssertEqual(p(#"{"a":1,"a":2}"#), .duplicateMember, "an escaped repeat")
        XCTAssertEqual(p(#"{"a":1.0}"#), .numberForm)
        XCTAssertEqual(p(#"{"a":1e3}"#), .numberForm)
        XCTAssertEqual(p(#"{"a":-0}"#), .numberForm)
        XCTAssertEqual(p(#"{"a":1234567890123456}"#), .numberForm, "16 digits")
        XCTAssertNil(p(#"{"a":-123456789012345,"b":0}"#))
        XCTAssertNil(p(#"{"a":"1.5e3 is text","b":"x\"y"}"#), "numbers inside strings are text")
        XCTAssertEqual(JSONShape.problem(Data([0xEF, 0xBB, 0xBF] + Array(#"{"a":1}"#.utf8))), .notText)
        XCTAssertEqual(JSONShape.problem(Data([0x7B, 0xFF, 0x7D])), .notText)
        XCTAssertNil(JSONValue.int(NSNumber(value: true)), "a boolean is not a number")
        XCTAssertNil(JSONValue.bool(NSNumber(value: 1)), "a number is not a boolean")
        XCTAssertNil(JSONValue.time("2026-02-30T00:00:00Z"), "an impossible date")
        XCTAssertNil(JSONValue.time("2026-12-09T18:00:00.000Z"))
        XCTAssertNotNil(JSONValue.time("2026-12-09T18:00:00Z"))
        XCTAssertTrue(UpdateProducts.isNewer("1.0.10", than: "1.0.9"))
        XCTAssertFalse(UpdateProducts.isNewer("1.0.9", than: "1.0.9"))
        XCTAssertFalse(UpdateProducts.isNewer("0.9.99", than: "1.0.0"))
    }

    // MARK: the records file

    func testTheRecordsFileIsOwnerOnlyAndNeverReplacedWhenItCannotBeRead() throws {
        let folder = Self.realTemporaryDirectory().appendingPathComponent("briglia-update-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let paths = HostPaths(support: folder)
        let file = UpdateRecordsFile(paths: paths)
        XCTAssertEqual(file.update { r -> Int in r.stateFloors["briglia-mac"] = 4; return 1 }, 1)
        for url in [paths.updateRecords, paths.updateRecordsBackup] {
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600, "two owner-only copies")
        }
        XCTAssertEqual(file.update { $0.stateFloors["briglia-mac"] }, 4)
        // A copy that cannot be read: the check fails closed and nothing is written.
        chmod(paths.updateRecords.path, 0)
        XCTAssertNil(file.update { r -> Int in r.stateFloors["briglia-mac"] = 1; return 1 })
        chmod(paths.updateRecords.path, 0o600)
        XCTAssertEqual(file.update { $0.stateFloors["briglia-mac"] }, 4)
        // One copy that does not decode: the other keeps every floor, and the next change writes both again.
        try Data("garbage".utf8).write(to: paths.updateRecords)
        XCTAssertEqual(file.update { r -> Int? in r.stateFloors["briglia-mac-g2"] = 2; return r.stateFloors["briglia-mac"] }, 4)
        XCTAssertEqual(UpdateRecordsFile.readCopy(paths.updateRecords), UpdateRecordsFile.readCopy(paths.updateRecordsBackup))
        // Copies that differ (a stop between the two writes): merged, each floor at its higher value.
        var older = UpdateRecords()
        older.stateFloors = ["briglia-mac": 9]
        older.releaseFloor = 7
        try JSONEncoder().encode(older).write(to: paths.updateRecordsBackup)
        XCTAssertEqual(file.update { $0.stateFloors }, ["briglia-mac": 9, "briglia-mac-g2": 2])
        XCTAssertEqual(file.update { $0.releaseFloor }, 7)
        // Neither copy decodes: fail closed, both kept, nothing reset.
        try Data("garbage".utf8).write(to: paths.updateRecords)
        try Data(#"{"schema":1}"#.utf8).write(to: paths.updateRecordsBackup)
        XCTAssertNil(file.update { r -> Int in r.stateFloors["briglia-mac"] = 1; return 1 })
        XCTAssertEqual(try String(contentsOf: paths.updateRecords), "garbage")
        XCTAssertEqual(try String(contentsOf: paths.updateRecordsBackup), #"{"schema":1}"#)
        // A held lock: another change waits, then gives up (fails closed); the holder's own access needs no second lock.
        try FileManager.default.removeItem(at: paths.updateRecords)
        try FileManager.default.removeItem(at: paths.updateRecordsBackup)
        let hold = try XCTUnwrap(UpdateLockHold.take(paths, limit: 1))
        let waiting = UpdateRecordsFile(paths: paths, lockLimit: 0.2)
        XCTAssertNil(waiting.update { _ in 1 })
        XCTAssertEqual(UpdateRecordsFile(paths: paths, holding: hold).update { _ in 2 }, 2)
        hold.release()
        XCTAssertEqual(waiting.update { _ in 3 }, 3)
    }

    /// The largest records the checks can store reopen: every product of a full chain (33) with as many retired keys as a
    /// 64 KiB state can list, each with the longest id.
    func testTheLargestRecordsReopen() throws {
        let folder = Self.realTemporaryDirectory().appendingPathComponent("briglia-update-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let paths = HostPaths(support: folder)
        let perState = UpdateEnvelope.maxPayloadBytes / 100        // a state's key entry is at least 100 bytes
        var big = UpdateRecords()
        for p in 0 ... UpdateChecker.chainLimit {
            let product = "briglia-mac-" + String(repeating: "g", count: 27) + String(format: "%03d", p)
            big.stateFloors[product] = 999_999_999_999_999
            for k in 0 ..< perState {
                big.retiredKeys.append(UpdateRecords.RetiredKey(product: product, keyID: String(repeating: "k", count: 72) + String(format: "%08d", p * 10_000 + k),
                                                                publicKeyHex: String(format: "%064x", p * 10_000 + k)))
            }
        }
        big.releaseFloor = 999_999_999_999_999
        let size = try JSONEncoder().encode(big).count
        XCTAssertLessThan(size, UpdateRecordsFile.maxBytes, "the reader's limit holds the largest records")
        XCTAssertNotNil(UpdateRecordsFile(paths: paths).update { $0 = big })
        guard case .records(let read, _) = UpdateRecordsFile.read(paths) else { return XCTFail("the largest records did not reopen") }
        XCTAssertEqual(read.retiredKeys.count, big.retiredKeys.count)
    }

    // MARK: the real transport's settings

    func testTheRealTransportKeepsNothingAndAcceptsOnlyHTTPS() {
        let t = URLSessionUpdateTransport()
        let config = t.session.configuration
        XCTAssertNil(config.urlCache)
        XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertTrue(t.permitted(URL(string: "https://authority.test/v1/state/x")!))
        XCTAssertFalse(t.permitted(URL(string: "http://authority.test/v1/state/x")!))
        XCTAssertFalse(t.permitted(URL(string: "http://127.0.0.1:8787/v1/state/x")!), "plain HTTP only in a lab, on this Mac")
        XCTAssertTrue(URLSessionUpdateTransport(allowLoopbackHTTP: true).permitted(URL(string: "http://127.0.0.1:8787/v1/state/x")!))
    }

    // MARK: implementation review round 1

    /// Finding 1: the decision is made against the records as they are when the answer has come, not as they were before
    /// the question: a newer state stored meanwhile, a newer build that ran, or the answer's key retired meanwhile.
    func testTheDecisionUsesTheRecordsAsTheyAreWhenTheAnswerComes() async {
        for change in ["floor", "release", "retired"] {
            let world = World()
            oneProduct(world, stateSequence: 5)
            let records = UpdateRecordsMemory()
            let signer = answerKey
            records.beforeChange = { r, n in
                guard n == 3 else { return }                                   // the decision's read, after the POST
                switch change {
                case "floor": r.stateFloors["briglia-mac"] = 6
                case "release": r.releaseFloor = 2
                default: r.retiredKeys.append(UpdateRecords.RetiredKey(product: "briglia-mac", keyID: signer.id,
                                                                       publicKeyHex: signer.key.publicKey.rawRepresentation.hex))
                }
            }
            let report = await checker(world, records: records).check()
            switch change {
            case "floor": XCTAssertEqual(failure(report), "floor:briglia-mac")
            case "release": XCTAssertEqual(report.outcome, .upToDate)
            default: XCTAssertEqual(failure(report), "answer:key_retired")
            }
        }
    }

    /// Finding 2: a successor that retires a key its closed predecessor lists as active is a valid lineage, on the walk
    /// that learns the retirement and on every later one; the retired key never signs an answer, and is never active
    /// again after the product that retired it.
    func testARetirementInASuccessorLeavesThePredecessorsHistoryValid() async throws {
        let world = World()
        let a = answerKey
        let b = Signer(prefix: "briglia-update-authority-v1")
        world.states["briglia-mac"] = signState(stateJSON(sequence: 3, promoted: [promotion(1)], keys: [a.entry], next: "briglia-mac-g2"))
        world.states["briglia-mac-g2"] = signState(stateJSON(product: "briglia-mac-g2", sequence: 2, promoted: [promotion(2)],
                                                             keys: [a.retiredEntry, b.entry], previous: "briglia-mac", highest: 2))
        world.manifest = manifest(2).envelope
        world.answer = { self.answer($0, stateSequence: 2, by: b) }
        let records = UpdateRecordsMemory()
        let first = await checker(world, records: records).check()
        XCTAssertNotNil(offer(first), "the walk that learns the retirement")
        XCTAssertEqual(records.records.retiredKeys.map(\.product), ["briglia-mac-g2"])
        let second = await checker(world, records: records).check()
        XCTAssertNotNil(offer(second), "a later walk, with the retirement stored")
        // The retired key never signs an answer.
        world.answer = { self.answer($0, stateSequence: 2, by: a) }
        let byRetired = await checker(world, records: records).check()
        XCTAssertEqual(failure(byRetired), "envelope:answer:unknown_key")
        // Active again after the product that retired it: refused.
        world.states["briglia-mac-g2"] = signState(stateJSON(product: "briglia-mac-g2", sequence: 3, promoted: [promotion(2)],
                                                             keys: [a.entry, b.entry], previous: "briglia-mac", highest: 2))
        world.answer = { self.answer($0, stateSequence: 3, by: b) }
        let again = await checker(world, records: records).check()
        XCTAssertEqual(failure(again), "state:retired_key_active")
        // A closed product in the middle listing a key its predecessor retired: refused, though the last product does
        // not list it.
        let w3 = World()
        w3.states["briglia-mac"] = signState(stateJSON(sequence: 3, promoted: [promotion(1)], keys: [a.retiredEntry, b.entry], next: "briglia-mac-g2"))
        w3.states["briglia-mac-g2"] = signState(stateJSON(product: "briglia-mac-g2", sequence: 2, keys: [a.entry, b.entry], previous: "briglia-mac",
                                                          next: "briglia-mac-g3", highest: 1))
        w3.states["briglia-mac-g3"] = signState(stateJSON(product: "briglia-mac-g3", sequence: 2, promoted: [promotion(2)], keys: [b.entry],
                                                          previous: "briglia-mac-g2", highest: 2))
        w3.manifest = manifest(2).envelope
        w3.answer = { self.answer($0, stateSequence: 2, by: b) }
        let middle = await checker(w3).check()
        XCTAssertEqual(failure(middle), "state:retired_key_active")
        // Retired in an earlier product and active in a later one, within one walk: refused too.
        let w2 = World()
        w2.states["briglia-mac"] = signState(stateJSON(sequence: 3, promoted: [promotion(1)], keys: [a.retiredEntry, b.entry], next: "briglia-mac-g2"))
        w2.states["briglia-mac-g2"] = signState(stateJSON(product: "briglia-mac-g2", sequence: 2, promoted: [promotion(2)],
                                                          keys: [a.entry], previous: "briglia-mac", highest: 2))
        w2.manifest = manifest(2).envelope
        w2.answer = { self.answer($0, stateSequence: 2, by: a) }
        let downstream = await checker(w2).check()
        XCTAssertEqual(failure(downstream), "state:retired_key_active")
    }

    /// Finding 5: one deadline from the answer's own signed lifetime (never more than five minutes), checked again at the
    /// decision, and carried by the offer.
    func testTheAnswersOwnLifetimeIsTheDeadlineAndItHoldsAtTheDecision() async throws {
        let world = World()
        oneProduct(world)
        world.answer = { self.answer($0, stateSequence: 5) { $0["expires_at"] = Self.time(Self.t0.addingTimeInterval(1)) } }
        let short = await checker(world).check()
        let o = try XCTUnwrap(offer(short))
        XCTAssertEqual(o.decideBefore, clocks.mono + 1, "the answer's one second, not five minutes")
        let clocks = self.clocks
        world.duringPost = { clocks.mono += 2 }
        let late = await checker(world).check()
        XCTAssertEqual(failure(late), "answer:expired")
        // Past the deadline during the decision itself (the Mac slept while the records were read).
        let w2 = World()
        oneProduct(w2)
        let records = UpdateRecordsMemory()
        records.beforeChange = { _, n in if n == 3 { clocks.mono += 301 } }
        let slept = await checker(w2, records: records).check()
        XCTAssertEqual(failure(slept), "answer:expired")
    }

    /// Finding 6: a redirect is followed only to the policy's hosts, over HTTPS, checked at every hop.
    func testARedirectIsFollowedOnlyToThePolicysHosts() {
        let hosts = UpdatePolicy.githubRedirectHosts
        XCTAssertTrue(URLSessionUpdateTransport.mayFollow(URL(string: "https://release-assets.githubusercontent.com/x/y?z=1"), hosts: hosts))
        XCTAssertTrue(URLSessionUpdateTransport.mayFollow(URL(string: "https://github.com/permaevidence/briglia-mac/releases/download/meta-v1.0.2/m.json"), hosts: hosts))
        XCTAssertFalse(URLSessionUpdateTransport.mayFollow(URL(string: "https://example.com/m.json"), hosts: hosts))
        XCTAssertFalse(URLSessionUpdateTransport.mayFollow(URL(string: "http://github.com/m.json"), hosts: hosts))
        XCTAssertFalse(URLSessionUpdateTransport.mayFollow(URL(string: "https://github.com:8443/m.json"), hosts: hosts))
        XCTAssertFalse(URLSessionUpdateTransport.mayFollow(URL(string: "https://user@github.com/m.json"), hosts: hosts))
        XCTAssertFalse(URLSessionUpdateTransport.mayFollow(URL(string: "https://github.com.example.com/m.json"), hosts: hosts))
        XCTAssertFalse(URLSessionUpdateTransport.mayFollow(URL(string: "https://github.com/m.json"), hosts: []), "no hosts: no redirect")
    }

    /// Finding 7: every format matches the whole text, so a final line break never shortens a value.
    func testFormatsMatchTheWholeText() {
        XCTAssertNil(UpdateProducts.macOSVersion("14.0.1\n"))
        XCTAssertNil(UpdateProducts.macOSVersion("14.0\n"))
        XCTAssertNil(UpdateProducts.macOSVersion("14"))
        XCTAssertEqual(UpdateProducts.macOSVersion("14.0.1"), MacOSVersion(major: 14, minor: 0, patch: 1))
        XCTAssertFalse(UpdateProducts.isVersion("1.0.2\n"))
        XCTAssertFalse(UpdateProducts.isDigest(String(repeating: "a", count: 64) + "\n"))
        XCTAssertFalse(UpdateProducts.isProduct("briglia-mac\n"))
        XCTAssertNil(UpdateKey(keyID: "key\n", publicKeyHex: String(repeating: "a", count: 64)))
    }

    // MARK: implementation review round 2 (the records)

    func recordsFolder() -> HostPaths {
        let folder = Self.realTemporaryDirectory().appendingPathComponent("briglia-update-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return HostPaths(support: folder)
    }

    /// Finding 1: records written by part 1's first writer (retirements without their product) still read, keep every
    /// floor, and the key they name still never signs.
    func testRecordsFromPartOnesFirstWriterStillRead() throws {
        let paths = recordsFolder()
        let old = Signer(prefix: "briglia-update-authority-v1")
        let legacy = #"{"releaseFloor":7,"retiredKeys":[{"keyID":"\#(old.id)","publicKeyHex":"\#(old.key.publicKey.rawRepresentation.hex)"}],"schema":1,"stateFloors":{"briglia-mac":5}}"#
        try Data(legacy.utf8).write(to: paths.updateRecords)
        guard case .records(let alone, _) = UpdateRecordsFile.read(paths) else { return XCTFail("a primary alone did not read") }
        XCTAssertEqual(alone.retiredKeys.first?.product, Optional<String>.none)
        XCTAssertTrue(alone.isRetired(old.update))
        XCTAssertEqual(alone.releaseFloor, 7)
        // With a backup whose floors are lower: nothing of the older primary is lost.
        var backup = UpdateRecords()
        backup.stateFloors = ["briglia-mac": 3]
        backup.releaseFloor = 2
        try JSONEncoder().encode(backup).write(to: paths.updateRecordsBackup)
        XCTAssertEqual(UpdateRecordsFile(paths: paths).update { r -> [Int] in [r.releaseFloor, r.stateFloors["briglia-mac"] ?? 0, r.retiredKeys.count] }, [7, 5, 1])
    }

    /// Finding 1: a retirement stored without its product never signs an answer, and holds no product's history against it.
    func testARetirementWithoutItsProductNeverSignsAndBlocksNoHistory() async {
        let world = World()
        let a = answerKey
        let b = Signer(prefix: "briglia-update-authority-v1")
        world.states["briglia-mac"] = signState(stateJSON(sequence: 3, promoted: [promotion(1)], keys: [a.entry], next: "briglia-mac-g2"))
        // No state retires `a`: only this Mac's record from part 1's first writer does.
        world.states["briglia-mac-g2"] = signState(stateJSON(product: "briglia-mac-g2", sequence: 2, promoted: [promotion(2)],
                                                             keys: [b.entry], previous: "briglia-mac", highest: 2))
        world.manifest = manifest(2).envelope
        world.answer = { self.answer($0, stateSequence: 2, by: b) }
        let records = UpdateRecordsMemory()
        records.set { $0.retiredKeys = [UpdateRecords.RetiredKey(product: nil, keyID: a.id, publicKeyHex: a.key.publicKey.rawRepresentation.hex)] }
        let byNew = await checker(world, records: records).check()
        XCTAssertNotNil(offer(byNew), "the closed product's history is not refused")
        // The last product listing it as active again is a reactivation: refused, whoever signs.
        world.states["briglia-mac-g2"] = signState(stateJSON(product: "briglia-mac-g2", sequence: 3, promoted: [promotion(2)],
                                                             keys: [b.entry, a.entry], previous: "briglia-mac", highest: 2))
        world.answer = { self.answer($0, stateSequence: 3, by: b) }
        let byNewAgain = await checker(world, records: records).check()
        XCTAssertEqual(failure(byNewAgain), "state:retired_key_active")
        world.answer = { self.answer($0, stateSequence: 3, by: a) }
        let byOld = await checker(world, records: records).check()
        XCTAssertEqual(failure(byOld), "state:retired_key_active")
        // On a single product, the same.
        let one = World()
        one.states["briglia-mac"] = signState(stateJSON(sequence: 5, promoted: [promotion(1), promotion(2)], keys: [a.entry, b.entry]))
        one.manifest = manifest(2).envelope
        one.answer = { self.answer($0, stateSequence: 5, by: b) }
        let single = await checker(one, records: records).check()
        XCTAssertEqual(failure(single), "state:retired_key_active")
    }

    /// Finding 2: a copy with another schema is a newer build's: the whole read fails, and neither copy is written.
    func testACopyWithAnotherSchemaIsNeverOverwritten() throws {
        let paths = recordsFolder()
        let newer = #"{"schema":2,"floors":{"briglia-mac":99}}"#
        try Data(newer.utf8).write(to: paths.updateRecords)
        var valid = UpdateRecords()
        valid.stateFloors = ["briglia-mac": 4]
        let validData = try JSONEncoder().encode(valid)
        try validData.write(to: paths.updateRecordsBackup)
        XCTAssertNil(UpdateRecordsFile(paths: paths).update { $0 })
        XCTAssertEqual(try Data(contentsOf: paths.updateRecords), Data(newer.utf8))
        XCTAssertEqual(try Data(contentsOf: paths.updateRecordsBackup), validData)
    }

    /// Round 3, finding 2: a copy too large to look at is not known to be this build's: never overwritten.
    func testACopyTooLargeToLookAtIsNeverOverwritten() throws {
        let paths = recordsFolder()
        var huge = Data(#"{"schema":2,"pad":""#.utf8)
        huge.append(Data(repeating: 0x61, count: UpdateRecordsFile.maxBytes))
        huge.append(Data(#""}"#.utf8))
        try huge.write(to: paths.updateRecords)
        var valid = UpdateRecords()
        valid.stateFloors = ["briglia-mac": 4]
        let validData = try JSONEncoder().encode(valid)
        try validData.write(to: paths.updateRecordsBackup)
        XCTAssertNil(UpdateRecordsFile(paths: paths).update { $0 })
        XCTAssertEqual(try Data(contentsOf: paths.updateRecords), huge)
        XCTAssertEqual(try Data(contentsOf: paths.updateRecordsBackup), validData)
    }

    /// Finding 3: a schema-1 copy that lacks one of the first fields, or has it null, is not a record of this Mac.
    func testACopyMissingAFirstFieldDoesNotDecode() throws {
        for text in [#"{"schema":1}"#,
                     #"{"schema":1,"stateFloors":{},"retiredKeys":[]}"#,
                     #"{"schema":1,"stateFloors":null,"retiredKeys":[],"releaseFloor":0}"#,
                     #"{"schema":1,"stateFloors":{},"retiredKeys":null,"releaseFloor":0}"#] {
            let paths = recordsFolder()
            try Data(text.utf8).write(to: paths.updateRecords)
            try Data("garbage".utf8).write(to: paths.updateRecordsBackup)
            XCTAssertNil(UpdateRecordsFile(paths: paths).update { $0 }, text)
            XCTAssertEqual(try String(contentsOf: paths.updateRecords), text, "left as it is")
        }
    }
}


extension UpdateCheckTests {
    /// The temporary folder by its real path (`/var` is a link): `update.lock` is reached through no link, as cleanup takes it
    /// (B6 part 2b-ii-a round 2, finding 2).
    static func realTemporaryDirectory() -> URL {
        let tmp = FileManager.default.temporaryDirectory
        guard let real = realpath(tmp.path, nil) else { return tmp }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real), isDirectory: true)
    }
}
