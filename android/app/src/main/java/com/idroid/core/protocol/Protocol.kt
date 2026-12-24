package com.idroid.core.protocol

import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.security.SecureRandom

object IDroidConstants {
    const val PROTOCOL_VERSION = 1
    const val SERVICE_TYPE = "_idroid._tcp."
    const val DEFAULT_PORT = 47821
    const val HEADER_SIZE = 5
    const val MAX_CONTROL_PAYLOAD_BYTES = 1_048_576      // 1 MiB
    const val MAX_DATA_PAYLOAD_BYTES = 16_777_216        // 16 MiB
    const val RECOMMENDED_FILE_CHUNK_BYTES = 65_536      // 64 KiB
    const val MAX_FILE_CHUNK_BYTES = 262_144             // 256 KiB
    const val IDLE_HEARTBEAT_MS = 30_000L
    const val BATTERY_SAVER_HEARTBEAT_MS = 60_000L

    // Offline BLE Instant Hotspot GATT UUIDs
    const val BLE_SERVICE_UUID = "6944726f-6964-424c-4501-000000000001"
    const val BLE_COMMAND_CHAR_UUID = "6944726f-6964-424c-4501-000000000002"
    const val BLE_STATUS_CHAR_UUID = "6944726f-6964-424c-4501-000000000003"
}

enum class FrameType(val code: Byte) {
    // Core & Pairing
    HELLO(0x01),
    PAIR_REQUEST(0x02),
    PAIR_RESPONSE(0x03),
    UNPAIR(0x04),
    PING(0x05),
    PONG(0x06),
    ERROR(0x07),
    CLIENT_AUTH(0x08),

    // Status & Hotspot
    STATUS_UPDATE(0x10),
    STATUS_REQUEST(0x11),
    HOTSPOT_TRIGGER(0x12),
    HOTSPOT_INFO(0x13),
    BLE_KEY_SYNC(0x14),

    // Files & Links
    FILE_OFFER(0x20),
    FILE_ACCEPT(0x21),
    FILE_REJECT(0x22),
    FILE_CHUNK(0x23),
    FILE_COMPLETE(0x24),
    FILE_CANCEL(0x25),
    LINK_SHARE(0x26),

    // Clipboard
    CLIPBOARD_SET(0x30),
    CLIPBOARD_REQUEST(0x31),

    // Notifications & Calls
    NOTIF_POST(0x40),
    NOTIF_DISMISS(0x41),
    NOTIF_ACTION(0x42),
    CALL_STATE(0x43),
    CALL_ACTION(0x44),

    // SMS
    SMS_THREADS_REQ(0x50),
    SMS_THREADS_RESP(0x51),
    SMS_MESSAGES_REQ(0x52),
    SMS_MESSAGES_RESP(0x53),
    SMS_SEND(0x54),
    SMS_SEND_RESULT(0x55),

    // Screen Mirroring
    MIRROR_START(0x60),
    MIRROR_STOP(0x61),
    MIRROR_CONFIG(0x62),
    VIDEO_FRAME(0x63),
    INPUT_EVENT(0x64),

    // Continuity Camera
    CAMERA_START(0x70),
    CAMERA_STOP(0x71),
    CAMERA_CONFIG(0x72),

    // Graceful shutdown
    BYE(0xFE.toByte());

    val isBinaryDataFrame: Boolean
        get() = this == FILE_CHUNK || this == VIDEO_FRAME

    companion object {
        private val byCode = entries.associateBy { it.code }
        fun fromCode(code: Byte): FrameType? = byCode[code]
    }
}

class ProtocolException(message: String) : Exception(message)

data class RawFrame(val type: FrameType, val payload: ByteArray) {
    fun encode(): ByteArray {
        val limit = if (type.isBinaryDataFrame) {
            IDroidConstants.MAX_DATA_PAYLOAD_BYTES
        } else {
            IDroidConstants.MAX_CONTROL_PAYLOAD_BYTES
        }
        if (payload.size > limit) {
            throw ProtocolException("Payload ${payload.size} exceeds limit $limit")
        }
        return ByteBuffer.allocate(IDroidConstants.HEADER_SIZE + payload.size)
            .order(ByteOrder.BIG_ENDIAN)
            .putInt(payload.size)
            .put(type.code)
            .put(payload)
            .array()
    }

    fun payloadAsJson(): JSONObject = JSONObject(String(payload, Charsets.UTF_8))

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is RawFrame) return false
        return type == other.type && payload.contentEquals(other.payload)
    }

    override fun hashCode(): Int = 31 * type.hashCode() + payload.contentHashCode()

    companion object {
        fun json(type: FrameType, obj: JSONObject): ByteArray =
            RawFrame(type, obj.toString().toByteArray(Charsets.UTF_8)).encode()
    }
}

