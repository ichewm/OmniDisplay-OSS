// Appended to Session.swift by run-tests.sh so the test can drive private
// callbacks on the real session queue. No network, preferences or keychain I/O.
// Stub only the platform types and dependencies used by the receiver.

struct UIApplication {
    static let shared = Self()
    static let didBecomeActiveNotification = Notification.Name("active")
    var connectedScenes: [Any] = []
}
struct UIWindowScene {
    var interfaceOrientation = UIInterfaceOrientation.unknown
    var screen: (bounds: CGRect, scale: Int) = (.zero, 1)
}
enum UIInterfaceOrientation {
    case unknown
    var isLandscape: Bool { false }
    var isPortrait: Bool { false }
}
struct UIDevice {
    static let current = Self()
    let model = "iPad", name = "test"
}
struct UserDefaults {
    static let standard = Self()
    func string(forKey key: String) -> String? { key.hasPrefix("omnidisplay.pin.") ? "test" : nil }
    func set(_ value: Any, forKey key: String) {}
    func removeObject(forKey key: String) {}
}
struct PairKeychain {
    let service: String
    func read(_ key: String) -> String? { "dummy" }
    func write(_ token: String, for key: String) -> Bool { false }
    func remove(_ key: String) -> Bool { false }
}
enum USBIdentity { static func verify(_ proof: [String: Any], nonce: String, pin: String) -> Bool { false } }
struct USBListener {
    enum Trigger { case connect, foreground, heartbeatTimeout }
    init(queue: DispatchQueue, accept: @escaping (NWConnection) -> Void) {}
    func ensure(_ trigger: Trigger) {}
    func stop() {}
}
struct ReceiverLog {
    static let shared = Self()
    func info(_ name: String, _ line: String) {}
    func warn(_ name: String, _ line: String) {}
    func debug(_ name: String, _ line: String) {}
    func error(_ name: String, _ line: String) { fatalError(line) }
}
struct RMetrics {
    static let shared = Self()
    func bump(_ name: String, _ n: Int = 1) {}
    func startAutoReport() {}
}
// Deliver state changes by hand and record the JSON control verbs on each route.
final class NWConnection {
    let endpoint: NWEndpoint
    struct Path {
        let remoteEndpoint: NWEndpoint?
        var debugDescription: String { "test" }
    }
    var currentPath: Path? { Path(remoteEndpoint: endpoint) }
    var state: Network.NWConnection.State = .setup
    var stateUpdateHandler: ((Network.NWConnection.State) -> Void)?
    var sent = [String]()
    var cancelled = false
    init(to: NWEndpoint, using: NWParameters) { endpoint = to }
    init(host: NWEndpoint.Host, port: NWEndpoint.Port, using: NWParameters) {
        endpoint = .hostPort(host: host, port: port)
    }
    func cancel() { cancelled = true }
    func start(queue: DispatchQueue) {}
    typealias Receive = (Data?, Network.NWConnection.ContentContext?, Bool, NWError?) -> Void
    func receive(minimumIncompleteLength: Int, maximumLength: Int, completion: Receive) {}
    func receiveMessage(completion: Receive) {}
    func send(
        content: Data, contentContext: Network.NWConnection.ContentContext = .defaultMessage,
        isComplete: Bool = true, completion: Network.NWConnection.SendCompletion
    ) {
        if UUID(uuidString: String(decoding: content, as: UTF8.self)) != nil { return } // QUIC ticket
        let payload = content.first == 1 ? content.dropFirst(5) : content
        let json = try! JSONSerialization.jsonObject(with: payload) as! [String: Any]
        sent.append(json["t"] as! String)
    }
}
extension Session {
    private func checkNextHello(width: Int, height: Int) {
        let hello = helloMessage()
        precondition(hello["wantW"] as? Int == width && hello["wantH"] as? Int == height,
                     "handoff lost the latest orientation")
    }

    func checkRotationWhileDisconnected() {
        renegotiateAspect(newSize: CGSize(width: 768, height: 1024))
        renegotiateAspect(newSize: .zero)
        q.sync { checkNextHello(width: 1440, height: 1920) }
    }

