import SwiftUI
import AppKit
import BrigliaUI
import HostKit

// Briglia for Mac: the window and the menu-bar item. It asks the starter
// for things over XPC and shows what the starter reports; it never starts,
// signals or looks for a Briglia process by itself.

let arguments = CommandLine.arguments
#if DRIVER && B7_GUEST && V9_GUEST
if arguments.dropFirst().elementsEqual([String(describing: "--v9-interrupt" as StaticString)]) {
    exit(V9Interruption.run() ? 0 : 1)
}
#endif
// The guard of an update's proof (Beta B design §8.6; B6 part 2b-ii-a round 4): when this window is the updater, this same
// program guards each proof's child (its process group, the proof's deadline, the updater's end). Nothing else runs.
if arguments.count > 1, arguments[1] == ProofGuard.mode {
    ProofGuard.run(Array(arguments.dropFirst(2)))
}
// Proof B of an update's swap (Beta B design §8.6, §18 N8): this window's program runs from the new bundle. It says it is
// ready, stays alive while the updater checks its live image, and answers once it is told so. No window opens, nothing
// is read or recovered.
if let i = arguments.firstIndex(of: "--update-verify"), arguments.count > i + 1 {
    // Its own deadline first: it ends at the proof's limit, and at once when its updater is gone (round 2, finding 5).
    ProofDeadline.arm(arguments)
    #if DRIVER
    if VMRun.take("proof_b") { exit(1) }
    #endif
    let txn = arguments[i + 1]
    print("ready \(txn)")
    fflush(stdout)
    guard readLine() == "checked" else { exit(1) }
    print("ok \(txn)")
    fflush(stdout)
    exit(0)
}
#if TESTER
// The tester build writes nothing outside the test assistant's root: no pictures to a place named here.
if let mode = arguments.first(where: { $0 == "--screenshots" || $0 == "--anim-preview" }) {
    FileHandle.standardError.write(Data("\(mode) is not part of the tester build\n".utf8))
    exit(64)
}
#else
if let i = arguments.firstIndex(of: "--anim-preview") {
    var options = arguments.dropFirst(i + 1)
    func usage() -> Never {
        FileHandle.standardError.write(Data("usage: --anim-preview <out-dir> [--quick] [--size S] [--appearance light|dark|both]\n".utf8))
        exit(64)
    }
    guard let path = options.popFirst(), !path.hasPrefix("--") else { usage() }
    var side: CGFloat?
    var appearance = Screenshots.AnimationAppearance.light
    var quick = false
    while let key = options.popFirst() {
        if key == "--quick" { quick = true; continue }
        guard let value = options.popFirst() else { usage() }
        switch key {
        case "--size":
            guard let size = Double(value), size.isFinite, size > 0, size <= Theme.mainSize.width else { usage() }
            side = CGFloat(size)
        case "--appearance":
            guard let mode = Screenshots.AnimationAppearance(rawValue: value) else { usage() }
            appearance = mode
        default: usage()
        }
    }
    do {
        try MainActor.assumeIsolated {
            let count = try Screenshots.writeAnimation(to: URL(fileURLWithPath: path), side: side,
                                                       appearance: appearance, quick: quick)
            print("wrote \(count) frames at \(Screenshots.animationFPS(quick: quick)) fps")
        }
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("animation preview failed: \(error)\n".utf8))
        exit(1)
    }
}
if let i = arguments.firstIndex(of: "--screenshots"), arguments.count > i + 1 {
    // Every window state as a picture, from fixed values. Nothing is contacted.
    let only = arguments.firstIndex(of: "--only").flatMap { arguments.count > $0 + 1 ? arguments[$0 + 1] : nil }
    do {
        let count = try MainActor.assumeIsolated {
            try Screenshots.writeAll(to: URL(fileURLWithPath: arguments[i + 1]), only: only)
        }
        print("wrote \(count) pictures")
        exit(count > 0 ? 0 : 1)
    } catch {
        FileHandle.standardError.write(Data("--screenshots failed. \(error)\n".utf8))
        exit(1)
    }
}
#endif

#if LAB || DRIVER
if arguments.contains("--lab-status") {
    // What the system says about the lab starter's background item.
    print(MainActor.assumeIsolated { AppModel.backgroundItemStatus() })
    exit(0)
}
if arguments.contains("--lab-unregister") {
    // The lab's teardown: the lab starter leaves launchd's list again.
    MainActor.assumeIsolated { AppModel.unregisterBackgroundItem() }
    exit(0)
}
if let problem = MainActor.assumeIsolated({ LabScript.argumentsProblem() }) {
    FileHandle.standardError.write(Data("lab: \(problem)\n".utf8))
    exit(64)
}
#endif

// A lab or tester build does not start when its root, or the support folder in it, is a symbolic link.
// The VM build starts only inside a virtual Mac.
if let problem = Flavor.startProblem() {
    FileHandle.standardError.write(Data("not starting: \(problem)\n".utf8))
    exit(78)
}

BrigliaApp.main()
