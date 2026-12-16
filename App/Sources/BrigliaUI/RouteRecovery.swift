import CryptoKit
import Darwin
import Foundation
import HostKit

/// Only the owner can close admission. The Mac encodes its deadline once
/// and treats the entire ID as opaque during recovery, even across boots.
enum RouteRequestID {
    static func make() -> String? {
        var boot = [UInt8](repeating: 0, count: 37)
        var size = boot.count
        var timebase = mach_timebase_info_data_t()
        guard sysctlbyname("kern.bootsessionuuid", &boot, &size, nil, 0) == 0,
              size == boot.count, boot.last == 0,
              mach_timebase_info(&timebase) == KERN_SUCCESS else { return nil }
        return encode(boot: String(decoding: boot.dropLast(), as: UTF8.self),
                      ticks: mach_continuous_time(), numer: timebase.numer, denom: timebase.denom,
                      nonce: UInt64.random(in: .min ... .max))
    }

    static func encode(boot: String, ticks: UInt64, numer: UInt32, denom: UInt32, nonce: UInt64) -> String? {
        guard boot.utf8.count == 36, let uuid = UUID(uuidString: boot),
              numer > 0, denom > 0 else { return nil }
        let session = uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
        // Divide the full product once so fractional seconds never round up.
        let product = ticks.multipliedFullWidth(by: UInt64(numer))
        let divisor = UInt64(denom) * 1_000_000_000
        guard product.high < divisor else { return nil }
        let seconds = divisor.dividingFullWidth(product).quotient
        let (deadline, overflow) = seconds.addingReportingOverflow(360)
        guard !overflow else { return nil }
        return "mac-r3-\(session)-" + String(format: "%016llx-%016llx", deadline, nonce)
    }

    static func valid(_ value: String) -> Bool {
        value.utf8.count == 57 && JSONValue.matches(value, "^mac-r3-[0-9a-f]{16}-[0-9a-f]{16}-[0-9a-f]{16}$")
    }
}

/// Stored with the existing request ID. Never journal the request body, the
/// model, the path to the store or text from a CLI reply.
struct RouteReceipt: Codable, Equatable, Sendable {
    let store: Data
    let choice: Data
    var routingWarning = false

    init(root: String, choice: RoutePicker.Choice) {
        store = Self.digest(root)
        self.choice = Self.digest(choice.provider, choice.model, choice.effort)
    }

    private static func digest(_ fields: String...) -> Data {
        // The picker decoder excludes control characters from every ID.
        Data(SHA256.hash(data: Data(fields.joined(separator: "\0").utf8)))
    }

    func belongs(to root: String) -> Bool { store == Self.digest(root) }

    func matches(_ current: RoutePicker.Choice) -> Bool {
        choice == Self.digest(current.provider, current.model, current.effort)
    }

    // Only apply reports the pin decision. A result lookup does not repeat it.
    static func warnsAboutRouting(_ reply: [String: Any]?) -> Bool {
        guard let reply else { return false }
        if let value = reply["openrouter_host_pin"] {
            guard let pin = value as? [String: Any], let result = pin["result"] as? String else { return false }
            switch result {
            case "default_skipped", "preset_skipped", "released", "kept_unverified", "hosts_unreadable":
                return true
            default: return false
            }
        }
        return ["host_pin_released", "pin_released", "preset_host_unavailable"].contains {
            JSONValue.bool(reply[$0]) == true
        }
    }
}

extension ProviderRequest {
    var validRouteRecord: Bool {
        guard isRoute, fromSetup != true, RouteRequestID.valid(id) || JSONValue.matches(id, "^mac-[0-9a-f]{16}$"),
              let row, ["openrouter", "chatgpt", "opencode", "openai"].contains(row) ||
                (row.hasPrefix("server:") && row.count > "server:".count && !row.contains("://")),
              ticket.map(Self.validTicket) != false else { return false }
        if let route { return route.store.count == 32 && route.choice.count == 32 }
        return !RouteRequestID.valid(id) // Only legacy records can predate receipts.
    }

    static func validTicket(_ value: String) -> Bool {
        !value.isEmpty && !value.contains("://") &&
            value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
    }

    func belongs(to adoption: Snapshot.AdoptionFacts?) -> Bool {
        guard let adoption else { return false }
        return route?.belongs(to: adoption.dataRoot) ?? true
    }

    func withWarning(from reply: [String: Any]?) -> ProviderRequest {
        var record = self
        if row == "openrouter", RouteReceipt.warnsAboutRouting(reply) {
            record.route?.routingWarning = true
        }
        return record
    }

