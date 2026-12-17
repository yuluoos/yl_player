package dev.ylplayer.yl_player_android

import android.content.Intent
import android.os.Bundle
import android.os.SystemClock
import android.view.SurfaceView
import androidx.annotation.OptIn
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.extractor.ExtractorsFactory
import androidx.media3.extractor.flv.FlvExtractor
import androidx.test.platform.app.InstrumentationRegistry
import java.net.InetAddress
import java.util.concurrent.FutureTask
import org.junit.Assert.*
import org.junit.Assume.assumeNotNull
import org.junit.Test

/** Only DNS is pinned to adb reverse. The transport still authenticates the original DNS name. */
@OptIn(UnstableApi::class)
class YlRtmpsSystemTrustInstrumentedTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val dns = YlRtmpDns { arrayOf(InetAddress.getByName("127.0.0.1")) }

    private fun <T> onMain(block: () -> T): T {
        val task = FutureTask { block() }
        instrumentation.runOnMainSync(task)
        return task.get()
    }

    private fun reject(host: String, port: Int) {
        val address = YlRtmpSourcePolicy.parse("rtmps://$host:$port/live/owned")
        val transport = YlRtmpTransport(address, dns)
        try {
            transport.open()
            fail("Unexpectedly accepted TLS on $port")
        } catch (error: YlRtmpException) {
            assertEquals(YlFailureKind.RTMP_TLS_FAILED, error.kind)
            assertFalse(error.transient)
        } finally {
            transport.finish()
        }
    }

    private data class Sample(val time: Long, val position: Long, val audio: Int, val video: Int,
                              val drops: Int, val rebuffers: Int, val playing: Boolean)

    @Test fun systemTrustAndLivePlayback() {
        val argument = InstrumentationRegistry.getArguments().getString("rtmpsHost")
        assumeNotNull(argument)
        val host = requireNotNull(argument)
        require(host.matches(Regex("[a-zA-Z0-9.-]+")) && !host.equals("wrong.invalid", true))
        reject("wrong.invalid", 19354)
        reject(host, 19355)

        val url = "rtmps://$host:19353/live/owned"
        val sources = YlRtmpDataSources(url, dns = dns)
        val activity = instrumentation.startActivitySync(
            Intent(instrumentation.context, YlBoundAVActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        )
        var ready = false
        var rebuffers = 0
        var owner: ExoPlayer? = null
        try {
            val player = onMain {
                val view = SurfaceView(activity)
                activity.setContentView(view)
                ExoPlayer.Builder(activity).build().apply {
                    owner = this
                    volume = 0f
                    setVideoSurfaceView(view)
                    addListener(object : Player.Listener {
                        override fun onPlaybackStateChanged(state: Int) {
                            if (state == Player.STATE_READY) ready = true
                            if (ready && state == Player.STATE_BUFFERING) rebuffers++
                        }
                    })
                    setMediaSource(ProgressiveMediaSource.Factory(sources.factory(),
                        ExtractorsFactory { arrayOf(FlvExtractor()) })
                        .setLoadErrorHandlingPolicy(YlManagedLoadErrorPolicy())
                        .createMediaSource(MediaItem.fromUri(url)))
                    playWhenReady = true
                    prepare()
                }
            }
            fun sample() = onMain {
                player.playerError?.let { throw it }
                val audio = player.audioDecoderCounters?.apply { ensureUpdated() }
                val video = player.videoDecoderCounters?.apply { ensureUpdated() }
                Sample(SystemClock.elapsedRealtime(), player.currentPosition,
                    audio?.renderedOutputBufferCount ?: 0, video?.renderedOutputBufferCount ?: 0,
                    video?.droppedBufferCount ?: 0, rebuffers, player.isPlaying)
            }
            val deadline = SystemClock.elapsedRealtime() + 25_000
            var previous = sample()
            while (!previous.playing || previous.video == 0 || previous.audio == 0) {
                assertTrue("Startup timeout $previous", previous.time < deadline)
                Thread.sleep(200)
                previous = sample()
            }
            val first = previous
            repeat(7) { index ->
                if (index > 0) Thread.sleep(10_000)
                val current = sample()
                instrumentation.sendStatus(0, Bundle().apply { putString("stream", "YL_RTMPS $current\n") })
                assertTrue(current.toString(), current.playing)
                assertEquals(0, current.rebuffers)
                assertEquals(0, current.drops)
                if (index > 0) {
                    assertTrue(current.toString(), current.audio > previous.audio && current.video > previous.video)
                    assertTrue(current.toString(), current.position - previous.position >= current.time - previous.time - 1000)
                }
                previous = current
            }
            assertTrue(previous.position - first.position >= previous.time - first.time - 1000)
        } finally {
            sources.cancelAll()
            onMain {
                owner?.release()
                activity.finish()
            }
        }
    }
}
