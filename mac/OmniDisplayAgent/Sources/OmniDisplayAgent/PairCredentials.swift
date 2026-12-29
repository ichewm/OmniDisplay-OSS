import Foundation
import Security
import CryptoKit

/// Metadata and certificate pins can be listed without reading a pairing secret.
protocol TokenStore {
    func read(_ account: String) -> String?
    func write(_ token: String, for account: String) -> Bool
    @discardableResult func remove(_ account: String) -> Bool
}

struct PairKeychain: TokenStore {
    let service: String

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func read(_ account: String) -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ token: String, for account: String) -> Bool {
        guard !token.isEmpty else { return false }
        let request = query(account)
        let attrs: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(request as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(request.merging(attrs) { _, new in new } as CFDictionary, nil)
        }
        return status == errSecSuccess && read(account) == token
    }

    func remove(_ account: String) -> Bool {
        let status = SecItemDelete(query(account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// A local USB connection must prove it owns the certificate seen over TLS.
/// Only a fixed, domain-separated challenge is signed. The device never sends
/// its saved pairing credential to an unverified tunnel.
enum USBIdentity {
    private static let algorithm = SecKeyAlgorithm.rsaSignatureMessagePKCS1v15SHA256

    private static func message(_ nonce: String) -> CFData {
        Data(("OmniDisplay USB v1 " + nonce).utf8) as CFData
    }

    static func proof(identity: SecIdentity, nonce: String) -> [String: Any]? {
        var key: SecKey?
        var certificate: SecCertificate?
        guard UUID(uuidString: nonce) != nil,
              SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate,
              SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key,
              let signature = SecKeyCreateSignature(key, algorithm, message(nonce), nil) else { return nil }
        return ["t": "usbProof", "certificate": (SecCertificateCopyData(certificate) as Data).base64EncodedString(),
                "signature": (signature as Data).base64EncodedString()]
    }

    static func verify(_ proof: [String: Any], nonce: String, pin: String) -> Bool {
        guard let encoded = proof["certificate"] as? String, let der = Data(base64Encoded: encoded),
              SHA256.hash(data: der).map({ String(format: "%02x", $0) }).joined() == pin,
              let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let key = SecCertificateCopyKey(certificate),
              let text = proof["signature"] as? String, let signature = Data(base64Encoded: text)
        else { return false }
        return SecKeyVerifySignature(key, algorithm, message(nonce), signature as CFData, nil)
    }
}
