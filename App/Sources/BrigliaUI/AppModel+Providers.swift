import Foundation
import HostKit

/// Providers in the app (Beta B design §5, plan §21.5): everything is the CLI's. The app reads `setup-api status`,
/// checks with `probe`, saves with `apply` under its own request id (H11), asks a lost reply's outcome by that id, and
/// cancels a waiting change by its ticket. It never sends a change twice, never stores a key, and never says a change
/// was made that the CLI did not confirm.
///
/// One change at a time: while a change is being sent, is unanswered, or waits for Briglia, and until a fresh read of
/// the providers follows it, no other change is offered (the app's own "only provider" rule always counts a fresh list).
extension AppModel {
    /// Beside the onboarding file: the app's support folder (a test's own folder in tests).
    var providerRequestsFile: URL { onboardingFile.deletingLastPathComponent().appendingPathComponent("provider-requests.json") }

    /// The pane opened, the Settings window came back, or a change ended: what the CLI reports, then every open request
    /// asked about by its id. `then` learns whether this read succeeded and is the list the pane shows now.
    ///
    /// The list is one to act on only once a read that began after every change sent or settled answers (round 2,
    /// finding 1): from the moment a read begins no change is offered; an answer that a change overtook is not used (the
    /// read is made again, once); one that a later read overtook is not used either; a failed read leaves the list shown
    /// but not actionable.
    func loadProviders(pin: CodePin? = nil, retry: Bool = true, askUncertain: Bool = true,
                       pickerRead: Bool = false, then: ((Bool) -> Void)? = nil) {
        let attempt = providerCheck
        let target = snapshot?.adoption
        let adoption = routeAdoptionGeneration
        let changesBefore = providerChanges
        providerReadSeq += 1
        let seq = providerReadSeq
        settings.providers.stale = true
        readProviders(pin: pin) { [weak self] result in
            // Even a read started on a previous setup sheet must not update this attempt.
            guard let self else { return }
            guard self.providerCheck == attempt else {
                if pickerRead { then?(false) }
                return
            }
            if pickerRead, target != self.snapshot?.adoption {
                if seq == self.providerReadSeq { self.settings.providers.readFailed = true }
                then?(false)
                return
            }
            if self.providerChanges != changesBefore {
                // A change was sent or settled while this read ran: its list may be older than the change.
                if retry { return self.loadProviders(pin: pin, retry: false, askUncertain: askUncertain, then: then) }
                if seq == self.providerReadSeq { self.resolveProviderDecision() }
                return then?(false) ?? ()
            }
            guard seq > self.providerReadApplied else {
                // A later read already answered: its list stands (a read learning a CLI's code is not that read).
                return then?(pin == nil && !self.settings.providers.stale && !self.settings.providers.readFailed) ?? ()
            }
            // Replace a list invalidated by discovery unless a newer read is already doing so.
            if case .overtaken = result, retry, seq == self.providerReadSeq {
                return self.loadProviders(pin: pin, retry: false, askUncertain: askUncertain, then: then)
            }
            var fresh = false
            if case .status(let parsed, let observation) = result {
                self.providerEvidence.read(parsed, after: observation)
                self.providerReadApplied = seq
                self.settings.providers.status = parsed
                self.settings.providers.routeStatusCurrent = adoption == self.routeAdoptionGeneration
                self.settings.providers.readFailed = false
                fresh = true
                // Only the latest read begun, answering after every change sent has ended, makes the list one to act on
                // (round 3, finding 1): an earlier answer while a later read is pending leaves it to that read.
                if self.providerInFlight.isEmpty, seq == self.providerReadSeq { self.settings.providers.stale = false }
            } else {
                // A failed read is the newest word on the list: an older read answering after it changes nothing (round 4,
                // note on correction 1), so [Read again] stays.
                self.providerReadApplied = seq
                self.settings.providers.readFailed = true
            }
            self.settings.providers.canRestart = self.snapshot?.ownerIsOwnChild == true
            // Opening the quick selector must never initiate a subscription operation.
            if !pickerRead { self.lookAtEarlierSignIn(fresh: fresh, seq: seq) }
            self.showOpenRequests()
            // Setup first needs to choose the sheet that can receive a recovered save.
            if seq == self.providerReadSeq { self.resolveProviderDecision() }
            if self.setup != .checkingProviders { self.reconcileOpenRequests(askUncertain: askUncertain) }
            // A synchronous recovery above may itself have installed a newer list. Only this read belongs to its pin.
            then?(fresh && (pin == nil || self.providerReadApplied == seq))
        }
    }

