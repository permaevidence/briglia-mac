import Darwin
import Foundation
import HostKit

/// Opt-in stand-in. Only an operation id is recorded. No process management.
func fakeRunner(_ root: DataRoot, options: [String: Any]) -> Never {
    let environment = ProcessInfo.processInfo.environment
    guard let facts = options["runner_facts"] as? [String: Any],
          options["runner_parent"] as? Int == Int(getppid()),
          Array(CommandLine.arguments.dropFirst()) == ["setup-api", "extras-runner"],
          environment["BRIGLIA_HOST_FEATURES"]?.contains("runner_v1") == false,
          let expected = options["runner_expected"] as? [String: String],
          let input = JSONShapeForFake.read(),
          let owner = input["owner"] as? String, JSONValue.matches(owner, "^[0-9a-f]{32}$"),
          !environment.values.contains(where: { $0.contains(owner) }),
          !CommandLine.arguments.contains(where: { $0.contains(owner) }),
          let id = input["request_id"] as? String, id != owner, JSONValue.matches(id, "^[0-9a-f]{32}$"),
          input["main_generation"] as? String == facts["main_generation"] as? String,
          input["data_root"] as? String == root.url.path,
          JSONValue.int(input["v"]) == 1, let counter = JSONValue.int(input["counter"]),
          counter == IntentFile.read(root).value?.counter,
          Set(input.keys) == Set(expected.keys).union(["owner", "request_id", "main_generation", "counter", "data_root", "v"]),
          expected.allSatisfy({ input[$0.key] as? String == $0.value }) else { exit(64) }
    guard JSONFile.write(id, to: root.url.appendingPathComponent("fake-runner-id")) else { exit(64) }
    if options["runner_late_stop"] as? Bool == true {
        _ = IntentFile.cliStop(root, requestID: id, now: 123)
    }
    if options["runner_late_lease"] as? Bool == true {
        let fd = open(root.lease.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { exit(64) }
        close(fd)
    }
    if let changed = options["runner_after"] as? [String: Any] {
        setTemper { $0["runner_facts"] = changed }
    }
    if options["runner_lost"] as? Bool == true {
        FileHandle.standardOutput.write(Data("{".utf8))
        exit(0)
    }
    if let code = options["runner_error"] as? String {
        printJSON(["ok": false, "v": 1, "request_id": id, "code": code])
    } else {
        var reply: [String: Any] = ["ok": true, "v": 1, "request_id": id, "counter": counter]
        reply["main_generation"] = facts["main_generation"]
        for (key, value) in options["runner_response"] as? [String: Any] ?? [:] { reply[key] = value }
        printJSON(reply)
    }
    exit(0)
}

private enum JSONShapeForFake {
    static func read() -> [String: Any]? {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        return data.count <= 16_384 ? JSONValue.object(data) : nil
    }
}
