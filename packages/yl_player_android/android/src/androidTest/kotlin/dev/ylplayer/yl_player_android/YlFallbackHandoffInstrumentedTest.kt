package dev.ylplayer.yl_player_android

import android.os.Handler
import androidx.test.platform.app.InstrumentationRegistry
import dev.ylplayer.yl_player_android.pigeon.*
import io.flutter.view.TextureRegistry
import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Test

class YlFallbackHandoffInstrumentedTest {
    @Test fun quiesceFreesTheSurfaceAndRollbackPresentsNewFrames() = runBlocking<Unit> {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val context = instrumentation.targetContext
        val file = File.createTempFile("handoff", ".avi", context.cacheDir)
        instrumentation.context.assets.open("format_matrix/avi-avc-mp3.avi").use { input ->
            file.outputStream().use(input::copyTo)
        }
        val probe = YlDashSurfaceProbe(Handler(context.mainLooper))
        val output = YlVideoOutput(object : TextureRegistry.SurfaceTextureEntry {
            override fun id() = 906L
            override fun surfaceTexture() = probe.texture
            override fun release() = Unit
        })
        val pixels = AtomicInteger()
        val failure = AtomicReference<Throwable?>()
        probe.observe({ _, _, _, _ -> pixels.incrementAndGet() }, failure::set)
        fun engine(id: String, pts: AtomicLong) = YlNativeFallbackEngine(
            context, YlSessionIdentity(id, "load-$id"),
            AndroidSourceMessage(AndroidSourceKind.FILE, file.absolutePath, AndroidStreamIntent.ON_DEMAND,
                AndroidMediaFormat.AUTOMATIC),
            AndroidLoadOptionsMessage(false, bufferStrategy = AndroidBufferStrategyMessage(AndroidBufferKind.AUTOMATIC),
                videoConstraints = AndroidVideoConstraintsMessage()),
            AndroidPlayerOptionsMessage(AndroidDecoderPolicy.HARDWARE_PREFERRED, AndroidAudioPolicy.APP_MANAGED, 100),
            dispatcher = Dispatchers.Unconfined, observeVideo = pts::set,
        ).also { engine ->
            engine.registerCallback { _, event ->
                if (event is YlEngineEvent.Failed) failure.set(AssertionError(event.kind.toString(), event.cause))
            }
        }
        val originalPts = AtomicLong(-1)
        val candidatePts = AtomicLong(-1)
        val original = engine("original", originalPts)
        val candidate = engine("candidate", candidatePts)
        suspend fun expectFrames(pts: AtomicLong, minimumUs: Long, previousCount: Int) = withTimeout(8000) {
            while (pts.get() < minimumUs || pixels.get() <= previousCount) {
                failure.get()?.let { throw it }
                delay(10)
            }
        }
        try {
            original.prepare()
            original.activate(output)
            original.setVolume(0.0)
            original.play()
            expectFrames(originalPts, 200_000, 0)
            val point = original.quiesce()
            assertTrue(point.playbackIntended)
            assertTrue(point.positionMs > 0)
            probe.drain()
            val beforeCandidate = pixels.get()
            // The former session must stay restorable while another producer
            // actually decodes into the very same Flutter texture.
            candidate.prepare()
            candidate.activate(output)
            candidate.setVolume(0.0)
            candidate.play()
            expectFrames(candidatePts, 200_000, beforeCandidate)
            candidate.quiesce()
            probe.drain()
            val beforeRestore = pixels.get()
            originalPts.set(-1)
            original.restore(point, output)
            expectFrames(originalPts, point.positionMs * 1000 + 100_000, beforeRestore)
            failure.get()?.let { throw it }
        } finally {
            try { candidate.dispose().await() } finally {
                try { original.dispose().await() } finally {
                    output.release()
                    probe.close()
                    file.delete()
                }
            }
        }
    }
}
