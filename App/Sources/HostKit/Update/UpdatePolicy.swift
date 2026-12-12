import Foundation

/// Everything an update check trusts and where it asks (design §8.2–§8.5, §19). A release build has exactly one,
/// compiled in; nothing in the environment or on disk can change it.
public struct UpdatePolicy: Equatable, Sendable {
    /// The product this build was built with: where the chain walk starts (§19).
    public var product: String
    /// The manifest envelope's channel.
    public var manifestChannel: String
    /// The app release key(s): the manifest and every state of the chain must verify with these (§8.4).
    public var releaseKeys: [UpdateKey]
    /// The update authority, `https://…` (lab and VM builds may use loopback).
    public var authority: URL
    /// The signed manifest of the latest release (the metadata release's asset, §18 N7).
    public var manifestURL: URL
    /// The only hosts the manifest's read may be redirected to (GitHub sends a release asset through its download
    /// hosts). The authority's reads are never redirected.
    public var manifestRedirectHosts: Set<String>
    /// Where a release's artifacts are, `{version}` standing for its version (the candidate release, §18 N7).
    public var artifactPrefixTemplate: String
    public var zipNameTemplate: String
    public var dmgNameTemplate: String
    /// The lowest state sequence this build accepts for `product`, compiled in (§8.3 step 1).
    public var stateFloor: Int
    /// This build's own release sequence and version (§8.5: the floor is at least this).
    public var buildSequence: Int
    public var buildVersion: String
    /// The identities a release of this app must have (§8.2, §8.5 step 4).
    public var teamID: String
    public var bundleID: String
    public var starterID: String
    /// What the staged copy must be (§8.5 step 4): the one bundle in the release zip, the designated requirement each
    /// executable must satisfy, and whether macOS must assess the app as notarized (a lab build's test copies are not).
    public var appBundleName: String
    public var appRequirement: String
    public var starterRequirement: String
    public var requireNotarization: Bool

    public static let githubRedirectHosts: Set<String> = ["github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"]

    public init(product: String, manifestChannel: String, releaseKeys: [UpdateKey], authority: URL, manifestURL: URL,
                manifestRedirectHosts: Set<String> = UpdatePolicy.githubRedirectHosts, artifactPrefixTemplate: String, zipNameTemplate: String = "Briglia-{version}.zip",
                dmgNameTemplate: String = "Briglia-{version}.dmg", stateFloor: Int, buildSequence: Int, buildVersion: String,
                teamID: String, bundleID: String, starterID: String, appBundleName: String = "Briglia.app",
                appRequirement: String? = nil, starterRequirement: String? = nil, requireNotarization: Bool = true) {
        self.product = product; self.manifestChannel = manifestChannel; self.releaseKeys = releaseKeys
        self.authority = authority; self.manifestURL = manifestURL; self.manifestRedirectHosts = manifestRedirectHosts
        self.artifactPrefixTemplate = artifactPrefixTemplate
        self.zipNameTemplate = zipNameTemplate; self.dmgNameTemplate = dmgNameTemplate; self.stateFloor = stateFloor
        self.buildSequence = buildSequence; self.buildVersion = buildVersion; self.teamID = teamID; self.bundleID = bundleID
        self.starterID = starterID; self.appBundleName = appBundleName
        self.appRequirement = appRequirement ?? Self.developerIDRequirement(identifier: bundleID, teamID: teamID)
        self.starterRequirement = starterRequirement ?? Self.developerIDRequirement(identifier: starterID, teamID: teamID)
        self.requireNotarization = requireNotarization
    }

    /// Signed by this team's Developer ID certificate, with this identifier (§8.5 step 4).
    public static func developerIDRequirement(identifier: String, teamID: String) -> String {
        "identifier \"\(identifier)\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and "
            + "certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"\(teamID)\""
    }

    public func artifactPrefix(_ version: String) -> String { artifactPrefixTemplate.replacingOccurrences(of: "{version}", with: version) }
    public func zipName(_ version: String) -> String { zipNameTemplate.replacingOccurrences(of: "{version}", with: version) }
    public func dmgName(_ version: String) -> String { dmgNameTemplate.replacingOccurrences(of: "{version}", with: version) }

    // Only the release job can read the staging draft. The app has no job token.
    var publicManifestURL: URL? {
        product == "briglia-mac-staging" ? nil : manifestURL
    }

    public func stateURL(_ product: String) -> URL {
        authority.appendingPathComponent("v1").appendingPathComponent("state").appendingPathComponent(product)
    }

    public func eligibilityURL(_ product: String) -> URL? {
        var parts = URLComponents(url: authority.appendingPathComponent("v1").appendingPathComponent("eligibility"),
                                  resolvingAgainstBaseURL: false)
        parts?.queryItems = [URLQueryItem(name: "product", value: product)]
        return parts?.url
    }

    /// Release and VM builds each have a fixed policy. A lab build (the lab and the tester)
    /// reads its own from `lab-update-policy.json` in its support folder (a local authority, its own key, test copies
    /// not notarized); without that file it too has the release one, which fails closed.
    public static var current: UpdatePolicy {
        #if DRIVER
        return .vm
        #elseif LAB
        return labUpdatePolicy(at: Flavor.supportFolder().appendingPathComponent("lab-update-policy.json")) ?? .release
        #else
        return .release
        #endif
    }

