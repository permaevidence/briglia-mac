import XCTest
@testable import StarterCore

/// A whole small world for the starter's rules: the stored files, a child
/// that is spawned suspended, resumed, becomes ready, answers `quit` by the
/// CLI's own table (`QuitModel`) and exits; a Briglia in Terminal; the lease.
/// It carries out a pass's effects the way the real driver must, checks on
/// every pass what the rules may never ask for, and can let the starter die
/// before any effect (and between the steps of a launch).
struct Sim {
    struct Proc {
        var id: ProcessIdentity
        var nonce: String?
        var hosted: Bool
        var kind: OwnerKind
        var model: QuitModel
        var stopped = false
        var alive = true
        var readyAt: Int?
        var exitAt: Int?
        var exitReason: ExitReason?
        var exitRequest: String?
        var telegram = false
        /// Paired phones; their ids are "phone-<firstPhone>", "phone-<firstPhone + 1>", … (a new phone is a new id).
        var phones = 0
        /// The first phone's number: raising it removes the earliest phones and adds as many new ones (same count).
        var firstPhone = 0
        /// The owner cannot read its phone list: its ids are "not known".
        var phoneListUnreadable = false
        var switchSaved = false
        var pairingOpen = false

        func ready(_ now: Int) -> Bool { alive && !stopped && readyAt.map { now >= $0 } == true }
    }

    /// Where the starter dies: before effect `effect` of pass `pass`; for a launch effect, before its step `step` (1…4).
    struct Death: Equatable { var pass: Int; var effect: Int; var step: Int }

    var records: Records
    var intent: Stored<Intent> = .absent
    var exit: Stored<ExitRecord> = .absent
    var own: Proc?
    var outside: Proc?
    var externalLease = false
    var supervisor = false
    /// The supervisor's lock cannot be looked at: neither "one runs" nor "none runs" is known.
    var supervisorNotKnown = false
    var shuttingDown = false
    var facts: Facts? = Facts(telegram: true, phonesPaired: 0, phoneSwitchSaved: false)
    var now = 0
    var timers = Timers()
    /// What the starter process notes as requests arrive: each operation's latest heartbeat (lost when it dies), and
    /// the operations a `cancel` arrived for (stored as it arrives, so a new starter sees it too).
    var heartbeatAt: [String: Int] = [:]
    /// The first heartbeat's arrival per operation (wall clock, as `at`). A starter that dies loses it with the rest of
    /// its memory, and learns it again from the next heartbeat: a late one stays late.
    var firstBeatAt: [String: Int] = [:]
    var withdrawnHere: Set<String> = []
    var spawnedHere: Set<Int32> = []
    var nextPID: Int32 = 5000
    var n = 100

    // The world's temper.
    var readyDelay: Int? = 3
    /// For the k-th launch (from 0): seconds after the resume at which it dies with no exit record.
    var crashAfter: [Int: Int] = [:]
    /// Launches (from 0) that exit at once with `start_failed`.
    var startFails: Set<Int> = []
    var quitExitDelay = 1
    var dropReplies = false
    /// A hand-over's `quit` is lost on its way (nothing reaches the target; a later `quit_cancel` does).
    var dropQuits = false
    var childTelegram = true
    var childSwitchSaved = false
    /// Phones a launched child has paired already (a Mac with an earlier phone), and whether it can read its list.
    var childPhones = 0
    var childPhoneListUnreadable = false

    /// The Stop pill pressed at this time, after the pass has decided and before its effects are carried out.
    var pillAtTheLock: Int?

    // What happened.
    var death: Death?
    var passes = 0
    var launches = 0
    var deaths = 0
    var violations: [String] = []
    var views: [WindowState] = []
    var sentQuits: [Attempt] = []
    var capturedPaths = 0
    /// Check every pass also with each stored file and observation made unreadable.
    var faultSweep = false
    /// Each pass's effects, for the death enumeration.
    var trace: [[Effect]] = []

    init(adoption: Adoption = adopted()) { records = Records(adoption: .value(adoption)) }

    mutating func fresh() -> Fresh {
        n += 1
        return Fresh(nonce: "N\(n)", operationID: "O\(n)", attemptID: "A\(n)", seq: 1000 + n)
    }

    // MARK: the world

