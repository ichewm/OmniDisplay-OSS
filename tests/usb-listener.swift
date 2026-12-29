// Exercise the receiver's actual Network.framework listener on a free local port.
// A controlled logger observes readiness without changing the production interface.
import Foundation
import Network

final class ListenerLog {
    let ready = DispatchSemaphore(value: 0)
    func info(_ module: String, _ text: String) {
        if text.contains("listener ready") { ready.signal() }
    }
    func warn(_ module: String, _ text: String) { print(text) }
    func error(_ module: String, _ text: String) { fatalError(text) }
}

let RLog = ListenerLog()
let queue = DispatchQueue(label: "test.receiver.usb")
let port = NWEndpoint.Port(rawValue: UInt16(CommandLine.arguments[1])!)!
let listener = USBListener(queue: queue, port: port) { connection in
    connection.start(queue: queue)
    connection.send(content: Data([42]), completion: .contentProcessed { _ in connection.cancel() })
}

func expectConnection(_ trigger: USBListener.Trigger) {
    queue.sync { listener.ensure(trigger) }
    precondition(RLog.ready.wait(timeout: .now() + 6) == .success, "listener not rearmed: \(trigger)")
    let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
    let received = DispatchSemaphore(value: 0)
    connection.start(queue: queue)
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, _ in
        if data == Data([42]) { received.signal() }
    }
    precondition(received.wait(timeout: .now() + 3) == .success, "reconnect failed: \(trigger)")
    connection.cancel()
}

expectConnection(.connect)
for _ in 1...3 {
    // Normal control retries must leave an already-ready listener alone.
    queue.sync { listener.ensure(.connect) }
    precondition(RLog.ready.wait(timeout: .now() + 0.1) == .timedOut)
    expectConnection(.foreground)
    expectConnection(.heartbeatTimeout)
}
queue.sync {
    // Simulate queued listener callbacks arriving after the user exits.
    listener.ensure(.foreground)
    listener.stop()
}
precondition(RLog.ready.wait(timeout: .now() + 0.65) == .timedOut)
print("  ✅ USB listener reconnects after foreground and heartbeat timeout (3 cycles), stays stopped on exit")
