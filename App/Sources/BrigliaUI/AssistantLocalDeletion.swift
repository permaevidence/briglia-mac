import AppKit
import Combine
import HostKit
import LocalAuthentication
import os

/// One settings sheet: a new name or character, or for an extra its deletion
/// after one authentication. At most one write. The grid
/// selects a position to compare, never the identity sent to the primary.
/// With one assistant there is no grid: the checked list supplies the row.
@MainActor
final class AssistantLocalDeletion: ObservableObject {
    typealias Host = AssistantCreationHost
    typealias Authenticate = @MainActor (String, @escaping @MainActor @Sendable (Bool) -> Void) -> () -> Void
    enum Phase: Equatable {
        case loading, review, authenticating, confirm, checking, submitting
        case unavailable, denied, applied, refused(Host.DeletionFailure), unconfirmed, closed

        var finished: Bool {
            switch self {
            case .unavailable, .denied, .applied, .refused, .unconfirmed, .closed: return true
            default: return false
            }
        }
    }

    private var rows: [AssistantGridSnapshot.Row]
    private var index: Int
    private var revision: Int?
    private let primary: Host.Primary
    private let now: @Sendable () -> Double
    private let live: Bool
    private let current: @MainActor () -> Double?
    private let receiptObservation: (@MainActor (AssistantLocalDeletion) -> Double?)?
    private nonisolated let receipt: Host.DeletionReceipt
    private var removal: Host.Primary.Removal?
    var transitioned: Bool { removal != nil }
    private let dismiss: @MainActor () -> Void
    private let refresh: @MainActor () -> Void
    private var connect: @Sendable (Host.Primary) -> Host? = { Host($0) }
    private var authenticate: Authenticate = AssistantLocalDeletion.prompt
    private var cancelPrompt: (() -> Void)?
    private var prepared: (Host, Host.Roster)?
    private var confirmedUntil = Double.infinity
    private var notifying = false
    @Published private var notificationToggle = false
    private(set) var phase = Phase.loading
    private(set) var work: Task<Void, Never>?
    private(set) var computer: String?
    weak var parent: NSWindow?
    weak var window: NSWindow?
    var row: AssistantGridSnapshot.Row { rows[index] }

    @Published var name: String
    @Published private(set) var character: AssistantCharacter
    private(set) var saving = false
    private var keeps = true
    /// Nothing is kept after Cancel, or once the change may be saved.
    var typed: AssistantTyped? {
        guard computer != nil else { return earlier }
        guard keeps, phase != .submitting, renamed || character != row.character else { return nil }
        return .init(name: renamed && !trimmed.isEmpty ? name : nil, character: character != row.character ? character : nil)
    }
    /// Typed here before, and shown again.
    var earlier: AssistantTyped?
    /// A press found no fresh status. Nothing was sent and the page stays.
    private(set) var waiting = false
    /// A press on a status that was a moment too old. It goes on with the next one.
    private(set) var pressing: Task<Void, Never>?
    /// The list was another one when Delete was pressed. Nothing was deleted, and the page asks again.
    private(set) var listChanged = false
    /// The page closed by itself, not by the person.
    private(set) var ended = false
    /// Whether the last look found a fresh status.
    private var checked = false
    /// Sending began too late, for the status or for the password. Nothing has left, and nothing leaves any more.
    private var late = false
    /// When the last status was read, and where a line for the log goes: a fixed reason and that age, never a name.
    private var seen: Double?
    var note: @MainActor (String) -> Void = { _ in }
    var canDelete: Bool { index > 0 }
    var characters: [AssistantCharacter] {
        AssistantCharacter.allCases.filter { free in !rows.contains { $0.character == free && $0.id != row.id } }
    }
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var renamed: Bool { !trimmed.utf8.elementsEqual(row.name.utf8) }
    var nameIssue: AssistantCreationDraft.NameIssue? {
        guard renamed else { return nil }
        return AssistantCreationDraft.NameIssue.check(trimmed, taken: Set(rows.filter { $0.id != row.id }.map { $0.name.lowercased() }))
    }
    var canSave: Bool { phase == .review && nameIssue == nil && (renamed || character != row.character) }