    static func terminalBriglia(task: Bool = false, telegram: Bool = true) -> Proc {
        var m = QuitModel(instanceID: "t", hosted: false)
        m.taskActive = task
        return Proc(id: terminal, nonce: nil, hosted: false, kind: .terminalChat, model: m, readyAt: 0, telegram: telegram)
    }

    func status(_ p: Proc) -> HostStatus {
        HostStatus(instanceID: p.model.instanceID, pid: p.id.pid, startTime: p.id.startTime, ownerKind: p.kind,
                   taskActive: p.model.taskActive, admissionOpen: !p.model.closing, telegram: p.telegram,
                   phonesPaired: p.phones, phoneSwitchSaved: p.switchSaved, pairingOpen: p.pairingOpen, pairingSerial: 1,
                   phoneIDs: p.phoneListUnreadable ? nil : (p.firstPhone..<p.firstPhone + p.phones).map { "phone-\($0)" })
    }

    var ownReady: Bool { own?.ready(now) == true }
    var ownAlive: Bool { own?.alive == true }
    var shownInstance: String? { observe().answering?.instanceID }

    mutating func end(_ keyPath: WritableKeyPath<Sim, Proc?>, reason: ExitReason?, request: String? = nil) {
        guard var p = self[keyPath: keyPath], p.alive else { return }
        p.alive = false
        if p.hosted, let reason, let nonce = p.nonce, !p.stopped {
            exit = .value(ExitRecord(nonce: nonce, reason: reason, requestID: request, intentCounter: intent.value?.counter))
        }
        self[keyPath: keyPath] = p
    }

    mutating func evolve() {
        for kp in [\Sim.own, \Sim.outside] {
            if let p = self[keyPath: kp], p.alive, let at = p.exitAt, now >= at { end(kp, reason: p.exitReason, request: p.exitRequest) }
        }
    }

    func observe() -> Observations {
        var o = Observations(now: now, shuttingDown: shuttingDown, intent: intent, exit: exit, facts: facts, boot: "b1", supervisor: supervisor,
                             supervisorNotKnown: supervisorNotKnown)
        if let l = records.launch.value {
            if let p = l.process {
                o.recorded = (own?.id == p && own!.alive) ? .alive(stopped: own!.stopped) : .gone
                o.spawnedByThisStarter = spawnedHere.contains(p.pid)
                // The starter saw this launch answer once it had become ready (the simulated starter's memory survives its deaths here).
                if let child = own, child.id == p, let at = child.readyAt, now >= at { o.ownInstance = child.model.instanceID }
            }
            if l.phase == .launching {
                let found = own.flatMap { $0.alive && $0.stopped && $0.nonce == l.nonce ? $0.id : nil }
                o.suspended = .complete(found.map { [$0] } ?? [])
            }
        }
        if let t = records.pending.value?.target, !t.owned {
            o.target = (outside?.id == t.process && outside!.alive) ? .alive(stopped: false) : .gone
        }
        if let p = own, p.ready(now) { o.answering = status(p) }
        else if let p = outside, p.ready(now) { o.answering = status(p) }
        o.leaseHeld = externalLease || (own.map { $0.alive && !$0.stopped } ?? false) || (outside?.alive ?? false)
        if let id = records.pending.value?.id {
            o.heartbeatAge = heartbeatAt[id].map { now - $0 }
            o.withdrawn = withdrawnHere.contains(id)
            if let first = firstBeatAt[id], let at = records.pending.value?.at { o.acknowledgedInTime = first - at < PairingRules.acknowledgeLimit }
        }
        return o
    }

    // MARK: one pass

    @discardableResult
    mutating func tick() -> PassResult {
        evolve()
        let obs = observe()
        passes += 1
        let f = fresh()
        if faultSweep { sweepFaults(obs, f) }
        let r = Starter.pass(records, obs, timers: &timers, fresh: f)
        check(r, obs)
        views.append(r.view)
        trace.append(r.effects)
        if pillAtTheLock == now { pressPill() }
        execute(r.effects)
        now += 1
        return r
    }

    mutating func run(_ ticks: Int, script: ((inout Sim) -> Void)? = nil) {
        for _ in 0..<ticks {
            script?(&self)
            tick()
        }
    }

    mutating func starterDies() {
        timers = Timers()
        heartbeatAt = [:]
        firstBeatAt = [:]
        spawnedHere = []
        deaths += 1
    }

    private func dies(_ effect: Int, _ step: Int = 0) -> Bool { death == Death(pass: passes, effect: effect, step: step) }

