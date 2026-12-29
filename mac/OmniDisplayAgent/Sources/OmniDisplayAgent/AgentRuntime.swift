// AgentRuntime.swift — Agent core assembly (refactored from top-level code in main.swift)
// Shared by App and CLI: owns the full pipeline virtual display → SCK → VT → transport,
// plus control-message handling. main.swift (CLI) and OmniDisplayApp (menu bar app) each
// hold an instance of this class.

import Foundation
import CoreGraphics
import Network
import os

/// msgQueue serializes runtime state, including callback registration and teardown.
/// Encoder output uses only the lock-protected metrics and transport endpoints
/// captured at startup. It never waits on msgQueue, even while stopping capture.
final class AgentRuntime: @unchecked Sendable {

    struct Options {
        var w = 1920, h = 1440, fps = 60
        var bitrate = 12_000_000
        var maxBitrate = 12_000_000
        var minBitrate = 1_500_000
        /// Test mode: disables USB polling (isolates real-device interference; smoke tests
        /// exercise the pure WiFi protocol chain).
        var usbEnabled = true
    }

    // Components
    private let encoder = VideoEncoder()
    private var capture: CaptureEngine?
    private let injector = InputInjector()
    private let usb = USBTransport()
    private let pairing: PairingManager
    private var sender: VideoSender?
    private var control: ControlServer?

    private var vd: VDHandle?
    private var streaming = false
    private var opts: Options

    // MARK: - Frame adaptation (letterbox full-frame mode, user decision 2026-11-03)
    // Stream size = actual VD size; devices with a different aspect ratio get automatic
    // black bars via the receiver's resizeAspect to show the complete desktop.

    /// Actual VD size (initial = startup parameters; when the user changes the VD
    /// resolution in System Settings > Displays, the stats poll discovers it and updates,
    /// and the streaming pipeline re-adapts — the stream size is never hardcoded at
    /// startup).
    private var vdW: Int
    private var vdH: Int

    private let log = AgentLog.shared
    private let M = Metrics.shared

    /// Stream output size = full VD frame (letterbox mode: the receiver's resizeAspect
    /// adds black bars to show the complete desktop; touch mapping is normalized by the
    /// receiver against the video rect).
    private var streamW: Int { vdW }
    private var streamH: Int { vdH }

    private let msgQueue = DispatchQueue(label: "omnidisplay.msg")
    // Preserve hello ordering within this runtime. A suspended system prompt
    // from a stopped service must not own the next runtime's queue.
    private let pairingIO = DispatchQueue(label: "omnidisplay.pairing.io")

    enum StreamState: Equatable {
        case idle, starting, streaming, failed(ODP.StreamFailure)
    }

    /// Installed together before any listener starts. The menu app forwards
    /// these snapshots to the main actor and checks the runtime generation.
    struct Callbacks: Sendable {
        var onVDResize: (@Sendable (_ w: Int, _ h: Int) -> Void)?
        var onStreamState: (@Sendable (StreamState) -> Void)?
        var onStats: (@Sendable (_ stats: [String: Int]) -> Void)?
        var onClient: (@Sendable (_ client: (name: String, fp: String)?) -> Void)?
    }

    private var callbacks = Callbacks()
    private var client: (name: String, fp: String)?
    // msgQueue owns the authorized routes. A socket becoming ready conveys no rights.
    private var activeVerification: PairingManager.Verification?
    // USB and its standby TLS socket can disappear together. Stop capture
    // immediately, but let the same receiver session resume across the gap.
    private struct Handoff {
        let id: UUID
        let fingerprint: String
        let verification: PairingManager.Verification
        let deadline: ContinuousClock.Instant
    }
    private var activeResumeID: UUID?
    private var handoff: Handoff?
    private static let handoffSeconds = 15

    private func saveHandoff() {
        guard streaming, !stopped, let id = activeResumeID, let fp = client?.fp,
              let verification = activeVerification else { return }
        handoff = Handoff(id: id, fingerprint: fp, verification: verification,
                           deadline: .now + .seconds(Self.handoffSeconds))
        msgQueue.asyncAfter(deadline: .now() + .seconds(Self.handoffSeconds)) { [weak self] in
            guard self?.handoff?.id == id else { return }
            self?.handoff = nil
        }
    }

    private func resumeVerification(id: UUID?, fp: String, token: String,
                                    now: ContinuousClock.Instant = .now) -> PairingManager.Verification? {
        guard !stopped, client == nil, let id, let pending = handoff,
              pending.id == id, now < pending.deadline, pending.fingerprint == fp,
              pairing.matches(pending.verification, fingerprint: fp, token: token) else { return nil }
        return pending.verification
    }

