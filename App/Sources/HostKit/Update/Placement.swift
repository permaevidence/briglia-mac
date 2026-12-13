import Darwin
import Foundation
import Security
import ServiceManagement
import StarterCore

public enum PlacementRequest: Equatable, Sendable {
    case inspect
    case move(URL)
    case replace(URL)
}

public enum PlacementResult: Equatable, Sendable {
    case installed, open(URL), move(URL), replace(URL)
    /// The window is still waiting for Launch Services to answer.
    case waitingForLaunch
    case busy, moveFailed, replacementFailed, damaged, ineligible(URL)
    case offline, withdrawn, notPromoted, unverified
}

/// Exit codes of the starter's `--selftest --check-background`. Older installed
/// starters also report .notFound as 2. Only the caller knows whether registration is expected.
package enum PlacementProbeExit: Int32 {
    case passed = 0, notFound = 2, unreadable = 3

    package init(status: SMAppService.Status) {
        switch status {
        case .enabled, .requiresApproval, .notRegistered: self = .passed
        case .notFound: self = .notFound
        @unknown default: self = .unreadable
        }
    }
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
    /// The moved copy's quarantine: whether it carries one, and its removal from every item of the copy
    /// (`move(to:)` says when). Stand-ins in tests.
    var quarantined: @Sendable (URL) -> Bool = { AppPlacement.hasQuarantine($0) }
    var clearQuarantine: @Sendable (URL) -> Bool = { AppPlacement.removeQuarantine(under: $0) }
    /// The copies this process placed (in memory only): the evidence that lets Try again recognise its own copy.
    var placedCopies: PlacedCopies = .shared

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

    private enum Registration { case expected, notExpected, unreadable }

    /// The window saves the setup reset before removing a finished leave. Adoption survives both.
    /// A missing onboarding file after adoption is not a reset. Older resets have no registrationRequested field.
    private static func registrationExpectation(_ paths: HostPaths) -> Registration {
        let adoption = JSONFile.read(Adoption.self, at: paths.adoption)
        let onboarding = JSONFile.read(AppOnboarding.self, at: paths.onboarding)
        let leave = JSONFile.read(AppLeaveRecord.self, at: paths.leave)
        guard !adoption.isNotKnown, !onboarding.isNotKnown, !leave.isNotKnown else { return .unreadable }
        guard let adopted = adoption.value else { return .notExpected }
        if let record = leave.value {
            // Stopping is cancellable and still needs the starter. Once Off has settled the
            // window commits to unregistering, but only for the installation it observed.
            guard record.phase != .stopping, record.executable == adopted.executable,
                  record.dataRoot == adopted.dataRoot else { return .expected }
            return .notExpected
        }
        guard let setup = onboarding.value, !setup.setupCompleted, setup.registrationRequested != true else { return .expected }
        return .notExpected
    }

    /// N9 still treats .notFound as damage while this installation expects its background item.
    /// Update proof A still requires exit zero. Proof C requires an enabled, authenticated starter.
    private func starterHealthy(_ app: URL) -> Bool {
        guard let code = selftest(app), let result = PlacementProbeExit(rawValue: code) else { return false }
        return Self.starterHealthy(result, paths: paths)
    }

    static func starterHealthy(_ result: PlacementProbeExit, paths: HostPaths) -> Bool {
        // Check before reading the records so a successful retry cannot clear the pending
        // intent between reading an old reset and deciding whether to accept it.
        if result == .notFound, PendingRegistration.exists(at: paths.onboarding) { return false }
        let registration = registrationExpectation(paths)
        guard registration != .unreadable else { return false }
        switch result {
        case .passed: return true
        case .notFound: return registration == .notExpected
        case .unreadable: return false
        }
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
            if starterHealthy(app), PlacementObject.at(app) == object {
                // Try again after this process's own move failed its final self check: the same exception, the
                // same evidence, so macOS still asks only once.
                let pair = placedCopies.contains(object) ? ownPair() : nil
                guard clearPlacedQuarantine(app, object: object, pair: pair) else { return .moveFailed }
                return .open(app)
            }
        }
        guard case .replace(let chosen) = request, chosen.path == app.path else { return .replace(app) }
        return await replace(app, damaged: object, holding: hold)
    }

    /// One Gatekeeper prompt per download (the owner's narrow exception, 2026-12-12; the usual move-to-Applications
    /// pattern for a notarized app). This build is running: `ownPair()` bound it to the release requirement, and a
    /// quarantined Developer ID app runs only after Gatekeeper's check and the user's approval. The copy this
    /// process placed inherits that launch's quarantine, so macOS would ask again for the same bytes. Only a copy this
    /// process placed loses it, only after its self check passed and, checked again right here, the same folder, the
    /// running build's CDHashes and its Developer ID team. Never anything outside the copy, never an assessment
    /// override. True: nothing to remove, or the removal was attempted (a failed removal still opens; macOS asks
    /// once more). False: this is no longer the copy that was checked; do not open it.
    private func clearPlacedQuarantine(_ copy: URL, object: PlacementObject, pair: UpdateIdentity.Pair?) -> Bool {
        guard placedCopies.contains(object), quarantined(copy) else { return true }
        guard let pair, PlacementObject.at(copy) == object, swapper.identity(copy) == .pair(pair),
              belongs(copy, policy) else { return false }
        _ = clearQuarantine(copy)
        return true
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
        // Refuse unreadable records before the exchange. Re-read them after the destination probe.
        guard Self.registrationExpectation(paths) != .unreadable,
              case .directory(let device, let inode)? = PlacementObject.at(source),
              checked(source, manifest: nil), let pair = ownPair(),
              let parent = UpdateStaging.openFolder(target.deletingLastPathComponent().path, create: true) else { return .moveFailed }
        defer { close(parent) }
        guard PlacementObject.at(target) == .absent, let (folder, app) = stage(target, manifest: nil) else { return .moveFailed }
        var moved = false
        defer {
            if folder.remove(), moved { folder.removeEmptyPlacementRoot(for: target, parent: parent) }
        }
        guard swapper.identity(app) == .pair(pair), let object = PlacementObject.at(app), object != .absent,
              folder.stillHere() else { return .moveFailed }
        // Noted before the exchange: a rename that lands but whose folder flush fails (`.unsure`) still leaves a copy
        // that Try again must recognise. The note alone grants nothing; every check below runs again at that time.
        placedCopies.note(object)
        guard folder.exchangeUnpacked(app.lastPathComponent, with: target, intoEmptyPath: true) == .done,
              PlacementObject.at(target) == object, swapper.identity(target) == .pair(pair) else { return .moveFailed }
        moved = true
        // Test the starter at its final location. The path must still name the same directory
        // and both signatures must still validate against the running build when it returns.
        guard starterHealthy(target), PlacementObject.at(target) == object,
              swapper.identity(target) == .pair(pair) else { return .moveFailed }
        guard clearPlacedQuarantine(target, object: object, pair: pair) else { return .moveFailed }
        // Never delete the only copy. A disk image (including a translocated bundle) stays intact.
        if !readOnly(source), swapper.identity(source) == .pair(pair),
           let from = UpdateStaging.openFolder(source.deletingLastPathComponent().path) {
            _ = UpdateStaging.removeTree(from, source.lastPathComponent, expect: (device, inode))
            close(from)
        }
        return .open(target)
    }
}

