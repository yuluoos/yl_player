package dev.ylplayer.yl_player_android

import kotlin.math.abs
import kotlin.math.roundToLong

/** Estimate one upcoming video refresh from the recent Media3 release grid.
 * This clock only schedules a position read. It cannot advance media time.
 */
internal class YlSubtitleFrameClock {
    companion object {
        private const val FAST_LEAD_NS = 44_000_000L

        // Only the early-release path needs this ceiling. The ordinary tick
        // remains posted and wins if the renderer timestamp is too far away.
        fun wakeDelayMs(releaseNs: Long, nowNs: Long): Long =
            ((releaseNs - nowNs - FAST_LEAD_NS + 999_999L) / 1_000_000L).coerceIn(0L, 34L)
    }

    private var lastPtsUs = -1L
    private var lastReleaseNs = 0L
    private val offsets = LongArray(5)
    private var size = 0
    private var cursor = 0
    private var fastRefreshFrames = 0
    private var pending: YlSubtitleTiming? = null
    private var pendingUs = 0L

    // Five frames at 25 fps span an integral number of both 60 Hz and
    // 120 Hz refresh periods. A run of ~41.7 ms steps indicates 120 Hz.
    // Media3 renderer thread. Keep no Format, buffers or subtitle contents.
    @Synchronized
    fun frame(ptsUs: Long, releaseNs: Long): YlSubtitleTiming? {
        val waiting = pending
        pending = null
        if (ptsUs !in 0L..1_209_600_000_000L || releaseNs <= 0L || releaseNs == Long.MAX_VALUE) {
            size = 0
            fastRefreshFrames = 0
            lastPtsUs = -1L
            return null
        }
        val step = releaseNs - lastReleaseNs
        if (size == 0 || ptsUs - lastPtsUs !in 39_000L..41_000L ||
            step !in 30_000_000L..53_000_000L) {
            size = 0
            cursor = 0
            fastRefreshFrames = 0
        } else if (step in 40_000_000L..43_000_000L) {
            fastRefreshFrames = offsets.size
        } else if (fastRefreshFrames > 0) {
            fastRefreshFrames--
        }
        lastPtsUs = ptsUs
        lastReleaseNs = releaseNs
        offsets[cursor] = releaseNs - ptsUs * 1000L
        cursor = (cursor + 1) % offsets.size
        if (size < offsets.size) size++
        return waiting?.takeIf { size >= 3 && abs(ptsUs - pendingUs) <= 1000L }
    }

    // Worker thread. Only predict the next frame, or use its known release.
    @Synchronized
    fun delayMs(targetMs: Long, nowNs: Long, hint: YlSubtitleTiming, displayHz: Float? = null): Long? {
        pending = null
        // A display mode change may break the release cadence. Two fresh
        // intervals can arm the renderer callback, but cannot predict phase.
        if (size < 3) return null
        val ahead = targetMs * 1000L - lastPtsUs
        if (abs(ahead) > 1000L && ahead !in 39_000L..41_000L) return null
        val period = if (fastRefreshFrames > 0) 8_333_333L else 16_666_667L
        val estimate = if (size == offsets.size) offsets.sum() / size + targetMs * 1_000_000L else null
        val predicted = estimate?.let {
            lastReleaseNs + ((it - lastReleaseNs).toDouble() / period).roundToLong() * period
        }
        // A 25 fps picture spans two or three refreshes at 60 Hz, four
        // or five at 120 Hz. Near a midpoint or during fast refresh, arm
        // the later deadline and let an earlier renderer release wake us.
        val uncertain = ahead > 1000L &&
            (fastRefreshFrames > 0 || estimate == null || predicted == null || abs(estimate - predicted) > period / 3)
        val release = when {
            ahead <= 1000L -> lastReleaseNs
            uncertain -> lastReleaseNs + (if (fastRefreshFrames > 0) 5 else 3) * period
            else -> predicted ?: return null
        }
        // Native notification, Flutter build and window composition on raven.
        // On a 120 -> 60 Hz switch the window already has fewer composition
        // slots while Media3 can still be releasing on the previous grid.
        val lead = when {
            fastRefreshFrames == 0 -> 48_000_000L
            displayHz != null && displayHz in 58f..62f -> FAST_LEAD_NS + period
            else -> FAST_LEAD_NS
        }
        val wait = release - lead - nowNs
        if (wait !in -25_000_000L..34_000_000L) return null
        val delay = ((wait + 500_000L) / 1_000_000L).coerceAtLeast(0L)
        if (uncertain && delay > 0) {
            pending = hint
            pendingUs = targetMs * 1000L
        }
        return delay
    }
}
