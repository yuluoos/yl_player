package dev.ylplayer.yl_player_android

import android.os.Handler
import android.os.HandlerThread
import androidx.test.platform.app.InstrumentationRegistry
import dev.ylplayer.yl_player_android.pigeon.*
import java.io.File
import kotlinx.coroutines.android.asCoroutineDispatcher
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Test

class YlMedia3CompletionInstrumentedTest {
    @Test fun seekAfterCompletionWaitsForPlayButPlayingSeekContinues() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val context = instrumentation.targetContext
        val file = File.createTempFile("completion", ".mkv", context.cacheDir)
        val thread = HandlerThread("media3-completion-test").apply { start() }
        try {
            instrumentation.context.assets.open("format_matrix/mkv-avc-aac.mkv").use { input ->
                file.outputStream().use { input.copyTo(it) }
            }
            val handler = Handler(thread.looper)
            runBlocking(handler.asCoroutineDispatcher()) {
                val source = AndroidSourceMessage(AndroidSourceKind.FILE, file.absolutePath,
                    AndroidStreamIntent.ON_DEMAND, AndroidMediaFormat.AUTOMATIC)
                val options = AndroidLoadOptionsMessage(false,
                    bufferStrategy = AndroidBufferStrategyMessage(AndroidBufferKind.AUTOMATIC),
                    videoConstraints = AndroidVideoConstraintsMessage())
                val player = AndroidPlayerOptionsMessage(AndroidDecoderPolicy.HARDWARE_PREFERRED,
                    AndroidAudioPolicy.PLUGIN_MANAGED_MEDIA_PLAYBACK, 100)
                var status = AndroidPlaybackStatus.LOADING
                val core = YlMedia3Core(context, YlSessionIdentity("session", "load"), source, options,
                    createMedia3Configuration(source, options, player), handler,
                    YlEngineVideoOutput(YlCandidateVideoOutput(context)),
                    { if (it is YlEngineEvent.Snapshot) status = it.value.status })
                suspend fun awaitState(expected: AndroidPlaybackStatus, minimumMs: Long = 0) {
                    withTimeout(15000) {
                        while (status != expected || core.snapshotRestorePoint().positionMs < minimumMs) {
                            core.ensureHealthy()
                            delay(20)
                        }
                    }
                }
                try {
                    core.initialize()
                    core.setVolume(0.0)
                    core.prepare()
                    core.initializeDecoder()
                    awaitState(AndroidPlaybackStatus.READY)
                    core.play()
                    awaitState(AndroidPlaybackStatus.PLAYING, 250)
                    core.seekTo(2500)
                    awaitState(AndroidPlaybackStatus.COMPLETED)
                    val ended = core.snapshotRestorePoint()
                    core.seekTo(1000)
                    withTimeout(10000) {
                        while (status != AndroidPlaybackStatus.PAUSED && status != AndroidPlaybackStatus.PLAYING) {
                            core.ensureHealthy()
                            delay(20)
                        }
                    }
                    delay(600)
                    val sought = core.snapshotRestorePoint()
                    assertEquals(AndroidPlaybackStatus.PAUSED, status)
                    assertFalse(ended.playbackIntended)
                    assertFalse(sought.playbackIntended)
                    assertTrue("Unexpected seek position ${sought.positionMs}", sought.positionMs in 950..1100)
                    core.play()
                    awaitState(AndroidPlaybackStatus.PLAYING, 1400)
                    awaitState(AndroidPlaybackStatus.COMPLETED)
                } finally {
                    core.dispose()
                }
            }
        } finally {
            thread.quitSafely()
            thread.join(2000)
            file.delete()
        }
    }
}
