@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package dev.ylplayer.yl_player_android

import android.content.Context
import android.hardware.display.DisplayManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Tracks
import androidx.media3.common.Timeline
import androidx.media3.common.VideoSize
import androidx.media3.exoplayer.AbstractConcatenatedTimeline
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.hls.HlsManifest
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.source.BehindLiveWindowException
import androidx.media3.exoplayer.upstream.BandwidthMeter
import androidx.media3.exoplayer.video.VideoFrameMetadataListener
import androidx.media3.exoplayer.upstream.DefaultBandwidthMeter
import dev.ylplayer.yl_player_android.pigeon.*
import android.view.Display
import android.view.Surface
import kotlin.math.max
import kotlin.math.roundToInt

private val miTvPausedSeekDecoders = setOf(
    "OMX.MS.AVC.Decoder", "OMX.MS.HEVC.Decoder", "OMX.MS.VP9.Decoder", "OMX.MS.AV1.Decoder",
)

// Only builds verified with the managed outage and oscillation profiles.
// Decoder qualification is separate from adaptive loading.
private val coordinatedVodFirmwares = setOf(
    YlAndroidDecodeProfiles.FIRMWARE,
    "HONOR/STF-AL00/HWSTF:9/HUAWEISTF-AL00/9.1.0.225C00:user/release-keys",
    LOCAL_HDR_FIRMWARE,
)

// Keep the paired loaders and the handoff of already buffered media under
// one switch. Qualifying a phone here does not enable TV renderer workarounds.
internal fun coordinateManagedVod(
    legacyMiTv: Boolean,
    fingerprint: String?,
    reserve: YlAdaptiveVodReserve,
    explicitMinimum: Boolean,
): Boolean = !explicitMinimum && reserve == YlAdaptiveVodReserve.MANAGED_RETRY &&
    (legacyMiTv || fingerprint in coordinatedVodFirmwares)

// On this TV, enabling tunneling when the public Surface arrives can
// discard the prepared HLS queues and request both first segments again.
// Keep the existing renderer mode for confirmed adaptive VOD only.
internal fun keepPreparedHlsRenderers(
    profile: YlAndroidDeviceProfile,
    model: String?,
    networkHls: Boolean,
    reserve: YlAdaptiveVodReserve,
    variants: Int,
    timeline: Timeline,
): Boolean = networkHls && reserve == YlAdaptiveVodReserve.MANAGED_RETRY &&
    profile.isTelevision && profile.signals.apiLevel == 28 && model == "MiTV-MTTP0" &&
    variants > 1 && timeline.windowCount == 1 && timeline.getWindow(0, Timeline.Window(), 0L).isStaticVod

internal class YlStaticVodMeter(
    private val shared: BandwidthMeter,
    val vod: DefaultBandwidthMeter,
    private val dash: Boolean = false,
    private val startup: YlHlsStartupBandwidth? = null,
) : BandwidthMeter by shared {
    // A .m3u8 URL alone cannot distinguish live from VOD. The application
    // looper receives timelines while track selection reads on the playback thread.
    @Volatile private var staticVod = false

    @Volatile var playbackSpeed = 1f

    fun update(timeline: Timeline) {
        staticVod = timeline.windowCount == 1 && timeline.getWindow(0, Timeline.Window(), 0L).isStaticVod
    }

    fun estimate(sharedEstimate: Long): Long {
        val speed = playbackSpeed
        if (!staticVod || (dash && speed < 1f)) return sharedEstimate
        val current = vod.bitrateEstimate
        return if (speed == 1f && startup != null) startup.estimate(current) else current
    }

    override fun getBitrateEstimate(): Long = estimate(shared.bitrateEstimate)
}

internal fun lowLatencyHlsMeter(
    context: Context,
    sourceClass: YlSourceClass,
    intent: AndroidStreamIntent,
    bufferMode: String,
): DefaultBandwidthMeter? {
    // HLS_LIVE also classifies HLS VOD. Keep the shared meter for live and other modes.
    if (sourceClass != YlSourceClass.HLS_LIVE || intent != AndroidStreamIntent.ON_DEMAND ||
        bufferMode != "lowLatency") return null
    return createVodMeter(context)
}

private fun createVodMeter(context: Context): DefaultBandwidthMeter {
    // Media3 weights a transfer by sqrt(bytes). With a short buffer,
    // let a slow 64 KiB sample reach the median before several more segments
    // are requested. A small playlist or audio sample alone cannot do that.
    return DefaultBandwidthMeter.Builder(context).setSlidingWindowMaxWeight(512).build()
}