    /// Rows with a change whose outcome is not known yet say "Checking…" (also after the app was closed and opened); a
    /// change that adds a provider not in the list yet is shown on its own.
    func showOpenRequests() {
        guard let open = ProviderRequestsFile.read(providerRequestsFile) else {
            // Not readable: whether a change is open cannot be told, so none is offered (round 2, finding 4).
            settings.providers.journalUnreadable = true
            settings.providers.open = true
            return
        }
        settings.providers.journalUnreadable = false
        settings.providers.routeRequest = open.first(where: { $0.isRoute })
        if let route = settings.providers.routeRequest, !route.belongs(to: snapshot?.adoption) || providerSettled.contains(route.id) {
            settings.providers.routeStatusCurrent = false
        }
        let unanswered = open.filter { $0.ticket == nil }
        settings.providers.checking = Set(unanswered.compactMap(\.row))
        let rows = Set(settings.providers.status?.rows.map(\.id) ?? [])
        settings.providers.adding = unanswered.filter { !rows.contains($0.row ?? "") }.map(\.id)
        settings.providers.open = !open.isEmpty
    }

    /// Each request whose outcome is not known yet is asked about by its id; one with an answer leaves the list. A
    /// request whose own `apply` is still running here is not asked about: its reply is still to come.
    func reconcileOpenRequests(askUncertain: Bool = true) {
        guard let open = ProviderRequestsFile.read(providerRequestsFile), !open.isEmpty else { return }
        for request in open where !providerAsking.contains(request.id) && !providerInFlight.contains(request.id)
            && (askUncertain || !providerUncertain.contains(request.id)) {
            if request.isRoute {
                if providerSettled.contains(request.id) { forgetProviderRequest(request.id) }
                else { checkRouteRequest(request) }
                continue
            }
            providerAsking.insert(request.id)
            // Only the form that asked about a journalled save may report its failure.
            // A live submission already has its own pendingRequest or savedFor.
            if setup == .provider(.key), request.what == "openrouter", setupOwnsRequest(request),
               let sheet = settings.providers.sheet, !sheet.busy, !sheet.ended, sheet.key.isEmpty,
               sheet.savedFor == nil, sheet.pendingRequest == nil {
                settings.providers.sheet?.recoveringRequest = request.id
            }
            apply(["request_id": request.id], operation: "result", limit: 20) { [weak self] reply in
                guard let self else { return }
                self.providerAsking.remove(request.id)
                let outcome = ProviderOutcome.of(result: reply)
                guard outcome != .noAnswer else { return }   // still "Checking…"; asked again at the next read
                if self.providerSettled.contains(request.id) {
                    // Its final outcome was already said; only the record that could not be updated then is tidied now.
                    if outcome.isDefinitive { self.forgetProviderRequest(request.id) }
                    return
                }
                if case .waiting = outcome, request.ticket != nil { return }   // still waiting, as it was
                self.settle(request, outcome, reload: true)
                // The sheet still waiting for this very save learns its outcome too (round 2, finding 3).
                if self.settings.providers.sheet?.pendingRequest == request.id { self.sheetOutcome(outcome, id: request.id) }
            }
        }
    }

    /// True while a change may not be begun: one is being sent, is unanswered or waits, or the list is not fresh since.
    var providerChangeBlocked: Bool {
        let p = settings.providers
        return p.stale || p.open || !providerInFlight.isEmpty || p.status?.canSave != true
    }

    /// Sends one change under a new request id. The id is written down before anything is sent; nothing is sent when
    /// it cannot be (a lost reply could then not be asked about), and nothing while the app's record of changes cannot
    /// be read or still holds one (round 2, finding 4). `pin`: only in a process of that code (round 3, finding 4).
    func sendProviderChange(_ body: [String: Any], what: String, row: String, pin: CodePin? = nil,
                            requestID: String = ProviderRequest.newID(),
                            route: RouteReceipt? = nil,
                            done: @escaping (ProviderOutcome, String) -> Void) {
        let request = ProviderRequest(id: requestID, what: what, sent: Date(), row: row, fromSetup: inProviderSetup, route: route)
        guard var open = ProviderRequestsFile.read(providerRequestsFile) else {
            showOpenRequests()
            return done(.refused(code: "could_not_save", message: nil), request.id)
        }
        guard open.isEmpty else {
            showOpenRequests()
            return done(.refused(code: "change_open", message: nil), request.id)
        }
        open.append(request)
        guard ProviderRequestsFile.write(open, providerRequestsFile) else { return done(.refused(code: "could_not_save", message: nil), request.id) }
        var change = body
        change["request_id"] = request.id
        providerInFlight.insert(request.id)
        providerChanges += 1
        settings.providers.stale = true
        showOpenRequests()
        let origin = routeOrigin
        apply(change, pin: pin) { [weak self] reply in
            guard let self else { return }
            if request.isRoute {
                guard self.providerInFlight.remove(request.id) != nil else { return }
                guard self.ownsRoute(request, origin: origin) else { return done(.noAnswer, request.id) }
                let outcome = request.routeOutcome(reply, result: false)
                if outcome == .noAnswer {
                    done(outcome, request.id)
                    self.checkRouteRequest(self.rememberRouteWarning(request, reply: reply), afterApply: true)
                } else {
                    self.finishRoute(request, outcome, reply: reply)
                    done(outcome, request.id)
                }
                return
            }
            var outcome = ProviderOutcome.of(apply: reply)
            if outcome == .noAnswer {
                // No reply: asked by its id, never sent again. Until an answer comes the row says "Checking…".
                self.apply(["request_id": request.id], operation: "result", limit: 20) { [weak self] answer in
                    guard let self else { return }
                    self.providerInFlight.remove(request.id)
                    outcome = ProviderOutcome.of(result: answer)
                    if outcome != .noAnswer { self.settle(request, outcome, reload: true) }
                    done(outcome, request.id)
                    // Give the sheet its pending id before a synchronous reload can recover it.
                    if outcome == .noAnswer { self.loadProviders() }
                }
                return
            }
            self.providerInFlight.remove(request.id)
            self.settle(request, outcome, reload: true)
            done(outcome, request.id)
        }
    }

