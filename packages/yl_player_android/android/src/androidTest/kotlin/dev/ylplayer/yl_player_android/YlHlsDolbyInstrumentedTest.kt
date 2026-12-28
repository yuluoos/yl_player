package dev.ylplayer.yl_player_android

import android.net.Uri
import androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist
import org.junit.Assert.assertEquals
import org.junit.Test

/** Exercise the pinned Media3 parser, including its replacement of supplemental codecs.
 * No decoder, network or display capability is inferred from a manifest. */
class YlHlsDolbyInstrumentedTest {
    private val hevc = "hvc1.2.4.L120.B0"

    private fun ladder(vararg codecs: String): List<String> {
        val text = buildString {
            appendLine("#EXTM3U")
            codecs.forEachIndexed { index, attributes ->
                appendLine("#EXT-X-STREAM-INF:BANDWIDTH=${800000 - index * 100000},RESOLUTION=640x360,VIDEO-RANGE=PQ,$attributes")
                appendLine("v$index.m3u8")
            }
        }
        val parser = YlOriginPlaylistParserFactory(null).createPlaylistParser()
        val playlist = parser.parse(Uri.parse("https://example.invalid/master.m3u8"),
            text.byteInputStream()) as HlsMultivariantPlaylist
        return playlist.variants.map { it.url.lastPathSegment!! }
    }

    private fun direct(codec: String) = "CODECS=\"$codec,mp4a.40.2\""
    private fun supplemental(codec: String) = direct(hevc) + ",SUPPLEMENTAL-CODECS=\"$codec\""

    @Test fun profileFiveKeepsOtherLevelsButNotProfileEightOrSeven() {
        assertEquals(listOf("v0.m3u8", "v2.m3u8"), ladder(
            direct("dvh1.05.06"), direct("dvh1.08.06"), direct("dvhe.05.04"),
            direct("dvhe.07.06"), direct(hevc)))
    }

    @Test fun supplementalProfileEightDoesNotAdmitPlainPqOrAnotherBaseLayer() {
        assertEquals(listOf("v0.m3u8", "v3.m3u8"), ladder(
            supplemental("dvh1.08.06/db1p"), direct(hevc), supplemental("dvh1.08.06/db4h"),
            supplemental("dvh1.08.04/db1p"), direct("dvh1.05.06")))
    }

    @Test fun plainPqExcludesDirectAndSupplementalDolby() {
        assertEquals(listOf("v0.m3u8", "v3.m3u8"), ladder(
            direct(hevc), direct("dvh1.05.06"), supplemental("dvh1.08.06/db1p"),
            direct("hvc1.2.4.L90.B0")))
    }
}
