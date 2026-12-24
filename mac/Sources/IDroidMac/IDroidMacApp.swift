import IDroidProtocol
import SwiftUI
import UniformTypeIdentifiers

@main
struct IDroidMacApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        MenuBarExtra {
            PopoverView(state: state)
                .frame(width: 320)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: state.isConnected ? "iphone.radiowaves.left.and.right" : "iphone.slash")
                if let battery = state.phoneStatus?.batteryPercent, state.isConnected {
                    Text("\(battery)%")
                        .font(.caption2.monospacedDigit())
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}

struct PopoverView: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            Divider()

            if let pairing = state.pendingPairing {
                pairingPromptView(pairing)
                Divider()
            }

            if let offer = state.incomingOffer {
                incomingOfferView(offer)
                Divider()
            }

            if let link = state.recentLink {
                incomingLinkView(link)
                Divider()
            }

            if state.isConnected {
                connectedSection
            } else {
                disconnectedSection
            }

            if !state.transfers.isEmpty {
                Divider()
                transfersSection
            }

            Divider()
            logsSection
            Divider()
            footerSection
        }
        .padding(14)
        .onDrop(of: [.fileURL], isTargeted: $state.isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(state.isDropTargeted ? Color.accentColor : .clear, lineWidth: 2)
                .padding(4)
        )
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("iDroid")
                    .font(.headline)
                if let port = state.listeningPort {
                    let hostText = state.localIPAddress.map { "\($0):\(port)" } ?? "port \(port)"
                    Text("\(hostText) • ID \(state.identity?.deviceId.prefix(8) ?? "—")")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                } else if let err = state.serverError {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                } else {
                    Text("Starting TLS listener…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Circle()
                .fill(state.isConnected ? Color.green : (state.isListening ? Color.orange : Color.gray))
                .frame(width: 9, height: 9)
        }
    }

    private func pairingPromptView(_ pairing: PendingPairing) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Pair with \(pairing.name)?")
                .font(.subheadline.bold())
            Text("Confirm this code matches on your phone:")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(pairing.sasCode)
                .font(.system(size: 28, weight: .bold, design: .monospaced))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            HStack {
                Button("Decline") { state.confirmPairing(false) }
                    .buttonStyle(.bordered)
                Spacer()
                Button("Confirm & Pair") { state.confirmPairing(true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(8)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func incomingOfferView(_ offer: IncomingFileOffer) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Incoming File\(offer.files.count > 1 ? "s (\(offer.files.count))" : "")")
                .font(.subheadline.bold())
            Text("\(offer.files.first?.name ?? "file") • \(ByteCountFormatter.string(fromByteCount: Int64(offer.totalBytes), countStyle: .file))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack {
                Button("Decline") { state.acceptFileOffer(false) }
                Spacer()
                Button("Save to Downloads") { state.acceptFileOffer(true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(8)
        .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func incomingLinkView(_ link: LinkShareMessage) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Link from Android").font(.caption.bold())
                Text(link.url).font(.caption2).lineLimit(1)
            }
            Spacer()
            Button("Open") { state.openLink(link) }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
    }

    private var connectedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "iphone")
                Text(state.connectedPeer?.name ?? "Android Phone")
                    .font(.subheadline.weight(.medium))
                Spacer()
                if let s = state.phoneStatus {
                    HStack(spacing: 3) {
                        Image(systemName: s.charging ? "battery.100.bolt" : "battery.75")
                        Text("\(s.batteryPercent)%")
                            .monospacedDigit()
                    }
                    .font(.caption)
                }
            }

            if let ssid = state.phoneStatus?.wifiSsid, !ssid.isEmpty {
                Label(ssid, systemImage: "wifi")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                Button {
                    state.sendFilesViaPanel()
                } label: {
                    Label("Send File", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                Button {
                    state.sendLinkFromClipboard()
                } label: {
                    Label("Send Link", systemImage: "link")
                        .frame(maxWidth: .infinity)
                }
                Button {
                    state.sendCurrentClipboard()
                } label: {
                    Label("Push Clip", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity)
                }
                Button {
                    state.triggerHotspot()
                } label: {
                    Label("Hotspot", systemImage: "personalhotspot")
                        .frame(maxWidth: .infinity)
                }
            }
            .controlSize(.small)

            Text("Tip: Drop files onto this popover to send instantly.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if let msg = state.bleHotspotStatus {
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Toggle("Auto-sync Mac clipboard", isOn: $state.autoSyncClipboard)
                .font(.caption)
        }
    }

    private var disconnectedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(state.trustedPeers.isEmpty
                 ? "No paired phone yet. Enable Pairing Mode and open iDroid on your Android 16 phone."
                 : "Waiting for your paired phone on the same Wi-Fi…")
                .font(.caption)
                .foregroundStyle(.secondary)

            if !state.trustedPeers.isEmpty {
                Button {
                    state.triggerBleHotspot(action: "enable")
                } label: {
                    Label(
                        state.bleHotspotBusy ? "Contacting phone (BLE)…" : "Instant Hotspot (Bluetooth)",
                        systemImage: "personalhotspot"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(state.bleHotspotBusy)

                if let msg = state.bleHotspotStatus {
                    Text(msg)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle("Pairing Mode (discoverable)", isOn: Binding(
                get: { state.pairingMode },
                set: { _ in state.togglePairingMode() }
            ))
            .toggleStyle(.switch)
            .font(.caption)
        }
    }

    private var transfersSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Recent Transfers")
                .font(.caption.bold())
            ForEach(state.transfers.prefix(3)) { t in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(t.fileName).font(.caption2).lineLimit(1)
                        Spacer()
                        Text(t.completed ? "Done" : "\(Int(Double(t.transferredBytes) / max(Double(t.totalBytes), 1) * 100))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(t.completed ? .green : .secondary)
                    }
                    if !t.completed {
                        ProgressView(value: Double(t.transferredBytes), total: max(Double(t.totalBytes), 1))
                    }
                }
            }
        }
    }

    private var logsSection: some View {
        DisclosureGroup("Logs (\(state.logs.count))", isExpanded: $state.showLogs) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(state.logs.indices, id: \.self) { i in
                        Text(state.logs[i])
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
            }
            .frame(maxHeight: 90)
        }
        .font(.caption)
    }

    private var footerSection: some View {
        HStack {
            if !state.trustedPeers.isEmpty {
                Button("Unpair All") { state.unpairAll() }
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.red)
            }
            Spacer()
            Button("Quit iDroid") { NSApp.terminate(nil) }
                .font(.caption)
                .buttonStyle(.borderless)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var collected: [URL] = []
        let group = DispatchGroup()
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                        collected.append(url)
                    } else if let url = item as? URL {
                        collected.append(url)
                    }
                }
            }
        }
        group.notify(queue: .main) {
            if !collected.isEmpty {
                state.sendFiles(urls: collected)
            }
        }
        return true
    }
}
