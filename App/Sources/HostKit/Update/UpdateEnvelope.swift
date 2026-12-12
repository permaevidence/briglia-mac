import Foundation
import CryptoKit

/// An Ed25519 public key with the id the envelopes name it by.
public struct UpdateKey: Equatable, Hashable, Sendable {
    public let keyID: String
    /// The raw 32-byte public key.
    public let publicKey: Data

    public init?(keyID: String, publicKeyHex: String) {
        guard JSONValue.matches(keyID, "^[a-z0-9-]{1,80}$"), let raw = Data(hex: publicKeyHex), raw.count == 32 else { return nil }
        self.keyID = keyID
        self.publicKey = raw
    }

    init(keyID: String, publicKey: Data) { self.keyID = keyID; self.publicKey = publicKey }

    public var publicKeyHex: String { publicKey.hex }
}

/// The signed envelope every update document comes in (`ada-release-envelope-v1`, the CLI's release format, and the
/// update authority's: `authority/src/authority.js`, `authenticateEnvelope`). The signature covers
/// `format NUL channel NUL keyId NUL payload`, so a document signed for one channel never passes as another.
public enum UpdateEnvelope {
    public static let format = "ada-release-envelope-v1"
    /// The release-key-signed state the authority relays (design §8.2).
    public static let stateChannel = "briglia-update-authority-state"
    /// The authority's eligibility answers, signed with its answer key (§8.3).
    public static let answerChannel = "briglia-update-authority"
    /// The CLI's shared verifier's limits, which the authority keeps too.
    public static let maxEnvelopeBytes = 128 * 1024
    public static let maxPayloadBytes = 64 * 1024

    public enum Failure: String, Error, Sendable {
        case tooLarge = "envelope_too_large"
        case malformed = "malformed_envelope"
        case unsupportedFormat = "unsupported_format"
        case wrongChannel = "wrong_channel"
        case unknownKey = "unknown_key"
        case malformedSignature = "malformed_signature"
        case malformedPayload = "malformed_payload"
        case payloadTooLarge = "payload_too_large"
        case badSignature = "bad_signature"
    }

    public struct Authenticated: Equatable, Sendable {
        public let keyID: String
        /// The key's material, as the list it was found in has it.
        public let publicKey: Data
        /// The signed bytes, exactly.
        public let payload: Data
    }

    /// The envelope's payload, if it is signed for `channel` by one of `keys`.
    public static func authenticate(_ data: Data, channel: String, keys: [UpdateKey]) -> Result<Authenticated, Failure> {
        guard data.count <= maxEnvelopeBytes else { return .failure(.tooLarge) }
        guard let e = JSONValue.object(data),
              JSONValue.hasExactly(e, ["format", "channel", "keyId", "payload", "signature"]) else { return .failure(.malformed) }
        guard JSONValue.string(e["format"]) == format else { return .failure(.unsupportedFormat) }
        guard JSONValue.string(e["channel"]) == channel else { return .failure(.wrongChannel) }
        guard let keyID = JSONValue.string(e["keyId"]), let key = keys.first(where: { $0.keyID == keyID }) else { return .failure(.unknownKey) }
        guard let signatureText = JSONValue.string(e["signature"]), let signature = strictBase64(signatureText),
              signature.count == 64 else { return .failure(.malformedSignature) }
        guard let payloadText = JSONValue.string(e["payload"]), let payload = strictBase64(payloadText) else { return .failure(.malformedPayload) }
        guard payload.count <= maxPayloadBytes else { return .failure(.payloadTooLarge) }
        guard let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: key.publicKey),
              publicKey.isValidSignature(signature, for: domainInput(channel: channel, keyID: keyID, payload: payload))
        else { return .failure(.badSignature) }
        return .success(Authenticated(keyID: keyID, publicKey: key.publicKey, payload: payload))
    }

    public static func domainInput(channel: String, keyID: String, payload: Data) -> Data {
        var input = Data("\(format)\0\(channel)\0\(keyID)\0".utf8)
        input.append(payload)
        return input
    }

    /// Canonical base64 only: it decodes and encodes back to the identical text.
    public static func strictBase64(_ text: String) -> Data? {
        guard let data = Data(base64Encoded: text), data.base64EncodedString() == text else { return nil }
        return data
    }

    /// An envelope in the same form (tests and the lab channel sign with it).
    public static func sign(_ payload: Data, channel: String, keyID: String, with key: Curve25519.Signing.PrivateKey) throws -> Data {
        let signature = try key.signature(for: domainInput(channel: channel, keyID: keyID, payload: payload))
        let object: [String: String] = ["format": format, "channel": channel, "keyId": keyID,
                                        "payload": payload.base64EncodedString(), "signature": signature.base64EncodedString()]
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

extension Data {
    /// Lowercase hex only.
    init?(hex: String) {
        guard hex.utf8.count % 2 == 0, JSONValue.matches(hex, "^[0-9a-f]*$") else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.utf8.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index ..< next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }

    var sha256Hex: String { SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}
