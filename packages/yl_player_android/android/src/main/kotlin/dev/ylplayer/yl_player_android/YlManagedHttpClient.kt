package dev.ylplayer.yl_player_android

import java.io.Closeable
import java.io.EOFException
import java.io.IOException
import java.net.ProtocolException
import java.util.Collections
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import okhttp3.*
import okio.Buffer
import okio.BufferedSource
import okio.Source
import okio.Timeout
import okio.buffer

internal interface YlNetworkClock {
    fun monotonicMs(): Long
    fun wallTimeMs(): Long
    fun schedule(delayMs: Long, action: () -> Unit): Closeable
}

internal object YlSystemNetworkClock : YlNetworkClock {
    private val timers = Executors.newSingleThreadScheduledExecutor { task -> Thread(task, "yl-http-deadline").apply { isDaemon = true } }
    override fun monotonicMs() = System.nanoTime() / 1_000_000
    override fun wallTimeMs() = System.currentTimeMillis()
    override fun schedule(delayMs: Long, action: () -> Unit): Closeable {
        val future = timers.schedule(action, delayMs, TimeUnit.MILLISECONDS)
        return Closeable { future.cancel(false) }
    }
}

/** Call.Factory consumed directly by Media3's OkHttpDataSource. Each Call is one resource
 * budget, including response-body resumes. No socket/callback waits occur on the engine Looper.
 * Platform-default keeps OkHttp transport defaults and Media3 loader scheduling; provenance
 * enforcement applies to both policies. Managed owns all retries, redirects and hop deadlines. */
