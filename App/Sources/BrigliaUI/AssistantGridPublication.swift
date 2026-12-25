import Foundation
import HostKit
import os

/// One visible window and one continuous adoption. The source must revoke this
/// handle from any queue on any loss or change, even if the same IDs return.
/// The model also revokes it on close, replacement or loss of local eligibility.
@MainActor
final class AssistantGridPublication {
    private nonisolated let admission = OSAllocatedUnfairLock(initialState: true)
    private weak var model: AppModel?
    private let show: (AssistantGridPublication, AssistantGridInput?) -> Void
    let adoption: Snapshot.AdoptionFacts
    private var displayRead: AssistantDisplayRead?
    private var displayOnly: AssistantDisplayRoster.Binding?
    private var displayGeneration: AssistantDisplayCapture.Generation?
    private var displayTask: Task<Bool, Never>?
    private var readSerial = 0

    init(model: AppModel, adoption: Snapshot.AdoptionFacts,
         show: @escaping (AssistantGridPublication, AssistantGridInput?) -> Void) {
        self.model = model
        self.adoption = adoption
        self.show = show
    }

    var current: Bool {
        model?.acceptsAssistantGrid(self) == true && admission.withLock { $0 }
    }

    /// Pin independent local facts for this publication only. Revoke on loss
    /// or confirmed replacement.
    func bindDisplayOnly(adoptedExecutable: String, expectedCDHash: String,
                         installationID: String, computer: String) -> Bool {
        guard current, displayOnly == nil, displayRead == nil,
              let binding = AssistantDisplayRoster.Binding(adoption: adoption, adoptedExecutable: adoptedExecutable,
                                                           expectedCDHash: expectedCDHash, installationID: installationID,
                                                           computer: computer) else { return false }
        displayOnly = binding
        return true
    }

    /// Capture before the asynchronous read. Even a failed completion spends
    /// the attempt. Return true only when a multi-assistant grid was published.
    func nextDisplayRead() -> AssistantDisplayRoster.Completion? {
        guard displayRead == nil else { return nil }
        displayTask?.cancel()
        return nextDisplayRead(accept: { true })
    }

    private func nextDisplayRead(accept: @escaping @MainActor () -> Bool) -> AssistantDisplayRoster.Completion? {
        guard current, displayOnly != nil else { return nil }
        readSerial += 1
        return { [weak self, readSerial] capture, evidence in
            guard let self, self.readSerial == readSerial, self.current, let model = self.model,
                  var candidate = self.displayOnly else { return false }
            self.readSerial += 1
            // Cancellation during decoding must not advance even a solo baseline.
            let observation = candidate.observe(capture, current: evidence, l: model.l)
            guard accept(), self.current, self.readSerial == readSerial + 1 else { return false }
            if case .revoke = observation {
                self.revoke()
                return false
            }
            self.displayOnly = candidate
            guard case .display(let input) = observation else { return false }
            self.show(self, input)
            return true
        }
    }

    /// One explicit request. A newer read supersedes this one immediately,
    /// but the worker slot stays occupied until checked capture has returned.
    func captureDisplay(using adapter: AssistantDisplayCapture) -> Task<Bool, Never>? {
        guard displayRead == nil else { return nil }
        displayTask?.cancel()
        guard displayTask == nil, let run = prepareCapture(using: adapter) else { return nil }
        let task = Task { @MainActor [weak self] in
            defer { self?.displayTask = nil }
            return await run()
        }
        displayTask = task
        return task
    }

    /// Reserve the same worker slot before acquiring the first observation.
    /// No suspension holds the publication or its model.
    func captureDisplay(using request: AssistantDisplayRead) -> Task<Bool, Never>? {
        guard current, model?.live == request.live else { return nil }
        if let displayRead {
            guard displayRead.sameScope(as: request) else { return nil }
        } else {
            guard displayOnly == nil else { return nil }
            displayRead = request
        }
        displayTask?.cancel()
        guard displayTask == nil, let read = displayRead else { return nil }
        let task = Task { @MainActor [weak self, admission, adoption] in
            defer { self?.displayTask = nil }
            guard !Task.isCancelled, self?.current == true else { return false }
            guard await read.prepare(adoption: adoption, active: { admission.withLock { $0 } },
                                     revoke: { [weak self] in self?.revoke() }),
                  !Task.isCancelled, let adapter = self?.displayAdapter(for: read),
                  await read.confirmScope(using: adapter), !Task.isCancelled,
                  let run = self?.prepareCapture(for: read, using: adapter) else { return false }
            return await run()
        }
        displayTask = task
        return task
    }

    private func displayAdapter(for read: AssistantDisplayRead) -> AssistantDisplayCapture? {
        guard current, displayRead === read, let model else { return nil }
        return read.adapter(cliEnvironment: model.cliEnvironment())
    }

    private func prepareCapture(for read: AssistantDisplayRead,
                                using adapter: AssistantDisplayCapture) -> (@MainActor () async -> Bool)? {
        guard current, displayRead === read else { return nil }
        if displayOnly == nil { displayOnly = read.binding() }
        return prepareCapture(using: adapter)
    }

    private func prepareCapture(using adapter: AssistantDisplayCapture) -> (@MainActor () async -> Bool)? {
        guard let binding = displayOnly,
              let finish = nextDisplayRead(accept: { [displayRead] in
                  displayRead?.current != false && adapter.canPublish
              }),
              displayGeneration == nil || displayGeneration === adapter.generation else { return nil }
        displayGeneration = adapter.generation
        return { [admission] in
            await adapter.read(binding: binding, active: { admission.withLock { $0 } }, finish: finish)
        }
    }

    func revalidate() {
        if !current { revoke() }
    }

    nonisolated func revoke() {
        admission.withLock { $0 = false }
        if Thread.isMainThread {
            MainActor.assumeIsolated { retire() }
        } else {
            Task { @MainActor [weak self] in self?.retire() }
        }
    }

    private func retire() {
        show(self, nil)
        displayRead = nil
        displayOnly = nil
    }
}
