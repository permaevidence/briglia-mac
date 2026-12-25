import AppKit
import SwiftUI
import XCTest
@testable import BrigliaUI
@testable import HostKit

@MainActor
final class UnifiedRowTests: XCTestCase {
    private let ready = ["A new version of Briglia is ready.", "È pronta una nuova versione di Briglia."]
    private let updating = ["Updating Briglia…", "Aggiornamento di Briglia…"]
    private let failed = ["Couldn't update Briglia. Your current version keeps working.",
                          "Impossibile aggiornare Briglia. La versione attuale continua a funzionare."]
    private let done = ["Briglia is up to date.", "Briglia è aggiornato."]
    private let changed = ["Briglia's update changed. Look again.", "L'aggiornamento di Briglia è cambiato. Controlla di nuovo."]
    private let partial = ["Briglia's engine was updated, but Briglia for Mac couldn't be.",
                           "Il motore di Briglia è stato aggiornato, ma Briglia per Mac no."]
    private let checkFailed = ["Couldn't check for updates.", "Impossibile controllare gli aggiornamenti."]
    private let waiting = ["The update will finish when Bree is free.", "L'aggiornamento si completerà quando Bree avrà finito il lavoro in corso."]
    private let pending = ["Checking for an update…", "Controllo degli aggiornamenti…"]
    private let update = ["Update Briglia", "Aggiorna Briglia"]
    private let cancel = ["Cancel", "Annulla"]
    private let retry = ["Try again", "Riprova"]

    private func facts() -> UnifiedUpdate {
        var owner = Screenshots.owner()
        owner.capabilities = ["unified_updates"]
        owner.updates = OwnerUpdates.parse(["schema": 1, "managed": true, "generation": 4, "token": "displayed"] as [String: Any])
        let snapshot = Screenshots.snap(view: "running", owner: owner, own: true)
        return UnifiedUpdate(selection: UpdateSelection(snapshot: snapshot, enabled: true, offerID: nil), now: 10_000)
    }

    private func intent(_ state: String, outcome: String? = nil, updated: Int = 10_000,
                        extra: [[String: String]] = [], free: Bool? = nil) throws -> OwnerUpdates.Intent {
        let kind = ["wanted", "claimed", "authorized"].contains(state) ? "app" : "cli"
        var step = ["kind": kind, "state": state]
        step["outcome"] = outcome
        var item: [String: Any] = ["id": "shown-id", "steps": [step] + extra, "updated": updated]
        item["waiting_for"] = (free ?? (state != "accepted")) ? "free" : nil
        item["outcome"] = outcome
        return try XCTUnwrap(OwnerUpdates.parse(["schema": 1, "active": item] as [String: Any])?.active)
    }

    private func check(_ input: UnifiedUpdate, _ lines: [String]?, _ buttons: [String]? = nil,
                       file: StaticString = #filePath, line: UInt = #line) {
        for (index, lang) in [Lang.en, .it].enumerated() {
            let row = input.row(L(lang, name: "Bree"))
            XCTAssertEqual(row?.line, lines?[index], file: file, line: line)
            XCTAssertEqual(row?.button?.title, buttons?[index], file: file, line: line)
            if let button = row?.button {
                XCTAssertFalse(button.disabled, file: file, line: line)
                if buttons == cancel {
                    XCTAssertEqual(button.command, .cancel(id: "shown-id"), file: file, line: line)
                } else {
                    XCTAssertEqual(button.command, .install(digest: input.digest, selection: input.selection), file: file, line: line)
                }
            }
        }
    }

    func testWaitingForSeveralAssistantsNamesNone() throws {
        var input = facts()
        input.intent = try intent("waiting")
        check(input, waiting, cancel)
        input.waitsForAll = true
        check(input, ["The update will finish when every assistant is free.",
                      "L'aggiornamento si completerà quando tutti gli assistenti avranno finito il lavoro in corso."], cancel)
    }

