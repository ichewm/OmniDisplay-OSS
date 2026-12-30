// PairingManager.swift — S1 pairing/trust/blacklist management (v2: three-state trust + Keychain + audit log)
//
// Trust model:
//   trust (remember device)    → store fingerprint + token; auto-admit afterwards
//   sessionOnly (this time)    → admit only the current connection
//   reject                     → blacklist the fingerprint
// Token storage: Keychain (sensitive); device metadata: UserDefaults.

import Foundation
import Security
import CryptoKit
import os

// plock protects device metadata. pendingLock protects approval registration.
// Migration and deletion share one queue. Each runtime serializes its own
// interactive reads and writes. Replacement accounts are unique per grant.
final class PairingManager: @unchecked Sendable {

    struct Device: Codable, Identifiable {
        var id: String { fingerprint }
        let fingerprint: String
        var name: String
        var trustedAt: Date
        var lastSeen: Date
        /// Renamed by the user on the Mac → no longer overwritten by the generic name
        /// reported by the device ("iPad"). (Optional: decodes as nil for legacy data
        /// without this field.)
        var renamed: Bool?
        // Older installations keyed credentials directly by fingerprint.
        var account: String?
        var credentialAccount: String { account ?? fingerprint }
    }

    /// Only a successful Keychain check can issue this in-memory verifier.
    /// A second transport still has to present the same full credential.
    struct Verification: Equatable {
        fileprivate let fingerprint: String
        fileprivate let trustedAt: Date
        fileprivate let digest: SHA256.Digest

        fileprivate init(device: Device, token: String) {
            fingerprint = device.fingerprint
            trustedAt = device.trustedAt
            digest = SHA256.hash(data: Data(token.utf8))
        }
    }

    enum Verdict {
        case trusted(Verification)
        case needsApproval
        case denied
        case storageUnavailable
    }

    enum ApprovalResult {
        case pending          // a different route owns the prompt, no authorization
        case trust            // allow and remember
        case sessionOnly      // allow this session only
        case rejectOnce       // reject this once (not blacklisted; ask again next time)
        case reject           // reject forever (blacklisted; silently deny later requests)
    }

    enum ApprovalOwner: Equatable, Sendable {
        case wifi(ObjectIdentifier)
        case usb(UUID)
    }

    private struct PendingApproval {
        let id = UUID()
        let owner: ApprovalOwner
    }

    typealias ApprovalHandler = (_ fingerprint: String, _ name: String, _ source: String,
                                  _ current: @escaping @Sendable () -> Bool,
                                  _ completion: @escaping @Sendable (ApprovalResult) -> Void) -> Void

    private var approvalHandler: ApprovalHandler?
    var approvalUI: ApprovalHandler? {
        get { pendingLock.withLock { approvalHandler } }
        set { pendingLock.withLock { approvalHandler = newValue } }
    }

    // A self-reported fingerprint cannot bind a second transport to an
    // outstanding approval. A duplicate retries after the first decision.
    private var pendingApprovals: [String: PendingApproval] = [:]
    private let pendingLock = NSLock()

    // Both the UI and the runtime read pairing metadata. Locked helpers
    // operate on the backing arrays directly to avoid recursive locking.
    private let plock = NSLock()
    // Never hold plock across a system prompt. Bound concurrent calls even
    // if the service is repeatedly restarted while the Keychain is locked.
    private let ioSlots = DispatchSemaphore(value: 2)
    private let credentials = DispatchQueue(label: "omnidisplay.credentials")
    private var revoked = [String: UUID]()

    func revision(_ fp: String) -> UUID? { plock.withLock { revoked[fp] } }

    private func revokeLocked(_ fp: String) {
        pendingLock.withLock { pendingApprovals[fp] = nil }
        revoked[fp] = UUID()
        legacyTokens[fp] = nil
        guard let account = _trusted.first(where: { $0.fingerprint == fp })?.credentialAccount else { return }
        _trusted.removeAll { $0.fingerprint == fp }
        erase(account)
    }

    private func erase(_ account: String) {
        credentials.async {
            if !self.tokens.remove(account) {
                AgentLog.shared.warn("pair", "could not remove saved credential")
            }
        }
    }

    private var _trusted: [Device] = []
    var trusted: [Device] { plock.lock(); defer { plock.unlock() }; return _trusted }
    /// Blacklist entries (since v0.8 with device name/time for direct UI display; legacy
    /// format auto-migrates).
    struct BlacklistEntry: Codable, Identifiable {
        let fp: String
        var name: String
        var at: Date
        var id: String { fp }
    }
    private var _blacklist: [BlacklistEntry] = []
    var blacklistEntries: [BlacklistEntry] { plock.lock(); defer { plock.unlock() }; return _blacklist }
    /// Fingerprint set (for verdicts; keeps the old API shape).
    var blacklist: [String] { blacklistEntries.map(\.fp) }

