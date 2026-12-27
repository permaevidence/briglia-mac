import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The text system owns marked text until the input method commits it.
/// External draft changes must not replace an in-progress conversion.
final class ChatTextView: NSTextView {
    var report: ((ChatEvent.Input) -> Void)?
    var submit: ((String) -> Void)?
    var composing: ((Bool) -> Void)?
    var focusRequest = 0
    private var marking = false
    private var lastText = ""

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focus()
    }

    func focus() {
        guard let window else { return }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, self.isEditable else { return }
            window.makeFirstResponder(self)
        }
    }

    func display(_ draft: String) {
        guard !hasMarkedText(), !marking else { return }
        lastText = draft
        guard !string.utf8.elementsEqual(draft.utf8) else { return }
        string = draft
        setSelectedRange(NSRange(location: (draft as NSString).length, length: 0))
        scrollRangeToVisible(selectedRange())
    }

    override func didChangeText() {
        super.didChangeText()
        publish()
    }

    private func publish() {
        guard !marking, !hasMarkedText() else { return }
        composing?(false)
        if !lastText.utf8.elementsEqual(string.utf8) {
            lastText = string
            report?(.edit(string))
        }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        marking = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        marking = false
        if hasMarkedText() { composing?(true) } else { publish() }
    }

    override func unmarkText() {
        super.unmarkText()
        publish()
    }

    override func keyDown(with event: NSEvent) {
        guard isEditable else { return }
        guard event.keyCode == 36 || event.keyCode == 76 else { super.keyDown(with: event); return }
        if hasMarkedText() || marking {
            super.keyDown(with: event)
        } else if event.modifierFlags.contains(.shift) {
            insertNewlineIgnoringFieldEditor(nil)
        } else if !event.isARepeat {
            submit?(string)
        }
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.fileURL, .png, .tiff] + super.readablePasteboardTypes
    }

    override func paste(_ sender: Any?) {
        if !attachments(from: .general) { super.paste(sender) }
    }

    override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        attachments(from: board) || super.readSelection(from: board, type: type)
    }

    private func attachments(from board: NSPasteboard) -> Bool {
        guard isEditable, let report else { return false }
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            report(.attach(urls))
            return true
        }
        if let bytes = board.data(forType: .png) ?? board.data(forType: .tiff) {
            report(.picture(bytes))
            return true
        }
        return false
    }
}

private final class EditorScroll: NSScrollView {
    override func layout() {
        super.layout()
        guard let text = documentView as? ChatTextView else { return }
        let size = contentSize
        if text.minSize.height != size.height {
            text.minSize = NSSize(width: 0, height: size.height)
        }
        if text.frame.width != size.width || text.frame.height < size.height {
            text.setFrameSize(NSSize(width: size.width, height: max(text.frame.height, size.height)))
        }
    }
}

struct ChatEditor: NSViewRepresentable {
    let draft: String
    let label: String
    let scale: CGFloat
    let focus: Int
    let maxHeight: CGFloat
    let report: (ChatEvent.Input) -> Void
    let submit: (String) -> Void
    @Binding var composing: Bool

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = EditorScroll()
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let text = ChatTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        text.isRichText = false
        text.importsGraphics = false
        text.drawsBackground = false
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textColor = NSColor(Theme.ink)
        text.insertionPointColor = NSColor(Theme.chestnut)
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.focusRequest = focus
        scroll.documentView = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? ChatTextView else { return }
        let enabled = context.environment.isEnabled
        let regain = enabled && !text.isEditable
        if text.isEditable != enabled { text.isEditable = enabled }
        text.setAccessibilityLabel(label)
        text.report = report
        text.submit = submit
        text.composing = { if composing != $0 { composing = $0 } }
        if text.font?.pointSize != 13.5 * scale { text.font = NSFont.systemFont(ofSize: 13.5 * scale) }
        text.display(draft)
        if regain || text.focusRequest != focus {
            text.focusRequest = focus
            text.focus()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let font = NSFont.systemFont(ofSize: 13.5 * scale)
        let line = ceil(NSLayoutManager().defaultLineHeight(for: font))
        let limit = min(8 * line, maxHeight)
        // Count the insertion line after a trailing Return too.
        let measured = ((draft + "\u{200B}") as NSString).boundingRect(
            with: NSSize(width: width, height: limit), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font])
        return CGSize(width: width, height: min(limit, max(line, ceil(measured.height))) + 2)
    }
}

/// A file can be dropped on the header, history or composer. Capture the
/// destination when the drag enters, before asking providers for their URLs.
struct ChatDrop: ViewModifier {
    let id: ChatScreen.ID
    let enabled: Bool
    let send: (ChatEvent) -> Void
    @State private var destination: ChatScreen.ID?

    func body(content: Content) -> some View {
        content
            .onDrop(of: [UTType.fileURL], delegate: Files(id: id, enabled: enabled, destination: $destination, send: send))
            .overlay {
                if destination == id && enabled {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.chestnut, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
    }

    private struct Files: DropDelegate {
        let id: ChatScreen.ID
        let enabled: Bool
        @Binding var destination: ChatScreen.ID?
        let send: (ChatEvent) -> Void

        func validateDrop(info: DropInfo) -> Bool { enabled && info.hasItemsConforming(to: [UTType.fileURL]) }
        func dropEntered(info: DropInfo) { destination = id }
        func dropExited(info: DropInfo) { destination = nil }
        func performDrop(info: DropInfo) -> Bool {
            let target = destination ?? id
            destination = nil
            guard enabled else { return false }
            return ChatDrop.accept(info.itemProviders(for: [UTType.fileURL]), target: target, send: send)
        }
    }

    @MainActor static func accept(_ providers: [NSItemProvider], target: ChatScreen.ID,
                                  send: @escaping (ChatEvent) -> Void) -> Bool {
        guard !providers.isEmpty else { return false }
        // Start every read before performDrop returns. The providers may
        // finish in any order, but the cards follow the drag order.
        var remaining = providers.count
        var files = [URL?](repeating: nil, count: remaining)
        let received: @MainActor (Int, Data?) -> Void = { index, data in
            if let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL {
                files[index] = url
            }
            remaining -= 1
            if remaining == 0 {
                let urls = files.compactMap { $0 }
                if !urls.isEmpty { send(.input(target, .attach(urls))) }
                if urls.count < files.count { send(.input(target, .dropFailed)) }
            }
        }
        for (index, provider) in providers.enumerated() {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                DispatchQueue.main.async { received(index, data) }
            }
        }
        return true
    }
}
