import Foundation
import HostKit
import os

/// One explicit click in an eligible visible window. Return nil from current
/// as soon as the window loses eligibility. Cancel a pending preparation on
/// scope loss, then revalidate or invalidate the retained panel on main.
@MainActor
struct AssistantLocalCreation {
    typealias Current = @MainActor @Sendable () -> (snapshot: Snapshot, installationID: String)?
    typealias Panel = AssistantCreationPanel
    typealias Exchange = AssistantCreationExchange
    typealias Host = AssistantCreationHost
    private let now: @Sendable () -> Double
    private let connect: @Sendable (Host.Primary) -> Host?

    init() {
        now = { Driver.monotonicSeconds() }
        connect = { Host($0) }
    }

    #if DEBUG
    init(now: @escaping @Sendable () -> Double, testing reply: @escaping Host.Reply) {
        self.now = now
        connect = { Host($0, testing: reply) }
    }
    #endif

    func prepare(snapshot: Snapshot, installationID: String, current: @escaping Current,
                 presentPicker: @escaping AssistantCreationDraft.PresentPicker,
                 onRefresh: @escaping Panel.FollowUp, onReconcile: @escaping Panel.FollowUp) async -> Panel? {
        guard let local = await prepare(snapshot: snapshot, installationID: installationID, current: current)
        else { return nil }
        return Panel(local: local, presentPicker: presentPicker, onRefresh: onRefresh, onReconcile: onReconcile)
    }

    func prepare(snapshot: Snapshot, installationID: String, current: @escaping Current,
                 refused: (Host.DeletionFailure) -> Void = { _ in }) async -> Prepared? {
        guard !installationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let primary = Host.Primary(snapshot, now: now()) else { return nil }
        // The time of the reading that still shows the same first assistant.
        let reading: @MainActor @Sendable () -> Double? = {
            guard !Task.isCancelled, let latest = current(),
                  installationID.utf8.elementsEqual(latest.installationID.utf8),
                  primary.stands(in: latest.snapshot), !Task.isCancelled else { return nil }
            return latest.snapshot.ownerObservedAt
        }
        guard reading() != nil else { return nil }
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let result: Result<(Host, AssistantCreationDraft.Input), Host.DeletionFailure>? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { [connect] in
                    let active: @Sendable () -> Bool = { !cancelled.withLock { $0 } }
                    var refusal: Host.DeletionFailure?
                    guard active(), let host = connect(primary),
                          let directory = host.prepare(active: active, refused: { refusal = $0 }),
                          let input = Self.input(directory, installationID: installationID), active() else {
                        continuation.resume(returning: refusal.map { .failure($0) })
                        return
                    }
                    continuation.resume(returning: .success((host, input)))
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        guard reading() != nil else { return nil }
        if case .failure(let failure)? = result { refused(failure) }
        guard case .success(let (host, input))? = result else { return nil }
        let session = Exchange.Session(callerID: UUID().uuidString, primary: input.picker.binding)
        return Prepared(input: input, lifetime: .init(session: session), host: host, now: now, reading: reading)
    }

    nonisolated static func rows(_ members: [[String: String]], installationID: String) -> [AssistantGridSnapshot.Row]? {
        var rows: [AssistantGridSnapshot.Row] = []
        for entry in members {
            guard let id = entry["id"], let generation = entry["generation"], let name = entry["name"] else { return nil }
            let target = AssistantTarget(installationID: installationID, profileID: id, generation: generation)
            rows.append(.init(id: target, name: name, character: .named(entry["character"]), provider: "", state: .unavailable,
                              canChooseProvider: false, canOpenSettings: false, canRetry: false))
        }
        return rows
    }

    // This grid is only the draft's private membership value. The window's
    // display publication and its permissions never participate in creation.
    private nonisolated static func input(_ directory: Host.Directory, installationID: String) -> AssistantCreationDraft.Input? {
        guard let rows = Self.rows(directory.members, installationID: installationID), let main = rows.first,
              let grid = AssistantGridSnapshot(computer: directory.computer, rows: rows,
                                               canCreate: true, canManagePhones: false) else { return nil }
        let binding = AssistantPickerSnapshot.Binding(target: main.id, computerKey: directory.key, assistantKey: directory.key)
        guard let picker = AssistantPickerSnapshot(directory.picker, captured: binding, current: binding) else { return nil }
        return .init(grid: grid, rosterRevision: directory.revision, picker: picker)
    }

    @MainActor
    struct Prepared {
        let input: AssistantCreationDraft.Input
        let lifetime: AssistantCreationExecutor.Lifetime
        fileprivate let host: Host
        fileprivate let now: @Sendable () -> Double
        fileprivate let reading: @MainActor @Sendable () -> Double?
        private var live: Bool { reading() != nil }
        var didSubmit: (@MainActor @Sendable () -> Void)?

        var current: Exchange.Current {
            {
                guard live else { return nil }
                // Both records came from one successful, validated preparation.
                return .init(session: lifetime.session, input: input, admitted: true,
                             supportsComputerV1: true, supportsPickerV2: true)
            }
        }

        private enum Failure: Error { case unavailable }

        // A read shares the prepared pin and revocation, but only Create reserves the submission.
        func hosts(for request: AssistantCreationDraft.PickerRequest) async -> AssistantCreationDraft.PickerResult {
            let picker = input.picker
            let query = request.query
            guard input.matches(request.input), picker.hostQuery(model: query.model) == query,
                  live, !lifetime.isRetired else { return .unavailable }
            let listing: AssistantPickerSnapshot.Hosts? = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async { [host, lifetime] in
                        let data = host.hosts(query: query.input, active: { !lifetime.isRetired })
                        continuation.resume(returning: data.flatMap {
                            picker.hosts($0, for: query, current: lifetime.session.primary, proposedModel: query.model)
                        })
                    }
                }
            } onCancel: { [lifetime] in
                lifetime.retire()
            }
            guard live, !lifetime.isRetired, let listing, let model = listing.model else { return .unavailable }
            // A refresh may withdraw a choice. Never substitute a default for it.
            let choice = request.initial ?? AssistantPickerSnapshot.Selection(
                provider: "openrouter", model: model.id, effort: model.defaultEffort, host: model.host)
            guard picker.accepts(choice, listing: listing) else { return .unavailable }
            return .selected(choice, listing)
        }

