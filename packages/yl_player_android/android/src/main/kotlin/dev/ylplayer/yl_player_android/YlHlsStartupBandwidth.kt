package dev.ylplayer.yl_player_android

import android.os.SystemClock
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.upstream.BandwidthMeter
import androidx.media3.exoplayer.upstream.SlidingPercentile

// Small low-rendition chunks can fill the entire queue before DefaultBandwidthMeter
// replaces its initial estimate. Only bridge that first sampling window.
@OptIn(UnstableApi::class)
internal class YlHlsStartupBandwidth(
    private val meter: BandwidthMeter,
    private val clock: () -> Long = SystemClock::elapsedRealtime,
) : BandwidthMeter.EventListener {
    private val recent = SlidingPercentile(3)
    private var initial = 0L
    private var activeMs = 0L
    private var transferred = 0L
    private var samples = 0
    private var sampledBytes = 0L
    private var finished = false

    // Events are serialized on the application looper, reads include the playback thread.
    private data class Estimate(val base: Long, val bps: Long, val atMs: Long)
    @Volatile private var early: Estimate? = null

    override fun onBandwidthSample(elapsedMs: Int, bytesTransferred: Long, bitrateEstimate: Long) {
        if (finished) return
        // NetworkTypeObserver can replace UNKNOWN asynchronously before
        // the first transfer. The constructor value is not a measured change.
        if (transferred == 0L) initial = bitrateEstimate
        activeMs += elapsedMs
        transferred += bytesTransferred
        if (bitrateEstimate != initial || activeMs >= 2_000 || transferred >= 512 * 1024 ||
            (elapsedMs == 0 && bytesTransferred == 0L && transferred > 0)) {
            finished = true
            meter.removeEventListener(this)
            early = null
            return
        }
        // Ignore tiny playlist, init and partial parallel transfer samples.
        if (elapsedMs <= 0 || bytesTransferred < 16 * 1024) {
            if (elapsedMs >= 250) early = null
            return
        }
        val rate = bytesTransferred * 8_000 / elapsedMs
        recent.addSample(1, rate.toFloat())
        samples++
        sampledBytes += bytesTransferred
        if (samples < 3 || sampledBytes < 64 * 1024) return
        val median = recent.getPercentile(0.5f).toLong()
        early = if (rate > initial && median > initial) Estimate(initial, median, clock()) else null
    }

    fun estimate(current: Long): Long {
        val candidate = early ?: return current
        return if (current == candidate.base && clock() - candidate.atMs < 2_000) candidate.bps else current
    }
}
