import Foundation

/// What differs between the real app and a lab build. A lab build has its
/// own bundle identifier, launchd label and support folder, looks for
/// Briglia only inside its lab root, and gives the child private storage
/// roots, so it can neither register against nor adopt the real install.
///
/// The tester build (`-DLAB -DTESTER`, "Briglia Test") is the lab build pointed at the separate test
/// assistant in `~/.local/briglia-tester` instead of the lab root: it finds only that assistant's
/// executable, gives every CLI process exactly that assistant's own roots (as its `bin/env.sh` does),
/// adopts only an install whose data root is that assistant's, keeps its own records inside that root,
/// and, like every lab build, opens nothing outside the app and never looks at protected places.
/// The script driver build (`-DDRIVER`) has its own identity and fixed local update policy.
/// It reaches the release's places, so it is for a disposable virtual Mac only.
public enum Flavor {
    #if DRIVER && LAB
    #error("The VM and lab flavours are mutually exclusive")
    #elseif DRIVER
    public static let isLab = false
    public static let bundleID = "com.permaevidence.briglia.mac.vm"
    public static let supportFolderName = "Briglia VM"
    public static let appName = "Briglia VM"
    #elseif LAB && TESTER
    public static let isLab = true
    public static let bundleID = "com.permaevidence.briglia.mac.test"
    public static let supportFolderName = "Briglia Test"
    public static let appName = "Briglia Test"
    #elseif LAB
    public static let isLab = true
    public static let bundleID = "com.permaevidence.briglia.mac.lab"
    public static let supportFolderName = "Briglia Lab"
    public static let appName = "Briglia Lab"
    #else
    public static let isLab = false
    public static let bundleID = "com.permaevidence.briglia.mac"
    public static let supportFolderName = "Briglia"
    public static let appName = "Briglia"
    #endif
    public static let hostLabel = bundleID + ".host"
    public static let machService = hostLabel + ".xpc"
    /// Plain-HTTP update addresses on 127.0.0.1: lab and VM builds only. In a release build the transport has no
    /// such setting at all, so this is only what the lab and VM call sites pass.
    #if LAB || DRIVER
    public static let allowsLoopbackUpdates = true
    #else
    public static let allowsLoopbackUpdates = false
    #endif
    public static let agentPlistName = hostLabel + ".plist"
    public static let teamID = "D3NH2BPWCU"
    /// The starter contract version given to the child in `BRIGLIA_HOST`.
    public static let hostContract = "mac-app/1"
    public static let hostAPIMax = 1
    /// The lowest `host_api` this app can manage.
    public static let minimumHostAPI = 1
    public static let build = "0.1.0-beta-a.1"

    public static func displayVersion(in info: [String: Any]? = Bundle.main.infoDictionary) -> String {
        guard let version = info?["CFBundleShortVersionString"] as? String, !version.isEmpty else { return build }
        return version
    }

    /// This build's release sequence and version, as its signed manifest states them (design §8.2, §8.5). Stamped by
    /// the release workflow (B8); a development build is 0 and 0.0.0, so any release is newer than it.
    public static let releaseSequence = 0
    public static let releaseVersion = "0.0.0"