        var transport: Exchange.Transport {
            { request, session in
                // Nothing has been sent yet: a definite no.
                guard session === lifetime.session,
                      request.basis == input.picker.basis, request.effectiveMain == input.picker.current,
                      let main = Self.selection(request.effectiveMain) else { throw Exchange.Failure.unavailable }
                guard await BreeObservation.awaitFresh(now: now, reading: reading) else { throw Exchange.NotSent() }
                guard lifetime.reserve() else { throw Exchange.Failure.unavailable }
                let result: Result<Data, Host.DeletionFailure>? = await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        DispatchQueue.global(qos: .userInitiated).async { [host, lifetime] in
                            var refusal: Host.DeletionFailure?
                            guard let reply = host.create(operation: request.input, basis: request.basis, main: main,
                                                          active: { !lifetime.isRetired }, refused: { refusal = $0 }) else {
                                continuation.resume(returning: refusal.map { .failure($0) })
                                return
                            }
                            continuation.resume(returning: .success(reply))
                        }
                        didSubmit?()
                    }
                } onCancel: { [lifetime] in
                    lifetime.retire()
                }
                guard live, !lifetime.isRetired, let result else { throw Failure.unavailable }
                switch result {
                case .success(let data): return data
                case .failure(let failure): throw Exchange.Failure(failure)
                }
            }
        }

        // PickerSelection.json uses this member order, including for inheritance.
        private static func selection(_ value: AssistantPickerSnapshot.Selection) -> Data? {
            let host: String?
            switch value.host {
            case .automatic: host = "automatic"
            case .preset: host = "default"
            case .remembered: host = "remembered"
            case .company(let slug): host = slug
            case nil: host = nil
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            guard let model = try? encoder.encode(value.model) else { return nil }
            // Provider, effort and host are restricted to ASCII tokens by the picker.
            var text = #"{"provider":"\#(value.provider)","model":\#(String(decoding: model, as: UTF8.self)),"effort":"\#(value.effort)""#
            if let host { text += #","host":"\#(host)""# }
            return Data((text + "}").utf8)
        }
    }
}
