import Foundation

final class TestTokens: TokenStore {
    private let lock = NSLock()
    private var records = [String: String]()
    var items: [String: String] {
        get { lock.withLock { records } }
        set { lock.withLock { records = newValue } }
    }
    var available = true
    var readable = true
    private(set) var reads = 0
    func read(_ account: String) -> String? {
        lock.withLock {
            reads += 1
            return readable ? records[account] : nil
        }
    }
    func write(_ token: String, for account: String) -> Bool {
        guard available else { return false }
        lock.withLock { records[account] = token }
        return true
    }
    func remove(_ account: String) -> Bool { lock.withLock { records[account] = nil }; return true }
}

func checkPairing() throws {
    let suite = "OmniDisplayTests." + UUID().uuidString
    let prefs = UserDefaults(suiteName: suite)!
    defer { prefs.removePersistentDomain(forName: suite) }
    let tokens = TestTokens()
    let key = "omnidisplay.trusted"
    let old: [[String: Any]] = [["name": "Pad", "fingerprint": "id", "trustedAt": 0,
                                "lastSeen": 0, "token": "synthetic-credential"]]
    let legacy = try JSONSerialization.data(withJSONObject: old)
    prefs.set(legacy, forKey: key)
    tokens.available = false
    let failed = PairingManager(store: prefs, tokens: tokens)
    precondition(failed.trust(fingerprint: "other", name: "Other") == nil)
    precondition(prefs.data(forKey: key) == legacy)
    tokens.available = true
    let pairing = PairingManager(store: prefs, tokens: tokens)
    guard case .trusted = pairing.check(fingerprint: "id", token: "synthetic-credential", name: "Pad"),
          case .needsApproval = pairing.check(fingerprint: "id", token: "", name: "Pad")
    else { fatalError("migration or token verification") }
    precondition(prefs.data(forKey: key)!.range(of: Data("synthetic-credential".utf8)) == nil)
    pairing.remove(fingerprint: "id")
    pairing.drainCredentials()
    precondition(tokens.items.isEmpty && pairing.trusted.isEmpty)
    let token = pairing.trust(fingerprint: "id", name: "Pad")!
    precondition(prefs.data(forKey: key)!.range(of: Data(token.utf8)) == nil)
    pairing.blacklist(fingerprint: "id")
    guard case .denied = pairing.check(fingerprint: "id", token: token, name: "Pad"),
          tokens.items.isEmpty else { fatalError("revocation") }
    print("  ✅ pairing migration, storage failure, wrong token, metadata, removal and deny")
}
try checkPairing()

func checkMigrationRecovery() throws {
    let domain = "OmniMigration." + UUID().uuidString
    let prefs = UserDefaults(suiteName: domain)!
    defer { prefs.removePersistentDomain(forName: domain) }
    let key = "omnidisplay.trusted"
    let records: [[String: Any]] = ["keep", "remove", "deny", "ready"].map { id in
        ["name": id, "fingerprint": id, "trustedAt": 0, "lastSeen": 0, "token": "old-" + id]
    }
    prefs.set(try JSONSerialization.data(withJSONObject: records), forKey: key)
    let vault = TestTokens()
    vault.items["ready"] = "old-ready"
    vault.available = false
    let manager = PairingManager(store: prefs, tokens: vault)
    manager.rename(fingerprint: "keep", name: "Renamed")
    manager.remove(fingerprint: "remove")
    manager.blacklist(fingerprint: "deny")
    manager.drainCredentials()
    let waiting = prefs.data(forKey: key)!
    precondition(waiting.range(of: Data("old-keep".utf8)) != nil)
    precondition(waiting.range(of: Data("old-ready".utf8)) == nil)
    precondition(manager.trust(fingerprint: "new", name: "New") == nil)
    vault.available = true
    precondition(manager.trust(fingerprint: "new", name: "New") != nil)
    precondition(vault.items["keep"] == "old-keep")
    precondition(vault.items["remove"] == nil && vault.items["deny"] == nil)
    precondition(prefs.data(forKey: key)!.range(of: Data("old-".utf8)) == nil)
    let restored = PairingManager(store: prefs, tokens: vault)
    precondition(restored.trusted.first { $0.fingerprint == "keep" }?.name == "Renamed")
    precondition(Set(restored.trusted.map(\.fingerprint)) == ["new", "keep", "ready"])
    precondition(restored.blacklist == ["deny"])
    print("  ✅ partial migration retries in place and preserves renames, removals and denials")
}
try checkMigrationRecovery()

func checkVerifiedHandoff() {
    let domain = "OmniHandoff." + UUID().uuidString
    let prefs = UserDefaults(suiteName: domain)!
    defer { prefs.removePersistentDomain(forName: domain) }
    let vault = TestTokens()
    let pairing = PairingManager(store: prefs, tokens: vault)
    let token = pairing.trust(fingerprint: "A", name: "Pad")!
    guard case .trusted(let first) = pairing.check(fingerprint: "A", token: token, name: "Pad"),
          case .trusted = pairing.check(fingerprint: "A", token: token, name: "Pad", active: first),
          case .needsApproval = pairing.check(fingerprint: "A", token: "wrong", name: "Pad", active: first),
          case .needsApproval = pairing.check(fingerprint: "A", token: "", name: "Pad", active: first),
          case .needsApproval = pairing.check(fingerprint: "B", token: token, name: "Pad", active: first)
    else { fatalError("handoff must match both the device and its full credential") }
    precondition(vault.reads == 1, "one Keychain read for two transports")
    guard case .trusted = pairing.check(fingerprint: "A", token: token, name: "Pad")
    else { fatalError("new session") }
    precondition(vault.reads == 2, "new sessions must consult Keychain again")
    pairing.remove(fingerprint: "A")
    guard case .needsApproval = pairing.check(fingerprint: "A", token: token, name: "Pad", active: first)
    else { fatalError("removal must invalidate an in-flight handoff") }
    let replacement = pairing.trust(fingerprint: "A", name: "Pad")!
    guard case .needsApproval = pairing.check(fingerprint: "A", token: token, name: "Pad", active: first),
          case .trusted(let second) = pairing.check(fingerprint: "A", token: replacement, name: "Pad")
    else { fatalError("old credential survived a new pairing") }
    pairing.blacklist(fingerprint: "A")
    guard case .denied = pairing.check(fingerprint: "A", token: replacement, name: "Pad", active: second)
    else { fatalError("blacklisted handoff") }
    print("  ✅ one Keychain read per live handoff, fresh verification after disconnect, revocation wins")
}
checkVerifiedHandoff()
