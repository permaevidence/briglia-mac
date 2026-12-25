import AppKit
import Combine
import HostKit
import SwiftUI
import os

/// One explicit opening under the ordinary hosted primary. Every request,
/// including refresh, belongs to the same checked socket owner.
@MainActor
final class AssistantLocalPicker: ObservableObject {
    typealias Host = AssistantCreationHost
    typealias Session = AssistantPickerSession
    typealias Panel = AssistantPickerPanel.Presentation

    private let now: @Sendable () -> Double
    private let live: Bool
    private let lang: Lang
    /// The time of the last full answer, while the same Briglia gives it and this assistant is still there.
    private let current: @MainActor () -> Double?
    private let dismiss: @MainActor () -> Void
    private let changed: @MainActor () -> Void
    private let unavailable: @MainActor (AssistantPickerChoice.Refusal?) -> Void
    private var connect: @Sendable (Host.Primary) -> Host? = { Host($0) }
    private weak var parent: NSWindow?
    private weak var window: NSWindow?
    private var attached = false
    private var closed = false
    private var transitioning = false
    private var observation: AnyCancellable?
    @Published private var notificationToggle = false
    private nonisolated let deadline = OSAllocatedUnfairLock(initialState: Double.infinity)

    /// How a choice without a clear answer is looked up: the pause before each
    /// look, and the seconds since the choice in which another one can start.
    static var looks = (pause: Duration.milliseconds(500), seconds: Host.limit("assistant_picker_choose"))
    private var choosing = false
    /// Why the last request changed nothing.
    private var refusal: (verb: Host.Picker, reason: AssistantPickerChoice.Refusal)?
    /// Whether the choice on its way has left this Mac.
    private var written: OSAllocatedUnfairLock<Bool>?
    /// A choice left and its answer isn't here yet.
    var unproven: Bool { written?.withLock { $0 } == true }
    var row: AssistantGridSnapshot.Row?
    /// Surely no choice has left this page.
    private(set) var untouched = true
    /// The page closed by itself, not by the person.
    private(set) var ended = false
    /// The answer came from another process, or the assistant is not the same any more.
    private nonisolated let replaced = OSAllocatedUnfairLock(initialState: false)
    private(set) var work: Task<Void, Never>?
    private(set) var initialRead: Task<Void, Never>?
    private(set) var panel: Panel?

    init(now: @escaping @Sendable () -> Double, live: Bool, lang: Lang, parent: NSWindow?,
         current: @escaping @MainActor () -> Double?, dismiss: @escaping @MainActor () -> Void,
         changed: @escaping @MainActor () -> Void,
         unavailable: @escaping @MainActor (AssistantPickerChoice.Refusal?) -> Void) {
        self.now = now
        self.live = live
        self.lang = lang
        self.parent = parent
        self.current = current
        self.dismiss = dismiss
        self.changed = changed
        self.unavailable = unavailable
    }

    #if DEBUG
    func useTestHost(_ reply: @escaping Host.Reply) {
        guard !live, work == nil else { return }
        connect = { Host($0, testing: reply) }
    }
    #endif

    deinit { revoke() }

    nonisolated func revoke() {
        deadline.withLock { $0 = -.infinity }
    }

    func close() {
        guard !closed else { return }
        ended = current() == nil || replaced.withLock { $0 }
        // Closed by the person while all still stands. The list is read again and names the AI.
        if !ended { written = nil }
        revoke()
        dismiss()
    }

    func invalidate() {
        guard !closed else { return }
        closed = true
        revoke()
        work?.cancel()
        observation = nil
        let old = panel
        panel = nil
        old?.session.dismiss()
    }

    // An old reading closes nothing. It only keeps a choice from being sent.
    // Only Apply needs the active app. People leave to copy a model's name.
    private func valid(press: Bool = false) -> Bool {
        guard !closed, let observed = current() else { return false }
        if live {
            guard NSApp.isActive || !press, let parent, parent.isVisible, !parent.isMiniaturized else { return false }
            if attached || press {
                guard let window, window.isVisible, window.sheetParent === parent,
                      parent.attachedSheet === window, window.attachedSheet == nil,
                      !press || window.isKeyWindow else { return false }
            } else if panel == nil && parent.attachedSheet != nil {
                return false
            }
        }
        return deadline.withLock { until in
            guard until != -.infinity else { return false }
            until = observed + BreeObservation.maxAge
            return true
        }
    }

