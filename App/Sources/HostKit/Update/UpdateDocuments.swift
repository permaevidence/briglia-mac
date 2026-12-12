import Foundation

/// The release-key-signed state the authority relays (design §8.2, §18 N5, §19; the authority's `parseState`). The
/// app reads it as strictly as the authority wrote it: exact fields, exact types, and the relations between them.
public struct UpdateState: Equatable, Sendable {
    public struct Promotion: Equatable, Sendable {
        public let sequence: Int
        public let manifestSHA256: String
        public let appCDHash: String
        public let starterCDHash: String
    }
    public struct Current: Equatable, Sendable {
        public let manifestSHA256: String
        public let sequence: Int
        public let version: String
        public let published: Date
    }
    public struct Withdrawal: Equatable, Sendable {
        public let version: String
        public let sequence: Int
        public let manifestSHA256: String
        public let reason: String
    }
    public struct AuthorityKey: Equatable, Sendable {
        public let key: UpdateKey
        public let active: Bool
    }

    public let product: String
    public let sequence: Int
    public let issued: Date
    public let current: Current?
    public let highestPromotedSequence: Int
    public let promoted: [Promotion]
    public let withdrawn: [Withdrawal]
    public let authorityKeys: [AuthorityKey]
    public let previousProduct: String?
    public let nextProduct: String?

    public var activeKeys: [UpdateKey] { authorityKeys.filter(\.active).map(\.key) }
    public var retiredKeys: [UpdateKey] { authorityKeys.filter { !$0.active }.map(\.key) }

    static let fields: Set<String> = ["schema", "product", "sequence", "issued", "current", "highest_promoted_sequence", "promoted",
                                      "withdrawn", "authority_keys", "previous_product", "next_product"]

