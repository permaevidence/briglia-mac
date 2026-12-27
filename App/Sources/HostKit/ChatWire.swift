import Foundation
import ImageIO

public struct ChatState: Equatable, Sendable {
    public enum Link: Sendable { case connected, unreachable, oldCLI }
    public enum History: Sendable { case idle, loading, failed }

    public struct Epochs: Decodable, Equatable, Sendable {
        public let first, last: Int
        private let unsettled: Bool?
        public var isUnsettled: Bool { unsettled == true }
    }

    public struct File: Equatable, Sendable {
        public let name: String
        public let url: URL?
        public let picture: Bool
        public let pixels: CGSize?

        init(_ name: String, directory: String?, picture: Bool = false) {
            self.name = name
            self.picture = picture
            guard let directory, directory.hasPrefix("/"), !name.isEmpty, name != ".",
                  !name.contains("/"), !name.contains(".."), !name.contains("\0") else {
                url = nil
                pixels = nil
                return
            }
            let file = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(name, isDirectory: false)
            url = file
            pixels = picture ? Self.dimensions(file) : nil
        }

        private static func dimensions(_ url: URL) -> CGSize? {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
                  let info = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
                  let width = info[kCGImagePropertyPixelWidth] as? Int, width > 0,
                  let height = info[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
            let rotated = (5...8).contains(info[kCGImagePropertyOrientation] as? Int ?? 1)
            return rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        }
    }

    public struct Message: Equatable, Sendable {
        public enum Role: String, Decodable, Sendable { case user, assistant }
        public let id: String
        public let role: Role
        public let text: String
        public let date: Date
        public let queued, voice: Bool
        public let files: [File]
    }

    public enum Row: Equatable, Sendable {
        case message(Message)
        case gap(id: String, start: Date, end: Date)
    }

    package struct Announcement: Equatable, Sendable {
        package let id: String
        package let text: String?
    }
    package var announcements: [Announcement] = []
    public let target: AssistantTarget
    public internal(set) var link: Link = .unreachable
    public internal(set) var epochs: Epochs?
    public internal(set) var privacy = false
    package internal(set) var commands: [String] = []
    public internal(set) var status = ""
    public internal(set) var activity: String?
    public internal(set) var turnActive = false
    public internal(set) var turnStarted: Date?
    // A matching base guarantees that only the tail could have grown.
    package internal(set) var rowBase = UUID()
    package let greeting = UUID()
    package internal(set) var greetingLastID: String?
    package internal(set) var lastGreeting: Int?
    // Survives coalescing a reset or privacy change with a disconnect.
    package internal(set) var concealed = false
    public internal(set) var rows: [Row] = []
    public internal(set) var next: String?
    public internal(set) var history: History = .idle
}

enum ChatWire {
    struct Target: Codable, Equatable {
        let profile, generation: String

        init(_ target: AssistantTarget) {
            profile = target.profileID
            generation = target.generation
        }
    }

    struct History: Encodable {
        let type = "history"
        let ref: String
        let target: Target
        let epoch: Int
        let cursor: String?
        let limit = 60
    }

    struct Transcribe: Encodable {
        let type = "transcribe"
        let ref, id: String
        let target: Target
        let epoch: Int
        let path: String
    }

    struct Transcript: Decodable {
        let ref, id, text: String
    }

    struct Submit: Encodable {
        let type = "submit"
        let ref, id: String
        let target: Target
        let epoch: Int
        let text: String
        let attachments: [String]?
        let confirmed_text: Bool?
        var voice: Bool?

        func line() throws -> Data {
            var bytes = try JSONEncoder().encode(self)
            bytes.append(10)
            guard bytes.count <= 1 << 20 else { throw ChatOutbox.Problem.tooLong }
            return bytes
        }
    }

    struct Message: Decodable {
        let type, id, text: String
        let role: ChatState.Message.Role
        let ts: Double
        let queued: Bool
        let voice: Bool?
        let `for`: String?
        // "generated" lists every file the assistant wrote while working. What it
        // sent to the user is in the other two.
        let images, documents: [String]?

        func row(imagesDir: String, documentsDir: String) -> ChatState.Message {
            var files = (images ?? []).map { ChatState.File($0, directory: imagesDir, picture: true) }
            files += (documents ?? []).map { ChatState.File($0, directory: documentsDir) }
            return .init(id: id, role: role, text: text, date: Date(timeIntervalSince1970: ts),
                         queued: queued, voice: voice ?? false, files: files)
        }

