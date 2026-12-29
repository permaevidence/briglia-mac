import Foundation
import HostKit
import ImageIO
import UniformTypeIdentifiers

extension ChatModel {
    func compose(_ event: ChatEvent.Input, _ id: ChatScreen.ID, _ chat: Conversation,
                 _ management: (ChatEvent) -> Void) {
        objectWillChange.send()
        switch event {
        case .discardHeld where chat.held:
            discardAll(chat, keepReadMark: true)
            return
        case .outgoing(let key, let action) where chat.page != nil || chat.field == .off:
            outgoing(key, action, chat)
            return
        case .attach(let urls):
            add(urls, nil, id, chat)
            return
        case .picture(let bytes):
            add([], bytes, id, chat)
            return
        case .dropFailed:
            chat.issue = { $0("Couldn’t read a dropped file.", "Non ho potuto leggere un file trascinato.") }
            return
        default: break
        }
        guard chat.field == .write, !chat.held else { return }
        if case .more(let left) = event { return more(left, chat) }
        var draft = chat.input ?? ChatOutbox.Draft(target: id.target, epoch: chat.preparingFiles.values.min() ?? id.epoch)
        switch event {
        case .edit(let text):
            edit(text, &draft)
            chat.input = draft
            chat.prompt = nil
            chat.issue = nil
            saveSoon(chat)
        case .remove(let file):
            draft.files.removeAll { $0.id == file }
            chat.input = draft
            chat.prompt = nil
            chat.issue = nil
            save(chat)
        case .switchDraft:
            guard chat.pad.drafts.count > 1 else { return }
            let first = chat.pad.drafts.removeFirst()
            chat.pad.drafts.append(first)
            chat.prompt = nil
            chat.issue = nil
            preparePreviews(chat)
            save(chat)
        case .send(let text, _):
            guard chat.preparingFiles.isEmpty, chat.prompt == nil,
                  !text.allSatisfy(\.isWhitespace) || !draft.files.isEmpty else { return }
            edit(text, &draft)
            chat.input = draft
            chat.issue = nil
            if !draft.confirmed && (draft.sensitive || CallbackPaste.looksLikeCallback(text)) {
                chat.prompt = .signin
                save(chat)
            } else if let token = commandToken(draft) {
                if !chat.commands.contains(token) && token != "/stop" {
                    chat.prompt = .unknown
                } else if text.split(whereSeparator: \.isWhitespace).count > 1 {
                    chat.prompt = .command
                } else if token == "/stop" {
                    chat.prompt = .stop
                } else {
                    command(draft, chat)
                }
            } else {
                enqueue(chat, draft)
            }
        case .providers where chat.prompt == .signin:
            chat.prompt = nil
            management(.input(id, .providers))
        case .asMessage:
            guard let prompt = chat.prompt, prompt != .stop else { return }
            if prompt == .signin { draft.confirmed = true }
            enqueue(chat, draft)
        case .run:
            guard let token = commandToken(draft), chat.prompt == .command || chat.prompt == .stop else { return }
            if token == "/stop" && chat.prompt != .stop { chat.prompt = .stop }
            else { command(draft, chat) }
        case .cancel:
            chat.prompt = nil
        default: break
        }
    }

    private func edit(_ text: String, _ draft: inout ChatOutbox.Draft) {
        if !draft.text.utf8.elementsEqual(text.utf8) {
            draft.confirmed = false
            draft.sensitive = CallbackPaste.looksLikeCallback(text)
        }
        draft.text = text
    }

    private func commandToken(_ draft: ChatOutbox.Draft) -> String? {
        guard draft.files.isEmpty, draft.text.hasPrefix("/"), !draft.text.contains(where: \.isNewline),
              let first = draft.text.split(whereSeparator: \.isWhitespace).first else { return nil }
        return first.split(separator: "@", maxSplits: 1).first?.lowercased()
    }

    private func command(_ draft: ChatOutbox.Draft, _ chat: Conversation) {
        chat.prompt = nil
        guard hasRoster, chat.connected, let endpoint = chat.endpoint else {
            chat.issue = { $0("Chat isn’t available right now.", "La chat non è disponibile al momento.") }
            return
        }
        chat.input = nil
        chat.notes = []
        chat.continuations = []
        save(chat)
        let token = commandToken(draft)
        let noteSession = chat.noteSession
        Task { [weak self, weak chat] in
            let result = await Task.detached(priority: .userInitiated) { endpoint.command(draft.text) }.value
            guard let self, let chat, let epochs = chat.epochs,
                  (epochs.first...epochs.last).contains(draft.epoch) else { return }
            self.objectWillChange.send()
            switch result {
            case .ended:
                guard chat.noteSession == noteSession else { return }
                chat.notes.append { $0("The connection ended before the answer arrived.",
                                       "La connessione si è interrotta prima dell’arrivo della risposta.") }
            case .lines(let lines):
                let answer = lines.joined(separator: "\n")
                guard !answer.isEmpty, chat.noteSession == noteSession else { return }
                if token == "/continue" || token == "/continua" {
                    if chat.page?.parts.contains(answer) != true {
                        chat.continuations.append(answer)
                    }
                } else {
                    chat.notes.append { _ in answer }
                }
            case .unknown, .tooLong:
                chat.pad.drafts.insert(draft, at: 0)
                if case .unknown = result { chat.prompt = .unknown }
                else { chat.issue = { ChatOutbox.Problem.tooLong.label($0) } }
                self.save(chat)
            }
        }
    }

