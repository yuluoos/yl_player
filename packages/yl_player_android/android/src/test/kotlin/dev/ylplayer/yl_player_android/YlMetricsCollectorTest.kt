package dev.ylplayer.yl_player_android

import android.content.Context
import android.os.Handler
import android.os.Process
import androidx.media3.common.*
import androidx.media3.exoplayer.*
import dev.ylplayer.yl_player_android.pigeon.*
import org.mockito.Mockito.*
import kotlin.test.*

class YlMetricsCollectorTest {
    @Test fun `lifecycle preparation preserves prior stalls and only counts new stalls after ready`() = withCore { core, player, events ->
        val metrics = YlMetricsCollector().apply { start(0, true) }
        core.field("metricsCollector", metrics)
        core.field("active", true)
        val item = MediaItem.Builder().setMediaId("test").build()
        `when`(player.currentMediaItem).thenReturn(item)
        fun state(at: Long, state: Int) {
            `when`(android.os.SystemClock.elapsedRealtime()).thenReturn(at)
            val time = androidx.media3.exoplayer.analytics.AnalyticsListener.EventTime(
                at, Timeline.EMPTY, 0, null, 0, Timeline.EMPTY, 0, null, 0, 0)
            core.onPlaybackStateChanged(time, state)
        }
        state(100, Player.STATE_READY)
        state(200, Player.STATE_BUFFERING)
        `when`(android.os.SystemClock.elapsedRealtime()).thenReturn(250L)
        core.releaseForLifecycle()
        core.restoreAfterForeground()
        state(1000, Player.STATE_BUFFERING)
        state(1200, Player.STATE_READY)
        val restored = events.lastSnapshot().metrics
        assertEquals(100L, restored.loadToReadyMs)
        assertEquals(1L, restored.rebufferCount)
        assertEquals(50L, restored.rebufferDurationMs)
        state(1300, Player.STATE_BUFFERING)
        state(1400, Player.STATE_READY)
        assertEquals(2L, events.lastSnapshot().metrics.rebufferCount)
        assertEquals(150L, events.lastSnapshot().metrics.rebufferDurationMs)
    }

    @Test fun `live clock preserves real progress behind the sliding window without inventing pause progress`() = withCore { core, player, events ->
        core.field("active", true)
        core.field("hasBeenReady", true)
        core.field("sourceClass", YlSourceClass.HLS_LIVE)
        core.field("sourceIsLive", true)
        var offsetMs = 40_000L
        val nativeTimeline = mock(Timeline::class.java)
        `when`(nativeTimeline.isEmpty).thenReturn(false)
        `when`(nativeTimeline.getPeriod(anyInt(), any(Timeline.Period::class.java))).thenAnswer {
            (it.arguments[1] as Timeline.Period).set(null, "period", 0, C.TIME_UNSET, -offsetMs * 1000)
        }
        `when`(player.currentTimeline).thenReturn(nativeTimeline)
        `when`(player.currentPosition).thenReturn(-28_000L)
        core.emitState()
        assertEquals(0L, events.lastSnapshot().timeline.positionMs)
        assertEquals(12_000L, events.lastSnapshot().metrics.mediaClockPositionMs)
        `when`(player.currentPosition).thenReturn(-27_000L)
        core.emitState()
        assertEquals(13_000L, events.lastSnapshot().metrics.mediaClockPositionMs)
        // A paused clock does not advance just because the playlist window moves.
        offsetMs = 50_000L
        `when`(player.currentPosition).thenReturn(-37_000L)
        core.emitState()
        assertEquals(13_000L, events.lastSnapshot().metrics.mediaClockPositionMs)
        // A new native timeline has a new epoch; never accumulate guessed progress.
        offsetMs = 0L
        `when`(player.currentPosition).thenReturn(0L)
        core.emitState()
        assertEquals(0L, events.lastSnapshot().metrics.mediaClockPositionMs)
    }

