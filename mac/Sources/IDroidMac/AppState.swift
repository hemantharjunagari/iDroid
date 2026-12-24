import AppKit
import Foundation
import IDroidProtocol
import UserNotifications

@MainActor
final class AppState: ObservableObject, IDroidServerDelegate {
    @Published var isListening = false
    @Published var listeningPort: UInt16?
    @Published var serverError: String?

    @Published var isConnected = false
    @Published var connectedPeer: TrustedPeer?
    @Published var trustedPeers: [TrustedPeer] = []
    @Published var pairingMode = false
    @Published var pendingPairing: PendingPairing?

    @Published var phoneStatus: StatusUpdateMessage?
    @Published var incomingOffer: IncomingFileOffer?
    @Published var transfers: [FileTransferProgress] = []
    @Published var recentLink: LinkShareMessage?
    @Published var recentNotifications: [ReceivedNotificationItem] = []
    @Published var activeCall: CallStateMessage?
    @Published var logs: [String] = []

    @Published var autoSyncClipboard = true {
        didSet { updateClipboardTimer() }
    }
    @Published var isDropTargeted = false

    let identity: LocalIdentity?
    let peerStore: PeerStore
    private let server: IDroidServer?

    private var clipboardTimer: Timer?
    private var lastPasteboardCount: Int = NSPasteboard.general.changeCount

    init() {
        let store = PeerStore(fileURL: PeerStore.defaultStoreURL())
        self.peerStore = store
        self.trustedPeers = store.allPeers()

        do {
            let id = try IdentityManager.loadOrCreate()
            self.identity = id
            let srv = IDroidServer(identity: id, peerStore: store)
            self.server = srv
            srv.delegate = self
            srv.start()
            appendLog("Identity ready: \(id.deviceId)")
        } catch {
            self.identity = nil
            self.server = nil
            self.serverError = error.localizedDescription
            appendLog("Startup failed: \(error.localizedDescription)")
        }

        requestNotificationPermissionIfBundled()
        updateClipboardTimer()
    }

    func togglePairingMode() {
        let next = !pairingMode
        pairingMode = next
        server?.setPairingMode(next)
    }

    func confirmPairing(_ accepted: Bool) {
        server?.respondToPairing(accepted: accepted)
        if accepted { pairingMode = false }
    }

    func unpairAll() {
        server?.unpairAll()
        trustedPeers = peerStore.allPeers()
    }

    func acceptFileOffer(_ accept: Bool) {
        guard let offer = incomingOffer else { return }
        server?.respondToFileOffer(transferId: offer.id, accept: accept)
        incomingOffer = nil
    }

