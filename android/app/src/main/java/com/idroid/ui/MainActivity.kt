package com.idroid.ui

import android.Manifest
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import com.idroid.core.net.ClientUiState
import com.idroid.core.net.DiscoveredMac
import com.idroid.core.service.IDroidService
import com.idroid.features.hotspot.HotspotController

class MainActivity : ComponentActivity() {
    private var service by mutableStateOf<IDroidService?>(null)

    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            service = (binder as IDroidService.LocalBinder).service
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            service = null
        }
    }

    private val notifPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { /* service runs regardless */ }

    private val blePermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) {
        service?.startBleHotspotServer()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            notifPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
        val intent = Intent(this, IDroidService::class.java)
        ContextCompat.startForegroundService(this, intent)
        bindService(intent, connection, Context.BIND_AUTO_CREATE)

        setContent {
            MaterialTheme {
                val svc = service
                val emptyFlow = androidx.compose.runtime.remember {
                    kotlinx.coroutines.flow.MutableStateFlow(ClientUiState())
                }
                val uiState by (svc?.client?.state ?: emptyFlow).collectAsState()

                val filePicker = rememberLauncherForActivityResult(
                    ActivityResultContracts.OpenMultipleDocuments()
                ) { uris: List<Uri> ->
                    if (uris.isNotEmpty()) svc?.client?.sendFiles(uris)
                }

                val emptyBleFlow = remember { kotlinx.coroutines.flow.MutableStateFlow("BLE inactive") }
                val bleStatus by (svc?.bleStatus ?: emptyBleFlow).collectAsState()

                IDroidScreen(
                    localId = svc?.client?.localDeviceId()?.take(8) ?: "…",
                    state = uiState,
                    bleStatus = bleStatus,
                    onEnableBle = { requestBlePermissions() },
                    onEnableShizuku = { HotspotController.requestShizukuPermission() },
                    onConnect = { svc?.client?.connect(it) },
                    onConnectByAddress = { svc?.client?.connectByAddress(it) },
                    onConfirmPairing = { svc?.client?.confirmPairing(it) },
                    onSendFiles = { filePicker.launch(arrayOf("*/*")) },
                    onSendClipboard = { sendCurrentClipboard(svc) },
                    onUnpair = { svc?.client?.unpairAll() }
                )
            }
        }
    }

    private fun sendCurrentClipboard(svc: IDroidService?) {
        val cm = getSystemService(CLIPBOARD_SERVICE) as ClipboardManager
        val text = cm.primaryClip?.getItemAt(0)?.coerceToText(this)?.toString()
        if (!text.isNullOrEmpty()) {
            if (text.startsWith("http://") || text.startsWith("https://")) {
                svc?.client?.sendLink(text.trim())
            } else {
                svc?.client?.sendClipboard(text)
            }
        }
    }

    private fun requestBlePermissions() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            blePermissionLauncher.launch(
                arrayOf(
                    Manifest.permission.BLUETOOTH_ADVERTISE,
                    Manifest.permission.BLUETOOTH_CONNECT
                )
            )
        } else {
            service?.startBleHotspotServer()
        }
    }

    override fun onDestroy() {
        runCatching { unbindService(connection) }
        super.onDestroy()
    }
}