    func revalidate() {
        guard valid() else { return close() }
        panel?.session.revalidate()
    }

    // Cancellation of a replaced host lookup only withdraws that attempt.
    // The worker checks the pin, and until a choice is written also the age of
    // the reading, even while the main actor is busy.
    private func perform<T: Sendable>(request: Session.Request? = nil, attempt: Session.HostAttempt? = nil,
                                      written: OSAllocatedUnfairLock<Bool>? = nil,
                                      _ body: @escaping @Sendable (@escaping @Sendable () -> Bool) -> T?) async -> T? {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let allowed: @Sendable () -> Bool = { [deadline, now] in
            let until = deadline.withLock { $0 }
            guard !cancelled.withLock({ $0 }), until != -.infinity else { return false }
            return written?.withLock { $0 } != false || now() <= until
        }
        // A publication can revoke off-queue before its main-actor cleanup.
        // Sample only in-memory window/model evidence here. No lock is held
        // across the hop, and the main actor never waits on the worker.
        let eligible: @Sendable () -> Bool = { [weak self] in
            MainActor.assumeIsolated { [weak self] in
                guard let self, self.valid() else { self?.revoke(); return false }
                guard let request else { return self.panel == nil }
                guard let panel = self.panel, panel.request === request, panel.current else { return false }
                return attempt == nil || panel.session.hostAttempt === attempt
            }
        }
        let active: @Sendable () -> Bool = {
            guard allowed() else { return false }
            let current = Thread.isMainThread ? eligible() : DispatchQueue.main.sync(execute: eligible)
            return current && allowed()
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = active() ? body(active) : nil
                    continuation.resume(returning: active() ? result : nil)
                }
            }
        } onCancel: { [weak self] in
            cancelled.withLock { $0 = true }
            if attempt == nil { self?.revoke() }
            Task { @MainActor [weak self] in
                if attempt == nil || self?.panel?.session.hostAttempt === attempt { self?.close() }
            }
        }
    }

    private enum Destination: Sendable {
        case main(Host)
        case worker(Host.PickerWorker)

        var profileArguments: [String] {
            switch self {
            case .main: return []
            case .worker(let worker): return ["--profile", worker.profile]
            }
        }
    }

    func open(primary: Host.Primary, installationID: String, shown: AssistantGridSnapshot, revision: Int) {
        begin(primary: primary, installationID: installationID, shown: shown, revision: revision, worker: nil)
    }

    func open(primary: Host.Primary, installationID: String, shown: AssistantGridSnapshot, revision: Int,
              worker: Host.PickerRow) {
        begin(primary: primary, installationID: installationID, shown: shown, revision: revision, worker: worker)
    }

    private func begin(primary: Host.Primary, installationID: String, shown: AssistantGridSnapshot, revision: Int,
                       worker: Host.PickerRow?) {
        guard work == nil, valid() else { return close() }
        work = Task { [weak self, connect] in
            guard let self, !Task.isCancelled, self.valid() else { self?.close(); return }
            let refused = OSAllocatedUnfairLock(initialState: Host.DeletionFailure?.none)
            let prepared: (Host, Host.Roster)? = await self.perform { active in
                guard let host = connect(primary), let roster = host.prepareDeletion(active: active, refused: { failure in
                    refused.withLock { $0 = failure }
                }) else { return nil }
                return (host, roster)
            }
            guard !Task.isCancelled, self.valid() else { return self.close() }
            guard let (host, roster) = prepared,
                  let context = Self.context(roster, installationID: installationID, shown: shown,
                                             revision: revision, index: worker?.index ?? 0)
            else {
                self.unavailable(AssistantPickerChoice.Refusal(refused.withLock { $0 }))
                self.close()
                return
            }
            if let worker {
                let pinned: Host.PickerWorker? = await self.perform { active in
                    host.pinWorker(worker, roster: roster, active: active)
                }
                guard !Task.isCancelled, self.valid() else { return self.close() }
                guard let pinned else {
                    self.unavailable(nil)
                    self.close()
                    return
                }
                self.start(.worker(pinned), context: context)
            } else {
                self.start(.main(host), context: context)
            }
        }
    }

    private static func context(_ roster: Host.Roster, installationID: String,
                                shown: AssistantGridSnapshot, revision: Int, index: Int) -> Session.Context? {
        guard roster.revision == revision, roster.members.count == shown.rows.count,
              roster.members.indices.contains(index), roster.members.first?["key"] == roster.key else { return nil }
        var rows: [AssistantGridSnapshot.Row] = []
        for (member, row) in zip(roster.members, shown.rows) {
            guard let id = member["id"], id.utf8.elementsEqual(row.id.profileID.utf8),
                  let generation = member["generation"], generation.utf8.elementsEqual(row.id.generation.utf8),
                  let name = member["name"], name.utf8.elementsEqual(row.name.utf8),
                  row.character == .named(member["character"]) else { return nil }
            let target = AssistantTarget(installationID: installationID, profileID: id, generation: generation)
            rows.append(.init(id: target, name: name, character: row.character, provider: "", state: .unavailable,
                              canChooseProvider: rows.count == index, canOpenSettings: false, canRetry: false))
        }
        guard let main = rows.first, main.id.profileID == "default",
              let grid = AssistantGridSnapshot(computer: roster.computer, rows: rows,
                                               canCreate: false, canManagePhones: false) else { return nil }
        let target = rows[index].id
        let binding: Session.Binding
        if let key = roster.members[index]["key"] {
            binding = .init(target: target, computerKey: roster.key, assistantKey: key)
        } else {
            guard let local = Session.Binding(localExtra: target, computerKey: roster.key) else { return nil }
            binding = local
        }
        return .init(grid: grid, binding: binding, supportsPickerV2: true, admitted: true)
    }

    private func start(_ host: Destination, context: Session.Context) {
        let reader = AssistantPickerRead { [weak self] request, binding in
            guard let self, request.profileArguments == host.profileArguments, binding == context.binding else {
                throw AssistantPickerRead.Failure.invalidScope
            }
            return try await self.send(.read, input: request.input, host: host, binding: binding)
        }
        let current: @MainActor (AssistantTarget) -> Session.Context? = { [weak self] target in
            guard let self, !Task.isCancelled, self.valid() else { self?.close(); return nil }
            return target == context.binding.target ? context : nil
        }
        let session: Session
        if context.binding.isLocalExtra {
            guard case .worker = host,
                  let local = Session(localExtra: context.binding, current: current, read: reader.read) else { return close() }
            session = local
        } else {
            session = Session(current: current, read: reader.read)
        }
        guard let job = session.open(.provider(context.binding.target), shown: context) else { return close() }
        // A cancelled read can finish before entering the transport.
        observation = session.$state.sink { [weak self] state in
            switch state {
            case .closed, .unavailable: self?.close()
            default: break
            }
        }
        initialRead = job
        present(session, host: host, context: context)
        if live {
            DispatchQueue.main.asyncAfter(deadline: .now() + BreeObservation.maxAge) { [weak self] in
                guard let self, !self.attached else { return }
                // The sheet can open while another app is in front.
                self.attached = true
                self.revalidate()
            }
        }
    }

    private func send(_ verb: Host.Picker, input: Data, host: Destination, binding: Session.Binding,
                      request: Session.Request? = nil, operation: UUID? = nil) async throws -> Data {
        try Task.checkCancellation()
        guard !choosing, valid(press: verb == .choose) else {
            close()
            throw CancellationError()
        }
        guard let panel, panel.current, panel.request.binding == binding,
              request == nil || panel.request === request else { throw AssistantPickerRead.Failure.invalidScope }
        switch verb {
        case .read:
            guard case .loading = panel.session.state else { throw AssistantPickerRead.Failure.invalidScope }
        case .hosts:
            guard case .loading(let query) = panel.session.hostState, query.input == input,
                  panel.session.state.snapshot?.hostQuery(model: query.model) == query else {
                throw AssistantPickerRead.Failure.invalidScope
            }
        case .choose:
            guard case .submitting = panel.session.choiceState else { throw AssistantPickerRead.Failure.invalidScope }
            choosing = true
        }
        refusal = nil
        defer {
            if verb == .choose {
                choosing = false
                self.written = nil
            }
        }
        if verb == .choose {
            let ready = await BreeObservation.awaitFresh(now: now) { [weak self] in
                guard let self, self.valid() else { return nil }
                return self.current()
            }
            guard valid() else { close(); throw CancellationError() }
            guard self.panel?.request === panel.request, case .submitting = panel.session.choiceState else {
                throw AssistantPickerRead.Failure.unavailable
            }
            // Nothing has been sent yet.
            guard ready else { throw refuse(verb, .notAnswering) }
        }
        let refused = OSAllocatedUnfairLock(initialState: Host.DeletionFailure?.none)
        let written = verb == .choose ? OSAllocatedUnfairLock(initialState: false) : nil
        let before = untouched
        if verb == .choose {
            self.written = written
            untouched = false
        }
        let attempt = verb == .hosts ? panel.session.hostAttempt : nil
        let until = ContinuousClock.now + .seconds(Self.looks.seconds)
        let result = await ask(verb, input: input, host: host, request: panel.request, attempt: attempt,
                               written: written, refused: refused)
        if written?.withLock({ $0 }) == false { untouched = before }
        guard valid() else { close(); throw CancellationError() }
        guard !Task.isCancelled, panel.current, self.panel?.request === panel.request,
              attempt == nil || panel.session.hostAttempt === attempt else {
            throw AssistantPickerRead.Failure.unavailable
        }
        if let result, operation.map({
            AssistantPickerChoice.decode(result, binding: binding, operationID: $0).clear
        }) != false { return result }
        if let reason = AssistantPickerChoice.Refusal(refused.withLock { $0 }) { throw refuse(verb, reason) }
        // A choice that left without an answer may have been applied.
        if written?.withLock({ $0 }) == false { throw refuse(verb, .notAnswering) }
        if let operation, let shown = panel.session.state.snapshot,
           let found = await lookUp(operation, since: shown, host: host, request: panel.request, written: written, until: until) {
            throw AssistantPickerChoice.LookedUp(outcome: found)
        }
        guard valid() else { close(); throw CancellationError() }
        if let result { return result }
        throw AssistantPickerRead.Failure.unavailable
    }

    private func ask(_ verb: Host.Picker, input: Data, host: Destination, request: Session.Request,
                     attempt: Session.HostAttempt? = nil, written: OSAllocatedUnfairLock<Bool>?,
                     refused: OSAllocatedUnfairLock<Host.DeletionFailure?>? = nil) async -> Data? {
        let computer = request.binding.computerKey
        return await perform(request: request, attempt: attempt, written: written) { [weak self] active in
            let lost: @Sendable () -> Void = { [weak self] in
                self?.replaced.withLock { $0 = true }
                self?.revoke()
            }
            let sent: @Sendable (DispatchTime) -> Void = { _ in written?.withLock { $0 = true } }
            let reason: (Host.DeletionFailure) -> Void = { failure in refused?.withLock { $0 = failure } }
            switch host {
            case .main(let primary):
                return primary.picker(verb, input: input, computer: computer, active: active,
                                      lostOwner: lost, didWrite: sent, refused: reason)
            case .worker(let worker):
                return worker.picker(verb, input: input, active: active, lostOwner: lost, didWrite: sent, refused: reason)
            }
        }
    }

    /// The choice has left and is never sent again. Only the AI page is read,
    /// at least once, until it answers. The pause also gives Briglia the time to
    /// notice a closed connection. After that it starts nothing for it any more.
    private func lookUp(_ operation: UUID, since shown: AssistantPickerSnapshot, host: Destination,
                        request: Session.Request, written: OSAllocatedUnfairLock<Bool>?,
                        until: ContinuousClock.Instant) async -> AssistantPickerChoice.Outcome? {
        guard let query = AssistantPickerRead.Request(request.binding)?.input else { return nil }
        repeat {
            try? await Task.sleep(for: Self.looks.pause)
            guard !Task.isCancelled, valid(), panel?.request === request else { return nil }
            if let data = await ask(.read, input: query, host: host, request: request, written: written),
               let now = AssistantPickerSnapshot(data, captured: request.binding, current: request.binding) {
                return now.outcome(of: operation, since: shown)
            }
        } while ContinuousClock.now < until
        return nil
    }

    private func refuse(_ verb: Host.Picker, _ reason: AssistantPickerChoice.Refusal) -> AssistantPickerChoice.Refusal {
        refusal = (verb, reason)
        return reason
    }

    private func present(_ session: Session, host: Destination, context: Session.Context) {
        guard valid(), let request = session.state.request,
              var next = Panel(session: session, request: request, shown: context, lang: lang,
                readHosts: { [weak self] query in
                    guard let self, query.binding == context.binding else { throw AssistantPickerRead.Failure.invalidScope }
                    return try await self.send(.hosts, input: query.input, host: host, binding: query.binding, request: request)
                }, transport: { [weak self] choice, binding in
                    guard let self, choice.profileArguments == host.profileArguments, binding == context.binding else {
                        throw AssistantPickerRead.Failure.invalidScope
                    }
                    return try await self.send(.choose, input: choice.input, host: host, binding: binding, request: request,
                                               operation: choice.operationID)
                }, onDismiss: { [weak self] old in
                    if self?.panel?.request === old { self?.close() }
                }, onRefresh: { [weak self, weak session] old in
                    guard let self, let session, self.panel?.request === old else { return }
                    self.present(session, host: host, context: context)
                }) else { return close() }
        next.window = .init(current: { [weak self] in
            self?.panel?.request === request
        }, reserveRefresh: { [weak self] in
            guard let self, !self.transitioning, self.panel?.request === request else { return false }
            guard self.valid() else { self.close(); return false }
            self.transitioning = true
            return true
        }, refusal: { [weak self] verb in
            guard let refusal = self?.refusal, refusal.verb == verb else { return nil }
            return refusal.reason
        })
        transitioning = true
        panel = next
        notificationToggle.toggle()
        if !closed { changed() }
        transitioning = false
    }

    struct Sheet: View {
        @ObservedObject var owner: AssistantLocalPicker

        var body: some View {
            ZStack {
                if let panel = owner.panel {
                    AssistantPickerPanel(panel).id(ObjectIdentifier(panel.request))
                }
            }
            .background { SheetWindow(owner: owner).allowsHitTesting(false) }
            .onDisappear { owner.close() }
        }
    }

    private struct SheetWindow: NSViewRepresentable {
        let owner: AssistantLocalPicker

        func makeNSView(context: Context) -> Observer {
            let view = Observer(frame: .zero)
            view.owner = owner
            return view
        }

        func updateNSView(_ view: Observer, context: Context) {}

        final class Observer: NSView {
            weak var owner: AssistantLocalPicker?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                let center = NotificationCenter.default
                center.removeObserver(self)
                guard let owner else { return }
                guard let window, owner.window == nil || owner.window === window else { return owner.close() }
                owner.window = window
                for name in [NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification,
                             NSWindow.willBeginSheetNotification, NSWindow.didMiniaturizeNotification] {
                    center.addObserver(self, selector: #selector(changed(_:)), name: name, object: window)
                }
                if window.isKeyWindow { owner.attached = true }
            }

            @objc private func changed(_ note: Notification) {
                guard let owner else { return }
                guard note.name == NSWindow.didBecomeKeyNotification else { return owner.close() }
                owner.attached = true
                owner.revalidate()
            }
        }
    }
}
