import XCTest
import HostKit
@testable import BrigliaUI

private func savedOpenRouterStatus(active: String = "chatgpt") -> [String: Any] {
    var status = ProvidersTests.status()
    status["providers"] = ["active": active, "profiles": [
        "openrouter": ["configured": true, "model": "chosen", "text_only": false, "effort": "high"]
    ]] as [String: Any]
    return status
}

extension InstallScreenTests {
    private func providerOutside(clean: Bool, configured: Bool? = false, storedAt: Date? = nil, running: Bool = false) -> AppOutside {
        let path = CLIPaths.binFolder(home: FileManager.default.homeDirectoryForCurrentUser).appendingPathComponent(CLIPaths.binaryName).path
        let candidate = foundCLI(path, version: "0.2.80")
        let snapshot = Screenshots.snap(view: running ? "running" : "off", owner: running ? Screenshots.owner() : nil,
                                        own: running, desired: running ? "running" : "stopped") {
            $0.adoption?.executable = path
            if !running {
                $0.stored = Screenshots.stored(provider: configured == true)
                $0.stored?.providerConfigured = configured
                $0.storedAt = storedAt
            }
        }
        return AppOutside(send: { request, reply in
            if request == .findBriglia { return reply(HostReply(code: "ok", candidates: [candidate])) }
            reply(HostReply(code: "ok", snapshot: snapshot))
        }, cli: { _, _, reply in reply(ProvidersTests.status()) },
        findBriglia: { _ in clean ? [] : [candidate] },
        installCLI: { _ in .installed(version: "0.2.80", sequence: 136) },
        cleanCheck: { .clean }, freeBytes: { 120_000_000_000 }, installAdvance: 0.01)
    }

    private func reachPermissions(_ m: AppModel, clean: Bool) async {
        await toConsent(m)
        await acceptConsent(m, clean: clean)
    }

    private func acceptConsent(_ m: AppModel, clean: Bool) async {
        m.setup(.understood(true))
        m.setup(clean ? .install : .next)
        await waitUntil { m.setup.name == "permissions" && m.adoptionCounts }
        XCTAssertEqual(m.setup.name, "permissions")
    }

    /// Same path and empty provider list in both cases, including a CLI left by 0.1.0.
    func testProviderOrderForCleanInstallAndExistingCLI() async {
        for clean in [false, true] {
            var calls: [String] = []
            var outside = providerOutside(clean: clean)
            outside.cli = { _, operation, then in
                calls.append(operation)
                then(ProvidersTests.status())
            }
            let m = AppModel(outside: outside)
            await reachPermissions(m, clean: clean)
            XCTAssertTrue(calls.isEmpty)
            m.setup(.next)
            XCTAssertEqual(m.setup, .provider(.key))
            XCTAssertEqual(m.setupSteps, 7)
            XCTAssertEqual(m.setupStep, 3)
            XCTAssertEqual(m.settings.providers.sheet?.page, .openrouter)
            XCTAssertEqual(calls, ["status"])
            m.setup(.skipOpenRouter)
            XCTAssertEqual(m.setup, .provider(.skipWarning))
            m.setup(.next)
            XCTAssertEqual(m.setup, .provider(.choose))
            XCTAssertEqual(m.setupStep, 4)
            m.setup(.back)
            XCTAssertEqual(m.setup, .provider(.key))
            m.setup(.back)
            XCTAssertEqual(m.setup.name, "permissions")
        }
    }

    func testAdoptionSkipsBothPagesForEachProviderInUse() async {
        for status in [ProvidersTests.status(rows: true, active: "openrouter"),
                       ChatGPTTests.status(chatgpt: true),
                       ProvidersTests.status(servers: [["id": "local", "active": true]])] {
            var outside = providerOutside(clean: false)
            outside.cli = { _, operation, reply in
                XCTAssertEqual(operation, "status")
                reply(status)
            }
            let m = AppModel(outside: outside)
            await reachPermissions(m, clean: false)
            m.setup(.next)
            XCTAssertEqual(m.setup, .email(.init()))
            XCTAssertEqual(m.setupSteps, 5)
            XCTAssertEqual(m.setupStep, 3)
            XCTAssertNil(m.settings.providers.sheet)
            m.setup(.back)
            XCTAssertEqual(m.setup.name, "permissions")
        }
    }

    private func assistantStatus(isNew: Bool?) -> [String: Any] {
        var status = ProvidersTests.status(rows: true, active: "openrouter")
        if let isNew { status["identity"] = ["assistant_name": "Bree", "assistant_new": isNew] as [String: Any] }
        return status
    }

    func testANewInstallationChoosesItsFirstAssistantBeforeEmail() async {
        var saves: [[String: Any]] = []
        var answer: [String: Any]?
        var outside = providerOutside(clean: false)
        let status = assistantStatus(isNew: true)
        outside.cli = { body, operation, reply in
            if operation == "status" { return reply(status) }
            XCTAssertEqual(operation, "apply")
            saves.append(body)
            reply(answer)
        }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        m.setup(.next)
        XCTAssertEqual(m.setup, .assistant(.init(character: .bree, name: "Bree")), "Bree is already chosen")
        XCTAssertEqual(m.setupSteps, 6)
        XCTAssertEqual(m.setupStep, 3)
        m.setup(.assistantCharacter(.ginger))
        XCTAssertEqual(m.setup, .assistant(.init(character: .ginger, name: "Ginger")), "a character fills in its name")
        m.setup(.assistantName("  "))
        m.setup(.assistantSave)
        XCTAssertTrue(saves.isEmpty, "a name that cannot be used is not sent")
        m.setup(.assistantName(" Zenzero "))
        m.setup(.assistantSave)
        XCTAssertEqual(m.setup, .assistant(.init(character: .ginger, name: " Zenzero ", status: "failed")))
        answer = ["ok": true]
        m.setup(.assistantSave)
        XCTAssertEqual(m.setup, .email(.init()))
        XCTAssertEqual(m.setupStep, 4)
        XCTAssertEqual(saves.count, 2)
        XCTAssertEqual(saves.last?["assistant"] as? [String: String], ["name": "Zenzero", "character": "ginger"])
        m.setup(.back)
        XCTAssertEqual(m.setup, .assistant(.init(character: .ginger, name: " Zenzero ")))
        m.setup(.back)
        XCTAssertEqual(m.setup.name, "permissions")
    }

    func testSkippingSavesNothingAndExistingOrOlderInstallationsAreNotAsked() async {
        for isNew in [true, false, nil] as [Bool?] {
            var operations: [String] = []
            var outside = providerOutside(clean: false)
            let status = assistantStatus(isNew: isNew)
            outside.cli = { _, operation, reply in operations.append(operation); reply(status) }
            let m = AppModel(outside: outside)
            await reachPermissions(m, clean: false)
            m.setup(.next)
            if isNew == true {
                XCTAssertEqual(m.setup.name, "assistant")
                m.setup(.assistantSkip)
            }
            XCTAssertEqual(m.setup, .email(.init()))
            XCTAssertEqual(m.setupSteps, isNew == true ? 6 : 5)
            XCTAssertFalse(operations.contains("apply"))
        }
    }

    func testRepairChecksTheProviderEvenForTheAppsOwnInstall() async {
        for configured in [false, true] {
            var outside = providerOutside(clean: true)
            outside.cli = { _, _, reply in reply(configured ? ChatGPTTests.status(chatgpt: true) : ProvidersTests.status()) }
            let m = AppModel(outside: outside)
            unfinishedJournal(m)
            await toConsent(m)
            m.setup(.understood(true))
            m.setup(.install)
            m.setup(.repair)
            await waitUntil { m.setup.name == "permissions" && m.adoptionCounts }
            m.setup(.next)
            XCTAssertEqual(m.setup, configured ? .email(.init()) : .provider(.key))
        }
    }

    func testSavedKeyWithoutAUsableMainProviderOnlyAddsTheChooser() async throws {
        var outside = providerOutside(clean: false, configured: true)
        // The CLI names ChatGPT as active, but there is no configured login.
        var status = savedOpenRouterStatus()
        var changes: [[String: Any]] = []
        outside.cli = { body, operation, reply in
            if operation == "status" { return reply(status) }
            XCTAssertEqual(operation, "apply")
            changes.append(body)
            status = savedOpenRouterStatus(active: "openrouter")
            reply(["ok": true])
        }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        m.setup(.next)
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertEqual(m.setupSteps, 6)
        XCTAssertEqual(m.setupStep, 3)
        XCTAssertEqual(m.settings.providers.sheet?.page, .choose)
        m.setup(.back)
        XCTAssertEqual(m.setup.name, "permissions")
        m.setup(.next)
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertEqual(m.settings.providers.sheet?.key, "")
        m.setup(.provider(.choose(.openrouter)))
        XCTAssertEqual(changes.count, 1)
        let change = try XCTUnwrap(changes.first)
        XCTAssertNotNil(change["request_id"])
        let profile = try XCTUnwrap(change["provider"] as? [String: Any])
        XCTAssertEqual(profile["profile"] as? String, "openrouter")
        XCTAssertEqual(profile["activate"] as? Bool, true)
        XCTAssertEqual(profile["model"] as? String, "chosen")
        XCTAssertEqual(profile["text_only"] as? Bool, false)
        XCTAssertEqual(profile["effort"] as? String, "high")
        XCTAssertNil(profile["api_key"])
        XCTAssertNil(change["api_key"])
        XCTAssertEqual(m.settings.providers.status?.openRouter?.inUse, true)
        XCTAssertEqual(m.setup, .email(.init()))
        XCTAssertEqual(m.setupSteps, 6)
    }

    func testEarlierSignInChildGoneWaitsForItsOwnReadBeforeSkippingProviderSetup() async throws {
        var outside = providerOutside(clean: false, running: true)
        outside.onboardingFile = try onboardingFile()
        outside.childState = { _ in .gone }
        var reads = 0
        var held: (([String: Any]?) -> Void)?
        let active = ChatGPTTests.status(chatgpt: true)
        outside.cli = { _, operation, reply in
            XCTAssertEqual(operation, "status")
            reads += 1
            if reads == 1 { reply(active) } else { held = reply }
        }
        let m = AppModel(outside: outside)
        let child = SignInChildRecord(identity: .init(pid: 4242, startTime: 7, boot: "test-boot"), unique: 99,
                                      imageVersion: 3, expiresAt: Int(Date().timeIntervalSince1970) + 300)
        XCTAssertTrue(SignInChildFile.write(child, m.signInRecordFile))
        await reachPermissions(m, clean: false)
        m.setup(.next)
        XCTAssertEqual(m.snapshot?.owner?.mode, "full")
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(m.setup, .checkingProviders)
        XCTAssertNil(m.settings.providers.sheet)
        XCTAssertEqual(SignInChildFile.read(m.signInRecordFile), child)
        let second = try XCTUnwrap(held)
        second(active)
        XCTAssertNil(SignInChildFile.read(m.signInRecordFile))
        XCTAssertEqual(m.settings.providers.earlierSignInNote, "signed_in")
        XCTAssertEqual(m.setup, .email(.init()))
        XCTAssertNil(m.settings.providers.sheet)
        XCTAssertEqual(m.setupSteps, 5)
        m.setup(.emailSkip)
        XCTAssertEqual(m.setup.name, "done")
        XCTAssertEqual(reads, 2)
    }

