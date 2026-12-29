import Foundation
import Security

/// Why a check could not decide. Every one of them means the same to the user: no offer, no install, and Settings says
/// "Couldn't check for updates" (design §8.3, "Failure means closed").
public enum UpdateCheckFailure: Error, Equatable, Sendable {
    /// The build has no app release key (a release build before B8): nothing is asked at all.
    case noReleaseKey
    /// The records could not be read, stored or locked in time.
    case records
    case network(String)
    case envelope(String, UpdateEnvelope.Failure)
    case state(String)
    /// A state older than one this Mac has accepted before.
    case floor(String)
    case chain(String)
    case manifest(String)
    case answer(String)
    /// The authority's answer says no (`withdrawn`, `not_current`, `unknown_release`, `closed`, `wrong_client`).
    case notEligible(String)
    /// The release an [Update] click or the final check is bound to is no longer the current one.
    case notCurrent

    public var code: String {
        switch self {
        case .noReleaseKey: return "no_release_key"
        case .records: return "records"
        case .network(let why): return "network:" + why
        case .envelope(let what, let why): return "envelope:\(what):\(why.rawValue)"
        case .state(let why): return "state:" + why
        case .floor(let product): return "floor:" + product
        case .chain(let why): return "chain:" + why
        case .manifest(let why): return "manifest:" + why
        case .answer(let why): return "answer:" + why
        case .notEligible(let reason): return "not_eligible:" + reason
        case .notCurrent: return "not_current"
        }
    }
}

/// A release that may be offered: newer than this build, current and not withdrawn in the verified state, its manifest
/// signed and matching, and the authority's fresh answer eligible (design §8.5 conditions 1–5).
public struct UpdateOffer: Equatable, Sendable {
    /// The product the authority answered for (the end of the chain).
    public let product: String
    public let manifest: AppManifest
    public let stateSequence: Int
    public let eligibleAt: Date
    /// This Mac's clock when the check ended: an offer shown expires 24 hours later (§8.3, "Recorded notices").
    public let checkedAt: Date
    /// The answer may decide only until then: monotonic seconds, on a clock that counts during sleep (§8.3 step 3).
    public let decideBefore: Double
}

public enum UpdateCheckOutcome: Equatable, Sendable {
    case offer(UpdateOffer)
    /// Nothing newer than this build is current (or nothing this Mac can run).
    case upToDate
    /// A newer release is current, but its wait has not ended: by the authority's clock, or by this Mac's (which only
    /// ever delays an offer, §8.3 step 4).
    case waiting(eligibleAt: Date?)
    case couldNotCheck(UpdateCheckFailure)
}

public struct UpdateCheckReport: Equatable, Sendable {
    public let outcome: UpdateCheckOutcome
    /// This Mac's clock is more than a day behind the authority's: Settings says "Check this Mac's date and time".
    public let clockBehind: Bool
    /// This Mac's clock when the check decided (an offer's own `checkedAt`): what a notice's 24 hours count from,
    /// however late the result is handled.
    public let checkedAt: Date
    /// The release the authority names now, when a check that failed got as far as that.
    var named: String?
    public init(outcome: UpdateCheckOutcome, clockBehind: Bool, checkedAt: Date = Date()) {
        self.outcome = outcome; self.clockBehind = clockBehind; self.checkedAt = checkedAt
    }

    /// The release offered, if this check offers one.
    public var offer: UpdateOffer? {
        if case .offer(let o) = outcome { return o }
        return nil
    }
}

/// The self check (design §2.1, §18 N7): is this copy a promoted release of this app, and not withdrawn?
public enum SelfCheckOutcome: Equatable, Sendable {
    case promoted
    case withdrawn
    /// No promoted release has this build's identity (for example a candidate opened before tap 2).
    case notPromoted
    case couldNotCheck(UpdateCheckFailure)
}

/// The update checks (design §8.3, §8.5, §18 N6–N7, §19). Each check walks the chain of products from the one this build
/// was built with, verifying every state with the app release key and against this Mac's floors; stores the floors and
/// the retirements it learned; and only then asks the last product's authority about one exact release, with a fresh
/// nonce. Any failure anywhere is "couldn't check": no offer and no install.
public struct UpdateChecker: Sendable {
    public static let answerValidity: TimeInterval = 300
    /// At most this many steps along `next_product`, never visiting a product twice (§19).
    public static let chainLimit = 32
    public static let clockBehindLimit: TimeInterval = 24 * 3600
    static let maxAnswerBytes = UpdateEnvelope.maxEnvelopeBytes

