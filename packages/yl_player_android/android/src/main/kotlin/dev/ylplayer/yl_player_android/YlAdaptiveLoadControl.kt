package dev.ylplayer.yl_player_android

import android.os.SystemClock
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Timeline
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.LoadControl
import androidx.media3.exoplayer.analytics.PlayerId
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import androidx.media3.exoplayer.trackselection.ExoTrackSelection
import androidx.media3.exoplayer.upstream.Allocator
import androidx.media3.exoplayer.upstream.DefaultAllocator
import dev.ylplayer.yl_player_android.pigeon.AndroidStreamIntent
import kotlin.math.max
import kotlin.math.min

internal enum class YlAdaptiveVodReserve(val ms: Int) {
    NONE(0),
    // Fixed switch allowance for HLS with DRM or an explicit duration limit.
    SWITCH(2_000),
    // The first two managed retries plus transfer time.
    MANAGED_RETRY(2_000),
    // Leave one short HLS chunk beyond the normal playout target so
    // recovery can be confirmed before fetching a restart at low quality.
    HLS_RESTART(1_000),
    // At the bottom of the ladder there is no cheaper rendition to switch to.
    // Cover two managed retry windows and a second for the next segment.
    MANAGED_LOWEST(5_000),
    // Media3 can retry immediately, then wait 1 s and 2 s. Allow another
    // 2 s for the resumed audio/video transfers on a constrained connection.
    PLATFORM_RETRY(5_000),
}

// HLS_LIVE also covers auto-detected .m3u8 files. The load control checks
// the actual window and selected video tracks before applying this reserve.
internal fun adaptiveVodReserve(
    sourceClass: YlSourceClass,
    intent: AndroidStreamIntent,
    dash: Boolean,
    buffer: YlBufferRequest,
    managed: Boolean,
    protectedContent: Boolean,
): YlAdaptiveVodReserve {
    if (buffer.mode != "lowLatency" || intent == AndroidStreamIntent.LIVE) return YlAdaptiveVodReserve.NONE
    val hls = sourceClass == YlSourceClass.HLS_LIVE
    val dashVod = dash && sourceClass == YlSourceClass.NETWORK_VOD
    if (!hls && !dashVod) return YlAdaptiveVodReserve.NONE
    if (protectedContent || buffer.maxBufferMs != null) {
        return if (hls && intent == AndroidStreamIntent.ON_DEMAND) YlAdaptiveVodReserve.SWITCH
            else YlAdaptiveVodReserve.NONE
    }
    return if (managed) YlAdaptiveVodReserve.MANAGED_RETRY else YlAdaptiveVodReserve.PLATFORM_RETRY
}

@OptIn(UnstableApi::class)
internal val Timeline.Window.isStaticVod: Boolean
    get() = !isPlaceholder && !isLive && !isDynamic

@OptIn(UnstableApi::class)
private fun ExoTrackSelection.onlyLowestRendition(): Boolean {
    val group = trackGroup
    if (length() != 1 || group.length < 2) return false
    val selected = group.getFormat(getIndexInTrackGroup(0)).bitrate
    if (selected <= 0) return false
    var hasHigher = false
    for (index in 0 until group.length) {
        val bitrate = group.getFormat(index).bitrate
        if (bitrate < selected) return false
        if (bitrate > selected) hasHigher = true
    }
    return hasHigher
}