    init(rows: [AssistantGridSnapshot.Row], index: Int, revision: Int?, primary: Host.Primary,
         now: @escaping @Sendable () -> Double, live: Bool,
         current: @escaping @MainActor () -> Double?,
         receiptObservation: (@MainActor (AssistantLocalDeletion) -> Double?)? = nil,
         dismiss: @escaping @MainActor () -> Void,
         refresh: @escaping @MainActor () -> Void) {
        self.rows = rows
        self.index = index
        name = rows[index].name
        character = rows[index].character
        self.revision = revision
        self.primary = primary
        self.now = now
        self.live = live
        self.current = current
        self.receiptObservation = receiptObservation
        receipt = Host.DeletionReceipt(now: now)
        self.dismiss = dismiss
        self.refresh = refresh
    }

    deinit {
        revoke()
        work?.cancel()
        cancelPrompt?()
    }

    #if DEBUG
    func useTestHost(_ reply: @escaping Host.Reply, authenticate: Authenticate?) {
        guard !live else { return }
        connect = { Host($0, testing: reply) }
        self.authenticate = authenticate ?? { _, complete in complete(false); return {} }
    }
    #endif

    #if DRIVER
    /// VM stories only: nothing in a guest can type into the system's own prompt.
    static var vmPasswordAccepted = false
    #endif

