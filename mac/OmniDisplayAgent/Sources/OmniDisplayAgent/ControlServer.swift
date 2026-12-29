// Carries: hello/welcome/start/stop/keyframe/input/stats (JSON Lines)

import Foundation
import Network
import Security
import Dispatch

extension NWConnection {
    var endpointString: String {
        if let ep = currentPath?.remoteEndpoint, case let .hostPort(h, p) = ep {
            return "\(h):\(p)"
        }
        return endpoint.debugDescription
    }
}

// Network delivers callbacks on queue. Only that queue touches connection
// state. Configuration and callbacks are immutable after initialization.
final class ControlServer: @unchecked Sendable {

    struct Config {
        var bonjourName = Host.current().localizedName.map { "\($0) (OmniDisplay)" } ?? "Mac (OmniDisplay)"
        var serviceType = "_omnidisplay._tcp"
        var identity: SecIdentity
    }

    typealias MessageHandler = @Sendable (NWConnection, [String: Any]) -> Void
    typealias StateHandler = @Sendable (NWConnection, NWConnection.State, Int) -> Void
    private let onClientMessage: MessageHandler?
    private let onClientState: StateHandler?

    private let queue = DispatchQueue(label: "omnidisplay.control")
    private var listener: NWListener?
    private let config: Config
    private var connections = [NWConnection]()
    /// connection ↔ device fingerprint (registered by AgentRuntime at hello; for precise kicking on unpair/blacklist).
    private var connFPs: [ObjectIdentifier: String] = [:]
    /// S1 session gate: connections that completed pairing (welcome sent). Until then only
    /// hello/ping/pong are processed — everything else (start/input/...) is rejected. Fixes the
    private var authedConns = Set<ObjectIdentifier>()

    init(config: Config, onState: StateHandler? = nil, onMessage: MessageHandler? = nil) {
        self.config = config
        self.onClientState = onState
        self.onClientMessage = onMessage
    }

    func start() throws -> UInt16 {
        let tls = NWProtocolTLS.Options()
        guard let secId = sec_identity_create(config.identity) else {
            throw NSError(domain: "ControlServer", code: 2)
        }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secId)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true   // disable Nagle for small input packets
        // A disappearing Wi-Fi peer may never send FIN. Probe the TCP peer
        // independently of screen activity, even if QUIC still reports ready.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 6
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: tls, tcp: tcp)
        params.allowLocalEndpointReuse = true
        #if INTEGRATION_TEST
        params.requiredInterfaceType = .loopback
        #endif
        let listener = try NWListener(using: params, on: .any)
        #if !INTEGRATION_TEST
        listener.service = NWListener.Service(name: config.bonjourName, type: config.serviceType)
        #endif
        listener.newConnectionHandler = { [weak self] conn in
            guard let self, self.listener != nil else { conn.cancel(); return }
            self.connections.append(conn)
            conn.start(queue: self.queue)
            self.onClientState?(conn, .preparing, self.connections.count)
            self.receiveLoop(conn)
            self.onClientState?(conn, .ready, self.connections.count)
        }
        queue.sync { self.listener = listener }
        return try ListenerStartup.bind(listener, on: queue)
    }

    /// Atomically commit only an approved, still-open control channel.
    func authorize(_ conn: NWConnection, fingerprint: String) -> Bool {
        queue.sync {
            guard connections.contains(where: { $0 === conn }) else { return false }
            for other in connections where other !== conn && connFPs[ObjectIdentifier(other)] == fingerprint {
                other.cancel()
            }
            connFPs[ObjectIdentifier(conn)] = fingerprint
            authedConns.insert(ObjectIdentifier(conn))
            return true
        }
    }

    func contains(_ conn: NWConnection) -> Bool {
        queue.sync { connections.contains { $0 === conn } }
    }

    /// Kick all connections for the given fingerprint (called on unpair/permanent reject).
    /// cancel → receiveLoop ends → goes through the normal onClientState(.failed) cleanup chain.
    func kick(fp: String) {
        queue.async {
            let targets = self.connections.filter { self.connFPs[ObjectIdentifier($0)] == fp }
            for c in targets {
                AgentLog.shared.info("ctrl", "kick \(c.endpointString)（fp=\(fp.prefix(8))…）")
                c.cancel()
            }
        }
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            connections.forEach { $0.cancel() }
            connections.removeAll()
            connFPs.removeAll()
            authedConns.removeAll()
            buffers.removeAll()
        }
    }

    private func receiveLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.handleRaw(conn, data)
            }
            if let e = error {
                AgentLog.shared.warn("ctrl", "recv error from \(conn.endpointString): \(e)")
            }
            if error == nil && !isComplete {
                self.receiveLoop(conn)
            } else {
                self.connections.removeAll { $0 === conn }
                self.connFPs.removeValue(forKey: ObjectIdentifier(conn))
                self.authedConns.remove(ObjectIdentifier(conn))
                self.buffers.removeValue(forKey: ObjectIdentifier(conn))
                self.onClientState?(conn, .failed(error.map { $0 as NWError } ?? NWError.posix(.ECANCELED)), self.connections.count)
            }
        }
    }

    private var buffers: [ObjectIdentifier: Data] = [:]

    private func handleRaw(_ conn: NWConnection, _ data: Data) {
        let key = ObjectIdentifier(conn)
        var buf = buffers[key] ?? Data()
        buf.append(data)
        // Split by line.
        while let nl = buf.firstIndex(of: UInt8(ascii: "\n")) {
            let line = buf[buf.startIndex..<nl]
            buf.removeSubrange(buf.startIndex...nl)
            if !line.isEmpty,
               let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] {
                // S1 session gate: pre-auth connections may only run the pairing handshake
                // (hello) and heartbeats (ping/pong); anything else — especially input — is
                // dropped. This closes the unpaired-injection bypass on untrusted networks.
                let t = obj["t"] as? String ?? ""
                if !authedConns.contains(key), t != "hello", t != "ping", t != "pong" {
                    AgentLog.shared.warn("sec", "pre-auth message rejected (t=\(t)) from \(conn.endpointString) — connection not paired")
                    Metrics.shared.bump("sec_rejected")
                    continue   // drop this line; keep processing subsequent lines
                }
                onClientMessage?(conn, obj)
            }
        }
        buffers[key] = buf
        // Line buffer cap: a malicious/corrupt peer that never sends a newline → unbounded memory growth (boundary review fix 2026-11-03).
        if buf.count > 512 * 1024 {
            AgentLog.shared.warn("ctrl", "overlong line (\(buf.count)B) without newline -> disconnecting \(conn.endpointString)")
            buffers.removeValue(forKey: key)
            conn.cancel()   // goes through the receiveLoop's normal cleanup chain
        }
    }
}

/// Both listeners must report a usable port before startup succeeds. Do not
/// retain the listener from its own callback or publish a port after timeout.
enum ListenerStartup {
    static func bind(_ listener: NWListener, on queue: DispatchQueue) throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success,
              case .ready = listener.state, let port = listener.port else {
            listener.cancel()
            throw NSError(domain: "ListenerStartup", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Listener did not become ready"])
        }
        return port.rawValue
    }
}
