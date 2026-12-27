import CryptoKit
import Darwin
import Foundation

/// A serial metadata queue shared by the assistants. Large copies run
/// separately so a draft can be saved while a previous send is copying.
package final class ChatOutbox: @unchecked Sendable {
    package enum Problem: Error, Equatable, Sendable {
        case folder, unreadable, empty, large, tooLong, save, copy(String)
    }

    package struct Source: Codable, Equatable, Sendable {
        package let id: String
        package let name: String
        package let url: URL
        package var thumbnail: Data?
        // The clipboard has no original file. Keep the bytes until the
        // private PNG has been written successfully, even on a full disk.
        package var png: Data?
        enum CodingKeys: CodingKey { case id, name, url }

        package init(_ url: URL, name: String? = nil, png: Data? = nil) {
            id = UUID().uuidString
            self.url = url
            self.name = name ?? url.lastPathComponent
            self.png = png
        }
    }

    package struct Draft: Codable, Equatable, Sendable {
        package let id: String
        package let target: AssistantTarget
        package let epoch: Int
        package var text = ""
        package var files: [Source] = []
        package var sensitive = false
        package var confirmed = false
        package var order = 0
        package var date = Date()
        package var returning: String?
        package var isEmpty: Bool { text.isEmpty && files.isEmpty }

        package init(target: AssistantTarget, epoch: Int) {
            id = UUID().uuidString
            self.target = target
            self.epoch = epoch
        }
    }

    package struct Pad: Codable, Equatable, Sendable {
        package let target: AssistantTarget
        package var drafts: [Draft] = []
        package var copying: [Draft] = []
        package var seen: String?
        package var readEpoch: Int?
        package init(_ target: AssistantTarget) { self.target = target }
    }

    package struct Entry: Codable, Equatable, Sendable {
        package let target: AssistantTarget
        package let epoch: Int
        package var order: Int
        package let id: String
        package var text: String
        package let files: [URL]
        package let confirmed_text: Bool
        package let date: Date
        package var recording: URL?
        package var duration: Int?
        package var charged: Bool?
        package var needsText: Bool { recording != nil && text.isEmpty }
        package var refusal: String?
        package var file: Int?
        package var failures = 0
        package var uncertain = false
        package var reason: ChatDelay?

        func request(_ ref: String) -> ChatWire.Submit {
            .init(ref: ref, id: id, target: .init(target), epoch: epoch, text: text,
                  attachments: files.isEmpty ? nil : files.map(\.path), confirmed_text: confirmed_text ? true : nil,
                  voice: recording == nil ? nil : true)
        }
    }

    package struct Storage: Sendable {
        package var pad: Pad
        package var entries: [Entry] = []
        package init(_ target: AssistantTarget) { pad = Pad(target) }
    }

    #if DEBUG
    package var beforeCopy: (@Sendable (Draft) throws -> Void)?
    #endif

    private let root: URL
    private let queue = DispatchQueue(label: "Briglia.ChatOutbox", qos: .userInitiated)
    private let fm = FileManager.default
    private var pads: [AssistantTarget: Pad] = [:]
    private var assets: URL { root.appendingPathComponent("assets", isDirectory: true) }

    package init(root: URL) {
        self.root = root
        queue.async {
            guard let children = try? self.fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
            for child in children where child.lastPathComponent.hasPrefix(".copy-") ||
                    child.lastPathComponent.hasPrefix(".remove-") || child.pathExtension == "tmp" {
                try? self.fm.removeItem(at: child)
            }
            // A paste or a returned attachment can be interrupted before
            // its pad is replaced. Keep assets if any pad is unreadable.
            guard let files = try? self.fm.contentsOfDirectory(at: self.assets, includingPropertiesForKeys: nil) else { return }
            var referenced = Set<String>()
            for child in children where child.pathExtension == "json" {
                guard let data = try? Data(contentsOf: child),
                      let pad = try? JSONDecoder().decode(Pad.self, from: data) else { return }
                for file in (pad.drafts + pad.copying).flatMap(\.files) { referenced.insert(file.url.lastPathComponent) }
            }
            // By name: the listing may spell the way to the folder differently.
            for file in files where !referenced.contains(file.lastPathComponent) { try? self.fm.removeItem(at: file) }
        }
    }

    private func padURL(_ target: AssistantTarget) -> URL {
        let key = [target.installationID, target.profileID, target.generation].joined(separator: "\0")
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(name + ".json", isDirectory: false)
    }

    private func directory(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    package func clipboard(_ png: Data, name: String) -> Source {
        Source(assets.appendingPathComponent(UUID().uuidString + ".png", isDirectory: false), name: name, png: png)
    }

    package static func problem(_ url: URL) -> Problem? {
        var info = stat()
        guard url.isFileURL, stat(url.path, &info) == 0 else { return .unreadable }
        if info.st_mode & S_IFMT == S_IFDIR { return .folder }
        guard info.st_mode & S_IFMT == S_IFREG, access(url.path, R_OK) == 0 else { return .unreadable }
        if info.st_size == 0 { return .empty }
        if info.st_size > 100 * 1024 * 1024 { return .large }
        return nil
    }

    private func prepare() throws {
        guard JSONFile.ensureFolder(root), chmod(root.path, 0o700) == 0 else { throw Problem.save }
    }

    /// Only a complete roster can retire a generation, including one
    /// that disappeared while the app was closed.
    package func retain(_ roster: Set<AssistantTarget>) {
        queue.async {
            guard !roster.isEmpty,
                  let children = try? self.fm.contentsOfDirectory(at: self.root, includingPropertiesForKeys: nil) else { return }
            for child in children {
                if child.pathExtension == "json",
                   let data = try? Data(contentsOf: child), let pad = try? JSONDecoder().decode(Pad.self, from: data),
                   !roster.contains(pad.target) {
                    self.pads[pad.target] = nil
                    for source in (pad.drafts + pad.copying).flatMap(\.files)
                        where source.url.deletingLastPathComponent() == self.assets {
                        try? self.fm.removeItem(at: source.url)
                    }
                    JSONFile.remove(child)
                } else if UUID(uuidString: child.lastPathComponent) != nil,
                          let data = try? Data(contentsOf: child.appendingPathComponent("entry.json")),
                          let entry = try? JSONDecoder().decode(Entry.self, from: data), !roster.contains(entry.target) {
                    try? self.remove(child.lastPathComponent)
                }
            }
        }
    }

    package func load(_ target: AssistantTarget, completion: @escaping @MainActor (Storage?) -> Void) {
        queue.async {
            do {
                try self.prepare()
                var saved = Storage(target)
                let url = self.padURL(target)
                if self.fm.fileExists(atPath: url.path) {
                    let data = try Data(contentsOf: url)
                    if let pad = try? JSONDecoder().decode(Pad.self, from: data), pad.target == target {
                        saved.pad = pad
                    } else {
                        // One damaged file must not close the chat for good.
                        let aside = url.appendingPathExtension("damaged")
                        try? self.fm.removeItem(at: aside)
                        try self.fm.moveItem(at: url, to: aside)
                    }
                }
                let children = try self.fm.contentsOfDirectory(at: self.root, includingPropertiesForKeys: nil)
                let returning = Set((saved.pad.drafts + saved.pad.copying).compactMap(\.returning))
                for child in children where UUID(uuidString: child.lastPathComponent) != nil {
                    guard let data = try? Data(contentsOf: child.appendingPathComponent("entry.json")),
                          let entry = try? JSONDecoder().decode(Entry.self, from: data),
                          entry.target == target, entry.id == child.lastPathComponent else { continue }
                    if returning.contains(entry.id) { try self.remove(entry.id) }
                    else { saved.entries.append(entry) }
                }
                saved.entries.sort { $0.order < $1.order }
                // A crash between publishing the directory and replacing the
                // pad leaves both. Only the complete directory wins.
                let complete = Set(saved.entries.map(\.id))
                self.pads[target] = saved.pad
                saved.pad.copying.removeAll { complete.contains($0.id) }
                if saved.pad != self.pads[target] { try self.write(saved.pad) }
                let result = saved
                DispatchQueue.main.async { completion(result) }
            } catch {
                DispatchQueue.main.async { completion(nil) }
            }
        }
    }

    private func write(_ pad: Pad) throws {
        let sources = (pad.drafts + pad.copying).flatMap(\.files)
        for file in sources {
            if let png = file.png, !fm.fileExists(atPath: file.url.path),
               !JSONFile.writeData(png, to: file.url) { throw Problem.save }
        }
        let url = padURL(pad.target)
        guard JSONFile.write(pad, to: url) else { throw Problem.save }
        let old = pads.updateValue(pad, forKey: pad.target)
        if let old {
            let kept = Set(sources.map(\.url))
            for file in (old.drafts + old.copying).flatMap(\.files)
                where file.url.deletingLastPathComponent() == assets && !kept.contains(file.url) {
                try? fm.removeItem(at: file.url)
            }
        }
    }

    package func save(_ pad: Pad, completion: @escaping @MainActor (Bool) -> Void) {
        queue.async {
            do {
                try self.prepare()
                try self.write(pad)
                DispatchQueue.main.async { completion(true) }
            } catch {
                DispatchQueue.main.async { completion(false) }
            }
        }
    }

    /// Waits for what was handed over, right before the app ends.
    package func flush() { queue.sync {} }

    private func entry(for draft: Draft) -> Entry {
        let destination = directory(draft.id)
        let paths = draft.files.enumerated().map { index, file in
            destination.appendingPathComponent(String(index), isDirectory: true)
                .appendingPathComponent(file.name, isDirectory: false)
        }
        return Entry(target: draft.target, epoch: draft.epoch, order: draft.order, id: draft.id,
                     text: draft.text, files: paths, confirmed_text: draft.confirmed, date: draft.date)
    }

    package func fits(_ draft: Draft) -> Bool {
        (try? entry(for: draft).request(UUID().uuidString).line()) != nil
    }

    package func store(_ draft: Draft, completion: @escaping @MainActor (Result<Entry, Problem>) -> Void) {
        let entry = self.entry(for: draft)
        let destination = directory(draft.id)
        let temp = directory(".copy-" + draft.id)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                _ = try entry.request(UUID().uuidString).line()
                guard JSONFile.ensureFolder(temp) else { throw Problem.save }
                #if DEBUG
                try self.beforeCopy?(draft)
                #endif
                for (i, file) in draft.files.enumerated() {
                    let folder = temp.appendingPathComponent(String(i), isDirectory: true)
                    let url = folder.appendingPathComponent(file.name, isDirectory: false)
                    // A clone never follows a link, and it stays locked when the original
                    // is locked in the Finder.
                    guard Self.problem(file.url) == nil, JSONFile.ensureFolder(folder),
                          copyfile(file.url.resolvingSymlinksInPath().path, url.path, nil,
                                   copyfile_flags_t(COPYFILE_DATA | COPYFILE_CLONE)) == 0,
                          lchflags(url.path, 0) == 0, chmod(url.path, 0o600) == 0, Self.problem(url) == nil,
                          JSONFile.syncFolder(folder) else { throw Problem.copy(file.name) }
                    let handle = try FileHandle(forWritingTo: url)
                    try handle.synchronize()
                    try handle.close()
                }
                guard JSONFile.write(entry, to: temp.appendingPathComponent("entry.json")) else { throw Problem.save }
                self.queue.async {
                    guard self.pads[draft.target]?.copying.contains(where: { $0.id == draft.id }) == true,
                          rename(temp.path, destination.path) == 0 else {
                        try? self.fm.removeItem(at: temp)
                        DispatchQueue.main.async { completion(.failure(.save)) }
                        return
                    }
                    JSONFile.syncFolder(self.root)
                    DispatchQueue.main.async { completion(.success(entry)) }
                }
            } catch {
                try? self.fm.removeItem(at: temp)
                let problem = error as? Problem ?? .save
                DispatchQueue.main.async { completion(.failure(problem)) }
            }
        }
    }

    /// Order zero belongs to the composer. Only Send gives a recording a place in line.
    package func beginRecording(target: AssistantTarget, epoch: Int) throws -> Entry {
        try queue.sync {
            try prepare()
            let id = UUID().uuidString
            let folder = directory(id)
            var entry = Entry(target: target, epoch: epoch, order: 0, id: id, text: "", files: [],
                              confirmed_text: false, date: Date())
            entry.recording = folder.appendingPathComponent("recording.m4a")
            guard JSONFile.ensureFolder(folder), JSONFile.write(entry, to: folder.appendingPathComponent("entry.json")) else {
                try? fm.removeItem(at: folder)
                throw Problem.save
            }
            JSONFile.syncFolder(root)
            return entry
        }
    }

    package func commitRecording(_ entry: Entry) -> Bool {
        queue.sync { JSONFile.write(entry, to: directory(entry.id).appendingPathComponent("entry.json")) }
    }

    package func transcript(_ entry: Entry, completion: @escaping @MainActor (String?) -> Void) {
        struct Saved: Decodable {
            let id, text: String
            let target: ChatWire.Target
            let epoch: Int
        }
        queue.async {
            let url = self.directory(entry.id).appendingPathComponent("recording.transcript.json")
            guard let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(Saved.self, from: data),
                  saved.id == entry.id, saved.target == ChatWire.Target(entry.target), saved.epoch == entry.epoch,
                  !saved.text.allSatisfy(\.isWhitespace) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            DispatchQueue.main.async { completion(saved.text) }
        }
    }

    package func revise(_ entry: Entry, completion: @escaping @MainActor (Bool) -> Void) {
        queue.async {
            let ok = JSONFile.write(entry, to: self.directory(entry.id).appendingPathComponent("entry.json"))
            DispatchQueue.main.async { completion(ok) }
        }
    }

    /// Keep a private link when returning a refused file to the editor.
    /// No second copy of a large attachment is needed on a full disk.
    package func recover(_ entry: Entry, skipping index: Int?, signin: Bool, completion: @escaping @MainActor (Draft?) -> Void) {
        queue.async {
            var draft = Draft(target: entry.target, epoch: entry.epoch)
            draft.text = entry.text
            draft.returning = entry.id
            draft.confirmed = entry.confirmed_text
            for (i, url) in entry.files.enumerated() where index != i {
                let asset = self.assets.appendingPathComponent(UUID().uuidString, isDirectory: false)
                if JSONFile.ensureFolder(self.assets), link(url.path, asset.path) == 0 {
                    draft.files.append(Source(asset, name: url.lastPathComponent))
                } else if !self.fm.fileExists(atPath: url.path) {
                    draft.files.append(Source(url))
                } else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
            }
            if signin {
                do { try self.remove(entry.id) }
                catch {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
            }
            let result = draft
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func remove(_ id: String) throws {
        let trash = directory(".remove-" + id)
        guard rename(directory(id).path, trash.path) == 0 else {
            if errno == ENOENT { return }
            throw Problem.save
        }
        JSONFile.syncFolder(root)
        try? fm.removeItem(at: trash)
    }

    package func discard(_ entry: Entry, completion: @escaping @MainActor (Bool) -> Void) {
        queue.async {
            do {
                if var pad = self.pads[entry.target], pad.copying.contains(where: { $0.id == entry.id }) {
                    pad.copying.removeAll { $0.id == entry.id }
                    try self.write(pad)
                }
                try self.remove(entry.id)
                DispatchQueue.main.async { completion(true) }
            } catch {
                DispatchQueue.main.async { completion(false) }
            }
        }
    }
}