    mutating func execute(_ effects: [Effect]) {
        if effects.isEmpty, dies(0) { return starterDies() }
        for (i, e) in effects.enumerated() {
            if dies(i) { return starterDies() }
            switch e {
            case .writeLaunch(let l): records.launch = .value(l)
            case .writePending(let p): records.pending = p.map { .value($0) } ?? .absent
            case .writeAdoption(let a): records.adoption = .value(a)
            case .writeIntent(let d, let op, let expected):
                if case .write(let w) = IntentRules.starterWrite(current: intent, desired: d, operation: op, expectedCounter: expected, now: now) {
                    intent = .value(w)
                }
            case .launch(let purpose, let op, let nonce, let counter, let crashes):
                if !launch(purpose, op, nonce, counter, crashes, effect: i) { return starterDies() }
            case .resume(let p):
                if own?.id == p, own!.alive, own!.stopped { resumeChild() }
            case .killSuspended(let p):
                if own?.id == p, own!.alive {
                    if !own!.stopped { violations.append("a running child was killed as if it had never run") }
                    own!.alive = false
                }
            case .forcedEnd(let p):
                if outside?.id == p { violations.append("a signal to a Briglia the starter did not launch") }
                if own?.id == p { end(\.own, reason: .signal) }
            case .sweep(let nonce):
                let o = observe()
                if o.leaseHeld { break }                // the lease could not be taken: the sweep stays owed
                if var l = records.launch.value, l.nonce == nonce { l.swept = true; records.launch = .value(l) }
            case .sendQuit(let attempt, let target, let stop, let condition):
                sentQuits.append(attempt)
                if dropQuits { break }
                deliver(target) { p, sim in
                    p.model.intent = sim.intent
                    let d = p.model.quit(QuitRequest(attempt: attempt.id, seq: attempt.seq, instanceID: target.instanceID,
                                                     stop: stop, condition: condition), now: sim.now)
                    if p.hosted { sim.intent = p.model.intent }
                    if d == .accepted, p.exitAt == nil {
                        p.exitAt = sim.now + sim.quitExitDelay
                        p.exitReason = stop ? .stop : .handover
                        p.exitRequest = attempt.id
                    }
                    return d
                } reply: { d, op in Requests.decision(d, attempt: attempt.id, op) }
            case .sendQuitCancel(let attempt, let target):
                deliver(target) { p, _ in p.model.cancel(attempt: attempt.id, seq: attempt.seq) }
                    reply: { d, op in Requests.decision(d, attempt: attempt.id, toCancel: true, op) }
            case .capturePath:
                capturedPaths += 1
            case .exitStarter:
                starterDies()
                return
            }
        }
    }

    private mutating func deliver(_ target: Target, _ decide: (inout Proc, inout Sim) -> QuitDecision,
                                  reply: (QuitDecision, PendingOperation) -> PendingOperation) {
        let kp: WritableKeyPath<Sim, Proc?>
        if own?.id == target.process { kp = \.own } else if outside?.id == target.process { kp = \.outside } else { return }
        guard var p = self[keyPath: kp], p.ready(now) else { return }
        let d = decide(&p, &self)
        self[keyPath: kp] = p
        if dropReplies { return }
        if let op = records.pending.value { records.pending = .value(reply(d, op)) }
    }

    private mutating func resumeChild() {
        guard var p = own else { return }
        p.stopped = false
        let index = launches - 1
        if externalLease || outside?.alive == true {
            p.exitAt = now
            p.exitReason = .leaseHeld
        } else if startFails.contains(index) {
            p.exitAt = now
            p.exitReason = .startFailed
        } else {
            p.readyAt = readyDelay.map { now + $0 }
            if let k = crashAfter[index] { p.exitAt = now + k; p.exitReason = nil }
        }
        own = p
    }

