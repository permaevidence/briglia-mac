import Darwin
import Foundation
import StarterCore

extension Driver {
    /// Only the checked extras command gets the starter's kernel incarnation.
    /// Discovery and daemon launches use their own original environments.
    static func runnerCommandEnvironment(_ base: [String: String]) -> [String: String]? {
        let pid = getpid()
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard base["BRIGLIA_HOST"] == Flavor.hostContract,
              base["BRIGLIA_HOST_FEATURES"] == "unified_updates,host_api_max=1",
              pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid), info.pbi_uid == getuid(),
              info.pbi_start_tvsec > 0, info.pbi_start_tvusec < 1_000_000 else { return nil }
        var result = base.filter { key, _ in
            !key.hasPrefix("BRIGLIA_HOST_") && !key.hasPrefix("BRIGLIA_INHERIT") &&
                !key.hasPrefix("BRIGLIA_SUPERVISED") && key != "BRIGLIA_PROFILE" && key != "BRIGLIA_INSTANCE_ID"
        }
        let parent = "\(pid).\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)"
        result["BRIGLIA_HOST_FEATURES"] = "unified_updates,host_api_max=1,runner_v1,runner_parent=\(parent)"
        return result
    }

    /// Explicit starter API. Supply the decision's original adoption, intent,
    /// registry generation and verified CLI pin. Calls and completions are
    /// serialized on queue. Only the child and socket waits run on runnerIO.
    func runner(_ action: RunnerAction, for context: RunnerContext,
                completion: @escaping (RunnerReply) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !runnerInFlight else { return completion(.refused(.busy)) }
        runnerSent = false
        runnerNamesAnotherList = false
        guard action.valid(for: context.intent, main: context.mainGeneration) else {
            return completion(.refused(.invalid))
        }
        guard context.suspended == nil || action.verb == "status",
              let binding = runnerBinding(context), currentAuthority(action, context, binding) else {
            return completion(.superseded)
        }
        runnerInFlight = true
        let client = RunnerClient(context: context, action: action, binding: binding,
                                  environment: environment(for: context.adoption, nonce: nil),
                                  socketLimit: config.socketLimit)
        beforeRunner?(action)
        runnerIO.async {
            let result = client.perform(driver: self)
            self.afterRunner?(action)
            self.queue.async {
                self.runnerInFlight = false
                self.runnerSent = result.request != nil
                guard self.currentAuthority(action, context, binding),
                      self.runnerBinding(context) == binding,
                      DispatchTime.now() < result.expires else { return completion(.superseded) }
                if let request = result.request {
                    let reply = binding.store.finish(request, reply: result.reply)
                    guard self.runnerBinding(context) == binding else { return completion(.superseded) }
                    self.runnerNamesAnotherList = result.namesAnotherList
                    completion(reply)
                } else {
                    completion(result.reply)
                }
            }
        }
    }

    func currentAuthority(_ action: RunnerAction, _ context: RunnerContext, _ binding: RunnerBinding) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        if context.ordinary && context.suspended == nil {
            guard extras.scope?.standardContext == context, extras.scope?.local == binding.local else { return false }
            switch action {
            case .start, .retry: return context.owner != nil && binding.local.records.pending == .absent
            case .stop, .drain: return context.owner == nil && binding.local.records.pending == .absent
            case .status: break
            }
        }
        return true
    }

    /// The driver takes a new local view even after a successful wire reply.
    /// No intent lock survives a socket or process wait.
    func runnerBinding(_ context: RunnerContext) -> RunnerBinding? {
        guard UpdateProducts.isCDHash(context.cdhash),
              context.hasExtras == nil || runnerAvailable(),
              let local = runnerLocal(context.adoption, intent: context.intent, suspended: context.suspended),
              let store = RunnerStore(paths: config.paths, context: context) else { return nil }
        if let witness = context.ownership, store.ownership != witness { return nil }
        if context.ordinaryVersion != nil, !context.ordinary { return nil }
        if context.hasExtras != nil {
            switch local.primary {
            case .hosted(_, _, let process, _):
                guard let owner = context.owner, isThisLaunch(process) else { return nil }
                if context.ordinary {
                    guard matchesResumedRunner(context, local: local) else { return nil }
                } else {
                    guard Proc.environment(of: process.pid)?["BRIGLIA_HOST_FEATURES"]?.split(separator: ",").contains("runner_v1") == true
                    else { return nil }
                }
                if !context.ordinary || local.records.pending.value?.updateHandover == true {
                    guard updates.confirmedRunnerReport(context.adoption, process: process, owner: owner) else { return nil }
                }
            case .vacant:
                guard context.owner == nil else { return nil }
                if context.ordinary, let process = context.suspended {
                    guard let launch = preparedRunner, launch.version == context.ordinaryVersion,
                          launch.local == local, launch.hash == context.cdhash, launch.ownership == context.ownership,
                          launch.facts.mainGeneration == context.mainGeneration,
                          let image = Proc.image(of: process.pid), runnerChild(launch, process: process, image: image)
                    else { return nil }
                }
            }
        }
        return RunnerBinding(store: store, local: local)
    }

    /// Also used before the first registry exists. There is no owner
    /// capability or runner request until the main generation is known.
    func runnerLocal(_ a: Adoption, intent expected: Intent, suspended: ProcessIdentity? = nil) -> RunnerBinding.Local? {
        dispatchPrecondition(condition: .onQueue(queue))
        return readRunnerLocal(a, intent: expected, suspended: suspended)
    }

    private func readRunnerLocal(_ a: Adoption, intent expected: Intent, suspended: ProcessIdentity?) -> RunnerBinding.Local? {
        let paths = config.paths
        guard !terminating, config.rootCheck?() == nil, Flavor.rootProblem(home: config.home) == nil,
              a.schema == 1, a.hostedEstablished || (a.hostedConsent && a.permissionsPassed != nil),
              config.places.contains(a.executable), adoptionIsOwn(a), let id = a.adoptionID, RunnerAction.id(id),
              expected.schema == 1, expected.counter > 0,
              !a.executable.utf8.contains(0), !a.dataRoot.utf8.contains(0),
              Flavor.dataRootFits(a.dataRoot, expected: Flavor.expectedDataRoot(home: config.home)),
              Flavor.privateRoots(home: config.home).allSatisfy({ config.extraEnvironment[$0.key] == $0.value }),
              !Flavor.isLab || (!config.standardFolders && paths == HostPaths.standard(home: config.home)),
              Finder.pathProblem(a.executable, home: config.home) == nil,
              Driver.resolved(a.executable).utf8.elementsEqual(a.executable.utf8),
              Flavor.lexical(a.dataRoot).utf8.elementsEqual(a.dataRoot.utf8),
              let support = RunnerBinding.directory(paths.support.path),
              let adopted = EngineFile<Adoption>(paths: paths, name: paths.adoption.lastPathComponent,
                                                 strictJSON: true, expectedFolder: support).read().value,
              adopted == a, adopted.executable.utf8.elementsEqual(a.executable.utf8),
              adopted.dataRoot.utf8.elementsEqual(a.dataRoot.utf8),
              JSONFile.read(AppLeaveRecord.self, at: paths.leave.appendingPathExtension("completed")) == .absent,
              let data = RunnerBinding.dataFolder(a.dataRoot),
              let executable = RunnerBinding.plain(a.executable) else { return nil }

        return runnerRecords(a, intent: expected, suspended: suspended, support: support, data: data, executable: executable)
    }

    // Reads only immutable configuration, files, kernel observations and
    // the synchronized termination flag. No queue-confined update state.
    private func runnerRecords(_ a: Adoption, intent expected: Intent, suspended: ProcessIdentity?,
                               support: ItemIdentity, data: ItemIdentity, executable: ItemIdentity) -> RunnerBinding.Local? {
        let records = readRecords()
        guard records.adoption == .value(a), !records.launch.isNotKnown, !records.pending.isNotKnown else { return nil }
        let root = DataRoot(a.dataRoot)
        guard let host = RunnerBinding.dataFolder(root.host.path, inside: true),
              let lockID = RunnerBinding.plain(root.intentLock.path) else { return nil }
        // The CLI holds this lock for a moment around its own reads and writes.
        guard let lock = FileLock(root.intentLock, exclusive: false, limit: 0.2, createFolder: false) else { return nil }
        // This read follows no link at all, and one may lead to the data folder.
        let folder = URL(fileURLWithPath: Driver.resolved(root.host.path))
        let intent = EngineFile<Intent>(paths: HostPaths(support: folder), name: root.intent.lastPathComponent,
                                        strictJSON: true).read()
        lock.unlock()
        guard intent == .value(expected) else { return nil }
        var launch = records.launch.value
        if let suspended {
            guard launch?.phase == .spawned, launch?.process == suspended, launch?.neverRan == false,
                  launch?.purpose == .ordinary, launch?.intentCounter == expected.counter,
                  Proc.state(of: suspended) == .alive(stopped: true), isThisLaunch(suspended) else { return nil }
            launch = nil
        }
        guard RunnerBinding.plain(root.intentLock.path) == lockID,
              let lease = RunnerBinding.lease(root, launch: launch),
              let stamp = RunnerBinding.stamp(a.executable), !terminating else { return nil }
        return RunnerBinding.Local(support: support, data: data, host: host, lock: lockID, executable: executable,
                                   seconds: stamp.tv_sec, nanos: stamp.tv_nsec, records: records, primary: lease)
    }
}

