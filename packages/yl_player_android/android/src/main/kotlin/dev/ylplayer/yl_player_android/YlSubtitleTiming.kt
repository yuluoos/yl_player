package dev.ylplayer.yl_player_android

/** A deadline only changes when Media3 is sampled. Never advance subtitle
 * time independently of playback, even if the worker wakes up late. */
internal class YlSubtitleTiming(private val boundaryMs: Long?, continuous: Boolean) {
    // Worker-owned. A fresh hint arms one retry even if the public timeline
    // is clamped at stream end while the native media clock keeps advancing.
    private var resampled = false

    // Neither idle nor continuous sampling needs another Media3 clock read.
    val fixedDelayMs: Long? = when {
        continuous -> 50L
        boundaryMs == null -> 250L
        else -> null
    }

    fun delayMs(positionMs: Long, speed: Float, playing: Boolean, publishedPositionMs: Long? = null): Long {
        fixedDelayMs?.let { return it }
        val target = checkNotNull(boundaryMs)
        if (!playing) return 250L
        if (!speed.isFinite() || speed <= 0f) return 50L
        if (target <= positionMs) {
            // Media3 can cross the boundary while collecting tick metrics.
            if (!resampled && publishedPositionMs != null && publishedPositionMs < target) {
                resampled = true
                return 1L
            }
            return 50L
        }
        val remaining = (target - positionMs.coerceAtLeast(0L)) / speed.toDouble()
        return kotlin.math.ceil(remaining).toLong().coerceIn(4L, 250L)
    }
}