    /// §5.2 steps 3–6. False: the starter died in the middle.
    private mutating func launch(_ purpose: LaunchPurpose, _ op: String?, _ nonce: String, _ counter: Int, _ crashes: [CrashEntry],
                                 effect: Int) -> Bool {
        var record = LaunchRecord(nonce: nonce, phase: .launching, purpose: purpose, op: op, intentCounter: counter, crashes: crashes)
        records.launch = .value(record)
        if dies(effect, 1) { return false }
        if ownAlive { violations.append("a second spawn beside a live child") }
        let id = ProcessIdentity(pid: nextPID, startTime: now, boot: "b1")
        nextPID += 1
        launches += 1
        var m = QuitModel(instanceID: "i\(id.pid)", hosted: true)
        m.intent = intent
        own = Proc(id: id, nonce: nonce, hosted: true, kind: .host, model: m, stopped: true,
                   telegram: childTelegram, phones: childPhones, phoneListUnreadable: childPhoneListUnreadable,
                   switchSaved: childSwitchSaved, pairingOpen: purpose == .pairing)
        spawnedHere.insert(id.pid)
        if dies(effect, 2) { return false }
        record.phase = .spawned
        record.process = id
        records.launch = .value(record)
        if dies(effect, 3) { return false }
        resumeChild()
        if dies(effect, 4) { return false }
        record.phase = .running
        records.launch = .value(record)
        return true
    }

    // MARK: requests, as the starter's queue applies them

    @discardableResult
    mutating func apply(_ result: RequestResult) -> RequestResult {
        switch result {
        case .record(let op): records.pending = .value(op)
        case .clear: records.pending = .absent
        case .refused, .nothing: break
        }
        return result
    }

    @discardableResult mutating func pressOn() -> RequestResult { let f = fresh(); return apply(Requests.start(records, observe(), fresh: f)) }
    @discardableResult mutating func pressRetry() -> RequestResult { let f = fresh(); return apply(Requests.retry(records, observe(), fresh: f)) }
    @discardableResult mutating func pressOff(_ condition: StopCondition = .idle) -> RequestResult {
        let f = fresh()
        let o = observe()
        return apply(Requests.stop(instance: o.answering?.instanceID, condition: condition, records, o, fresh: f))
    }
    @discardableResult mutating func cancelPending() -> RequestResult {
        guard let id = records.pending.value?.id else { return .nothing }
        withdrawnHere.insert(id)                        // noted as it arrives, before the queue writes it
        return apply(Requests.cancel(id: id, records))
    }
    /// The Stop pill in the browser menu of the starter's own child (§4.4).
    mutating func pressPill() {
        guard ownReady, case .write(let i) = IntentRules.cliStopWrite(current: intent, requestID: "pill\(now)", now: now) else { return }
        intent = .value(i)
        own?.exitAt = now + 1; own?.exitReason = .stop; own?.exitRequest = "pill\(now)"
    }
    @discardableResult mutating func begin(_ make: (Records, Observations, Fresh) -> RequestResult) -> RequestResult {
        let f = fresh()
        return apply(make(records, observe(), f))
    }
    /// The app's `pairingAlive(id)`: its arrival is noted, and the first one for an operation is its acknowledgement when
    /// it arrived within the limit of the operation's `at` (as the driver decides it).
    mutating func heartbeat() {
        guard let op = records.pending.value, op.kind == .pairing else { return }
        heartbeatAt[op.id] = now
        if firstBeatAt[op.id] == nil { firstBeatAt[op.id] = now }
        if let first = firstBeatAt[op.id], first - op.at < PairingRules.acknowledgeLimit {
            apply(Requests.pairingAlive(id: op.id, records))
        }
    }

    // MARK: what the rules may never ask for

