import HostKit
import SwiftUI

/// Capture the panel and its request when drawing the window. Closing
/// an earlier sheet must never dismiss a more recent request.
@MainActor
struct WindowSheets: ViewModifier {
    let model: AppModel?
    let lang: Lang
    let grid: AssistantGridInput?
    // Kept here so that a change of it alone draws the sheets again.
    private let session: UUID?
    private let creation: AssistantCreationPanel?
    private let deletion: AssistantLocalDeletion?
    let localPicker: AssistantLocalPicker?
    private let localRequest: AssistantPickerSession.Request?

    init(model: AppModel?, lang: Lang, grid: AssistantGridInput?) {
        self.model = model
        self.lang = lang
        self.grid = (grid?.snapshot.rows.count ?? 0) > 1 ? grid : nil
        self.session = model?.routeSession?.id
        self.creation = model?.localEntry?.panel
        self.deletion = model?.localEntry?.deletion
        self.localPicker = model?.localEntry?.picker
        self.localRequest = localPicker?.panel?.request
    }

    var localPickerPresented: Binding<Bool> {
        let entry = model?.localEntry
        return Binding(get: { [weak entry, weak localPicker, localRequest] in
            localRequest != nil && entry?.picker === localPicker && localPicker?.panel?.request === localRequest
        }, set: { [weak entry, weak localPicker, localRequest] presented in
            guard !presented, let localPicker, entry?.picker === localPicker,
                  localPicker.panel?.request === localRequest else { return }
            localPicker.close()
        })
    }

    var deletionPresented: Binding<Bool> {
        let entry = model?.localEntry
        return Binding(get: { [weak entry, weak deletion] in
            deletion != nil && entry?.deletion === deletion
        }, set: { [weak entry, weak deletion] presented in
            if !presented, let deletion, entry?.deletion === deletion { deletion.close() }
        })
    }

    /// What the list says about the assistant of this name.
    func listed(_ name: String) -> AssistantGridSnapshot.State? {
        grid?.snapshot.rows.first { $0.name == name }?.state.current(at: Driver.monotonicSeconds())
    }

    var creationPresented: Binding<Bool> {
        let entry = model?.localEntry
        let panel = creation
        return Binding(get: { [weak entry, weak panel] in
            panel != nil && entry?.panel === panel
        }, set: { [weak entry, weak panel] presented in
            if !presented, let panel, entry?.panel === panel { panel.close() }
        })
    }

    func body(content: Content) -> some View {
        content.background {
            if let entry = model?.localEntry { LocalCreationWindow(entry: entry).allowsHitTesting(false) }
        }
        .sheet(isPresented: Binding(get: { session != nil }, set: { presented in
            if !presented, let model, model.routeSession?.id == session { model.routeSession = nil }
        })) {
            if let model { RouteSheet(model: model) }
        }
        // A form that waits for the old page to be gone opens then.
        .sheet(isPresented: creationPresented, onDismiss: { model?.localEntry?.windowChanged() }) {
            if let creation {
                AssistantCreationSheet(panel: creation, lang: lang, state: listed(creation.draft.trimmed),
                                       again: { model?.localEntry?.again(creation) })
            }
        }
        .sheet(isPresented: deletionPresented) {
            if let deletion {
                AssistantLocalDeletionSheet(panel: deletion, lang: lang)
                    .id(ObjectIdentifier(deletion))
            }
        }
        .sheet(isPresented: localPickerPresented) {
            if let localPicker {
                AssistantLocalPicker.Sheet(owner: localPicker).id(ObjectIdentifier(localPicker))
            }
        }
    }
}