    /// Downloaded and ready, but another assistant is still at work. Cancel works until the update is decided.
    func testAReadyUpdateStillWaitsForTheOtherAssistants() throws {
        let all = ["The update will finish when every assistant is free.",
                   "L'aggiornamento si completerà quando tutti gli assistenti avranno finito il lavoro in corso."]
        var input = facts()
        input.intent = try intent("accepted", free: true)
        check(input, all, cancel)
        input.intent = try intent("accepted", extra: [["kind": "app", "state": "wanted"]], free: true)
        check(input, all, cancel)
        input.intent = try intent("accepted")
        check(input, updating, cancel)
        for state in ["deciding", "installing", "restart_pending"] {
            input.intent = try intent(state, free: true)
            check(input, updating)
        }
    }

    func testEveryStepAndTheWholeIntentCancellationBoundary() throws {
        var input = facts()
        for state in OwnerUpdates.State.allCases {
            input.intent = try intent(state.rawValue)
            switch state {
            case .pendingCheck: check(input, pending, cancel)
            case .waiting: check(input, waiting, cancel)
            case .checking, .accepted: check(input, updating, cancel)
            case .cancelled: check(input, nil)
            case .superseded: check(input, changed)
            case .deciding, .installing, .restartPending, .wanted, .claimed, .authorized,
                 .done, .failed, .revoked, .unknown: check(input, updating)
            }
        }
        input.intent = try intent("future_state")
        check(input, updating)
        input.intent = try intent("waiting")
        XCTAssertEqual(input.row(L(.it, name: "Luna"))?.line, "L'aggiornamento si completerà quando Luna avrà finito il lavoro in corso.")
        input.intent?.waitingFor = .host
        check(input, updating, cancel)
        for state in ["deciding", "installing", "restart_pending", "authorized", "claimed", "wanted", "future"] {
            input.intent = try intent("accepted", extra: [["kind": "app", "state": state]])
            check(input, updating, state == "wanted" ? cancel : nil)
        }
        input.intent = try intent("waiting", extra: [["kind": "app", "state": "authorized"]])
        check(input, updating)
        input.intent = try intent("waiting")
        input.appStep = true
        check(input, updating)
        input.appStep = false
        input.unreadable = true
        check(input, checkFailed)
    }

    func testAllSettledCodesAndUnknownCodesInBothLanguages() throws {
        var input = facts()
        input.checksCurrent = true
        for outcome in OwnerUpdates.Outcome.allCases {
            input.intent = try intent("failed", outcome: outcome.rawValue)
            switch outcome {
            case .cancelled, .cancelledUser, .cancelledStop: check(input, nil)
            case .superseded: check(input, changed)
            case .done, .upToDate:
                check(input, failed, retry)
                input.intent = try intent("done", outcome: "done")
                input.intent?.outcome = outcome
                check(input, done)
                if outcome == .upToDate {
                    input.intent?.steps = []
                    check(input, done)
                }
            case .partial:
                check(input, failed, retry)
                input.intent = try intent("done", outcome: "done", extra: [["kind": "app", "state": "failed"]])
                input.intent?.outcome = .partial
                check(input, partial, retry)
            default: check(input, failed, retry)
            }
        }
        input.intent = try intent("future_state", outcome: "private-future-code")
        check(input, failed, retry)
        for outcome in OwnerUpdates.Outcome.allCases {
            input.intent = try intent("failed", outcome: "failed")
            input.intent?.steps[0].outcome = outcome
            if outcome == .superseded { check(input, changed) }
            else { check(input, failed, retry) }
        }
    }

    func testQueuedAppLeavesCancellableEngineVisibleUntilDispatch() throws {
        var input = facts()
        for state in ["pending_check", "waiting", "checking", "accepted", "deciding", "installing", "restart_pending"] {
            input.intent = try intent(state, extra: [["kind": "app", "state": "wanted"]])
            switch state {
            case "pending_check": check(input, pending, cancel)
            case "waiting": check(input, waiting, cancel)
            case "checking", "accepted": check(input, updating, cancel)
            default: check(input, updating)
            }
            input.appStep = true
            check(input, updating)
            input.appStep = false
        }
    }

