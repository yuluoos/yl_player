package dev.ylplayer.yl_player_android

import android.os.SystemClock
import androidx.media3.common.C
import androidx.media3.common.Timeline
import androidx.media3.exoplayer.hls.HlsManifest
import androidx.media3.exoplayer.source.MediaPeriod
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.SampleStream
import androidx.media3.exoplayer.source.WrappingMediaSource
import androidx.media3.exoplayer.source.chunk.MediaChunk
import androidx.media3.exoplayer.source.chunk.MediaChunkIterator
import androidx.media3.exoplayer.trackselection.ExoTrackSelection
import androidx.media3.exoplayer.trackselection.ForwardingTrackSelection
import androidx.media3.exoplayer.upstream.Allocator

// HlsMediaPeriod resets every timestamp follower (including separate audio)
// when the primary stream is replaced. For a single independent audio group,
// let the existing video stream switch variants at a media chunk boundary.
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class YlHlsVideoHandoff(
    source: MediaSource, private val loaders: YlPairedLoaderFactory? = null, private val revision: () -> Long,
) : WrappingMediaSource(source) {
    private var separateAudio = false
    private var endUs = C.TIME_UNSET

    override fun onChildSourceInfoRefreshed(newTimeline: Timeline) {
        val window = if (newTimeline.windowCount == 1) newTimeline.getWindow(0, Timeline.Window()) else null
        val manifest = window?.manifest as? HlsManifest
        val master = manifest?.multivariantPlaylist
        val group = master?.audios?.singleOrNull()
        separateAudio = window?.isStaticVod == true && group?.url != null && master.muxedAudioFormat == null &&
            master.variants.all { it.audioGroupId == group.groupId }
        endUs = manifest?.mediaPlaylist?.takeIf {
            separateAudio && it.hasEndTag && !it.hasIndependentSegments && it.trailingParts.isEmpty()
        }?.durationUs ?: C.TIME_UNSET
        loaders?.setHlsBoundaries(if (separateAudio) manifest?.mediaPlaylist else null)
        super.onChildSourceInfoRefreshed(newTimeline)
    }

    override fun createPeriod(id: MediaSource.MediaPeriodId, allocator: Allocator, startPositionUs: Long): MediaPeriod {
        val period = super.createPeriod(id, allocator, startPositionUs)
        return if (separateAudio && !id.isAd) YlHlsSwitchPeriod(period, endUs, loaders?.hlsSwitches, revision) else period
    }

    override fun releaseSourceInternal() {
        loaders?.hlsInit?.discard()
        super.releaseSourceInternal()
    }

    override fun releasePeriod(mediaPeriod: MediaPeriod) =
        super.releasePeriod((mediaPeriod as? YlHlsSwitchPeriod)?.child ?: mediaPeriod)
}

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class YlHlsSwitchPeriod(
    val child: MediaPeriod, private val endUs: Long = C.TIME_UNSET,
    private val switches: YlHlsSwitchTracker? = null, private val revision: () -> Long,
) : MediaPeriod by child {
    private var video: Primary? = null
    private var selectedAt = revision()

    override fun prepare(callback: MediaPeriod.Callback, positionUs: Long) {
        child.prepare(object : MediaPeriod.Callback {
            override fun onPrepared(mediaPeriod: MediaPeriod) = callback.onPrepared(this@YlHlsSwitchPeriod)
            override fun onContinueLoadingRequested(source: MediaPeriod) = callback.onContinueLoadingRequested(this@YlHlsSwitchPeriod)
        }, positionUs)
    }

    override fun selectTracks(selections: Array<out ExoTrackSelection?>, mayRetainStreamFlags: BooleanArray,
        streams: Array<SampleStream?>, streamResetFlags: BooleanArray, positionUs: Long): Long {
        val version = revision()
        val hostChange = selectedAt != version
        selectedAt = version
        val index = selections.indexOfFirst { it?.trackGroup?.type == C.TRACK_TYPE_VIDEO }
        val next = selections.getOrNull(index)
        if (next == null) {
            video = null
            return child.selectTracks(selections, mayRetainStreamFlags, streams, streamResetFlags, positionUs)
        }
        val previous = video
        val audio = selections.indices.singleOrNull { selections[it]?.trackGroup?.type == C.TRACK_TYPE_AUDIO }
        val same = previous?.intent == next
        val compatible = hostChange && previous != null && previous.trackGroup === next.trackGroup && streams[index] != null &&
            audio != null && mayRetainStreamFlags[audio] && streams[audio] != null &&
            positionUs > 0 && previous.canSwitch(next)
        val loader = when {
            same && previous.wrappedInstance is Limited -> previous.wrappedInstance
            compatible && next.length() == 1 -> Limited(next, positionUs)
            else -> next
        }
        val primary = Primary(loader, next, endUs, switches, if (same || compatible) checkNotNull(previous).stream else Any())
        video = primary
        val retain = mayRetainStreamFlags.clone()
        if (compatible) retain[index] = true
        val local = Array(selections.size) { if (it == index) primary else selections[it] }
        val result = child.selectTracks(local, retain, streams, streamResetFlags, positionUs)
        if (!same && loader is Limited) child.reevaluateBuffer(positionUs)
        return result
    }

    // Only the HLS loader sees this identity. The selector and LoadControl
    // still see the real constrained selection, including its new track set.
    private class Primary(loader: ExoTrackSelection, val intent: ExoTrackSelection, private val endUs: Long,
        private val switches: YlHlsSwitchTracker?, val stream: Any) :
        ForwardingTrackSelection(loader) {
        override fun equals(other: Any?) = other is Primary && stream === other.stream
        override fun hashCode() = System.identityHashCode(stream)

        override fun updateSelectedTrack(
            playbackPositionUs: Long, bufferedDurationUs: Long, availableDurationUs: Long,
            queue: List<MediaChunk>, mediaChunkIterators: Array<MediaChunkIterator>,
        ) {
            // For non-independent HLS a variant change overlaps the previous
            // chunk. Once that chunk ends the playlist there is nothing left
            // to adapt. A new host selection or exclusion must still win.
            switches?.clear()
            val last = queue.lastOrNull()
            if (endUs > 0 && last != null && last.endTimeUs == endUs && last.isLoadCompleted &&
                intent is YlPeriodVideo && selectionReason != C.SELECTION_REASON_UNKNOWN &&
                selectedFormat.bitrate > 0 && last.trackFormat.bitrate == selectedFormat.bitrate &&
                last.trackFormat.width == selectedFormat.width && last.trackFormat.height == selectedFormat.height &&
                !isTrackExcluded(selectedIndex, SystemClock.elapsedRealtime())) return
            val window = (intent as? YlPeriodVideo)?.upgradeWindow
            if (window != null && endUs > 0 && last != null && switches != null) {
                window.deferHlsUpgrade = switches.deferUpgrade(last, window.pacingHls)
            }
            try {
                super.updateSelectedTrack(playbackPositionUs, bufferedDurationUs, availableDurationUs, queue, mediaChunkIterators)
            } finally {
                window?.deferHlsUpgrade = false
            }
            if (last == null || last.trackFormat.bitrate == selectedFormat.bitrate) switches?.clear()
        }

        fun canSwitch(next: ExoTrackSelection): Boolean {
            if (trackGroup.length != 2) return false
            val a = trackGroup.getFormat(0)
            val b = trackGroup.getFormat(1)
            if (a.sampleMimeType == null || a.sampleMimeType != b.sampleMimeType ||
                a.drmInitData != null || b.drmInitData != null || a.bitrate <= 0 || b.bitrate <= 0 || a.bitrate == b.bitrate) return false
            if (intent.length() == 1 && next is YlPeriodVideo) return next.indexOf(intent.selectedIndexInTrackGroup) >= 0
            return intent is YlPeriodVideo && next.length() == 1 && next.selectedFormat.bitrate == minOf(a.bitrate, b.bitrate)
        }
    }

    private class Limited(limit: ExoTrackSelection, positionUs: Long) : YlPinnedVideoPair(limit) {
        // Retain at most one retry window plus a short segment. Include
        // the segment end in the bound so a long chunk cannot extend it.
        private val boundaryUs = positionUs + 3_000_000L
        private var trimming = true

        override fun evaluateQueueSize(playbackPositionUs: Long, queue: List<MediaChunk>): Int {
            if (!trimming) return queue.size
            trimming = false
            val cut = queue.indexOfFirst {
                it.endTimeUs > boundaryUs && (it.trackFormat.width <= 0 ||
                    it.trackFormat.width != selectedFormat.width || it.trackFormat.height != selectedFormat.height ||
                    it.trackFormat.bitrate != selectedFormat.bitrate)
            }
            return if (cut < 0) queue.size else cut
        }
    }
}