internal fun shouldContinueLoading(
    bufferedMs: Long,
    allocatedBytes: Int,
    profile: YlBufferProfile,
    playbackSpeed: Float = 1f,
    reserve: YlAdaptiveVodReserve = YlAdaptiveVodReserve.NONE,
    fastRetryHeadroom: Boolean = false,
): Boolean {
    if (allocatedBytes >= profile.targetBufferBytes) return false
    // Duration is a playout goal; the independent byte target still wins.
    // Cap extra read-ahead at 2x even when the user requests a higher speed.
    val speed = if (playbackSpeed.isFinite()) playbackSpeed.coerceIn(1f, 2f) else 1f
    val targetMs = profile.maxBufferMs.toDouble()
    // Managed retries shorten the 1x reserve, not the time spent on a weak
    // link fetching subsequent segments. Budget the extra consumption at
    // higher speeds over the same interruption and recovery windows for both.
    if (reserve == YlAdaptiveVodReserve.PLATFORM_RETRY || reserve == YlAdaptiveVodReserve.MANAGED_RETRY) {
        val normalMs = targetMs + reserve.ms
        val windowMs = targetMs + YlAdaptiveVodReserve.PLATFORM_RETRY.ms
        // On the older TV, accelerated consumption continues through the
        // retries as well as the transfer. Include both retry windows per
        // interruption without raising the existing 2x or byte ceiling.
        val retryMs = if (fastRetryHeadroom && reserve == YlAdaptiveVodReserve.MANAGED_RETRY) 2 * reserve.ms else 0
        val extraMs = 2 * (windowMs + retryMs) * (speed - 1)
        return bufferedMs < normalMs + min(normalMs, extraMs)
    }
    return bufferedMs < max(targetMs * speed, targetMs + reserve.ms)
}

internal fun shouldStartPlayback(
    bufferedMs: Long,
    playbackSpeed: Float,
    rebuffering: Boolean,
    profile: YlBufferProfile,
    allocatedBytes: Int = 0,
): Boolean {
    val speed = max(1f, playbackSpeed)
    val playoutMs = (bufferedMs / speed).toLong()
    val thresholdMs = min(if (rebuffering) 2_000 else 1_000, profile.minBufferMs)
    // A small heap may fill its byte budget before the time target. Permit
    // buffered playback to drain it rather than waiting for loading we disabled.
    return playoutMs >= thresholdMs || (bufferedMs > 0 && profile.targetBufferBytes > 0 &&
        allocatedBytes >= profile.targetBufferBytes)
}