    private let store: UserDefaults
    private let tokens: TokenStore
    private let credentialTimeout: DispatchTimeInterval
    private var legacyTokens: [String: String] = [:]
    private let keyTrusted = "omnidisplay.trusted"
    private let keyBlacklist = "omnidisplay.blacklist"
    private let auditLog: RollingLog

    init(store: UserDefaults = .standard, tokens: TokenStore = PairKeychain(service: "io.omnidisplay.pairtoken"),
         credentialTimeout: DispatchTimeInterval = .seconds(10)) {
        self.credentialTimeout = credentialTimeout
        self.store = store
        self.tokens = tokens
        auditLog = RollingLog(path: NSHomeDirectory() + "/Library/Logs/OmniDisplay/pair-audit.log", limit: 512_000)
        load()
        if !legacyTokens.isEmpty { credentials.async { self.retryMigration() } }
    }

    // MARK: - Verdict

    // Only a previously verified, still trusted record can authorize a
    // handoff. A ticket by itself never establishes trust.
    func matches(_ verification: Verification, fingerprint fp: String, token: String) -> Bool {
        guard !token.isEmpty, verification.fingerprint == fp else { return false }
        return plock.withLock {
            guard !_blacklist.contains(where: { $0.fp == fp }),
                  let device = _trusted.first(where: { $0.fingerprint == fp }) else { return false }
            return Verification(device: device, token: token) == verification
        }
    }

    // A system prompt cannot be cancelled. Bound both the queue wait and
    // the call, discard late results, and never publish a timed-out grant.
    private func withCredentials<Value: Sendable>(
        on queue: DispatchQueue, worker: DispatchQueue, current: @escaping @Sendable () -> Bool,
        timeout: @escaping @Sendable () -> Void,
        operation: @escaping @Sendable (Verification?) -> Value,
        active: @escaping @Sendable () -> Verification? = { nil },
        finish: @escaping @Sendable (Value, Bool) -> Void
    ) {
        let pending = OSAllocatedUnfairLock(initialState: true)
        @Sendable func claim() -> Bool {
            pending.withLock { open in
                defer { open = false }
                return open
            }
        }
        queue.asyncAfter(deadline: .now() + credentialTimeout) {
            guard claim(), current() else { return }
            AgentLog.shared.warn("pair", "credential access timed out")
            timeout()
        }
        worker.async {
            let state = queue.sync { (pending.withLock { $0 } && current(), active()) }
            guard state.0 else { _ = claim(); return }
            guard self.ioSlots.wait(timeout: .now()) == .success else {
                queue.sync { if claim(), current() { timeout() } }
                return
            }
            let value = operation(state.1)
            self.ioSlots.signal()
            queue.sync { finish(value, claim() && current()) }
        }
    }

    func verify(fingerprint fp: String, token: String, name: String, on queue: DispatchQueue,
                worker: DispatchQueue, current: @escaping @Sendable () -> Bool, active: @escaping @Sendable () -> Verification?,
                completion: @escaping @Sendable (Verdict) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard current() else { return }
        // Missing credentials, revoked devices and verified handoffs require
        // no system prompt. Keep them independent of any earlier Keychain I/O.
        if let result = checkCredential(fp, token, active(), allowRead: false) {
            completion(recordVerified(result, name: name))
            return
        }
        withCredentials(on: queue, worker: worker, current: current, timeout: { completion(.storageUnavailable) },
                        operation: { self.readCredential(fp, token, $0) }, active: active) { result, live in
            if live { completion(self.recordVerified(result, name: name)) }
        }
    }

    private func readCredential(_ fp: String, _ token: String, _ active: Verification?) -> Verdict {
        if plock.withLock({ legacyTokens[fp] != nil }) {
            credentials.sync { retryMigration() }
        }
        return checkCredential(fp, token, active, allowRead: true) ?? .storageUnavailable
    }