    func sendFilesViaPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            server?.sendFiles(urls: panel.urls)
        }
    }

    func sendFiles(urls: [URL]) {
        server?.sendFiles(urls: urls)
    }

    func sendCurrentClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        server?.sendClipboard(text: text)
        appendLog("Sent clipboard (\(text.count) chars)")
    }

    func sendLinkFromClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: text), let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()) else {
            appendLog("Clipboard does not contain an http/https URL")
            return
        }
        server?.sendLink(url: url.absoluteString, title: nil, openImmediately: false)
    }

    func triggerHotspot() {
        server?.triggerHotspot(mode: "auto")
    }

    func openLink(_ link: LinkShareMessage) {
        if let url = URL(string: link.url) {
            NSWorkspace.shared.open(url)
        }
        recentLink = nil
    }

    // MARK: - Lightweight Clipboard Watcher (integer changeCount compare only)

    private func updateClipboardTimer() {
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        guard autoSyncClipboard else { return }
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkPasteboardChange()
            }
        }
    }

    private func checkPasteboardChange() {
        guard isConnected else { return }
        let current = NSPasteboard.general.changeCount
        guard current != lastPasteboardCount else { return }
        lastPasteboardCount = current
        guard let text = NSPasteboard.general.string(forType: .string),
              !text.isEmpty, text.utf8.count <= 262_144 else { return }
        server?.sendClipboard(text: text)
    }

    // MARK: - UserNotifications (only active when running inside a proper .app bundle)

    private func requestNotificationPermissionIfBundled() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func postMacBanner(title: String, body: String, identifier: String) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    private func appendLog(_ line: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        logs.append("[\(formatter.string(from: Date()))] \(line)")
        if logs.count > 40 { logs.removeFirst(logs.count - 40) }
    }

    // MARK: - IDroidServerDelegate

    nonisolated func serverDidChangeListeningState(listening: Bool, port: UInt16?, error: String?) {
        Task { @MainActor in
            self.isListening = listening
            self.listeningPort = port
            self.serverError = error
        }
    }

    nonisolated func serverDidUpdateConnection(connected: Bool, peer: TrustedPeer?) {
        Task { @MainActor in
            self.isConnected = connected
            self.connectedPeer = peer
            self.trustedPeers = self.peerStore.allPeers()
            if !connected {
                self.phoneStatus = nil
                self.activeCall = nil
            }
        }
    }

    nonisolated func serverDidUpdatePairingRequest(_ pairing: PendingPairing?) {
        Task { @MainActor in
            self.pendingPairing = pairing
        }
    }

    nonisolated func serverDidUpdateStatus(_ status: StatusUpdateMessage?) {
        Task { @MainActor in
            self.phoneStatus = status
        }
    }

    nonisolated func serverDidReceiveFileOffer(_ offer: IncomingFileOffer) {
        Task { @MainActor in
            self.incomingOffer = offer
            let first = offer.files.first?.name ?? "File"
            self.postMacBanner(
                title: "iDroid File Offer",
                body: "\(offer.files.count) item(s): \(first)",
                identifier: "file-\(offer.id)"
            )
        }
    }

    nonisolated func serverDidUpdateTransfer(_ progress: FileTransferProgress) {
        Task { @MainActor in
            if let idx = self.transfers.firstIndex(where: { $0.id == progress.id }) {
                self.transfers[idx] = progress
            } else {
                self.transfers.insert(progress, at: 0)
                if self.transfers.count > 5 { self.transfers.removeLast() }
            }
        }
    }

    nonisolated func serverDidReceiveLink(_ link: LinkShareMessage) {
        Task { @MainActor in
            self.recentLink = link
            if link.openImmediately, let url = URL(string: link.url) {
                NSWorkspace.shared.open(url)
            } else {
                self.postMacBanner(title: "Link from Android", body: link.url, identifier: "link-\(link.url)")
            }
        }
    }

    nonisolated func serverDidReceiveClipboard(_ item: ClipboardSetMessage) {
        Task { @MainActor in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.text, forType: .string)
            self.lastPasteboardCount = NSPasteboard.general.changeCount
            self.appendLog("Clipboard synced from Android (\(item.text.count) chars)")
        }
    }

    nonisolated func serverDidReceiveNotification(_ notif: NotificationPostMessage) {
        Task { @MainActor in
            let replyId = notif.actions.first(where: { $0.isReply })?.id
            let item = ReceivedNotificationItem(
                id: notif.key,
                appName: notif.appName,
                title: notif.title,
                body: notif.body,
                canReply: notif.canReply,
                replyActionId: replyId,
                tsMs: notif.tsMs
            )
            self.recentNotifications.removeAll { $0.id == item.id }
            self.recentNotifications.insert(item, at: 0)
            if self.recentNotifications.count > 10 { self.recentNotifications.removeLast() }
            self.postMacBanner(title: "\(notif.appName) • \(notif.title)", body: notif.body, identifier: notif.key)
        }
    }

    nonisolated func serverDidDismissNotification(key: String) {
        Task { @MainActor in
            self.recentNotifications.removeAll { $0.id == key }
        }
    }

    nonisolated func serverDidReceiveCallState(_ call: CallStateMessage) {
        Task { @MainActor in
            self.activeCall = call.state == "idle" ? nil : call
            if call.state == "ringing" {
                let who = call.displayName ?? call.number ?? "Unknown caller"
                self.postMacBanner(title: "Incoming Call", body: who, identifier: "call-ringing")
            }
        }
    }

    nonisolated func serverDidLog(_ line: String) {
        Task { @MainActor in
            self.appendLog(line)
        }
    }
}
