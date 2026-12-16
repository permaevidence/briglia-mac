import Foundation
import HostKit

/// Only the journal outlives the window. Keep the requested tuple here until
/// both its own result and a fresh status agree.
struct RouteSession {
    let id = UUID()
    let target: Snapshot.AdoptionFacts?
    let attempt: Int
    let read: Int
    let changes: Int
    var invalidated = false
    var signInOpen = false
    var draft: RouteDraft?
    var request: String?
    var receipt: RouteReceipt?
    var routingWarning = false
    var outcome: ProviderOutcome?
    var settledAt: Int?
}

enum RoutePanel: Equatable {
    case reading, failed, changed, busy, legacy, legacyEmpty, empty
    case ready(RouteDraft)
    case sending, checking, waiting(cancelTicket: String?), cancelling, cancelFailed
    case refused, restart, cancelled, unconfirmed, applied(RouteDraft)

    var canApply: Bool {
        guard case .ready(let draft) = self else { return false }
        return draft.change != nil
    }
}

enum RouteEvent {
    case select(RouteDraft.Field, String)
    case apply, refresh, dismiss, manage, add, fullSettings
    case cancelChange(String)
}

extension AppModel {
    private var routeSignInOpen: Bool {
        // Leave recovery of an interrupted sign-in to Settings.
        guard case .absent = JSONFile.read(SignInChildRecord.self, at: signInRecordFile),
              case .absent = JSONFile.read(DaemonSignInRecord.self, at: daemonSignInFile) else { return true }
        return false
    }

    private var routeAvailable: Bool {
        !placing && !needsSetup && !showsLeave && question == nil && !inProviderSetup &&
            snapshot?.adoption != nil && snapshot?.recordsReadable == true && snapshot?.shuttingDown == false
    }

    func openRoutePicker() {
        guard routeSession == nil, !needsSetup, !showsLeave, question == nil else { return }
        let session = RouteSession(target: snapshot?.adoption, attempt: providerCheck,
                                   read: providerReadSeq + 1, changes: providerChanges)
        routeSession = session
        guard routeAvailable else { return }
        // A still-running local apply belongs to the panel that sent it.
        // A journalled lookup can instead be resumed in this panel.
        if let request = ProviderRequestsFile.read(providerRequestsFile)?.first,
           request.isRoute, request.belongs(to: snapshot?.adoption), !providerInFlight.contains(request.id) {
            routeSession?.request = request.id
            routeSession?.receipt = request.route
            routeSession?.routingWarning = request.route?.routingWarning == true
            routeSession?.outcome = request.ticket.map { .waiting(ticket: $0) } ?? .noAnswer
        }
        loadProviders(retry: false, pickerRead: true) { [weak self] fresh in
            guard let self, self.routeSession?.id == session.id, fresh,
                  session.read == self.providerReadSeq, session.changes == self.providerChanges else { return }
            self.routeSession?.signInOpen = self.routeSignInOpen
            if self.routeSession?.request == nil {
                self.routeSession?.draft = self.settings.providers.status?.routePicker.map(RouteDraft.init)
            }
        }
    }