    // nil means the current trust record requires an actual Keychain read.
    private func checkCredential(_ fp: String, _ token: String,
                                 _ active: Verification?, allowRead: Bool) -> Verdict? {
        let snapshot = plock.withLock {
            (_blacklist.contains { $0.fp == fp }, _trusted.first { $0.fingerprint == fp })
        }
        guard !fp.isEmpty, !snapshot.0 else { return .denied }
        guard !token.isEmpty, let device = snapshot.1 else { return .needsApproval }
        let candidate = Verification(device: device, token: token)
        if let active, active.fingerprint == fp, active.trustedAt == device.trustedAt {
            guard candidate == active else { return .needsApproval }
            AgentLog.shared.info("pair", "second channel verified against active session")
        } else {
            guard allowRead else { return nil }
            guard let saved = tokens.read(device.credentialAccount) else {
                AgentLog.shared.info("pair", "saved credential unavailable, requesting explicit approval")
                return .needsApproval
            }
            guard saved == token else { return .needsApproval }
        }
        return .trusted(candidate)
    }

    private func recordVerified(_ result: Verdict, name: String) -> Verdict {
        guard case .trusted(let candidate) = result else { return result }
        return plock.withLock {
            guard let index = _trusted.firstIndex(where: {
                $0.fingerprint == candidate.fingerprint && $0.trustedAt == candidate.trustedAt
            }) else { return .denied }
            _trusted[index].lastSeen = Date()
            if _trusted[index].renamed != true { _trusted[index].name = name }
            save()
            return .trusted(candidate)
        }
    }

    // A prompt is owned by one live route. A delayed dismissal from an old
    // window must never resolve a new request for the same fingerprint.
    func cancelApprovals(for owner: ApprovalOwner? = nil) {
        pendingLock.withLock {
            if let owner {
                pendingApprovals = pendingApprovals.filter { $0.value.owner != owner }
            } else {
                pendingApprovals.removeAll()
            }
        }
    }

    func requestApproval(fingerprint: String, name: String, owner: ApprovalOwner,
                         completion: @escaping @Sendable (ApprovalResult) -> Void) {
        guard let ui = approvalUI else { return completion(.rejectOnce) }
        let source: String
        switch owner {
        case .usb: source = "USB"
        case .wifi: source = "WiFi"
        }
        let request = PendingApproval(owner: owner)
        let registered = pendingLock.withLock {
            guard pendingApprovals[fingerprint] == nil else { return false }
            pendingApprovals[fingerprint] = request
            return true
        }
        guard registered else { return completion(.pending) }
        ui(fingerprint, name, source, { [weak self] in
            guard let self else { return false }
            return self.pendingLock.withLock { self.pendingApprovals[fingerprint]?.id == request.id }
        }) { [weak self] result in
            guard let self else { return }
            let claimed = self.pendingLock.withLock {
                guard self.pendingApprovals[fingerprint]?.id == request.id else { return false }
                self.pendingApprovals[fingerprint] = nil
                return true
            }
            guard claimed else { return }
            self.audit("\(result) src=\(source) fp=\(fingerprint.prefix(8))…")
            completion(result)
        }
    }

    // MARK: - Trust operations

    // Stage a replacement separately. Cancelling an approval during Keychain
    // access must leave any existing pairing intact.
    struct Grant {
        let token: String
        let verification: Verification
        fileprivate let device: Device
    }

    private func stage(_ fp: String, _ name: String) -> Grant? {
        if plock.withLock({ !legacyTokens.isEmpty }) {
            credentials.async { self.retryMigration() }
        }
        let device = Device(fingerprint: fp, name: name, trustedAt: Date(), lastSeen: Date(),
                            account: UUID().uuidString)
        guard !fp.isEmpty, let token = Self.generateToken(),
              tokens.write(token, for: device.credentialAccount) else { return nil }
        return Grant(token: token, verification: Verification(device: device, token: token), device: device)
    }

    private func commit(_ grant: Grant, revision: UUID?) -> Bool {
        plock.withLock {
            let fp = grant.device.fingerprint
            guard revoked[fp] == revision, !_blacklist.contains(where: { $0.fp == fp }) else { return false }
            let old = _trusted.first { $0.fingerprint == fp }
            legacyTokens[fp] = nil
            _trusted.removeAll { $0.fingerprint == fp }
            _trusted.append(grant.device)
            save()
            if let old { erase(old.credentialAccount) }
            return true
        }
    }

    func remember(fingerprint fp: String, name: String, on queue: DispatchQueue,
                  worker: DispatchQueue, current: @escaping @Sendable () -> Bool, completion: @escaping @Sendable (Grant?) -> Void) {
        let version = revision(fp)
        withCredentials(on: queue, worker: worker, current: current, timeout: { completion(nil) },
                        operation: { _ in self.stage(fp, name) }) { grant, live in
            if live, let grant, self.commit(grant, revision: version) {
                completion(grant)
            } else {
                if let grant { self.erase(grant.device.credentialAccount) }
                if live { completion(nil) }
            }
        }
    }

    #if PAIRING_TESTS
    func drainCredentials() { credentials.sync {} }

