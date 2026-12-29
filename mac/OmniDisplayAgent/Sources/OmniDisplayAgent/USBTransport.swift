// USBTransport.swift — B1 steps 2/3: usbmuxd tunnel transport (carries control + video traffic)
//
// Responsibilities:
//   1. Poll usbmuxd ListDevices (2s); when a USB iOS device appears → Connect to the iPad
//      app's port 51888.
//   2. Once the tunnel is up it carries: JSON control lines (type=1) + ODP video chunks
//      (type=2); frame format [u8 type][u32 len LE][payload].
//   3. On disconnect (unplug / app exit) → onLost → video routing falls back to QUIC/WiFi.
//
// Measured baseline (mac/usb-probe.swift): RTT p50 0.71ms / throughput 170.9Mbps.

import Foundation

// queue owns the socket, buffers, timers and callbacks. Only tunnel and
// authorization IDs cross queues, protected together by stateLock.
final class USBTransport: @unchecked Sendable {

    static let targetPort: UInt16 = 51888

    struct Callbacks {
        var onChallenge: ((String) -> [String: Any]?)?
        var onLost: ((UUID, String) -> Void)?
        var onMessage: ((UUID, [String: Any]) -> Void)?
    }
    private var callbacks = Callbacks()

    private let stateLock = NSLock()
    private var tunnel: UUID?
    private var authorized: UUID?
    var current: UUID? { stateLock.withLock { tunnel } }
    private var isActive: Bool { current != nil }
    var isAuthorized: Bool { stateLock.withLock { authorized != nil } }

    func authorize(_ id: UUID) -> Bool {
        stateLock.withLock {
            guard tunnel == id else { return false }
            authorized = id
            return true
        }
    }

