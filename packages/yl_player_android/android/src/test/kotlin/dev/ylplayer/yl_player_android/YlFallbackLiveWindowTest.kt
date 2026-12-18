package dev.ylplayer.yl_player_android

import android.content.Context
import dev.ylplayer.yl_player_android.pigeon.*
import java.nio.ByteBuffer
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.mockito.Mockito.mock
import kotlin.test.*

class YlFallbackLiveWindowTest {
    private fun playlist(first: Int, ended: Boolean = false) = MockResponse().setBody(buildString {
        appendLine("#EXTM3U")
        appendLine("#EXT-X-TARGETDURATION:2")
        appendLine("#EXT-X-MEDIA-SEQUENCE:$first")
        repeat(4) { appendLine("#EXTINF:2,\n${first + it}.ts") }
        if (ended) appendLine("#EXT-X-ENDLIST")
    })

    private fun source(server: MockWebServer, live: Boolean = true, hls: Boolean = true) = YlNativeByteSourceFactory.create(
        mock(Context::class.java),
        AndroidSourceMessage(AndroidSourceKind.NETWORK, server.url(if (hls) "/media.m3u8" else "/stream.ts").toString(),
            if (live) AndroidStreamIntent.LIVE else AndroidStreamIntent.ON_DEMAND,
            if (hls) AndroidMediaFormat.HLS else AndroidMediaFormat.AUTOMATIC),
        AndroidLoadOptionsMessage(false, bufferStrategy = AndroidBufferStrategyMessage(AndroidBufferKind.AUTOMATIC),
            videoConstraints = AndroidVideoConstraintsMessage()),
    ) { _, _ -> }

    private fun readByte(input: YlNativeByteSource): Char {
        val target = ByteBuffer.allocate(1)
        assertEquals(1, input.read(target))
        return target.get(0).toInt().toChar()
    }

    @Test fun cancellingAnIdleLiveWindowWakesTheReaderWithoutAnotherRequest() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\n1.ts\n"))
            server.enqueue(MockResponse().setBody("a"))
            source(server).use { input ->
                assertEquals('a', readByte(input))
                val next = FutureTask { input.read(ByteBuffer.allocate(1)) }
                val reader = Thread(next).apply { start() }
                try {
                    val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
                    while (reader.state != Thread.State.TIMED_WAITING && !next.isDone && System.nanoTime() < deadline) {
                        Thread.sleep(5)
                    }
                    assertEquals(Thread.State.TIMED_WAITING, reader.state)
                    input.cancel()
                    assertTrue(next.get(750, TimeUnit.MILLISECONDS) <= 0)
                    assertEquals(2, server.requestCount)
                } finally {
                    input.cancel()
                    reader.join(3000)
                }
            }
        }
    }

    @Test fun liveEdgeReloadsTheWindowBeforeFetchingAnotherSegment() {
        MockWebServer().use { server ->
            server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest) = when (request.path) {
                    "/media.m3u8" -> playlist(if (server.requestCount == 1) 10 else 30)
                    "/11.ts" -> if (server.requestCount > 2) MockResponse().setResponseCode(410) else MockResponse().setBody("old")
                    "/31.ts" -> MockResponse().setBody("new")
                    else -> MockResponse().setResponseCode(404)
                }
            }
            source(server).use { input ->
                assertEquals('o', readByte(input))
                assertTrue(input.isLivePlaylist)
                assertEquals(2_000_000L, input.seekTime(Long.MAX_VALUE))
                assertEquals('n', readByte(input))
            }
            assertEquals(4, server.requestCount)
            assertEquals(listOf("/media.m3u8", "/11.ts", "/media.m3u8", "/31.ts"),
                List(4) { server.takeRequest().path })
        }
    }

    @Test fun aServerThatExplicitlyDisallowsRangesKeepsItsOpenResponse() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setHeader("Accept-Ranges", "none").setBody("abc"))
            source(server, live = false, hls = false).use { input ->
                assertEquals('a', readByte(input))
                assertFalse(input.supportsSeeking)
                assertEquals(3L, input.seek(0, 0x10000))
                assertEquals(-3L, input.seek(0, 0))
                assertEquals('b', readByte(input))
            }
            assertEquals(1, server.requestCount)
        }
    }

    @Test fun failedRefreshDoesNotDiscardUnreadBytesOrRewindTheOldWindow() {
        MockWebServer().use { server ->
            server.enqueue(playlist(10))
            server.enqueue(MockResponse().setBody("old"))
            server.enqueue(MockResponse().setResponseCode(410))
            source(server).use { input ->
                assertEquals('o', readByte(input))
                assertFailsWith<YlHttpStatusException> { input.seekTime(Long.MAX_VALUE) }
                assertEquals('l', readByte(input))
            }
            assertEquals(3, server.requestCount)
        }
    }

    @Test fun onDemandSeekReusesThePlaylistAndHonoursPosition() {
        MockWebServer().use { server ->
            server.enqueue(playlist(10, ended = true))
            server.enqueue(MockResponse().setBody("old"))
            server.enqueue(MockResponse().setBody("new"))
            source(server, live = false).use { input ->
                assertEquals('o', readByte(input))
                assertFalse(input.isLivePlaylist)
                assertEquals(4_000_000L, input.seekTime(4_500_000))
                assertEquals('n', readByte(input))
            }
            assertEquals(3, server.requestCount)
            assertEquals(listOf("/media.m3u8", "/10.ts", "/12.ts"), List(3) { server.takeRequest().path })
        }
    }
}