    @Test fun `three times speed with sustained frame drops keeps a fixed video playing`() = withCore { core, player, events ->
        core.setPlaybackSpeed(3.0)
        core.field("active", true)
        core.field("hasBeenReady", true)
        core.field("status", "playing")
        core.field("healthWindowStartedAtMs", 0L)
        `when`(player.playWhenReady).thenReturn(true)
        val ticker = core.javaClass.getDeclaredField("positionTicker")
            .apply { isAccessible = true }.get(core) as Runnable
        clearInvocations(player)
        for ((index, nowMs) in listOf(30_000L, 60_000L, 90_000L).withIndex()) {
            `when`(android.os.SystemClock.elapsedRealtime()).thenReturn(nowMs)
            core.field("droppedVideoFrames", (index + 1) * 2_000)
            ticker.run()
            core.ensureHealthy()
        }
        assertTrue(events.none { it is YlEngineEvent.Failed })
        verify(player, never()).pause()
        verify(player, never()).stop()
    }

    @Test fun `public texture resizes to renderer dimensions without coded rotation or PAR`() {
        val texture = mock(io.flutter.view.TextureRegistry.SurfaceTextureEntry::class.java)
        val surface = mock(android.graphics.SurfaceTexture::class.java)
        `when`(texture.surfaceTexture()).thenReturn(surface)
        val output = YlVideoOutput(texture, ownsTexture = false)
        output.updateGeometry(AndroidVideoGeometryMessage(AndroidSizeMessage(1920.0, 1080.0), AndroidSizeMessage(1080.0, 1920.0), 2.0, 0))
        verify(surface).setDefaultBufferSize(1080, 1920)
        output.release()
    }
    @Test fun `timestamped observations exclude initial buffering and preserve immutable snapshots`() {
        val metrics = YlMetricsCollector()
        assertEquals(AndroidMetricsMessage(), metrics.snapshot(100))
        metrics.start(100, true)
        metrics.buffering(110)
        metrics.ready(150)
        metrics.firstFrame(180)
        val ready = metrics.snapshot(180)
        assertEquals(50L, ready.loadToReadyMs); assertEquals(80L, ready.loadToFirstFrameMs)
        assertEquals(0L, ready.rebufferCount); assertEquals(0L, ready.rebufferDurationMs)
        assertEquals(0L, ready.reconnectCount)
        assertNull(ready.droppedVideoFrames); assertNull(ready.audioUnderruns)
        metrics.buffering(200); metrics.buffering(220)
        assertEquals(1L, metrics.snapshot(250).rebufferCount)
        assertEquals(50L, metrics.snapshot(250).rebufferDurationMs)
        metrics.endBuffering(270)
        metrics.ready(500)
        assertEquals(70L, metrics.snapshot(600).rebufferDurationMs)
        assertEquals(0L, ready.rebufferCount)
        assertEquals(50L, metrics.snapshot(600).loadToReadyMs)
    }
    @Test fun `measured zero counters and bandwidth remain distinct from unknown and allocator bytes`() {
        val metrics = YlMetricsCollector()
        metrics.videoEnabled(); metrics.audioEnabled(); metrics.bandwidth(0)
        val zero = metrics.snapshot(1, 0)
        assertEquals(0L, zero.droppedVideoFrames); assertEquals(0L, zero.audioUnderruns)
        assertEquals(0L, zero.estimatedBitrate); assertEquals(0L, zero.managedBufferedDurationMs)
        assertNull(zero.managedBufferedBytes)
        metrics.dropped(3); metrics.underrun(); metrics.retry(); metrics.retry()
        val observed = metrics.snapshot(2, 250, 120)
        assertEquals(3L, observed.droppedVideoFrames); assertEquals(1L, observed.audioUnderruns)
        assertEquals(2L, observed.reconnectCount); assertEquals(120L, observed.liveOffsetMs)
        assertEquals(0L, zero.droppedVideoFrames)
    }
    @Test fun `real analytics callbacks map bandwidth and observed counters while selected bitrate stays on track`() = withCore { core, player, events ->
        val item = MediaItem.Builder().setMediaId("test").build()
        `when`(player.currentMediaItem).thenReturn(item)
        val timeline = mock(Timeline::class.java)
        `when`(timeline.isEmpty).thenReturn(true)
        val event = androidx.media3.exoplayer.analytics.AnalyticsListener.EventTime(0, timeline, 0, null, 0, timeline, 0, null, 0, 0)
        val format = Format.Builder().setId("video").setSampleMimeType("video/avc").setAverageBitrate(900000).setWidth(1920).setHeight(1080).build()
        val tracks = Tracks(listOf(Tracks.Group(TrackGroup("video", format), false, intArrayOf(C.FORMAT_HANDLED), booleanArrayOf(true))))
        core.onTracksChanged(event, tracks)
        core.onVideoEnabled(event, DecoderCounters())
        core.onAudioEnabled(event, DecoderCounters())
        core.onBandwidthEstimate(event, 100, 10000, 800000)
        core.onDroppedVideoFrames(event, 2, 100)
        core.onAudioUnderrun(event, 1000, 10, 10)
        core.emitState()
        val snapshot = events.lastSnapshot()
        assertEquals(900000L, snapshot.videoTracks.single { it.isSelected }.bitrate)
        assertEquals(800000L, snapshot.metrics.estimatedBitrate)
        assertEquals(2L, snapshot.metrics.droppedVideoFrames); assertEquals(1L, snapshot.metrics.audioUnderruns)
        assertNull(snapshot.metrics.managedBufferedBytes)
    }
    @Test fun `periodic metrics delta does not repeat static video geometry`() {
        val reducer = YlStateReducer(clockMs = { 100 })
        val events = SessionEvents(); reducer.attach(events)
        reducer.commit(YlSessionIdentity("session", "load"), YlOutputIdentity(1, true))
        val geometry = AndroidVideoGeometryMessage(AndroidSizeMessage(1920.0, 1080.0), AndroidSizeMessage(1080.0, 1920.0), 2.0, 0)
        reducer.snapshot(YlEngineSnapshot(status = AndroidPlaybackStatus.READY, geometry = geometry))
        val count = events.states.size
        reducer.tick(emptyTimeline().copy(positionMs = 50), AndroidMetricsMessage(estimatedBitrate = 100, mediaClockPositionMs = 12_000, networkBytesReceived = 4096))
        assertEquals(count, events.states.size)
        assertEquals(1, events.deltas.size)
        assertEquals(geometry, reducer.state.geometry)
        assertEquals(100L, events.deltas.single().metrics?.estimatedBitrate)
        assertEquals(true, events.deltas.single().metrics?.hasMediaClockPositionMs)
        assertEquals(12_000L, events.deltas.single().metrics?.mediaClockPositionMs)
        assertEquals(true, events.deltas.single().metrics?.hasNetworkBytesReceived)
        assertEquals(4096L, events.deltas.single().metrics?.networkBytesReceived)
    }
    @Test fun `real core fresh metrics do not claim unobserved zero or managed allocator bytes`() = withCore { core, _, events ->
        core.emitState()
        assertEquals(AndroidMetricsMessage(networkBytesReceived = 0), events.lastSnapshot().metrics)
    }
    @Test fun `real core keeps PAR out of rendered dimensions and uses coded format dimensions`() = withCore { core, player, events ->
        val format = Format.Builder().setWidth(1920).setHeight(1080).setRotationDegrees(90).setPixelWidthHeightRatio(0.5f).build()
        `when`(player.videoFormat).thenReturn(format)
        val item = MediaItem.Builder().setMediaId("test").build()
        `when`(player.currentMediaItem).thenReturn(item)
        val event = androidx.media3.exoplayer.analytics.AnalyticsListener.EventTime(0, Timeline.EMPTY, 0, null, 0, Timeline.EMPTY, 0, null, 0, 0)
        core.outputFrame(format)
        val geometry = assertNotNull(events.lastSnapshot().geometry)
        assertEquals(AndroidSizeMessage(1920.0, 1080.0), geometry.encodedSize)
        assertEquals(AndroidSizeMessage(1080.0, 1920.0), geometry.displaySize)
        assertEquals(2.0, geometry.pixelAspectRatio)
        assertEquals(0L, geometry.rotationDegrees)
    }
    @Test fun `selected representation bitrate is not a bandwidth estimate`() = withCore { core, _, events ->
        core.field("selectedVideoBitrate", 900000)
        core.emitState()
        assertNull(events.lastSnapshot().metrics.estimatedBitrate)
    }
}