    /// An outcome is known: the request leaves the list (a waiting one keeps its ticket until it ends), and what it means
    /// is said once. An unreadable list is left as it is: the next read settles it.
    func settle(_ request: ProviderRequest, _ outcome: ProviderOutcome, reload: Bool) {
        if outcome.isDefinitive {
            // Definitive: remembered here whatever happens to the record below, and a waiting notice about it ends with
            // it. "Could not confirm" is not definitive: a definitive answer may still follow it (round 5, finding 3).
            providerSettled.insert(request.id)
            providerUncertain.remove(request.id)
            if settings.providers.noticeRequest == request.id { settings.providers.notice = nil }
        } else if outcome == .notConfirmed {
            // Asked about again only at a read the user begins, never by the reload below (it would ask at once again).
            providerUncertain.insert(request.id)
        }
        if var open = ProviderRequestsFile.read(providerRequestsFile) {
            switch outcome {
            case .waiting(let ticket):
                if let i = open.firstIndex(where: { $0.id == request.id }) { open[i].ticket = ticket }
                if request.isRoute, open.first?.id == request.id { open[0].route = request.route }
            default:
                open.removeAll { $0.id == request.id }
            }
            ProviderRequestsFile.write(open, providerRequestsFile)
        }
        providerChanges += 1
        settings.providers.stale = true
        showOpenRequests()
        // Record this before the reload. Even a synchronous result from it
        // can supersede a pending answer before the original callback runs.
        if routeSession?.request == request.id {
            routeSession?.outcome = outcome
            routeSession?.settledAt = providerChanges
        }
        // A retry gets a new id. Keep setup failures out of Settings even when a
        // different sheet is recovering the request after a relaunch.
        if setupOwnsRequest(request) {
            let sheet = settings.providers.sheet
            switch outcome {
            case .waiting:
                // sheetOutcome reloads after recording savedFor. A synchronous
                // result from that reload must already know which save it ends.
                if sheet?.status == "saving" || sheet?.pendingRequest == request.id { return }
            case .refused, .cancelled, .restartNeeded, .notConfirmed:
                if sheet?.savedFor == request.id {
                    // Retire the waiting save's read-back before reopening the form.
                    updateSheet { $0.saved = false; $0.savedFor = nil; $0.readBack = nil }
                    sheetOutcome(outcome, id: request.id)
                } else if setup == .provider(.key), sheet?.recoveringRequest == request.id,
                          sheet?.key.isEmpty == true, sheet?.busy == false {
                    settings.providers.sheet?.recoveringRequest = nil
                    sheetOutcome(outcome, id: request.id)
                }
            case .applied, .noAnswer: break
            }
        } else {
            switch outcome {
            case .notConfirmed: settings.providers.notice = "not_confirmed"; settings.providers.noticeMessage = nil
            case .restartNeeded: settings.providers.notice = "restart_needed"; settings.providers.noticeMessage = nil
            case .refused(let code, let message): settings.providers.notice = "refused:" + code; settings.providers.noticeMessage = message
            default: break
            }
        }
        if reload && request.isRoute { return loadProviders(askUncertain: false, pickerRead: true) }
        if reload { loadProviders(askUncertain: false) }
    }

    /// A change whose final outcome was already said leaves the app's record (when it can be written now).
    func forgetProviderRequest(_ id: String) {
        guard var open = ProviderRequestsFile.read(providerRequestsFile), open.contains(where: { $0.id == id }) else { return }
        open.removeAll { $0.id == id }
        if ProviderRequestsFile.write(open, providerRequestsFile) { showOpenRequests() }
    }

