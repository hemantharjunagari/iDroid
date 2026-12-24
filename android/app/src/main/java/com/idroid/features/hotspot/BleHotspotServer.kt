package com.idroid.features.hotspot

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.content.Context
import android.content.pm.PackageManager
import android.Manifest
import android.os.Build
import android.os.ParcelUuid
import androidx.core.content.ContextCompat
import com.idroid.core.net.PeerStore
import com.idroid.core.protocol.IDroidConstants
import com.idroid.core.protocol.IDroidCrypto
import org.json.JSONObject
import java.util.UUID

/**
 * Low-power BLE GATT peripheral enabling Mac to trigger Mobile Hotspot with zero Wi-Fi/internet.
 * Uses ADVERTISE_MODE_LOW_POWER + ADVERTISE_TX_POWER_LOW for negligible idle battery impact.
 */
@SuppressLint("MissingPermission")
class BleHotspotServer(
    private val context: Context,
    private val peerStore: PeerStore,
    private val onStatusChanged: (String) -> Unit
) {
    private val serviceUuid = UUID.fromString(IDroidConstants.BLE_SERVICE_UUID)
    private val commandCharUuid = UUID.fromString(IDroidConstants.BLE_COMMAND_CHAR_UUID)
    private val statusCharUuid = UUID.fromString(IDroidConstants.BLE_STATUS_CHAR_UUID)
    private val cccdUuid = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

    private val btManager = context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
    private var gattServer: BluetoothGattServer? = null
    private var advertiser: BluetoothLeAdvertiser? = null
    private var statusChar: BluetoothGattCharacteristic? = null

    private var activeNonceHex: String? = null
    private var activeNonceExpiresAtMs: Long = 0L
    private var advertising = false

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {
            advertising = true
            onStatusChanged("BLE ready (low power)")
        }

        override fun onStartFailure(errorCode: Int) {
            advertising = false
            onStatusChanged("BLE advertise failed (code $errorCode)")
        }
    }

    private val gattCallback = object : BluetoothGattServerCallback() {
        override fun onDescriptorWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?
        ) {
            if (responseNeeded) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
            }
        }

        override fun onCharacteristicReadRequest(
            device: BluetoothDevice,
            requestId: Int,
            offset: Int,
            characteristic: BluetoothGattCharacteristic
        ) {
            if (characteristic.uuid == statusCharUuid) {
                val payload = JSONObject().put("op", "ready").toString().toByteArray(Charsets.UTF_8)
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, payload)
            } else {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, 0, null)
            }
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?
        ) {
            if (responseNeeded) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
            }
            if (characteristic.uuid != commandCharUuid || value == null) return
            handleCommand(device, String(value, Charsets.UTF_8))
        }
    }

    fun hasPermissions(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val adv = ContextCompat.checkSelfPermission(context, Manifest.permission.BLUETOOTH_ADVERTISE)
            val conn = ContextCompat.checkSelfPermission(context, Manifest.permission.BLUETOOTH_CONNECT)
            return adv == PackageManager.PERMISSION_GRANTED && conn == PackageManager.PERMISSION_GRANTED
        }
        return true
    }

    fun start() {
        if (advertising) return
        if (!hasPermissions()) {
            onStatusChanged("Bluetooth permission needed")
            return
        }
        val adapter = btManager?.adapter
        if (adapter == null || !adapter.isEnabled) {
            onStatusChanged("Bluetooth is OFF")
            return
        }
        val adv = adapter.bluetoothLeAdvertiser
        if (adv == null) {
            onStatusChanged("BLE advertising unsupported")
            return
        }

        runCatching {
            val server = btManager?.openGattServer(context, gattCallback) ?: run {
                onStatusChanged("Could not open BLE GATT server")
                return
            }
            gattServer = server

            val service = BluetoothGattService(serviceUuid, BluetoothGattService.SERVICE_TYPE_PRIMARY)
            val cmdChar = BluetoothGattCharacteristic(
                commandCharUuid,
                BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
                BluetoothGattCharacteristic.PERMISSION_WRITE
            )
            val stChar = BluetoothGattCharacteristic(
                statusCharUuid,
                BluetoothGattCharacteristic.PROPERTY_READ or BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                BluetoothGattCharacteristic.PERMISSION_READ
            )
            stChar.addDescriptor(
                BluetoothGattDescriptor(
                    cccdUuid,
                    BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE
                )
            )
            statusChar = stChar
            service.addCharacteristic(cmdChar)
            service.addCharacteristic(stChar)
            server.addService(service)

            val settings = AdvertiseSettings.Builder()
                .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_POWER)
                .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_LOW)
                .setConnectable(true)
                .setTimeout(0)
                .build()

            // Keep main ad packet compact (<=31 bytes): UUID + flags only; name goes in scan response.
            val data = AdvertiseData.Builder()
                .setIncludeDeviceName(false)
                .addServiceUuid(ParcelUuid(serviceUuid))
                .build()

            val scanResp = AdvertiseData.Builder()
                .setIncludeDeviceName(true)
                .build()

            advertiser = adv
            adv.startAdvertising(settings, data, scanResp, advertiseCallback)
        }.onFailure { e ->
            onStatusChanged("BLE start error: ${e.message}")
        }
    }

    fun stop() {
        runCatching { advertiser?.stopAdvertising(advertiseCallback) }
        runCatching { gattServer?.close() }
        advertiser = null
        gattServer = null
        statusChar = null
        advertising = false
    }

    private fun handleCommand(device: BluetoothDevice, jsonText: String) {
        val obj = runCatching { JSONObject(jsonText) }.getOrNull() ?: return
        when (obj.optString("op")) {
            "challenge" -> {
                val nonce = IDroidCrypto.randomNonceHex(16)
                activeNonceHex = nonce
                activeNonceExpiresAtMs = System.currentTimeMillis() + 15_000L
                notifyJson(device, JSONObject().put("op", "nonce").put("n", nonce))
            }
            "hotspot" -> {
                val action = obj.optString("action", "enable")
                val nonce = obj.optString("n")
                val sig = obj.optString("sig")
                val expectedNonce = activeNonceHex
                val validWindow = System.currentTimeMillis() <= activeNonceExpiresAtMs
                // Single-use nonce cleared immediately to prevent replay attacks.
                activeNonceHex = null

                if (expectedNonce == null || !validWindow || nonce != expectedNonce) {
                    notifyJson(device, JSONObject().put("op", "result").put("ok", false).put("msg", "Expired or invalid BLE challenge"))
                    return
                }

                val msg = IDroidCrypto.hotspotCommandMessage(action, nonce)
                val matchingKey = peerStore.activeBleKeys().firstOrNull { keyHex ->
                    IDroidCrypto.verifyHmacConstantTime(keyHex, msg, sig)
                }
                if (matchingKey == null) {
                    notifyJson(device, JSONObject().put("op", "result").put("ok", false).put("msg", "Unauthorized BLE request"))
                    return
                }

                val res = HotspotController.triggerHotspot(context, action)
                val resp = JSONObject()
                    .put("op", "result")
                    .put("ok", res.ok)
                    .put("mode", res.mode)
                    .put("enabled", res.enabled)
                    .put("msg", res.message)

                if (!res.ssid.isNullOrEmpty()) {
                    val credsJson = JSONObject()
                        .put("ssid", res.ssid)
                        .put("pwd", res.password ?: JSONObject.NULL)
                        .toString()
                        .toByteArray(Charsets.UTF_8)
                    val enc = IDroidCrypto.encryptAesGcmBase64(matchingKey, credsJson)
                    resp.put("creds", enc)
                }
                notifyJson(device, resp)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun notifyJson(device: BluetoothDevice, obj: JSONObject) {
        val ch = statusChar ?: return
        val bytes = obj.toString().toByteArray(Charsets.UTF_8)
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                gattServer?.notifyCharacteristicChanged(device, ch, false, bytes)
            } else {
                ch.value = bytes
                gattServer?.notifyCharacteristicChanged(device, ch, false)
            }
        }
    }
}
