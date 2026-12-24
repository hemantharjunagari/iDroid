import Foundation
import Testing
@testable import IDroidProtocol

private struct TestVectors: Decodable {
    let version: Int
    let serviceType: String
    let defaultPort: UInt16
    let deviceIdFromCertSha256: DeviceIdVector
    let sasCode: SasVector
    let frames: FrameVectors
}

private struct DeviceIdVector: Decodable {
    let certSha256Hex: String
    let expectedDeviceId: String
}

private struct SasVector: Decodable {
    let fpA: String
    let fpB: String
    let nonceA: String
    let nonceB: String
    let expectedInput: String
    let expectedSha256Hex: String
    let expectedCode: String
}

private struct FrameVectors: Decodable {
    let ping: PingVector
    let fileChunk: FileChunkVector
    let videoFrame: VideoFrameVector
}

private struct PingVector: Decodable {
    let type: UInt8
    let payloadUtf8: String
    let encodedHex: String
}

private struct FileChunkVector: Decodable {
    let type: UInt8
    let transferId: UInt64
    let fileIndex: UInt32
    let offsetBytes: UInt64
    let dataUtf8: String
    let encodedHex: String
}

private struct VideoFrameVector: Decodable {
    let type: UInt8
    let ptsUs: UInt64
    let flags: UInt8
    let nalHex: String
    let encodedHex: String
}

