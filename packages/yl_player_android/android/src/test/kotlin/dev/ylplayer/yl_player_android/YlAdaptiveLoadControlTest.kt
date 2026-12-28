package dev.ylplayer.yl_player_android

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class YlAdaptiveLoadControlTest {
    private val profile = YlBufferProfile(
        minBufferMs = 4_000,
        maxBufferMs = 15_000,
        targetBufferBytes = 24 * MIB,
    )

    @Test fun pixelVodReserveRequiresMeasuredFirmwareAndAutomaticLimits() {
        val pixel = "google/raven/raven:16/CP1A.260405.005/15001963:user/release-keys"
        val managed = YlAdaptiveVodReserve.MANAGED_RETRY
        assertTrue(coordinateManagedVod(false, pixel, managed, false))
        assertFalse(coordinateManagedVod(false, pixel.replace("15001963", "15001964"), managed, false))
        assertFalse(coordinateManagedVod(false, pixel, managed, true))
        for (reserve in YlAdaptiveVodReserve.entries.filterNot { it == managed }) {
            assertFalse(coordinateManagedVod(false, pixel, reserve, false))
        }
    }

    @Test fun honorVodReserveRequiresMeasuredFirmwareAndAutomaticLimits() {
        val honor = "HONOR/STF-AL00/HWSTF:9/HUAWEISTF-AL00/9.1.0.225C00:user/release-keys"
        val managed = YlAdaptiveVodReserve.MANAGED_RETRY
        assertTrue(coordinateManagedVod(false, honor, managed, false))
        assertFalse(coordinateManagedVod(false, honor.replace("225C00", "226C00"), managed, false))
        assertFalse(coordinateManagedVod(false, honor, managed, true))
        for (reserve in YlAdaptiveVodReserve.entries.filterNot { it == managed }) {
            assertFalse(coordinateManagedVod(false, honor, reserve, false))
        }
    }

    @Test fun coordinatedVodRequiresQualifiedDeviceAndDefaultManagedReserve() {
        val oppo = YlAndroidDecodeProfiles.FIRMWARE
        val managed = YlAdaptiveVodReserve.MANAGED_RETRY
        assertTrue(coordinateManagedVod(false, oppo, managed, false))
        assertTrue(coordinateManagedVod(true, null, managed, false))
        assertFalse(coordinateManagedVod(false, null, managed, false))
        assertFalse(coordinateManagedVod(false, "$oppo-other", managed, false))
        for (tv in listOf(true, false)) {
            assertFalse(coordinateManagedVod(tv, oppo, managed, true))
            for (reserve in YlAdaptiveVodReserve.entries.filterNot { it == managed }) {
                assertFalse(coordinateManagedVod(tv, oppo, reserve, false))
            }
        }
    }

    @Test
    fun `pinned Media3 prepare callback is implemented without changing adaptive profile`() {
        val control = YlAdaptiveLoadControl(profile)
        control.onPrepared(androidx.media3.exoplayer.analytics.PlayerId.UNSET)
        assertEquals(profile, control.currentProfile)
    }

    @Test
    fun `pinned Media3 selected tracks callback retains explicit buffer target`() {
        val control = YlAdaptiveLoadControl(profile)
        val parameters = androidx.media3.exoplayer.LoadControl.Parameters(
            androidx.media3.exoplayer.analytics.PlayerId.UNSET,
            androidx.media3.common.Timeline.EMPTY,
            androidx.media3.exoplayer.LoadControl.EMPTY_MEDIA_PERIOD_ID,
            0, 0, 1f, false, false, androidx.media3.common.C.TIME_UNSET,
            androidx.media3.common.C.TIME_UNSET)
        control.onTracksSelected(parameters, androidx.media3.exoplayer.source.TrackGroupArray.EMPTY, emptyArray())
        assertEquals(profile.targetBufferBytes, control.targetBufferBytes)
    }

    @Test
    fun `loading continues below minimum while byte budget remains`() {
        assertTrue(shouldContinueLoading(1_000, 8 * MIB, profile))
    }

    @Test
    fun `byte ceiling wins over additional buffer time`() {
        assertFalse(shouldContinueLoading(1_000, 24 * MIB, profile))
        assertFalse(shouldContinueLoading(8_000, 24 * MIB, profile))
    }

    @Test
    fun `loading stops at maximum duration`() {
        assertFalse(shouldContinueLoading(15_000, 8 * MIB, profile))
        assertFalse(shouldContinueLoading(16_000, 8 * MIB, profile))
    }

    @Test
    fun `loading continues between duration limits while bytes remain`() {
        assertTrue(shouldContinueLoading(8_000, 8 * MIB, profile))
    }

    @Test
    fun `playback start uses bounded initial and rebuffer thresholds`() {
        assertFalse(shouldStartPlayback(999, playbackSpeed = 1f, rebuffering = false, profile))
        assertTrue(shouldStartPlayback(1_000, playbackSpeed = 1f, rebuffering = false, profile))
        assertFalse(shouldStartPlayback(1_999, playbackSpeed = 1f, rebuffering = true, profile))
        assertTrue(shouldStartPlayback(2_000, playbackSpeed = 1f, rebuffering = true, profile))
    }

    @Test
    fun `playback speed reduces playout duration`() {
        assertFalse(shouldStartPlayback(1_500, playbackSpeed = 2f, rebuffering = false, profile))
        assertTrue(shouldStartPlayback(2_000, playbackSpeed = 2f, rebuffering = false, profile))
    }

    @Test
    fun `memory shrink is idempotent until restore`() {
        val control = YlAdaptiveLoadControl(profile)

        control.shrinkForMemoryPressure()
        assertEquals(18 * MIB, control.targetBufferBytes)
        control.shrinkForMemoryPressure()
        assertEquals(18 * MIB, control.targetBufferBytes)

        control.restoreProfile()
        assertEquals(24 * MIB, control.targetBufferBytes)
    }

    @Test
    fun `new source profile replaces pressure state`() {
        val control = YlAdaptiveLoadControl(profile)
        control.shrinkForMemoryPressure()

        control.updateProfile(YlBufferProfile(2_000, 5_000, 12 * MIB))

        assertEquals(12 * MIB, control.targetBufferBytes)
        assertEquals(2_000, control.currentProfile.minBufferMs)
        assertEquals(5_000, control.currentProfile.maxBufferMs)
    }

    @Test
    fun `runtime profile change preserves memory pressure until explicit restore`() {
        val control = YlAdaptiveLoadControl(profile)
        control.shrinkForMemoryPressure()
        control.updateRuntimeProfile(YlBufferProfile(1000, 5000, 12 * MIB))
        assertEquals(9 * MIB, control.targetBufferBytes)
        control.restoreProfile()
        assertEquals(12 * MIB, control.targetBufferBytes)
    }

    private companion object {
        const val MIB = 1024 * 1024
    }
}