    public static func parse(_ payload: Data, product: String) -> Result<UpdateState, UpdateCheckFailure> {
        func fail(_ why: String) -> Result<UpdateState, UpdateCheckFailure> { .failure(.state(why)) }
        guard let s = JSONValue.object(payload), JSONValue.hasExactly(s, fields) else { return fail("fields") }
        guard JSONValue.int(s["schema"]) == 1 else { return fail("schema") }
        guard JSONValue.string(s["product"]) == product else { return fail("product") }
        guard let sequence = JSONValue.int(s["sequence"]), sequence >= 1 else { return fail("sequence") }
        guard let issued = JSONValue.time(s["issued"]) else { return fail("issued") }
        guard let highest = JSONValue.int(s["highest_promoted_sequence"]), highest >= 0 else { return fail("highest") }
        func chainProduct(_ v: Any?) -> String?? {
            if JSONValue.isNull(v) { return .some(nil) }
            guard let p = JSONValue.string(v), UpdateProducts.isProduct(p), p != product else { return nil }
            return .some(p)
        }
        guard let previous = chainProduct(s["previous_product"]), let next = chainProduct(s["next_product"]) else { return fail("chain") }
        guard let rawPromoted = JSONValue.array(s["promoted"]), let rawWithdrawn = JSONValue.array(s["withdrawn"]),
              let rawKeys = JSONValue.array(s["authority_keys"]) else { return fail("lists") }

        // Promotions: strictly increasing sequences, one per manifest digest.
        var promoted: [Promotion] = []
        var digests = Set<String>()
        for raw in rawPromoted {
            guard let p = JSONValue.dictionary(raw), JSONValue.hasExactly(p, ["sequence", "manifest_sha256", "app_cdhash", "starter_cdhash"]),
                  let seq = JSONValue.int(p["sequence"]), seq >= 1,
                  let digest = JSONValue.string(p["manifest_sha256"]), UpdateProducts.isDigest(digest),
                  let app = JSONValue.string(p["app_cdhash"]), UpdateProducts.isCDHash(app),
                  let starter = JSONValue.string(p["starter_cdhash"]), UpdateProducts.isCDHash(starter) else { return fail("promoted_entry") }
            guard seq > (promoted.last?.sequence ?? 0) else { return fail("promoted_order") }
            guard digests.insert(digest).inserted else { return fail("promoted_digest_repeated") }
            promoted.append(Promotion(sequence: seq, manifestSHA256: digest, appCDHash: app, starterCDHash: starter))
        }
        if let last = promoted.last, highest != last.sequence { return fail("highest_mismatch") }

        // Withdrawals: each names a promotion by sequence and digest, a digest at most once.
        var withdrawn: [Withdrawal] = []
        var withdrawnDigests = Set<String>()
        for raw in rawWithdrawn {
            guard let w = JSONValue.dictionary(raw), JSONValue.hasExactly(w, ["version", "sequence", "manifest_sha256", "reason"]),
                  let version = JSONValue.string(w["version"]), UpdateProducts.isVersion(version),
                  let seq = JSONValue.int(w["sequence"]), seq >= 1,
                  let digest = JSONValue.string(w["manifest_sha256"]), UpdateProducts.isDigest(digest),
                  let reason = JSONValue.string(w["reason"]), JSONValue.matches(reason, "^[\\x20\\x21\\x23-\\x5b\\x5d-\\x7e]{0,100}$")
            else { return fail("withdrawn_entry") }
            guard promoted.contains(where: { $0.sequence == seq && $0.manifestSHA256 == digest }) else { return fail("withdrawn_not_promoted") }
            guard withdrawnDigests.insert(digest).inserted else { return fail("withdrawn_duplicate") }
            withdrawn.append(Withdrawal(version: version, sequence: seq, manifestSHA256: digest, reason: reason))
        }

        // Current: the newest promotion, never withdrawn.
        var current: Current?
        if !JSONValue.isNull(s["current"]) {
            guard let c = JSONValue.dictionary(s["current"]), JSONValue.hasExactly(c, ["manifest_sha256", "sequence", "version", "published"]),
                  let digest = JSONValue.string(c["manifest_sha256"]), UpdateProducts.isDigest(digest),
                  let seq = JSONValue.int(c["sequence"]), seq >= 1,
                  let version = JSONValue.string(c["version"]), UpdateProducts.isVersion(version),
                  let published = JSONValue.time(c["published"]) else { return fail("current") }
            guard promoted.contains(where: { $0.sequence == seq && $0.manifestSHA256 == digest }) else { return fail("current_not_promoted") }
            guard seq == highest else { return fail("current_not_newest") }
            guard !withdrawnDigests.contains(digest) else { return fail("current_withdrawn") }
            current = Current(manifestSHA256: digest, sequence: seq, version: version, published: published)
        }

        // Authority keys: unique ids and unique material, at least one active.
        var keys: [AuthorityKey] = []
        var ids = Set<String>(), material = Set<Data>()
        for raw in rawKeys {
            guard let k = JSONValue.dictionary(raw), JSONValue.hasExactly(k, ["key_id", "public_key", "status"]),
                  let id = JSONValue.string(k["key_id"]), let hex = JSONValue.string(k["public_key"]),
                  let key = UpdateKey(keyID: id, publicKeyHex: hex),
                  let status = JSONValue.string(k["status"]), status == "active" || status == "retired" else { return fail("key_entry") }
            guard ids.insert(key.keyID).inserted else { return fail("key_duplicate") }
            guard material.insert(key.publicKey).inserted else { return fail("key_material_repeated") }
            keys.append(AuthorityKey(key: key, active: status == "active"))
        }
        guard keys.contains(where: \.active) else { return fail("no_active_key") }

        return .success(UpdateState(product: product, sequence: sequence, issued: issued, current: current,
                                    highestPromotedSequence: highest, promoted: promoted, withdrawn: withdrawn,
                                    authorityKeys: keys, previousProduct: previous, nextProduct: next))
    }
}

/// The app's signed release manifest (design §8.2): the CLI's schema 1, the two macOS artifacts, and the identities the
/// staged copy must have. `manifest_sha256`, which the state and the authority name a release by, is the SHA-256 of
/// the manifest envelope's **signed payload** (so the envelope's own formatting never changes it).
public struct AppManifest: Equatable, Sendable {
    public struct Artifact: Equatable, Sendable {
        public let url: URL
        public let sha256: String
        public let size: Int64
    }
    public let sequence: Int
    public let version: String
    public let published: Date
    public let expires: Date
    public let zip: Artifact
    public let dmg: Artifact
    public let teamID: String
    public let bundleID: String
    public let starterID: String
    public let appCDHash: String
    public let starterCDHash: String
    public let minMacOS: MacOSVersion
    public let hostAPI: Int
    /// `manifest_sha256`.
    public let digest: String

    static let fields: Set<String> = ["schema", "channel", "sequence", "version", "published", "expires", "platforms", "team_id",
                                      "bundle_id", "starter_id", "app_cdhash", "starter_cdhash", "min_macos", "host_api"]
    public static let zipPlatform = "macos-arm64-zip"
    public static let dmgPlatform = "macos-arm64-dmg"
    /// The CLI's sanity ceiling for one artifact.
    public static let maxArtifactBytes: Int64 = 2 * 1024 * 1024 * 1024

