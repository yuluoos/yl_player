package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.exoplayer.hls.playlist.HlsMediaPlaylist
import androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist
import androidx.media3.exoplayer.hls.playlist.HlsPlaylist
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

// Only the parsed, selected pair can identify the next maps. Never
// derive a sibling URL from the current filename or sequence number.
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class YlHlsInitPlan(private val calls: YlInitCalls) {
    private var tracks = emptyList<HttpUrl>()
    private val maps = mutableMapOf<HttpUrl, Map<Long, HttpUrl>>()

    @Synchronized
    fun observe(url: HttpUrl, playlist: HlsPlaylist) {
        if (playlist is HlsMultivariantPlaylist) {
            tracks = emptyList()
            maps.clear()
            val audio = playlist.audios.singleOrNull() ?: return
            if (playlist.variants.size != 2 || playlist.muxedAudioFormat != null ||
                playlist.variants.any { it.audioGroupId != audio.groupId }) return
            val (low, high) = playlist.variants.sortedBy { it.format.bitrate }
            if (low.format.bitrate <= 0 || low.format.bitrate == high.format.bitrate) return
            tracks = listOf(audio.url?.toString()?.toHttpUrlOrNull() ?: return,
                low.url.toString().toHttpUrlOrNull() ?: return)
        } else if (playlist is HlsMediaPlaylist && url in tracks) {
            maps.remove(url)
            if (!playlist.hasEndTag || playlist.playlistType != HlsMediaPlaylist.PLAYLIST_TYPE_VOD) return
            val entries = mutableMapOf<Long, HttpUrl>()
            val segments = playlist.segments
            for (i in 1 until segments.size) {
                val segment = segments[i]
                val previous = segments[i - 1]
                if (segment.relativeDiscontinuitySequence == previous.relativeDiscontinuitySequence) continue
                val init = segment.initializationSegment ?: continue
                if (init.byteRangeLength != C.LENGTH_UNSET.toLong() || init.fullSegmentEncryptionKeyUri != null ||
                    segment.fullSegmentEncryptionKeyUri != null || segment.drmInitData != null || segment.hasGapTag ||
                    init.url == previous.initializationSegment?.url) continue
                if (entries.size >= 512) return
                entries[(segment.relativeStartTimeUs + 500L) / 1_000L] = url.resolve(init.url) ?: continue
            }
            maps[url] = entries
        }
    }

    fun prepare(boundaryUs: Long) {
        val urls = synchronized(this) {
            tracks.map { maps[it]?.get((boundaryUs + 500L) / 1_000L) ?: return }
        }
        if (urls.size == 2) calls.prepare(urls)
    }

    fun discard() = calls.discard()
}
