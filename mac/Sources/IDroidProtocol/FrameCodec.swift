import CryptoKit
import Foundation

public enum IDroidConstants {
    public static let protocolVersion: Int = 1
    public static let serviceType: String = "_idroid._tcp."
    public static let defaultPort: UInt16 = 47821
    public static let headerSize: Int = 5
    public static let maxControlPayloadBytes: Int = 1_048_576      // 1 MiB
    public static let maxDataPayloadBytes: Int = 16_777_216        // 16 MiB
    public static let recommendedFileChunkBytes: Int = 65_536      // 64 KiB
    public static let maxFileChunkBytes: Int = 262_144             // 256 KiB
    public static let idleHeartbeatSeconds: TimeInterval = 30
    public static let batterySaverHeartbeatSeconds: TimeInterval = 60
    public static let pongTimeoutSeconds: TimeInterval = 10
    public static let maxMissedPongs: Int = 3

    // Offline BLE Instant Hotspot GATT UUIDs
    public static let bleServiceUUID = "6944726F-6964-424C-4501-000000000001"
    public static let bleCommandCharUUID = "6944726F-6964-424C-4501-000000000002"
    public static let bleStatusCharUUID = "6944726F-6964-424C-4501-000000000003"
}

public enum FrameType: UInt8, CaseIterable, Sendable {
    // Core & Pairing
    case hello = 0x01
    case pairRequest = 0x02
    case pairResponse = 0x03
    case unpair = 0x04
    case ping = 0x05
    case pong = 0x06
    case error = 0x07
    case clientAuth = 0x08

    // Status & Hotspot
    case statusUpdate = 0x10
    case statusRequest = 0x11
    case hotspotTrigger = 0x12
    case hotspotInfo = 0x13
    case bleKeySync = 0x14

    // Files & Links
    case fileOffer = 0x20
    case fileAccept = 0x21
    case fileReject = 0x22
    case fileChunk = 0x23
    case fileComplete = 0x24
    case fileCancel = 0x25
    case linkShare = 0x26

    // Clipboard
    case clipboardSet = 0x30
    case clipboardRequest = 0x31

    // Notifications & Calls
    case notifPost = 0x40
    case notifDismiss = 0x41
    case notifAction = 0x42
    case callState = 0x43
    case callAction = 0x44

    // SMS
    case smsThreadsReq = 0x50
    case smsThreadsResp = 0x51
    case smsMessagesReq = 0x52
    case smsMessagesResp = 0x53
    case smsSend = 0x54
    case smsSendResult = 0x55

    // Screen Mirroring
    case mirrorStart = 0x60
    case mirrorStop = 0x61
    case mirrorConfig = 0x62
    case videoFrame = 0x63
    case inputEvent = 0x64

    // Continuity Camera
    case cameraStart = 0x70
    case cameraStop = 0x71
    case cameraConfig = 0x72

    // Graceful shutdown
    case bye = 0xFE

    public var isBinaryDataFrame: Bool {
        self == .fileChunk || self == .videoFrame
    }
}

public enum ProtocolError: Error, LocalizedError, Equatable {
    case payloadTooLarge(actual: Int, limit: Int)
    case unknownFrameType(UInt8)
    case truncatedPayload(expected: Int, actual: Int)
    case invalidJSON(String)
    case invalidHex(String)

    public var errorDescription: String? {
        switch self {
        case let .payloadTooLarge(actual, limit):
            return "Frame payload \(actual) bytes exceeds limit \(limit)"
        case let .unknownFrameType(raw):
            return String(format: "Unknown frame type: 0x%02X", raw)
        case let .truncatedPayload(expected, actual):
            return "Truncated payload: expected at least \(expected) bytes, got \(actual)"
        case let .invalidJSON(msg):
            return "Invalid JSON payload: \(msg)"
        case let .invalidHex(msg):
            return "Invalid hex string: \(msg)"
        }
    }
}

public struct RawFrame: Equatable, Sendable {
    public let type: FrameType
    public let payload: Data

    public init(type: FrameType, payload: Data) {
        self.type = type
        self.payload = payload
    }

    public func encode() throws -> Data {
        let limit = type.isBinaryDataFrame
            ? IDroidConstants.maxDataPayloadBytes
            : IDroidConstants.maxControlPayloadBytes
        guard payload.count <= limit else {
            throw ProtocolError.payloadTooLarge(actual: payload.count, limit: limit)
        }
        var out = Data(capacity: IDroidConstants.headerSize + payload.count)
        out.appendBigEndian(UInt32(payload.count))
        out.append(type.rawValue)
        out.append(payload)
        return out
    }