    /// The manifest in `payload` (already authenticated), as `policy` requires it. Its times are checked separately,
    /// against the authority's clock (`isValid(at:)`), so a Mac with a wrong clock still reaches the answer that says so.
    public static func parse(_ payload: Data, policy: UpdatePolicy) -> Result<AppManifest, UpdateCheckFailure> {
        func fail(_ why: String) -> Result<AppManifest, UpdateCheckFailure> { .failure(.manifest(why)) }
        guard let m = JSONValue.object(payload), JSONValue.hasExactly(m, fields) else { return fail("fields") }
        guard JSONValue.int(m["schema"]) == 1 else { return fail("schema") }
        guard JSONValue.string(m["channel"]) == policy.manifestChannel else { return fail("channel") }
        guard let sequence = JSONValue.int(m["sequence"]), sequence >= 1 else { return fail("sequence") }
        guard let version = JSONValue.string(m["version"]), UpdateProducts.isVersion(version) else { return fail("version") }
        guard let published = JSONValue.time(m["published"]), let expires = JSONValue.time(m["expires"]), published < expires
        else { return fail("times") }
        guard let platforms = JSONValue.dictionary(m["platforms"]), Set(platforms.keys) == [zipPlatform, dmgPlatform],
              let zip = artifact(platforms[zipPlatform], name: policy.zipName(version), policy: policy, version: version),
              let dmg = artifact(platforms[dmgPlatform], name: policy.dmgName(version), policy: policy, version: version)
        else { return fail("platforms") }
        guard JSONValue.string(m["team_id"]) == policy.teamID else { return fail("team_id") }
        guard JSONValue.string(m["bundle_id"]) == policy.bundleID else { return fail("bundle_id") }
        guard JSONValue.string(m["starter_id"]) == policy.starterID else { return fail("starter_id") }
        guard let app = JSONValue.string(m["app_cdhash"]), UpdateProducts.isCDHash(app),
              let starter = JSONValue.string(m["starter_cdhash"]), UpdateProducts.isCDHash(starter) else { return fail("cdhash") }
        guard let minText = JSONValue.string(m["min_macos"]), let minMacOS = UpdateProducts.macOSVersion(minText) else { return fail("min_macos") }
        guard let hostAPI = JSONValue.int(m["host_api"]), hostAPI >= 1 else { return fail("host_api") }
        return .success(AppManifest(sequence: sequence, version: version, published: published, expires: expires, zip: zip, dmg: dmg,
                                    teamID: policy.teamID, bundleID: policy.bundleID, starterID: policy.starterID,
                                    appCDHash: app, starterCDHash: starter, minMacOS: minMacOS, hostAPI: hostAPI,
                                    digest: payload.sha256Hex))
    }

    /// Not expired at `time`, and not published more than a day after it (the CLI's allowance).
    public func isValid(at time: Date) -> Bool { expires > time && published <= time.addingTimeInterval(24 * 3600) }

    /// An artifact at exactly `<prefix for this version><name>`, with a digest and a size in range.
    private static func artifact(_ raw: Any?, name: String, policy: UpdatePolicy, version: String) -> Artifact? {
        guard let a = JSONValue.dictionary(raw), JSONValue.hasExactly(a, ["url", "sha256", "size"]),
              let text = JSONValue.string(a["url"]), text == policy.artifactPrefix(version) + name, let url = URL(string: text),
              let digest = JSONValue.string(a["sha256"]), UpdateProducts.isDigest(digest),
              let size = JSONValue.int(a["size"]), size > 0, Int64(size) <= maxArtifactBytes else { return nil }
        return Artifact(url: url, sha256: digest, size: Int64(size))
    }
}

/// The authority's eligibility answer (design §8.3 step 2; the authority's `eligibility`).
public struct EligibilityAnswer: Equatable, Sendable {
    public let product: String
    public let kind: String
    public let manifestSHA256: String
    public let sequence: Int
    public let version: String
    public let nonce: String
    public let clientBundleID: String
    public let stateSequence: Int
    public let eligible: Bool
    public let reason: String
    public let published: Date?
    public let eligibleAt: Date?
    public let issuedAt: Date
    public let expiresAt: Date

