package dev.ylplayer.yl_player_android

import java.io.Closeable
import java.io.IOException
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import kotlin.test.*
import okhttp3.*
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.mockito.Mockito.*

class YlInitCallsTest {
    private class Clock : YlNetworkClock {
        val delays = mutableListOf<Long>()
        val timers = mutableListOf<() -> Unit>()
        override fun monotonicMs() = 0L
        override fun wallTimeMs() = 0L
        override fun schedule(delayMs: Long, action: () -> Unit): Closeable {
            delays += delayMs
            timers += action
            return Closeable { timers.remove(action) }
        }
    }

    private fun get(url: HttpUrl) = Request.Builder().url(url).header("Accept-Encoding", "identity").build()

    @Test fun `early opens hand unconsumed responses to the loader once without storing a body`() {
        MockWebServer().use { server ->
            val urls = listOf(server.url("/audio"), server.url("/video"))
            val client = YlManagedHttpClient(YlOriginCredentialPolicy(urls[0], emptyMap(), emptyMap()),
                NetworkConfiguration(2_000, 2_000, 0, 0, 0, 3))
            val clock = Clock()
            val calls = YlInitCalls(client, YlHttpOrigin.from(urls[0]), clock)
            try {
                repeat(2) { server.enqueue(MockResponse().setHeader("Cache-Control", "no-store").setBody("init")) }
                calls.prepare(urls)
                calls.prepare(urls)
                assertEquals(setOf("/audio", "/video"), (1..2).map { server.takeRequest(3, TimeUnit.SECONDS)?.path }.toSet())
                val claimed = urls.map { calls.newCall(get(it)) }
                clock.timers.forEach { it() }
                assertFalse(claimed[0].isExecuted())
                val delivered = CompletableFuture<Response>()
                claimed[0].enqueue(object : Callback {
                    override fun onResponse(call: Call, response: Response) { delivered.complete(response) }
                    override fun onFailure(call: Call, e: IOException) { delivered.completeExceptionally(e) }
                })
                delivered.get(3, TimeUnit.SECONDS).use { assertEquals("init", it.body!!.string()) }
                claimed[1].execute().use { assertEquals("init", it.body!!.string()) }
                assertFailsWith<IllegalStateException> { claimed[0].execute() }
                assertEquals(2, server.requestCount)
                server.enqueue(MockResponse().setBody("new"))
                calls.newCall(get(urls[0])).execute().use { assertEquals("new", it.body!!.string()) }
                assertEquals(3, server.requestCount)
            } finally {
                calls.discard()
                client.close()
            }
        }
    }

    @Test fun `handoff covers a disconnect plus the resumed body and rejects a cancelled transfer`() {
        val urls = listOf("https://example.org/a".toHttpUrl(), "https://example.org/v".toHttpUrl())
        val started = mutableListOf<Call>()
        val clock = Clock()
        val factory = object : Call.Factory {
            override fun newCall(request: Request): Call = mock(Call::class.java).also {
                started.add(it)
                `when`(it.request()).thenReturn(request)
            }
        }
        val calls = YlInitCalls(factory, YlHttpOrigin.from(urls[0]), clock)
        calls.prepare(urls)
        assertEquals(listOf(4_000L, 4_000L), clock.delays)
        `when`(started[0].isCanceled()).thenReturn(true)
        assertSame(calls.newCall(get(urls[0])), started[2])
        verify(started[0]).cancel()
        val taken = calls.newCall(get(urls[1]))
        clock.timers.forEach { it() }
        calls.discard()
        verify(started[1], never()).cancel()
        taken.cancel()
        verify(started[1]).cancel()
        assertEquals(3, started.size)
    }

    @Test fun `only matching anonymous requests can claim opens and expired calls cannot cancel replacements`() {
        val urls = listOf("https://example.org/a".toHttpUrl(), "https://example.org/v".toHttpUrl())
        val started = mutableListOf<Call>()
        val clock = Clock()
        val factory = object : Call.Factory {
            override fun newCall(request: Request): Call = mock(Call::class.java).also {
                started.add(it)
                `when`(it.request()).thenReturn(request)
            }
        }
        val calls = YlInitCalls(factory, YlHttpOrigin.from(urls[0]), clock)
        calls.prepare(listOf(urls[0], urls[0]))
        calls.prepare(listOf(urls[0], "https://other.example/v".toHttpUrl()))
        calls.prepare(listOf(urls[0], "https://example.org/v?token=x".toHttpUrl()))
        assertTrue(started.isEmpty())
        calls.prepare(urls)
        assertEquals(2, started.size)
        val range = get(urls[0]).newBuilder().header("Range", "bytes=1-").build()
        assertSame(calls.newCall(range), started[2])
        calls.discard()
        verify(started[0]).cancel()
        verify(started[1]).cancel()
        calls.prepare(urls)
        clock.timers.take(2).forEach { it() }
        verify(started[3], never()).cancel()
        clock.timers.drop(2).forEach { it() }
        verify(started[3]).cancel()
        verify(started[4]).cancel()
    }
}