@Suite("iDroid Protocol v1 Vector Tests")
struct ProtocolVectorTests {
    private func loadVectors() throws -> TestVectors {
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent() // IDroidProtocolTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // mac
            .deletingLastPathComponent() // androIphone
        let url = repoRoot.appendingPathComponent("protocol/test-vectors.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(TestVectors.self, from: data)
    }

    @Test func constantsAndDeviceIdMatchVectors() throws {
        let v = try loadVectors()
        #expect(IDroidConstants.protocolVersion == v.version)
        #expect(IDroidConstants.serviceType == v.serviceType)
        #expect(IDroidConstants.defaultPort == v.defaultPort)

        let deviceId = IDroidCrypto.deviceId(fromCertSha256Hex: v.deviceIdFromCertSha256.certSha256Hex)
        #expect(deviceId == v.deviceIdFromCertSha256.expectedDeviceId)
    }

    @Test func sasCodeMatchesVectorAndIsOrderIndependent() throws {
        let v = try loadVectors().sasCode
        let forward = IDroidCrypto.computeSasCode(fpA: v.fpA, fpB: v.fpB, nonceA: v.nonceA, nonceB: v.nonceB)
        let reversed = IDroidCrypto.computeSasCode(fpA: v.fpB, fpB: v.fpA, nonceA: v.nonceB, nonceB: v.nonceA)
        let mixed = IDroidCrypto.computeSasCode(fpA: v.fpA.uppercased(), fpB: v.fpB, nonceA: v.nonceB.uppercased(), nonceB: v.nonceA)

        #expect(forward == v.expectedCode)
        #expect(reversed == v.expectedCode)
        #expect(mixed == v.expectedCode)
        #expect(IDroidCrypto.sha256Hex(Data(v.expectedInput.utf8)) == v.expectedSha256Hex)
    }

    @Test func pingFrameMatchesVectorByteForByte() throws {
        let v = try loadVectors().frames.ping
        let encoded = try RawFrame(type: .ping, payload: Data(v.payloadUtf8.utf8)).encode()
        #expect(encoded.hexString == v.encodedHex)

        let decoder = FrameStreamDecoder()
        for byte in encoded {
            decoder.append(Data([byte]))
        }
        let decoded = try decoder.nextFrame()
        #expect(decoded?.type == .ping)
        #expect(String(data: decoded?.payload ?? Data(), encoding: .utf8) == v.payloadUtf8)
        #expect(try decoder.nextFrame() == nil)
    }

    @Test func fileChunkFrameMatchesVectorByteForByte() throws {
        let v = try loadVectors().frames.fileChunk
        let chunk = FileChunkPayload(
            transferId: v.transferId,
            fileIndex: v.fileIndex,
            offsetBytes: v.offsetBytes,
            data: Data(v.dataUtf8.utf8)
        )
        let encoded = try chunk.encodeFrame()
        #expect(encoded.hexString == v.encodedHex)

        let decoder = FrameStreamDecoder()
        decoder.append(encoded)
        let raw = try #require(try decoder.nextFrame())
        #expect(raw.type == .fileChunk)
        let roundTrip = try FileChunkPayload.decode(from: raw.payload)
        #expect(roundTrip == chunk)
    }

    @Test func videoFrameMatchesVectorByteForByte() throws {
        let v = try loadVectors().frames.videoFrame
        let nal = try #require(Data(hexString: v.nalHex))
        let video = VideoFramePayload(ptsUs: v.ptsUs, flags: v.flags, nalBytes: nal)
        let encoded = try video.encodeFrame()
        #expect(encoded.hexString == v.encodedHex)

        let decoder = FrameStreamDecoder()
        decoder.append(encoded)
        let raw = try #require(try decoder.nextFrame())
        #expect(raw.type == .videoFrame)
        let roundTrip = try VideoFramePayload.decode(from: raw.payload)
        #expect(roundTrip == video)
        #expect(roundTrip.isKeyframe)
        #expect(roundTrip.isCodecConfig)
    }

    @Test func rejectsUnknownAndOversizedFrames() throws {
        let badTypeDecoder = FrameStreamDecoder()
        badTypeDecoder.append(Data([0, 0, 0, 0, 0x99]))
        #expect(throws: ProtocolError.self) {
            _ = try badTypeDecoder.nextFrame()
        }

        let hugePayload = Data(repeating: 0, count: IDroidConstants.maxControlPayloadBytes + 1)
        #expect(throws: ProtocolError.self) {
            _ = try RawFrame(type: .ping, payload: hugePayload).encode()
        }
    }

    @Test func coalescedMultipleFramesDecodeInOrder() throws {
        let f1 = try RawFrame.encodeJSON(type: .ping, value: PingPongMessage(tsMs: 1))
        let f2 = try RawFrame.encodeJSON(type: .pong, value: PingPongMessage(tsMs: 2))
        let f3 = try RawFrame.encodeJSON(type: .linkShare, value: LinkShareMessage(url: "https://example.com"))

        let decoder = FrameStreamDecoder()
        decoder.append(f1 + f2 + f3)
        let frames = try decoder.drainAllFrames()
        #expect(frames.map(\.type) == [.ping, .pong, .linkShare])
        #expect(try frames[2].decodeJSON(LinkShareMessage.self).url == "https://example.com")
    }

    @Test func peerStorePersistsPinnedPeers() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("idroid-peer-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let storeURL = tmpDir.appendingPathComponent("trusted_peers.json")

        let peer = TrustedPeer(
            deviceId: "0101010101010101",
            name: "Pixel 9",
            os: "android",
            certFingerprintHex: String(repeating: "01", count: 32)
        )
        let store1 = PeerStore(fileURL: storeURL)
        store1.save(peer: peer)
        #expect(store1.isTrusted(fingerprintHex: peer.certFingerprintHex.uppercased()))

        let store2 = PeerStore(fileURL: storeURL)
        #expect(store2.allPeers() == [peer])
        store2.remove(fingerprintHex: peer.certFingerprintHex)
        #expect(store2.allPeers().isEmpty)
    }

    @Test func identityManagerGeneratesAndReloadsP256Identity() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("idroid-id-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let id1 = try IdentityManager.loadOrCreate(in: tmpDir)
        let id2 = try IdentityManager.loadOrCreate(in: tmpDir)
        #expect(id1.certFingerprintHex.count == 64)
        #expect(id1.deviceId.count == 16)
        #expect(id1.certFingerprintHex == id2.certFingerprintHex)
        #expect(id1.deviceId == id2.deviceId)
    }

    @Test func verifyClientAuthAcceptsValidSignatureAndRejectsTampering() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("idroid-auth-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let id = try IdentityManager.loadOrCreate(in: tmpDir)
        var privRef: SecKey?
        SecIdentityCopyPrivateKey(id.secIdentity, &privRef)
        let privKey = try #require(privRef)

        let msg = IdentityManager.authChallengeData(
            serverNonceHex: String(repeating: "aa", count: 32),
            clientNonceHex: String(repeating: "bb", count: 32),
            serverCertFingerprintHex: id.certFingerprintHex,
            sessionId: nil
        )
        var err: Unmanaged<CFError>?
        let sig = try #require(SecKeyCreateSignature(privKey, .ecdsaSignatureMessageX962SHA256, msg as CFData, &err) as Data?)

        #expect(IdentityManager.verifyClientAuth(certDER: id.certDER, signatureDER: sig, message: msg))
        #expect(!IdentityManager.verifyClientAuth(certDER: id.certDER, signatureDER: sig, message: Data("tampered".utf8)))
    }

    @Test func bleHotspotHmacAndAesGcmRoundTrip() throws {
        let keyHex = String(repeating: "ab", count: 32)
        let nonce = String(repeating: "cd", count: 16)
        let msg = IDroidCrypto.hotspotCommandMessage(action: "enable", nonceHex: nonce)
        let sig1 = try #require(IDroidCrypto.hmacSha256Hex(keyHex: keyHex, message: msg))
        let sig2 = try #require(IDroidCrypto.hmacSha256Hex(keyHex: keyHex, message: msg))
        #expect(sig1 == sig2)
        #expect(sig1.count == 64)

        let secret = Data("{\"ssid\":\"Pixel\",\"pwd\":\"pass1234\"}".utf8)
        let enc = try #require(IDroidCrypto.encryptAesGcm(keyHex: keyHex, plaintext: secret))
        let dec = try #require(IDroidCrypto.decryptAesGcm(keyHex: keyHex, combinedBase64: enc))
        #expect(dec == secret)

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("idroid-ble-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = PeerStore(fileURL: tmpDir.appendingPathComponent("trusted_peers.json"))
        let fp = String(repeating: "02", count: 32)
        store.save(peer: TrustedPeer(deviceId: "0202020202020202", name: "Phone", os: "android", certFingerprintHex: fp))
        let generated = try #require(store.ensureBleKey(forFingerprintHex: fp))
        #expect(generated.count == 64)
        #expect(store.ensureBleKey(forFingerprintHex: fp) == generated)
    }
}
