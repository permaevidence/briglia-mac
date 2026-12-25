import Foundation

extension AppModel {
    var inProviderSetup: Bool {
        if case .provider = setup { return true }
        return false
    }

    func setupOwnsRequest(_ request: ProviderRequest) -> Bool {
        if let fromSetup = request.fromSetup {
            return fromSetup && (inProviderSetup || onboarding.providerSetupPending == true)
        }
        // Before origin was recorded, setup could only add a key or server or activate OpenRouter.
        return inProviderSetup && (request.what == "openrouter" || request.what == "server"
            || (request.what == "use" && request.row == "openrouter"))
    }

    // One provider editor, journal and sign-in owner. While setup hosts the editor, a
    // Settings window must neither show its fields nor dismiss it on close.
    public var settingsForWindow: SettingsState {
        var state = settings
        if inProviderSetup {
            state.providers.sheet = nil
            state.providers.stale = true
        }
        return state
    }

    func beginProviderSetup(choosing: Bool = false, reload: Bool = true) {
        providerDecision = nil
        providerSetupDeferred = false
        if choosing {
            if providerStepsUsed == .skipped { providerStepsUsed = .chooser }
            showProviderChoice()
        } else {
            providerStepsUsed = .keyAndChooser
            showProviderKey()
        }
        if reload { loadProviders() }
    }

    func showProviderKey() {
        setup = .provider(.key)
        settings.providers.sheet = ProviderSheet(page: .openrouter, first: true)
    }

    func showProviderChoice() {
        // A saved login sends the user to full settings, where the main provider can change.
        let returningFromSavedLogin = settings.providers.sheet?.signIn.outcome == "saved"
        settings.providers.sheet = ProviderSheet(first: true)
        setup = .provider(.choose)
        if returningFromSavedLogin { loadProviders() }
    }

    func closeSetupProviderWindow() {
        guard let sheet = settings.providers.sheet else { return }
        if sheet.signIn.attempt != 0 || sheet.signIn.proposal != nil {
            abandonSignIn()
            showProviderChoice()
        } else {
            // As in Settings, wait for a probe or save already in flight. Its input
            // was captured at submission and need not stay in the field.
            settings.providers.sheet?.key = ""
        }
    }

    private func backFromProvider(_ step: SetupScreen.ProviderStep, sheet: ProviderSheet) {
        guard sheet.canGoBackInSetup else { return }
        providerDecision = nil
        switch step {
        case .choose where providerStepsUsed == .keyAndChooser:
            beginProviderSetup()
        case .key, .choose:
            settings.providers.sheet = nil
            setup = permissionsScreen()
        case .skipWarning:
            setup = .provider(.key)
        case .details:
            if sheet.signIn.attempt != 0 { abandonSignIn() }
            if sheet.afterChatGPT {
                settings.providers.sheet = ProviderSheet(page: .voiceImages)
            } else {
                showProviderChoice()
            }
        }
    }

    private func chooseSetupProvider(_ page: ProviderSheet.Page) {
        guard !providerChangeBlocked, let status = settings.providers.status else { return }
        switch page {
        case .openrouter:
            if let row = status.openRouter {
                // Normally the first-provider save already activated this profile.
                if row.inUse { return afterProviderSetup() }
                guard row.model != nil, row.textOnly != nil else {
                    settings.providers.sheet?.status = "full_settings"
                    return
                }
                settings.providers.sheet?.status = "saving"
                return useProvider(row.id) { [weak self] outcome, id in
                    self?.sheetOutcome(outcome, id: id)
                }
            }
            guard status.canAddOpenRouter else { return }
        case .server:
            if status.activeServer != nil { return afterProviderSetup() }
            guard status.canAddServer else { return }
        case .chatgpt:
            if status.chatGPTInUse { return afterProviderSetup() }
        default: return
        }
        // A server chosen here is the main provider even with a media key saved.
        settings.providers.sheet = ProviderSheet(page: page, first: true)
        setup = .provider(.details)
    }

    /// Handle setup navigation here. Only events belonging to the displayed form
    /// fall through to the ordinary B3a/B3b editor.
    func handleSetupProvider(_ event: ProviderEvent, step: SetupScreen.ProviderStep) -> Bool {
        guard let sheet = settings.providers.sheet else { return true }
        if event == .back { backFromProvider(step, sheet: sheet); return true }
        if step == .skipWarning { return true }
        if sheet.pendingRequest != nil { return event != .checkSaved || sheet.busy }
        if event == .refresh {
            if let id = sheet.savedFor, sheet.canRetryReadBack {
                settings.providers.sheet?.readBack = nil
                showSaved(id)
            } else { loadProviders() }
            return true
        }
        if event == .close {
            guard !sheet.busy, !sheet.needsSetupReadBack else { return true }
            if sheet.ended { beginProviderSetup(choosing: step != .key) }
            else if step == .key {
                if settings.providers.status?.openRouter != nil, !providerChangeBlocked { showProviderChoice() }
            } else if sheet.page == .chatgpt, sheet.signIn.phase == "ended" {
                if sheet.signIn.state == "done", ["signed_in", "pending"].contains(sheet.signIn.outcome ?? "") {
                    afterProviderSetup()
                } else { showProviderChoice() }
            } else if sheet.saved, sheet.page == .server || sheet.afterChatGPT {
                afterProviderSetup()
            }
            return true
        }
        guard !sheet.ended, !sheet.saved else { return true }
        if case .choose(let page) = event {
            if step == .choose, !sheet.busy { chooseSetupProvider(page) }
            return true
        }
        if sheet.page == .voiceImages, event == .skipVoiceKey { afterProviderSetup(); return true }
        switch (sheet.page, event) {
        case (.openrouter, .saveOpenRouter):
            return providerChangeBlocked || settings.providers.status?.canAddOpenRouter != true || settings.providers.status?.openRouter != nil
        case (.server, .saveServer), (.server, .lookForModels):
            return providerChangeBlocked || settings.providers.status?.canAddServer != true
        case (.openrouter, .openOpenRouter), (.openrouter, .key),
             (.server, .key), (.server, .model), (.server, .otherModel), (.server, .serverName), (.server, .serverAddress),
             (.server, .quickFill), (.server, .responses), (.chatgpt, .cancelSignIn), (.chatgpt, .startAgain),
             (.chatgpt, .signInLate), (.chatgpt, .signInPaste), (.chatgpt, .sendPaste), (.chatgpt, .openFullSettings),
             (.voiceImages, .addVoiceKey), (_, .restart):
            return false
        case (.chatgpt, .signIn), (.chatgpt, .savedAccount), (.chatgpt, .differentAccount),
             (.chatgpt, .recoverAccount), (.chatgpt, .confirmAccountSwitch):
            return sheet.signIn.phase != nil && sheet.signIn.phase != "ended"
        default: return true
        }
    }
}