    func checkRotation(usb: Bool) {
        let channel = NWConnection(to: macEndpoint, using: .tcp)
        let landscape = CGSize(width: 1024, height: 768)
        let portrait = CGSize(width: 768, height: 1024)
        q.sync {
            shouldStayConnected = true
            channel.state = .ready
            if usb {
                usbConn = channel
                verifiedUSB = true
                usbActive = true
                activeTransport = .usb
            } else {
                controlConn = channel
                controlReady = true
                observedMacFP = pin
            }
            checkNextHello(width: 1920, height: 1440)
        }
        for size in [portrait, landscape, portrait] {
            renegotiateAspect(newSize: size)
            renegotiateAspect(newSize: size) // duplicate layout callback
            q.sync {
                precondition(channel.sent == ["hello"], "start before welcome: \(channel.sent)")
                if usb {
                    handleControlMessage("welcome", ["usb": true], fromUSB: true)
                } else {
                    handleControlMessage("welcome", ["videoPort": 12346, "videoTicket": UUID().uuidString])
                    precondition(channel.sent == ["hello"], "start before QUIC ready")
                    videoConn?.stateUpdateHandler?(.ready)
                }
                precondition(channel.sent == ["hello", "start"])
                if size == portrait {
                    checkNextHello(width: 1440, height: 1920)
                } else {
                    checkNextHello(width: 1920, height: 1440)
                }
                channel.sent.removeAll()
            }
        }
        q.sync { stopNow() }
    }

    // Both callbacks run in one queue turn. Drain queued sends before checking.
    func verifyHandshake(usbFirst: Bool) -> Bool {
        let tunnel = NWConnection(to: macEndpoint, using: .tcp)
        let wifi = q.sync { () -> NWConnection in
            shouldStayConnected = true
            connectControl()
            let wifi = controlConn!
            tunnel.state = .ready
            usbConn = tunnel
            verifiedUSB = true
            func didConnect() {
                wifi.state = .ready
                wifi.stateUpdateHandler?(.ready)
            }
            if !usbFirst { didConnect() }
            handleControlMessage("welcome", ["usb": true], fromUSB: true)
            if usbFirst { didConnect() }
            return wifi
        }
        return q.sync {
            let ok = approvalTimeout == nil &&
                tunnel.sent == ["start"] && wifi.sent == (usbFirst ? [] : ["hello"]) && wifi.cancelled == usbFirst
            if !ok {
                print(
                    "usbFirst=\(usbFirst) USB=\(tunnel.sent) WiFi=\(wifi.sent) pendingCancelled=\(wifi.cancelled)")
            }
            stopNow()
            return ok
        }
    }
}
func testSession() -> Session {
    MainActor.assumeIsolated {
        Session(macEndpoint: .hostPort(host: "127.0.0.1", port: 12345))
    }
}
var passed = 0
for _ in 1...3 {
    for first in [true, false] {
        if testSession().verifyHandshake(usbFirst: first) {
            passed += 1
        }
    }
}
precondition(passed == 6, "handshake ordering failed: \(passed)/6")
print("  ✅ USB and TLS complete in either order without a second USB hello or start (6 cases)")

extension Session {
    func checkFailure(_ message: [String: String], expected: String) {
        q.sync {
            var result: String?
            shouldStayConnected = true
            onState = { _, _, error in result = error }
            handleControlMessage(message["t"]!, message)
            precondition(!shouldStayConnected && result?.contains(expected) == true)
        }
    }

    func checkCertificateChange() {
        q.sync {
            shouldStayConnected = true
            connectControl()
            let attempt = controlAttempt
            var error: String?
            onState = { _, _, text in error = text }
            identityChanged("stale", attempt: UUID(), video: false)
            precondition(shouldStayConnected && error == nil)
            identityChanged("new-fingerprint", attempt: attempt, video: false)
            precondition(!shouldStayConnected && controlConn == nil && pin == "test")
            precondition(error?.contains("new-fingerprint") == true)
        }
    }
}
for usb in [true, false] { testSession().checkRotation(usb: usb) }
testSession().checkRotationWhileDisconnected()
print("  ✅ handoff and reconnect preserve the latest orientation, including offline rotation")
print("  ✅ rotation sends one start after USB welcome or QUIC readiness (6 cases)")
for (reason, text) in ["blacklisted":"永久拒绝", "busy":"另一台", "storage":"钥匙串", "invalid":"参数", "rejected":"未允许"] {
    testSession().checkFailure(["t":"denied", "reason":reason], expected: text)
}
testSession().checkFailure(ODP.StreamFailure.capture.message, expected: "屏幕录制")
testSession().checkFailure(ODP.StreamFailure.encoder.message, expected: "编码")
testSession().checkFailure(ODP.StreamFailure.display.message, expected: "虚拟屏")
testSession().checkCertificateChange()
print("  ✅ denial reasons, stream errors, stale and current certificate changes")

