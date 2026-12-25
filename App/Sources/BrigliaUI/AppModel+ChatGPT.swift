import AppKit
import Foundation
import HostKit
import StarterCore

/// Sign in with ChatGPT (Beta B design §5.1, plan §21.5.2, §18 N10) and the optional OpenRouter key after it (§21.5.2a).
///
/// Every attempt has a number. Each answer, poll, paste, cancel and child ending carries the number of the attempt it was
/// asked for, and changes nothing unless the sheet still shows that attempt (B3b round 1, finding 3). Nothing is said as
/// an outcome that was not learned: an answer that leaves it open is followed by `siwc_status`, and what stays unknown is
/// said as "could not confirm", with the list read again (finding 1). Every wait is bounded (finding 4).
extension AppModel {
    var signInRecordFile: URL { onboardingFile.deletingLastPathComponent().appendingPathComponent("chatgpt-signin.json") }
    /// A running Briglia's attempt this app showed: asked about at the next look, if the app ended meanwhile.
    var daemonSignInFile: URL { onboardingFile.deletingLastPathComponent().appendingPathComponent("chatgpt-signin-daemon.json") }

    /// Seconds since 1970 (the sign-in's own times are in these units).
    private func epochNow() -> Int { Int(Date().timeIntervalSince1970) }

    /// Whether the sheet still shows this attempt.
    private func shows(_ attempt: Int) -> Bool { attempt != 0 && settings.providers.sheet?.signIn.attempt == attempt }

    /// Changes the sign-in shown, only while it is still this attempt.
    private func updateSignIn(_ attempt: Int, _ change: (inout SignIn) -> Void) {
        guard shows(attempt), var sheet = settings.providers.sheet else { return }
        change(&sheet.signIn)
        settings.providers.sheet = sheet
    }

    /// The ChatGPT page's events (called from `provider(_:)`).
    func signInEvent(_ event: ProviderEvent) {
        switch event {
        case .signIn, .savedAccount, .differentAccount, .recoverAccount, .confirmAccountSwitch:
            guard var sheet = settings.providers.sheet, sheet.page == .chatgpt, !sheet.busy,
                  !providerChangeBlocked, !settings.providers.readFailed else { return }
            let choice = sheet.signIn.select(event, current: settings.providers.status?.chatgptAccount,
                                             assistant: signInAssistant)
            settings.providers.sheet = sheet
            if let choice { startSignIn(choice) }
        case .startAgain: startAgain()
        case .cancelSignIn: cancelSignIn()
        case .signInPaste(let text):
            guard let attempt = settings.providers.sheet?.signIn.attempt else { return }
            updateSignIn(attempt) { $0.paste = SignIn.containsHint(text) ? "" : String(text.prefix(4000)) }
        case .sendPaste: sendPaste()
        case .addVoiceKey:
            guard settings.providers.sheet != nil else { return }
            var sheet = ProviderSheet(page: .openrouter)
            sheet.afterChatGPT = true
            sheet.model = settings.providers.status?.setupDefault?.model
            settings.providers.sheet = sheet
        case .skipVoiceKey: settings.providers.sheet = nil
        case .cancelEarlierSignIn: cancelEarlierSignIn()
        default: break
        }
    }

    // MARK: Starting

    // The window's display name can be a placeholder while discovery is incomplete.
    var signInAssistant: String? {
        snapshot?.owner?.display.assistantName ?? snapshot?.stored?.display.assistantName
    }

    private func currentAccountChoice(_ start: SignIn.BrowserStart) -> Bool {
        if start.different && (providerChangeBlocked || settings.providers.readFailed) { return false }
        return start.matches(settings.providers.status?.chatgptAccount, assistant: signInAssistant)
    }

    private func accountChanged() {
        settings.providers.sheet?.signIn = SignIn()
        settings.providers.sheet?.status = "account_changed"
    }

    /// Who owns the attempt is learned from the reply: a running Briglia answers a forwarded start at once; `no_owner`
    /// means no Briglia runs, and the app's own child takes it.
    private func startSignIn(_ choice: SignIn.BrowserStart) {
        // A sign-in saves a provider: like any change, one at a time and on a fresh list.
        guard settings.providers.sheet?.page == .chatgpt, !providerChangeBlocked, !settings.providers.readFailed else { return }
        signInRestartWanted = nil
        guard currentAccountChoice(choice) else { return accountChanged() }
        // An earlier child of this app that has not ended yet, or one an earlier run of the app recorded that may still
        // run: no second one beside it, and its record is never written over (round 1, finding 4; round 2, note 3).
        guard signInSession == nil, !earlierChildMayRun() else {
            settings.providers.sheet?.status = "earlier_sign_in"
            return
        }
        signInAttempt += 1
        let attempt = signInAttempt
        settings.providers.sheet?.signIn = SignIn()
        settings.providers.sheet?.signIn.start = choice
        settings.providers.sheet?.signIn.attempt = attempt
        settings.providers.sheet?.signIn.signedInBefore = chatgptSignedIn
        settings.providers.sheet?.signIn.phase = "starting"
        settings.providers.sheet?.status = nil
        // Someone else can change the roster while the confirmation is on screen.
        // Check a fresh read before sending a switch, including a restarted one.
        if choice.different {
            loadProviders { [weak self] fresh in
                guard let self, self.shows(attempt), self.settings.providers.sheet?.signIn.phase == "starting" else { return }
                guard fresh, !self.providerChangeBlocked, !self.settings.providers.readFailed,
                      self.signInSession == nil, !self.earlierChildMayRun(),
                      self.currentAccountChoice(choice) else { return self.accountChanged() }
                self.settings.providers.sheet?.signIn.signedInBefore = self.chatgptSignedIn
                self.sendSignInStart(choice, attempt: attempt)
            }
        } else {
            sendSignInStart(choice, attempt: attempt)
        }
    }

