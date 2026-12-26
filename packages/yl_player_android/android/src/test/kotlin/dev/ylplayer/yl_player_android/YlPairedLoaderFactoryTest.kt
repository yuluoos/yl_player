package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.exoplayer.LoadingInfo
import androidx.media3.exoplayer.source.SequenceableLoader
import kotlin.test.*

class YlPairedLoaderFactoryTest {
    private class Track(var queued: Long, var busy: Boolean) : SequenceableLoader {
        var offered = 0
        override fun getBufferedPositionUs() = queued
        override fun getNextLoadPositionUs() = if (queued == C.TIME_END_OF_SOURCE) queued else 2_000_000L
        override fun isLoading() = busy
        override fun reevaluateBuffer(positionUs: Long) = Unit
        override fun continueLoading(loadingInfo: LoadingInfo): Boolean {
            offered++
            return false
        }
    }

    private val audio = Track(2_000_000, false)
    private val video = Track(1_000_000, true)
    private var limited = true
    private val factory = YlPairedLoaderFactory { limited }
    private val now = LoadingInfo.Builder().setPlaybackPositionUs(0).setPlaybackSpeed(1f).build()

    @Test fun `HLS metadata leaves the primary video eligible and completion releases audio`() {
        val pair = factory.create(listOf(video, audio), listOf(listOf(C.TRACK_TYPE_VIDEO, C.TRACK_TYPE_METADATA),
            listOf(C.TRACK_TYPE_AUDIO)))
        assertFalse(pair.continueLoading(now))
        assertEquals(0, audio.offered)
        assertEquals(1, video.offered)
        assertEquals(1_000_000L, pair.bufferedPositionUs)
        assertTrue(pair.isLoading)
        video.busy = false
        pair.continueLoading(now)
        assertEquals(1, audio.offered)
        video.queued = C.TIME_END_OF_SOURCE
        pair.continueLoading(now)
        assertEquals(2, audio.offered)
        assertEquals(2_000_000L, pair.bufferedPositionUs)
    }

    @Test fun `DASH keeps aligned and urgent audio parallel and skips unrestricted or faster playback`() {
        val pair = factory.create(listOf(audio, video), listOf(listOf(C.TRACK_TYPE_AUDIO), listOf(C.TRACK_TYPE_VIDEO)))
        pair.continueLoading(now)
        assertEquals(0, audio.offered)
        pair.continueLoading(now.buildUpon().setPlaybackPositionUs(1_500_000).build())
        assertEquals(1, audio.offered)
        pair.continueLoading(now.buildUpon().setPlaybackSpeed(1.25f).build())
        assertEquals(2, audio.offered)
        limited = false
        pair.continueLoading(now)
        assertEquals(3, audio.offered)
        limited = true
        video.queued = 1_700_000
        pair.continueLoading(now)
        assertEquals(4, audio.offered)
    }

    @Test fun `a short final DASH audio tail loads alongside video without affecting the next Period`() {
        val types = listOf(listOf(C.TRACK_TYPE_AUDIO), listOf(C.TRACK_TYPE_VIDEO))
        fun offer(endUs: Long) {
            factory.forPeriod(endUs).create(listOf(audio, video), types).continueLoading(now)
        }
        offer(2_100_000)
        assertEquals(1, audio.offered)
        offer(2_100_001)
        assertEquals(1, audio.offered)
        offer(C.TIME_UNSET)
        assertEquals(1, audio.offered)
    }

    @Test fun `muxed track groups and unknown video buffers keep the standard loader`() {
        val types = listOf(listOf(C.TRACK_TYPE_VIDEO, C.TRACK_TYPE_AUDIO), listOf(C.TRACK_TYPE_AUDIO))
        factory.create(listOf(video, audio), types).continueLoading(now)
        assertEquals(1, audio.offered)
        video.queued = C.TIME_UNSET
        factory.create(listOf(video, audio), listOf(listOf(C.TRACK_TYPE_VIDEO), types.last())).continueLoading(now)
        assertEquals(2, audio.offered)
    }
}
