import Foundation
import AppKit
import HostKit

/// One thing the app opens outside itself.
public enum Opening: Equatable, Sendable, CustomStringConvertible {
    /// A link: a page of System Settings, or a web page in the browser.
    case link(URL)
    /// A script that Terminal runs (Briglia's full settings while it is off).
    case terminal(URL)
    /// A file shown in Finder (the starter's log).
    case reveal(URL)
    /// The installed copy after an exchange. The window asking is still running from the other copy.
    case application(URL)

    static func withoutDetails(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "(an address not shown)" }
        let more = parts.query != nil || parts.fragment != nil || parts.user != nil || parts.password != nil
        parts.query = nil; parts.fragment = nil; parts.user = nil; parts.password = nil
        return (parts.string ?? "(an address not shown)") + (more ? " (the rest of the address is not shown)" : "")
    }

    public var url: URL {
        switch self {
        case .link(let url), .terminal(let url), .reveal(let url), .application(let url): return url
        }
    }

    /// What a log may say of it. A link's query, fragment and any user part are never written (B3b round 1, finding 5):
    /// a sign-in address carries the attempt's OAuth state there, and a settings link its one-time token.
    public var description: String {
        switch self {
        case .link(let url): return "link " + Self.withoutDetails(url)
        case .terminal(let url): return "Terminal script \(url.lastPathComponent)"
        case .reveal(let url): return "Finder at \(url.lastPathComponent)"
        case .application(let url): return "application \(url.lastPathComponent)"
        }
    }
}

/// Everything the app opens outside itself goes through `AppModel.open`, and from there through here:
/// System Settings, the browser, Terminal, Finder.
///
/// **A lab build opens nothing outside the app.** It is driven by a script on a Mac where nobody watches
/// the screen. On 8 December a lab story pressed the banner that was on screen, "Give access", instead of
/// the move it meant, and System Settings opened at Full Disk Access. A lab build refuses every opening,
/// a page of System Settings first of all, and tells the lab's log. Nothing turns that off: the lab is
/// known when the build is compiled, and a test can only add the refusal, never lift it. A release build
/// opens what the user asked for.
public enum Outside {
    /// System Settings › General › Login Items.
    public static let loginItems = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!
    /// System Settings › Privacy & Security › Full Disk Access.
    public static let fullDiskAccess = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    /// System Settings › Privacy & Security › Files and Folders (the Documents folder, per app).
    public static let filesAndFolders = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!

    /// The page of System Settings an action opens; nil for every action that opens none.
    public static func systemSettingsPage(of action: Action) -> URL? {
        switch action {
        case .openLoginItems: return loginItems
        case .giveAccess: return fullDiskAccess
        case .openDocumentsSettings: return filesAndFolders
        default: return nil
        }
    }

    /// A link into System Settings, whatever the case of its scheme.
    public static func isSystemSettings(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "x-apple.systempreferences"
    }

    /// Whether a build may open it. A lab build: nothing, and never a page of System Settings.
    /// A release build: what it is asked to.
    public static func mayOpen(_ opening: Opening, lab: Bool) -> Bool {
        if lab { return false }
        return true
    }

    /// The opening itself, by the system. Only `AppModel.open` calls this, after `mayOpen`.
    @MainActor static func bySystem(_ opening: Opening, launched: ((Bool) -> Void)? = nil) -> Bool {
        switch opening {
        case .link(let url), .terminal(let url):
            return NSWorkspace.shared.open(url)
        case .reveal(let file):
            NSWorkspace.shared.activateFileViewerSelecting([file])
            return true
        case .application(let app):
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: app, configuration: configuration) { running, error in
                let opened = running != nil && error == nil
                DispatchQueue.main.async { launched?(opened) }
            }
            return true
        }
    }
}