internal class YlManagedHttpClient(
    private val credentials: YlOriginCredentialPolicy,
    private val network: NetworkConfiguration?,
    private val clock: YlNetworkClock = YlSystemNetworkClock,
    private val onRetry: (YlHttpRetry) -> Unit = {},
    transport: OkHttpClient = OkHttpClient(),
    private val dashCandidates: ((HttpUrl) -> List<HttpUrl>)? = null,
    private val networkBytes: YlNetworkByteCounter? = null,
    private val diagnostics: YlSafeDiagnostics = YlSafeDiagnostics(),
) : Call.Factory {
    private val nonPersistentOrigins = Collections.synchronizedSet(mutableSetOf<YlHttpOrigin>())
    private val client = transport.newBuilder().followRedirects(false).followSslRedirects(false).apply {
        if (networkBytes != null) addNetworkInterceptor { chain ->
            val response = chain.proceed(chain.request())
            val body = response.body
            if (body == null) response else {
                // Network interceptor precedes transparent decompression and body retries.
                val counted = object : okio.ForwardingSource(body.source()) {
                    override fun read(sink: Buffer, byteCount: Long): Long =
                        super.read(sink, byteCount).also { networkBytes.received(it) }
                }.buffer()
                response.newBuilder().body(object : ResponseBody() {
                    override fun contentType() = body.contentType()
                    override fun contentLength() = body.contentLength()
                    override fun source(): BufferedSource = counted
                }).build()
            }
        }
        if (network != null) {
            retryOnConnectionFailure(false)
            // A single cancellable deadline covers DNS/connect/TLS/server header wait. Neither
            // the socket connect nor read timer can expire sooner during header acquisition.
            connectTimeout(0, TimeUnit.MILLISECONDS).readTimeout(0, TimeUnit.MILLISECONDS).callTimeout(0, TimeUnit.MILLISECONDS)
            addNetworkInterceptor { chain ->
                val response = chain.proceed(chain.request())
                if (response.protocol == Protocol.HTTP_1_0 && response.headers("Connection")
                        .none { line -> line.split(',').any { it.trim().equals("keep-alive", ignoreCase = true) } }) {
                    nonPersistentOrigins.add(YlHttpOrigin.from(chain.request().url))
                }
                response.body?.source()?.timeout()?.timeout(network.readTimeoutMs.toLong(), TimeUnit.MILLISECONDS)
                // OkHttp's 503/421 follow-ups are independent of retryOnConnectionFailure.
                // Hide only these transport-internal follow-up codes until the real hop returns.
                if (response.code in listOf(408, 503, 421)) {
                    chain.request().tag(HopStatus::class.java)?.code = response.code
                    response.newBuilder().code(599).build()
                } else response
            }
        }
    }.build()
    // OkHttp can pool a length-delimited HTTP/1.0 response before the peer's FIN.
    // A request header alone cannot keep the next hop off that first stale socket.
    // Isolate only the affected origins, sharing the dispatcher and managed policy.
    private val shortConnections by lazy {
        client.newBuilder().connectionPool(ConnectionPool(0, 1, TimeUnit.SECONDS)).build()
    }
    private val retries = network?.let { YlManagedRetryPolicy(it, clock::wallTimeMs) }
    private val redirects = YlManagedRedirectInterceptor(network?.maxRedirects ?: 20, credentials)
    private class HopStatus { var code: Int? = null }
    private class InvalidBodySpan : ProtocolException("Body exceeds validated byte span")
    private val calls = Collections.synchronizedSet(mutableSetOf<ResourceCall>())
    private var closed = false
    override fun newCall(request: Request): Call = ResourceCall(request).also { call ->
        val registered = synchronized(calls) { !closed && calls.add(call) }
        if (!registered) call.cancel()
    }
    fun cancelAll() = cancelCalls(closing = false)
    // A native input cannot be reused after cancellation. Fence registrations
    // racing with cancel, leaving pool shutdown to close() on the demux worker.
    fun cancelPermanently() = cancelCalls(closing = true)
    fun close() {
        cancelPermanently()
        client.connectionPool.evictAll()
        client.dispatcher.executorService.shutdown()
    }
    private fun cancelCalls(closing: Boolean) {
        val pending = synchronized(calls) {
            if (closing) closed = true
            calls.toList()
        }
        // cancel() takes the call's own lock and unregisters it. Keep calls
        // registered after the snapshot available for the next cancellation.
        pending.forEach { it.cancel() }
    }

    private inner class ResourceCall(private val original: Request) : Call {
        private val executed = AtomicBoolean()
        private val lock = Any()
        @Volatile private var cancelled = false
        private var current: Call? = null
        private var pending: CompletableFuture<*>? = null
        private var retryCount = 0
        private var redirectCount = 0
        // Only an admitted clear managed DASH graph supplies alternatives. A byte
        // resume with an entity validator is pinned to the caller's original URL.
        private val candidates = if (network != null && original.method in listOf("GET", "HEAD") && original.header("If-Range") == null)
            dashCandidates?.invoke(original.url)?.distinct()?.takeIf { it.isNotEmpty() } ?: listOf(original.url)
            else listOf(original.url)
        private var candidateIndex = 0
        private var stripped = credentials.isStripped(candidates.first())
        private var lastRequest = original
        override fun request() = original
        override fun isExecuted() = executed.get()
        override fun isCanceled() = cancelled
        override fun timeout() = Timeout.NONE // Explicitly no overall timeout contract.
        public override fun clone(): Call = newCall(original)
        override fun cancel() {
            synchronized(lock) {
                cancelled = true
                current?.cancel()
                calls.remove(this)
                pending?.completeExceptionally(YlRequestCancelledException())
            }
        }
        override fun execute(): Response {
            check(executed.compareAndSet(false, true))
            return executeResource()
        }
        override fun enqueue(responseCallback: Callback) {
            check(executed.compareAndSet(false, true))
            workers.execute {
                val result = try { executeResource() } catch (error: IOException) {
                    responseCallback.onFailure(this, error); return@execute
                }
                responseCallback.onResponse(this, result)
            }
        }
        private fun checkCancelled() {
            if (cancelled || Thread.currentThread().isInterrupted) { cancel(); throw YlRequestCancelledException() }
        }
        private fun executeResource(): Response {
            val request = if (network == null) original else original.newBuilder().url(candidates.first()).header("Accept-Encoding", "identity").build()
            val response = acquire(request, allowCandidateSwitch = true)
            val body = response.body ?: return response
            return try { resumable(response, body) }
            catch (error: IOException) { response.close(); calls.remove(this); throw error }
        }
        private fun advanceCandidate(initial: Request, current: Request, allowed: Boolean): Request {
            if (!allowed || candidates.size <= 1) return current
            candidateIndex = (candidateIndex + 1) % candidates.size
            val next = candidates[candidateIndex]
            credentials.inherit(lastRequest.url, next)
            stripped = stripped || credentials.isStripped(next)
            return initial.newBuilder().url(next).build()
        }
        private fun acquire(initial: Request, allowCandidateSwitch: Boolean = false, pinned: Boolean = false): Response {
            var request = initial
            while (true) {
                checkCancelled()
                request = credentials.apply(request, stripped)
                stripped = stripped || credentials.isStripped(request.url)
                lastRequest = request
                val response = try { hop(request) } catch (error: IOException) {
                    if (!cancelled) diagnostics.record(error)
                    // OkHttp wraps EOF while reading the HTTP/1 status line or
                    // headers. Only unwrap that plain transport failure here,
                    // never a protocol/TLS exception or a partial response body.
                    val cause = error.cause
                    val transportError = if (error.javaClass == IOException::class.java &&
                        cause is EOFException && cause.cause == null) cause else error
                    scheduleRetry(request.method, transportError) ?: throw error
                    request = advanceCandidate(initial, request, allowCandidateSwitch)
                    continue
                }
                if (response.code >= 400) diagnostics.record(YlHttpStatusException(response.code))
                val follow = try { redirects.follow(response, redirectCount) } catch (error: IOException) {
                    diagnostics.record(error, response.code); response.close(); throw error
                }
                if (follow != null) {
                    if (pinned) {
                        response.close()
                        throw ProtocolException("Range continuation redirected")
                    }
                    redirectCount++
                    stripped = stripped || credentials.isStripped(follow.url)
                    response.close(); request = follow; continue
                }
                val retry = retries?.plan(request.method, retryCount + 1, response.code, response.header("Retry-After"))
                if (retry != null) {
                    response.close(); waitForRetry(retry)
                    request = advanceCandidate(initial, request, allowCandidateSwitch)
                    continue
                }
                return response
            }
        }
        private fun hop(request: Request): Response {
            val status = HopStatus()
            val fresh = network != null && YlHttpOrigin.from(request.url) in nonPersistentOrigins
            val tagged = request.newBuilder().tag(HopStatus::class.java, status)
            if (fresh) tagged.header("Connection", "close")
            val call = (if (fresh) shortConnections else client).newCall(tagged.build())
            val result = CompletableFuture<Response>()
            synchronized(lock) { checkCancelled(); current = call; pending = result }
            val began = clock.monotonicMs()
            val deadline = network?.let {
                clock.schedule((it.connectTimeoutMs.toLong() - (clock.monotonicMs() - began)).coerceAtLeast(0)) {
                    // Completion wins exactly once. Late headers are closed by the callback.
                    if (result.completeExceptionally(YlHeaderTimeoutException())) call.cancel()
                }
            }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) { result.completeExceptionally(e) }
                override fun onResponse(call: Call, response: Response) {
                    val delivered = status.code?.let { response.newBuilder().code(it).build() } ?: response
                    if (!result.complete(delivered)) delivered.close()
                }
            })
            return try { await(result) } finally {
                deadline?.close()
                synchronized(lock) { if (pending === result) pending = null }
            }
        }
        private fun <T> await(result: CompletableFuture<T>): T = try { result.get() } catch (_: InterruptedException) {
            Thread.currentThread().interrupt(); cancel(); throw YlRequestCancelledException()
        } catch (error: ExecutionException) { throw (error.cause as? IOException ?: IOException("Transport failure")) }
        private fun scheduleRetry(method: String, error: IOException): Unit? {
            checkCancelled()
            val retry = retries?.plan(method, retryCount + 1, error = error) ?: return null
            waitForRetry(retry)
            return Unit
        }
        private fun waitForRetry(retry: YlHttpRetry) {
            val result = CompletableFuture<Unit>()
            val scheduled: Closeable
            synchronized(lock) {
                checkCancelled()
                pending = result
                val began = clock.monotonicMs()
                scheduled = clock.schedule((retry.delayMs - (clock.monotonicMs() - began)).coerceAtLeast(0)) { result.complete(Unit) }
                retryCount = retry.index
                onRetry(retry)
            }
            try { await(result); checkCancelled() } finally {
                scheduled.close()
                synchronized(lock) { if (pending === result) pending = null }
            }
        }
        private fun resumable(initial: Response, body: ResponseBody): Response {
            val initialRange = contentRange(initial)
            val start = if (initial.code == 206) initialRange?.first ?: throw ProtocolException("Invalid byte range") else 0L
            val requestedStart = initial.request.header("Range")?.let { Regex("bytes=(\\d+)-.*").matchEntire(it)?.groupValues?.get(1)?.toLongOrNull() } ?: 0L
            if (initial.code == 206 && (start != requestedStart || (body.contentLength() >= 0 && body.contentLength() != initialRange!!.second - start + 1))) throw ProtocolException("Invalid byte range")
            val total = initialRange?.third ?: body.contentLength().takeIf { it >= 0 }
            val etag = initial.header("ETag")?.takeIf { it.startsWith('"') && it.endsWith('"') && !it.startsWith("W/") }
            var response = initial
            var input = body.source()
            var delivered = 0L
            val length = body.contentLength()
            val firstSpan = initialRange?.let { it.second - it.first + 1 } ?: length
            // Some servers cap a valid open-ended request. Consumers must see
            // the logical length, while each response still has its own EOF.
            val extend = initialRange != null && initial.code == 206 && initial.request.method == "GET" &&
                initial.request.header("Range") == "bytes=$start-" && initialRange.second < initialRange.third - 1
            val expectedLength = if (extend) initialRange!!.third - start else firstSpan
            var spanRemaining = firstSpan
            val source = object : Source {
                override fun timeout() = input.timeout()
                override fun close() { cancel(); response.close(); calls.remove(this@ResourceCall) }
                private fun continueRange() {
                    if (etag == null || !matchesEntity(initial, etag)) throw ProtocolException("Unsafe range continuation")
                    val offset = start + delivered
                    val request = initial.request.newBuilder().header("Range", "bytes=$offset-")
                        .header("If-Range", etag).header("Accept-Encoding", "identity").build()
                    response.close()
                    // A complete span is progress, not a retry. Reuse this call's
                    // credentials, cancellation and cumulative retry budget.
                    response = acquire(request, pinned = true)
                    if (!response.isSuccessful) {
                        val failure = YlHttpStatusException(response.code)
                        response.close(); throw failure
                    }
                    val range = contentRange(response)
                    val nextBody = response.body
                    if (response.code != 206 || response.request.url != initial.request.url ||
                        !matchesEntity(response, etag) || range?.first != offset || range.third != total ||
                        nextBody == null || (nextBody.contentLength() >= 0 && nextBody.contentLength() != range.second - offset + 1)) {
                        response.close(); throw ProtocolException("Invalid range continuation")
                    }
                    input = nextBody.source()
                    spanRemaining = range.second - offset + 1
                }

                private var failure: IOException? = null
                override fun read(sink: Buffer, byteCount: Long): Long {
                    require(byteCount >= 0)
                    if (byteCount == 0L) return 0
                    failure?.let { throw it }
                    return try { readSpan(sink, byteCount) } catch (error: IOException) {
                        // A second read after a failed continuation must not start
                        // a fresh request or expose bytes from a rejected span.
                        if (extend) failure = error
                        throw error
                    }
                }
                private fun readSpan(sink: Buffer, byteCount: Long): Long {
                    while (true) {
                        checkCancelled()
                        if (extend && spanRemaining == 0L && delivered < expectedLength) continueRange()
                        try {
                            if (spanRemaining == 0L) {
                                if (expectedLength >= 0 && delivered < expectedLength) throw EOFException("Incomplete body")
                                return -1
                            }
                            // Keep only one bounded chunk private. A caller may stop exactly at
                            // the original length, so validate a range's EOF before releasing its
                            // final chunk; an overall byte cap cannot validate resumed framing.
                            val chunk = Buffer()
                            val count = input.read(chunk, minOf(byteCount, 8192L, spanRemaining.takeIf { it >= 0 } ?: Long.MAX_VALUE))
                            if (count == -1L && spanRemaining > 0) throw EOFException("Incomplete body")
                            if (count > 0) {
                                if (spanRemaining >= 0) {
                                    spanRemaining -= count
                                    if (spanRemaining == 0L && !input.exhausted()) throw InvalidBodySpan()
                                }
                                sink.write(chunk, count)
                                delivered += count
                            }
                            return count
                        } catch (error: IOException) {
                            checkCancelled()
                            diagnostics.record(error, response.code)
                            // A strong entity validator and exact range response are required once
                            // bytes have escaped this body. Never buffer the whole representation.
                            if (delivered > 0 && (etag == null || total == null || (extend && !matchesEntity(initial, etag)) ||
                                    initial.header("Content-Encoding") !in listOf(null, "identity"))) {
                                // Stop before scheduling another request, but preserve the transport
                                // cause so a partial read timeout remains visible to the caller.
                                throw ProtocolException("Unsafe byte resume").apply { initCause(error) }
                            }
                            if (network == null || !initial.isSuccessful) throw error
                            // OkHttp reports premature fixed-length EOF as ProtocolException.
                            // Only this body/framing context is transient; source/range validation
                            // and malformed chunk framing remain terminal ProtocolExceptions.
                            val transportError = if (error is ProtocolException && error !is InvalidBodySpan && expectedLength >= 0 && delivered < expectedLength && response.header("Transfer-Encoding") == null)
                                EOFException("Incomplete body").apply { initCause(error) } else error
                            scheduleRetry(lastRequest.method, transportError) ?: throw error
                            response.close()
                            val offset = start + delivered
                            val retryEnd = if (extend) contentRange(response)?.second else initialRange?.second
                            val request = if (delivered == 0L) lastRequest else lastRequest.newBuilder()
                                .header("Range", "bytes=$offset-${retryEnd ?: ""}")
                                .header("If-Range", etag!!).header("Accept-Encoding", "identity").build()
                            response = acquire(request, pinned = extend)
                            if (!response.isSuccessful) {
                                val failure = YlHttpStatusException(response.code)
                                response.close(); throw failure
                            }
                            if (delivered > 0) {
                                val range = contentRange(response)
                                if (response.code != 206 || response.header("ETag") != etag || range?.first != offset || range.third != total ||
                                    (retryEnd != null && range.second != retryEnd) ||
                                    (extend && (response.request.url != initial.request.url || !matchesEntity(response, etag!!))) ||
                                    (response.body?.contentLength()?.let { it >= 0 && it != range.second - offset + 1 } == true) || response.header("Content-Encoding") !in listOf(null, "identity")) {
                                    response.close(); throw ProtocolException("Unsafe byte resume")
                                }
                            } else if (response.code != initial.code || response.header("ETag") != initial.header("ETag") ||
                                (extend && (etag == null || !matchesEntity(response, etag))) ||
                                response.header("Content-Encoding") != initial.header("Content-Encoding") ||
                                response.header("Content-Type") != initial.header("Content-Type") ||
                                response.header("Content-Range") != initial.header("Content-Range") || response.body?.contentLength() != length) {
                                response.close(); throw ProtocolException("Body retry representation changed")
                            }
                            input = response.body?.source() ?: throw ProtocolException("Missing response body")
                            spanRemaining = contentRange(response)?.let { it.second - it.first + 1 } ?: response.body!!.contentLength()
                        }
                    }
                }
            }.buffer()
            val result = initial.newBuilder()
            if (extend) {
                result.removeHeader("Transfer-Encoding")
                    .header("Content-Length", expectedLength.toString())
                    .header("Content-Range", "bytes $start-${initialRange!!.third - 1}/${initialRange.third}")
            }
            return result.body(object : ResponseBody() {
                override fun contentType() = body.contentType()
                override fun contentLength() = if (extend) expectedLength else length
                override fun source(): BufferedSource = source
            }).build()
        }
    }
    private fun matchesEntity(response: Response, tag: String): Boolean =
        response.headers("Content-Range").size == 1 && response.headers("ETag").singleOrNull() == tag &&
            tag.length >= 2 && tag.first() == '"' && tag.last() == '"' &&
            tag.substring(1, tag.lastIndex).all { it in '!'..'~' && it != '"' } &&
            response.headers("Content-Encoding").all { it.equals("identity", ignoreCase = true) }

    private fun contentRange(response: Response): Triple<Long, Long, Long>? {
        val parts = Regex("bytes (\\d+)-(\\d+)/(\\d+)").matchEntire(response.header("Content-Range") ?: return null)?.groupValues ?: return null
        val start = parts[1].toLongOrNull() ?: return null
        val end = parts[2].toLongOrNull() ?: return null
        val total = parts[3].toLongOrNull() ?: return null
        if (start > end || end >= total) return null
        return Triple(start, end, total)
    }
    companion object {
        private val workers = Executors.newCachedThreadPool { task -> Thread(task, "yl-http-resource").apply { isDaemon = true } }
    }
}
