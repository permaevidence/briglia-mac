import Darwin
import XCTest
@testable import HostKit

/// The ordinary package tests exercise the unstamped release. scripts/flavor_test.sh also
/// builds these tests with the tester and VM flags, each in its own SwiftPM scratch folder.
final class UpdateFlavorTests: XCTestCase {
    private let vmID = "com.permaevidence.briglia.mac.vm"
    private let vmKeyID = "briglia-disposable-vm-test-release-v1-167d04161da4648b"
    private let vmHex = "167d04161da4648bc1a554702ce086f5b27dabdf2bd2ccbad66a59b9e8679785"
    private let address = "127.0.0.1:47391"

    #if !LAB && !DRIVER
    func testTheReleasePolicyIsUnchangedAndContainsNoVMKey() {
        let p = UpdatePolicy.release
        XCTAssertEqual(UpdatePolicy.current, p)
        XCTAssertFalse(p.releaseKeys.contains { $0.keyID == vmKeyID || $0.publicKeyHex == vmHex })
        XCTAssertEqual(p, UpdatePolicy(
            product: "briglia-mac", manifestChannel: "briglia-mac", releaseKeys: [],
            authority: URL(string: "https://briglia-update-authority.invalid")!,
            manifestURL: URL(string: "https://github.com/permaevidence/briglia-mac/releases/latest/download/macapp-manifest.sig.json")!,
            artifactPrefixTemplate: "https://github.com/permaevidence/briglia-mac/releases/download/v{version}/",
            stateFloor: 1, buildSequence: 0, buildVersion: "0.0.0", teamID: "D3NH2BPWCU",
            bundleID: "com.permaevidence.briglia.mac", starterID: "com.permaevidence.briglia.mac.host"))
        XCTAssertTrue(p.requireNotarization)
    }