    /// A waiting change cancelled by its ticket (H11). `not_found` only says the ticket no longer waits (applied, replaced
    /// or cancelled): what became of the change is asked by its own id when the app sent it, and otherwise said neutrally.
    func cancelProviderChange(_ ticket: String) {
        guard !settings.providers.cancelling.contains(ticket) else { return }
        if let route = settings.providers.routeRequest, settings.providers.concernsRoute(ticket) {
            return cancelRouteRequest(route, ticket: ticket)
        }
        guard let open = ProviderRequestsFile.read(providerRequestsFile) else { return showOpenRequests() }
        if open.contains(where: { $0.isRoute && $0.ticket == ticket }) {
            return showOpenRequests()
        }
        settings.providers.cancelling.insert(ticket)
        settings.providers.notice = nil
        // The change this ticket belongs to, known before the cancel is sent (round 5, finding 1): an answer that comes
        // after its final outcome was learned says nothing, whatever the record holds by then.
        let sentFor = (ProviderRequestsFile.read(providerRequestsFile) ?? []).first { $0.ticket == ticket }
        apply(["ticket": ticket], operation: "cancel", limit: 30) { [weak self] reply in
            guard let self else { return }
            if let id = sentFor?.id, self.providerSettled.contains(id) {
                self.settings.providers.cancelling.remove(ticket)
                return self.loadProviders()
            }
            let code = (reply?["error"] as? [String: Any])?["code"] as? String
            let ours = (ProviderRequestsFile.read(self.providerRequestsFile) ?? []).first { $0.ticket == ticket } ?? sentFor
            // The ticket stays busy until what became of it is known, the lookup by the change's id included (round 3,
            // finding 3): no second Cancel meanwhile.
            let recovering = ours != nil && (code == "not_found" || code == "uncertain" || reply == nil)
            if !recovering { self.settings.providers.cancelling.remove(ticket) }
            if reply?["ok"] as? Bool == true, reply?["state"] as? String == "cancelled" {
                if let ours { self.settle(ours, .cancelled, reload: true) } else { self.loadProviders() }
            } else if code == "already_applying" {
                self.settings.providers.notice = "applying_now"
                self.loadProviders()
            } else if let ours, code == "not_found" || code == "uncertain" || reply == nil {
                // Asked by the change's own id: the answer says whether it was applied, cancelled, or still waits.
                self.apply(["request_id": ours.id], operation: "result", limit: 20) { [weak self] answer in
                    guard let self else { return }
                    self.settings.providers.cancelling.remove(ticket)
                    let outcome = ProviderOutcome.of(result: answer)
                    // Settled meanwhile by a newer answer (known here even when the record could not be updated): this
                    // one says nothing more (round 4, finding 1).
                    guard !self.providerSettled.contains(ours.id),
                          (ProviderRequestsFile.read(self.providerRequestsFile) ?? []).contains(where: { $0.id == ours.id }) else {
                        return self.loadProviders()
                    }
                    switch outcome {
                    case .noAnswer:
                        // Neither the cancellation nor the change's outcome is known (round 2, finding 5).
                        self.settings.providers.notice = "cancel_not_confirmed"
                        self.settings.providers.noticeRequest = ours.id
                        self.loadProviders()
                    case .waiting(let now):
                        // Briglia says it still waits: it was not cancelled (under a new ticket, that one is kept). The
                        // notice is about this change only: its final answer, whenever it comes, clears it.
                        if now != ticket { self.settle(ours, outcome, reload: false) }
                        self.settings.providers.notice = "still_waiting"
                        self.settings.providers.noticeRequest = ours.id
                        self.loadProviders()
                    default:
                        self.settle(ours, outcome, reload: true)
                    }
                }
            } else if code == "not_found" {
                self.settings.providers.notice = "no_longer_waiting"
                self.loadProviders()
            } else if code == "uncertain" || reply == nil {
                self.settings.providers.notice = "cancel_not_confirmed"
                self.settings.providers.noticeRequest = sentFor?.id
                self.loadProviders()
            } else {
                self.settings.providers.notice = "refused:" + (code ?? "cancel")
                self.settings.providers.noticeMessage = (reply?["error"] as? [String: Any])?["message"] as? String
                self.loadProviders()
            }
        }
    }

    // MARK: Events