    static let fields: Set<String> = ["schema", "product", "kind", "manifest_sha256", "sequence", "version", "nonce", "client_bundle_id",
                                      "state_sequence", "eligible", "reason", "published", "eligible_at", "issued_at", "expires_at"]
    static let reasons: Set<String> = ["ok", "too_new", "withdrawn", "not_current", "unknown_release", "closed", "wrong_client"]

    public static func parse(_ payload: Data) -> Result<EligibilityAnswer, UpdateCheckFailure> {
        func fail(_ why: String) -> Result<EligibilityAnswer, UpdateCheckFailure> { .failure(.answer(why)) }
        func optionalTime(_ v: Any?) -> Date?? { JSONValue.isNull(v) ? .some(nil) : JSONValue.time(v).map { .some($0) } }
        guard let a = JSONValue.object(payload), JSONValue.hasExactly(a, fields), JSONValue.int(a["schema"]) == 1,
              let product = JSONValue.string(a["product"]), let kind = JSONValue.string(a["kind"]),
              let digest = JSONValue.string(a["manifest_sha256"]), let sequence = JSONValue.int(a["sequence"]),
              let version = JSONValue.string(a["version"]), let nonce = JSONValue.string(a["nonce"]),
              let bundle = JSONValue.string(a["client_bundle_id"]), let stateSequence = JSONValue.int(a["state_sequence"]),
              let eligible = JSONValue.bool(a["eligible"]), let reason = JSONValue.string(a["reason"]), reasons.contains(reason),
              let published = optionalTime(a["published"]), let eligibleAt = optionalTime(a["eligible_at"]),
              let issuedAt = JSONValue.time(a["issued_at"]), let expiresAt = JSONValue.time(a["expires_at"])
        else { return fail("fields") }
        // Eligible only with `ok`, and then with the times that say why.
        guard eligible == (reason == "ok") else { return fail("eligible_reason") }
        if eligible, published == nil || eligibleAt == nil { return fail("eligible_times") }
        guard expiresAt > issuedAt, expiresAt.timeIntervalSince(issuedAt) <= UpdateChecker.answerValidity else { return fail("validity") }
        return .success(EligibilityAnswer(product: product, kind: kind, manifestSHA256: digest, sequence: sequence, version: version,
                                          nonce: nonce, clientBundleID: bundle, stateSequence: stateSequence, eligible: eligible,
                                          reason: reason, published: published, eligibleAt: eligibleAt, issuedAt: issuedAt,
                                          expiresAt: expiresAt))
    }
}

/// The formats the authority fixes (`authority/src/authority.js`).
public enum UpdateProducts {
    public static func isProduct(_ s: String) -> Bool { JSONValue.matches(s, "^[a-z0-9-]{1,40}$") }
    public static func isDigest(_ s: String) -> Bool { JSONValue.matches(s, "^[0-9a-f]{64}$") }
    public static func isCDHash(_ s: String) -> Bool { JSONValue.matches(s, "^[0-9a-f]{40}$") }
    public static func isVersion(_ s: String) -> Bool { JSONValue.matches(s, "^[0-9]{1,5}\\.[0-9]{1,5}\\.[0-9]{1,5}$") }

    /// `14.0` or `14.0.1`.
    public static func macOSVersion(_ s: String) -> MacOSVersion? {
        guard JSONValue.matches(s, "^[0-9]{1,3}\\.[0-9]{1,3}(\\.[0-9]{1,3})?$") else { return nil }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 2 || parts.count == 3, !parts.contains(nil) else { return nil }
        let n = parts.map { $0! }
        return MacOSVersion(major: n[0], minor: n[1], patch: n.count > 2 ? n[2] : 0)
    }

    /// `a` is newer than `b` (both `x.y.z`).
    public static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").compactMap { Int($0) }, pb = b.split(separator: ".").compactMap { Int($0) }
        guard pa.count == 3, pb.count == 3 else { return false }
        return pa.lexicographicallyPrecedes(pb) == false && pa != pb
    }

}

/// A macOS version, as the manifest's `min_macos` and this Mac state it.
public struct MacOSVersion: Equatable, Sendable {
    public let major: Int, minor: Int, patch: Int
    public init(major: Int, minor: Int, patch: Int) { self.major = major; self.minor = minor; self.patch = patch }
    public static var running: MacOSVersion {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return MacOSVersion(major: v.majorVersion, minor: v.minorVersion, patch: v.patchVersion)
    }
    public func isAtLeast(_ minimum: MacOSVersion) -> Bool {
        [major, minor, patch].lexicographicallyPrecedes([minimum.major, minimum.minor, minimum.patch]) == false
    }
}