    private var deviceIndex = 0
    private var dataSock: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "omnidisplay.usb")
    private var rxBuffer = Data()
    private var pollTimer: DispatchSourceTimer?
    private var heartbeatTimer: DispatchSourceTimer?
    private var connecting = false
    /// Last time any data arrived from the peer (for the read-liveness watchdog).
    private var lastRxAt = Date()

    // MARK: - Lifecycle

    func startPolling(callbacks: Callbacks) {
        queue.sync {
            precondition(pollTimer == nil)
            self.callbacks = callbacks
            startTimers()
        }
    }

    private func startTimers() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in self?.pollOnce() }
        t.resume()
        pollTimer = t
        AgentLog.shared.info("usb", "watchdog started (polling usbmuxd every 2s)")

        // Heartbeat + read-liveness watchdog: the iPad detects unplugs via ping timeout;
        // the Mac detects half-open connections via pong/data return flow. usbmuxd may not
        // close the proxied connection when the peer process dies or the cable is pulled
        // (half-open: send doesn't error, recv never EOFs — measured 2026-11-03 16:05:
        // after the iPad app was killed by a reinstall, usb stayed isActive → video
        // routing went into a black hole).
        let hb = DispatchSource.makeTimerSource(queue: queue)
        hb.schedule(deadline: .now() + 2, repeating: 2)
        hb.setEventHandler { [weak self] in
            guard let self = self, self.isActive else { return }
            if Date().timeIntervalSince(self.lastRxAt) > 8 {
                AgentLog.shared.warn("usb", "no data from peer for 8s (half-open connection? iPad app exited/killed) -> tearing down tunnel")
                self.teardown("peer unresponsive")
                return
            }
            self.sendJSON(json: ["t": "ping"])
        }
        hb.resume()
        heartbeatTimer = hb
    }

    func stop() {
        queue.sync {
            pollTimer?.cancel(); pollTimer = nil
            heartbeatTimer?.cancel(); heartbeatTimer = nil
            teardown("stopped")
            callbacks = Callbacks()
        }
    }

    /// Drop the current tunnel but keep polling (used to kick a line on unpair/blocklist:
    /// the watchdog reconnects within 2s → the device re-hellos → goes through the new
    /// pairing verdict).
    func dropSession() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.teardown("kicked")
        }
    }

    private func pollOnce() {
        guard !isActive, !connecting else { return }
        guard let devices = Self.listUSBDevices(), !devices.isEmpty else { return }
        let dev = devices[deviceIndex % devices.count]
        deviceIndex = (deviceIndex + 1) % devices.count
        AgentLog.shared.info("usb", "USB device seen id=\(dev.deviceID) -> trying tunnel")
        tryConnect(deviceID: dev.deviceID)
    }


    struct USBDevice { let deviceID: Int; let serial: String }

    private static func muxSocket() -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        // SIGPIPE immunity (fd level): after a peer RST, send() just returns -1/EPIPE and
        // doesn't kill the process. Measured 2026-11-04: when the iPad RSTs the old socket
        // after being displaced by a new connection, the video thread sending on the old
        // fd inside the teardown race window → SIGPIPE killed the main process (launchd
        // recorded "exited due to SIGPIPE"). Process-level signal(SIGPIPE, SIG_IGN) is
        // also set; this is defense in depth.
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = "/var/run/usbmuxd"
        Array(path.utf8CString).withUnsafeBufferPointer { src in
            withUnsafeMutableBytes(of: &addr) { dst in
                if let b = dst.baseAddress, let s = src.baseAddress {
                    memcpy(b + 2, s, path.utf8CString.count)
                }
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { close(fd); return nil }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        for option in [SO_SNDTIMEO, SO_RCVTIMEO] {
            setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }
        return fd
    }

    private static func sendPlist(fd: Int32, dict: [String: Any], tag: UInt32) -> Bool {
        guard let body = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        else { return false }
        var out = Data()
        for v in [UInt32(16 + body.count), 1, 8, tag] {
            withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) }
        }
        out.append(body)
        return out.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = send(fd, raw.baseAddress!.advanced(by: off), raw.count - off, 0)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        var out = Data(capacity: count)
        var buf = [UInt8](repeating: 0, count: 65536)
        while out.count < count {
            let n = recv(fd, &buf, min(buf.count, count - out.count), 0)
            if n <= 0 { return nil }
            out.append(contentsOf: buf[0..<n])
        }
        return out
    }

    private static func recvPlist(fd: Int32) -> [String: Any]? {
        guard let hRaw = readExact(fd: fd, count: 16) else { return nil }
        let h = [UInt32](hRaw.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) })
        let len = Int(h[0])
        guard len >= 16, len < 10_000_000 else { return nil }
        var body = Data()
        if len > 16 {
            guard let b = readExact(fd: fd, count: len - 16) else { return nil }
            body = b
        }
        return try? PropertyListSerialization.propertyList(from: body, options: [], format: nil) as? [String: Any]
    }

    static func listUSBDevices() -> [USBDevice]? {
        guard let fd = muxSocket() else { return nil }
        defer { close(fd) }
        guard sendPlist(fd: fd, dict: ["MessageType": "ListDevices", "ProgName": "OmniDisplayAgent"], tag: 1),
              let resp = recvPlist(fd: fd),
              let list = resp["DeviceList"] as? [[String: Any]] else { return nil }
        return list.compactMap { d in
            guard let props = d["Properties"] as? [String: Any],
                  (props["ConnectionType"] as? String) == "USB",
                  let id = d["DeviceID"] as? Int,
                  let serial = props["SerialNumber"] as? String else { return nil }
            return USBDevice(deviceID: id, serial: serial)
        }
    }

    // MARK: - Tunnel connection

    private func tryConnect(deviceID: Int) {
        connecting = true
        queue.async { [weak self] in
            guard let self = self else { return }
            defer { self.connecting = false }
            guard self.pollTimer != nil, let fd = Self.muxSocket() else { return }
            let port = Self.targetPort
            let swapped = UInt32(port << 8) & 0xFF00 | UInt32(port >> 8)
            guard Self.sendPlist(fd: fd, dict: [
                "MessageType": "Connect", "DeviceID": deviceID,
                "PortNumber": Int(swapped), "ProgName": "OmniDisplayAgent",
            ], tag: 9), let resp = Self.recvPlist(fd: fd), (resp["Number"] as? Int) == 0 else {
                close(fd)
                // info level (G-3 lesson, 2026-11-17): the debug level previously hid
                // "no listener on iPad port 51888", costing an extra hour to diagnose the
                // USB channel loss after lock-screen cycles.
                AgentLog.shared.info("usb", "connect refused (no listener on iPad port 51888: app not open / not re-armed after suspend) -> retrying in 2s")
                return
            }
            // Tunnel established: fd is the data channel.
            self.dataSock = fd
            let id = UUID()
            self.stateLock.withLock { self.tunnel = id }
            self.lastRxAt = Date()
            self.rxBuffer.removeAll()
            AgentLog.shared.info("usb", "=== USB tunnel established (device \(deviceID), awaiting approval) ===")
            self.installReadSource(fd: fd)
        }
    }

    private func installReadSource(fd: Int32) {
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in
            guard let self = self else { return }
            var buf = [UInt8](repeating: 0, count: 262144)
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 {
                self.teardown("read eof/error")
                return
            }
            self.lastRxAt = Date()
            self.rxBuffer.append(contentsOf: buf[0..<n])
            self.drainFrames()
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        readSource = src
    }

    private func teardown(_ reason: String) {
        guard let id = current else { return }
        stateLock.withLock { tunnel = nil; authorized = nil }
        readSource?.cancel(); readSource = nil
        dataSock = -1
        rxBuffer.removeAll()
        AgentLog.shared.warn("usb", "=== USB tunnel lost (\(reason)) -> video falling back to WiFi ===")
        callbacks.onLost?(id, reason)
    }

    // MARK: - Frame protocol [u8 type][u32 len LE][payload]

    private static let frameHeaderLen = 5

    private func drainFrames() {
        while rxBuffer.count >= USBTransport.frameHeaderLen {
            let type = rxBuffer[rxBuffer.startIndex]
            let b = [UInt8](rxBuffer.prefix(USBTransport.frameHeaderLen))
            let len = Int(b[1]) | (Int(b[2]) << 8) | (Int(b[3]) << 16) | (Int(b[4]) << 24)
            guard len >= 0, len < 4_000_000 else {
                teardown("bad frame len \(len)")
                return
            }
            guard rxBuffer.count >= USBTransport.frameHeaderLen + len else { return }
            let payload = rxBuffer.subdata(in: rxBuffer.index(rxBuffer.startIndex, offsetBy: USBTransport.frameHeaderLen)..<rxBuffer.index(rxBuffer.startIndex, offsetBy: USBTransport.frameHeaderLen + len))
            rxBuffer.removeSubrange(rxBuffer.startIndex..<rxBuffer.index(rxBuffer.startIndex, offsetBy: USBTransport.frameHeaderLen + len))
            if type == 1,
               let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
                Metrics.shared.bump("usb_msg_\(obj["t"] as? String ?? "?")")
                guard let id = current else { return }
                routeControl(obj, from: id, callbacks: callbacks) { [weak self] reply in
                    self?.sendJSON(json: reply, to: id)
                }
            } else {
                Metrics.shared.bump("usb_badframe")
            }
        }
    }

    /// A challenge proves the Mac identity on this tunnel. Only the
    /// session queue can subsequently grant access to the receiver.
    func routeControl(_ message: [String: Any], from id: UUID, callbacks: Callbacks,
                      reply: ([String: Any]) -> Void) {
        if message["t"] as? String == "usbChallenge" {
            if let nonce = message["nonce"] as? String, let proof = callbacks.onChallenge?(nonce) {
                reply(proof)
            }
            return
        }
        callbacks.onMessage?(id, message)
    }

    private func writeFrame(type: UInt8, payload: Data) -> Bool {
        guard isActive, dataSock >= 0 else { return false }
        var out = Data([type])
        withUnsafeBytes(of: UInt32(payload.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(payload)
        return out.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = send(dataSock, raw.baseAddress!.advanced(by: off), raw.count - off, 0)
                if n <= 0 {
                    teardown("write fail")
                    return false
                }
                off += n
            }
            return true
        }
    }

    // MARK: - Send API

    func sendJSON(json: [String: Any], to target: UUID? = nil) {
        guard let id = target ?? current else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return }
        // fd access is funneled to the queue: serialized against teardown (close + set
        // -1). The old version wrote directly from encoder-callback/msgQueue threads,
        // leaving a race window of "fd number reused after close → writing into an
        // unrelated fd".
        queue.async { [weak self] in
            guard let self, self.current == id else { return }
            _ = self.writeFrame(type: 1, payload: data)
        }
    }

    /// Batch-send video frame chunks (Darwin.send is unambiguous inside sendVideo).
    private let backlog = DispatchSemaphore(value: 12)

    func sendVideo(chunks: [Data]) {
        guard let id = stateLock.withLock({ authorized }) else { return }
        guard backlog.wait(timeout: .now()) == .success else {
            Metrics.shared.bump("usb_backlog_drop")
            return
        }
        queue.async {
            defer { self.backlog.signal() }
            guard self.stateLock.withLock({ self.authorized == id }) else { return }
            for chunk in chunks {
                guard self.writeFrame(type: 2, payload: chunk) else { return }
            }
            Metrics.shared.bump("usb_chunks", chunks.count)
        }
    }
}
