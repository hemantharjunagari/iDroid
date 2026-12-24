package com.idroid.core.net

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.idroid.core.protocol.IDroidCrypto
import org.json.JSONArray
import org.json.JSONObject
import java.math.BigInteger
import java.net.Socket
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.Principal
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.Calendar
import java.util.Date
import javax.net.ssl.KeyManager
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.X509ExtendedKeyManager
import javax.net.ssl.X509ExtendedTrustManager
import javax.security.auth.x500.X500Principal

data class TrustedPeer(
    val deviceId: String,
    val name: String,
    val os: String,
    val certFingerprintHex: String,
    val pairedAtMs: Long,
    val bleKeyHex: String? = null
)

class PeerStore(context: Context) {
    private val prefs = context.getSharedPreferences("idroid_trusted_peers", Context.MODE_PRIVATE)

    fun allPeers(): List<TrustedPeer> {
        val raw = prefs.getString("peers", "[]") ?: "[]"
        val arr = JSONArray(raw)
        return buildList {
            for (i in 0 until arr.length()) {
                val o = arr.getJSONObject(i)
                add(
                    TrustedPeer(
                        deviceId = o.getString("deviceId"),
                        name = o.getString("name"),
                        os = o.getString("os"),
                        certFingerprintHex = o.getString("certFingerprintHex").lowercase(),
                        pairedAtMs = o.getLong("pairedAtMs"),
                        bleKeyHex = if (o.isNull("bleKeyHex") || !o.has("bleKeyHex")) null else o.optString("bleKeyHex")
                    )
                )
            }
        }
    }

    fun findByFingerprint(fpHex: String): TrustedPeer? =
        allPeers().firstOrNull { it.certFingerprintHex.equals(fpHex, ignoreCase = true) }

    fun isTrusted(fpHex: String): Boolean = findByFingerprint(fpHex) != null

    fun save(peer: TrustedPeer) {
        val existing = findByFingerprint(peer.certFingerprintHex)
        val merged = peer.copy(
            certFingerprintHex = peer.certFingerprintHex.lowercase(),
            bleKeyHex = peer.bleKeyHex ?: existing?.bleKeyHex
        )
        val updated = allPeers()
            .filterNot { it.certFingerprintHex.equals(merged.certFingerprintHex, ignoreCase = true) }
            .plus(merged)
        persist(updated)
    }

    fun updateBleKey(fpHex: String, bleKeyHex: String) {
        val peer = findByFingerprint(fpHex) ?: return
        save(peer.copy(bleKeyHex = bleKeyHex.lowercase()))
    }

    fun activeBleKeys(): List<String> =
        allPeers().mapNotNull { it.bleKeyHex?.takeIf { k -> k.length == 64 } }

    fun removeAll() {
        prefs.edit().remove("peers").apply()
    }

    private fun persist(peers: List<TrustedPeer>) {
        val arr = JSONArray()
        for (p in peers) {
            arr.put(
                JSONObject()
                    .put("deviceId", p.deviceId)
                    .put("name", p.name)
                    .put("os", p.os)
                    .put("certFingerprintHex", p.certFingerprintHex)
                    .put("pairedAtMs", p.pairedAtMs)
                    .put("bleKeyHex", p.bleKeyHex ?: JSONObject.NULL)
            )
        }
        prefs.edit().putString("peers", arr.toString()).apply()
    }
}

/**
 * Hardware-backed (TEE/StrongBox when available) ECDSA P-256 identity inside AndroidKeyStore.
 * Zero external crypto libraries required.
 */
object TlsIdentity {
    private const val KEY_ALIAS = "idroid_local_p256_identity"

    data class Identity(
        val privateKey: PrivateKey,
        val certificate: X509Certificate,
        val certFingerprintHex: String,
        val deviceId: String
    )

    fun loadOrCreate(): Identity {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (!ks.containsAlias(KEY_ALIAS)) {
            generateSelfSignedECKey()
        }
        val entry = ks.getEntry(KEY_ALIAS, null) as KeyStore.PrivateKeyEntry
        val cert = entry.certificate as X509Certificate
        val fp = IDroidCrypto.sha256Hex(cert.encoded)
        return Identity(
            privateKey = entry.privateKey,
            certificate = cert,
            certFingerprintHex = fp,
            deviceId = IDroidCrypto.deviceIdFromCertSha256Hex(fp)
        )
    }

