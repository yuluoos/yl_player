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
    @Test fun unplugDuringReplacementPausesMedia3AndRequiresExplicitReplay() = runHandoff(manualPause = false)

    @Test fun manualPauseDoesNotWaitForReplacementAndSurvivesFailedLoad() = runHandoff(manualPause = true)

    private fun runHandoff(manualPause: Boolean) = runBlocking<Unit> {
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
        val focus = YlAudioFocusCoordinator(object : YlAudioFocusDriver {
            override fun request(listener: (YlAudioFocusChange) -> Unit) = true
            override fun abandon() = Unit
            override fun registerNoisy(listener: () -> Unit) { unplug = listener }
            override fun unregisterNoisy() { unplug = null }
        })
        val preparing = CompletableDeferred<Unit>()
        val resume = CompletableDeferred<Unit>()
        var starts = 0
        val factory = YlPlaybackEngineFactory { id, media, load ->
            val engine = YlMedia3Engine(context, id, media, load, player)
            if (id.loadRequestId == "old") engine else object : YlPlaybackEngineAdapter by engine {
                override suspend fun prepare() {
                    preparing.complete(Unit)
                    resume.await()
                    if (manualPause) throw YlBoundaryException(YlFailureKind.SOURCE_MISSING)
                    engine.prepare()
                }
                override suspend fun play() { starts++; engine.play() }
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
                coordinator.setVolume(0.0)
                withTimeout(25000) {
                    val old = coordinator.load(AndroidLoadRequest("old", source, options))
                    awaitProgress(0)
                    val load = async { runCatching { coordinator.load(AndroidLoadRequest("new", source, options)) } }
                    preparing.await()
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