extension AppPlacement {
    /// The folders this process placed, by device and inode. In memory only: a relaunch forgets them, and its
    /// Try again then accepts the second prompt.
    public final class PlacedCopies: @unchecked Sendable {
        public static let shared = PlacedCopies()
        private let lock = NSLock()
        private var objects: [PlacementObject] = []
        public init() {}
        func note(_ object: PlacementObject) { lock.lock(); objects.append(object); lock.unlock() }
        func contains(_ object: PlacementObject) -> Bool { lock.lock(); defer { lock.unlock() }; return objects.contains(object) }
    }

    private static let quarantineAttribute = "com.apple.quarantine"

    /// Whether the folder itself carries a quarantine (never following a link).
    static func hasQuarantine(_ url: URL) -> Bool {
        getxattr(url.path, quarantineAttribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    /// Removes the quarantine from the folder and every item under it. FileManager's enumerator never descends into
    /// a link and XATTR_NOFOLLOW acts on a link itself, so nothing outside the copy is touched. True when every item
    /// is now without it (an item that had none counts as done).
    static func removeQuarantine(under root: URL) -> Bool {
        final class Outcome: @unchecked Sendable { var ok = true }
        let outcome = Outcome()
        outcome.ok = removeQuarantine(at: root.path)
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [],
                                                          errorHandler: { _, _ in outcome.ok = false; return true })
        else { return false }
        for case let item as URL in walker where !removeQuarantine(at: item.path) { outcome.ok = false }
        return outcome.ok
    }

    private static func removeQuarantine(at path: String) -> Bool {
        removexattr(path, quarantineAttribute, XATTR_NOFOLLOW) == 0 || errno == ENOATTR
    }
}
