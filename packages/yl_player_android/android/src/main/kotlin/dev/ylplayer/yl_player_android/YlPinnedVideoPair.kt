package dev.ylplayer.yl_player_android

import androidx.media3.exoplayer.source.chunk.MediaChunk
import androidx.media3.exoplayer.source.chunk.MediaChunkIterator
import androidx.media3.exoplayer.trackselection.BaseTrackSelection
import androidx.media3.exoplayer.trackselection.ExoTrackSelection

// HLS looks up the last queued variant and only reevaluates multi-variant
// queues. DASH indexes representation holders in the original selection's
// order. Preserve both indices, but never fetch the excluded representation.
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal open class YlPinnedVideoPair(private val limit: ExoTrackSelection) :
    BaseTrackSelection(limit.trackGroup, 0, 1) {
    private val allowed = indexOf(limit.selectedIndexInTrackGroup)

    override fun getSelectedIndex() = allowed
    override fun getSelectionReason() = limit.selectionReason
    override fun getSelectionData() = limit.selectionData
    override fun isTrackExcluded(index: Int, nowMs: Long) = index != allowed
    override fun excludeTrack(index: Int, exclusionDurationMs: Long) = false
    override fun updateSelectedTrack(playbackPositionUs: Long, bufferedDurationUs: Long, availableDurationUs: Long,
        queue: List<MediaChunk>, mediaChunkIterators: Array<MediaChunkIterator>) = Unit
}
