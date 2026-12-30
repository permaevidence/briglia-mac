import Foundation
import HostKit

/// Values captured by the rendered button, including the selection *before* a later poll.
public enum UpdateCommand: Equatable, Sendable {
    case install(digest: String?, selection: UpdateSelection)
    case cancel(id: String)
    case check

    var event: SettingsEvent {
        switch self {
        case .install(let digest, let selection): return .installUpdate(digest: digest, selection: selection)
        case .cancel(let id): return .cancelUpdate(id: id)
        case .check: return .checkForUpdates
        }
    }
}

struct UpdateRow: Equatable, Sendable {
    struct Button: Equatable, Sendable {
        let title: String
        let command: UpdateCommand
        let disabled: Bool
    }

    let line: String
    let button: Button?
    var warning = false
    /// Only says that a check failed. The chat leaves this to Settings.
    var onlyCheckFailed = false

    /// The update was asked for. Only its Cancel is left to press.
    var canBeCancelled: Bool {
        if case .cancel? = button?.command { return true }
        return false
    }
}

/// The app supplies its verified offer, routing and check predicates. Rendering
/// never reads the clock, the desk or a second snapshot.
struct UnifiedUpdate: Equatable, Sendable {
    var selection: UpdateSelection
    var digest: String?
    var engineOffered = false
    var security: OwnerUpdates.Security?
    var intent: OwnerUpdates.Intent?
    var unreadable = false
    var answer: UpdateAnswer?
    var saved = false
    var installing = false
    var appStep = false
    var busy = false
    var damaged = false
    var checkFailed = false
    var checkNowFailed = false
    var checksCurrent = false
    var now: Int
    var changedAlreadyShown = false
    var waitsForAll = false
    var switching = false
    /// The new app takes over from the old starter: it waits for the assistants, or only a restart of the Mac helps.
    var waitsForIdle = false
    var restartMac = false
    var engineAdded = false

    static func needsNewerHost(_ updates: OwnerUpdates?, sequence: Int?, settled: OwnerUpdates.Intent? = nil) -> Bool {
        let intent = updates?.active ?? settled
        if intent?.outcome == .needsNewerHost ||
            intent?.steps.contains(where: { $0.kind == .cli && $0.outcome == .needsNewerHost }) == true {
            return true
        }
        guard let cli = updates?.cli, cli.eligible == false, let latest = cli.latest, let sequence else { return false }
        return latest.sequence > sequence
    }

