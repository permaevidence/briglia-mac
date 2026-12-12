import Foundation
import HostKit

extension UpdateDesk {
    /// The ticket, the network check, its publication and the exchange all use one hold. In particular a release
    /// withdrawn while the window waits for the lock cannot be installed on the strength of the earlier check.
    func finish(_ staged: StagedUpdate, digest: String, now: @Sendable () -> Date) async -> (Check?, UpdateSwapper.Result?) {
        guard staged.manifest.digest == digest, let paths = updates.paths, let hold = UpdateLockHold.take(paths, limit: 10)
        else { return (nil, .failed("lock")) }
        defer { hold.release() }
        let held = UpdateRecordsFile(paths: paths, holding: hold)
        guard let serial = UpdateNoticeStore.ticket(held) else { return (nil, .failed("records")) }
        let report = await updates.finalCheck(digest, held)
        let notice = UpdateNotice(report, serial: serial)
        let published = UpdateNoticeStore.publish(notice, held)
        let check = Check(stamp: next(), notice: notice, published: published, offer: report.offer)
        guard case .published(let view) = published, let offer = report.offer, offer.manifest == staged.manifest,
              view.current?.offered(now: now(), floor: max(view.floor, Flavor.releaseSequence), buildVersion: Flavor.releaseVersion)?.digest == digest,
              updates.monotonic() <= offer.decideBefore else { return (check, nil) }
        return (check, updates.swap(staged, hold))
    }

    func windowPass(_ starter: UpdateStarter) async -> UpdateSwitchResult { await updates.windowPass(starter) }
}

extension L {
    var installingUpdate: String { self("Installing the update…", "Installazione dell'aggiornamento…") }
}
