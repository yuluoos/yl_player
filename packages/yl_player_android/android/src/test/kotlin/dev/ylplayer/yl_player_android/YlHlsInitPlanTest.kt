package dev.ylplayer.yl_player_android

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.exoplayer.hls.playlist.HlsMediaPlaylist
import androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist
import kotlin.test.Test
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.mockito.Mockito.*

class YlHlsInitPlanTest {
    @Test fun `prepare only a matching pair of clear whole VOD maps at the same boundary`() {
        val calls = mock(YlInitCalls::class.java)
        val plan = YlHlsInitPlan(calls)
        val root = "https://example.org/media/".toHttpUrl()
        fun uri(name: String) = mock(Uri::class.java).also { `when`(it.toString()).thenReturn("$root$name") }
        fun variant(name: String, rate: Int) = HlsMultivariantPlaylist.Variant(uri(name),
            Format.Builder().setPeakBitrate(rate).build(), null, "a", null, null, null, null)
        val audio = HlsMultivariantPlaylist.Rendition(uri("audio"), Format.Builder().build(), "a", "aac", null)
        val master = HlsMultivariantPlaylist(root.toString(), emptyList(),
            listOf(variant("high", 500_000), variant("low", 300_000)), emptyList(), listOf(audio),
            emptyList(), emptyList(), null, null, false, emptyMap(), emptyList(), null)
        fun media(name: String, length: Long = -1L, key: String? = null) {
            val url = checkNotNull(root.resolve(name))
            fun part(sequence: Int) = HlsMediaPlaylist.Segment("chunk",
                HlsMediaPlaylist.Segment("$name-$sequence", 0L, length, null, null),
                "", 1_000_000L, sequence, sequence * 1_000_000L, null, key, null, 0L, -1L, false, emptyList())
            plan.observe(url, HlsMediaPlaylist(HlsMediaPlaylist.PLAYLIST_TYPE_VOD, url.toString(), emptyList(),
                C.TIME_UNSET, false, 0L, false, 0, 0L, 7, 1_000_000L, C.TIME_UNSET,
                false, true, false, null, listOf(part(0), part(1)), emptyList(),
                mock(HlsMediaPlaylist.ServerControl::class.java), emptyMap(), emptyList(), null))
        }
        plan.observe(root, master)
        media("high")
        media("audio")
        plan.prepare(1_000_000)
        media("low", length = 512)
        plan.prepare(1_000_000)
        media("low", key = "key")
        plan.prepare(1_000_000)
        media("low")
        plan.prepare(2_000_000)
        verifyNoInteractions(calls)
        plan.prepare(1_000_000)
        verify(calls).prepare(listOf(checkNotNull(root.resolve("audio-1")), checkNotNull(root.resolve("low-1"))))
    }
}
