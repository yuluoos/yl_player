package dev.ylplayer.yl_player_android

import java.io.*
import java.util.concurrent.*
import okhttp3.*
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.mockwebserver.*
import kotlin.test.*
import okio.buffer

class YlManagedRedirectInterceptorTest {
    @Test fun `managed requests only reuse persistent connections even before a legacy server sends FIN`() {
        for ((status, keepAlive, expected) in listOf(
            Triple("HTTP/1.0 200 OK", false, listOf(0, 0, 0)),
            Triple("HTTP/1.0 200 OK", true, listOf(0, 1, 2)),
            Triple("HTTP/1.1 200 OK", false, listOf(0, 1, 2)),
        )) MockWebServer().use { server ->
            // Leave the socket open so the test does not depend on FIN timing.
            repeat(3) {
                server.enqueue(MockResponse().setStatus(status).setBody("media").apply {
                    if (keepAlive) addHeader("Connection", "Keep-Alive")
                })
            }
            val client = client(server)
            try {
                val sequence = (1..3).map {
                    client.newCall(Request.Builder().url(server.address("/$it.ts")).build()).execute().use {
                        assertEquals("media", it.body!!.string())
                    }
                    server.takeRequest(1, TimeUnit.SECONDS)!!.sequenceNumber
                }
                assertEquals(expected, sequence, "$status keepAlive=$keepAlive")
            } finally { client.close() }
        }
    }

    @Test fun `legacy origin keeps managed retry limits and does not disable pooling on another port`() {
        MockWebServer().use { legacy -> MockWebServer().use { modern ->
            repeat(2) {
                legacy.enqueue(MockResponse().setStatus("HTTP/1.0 503 Busy").setBody("busy"))
                modern.enqueue(MockResponse().setBody("ok"))
            }
            val retries = mutableListOf<YlHttpRetry>()
            val client = client(legacy, config = network(1), retries = retries::add)
            fun get(server: MockWebServer) = client.newCall(Request.Builder().url(server.address("/")).build())
                .execute().use { it.body!!.string() }
            try {
                assertEquals("ok", get(modern))
                assertEquals("busy", get(legacy))
                assertEquals("ok", get(modern))
                assertEquals(listOf(1), retries.map { it.index })
                assertEquals(2, legacy.requestCount)
                assertEquals(listOf(0, 0), List(2) { legacy.takeRequest().sequenceNumber })
                assertEquals(listOf(0, 1), List(2) { modern.takeRequest().sequenceNumber })
            } finally { client.close() }
        } }
    }