extension Session {
    func checkHandoffReport() {
        q.sync {
            shouldStayConnected = true
            precondition(helloMessage()["resumeID"] == nil)
            let ticket = UUID().uuidString
            let tunnel = NWConnection(to: macEndpoint, using: .tcp)
            tunnel.state = .ready
            usbConn = tunnel
            verifiedUSB = true
            handleControlMessage("welcome", ["usb": true, "resumeID": ticket], fromUSB: true)
            rrFrames = 17
            rrGaps = 1
            usbTeardownAndFallback()
            precondition(rrFrames == 0 && rrGaps == 0)
            precondition(helloMessage()["resumeID"] as? String == ticket)
            reconnectWork?.cancel()
            connectControl()
            let wifi = controlConn!
            wifi.state = .ready
            wifi.stateUpdateHandler?(.ready)
            observedMacFP = pin
            rrFrames = 1
            reportReception()
            precondition(wifi.sent == ["hello"] && rrFrames == 0, "rr before welcome")
            let next = UUID().uuidString
            handleControlMessage("welcome", ["videoPort": 12346, "videoTicket": UUID().uuidString,
                                              "resumeID": next])
            precondition(helloMessage()["resumeID"] as? String == next)
            videoConn?.stateUpdateHandler?(.ready)
            rrFrames = 5
            reportReception()
            precondition(wifi.sent == ["hello", "start", "rr"])
            stopNow()
            precondition(helloMessage()["resumeID"] == nil)
        }
    }

    func checkPendingRotation(usb: Bool, approve: Bool) {
        let channel = q.sync { () -> NWConnection in
            shouldStayConnected = true
            if usb {
                let tunnel = NWConnection(to: macEndpoint, using: .tcp)
                usbConn = tunnel
                verifiedUSB = true
                tunnel.state = .ready
                usbHelloSize = requestedSize
                usbSend(json: helloMessage())
                return tunnel
            }
            connectControl()
            let wifi = controlConn!
            wifi.state = .ready
            wifi.stateUpdateHandler?(.ready)
            observedMacFP = pin
            return wifi
        }
        for width in [768, 1024, 768] {
            renegotiateAspect(newSize: CGSize(width: width, height: 1792 - width))
        }
        q.sync {
            precondition(channel.sent == ["hello"])
            if approve {
                let welcome: [String: Any] = ["usb": usb, "videoPort": 12346, "videoTicket": UUID().uuidString]
                handleControlMessage("welcome", welcome, fromUSB: usb)
                precondition(channel.sent == ["hello", "hello"])
                checkNextHello(width: 1440, height: 1920)
                handleControlMessage("welcome", welcome, fromUSB: usb)
                if !usb { videoConn?.stateUpdateHandler?(.ready) }
                precondition(channel.sent == ["hello", "hello", "start"])
            } else {
                handleControlMessage("denied", [:])
                precondition(!shouldStayConnected && channel.sent == ["hello"])
            }
            stopNow()
        }
    }

    func checkApprovalDeadline() {
        q.sync {
            shouldStayConnected = true
            var message: String?
            onState = { _, _, error in message = error }
            connectControl()
            let first = controlConn!
            first.state = .ready
            first.stateUpdateHandler?(.ready)
            let old = approvalTimeout!
            teardownConns()
            precondition(old.isCancelled && approvalTimeout == nil)
            connectControl()
            let second = controlConn!
            second.state = .ready
            second.stateUpdateHandler?(.ready)
            let current = approvalTimeout!
            old.perform()
            precondition(controlConn === second && message == nil)
            current.perform()
            precondition(message?.contains("超时") == true && !shouldStayConnected && controlConn == nil)
        }
    }
}
for usb in [true, false] { testSession().checkPendingRotation(usb: usb, approve: true) }
testSession().checkPendingRotation(usb: false, approve: false)
print("  ✅ pending approval coalesces rotations, denial discards them")
testSession().checkHandoffReport()
print("  ✅ USB loss retains only the session ID, clears old reports and waits for welcome before rr")
testSession().checkApprovalDeadline()
print("  ✅ stalled Wi-Fi approval expires without affecting a new connection")

