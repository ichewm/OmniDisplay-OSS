// Persist the key and certificate as owner-only PEM files. The PKCS#12
// container is temporary. Keep the RSA and legacy import options compatible
// with the system importer. A changed certificate requires explicit re-pairing.

import Foundation
import Security
import CryptoKit

enum IdentityError: Error, CustomStringConvertible {
    case opensslFailed(String)
    case importFailed(OSStatus)
    case incompleteIdentity
    var description: String {
        switch self {
        case .incompleteIdentity: return "Incomplete local identity. Restore the original certificate and key together."
        case .opensslFailed(let s): return "openssl: \(s)"
        case .importFailed(let st): return "SecPKCS12Import: \(st)"
        }
    }
}

enum AgentIdentity {

    static var persistenceDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OmniDisplay", isDirectory: true)
        return dir
    }

    static func prepareFiles(in dir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let key = dir.appendingPathComponent("agent-key.pem")
        let cert = dir.appendingPathComponent("agent-cert.pem")
        let hasKey = fm.fileExists(atPath: key.path)
        let hasCert = fm.fileExists(atPath: cert.path)
        guard hasKey == hasCert else { throw IdentityError.incompleteIdentity }
        if !hasKey {
            let staging = dir.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: staging, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: staging) }
            let newKey = staging.appendingPathComponent("key.pem")
            let newCert = staging.appendingPathComponent("cert.pem")
            try generatePEMs(keyPath: newKey.path, certPath: newCert.path)
            try fm.moveItem(at: newKey, to: key)
            do { try fm.moveItem(at: newCert, to: cert) }
            catch {
                try? fm.removeItem(at: key)
                throw error
            }
        }
        for file in [key, cert] {
            let attributes = try fm.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.intValue ?? 0 > 0 else {
                throw IdentityError.incompleteIdentity
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }

    static func make() throws -> SecIdentity {
        let dir = persistenceDir
        try prepareFiles(in: dir)
        let keyPem = dir.appendingPathComponent("agent-key.pem")
        let certPem = dir.appendingPathComponent("agent-cert.pem")
        let passphrase = UUID().uuidString
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }
        let p12Path = tmpDir + "/identity.p12"

        func openssl(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            p.arguments = args
            let input = Pipe()
            p.standardInput = input
            p.standardError = Pipe()
            try p.run()
            input.fileHandleForWriting.write(Data((passphrase + "\n").utf8))
            input.fileHandleForWriting.closeFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                let err = String(data: (p.standardError as! Pipe).fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "?"
                throw IdentityError.opensslFailed(err)
            }
        }

        try openssl(["pkcs12", "-export", "-out", p12Path,
                     "-inkey", keyPem.path, "-in", certPem.path,
                     "-passout", "stdin", "-name", "OmniDisplay-Agent",
                     "-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1"])

        guard let data = FileManager.default.contents(atPath: p12Path) else {
            throw IdentityError.opensslFailed("unreadable temp p12")
        }

        // Import the fresh p12 (same as the original per-session path)
        var items: CFArray?
        var options: [String: Any] = [kSecImportExportPassphrase as String: passphrase]
        if #available(macOS 15, *) { options[kSecImportToMemoryOnly as String] = true }
        let st = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard st == errSecSuccess, let arr = items as? [[String: Any]],
              let raw = arr.first?[kSecImportItemIdentity as String] else {
            throw IdentityError.importFailed(st)
        }
        return unsafeDowncast(raw as AnyObject, to: SecIdentity.self)
    }

    /// Generate a new RSA 2048 identity (10-year cert) and persist as PEM files (0600).
    private static func generatePEMs(keyPath: String, certPath: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = ["req", "-x509", "-newkey", "rsa:2048",
                       "-keyout", keyPath, "-out", certPath,
                       "-days", "3650", "-nodes", "-subj", "/CN=OmniDisplay-Agent"]
        p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let err = String(data: (p.standardError as! Pipe).fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "?"
            throw IdentityError.opensslFailed(err)
        }
        // Lock down permissions (private key!)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: certPath)
    }

    /// SHA-256 fingerprint of the certificate (hex, lowercase).
    static func fingerprintHex(_ identity: SecIdentity) -> String? {
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let c = cert else { return nil }
        let der = SecCertificateCopyData(c) as Data
        return SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }

    /// SHA-256 fingerprint of the persisted certificate PEM (computable without importing).
    static func persistedFingerprintHex() -> String? {
        let certPem = persistenceDir.appendingPathComponent("agent-cert.pem")
        guard let pem = FileManager.default.contents(atPath: certPem.path) else { return nil }
        // Extract DER from PEM (strip header/footer/base64-decode)
        guard let pemStr = String(data: pem, encoding: .utf8),
              let beginRange = pemStr.range(of: "-----BEGIN CERTIFICATE-----"),
              let endRange = pemStr.range(of: "-----END CERTIFICATE-----") else { return nil }
        let b64 = pemStr[beginRange.upperBound..<endRange.lowerBound]
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let der = Data(base64Encoded: b64) else { return nil }
        return SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }
}
