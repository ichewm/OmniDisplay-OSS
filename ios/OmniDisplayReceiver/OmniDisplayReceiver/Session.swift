// Session.swift — One complete session: control channel (TCP+TLS) + video channel (QUIC datagram)
import Foundation
import UIKit
import Network
import CryptoKit
import Security
import Dispatch

let RLog = ReceiverLog.shared
let RM = RMetrics.shared

extension NWConnection {
    var endpointString: String {
        if let ep = currentPath?.remoteEndpoint, case let .hostPort(h, p) = ep {
            return "\(h):\(p)"
        }
        return endpoint.debugDescription
    }
}

// q owns all mutable connection and renderer state after initialization.
// UI callbacks are installed under a separate lock and invoked outside it.
final class Session: @unchecked Sendable {

    struct DisplayConfig {
        var videoPort: UInt16 = 0
        var w = 1920, h = 1080, fps = 60
    }

    /// Three-state callback: streaming=true showing; streaming=false with error=nil reconnecting; error!=nil terminal (manual stop only)
    typealias StateHandler = (_ text: String, _ streaming: Bool, _ error: String?) -> Void
    private let callbackLock = NSLock()
    private var stateHandler: StateHandler?
    var onState: StateHandler? {
        get { callbackLock.withLock { stateHandler } }
        set { callbackLock.withLock { stateHandler = newValue } }
    }
    private var displayConfig = DisplayConfig()

    enum RenderEvent: Sendable {
        case reset
        case config([Data], [Data])
        case frame(Data, Bool)
    }

    private var renderer: (@MainActor @Sendable (UUID, RenderEvent) -> Void)?
    private var renderID = UUID()
    private var rendererReady = false
    // Never let a busy main thread accumulate an unbounded video backlog.
    private let renderSlots = DispatchSemaphore(value: 5)
    private var needsRenderKeyframe = false

    func bindRenderer(_ render: @escaping @MainActor @Sendable (UUID, RenderEvent) -> Void) {
        q.async {
            self.renderer = render
            if self.lastDeliveredSeq != nil && (self.usbActive || self.videoConn != nil) {
                self.recoverRenderer()
            } else {
                self.resetRenderer()
            }
        }
    }

    private func deliver(_ event: RenderEvent) {
        guard let renderer else { return }
        let id = renderID
        if case .frame(_, let keyframe) = event {
            guard !needsRenderKeyframe || keyframe else { return }
            guard renderSlots.wait(timeout: .now()) == .success else {
                RM.bump("render_backlog_drop")
                if !needsRenderKeyframe {
                    RLog.warn("render", "frame queue full, suspending input until display recovers")
                    recoverRenderer()
                }
                return
            }
            needsRenderKeyframe = false
            DispatchQueue.main.async { [renderSlots] in
                defer { renderSlots.signal() }
                renderer(id, event)
            }
        } else {
            DispatchQueue.main.async { renderer(id, event) }
        }
    }

    // Only a displayed image ends this wait. Packets, partial frames and
    // repeated decoder failures must not renew the deadline indefinitely.
    private var displayTimeout: DispatchWorkItem?
    private var displayRetries = 0

    private func cancelDisplayWait() {
        displayTimeout?.cancel()
        displayTimeout = nil
        displayRetries = 0
        lastKeyframeReq = .distantPast
    }