    func testFailedChecksCannotRestoreACachedPositiveContradictedByTheCLI() async throws {
        let cached = Date()
        var outside = providerOutside(clean: false, configured: true, storedAt: cached)
        outside.providerCheckInterval = 0.02
        var reads = 0
        outside.cli = { _, operation, reply in
            XCTAssertEqual(operation, "status")
            reads += 1
            reply(reads == 1 ? ProvidersTests.status() : nil)
        }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        m.setup(.next)
        XCTAssertEqual(m.setup, .provider(.key))
        m.setup(.back)
        XCTAssertEqual(m.setup.name, "permissions")
        m.setup(.next)
        await waitUntil { m.setup != .checkingProviders }
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(m.snapshot?.storedAt, cached)
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertTrue(m.settings.providers.canRetrySetupCheck(.key))
        m.setup(.emailSkip)
        m.setup(.finish)
        XCTAssertFalse(m.onboarding.setupCompleted)

        var discovered = try XCTUnwrap(m.snapshot)
        discovered.storedAt = cached.addingTimeInterval(15)
        m.take(discovered)
        m.setup(.tryAgain)
        await waitUntil { m.setup != .checkingProviders }
        XCTAssertEqual(m.setup, .email(.init()))
        XCTAssertEqual(m.setupSteps, 7)
    }

    func testUnknownProviderRetriesBeforeSkippingForAFreshActiveProvider() async {
        var outside = providerOutside(clean: false, configured: nil)
        outside.providerCheckInterval = 0.02
        var reads = 0
        outside.cli = { _, _, reply in
            reads += 1
            reply(reads == 1 ? nil : ChatGPTTests.status(chatgpt: true))
        }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        m.setup(.next)
        XCTAssertEqual(m.setup, .checkingProviders)
        XCTAssertNil(m.setup.primary)
        XCTAssertNil(m.settings.providers.sheet)
        await waitUntil { m.setup != .checkingProviders }
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(m.setup, .email(.init()))
        XCTAssertEqual(m.setupSteps, 5)
    }

    func testFirstSuccessfulStatusBetweenDeadlinesStillDecidesSetup() async throws {
        for saved in [false, true] {
            var outside = providerOutside(clean: false, configured: nil)
            outside.providerCheckInterval = 0.02
            var held: [([String: Any]?) -> Void] = []
            outside.cli = { _, operation, reply in
                XCTAssertEqual(operation, "status")
                held.append(reply)
                // Release the first call only once the retry is in flight.
                if held.count == 2 {
                    held[0](saved ? savedOpenRouterStatus() : ChatGPTTests.status(chatgpt: true))
                }
            }
            let m = AppModel(outside: outside)
            await reachPermissions(m, clean: false)
            m.setup(.next)
            XCTAssertEqual(m.setup, .checkingProviders)
            await waitUntil { m.setup != .checkingProviders }
            XCTAssertEqual(held.count, 2)
            let expected: SetupScreen = saved ? .provider(.choose) : .email(.init())
            XCTAssertEqual(m.setup, expected)
            XCTAssertEqual(m.setupSteps, saved ? 6 : 5)
            XCTAssertFalse(m.providerChangeBlocked)
            let accepted = m.settings.providers
            let retry = try XCTUnwrap(held.last)
            retry(nil)
            XCTAssertEqual(m.settings.providers, accepted)
            XCTAssertEqual(m.setup, expected)
        }
    }

    func testUnknownProviderAfterRetryCannotSkipOrReuseAnOldList() async throws {
        var outside = providerOutside(clean: false, configured: nil)
        outside.providerCheckInterval = 0.02
        var reads = 0
        var status: [String: Any]?
        outside.cli = { _, operation, reply in
            XCTAssertEqual(operation, "status")
            reads += 1
            reply(status)
        }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        m.settings.providers.status = ProviderStatus.parse(ProvidersTests.status(rows: true, active: "openrouter"))
        m.setup(.next)
        XCTAssertEqual(m.setup, .checkingProviders)
        await waitUntil { m.setup != .checkingProviders }
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertEqual(m.setupSteps, 7)
        XCTAssertTrue(m.providerChangeBlocked)
        m.setup(.skipOpenRouter)
        m.setup(.deferProviderSetup)
        m.setup(.provider(.saveOpenRouter))
        XCTAssertEqual(m.setup, .provider(.key))
        let actions = try returnEvents(on: m.setup, providers: m.settings.providers)
        XCTAssertEqual(actions, [.tryAgain])
        m.setup(try XCTUnwrap(actions.first))
        XCTAssertEqual(m.setup, .checkingProviders)
        await waitUntil { m.setup != .checkingProviders }
        XCTAssertEqual(reads, 4)
        XCTAssertTrue(m.settings.providers.canRetrySetupCheck(.key))
        XCTAssertFalse(m.onboarding.setupCompleted)
        status = ChatGPTTests.status(chatgpt: true)
        m.setup(.tryAgain)
        XCTAssertEqual(reads, 5)
        XCTAssertEqual(m.setup, .email(.init()))
        XCTAssertNil(m.settings.providers.sheet)
        XCTAssertEqual(m.setupSteps, 5)
        m.setup(.emailSkip)
        m.setup(.finish)
        XCTAssertTrue(m.onboarding.setupCompleted)
    }

    func testTryAgainAcceptsASlowStatusAfterBothAutomaticDeadlines() async throws {
        var outside = providerOutside(clean: false, configured: nil)
        outside.providerCheckInterval = 0.02
        var held: [([String: Any]?) -> Void] = []
        outside.cli = { _, operation, reply in
            XCTAssertEqual(operation, "status")
            held.append(reply)
        }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        m.setup(.next)
        await waitUntil { m.setup != .checkingProviders }
        XCTAssertTrue(m.settings.providers.canRetrySetupCheck(.key))
        XCTAssertEqual(held.count, 2)
        let expired = held
        held.removeAll()
        m.setup(.tryAgain)
        await waitUntil { held.count == 2 }
        // Even the second command has now had more than its old interval.
        try await Task.sleep(nanoseconds: 60_000_000)
        for reply in expired { reply(savedOpenRouterStatus()) }
        XCTAssertEqual(m.setup, .checkingProviders)
        XCTAssertNil(m.settings.providers.status)
        let slow = try XCTUnwrap(held.first)
        slow(ChatGPTTests.status(chatgpt: true))
        XCTAssertEqual(m.setup, .email(.init()))
        XCTAssertEqual(m.setupSteps, 5)
        XCTAssertEqual(m.settings.providers.status?.chatGPTInUse, true)
        let other = try XCTUnwrap(held.last)
        other(ProvidersTests.status())
        XCTAssertEqual(m.settings.providers.status?.chatGPTInUse, true)
    }

    func testSilentProviderReadsAreBoundedAndLateAnswersCannotNavigate() async throws {
        var outside = providerOutside(clean: false, configured: nil)
        outside.providerCheckInterval = 0.02
        var held: [([String: Any]?) -> Void] = []
        outside.cli = { _, _, reply in held.append(reply) }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        m.setup(.next)
        await waitUntil { m.setup != .checkingProviders }
        XCTAssertEqual(held.count, 2)
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertTrue(m.settings.providers.readFailed)
        let firstAttempt = held
        m.setup(.back)
        XCTAssertEqual(m.setup.name, "permissions")
        m.setup(.next)
        let early = try XCTUnwrap(firstAttempt.first)
        early(ChatGPTTests.status(chatgpt: true))
        XCTAssertEqual(m.setup, .checkingProviders)
        XCTAssertNil(m.settings.providers.status)
        await waitUntil { m.setup != .checkingProviders }
        XCTAssertEqual(held.count, 4)
        let recovery = m.settings.providers
        XCTAssertTrue(recovery.canRetrySetupCheck(.key))
        XCTAssertEqual(try returnEvents(on: m.setup, providers: recovery), [.tryAgain])
        let late = try XCTUnwrap(firstAttempt.last)
        late(ChatGPTTests.status(chatgpt: true))
        XCTAssertEqual(m.settings.providers, recovery)
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertEqual(m.settings.providers.sheet?.canGoBackInSetup, true)
        let actions = try returnEvents(on: m.setup, providers: m.settings.providers)
        XCTAssertEqual(actions, [.tryAgain])
        m.setup(try XCTUnwrap(actions.first))
        XCTAssertEqual(held.count, 5)
        let current = try XCTUnwrap(held.last)
        current(savedOpenRouterStatus())
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertFalse(m.providerChangeBlocked)
    }

    func testSetupAfterStopUsingTheAppChecksTheAdoptedCLI() async throws {
        let file = try onboardingFile(setupCompleted: true)
        var record = try XCTUnwrap(JSONFile.read(Onboarding.self, at: file).value)
        record.warningAccepted = Onboarding.warningVersion
        record.providerSetupPending = true
        XCTAssertTrue(JSONFile.write(record, to: file))
        let leave = LeaveRecord(phase: .done, started: Date(), phaseAt: Date(), executable: "/x/briglia")
        XCTAssertTrue(JSONFile.write(leave, to: file.appendingPathExtension("leave")))
        var outside = providerOutside(clean: false)
        outside.onboardingFile = file
        outside.background = { .enabled }
        let m = AppModel(outside: outside)
        XCTAssertTrue(m.needsSetup)
        XCTAssertNil(m.onboarding.providerSetupPending)
        XCTAssertFalse(m.showsLeave)
        m.startWatching()
        await waitUntil { if case .fullAccess(.installed, _) = m.setup { return true }; return false }
        await acceptConsent(m, clean: false)
        m.setup(.next)
        XCTAssertEqual(m.setup, .provider(.key))
    }

    func testCheckAgainAdoptsAHealthyCLIAndRequiresAProvider() async {
        let m = AppModel(outside: providerOutside(clean: false))
        m.setup = .reinstall(.init(command: ReinstallCommand.line))
        m.setup(.checkAgain)
        await waitUntil { m.setup.name == "full-access" }
        await acceptConsent(m, clean: false)
        m.setup(.next)
        XCTAssertEqual(m.setup, .provider(.key))
    }

    func testCompletedSetupWithoutAProviderKeepsTheBannerAndDoesNotReopen() throws {
        let file = try onboardingFile(setupCompleted: true)
        var record = try XCTUnwrap(JSONFile.read(Onboarding.self, at: file).value)
        record.warningAccepted = Onboarding.warningVersion
        XCTAssertTrue(JSONFile.write(record, to: file))
        var outside = providerOutside(clean: false)
        outside.onboardingFile = file
        outside.background = { .enabled }
        outside.cli = { _, _, _ in XCTFail("No provider setup read on an already configured Mac") }
        let m = AppModel(outside: outside)
        m.startWatching()
        XCTAssertFalse(m.needsSetup)
        XCTAssertTrue(m.onboarding.setupCompleted)
        XCTAssertEqual(m.face.banner?.action, .addProvider)
        XCTAssertNil(m.settings.providers.sheet)
    }

