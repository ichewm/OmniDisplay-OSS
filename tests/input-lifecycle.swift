
// Compiled in the same file as AgentRuntime, with event posting disabled.
#if INTEGRATION_TEST
extension AgentRuntime {
    func checkSlowCredentials(_ store: BlockingStore, write: Bool, revoke: Bool) {
        let fp = UUID().uuidString
        let credential = pairing.trust(fingerprint: fp, name: "Pad")!
        let revision = pairing.revision(fp)
        store.blockNext = true
        msgQueue.sync {
            let current: @Sendable () -> Bool = { !self.stopped && self.pairing.revision(fp) == revision }
            if write {
                pairing.remember(fingerprint: fp, name: "Other", on: msgQueue, worker: pairingIO, current: current) { _ in
                    fatalError("late trust was committed")
                }
            } else {
                pairing.verify(fingerprint: fp, token: credential, name: "Pad", on: msgQueue, worker: pairingIO,
                               current: current, active: { nil }) { _ in fatalError("stale approval") }
            }
        }
        precondition(store.entered.wait(timeout: .now() + 2) == .success)
        precondition(pairing.trusted.contains { $0.fingerprint == fp })
        if revoke { pairing.remove(fingerprint: fp) }
        else {
            precondition(stop())
            let next = AgentRuntime(options: .init(), pairing: pairing, vd: injectedVD)
            let answered = DispatchSemaphore(value: 0)
            next.msgQueue.sync {
                pairing.verify(fingerprint: UUID().uuidString, token: "", name: "New", on: next.msgQueue, worker: next.pairingIO,
                               current: { !next.stopped }, active: { nil }) { verdict in
                    guard case .needsApproval = verdict else { fatalError("unexpected trust") }
                    answered.signal()
                }
            }
            precondition(answered.wait(timeout: .now() + 1) == .success, "previous runtime blocked new approval")
            next.msgQueue.sync {
                pairing.verify(fingerprint: fp, token: credential, name: "Pad", on: next.msgQueue,
                               worker: next.pairingIO, current: { !next.stopped }, active: { nil }) { verdict in
                    guard case .trusted = verdict else { fatalError("fresh verification failed") }
                    answered.signal()
                }
            }
            precondition(answered.wait(timeout: .now() + 1) == .success, "old prompt blocked new verification")
            precondition(next.stop())
        }
        store.resume.signal()
        pairingIO.sync {}
        pairing.drainCredentials() // includes cleanup enqueued by the pending write
        precondition(pairing.trusted.contains { $0.fingerprint == fp } == !revoke)
        precondition(Array(store.items.values) == (revoke ? [] : [credential]))
        if revoke { precondition(stop()) }
        pairing.remove(fingerprint: fp)
        pairing.drainCredentials()
    }

    func checkRemoteInput() {
        msgQueue.sync {
            let wifi = NWConnection(host: "127.0.0.1", port: 12345, using: .tcp)
            activeWiFi = wifi
            streaming = true
            injector.setTarget(displayID: CGMainDisplayID())
            _ = Metrics.shared.drain()
            func send(_ message: [String: Any]) {
                handleClientMessage(message, conn: wifi) { _ in fatalError("unexpected response") }
            }
            for kind in ["up", "rup", "p_up", "p_move"] {
                send(["t": "input", "kind": kind, "x": 0.5, "y": 0.5])
            }
            send(["t": "input", "kind": "move", "x": 1.5, "y": 0.2])
            precondition(Metrics.shared.drain()["test_input"] == nil)
            send(["t": "input", "kind": "key", "code": 4, "down": true, "flags": 0])
            precondition(Metrics.shared.drain()["test_input"] == nil)
            send(["t": "input", "kind": "down", "x": 0.3, "y": 0.4])
            precondition(Metrics.shared.drain()["test_input"] == 1)
            send(["t": "releaseInputs"])
            precondition(Metrics.shared.drain()["test_input"] == 1)
            send(["t": "releaseInputs"])
            precondition(Metrics.shared.drain()["test_input"] == nil)
            for kind in ["p_down", "p_move", "p_up", "p_up"] {
                send(["t": "input", "kind": kind, "x": 1.0, "y": 0.0, "pressure": 0.5])
            }
            precondition(Metrics.shared.drain()["test_input"] == 6)
        }
    }