    /// "Show more": the part arrives as a message, like an answer.
    private func more(_ left: Int, _ chat: Conversation) {
        guard hasRoster, chat.connected, chat.more == nil, chat.work == nil, let endpoint = chat.endpoint,
              let page = chat.page, let row = page.open.map({ page.rows[$0] }), row.left == left else { return }
        chat.more = (left, .busy)
        Task { [weak self, weak chat] in
            let result = await Task.detached(priority: .userInitiated) { endpoint.command("/continue \(left)") }.value
            guard let self, let chat, chat.more?.left == left else { return }
            self.objectWillChange.send()
            switch result {
            case .lines(let lines) where lines.first?.hasPrefix(CutAnswer.continued) == true:
                // The message can be here before the answer to the command.
                if chat.page?.open.flatMap({ chat.page?.rows[$0].left }) != left { chat.more = nil }
            case .lines(let lines) where lines.contains(where: { $0.hasPrefix("The rest of that answer") || $0.hasPrefix("Nothing to continue") }):
                chat.more = (left, .over)
            case .lines, .ended, .unknown, .tooLong:
                chat.more = nil
            }
        }
    }

    private func add(_ urls: [URL], _ picture: Data?, _ id: ChatScreen.ID, _ chat: Conversation) {
        guard chat.ready, let epochs = chat.epochs,
              epochs.isUnsettled || (epochs.first...epochs.last).contains(id.epoch) else { return }
        let epoch = chat.input?.epoch ?? id.epoch
        let box = outbox
        let name = L(language)("Picture", "Immagine") + "-" + String(UUID().uuidString.prefix(6)) + ".png"
        let reservation = UUID()
        chat.preparingFiles[reservation] = epoch
        chat.prompt = nil
        Task { [weak self, weak chat] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, let chat, chat.preparingFiles[reservation] != nil else { return }
            self.objectWillChange.send()
            chat.checking = reservation
        }
        Task { [weak self, weak chat] in
            let (files, problems) = await Task.detached(priority: .userInitiated) {
                var files: [ChatOutbox.Source] = []
                var problems: [(String, ChatOutbox.Problem)] = []
                for url in urls {
                    if let problem = ChatOutbox.problem(url) { problems.append((url.lastPathComponent, problem)) }
                    else { files.append(ChatOutbox.Source(url)) }
                }
                if let picture {
                    if let png = ChatPictures.png(picture) {
                        if png.count > 100 * 1024 * 1024 { problems.append((name, .large)) }
                        else { files.append(box.clipboard(png, name: name)) }
                    } else { problems.append((name, .unreadable)) }
                }
                return (files, problems)
            }.value
            guard let self, let chat else { return }
            self.objectWillChange.send()
            guard chat.preparingFiles.removeValue(forKey: reservation) != nil else { return }
            if !problems.isEmpty {
                chat.issue = { l in problems.map { $0.0 + " — " + $0.1.label(l) }.joined(separator: "\n") }
            }
            guard !files.isEmpty else { return }
            var draft = chat.input ?? ChatOutbox.Draft(target: id.target, epoch: epoch)
            draft.files.append(contentsOf: files)
            chat.input = draft
            self.save(chat)
            self.preparePreviews(chat)
        }
    }

    func preparePreviews(_ chat: Conversation) {
        guard let draft = chat.input else { return }
        for file in draft.files where file.thumbnail == nil {
            Task { [weak self, weak chat] in
                let bytes = await Task.detached(priority: .utility) { ChatPictures.preview(file) }.value
                guard let self, let chat, let bytes, var current = chat.input, current.id == draft.id,
                      let i = current.files.firstIndex(where: { $0.id == file.id }) else { return }
                self.objectWillChange.send()
                current.files[i].thumbnail = bytes
                chat.input = current
            }
        }
    }
}

extension ChatOutbox.Problem {
    func label(_ l: L) -> String {
        switch self {
        case .empty: return l("The file is empty.", "Il file è vuoto.")
        case .folder: return l("Choose files inside the folder.", "Scegli i file dentro la cartella.")
        case .unreadable: return l("Can’t read this file.", "Non posso leggere questo file.")
        case .large: return l("The file exceeds 100 MiB.", "Il file supera 100 MiB.")
        case .tooLong: return l("This message is too long to send.", "Questo messaggio è troppo lungo da inviare.")
        case .save: return l("Couldn’t save the message.", "Non ho potuto salvare il messaggio.")
        case .copy(let name): return l("Couldn’t copy \(name).", "Non ho potuto copiare \(name).")
        }
    }
}

enum ChatPictures {
    static func thumbnail(_ source: CGImageSource, limit: Int) -> CGImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceShouldCacheImmediately: true,
                                       kCGImageSourceThumbnailMaxPixelSize: limit]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func preview(_ file: ChatOutbox.Source) -> Data? {
        let source: CGImageSource?
        if let png = file.png { source = CGImageSourceCreateWithData(png as CFData, nil) }
        else { source = CGImageSourceCreateWithURL(file.url as CFURL, nil) }
        guard let source, let image = thumbnail(source, limit: 96) else { return nil }
        return encode(image)
    }

    static func png(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        // A screenshot on the clipboard is one already.
        if CGImageSourceGetType(source) as String? == UTType.png.identifier { return data }
        return encode(image)
    }

    private static func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
