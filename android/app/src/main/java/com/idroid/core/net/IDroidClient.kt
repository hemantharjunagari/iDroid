package com.idroid.core.net

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.provider.OpenableColumns
import android.util.Base64
import com.idroid.core.protocol.FileChunkPayload
import com.idroid.core.protocol.FrameStreamDecoder
import com.idroid.core.protocol.FrameType
import com.idroid.core.protocol.IDroidConstants
import com.idroid.core.protocol.IDroidCrypto
import com.idroid.core.protocol.RawFrame
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.File
import java.io.FileOutputStream
import java.net.InetAddress
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.Socket
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.SSLSocket

data class DiscoveredMac(
    val serviceName: String,
    val host: InetAddress,
    val port: Int,
    val deviceId: String?,
    val pairable: Boolean
)

data class PendingPairingState(
    val peerName: String,
    val deviceId: String,
    val certFingerprintHex: String,
    val sasCode: String
)

data class IncomingLink(
    val url: String,
    val title: String?,
    val openImmediately: Boolean
)

data class ClientUiState(
    val connected: Boolean = false,
    val connectedMacName: String? = null,
    val discoveredMacs: List<DiscoveredMac> = emptyList(),
    val pendingPairing: PendingPairingState? = null,
    val lastClipboardFromMac: String? = null,
    val lastLinkFromMac: IncomingLink? = null,
    val lastError: String? = null,
    val transferStatus: String? = null
)