    func testDoneActionsReturnToProvidersWithoutOpeningAnything() async {
        for action in [SetupEvent.finish, .pair, .openFullSettings] {
            var outside = providerOutside(clean: false)
            outside.workspace = { _ in XCTFail("Unexpected opening"); return false }
            let m = AppModel(outside: outside)
            await reachPermissions(m, clean: false)
            // Simulate a future path going directly to the last page.
            m.setup = .done(.init(state: "off", keepAwake: nil, laptop: false, noChannel: true))
            m.setup(action)
            XCTAssertEqual(m.setup, .provider(.key))
            XCTAssertFalse(m.onboarding.setupCompleted)
            XCTAssertFalse(m.pairingWanted)
        }
    }

    func testOnlyTheRetryCanConfirmAProviderAfterAnInterveningRediscovery() async throws {
        let cached = Date()
        var outside = providerOutside(clean: false, storedAt: cached)
        outside.providerCheckInterval = 0.02
        var first: (([String: Any]?) -> Void)?
        outside.cli = { _, operation, reply in
            XCTAssertEqual(operation, "status")
            guard let earlier = first else { first = reply; return }
            earlier(savedOpenRouterStatus(active: "openrouter"))
            reply(ChatGPTTests.status(chatgpt: true))
        }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        m.setup(.next)
        var rediscovered = try XCTUnwrap(m.snapshot)
        rediscovered.storedAt = cached.addingTimeInterval(15)
        m.take(rediscovered)
        await waitUntil { m.setup != .checkingProviders }
        XCTAssertEqual(m.setup, .email(.init()))
        XCTAssertEqual(m.settings.providers.status?.chatGPTInUse, true)
        XCTAssertNil(m.settings.providers.status?.openRouter)
        XCTAssertEqual(m.setupSteps, 5)
    }

    func testProviderLossDuringInitialDecisionRejectsTheOlderActiveList() async throws {
        var outside = providerOutside(clean: false, configured: true)
        var held: (([String: Any]?) -> Void)?
        outside.cli = { _, _, reply in held = reply }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        m.onboarding.emailStepSeen = true
        m.setup(.next)
        XCTAssertEqual(m.setup, .checkingProviders)
        let initial = try XCTUnwrap(held)
        var lost = try XCTUnwrap(m.snapshot)
        lost.stored = Screenshots.stored(provider: false)
        m.take(lost)
        initial(ChatGPTTests.status(chatgpt: true))
        XCTAssertNil(m.settings.providers.status)
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertTrue(m.settings.providers.canRetrySetupCheck(.key))
        XCTAssertFalse(m.onboarding.setupCompleted)

        m.setup(.tryAgain)
        let fresh = try XCTUnwrap(held)
        fresh(ProvidersTests.status())
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertFalse(m.providerChangeBlocked)
    }

    func testProviderLostOnTheLastPageOverridesTheEarlierActiveList() async throws {
        for duringEmail in [true, false] {
            var outside = providerOutside(clean: false, configured: true)
            var status = ChatGPTTests.status(chatgpt: true)
            outside.cli = { _, _, reply in reply(status) }
            let m = AppModel(outside: outside)
            await reachPermissions(m, clean: false)
            m.setup(.next)
            XCTAssertEqual(m.setup, .email(.init()))
            if !duringEmail {
                m.setup(.emailSkip)
                XCTAssertEqual(m.setup.name, "done")
            }
            var changed = try XCTUnwrap(m.snapshot)
            changed.owner = Screenshots.owner(mode: "setup", telegram: false, phones: [])
            changed.ownerIsOwnChild = true
            m.take(changed)
            status = ProvidersTests.status()
            m.setup(duringEmail ? .emailSkip : .finish)
            XCTAssertEqual(m.setup, .provider(.key))
            XCTAssertFalse(m.onboarding.setupCompleted)
            XCTAssertFalse(m.pairingWanted)
        }
    }

    func testProviderLostOnTheChooserCannotReachFinishOrPair() async throws {
        for action in [SetupEvent.finish, .pair] {
            var outside = providerOutside(clean: false, configured: true)
            var status = ProvidersTests.status()
            var holdRefresh = false
            var refresh: (([String: Any]?) -> Void)?
            outside.cli = { _, operation, reply in
                XCTAssertEqual(operation, "status")
                if holdRefresh { refresh = reply; return }
                reply(status)
            }
            let m = AppModel(outside: outside)
            await reachPermissions(m, clean: false)
            m.setup(.next)
            m.setup(.skipOpenRouter)
            m.setup(.next)
            status = ChatGPTTests.status(chatgpt: true)
            m.setup(.provider(.refresh))
            m.setup(.provider(.choose(.chatgpt)))
            XCTAssertEqual(m.setup, .email(.init()))
            m.setup(.back)
            XCTAssertEqual(m.setup, .provider(.choose))
            XCTAssertEqual(m.settings.providers.status?.chatGPTInUse, true)
            XCTAssertFalse(m.providerChangeBlocked)

            var lost = try XCTUnwrap(m.snapshot)
            lost.stored = Screenshots.stored(provider: false, telegram: action == .finish, phones: [])
            if action == .pair {
                holdRefresh = true
                m.setup(.provider(.refresh))
                holdRefresh = false
            }
            status = ProvidersTests.status()
            m.take(lost)
            if action == .pair {
                let old = try XCTUnwrap(refresh)
                old(ChatGPTTests.status(chatgpt: true))
            }
            XCTAssertEqual(m.settings.providers.status?.chatGPTInUse, false)
            m.setup(.provider(.choose(.chatgpt)))
            XCTAssertEqual(m.setup, .provider(.details))
            m.take(lost)
            m.setup(action)
            XCTAssertEqual(m.setup, .provider(.details))
            XCTAssertFalse(m.onboarding.setupCompleted)
            XCTAssertFalse(m.pairingWanted)

            // Recover, then lose the login again on the actual Finish or Pair page.
            m.setup(.back)
            status = ChatGPTTests.status(chatgpt: true)
            m.setup(.provider(.refresh))
            m.setup(.provider(.choose(.chatgpt)))
            m.setup(.emailSkip)
            XCTAssertEqual(m.setup.primary?.event, action)
            lost.pass = 2
            lost.storedAt = Date()
            status = ProvidersTests.status()
            m.take(lost)
            m.setup(action)
            XCTAssertEqual(m.setup, .provider(.key))
            XCTAssertFalse(m.onboarding.setupCompleted)
            XCTAssertFalse(m.pairingWanted)
        }
    }

    func testChooserReplyFromBeforeANewNegativeDiscoveryCannotFinishOrPair() async throws {
        for action in [SetupEvent.finish, .pair] {
            let cached = Date()
            var outside = providerOutside(clean: false, storedAt: cached)
            var status = ProvidersTests.status()
            var holdNext = false
            var held: (([String: Any]?) -> Void)?
            outside.cli = { _, operation, reply in
                if operation == "subscription" {
                    status = ChatGPTTests.status(chatgpt: true)
                    return reply(["owner": "daemon", "state": "done", "outcome": "signed_in"])
                }
                XCTAssertEqual(operation, "status")
                if holdNext { holdNext = false; held = reply; return }
                reply(status)
            }
            let m = AppModel(outside: outside)
            await reachPermissions(m, clean: false)
            m.setup(.next)
            m.setup(.skipOpenRouter)
            m.setup(.next)
            m.setup(.provider(.choose(.chatgpt)))
            m.setup(.provider(.signIn))
            m.setup(.provider(.skipVoiceKey))
            XCTAssertEqual(m.setup, .email(.init()))
            XCTAssertEqual(m.settings.providers.status?.chatGPTInUse, true)
            var discovery = try XCTUnwrap(m.snapshot)
            XCTAssertEqual(discovery.stored?.providerConfigured, false)
            XCTAssertEqual(discovery.storedAt, cached)
            holdNext = true
            m.setup(.back)
            XCTAssertEqual(m.setup, .provider(.choose))
            let chooser = try XCTUnwrap(held)
            let oldPositive = status
            status = ProvidersTests.status()
            discovery.stored = Screenshots.stored(provider: false, telegram: action == .finish, phones: [])
            discovery.storedAt = cached.addingTimeInterval(15)
            m.take(discovery)
            chooser(oldPositive)
            m.setup(.provider(.choose(.chatgpt)))
            XCTAssertEqual(m.setup, .provider(.details))
            discovery.pass = 2
            m.take(discovery)
            m.setup(.emailSkip)
            m.setup(action)
            XCTAssertEqual(m.setup, .provider(.details))
            XCTAssertFalse(m.onboarding.setupCompleted)
            XCTAssertFalse(m.pairingWanted)
        }
    }

    func testRepeatedPreSaveSnapshotDoesNotUndoReadBackButANewDiscoveryCanReportLoss() async throws {
        var outside = providerOutside(clean: false)
        var status = ProvidersTests.status()
        outside.cli = { _, operation, reply in
            if operation == "subscription" {
                status = ChatGPTTests.status(chatgpt: true)
                return reply(["owner": "daemon", "state": "done", "outcome": "signed_in"])
            }
            reply(status)
        }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        m.setup(.next)
        var observed = try XCTUnwrap(m.snapshot)
        observed.starter = "starter"
        observed.pass = 1
        observed.storedAt = Date()
        m.take(observed)
        m.setup(.skipOpenRouter)
        m.setup(.next)
        m.setup(.provider(.choose(.chatgpt)))
        m.setup(.provider(.signIn))
        m.setup(.provider(.skipVoiceKey))
        m.take(observed)
        XCTAssertFalse(m.settings.providers.stale)
        m.setup(.emailSkip)
        XCTAssertEqual(m.setup.name, "done")
        observed.pass = 2
        observed.storedAt = observed.storedAt?.addingTimeInterval(15)
        status = ProvidersTests.status()
        m.take(observed)
        m.setup(.finish)
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertFalse(m.onboarding.setupCompleted)
    }

    func testPairResumesOnceWhenTheStarterLagsAnActiveProvider() async throws {
        var outside = providerOutside(clean: false)
        var held: [([String: Any]?) -> Void] = []
        outside.cli = { _, _, reply in held.append(reply) }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        m.setup(.next)
        let initial = try XCTUnwrap(held.first)
        initial(ChatGPTTests.status(chatgpt: true))
        var lagging = try XCTUnwrap(m.snapshot)
        lagging.stored = Screenshots.stored(provider: false, telegram: false, phones: [])
        m.take(lagging)
        m.setup(.emailSkip)
        XCTAssertEqual(m.setup.primary?.event, .pair)
        lagging.pass = 2
        lagging.storedAt = Date()
        m.take(lagging)
        m.setup(.pair)
        XCTAssertEqual(m.setup, .checkingProviders)
        XCTAssertFalse(m.pairingWanted)
        XCTAssertEqual(held.count, 2)
        let recheck = try XCTUnwrap(held.last)
        // A new pass with the same discovery cannot cancel the pending action.
        lagging.pass = 3
        m.take(lagging)
        recheck(ChatGPTTests.status(chatgpt: true))
        XCTAssertEqual(m.setup.name, "done")
        XCTAssertTrue(m.onboarding.setupCompleted)
        XCTAssertTrue(m.pairingWanted)
    }

