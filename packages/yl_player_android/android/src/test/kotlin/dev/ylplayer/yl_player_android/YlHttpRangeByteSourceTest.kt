package dev.ylplayer.yl_player_android

import java.io.IOException
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.test.*
import okhttp3.Request
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.SocketPolicy

class YlHttpRangeByteSourceTest {
    private fun span(start: Int, text: String, total: Int = 9, tag: String = "\"video\"") =
        MockResponse().setResponseCode(206).setBody(text)
            .setHeader("Content-Range", "bytes $start-${start + text.length - 1}/$total")
            .setHeader("ETag", tag)

    private fun withSource(managed: Boolean = false, block: (MockWebServer, YlNativeByteSource) -> Unit) {
        MockWebServer().use { server ->
            val url = server.url("/movie").newBuilder().host("127.0.0.1").build()
            val policy = YlOriginCredentialPolicy(url, emptyMap(), emptyMap())
            val config = if (managed) NetworkConfiguration(2000, 2000, 0, 0, 0, 3) else null
            val client = YlManagedHttpClient(policy, config)
            val type = Class.forName("dev.ylplayer.yl_player_android.YlHttpRangeByteSource")
            val input = type.declaredConstructors.single().apply { isAccessible = true }
                .newInstance(url.toString(), client, policy) as YlNativeByteSource
            YlFailureRecordingByteSource(input).use { block(server, it) }
        }
    }

    @Test fun readOnlyFillsRemainingAvioWindowAndAdvancesByDeliveredBytes() {
        withSource { server, input ->
            server.enqueue(span(2, "cd"))
            server.enqueue(span(4, "efghi"))
            input.seek(2, 0)
            val target = ByteBuffer.allocateDirect(70_000)
            target.put('!'.code.toByte())
            target.limit(1)
            assertEquals(0, input.read(target))
            assertEquals(0, server.requestCount)
            target.limit(69_999)
            assertEquals(2, input.read(target))
            assertEquals(69_999, target.limit())
            assertEquals(3, target.position())
            assertEquals(4L, input.seek(0, 1))
            target.limit(5)
            assertEquals(2, input.read(target))
            assertEquals(6L, input.seek(0, 1))
            target.flip()
            assertEquals("!cdef", Charsets.UTF_8.decode(target).toString())
            assertEquals(2, server.requestCount)
        }
    }

    @Test fun contiguousShortResponsesReachActualEofUnderEitherPolicy() {
        for (managed in listOf(false, true)) withSource(managed) { server, input ->
            server.enqueue(span(2, "cd"))
            server.enqueue(span(4, "efg").setChunkedBody("efg", 1))
            server.enqueue(span(7, "hi"))
            input.seek(2, 0)
            val buffer = ByteBuffer.allocateDirect(10)
            while (input.read(buffer) > 0) Unit
            assertEquals(7, buffer.position())
            buffer.flip()
            assertEquals("cdefghi", Charsets.UTF_8.decode(buffer).toString())
            assertEquals(0, input.read(ByteBuffer.allocate(1)))
            assertEquals(3, server.requestCount)
            for (offset in listOf(2, 4, 7)) {
                val request = server.takeRequest()
                assertEquals("bytes=$offset-", request.getHeader("Range"))
                assertEquals(if (offset == 2) null else "\"video\"", request.getHeader("If-Range"))
            }
        }
    }

    @Test fun rejectChangedOrIgnoredContinuationBeforeReturningAnyOfItsBytes() {
        for (invalid in listOf(
            span(4, "efghi", tag = "\"other\""),
            span(4, "efghi", total = 10),
            span(4, "efghi").addHeader("Content-Range", "bytes 4-8/9"),
            span(4, "efghi").setHeader("Content-Range", "bytes 4-6/9"),
            span(5, "fghi"),
            span(4, "efghi").setHeader("Content-Encoding", "gzip"),
            span(4, "efghi").removeHeader("ETag"),
            MockResponse().setBody("abcdefghi").setHeader("ETag", "\"video\""),
        )) withSource { server, input ->
            server.enqueue(span(2, "cd"))
            server.enqueue(invalid)
            input.seek(2, 0)
            val target = ByteBuffer.allocate(12)
            assertEquals(2, input.read(target))
            assertFailsWith<IOException> { input.read(target) }
            assertEquals(2, target.position())
            assertNotNull(input.lastFailure)
            assertEquals(2, server.requestCount)
        }
    }

