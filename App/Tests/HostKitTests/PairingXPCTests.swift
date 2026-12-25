import XCTest
import Darwin
@testable import HostKit
import StarterCore

/// Beta B design §6.1: pairing from the app, switched back on, each rule tested through a real XPC connection: the
/// starter's own `HostService` on an anonymous listener, the lab's driver behind it, the stand-in CLI as the pairing
/// child. Each test is its own little Mac (see `Lab`); nothing outside it is touched.
final class PairingXPCTests: LabCase {
    var listener: NSXPCListener?
    var connection: NSXPCConnection?
    /// Kept here: the listener does not retain its delegate.
    var service: HostService?
    private var beats: DispatchSourceTimer?

    func connect() {
        let service = HostService(driver: lab.driver, peerRequirement: nil)
        let l = NSXPCListener.anonymous()
        l.delegate = service
        l.resume()
        let c = NSXPCConnection(listenerEndpoint: l.endpoint)
        c.remoteObjectInterface = NSXPCInterface(with: HostXPC.self)
        c.resume()
        listener = l
        connection = c
        self.service = service
        addTeardownBlock { [weak self] in self?.stopHeartbeats(); c.invalidate(); l.invalidate() }
    }

    /// One request through the connection, as the app sends it; nil when no reply came within `limit`.
    func send(_ r: HostRequest, limit: Double = 15) -> HostReply? {
        guard let c = connection else { return nil }
        let done = DispatchSemaphore(value: 0)
        let box = ReplyBox()
        let proxy = c.remoteObjectProxyWithErrorHandler { _ in done.signal() } as! HostXPC
        proxy.request(HostXPCCodec.encode(r)) { data in box.set(HostXPCCodec.decodeReply(data)); done.signal() }
        _ = done.wait(timeout: .now() + limit)
        return box.value
    }

    /// What the window does while it is open: `pairingAlive(id)` every 2 s, without waiting for the replies.
    func startHeartbeats(_ id: String) {
        guard let c = connection else { return }
        let proxy = c.remoteObjectProxyWithErrorHandler { _ in } as! HostXPC
        let t = DispatchSource.makeTimerSource(queue: .global())
        t.schedule(deadline: .now(), repeating: 2)
        t.setEventHandler { proxy.request(HostXPCCodec.encode(HostRequest.pairingAlive(id: id))) { _ in } }
        t.resume()
        beats = t
    }

    func stopHeartbeats() { beats?.cancel(); beats = nil }

    func setUpPairing(phoneIDs: [String] = [], unreadable: Bool = false) {
        lab.temper(["phone_switch_saved": true, "telegram_bot": nil, "phone_ids": phoneIDs, "phones_unreadable": unreadable, "ready_delay": 0.5])
        lab.adopt()
        _ = IntentFile.write(lab.data, desired: .stopped, operation: "off", expectedCounter: nil, now: 1)
        connect()
    }

    /// `beginPairing` through XPC: its reply carries the operation id, before anything was launched.
    func begin() -> String? {
        guard let reply = send(.beginPairing(instance: nil)) else { XCTFail("no reply to beginPairing"); return nil }
        XCTAssertEqual(reply.code, "recorded")
        guard let id = reply.snapshot?.pending?.id else { XCTFail("the reply carries no operation id"); return nil }
        XCTAssertEqual(reply.snapshot?.pending?.acknowledged, false)
        XCTAssertNil(lab.launch, "nothing is launched before the app acknowledges")
        return id
    }

    // MARK: item 1, the acknowledgement

    func testNothingIsLaunchedUntilTheAppsFirstHeartbeatAndWithoutItTheStartEnds() throws {
        setUpPairing()
        guard let id = begin() else { return }
        // Passes for 3 s with no heartbeat: still nothing launched.
        let until = Date().addingTimeInterval(3)
        while Date() < until { lab.tick(); usleep(200_000) }
        XCTAssertNil(lab.launch)
        XCTAssertEqual(lab.pending.value?.acknowledged, false)
        // No acknowledgement at all (the reply was lost, or the window never opened): the start ends, nothing launched.
        lab.until("the unacknowledged start ends", 12) { $0.pending == nil }
        XCTAssertNil(lab.launch)
        XCTAssertEqual(lab.pending, .absent)
        _ = id
    }

    func testTheFirstHeartbeatAcknowledgesAndTheStartGoesOn() throws {
        setUpPairing()
        guard let id = begin() else { return }
        startHeartbeats(id)
        lab.until("acknowledged and launched") { $0.pending?.acknowledged == true && $0.launch?.phase == "running" }
        lab.until("the code phase with its baseline") { $0.pending?.phase == "code" && $0.pending?.baselineTaken == true }
        XCTAssertEqual(lab.pending.value?.phoneBaseline, [])
    }

    /// A heartbeat queued from an earlier start never acknowledges a new one.
    func testAnOldHeartbeatDoesNotAcknowledgeANewStart() throws {
        setUpPairing()
        guard let first = begin() else { return }
        lab.until("the first start ends unacknowledged", 12) { $0.pending == nil }
        guard let second = begin() else { return }
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(send(.pairingAlive(id: first))?.code, "ok")
        lab.tick()
        XCTAssertEqual(lab.pending.value?.acknowledged, false)
        XCTAssertNil(lab.launch)
    }

