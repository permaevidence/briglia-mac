import XCTest
import HostKit

final class OwnerCapabilitiesTests: XCTestCase {
    private let host: [String: Any] = ["instance_id": "test-owner", "pid": 4242, "start_time": 100, "owner": ["kind": "host"]]

    func testHostStatusCapabilitiesDecodeAndAbsentOrMalformedAreNil() throws {
        var reply = host
        let capabilities = ["siwc_attempt_ids", "unpair_checked", "future"]
        reply["capabilities"] = capabilities
        let owner = try XCTUnwrap(OwnerStatus.decode(reply))
        XCTAssertEqual(owner.capabilities, capabilities)
        let encoded = try JSONEncoder().encode(owner)
        XCTAssertEqual(try JSONDecoder().decode(OwnerStatus.self, from: encoded), owner)
        reply["capabilities"] = [String]()
        XCTAssertEqual(OwnerStatus.decode(reply)?.capabilities, [])
        for bad in [nil, NSNull(), "unpair_checked", ["unpair_checked", 3] as [Any], ["unpair_checked": true]] as [Any?] {
            reply["capabilities"] = bad
            let read = try XCTUnwrap(OwnerStatus.decode(reply))
            XCTAssertNil(read.capabilities)
        }
    }

    func testAnOwnerStatusEncodedWithoutCapabilitiesStillDecodes() throws {
        let older = try XCTUnwrap(OwnerStatus.decode(host))
        let encoded = try JSONEncoder().encode(older)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(object["capabilities"])
        let decoded = try JSONDecoder().decode(OwnerStatus.self, from: encoded)
        XCTAssertNil(decoded.capabilities)
        XCTAssertEqual(decoded, older)

        struct OlderWindow: Decodable { let instanceID: String }
        var newer = older
        newer.capabilities = ["unpair_checked"]
        let data = try JSONEncoder().encode(newer)
        XCTAssertEqual(try JSONDecoder().decode(OlderWindow.self, from: data).instanceID, older.instanceID)
    }
}