    func testNoRuntimeInputSelectsATestPolicyInARelease() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let support = root.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = support.appendingPathComponent("lab-update-policy.json")
        let lab: [String: Any] = ["authority": "http://127.0.0.1:8787", "manifest_url": "http://127.0.0.1:8787/m.json",
                                  "artifact_prefix": "http://127.0.0.1:8787/v{version}/", "state_floor": 2,
                                  "release_keys": [["key_id": vmKeyID, "public_key": vmHex]]]
        try JSONSerialization.data(withJSONObject: lab).write(to: file)
        let inputs = ["BRIGLIA_MAC_LAB_ROOT": root.path, "BRIGLIA_MAC_UPDATE_POLICY": file.path,
                      "BRIGLIA_MAC_VM": "1", "BRIGLIA_VM_TEST_POLICY": "1", "DRIVER": "1"]
        let previous = ProcessInfo.processInfo.environment
        let defaults = UserDefaults.standard
        let domain = UserDefaults.argumentDomain
        let arguments = defaults.volatileDomain(forName: domain)
        defer {
            for name in inputs.keys {
                if let value = previous[name] { setenv(name, value, 1) } else { unsetenv(name) }
            }
            defaults.removeVolatileDomain(forName: domain)
            defaults.setVolatileDomain(arguments, forName: domain)
        }
        for (name, value) in inputs { XCTAssertEqual(setenv(name, value, 1), 0) }
        defaults.removeVolatileDomain(forName: domain)
        defaults.setVolatileDomain(inputs, forName: domain)
        XCTAssertEqual(UpdatePolicy.current, .release)
        XCTAssertEqual(UpdatePolicy.current.releaseKeys, [])
        XCTAssertFalse(Flavor.isLab)
    }
    #endif

    #if !LAB
    func testTheVMFlavourHasItsOwnIdentity() {
        #if DRIVER
        let id = vmID, name = "Briglia VM"
        #else
        let id = "com.permaevidence.briglia.mac", name = "Briglia"
        #endif
        XCTAssertFalse(Flavor.isLab)
        XCTAssertEqual(Flavor.bundleID, id)
        XCTAssertEqual(Flavor.appName, name)
        XCTAssertEqual(Flavor.supportFolderName, name)
        XCTAssertEqual(Flavor.hostLabel, id + ".host")
        XCTAssertEqual(Flavor.machService, id + ".host.xpc")
        XCTAssertEqual(Flavor.agentPlistName, id + ".host.plist")
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertEqual(Flavor.supportFolder(home: home).path, home.appendingPathComponent("Library/Application Support/" + name).path)
        XCTAssertTrue(Flavor.privateRoots(home: home).isEmpty)
    }

    /// The VM build uses the release's own places, so it must not start on a user's Mac.
    func testOnlyTheVMFlavourIsTiedToAVirtualMac() {
        #if DRIVER
        XCTAssertEqual(Flavor.startProblem(), Flavor.isVirtualMac() ? nil : "not_a_virtual_mac")
        #else
        XCTAssertNil(Flavor.startProblem())
        #endif
    }

    func testTheVMPolicyIsCompiledOnlyIntoTheVMFlavour() throws {
        let p = UpdatePolicy.current
        #if DRIVER
        let vm = true
        let key = try XCTUnwrap(UpdateKey(keyID: vmKeyID, publicKeyHex: vmHex))
        XCTAssertEqual(p, UpdatePolicy(
            product: "briglia-mac-vm", manifestChannel: "briglia-mac", releaseKeys: [key],
            authority: URL(string: "http://127.0.0.1:47391/")!,
            manifestURL: URL(string: "http://127.0.0.1:47391/macapp-manifest.sig.json")!,
            manifestRedirectHosts: [], artifactPrefixTemplate: "http://127.0.0.1:47391/download/v{version}/",
            stateFloor: UpdatePolicy.release.stateFloor, buildSequence: Flavor.releaseSequence, buildVersion: Flavor.releaseVersion,
            teamID: "D3NH2BPWCU", bundleID: vmID, starterID: vmID + ".host", appBundleName: "Briglia VM.app"))
        XCTAssertTrue(p.requireNotarization)
        XCTAssertEqual(p.appRequirement, UpdatePolicy.release.appRequirement)
        XCTAssertEqual(p.starterRequirement, UpdatePolicy.release.starterRequirement)
        XCTAssertEqual(p.stateURL(p.product).absoluteString, "http://127.0.0.1:47391/v1/state/briglia-mac-vm")
        #else
        let vm = false
        XCTAssertEqual(p, .release)
        #endif

        // Read SwiftPM's products, never the XCTest bundle (it contains these very test literals).
        // Even a compiled but unused policy must be absent in the normal debug build.
        let app = Lab.keeper.deletingLastPathComponent().appendingPathComponent("Briglia")
        for file in [app, Lab.keeper] {
            let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
            func contains(_ text: String) -> Bool { bytes.range(of: Data(text.utf8)) != nil }
            XCTAssertTrue(contains(Flavor.bundleID))
            for mark in [vmID, vmKeyID, vmHex, address, "briglia-mac-vm"] {
                XCTAssertEqual(contains(mark), vm, "\(file.lastPathComponent): \(mark)")
            }
            XCTAssertFalse(contains("lab-update-policy.json"))
            XCTAssertFalse(contains("labUpdatePolicy"))
            if file == app {
                XCTAssertEqual(contains("--lab-unregister"), vm)
                XCTAssertEqual(contains("9LabScriptC"), vm) // Swift class symbol, excluding the debug source path
            }
        }
    }
    #endif

    func testLoopbackUpdatesOnlyInVMAndLab() {
        #if DRIVER || LAB
        let allowed = true
        #else
        let allowed = false
        #endif
        XCTAssertEqual(Flavor.allowsLoopbackUpdates, allowed)
        // The default never allows plain HTTP, in any flavour.
        XCTAssertFalse(URLSessionUpdateTransport().permitted(URL(string: "http://127.0.0.1:47391/v1/state/briglia-mac-vm")!))
        for transport in [URLSessionUpdateTransport(allowLoopbackHTTP: Flavor.allowsLoopbackUpdates),
                          URLSessionUpdateTransport(allowLoopbackHTTP: true)] {
            XCTAssertTrue(transport.permitted(URL(string: "https://authority.test/")!))
            XCTAssertEqual(transport.permitted(URL(string: "http://127.0.0.1:47391/v1/state/briglia-mac-vm")!), allowed)
            XCTAssertFalse(transport.permitted(URL(string: "http://authority.test/")!))
            XCTAssertFalse(transport.permitted(URL(string: "http://127.0.0.1.example.org:47391/")!))
        }
    }
}
