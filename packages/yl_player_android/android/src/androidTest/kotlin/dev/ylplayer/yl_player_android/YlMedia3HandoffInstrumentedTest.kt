package dev.ylplayer.yl_player_android

import android.os.Handler
import android.os.HandlerThread
import androidx.media3.exoplayer.ExoPlayer
import androidx.test.platform.app.InstrumentationRegistry
import dev.ylplayer.yl_player_android.pigeon.*
import java.util.concurrent.CountDownLatch
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import org.junit.Assert.*
import org.junit.Test

class YlMedia3HandoffInstrumentedTest {
    @Test fun delayedPlaybackThreadStillAcknowledgesHandoff() = withCore { core, exo ->
        val finished = delayPlaybackThread(exo)
        core.deactivate()
        assertEquals(0L, finished.count)
    }

    @Test fun stopFollowedBySlowReleaseStillAcknowledgesDisposal() = withCore { core, exo ->
        core.stop()
        val finished = delayPlaybackThread(exo)
        assertTrue("Media3 did not acknowledge release", core.dispose())
        assertEquals(0L, finished.count)
    }

    @Test fun releaseTimeoutStillQuarantinesOutput() = withCore { core, exo ->
        core.stop()
        val gate = CountDownLatch(1)
        val started = CountDownLatch(1)
        check(Handler(exo.playbackLooper).post {
            started.countDown()
            gate.await(6, TimeUnit.SECONDS)
        })
        try {
            assertTrue(started.await(2, TimeUnit.SECONDS))
            assertFalse(core.dispose())
        } finally {
            gate.countDown()
        }
        assertFalse(core.dispose())
    }

    private fun delayPlaybackThread(exo: ExoPlayer): CountDownLatch {
        val started = CountDownLatch(1)
        val finished = CountDownLatch(1)
        check(Handler(exo.playbackLooper).post {
            started.countDown()
            Thread.sleep(850)
            finished.countDown()
        })
        assertTrue(started.await(2, TimeUnit.SECONDS))
        return finished
    }

    private fun withCore(test: (YlMedia3Core, ExoPlayer) -> Unit) {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val thread = HandlerThread("media3-handoff-test").apply { start() }
        val task = FutureTask {
            val source = AndroidSourceMessage(AndroidSourceKind.FILE, "/unused.mkv",
                AndroidStreamIntent.ON_DEMAND, AndroidMediaFormat.AUTOMATIC)
            val options = AndroidLoadOptionsMessage(false,
                bufferStrategy = AndroidBufferStrategyMessage(AndroidBufferKind.AUTOMATIC),
                videoConstraints = AndroidVideoConstraintsMessage())
            val player = AndroidPlayerOptionsMessage(AndroidDecoderPolicy.SYSTEM_DEFAULT, AndroidAudioPolicy.APP_MANAGED, 100)
            val core = YlMedia3Core(context, YlSessionIdentity("session", "load"), source, options,
                createMedia3Configuration(source, options, player), Handler(thread.looper),
                YlEngineVideoOutput(YlCandidateVideoOutput(context)), {})
            try {
                core.initialize()
                core.activate()
                // Delay only the debug test's playback thread, never the application looper.
                val exo = YlMedia3Core::class.java.getDeclaredField("exoPlayer").let {
                    it.isAccessible = true
                    it.get(core) as ExoPlayer
                }
                test(core, exo)
            } finally {
                core.dispose()
            }
        }
        try {
            check(Handler(thread.looper).post(task))
            task.get(10, TimeUnit.SECONDS)
        } finally {
            thread.quitSafely()
            thread.join(2000)
        }
    }
}