extension Session {
    func checkInputGate(usb: Bool) {
        let channel = NWConnection(to: macEndpoint, using: .tcp)
        q.sync {
            shouldStayConnected = true
            channel.state = .ready
            if usb {
                usbConn = channel
                verifiedUSB = true
            } else {
                controlConn = channel
                controlReady = true
                observedMacFP = pin
            }
        }
        func tryInputs() {
            sendInput(kind: "move", x: 0.2, y: 0.3)
            sendInput(kind: "down", x: 0.2, y: 0.3)
            sendInput(kind: "up", x: 0.2, y: 0.3)
            sendKey(hidCode: 4, flags: 0, down: true)
            sendPencil(kind: "p_move", x: 0.1, y: 0.1, pressure: 0.2, tiltX: 0, tiltY: 0)
        }
        func expect(_ sent: [String], _ stage: String) {
            if channel.sent != sent {
                print("Input gate failed at \(stage), USB=\(usb), sent=\(channel.sent)")
                exit(1)
            }
        }
        tryInputs()
        let frame = ODP.makeChunks(type: 1, keyframe: true, frameSeq: 1, payload: Data(repeating: 1, count: 1500))
        q.sync {
            expect([], "awaiting approval")
            if usb {
                handleControlMessage("welcome", ["usb": true], fromUSB: true)
            } else {
                handleControlMessage("welcome", ["videoPort": 12346, "videoTicket": UUID().uuidString])
                videoConn?.stateUpdateHandler?(.ready)
            }
            expect(["start"], "transport ready")
            handleVideoDatagram(frame[0])
        }
        tryInputs()
        q.sync {
            expect(["start"], "incomplete first frame")
            handleVideoDatagram(frame[1])
        }
        tryInputs()
        let first = q.sync { () -> UUID in
            expect(["start"], "complete frame without a usable format")
            precondition(!isShowing && !rendererReady)
            return renderID
        }
        reportRenderState(first, ready: true)
        tryInputs()
        let inputs = Array(repeating: "input", count: 5)
        q.sync { expect(["start"] + inputs, "display ready") }
        reportRenderState(first, ready: false)
        q.sync {}
        reportRenderState(first, ready: true)
        tryInputs()
        let recovery = ["start"] + inputs + ["releaseInputs", "keyframe"]
        let second = q.sync { () -> UUID in
            expect(recovery, "failed decoder and stale callback")
            precondition(!rendererReady && renderID != first)
            return renderID
        }
        reportRenderState(second, ready: true)
        tryInputs()
        let accepted = recovery + inputs
        q.sync {
            expect(accepted, "recovered decoder")
            if usb { usbTeardownAndFallback() } else { teardownConns() }
            controlConn = channel
            controlReady = true
            channel.state = .ready
        }
        reportRenderState(second, ready: true)
        tryInputs()
        q.sync {
            expect(accepted, "reconnect before first frame")
            stopNow()
        }
    }
}
for usb in [false, true] { testSession().checkInputGate(usb: usb) }
print("  ✅ Wi-Fi and USB require display readiness, release on failure and ignore stale callbacks")

// Drive production timers on q rather than sleeping through each retry window.
extension Session {
    private func readyWiFi() -> NWConnection {
        shouldStayConnected = true
        connectControl()
        let wifi = controlConn!
        wifi.state = .ready
        wifi.stateUpdateHandler?(.ready)
        observedMacFP = pin
        handleControlMessage("welcome", ["videoPort": 12346, "videoTicket": UUID().uuidString])
        videoConn?.stateUpdateHandler?(.ready)
        return wifi
    }

