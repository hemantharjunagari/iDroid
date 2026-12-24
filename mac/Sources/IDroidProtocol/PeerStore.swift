import Foundation

public struct TrustedPeer: Codable, Equatable, Sendable {
    public let deviceId: String
    public let name: String
    public let os: String
    public let certFingerprintHex: String
    public let pairedAtMs: Int64

    public init(
        deviceId: String,
        name: String,
        os: String,
        certFingerprintHex: String,
        pairedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.deviceId = deviceId
        self.name = name
        self.os = os
        self.certFingerprintHex = certFingerprintHex.lowercased()
        self.pairedAtMs = pairedAtMs
    }
}

/// Thread-safe persistent store of pinned peer certificates.
public final class PeerStore {
    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.idroid.peerstore")
    private var peers: [String: TrustedPeer] = [:]

    public init(fileURL: URL) {
        self.fileURL = fileURL
        load()
    }

    public static func defaultStoreURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("iDroid", isDirectory: true)
            .appendingPathComponent("trusted_peers.json")
    }

    public func allPeers() -> [TrustedPeer] {
        queue.sync { Array(peers.values).sorted { $0.pairedAtMs > $1.pairedAtMs } }
    }

    public func isTrusted(fingerprintHex: String) -> Bool {
        let key = fingerprintHex.lowercased()
        return queue.sync { peers[key] != nil }
    }

    public func peer(forFingerprintHex fingerprintHex: String) -> TrustedPeer? {
        queue.sync { peers[fingerprintHex.lowercased()] }
    }

    public func save(peer: TrustedPeer) {
        queue.sync {
            peers[peer.certFingerprintHex.lowercased()] = peer
            persistLocked()
        }
    }

    public func remove(fingerprintHex: String) {
        queue.sync {
            peers.removeValue(forKey: fingerprintHex.lowercased())
            persistLocked()
        }
    }

    public func removeAll() {
        queue.sync {
            peers.removeAll()
            persistLocked()
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([TrustedPeer].self, from: data) else {
            return
        }
        for peer in decoded {
            peers[peer.certFingerprintHex.lowercased()] = peer
        }
    }

    private func persistLocked() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(Array(peers.values)) else { return }
        try? data.write(to: fileURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