    public func provider(_ event: ProviderEvent) {
        if case .provider(let step) = setup, handleSetupProvider(event, step: step) { return }
        var pane = settings.providers
        switch event {
        case .add:
            guard !providerChangeBlocked else { return }
            pane.sheet = ProviderSheet(first: (pane.status?.rows.isEmpty ?? true))
            pane.notice = nil
        case .close:
            guard pane.sheet?.busy != true else { return }
            // Closing the sheet during a sign-in cancels it, by its owner (plan §21.5.2).
            settings.providers = pane
            abandonSignIn()
            pane = settings.providers
            pane.sheet = nil
        case .back:
            guard var sheet = pane.sheet, !sheet.busy, sheet.pendingRequest == nil, !sheet.ended else { return }
            // Leaving a sign-in's page cancels it, by its owner, as closing the sheet does.
            if sheet.signIn.attempt != 0 { settings.providers = pane; abandonSignIn(); pane = settings.providers; sheet = pane.sheet ?? sheet }
            if sheet.replacing || sheet.page == .choose { pane.sheet = nil } else { sheet = ProviderSheet(first: sheet.first); pane.sheet = sheet }
        case .choose(let page):
            guard var sheet = pane.sheet, !sheet.ended, sheet.pendingRequest == nil else { return }
            // OpenRouter already saved: the same page replaces its key (keeping its model and settings), and says so.
            if page == .openrouter, pane.status?.rows.contains(where: { $0.id == "openrouter" }) == true {
                sheet = ProviderSheet(page: .openrouter, replacing: true)
            } else {
                sheet.page = page; sheet.status = nil
                if page == .openrouter { sheet.model = pane.status?.setupDefault?.model }
            }
            pane.sheet = sheet
        case .openOpenRouter:
            open("https://openrouter.ai/keys")
        case .key(let key):
            guard var sheet = pane.sheet, !sheet.busy, !sheet.ended else { return }
            sheet.key = String(key.prefix(500)); if sheet.status != nil, sheet.pendingRequest == nil { sheet.status = nil }
            if sheet.key.isEmpty { sheet.useResponses = false }
            pane.sheet = sheet
        case .model(let model):
            guard var sheet = pane.sheet, !sheet.busy, !sheet.ended else { return }
            sheet.model = model; pane.sheet = sheet
        case .otherModel(let text):
            guard var sheet = pane.sheet, !sheet.busy, !sheet.ended else { return }
            sheet.otherModel = String(text.prefix(200)); pane.sheet = sheet
        case .serverName(let text):
            guard var sheet = pane.sheet, !sheet.busy, !sheet.ended else { return }
            sheet.serverName = String(text.prefix(40)); if sheet.pendingRequest == nil { sheet.status = nil }; pane.sheet = sheet
        case .serverAddress(let text):
            guard var sheet = pane.sheet, !sheet.busy, !sheet.ended else { return }
            sheet.serverAddress = String(text.prefix(300)); sheet.serverModels = nil; if sheet.pendingRequest == nil { sheet.status = nil }
            pane.sheet = sheet
        case .quickFill(let which):
            guard var sheet = pane.sheet, !sheet.busy, !sheet.ended else { return }
            sheet.serverAddress = which == "lmstudio" ? "http://localhost:1234/v1" : "http://localhost:11434/v1"
            if sheet.serverName.isEmpty { sheet.serverName = which == "lmstudio" ? "LM Studio" : "Ollama" }
            sheet.serverModels = nil; if sheet.pendingRequest == nil { sheet.status = nil }
            pane.sheet = sheet
        case .responses(let on):
            guard var sheet = pane.sheet, !sheet.busy, !sheet.ended else { return }
            sheet.useResponses = on && !sheet.key.isEmpty; pane.sheet = sheet
        case .saveOpenRouter:
            settings.providers = pane
            return saveOpenRouter()
        case .lookForModels:
            settings.providers = pane
            return lookForServerModels()
        case .saveServer:
            settings.providers = pane
            return saveServer()
        case .checkSaved:
            settings.providers = pane
            return checkSheetRequest()
        case .use(let id):
            settings.providers = pane
            return useProvider(id)
        case .remove(let id):
            settings.providers = pane
            return removeProvider(id)
        case .replaceKey:
            guard !providerChangeBlocked else { return }
            pane.sheet = ProviderSheet(page: .openrouter, replacing: true)
        case .cancelChange(let ticket, let request):
            settings.providers = pane
            if let request { return cancelRouteRequest(request, ticket: ticket) }
            return cancelProviderChange(ticket)
        case .refresh:
            settings.providers = pane
            return loadProviders()
        case .restart:
            // Only a Briglia this app runs itself can be restarted from here.
            if let instance = snapshot?.owner?.instanceID, snapshot?.ownerIsOwnChild == true {
                request(.beginRestart(instance: instance, whenIdle: true))
            }
            pane.notice = nil
            if var sheet = pane.sheet, sheet.status == "restart_needed" { sheet.status = nil; pane.sheet = sheet }
        case .openFullSettings:
            openFullSettings()
        case .savedAccount, .differentAccount, .recoverAccount, .confirmAccountSwitch,
             .signIn, .cancelSignIn, .signInLate, .signInPaste, .sendPaste, .startAgain, .addVoiceKey, .skipVoiceKey, .cancelEarlierSignIn:
            settings.providers = pane
            return signInEvent(event)
        }
        settings.providers = pane
    }

    private func updateSheet(_ change: (inout ProviderSheet) -> Void) {
        guard var sheet = settings.providers.sheet else { return }
        change(&sheet)
        settings.providers.sheet = sheet
    }

