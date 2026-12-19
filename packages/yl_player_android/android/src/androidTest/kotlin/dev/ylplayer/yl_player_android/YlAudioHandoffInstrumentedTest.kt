package dev.ylplayer.yl_player_android

import android.os.Handler
import androidx.test.platform.app.InstrumentationRegistry
import dev.ylplayer.yl_player_android.pigeon.*
import io.flutter.view.TextureRegistry
import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

class YlAudioHandoffInstrumentedTest {
    private enum class Scenario { UNPLUG, PAUSE, MUTE, DUCK, SEEK_PLAY, FOCUS_GAIN }

    @Test fun seekAndPlayWhileReplacementPrepares() = runHandoff(Scenario.SEEK_PLAY)

    @Test fun transientGainWhileReplacementPrepares() = runHandoff(Scenario.FOCUS_GAIN)

    @Test fun unplugDuringReplacementPausesMedia3AndRequiresExplicitReplay() = runHandoff(Scenario.UNPLUG)

    @Test fun manualPauseDoesNotWaitForReplacementAndSurvivesFailedLoad() = runHandoff(Scenario.PAUSE)

    @Test fun muteDoesNotWaitForReplacement() = runHandoff(Scenario.MUTE)

    @Test fun duckDuringPlayKeepsMedia3Starting() = runHandoff(Scenario.DUCK)