    fun authChallengeBytes(
        serverNonceHex: String,
        clientNonceHex: String,
        serverCertFingerprintHex: String,
        sessionId: String?
    ): ByteArray {
        val sid = sessionId ?: ""
        return "iDroid-v1-auth|${serverNonceHex.lowercase()}|${clientNonceHex.lowercase()}|${serverCertFingerprintHex.lowercase()}|$sid"
            .toByteArray(Charsets.UTF_8)
    }

    /**
     * Signs an auth challenge with the hardware-backed AndroidKeyStore ECDSA P-256 key.
     * Avoids Conscrypt <-> Network.framework TLS CertificateRequest incompatibilities.
     */
    fun signAuthChallenge(identity: Identity, challenge: ByteArray): ByteArray {
        val sig = java.security.Signature.getInstance("SHA256withECDSA")
        sig.initSign(identity.privateKey)
        sig.update(challenge)
        return sig.sign()
    }

    /**
     * Builds a mutual-TLS SSLContext.
     * Note: server leaf cert fingerprint is captured during handshake and strictly enforced
     * (either matching PeerStore or completing the 6-digit SAS pairing handshake).
     */
    fun createSSLContext(
        identity: Identity,
        onPeerCertFingerprint: (String) -> Unit
    ): SSLContext {
        val keyManager = object : X509ExtendedKeyManager() {
            override fun getClientAliases(keyType: String?, issuers: Array<out Principal>?): Array<String> =
                arrayOf(KEY_ALIAS)

            override fun chooseClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, socket: Socket?): String =
                KEY_ALIAS

            // Required on Android 16 (ConscryptEngineSocket calls the SSLEngine variant; base class returns null!)
            override fun chooseEngineClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, engine: SSLEngine?): String =
                KEY_ALIAS

            override fun getServerAliases(keyType: String?, issuers: Array<out Principal>?): Array<String>? = null
            override fun chooseServerAlias(keyType: String?, issuers: Array<out Principal>?, socket: Socket?): String? = null
            override fun chooseEngineServerAlias(keyType: String?, issuers: Array<out Principal>?, engine: SSLEngine?): String? = null
            override fun getCertificateChain(alias: String?): Array<X509Certificate>? =
                if (alias == KEY_ALIAS) arrayOf(identity.certificate) else null
            override fun getPrivateKey(alias: String?): PrivateKey? =
                if (alias == KEY_ALIAS) identity.privateKey else null
        }

        val trustManager = object : X509ExtendedTrustManager() {
            private fun captureLeaf(chain: Array<out X509Certificate>?) {
                val leaf = chain?.firstOrNull()
                    ?: throw java.security.cert.CertificateException("Missing server certificate")
                onPeerCertFingerprint(IDroidCrypto.sha256Hex(leaf.encoded))
            }

            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) = Unit
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) = Unit
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) = captureLeaf(chain)
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) = captureLeaf(chain)
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) = captureLeaf(chain)
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }

        return SSLContext.getInstance("TLS").apply {
            init(arrayOf<KeyManager>(keyManager), arrayOf(trustManager), SecureRandom())
        }
    }

    private fun generateSelfSignedECKey() {
        val now = Calendar.getInstance()
        val end = Calendar.getInstance().apply { add(Calendar.YEAR, 10) }
        val safeName = (Build.MODEL ?: "Android").replace("/", "-").take(48)
        val spec = KeyGenParameterSpec.Builder(
            KEY_ALIAS,
            KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_VERIFY
        )
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(KeyProperties.DIGEST_SHA256)
            .setCertificateSubject(X500Principal("CN=iDroid-$safeName"))
            .setCertificateSerialNumber(BigInteger(64, SecureRandom()))
            .setCertificateNotBefore(Date(now.timeInMillis))
            .setCertificateNotAfter(Date(end.timeInMillis))
            .build()

        KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").apply {
            initialize(spec)
            generateKeyPair()
        }
    }
}
