import Foundation

/// The starter's XPC service (design §12): it decodes each request, notes at once what counts from its arrival (the
/// pairing window's heartbeat, a withdrawal; Beta B design §6.1 items 2 and 3), answers a snapshot at once, and hands
/// every lifecycle request to the driver's queue in the order they arrive. The starter's `main` and the tests use this
/// one class, so a test through a real XPC connection runs exactly the starter's own path.
public final class HostService: NSObject, HostXPC, NSXPCListenerDelegate {
    let driver: Driver
    private weak var peer: NSXPCConnection?
    /// The code requirement the peer must satisfy. nil only in tests (an anonymous listener in the test process).
    let peerRequirement: String?

    public init(driver: Driver, peerRequirement: String?) {
        self.driver = driver
        self.peerRequirement = peerRequirement
    }

    public func request(_ data: Data, reply: @escaping (Data) -> Void) {
        guard let request = HostXPCCodec.decodeRequest(data) else {
            return reply(HostXPCCodec.encode(HostReply(code: "error", refusal: "bad_request")))
        }
        if request == .snapshot {
            driver.noteAppContact()
            return reply(HostXPCCodec.encode(HostReply(code: "ok", snapshot: driver.snapshot())))
        }
        if case .pairingAlive(let id) = request { driver.notePairingAlive(id) }
        if case .cancel(let id) = request { driver.noteWithdrawn(id) }
        // One lifecycle request at a time, in the order they arrive.
        let driver = self.driver
        let claimant: AppClaimant?
        switch request {
        case .claimAppStep, .authorizeAppStep: claimant = peer.flatMap(AppClaimant.read)
        default: claimant = nil
        }
        driver.queue.async { reply(HostXPCCodec.encode(driver.handle(request, claimant: claimant))) }
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // The live peer's code identity, not a PID looked up afterwards.
        if let requirement = peerRequirement { connection.setCodeSigningRequirement(requirement) }
        connection.exportedInterface = NSXPCInterface(with: HostXPC.self)
        let endpoint = HostService(driver: driver, peerRequirement: peerRequirement)
        endpoint.peer = connection
        connection.exportedObject = endpoint
        connection.resume()
        return true
    }
}
