import AppKit
import Combine
import HostKit
import SwiftUI

/// One offer spans consecutive observations of the same hosted primary.
/// Buttons, window callbacks and the sheet all spend that same offer.
@MainActor
final class AssistantLocalEntry {
    @MainActor private final class Offer {
        let primary: AssistantCreationHost.Primary
        let deletionOrigin: AssistantLocalDeletion.Origin
        let id: String
        let solo: Bool
        var pass: Int
        var observedAt: Double
        enum State { case offered, opening, started }
        var state = State.offered
        enum Registration { case none, provisional, complete }
        var registration = Registration.none
        var submitted = false
        /// Since this creation was sent, one status has said again that there are others and that the app's own part runs them.
        var settled = false
        var followed = false

        init?(_ s: Snapshot, now: Double) {
            guard let primary = AssistantCreationHost.Primary(s, now: now), let pass = s.pass,
                  let a = s.adoption, let owner = s.owner, let image = owner.image, let time = s.ownerObservedAt,
                  let starter = s.starter, !starter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            // An unambiguous UTF-8 tuple, kept private to the draft. Neither
            // the display generation nor the updater identifies this install.
            let fields: [String?] = [a.executable, a.dataRoot, a.permissionsPassed, a.cliVersion,
                                     starter, owner.instanceID, String(owner.pid), String(owner.startTime), String(image)]
            guard let bytes = try? JSONEncoder().encode(fields) else { return nil }
            id = bytes.base64EncodedString()
            self.primary = primary
            deletionOrigin = .init(s)
            self.pass = pass
            observedAt = time
            solo = s.extras == nil && owner.runner?.mainGeneration == nil
        }
    }

    private weak var model: AppModel?
    fileprivate weak var observer: LocalCreationWindow.Observer?
    var visible: Bool {
        guard let model, model.mainWindowVisible else { return false }
        guard model.live else { return true }
        guard let window = observer?.window else { return false }
        return window.isVisible && !window.isMiniaturized && !NSApp.isHidden &&
            (panel != nil || deletion != nil || picker != nil || window.attachedSheet == nil)
    }
    /// The user can see the window: it isn't closed, hidden, in the Dock or behind others.
    var onScreen: Bool {
        guard model?.live == true else { return true }
        return observer?.window?.occlusionState.contains(.visible) == true
    }
    private let creation: AssistantLocalCreation
    private let now: @Sendable () -> Double
    private var offer: Offer?
    private var lifetime: AssistantCreationExecutor.Lifetime?
    private var notifying = false
    private(set) var preparation: Task<Void, Never>?
    private(set) var pickerTask: Task<Void, Never>?
    private(set) var pressing: Task<Void, Never>?
    private(set) var panel: AssistantCreationPanel?
    private(set) var deletion: AssistantLocalDeletion?
    private(set) var picker: AssistantLocalPicker?
    // Hiding the window closes a form. What was typed is there again while the app runs.
    private var newAssistant: AssistantTyped?
    private var edits: [String: AssistantTyped] = [:]
    // A revision can disappear and return without replacing the display.
    // Retire only the affected Provider buttons when that happens.
    private final class ProviderOffer {
        let grid: AssistantGridSnapshot
        let revision: Int
        let worker: AssistantCreationHost.PickerRow?
        init(_ grid: AssistantGridSnapshot, revision: Int, worker: AssistantCreationHost.PickerRow?) {
            self.grid = grid
            self.revision = revision
            self.worker = worker
        }
    }
    private var providerOffers: [Int: ProviderOffer] = [:]
    #if DEBUG
    var testingReply: AssistantCreationHost.Reply?
    var testingAuthentication: AssistantLocalDeletion.Authenticate?
    #endif

    init(model: AppModel, creation: AssistantLocalCreation,
         now: @escaping @Sendable () -> Double = { Driver.monotonicSeconds() }) {
        self.model = model
        self.creation = creation
        self.now = now
    }

    deinit {
        preparation?.cancel()
        pickerTask?.cancel()
        pressing?.cancel()
        lifetime?.retire()
        picker?.revoke()
        if let picker {
            if Thread.isMainThread { MainActor.assumeIsolated { picker.invalidate() } }
            else { Task { @MainActor in picker.invalidate() } }
        }
        deletion?.revoke()
        if let deletion {
            if Thread.isMainThread { MainActor.assumeIsolated { deletion.invalidate() } }
            else { Task { @MainActor in deletion.invalidate() } }
        }
    }