    /// The probe's words, sorted into the page's errors (the OpenRouter probe has no code of its own).
    static func openRouterProblem(_ reply: [String: Any]?) -> String {
        guard let reply else { return "offline" }
        let reason = (reply["reason"] as? String ?? "").lowercased()
        if reason.contains("http 401") || reason.contains("http 403") { return "refused" }
        if reason.contains("http 402") { return "no_credit" }
        if reason.contains("unreachable") || reason.contains("no http response") { return "offline" }
        return "check_failed"
    }

    /// What a save's outcome means for the sheet: a lost reply keeps the request open (Check again asks by its id, and
    /// Save stays off); a reply Briglia cannot confirm ends the form for the rest of its life (the list shows what is
    /// true; round 2, finding 2).
    func sheetOutcome(_ outcome: ProviderOutcome, id: String) {
        switch outcome {
        case .applied, .waiting:
            // Saved as soon as the CLI confirms it, on this sheet; what a later read adds is for this submission only
            // (round 3, finding 2).
            updateSheet { $0.pendingRequest = nil; $0.key = ""; $0.status = nil; $0.saved = true; $0.savedFor = id }
            sheetSaved(id)
        case .restartNeeded: updateSheet { $0.status = "restart_needed"; $0.pendingRequest = nil }
        case .notConfirmed: updateSheet { $0.key = ""; $0.status = "not_confirmed"; $0.pendingRequest = nil; $0.ended = true }
        case .noAnswer: updateSheet { $0.key = ""; $0.status = "unanswered"; $0.pendingRequest = id }
        case .refused(let code, let message):
            updateSheet { s in
                s.pendingRequest = nil
                s.status = code == "servers_full" ? "servers_full" : code == "invalid_value" && s.page == .server ? "invalid"
                    : code == "cli_changed" || code == "change_open" ? code : "save_failed"
                s.reason = message
            }
        case .cancelled: updateSheet { $0.status = "save_failed"; $0.pendingRequest = nil }
        }
    }

    /// [Check again] on a sheet whose save got no answer: asked by that save's own id, never sent again. The CLI's answer
    /// is this save's, whatever became of the app's record of it meanwhile (settled by a refresh, or unreadable): the
    /// record is settled when it is there, and the sheet always says what the CLI answered (round 2, finding 3).
    func checkSheetRequest() {
        guard let id = settings.providers.sheet?.pendingRequest, settings.providers.sheet?.status != "checking" else { return }
        updateSheet { $0.status = "checking" }
        apply(["request_id": id], operation: "result", limit: 20) { [weak self] reply in
            guard let self, self.settings.providers.sheet?.pendingRequest == id else { return }
            let outcome = ProviderOutcome.of(result: reply)
            if outcome != .noAnswer, let request = (ProviderRequestsFile.read(self.providerRequestsFile) ?? []).first(where: { $0.id == id }) {
                self.settle(request, outcome, reload: true)
            } else if self.inProviderSetup, outcome == .applied {
                // A definitive answer for this save still counts if its journal entry is gone.
                self.providerSettled.insert(id)
            }
            self.sheetOutcome(outcome, id: id)
        }
    }

    /// After a confirmed save: what is saved, read back for the OpenRouter page (model and host), and only onto the sheet
    /// of that same submission.
    private func sheetSaved(_ id: String) {
        if inProviderSetup, settings.providers.sheet?.page == .choose { return showSaved(id) }
        guard settings.providers.sheet?.page == .openrouter else { return loadProviders() }
        showSaved(id)
    }

    /// After a confirmed save: what is saved, read back. Model and host are said only from a fresh read, and only on the
    /// sheet still showing that submission.
    func showSaved(_ id: String) {
        loadProviders { [weak self] fresh in
            guard let self, self.settings.providers.sheet?.savedFor == id else { return }
            let status = self.settings.providers.status
            let row = status?.openRouter
            if self.inProviderSetup {
                guard fresh, !self.providerChangeBlocked else {
                    return self.updateSheet { $0.readBack = "failed" }
                }
                if self.settings.providers.sheet?.afterChatGPT == true {
                    guard row != nil, status?.chatGPTInUse == true else {
                        let settled = self.providerSettled.contains(id)
                        return self.updateSheet { $0.readBack = settled ? "conflict" : "failed" }
                    }
                } else {
                    guard let row else { return self.updateSheet { $0.readBack = "failed" } }
                    if self.setup == .provider(.key) { return self.showProviderChoice() }
                    if row.inUse { return self.afterProviderSetup() }
                    return self.updateSheet { $0.readBack = "failed" }
                }
            }
            self.updateSheet { s in
                s.savedModel = fresh ? row?.model : nil
                s.savedHost = fresh ? row?.host : nil
                s.savedHostNames = fresh ? row?.hostNames ?? [] : []
                // What voice and images use, and whether ChatGPT is in use, only from this read (B3b round 1, note).
                s.readBack = fresh ? "done" : "failed"
                s.mediaVia = fresh ? status?.mediaVia : nil
                s.chatgptInUse = fresh ? status?.chatGPTInUse : nil
            }
        }
    }