class IDroidClient(
    private val context: Context,
    private val statusProvider: () -> JSONObject,
    private val onHotspotTrigger: (mode: String) -> Unit,
    private val onLinkReceived: (IncomingLink) -> Unit,
    private val onClipboardReceived: (String) -> Unit
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val identity: TlsIdentity.Identity = TlsIdentity.loadOrCreate()
    private val peerStore = PeerStore(context)

    private val _state = MutableStateFlow(ClientUiState())
    val state: StateFlow<ClientUiState> = _state

    private val nsdManager = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val connectivityManager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private val multicastLock: WifiManager.MulticastLock? =
        (context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager)
            ?.createMulticastLock("idroid-mdns")
            ?.apply { setReferenceCounted(false) }

    private var discoveryActive = false
    private var controlSocket: SSLSocket? = null
    private var controlOut: BufferedOutputStream? = null
    private var controlJob: Job? = null
    private var heartbeatJob: Job? = null
    private var reconnectJob: Job? = null
    private var lastMacTarget: DiscoveredMac? = null
    private var backoffIndex = 0
    private val backoffMs = longArrayOf(2_000, 5_000, 15_000, 30_000, 60_000)

    private var pendingPeerFp: String? = null
    private var pendingPeerHello: JSONObject? = null
    private var pendingSas: String? = null
    private var nextTransferId = 1L
    private val outgoingTransfers = mutableMapOf<Long, List<Uri>>()
    private var lastClipboardId: String? = null

    private val discoveryListener = object : NsdManager.DiscoveryListener {
        override fun onDiscoveryStarted(serviceType: String) = Unit
        override fun onDiscoveryStopped(serviceType: String) = Unit
        override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
            discoveryActive = false
        }
        override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {
            discoveryActive = false
        }

        override fun onServiceFound(serviceInfo: NsdServiceInfo) {
            if (!serviceInfo.serviceType.startsWith("_idroid._tcp")) return
            resolveService(serviceInfo)
        }

        override fun onServiceLost(serviceInfo: NsdServiceInfo) {
            val current = _state.value.discoveredMacs.filterNot { it.serviceName == serviceInfo.serviceName }
            _state.value = _state.value.copy(discoveredMacs = current)
        }
    }

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            backoffIndex = 0
            startDiscovery()
            sendStatusIfConnected()
        }

        override fun onLost(network: Network) {
            closeControlSocket()
        }
    }

    fun start() {
        val req = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .build()
        connectivityManager.registerNetworkCallback(req, networkCallback)
        startDiscovery()
    }

    fun stop() {
        runCatching { connectivityManager.unregisterNetworkCallback(networkCallback) }
        stopDiscovery()
        reconnectJob?.cancel()
        closeControlSocket()
    }

    fun trustedPeers(): List<TrustedPeer> = peerStore.allPeers()

    fun sharedPeerStore(): PeerStore = peerStore

    fun localDeviceId(): String = identity.deviceId

    fun unpairAll() {
        sendControlJson(FrameType.UNPAIR, JSONObject().put("reason", "user_unpaired"))
        peerStore.removeAll()
        closeControlSocket()
    }

    fun connect(mac: DiscoveredMac) {
        lastMacTarget = mac
        backoffIndex = 0
        reconnectJob?.cancel()
        controlJob?.cancel()
        controlJob = scope.launch { runControlSession(mac) }
    }

    /**
     * Direct IP:port fallback (works reliably even over Android's own Wi-Fi hotspot).
     */
    fun connectByAddress(addressInput: String) {
        val trimmed = addressInput.trim()
        if (trimmed.isEmpty()) return
        val parts = trimmed.split(":")
        val hostStr = parts[0].trim()
        val port = parts.getOrNull(1)?.trim()?.toIntOrNull() ?: IDroidConstants.DEFAULT_PORT
        _state.value = _state.value.copy(lastError = "Connecting to $hostStr:$port…")
        scope.launch {
            try {
                val inet = InetAddress.getByName(hostStr)
                connect(
                    DiscoveredMac(
                        serviceName = "$hostStr:$port",
                        host = inet,
                        port = port,
                        deviceId = null,
                        pairable = true
                    )
                )
            } catch (e: Exception) {
                _state.value = _state.value.copy(lastError = "Bad address '$trimmed': ${e.message}")
            }
        }
    }

    fun confirmPairing(accepted: Boolean) {
        val sas = pendingSas ?: return
        val fp = pendingPeerFp ?: return
        val hello = pendingPeerHello ?: return
        scope.launch {
            sendControlJson(
                FrameType.PAIR_REQUEST,
                JSONObject().put("accepted", accepted).put("sasCode", sas)
            )
            if (!accepted) {
                pendingSas = null
                _state.value = _state.value.copy(pendingPairing = null)
                closeControlSocket()
            } else {
                // Server will reply with PAIR_RESPONSE{accepted:true}; we persist peer then.
                val _unused = fp to hello
            }
        }
    }

    fun sendStatusIfConnected() {
        if (!_state.value.connected) return
        sendControlJson(FrameType.STATUS_UPDATE, statusProvider())
    }

    fun sendClipboard(text: String) {
        val id = IDroidCrypto.randomNonceHex(6)
        lastClipboardId = id
        sendControlJson(
            FrameType.CLIPBOARD_SET,
            JSONObject()
                .put("contentId", id)
                .put("text", text)
                .put("origin", "android")
                .put("tsMs", System.currentTimeMillis())
        )
    }

    fun sendLink(url: String, openImmediately: Boolean = false) {
        sendControlJson(
            FrameType.LINK_SHARE,
            JSONObject()
                .put("url", url)
                .put("openImmediately", openImmediately)
        )
    }

    fun sendFiles(uris: List<Uri>) {
        if (uris.isEmpty() || !_state.value.connected) return
        scope.launch {
            val transferId = nextTransferId++
            val filesJson = JSONArray()
            var totalBytes = 0L
            uris.forEachIndexed { idx, uri ->
                val (name, size) = queryFileMeta(uri)
                val mime = context.contentResolver.getType(uri) ?: "application/octet-stream"
                filesJson.put(
                    JSONObject()
                        .put("fileIndex", idx)
                        .put("name", name)
                        .put("sizeBytes", size)
                        .put("mimeType", mime)
                )
                totalBytes += size
            }
            outgoingTransfers[transferId] = uris
            sendControlJson(
                FrameType.FILE_OFFER,
                JSONObject()
                    .put("transferId", transferId)
                    .put("files", filesJson)
                    .put("totalBytes", totalBytes)
            )
            _state.value = _state.value.copy(transferStatus = "Waiting for Mac to accept ${uris.size} file(s)…")
        }
    }

    @Suppress("DEPRECATION")
    private fun resolveService(serviceInfo: NsdServiceInfo) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val cb = object : NsdManager.ServiceInfoCallback {
                override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) = Unit
                override fun onServiceUpdated(info: NsdServiceInfo) {
                    val addrs = info.hostAddresses
                    // Prefer IPv4 so we never try an unscoped link-local IPv6 address.
                    val preferred = addrs.firstOrNull { it is Inet4Address } ?: addrs.firstOrNull() ?: return
                    recordDiscoveredMac(info.serviceName, preferred, info.port, info.attributes)
                    runCatching { nsdManager.unregisterServiceInfoCallback(this) }
                }
                override fun onServiceLost() = Unit
                override fun onServiceInfoCallbackUnregistered() = Unit
            }
            runCatching { nsdManager.registerServiceInfoCallback(serviceInfo, { it.run() }, cb) }
        } else {
            nsdManager.resolveService(serviceInfo, object : NsdManager.ResolveListener {
                override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) = Unit
                override fun onServiceResolved(info: NsdServiceInfo) {
                    val host = info.host ?: return
                    recordDiscoveredMac(info.serviceName, host, info.port, info.attributes)
                }
            })
        }
    }

    private fun recordDiscoveredMac(
        serviceName: String,
        host: InetAddress,
        port: Int,
        attributes: Map<String, ByteArray?>
    ) {
        val mac = DiscoveredMac(
            serviceName = serviceName,
            host = host,
            port = port,
            deviceId = attributes["id"]?.toString(Charsets.UTF_8),
            pairable = attributes["pair"]?.toString(Charsets.UTF_8) == "1"
        )
        val updated = _state.value.discoveredMacs
            .filterNot { it.serviceName == mac.serviceName }
            .plus(mac)
        _state.value = _state.value.copy(discoveredMacs = updated)

        // Auto-connect to already paired Mac without user action.
        if (!_state.value.connected && mac.deviceId != null &&
            peerStore.allPeers().any { it.deviceId == mac.deviceId }
        ) {
            connect(mac)
        }
    }

    private fun startDiscovery() {
        if (discoveryActive) return
        runCatching { multicastLock?.acquire() }
        runCatching {
            nsdManager.discoverServices(IDroidConstants.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, discoveryListener)
            discoveryActive = true
        }
    }

    private fun stopDiscovery() {
        if (!discoveryActive) return
        runCatching { nsdManager.stopServiceDiscovery(discoveryListener) }
        runCatching { if (multicastLock?.isHeld == true) multicastLock.release() }
        discoveryActive = false
    }

    private fun openMutualTlsSocket(
        sslCtx: javax.net.ssl.SSLContext,
        host: InetAddress,
        port: Int
    ): SSLSocket {
        val raw = Socket().apply {
            tcpNoDelay = true
            connect(InetSocketAddress(host, port), 10_000)
        }
        return (sslCtx.socketFactory.createSocket(raw, host.hostAddress, port, true) as SSLSocket).apply {
            tcpNoDelay = true
            enabledProtocols = arrayOf("TLSv1.3", "TLSv1.2").filter { it in supportedProtocols }.toTypedArray()
            startHandshake()
        }
    }

    private suspend fun runControlSession(mac: DiscoveredMac) {
        val peerCertFp = AtomicReference<String?>(null)
        val localNonce = IDroidCrypto.randomNonceHex()
        try {
            val sslCtx = TlsIdentity.createSSLContext(identity) { fp -> peerCertFp.set(fp) }
            val socket = openMutualTlsSocket(sslCtx, mac.host, mac.port)
            controlSocket = socket
            val out = BufferedOutputStream(socket.getOutputStream())
            controlOut = out

            val fp = peerCertFp.get()
            val hello = JSONObject()
                .put("version", IDroidConstants.PROTOCOL_VERSION)
                .put("role", "control")
                .put("sessionId", JSONObject.NULL)
                .put("deviceId", identity.deviceId)
                .put("name", Build.MODEL ?: "Android")
                .put("os", "android")
                .put("osVersion", Build.VERSION.RELEASE ?: "16")
                .put("appVersion", "0.0.1")
                .put("paired", fp != null && peerStore.isTrusted(fp))
                .put("nonceHex", localNonce)
                .put("capabilities", JSONArray(listOf("files", "clipboard", "hotspot")))

            synchronized(out) {
                out.write(RawFrame.json(FrameType.HELLO, hello))
                out.flush()
            }

            val input = DataInputStream(socket.getInputStream())
            val decoder = FrameStreamDecoder()
            val readBuf = ByteArray(16_384)

            while (scope.isActive && !socket.isClosed) {
                val n = input.read(readBuf)
                if (n <= 0) break
                decoder.append(readBuf, 0, n)
                while (true) {
                    val frame = decoder.nextFrame() ?: break
                    handleControlFrame(frame, peerCertFp.get(), localNonce, mac)
                }
            }
        } catch (e: Exception) {
            _state.value = _state.value.copy(lastError = "${e.javaClass.simpleName}: ${e.message}")
        } finally {
            closeControlSocket()
            scheduleReconnectIfNeeded()
        }
    }

    private fun handleControlFrame(
        frame: RawFrame,
        peerCertFp: String?,
        localNonce: String,
        mac: DiscoveredMac
    ) {
        when (frame.type) {
            FrameType.HELLO -> {
                val serverHello = frame.payloadAsJson()
                val fp = peerCertFp ?: return closeControlSocket()
                val serverNonce = serverHello.getString("nonceHex")
                // Send ECDSA P-256 proof-of-possession over nonces + Mac cert fingerprint.
                val challenge = TlsIdentity.authChallengeBytes(serverNonce, localNonce, fp, null)
                val sig = TlsIdentity.signAuthChallenge(identity, challenge)
                val authObj = JSONObject()
                    .put("certDerB64", Base64.encodeToString(identity.certificate.encoded, Base64.NO_WRAP))
                    .put("signatureB64", Base64.encodeToString(sig, Base64.NO_WRAP))
                sendControlJsonSync(FrameType.CLIENT_AUTH, authObj)

                val trusted = peerStore.findByFingerprint(fp)
                if (trusted != null) {
                    onAuthenticated(trusted.name)
                } else {
                    val sas = IDroidCrypto.computeSasCode(
                        fpA = identity.certFingerprintHex,
                        fpB = fp,
                        nonceA = localNonce,
                        nonceB = serverNonce
                    )
                    pendingPeerFp = fp
                    pendingPeerHello = serverHello
                    pendingSas = sas
                    _state.value = _state.value.copy(
                        lastError = null,
                        pendingPairing = PendingPairingState(
                            peerName = serverHello.optString("name", mac.serviceName),
                            deviceId = serverHello.getString("deviceId"),
                            certFingerprintHex = fp,
                            sasCode = sas
                        )
                    )
                }
            }
            FrameType.PAIR_RESPONSE -> {
                val resp = frame.payloadAsJson()
                val accepted = resp.optBoolean("accepted", false)
                val fp = pendingPeerFp
                val hello = pendingPeerHello
                pendingSas = null
                _state.value = _state.value.copy(pendingPairing = null)
                if (accepted && fp != null && hello != null) {
                    val peer = TrustedPeer(
                        deviceId = hello.getString("deviceId"),
                        name = hello.optString("name", mac.serviceName),
                        os = hello.optString("os", "macos"),
                        certFingerprintHex = fp,
                        pairedAtMs = System.currentTimeMillis()
                    )
                    peerStore.save(peer)
                    onAuthenticated(peer.name)
                } else {
                    _state.value = _state.value.copy(lastError = "Pairing rejected by Mac")
                    closeControlSocket()
                }
            }
            FrameType.PING -> {
                val ts = frame.payloadAsJson().optLong("tsMs", System.currentTimeMillis())
                sendControlJson(FrameType.PONG, JSONObject().put("tsMs", ts))
            }
            FrameType.STATUS_REQUEST -> sendStatusIfConnected()
            FrameType.HOTSPOT_TRIGGER -> {
                val mode = frame.payloadAsJson().optString("mode", "auto")
                onHotspotTrigger(mode)
            }
            FrameType.BLE_KEY_SYNC -> {
                val keyHex = frame.payloadAsJson().optString("bleKeyHex")
                val fp = peerCertFp
                if (fp != null && keyHex.length == 64) {
                    peerStore.updateBleKey(fp, keyHex)
                }
            }
            FrameType.LINK_SHARE -> {
                val o = frame.payloadAsJson()
                val link = IncomingLink(
                    url = o.getString("url"),
                    title = if (o.isNull("title")) null else o.optString("title"),
                    openImmediately = o.optBoolean("openImmediately", false)
                )
                _state.value = _state.value.copy(lastLinkFromMac = link)
                onLinkReceived(link)
            }
            FrameType.CLIPBOARD_SET -> {
                val o = frame.payloadAsJson()
                val id = o.optString("contentId")
                if (id != lastClipboardId) {
                    lastClipboardId = id
                    val text = o.optString("text")
                    _state.value = _state.value.copy(lastClipboardFromMac = text)
                    onClipboardReceived(text)
                }
            }
            FrameType.FILE_ACCEPT -> {
                val o = frame.payloadAsJson()
                val transferId = o.getLong("transferId")
                val sessionId = o.getString("sessionId")
                val uris = outgoingTransfers.remove(transferId) ?: return
                val target = lastMacTarget ?: return
                scope.launch { uploadFiles(target, transferId, sessionId, uris) }
            }
            FrameType.FILE_REJECT -> {
                val transferId = frame.payloadAsJson().getLong("transferId")
                outgoingTransfers.remove(transferId)
                _state.value = _state.value.copy(transferStatus = "Transfer declined on Mac")
            }
            FrameType.FILE_OFFER -> {
                // Phase 1 auto-accepts incoming files from the already-paired Mac into app Downloads.
                val offer = frame.payloadAsJson()
                val transferId = offer.getLong("transferId")
                val sessionId = "f-${IDroidCrypto.randomNonceHex(8)}"
                val target = lastMacTarget ?: return
                sendControlJsonSync(
                    FrameType.FILE_ACCEPT,
                    JSONObject()
                        .put("transferId", transferId)
                        .put("sessionId", sessionId)
                        .put("resumeOffset", 0)
                )
                scope.launch { downloadFiles(target, sessionId, offer.getJSONArray("files")) }
            }
            FrameType.ERROR -> {
                val err = frame.payloadAsJson()
                _state.value = _state.value.copy(lastError = "${err.optString("code")}: ${err.optString("message")}")
            }
            FrameType.UNPAIR -> {
                peerStore.removeAll()
                closeControlSocket()
            }
            else -> Unit
        }
    }

    private fun onAuthenticated(macName: String) {
        backoffIndex = 0
        _state.value = _state.value.copy(connected = true, connectedMacName = macName, lastError = null)
        sendStatusIfConnected()
        heartbeatJob?.cancel()
        heartbeatJob = scope.launch {
            while (isActive && _state.value.connected) {
                delay(IDroidConstants.IDLE_HEARTBEAT_MS)
                sendControlJson(FrameType.PING, JSONObject().put("tsMs", System.currentTimeMillis()))
            }
        }
    }

    private fun uploadFiles(mac: DiscoveredMac, transferId: Long, sessionId: String, uris: List<Uri>) {
        var peerFp: String? = null
        try {
            val sslCtx = TlsIdentity.createSSLContext(identity) { peerFp = it }
            val socket = openMutualTlsSocket(sslCtx, mac.host, mac.port)
            socket.use { s ->
                val fp = peerFp
                require(fp != null && peerStore.isTrusted(fp)) { "Untrusted peer on data socket" }
                val out = BufferedOutputStream(s.getOutputStream(), IDroidConstants.RECOMMENDED_FILE_CHUNK_BYTES)
                val inp = DataInputStream(s.getInputStream())
                val clientNonce = sendHelloAndGetNonce(out, "file", sessionId)
                completeDataSocketAuth(inp, out, fp, clientNonce, sessionId)
                val buf = ByteArray(IDroidConstants.RECOMMENDED_FILE_CHUNK_BYTES)
                uris.forEachIndexed { fileIndex, uri ->
                    val hasher = MessageDigest.getInstance("SHA-256")
                    var offset = 0L
                    context.contentResolver.openInputStream(uri)?.use { ins ->
                        while (true) {
                            val read = ins.read(buf)
                            if (read <= 0) break
                            val slice = if (read == buf.size) buf else buf.copyOf(read)
                            hasher.update(slice)
                            out.write(FileChunkPayload(transferId, fileIndex, offset, slice).encodeFrame())
                            offset += read
                        }
                    }
                    out.flush()
                    sendControlJson(
                        FrameType.FILE_COMPLETE,
                        JSONObject()
                            .put("transferId", transferId)
                            .put("fileIndex", fileIndex)
                            .put("sha256Hex", with(IDroidCrypto) { hasher.digest().toHexString() })
                    )
                }
                _state.value = _state.value.copy(transferStatus = "Sent ${uris.size} file(s) to Mac")
            }
        } catch (e: Exception) {
            _state.value = _state.value.copy(transferStatus = "Send failed: ${e.message}")
        }
    }

    private fun downloadFiles(mac: DiscoveredMac, sessionId: String, files: JSONArray) {
        var peerFp: String? = null
        try {
            val sslCtx = TlsIdentity.createSSLContext(identity) { peerFp = it }
            val socket = openMutualTlsSocket(sslCtx, mac.host, mac.port)
            socket.use { s ->
                val fp = peerFp
                require(fp != null && peerStore.isTrusted(fp)) { "Untrusted peer on data socket" }
                val out = BufferedOutputStream(s.getOutputStream())
                val input = DataInputStream(s.getInputStream())
                val clientNonce = sendHelloAndGetNonce(out, "file", sessionId)
                val decoder = FrameStreamDecoder()
                completeDataSocketAuth(input, out, fp, clientNonce, sessionId, decoder)
                val destDir = context.getExternalFilesDir(android.os.Environment.DIRECTORY_DOWNLOADS) ?: context.filesDir
                val metaByIndex = (0 until files.length()).associate { i ->
                    val o = files.getJSONObject(i)
                    o.getInt("fileIndex") to o
                }
                val totalExpected = metaByIndex.values.sumOf { it.getLong("sizeBytes") }
                var totalReceived = 0L
                val writers = mutableMapOf<Int, FileOutputStream>()
                val buf = ByteArray(IDroidConstants.RECOMMENDED_FILE_CHUNK_BYTES)

                while (totalReceived < totalExpected) {
                    val n = input.read(buf)
                    if (n <= 0) break
                    decoder.append(buf, 0, n)
                    while (true) {
                        val frame = decoder.nextFrame() ?: break
                        if (frame.type == FrameType.FILE_CHUNK) {
                            val chunk = FileChunkPayload.decode(frame.payload)
                            val meta = metaByIndex[chunk.fileIndex] ?: continue
                            val name = File(meta.getString("name")).name
                            val fos = writers.getOrPut(chunk.fileIndex) {
                                FileOutputStream(File(destDir, name))
                            }
                            fos.write(chunk.data)
                            totalReceived += chunk.data.size
                        }
                    }
                }
                writers.values.forEach { runCatching { it.close() } }
                _state.value = _state.value.copy(transferStatus = "Saved ${metaByIndex.size} file(s) from Mac")
            }
        } catch (e: Exception) {
            _state.value = _state.value.copy(transferStatus = "Receive failed: ${e.message}")
        }
    }

    private fun sendHelloAndGetNonce(out: BufferedOutputStream, role: String, sessionId: String?): String {
        val nonce = IDroidCrypto.randomNonceHex()
        val hello = JSONObject()
            .put("version", IDroidConstants.PROTOCOL_VERSION)
            .put("role", role)
            .put("sessionId", sessionId ?: JSONObject.NULL)
            .put("deviceId", identity.deviceId)
            .put("name", Build.MODEL ?: "Android")
            .put("os", "android")
            .put("osVersion", Build.VERSION.RELEASE ?: "16")
            .put("appVersion", "0.0.1")
            .put("paired", true)
            .put("nonceHex", nonce)
            .put("capabilities", JSONArray(listOf("files", "clipboard", "hotspot")))
        out.write(RawFrame.json(FrameType.HELLO, hello))
        out.flush()
        return nonce
    }

    private fun completeDataSocketAuth(
        input: DataInputStream,
        out: BufferedOutputStream,
        serverCertFp: String,
        clientNonce: String,
        sessionId: String,
        decoder: FrameStreamDecoder = FrameStreamDecoder()
    ) {
        val buf = ByteArray(4096)
        while (true) {
            val n = input.read(buf)
            if (n <= 0) error("Closed before server HELLO on data socket")
            decoder.append(buf, 0, n)
            val frame = decoder.nextFrame() ?: continue
            if (frame.type == FrameType.HELLO) {
                val serverNonce = frame.payloadAsJson().getString("nonceHex")
                val challenge = TlsIdentity.authChallengeBytes(serverNonce, clientNonce, serverCertFp, sessionId)
                val sig = TlsIdentity.signAuthChallenge(identity, challenge)
                val auth = JSONObject()
                    .put("certDerB64", Base64.encodeToString(identity.certificate.encoded, Base64.NO_WRAP))
                    .put("signatureB64", Base64.encodeToString(sig, Base64.NO_WRAP))
                out.write(RawFrame.json(FrameType.CLIENT_AUTH, auth))
                out.flush()
                return
            }
            if (frame.type == FrameType.ERROR) {
                error(frame.payloadAsJson().optString("message", "Data socket rejected"))
            }
        }
    }

    private fun sendControlJson(type: FrameType, obj: JSONObject) {
        scope.launch {
            sendControlJsonSync(type, obj)
        }
    }

    private fun sendControlJsonSync(type: FrameType, obj: JSONObject) {
        val out = controlOut ?: return
        runCatching {
            val bytes = RawFrame.json(type, obj)
            synchronized(out) {
                out.write(bytes)
                out.flush()
            }
        }
    }

    private fun closeControlSocket() {
        heartbeatJob?.cancel()
        runCatching { controlSocket?.close() }
        controlSocket = null
        controlOut = null
        _state.value = _state.value.copy(connected = false, connectedMacName = null, pendingPairing = null)
    }

    private fun scheduleReconnectIfNeeded() {
        val target = lastMacTarget ?: return
        if (peerStore.allPeers().isEmpty()) return
        val delayMs = backoffMs[backoffIndex.coerceAtMost(backoffMs.lastIndex)]
        backoffIndex = (backoffIndex + 1).coerceAtMost(backoffMs.lastIndex)
        reconnectJob?.cancel()
        reconnectJob = scope.launch {
            delay(delayMs)
            if (!_state.value.connected) {
                runControlSession(target)
            }
        }
    }

    private fun queryFileMeta(uri: Uri): Pair<String, Long> {
        var name = "file"
        var size = 0L
        context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)
            ?.use { c ->
                if (c.moveToFirst()) {
                    val ni = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    val si = c.getColumnIndex(OpenableColumns.SIZE)
                    if (ni >= 0 && !c.isNull(ni)) name = c.getString(ni)
                    if (si >= 0 && !c.isNull(si)) size = c.getLong(si)
                }
            }
        return name to size
    }
}