    func checkDisconnect(standby: Bool) {
        msgQueue.sync {
            let tunnel = UUID()
            if standby { activeWiFi = NWConnection(host: "127.0.0.1", port: 12345, using: .tcp) }
            activeUSB = tunnel
            streaming = true
            injector.setTarget(displayID: CGMainDisplayID())
            _ = Metrics.shared.drain()
            for kind in ["down", "rdown", "key"] {
                injector.handle(kind: kind, x: 0.4, y: 0.3, dx: nil, dy: nil, press: nil, code: 4,
                                flags: 0, down: true, pressure: nil, tiltX: nil, tiltY: nil)
            }
            usbDisconnected(UUID())
            precondition(Metrics.shared.drain()["test_input"] == 3)
            usbDisconnected(tunnel)
            precondition(Metrics.shared.drain()["test_input"] == 3)
            precondition(streaming == standby && (injector.displayID != kCGNullDirectDisplay) == standby)
            precondition((videoDeadline != nil) == standby)
            injector.reset()
            precondition(Metrics.shared.drain()["test_input"] == nil)
        }
    }

    // Simulate a USB receiver exiting without FIN on its standby TLS socket.
    // Keep the socket open and let the real msgQueue deadline run.
    func checkOrphanedStream() {
        let expiry = msgQueue.sync { () -> DispatchWorkItem in
            let id = UUID()
            activeUSB = id
            activeWiFi = NWConnection(host: "127.0.0.1", port: 12345, using: .tcp)
            reportClient(("Test", "test"))
            streaming = true
            injector.setTarget(displayID: CGMainDisplayID())
            usbDisconnected(id)
            let first = videoDeadline!
            updateVideoDeadline()
            precondition(streaming && videoDeadline === first, "rechecking must not postpone cleanup")

            // A USB handoff during the grace period keeps the encoder running.
            let replacement = UUID()
            activeUSB = replacement
            updateVideoDeadline()
            precondition(first.isCancelled && videoDeadline == nil && streaming)
            usbDisconnected(id)
            precondition(activeUSB == replacement && videoDeadline == nil)
            usbDisconnected(replacement)
            return videoDeadline!
        }
        precondition(expiry.wait(timeout: .now() + 8) == .success)
        msgQueue.sync {
            precondition(!streaming && !pendingStart && videoDeadline == nil)
            precondition(client == nil && activeWiFi == nil && activeUSB == nil)
            precondition(injector.displayID == kCGNullDirectDisplay)
        }
    }
    func checkCaptureFailure() {
        msgQueue.sync {
            let state = OSAllocatedUnfairLock<StreamState>(initialState: .idle)
            callbacks.onStreamState = { snapshot in state.withLock { $0 = snapshot } }
            streaming = true
            injector.setTarget(displayID: CGMainDisplayID())
            streamFailed(.capture)
            precondition(!streaming && state.withLock { $0 == .failed(.capture) })
            precondition(injector.displayID == kCGNullDirectDisplay)
        }
    }
    func checkCompetingApproval() {
        msgQueue.sync {
            var reasons: [String] = []
            func canApprove(_ live: Bool) -> Bool {
                canProceedWithHello(fp: "A", connected: live) { reasons.append($0["reason"] as! String) }
            }
            precondition(canApprove(true))
            reportClient(("Second", "B"))
            precondition(!canApprove(true) && reasons == ["busy"])
            precondition(!canApprove(false) && reasons == ["busy"])
            precondition(client?.fp == "B" && pairing.trusted.isEmpty)
        }
    }
    func checkStatsOwnership() {
        msgQueue.sync {
            _ = Metrics.shared.drain()
            streaming = true
            let snapshots = OSAllocatedUnfairLock(initialState: 0)
            callbacks.onStats = { stats in
                dispatchPrecondition(condition: .onQueue(self.msgQueue))
                precondition(stats["fps"] == 42)
                snapshots.withLock { $0 += 1 }
            }
            Metrics.shared.bump("enc_out", 42)
            reportStats()
            precondition(lastEncPerSec == 42 && snapshots.withLock { $0 == 1 })
            stopped = true
            reportStats()
            precondition(snapshots.withLock { $0 == 1 })
            callbacks.onStats = nil
        }
    }

