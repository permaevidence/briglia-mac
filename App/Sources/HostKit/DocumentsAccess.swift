import Foundation
import Darwin

/// The Documents folder, where Briglia keeps the projects it works on (`~/Documents/Briglia`: its scratch copies of
/// repositories and its worktrees; the files it receives or makes live in its data root).
///
/// macOS asks the user once per app before anything of that app may look there. A Briglia that runs in the
/// background is the app's: its first look makes that question appear out of context, and it waits until
/// the question is answered (measured on a clean Mac: its main thread sat in the kernel's approval wait).
/// So the app asks itself, while its window is in front, when the user presses Allow. macOS keeps the answer
/// for the app, and it covers the Briglia the app starts. Nothing in the folder is read: the look is the question.
public enum DocumentsAccess: String, Codable, Equatable, Sendable {
    /// Not asked yet by the app (or the answer is not remembered).
    case unknown
    /// The question is on the screen now: the look waits for the user's answer.
    case asking
    case allowed
    case refused

    /// The look itself. It blocks while macOS asks: never on the main thread. A lab or tester build never looks
    /// at the real folder (that would raise the question on the Mac it runs on): it answers what is staged
    /// (`documents` in the lab's probe file; nothing staged: allowed).
    public static func ask(home: String) -> DocumentsAccess {
        #if LAB
        return from(errno: Flavor.labProbe(home: URL(fileURLWithPath: home))["documents"] ?? 0)
        #else
        if let dir = opendir(home + "/Documents") { closedir(dir); return .allowed }
        return from(errno: errno)
        #endif
    }

    /// 0: allowed. No Documents folder at all: nothing to wait for (Briglia creates its folder), so allowed.
    /// Anything else (the privacy system's refusal, the folder's own permissions, an error): refused, Briglia
    /// cannot use it.
    public static func from(errno e: Int32) -> DocumentsAccess {
        switch e {
        case 0, ENOENT: return .allowed
        default: return .refused
        }
    }

    /// An answer worth looking at again without asking (a remembered allowed or refused, never a question the
    /// user did not start): the look then only reads the answer macOS already has.
    public var answered: Bool { self == .allowed || self == .refused }
}