internal class YlMedia3Core(
    private val context: Context,
    private val identity: YlSessionIdentity,
    private val source: AndroidSourceMessage,
    private val loadOptions: AndroidLoadOptionsMessage,
    private val configuration: PlayerConfiguration,
    private val handler: Handler,
    private val videoOutput: YlEngineVideoOutput,
    private val emit: (YlEngineEvent) -> Unit,
    private val rtmpRecovery: YlRtmpRecovery = YlRtmpRecovery(),
    private val resetDecoderGate: () -> Unit = {},
    private val protectedDrm: androidx.media3.exoplayer.drm.DrmSessionManager? = null,
    // Nullable internal factory seam: codec admission below remains authoritative.
    private val networkBytes: YlNetworkByteCounter? = if (source.kind == AndroidSourceKind.NETWORK) YlNetworkByteCounter() else null,
    private val renderersFactoryOverride: ((Context, YlVideoOutputObserver) -> YlOutputRenderersFactory)? = null,
    private val speedDiagnostics: YlPlaybackSpeedDiagnostics = YlPlaybackSpeedDiagnostics(),
) : Player.Listener, AnalyticsListener {
    // Entire class, including construction, lives on the owned engine application Looper.
    private val acknowledgement = YlMedia3Acknowledgement()
    private var lastFailure: YlFailureKind? = null
    private var lastFailureCause: Throwable? = null
    private val lifecycle = YlLifecycleCoordinator()
    private val deviceProfile = YlAndroidDeviceProfile.collect(context)
    @Volatile private var videoLimitRevision = 0L
    private var videoSelection = YlFixedVideoState()
    private val decoderPolicy = if (protectedDrm != null) AndroidDecoderPolicy.HARDWARE_REQUIRED else AndroidDecoderPolicy.valueOf(configuration.decoderPolicy)
    private val decoderEvidence = YlDecoderEvidenceProvider.collect()
    private val protectedSelector = if (protectedDrm != null) YlProtectedCodecSelector(evidence = decoderEvidence) else null
    private val rtmp = YlRtmpSourcePolicy.isRtmp(source)
    @Volatile var mediaEpoch = 0L; private set
    private var rtmpBackoff: Runnable? = null
    private var rtmpBackoffTicket: Runnable? = null
    private var rtmpBackoffDueMs = 0L
    private var rtmpBackoffRemainingMs = 0L
    private var rtmpPendingFailure: YlRtmpException? = null
    private val rtmpRecoveryPending get() = rtmpPendingFailure != null || rtmpBackoff != null
    private val managedNetwork = source.networkPolicy?.kind == AndroidNetworkPolicyKind.MANAGED
    private var inspectingDecoder = false
    private val dashDecoderSizing = YlDashDecoderSizing.forDevice(deviceProfile)
    private val dashAudio = source.format == AndroidMediaFormat.DASH ||
        source.locator.substringBefore('?').substringBefore('#').lowercase().endsWith(".mpd")
    private val sourceClass = YlPlaybackPolicy.classifySource(source.kind.name.lowercase(),
        rtmp || source.intent == AndroidStreamIntent.LIVE, formatHint(source.format), source.locator)
    private val legacyMiTv = deviceProfile.isTelevision && Build.MODEL == "MiTV-MTTP0" &&
        deviceProfile.signals.apiLevel == 28
    private val useMiTvPlatformRate = legacyMiTv && protectedDrm == null && !dashAudio &&
        source.intent != AndroidStreamIntent.LIVE && source.format != AndroidMediaFormat.HLS &&
        !source.locator.substringBefore('?').substringBefore('#').endsWith(".m3u8", ignoreCase = true) &&
        (sourceClass == YlSourceClass.LOCAL || sourceClass == YlSourceClass.NETWORK_VOD)
    private val hlsMeter = lowLatencyHlsMeter(context, sourceClass, source.intent, configuration.bufferMode)
    private val reserve = adaptiveVodReserve(
        sourceClass, source.intent, dashAudio, configuration.bufferRequest(), managedNetwork, protectedDrm != null,
    )
    private val coordinatedVod = coordinateManagedVod(
        legacyMiTv, Build.FINGERPRINT, reserve, configuration.minBufferMs != null,
    )
    // A stale shared estimate can cost several video
    // segments across a DASH Period boundary. Observe transfers from startup
    // but use the short window for confirmed DASH VOD at 1x or faster.
    private val staticVodMeter = if ((sourceClass == YlSourceClass.HLS_LIVE &&
        source.intent == AndroidStreamIntent.AUTOMATIC && reserve != YlAdaptiveVodReserve.NONE) ||
        (dashAudio && coordinatedVod)) {
        val vod = createVodMeter(context)
        val startup = if (coordinatedVod && !dashAudio) {
            YlHlsStartupBandwidth(vod).also { vod.addEventListener(handler, it) }
        } else null
        YlStaticVodMeter(DefaultBandwidthMeter.getSingletonInstance(context), vod,
            dash = dashAudio, startup = startup)
    } else null
    private val loadControl = YlAdaptiveLoadControl(
        YlPlaybackPolicy.effectiveBufferProfile(
            deviceProfile.tier,
            YlSourceClass.NETWORK_VOD,
            configuration.bufferRequest(),
            memoryClassMb = deviceProfile.signals.memoryClassMb,
        ),
        backBufferDurationUs = if (useMiTvPlatformRate) 2_000_000L else 0L,
        adaptiveVodReserve = reserve,
        explicitMinBuffer = configuration.minBufferMs != null,
        fastRetryHeadroom = coordinatedVod,
        hls = sourceClass == YlSourceClass.HLS_LIVE && !dashAudio,
    )
    private val trackSelector = YlFixedVideoTrackSelector(context, loadControl)
    private val sourceFactory = YlMediaSourceFactory(source, configuration.network, protectedDrm, networkBytes, dashDecoderSizing) { retry ->
        val occurredAtMs = SystemClock.elapsedRealtime()
        if (coordinatedVod && retry.failure.kind == YlFailureKind.NETWORK_CONNECTION_LOST) {
            loadControl.onConnectionLost(occurredAtMs)
        }
        handler.post { if (!disposed && !stopped) recordRetry(retry.index, retry.delayMs, occurredAtMs, retry.failure) }
    }.also { trackSelector.isDashGapGroup = it::isDashGapGroup }
    @Volatile private var wantsDashPlayback = false
    private lateinit var exoPlayer: ExoPlayer
    private var audioIntent: YlAudioIntent? = null
    private val dashVideoFamily = if (dashAudio && protectedDrm == null) YlDashVideoFamilyPolicy() else null
    private val liveCatchUp = YlLiveCatchUpPolicy()
    private val rtmpLiveMode = YlRtmpLiveModePolicy()
    private val httpFlvResume = YlHttpFlvResumePolicy()
    private var liveMode: AndroidLivePlaybackMode? = null
    private var liveModeRequestId: Long? = null
    private fun livePlaybackState(live: Boolean): AndroidLivePlaybackStateMessage? {
        if (!live || source.intent == AndroidStreamIntent.ON_DEMAND ||
            loadOptions.bufferStrategy.kind == AndroidBufferKind.BOUNDED || protectedDrm != null ||
            sourceClass !in listOf(YlSourceClass.HLS_LIVE, YlSourceClass.HTTP_FLV_LIVE) && !rtmp) return null
        if (liveMode == null) {
            liveMode = if (configuration.bufferMode == "lowLatency") AndroidLivePlaybackMode.LOW_LATENCY else AndroidLivePlaybackMode.SMOOTH_PLAYBACK
            loadControl.updateRuntimeProfile(profileForLiveMode(checkNotNull(liveMode)))
        }
        return AndroidLivePlaybackStateMessage(checkNotNull(liveMode), AndroidLivePlaybackMode.entries, liveModeRequestId)
    }
    private fun profileForLiveMode(mode: AndroidLivePlaybackMode) = YlPlaybackPolicy.effectiveBufferProfile(
        deviceProfile.tier, sourceClass, configuration.bufferRequest().copy(
            mode = if (mode == AndroidLivePlaybackMode.LOW_LATENCY) "lowLatency" else "stable"),
        memoryClassMb = deviceProfile.signals.memoryClassMb)
    fun setLivePlaybackMode(mode: AndroidLivePlaybackMode, requestId: Long): AndroidLivePlaybackStateMessage {
        val previous = livePlaybackState(timeline().isLive) ?: throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)
        if (!active || stopped || disposed || status == "error") throw YlBoundaryException(YlFailureKind.SESSION_STALE)
        val target = profileForLiveMode(mode)
        // A pending retry already opens a fresh stream. Preserve its delay and budget.
        val flushRtmp = rtmp && !rtmpRecoveryPending &&
            mode == AndroidLivePlaybackMode.LOW_LATENCY && previous.mode != mode
        // A paused mode change commits policy only. Its backlog is flushed on
        // next demand, never by secretly resuming output during this command.
        if (flushRtmp && !rtmpPaused()) {
            if (!rtmpRecovery.reserveLiveRefresh()) throw YlBoundaryException(YlFailureKind.RESOURCE_EXHAUSTED)
            recordRetry(rtmpRecovery.attempts, 0, SystemClock.elapsedRealtime())
            restartFlvEpoch()
            ensureHealthy()
        } else if (flushRtmp) rtmpLiveMode.paused()
        // Restore explicit user speed before changing policy. No seek/reconnect/play here.
        exoPlayer.setPlaybackSpeed(requestedPlaybackSpeed)
        loadControl.updateRuntimeProfile(target)
        liveMode = mode
        liveModeRequestId = requestId
        // An expired smooth-mode playhead can be several segments outside
        // the window. Check after committing the policy, before the next
        // periodic health sample. Keep the normal seek cooldown and intent.
        if (mode != previous.mode && mode == AndroidLivePlaybackMode.LOW_LATENCY &&
            legacyMiTv && isNetworkHls && exoPlayer.isPlaying && exoPlayer.currentPosition < 0) {
            val generation = sourceGeneration
            handler.post {
                if (!disposed && active && !stopped && generation == sourceGeneration &&
                    liveModeRequestId == requestId && liveMode == mode && exoPlayer.isPlaying &&
                    exoPlayer.currentPosition < 0 && !exoPlayer.isPlayingAd) {
                    maybeEvaluateHealth(liveModeChanged = true)
                }
            }
        }
        return previous.copy(mode = mode, committedRequestId = requestId)
    }
    private var isHls = source.format == AndroidMediaFormat.HLS
    private val isNetworkHls get() = isHls && source.kind == AndroidSourceKind.NETWORK
    private var sourceIsLive = false
    private var stopped = false
    private var resetting = false
    private var disposed = false
    private var status = "idle"
    private var metricsCollector = YlMetricsCollector()
    private var hasBeenReady = false
    private var hasPlayed = false
    private var playingChangeSequence = 0L
    private var rebufferCount = 0
    private var bufferingStartedAtMs: Long? = null
    private var rebufferDurationMs = 0L
    private var reconnectCount = 0
    private var managedWindowRecoveries = 0
    private var droppedVideoFrames = 0
    private var audioUnderruns = 0
    private var decoderName: String? = null
    private var decoderAttemptStartedAtMs = Long.MAX_VALUE
    private val prewarmDash = dashVideoFamily != null && deviceProfile.tier != YlDeviceTier.CONSTRAINED
    private var hostQualityConstraint = AndroidQualityConstraint()
    private var adaptiveBitrateCeiling: Int? = null
    private var memoryBitrateCeiling: Int? = null
    private var rebufferBitrateCeiling: Int? = null
    private var decoderRetryCount = 0
    private var adaptiveDowngradeCount = 0
    private var selectedVideoBitrate: Int? = null
    private var availableVideoBitrates: List<Int> = emptyList()
    private var surfaceRebuildBaseline = 0
    @Volatile private var requestedPlaybackSpeed = 1f
    private val healthMonitor = YlPlaybackHealthMonitor()
    private var healthWindowStartedAtMs: Long? = null
    private val videoFrameCounter = YlVideoFrameCounter()
    private var healthWindowFrames = YlVideoFrameCounts()
    private var healthWindowDroppedFrames = 0
    private var healthWindowRebufferCount = 0
    private var healthWindowRebufferDurationMs = 0L
    private var lastHealthEvaluationMs = 0L
    private val focusGraceRunnable = Runnable {
        if (lifecycle.reduce(YlLifecycleEvent.FOCUS_GRACE_EXPIRED) == YlLifecycleAction.RELEASE_AND_SAVE) {
            releasePlaybackResources()
        }
    }
    private var currentError: YlFailureKind? = null
    private var active = false
    private var savedPositionMs = 0L
    private var resumeAtLiveEdge = false
    private var sourceGeneration = 0L
    private var firstFrameRendered = false
    private var preparingPublicDecoder = false
    private val initialPositionMs: Long get() = loadOptions.startPositionMs ?: 0L
    private val hlsOpening = if (legacyMiTv && protectedDrm == null && source.kind == AndroidSourceKind.NETWORK &&
        source.intent != AndroidStreamIntent.LIVE && configuration.maxBufferMs == null &&
        decoderPolicy != AndroidDecoderPolicy.HARDWARE_REQUIRED)
        YlMiTvHlsOpening() else null
    private val stallWatchdog = YlPlaybackStallWatchdog { delayMs, action ->
        handler.postDelayed(action, delayMs)
    }
    private var videoGeometry: AndroidVideoGeometryMessage? = null
    private var dashContentTracks: Tracks? = null
    private var dashVideoCatalog: YlDashVideoCatalog? = null
    private var videoCoverage: YlDashVideoCoverage? = null
    private var publishedVideoGeometry: AndroidVideoGeometryMessage? = null
    private val pendingVideoOutput = mutableMapOf<Any, YlRenderedVideo>()
    internal val outputObserver = YlVideoOutputObserver({ work -> handler.post { work() } }, ::onVideoOutput)
    private var audioTracks: List<AndroidTrackMessage> = emptyList()
    private var videoTracks: List<AndroidTrackMessage> = emptyList()
    private var adaptiveTracks: List<AndroidTrackMessage>? = null
    private var renderedPeriod: Any? = null
    private var renderedVideo: YlRenderedVideo? = null
    // The public position event interval can be longer than a DASH Period.
    // Schedule independently, and only while protected media is playing.
    private val keyLookahead = object : Runnable {
        override fun run() {
            val manager = protectedDrm as? YlMedia3DrmSessionManager ?: return
            if (disposed || !active || stopped || !exoPlayer.isPlaying || exoPlayer.isPlayingAd) return
            val timeline = exoPlayer.currentTimeline
            val current = exoPlayer.currentPeriodIndex
            if (current !in 0 until timeline.periodCount) return
            fun periodUid(index: Int): Any {
                val uid = timeline.getUidOfPeriod(index)
                return if (timeline is AbstractConcatenatedTimeline)
                    AbstractConcatenatedTimeline.getChildPeriodUidFromConcatenatedUid(uid) else uid
            }
            val rotation = manager.hasRotationVideo
            if (rotation) {
                val positionMs = exoPlayer.currentPosition - timeline.getPeriod(current, Timeline.Period()).positionInWindowMs
                val uid = if (timeline.periodCount == 1) null else periodUid(current)
                manager.prepareNextRotation(uid, positionMs, exoPlayer.playbackParameters.speed)
                handler.postDelayed(this, 500)
            }
            val next = current + 1
            if (next >= timeline.periodCount) return
            val period = timeline.getPeriod(next, Timeline.Period())
            if (period.windowIndex != exoPlayer.currentMediaItemIndex) return
            val remainingMs = (period.positionInWindowMs - exoPlayer.currentPosition) / exoPlayer.playbackParameters.speed
            if (remainingMs > 0 && remainingMs <= 4_000) {
                manager.prepareNextPeriod(periodUid(next))
            }
            if (!rotation) handler.postDelayed(this, (remainingMs.toLong() - 4_000).coerceIn(250, 1_000))
        }
    }

    private var subtitleTiming: YlSubtitleTiming? = null
    private var nextPositionTickMs = Long.MAX_VALUE

    private var replacementMs: Long? = null
    private var heldSample: YlSubtitleTiming? = null
    private var frameClock: YlSubtitleFrameClock? = null
    private var metadataListener: VideoFrameMetadataListener? = null

    fun hintSubtitleTiming(boundaryMs: Long?, continuous: Boolean, replacementMs: Long?) {
        if (disposed || stopped || configuration.positionEventIntervalMs != 50L) return
        heldSample = null
        this.replacementMs = replacementMs?.takeIf { localHdrView && nativePresentation && requestedPlaybackSpeed == 1f }
        if (this.replacementMs != null && frameClock == null) {
            val clock = YlSubtitleFrameClock()
            val listener = VideoFrameMetadataListener { pts, releaseNs, _, _ ->
                val ready = clock.frame(pts, releaseNs)
                if (ready != null) {
                    // The renderer can announce a picture well before the
                    // overlay is due. Its callback must respect the lead too.
                    val delay = YlSubtitleFrameClock.wakeDelayMs(releaseNs, System.nanoTime())
                    handler.postDelayed({ resumeSubtitleSample(ready) }, delay)
                }
            }
            frameClock = clock
            metadataListener = listener
            exoPlayer.setVideoFrameMetadataListener(listener)
        } else if (this.replacementMs == null) {
            metadataListener?.let { exoPlayer.clearVideoFrameMetadataListener(it) }
            frameClock = null
            metadataListener = null
        }
        subtitleTiming = YlSubtitleTiming(boundaryMs, continuous)
        advancePositionTick()
    }

    private fun positionDelayMs(publishedPositionMs: Long? = null): Long {
        val hint = subtitleTiming ?: return configuration.positionEventIntervalMs
        hint.fixedDelayMs?.let { return it }
        return hint.delayMs(exoPlayer.currentPosition, exoPlayer.playbackParameters.speed,
            exoPlayer.isPlaying, publishedPositionMs)
    }

    // A late hint or a speed change can advance the pending sample, never
    // postpone it. The callback still reads Media3's authoritative position.
    private fun advancePositionTick() {
        if (subtitleTiming == null || !active || disposed || stopped) return
        val delay = positionDelayMs()
        val due = SystemClock.uptimeMillis() + delay
        if (due >= nextPositionTickMs) return
        handler.removeCallbacks(positionTicker)
        nextPositionTickMs = due
        handler.postDelayed(positionTicker, delay)
    }

    private fun resumeSubtitleSample(ready: YlSubtitleTiming) {
        // Renderer and timeout race. Never consume a later cue's sample.
        if (heldSample !== ready || !active || stopped || disposed) return
        handler.removeCallbacks(positionTicker)
        positionTicker.run()
    }

    private fun replacementDelayMs(positionMs: Long): Long {
        heldSample = null
        val hint = subtitleTiming ?: return 0L
        val target = replacementMs ?: return 0L
        if (!nativePresentation || requestedPlaybackSpeed != 1f || !exoPlayer.isPlaying) return 0L
        val remaining = target - positionMs
        if (remaining !in 40L..80L) return 0L
        // Consume this deferral even if the media clock stalls. A new hint
        // is required before we can hold another tick.
        replacementMs = null
        val displayHz = context.getSystemService(DisplayManager::class.java)
            ?.getDisplay(Display.DEFAULT_DISPLAY)?.refreshRate
        val delay = frameClock?.delayMs(target, System.nanoTime(), hint, displayHz)
            ?: (remaining - 70L).coerceAtLeast(0L)
        if (delay > 0) heldSample = hint
        return delay
    }

    private val positionTicker = object : Runnable {
        override fun run() {
            if (!disposed && active && !stopped) {
                // Use one media position for both the decision and the tick.
                // A second clock read after diagnostics can cross the threshold.
                val sample = if (replacementMs != null) timeline() else null
                val hold = replacementDelayMs(sample?.positionMs ?: 0L)
                if (hold > 0L) {
                    nextPositionTickMs = SystemClock.uptimeMillis() + hold
                    handler.postDelayed(this, hold)
                    return
                }
                maybeEvaluateHealth()
                speedDiagnostics.record(YlPlaybackSpeedSample(
                    nowMs = SystemClock.elapsedRealtime(),
                    speed = exoPlayer.playbackParameters.speed,
                    playing = hasBeenReady && exoPlayer.playWhenReady &&
                        (status == "playing" || status == "ready" || status == "buffering"),
                    bufferedMediaMs = max(0L, exoPlayer.bufferedPosition - exoPlayer.currentPosition),
                    allocatedBytes = loadControl.allocatedBytes,
                    targetBytes = loadControl.targetBufferBytes,
                    tunnelingRequested = tunnelingEnabled,
                    rebufferCount = rebufferCount,
                    droppedFrames = droppedVideoFrames,
                    audioUnderruns = audioUnderruns,
                    mediaPositionMs = exoPlayer.currentPosition,
                    loading = exoPlayer.isLoading,
                    videoBitrate = selectedVideoBitrate,
                ))
                val publishedPositionMs = emitPositionDelta(sample)
                val delay = positionDelayMs(publishedPositionMs)
                nextPositionTickMs = SystemClock.uptimeMillis() + delay
                handler.postDelayed(this, delay)
            }
        }
    }

    fun initialize() {
        if (protectedDrm != null && (!videoOutput.isProtected || source.format != AndroidMediaFormat.DASH)) throw YlBoundaryException(YlFailureKind.DRM_PROTECTION_INSUFFICIENT)
        trackSelector.dashVideoFamily = dashVideoFamily
        outputObserver.dashVideoFamily = dashVideoFamily
        check(protectedDrm == null || renderersFactoryOverride == null)
        val renderersFactory = (renderersFactoryOverride?.invoke(context, outputObserver)
            ?: YlOutputRenderersFactory(context, outputObserver))
            .also {
                it.dashPlayWhenReady = { wantsDashPlayback }
                it.hlsOpening = hlsOpening
                it.guardRtmpAudioClock = rtmp
                it.allowDashPrewarming = prewarmDash
                it.dashDecoderSizing = dashDecoderSizing.takeIf { dashVideoFamily != null }
                it.allowEac3SoftwareAudio = protectedDrm == null && dashVideoFamily == null &&
                    deviceProfile.isTelevision && deviceProfile.signals.apiLevel in 24..28
                it.useConstrainedTvAudioBuffer = protectedDrm == null && dashVideoFamily == null &&
                    deviceProfile.isTelevision && deviceProfile.tier == YlDeviceTier.CONSTRAINED
                it.useMiTvPlatformRate = useMiTvPlatformRate
                if (useMiTvPlatformRate) it.isMiTv3xRequested = { requestedPlaybackSpeed == 3f }
            }
            .setEnableDecoderFallback(protectedDrm == null)
            .setMediaCodecSelector(protectedSelector ?: YlPolicyCodecSelector(decoderPolicy, evidence = decoderEvidence))
        exoPlayer = ExoPlayer.Builder(context, renderersFactory)
            .setLooper(handler.looper)
            .apply { (hlsMeter ?: staticVodMeter)?.let { setBandwidthMeter(it) } }
            // Queued codec work can outlast Media3's 500 ms default on the playback
            // thread. Allow the same time as surface detach for both handoff and
            // final release. A timeout still permanently quarantines the output.
            .experimentalSetForegroundModeTimeoutMs(2_000L)
            .setReleaseTimeoutMs(2_000L)
            .setTrackSelector(trackSelector)
            .setLoadControl(loadControl)
            .build()
        exoPlayer.addListener(this)
        exoPlayer.addAnalyticsListener(this)
        exoPlayer.setForegroundMode(true)
        exoPlayer.setAudioAttributes(
            AudioAttributes.Builder()
                .setUsage(C.USAGE_MEDIA)
                .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE)
                .build(),
            false,
        )
        exoPlayer.setHandleAudioBecomingNoisy(false)
        exoPlayer.setWakeMode(C.WAKE_MODE_NETWORK)
        applyTrackConstraints()
        videoOutput.attach(sourceGeneration, sourceGeneration, ::attachSurface)
    }

    fun play() {
        val resumeAtEdge = liveMode == AndroidLivePlaybackMode.LOW_LATENCY &&
            liveCatchUp.automaticEdgeAllowed && requestedPlaybackSpeed == 1f
        val resumeExpiredHls = resumeAtEdge && shouldSkipExpiredHlsBuffer()
        val refreshHttpFlv = httpFlvResume.requiresRefresh(resumeAtEdge,
            sourceClass == YlSourceClass.HTTP_FLV_LIVE && !rtmp, SystemClock.elapsedRealtime())
        if (refreshHttpFlv && reconnectCount >= configuration.network.maxRetries) {
            throw YlBoundaryException(YlFailureKind.RESOURCE_EXHAUSTED)
        }
        cancelFocusGrace(); lifecycle.reduce(YlLifecycleEvent.USER_PLAY)
        if (!active) activate()
        syncRtmpDemand()
        refreshRtmpLiveHeadIfNeeded()
        if (refreshHttpFlv) {
            // Retain the session count and the factory's managed request policy.
            reconnectCount++
            restartFlvEpoch()
        }
        httpFlvResume.clear()
        ensureHealthy()
        if (resumeExpiredHls) {
            exoPlayer.seekToDefaultPosition()
            // A disconnected buffer must be skipped even during cooldown.
            // Don't let a stale timeline trigger a second automatic seek.
            healthMonitor.onLiveEdgeSeek(SystemClock.elapsedRealtime())
        }
        exoPlayer.play(); refreshStallWatchdog()
    }

    private fun shouldSkipExpiredHlsBuffer(): Boolean {
        if (!active || !hasPlayed || status != "paused" || lifecycle.state.playbackIntended ||
            lifecycle.state.focusPaused || !isNetworkHls || source.intent == AndroidStreamIntent.ON_DEMAND ||
            protectedDrm != null || exoPlayer.isPlayingAd ||
            exoPlayer.playWhenReady || exoPlayer.playbackState != Player.STATE_READY) return false
        // Only skip a cache that ends strictly before the published window.
        // A negative playhead alone can still have a continuous path to live.
        val end = exoPlayer.bufferedPosition
        return end < 0 && end >= exoPlayer.currentPosition && hlsSeekBacklogMs(null) != null
    }

    fun pause() {
        if (lifecycle.state.playbackIntended) httpFlvResume.paused(SystemClock.elapsedRealtime())
        pausePlayback()
    }
    private fun pausePlayback() {
        cancelFocusGrace(); lifecycle.reduce(YlLifecycleEvent.USER_PAUSE)
        syncRtmpDemand(); stallWatchdog.cancel(); exoPlayer.pause()
    }
    fun pauseForAudioFocus() {
        if (lifecycle.reduce(YlLifecycleEvent.FOCUS_TRANSIENT_LOSS) != YlLifecycleAction.PAUSE_KEEP_RESOURCES) return
        cancelFocusGrace()
        syncRtmpDemand(); stallWatchdog.cancel()
        exoPlayer.pause()
        handler.postDelayed(focusGraceRunnable, 3_000L)
    }
    private fun needsUntunneledPreview(): Boolean {
        if (useMiTvPlatformRate) return decoderName in miTvPausedSeekDecoders
        // HEVC HLS replays the opening GOP on Surface attachment. Keep that
        // startup path, but a paused seek cannot rely on the tunnel audio clock.
        if (!legacyMiTv || !isNetworkHls || decoderName != "OMX.MS.HEVC.Decoder" ||
            protectedDrm != null || source.intent == AndroidStreamIntent.LIVE || exoPlayer.isPlayingAd
        ) return false
        val timeline = exoPlayer.currentTimeline
        return timeline.windowCount == 1 && timeline.getWindow(0, Timeline.Window(), 0L).isStaticVod
    }

    fun seekTo(positionMs: Long) {
        if (rtmp) throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)
        if (active && exoPlayer.playbackState == Player.STATE_ENDED &&
            !sourceIsLive && !exoPlayer.isCurrentMediaItemLive &&
            exoPlayer.duration >= 0 && positionMs >= exoPlayer.duration) return
        speedDiagnostics.discontinuity()
        resetHealthWindow(SystemClock.elapsedRealtime())
        liveCatchUp.absoluteSeek(requestedPlaybackSpeed, exoPlayer::setPlaybackSpeed)
        resumeAtLiveEdge = false
        if (active) {
            (protectedDrm as? YlMedia3DrmSessionManager)?.cancelLookahead()
            // A cross-Period seek can deliver track callbacks before STATE_BUFFERING.
            // Publishing EOF at the new position would latch completion again.
            if (status == "completed") status = "buffering"
            // The MStar tunnel can hold the old picture until the audio clock
            // runs, or show the preroll keyframe on unindexed Matroska. Switch
            // before the seek so Media3 can discard preroll and render paused.
            if (tunnelingEnabled && !exoPlayer.playWhenReady && exoPlayer.isCurrentMediaItemSeekable &&
                !exoPlayer.isCurrentMediaItemLive && positionMs != exoPlayer.currentPosition &&
                needsUntunneledPreview()
            ) setTunneling(false)
            exoPlayer.seekTo(positionMs)
        } else {
            savedPositionMs = positionMs
            emitState()
        }
    }
    fun seekToLiveEdge() {
        liveCatchUp.automaticEdgeAllowed = true
        if (rtmp) { if (active) restartFlvEpoch() else resumeAtLiveEdge = true; return }
        if (!sourceIsLive && !exoPlayer.isCurrentMediaItemLive) throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)
        if (active) { resumeAtLiveEdge = false; exoPlayer.seekToDefaultPosition() }
        else { resumeAtLiveEdge = true; emitState() }
    }
    fun setPlaybackSpeed(speed: Double) {
        speedDiagnostics.discontinuity()
        requestedPlaybackSpeed = speed.toFloat()
        staticVodMeter?.playbackSpeed = requestedPlaybackSpeed
        updateTunneling()
        exoPlayer.setPlaybackSpeed(requestedPlaybackSpeed)
        advancePositionTick()
    }
    fun setVolume(volume: Double) { exoPlayer.volume = volume.toFloat() }
    private var localHdrView = false
    fun prefersLocalHdrView(): Boolean {
        if (localHdrView) return true
        if (protectedDrm != null || source.kind != AndroidSourceKind.FILE || sourceIsLive ||
            isHls || dashVideoFamily != null || exoPlayer.isCurrentMediaItemLive) return false
        val format = exoPlayer.videoFormat ?: return false
        return prefersHdrSurface(Build.FINGERPRINT, decoderName, format.sampleMimeType,
            format.colorInfo?.colorTransfer, format.rotationDegrees)
    }

    fun enableLocalHdrView() {
        if (localHdrView) return
        videoOutput.retainForNativeView()
        localHdrView = true
        emitState()
    }

    private var nativePresentation = false
    private var tunnelingEnabled = false
    private fun updateTunneling() {
        val enabled = nativePresentation && !localHdrView && requestedPlaybackSpeed == 1f && dashVideoFamily == null && protectedDrm == null
        if (tunnelingEnabled == enabled) return
        // On MStar the late tunnel switch discards both ready queues and
        // reopens the live FLV connection. Keep the buffered AVC renderer.
        if (enabled && legacyMiTv && rtmp && decoderName == "OMX.MS.AVC.Decoder" &&
            exoPlayer.playbackState == Player.STATE_READY && !exoPlayer.isPlayingAd &&
            exoPlayer.totalBufferedDuration > 0) return
        if (enabled && keepPreparedMiTvHlsRenderers()) return
        if (enabled && keepPreparedHlsRenderers(deviceProfile, Build.MODEL, isNetworkHls, reserve,
                availableVideoBitrates.size, exoPlayer.currentTimeline)) return
        setTunneling(enabled)
    }

    // Enabling tunneling after preparation can discard the opening HLS
    // segments and leave HEVC paused seeks waiting for the audio clock.
    // Keep the Surface restart policy independent of the renderer mode.
    private fun keepPreparedMiTvHlsRenderers(): Boolean {
        if (!legacyMiTv || !isNetworkHls) return false
        val avc = decoderName == "OMX.MS.AVC.Decoder"
        if (!avc && decoderName != "OMX.MS.HEVC.Decoder") return false
        if (exoPlayer.playbackState != Player.STATE_READY || exoPlayer.isPlayingAd ||
            exoPlayer.totalBufferedDuration <= 0) return false
        val timeline = exoPlayer.currentTimeline
        if (timeline.windowCount != 1) return false
        val window = timeline.getWindow(0, Timeline.Window(), 0L)
        if (window.isStaticVod) {
            return source.intent != AndroidStreamIntent.LIVE && window.isSeekable &&
                window.durationMs > 0 && configuration.maxBufferMs == null
        }
        return source.intent != AndroidStreamIntent.ON_DEMAND &&
            window.isLive && window.isDynamic && !window.isPlaceholder
    }

    private fun setTunneling(enabled: Boolean) {
        trackSelector.parameters = trackSelector.buildUponParameters().setTunnelingEnabled(enabled).build()
        tunnelingEnabled = enabled
    }
    fun preferDirectHlsOutput() = decoderName == "OMX.MS.HEVC.Decoder" && protectedDrm == null &&
        !hasPlayed && !firstFrameRendered && !exoPlayer.playWhenReady && keepPreparedMiTvHlsRenderers()

    private val dolbyDisplay = YlDolbyDisplay(context.getSystemService(DisplayManager::class.java), handler) {
        if (!disposed && !stopped && lastFailure == null) {
            stallWatchdog.cancel()
            status = "error"
            val kind = YlFailureKind.DOLBY_VISION_UNSUPPORTED
            currentError = kind
            lastFailure = kind
            exoPlayer.pause()
            emit(YlEngineEvent.Failed(kind))
            emitState()
        }
    }

    private fun requiresDolbyDisplay(tracks: Tracks = exoPlayer.currentTracks): Boolean =
        tracks.groups.any { group ->
            group.type == C.TRACK_TYPE_VIDEO && (0 until group.length).any {
                group.isTrackSelected(it) && group.getTrackFormat(it).sampleMimeType == MimeTypes.VIDEO_DOLBY_VISION
            }
        }

    private fun checkOutputDisplay(displayId: Int?) {
        dolbyDisplay.attach(displayId, exoPlayer.videoFormat?.sampleMimeType == MimeTypes.VIDEO_DOLBY_VISION ||
            requiresDolbyDisplay())
    }

    fun switchNativeOutput(surface: Surface, output: YlOutputIdentity, displayId: Int? = null) {
        checkOutputDisplay(displayId)
        // Replaying the HEVC GOP can clear READY and the window before
        // updateTunneling sees them. Preserve the pre-attachment decision.
        val keepHevcMode = !tunnelingEnabled && decoderName == "OMX.MS.HEVC.Decoder" &&
            keepPreparedMiTvHlsRenderers()
        // A paused codec can send the next queued pictures to the parking
        // surface and then the new holder, advancing video past the frozen
        // subtitle clock. Re-prime local seekable video at the retained time.
        val pausedPreview = active && firstFrameRendered && !exoPlayer.playWhenReady &&
            source.kind == AndroidSourceKind.FILE && exoPlayer.playbackState == Player.STATE_READY
        switchClearOutput(surface, output, pausedPreview)
        nativePresentation = true
        if (!keepHevcMode) updateTunneling()
    }
    fun parkNativeOutput() {
        if (disposed) return
        dolbyDisplay.detach()
        nativePresentation = false; updateTunneling()
        videoOutput.parkNative(::attachSurface)
    }
    fun switchOutput(surface: Surface, output: YlOutputIdentity) {
        checkOutputDisplay(Display.DEFAULT_DISPLAY)
        switchClearOutput(surface, output, false)
    }
    private fun switchClearOutput(surface: Surface, output: YlOutputIdentity, pausedPreview: Boolean) {
        if (protectedDrm != null) throw YlBoundaryException(YlFailureKind.DRM_PROTECTION_INSUFFICIENT)
        // The legacy MStar HEVC codec must be recreated on a Surface change.
        // Its private decoder may already have consumed the first GOP. Restart the
        // seekable item at its retained position so the public decoder gets that GOP.
        val replay = (pausedPreview || decoderName?.let { needsLegacyHevcSurfaceRestart(it) } == true) &&
            videoOutput.renderedIdentity(surface) == null &&
            exoPlayer.playbackState in listOf(Player.STATE_BUFFERING, Player.STATE_READY) &&
            exoPlayer.isCurrentMediaItemSeekable && !exoPlayer.isCurrentMediaItemLive &&
            source.intent != AndroidStreamIntent.LIVE
        // A private codec that never took input leaves the opening GOP for
        // the public codec. All other seekable handoffs still require replay.
        val initialHls = output.isPublic && videoOutput.renderedIdentity(surface) == null &&
            preferDirectHlsOutput()
        // Media3 also queues the GOP containing a requested resume position.
        // A later seek invalidates that handoff even if it lands at zero.
        val retained = initialHls && hlsOpening?.held == true && !tunnelingEnabled &&
            exoPlayer.currentPosition == initialPositionMs
        val restart = replay && !retained
        if (!restart && initialHls) preparingPublicDecoder = true
        if (restart) exoPlayer.stop()
        videoOutput.switchTo(surface, output, ::attachSurface)
        ensureHealthy()
        if (restart) exoPlayer.prepare()
    }
    fun switchProtectedOutput(surface: Surface, output: YlOutputIdentity, displayId: Int? = null) {
        if (disposed || stopped) throw YlBoundaryException(YlFailureKind.SESSION_STALE)
        check(protectedDrm != null)
        checkOutputDisplay(displayId)
        videoOutput.switchTo(surface, output, ::attachSurface, protected = true); ensureHealthy()
    }
    fun parkProtectedOutput() {
        dolbyDisplay.detach()
        if (!disposed) videoOutput.parkProtected(::attachSurface)
    }
    fun detachProtectedHolder() {
        try { parkProtectedOutput() }
        catch (error: Exception) {
            // A vendor detach timeout is not an ACK. Stop/release the player, keep unsafe
            // resources quarantined, and report failure; never reuse this protected session.
            dispose()
            throw error
        }
    }
    fun snapshotRestorePoint() = YlEngineRestorePoint(if (active) max(0L, exoPlayer.currentPosition) else savedPositionMs,
        resumeAtLiveEdge || (normalizedLiveOffset()?.let { it <= 2_000L } == true), lifecycle.state.playbackIntended,
        audioIntent?.id, videoTracks.filter { it.isSelected }.map { it.id },
        requestedPlaybackSpeed.toDouble(), exoPlayer.volume.toDouble(),
        hostQualityConstraint.maxWidth?.toLong(), hostQualityConstraint.maxHeight?.toLong(), hostQualityConstraint.maxBitrate?.toLong(),
        videoSelection, dashVideoFamily?.accepted, fallbackAudio = audioIntent?.fallback)
    fun restore(point: YlEngineRestorePoint) {
        savedPositionMs = if (rtmp) 0 else point.positionMs; resumeAtLiveEdge = rtmp || point.liveEdge
        setPlaybackSpeed(point.speed)
        setVolume(point.volume)
        audioIntent = point.selectedAudioTrack?.let { YlAudioIntent(it, dashAudio) }
        trackSelector.audioIntent = audioIntent
        videoSelection = point.videoSelection
        dashVideoFamily?.restore(point.dashVideoFamily)
        setVideoConstraints(AndroidVideoConstraintsMessage(point.maxWidth, point.maxHeight, point.maxBitrate))
        lifecycle.reduce(if (point.playbackIntended) YlLifecycleEvent.USER_PLAY else YlLifecycleEvent.USER_PAUSE)
        syncRtmpDemand()
        activate()
    }
    fun ensureHealthy() { lastFailure?.let { throw YlBoundaryException(it, lastFailureCause) } }
    private fun attachSurface(surface: Surface) = outputOperation { exoPlayer.setVideoSurface(surface) }
    private fun clearSurface(surface: Surface) = outputOperation { exoPlayer.clearVideoSurface(surface) }
    private fun outputOperation(action: () -> Unit) {
        val safe = acknowledgement.perform {
            action()
            if (exoPlayer.playerError?.errorCode == PlaybackException.ERROR_CODE_TIMEOUT) acknowledgement.onTimeout()
        }
        if (!safe) throw YlBoundaryException(YlFailureKind.PLATFORM_FAILURE)
    }
    // Keep this observer installed through release; that timeout is a synchronous listener event.
    override fun onPlayerError(error: PlaybackException) {
        if (error.errorCode == PlaybackException.ERROR_CODE_TIMEOUT) acknowledgement.onTimeout()
    }

    fun activate() {
        if (disposed || active || stopped) return
        active = true
        exoPlayer.setForegroundMode(true)
        restoreMemoryBudget()
        videoOutput.attach(sourceGeneration, sourceGeneration, ::attachSurface)
        if (exoPlayer.currentMediaItem != null && exoPlayer.playbackState == Player.STATE_IDLE) {
            status = "opening"
            if (rtmp) restartFlvEpoch() else prepareDecoder()
            if (rtmp) { resumeAtLiveEdge = false } else if (resumeAtLiveEdge) {
                exoPlayer.seekToDefaultPosition()
                resumeAtLiveEdge = false
            } else {
                exoPlayer.seekTo(savedPositionMs)
            }
        }
        syncRtmpDemand()
        if (lifecycle.state.playbackIntended) exoPlayer.play() else exoPlayer.pause()
        handler.removeCallbacks(positionTicker)
        nextPositionTickMs = 0L
        handler.post(positionTicker)
        emitState()
        refreshStallWatchdog()
    }

    fun deactivate() {
        if (disposed || !active || stopped) return
        releasePlaybackResources()
    }

    fun releaseForLifecycle() {
        if (disposed) return
        lifecycle.reduce(YlLifecycleEvent.UI_HIDDEN)
        releasePlaybackResources()
    }

    fun restoreAfterForeground() {
        if (disposed) return
        lifecycle.reduce(YlLifecycleEvent.FOREGROUND)
        if (active) restoreMemoryBudget() else activate()
    }

    private fun restoreMemoryBudget() {
        loadControl.restoreProfile()
        // A trim may have lowered an existing decoder or rebuffer ceiling.
        // Release only the trim constraint when its allocator budget returns.
        if (memoryBitrateCeiling != null) {
            memoryBitrateCeiling = null
            applyTrackConstraints()
        }
    }

    fun canRebuildOutput() = !disposed && active && !stopped
    fun detachOutput() { videoOutput.detach(::clearSurface) }
    fun rebuildVideoOutput(surface: Surface, identity: YlOutputIdentity) {
        if (disposed || stopped) return
        if (videoOutput.installReplacement(surface, identity, active, ::attachSurface)) emitState()
    }

    private fun releasePlaybackResources() {
        metricsCollector.playbackReleased(SystemClock.elapsedRealtime())
        cancelFocusGrace()
        if (!active) return
        outputObserver.invalidate()
        pendingVideoOutput.clear()
        clearRenderedTrack()
        stallWatchdog.cancel()
        savedPositionMs = max(0L, exoPlayer.currentPosition)
        if (normalizedLiveOffset()?.let { it <= 2_000L } == true) {
            resumeAtLiveEdge = true
        }
        bufferingStartedAtMs?.let { rebufferDurationMs += SystemClock.elapsedRealtime() - it }
        bufferingStartedAtMs = null
        active = false
        cancelRtmpWork()
        sourceFactory.cancelAll()
        decoderAttemptStartedAtMs = Long.MAX_VALUE
        decoderName = null
        handler.removeCallbacks(positionTicker)
        exoPlayer.pause()
        exoPlayer.stop()
        outputOperation { exoPlayer.setForegroundMode(false) }
        dolbyDisplay.select(false)
        videoOutput.detach(::clearSurface)
        if (status != "error" && status != "completed" && status != "idle") {
            status = "paused"
        }
        emitState()
    }

    fun stop() {
        speedDiagnostics.reset()
        videoFrameCounter.reset()
        val nextGeneration = sourceGeneration + 1
        resetting = true
        stopped = true
        sourceGeneration = nextGeneration
        lifecycle.reduce(YlLifecycleEvent.USER_PAUSE)
        stallWatchdog.cancel()
        handler.removeCallbacksAndMessages(null)
        cancelRtmpWork()
        sourceFactory.cancelAll()
        firstFrameRendered = false
        sourceIsLive = false
        savedPositionMs = 0L
        resumeAtLiveEdge = false
        active = false
        exoPlayer.pause()
        exoPlayer.stop()
        exoPlayer.clearMediaItems()
        dolbyDisplay.detach()
        videoOutput.detach(::clearSurface)
        trackSelector.parameters = trackSelector.buildUponParameters().clearOverrides().build()
        metricsCollector = YlMetricsCollector()
        hasBeenReady = false
        rebufferCount = 0
        rebufferDurationMs = 0L
        bufferingStartedAtMs = null
        reconnectCount = 0
        managedWindowRecoveries = 0
        droppedVideoFrames = 0
        audioUnderruns = 0
        decoderName = null
        decoderRetryCount = 0
        adaptiveDowngradeCount = 0
        adaptiveBitrateCeiling = null
        memoryBitrateCeiling = null
        rebufferBitrateCeiling = null
        selectedVideoBitrate = null
        availableVideoBitrates = emptyList()
        surfaceRebuildBaseline = videoOutput.surfaceRebuildCount
        healthMonitor.reset()
        healthWindowStartedAtMs = null
        lastHealthEvaluationMs = 0L
        currentError = null
        audioIntent = null
        trackSelector.audioIntent = null
        audioTracks = emptyList()
        dashContentTracks = null
        dashVideoCatalog = null
        videoTracks = emptyList()
        clearRenderedTrack()
        videoSelection = YlFixedVideoState()
        trackSelector.fixedIntent = null
        videoGeometry = null
        videoCoverage = null; publishedVideoGeometry = null
        outputObserver.invalidate()
        pendingVideoOutput.clear()
        healthWindowDroppedFrames = 0
        healthWindowRebufferCount = 0
        healthWindowRebufferDurationMs = 0L
        status = "idle"
        resetting = false
        emitState()
    }

    fun prepare() {
        speedDiagnostics.reset()
        videoFrameCounter.reset()
        val uriString = source.locator
        val generation = sourceGeneration + 1
        mediaEpoch = rtmpRecovery.invalidate()
        val mediaItem = MediaItem.Builder()
            .setMediaId(identity.sessionId)
            .setTag(if (rtmp) mediaEpoch else null)
            .setUri(Uri.parse(uriString))
            .setMimeType(mediaMimeType(source.format))
            // Mode policy owns catch-up. Media3's implicit live speed controller
            // must not independently accelerate smooth mode or explicit seeks.
            .setLiveConfiguration(MediaItem.LiveConfiguration.Builder()
                .setMinPlaybackSpeed(1f).setMaxPlaybackSpeed(1f).build())
            .build()

        val pairedLoaders = if (coordinatedVod) YlPairedLoaderFactory(
            automaticLow = { if (dashAudio) loadControl.coordinateDashLowest else loadControl.coordinateHlsLowest },
        ) { loadControl.coordinateLowest } else null
        val mediaSource = sourceFactory.create(context, mediaItem, limitProgressiveReadAhead = useMiTvPlatformRate,
            vodTransferListener = staticVodMeter?.vod,
            pairedLoaders = pairedLoaders)
        if (protectedDrm is YlMedia3DrmSessionManager) {
            mediaSource.addEventListener(Handler(exoPlayer.playbackLooper), protectedDrm)
        }
        cancelFocusGrace()
        stallWatchdog.cancel()
        stopped = false
        sourceGeneration = generation
        videoOutput.attach(generation, generation) { surface ->
            if (generation == 1L && mediaSource is HlsMediaSource &&
                videoOutput.renderedIdentity(surface)?.isPublic == false) hlsOpening?.arm(surface)
            attachSurface(surface)
        }
        handler.removeCallbacks(positionTicker)
        nextPositionTickMs = 0L
        handler.post(positionTicker)
        firstFrameRendered = false
        preparingPublicDecoder = false
        isHls = mediaSource is HlsMediaSource
        sourceIsLive = rtmp || source.intent == AndroidStreamIntent.LIVE

        active = true
        savedPositionMs = 0
        resumeAtLiveEdge = false

        // RTMP owns its retry budget independently of managed HTTP.
        metricsCollector.start(SystemClock.elapsedRealtime(), managedNetwork || rtmp)
        hasBeenReady = false
        hasPlayed = false
        rebufferCount = 0
        rebufferDurationMs = 0L
        bufferingStartedAtMs = null
        reconnectCount = 0
        managedWindowRecoveries = 0
        droppedVideoFrames = 0
        audioUnderruns = 0
        decoderName = null
        decoderRetryCount = 0
        adaptiveDowngradeCount = 0
        adaptiveBitrateCeiling = null
        memoryBitrateCeiling = null
        rebufferBitrateCeiling = null
        selectedVideoBitrate = null
        availableVideoBitrates = emptyList()
        surfaceRebuildBaseline = videoOutput.surfaceRebuildCount
        healthMonitor.reset()
        healthWindowStartedAtMs = null
        lastHealthEvaluationMs = 0L
        currentError = null
        audioIntent = null
        trackSelector.audioIntent = null
        audioTracks = emptyList()
        dashContentTracks = null
        dashVideoCatalog = null
        videoTracks = emptyList()
        clearRenderedTrack()
        videoSelection = YlFixedVideoState()
        trackSelector.fixedIntent = null
        videoGeometry = null
        videoCoverage = null; publishedVideoGeometry = null
        outputObserver.invalidate()
        pendingVideoOutput.clear()
        hostQualityConstraint = AndroidQualityConstraint(loadOptions.videoConstraints.maxWidth?.toInt(),
            loadOptions.videoConstraints.maxHeight?.toInt(), loadOptions.videoConstraints.maxBitrate?.toInt())
        applyTrackConstraints()
        status = "opening"
        exoPlayer.stop()
        exoPlayer.clearMediaItems()
        loadControl.updateProfile(
            YlPlaybackPolicy.effectiveBufferProfile(
                deviceProfile.tier,
                sourceClass,
                configuration.bufferRequest(),
                memoryClassMb = deviceProfile.signals.memoryClassMb,
            ),
        )
        val playbackSource = when {
            coordinatedVod && mediaSource is HlsMediaSource -> YlHlsVideoHandoff(mediaSource, pairedLoaders) { videoLimitRevision }
            coordinatedVod && mediaSource is YlDashProgramMediaSource -> YlDashAudioHandoff(mediaSource) { videoLimitRevision }
            else -> mediaSource
        }
        exoPlayer.setMediaSource(playbackSource, initialPositionMs)
        // Candidates initialize privately and silently. Coordinator applies autoplay after commit.
        lifecycle.reduce(YlLifecycleEvent.USER_PAUSE)
        syncRtmpDemand()
        exoPlayer.playWhenReady = false
        // No decoder is acquired during candidate preparation. Lease activation starts it.
        emitState()
    }

    private fun prepareDecoder() {
        decoderAttemptStartedAtMs = SystemClock.elapsedRealtime()
        decoderName = null
        if (decoderPolicy == AndroidDecoderPolicy.HARDWARE_REQUIRED && !inspectingDecoder) {
            inspectingDecoder = true
            videoOutput.beginInspection(YlCandidateVideoOutput(context, protectedDrm != null), ::attachSurface)
        }
        exoPlayer.prepare()
    }
    private fun finishDecoderInspection() {
        if (!inspectingDecoder) return
        videoOutput.finishInspection(::attachSurface)
        inspectingDecoder = false
    }
    fun initializeDecoder() {
        prepareDecoder()
        refreshStallWatchdog()
    }

    fun selectAudioTrack(trackId: String) {
        if (disposed || stopped) throw YlBoundaryException(YlFailureKind.SESSION_STALE)
        val catalog = YlAudioSelectionPolicy.candidates(commandTracks(), dashAudio)
        val selected = YlAudioSelectionPolicy.resolve(catalog, trackId)
        audioIntent = YlAudioIntent(trackId, dashAudio, if (dashAudio) null else YlFallbackAudio.capture(selected, catalog))
        trackSelector.audioIntent = audioIntent
    }

    fun selectVideoTrack(trackId: String?) {
        if (disposed || stopped) throw YlBoundaryException(YlFailureKind.SESSION_STALE)
        val actual = commandTracks()
        val catalog = dashVideoCatalog
        val selected = if (trackId != null && catalog != null) {
            catalog.select(trackId, actual, hostQualityConstraint, deviceProfile.videoEnvelope)
        } else YlVideoSelectionPolicy.select(actual, trackId, hostQualityConstraint, deviceProfile.videoEnvelope)
        val parameters = YlVideoSelectionPolicy.parameters(trackSelector.parameters, actual, selected)
        videoSelection = selected
        syncFixedVideoIntent()
        // A prior health ceiling is not a host constraint. Explicit fixed quality supersedes it.
        if (selected.quality != null) {
            adaptiveBitrateCeiling = null
            memoryBitrateCeiling = null
            rebufferBitrateCeiling = null
        }
        trackSelector.parameters = parameters
        applyTrackConstraints()
        emitState()
    }

    private fun isDashGap(tracks: Tracks) = tracks.groups.isNotEmpty() && tracks.groups.all { sourceFactory.isDashGapGroup(it.mediaTrackGroup) }
    /** During owned blank time, commands address the last real catalog. Their
     * immutable intent is enforced again before the next content Period reads. */
    private fun commandTracks(): Tracks = exoPlayer.currentTracks.let {
        if (isDashGap(it)) dashContentTracks ?: Tracks.EMPTY else it
    }

    fun setVideoConstraints(constraint: AndroidVideoConstraintsMessage) {
        YlBoundaryValidation.constraints(constraint)
        val next = AndroidQualityConstraint(constraint.maxWidth?.toInt(), constraint.maxHeight?.toInt(), constraint.maxBitrate?.toInt())
        val fixed = videoSelection.quality
        if (fixed != null) {
            YlVideoSelectionPolicy.validate(fixed, next, deviceProfile.videoEnvelope)
        } else if (next != hostQualityConstraint && next != AndroidQualityConstraint()) {
            // Reject before committing the command. Media3 can otherwise drop
            // the HLS video renderer or fail the DASH session asynchronously.
            YlVideoSelectionPolicy.validateAutomatic(commandTracks(), next, deviceProfile.videoEnvelope,
                videoBitrateLimit(next), dashVideoFamily)
        }
        if (hostQualityConstraint != next) videoLimitRevision++
        hostQualityConstraint = next
        syncFixedVideoIntent()
        applyTrackConstraints()
    }

    private fun syncFixedVideoIntent() {
        trackSelector.fixedIntent = videoSelection.quality?.let {
            YlFixedVideoIntent(it, hostQualityConstraint, deviceProfile.videoEnvelope)
        }
    }

    private fun videoBitrateLimit(constraint: AndroidQualityConstraint): Int =
        listOfNotNull(
            constraint.maxBitrate,
            adaptiveBitrateCeiling,
            memoryBitrateCeiling,
            rebufferBitrateCeiling,
        ).minOrNull() ?: Int.MAX_VALUE

    private fun applyTrackConstraints() {
        val envelope = deviceProfile.videoEnvelope.intersect(
            hostQualityConstraint.maxWidth,
            hostQualityConstraint.maxHeight,
        )
        val parameters = trackSelector.buildUponParameters()
            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
            // Display size guides adaptive selection, not encoded video dimensions:
            // a portrait 1080px screen can still display a 1920px landscape stream.
            .setViewportSize(
                deviceProfile.displayWidth ?: Int.MAX_VALUE,
                deviceProfile.displayHeight ?: Int.MAX_VALUE,
                true,
            )
            .setMaxVideoSize(envelope.maxWidth ?: Int.MAX_VALUE, envelope.maxHeight ?: Int.MAX_VALUE)
            .setMaxVideoFrameRate(envelope.maxFrameRate?.roundToInt() ?: Int.MAX_VALUE)
            .setMaxVideoBitrate(videoBitrateLimit(hostQualityConstraint))
            .setExceedVideoConstraintsIfNecessary(false)
            .setExceedRendererCapabilitiesIfNecessary(false)
            .build()
        trackSelector.applyVideoLimits(hostQualityConstraint, parameters)
    }

    override fun onPlaybackStateChanged(eventTime: AnalyticsListener.EventTime, playbackState: Int) {
        if (!isCurrentEvent(eventTime)) return
        if (!active) {
            emitState()
            return
        }
        // Media3 retains playWhenReady at EOF. Clear both it and the restore
        // intent before completion releases audio focus, so a seek stays silent.
        if (playbackState == Player.STATE_ENDED && exoPlayer.playbackState == Player.STATE_ENDED) {
            pausePlayback()
        }
        updatePlaybackState(playbackState, eventTime.realtimeMs)
        if (playbackState == Player.STATE_READY && videoTracks.isEmpty() && audioTracks.isNotEmpty()) finishDecoderInspection()
        if (playbackState == Player.STATE_READY && !hasBeenReady) {
            hasBeenReady = true
        }
        emitState()
        refreshStallWatchdog()
    }

    private fun updatePlaybackState(playbackState: Int, realtimeMs: Long) {
        val pausedAfterPlayback = hasPlayed && !exoPlayer.playWhenReady
        status = YlMedia3StatePolicy.status(status, playbackState, exoPlayer.isPlaying, hasBeenReady, pausedAfterPlayback)
        updateBufferTiming(playbackState, realtimeMs, pausedAfterPlayback)
    }

    private fun updateBufferTiming(playbackState: Int, realtimeMs: Long, paused: Boolean) {
        if (playbackState == Player.STATE_READY) preparingPublicDecoder = false
        val startingOutput = preparingPublicDecoder && !firstFrameRendered && !hasPlayed &&
            exoPlayer.totalBufferedDuration > 0
        when {
            playbackState == Player.STATE_READY -> metricsCollector.ready(realtimeMs)
            playbackState == Player.STATE_BUFFERING && !paused && !startingOutput -> metricsCollector.buffering(realtimeMs)
            else -> metricsCollector.endBuffering(realtimeMs)
        }
        if (metricsCollector.isRebuffering && bufferingStartedAtMs == null) {
            rebufferCount += 1
            bufferingStartedAtMs = SystemClock.elapsedRealtime()
        } else if (!metricsCollector.isRebuffering) {
            bufferingStartedAtMs?.let { rebufferDurationMs += SystemClock.elapsedRealtime() - it }
            bufferingStartedAtMs = null
        }
    }

    override fun onIsPlayingChanged(eventTime: AnalyticsListener.EventTime, isPlaying: Boolean) {
        if (!isCurrentEvent(eventTime)) return
        if (!active) return
        if (protectedDrm is YlMedia3DrmSessionManager) {
            handler.removeCallbacks(keyLookahead)
            if (isPlaying) handler.post(keyLookahead)
            else if (!exoPlayer.playWhenReady) protectedDrm.cancelLookahead()
        }
        val sequence = ++playingChangeSequence
        if (isPlaying) {
            hasPlayed = true
            advancePositionTick()
        }
        if (isPlaying && lifecycle.state.focusPaused) {
            cancelFocusGrace()
            lifecycle.reduce(YlLifecycleEvent.FOCUS_GAIN)
        }
        syncRtmpDemand()
        if (exoPlayer.playbackState == Player.STATE_READY) {
            if (isPlaying || exoPlayer.playWhenReady) {
                status = YlMedia3StatePolicy.readyStatus(status, isPlaying)
                emitState()
            } else {
                // Media3 updates playWhenReady on the app looper before the playback
                // looper stops its clock. Publish the paused position after that command.
                val generation = sourceGeneration
                exoPlayer.createMessage { _, _ ->
                    handler.post {
                        if (!disposed && !stopped && active && generation == sourceGeneration && sequence == playingChangeSequence &&
                            !exoPlayer.playWhenReady && exoPlayer.playbackState == Player.STATE_READY) {
                            status = YlMedia3StatePolicy.readyStatus(status, false)
                            emitState()
                        }
                    }
                }.send()
            }
        }
        refreshStallWatchdog()
    }

    override fun onPlayWhenReadyChanged(eventTime: AnalyticsListener.EventTime, playWhenReady: Boolean, reason: Int) {
        wantsDashPlayback = playWhenReady
        if (!isCurrentEvent(eventTime)) return
        // During a stall isPlaying stays false across both pause and resume.
        // Only playWhenReady changes, so account for the stall at that boundary.
        val bufferingIntentChanged = active && hasBeenReady && hasPlayed &&
            playWhenReady == exoPlayer.playWhenReady && exoPlayer.playbackState == Player.STATE_BUFFERING &&
            (status == "buffering" || status == "paused")
        if (bufferingIntentChanged) updatePlaybackState(Player.STATE_BUFFERING, eventTime.realtimeMs)
        resetHealthWindow(SystemClock.elapsedRealtime())
        if (!playWhenReady) healthMonitor.discardObservation()
        speedDiagnostics.discontinuity()
        when {
            !playWhenReady && reason == Player.PLAY_WHEN_READY_CHANGE_REASON_AUDIO_FOCUS_LOSS -> {
                if (
                    lifecycle.reduce(YlLifecycleEvent.FOCUS_TRANSIENT_LOSS) ==
                    YlLifecycleAction.PAUSE_KEEP_RESOURCES
                ) {
                    cancelFocusGrace()
                    handler.postDelayed(focusGraceRunnable, 3_000L)
                }
            }
            !playWhenReady && reason == Player.PLAY_WHEN_READY_CHANGE_REASON_AUDIO_BECOMING_NOISY -> {
                cancelFocusGrace()
                lifecycle.reduce(YlLifecycleEvent.USER_PAUSE)
            }
            playWhenReady && lifecycle.state.focusPaused -> {
                cancelFocusGrace()
                if (
                    lifecycle.reduce(YlLifecycleEvent.FOCUS_GAIN) ==
                    YlLifecycleAction.REBUILD_IF_INTENDED
                ) {
                    activate()
                }
            }
        }
        syncRtmpDemand()
        if (bufferingIntentChanged) emitState()
        refreshStallWatchdog()
    }

    private fun clearRenderedTrack() {
        renderedPeriod = null
        renderedVideo = null
        adaptiveTracks = null
    }

    private fun hlsVariant(id: String?, bitrate: Int, width: Long, height: Long): AndroidTrackMessage? {
        // BANDWIDTH can include a separate audio rendition. A video-only fMP4
        // output may have neither this total nor a manifest ID. Never guess
        // between multiple variants of the same size.
        val matches = adaptiveTracks?.filter {
            it.isSelected && (id.isNullOrBlank() || id == it.id) &&
                (it.width == null || width <= 0 || it.width == width) &&
                (it.height == null || height <= 0 || it.height == height)
        } ?: return null
        return matches.singleOrNull { it.bitrate == bitrate.toLong() }
            ?: matches.singleOrNull()?.takeIf { width > 0 && height > 0 && it.width == width && it.height == height }
    }

    // Media3 selects the entire adaptive set. Input formats may belong to a
    // future segment, so only a rendered frame can disambiguate its members.
    private fun updateAdaptiveTrack() {
        val candidates = adaptiveTracks ?: return
        val frame = renderedVideo
        val renderedId = frame?.trackId?.let { dashVideoCatalog?.fromNative(it) ?: it }
        val current = when {
            frame == null -> null
            isHls -> with(frame.geometry.encodedSize) {
                hlsVariant(frame.trackId, frame.bitrate, width.toLong(), height.toLong())
            }
            else -> candidates.singleOrNull { track ->
                track.isSelected && track.bitrate == frame.bitrate.toLong() &&
                    (renderedId == null || renderedId == track.id)
            }
        }
        // Keep the eligible set during preparation. An empty selection would
        // incorrectly signal that no renderer can decode this video.
        videoTracks = if (current == null) candidates else candidates.map {
            if (it.isSelected && it !== current) it.copy(isSelected = false) else it
        }
        selectedVideoBitrate = current?.bitrate?.toInt()
    }

    private fun applyVideoOutput(frame: YlRenderedVideo?, period: Any? = null) {
        videoGeometry = frame?.geometry
        videoCoverage = frame?.coverage
        if (prewarmDash) decoderName = frame?.decoder
        if (dashAudio || isHls) {
            renderedPeriod = period
            renderedVideo = frame
            updateAdaptiveTrack()
        }
    }

    private fun onVideoOutput(periodUid: Any?, frame: YlRenderedVideo?) {
        if (disposed || stopped || resetting) return
        // Null marks a real renderer reset/disable. A no-op seek never sends this marker.
        if (periodUid == null || frame == null) {
            pendingVideoOutput.clear()
            if (dashVideoFamily != null || adaptiveTracks != null) {
                applyVideoOutput(null)
                emitState()
            } else {
                clearRenderedTrack()
            }
            return
        }
        val timeline = exoPlayer.currentTimeline
        if (!timeline.isEmpty) {
            val index = timeline.getIndexOfPeriod(periodUid)
            if (index != exoPlayer.currentPeriodIndex) {
                if (index > exoPlayer.currentPeriodIndex) pendingVideoOutput[periodUid] = frame
                return
            }
        }
        pendingVideoOutput.remove(periodUid)
        applyVideoOutput(frame, periodUid)
        emitState()
    }

    override fun onRenderedFirstFrame(
        eventTime: AnalyticsListener.EventTime,
        output: Any,
        renderTimeMs: Long,
    ) {
        if (!isCurrentEvent(eventTime)) return
        val frame = videoOutput.firstFrameEvent(output, renderTimeMs) ?: return
        // This flag feeds worker health metrics only; it never suppresses public observations.
        if (!firstFrameRendered) {
            firstFrameRendered = true
            metricsCollector.firstFrame(renderTimeMs)
            resetHealthWindow(SystemClock.elapsedRealtime())
        }
        emit(frame)
        emitState()
        refreshStallWatchdog()
    }

    override fun onTracksChanged(eventTime: AnalyticsListener.EventTime, tracks: Tracks) {
        if (!isCurrentEvent(eventTime)) return
        // Analytics may report a reading-ahead Period. Only the playing Period owns public mode.
        if (eventTime.mediaPeriodId?.periodUid != eventTime.currentMediaPeriodId?.periodUid) return
        val currentTimeline = exoPlayer.currentTimeline
        val eventPeriod = eventTime.mediaPeriodId
        if (eventPeriod != null && !currentTimeline.isEmpty &&
            currentTimeline.getUidOfPeriod(exoPlayer.currentPeriodIndex) != eventPeriod.periodUid) return
        if (isDashGap(tracks)) {
            emitState(); return
        }
        if (tracks.groups.isEmpty() && (videoSelection.quality != null || audioIntent != null)) { emitState(); return }
        val audioCatalog: List<YlAudioCandidate>
        val nextSelection = try {
            if (protectedDrm != null) requireProtectedTracks(tracks)
            if (tracks.isTypeSelected(C.TRACK_TYPE_VIDEO)) dolbyDisplay.select(requiresDolbyDisplay(tracks))
            audioCatalog = YlAudioSelectionPolicy.candidates(tracks, dashAudio)
            audioIntent?.let { YlAudioSelectionPolicy.resolve(audioCatalog, it.id) }
            YlVideoSelectionPolicy.reconcile(tracks, videoSelection, hostQualityConstraint, deviceProfile.videoEnvelope)
        } catch (error: YlBoundaryException) {
            status = "error"; currentError = error.kind; lastFailure = error.kind
            emit(YlEngineEvent.Failed(error.kind)); emitState(); return
        }
        videoSelection = nextSelection
        if (dashAudio && tracks.groups.isNotEmpty()) dashContentTracks = tracks
        syncFixedVideoIntent()
        trackSelector.parameters = YlVideoSelectionPolicy.parameters(trackSelector.parameters, tracks, nextSelection)
        val currentUid = if (!currentTimeline.isEmpty) currentTimeline.getUidOfPeriod(exoPlayer.currentPeriodIndex)
            else eventPeriod?.periodUid
        if (currentUid != null && currentUid != renderedPeriod) renderedVideo = null
        pendingVideoOutput.remove(currentUid)?.let { applyVideoOutput(it, currentUid) }
        if (!currentTimeline.isEmpty) {
            pendingVideoOutput.keys.removeAll { currentTimeline.getIndexOfPeriod(it) <= exoPlayer.currentPeriodIndex }
        }
        val audio = audioCatalog.map { candidate ->
            val group = tracks.groups.single { it.mediaTrackGroup === candidate.group }
            val observed = (0 until group.length).firstOrNull { group.isTrackSelected(it) }
            val index = observed ?: candidate.supportedIndices.firstOrNull() ?: 0
            val format = group.getTrackFormat(index)
            AndroidTrackMessage(candidate.id, AndroidTrackKind.AUDIO,
                YlAudioSelectionPolicy.label(format), format.language, format.codecs ?: format.sampleMimeType,
                format.bitrate.valueOrNull()?.toLong(), isSelected = observed != null)
        }
        if (dashVideoFamily != null && tracks.groups.isNotEmpty()) {
            dashVideoCatalog = if (currentTimeline.periodCount > 1) {
                (dashVideoCatalog ?: YlDashVideoCatalog()).also { it.publish(tracks) }
            } else null
        }
        val video = mutableListOf<AndroidTrackMessage>()
        tracks.groups.forEachIndexed { groupIndex, group ->
            if (group.type == C.TRACK_TYPE_VIDEO) for (trackIndex in 0 until group.length) {
                val format = group.getTrackFormat(trackIndex)
                val id = dashVideoCatalog?.idAt(video.size)
                    ?: format.id?.takeIf(String::isNotBlank) ?: "video-$groupIndex-$trackIndex"
                video += AndroidTrackMessage(id, AndroidTrackKind.VIDEO,
                    format.label, format.language, format.codecs ?: format.sampleMimeType,
                    format.bitrate.valueOrNull()?.toLong(), format.width.valueOrNull()?.toLong(),
                    format.height.valueOrNull()?.toLong(), group.isTrackSelected(trackIndex))
            }
        }
        audioTracks = audio
        videoTracks = video
        availableVideoBitrates = tracks.groups.asSequence()
            .filter { it.type == C.TRACK_TYPE_VIDEO }
            .flatMap { group ->
                (0 until group.length).asSequence()
                    .filter(group::isTrackSupported)
                    .map(group::getTrackFormat)
            }
            .mapNotNull { it.bitrate.valueOrNull() }
            .distinct()
            .sortedDescending()
            .toList()
        adaptiveTracks = video.takeIf { (dashAudio || isHls) && it.count { track -> track.isSelected } > 1 }
        if (adaptiveTracks != null) updateAdaptiveTrack()
        else selectedVideoBitrate = video.firstOrNull { it.isSelected }?.bitrate?.toInt()
        emitState()
    }

    override fun onPlayerError(
        eventTime: AnalyticsListener.EventTime,
        error: PlaybackException,
    ) {
        if (!isCurrentEvent(eventTime)) return
        stallWatchdog.cancel()
        if (rtmp && tryRtmpRecovery(error)) return
        // Managed HTTP retries belong to individual resources. Only a missing
        // live sequence can start a fresh window, never an exhausted HTTP hop.
        val windowAttempts = if (managedNetwork) managedWindowRecoveries else reconnectCount
        if (error.errorCode == PlaybackException.ERROR_CODE_BEHIND_LIVE_WINDOW &&
            (!managedNetwork || error.cause is BehindLiveWindowException) &&
            isNetworkHls && protectedDrm == null &&
            hasBeenReady && windowAttempts < configuration.network.maxRetries &&
            liveCatchUp.canResumeAtEdge(exoPlayer.playWhenReady && lifecycle.state.playbackIntended &&
                !lifecycle.state.focusPaused, active, requestedPlaybackSpeed)) {
            // Buffered frames can conceal an expired playlist until well after resume.
            if (managedNetwork) managedWindowRecoveries++
            recordRetry(windowAttempts + 1, 0, SystemClock.elapsedRealtime())
            exoPlayer.seekToDefaultPosition()
            prepareDecoder()
            return
        }
        val failure = mediaFailure(error, decoderPolicy, isHls)
        if (canRetryDecoderInit(error.errorCode, failure) && tryDecoderRecovery(error)) return
        status = "error"
        lastFailureCause = error
        lastFailure = failure
        currentError = failure
        emit(YlEngineEvent.Failed(failure, error))
        emitState()
    }

    private fun rtmpPaused() = !lifecycle.state.playbackIntended || lifecycle.state.focusPaused
    /** All retry admission and pause transitions run on the owned application Handler. */
    private fun syncRtmpDemand() {
        if (!rtmp) return
        val paused = rtmpPaused()
        sourceFactory.setPlaybackPaused(paused)
        // The failed media epoch no longer sends usable Media3 callbacks.
        // During backoff, demand alone determines whether we are waiting for media.
        if (rtmpRecoveryPending && active && !disposed && !stopped) {
            val next = if (paused) "paused" else "buffering"
            val changed = status != next
            status = next
            updateBufferTiming(Player.STATE_BUFFERING, SystemClock.elapsedRealtime(), paused)
            // A newly reserved retry publishes its own snapshot via recordRetry.
            if (changed && (paused || rtmpPendingFailure == null)) emitState()
        }
        if (paused) {
            if (rtmpRecovery.committed && hasBeenReady) rtmpLiveMode.paused()
            if (rtmpBackoffTicket != null) {
                rtmpBackoffTicket?.let(handler::removeCallbacks)
                rtmpBackoffRemainingMs = (rtmpBackoffDueMs - SystemClock.elapsedRealtime()).coerceAtLeast(0)
                rtmpBackoffTicket = null
            }
        } else if (active && !disposed && !stopped) {
            if (rtmpPendingFailure != null) reserveRtmpRecovery()
            scheduleRtmpBackoff()
        }
    }
    private fun cancelRtmpWork() {
        if (!rtmp) return
        rtmpBackoffTicket?.let(handler::removeCallbacks); rtmpBackoff = null
        rtmpBackoffTicket = null; rtmpPendingFailure = null
        mediaEpoch = rtmpRecovery.invalidate()
    }
    private fun tryRtmpRecovery(error: PlaybackException): Boolean {
        if (!active || disposed || stopped) return false
        val typed = error.boundedCauses().filterIsInstance<YlRtmpException>().firstOrNull() ?: return false
        if (!rtmpRecovery.canRecover(typed.kind, typed.transient)) return false
        cancelRtmpWork()
        sourceFactory.cancelAll()
        currentError = null; lastFailure = null; lastFailureCause = null
        rtmpPendingFailure = typed
        syncRtmpDemand()
        return true
    }
    private fun reserveRtmpRecovery() {
        val failure = rtmpPendingFailure ?: return
        val delay = checkNotNull(rtmpRecovery.next(failure.kind, failure.transient))
        rtmpPendingFailure = null
        val epoch = mediaEpoch
        rtmpBackoffRemainingMs = delay
        recordRetry(rtmpRecovery.attempts, delay, SystemClock.elapsedRealtime(), YlFailureDescription(failure.kind))
        rtmpBackoff = object : Runnable {
            override fun run() {
                if (rtmpBackoff !== this) return
                rtmpBackoffRemainingMs = 0
                if (rtmpPaused()) return // Keep the same reserved continuation for play().
                rtmpBackoff = null
                if (!disposed && !stopped && active && mediaEpoch == epoch) restartFlvEpoch()
            }
        }
    }
    private fun scheduleRtmpBackoff() {
        val pending = rtmpBackoff ?: return
        if (rtmpBackoffTicket != null) return
        rtmpBackoffDueMs = SystemClock.elapsedRealtime() + rtmpBackoffRemainingMs
        val ticket = object : Runnable {
            override fun run() {
                if (rtmpBackoffTicket !== this) return
                rtmpBackoffTicket = null
                pending.run()
            }
        }
        rtmpBackoffTicket = ticket
        handler.postDelayed(ticket, rtmpBackoffRemainingMs)
    }
    private fun refreshRtmpLiveHeadIfNeeded() {
        if (!rtmp || !active || disposed || stopped || status == "error" || rtmpRecoveryPending) return
        val stalled = rtmpLiveMode.stalled(SystemClock.elapsedRealtime(), exoPlayer.currentPosition,
            rtmpRecovery.committed && hasBeenReady && !rtmpPaused() && exoPlayer.playWhenReady &&
                exoPlayer.playbackState == Player.STATE_READY &&
                exoPlayer.playbackSuppressionReason == Player.PLAYBACK_SUPPRESSION_REASON_NONE)
        if (!stalled && !rtmpLiveMode.shouldRefresh(liveMode == AndroidLivePlaybackMode.LOW_LATENCY,
                !rtmpPaused(), (exoPlayer.bufferedPosition - exoPlayer.currentPosition).coerceAtLeast(0),
                loadControl.currentProfile.maxBufferMs)) return
        if (!rtmpRecovery.reserveLiveRefresh()) {
            status = "error"; currentError = YlFailureKind.RESOURCE_EXHAUSTED; lastFailure = currentError
            sourceFactory.cancelAll(); exoPlayer.pause()
            emit(YlEngineEvent.Failed(YlFailureKind.RESOURCE_EXHAUSTED)); emitState()
            return
        }
        recordRetry(rtmpRecovery.attempts, 0, SystemClock.elapsedRealtime())
        restartFlvEpoch()
    }

    /** A fresh media source/extractor, never a new FLV header inside an existing extractor. */
    private fun restartFlvEpoch() {
        httpFlvResume.clear()
        rtmpLiveMode.refreshed()
        outputObserver.invalidate()
        pendingVideoOutput.clear()
        cancelRtmpWork()
        sourceFactory.cancelAll()
        sourceGeneration++
        decoderAttemptStartedAtMs = Long.MAX_VALUE
        decoderName = null
        firstFrameRendered = false; hasBeenReady = false
        currentError = null; lastFailure = null; lastFailureCause = null; status = "opening"
        audioTracks = emptyList()
        dashContentTracks = null
        if (videoSelection.quality == null) videoTracks = emptyList()
        resetDecoderGate()
        val item = MediaItem.Builder().setMediaId(identity.sessionId).setUri(Uri.parse(source.locator))
            .setMimeType("video/x-flv").setTag(mediaEpoch).build()
        exoPlayer.stop(); exoPlayer.clearMediaItems()
        exoPlayer.setMediaSource(sourceFactory.create(context, item), 0L)
        videoOutput.attach(sourceGeneration, sourceGeneration, ::attachSurface)
        prepareDecoder()
        exoPlayer.playWhenReady = lifecycle.state.playbackIntended
        emitState()
    }

    private fun tryDecoderRecovery(error: PlaybackException): Boolean {
        if (videoSelection.quality != null || !active || managedNetwork || rtmp) return false
        val failedFormat = (error as? androidx.media3.exoplayer.ExoPlaybackException)?.rendererFormat
        val selected = if (adaptiveTracks != null && failedFormat != null) {
            val failedBitrate = if (isHls) with(failedFormat) {
                hlsVariant(id, bitrate, width.toLong(), height.toLong())?.bitrate?.toInt()
            } else failedFormat.bitrate
            failedBitrate?.takeIf { it in availableVideoBitrates } ?: return false
        } else selectedVideoBitrate ?: return false
        val lowerBitrate = availableVideoBitrates.firstOrNull { it < selected } ?: return false
        if (
            decoderRecovery(
                isAdaptive = availableVideoBitrates.size > 1,
                previousRetries = decoderRetryCount,
            ) != YlDecoderRecovery.DOWNGRADE_ONCE
        ) {
            return false
        }
        decoderRetryCount += 1
        adaptiveDowngradeCount += 1
        adaptiveBitrateCeiling = lowerBitrate
        applyTrackConstraints()
        status = "opening"
        currentError = null
        prepareDecoder()
        emitState()
        refreshStallWatchdog()
        return true
    }

    private fun maybeEvaluateHealth(memoryPressure: Boolean = false, liveModeChanged: Boolean = false) {
        if (rtmp) { refreshRtmpLiveHeadIfNeeded(); return }
        if (!hasBeenReady || status == "error") return
        val nowMs = SystemClock.elapsedRealtime()
        if (!exoPlayer.playWhenReady || (status != "playing" && status != "ready" && status != "buffering")) {
            resetHealthWindow(nowMs)
            healthMonitor.discardObservation()
            if (!memoryPressure) return
        }
        val startedAtMs = healthWindowStartedAtMs ?: nowMs.also(::resetHealthWindow)
        if (!memoryPressure && !liveModeChanged && nowMs - lastHealthEvaluationMs < 1_000L) return
        lastHealthEvaluationMs = nowMs
        val elapsedMs = max(0L, nowMs - startedAtMs)
        val currentRebufferDuration = rebufferDurationMs +
            (bufferingStartedAtMs?.let { nowMs - it } ?: 0L)
        val bufferedDuration = max(0L, exoPlayer.bufferedPosition - exoPlayer.currentPosition)
        val canDowngrade = nextLowerBitrate() != null
        val profile = loadControl.currentProfile
        val frames = videoFrameCounter.snapshot()
        val liveOffsetMs = normalizedLiveOffset()
        val action = healthMonitor.record(
            YlHealthSample(
                nowMs = nowMs,
                elapsedMs = elapsedMs,
                droppedFrames = if (frames.observed) (frames.dropped - healthWindowFrames.dropped)
                    .coerceIn(0, Int.MAX_VALUE.toLong()).toInt() else droppedVideoFrames - healthWindowDroppedFrames,
                renderedFrames = if (frames.observed) (frames.rendered - healthWindowFrames.rendered)
                    .coerceIn(0, Int.MAX_VALUE.toLong()).toInt() else null,
                rebufferCount = rebufferCount - healthWindowRebufferCount,
                rebufferDurationMs = currentRebufferDuration - healthWindowRebufferDurationMs,
                memoryPressure = memoryPressure,
                canDowngrade = canDowngrade,
                hasRebufferLimit = rebufferBitrateCeiling != null,
                canCatchUp = liveCatchUp.canCatchUp(
                    liveMode == AndroidLivePlaybackMode.LOW_LATENCY,
                    exoPlayer.playWhenReady, active, requestedPlaybackSpeed,
                ),
                sourceClass = sourceClass,
                liveOffsetMs = liveOffsetMs,
                hlsSeekBacklogMs = hlsSeekBacklogMs(liveOffsetMs),
                bufferedDurationMs = bufferedDuration,
                targetLiveOffsetMs = (profile.minBufferMs + profile.maxBufferMs) / 2L,
                maxBufferMs = profile.maxBufferMs,
                reconnectCount = reconnectCount,
                maxRetries = configuration.network.maxRetries,
            ),
        )
        applyRecoveryAction(action)
        if (elapsedMs >= 30_000L) resetHealthWindow(nowMs)
    }

    private fun resetHealthWindow(nowMs: Long) {
        healthWindowStartedAtMs = nowMs
        healthWindowFrames = videoFrameCounter.snapshot()
        healthWindowDroppedFrames = droppedVideoFrames
        healthWindowRebufferCount = rebufferCount
        healthWindowRebufferDurationMs = rebufferDurationMs +
            (bufferingStartedAtMs?.let { (nowMs - it).coerceAtLeast(0) } ?: 0L)
    }

    private fun nextLowerBitrate(): Int? {
        if (videoSelection.quality != null) return null
        val selected = listOfNotNull(selectedVideoBitrate, adaptiveBitrateCeiling, memoryBitrateCeiling, rebufferBitrateCeiling)
            .minOrNull() ?: return null
        return availableVideoBitrates.firstOrNull { it < selected }
    }

    private fun applyRecoveryAction(action: YlRecoveryAction) {
        if (rtmp) return
        when (action) {
            YlRecoveryAction.None -> Unit
            YlRecoveryAction.ClearRebufferLimit -> {
                rebufferBitrateCeiling = null
                applyTrackConstraints()
            }
            YlRecoveryAction.LimitForMemory, YlRecoveryAction.LimitForRebuffer, YlRecoveryAction.DowngradeOneStep -> {
                val lowerBitrate = nextLowerBitrate()
                if (lowerBitrate != null) {
                    when (action) {
                        YlRecoveryAction.LimitForMemory -> memoryBitrateCeiling = lowerBitrate
                        YlRecoveryAction.LimitForRebuffer -> rebufferBitrateCeiling = lowerBitrate
                        else -> adaptiveBitrateCeiling = lowerBitrate
                    }
                    adaptiveDowngradeCount += 1
                    applyTrackConstraints()
                }
            }
            YlRecoveryAction.SeekLiveEdge -> {
                exoPlayer.setPlaybackSpeed(requestedPlaybackSpeed)
                exoPlayer.seekToDefaultPosition()
            }
            YlRecoveryAction.ReconnectLiveHead -> {
                // The pending resource owns its retries. Do not restart it or invent a source
                // timeout while its managed request budget still has scheduled work.
                if (managedNetwork) return
                reconnectCount += 1
                restartFlvEpoch()
                refreshStallWatchdog()
            }
            is YlRecoveryAction.SetCatchUpSpeed -> {
                if (requestedPlaybackSpeed == 1f) exoPlayer.setPlaybackSpeed(action.speed.coerceAtMost(1.03f))
            }
            is YlRecoveryAction.Fail -> failWith(action.error)
        }
    }

    private fun failWith(error: YlStableError, diagnostic: String? = null) {
        stallWatchdog.cancel()
        val kind = when (error.category) {
            "network" -> YlFailureKind.NETWORK_FAILED
            "decoderUnsupported" -> YlFailureKind.DECODER_UNSUPPORTED
            "decoderFailure" -> YlFailureKind.DECODER_UNAVAILABLE
            else -> YlFailureKind.PLATFORM_FAILURE
        }
        status = "error"; currentError = kind; lastFailure = kind
        exoPlayer.pause()
        emit(YlEngineEvent.Failed(kind)); emitState()
    }

    private fun refreshStallWatchdog() {
        // Managed HTTP owns hop/header/body timing; a source watchdog is not a second request timer.
        if (managedNetwork || rtmp) { stallWatchdog.cancel(); return }
        val generation = sourceGeneration
        stallWatchdog.update(
            active = active,
            wantsToPlay = exoPlayer.playWhenReady,
            hasCurrentItem = exoPlayer.currentMediaItem != null,
            isBuffering = exoPlayer.playbackState == Player.STATE_BUFFERING,
            firstFrameRendered = firstFrameRendered,
            timeoutMs = configuration.network.readTimeoutMs.toLong(),
            rebufferRetries = if (dashVideoFamily != null && source.kind == AndroidSourceKind.NETWORK &&
                !sourceIsLive && !exoPlayer.isCurrentMediaItemLive) sourceFactory.mediaRetryCount else 0,
            playbackState = status,
        ) { error, diagnostic ->
            if (generation == sourceGeneration && active && status != "error") {
                failWith(error, diagnostic)
            }
        }
    }

    fun handleRunningLowMemory(limitVideo: Boolean = true) {
        if (disposed || !active || stopped) return
        loadControl.shrinkForMemoryPressure()
        if (limitVideo) maybeEvaluateHealth(memoryPressure = true)
        emitState()
    }

    override fun onVideoDecoderInitialized(
        eventTime: AnalyticsListener.EventTime,
        decoderName: String,
        initializedTimestampMs: Long,
        initializationDurationMs: Long,
    ) {
        if (!isCurrentEvent(eventTime)) return
        if (initializedTimestampMs < decoderAttemptStartedAtMs) return
        if (protectedSelector != null && !protectedSelector.provesInitialized(decoderName)) {
            status = "error"; lastFailure = YlFailureKind.DRM_PROTECTION_INSUFFICIENT; currentError = lastFailure
            exoPlayer.pause(); emit(YlEngineEvent.Failed(YlFailureKind.DRM_PROTECTION_INSUFFICIENT)); return
        }
        // Both DASH renderers initialize codecs. Validate each one, but publish
        // only the decoder that supplied the current Period's surface output.
        if (!prewarmDash) this.decoderName = decoderName
        run {
            if (!decoderEvidence.allowsPlayback(decoderPolicy, decoderName)) {
                status = "error"; lastFailure = YlFailureKind.DECODER_UNAVAILABLE; currentError = lastFailure
                exoPlayer.pause()
                emit(YlEngineEvent.Failed(YlFailureKind.DECODER_UNAVAILABLE))
            } else finishDecoderInspection()
        }
        emitState()
    }

    override fun onDroppedVideoFrames(
        eventTime: AnalyticsListener.EventTime,
        droppedFrames: Int,
        elapsedMs: Long,
    ) {
        if (!isCurrentEvent(eventTime)) return
        droppedVideoFrames += droppedFrames
        metricsCollector.dropped(droppedFrames)
    }

    override fun onAudioPositionAdvancing(eventTime: AnalyticsListener.EventTime, playoutStartSystemTimeMs: Long) {
        if (useMiTvPlatformRate && requestedPlaybackSpeed == 3f && isCurrentEvent(eventTime)) {
            android.util.Log.d("YlPlayer", "Mi TV 3x audio advancing playoutStartSystemTimeMs=$playoutStartSystemTimeMs")
        }
    }

    override fun onAudioUnderrun(
        eventTime: AnalyticsListener.EventTime,
        bufferSize: Int,
        bufferSizeMs: Long,
        elapsedSinceLastFeedMs: Long,
    ) {
        if (!isCurrentEvent(eventTime)) return
        audioUnderruns += 1
        if (useMiTvPlatformRate && requestedPlaybackSpeed == 3f) {
            android.util.Log.d("YlPlayer", "Mi TV 3x audio underrun count=$audioUnderruns " +
                "bufferMs=$bufferSizeMs sinceLastFeedMs=$elapsedSinceLastFeedMs")
        }
        metricsCollector.underrun()
    }

    private fun recordRetry(
        attempt: Int,
        delayMs: Long,
        occurredAtMs: Long,
        failure: YlFailureDescription = YlFailureDescription(YlFailureKind.NETWORK_FAILED),
    ) {
        if (disposed) return
        reconnectCount += 1
        metricsCollector.retry()
        emit(YlEngineEvent.Retry(attempt.toLong(), delayMs, occurredAtMs, failure))
        emitState()
    }

    // Long segments can put the default start more than one buffer behind
    // the edge. An automatic jump must not rewind or spend the seek cooldown.
    private fun hlsSeekBacklogMs(measured: Long?): Long? {
        if (!isNetworkHls) return measured
        val timeline = exoPlayer.currentTimeline
        val index = exoPlayer.currentMediaItemIndex
        if (index !in 0 until timeline.windowCount) return measured
        val window = timeline.getWindow(index, Timeline.Window(), 0L)
        val position = exoPlayer.currentPosition
        val target = window.defaultPositionMs
        if (!window.isLive || !window.isDynamic || window.isPlaceholder || target <= position) return null
        if (measured != null) return measured
        // Without PROGRAM-DATE-TIME only the distance to published media is
        // known. Use it for a forward jump, never for metrics or rate control.
        val duration = window.durationMs
        if (!window.isSeekable || duration <= 0 || target !in 0L..duration) return null
        // A sliding HLS window can overtake the cached playhead while paused.
        // Accept negative window time only if it still maps into this period.
        if (position < 0 && (exoPlayer.currentPeriodIndex != window.firstPeriodIndex ||
                position < -(window.positionInFirstPeriodUs / 1_000L))) return null
        return duration - position
    }

    private fun normalizedLiveOffset(): Long? {
        if (rtmp) return null
        val measured = exoPlayer.currentLiveOffset.takeUnless { it == C.TIME_UNSET }?.coerceAtLeast(0L) ?: return null
        if (!isNetworkHls || !exoPlayer.isCurrentMediaItemLive ||
            !exoPlayer.isCurrentMediaItemDynamic) return measured
        // A device clock behind PROGRAM-DATE-TIME can put the calculated edge
        // before already published segments. Both positions below use the same
        // moving window, so their difference is a clock-independent lower bound.
        val duration = exoPlayer.duration
        val position = exoPlayer.currentPosition
        if (position !in 0L..duration) return measured
        val published = duration - position
        if (measured <= published) return published
        // Between playlist updates allow one target segment beyond the last
        // published sample. A fast device clock must not invent a backlog.
        val playlist = (exoPlayer.currentManifest as? HlsManifest)?.mediaPlaylist ?: return measured
        val targetMs = playlist.targetDurationUs / 1_000L
        return if (targetMs > 0 && measured - published > targetMs) published + targetMs else measured
    }

    private fun timeline(): AndroidTimelineMessage {
        val observedPosition = if (active) max(0L, exoPlayer.currentPosition) else savedPositionMs
        val duration = if (rtmp) null else exoPlayer.duration.takeUnless { it == C.TIME_UNSET || it < 0 }
        // AudioTrack drain / application callback latency may let Media3's clock
        // extrapolate past a finite declaration. Public programme coordinates stay
        // inside that window; mediaClockPositionMs retains the native observation.
        val end = duration.takeIf { dashVideoFamily != null }
        val position = end?.let { minOf(observedPosition, it) } ?: observedPosition
        val buffered = if (active) max(position, exoPlayer.bufferedPosition) else position
        val live = sourceIsLive || exoPlayer.isCurrentMediaItemLive
        val offset = normalizedLiveOffset()
        return AndroidTimelineMessage(position, duration,
            end?.let { minOf(buffered, it) } ?: buffered,
            !rtmp && exoPlayer.isCurrentMediaItemSeekable, live,
            if (live && offset != null) offset <= 2_000L else null, offset,
            if (live && exoPlayer.isCurrentMediaItemSeekable && duration != null) AndroidDvrWindowMessage(0, duration) else null)
    }
    fun emitState() {
        if (disposed || resetting) return
        val timeline = timeline()
        // A retained texture can still hold the previous Period's final frame.
        // Null geometry makes the public view render its blank/placeholder layer.
        val geometry = visibleVideoGeometry()
        publishedVideoGeometry = geometry
        val fixedId = videoSelection.quality?.let { dashVideoCatalog?.publicId(it) }
        emit(YlEngineEvent.Snapshot(YlEngineSnapshot(
            when (status) {
                "idle" -> AndroidPlaybackStatus.IDLE
                "ready" -> AndroidPlaybackStatus.READY
                "playing" -> AndroidPlaybackStatus.PLAYING
                "paused" -> AndroidPlaybackStatus.PAUSED
                "buffering" -> AndroidPlaybackStatus.BUFFERING
                "completed" -> AndroidPlaybackStatus.COMPLETED
                "error" -> AndroidPlaybackStatus.FAILED
                else -> AndroidPlaybackStatus.LOADING
            }, timeline, geometry, audioTracks.toList(), videoTracks.toList(),
            decoderEvidence.mode(decoderName), decoderName, metrics(timeline), hasBeenReady,
            livePlayback = livePlaybackState(timeline.isLive),
            videoSelection = if (fixedId == null) videoSelection.message() else AndroidVideoSelectionMessage(fixedId, videoSelection.reason),
            decoderReadyWhilePaused = status == "paused" && active && !stopped &&
                exoPlayer.playbackState == Player.STATE_READY)))
    }
    private fun visibleVideoGeometry(): AndroidVideoGeometryMessage? {
        if (isDashGap(exoPlayer.currentTracks)) return null
        val geometry = if (localHdrView) videoGeometry?.copy(useNativeSurface = true) else videoGeometry
        val coverage = videoCoverage ?: return geometry
        val timeline = exoPlayer.currentTimeline
        if (timeline.isEmpty) return null
        val period = timeline.getPeriod(exoPlayer.currentPeriodIndex, Timeline.Period())
        val positionUs = Math.multiplyExact(exoPlayer.currentPosition, 1000L) - period.positionInWindowUs
        return geometry.takeIf { coverage.contains(positionUs) }
    }

    private fun emitPositionDelta(sample: AndroidTimelineMessage?): Long? {
        if (disposed || stopped || resetting) return null
        val timeline = sample ?: timeline()
        if (visibleVideoGeometry() != publishedVideoGeometry) emitState()
        emit(YlEngineEvent.Tick(timeline, metrics(timeline)))
        return timeline.positionMs
    }
    private fun mediaClockPositionMs(): Long? {
        if (!active || !hasBeenReady || exoPlayer.currentTimeline.isEmpty) return null
        // currentPosition is window-relative and may stay negative while cached
        // live media is still playing. Observe the native period clock without
        // changing the public timeline/seek coordinate system or moving playback.
        val period = exoPlayer.currentTimeline.getPeriod(exoPlayer.currentPeriodIndex, Timeline.Period())
        return (exoPlayer.currentPosition - period.positionInWindowMs).coerceAtLeast(0)
    }

    private fun metrics(timeline: AndroidTimelineMessage) = metricsCollector.snapshot(SystemClock.elapsedRealtime(),
        if (active && hasBeenReady) (timeline.bufferedPositionMs - timeline.positionMs).coerceAtLeast(0) else null,
        timeline.liveOffsetMs).copy(mediaClockPositionMs = mediaClockPositionMs(), networkBytesReceived = networkBytes?.bytesReceived)

    override fun onVideoEnabled(eventTime: AnalyticsListener.EventTime, decoderCounters: androidx.media3.exoplayer.DecoderCounters) {
        if (!isCurrentEvent(eventTime)) return
        videoFrameCounter.enabled(decoderCounters)
        metricsCollector.videoEnabled()
    }
    override fun onVideoDisabled(eventTime: AnalyticsListener.EventTime, decoderCounters: androidx.media3.exoplayer.DecoderCounters) {
        if (isCurrentEvent(eventTime)) videoFrameCounter.disabled(decoderCounters)
    }
    override fun onAudioEnabled(eventTime: AnalyticsListener.EventTime, decoderCounters: androidx.media3.exoplayer.DecoderCounters) {
        if (isCurrentEvent(eventTime)) metricsCollector.audioEnabled()
    }
    override fun onTimelineChanged(timeline: Timeline, reason: Int) {
        staticVodMeter?.update(timeline)
    }

    override fun onBandwidthEstimate(eventTime: AnalyticsListener.EventTime, totalLoadTimeMs: Int, totalBytesLoaded: Long, bitrateEstimate: Long) {
        if (!isCurrentEvent(eventTime)) return
        metricsCollector.bandwidth(staticVodMeter?.estimate(bitrateEstimate) ?: bitrateEstimate)
        speedDiagnostics.transfer(eventTime.realtimeMs, totalLoadTimeMs, totalBytesLoaded)
    }

    /** false quarantines the worker and outputs: release timeout does not prove relinquishment. */
    fun dispose(): Boolean {
        if (disposed) return acknowledgement.isSafe
        dolbyDisplay.detach()
        lifecycle.reduce(YlLifecycleEvent.DISPOSE)
        stallWatchdog.cancel()
        disposed = true
        sourceGeneration += 1
        outputObserver.invalidate()
        cancelFocusGrace()
        handler.removeCallbacksAndMessages(null)
        cancelRtmpWork()
        sourceFactory.close()
        // Keep the Player.Listener installed until release returns: timeout is a listener event.
        if (::exoPlayer.isInitialized) {
            acknowledgement.perform { videoOutput.detach(::clearSurface) }
            acknowledgement.perform { exoPlayer.release() }
        }
        if (!acknowledgement.isSafe) return false
        videoOutput.dispose { }
        return true
    }

    private fun cancelFocusGrace() {
        handler.removeCallbacks(focusGraceRunnable)
    }

    private fun acceptsCurrentCallbacks(): Boolean =
        !disposed && !resetting && !stopped &&
            exoPlayer.currentMediaItem?.mediaId == identity.sessionId

    private fun isCurrentEvent(eventTime: AnalyticsListener.EventTime): Boolean {
        if (!acceptsCurrentCallbacks()) return false
        if (eventTime.timeline.isEmpty || eventTime.windowIndex == C.INDEX_UNSET) {
            if (rtmp) return false
            return exoPlayer.currentMediaItem?.mediaId == identity.sessionId
        }
        return runCatching {
            val item = eventTime.timeline
                .getWindow(eventTime.windowIndex, Timeline.Window())
                .mediaItem
            item.mediaId == identity.sessionId && (!rtmp || item.localConfiguration?.tag == mediaEpoch)
        }.getOrDefault(false)
    }
}