    private func current(_ key: Offer, requireWindow: Bool = true) -> Snapshot? {
        guard offer === key, let model, !requireWindow || visible,
              var s = model.localCreationSnapshot else { return nil }
        // The first one after the last was deleted: while the list is being changed, Briglia leaves out whether there are
        // others, and then the runner is checked anew. This creation is sent and its page sends nothing more, so until both
        // are known again it only has to be the same first assistant.
        // The same goes for a new name or character that is on its way: it changes the list too.
        let saves = deletion?.saving == true && deletion?.phase == .submitting
        let sent = !key.solo && (saves || (key.submitted && !key.settled && (panel?.phase == .submitting || panel?.phase == .applied)))
        if sent, s.extras?.state == .checking { s.owner?.supervisor = nil }
        // An open form outlives an old reading. What it sends waits for a fresh one.
        let time = key.state == .started ? s.ownerObservedAt ?? now() : now()
        guard key.state == .started || BreeObservation.isFresh(observedAt: key.observedAt, now: time),
              let latest = Offer(s, now: time), latest.id == key.id else { return nil }
        if key.solo && (latest.pass < key.pass || latest.observedAt < key.observedAt) { return nil }
        // The first creation can publish its registry before the socket
        // replies. Validate the entire new primary first. Compare against
        // the original pin without the newly introduced runner extension
        // only for this submission and this exact main generation.
        if key.solo, let runner = s.owner?.runner, let generation = runner.mainGeneration {
            guard key.submitted, let panel, s.owner?.registry == true, runner.api == 1,
                  panel.draft.input.picker.binding.target.generation == generation else { return nil }
            switch runner.hasExtras {
            case false?: return nil
            case true?:
                guard key.registration == .complete || latest.pass > key.pass else { return nil }
            case nil:
                // While the first record is being added, the owner can omit
                // has_extras. Only a newer read can enter this state. Reuse
                // the same read for receipt validation and its one follow-up.
                guard key.registration != .complete, panel.draft.input.grid.rows.count == 1,
                      s.owner?.supervisor == false else { return nil }
                if let extras = s.extras {
                    guard extras.state == .unavailable || extras.state == .checking, !extras.ownedSupervisor,
                          extras.rows.isEmpty, extras.revision == nil else { return nil }
                }
                if latest.pass == key.pass {
                    guard key.registration == .provisional, latest.observedAt == key.observedAt else { return nil }
                } else {
                    guard panel.phase == .submitting, latest.observedAt > key.observedAt else { return nil }
                }
            }
            s.owner?.runner = nil
        } else if key.registration != .none || (!sent && s.owner?.registry == true && s.owner?.runner?.hasExtras == nil) {
            return nil
        }
        guard key.primary.matches(s, now: time) else { return nil }
        return s
    }

    func action() -> (@MainActor (() -> Void) -> Void)? {
        guard !notifying, let s = model?.localCreationSnapshot else { return nil }
        if offer == nil { offer = Offer(s, now: now()) }
        guard let key = offer, key.state == .offered, current(key, requireWindow: false) != nil else { return nil }
        return { [weak self, weak key] show in
            guard let self, let key, key.state == .offered, !self.notifying,
                  self.current(key, requireWindow: false) != nil else { return }
            key.state = .opening
            self.watch(key)
            show()
            guard self.offer === key else { return }
            self.windowChanged()
            self.changed()
        }
    }

    /// "Try again" on the page of a refused creation. Nothing was created, so the form opens anew as it was filled in.
    func again(_ refused: AssistantCreationPanel) {
        guard panel === refused, case .refused = refused.phase, refused.close() else { return }
        guard let start = model?.newAssistantPress else { return cannotCreate() }
        start({})
    }

    private func cannotCreate(_ reason: String? = nil) {
        guard let model else { return }
        let l = model.l
        model.question = Question(title: l("You can't create an assistant right now.", "Al momento non puoi creare un assistente."),
                                  text: reason ?? l("Check that Briglia is on, then try again.",
                                                    "Controlla che Briglia sia acceso, poi riprova."),
                                  confirm: "", cancel: l("Close", "Chiudi"), action: .none)
    }