    #if LAB
    #if TESTER
    /// The test assistant's own root, fixed: nothing in the environment can point this build elsewhere.
    public static func labRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".local/briglia-tester")
    }
    /// The test assistant's executable, under its private name (its own preference domain).
    public static func labExecutable(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        labRoot(home: home).appendingPathComponent("bin/briglia-tester")
    }
    #else
    /// The lab root: `<home>/.cache/briglia-mac-app/lab/root` unless the environment names another.
    /// It does not exist in a release build.
    public static func labRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        if let override = ProcessInfo.processInfo.environment["BRIGLIA_MAC_LAB_ROOT"], override.hasPrefix("/") {
            return URL(fileURLWithPath: override)
        }
        return home.appendingPathComponent(".cache/briglia-mac-app/lab/root")
    }
    /// The lab's CLI: the stand-in, or a privately named copy of a real build.
    public static func labExecutable(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        labRoot(home: home).appendingPathComponent("bin/briglia-maclab")
    }
    #endif

    /// The lab's access probe. A lab build never looks at protected places: a refused look lists
    /// the program under Full Disk Access in System Settings, a trace the lab's teardown could
    /// not remove. `<lab root>/probe.json` holds the errnos the probe is to report
    /// (`{"database": 1, "Mail": 1}`); without a readable file the answer is "refused everywhere".
    /// There is no way to make a lab build run the real probe.
    public static func labProbe(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String: Int32] {
        let file = labRoot(home: home).appendingPathComponent("probe.json")
        // Never through a link: a leftover link would make this read another file.
        var data = Data()
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let n = read(fd, &buffer, buffer.count)
            if n > 0 { data = Data(buffer[0 ..< n]) }
            close(fd)
        }
        guard !data.isEmpty, let staged = try? JSONDecoder().decode([String: Int32].self, from: data) else {
            return ["database": EPERM, "Mail": EPERM, "Safari": EPERM, "Messages": EPERM]
        }
        return staged
    }
    #endif

    /// The private storage roots a lab build gives every CLI process it starts; empty in a release build.
    public static func privateRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String: String] {
        #if DRIVER && B7_GUEST
        var env = ["BRIGLIA_DEV_SIWC_ISSUER": "http://127.0.0.1:47393",
                   "BRIGLIA_TELEGRAM_API_BASE": "http://127.0.0.1:47393/bot",
                   "BRIGLIA_EXPERIMENTAL_PHONE": "1",
                   "BRIGLIA_PHONE_LAB_RELAYS": "ws://127.0.0.1:47394,ws://127.0.0.1:47395",
                   "BRIGLIA_TEST_LANDING_ROOT": VMRun.root.appendingPathComponent("landing").path]
        // The global probe override also redirects OpenRouter. Use it only for Telegram fixtures.
        if FileManager.default.fileExists(atPath: VMRun.root.appendingPathComponent("telegram-probe").path) {
            env["BRIGLIA_DEV_PROBE_BASE"] = "http://127.0.0.1:47393"
        }
        return env
        #elseif LAB && TESTER
        // Exactly what ~/.local/briglia-tester/bin/env.sh gives the test assistant (PATH comes from the tool folders).
        let root = labRoot(home: home)
        return ["XDG_CONFIG_HOME": root.appendingPathComponent("config").path, "XDG_DATA_HOME": root.appendingPathComponent("data").path,
                "XDG_CACHE_HOME": root.appendingPathComponent("cache").path, "TMPDIR": root.appendingPathComponent("tmp").path + "/",
                "BRIGLIA_TEST_LANDING_ROOT": root.appendingPathComponent("landing").path, "BRIGLIA_EXPERIMENTAL_PHONE": "1",
                // `/exportmind` writes into this folder instead of the real Desktop (a development build honours it):
                // the app's Briglia touching the real Desktop would put macOS's question in front of the user.
                "BRIGLIA_TEST_EXPORT_HOME": root.appendingPathComponent("export").path]
        #elseif LAB
        let root = labRoot(home: home)
        return ["XDG_CONFIG_HOME": root.appendingPathComponent("config").path, "XDG_DATA_HOME": root.appendingPathComponent("data").path]
        #else
        return [:]
        #endif
    }

    /// The only data root a lab or tester build may adopt (its own); nil in a release build, which adopts
    /// whatever its fixed places hold.
    public static func expectedDataRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        #if LAB
        return labRoot(home: home).appendingPathComponent("data/briglia").path
        #else
        return nil
        #endif
    }

    /// The only executable a lab or tester build may run (its own CLI, at exactly that path); nil in a release build.
    public static func onlyExecutable(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        #if LAB
        return labExecutable(home: home).path
        #else
        return nil
        #endif
    }

    /// Where a release build looks for Briglia: a lab or tester build's own executable must never be the same file.
    public static func releasePlaces(home: URL) -> [String] {
        [home.appendingPathComponent(".local/bin/briglia").path, "/usr/local/bin/briglia"]
    }

    /// The child's PATH gets the standard folders that exist (~/.local/bin, Homebrew, …) in a release build only.
    /// A lab or tester build gives exactly the folders recorded for it and the system's: ~/.local/bin holds the real
    /// install's `briglia`, which a bare `briglia` typed in the test assistant's shell must never reach.
    public static var addsStandardFolders: Bool { !isLab }

    /// "Read from my shell" (the user's login shell, in the real home) only in a release build.
    public static var readsShell: Bool { !isLab }

    /// A lab or tester build does not start when its root, or the support folder in it, is a symbolic link
    /// (a leftover link would lead its records elsewhere). nil when nothing is wrong, or in a release build.
    public static func rootProblem(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        #if LAB
        return linkProblem(root: labRoot(home: home))
        #else
        return nil
        #endif
    }

    /// Why this build does not start on this Mac; nil when it may. The VM build uses the release's own places, so
    /// opened by mistake outside a virtual Mac it would work on the real installation.
    public static func startProblem() -> String? {
        #if DRIVER
        guard isVirtualMac() else { return "not_a_virtual_mac" }
        #endif
        return rootProblem()
    }

    #if DRIVER
    static func isVirtualMac() -> Bool {
        var present: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.hv_vmm_present", &present, &size, nil, 0) == 0, present == 1 { return true }
        var model = [CChar](repeating: 0, count: 256)
        size = model.count - 1
        return sysctlbyname("hw.model", &model, &size, nil, 0) == 0 && String(cString: model).hasPrefix("VirtualMac")
    }
    #endif

    /// An absolute path with `.`, `..` and empty parts removed by its text alone: no link is resolved and the file
    /// system is not asked (Foundation's standardizing would also turn /private/var into /var).
    public static func lexical(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
    }

    /// The folders of a lab or tester root that its app, its starter and the CLI it starts use.
    public static let checkedFolders = ["support", "support/host", "support/host/logs", "support/runs", "export", "data", "data/briglia",
                                        "data/briglia/host", "data/briglia-profiles", "config", "config/briglia", "config/briglia-profiles", "cache", "tmp", "landing", "bin"]

    /// The root is reached through a link, or it or one of `checkedFolders` is a symbolic link (each may be missing:
    /// it is then created as a folder). A leftover link would lead the build's records, log and CLI elsewhere.
    public static func linkProblem(root: URL) -> String? {
        var st = stat()
        guard root.path == lexical(root.path) else { return "not_plain:" + root.lastPathComponent }
        if lstat(root.path, &st) == 0, st.st_mode & S_IFMT == S_IFLNK { return "link:" + root.lastPathComponent }
        // The deepest part of the path that exists (the root itself, or an ancestor when the root is not there yet)
        // must be itself: a linked ancestor would put everything created below it elsewhere.
        var existing = root.path
        while existing != "/", lstat(existing, &st) != 0 { existing = (existing as NSString).deletingLastPathComponent }
        if let r = realpath(existing, nil) {
            let real = String(cString: r)
            free(r)
            if real != existing { return "linked:" + root.lastPathComponent }
        }
        for folder in checkedFolders {
            if lstat(root.appendingPathComponent(folder).path, &st) == 0, st.st_mode & S_IFMT == S_IFLNK { return "link:" + folder }
        }
        return nil
    }

    /// Whether a data root reported by `discover` may be adopted: absolute, and the expected one when there is one.
    public static func dataRootFits(_ root: String, expected: String?) -> Bool {
        guard root.hasPrefix("/") else { return false }
        guard let expected else { return true }
        // Taken as written, never normalized: `..` after a linked folder leads somewhere the text does not say.
        guard root == lexical(root), root == expected else { return false }
        let clean = root
        // The right name is not enough: a data root that exists must be itself, with no link on the way to it.
        guard let r = realpath(clean, nil) else { return true }
        defer { free(r) }
        return String(cString: r) == clean
    }

    /// The folder of everything the app and the starter store for themselves.
    public static func supportFolder(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        #if LAB
        return labRoot(home: home).appendingPathComponent("support")
        #else
        return home.appendingPathComponent("Library/Application Support/\(supportFolderName)")
        #endif
    }

    /// The code-signing requirement each side of the XPC connection demands of the other.
    public static func peerRequirement(identifier: String) -> String {
        // This team's Developer ID, and nothing else: not a development identity, not another team.
        "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]"
    }
}
