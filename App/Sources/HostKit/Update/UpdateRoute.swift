import Foundation

/// Shared by the two window actions and the starter. An unanswered poll while
/// starting or restarting is never permission to enqueue an Off submission.
public enum UpdateRoute: String, Codable, Equatable, Sendable {
    case unified, reportFirst, legacy, terminal, off, appOnly, unavailable

    public init(_ snapshot: Snapshot?, enabled: Bool) {
        guard enabled else { self = .appOnly; return }
        guard let s = snapshot, s.recordsReadable else { self = .unavailable; return }
        guard let a = s.adoption else {
            self = s.adoptionAbsent == true ? .appOnly : .unavailable
            return
        }
        guard s.observed == true else { self = .unavailable; return }
        guard let owner = s.owner else {
            if s.ownerOutdated { self = .terminal }
            else if s.observed == true, s.view == "off", s.recordsReadable, !s.leaseHeld, !s.leaseNotKnown,
                    s.pending == nil, s.desired != "running" { self = .off }
            else { self = .unavailable }
            return
        }
        guard s.ownerIsOwnChild, s.ownerParentedHere != false,
              owner.updates?.executable.map({ $0 == a.executable }) ?? true,
              owner.dataRoot.map({ $0 == a.dataRoot }) ?? true else { self = .terminal; return }
        guard owner.capabilities?.contains("unified_updates") == true else { self = .legacy; return }
        self = owner.updates?.managed == true ? .unified : .reportFirst
    }

    public var isLocal: Bool { self == .legacy || self == .terminal || self == .appOnly }
    public var asksEngine: Bool { self == .unified || self == .reportFirst }
}

/// Captured when the question opens or the button is rendered. The admission
/// token is deliberately absent. Only the starter chooses and consumes it.
public struct UpdateSelection: Equatable, Sendable {
    public let route: UpdateRoute
    public let engineVersionKnown: Bool
    public let token: String?
    public let generation: Int?
    public let offerID: String?
    public let installationID: String?

    public init(snapshot: Snapshot?, enabled: Bool, offerID: String?) {
        route = UpdateRoute(snapshot, enabled: enabled)
        engineVersionKnown = snapshot?.updates?.cli?.latest != nil
        token = snapshot?.updates?.token
        generation = route == .off ? snapshot?.lastGeneration : snapshot?.updates?.generation
        self.offerID = offerID
        installationID = route == .off ? snapshot?.installationID : nil
    }

    public var request: HostRequest? {
        if route == .off, let offerID {
            return .deferEngine(generation: generation.map(String.init) ?? "none", offerID: offerID, installationID: installationID)
        }
        guard route.asksEngine, let token, let generation else { return nil }
        return .unifiedUpdate(token: token, generation: String(generation), offerID: offerID)
    }
}

public enum UpdateAnswer: Codable, Equatable, Sendable {
    case accepted(OwnerUpdates.Intent)
    case saved, notSaved, cancelled, checked, checkFailed, localConfirmed
    case staleGeneration, offerChanged, upToDate, unreadable, unsupported, failed

    var replyCode: String {
        switch self {
        case .accepted, .saved, .cancelled, .checked, .localConfirmed: return "ok"
        case .notSaved, .failed, .checkFailed: return "error"
        case .staleGeneration, .offerChanged, .upToDate, .unreadable, .unsupported: return "refused"
        }
    }

    static func refusal(_ code: String) -> Self {
        switch code {
        case "stale_generation": return .staleGeneration
        case "superseded", "invalid_token", "token_refused": return .offerChanged
        case "up_to_date": return .upToDate
        case "request_unreadable": return .unreadable
        default: return .failed
        }
    }
}
