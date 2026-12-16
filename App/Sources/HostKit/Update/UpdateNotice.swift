import Foundation

/// The last update check's result, as the window shows it (design §8.3 "Recorded notices", §8.5). Whoever checked
/// publishes it: the starter at its launch and once a day, the window at its launch, once a day while it runs, and on
/// [Check now] or [Update]. It is kept in the update records (`UpdateRecords.notice`), and results are published in the
/// order their checks began (`serial`), so a late result never replaces a later check's. An offer is shown for 24 hours
/// after its check decided; [Later] hides it until a later check.
public struct UpdateNotice: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case offer
        case upToDate = "up_to_date"
        /// A newer release is current but its wait has not ended: nothing is offered, and the window says up to date.
        case waiting
        case couldNotCheck = "could_not_check"
    }

    /// The check's ticket: its place in the order checks began, across the window and the starter.
    public var serial: Int
    public var kind: Kind
    /// This Mac's clock when the check decided.
    public var checkedAt: Date
    /// The offered release (an offer only).
    public var version: String?
    public var sequence: Int?
    /// Its `manifest_sha256`: [Update] is bound to it.
    public var digest: String?
    // Schema 1 additions. Synthesized Codable uses decodeIfPresent for each.
    public var offerID: String?
    public var hostAPI: Int?
    public var appCDHash: String?
    public var starterCDHash: String?

    static func freshID() -> String {
        var random = SystemRandomNumberGenerator()
        return String(format: "%016llx%016llx", UInt64.random(in: .min ... .max, using: &random), UInt64.random(in: .min ... .max, using: &random))
    }
    /// Why the check could not decide (for the log; Settings says "Couldn't check for updates").
    public var failure: String?
    /// This Mac's clock was more than a day behind the authority's: Settings says "Check this Mac's date and time".
    public var clockBehind: Bool
    /// [Later] was pressed on this notice.
    public var later: Bool

    /// How long an offer stays shown after its check (§8.3).
    public static let offerLifetime: TimeInterval = 24 * 3600

    public init(serial: Int, kind: Kind, checkedAt: Date, version: String? = nil, sequence: Int? = nil, digest: String? = nil,
                failure: String? = nil, clockBehind: Bool = false, later: Bool = false) {
        self.serial = serial; self.kind = kind; self.checkedAt = checkedAt; self.version = version; self.sequence = sequence
        self.digest = digest; self.failure = failure; self.clockBehind = clockBehind; self.later = later
    }

    /// What a check found, at the time it decided.
    public init(_ report: UpdateCheckReport, serial: Int) {
        switch report.outcome {
        case .offer(let o):
            self.init(serial: serial, kind: .offer, checkedAt: report.checkedAt, version: o.manifest.version, sequence: o.manifest.sequence,
                      digest: o.manifest.digest, clockBehind: report.clockBehind)
            offerID = Self.freshID()
            hostAPI = o.manifest.hostAPI
            appCDHash = o.manifest.appCDHash
            starterCDHash = o.manifest.starterCDHash
        case .upToDate: self.init(serial: serial, kind: .upToDate, checkedAt: report.checkedAt, clockBehind: report.clockBehind)
        case .waiting: self.init(serial: serial, kind: .waiting, checkedAt: report.checkedAt, clockBehind: report.clockBehind)
        case .couldNotCheck(let f):
            self.init(serial: serial, kind: .couldNotCheck, checkedAt: report.checkedAt, failure: f.code, clockBehind: report.clockBehind)
        }
    }

    /// The release this notice offers now to the running build:
    /// - an offer decided less than 24 hours ago by this Mac's clock (a check that seems to lie in the future offers
    ///   nothing);
    /// - newer than the running build and above every build that ran here (`floor`, at least the build's own sequence);
    /// - not put off with [Later].
    public func offered(now: Date, floor: Int, buildVersion: String) -> (version: String, digest: String)? {
        guard kind == .offer, !later, let version, let sequence, let digest, now >= checkedAt,
              now.timeIntervalSince(checkedAt) < Self.offerLifetime,
              sequence > floor, UpdateProducts.isNewer(version, than: buildVersion) else { return nil }
        return (version, digest)
    }

    /// Of two copies of the notice, the later check's; of the same check's, one that keeps a [Later] either made.
    public static func later(of a: UpdateNotice?, _ b: UpdateNotice?) -> UpdateNotice? {
        guard let a else { return b }
        guard let b else { return a }
        if a.serial != b.serial { return a.serial > b.serial ? a : b }
        var merged = a
        merged.later = a.later || b.later
        return merged
    }
}