    /// Item 1 on the other entry point: "Pair an iPhone instead", on a Telegram session that was not finished, replies
    /// with the new operation's id before anything is launched, and waits for its acknowledgement as `beginPairing` does.
    func testPairInsteadRepliesWithTheNewIdBeforeAnyLaunch() throws {
        setUpPairing()
        guard let telegram = send(.beginTelegram(instance: nil, intentCounter: lab.intent.value?.counter)) else { return XCTFail("no reply to beginTelegram") }
        XCTAssertEqual(telegram.code, "recorded")
        guard let session = telegram.snapshot?.pending?.id else { return XCTFail("no Telegram session") }
        XCTAssertEqual(lab.pending.value?.kind, .telegram)
        XCTAssertEqual(lab.pending.value?.phase, .session)
        guard let reply = send(.pairInstead(id: session)) else { return XCTFail("no reply to pairInstead") }
        XCTAssertEqual(reply.code, "recorded")
        guard let id = reply.snapshot?.pending?.id else { return XCTFail("the reply carries no operation id") }
        XCTAssertNotEqual(id, session)
        XCTAssertEqual(reply.snapshot?.pending?.kind, "pairing")
        XCTAssertEqual(reply.snapshot?.pending?.acknowledged, false)
        XCTAssertNil(lab.launch, "nothing is launched before the app acknowledges")
        for _ in 0..<5 { lab.tick() }
        XCTAssertNil(lab.launch)
        startHeartbeats(id)
        lab.until("the pairing child is ready") { $0.pending?.phase == "code" }
        XCTAssertEqual(lab.pending.value?.acknowledged, true)
        stopHeartbeats()
    }

    /// A Briglia that knows other assistants, started to connect a phone and waiting for one.
    private func startedForAPhone(_ script: ExtrasDriverTests.Script) throws -> (id: String, process: ProcessIdentity)? {
        lab.config.expectedDataRoot = lab.data.url.path
        lab.config.standardFolders = false
        lab.config.runnerParent = { true }
        lab.config.runnerPin = { UpdateIdentity.cdhash($0) }
        lab.config.extraEnvironment["BRIGLIA_INSTANCE_ID"] = String(repeating: "7", count: 32)
        lab.newStarter()
        lab.driver.runnerCapabilities = { _ in ["unified_updates"] }
        lab.driver.beforeRunner = { [weak lab = self.lab] action in
            if let lab { script.prepare(action, in: lab) }
        }
        setUpPairing()
        lab.temper(["runner_parent": Int(getpid()), "unified_updates": true, "updates": ["generation": 4],
                    "runner_facts": ["registry": false, "supervisor": false, "runner_api": 1, "has_extras": false] as [String: Any]])
        guard let id = begin() else { return nil }
        startHeartbeats(id)
        lab.until("the code phase with its baseline") { $0.pending?.phase == "code" && $0.pending?.baselineTaken == true }
        let process = try XCTUnwrap(lab.launch?.process)
        XCTAssertEqual(Proc.environment(of: process.pid)?["BRIGLIA_HOST_FEATURES"], "unified_updates,host_api_max=1,runner_v1")
        return (id, process)
    }

