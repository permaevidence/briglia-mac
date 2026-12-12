import Darwin
import Foundation
import Security
import StarterCore

public enum PlacementRequest: Equatable, Sendable {
    case inspect
    case move(URL)
    case replace(URL)
}

public enum PlacementResult: Equatable, Sendable {
    case installed, open(URL), move(URL), replace(URL)
    case busy, moveFailed, replacementFailed, damaged, ineligible(URL)
    case offline, withdrawn, notPromoted, unverified
}

/// Runs on the window's update desk, before any setup, polling or registration. Only the two
/// button requests can place a bundle. Each looks again under the lock in case another copy won.
public struct AppPlacement: Sendable {
    let source: URL
    let bundleVersion: Int
    let system: URL
    let personal: URL
    let checker: UpdateChecker
    let swapper: UpdateSwapper
    var tools: UpdateTools
    private var paths: HostPaths { swapper.paths }
    private var policy: UpdatePolicy { checker.policy }

    var belongs: @Sendable (URL, UpdatePolicy) -> Bool = { AppPlacement.signedByTeam($0, $1) }
    /// Bind self-checks and copies to the code actually running, even if its path has since changed.
    var running: @Sendable (String, String) -> Bool = { hash, requirement in
        guard let image = Proc.image(of: getpid()) else { return false }
        return UpdateProofs.liveImage(image, expectedCDHash: hash, requirement: requirement)
    }
    var writable: @Sendable (URL) -> Bool = { access($0.path, W_OK) == 0 }
    var readOnly: @Sendable (URL) -> Bool = {
        (try? $0.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? true
    }
    /// The installed starter reads its own background item's status, before normal startup.
    var selftest: @Sendable (URL) -> Int32? = {
        UpdateProofs.starterExit($0, checkBackground: true, guardProgram: ProofGuard.ownProgram())
    }

    public init(source: URL, bundleVersion: Int, system: URL, personal: URL, checker: UpdateChecker,
                swapper: UpdateSwapper, tools: UpdateTools) {
        self.source = Self.real(source) ?? source
        self.bundleVersion = bundleVersion
        self.system = system
        self.personal = personal
        self.checker = checker
        self.swapper = swapper
        self.tools = tools
    }

    /// Signing metadata can still identify our bundle when a resource has been damaged. It is
    /// sufficient only for discovery. No code runs on this evidence alone.
    private static func signedByTeam(_ app: URL, _ policy: UpdatePolicy) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let team = "identifier \"\(policy.bundleID)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(policy.teamID)\""
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(team as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: UInt32(kSecCSBasicValidateOnly)), requirement) == errSecSuccess
    }

    private static func real(_ url: URL) -> URL? {
        guard let path = realpath(url.path, nil) else { return nil }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }

    private func ownPair() -> UpdateIdentity.Pair? {
        guard case .pair(let pair) = swapper.identity(source), running(pair.app, policy.appRequirement) else { return nil }
        return pair
    }

    private func underApplications(_ app: URL) -> Bool {
        guard let parent = Self.real(app.deletingLastPathComponent()) else { return false }
        return [system, personal].contains { root in
            guard case .directory? = PlacementObject.at(root), let path = Self.real(root)?.path else { return false }
            return parent.path == path || parent.path.hasPrefix(path + "/")
        }
    }

    /// A renamed bundle counts too. Never follow a link out of Applications or search inside another app.
    private func findInstalled() -> URL? {
        for root in [system, personal] {
            guard case .directory? = PlacementObject.at(root) else { continue }
            let usual = root.appendingPathComponent(policy.appBundleName, isDirectory: false)
            if case .directory? = PlacementObject.at(usual), belongs(usual, policy) { return usual }
            guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                              options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let app as URL in entries where app.pathExtension.lowercased() == "app" {
                entries.skipDescendants()
                if case .directory? = PlacementObject.at(app), underApplications(app), belongs(app, policy) { return app }
            }
        }
        return nil
    }

    /// The update lock creates only the host folder. Both placement and the self check
    /// can be the first to need its parent on a clean Mac.
    private func prepareSupportParent() -> Bool {
        guard let parent = UpdateStaging.openFolder(paths.support.deletingLastPathComponent().path, create: true) else { return false }
        close(parent)
        return true
    }

    public func run(_ request: PlacementRequest) async -> PlacementResult {
        guard case .directory? = PlacementObject.at(source) else { return .moveFailed }
        if underApplications(source) { return await installedStart() }
        guard prepareSupportParent() else { return .busy }
        guard let hold = UpdateLockHold.take(paths, limit: 1) else { return .busy }
        defer { hold.release() }
        let record = UpdateTransactionFile.read(paths)
        guard !record.isNotKnown else { return .busy }
        if let app = findInstalled() {
            return await inspect(app, request, hold)
        }
        // An interrupted exchange can leave an empty destination. Trust only a real Applications
        // parent and an absent app entry, never a path leading through a link or a foreign bundle.
        if let t = record.value, t.protectsStaging || (t.replacement != nil && t.phase == .rolledBack) {
            let app = URL(fileURLWithPath: t.installed)
            guard app.pathExtension == "app", underApplications(app), PlacementObject.at(app) == .absent,
                  let fd = UpdateStaging.openFolder(app.deletingLastPathComponent().path) else { return .busy }
            close(fd)
            return await inspect(app, request, hold)
        }
        let target = (writable(system) ? system : personal).appendingPathComponent(policy.appBundleName)
        if case .replace(let previous) = request, underApplications(previous), previous.pathExtension == "app",
           PlacementObject.at(previous) == .absent, let fd = UpdateStaging.openFolder(previous.deletingLastPathComponent().path) {
            close(fd)
            return await replace(previous, damaged: .absent, holding: hold)
        }
        guard case .move(let chosen) = request, chosen.path == target.path else { return .move(target) }
        return move(to: target)
    }

    /// Until adoption, even a copy dragged straight into Applications needs release-key
    /// evidence for its own build. An adopted installation can still start offline.
    private func installedStart() async -> PlacementResult {
        if let t = UpdateTransactionFile.read(paths).value, t.installed == source.path, t.replacement != nil {
            if t.unfinished {
                guard let hold = UpdateLockHold.take(paths, limit: 1) else { return .busy }
                let recovered = swapper.recover(installed: source, holding: hold)
                hold.release()
                if recovered == .rolledBack { return .replacementFailed }
                if recovered == .damaged { return .damaged }
                guard recovered == .awaitingStarter else { return .busy }
            } else if t.phase == .damaged { return .damaged }
            else if t.phase == .rolledBack, t.replacement == PlacementObject.at(source) { return .replacementFailed }
        }
        guard JSONFile.read(Adoption.self, at: paths.adoption).value == nil else { return .installed }
        guard let pair = ownPair() else { return .unverified }
        guard prepareSupportParent() else { return .busy }
        switch await checker.selfCheck(appCDHash: pair.app) {
        case .promoted: return .installed
        case .withdrawn: return .withdrawn
        case .notPromoted: return .notPromoted
        case .couldNotCheck(.network): return .offline
        case .couldNotCheck: return .unverified
        }
    }

    private func inspect(_ app: URL, _ request: PlacementRequest, _ hold: UpdateLockHold) async -> PlacementResult {
        guard let recovered = swapper.recover(installed: app, holding: hold),
              let object = PlacementObject.at(app) else { return .busy }
        let record = UpdateTransactionFile.read(paths)
        guard !record.isNotKnown else { return .busy }
        let interrupted = record.value.map { t in
            t.installed == app.path && (t.phase == .damaged || (t.unfinished && recovered != .awaitingStarter)
                || (t.replacement == object && t.phase == .rolledBack))
        } ?? false
        guard object == .absent || belongs(app, policy) else { return .busy }
        if !interrupted, recovered != .damaged, object != .absent,
           UpdateStagedCheck.signatures(app, manifest: nil, policy: policy, tools: tools, assess: false) == nil {
            // Exit 2 means the self-test passed but this bundle's background item was not found.
            // A timeout gives no exit status. Only a clean exit admits the installed copy.
            if selftest(app) == 0, PlacementObject.at(app) == object { return .open(app) }
        }
        guard case .replace(let chosen) = request, chosen.path == app.path else { return .replace(app) }
        return await replace(app, damaged: object, holding: hold)
    }

    /// The source and its copy go through the same checks. No archive or download is involved.
    private func checked(_ app: URL, manifest: AppManifest?) -> Bool {
        UpdateStagedCheck.verify(app, manifest: manifest, policy: policy, tools: tools, versionAllowed: { $0 == bundleVersion }) == nil
    }

    private func stage(_ target: URL, manifest: AppManifest?) -> (UpdateStaging, URL)? {
        let parent = target.deletingLastPathComponent()
        guard case .success(let folder) = UpdateStaging.make(in: UpdateStaging.placementRoot(target), beside: parent) else { return nil }
        let unpacked = folder.folder.appendingPathComponent("unpacked")
        let app = unpacked.appendingPathComponent(policy.appBundleName)
        guard folder.stillHere(), mkdir(unpacked.path, 0o700) == 0,
              (try? FileManager.default.copyItem(at: source, to: app)) != nil,
              folder.stillHere(), folder.isFolder("unpacked", policy.appBundleName),
              checked(app, manifest: manifest), folder.stillHere() else {
            _ = folder.remove()
            return nil
        }
        return (folder, app)
    }

    private func replace(_ target: URL, damaged: PlacementObject, holding hold: UpdateLockHold) async -> PlacementResult {
        guard let pair = ownPair() else { return .replacementFailed }
        // Both answers have their own nonce. Reads and commits use this hold, never another flock.
        let held = checker.holding(hold, paths: paths)
        guard let first = await held.replacement(pair) else { return .ineligible(target) }
        guard checked(source, manifest: first.manifest),
              let (folder, app) = stage(target, manifest: first.manifest) else { return .replacementFailed }
        let staged = StagedUpdate(staging: folder, app: app, manifest: first.manifest)
        defer { staged.discard() }
        guard let final = await held.replacement(pair, boundTo: first.manifest.digest),
              final.manifest == first.manifest, held.monotonic() <= final.decideBefore else { return .ineligible(target) }
        let result = swapper.replace(staged, installed: target, damaged: damaged, holding: hold) {
            held.monotonic() <= final.decideBefore
        }
        if case .verified = result { return .open(target) }
        return .replacementFailed
    }

    private func move(to target: URL) -> PlacementResult {
        guard case .directory(let device, let inode)? = PlacementObject.at(source),
              checked(source, manifest: nil), let pair = ownPair(),
              let parent = UpdateStaging.openFolder(target.deletingLastPathComponent().path, create: true) else { return .moveFailed }
        close(parent)
        guard PlacementObject.at(target) == .absent, let (folder, app) = stage(target, manifest: nil) else { return .moveFailed }
        defer { _ = folder.remove() }
        guard swapper.identity(app) == .pair(pair), let object = PlacementObject.at(app), object != .absent,
              folder.stillHere(),
              folder.exchangeUnpacked(app.lastPathComponent, with: target, intoEmptyPath: true) == .done,
              PlacementObject.at(target) == object, swapper.identity(target) == .pair(pair) else { return .moveFailed }
        // Never delete the only copy. A disk image (including a translocated bundle) stays intact.
        if !readOnly(source), swapper.identity(source) == .pair(pair),
           let from = UpdateStaging.openFolder(source.deletingLastPathComponent().path) {
            _ = UpdateStaging.removeTree(from, source.lastPathComponent, expect: (device, inode))
            close(from)
        }
        return .open(target)
    }
}
