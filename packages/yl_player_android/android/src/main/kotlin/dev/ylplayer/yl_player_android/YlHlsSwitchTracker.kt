package dev.ylplayer.yl_player_android

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.exoplayer.hls.playlist.HlsMediaPlaylist
import androidx.media3.exoplayer.hls.playlist.HlsPlaylistTracker
import androidx.media3.exoplayer.source.chunk.MediaChunk

// Media3 normally restarts a non-independent variant at the previous
// chunk's start. A new initialization section after a discontinuity
// cannot use the old decoder state. Only skip overlap at that exact
// restart point on both timelines, never for the whole presentation.
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class YlHlsSwitchTracker(private val delegate: HlsPlaylistTracker) : HlsPlaylistTracker by delegate {
    private var pending: HlsMediaPlaylist? = null

    override fun getPlaylistSnapshot(url: Uri, isForPlayback: Boolean): HlsMediaPlaylist? {
        val snapshot = delegate.getPlaylistSnapshot(url, isForPlayback)
        if (!isForPlayback || snapshot == null || snapshot !== pending) return snapshot
        pending = null
        // getNextChunk asks for the selected snapshot after updateSelectedTrack.
        // Only this lookup should use the load position instead of the tail's
        // start. Leave the tracker's snapshots and seek behavior untouched.
        return with(snapshot) {
            HlsMediaPlaylist(playlistType, baseUri, tags, startOffsetUs, preciseStart, startTimeUs,
                hasDiscontinuitySequence, discontinuitySequence, mediaSequence, version, targetDurationUs,
                partTargetDurationUs, true, hasEndTag, hasProgramDateTime, protectionSchemes, segments,
                trailingParts, serverControl, renditionReports, interstitials, lastSeenInitSegment)
        }
    }

    fun clear() { pending = null }

    // Calls are on the playback thread. Never delay a downgrade. For an
    // upgrade keep collecting estimates until a nearby aligned restart.
    fun deferUpgrade(last: MediaChunk, pacing: Boolean = false): Boolean {
        val variants = multivariantPlaylist?.variants ?: return false
        if (variants.size != 2 || !last.isLoadCompleted || last.durationUs !in 1..1_000_000L) return false
        val from = variants.singleOrNull { it.format.matches(last.trackFormat) } ?: return false
        val to = variants.single { it !== from }
        val source = vod(from.url) ?: return false
        val target = vod(to.url) ?: return false
        if (source === target || source.durationUs != target.durationUs) return false
        val index = source.segments.binarySearchBy(last.endTimeUs) { it.relativeStartTimeUs }
        if (index <= 0 || source.segments[index - 1].relativeStartTimeUs != last.startTimeUs) return false
        val upgrading = to.format.bitrate > from.format.bitrate
        // Pacing leaves one fewer short chunk in the queue. Cover that
        // extra decision too if confirmation just missed a restart.
        val lookahead = if (pacing) 3 else 2
        for (i in index..minOf(index + lookahead, source.segments.lastIndex)) {
            val start = source.segments[i].relativeStartTimeUs
            if (start - last.endTimeUs > lookahead * 1_000_000L || (i != index && !upgrading)) break
            val sequence = source.restart(i) ?: continue
            val j = target.segments.binarySearchBy(start) { it.relativeStartTimeUs }
            if (j <= 0 || target.restart(j) != sequence) continue
            if (i != index) return true
            pending = target
            break
        }
        return false
    }

    private fun Format.matches(other: Format) = bitrate > 0 && bitrate == other.bitrate &&
        width > 0 && width == other.width && height > 0 && height == other.height

    private fun vod(url: Uri): HlsMediaPlaylist? =
        delegate.getPlaylistSnapshot(url, false)?.takeIf {
            it.playlistType == HlsMediaPlaylist.PLAYLIST_TYPE_VOD && it.hasEndTag &&
                !it.hasIndependentSegments && it.startTimeUs == initialStartTimeUs &&
                it.startOffsetUs == C.TIME_UNSET && it.trailingParts.isEmpty() &&
                it.protectionSchemes == null && it.interstitials.isEmpty()
        }

    private fun HlsMediaPlaylist.restart(index: Int): Int? {
        val previous = segments[index - 1]
        val next = segments[index]
        val init = next.initializationSegment ?: return null
        val old = previous.initializationSegment ?: return null
        if (next.relativeDiscontinuitySequence != previous.relativeDiscontinuitySequence + 1 ||
            next.relativeStartTimeUs != previous.relativeStartTimeUs + previous.durationUs ||
            init.url == old.url || next.parts.isNotEmpty() || previous.parts.isNotEmpty()) return null
        for (part in listOf(previous, next, old, init)) {
            if (part.hasGapTag || part.fullSegmentEncryptionKeyUri != null || part.drmInitData != null ||
                part.byteRangeLength != C.LENGTH_UNSET.toLong()) return null
        }
        return discontinuitySequence + next.relativeDiscontinuitySequence
    }
}
