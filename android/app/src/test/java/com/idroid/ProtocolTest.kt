package com.idroid

import com.idroid.core.protocol.FileChunkPayload
import com.idroid.core.protocol.FrameStreamDecoder
import com.idroid.core.protocol.FrameType
import com.idroid.core.protocol.IDroidConstants
import com.idroid.core.protocol.IDroidCrypto
import com.idroid.core.protocol.IDroidCrypto.toHexString
import com.idroid.core.protocol.RawFrame
import com.idroid.core.protocol.VideoFramePayload
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class ProtocolTest {
    private fun loadVectors(): JSONObject {
        val candidates = listOf(
            File("../protocol/test-vectors.json"),
            File("../../protocol/test-vectors.json"),
            File("protocol/test-vectors.json")
        )
        val file = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate protocol/test-vectors.json from ${File(".").absolutePath}")
        return JSONObject(file.readText(Charsets.UTF_8))
    }

    @Test
    fun constantsAndDeviceIdMatchVectors() {
        val v = loadVectors()
        assertEquals(v.getInt("version"), IDroidConstants.PROTOCOL_VERSION)
        assertEquals(v.getString("serviceType"), IDroidConstants.SERVICE_TYPE)
        assertEquals(v.getInt("defaultPort"), IDroidConstants.DEFAULT_PORT)

        val dev = v.getJSONObject("deviceIdFromCertSha256")
        assertEquals(
            dev.getString("expectedDeviceId"),
            IDroidCrypto.deviceIdFromCertSha256Hex(dev.getString("certSha256Hex"))
        )
    }

    @Test
    fun sasCodeMatchesVectorAndIsOrderIndependent() {
        val sas = loadVectors().getJSONObject("sasCode")
        val fpA = sas.getString("fpA")
        val fpB = sas.getString("fpB")
        val nA = sas.getString("nonceA")
        val nB = sas.getString("nonceB")
        val expected = sas.getString("expectedCode")

        assertEquals(expected, IDroidCrypto.computeSasCode(fpA, fpB, nA, nB))
        assertEquals(expected, IDroidCrypto.computeSasCode(fpB, fpA, nB, nA))
        assertEquals(expected, IDroidCrypto.computeSasCode(fpA.uppercase(), fpB, nB.uppercase(), nA))
    }

    @Test
    fun pingFrameMatchesVectorAndDecodesOneByteAtATime() {
        val ping = loadVectors().getJSONObject("frames").getJSONObject("ping")
        val payloadUtf8 = ping.getString("payloadUtf8")
        val encoded = RawFrame(FrameType.PING, payloadUtf8.toByteArray(Charsets.UTF_8)).encode()
        assertEquals(ping.getString("encodedHex"), encoded.toHexString())

        val decoder = FrameStreamDecoder()
        for (b in encoded) {
            decoder.append(byteArrayOf(b))
        }
        val frame = decoder.nextFrame()
        assertEquals(FrameType.PING, frame?.type)
        assertEquals(payloadUtf8, String(frame!!.payload, Charsets.UTF_8))
        assertNull(decoder.nextFrame())
    }

    @Test
    fun fileChunkMatchesVectorByteForByte() {
        val fc = loadVectors().getJSONObject("frames").getJSONObject("fileChunk")
        val chunk = FileChunkPayload(
            transferId = fc.getLong("transferId"),
            fileIndex = fc.getInt("fileIndex"),
            offsetBytes = fc.getLong("offsetBytes"),
            data = fc.getString("dataUtf8").toByteArray(Charsets.UTF_8)
        )
        val encoded = chunk.encodeFrame()
        assertEquals(fc.getString("encodedHex"), encoded.toHexString())

        val decoder = FrameStreamDecoder()
        decoder.append(encoded)
        val raw = decoder.nextFrame()!!
        assertEquals(FrameType.FILE_CHUNK, raw.type)
        assertEquals(chunk, FileChunkPayload.decode(raw.payload))
    }

    @Test
    fun videoFrameMatchesVectorByteForByte() {
        val vf = loadVectors().getJSONObject("frames").getJSONObject("videoFrame")
        val nal = IDroidCrypto.hexToBytes(vf.getString("nalHex"))
        val video = VideoFramePayload(
            ptsUs = vf.getLong("ptsUs"),
            flags = vf.getInt("flags").toByte(),
            nalBytes = nal
        )
        val encoded = video.encodeFrame()
        assertEquals(vf.getString("encodedHex"), encoded.toHexString())

        val decoder = FrameStreamDecoder()
        decoder.append(encoded)
        val raw = decoder.nextFrame()!!
        assertEquals(FrameType.VIDEO_FRAME, raw.type)
        val decoded = VideoFramePayload.decode(raw.payload)
        assertEquals(video, decoded)
        assertTrue(decoded.isKeyframe)
        assertTrue(decoded.isCodecConfig)
    }
}