    func testContradictoryOrUnfinishedStepsCannotConfirmSuccess() throws {
        var input = facts()
        for aggregate in ["done", "up_to_date"] {
            input.intent = try intent("done", outcome: "done")
            input.intent?.outcome = OwnerUpdates.Outcome(rawValue: aggregate)
            input.checksCurrent = false
            check(input, nil)
            input.checksCurrent = true
            check(input, done)
            input.intent?.steps[0].outcome = nil
            check(input, failed, retry)
            for state in ["waiting", "future", "failed", "authorized", "cancelled"] {
                input.intent = try intent("done", outcome: "done", extra: [["kind": "app", "state": state]])
                input.intent?.outcome = OwnerUpdates.Outcome(rawValue: aggregate)
                check(input, failed, retry)
            }
            for code in ["failed", "future", "unknown_outcome", "offline"] {
                input.intent = try intent("done", outcome: "done", extra: [["kind": "app", "state": "done", "outcome": code]])
                input.intent?.outcome = OwnerUpdates.Outcome(rawValue: aggregate)
                check(input, failed, retry)
            }
            input.intent = try intent("done", outcome: "done", extra: [["kind": "future", "state": "done", "outcome": "done"]])
            input.intent?.outcome = OwnerUpdates.Outcome(rawValue: aggregate)
            check(input, failed, retry)
        }
    }

    func testMixedStepsFollowC2AggregationInEitherOrder() throws {
        var input = facts()
        input.intent = try intent("deciding", extra: [["kind": "app", "state": "cancelled", "outcome": "cancelled_user"]])
        check(input, updating)
        input.intent = try intent("cancelled", extra: [["kind": "app", "state": "authorized"]])
        check(input, updating)
        for engine in ["failed", "done"] {
            input.intent = try intent(engine, outcome: engine, extra: [["kind": "app", "state": "superseded", "outcome": "superseded"]])
            input.intent?.outcome = engine == "done" ? .partial : .failed
            check(input, changed)
        }
        input.intent = try intent("superseded", outcome: "superseded", extra: [["kind": "app", "state": "done"]])
        input.intent?.outcome = .partial
        check(input, changed)
        input.intent = try intent("failed", outcome: "offline", extra: [["kind": "app", "state": "done", "outcome": "done"]])
        input.intent?.steps.reverse()
        input.intent?.outcome = .partial
        check(input, failed, retry)
        input.intent = try intent("done", outcome: "done", extra: [["kind": "app", "state": "failed", "outcome": "host_gone"]])
        input.intent?.outcome = .partial
        check(input, partial, retry)
    }

    func testAgeIsFromUpdatedAndDamageAndFailedChecksCannotReportSuccess() throws {
        var input = facts()
        input.intent = try intent("done", outcome: "done", updated: 6_401)
        input.checksCurrent = true
        input.intent?.created = 1
        check(input, done)
        input.checkFailed = true
        check(input, checkFailed)
        input.damaged = true
        check(input, ["The app's update was interrupted and could not be finished.",
                      "L'aggiornamento dell'app si è interrotto e non è stato possibile completarlo."])
        input.damaged = false
        input.checkFailed = false
        for stamp in [6_400, 6_399, 10_001, nil] {
            input.intent?.updated = stamp
            check(input, nil)
        }
        input.intent = try intent("accepted", updated: 1)
        check(input, updating, cancel)
        input.intent = try intent("superseded", outcome: "superseded")
        input.engineOffered = true
        check(input, changed)
        input.changedAlreadyShown = true
        check(input, ready, update)
        input.intent = nil
        for refusal in [UpdateAnswer.offerChanged, .staleGeneration] {
            input.answer = refusal
            check(input, changed)
        }
        input.answer = .cancelled
        check(input, nil)
    }