struct RunnerBinding: Equatable {
    let store: RunnerStore
    let local: Local
    var primary: Primary { local.primary }

    struct Local: Equatable, Sendable {
        let support: ItemIdentity
        let data: ItemIdentity
        let host: ItemIdentity
        let lock: ItemIdentity
        var executable: ItemIdentity
        var seconds: Int
        var nanos: Int
        var records: Records
        let primary: Primary

        func sameProgram(as other: Self) -> Bool {
            executable == other.executable && seconds == other.seconds && nanos == other.nanos
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.local == rhs.local
    }

    static func directory(_ path: String) -> ItemIdentity? { own(UpdateStaging.openFolder(path, home: "/")) }

    /// Briglia's data folder, or another assistant's. A link may lead to it: people move these folders to another
    /// disk. A folder `inside` one of them is never a link itself.
    static func dataFolder(_ path: String, inside: Bool = false) -> ItemIdentity? {
        own(open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | (inside ? O_NOFOLLOW : 0)))
    }

    private static func own(_ fd: Int32?) -> ItemIdentity? {
        guard let fd, fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_mode & 0o022 == 0 else { return nil }
        return InstallFS.identity(of: fd)
    }

    static func plain(_ path: String) -> ItemIdentity? {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
              st.st_uid == getuid(), st.st_mode & 0o022 == 0, case .item(let identity) = ItemIdentity.of(path)
        else { return nil }
        return identity
    }