    func saveOpenRouter() {
        guard let sheet = settings.providers.sheet, !sheet.busy, sheet.pendingRequest == nil, !sheet.ended else { return }
        let key = sheet.key.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = settings.providers.status?.rows.first { $0.id == "openrouter" }
        let model: String?
        if inProviderSetup {
            model = settings.providers.status?.setupDefault?.model
        } else if sheet.replacing {
            model = current?.model
        } else {
            // "Another model…" with nothing typed is no model.
            if sheet.model == ProviderSheet.otherModelTag, sheet.chosenModel == nil { return }
            model = sheet.chosenModel ?? settings.providers.status?.setupDefault?.model
        }
        guard !key.isEmpty, let model else { return }
        // Replacing the key keeps everything else as the CLI reports it; without those values known, it is not done here.
        if sheet.replacing, current?.textOnly == nil { return updateSheet { $0.status = "full_settings" } }
        updateSheet { $0.status = "checking"; $0.reason = nil }
        // The check first: nothing is saved unless the key works.
        apply(["kind": "openrouter", "api_key": key, "model": model], operation: "probe", limit: 45) { [weak self] reply in
            guard let self, self.settings.providers.sheet?.status == "checking" else { return }
            guard reply?["ok"] as? Bool == true else {
                return self.updateSheet { $0.status = Self.openRouterProblem(reply); $0.reason = reply?["reason"] as? String }
            }
            self.updateSheet { $0.status = "saving" }
            var section: [String: Any] = ["profile": "openrouter", "api_key": key, "model": model]
            if sheet.afterChatGPT {
                // A second provider: ChatGPT stays the one in use (§21.5.2a).
                section["activate"] = false
            } else if sheet.replacing, let current {
                if let effort = current.effort { section["effort"] = effort }
                if let textOnly = current.textOnly { section["text_only"] = textOnly }
                section["activate"] = current.inUse
            } else if sheet.first {
                section["activate"] = true
                if self.settings.providers.status?.setupDefault?.presetHostPin == true, model == self.settings.providers.status?.setupDefault?.model {
                    section["preset_host_pin"] = true
                }
            }
            self.sendProviderChange(["provider": section], what: sheet.replacing ? "openrouter_key" : "openrouter", row: "openrouter") { [weak self] outcome, id in
                self?.sheetOutcome(outcome, id: id)
            }
        }
    }

    /// Before a key goes to a server: the CLI that will receive it is asked again, and must have the address rule. The
    /// read, the check and the save after it all run through that one CLI, by its identity (round 2, finding 6): when it
    /// changes on the way, the key is not sent.
    private func withFreshKeyRule(_ go: @escaping (CodePin) -> Void, refused: @escaping (String) -> Void) {
        // The read learns the code of the very process that answers it (round 3, finding 4); every keyed call after it
        // runs only in a process of that same code, checked before it has run.
        let learned = CodePin.learn()
        loadProviders(pin: learned) { [weak self] fresh in
            guard let self else { return }
            guard fresh, let status = self.settings.providers.status, status.canAddServer else { return refused("update_needed") }
            // A launcher (or code that cannot be read) answered: which CLI would get the key cannot be told (round 4,
            // finding 2). Nothing keyed is sent from here.
            guard !learned.learnedNothing, let code = learned.cdhash else { return refused("not_checkable") }
            let checkResponder = status.capabilities.contains("responder_cdhash")
            guard !checkResponder || status.responderCDHash == code else { return refused("not_checkable") }
            go(CodePin.require(code, checkResponder: checkResponder))
        }
    }

