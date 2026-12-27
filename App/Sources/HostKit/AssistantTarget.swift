/// Scope is the installation's stable identifier. A replacement using the
/// same profile ID must have a different generation, even after a restart.
public struct AssistantTarget: Hashable, Codable, Sendable {
    public let installationID: String
    public let profileID: String
    public let generation: String

    public init(installationID: String, profileID: String, generation: String) {
        self.installationID = installationID
        self.profileID = profileID
        self.generation = generation
    }
}