    func testProviderLossDuringPairRecheckCannotCompleteSetup() async throws {
        var outside = providerOutside(clean: false, configured: true)
        var held: [([String: Any]?) -> Void] = []
        outside.cli = { _, _, reply in held.append(reply) }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        var observed = try XCTUnwrap(m.snapshot)
        m.setup(.next)
        let initial = try XCTUnwrap(held.first)
        initial(ChatGPTTests.status(chatgpt: true))
        observed.stored = Screenshots.stored(provider: true, telegram: false, phones: [])
        m.take(observed)
        m.setup(.emailSkip)
        XCTAssertEqual(m.setup.primary?.event, .pair)

        observed.stored = Screenshots.stored(provider: false, telegram: false, phones: [])
        observed.storedAt = Date()
        m.take(observed)
        m.setup(.pair)
        XCTAssertEqual(m.setup, .checkingProviders)
        XCTAssertEqual(held.count, 2)
        let recheck = try XCTUnwrap(held.last)
        // A second, independent discovery confirms the loss after Pair started.
        observed.storedAt = observed.storedAt?.addingTimeInterval(15)
        m.take(observed)
        recheck(savedOpenRouterStatus(active: "openrouter"))
        XCTAssertNil(m.settings.providers.status?.openRouter)
        XCTAssertTrue(m.settings.providers.stale)
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertTrue(m.settings.providers.canRetrySetupCheck(.key))
        XCTAssertFalse(m.onboarding.setupCompleted)
        XCTAssertFalse(m.pairingWanted)
    }

    func testAdoptionRecoversAnEarlierSetupRefusalOnTheKeyForm() async throws {
        var outside = providerOutside(clean: false)
        outside.cli = { _, operation, reply in
            if operation == "result" { return reply(["ok": true, "state": "refused"]) }
            reply(ProvidersTests.status())
        }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        let request = ProviderRequest(id: "mac-earlier", what: "openrouter", sent: Date(), row: "openrouter", fromSetup: true)
        XCTAssertTrue(ProviderRequestsFile.write([request], m.providerRequestsFile))
        m.setup(.next)
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertEqual(m.settings.providers.sheet?.status, "save_failed")
        XCTAssertNil(m.settingsForWindow.providers.notice)
    }

    func testOnlyExplicitUnreadableJournalDeferralAllowsFinishingWithoutAProvider() async throws {
        var outside = providerOutside(clean: false)
        outside.onboardingFile = try onboardingFile()
        let m = AppModel(outside: outside)
        let damaged = Data("not json".utf8)
        try damaged.write(to: m.providerRequestsFile)
        await reachPermissions(m, clean: false)
        m.setup(.next)
        XCTAssertEqual(m.setup, .provider(.key))
        m.setup(.deferProviderSetup)
        XCTAssertEqual(m.setup, .email(.init()))
        m.setup(.emailSkip)
        m.setup(.finish)
        XCTAssertTrue(m.onboarding.setupCompleted)
        XCTAssertEqual(try Data(contentsOf: m.providerRequestsFile), damaged)
    }

    func testRetryAfterBackingFromASavedKeyKeepsBothProviderSteps() async {
        var outside = providerOutside(clean: false)
        var status: [String: Any]? = ProvidersTests.status()
        outside.cli = { _, operation, reply in
            switch operation {
            case "status": reply(status)
            case "probe": reply(["ok": true])
            case "apply":
                status = savedOpenRouterStatus(active: "openrouter")
                reply(["ok": true])
            default: XCTFail("Unexpected operation \(operation)")
            }
        }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        m.setup(.next)
        m.setup(.provider(.key("fixture-key")))
        m.setup(.provider(.saveOpenRouter))
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertEqual(m.settings.providers.status?.openRouter?.inUse, true)
        status = nil
        m.setup(.back)
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertTrue(m.settings.providers.canRetrySetupCheck(.key))
        status = savedOpenRouterStatus(active: "openrouter")
        m.setup(.tryAgain)
        XCTAssertEqual(m.setup, .email(.init()))
        XCTAssertEqual(m.setupSteps, 7)
        XCTAssertEqual(m.setupStep, 5)
        m.setup(.back)
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertEqual(m.setupStep, 4)
        m.setup(.back)
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertEqual(m.setupStep, 3)
    }

    func testBackFromEmailAfterAdoptionReturnsToTheProviderChooser() async {
        var outside = providerOutside(clean: false)
        var status: [String: Any]? = ProvidersTests.status()
        outside.cli = { _, _, reply in reply(status) }
        let m = AppModel(outside: outside)
        await reachPermissions(m, clean: false)
        m.setup(.next)
        m.setup(.skipOpenRouter)
        m.setup(.next)
        status = ChatGPTTests.status(chatgpt: true)
        m.setup(.provider(.refresh))
        m.setup(.provider(.choose(.chatgpt)))
        XCTAssertEqual(m.setup, .email(.init()))
        XCTAssertEqual(m.setupStep, 5)
        status = nil
        m.setup(.back)
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertEqual(m.setupStep, 4)
        XCTAssertTrue(m.settings.providers.canRetrySetupCheck(.choose))
        status = ChatGPTTests.status(chatgpt: true)
        m.setup(.tryAgain)
        XCTAssertEqual(m.setup, .email(.init()))
        XCTAssertEqual(m.setupSteps, 7)
        XCTAssertEqual(m.setupStep, 5)
        m.setup(.back)
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertEqual(m.setupSteps, 7)
        XCTAssertEqual(m.setupStep, 4)
        status = nil
        m.setup(.back)
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertTrue(m.settings.providers.canRetrySetupCheck(.key))
        status = ChatGPTTests.status(chatgpt: true)
        m.setup(.tryAgain)
        XCTAssertEqual(m.setup, .email(.init()))
        XCTAssertEqual(m.setupSteps, 7)
        m.setup(.back)
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertEqual(m.setupStep, 4)
    }

    func testInstallWaitsUntilTheProviderSetupIntentIsSaved() async {
        var outside = providerOutside(clean: true)
        var canSave = false
        var installs = 0
        outside.writeOnboarding = { record, file in
            if record.providerSetupPending == true && !canSave { return false }
            return JSONFile.write(record, to: file)
        }
        outside.installCLI = { _ in
            installs += 1
            return .installed(version: "0.2.80", sequence: 136)
        }
        let m = AppModel(outside: outside)
        await toConsent(m)
        m.setup(.understood(true))
        m.setup(.install)
        guard case .installing(let stopped) = m.setup else { return XCTFail("expected an install retry") }
        XCTAssertEqual(stopped.problem, "failed")
        XCTAssertNil(m.onboarding.providerSetupPending)
        XCTAssertEqual(installs, 0)
        canSave = true
        m.setup(.tryAgain)
        await waitUntil { m.setup.name == "permissions" }
        XCTAssertEqual(installs, 1)
        XCTAssertEqual(JSONFile.read(Onboarding.self, at: m.onboardingFile).value?.providerSetupPending, true)
    }

    func testRelaunchRequiresAProviderEvenWhenTheInstalledBinaryWasReplaced() async throws {
        for replaced in [false, true] {
            let file = try onboardingFile()
            var install = providerOutside(clean: true)
            install.onboardingFile = file
            install.installCLI = { _ in
                XCTAssertEqual(JSONFile.read(Onboarding.self, at: file).value?.providerSetupPending, true)
                return .installed(version: "0.2.80", sequence: 136)
            }
            await reachPermissions(AppModel(outside: install), clean: true)

            var reopen = providerOutside(clean: false)
            reopen.onboardingFile = file
            reopen.setupBinaryIdentity = { _ in .item(ItemIdentity(device: 1, inode: replaced ? 43 : 42, type: 32768, owner: 501)) }
            var status = ProvidersTests.status()
            reopen.cli = { _, operation, reply in
                if operation == "subscription" {
                    status = ChatGPTTests.status(chatgpt: true)
                    return reply(["owner": "daemon", "state": "done", "outcome": "signed_in"])
                }
                reply(status)
            }
            let m = AppModel(outside: reopen)
            // Each test model has a private journal directory. Recreate the installer's
            // completed record there, including the identity it recorded before placement.
            completeJournal(m)
            var journal = try XCTUnwrap(InstallJournalFile.read(m.installPaths).value)
            let entry: [String: Any] = ["path": CLIPaths.binaryName, "kind": "file",
                                        "identity": ["device": 1, "inode": 42, "type": 32768, "owner": 501]]
            journal.entries = [try JSONDecoder().decode(InstallJournal.Entry.self, from: JSONSerialization.data(withJSONObject: entry))]
            XCTAssertTrue(InstallJournalFile.write(journal, m.installPaths))
            await reachPermissions(m, clean: false)
            m.setup(.next)
            XCTAssertEqual(m.onboarding.providerSetupPending, replaced ? nil : true)
            XCTAssertEqual(m.setupSteps, 7)
            XCTAssertEqual(m.setup, .provider(.key))
            m.setup(.skipOpenRouter)
            XCTAssertEqual(m.setup, .provider(.skipWarning))
            m.setup(.next)
            XCTAssertEqual(m.setup, .provider(.choose))
            m.setup(.provider(.choose(.chatgpt)))
            m.setup(.provider(.signIn))
            m.setup(.provider(.skipVoiceKey))
            XCTAssertEqual(m.setup, .email(.init()))
            m.setup(.emailSkip)
            m.setup(.finish)
            XCTAssertTrue(m.onboarding.setupCompleted)
            XCTAssertNil(try XCTUnwrap(JSONFile.read(Onboarding.self, at: file).value).providerSetupPending)
        }
    }

    func testEmailBackKeepsTheActiveServerOrChatGPTOnlyAfterAFreshRead() async throws {
        for page in [ProviderSheet.Page.server, .chatgpt] {
            var outside = providerOutside(clean: true)
            var calls: [String] = []
            var held: (([String: Any]?) -> Void)?
            var holdStatus = false
            var status = ProvidersTests.status()
            outside.cli = { _, operation, reply in
                calls.append(operation)
                switch operation {
                case "status":
                    if holdStatus { held = reply } else { reply(status) }
                case "subscription":
                    status = ChatGPTTests.status(chatgpt: true)
                    reply(["owner": "daemon", "state": "done", "outcome": "signed_in"])
                case "apply":
                    status = ProvidersTests.status(servers: [["id": "srv-1", "name": "Ollama", "active": true]], active: "local")
                    reply(["ok": true])
                default: reply(["ok": true])
                }
            }
            let m = AppModel(outside: outside)
            await reachPermissions(m, clean: true)
            m.setup(.next)
            m.setup(.skipOpenRouter)
            m.setup(.next)
            m.setup(.provider(.choose(page)))
            if page == .server {
                m.setup(.provider(.quickFill("ollama")))
                m.setup(.provider(.model("local-model")))
                m.setup(.provider(.saveServer))
            } else {
                m.setup(.provider(.signIn))
                XCTAssertEqual(m.settings.providers.sheet?.page, .voiceImages)
            }
            m.setup(.provider(page == .server ? .close : .skipVoiceKey))
            XCTAssertEqual(m.setup, .email(.init()))
            let before = calls
            holdStatus = true
            m.setup(.back)
            XCTAssertEqual(m.setup, .provider(.choose))
            m.setup(.provider(.choose(page)))
            XCTAssertEqual(m.setup, .provider(.choose), "the previous list is stale")
            let read = try XCTUnwrap(held)
            read(status)
            m.setup(.provider(.choose(page)))
            XCTAssertEqual(m.setup, .email(.init()))
            XCTAssertEqual(calls, before + ["status"], "no duplicate server or second sign-in")

            held = nil
            m.setup(.back)
            let changed = try XCTUnwrap(held)
            changed(ProvidersTests.status())
            m.setup(.provider(.choose(page)))
            XCTAssertEqual(m.setup, .provider(.details), "the earlier provider is gone")
            XCTAssertEqual(m.settings.providers.sheet?.page, page)
        }
    }
}

