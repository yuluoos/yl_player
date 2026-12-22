package dev.ylplayer.yl_player_android

import android.media.MediaCodecList
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import androidx.test.filters.SdkSuppress
import androidx.test.platform.app.InstrumentationRegistry
import dev.ylplayer.yl_player_android.pigeon.*
import okhttp3.mockwebserver.*
import okio.Buffer
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/** Real core resource release/rebuild through the same callbacks used by app lifecycle. */
class YlDashLifecycleInstrumentedTest {
    @Test fun foregroundRebuildPreservesProgrammeAudioAndCrossPeriodProgress() =
        runLifecycle(AndroidDecoderPolicy.SYSTEM_DEFAULT)

    @Test @SdkSuppress(minSdkVersion = 29)
    fun strictHardwareEvidenceFollowsOutputAcrossCodecSwitchAndRebuild() =
        runLifecycle(AndroidDecoderPolicy.HARDWARE_REQUIRED)

    @Test @SdkSuppress(minSdkVersion = 29)
    fun foregroundRestoresAdaptiveQualityAfterMemoryPressure() =
        runLifecycle(AndroidDecoderPolicy.HARDWARE_REQUIRED, pressure = true)

    private fun runLifecycle(policy: AndroidDecoderPolicy, pressure: Boolean = false) {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val context = instrumentation.targetContext
        val assets = instrumentation.context.assets
        val server = MockWebServer()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.path!!.substringBefore('?').removePrefix("/")
                if (path.contains("..")) return MockResponse().setResponseCode(404)
                return MockResponse().setBody(Buffer().write(assets.open(path).use { it.readBytes() }))
            }
        }
        server.start()
        val thread = HandlerThread("p01-lifecycle-probe").also { it.start() }
        val handler = Handler(thread.looper)
        fun <T> owned(action: () -> T): T {
            val result = CompletableFuture<T>()
            handler.post { try { result.complete(action()) } catch (error: Throwable) { result.completeExceptionally(error) } }
            return result.get(10, TimeUnit.SECONDS)
        }
        val probe = YlDashSurfaceProbe(handler)
        val frameError = AtomicReference<Throwable?>()
        var frames = 0
        var pixel = emptyList<Int>()
        val events = mutableListOf<YlEngineEvent>()
        var latest = YlEngineSnapshot()
        var core: YlMedia3Core? = null
        try {
            owned {
                val manifest = if (pressure) "/dash_variants/manifest.mpd" else "/cross-codec.mpd"
                val source = AndroidSourceMessage(AndroidSourceKind.NETWORK, server.url(manifest).toString(), AndroidStreamIntent.ON_DEMAND, AndroidMediaFormat.DASH,
                    networkPolicy = AndroidNetworkPolicyMessage(AndroidNetworkPolicyKind.MANAGED, 3000, 3000, 1, 100, 100, 2))
                val options = AndroidLoadOptionsMessage(false, bufferStrategy = AndroidBufferStrategyMessage(AndroidBufferKind.AUTOMATIC), videoConstraints = AndroidVideoConstraintsMessage())
                val playerOptions = AndroidPlayerOptionsMessage(policy, AndroidAudioPolicy.APP_MANAGED, 100)
                core = YlMedia3Core(context, YlSessionIdentity("p01-lifecycle", "load"), source, options,
                    createMedia3Configuration(source, options, playerOptions), handler,
                    YlEngineVideoOutput(YlCandidateVideoOutput(context)), { event ->
                        events += event
                        when (event) {
                            is YlEngineEvent.Snapshot -> latest = event.value
                            is YlEngineEvent.Tick -> latest = latest.copy(timeline = event.timeline, metrics = event.metrics)
                            else -> Unit
                        }
                    })
                probe.observe({ _, rgb, _, _ -> frames++; pixel = rgb }, frameError::set)
                core!!.initialize()
                core!!.setVolume(0.0)
                core!!.switchOutput(probe.surface, YlOutputIdentity(1L, true))
                core!!.prepare()
                core!!.initializeDecoder()
            }
            fun awaitState(predicate: (YlEngineSnapshot) -> Boolean): YlEngineSnapshot {
                val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(15)
                while (System.nanoTime() < deadline) {
                    val value = owned {
                        assertTrue(events.filterIsInstance<YlEngineEvent.Failed>().toString(), events.none { it is YlEngineEvent.Failed })
                        frameError.get()?.let { throw AssertionError("Surface readback failed", it) }
                        latest.takeIf(predicate)
                    }
                    if (value != null) return value
                    Thread.sleep(20)
                }
                throw AssertionError("Programme lifecycle state timed out: ${owned { latest }}; last events=${owned { events.takeLast(5) }}")
            }
            val codecs = MediaCodecList(MediaCodecList.ALL_CODECS).codecInfos
            fun verifyDecoder(state: YlEngineSnapshot, mime: String, summary: String) {
                instrumentation.sendStatus(2, Bundle().apply { putString("stream", "$summary\n") })
                val codec = codecs.firstOrNull { it.name == state.decoderIdentity && mime in it.supportedTypes }
                assertNotNull(summary, codec)
                if (policy == AndroidDecoderPolicy.HARDWARE_REQUIRED) {
                    check(android.os.Build.VERSION.SDK_INT >= 29)
                    assertTrue(summary, codec!!.isHardwareAccelerated && !codec.isSoftwareOnly)
                    assertEquals(summary, AndroidDecoderMode.HARDWARE, state.decoderMode)
                }
            }
            if (pressure) {
                fun verifyQuality(phase: String, width: Int) {
                    val start = owned { frames }
                    val state = awaitState {
                        frames >= start + 3 && it.geometry?.encodedSize?.width == width.toDouble() &&
                            it.videoTracks.singleOrNull { track -> track.isSelected }?.width == width.toLong() &&
                            it.decoderIdentity != null
                    }
                    verifyDecoder(state, "video/avc", "$phase ms=${state.timeline.positionMs} width=$width " +
                        "decoder=${state.decoderIdentity} mode=${state.decoderMode}")
                }
                awaitState { it.videoTracks.size == 2 }
                owned { core!!.play() }
                verifyQuality("initial", 640)
                owned { core!!.handleRunningLowMemory() }
                verifyQuality("pressure", 320)
                owned {
                    core!!.releaseForLifecycle()
                    assertNull(latest.decoderIdentity)
                    assertEquals(AndroidDecoderMode.UNKNOWN, latest.decoderMode)
                }
                probe.drain()
                owned { core!!.restoreAfterForeground() }
                verifyQuality("foreground", 640)
                return
            }
            fun verifyPeriod(phase: String, second: Boolean, minMs: Long) {
                val mime = if (second) "video/hevc" else "video/avc"
                val width = if (second) 640.0 else 320.0
                val expected = if (second) listOf(255, 255, 0) else listOf(255, 0, 0)
                val start = owned { frames }
                var observed = emptyList<Int>()
                val state = awaitState {
                    observed = pixel
                    frames >= start + 3 && it.timeline.positionMs >= minMs &&
                        it.geometry?.encodedSize?.width == width && it.decoderIdentity != null
                }
                val summary = "$phase ms=${state.timeline.positionMs} width=$width rgb=$observed " +
                    "decoder=${state.decoderIdentity} mode=${state.decoderMode}"
                verifyDecoder(state, mime, summary)
                assertTrue(summary, expected.indices.all { kotlin.math.abs(expected[it] - observed[it]) < 32 })
            }
            val ready = awaitState { it.audioTracks.isNotEmpty() }
            val audio = ready.audioTracks.single().id
            owned { core!!.selectAudioTrack(audio); core!!.seekTo(300); core!!.play() }
            verifyPeriod("initial", false, 400)
            awaitState { it.timeline.positionMs >= 800 }
            val held = owned { core!!.releaseForLifecycle(); core!!.snapshotRestorePoint() }
            Thread.sleep(150)
            val paused = owned { core!!.snapshotRestorePoint() }
            assertEquals(held.positionMs, paused.positionMs)
            assertEquals(audio, paused.selectedAudioTrack)
            owned { core!!.restoreAfterForeground() }
            verifyPeriod("cross", true, 1800)
            val resumed = awaitState { it.timeline.positionMs >= 1800 && it.geometry?.encodedSize?.width == 640.0 }
            assertEquals(audio, owned { core!!.snapshotRestorePoint().selectedAudioTrack })
            assertTrue(resumed.audioTracks.any { it.id == audio && it.isSelected })
            owned {
                core!!.releaseForLifecycle()
                assertNull(latest.decoderIdentity)
                core!!.seekTo(1650)
            }
            probe.drain()
            owned { core!!.restoreAfterForeground() }
            verifyPeriod("restored", true, 1800)
            owned { core!!.seekTo(300) }
            verifyPeriod("backward", false, 400)
            verifyPeriod("recross", true, 1800)
            assertEquals(audio, owned { core!!.snapshotRestorePoint().selectedAudioTrack })
            owned { core!!.stop(); core!!.releaseForLifecycle(); core!!.restoreAfterForeground() }
            val stopped = owned { core!!.snapshotRestorePoint() }
            assertFalse(stopped.playbackIntended)
            owned { core!!.dispose(); core!!.dispose() }
            android.util.Log.i("P01_LIFECYCLE", "heldMs=${held.positionMs} resumedMs=${resumed.timeline.positionMs} audioPreserved=true disposedTwice=true")
        } finally {
            owned { core?.dispose() }
            probe.close()
            thread.quitSafely(); thread.join(2000); server.shutdown()
        }
    }
}
