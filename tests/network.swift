import Foundation
import Network

func connectVideo(port: UInt16, ticket: String) -> NWConnection {
    let params = NWParameters.quicDatagram(alpn: ["omnidisplay-video"])
    let options = params.defaultProtocolStack.transportProtocol as! NWProtocolQUIC.Options
    options.maxDatagramFrameSize = 1200
    sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, _, done in done(true) }, .global())
    let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: params)
    conn.start(queue: .global())
    conn.send(content: Data(ticket.utf8), contentContext: .defaultMessage,
              isComplete: true, completion: .contentProcessed { _ in })
    return conn
}

// No service or automatic approval. Only synthetic data crosses these listeners.
func checkNetwork() throws {
    precondition(NSHomeDirectory() == ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"])
    let identity = try AgentIdentity.make()
    let pin = AgentIdentity.fingerprintHex(identity)!
    let nonce = UUID().uuidString
    let proof = USBIdentity.proof(identity: identity, nonce: nonce)!
    precondition(USBIdentity.verify(proof, nonce: nonce, pin: pin))
    precondition(!USBIdentity.verify(proof, nonce: UUID().uuidString, pin: pin))
    precondition(!USBIdentity.verify(proof, nonce: nonce, pin: "other"))
    print("  ✅ USB proof bound to certificate and fresh challenge")

    // Exercise startup failure handling without creating a virtual display.
    func expectFailure(_ expected: AgentRuntime.StartupFailure,
                       _ operations: AgentRuntime.StartupOperations) {
        let runtime = AgentRuntime(options: .init(usbEnabled: false), pairing: PairingManager())
        guard case .failure(let reason) = runtime.start(using: operations) else {
            fatalError("unexpected successful startup")
        }
        precondition(reason == expected && !reason.guidance.isEmpty)
    }
    let failure = NWError.posix(.EADDRINUSE)
    expectFailure(.incompleteIdentity, .init(identity: { throw IdentityError.incompleteIdentity }))
    expectFailure(.identity, .init(identity: { throw IdentityError.importFailed(-1) }))
    expectFailure(.videoListener, .init(identity: { identity }, video: { _ in throw failure }))
    expectFailure(.controlListener, .init(identity: { identity }, control: { _ in throw failure }))
    print("  ✅ identity and listener failures expose distinct retry guidance")

    let name = "OmniTest-" + UUID().uuidString
    let control = ControlServer(config: .init(bonjourName: name, identity: identity))
    let browser = NWBrowser(for: .bonjour(type: "_omnidisplay._tcp", domain: nil), using: .tcp)
    let found = DispatchSemaphore(value: 0)
    browser.browseResultsChangedHandler = { results, _ in
        for result in results {
            if case let .service(service, _, _, _) = result.endpoint, service == name { found.signal() }
        }
    }
    browser.start(queue: .global())
    _ = try control.start()
    precondition(found.wait(timeout: .now() + 8) == .success, "Bonjour discovery")
    browser.cancel()
    control.stop()
    print("  ✅ Bonjour advertisement discovered by unique name")

    let connected = DispatchSemaphore(value: 0)
    let sender = VideoSender(identity: identity, onConnected: { connected.signal() })
    let port = try sender.start()
    defer { sender.stop() }
    let ticket = sender.issueTicket()
    let rejected = connectVideo(port: port, ticket: "unapproved")
    precondition(connected.wait(timeout: .now() + 1) == .timedOut && !sender.hasClient)
    rejected.cancel()
    let approved = connectVideo(port: port, ticket: ticket)
    precondition(connected.wait(timeout: .now() + 5) == .success && sender.hasClient)
    let gotData = DispatchSemaphore(value: 0)
    let payload = Data([1,2,3])
    approved.receiveMessage { data, _, _, _ in if data == payload { gotData.signal() } }
    sender.send(chunks: [payload])
    precondition(gotData.wait(timeout: .now() + 3) == .success)
    sender.revoke()
    approved.cancel()
    let replay = connectVideo(port: port, ticket: ticket)
    precondition(connected.wait(timeout: .now() + 1) == .timedOut && !sender.hasClient)
    replay.cancel()
    print("  ✅ QUIC approval, datagram, revoke and stale ticket")
}
// The hardware smoke test holds TLS open after dropping its QUIC connection.
// Consume only a single datagram and never persist the screen contents.
if CommandLine.arguments.dropFirst().first == "--receive" {
    guard let port = UInt16(CommandLine.arguments.last!), let ticket = readLine() else { exit(1) }
    let conn = connectVideo(port: port, ticket: ticket)
    let received = DispatchSemaphore(value: 0)
    conn.receiveMessage { data, _, _, _ in
        if let data, !data.isEmpty { received.signal() }
    }
    guard received.wait(timeout: .now() + 8) == .success else { exit(1) }
    print("received")
    fflush(stdout)
    _ = readLine()  // parent closes stdin to simulate a lost video channel
    conn.cancel()
} else {
    try checkNetwork()
}
