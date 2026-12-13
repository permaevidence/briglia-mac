import Foundation
import Darwin

/// The fixed access probe (plan §7.5). It takes no parameter: nothing sent
/// over XPC chooses a path. It runs in a fresh child of the starter, so the
/// answer is what a newly started Briglia would get. It reports what it
/// observed and never more.
///
/// Probe set of this build: the privacy database (readable only with full
/// access) and the Mail, Safari and Messages data that exist. All of these
/// answer a refusal silently. Desktop, Documents and Downloads are NOT
/// looked at: a first look there can raise a system prompt per folder, and
/// the screen must never cause one by watching.
public enum AccessProbe {
    public enum State: String, Codable, Sendable { case full, partial, notDetected = "not_detected", couldNotCheck = "could_not_check" }

    public struct Report: Codable, Equatable, Sendable {
        public var state: State
        /// Protected places the probe looked at and found refused (names, not paths).
        public var unavailable: [String]
    }

    private static let protectedFolders = ["Mail", "Safari", "Messages"]

    public static func paths(home: String) -> (database: String, folders: [(name: String, path: String)]) {
        (home + "/Library/Application Support/com.apple.TCC/TCC.db",
         protectedFolders.map { ($0, home + "/Library/" + $0) })
    }

    /// The child's side: one errno per probe path (0: readable; ENOENT: not on this account).
    public static func observe(home: String) -> [String: Int32] {
        let set = paths(home: home)
        var result: [String: Int32] = [:]
        let fd = open(set.database, O_RDONLY | O_CLOEXEC)
        if fd >= 0 { result["database"] = 0; close(fd) } else { result["database"] = errno }
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
        // The home can be reached through links (including /var). When folder reads
        // can establish full access, refuse links at both components below it.
        let fallback = result["database"] == ENOENT
        let library = fallback ? open(home + "/Library", flags | O_NOFOLLOW) : -1
        if fallback && library < 0 {
            let failure = errno
            for folder in set.folders { result[folder.name] = failure }
            return result
        }
        defer { if library >= 0 { close(library) } }
        for folder in set.folders {
            let dir = fallback ? openat(library, folder.name, flags | O_NOFOLLOW) : open(folder.path, flags)
            if dir >= 0 { result[folder.name] = 0; close(dir) } else { result[folder.name] = errno }
        }
        return result
    }

    /// The four states, from the errnos alone.
    public static func classify(_ observed: [String: Int32]) -> Report {
        guard let database = observed["database"] else { return Report(state: .couldNotCheck, unavailable: []) }
        if database == 0 { return Report(state: .full, unavailable: []) }
        let folders = observed.filter { $0.key != "database" && $0.value != ENOENT }
        let refused = folders.filter { $0.value == EPERM }.keys.sorted()
        let readable = folders.filter { $0.value == 0 }
        let other = folders.filter { $0.value != 0 && $0.value != EPERM }
        if (database != EPERM && database != ENOENT) || !other.isEmpty { return Report(state: .couldNotCheck, unavailable: refused) }
        // A per-user database can be absent even after a grant. Only then use the existing
        // FDA-protected folders. Require a positive read and an answer for every path so
        // a missing observation cannot hide a refusal. ENOENT explicitly accounts for a path.
        if database == ENOENT && refused.isEmpty {
            guard !readable.isEmpty, Set(observed.keys) == Set(protectedFolders + ["database"]) else {
                return Report(state: .couldNotCheck, unavailable: [])
            }
            return Report(state: .full, unavailable: [])
        }
        if !readable.isEmpty { return Report(state: .partial, unavailable: refused) }
        return Report(state: .notDetected, unavailable: refused)
    }

    /// A lab build's staged answer (always one: a lab build never runs the real probe), or nil:
    /// the real probe runs. Outside a lab build this is always nil, whatever files exist: no file
    /// can tell the real app what access it has.
    public static func staged(home: URL) -> [String: Int32]? {
        #if LAB
        return Flavor.labProbe(home: home)
        #else
        return nil
        #endif
    }

    /// The starter's side: run this same executable as a fresh child in probe mode.
    public static func run(executable: String, home: String, environment: [String: String]) -> Report {
        guard let result = Spawn.capture(executable: executable, arguments: ["__probe"], environment: environment, limit: 5, maxBytes: 4096),
              result.status == 0,
              let observed = try? JSONDecoder().decode([String: Int32].self, from: result.output) else {
            return Report(state: .couldNotCheck, unavailable: [])
        }
        return classify(observed)
    }
}
