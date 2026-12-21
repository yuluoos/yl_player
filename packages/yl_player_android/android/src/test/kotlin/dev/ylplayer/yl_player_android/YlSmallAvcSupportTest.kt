package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class YlSmallAvcSupportTest {
    // Annex B parameter sets from long_60fps_h264_aac.mkv, as parsed by Media3.
    private fun bytes(hex: String) = hex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    private val sps = bytes("000000016764000cacd9428df93011000003000100000300780f142996")
    private val pps = bytes("0000000168ef8472c0")
    private val original = Format.Builder().setContainerMimeType(MimeTypes.VIDEO_MATROSKA)
        .setSampleMimeType(MimeTypes.VIDEO_H264).setCodecs("avc1.64000C")
        .setWidth(160).setHeight(90).setInitializationData(listOf(sps, pps)).build()

    private fun accepts(format: Format) = isSmallHonorAvc(28, "STF-AL00", format)

    @Test fun limitsWorkaroundToMeasuredDeviceAndFormat() {
        assertTrue(accepts(original))
        assertTrue(accepts(original.buildUpon().setFrameRate(60f).build()))
        assertFalse(isSmallHonorAvc(29, "STF-AL00", original))
        assertFalse(isSmallHonorAvc(28, "other", original))
        for (format in listOf(
            original.buildUpon().setHeight(96),
            original.buildUpon().setWidth(128),
            original.buildUpon().setFrameRate(61f),
            original.buildUpon().setRotationDegrees(90),
            original.buildUpon().setContainerMimeType(MimeTypes.VIDEO_MP4),
            original.buildUpon().setSampleMimeType(MimeTypes.VIDEO_H265),
            original.buildUpon().setCryptoType(C.CRYPTO_TYPE_FRAMEWORK),
            original.buildUpon().setCodecs("avc1.6E000C"),
        )) assertFalse(accepts(format.build()))
    }

    @Test fun malformedOrMismatchedParameterSetsDoNotOverrideDecoderLimits() {
        val other = sps.copyOf().also { it[7] = 31 }
        for (data in listOf(emptyList(), listOf(sps), listOf(pps, sps),
            listOf(sps.copyOf(6), pps), listOf(other, pps), listOf(sps, sps, pps))) {
            assertFalse(accepts(original.buildUpon().setInitializationData(data).build()))
        }
    }
}
