import Foundation

/// The only fact retained from a checked default discovery. This scope is
/// local to the display and conveys no membership or control authority.
public struct AssistantDisplayDiscovery: Sendable {
    // Same bound as HostKit's checked, no-input discovery.
    public static let maxBytes = 1 << 20
    public let mainGeneration: String

    public init?(output: Data, status: Int32, expectedCDHash: String, dataRoot: String) {
        guard status == 0, (1...Self.maxBytes).contains(output.count),
              expectedCDHash.utf8.count == 40, UpdateProducts.isCDHash(expectedCDHash),
              dataRoot.hasPrefix("/"), !dataRoot.utf8.contains(0),
              !dataRoot.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let reply = JSONShape.hostObject(output), Tri.bool(reply["ok"]) == true,
              reply["error"] == nil, reply["refused"] == nil,
              OwnerActivity.count(reply["host_api"]) == 1,
              let responder = reply["responder_cdhash"] as? String,
              responder.utf8.elementsEqual(expectedCDHash.utf8),
              let root = reply["data_root"] as? String, root.utf8.elementsEqual(dataRoot.utf8),
              let assistants = reply["assistants"] as? [String: Any],
              OwnerActivity.count(assistants["display_roster_api"]) == 1,
              Tri.bool(assistants["registry"]) == true,
              let runner = RunnerFacts.decode(assistants), runner.hasExtras != nil,
              let main = runner.mainGeneration, main == main.lowercased() else { return nil }
        mainGeneration = main
    }
}