    func checkHandoffAfterLoss(store: TestTokens, revoke: Bool) {
        let fp = UUID().uuidString
        let credential = pairing.trust(fingerprint: fp, name: "Pad")!
        guard case .trusted(let verified) = pairing.check(fingerprint: fp, token: credential, name: "Pad")
        else { fatalError("expected synthetic credential") }
        let reads = store.reads
        let id = UUID()
        msgQueue.sync {
            reportClient(("Pad", fp))
            activeVerification = verified
            activeResumeID = id
            let wifi = NWConnection(host: "127.0.0.1", port: 12345, using: .tcp)
            let usb = UUID()
            activeWiFi = wifi
            activeUSB = usb
            streaming = true
            wifiDisconnected(wifi)
            precondition(handoff == nil && streaming)
            usbDisconnected(usb)
            precondition(!streaming && activeVerification == nil && client == nil)
            let deadline = handoff!.deadline
            precondition(resumeVerification(id: id, fp: fp, token: credential) == verified)
            precondition(resumeVerification(id: id, fp: fp, token: credential, now: deadline) == nil)
            precondition(resumeVerification(id: UUID(), fp: fp, token: credential) == nil)
            precondition(resumeVerification(id: nil, fp: fp, token: credential) == nil)
            precondition(resumeVerification(id: id, fp: "other", token: credential) == nil)
            precondition(resumeVerification(id: id, fp: fp, token: "wrong") == nil)
            precondition(resumeVerification(id: id, fp: fp, token: "") == nil)
            precondition(store.reads == reads, "short handoff must not reread Keychain")
            if revoke {
                pairing.remove(fingerprint: fp)
                precondition(resumeVerification(id: id, fp: fp, token: credential) == nil)
                kickDevice(fp: fp)
            }
        }
        if revoke { msgQueue.sync { precondition(handoff == nil) } }
        precondition(stop())
        msgQueue.sync { precondition(handoff == nil && activeResumeID == nil) }
        pairing.remove(fingerprint: fp)
        pairing.drainCredentials()
    }

    func checkVerificationLifetime() {
        msgQueue.sync {
            let credential = pairing.trust(fingerprint: "live", name: "Pad")!
            guard case .trusted(let verified) = pairing.check(fingerprint: "live", token: credential, name: "Pad")
            else { fatalError("expected synthetic credential") }
            activeVerification = verified
            let conn = NWConnection(host: "127.0.0.1", port: 12345, using: .tcp)
            let tunnel = UUID()
            activeWiFi = conn
            activeUSB = tunnel
            usbDisconnected(tunnel)
            precondition(activeVerification == verified)
            wifiDisconnected(conn)
            precondition(activeVerification == nil)
            activeVerification = verified
        }
        precondition(stop())
        msgQueue.sync { precondition(activeVerification == nil) }
    }
}
#endif

#if INTEGRATION_TEST
extension AgentRuntime {
    func checkRouteOwnership() {
        let wifi = NWConnection(host: "127.0.0.1", port: 12345, using: .tcp)
        let usb = UUID()
        let fp = UUID().uuidString
        var valid: [() -> Bool] = []
        var answers: [(PairingManager.ApprovalResult) -> Void] = []
        pairing.approvalUI = { _, _, _, current, answer in
            valid.append(current)
            answers.append(answer)
        }
        func request(_ owner: PairingManager.ApprovalOwner) {
            pairing.requestApproval(fingerprint: fp, name: "test", owner: owner) { _ in
                fatalError("obsolete approval reached a session")
            }
        }
        msgQueue.sync {
            request(.usb(usb))
            usbDisconnected(UUID())
            precondition(valid[0]())
            usbDisconnected(usb)
            precondition(!valid[0]())
            request(.wifi(ObjectIdentifier(wifi)))
            answers[0](.trust)
            precondition(valid[1]())
            wifiDisconnected(wifi)
            precondition(!valid[1]())
            request(.usb(usb))
            answers[1](.sessionOnly)
            precondition(valid[2]())

            activeWiFi = wifi
            pendingStart = true
            activeUSB = usb
            handleClientMessage(["t": "stop"], conn: wifi) { _ in fatalError("standby") }
            precondition(pendingStart)
            activeUSB = nil
            handleClientMessage(["t": "stop"], conn: wifi) { _ in fatalError("stop") }
            precondition(!pendingStart)
        }
        precondition(stop() && !valid[2]())
        answers[2](.trust)
        precondition(!pairing.trusted.contains { $0.fingerprint == fp })
    }
}
#endif