    func settings(for grid: AssistantGridSnapshot) -> [Int: () -> Void] {
        guard visible, let model, let revision = model.deletionRevision(for: grid, now: now()),
              action() != nil, let key = offer else { return [:] }
        let open = settings(key, rows: grid.rows, list: (grid, revision))
        var actions: [Int: () -> Void] = [:]
        for index in grid.rows.indices { actions[index] = { open(index) } }
        return actions
    }

    /// The gears as they are pressed. Every few seconds the status is too old for a moment, because a look at the other
    /// assistants takes longer. A press then waits for the next one, and the page opens under the same conditions as ever.
    func gears(for grid: AssistantGridSnapshot) -> [Int: () -> Void] {
        guard waits(for: grid) != nil || waitsForList else { return [:] }
        return Dictionary(uniqueKeysWithValues: grid.rows.indices.map { index in
            (index, { [weak self] in
                self?.press(on: grid.rows[index].id) { entry, input, index in
                    entry.settings(for: input.snapshot)[index]?()
                    return entry.deletion != nil
                }
            })
        })
    }

    /// A press on one assistant. While it waits, the list can be read again, after a save for one. It stays a press on
    /// the same assistant, wherever that one is then, and ends when it's no longer there.
    private func press(on id: AssistantTarget, open: @escaping @MainActor (AssistantLocalEntry, AssistantGridInput, Int) -> Bool) {
        func shown(_ entry: AssistantLocalEntry) -> (AssistantGridInput, Int)? {
            guard let input = entry.model?.assistantGridInput,
                  let index = input.snapshot.rows.firstIndex(where: { $0.id == id }) else { return nil }
            return (input, index)
        }
        press(while: { $0.visible && $0.onlyOld != nil && $0.inFront && shown($0) != nil }, open: { entry in
            shown(entry).map { open(entry, $0.0, $0.1) } == true
        })
    }

    /// The same for the only assistant.
    func gear(name: String, character: AssistantCharacter) -> (() -> Void)? {
        guard visible, onlyOld != nil else { return nil }
        return { [weak self] in
            self?.press(while: { $0.visible && $0.onlyOld != nil && $0.inFront }, open: {
                $0.settings(name: name, character: character)?()
                return $0.deletion != nil
            })
        }
    }

    /// The same for the AI in each tile.
    func pickers(for input: AssistantGridInput, lang: Lang) -> [Int: () -> Void] {
        let grid = input.snapshot
        guard let revision = waits(for: grid), let s = onlyOld, let time = s.ownerObservedAt else { return [:] }
        let shown = grid.rows.indices.filter {
            $0 == 0 || AssistantCreationHost.PickerRow(s, index: $0, revision: revision, now: time) != nil
        }
        return Dictionary(uniqueKeysWithValues: shown.map { index -> (Int, () -> Void) in
            let ready = provider(for: input, lang: lang, index: index)
            return (index, { [weak self] in
                ready?()
                guard let self, ready == nil || self.tooOld else { return }
                self.press(on: grid.rows[index].id) { entry, input, index in
                    entry.provider(for: input, lang: lang, index: index)?()
                    return entry.picker != nil
                }
            })
        })
    }

    /// The same for "New assistant". `open` says whether it could start.
    func create(_ open: @escaping @MainActor () -> Bool) {
        press(while: { $0.onlyOld != nil }, open: { _ in open() })
    }

    /// A page can't open now, and it is only because of the age of the status. A button that was used once is not.
    var tooOld: Bool { onlyOld.map { !BreeObservation.isFresh(observedAt: $0.ownerObservedAt, now: now()) } == true }

    /// One press, and one page at the most. What was pressed last counts.
    private func press(while waits: @escaping @MainActor (AssistantLocalEntry) -> Bool,
                       open: @escaping @MainActor (AssistantLocalEntry) -> Bool) {
        pressing?.cancel()
        pressing = nil
        guard waits(self), !open(self) else { return }
        pressing = Task { @MainActor [weak self] in
            for _ in 0..<100 {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, waits(self), !open(self) else { return }
            }
        }
    }

    /// The last status, while nothing but its age is in the way of a page, and not for long.
    var onlyOld: Snapshot? {
        guard !notifying, offer == nil || offer?.state == .offered, let s = model?.localCreationSnapshot,
              let time = s.ownerObservedAt, BreeObservation.isShown(observedAt: time, now: now()),
              s.owner?.registry != true || s.owner?.runner?.hasExtras != nil,
              AssistantCreationHost.Primary(s, now: time) != nil else { return nil }
        return s
    }