    static func stamp(_ path: String) -> timespec? {
        var st = stat()
        return lstat(path, &st) == 0 ? st.st_ctimespec : nil
    }

    enum Primary: Equatable, Sendable {
        case vacant(ItemIdentity?)
        case hosted(ItemIdentity, Proc.Image, ProcessIdentity, String)
    }

    static func lease(_ root: DataRoot, launch: LaunchRecord?) -> Primary? {
        guard launch == nil || launch?.phase == .running || launch?.phase == .ended else { return nil }
        let path = root.lease.path
        let before = ItemIdentity.of(path)
        if before != .absent, plain(path) == nil { return nil }
        let look = Lease.look(root)
        guard !look.notKnown, ItemIdentity.of(path) == before else { return nil }
        if !look.held {
            if let launch, launch.phase == .running {
                guard let p = launch.process, Proc.state(of: p) == .gone else { return nil }
            }
            if before == .absent { return .vacant(nil) }
            guard let identity = plain(path) else { return nil }
            return .vacant(identity)
        }
        guard let lease = plain(path), let launch, launch.phase == .running, !launch.neverRan, RunnerAction.id(launch.nonce),
              let p = launch.process, Proc.state(of: p) == .alive(stopped: false),
              case .found(let info) = Proc.info(p.pid), info.ppid == getpid(), info.uid == getuid(),
              let image = Proc.image(of: p.pid) else { return nil }
        // A held lease alone doesn't identify the holder. Corroborate the
        // PID with the recorded child and its authenticated socket image.
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var prefix = [UInt8](repeating: 0, count: 32)
        let n = pread(fd, &prefix, prefix.count, 0)
        guard n > 0, prefix.prefix(n).starts(with: "\(p.pid) ".utf8),
              InstallFS.identity(of: fd) == lease, plain(path) == lease else { return nil }
        return .hosted(lease, image, p, launch.nonce)
    }
}