extension ProvidersTests {
    private func keyPage(_ cli: CLI) -> AppModel {
        let m = model(cli)
        m.beginProviderSetup()
        m.setup(.provider(.key("fixture-key")))
        return m
    }

    private func savedKey(_ cli: CLI, snapshot: Snapshot? = nil) -> AppModel {
        cli.answers["probe"] = { _ in ["ok": true] }
        cli.answers["apply"] = { [weak cli] _ in
            cli?.status = Self.status(rows: true, active: "openrouter")
            return ["ok": true]
        }
        let m = keyPage(cli)
        if let snapshot { m.take(snapshot) }
        m.setup(.provider(.saveOpenRouter))
        return m
    }

    func testSuccessivePassesWithCachedDiscoveryKeepTheChooserUsableAfterSave() throws {
        let cli = CLI()
        var snapshot = Screenshots.snap(view: "off", desired: "stopped")
        snapshot.starter = "starter"
        snapshot.pass = 1
        snapshot.stored = Screenshots.stored(provider: false)
        snapshot.storedAt = Date()
        let m = savedKey(cli, snapshot: snapshot)
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertEqual(m.settings.providers.status?.openRouter?.inUse, true)
        let reads = cli.ops("status").count
        cli.hold.insert("status")
        for pass in 2...5 {
            snapshot.pass = pass
            snapshot.at += 1
            m.take(snapshot)
            XCTAssertEqual(cli.ops("status").count, reads)
            XCTAssertFalse(m.providerChangeBlocked)
            XCTAssertFalse(m.settings.providers.needsProviderCheck)
        }
        snapshot.pass = 6
        snapshot.storedAt = snapshot.storedAt?.addingTimeInterval(15)
        m.take(snapshot)
        XCTAssertEqual(cli.ops("status").count, reads + 1)
        XCTAssertTrue(m.providerChangeBlocked)
        let refresh = try XCTUnwrap(cli.held.first)
        refresh.reply(Self.status())
        XCTAssertNil(m.settings.providers.status?.openRouter)
        XCTAssertFalse(m.providerChangeBlocked)
    }

    func testOpenRouterModelPickerIsHiddenThroughoutSetupAndAvailableInSettings() throws {
        let status = try XCTUnwrap(ProviderStatus.parse(Self.status()))
        var view = ProviderSheetView(sheet: ProviderSheet(page: .openrouter, first: true), status: status,
                                     lang: .en, name: "Bree") { _ in }
        XCTAssertTrue(view.showsOpenRouterModelPicker, "Settings can also add the first provider")
        for step in [SetupScreen.ProviderStep.key, .details] {
            view.setupStep = step
            view.sheet.model = nil
            XCTAssertFalse(view.showsOpenRouterModelPicker)
            view.sheet.model = ProviderSheet.otherModelTag
            XCTAssertFalse(view.showsOpenRouterModelPicker, "The custom model field stays hidden too")
        }
    }

    func testOpenRouterSetupHidesSaveUntilStatusIsKnownAndRequiresADefaultModel() throws {
        var sheet = ProviderSheet(page: .openrouter, first: true)
        sheet.key = "fixture-key"
        sheet.model = "fixture/stale"
        for step in [SetupScreen.ProviderStep.key, .details] {
            var view = ProviderSheetView(sheet: sheet, status: nil, setupStep: step, lang: .en, name: "Bree") { _ in }
            XCTAssertFalse(view.showsOpenRouterSave)
            XCTAssertFalse(view.showsOpenRouterModelPicker)
            view.status = try XCTUnwrap(ProviderStatus.parse(Self.status()))
            XCTAssertTrue(view.showsOpenRouterSave)
            XCTAssertTrue(view.canSaveOpenRouter)
            view.status?.setupDefault = nil
            XCTAssertTrue(view.showsOpenRouterSave)
            XCTAssertFalse(view.canSaveOpenRouter)
        }
    }

    func testOpenRouterSetupIgnoresModelEditsAndSendsTheCLIDefaultForProbeAndSave() throws {
        for step in [SetupScreen.ProviderStep.key, .details] {
            let cli = CLI()
            cli.status["openrouter_setup_default"] = ["model": "fixture/cli-default"]
            cli.answers["probe"] = { _ in ["ok": true] }
            cli.answers["apply"] = { _ in ["ok": true] }
            let m = keyPage(cli)
            if step == .details {
                m.setup(.skipOpenRouter)
                m.setup(.next)
                m.setup(.provider(.choose(.openrouter)))
                m.setup(.provider(.key("fixture-key")))
            }
            XCTAssertEqual(m.setup, .provider(step))
            m.setup(.provider(.model(ProviderSheet.otherModelTag)))
            m.setup(.provider(.otherModel("fixture/override")))
            XCTAssertNil(m.settings.providers.sheet?.model)
            XCTAssertEqual(m.settings.providers.sheet?.otherModel, "")

            // Even a stale selection in the shared editor must not override the CLI default.
            m.settings.providers.sheet?.model = "fixture/stale"
            m.setup(.provider(.saveOpenRouter))
            XCTAssertEqual(cli.ops("probe").first?["model"] as? String, "fixture/cli-default")
            let provider = try XCTUnwrap(cli.ops("apply").first?["provider"] as? [String: Any])
            XCTAssertEqual(provider["model"] as? String, "fixture/cli-default")
        }
    }

    func testSetupUsesTheFirstKeyOnceAndOnlyAfterReadBack() throws {
        let cli = CLI()
        let m = savedKey(cli)
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertEqual(m.settings.providers.sheet?.key, "")
        XCTAssertEqual(m.settings.providers.status?.openRouter?.inUse, true)
        XCTAssertEqual(cli.ops("probe").first?["api_key"] as? String, "fixture-key")
        let apply = try XCTUnwrap(cli.ops("apply").first)
        let provider = try XCTUnwrap(apply["provider"] as? [String: Any])
        XCTAssertEqual(provider["activate"] as? Bool, true)
        XCTAssertEqual(provider["preset_host_pin"] as? Bool, true)
        XCTAssertNotNil(apply["request_id"])
        XCTAssertEqual(cli.calls.last?.operation, "status")
        m.setup(.provider(.choose(.openrouter)))
        XCTAssertEqual(m.setup.name, "done")
        XCTAssertNil(m.settings.providers.sheet)
        XCTAssertEqual(cli.ops("probe").count, 1)
        XCTAssertEqual(cli.ops("apply").count, 1)
        XCTAssertEqual(openRows(), [])
    }

    func testSetupActivatesASavedInactiveProfileWithoutSendingTheKeyAgain() throws {
        let cli = CLI()
        let m = savedKey(cli)
        cli.status = savedOpenRouterStatus()
        m.loadProviders()
        m.setup(.provider(.choose(.openrouter)))
        let use = try XCTUnwrap(cli.ops("apply").last)
        let section = try XCTUnwrap(use["provider"] as? [String: Any])
        XCTAssertEqual(section["activate"] as? Bool, true)
        XCTAssertEqual(section["model"] as? String, "chosen")
        XCTAssertEqual(section["text_only"] as? Bool, false)
        XCTAssertNil(section["api_key"])
        XCTAssertNotNil(use["request_id"])
        XCTAssertEqual(cli.ops("probe").count, 1)
        XCTAssertEqual(m.setup.name, "done")
    }

    func testDoneAfterSavedChatGPTLoginReadsTheMainProviderChangedInFullSettings() throws {
        for page in [ProviderSheet.Page.chatgpt, .openrouter] {
            let cli = CLI()
            let m = savedKey(cli)
            cli.answers["subscription"] = { _ in ["owner": "daemon", "state": "done", "outcome": "saved"] }
            m.setup(.provider(.choose(.chatgpt)))
            m.setup(.provider(.signIn))
            XCTAssertEqual(m.settings.providers.sheet?.signIn.outcome, "saved")
            XCTAssertEqual(m.settings.providers.status?.openRouter?.inUse, true)

            m.setup(.provider(.openFullSettings))
            cli.status["providers"] = ["active": "chatgpt", "profiles": [
                "chatgpt": ["configured": true, "model": "gpt-6.2-sol"],
                "openrouter": ["configured": true, "model": "chosen", "text_only": false]
            ]] as [String: Any]
            let reads = cli.ops("status").count
            cli.hold = ["status"]
            m.setup(.provider(.close))
            XCTAssertEqual(cli.ops("status").count, reads + 1)
            XCTAssertTrue(m.settings.providers.needsProviderCheck)
            m.setup(.provider(.choose(page)))
            XCTAssertEqual(m.setup, .provider(.choose))
            let read = try XCTUnwrap(cli.held.popLast())
            cli.hold = []
            if page == .openrouter {
                read.reply(nil)
                XCTAssertTrue(m.settings.providers.needsProviderCheck)
                m.setup(.provider(.choose(page)))
                XCTAssertEqual(m.setup, .provider(.choose))
                m.setup(.provider(.refresh))
            } else {
                read.reply(cli.status)
            }
            XCTAssertEqual(m.settings.providers.status?.chatGPTInUse, true)
            m.setup(.provider(.choose(page)))
            XCTAssertEqual(m.setup.name, "done")
            XCTAssertEqual(m.settings.providers.status?.active, page == .chatgpt ? "chatgpt" : "openrouter")
            XCTAssertEqual(cli.ops("subscription").count, 1)
            XCTAssertEqual(cli.ops("probe").count, 1)
            XCTAssertEqual(cli.ops("apply").count, page == .chatgpt ? 1 : 2)
            if page == .openrouter {
                let use = try XCTUnwrap(cli.ops("apply").last?["provider"] as? [String: Any])
                XCTAssertEqual(use["profile"] as? String, "openrouter")
                XCTAssertEqual(use["activate"] as? Bool, true)
                XCTAssertEqual(use["model"] as? String, "chosen")
                XCTAssertNil(use["api_key"])
            }
        }
    }

