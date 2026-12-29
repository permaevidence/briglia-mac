import AppKit
import HostKit
import SwiftUI
import QuickLook

struct MessageView: View {
    let row: ChatRow
    let width: CGFloat
    let l: L
    var scale: CGFloat = 1
    var pictures: [Int: NSImage] = [:]
    var retry: (() -> Void)?
    var outgoing: ((String, ChatRow.Action) -> Void)?
    var missing: Set<Int> = []
    var more: ChatRow.More?
    var showMore: ((Int) -> Void)?

    private var user: Bool { row.sender == .user }
    private var contentWidth: CGFloat { user ? min(430, width * 0.84) : width }

    var body: some View {
        if let history = row.history {
            VStack(spacing: 4) {
                switch history {
                case .loading:
                    Text(l("Loading older messages…", "Carico i messaggi precedenti…"))
                case .failed:
                    Text(l("Older messages can’t be loaded.", "Non riesco a caricare i messaggi precedenti."))
                    Button(l("Try again", "Riprova")) { retry?() }.buttonStyle(.plain).foregroundStyle(Theme.chestnut)
                case .gap(let start, let end):
                    Text(l("Some older messages can’t be read.", "Alcuni messaggi precedenti non sono leggibili."))
                    let style = Date.FormatStyle(locale: Locale(identifier: l("en_US", "it_IT"))).day().month().year()
                    let first = start.formatted(style), last = end.formatted(style)
                    Text(verbatim: first == last ? first : first + " – " + last)
                }
            }
            .font(Theme.body(11 * scale, weight: .medium))
            .foregroundStyle(Theme.soft)
            .multilineTextAlignment(.center)
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
        } else {
            message
        }
    }

    /// Nobody has to press it: with the next answer it goes away. Its height
    /// never changes, so nothing moves when the assistant starts to work.
    private func moreButton(_ left: Int, _ state: ChatRow.More) -> some View {
        let ready = state == .ready
        let count = max(100, (left + 50) / 100 * 100).formatted(.number.locale(Locale(identifier: l("en_US", "it_IT"))))
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                Button { showMore?(left) } label: {
                    HStack(spacing: 6) {
                        Text(l("Show more", "Mostra altro"))
                        Image(systemName: "chevron.down").font(.system(size: 9 * scale, weight: .bold))
                    }
                    .font(Theme.body(12.5 * scale, weight: .semibold))
                    .foregroundStyle(ready ? Theme.chestnut : Theme.faint)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 6)
                    .background { Capsule().strokeBorder(ready ? Theme.chestnut.opacity(0.45) : Theme.line, lineWidth: 1) }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!ready)
                Text(state == .over ? l("The rest is no longer available.", "Il resto non è più disponibile.")
                                    : l("about \(count) more characters", "ancora circa \(count) caratteri"))
                    .font(Theme.body(11.5 * scale))
                    .foregroundStyle(state == .busy ? Theme.faint : Theme.soft)
            }
            Text(l("Skip it if you don't need it: long texts dilute memory.", "Se non ti serve, saltalo: i testi lunghi diluiscono la memoria."))
                .font(Theme.body(11.5 * scale))
                .foregroundStyle(Theme.soft)
                .opacity(ready ? 1 : 0)
                .accessibilityHidden(!ready)
        }
    }

    private var message: some View {
        VStack(alignment: user ? .trailing : .leading, spacing: 7) {
            if !row.text.isEmpty {
                if user {
                    Text(verbatim: row.text)
                        .font(Theme.body(14 * scale))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Theme.cream, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else {
                    Prose(text: row.cut ? row.text + "…" : row.text, l: l, scale: scale)
                }
            }
            if let left = row.left, let more { moreButton(left, more) }
            ForEach(Array(row.files.enumerated()), id: \.offset) { i, file in
                ChatFileView(file: file, l: l, width: contentWidth, scale: scale, missing: missing.contains(i), image: pictures[i])
            }
            if let delivery = row.delivery {
                VStack(alignment: .trailing, spacing: 5) {
                    Text(delivery.label(l)).foregroundStyle(Theme.soft).multilineTextAlignment(.trailing)
                    HStack(spacing: 14) {
                        ForEach(delivery.actions, id: \.self) { action in
                            Button(action.label(l)) { outgoing?(row.id, action) }
                                .buttonStyle(.plain).foregroundStyle(Theme.chestnut)
                        }
                    }
                }
                .font(Theme.body(12 * scale, weight: .medium))
            }
            HStack(spacing: 4) {
                if row.queued {
                    Text(l("Waiting", "In attesa"))
                }
                if row.voice {
                    Image(systemName: "mic").accessibilityLabel(Text(l("Voice message", "Messaggio vocale")))
                }
                Text(row.date, style: .time)
            }
            .font(Theme.body(11 * scale))
            .foregroundStyle(Theme.soft)
        }
        .foregroundStyle(Theme.ink)
        .frame(maxWidth: contentWidth, alignment: user ? .trailing : .leading)
        .frame(width: width, alignment: user ? .trailing : .leading)
        .fixedSize(horizontal: false, vertical: true)
        // Only the side and the bubble show who wrote it.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(user ? l("You", "Tu") : l("{name}", "{name}"))
        .contextMenu {
            if !row.text.isEmpty {
                Button(l("Copy", "Copia")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.text, forType: .string)
                }
            }
        }
        .environment(\.openURL, OpenURLAction { Prose.allows($0) ? .systemAction : .discarded })
        .transaction { $0.animation = nil; $0.disablesAnimations = true }
    }

}