    private func waits(for grid: AssistantGridSnapshot) -> Int? {
        guard visible, onlyOld != nil else { return nil }
        return model?.deletionRevision(for: grid)
    }

    /// Right after a save the list has another number than the status for a moment. The page opens when they fit again.
    private var waitsForList: Bool { visible && onlyOld != nil && model?.isListUneven == true }

    private var inFront: Bool {
        model?.live == false || (NSApp.isActive && observer?.window?.isKeyWindow == true)
    }

    /// The same page for the only assistant. Its window has no list to compare.
    func settings(name: String, character: AssistantCharacter) -> (() -> Void)? {
        guard visible, action() != nil, let key = offer else { return nil }
        let row = AssistantGridSnapshot.Row(id: .init(installationID: key.id, profileID: "default", generation: ""),
                                            name: name, character: character, provider: "", state: .unavailable,
                                            canChooseProvider: false, canOpenSettings: false, canRetry: false)
        let open = settings(key, rows: [row], list: nil)
        return { open(0) }
    }

    private func settings(_ key: Offer, rows: [AssistantGridSnapshot.Row],
                          list: (grid: AssistantGridSnapshot, revision: Int)?) -> (Int) -> Void {
        let model = model
        let listed: @MainActor () -> Bool = { [weak model] in
            guard let list else { return true }
            return model?.deletionRevision(for: list.grid) == list.revision
        }
        return { [weak self, weak key, weak model] index in
            guard let self, let key, let model, !self.notifying, key.state == .offered,
                  self.current(key) != nil, listed(),
                  !model.live || (NSApp.isActive && self.observer?.window?.isKeyWindow == true) else { return }
            let parent = self.observer?.window
            let sheet = AssistantLocalDeletion(rows: rows, index: index, revision: list?.revision,
                                               primary: key.primary, now: self.now, live: model.live,
                                               current: { [weak self, weak key, weak parent] in
                guard let self, let key, self.observer?.window === parent, let sheet = self.deletion,
                      let s = self.current(key), key.deletionOrigin.matches(s),
                      let pass = s.pass, pass >= key.pass, let time = s.ownerObservedAt, time >= key.observedAt,
                      sheet.phase != .submitting || (pass == key.pass ? time == key.observedAt : time > key.observedAt),
                      // The list may be read again while the page is open. Only a deletion on its way
                      // goes by it. An edit's own change arrives here before the answer.
                      sheet.phase != .submitting || sheet.saving || sheet.isUnchanged(in: s) else { return nil }
                key.pass = pass
                key.observedAt = time
                return time
            }, receiptObservation: { [weak self, weak key, weak model, weak parent] sheet in
                guard let self, let key, let model, self.offer === key, key.state == .started,
                      self.deletion === sheet, self.visible, self.observer?.window === parent,
                      self.panel == nil, self.picker == nil, let s = model.latestCreationSnapshot,
                      let time = sheet.observeRemoval(s, origin: key.deletionOrigin,
                                                      after: key.pass, observedAt: key.observedAt),
                      let pass = s.pass else { return nil }
                key.pass = pass
                key.observedAt = time
                return time
            }, dismiss: { [weak self, weak key] in
                if let self, let key, self.offer === key { self.retire(ended: self.deletion?.ended == true) }
            }, refresh: { [weak self, weak key, weak model, primary = key.primary, now = self.now] in
                // A revoked publication cannot be refreshed. Keep the one
                // ordinary starter snapshot read, scoped to this observation.
                if let self, let key, self.offer === key, self.deletion?.transitioned == true {
                    guard self.showingReceipt(key) else { return }
                    model?.refreshAfterCreation { [weak self, weak key] in
                        guard let key else { return false }
                        return self?.showingReceipt(key) == true
                    }
                    return
                }
                guard let model, let s = model.localCreationSnapshot, primary.matches(s, now: now()) else { return }
                if list != nil, let shown = model.assistantGridInput?.snapshot {
                    return model.refreshAfterDeletion(of: shown, primary: primary, now: now)
                }
                model.refreshAfterCreation { [weak model] in
                    guard let s = model?.localCreationSnapshot else { return false }
                    return primary.matches(s, now: now())
                }
            })
            #if DEBUG
            if !model.live {
                guard let reply = self.testingReply else { return }
                sheet.useTestHost(reply, authenticate: self.testingAuthentication)
            }
            #endif
            key.state = .started
            sheet.note = { [weak model] in model?.note($0) }
            self.deletion = sheet
            sheet.parent = parent
            sheet.earlier = self.edits[sheet.row.id.profileID]
            sheet.open()
            self.changed()
        }
    }

