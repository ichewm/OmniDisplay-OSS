import AppKit

@MainActor
func checkApproval() {
    _ = NSApplication.shared
    let virtual: UInt32 = 0x4F44
    for order: [UInt32] in [[virtual, 7, 9], [7, virtual], [7, 9, virtual]] {
        precondition(PairingPrompt.approvalScreen(order, vendor: { $0 }) == 7)
    }
    precondition(PairingPrompt.approvalScreen([virtual], vendor: { $0 }) == nil)
    precondition(PairingPrompt.approvalScreen([7], vendor: { _ in nil }) == nil)
    let alert = PairingPrompt.make(name: "Test", source: "WiFi")
    alert.layout()
    for scope in ["虚拟屏", "触控笔", "右键", "远程键盘输入已禁用"] {
        precondition(alert.informativeText.contains(scope))
    }
    precondition(alert.buttons[0].keyEquivalent == "\r")
    precondition(alert.window.defaultButtonCell === alert.buttons[0].cell)
    precondition(alert.buttons.dropFirst().allSatisfy { $0.keyEquivalent != "\r" })
    precondition(PairingPrompt.decision(for: .alertFirstButtonReturn) == .rejectOnce)
    precondition(PairingPrompt.decision(for: .alertSecondButtonReturn) == .sessionOnly)
    precondition(PairingPrompt.decision(for: .alertThirdButtonReturn) == .trust)
    precondition(PairingPrompt.decision(for: .init(rawValue: 1003)) == .reject)
    precondition(PairingPrompt.decision(for: .abort) == .rejectOnce)
    print("  ✅ pairing Return and dismissal reject once, explicit grants and blacklist")
}
MainActor.assumeIsolated { checkApproval() }

// Check only this test process's interaction policy. Never access user items.
import Security
precondition(PairKeychain.noninteractive)
var canPrompt = DarwinBoolean(true)
precondition(SecKeychainGetUserInteractionAllowed(&canPrompt) == errSecSuccess && !canPrompt.boolValue)
print("  ✅ Mac pairing disables system prompts and skips the virtual display even when primary")
let suite = "OmniDisplayInputTests." + UUID().uuidString
let prefs = UserDefaults(suiteName: suite)!
defer { prefs.removePersistentDomain(forName: suite) }
for standby in [true, false] {
    let manager = PairingManager(store: prefs, tokens: TestTokens())
    AgentRuntime(options: .init(), pairing: manager).checkDisconnect(standby: standby)
}
print("  ✅ USB loss releases held buttons and keys with and without standby control")
AgentRuntime(options: .init(), pairing: PairingManager(store: prefs, tokens: TestTokens())).checkOrphanedStream()
print("  ✅ USB recovery cancels cleanup and an orphaned TLS socket cannot keep encoding alive")
AgentRuntime(options: .init(), pairing: PairingManager(store: prefs, tokens: TestTokens())).checkCaptureFailure()
print("  ✅ capture failure stops streaming and clears the input target")
AgentRuntime(options: .init(), pairing: PairingManager(store: prefs, tokens: TestTokens())).checkCompetingApproval()
print("  ✅ competing approvals reply busy only to the live requester")
AgentRuntime(options: .init(), pairing: PairingManager(store: prefs, tokens: TestTokens())).checkStatsOwnership()
print("  ✅ one serialized snapshot feeds adaptation and UI, with no late updates after stop")

var commands = ModeCommands()
var received: [[Int]] = []
func record(_ w: Int, _ h: Int) { received.append([w, h]) }
commands.append(Data("{\"cmd\":\"mo".utf8), apply: record)
precondition(received.isEmpty)
commands.append(Data("de\",\"w\":1280,\"h\":960}\nbad\n{\"cmd\":\"mode\",\"w\":960,\"h\":1280}\n".utf8), apply: record)
precondition(received == [[1280, 960], [960, 1280]])
print("  ✅ partial, invalid and batched display mode commands")

let isolatedDisplay = VDHandle(displayID: 0, pid: 0, product: 0, serial: 0, w: 0, h: 0, adopted: false)
AgentRuntime(options: .init(), pairing: PairingManager(store: prefs, tokens: TestTokens()),
             vd: isolatedDisplay).checkVerificationLifetime()