    mutating func check(_ r: PassResult, _ obs: Observations) {
        func v(_ s: String) { violations.append("pass \(passes) t=\(now): \(s)") }
        if obs.shuttingDown, !r.effects.isEmpty { v("an effect while the starter is shutting down") }
        var launch = records.launch.value
        let pending = records.pending.value
        var holdWritten = launch?.hold != nil
        for e in r.effects {
            switch e {
            case .writeLaunch(let l):
                launch = l
                if l.hold != nil { holdWritten = true }
            case .launch(let purpose, _, _, let counter, _):
                if ownAlive { v("a launch beside a live child") }
                if obs.answering != nil { v("a launch while another owner answers") }
                if obs.supervised { v("a launch beside a supervisor") }
                if launch?.owesSweep == true { v("a launch while a sweep is owed") }
                if let l = launch, l.phase != .ended { v("a launch over an unfinished launch record") }
                if purpose == .ordinary {
                    if obs.intent.value?.desired != .running { v("an ordinary launch without a running intent") }
                    if obs.intent.value?.counter != counter { v("a launch for a generation that is not the intent's") }
                } else {
                    if pending?.kind != .pairing || pending?.phase != .launching { v("a pairing launch without its operation") }
                    if obs.intent.value?.desired == .running { v("a pairing launch over a running intent") }
                }
            case .resume(let p):
                if launch?.process != p { v("resume of a process that is not the recorded child") }
                if !obs.spawnedByThisStarter { v("a suspended child resumed by a later starter") }
            case .killSuspended(let p):
                if launch?.phase == .spawned, launch?.process != p { v("kill of a process that is not the recorded child") }
            case .forcedEnd(let p):
                if launch?.process != p { v("a forced end of a process that is not the recorded child") }
                if !(obs.intent.value?.desired == .stopped || holdWritten || launch?.purpose == .pairing) {
                    v("a forced end before `stopped` or a hold is stored")
                }
            case .sendQuit(let a, let t, let stop, _):
                if pending?.attempt != a { v("a quit sent before its attempt was recorded") }
                if obs.supervised { v("a quit beside a supervisor") }
                if let pt = pending?.target, pt != t { v("a quit to something other than the recorded target") }
                if !t.owned, !stop, capturedPaths == 0 { v("a hand-over sent to a Briglia in Terminal before its PATH was read") }
            case .sendQuitCancel(let a, _):
                if pending?.attempt?.id != a.id { v("a cancel for an attempt that is not the recorded one") }
            case .writeIntent(.running, let op, let expected):
                if pending?.id != op { v("a running intent written for no pending operation") }
                if expected == nil || expected != pending?.counterAtRecord { v("a running intent written without the comparison") }
            case .writeIntent(.stopped, let op, _):
                if pending?.id != op || pending?.kind != .stop { v("a stopped intent written outside a Stop") }
                if pending?.target?.owned == true, pending?.condition == .idle, pending?.phase != .ending {
                    v("the intent written before a conditional quit was decided")
                }
                if pending?.target?.owned == false, obs.target != .gone, pending?.attempt?.decision != .accepted { v("an intent write before an outside Off had taken effect") }
            case .writeAdoption(let a):
                if a.hostedEstablished, records.adoption.value?.hostedEstablished == false {
                    let own = launch?.phase == .running && launch?.process.map { obs.answering?.isProcess($0) == true } == true
                    let promoted = pending?.kind == .pairing && IntentRules.carries(obs.intent, operation: pending!.id, .running)
                    if !own && !promoted { v("established without a ready child of the starter's own") }
                }
            case .sweep:
                if ownAlive { v("a sweep while the daemon is alive") }
                if obs.leaseHeld { v("a sweep without the lease") }
            case .writePending, .capturePath, .exitStarter:
                break
            }
        }
    }

    /// §5.3 step 2 and every "not known": with a stored file or an observation
    /// unreadable, nothing is launched, ended or decided on its behalf.
    mutating func sweepFaults(_ obs: Observations, _ f: Fresh) {
        func run(_ what: String, _ r: Records, _ o: Observations, _ allowed: (Effect) -> Bool) {
            var t = timers
            let result = Starter.pass(r, o, timers: &t, fresh: f)
            for e in result.effects where !allowed(e) {
                violations.append("pass \(passes) t=\(now): with \(what) unreadable: \(e)")
            }
        }
        let none: (Effect) -> Bool = { _ in false }
        var r = records
        r.adoption = .notKnown; run("adoption.json", r, obs, none)
        r = records; r.launch = .notKnown; run("launch.json", r, obs, none)
        r = records; r.pending = .notKnown; run("pending.json", r, obs, none)
        var o = obs
        o.intent = .notKnown; run("intent.json", records, o, none)
        if obs.recorded != nil, let phase = records.launch.value?.phase, phase == .spawned || phase == .running {
            o = obs; o.recorded = .cannotTell
            run("the recorded process", records, o, none)
        }
        if obs.suspended != nil {
            o = obs; o.suspended = .incomplete
            run("the process listing", records, o, none)
        }
        if obs.target != nil, let phase = records.pending.value?.phase, [.handover, .recorded, .sent].contains(phase) {
            o = obs; o.target = .cannotTell
            run("the target process", records, o, none)
        }
        o = obs; o.exit = .notKnown
        run("exit.json", records, o) { e in
            // An unreadable exit record only ever holds back an ordinary relaunch of the same generation.
            if case .launch(.ordinary, _, _, _, _) = e, let l = records.launch.value, !l.neverRan,
               l.intentCounter == obs.intent.value?.counter { return false }
            return true
        }
        if obs.facts != nil {
            o = obs; o.facts = nil
            run("the stored facts", records, o) { e in
                // Without the facts no first start is authorised, and no pairing launch.
                if case .writeIntent(.running, _, _) = e {
                    return records.adoption.value?.hostedEstablished == true || obs.answering != nil
                }
                if case .launch(.pairing, _, _, _, _) = e { return false }
                return true
            }
        }
    }