    func check(fingerprint: String, token: String, name: String, active: Verification? = nil) -> Verdict {
        drainCredentials()
        return recordVerified(readCredential(fingerprint, token, active), name: name)
    }

    func trust(fingerprint fp: String, name: String) -> String? {
        let version = revision(fp)
        drainCredentials()
        let grant = stage(fp, name)
        drainCredentials()
        guard let grant, commit(grant, revision: version) else { return nil }
        return grant.token
    }
    #endif

    func blacklist(fingerprint: String, name: String = "") {
        plock.lock(); defer { plock.unlock() }
        guard !fingerprint.isEmpty else { return }
        revokeLocked(fingerprint)
        if let i = _blacklist.firstIndex(where: { $0.fp == fingerprint }) {
            var e = _blacklist[i]
            if !name.isEmpty { e.name = name }
            e.at = Date()
            _blacklist[i] = e
        } else {
            _blacklist.append(BlacklistEntry(fp: fingerprint, name: name, at: Date()))
        }
        save()
    }

    /// Rename (display name on the Mac, to tell apart multiple similar devices — the
    /// iOS-reported device name may be the generic "iPad"). After a rename the device's
    /// reported name no longer overwrites it.
    func rename(fingerprint: String, name: String) {
        plock.lock(); defer { plock.unlock() }
        guard let i = _trusted.firstIndex(where: { $0.fingerprint == fingerprint }) else { return }
        _trusted[i].name = name
        _trusted[i].renamed = true
        save()
    }

    /// Remove (revoke trust): delete the trust record; the next connection asks again.
    func remove(fingerprint: String) {
        plock.lock(); defer { plock.unlock() }
        revokeLocked(fingerprint)
        _blacklist.removeAll { $0.fp == fingerprint }
        save()
    }

    func unblacklist(_ fp: String) {
        plock.lock(); defer { plock.unlock() }
        _blacklist.removeAll { $0.fp == fp }
        save()
    }

    // MARK: - Persistence (metadata)

    private func load() {
        plock.lock(); defer { plock.unlock() }
        if let d = store.data(forKey: keyTrusted),
           let list = try? JSONDecoder().decode([Device].self, from: d) {
            _trusted = list
            struct Legacy: Decodable { let fingerprint: String; let token: String? }
            if let old = try? JSONDecoder().decode([Legacy].self, from: d) {
                for record in old {
                    if let token = record.token, !token.isEmpty { legacyTokens[record.fingerprint] = token }
                }
            }
        }
        // New format (with device name/time) first; legacy format (plain fingerprint
        // array) auto-migrates.
        if let d = store.data(forKey: keyBlacklist),
           let list = try? JSONDecoder().decode([BlacklistEntry].self, from: d) {
            _blacklist = list
        } else if let legacy = store.stringArray(forKey: keyBlacklist), !legacy.isEmpty {
            _blacklist = legacy.map { BlacklistEntry(fp: $0, name: "", at: Date()) }
            save()
        }
    }

    // Retry after unlock without restarting the app. Only successful writes
    // remove a legacy value, and one unavailable item cannot block other devices.
    private func retryMigration() {
        let pending = plock.withLock { legacyTokens }
        for (account, token) in pending {
            guard tokens.read(account) == token || tokens.write(token, for: account) else {
                AgentLog.shared.warn("pair", "Keychain unavailable. Credential migration deferred.")
                continue
            }
            plock.withLock {
                guard legacyTokens[account] == token else { return }
                legacyTokens[account] = nil
                saveDevicesLocked()
            }
        }
    }

    // Preserve the flat legacy schema only for credentials still awaiting migration.
    private struct StoredDevice: Encodable {
        let device: Device
        let token: String?
        enum CodingKeys: String, CodingKey { case token }

        func encode(to encoder: Encoder) throws {
            try device.encode(to: encoder)
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encodeIfPresent(token, forKey: .token)
        }
    }

    private func saveDevicesLocked() {
        let rows = _trusted.map { StoredDevice(device: $0, token: legacyTokens[$0.fingerprint]) }
        do {
            store.set(try JSONEncoder().encode(rows), forKey: keyTrusted)
        } catch {
            AgentLog.shared.error("pair", "Could not persist device metadata")
        }
    }

    private func save() {
        saveDevicesLocked()
        if let d = try? JSONEncoder().encode(_blacklist) { store.set(d, forKey: keyBlacklist) }
    }

    // MARK: - Audit log

    private func audit(_ line: String) {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm:ss"
        auditLog.append("\(df.string(from: Date())) \(line)")
    }

    private static func generateToken() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