print("  ✅ verification expires on last disconnect or service stop")

for revoke in [false, true] {
    let store = TestTokens()
    AgentRuntime(options: .init(), pairing: PairingManager(store: prefs, tokens: store),
                 vd: isolatedDisplay).checkHandoffAfterLoss(store: store, revoke: revoke)
}
print("  ✅ dual-route loss stops capture, short handoff checks full trust, timeout, revocation and stop")

final class BlockingStore: TokenStore {
    private let lock = NSLock()
    private var records: [String: String] = [:]
    var items: [String: String] { lock.withLock { records } }
    var blockNext = false
    let entered = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    func pause() {
        let shouldBlock = lock.withLock {
            defer { blockNext = false }
            return blockNext
        }
        guard shouldBlock else { return }
        entered.signal()
        precondition(resume.wait(timeout: .now() + 3) == .success, "credential I/O blocked the UI or stop")
    }
    func read(_ account: String) -> String? { pause(); return items[account] }
    func write(_ token: String, for account: String) -> Bool { pause(); lock.withLock { records[account] = token }; return true }
    func remove(_ account: String) -> Bool { lock.withLock { records[account] = nil }; return true }
}
for write in [false, true] {
    for revoke in [false, true] {
        let store = BlockingStore()
        AgentRuntime(options: .init(), pairing: PairingManager(store: prefs, tokens: store),
                     vd: isolatedDisplay).checkSlowCredentials(store, write: write, revoke: revoke)
    }
}
print("  ✅ blocked reads and writes allow restart, new approval and fresh verification without stale grants")
AgentRuntime(options: .init(), pairing: PairingManager(store: prefs, tokens: TestTokens()),
             vd: isolatedDisplay).checkRemoteInput()
print("  ✅ remote keyboard blocked, renderer failure releases a held pointer exactly once")

let route = USBTransport()
var handlers = USBTransport.Callbacks()
let peer = UUID()
var messages = 0
var proofs = 0
handlers.onChallenge = { challenge in ["t": "usbProof", "nonce": challenge] }
handlers.onMessage = { id, msg in
    precondition(id == peer && msg["t"] as? String == "hello")
    messages += 1
}
route.routeControl(["t": "usbChallenge", "nonce": "test"], from: peer, callbacks: handlers) { reply in
    precondition(reply["nonce"] as? String == "test")
    proofs += 1
}
route.routeControl(["t": "usbChallenge"], from: peer, callbacks: handlers) { _ in fatalError("malformed challenge") }
route.routeControl(["t": "hello"], from: peer, callbacks: handlers) { _ in fatalError("unexpected response") }
precondition(proofs == 1 && messages == 1 && !route.isAuthorized)
print("  ✅ USB proof does not wait on the session queue or authorize the tunnel")

func checkDuplicatePrompts() {
    let manager = PairingManager(store: prefs, tokens: TestTokens())
    for source in ["USB", "WiFi"] {
        var prompts = [String]()
        var resolve: ((PairingManager.ApprovalResult) -> Void)?
        manager.approvalUI = { fp, _, _, current, completion in
            precondition(current())
            prompts.append(fp)
            if fp == "A" { resolve = completion }
        }
        let wifi = PairingManager.ApprovalOwner.wifi(ObjectIdentifier(manager))
        let usb = PairingManager.ApprovalOwner.usb(UUID())
        let owner = DispatchSemaphore(value: 0)
        let duplicate = DispatchSemaphore(value: 0)
        manager.requestApproval(fingerprint: "A", name: "test", owner: source == "USB" ? usb : wifi) { result in
            precondition(result == .rejectOnce)
            owner.signal()
        }
        manager.requestApproval(fingerprint: "A", name: "test", owner: source == "USB" ? wifi : usb) { result in
            precondition(result == .pending)
            duplicate.signal()
        }
        manager.requestApproval(fingerprint: source, name: "other", owner: .usb(UUID())) { _ in fatalError("unrelated request") }
        precondition(prompts == ["A", source] && duplicate.wait(timeout: .now()) == .success)
        precondition(owner.wait(timeout: .now()) == .timedOut)
        resolve?(.rejectOnce)
        precondition(owner.wait(timeout: .now()) == .success)
    }
}
checkDuplicatePrompts()
print("  ✅ duplicate route cannot cancel or inherit another approval")

