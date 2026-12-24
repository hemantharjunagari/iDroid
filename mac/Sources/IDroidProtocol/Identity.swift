import Foundation
import Security

public struct LocalIdentity {
    public let secIdentity: SecIdentity
    public let certDER: Data
    public let certFingerprintHex: String
    public let deviceId: String

    public init(secIdentity: SecIdentity, certDER: Data) {
        self.secIdentity = secIdentity
        self.certDER = certDER
        self.certFingerprintHex = IDroidCrypto.sha256Hex(certDER)
        self.deviceId = IDroidCrypto.deviceId(fromCertSha256Hex: self.certFingerprintHex)
    }
}

public enum IdentityError: Error, LocalizedError {
    case opensslFailed(String)
    case pkcs12ImportFailed(OSStatus)
    case missingIdentity
    case certificateExtractionFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case let .opensslFailed(msg): return "OpenSSL failed: \(msg)"
        case let .pkcs12ImportFailed(status): return "PKCS12 import failed: OSStatus \(status)"
        case .missingIdentity: return "PKCS12 archive did not contain a SecIdentity"
        case let .certificateExtractionFailed(status): return "Certificate extraction failed: OSStatus \(status)"
        }
    }
}

public enum IdentityManager {
    private static let p12Password = "idroid-local-identity"

    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("iDroid", isDirectory: true)
    }

    /// Loads or generates a persistent self-signed ECDSA P-256 identity inside `directory`.
    public static func loadOrCreate(in directory: URL = defaultDirectory()) throws -> LocalIdentity {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let p12URL = directory.appendingPathComponent("identity.p12")
        if !fm.fileExists(atPath: p12URL.path) {
            try generateSelfSignedP12(outputURL: p12URL)
        }
        let p12Data = try Data(contentsOf: p12URL)
        return try loadFromPKCS12(data: p12Data)
    }

    public static func extractLeafDER(from trust: sec_trust_t) -> Data? {
        let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
        guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }
        return SecCertificateCopyData(leaf) as Data
    }

    public static func authChallengeData(
        serverNonceHex: String,
        clientNonceHex: String,
        serverCertFingerprintHex: String,
        sessionId: String?
    ) -> Data {
        let sid = sessionId ?? ""
        let text = "iDroid-v1-auth|\(serverNonceHex.lowercased())|\(clientNonceHex.lowercased())|\(serverCertFingerprintHex.lowercased())|\(sid)"
        return Data(text.utf8)
    }

    /// Verifies an ASN.1/DER ECDSA P-256 SHA-256 signature against a DER-encoded X.509 certificate.
    public static func verifyClientAuth(
        certDER: Data,
        signatureDER: Data,
        message: Data
    ) -> Bool {
        guard let cert = SecCertificateCreateWithData(nil, certDER as CFData),
              let pubKey = SecCertificateCopyKey(cert) else {
            return false
        }
        var error: Unmanaged<CFError>?
        let ok = SecKeyVerifySignature(
            pubKey,
            .ecdsaSignatureMessageX962SHA256,
            message as CFData,
            signatureDER as CFData,
            &error
        )
        return ok
    }

    private static func loadFromPKCS12(data: Data) throws -> LocalIdentity {
        let options: [String: Any] = [kSecImportExportPassphrase as String: p12Password]
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else {
            throw IdentityError.pkcs12ImportFailed(status)
        }
        guard let array = items as? [[String: Any]],
              let first = array.first,
              let identityRef = first[kSecImportItemIdentity as String] else {
            throw IdentityError.missingIdentity
        }
        let secIdentity = identityRef as! SecIdentity
        var certRef: SecCertificate?
        let certStatus = SecIdentityCopyCertificate(secIdentity, &certRef)
        guard certStatus == errSecSuccess, let cert = certRef else {
            throw IdentityError.certificateExtractionFailed(certStatus)
        }
        let der = SecCertificateCopyData(cert) as Data
        return LocalIdentity(secIdentity: secIdentity, certDER: der)
    }

    private static func generateSelfSignedP12(outputURL: URL) throws {
        let tmpDir = outputURL.deletingLastPathComponent()
            .appendingPathComponent(".tmp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let keyURL = tmpDir.appendingPathComponent("key.pem")
        let certURL = tmpDir.appendingPathComponent("cert.pem")
        let cfgURL = tmpDir.appendingPathComponent("openssl.cnf")
        let hostName = Host.current().localizedName ?? "Mac"
        let asciiScalars = hostName.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == " ") }
        let safeCN = String(String.UnicodeScalarView(asciiScalars))
            .trimmingCharacters(in: .whitespaces)
            .prefix(40)
        let cn = safeCN.isEmpty ? "Mac" : String(safeCN)

        let opensslConfig = """
        [req]
        distinguished_name = dn
        x509_extensions = v3_ext
        prompt = no

        [dn]
        CN = iDroid-\(cn)

        [v3_ext]
        basicConstraints = CA:FALSE
        keyUsage = critical, digitalSignature, keyEncipherment
        extendedKeyUsage = serverAuth, clientAuth
        """
        try opensslConfig.write(to: cfgURL, atomically: true, encoding: .utf8)

        try runOpenSSL(["ecparam", "-genkey", "-name", "prime256v1", "-noout", "-out", keyURL.path])
        try runOpenSSL([
            "req", "-new", "-x509", "-sha256",
            "-key", keyURL.path,
            "-out", certURL.path,
            "-days", "3650",
            "-config", cfgURL.path
        ])
        try runOpenSSL([
            "pkcs12", "-export",
            "-inkey", keyURL.path,
            "-in", certURL.path,
            "-out", outputURL.path,
            "-passout", "pass:\(p12Password)"
        ])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outputURL.path)
    }

    private static func runOpenSSL(_ args: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        proc.arguments = args
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        proc.standardOutput = Pipe()
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8) ?? "exit \(proc.terminationStatus)"
            throw IdentityError.opensslFailed(errText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