    private fun runHandoff(scenario: Scenario) = runBlocking<Unit> {
        val manualPause = scenario == Scenario.PAUSE
        val resumeOld = scenario == Scenario.SEEK_PLAY || scenario == Scenario.FOCUS_GAIN
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val context = instrumentation.targetContext
        fun mark(step: String) = instrumentation.sendStatus(2, android.os.Bundle().apply {
            putString("stream", "handoff $step\n")
        })
        val file = File.createTempFile("handoff", ".mkv", context.cacheDir)
        instrumentation.context.assets.open("format_matrix/mkv-avc-aac.mkv").use { input ->
            file.outputStream().use(input::copyTo)
        }
        val probe = YlDashSurfaceProbe(Handler(context.mainLooper))
        val output = YlVideoOutput(object : TextureRegistry.SurfaceTextureEntry {
            override fun id() = 908L
            override fun surfaceTexture() = probe.texture
            override fun release() = Unit
        })
        val frames = AtomicInteger()
        val frameError = AtomicReference<Throwable?>()
        probe.observe({ _, _, _, _ -> frames.incrementAndGet() }, frameError::set)
        val source = AndroidSourceMessage(AndroidSourceKind.FILE, file.absolutePath,
            AndroidStreamIntent.ON_DEMAND, AndroidMediaFormat.AUTOMATIC)
        val options = AndroidLoadOptionsMessage(true,
            bufferStrategy = AndroidBufferStrategyMessage(AndroidBufferKind.AUTOMATIC),
            videoConstraints = AndroidVideoConstraintsMessage())
        val policy = if (manualPause) AndroidAudioPolicy.APP_MANAGED else AndroidAudioPolicy.PLUGIN_MANAGED_MEDIA_PLAYBACK
        val player = AndroidPlayerOptionsMessage(AndroidDecoderPolicy.HARDWARE_PREFERRED, policy, 100)
        // Do not acquire system focus or change the phone's audio route.
        var unplug: (() -> Unit)? = null
        var focusEvent: ((YlAudioFocusChange) -> Unit)? = null
        val focus = YlAudioFocusCoordinator(object : YlAudioFocusDriver {
            override fun request(listener: (YlAudioFocusChange) -> Unit): Boolean {
                focusEvent = listener
                return true
            }
            override fun abandon() = Unit
            override fun registerNoisy(listener: () -> Unit) { unplug = listener }
            override fun unregisterNoisy() { unplug = null }
        })
        val preparing = CompletableDeferred<Unit>()
        val resume = CompletableDeferred<Unit>()
        var requestedVolume: Double? = null
        val observedMute = CompletableDeferred<Unit>()
        var originalStarts = 0
        var starts = 0
        val factory = YlPlaybackEngineFactory { id, media, load ->
            val engine = YlMedia3Engine(context, id, media, load, player)
            if (id.loadRequestId == "old") object : YlPlaybackEngineAdapter by engine {
                override suspend fun setVolume(volume: Double) {
                    // Observe the requested level but keep device output silent.
                    requestedVolume = volume
                    engine.setVolume(0.0)
                    if (volume == 0.0) observedMute.complete(Unit)
                    if (scenario == Scenario.DUCK && focusEvent != null && preparing.complete(Unit)) {
                        resume.await()
                    }
                }
                override suspend fun play() { originalStarts++; engine.play() }
            } else object : YlPlaybackEngineAdapter by engine {
                override suspend fun prepare() {
                    preparing.complete(Unit)
                    resume.await()
                    if (manualPause || resumeOld) throw YlBoundaryException(YlFailureKind.SOURCE_MISSING)
                    engine.prepare()
                }
                override suspend fun play() { starts++; engine.play() }
                override suspend fun setVolume(volume: Double) { engine.setVolume(0.0) }
            }
        }
        val coordinator = YlSessionCoordinator(17, player, output, factory, audioFocus = { focus })
        suspend fun awaitProgress(before: Int) {
            while (frames.get() <= before || coordinator.initialState.timeline.positionMs < 250) {
                frameError.get()?.let { throw it }
                check(coordinator.initialState.failure == null) { "Media3 playback failed" }
                delay(20)
            }
        }
        try {
            withContext(Dispatchers.Main) {
                coordinator.bindLeases(YlDecoderLeaseCoordinator())
                if (scenario == Scenario.UNPLUG || manualPause) coordinator.setVolume(0.0)
                withTimeout(25000) {
                    if (scenario == Scenario.DUCK) {
                        val old = coordinator.load(AndroidLoadRequest("old", source, options.copy(autoplay = false)))
                        val play = async { coordinator.play(AndroidSessionCommand(old.sessionId)) }
                        preparing.await()
                        checkNotNull(focusEvent)(YlAudioFocusChange.DUCK)
                        resume.complete(Unit)
                        play.await()
                        val progress = withTimeoutOrNull(2500) { awaitProgress(0); true } ?: false
                        mark("duck requested=$requestedVolume plays=$originalStarts frames=${frames.get()} position=${coordinator.initialState.timeline.positionMs}")
                        assertTrue(progress)
                        assertEquals(1, originalStarts)
                        assertEquals(0.2, requestedVolume)
                        return@withTimeout
                    }
                    val old = coordinator.load(AndroidLoadRequest("old", source, options))
                    awaitProgress(0)
                    val load = async { runCatching { coordinator.load(AndroidLoadRequest("new", source, options)) } }
                    preparing.await()
                    if (resumeOld) {
                        val command = AndroidSessionCommand(old.sessionId)
                        val manual = scenario == Scenario.SEEK_PLAY
                        if (manual) coordinator.pause(command)
                        else checkNotNull(focusEvent)(YlAudioFocusChange.LOSS_TRANSIENT)
                        while (coordinator.initialState.status != AndroidPlaybackStatus.PAUSED) delay(20)
                        val before = frames.get()
                        val start = if (manual) 1200L else coordinator.initialState.timeline.positionMs
                        val play = if (manual) {
                            coordinator.seekTo(AndroidSeekCommand(old.sessionId, start))
                            async { coordinator.play(command) }
                        } else {
                            checkNotNull(focusEvent)(YlAudioFocusChange.GAIN)
                            null
                        }
                        val advanced = withTimeoutOrNull(1600) {
                            while (frames.get() <= before || coordinator.initialState.status != AndroidPlaybackStatus.PLAYING ||
                                coordinator.initialState.timeline.positionMs < start + 200) {
                                frameError.get()?.let { throw it }
                                check(coordinator.initialState.failure == null)
                                delay(20)
                            }
                            true
                        } ?: false
                        val state = coordinator.initialState
                        mark("$scenario loading=${!load.isCompleted} status=${state.status} frames=${frames.get() - before} position=$start to ${state.timeline.positionMs} plays=$originalStarts")
                        assertFalse(load.isCompleted)
                        resume.complete(Unit)
                        assertEquals(YlFailureKind.SOURCE_MISSING, (load.await().exceptionOrNull() as YlBoundaryException).kind)
                        play?.await()
                        assertTrue(advanced)
                        assertEquals(old.sessionId, coordinator.initialState.sessionId)
                        assertEquals(2, originalStarts)
                        return@withTimeout
                    }
                    if (scenario == Scenario.MUTE) {
                        assertEquals(1.0, requestedVolume)
                        val before = frames.get()
                        coordinator.setVolume(0.0)
                        val muted = withTimeoutOrNull(1000) { observedMute.await(); true } ?: false
                        awaitProgress(before)
                        mark("mute before replacement=$muted requested=$requestedVolume newFrames=${frames.get() - before} loading=${!load.isCompleted}")
                        assertFalse(load.isCompleted)
                        resume.complete(Unit)
                        load.await().getOrThrow()
                        assertTrue(muted)
                        return@withTimeout
                    }
                    if (manualPause) coordinator.pause(AndroidSessionCommand(old.sessionId)) else checkNotNull(unplug)()
                    val paused = withTimeoutOrNull(1000) {
                        while (coordinator.initialState.status != AndroidPlaybackStatus.PAUSED || unplug != null) delay(20)
                        true
                    } ?: false
                    mark("manual=$manualPause old paused=$paused status=${coordinator.initialState.status} focusReleased=${unplug == null}")
                    assertFalse(load.isCompleted)
                    resume.complete(Unit)
                    val result = load.await()
                    delay(400)
                    val target = if (manualPause) {
                        assertEquals(YlFailureKind.SOURCE_MISSING, (result.exceptionOrNull() as YlBoundaryException).kind)
                        assertEquals(old.sessionId, coordinator.initialState.sessionId)
                        old
                    } else result.getOrThrow()
                    mark("new starts=$starts status=${coordinator.initialState.status} position=${coordinator.initialState.timeline.positionMs}")
                    assertTrue(paused)
                    assertEquals(0, starts)
                    assertEquals(if (manualPause) AndroidPlaybackStatus.PAUSED else AndroidPlaybackStatus.READY,
                        coordinator.initialState.status)
                    assertNull(unplug)
                    val before = frames.get()
                    val position = coordinator.initialState.timeline.positionMs
                    coordinator.play(AndroidSessionCommand(target.sessionId))
                    awaitProgress(before)
                    while (coordinator.initialState.timeline.positionMs <= position) delay(20)
                    assertEquals(if (manualPause) 0 else 1, starts)
                    mark("explicit play frames=${frames.get() - before} position=${coordinator.initialState.timeline.positionMs}")
                }
            }
        } finally {
            resume.complete(Unit)
            try {
                withContext(Dispatchers.Main) { withTimeout(8000) { coordinator.close().await() } }
            } finally {
                probe.close()
                file.delete()
            }
        }
    }
}
