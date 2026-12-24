import AppKit
import CryptoKit
import Foundation
import IDroidProtocol
import Network
import Security
import UniformTypeIdentifiers
import UserNotifications

public struct PendingPairing: Equatable, Identifiable {
    public let id: String
    public let deviceId: String
    public let name: String
    public let os: String
    public let certFingerprintHex: String
    public let sasCode: String
}

public struct FileTransferProgress: Equatable, Identifiable {
    public let id: UInt64
    public let direction: String // "incoming" | "outgoing"
    public let fileName: String
    public let totalBytes: UInt64
    public var transferredBytes: UInt64
    public var completed: Bool
    public var error: String?
    public var savedPath: String?
}

public struct ReceivedNotificationItem: Equatable, Identifiable {
    public let id: String
    public let appName: String
    public let title: String
    public let body: String
    public let canReply: Bool
    public let replyActionId: String?
    public let tsMs: Int64
}

public struct IncomingFileOffer: Equatable, Identifiable {
    public let id: UInt64
    public let files: [FileMetadata]
    public let totalBytes: UInt64
}

public protocol IDroidServerDelegate: AnyObject {
    func serverDidChangeListeningState(listening: Bool, port: UInt16?, error: String?)
    func serverDidUpdateConnection(connected: Bool, peer: TrustedPeer?)
    func serverDidUpdatePairingRequest(_ pairing: PendingPairing?)
    func serverDidUpdateStatus(_ status: StatusUpdateMessage?)
    func serverDidReceiveFileOffer(_ offer: IncomingFileOffer)
    func serverDidUpdateTransfer(_ progress: FileTransferProgress)
    func serverDidReceiveLink(_ link: LinkShareMessage)
    func serverDidReceiveClipboard(_ item: ClipboardSetMessage)
    func serverDidReceiveNotification(_ notif: NotificationPostMessage)
    func serverDidDismissNotification(key: String)
    func serverDidReceiveCallState(_ call: CallStateMessage)
    func serverDidLog(_ line: String)
}

private final class ActiveConnection {
    let id = UUID().uuidString
    let nwConnection: NWConnection
    let decoder = FrameStreamDecoder()
    var peerCertDER: Data?
    var peerFingerprintHex: String?
    var role: ConnectionRole?
    var sessionId: String?
    var hello: HelloMessage?
    var localNonceHex: String = IDroidCrypto.randomNonceHex()
    var isAuthenticated = false
    var isAwaitingPairing = false
    var sasCode: String?
    var missedPongs = 0
    var waitingForPong = false
    var fileWriter: IncomingFileSession?

    init(nwConnection: NWConnection) {
        self.nwConnection = nwConnection
    }
}

private final class PendingFileSession {
    let transferId: UInt64
    let direction: String // "receive" (Android -> Mac) | "send" (Mac -> Android)
    let files: [FileMetadata]
    let localURLs: [URL] // populated when direction == "send"
    var currentFileIndex: UInt32 = 0
    var receivedBytes: UInt64 = 0
    let totalBytes: UInt64

    init(
        transferId: UInt64,
        direction: String,
        files: [FileMetadata],
        localURLs: [URL] = [],
        totalBytes: UInt64
    ) {
        self.transferId = transferId
        self.direction = direction
        self.files = files
        self.localURLs = localURLs
        self.totalBytes = totalBytes
    }
}

private final class IncomingFileSession {
    let transferId: UInt64
    let files: [UInt32: FileMetadata]
    let totalBytes: UInt64
    let destinationDir: URL
    var activeIndex: UInt32?
    var handle: FileHandle?
    var activeURL: URL?
    var hasher = SHA256()
    var fileBytesWritten: UInt64 = 0
    var totalBytesWritten: UInt64 = 0

    init(transferId: UInt64, files: [FileMetadata], totalBytes: UInt64, destinationDir: URL) {
        self.transferId = transferId
        var map: [UInt32: FileMetadata] = [:]
        for f in files { map[f.fileIndex] = f }
        self.files = map
        self.totalBytes = totalBytes
        self.destinationDir = destinationDir
    }