private struct RunnerClient {
    let context: RunnerContext
    let action: RunnerAction
    let binding: RunnerBinding
    let environment: [String: String]
    let socketLimit: Double

    struct Outcome {
        let reply: RunnerReply
        let request: RunnerRequest?
        // Don't publish an observation queued behind a slow driver pass.
        let expires: DispatchTime
        let namesAnotherList: Bool

        init(reply: RunnerReply, request: RunnerRequest?, expires: DispatchTime = .now() + 2, namesAnotherList: Bool = false) {
            self.reply = reply
            self.request = request
            self.expires = expires
            self.namesAnotherList = namesAnotherList
        }
    }

    private struct Observation {
        let supervisor: Bool
        let hasExtras: Bool
        let direct: Bool
        let primary: RunnerContext.Owner?
    }

    private func capture(_ verb: String, input: Data?, limit: Double, direct: Bool = false,
                         ready: (Proc.Image) -> Bool) -> (status: Int32, output: Data)? {
        let path = context.adoption.executable
        var childEnvironment = environment
        if direct {
            guard context.ordinary, verb == "extras-runner", input != nil,
                  let command = Driver.runnerCommandEnvironment(environment) else { return nil }
            childEnvironment = command
        }
        return Spawn.captureChecked(executable: path, arguments: ["setup-api", verb], environment: childEnvironment,
                                    input: input, limit: limit, maxBytes: input == nil ? 1 << 20 : 16_384) { image in
            Spawn.cdhash(of: image, runningFile: path) == context.cdhash && ready(image)
        }
    }

    private func ready(_ driver: Driver) -> Bool {
        driver.queue.sync { driver.runnerBinding(context) == binding }
    }

    /// Never reuse the ordinary discovery cache. Validate the actual responder
    /// as well as the child (a launcher could forward to a different image).
    private func observe(driver: Driver) throws -> Observation {
        let a = context.adoption
        guard ready(driver),
              let result = capture("discover", input: nil, limit: 10, ready: { _ in ready(driver) }),
              result.status == 0, let o = JSONShape.hostObject(result.output),
              o["responder_cdhash"] as? String == context.cdhash, OwnerActivity.count(o["host_api"]) == 1,
              let discovery = Discovered.decode(result.output),
              discovery.dataRoot?.utf8.elementsEqual(a.dataRoot.utf8) == true else { throw Failure.unverified }
        guard let facts = discovery.runner else {
            if (o["assistants"] as? [String: Any])?["runner_api"] == nil { throw Failure.unsupported }
            throw Failure.unverified
        }
        if context.ordinary {
            guard let version = context.ordinaryVersion, discovery.version.utf8.elementsEqual(version.utf8),
                  driver.queue.sync(execute: { driver.runnerCapabilities(o)?.contains("unified_updates") == true })
            else { throw Failure.unverified }
        }
        guard discovery.registry == true, facts.mainGeneration == context.mainGeneration,
              let extras = facts.hasExtras, let supervisor = discovery.supervisor,
              context.hasExtras.map({ $0 == extras }) ?? true else { throw Failure.unverified }
        var primary: RunnerContext.Owner?
        if case .hosted(_, let image, let process, let nonce) = binding.primary {
            let verify: (Int32) -> Bool = { [context] fd in
                guard let info = AppSocket.peer(fd), info.pid == process.pid, info.startTime == process.startTime,
                      info.ppid == getpid(), Proc.image(of: process.pid) == image else { return false }
                return Spawn.cdhash(of: image, runningFile: a.executable) == context.cdhash
            }
            let ref = UpdateNotice.freshID()
            let socket = DataRoot(a.dataRoot).socket
            guard case .success(let raw) = AppSocket.request(["type": "host_status"], on: socket,
                expecting: "host_status_result", ref: ref, limit: socketLimit, verifyPeer: verify)
            else { throw Failure.unverified }
            let now = Int(Date().timeIntervalSince1970)
            guard let owner = OwnerStatus.decode(raw),
                  OwnerActivity.count(raw["pid"]) == Int(process.pid),
                  OwnerActivity.count(raw["start_time"]) == process.startTime,
                  OwnerActivity.count(raw["host_api"]) == 1, owner.ownerKind == "host",
                  (raw["owner"] as? [String: Any])?["nonce"] as? String == nonce,
                  RunnerAction.id(owner.instanceID), let number = owner.image, number > 0,
                  owner.dataRoot?.utf8.elementsEqual(a.dataRoot.utf8) == true,
                  owner.updates?.executable == a.executable, let report = RunnerContext.Owner(owner),
                  owner.intentCounter == context.intent.counter, owner.registry == true,
                  owner.runner == facts, owner.supervisor == supervisor,
                  Proc.image(of: process.pid) == image else { throw Failure.unverified }
            if context.ordinary {
                guard owner.updates?.executable?.utf8.elementsEqual(a.executable.utf8) == true,
                      owner.version.utf8.elementsEqual(discovery.version.utf8),
                      owner.sequence == OwnerActivity.count(o["sequence"]), context.owner != nil
                else { throw Failure.unverified }
            }
            if !context.ordinary || binding.local.records.pending.value?.updateHandover == true {
                guard RunnerContext.Owner.reported(owner, now: now) else { throw Failure.unverified }
            }
            switch action {
            case .start, .retry:
                guard raw["admission"] as? String == "open" else { throw Failure.unverified }
            default: break
            }
            primary = report
            if let expected = context.owner {
                guard expected == report, owner.version == discovery.version,
                      owner.capabilities?.contains("unified_updates") == true
                else { throw Failure.unverified }
                switch action {
                case .start, .retry:
                    guard owner.updates?.explicitlyIdle == true else { throw Failure.unverified }
                default: break
                }
            }
        }
        if context.owner != nil && primary == nil { throw Failure.unverified }
        guard ready(driver) else { throw Failure.unverified }
        // Only a capability advertised on the checked wire opts this helper
        // into the parent contract. Unscoped requests keep their old environment.
        let direct = context.ordinary && (o["capabilities"] as? [String])?.contains("unified_updates") == true
        return Observation(supervisor: supervisor, hasExtras: extras, direct: direct, primary: primary)
    }

