import Darwin
import Foundation
import os
import StarterCore

/// One local observation for assistant display only. It establishes neither
/// publisher provenance nor authority to launch, change settings or write.
/// Copies share revocation. Changes between observations can go undetected.
public struct AssistantDisplayOrigin: Sendable {
    /// Identifies this adoption only. Never a computer or installation ID.
    public let adoptionID: String
    public let installedCDHash: String
    public var executable: String { files.adoption.executable }
    public var dataRoot: String { files.adoption.dataRoot }
    public var hostedEstablished: Bool { files.adoption.hostedEstablished }
    public var hostedConsent: Bool { files.adoption.hostedConsent }
    public let permissionsPassed: String

    private let files: Files
    private let live = OSAllocatedUnfairLock(initialState: true)

    /// Synchronous worker call. The standard home and installed code are
    /// discovered locally, without a destination or pin from the caller.
    public static func acquire() -> Self? {
        #if TESTER
        return nil
        #else
        return Self(currentHome: { FileManager.default.homeDirectoryForCurrentUser },
                    readHash: { UpdateIdentity.cdhash($0) })
        #endif
    }

    #if DEBUG && !TESTER
    static func acquire(temporaryHome: URL, readHash: @escaping @Sendable (URL) -> String?) -> Self? {
        guard !Thread.isMainThread, temporaryHome.isFileURL, !temporaryHome.path.utf8.contains(0),
              let base = realpath(FileManager.default.temporaryDirectory.path, nil) else { return nil }
        defer { free(base) }
        guard temporaryHome.deletingLastPathComponent().path.utf8.elementsEqual(String(cString: base).utf8),
              temporaryHome.lastPathComponent.hasPrefix("display-origin-"),
              let fd = UpdateStaging.openFolder(temporaryHome.path, home: "/") else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_mode & 0o7777 == 0o700 else { return nil }
        return Self(currentHome: { temporaryHome }, readHash: readHash)
    }
    #endif

    private init?(currentHome: @escaping @Sendable () -> URL, readHash: @escaping @Sendable (URL) -> String?) {
        guard !Thread.isMainThread else { return nil }
        let home = currentHome()
        guard home.isFileURL, !home.path.utf8.contains(0),
              let identity = RunnerBinding.directory(home.path),
              let (adoption, owner) = CLIProofFiles.Ownership.readForDisplay(home: home),
              let id = adoption.adoptionID, adoption.lastSeq >= 0,
              // Access given after setup leaves `permissionsBeforeFull` in the record for good. `matches` asks whether
              // it is surely saved.
              adoption.hostedEstablished, adoption.hostedConsent,
              let permission = adoption.permissionsPassed, ["full", "partial", "less"].contains(permission)
        else { return nil }
        let files = Files(home: home, identity: identity, adoption: adoption, owner: owner,
                          currentHome: currentHome, readHash: readHash)
        guard let hash = files.checkedHash() else { return nil }
        self.files = files
        adoptionID = id
        permissionsPassed = permission
        installedCDHash = hash
    }

    /// Memory only. The window's CLI version is absent from adoption.json.
    /// Missing or conflicting window facts retire this acquisition permanently.
    public func matches(_ facts: Snapshot.AdoptionFacts?) -> Bool {
        guard let facts, facts.adoptionID == nil, facts.unconfirmedPromotionFrom == nil,
              facts.executable.utf8.elementsEqual(executable.utf8),
              facts.dataRoot.utf8.elementsEqual(dataRoot.utf8),
              facts.hostedEstablished == hostedEstablished, facts.hostedConsent == hostedConsent,
              facts.permissionsPassed == permissionsPassed else { return retire() }
        return live.withLock { $0 }
    }

    /// Synchronous worker call. Never hold the in-memory lock during I/O.
    /// A concurrent rejection wins even if this read still sees the old files.
    public func revalidate() -> Bool {
        guard !Thread.isMainThread, live.withLock({ $0 }),
              files.checkedHash() == installedCDHash else { return retire() }
        return live.withLock { $0 }
    }

    private func retire() -> Bool {
        live.withLock { $0 = false }
        return false
    }

    private struct Files: Sendable {
        let home: URL
        let identity: ItemIdentity
        let adoption: Adoption
        let owner: CLIProofFiles.Ownership
        let currentHome: @Sendable () -> URL
        let readHash: @Sendable (URL) -> String?

        private func current() -> Bool {
            let expected = currentHome()
            return expected.isFileURL && expected.path.utf8.elementsEqual(home.path.utf8) &&
                RunnerBinding.directory(home.path) == identity && owner.current(home: home, adoption: adoption)
        }

        func checkedHash() -> String? {
            let url = CLIProofFiles.Ownership.executable(home: home)
            guard url.path.utf8.elementsEqual(adoption.executable.utf8), current(),
                  let hash = readHash(url), current(),
                  hash.utf8.count == 40, UpdateProducts.isCDHash(hash) else { return nil }
            return hash
        }
    }
}