    /// The generic form treats uncertainty as the end of that form. For
    /// selectors only an explicit terminal result releases ownership.
    func routeOutcome(_ reply: [String: Any]?, result: Bool) -> ProviderOutcome {
        guard let reply, let ok = JSONValue.bool(reply["ok"]),
              reply["request_id"] == nil || reply["request_id"] as? String == id else { return .noAnswer }
        let error = reply["error"] as? [String: Any]
        let code = error?["code"] as? String ?? reply["code"] as? String
        let state = reply["state"] as? String
        if reply["admission_closed"] != nil {
            guard result, ok, state == "unknown", RouteRequestID.valid(id),
                  reply["request_id"] as? String == id, JSONValue.bool(reply["admission_closed"]) == true,
                  Set(reply.keys).isSubset(of: ["ok", "schema", "responder_cdhash", "request_id", "state", "admission_closed"])
            else { return .noAnswer }
            return .notConfirmed
        }
        guard state != "unknown", reply["in_flight"] == nil || state == "uncertain",
              ticket == nil || reply["ticket"] == nil || reply["ticket"] as? String == ticket else { return .noAnswer }
        if code == "owner_protocol_unsupported", !ok || state == "refused" { return .restartNeeded }
        if !ok {
            guard let code, !code.isEmpty else { return .noAnswer }
            if result || ["uncertain", "unknown", "settings_unreadable"].contains(code) || state == "uncertain" { return .noAnswer }
            return .refused(code: code, message: nil)
        }
        guard reply["error"] == nil else { return .noAnswer }
        switch state {
        case "pending":
            guard let value = reply["ticket"] as? String, Self.validTicket(value),
                  ticket == nil || ticket == value else { return .noAnswer }
            return .waiting(ticket: value)
        case "applied": return .applied
        case "cancelled": return .cancelled
        case "refused", "partial":
            return .refused(code: code ?? "refused", message: nil)
        case "uncertain":
            guard result, JSONValue.bool(reply["in_flight"]) == false, reply["applied"] == nil,
                  reply["ticket"] == nil || (ticket != nil && reply["ticket"] as? String == ticket) else { return .noAnswer }
            return .notConfirmed
        default:
            if !result, reply["state"] == nil, let applied = reply["applied"] as? [String],
               applied == ["route_picker"] || applied == ["provider"] {
                return .applied
            }
            return .noAnswer
        }
    }
}

extension AppModel {
    typealias RouteOrigin = (adoption: Int, attempt: Int)
    var routeOrigin: RouteOrigin { (routeAdoptionGeneration, providerCheck) }

    func ownsRoute(_ request: ProviderRequest, origin: RouteOrigin) -> Bool {
        guard origin == routeOrigin, request.belongs(to: snapshot?.adoption),
              !providerSettled.contains(request.id) else { return false }
        guard ProviderRequestsFile.read(providerRequestsFile) == [request] else {
            showOpenRequests()
            return false
        }
        return true
    }

    /// One lookup per read. An unanswered lookup keeps the original ticket
    /// and never starts another lookup from its own status refresh.
    func checkRouteRequest(_ request: ProviderRequest, afterApply: Bool = false, afterCancel: Bool = false) {
        let origin = routeOrigin
        guard ownsRoute(request, origin: origin),
              !settings.providers.cancelling.contains(request.ticket ?? ""),
              providerAsking.insert(request.id).inserted else { return }
        if afterCancel, let ticket = request.ticket { settings.providers.cancelling.insert(ticket) }
        apply(["request_id": request.id], operation: "result", limit: 20, selector: true) { [weak self] reply in
            guard let self, self.providerAsking.remove(request.id) != nil else { return }
            let queued = self.routeCancelIntent?.id == request.id ? self.routeCancelIntent : nil
            if let queued {
                self.routeCancelIntent = nil
                if let ticket = queued.ticket { self.settings.providers.cancelling.remove(ticket) }
                if queued != request { self.routeCancelFailed(queued) }
            }
            if afterCancel, let ticket = request.ticket { self.settings.providers.cancelling.remove(ticket) }
            let cancelling = afterCancel || queued == request
            guard self.ownsRoute(request, origin: origin) else {
                if cancelling { self.routeCancelFailed(request) }
                return
            }
            let outcome = request.routeOutcome(reply, result: true)
            self.providerUncertain.insert(request.id)
            if outcome == .notConfirmed {
                return self.readBackUnconfirmed(request, origin: origin, cancelling: cancelling)
            }
            if cancelling, !afterCancel, let ticket = request.ticket, !outcome.isDefinitive {
                // A lost lookup can still be resolved against a fresh waiting
                // row. Never follow a conflicting result to another ticket.
                guard reply == nil || outcome == .waiting(ticket: ticket) else { return self.routeCancelFailed(request) }
                return self.recheckRouteCancel(request, ticket: ticket, origin: origin)
            }
            if afterCancel && !outcome.isDefinitive {
                self.settings.providers.notice = outcome == .noAnswer ? "cancel_not_confirmed" : "still_waiting"
                self.settings.providers.noticeRequest = request.id
            }
            if outcome == .noAnswer {
                _ = self.rememberRouteWarning(request, reply: reply)
                if afterApply || afterCancel { self.loadProviders(askUncertain: false, pickerRead: true) }
                return
            }
            self.finishRoute(request, outcome, reply: reply, afterCancel: afterCancel)
        }
    }