    public static func encodeJSON<T: Encodable>(type: FrameType, value: T) throws -> Data {
        let encoder = JSONEncoder()
        let data = try encoder.encode(value)
        return try RawFrame(type: type, payload: data).encode()
    }

    public func decodeJSON<T: Decodable>(_ dtoType: T.Type) throws -> T {
        do {
            return try JSONDecoder().decode(dtoType, from: payload)
        } catch {
            throw ProtocolError.invalidJSON(error.localizedDescription)
        }
    }
}

/// Incremental big-endian frame decoder for stream sockets (handles partial/coalesced reads).
public final class FrameStreamDecoder {
    private var buffer = Data()

    public init() {}

    public func append(_ data: Data) {
        buffer.append(data)
    }

    public func nextFrame() throws -> RawFrame? {
        guard buffer.count >= IDroidConstants.headerSize else {
            return nil
        }
        let start = buffer.startIndex
        let length = Int(buffer.readUInt32BE(at: start))
        let rawType = buffer[start + 4]

        guard let frameType = FrameType(rawValue: rawType) else {
            throw ProtocolError.unknownFrameType(rawType)
        }

        let limit = frameType.isBinaryDataFrame
            ? IDroidConstants.maxDataPayloadBytes
            : IDroidConstants.maxControlPayloadBytes
        guard length <= limit else {
            throw ProtocolError.payloadTooLarge(actual: length, limit: limit)
        }

        let totalLength = IDroidConstants.headerSize + length
        guard buffer.count >= totalLength else {
            return nil
        }

        let payloadStart = start + IDroidConstants.headerSize
        let payloadEnd = start + totalLength
        let payload = Data(buffer[payloadStart..<payloadEnd])
        buffer.removeSubrange(start..<payloadEnd)
        return RawFrame(type: frameType, payload: payload)
    }

    public func drainAllFrames() throws -> [RawFrame] {
        var frames: [RawFrame] = []
        while let frame = try nextFrame() {
            frames.append(frame)
        }
        return frames
    }
}

// MARK: - Binary Payloads

/// Binary `FILE_CHUNK` (0x23): [8B transferId][4B fileIndex][8B offsetBytes][raw bytes]
public struct FileChunkPayload: Equatable, Sendable {
    public static let headerSize = 20

    public let transferId: UInt64
    public let fileIndex: UInt32
    public let offsetBytes: UInt64
    public let data: Data

    public init(transferId: UInt64, fileIndex: UInt32, offsetBytes: UInt64, data: Data) {
        self.transferId = transferId
        self.fileIndex = fileIndex
        self.offsetBytes = offsetBytes
        self.data = data
    }

    public func encodePayload() -> Data {
        var out = Data(capacity: Self.headerSize + data.count)
        out.appendBigEndian(transferId)
        out.appendBigEndian(fileIndex)
        out.appendBigEndian(offsetBytes)
        out.append(data)
        return out
    }

    public func encodeFrame() throws -> Data {
        try RawFrame(type: .fileChunk, payload: encodePayload()).encode()
    }

    public static func decode(from payload: Data) throws -> FileChunkPayload {
        guard payload.count >= headerSize else {
            throw ProtocolError.truncatedPayload(expected: headerSize, actual: payload.count)
        }
        let s = payload.startIndex
        let transferId = payload.readUInt64BE(at: s)
        let fileIndex = payload.readUInt32BE(at: s + 8)
        let offsetBytes = payload.readUInt64BE(at: s + 12)
        let data = Data(payload[(s + headerSize)...])
        return FileChunkPayload(
            transferId: transferId,
            fileIndex: fileIndex,
            offsetBytes: offsetBytes,
            data: data
        )
    }
}

/// Binary `VIDEO_FRAME` (0x63): [8B ptsUs][1B flags][Annex-B H.264 bytes]
public struct VideoFramePayload: Equatable, Sendable {
    public static let headerSize = 9
    public static let flagKeyframe: UInt8 = 0x01
    public static let flagCodecConfig: UInt8 = 0x02

    public let ptsUs: UInt64
    public let flags: UInt8
    public let nalBytes: Data

    public var isKeyframe: Bool { (flags & Self.flagKeyframe) != 0 }
    public var isCodecConfig: Bool { (flags & Self.flagCodecConfig) != 0 }

