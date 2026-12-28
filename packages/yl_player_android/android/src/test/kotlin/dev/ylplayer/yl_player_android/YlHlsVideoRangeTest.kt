package dev.ylplayer.yl_player_android

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.ParserException
import androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist
import org.mockito.Mockito.mock
import kotlin.test.*

class YlHlsVideoRangeTest {
    private fun variant(id: Int, flags: Int = 0, codecs: String? = null) = HlsMultivariantPlaylist.Variant(
        mock(Uri::class.java), Format.Builder().setId(id).setRoleFlags(flags).setCodecs(codecs).build(),
        null, "audio", null, null, null, null)

    private fun master(tags: List<String>, vararg variants: HlsMultivariantPlaylist.Variant) =
        HlsMultivariantPlaylist("https://example.org/", tags, variants.toList(), emptyList(),
            listOf(HlsMultivariantPlaylist.Rendition(mock(Uri::class.java), Format.Builder().build(),
                "audio", "aac", null)), emptyList(), emptyList(), null, null, true,
            mapOf("name" to "value", "codec" to "dvh1.08.06"), emptyList(), null)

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

    @Test fun dolbyVariableAndCodecFamilyAreResolvedWithoutExplicitRange() {
        val hevc = variant(0, codecs = "dvh1.08.06,mp4a.40.2")
        val alias = variant(2, codecs = "dvhe.08.04")
        val original = master(listOf(
            stream("CODECS=\"{\$codec},mp4a.40.2\""),
            stream("CODECS=\"dva1.08.06\""),
            stream("CODECS=\"dvhe.08.04\""),
            stream("CODECS=\"dav1.10.06\"")),
            hevc, variant(1, codecs = "dva1.08.06"), alias, variant(3, codecs = "dav1.10.06"))
        assertEquals(listOf(hevc, alias), original.compatibleVideoRanges().variants)
    }

    @Test fun dolbyBrandsAndSignallingRemainSeparateWithinOneProfile() {
        val tags = listOf(
            stream("CODECS=\"hvc1.2.4.L90.B0\",SUPPLEMENTAL-CODECS=\"dvh1.08.06/db4h\",VIDEO-RANGE=HLG"),
            stream("CODECS=\"hvc1.2.4.L90.B0\",SUPPLEMENTAL-CODECS=\"dvh1.08.06/db4g\",VIDEO-RANGE=HLG"),
            stream("CODECS=\"dvh1.08.06\",VIDEO-RANGE=HLG"))
        val variants = tags.indices.map { variant(it, codecs = "dvh1.08.06") }
        assertEquals(listOf(variants.first()), master(tags, *variants.toTypedArray()).compatibleVideoRanges().variants)
    }

    @Test fun dolbyUnsupportedSupplementNeverFallsBackToBaseCodec() {
        val unsupported = stream("CODECS=\"hvc1.2.4.L90.B0\",SUPPLEMENTAL-CODECS=\"dvh1.08.06/db1p\",VIDEO-RANGE=PQ")
        val base = variant(0, codecs = "hvc1.2.4.L90.B0")
        val error = assertFailsWith<YlBoundaryException> {
            master(listOf(unsupported), base).compatibleVideoRanges()
        }
        assertEquals(YlFailureKind.DOLBY_VISION_UNSUPPORTED, error.kind)
    }

    @Test fun dolbyMalformedAndAmbiguousAlternatesAreExcludedWithoutLosingClearVideo() {
        val primary = variant(0, codecs = "hvc1.2.4.L90.B0")
        val original = master(listOf(
            stream("VIDEO-RANGE=PQ,CODECS=\"hvc1.2.4.L90.B0\""),
            stream("VIDEO-RANGE=PQ,CODECS=\"dvhe.05\""),
            stream("VIDEO-RANGE=PQ,CODECS=\"dvhe.05.06,dvhe.08.06\"")),
            primary, variant(1, codecs = "dvhe.05"), variant(2, codecs = "dvhe.05.06,dvhe.08.06"))
        assertEquals(listOf(primary), original.compatibleVideoRanges().variants)
    }
}
