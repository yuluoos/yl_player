package dev.ylplayer.yl_player_android

import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals

class YlSubtitleTimingTest {
    @Test fun crossingDuringMetricCollectionGetsOneImmediateResample() {
        for ((target, published, observed) in listOf(
            Triple(11_600L, 11_598L, 11_608L),
            Triple(14_800L, 14_793L, 14_803L),
        )) {
            val timing = YlSubtitleTiming(target, false)
            assertEquals(250L, timing.delayMs(observed, 1f, false, published))
            assertEquals(1L, timing.delayMs(observed, 1f, true, published))
            // A clamped timeline must not turn one stale publication into a tight loop.
            assertEquals(50L, timing.delayMs(observed, 1f, true, published))
            assertEquals(50L, timing.delayMs(observed, 1f, true, target))
        }
    }

    @Test fun fixedCadenceNeedsNoExtraClockRead() {
        assertEquals(250L, YlSubtitleTiming(null, false).fixedDelayMs)
        assertEquals(50L, YlSubtitleTiming(null, true).fixedDelayMs)
        assertEquals(null, YlSubtitleTiming(900, false).fixedDelayMs)
    }

    @Test fun samplesAtMediaBoundaryWithoutBusyPolling() {
        val timing = YlSubtitleTiming(1100, false)
        assertEquals(250L, timing.delayMs(100, 1f, true))
        assertEquals(250L, timing.delayMs(1090, 1f, false))
        assertEquals(67L, timing.delayMs(1000, 1.5f, true))
        assertEquals(200L, timing.delayMs(1000, .5f, true))
        assertEquals(4L, timing.delayMs(1099, 2f, true))
        assertEquals(50L, timing.delayMs(1100, 1f, true))
        assertEquals(50L, timing.delayMs(1090, Float.NaN, true))
        assertEquals(50L, timing.delayMs(1090, 0f, true))
    }

    @Test fun continuousAndIdleHaveDifferentFallbacks() {
        assertEquals(50L, YlSubtitleTiming(null, true).delayMs(0, 1f, true))
        assertEquals(250L, YlSubtitleTiming(null, false).delayMs(0, 1f, true))
    }

    @Test fun onlyActiveSessionOnSubtitleCadenceCanSetBoundaries() = runTest {
        for (interval in listOf(50L, 250L)) {
            val f = SessionFixture(StandardTestDispatcher(testScheduler),
                options = sessionOptions.copy(positionUpdateIntervalMs = interval), managedWrapper = true)
            val id = f.coordinator.load(request("caption")).sessionId
            val engine = f.engines.single()
            f.coordinator.hintSubtitleTiming("old", 100, false)
            f.coordinator.hintSubtitleTiming(id, -1, false)
            f.coordinator.hintSubtitleTiming(id, Long.MAX_VALUE, false)
            f.coordinator.hintSubtitleTiming(id, 200, false)
            f.coordinator.hintSubtitleTiming(id, null, true)
            f.finish()
            f.coordinator.hintSubtitleTiming(id, 300, false)
            val expected = if (interval == 50L) listOf(200L to false, null to true) else emptyList()
            assertEquals(expected, engine.timingHints.toList())
        }
    }
}