    private func sendSignInStart(_ choice: SignIn.BrowserStart, attempt: Int) {
        apply(choice.request(wait: false), operation: "subscription", limit: 30) { [weak self] reply in
            guard let self else { return }
            guard self.shows(attempt), self.settings.providers.sheet?.signIn.phase == "starting" else {
                // Nobody waits for this attempt any more (the sheet was closed): one a running Briglia opened is cancelled.
                if reply?["owner"] as? String == "daemon", reply?["state"] as? String == "waiting" {
                    self.cancelUnshown(pending: reply?["pending"] as? String, record: nil)
                }
                return
            }
            self.startAnswered(reply, attempt: attempt)
        }
    }

    private func startAnswered(_ reply: [String: Any]?, attempt: Int) {
        let code = (reply?["error"] as? [String: Any])?["code"] as? String
        if reply?["owner"] as? String == "daemon" { return daemonStarted(reply ?? [:], attempt: attempt) }
        switch code {
        case "no_owner"?:
            startChild(attempt)
        case "owner_protocol_unsupported"?:
            updateSignIn(attempt) { $0.phase = nil }
            settings.providers.sheet?.status = "restart_needed"
        case "uncertain"?, nil where reply == nil:
            reconcileLostStart(attempt)
        default:
            updateSignIn(attempt) { s in
                s.phase = "ended"
                s.message = s.safeMessage(((reply?["error"] as? [String: Any])?["message"] as? String) ?? reply?["message"] as? String)
            }
        }
    }

    /// A start whose answer was lost (the app's own request, or the child's forwarded one): it may have reached a running
    /// Briglia. Asked, never assumed: only an attempt it has waiting is taken up; anything else is a start that did not
    /// happen.
    private func reconcileLostStart(_ attempt: Int) {
        apply(SignIn.statusRequest, operation: "subscription", limit: 20) { [weak self] status in
            guard let self else { return }
            let state = status?["owner"] as? String == "daemon" ? status?["state"] as? String : nil
            guard self.shows(attempt), self.settings.providers.sheet?.signIn.phase == "starting" else {
                // Nobody waits for this attempt any more (the window was closed): the attempt a running Briglia has
                // waiting, which this lost start would have been taken up as, is cancelled, as a late answer of a start is
                // (round 3, note).
                if state == "waiting" { self.cancelUnshown(pending: status?["pending"] as? String, record: nil) }
                return
            }
            if state == "waiting" || state == "finishing" { return self.daemonStarted(status ?? [:], attempt: attempt, immediate: false) }
            self.updateSignIn(attempt) { $0.phase = "ended"; $0.message = nil }
        }
    }

    // MARK: A running Briglia owns the attempt

    private var cliNamesAttempts: Bool {
        !settings.providers.readFailed && settings.providers.status?.capabilities.contains("siwc_attempt_ids") == true
    }

    /// The CLI carries the id, but only the running owner can compare it with its current attempt.
    private var daemonNamesAttempts: Bool {
        cliNamesAttempts && snapshot?.owner?.capabilities?.contains("siwc_attempt_ids") == true
    }

    private func namedCancel(_ pending: String?) -> [String: Any]? {
        guard daemonNamesAttempts, let pending else { return nil }
        return ["action": "siwc_cancel_attempt", "pending": pending]
    }

    /// Only the owner's status for this attempt can give a verdict. A lost answer can still be polled.
    /// A refusal (including an older CLI rejecting the action) never leads to an unnamed retry.
    private static func unconfirmed(_ reply: [String: Any]?, pending: String?) -> Bool {
        guard let reply else { return false }
        if let error = reply["error"] {
            // A lost connection can also arrive as a transport error from setup-api.
            return (error as? [String: Any])?["code"] as? String != "uncertain" || reply["state"] != nil
        }
        guard reply["owner"] as? String == "daemon", let state = reply["state"] as? String,
              SignIn.finalStates.contains(state) || ["waiting", "finishing", "cancelling"].contains(state) else { return true }
        guard let pending else { return SignIn.finalStates.contains(state) }
        return reply["pending"] as? String != pending
    }

    private func daemonStarted(_ reply: [String: Any], attempt: Int, immediate: Bool = true) {
        let state = reply["state"] as? String
        guard let signIn = settings.providers.sheet?.signIn, signIn.acceptsPending(reply["pending"] as? String) else {
            return updateSignIn(attempt) { $0.phase = "ended" }
        }
        if let state, SignIn.finalStates.contains(state) {
            updateSignIn(attempt) { $0.owner = .daemon; $0.daemonPending = reply["pending"] as? String }
            // A start refused before there was an attempt has no id. A login saved by another
            // attempt cannot contradict that refusal.
            let refusedStart = daemonNamesAttempts && state == "failed" && reply["pending"] == nil
            return signInEnded(reply, attempt: attempt, refusedStart: refusedStart)
        }
        let expires = (reply["expires_at"] as? NSNumber)?.intValue
        if state == "finishing" {
            let record = DaemonSignInRecord(pending: reply["pending"] as? String, expiresAt: expires)
            updateSignIn(attempt) { s in
                s.phase = "finishing"; s.owner = .daemon; s.expiresAt = expires; s.daemonPending = reply["pending"] as? String; s.daemonRecord = record
            }
            DaemonSignInFile.write(record, daemonSignInFile)
            return pollDaemonSignIn(attempt)
        }
        guard state == "waiting", let text = reply["url"] as? String, let url = URL(string: text),
              SignIn.acceptsAddress(url, immediate: immediate && signIn.start.account != nil) else {
            return updateSignIn(attempt) { $0.phase = "ended"; $0.message = $0.safeMessage(reply["message"] as? String) }
        }
        if signIn.start.account != nil && !currentAccountChoice(signIn.start) {
            accountChanged()
            return cancelUnshown(pending: reply["pending"] as? String, record: nil)
        }
        let record = DaemonSignInRecord(pending: reply["pending"] as? String, expiresAt: expires)
        updateSignIn(attempt) { s in
            s.phase = "waiting"; s.owner = .daemon; s.expiresAt = expires; s.daemonPending = reply["pending"] as? String; s.daemonRecord = record
        }
        // Kept for the next launch, should the app end meanwhile (the attempt is the running Briglia's: losing this note
        // loses only that later notice, never the attempt or what it saves).
        DaemonSignInFile.write(record, daemonSignInFile)
        openSignInAddress(url)
        armLate(attempt)
        pollDaemonSignIn(attempt)
    }

