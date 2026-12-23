package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.Timeline
import androidx.media3.common.TrackGroup
import androidx.media3.exoplayer.LoadControl
import androidx.media3.exoplayer.analytics.PlayerId
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import androidx.media3.exoplayer.source.TrackGroupArray
import androidx.media3.exoplayer.trackselection.ExoTrackSelection
import org.mockito.Mockito.*
import kotlin.test.*

class YlSpeedLoadControlTest {
    private val profile = YlBufferProfile(4_000, 15_000, 24 * 1024 * 1024)

    private fun videoSelection(): ExoTrackSelection {
        val video = mock(ExoTrackSelection::class.java)
        val group = mockStatic(android.text.TextUtils::class.java).use {
            val low = Format.Builder().setSampleMimeType("video/avc").setAverageBitrate(414000).build()
            TrackGroup("video", low, low.buildUpon().setAverageBitrate(764000).build())
        }
        `when`(video.trackGroup).thenReturn(group)
        `when`(video.length()).thenReturn(2)
        return video
    }

    @Test fun `platform retries have transfer headroom without stacking on speed read ahead`() {
        val short = YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE)
        val control = YlAdaptiveLoadControl(short, adaptiveVodReserve = YlAdaptiveVodReserve.PLATFORM_RETRY)
        control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(videoSelection()))
        assertTrue(control.shouldContinueLoading(parameters(9_999, 1f)))
        assertFalse(control.shouldContinueLoading(parameters(10_000, 1f)))
        assertFalse(control.shouldContinueLoading(parameters(10_000, 2f)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, live = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, dynamic = true)))
        assertTrue(control.shouldStartPlayback(parameters(1_000, 1f)))
        val allocator = control.getAllocator(PlayerId.UNSET)
        val allocation = allocator.allocate()
        try {
            assertFalse(control.shouldContinueLoading(parameters(7_000, 1f)))
        } finally {
            allocator.release(allocation)
        }
    }

    @Test fun `short HLS and DASH reserve covers adaptive VOD only and cannot override the byte budget`() {
        val short = YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE)
        val control = YlAdaptiveLoadControl(short, adaptiveVodReserve = YlAdaptiveVodReserve.SWITCH)
        val video = videoSelection()
        fun select(count: Int) {
            `when`(video.length()).thenReturn(count)
            control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
        }
        select(2)
        assertTrue(control.shouldContinueLoading(parameters(5_200, 1f)))
        assertTrue(control.shouldContinueLoading(parameters(6_999, 1f)))
        assertFalse(control.shouldContinueLoading(parameters(7_000, 1f)))
        assertFalse(control.shouldContinueLoading(parameters(10_000, 2f)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, live = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, dynamic = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, ad = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, unknown = true)))
        assertTrue(control.shouldStartPlayback(parameters(1_000, 1f)))
        val allocator = control.getAllocator(PlayerId.UNSET)
        val allocation = allocator.allocate()
        try {
            assertFalse(control.shouldContinueLoading(parameters(5_000, 1f)))
        } finally {
            allocator.release(allocation)
        }
        select(1)
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f)))
        select(2)
        control.onStopped(PlayerId.UNSET)
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f)))
        val other = YlAdaptiveLoadControl(short)
        other.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
        assertFalse(other.shouldContinueLoading(parameters(5_000, 1f)))
    }

    @Test fun `VOD at one and a half speed maintains fifteen seconds of playout`() {
        val control = YlAdaptiveLoadControl(profile)
        assertTrue(control.shouldContinueLoading(parameters(15_000, 1.5f)))
        assertTrue(control.shouldContinueLoading(parameters(22_499, 1.5f)))
        assertFalse(control.shouldContinueLoading(parameters(22_500, 1.5f)))
        assertEquals(24 * 1024 * 1024, control.targetBufferBytes)
    }

    @Test fun `speed changes do not compound targets and prefetch scaling stops at two times`() {
        val control = YlAdaptiveLoadControl(profile)
        assertTrue(control.shouldContinueLoading(parameters(29_999, 4f)))
        assertFalse(control.shouldContinueLoading(parameters(30_000, 4f)))
        assertFalse(control.shouldContinueLoading(parameters(15_000, 1f)))
        assertFalse(control.shouldContinueLoading(parameters(15_000, 0.5f)))
        assertTrue(control.shouldContinueLoading(parameters(14_999, 0.5f)))
        assertFalse(control.shouldContinueLoading(parameters(22_500, 1.5f)))
        assertEquals(profile, control.currentProfile)
    }

    @Test fun `TV reselection history shares the forward buffer byte budget`() {
        val small = profile.copy(targetBufferBytes = C.DEFAULT_BUFFER_SEGMENT_SIZE)
        assertEquals(0L, YlAdaptiveLoadControl(small).getBackBufferDurationUs(PlayerId.UNSET))
        val control = YlAdaptiveLoadControl(small, backBufferDurationUs = 2_000_000L)
        assertEquals(2_000_000L, control.getBackBufferDurationUs(PlayerId.UNSET))
        assertFalse(control.retainBackBufferFromKeyframe(PlayerId.UNSET))
        val allocator = control.getAllocator(PlayerId.UNSET)
        val allocation = allocator.allocate()
        try {
            assertFalse(control.shouldContinueLoading(parameters(100, 3f)))
            assertTrue(control.shouldStartPlayback(parameters(100, 3f)))
        } finally {
            allocator.release(allocation)
            control.onReleased(PlayerId.UNSET)
        }
    }

    @Test fun `actual allocator byte target wins even when media duration is insufficient`() {
        val control = YlAdaptiveLoadControl(profile.copy(targetBufferBytes = 2 * C.DEFAULT_BUFFER_SEGMENT_SIZE))
        val allocator = control.getAllocator(PlayerId.UNSET)
        val allocations = Array(2) { allocator.allocate() }
        try {
            assertFalse(control.shouldContinueLoading(parameters(100, 1.5f)))
            assertTrue(control.shouldStartPlayback(parameters(100, 1.5f)))
            assertFalse(control.shouldStartPlayback(parameters(0, 1.5f)))
        } finally { allocations.forEach(allocator::release); control.onReleased(PlayerId.UNSET) }
    }

    @Test fun `changing speed never revokes the memory pressure reduction`() {
        val control = YlAdaptiveLoadControl(profile.copy(targetBufferBytes = 4 * C.DEFAULT_BUFFER_SEGMENT_SIZE))
        control.shrinkForMemoryPressure()
        val allocator = control.getAllocator(PlayerId.UNSET)
        val allocations = Array(3) { allocator.allocate() }
        try {
            for (speed in listOf(1f, 1.5f, 2f, 1f)) {
                assertFalse(control.shouldContinueLoading(parameters(100, speed)))
                assertEquals(3 * C.DEFAULT_BUFFER_SEGMENT_SIZE, control.targetBufferBytes)
            }
        } finally { allocations.forEach(allocator::release); control.onReleased(PlayerId.UNSET) }
    }

    @Test fun `live dynamic unknown and ad periods keep their original time targets`() {
        val control = YlAdaptiveLoadControl(profile)
        assertFalse(control.shouldContinueLoading(parameters(15_000, 1.5f, live = true)))
        assertFalse(control.shouldContinueLoading(parameters(15_000, 1.5f, dynamic = true)))
        assertFalse(control.shouldContinueLoading(parameters(15_000, 1.5f, unknown = true)))
        assertFalse(control.shouldContinueLoading(parameters(15_000, 1.5f, ad = true)))
    }

    @Test fun `rebuffer startup still measures actual playout time`() {
        val control = YlAdaptiveLoadControl(profile)
        assertFalse(control.shouldStartPlayback(parameters(2_999, 1.5f)))
        assertTrue(control.shouldStartPlayback(parameters(3_000, 1.5f)))
    }

    private fun parameters(ms: Long, speed: Float, live: Boolean = false, dynamic: Boolean = false,
        unknown: Boolean = false, ad: Boolean = false): LoadControl.Parameters {
        val timeline = if (unknown) Timeline.EMPTY else mock(Timeline::class.java).also { timeline ->
            `when`(timeline.windowCount).thenReturn(1)
            `when`(timeline.getIndexOfPeriod("period")).thenReturn(0)
            `when`(timeline.getPeriod(eq(0), any(Timeline.Period::class.java), eq(false))).thenAnswer {
                (it.arguments[1] as Timeline.Period).apply { windowIndex = 0 }
            }
            `when`(timeline.getWindow(eq(0), any(Timeline.Window::class.java), eq(0L))).thenAnswer {
                (it.arguments[1] as Timeline.Window).apply {
                    isDynamic = dynamic
                    liveConfiguration = if (live) MediaItem.LiveConfiguration.Builder().build() else null
                }
            }
        }
        val id = if (ad) MediaPeriodId("period", 0, 0, 0L) else MediaPeriodId("period")
        return LoadControl.Parameters(PlayerId.UNSET, timeline, id, 0, ms * 1000, speed,
            true, true, C.TIME_UNSET, C.TIME_UNSET)
    }
}
