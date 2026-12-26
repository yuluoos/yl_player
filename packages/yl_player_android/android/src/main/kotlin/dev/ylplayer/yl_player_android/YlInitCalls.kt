package dev.ylplayer.yl_player_android

import java.io.IOException
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ExecutionException
import java.util.concurrent.atomic.AtomicBoolean
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl
import okhttp3.Request
import okhttp3.Response

// One source, one adjacent Period, two unconsumed GETs. No response is
// copied or replayed. Media3 takes over the original call, including its
// managed retry budget, entity validation, cancellation and byte counter.
internal class YlInitCalls(
    private val delegate: Call.Factory,
    private val origin: YlHttpOrigin,
    private val clock: YlNetworkClock = YlSystemNetworkClock,
) : Call.Factory {
    private val waiting = mutableMapOf<HttpUrl, Pending>()

    @Synchronized
    fun prepare(urls: List<HttpUrl>) {
        if (urls.size != 2 || urls[0] == urls[1] || waiting.isNotEmpty() ||
            urls.any { YlHttpOrigin.from(it) != origin || it.query != null || it.fragment != null ||
                it.username.isNotEmpty() || it.password.isNotEmpty() }) return
        for (url in urls) {
            val request = Request.Builder().url(url).header("Accept-Encoding", "identity").build()
            val call = Pending(delegate.newCall(request))
            waiting[url] = call
            call.start()
            // The final video can disconnect just after both maps finish.
            // Cover the retry window and the resumed remainder, without
            // renewing the deadline on a repeated prepare.
            clock.schedule(2L * YlAdaptiveVodReserve.MANAGED_RETRY.ms) {
                val expired = synchronized(this) { waiting.remove(url, call) }
                if (expired) call.cancel()
            }
        }
    }

    override fun newCall(request: Request): Call {
        val call = synchronized(this) {
            val ready = waiting[request.url]
            if (ready != null && request.method == "GET" && request.headers == ready.request().headers) {
                waiting.remove(request.url)
            } else null
        }
        if (call == null) return delegate.newCall(request)
        if (!call.isCanceled()) return call
        call.cancel()
        return delegate.newCall(request)
    }

    fun discard() {
        val old = synchronized(this) { waiting.values.toList().also { waiting.clear() } }
        old.forEach { it.cancel() }
    }

    private class Pending(private val call: Call) : Call by call, Callback {
        private val response = CompletableFuture<Response>()
        private val claimed = AtomicBoolean()

        fun start() = call.enqueue(this)
        override fun onResponse(call: Call, response: Response) {
            if (!this.response.complete(response)) response.close()
        }
        override fun onFailure(call: Call, e: IOException) {
            response.completeExceptionally(e)
        }
        override fun isExecuted() = claimed.get()
        override fun cancel() {
            call.cancel()
            response.thenAccept { it.close() }
            response.completeExceptionally(YlRequestCancelledException())
        }
        override fun execute(): Response {
            check(claimed.compareAndSet(false, true))
            return try {
                response.get()
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                cancel()
                throw YlRequestCancelledException()
            } catch (e: ExecutionException) {
                throw e.cause as? IOException ?: IOException(e)
            }
        }
        override fun enqueue(responseCallback: Callback) {
            check(claimed.compareAndSet(false, true))
            response.whenComplete { result, error ->
                if (error == null) responseCallback.onResponse(this, result)
                else responseCallback.onFailure(this, error as? IOException ?: IOException(error))
            }
        }
    }
}
