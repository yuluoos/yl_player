package dev.ylplayer.yl_player_android

/** A deadline only changes when Media3 is sampled. Never advance subtitle
 * time independently of playback, even if the worker wakes up late. */
internal class YlSubtitleTiming(private val boundaryMs: Long?, private val continuous: Boolean) {
    fun delayMs(positionMs: Long, speed: Float, playing: Boolean): Long {
        if (continuous) return 50L
        val target = boundaryMs ?: return 250L
        if (!playing) return 250L
        // After a crossing, allow Dart to publish the next boundary. Keep
        // the regular subtitle cadence if a hint never arrives.
        if (target <= positionMs || !speed.isFinite() || speed <= 0f) return 50L
        val remaining = (target - positionMs.coerceAtLeast(0L)) / speed.toDouble()
        return kotlin.math.ceil(remaining).toLong().coerceIn(4L, 250L)
    }
}