internal fun MutableList<YlEngineEvent>.lastSnapshot() = filterIsInstance<YlEngineEvent.Snapshot>().last().value
internal fun YlMedia3Core.field(name: String, value: Any?) {
    javaClass.getDeclaredField(name).apply { isAccessible = true }.set(this, value)
}
internal fun withCore(policy: AndroidAudioPolicy = AndroidAudioPolicy.APP_MANAGED,
    coreSource: AndroidSourceMessage = source(), protectedDrm: androidx.media3.exoplayer.drm.DrmSessionManager? = null, coreHandler: Handler = mock(Handler::class.java),
    coreDeviceProfile: YlAndroidDeviceProfile? = null,
    factoryObserver: ((YlOutputRenderersFactory) -> Unit)? = null,
    speedDiagnostics: YlPlaybackSpeedDiagnostics = YlPlaybackSpeedDiagnostics(),
    displays: android.hardware.display.DisplayManager? = null,
    action: (YlMedia3Core, ExoPlayer, MutableList<YlEngineEvent>) -> Unit) {
    val player = mock(ExoPlayer::class.java)
    `when`(player.playbackParameters).thenReturn(PlaybackParameters.DEFAULT)
    `when`(player.duration).thenReturn(C.TIME_UNSET)
    `when`(player.currentTimeline).thenReturn(Timeline.EMPTY)
    `when`(player.currentTracks).thenReturn(androidx.media3.common.Tracks.EMPTY)
    `when`(player.currentLiveOffset).thenReturn(C.TIME_UNSET)
    val events = mutableListOf<YlEngineEvent>()
    val scoped = mutableListOf<AutoCloseable>()
    try {
        scoped += mockStatic(androidx.media3.common.util.Util::class.java) { invocation ->
            if (invocation.method.name == "isRunningOnEmulator") false else invocation.callRealMethod()
        }
        scoped += mockStatic(android.os.SystemClock::class.java)
        scoped += mockStatic(android.text.TextUtils::class.java) { invocation ->
            if (invocation.method.name == "isEmpty") (invocation.arguments[0] as? CharSequence).isNullOrEmpty() else invocation.callRealMethod()
        }
        scoped += mockStatic(Process::class.java)
        scoped += mockConstruction(YlFixedVideoTrackSelector::class.java, withSettings().defaultAnswer(RETURNS_DEEP_STUBS))
        val factories = mockConstruction(YlOutputRenderersFactory::class.java, withSettings().defaultAnswer(RETURNS_SELF))
        scoped += factories
        scoped += mockConstruction(ExoPlayer.Builder::class.java, withSettings().defaultAnswer(RETURNS_SELF)) { builder, _ ->
            `when`(builder.build()).thenReturn(player)
        }
        val privateOutput = object : YlPrivateVideoOutput {
            override val isProtected = protectedDrm != null
            override val identity = YlOutputIdentity(0, false)
            override val surface = mock(android.view.Surface::class.java)
            override fun releaseAfterAcknowledgedDetach() = Unit
        }
        val context = mock(Context::class.java)
        if (displays != null) `when`(context.getSystemService(android.hardware.display.DisplayManager::class.java)).thenReturn(displays)
        val resources = mock(android.content.res.Resources::class.java)
        `when`(context.resources).thenReturn(resources)
        `when`(resources.configuration).thenReturn(mock(android.content.res.Configuration::class.java))
        if (coreDeviceProfile != null) {
            val activity = mock(android.app.ActivityManager::class.java)
            `when`(activity.memoryClass).thenReturn(coreDeviceProfile.signals.memoryClassMb)
            `when`(context.getSystemService(Context.ACTIVITY_SERVICE)).thenReturn(activity)
        }
        val core = YlMedia3Core(context, YlSessionIdentity("test", "load"), coreSource, request("load").options,
            createMedia3Configuration(coreSource, request("load").options, sessionOptions.copy(audioPolicy = policy)),
            coreHandler, YlEngineVideoOutput(privateOutput), events::add, protectedDrm = protectedDrm,
            speedDiagnostics = speedDiagnostics)
        coreDeviceProfile?.let { core.field("deviceProfile", it) }
        core.initialize()
        factoryObserver?.invoke(factories.constructed().single())
        action(core, player, events)
    } finally {
        scoped.asReversed().forEach { it.close() }
    }
}

/** Drives the real output observer; the player input property is deliberately independent. */
internal fun YlMedia3Core.outputFrame(format: Format, period: String = "p0", mediaFormat: android.media.MediaFormat? = null) {
    val handler = javaClass.getDeclaredField("handler").apply { isAccessible = true }.get(this) as Handler
    doAnswer { (it.arguments[0] as Runnable).run(); true }.`when`(handler).post(any(Runnable::class.java))
    val clock = if (period == "p1") 5_000_001L else 1_000_001L
    outputObserver.stream(clock, clock, period)
    outputObserver.outputFormat(format, mediaFormat)
    outputObserver.rendered(clock, clock)
}
