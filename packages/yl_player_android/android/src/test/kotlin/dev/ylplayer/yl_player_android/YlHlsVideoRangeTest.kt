package dev.ylplayer.yl_player_android

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.ParserException
import androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist
import org.mockito.Mockito.mock
import kotlin.test.*

class YlHlsVideoRangeTest {
    private fun variant(id: Int, flags: Int = 0) = HlsMultivariantPlaylist.Variant(
        mock(Uri::class.java), Format.Builder().setId(id).setRoleFlags(flags).build(),
        null, "audio", null, null, null, null)

    private fun master(tags: List<String>, vararg variants: HlsMultivariantPlaylist.Variant) =
        HlsMultivariantPlaylist("https://example.org/", tags, variants.toList(), emptyList(),
            listOf(HlsMultivariantPlaylist.Rendition(mock(Uri::class.java), Format.Builder().build(),
                "audio", "aac", null)), emptyList(), emptyList(), null, null, true,
            mapOf("name" to "value"), emptyList(), null)

    private fun stream(attributes: String) = "#EXT-X-STREAM-INF:BANDWIDTH=640000,$attributes"

    @Test fun retainsBothSdrTiersAndAudioWhenLowerTierSignalsPq() {
        val high = variant(0)
        val low = variant(1)
        val pq = variant(2)
        val original = master(listOf(stream("VIDEO-RANGE=SDR"),
            stream("CODECS=\"avc1.42c01e,mp4a.40.2\""), stream("VIDEO-RANGE=PQ")), high, low, pq)
        val filtered = original.compatibleVideoRanges()
        assertEquals(listOf(high, low), filtered.variants)
        assertFalse(pq.url in filtered.mediaPlaylistUrls)
        assertEquals(original.audios, filtered.audios)
        assertEquals(original.variableDefinitions, filtered.variableDefinitions)
        assertTrue(filtered.hasIndependentSegments)
        assertEquals(3, original.variants.size)
    }

    @Test fun trickPlayAndDeduplicatedUriDoNotChangePrimaryOrShiftOrdinals() {
        val high = variant(1)
        val low = variant(4)
        val original = master(listOf("#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=100,VIDEO-RANGE=SDR",
            stream("VIDEO-RANGE=HLG"), stream("VIDEO-RANGE=HLG"), stream("VIDEO-RANGE=PQ"),
            stream("VIDEO-RANGE=HLG")), variant(0, C.ROLE_FLAG_TRICK_PLAY), high, variant(3), low)
        assertEquals(listOf(high, low), original.compatibleVideoRanges().variants)
    }

    @Test fun ordinaryManifestsAndQuotedAttributeTextDoNotChangeTheLadder() {
        val tags = listOf(stream("AUDIO=\"group,VIDEO-RANGE=PQ\""), stream("VIDEO-RANGE=SDR"))
        val original = master(tags, variant(0), variant(1))
        assertSame(original, original.compatibleVideoRanges())
        val plain = master(emptyList(), variant(0), variant(1))
        assertSame(plain, plain.compatibleVideoRanges())
    }

    @Test fun mismatchedMixedRangeMetadataDoesNotGuessFromResolution() {
        val invalid = master(listOf(stream("VIDEO-RANGE=PQ"), stream("VIDEO-RANGE=SDR")),
            variant(0), variant(2))
        assertFailsWith<ParserException> { invalid.compatibleVideoRanges() }
    }
}