    public let policy: UpdatePolicy
    public let transport: UpdateTransport
    public let records: UpdateRecordsAccess
    public var wallClock: @Sendable () -> Date = { Date() }
    /// Seconds on a clock that keeps counting during sleep (§8.3 step 3).
    public var monotonic: @Sendable () -> Double = { Driver.monotonicSeconds() }
    public var nonce: @Sendable () -> String? = { UpdateChecker.randomNonce() }
    public var macOS: MacOSVersion = .running

    public init(policy: UpdatePolicy, transport: UpdateTransport, records: UpdateRecordsAccess) {
        self.policy = policy; self.transport = transport; self.records = records
    }

    /// At launch: the release floor becomes at least this build's own sequence (§8.5). False when it could not be stored.
    @discardableResult
    public func noteRunning() -> Bool { noteRunningView() != nil }

    /// The same, giving the records as that same change left them: the notice, the floor and the last ticket (nil: it
    /// could not be stored).
    public func noteRunningView() -> UpdateView? {
        records.update { r -> UpdateView in
            r.releaseFloor = max(r.releaseFloor, policy.buildSequence)
            return UpdateView(r)
        }
    }

    // MARK: the update check

    /// `boundTo`: the manifest digest an [Update] click (or the final check before a swap) is for. Any other release
    /// current then is `notCurrent`, so the notice disappears (§8.5).
    public func check(boundTo bound: String? = nil) async -> UpdateCheckReport {
        let report = await decide(boundTo: bound)
        // The time the check decided: an offer's own, otherwise now, before anything else happens to the result.
        if case .offer(let o) = report.outcome { return UpdateCheckReport(outcome: report.outcome, clockBehind: report.clockBehind, checkedAt: o.checkedAt) }
        var timed = UpdateCheckReport(outcome: report.outcome, clockBehind: report.clockBehind, checkedAt: wallClock())
        timed.named = report.named
        return timed
    }

    /// Keep the checker's clocks and nonce source when the transaction already holds the lock.
    func holding(_ hold: UpdateLockHold, paths: HostPaths) -> UpdateChecker {
        var held = UpdateChecker(policy: policy, transport: transport, records: UpdateRecordsFile(paths: paths, holding: hold))
        held.wallClock = wallClock
        held.monotonic = monotonic
        held.macOS = macOS
        held.nonce = nonce
        return held
    }

    /// Only a downloaded copy repairing damage may match the floor. The two hashes bind even the first
    /// request to this very build. A repair never publishes an offer in the ordinary update records.
    func replacement(_ pair: UpdateIdentity.Pair, boundTo digest: String? = nil) async -> UpdateOffer? {
        await decide(boundTo: digest, replacement: pair).offer
    }