    private func openSignInAddress(_ url: URL) {
        guard SignIn.containsHint(url.absoluteString) else {
            _ = open(.link(url))
            return
        }
        // Never dispatch account hints to a registered URL handler, a stand-in or a lab logger.
        // Deliver the URL directly to Safari via Launch Services, without process arguments.
        #if !DRIVER
        guard live, !Flavor.isLab, !outside.lab, outside.workspace == nil, SignIn.acceptsAddress(url) else { return }
        reached.insert("workspace")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.addsToRecentItems = false
        configuration.allowsRunningApplicationSubstitution = false
        configuration.promptsUserIfNeeded = false
        NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/Applications/Safari.app"),
                                configuration: configuration, completionHandler: nil)
        #endif
    }

    /// The daemon's attempt, asked about every two seconds until it ends.
    private func pollDaemonSignIn(_ attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (outside.signInPoll ?? 2)) { [weak self] in
            guard let self, self.shows(attempt), let s = self.settings.providers.sheet?.signIn, s.owner == .daemon,
                  ["waiting", "finishing", "cancelling"].contains(s.phase ?? "") else { return }
            let named = self.daemonNamesAttempts
            self.apply(SignIn.statusRequest, operation: "subscription", limit: 20) { [weak self] reply in
                guard let self, self.followsAttempt(reply, attempt: attempt, named: named) else { return }
                self.daemonStatus(reply, attempt: attempt)
            }
        }
    }

    /// Evidence of a different attempt counts even after a faster answer ended the sheet. Other late replies
    /// change nothing. Use the capability at the time of the request, even if the owner changed meanwhile.
    private func followsAttempt(_ reply: [String: Any]?, attempt: Int, named: Bool) -> Bool {
        guard shows(attempt), let s = settings.providers.sheet?.signIn else { return false }
        let other = namesAnotherAttempt(reply, pending: s.daemonPending, named: named)
        if other || (named && s.phase != "ended" && Self.unconfirmed(reply, pending: s.daemonPending)) {
            endedUnseen(attempt)
            return false
        }
        return s.phase != "ended"
    }

    /// Even older owners sometimes name the attempt, including beside a paste's final pair.
    private func namesAnotherAttempt(_ reply: [String: Any]?, pending: String?, named: Bool) -> Bool {
        if named, (reply?["error"] as? [String: Any])?["code"] as? String == "other_attempt" { return true }
        guard let ours = pending, reply?["owner"] as? String == "daemon",
              let theirs = reply?["pending"] as? String else { return false }
        return theirs != ours
    }

    /// The sheet's attempt ended unseen: said as not known at once, whatever its phase; nothing more of the other attempt.
    /// A verdict already shown (a faster reply's, which named no attempt) is withdrawn to not known, and nothing restores
    /// it (round 4, note).
    private func endedUnseen(_ attempt: Int) {
        guard shows(attempt) else { return }
        guard settings.providers.sheet?.signIn.phase != "ended" else {
            let unknown = SignIn.notKnown()
            updateSignIn(attempt) { s in
                s.state = unknown["state"] as? String; s.outcome = unknown["outcome"] as? String; s.message = nil; s.withdrawn = true
            }
            // The optional key's page belongs to a sign-in that succeeded: back to the sign-in's own page (round 5, note).
            if settings.providers.sheet?.page == .voiceImages { settings.providers.sheet?.page = .chatgpt }
            return
        }
        signInEnded(SignIn.notKnown(), attempt: attempt)
    }

    /// What a running Briglia says of the attempt now (a poll, or the look after a cancel).
    private func daemonStatus(_ reply: [String: Any]?, attempt: Int) {
        let state = reply?["owner"] as? String == "daemon" ? reply?["state"] as? String : nil
        // Never asked about long after the attempt's own end, whatever it says meanwhile (round 1, finding 4).
        if !(state.map { SignIn.finalStates.contains($0) } ?? false),
           let expires = settings.providers.sheet?.signIn.expiresAt, epochNow() > expires + 60 {
            return signInEnded(SignIn.notKnown(), attempt: attempt)
        }
        switch state {
        case let final? where SignIn.finalStates.contains(final):
            return signInEnded(reply ?? [:], attempt: attempt)
        case "waiting"?:
            // Still waiting, also after a cancel that never reached it: Cancel can be pressed again.
            updateSignIn(attempt) { s in s.misses = 0; s.phase = "waiting" }
        case "finishing"?, "cancelling"?:
            updateSignIn(attempt) { s in s.misses = 0; if s.phase == "waiting" { s.phase = "finishing" } }
        case "idle"?:
            // Briglia has no attempt (it started again meanwhile): what became of this one is not known.
            return signInEnded(SignIn.notKnown(), attempt: attempt)
        default:
            // No answer, or no Briglia any more: asked again a few times, never long past the attempt's own end.
            var giveUp = false
            let at = epochNow()
            updateSignIn(attempt) { s in
                s.misses += 1
                giveUp = s.misses >= 3 || (s.expiresAt.map { at > $0 + 60 } ?? false)
            }
            if giveUp { return signInEnded(SignIn.notKnown(), attempt: attempt) }
        }
        pollDaemonSignIn(attempt)
    }

    /// After 20 s the browser has probably not brought the user back: the paste field (daemon) or [Start again] (child).
    private func armLate(_ attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (outside.signInLate ?? 20)) { [weak self] in
            guard let self, self.shows(attempt), self.settings.providers.sheet?.signIn.phase == "waiting" else { return }
            self.updateSignIn(attempt) { $0.late = true }
        }
    }

    private func sendPaste() {
        let named = daemonNamesAttempts
        guard let s = settings.providers.sheet?.signIn, let body = s.pasteRequest(named: named) else { return }
        let attempt = s.attempt
        updateSignIn(attempt) { $0.paste = ""; $0.phase = "finishing" }
        apply(body, operation: "subscription", limit: 60) { [weak self] reply in
            guard let self, self.followsAttempt(reply, attempt: attempt, named: named) else { return }
            let phase = self.settings.providers.sheet?.signIn.phase
            guard named || phase == "finishing" else { return }
            if reply?["owner"] as? String == "daemon", let state = reply?["state"] as? String, SignIn.finalStates.contains(state) {
                return self.signInEnded(reply ?? [:], attempt: attempt)
            }
            guard phase == "finishing" else { return }
            self.updateSignIn(attempt) { $0.phase = "waiting" }
            self.pollDaemonSignIn(attempt)
        }
    }

    // MARK: The app's own child owns the attempt (no Briglia runs)

    private func startChild(_ attempt: Int) {
        guard let choice = settings.providers.sheet?.signIn.start, currentAccountChoice(choice) else { return accountChanged() }
        let named = cliNamesAttempts
        let authorize: @MainActor (URL, Int, String?) -> Void = { [weak self] url, expires, pending in
            self?.childAuthorized(url, expires: expires, pending: pending, attempt: attempt)
        }
        let ended: @MainActor ([String: Any]?) -> Void = { [weak self] object in
            self?.childEnded(object, attempt: attempt, named: named)
        }
        let session: SignInSession?
        if let made = outside.signIn {
            session = made(authorize, ended)
        } else {
            reached.insert("cli")
            guard let executable = snapshot?.adoption?.executable, Finder.pathProblem(executable, home: home) == nil else {
                return updateSignIn(attempt) { $0.phase = "ended" }
            }
            session = SignInChild.start(executable: executable, environment: cliEnvironment(), choice: choice,
                                        authorize: authorize, ended: ended)
        }
        guard let session else { return updateSignIn(attempt) { $0.phase = "ended" } }
        signInSession = session
        signInSessionAttempt = attempt
        signInChildRecord = nil
        updateSignIn(attempt) { $0.awaitingChild = true }
        // The child gives its address within a bound, or it is stopped (round 1, finding 4): no browser was opened, so
        // nothing of it can complete.
        DispatchQueue.main.asyncAfter(deadline: .now() + (outside.signInStartLimit ?? 45)) { [weak self] in
            guard let self, self.signInSessionAttempt == attempt, let session = self.signInSession,
                  self.shows(attempt), self.settings.providers.sheet?.signIn.phase == "starting" else { return }
            session.cancel()
            self.updateSignIn(attempt) { s in s.phase = "ended"; s.message = nil; s.awaitingChild = false }
        }
    }

    /// The child's address. It is recorded first (identity, unique id, image, until when), and the browser opens only once
    /// that record is written: without it, a reopen could not recognize the child (round 1, note). Otherwise the child is
    /// stopped while the app is still its parent.
    private func childAuthorized(_ url: URL, expires: Int, pending: String?, attempt: Int) {
        guard signInSessionAttempt == attempt, let session = signInSession else { return }
        guard shows(attempt), settings.providers.sheet?.signIn.phase == "starting" else {
            // Nobody waits for this attempt any more: its child ends now.
            return session.cancel()
        }
        guard let choice = settings.providers.sheet?.signIn.start, currentAccountChoice(choice),
              SignIn.acceptsAddress(url, immediate: choice.account != nil) else { return stopUnrecorded(session, attempt) }
        guard let seen = session.capture(), seen.seen.boot != Proc.unknownBoot else { return stopUnrecorded(session, attempt) }
        let record = SignInChildRecord(identity: seen.identity, unique: seen.seen.unique, imageVersion: seen.seen.imageVersion, expiresAt: expires)
        guard SignInChildFile.write(record, signInRecordFile), SignInChildFile.read(signInRecordFile) == record else {
            return stopUnrecorded(session, attempt)
        }
        signInChildRecord = record
        updateSignIn(attempt) { s in s.phase = "waiting"; s.owner = .child; s.expiresAt = expires; s.childPending = pending }
        openSignInAddress(url)
        armLate(attempt)
    }

    private func stopUnrecorded(_ session: SignInSession, _ attempt: Int) {
        updateSignIn(attempt) { s in
            s.phase = "ended"; s.state = "unknown"; s.outcome = "not_recorded"
            s.awaitingChild = false
            s.stoppingUnrecordedChild = true
        }
        session.cancel()
    }

    /// The child has ended, with its final object (or none). Its session goes, and its record, only if that record is
    /// still its own.
    private func childEnded(_ object: [String: Any]?, attempt: Int, named: Bool) {
        if signInSessionAttempt == attempt {
            if let mine = signInChildRecord, SignInChildFile.read(signInRecordFile) == mine { SignInChildFile.remove(signInRecordFile) }
            signInSession = nil
            signInSessionAttempt = 0
            signInChildRecord = nil
            if settings.providers.sheet?.signIn.stoppingUnrecordedChild == true {
                updateSignIn(attempt) { $0.stoppingUnrecordedChild = false }
            }
        }
        // A running Briglia took the request meanwhile (it started between the app's two requests): the child only
        // forwarded it, and that attempt is the running Briglia's (round 1, note).
        if object?["owner"] as? String == "daemon", shows(attempt), settings.providers.sheet?.signIn.phase == "starting" {
            updateSignIn(attempt) { $0.awaitingChild = false }
            return daemonStarted(object ?? [:], attempt: attempt)
        }
        // Still starting (it never gave an address): its answer is read as a start's. None at all, or a forwarded start
        // whose answer was lost: a running Briglia may have the attempt, and is asked, as for the app's own lost start
        // (round 2, note 2).
        if shows(attempt), settings.providers.sheet?.signIn.phase == "starting" {
            let error = object?["error"] as? [String: Any]
            let code = error?["code"] as? String
            if object == nil || code == "uncertain" {
                updateSignIn(attempt) { $0.awaitingChild = false }
                return reconcileLostStart(attempt)
            }
            if code == "owner_protocol_unsupported" {
                updateSignIn(attempt) { s in s.phase = nil; s.awaitingChild = false }
                settings.providers.sheet?.status = "restart_needed"
                return
            }
            if let error {
                return updateSignIn(attempt) { s in s.phase = "ended"; s.message = s.safeMessage(error["message"] as? String); s.awaitingChild = false }
            }
            // A final answer of its own: said below, as any ending.
        }
        guard shows(attempt), let s = settings.providers.sheet?.signIn, s.awaitingChild else {
            // Nobody shows this attempt any more. A start the child forwarded to a running Briglia, named by its answer,
            // is cancelled, as the app's own start is (round 3, note); then what it may have saved is read, and judged
            // from the list read after it.
            if object?["owner"] as? String == "daemon", ["waiting", "finishing"].contains(object?["state"] as? String ?? "") {
                return cancelUnshown(pending: object?["pending"] as? String, record: nil)
            }
            judgeEarlierEnding(sayEnded: false)
            return
        }
        if named, s.owner == .child, s.childPending == nil || object?["pending"] as? String != s.childPending {
            return signInEnded(SignIn.notKnown(), attempt: attempt)
        }
        let final = object ?? SignIn.notKnown()
        // [Start again]: the new attempt begins once this one is known cancelled; any other ending is said instead.
        if s.restarting, final["state"] as? String == "cancelled", final["outcome"] as? String == "cancelled" {
            // Known cancelled: the page is its plain self again, closable, whatever follows (round 2, finding 1). The new
            // attempt begins now, or once the list is fresh again (on this sheet only: it keeps the attempt's number).
            settings.providers.sheet?.signIn = s.awaitingRestart()
            signInRestartWanted = attempt
            resumeSignInRestart()
            return
        }
        signInEnded(final, attempt: attempt)
    }

    /// The child is told to stop (Cancel, [Start again]). It must end within a bound; otherwise the sheet says that it
    /// could not confirm the stop, can be closed, and keeps the record, so that a later look recognizes the child; the
    /// child's own final answer, should it come, still replaces what is shown (round 1, finding 4).
    private func stopChild(_ attempt: Int, restart: Bool) {
        guard signInSessionAttempt == attempt, let session = signInSession else { return }
        updateSignIn(attempt) { s in s.phase = "cancelling"; s.restarting = restart; s.awaitingChild = true }
        session.cancel()
        DispatchQueue.main.asyncAfter(deadline: .now() + (outside.signInStopLimit ?? 10)) { [weak self] in
            guard let self, self.signInSessionAttempt == attempt, self.shows(attempt),
                  self.settings.providers.sheet?.signIn.phase == "cancelling" else { return }
            self.updateSignIn(attempt) { s in s.phase = "ended"; s.state = "unknown"; s.outcome = "still_running"; s.restarting = false }
        }
    }

    private func startAgain() {
        guard let s = settings.providers.sheet?.signIn, s.owner == .child, s.phase == "waiting" else { return }
        stopChild(s.attempt, restart: true)
    }

    private func resumeSignInRestart() {
        guard let wanted = signInRestartWanted, shows(wanted), !providerChangeBlocked, !settings.providers.readFailed else { return }
        // Once the list is fresh, consume the restart even if its evidence changed.
        // A later matching status must not revive discarded consent.
        signInRestartWanted = nil
        guard let choice = settings.providers.restartChoice(wanted: wanted) else { return accountChanged() }
        startSignIn(choice)
    }

    // MARK: Cancelling and ending

    private func cancelSignIn() {
        guard let s = settings.providers.sheet?.signIn else { return }
        if s.proposal != nil {
            _ = settings.providers.sheet?.signIn.select(.cancelSignIn, current: nil)
            return
        }
        let attempt = s.attempt
        switch s.owner {
        case .daemon?:
            guard s.phase == "waiting" || s.phase == "finishing" else { return }
            updateSignIn(attempt) { $0.phase = "cancelling" }
            // Without a start id the request still needs the old look first. An owner that promises ids
            // cannot give us a verdict for this sheet when we have no id to compare.
            let expectsID = daemonNamesAttempts
            cancelDaemon(pending: s.daemonPending) { [weak self] action, reply in
                guard let self else { return }
                let named = action == .named
                guard self.followsAttempt(reply, attempt: attempt, named: expectsID),
                      named || self.settings.providers.sheet?.signIn.phase == "cancelling" else { return }
                if action == .notSent { return self.daemonStatus(reply, attempt: attempt) }
                if reply?["owner"] as? String == "daemon", let state = reply?["state"] as? String, SignIn.finalStates.contains(state) {
                    return self.signInEnded(reply ?? [:], attempt: attempt)
                }
                // "idle" (the attempt had already ended: perhaps signed in), still finishing, or no answer: what became of
                // it is asked, never assumed (round 1, finding 1).
                self.apply(SignIn.statusRequest, operation: "subscription", limit: 20) { [weak self] status in
                    guard let self, self.followsAttempt(status, attempt: attempt, named: expectsID),
                          named || self.settings.providers.sheet?.signIn.phase == "cancelling" else { return }
                    self.daemonStatus(status, attempt: attempt)
                }
            }
        case .child?:
            guard s.phase == "waiting" else { return }
            stopChild(attempt, restart: false)
        case nil:
            if s.phase == nil || s.phase == "ended" { settings.providers.sheet?.signIn = SignIn() }
        }
    }

    /// The sheet goes away during an attempt (closed, or its window closed): the attempt is cancelled by its owner (plan
    /// §21.5.2: "Cancel, or closing the sheet"). Nobody is shown the result here: the list is read again after it, and a
    /// sign-in that did complete meanwhile is said in the pane.
    func abandonSignIn() {
        guard let s = settings.providers.sheet?.signIn, s.attempt != 0 else { return }
        if signInRestartWanted == s.attempt { signInRestartWanted = nil }
        if s.owner == .daemon, ["waiting", "finishing", "cancelling"].contains(s.phase ?? "") {
            cancelUnshown(pending: s.daemonPending, record: s.daemonRecord)
        } else if signInSessionAttempt == s.attempt, let session = signInSession, s.phase != "ended" || s.awaitingChild {
            session.cancel()
        }
    }

    /// What became of a request to cancel a running Briglia's attempt.
    private enum DaemonCancel { case named, unnamed, notSent }

    /// Ask the owner to compare and cancel in one step when both sides understand the id. An unnamed cancel
    /// still needs the look first. `notSent` carries the status that stopped it.
    private func cancelDaemon(pending: String?, then: @escaping (DaemonCancel, [String: Any]?) -> Void) {
        if let request = namedCancel(pending) {
            return apply(request, operation: "subscription", limit: 20) { reply in then(.named, reply) }
        }
        apply(SignIn.statusRequest, operation: "subscription", limit: 20) { [weak self] status in
            guard let self else { return }
            let state = status?["owner"] as? String == "daemon" ? status?["state"] as? String : nil
            let theirs = status?["pending"] as? String
            guard let state, ["waiting", "finishing", "cancelling"].contains(state), pending == nil || theirs == nil || theirs == pending else {
                return then(.notSent, status)
            }
            self.apply(["action": "siwc_cancel"], operation: "subscription", limit: 20) { reply in then(.unnamed, reply) }
        }
    }

    /// A running Briglia's attempt nobody is shown any more is cancelled (only while it is that attempt); a confirmed
    /// cancel forgets its record; what it may have saved is judged from the list read after it.
    private func cancelUnshown(pending: String?, record: DaemonSignInRecord?) {
        if let record, namedCancel(pending) != nil { earlierDaemonNamed = record }
        cancelDaemon(pending: pending) { [weak self] action, reply in
            guard let self else { return }
            if action == .named, let record, Self.unconfirmed(reply, pending: pending) {
                self.unconfirmedEarlier(record, reply: reply)
                return self.loadProviders()
            }
            if action != .notSent, reply?["owner"] as? String == "daemon", let state = reply?["state"] as? String,
               SignIn.finalStates.contains(state), let record, DaemonSignInFile.read(self.daemonSignInFile) == record {
                DaemonSignInFile.remove(self.daemonSignInFile)
            }
            self.judgeEarlierEnding(sayEnded: false)
        }
    }

    /// As the app quits: a running Briglia's attempt shown on the sheet is cancelled, only while it is that attempt, with
    /// the answers awaited (bounded).
    func quitSignIn() {
        guard let s = settings.providers.sheet?.signIn, s.owner == .daemon, ["waiting", "finishing", "cancelling"].contains(s.phase ?? "") else { return }
        let named = namedCancel(s.daemonPending)
        if named == nil {
            let status = applyNow(SignIn.statusRequest, operation: "subscription", limit: 2)
            let state = status?["owner"] as? String == "daemon" ? status?["state"] as? String : nil
            let theirs = status?["pending"] as? String
            guard let state, ["waiting", "finishing", "cancelling"].contains(state), s.daemonPending == nil || theirs == nil || theirs == s.daemonPending else { return }
        }
        let reply = applyNow(named ?? ["action": "siwc_cancel"], operation: "subscription", limit: 3)
        if named != nil, Self.unconfirmed(reply, pending: s.daemonPending) { return }
        if reply?["owner"] as? String == "daemon", reply?["state"] as? String == "cancelled", let mine = s.daemonRecord,
           DaemonSignInFile.read(daemonSignInFile) == mine {
            DaemonSignInFile.remove(daemonSignInFile)
        }
    }

    /// An ending nobody was shown (an attempt left, or recovered after a reopen): what is true now is said only from a read
    /// of the providers that begins after it, never from the CLI's historical answer (round 2, finding 3). `sayEnded`: when
    /// ChatGPT is not signed in then, say neutrally that it ended.
    private func judgeEarlierEnding(sayEnded: Bool) {
        earlierEnding = (seq: providerReadSeq, sayEnded: sayEnded)
        providerChanges += 1
        settings.providers.stale = true
        loadProviders()
    }

    private func signInEnded(_ reply: [String: Any], attempt: Int, refusedStart: Bool = false) {
        guard shows(attempt) else { return }
        let state = reply["state"] as? String, outcome = reply["outcome"] as? String
        let message = settings.providers.sheet?.signIn.safeMessage(reply["message"] as? String)
        let daemon = settings.providers.sheet?.signIn.owner == .daemon
        // Only this attempt's own record goes (round 3, note): a start refused while an earlier attempt still runs leaves
        // that attempt's record.
        if daemon, let mine = settings.providers.sheet?.signIn.daemonRecord, DaemonSignInFile.read(daemonSignInFile) == mine {
            DaemonSignInFile.remove(daemonSignInFile)
        }
        // A running Briglia's final answer may name no attempt. A verdict against this one that the list read after it could
        // contradict (no ChatGPT login when it began) stays neutral, and closable, until that read supports it; on a read
        // that fails it stays neutral (round 3, finding 1).
        let negative = SignIn.sentence(state: state, outcome: outcome, l: L(.en))?.success != true
        let checkFirst = daemon && !refusedStart && negative && settings.providers.sheet?.signIn.signedInBefore == false
        let unknown = SignIn.notKnown()
        updateSignIn(attempt) { s in
            s.phase = "ended"
            if checkFirst {
                s.state = unknown["state"] as? String; s.outcome = unknown["outcome"] as? String; s.message = nil
            } else {
                s.state = state; s.outcome = outcome; s.message = message
            }
            s.paste = ""; s.late = false; s.restarting = false; s.awaitingChild = false
        }
        // Whatever it ended as, the providers may have changed: no change is offered before a fresh list.
        providerChanges += 1
        settings.providers.stale = true
        loadProviders { [weak self] fresh in
            // The neutral verdict above is replaced by the CLI's own only when a successful read, begun after the end, does
            // not contradict it (no ChatGPT login now either); otherwise it stays as it is (round 2, finding 2; round 3,
            // finding 1).
            if checkFirst {
                guard let self, fresh, self.shows(attempt), self.settings.providers.sheet?.signIn.phase == "ended",
                      self.settings.providers.sheet?.signIn.withdrawn != true, !self.chatgptSignedIn else { return }
                self.updateSignIn(attempt) { s in s.state = state; s.outcome = outcome; s.message = message }
                return
            }
            // §21.5.2a: the optional OpenRouter key, only after a sign-in that switched (or will), only from a fresh list,
            // only when this CLI routes voice and images through an OpenRouter key and none is saved (round 1, note).
            guard let self, fresh, self.shows(attempt), self.settings.providers.sheet?.signIn.withdrawn != true,
                  state == "done", ["signed_in", "pending"].contains(outcome ?? ""),
                  let status = self.settings.providers.status, status.mediaSupported, !status.mediaOptional,
                  !status.rows.contains(where: { $0.id == "openrouter" }) else { return }
            self.settings.providers.sheet?.page = .voiceImages
        }
    }

    // MARK: After a reopen (N10)

    /// After each read of the providers (`fresh`: it succeeded; `seq`: its number): a sign-in child left by an earlier
    /// run of the app, and a running Briglia's attempt that run showed.
    func lookAtEarlierSignIn(fresh: Bool, seq: Int) {
        lookAtEarlierChild(fresh: fresh, seq: seq)
        lookAtEarlierDaemonAttempt()
        // A failed write or read-back can still leave a record that blocks another attempt.
        if inProviderSetup, signInSession == nil, let sheet = settings.providers.sheet, sheet.signIn.phase == "ended",
           sheet.signIn.outcome == "not_recorded" || sheet.status == "earlier_sign_in" {
            settings.providers.sheet?.status = earlierChildMayRun() ? "earlier_sign_in" : nil
        }
        guard fresh else { return }
        if settings.providers.sheet?.status == "account_changed" { settings.providers.sheet?.status = nil }
        let signedIn = chatgptSignedIn
        // An ending nobody was shown: said from this read, begun after it (round 2, finding 3).
        if let pending = earlierEnding, seq > pending.seq {
            earlierEnding = nil
            if signedIn { settings.providers.earlierSignInNote = "signed_in" } else if pending.sayEnded { settings.providers.earlierSignInNote = "ended" }
        }
        // "You are signed in" holds only while the list says so (a sign-out later ends it).
        if settings.providers.earlierSignInNote == "signed_in", !signedIn { settings.providers.earlierSignInNote = nil }
        // A Start again that waited for a fresh list, on the same sheet (round 2, finding 1).
        resumeSignInRestart()
    }

    /// The list shown has the official ChatGPT login (the one a sign-in here makes).
    var chatgptSignedIn: Bool {
        settings.providers.status?.rows.contains { if case .chatgpt(true) = $0.kind { return true }; return false } == true
    }

    /// A child an earlier run of the app recorded may still run: it runs, or it cannot be told while its attempt may still
    /// last. One seen gone (its outcome then judged from the list) or long past its end holds nothing back.
    private func earlierChildMayRun() -> Bool {
        let record: SignInChildRecord
        switch SignInChildFile.look(signInRecordFile) {
        case .absent: return false
        case .notKnown: return true                         // it cannot be read: it may be a child that runs (round 3, note)
        case .value(let found): record = found
        }
        switch childState(record) {
        case .alive: return true
        case .cannotTell: return epochNow() <= record.expiresAt + 60
        case .gone: return false
        }
    }

    private func childState(_ record: SignInChildRecord) -> ProcessState {
        // Recorded without a readable boot: whether it is still that process cannot be told (round 2, finding 4).
        if record.identity.boot == Proc.unknownBoot { return .cannotTell }
        if let made = outside.childState { return made(record.identity) }
        return Proc.state(of: record.identity)
    }

    private func observe(_ pid: Int32) -> ObservedChild? {
        if let made = outside.observeChild { return made(pid) }
        return ObservedChild.of(pid)
    }

    /// The child is judged only from what is known (round 1, finding 2): one that runs is shown (until its deadline, then
    /// as ending: it may still be saving), one whose state cannot be told keeps its record and is looked at again, and one
    /// that has ended is judged from a read of the providers that began after it was seen gone, and succeeded. Only then
    /// is its record removed. ChatGPT in that list: "You are signed in"; not in it: a neutral word, since a login saved
    /// without switching need not show as a configured provider.
    private func lookAtEarlierChild(fresh: Bool, seq: Int) {
        guard signInSession == nil, let record = SignInChildFile.read(signInRecordFile) else {
            if settings.providers.earlierSignInOwner == .child { settings.providers.earlierSignIn = nil }
            return
        }
        switch childState(record) {
        case .alive:
            earlierChildGoneSeq = nil
            settings.providers.earlierSignIn = record.expiresAt
            settings.providers.earlierSignInOwner = .child
            settings.providers.earlierSignInEnding = record.expiresAt <= epochNow()
            settings.providers.earlierSignInCancellable = record.matches(observe(record.identity.pid))
        case .cannotTell:
            earlierChildGoneSeq = nil
            settings.providers.earlierSignIn = nil
        case .gone:
            settings.providers.earlierSignIn = nil
            if let goneAt = earlierChildGoneSeq, fresh, seq > goneAt {
                SignInChildFile.remove(signInRecordFile)
                earlierChildGoneSeq = nil
                settings.providers.earlierSignInNote = chatgptSignedIn ? "signed_in" : "ended"
            } else if earlierChildGoneSeq == nil {
                // Seen gone now: one more read, begun after this, says what it left.
                earlierChildGoneSeq = providerReadSeq
                loadProviders()
            }
        }
    }

    /// Ask once by name. That cancels a live attempt or returns its own final answer. Subsequent looks and
    /// older owners use status, with Cancel available while a sign-in still waits.
    private func lookAtEarlierDaemonAttempt(cancelAgain: Bool = false) {
        // The sheet's own attempt is not an earlier one.
        if let s = settings.providers.sheet?.signIn, s.owner == .daemon, s.phase != "ended", s.phase != nil { return }
        // A record whose ending was already judged in this launch is not asked about again, also when it could not be
        // removed (round 3, note): one judgement, never a series of reads.
        guard !earlierDaemonAsking, let marker = DaemonSignInFile.read(daemonSignInFile), marker != earlierDaemonSettled else {
            if settings.providers.earlierSignInOwner == .daemon, DaemonSignInFile.read(daemonSignInFile) == nil { settings.providers.earlierSignIn = nil }
            return
        }
        earlierDaemonAsking = true
        let cancel = cancelAgain || marker != earlierDaemonNamed ? namedCancel(marker.pending) : nil
        if cancel != nil { earlierDaemonNamed = marker }
        let named = marker == earlierDaemonNamed
        apply(cancel ?? SignIn.statusRequest, operation: "subscription", limit: 20) { [weak self] reply in
            guard let self else { return }
            self.earlierDaemonAsking = false
            if let s = self.settings.providers.sheet?.signIn, s.owner == .daemon, s.phase != "ended", s.phase != nil { return }
            guard DaemonSignInFile.read(self.daemonSignInFile) == marker else { return }
            if named, Self.unconfirmed(reply, pending: marker.pending) {
                return self.unconfirmedEarlier(marker, reply: reply)
            }
            let state = reply?["owner"] as? String == "daemon" ? reply?["state"] as? String : nil
            let code = (reply?["error"] as? [String: Any])?["code"] as? String
            let samePending = marker.pending == nil || reply?["pending"] == nil || reply?["pending"] as? String == marker.pending
            let live = ["waiting", "finishing", "cancelling"].contains(state ?? "")
            let until = (reply?["expires_at"] as? NSNumber)?.intValue ?? marker.expiresAt
            switch state {
            case _? where live && samePending && (until.map { self.epochNow() <= $0 + 60 } ?? true):
                self.settings.providers.earlierSignIn = until ?? self.epochNow()
                self.settings.providers.earlierSignInOwner = .daemon
                self.settings.providers.earlierSignInEnding = state != "waiting" || (until.map { $0 <= self.epochNow() } ?? false)
                self.settings.providers.earlierSignInCancellable = state == "waiting"
                // Looked at again until it ends (one chain of looks at a time).
                if !self.earlierDaemonPollArmed {
                    self.earlierDaemonPollArmed = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + (self.outside.earlierPoll ?? 5)) { [weak self] in
                        self?.earlierDaemonPollArmed = false
                        self?.lookAtEarlierDaemonAttempt()
                    }
                }
            case let final? where SignIn.finalStates.contains(final):
                // Its final answer may be a past one, perhaps another attempt's (the CLI keeps the last): what is true now
                // is read, and said from that read alone (round 2, finding 3). Once per launch for this record, also when
                // the record cannot be removed (round 3, note).
                self.earlierDaemonSettled = marker
                self.forgetEarlierDaemonAttempt()
                self.judgeEarlierEnding(sayEnded: true)
            case _? where state == "idle" || live:
                // Briglia has no attempt (it started again), only another one, or one long past its end: this one ended,
                // its outcome not known.
                self.forgetEarlierDaemonAttempt()
                self.settings.providers.earlierSignInNote = "ended"
            default:
                if cancel != nil, reply == nil || code == "uncertain" {
                    return self.lookAtEarlierDaemonAttempt()
                }
                if code == "no_owner" {
                    // No Briglia runs: its attempt ended with it.
                    self.forgetEarlierDaemonAttempt()
                    self.settings.providers.earlierSignInNote = "ended"
                }
                // No answer at all: the record stays, and the next look asks again.
            }
        }
    }

    /// An answer about another attempt says nothing about this one, even if a login is visible now.
    private func unconfirmedEarlier(_ marker: DaemonSignInRecord, reply: [String: Any]?) {
        guard DaemonSignInFile.read(daemonSignInFile) == marker else { return }
        earlierDaemonSettled = marker
        let code = (reply?["error"] as? [String: Any])?["code"] as? String
        if code != "other_attempt", reply?["error"] != nil || reply?["state"] == nil {
            if settings.providers.earlierSignInOwner == .daemon { settings.providers.earlierSignIn = nil }
            settings.providers.earlierSignInNote = "not_confirmed"
        } else {
            forgetEarlierDaemonAttempt()
            settings.providers.earlierSignInNote = "ended"
        }
    }

    private func forgetEarlierDaemonAttempt() {
        DaemonSignInFile.remove(daemonSignInFile)
        if settings.providers.earlierSignInOwner == .daemon { settings.providers.earlierSignIn = nil }
    }

    /// Cancels an earlier attempt: a running Briglia's by name when possible; the app's own earlier child only when it is
    /// exactly the recorded image, through its audit token (never its PID alone), else nothing is sent and it ends by
    /// itself.
    private func cancelEarlierSignIn() {
        if settings.providers.earlierSignInOwner == .daemon {
            settings.providers.earlierSignInCancellable = false
            guard let marker = DaemonSignInFile.read(daemonSignInFile) else { return loadProviders() }
            if namedCancel(marker.pending) != nil { return lookAtEarlierDaemonAttempt(cancelAgain: true) }
            cancelDaemon(pending: marker.pending) { [weak self] action, reply in
                guard let self else { return }
                if action != .notSent, reply?["owner"] as? String == "daemon", let state = reply?["state"] as? String,
                   SignIn.finalStates.contains(state), DaemonSignInFile.read(self.daemonSignInFile) == marker {
                    self.forgetEarlierDaemonAttempt()
                }
                self.judgeEarlierEnding(sayEnded: false)
            }
            return
        }
        guard let record = SignInChildFile.read(signInRecordFile) else { return loadProviders() }
        guard record.matches(observe(record.identity.pid)) else { settings.providers.earlierSignInCancellable = false; return }
        if let made = outside.signalChild {
            made(record)
        } else if let image = Proc.image(of: record.identity.pid), image.version == record.imageVersion,
                  Proc.unique(of: record.identity.pid)?.id == record.unique, case .alive = Proc.state(of: record.identity) {
            // Only to that image, through its audit token: never by its number alone.
            _ = Proc.signal(image, SIGTERM)
        }
        settings.providers.earlierSignInCancellable = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.loadProviders() }
    }
}
