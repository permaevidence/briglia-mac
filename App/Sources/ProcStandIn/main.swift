import Darwin
import Foundation

// HostKit's process tests need programs they can copy and sign under their own identifiers.
let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "sleep":
    guard (2...3).contains(args.count), let seconds = UInt32(args[1]) else { exit(2) }
    if args.count == 3 {
        try "\(getpid())\n".write(toFile: args[2], atomically: false, encoding: .utf8)
    }
    var left = seconds
    while left > 0 { left = sleep(left) }
case "cat", "tee":
    // The rollback test can tell whether tee ran at all, even if it got no input.
    var witness: FileHandle?
    if args[0] == "tee" {
        guard args.count == 2, FileManager.default.createFile(atPath: args[1], contents: nil) else { exit(1) }
        witness = try FileHandle(forWritingTo: URL(fileURLWithPath: args[1]))
    }
    while let chunk = try FileHandle.standardInput.read(upToCount: 65536), !chunk.isEmpty {
        try witness?.write(contentsOf: chunk)
        try FileHandle.standardOutput.write(contentsOf: chunk)
    }
case "closed-input":
    // A window that stays alive for the image check but cannot receive "checked".
    guard args.count == 2, close(STDIN_FILENO) == 0 else { exit(1) }
    try FileHandle.standardOutput.write(contentsOf: Data("ready \(args[1])\n".utf8))
    sleep(60)
default:
    exit(2)
}