    private enum Failure: Error { case unsupported, unverified }

    func perform(driver: Driver) -> Outcome {
        dispatchPrecondition(condition: .onQueue(driver.runnerIO))
        let path = URL(fileURLWithPath: context.adoption.executable)
        guard UpdateIdentity.cdhash(path) == context.cdhash else { return Outcome(reply: .uncertain, request: nil) }
        let before: Observation
        do { before = try observe(driver: driver) }
        catch Failure.unsupported { return Outcome(reply: .unsupported, request: nil) }
        catch { return Outcome(reply: .uncertain, request: nil) }
        guard context.supervisor.map({ $0 == before.supervisor }) ?? true else {
            return Outcome(reply: .superseded, request: nil)
        }
        if let instance = action.instance, instance == before.primary?.instance {
            return Outcome(reply: .refused(.invalid), request: nil)
        }
        guard let request = driver.queue.sync(execute: { () -> RunnerRequest? in
            guard driver.runnerBinding(context) == binding else { return nil }
            return binding.store.reserve(action)
        }), let input = request.input() else { return Outcome(reply: .uncertain, request: nil) }

        let limit: Double
        switch action {
        case .stop, .drain: limit = 75
        case .start, .retry: limit = 45
        case .status: limit = 20
        }
        guard let result = capture("extras-runner", input: input, limit: limit, direct: before.direct, ready: { _ in
            driver.queue.sync {
                driver.currentAuthority(action, context, binding) &&
                    driver.runnerBinding(context) == binding && binding.store.current(request)
            }
        }), result.status == 0 else { return Outcome(reply: .uncertain, request: request) }
        let expires = DispatchTime.now() + 2
        guard let after = try? observe(driver: driver),
              before.primary == after.primary, before.hasExtras == after.hasExtras, before.direct == after.direct,
              UpdateIdentity.cdhash(path) == context.cdhash else {
            return Outcome(reply: .uncertain, request: request)
        }
        let reply = request.decode(result.output, exit: result.status, supervisor: after.supervisor,
                                   hasExtras: after.hasExtras, primary: after.primary?.instance)
        return Outcome(reply: reply, request: request, expires: expires, namesAnotherList: request.namesAnotherList(result.output))
    }
}
