@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package dev.ylplayer.yl_player_android

import android.net.Uri
import androidx.media3.common.*
import androidx.media3.exoplayer.RendererCapabilities
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import androidx.media3.exoplayer.source.TrackGroupArray
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import androidx.media3.exoplayer.upstream.DefaultBandwidthMeter
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

/** Real MPD parsing and track selection, with declared test capabilities so that
 * the device's lack of a Dolby decoder cannot hide a cross-Period selection bug. */
class YlDashDolbyInstrumentedTest {
    private val renderer = object : RendererCapabilities {
        override fun getName() = "Test video"
        override fun getTrackType() = C.TRACK_TYPE_VIDEO
        override fun supportsFormat(format: Format) = RendererCapabilities.create(C.FORMAT_HANDLED)
        override fun supportsMixedMimeTypeAdaptation() = RendererCapabilities.ADAPTIVE_NOT_SUPPORTED
    }

    // Media3 initializes its spatializer on the selector thread and needs a Looper.
    @Test fun unlabelledHevcCannotDisplaceDolbyAcrossParsedPeriods() = runBlocking(Dispatchers.Main) {
        fun video(id: Int, codec: String, bitrate: Int) = """
            <AdaptationSet id="$id" contentType="video" mimeType="video/mp4" codecs="$codec">
              <Representation id="v$id" width="1280" height="720" bandwidth="$bitrate">
                <SegmentTemplate duration="2" initialization="init$id.mp4" media="v$id-${'$'}Number${'$'}.m4s"/>
              </Representation>
            </AdaptationSet>
        """
        val mpd = """
            <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT8S" minBufferTime="PT1S">
              <Period id="p0" start="PT0S" duration="PT4S">${video(1, "dvhe.08.06", 900000)}</Period>
              <Period id="p1" start="PT4S" duration="PT4S">
                ${video(2, "dvhe.05.06", 2400000)}
                ${video(3, "hvc1.2.4.L93.B0", 3200000)}
                ${video(4, "dvh1.08.04", 350000)}
              </Period>
            </MPD>
        """
        val manifest = YlDashManifestParser(null).parse(Uri.parse("https://example.invalid/video.mpd"), mpd.byteInputStream())
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val selector = YlFixedVideoTrackSelector(context, DefaultTrackSelector.Parameters.Builder(context).build())
        val family = YlDashVideoFamilyPolicy()
        selector.dashVideoFamily = family
        selector.init({}, DefaultBandwidthMeter.Builder(context).setResetOnNetworkTypeChange(false).build())
        fun select(period: Int): Format {
            val groups = manifest.getPeriod(period).adaptationSets.map { set ->
                val format = set.representations.single().format
                // Media3 infers PQ for dvhe/dvh1, but the plain HEVC track has no transfer.
                if (format.id == "v3") {
                    assertEquals(MimeTypes.VIDEO_H265, format.sampleMimeType)
                    assertEquals(Format.NO_VALUE, format.colorInfo?.colorTransfer ?: Format.NO_VALUE)
                } else {
                    assertEquals(MimeTypes.VIDEO_DOLBY_VISION, format.sampleMimeType)
                    assertEquals(C.COLOR_TRANSFER_ST2084, format.colorInfo?.colorTransfer)
                }
                TrackGroup(set.id.toString(), format)
            }
            return selector.selectTracks(arrayOf(renderer), TrackGroupArray(*groups.toTypedArray()),
                MediaPeriodId("p$period"), Timeline.EMPTY).selections.single()!!.selectedFormat
        }
        try {
            val first = select(0)
            assertEquals(MimeTypes.VIDEO_DOLBY_VISION, first.sampleMimeType)
            assertEquals("v1", first.id)
            val next = select(1)
            assertEquals("v4", next.id)
            assertEquals(MimeTypes.VIDEO_DOLBY_VISION, next.sampleMimeType)
        } finally {
            selector.release()
        }
    }
}