@OptIn(UnstableApi::class)
/** Buffer targets are scheduling goals, never an enforced hard allocation ceiling. */
internal class YlAdaptiveLoadControl(
    initialProfile: YlBufferProfile,
    private val backBufferDurationUs: Long = 0L,
    private val adaptiveVodReserve: YlAdaptiveVodReserve = YlAdaptiveVodReserve.NONE,
    private val explicitMinBuffer: Boolean = false,
    private val fastRetryHeadroom: Boolean = false,
    private val hls: Boolean = false,
) : LoadControl {
    private val allocator = DefaultAllocator(true, C.DEFAULT_BUFFER_SEGMENT_SIZE)
    // LoadControl callbacks own these scratch objects on the playback thread.
    private val period = Timeline.Period()
    private val window = Timeline.Window()
    private var adaptiveVideo: Boolean? = null
    private var loadingVideo: Pair<MediaPeriodId, YlPeriodVideo>? = null
    private var initialFill: InitialFill? = InitialFill()
    private var lowestRenditionOnly = false
    // The first low lookahead may reach a boundary before the host cap.
    // Keep tail pairing independent of the fixed-track rebuffer policy.
    internal var coordinateLowest = false
        get() = field || (fastRetryHeadroom && loadingVideo?.second?.primingLowest == true)
        private set
    // When auto stays low for a DASH Period the startup window can
    // expire long before recovery. Stop pairing as soon as ABR upgrades.
    internal val coordinateDashLowest: Boolean
        get() {
            val video = loadingVideo?.second ?: return false
            return fastRetryHeadroom && video.length() == 2 && video.trackGroup.length == 2 &&
                video.onlyLowestRequested
        }

    // HLS keeps one selection across discontinuities. A high startup
    // chunk must not mask a later automatic drop to the bottom tier.
    internal val coordinateHlsLowest: Boolean
        get() {
            if (!hls || !fastRetryHeadroom) return false
            val video = loadingVideo?.second ?: return false
            return video.length() == 2 && video.trackGroup.length == 2 &&
                video.selectionReason != C.SELECTION_REASON_UNKNOWN && video.selectedIndex == 1 &&
                video.getFormat(1).bitrate in 1 until video.getFormat(0).bitrate
        }

    @Volatile private var connectionLostMs = C.TIME_UNSET

    fun onConnectionLost(nowMs: Long) {
        connectionLostMs = nowMs
    }

    private var refillStartedMs = C.TIME_UNSET
    private var refillPositionUs = 0L
    private var refillChangedMs = 0L
    private var thinLowestSinceMs = C.TIME_UNSET
    private var filledLowestReserve = false
    private var recoveringLowest = false
    private var belowNormalAtMs = C.TIME_UNSET
    private var fastRefill = false
    private var videoSwitchMs = C.TIME_UNSET
    private var normalProfile = initialProfile
    private var pressureReduced = false

    @Volatile
    var currentProfile: YlBufferProfile = initialProfile
        private set

    val targetBufferBytes: Int
        get() = currentProfile.targetBufferBytes

    val allocatedBytes: Int
        get() = allocator.totalBytesAllocated

    init {
        allocator.setTargetBufferSize(initialProfile.targetBufferBytes)
    }

    @Synchronized
    fun updateProfile(profile: YlBufferProfile) {
        normalProfile = profile
        pressureReduced = false
        applyProfile(profile)
    }

    /** Same-session policy changes cannot revoke an outstanding pressure reduction. */
    @Synchronized
    fun updateRuntimeProfile(profile: YlBufferProfile) {
        normalProfile = profile
        applyProfile(if (pressureReduced) YlPlaybackPolicy.shrinkForMemoryPressure(profile) else profile)
        allocator.trim()
    }

    @Synchronized
    fun shrinkForMemoryPressure() {
        if (pressureReduced) return
        pressureReduced = true
        applyProfile(YlPlaybackPolicy.shrinkForMemoryPressure(normalProfile))
        allocator.trim()
    }

    @Synchronized
    fun restoreProfile() {
        if (!pressureReduced && currentProfile == normalProfile) return
        pressureReduced = false
        applyProfile(normalProfile)
    }

    // Each engine owns this allocator; preparation does not reset the selected
    // adaptive profile. Media3 1.11 defaults throw unless these callbacks exist.
    override fun onPrepared(playerId: PlayerId) = Unit

    override fun onTracksSelected(
        parameters: LoadControl.Parameters,
        trackGroups: androidx.media3.exoplayer.source.TrackGroupArray,
        trackSelections: Array<out ExoTrackSelection?>,
    ) {
        if (adaptiveVodReserve == YlAdaptiveVodReserve.NONE) return
        val video = trackSelections.firstOrNull { it?.trackGroup?.type == C.TRACK_TYPE_VIDEO }
        val adaptive = video?.let { it.length() > 1 }
        updateLoadingVideo(parameters, video as? YlPeriodVideo)
        if (loadingVideo == null) initialFill = null
        // A host cap can turn an adaptive selection into a single track. Use
        // the current Period's full group, including on DASH lookahead.
        lowestRenditionOnly = adaptiveVodReserve == YlAdaptiveVodReserve.MANAGED_RETRY &&
            !explicitMinBuffer && video?.onlyLowestRendition() == true
        coordinateLowest = fastRetryHeadroom && lowestRenditionOnly && isOnDemandPeriod(parameters)
        if (!lowestRenditionOnly) resetLowestRecovery()
        // A change between adaptive and single-track playback can flush the
        // sample queues even at the same resolution. Ignore preparation and
        // lookahead (the loading Period can be ahead of the playhead).
        // DASH can start loading the next Period while the current switch is
        // still buffering. Keep the original deadline, never restart it.
        val continuingSwitch = videoSwitchMs != C.TIME_UNSET && parameters.rebuffering &&
            parameters.lastRebufferRealtimeMs - videoSwitchMs in 0L..100L &&
            parameters.playbackPositionUs < 0L && parameters.bufferedDurationUs > 0L &&
            lowestRenditionOnly && adaptiveVideo == false
        videoSwitchMs = if (continuingSwitch) videoSwitchMs
        else if (adaptiveVodReserve == YlAdaptiveVodReserve.MANAGED_RETRY && !explicitMinBuffer &&
            adaptiveVideo != null && adaptive != null && adaptiveVideo != adaptive &&
            parameters.playWhenReady && !parameters.rebuffering && parameters.playbackSpeed == 1f &&
            parameters.playbackPositionUs > 0 && parameters.bufferedDurationUs == 0L && isOnDemandPeriod(parameters)
        ) SystemClock.elapsedRealtime() else C.TIME_UNSET
        adaptiveVideo = adaptive
    }

    // Loading may be several Periods ahead of rendering. Only the immediately
    // preceding adaptive selection in this window can identify the queued tier.
    private fun updateLoadingVideo(p: LoadControl.Parameters, video: YlPeriodVideo?) {
        val previous = loadingVideo
        val id = p.mediaPeriodId
        if (video == null || !managedStaticVod(p.timeline, id)) {
            loadingVideo = null
            return
        }
        if (previous?.second === video && previous.first == id) return
        loadingVideo = id to video
        video.precedingQuality = null
        val startup = fastRetryHeadroom && !p.rebuffering && p.playbackSpeed == 1f &&
            video.length() == 2 && video.trackGroup.length == 2
        video.upgradeWindow = if (fastRetryHeadroom && video.length() == 2 && video.trackGroup.length == 2)
            YlUpgradeWindow(dash = !hls) else null
        video.startupWindowUs = if (startup && initialFill != null && period.positionInWindowUs == 0L)
            0L else C.TIME_UNSET
        // During the first two playout windows, the TV may still be building
        // its reserve while fetching initialization and media for the next
        // Period. Do not change the tier in the Period already on screen.
        video.buildRetryReserve = fastRetryHeadroom && p.playWhenReady && !p.rebuffering &&
            p.playbackSpeed > 1f && p.playbackPositionUs < 0 && p.bufferedDurationUs > 0 &&
            period.positionInWindowUs + p.playbackPositionUs in 0L until currentProfile.maxBufferMs * 2_000L
        if (previous == null || !p.playWhenReady || p.rebuffering || p.playbackSpeed != 1f ||
            p.playbackPositionUs >= 0 || id.windowSequenceNumber < 0 ||
            previous.first.windowSequenceNumber != id.windowSequenceNumber ||
            previous.second.selectionReason == C.SELECTION_REASON_UNKNOWN
        ) return
        val index = p.timeline.getIndexOfPeriod(id.periodUid)
        if (index <= window.firstPeriodIndex || p.timeline.getIndexOfPeriod(previous.first.periodUid) != index - 1) return
        video.precedingQuality = YlVideoSelectionPolicy.renditionIdentity(previous.second.selectedFormat)
        val priorWindow = previous.second.upgradeWindow
        if (priorWindow != null && video.upgradeWindow != null && (0..1).all {
                YlVideoSelectionPolicy.renditionIdentity(previous.second.getFormat(it)) ==
                    YlVideoSelectionPolicy.renditionIdentity(video.getFormat(it))
            }
        ) video.upgradeWindow = priorWindow
        if (startup && previous.second.startupWindowUs != C.TIME_UNSET &&
            period.positionInWindowUs + p.playbackPositionUs in 0L until (YlAdaptiveVodReserve.MANAGED_RETRY.ms + 1_000L) * 1_000L
        ) video.startupWindowUs = period.positionInWindowUs
    }

    override fun getAllocator(playerId: PlayerId): Allocator = allocator

    // Media3 asks whether to load the next Period before its first
    // selection. Keep the low reserve across that gap only for a matching
    // adjacent tier. Once selected, the actual requests take precedence.
    private fun carryLowReserve(p: LoadControl.Parameters): Boolean {
        val video = loadingVideo?.second ?: return false
        val previous = video.precedingQuality ?: return false
        if (!fastRetryHeadroom || p.playbackPositionUs >= 0 || p.rebuffering ||
            video.selectionReason != C.SELECTION_REASON_UNKNOWN ||
            video.length() != 2 || video.trackGroup.length != 2) return false
        val low = video.getFormat(1)
        return low.bitrate in 1 until video.getFormat(0).bitrate &&
            YlVideoSelectionPolicy.renditionIdentity(low) == previous
    }

    override fun shouldContinueLoading(parameters: LoadControl.Parameters): Boolean {
        val bufferedMs = parameters.bufferedDurationUs / 1_000
        val profile = currentProfile
        val vod = isOnDemandPeriod(parameters)
        val initial = initialFill
        val video = loadingVideo?.second
        if (initial != null && video != null) {
            // Preparation can be paused until the first ready callback.
            // Once playback has begun, a pause ends the startup policy.
            if (!vod || parameters.rebuffering || parameters.playbackSpeed != 1f ||
                video.selectedIndex !in 0 until (video.length() - 1) ||
                (!parameters.playWhenReady && (initial.started || bufferedMs >= profile.maxBufferMs))
            ) {
                initialFill = null
            } else if (parameters.playWhenReady) {
                when (initial.update(bufferedMs, profile, SystemClock.elapsedRealtime(), fastRetryHeadroom,
                    period.positionInWindowUs + parameters.playbackPositionUs)) {
                    InitialFill.State.HOLD -> return false
                    InitialFill.State.FINISHED -> initialFill = null
                    InitialFill.State.LOADING -> Unit
                }
            }
        }
        val reserve = if (vod && lowestRenditionOnly && parameters.playbackSpeed == 1f) {
            lowestReserve(parameters, bufferedMs, profile.maxBufferMs)
        } else {
            resetLowestRecovery()
            when {
                !vod || adaptiveVideo != true -> YlAdaptiveVodReserve.NONE
                parameters.playbackSpeed == 1f && parameters.playWhenReady && coordinateHlsLowest -> {
                    val pace = video?.upgradeWindow?.paceHls(parameters.playbackPositionUs, bufferedMs,
                        profile.maxBufferMs, parameters.rebuffering)
                    if (pace == true) YlAdaptiveVodReserve.HLS_RESTART else YlAdaptiveVodReserve.MANAGED_LOWEST
                }
                // The queue still contains both ABR candidates, but every
                // request in this Period is already at the bottom tier.
                // Use the bounded low reserve for loading only, never for
                // the start threshold or the upgrade decision.
                parameters.playbackSpeed == 1f && parameters.playWhenReady &&
                    window.firstPeriodIndex != window.lastPeriodIndex &&
                    (coordinateDashLowest || carryLowReserve(parameters)) -> {
                    // During a burst, queuing the entire weak-link reserve
                    // before the upgrade can be confirmed delays visible HD.
                    // Keep queued media and the normal retry headroom.
                    if (!parameters.rebuffering && video?.upgradeWindow?.confirmingDashUpgrade == true)
                        adaptiveVodReserve else YlAdaptiveVodReserve.MANAGED_LOWEST
                }
                else -> adaptiveVodReserve
            }
        }
        return shouldContinueLoading(bufferedMs, allocator.totalBytesAllocated, profile,
            if (vod) parameters.playbackSpeed else 1f, reserve, fastRetryHeadroom,
        )
    }

    // A host cap can flush both video and audio. Pause speculative
    // high-tier requests after the initial fill, once per playback.
    // Do not renew this pause on DASH lookahead or later tier changes.
    private class InitialFill {
        private var startMs = C.TIME_UNSET
        private var fullMs = C.TIME_UNSET
        private var primed = false
        private var draining = false
        val started: Boolean get() = startMs != C.TIME_UNSET

        enum class State { LOADING, HOLD, FINISHED }

        fun update(bufferedMs: Long, profile: YlBufferProfile, now: Long, legacyTv: Boolean, positionUs: Long): State {
            val retryMs = YlAdaptiveVodReserve.MANAGED_RETRY.ms
            val normal = profile.maxBufferMs
            if (startMs == C.TIME_UNSET) startMs = now
            // A fast start can spend the extra retry window on speculative
            // high video. Let the first second play before ending that burst:
            // stopping too early makes us refill again on a slower link.
            val enough = legacyTv && positionUs >= retryMs * 500L && bufferedMs >= normal - retryMs / 2
            if (fullMs == C.TIME_UNSET) {
                if (now - startMs > retryMs || normal < profile.minBufferMs + 2 * retryMs) return State.FINISHED
                if (!enough && bufferedMs < normal) return State.LOADING
                fullMs = now
            }
            if (enough) draining = true
            if (draining) {
                return if (now - fullMs < retryMs && bufferedMs >= normal - retryMs) State.HOLD else State.FINISHED
            }
            // The top-up deadline is measured from the first full queue.
            val rapidTvFill = legacyTv && fullMs - startMs <= retryMs / 2
            if (rapidTvFill && !primed) {
                if (bufferedMs < normal + retryMs && now - fullMs < retryMs / 2) return State.LOADING
                primed = true
            }
            val drainMs = if (rapidTvFill) 3 * retryMs / 4 else retryMs / 2
            val target = if (rapidTvFill) normal + retryMs else normal
            return if (now - fullMs < retryMs && bufferedMs >= target - drainMs) State.HOLD else State.FINISHED
        }
    }

    private fun resetLowestRecovery() {
        refillStartedMs = C.TIME_UNSET
        thinLowestSinceMs = C.TIME_UNSET
        filledLowestReserve = false
        recoveringLowest = false
        belowNormalAtMs = C.TIME_UNSET
        fastRefill = false
    }

    // A change back to adaptive playback can discard the entire low queue.
    // After starvation, keep both retry windows while delivery is weak. If
    // the queue grows by a retry window in half that time during playout,
    // let that extra window drain before requesting the next segment.
    // Topping it up on each playback tick would keep a redundant queue
    // until the next switch back to automatic playback.
    private fun lowestReserve(parameters: LoadControl.Parameters, bufferedMs: Long, normalMs: Int): YlAdaptiveVodReserve {
        val full = YlAdaptiveVodReserve.MANAGED_LOWEST
        val retry = YlAdaptiveVodReserve.MANAGED_RETRY
        // Loading reports the next load position, which can include an
        // unfinished segment. Allow a second for that tail. Freeze this
        // observation at stall onset so the wait cannot qualify itself.
        if (!parameters.playWhenReady || (!parameters.rebuffering && bufferedMs >= retry.ms + 1_000)) {
            thinLowestSinceMs = C.TIME_UNSET
        } else if (!parameters.rebuffering && thinLowestSinceMs == C.TIME_UNSET) {
            thinLowestSinceMs = SystemClock.elapsedRealtime()
        }
        if (parameters.rebuffering || !parameters.playWhenReady) {
            belowNormalAtMs = C.TIME_UNSET
            fastRefill = false
            return full
        }
        if (bufferedMs >= max(normalMs, 2 * retry.ms)) filledLowestReserve = true
        if (!recoveringLowest) return full
        if (bufferedMs < normalMs) {
            belowNormalAtMs = SystemClock.elapsedRealtime()
            fastRefill = false
        } else if (belowNormalAtMs != C.TIME_UNSET && bufferedMs >= normalMs + retry.ms) {
            fastRefill = SystemClock.elapsedRealtime() - belowNormalAtMs in 0L..(retry.ms / 2L)
            belowNormalAtMs = C.TIME_UNSET
        }
        return if (fastRefill) YlAdaptiveVodReserve.NONE else full
    }

    internal fun managedStaticVod(timeline: Timeline, id: MediaPeriodId): Boolean =
        adaptiveVodReserve == YlAdaptiveVodReserve.MANAGED_RETRY && !explicitMinBuffer && isOnDemandPeriod(timeline, id)

    private fun isOnDemandPeriod(parameters: LoadControl.Parameters) =
        isOnDemandPeriod(parameters.timeline, parameters.mediaPeriodId)

    private fun isOnDemandPeriod(timeline: Timeline, id: MediaPeriodId): Boolean {
        if (id.isAd || timeline.isEmpty) return false
        val index = timeline.getIndexOfPeriod(id.periodUid)
        if (index == C.INDEX_UNSET) return false
        timeline.getPeriod(index, period, false)
        timeline.getWindow(period.windowIndex, window, 0L)
        return window.isStaticVod
    }

    // A disconnect can freeze the queue just below the retry reserve.
    // Do not release it on a falling time threshold alone. A new sample,
    // a full retry window of media or the absolute deadline ends the hold.
    private fun refillStalled(p: LoadControl.Parameters, elapsed: Long, retryMs: Int): Boolean {
        if (refillStartedMs != p.lastRebufferRealtimeMs || refillPositionUs != p.bufferedDurationUs) {
            refillStartedMs = p.lastRebufferRealtimeMs
            refillPositionUs = p.bufferedDurationUs
            refillChangedMs = elapsed
            return false
        }
        return elapsed >= retryMs && elapsed < 2 * retryMs &&
            elapsed - refillChangedMs >= retryMs / 4 && refillPositionUs < retryMs * 1_000L
    }

    // In automatic mode Media3 keeps the full selection even after it
    // exhausts the ladder. Do not restart a slow refill on just one
    // second of media when there is no cheaper next segment to fetch.
    private fun needsAdaptiveRefill(p: LoadControl.Parameters): Boolean {
        if (!fastRetryHeadroom || !p.rebuffering || !p.playWhenReady || p.playbackSpeed != 1f ||
            p.lastRebufferRealtimeMs == C.TIME_UNSET || !managedStaticVod(p.timeline, p.mediaPeriodId)
        ) return false
        // The loading tier may belong to the next Period. Its reserve
        // cannot tell us when the current Period will finish draining.
        if (window.firstPeriodIndex != window.lastPeriodIndex) return false
        val video = loadingVideo?.second ?: return false
        val last = video.length() - 1
        if (last < 1 || video.selectedIndex != last || video.selectionReason == C.SELECTION_REASON_UNKNOWN) return false
        // AdaptiveTrackSelection sorts tracks in descending bitrate order.
        val lowest = video.getFormat(last).bitrate
        if (lowest <= 0 || video.getFormat(0).bitrate <= lowest) return false
        val retryMs = YlAdaptiveVodReserve.MANAGED_RETRY.ms.toLong()
        val elapsed = SystemClock.elapsedRealtime() - p.lastRebufferRealtimeMs
        if (elapsed < retryMs / 2) return false
        // Decay the extra reserve after one retry window. The original
        // stall time bounds the wait, including across DASH lookahead.
        return p.bufferedDurationUs < min(retryMs, 2 * retryMs - elapsed) * 1_000L
    }

    override fun shouldStartPlayback(parameters: LoadControl.Parameters): Boolean {
        val bytes = allocator.totalBytesAllocated
        val profile = currentProfile
        val ready = shouldStartPlayback(
            bufferedMs = parameters.bufferedDurationUs / 1_000,
            playbackSpeed = parameters.playbackSpeed,
            rebuffering = parameters.rebuffering,
            profile = profile,
            allocatedBytes = bytes,
        )
        if (lowestRenditionOnly && parameters.rebuffering && parameters.playWhenReady &&
            parameters.playbackSpeed == 1f && parameters.lastRebufferRealtimeMs != C.TIME_UNSET &&
            isOnDemandPeriod(parameters)
        ) {
            // A fast first fragment says little about sustained delivery at
            // the lowest bitrate. Prime two retry windows after a queue flush,
            // or one on a later underrun. Bound the wait from the stall itself.
            val switching = videoSwitchMs != C.TIME_UNSET &&
                parameters.lastRebufferRealtimeMs - videoSwitchMs in 0L..100L
            val elapsed = SystemClock.elapsedRealtime() - parameters.lastRebufferRealtimeMs
            if (bytes < profile.targetBufferBytes && elapsed >= 0) {
                val retryMs = YlAdaptiveVodReserve.MANAGED_RETRY.ms
                val depleted = thinLowestSinceMs != C.TIME_UNSET &&
                    parameters.lastRebufferRealtimeMs - thinLowestSinceMs >= retryMs
                // After a real underrun, the single-Period TV queue can
                // drain again without ever reaching the normal target.
                val singleTv = fastRetryHeadroom && window.firstPeriodIndex == window.lastPeriodIndex
                val repeat = singleTv && recoveringLowest
                // Lookahead can change the loading Period during a DASH
                // underrun. Only extend its first refill on a real network
                // interruption near the original stall, never a track flush.
                val lost = connectionLostMs
                val interrupted = fastRetryHeadroom && lost != C.TIME_UNSET &&
                    parameters.lastRebufferRealtimeMs - lost in -retryMs.toLong()..retryMs.toLong()
                if (!switching && depleted && (filledLowestReserve || repeat) &&
                    refillStalled(parameters, elapsed, retryMs)
                ) return false
                // After a flush, a three-second queue already covers one retry
                // window and another second of playback. After proven playout,
                // let the extra reserve decay over the last half second of a
                // retry window. The normal minimum remains mandatory.
                val reserveMs = when {
                    switching && elapsed < 1_000L -> 2 * retryMs
                    switching && elapsed < 1_500L -> retryMs + 1_000
                    switching -> 0
                    // A sustained drain followed by a slow first refill
                    // cannot cover another retry at the normal start target.
                    // Rebuild the lowest-tier reserve once, allowing up to
                    // three retry windows from the original underrun. Faster
                    // delivery and subsequent stalls bypass this extra wait.
                    // After two retry windows, a recovery averaging at
                    // least 3/4 of playout can use three quarters of the
                    // normal reserve. Count only jointly playable media.
                    interrupted && !recoveringLowest && elapsed >= 2L * retryMs && elapsed < 3L * retryMs &&
                        parameters.bufferedDurationUs >= elapsed * 750L ->
                        3 * YlAdaptiveVodReserve.MANAGED_LOWEST.ms / 4
                    (singleTv && depleted || interrupted) && !recoveringLowest && elapsed >= retryMs / 2 &&
                        elapsed < 3L * retryMs && parameters.bufferedDurationUs < elapsed * 1_250L ->
                        YlAdaptiveVodReserve.MANAGED_LOWEST.ms
                    repeat && elapsed in retryMs.toLong() until 2L * retryMs ->
                        min(retryMs, (2L * retryMs - elapsed).toInt() + 1_000)
                    // Once a retry window has elapsed, trade additional
                    // waiting for playable media. Do not renew the longer
                    // reserve on every underrun of the same drained queue.
                    depleted && !filledLowestReserve && !recoveringLowest &&
                        elapsed >= retryMs / 2 && elapsed < retryMs + 1_500 ->
                        retryMs + 1_000 - (elapsed.toInt() - retryMs).coerceAtLeast(0)
                    depleted && filledLowestReserve && elapsed >= retryMs ->
                        retryMs - 500 - (elapsed - retryMs).coerceAtMost(500L).toInt()
                    elapsed >= 3_000L -> 0
                    depleted || !filledLowestReserve -> if (elapsed < retryMs) retryMs else retryMs - 500
                    else -> retryMs - 2 * (elapsed.toInt() - (retryMs - 500)).coerceIn(0, 500)
                }
                if (parameters.bufferedDurationUs < min(profile.maxBufferMs, reserveMs) * 1_000L) return false
            }
            if (ready) {
                resetLowestRecovery()
                recoveringLowest = !switching
            }
            if (ready || !switching) videoSwitchMs = C.TIME_UNSET
            return ready
        }
        resetLowestRecovery()
        if (videoSwitchMs == C.TIME_UNSET) {
            return ready && (bytes >= profile.targetBufferBytes || !needsAdaptiveRefill(parameters))
        }
        // Only the immediate underrun belongs to this switch. Require half a
        // second of playable media refilled at least 25% faster than playout.
        val elapsedMs = SystemClock.elapsedRealtime() - videoSwitchMs
        if (ready || !parameters.rebuffering || !parameters.playWhenReady || parameters.playbackSpeed != 1f ||
            parameters.lastRebufferRealtimeMs - videoSwitchMs !in 0L..100L || elapsedMs !in 0L..500L ||
            !isOnDemandPeriod(parameters)
        ) {
            videoSwitchMs = C.TIME_UNSET
            return ready
        }
        if (parameters.bufferedDurationUs < max(500_000L, elapsedMs * 1_250L)) return false
        videoSwitchMs = C.TIME_UNSET
        return true
    }

    // Renderer reselection can reuse a recent sync sample instead of reopening the input.
    override fun getBackBufferDurationUs(playerId: PlayerId): Long = backBufferDurationUs

    override fun retainBackBufferFromKeyframe(playerId: PlayerId): Boolean = false

    override fun onStopped(playerId: PlayerId) {
        adaptiveVideo = null
        initialFill = InitialFill()
        loadingVideo = null
        lowestRenditionOnly = false
        coordinateLowest = false
        connectionLostMs = C.TIME_UNSET
        resetLowestRecovery()
        videoSwitchMs = C.TIME_UNSET
        allocator.reset()
    }

    override fun onReleased(playerId: PlayerId) {
        onStopped(playerId)
    }

    private fun applyProfile(profile: YlBufferProfile) {
        currentProfile = profile
        allocator.setTargetBufferSize(profile.targetBufferBytes)
    }
}