    func checkDisplayDeadline(handoff: Bool) {
        q.sync {
            let wifi = readyWiFi()
            let first = ODP.makeChunks(type: 1, keyframe: true, frameSeq: 1,
                                       payload: Data(repeating: 1, count: 2100))
            handleVideoDatagram(first[0])
            let initial = displayTimeout!
            initial.perform()
            precondition(wifi.sent == ["hello", "start", "keyframe"] && !isShowing)
            let retry = displayTimeout!
            if handoff {
                let usb = NWConnection(to: macEndpoint, using: .tcp)
                usbConn = usb
                usb.state = .ready
                verifiedUSB = true
                handleControlMessage("welcome", ["usb": true], fromUSB: true)
                retry.perform()
                precondition(retry.isCancelled && usbActive && usb.sent == ["start"])
            } else {
                handleVideoDatagram(first[1]) // Complete frame, still no decoder configuration.
                precondition(displayTimeout === retry)
                lastKeyframeReq = .distantPast
                retry.perform()
                precondition(wifi.sent.suffix(2) == ["keyframe", "keyframe"])
                displayTimeout!.perform()
                precondition(wifi.cancelled && reconnectWork != nil && reassembly.isEmpty)
                precondition(shouldStayConnected && displayTimeout == nil)
            }
            stopNow()
        }
    }