    @Test fun `logs retain real upstream statuses across managed retries without exposing request data`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setResponseCode(503).setBody("secret body"))
            server.enqueue(MockResponse().setResponseCode(404).setBody("private body"))
            val lines = mutableListOf<String>()
            val client = YlManagedHttpClient(YlOriginCredentialPolicy(server.address("/"), emptyMap(), emptyMap()),
                network(1), diagnostics = YlSafeDiagnostics(lines::add))
            try {
                client.newCall(Request.Builder().url(server.address("/secret?token=private")).build()).execute().use {
                    assertEquals(404, it.code)
                }
                assertEquals(2, server.requestCount)
                assertTrue(lines.any { it.contains("httpStatus=503") && it.contains("unavailable") })
                assertTrue(lines.any { it.contains("httpStatus=404") && it.contains("not found") })
                // A random diagnostic UUID may contain 599; only the HTTP field is a status.
                assertTrue(lines.none { it.contains("httpStatus=599") || it.contains("private") || it.contains("secret") })
            } finally { client.close() }
        }
    }

    @Test fun `redirect limit log includes the actual upstream redirect status`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setResponseCode(302).addHeader("Location", "/next"))
            val lines = mutableListOf<String>()
            val client = YlManagedHttpClient(YlOriginCredentialPolicy(server.address("/"), emptyMap(), emptyMap()),
                network(0, 0), diagnostics = YlSafeDiagnostics(lines::add))
            try {
                val error = assertFailsWith<YlRedirectException> {
                    client.newCall(Request.Builder().url(server.address("/")).build()).execute()
                }
                assertEquals("network.redirect_limit", YlFailureMapper(YlSafeDiagnostics {}).toMessage(error).code)
                assertTrue(lines.single().contains("httpStatus=302"))
            } finally { client.close() }
        }
    }

    private fun MockWebServer.address(path: String) = url(path).newBuilder().host("127.0.0.1").build()
    private fun network(retries: Int = 0, redirects: Int = 4, headers: Int = 500, body: Int = 150) = NetworkConfiguration(headers, body, retries, 0, 1000, redirects)
    private fun client(server: MockWebServer, managed: Boolean = true, config: NetworkConfiguration = network(), retries: (YlHttpRetry) -> Unit = {}) =
        YlManagedHttpClient(YlOriginCredentialPolicy(server.address("/"), mapOf("X-Ordinary" to "ok"), mapOf("Authorization" to "secret", "X-Api-Key" to "key")), if (managed) config else null, onRetry = retries)
    @Test fun `both policies keep same origin headers and permanently strip custom credentials across redirects`() {
        for (managed in listOf(false, true)) MockWebServer().use { first -> MockWebServer().use { second ->
            first.enqueue(MockResponse().setResponseCode(302).addHeader("Location", "/same"))
            first.enqueue(MockResponse().setResponseCode(302).addHeader("Location", second.address("/cross")))
            second.enqueue(MockResponse().setResponseCode(302).addHeader("Location", first.address("/return")))
            first.enqueue(MockResponse().setBody("done"))
            client(first, managed).newCall(Request.Builder().url(first.address("/start")).build()).execute().use { assertEquals("done", it.body!!.string()) }
            for (request in listOf(first.takeRequest(), first.takeRequest())) { assertEquals("secret", request.getHeader("Authorization")); assertEquals("key", request.getHeader("X-Api-Key")); assertEquals("ok", request.getHeader("X-Ordinary")) }
            for (request in listOf(second.takeRequest(), first.takeRequest())) { assertNull(request.getHeader("Authorization")); assertNull(request.getHeader("X-Api-Key")); assertEquals("ok", request.getHeader("X-Ordinary")) }
        } }
    }
    @Test fun `injected clock schedules one retry and fresh hop deadlines while preserving counters`() {
        MockWebServer().use { server ->
            val clock = ManualNetworkClock()
            val scheduled = CopyOnWriteArrayList<Pair<Int,Long>>()
            server.enqueue(MockResponse().setResponseCode(302).setHeader("Location", "/child"))
            server.enqueue(MockResponse().setResponseCode(503))
            server.enqueue(MockResponse().setBody("done"))
            val transport = YlManagedHttpClient(YlOriginCredentialPolicy(server.address("/"), emptyMap(), emptyMap()), network(1, 1).copy(baseRetryDelayMs = 100), clock, { scheduled += it.index to it.delayMs })
            val executor = Executors.newSingleThreadExecutor()
            try {
                val result = executor.submit<String> { transport.newCall(Request.Builder().url(server.address("/")).build()).execute().use { it.body!!.string() } }
                assertTrue(clock.retryScheduled.await(2, TimeUnit.SECONDS))
                assertFalse(result.isDone)
                assertEquals(2, server.requestCount)
                clock.advance(100)
                assertEquals("done", result.get(2, TimeUnit.SECONDS))
                assertEquals(listOf(1 to 100L), scheduled)
                assertEquals(listOf(500L, 500L, 100L, 500L), clock.delays.toList())
                assertEquals(3, server.requestCount)
            } finally { transport.close(); executor.shutdownNow() }
        }
    }
    @Test fun `cancellation while body resume retry is scheduled prevents reopening`() {
        MockWebServer().use { server ->
            val clock = ManualNetworkClock()
            server.enqueue(MockResponse().setBody("abcdefgh").setHeader("ETag", "\"v1\"").throttleBody(4, 1, TimeUnit.SECONDS))
            val transport = YlManagedHttpClient(YlOriginCredentialPolicy(server.address("/"), emptyMap(), emptyMap()), network(2).copy(baseRetryDelayMs = 100), clock)
            val call = transport.newCall(Request.Builder().url(server.address("/")).build())
            val executor = Executors.newSingleThreadExecutor()
            try {
                val result = executor.submit<Boolean> { try { call.execute().use { it.body!!.string() }; false } catch (_: IOException) { true } }
                assertTrue(clock.retryScheduled.await(2, TimeUnit.SECONDS)); call.cancel(); clock.advance(100)
                assertTrue(result.get(1, TimeUnit.SECONDS)); assertEquals(1, server.requestCount)
            } finally { transport.close(); executor.shutdownNow() }
        }
    }
    @Test fun `managed requests disable transparent gzip and unsafe encoded resume`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("abcdefgh").setHeader("Content-Encoding", "gzip").setHeader("ETag", "\"v1\"").throttleBody(4, 1, TimeUnit.SECONDS))
            assertFailsWith<IOException> { client(server, config = network(2)).newCall(Request.Builder().url(server.address("/")).header("Accept-Encoding", "gzip").build()).execute().use { it.body!!.bytes() } }
            assertEquals("identity", server.takeRequest().getHeader("Accept-Encoding")); assertEquals(1, server.requestCount)
        }
    }
    @Test fun `managed rejects mismatched initial range and body retry header changes`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setResponseCode(206).setHeader("Content-Range", "bytes 5-7/8").setBody("fgh"))
            assertFailsWith<IOException> { client(server).newCall(Request.Builder().url(server.address("/")).header("Range", "bytes=4-").build()).execute().use { it.body!!.string() } }
        }
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("original").setBodyDelay(1, TimeUnit.SECONDS).setHeader("ETag", "\"v1\""))
            server.enqueue(MockResponse().setBody("changed").setHeader("ETag", "\"v2\""))
            assertFailsWith<IOException> { client(server, config = network(1)).newCall(Request.Builder().url(server.address("/")).build()).execute().use { it.body!!.string() } }
            assertEquals(2, server.requestCount)
        }
    }
    @Test fun `nonretryable 421 stays visible and no retry event is emitted`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setResponseCode(421).setHeader("X-Origin", "server").setBody("status"))
            val events = mutableListOf<Int>()
            client(server, config = network(2), retries = { events += it.index }).newCall(Request.Builder().url(server.address("/")).build()).execute().use {
                assertEquals(421, it.code); assertEquals("server", it.header("X-Origin")); assertEquals("status", it.body!!.string())
            }
            assertTrue(events.isEmpty()); assertEquals(1, server.requestCount)
        }
    }
    @Test fun `header deadline settles while DNS is still blocked and late lookup cannot consume another budget`() {
        MockWebServer().use { server ->
            val entered = CountDownLatch(1)
            val released = CountDownLatch(1)
            val url = server.address("/").newBuilder().host("lookup.invalid").build()
            val socket = OkHttpClient.Builder().proxy(java.net.Proxy.NO_PROXY).dns(object : Dns { override fun lookup(hostname: String): List<java.net.InetAddress> { entered.countDown(); released.await(); return listOf(java.net.InetAddress.getByName("127.0.0.1")) } }).build()
            val transport = YlManagedHttpClient(YlOriginCredentialPolicy(url, emptyMap(), emptyMap()), network(headers = 150), transport = socket)
            val executor = Executors.newSingleThreadExecutor()
            try {
                val result = executor.submit<Boolean> { try { transport.newCall(Request.Builder().url(url).build()).execute(); false } catch (_: java.net.SocketTimeoutException) { true } }
                assertTrue(entered.await(1, TimeUnit.SECONDS), "DNS did not start; completed result: ${if (result.isDone) result.get() else null}")
                assertTrue(result.get(1, TimeUnit.SECONDS))
                assertEquals(1L, released.count)
                assertEquals(0, server.requestCount)
            } finally { released.countDown(); transport.close(); executor.shutdownNow() }
        }
    }
    @Test fun `disconnect before response headers retries the segment within the original budget`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST))
            server.enqueue(MockResponse().setBody("segment"))
            val retries = mutableListOf<YlHttpRetry>()
            val transport = client(server, config = network(1), retries = retries::add)
            try {
                val request = Request.Builder().url(server.address("/media.m4s")).build()
                transport.newCall(request).execute().use { assertEquals("segment", it.body!!.string()) }
                assertEquals(listOf(1), retries.map { it.index })
                assertEquals(YlFailureKind.NETWORK_CONNECTION_LOST, retries.single().failure.kind)
                assertEquals(2, server.requestCount)
            } finally { transport.close() }
        }
    }
    @Test fun `an EOF under a terminal header error does not start a new request`() {
        for (error in listOf(
            java.net.ProtocolException().apply { initCause(EOFException()) },
            javax.net.ssl.SSLHandshakeException("handshake").apply { initCause(EOFException()) },
            IOException(EOFException().apply { initCause(YlRequestCancelledException()) }),
        )) {
            val request = Request.Builder().url("http://127.0.0.1/").build()
            val retries = mutableListOf<YlHttpRetry>()
            val upstream = OkHttpClient.Builder().addInterceptor { throw error }.build()
            val transport = YlManagedHttpClient(YlOriginCredentialPolicy(request.url, emptyMap(), emptyMap()),
                network(1), transport = upstream, onRetry = retries::add)
            try {
                assertFailsWith<IOException> { transport.newCall(request).execute() }
                assertTrue(retries.isEmpty())
            } finally { transport.close() }
        }
    }
    @Test fun `header disconnect while resuming a partial segment keeps its range and retry budget`() {
        for (budget in 1..2) MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("abcdefgh").setHeader("ETag", "\"v1\"")
                .setSocketPolicy(SocketPolicy.DISCONNECT_DURING_RESPONSE_BODY))
            server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST))
            server.enqueue(MockResponse().setResponseCode(206).setHeader("ETag", "\"v1\"")
                .setHeader("Content-Range", "bytes 4-7/8").setBody("efgh"))
            val retries = mutableListOf<YlHttpRetry>()
            val transport = client(server, config = network(budget), retries = retries::add)
            try {
                val request = Request.Builder().url(server.address("/media.m4s")).build()
                transport.newCall(request).execute().use { response ->
                    if (budget == 1) {
                        val error = assertFailsWith<IOException> { response.body!!.bytes() }
                        assertEquals(YlFailureKind.NETWORK_CONNECTION_LOST, YlFailureDescriptions.describe(error).kind)
                    } else {
                        assertEquals("abcdefgh", response.body!!.string())
                    }
                }
                assertEquals((1..budget).toList(), retries.map { it.index })
                assertEquals(1 + budget, server.requestCount)
                assertNull(server.takeRequest().getHeader("Range"))
                repeat(budget) {
                    val retry = server.takeRequest()
                    assertEquals("bytes=4-", retry.getHeader("Range"))
                    assertEquals("\"v1\"", retry.getHeader("If-Range"))
                }
            } finally { transport.close() }
        }
    }
    @Test fun `premature fixed length disconnect resumes with same strong representation`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("abcdefgh").setHeader("ETag", "\"v1\"").setSocketPolicy(SocketPolicy.DISCONNECT_DURING_RESPONSE_BODY))
            server.enqueue(MockResponse().setResponseCode(206).setHeader("ETag", "\"v1\"").setHeader("Content-Range", "bytes 4-7/8").setBody("efgh"))
            client(server, config = network(1)).newCall(Request.Builder().url(server.address("/")).build()).execute().use { assertEquals("abcdefgh", it.body!!.string()) }
            assertEquals(2, server.requestCount)
        }
    }
    @Test fun `actual HLS parser propagates master media key segment and return-origin provenance for both policies`() {
        org.mockito.Mockito.mockStatic(android.net.Uri::class.java).use { uris ->
            uris.`when`<android.net.Uri> { android.net.Uri.parse(org.mockito.Mockito.anyString()) }.thenAnswer { invocation ->
                val value = invocation.getArgument<String>(0)
                org.mockito.Mockito.mock(android.net.Uri::class.java).also { uri -> org.mockito.Mockito.`when`(uri.toString()).thenReturn(value) }
            }
            org.mockito.Mockito.mockStatic(android.text.TextUtils::class.java).use { text ->
                text.`when`<Boolean> { android.text.TextUtils.isEmpty(org.mockito.Mockito.any()) }.thenAnswer { it.getArgument<CharSequence?>(0).isNullOrEmpty() }
                for (managed in listOf(false, true)) MockWebServer().use { first -> MockWebServer().use { second ->
                    val root = first.address("/master.m3u8")
                    val credentials = YlOriginCredentialPolicy(root, mapOf("X-Ordinary" to "ok"), mapOf("X-Api-Key" to "secret"), requireKnownAncestry = true)
                    val transport = YlManagedHttpClient(credentials, if (managed) network() else null)
                    val parsers = YlOriginPlaylistParserFactory(credentials)
                    first.enqueue(MockResponse().setBody("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=100000\n${second.address("/media.m3u8")}\n"))
                    second.enqueue(MockResponse().setBody("#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXT-X-KEY:METHOD=AES-128,URI=\"${second.address("/key")}\"\n#EXTINF:10,\n${second.address("/segment")}\n#EXT-X-ENDLIST\n"))
                    second.enqueue(MockResponse().setResponseCode(302).setHeader("Location", first.address("/key")))
                    second.enqueue(MockResponse().setResponseCode(302).setHeader("Location", first.address("/segment")))
                    first.enqueue(MockResponse().setBody("0123456789abcdef")); first.enqueue(MockResponse().setBody("segment"))
                    val master = transport.newCall(Request.Builder().url(root).build()).execute().use { response ->
                        parsers.createPlaylistParser().parse(android.net.Uri.parse(response.request.url.toString()), response.body!!.byteStream()) as androidx.media3.exoplayer.hls.playlist.HlsMultivariantPlaylist
                    }
                    val media = transport.newCall(Request.Builder().url(master.mediaPlaylistUrls.single().toString()).build()).execute().use { response ->
                        parsers.createPlaylistParser(master, null).parse(android.net.Uri.parse(response.request.url.toString()), response.body!!.byteStream()) as androidx.media3.exoplayer.hls.playlist.HlsMediaPlaylist
                    }
                    val segment = media.segments.single()
                    for (url in listOf(segment.fullSegmentEncryptionKeyUri!!, segment.url)) transport.newCall(Request.Builder().url(url).build()).execute().use { it.body!!.string() }
                    assertEquals("secret", first.takeRequest().getHeader("X-Api-Key"))
                    for (request in listOf(second.takeRequest(), second.takeRequest(), first.takeRequest(), second.takeRequest(), first.takeRequest())) { assertNull(request.getHeader("X-Api-Key")); assertEquals("ok", request.getHeader("X-Ordinary")) }
                    // A reused parsed playlist and independent return-origin request stay stripped.
                    second.enqueue(MockResponse().setBody("cached-child"))
                    transport.newCall(Request.Builder().url(segment.url).build()).execute().close()
                    assertNull(second.takeRequest().getHeader("X-Api-Key"))
                    transport.close()
                } }
            }
        }
    }
    @Test fun `307 and 308 retain method body and redirect counter survives retries`() {
        for (status in listOf(307,308)) MockWebServer().use { server ->
            server.enqueue(MockResponse().setResponseCode(status).addHeader("Location", "/next")); server.enqueue(MockResponse().setBody("done"))
            client(server).newCall(Request.Builder().url(server.address("/start")).post("payload".toRequestBody()).build()).execute().close()
            repeat(2) { val request = server.takeRequest(); assertEquals("POST", request.method); assertEquals("payload", request.body.readUtf8()) }
        }
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setResponseCode(302).addHeader("Location", "/next")); server.enqueue(MockResponse().setResponseCode(503)); server.enqueue(MockResponse().setResponseCode(302).addHeader("Location", "/forbidden"))
            assertFailsWith<IOException> { client(server, config = network(1, 1)).newCall(Request.Builder().url(server.address("/start")).build()).execute() }
            assertEquals(3, server.requestCount)
        }
    }
    @Test fun `OkHttp status recovery cannot bypass zero managed retry budget`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setResponseCode(503).setHeader("Retry-After", "0"))
            server.enqueue(MockResponse().setBody("unbudgeted"))
            client(server).newCall(Request.Builder().url(server.address("/")).build()).execute().use { assertEquals(503, it.code) }
            assertEquals(1, server.requestCount)
        }
    }
    @Test fun `managed status retry count and events are exact`() {
        for (status in listOf(408,429,500,502,503,504)) MockWebServer().use { server ->
            repeat(3) { server.enqueue(MockResponse().setResponseCode(status)) }
            val scheduled = mutableListOf<YlHttpRetry>()
            val transport = client(server, config = network(2), retries = { scheduled += it })
            try {
                transport.newCall(Request.Builder().url(server.address("/resource")).build()).execute().close()
                assertEquals(3, server.requestCount)
                assertEquals(listOf(1, 2), scheduled.map { it.index })
                assertTrue(scheduled.all { it.failure.code == "network.http_status.$status" && it.failure.retryable })
            } finally { transport.close() }
        }
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setResponseCode(503))
            client(server).newCall(Request.Builder().url(server.address("/resource")).build()).execute().close()
            assertEquals(1, server.requestCount)
        }
    }
    @Test fun `connected server header stall expires and body timeout starts only after headers`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setHeadersDelay(2, TimeUnit.SECONDS).setBody("late")); server.enqueue(MockResponse().setHeadersDelay(200, TimeUnit.MILLISECONDS).setBody("ok"))
            val started = System.nanoTime()
            client(server, config = network(1, headers = 350, body = 50)).newCall(Request.Builder().url(server.address("/")).build()).execute().use { assertEquals("ok", it.body!!.string()) }
            val elapsed = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started)
            assertTrue(elapsed >= 500); assertTrue(elapsed < 2500); assertEquals(2, server.requestCount)
        }
    }
    @Test fun `partial body timeout without strong validator retains its cause without reopening`() {
        for (validator in listOf(null, "W/\"v1\"")) MockWebServer().use { server ->
            val body = MockResponse().setBody("abcdefgh").throttleBody(4, 1, TimeUnit.SECONDS)
            if (validator != null) body.setHeader("ETag", validator)
            server.enqueue(body)
            val retries = mutableListOf<YlHttpRetry>()
            val transport = client(server, config = network(2), retries = retries::add)
            try {
                transport.newCall(Request.Builder().url(server.address("/")).build()).execute().use { response ->
                    val source = response.body!!.source()
                    assertEquals("abcd", source.readUtf8(4))
                    val error = assertFailsWith<IOException> { source.readByte() }
                    assertEquals(YlFailureKind.NETWORK_READ_TIMEOUT, YlFailureDescriptions.describe(error).kind)
                    assertTrue(retries.isEmpty())
                    assertEquals(1, server.requestCount)
                }
            } finally { transport.close() }
        }
    }

    @Test fun `partial body resumes exactly with same budget and strong validator`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("abcdefgh").setHeader("ETag", "\"v1\"").throttleBody(4, 1, TimeUnit.SECONDS))
            server.enqueue(MockResponse().setResponseCode(206).setHeader("ETag", "\"v1\"").setHeader("Content-Range", "bytes 4-7/8").setBody("efgh"))
            client(server, config = network(1)).newCall(Request.Builder().url(server.address("/")).build()).execute().use { assertEquals("abcdefgh", it.body!!.string()) }
            server.takeRequest(); val resumed = server.takeRequest()
            assertEquals("bytes=4-", resumed.getHeader("Range")); assertEquals("\"v1\"", resumed.getHeader("If-Range")); assertEquals(2, server.requestCount)
        }
    }
    @Test fun `chunked shortened range cannot leak wrong bytes inside the original resource length`() {
        for (chunkSize in listOf(1, 9)) MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("abcdefgh").setHeader("ETag", "\"v1\"").setSocketPolicy(SocketPolicy.DISCONNECT_DURING_RESPONSE_BODY))
            server.enqueue(MockResponse().setResponseCode(206).setHeader("ETag", "\"v1\"").setHeader("Content-Range", "bytes 4-5/8").setChunkedBody("efXY", chunkSize))
            val transport = client(server, config = network(2))
            try {
                transport.newCall(Request.Builder().url(server.address("/")).build()).execute().use { response ->
                    val observed = StringBuilder()
                    assertFailsWith<IOException> {
                        val stream = response.body!!.byteStream()
                        repeat(8) { val byte = stream.read(); if (byte >= 0) observed.append(byte.toChar()) }
                    }
                    assertTrue("abcdef".startsWith(observed.toString()), "Invalid bytes escaped: $observed")
                }
                assertEquals(2, server.requestCount)
            } finally { transport.close() }
        }
    }
    @Test fun `chunked full remaining range overrun fails before completing a capped caller read`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("abcdefgh").setHeader("ETag", "\"v1\"").setSocketPolicy(SocketPolicy.DISCONNECT_DURING_RESPONSE_BODY))
            server.enqueue(MockResponse().setResponseCode(206).setHeader("ETag", "\"v1\"").setHeader("Content-Range", "bytes 4-7/8").setChunkedBody("efghEXTRA", 2))
            val transport = client(server, config = network(2))
            try {
                assertFailsWith<IOException> { transport.newCall(Request.Builder().url(server.address("/")).build()).execute().use { it.body!!.byteStream().readNBytes(8) } }
                assertEquals(2, server.requestCount)
            } finally { transport.close() }
        }
    }
    @Test fun `chunked short EOF and valid shortened spans resume inside the original retry budget`() {
        for (rangeEnd in listOf(5, 7)) MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("abcdefgh").setHeader("ETag", "\"v1\"").setSocketPolicy(SocketPolicy.DISCONNECT_DURING_RESPONSE_BODY))
            server.enqueue(MockResponse().setResponseCode(206).setHeader("ETag", "\"v1\"").setHeader("Content-Range", "bytes 4-$rangeEnd/8").setChunkedBody("ef", 1))
            server.enqueue(MockResponse().setResponseCode(206).setHeader("ETag", "\"v1\"").setHeader("Content-Range", "bytes 6-7/8").setChunkedBody("gh", 1))
            val retries = mutableListOf<YlHttpRetry>()
            val transport = client(server, config = network(2), retries = { retries += it })
            try {
                transport.newCall(Request.Builder().url(server.address("/")).build()).execute().use { assertEquals("abcdefgh", it.body!!.string()) }
                assertEquals(listOf(1, 2), retries.map { it.index })
                assertTrue(retries.all { it.failure.kind == YlFailureKind.NETWORK_CONNECTION_LOST })
                server.takeRequest(); assertEquals("bytes=4-", server.takeRequest().getHeader("Range")); assertEquals("bytes=6-", server.takeRequest().getHeader("Range"))
                assertEquals(3, server.requestCount)
            } finally { transport.close() }
        }
    }
    @Test fun `chunked premature EOF cannot reset an exhausted retry budget`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("abcdefgh").setHeader("ETag", "\"v1\"").setSocketPolicy(SocketPolicy.DISCONNECT_DURING_RESPONSE_BODY))
            server.enqueue(MockResponse().setResponseCode(206).setHeader("ETag", "\"v1\"").setHeader("Content-Range", "bytes 4-7/8").setChunkedBody("ef", 1))
            val transport = client(server, config = network(1))
            try {
                assertFailsWith<IOException> { transport.newCall(Request.Builder().url(server.address("/")).build()).execute().use { it.body!!.string() } }
                assertEquals(2, server.requestCount)
            } finally { transport.close() }
        }
    }
    @Test fun `chunked final span EOF probe preserves inactivity retry and cancellation`() {
        for (cancel in listOf(false, true)) MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("abcdefgh").setHeader("ETag", "\"v1\"").setSocketPolicy(SocketPolicy.DISCONNECT_DURING_RESPONSE_BODY))
            // Deliver the four payload bytes, then stall before the chunk terminator.
            server.enqueue(MockResponse().setResponseCode(206).setHeader("ETag", "\"v1\"").setHeader("Content-Range", "bytes 4-7/8")
                .setChunkedBody("efgh", 4).throttleBody(7, 1, TimeUnit.SECONDS))
            server.enqueue(MockResponse().setResponseCode(206).setHeader("ETag", "\"v1\"").setHeader("Content-Range", "bytes 4-7/8").setChunkedBody("efgh", 4))
            val retries = CopyOnWriteArrayList<Int>()
            val spanRead = CountDownLatch(1)
            val delegate = OkHttpClient.Builder().addNetworkInterceptor { chain ->
                val response = chain.proceed(chain.request())
                if (response.code != 206) response else {
                    val body = response.body!!
                    val watched = object : okio.ForwardingSource(body.source()) {
                        override fun read(sink: okio.Buffer, byteCount: Long): Long = super.read(sink, byteCount).also { if (it > 0) spanRead.countDown() }
                    }
                    response.newBuilder().body(object : ResponseBody() {
                        private val buffered = watched.buffer()
                        override fun contentType() = body.contentType()
                        override fun contentLength() = body.contentLength()
                        override fun source() = buffered
                    }).build()
                }
            }.build()
            val transport = YlManagedHttpClient(YlOriginCredentialPolicy(server.address("/"), emptyMap(), emptyMap()), network(2, body = if (cancel) 2000 else 150),
                onRetry = { retries += it.index }, transport = delegate)
            val call = transport.newCall(Request.Builder().url(server.address("/")).build())
            val executor = Executors.newSingleThreadExecutor()
            try {
                val result = executor.submit<String> { call.execute().use { it.body!!.string() } }
                assertTrue(spanRead.await(2, TimeUnit.SECONDS))
                if (cancel) {
                    assertFailsWith<TimeoutException> { result.get(50, TimeUnit.MILLISECONDS) }
                    call.cancel()
                    assertIs<IOException>(assertFailsWith<ExecutionException> { result.get(1, TimeUnit.SECONDS) }.cause)
                    assertEquals(listOf(1), retries.toList()); assertEquals(2, server.requestCount)
                } else {
                    assertEquals("abcdefgh", result.get(2, TimeUnit.SECONDS))
                    assertEquals(listOf(1, 2), retries.toList()); assertEquals(3, server.requestCount)
                    server.takeRequest(); server.takeRequest(); assertEquals("bytes=4-", server.takeRequest().getHeader("Range"))
                }
            } finally { transport.close(); executor.shutdownNow() }
        }
    }
    @Test fun `resumed framing mismatch fails before delivering bytes beyond the validated range`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("abcdefgh").setHeader("ETag", "\"v1\"").throttleBody(4, 1, TimeUnit.SECONDS))
            server.enqueue(MockResponse().setResponseCode(206).setHeader("ETag", "\"v1\"").setHeader("Content-Range", "bytes 4-7/8").setBody("efghEXTRA"))
            assertFailsWith<IOException> { client(server, config = network(2)).newCall(Request.Builder().url(server.address("/")).build()).execute().use { it.body!!.string() } }
            assertEquals(2, server.requestCount)
        }
    }
    @Test fun `mismatching resume and cancellation cannot produce concatenated body or extra retry`() {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("abcdefgh").setHeader("ETag", "\"v1\"").throttleBody(4, 1, TimeUnit.SECONDS))
            server.enqueue(MockResponse().setResponseCode(206).setHeader("ETag", "\"v2\"").setHeader("Content-Range", "bytes 4-7/8").setBody("XXXX"))
            assertFailsWith<IOException> { client(server, config = network(2)).newCall(Request.Builder().url(server.address("/")).build()).execute().use { it.body!!.string() } }
            assertEquals(2, server.requestCount)
        }
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setHeadersDelay(2, TimeUnit.SECONDS).setBody("late"))
            val call = client(server, config = network(3, headers = 2000)).newCall(Request.Builder().url(server.address("/")).build())
            val executor = Executors.newSingleThreadExecutor()
            try {
                val result = executor.submit<Boolean> { try { call.execute(); false } catch (_: IOException) { true } }
                assertNotNull(server.takeRequest(2, TimeUnit.SECONDS)); call.cancel()
                assertTrue(result.get(1, TimeUnit.SECONDS)); assertEquals(1, server.requestCount)
            } finally { executor.shutdownNow() }
        }
    }
    private class ManualNetworkClock : YlNetworkClock {
        private data class Timer(val at: Long, val action: () -> Unit, var cancelled: Boolean = false)
        private val timers = mutableListOf<Timer>()
        val delays = CopyOnWriteArrayList<Long>()
        val retryScheduled = CountDownLatch(1)
        private var now = 0L
        @Synchronized override fun monotonicMs() = now
        override fun wallTimeMs() = 0L
        @Synchronized override fun schedule(delayMs: Long, action: () -> Unit): Closeable {
            delays += delayMs
            val timer = Timer(now + delayMs, action).also(timers::add)
            if (delayMs == 100L) retryScheduled.countDown()
            return Closeable { synchronized(this) { timer.cancelled = true } }
        }
        fun advance(ms: Long) {
            val due = synchronized(this) { now += ms; timers.filter { !it.cancelled && it.at <= now }.also { timers.removeAll(it.toSet()) } }
            due.forEach { it.action() }
        }
    }
}
