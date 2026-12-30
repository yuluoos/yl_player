@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.TrackGroup
import androidx.media3.common.Tracks
import androidx.media3.common.util.Util
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.Locale

/** One content choice per Media3 group. Renditions never become competing audio programs. */
internal data class YlAudioCandidate(val id: String, val group: TrackGroup, val supportedIndices: List<Int>) {
    // Explicit selection is fixed to one supported rendition, as the previous index command was.
    // Bitrate ranks renditions within this content; it never defines content identity.
    fun selectedIndex(): Int = supportedIndices.maxWithOrNull(compareBy<Int> { group.getFormat(it).bitrate }
        .thenBy { group.getFormat(it).id.orEmpty() }) ?: throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)
}

/** Immutable across application/playback threads and captured by rollback before observed ACKs. */
internal data class YlAudioIntent(val id: String, val dash: Boolean, val fallback: YlFallbackAudio? = null)

/** Media3 group IDs and FFmpeg stream indices have no shared ordering or namespace. */
internal data class YlFallbackAudio(
    val language: String?, val mime: String, val sampleRate: Int, val channels: Int,
) {
    private fun matches(lang: String?, type: String?, rate: Int, count: Int) =
        language == normalize(lang) && mime == type &&
            (sampleRate <= 0 || sampleRate == rate) && (channels <= 0 || channels == count)

    fun resolve(streams: List<YlNativeStreamInfo>): YlNativeStreamInfo = streams.singleOrNull {
        it.kind == YlNativeStreamKind.AUDIO && matches(it.language, it.codec.mimeType, it.sampleRate, it.channelCount)
    } ?: throw YlBoundaryException(YlFailureKind.TRACK_NOT_FOUND)

    companion object {
        private fun normalize(language: String?): String? {
            if (language.isNullOrBlank()) return null
            val code: String = Util.normalizeLanguageCode(language)
            return code.takeUnless { it == "und" }
        }

        fun capture(selected: YlAudioCandidate, catalog: List<YlAudioCandidate>): YlFallbackAudio? {
            val format = selected.group.getFormat(selected.selectedIndex())
            val key = YlFallbackAudio(normalize(format.language), format.sampleMimeType ?: return null,
                format.sampleRate, format.channelCount)
            // A role or label that distinguishes two programmes can disappear during demux.
            for (other in catalog) {
                if (other.id == selected.id) continue
                for (index in 0 until other.group.length) {
                    val f = other.group.getFormat(index)
                    if (key.matches(f.language, f.sampleMimeType, f.sampleRate, f.channelCount)) return null
                }
            }
            return key
        }
    }
}

internal object YlAudioSelectionPolicy {
    private const val MAX_GROUPS = 128
    private const val MAX_FORMATS = 4096
    private const val MAX_TEXT = 1024

    fun candidates(tracks: Tracks, dash: Boolean): List<YlAudioCandidate> = candidates(
        tracks.groups.filter { it.type == C.TRACK_TYPE_AUDIO }.map { group ->
            group.mediaTrackGroup to (0 until group.length).filter { group.isTrackSupported(it) }
        }, dash)

    fun candidates(groups: List<Pair<TrackGroup, List<Int>>>, dash: Boolean): List<YlAudioCandidate> {
        if (groups.size > MAX_GROUPS || groups.sumOf { it.first.length.toLong() } > MAX_FORMATS) exhausted()
        val result = groups.map { (group, supported) -> YlAudioCandidate(identity(group, dash), group, supported.toList()) }
        if (result.map { it.id }.toSet().size != result.size) throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)
        return result
    }

    fun resolve(candidates: List<YlAudioCandidate>, id: String): YlAudioCandidate =
        candidates.singleOrNull { it.id == id }?.also { it.selectedIndex() }
            ?: throw YlBoundaryException(YlFailureKind.TRACK_NOT_FOUND)

    private fun text(value: String?): String = value.orEmpty().also { if (it.length > MAX_TEXT) exhausted() }
    private fun normalized(value: String?): String = text(value).lowercase(Locale.ROOT)
    private fun digest(parts: List<String>): String {
        val hash = MessageDigest.getInstance("SHA-256")
        parts.forEach {
            val bytes = it.toByteArray(Charsets.UTF_8)
            hash.update(ByteBuffer.allocate(4).putInt(bytes.size).array()); hash.update(bytes)
        }
        return hash.digest().joinToString("") { "%02x".format(it) }
    }
    private fun identity(group: TrackGroup, dash: Boolean): String {
        // Media3 1.11 DASH group IDs are declared numeric AdaptationSet IDs or
        // "unset:<position>". Never promote its generated positional fallback to content identity.
        val content = if (dash) text(group.id).toLongOrNull()?.takeUnless { it == -1L }?.toString().orEmpty()
            else digest((0 until group.length).map { text(group.getFormat(it).id) }.distinct().sorted())
        val signatures = (0 until group.length).map { index ->
            val f = group.getFormat(index)
            digest(listOf(normalized(f.language), f.roleFlags.toString(), normalized(f.sampleMimeType),
                normalized(f.codecs), f.sampleRate.toString(), f.channelCount.toString(), f.pcmEncoding.toString()))
        }.distinct().sorted()
        return "audio-" + digest(listOf(if (dash) "dash" else "media", content) + signatures)
    }
    fun label(format: Format): String? {
        if (!format.label.isNullOrBlank()) return format.label
        val role = when {
            format.roleFlags and C.ROLE_FLAG_COMMENTARY != 0 -> "commentary"
            format.roleFlags and C.ROLE_FLAG_DESCRIBES_VIDEO != 0 -> "description"
            format.roleFlags and C.ROLE_FLAG_MAIN != 0 -> "main"
            else -> null
        }
        return listOfNotNull(format.language, role).joinToString(" · ").ifEmpty { null }
    }
    private fun exhausted(): Nothing = throw YlBoundaryException(YlFailureKind.RESOURCE_EXHAUSTED)
}
