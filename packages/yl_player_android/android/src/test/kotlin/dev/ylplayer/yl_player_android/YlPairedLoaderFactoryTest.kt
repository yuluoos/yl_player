package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.exoplayer.LoadingInfo
import androidx.media3.exoplayer.hls.playlist.HlsMediaPlaylist
import androidx.media3.exoplayer.source.SequenceableLoader
import kotlin.test.*

class YlPairedLoaderFactoryTest {
    private class Track(var queued: Long, var busy: Boolean) : SequenceableLoader {
        var offered = 0
        var next = 2_000_000L
        var start = false
        override fun getBufferedPositionUs() = queued
        override fun getNextLoadPositionUs() = if (queued == C.TIME_END_OF_SOURCE) queued else next
        override fun isLoading() = busy
        override fun reevaluateBuffer(positionUs: Long) = Unit
        override fun continueLoading(loadingInfo: LoadingInfo): Boolean {
            offered++
            return start.also { start = false }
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

    @Test fun `DASH overlap offers only one aligned pair while the audio queue is safely ahead`() {
        val offers = mutableListOf<Pair<Long, Long>>()
        val pair = factory.forPeriod(4_000_000L, pair = { v, a -> offers.add(v to a) })
            .create(listOf(audio, video), listOf(listOf(C.TRACK_TYPE_AUDIO), listOf(C.TRACK_TYPE_VIDEO)))
        audio.next = 1_984_000L
        limited = false
        pair.continueLoading(now)
        limited = true
        pair.continueLoading(now.buildUpon().setPlaybackSpeed(1.5f).build())
        pair.continueLoading(now.buildUpon().setPlaybackPositionUs(1_100_000L).build())
        video.busy = false
        pair.continueLoading(now)
        video.busy = true
        audio.busy = true
        pair.continueLoading(now)
        audio.busy = false
        audio.next = 1_500_000L
        pair.continueLoading(now)
        assertTrue(offers.isEmpty())
        audio.next = 1_984_000L
        repeat(3) { pair.continueLoading(now) }
        assertEquals(listOf(2_000_000L to 1_984_000L), offers)
        video.next = 4_000_000L
        audio.next = 3_989_000L
        pair.continueLoading(now)
        assertEquals(1, offers.size)
    }

    @Test fun `DASH automatic pairing follows audio rounded just past the busy video`() {
        var adaptive = false
        val offers = mutableListOf<Pair<Long, Long>>()
        val pair = YlPairedLoaderFactory(automaticLow = { adaptive }) { false }
            .forPeriod(4_000_000L, pair = { v, a -> offers.add(v to a) })
            .create(listOf(video, audio), listOf(listOf(C.TRACK_TYPE_VIDEO), listOf(C.TRACK_TYPE_AUDIO)))
        audio.next = 2_005_333L
        pair.continueLoading(now)
        assertTrue(offers.isEmpty())
        adaptive = true
        repeat(2) { assertFalse(pair.continueLoading(now)) }
        assertEquals(listOf(2_000_000L to 2_005_333L), offers)
        assertEquals(0, audio.offered)
    }

    @Test fun `boundary offers only a short HLS tail before a declared discontinuity with a map`() {
        val init = HlsMediaPlaylist.Segment("init", 0L, -1L, null, null)
        fun segment(start: Long, sequence: Int, map: HlsMediaPlaylist.Segment?) =
            HlsMediaPlaylist.Segment("chunk", map, "", 1_000_000L, sequence, start,
                null, null, null, 0L, -1L, false, emptyList())
        fun manifest(sequence: Int, hasMap: Boolean = true, ended: Boolean = true) = HlsMediaPlaylist(
            1, "https://example.org/v", emptyList(), C.TIME_UNSET, false, 0L, false, 0, 0L, 7,
            1_000_000L, C.TIME_UNSET, false, ended, false, null,
            listOf(segment(0, 0, init), segment(2_000_000L, sequence, if (hasMap) init else null)),
            emptyList(), org.mockito.Mockito.mock(HlsMediaPlaylist.ServerControl::class.java),
            emptyMap(), emptyList(), init)
        val pair = factory.create(listOf(audio, video), listOf(listOf(C.TRACK_TYPE_AUDIO), listOf(C.TRACK_TYPE_VIDEO)))
        audio.next = 1_989_333L
        for (playlist in listOf(manifest(0), manifest(1, false), manifest(1, ended = false))) {
            factory.setHlsBoundaries(playlist)
            pair.continueLoading(now)
            assertEquals(0, audio.offered)
        }
        factory.setHlsBoundaries(manifest(1))
        pair.continueLoading(now)
        assertEquals(1, audio.offered)
        audio.next = 1_899_999L
        pair.continueLoading(now)
        assertEquals(1, audio.offered)
    }

    @Test fun `boundary prepares the adjacent Period only once when the final audio load really starts`() {
        var starts = 0
        val pair = factory.forPeriod(2_000_000) { starts++ }.create(listOf(audio, video),
            listOf(listOf(C.TRACK_TYPE_AUDIO), listOf(C.TRACK_TYPE_VIDEO)))
        audio.next = 1_975_000L
        pair.continueLoading(now)
        assertEquals(0, starts)
        audio.start = true
        limited = false
        pair.continueLoading(now)
        assertEquals(0, starts)
        limited = true
        audio.start = true
        pair.continueLoading(now)
        assertEquals(1, starts)
        audio.start = true
        pair.continueLoading(now)
        assertEquals(1, starts)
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