    private func decide(boundTo bound: String?, replacement: UpdateIdentity.Pair? = nil) async -> UpdateCheckReport {
        var named: String?
        func closed(_ f: UpdateCheckFailure) -> UpdateCheckReport {
            var report = UpdateCheckReport(outcome: .couldNotCheck(f), clockBehind: false)
            report.named = named
            return report
        }
        let walked = await walk()
        guard case .success(let states) = walked else { if case .failure(let f) = walked { return closed(f) }; return closed(.records) }
        let committed = commit(states)
        guard case .success(let stored) = committed else { if case .failure(let f) = committed { return closed(f) }; return closed(.records) }
        let last = states[states.count - 1]
        let withdrawn = Set(states.flatMap { $0.withdrawn.map(\.manifestSHA256) })

        guard let current = last.current else { return bound == nil ? UpdateCheckReport(outcome: .upToDate, clockBehind: false) : closed(.notCurrent) }
        if let bound, bound != current.manifestSHA256 { return closed(.notCurrent) }
        // A release withdrawn anywhere in the chain is refused (§19).
        guard !withdrawn.contains(current.manifestSHA256) else { return closed(.state("current_withdrawn")) }
        named = current.manifestSHA256
        // Newer than every build that has run here, and than this one (§8.5 conditions 2–3).
        func clearsFloor(_ records: UpdateRecords) -> Bool {
            let floor = max(records.releaseFloor, policy.buildSequence)
            if replacement != nil { return current.sequence >= floor }
            return current.sequence > floor && UpdateProducts.isNewer(current.version, than: policy.buildVersion)
        }
        guard clearsFloor(stored) else {
            return bound == nil ? UpdateCheckReport(outcome: .upToDate, clockBehind: false) : closed(.notCurrent)
        }

        // The manifest: signed with the app release key, and exactly the current release (§8.5 condition 1, §18 N6).
        guard let location = policy.publicManifestURL else { return closed(.network("manifest_unpublished")) }
        let manifestRead = await transport.get(location, maxBytes: UpdateEnvelope.maxEnvelopeBytes,
                                               redirectHosts: policy.manifestRedirectHosts)
        guard case .success(let manifestResponse) = manifestRead else { return closed(.network("manifest_" + Self.why(manifestRead))) }
        guard manifestResponse.status == 200 else { return closed(.network("manifest_\(manifestResponse.status)")) }
        let manifestAuth = UpdateEnvelope.authenticate(manifestResponse.body, channel: policy.manifestChannel, keys: policy.releaseKeys)
        guard case .success(let signedManifest) = manifestAuth else {
            if case .failure(let f) = manifestAuth { return closed(.envelope("manifest", f)) }
            return closed(.records)
        }
        let parsed = AppManifest.parse(signedManifest.payload, policy: policy)
        guard case .success(let manifest) = parsed else { if case .failure(let f) = parsed { return closed(f) }; return closed(.records) }
        guard manifest.digest == current.manifestSHA256, manifest.sequence == current.sequence, manifest.version == current.version
        else { return closed(.manifest("not_current")) }
        guard let promotion = last.promoted.first(where: { $0.sequence == current.sequence }),
              promotion.appCDHash == manifest.appCDHash, promotion.starterCDHash == manifest.starterCDHash
        else { return closed(.manifest("identity")) }
        if let replacement {
            guard manifest.appCDHash == replacement.app, manifest.starterCDHash == replacement.starter,
                  !states.flatMap(\.promoted).contains(where: { $0.appCDHash == replacement.app && withdrawn.contains($0.manifestSHA256) })
            else { return closed(.manifest("identity")) }
        }
        // §8.5 condition 4: a release this Mac cannot run is not offered.
        guard macOS.isAtLeast(manifest.minMacOS) else { return bound == nil ? UpdateCheckReport(outcome: .upToDate, clockBehind: false) : closed(.notCurrent) }

        // §8.3 steps 2–4: the authority's fresh answer for exactly this release.
        guard let nonce = nonce(), Self.isCanonicalNonce(nonce) else { return closed(.answer("nonce")) }
        let request: [String: Any] = ["product": last.product, "kind": "update", "manifest_sha256": current.manifestSHA256,
                                      "sequence": current.sequence, "version": current.version, "nonce": nonce,
                                      "client": ["bundle_id": policy.bundleID, "version": policy.buildVersion]]
        guard let url = policy.eligibilityURL(last.product),
              let body = try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]) else { return closed(.answer("request")) }
        let sentAt = monotonic()
        let asked = await transport.post(url, json: body, maxBytes: Self.maxAnswerBytes)
        guard case .success(let response) = asked else { return closed(.network("eligibility_" + Self.why(asked))) }
        guard response.status == 200 else { return closed(.network("eligibility_\(response.status)")) }
        // The answer's key must be active in the state fetched in this very check, and never one retired before.
        let retired = stored.retiredNames()
        let keys = last.activeKeys.filter { !retired.ids.contains($0.keyID) && !retired.material.contains($0.publicKeyHex) }
        let answerAuth = UpdateEnvelope.authenticate(response.body, channel: UpdateEnvelope.answerChannel, keys: keys)
        guard case .success(let signedAnswer) = answerAuth else {
            if case .failure(let f) = answerAuth { return closed(.envelope("answer", f)) }
            return closed(.records)
        }
        let parsedAnswer = EligibilityAnswer.parse(signedAnswer.payload)
        guard case .success(let answer) = parsedAnswer else { if case .failure(let f) = parsedAnswer { return closed(f) }; return closed(.records) }
        guard answer.product == last.product, answer.kind == "update", answer.manifestSHA256 == current.manifestSHA256,
              answer.sequence == current.sequence, answer.version == current.version, answer.nonce == nonce,
              answer.clientBundleID == policy.bundleID else { return closed(.answer("echo")) }
        guard answer.stateSequence == last.sequence else { return closed(.answer("state_sequence")) }
        // One deadline for this answer: its own signed lifetime, never more than five minutes, from sending the request,
        // on the clock that counts during sleep. It is checked again at the decision, and the offer carries it.
        let deadline = sentAt + min(Self.answerValidity, answer.expiresAt.timeIntervalSince(answer.issuedAt))
        guard monotonic() <= deadline else { return closed(.answer("expired")) }
        // The manifest's own times, by the authority's clock (this Mac's may be wrong; that is said below).
        guard manifest.isValid(at: answer.issuedAt) else { return closed(.manifest("expired")) }
        let wall = wallClock()
        let behind = answer.issuedAt.timeIntervalSince(wall) > Self.clockBehindLimit
        guard answer.eligible else {
            if answer.reason == "too_new" { return UpdateCheckReport(outcome: .waiting(eligibleAt: answer.eligibleAt), clockBehind: behind) }
            return UpdateCheckReport(outcome: .couldNotCheck(.notEligible(answer.reason)), clockBehind: behind)
        }
        if replacement != nil {
            let earliest = manifest.published.addingTimeInterval(4 * 3600)
            guard answer.issuedAt >= earliest, wall >= earliest else { return closed(.notEligible("too_new")) }
        }
        // This Mac's own clock can only delay an offer (§8.3 step 4).
        guard let eligibleAt = answer.eligibleAt, wall >= eligibleAt else {
            return UpdateCheckReport(outcome: .waiting(eligibleAt: answer.eligibleAt), clockBehind: behind)
        }
        // The decision, against the records as they are now (§18 N6): another check may have stored a newer state, a
        // retirement, or a newer build that ran, while this one asked.
        let decision = records.update { r -> UpdateCheckOutcome? in
            for s in states where r.stateFloor(s.product, compiled: compiledFloor(s.product)) > s.sequence {
                return .couldNotCheck(.floor(s.product))
            }
            if r.isRetired(UpdateKey(keyID: signedAnswer.keyID, publicKey: signedAnswer.publicKey)) { return .couldNotCheck(.answer("key_retired")) }
            if !clearsFloor(r) { return bound == nil ? .upToDate : .couldNotCheck(.notCurrent) }
            return nil
        }
        guard let decision else { return closed(.records) }
        if let decided = decision { return UpdateCheckReport(outcome: decided, clockBehind: behind) }
        guard monotonic() <= deadline else { return closed(.answer("expired")) }
        return UpdateCheckReport(outcome: .offer(UpdateOffer(product: last.product, manifest: manifest, stateSequence: last.sequence,
                                                             eligibleAt: eligibleAt, checkedAt: wall, decideBefore: deadline)),
                                 clockBehind: behind)
    }

    // MARK: the self check

    /// Is `appCDHash` (this copy's own) a promoted release of this app, and not withdrawn anywhere in the chain?
    public func selfCheck(appCDHash: String) async -> SelfCheckOutcome {
        let walked = await walk()
        guard case .success(let states) = walked else { if case .failure(let f) = walked { return .couldNotCheck(f) }; return .couldNotCheck(.records) }
        let committed = commit(states)
        if case .failure(let f) = committed { return .couldNotCheck(f) }
        let withdrawn = Set(states.flatMap { $0.withdrawn.map(\.manifestSHA256) })
        let mine = states.flatMap(\.promoted).filter { $0.appCDHash == appCDHash }
        if mine.isEmpty { return .notPromoted }
        // Any withdrawn release with this identity makes the copy withdrawn.
        return mine.contains { withdrawn.contains($0.manifestSHA256) } ? .withdrawn : .promoted
    }

    // MARK: the chain

    /// The chain's verified states, from this build's product to the last one (§19): each fetched from the authority
    /// with no cache and no redirect, verified with the app release key, read strictly, at or above this Mac's floor
    /// for its product, naming the product it was reached from, and never visited twice.
    func walk() async -> Result<[UpdateState], UpdateCheckFailure> {
        guard !policy.releaseKeys.isEmpty else { return .failure(.noReleaseKey) }
        guard let stored = records.update({ $0 }) else { return .failure(.records) }
        var states: [UpdateState] = []
        var product = policy.product
        var from: String?
        var visited = Set<String>()
        for _ in 0 ... Self.chainLimit {
            guard visited.insert(product).inserted else { return .failure(.chain("cycle")) }
            let read = await transport.get(policy.stateURL(product), maxBytes: UpdateEnvelope.maxEnvelopeBytes, redirectHosts: [])
            guard case .success(let response) = read else { return .failure(.network("state_" + Self.why(read))) }
            guard response.status == 200 else { return .failure(.network("state_\(response.status)")) }
            let auth = UpdateEnvelope.authenticate(response.body, channel: UpdateEnvelope.stateChannel, keys: policy.releaseKeys)
            guard case .success(let signed) = auth else {
                if case .failure(let f) = auth { return .failure(.envelope("state", f)) }
                return .failure(.records)
            }
            let parsed = UpdateState.parse(signed.payload, product: product)
            guard case .success(let state) = parsed else { if case .failure(let f) = parsed { return .failure(f) }; return .failure(.records) }
            if let from, state.previousProduct != from { return .failure(.chain("previous_product")) }
            guard state.sequence >= stored.stateFloor(product, compiled: compiledFloor(product)) else { return .failure(.floor(product)) }
            states.append(state)
            guard let next = state.nextProduct else { return .success(states) }
            from = product
            product = next
        }
        // Still closed after the last step.
        return .failure(.chain("too_long"))
    }

    private func compiledFloor(_ product: String) -> Int { product == policy.product ? policy.stateFloor : 0 }

    /// Stores what the walk learned, under `update.lock`, as one read-modify-write against the records as they are now:
    /// a state below a floor another check raised meanwhile is older than what this Mac knows, so the check is refused
    /// (§18 N6). Floors only rise; retirements only grow.
    ///
    /// Retirements are checked in the chain's order (§19, the authority's lineage rule): a key retired in a product is
    /// never active in that product or any later one. A closed product listing it as active is history, and valid.
    /// Retirements stored for products this walk did not visit come from before its start, so they hold everywhere.
    func commit(_ states: [UpdateState]) -> Result<UpdateRecords, UpdateCheckFailure> {
        let outcome: Result<UpdateRecords, UpdateCheckFailure>? = records.update { r in
            for s in states where s.sequence < r.stateFloor(s.product, compiled: compiledFloor(s.product)) {
                return .failure(.floor(s.product))
            }
            let walked = Set(states.map(\.product))
            var ids = Set<String>(), material = Set<String>()
            func retire(_ e: UpdateRecords.RetiredKey) { ids.insert(e.keyID); material.insert(e.publicKeyHex) }
            // A retirement stored without its product (part 1's first writer) never signs, but has no place here.
            let placed = r.retiredKeys.filter { $0.product != nil }
            for e in placed where !walked.contains(e.product!) { retire(e) }
            let storedFor = Dictionary(grouping: placed, by: { $0.product! })
            var learned: [UpdateRecords.RetiredKey] = []
            for s in states {
                for e in storedFor[s.product] ?? [] { retire(e) }
                if s.activeKeys.contains(where: { ids.contains($0.keyID) || material.contains($0.publicKeyHex) }) {
                    return .failure(.state("retired_key_active"))
                }
                let own = s.retiredKeys.map { UpdateRecords.RetiredKey(product: s.product, keyID: $0.keyID, publicKeyHex: $0.publicKeyHex) }
                own.forEach(retire)
                learned += own
            }
            // The last product is the end of the chain: every retirement this Mac knows holds there, also one stored
            // without its product. Only a closed product may list a retired key as active (its history).
            let known = r.retiredNames()
            if states[states.count - 1].activeKeys.contains(where: { known.ids.contains($0.keyID) || known.material.contains($0.publicKeyHex) }) {
                return .failure(.state("retired_key_active"))
            }
            var merged = r
            for s in states { merged.stateFloors[s.product] = max(merged.stateFloors[s.product] ?? 0, s.sequence) }
            var seen = Set(merged.retiredKeys)
            for entry in learned where seen.insert(entry).inserted { merged.retiredKeys.append(entry) }
            r = merged
            return .success(merged)
        }
        return outcome ?? .failure(.records)
    }

    // MARK: helpers

    /// 32 random bytes, base64url without padding (43 characters).
    public static func randomNonce() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func isCanonicalNonce(_ text: String) -> Bool {
        guard JSONValue.matches(text, "^[A-Za-z0-9_-]{43}$") else { return false }
        let standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
        return UpdateEnvelope.strictBase64(standard)?.count == 32
    }

    private static func why(_ r: Result<UpdateHTTPResponse, UpdateHTTPFailure>) -> String {
        if case .failure(let f) = r { return f.rawValue }
        return "unknown"
    }
}
