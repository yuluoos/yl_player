package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.common.ParserException
import androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist

// Quoted attributes (notably CODECS and NAME) can contain commas.
private val rangeAttribute = Regex(""""[^"]*"|(?:^|,)VIDEO-RANGE=([^,]*)""")

/**
 * Media3 1.11 uses VIDEO-RANGE for Dolby identification but does not retain
 * the general declaration in adaptive formats. Keep the primary rendition's
 * range before the tracker, speculative init reads and ABR see the master.
 * Format IDs are original STREAM-INF ordinals, even after URI deduplication.
 */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal fun HlsMultivariantPlaylist.compatibleVideoRanges(): HlsMultivariantPlaylist {
    if (variants.size < 2 || tags.none { "VIDEO-RANGE=" in it }) return this
    val ranges = tags.filter {
        it.startsWith("#EXT-X-STREAM-INF:") || it.startsWith("#EXT-X-I-FRAME-STREAM-INF:")
    }.map { tag ->
        rangeAttribute.findAll(tag.substringAfter(':')).firstNotNullOfOrNull { it.groups[1]?.value } ?: "SDR"
    }
    if (ranges.distinct().size < 2) return this
    val primary = variants.firstOrNull { it.format.roleFlags and C.ROLE_FLAG_TRICK_PLAY == 0 } ?: return this
    fun range(variant: HlsMultivariantPlaylist.Variant) =
        variant.format.id?.toIntOrNull()?.let(ranges::getOrNull)
            ?: throw ParserException.createForMalformedManifest("Missing HLS variant range association", null)
    val selected = range(primary)
    val compatible = variants.filter { range(it) == selected }
    if (compatible.size == variants.size) return this
    return HlsMultivariantPlaylist(baseUri, tags, compatible, videos, audios, subtitles, closedCaptions,
        muxedAudioFormat, muxedCaptionFormats, hasIndependentSegments, variableDefinitions,
        sessionKeyDrmInitData, contentSteeringInfo)
}