private fun Int.valueOrNull(): Int? = takeUnless { it == C.LENGTH_UNSET }
internal fun canRetryDecoderInit(errorCode: Int, failure: YlFailureKind): Boolean =
    errorCode == PlaybackException.ERROR_CODE_DECODER_INIT_FAILED && failure == YlFailureKind.DECODER_UNAVAILABLE

internal fun mediaFailure(error: PlaybackException, decoderPolicy: AndroidDecoderPolicy, isHls: Boolean = false): YlFailureKind {
    return mediaFailure(error.errorCode, error.cause, decoderPolicy, isHls)
}
internal fun mediaFailure(errorCode: Int, cause: Throwable?, decoderPolicy: AndroidDecoderPolicy, isHls: Boolean = false): YlFailureKind {
    cause?.boundedCauses()?.filterIsInstance<YlRtmpException>()?.firstOrNull()?.let { return it.kind }
    cause?.boundedCauses()?.firstOrNull { it is YlBoundaryException }?.let {
        return (it as YlBoundaryException).kind
    }
    if (cause?.boundedCauses()?.any { it is java.util.concurrent.CancellationException } == true) {
        return YlFailureKind.LOAD_CANCELLED
    }
    // Media3 groups protection, expiry and other policies under 6005. The
    // renderer cause can be more specific, even under a decoder error code.
    cause?.boundedCauses()?.firstNotNullOfOrNull { it.cryptoFailure() }?.let { return it }
    if (cause?.boundedCauses()?.any { it is java.net.UnknownHostException } == true) return YlFailureKind.NETWORK_DNS_FAILED
    if (cause?.boundedCauses()?.any { it is androidx.media3.datasource.HttpDataSource.InvalidResponseCodeException && it.responseCode == 403 } == true) {
        return YlFailureKind.NETWORK_HTTP_FORBIDDEN
    }
    return when (errorCode) {
    PlaybackException.ERROR_CODE_DRM_LICENSE_EXPIRED -> YlFailureKind.DRM_LICENSE_EXPIRED
    PlaybackException.ERROR_CODE_DRM_DISALLOWED_OPERATION,
    PlaybackException.ERROR_CODE_DRM_SYSTEM_ERROR -> YlFailureKind.DRM_SESSION_FAILED
    PlaybackException.ERROR_CODE_DECODING_FORMAT_UNSUPPORTED -> if (decoderPolicy == AndroidDecoderPolicy.HARDWARE_REQUIRED) YlFailureKind.DECODER_UNAVAILABLE else YlFailureKind.DECODER_UNSUPPORTED
    PlaybackException.ERROR_CODE_DECODER_INIT_FAILED, PlaybackException.ERROR_CODE_DECODING_FAILED -> YlFailureKind.DECODER_UNAVAILABLE
    PlaybackException.ERROR_CODE_IO_FILE_NOT_FOUND -> YlFailureKind.SOURCE_MISSING
    in 2000..2999 -> YlFailureKind.NETWORK_FAILED
    // The native HLS fallback would fetch the same malformed playlist again
    // and could misreport an invalid variant as an unavailable decoder.
    PlaybackException.ERROR_CODE_PARSING_MANIFEST_MALFORMED ->
        if (isHls) YlFailureKind.SOURCE_INVALID else YlFailureKind.CONTAINER_UNSUPPORTED
    in 3000..3999 -> YlFailureKind.CONTAINER_UNSUPPORTED
    else -> YlFailureKind.PLATFORM_FAILURE
    }
}
private fun formatHint(format: AndroidMediaFormat): String = when (format) {
    AndroidMediaFormat.MPEG_TS -> "mpegTs"
    AndroidMediaFormat.MPEG_PS -> "mpegPs"
    else -> format.name.lowercase()
}
private fun mediaMimeType(format: AndroidMediaFormat): String? = when (format) {
    AndroidMediaFormat.HLS -> "application/x-mpegURL"
    AndroidMediaFormat.DASH -> "application/dash+xml"
    AndroidMediaFormat.MP4 -> "video/mp4"
    AndroidMediaFormat.MOV -> "video/quicktime"
    AndroidMediaFormat.MATROSKA -> "video/x-matroska"
    AndroidMediaFormat.WEBM -> "video/webm"
    AndroidMediaFormat.MPEG_TS -> "video/mp2t"
    AndroidMediaFormat.MPEG_PS -> "video/mp2p"
    AndroidMediaFormat.FLV -> "video/x-flv"
    AndroidMediaFormat.AVI -> "video/x-msvideo"
    else -> null
}