/**
 * Incremental big-endian stream frame decoder handling partial and coalesced reads.
 */
class FrameStreamDecoder {
    private val buffer = ByteArrayOutputStream()

    fun append(bytes: ByteArray, offset: Int = 0, length: Int = bytes.size - offset) {
        if (length > 0) {
            buffer.write(bytes, offset, length)
        }
    }

    fun nextFrame(): RawFrame? {
        val current = buffer.toByteArray()
        if (current.size < IDroidConstants.HEADER_SIZE) return null

        val header = ByteBuffer.wrap(current, 0, IDroidConstants.HEADER_SIZE)
            .order(ByteOrder.BIG_ENDIAN)
        val length = header.int
        val rawType = header.get()

        if (length < 0) throw ProtocolException("Negative frame length: $length")
        val type = FrameType.fromCode(rawType)
            ?: throw ProtocolException("Unknown frame type: 0x%02X".format(rawType))
        val limit = if (type.isBinaryDataFrame) {
            IDroidConstants.MAX_DATA_PAYLOAD_BYTES
        } else {
            IDroidConstants.MAX_CONTROL_PAYLOAD_BYTES
        }
        if (length > limit) {
            throw ProtocolException("Frame payload $length exceeds limit $limit")
        }

        val total = IDroidConstants.HEADER_SIZE + length
        if (current.size < total) return null

        val payload = current.copyOfRange(IDroidConstants.HEADER_SIZE, total)
        buffer.reset()
        if (current.size > total) {
            buffer.write(current, total, current.size - total)
        }
        return RawFrame(type, payload)
    }
}

/**
 * Binary FILE_CHUNK (0x23): [8B transferId][4B fileIndex][8B offsetBytes][raw bytes]
 */
data class FileChunkPayload(
    val transferId: Long,
    val fileIndex: Int,
    val offsetBytes: Long,
    val data: ByteArray
) {
    fun encodePayload(): ByteArray =
        ByteBuffer.allocate(HEADER_SIZE + data.size)
            .order(ByteOrder.BIG_ENDIAN)
            .putLong(transferId)
            .putInt(fileIndex)
            .putLong(offsetBytes)
            .put(data)
            .array()

    fun encodeFrame(): ByteArray = RawFrame(FrameType.FILE_CHUNK, encodePayload()).encode()

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is FileChunkPayload) return false
        return transferId == other.transferId &&
            fileIndex == other.fileIndex &&
            offsetBytes == other.offsetBytes &&
            data.contentEquals(other.data)
    }

    override fun hashCode(): Int {
        var r = transferId.hashCode()
        r = 31 * r + fileIndex
        r = 31 * r + offsetBytes.hashCode()
        r = 31 * r + data.contentHashCode()
        return r
    }

    companion object {
        const val HEADER_SIZE = 20

        fun decode(payload: ByteArray): FileChunkPayload {
            if (payload.size < HEADER_SIZE) {
                throw ProtocolException("Truncated FILE_CHUNK: ${payload.size} < $HEADER_SIZE")
            }
            val bb = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN)
            val transferId = bb.long
            val fileIndex = bb.int
            val offsetBytes = bb.long
            val data = payload.copyOfRange(HEADER_SIZE, payload.size)
            return FileChunkPayload(transferId, fileIndex, offsetBytes, data)
        }
    }
}

/**
 * Binary VIDEO_FRAME (0x63): [8B ptsUs][1B flags][Annex-B H.264 bytes]
 */
data class VideoFramePayload(
    val ptsUs: Long,
    val flags: Byte,
    val nalBytes: ByteArray
) {
    val isKeyframe: Boolean get() = (flags.toInt() and FLAG_KEYFRAME.toInt()) != 0
    val isCodecConfig: Boolean get() = (flags.toInt() and FLAG_CODEC_CONFIG.toInt()) != 0

    fun encodePayload(): ByteArray =
        ByteBuffer.allocate(HEADER_SIZE + nalBytes.size)
            .order(ByteOrder.BIG_ENDIAN)
            .putLong(ptsUs)
            .put(flags)
            .put(nalBytes)
            .array()

    fun encodeFrame(): ByteArray = RawFrame(FrameType.VIDEO_FRAME, encodePayload()).encode()

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is VideoFramePayload) return false
        return ptsUs == other.ptsUs &&
            flags == other.flags &&
            nalBytes.contentEquals(other.nalBytes)
    }

    override fun hashCode(): Int {
        var r = ptsUs.hashCode()
        r = 31 * r + flags
        r = 31 * r + nalBytes.contentHashCode()
        return r
    }

    companion object {
        const val HEADER_SIZE = 9
        const val FLAG_KEYFRAME: Byte = 0x01
        const val FLAG_CODEC_CONFIG: Byte = 0x02

        fun decode(payload: ByteArray): VideoFramePayload {
            if (payload.size < HEADER_SIZE) {
                throw ProtocolException("Truncated VIDEO_FRAME: ${payload.size} < $HEADER_SIZE")
            }
            val bb = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN)
            val ptsUs = bb.long
            val flags = bb.get()
            val nal = payload.copyOfRange(HEADER_SIZE, payload.size)
            return VideoFramePayload(ptsUs, flags, nal)
        }
    }
}