    @Test fun ambiguousOrWeakValidatorsCannotJoinResponses() {
        for (first in listOf(
            span(2, "cd").removeHeader("ETag"),
            span(2, "cd", tag = "W/\"video\""),
            span(2, "cd", tag = "\"one\", \"two\""),
            span(2, "cd").addHeader("ETag", "\"other\""),
        )) withSource { server, input ->
            server.enqueue(first)
            server.enqueue(span(4, "efghi"))
            input.seek(2, 0)
            val target = ByteBuffer.allocate(12)
            assertEquals(2, input.read(target))
            assertFailsWith<IOException> { input.read(target) }
            assertEquals(1, server.requestCount)
        }
    }

    @Test fun seekAndCancelDoNotFetchTheRestOfTheOldSpan() {
        withSource { server, input ->
            server.enqueue(span(2, "cd"))
            server.enqueue(span(6, "gh"))
            val target = ByteBuffer.allocate(10)
            input.seek(2, 0)
            assertEquals(2, input.read(target))
            assertEquals(9L, input.seek(0, 0x10000))
            assertEquals(6L, input.seek(6, 0))
            assertEquals(2, input.read(target))
            input.cancel()
            assertEquals(-2, input.read(target))
            assertEquals(2, server.requestCount)
            assertEquals("bytes=2-", server.takeRequest().getHeader("Range"))
            assertEquals("bytes=6-", server.takeRequest().getHeader("Range"))
        }
    }

    @Test fun openRangeAdvertisesTheLogicalLengthButBoundedRangesStopAtTheRequestedEnd() {
        for (open in listOf(true, false)) MockWebServer().use { server ->
            server.enqueue(span(2, "cd"))
            server.enqueue(span(4, "efghi"))
            val url = server.url("/video")
            val calls = YlManagedHttpClient(YlOriginCredentialPolicy(url, emptyMap(), emptyMap()), null)
            val range = if (open) "bytes=2-" else "bytes=2-3"
            try {
                calls.newCall(Request.Builder().url(url).header("Range", range).build()).execute().use {
                    assertEquals(if (open) 7L else 2L, it.body!!.contentLength())
                    assertEquals(if (open) "bytes 2-8/9" else "bytes 2-3/9", it.header("Content-Range"))
                    assertEquals(if (open) "cdefghi" else "cd", it.body!!.string())
                }
                assertEquals(if (open) 2 else 1, server.requestCount)
            } finally { calls.close() }
        }
    }

    @Test fun successfulSpansNeverResetTheManagedRetryBudget() {
        MockWebServer().use { server ->
            server.enqueue(span(2, "cd"))
            server.enqueue(MockResponse().setResponseCode(503))
            server.enqueue(span(4, "ef"))
            server.enqueue(MockResponse().setResponseCode(503))
            server.enqueue(span(6, "ghi"))
            val url = server.url("/video")
            val retries = mutableListOf<Int>()
            val calls = YlManagedHttpClient(YlOriginCredentialPolicy(url, emptyMap(), emptyMap()),
                NetworkConfiguration(2000, 2000, 1, 1, 100, 3), onRetry = { retries += it.index })
            try {
                val request = Request.Builder().url(url).header("Range", "bytes=2-").build()
                calls.newCall(request).execute().use {
                    val body = it.body!!.source()
                    assertEquals("cdef", body.readUtf8(4))
                    repeat(2) {
                        assertEquals(503, assertFailsWith<YlHttpStatusException> { body.readByte() }.status)
                    }
                }
                assertEquals(listOf(1), retries)
                assertEquals(4, server.requestCount)
            } finally { calls.close() }
        }
    }

