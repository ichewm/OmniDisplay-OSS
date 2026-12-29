import Foundation
import Network

/// Owns only the listening socket. Rebinding never cancels an accepted tunnel.
/// All state and callbacks run on the session's serial queue.
final class USBListener: @unchecked Sendable {
    enum Trigger: String {
        case connect, foreground, heartbeatTimeout
    }

    private let queue: DispatchQueue
    private let port: NWEndpoint.Port
    private let accept: (NWConnection) -> Void
    private var listener: NWListener?
    private var generation = 0
    private var retries = 0
    private var retryPending = false

    init(queue: DispatchQueue, port: NWEndpoint.Port = 51888, accept: @escaping (NWConnection) -> Void) {
        self.queue = queue
        self.port = port
        self.accept = accept
    }

    func ensure(_ trigger: Trigger) {
        dispatchPrecondition(condition: .onQueue(queue))
        // A suspended listener can still report .ready after its socket was
        // reclaimed. Neither a live control channel nor usbActive proves it works.
        if trigger == .connect, listener != nil || retryPending { return }
        stop()
        retries = 0
        RLog.info("usb", "re-arming USB listener trigger=\(trigger.rawValue) generation=\(generation)")
        bind()
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(queue))
        generation += 1
        retryPending = false
        listener?.cancel()
        listener = nil
    }

    private func bind() {
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredInterfaceType = .loopback
            let next = try NWListener(using: params, on: port)
            listener = next
            next.newConnectionHandler = { [weak self, weak next] conn in
                guard let self, let next, self.listener === next else { conn.cancel(); return }
                self.accept(conn)
            }
            next.stateUpdateHandler = { [weak self, weak next] state in
                guard let self, let next, self.listener === next else { return }
                switch state {
                case .ready:
                    self.retries = 0
                    RLog.info("usb", "USB listener ready on tcp:\(self.port) generation=\(self.generation)")
                case .failed(let error):
                    self.retry(error)
                default: break
                }
            }
            next.start(queue: queue)
        } catch {
            retry(error)
        }
    }

    private func retry(_ error: Error) {
        listener?.cancel()
        listener = nil
        guard retries < 3 else {
            RLog.error("usb", "listener retries exhausted: \(error)")
            return
        }
        retries += 1
        retryPending = true
        let ticket = generation
        RLog.warn("usb", "listener retry #\(retries) after \(error)")
        queue.asyncAfter(deadline: .now() + Double(retries) * 0.5) { [weak self] in
            guard let self, self.generation == ticket, self.retryPending else { return }
            self.retryPending = false
            self.bind()
        }
    }
}