    func lookForServerModels() {
        guard let sheet = settings.providers.sheet, !sheet.busy, !sheet.ended else { return }
        let address = sheet.serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return }
        updateSheet { $0.status = "looking" }
        let go = { [weak self] (pin: CodePin?) in
            guard let self else { return }
            var body: [String: Any] = ["kind": "models", "base_url": address]
            if !sheet.key.isEmpty { body["api_key"] = sheet.key }
            self.apply(body, operation: "probe", limit: 45, pin: pin) { [weak self] reply in
                guard let self, self.settings.providers.sheet?.status == "looking" else { return }
                if reply?["ok"] as? Bool == true, let models = reply?["models"] as? [String] {
                    self.updateSheet { $0.status = nil; $0.serverModels = models; if $0.model == nil { $0.model = models.first } }
                } else {
                    self.updateSheet { $0.status = Self.serverProblem(reply); $0.serverModels = nil }
                }
            }
        }
        if sheet.key.isEmpty { go(nil) } else { withFreshKeyRule({ go($0) }) { [weak self] why in self?.updateSheet { $0.status = why } } }
    }

    static func serverProblem(_ reply: [String: Any]?) -> String {
        let code = (reply?["error"] as? [String: Any])?["code"] as? String
        switch code {
        case "insecure_address"?, "insecure_redirect"?, "stored_key_other_address"?: return "insecure_address"
        case "no_models"?: return "no_models"
        case "servers_full"?: return "servers_full"
        case "cli_changed"?: return "cli_changed"
        case "invalid_value"?, "missing_field"?: return "unreachable"
        default: return reply?["ok"] as? Bool == false && reply?["reason"] != nil ? "model" : "unreachable"
        }
    }

    func saveServer() {
        guard let sheet = settings.providers.sheet, !sheet.busy, sheet.pendingRequest == nil, !sheet.ended else { return }
        let name = sheet.serverName.trimmingCharacters(in: .whitespaces)
        // An address that is only spaces is no address: nothing is sent (the CLI would take it as absent).
        let address = sheet.serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = sheet.chosenModel ?? (sheet.model == nil && !sheet.otherModel.trimmingCharacters(in: .whitespaces).isEmpty
                                          ? sheet.otherModel.trimmingCharacters(in: .whitespaces) : nil)
        guard !name.isEmpty, !address.isEmpty, let model else { return }
        if settings.providers.status?.rows.contains(where: { ($0.name ?? "").lowercased() == name.lowercased() }) == true {
            return updateSheet { $0.status = "name" }
        }
        let keyed = !sheet.key.isEmpty
        let responses = sheet.useResponses && keyed
        updateSheet { $0.status = "checking" }
        let go = { [weak self] (pin: CodePin?) in
            guard let self else { return }
            // The CLI checks the server before it is saved: a keyless one as `local`, a keyed one as `custom` or
            // `responses`, the key going only where its address rule allows.
            var probe: [String: Any] = ["kind": responses ? "responses" : (keyed ? "custom" : "local"), "base_url": address, "model": model]
            if keyed { probe["api_key"] = sheet.key }
            self.apply(probe, operation: "probe", limit: 60, pin: pin) { [weak self] reply in
                guard let self, self.settings.providers.sheet?.status == "checking" else { return }
                guard reply?["ok"] as? Bool == true else { return self.updateSheet { $0.status = Self.serverProblem(reply); $0.reason = reply?["reason"] as? String } }
                self.updateSheet { $0.status = "saving" }
                var section: [String: Any] = ["action": "save", "name": name, "base_url": address, "model": model, "activate": sheet.first]
                if keyed { section["api_key"] = sheet.key }
                if responses { section["protocol"] = "responses" }
                // The save runs only in a process of the code that checked the address, or not at all.
                self.sendProviderChange(["server": section], what: "server", row: "server:new", pin: pin) { [weak self] outcome, id in
                    self?.sheetOutcome(outcome, id: id)
                }
            }
        }
        if keyed { withFreshKeyRule({ go($0) }) { [weak self] why in self?.updateSheet { $0.status = why } } } else { go(nil) }
    }

    /// "Use": the saved provider becomes the one in use, with every setting as the CLI reports it.
    func useProvider(_ id: String, done: @escaping (ProviderOutcome, String) -> Void = { _, _ in }) {
        guard !providerChangeBlocked, let s = settings.providers.status, let row = s.rows.first(where: { $0.id == id }), !row.inUse else { return }
        settings.providers.notice = nil
        let body: [String: Any]
        switch row.kind {
        case .server(let server?): body = ["server": ["action": "use", "id": server], "accept_pending": true]
        case .openrouter, .openai:
            // A profile is used by saving it again as it is: its model, effort and text-only setting all as reported.
            guard let model = row.model, let textOnly = row.textOnly else { return }
            var section: [String: Any] = ["profile": id, "model": model, "text_only": textOnly, "activate": true]
            if let effort = row.effort { section["effort"] = effort }
            body = ["provider": section, "accept_pending": true]
        default: return
        }
        sendProviderChange(body, what: "use", row: id, done: done)
    }

    /// "Remove": never the provider in use and never the only one, counted on a fresh list (plan §21.5).
    func removeProvider(_ id: String) {
        guard !providerChangeBlocked, let s = settings.providers.status, s.rows.count > 1, let row = s.rows.first(where: { $0.id == id }),
              !row.inUse else { return }
        settings.providers.notice = nil
        let body: [String: Any]
        switch row.kind {
        case .server(let server?): body = ["server": ["action": "remove", "id": server]]
        case .openrouter, .openai, .opencode: body = ["provider": ["profile": id, "remove": true]]
        default: return
        }
        sendProviderChange(body, what: "remove", row: id) { _, _ in }
    }
}
