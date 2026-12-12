import Foundation
import Darwin

/// Finding the Briglia executable (design §8.1): the starter looks in fixed
/// places itself, applies the path rules, and asks only `--version`.
public enum Finder {
    public struct Candidate: Codable, Equatable, Sendable {
        public var path: String
        public var version: String?
        /// nil when accepted; otherwise why the starter will not run it.
        public var rejected: String?
        public var tooOld: Bool
    }

    public static func fixedPlaces(home: URL) -> [String] {
        #if LAB
        return [Flavor.labExecutable(home: home).path]
        #else
        return [home.appendingPathComponent(".local/bin/briglia").path, "/usr/local/bin/briglia"]
        #endif
    }

    /// The path rules of the plan's §11. Returns the reason for a refusal, or nil.
    public static func pathProblem(_ path: String, home: URL, uid: uid_t = getuid()) -> String? {
        // A lab or tester build runs only its own CLI, at exactly its place (checked before anything runs it).
        if let only = Flavor.onlyExecutable(home: home),
           let problem = exactExecutableProblem(path, expected: only, foreign: Flavor.releasePlaces(home: home)) { return problem }
        guard let resolvedC = realpath(path, nil) else { return "missing" }
        let resolved = String(cString: resolvedC)
        free(resolvedC)
        guard let homeC = realpath(home.path, nil) else { return "home" }
        let homePath = String(cString: homeC)
        free(homeC)
        guard resolved.hasPrefix(homePath + "/") else { return "outside_home" }
        var st = stat()
        guard stat(resolved, &st) == 0 else { return "missing" }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_mode & S_IXUSR != 0 else { return "not_executable" }
        var current = resolved
        while current != homePath, current != "/" {
            guard lstat(current, &st) == 0 else { return "missing" }
            if st.st_uid != uid { return "not_owned" }
            if st.st_mode & (S_IWGRP | S_IWOTH) != 0 { return "writable_by_others" }
            current = (current as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// A lab or tester build's rule for its one executable: exactly the expected path, a regular file there (not a
    /// symbolic link, and no link in the folders above it), and not the same file as a real install's `briglia`.
    public static func exactExecutableProblem(_ path: String, expected: String, foreign: [String]) -> String? {
        guard path == expected else { return "not_this_build" }
        var st = stat()
        guard lstat(path, &st) == 0 else { return "missing" }
        guard st.st_mode & S_IFMT == S_IFREG else { return "not_a_plain_file" }
        guard let resolvedC = realpath(path, nil) else { return "missing" }
        let resolved = String(cString: resolvedC)
        free(resolvedC)
        guard resolved == path else { return "linked" }
        for other in foreign {
            var o = stat()
            if stat(other, &o) == 0, o.st_dev == st.st_dev, o.st_ino == st.st_ino { return "same_file_as_the_real_install" }
        }
        return nil
    }

    /// `briglia --version`: writes nothing and probes no tool. nil when it does not answer.
    public static func version(of path: String, environment: [String: String]) -> String? {
        guard let result = Spawn.capture(executable: path, arguments: ["--version"], environment: environment, limit: 10, maxBytes: 4096),
              result.status == 0, let text = String(data: result.output, encoding: .utf8) else { return nil }
        // "briglia 0.2.76" (possibly with a suffix after the number).
        for word in text.split(whereSeparator: { $0 == " " || $0 == "\n" }) where word.first?.isNumber == true {
            return String(word)
        }
        return nil
    }

    /// The look after D1 for a broken install (Beta B design §3.5; B2b round 1, note 5): the found CLI's own
    /// `bundle-check`, which only reads (D1 itself still runs nothing but `--version`). true: passed; false: failed; nil:
    /// no answer within its limit.
    public static func bundleCheck(_ path: String, environment: [String: String]) -> Bool? {
        guard let result = Spawn.capture(executable: path, arguments: ["bundle-check"], environment: environment, limit: 30, maxBytes: 4096) else {
            return nil
        }
        return result.status == 0
    }

    /// Numeric comparison of dotted versions; a suffix after the numbers is ignored.
    public static func isAtLeast(_ version: String, _ minimum: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            v.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        }
        let a = parts(version), b = parts(minimum)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return true
    }

    public static func find(places: [String], home: URL, minimumVersion: String, environment: [String: String]) -> [Candidate] {
        places.compactMap { path in
            var st = stat()
            guard lstat(path, &st) == 0 else { return nil }     // nothing there: not a candidate at all
            if let problem = pathProblem(path, home: home) {
                return Candidate(path: path, version: nil, rejected: problem, tooOld: false)
            }
            guard let version = version(of: path, environment: environment) else {
                return Candidate(path: path, version: nil, rejected: "no_version", tooOld: false)
            }
            return Candidate(path: path, version: version, rejected: nil, tooOld: !isAtLeast(version, minimumVersion))
        }
    }
}