    /// Keep ownership through a read begun *after* the proof. Neither an
    /// old empty list nor a matching effective choice can settle the request.
    private func readBackUnconfirmed(_ request: ProviderRequest, origin: RouteOrigin, cancelling: Bool) {
        let seq = providerReadSeq + 1
        loadProviders(retry: false, askUncertain: false, pickerRead: true) { [weak self] fresh in
            guard let self else { return }
            let pane = self.settings.providers
            guard fresh, self.providerReadSeq == seq, self.providerReadApplied == seq, !pane.stale,
                  self.ownsRoute(request, origin: origin), pane.routeStatusCurrent,
                  let rows = pane.status?.routePending,
                  !rows.contains(where: { $0.requestID == nil || $0.requestID == request.id || $0.ticket == request.ticket })
            else {
                if cancelling { self.routeCancelFailed(request) }
                return
            }
            self.settle(request, .notConfirmed, reload: false)
            // This read already followed the terminal result.
            self.settings.providers.stale = false
        }
    }

    func rememberRouteWarning(_ request: ProviderRequest, reply: [String: Any]?) -> ProviderRequest {
        let record = request.withWarning(from: reply)
        guard record != request else { return request }
        if routeSession?.request == request.id { routeSession?.routingWarning = true }
        guard ProviderRequestsFile.write([record], providerRequestsFile) else { return request }
        showOpenRequests()
        return record
    }

    func finishRoute(_ request: ProviderRequest, _ outcome: ProviderOutcome, reply: [String: Any]?, afterCancel: Bool = false) {
        let record = request.withWarning(from: reply)
        let warning = record.route?.routingWarning == true
        if routeSession?.request == request.id {
            routeSession?.routingWarning = warning && (outcome == .applied || !outcome.isDefinitive)
        }
        if case .waiting(let ticket) = outcome, ticket == request.ticket {
            _ = rememberRouteWarning(request, reply: reply)
            if afterCancel { loadProviders(askUncertain: false, pickerRead: true) }
            return
        }
        settle(record, outcome, reload: true)
        if warning && outcome == .applied { settings.providers.notice = "route_warning" }
    }

    private func routeCancelFailed(_ request: ProviderRequest) {
        guard settings.providers.routeRequest?.id == request.id, !providerSettled.contains(request.id) else { return }
        settings.providers.notice = "cancel_not_confirmed"
        settings.providers.noticeRequest = request.id
    }

    /// A click during reconciliation belongs only to that lookup's original
    /// request. Mark the ticket busy immediately on both surfaces.
    func cancelRouteRequest(_ request: ProviderRequest, ticket: String) {
        let origin = routeOrigin
        let pane = settings.providers
        guard !pane.cancelling.contains(ticket) else { return }
        guard request.ticket == ticket, pane.routeRequest == request, pane.canCancel(ticket),
              ownsRoute(request, origin: origin) else { return routeCancelFailed(request) }
        settings.providers.notice = nil
        settings.providers.cancelling.insert(ticket)
        if providerAsking.contains(request.id) {
            routeCancelIntent = request
            return
        }
        sendRouteCancel(request, ticket: ticket, origin: origin)
    }

    private func recheckRouteCancel(_ request: ProviderRequest, ticket: String, origin: RouteOrigin) {
        settings.providers.cancelling.insert(ticket)
        let seq = providerReadSeq + 1
        loadProviders(retry: false, askUncertain: false, pickerRead: true) { [weak self] fresh in
            guard let self, self.settings.providers.cancelling.remove(ticket) != nil else { return }
            guard fresh, self.providerReadSeq == seq, self.providerReadApplied == seq,
                  self.ownsRoute(request, origin: origin) else { return self.routeCancelFailed(request) }
            self.cancelRouteRequest(request, ticket: ticket)
        }
    }

    private func sendRouteCancel(_ request: ProviderRequest, ticket: String, origin: RouteOrigin) {
        apply(["ticket": ticket], operation: "cancel", limit: 30, selector: true) { [weak self] reply in
            guard let self, self.settings.providers.cancelling.remove(ticket) != nil,
                  self.ownsRoute(request, origin: origin) else { return }
            if request.routeOutcome(reply, result: false) == .cancelled,
               reply?["ticket"] == nil || reply?["ticket"] as? String == ticket {
                if self.routeSession?.request == request.id { self.routeSession?.routingWarning = false }
                self.settle(request, .cancelled, reload: true)
            } else {
                self.checkRouteRequest(request, afterCancel: true)
            }
        }
    }
}