    // MARK: the end of a story

    struct Outcome: Equatable, CustomStringConvertible {
        var on: Bool
        var childAlive: Bool
        var desired: Desired?
        var pending: OperationKind?
        var established: Bool
        var outsideAlive: Bool
        var sweepOwed: Bool
        var hold: Hold?
        var description: String {
            "on=\(on) alive=\(childAlive) desired=\(desired.map(\.rawValue) ?? "none") pending=\(pending.map(\.rawValue) ?? "none") "
                + "established=\(established) outside=\(outsideAlive) sweepOwed=\(sweepOwed) hold=\(hold.map(\.rawValue) ?? "none")"
        }
    }

    var outcome: Outcome {
        Outcome(on: ownReady, childAlive: ownAlive, desired: intent.value?.desired, pending: records.pending.value?.kind,
                established: records.adoption.value?.hostedEstablished ?? false, outsideAlive: outside?.alive ?? false,
                sweepOwed: records.launch.value?.owesSweep ?? false, hold: records.launch.value?.hold)
    }
}

/// One story: a world, what the user does in it, how long it runs, and how it must end.
struct Story {
    var name: String
    var ticks: Int
    var setup: (inout Sim) -> Void
    var script: (inout Sim) -> Void
    /// The one outcome of the undisturbed run.
    var expect: Sim.Outcome
    /// Outcomes a starter death may lead to instead (nil: only `expect`).
    var alsoAfterDeath: ((Sim.Outcome) -> Bool)? = nil

    func play(death: Sim.Death? = nil, faultSweep: Bool = false) -> Sim {
        var s = Sim()
        setup(&s)
        s.death = death
        s.faultSweep = faultSweep
        s.run(ticks, script: script)
        return s
    }
}

extension XCTestCase {
    /// The undisturbed run, then the starter dying before every effect of
    /// every pass and between the steps of every launch: no violation, and
    /// the story's one outcome each time.
    func verify(_ story: Story, file: StaticString = #filePath, line: UInt = #line) {
        let clean = story.play(faultSweep: true)
        XCTAssertEqual(clean.violations, [], "\(story.name): undisturbed", file: file, line: line)
        XCTAssertEqual(clean.outcome, story.expect, "\(story.name): undisturbed", file: file, line: line)

        var deaths: [Sim.Death] = []
        for (i, effects) in clean.trace.enumerated() {
            // Before the first effect (the timers alone are lost), and before each later one.
            for j in 0..<max(effects.count, 1) {
                deaths.append(Sim.Death(pass: i + 1, effect: j, step: 0))
                if j < effects.count, case .launch = effects[j] {
                    for step in 1...4 { deaths.append(Sim.Death(pass: i + 1, effect: j, step: step)) }
                }
            }
        }
        var failures = 0
        for d in deaths {
            let s = story.play(death: d)
            let ok = s.outcome == story.expect || (story.alsoAfterDeath?(s.outcome) ?? false)
            if s.deaths == 0 {
                failures += 1
                XCTFail("\(story.name): the death at pass \(d.pass), effect \(d.effect), step \(d.step) never happened", file: file, line: line)
            } else if !s.violations.isEmpty || !ok {
                failures += 1
                if failures <= 3 {
                    XCTFail("\(story.name): starter dies at pass \(d.pass), effect \(d.effect), step \(d.step): "
                            + "\(s.violations.first ?? "outcome \(s.outcome)")", file: file, line: line)
                }
            }
        }
        XCTAssertEqual(failures, 0, "\(story.name): \(failures) of \(deaths.count) deaths end wrongly", file: file, line: line)
        if ProcessInfo.processInfo.environment["STARTER_STORY_COUNTS"] != nil {
            print("STORY \(story.name): \(clean.passes) passes, \(deaths.count) deaths, \(clean.launches) launches, \(clean.sentQuits.count) quits")
        }
    }
}
