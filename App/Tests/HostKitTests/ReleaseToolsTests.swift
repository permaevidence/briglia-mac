import Foundation
import XCTest
@testable import HostKit

final class ReleaseToolsTests: XCTestCase {
    private struct Fixture: Decodable {
        let testKey, keyID, manifest, manifestDigest, payload, previous, state, statePayload: String

        func authenticate(_ text: String, _ channel: String) throws -> Data {
            let key = try XCTUnwrap(UpdateKey(keyID: keyID, publicKeyHex: testKey))
            return try UpdateEnvelope.authenticate(Data(text.utf8), channel: channel, keys: [key]).get().payload
        }
    }

    private func fixture() throws -> Fixture {
        if let file = Bundle.module.url(forResource: "ReleaseTools", withExtension: "json", subdirectory: "Resources") {
            return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: file))
        }
        // A direct swift test in a clean checkout can use the same generator
        // without changing the source tree or the already-built resource bundle.
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0 ..< 4 { root.deleteLastPathComponent() }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.currentDirectoryURL = root
        process.arguments = ["node", "scripts/release/test/swift-fixtures.mjs", "--stdout"]
        process.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"]
        process.standardOutput = pipe
        try process.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return try JSONDecoder().decode(Fixture.self, from: bytes)
    }

    func testAManifestSignedByTheToolVerifiesInTheAppByteForByte() throws {
        let f = try fixture()
        let payload = try f.authenticate(f.manifest, "briglia-mac")
        XCTAssertEqual(payload, Data(f.payload.utf8))
        let manifest = try AppManifest.parse(payload, policy: .release).get()
        XCTAssertEqual(manifest.digest, f.manifestDigest)
        XCTAssertEqual(manifest.version, "1.2.3")
        XCTAssertEqual(manifest.sequence, 2)
        XCTAssertEqual(manifest.zip.url.lastPathComponent, "Briglia-1.2.3.zip")
        XCTAssertEqual(manifest.dmg.url.lastPathComponent, "Briglia-1.2.3.dmg")
        XCTAssertThrowsError(try f.authenticate(f.manifest, UpdateEnvelope.stateChannel))
    }

    func testAStateSignedByTheToolVerifiesInTheAppAndCarriesWithdrawalsForward() throws {
        let f = try fixture()
        let previous = try UpdateState.parse(f.authenticate(f.previous, UpdateEnvelope.stateChannel), product: "briglia-mac").get()
        let payload = try f.authenticate(f.state, UpdateEnvelope.stateChannel)
        XCTAssertEqual(payload, Data(f.statePayload.utf8))
        let state = try UpdateState.parse(payload, product: "briglia-mac").get()
        XCTAssertNil(previous.current)
        XCTAssertEqual(previous.withdrawn.count, 1)
        XCTAssertEqual(previous.withdrawn.first?.version, "1.2.2")
        XCTAssertEqual(previous.withdrawn.first?.sequence, 1)
        XCTAssertEqual(state.withdrawn, previous.withdrawn)
        XCTAssertEqual(state.current?.version, "1.2.3")
        XCTAssertEqual(state.current?.sequence, 2)
        XCTAssertEqual(state.current?.manifestSHA256, f.manifestDigest)
        XCTAssertEqual(state.promoted.last?.appCDHash, String(repeating: "b", count: 40))
        XCTAssertEqual(state.promoted.last?.starterCDHash, String(repeating: "c", count: 40))
        XCTAssertThrowsError(try UpdateState.parse(payload, product: "briglia-mac-staging").get())
    }

    func testOnlyStagingReadsPrereleaseMetadata() {
        var policy = UpdatePolicy.release
        XCTAssertEqual(policy.manifestLocation(for: "1.2.3"), policy.manifestURL)
        policy.product = "briglia-mac-staging"
        XCTAssertTrue(policy.manifestLocation(for: "1.2.3").path.hasSuffix("/download/meta-v1.2.3/macapp-manifest.sig.json"))
    }
}
