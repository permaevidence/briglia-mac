import Darwin
import Foundation
import os

// The window writes these records. Placement reads the same formats before the window resumes setup or a leave.
extension HostPaths {
    package var onboarding: URL { support.deletingLastPathComponent().appendingPathComponent("onboarding.json") }
    package var leave: URL { support.deletingLastPathComponent().appendingPathComponent("leave.json") }
}

/// The app's own small record (plan §9.3, §21.3): what was accepted, whether
/// setup was finished once, the language. Nothing of Briglia's is in it.
public struct AppOnboarding: Codable, Equatable, Sendable {
    public init() {}
    public var termsAccepted = 0
    public var warningAccepted = 0
    public var setupCompleted = false
    /// Registration can precede setup completion and survive a return to the permissions screen.
    /// With this field absent, older builds' incomplete setup counts as a leave.
    /// Those records cannot distinguish a leave from reopening setup while still registered.
    package var registrationRequested: Bool?
    /// Set before this onboarding installs the CLI. A matching install can still
    /// own pending provider changes on relaunch.
    package var providerSetupPending: Bool?
    public var emailStepSeen = false
    public var language: String?
    /// The Documents folder as the app last found it (`DocumentsAccess`); nil: not asked yet.
    public var documents: String?
    /// "Not now" was chosen where the chat offers to connect an iPhone.
    public var phoneOfferClosed: Bool?
    /// A tool for documents and media could not be installed. Asked for again at the next launch, and said meanwhile.
    public var toolsFailed: Bool?
    public static let termsVersion = 1
    public static let warningVersion = 1
}

/// A registration the window has yet to save. Count by file so independent support folders
/// and overlapping windows cannot clear each other's pending intent.
package final class PendingRegistration {
    private static let counts = OSAllocatedUnfairLock(initialState: [String: Int]())
    private let path: String
    private var record: Int32 = -1

    package init(_ file: URL) {
        path = file.path
        Self.counts.withLock { $0[file.path, default: 0] += 1 }
        markCurrentRecord()
    }

    /// A second copy can be placing in another process. Hold a shared lock on the
    /// visible record, including after a rename succeeded but the folder flush failed.
    package func markCurrentRecord() {
        let current = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_SHLOCK)
        guard current >= 0 else { return }
        if record >= 0 { close(record) }
        record = current
    }

    deinit {
        if record >= 0 { close(record) }
        Self.counts.withLock { [path] counts in
            counts[path, default: 0] -= 1
            if counts[path] == 0 { counts[path] = nil }
        }
    }

    static func exists(at file: URL) -> Bool {
        if counts.withLock({ $0[file.path] != nil }) { return true }
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK)
        if fd < 0 { return errno == EWOULDBLOCK }
        close(fd)
        return false
    }
}

/// "Stop using the app" (Beta B design §7.1): one recorded operation. Its phase lives in the app's support folder
/// (`leave.json`), outside the starter, so the window can finish it after the starter is gone, and a crash resumes it.
///
/// 1. stopping: Off through the normal Stop, decided only on what the starter observed after the leave was recorded
///    (or after [Try again]). Nothing advances until such an observation shows that Off settled. An Off that is
///    already true is done at once.
/// 2. unregistering: the background item is unregistered.
/// 3. verifying: launchd no longer knows the label, no starter of this bundle runs, no Briglia it started runs.
/// 4. done (the result sheet: how to use Briglia in Terminal) or failed (the sheet names what is left).
public struct AppLeaveRecord: Codable, Equatable, Sendable {
    /// Keep a completed leave until the starter has reconciled any deferred
    /// request, even if it wasn't running when the window finished setup.
    package static func finish(at file: URL) -> Bool {
        let completed = file.appendingPathExtension("completed")
        if rename(file.path, completed.path) != 0 {
            guard errno == ENOENT, JSONFile.read(Self.self, at: completed).value != nil else { return false }
        }
        return JSONFile.syncFolder(file.deletingLastPathComponent())
    }

    public enum Phase: String, Codable, Sendable { case stopping, unregistering, verifying, done, failed }
    public var phase: Phase
    public var started: Date
    /// When the current phase began (verification's bound is measured from here).
    public var phaseAt: Date
    /// The adopted Briglia, as it was when the user pressed: the result sheet names its path, and verification looks
    /// for a Briglia started from it by this app.
    public var executable: String
    /// Its data root, as it was when the user pressed (nil in a record written before it was kept). Off is decided only
    /// on a pass that looked at this installation.
    public var dataRoot: String?
    /// Off was asked for (a Stop sent, or the busy question shown, by the leave or by the user's own press while the
    /// leave waits for Off) and has not been asked again since. A leave found in this state, also after the app quit,
    /// asks again only on [Try again]: the user may have said no. A stopping record that does not say (written before
    /// this was kept) counts as asked.
    public var offAsked: Bool = false
    /// macOS did not confirm the unregister (no answer within the bound, or a refusal): said with what is left.
    public var unregisterUnconfirmed: Bool = false
    /// What is left when verification failed: facts such as "label" (still there) or "label?" (could not be told);
    /// words are made when shown, in the language of the moment.
    public var left: [String] = []
    /// There were several assistants when the user pressed. Once the starter is gone, nothing else says so.
    public var others: Bool = false
    /// What they are called, as the window showed them. The list itself is gone while the app is being left.
    public var names: [String: String] = [:]
    /// The names of those that were still open in a Terminal window of their own when the rest was off. "?" alone: that
    /// could not be told.
    public var open: [String] = []
    public init(phase: Phase, started: Date, phaseAt: Date, executable: String, dataRoot: String? = nil, offAsked: Bool = false,
                unregisterUnconfirmed: Bool = false, left: [String] = [], others: Bool = false) {
        self.phase = phase; self.started = started; self.phaseAt = phaseAt; self.executable = executable; self.dataRoot = dataRoot
        self.offAsked = offAsked; self.unregisterUnconfirmed = unregisterUnconfirmed; self.left = left; self.others = others
    }
    enum CodingKeys: String, CodingKey { case phase, started, phaseAt, executable, dataRoot, offAsked, unregisterUnconfirmed, left, others, names, open }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        phase = try c.decode(Phase.self, forKey: .phase)
        started = try c.decode(Date.self, forKey: .started)
        phaseAt = try c.decode(Date.self, forKey: .phaseAt)
        executable = try c.decode(String.self, forKey: .executable)
        dataRoot = try c.decodeIfPresent(String.self, forKey: .dataRoot)
        // Whether Off was asked cannot be told from an older stopping record: as asked, so only [Try again] asks again.
        offAsked = try c.decodeIfPresent(Bool.self, forKey: .offAsked) ?? (phase == .stopping)
        unregisterUnconfirmed = try c.decodeIfPresent(Bool.self, forKey: .unregisterUnconfirmed) ?? false
        left = try c.decodeIfPresent([String].self, forKey: .left) ?? []
        others = try c.decodeIfPresent(Bool.self, forKey: .others) ?? false
        names = try c.decodeIfPresent([String: String].self, forKey: .names) ?? [:]
        open = try c.decodeIfPresent([String].self, forKey: .open) ?? []
    }
}
