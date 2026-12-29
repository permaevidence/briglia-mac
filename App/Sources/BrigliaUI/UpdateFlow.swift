import Foundation
import HostKit

enum InstallOutcome: Equatable, Sendable {
    case busy, changed, admission(UpdateAnswer), failed(String), swap(UpdateSwapper.Result)
}

struct StepAttempt: Sendable {
    let claim: AppStepClaim
    let reserved: String?
    let authorize: @Sendable (HostRequest) async -> AppAuthorization
}

extension UpdateDesk {
    enum Finish: Equatable, Sendable {
        case swap(UpdateSwapper.Result), waiting(String?), ended(AppStepFailure)
    }

    static func failure(_ check: Check?) -> AppStepFailure {
        guard let check else { return .failed("records") }
        if case .failed = check.published { return .failed("records") }
        if case .superseded = check.published { return .superseded }
        if let code = check.notice.failure, code != "not_current" { return .failed(code) }
        return .superseded
    }

    func record(_ failure: AppStepFailure, for claim: AppStepClaim) -> Bool {
        guard let paths = updates.paths else { return false }
        return claim.finish(failure, paths: paths)
    }

    /// The ticket, the network check, its publication and the exchange all use one hold. In particular a release
    /// withdrawn while the window waits for the lock cannot be installed on the strength of the earlier check.
    func finish(_ staged: StagedUpdate, digest: String, offerID: String?, now: @Sendable () -> Date,
                step: StepAttempt? = nil) async -> (Check?, Finish?) {
        guard staged.manifest.digest == digest, let paths = updates.paths, let hold = UpdateLockHold.take(paths, limit: 10)
        else { return (nil, step == nil ? .swap(.failed("lock")) : .ended(.failed("lock"))) }
        defer { hold.release() }
        let held = UpdateRecordsFile(paths: paths, holding: hold)
        let existing = UpdateNoticeStore.view(held)
        if step != nil, existing == nil { return (nil, .ended(.failed("records"))) }
        // A concurrent check has a ticket but has not published yet.
        if let step, existing?.current == nil, existing?.notice?.offerID == offerID {
            return (nil, .waiting(step.reserved))
        }
        if let offerID, existing?.current?.offerID != offerID {
            return (nil, step == nil ? nil : .ended(.superseded))
        }
        guard let serial = UpdateNoticeStore.ticket(held) else { return (nil, step == nil ? .swap(.failed("records")) : .ended(.failed("records"))) }
        let report = await updates.finalCheck(digest, held)
        let notice = UpdateNotice(report, serial: serial)
        let published = UpdateNoticeStore.publish(notice, held)
        let check = Check(stamp: next(), notice: notice, published: published, offer: report.offer)
        if step != nil, let offer = report.offer, updates.monotonic() > offer.decideBefore {
            return (check, .ended(.expired))
        }
        guard case .published(let view) = published, let offer = report.offer, offer.manifest == staged.manifest,
              view.current?.offerID == offerID,
              view.current?.offered(now: now(), floor: max(view.floor, Flavor.releaseSequence), buildVersion: Flavor.releaseVersion)?.digest == digest,
              updates.monotonic() <= offer.decideBefore else { return (check, nil) }
        guard let step else { return (check, .swap(updates.swap(staged, hold))) }
        guard step.claim.step.offerID == offerID, step.claim.accepts(staged.manifest) else { return (check, .ended(.superseded)) }
        let journal = UpdateTransactionFile.read(paths)
        if let prior = journal.value, prior.unfinished, prior.belongsToArchivedStep(paths) {
            return (check, .waiting(step.reserved))
        }
        guard !journal.isNotKnown, journal.value?.unfinished != true else { return (check, .ended(.failed("unfinished"))) }
        let txn = step.reserved ?? UUID().uuidString.lowercased()
        let request = HostRequest.authorizeAppStep(step.claim.step, claim: step.claim.claim, txn: txn)
        switch await step.authorize(request) {
        case .wait: return (check, .waiting(txn))
        case .refused(let code):
            if code == "not_opened" { return (check, .ended(.notOpened)) }
            if code == "expired" { return (check, .ended(.expired)) }
            return (check, .ended(code == "superseded" ? .superseded : .failed(code)))
        case .authorized:
            guard updates.monotonic() <= offer.decideBefore else { return (check, .ended(.expired)) }
            return (check, .swap(updates.swapStep(staged, hold, step.claim.step, txn, offer.decideBefore)))
        }
    }

    func windowPass(_ starter: UpdateStarter) async -> UpdateSwitchResult { await updates.windowPass(starter) }
    func leftoverPass(_ starter: UpdateStarter) async -> LeftoverLook { await updates.leftoverPass(starter) }
}

extension L {
    var installingUpdate: String { self("Installing the update…", "Installazione dell'aggiornamento…") }
}

extension L {
    var updateBriglia: String { self("Update Briglia", "Aggiorna Briglia") }
    var checkFailed: String { self("Couldn't check for updates.", "Impossibile controllare gli aggiornamenti.") }

    func updateMessage(_ answer: UpdateAnswer?, route: UpdateRoute, saved: Bool) -> String? {
        switch answer {
        case .offerChanged?, .staleGeneration?:
            return offerChanged
        case .notSaved?:
            return engineNotSaved
        case .failed?, .unsupported?, .unreadable?:
            return self("Couldn't update Briglia.", "Impossibile aggiornare Briglia.")
        case .upToDate?:
            return brigliaCurrent
        default: break
        }
        switch route {
        case .legacy:
            return self("Send /upgrade to {name} to update Briglia's engine.", "Invia /upgrade a {name} per aggiornare il motore di Briglia.")
        case .terminal:
            return self("Briglia is running in Terminal. Update it there with /upgrade.",
                        "Briglia è in esecuzione nel Terminale. Aggiornalo lì con /upgrade.")
        case .off where saved || answer == .saved:
            return offSubmission
        default: return nil
        }
    }
}