object IDroidCrypto {
    private val secureRandom = SecureRandom()

    fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return digest.toHexString()
    }

    fun deviceIdFromCertSha256Hex(hex: String): String =
        hex.lowercase().take(16)

    fun randomNonceHex(byteCount: Int = 32): String {
        val bytes = ByteArray(byteCount)
        secureRandom.nextBytes(bytes)
        return bytes.toHexString()
    }

    fun computeSasCode(
        fpA: String,
        fpB: String,
        nonceA: String,
        nonceB: String
    ): String {
        val sortedFps = listOf(fpA.lowercase(), fpB.lowercase()).sorted()
        val sortedNonces = listOf(nonceA.lowercase(), nonceB.lowercase()).sorted()
        val input = "iDroid-v1-pair|${sortedFps[0]}|${sortedFps[1]}|${sortedNonces[0]}|${sortedNonces[1]}"
        val digest = MessageDigest.getInstance("SHA-256").digest(input.toByteArray(Charsets.UTF_8))
        val value = ((digest[0].toLong() and 0xFF) shl 24) or
            ((digest[1].toLong() and 0xFF) shl 16) or
            ((digest[2].toLong() and 0xFF) shl 8) or
            (digest[3].toLong() and 0xFF)
        return "%06d".format(value % 1_000_000L)
    }

    fun hotspotCommandMessage(action: String, nonceHex: String): String =
        "idroid-hotspot|$action|${nonceHex.lowercase()}"

    fun hmacSha256Hex(keyHex: String, message: String): String {
        val mac = javax.crypto.Mac.getInstance("HmacSHA256")
        val keySpec = javax.crypto.spec.SecretKeySpec(hexToBytes(keyHex), "HmacSHA256")
        mac.init(keySpec)
        return mac.doFinal(message.toByteArray(Charsets.UTF_8)).toHexString()
    }

    fun verifyHmacConstantTime(keyHex: String, message: String, expectedHex: String): Boolean {
        val actual = hmacSha256Hex(keyHex, message).toByteArray(Charsets.UTF_8)
        val expected = expectedHex.lowercase().toByteArray(Charsets.UTF_8)
        return MessageDigest.isEqual(actual, expected)
    }

    /**
     * AES-256-GCM encrypt returning Base64([12B IV][ciphertext+16B tag]) matching Swift CryptoKit.
     */
    fun encryptAesGcmBase64(keyHex: String, plaintext: ByteArray): String {
        val keyBytes = hexToBytes(keyHex)
        require(keyBytes.size == 32) { "Expected 32-byte AES key" }
        val iv = ByteArray(12).also { secureRandom.nextBytes(it) }
        val cipher = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(
            javax.crypto.Cipher.ENCRYPT_MODE,
            javax.crypto.spec.SecretKeySpec(keyBytes, "AES"),
            javax.crypto.spec.GCMParameterSpec(128, iv)
        )
        val ciphertext = cipher.doFinal(plaintext)
        val combined = ByteArray(iv.size + ciphertext.size)
        System.arraycopy(iv, 0, combined, 0, iv.size)
        System.arraycopy(ciphertext, 0, combined, iv.size, ciphertext.size)
        return java.util.Base64.getEncoder().encodeToString(combined)
    }

    fun ByteArray.toHexString(): String = buildString(size * 2) {
        for (b in this@toHexString) {
            val v = b.toInt() and 0xFF
            append(HEX[v ushr 4])
            append(HEX[v and 0x0F])
        }
    }

    fun hexToBytes(hex: String): ByteArray {
        val clean = hex.lowercase()
        require(clean.length % 2 == 0) { "Odd-length hex string" }
        return ByteArray(clean.length / 2) { i ->
            clean.substring(i * 2, i * 2 + 2).toInt(16).toByte()
        }
    }

    private const val HEX = "0123456789abcdef"
}
