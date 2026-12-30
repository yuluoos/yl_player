@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package dev.ylplayer.yl_player_android

import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import androidx.media3.common.Format
import androidx.media3.common.MediaLibraryInfo
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.Clock
import androidx.media3.effect.FrameCache
import androidx.media3.exoplayer.Renderer
import androidx.media3.exoplayer.RendererConfiguration
import androidx.media3.exoplayer.analytics.PlayerId
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import androidx.media3.exoplayer.source.EmptySampleStream
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.video.MediaCodecVideoRenderer
import androidx.test.platform.app.InstrumentationRegistry
import dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test

class YlAndroidApiBoundaryInstrumentedTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val context = instrumentation.targetContext

    @Test fun missingConverterMetadataNeverDefaultsToBt709() {
        val expected = mapOf(
            MediaFormat.KEY_COLOR_STANDARD to MediaFormat.COLOR_STANDARD_BT709,
            MediaFormat.KEY_COLOR_RANGE to MediaFormat.COLOR_RANGE_LIMITED,
            MediaFormat.KEY_COLOR_TRANSFER to MediaFormat.COLOR_TRANSFER_SDR_VIDEO,
        )
        fun matches(entries: Map<String, Int>) = MediaFormat().apply {
            for ((key, value) in entries) setInteger(key, value)
        }.isLimitedBt709Sdr()
        assertTrue(matches(expected))
        for (key in expected.keys) {
            assertFalse(matches(expected - key))
            assertFalse(matches(expected + (key to -1)))
        }
    }

    @Test fun legacySystemRejectsUnavailableDrmBeforeCreatingDriver() {
        assumeTrue(Build.VERSION.SDK_INT < 28)
        val driver = YlWidevineDriver(Build.VERSION.SDK_INT, false, null) {
            error("Legacy device tried to create MediaDrm")
        }
        try {
            driver.open {}
            fail("Expected rejection")
        } catch (failure: YlBoundaryException) {
            assertEquals(YlFailureKind.DRM_PROTECTION_INSUFFICIENT, failure.kind)
        }
        assertEquals(YlWidevineProvisioning.Result.UNSUPPORTED, YlWidevineProvisioning.provisionIfRequired())
    }

    @Test fun codecInventoryAndNativeProbeAgreeOnSystemEvidence() {
        val codecs = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter {
            !it.isEncoder && it.supportedTypes.any { mime -> mime.startsWith("video/") }
        }
        assertTrue(codecs.isNotEmpty())
        for (info in codecs) {
            val inventory = YlDecoderEvidenceProvider.collect { arrayOf(info) }
            val native = YlHardwareCodecProbe.evidence(info)
            val expected = when {
                Build.VERSION.SDK_INT < 29 -> AndroidDecoderMode.UNKNOWN
                info.isHardwareAccelerated && !info.isSoftwareOnly -> AndroidDecoderMode.HARDWARE
                info.isSoftwareOnly && !info.isHardwareAccelerated -> AndroidDecoderMode.SOFTWARE
                else -> AndroidDecoderMode.UNKNOWN
            }
            assertEquals(expected, inventory.mode(info.name))
            assertEquals(expected, native.mode(info.name))
        }
    }

    @Test fun noisyReceiverRoundTripWithoutRequestingFocus() {
        val driver = YlAndroidAudioFocusDriver(context)
        driver.registerNoisy {}
        driver.unregisterNoisy()
    }

    @Test fun dashGraphLifecycleWithPinnedMedia3() {
        assertEquals("1.11.0", MediaLibraryInfo.VERSION)
        instrumentation.runOnMainSync {
            val renderer = YlDashTransitionRenderer(
                context, MediaCodecVideoRenderer.Builder(context),
                YlVideoOutputObserver({ it() }, { _, _ -> }), YlDashDecoderSizing(),
                { null }, { false }, { false }, YlDashCodecHandoff(MediaCodecAdapter.Factory.DEFAULT),
            )
            renderer.init(0, PlayerId.UNSET, Clock.DEFAULT)
            try {
                // Trigger the renderer's graph factory through Media3 without a codec or sample.
                renderer.handleMessage(Renderer.MSG_SET_VIDEO_EFFECTS, listOf(FrameCache(1)))
                val video = Format.Builder().setSampleMimeType(MimeTypes.VIDEO_H264)
                    .setWidth(320).setHeight(180).build()
                renderer.enable(RendererConfiguration.DEFAULT, arrayOf(video), EmptySampleStream(),
                    0L, false, false, 0L, 0L, MediaSource.MediaPeriodId("test"))
                assertEquals(Renderer.STATE_ENABLED, renderer.state)
            } finally {
                if (renderer.state == Renderer.STATE_ENABLED) renderer.disable()
                renderer.reset()
                renderer.release()
            }
        }
    }
}