    #if DRIVER
    // B7 test release key for disposable virtual Macs only. Keep the short product name as a
    // StaticString so the bundle scan sees its bytes even in an optimized arm64 build.
    private static let vm = UpdatePolicy(
        product: String(describing: "briglia-mac-vm" as StaticString), manifestChannel: release.manifestChannel,
        releaseKeys: [UpdateKey(keyID: "briglia-disposable-vm-test-release-v1-167d04161da4648b",
                                publicKeyHex: "167d04161da4648bc1a554702ce086f5b27dabdf2bd2ccbad66a59b9e8679785")!],
        authority: URL(string: "http://127.0.0.1:47391/")!,
        manifestURL: URL(string: "http://127.0.0.1:47391/macapp-manifest.sig.json")!,
        manifestRedirectHosts: [], artifactPrefixTemplate: "http://127.0.0.1:47391/download/v{version}/",
        stateFloor: release.stateFloor, buildSequence: release.buildSequence, buildVersion: release.buildVersion,
        teamID: release.teamID, bundleID: Flavor.bundleID, starterID: Flavor.hostLabel, appBundleName: Flavor.appName + ".app")
    #endif

    #if LAB
    /// A lab build's policy from `file`: `authority`, `manifest_url` and `artifact_prefix` (HTTPS, or `http://127.0.0.1`
    /// for a local one), `release_keys` [{`key_id`, `public_key`}] and `state_floor`. The identities are this build's
    /// own, signed by this team's Developer ID; the copies are not notarized. Anything else, or anything missing: nil.
    public static func labUpdatePolicy(at file: URL) -> UpdatePolicy? {
        guard let data = labFile(file), let o = JSONValue.object(data),
              JSONValue.hasExactly(o, ["authority", "manifest_url", "artifact_prefix", "release_keys", "state_floor"]),
              let authority = labURL(o["authority"]), let manifest = labURL(o["manifest_url"]),
              let prefix = JSONValue.string(o["artifact_prefix"]), prefix.hasSuffix("/"), prefix.contains("{version}"), labURL(prefix) != nil,
              let keyList = o["release_keys"] as? [Any], !keyList.isEmpty,
              let floor = JSONValue.int(o["state_floor"]), floor >= 1 else { return nil }
        var keys: [UpdateKey] = []
        for raw in keyList {
            guard let k = JSONValue.dictionary(raw), JSONValue.hasExactly(k, ["key_id", "public_key"]),
                  let id = JSONValue.string(k["key_id"]), let hex = JSONValue.string(k["public_key"]),
                  let key = UpdateKey(keyID: id, publicKeyHex: hex) else { return nil }
            keys.append(key)
        }
        return UpdatePolicy(product: release.product, manifestChannel: release.manifestChannel, releaseKeys: keys, authority: authority,
                            manifestURL: manifest, manifestRedirectHosts: [], artifactPrefixTemplate: prefix, stateFloor: floor,
                            buildSequence: Flavor.releaseSequence, buildVersion: Flavor.releaseVersion, teamID: Flavor.teamID,
                            bundleID: Flavor.bundleID, starterID: Flavor.hostLabel, appBundleName: Flavor.appName + ".app",
                            requireNotarization: false)
    }

    /// The largest lab policy file read.
    static let labFileLimit = 64 << 10

    /// The file at `url`, only if it is a regular file (no link, nothing that could keep a read waiting) of at most
    /// `labFileLimit` bytes.
    static func labFile(_ url: URL) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= labFileLimit else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while data.count <= labFileLimit {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { return data }
            data.append(buffer, count: n)
        }
        return nil
    }

    private static func labURL(_ raw: Any?) -> URL? {
        let text = (raw as? String) ?? ""
        guard let url = URL(string: text.replacingOccurrences(of: "{version}", with: "0.0.0")), url.user == nil, url.password == nil,
              url.scheme == "https" || (url.scheme == "http" && url.host == "127.0.0.1") else { return nil }
        return URL(string: text)
    }
    #endif

    /// The release build's policy. The app release key (§8.4) and the authority's address are fixed at B8, with the
    /// account steps; until then the key list is empty, so every check of a release build fails closed ("Couldn't
    /// check for updates") and nothing is ever offered or installed.
    public static let release = UpdatePolicy(
        product: "briglia-mac", manifestChannel: "briglia-mac", releaseKeys: [],
        authority: URL(string: "https://briglia-update-authority.invalid")!,
        manifestURL: URL(string: "https://github.com/permaevidence/briglia-mac/releases/latest/download/macapp-manifest.sig.json")!,
        artifactPrefixTemplate: "https://github.com/permaevidence/briglia-mac/releases/download/v{version}/",
        stateFloor: 1, buildSequence: Flavor.releaseSequence, buildVersion: Flavor.releaseVersion,
        teamID: Flavor.teamID, bundleID: Flavor.bundleID, starterID: Flavor.hostLabel)
}
