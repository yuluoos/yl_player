package dev.ylplayer.yl_player_android

import android.os.Handler
import androidx.test.filters.SdkSuppress
import androidx.test.platform.app.InstrumentationRegistry
import dev.ylplayer.yl_player_android.pigeon.*
import io.flutter.view.TextureRegistry
import java.io.File
import java.net.InetAddress
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okio.Buffer
import org.junit.Assert.*
import org.junit.Test

class YlFallbackHandoffInstrumentedTest {
    @Test fun quiesceFreesTheSurfaceAndRollbackPresentsNewFrames() = checkRollback()

    @Test @SdkSuppress(minSdkVersion = 29)
    fun strictFallbackProvesEachDecoderAfterSurfaceHandoff() =
        checkRollback(policy = AndroidDecoderPolicy.HARDWARE_REQUIRED)

    @Test fun fallbackAtZeroOverridesTheOriginalStartOffset() = checkRollback(resumeAtMs = 0)

    @Test fun liveRollbackKeepsTheStreamAndResumesAtANewKeyFrame() = checkContinuousStream(true)
    @Test fun rollbackWithoutRangeSupportKeepsTheResponseOpen() = checkContinuousStream(false)
    @Test fun fallbackWithoutRangeSupportDoesNotSeekOrReconnect() = checkContinuousStream(false, resumeAtMs = 900)

    private fun checkContinuousStream(live: Boolean, resumeAtMs: Long? = null) {
        val assets = InstrumentationRegistry.getInstrumentation().context.assets
        val bytes = assets.open("format_matrix/ts-avc-ac3.ts").use { it.readBytes() }
        MockWebServer().use { server ->
            server.start(InetAddress.getByName("127.0.0.1"), 0)
            val response = MockResponse().setChunkedBody(Buffer().write(bytes), 4096)
            if (!live) response.setHeader("Accept-Ranges", "none")
            server.enqueue(response)
            server.enqueue(MockResponse().setResponseCode(416))
            val source = AndroidSourceMessage(AndroidSourceKind.NETWORK, "http://127.0.0.1:${server.port}/live.ts",
                if (live) AndroidStreamIntent.LIVE else AndroidStreamIntent.ON_DEMAND, AndroidMediaFormat.AUTOMATIC)
            checkRollback(source, live, resumeAtMs)
            assertEquals(1, server.requestCount)
        }
    }

