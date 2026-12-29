// maxDatagramFrameSize=1200 must be set on BOTH ends; send with defaultMessage+isComplete.

import Foundation
import Network
import Security
import Dispatch

// The encoder and runtime take snapshots via queue.sync. Listener, ticket,
// candidates and the authorized connection are owned by the Network queue.
final class VideoSender: @unchecked Sendable {

    private let queue = DispatchQueue(label: "omnidisplay.video")
    private var listener: NWListener?
    private var client: NWConnection?
    private var ticket: Data?
    private var candidates: [ObjectIdentifier: NWConnection] = [:]

    /// Only the approved TLS peer receives this single-use datagram.
    func issueTicket() -> String {
        let value = UUID().uuidString
        queue.sync {
            resetLocked()
            ticket = Data(value.utf8)
        }
        return value
    }

    func revoke() { queue.sync { resetLocked() } }

    private func resetLocked() {
        ticket = nil
        client?.cancel()
        client = nil
        candidates.values.forEach { $0.cancel() }
        candidates.removeAll()
    }

    private func verify(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.candidates.removeValue(forKey: id) != nil,
                  error == nil, let expected = self.ticket, data == expected else {
                conn.cancel()
                return
            }
            self.ticket = nil
            self.client = conn
            AgentLog.shared.info("video", "QUIC client authorized")
            self.onClientConnected?()
        }
    }

    var port: UInt16 { queue.sync { listener?.port?.rawValue ?? 0 } }
    private let identity: SecIdentity

    private let onClientConnected: (@Sendable () -> Void)?
    private let onClientLost: (@Sendable () -> Void)?

    init(identity: SecIdentity, onConnected: (@Sendable () -> Void)? = nil,
         onLost: (@Sendable () -> Void)? = nil) {
        self.identity = identity
        self.onClientConnected = onConnected
        self.onClientLost = onLost
    }

    func start() throws -> UInt16 {
        guard let secId = sec_identity_create(identity) else {
            throw NSError(domain: "VideoSender", code: 1)
        }
        let params = NWParameters.quicDatagram(alpn: ["omnidisplay-video"])
        if let quic = params.defaultProtocolStack.transportProtocol as? NWProtocolQUIC.Options {
            sec_protocol_options_set_local_identity(quic.securityProtocolOptions, secId)
            quic.maxDatagramFrameSize = 1200   // red line: default 0 = disabled
        }
        #if INTEGRATION_TEST
        params.requiredInterfaceType = .loopback
        #endif
        let listener = try NWListener(using: params, on: .any)
        listener.newConnectionHandler = { [weak self] conn in
            guard let self, self.ticket != nil, self.candidates.count < 8 else { conn.cancel(); return }
            let id = ObjectIdentifier(conn)
            self.candidates[id] = conn
            self.queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.candidates.removeValue(forKey: id)?.cancel()
            }
            conn.stateUpdateHandler = { [weak self, weak conn] state in
                guard let self, let conn else { return }
                switch state {
                case .ready: self.verify(conn)
                case .failed, .cancelled:
                    self.candidates[id] = nil
                    if self.client === conn {
                        self.client = nil
                        self.onClientLost?()
                    }
                default: break
                }
            }
            conn.start(queue: self.queue)
        }
        queue.sync { self.listener = listener }
        return try ListenerStartup.bind(listener, on: queue)
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            resetLocked()
        }
    }

    var hasClient: Bool { queue.sync { client?.state == .ready } }

    /// Send a batch of pre-fragmented datagrams (drop semantics: QUIC datagrams are unreliable).
    func send(chunks: [Data]) {
        guard let conn = queue.sync(execute: { client }), conn.state == .ready else {
            Metrics.shared.bump("quic_noclient_drop")
            return
        }
        for chunk in chunks {
            conn.send(content: chunk, contentContext: .defaultMessage, isComplete: true,
                      completion: .contentProcessed { err in
                if err != nil { Metrics.shared.bump("quic_send_error") }
            })
        }
        Metrics.shared.bump("quic_chunks", chunks.count)
    }
}