func checkReentry() {
    let store = TestTokens()
    let manager = PairingManager(store: prefs, tokens: store)
    let id = UUID().uuidString
    let original = manager.trust(fingerprint: id, name: "Pad")!
    let queue = DispatchQueue(label: "test.reentry")
    let worker = DispatchQueue(label: "test.reentry.io")
    let approval = DispatchSemaphore(value: 0)
    store.readable = false
    store.available = false
    queue.sync {
        manager.verify(fingerprint: id, token: original, name: "Pad", on: queue,
                       worker: worker, current: { true }, active: { nil }) { verdict in
            guard case .needsApproval = verdict else { fatalError("unreadable credential silently accepted or stalled") }
            approval.signal()
        }
    }
    precondition(approval.wait(timeout: .now() + 2) == .success)
    precondition(manager.trust(fingerprint: id, name: "Pad") == nil)
    precondition(Array(store.items.values) == [original])
    store.available = true
    store.readable = true
    let replacement = manager.trust(fingerprint: id, name: "Pad")!
    guard case .trusted = manager.check(fingerprint: id, token: replacement, name: "Pad"),
          case .needsApproval = manager.check(fingerprint: id, token: original, name: "Pad")
    else { fatalError("remembering a new grant must replace the previous credential") }
    manager.remove(fingerprint: id)
    manager.drainCredentials()
}
checkReentry()
print("  ✅ reconnect requires explicit approval when silent verification fails and preserves trust on failed save")

func checkCredentialTimeout(write: Bool) {
    let store = BlockingStore()
    let manager = PairingManager(store: prefs, tokens: store, credentialTimeout: .milliseconds(250))
    let id = UUID().uuidString
    let token = manager.trust(fingerprint: id, name: "original")!
    let queue = DispatchQueue(label: "test.timeout")
    let worker = DispatchQueue(label: "test.timeout.io")
    let result = DispatchSemaphore(value: 0)
    store.blockNext = true
    queue.sync {
        if write {
            manager.remember(fingerprint: id, name: "stale", on: queue, worker: worker, current: { true }) { grant in
                precondition(grant == nil)
                result.signal()
            }
        } else {
            manager.verify(fingerprint: id, token: token, name: "stale", on: queue, worker: worker,
                           current: { true }, active: { nil }) { verdict in
                guard case .storageUnavailable = verdict else { fatalError("late verification") }
                result.signal()
            }
        }
    }
    precondition(store.entered.wait(timeout: .now() + 1) == .success)
    precondition(result.wait(timeout: .now() + 1) == .success)
    store.resume.signal()
    worker.sync {}
    manager.drainCredentials()
    precondition(result.wait(timeout: .now()) == .timedOut)
    precondition(manager.trusted.first { $0.fingerprint == id }?.name == "original")
    precondition(Array(store.items.values) == [token])
    manager.remove(fingerprint: id)
    manager.drainCredentials()
}
for write in [false, true] { checkCredentialTimeout(write: write) }
print("  ✅ Keychain timeout completes once and ignores late reads and writes")

for _ in 1...3 {
    AgentRuntime(options: .init(), pairing: PairingManager(store: prefs, tokens: TestTokens()),
                 vd: isolatedDisplay).checkRouteOwnership()
}
print("  ✅ approval ownership, disconnect, delayed decisions, stop before display startup and standby commands")

let bounds = CGRect(x: -1920, y: -1440, width: 1920, height: 1440)
precondition(InputInjector.position(x: 1, y: 1, in: bounds) == CGPoint(x: -1, y: -1))
precondition(InputInjector.position(x: 0.5, y: 0.5, in: bounds) == CGPoint(x: -960, y: -720))
for value: Double in [-0.01, 1.01, .nan, .infinity] {
    precondition(InputInjector.position(x: value, y: 0, in: bounds) == nil)
}
precondition(InputInjector.position(x: 0, y: 0, in: .zero) == nil)
print("  ✅ input stays inside the final pixel, including displays left or above the primary")
