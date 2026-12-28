package dev.ylplayer.yl_player_android

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.exoplayer.hls.playlist.HlsMediaPlaylist
import androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist
import androidx.media3.exoplayer.hls.playlist.HlsPlaylistTracker
import androidx.media3.exoplayer.source.chunk.MediaChunk
import org.mockito.Mockito.*
import kotlin.test.*

class YlHlsSwitchTrackerTest {
    private val delegate = mock(HlsPlaylistTracker::class.java)
    private val tracker = YlHlsSwitchTracker(delegate)
    private fun variant(width: Int) = HlsMultivariantPlaylist.Variant(mock(Uri::class.java),
        Format.Builder().setWidth(width).setHeight(width * 9 / 16).setPeakBitrate(width * 1000).build(),
        null, "audio", null, null, null, null)
    private val low = variant(320)
    private val high = variant(640)
    private val source = mock(DataSource::class.java)
    private val spec = mock(DataSpec::class.java)

    private fun tail(variant: HlsMultivariantPlaylist.Variant, end: Int, complete: Boolean = true) =
        object : MediaChunk(source, spec, variant.format, C.SELECTION_REASON_ADAPTIVE, null,
            (end - 1) * 1_000_000L, end * 1_000_000L, end.toLong() - 1, null) {
            override fun isLoadCompleted() = complete
            override fun load() = Unit
            override fun cancelLoad() = Unit
        }

    private fun vod(boundary: Int = 4, sequence: Int = 1, newMap: Boolean = true, key: String? = null,
        ended: Boolean = true, startUs: Long = 0L): HlsMediaPlaylist {
        val segments = (0..7).map { i ->
            val disc = if (i >= boundary) sequence else 0
            val map = HlsMediaPlaylist.Segment(if (newMap) "init-$disc" else "init", 0L, -1L, null, null)
            HlsMediaPlaylist.Segment("chunk-$i", map, "", 1_000_000L, disc, i * 1_000_000L,
                null, key, null, 0L, -1L, false, emptyList())
        }
        return HlsMediaPlaylist(HlsMediaPlaylist.PLAYLIST_TYPE_VOD, "https://example.org/", emptyList(),
            C.TIME_UNSET, false, startUs, false, 0, 0L, 7, 1_000_000L, C.TIME_UNSET,
            false, ended, false, null, segments, emptyList(),
            mock(HlsMediaPlaylist.ServerControl::class.java), emptyMap(), emptyList(), null)
    }

    private fun install(target: HlsMediaPlaylist?) {
        val master = HlsMultivariantPlaylist("https://example.org/", emptyList(), listOf(high, low),
            emptyList(), emptyList(), emptyList(), emptyList(), null, null, false, emptyMap(), emptyList(), null)
        val current = vod()
        `when`(delegate.multivariantPlaylist).thenReturn(master)
        `when`(delegate.getPlaylistSnapshot(eq(low.url), anyBoolean())).thenReturn(current)
        `when`(delegate.getPlaylistSnapshot(eq(high.url), anyBoolean())).thenReturn(target)
    }

    @Test fun hlsRestartIsRestrictedToOneMatchingPlaybackLookup() {
        val target = vod()
        install(target)
        assertFalse(tracker.deferUpgrade(tail(low, 4)))
        assertSame(target, tracker.getPlaylistSnapshot(high.url, false))
        val selected = assertNotNull(tracker.getPlaylistSnapshot(high.url, true))
        assertTrue(selected.hasIndependentSegments)
        assertEquals(target.segments, selected.segments)
        assertSame(target, tracker.getPlaylistSnapshot(high.url, true))
        assertFalse(target.hasIndependentSegments)
    }

    @Test fun hlsRestartRequiresMatchingClearTimelinesAndCompleteTail() {
        for (target in listOf(null, vod(boundary = 5), vod(sequence = 2), vod(newMap = false),
                vod(key = "key"), vod(ended = false), vod(startUs = 1))) {
            install(target)
            assertFalse(tracker.deferUpgrade(tail(low, 3)))
            assertFalse(tracker.deferUpgrade(tail(low, 4)))
            assertSame(target, tracker.getPlaylistSnapshot(high.url, true))
        }
        val target = vod()
        install(target)
        assertFalse(tracker.deferUpgrade(tail(low, 4, complete = false)))
        assertSame(target, tracker.getPlaylistSnapshot(high.url, true))
    }

    @Test fun hlsRecoveryExtraLookaheadStillRequiresAnAlignedUpgrade() {
        val target = vod()
        install(target)
        assertTrue(tracker.deferUpgrade(tail(low, 1), pacing = true))
        assertSame(target, tracker.getPlaylistSnapshot(high.url, true))
        assertFalse(tracker.deferUpgrade(tail(high, 1), pacing = true))
        assertFalse(tracker.deferUpgrade(tail(low, 4), pacing = true))
        assertTrue(assertNotNull(tracker.getPlaylistSnapshot(high.url, true)).hasIndependentSegments)
        install(vod(boundary = 5))
        assertFalse(tracker.deferUpgrade(tail(low, 1), pacing = true))
    }

    @Test fun hlsRestartDefersOnlyNearbyUpgradesAndCanBeCancelled() {
        val target = vod()
        install(target)
        assertFalse(tracker.deferUpgrade(tail(low, 1)))
        assertTrue(tracker.deferUpgrade(tail(low, 2)))
        assertTrue(tracker.deferUpgrade(tail(low, 3)))
        assertFalse(tracker.deferUpgrade(tail(high, 3)))
        assertFalse(tracker.deferUpgrade(tail(low, 4)))
        tracker.clear()
        assertSame(target, tracker.getPlaylistSnapshot(high.url, true))
    }
}