    func write(chunk: FileChunkPayload) throws -> (fileName: String, complete: Bool, sha256Hex: String?, savedURL: URL?) {
        guard let meta = files[chunk.fileIndex] else {
            throw ProtocolError.invalidJSON("Unknown fileIndex \(chunk.fileIndex)")
        }
        if activeIndex != chunk.fileIndex {
            closeCurrent()
            let sanitized = Self.sanitizeFileName(meta.name)
            let url = Self.uniqueURL(in: destinationDir, fileName: sanitized)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try FileHandle(forWritingTo: url)
            activeURL = url
            activeIndex = chunk.fileIndex
            hasher = SHA256()
            fileBytesWritten = 0
        }
        try handle?.write(contentsOf: chunk.data)
        hasher.update(data: chunk.data)
        fileBytesWritten += UInt64(chunk.data.count)
        totalBytesWritten += UInt64(chunk.data.count)

        if fileBytesWritten >= meta.sizeBytes {
            let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            let url = activeURL
            closeCurrent()
            return (meta.name, true, digestHex, url)
        }
        return (meta.name, false, nil, nil)
    }

    func closeCurrent() {
        try? handle?.close()
        handle = nil
        activeIndex = nil
    }

    private static func sanitizeFileName(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "iDroid-file" : trimmed
    }

    private static func uniqueURL(in directory: URL, fileName: String) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent(fileName)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }
        let ext = candidate.pathExtension
        let stem = candidate.deletingPathExtension().lastPathComponent
        var n = 1
        while fm.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            candidate = directory.appendingPathComponent(name)
            n += 1
        }
        return candidate
    }
}

public final class IDroidServer {
    public weak var delegate: IDroidServerDelegate?

    public let identity: LocalIdentity
    public let peerStore: PeerStore
    public let deviceName: String

    private let queue = DispatchQueue(label: "com.idroid.server")
    private var listener: NWListener?
    private var listeningPort: UInt16?
    private var pairingModeEnabled = false

    private var controlConnection: ActiveConnection?
    private var pendingPairingConnection: ActiveConnection?
    private var activeConnections: [String: ActiveConnection] = [:]

    private var heartbeatTimer: DispatchSourceTimer?
    private var currentHeartbeatInterval: TimeInterval = IDroidConstants.idleHeartbeatSeconds

    private var nextTransferId: UInt64 = 1
    private var pendingFileOffers: [UInt64: PendingFileSession] = [:]
    private var sessionIdToTransfer: [String: PendingFileSession] = [:]

    private let certLock = NSLock()
    private var lastClipboardContentId: String?

    public init(
        identity: LocalIdentity,
        peerStore: PeerStore,
        deviceName: String = Host.current().localizedName ?? "Mac"
    ) {
        self.identity = identity
        self.peerStore = peerStore
        self.deviceName = deviceName
    }

    public var isPairingModeEnabled: Bool {
        queue.sync { pairingModeEnabled }
    }

    public func start(preferredPort: UInt16 = IDroidConstants.defaultPort) {
        queue.async { [weak self] in
            self?.startListener(port: preferredPort, allowFallback: true)
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopHeartbeat()
            if let ctrl = self.controlConnection {
                self.sendJSON(to: ctrl, type: .bye, value: ByeMessage(reason: "server_stop"))
            }
            for conn in self.activeConnections.values {
                conn.nwConnection.cancel()
            }
            self.activeConnections.removeAll()
            self.controlConnection = nil
            self.pendingPairingConnection = nil
            self.listener?.cancel()
            self.listener = nil
            self.listeningPort = nil
            self.notifyMain { $0.serverDidChangeListeningState(listening: false, port: nil, error: nil) }
        }
    }

