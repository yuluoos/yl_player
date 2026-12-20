package dev.ylplayer.yl_player_android

import java.io.EOFException
import java.io.IOException
import java.net.ConnectException
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.text.SimpleDateFormat
import java.text.ParsePosition
import java.util.Locale
import java.util.TimeZone
import javax.net.ssl.SSLException

/** Safe to queue across engine threads and retain until a candidate commits. */
internal data class YlHttpRetry(val index: Int, val delayMs: Long, val failure: YlFailureDescription)

/** Pure budget arithmetic. Callers increment the index only when a retry is scheduled. */
internal class YlManagedRetryPolicy(
    private val network: NetworkConfiguration,
    private val wallTimeMs: () -> Long,
) {
    fun plan(method: String, retryIndex: Int, status: Int? = null, retryAfter: String? = null, error: IOException? = null): YlHttpRetry? {
        if (method !in listOf("GET", "HEAD") || retryIndex !in 1..network.maxRetries) return null
        val failure = if (error != null) {
            if (error !is SocketTimeoutException && error !is ConnectException && error !is SocketException && error !is UnknownHostException && error !is EOFException) return null
            val causes = error.boundedCauses().toList()
            // A cycle or a truncated chain could hide a terminal cause.
            if (causes.last().cause != null || causes.any { it is SSLException }) return null
            YlFailureDescriptions.describe(causes)
        } else {
            if (status == null || !YlFailureDescriptions.isRetryableStatus(status)) return null
            YlFailureDescriptions.http(status)
        }
        if (!failure.retryable) return null
        val delay = parseRetryAfter(retryAfter) ?: backoff(retryIndex)
        if (delay > network.maxRetryDelayMs) return null
        return YlHttpRetry(retryIndex, delay, failure)
    }

    private fun backoff(retryIndex: Int): Long {
        var delay = network.baseRetryDelayMs
        repeat(minOf(retryIndex - 1, 63)) { delay = if (delay > Long.MAX_VALUE / 2) Long.MAX_VALUE else delay * 2 }
        return minOf(network.maxRetryDelayMs, delay)
    }
    private fun parseRetryAfter(raw: String?): Long? {
        val value = raw?.trim() ?: return null
        if (value.isNotEmpty() && value.all(Char::isDigit)) {
            val seconds = value.toLongOrNull() ?: return Long.MAX_VALUE
            return if (seconds > Long.MAX_VALUE / 1000) Long.MAX_VALUE else seconds * 1000
        }
        val format = SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss 'GMT'", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("GMT"); isLenient = false
        }
        val position = ParsePosition(0)
        val date = format.parse(value, position) ?: return null
        if (position.index != value.length) return null
        return (date.time - wallTimeMs()).coerceAtLeast(0)
    }
}