@Composable
private fun IDroidScreen(
    localId: String,
    state: ClientUiState,
    bleStatus: String,
    onEnableBle: () -> Unit,
    onEnableShizuku: () -> Unit,
    onConnect: (DiscoveredMac) -> Unit,
    onConnectByAddress: (String) -> Unit,
    onConfirmPairing: (Boolean) -> Unit,
    onSendFiles: () -> Unit,
    onSendClipboard: () -> Unit,
    onUnpair: () -> Unit
) {
    var manualAddress by remember { mutableStateOf("") }
    Scaffold { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            Text("iDroid", style = MaterialTheme.typography.headlineMedium, fontWeight = FontWeight.Bold)
            Text("Device ID: $localId • Android 16 Companion", style = MaterialTheme.typography.bodySmall)

            state.pendingPairing?.let { pairing ->
                Card(modifier = Modifier.fillMaxWidth()) {
                    Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text("Pair with ${pairing.peerName}?", fontWeight = FontWeight.SemiBold)
                        Text("Verify this 6-digit code matches your Mac:")
                        Text(
                            pairing.sasCode,
                            fontSize = 32.sp,
                            fontFamily = FontFamily.Monospace,
                            fontWeight = FontWeight.Bold
                        )
                        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            OutlinedButton(onClick = { onConfirmPairing(false) }) { Text("Decline") }
                            Button(onClick = { onConfirmPairing(true) }) { Text("Confirm & Pair") }
                        }
                    }
                }
            }

            if (state.connected) {
                Card(modifier = Modifier.fillMaxWidth()) {
                    Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Text("Connected to ${state.connectedMacName ?: "Mac"}", fontWeight = FontWeight.SemiBold)
                        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                            Button(onClick = onSendFiles) { Text("Send Files") }
                            OutlinedButton(onClick = onSendClipboard) { Text("Send Clipboard") }
                        }
                        state.transferStatus?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
                        OutlinedButton(onClick = onUnpair) { Text("Unpair") }
                    }
                }
            } else {
                Text("Nearby Macs on Wi-Fi", style = MaterialTheme.typography.titleMedium)
                if (state.discoveredMacs.isEmpty()) {
                    Text(
                        "Open iDroid on your Mac and enable Pairing Mode on the same Wi-Fi network.",
                        style = MaterialTheme.typography.bodyMedium
                    )
                } else {
                    state.discoveredMacs.forEach { mac ->
                        Card(modifier = Modifier.fillMaxWidth()) {
                            Row(
                                modifier = Modifier.fillMaxWidth().padding(14.dp),
                                horizontalArrangement = Arrangement.SpaceBetween
                            ) {
                                Column {
                                    Text(mac.serviceName, fontWeight = FontWeight.Medium)
                                    Text(
                                        "${mac.host.hostAddress}:${mac.port} • " +
                                            if (mac.pairable) "Ready to pair" else "Paired only",
                                        style = MaterialTheme.typography.bodySmall
                                    )
                                }
                                Button(onClick = { onConnect(mac) }) { Text("Connect") }
                            }
                        }
                    }
                }

                Spacer(Modifier.height(6.dp))
                Text("Or connect directly by IP (hotspot fallback)", style = MaterialTheme.typography.titleSmall)
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    OutlinedTextField(
                        value = manualAddress,
                        onValueChange = { manualAddress = it },
                        placeholder = { Text("192.168.1.10:47821") },
                        singleLine = true,
                        modifier = Modifier.weight(1f)
                    )
                    Button(
                        onClick = { onConnectByAddress(manualAddress) },
                        enabled = manualAddress.isNotBlank()
                    ) {
                        Text("Go")
                    }
                }
            }

            state.lastError?.let {
                Spacer(Modifier.height(4.dp))
                Text("Note: $it", color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
            }

            Spacer(Modifier.height(4.dp))
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("Offline Instant Hotspot (BLE)", fontWeight = FontWeight.SemiBold)
                    Text(
                        "Status: $bleStatus • " +
                            when {
                                HotspotController.isShizukuGranted() -> "Shizuku silent toggle active"
                                HotspotController.isShizukuAvailable() -> "Shizuku detected (tap to grant)"
                                else -> "1-tap notification fallback"
                            },
                        style = MaterialTheme.typography.bodySmall
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(onClick = onEnableBle) { Text("Enable BLE") }
                        if (HotspotController.isShizukuAvailable() && !HotspotController.isShizukuGranted()) {
                            Button(onClick = onEnableShizuku) { Text("Grant Shizuku") }
                        }
                    }
                }
            }
        }
    }
}