/// The notice, the release floor and the last ticket handed out, as stored together at one moment.
public struct UpdateView: Equatable, Sendable {
    public var notice: UpdateNotice?
    /// Every build of this app that ran here (§8.5).
    public var floor: Int
    public var engineNotices: [UpdateRecords.EngineNotice] = []
    /// The last ticket handed to a check as it began.
    public var checkSerial: Int
    public init(notice: UpdateNotice?, floor: Int, checkSerial: Int) {
        self.notice = notice; self.floor = floor; self.checkSerial = checkSerial
    }

    init(_ r: UpdateRecords) {
        self.init(notice: r.notice, floor: r.releaseFloor, checkSerial: r.checkSerial)
        engineNotices = r.engineNotices
    }

    /// The stored notice while it is the last word: no check that began after it is still to publish (one in flight,
    /// one whose result could not be saved, or one whose notice can no longer be read). Otherwise nothing is current,
    /// and nothing may be offered until a later check publishes.
    public var current: UpdateNotice? {
        guard let notice, notice.serial >= checkSerial else { return nil }
        return notice
    }
}

/// The notice in the update records. Every step is one change to the records under `update.lock`, so a ticket, a
/// result, [Later] and a reader each see the records whole, and anything that cannot be had fails closed.
public enum UpdateNoticeStore {
    /// Each with the records as that same change left them.
    public enum Published: Equatable, Sendable {
        /// This result is the notice now (as stored, with any [Later] already made on it).
        case published(UpdateView)
        /// A check that began later has published: its notice stays.
        case superseded(UpdateView)
        /// The records could not be had: nothing changed.
        case failed
    }

    public enum Marked: Equatable, Sendable {
        /// Marked with [Later] if the stored notice is the one named; otherwise it is left as it is (a later check's,
        /// or none).
        case done(UpdateView)
        /// The records could not be had: nothing changed.
        case failed
    }

    /// The ticket of a check about to begin: above every ticket handed out before and above the stored notice's own,
    /// so a count that was lost never leaves later results behind an old notice.
    public static func ticket(_ records: UpdateRecordsAccess) -> Int? {
        records.update { r -> Int in
            r.checkSerial = max(r.checkSerial, r.notice?.serial ?? 0) + 1
            return r.checkSerial
        }
    }

    /// The notice, the release floor and the last ticket as stored now (nil: the records could not be read).
    public static func view(_ records: UpdateRecordsAccess) -> UpdateView? {
        records.update { UpdateView($0) }
    }

    /// A check's result, stored only if no check that began after it has published. The same check's result again (a
    /// retry after a failed save) keeps a [Later] made on it.
    public static func publish(_ notice: UpdateNotice, _ records: UpdateRecordsAccess) -> Published {
        records.update { r -> Published in
            // Resolve identity inside the publication lock, including checks begun
            // concurrently in the window and starter. A withdrawal breaks continuity.
            var notice = notice
            if notice.kind == .offer, notice.offerID != nil, let old = r.notice,
               old.kind == .offer, old.digest == notice.digest, let existing = old.offerID {
                notice.offerID = existing
            }
            if let current = r.notice, current.serial > notice.serial { return .superseded(UpdateView(r)) }
            r.notice = UpdateNotice.later(of: r.notice, notice)
            return .published(UpdateView(r))
        } ?? .failed
    }

    /// [Later] on exactly the notice with `serial`; any other is left as it is.
    public static func later(serial: Int, _ records: UpdateRecordsAccess) -> Marked {
        guard let stored = records.update({ r -> UpdateView in
            if r.notice?.serial == serial { r.notice?.later = true }
            return UpdateView(r)
        }) else { return .failed }
        return .done(stored)
    }

