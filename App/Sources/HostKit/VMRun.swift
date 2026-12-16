#if DRIVER
import Darwin
import Foundation

/// A one-shot fault survives a relaunch and is consumed by exactly one process.
public enum VMRun {
    #if B7_GUEST
    // prepare stamps only public metadata into a scratch copy before assembly.
    static let cliID = "B7_CLI_ID"
    static let cliPin = "B7_CLI_PUBLIC_HEX"
    static let installerDigest = "B7_INSTALLER_SHA256"
    #endif
    // Record a fixed category only. A CLI may reject an unknown request
    // before its own logging, and a frame can contain credentials.
    static func vmSocketCategory(_ body: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes),
              !String(decoding: data, as: UTF8.self).lowercased().contains("/upgrade") else { return "slash-upgrade" }
        switch body["type"] as? String {
        case "host_status": return "host_status"
        case "phone": return "phone"
        case "quit": return "quit"
        case "quit_cancel": return "quit_cancel"
        case "upgrade_request": return "upgrade_request"
        default: return "other"
        }
    }

    #if B7_GUEST
    // The guest creates this before V9f's first launch. Latch it for the
    // process lifetime, without consuming it on relaunch or starter handoff.
    static let vmSocketEnabled = FileManager.default.fileExists(
        atPath: root.appendingPathComponent("vm-v9f-record-sockets").path)

    static func vmSocketRecord(_ body: [String: Any]) -> Bool {
        let fd = open(root.appendingPathComponent("vm-cli-socket.log").path,
                      O_APPEND | O_CREAT | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let line = Flavor.releaseVersion + " " + vmSocketCategory(body) + "\n"
        return line.withCString { Darwin.write(fd, $0, strlen($0)) == strlen($0) }
    }
    #endif
    public static let root = URL(fileURLWithPath: "/Users/bri/vmapp/private", isDirectory: true)
    public static func take(_ point: String) -> Bool {
        let marker = root.appendingPathComponent("driver-fault-point-" + point)
        return rename(marker.path, marker.path + ".hit") == 0
    }

    static func interrupt(_ phase: String) {
        if take(phase) { _exit(86) }
    }

    static func proved(_ name: String) {
        let fd = open(root.appendingPathComponent("proofs").path,
                      O_APPEND | O_CREAT | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = (name + "\n").withCString { Darwin.write(fd, $0, strlen($0)) }
    }

    /// The harness restarts the just-installed executable with the next story.
    public static func handoff() -> Never { _exit(85) }
}
#endif