    public init(ptsUs: UInt64, flags: UInt8, nalBytes: Data) {
        self.ptsUs = ptsUs
        self.flags = flags
        self.nalBytes = nalBytes
    }

    public func encodePayload() -> Data {
        var out = Data(capacity: Self.headerSize + nalBytes.count)
        out.appendBigEndian(ptsUs)
        out.append(flags)
        out.append(nalBytes)
        return out
    }

    public func encodeFrame() throws -> Data {
        try RawFrame(type: .videoFrame, payload: encodePayload()).encode()
    }

    public static func decode(from payload: Data) throws -> VideoFramePayload {
        guard payload.count >= headerSize else {
            throw ProtocolError.truncatedPayload(expected: headerSize, actual: payload.count)
        }
        let s = payload.startIndex
        let ptsUs = payload.readUInt64BE(at: s)
        let flags = payload[s + 8]
        let nalBytes = Data(payload[(s + headerSize)...])
        return VideoFramePayload(ptsUs: ptsUs, flags: flags, nalBytes: nalBytes)
    }
}

// MARK: - Crypto & SAS Helpers

public enum IDroidCrypto {
    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func deviceId(fromCertSha256Hex hex: String) -> String {
        String(hex.lowercased().prefix(16))
    }

    public static func randomNonceHex(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func computeSasCode(
        fpA: String,
        fpB: String,
        nonceA: String,
        nonceB: String
    ) -> String {
        let sortedFps = [fpA.lowercased(), fpB.lowercased()].sorted()
        let sortedNonces = [nonceA.lowercased(), nonceB.lowercased()].sorted()
        let input = "iDroid-v1-pair|\(sortedFps[0])|\(sortedFps[1])|\(sortedNonces[0])|\(sortedNonces[1])"
        let digest = Array(SHA256.hash(data: Data(input.utf8)))
        let value = (UInt32(digest[0]) << 24)
            | (UInt32(digest[1]) << 16)
            | (UInt32(digest[2]) << 8)
            | UInt32(digest[3])
        return String(format: "%06u", value % 1_000_000)
    }

    public static func hmacSha256Hex(keyHex: String, message: String) -> String? {
        guard let keyData = Data(hexString: keyHex) else { return nil }
        let key = SymmetricKey(data: keyData)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return Data(mac).hexString
    }

    public static func hotspotCommandMessage(action: String, nonceHex: String) -> String {
        "idroid-hotspot|\(action)|\(nonceHex.lowercased())"
    }

    /// AES-256-GCM decrypt matching Android's [12B IV][ciphertext+16B tag] Base64 format.
    public static func decryptAesGcm(keyHex: String, combinedBase64: String) -> Data? {
        guard let keyData = Data(hexString: keyHex),
              keyData.count == 32,
              let combined = Data(base64Encoded: combinedBase64),
              combined.count > 28 else {
            return nil
        }
        let key = SymmetricKey(data: keyData)
        guard let box = try? AES.GCM.SealedBox(combined: combined) else {
            return nil
        }
        return try? AES.GCM.open(box, using: key)
    }

    public static func encryptAesGcm(keyHex: String, plaintext: Data) -> String? {
        guard let keyData = Data(hexString: keyHex), keyData.count == 32 else { return nil }
        let key = SymmetricKey(data: keyData)
        guard let box = try? AES.GCM.seal(plaintext, using: key),
              let combined = box.combined else {
            return nil
        }
        return combined.base64EncodedString()
    }
}

// MARK: - Data Byte Helpers

public extension Data {
    mutating func appendBigEndian(_ value: UInt32) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    mutating func appendBigEndian(_ value: UInt64) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    func readUInt32BE(at index: Index) -> UInt32 {
        (UInt32(self[index]) << 24)
            | (UInt32(self[index + 1]) << 16)
            | (UInt32(self[index + 2]) << 8)
            | UInt32(self[index + 3])
    }

    func readUInt64BE(at index: Index) -> UInt64 {
        (UInt64(readUInt32BE(at: index)) << 32)
            | UInt64(readUInt32BE(at: index + 4))
    }

    init?(hexString: String) {
        let clean = hexString.lowercased()
        guard clean.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(clean.count / 2)
        var i = clean.startIndex
        while i < clean.endIndex {
            let next = clean.index(i, offsetBy: 2)
            guard let b = UInt8(clean[i..<next], radix: 16) else { return nil }
            bytes.append(b)
            i = next
        }
        self.init(bytes)
    }

    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