    func testOffersSecurityAndLocalRoutes() {
        var input = facts()
        check(input, nil)
        input.engineOffered = true
        for level in [OwnerUpdates.Security.fixes, .critical, .none, .unknown] {
            input.security = level
            let secure = ["A new version of Briglia is ready. It includes security fixes.",
                          "È pronta una nuova versione di Briglia. Contiene correzioni di sicurezza."]
            check(input, level == .fixes || level == .critical ? secure : ready, update)
        }
        input.engineOffered = false
        input.security = .critical
        let legacy = ["Send /upgrade to Bree to update Briglia's engine.", "Invia /upgrade a Bree per aggiornare il motore di Briglia."]
        let terminal = ["Briglia is running in Terminal. Update it there with /upgrade.",
                        "Briglia è in esecuzione nel Terminale. Aggiornalo lì con /upgrade."]
        for own in [true, false] {
            let s = Screenshots.snap(view: "running", owner: Screenshots.owner(), own: own)
            input.digest = nil
            input.selection = UpdateSelection(snapshot: s, enabled: true, offerID: nil)
            check(input, own ? legacy : terminal)
            input.digest = "digest"
            input.selection = UpdateSelection(snapshot: s, enabled: true, offerID: "offer")
            check(input, own ? legacy : terminal, update)
            input.selection = UpdateSelection(snapshot: s, enabled: false, offerID: "offer")
            check(input, ready, update)
        }
        let off = Screenshots.snap(view: "off", desired: "stopped")
        input.selection = UpdateSelection(snapshot: off, enabled: true, offerID: "offer")
        check(input, ready, update)
        input.saved = true
        check(input, ["Briglia for Mac will update now. Briglia's engine will update when Briglia is on.",
                      "Briglia per Mac si aggiorna ora. Il motore di Briglia si aggiornerà quando Briglia sarà acceso."])
        input.saved = false
        input.answer = .notSaved
        check(input, ["The engine update request couldn't be saved.", "Impossibile salvare la richiesta di aggiornamento del motore."])
    }

    func testVersionCopyAndNewerHostEvidence() throws {
        XCTAssertEqual(L(.en).macVersion("0.1.4"), "Briglia for Mac 0.1.4")
        XCTAssertEqual(L(.it).macVersion("0.1.4"), "Briglia per Mac 0.1.4")
        XCTAssertEqual(L(.en).engineVersion("0.2.84"), "Engine (command line) 0.2.84")
        XCTAssertEqual(L(.it).engineVersion("0.2.84"), "Motore (riga di comando) 0.2.84")
        XCTAssertEqual(L(.en).needsNewerHost, "This version of the engine needs a newer Briglia for Mac.")
        XCTAssertEqual(L(.it).needsNewerHost, "Questa versione del motore richiede una versione più recente di Briglia per Mac.")
        let latest: [String: Any] = ["version": "0.2.85", "sequence": 85]
        let cli: [String: Any] = ["eligible": false, "latest": latest]
        var block = try XCTUnwrap(OwnerUpdates.parse(["schema": 1, "cli": cli] as [String: Any]))
        XCTAssertTrue(UnifiedUpdate.needsNewerHost(block, sequence: 84))
        XCTAssertFalse(UnifiedUpdate.needsNewerHost(block, sequence: 85))
        XCTAssertFalse(UnifiedUpdate.needsNewerHost(block, sequence: nil))
        block.cli?.eligible = true
        XCTAssertFalse(UnifiedUpdate.needsNewerHost(block, sequence: 84))
        block.active = try intent("failed", outcome: "needs_newer_host")
        block.active?.outcome = .failed
        XCTAssertTrue(UnifiedUpdate.needsNewerHost(block, sequence: 84))
    }
}
