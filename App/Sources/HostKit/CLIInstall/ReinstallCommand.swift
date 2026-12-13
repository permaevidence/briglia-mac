import Foundation

/// The command the friendly screen copies (Beta B design §3.5, §18 N4): it downloads the installer of one fixed CLI
/// release (never `latest`), checks it against a digest compiled into this signed app, and only then runs it, in its
/// signed-only mode (it stops before placing anything if it cannot verify the CLI's signature). One line, run in a
/// subshell so that pasting it never closes the user's Terminal window; the downloaded script is removed afterwards.
public enum ReinstallCommand {
    /// The CLI release whose `install.sh` the command runs. The installer itself always installs the newest signed
    /// release, with its own key and floor checks.
    public static let installerVersion = "0.2.80"
    /// SHA-256 of the published v0.2.80 `install.sh` asset.
    public static let installerSHA256 = "3ad2822b2e0180906d2553ec58ec0bcec439d60d0a923c73848ffcd93e0e7df9"
    public static var isPlaceholder: Bool { installerSHA256 == String(repeating: "0", count: 64) }

    public static var installerURL: String {
        "https://github.com/permaevidence/briglia-cli/releases/download/v\(installerVersion)/install.sh"
    }

    public static var line: String {
        #if DRIVER && B7_GUEST
        line(installerURL: "file:///Users/bri/vmapp/rel/download/v0.2.80/install.sh", sha256: VMRun.installerDigest)
        #else
        line(installerURL: installerURL, sha256: installerSHA256)
        #endif
    }

    static func line(installerURL: String, sha256: String) -> String {
        "(f=$(mktemp) && trap 'rm -f \"$f\"' EXIT && curl -fsSL \(installerURL) -o \"$f\""
            + " && echo \"\(sha256)  $f\" | shasum -a 256 -c - >/dev/null && BRIGLIA_SIGNED_ONLY=1 bash \"$f\")"
    }
}