    func testSetupSkipWarnsBeforeDiscardingTheKeyAndOffersTheUsualForm() {
        let cli = CLI()
        let m = keyPage(cli)
        m.setup(.skipOpenRouter)
        XCTAssertEqual(m.setup, .provider(.skipWarning))
        m.setup(.back)
        XCTAssertEqual(m.setup, .provider(.key))
        m.setup(.skipOpenRouter)
        m.setup(.next)
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertEqual(m.settings.providers.sheet?.key, "")
        XCTAssertNil(m.settings.providers.status?.openRouter)
        m.setup(.provider(.choose(.openrouter)))
        XCTAssertEqual(m.setup, .provider(.details))
        XCTAssertEqual(m.settings.providers.sheet?.page, .openrouter)
        XCTAssertEqual(m.settings.providers.sheet?.first, true)
        XCTAssertTrue(cli.ops("probe").isEmpty && cli.ops("apply").isEmpty)
        m.setup(.provider(.back))
        XCTAssertEqual(m.setup, .provider(.choose))
    }

    func testSetupOpenRouterAfterSkipSavesAndFinishesWithoutLooping() {
        let cli = CLI()
        let m = keyPage(cli)
        m.setup(.skipOpenRouter)
        m.setup(.next)
        m.setup(.provider(.choose(.openrouter)))
        m.setup(.provider(.key("new-fixture")))
        cli.answers["probe"] = { _ in ["ok": true] }
        cli.answers["apply"] = { [weak cli] _ in
            cli?.status = Self.status(rows: true, active: "openrouter")
            return ["ok": true]
        }
        m.setup(.provider(.saveOpenRouter))
        XCTAssertEqual(cli.ops("probe").first?["api_key"] as? String, "new-fixture")
        XCTAssertEqual((cli.ops("apply").first?["provider"] as? [String: Any])?["activate"] as? Bool, true)
        XCTAssertEqual(m.setup.name, "done")
    }

    func testSetupDoesNotAdvanceOnAnOldReadBack() throws {
        let cli = CLI()
        let m = keyPage(cli)
        cli.answers["probe"] = { _ in ["ok": true] }
        cli.answers["apply"] = { _ in ["ok": true] }
        cli.hold = ["status"]
        m.setup(.provider(.saveOpenRouter))
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertEqual(m.settings.providers.sheet?.key, "")
        let readBack = try XCTUnwrap(cli.held.last)
        m.setup(.back)
        cli.hold = []
        m.beginProviderSetup()
        m.setup(.provider(.key("different-fixture")))
        readBack.reply(Self.status(rows: true, active: "openrouter"))
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertEqual(m.settings.providers.sheet?.key, "different-fixture")
        XCTAssertNil(m.settings.providers.status?.openRouter)
    }

    func testSetupChatGPTOffersVoiceKeyOnlyAfterSkip() {
        for saved in [false, true] {
            let cli = CLI()
            let m = saved ? savedKey(cli) : keyPage(cli)
            if !saved { m.setup(.skipOpenRouter); m.setup(.next) }
            cli.answers["subscription"] = { [weak cli] _ in
                cli?.status = ChatGPTTests.status(chatgpt: true, openrouter: saved)
                return ["owner": "daemon", "state": "done", "outcome": "signed_in"]
            }
            m.setup(.provider(.choose(.chatgpt)))
            m.setup(.provider(.signIn))
            XCTAssertEqual(cli.ops("subscription").first?["action"] as? String, "siwc_start")
            XCTAssertEqual(m.settings.providers.sheet?.page, saved ? .chatgpt : .voiceImages)
            m.setup(.provider(saved ? .close : .skipVoiceKey))
            XCTAssertEqual(m.setup.name, "done")
        }
    }

    private func optionalKeyPage(_ cli: CLI) -> AppModel {
        let m = keyPage(cli)
        m.setup(.skipOpenRouter)
        m.setup(.next)
        m.setup(.provider(.choose(.chatgpt)))
        cli.answers["subscription"] = { _ in ["owner": "daemon", "state": "done", "outcome": "signed_in"] }
        cli.status = ChatGPTTests.status(chatgpt: true)
        m.setup(.provider(.signIn))
        m.setup(.provider(.addVoiceKey))
        m.setup(.provider(.key("optional-fixture")))
        cli.answers["probe"] = { _ in ["ok": true] }
        return m
    }

    private func assertBackKeepsOptionalSubmission(_ m: AppModel, id: String, readBack: String?) {
        XCTAssertFalse(m.settings.providers.canReselectProvider)
        m.setup(.reselectProvider)
        for action in [ProviderEvent.skipVoiceKey, .addVoiceKey] {
            m.setup(.back)
            m.setup(.provider(action))
            XCTAssertEqual(m.setup, .provider(.details))
            XCTAssertEqual(m.settings.providers.sheet?.page, .openrouter)
            XCTAssertEqual(m.settings.providers.sheet?.savedFor, id)
            XCTAssertEqual(m.settings.providers.sheet?.readBack, readBack)
            XCTAssertEqual(m.settings.providers.sheet?.needsSetupReadBack, true)
            XCTAssertEqual(m.settings.providers.sheet?.canGoBackInSetup, false)
        }
    }

    func testBackBeforeSubmittingAnOptionalKeyStillAllowsSkip() {
        let cli = CLI()
        let m = optionalKeyPage(cli)
        m.setup(.back)
        XCTAssertEqual(m.settings.providers.sheet?.page, .voiceImages)
        XCTAssertEqual(m.settings.providers.sheet?.key, "")
        m.setup(.provider(.skipVoiceKey))
        XCTAssertEqual(m.setup.name, "done")
        XCTAssertTrue(cli.ops("probe").isEmpty && cli.ops("apply").isEmpty)
    }

    func testOptionalSetupKeyWaitsForItsOwnReadAndRetriesWithoutSavingAgain() throws {
        let cli = CLI()
        let m = optionalKeyPage(cli)
        cli.answers["apply"] = { _ in ["ok": true] }
        cli.hold = ["status"]
        m.setup(.provider(.saveOpenRouter))
        XCTAssertEqual((cli.ops("apply").first?["provider"] as? [String: Any])?["activate"] as? Bool, false)
        let id = try XCTUnwrap(m.settings.providers.sheet?.savedFor)
        XCTAssertEqual(m.settings.providers.sheet?.key, "")
        let confirmed = ChatGPTTests.status(chatgpt: true, openrouter: true, via: "openrouter")
        let readBack = try XCTUnwrap(cli.held.popLast())
        // The general reload after apply cannot confirm this particular sheet.
        for earlier in cli.held { earlier.reply(confirmed) }
        m.setup(.provider(.close))
        XCTAssertEqual(m.setup, .provider(.details))
        XCTAssertEqual(m.settings.providers.sheet?.savedFor, id)
        XCTAssertNil(m.settings.providers.sheet?.readBack)
        assertBackKeepsOptionalSubmission(m, id: id, readBack: nil)
        readBack.reply(nil)
        XCTAssertEqual(m.settings.providers.sheet?.readBack, "failed")
        assertBackKeepsOptionalSubmission(m, id: id, readBack: "failed")
        m.setup(.provider(.close))
        XCTAssertEqual(m.setup, .provider(.details))

        cli.hold = []
        for incomplete in [ChatGPTTests.status(chatgpt: true), Self.status(rows: true, active: "openrouter")] {
            cli.status = incomplete
            m.setup(.provider(.refresh))
            XCTAssertEqual(m.settings.providers.sheet?.readBack, "conflict")
            XCTAssertTrue(m.settings.providers.canReselectProvider)
            m.setup(.provider(.close))
            XCTAssertEqual(m.setup, .provider(.details))
        }
        cli.status = confirmed
        m.setup(.provider(.refresh))
        XCTAssertEqual(m.settings.providers.sheet?.savedFor, id)
        XCTAssertEqual(m.settings.providers.sheet?.readBack, "done")
        XCTAssertEqual(m.settings.providers.sheet?.chatgptInUse, true)
        XCTAssertEqual(m.settings.providers.sheet?.mediaVia, "openrouter")
        m.setup(.provider(.close))
        XCTAssertEqual(m.setup.name, "done")
        XCTAssertEqual(cli.ops("probe").count, 1)
        XCTAssertEqual(cli.ops("apply").count, 1)
    }

    func testPersistentOptionalKeyConflictAllowsChoosingTheMainProviderWithoutAnotherSave() throws {
        let cli = CLI()
        let m = optionalKeyPage(cli)
        cli.answers["apply"] = { _ in ["ok": true] }
        cli.status = Self.status(rows: true, active: "openrouter")
        m.setup(.provider(.saveOpenRouter))
        let id = try XCTUnwrap(m.settings.providers.sheet?.savedFor)
        XCTAssertTrue(openRows().isEmpty)
        XCTAssertTrue(m.settings.providers.canReselectProvider)
        m.setup(.provider(.refresh))
        XCTAssertEqual(m.settings.providers.sheet?.savedFor, id)
        XCTAssertTrue(m.settings.providers.canReselectProvider)
        m.setup(.back)
        m.setup(.provider(.skipVoiceKey))
        m.setup(.provider(.close))
        XCTAssertEqual(m.setup, .provider(.details))
        m.setup(.reselectProvider)
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertEqual(m.settings.providers.sheet?.page, .choose)
        XCTAssertEqual(m.settings.providers.status?.openRouter?.inUse, true)
        m.setup(.provider(.skipVoiceKey))
        XCTAssertEqual(m.setup, .provider(.choose))
        m.setup(.provider(.choose(.chatgpt)))
        XCTAssertEqual(m.settings.providers.sheet?.page, .chatgpt)
        XCTAssertEqual(cli.ops("probe").count, 1)
        XCTAssertEqual(cli.ops("apply").count, 1)
    }

    func testOptionalKeyConflictAfterCheckAgainConfirmsASaveMissingFromTheJournal() throws {
        let cli = CLI()
        let m = optionalKeyPage(cli)
        m.setup(.provider(.saveOpenRouter))
        let id = try XCTUnwrap(m.settings.providers.sheet?.pendingRequest)
        XCTAssertTrue(ProviderRequestsFile.write([], m.providerRequestsFile))
        cli.answers["result"] = { _ in ["ok": true, "state": "applied"] }
        cli.status = Self.status(rows: true, active: "openrouter")
        m.setup(.provider(.checkSaved))
        XCTAssertEqual(cli.ops("result").last?["request_id"] as? String, id)
        XCTAssertTrue(m.settings.providers.canReselectProvider)
        m.setup(.reselectProvider)
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertEqual(cli.ops("apply").count, 1)
    }

    func testOptionalSetupKeyCannotFinishWhileItsChangeIsWaiting() throws {
        let cli = CLI()
        let m = optionalKeyPage(cli)
        cli.answers["apply"] = { _ in ["ok": true, "state": "pending", "ticket": "fixture-ticket"] }
        cli.answers["result"] = { _ in ["ok": true, "state": "pending", "ticket": "fixture-ticket"] }
        cli.status = ChatGPTTests.status(chatgpt: true, openrouter: true)
        m.setup(.provider(.saveOpenRouter))
        XCTAssertEqual(m.settings.providers.sheet?.readBack, "failed")
        let id = try XCTUnwrap(openRows().first?.id)
        assertBackKeepsOptionalSubmission(m, id: id, readBack: "failed")
        m.setup(.deferProviderSetup)
        XCTAssertEqual(openRows().first?.ticket, "fixture-ticket")
        m.setup(.provider(.close))
        XCTAssertEqual(m.setup, .provider(.details))
        cli.answers["result"] = { _ in ["ok": true, "state": "applied"] }
        m.setup(.provider(.refresh))
        XCTAssertEqual(m.settings.providers.sheet?.readBack, "done")
        m.setup(.provider(.close))
        XCTAssertEqual(m.setup.name, "done")
        XCTAssertEqual(cli.ops("apply").count, 1)
        XCTAssertTrue(openRows().isEmpty)
    }

