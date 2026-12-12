import Foundation
import Darwin
import HostKit

/// Where a scripted run of the app may read its story and write its log and pictures. The tester build allows
/// only its own root's `support/runs` (it writes nothing outside the test assistant's root); every build takes
/// a picture's name as a plain file name, never a path.
public enum LabPaths {
    /// `path` is `base` or lies inside it, after `.` and `..` are removed and the links of every folder that
    /// exists are resolved (the part that does not exist yet is taken as written). `base` itself must be reached
    /// without any link.
    public static func inside(_ path: String, base: String) -> Bool {
        guard path.hasPrefix("/"), base.hasPrefix("/") else { return false }
        // Taken as written, never normalized: `.` or `..` (after a linked folder, `..` leads elsewhere) is refused.
        guard path == Flavor.lexical(path), base == Flavor.lexical(base) else { return false }
        let p = resolved(path), b = resolved(base)
        // The base itself has no link on the way to it: a linked base would carry both sides elsewhere.
        guard b == Flavor.lexical(base) else { return false }
        return p == b || p.hasPrefix(b + "/")
    }

    static func resolved(_ path: String) -> String {
        let clean = Flavor.lexical(path)
        var head = clean
        var tail: [String] = []
        while head != "/" {
            if let r = realpath(head, nil) {
                defer { free(r) }
                return ([String(cString: r)] + tail.reversed()).joined(separator: "/")
            }
            tail.append((head as NSString).lastPathComponent)
            head = (head as NSString).deletingLastPathComponent
        }
        return "/" + tail.reversed().joined(separator: "/")
    }

    /// A picture's name: letters, digits, `.`, `-` and `_`, not starting with a dot. Never a path.
    public static func plainName(_ name: String) -> Bool {
        guard let first = name.first, first != ".", name.count <= 100 else { return false }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }
    }
}