    private func awaitDisplay() {
        guard displayTimeout == nil, shouldStayConnected, !rendererReady else { return }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.shouldStayConnected, !self.rendererReady else { return }
            self.displayTimeout = nil
            guard self.displayRetries < 2 else {
                RLog.warn("render", "display timeout after two retries")
                if self.usbActive { self.usbTeardownAndFallback() }
                else { self.handleDisconnect("等待画面超时") }
                return
            }
            self.displayRetries += 1
            RLog.warn("render", "waiting for display, retry \(self.displayRetries)/2")
            self.requestKeyframeNow()
            self.awaitDisplay()
        }
        displayTimeout = timeout
        q.asyncAfter(deadline: .now() + (displayRetries == 0 ? 1 : 3), execute: timeout)
    }

    private func recoverRenderer() {
        if rendererReady { sendLineNow(["t": "releaseInputs"]) }
        guard usbActive || videoConn != nil else { return }
        resetRenderer()
        needsRenderKeyframe = true
        onState?("正在恢复画面…", false, nil)
        if displayTimeout == nil {
            awaitDisplay()
            requestKeyframeNow()
        }
    }

    private func resetRenderer() {
        renderID = UUID()
        needsRenderKeyframe = false
        rendererReady = false
        isShowing = false
        deliver(.reset)
    }

    func reportRenderState(_ id: UUID, ready: Bool) {
        q.async {
            guard self.shouldStayConnected, self.renderID == id else { return }
            if ready {
                guard !self.rendererReady else { return }
                self.cancelDisplayWait()
                self.rendererReady = true
                self.markHealthy()
                self.isShowing = true
                RLog.info("render", "display ready, input enabled")
                self.onState?("正在显示…", true, nil)
            } else {
                self.recoverRenderer()
            }
        }
    }

    private var controlReady = false

    private let q = DispatchQueue(label: "omnidisplay.session")
    private var controlConn: NWConnection?
    private var videoConn: NWConnection?
    private let macEndpoint: NWEndpoint
    private var controlBuffer = Data()
    private var lastKeyframeReq = Date.distantPast

    // Pairing identity (S1)
    static var fingerprint: String {
        let key = "omnidisplay.fingerprint"
        if let fp = UserDefaults.standard.string(forKey: key) { return fp }
        let fp = UUID().uuidString
        UserDefaults.standard.set(fp, forKey: key)
        return fp
    }

    // UIKit supplies the initial size only. Subsequent rotations and handshakes
    // share this session's requested size on q, even while both links are down.
    private let deviceName: String
    private var requestedSize: (w: Int, h: Int)

    /// Normalize the long edge to 1920 and keep both dimensions even for H.264.
    private static func virtualSize(for size: CGSize) -> (w: Int, h: Int) {
        let longest = max(size.width, size.height)
        func aligned(_ edge: CGFloat) -> Int {
            let pixels = Int((edge / longest * 1920).rounded())
            return max(2, pixels - pixels % 2)
        }
        return (aligned(size.width), aligned(size.height))
    }

    @MainActor
    private static func initialSize() -> (w: Int, h: Int) {
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let orientation = scene.interfaceOrientation
            var size = scene.screen.bounds.size
            if (orientation.isLandscape && size.width < size.height) ||
               (orientation.isPortrait && size.width > size.height) {
                size = CGSize(width: size.height, height: size.width)
            }
            if size.width > 0, size.height > 0 { return virtualSize(for: size) }
        }
        return UIDevice.current.model.contains("iPhone") ? (1920, 886) : (1920, 1440)
    }

    private static let credentials = PairKeychain(service: "io.omnidisplay.receiver.pairing")
    private static let legacyPin = "omnidisplay.macPin"
    private static let legacyToken = "omnidisplay.pairtoken"

    private static func pinKey(_ endpoint: NWEndpoint) -> String {
        if case let .service(name, type, domain, _) = endpoint {
            return "omnidisplay.pin." + [domain, type, name].joined(separator: "/")
        }
        return "omnidisplay.pin." + endpoint.debugDescription
    }

    private var pin: String? {
        let defaults = UserDefaults.standard
        return defaults.string(forKey: Self.pinKey(macEndpoint)) ?? defaults.string(forKey: Self.legacyPin)
    }

    private var pairToken: String {
        guard let pin else { return "" }
        let defaults = UserDefaults.standard
        if defaults.string(forKey: Self.legacyPin) == pin,
           let token = defaults.string(forKey: Self.legacyToken), !token.isEmpty {
            guard Self.credentials.write(token, for: pin) else {
                RLog.error("pair", "credential migration deferred")
                return ""
            }
            defaults.removeObject(forKey: Self.legacyToken)
        }
        return Self.credentials.read(pin) ?? ""
    }

    static func forget(_ endpoint: NWEndpoint) -> Bool {
        let defaults = UserDefaults.standard
        let key = pinKey(endpoint)
        guard let fp = defaults.string(forKey: key) ?? defaults.string(forKey: legacyPin) else { return true }
        guard credentials.remove(fp) else { return false }
        defaults.removeObject(forKey: key)
        if defaults.string(forKey: legacyPin) == fp {
            defaults.removeObject(forKey: legacyPin)
            defaults.removeObject(forKey: legacyToken)
        }
        return true
    }

    /// The fp observed on the CURRENT control-channel handshake (persisted after welcome).
    private var observedMacFP: String?
    private var controlAttempt = UUID()
    // Opening TCP/TLS, waiting for approval and opening QUIC are separate
    // phases. Each deadline ends when its own connection becomes ready.
    private var connectionTimeout: DispatchWorkItem?
    private var approvalTimeout: DispatchWorkItem?
    private var approvalID: UUID?
    // Volatile, scoped to this Session. Never persist or log a handoff ID.
    private var resumeID: UUID?

    // The Mac allows 30 seconds for an explicit decision. Give the reply
    // another five seconds, then return to the device list on user action.
    private func waitForApproval(on conn: NWConnection) {
        cancelApprovalTimeout()
        let timeout = DispatchWorkItem { [weak self, weak conn] in
            guard let self, let conn, self.controlConn === conn,
                  self.shouldStayConnected, !self.usbActive else { return }
            RLog.warn("pair", "control welcome timed out")
            self.stopNow()
            self.onState?("连接超时", false, "等待 Mac 确认超时，请重新连接并在 Mac 上确认配对。")
        }
        let id = UUID()
        approvalID = id
        approvalTimeout = timeout
        q.asyncAfter(deadline: .now() + 3) { [weak self, weak conn] in
            guard let self, let conn, self.controlConn === conn,
                  self.approvalID == id, !self.usbActive else { return }
            self.onState?("等待验证，请在 Mac 上确认 OmniDisplay 配对提示…", false, nil)
        }
        q.asyncAfter(deadline: .now() + 35, execute: timeout)
    }

    private func cancelApprovalTimeout() {
        approvalTimeout?.cancel()
        approvalTimeout = nil
        approvalID = nil
    }

    private var videoAttempt = UUID()

    private func identityChanged(_ fingerprint: String, attempt: UUID, video: Bool) {
        guard shouldStayConnected, !usbActive,
              video ? (videoAttempt == attempt && videoConn != nil) :
                      (controlAttempt == attempt && controlConn != nil) else { return }
        stopNow()
        onState?("身份校验失败", false, """
        Mac 证书已改变，自动重连已暂停。请在 Mac 的 OmniDisplay 设置中核对以下 SHA-256 指纹。
        \(fingerprint)
        只有确认是你更换了证书且指纹一致时，才可返回列表，长按该 Mac 并忘记配对后重新连接。
        """)
    }


    /// TLS verify block enforcing the pin (S1): computes the peer certificate SHA-256 and
    /// compares it against the selected Mac’s pin when one exists (TOFU allows the very first connection).
    static func pinnedVerifyBlock(channel: String, pin: String?, onMismatch: @escaping (String) -> Void, onObserve: ((String) -> Void)? = nil) -> (sec_protocol_metadata_t, sec_trust_t, @escaping (Bool) -> Void) -> Void {
        return { _, trust, complete in
            let trustRef = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(trustRef) as? [SecCertificate],
                  let der = chain.first.map({ SecCertificateCopyData($0) as Data }) else {
                RLog.error("sec", "[\(channel)] no peer certificate -> rejecting")
                complete(false)
                return
            }
            let fp = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
            if let pin {
                if fp == pin {
                    onObserve?(fp)
                    RLog.info("sec", "[\(channel)] certificate pin verified (fp=\(fp.prefix(16))…)")
                    complete(true)
                } else {
                    RLog.error("sec", "[\(channel)] CERTIFICATE PIN MISMATCH (peer=\(fp.prefix(16))… pinned=\(pin.prefix(16))…) — possible MITM; rejecting")
                    complete(false)
                    onMismatch(fp)
                }
            } else {
                onObserve?(fp)
                RLog.warn("sec", "[\(channel)] no stored pin (first trust / TOFU); observed fp=\(fp.prefix(16))…")
                complete(true)
            }
        }
    }
    // B6 quality reporting
    private var rrFrames = 0
    private var rrGaps = 0
    private var rrTimer: DispatchSourceTimer?

    // Fragment reassembly
    private let reassembly = FrameAssembler()
    private var lastDeliveredSeq: UInt32?
    private var isShowing = false
    private var wifiHelloSize: (w: Int, h: Int)?
    private var usbHelloSize: (w: Int, h: Int)?

    // —— Frame aspect negotiation (hello wantW/wantH; renegotiated after rotation) ——
    private func helloMessage() -> [String: Any] {
        var hello: [String: Any] = [
            "t": "hello", "proto": 1, "dev": deviceName, "fp": Session.fingerprint,
            "token": pairToken, "wantW": requestedSize.w, "wantH": requestedSize.h
        ]
        if let resumeID { hello["resumeID"] = resumeID.uuidString }
        return hello
    }

    /// The USB welcome or QUIC ready callback sends start after negotiation.
    func renegotiateAspect(newSize: CGSize) {
        guard newSize.width > 0, newSize.height > 0 else { return }
        let size = Self.virtualSize(for: newSize)
        q.async { [weak self] in
            guard let self, size != self.requestedSize else { return }
            let previous = self.requestedSize
            self.requestedSize = size
            RLog.info("sess", "aspect change \(previous.w)x\(previous.h) -> \(size.w)x\(size.h)")
            guard self.controlReady || self.usbActive else { return }
            // An outstanding hello owns its approval. Coalesce layout changes
            // until that transport gets a welcome, including during handoff.
            if self.usbActive {
                guard self.usbHelloSize == nil else { return }
                self.usbHelloSize = size
            } else {
                guard self.wifiHelloSize == nil else { return }
                self.wifiHelloSize = size
            }
            self.sendLineNow(self.helloMessage())
        }
    }

    // —— Reconnect state machine ——
    private var shouldStayConnected = false
    private var reconnectAttempts = 0
    private var reconnectWork: DispatchWorkItem?
    private var lifecycleObserver: NSObjectProtocol?

    // —— USB channel (B1): local listener for the usbmuxd tunnel (the Mac connects in) ——
    private lazy var usbListener = USBListener(queue: q) { [weak self] conn in
        guard let self else { conn.cancel(); return }
        RLog.info("usb", "Mac connected via usbmuxd tunnel \(conn.endpointString)")
        self.acceptUSB(conn)
    }
    private var usbConn: NWConnection?
    private var usbNonce: String?
    private var verifiedUSB = false
    private var usbBuffer = Data()
    private var usbActive = false   // true when video goes over USB

    private enum TransportKind { case wifi, usb }
    private var activeTransport: TransportKind = .wifi

    private var lastUSBActivity = Date()
    private var usbWatchTimer: DispatchSourceTimer?

    // Restore a stale banner only when the current decoder is ready and
    // new frames have arrived since the last check.
    private var bannerGuardTimer: DispatchSourceTimer?
    private var framesSinceBannerCheck = 0

    private func startBannerGuard() {
        bannerGuardTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 3, repeating: 3)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            if self.rendererReady && !self.isShowing && self.framesSinceBannerCheck > 0 && self.shouldStayConnected {
                RLog.warn("sess", "banner guard: \(self.framesSinceBannerCheck) frames arrived but isShowing=false -> forcing streaming state")
                self.isShowing = true
                self.onState?("正在显示…", true, nil)
            }
            self.framesSinceBannerCheck = 0
        }
        t.resume()
        bannerGuardTimer = t
    }
    // Background: the Mac's 2s ping keeps refreshing lastUSBActivity, so the transport heartbeat watchdog never fires;
    // yet the session can stall (welcome lost after hello / start unacknowledged) -> the UI stays forever on
    // "USB disconnected, switching network…" while the Mac still shows USB connected (measured 15:31).
    // Countermeasure: track session progress milestones; on timeout -> resend start (max 2) -> still no progress: tear down USB and fall back to WiFi.
    // ⚠️ All timers MUST be DispatchSourceTimers on queue q (thread-safe cancel) —
    // historically a main-RunLoop Timer invalidated from a background thread was undefined behavior and actually killed the main RunLoop
    // (video kept playing but the whole UI froze: banner stuck + buttons dead, 2026-11-03 17:37).
    private var usbProgressTimer: DispatchSourceTimer?
    private var usbHelloAt: Date?          // USB hello sent, awaiting welcome
    private var usbStartSentAt: Date?      // start sent (USB mode), awaiting first frame
    private var usbStartResends = 0

    /// USB takeover: becomes the control+video channel (WiFi QUIC demoted to standby).
    private func acceptUSB(_ conn: NWConnection) {
        // Session manually stopped: no longer accept Mac tunnels (otherwise a stopped session gets woken by hello/denied, scrambling the UI)
        guard shouldStayConnected else {
            RLog.info("usb", "session already stopped; refusing USB tunnel")
            conn.cancel()
            return
        }
        // The first pairing is completed over TLS. Keep Wi-Fi alive until the
        // tunnel has proved possession of this Mac's private key and sent welcome.
        guard pin != nil, !usbActive, usbConn == nil, !pairToken.isEmpty else {
            conn.cancel()
            return
        }
        usbConn = conn
        verifiedUSB = false
        usbBuffer.removeAll()
        lastUSBActivity = Date()
        usbHelloAt = nil
        usbStartSentAt = nil
        usbStartResends = 0
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.usbConn === conn else { return }
            if case .ready = state {
                let nonce = UUID().uuidString
                self.usbNonce = nonce
                self.usbSend(json: ["t": "usbChallenge", "nonce": nonce])
                self.usbReadLoop()
                self.q.asyncAfter(deadline: .now() + 5) { [weak self, weak conn] in
                    guard let self, let conn, self.usbConn === conn, !self.verifiedUSB else { return }
                    self.usbTeardownAndFallback()
                }
            }
            if case .failed(let e) = state {
                RLog.warn("usb", "USB failed: \(e) -> falling back to WiFi")
                self.usbTeardownAndFallback()
            }
            if case .cancelled = state, self.usbConn === conn {
                // Intentional cancel (new connection taking over) does not fall back.
            }
        }
        conn.start(queue: q)
    }

    private func usbTeardownAndFallback() {
        guard usbConn != nil else { return }
        let wasActive = usbActive
        verifiedUSB = false
        usbNonce = nil
        usbActive = false
        usbHelloSize = nil
        activeTransport = .wifi
        usbConn?.cancel()
        usbConn = nil
        usbBuffer.removeAll()
        usbWatchTimer?.cancel(); usbWatchTimer = nil
        usbProgressTimer?.cancel(); usbProgressTimer = nil
        usbHelloAt = nil
        usbStartSentAt = nil
        usbStartResends = 0
        RLog.warn("usb", "USB disconnected -> falling back to WiFi")
        if wasActive && shouldStayConnected {
            handleDisconnectForcibly("USB 断开")
        }
    }

    /// The device side of usbmuxd does not close the proxied connection on unplug (iOS behavior) -> heartbeat timeout detection
    /// (DispatchSourceTimer on queue q: thread-safe cancel, stoppable from any thread).
    private func startUSBWatchdog() {
        usbWatchTimer?.cancel(); usbWatchTimer = nil
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self = self, self.usbActive else { return }
            let idle = Date().timeIntervalSince(self.lastUSBActivity)
            if idle > 8.0, self.shouldStayConnected {
                // The timer may run before didBecomeActive or without it.
                self.usbListener.ensure(.heartbeatTimeout)
                RLog.warn("usb", "USB heartbeat timeout (no data for \(String(format: "%.1f", idle))s) -> treating as disconnected")
                self.usbTeardownAndFallback()
            }
        }
        t.resume()
        usbWatchTimer = t
    }

    /// Session-progress watchdog: self-heals when the transport is alive but the session isn't advancing (resend start -> tear down USB back to WiFi).
    private func startUSBProgressWatch() {
        usbProgressTimer?.cancel(); usbProgressTimer = nil
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self = self, self.usbActive, self.shouldStayConnected else { return }
            let now = Date()
            // (1) No welcome 35s after hello -> session stalled; tear down USB, fall back to WiFi.
            // Note: must not be shorter than 30s — at first pairing the Mac dialog waits up to 30s for the user; a late welcome is legitimate.
            if let h = self.usbHelloAt, now.timeIntervalSince(h) > 35 {
                RLog.warn("usb", "USB session stalled: no welcome \(Int(now.timeIntervalSince(h)))s after hello (beyond the 30s pairing dialog window) -> falling back to WiFi")
                self.usbTeardownAndFallback()
                return
            }
            // (2) No first frame 3s after start -> resend (max 2); still no progress -> tear down USB.
            if let s = self.usbStartSentAt, now.timeIntervalSince(s) > 3 {
                if self.usbStartResends < 2 {
                    self.usbStartResends += 1
                    self.usbStartSentAt = now
                    RLog.warn("usb", "start unresponsive (\(self.usbStartResends)/2) -> resending start")
                    self.sendLineNow(["t": "start"])
                } else {
                    RLog.warn("usb", "start resends exhausted with no first frame -> USB session stuck; falling back to WiFi")
                    self.usbTeardownAndFallback()
                }
                return
            }
            // Note: no "N seconds without frames while streaming → disconnect" rule (former (3)) — static screens legitimately go long without frames;
            // USB frames and pings share the same reliable byte stream; "frames stopped but ping alive" can only be stillness, not failure.
            // A real transport break is covered by the 8s heartbeat watchdog (ping stops).
        }
        t.resume()
        usbProgressTimer = t
    }

    /// Unlike handleDisconnect: ignores usbActive (used for the fallback after USB itself dropped).
    private func handleDisconnectForcibly(_ reason: String) {
        guard shouldStayConnected else { return }
        teardownConns()
        scheduleReconnect(reason: reason)
    }

    private func usbReadLoop() {
        guard let conn = usbConn else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262144) { [weak self] data, _, done, error in
            guard let self, self.usbConn === conn else { return }
            if let data { self.usbBuffer.append(data); self.drainUSBFrames() }
            if error != nil || done { self.usbTeardownAndFallback() }
            else { self.usbReadLoop() }
        }
    }

    /// Frame protocol [u8 type][u32 len LE][payload]; type 1=JSON, 2=video chunk
    private func drainUSBFrames() {
        lastUSBActivity = Date()
        while usbBuffer.count >= 5 {
            let head = [UInt8](usbBuffer.prefix(5))
            let type = head[0]
            let len = Int(head[1]) | (Int(head[2]) << 8) | (Int(head[3]) << 16) | (Int(head[4]) << 24)
            guard len > 0, (type == 1 && len <= 512 * 1024) || (type == 2 && len <= ODP.maxDatagram) else {
                RLog.warn("usb", "invalid frame boundary, closing tunnel")
                usbTeardownAndFallback()
                return
            }
            guard usbBuffer.count >= 5 + len else { return }
            let payload = usbBuffer.subdata(in: usbBuffer.index(usbBuffer.startIndex, offsetBy: 5)..<usbBuffer.index(usbBuffer.startIndex, offsetBy: 5 + len))
            usbBuffer.removeSubrange(usbBuffer.startIndex..<usbBuffer.index(usbBuffer.startIndex, offsetBy: 5 + len))
            if type == 1 {
                RM.bump("usbf_json")
                if let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                   let t = obj["t"] as? String {
                    if t == "usbProof", let nonce = usbNonce, let pin {
                        usbNonce = nil
                        guard USBIdentity.verify(obj, nonce: nonce, pin: pin) else {
                            RLog.error("sec", "USB identity rejected")
                            usbTeardownAndFallback()
                            return
                        }
                        verifiedUSB = true
                        usbHelloAt = Date()
                        RLog.info("sec", "USB identity verified")
                        usbHelloSize = requestedSize
                        usbSend(json: helloMessage())
                        q.asyncAfter(deadline: .now() + 35) { [weak self, weak pending = usbConn] in
                            guard let self, let pending, self.usbConn === pending, !self.usbActive else { return }
                            self.usbTeardownAndFallback()
                        }
                    } else if t == "ping" {
                        RM.bump("usb_ping")
                        var pong: [String: Any] = ["t": "pong"]
                        if let sequence = obj["seq"] as? Int { pong["seq"] = sequence }
                        usbSend(json: pong)   // heartbeat reply (the Mac's read-liveness watchdog detects half-open via it)
                    }
                    else if verifiedUSB {
                        handleControlMessage(t, obj, fromUSB: true)
                    }
                }
            } else if type == 2, usbActive {
                RM.bump("usbf_chunk")
                handleVideoDatagram(payload)
            }
        }
    }

    private func usbSend(json: [String: Any]) {
        guard let conn = usbConn, conn.state == .ready,
              let data = try? JSONSerialization.data(withJSONObject: json) else { return }
        usbSendFrame(type: 1, payload: data)
    }

    private func usbSendFrame(type: UInt8, payload: Data) {
        guard let conn = usbConn, conn.state == .ready else { return }
        var out = Data([type])
        withUnsafeBytes(of: UInt32(payload.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(payload)
        conn.send(content: out, completion: .contentProcessed { _ in })
    }

    @MainActor
    init(macEndpoint: NWEndpoint) {
        deviceName = UIDevice.current.name
        requestedSize = Self.initialSize()
        self.macEndpoint = macEndpoint
    }

    @MainActor
    func start() {
        RM.startAutoReport()
        q.async { [weak self] in
            guard let self, !self.shouldStayConnected else { return }
            self.shouldStayConnected = true
            self.reconnectAttempts = 0
            RLog.info("sess", "start fp=\(Session.fingerprint.prefix(8))…")
            self.installLifecycleObserver()
            self.startRRReporter()
            self.startBannerGuard()
            self.connectControl()
        }
    }

    /// B6: report reception quality every second -> Mac AIMD adjusts bitrate.
    private func startRRReporter() {
        guard rrTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.reportReception() }
        t.resume()
        rrTimer = t
    }

    private func resetVideoProgress() {
        reassembly.reset()
        lastDeliveredSeq = nil
        rrFrames = 0
        rrGaps = 0
        framesSinceBannerCheck = 0
    }

    private func reportReception(now: ContinuousClock.Instant = .now) {
        // A partial frame is evidence of a missed update. A quiet desktop
        // without an outstanding frame is healthy, even after hours.
        if shouldStayConnected && rendererReady && reassembly.stalled(at: now) {
            RM.bump("rx_partial_timeout")
            rrGaps += 1
            reassembly.reset()
            recoverRenderer()
        }
        defer { rrFrames = 0; rrGaps = 0 }
        guard shouldStayConnected, rrFrames > 0 || rrGaps > 0,
              usbActive || (controlReady && approvalTimeout == nil && wifiHelloSize == nil) else { return }
        sendLineNow(["t": "rr", "fps": rrFrames, "gaps": rrGaps])
    }

    /// Thread-safe: the actual teardown runs on q (conn state is q-private).
    func stop() {
        q.async { self.stopNow() }
    }

    /// Both terminal errors and manual exits must release the listener.
    private func stopNow() {
        cancelConnectionTimeout()
        cancelApprovalTimeout()
        cancelDisplayWait()
        shouldStayConnected = false
        resumeID = nil
        wifiHelloSize = nil
        usbHelloSize = nil
        resetVideoProgress()
        controlBuffer.removeAll()
        usbBuffer.removeAll()
        resetRenderer()
        reconnectWork?.cancel()
        rrTimer?.cancel(); rrTimer = nil
        usbWatchTimer?.cancel(); usbWatchTimer = nil
        usbProgressTimer?.cancel(); usbProgressTimer = nil
        bannerGuardTimer?.cancel(); bannerGuardTimer = nil
        if let o = lifecycleObserver {
            NotificationCenter.default.removeObserver(o)
            lifecycleObserver = nil
        }
        usbHelloAt = nil
        usbStartSentAt = nil
        usbStartResends = 0
        controlConn?.cancel(); controlConn = nil
        videoConn?.cancel(); videoConn = nil
        controlReady = false
        usbListener.stop()
        usbConn?.cancel(); usbConn = nil
        usbActive = false
        activeTransport = .wifi
        RLog.info("sess", "session stopped, USB port released")
    }

    // MARK: - Reconnect

    private func installLifecycleObserver() {
        guard lifecycleObserver == nil else { return }
        lifecycleObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.q.async {
                guard self.shouldStayConnected else { return }
                // Rebind before inspecting the control channel. It often still
                // reports ready when iPadOS has discarded the listening socket.
                self.usbListener.ensure(.foreground)
                guard !self.usbActive, self.controlConn?.state != .ready else { return }
                RLog.info("sess", "app became active → reconnect now (reset backoff)")
                self.reconnectAttempts = 0
                self.reconnectWork?.cancel()
                self.teardownConns()
                self.connectControl()
            }
        }
    }

    private func teardownConns() {
        cancelConnectionTimeout()
        cancelDisplayWait()
        cancelApprovalTimeout()
        controlConn?.cancel(); controlConn = nil
        videoConn?.cancel(); videoConn = nil
        controlReady = false
        controlBuffer.removeAll()
        resetVideoProgress()
        wifiHelloSize = nil
        resetRenderer()
    }

    private func handleDisconnect(_ reason: String) {
        // While USB has taken over, QUIC/control disconnects are expected cleanup and don't trigger a WiFi reconnect.
        if usbActive {
            RLog.debug("sess", "ignored disconnect(\(reason)) — USB active")
            return
        }
        guard shouldStayConnected else {
            onState?("已断开", false, nil)
            return
        }
        teardownConns()
        scheduleReconnect(reason: reason)
    }

    private func scheduleReconnect(reason: String) {
        reconnectAttempts += 1
        let delay = min(0.5 * pow(1.6, Double(reconnectAttempts - 1)), 10.0)
        // Repeated failures most likely mean the Mac service is off (service stopped / Mac restarted) — give clear guidance instead of "establishing secure connection…" forever.
        let msg: String
        if reconnectAttempts >= 4 {
            msg = "未连上 Mac（服务未启动？）——请确认 Mac 端 OmniDisplay 服务已开启；\(String(format: "%.0f", delay))s 后重试…"
        } else {
            msg = "连接断开（\(reason)），\(String(format: "%.1f", delay))s 后重连…"
        }
        onState?(msg, false, nil)
        RLog.warn("sess", "reconnect #\(reconnectAttempts) in \(String(format: "%.1f", delay))s — \(reason)")
        reconnectWork?.cancel()
        let wi = DispatchWorkItem { [weak self] in self?.connectControl() }
        reconnectWork = wi
        q.asyncAfter(deadline: .now() + delay, execute: wi)
    }

    private func markHealthy() {
        if reconnectAttempts != 0 {
            RLog.info("sess", "recovered after \(reconnectAttempts) attempts")
        }
        reconnectAttempts = 0
    }

    // MARK: - Control channel

    private func cancelConnectionTimeout() {
        connectionTimeout?.cancel()
        connectionTimeout = nil
    }

    private func awaitConnection(_ connection: NWConnection, video: Bool) {
        cancelConnectionTimeout()
        let timeout = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection, self.shouldStayConnected, !self.usbActive,
                  (video ? self.videoConn : self.controlConn) === connection else { return }
            self.handleDisconnect(video ? "视频通道连接超时" : "控制通道连接超时")
        }
        connectionTimeout = timeout
        q.asyncAfter(deadline: .now() + 10, execute: timeout)
    }

    private func connectControl() {
        guard shouldStayConnected, !usbActive else { return }
        reconnectWork = nil
        usbListener.ensure(.connect)
        onState?("建立安全连接…", false, nil)
        let attempt = UUID()
        controlAttempt = attempt
        observedMacFP = nil
        let tls = NWProtocolTLS.Options()
        let verify = Self.pinnedVerifyBlock(channel: "ctrl", pin: pin, onMismatch: { [weak self] fp in
            self?.identityChanged(fp, attempt: attempt, video: false)
        }, onObserve: { [weak self] fp in
            if self?.controlAttempt == attempt { self?.observedMacFP = fp }
        })
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, verify, q)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true   // disable Nagle for small touch packets, else +40ms latency
        let params = NWParameters(tls: tls, tcp: tcp)
        let conn = NWConnection(to: macEndpoint, using: params)
        controlConn = conn
        awaitConnection(conn, video: false)
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.controlConn === conn else { return }
            switch state {
            case .ready:
                guard !self.controlReady else { return }
                self.cancelConnectionTimeout()
                RLog.info("ctrl", "TCP+TLS connected \(conn.endpointString)")
                self.controlReady = true
                // Already on q. Deferring the handshake lets a USB takeover
                // route this connection's hello through the wrong tunnel.
                self.wifiHelloSize = self.requestedSize
                self.sendLineNow(self.helloMessage())
                self.waitForApproval(on: conn)
                self.receiveControlLoop()
                self.onState?("已连接，等待确认…", false, nil)
            case .failed(let e):
                RLog.error("ctrl", "failed: \(e)")
                self.handleDisconnect("控制通道")
            case .cancelled:
                if self.shouldStayConnected && self.reconnectWork == nil {
                    self.handleDisconnect("控制通道取消")
                }
            case .waiting(let e):
                if self.controlReady { self.handleDisconnect("控制通道中断") }
                RLog.warn("ctrl", "waiting: \(e)")
            default:
                break
            }
        }
        conn.start(queue: q)
    }

    // MARK: - Control channel (receive loop)

    private func receiveControlLoop() {
        guard let conn = controlConn else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, self.controlConn === conn else { return }
            if let d = data { self.handleControlData(d) }
            guard self.controlConn === conn else { return }
            if let e = error {
                RLog.error("ctrl", "recv error: \(e)")
                self.handleDisconnect("控制接收")
            } else if complete {
                // Peer closed cleanly (EOF): reconnect immediately instead of waiting for the QUIC timeout fallback.
                RLog.warn("ctrl", "peer closed (EOF)")
                self.handleDisconnect("对端关闭")
            } else {
                self.receiveControlLoop()
            }
        }
    }

    private func handleControlData(_ data: Data) {
        controlBuffer.append(data)
        // Line buffer cap: a peer that never sends a newline -> unbounded memory growth (boundary review fix 2026-11-03).
        if controlBuffer.count > 512 * 1024 {
            RLog.error("ctrl", "overlong line (\(controlBuffer.count)B) without newline -> treating connection as broken")
            controlBuffer.removeAll()
            handleDisconnect("控制数据异常")
            return
        }
        while let nl = controlBuffer.firstIndex(of: UInt8(ascii: "\n")) {
            let line = controlBuffer[controlBuffer.startIndex..<nl]
            controlBuffer.removeSubrange(controlBuffer.startIndex...nl)
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let t = obj["t"] as? String else { continue }
            handleControlMessage(t, obj)
            guard shouldStayConnected else { return }
        }
    }

    private func handleControlMessage(_ t: String, _ obj: [String: Any], fromUSB: Bool = false) {
        RM.bump("msg_\(t)")
        switch t {
        case "welcome":
            guard (obj["usb"] as? Bool ?? false) == fromUSB, fromUSB || !usbActive,
                  let fp = fromUSB ? pin : observedMacFP, pin == nil || pin == fp else { return }
            // Validate the video endpoint before persisting a first-use pin.
            let endpoint: (host: NWEndpoint.Host, port: UInt16, ticket: String)?
            if fromUSB {
                endpoint = nil
            } else {
                guard let port = obj["videoPort"] as? Int, let validPort = UInt16(exactly: port),
                      validPort != 0, let host = remoteHost(),
                      let ticket = obj["videoTicket"] as? String, UUID(uuidString: ticket) != nil else {
                    stopNow()
                    onState?("会话参数异常", false, "视频连接参数无效，请确认 Mac 和接收端版本一致。")
                    return
                }
                endpoint = (host, validPort, ticket)
            }
            cancelApprovalTimeout()
            let defaults = UserDefaults.standard
            if let tk = obj["token"] as? String, !tk.isEmpty {
                guard Self.credentials.write(tk, for: fp) else {
                    RLog.error("pair", "could not save credential")
                    onState?("无法保存配对", false, "请解锁设备后重试")
                    stopNow()
                    return
                }
                defaults.removeObject(forKey: Self.legacyToken)
            }
            resumeID = (obj["resumeID"] as? String).flatMap(UUID.init(uuidString:))
            defaults.set(fp, forKey: Self.pinKey(macEndpoint))
            if defaults.string(forKey: Self.legacyPin) == fp && defaults.string(forKey: Self.legacyToken) == nil {
                defaults.removeObject(forKey: Self.legacyPin)
            }
            displayConfig.videoPort = endpoint?.port ?? 0
            displayConfig.w = obj["w"] as? Int ?? 1920
            displayConfig.h = obj["h"] as? Int ?? 1080
            displayConfig.fps = obj["fps"] as? Int ?? 60
            let viaUSB = fromUSB
            RLog.info("ctrl", "welcome: \(viaUSB ? "USB mode" : "WiFi videoPort=\(displayConfig.videoPort)") \(displayConfig.w)x\(displayConfig.h)@\(displayConfig.fps)")
            let sentSize = viaUSB ? usbHelloSize : wifiHelloSize
            if viaUSB {
                usbHelloSize = nil
                usbHelloAt = nil
                cancelConnectionTimeout()
                reconnectWork?.cancel()
                reconnectWork = nil
                if usbActive && rendererReady { sendLineNow(["t": "releaseInputs"]) }
                cancelDisplayWait()
                resetRenderer()
                resetVideoProgress()
                usbActive = true
                activeTransport = .usb
                // USB can win while a reconnect is still waiting for TLS.
                // Detach it before cancellation so queued callbacks are stale.
                if !controlReady, let pending = controlConn {
                    controlConn = nil
                    pending.cancel()
                    RLog.info("ctrl", "USB took over before TLS was ready; cancelled pending control connection")
                }
                videoConn?.cancel()
                videoConn = nil
                startUSBWatchdog()
                startUSBProgressWatch()
                if let sentSize, sentSize != requestedSize {
                    usbHelloSize = requestedSize
                    usbHelloAt = Date()
                    usbSend(json: helloMessage())
                    return
                }
                // Video also goes over USB: start directly, no QUIC.
                onState?("USB 隧道就绪…", false, nil)
                usbStartSentAt = Date()
                usbStartResends = 0
                sendLineNow(["t": "start"])
                return
            }
            wifiHelloSize = nil
            if let sentSize, sentSize != requestedSize, let conn = controlConn {
                wifiHelloSize = requestedSize
                sendLineNow(helloMessage())
                waitForApproval(on: conn)
                return
            }
            if let endpoint {
                onState?("建立视频通道…", false, nil)
                connectVideo(host: endpoint.host, port: endpoint.port, ticket: endpoint.ticket)
            }
        case "streamError":
            guard fromUSB == usbActive else { return }
            let reason = ODP.StreamFailure(rawValue: obj["reason"] as? String ?? "")
            let text: String
            switch reason {
            case .capture: text = "Mac 无法采集画面。请检查屏幕录制权限，重新打开 Mac 应用后再连接。"
            case .encoder: text = "Mac 无法启动视频编码。请降低画质或帧率，重启服务后再连接。"
            case .display: text = "虚拟屏尚未就绪。请在 Mac 菜单栏查看服务状态，稍后重试。"
            case nil: text = "Mac 已停止传输画面。请检查 Mac 服务后重试。"
            }
            stopNow()
            onState?("串流中断", false, text)
        case ODP.approvalPending:
            // The original channel owns the decision. Retain the existing
            // approval deadline and never promote the duplicate on its own.
            guard !usbActive else { return }
            RLog.info("pair", "approval pending on another channel")
            if fromUSB { usbTeardownAndFallback() }
        case "denied":
            if fromUSB && !usbActive {
                // A real decision on the first USB hello must reach the UI.
                // A rejected upgrade must leave an existing Wi-Fi stream alone.
                if videoConn != nil { usbTeardownAndFallback(); return }
            } else if fromUSB != usbActive { return }
            let reason = obj["reason"] as? String ?? "rejected"
            let text: String
            switch reason {
            case "blacklisted": text = "这台设备已被 Mac 永久拒绝。"
            case "busy": text = "Mac 正在为另一台设备提供画面，请先断开那台设备。"
            case "storage": text = "Mac 无法读取或保存配对。请检查钥匙串状态后重试。"
            case "invalid": text = "连接参数无效。请确认 Mac 和接收端使用同一版本。"
            default: text = "Mac 未允许本次连接。请重新连接并在 Mac 上确认。"
            }
            RLog.warn("pair", "denied by Mac (\(reason))")
            stopNow()
            onState?("连接失败", false, text)
        default:
            RLog.debug("ctrl", "msg t=\(t)")
        }
    }

    private func remoteHost() -> NWEndpoint.Host? {
        guard let path = controlConn?.currentPath,
              let remote = path.remoteEndpoint,
              case let .hostPort(host, _) = remote else { return nil }
        return host
    }

    /// Direct-send path: only for callers already on q (handshake/watchdog/rr and other zero-hop low-latency paths).
    private func sendLineNow(_ obj: [String: Any]) {
        // Routing: when USB has taken over, go through the USB tunnel — but liveness must be
        // probed (usbActive can be out of sync with the real connection: if teardown didn't
        // fire after USB dropped, messages go into a dead channel and the Mac never gets start).
        if activeTransport == .usb {
            if let conn = usbConn, conn.state == .ready {
                usbSend(json: obj)
                return
            }
            // USB is actually dead -> immediately fall back to WiFi.
            RLog.warn("sess", "USB channel liveness failed -> routing falls back to WiFi")
            usbTeardownAndFallback()
            return
        }
        guard let conn = controlConn, conn.state == .ready,
              let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        conn.send(content: d + Data("\n".utf8), completion: .contentProcessed { _ in })
    }

    // MARK: - Video channel (QUIC datagram)

    private func connectVideo(host: NWEndpoint.Host, port: UInt16, ticket: String) {
        guard let pin else { return }
        cancelDisplayWait()
        if videoConn != nil {
            if rendererReady { sendLineNow(["t": "releaseInputs"]) }
            resetRenderer()
            resetVideoProgress()
        }
        videoConn?.cancel()
        let params = NWParameters.quicDatagram(alpn: ["omnidisplay-video"])
        if let quic = params.defaultProtocolStack.transportProtocol as? NWProtocolQUIC.Options {
            let attempt = UUID()
            videoAttempt = attempt
            let verify = Self.pinnedVerifyBlock(channel: "video", pin: pin, onMismatch: { [weak self] fp in
                self?.identityChanged(fp, attempt: attempt, video: true)
            })
            sec_protocol_options_set_verify_block(quic.securityProtocolOptions, verify, q)
            quic.maxDatagramFrameSize = 1200
        }
        let conn = NWConnection(host: host, port: NWEndpoint.Port(rawValue: port)!, using: params)
        videoConn = conn
        awaitConnection(conn, video: true)
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.videoConn === conn else { return }
            switch state {
            case .ready:
                guard self.connectionTimeout != nil else { return }
                self.cancelConnectionTimeout()
                RLog.info("video", "QUIC connected to \(host):\(port) — sending start")
                // Retransmit the short ticket because QUIC datagrams are unreliable.
                for delay in [0, 100, 300] {
                    self.q.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self, weak conn] in
                        guard let self, let conn, self.videoConn === conn else { return }
                        conn.send(content: Data(ticket.utf8), contentContext: .defaultMessage,
                                  isComplete: true, completion: .contentProcessed { _ in })
                    }
                }
                self.onState?("视频通道就绪，请求开始…", false, nil)
                self.sendLineNow(["t": "start"])
                self.awaitDisplay()
                self.receiveVideoLoop()
            case .failed(let e):
                RLog.error("video", "QUIC failed: \(e)")
                self.handleDisconnect("视频通道")
            case .waiting(let e):
                if self.connectionTimeout == nil { self.handleDisconnect("视频通道中断") }
                RLog.warn("video", "QUIC waiting: \(e)")
            default:
                break
            }
        }
        conn.start(queue: q)
    }

    private func receiveVideoLoop() {
        guard let conn = videoConn else { return }
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.videoConn === conn else { return }
            if let d = data {
                RM.bump("rx_pkt")
                RM.bump("rx_pkt_bytes", d.count)
                self.handleVideoDatagram(d)
            }
            if let e = error {
                RLog.error("video", "recv error: \(e)")
                self.handleDisconnect("视频接收")
            } else {
                self.receiveVideoLoop()
            }
        }
    }

    private func handleVideoDatagram(_ d: Data) {
        guard let chunk = ODP.parseChunk(d) else {
            RM.bump("rx_badpkt")
            return
        }
        if chunk.header.type == 2 {
            // config: SPS/PPS
            if let cfg = ODP.parseConfigPayload(chunk.payload) {
                RM.bump("rx_cfg")
                RLog.info("video", "config received sps=\(cfg.sps.map { $0.count }) pps=\(cfg.pps.map { $0.count })")
                deliver(.config(cfg.sps, cfg.pps))
            } else {
                RM.bump("rx_cfg_bad")
                RLog.error("video", "config payload parse FAILED (len=\(chunk.payload.count))")
            }
            return
        }
        let entry = chunk.header
        let seq = entry.frameSeq
        if let lastDeliveredSeq, !FrameAssembler.follows(seq, lastDeliveredSeq) {
            RM.bump("rx_late")
            return
        }
        let full: Data
        switch reassembly.append(entry, payload: chunk.payload) {
        case .pending, .duplicate: return
        case .invalid:
            RM.bump("rx_badpkt")
            return
        case .overflow:
            RM.bump("rx_reasm_overflow")
            reassembly.reset()
            if rendererReady { recoverRenderer() }
            return
        case .complete(let frame): full = frame
        }
        RM.bump("rx_frame")
        RM.bump("rx_frame_bytes", full.count)
        rrFrames += 1
        if usbStartSentAt != nil { awaitDisplay() }
        usbStartSentAt = nil
        usbStartResends = 0
        if let previous = lastDeliveredSeq, seq &- previous > 1 {
            RM.bump("rx_missing", Int(seq &- previous) - 1)
            RM.bump("rx_gap")
            rrGaps += 1
            RLog.warn("video", "frame gap: got \(seq) after \(previous) (loss/reorder)")
            if rendererReady && !entry.isKeyframe { requestKeyframeNow() }
        }
        lastDeliveredSeq = seq
        deliver(.frame(full, entry.isKeyframe))
        guard rendererReady else { return }
        framesSinceBannerCheck += 1
        if !isShowing || entry.isKeyframe {
            isShowing = true
            onState?("正在显示…", true, nil)
        }
    }

    // MARK: - Input (called by DisplayView)

    /// A ready socket may still be waiting for approval. Drop early events
    /// on the session queue so they never reach a newly opened desktop.
    /// Only the current renderer can open the input gate.
    private func sendUserInput(_ message: [String: any Sendable], metric: String) {
        q.async {
            guard self.shouldStayConnected, self.rendererReady else { return }
            RM.bump(metric)
            self.sendLineNow(message)
        }
    }

    func sendInput(kind: String, x: Double? = nil, y: Double? = nil, dx: Double? = nil, dy: Double? = nil) {
        var obj: [String: any Sendable] = ["t": "input", "kind": kind]
        if let x = x { obj["x"] = x }
        if let y = y { obj["y"] = y }
        if let dx = dx { obj["dx"] = dx }
        if let dy = dy { obj["dy"] = dy }
        sendUserInput(obj, metric: "in_\(kind)")
    }

    /// External keyboard key passthrough (UIKeyboardHIDUsage matches USB HID codes; flags share the CGEventFlags source).
    func sendKey(hidCode: Int, flags: Int, down: Bool) {
        sendUserInput(["t": "input", "kind": "key", "code": hidCode, "flags": flags, "down": down],
                      metric: down ? "in_keyDown" : "in_keyUp")
    }

    /// Pencil events (B3): pressure ∈ [0,1], tilt ∈ [-1,1].
    func sendPencil(kind: String, x: Double, y: Double, pressure: Double, tiltX: Double, tiltY: Double) {
        sendUserInput(["t": "input", "kind": kind, "x": x, "y": y,
                       "pressure": pressure, "tiltX": tiltX, "tiltY": tiltY],
                      metric: "in_\(kind)")
    }

    func requestKeyframe(for id: UUID) {
        q.async {
            guard self.shouldStayConnected, self.renderID == id, self.displayTimeout == nil else { return }
            self.requestKeyframeNow()
        }
    }

    private func requestKeyframeNow() {
        guard Date().timeIntervalSince(lastKeyframeReq) > 0.4 else { return }
        lastKeyframeReq = Date()
        RM.bump("kf_req")
        sendLineNow(["t": "keyframe"])
    }
}