    /// One check, from its ticket to its published result (nil: no ticket, so the check never began).
    public static func checkAndPublish(_ checker: UpdateChecker, boundTo bound: String? = nil)
        async -> (notice: UpdateNotice, published: Published)? {
        guard let serial = ticket(checker.records) else { return nil }
        let notice = UpdateNotice(await checker.check(boundTo: bound), serial: serial)
        return (notice, publish(notice, checker.records))
    }
}

/// The starter's checks (design §8.5): at its launch and then once a day. It only checks and publishes; the window
/// shows. A check in flight never holds up the starter's own work: it runs on its own task.
public final class UpdateSchedule: @unchecked Sendable {
    public static let interval: TimeInterval = 24 * 3600
    /// How soon a failed attempt to note this build as run is tried again: a minute, doubling up to an hour.
    public static let noteRetry: TimeInterval = 60
    public static let noteRetryLimit: TimeInterval = 3600

    /// The checker is made on first use, on the schedule's own task: its policy may read a file (a lab build's), which
    /// never holds up the starter's start.
    private let makeChecker: @Sendable () -> UpdateChecker
    private var made: UpdateChecker?
    /// Run before each check: staging folders of ours left over from an ended staging (`UpdateStaging.cleanUp`).
    let cleanUp: @Sendable () -> Void
    let log: (String) -> Void
    /// Waits between checks (tests make it short, or stop the schedule from it).
    let pause: @Sendable (TimeInterval) async -> Void
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    public convenience init(checker: UpdateChecker, log: @escaping (String) -> Void,
                            pause: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.init(makeChecker: { checker }, log: log, pause: pause)
    }

    public init(makeChecker: @escaping @Sendable () -> UpdateChecker, cleanUp: @escaping @Sendable () -> Void = {},
                log: @escaping (String) -> Void,
                pause: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.makeChecker = makeChecker; self.cleanUp = cleanUp; self.log = log; self.pause = pause
    }

    var checker: UpdateChecker {
        lock.lock(); defer { lock.unlock() }
        if let made { return made }
        let c = makeChecker()
        made = c
        return c
    }

    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { return }
        task = Task { [self] in
            // Staging folders an earlier staging left, first of all.
            cleanUp()
            // This build has run here: no release at or below it is ever offered again (§8.5). Until that is stored,
            // it is tried again, and no check runs (a check could compare against a lower floor).
            var wait = Self.noteRetry
            while !Task.isCancelled, !checker.noteRunning() {
                log("update records: could not note this build; trying again in \(Int(wait)) s")
                await pause(wait)
                wait = min(wait * 2, Self.noteRetryLimit)
            }
            while !Task.isCancelled {
                cleanUp()
                // A result that could not be saved is saved again (a minute, doubling up to an hour) before the day's
                // pause. Until it is, its ticket is outstanding and readers offer nothing.
                var waiting = await checkOnce()
                var wait = Self.noteRetry
                while let n = waiting, !Task.isCancelled {
                    await pause(wait)
                    wait = min(wait * 2, Self.noteRetryLimit)
                    waiting = saveAgain(n)
                }
                await pause(Self.interval)
            }
        }
    }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        task?.cancel()
        task = nil
    }

    /// One check, published in its order. Returns its result when that could not be saved.
    @discardableResult
    public func checkOnce() async -> UpdateNotice? {
        guard let (notice, published) = await UpdateNoticeStore.checkAndPublish(checker) else {
            log("update check: no ticket (the update records could not be had)")
            return nil
        }
        let line = "update check: \(notice.kind.rawValue)" + (notice.failure.map { " (\($0))" } ?? "") + (notice.version.map { " \($0)" } ?? "")
        switch published {
        case .published: log(line)
        case .superseded: log(line + "; a later check had already published")
        case .failed:
            log(line + "; the update records could not be saved, trying again")
            return notice
        }
        return nil
    }

    /// A result that could not be saved, saved again (nil once it is, or once a later check has published).
    func saveAgain(_ notice: UpdateNotice) -> UpdateNotice? {
        if case .failed = UpdateNoticeStore.publish(notice, checker.records) {
            log("update check: the result still could not be saved")
            return notice
        }
        log("update check: the result is saved")
        return nil
    }
}