/** Media3 1.11 applies rotation itself. Format is coded geometry; VideoSize is renderer output.
 * Preserve VideoSize's unapplied rotation (always zero in this pinned version), never Format rotation. */
@Suppress("DEPRECATION")
internal fun media3VideoGeometry(size: VideoSize, format: androidx.media3.common.Format?): AndroidVideoGeometryMessage? {
    if (size.width <= 0 || size.height <= 0) return null
    val rendered = AndroidSizeMessage(size.width.toDouble(), size.height.toDouble())
    val coded = format?.takeIf { it.width > 0 && it.height > 0 }?.let { AndroidSizeMessage(it.width.toDouble(), it.height.toDouble()) } ?: rendered
    return AndroidVideoGeometryMessage(coded, rendered,
        size.pixelWidthHeightRatio.toDouble().takeIf { it.isFinite() && it > 0 } ?: 1.0,
        size.unappliedRotationDegrees.toLong())
}

/** A declared protected delivery cannot turn into successful clear playback. */
internal fun requireProtectedTracks(tracks: Tracks) {
    val selected = tracks.groups.flatMap { group -> (0 until group.length)
        .filter { group.isTrackSelected(it) }.map { group.type to group.getTrackFormat(it) } }
    val video = selected.filter { it.first == C.TRACK_TYPE_VIDEO }
    val protected = if (video.isNotEmpty()) video else selected.filter { it.first == C.TRACK_TYPE_AUDIO }
    if (protected.isEmpty()) return // Track discovery is not ready yet; no admission follows here.
    if (protected.any { (_, format) -> format.drmInitData?.let { drm ->
        (0 until drm.schemeDataCount).none { drm[it].uuid == YL_WIDEVINE_UUID }
    } != false }) throw YlBoundaryException(YlFailureKind.DRM_CONFIG_INVALID)
}

// Qualified independently from TV tunneling and adaptive loading. This path
// does not apply to protected video or to a phone's ordinary SDR playback.
internal const val LOCAL_HDR_FIRMWARE = "google/raven/raven:16/CP1A.260405.005/15001963:user/release-keys"

internal fun prefersHdrSurface(
    fingerprint: String?, decoder: String?, mime: String?, transfer: Int?, rotation: Int,
): Boolean = fingerprint == LOCAL_HDR_FIRMWARE &&
    decoder == "c2.exynos.hevc.decoder" && mime == "video/hevc" &&
    transfer == C.COLOR_TRANSFER_ST2084 && rotation == 0
