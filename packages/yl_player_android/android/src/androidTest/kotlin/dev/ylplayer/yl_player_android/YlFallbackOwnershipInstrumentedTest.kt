package dev.ylplayer.yl_player_android

import android.os.Handler
import androidx.test.platform.app.InstrumentationRegistry
import dev.ylplayer.yl_player_android.pigeon.*
import io.flutter.view.TextureRegistry
import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

class YlFallbackOwnershipInstrumentedTest {
    @Test fun queuedFailureCannotStealOutputButActiveFailureStillPresentsFrames() =
        checkSwitch("mkv-avc-aac.mkv", injectFailure = true)

    @Test fun unsupportedAviSwitchesOnceOnStartup() =
        checkSwitch("avi-avc-mp3.avi", injectFailure = false)

    private fun checkSwitch(asset: String, injectFailure: Boolean) = runBlocking<Unit> {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        fun mark(step: String) = instrumentation.sendStatus(2, android.os.Bundle().apply {
            putString("stream", "ownership $step\n")
        })
        val context = instrumentation.targetContext
        val file = File.createTempFile("ownership", "-$asset", context.cacheDir)
        instrumentation.context.assets.open("format_matrix/$asset").use { input ->
            file.outputStream().use(input::copyTo)
        }
        val probe = YlDashSurfaceProbe(Handler(context.mainLooper))
        val output = YlVideoOutput(object : TextureRegistry.SurfaceTextureEntry {
            override fun id() = 907L
            override fun surfaceTexture() = probe.texture
            override fun release() = Unit
        })
        val pixels = AtomicInteger()
        val failure = AtomicReference<Throwable?>()
        probe.observe({ _, _, _, _ -> pixels.incrementAndGet() }, failure::set)
        val id = YlSessionIdentity("video", "load")
        val source = AndroidSourceMessage(AndroidSourceKind.FILE, file.absolutePath,
            AndroidStreamIntent.ON_DEMAND, AndroidMediaFormat.AUTOMATIC)
        val options = AndroidLoadOptionsMessage(false,
            bufferStrategy = AndroidBufferStrategyMessage(AndroidBufferKind.AUTOMATIC),
            videoConstraints = AndroidVideoConstraintsMessage())
        val player = AndroidPlayerOptionsMessage(AndroidDecoderPolicy.HARDWARE_PREFERRED,
            AndroidAudioPolicy.APP_MANAGED, 100)
        val primary = YlMedia3Engine(context, id, source, options, player)
        val primaryPosition = AtomicLong()
        val detachedAt = AtomicLong()
        // Inject only the decoder failure. Both engines use the real worker and Surface.
        lateinit var emit: (YlSessionIdentity, YlEngineEvent) -> Unit
        val observed = object : YlPlaybackEngineAdapter by primary {
            override fun registerCallback(callback: (YlSessionIdentity, YlEngineEvent) -> Unit) {
                emit = callback
                primary.registerCallback(callback)
            }
            override suspend fun quiesce() = primary.quiesce().also { detachedAt.set(it.positionMs) }
        }
        val fallbackPts = AtomicLong(-1)
        val firstFallbackPts = AtomicLong(-1)
        val lowestFallbackPosition = AtomicLong(Long.MAX_VALUE)
        val switches = AtomicInteger()
        val creations = AtomicInteger()
        val engine = YlManagedAndroidEngine(id, if (injectFailure) observed else primary, {
            mark("fallback created")
            creations.incrementAndGet()
            YlNativeFallbackEngine(context, id, source, options, player, observeVideo = { pts ->
                firstFallbackPts.compareAndSet(-1, pts)
                fallbackPts.set(pts)
            })
        })
        engine.registerCallback { _, event ->
            val position = when (event) {
                is YlEngineEvent.Snapshot -> event.value.timeline.positionMs
                is YlEngineEvent.Tick -> event.timeline.positionMs
                else -> null
            }
            if (position != null) {
                if (creations.get() == 0) primaryPosition.set(position)
                else lowestFallbackPosition.set(minOf(lowestFallbackPosition.get(), position))
            }
            if (event is YlEngineEvent.BackendChanged) switches.incrementAndGet()
            if (event is YlEngineEvent.Failed) failure.set(AssertionError(event.kind.toString(), event.cause))
        }
        val error = YlEngineEvent.Failed(YlFailureKind.DECODER_UNSUPPORTED)
        suspend fun awaitFrames(before: Int, fallback: Boolean) = withTimeout(8000) {
            while (pixels.get() <= before || fallback && fallbackPts.get() < 200_000) {
                failure.get()?.let { throw it }
                delay(10)
            }
        }
        try {
            withTimeout(20000) {
                withContext(Dispatchers.Main) {
                    mark("preparing")
                    engine.prepare()
                    mark("activating")
                    engine.activate(output)
                    engine.markCommitted()
                    engine.setVolume(0.0)
                    engine.play()
                }
                if (injectFailure) {
                    mark("awaiting primary frames")
                    awaitFrames(0, false)
                    mark("primary frames received")
                    val point = withContext(Dispatchers.Main) {
                        emit(id, error)
                        engine.quiesce()
                    }
                    probe.drain()
                    mark("quiesced with ${creations.get()} fallback engines")
                    assertEquals("fallback started after handoff", 0, creations.get())
                    val before = pixels.get()
                    withContext(Dispatchers.Main) { engine.restore(point, output) }
                    mark("restored")
                    awaitFrames(before, false)
                    mark("restored frames received")
                    while (primaryPosition.get() < 1300) {
                        failure.get()?.let { throw it }
                        delay(20)
                    }
                    withContext(Dispatchers.Main) { emit(id, error) }
                }
                withTimeout(8000) {
                    while (switches.get() == 0) {
                        failure.get()?.let { throw it }
                        delay(10)
                    }
                }
                probe.drain()
                mark("switched")
                awaitFrames(pixels.get(), true)
                mark("fallback frames received at ${fallbackPts.get()} us")
                if (injectFailure) {
                    val saved = detachedAt.get()
                    mark("detachedMs=$saved firstFallbackUs=${firstFallbackPts.get()} minimumMs=${lowestFallbackPosition.get()}")
                    assertTrue(saved >= 1300)
                    assertTrue(firstFallbackPts.get() in saved * 1000..(saved + 250) * 1000)
                    assertTrue(lowestFallbackPosition.get() in saved..(saved + 250))
                }
                assertEquals(1, creations.get())
                assertEquals(1, switches.get())
                failure.get()?.let { throw it }
            }
        } finally {
            mark("disposing")
            withContext(Dispatchers.Main) { withTimeout(8000) { engine.dispose().await() } }
            mark("disposed")
            output.release()
            probe.close()
            file.delete()
        }
    }
}