private struct ChatFileView: View {
    let file: ChatRow.File
    let l: L
    let width: CGFloat
    let scale: CGFloat
    let missing: Bool
    let image: NSImage?
    @State private var disappeared = false
    @State private var preview: URL?

    var body: some View {
        Group {
            if let url = file.url, !missing, !disappeared {
                card
                    .contentShape(Rectangle())
                    .onTapGesture { open(url) }
                    .onDrag { NSItemProvider(object: url as NSURL) }
                    .contextMenu {
                        Button(l("Quick Look", "Visualizzazione rapida")) { open(url) }
                        Button(l("Show in Finder", "Mostra nel Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { open(url) }
                    .quickLookPreview($preview)
            } else {
                card
            }
        }
    }

    private func open(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) { preview = url }
        else { disappeared = true }
    }

    private var unavailable: String { l("File no longer available", "File non più disponibile") }

    @ViewBuilder private var card: some View {
        switch file.kind {
        case .document:
            Label {
                Text(verbatim: disappeared || missing || file.missing ? file.name + " — " + unavailable : file.name)
                    .lineLimit(1).truncationMode(.middle)
            } icon: { Image(systemName: disappeared || missing || file.missing ? "doc.badge.ellipsis" : "doc.text") }
                .font(Theme.body(13 * scale))
                .padding(10)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line) }
        case .picture(let pixels):
            picture(file.name, pixels: pixels, image: image)
        }
    }

    /// The decoded image may have a different size or orientation. It never
    /// participates in measuring the row, even when metadata was missing.
    private func picture(_ name: String, pixels: CGSize?, image: NSImage?) -> some View {
        let size = pixels ?? CGSize(width: 4, height: 3)
        let ratio = size.width > 0 && size.height > 0 ? size.width / size.height : 4.0 / 3.0
        let w = min(width, 300, 240 * ratio)
        return RoundedRectangle(cornerRadius: 12)
            .fill(Theme.sunken)
            .frame(width: w, height: w / ratio)
            .overlay {
                if disappeared || missing || file.missing {
                    Text(unavailable).font(Theme.body(12 * scale)).foregroundStyle(Theme.soft)
                } else if let image {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    Image(systemName: "photo").foregroundStyle(Theme.soft)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: disappeared || missing || file.missing ? unavailable : name))
    }
}

extension ChatRow.Delivery {
    func label(_ l: L) -> String {
        switch self {
        case .transcribing: return l("Transcribing…", "Trascrizione…")
        case .transcriptionFailed(let charged):
            let message = l("Couldn’t transcribe the recording.", "Non ho potuto trascrivere la registrazione.")
            return charged ? message + " " + l("This may be charged again.", "Potrebbe esserci un nuovo addebito.") : message
        case .sending: return l("Sending…", "Invio…")
        case .waiting: return l("Waiting for Briglia", "In attesa di Briglia")
        case .behind: return l("Waiting for the message above", "In attesa del messaggio sopra")
        case .retry(let uncertain, let reason):
            var parts = [l("Not sent yet", "Non ancora inviato")]
            switch reason {
            case .history: parts.append(l("{name} cannot read its conversation right now. Nothing was deleted.",
                                          "{name} non riesce a leggere la sua conversazione in questo momento. Non è stato eliminato nulla."))
            case .disk: parts.append(l("{name} could not save it. The disk may be full.",
                                       "{name} non ha potuto salvarlo. Il disco potrebbe essere pieno."))
            case nil: break
            }
            if uncertain { parts.append(l("{name} may already have it.", "{name} potrebbe averlo già ricevuto.")) }
            return parts.joined(separator: " · ")
        case .refused(let name):
            guard let name else { return l("Message refused", "Messaggio rifiutato") }
            return l("Can’t send \(name).", "Non posso inviare \(name).")
        }
    }
}

extension ChatRow.Action {
    func label(_ l: L) -> String {
        switch self {
        case .edit: return l("Edit", "Modifica")
        case .removeFile: return l("Remove file", "Rimuovi file")
        case .discard: return l("Discard", "Elimina")
        case .transcribe: return l("Try again", "Riprova")
        case .retry: return l("Try now", "Riprova ora")
        }
    }
}
