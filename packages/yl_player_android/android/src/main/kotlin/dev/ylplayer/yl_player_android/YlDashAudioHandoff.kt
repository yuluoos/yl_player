package dev.ylplayer.yl_player_android

import android.os.Handler
import android.os.Looper
import androidx.media3.common.C
import androidx.media3.common.Timeline
import androidx.media3.decoder.DecoderInputBuffer
import androidx.media3.exoplayer.FormatHolder
import androidx.media3.exoplayer.source.MediaPeriod
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.SampleStream
import androidx.media3.exoplayer.source.WrappingMediaSource
import androidx.media3.exoplayer.trackselection.ExoTrackSelection
import androidx.media3.exoplayer.upstream.Allocator

// On a video limit change ExoPlayer releases lookahead Periods and then
// prepares them again. Keep up to two unread audio queues (and matching
// low video when every request was for the same rendition) in the same
// allocator, never an HTTP response or a cross-session media cache.
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class YlDashAudioHandoff(source: MediaSource, private val revision: () -> Long) : WrappingMediaSource(source) {
    private var timeline = Timeline.EMPTY
    override fun onChildSourceInfoRefreshed(newTimeline: Timeline) {
        timeline = newTimeline
        super.onChildSourceInfoRefreshed(newTimeline)
    }

    private val periods = mutableListOf<YlDashSwitchPeriod>()
    private val pending = mutableListOf<YlDashSwitchPeriod>()
    private val handler by lazy { Handler(Looper.myLooper()!!) }
    private val expiry = Runnable { discardPending() }

    private fun discardPending() {
        if (pending.isEmpty()) return
        handler.removeCallbacks(expiry)
        pending.forEach { super.releasePeriod(it.child) }
        pending.clear()
    }

    override fun createPeriod(id: MediaSource.MediaPeriodId, allocator: Allocator, startPositionUs: Long): MediaPeriod {
        val version = revision()
        val old = pending.singleOrNull { it.matches(id, allocator, startPositionUs, version) }
        val period = if (old != null) {
            pending.remove(old)
            if (pending.isEmpty()) handler.removeCallbacks(expiry)
            old
        } else {
            discardPending()
            val index = timeline.getIndexOfPeriod(id.periodUid)
            val durationUs = if (index in 0 until timeline.periodCount - 1)
                timeline.getPeriod(index, Timeline.Period()).durationUs else C.TIME_UNSET
            YlDashSwitchPeriod(super.createPeriod(id, allocator, startPositionUs), id, allocator, startPositionUs,
                durationUs, revision)
        }
        periods.add(period)
        return period
    }

    override fun releasePeriod(mediaPeriod: MediaPeriod) {
        val period = mediaPeriod as YlDashSwitchPeriod
        val next = periods.indexOf(period) in 1..2
        periods.remove(period)
        if (periods.isEmpty()) discardPending()
        // A short-buffer VOD queue can span more than one boundary.
        // Both streams share the same deadline, even after a second cap.
        if (next && pending.size < 2 && period.detachVideo()) {
            if (pending.isEmpty()) handler.postDelayed(expiry, 4_000)
            pending.add(period)
        } else super.releasePeriod(period.child)
    }

    override fun releaseSourceInternal() {
        discardPending()
        super.releaseSourceInternal()
    }
}

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class YlDashSwitchPeriod(
    val child: MediaPeriod, private val id: MediaSource.MediaPeriodId, private val allocator: Allocator,
    private val startUs: Long, private val durationUs: Long = C.TIME_UNSET, private val revision: () -> Long,
) : MediaPeriod by child {
    private var callback: MediaPeriod.Callback? = null
    private var selectedAt = revision()
    private var audio: UnreadStream? = null
    private var unreadVideo: UnreadStream? = null
    private var audioIndex = -1
    private var selectedStreams: Array<SampleStream?>? = null
    private var detached = false
    private var savedVideoIndex = -1
    private var videoLoader: ExoTrackSelection? = null

    override fun prepare(callback: MediaPeriod.Callback, positionUs: Long) {
        this.callback = callback
        if (detached) {
            callback.onPrepared(this)
            return
        }
        child.prepare(object : MediaPeriod.Callback {
            override fun onPrepared(mediaPeriod: MediaPeriod) {
                this@YlDashSwitchPeriod.callback?.onPrepared(this@YlDashSwitchPeriod)
            }
            override fun onContinueLoadingRequested(source: MediaPeriod) {
                this@YlDashSwitchPeriod.callback?.onContinueLoadingRequested(this@YlDashSwitchPeriod)
            }
        }, positionUs)
    }

    private class UnreadStream(val raw: SampleStream, val selection: ExoTrackSelection) : SampleStream by raw {
        var touched = false
        override fun readData(formatHolder: FormatHolder, buffer: DecoderInputBuffer, readFlags: Int): Int {
            touched = true
            return raw.readData(formatHolder, buffer, readFlags)
        }
        override fun skipData(positionUs: Long): Int {
            touched = true
            return raw.skipData(positionUs)
        }
    }

    fun matches(key: MediaSource.MediaPeriodId, owner: Allocator, positionUs: Long, version: Long) =
        detached && id == key && owner === allocator && positionUs == 0L && version == selectedAt

    override fun seekToUs(positionUs: Long): Long {
        selectedStreams = null
        audio?.touched = true
        return child.seekToUs(positionUs)
    }

    fun detachVideo(): Boolean {
        val track = audio ?: return false
        val streams = selectedStreams ?: return false
        val version = revision()
        if (selectedAt == version || track.touched || detached || id.isAd || startUs != 0L ||
            id.windowSequenceNumber < 0) return false
        val old = videoLoader as? YlPeriodVideo
        val videoIndex = streams.indices.singleOrNull { it != audioIndex && streams[it] != null }
        // An in-flight low fragment is safe to finish into its own queue.
        // Do not let an already read or mixed rendition cross the detach.
        val video = unreadVideo
        val empty = child.bufferedPositionUs == 0L
        if ((!empty || child.isLoading) && old?.onlyLowestRequested == true && old.length() == 2 &&
            videoIndex != null && video != null && !video.touched && video.selection === old &&
            video.raw === streams[videoIndex] &&
            old.trackGroup.length == 2 && old.getFormat(1).bitrate > 0 &&
            old.getFormat(0).bitrate > old.getFormat(1).bitrate) {
            callback = null
            selectedAt = version
            savedVideoIndex = videoIndex
            detached = true
            return true
        }
        if (empty) return false
        val keep = BooleanArray(streams.size) { it == audioIndex }
        val onlyAudio = arrayOfNulls<ExoTrackSelection>(streams.size)
        onlyAudio[audioIndex] = track.selection
        callback = null
        // Deselecting video cancels its transfers. An already running
        // audio read can finish into this same queue. Until reattachment
        // the callback is disconnected, so it cannot request another load.
        val reset = BooleanArray(streams.size)
        if (child.selectTracks(onlyAudio, keep, streams, reset, 0L) != 0L ||
            streams[audioIndex] !== track.raw || reset[audioIndex]) return false
        selectedAt = version
        videoLoader = null
        unreadVideo = null
        detached = true
        return true
    }

    // The loader can be ahead of the renderer. Only finish a short,
    // fully downloaded tail. A new Period always gets the real selection.
    private fun tailSelection(old: ExoTrackSelection, next: ExoTrackSelection, positionUs: Long): ExoTrackSelection? {
        val group = old.trackGroup
        if (group !== next.trackGroup || group.length != 2 || id.isAd ||
            durationUs !in 1L..5_000_000L || positionUs <= 0 || durationUs - positionUs !in 1L..3_000_000L ||
            child.isLoading || child.nextLoadPositionUs != C.TIME_END_OF_SOURCE) return null
        val a = group.getFormat(0)
        val b = group.getFormat(1)
        if (a.sampleMimeType == null || a.sampleMimeType != b.sampleMimeType || a.drmInitData != null ||
            b.drmInitData != null || a.bitrate <= 0 || b.bitrate <= 0 || a.bitrate == b.bitrate) return null
        // A source created with just the low representation cannot accept
        // an adaptive index. Keep that low tail until the next Period.
        if (old.length() == 1 && next is YlPeriodVideo &&
            next.indexOf(old.selectedIndexInTrackGroup) >= 0) return old
        if (old.length() != 2 || next.length() != 1 || next.selectedFormat.bitrate != minOf(a.bitrate, b.bitrate)) return null
        val pinned = YlPinnedVideoPair(next)
        return pinned.takeIf { (0..1).all { old.getIndexInTrackGroup(it) == pinned.getIndexInTrackGroup(it) } }
    }

    override fun selectTracks(selections: Array<out ExoTrackSelection?>, mayRetainStreamFlags: BooleanArray,
        streams: Array<SampleStream?>, streamResetFlags: BooleanArray, positionUs: Long): Long {
        val previous = audio
        val local = Array(streams.size) { i -> (streams[i] as? UnreadStream)?.raw ?: streams[i] }
        val keep = mayRetainStreamFlags.clone()
        if (detached && previous != null) {
            local[audioIndex] = previous.raw
            keep[audioIndex] = positionUs == 0L && selections[audioIndex] == previous.selection
        }
        val version = revision()
        val index = selections.indexOfFirst { it?.trackGroup?.type == C.TRACK_TYPE_VIDEO }
        val video = selections.getOrNull(index)
        val old = videoLoader
        val saved = savedVideoIndex
        if (saved >= 0) {
            local[saved] = selectedStreams?.get(saved)
            keep[saved] = false
        }
        val loader = when {
            saved >= 0 && saved == index && keep[audioIndex] && version == selectedAt &&
                old != null && video != null && old.trackGroup === video.trackGroup &&
                video.length() == 1 && video.selectedIndexInTrackGroup == old.selectedIndexInTrackGroup &&
                local[index] != null -> YlPinnedVideoPair(video).takeIf { pinned ->
                    (0..1).all { old.getIndexInTrackGroup(it) == pinned.getIndexInTrackGroup(it) }
                }?.also { keep[index] = true } ?: video
            video == null || old == null || local[index] == null -> video
            keep[index] && (old is YlPinnedVideoPair || old.length() != video.length()) -> old
            version != selectedAt && previous != null && keep[audioIndex] &&
                previous.selection == selections[audioIndex] -> tailSelection(old, video, positionUs)?.also {
                    keep[index] = true
                } ?: video
            else -> video
        }
        val applied = if (video === loader) selections else Array(selections.size) { if (it == index) loader else selections[it] }
        val actual = child.selectTracks(applied, keep, local, streamResetFlags, positionUs)
        videoLoader = loader
        if (saved >= 0 && keep[saved]) streamResetFlags[saved] = true
        savedVideoIndex = -1
        if (detached) streamResetFlags[audioIndex] = true
        detached = false
        selectedAt = version
        audioIndex = selections.indices.singleOrNull { selections[it]?.trackGroup?.type == C.TRACK_TYPE_AUDIO } ?: -1
        val track = selections.getOrNull(audioIndex)
        val raw = local.getOrNull(audioIndex)
        audio = when {
            raw == null || track == null || track.length() != 1 -> null
            previous?.raw === raw -> previous
            actual == 0L && selections.any { it?.trackGroup?.type == C.TRACK_TYPE_VIDEO } -> UnreadStream(raw, track)
            else -> null
        }
        val primary = local.getOrNull(index)
        unreadVideo = when {
            primary == null || video == null -> null
            unreadVideo?.raw === primary -> unreadVideo
            actual == 0L && loader is YlPeriodVideo && loader.length() == 2 && audio != null ->
                UnreadStream(primary, loader)
            else -> null
        }
        selectedStreams = local
        local.copyInto(streams)
        audio?.let { streams[audioIndex] = it }
        unreadVideo?.let { streams[index] = it }
        return actual
    }
}
