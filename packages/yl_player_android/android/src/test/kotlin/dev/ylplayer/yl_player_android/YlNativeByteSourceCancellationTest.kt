package dev.ylplayer.yl_player_android

import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.Call
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody
import okhttp3.Protocol
import okio.Buffer
import kotlin.test.*
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class YlNativeByteSourceCancellationTest {
    @Test fun bulkCancellationKeepsConcurrentCallsReachableUntilCancelled() {
        val url = "http://127.0.0.1/fixture".toHttpUrl()
        val client = YlManagedHttpClient(YlOriginCredentialPolicy(url, emptyMap(), emptyMap()), null)
        val request = Request.Builder().url(url).build()
        val worker = Executors.newSingleThreadExecutor()
        val started = CountDownLatch(1)
        try {
            val calls = worker.submit<List<Call>> {
                started.countDown()
                List(8192) { index ->
                    client.newCall(request).also { if (index % 2 == 0) it.cancel() }
                }
            }
            assertTrue(started.await(5, TimeUnit.SECONDS))
            while (!calls.isDone) client.cancelAll()
            client.cancelAll()
            assertTrue(calls.get().all { it.isCanceled() })
        } finally {
            worker.shutdownNow()
            client.close()
        }
    }

    @Test fun closeCancelsClonesAndPreventsNewWork() {
        val url = "http://127.0.0.1/fixture".toHttpUrl()
        val client = YlManagedHttpClient(YlOriginCredentialPolicy(url, emptyMap(), emptyMap()), null)
        val request = Request.Builder().url(url).build()
        val original = client.newCall(request)
        val clone = original.clone()
        client.close()
        for (call in listOf(original, clone, original.clone(), client.newCall(request))) {
            assertTrue(call.isCanceled())
            assertFailsWith<YlRequestCancelledException> { call.execute() }
        }
    }

    @Test fun failedAvioReadRetainsCauseAcrossSeekAndClearsAfterSuccessfulRead() {
        var fails = true
        val source = YlFailureRecordingByteSource(object : YlNativeByteSource {
            override fun read(target: ByteBuffer): Int {
                if (fails) throw YlHttpStatusException(403)
                target.put(1.toByte()); return 1
            }
            override fun seek(offset: Long, whence: Int) = -3L
            override fun cancel() {}
            override fun close() {}
        })
        assertFailsWith<YlHttpStatusException> { source.read(ByteBuffer.allocate(1)) }
        source.seek(0, 0)
        assertEquals("network.http_forbidden", YlFailureMapper(YlSafeDiagnostics {}).toMessage(assertNotNull(source.lastFailure)).code)
        fails = false
        assertEquals(1, source.read(ByteBuffer.allocate(1)))
        assertNull(source.lastFailure)
        source.close()
    }

    @Test fun realRangeAndHlsSourcesRetainUpstreamStatusForAvio() {
        for (className in listOf("YlHttpRangeByteSource", "YlHlsByteSource")) {
            okhttp3.mockwebserver.MockWebServer().use { server ->
                server.enqueue(okhttp3.mockwebserver.MockResponse().setResponseCode(404).setBody("secret"))
                val url = server.url("/media").newBuilder().host("127.0.0.1").build()
                val credentials = YlOriginCredentialPolicy(url, emptyMap(), emptyMap())
                val calls = YlManagedHttpClient(credentials, null)
                val type = Class.forName("dev.ylplayer.yl_player_android.$className")
                val raw = type.declaredConstructors.single().apply { isAccessible = true }
                    .newInstance(url.toString(), calls, credentials) as YlNativeByteSource
                val source = YlFailureRecordingByteSource(raw)
                try {
                    assertFailsWith<YlHttpStatusException> { source.read(ByteBuffer.allocate(1)) }
                    val failure = YlFailureMapper(YlSafeDiagnostics {}).toMessage(assertNotNull(source.lastFailure))
                    assertEquals("network.http_status.404", failure.code)
                    assertTrue(failure.message.contains("not found"))
                    assertFalse(failure.message.contains("secret"))
                } finally { source.close() }
            }
        }
    }

    @Test fun cancellationDoesNotCloseTheResponseOnTheCallingThread() {
        val url="http://127.0.0.1/media.flv".toHttpUrl()
        val credentials=YlOriginCredentialPolicy(url,emptyMap(),emptyMap())
        val calls=YlManagedHttpClient(credentials,null)
        val type=Class.forName("dev.ylplayer.yl_player_android.YlHttpRangeByteSource")
        val source=type.declaredConstructors.single().apply {isAccessible=true}
            .newInstance(url.toString(),calls,credentials) as YlNativeByteSource
        val closedOn=mutableListOf<Thread>()
        val body=object:ResponseBody() {
            override fun contentType()=null
            override fun contentLength()=1L
            override fun source()=Buffer().writeByte(1)
            override fun close() {closedOn.add(Thread.currentThread())}
        }
        val response=Response.Builder().request(Request.Builder().url(url).build())
            .protocol(Protocol.HTTP_1_1).code(200).message("OK").body(body).build()
        type.getDeclaredField("response").apply {isAccessible=true}.set(source,response)
        try {
            source.cancel()
            // A worker may have passed its cancelled check before registering the next request.
            assertTrue(calls.newCall(response.request).isCanceled())
            assertTrue(closedOn.isEmpty(),"Cancellation must not drain an HTTP body on the UI caller")
            assertEquals(-2,source.read(ByteBuffer.allocate(1)))
            val worker=Thread { source.close(); source.close() }
            worker.start();worker.join(2000)
            assertFalse(worker.isAlive)
            assertEquals(listOf(worker),closedOn)
        } finally { source.close() }
    }
}
