import XCTest
@testable import StarterCore

let child = ProcessIdentity(pid: 4242, startTime: 100, boot: "b1")
let terminal = ProcessIdentity(pid: 777, startTime: 50, boot: "b1")

func fresh(_ n: Int = 1) -> Fresh {
    Fresh(nonce: "nonce\(n)", operationID: "op\(n)", attemptID: "att\(n)", seq: 1000 + n)
}

func adopted(consent: Bool = true, established: Bool = false, permissions: String? = "full") -> Adoption {
    Adoption(executable: "/Users/x/.local/bin/briglia", dataRoot: "/Users/x/.local/share/briglia",
             hostedConsent: consent, hostedEstablished: established, permissionsPassed: permissions)
}

func intent(_ desired: Desired, _ counter: Int, by request: String? = nil, writer: String = "starter") -> Stored<Intent> {
    .value(Intent(desired: desired, counter: counter, writer: writer, requestID: request, at: 0))
}

func running(nonce: String = "n0", counter: Int, op: String? = nil, purpose: LaunchPurpose = .ordinary) -> LaunchRecord {
    LaunchRecord(nonce: nonce, phase: .running, purpose: purpose, op: op, process: child, intentCounter: counter)
}

func ended(nonce: String = "n0", counter: Int, swept: Bool = true, crashes: [CrashEntry] = []) -> LaunchRecord {
    LaunchRecord(nonce: nonce, phase: .ended, process: child, intentCounter: counter, swept: swept, crashes: crashes)
}

func hosted(_ p: ProcessIdentity = child, instance: String = "i1", task: Bool = false) -> HostStatus {
    HostStatus(instanceID: instance, pid: p.pid, startTime: p.startTime, taskActive: task, telegram: true)
}

let telegramPaired = Facts(telegram: true, phonesPaired: 0, phoneSwitchSaved: false)

/// A small driver for the tests: carries a pass's stored-record effects into
/// the records, so a following pass sees them. Everything else is returned.
struct World {
    var records: Records
    var obs: Observations
    var timers = Timers()
    var counter = 0

    mutating func pass() -> PassResult {
        counter += 1
        let r = Starter.pass(records, obs, timers: &timers, fresh: fresh(counter))
        for e in r.effects {
            switch e {
            case .writeLaunch(let l): records.launch = .value(l)
            case .writePending(let p):
                if let p { records.pending = .value(p) } else { records.pending = .absent }
            case .writeAdoption(let a): records.adoption = .value(a)
            case .writeIntent(let d, let op, let expected):
                if case .write(let i) = IntentRules.starterWrite(current: obs.intent, desired: d, operation: op,
                                                                  expectedCounter: expected, now: obs.now) {
                    obs.intent = .value(i)
                }
            default: break
            }
        }
        return r
    }

    /// A new starter process: the timers are gone, the records stay.
    mutating func newStarter() { timers = Timers(); obs.spawnedByThisStarter = false }
}

extension PassResult {
    var launches: [Effect] { effects.filter { if case .launch = $0 { return true } else { return false } } }
    var quits: [Effect] { effects.filter { if case .sendQuit = $0 { return true } else { return false } } }
    var forced: [Effect] { effects.filter { if case .forcedEnd = $0 { return true } else { return false } } }
}

// A test under a planted bug must fail by an assertion, never trap: these stand in for a missing record.
extension Stored where T == PendingOperation {
    var must: PendingOperation {
        if let v = value { return v }
        XCTFail("there is no pending operation")
        return PendingOperation(id: "missing", kind: .stop, phase: .recorded, counterAtRecord: -1, at: -1)
    }
}

extension PendingOperation {
    var mustAttempt: Attempt {
        if let a = attempt { return a }
        XCTFail("the operation has no attempt")
        return Attempt(id: "missing", seq: -1)
    }
}

extension Stored where T == LaunchRecord {
    var must: LaunchRecord {
        if let v = value { return v }
        XCTFail("there is no launch record")
        return LaunchRecord(nonce: "missing", phase: .ended, intentCounter: -1)
    }
}