    func provider(for input: AssistantGridInput, lang: Lang) -> (() -> Void)? {
        provider(for: input, lang: lang, index: 0)
    }

    func provider(for input: AssistantGridInput, lang: Lang, index: Int) -> (() -> Void)? {
        let grid = input.snapshot
        guard grid.rows.indices.contains(index), visible, let model,
              let revision = model.deletionRevision(for: grid, now: now()),
              action() != nil, let key = offer, let s = current(key) else { return nil }
        let worker = AssistantCreationHost.PickerRow(s, index: index, revision: revision, now: now())
        guard index == 0 || worker != nil else { return nil }
        if providerOffers[index]?.grid.publication !== grid.publication ||
            providerOffers[index]?.revision != revision || providerOffers[index]?.worker != worker {
            providerOffers[index] = ProviderOffer(grid, revision: revision, worker: worker)
        }
        return { [weak self, weak key, weak model, weak ticket = providerOffers[index]] in
            guard let self, let key, let model, let ticket, self.providerOffers[index] === ticket,
                  !self.notifying, key.state == .offered, let sample = self.current(key),
                  worker?.matches(sample, now: self.now()) != false,
                  model.deletionRevision(for: grid, now: self.now()) == revision,
                  !model.live || (NSApp.isActive && self.observer?.window?.isKeyWindow == true) else { return }
            let parent = self.observer?.window
            let owner = AssistantLocalPicker(now: self.now, live: model.live, lang: lang, parent: parent,
                                            current: { [weak self, weak key, weak parent] in
                // The list may be read again while the page is open. Briglia itself checks a choice against its own.
                guard let self, let key, self.observer?.window === parent, let s = self.current(key),
                      key.state == .started, key.deletionOrigin.matches(s), let time = s.ownerObservedAt,
                      worker?.stands(in: s) != false else { return nil }
                return time
            }, dismiss: { [weak self, weak key, weak model] in
                if let self, let key, self.offer === key { self.retire(ended: self.picker?.ended == true) }
                if let shown = model?.assistantGridInput?.snapshot { model?.refreshAfterPicker(of: shown) }
            }, changed: { [weak self, weak key] in
                if let key, self?.offer === key { self?.changed() }
            }, unavailable: { [weak model] refusal in
                let l = L(lang)
                model?.question = Question(title: l("The AI settings can't be read right now.",
                                                    "Al momento non è possibile leggere le impostazioni dell'AI."),
                                           text: refusal?.text(l) ?? l("Try again in a moment.", "Riprova tra poco."),
                                           confirm: "", cancel: l("Close", "Chiudi"), action: .none)
            })
            #if DEBUG
            if !model.live {
                guard let reply = self.testingReply else { return }
                owner.useTestHost(reply)
            }
            #endif
            key.state = .started
            self.picker = owner
            owner.row = grid.rows[index]
            if let worker {
                owner.open(primary: key.primary, installationID: key.id, shown: grid, revision: revision, worker: worker)
            } else {
                owner.open(primary: key.primary, installationID: key.id, shown: grid, revision: revision)
            }
            self.changed()
        }
    }

    func revalidatePicker() {
        providerOffers = providerOffers.filter { _, ticket in
            guard let model, model.deletionRevision(for: ticket.grid, now: now()) == ticket.revision,
                  let s = model.localCreationSnapshot else { return false }
            return ticket.worker?.matches(s, now: now()) != false
        }
        picker?.revalidate()
    }