    private static func prompt(_ reason: String, complete: @escaping @MainActor @Sendable (Bool) -> Void) -> () -> Void {
        #if DRIVER
        if vmPasswordAccepted {
            Task { @MainActor in complete(true) }
            return {}
        }
        #endif
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
            Task { @MainActor in complete(success) }
        }
        return { context.invalidate() }
    }

    private func change(_ next: Phase) {
        if next != phase {
            waiting = false
            pressing?.cancel()
            pressing = nil
        }
        if next == .applied || next == .unconfirmed || (next == .closed && phase == .review) { keeps = false }
        phase = next
        guard !notifying else { return }
        notifying = true
        notificationToggle.toggle()
        notifying = false
    }

    // Keep installation facts from the original offer even when the automatic
    // display is gone. Primary separately pins the adopted paths and process.
    struct Origin: Equatable {
        let installation: Data?
        let version: Data?
        let generation: Int?
        let launch: Snapshot.Launch?
        let lease: String?

        init(_ s: Snapshot) {
            installation = s.installationID.map { Data($0.utf8) }
            version = s.owner.map { Data($0.version.utf8) }
            generation = s.lastGeneration
            launch = s.launch
            lease = s.leaseLabel
        }

        func matches(_ s: Snapshot) -> Bool { self == Self(s) }
    }

    /// While a deletion is on its way, a list with a higher number may already be without the assistant.
    func isUnchanged(in s: Snapshot) -> Bool {
        guard let revision, let activity = s.displayActivity(at: s.ownerObservedAt ?? 0) else { return false }
        return activity.revision <= revision
    }

    private func removalState(_ s: Snapshot, now: Double) -> Host.Primary.Removal? {
        guard let revision else { return nil }
        let survivors = rows.indices.dropFirst().filter { $0 != index }.map {
            (id: rows[$0].id.profileID, generation: rows[$0].id.generation)
        }
        return primary.removal(s, now: now, revision: revision + 1, survivors: survivors)
    }

    func showsReceipt(for s: Snapshot) -> Bool {
        guard phase == .applied || phase == .unconfirmed, let removal else { return false }
        return removalState(s, now: now()) == removal
    }

    func observeRemoval(_ s: Snapshot, origin: Origin, after pass: Int, observedAt: Double) -> Double? {
        // It has left. A gap before this status, or its age, says nothing about the answer.
        guard !saving, phase == .submitting, receipt.receiving, origin.matches(s),
              let next = s.pass, let sample = s.ownerObservedAt, sample <= now(),
              let state = removalState(s, now: sample),
              removal != .removed || state == .removed else { return nil }
        if next == pass {
            guard state == removal, sample == observedAt else { return nil }
        } else {
            guard next > pass, sample > observedAt else { return nil }
        }
        removal = state
        return sample
    }

    // Only deliberate presses need key status. The system prompt can take
    // the key window while the app and its original sheet remain visible.
    // An old status stops a press and the wait for an answer, not the page.
    private func valid(press: Bool = false) -> Bool {
        checked = false
        late = false
        guard !phase.finished, !Task.isCancelled, work?.isCancelled != true else { return false }
        let canReceive = phase == .submitting && !press && receipt.receiving
        // The password counts until the deletion has left, not while Briglia works on it.
        let unsent = phase == .submitting && receipt.unsent
        guard canReceive || now() < confirmedUntil else { late = unsent; return false }
        let observed: Double
        if canReceive, let sample = receiptObservation?(self), transitioned {
            observed = sample
        } else {
            guard !transitioned, let sample = current() else { return false }
            observed = sample
        }
        if live {
            guard NSApp.isActive || !press,
                  let parent, parent.isVisible, !parent.isMiniaturized else { return false }
            if let window {
                guard window.sheetParent === parent, parent.attachedSheet === window, window.attachedSheet == nil,
                      window.isVisible, !press || window.isKeyWindow else { return false }
            } else if press || phase != .loading && phase != .review { return false }
        }
        seen = observed
        checked = BreeObservation.isFresh(observedAt: observed, now: now())
        guard checked else { late = unsent; return canReceive || !press && phase != .submitting }
        if phase != .submitting { receipt.restart() }
        guard receipt.observe(until: observed + BreeObservation.maxAge, sendBefore: confirmedUntil) else { late = unsent; return false }
        return true
    }

    func revalidate() {
        guard !phase.finished else { return }
        let stays = valid()
        if checked && waiting {
            waiting = false
            change(phase)
        }
        // Typing needs no fresh status, only sending does. The entry ends
        // the page when the window goes or another Briglia answers.
        guard !stays, phase != .review, !late else { return }
        if phase == .submitting {
            revoke()
            giveUp(.unconfirmed, "another status")
        } else {
            stop()
        }
    }

    /// Before anything was sent. The password counts for 30 seconds, and the page says when they are over.
    private func stop() {
        guard !phase.finished, now() >= confirmedUntil else { return end() }
        deny()
    }

    private func deny() {
        revoke()
        prepared = nil
        change(.denied)
    }

    /// Another app or window came in front. Only a password that was already given does not wait there.
    func lostFocus() {
        if phase == .confirm || phase == .checking { deny() }
    }

    /// The page can't go on, or can't say what became of the change. The log says why.
    private func giveUp(_ next: Phase, _ reason: String) {
        let age = seen.map { String(format: "%.1f s old", now() - $0) } ?? "not read"
        note("settings page: \(next), \(reason), status \(age)")
        change(next)
    }

    private func end() {
        ended = true
        close()
    }

    func close() {
        guard phase != .closed else { return }
        invalidate()
        dismiss()
    }

    func invalidate() {
        guard phase != .closed else { return }
        revoke()
        work?.cancel()
        prepared = nil
        change(.closed)
        cancelPrompt?()
        cancelPrompt = nil
    }

    nonisolated func revoke() {
        receipt.revoke()
    }

    // Keep the worker's admission bounded even if the main thread is busy.
    private var active: @Sendable () -> Bool {
        { [receipt] in receipt.mayWrite }
    }

    private static nonisolated func offMain<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: body()) }
        }
    }

    /// Goes on with the list as it is now, if this assistant is still in it.
    private func follow(_ fresh: Host.Roster, from original: Host.Roster) -> Bool {
        guard fresh.key == original.key, fresh.computer.utf8.elementsEqual(original.computer.utf8),
              let list = AssistantLocalCreation.rows(fresh.members, installationID: row.id.installationID),
              let place = list.firstIndex(where: { $0.id == row.id }), place > 0,
              // It can get its own key when a phone is connected. A key never changes to another one.
              original.members[index]["key"].map({ $0 == fresh.members[place]["key"] }) != false else { return false }
        if !renamed { name = list[place].name }
        if character == row.character { character = list[place].character }
        rows = list
        index = place
        revision = fresh.revision
        return true
    }

    /// The page shows the list as it was just read. The window's can be a moment older, after a save or a change on a phone.
    /// Without a list in the window there is only the one assistant.
    private func adopt(_ roster: Host.Roster) -> Bool {
        guard roster.revision >= revision ?? 0, revision != nil || roster.members.count == 1,
              let list = AssistantLocalCreation.rows(roster.members, installationID: row.id.installationID),
              let place = revision == nil ? 0 : list.firstIndex(where: { $0.id == row.id }) else { return false }
        rows = list
        index = place
        revision = roster.revision
        name = row.name
        character = row.character
        return true
    }

    func open() {
        guard phase == .loading, work == nil, valid() else { return end() }
        work = Task { [weak self, connect, primary, active, now] in
            let known = OSAllocatedUnfairLock(initialState: (host: Host?.none, late: false))
            let look = { @Sendable () -> Result<(Host, Host.Roster), Host.DeletionFailure>? in
                let inTime: @Sendable () -> Bool = { active() || known.withLock { $0.late = true; return false } }
                guard inTime(), let host = known.withLock({ $0.host }) ?? connect(primary) else { return nil }
                known.withLock { $0.host = host }
                var refusal: Host.DeletionFailure?
                guard let roster = host.prepareDeletion(active: inTime, refused: { refusal = $0 })
                else { return refusal.map { .failure($0) } }
                return .success((host, roster))
            }
            var result = await Self.offMain(look)
            let late = known.withLock { $0.late }
            // Only the status got too old meanwhile. The page looks once more with the next one.
            if late, await BreeObservation.awaitFresh(now: now, reading: { [weak self] in
                self?.valid() == true ? self?.current() : nil
            }) {
                result = await Self.offMain(look)
            }
            guard let self, self.valid() else { self?.end(); return }
            if case .failure(let failure)? = result, [.busy, .phoneReset].contains(failure) {
                return self.change(.refused(failure))
            }
            guard case .success(let (host, roster))? = result, self.adopt(roster) else {
                var reason = late ? "status too old while the list was read" : "no list"
                if case .failure(let failure)? = result { reason = failure.rawValue }
                if case .success? = result { reason = "another list" }
                return self.giveUp(.unavailable, reason)
            }
            self.prepared = (host, roster)
            self.computer = roster.computer
            if let name = self.earlier?.name { self.name = name }
            if let character = self.earlier?.character, self.characters.contains(character) { self.character = character }
            self.change(.review)
        }
    }

    func pick(_ value: AssistantCharacter) {
        guard phase == .review, characters.contains(value) else { return }
        character = value
    }

    /// `again`: the same press, after it was too late once.
    func save(again: Bool = false) {
        guard !notifying, canSave, let (host, roster) = prepared else { return }
        guard valid(press: true) else { return hold { $0.save(again: again) } }
        prepared = nil
        saving = true
        let name = renamed ? trimmed : nil
        let picked = character == row.character ? nil : character.rawValue
        change(.submitting)
        guard phase == .submitting else { return }
        work = Task { [weak self, active, index, receipt] in
            let result = await withTaskCancellationHandler {
                await Self.offMain {
                    host.edit(from: roster, index: index, name: name, character: picked, receipt: receipt, active: active)
                }
            } onCancel: { receipt.revoke() }
            self?.settle(result) { $0.takeBack(to: .review, with: (host, roster), again: again) { $0.save(again: true) } }
        }
    }

    /// Nothing has left. The page is as it was, and the same press goes on with the next status, once.
    private func takeBack(to page: Phase, with list: (Host, Host.Roster), again: Bool,
                          press: @escaping @MainActor (AssistantLocalDeletion) -> Void) {
        saving = false
        prepared = list
        change(page)
        guard phase == page else { return }
        again ? wait() : hold(press)
    }

    private func wait() {
        waiting = true
        change(phase)
    }

    /// The press is checked again then like any other. Without a next status the page says so.
    private func hold(_ press: @escaping @MainActor (AssistantLocalDeletion) -> Void) {
        guard pressing == nil else { return }
        waiting = false
        let typed = (name, character)
        pressing = Task { [weak self, now] in
            let fresh = await BreeObservation.awaitFresh(now: now) { [weak self] in
                guard let self, (self.name, self.character) == typed, self.valid() else { return nil }
                return self.current()
            }
            guard let self, !Task.isCancelled else { return }
            self.pressing = nil
            self.change(self.phase)
            guard (self.name, self.character) == typed else { return }
            if fresh, self.valid(press: true) { return press(self) }
            self.phase == .review || self.valid() ? self.wait() : self.stop()
        }
        // The buttons are grey meanwhile.
        change(phase)
    }

    func requestAuthentication(_ l: L) {
        guard !notifying, canDelete, phase == .review else { return }
        guard valid(press: true) else { return hold { $0.requestAuthentication(l) } }
        change(.authenticating)
        guard valid() else { return end() }
        // macOS puts this after "Briglia is trying to".
        let reason = l("delete this assistant", "eliminare questo assistente")
        let cancel = authenticate(reason) { [weak self] success in
            guard let self, self.phase == .authenticating else { return }
            guard self.valid() else { return self.end() }
            let invalidate = self.cancelPrompt
            self.cancelPrompt = nil
            if success { self.confirmedUntil = self.now() + 30 }
            self.change(success ? .confirm : .denied)
            invalidate?()
        }
        if phase == .authenticating { cancelPrompt = cancel } else { cancel() }
    }

    func confirm(again: Bool = false) {
        guard !notifying, phase == .confirm, let (host, original) = prepared else { return }
        guard valid(press: true) else { return valid() ? hold { $0.confirm(again: again) } : stop() }
        prepared = nil
        listChanged = false
        change(.checking)
        guard valid() else { return end() }
        work = Task { [weak self, active] in
            let old = OSAllocatedUnfairLock(initialState: false)
            let look = await Self.offMain { () -> Result<Host.Roster, Host.DeletionFailure>? in
                var refusal: Host.DeletionFailure?
                let inTime: @Sendable () -> Bool = { active() || old.withLock { $0 = true; return false } }
                guard let roster = host.prepareDeletion(active: inTime, refused: { refusal = $0 })
                else { return refusal.map { .failure($0) } }
                return .success(roster)
            }
            guard let self, self.phase == .checking else { return }
            guard self.valid(press: true) else {
                guard self.valid() else { return self.stop() }
                // Only the status is late. Nothing was deleted, and the same press begins again with the next one.
                return self.takeBack(to: .confirm, with: (host, original), again: false) { $0.confirm(again: again) }
            }
            // It was late during the look, and the next one is there already.
            if look == nil, old.withLock({ $0 }) {
                return self.takeBack(to: .confirm, with: (host, original), again: again) { $0.confirm(again: true) }
            }
            if case .failure(let failure)? = look { return self.change(.refused(failure)) }
            let shown = self.row
            guard case .success(let fresh)? = look, self.follow(fresh, from: original) else {
                return self.giveUp(.unavailable, look == nil ? "no list before deleting" : "another list before deleting")
            }
            self.prepared = (host, fresh)
            // The person confirmed what the page showed. With a new name or character it asks again.
            guard self.row.name.utf8.elementsEqual(shown.name.utf8), self.row.character == shown.character else { return self.askAgain() }
            self.change(.submitting)
            let takeBack: @MainActor (AssistantLocalDeletion) -> Void = {
                $0.takeBack(to: .confirm, with: (host, fresh), again: again) { $0.confirm(again: true) }
            }
            guard self.valid(press: true) else { return self.late ? self.settle(.unconfirmed, unsent: takeBack) : self.end() }
            let place = self.index
            let result = await withTaskCancellationHandler {
                await Self.offMain { [receipt = self.receipt] in
                    host.delete(from: fresh, index: place, receipt: receipt, active: active)
                }
            } onCancel: { self.revoke() }
            self.settle(result, unsent: takeBack)
        }
    }

    private func askAgain() {
        listChanged = true
        change(.confirm)
    }

    /// `unsent`: what to do when it never left, because the status got too old just then.
    private func settle(_ result: Host.DeletionResult, unsent: @MainActor (AssistantLocalDeletion) -> Void) {
        guard valid() else {
            if late { return now() < confirmedUntil ? unsent(self) : deny() }
            revoke()
            if phase == .submitting { giveUp(.unconfirmed, "another status with the answer") }
            refresh()
            return
        }
        switch receipt.finish(result, requiring: transitioned ? revision.map { $0 + 1 } : nil) {
        case .applied: change(.applied)
        case .refused(.stale) where !saving: return askAgain()
        case .refused(let failure):
            change(.refused(failure))
            return
        case .unconfirmed: giveUp(.unconfirmed, "no answer")
        }
        refresh()
    }
}
