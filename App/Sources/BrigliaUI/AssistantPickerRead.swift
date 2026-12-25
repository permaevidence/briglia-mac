import Foundation

/// One local picker read. The transport must independently verify the
/// captured binding against its local destination before serving the request.
public struct AssistantPickerRead: Sendable {
    public typealias Binding = AssistantPickerSnapshot.Binding
    public typealias Transport = @Sendable (_ request: Request, _ captured: Binding) async throws -> Data

    public enum Failure: Error, Equatable, Sendable {
        case invalidScope, unavailable, invalidReply, cancelled
    }

    public struct Request: Equatable, Sendable {
        public let profileArguments: [String]
        public let input: Data

        init?(_ binding: Binding) {
            guard binding.validIdentity else { return nil }
            let id = binding.target.profileID

            // These ASCII alphabets need no JSON escaping. Keep the public
            // fields in wire order and the local installation out of both channels.
            let row = binding.wireTarget
            let bytes = Data(#"{"v":2,"computer":"\#(binding.computerKey)","target":\#(row)}"#.utf8)
            guard bytes.count <= 1_024 else { return nil }
            profileArguments = id == "default" ? [] : ["--profile", id]
            input = bytes
        }
    }

    public let read: AssistantPickerSession.Read

    public init(transport: @escaping Transport) {
        read = { binding in
            guard !Task.isCancelled else { throw Failure.cancelled }
            guard let request = Request(binding) else { throw Failure.invalidScope }

            let data: Data
            do {
                try Task.checkCancellation()
                data = try await transport(request, binding)
            } catch is CancellationError {
                throw Failure.cancelled
            } catch {
                throw Task.isCancelled ? Failure.cancelled : Failure.unavailable
            }
            guard !Task.isCancelled else { throw Failure.cancelled }

            // Validate the wire reply against the requested scope only. The
            // session re-reads current authority and binding at delivery.
            guard AssistantPickerSnapshot(data, captured: binding, current: binding) != nil else {
                throw Failure.invalidReply
            }
            guard !Task.isCancelled else { throw Failure.cancelled }
            return data
        }
    }
}