    private var activeWiFi: NWConnection?
    private var activeUSB: UUID?
    private var stopped = false
    private var videoDeadline: DispatchWorkItem?

    // A standby TLS connection can outlive both video paths. Give QUIC time
    // to present its ticket after a handoff, even if start arrived first.
    // All transitions and the deadline run on msgQueue.
    private func cancelVideoDeadline() {
        videoDeadline?.cancel()
        videoDeadline = nil
    }

    private func updateVideoDeadline() {
        guard streaming, activeUSB == nil, let conn = activeWiFi, sender?.hasClient != true else {
            cancelVideoDeadline()
            return
        }
        guard videoDeadline == nil else { return }
        let expiry = DispatchWorkItem { [weak self, weak conn] in
            guard let self, let conn, self.activeWiFi === conn else { return }
            self.videoDeadline = nil
            guard self.streaming, self.activeUSB == nil, self.sender?.hasClient != true else { return }
            self.log.warn("pipe", "no video receiver for 5s; closing stale control connection")
            self.wifiDisconnected(conn)
            conn.cancel()
        }
        videoDeadline = expiry
        msgQueue.asyncAfter(deadline: .now() + 5, execute: expiry)
    }

    private func usbDisconnected(_ id: UUID) {
        pairing.cancelApprovals(for: .usb(id))
        guard activeUSB == id else { return }
        activeUSB = nil
        injector.releasePressedInputs()
        finishIfDisconnected()
        updateVideoDeadline()
    }

    private func wifiDisconnected(_ conn: NWConnection) {
        pairing.cancelApprovals(for: .wifi(ObjectIdentifier(conn)))
        guard activeWiFi === conn else { return }
        cancelVideoDeadline()
        if activeUSB == nil { injector.releasePressedInputs() }
        activeWiFi = nil
        sender?.revoke()
        finishIfDisconnected()
    }

    private func finishIfDisconnected() {
        guard activeWiFi == nil, activeUSB == nil else { return }
        saveHandoff()
        activeResumeID = nil
        activeVerification = nil
        pendingStart = false
        stopStreaming()
        reportClient(nil)
    }

    private func reportClient(_ c: (name: String, fp: String)?) {
        guard client?.fp != c?.fp || client?.name != c?.name else { return }
        client = c
        callbacks.onClient?(c)
    }
    /// Idle stats throttle counter (when not streaming, one log line per 5s instead of 1s).
    private var idleStatsCounter = 0
    private var statsTimer: DispatchSourceTimer?

