package dev.ylplayer.yl_player_android

import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class YlSubtitleFrameClockTest {
    private val hint = YlSubtitleTiming(920, false)
    private val release = 2_000_000_000L

    private fun clock(vararg history: Long) = YlSubtitleFrameClock().also {
        history.forEachIndexed { i, delta ->
            it.frame(800_000L + 40_000L * i, release + delta)
        }
    }

    @Test fun matchesShortAndLongRefreshPeriodsWithoutShiftingMediaTime() {
        // Five preceding release timestamps relative to the next video frame.
        val short = clock(-200037960, -166698300, -125023725, -83349150, -41674575)
        val long = clock(-200000004, -166666670, -116666669, -83333335, -33333334)
        assertEquals(16L, short.delayMs(1000, release - 60_000_000, hint))
        assertEquals(12L, long.delayMs(1000, release - 60_000_000, hint))
        assertEquals(0L, long.delayMs(1000, release - 40_000_000, hint))
        assertNull(long.delayMs(1010, release - 60_000_000, hint))
        assertNull(long.delayMs(1000, release - 200_000_000, hint))
        assertNull(long.delayMs(1000, release + 100_000_000, hint))
    }

    @Test fun reservesOneExtraFastSlotOnlyWhileTheWindowHasSlowedDown() {
        // Pixel frame 44. Media3 still uses 120 Hz steps after the display
        // switches to 60 Hz. Replay with 60 ms remaining until release.
        fun duringSwitch() = clock(-199827005, -158333327, -116666662, -74999997, -41666665)
        val now = release - 60_000_000L
        assertEquals(8L, duringSwitch().delayMs(1000, now, hint, 59.94f))
        assertEquals(16L, duringSwitch().delayMs(1000, now, hint, 120f))
        assertEquals(16L, duringSwitch().delayMs(1000, now, hint, null))
        val settled = clock(-200000004, -166666670, -116666669, -83333335, -33333334)
        assertEquals(12L, settled.delayMs(1000, now, hint, 60f))
    }

    @Test fun usesKnownReleaseInsteadOfUncertainPrediction() {
        val clock = clock(-216503412, -166503411, -133170077, -83170076, -49836742)
        assertEquals(16L, clock.delayMs(1000, release - 64_000_000, hint))
        assertEquals(hint, clock.frame(1_000_000L, release))
        assertEquals(12L, clock.delayMs(1000, release - 60_000_000, hint))
        assertNull(clock.frame(1_040_000L, release + 40_000_000))
    }

    @Test fun earlyRendererOnlyReleasesTheMatchingHeldHint() {
        fun ambiguous() = clock(-183333337, -150000003, -116666669, -66666668, -33333334)
        val early = ambiguous()
        assertEquals(29L, early.delayMs(1000, release - 60_000_000, hint))
        assertEquals(hint, early.frame(1_000_000L, release))
        assertNull(early.frame(1_040_000L, release + 33_333_333))
        val seek = ambiguous()
        seek.delayMs(1000, release - 60_000_000, hint)
        assertNull(seek.frame(0, release))
        assertNull(seek.frame(1_000_000L, release + 33_333_333))
    }

    @Test fun rendererNotificationCannotSkipTheOverlayLead() {
        assertEquals(4L, YlSubtitleFrameClock.wakeDelayMs(release, release - 47_800_000L))
        assertEquals(0L, YlSubtitleFrameClock.wakeDelayMs(release, release - 40_000_000L))
        assertEquals(0L, YlSubtitleFrameClock.wakeDelayMs(release, release + 1L))
        assertEquals(34L, YlSubtitleFrameClock.wakeDelayMs(release, release - 200_000_000L))
    }

    @Test fun refreshChangeArmsAConfirmationBeforeThePhaseWindowRefills() {
        // A 26.8 ms transition breaks the old cadence. Do not average stale
        // samples into the next deadline, or fall back to an early swap.
        val clock = clock(-325170000, -283500000, -241830000, -200170000, -173380000)
        assertNull(clock.delayMs(1000, release - 150_000_000, hint))
        clock.frame(1_000_000, release - 123_360_000)
        assertNull(clock.delayMs(1040, release - 100_000_000, hint))
        clock.frame(1_040_000, release - 90_020_000)
        assertEquals(16L, clock.delayMs(1080, release - 104_000_000, hint))
        assertEquals(hint, clock.frame(1_080_000, release - 40_000_000))
    }

    @Test fun staleHistoryAndUnsupportedCadenceFallBack() {
        val clock = clock(-200000004, -166666670, -116666669, -83333335, -33333334)
        clock.frame(0L, release)
        assertNull(clock.delayMs(0, release - 60_000_000, hint))
        repeat(6) { clock.frame(it * 33_333L, release + it * 33_333_333L) }
        assertNull(clock.delayMs(200, release + 140_000_000, hint))
        clock.frame(240_000L, Long.MAX_VALUE)
        assertNull(clock.delayMs(240, release + 180_000_000, hint))
    }

    @Test fun onlyValidReplacementHintsReachTheActiveEngine() = runTest {
        val f = SessionFixture(StandardTestDispatcher(testScheduler),
            options = sessionOptions.copy(positionUpdateIntervalMs = 50L), managedWrapper = true)
        val id = f.coordinator.load(request("swap")).sessionId
        val engine = f.engines.single()
        f.coordinator.hintSubtitleTiming("stale", 920, false, 1000)
        f.coordinator.hintSubtitleTiming(id, null, false, 1000)
        f.coordinator.hintSubtitleTiming(id, 919, false, 1000)
        f.coordinator.hintSubtitleTiming(id, 920, true, 1000)
        f.coordinator.hintSubtitleTiming(id, 1000, false, 1000)
        f.coordinator.hintSubtitleTiming(id, 920, false, 1000)
        f.coordinator.hintSubtitleTiming(id, 1500, false)
        f.finish()
        assertEquals(listOf(1000L, null), engine.replacementHints)
    }
}
