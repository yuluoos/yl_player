package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.ParserException
import androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist

// Consume *all* attributes so commas inside a quoted group name or codec
// list cannot introduce a spurious VIDEO-RANGE or SUPPLEMENTAL-CODECS.
private val attribute = Regex("""(?:^|,)([A-Z0-9-]+)=("[^"]*"|[^,]*)""")
private val variable = Regex("""\{\$([A-Za-z0-9_-]+)\}""")
private val dolbyCodec = Regex("""(dvhe|dvh1|dvav|dva1|dav1)\.(\d{2})\.\d{2}(/[^,\s]+)?""")
private val dolbyPrefixes = setOf("dvhe", "dvh1", "dvav", "dva1", "dav1")

// The level limits decoder requirements, not the colour path. Keep compatibility
// brands (e.g. db1p) and the distinction between direct and supplemental signalling.
private data class DolbyPath(val codec: String, val profile: String, val brands: String, val supplemental: Boolean)
private data class VideoPath(val range: String, val dolby: DolbyPath?)

private fun videoPath(tag: String, format: Format, variables: Map<String, String>): VideoPath? {
    var range = "SDR"
    var dolby: DolbyPath? = null
    for (match in attribute.findAll(tag.substringAfter(':'))) {
        val key = match.groupValues[1]
        if (key != "VIDEO-RANGE" && key != "CODECS" && key != "SUPPLEMENTAL-CODECS") continue
        val value = variable.replace(match.groupValues[2].removeSurrounding("\"")) {
            variables[it.groupValues[1]] ?: it.value
        }
        if (key == "VIDEO-RANGE") {
            range = value
            continue
        }
        for (entry in value.split(',')) {
            val codec = entry.trim().lowercase()
            if (codec.substringBefore('.') !in dolbyPrefixes) continue
            if (dolby != null) return null
            val (type, profile, brands) = dolbyCodec.matchEntire(codec)?.destructured ?: return null
            // Media3 can silently leave only the base codec for an unsupported
            // supplemental declaration. Never treat that as a plain HDR tier.
            val resolved = format.codecs?.split(',') ?: return null
            val advertised = codec.substringBefore('/')
            if (resolved.none { it.trim().equals(advertised, ignoreCase = true) }) return null
            val family = when (type) {
                "dvhe", "dvh1" -> "hevc"
                "dvav", "dva1" -> "avc"
                else -> "av1"
            }
            dolby = DolbyPath(family, profile, brands, key == "SUPPLEMENTAL-CODECS")
        }
    }
    return VideoPath(range, dolby)
}

/**
 * Media3 1.11 does not retain the general range or supplemental compatibility
 * brand in adaptive formats. Filter before the tracker, init prefetch and ABR.
 * Format IDs are original STREAM-INF ordinals, even after URI deduplication.
 */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal fun HlsMultivariantPlaylist.compatibleVideoRanges(): HlsMultivariantPlaylist {
    val streams = tags.filter {
        it.startsWith("#EXT-X-STREAM-INF:") || it.startsWith("#EXT-X-I-FRAME-STREAM-INF:")
    }
    if (streams.isEmpty()) return this
    val primary = variants.firstOrNull { it.format.roleFlags and C.ROLE_FLAG_TRICK_PLAY == 0 } ?: return this
    fun path(variant: HlsMultivariantPlaylist.Variant): VideoPath? {
        val tag = variant.format.id?.toIntOrNull()?.let(streams::getOrNull)
            ?: throw ParserException.createForMalformedManifest("Missing HLS variant range association", null)
        return videoPath(tag, variant.format, variableDefinitions)
    }
    val selected = path(primary) ?: throw YlBoundaryException(YlFailureKind.DOLBY_VISION_UNSUPPORTED)
    val compatible = variants.filter { it === primary || path(it) == selected }
    if (compatible.size == variants.size) return this
    return HlsMultivariantPlaylist(baseUri, tags, compatible, videos, audios, subtitles, closedCaptions,
        muxedAudioFormat, muxedCaptionFormats, hasIndependentSegments, variableDefinitions,
        sessionKeyDrmInitData, contentSteeringInfo)
}