    /// The start made to connect a phone goes on as it is: no restart, and it runs other assistants from then on.
    func testAfterPairingTheSameBrigliaGoesOnAndRunsOtherAssistants() throws {
        let script = ExtrasDriverTests.Script()
        guard let (_, process) = try startedForAPhone(script) else { return }
        func reports() throws -> Int {
            let data = try lab.driver.queue.sync { try Data(contentsOf: self.lab.data.url.appendingPathComponent("fake.json")) }
            let state = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return (state?["update_requests"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "host_updates_report" }.count
        }
        for _ in 0..<5 { lab.tick() }
        let before = try reports()
        XCTAssertGreaterThan(before, 0)
        lab.driver.queue.sync { self.lab.temper(["phones": ["iPhone"], "phone_ids": ["new"]]) }
        lab.until("On is decided") { $0.view == "running" && $0.pending == nil }
        stopHeartbeats()
        for _ in 0..<5 { lab.tick() }
        XCTAssertEqual(try reports(), before + 1, "the phone is told to ask for the assistants again, once")
        XCTAssertEqual(lab.pending, .absent)
        XCTAssertTrue(lab.driver.queue.sync { script.calls.isEmpty })
        lab.driver.queue.sync { self.lab.temper(["runner_facts": script.facts]) }
        lab.until("another assistant", 120) { $0.extras?.rows.first?.canRetry == true }
        XCTAssertEqual(lab.driver.queue.sync { script.calls.filter { $0 == .start }.count }, 1)
        XCTAssertEqual(lab.launch?.process, process)
        XCTAssertEqual(lab.pending, .absent)
    }

    // MARK: item 2, a withdrawal counts from its arrival

    func testAWithdrawalArrivingWhileTheQueueIsBusyStopsTheLaunchAtItsLastLook() throws {
        setUpPairing()
        guard let id = begin() else { return }
        startHeartbeats(id)
        // At the launch's last look, the window is closed: its cancel arrives while the queue is busy with that launch.
        lab.driver.beforeResume = { [weak self] in
            guard let self else { return }
            self.stopHeartbeats()
            let c = self.connection!
            let proxy = c.remoteObjectProxyWithErrorHandler { _ in } as! HostXPC
            proxy.request(HostXPCCodec.encode(HostRequest.cancel(id: id))) { _ in }
            // The cancel is noted as it arrives (the queue is busy with this very launch).
            let deadline = Date().addingTimeInterval(3)
            while !self.lab.driver.isWithdrawn(id), Date() < deadline { usleep(20_000) }
        }
        lab.until("the start ends without the child running", 20) { $0.pending == nil }
        lab.driver.beforeResume = nil
        if let launch = lab.launch { XCTAssertTrue(launch.neverRan, "the child was killed before it ran") }
        XCTAssertNotEqual(lab.intent.value?.desired, .running)
    }

    func testAWithdrawalIsSeenBeforeItsRequestIsHandled() throws {
        setUpPairing()
        guard let id = begin() else { return }
        // The queue is busy: the cancel's own handling waits, its arrival does not.
        let blocked = DispatchSemaphore(value: 0)
        lab.driver.queue.async { _ = blocked.wait(timeout: .now() + 5) }
        let c = connection!
        let proxy = c.remoteObjectProxyWithErrorHandler { _ in } as! HostXPC
        proxy.request(HostXPCCodec.encode(HostRequest.cancel(id: id))) { _ in }
        let deadline = Date().addingTimeInterval(3)
        while !lab.driver.isWithdrawn(id), Date() < deadline { usleep(20_000) }
        XCTAssertTrue(lab.driver.isWithdrawn(id))
        blocked.signal()
        lab.until("cancelled", 12) { $0.pending == nil }
        XCTAssertNil(lab.launch)
    }

    /// A withdrawal is stored as it arrives: a starter that dies before its queue wrote the cancel leaves it to the next.
    func testAWithdrawalOutlivesTheStarterItArrivedAt() throws {
        setUpPairing()
        guard let id = begin() else { return }
        let blocked = DispatchSemaphore(value: 0)
        let queueTimeout = StampBox()
        lab.driver.queue.async {
            if blocked.wait(timeout: .now() + 5) == .timedOut { queueTimeout.set(Date()) }
        }
        let proxy = connection!.remoteObjectProxyWithErrorHandler { _ in } as! HostXPC
        proxy.request(HostXPCCodec.encode(HostRequest.cancel(id: id))) { _ in }
        let deadline = Date().addingTimeInterval(3)
        while !lab.driver.isWithdrawn(id), Date() < deadline { usleep(20_000) }
        XCTAssertTrue(lab.driver.isWithdrawn(id), "the old starter saw the withdrawal")
        // The in-memory flag is set before the write. The next starter can only see the file.
        while Date() < deadline, JSONFile.read([String].self, at: lab.config.paths.withdrawn).value != [id] {
            usleep(20_000)
        }
        XCTAssertEqual(JSONFile.read([String].self, at: lab.config.paths.withdrawn).value, [id])
        // The starter "dies" here: a new one over the same support folder.
        lab.newStarter()
        XCTAssertTrue(lab.driver.isWithdrawn(id), "the new starter knows the withdrawal")
        XCTAssertNil(queueTimeout.value, "the old queue stayed blocked through the new starter's check")
        blocked.signal()
        lab.until("ended", 12) { $0.pending == nil }
        XCTAssertNil(lab.launch)
    }

    // MARK: item 4, a new phone is a new phone id

    func testAMacWithAPairedPhoneIsPromotedOnlyByANewOne() throws {
        setUpPairing(phoneIDs: ["old"])
        guard let id = begin() else { return }
        startHeartbeats(id)
        lab.until("the baseline is taken") { $0.pending?.baselineTaken == true }
        XCTAssertEqual(lab.pending.value?.phoneBaseline, ["old"])
        // The phone the Mac had already: no promotion.
        for _ in 0..<10 { lab.tick(); usleep(100_000) }
        XCTAssertNotEqual(lab.intent.value?.desired, .running)
        // A new phone pairs: promoted, and the child is the ordinary start.
        lab.temper(["phone_ids": ["old", "new"]])
        lab.until("promoted") { $0.pending == nil && $0.view == "running" }
        XCTAssertEqual(lab.intent.value?.desired, .running)
        XCTAssertEqual(lab.launch?.purpose, .ordinary)
        stopHeartbeats()
    }

    /// Item 2 at the promotion: a withdrawal that arrives after the pass looked (so its rules decided to promote) is
    /// still seen by the promotion's write, under the intent's lock, and the write is refused.
    func testAWithdrawalArrivingAfterThePassLookedRefusesThePromotionUnderTheIntentLock() throws {
        setUpPairing(phoneIDs: ["old"])
        guard let id = begin() else { return }
        startHeartbeats(id)
        lab.until("the baseline is taken") { $0.pending?.baselineTaken == true }
        // The window's cancel arrives between the pass's look and its effects; the pass sees a new phone (the phone and
        // the arming together, with no pass in between).
        let driver = lab.driver
        let armed = StampBox()
        driver.queue.sync { driver.afterLook = { if armed.started, !driver.isWithdrawn(id) { driver.noteWithdrawn(id) } } }
        driver.queue.sync { lab.temper(["phone_ids": ["old", "new"]]); armed.started = true }
        lab.tick()
        driver.queue.sync { driver.afterLook = nil }
        XCTAssertTrue(driver.isWithdrawn(id))
        XCTAssertNotEqual(lab.intent.value?.desired, .running, "the promotion's write was refused under the intent's lock")
        stopHeartbeats()
        lab.until("ended", 12) { $0.pending == nil }
        XCTAssertNotEqual(lab.intent.value?.desired, .running)
    }

    // MARK: implementation review round 1

    /// Finding 1: a withdrawal that arrives after the pass looked, before the hand-over's `quit` goes out, stops it: the
    /// Briglia in Terminal receives no `quit` and keeps running.
    func testAWithdrawalAfterThePassLookedStopsTheHandoverQuit() throws {
        setUpPairing()
        let terminal = try lab.startOutside()
        let seen = lab.until("the Briglia in Terminal answers") { $0.owner != nil }
        guard let instance = seen.owner?.instanceID else { return XCTFail("no owner") }
        guard let reply = send(.beginPairing(instance: instance)) else { return XCTFail("no reply") }
        XCTAssertEqual(reply.code, "recorded")
        guard let id = reply.snapshot?.pending?.id else { return XCTFail("no operation id") }
        XCTAssertEqual(lab.pending.value?.phase, .handover)
        // The window's cancel arrives right after the look of the pass that sends the `quit` (its attempt is recorded,
        // undecided: that pass sends it).
        let driver = lab.driver
        let lab = self.lab!
        driver.queue.sync { driver.afterLook = {
            guard !driver.isWithdrawn(id), let p = lab.pending.value, p.id == id, p.attempt != nil, p.attempt?.decision == nil else { return }
            driver.noteWithdrawn(id)
        } }
        startHeartbeats(id)
        lab.until("withdrawn", 15) { _ in driver.isWithdrawn(id) }
        driver.queue.sync { driver.afterLook = nil }
        stopHeartbeats()
        lab.until("the hand-over is cleared", 20) { $0.pending == nil }
        usleep(800_000)                                            // the stand-in leaves 0.3 s after accepting a quit
        XCTAssertTrue(terminal.isRunning, "no quit reached the Briglia in Terminal")
        XCTAssertNil(lab.launch, "nothing was launched")
    }

    /// Finding 2: the window's heartbeat expires between the pass's look (which saw a new phone) and the promotion's
    /// write: the write is refused, and the start ends by the window's silence.
    func testAHeartbeatThatExpiresBeforeThePromotionsWriteRefusesIt() throws {
        setUpPairing(phoneIDs: ["old"])
        guard let id = begin() else { return }
        startHeartbeats(id)
        lab.until("the baseline is taken") { $0.pending?.baselineTaken == true }
        let driver = lab.driver
        let armed = StampBox()
        driver.queue.sync { driver.afterLook = { [weak self] in
            guard armed.started, driver.heartbeatAge(id).map({ $0 < 10 }) == true else { return }
            self?.stopHeartbeats()
            driver.ageHeartbeat(id, by: 11)                         // the window went silent meanwhile
        } }
        // The new phone and the arming together, with no pass in between: the next pass sees the phone and the window alive.
        driver.queue.sync { lab.temper(["phone_ids": ["old", "new"]]); armed.started = true }
        lab.tick()
        driver.queue.sync { driver.afterLook = nil }
        XCTAssertNotEqual(lab.intent.value?.desired, .running, "the promotion's write was refused: the window is silent")
        lab.until("ended", 30) { $0.pending == nil }
        XCTAssertNotEqual(lab.intent.value?.desired, .running)
    }

    /// Finding 3: a withdrawal that arrives after the launch's last check waits for the resume (one ordering point), and
    /// then ends the child; the same at the promotion's write, where it is ordered after the promotion.
    func testAWithdrawalDuringTheLastStepIsOrderedAfterIt() throws {
        setUpPairing()
        guard let id = begin() else { return }
        let driver = lab.driver
        let returned = StampBox()
        driver.queue.sync { driver.afterLastCheck = {
            guard returned.value == nil, !returned.started else { return }
            returned.started = true
            Thread.detachNewThread { driver.noteWithdrawn(id); returned.set(Date()) }
            usleep(300_000)
            returned.duringStep = returned.value
        } }
        startHeartbeats(id)
        lab.until("the child was let run", 20) { _ in self.lab.launch?.phase == .running }
        driver.queue.sync { driver.afterLastCheck = nil }
        XCTAssertNil(returned.duringStep, "the withdrawal waited for the resume")
        lab.until("the withdrawn start ends", 30) { $0.pending == nil }
        stopHeartbeats()
        XCTAssertNotNil(returned.value)
        XCTAssertNotEqual(lab.intent.value?.desired, .running)
    }

    func testAWithdrawalDuringThePromotionsWriteIsOrderedAfterIt() throws {
        setUpPairing(phoneIDs: ["old"])
        guard let id = begin() else { return }
        startHeartbeats(id)
        lab.until("the baseline is taken") { $0.pending?.baselineTaken == true }
        let driver = lab.driver
        let returned = StampBox()
        driver.queue.sync { driver.afterLastCheck = {
            guard !returned.started else { return }
            returned.started = true
            Thread.detachNewThread { driver.noteWithdrawn(id); returned.set(Date()) }
            usleep(300_000)
            returned.duringStep = returned.value
        } }
        lab.temper(["phone_ids": ["old", "new"]])
        lab.until("promoted", 20) { _ in self.lab.intent.value?.desired == .running }
        driver.queue.sync { driver.afterLastCheck = nil }
        stopHeartbeats()
        XCTAssertTrue(returned.started)
        XCTAssertNil(returned.duringStep, "the withdrawal waited for the write")
        // Ordered after the promotion: the start is the ordinary one now, as for a cancel that arrives just after.
        lab.until("running", 20) { $0.pending == nil && $0.view == "running" }
    }

    /// Finding 4: withdrawals that cannot be stored are not lost. A failed store is tried again; stored withdrawals that
    /// cannot be read make every pairing start count as withdrawn: a restarted starter does not promote an acknowledged
    /// start with a baseline, even with a new phone and the window's heartbeats going on.
    func testAWithdrawalThatCouldNotBeStoredIsNotLostOnRestart() throws {
        setUpPairing(phoneIDs: ["old"])
        guard let id = begin() else { return }
        startHeartbeats(id)
        lab.until("the baseline is taken") { $0.pending?.baselineTaken == true }
        // The store cannot be written: a folder stands where it goes (and it cannot be read either).
        try FileManager.default.createDirectory(at: lab.config.paths.withdrawn, withIntermediateDirectories: false)
        // The old starter's queue stays blocked to the end of the test: it never writes the cancel, nor (as a starter that
        // died could not) anything else once the new one runs.
        let blocked = DispatchSemaphore(value: 0)
        lab.driver.queue.async { blocked.wait() }
        defer { blocked.signal() }
        let proxy = connection!.remoteObjectProxyWithErrorHandler { _ in } as! HostXPC
        proxy.request(HostXPCCodec.encode(HostRequest.cancel(id: id))) { _ in }
        waitForTheFailedStore(id)
        stopHeartbeats()
        // The starter dies before its queue writes the cancel; the next one cannot read the stored withdrawals.
        lab.newStarter()
        connect()
        XCTAssertTrue(lab.driver.isWithdrawn(id), "unreadable withdrawals: every pairing start counts as withdrawn")
        startHeartbeats(id)                                       // a window still beating, to this new starter
        lab.temper(["phone_ids": ["old", "new"]])
        lab.until("ended", 30) { $0.pending == nil }
        stopHeartbeats()
        XCTAssertNotEqual(lab.intent.value?.desired, .running, "nothing promoted on a withdrawal that could not be read")
        // Once the store can be written again, what is known is stored.
        try FileManager.default.removeItem(at: lab.config.paths.withdrawn)
        lab.driver.noteWithdrawn("another")
        lab.tick()
        XCTAssertTrue(lab.driver.withdrawalsStored)
        XCTAssertEqual(JSONFile.read([String].self, at: lab.config.paths.withdrawn).value?.contains("another"), true)
    }

    /// Note 1: the acknowledgement is decided by the first heartbeat's arrival, not by when the queue gets to it. A first
    /// heartbeat that arrived late does not acknowledge; one that arrived in time is not ended by a pass that runs first.
    func testTheAcknowledgementIsDecidedByTheFirstHeartbeatsArrival() throws {
        setUpPairing()
        guard let late = begin() else { return }
        let blocked = DispatchSemaphore(value: 0)
        lab.driver.queue.async { _ = blocked.wait(timeout: .now() + 13) }
        usleep(11_000_000)                                       // the first heartbeat arrives after the limit
        let proxy = connection!.remoteObjectProxyWithErrorHandler { _ in } as! HostXPC
        proxy.request(HostXPCCodec.encode(HostRequest.pairingAlive(id: late))) { _ in }
        usleep(200_000)
        blocked.signal()
        lab.until("the late start ends", 10) { $0.pending == nil }
        XCTAssertNil(lab.launch, "a late first heartbeat acknowledged nothing")
        guard let onTime = begin() else { return }
        let busy = DispatchSemaphore(value: 0)
        usleep(8_000_000)
        lab.driver.queue.async { _ = busy.wait(timeout: .now() + 6) }  // the queue is busy across the limit
        proxy.request(HostXPCCodec.encode(HostRequest.pairingAlive(id: onTime))) { _ in }
        usleep(4_000_000)
        busy.signal()
        startHeartbeats(onTime)
        lab.until("the in-time start goes on to its child", 20) { $0.pending?.phase == "code" }
        stopHeartbeats()
    }

    /// Note 1, the handler's own check: a first heartbeat that arrived after the limit does not acknowledge, also when
    /// its handling comes before any pass that would end the start.
    func testALateFirstHeartbeatDoesNotAcknowledgeEvenWhenItIsHandledFirst() throws {
        setUpPairing()
        guard let id = begin() else { return }
        let driver = lab.driver
        let paths = lab.config.paths
        driver.queue.sync {
            // The start was recorded 11 s before its first heartbeat arrives (its `at`, the one deadline both use).
            guard var op = JSONFile.read(PendingOperation.self, at: paths.pending).value else { return XCTFail("no operation") }
            op.at -= 11
            XCTAssertTrue(JSONFile.write(op, to: paths.pending))
            driver.notePairingAlive(id)
            XCTAssertEqual(driver.acknowledgedInTime(id, at: op.at), false)
            _ = driver.handle(.pairingAlive(id: id))           // handled first: no pass in between
        }
        XCTAssertEqual(lab.pending.value?.acknowledged, false, "a late first heartbeat acknowledged nothing")
        // In time, the same handling acknowledges.
        lab.until("the late start ends", 12) { $0.pending == nil }
        guard let second = begin() else { return }
        driver.queue.sync {
            driver.notePairingAlive(second)
            _ = driver.handle(.pairingAlive(id: second))
        }
        XCTAssertEqual(lab.pending.value?.acknowledged, true)
    }

    // MARK: implementation review round 2

    /// Finding 1: a withdrawal that arrives during the look for a supervisor, or a window that goes silent then, stops the
    /// hand-over's `quit`: the last check comes after that look, and the gate is held through the request.
    func testAWithdrawalDuringTheSupervisorLookStopsTheHandoverQuit() throws { try handoverQuitStopped(silent: false) }
    func testAWindowGoneSilentDuringTheSupervisorLookStopsTheHandoverQuit() throws { try handoverQuitStopped(silent: true) }

    private func handoverQuitStopped(silent: Bool) throws {
        setUpPairing()
        let terminal = try lab.startOutside()
        let seen = lab.until("the Briglia in Terminal answers") { $0.owner != nil }
        guard let instance = seen.owner?.instanceID, let reply = send(.beginPairing(instance: instance)),
              let id = reply.snapshot?.pending?.id else { return XCTFail("no hand-over") }
        let driver = lab.driver
        driver.queue.sync { driver.afterSupervisorLook = { [weak self] in
            if silent { self?.stopHeartbeats(); driver.ageHeartbeat(id, by: 11) } else { driver.noteWithdrawn(id) }
        } }
        startHeartbeats(id)
        lab.until("the hand-over ends", 30) { $0.pending == nil }
        driver.queue.sync { driver.afterSupervisorLook = nil }
        stopHeartbeats()
        usleep(800_000)
        XCTAssertTrue(terminal.isRunning, "no quit reached the Briglia in Terminal (silent: \(silent))")
        XCTAssertNil(lab.launch)
    }

    /// Finding 1, the request itself: a withdrawal that arrives after the hand-over's last check waits until the `quit`
    /// request is done (the gate is held through it), and the hand-over step then cancels what was asked.
    func testAWithdrawalDuringTheHandoverRequestIsOrderedAfterIt() throws {
        setUpPairing()
        try lab.startOutside()
        let seen = lab.until("the Briglia in Terminal answers") { $0.owner != nil }
        guard let instance = seen.owner?.instanceID, let reply = send(.beginPairing(instance: instance)),
              let id = reply.snapshot?.pending?.id else { return XCTFail("no hand-over") }
        let driver = lab.driver
        let returned = StampBox()
        driver.queue.sync { driver.afterLastCheck = {
            guard !returned.started else { return }
            returned.started = true
            Thread.detachNewThread { driver.noteWithdrawn(id); returned.set(Date()) }
            usleep(300_000)
            returned.duringStep = returned.value
        } }
        startHeartbeats(id)
        lab.until("the quit was sent", 20) { _ in returned.started }
        lab.until("the withdrawal returned", 10) { _ in returned.value != nil }
        driver.queue.sync { driver.afterLastCheck = nil }
        stopHeartbeats()
        XCTAssertNil(returned.duringStep, "the withdrawal waited for the request")
        lab.until("the hand-over ends", 30) { $0.pending == nil }
    }

    /// Finding 2: the pending record cannot be read between the pass's look and its effect: no running intent is written
    /// for it, and no `quit` goes to the Briglia in Terminal.
    func testAnUnreadablePendingRecordStopsThePromotion() throws {
        setUpPairing(phoneIDs: ["old"])
        guard let id = begin() else { return }
        startHeartbeats(id)
        lab.until("the baseline is taken") { $0.pending?.baselineTaken == true }
        let driver = lab.driver
        let paths = lab.config.paths
        let armed = StampBox()
        var kept: Data?
        driver.queue.sync { driver.afterLook = {
            guard armed.started, kept == nil else { return }
            kept = try? Data(contentsOf: paths.pending)
            try? Data("{ not json".utf8).write(to: paths.pending)
        } }
        driver.queue.sync { lab.temper(["phone_ids": ["old", "new"]]); armed.started = true }
        lab.tick()
        driver.queue.sync { driver.afterLook = nil }
        XCTAssertNotNil(kept)
        XCTAssertNotEqual(lab.intent.value?.desired, .running, "no running intent on a record that could not be read")
        if let kept { try kept.write(to: paths.pending) }
        stopHeartbeats()
        lab.until("ended", 30) { $0.pending == nil }
    }

    /// The starter first notes a withdrawal and then tries to store it. Both have to be over before the test goes on.
    private func waitForTheFailedStore(_ id: String) {
        let deadline = Date().addingTimeInterval(20)
        while !lab.driver.isWithdrawn(id) || lab.driver.withdrawalsStored, Date() < deadline { usleep(20_000) }
        XCTAssertTrue(lab.driver.isWithdrawn(id), "the withdrawal did not reach the starter within 20 seconds")
        XCTAssertFalse(lab.driver.withdrawalsStored, "the store was not tried within 20 seconds, or it did not fail")
    }

    /// Round 3, finding 1: the withdrawal arrives and the pending record is gone between the pass's look and its effect. No
    /// running intent is written: one is written only for the operation whose own readable record asks for it.
    func testAPendingRecordGoneBeforeTheWriteStopsThePromotion() throws {
        try promotionStoppedByTheRecord(change: { paths, _ in try? FileManager.default.removeItem(at: paths.pending) },
                                        made: { $0 == .absent })
    }

    /// Round 3, finding 1, the other case: the record read at the write is another operation's (not a pairing start's, so
    /// the promotion's own checks would not apply to it). Nothing is written.
    func testAnotherOperationsRecordBeforeTheWriteStopsThePromotion() throws {
        try promotionStoppedByTheRecord(change: { paths, kept in
            guard var o = (try? JSONSerialization.jsonObject(with: kept)) as? [String: Any] else { return }
            o["id"] = "another-operation"
            o["kind"] = "start"
            if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: paths.pending) }
        }, made: { $0.value?.id == "another-operation" && $0.value?.kind == .start })
    }

    /// The pass that would promote: after its look, the withdrawal reaches the starter and `change` alters the pending
    /// record; `made` confirms, inside that pass, that the change took effect (so the withdrawal alone cannot pass the
    /// test). The write must not happen; the record is then put back, and the withdrawn start ends.
    private func promotionStoppedByTheRecord(change: @escaping (HostPaths, Data) -> Void,
                                             made: @escaping (Stored<PendingOperation>) -> Bool) throws {
        setUpPairing(phoneIDs: ["old"])
        guard let id = begin() else { return }
        startHeartbeats(id)
        lab.until("the baseline is taken") { $0.pending?.baselineTaken == true }
        let driver = lab.driver
        let paths = lab.config.paths
        let armed = StampBox()
        var kept: Data?
        var took = false
        driver.queue.sync { driver.afterLook = {
            guard armed.started, kept == nil, let data = try? Data(contentsOf: paths.pending) else { return }
            kept = data
            driver.noteWithdrawn(id)
            change(paths, data)
            took = made(JSONFile.read(PendingOperation.self, at: paths.pending))
        } }
        driver.queue.sync { lab.temper(["phone_ids": ["old", "new"]]); armed.started = true }
        lab.tick()
        driver.queue.sync { driver.afterLook = nil }
        XCTAssertNotNil(kept)
        XCTAssertTrue(took, "the pending record was changed as the test intends, inside the pass")
        XCTAssertTrue(driver.isWithdrawn(id))
        XCTAssertNotEqual(lab.intent.value?.desired, .running, "no running intent without the operation's own record")
        driver.queue.sync { if let kept { try? kept.write(to: paths.pending) } }
        stopHeartbeats()
        lab.until("the withdrawn start ends", 30) { $0.pending == nil }
        XCTAssertNotEqual(lab.intent.value?.desired, .running)
    }

    /// Finding 2, the hand-over: the record cannot be read in the pass that would send the `quit`: nothing is sent.
    func testAnUnreadablePendingRecordStopsTheHandoverQuit() throws {
        setUpPairing()
        let terminal = try lab.startOutside()
        let seen = lab.until("the Briglia in Terminal answers") { $0.owner != nil }
        guard let instance = seen.owner?.instanceID, let reply = send(.beginPairing(instance: instance)),
              let id = reply.snapshot?.pending?.id else { return XCTFail("no hand-over") }
        let driver = lab.driver
        let paths = lab.config.paths
        let lab = self.lab!
        var kept: Data?
        driver.queue.sync { driver.afterLook = {
            // The pass that sends the `quit`: its attempt is recorded and undecided.
            guard kept == nil, let p = lab.pending.value, p.id == id, p.attempt != nil, p.attempt?.decision == nil else { return }
            kept = try? Data(contentsOf: paths.pending)
            try? Data("{ not json".utf8).write(to: paths.pending)
        } }
        startHeartbeats(id)
        lab.until("the record was made unreadable", 15) { _ in kept != nil }
        // That pass sent nothing. The record is put back, and the window goes at the same moment (silent at once), so no
        // later pass sends the `quit` for a window that is still open: what is tested is that one pass alone.
        driver.queue.sync {
            driver.afterLook = nil
            if let kept { try? kept.write(to: paths.pending) }
            self.stopHeartbeats()
            driver.ageHeartbeat(id, by: 11)
        }
        lab.until("the hand-over ends", 30) { $0.pending == nil }
        usleep(800_000)
        XCTAssertTrue(terminal.isRunning, "no quit went out on a record that could not be read")
    }

    /// Finding 3, first case: the store fails before it is written, so the earlier, readable file stays without this
    /// withdrawal, and the starter dies before its queue writes the cancel. The window stopped beating as it withdrew (it
    /// sends no heartbeat for a start it withdrew): the next starter acts for no window it has not heard from, and a new
    /// phone promotes nothing.
    func testAWithdrawalWhoseStoreFailedLeavesTheNextStarterWithoutTheWindow() throws {
        setUpPairing(phoneIDs: ["old"])
        XCTAssertTrue(JSONFile.write(["older-start"], to: lab.config.paths.withdrawn), "an earlier, readable store")
        guard let id = begin() else { return }
        startHeartbeats(id)
        lab.until("the baseline is taken") { $0.pending?.baselineTaken == true }
        lab.driver.withdrawalStoresFail = true
        // The old starter's queue stays blocked to the end: it never writes the cancel, so only the new starter can end
        // the operation (the XPC service still holds the old driver, and would hand it the queued cancel).
        let blocked = DispatchSemaphore(value: 0)
        let oldQueue = lab.driver.queue
        oldQueue.async { blocked.wait() }
        defer { blocked.signal() }
        stopHeartbeats()                                          // the window withdraws: its heartbeats stop
        let proxy = connection!.remoteObjectProxyWithErrorHandler { _ in } as! HostXPC
        proxy.request(HostXPCCodec.encode(HostRequest.cancel(id: id))) { _ in }
        waitForTheFailedStore(id)
        XCTAssertEqual(JSONFile.read([String].self, at: lab.config.paths.withdrawn).value, ["older-start"], "the old file, still readable")
        lab.newStarter()
        XCTAssertFalse(lab.driver.isWithdrawn(id), "the new starter does not know this withdrawal")
        lab.temper(["phone_ids": ["old", "new"]])
        lab.until("ended by the window's silence", 40) { $0.pending == nil }
        XCTAssertNotEqual(lab.intent.value?.desired, .running, "nothing promoted for a window the new starter never heard from")
        // The old starter's queue is still blocked here (it is released only as the test ends).
        let oldRan = StampBox()
        oldQueue.async { oldRan.started = true }
        usleep(200_000)
        XCTAssertFalse(oldRan.started, "the old starter did nothing while the new one ended the operation")
    }

    /// Finding 3, second case: many withdrawals in one starter's life; the newest always reaches the store.
    func testTheNewestWithdrawalAlwaysReachesTheStore() throws {
        let driver = lab.driver
        let ids = (0..<40).map { "w-\(String(format: "%02d", (40 - $0) * 7 % 97))-\($0)" }
        for id in ids { driver.noteWithdrawn(id) }
        XCTAssertTrue(driver.withdrawalsStored)
        lab.newStarter()
        XCTAssertTrue(lab.driver.isWithdrawn(ids.last!), "the newest, whatever its name")
        XCTAssertEqual(JSONFile.read([String].self, at: lab.config.paths.withdrawn).value?.last, ids.last)
        for id in ids.suffix(32) { XCTAssertTrue(lab.driver.isWithdrawn(id), id) }
    }

    /// Finding 4: one heartbeat in time, its acknowledgement's write fails, and the app is never heard from again: the
    /// start ends at the window's silence, with nothing launched.
    func testAnAcknowledgementThatCouldNotBeWrittenEndsAtTheWindowsSilence() throws {
        setUpPairing()
        guard let id = begin() else { return }
        let support = lab.config.paths.pending.deletingLastPathComponent().path
        let driver = lab.driver
        driver.queue.sync {
            chmod(support, 0o500)                                 // nothing can be written in the support folder now
            driver.notePairingAlive(id)
            let reply = driver.handle(.pairingAlive(id: id))
            XCTAssertEqual(reply.code, "error", "the acknowledgement could not be written")
            chmod(support, 0o700)                                 // storage recovers; the app is gone
        }
        XCTAssertEqual(lab.pending.value?.acknowledged, false)
        lab.until("the start ends at the window's silence", 25) { $0.pending == nil }
        XCTAssertNil(lab.launch, "nothing launched")
    }

    func testAnUnreadablePhoneListTakesNoBaselineAndPromotesNothing() throws {
        setUpPairing(unreadable: true)
        guard let id = begin() else { return }
        startHeartbeats(id)
        lab.until("the code phase") { $0.pending?.phase == "code" }
        for _ in 0..<10 { lab.tick(); usleep(100_000) }
        XCTAssertEqual(lab.driver.snapshot().pending?.baselineTaken, false, "no baseline: the window may not show a code")
        lab.temper(["phone_ids": ["new"]])
        for _ in 0..<10 { lab.tick(); usleep(100_000) }
        XCTAssertNotEqual(lab.intent.value?.desired, .running, "a list that cannot be read promotes nothing")
    }

    // MARK: the window closed, and the app gone

    func testTheWindowClosedBeforeANewPhoneEndsTheChildAndBrigliaStaysOff() throws {
        setUpPairing()
        guard let id = begin() else { return }
        startHeartbeats(id)
        lab.until("the code phase") { $0.pending?.phase == "code" && $0.pending?.baselineTaken == true }
        stopHeartbeats()
        XCTAssertNotNil(send(.cancel(id: id)))
        lab.until("off", 30) { $0.pending == nil && $0.view == "off" }
        XCTAssertNotEqual(lab.intent.value?.desired, .running)
        if let p = lab.launch?.process { XCTAssertFalse(Proc.state(of: p).isAlive) }
    }

    func testAnAppWhoseConnectionClosesStopsBeatingAndTheStartEnds() throws {
        setUpPairing()
        guard let id = begin() else { return }
        startHeartbeats(id)
        lab.until("the code phase") { $0.pending?.phase == "code" }
        // The app is gone: its connection closes and no heartbeat comes any more.
        stopHeartbeats()
        connection?.invalidate()
        lab.until("off", 40) { $0.pending == nil && $0.view == "off" }
        XCTAssertNotEqual(lab.intent.value?.desired, .running)
    }

    /// The same two ways out for a Briglia that could run other assistants: it ends too, and nothing is started for them.
    private func leftBeforeOn(_ leave: (String) -> Void) throws {
        let script = ExtrasDriverTests.Script()
        guard let (id, process) = try startedForAPhone(script) else { return }
        stopHeartbeats()
        leave(id)
        lab.until("off", 40) { $0.pending == nil && $0.view == "off" }
        XCTAssertFalse(Proc.state(of: process).isAlive)
        XCTAssertNotEqual(lab.intent.value?.desired, .running)
        for _ in 0..<5 { lab.tick() }
        XCTAssertEqual(lab.launch?.process, process, "nothing was started again")
        XCTAssertEqual(lab.pending, .absent)
        XCTAssertTrue(lab.driver.queue.sync { script.calls.isEmpty })
    }

    /// Also when a phone connects just as the window closes: On was not decided.
    func testTheWindowClosedEndsABrigliaThatCouldRunOtherAssistants() throws {
        try leftBeforeOn { id in
            XCTAssertNotNil(send(.cancel(id: id)))
            lab.driver.queue.sync { self.lab.temper(["phones": ["iPhone"], "phone_ids": ["new"]]) }
        }
    }

    func testAnAppThatIsGoneEndsABrigliaThatCouldRunOtherAssistants() throws {
        try leftBeforeOn { _ in connection?.invalidate() }
    }

    /// Telegram review round 3, note 3: a stale refusal carries a view made after the refusal's own look, so the window's
    /// intro is made again from the saved choice that caused it, not from the last view published before it.
    func testAStaleTelegramRefusalCarriesTheSavedChoiceThatCausedIt() throws {
        setUpPairing()
        lab.tick()
        let before = try XCTUnwrap(send(.snapshot)?.snapshot?.intentCounter)
        // The saved choice changes after the last pass published its view (in the browser, say).
        guard case .write(let newer) = IntentFile.write(lab.data, desired: .running, operation: "elsewhere", expectedCounter: nil, now: 2) else {
            return XCTFail("the intent")
        }
        XCTAssertEqual(send(.snapshot)?.snapshot?.intentCounter, before, "nothing published it yet")
        guard let reply = send(.beginTelegram(instance: nil, intentCounter: before)) else { return XCTFail("no reply to beginTelegram") }
        XCTAssertEqual(reply.code, "refused")
        XCTAssertEqual(reply.refusal, "stale")
        XCTAssertEqual(reply.snapshot?.intentCounter, newer.counter, "the view made after the refusal's look")
        XCTAssertEqual(reply.snapshot?.desired, "running")
        XCTAssertNotEqual(lab.pending.value?.kind, .telegram, "nothing recorded")
    }
}

/// A reply handed from the XPC thread to the test.
/// When a withdrawal returned, and what was seen of it while the step it waited for was still under way.
final class StampBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stamp: Date?
    private var began = false
    private var during: Date?
    func set(_ d: Date) { lock.lock(); stamp = d; lock.unlock() }
    var value: Date? { lock.lock(); defer { lock.unlock() }; return stamp }
    var started: Bool {
        get { lock.lock(); defer { lock.unlock() }; return began }
        set { lock.lock(); began = newValue; lock.unlock() }
    }
    var duringStep: Date? {
        get { lock.lock(); defer { lock.unlock() }; return during }
        set { lock.lock(); during = newValue; lock.unlock() }
    }
}

final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: HostReply?
    func set(_ r: HostReply?) { lock.lock(); reply = r; lock.unlock() }
    var value: HostReply? { lock.lock(); defer { lock.unlock() }; return reply }
}
