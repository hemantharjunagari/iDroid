import CoreBluetooth
import CoreWLAN
import Foundation
import IDroidProtocol

/// On-demand CoreBluetooth central for triggering Android's mobile hotspot with zero Wi-Fi/internet.
/// Does NOT scan or keep Bluetooth active when idle.
final class BleHotspotClient: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let serviceUUID = CBUUID(string: IDroidConstants.bleServiceUUID)
    private let commandCharUUID = CBUUID(string: IDroidConstants.bleCommandCharUUID)
    private let statusCharUUID = CBUUID(string: IDroidConstants.bleStatusCharUUID)

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var commandChar: CBCharacteristic?
    private var statusChar: CBCharacteristic?
    private var timeoutWork: DispatchWorkItem?

    private var activeBleKeyHex: String?
    private var pendingAction: String = "enable"
    private var statusCallback: ((String, Bool) -> Void)?
    private var awaitingResult = false
    private var finished = false

    func trigger(
        action: String = "enable",
        bleKeyHex: String,
        onUpdate: @escaping (String, Bool) -> Void
    ) {
        cancel()
        self.pendingAction = action
        self.activeBleKeyHex = bleKeyHex
        self.statusCallback = onUpdate
        self.awaitingResult = false
        self.finished = false

        report("Scanning for paired phone over Bluetooth…", done: false)
        let manager = CBCentralManager(delegate: self, queue: .main)
        self.central = manager

        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.finished else { return }
            self.finish("Phone not found over Bluetooth (is iDroid BLE enabled on Android?)")
        }
        self.timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: work)
    }

    func cancel() {
        timeoutWork?.cancel()
        timeoutWork = nil
        if let p = peripheral {
            central?.cancelPeripheralConnection(p)
        }
        central?.stopScan()
        peripheral = nil
        commandChar = nil
        statusChar = nil
        central = nil
        finished = true
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard !finished else { return }
        switch central.state {
        case .poweredOn:
            central.scanForPeripherals(withServices: [serviceUUID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        case .unauthorized:
            finish("Bluetooth permission denied — allow iDroid in System Settings › Privacy & Security › Bluetooth")
        case .poweredOff:
            finish("Turn on Bluetooth on your Mac to trigger Instant Hotspot")
        case .unsupported:
            finish("Bluetooth LE is not supported on this Mac")
        default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard !finished, self.peripheral == nil else { return }
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        report("Found \(peripheral.name ?? "phone") — connecting…", done: false)
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard !finished else { return }
        report("Negotiating secure hotspot request…", done: false)
        peripheral.discoverServices([serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        finish("Bluetooth connection failed: \(error?.localizedDescription ?? "unknown")")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if !finished {
            finish("Phone disconnected over Bluetooth")
        }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == serviceUUID }) else {
            finish("iDroid BLE service not found on phone")
            return
        }
        peripheral.discoverCharacteristics([commandCharUUID, statusCharUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let chars = service.characteristics else {
            finish("Could not read iDroid BLE characteristics")
            return
        }
        commandChar = chars.first(where: { $0.uuid == commandCharUUID })
        statusChar = chars.first(where: { $0.uuid == statusCharUUID })
        guard let status = statusChar, commandChar != nil else {
            finish("iDroid BLE characteristics missing")
            return
        }
        peripheral.setNotifyValue(true, for: status)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == statusCharUUID else { return }
        if let error {
            finish("BLE notify failed: \(error.localizedDescription)")
            return
        }
        writeCommand(["op": "challenge"])
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == statusCharUUID,
              let data = characteristic.value,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let op = json["op"] as? String else {
            return
        }

        if op == "nonce", let nonceHex = json["n"] as? String, !awaitingResult {
            guard let keyHex = activeBleKeyHex,
                  let sig = IDroidCrypto.hmacSha256Hex(
                      keyHex: keyHex,
                      message: IDroidCrypto.hotspotCommandMessage(action: pendingAction, nonceHex: nonceHex)
                  ) else {
                finish("Missing BLE pairing key — reconnect over Wi-Fi once to sync")
                return
            }
            awaitingResult = true
            writeCommand([
                "op": "hotspot",
                "action": pendingAction,
                "n": nonceHex,
                "sig": sig
            ])
        } else if op == "result" {
            let ok = (json["ok"] as? Bool) ?? false
            let msg = (json["msg"] as? String) ?? (ok ? "Hotspot triggered" : "Hotspot failed")
            let mode = (json["mode"] as? String) ?? "prompt"

            if ok, let encCreds = json["creds"] as? String, let keyHex = activeBleKeyHex,
               let plain = IDroidCrypto.decryptAesGcm(keyHex: keyHex, combinedBase64: encCreds),
               let creds = try? JSONSerialization.jsonObject(with: plain) as? [String: Any],
               let ssid = creds["ssid"] as? String, !ssid.isEmpty {
                let password = creds["pwd"] as? String
                report("Joining hotspot \"\(ssid)\"…", done: false)
                joinHotspotWiFi(ssid: ssid, password: password) { [weak self] joinError in
                    if let joinError {
                        self?.finish("Hotspot ON (\(ssid)) — join manually: \(joinError)")
                    } else {
                        self?.finish("Connected to hotspot \"\(ssid)\"!")
                    }
                }
            } else if ok && mode == "prompt" {
                finish("Sent to phone — tap the hotspot notification")
            } else {
                finish(msg)
            }
        }
    }

    // MARK: - Helpers

    private func writeCommand(_ dict: [String: Any]) {
        guard let p = peripheral, let c = commandChar,
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        let writeType: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
        p.writeValue(data, for: c, type: writeType)
    }

    private func joinHotspotWiFi(ssid: String, password: String?, completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            // Brief wait so Android's SoftAP finishes broadcasting its beacon.
            Thread.sleep(forTimeInterval: 2.5)
            guard let iface = CWWiFiClient.shared().interface() else {
                DispatchQueue.main.async { completion("No Wi-Fi interface found") }
                return
            }
            for attempt in 1...3 {
                do {
                    let networks = try iface.scanForNetworks(withName: ssid)
                    if let net = networks.first {
                        try iface.associate(to: net, password: password)
                        DispatchQueue.main.async { completion(nil) }
                        return
                    }
                } catch {
                    if attempt == 3 {
                        DispatchQueue.main.async { completion(error.localizedDescription) }
                        return
                    }
                }
                Thread.sleep(forTimeInterval: 1.5)
            }
            DispatchQueue.main.async { completion("Network not visible yet") }
        }
    }

    private func report(_ message: String, done: Bool) {
        statusCallback?(message, done)
    }

    private func finish(_ message: String) {
        guard !finished else { return }
        finished = true
        timeoutWork?.cancel()
        timeoutWork = nil
        if let p = peripheral {
            central?.cancelPeripheralConnection(p)
        }
        central?.stopScan()
        peripheral = nil
        commandChar = nil
        statusChar = nil
        central = nil
        statusCallback?(message, true)
    }
}