        var displayed: Bool {
            voice == true || images?.isEmpty == false || documents?.isEmpty == false || !text.allSatisfy(\.isWhitespace)
        }

        var valid: Bool { type == "message" && !id.isEmpty && ts.isFinite }
    }

    struct Hello: Decodable {
        let target: Target
        let epochs: ChatState.Epochs
        let commands: [String]?
        let history: [Message]
        let next: String?
        let history_withheld: Bool?
        let images_dir, documents_dir, status: String
        let turn_active, privacy: Bool
        let turn_started: Double?
    }

    struct Status: Decodable {
        let status: String
        let turn_active, privacy: Bool
        let turn_started: Double?
        let activity: String?
    }

    struct Page: Decodable {
        struct Gap: Decodable { let start, end: Double }
        let ref: String
        let messages: [Message]
        let next: String?
        let gap: Gap?
    }

    struct Refusal: Decodable {
        let ref, code, error: String
    }

    struct Answer: Decodable {
        let ref, id: String
        let outcome: String
        let state, notice, code: String?
        let retry: Bool?
        let charged: Bool?
        let file: Int?

        var result: ChatSubmission {
            switch outcome {
            case "accepted", "queued", "held", "already":
                return .stored(queued: outcome == "queued" || state == "queued", notice: notice)
            case "signin": return .signin
            case "refused" where code == "replaced": return .replaced
            case "refused" where code == "unsettled": return .unsettled
            case "refused" where retry == false: return .refused(code ?? "", file)
            case "refused": return .retry(uncertain: false, reason: code.flatMap(ChatDelay.init))
            default: return .retry(uncertain: true)
            }
        }
    }

    enum Event {
        case answer(Answer), transcript(Transcript)
        case oldCLI, hello(Hello), message(Message), status(Status), page(Page), refusal(Refusal), reset, unknown
    }

    enum Failure: Error { case malformed }

    static func decode(_ line: Data) throws -> Event {
        struct Header: Decodable { let type: String; let outcome: String? }
        struct Version: Decodable { let chat: Int? }
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self, from: line)
        switch header.type {
        case "hello":
            guard (try? decoder.decode(Version.self, from: line).chat) == 1 else { return .oldCLI }
            let hello = try decoder.decode(Hello.self, from: line)
            guard hello.epochs.first >= 0, hello.epochs.last >= hello.epochs.first,
                  hello.next?.isEmpty != true, hello.history.allSatisfy(\.valid),
                  hello.history_withheld != true || hello.privacy || hello.epochs.isUnsettled
            else { throw Failure.malformed }
            return .hello(hello)
        case "transcript": return .transcript(try decoder.decode(Transcript.self, from: line))
        case "message":
            let message = try decoder.decode(Message.self, from: line)
            guard message.valid else { throw Failure.malformed }
            return .message(message)
        case "status":
            return .status(try decoder.decode(Status.self, from: line))
        case "history_reset":
            return .reset
        case "history_page":
            let page = try decoder.decode(Page.self, from: line)
            guard !page.ref.isEmpty, page.next?.isEmpty != true, page.messages.allSatisfy(\.valid)
            else { throw Failure.malformed }
            return .page(page)
        case "ack", "nack":
            if let outcome = header.outcome {
                let stored = ["accepted", "queued", "held", "already"].contains(outcome)
                guard stored == (header.type == "ack") else { throw Failure.malformed }
                return .answer(try decoder.decode(Answer.self, from: line))
            }
            if header.type == "ack" { return .unknown }
            let refusal = try decoder.decode(Refusal.self, from: line)
            guard !refusal.ref.isEmpty, !refusal.code.isEmpty else { throw Failure.malformed }
            return .refusal(refusal)
        default:
            return .unknown
        }
    }
}

package enum Transcription: Sendable {
    case text(String), refused(String, charged: Bool), lost
}

/// Why the assistant could not take a message yet, where the user can do something with it.
package enum ChatDelay: String, Codable, Sendable { case history, disk }

package enum ChatSubmission: Equatable, Sendable {
    case stored(queued: Bool, notice: String?)
    case retry(uncertain: Bool, reason: ChatDelay? = nil)
    case refused(String, Int?)
    case replaced, unsettled, signin, unanswered
}
