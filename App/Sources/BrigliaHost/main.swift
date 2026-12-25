import Foundation
import AppKit
import HostKit
import ServiceManagement

// The starter: a launchd agent inside the app bundle, in the user's
// graphical session. It follows the stored intent, launches `briglia daemon`
// and stays its parent, and answers the app over XPC. It contains no Briglia
// logic and takes no path, argument or environment value from a message.

let arguments = CommandLine.arguments
// The guard of an update's proof (Beta B design §8.6; B6 part 2b-ii-a round 4): this program, started by its own updater,
// runs one proof's child in a process group of its own and ends the group at the proof's deadline, or at once when the
// updater is gone. It touches no record, folder or process outside that group, so it runs before everything else.
if arguments.count > 1, arguments[1] == ProofGuard.mode {
    ProofGuard.run(Array(arguments.dropFirst(2)))
}
// Proof A of an update's swap (Beta B design §8.6, §18 N8): this starter's program runs from the new bundle. It touches no
// record, folder or process and recovers nothing: it only shows that it starts, so it runs before everything else.
if arguments.count > 1, arguments[1] == "--selftest" {
    // Its own deadline first: it ends at the proof's limit, and at once when its updater is gone (round 2, finding 5).
    ProofDeadline.arm(arguments)
    #if DRIVER
    if VMRun.take("proof_a") { exit(1) }
    #endif
    #if DEBUG
    ProofDeadline.stallForTests()
    #endif
    guard Bundle.main.bundleIdentifier != nil, Bundle.main.infoDictionary?["CFBundleShortVersionString"] != nil else { exit(1) }
    // Only the downloaded copy's health probe asks. SMAppService resolves the plist in the
    // calling bundle, so the status must come from here. Proof A still only tests startup.
    if arguments.contains("--check-background") {
        let status = SMAppService.agent(plistName: Flavor.agentPlistName).status
        exit(PlacementProbeExit(status: status).rawValue)
    }
    exit(0)
}
// The keeper of one Telegram pairing session, for the app (Beta B design §6.3): it touches no root, record or folder,
// so it runs before anything else.
if arguments.count > 1, arguments[1] == TelegramKeeper.mode {
    TelegramKeeper.run(Array(arguments.dropFirst(2)))
}
// A lab or tester build does not start when its root, or the support folder in it, is a symbolic link: its
// records and its log would go wherever the link leads. The VM build does not start outside a virtual Mac.
// It stays idle (launchd would only start it again).
if let problem = Flavor.startProblem() {
    FileHandle.standardError.write(Data("starter: not starting: \(problem)\n".utf8))
    while true { sleep(3600) }
}

if arguments.count > 1, arguments[1] == "__probe" {
    // The fixed access probe, in a fresh child: one errno per probe path. A lab or tester build never looks at
    // a protected place, also when this mode is started by hand: it answers what is staged (after the root check
    // above, so that a linked root is not read either).
    let home = FileManager.default.homeDirectoryForCurrentUser
    let observed = AccessProbe.staged(home: home) ?? AccessProbe.observe(home: home.path)
    FileHandle.standardOutput.write((try? JSONEncoder().encode(observed)) ?? Data("{}".utf8))
    exit(0)
}

#if DRIVER && B7_GUEST && V9_GUEST
if arguments.count == 1 { V9Interruption.waitBeforeRecovery() }
#endif

let executable = Bundle.main.executablePath ?? arguments[0]
let updatePolicy = UpdatePolicy.current
var config = DriverConfig.standard(starterExecutable: executable, updatePolicy: updatePolicy)
let enclosing = URL(fileURLWithPath: executable).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
config.openForUpdate = { reply in
    DispatchQueue.main.async {
        guard !Flavor.isLab, enclosing.pathExtension == "app",
              enclosing.appendingPathComponent(UpdateStagedCheck.starterPath).path == executable,
              Bundle(url: enclosing)?.bundleIdentifier == Flavor.bundleID,
              SMAppService.agent(plistName: Flavor.agentPlistName).status == .enabled else { return reply(false) }
        // A hint only. Reuse an existing instance and never pass arguments.
        NSWorkspace.shared.openApplication(at: enclosing, configuration: NSWorkspace.OpenConfiguration()) { running, error in
            reply(running != nil && error == nil)
        }
    }
}
// Recovery may itself start both verification children. Neither enters this path. If recovery put the previous
// bundle back, let launchd start its starter before any normal pass.
let swapper = UpdateSwapper(paths: config.paths, policy: updatePolicy, proofs: .system())
let starterURL = URL(fileURLWithPath: executable)
let recovery = swapper.starterStart(executable: starterURL)
if recovery == .rolledBack { exit(0) }
if recovery == .damaged, let t = UpdateTransactionFile.read(config.paths).value, t.replacement != nil,
   URL(fileURLWithPath: t.installed).appendingPathComponent(UpdateStagedCheck.starterPath).path == starterURL.path { exit(0) }
let logger = HostLog(file: config.paths.starterLog)
logger.write("starter \(Flavor.displayVersion()) starting (lab: \(Flavor.isLab))")
let driver = Driver(config: config) { logger.write($0) }

let service = HostService(driver: driver, peerRequirement: Flavor.peerRequirement(identifier: Flavor.bundleID))
let listener = NSXPCListener(machServiceName: Flavor.machService)
listener.delegate = service
listener.resume()

// launchd ends the starter with SIGTERM (logout, shutdown, the background item turned off).
signal(SIGTERM, SIG_IGN)
// Not on the driver's queue: a pass in flight (a version check, a sweep, a socket wait) must not
// delay the child's SIGTERM, nor go on to spawn or resume anything.
let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue.global(qos: .userInitiated))
term.setEventHandler {
    logger.write("SIGTERM: shutting down")
    driver.beginShutdown()
    let done = DispatchSemaphore(value: 0)
    driver.queue.async {
        driver.shutDown()
        done.signal()
    }
    // launchd allows 40 s (ExitTimeOut); the starter leaves before that whatever a pass is waiting for.
    _ = done.wait(timeout: .now() + 30)
    exit(0)
}
term.resume()

driver.start()

// Update checks (Beta B design §8.5): at launch and once a day, on their own task; the window shows what they find.
let updates = UpdateSchedule(
    makeChecker: { UpdateChecker(policy: updatePolicy, transport: URLSessionUpdateTransport(allowLoopbackHTTP: Flavor.allowsLoopbackUpdates),
                                 records: UpdateRecordsFile(paths: config.paths)) },
    cleanUp: { UpdateStaging.cleanUp(config.paths) },
    log: { logger.write($0) })
updates.start()

dispatchMain()