    @Test fun truncatedSecondSpanResumesToItsOwnEndThenContinuesNormally() {
        MockWebServer().use { server ->
            server.enqueue(span(1, "b"))
            server.enqueue(span(2, "cdef").setSocketPolicy(SocketPolicy.DISCONNECT_DURING_RESPONSE_BODY))
            server.enqueue(span(4, "ef"))
            server.enqueue(span(6, "ghi"))
            val url = server.url("/video")
            val retries = mutableListOf<Int>()
            val calls = YlManagedHttpClient(YlOriginCredentialPolicy(url, emptyMap(), emptyMap()),
                NetworkConfiguration(2000, 2000, 1, 1, 100, 3), onRetry = { retries += it.index })
            try {
                val request = Request.Builder().url(url).header("Range", "bytes=1-").build()
                calls.newCall(request).execute().use { assertEquals("bcdefghi", it.body!!.string()) }
                assertEquals(listOf(1), retries)
                assertEquals(4, server.requestCount)
                assertEquals(listOf("bytes=1-", "bytes=2-", "bytes=4-5", "bytes=6-"),
                    List(4) { server.takeRequest().getHeader("Range") })
            } finally { calls.close() }
        }
    }

    @Test fun continuationCannotFollowRedirectToADifferentRepresentation() {
        withSource(managed = true) { server, input ->
            server.enqueue(span(2, "cd"))
            server.enqueue(MockResponse().setResponseCode(302).setHeader("Location", "/other"))
            server.enqueue(span(4, "efghi"))
            input.seek(2, 0)
            val target = ByteBuffer.allocate(12)
            assertEquals(2, input.read(target))
            assertFailsWith<IOException> { input.read(target) }
            assertEquals(2, target.position())
            assertEquals(2, server.requestCount)
        }
    }

    @Test fun continuationRechecksCredentialPolicyAndCountsOnlyReceivedBytes() {
        MockWebServer().use { server ->
            server.enqueue(span(2, "cd"))
            server.enqueue(span(4, "efghi"))
            val url = server.url("/video")
            val policy = YlOriginCredentialPolicy(url, emptyMap(), mapOf("Authorization" to "initial"))
            val counter = YlNetworkByteCounter()
            val calls = YlManagedHttpClient(policy, null, networkBytes = counter)
            try {
                val request = Request.Builder().url(url).header("Range", "bytes=2-").build()
                calls.newCall(request).execute().use {
                    val body = it.body!!.source()
                    assertEquals("cd", body.readUtf8(2))
                    assertEquals(2L, counter.bytesReceived)
                    assertEquals(1, server.requestCount)
                    policy.markStripped(url)
                    assertEquals("efghi", body.readUtf8())
                    assertEquals(7L, counter.bytesReceived)
                }
                assertEquals("initial", server.takeRequest().getHeader("Authorization"))
                assertNull(server.takeRequest().getHeader("Authorization"))
            } finally { calls.close() }
        }
    }

    @Test fun cancelWhileWaitingForContinuationHeadersPreventsRetry() {
        MockWebServer().use { server ->
            server.enqueue(span(2, "cd"))
            server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE))
            val url = server.url("/video")
            val calls = YlManagedHttpClient(YlOriginCredentialPolicy(url, emptyMap(), emptyMap()),
                NetworkConfiguration(10000, 2000, 2, 1, 100, 3))
            val executor = Executors.newSingleThreadExecutor()
            try {
                val call = calls.newCall(Request.Builder().url(url).header("Range", "bytes=2-").build())
                val read = executor.submit<IOException> {
                    assertFailsWith<IOException> { call.execute().use { it.body!!.string() } }
                }
                assertNotNull(server.takeRequest(2, TimeUnit.SECONDS))
                val next = assertNotNull(server.takeRequest(2, TimeUnit.SECONDS))
                assertEquals("bytes=4-", next.getHeader("Range"))
                call.cancel()
                assertIs<YlRequestCancelledException>(read.get(2, TimeUnit.SECONDS))
                assertEquals(2, server.requestCount)
            } finally { calls.close(); executor.shutdownNow() }
        }
    }
}