    var routePanel: RoutePanel? {
        guard let session = routeSession else { return nil }
        guard !session.invalidated, session.attempt == providerCheck, session.target == snapshot?.adoption else { return .changed }
        guard routeAvailable else { return .failed }
        let pane = settings.providers
        let fresh = providerReadApplied == providerReadSeq && !pane.stale && !pane.readFailed
        if let request = session.request {
            guard let outcome = session.outcome else { return .sending }
            switch outcome {
            case .noAnswer:
                if providerReadApplied < providerReadSeq { return .reading }
                return pane.open && !pane.journalUnreadable ? .checking : .unconfirmed
            case .waiting(let ticket):
                if pane.cancelling.contains(ticket) { return .cancelling }
                if providerReadApplied < providerReadSeq { return .reading }
                guard pane.open, !pane.journalUnreadable else { return .unconfirmed }
                if pane.noticeRequest == request || pane.notice?.hasPrefix("refused:") == true { return .cancelFailed }
                // A ticket can only be cancelled from here while this very
                // request still appears as waiting on the latest list.
                if fresh, pane.status?.routePicker != nil, pane.routeRequest?.id == request,
                   pane.routeRequest?.ticket == ticket, pane.routeRequest?.route?.choice == session.receipt?.choice,
                   pane.canCancel(ticket) {
                    return .waiting(cancelTicket: ticket)
                }
                return .waiting(cancelTicket: nil)
            case .cancelled: return .cancelled
            case .restartNeeded: return .restart
            case .notConfirmed: return .unconfirmed
            case .refused: return .refused
            case .applied:
                if providerReadApplied < providerReadSeq { return .reading }
                guard fresh, !providerChangeBlocked, session.settledAt == providerChanges,
                      pane.status?.pending == .list([]), let picker = pane.status?.routePicker,
                      let current = picker.current, session.receipt?.matches(current) == true else { return .unconfirmed }
                return .applied(RouteDraft(picker))
            }
        }
        // Never rebase a draft onto a newer read, even if the same IDs reappear.
        guard session.read == providerReadSeq, session.changes == providerChanges else { return .changed }
        if providerReadApplied < session.read { return .reading }
        guard !pane.readFailed, !pane.journalUnreadable, let status = pane.status else { return .failed }
        let available = fresh && !providerChangeBlocked && pane.sheet == nil && pane.cancelling.isEmpty &&
            pane.earlierSignIn == nil && !session.signInOpen && signInSession == nil &&
            !earlierDaemonAsking && !mailBusy && status.pending == .list([])
        guard status.canSave, status.capabilities.contains("route_picker_v1") else {
            return available && status.rows.isEmpty ? .legacyEmpty : .legacy
        }
        guard available else { return .busy }
        guard let draft = session.draft, draft.picker == status.routePicker else { return .failed }
        return draft.picker.providers.isEmpty ? .empty : .ready(draft)
    }

    /// The button and the model use the very same availability check. A menu
    /// or default button left over from another selection cannot submit it.
    func route(_ event: RouteEvent, session id: UUID, displayed: RoutePanel) {
        guard routeSession?.id == id else { return }
        if case .dismiss = event { routeSession = nil; return }
        guard displayed == routePanel else { return }
        switch event {
        case .dismiss: break
        case .manage:
            routeSession = nil
            settings(.pane(.providers))
            settingsWanted = true
        case .fullSettings:
            routeSession = nil
            perform(.openFullSettings)
        case .add:
            guard displayed == .empty || displayed == .legacyEmpty else { return }
            routeSession = nil
            perform(.addProvider)
        case .refresh:
            switch displayed {
            case .sending, .reading, .cancelling: return
            case .checking, .waiting, .cancelFailed:
                if displayed == .cancelFailed { settings.providers.notice = nil }
                loadProviders(retry: false, pickerRead: true)
            default:
                routeSession = nil
                openRoutePicker()
            }
        case .select(let field, let key):
            guard case .ready(var draft) = displayed else { return }
            draft.select(field, id: key)
            routeSession?.draft = draft
        case .cancelChange(let ticket):
            guard displayed == .waiting(cancelTicket: ticket),
                  let record = settings.providers.routeRequest,
                  record.id == routeSession?.request, record.ticket == ticket else { return }
            cancelRouteRequest(record, ticket: ticket)
        case .apply:
            guard case .ready(let draft) = displayed, let change = draft.change, let choice = draft.choice,
                  let root = snapshot?.adoption?.dataRoot else { return }
            guard !routeSignInOpen else { routeSession?.signInOpen = true; return }
            guard let request = routeRequestID(), RouteRequestID.valid(request) else {
                // The failed panel offers Check again and Open full settings.
                routeSession?.draft = nil
                return
            }
            let receipt = RouteReceipt(root: root, choice: choice)
            routeSession?.request = request
            routeSession?.receipt = receipt
            settings.providers.notice = nil
            sendProviderChange(change, what: "route_picker", row: choice.provider, requestID: request, route: receipt) { [weak self] outcome, answered in
                // settle handles definitive and pending answers, including
                // later recovery by ID. Only a local refusal or loss skips it.
                guard let self, self.routeSession?.request == answered, self.routeSession?.outcome == nil else { return }
                self.routeSession?.outcome = outcome
            }
        }
    }
}