    func testImmediateRecoveryCannotOverwriteARefusalWithWaitingOrUnanswered() {
        for waiting in [false, true] {
            let cli = CLI()
            let m = optionalKeyPage(cli)
            if waiting {
                cli.answers["apply"] = { _ in ["ok": true, "state": "pending", "ticket": "fixture-ticket"] }
            }
            var answers = 0
            cli.answers["result"] = { _ in
                answers += 1
                if !waiting && answers == 1 { return nil }
                return ["ok": true, "state": "refused"]
            }
            m.setup(.provider(.saveOpenRouter))
            XCTAssertEqual(m.settings.providers.sheet?.status, "save_failed")
            XCTAssertNil(m.settings.providers.sheet?.pendingRequest)
            XCTAssertNil(m.settings.providers.sheet?.savedFor)
            XCTAssertTrue(openRows().isEmpty)
            XCTAssertNil(m.settingsForWindow.providers.notice)
            XCTAssertEqual(cli.ops("apply").count, 1)
        }
    }

    func testRefusalOfWaitingOptionalKeyReopensTheFormWithoutASettingsNotice() throws {
        let cli = CLI()
        let m = optionalKeyPage(cli)
        cli.answers["apply"] = { _ in ["ok": true, "state": "pending", "ticket": "fixture-ticket"] }
        cli.answers["result"] = { _ in ["ok": true, "state": "pending", "ticket": "fixture-ticket"] }
        m.setup(.provider(.saveOpenRouter))
        let id = try XCTUnwrap(m.settings.providers.sheet?.savedFor)
        XCTAssertNil(m.settings.providers.sheet?.pendingRequest)
        cli.answers["result"] = { _ in ["ok": true, "state": "refused", "message": "fixture refusal"] }
        m.setup(.provider(.refresh))
        XCTAssertEqual(cli.ops("result").last?["request_id"] as? String, id)
        XCTAssertNil(m.settings.providers.sheet?.savedFor)
        XCTAssertEqual(m.settings.providers.sheet?.saved, false)
        XCTAssertEqual(m.settings.providers.sheet?.status, "save_failed")
        XCTAssertTrue(openRows().isEmpty)
        XCTAssertNil(m.settingsForWindow.providers.notice)
        cli.answers["apply"] = { [weak cli] _ in
            cli?.status = ChatGPTTests.status(chatgpt: true, openrouter: true)
            return ["ok": true]
        }
        m.setup(.provider(.key("retry-fixture")))
        m.setup(.provider(.saveOpenRouter))
        XCTAssertEqual(m.settings.providers.sheet?.readBack, "done")
        m.setup(.provider(.close))
        XCTAssertEqual(m.setup.name, "done")
        m.settings(.pane(.providers))
        XCTAssertNil(m.settingsForWindow.providers.notice)
        XCTAssertNil(m.settingsForWindow.providers.noticeMessage)
        XCTAssertEqual(cli.ops("apply").count, 2)
    }

    func testSetupServerUsesItsOwnProbeAndActivatesEvenWithAMediaKey() {
        let cli = CLI()
        let m = savedKey(cli)
        m.setup(.provider(.choose(.server)))
        XCTAssertEqual(m.settings.providers.sheet?.page, .server)
        XCTAssertEqual(m.settings.providers.sheet?.key, "")
        m.setup(.provider(.quickFill("ollama")))
        m.setup(.provider(.model("local-model")))
        m.setup(.provider(.saveServer))
        XCTAssertEqual(cli.ops("probe").last?["kind"] as? String, "local")
        let section = cli.ops("apply").last?["server"] as? [String: Any]
        XCTAssertEqual(section?["name"] as? String, "Ollama")
        XCTAssertEqual(section?["activate"] as? Bool, true)
        XCTAssertNil(section?["api_key"])
        XCTAssertEqual(m.settings.providers.sheet?.saved, true)
        m.setup(.provider(.close))
        XCTAssertEqual(m.setup.name, "done")
    }

    func testSetupKeepsKeyErrorsAndRetriesOnlyTheReadAfterConfirmation() {
        let cli = CLI()
        let m = keyPage(cli)
        cli.answers["probe"] = { _ in ["ok": false, "reason": "HTTP 401"] }
        m.setup(.provider(.saveOpenRouter))
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertEqual(m.settings.providers.sheet?.status, "refused")
        XCTAssertTrue(cli.ops("apply").isEmpty)
        cli.answers["probe"] = { _ in ["ok": true] }
        cli.answers["apply"] = { _ in ["ok": false, "error": ["code": "could_not_save", "message": "fixture refusal"]] }
        m.setup(.provider(.saveOpenRouter))
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertEqual(m.settings.providers.sheet?.status, "save_failed")
        XCTAssertNil(m.settingsForWindow.providers.notice)
        XCTAssertNil(m.settingsForWindow.providers.noticeMessage)
        cli.answers["apply"] = { _ in ["ok": true] }
        cli.answers["status"] = { _ in nil }
        m.setup(.provider(.saveOpenRouter))
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertEqual(m.settings.providers.sheet?.readBack, "failed")
        XCTAssertEqual(m.settings.providers.sheet?.key, "")
        cli.answers["status"] = nil
        cli.status = Self.status(rows: true, active: "openrouter")
        m.setup(.provider(.refresh))
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertEqual(cli.ops("apply").count, 2)
        m.setup(.provider(.choose(.openrouter)))
        XCTAssertEqual(m.setup.name, "done")
        m.settings(.pane(.providers))
        XCTAssertEqual(m.settingsForWindow.providers.status?.openRouter?.inUse, true)
        XCTAssertNil(m.settingsForWindow.providers.notice)
        XCTAssertNil(m.settingsForWindow.providers.noticeMessage)
    }

    func testRelaunchedSetupRecoversARefusalAndRetriesWithoutAStaleSettingsNotice() throws {
        let first = CLI()
        first.answers["probe"] = { _ in ["ok": true] }
        first.hold = ["apply"]
        do {
            let m = keyPage(first)
            m.setup(.provider(.saveOpenRouter))
        }
        let id = try XCTUnwrap(first.ops("apply").first?["request_id"] as? String)
        XCTAssertEqual(openRows().first?.id, id)
        XCTAssertEqual(openRows().first?.fromSetup, true)

        let cli = CLI()
        cli.answers["result"] = { _ in ["ok": true, "state": "refused", "message": "fixture refusal"] }
        let reopened = model(cli)
        reopened.beginProviderSetup()
        XCTAssertEqual(cli.ops("result").first?["request_id"] as? String, id)
        XCTAssertTrue(cli.ops("apply").isEmpty)
        XCTAssertTrue(openRows().isEmpty)
        XCTAssertEqual(reopened.settings.providers.sheet?.status, "save_failed")
        XCTAssertNil(reopened.settingsForWindow.providers.notice)
        cli.answers["probe"] = { _ in ["ok": true] }
        cli.answers["apply"] = { [weak cli] _ in
            cli?.status = Self.status(rows: true, active: "openrouter")
            return ["ok": true]
        }
        reopened.setup(.provider(.key("retry-fixture")))
        reopened.setup(.provider(.saveOpenRouter))
        XCTAssertEqual(cli.ops("apply").count, 1)
        XCTAssertNotEqual(try XCTUnwrap(cli.ops("apply").first?["request_id"] as? String), id)
        XCTAssertEqual(reopened.setup, .provider(.choose))
        reopened.setup(.provider(.choose(.openrouter)))
        XCTAssertEqual(reopened.setup.name, "done")
        reopened.settings(.pane(.providers))
        XCTAssertEqual(reopened.settingsForWindow.providers.status?.openRouter?.inUse, true)
        XCTAssertNil(reopened.settingsForWindow.providers.notice)
        XCTAssertNil(reopened.settingsForWindow.providers.noticeMessage)
    }

    func testSetupDoesNotSuppressARecoveredSettingsRefusal() throws {
        let cli = CLI()
        let m = model(cli)
        let request = ProviderRequest(id: "mac-settings", what: "openrouter", sent: Date(), row: "openrouter", fromSetup: false)
        XCTAssertTrue(ProviderRequestsFile.write([request], m.providerRequestsFile))
        cli.answers["result"] = { _ in ["ok": true, "state": "refused", "code": "invalid_value", "message": "settings refusal"] }
        m.beginProviderSetup()
        XCTAssertNil(m.settings.providers.sheet?.status)
        XCTAssertEqual(m.settingsForWindow.providers.notice, "refused:invalid_value")
        XCTAssertEqual(m.settingsForWindow.providers.noticeMessage, "settings refusal")
    }

    func testUnconfirmedSetupSaveChecksStatusOnDoneWithoutRepeatingTheSave() {
        let cli = CLI()
        let m = keyPage(cli)
        cli.answers["probe"] = { _ in ["ok": true] }
        cli.answers["apply"] = { _ in ["ok": true, "state": "uncertain"] }
        m.setup(.provider(.saveOpenRouter))
        XCTAssertEqual(m.settings.providers.sheet?.status, "not_confirmed")
        XCTAssertEqual(m.settings.providers.sheet?.ended, true)
        let reads = cli.ops("status").count
        cli.status = Self.status(rows: true, active: "openrouter")
        m.setup(.provider(.close))
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertEqual(cli.ops("status").count, reads + 1)
        XCTAssertEqual(m.settings.providers.status?.openRouter?.inUse, true)
        XCTAssertEqual(cli.ops("apply").count, 1)
        XCTAssertNil(m.settings.providers.notice)
    }

    func testLateAutomaticResultCannotEndANewerSetupKeyForm() throws {
        for lateState in ["uncertain", "unknown"] {
            let cli = CLI()
            let m = keyPage(cli)
            cli.answers["probe"] = { _ in ["ok": true] }
            cli.hold = ["result"]
            m.setup(.provider(.saveOpenRouter))
            let first = try XCTUnwrap(cli.held.popLast())
            first.reply(nil)
            let automatic = try XCTUnwrap(cli.held.popLast())
            let id = try XCTUnwrap(m.settings.providers.sheet?.pendingRequest)
            XCTAssertEqual(automatic.body["request_id"] as? String, id)

            cli.hold = []
            cli.answers["result"] = { _ in ["ok": true, "state": "uncertain"] }
            m.setup(.provider(.checkSaved))
            XCTAssertEqual(cli.ops("result").last?["request_id"] as? String, id)
            XCTAssertEqual(m.settings.providers.sheet?.ended, true)
            XCTAssertTrue(openRows().isEmpty)
            m.setup(.provider(.close))
            XCTAssertFalse(m.providerChangeBlocked)
            XCTAssertNil(m.settings.providers.status?.openRouter)
            m.setup(.provider(.key("new-fixture")))
            let newer = try XCTUnwrap(m.settings.providers.sheet)
            XCTAssertEqual(newer.key, "new-fixture")
            XCTAssertFalse(newer.ended)

            automatic.reply(["ok": true, "state": lateState])
            XCTAssertEqual(m.setup, .provider(.key))
            XCTAssertEqual(m.settings.providers.sheet, newer)
            XCTAssertFalse(m.providerChangeBlocked)
            XCTAssertEqual(cli.ops("apply").count, 1)
            XCTAssertNil(m.settingsForWindow.providers.notice)
        }
    }