    public func setPairingMode(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pairingModeEnabled = enabled
            self.updateBonjourService()
            if !enabled, let pending = self.pendingPairingConnection {
                self.sendJSON(to: pending, type: .pairResponse, value: PairMessage(accepted: false, sasCode: pending.sasCode ?? ""))
                pending.nwConnection.cancel()
                self.pendingPairingConnection = nil
                self.notifyMain { $0.serverDidUpdatePairingRequest(nil) }
            }
            self.log("Pairing mode \(enabled ? "enabled" : "disabled")")
        }
    }

    public func respondToPairing(accepted: Bool) {
        queue.async { [weak self] in
            guard let self, let conn = self.pendingPairingConnection, let hello = conn.hello,
                  let fp = conn.peerFingerprintHex, let sas = conn.sasCode else {
                return
            }
            self.pendingPairingConnection = nil
            self.sendJSON(to: conn, type: .pairResponse, value: PairMessage(accepted: accepted, sasCode: sas))

            if accepted {
                let bleKey = IDroidCrypto.randomNonceHex(byteCount: 32)
                let peer = TrustedPeer(
                    deviceId: hello.deviceId,
                    name: hello.name,
                    os: hello.os,
                    certFingerprintHex: fp,
                    bleKeyHex: bleKey
                )
                self.peerStore.save(peer: peer)
                conn.isAuthenticated = true
                conn.isAwaitingPairing = false
                self.pairingModeEnabled = false
                self.updateBonjourService()
                self.promoteControlConnection(conn, peer: peer)
                self.sendJSON(to: conn, type: .bleKeySync, value: BleKeySyncMessage(bleKeyHex: bleKey))
                self.log("Paired with \(peer.name) (\(peer.deviceId)) + synced BLE hotspot key")
            } else {
                conn.nwConnection.cancel()
                self.log("Rejected pairing with \(hello.name)")
            }
            self.notifyMain { $0.serverDidUpdatePairingRequest(nil) }
        }
    }

    public func unpairAll() {
        queue.async { [weak self] in
            guard let self else { return }
            if let ctrl = self.controlConnection {
                self.sendJSON(to: ctrl, type: .unpair, value: ByeMessage(reason: "user_unpaired"))
                ctrl.nwConnection.cancel()
                self.controlConnection = nil
            }
            self.stopHeartbeat()
            self.peerStore.removeAll()
            self.notifyMain {
                $0.serverDidUpdateConnection(connected: false, peer: nil)
                $0.serverDidUpdateStatus(nil)
            }
            self.log("Unpaired all devices")
        }
    }

    public func sendClipboard(text: String) {
        queue.async { [weak self] in
            guard let self, let ctrl = self.controlConnection else { return }
            let id = String(IDroidCrypto.randomNonceHex(byteCount: 6))
            self.lastClipboardContentId = id
            self.sendJSON(to: ctrl, type: .clipboardSet, value: ClipboardSetMessage(contentId: id, text: text, origin: "macos"))
        }
    }

    public func sendLink(url: String, title: String? = nil, openImmediately: Bool = false) {
        queue.async { [weak self] in
            guard let self, let ctrl = self.controlConnection else { return }
            self.sendJSON(to: ctrl, type: .linkShare, value: LinkShareMessage(url: url, title: title, openImmediately: openImmediately))
            self.log("Sent link: \(url)")
        }
    }

    public func triggerHotspot(mode: String = "auto") {
        queue.async { [weak self] in
            guard let self, let ctrl = self.controlConnection else { return }
            self.sendJSON(to: ctrl, type: .hotspotTrigger, value: HotspotTriggerMessage(action: "enable", mode: mode))
            self.log("Requested hotspot trigger (\(mode))")
        }
    }

    public func replyToNotification(key: String, actionId: String, text: String) {
        queue.async { [weak self] in
            guard let self, let ctrl = self.controlConnection else { return }
            self.sendJSON(to: ctrl, type: .notifAction, value: NotificationActionMessage(key: key, actionId: actionId, replyText: text))
        }
    }

    public func sendFiles(urls: [URL]) {
        queue.async { [weak self] in
            guard let self, let ctrl = self.controlConnection else {
                self?.log("Cannot send files: no connected phone")
                return
            }
            var metadata: [FileMetadata] = []
            var validURLs: [URL] = []
            var totalBytes: UInt64 = 0

            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                      let size = attrs[.size] as? NSNumber else {
                    continue
                }
                let byteCount = size.uint64Value
                let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                metadata.append(FileMetadata(
                    fileIndex: UInt32(validURLs.count),
                    name: url.lastPathComponent,
                    sizeBytes: byteCount,
                    mimeType: mime
                ))
                validURLs.append(url)
                totalBytes += byteCount
            }

            guard !metadata.isEmpty else { return }
            let transferId = self.nextTransferId
            self.nextTransferId += 1

            let session = PendingFileSession(
                transferId: transferId,
                direction: "send",
                files: metadata,
                localURLs: validURLs,
                totalBytes: totalBytes
            )
            self.pendingFileOffers[transferId] = session
            let offer = FileOfferMessage(transferId: transferId, files: metadata, totalBytes: totalBytes)
            self.sendJSON(to: ctrl, type: .fileOffer, value: offer)
            self.log("Offered \(metadata.count) file(s) (\(totalBytes) B) as transfer #\(transferId)")
        }
    }

    public func respondToFileOffer(transferId: UInt64, accept: Bool) {
        queue.async { [weak self] in
            guard let self, let ctrl = self.controlConnection else { return }
            guard let session = self.pendingFileOffers[transferId], session.direction == "receive" else {
                return
            }
            if accept {
                let sessionId = "f-\(IDroidCrypto.randomNonceHex(byteCount: 8))"
                self.sessionIdToTransfer[sessionId] = session
                self.sendJSON(to: ctrl, type: .fileAccept, value: FileAcceptMessage(transferId: transferId, sessionId: sessionId))
                self.log("Accepted transfer #\(transferId) (session \(sessionId))")
            } else {
                self.pendingFileOffers.removeValue(forKey: transferId)
                self.sendJSON(to: ctrl, type: .fileReject, value: FileRejectCancelMessage(transferId: transferId, reason: "user_rejected"))
                self.log("Rejected transfer #\(transferId)")
            }
        }
    }

    // MARK: - Listener Setup

    private func startListener(port: UInt16, allowFallback: Bool) {
        do {
            let params = makeTLSParameters()
            let nwPort = NWEndpoint.Port(rawValue: port) ?? .any
            let listener = try NWListener(using: params, on: nwPort)
            self.listener = listener
            updateBonjourService()

            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let actualPort = listener.port?.rawValue ?? port
                    self.listeningPort = actualPort
                    self.log("Listening on TLS 1.3 port \(actualPort) (\(IDroidConstants.serviceType))")
                    self.notifyMain { $0.serverDidChangeListeningState(listening: true, port: actualPort, error: nil) }
                case let .failed(error):
                    self.log("Listener failed: \(error.localizedDescription)")
                    if allowFallback && port != 0 {
                        listener.cancel()
                        self.startListener(port: 0, allowFallback: false)
                    } else {
                        self.notifyMain { $0.serverDidChangeListeningState(listening: false, port: nil, error: error.localizedDescription) }
                    }
                case .cancelled:
                    self.notifyMain { $0.serverDidChangeListeningState(listening: false, port: nil, error: nil) }
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] nwConn in
                self?.handleNewConnection(nwConn)
            }

            listener.start(queue: queue)
        } catch {
            log("Failed to create listener: \(error.localizedDescription)")
            notifyMain { $0.serverDidChangeListeningState(listening: false, port: nil, error: error.localizedDescription) }
        }
    }

    private func makeTLSParameters() -> NWParameters {
        let tlsOptions = NWProtocolTLS.Options()
        let secOpts = tlsOptions.securityProtocolOptions

        if let secIdentity = sec_identity_create(identity.secIdentity) {
            sec_protocol_options_set_local_identity(secOpts, secIdentity)
        }
        sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(secOpts, .TLSv13)
        // Client authentication is performed at the app layer via CLIENT_AUTH (ECDSA P-256 proof-of-possession
        // over both nonces + Mac cert fingerprint) to avoid Conscrypt <-> Network.framework mTLS bugs on Android 16.
        sec_protocol_options_set_peer_authentication_required(secOpts, false)

        // Allow self-signed client certs through TLS so we can strictly enforce pinning / SAS in HELLO.
        sec_protocol_options_set_verify_block(secOpts, { [weak self] _, secTrust, complete in
            let hasDER = IdentityManager.extractLeafDER(from: secTrust) != nil
            self?.log("TLS verify_block invoked (hasClientDER=\(hasDER))")
            complete(true)
        }, queue)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true

        return NWParameters(tls: tlsOptions, tcp: tcpOptions)
    }

    private func updateBonjourService() {
        guard let listener else { return }
        var txt = NWTXTRecord()
        txt["v"] = "\(IDroidConstants.protocolVersion)"
        txt["id"] = identity.deviceId
        txt["name"] = String(deviceName.prefix(63))
        txt["os"] = "macos"
        txt["pair"] = pairingModeEnabled ? "1" : "0"
        listener.service = NWListener.Service(
            name: deviceName,
            type: IDroidConstants.serviceType,
            txtRecord: txt
        )
    }

    // MARK: - Connection Handling

    private func handleNewConnection(_ nwConn: NWConnection) {
        let conn = ActiveConnection(nwConnection: nwConn)
        activeConnections[conn.id] = conn
        log("Incoming connection from \(nwConn.endpoint)")

        nwConn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let metadata = nwConn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata {
                    let secMeta = metadata.securityProtocolMetadata
                    var leafDER: Data?
                    sec_protocol_metadata_access_peer_certificate_chain(secMeta) { certRef in
                        if leafDER == nil {
                            let secCert = sec_certificate_copy_ref(certRef).takeRetainedValue()
                            leafDER = SecCertificateCopyData(secCert) as Data
                        }
                    }
                    if let der = leafDER {
                        conn.peerCertDER = der
                        conn.peerFingerprintHex = IDroidCrypto.sha256Hex(der)
                    }
                }
                self.log("TLS ready (\(nwConn.endpoint)), clientCert=\(conn.peerFingerprintHex != nil)")
                self.receiveLoop(conn)
            case let .failed(error):
                self.log("Connection failed (\(nwConn.endpoint)): \(error.localizedDescription)")
                self.handleConnectionClosed(conn)
            case .cancelled:
                self.handleConnectionClosed(conn)
            default:
                break
            }
        }
        nwConn.start(queue: queue)
    }

    private func handleConnectionClosed(_ conn: ActiveConnection) {
        activeConnections.removeValue(forKey: conn.id)
        conn.fileWriter?.closeCurrent()
        conn.fileWriter = nil

        if pendingPairingConnection?.id == conn.id {
            pendingPairingConnection = nil
            notifyMain { $0.serverDidUpdatePairingRequest(nil) }
        }
        if controlConnection?.id == conn.id {
            controlConnection = nil
            stopHeartbeat()
            log("Control connection closed")
            notifyMain { $0.serverDidUpdateConnection(connected: false, peer: nil) }
        }
    }

    private func receiveLoop(_ conn: ActiveConnection) {
        conn.nwConnection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if let data = content, !data.isEmpty {
                conn.decoder.append(data)
                do {
                    while let frame = try conn.decoder.nextFrame() {
                        self.handleFrame(frame, on: conn)
                    }
                } catch {
                    self.sendJSON(to: conn, type: .error, value: ErrorMessage(code: "INVALID_FRAME", message: error.localizedDescription))
                    conn.nwConnection.cancel()
                    return
                }
            }
            if isComplete || error != nil {
                conn.nwConnection.cancel()
                return
            }
            self.receiveLoop(conn)
        }
    }

    private func handleFrame(_ frame: RawFrame, on conn: ActiveConnection) {
        if frame.type == .hello {
            handleHello(frame, on: conn)
            return
        }
        if frame.type == .clientAuth {
            handleClientAuth(frame, on: conn)
            return
        }
        if frame.type == .pairRequest {
            handlePairRequest(frame, on: conn)
            return
        }

        guard conn.isAuthenticated else {
            sendJSON(to: conn, type: .error, value: ErrorMessage(code: "UNPAIRED", message: "Authenticate before sending feature frames", refType: frame.type.rawValue))
            conn.nwConnection.cancel()
            return
        }

        // Route ephemeral file data socket frames
        if conn.role == .file && frame.type == .fileChunk {
            handleIncomingFileChunk(frame, on: conn)
            return
        }

        switch frame.type {
        case .ping:
            if let ping = try? frame.decodeJSON(PingPongMessage.self) {
                sendJSON(to: conn, type: .pong, value: PingPongMessage(tsMs: ping.tsMs))
            }
        case .pong:
            conn.waitingForPong = false
            conn.missedPongs = 0
        case .unpair:
            if let fp = conn.peerFingerprintHex {
                peerStore.remove(fingerprintHex: fp)
            }
            conn.nwConnection.cancel()
        case .bye:
            conn.nwConnection.cancel()
        case .statusUpdate:
            if let status = try? frame.decodeJSON(StatusUpdateMessage.self) {
                adjustHeartbeat(batterySaver: status.batterySaver)
                notifyMain { $0.serverDidUpdateStatus(status) }
            }
        case .hotspotInfo:
            if let info = try? frame.decodeJSON(HotspotInfoMessage.self) {
                log("Hotspot: enabled=\(info.enabled) \(info.message ?? "")")
            }
        case .fileOffer:
            if let offer = try? frame.decodeJSON(FileOfferMessage.self) {
                let session = PendingFileSession(transferId: offer.transferId, direction: "receive", files: offer.files, totalBytes: offer.totalBytes)
                pendingFileOffers[offer.transferId] = session
                notifyMain { $0.serverDidReceiveFileOffer(IncomingFileOffer(id: offer.transferId, files: offer.files, totalBytes: offer.totalBytes)) }
                log("Incoming file offer #\(offer.transferId): \(offer.files.count) file(s), \(offer.totalBytes) B")
            }
        case .fileAccept:
            if let accept = try? frame.decodeJSON(FileAcceptMessage.self),
               let session = pendingFileOffers[accept.transferId], session.direction == "send" {
                sessionIdToTransfer[accept.sessionId] = session
                log("Peer accepted transfer #\(accept.transferId); awaiting data socket \(accept.sessionId)")
            }
        case .fileReject, .fileCancel:
            if let msg = try? frame.decodeJSON(FileRejectCancelMessage.self) {
                pendingFileOffers.removeValue(forKey: msg.transferId)
                log("Transfer #\(msg.transferId) stopped: \(msg.reason)")
            }
        case .fileComplete:
            if let complete = try? frame.decodeJSON(FileCompleteMessage.self) {
                log("File complete for transfer #\(complete.transferId) file #\(complete.fileIndex) sha256=\(complete.sha256Hex.prefix(12))...")
            }
        case .linkShare:
            if let link = try? frame.decodeJSON(LinkShareMessage.self) {
                notifyMain { $0.serverDidReceiveLink(link) }
                log("Received link: \(link.url)")
            }
        case .clipboardSet:
            if let clip = try? frame.decodeJSON(ClipboardSetMessage.self),
               clip.contentId != lastClipboardContentId {
                lastClipboardContentId = clip.contentId
                notifyMain { $0.serverDidReceiveClipboard(clip) }
            }
        case .notifPost:
            if let notif = try? frame.decodeJSON(NotificationPostMessage.self) {
                notifyMain { $0.serverDidReceiveNotification(notif) }
            }
        case .notifDismiss:
            if let msg = try? frame.decodeJSON(NotificationDismissMessage.self) {
                notifyMain { $0.serverDidDismissNotification(key: msg.key) }
            }
        case .callState:
            if let call = try? frame.decodeJSON(CallStateMessage.self) {
                notifyMain { $0.serverDidReceiveCallState(call) }
            }
        default:
            log("Unhandled frame type: \(String(format: "0x%02X", frame.type.rawValue))")
        }
    }

    private func handleHello(_ frame: RawFrame, on conn: ActiveConnection) {
        guard let hello = try? frame.decodeJSON(HelloMessage.self) else {
            sendJSON(to: conn, type: .error, value: ErrorMessage(code: "INVALID_FRAME", message: "Bad HELLO JSON", refType: FrameType.hello.rawValue))
            conn.nwConnection.cancel()
            return
        }
        guard hello.version == IDroidConstants.protocolVersion else {
            sendJSON(to: conn, type: .error, value: ErrorMessage(code: "VERSION_MISMATCH", message: "Unsupported version \(hello.version)", refType: FrameType.hello.rawValue))
            conn.nwConnection.cancel()
            return
        }

        conn.hello = hello
        conn.role = hello.role
        conn.sessionId = hello.sessionId

        let existingTrusted = conn.peerFingerprintHex.map { peerStore.isTrusted(fingerprintHex: $0) } ?? false
        let serverHello = HelloMessage(
            role: hello.role,
            sessionId: hello.sessionId,
            deviceId: identity.deviceId,
            name: deviceName,
            os: "macos",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            paired: existingTrusted,
            nonceHex: conn.localNonceHex
        )
        sendJSON(to: conn, type: .hello, value: serverHello)
        log("HELLO received from \(hello.name) (role=\(hello.role.rawValue), tlsClientCert=\(conn.peerFingerprintHex != nil))")

        // If client already authenticated via TLS client certificate, proceed immediately;
        // otherwise wait for CLIENT_AUTH (ECDSA P-256 signature over nonces + Mac cert fp).
        if let fp = conn.peerFingerprintHex {
            proceedAfterClientIdentityVerified(fp: fp, on: conn)
        }
    }

    private func handleClientAuth(_ frame: RawFrame, on conn: ActiveConnection) {
        guard let hello = conn.hello else {
            sendJSON(to: conn, type: .error, value: ErrorMessage(code: "INVALID_FRAME", message: "CLIENT_AUTH before HELLO", refType: FrameType.clientAuth.rawValue))
            conn.nwConnection.cancel()
            return
        }
        guard let auth = try? frame.decodeJSON(ClientAuthMessage.self),
              let certDER = Data(base64Encoded: auth.certDerB64),
              let sigDER = Data(base64Encoded: auth.signatureB64) else {
            sendJSON(to: conn, type: .error, value: ErrorMessage(code: "INVALID_FRAME", message: "Bad CLIENT_AUTH payload", refType: FrameType.clientAuth.rawValue))
            conn.nwConnection.cancel()
            return
        }
        let challenge = IdentityManager.authChallengeData(
            serverNonceHex: conn.localNonceHex,
            clientNonceHex: hello.nonceHex,
            serverCertFingerprintHex: identity.certFingerprintHex,
            sessionId: hello.sessionId
        )
        guard IdentityManager.verifyClientAuth(certDER: certDER, signatureDER: sigDER, message: challenge) else {
            log("CLIENT_AUTH signature verification FAILED for \(hello.name)")
            sendJSON(to: conn, type: .error, value: ErrorMessage(code: "CERT_MISMATCH", message: "Invalid client auth signature"))
            conn.nwConnection.cancel()
            return
        }
        let fp = IDroidCrypto.sha256Hex(certDER)
        conn.peerCertDER = certDER
        conn.peerFingerprintHex = fp
        log("CLIENT_AUTH verified for \(hello.name) (id=\(fp.prefix(8)))")
        proceedAfterClientIdentityVerified(fp: fp, on: conn)
    }

    private func proceedAfterClientIdentityVerified(fp: String, on conn: ActiveConnection) {
        guard let hello = conn.hello else { return }
        let isTrusted = peerStore.isTrusted(fingerprintHex: fp)

        if hello.role == .control {
            if isTrusted, let peer = peerStore.peer(forFingerprintHex: fp) {
                conn.isAuthenticated = true
                promoteControlConnection(conn, peer: peer)
                if let bleKey = peerStore.ensureBleKey(forFingerprintHex: fp) {
                    sendJSON(to: conn, type: .bleKeySync, value: BleKeySyncMessage(bleKeyHex: bleKey))
                }
                sendJSON(to: conn, type: .statusRequest, value: [String: String]())
                log("Trusted peer connected: \(peer.name)")
            } else if pairingModeEnabled {
                let sas = IDroidCrypto.computeSasCode(
                    fpA: identity.certFingerprintHex,
                    fpB: fp,
                    nonceA: conn.localNonceHex,
                    nonceB: hello.nonceHex
                )
                conn.sasCode = sas
                conn.isAwaitingPairing = true
                pendingPairingConnection = conn
                let pending = PendingPairing(
                    id: conn.id,
                    deviceId: hello.deviceId,
                    name: hello.name,
                    os: hello.os,
                    certFingerprintHex: fp,
                    sasCode: sas
                )
                notifyMain { $0.serverDidUpdatePairingRequest(pending) }
                log("Pairing request from \(hello.name) — SAS: \(sas)")
            } else {
                sendJSON(to: conn, type: .error, value: ErrorMessage(code: "UNPAIRED", message: "Enable pairing mode on Mac to pair"))
                conn.nwConnection.cancel()
            }
        } else if hello.role == .file {
            guard isTrusted else {
                sendJSON(to: conn, type: .error, value: ErrorMessage(code: "UNPAIRED", message: "Data socket requires pinned peer"))
                conn.nwConnection.cancel()
                return
            }
            guard let sid = hello.sessionId, let session = sessionIdToTransfer.removeValue(forKey: sid) else {
                sendJSON(to: conn, type: .error, value: ErrorMessage(code: "SESSION_NOT_FOUND", message: "Unknown file sessionId"))
                conn.nwConnection.cancel()
                return
            }
            conn.isAuthenticated = true
            if session.direction == "receive" {
                let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
                conn.fileWriter = IncomingFileSession(
                    transferId: session.transferId,
                    files: session.files,
                    totalBytes: session.totalBytes,
                    destinationDir: downloads
                )
            } else {
                streamOutgoingFiles(session: session, over: conn)
            }
        } else {
            sendJSON(to: conn, type: .error, value: ErrorMessage(code: "UNSUPPORTED", message: "Role \(hello.role.rawValue) arrives in a later phase"))
            conn.nwConnection.cancel()
        }
    }

    private func handlePairRequest(_ frame: RawFrame, on conn: ActiveConnection) {
        guard conn.isAwaitingPairing, let req = try? frame.decodeJSON(PairMessage.self) else {
            sendJSON(to: conn, type: .error, value: ErrorMessage(code: "PAIR_REJECTED", message: "Unexpected PAIR_REQUEST"))
            conn.nwConnection.cancel()
            return
        }
        if !req.accepted {
            log("Android peer declined pairing")
            pendingPairingConnection = nil
            conn.nwConnection.cancel()
            notifyMain { $0.serverDidUpdatePairingRequest(nil) }
        }
    }

    private func promoteControlConnection(_ conn: ActiveConnection, peer: TrustedPeer) {
        if let old = controlConnection, old.id != conn.id {
            old.nwConnection.cancel()
        }
        controlConnection = conn
        startHeartbeat()
        notifyMain { $0.serverDidUpdateConnection(connected: true, peer: peer) }
    }

    // MARK: - File Streaming

    private func handleIncomingFileChunk(_ frame: RawFrame, on conn: ActiveConnection) {
        guard let writer = conn.fileWriter else { return }
        do {
            let chunk = try FileChunkPayload.decode(from: frame.payload)
            let result = try writer.write(chunk: chunk)
            let progress = FileTransferProgress(
                id: writer.transferId,
                direction: "incoming",
                fileName: result.fileName,
                totalBytes: writer.totalBytes,
                transferredBytes: writer.totalBytesWritten,
                completed: writer.totalBytesWritten >= writer.totalBytes,
                error: nil,
                savedPath: result.savedURL?.path
            )
            notifyMain { $0.serverDidUpdateTransfer(progress) }
            if result.complete, let sha = result.sha256Hex, let ctrl = controlConnection {
                sendJSON(to: ctrl, type: .fileComplete, value: FileCompleteMessage(transferId: writer.transferId, fileIndex: chunk.fileIndex, sha256Hex: sha))
                log("Received \(result.fileName) -> \(result.savedURL?.lastPathComponent ?? "")")
            }
            if writer.totalBytesWritten >= writer.totalBytes {
                pendingFileOffers.removeValue(forKey: writer.transferId)
                conn.nwConnection.cancel()
            }
        } catch {
            log("Incoming chunk error: \(error.localizedDescription)")
            conn.nwConnection.cancel()
        }
    }

    private func streamOutgoingFiles(session: PendingFileSession, over conn: ActiveConnection) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var totalSent: UInt64 = 0
            for (index, url) in session.localURLs.enumerated() {
                let meta = session.files[index]
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                guard let handle = try? FileHandle(forReadingFrom: url) else {
                    self.log("Could not open \(url.path) for sending")
                    conn.nwConnection.cancel()
                    return
                }
                defer { try? handle.close() }
                var hasher = SHA256()
                var offset: UInt64 = 0
                while let data = try? handle.read(upToCount: IDroidConstants.recommendedFileChunkBytes), !data.isEmpty {
                    let chunk = FileChunkPayload(
                        transferId: session.transferId,
                        fileIndex: meta.fileIndex,
                        offsetBytes: offset,
                        data: data
                    )
                    guard let encoded = try? chunk.encodeFrame() else { break }
                    let sem = DispatchSemaphore(value: 0)
                    conn.nwConnection.send(content: encoded, completion: .contentProcessed { _ in sem.signal() })
                    sem.wait()
                    hasher.update(data: data)
                    offset += UInt64(data.count)
                    totalSent += UInt64(data.count)

                    let prog = FileTransferProgress(
                        id: session.transferId,
                        direction: "outgoing",
                        fileName: meta.name,
                        totalBytes: session.totalBytes,
                        transferredBytes: totalSent,
                        completed: totalSent >= session.totalBytes,
                        error: nil,
                        savedPath: nil
                    )
                    self.notifyMain { $0.serverDidUpdateTransfer(prog) }
                }
                let sha = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                self.queue.async {
                    if let ctrl = self.controlConnection {
                        self.sendJSON(to: ctrl, type: .fileComplete, value: FileCompleteMessage(transferId: session.transferId, fileIndex: meta.fileIndex, sha256Hex: sha))
                    }
                }
            }
            self.queue.async {
                self.pendingFileOffers.removeValue(forKey: session.transferId)
                self.log("Finished sending transfer #\(session.transferId)")
            }
        }
    }

    // MARK: - Adaptive Heartbeat

    private func startHeartbeat() {
        stopHeartbeat()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + currentHeartbeatInterval, repeating: currentHeartbeatInterval)
        timer.setEventHandler { [weak self] in
            self?.sendHeartbeatTick()
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func stopHeartbeat() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    private func adjustHeartbeat(batterySaver: Bool) {
        let target = batterySaver
            ? IDroidConstants.batterySaverHeartbeatSeconds
            : IDroidConstants.idleHeartbeatSeconds
        if target != currentHeartbeatInterval {
            currentHeartbeatInterval = target
            if controlConnection != nil { startHeartbeat() }
        }
    }

    private func sendHeartbeatTick() {
        guard let ctrl = controlConnection else {
            stopHeartbeat()
            return
        }
        if ctrl.waitingForPong {
            ctrl.missedPongs += 1
            if ctrl.missedPongs >= IDroidConstants.maxMissedPongs {
                log("Heartbeat timeout — closing control connection")
                ctrl.nwConnection.cancel()
                return
            }
        }
        ctrl.waitingForPong = true
        sendJSON(to: ctrl, type: .ping, value: PingPongMessage())
    }

    // MARK: - Helpers

    private func sendJSON<T: Encodable>(to conn: ActiveConnection, type: FrameType, value: T) {
        guard let data = try? RawFrame.encodeJSON(type: type, value: value) else { return }
        conn.nwConnection.send(content: data, completion: .contentProcessed { _ in })
    }

    private func notifyMain(_ block: @escaping (IDroidServerDelegate) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let delegate = self?.delegate else { return }
            block(delegate)
        }
    }

    private func log(_ line: String) {
        notifyMain { $0.serverDidLog(line) }
    }
}