    // Bound a menu opening that never appears.
    private func watch(_ key: Offer) {
        let delay = max(0, key.observedAt + BreeObservation.maxAge - now()) + 0.01
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak key] in
            guard let self, let key, self.offer === key, key.state == .opening else { return }
            self.retire()
        }
    }

    // Keep only the terminal message on the last accepted sample. This
    // neither advances the offer nor renews the revoked worker deadline.
    private func showingReceipt(_ key: Offer) -> Bool {
        guard offer === key, let deletion, deletion.transitioned, visible,
              let s = model?.latestCreationSnapshot, key.deletionOrigin.matches(s),
              s.pass == key.pass, s.ownerObservedAt == key.observedAt else { return false }
        return deletion.showsReceipt(for: s)
    }

    func revalidate() {
        guard let key = offer else { return }
        // Validate the in-flight sheet before the ordinary offer. The grid
        // still revokes independently, including on the very same pass.
        if let deletion, deletion.phase == .submitting {
            deletion.revalidate()
            revalidatePicker()
            guard offer === key, deletion.phase != .submitting else { return }
        }
        // A finished result stays until the person closes it, whatever the status says by then. Its page sends nothing more.
        // Only a question, something else that was opened, and an update need the window.
        if panel?.phase == .applied || deletion?.phase == .applied, let model, !model.windowIsNeeded, !model.isUpdating {
            return revalidatePicker()
        }
        if showingReceipt(key) { return }
        guard let s = current(key, requireWindow: key.state == .started), let pass = s.pass,
              let time = s.ownerObservedAt else { return retire(ended: true) }
        if let deletion {
            guard pass >= key.pass, time >= key.observedAt else { return retire(ended: true) }
            if !deletion.phase.finished, model?.isGone(deletion.row.id) == true { return retire(ended: true) }
        }
        key.pass = pass
        key.observedAt = time
        if key.solo, let runner = model?.snapshot?.owner?.runner, runner.mainGeneration != nil {
            key.registration = runner.hasExtras == true ? .complete : .provisional
        }
        // A look at the runner that was already under way can still come back without its proof.
        if key.submitted, s.owner?.runner?.hasExtras == true, s.extras?.state == .running, s.extras?.ownedSupervisor == true {
            key.settled = true
        }
        panel?.revalidate()
        deletion?.revalidate()
        revalidatePicker()
    }

    func windowChanged() {
        revalidate()
        guard let key = offer, key.state == .opening, visible else { return }
        key.state = .started
        preparation = Task { @MainActor [weak self, weak key, creation] in
            guard let key, !Task.isCancelled, let snapshot = self?.current(key) else {
                if let key, self?.offer === key { self?.retire() }
                return
            }
            let follow: AssistantCreationPanel.FollowUp = { [weak self, weak key] session, _ in
                guard let self, let key, self.lifetime?.session === session, !key.followed,
                      self.current(key) != nil else { return }
                if case .refused? = self.panel?.phase { return }
                key.followed = true
                self.model?.refreshAfterCreation { [weak self, weak key] in
                    guard let key else { return false }
                    return self?.current(key) != nil
                }
            }
            var refusal: AssistantCreationHost.DeletionFailure?
            var prepared = await creation.prepare(snapshot: snapshot, installationID: key.id, current: { [weak self, weak key] in
                guard let key, let fresh = self?.current(key) else { return nil }
                return (fresh, key.id)
            }, refused: { refusal = $0 })
            guard let self, self.offer === key, !Task.isCancelled, self.current(key) != nil else {
                prepared?.lifetime.retire()
                if self?.offer === key { self?.retire() }
                return
            }
            self.preparation = nil
            // The panel publishes .submitting before the transport checks
            // admission. Only the dispatch of this offer's Create counts.
            prepared?.didSubmit = { [weak key] in key?.submitted = true }
            let result = prepared.flatMap { local in
                AssistantCreationPanel(local: local, presentPicker: { [weak self] request, reply in
                    self?.lookup(request, using: local, reply: reply)
                }, onRefresh: follow, onReconcile: follow)
            }
            guard let result, let lifetime = result.attachToGrid(onDismiss: { [weak self] closed in
                if let new = closed.created { self?.model?.chat.show(new.profile, new.generation) }
                if self?.panel === closed { self?.retire() }
            }) else {
                var reason: String?
                if let refusal, let l = self.model?.l, [.busy, .full, .phoneReset, .updateHost].contains(refusal) {
                    reason = AssistantCreationSheet.reason(.init(refusal), l)
                }
                return self.cannotCreate(reason)
            }
            self.lifetime = lifetime
            self.panel = result
            if let typed = self.newAssistant { result.draft.restore(typed) }
            self.revalidate()
            self.changed()
        }
    }

    private func lookup(_ request: AssistantCreationDraft.PickerRequest, using prepared: AssistantLocalCreation.Prepared,
                        reply: @escaping AssistantCreationDraft.ReturnChoice) {
        // An identical reopening can have the same query. Only its own presenter
        // can start the read, clear the task or deliver a choice to that draft.
        guard lifetime === prepared.lifetime, panel?.draft.request === request, pickerTask == nil else { return }
        pickerTask = Task { @MainActor [weak self] in
            let result = await prepared.hosts(for: request)
            guard let self, self.lifetime === prepared.lifetime else { return }
            self.pickerTask = nil
            self.revalidate()
            guard self.lifetime === prepared.lifetime, !prepared.lifetime.isRetired,
                  self.panel?.draft.request === request else { return }
            reply(request, result)
        }
    }

    /// The open page, unless it already shows a result. A new assistant's page explains only an update.
    private var unfinishedPage: (row: AssistantGridSnapshot.Row?, unchanged: Bool)? {
        if let deletion { return deletion.ended || !deletion.phase.finished ? (deletion.row, true) : nil }
        if let picker { return (picker.row, picker.untouched) }
        return panel?.phase == .editing && model?.isUpdating == true ? (nil, true) : nil
    }

    /// `ended`: not closed by the person, so the window says why.
    func retire(ended: Bool = false) {
        guard let key = offer else { return }
        let page = ended && visible ? unfinishedPage : nil
        // A form that the person closed has said so itself.
        var unproven = picker?.unproven ?? false
        if key.submitted, let phase = panel?.phase, phase == .submitting || phase == .unconfirmed { unproven = true }
        if let phase = deletion?.phase, phase == .submitting || phase == .unconfirmed { unproven = true }
        if let panel { newAssistant = panel.typed }
        if let deletion { edits[deletion.row.id.profileID] = deletion.typed }
        offer = nil
        providerOffers.removeAll()
        if let picker {
            // Session dismissal can notify synchronously. Keep the reservation
            // closed to new offers until the old session is fully detached.
            let previous = notifying
            notifying = true
            self.picker = nil
            picker.invalidate()
            notifying = previous
        }
        preparation?.cancel()
        preparation = nil
        pickerTask?.cancel()
        pickerTask = nil
        lifetime?.retire()
        lifetime = nil
        let old = panel
        panel = nil
        let settings = deletion
        deletion = nil
        settings?.invalidate()
        old?.invalidate()
        if key.state != .offered { changed() }
        if unproven { model?.askAboutUnprovenChange() }
        else if let page { model?.sayPageClosed(of: page.row, unchanged: page.unchanged) }
    }

    private func changed() {
        guard !notifying else { return }
        notifying = true
        model?.objectWillChange.send()
        notifying = false
    }
}