    func checkBacklog() {
        let wifi = q.sync { readyWiFi() }
        bindRenderer { _, _ in }
        func frame(_ n: UInt32, key: Bool = false) {
            handleVideoDatagram(ODP.makeChunks(type: 1, keyframe: key, frameSeq: n, payload: Data([1]))[0])
        }
        let first = q.sync { () -> UUID in
            frame(1, key: true)
            return renderID
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        reportRenderState(first, ready: true)
        sendInput(kind: "down")
        let second = q.sync { () -> UUID in
            precondition(displayTimeout == nil && wifi.sent.last == "input")
            for n: UInt32 in 2...7 { frame(n) }
            frame(8, key: true) // The first replacement also encounters a full queue.
            precondition(!rendererReady && !isShowing && needsRenderKeyframe && first != renderID)
            precondition(wifi.sent.suffix(2) == ["releaseInputs", "keyframe"])
            return renderID
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        reportRenderState(first, ready: true)
        sendInput(kind: "down")
        q.sync {
            frame(9)
            precondition(!rendererReady && needsRenderKeyframe && wifi.sent.last == "keyframe")
            lastKeyframeReq = .distantPast
            displayTimeout!.perform()
            precondition(wifi.sent.suffix(2) == ["keyframe", "keyframe"])
            frame(10, key: true)
            precondition(!needsRenderKeyframe && !rendererReady)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        reportRenderState(second, ready: true)
        sendInput(kind: "down")
        q.sync {
            precondition(rendererReady && isShowing && displayTimeout == nil)
            precondition(wifi.sent == ["hello", "start", "input", "releaseInputs", "keyframe", "keyframe", "input"])
            stopNow()
        }
    }
}
for _ in 1...3 { testSession().checkBacklog() }
for handoff in [true, false] { testSession().checkDisplayDeadline(handoff: handoff) }
print("  ✅ render overflow suspends input, retries lost IDR and requires fresh display confirmation (3 runs)")
print("  ✅ incomplete first frame and missing format retry twice, reconnect or cancel on USB takeover")

extension Session {
    func checkDuplicateApproval(usbFirst: Bool, allow: Bool) {
        q.sync {
            shouldStayConnected = true
            let usb = NWConnection(to: macEndpoint, using: .tcp)
            usbConn = usb
            usb.state = .ready
            verifiedUSB = true
            usbHelloSize = requestedSize
            if usbFirst { usbSend(json: helloMessage()) }
            connectControl()
            let wifi = controlConn!
            wifi.state = .ready
            wifi.stateUpdateHandler?(.ready)
            observedMacFP = pin
            if !usbFirst { usbSend(json: helloMessage()) }
            let deadline = approvalTimeout
            handleControlMessage(ODP.approvalPending, [:], fromUSB: !usbFirst)
            precondition(shouldStayConnected && !usbActive && !rendererReady && approvalTimeout === deadline)
            precondition(wifi.sent == ["hello"] && usb.sent == ["hello"])
            precondition(!wifi.cancelled && usb.cancelled == !usbFirst)
            if allow {
                handleControlMessage("welcome", ["usb": usbFirst, "videoPort": 12346,
                                     "videoTicket": UUID().uuidString], fromUSB: usbFirst)
                videoConn?.stateUpdateHandler?(.ready)
                precondition(approvalTimeout == nil && shouldStayConnected)
                precondition((usbFirst ? usb : wifi).sent == ["hello", "start"])
                precondition((usbFirst ? wifi : usb).sent == ["hello"])
            } else {
                handleControlMessage("denied", ["reason": "rejected"], fromUSB: usbFirst)
                precondition(!shouldStayConnected && wifi.cancelled && usb.cancelled)
            }
            stopNow()
        }
    }
}
for usbFirst in [true, false] {
    for allow in [true, false] { testSession().checkDuplicateApproval(usbFirst: usbFirst, allow: allow) }
}
print("  ✅ duplicate hello preserves the owner's approval and explicit denial on either transport")

extension Session {
    func checkOpenDeadlines() {
        q.sync {
            shouldStayConnected = true
            connectControl()
            let first = controlConn!
            connectionTimeout!.perform()
            precondition(first.cancelled && !controlReady && reconnectWork != nil)
            reconnectWork?.cancel()
            connectControl()
            let opening = connectionTimeout!
            let second = controlConn!
            second.state = .ready
            second.stateUpdateHandler?(.ready)
            second.stateUpdateHandler?(.ready)
            opening.perform()
            precondition(opening.isCancelled && second.sent == ["hello"] && approvalTimeout != nil)
            observedMacFP = pin
            handleControlMessage("welcome", ["videoPort": 12346, "videoTicket": UUID().uuidString])
            let video = videoConn!
            connectionTimeout!.perform()
            precondition(video.cancelled && second.cancelled && reconnectWork != nil)
            reconnectWork?.cancel()
            connectControl()
            let third = controlConn!
            let obsolete = connectionTimeout!
            let usb = NWConnection(to: macEndpoint, using: .tcp)
            usbConn = usb
            usb.state = .ready
            verifiedUSB = true
            handleControlMessage("welcome", ["usb": true], fromUSB: true)
            obsolete.perform()
            precondition(third.cancelled && obsolete.isCancelled && usbActive && !usb.cancelled)
            stopNow()
        }
    }

    func checkInvalidWelcome(port: Int, ticket: String) {
        q.sync {
            shouldStayConnected = true
            connectControl()
            let wifi = controlConn!
            wifi.state = .ready
            wifi.stateUpdateHandler?(.ready)
            observedMacFP = pin
            handleControlMessage("welcome", ["videoPort": port, "videoTicket": ticket])
            precondition(wifi.cancelled && videoConn == nil && !shouldStayConnected && reconnectWork == nil)
            precondition(wifi.sent == ["hello"])
        }
    }

    func checkQuietDesktop() {
        let wifi = q.sync { readyWiFi() }
        let id = q.sync { () -> UUID in
            let first = ODP.makeChunks(type: 1, keyframe: true, frameSeq: .max, payload: Data([3]))
            handleVideoDatagram(first[0])
            return renderID
        }
        reportRenderState(id, ready: true)
        q.sync {
            reportReception(now: .now + .seconds(3600))
            precondition(rendererReady && displayTimeout == nil && wifi.sent.last == "rr")
            let fragments = ODP.makeChunks(type: 1, keyframe: false, frameSeq: 0,
                                           payload: Data(repeating: 1, count: 1500))
            handleVideoDatagram(fragments[0])
            reportReception(now: .now + .seconds(2))
            precondition(!rendererReady && displayTimeout != nil && reassembly.isEmpty)
            precondition(wifi.sent.suffix(3) == ["releaseInputs", "keyframe", "rr"])
            let retry = displayTimeout!
            stopNow()
            retry.perform()
            precondition(retry.isCancelled && !shouldStayConnected && reconnectWork == nil)
        }
    }
}
for _ in 1...3 {
    for port in [0, -1, 65536] {
        testSession().checkInvalidWelcome(port: port, ticket: UUID().uuidString)
    }
    testSession().checkInvalidWelcome(port: 12346, ticket: "invalid")
    testSession().checkOpenDeadlines()
    testSession().checkQuietDesktop()
}
print("  ✅ TLS and QUIC opening deadlines, USB takeover, quiet desktop and a lost final fragment (3 runs)")