    func row(_ l: L) -> UpdateRow? {
        let route = selection.route
        let running = l.updatingBriglia
        let failed = l("Couldn't update Briglia. Your current version keeps working.",
                       "Impossibile aggiornare Briglia. La versione attuale continua a funzionare.")
        let install = UpdateCommand.install(digest: digest, selection: selection)
        let canInstall = route.asksEngine ? selection.request != nil && (digest == nil || selection.offerID != nil)
            : digest != nil && (route.isLocal || selection.request != nil)
        let update = UpdateRow.Button(title: l.updateBriglia, command: install, disabled: busy || !canInstall)
        // The token covered the displayed offer. Keep the explanation beside
        // its replacement button across polls until the user chooses again.
        let newer = UpdateRow(line: l("There is a newer version. Click once more.",
                                     "È disponibile una versione più recente. Fai clic ancora una volta."), button: update)
        // Without an actionable selection a retry first refreshes both checks.
        let retry = UpdateRow.Button(title: l("Try again", "Riprova"), command: canInstall ? install : .check, disabled: busy)
        let checkFailure = UpdateRow(line: l.checkFailed, button: nil, warning: true, onlyCheckFailed: true)

        if damaged { return UpdateRow(line: Questions.updateDamaged(l).title, button: nil, warning: true) }
        if restartMac { return UpdateRow(line: l.restartMac + ". " + l.restartMacWhy, button: nil, warning: true) }
        if switching || appStep { return UpdateRow(line: switching && waitsForIdle ? l.waitingForAssistants : running, button: nil) }
        if answer == .notSaved { return UpdateRow(line: l.engineNotSaved, button: nil) }
        if route == .off && (saved || answer == .saved) { return UpdateRow(line: l.offSubmission, button: nil) }
        if installing {
            return UpdateRow(line: route.asksEngine ? running : l.installingUpdate, button: nil)
        }
        if answer == .offerChanged || answer == .staleGeneration {
            return UpdateRow(line: l.offerChanged, button: nil)
        }
        if answer == .cancelled { return nil }
        if route.asksEngine && unreadable { return checkFailure }

        var shown = intent
        if case .accepted(let admitted) = answer { shown = admitted }
        if route.asksEngine, let shown, shown.outcome == nil {
            let states = shown.steps.map(\.state)
            // A standalone app step shows progress. A queued wanted step
            // leaves the engine visible until dispatch or claim.
            let appOnly = states.contains(.wanted) && !shown.steps.contains { $0.kind == .cli }
            if appOnly || states.contains(where: { [.deciding, .installing, .restartPending, .claimed, .authorized].contains($0) }) {
                return UpdateRow(line: running, button: nil)
            }
            // A terminal-only report can lack an aggregate. Never consume
            // the changed-offer line while another step is still live.
            let ended = shown.steps.allSatisfy(\.terminal)
            if ended && states.contains(.cancelled) { return nil }
            if ended && states.contains(.superseded) {
                if engineAdded && canInstall { return newer }
                if !changedAlreadyShown { return UpdateRow(line: l.offerChanged, button: nil) }
            } else {
                let cancel = shown.canCancel
                    ? UpdateRow.Button(title: l("Cancel", "Annulla"), command: .cancel(id: shown.id), disabled: busy) : nil
                if states.contains(.pendingCheck) {
                    return UpdateRow(line: l("Checking for an update…", "Controllo degli aggiornamenti…"), button: cancel)
                }
                if shown.waitingFor == .free {
                    // A ready update waits only for the others.
                    let line = waitsForAll || states.contains(.accepted)
                        ? l.waitingForAssistants
                        : l("The update will finish when {name} is free.", "L'aggiornamento si completerà quando {name} avrà finito il lavoro in corso.")
                    return UpdateRow(line: line, button: cancel)
                }
                return UpdateRow(line: running, button: cancel)
            }
        }
        // What an earlier check found stays; Settings says below it that this one failed.
        if (checkNowFailed || answer == .checkFailed) && digest == nil && !engineOffered { return checkFailure }
        if route.asksEngine, let shown, let outcome = shown.outcome, shown.settledRecently(at: now) {
            let changed = shown.steps.contains { $0.state == .superseded || $0.outcome == .superseded }
            switch changed ? .superseded : outcome {
            case .cancelled, .cancelledUser, .cancelledStop: break
            case .done, .upToDate:
                if checkFailed { return checkFailure }
                guard (outcome == .upToDate || !shown.steps.isEmpty),
                      shown.steps.allSatisfy({ $0.completedSuccessfully }) else {
                    return UpdateRow(line: failed, button: retry, warning: true)
                }
                if checksCurrent && !busy && !saved && digest == nil && !engineOffered {
                    return UpdateRow(line: l.brigliaCurrent, button: nil)
                }
            case .partial:
                guard shown.steps.contains(where: { $0.kind == .cli && $0.completedSuccessfully }),
                      shown.steps.contains(where: { $0.kind == .app && [.failed, .cancelled, .revoked].contains($0.state) }) else {
                    return UpdateRow(line: failed, button: retry, warning: true)
                }
                return UpdateRow(line: l("Briglia's engine was updated, but Briglia for Mac couldn't be.",
                                         "Il motore di Briglia è stato aggiornato, ma Briglia per Mac no."), button: retry)
            case .superseded:
                if engineAdded && canInstall { return newer }
                if !changedAlreadyShown { return UpdateRow(line: l.offerChanged, button: nil) }
            default: return UpdateRow(line: failed, button: retry, warning: true)
            }
        }
        if saved { return UpdateRow(line: l.offSubmission, button: nil) }
        if let message = l.updateMessage(nil, route: route, saved: false) {
            return UpdateRow(line: message, button: digest == nil ? nil : update)
        }
        if answer == .failed || answer == .unsupported || answer == .unreadable {
            return UpdateRow(line: failed, button: retry, warning: true)
        }
        if digest != nil || engineOffered {
            let fixes = engineOffered && (security == .critical || security == .fixes)
            let line = fixes
                ? l("A new version of Briglia is ready. It includes security fixes.",
                    "È pronta una nuova versione di Briglia. Contiene correzioni di sicurezza.")
                : l("A new version of Briglia is ready.", "È pronta una nuova versione di Briglia.")
            return UpdateRow(line: line, button: update)
        }
        return checkFailed ? checkFailure : nil
    }
}

private extension OwnerUpdates.Step {
    var completedSuccessfully: Bool {
        kind != nil && state == .done && outcome == .done
    }
}

extension L {
    var updatingBriglia: String { self("Updating Briglia…", "Aggiornamento di Briglia…") }
    var restartMac: String { self("Restart this Mac once", "Riavvia questo Mac una volta") }
    var restartMacWhy: String { self("Then the new version of the app takes over.", "Poi subentra la nuova versione dell'app.") }

    var waitingForAssistants: String {
        self("The update will finish when every assistant is free.",
             "L'aggiornamento si completerà quando tutti gli assistenti avranno finito il lavoro in corso.")
    }

    var brigliaCurrent: String { self("Briglia is up to date.", "Briglia è aggiornato.") }

    var offerChanged: String {
        self("Briglia's update changed. Look again.", "L'aggiornamento di Briglia è cambiato. Controlla di nuovo.")
    }

    var engineNotSaved: String {
        self("The engine update request couldn't be saved.", "Impossibile salvare la richiesta di aggiornamento del motore.")
    }

    var offSubmission: String {
        self("Briglia for Mac will update now. Briglia's engine will update when Briglia is on.",
             "Briglia per Mac si aggiorna ora. Il motore di Briglia si aggiornerà quando Briglia sarà acceso.")
    }

    func macVersion(_ version: String) -> String {
        self("Briglia for Mac \(version)", "Briglia per Mac \(version)")
    }

    func engineVersion(_ version: String) -> String {
        self("Engine (command line) \(version)", "Motore (riga di comando) \(version)")
    }

    var needsNewerHost: String {
        self("This version of the engine needs a newer Briglia for Mac.",
             "Questa versione del motore richiede una versione più recente di Briglia per Mac.")
    }
}