// SwiftUI can keep the root mounted while the window is hidden or minimized.
struct LocalCreationWindow: NSViewRepresentable {
    let entry: AssistantLocalEntry

    func makeNSView(context: Context) -> Observer {
        let view = Observer(frame: .zero)
        view.entry = entry
        return view
    }

    func updateNSView(_ view: Observer, context: Context) {}

    final class Observer: NSView {
        weak var entry: AssistantLocalEntry?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let entry else { return }
            guard let window else {
                if entry.observer === self {
                    entry.observer = nil
                    entry.retire()
                }
                return
            }
            if let old = entry.observer, old !== self { entry.retire() }
            entry.observer = self
            center.addObserver(self, selector: #selector(changed(_:)), name: NSApplication.didHideNotification, object: nil)
            center.addObserver(self, selector: #selector(changed(_:)), name: NSApplication.willResignActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(changed(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
            for name in [NSWindow.didChangeOcclusionStateNotification,
                         NSWindow.didDeminiaturizeNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.willCloseNotification] {
                center.addObserver(self, selector: #selector(changed(_:)), name: name, object: window)
            }
            entry.windowChanged()
        }

        @objc private func changed(_ note: Notification) {
            guard let entry, entry.observer === self else { return }
            if note.name == NSApplication.willResignActiveNotification {
                entry.deletion?.lostFocus()
                return
            }
            if note.name == NSWindow.didBecomeKeyNotification, let other = note.object as? NSWindow, other !== window {
                if other.sheetParent !== window {
                    entry.deletion?.lostFocus()
                }
                return
            }
            if note.name == NSWindow.willCloseNotification || note.name == NSWindow.didMiniaturizeNotification ||
                note.name == NSApplication.didHideNotification {
                entry.retire()
            } else {
                entry.windowChanged()
            }
        }
    }
}