    // Counters, adaptation and display changes share one serial owner.
    // Only the value snapshot passed to onStats crosses to the UI.
    private func startStatsLoop() {
        dispatchPrecondition(condition: .onQueue(msgQueue))
        guard statsTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: msgQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.reportStats() }
        statsTimer = timer
        timer.resume()
    }

    private func reportStats() {
        dispatchPrecondition(condition: .onQueue(msgQueue))
        guard !stopped else { return }
        let m = M.drain()
        func f(_ k: String) -> Int { m[k] ?? 0 }
        let encOut = f("enc_out")
        let usbReady = usb.isAuthorized
        let quicReady = sender?.hasClient == true
        let rightDown = f("in_rdown"), rightUp = f("in_rup")
        lastEncPerSec = encOut
        // Throttle when idle: not streaming → log every 5s (saves disk I/O + CPU; was
        // writing every second).
        idleStatsCounter += 1
        let isIdle = !streaming && encOut == 0 && f("cap_frame") == 0
        if isIdle && rightDown == 0 && rightUp == 0 && idleStatsCounter % 5 != 0 { return }
        // Log line (diagnostic chain unchanged)
        var parts: [String] = []
        parts.append("state=\(streaming ? "STREAM" : "idle")")
        parts.append("cap=\(f("cap_frame"))")
        parts.append("enc=\(encOut) key=\(f("enc_key"))")
        parts.append(String(format: "mbps=%.1f", Double(f("enc_bytes")) * 8 / 1_000_000))
        parts.append("quicClient=\(quicReady ? 1 : 0) usb=\(usbReady ? 1 : 0)")
        parts.append("inMove=\(f("in_move")) inDown=\(f("in_down")) inUp=\(f("in_up")) inScroll=\(f("in_scroll"))")
        parts.append("inRDown=\(rightDown) inRUp=\(rightUp)")
        parts.append("inGesture=\(f("in_gesture")) inKey=\(f("in_key")) inPencil=\(f("in_p_move"))")
        parts.append("kfReq=\(f("keyframe_req")) rr=\(f("rr_rx"))")
        log.info("stats", parts.joined(separator: " "))
        // The user changed the VD resolution in System Settings > Displays → the
        // pipeline re-adapts to the new size (capture/encoder/crop/injection target
        // all follow; transparent to the client — the new size applies from the next
        // keyframe).
        if let vd = vd, vd.isAlive {
            let b = CGDisplayBounds(vd.displayID)
            // Sanity guard: transient values can be read mid-mode-switch; reject
            // absurd sizes to prevent spurious pipeline restarts.
            if Int(b.width) != vdW || Int(b.height) != vdH,
               b.width >= 640, b.height >= 480 {
                let nw = Int(b.width), nh = Int(b.height)
                log.info("vd", "VD actual size \(nw)x\(nh) differs from configured \(vdW)x\(vdH) (system resolution change / adopted a different-size VD) -> re-adapting to actual size\(streaming ? " (restarting stream pipeline)" : " (applies when streaming starts)")")
                vdW = nw
                vdH = nh
                if streaming {
                    stopStreaming()
                    startStreaming()
                }
            }
        }
        // UI hook
        callbacks.onStats?([
            "fps": f("enc_out"),
            "cap": f("cap_frame"),
            "keyframes": f("enc_key"),
            "kbps": f("enc_bytes") / 125,
            "usb": usbReady ? 1 : 0,
            "quic": quicReady ? 1 : 0,
            "in": f("in_move") + f("in_down") + f("in_up") + f("in_scroll") + rightDown + rightUp,
            "gaps": f("rr_rx"),
        ])
    }

    init(options: Options, pairing: PairingManager, vd: VDHandle? = nil) {
        self.opts = options
        self.pairing = pairing
        self.injectedVD = vd
        self.vdW = options.w
        self.vdH = options.h
        // CLI self-manages: not needed when the App injects a VDHandle (the virtual
        // display lifecycle belongs to AppModel/VDService).
        self.vdService = (vd == nil) ? VDService() : nil
    }

    /// Externally injected virtual display handle (held at App process level, reused
    /// across service stop/start; CLI passes nil and takes the helper self-managed path).
    private let injectedVD: VDHandle?
    /// Virtual display service self-managed on the CLI path (helper-process
    /// architecture: see VDService.swift).
    private let vdService: VDService?

    // MARK: - Lifecycle

    enum StartupFailure: Error, Equatable {
        case incompleteIdentity, identity, videoListener, controlListener

        var guidance: String {
            switch self {
            case .incompleteIdentity: return "证书或密钥缺失。请从备份一起恢复原证书和密钥，再重试。"
            case .identity: return "无法载入本机证书。请检查钥匙串及应用支持目录权限，再重试。"
            case .videoListener: return "无法启动视频监听。请检查网络状态和 UDP 限制，再重试。"
            case .controlListener: return "无法启动控制监听。请检查本地网络权限及 Bonjour 服务，再重试。"
            }
        }
    }

    struct StartupOperations {
        var identity: () throws -> SecIdentity = AgentIdentity.make
        var video: (VideoSender) throws -> UInt16 = { try $0.start() }
        var control: (ControlServer) throws -> UInt16 = { try $0.start() }
    }

    func start(callbacks: Callbacks = .init(), using operations: StartupOperations = .init()) -> Result<Void, StartupFailure> {
        msgQueue.sync {
            precondition(!stopped && control == nil, "Use a fresh runtime for each service session")
            self.callbacks = callbacks
            return startLocked(using: operations)
        }
    }

    private func startLocked(using operations: StartupOperations) -> Result<Void, StartupFailure> {
        let identity: SecIdentity
        do {
            identity = try operations.identity()
            let fp = AgentIdentity.fingerprintHex(identity) ?? "?"
            log.info("ident", "TLS identity ready fp=\(fp.prefix(16))… (persistent; receivers pin it)")
        } catch {
            log.error("ident", "FATAL \(error)")
            if case IdentityError.incompleteIdentity = error { return .failure(.incompleteIdentity) }
            return .failure(.identity)
        }

        // Video channel (QUIC/WiFi)
        let sender = VideoSender(identity: identity, onConnected: { [weak self] in
            self?.msgQueue.async { [weak self] in
                guard let self, self.streaming, self.activeWiFi != nil else { return }
                self.updateVideoDeadline()
                self.encoder.forceKeyframeNow()
            }
        }, onLost: { [weak self] in
            self?.msgQueue.async { [weak self] in self?.updateVideoDeadline() }
        })
        do {
            _ = try operations.video(sender)
            log.info("video", "QUIC datagram listener udp:\(sender.port)")
        } catch {
            log.error("video", "FATAL \(error)")
            sender.stop()
            return .failure(.videoListener)
        }
        self.sender = sender

        // Control channel
        let config = ControlServer.Config(identity: identity)
        let control = ControlServer(config: config, onState: { [weak self] conn, state, count in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.log.info("ctrl", "client connected \(conn.endpointString) (total \(count))")
            case .failed:
                self.log.warn("ctrl", "client gone \(conn.endpointString)")
                self.msgQueue.async { self.wifiDisconnected(conn) }
            default: break
            }
        }, onMessage: { [weak self] conn, fields in
            let msg = Self.controlFields(fields)
            guard let self = self else { return }
            self.msgQueue.async {
                self.handleClientMessage(msg, conn: conn) { reply in
                    if let data = try? JSONSerialization.data(withJSONObject: reply) {
                        conn.send(content: data + Data("\n".utf8), completion: .contentProcessed { _ in })
                    }
                }
            }
        })
        do {
            let port = try operations.control(control)
            log.info("ctrl", "TCP+TLS listener tcp:\(port) bonjour=\(config.serviceType) name=\"\(config.bonjourName)\"")
        } catch {
            log.error("ctrl", "FATAL \(error)")
            control.stop()
            sender.stop()
            self.sender = nil
            return .failure(.controlListener)
        }
        self.control = control

        // USB tunnel
        var usbCallbacks = USBTransport.Callbacks()
        usbCallbacks.onLost = { [weak self] id, _ in
            self?.msgQueue.async { [weak self] in self?.usbDisconnected(id) }
        }
        usbCallbacks.onChallenge = { nonce in USBIdentity.proof(identity: identity, nonce: nonce) }
        usbCallbacks.onMessage = { [weak self] id, fields in
            let msg = Self.controlFields(fields)
            self?.msgQueue.async { [weak self] in
                guard let self, !self.stopped, self.usb.current == id else { return }
                self.handleClientMessage(msg, tunnel: id) { [weak self] response in
                    self?.usb.sendJSON(json: response, to: id)
                }
            }
        }
        if opts.usbEnabled {
            usb.startPolling(callbacks: usbCallbacks)
        } else {
            log.info("usb", "USB polling disabled (--no-usb test mode)")
        }

        // Video send routing
        encoder.onConfig = { [weak self, sender] sps, pps in
            guard let self = self else { return }
            guard let payload = ODP.makeConfigPayload(sps: sps, pps: pps) else {
                self.M.bump("cfg_invalid")
                return
            }
            self.M.bump("cfg_send")
            self.sendVideo(via: sender, chunks: ODP.makeChunks(type: 2, keyframe: true, frameSeq: 0, payload: payload))
        }
        encoder.onFrame = { [weak self, sender] frame in
            guard let self = self else { return }
            self.M.bump("enc_out")
            self.M.bump("enc_bytes", frame.data.count)
            if frame.keyframe { self.M.bump("enc_key") }
            self.sendVideo(via: sender, chunks: ODP.makeChunks(type: 1, keyframe: frame.keyframe,
                                                  frameSeq: frame.seq, payload: frame.data))
        }

        // Virtual display (helper-process architecture): the App injects the handle
        // (reused across service stop/start); the CLI has VDService spawn the helper
        // asynchronously.
        if let vd = injectedVD {
            self.vd = vd
            log.info("pipe", "reusing virtual display id=\(vd.displayID) (helper pid=\(vd.pid))")
        } else if let svc = vdService {
            log.info("pipe", "virtual display held by helper process; spawning asynchronously (retries with a new process on failure)...")
            svc.ensure(w: opts.w, h: opts.h) { [weak self] handle in
                guard let self = self else { return }
                self.msgQueue.async {
                    guard !self.stopped else { return }
                    guard let h = handle else {
                        if self.pendingStart { self.streamFailed(.display) }
                        self.log.error("pipe", "virtual display unavailable right now (cooldown, lock, or retries exhausted — see vd/vdsnap logs) — streaming waits for the next start; the rest of the service continues")
                        return
                    }
                    self.vd = h
                    if self.pendingStart { self.pendingStart = false; self.startStreaming() }
                }
            }
        }
        startStatsLoop()
        return .success(())
    }

    /// Stop the agent. App path: only dereference (the virtual display lifecycle belongs
    /// to AppModel's VDService); CLI path: stopping the service = unregistering the
    /// virtual display (helper exits, acceptance criterion 1). msgQueue.sync: tear down
    /// the pipeline only after excluding in-flight message handling (hello/start/input).
    @discardableResult
    func stop() -> Bool {
        msgQueue.sync {
            stopped = true
            pairing.cancelApprovals()
            handoff = nil
            activeResumeID = nil
            activeVerification = nil
            activeWiFi = nil
            activeUSB = nil
            pendingStart = false
            stopStreaming()
            control?.stop()
            usb.stop()
            sender?.stop()
            statsTimer?.cancel()
            statsTimer = nil
            vd = nil
        }
        if let svc = vdService {
            let finished = DispatchSemaphore(value: 0)
            let success = OSAllocatedUnfairLock(initialState: false)
            svc.shutdown(sweep: false) { confirmed in
                success.withLock { $0 = confirmed }
                finished.signal()
            }
            guard finished.wait(timeout: .now() + 10) == .success,
                  success.withLock({ $0 }) else {
                log.error("pipe", "virtual display shutdown not confirmed")
                return false
            }
        }
        log.info("pipe", "agent stopped")
        return true
    }

    // MARK: - Video send routing

    private func sendVideo(via sender: VideoSender, chunks: [Data]) {
        guard !chunks.isEmpty else { M.bump("enc_invalid_frame"); return }
        if usb.isAuthorized {
            usb.sendVideo(chunks: chunks)
        } else {
            sender.send(chunks: chunks)
        }
    }

    // MARK: - Client messages (shared by WiFi/USB; all serialized through msgQueue)

    // Control commands consume scalar JSON fields only. Copy those fields
    // before crossing from the socket queue to the session queue.
    private static func controlFields(_ object: [String: Any]) -> [String: any Sendable] {
        object.compactMapValues { value -> (any Sendable)? in
            if let text = value as? String { return text }
            return value as? NSNumber
        }
    }

    // Keep this list aligned with the permissions shown during pairing.
    static let allowedInputKinds: Set<String> = [
        "move", "down", "up", "rdown", "rup", "scroll", "p_down", "p_move", "p_up"
    ]

    private func handleClientMessage(_ msg: [String: Any], conn: NWConnection? = nil, tunnel: UUID? = nil,
                                     reply: @escaping @Sendable ([String: Any]) -> Void) {
        guard !stopped, let t = msg["t"] as? String else { return }
        let viaUSB = tunnel != nil
        let authorized = viaUSB ? (activeUSB == tunnel && usb.isAuthorized) : (conn != nil && activeWiFi === conn)
        guard authorized || t == "hello" || t == "ping" || t == "pong" else {
            Metrics.shared.bump("sec_rejected")
            return
        }
        // During handoff, an already queued command on the standby route
        // must not stop the new stream or reconfigure its encoder.
        if activeUSB != nil && !viaUSB && t != "hello" { return }
        Metrics.shared.bump("msg_\(t)")
        switch t {
        case "hello":
            let dev = msg["dev"] as? String ?? "?"
            let fp = msg["fp"] as? String ?? ""
            let token = msg["token"] as? String ?? ""
            let wantW = msg["wantW"] as? Int ?? 0
            let wantH = msg["wantH"] as? Int ?? 0
            guard msg["proto"] as? Int == ODP.protoVersion,
                  !fp.isEmpty, fp.utf8.count <= 128, dev.utf8.count <= 256,
                  !fp.contains(where: { $0.isNewline }), !dev.contains(where: { $0.isNewline }),
                  (320...4096).contains(wantW), (320...4096).contains(wantH),
                  wantW.isMultiple(of: 2), wantH.isMultiple(of: 2) else {
                reply(["t": "denied", "reason": "invalid"])
                return
            }
            log.info("ctrl", "hello from \"\(dev)\" via=\(viaUSB ? "USB" : "WiFi") fp=\(fp.prefix(8))… want=\(wantW)x\(wantH)")
            let resumeID = (msg["resumeID"] as? String).flatMap(UUID.init(uuidString:))
            processHello(fp: fp, token: token, name: dev, width: wantW, height: wantH, resumeID: resumeID,
                         conn: conn, tunnel: tunnel, authorized: authorized, reply: reply)

        case "start":
            log.info("ctrl", "start request")
            startStreaming()
        case "stop":
            pendingStart = false
            stopStreaming()
        case "releaseInputs":
            guard streaming else { return }
            injector.releasePressedInputs()
        case "keyframe":
            Metrics.shared.bump("keyframe_req")
            encoder.forceKeyframeNow()   // immediate: with a static screen the flag type would wait forever for the next frame
        case "rr":
            // B6: reception quality report → adaptive bitrate
            adaptBitrate(report: msg)
        case "input":
            guard streaming else { return }
            guard let kind = msg["kind"] as? String,
                  Self.allowedInputKinds.contains(kind) else { return }
            Metrics.shared.bump("in_\(kind)")
            injector.handle(kind: kind,
                            x: msg["x"] as? Double, y: msg["y"] as? Double,
                            dx: msg["dx"] as? Double, dy: msg["dy"] as? Double,
                            press: msg["press"] as? Bool,
                            code: msg["code"] as? Int,
                            flags: msg["flags"] as? Int,
                            down: msg["down"] as? Bool,
                            pressure: msg["pressure"] as? Double,
                            tiltX: msg["tiltX"] as? Double,
                            tiltY: msg["tiltY"] as? Double)
        case "ping":
            break
        case "pong":
            break   // USB heartbeat reply (consumed by the Mac read-liveness watchdog; nothing to do)
        default:
            log.debug("ctrl", "unknown msg t=\(t)")
        }
    }

    // Ownership can change while a pairing dialog is open. Respond to a
    // live requester exactly once, without persisting an obsolete decision.
    private func canProceedWithHello(fp: String, connected: Bool, reply: ([String: Any]) -> Void) -> Bool {
        guard !stopped, connected else { return false }
        guard client == nil || client?.fp == fp else {
            reply(["t": "denied", "reason": "busy"])
            return false
        }
        return true
    }

    private func processHello(fp: String, token: String, name: String, width: Int, height: Int,
                              resumeID: UUID?,
                              conn: NWConnection?, tunnel: UUID?, authorized: Bool,
                              reply: @escaping @Sendable ([String: Any]) -> Void) {
        // Do not replace an active device on the strength of a claimed identifier.
        let revision = pairing.revision(fp)
        @Sendable func isCurrent() -> Bool {
            guard self.pairing.revision(fp) == revision else { return false }
            let connected = conn.map { control?.contains($0) == true } ?? (tunnel != nil && usb.current == tunnel)
            return canProceedWithHello(fp: fp, connected: connected, reply: reply)
        }
        @Sendable func accept(_ credential: String, verified: PairingManager.Verification? = nil) {
            guard isCurrent() else { return }
            var welcome: [String: Any] = [
                "t": "welcome", "proto": ODP.protoVersion, "paired": true,
                "w": streamW, "h": streamH, "fps": opts.fps, "codec": "h264"
            ]
            if let tunnel {
                guard usb.authorize(tunnel) else { return }
                if activeUSB != tunnel { injector.releasePressedInputs() }
                activeUSB = tunnel
                welcome["usb"] = true
                welcome["videoPort"] = 0
                log.info("usb", "USB tunnel authorized")
            } else if let conn, let sender {
                guard control?.authorize(conn, fingerprint: fp) == true else { return }
                if activeWiFi !== conn {
                    cancelVideoDeadline()
                    if activeUSB == nil { injector.releasePressedInputs() }
                }
                activeWiFi = conn
                welcome["videoPort"] = Int(sender.port)
                welcome["videoTicket"] = sender.issueTicket()
            } else { return }
            updateVideoDeadline()
            if !credential.isEmpty { welcome["token"] = credential }
            // Publish only after the transport is authorized. A resize on an
            // existing route must not erase the verification for its peer.
            handoff = nil
            if !authorized {
                if verified == nil || verified != activeVerification { activeResumeID = nil }
                activeVerification = verified
                if verified != nil, activeResumeID == nil { activeResumeID = UUID() }
            }
            if let activeResumeID { welcome["resumeID"] = activeResumeID.uuidString }
            reportClient((name, fp))
            let aspect = Double(width) / Double(height)
            if width >= height, abs(Double(vdW) / Double(vdH) - aspect) > 0.05 * aspect {
                callbacks.onVDResize?(width, height)
            }
            reply(welcome)
        }
        guard isCurrent() else { return }
        if authorized { accept(""); return }
        if let verified = resumeVerification(id: resumeID, fp: fp, token: token) {
            accept("", verified: verified)
            log.info("pair", "verified short handoff after transport loss")
            return
        }
        pairing.verify(fingerprint: fp, token: token, name: name, on: msgQueue, worker: pairingIO,
                       current: isCurrent, active: { self.activeVerification }) { verdict in
            switch verdict {
            case .trusted(let verification): accept("", verified: verification)
            case .denied: reply(["t": "denied", "reason": "blacklisted"])
            case .storageUnavailable: reply(["t": "denied", "reason": "storage"])
            case .needsApproval:
                let owner: PairingManager.ApprovalOwner
                if let tunnel { owner = .usb(tunnel) }
                else if let conn { owner = .wifi(ObjectIdentifier(conn)) }
                else { return }
                self.pairing.requestApproval(fingerprint: fp, name: name, owner: owner) { result in
                    self.msgQueue.async {
                        guard isCurrent() else { return }
                        switch result {
                        case .trust:
                            self.pairing.remember(fingerprint: fp, name: name, on: self.msgQueue,
                                                  worker: self.pairingIO, current: isCurrent) { grant in
                                guard let grant else {
                                    self.log.error("pair", "could not save credential")
                                    reply(["t": "denied", "reason": "storage"])
                                    return
                                }
                                accept(grant.token, verified: grant.verification)
                            }
                        case .sessionOnly: accept("")
                        case .pending: reply(["t": ODP.approvalPending])
                        case .rejectOnce: reply(["t": "denied", "reason": "rejected"])
                        case .reject:
                            self.pairing.blacklist(fingerprint: fp, name: name)
                            self.kickDevice(fp: fp)
                            reply(["t": "denied", "reason": "blacklisted"])
                        }
                    }
                }
            }
        }
    }

    // MARK: - B6 adaptive bitrate (AIMD)

    enum B6Action { case hold, decay, ramp }

    /// B6 bitrate decision (pure function; same-source unit tests in
    /// tools/vd-policy-selftest.swift): degradation = packet loss (gaps>2) immediately, or
    /// "sending notably more than receiving" for 3 consecutive seconds (guards against
    /// ±1s report-window misalignment); a static screen (both sides low fps) is never
    /// degradation.
    static func b6Decide(sent: Int, fps: Int, gaps: Int, deficitStreak: Int,
                         healthySeconds: Int, bitrate: Int,
                         minBitrate: Int, maxBitrate: Int)
        -> (action: B6Action, deficitStreak: Int, healthySeconds: Int, bitrate: Int) {
        var streak = deficitStreak
        if fps + 5 < sent { streak += 1 } else { streak = 0 }
        if gaps > 2 || streak >= 3 {
            return (.decay, 0, 0, max(minBitrate, Int(Double(bitrate) * 0.7)))
        }
        var healthy = healthySeconds + 1
        var newBitrate = bitrate
        if healthy >= 10, bitrate < maxBitrate {
            healthy = 5
            newBitrate = min(maxBitrate, Int(Double(bitrate) * 1.2))
        }
        return (newBitrate != bitrate ? .ramp : .hold, streak, healthy, newBitrate)
    }

    private var healthySeconds = 0
    /// Encoded output frames in the previous second (B6 degradation baseline: received
    /// fps is only compared against "what was actually sent").
    private var lastEncPerSec = 0
    /// Consecutive seconds of "sending notably more than receiving". Cross-second window
    /// misalignment debounce: the iPad's rr report window and the Mac's stats window are
    /// offset by ±1s, so a single-second fake deficit always appears at still→motion
    /// transitions (static 2fps → burst 58fps). Comparing single seconds caused chained
    /// mis-decays (measured 2026-11-03 16:32: 25000→1500 in six steps). 3 consecutive
    /// seconds of deficit are required to declare real degradation; packet loss gaps>2
    /// is exempt (immediate decay).
    private var deliveryDeficitStreak = 0
    private func adaptBitrate(report: [String: Any]) {
        guard streaming else { return }
        let fps = report["fps"] as? Int ?? 60
        let gaps = report["gaps"] as? Int ?? 0
        guard (0...1000).contains(fps), (0...100000).contains(gaps) else { return }
        Metrics.shared.bump("rr_rx")
        let r = Self.b6Decide(sent: lastEncPerSec, fps: fps, gaps: gaps,
                              deficitStreak: deliveryDeficitStreak,
                              healthySeconds: healthySeconds,
                              bitrate: opts.bitrate,
                              minBitrate: opts.minBitrate, maxBitrate: opts.maxBitrate)
        deliveryDeficitStreak = r.deficitStreak
        healthySeconds = r.healthySeconds
        if r.action != .hold {
            applyBitrate(r.bitrate)
        }
    }

    private func applyBitrate(_ newBitrate: Int) {
        guard newBitrate != opts.bitrate else { return }
        opts.bitrate = newBitrate
        encoder.updateBitrate(newBitrate)
        log.info("enc", "adaptive bitrate -> \(newBitrate / 1000)kbps")
    }

    // MARK: - Unpair/blacklist kick + VD hot-switch

    /// Immediately disconnect a device's active connections after unpairing or permanent
    /// rejection.
    func kickDevice(fp: String) {
        msgQueue.async { [weak self] in
            guard let self, !self.stopped else { return }
            if self.handoff?.fingerprint == fp { self.handoff = nil }
            self.control?.kick(fp: fp)
            guard self.client?.fp == fp else { return }
            self.activeResumeID = nil
            self.activeWiFi = nil
            self.sender?.revoke()
            if self.activeUSB != nil { self.usb.dropSession() }
            self.activeUSB = nil
            self.finishIfDisconnected()
        }
    }

    /// Hot-switch the VD (after a rebuild triggered by a device aspect change, AppModel
    /// calls this with the new handle). Does not restart the control channel/pairing —
    /// only stops streaming, swaps the VD, restarts streaming (~2-3s interruption for
    /// the client).
    func updateVD(_ newVD: VDHandle) {
        msgQueue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.log.info("pipe", "VD hot-switch \(self.vdW)x\(self.vdH) -> \(newVD.w)x\(newVD.h)")
            let wasStreaming = self.streaming
            if wasStreaming { self.stopStreaming() }
            self.vd = newVD
            self.vdW = newVD.w
            self.vdH = newVD.h
            if wasStreaming || self.pendingStart {
                self.pendingStart = false
                self.startStreaming()
            }
        }
    }

    // MARK: - Stream control

    /// start arrived but the VD isn't ready (creation retrying) → set the flag and start
    /// once ready (otherwise the client stays black-screened forever).
    private var pendingStart = false

    private func streamFailed(_ reason: ODP.StreamFailure) {
        pendingStart = false
        streaming = false
        stopCapture()
        callbacks.onStreamState?(.failed(reason))
        if let id = activeUSB { usb.sendJSON(json: reason.message, to: id) }
        if let conn = activeWiFi {
            conn.send(content: ODP.jsonLine(reason.message), completion: .contentProcessed { _ in })
        }
    }

    private func startStreaming() {
        guard let controller = vd, controller.isAlive else {
            log.warn("pipe", "start requested but VD not ready (creation retrying) — streaming will start automatically once ready")
            pendingStart = true
            return
        }
        if streaming {
            // Letterbox mode: the stream size only changes with the VD's actual size (the
            // stats poll restarts the pipeline). Re-entering start while streaming
            // (transport switch / rotation renegotiation) → immediately force a keyframe —
            // otherwise the decoder joins mid-GOP and, on a static screen, waits for the
            // next periodic keyframe (measured 14s black screen).
            encoder.forceKeyframeNow()
            log.info("pipe", "start re-entered while streaming (channel switch/renegotiation) -> immediate keyframe")
            return
        }
        callbacks.onStreamState?(.starting)
        let outW = streamW, outH = streamH
        injector.setTarget(displayID: controller.displayID, region: nil)   // full-frame mapping
        let id = controller.displayID
        let capture = CaptureEngine(
            onFrame: { [weak self] pb, pts in self?.encoder.encode(pb, pts: pts) },
            onFailure: { [weak self] source in
                self?.msgQueue.async { [weak self] in
                    guard let self, self.streaming, self.capture === source else { return }
                    self.streamFailed(.capture)
                }
            }
        )
        self.capture = capture
        do {
            try encoder.start(width: outW, height: outH, fps: opts.fps, bitrate: opts.bitrate)
            log.info("enc", "encoder started \(outW)x\(outH)@\(opts.fps) \(opts.bitrate/1000)kbps")
        } catch {
            streamFailed(.encoder)
            log.error("enc", "FATAL \(error)")
            return
        }
        // The control queue waits only for this attempt. Each attempt has its
        // own capture object, so even a late SCK completion cannot replace it.
        let ready = DispatchSemaphore(value: 0)
        let fps = opts.fps
        let task = Task.detached {
            do {
                try await capture.start(displayID: id, width: outW, height: outH, fps: fps)
            } catch {
                AgentLog.shared.error("cap", "STREAMING start failed (capture): \(error)")
            }
            ready.signal()
        }
        guard ready.wait(timeout: .now() + 10) == .success, capture.isRunning else {
            task.cancel()
            log.error("cap", "STREAMING start failed or timed out")
            streamFailed(.capture)
            return
        }
        streaming = true
        updateVideoDeadline()
        callbacks.onStreamState?(.streaming)
        log.info("pipe", "=== STREAMING START display=\(id) full=\(outW)x\(outH) (letterbox full-frame) ===")
    }

    /// Stop streaming: stop SCK asynchronously (wait up to 3s) + stop the encoder
    /// synchronously. Both manual and transport-driven stops run on msgQueue.
    private func stopStreaming() {
        guard streaming else { return }
        streaming = false
        callbacks.onStreamState?(.idle)
        stopCapture()
        log.info("pipe", "=== STREAMING STOP ===")
    }

    private func stopCapture() {
        cancelVideoDeadline()
        let stream = capture?.detach()
        capture = nil
        if let stream {
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                try? await stream.stopCapture()
                done.signal()
            }
            _ = done.wait(timeout: .now() + 3)
        }
        encoder.stop()
        injector.reset()
    }
}