    @Test fun automaticHlsRollbackRequestsTheNewLiveWindow() {
        val assets = InstrumentationRegistry.getInstrumentation().context.assets
        val bytes = assets.open("format_matrix/ts-avc-ac3.ts").use { it.readBytes() }
        val moved = AtomicBoolean()
        val fetched = AtomicBoolean()
        MockWebServer().use { server ->
            server.start(InetAddress.getByName("127.0.0.1"), 0)
            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    val first = if (moved.get()) 30 else 10
                    if (request.path == "/live.m3u8") return MockResponse().setBody(buildString {
                        appendLine("#EXTM3U")
                        appendLine("#EXT-X-TARGETDURATION:4")
                        appendLine("#EXT-X-MEDIA-SEQUENCE:$first")
                        repeat(3) { appendLine("#EXTINF:4,\n${first + it}.ts") }
                    })
                    if (request.path == "/30.ts") fetched.set(true)
                    if (request.path !in (first..first + 2).map { "/$it.ts" }) return MockResponse().setResponseCode(410)
                    return MockResponse().setBody(Buffer().write(bytes))
                }
            }
            val source = AndroidSourceMessage(AndroidSourceKind.NETWORK, "http://127.0.0.1:${server.port}/live.m3u8",
                AndroidStreamIntent.AUTOMATIC, AndroidMediaFormat.HLS)
            checkRollback(source, true) { moved.set(true) }
            assertTrue(fetched.get())
        }
    }

    private fun checkRollback(
        source: AndroidSourceMessage? = null,
        live: Boolean = false,
        resumeAtMs: Long? = null,
        policy: AndroidDecoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED,
        beforeRollback: () -> Unit = {},
    ) = runBlocking<Unit> {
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
        val seeks = mutableListOf<Long>()
        val firstReadyMs = AtomicLong(-1)
        val snapshots = java.util.concurrent.ConcurrentHashMap<String, YlEngineSnapshot>()
        fun verifyHardware(id: String, stage: String) {
            if (policy != AndroidDecoderPolicy.HARDWARE_REQUIRED) return
            check(android.os.Build.VERSION.SDK_INT >= 29)
            val state = checkNotNull(snapshots[id])
            val info = android.media.MediaCodecList(android.media.MediaCodecList.ALL_CODECS).codecInfos
                .first { it.name == state.decoderIdentity && "video/avc" in it.supportedTypes }
            assertTrue(info.isHardwareAccelerated && !info.isSoftwareOnly)
            assertEquals(AndroidDecoderMode.HARDWARE, state.decoderMode)
            instrumentation.sendStatus(2, android.os.Bundle().apply {
                putString("stream", "fallback $stage decoder=${state.decoderIdentity} mode=${state.decoderMode}\n")
            })
        }
        fun engine(id: String, pts: AtomicLong, stream: AndroidSourceMessage? = null) = YlNativeFallbackEngine(
            context, YlSessionIdentity(id, "load-$id"),
            stream ?: AndroidSourceMessage(AndroidSourceKind.FILE, file.absolutePath, AndroidStreamIntent.ON_DEMAND,
                AndroidMediaFormat.AUTOMATIC),
            AndroidLoadOptionsMessage(false, startPositionMs = if (resumeAtMs == 0L && id == "original") 1500 else null,
                bufferStrategy = AndroidBufferStrategyMessage(AndroidBufferKind.AUTOMATIC),
                videoConstraints = AndroidVideoConstraintsMessage()),
            AndroidPlayerOptionsMessage(policy, AndroidAudioPolicy.APP_MANAGED, 100),
            dispatcher = Dispatchers.Unconfined, observeVideo = pts::set,
            seekNative = { native, target ->
                seeks.add(target)
                native.seekTo(target)
            },
        ).also { engine ->
            engine.registerCallback { _, event ->
                if (event is YlEngineEvent.Snapshot) snapshots[id] = event.value
                if (id == "original" && event is YlEngineEvent.Snapshot && event.value.status == AndroidPlaybackStatus.READY)
                    firstReadyMs.compareAndSet(-1, event.value.timeline.positionMs)
                if (event is YlEngineEvent.Failed) failure.set(AssertionError(event.kind.toString(), event.cause))
            }
        }
        val originalPts = AtomicLong(-1)
        val candidatePts = AtomicLong(-1)
        val original = engine("original", originalPts, source)
        val candidate = engine("candidate", candidatePts)
        suspend fun expectFrames(pts: AtomicLong, minimumUs: Long, previousCount: Int) = withTimeout(8000) {
            while (pts.get() < minimumUs || pixels.get() <= previousCount) {
                failure.get()?.let { throw it }
                delay(10)
            }
        }
        try {
            original.prepare()
            if (resumeAtMs != null) {
                original.activateAfterFailure(output, YlEngineRestorePoint(resumeAtMs, false, false))
                assertEquals(0L, firstReadyMs.get())
                assertTrue(seeks.isEmpty())
            } else original.activate(output)
            original.setVolume(0.0)
            original.play()
            expectFrames(originalPts, 200_000, 0)
            verifyHardware("original", "initial")
            val point = original.quiesce()
            assertEquals(live, point.liveEdge)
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
            verifyHardware("candidate", "candidate")
            candidate.quiesce()
            probe.drain()
            val beforeRestore = pixels.get()
            originalPts.set(-1)
            snapshots.remove("original")
            beforeRollback()
            original.restore(point, output)
            expectFrames(originalPts, point.positionMs * 1000 + 100_000, beforeRestore)
            verifyHardware("original", "restored")
            val expectedSeeks = when {
                source == null -> listOf(point.positionMs * 1000)
                source.format == AndroidMediaFormat.HLS -> listOf(Long.MAX_VALUE)
                else -> emptyList()
            }
            assertEquals(expectedSeeks, seeks)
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
