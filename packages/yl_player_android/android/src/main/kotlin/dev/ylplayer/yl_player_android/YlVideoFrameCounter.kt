@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package dev.ylplayer.yl_player_android

import androidx.media3.exoplayer.DecoderCounters

internal data class YlVideoFrameCounts(val rendered: Long = 0, val dropped: Long = 0, val observed: Boolean = false)

/** Application thread only. Media3 can enable the next renderer before retiring the playing one. */
internal class YlVideoFrameCounter {
    private class Cursor(val decoder: DecoderCounters, var rendered: Int = 0, var dropped: Int = 0)

    private val active = ArrayList<Cursor>(2)
    private var total = YlVideoFrameCounts()

    fun enabled(value: DecoderCounters) {
        if (active.any { it.decoder === value }) return
        snapshot()
        // Bound stale references even if a disable was lost during a source change.
        if (active.size == 2) active.removeAt(0)
        active.add(Cursor(value))
    }

    fun disabled(value: DecoderCounters) {
        val index = active.indexOfFirst { it.decoder === value }
        if (index < 0) return
        snapshot()
        active.removeAt(index)
    }

    fun snapshot(): YlVideoFrameCounts {
        if (active.isEmpty()) return total
        var rendered = total.rendered
        var dropped = total.dropped
        for (cursor in active) {
            val current = cursor.decoder
            current.ensureUpdated()
            val nextRendered = current.renderedOutputBufferCount.coerceAtLeast(0)
            val nextDropped = current.droppedBufferCount.coerceAtLeast(0)
            // A counter reset starts a new interval only for that renderer.
            rendered += if (nextRendered >= cursor.rendered) nextRendered - cursor.rendered else nextRendered
            dropped += if (nextDropped >= cursor.dropped) nextDropped - cursor.dropped else nextDropped
            cursor.rendered = nextRendered
            cursor.dropped = nextDropped
        }
        total = YlVideoFrameCounts(rendered, dropped, true)
        return total
    }

    fun reset() {
        active.clear()
        total = YlVideoFrameCounts()
    }
}
