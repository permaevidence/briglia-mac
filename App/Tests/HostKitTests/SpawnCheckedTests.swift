import Darwin
import XCTest
@testable import HostKit

/// B3a review round 3, finding 4: a call that carries a key runs only in a process whose code was checked before it ran
/// one instruction; a process of other code at the same path is ended unrun and never sees the input.
final class SpawnCheckedTests: XCTestCase {
    func testTheStandInRunsAsSleepAndCat() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-spawn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        func echo(_ program: URL) throws -> String {
            let input = Data([0, 65, 10, 255])
            var hash: String?
            let result = Spawn.captureChecked(executable: program.path, arguments: ["cat"], environment: [:], input: input, limit: 10) {
                hash = Spawn.cdhash(of: $0)
                return hash != nil
            }
            XCTAssertEqual(result?.status, 0)
            XCTAssertEqual(result?.output, input)
            return try XCTUnwrap(hash)
        }
        let original = try echo(Lab.procStandIn)
        let copy = scratch.appendingPathComponent("copy")
        try Lab.copyProcStandIn(to: copy, identifier: "com.example.briglia.copy")
        XCTAssertNotEqual(try echo(copy), original)

        // Check the rollback test's witness with harmless input.
        let witness = scratch.appendingPathComponent("tee-ran")
        let sample = Data("sample".utf8)
        let ran = Spawn.capture(executable: copy.path, arguments: ["tee", witness.path], environment: [:], input: sample, limit: 10)
        XCTAssertEqual(ran?.status, 0)
        XCTAssertEqual(try Data(contentsOf: witness), sample)

        let started = DispatchTime.now()
        let slept = Spawn.capture(executable: Lab.procStandIn.path, arguments: ["sleep", "1"], environment: [:], limit: 10)
        XCTAssertEqual(slept?.status, 0)
        XCTAssertGreaterThanOrEqual(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds, 1_000_000_000)
    }

    func testAKeyedCallRunsOnlyInAProcessOfTheCheckedCode() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-spawn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let program = scratch.appendingPathComponent("cli")
        try Lab.copyProcStandIn(to: program, identifier: "com.example.briglia.cat")
        // Learned from the process that answers.
        var learned: String?
        let first = Spawn.captureChecked(executable: program.path, arguments: ["cat"], environment: ["PATH": "/usr/bin:/bin"],
                                         input: Data("hello".utf8), limit: 10) { image in
            learned = Spawn.cdhash(of: image)
            return learned != nil
        }
        XCTAssertEqual(first.map { String(decoding: $0.output, as: UTF8.self) }, "hello")
        let code = try XCTUnwrap(learned)
        // The same code again: it runs.
        let again = Spawn.captureChecked(executable: program.path, arguments: ["cat"], environment: [:], input: Data("again".utf8), limit: 10) {
            Spawn.cdhash(of: $0) == code
        }
        XCTAssertEqual(again.map { String(decoding: $0.output, as: UTF8.self) }, "again")
        // Another program at the same path (a rollback): ended unrun, so it never opens its file nor reads the key.
        try FileManager.default.removeItem(at: program)
        try Lab.copyProcStandIn(to: program, identifier: "com.example.briglia.tee")
        let witness = scratch.appendingPathComponent("tee-ran")
        var checked = false
        let refused = Spawn.captureChecked(executable: program.path, arguments: ["tee", witness.path], environment: [:], input: Data("secret".utf8),
                                           limit: 10) { image in
            checked = true
            let replacement = Spawn.cdhash(of: image)
            XCTAssertNotNil(replacement)
            XCTAssertNotEqual(replacement, code)
            return replacement == code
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
        try Lab.copyProcStandIn(to: program, identifier: "com.example.briglia.cat")
        let witness = scratch.appendingPathComponent("launcher-ran")
        let launcher = scratch.appendingPathComponent("briglia")
        try Data("#!/bin/sh\n: > '\(witness.path)'\nexec '\(program.path)' \"$@\"\n".utf8).write(to: launcher)
        XCTAssertEqual(chmod(launcher.path, 0o755), 0)
        var seen: String? = "unset"
        let refused = Spawn.captureChecked(executable: launcher.path, arguments: ["cat"], environment: [:], input: Data("secret".utf8),
                                           limit: 10) { image in
            seen = Spawn.cdhash(of: image, runningFile: launcher.path)
            return seen != nil
        }
        XCTAssertNil(seen, "the interpreter's code is not the launcher's")
        XCTAssertNil(refused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: witness.path), "it never ran")
        var direct: String?
        var any: String?
        let ran = Spawn.captureChecked(executable: program.path, arguments: ["cat"], environment: [:], input: Data("hello".utf8), limit: 10) { image in
            direct = Spawn.cdhash(of: image, runningFile: program.path)
            any = Spawn.cdhash(of: image)
            return direct != nil
        }
        XCTAssertEqual(ran.map { String(decoding: $0.output, as: UTF8.self) }, "hello")
        XCTAssertNotNil(direct)
        XCTAssertEqual(direct, any)
    }
}