    func testSetupLostSaveUsesItsJournalAndCannotBeSkippedOrResubmitted() throws {
        let cli = CLI()
        let m = keyPage(cli)
        cli.answers["probe"] = { _ in ["ok": true] }
        m.setup(.provider(.saveOpenRouter))
        let id = try XCTUnwrap(openRows().first?.id)
        XCTAssertEqual(m.settings.providers.sheet?.pendingRequest, id)
        m.setup(.back)
        m.setup(.skipOpenRouter)
        m.setup(.provider(.saveOpenRouter))
        XCTAssertEqual(m.setup, .provider(.key))
        cli.answers["result"] = { _ in ["ok": true, "state": "applied"] }
        cli.status = Self.status(rows: true, active: "openrouter")
        m.setup(.provider(.checkSaved))
        XCTAssertEqual(cli.ops("result").last?["request_id"] as? String, id)
        XCTAssertEqual(cli.ops("apply").count, 1)
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertTrue(openRows().isEmpty)
    }

    func testUnreadableJournalAllowsWarnedDeferralWithoutChangingProvidersOrTheRecord() throws {
        let cli = CLI()
        let m = model(cli)
        let damaged = Data("not json".utf8)
        try damaged.write(to: m.providerRequestsFile)
        m.beginProviderSetup()
        XCTAssertTrue(m.settings.providers.canDeferProviderSetup)
        XCTAssertTrue(m.providerChangeBlocked)
        m.setup(.provider(.refresh))
        XCTAssertEqual(m.setup, .provider(.key))
        XCTAssertEqual(cli.ops("status").count, 2)
        XCTAssertTrue(m.settings.providers.canDeferProviderSetup)
        m.setup(.provider(.key("fixture-key")))
        m.setup(.provider(.saveOpenRouter))
        m.setup(.deferProviderSetup)
        XCTAssertEqual(m.setup.name, "done")
        XCTAssertNil(m.settings.providers.sheet)
        m.settings(.pane(.providers))
        XCTAssertTrue(m.settingsForWindow.providers.journalUnreadable)
        XCTAssertTrue(m.providerChangeBlocked)
        m.settings(.provider(.add))
        XCTAssertNil(m.settingsForWindow.providers.sheet)
        XCTAssertTrue(cli.calls.allSatisfy { $0.operation == "status" })
        XCTAssertEqual(try Data(contentsOf: m.providerRequestsFile), damaged)
    }

    func testDeferralRechecksTheJournalAndKeepsARecoveredOpenRequest() throws {
        let cli = CLI()
        let m = model(cli)
        try Data("not json".utf8).write(to: m.providerRequestsFile)
        m.beginProviderSetup(choosing: true)
        XCTAssertTrue(m.settings.providers.canDeferProviderSetup)
        let request = ProviderRequest(id: "mac-earlier", what: "openrouter", sent: Date(), row: "openrouter")
        XCTAssertTrue(ProviderRequestsFile.write([request], m.providerRequestsFile))
        m.setup(.deferProviderSetup)
        XCTAssertFalse(m.settings.providers.canDeferProviderSetup)
        XCTAssertEqual(cli.ops("result").last?["request_id"] as? String, request.id)
        m.setup(.deferProviderSetup)
        m.setup(.provider(.choose(.chatgpt)))
        XCTAssertEqual(m.setup, .provider(.choose))
        XCTAssertTrue(m.providerChangeBlocked)
        XCTAssertEqual(openRows().map(\.id), [request.id])
        XCTAssertTrue(cli.ops("apply").isEmpty)
    }

    func testSetupSheetIgnoresSettingsAndAnAbandonedSignIn() throws {
        let cli = CLI()
        let m = keyPage(cli)
        XCTAssertNil(m.settingsForWindow.providers.sheet)
        m.settings(.closed)
        m.settings(.provider(.close))
        XCTAssertEqual(m.settings.providers.sheet?.key, "fixture-key")
        m.setupWindow(visible: false)
        XCTAssertEqual(m.settings.providers.sheet?.key, "")
        m.setupWindow(visible: true)
        m.setup(.skipOpenRouter)
        m.setup(.next)
        m.setup(.provider(.choose(.chatgpt)))
        cli.hold = ["subscription"]
        m.setup(.provider(.signIn))
        let start = try XCTUnwrap(cli.held.first)
        m.setupWindow(visible: false)
        m.setupWindow(visible: true)
        m.setup(.provider(.choose(.server)))
        start.reply(["owner": "daemon", "state": "done", "outcome": "signed_in"])
        XCTAssertEqual(m.settings.providers.sheet?.page, .server)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.attempt, 0)
    }

    func testUnconfirmedSetupSignInChecksFailedStatusBeforeOfferingAnotherAttempt() throws {
        let cli = CLI()
        let m = model(cli)
        m.beginProviderSetup(choosing: true)
        m.setup(.provider(.choose(.chatgpt)))
        cli.answers["subscription"] = { _ in ["owner": "daemon", "state": "failed", "outcome": "error"] }
        cli.answers["status"] = { _ in nil }
        m.setup(.provider(.signIn))
        let ended = try XCTUnwrap(m.settings.providers.sheet?.signIn)
        XCTAssertEqual(ended.phase, "ended")
        XCTAssertEqual(ended.outcome, "error")
        XCTAssertTrue(m.settings.providers.readFailed)
        XCTAssertEqual(m.settings.providers.setupSignInRetry, .refresh)
        let reads = cli.ops("status").count
        m.setup(.provider(try XCTUnwrap(m.settings.providers.setupSignInRetry)))
        XCTAssertEqual(cli.ops("status").count, reads + 1)
        XCTAssertEqual(m.settings.providers.setupSignInRetry, .refresh)
        XCTAssertEqual(m.settings.providers.sheet?.signIn, ended)
        XCTAssertEqual(cli.ops("subscription").count, 1)

        cli.hold = ["status"]
        m.setup(.provider(try XCTUnwrap(m.settings.providers.setupSignInRetry)))
        let check = try XCTUnwrap(cli.held.popLast())
        XCTAssertEqual(m.settings.providers.setupSignInRetry, .refresh)
        check.reply(Self.status())
        XCTAssertEqual(m.settings.providers.setupSignInRetry, .signIn)
        XCTAssertEqual(m.settings.providers.sheet?.signIn, ended)
        cli.hold = ["subscription"]
        m.setup(.provider(try XCTUnwrap(m.settings.providers.setupSignInRetry)))
        XCTAssertEqual(cli.ops("subscription").count, 2)
        XCTAssertEqual(cli.ops("subscription").last?["action"] as? String, "siwc_start")
        XCTAssertNotEqual(m.settings.providers.sheet?.signIn.attempt, ended.attempt)
        XCTAssertEqual(m.settings.providers.sheet?.signIn.phase, "starting")
    }

    func testChatGPTSetupRecoveryGivesActionsWithoutReferringToTheSettingsList() throws {
        for lang in [Lang.en, .it] {
            let l = L(lang)
            let list = lang == .en ? "list" : "elenco"
            for (state, outcome) in [("failed", "error"), ("unknown", "still_running")] {
                let setup = try XCTUnwrap(SignIn.sentence(state: state, outcome: outcome, l: l, inSetup: true))
                let settings = try XCTUnwrap(SignIn.sentence(state: state, outcome: outcome, l: l))
                XCTAssertFalse(setup.success)
                XCTAssertEqual(setup.again, outcome == "error")
                XCTAssertFalse(setup.text.contains(list))
                XCTAssertTrue(settings.text.contains(list))
                if outcome == "error" {
                    XCTAssertTrue(setup.text.contains(lang == .en ? "Sign in again" : "Accedi di nuovo"))
                    XCTAssertTrue(setup.text.contains(lang == .en ? "Done" : "Fine"))
                    let blocked = try XCTUnwrap(SignIn.sentence(state: state, outcome: outcome, l: l, inSetup: true,
                                                               needsProviderCheck: true))
                    XCTAssertTrue(blocked.again)
                    XCTAssertTrue(blocked.text.contains(lang == .en ? "Check again" : "Controlla di nuovo"))
                    XCTAssertTrue(blocked.text.contains(lang == .en ? "Done" : "Fine"))
                    XCTAssertFalse(blocked.text.contains(lang == .en ? "Sign in again" : "Accedi di nuovo"))
                    XCTAssertFalse(blocked.text.contains(list))
                } else {
                    XCTAssertTrue(setup.text.contains(lang == .en ? "expire at {t}" : "scadere alle {t}"))
                }
            }
        }
    }

    func testProviderSetupCopyAndScreensInBothLanguages() {
        let en = L(.en), it = L(.it)
        XCTAssertEqual(en.openRouterKeyTitle, "OpenRouter API key")
        XCTAssertEqual(it.openRouterKeyTitle, "Chiave API di OpenRouter")
        XCTAssertTrue(en.openRouterMedia.contains("transcribe voice notes, generate images"))
        XCTAssertTrue(it.openRouterMedia.contains("trascrivere le note vocali, generare immagini"))
        XCTAssertEqual(en.skipKey, "Skip for now")
        XCTAssertEqual(it.skipKey, "Salta per ora")
        XCTAssertTrue(en.skipKeyWarning.contains("Settings → Providers"))
        XCTAssertTrue(it.skipKeyWarning.contains("Impostazioni → Fornitori"))
        XCTAssertTrue(en.providerJournalWarning.contains("Settings → Providers"))
        XCTAssertTrue(it.providerJournalWarning.contains("Impostazioni → Fornitori"))
        XCTAssertTrue(en.providerCheckFailed.contains("Try again"))
        XCTAssertTrue(it.providerCheckFailed.contains("Riprova"))
        XCTAssertEqual(en.providerQuestion, "Which provider?")
        XCTAssertEqual(it.providerQuestion, "Quale fornitore?")
        XCTAssertTrue(en.setupSaveUnconfirmed.contains("Done to check the provider settings again"))
        XCTAssertTrue(it.setupSaveUnconfirmed.contains("Fine per ricontrollare le impostazioni del fornitore"))
        XCTAssertFalse(en.setupSaveUnconfirmed.contains("list"))
        XCTAssertFalse(it.setupSaveUnconfirmed.contains("elenco"))
        let shots = Screenshots.all.filter { $0.name.hasPrefix("setup-03") && ($0.name.contains("openrouter") || $0.name.contains("provider")) }
        XCTAssertEqual(shots.count, 9)
        for shot in shots {
            XCTAssertEqual(shot.size, Theme.setupSize)
            for lang in Lang.allCases { _ = shot.view(lang) }
        }
    }
}
