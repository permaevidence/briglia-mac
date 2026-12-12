import Darwin
import XCTest
@testable import HostKit

/// B3a review round 3, finding 4: a call that carries a key runs only in a process whose code was checked before it ran
/// one instruction; a process of other code at the same path is ended unrun and never sees the input. Only the tests'
/// own copies of `/bin/cat` and `/usr/bin/tee` run, each signed again ad hoc (a copied system program keeps Apple's launch
/// constraints, and the system ends it).
final class SpawnCheckedTests: XCTestCase {
    /// A copy of the system program at `from`, signed ad hoc (no keychain).
    func copy(_ from: String, to: URL) throws {
        try FileManager.default.copyItem(atPath: from, toPath: to.path)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "-s", "-", to.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
    }

    func testAKeyedCallRunsOnlyInAProcessOfTheCheckedCode() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-spawn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let program = scratch.appendingPathComponent("cli")
        try copy("/bin/cat", to: program)
        // Learned from the process that answers.
        var learned: String?
        let first = Spawn.captureChecked(executable: program.path, arguments: [], environment: ["PATH": "/usr/bin:/bin"],
                                         input: Data("hello".utf8), limit: 10) { image in
            learned = Spawn.cdhash(of: image)
            return learned != nil
        }
        XCTAssertEqual(first.map { String(decoding: $0.output, as: UTF8.self) }, "hello")
        let code = try XCTUnwrap(learned)
        // The same code again: it runs.
        let again = Spawn.captureChecked(executable: program.path, arguments: [], environment: [:], input: Data("again".utf8), limit: 10) {
            Spawn.cdhash(of: $0) == code
        }
        XCTAssertEqual(again.map { String(decoding: $0.output, as: UTF8.self) }, "again")
        // Another program at the same path (a rollback): ended unrun, so it never opens its file nor reads the key.
        try FileManager.default.removeItem(at: program)
        try copy("/usr/bin/tee", to: program)
        let witness = scratch.appendingPathComponent("tee-ran")
        var checked = false
        let refused = Spawn.captureChecked(executable: program.path, arguments: [witness.path], environment: [:], input: Data("secret".utf8),
                                           limit: 10) { image in
            checked = true
            return Spawn.cdhash(of: image) == code
        }
        XCTAssertTrue(checked)
        XCTAssertNil(refused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: witness.path), "it never ran")
    }

    /// B3a round 4, finding 2: a launcher script's process runs its interpreter, so the code it shows says nothing about
    /// the CLI behind it: no code is known for the launcher's path, and it never runs. The program itself, started
    /// directly, shows its own code.
    func testALaunchersProcessShowsNoCodeForTheLauncher() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-spawn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let program = scratch.appendingPathComponent("cli")
        try copy("/bin/cat", to: program)
        let witness = scratch.appendingPathComponent("launcher-ran")
        let launcher = scratch.appendingPathComponent("briglia")
        try Data("#!/bin/sh\n: > '\(witness.path)'\nexec '\(program.path)' \"$@\"\n".utf8).write(to: launcher)
        XCTAssertEqual(chmod(launcher.path, 0o755), 0)
        var seen: String? = "unset"
        let refused = Spawn.captureChecked(executable: launcher.path, arguments: [], environment: [:], input: Data("secret".utf8),
                                           limit: 10) { image in
            seen = Spawn.cdhash(of: image, runningFile: launcher.path)
            return seen != nil
        }
        XCTAssertNil(seen, "the interpreter's code is not the launcher's")
        XCTAssertNil(refused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: witness.path), "it never ran")
        var direct: String?
        var any: String?
        let ran = Spawn.captureChecked(executable: program.path, arguments: [], environment: [:], input: Data("hello".utf8), limit: 10) { image in
            direct = Spawn.cdhash(of: image, runningFile: program.path)
            any = Spawn.cdhash(of: image)
            return direct != nil
        }
        XCTAssertEqual(ran.map { String(decoding: $0.output, as: UTF8.self) }, "hello")
        XCTAssertNotNil(direct)
        XCTAssertEqual(direct, any)
    }
}
