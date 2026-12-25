package dev.ylplayer.yl_player_android

import android.os.SystemClock
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.Timeline
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.LoadControl
import androidx.media3.exoplayer.analytics.PlayerId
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
        val extraMs = 2 * windowMs * (speed - 1)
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
) : LoadControl {
    private val allocator = DefaultAllocator(true, C.DEFAULT_BUFFER_SEGMENT_SIZE)
    // LoadControl callbacks own these scratch objects on the playback thread.
    private val period = Timeline.Period()
    private val window = Timeline.Window()
    private var adaptiveVideo: Boolean? = null
    private var lowestRenditionOnly = false
    private var filledLowestReserve = false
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
        // A host cap can turn an adaptive selection into a single track. Use
        // the current Period's full group, including on DASH lookahead.
        lowestRenditionOnly = adaptiveVodReserve == YlAdaptiveVodReserve.MANAGED_RETRY &&
            !explicitMinBuffer && video?.onlyLowestRendition() == true
        if (!lowestRenditionOnly) filledLowestReserve = false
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

    override fun getAllocator(playerId: PlayerId): Allocator = allocator

    override fun shouldContinueLoading(parameters: LoadControl.Parameters): Boolean {
        val bufferedMs = parameters.bufferedDurationUs / 1_000
        val profile = currentProfile
        val vod = isOnDemandPeriod(parameters)
        val reserve = when {
            !vod -> YlAdaptiveVodReserve.NONE
            adaptiveVideo == true -> adaptiveVodReserve
            lowestRenditionOnly && parameters.playbackSpeed == 1f -> YlAdaptiveVodReserve.MANAGED_LOWEST
            else -> YlAdaptiveVodReserve.NONE
        }
        // The switch target alone does not prove sustainable delivery. Only
        // shorten the next stall after filling the normal playout buffer,
        // excluding the extra retry reserve. This may span DASH Periods.
        if (reserve != YlAdaptiveVodReserve.MANAGED_LOWEST) {
            filledLowestReserve = false
        } else if (!parameters.rebuffering && parameters.playWhenReady &&
            bufferedMs >= max(profile.maxBufferMs, 2 * YlAdaptiveVodReserve.MANAGED_RETRY.ms)
        ) {
            filledLowestReserve = true
        }
        return shouldContinueLoading(bufferedMs, allocator.totalBytesAllocated, profile,
            if (vod) parameters.playbackSpeed else 1f, reserve,
        )
    }

    private fun isOnDemandPeriod(parameters: LoadControl.Parameters): Boolean {
        if (parameters.mediaPeriodId.isAd || parameters.timeline.isEmpty) return false
        val index = parameters.timeline.getIndexOfPeriod(parameters.mediaPeriodId.periodUid)
        if (index == C.INDEX_UNSET) return false
        parameters.timeline.getPeriod(index, period, false)
        parameters.timeline.getWindow(period.windowIndex, window, 0L)
        return window.isStaticVod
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
                // Without proven headroom keep the full wait. Otherwise,
                // after one retry window trade 250 ms of additional waiting
                // for 500 ms less reserve. Normal readiness still applies.
                val reserveMs = when {
                    switching -> if (elapsed < 1_500L) 2 * retryMs else 0
                    elapsed >= 3_000L -> 0
                    !filledLowestReserve || elapsed <= retryMs -> retryMs
                    else -> max(0, retryMs - 2 * (elapsed.toInt() - retryMs))
                }
                if (parameters.bufferedDurationUs < min(profile.maxBufferMs, reserveMs) * 1_000L) return false
            }
            if (ready) filledLowestReserve = false
            if (ready || !switching) videoSwitchMs = C.TIME_UNSET
            return ready
        }
        filledLowestReserve = false
        if (videoSwitchMs == C.TIME_UNSET) return ready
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
        lowestRenditionOnly = false
        filledLowestReserve = false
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
