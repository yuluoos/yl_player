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
import androidx.media3.exoplayer.upstream.DefaultBandwidthMeter
import dev.ylplayer.yl_player_android.pigeon.AndroidStreamIntent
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

    @Test fun `a rapid first adaptive fill drains once without starving a weak or capped queue`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY)
            val video = mock(YlPeriodVideo::class.java)
            val group = videoSelection().trackGroup
            `when`(video.trackGroup).thenReturn(group)
            `when`(video.length()).thenReturn(2)
            fun select() = control.onTracksSelected(parameters(0, 1f, rebuffering = false),
                TrackGroupArray.EMPTY, arrayOf(video))
            fun load(ms: Long, now: Long, speed: Float = 1f, paused: Boolean = false, stalled: Boolean = false): Boolean {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(now)
                return control.shouldContinueLoading(parameters(ms, speed, rebuffering = stalled, playWhenReady = !paused))
            }
            fun start() {
                control.onStopped(PlayerId.UNSET)
                select()
                assertTrue(load(0, 0))
            }
            // The Flutter controller awaits ready before it requests play.
            select()
            assertTrue(load(0, 0, paused = true))
            assertTrue(load(1_000, 600, paused = true))
            assertTrue(load(1_200, 700))
            assertFalse(load(5_000, 1_750))
            assertTrue(load(5_000, 1_760, paused = true))
            assertTrue(load(5_000, 1_800))
            start()
            assertTrue(load(4_999, 1_000))
            assertFalse(load(5_000, 1_200))
            select() // Preparing a following Period must not renew the allowance.
            assertFalse(load(4_000, 2_200))
            assertTrue(load(3_999, 2_201))
            assertTrue(load(5_000, 2_300))
            start()
            assertTrue(load(5_000, 2_001))
            start()
            assertFalse(load(5_000, 1_200))
            assertTrue(load(5_000, 3_201))
            start()
            assertTrue(load(5_000, 800, paused = true))
            assertTrue(load(5_000, 900))
            start()
            assertTrue(load(5_000, 800, speed = 1.25f))
            start()
            assertTrue(load(5_000, 800, stalled = true))
            start()
            `when`(video.selectedIndex).thenReturn(1)
            assertTrue(load(5_000, 800))
        }
    }

    @Test fun `TV paired startup drains a nearly full high queue once across DASH lookahead`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val video = mock(YlPeriodVideo::class.java)
            val group = videoSelection().trackGroup
            `when`(video.trackGroup).thenReturn(group)
            `when`(video.length()).thenReturn(2)
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true)
            fun load(ms: Long, now: Long, position: Long = now * 1_000): Boolean {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(now)
                val p = parameters(ms, 1f, positionUs = position, rebuffering = false)
                `when`(p.timeline.getPeriod(eq(0), any(Timeline.Period::class.java), eq(false))).thenAnswer {
                    (it.arguments[1] as Timeline.Period).apply {
                        positionInWindowUs = if (position < 0) 4_000_000L else 0L
                    }
                }
                return control.shouldContinueLoading(p)
            }
            fun start() {
                control.onStopped(PlayerId.UNSET)
                control.onTracksSelected(parameters(0, 1f, rebuffering = false), TrackGroupArray.EMPTY, arrayOf(video))
                assertTrue(load(1_000, 0))
            }
            start()
            assertTrue(load(3_999, 800))
            assertFalse(load(4_941, 1_059, -2_941_000))
            assertFalse(load(3_050, 2_950))
            assertTrue(load(2_999, 2_960))
            assertTrue(load(5_000, 3_000))
            start()
            assertTrue(load(5_000, 400))
            assertTrue(load(5_100, 500))
            assertFalse(load(5_000, 1_000))
            assertTrue(load(4_900, 2_400))
        }
    }

    @Test fun `TV paired recovery uses jointly playable media only after two full retry windows`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val video = videoSelection()
            `when`(video.length()).thenReturn(1)
            `when`(video.getIndexInTrackGroup(0)).thenReturn(0)
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true)
            fun begin() {
                control.onStopped(PlayerId.UNSET)
                control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
                control.onConnectionLost(4_950)
            }
            fun ready(elapsed: Long, ms: Long): Boolean {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(5_000 + elapsed)
                return control.shouldStartPlayback(parameters(ms, 1f, rebufferAt = 5_000))
            }
            begin()
            assertFalse(ready(3_999, 3_750))
            assertTrue(ready(4_000, 3_750))
            begin()
            assertFalse(ready(4_900, 3_749))
            assertTrue(ready(5_000, 3_750))
            begin()
            assertFalse(ready(5_200, 3_899))
            assertTrue(ready(5_200, 3_900))
        }
    }

    @Test fun hlsRecoveryKeepsStartupProtectionAndDoesNotCreditIdleTime() {
        var now = 0L
        val window = YlUpgradeWindow { now }
        window.deferHlsUpgrade = true
        window.observeHlsTail(14_000_000)
        window.deferHlsUpgrade = false
        assertFalse(window.paceHls(4_500_000, 10_000, 5_000, false))
        assertTrue(window.paceHls(5_000_000, 10_000, 5_000, false))
        assertFalse(window.allows(true))
        now += 4_000
        assertFalse(window.allows(true))
        assertFalse(window.allows(false))
        assertTrue(window.pacingHls)
        window.reset()
        assertFalse(window.pacingHls)
        assertFalse(window.paceHls(5_000_000, 10_000, 5_000, false))
    }

    @Test fun hlsRecoveryPacesOnlyAlignedAutomaticLowAfterFullReserve() {
        val group = videoSelection().trackGroup
        val video = mock(YlPeriodVideo::class.java)
        val window = YlUpgradeWindow()
        `when`(video.trackGroup).thenReturn(group)
        `when`(video.length()).thenReturn(2)
        `when`(video.getFormat(0)).thenReturn(group.getFormat(1))
        `when`(video.getFormat(1)).thenReturn(group.getFormat(0))
        `when`(video.selectedIndex).thenReturn(1)
        `when`(video.selectionReason).thenReturn(C.SELECTION_REASON_ADAPTIVE)
        `when`(video.upgradeWindow).thenReturn(window)
        val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
            adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true, hls = true)
        control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
        fun load(ms: Long, positionMs: Long, stall: Boolean = false) =
            control.shouldContinueLoading(parameters(ms, 1f, positionUs = positionMs * 1_000, rebuffering = stall))
        window.observeHlsTail(16_000_000)
        assertFalse(load(10_000, 6_000))
        assertTrue(load(9_999, 6_001))
        window.deferHlsUpgrade = true
        window.observeHlsTail(16_000_000)
        window.deferHlsUpgrade = false
        assertTrue(load(9_999, 6_001))
        assertFalse(load(10_000, 6_100))
        assertFalse(window.allows(false))
        assertFalse(load(6_000, 9_000))
        assertTrue(load(5_999, 9_001))
        assertTrue(load(7_500, 9_500, stall = true))
        assertTrue(load(8_000, 9_600))
        assertFalse(load(10_000, 10_000))
        assertFalse(load(8_000, 12_000))
        assertTrue(load(4_999, 15_100))
        assertTrue(load(8_000, 15_200))
        assertFalse(load(10_000, 15_300))
        assertTrue(load(8_000, 16_000))
        window.reset()
        assertFalse(load(10_000, 6_000))
        assertTrue(load(9_999, 6_001))
    }

    @Test fun `HLS automatic reserve tracks the selected tier after startup and stops on upgrade`() {
        val group = videoSelection().trackGroup
        val video = mock(YlPeriodVideo::class.java)
        `when`(video.trackGroup).thenReturn(group)
        `when`(video.length()).thenReturn(2)
        `when`(video.getFormat(0)).thenReturn(group.getFormat(1))
        `when`(video.getFormat(1)).thenReturn(group.getFormat(0))
        val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
            adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true, hls = true)
        fun load(ms: Long, speed: Float = 1f, playing: Boolean = true) =
            control.shouldContinueLoading(parameters(ms, speed, rebuffering = false, playWhenReady = playing))
        control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
        `when`(video.selectedIndex).thenReturn(1)
        assertFalse(load(7_000))
        `when`(video.selectionReason).thenReturn(C.SELECTION_REASON_ADAPTIVE)
        assertTrue(control.coordinateHlsLowest)
        assertFalse(control.coordinateLowest)
        assertTrue(load(9_999))
        assertFalse(load(10_000))
        assertFalse(load(7_000, playing = false))
        assertFalse(load(7_000, speed = 0.75f))
        `when`(video.selectedIndex).thenReturn(0)
        assertFalse(control.coordinateHlsLowest)
        assertFalse(load(7_000))
        `when`(video.selectedIndex).thenReturn(1)
        control.onStopped(PlayerId.UNSET)
        assertFalse(control.coordinateHlsLowest)
    }

    @Test fun `HLS automatic reserve requires managed static TV playback with an unambiguous ladder`() {
        val group = videoSelection().trackGroup
        val video = mock(YlPeriodVideo::class.java)
        `when`(video.trackGroup).thenReturn(group)
        `when`(video.length()).thenReturn(2)
        `when`(video.getFormat(0)).thenReturn(group.getFormat(1))
        `when`(video.getFormat(1)).thenReturn(group.getFormat(0))
        `when`(video.selectedIndex).thenReturn(1)
        `when`(video.selectionReason).thenReturn(C.SELECTION_REASON_ADAPTIVE)
        fun paired(hls: Boolean = true, tv: Boolean = true, live: Boolean = false, custom: Boolean = false,
            reserve: YlAdaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY): Boolean {
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = reserve, fastRetryHeadroom = tv, explicitMinBuffer = custom, hls = hls)
            control.onTracksSelected(parameters(0, 1f, live = live), TrackGroupArray.EMPTY, arrayOf(video))
            return control.coordinateHlsLowest
        }
        assertTrue(paired())
        assertFalse(paired(hls = false))
        assertFalse(paired(tv = false))
        assertFalse(paired(live = true))
        assertFalse(paired(custom = true))
        assertFalse(paired(reserve = YlAdaptiveVodReserve.PLATFORM_RETRY))
        `when`(video.getFormat(0)).thenReturn(group.getFormat(0))
        assertFalse(paired())
    }

    @Test fun `DASH automatic overlap follows the actual low queue and stops on mixed selections`() {
        val group = videoSelection().trackGroup
        val video = mock(YlPeriodVideo::class.java)
        `when`(video.trackGroup).thenReturn(group)
        `when`(video.length()).thenReturn(2)
        for (tv in listOf(false, true)) {
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = tv)
            fun select(live: Boolean = false) {
                control.onTracksSelected(parameters(2_500, 1f, live, rebuffering = false),
                    TrackGroupArray.EMPTY, arrayOf(video))
            }
            `when`(video.onlyLowestRequested).thenReturn(true)
            select(live = true)
            assertFalse(control.coordinateDashLowest)
            select()
            assertEquals(tv, control.coordinateDashLowest)
            assertFalse(control.coordinateLowest)
            `when`(video.onlyLowestRequested).thenReturn(false)
            assertFalse(control.coordinateDashLowest)
            control.onStopped(PlayerId.UNSET)
            `when`(video.onlyLowestRequested).thenReturn(true)
            assertFalse(control.coordinateDashLowest)
        }
    }

    @Test fun `DASH low automatic reserve extends only multiperiod loading at normal speed`() {
        val group = videoSelection().trackGroup
        val video = mock(YlPeriodVideo::class.java)
        `when`(video.trackGroup).thenReturn(group)
        `when`(video.length()).thenReturn(2)
        `when`(video.selectedIndex).thenReturn(1)
        `when`(video.onlyLowestRequested).thenReturn(true)
        val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
            adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true)
        fun load(ms: Long, speed: Float = 1f, multi: Boolean = true, playing: Boolean = true): Boolean {
            val p = parameters(ms, speed, rebuffering = false, playWhenReady = playing,
                lastPeriod = if (multi) 2 else 0)
            control.onTracksSelected(p, TrackGroupArray.EMPTY, arrayOf(video))
            return control.shouldContinueLoading(p)
        }
        assertTrue(load(9_999))
        assertFalse(load(10_000))
        assertFalse(load(7_000, multi = false))
        assertFalse(load(7_000, playing = false))
        assertFalse(load(7_000, speed = 0.75f))
        `when`(video.onlyLowestRequested).thenReturn(false)
        assertFalse(load(7_000))
    }

    @Test fun dashUpgradePacesLowLookaheadOnlyWhileHigherTierFits() {
        var now = 0L
        val window = YlUpgradeWindow(dash = true) { now }
        val video = mock(YlPeriodVideo::class.java)
        val group = videoSelection().trackGroup
        `when`(video.trackGroup).thenReturn(group)
        `when`(video.length()).thenReturn(2)
        `when`(video.selectedIndex).thenReturn(1)
        `when`(video.onlyLowestRequested).thenReturn(true)
        `when`(video.upgradeWindow).thenReturn(window)
        val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
            adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true)
        fun lookahead(ms: Long, stalled: Boolean = false) =
            parameters(ms, 1f, positionUs = -ms * 1_000, lastPeriod = 2, rebuffering = stalled)
        control.onTracksSelected(lookahead(8_000), TrackGroupArray.EMPTY, arrayOf(video))
        assertTrue(control.shouldContinueLoading(lookahead(8_000)))
        assertFalse(window.allows(true))
        assertTrue(control.shouldContinueLoading(lookahead(6_999)))
        assertFalse(control.shouldContinueLoading(lookahead(7_000)))
        assertTrue(control.shouldContinueLoading(lookahead(8_000, stalled = true)))
        assertFalse(window.allows(false))
        assertTrue(control.shouldContinueLoading(lookahead(8_000)))
        assertFalse(window.allows(true))
        now += 2_001
        assertTrue(control.shouldContinueLoading(lookahead(8_000)))
        // An idle interval alone cannot authorize an upgrade.
        assertFalse(window.allows(true))
        now += 1_000
        assertFalse(window.allows(true))
        now += 1_000
        assertTrue(window.allows(true))
    }

    @Test fun `DASH reserve bridges an unselected adjacent low tier only until the first decision`() {
        val group = videoSelection().trackGroup
        val video = mock(YlPeriodVideo::class.java)
        `when`(video.trackGroup).thenReturn(group)
        `when`(video.length()).thenReturn(2)
        `when`(video.getFormat(1)).thenReturn(group.getFormat(0))
        `when`(video.getFormat(0)).thenReturn(group.getFormat(1))
        val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
            adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true)
        fun next(position: Long = -8_000_000L) = parameters(8_000, 1f, positionUs = position,
            lastPeriod = 2, rebuffering = false)
        // This lookahead happens after the initial startup fill.
        control.onTracksSelected(next(), TrackGroupArray.EMPTY, emptyArray())
        control.onTracksSelected(next(), TrackGroupArray.EMPTY, arrayOf(video))
        assertFalse(control.shouldContinueLoading(next()))
        `when`(video.precedingQuality).thenReturn(YlVideoSelectionPolicy.renditionIdentity(group.getFormat(1)))
        assertFalse(control.shouldContinueLoading(next()))
        `when`(video.precedingQuality).thenReturn(YlVideoSelectionPolicy.renditionIdentity(group.getFormat(0)))
        assertTrue(control.shouldContinueLoading(next()))
        assertFalse(control.shouldContinueLoading(next(0)))
        `when`(video.selectionReason).thenReturn(C.SELECTION_REASON_INITIAL)
        assertFalse(control.shouldContinueLoading(next()))
    }

    @Test fun `TV paired refill extends only a recent disconnect at the restricted tier across DASH periods`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val video = videoSelection()
            `when`(video.length()).thenReturn(1)
            `when`(video.getIndexInTrackGroup(0)).thenReturn(0)
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true)
            fun select(live: Boolean = false) {
                control.onTracksSelected(parameters(0, 1f, live = live, lastPeriod = 3), TrackGroupArray.EMPTY, arrayOf(video))
            }
            fun ready(elapsed: Long, queue: Long): Boolean {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(5_000 + elapsed)
                return control.shouldStartPlayback(parameters(queue, 1f, rebufferAt = 5_000, lastPeriod = 3))
            }
            select(live = true)
            assertFalse(control.coordinateLowest)
            select()
            assertTrue(control.coordinateLowest)
            control.onConnectionLost(4_100)
            assertFalse(ready(3_100, 2_117))
            select()
            assertFalse(ready(5_999, 4_000))
            assertTrue(ready(6_000, 4_000))
            control.onStopped(PlayerId.UNSET)
            assertFalse(control.coordinateLowest)
            select()
            assertTrue(ready(3_100, 2_117))
            control.onStopped(PlayerId.UNSET)
            select()
            control.onConnectionLost(2_999)
            assertTrue(ready(3_100, 2_117))
        }
    }

    @Test fun `TV rapid fill uses the existing reserve once within the original deadline`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val video = mock(YlPeriodVideo::class.java)
            val group = videoSelection().trackGroup
            `when`(video.trackGroup).thenReturn(group)
            `when`(video.length()).thenReturn(2)
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true)
            fun load(ms: Long, now: Long): Boolean {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(now)
                return control.shouldContinueLoading(parameters(ms, 1f, rebuffering = false))
            }
            fun begin() {
                control.onStopped(PlayerId.UNSET)
                control.onTracksSelected(parameters(0, 1f, rebuffering = false), TrackGroupArray.EMPTY, arrayOf(video))
                assertTrue(load(1_000, 0))
            }
            begin()
            assertTrue(load(5_000, 1_000))
            assertTrue(load(4_999, 1_010))
            assertTrue(load(6_999, 1_350))
            assertFalse(load(7_000, 1_400))
            control.onTracksSelected(parameters(5_900, 1f, positionUs = -5_900_000, rebuffering = false),
                TrackGroupArray.EMPTY, arrayOf(video))
            assertFalse(load(5_900, 1_401))
            assertFalse(load(5_500, 2_500))
            assertTrue(load(5_499, 2_501))
            assertTrue(load(5_000, 2_600))
            begin()
            assertTrue(load(5_000, 800))
            assertTrue(load(5_700, 1_799))
            assertFalse(load(5_700, 1_800))
            assertFalse(load(5_800, 2_799))
            assertTrue(load(5_800, 2_800))
            begin()
            assertFalse(load(5_000, 1_001))
            assertFalse(load(4_000, 2_100))
            assertTrue(load(3_999, 2_101))
            begin()
            val allocator = control.getAllocator(PlayerId.UNSET)
            val allocation = allocator.allocate()
            try {
                assertFalse(load(5_000, 900))
            } finally {
                allocator.release(allocation)
            }
            assertTrue(load(5_000, 901))
            assertFalse(load(7_000, 1_200))
            `when`(video.selectedIndex).thenReturn(1)
            assertTrue(load(5_800, 2_000))
        }
    }

    @Test fun `TV automatic refill checks the loading tier and bounds the wait from the original underrun`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val video = mock(YlPeriodVideo::class.java)
            val group = videoSelection().trackGroup
            `when`(video.trackGroup).thenReturn(group)
            `when`(video.length()).thenReturn(2)
            `when`(video.getFormat(0)).thenReturn(group.getFormat(1))
            `when`(video.getFormat(1)).thenReturn(group.getFormat(0))
            `when`(video.selectionReason).thenReturn(C.SELECTION_REASON_ADAPTIVE)
            `when`(video.selectedIndex).thenReturn(1)
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true)
            fun ready(elapsed: Long, ms: Long): Boolean {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(5_000 + elapsed)
                return control.shouldStartPlayback(parameters(ms, 1f, rebufferAt = 5_000))
            }
            control.onTracksSelected(parameters(0, 1f, rebuffering = false), TrackGroupArray.EMPTY, arrayOf(video))
            assertTrue(ready(999, 1_000))
            assertFalse(ready(1_000, 1_000))
            assertFalse(ready(2_000, 1_999))
            assertTrue(ready(2_000, 2_000))
            // The loading tier in a multi-Period window may be ahead of
            // playback, even before the renderer crosses the boundary.
            assertTrue(control.shouldStartPlayback(parameters(1_200, 1f, rebufferAt = 5_000, lastPeriod = 1)))
            assertFalse(ready(2_500, 1_499))
            assertTrue(ready(2_500, 1_500))
            assertTrue(ready(3_000, 1_000))
            assertFalse(ready(3_001, 999))
            assertTrue(control.shouldStartPlayback(parameters(1_000, 1f, rebuffering = false)))
            assertTrue(control.shouldStartPlayback(parameters(1_000, 1f, live = true, rebufferAt = 7_000)))
            assertTrue(control.shouldStartPlayback(parameters(1_250, 1.25f, rebufferAt = 7_000)))
            assertTrue(control.shouldStartPlayback(parameters(1_000, 1f, playWhenReady = false, rebufferAt = 7_000)))
            `when`(video.selectedIndex).thenReturn(0)
            assertTrue(ready(1_500, 1_000))
            `when`(video.selectedIndex).thenReturn(1)
            val allocation = control.getAllocator(PlayerId.UNSET).allocate()
            assertTrue(ready(1_500, 1_000))
            control.getAllocator(PlayerId.UNSET).release(allocation)
            assertFalse(ready(1_500, 1_000))
            control.onStopped(PlayerId.UNSET)
            assertTrue(ready(1_500, 1_000))
        }
    }

    @Test fun `only a fast refill after lowest tier starvation trims speculative downloads`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val video = videoSelection()
            `when`(video.length()).thenReturn(1)
            `when`(video.getIndexInTrackGroup(0)).thenReturn(0)
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY)
            fun select() = control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
            fun load(ms: Long, now: Long): Boolean {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(now)
                return control.shouldContinueLoading(parameters(ms, 1f, rebuffering = false))
            }
            select()
            assertTrue(load(4_900, 0))
            assertTrue(load(7_000, 900)) // No starvation yet.
            assertTrue(control.shouldStartPlayback(parameters(2_000, 1f, rebufferAt = 100)))
            assertTrue(load(4_900, 2_000))
            assertTrue(load(7_000, 3_100)) // Slow recovery needs the full ten seconds.
            assertTrue(load(4_900, 5_000))
            select() // Loading the next DASH Period doesn't reset refill progress.
            assertTrue(load(6_999, 5_850))
            assertFalse(load(7_000, 5_900))
            assertFalse(load(7_000, 8_000))
            // A small dip must not immediately request another whole
            // fragment while a full normal queue is still available.
            assertFalse(load(6_999, 8_010))
            assertFalse(load(5_000, 8_900))
            assertTrue(load(4_999, 9_000))
            assertTrue(load(7_000, 10_100))
            assertTrue(load(4_900, 11_000))
            assertFalse(load(7_000, 11_900))
            assertTrue(control.shouldContinueLoading(parameters(7_000, 1f, rebuffering = false, playWhenReady = false)))
            assertTrue(load(7_000, 12_000))
            assertTrue(load(4_900, 12_100))
            assertFalse(load(7_000, 13_100))
            assertTrue(control.shouldStartPlayback(parameters(1_000, 1f, rebuffering = false)))
            assertTrue(load(7_000, 13_200))
            assertTrue(control.shouldStartPlayback(parameters(2_000, 1f, rebufferAt = 12_000)))
            assertTrue(load(4_900, 14_000))
            assertFalse(load(7_000, 14_900))
            control.onStopped(PlayerId.UNSET)
            select()
            assertTrue(load(7_000, 15_000))
        }
    }

    @Test fun `video hysteresis requires managed short buffering and a static content period`() {
        fun eligible(p: LoadControl.Parameters, explicit: Boolean = false,
            reserve: YlAdaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY) =
            YlAdaptiveLoadControl(profile, adaptiveVodReserve = reserve, explicitMinBuffer = explicit)
                .managedStaticVod(p.timeline, p.mediaPeriodId)
        val vod = parameters(0, 1f)
        assertTrue(eligible(vod))
        assertFalse(eligible(vod, explicit = true))
        assertFalse(eligible(vod, reserve = YlAdaptiveVodReserve.PLATFORM_RETRY))
        assertFalse(eligible(vod, reserve = YlAdaptiveVodReserve.SWITCH))
        assertFalse(eligible(vod, reserve = YlAdaptiveVodReserve.NONE))
        assertFalse(eligible(parameters(0, 1f, ad = true)))
        assertFalse(eligible(parameters(0, 1f, unknown = true)))
        assertFalse(eligible(parameters(0, 1f, live = true)))
        assertFalse(eligible(parameters(0, 1f, dynamic = true)))
        assertFalse(eligible(parameters(0, 1f, placeholder = true)))
    }

    @Test fun `only managed adaptive HLS VOD on the legacy Mi TV keeps its prepared renderer mode`() {
        val tv = YlAndroidDeviceProfile(YlDeviceSignals(null, 128, false, 28),
            YlDeviceTier.CONSTRAINED, 1920, 1080, 60.0, isTelevision = true)
        val vod = parameters(0, 1f).timeline
        fun keep(timeline: Timeline = vod, profile: YlAndroidDeviceProfile = tv,
                 model: String = "MiTV-MTTP0", hls: Boolean = true, variants: Int = 2,
                 reserve: YlAdaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY) =
            keepPreparedHlsRenderers(profile, model, hls, reserve, variants, timeline)

        assertTrue(keep())
        assertFalse(keep(hls = false))
        assertFalse(keep(variants = 1))
        assertFalse(keep(model = "other"))
        assertFalse(keep(profile = tv.copy(isTelevision = false)))
        assertFalse(keep(profile = tv.copy(signals = tv.signals.copy(apiLevel = 29))))
        assertFalse(keep(reserve = YlAdaptiveVodReserve.NONE))
        assertFalse(keep(reserve = YlAdaptiveVodReserve.SWITCH))
        assertFalse(keep(reserve = YlAdaptiveVodReserve.PLATFORM_RETRY))
        assertFalse(keep(Timeline.EMPTY))
        assertFalse(keep(parameters(0, 1f, live = true).timeline))
        assertFalse(keep(parameters(0, 1f, dynamic = true).timeline))
        assertFalse(keep(parameters(0, 1f, placeholder = true).timeline))
    }

    @Test fun `short HLS transfers can lift a cold estimate only for normal speed static VOD`() {
        val shared = mock(DefaultBandwidthMeter::class.java)
        val vod = mock(DefaultBandwidthMeter::class.java)
        `when`(shared.bitrateEstimate).thenReturn(900_000L)
        `when`(vod.bitrateEstimate).thenReturn(2_400_000L)
        var now = 0L
        val startup = YlHlsStartupBandwidth(vod) { now }
        val meter = YlStaticVodMeter(shared, vod, startup = startup)
        meter.update(parameters(0, 1f).timeline)
        fun sample(ms: Int, bytes: Long) = startup.onBandwidthSample(ms, bytes, 2_400_000L)
        startup.onBandwidthSample(0, 0, 1_000_000L)
        sample(0, 0)
        repeat(10) { sample(1, 8_000) }
        sample(25, 23_935)
        sample(41, 23_751)
        assertEquals(2_400_000L, meter.bitrateEstimate)
        sample(34, 33_734)
        assertEquals(7_659_200L, meter.bitrateEstimate)
        meter.playbackSpeed = 1.25f
        assertEquals(2_400_000L, meter.bitrateEstimate)
        meter.playbackSpeed = 1f
        meter.update(parameters(0, 1f, live = true).timeline)
        assertEquals(900_000L, meter.bitrateEstimate)
        meter.update(parameters(0, 1f).timeline)
        `when`(vod.bitrateEstimate).thenReturn(800_000L)
        assertEquals(800_000L, meter.bitrateEstimate)
        `when`(vod.bitrateEstimate).thenReturn(2_400_000L)
        now += 3_000
        assertEquals(2_400_000L, meter.bitrateEstimate)
    }

    @Test fun `slow or isolated samples never lift the initial HLS estimate`() {
        val initial = 2_400_000L
        val meter = YlHlsStartupBandwidth(mock(DefaultBandwidthMeter::class.java)) { 0L }
        repeat(4) { meter.onBandwidthSample(200, 32_768, initial) }
        assertEquals(initial, meter.estimate(initial))
        meter.onBandwidthSample(10, 32_768, initial)
        assertEquals(initial, meter.estimate(initial))
        meter.onBandwidthSample(30, 32_768, initial)
        assertTrue(meter.estimate(initial) > initial)
        meter.onBandwidthSample(200, 32_768, initial)
        assertEquals(initial, meter.estimate(initial))
    }

    @Test fun `HLS startup hands control back permanently on estimator update or reset`() {
        val initial = 2_400_000L
        for (end in listOf(Triple(0, 0L, initial), Triple(1_910, 1L, initial),
            Triple(10, 416 * 1024L, initial), Triple(10, 1L, 800_000L))) {
            val meter = YlHlsStartupBandwidth(mock(DefaultBandwidthMeter::class.java)) { 0L }
            repeat(3) { meter.onBandwidthSample(30, 32_768, initial) }
            assertTrue(meter.estimate(initial) > initial)
            meter.onBandwidthSample(end.first, end.second, end.third)
            repeat(4) { meter.onBandwidthSample(30, 32_768, initial) }
            assertEquals(initial, meter.estimate(initial))
        }
    }

    @Test fun `automatic HLS uses the local estimate only for confirmed static windows`() {
        val shared = mock(DefaultBandwidthMeter::class.java)
        val vod = mock(DefaultBandwidthMeter::class.java)
        `when`(shared.bitrateEstimate).thenReturn(3_000_000L)
        `when`(vod.bitrateEstimate).thenReturn(310_000L)
        val meter = YlStaticVodMeter(shared, vod)
        assertEquals(3_000_000L, meter.bitrateEstimate)
        for (other in listOf(
            Timeline.EMPTY,
            parameters(0, 1f, placeholder = true).timeline,
            parameters(0, 1f, live = true).timeline,
            parameters(0, 1f, dynamic = true).timeline,
        )) {
            meter.update(parameters(0, 1f).timeline)
            assertEquals(310_000L, meter.bitrateEstimate)
            assertEquals(310_000L, meter.estimate(999L))
            meter.update(other)
            assertEquals(3_000_000L, meter.bitrateEstimate)
            assertEquals(999L, meter.estimate(999L))
        }
    }

    @Test fun `TV DASH uses recent transfers at normal speed after confirming static VOD`() {
        val shared = mock(DefaultBandwidthMeter::class.java)
        val recent = mock(DefaultBandwidthMeter::class.java)
        `when`(shared.bitrateEstimate).thenReturn(3_000_000L)
        `when`(recent.bitrateEstimate).thenReturn(310_000L)
        val meter = YlStaticVodMeter(shared, recent, dash = true)
        assertEquals(3_000_000L, meter.bitrateEstimate)
        meter.update(parameters(0, 1f).timeline)
        assertEquals(310_000L, meter.bitrateEstimate)
        assertEquals(310_000L, meter.estimate(3_000_000L))
        meter.playbackSpeed = 1.25f
        assertEquals(310_000L, meter.bitrateEstimate)
        meter.update(parameters(0, 1f, live = true).timeline)
        assertEquals(3_000_000L, meter.bitrateEstimate)
        meter.update(parameters(0, 1f).timeline)
        meter.playbackSpeed = 1f
        assertEquals(310_000L, meter.bitrateEstimate)
        meter.playbackSpeed = 0.75f
        assertEquals(3_000_000L, meter.bitrateEstimate)
    }

    @Test fun `accelerated TV retries use headroom only for managed adaptive VOD within the byte limit`() {
        val profile = YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE)
        val control = YlAdaptiveLoadControl(profile, adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY,
            fastRetryHeadroom = true)
        val video = videoSelection()
        control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
        fun load(ms: Long, speed: Float) = control.shouldContinueLoading(parameters(ms, speed))
        assertFalse(load(7_000, 1f))
        assertTrue(load(13_999, 1.25f))
        assertFalse(load(14_000, 1.25f))
        assertFalse(load(14_000, 2f))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1.25f, live = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1.25f, dynamic = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1.25f, ad = true)))
        val allocator = control.getAllocator(PlayerId.UNSET)
        val allocation = allocator.allocate()
        try { assertFalse(load(7_000, 1.25f)) } finally { allocator.release(allocation) }
        `when`(video.length()).thenReturn(1)
        control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
        assertFalse(load(6_250, 1.25f))
        // The existing fixed switch allowance is 5 s + 2 s, independent of retry headroom.
        for (headroom in listOf(false, true)) {
            assertTrue(shouldContinueLoading(6_999, 0, profile, 1.25f, YlAdaptiveVodReserve.SWITCH, headroom))
            assertFalse(shouldContinueLoading(7_000, 0, profile, 1.25f, YlAdaptiveVodReserve.SWITCH, headroom))
        }
    }

    @Test fun `auto detected HLS only reads ahead after the timeline confirms adaptive VOD`() {
        val source = YlPlaybackPolicy.classifySource("network", false, "automatic", "https://example.invalid/v.M3U8?q=1")
        val low = YlBufferRequest.automatic().copy(mode = "lowLatency")
        val reserve = adaptiveVodReserve(source, AndroidStreamIntent.AUTOMATIC, false, low, false, false)
        val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, 24 * 1024 * 1024),
            adaptiveVodReserve = reserve)
        val selection = videoSelection()
        control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(selection))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, unknown = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, placeholder = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, dynamic = true)))
        assertTrue(control.shouldContinueLoading(parameters(9_999, 1f)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, live = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, ad = true)))
        `when`(selection.length()).thenReturn(1)
        control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(selection))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f)))
    }

    @Test fun `automatic HLS keeps explicit limits and unrelated sources unchanged`() {
        val low = YlBufferRequest.automatic().copy(mode = "lowLatency")
        fun reserve(source: YlSourceClass = YlSourceClass.HLS_LIVE,
                    intent: AndroidStreamIntent = AndroidStreamIntent.AUTOMATIC,
                    dash: Boolean = false, buffer: YlBufferRequest = low,
                    managed: Boolean = false, drm: Boolean = false) =
            adaptiveVodReserve(source, intent, dash, buffer, managed, drm)
        assertEquals(YlAdaptiveVodReserve.PLATFORM_RETRY, reserve())
        assertEquals(YlAdaptiveVodReserve.MANAGED_RETRY, reserve(managed = true))
        assertEquals(YlAdaptiveVodReserve.MANAGED_RETRY, reserve(intent = AndroidStreamIntent.ON_DEMAND, managed = true))
        assertEquals(YlAdaptiveVodReserve.SWITCH, reserve(intent = AndroidStreamIntent.ON_DEMAND,
            buffer = low.copy(maxBufferMs = 3_000), managed = true))
        assertEquals(YlAdaptiveVodReserve.SWITCH, reserve(intent = AndroidStreamIntent.ON_DEMAND, managed = true, drm = true))
        assertEquals(YlAdaptiveVodReserve.NONE, reserve(intent = AndroidStreamIntent.LIVE, managed = true))
        assertEquals(YlAdaptiveVodReserve.NONE, reserve(intent = AndroidStreamIntent.LIVE))
        assertEquals(YlAdaptiveVodReserve.NONE, reserve(drm = true))
        assertEquals(YlAdaptiveVodReserve.NONE, reserve(buffer = low.copy(maxBufferMs = 3_000)))
        assertEquals(YlAdaptiveVodReserve.NONE, reserve(buffer = YlBufferRequest.automatic()))
        assertEquals(YlAdaptiveVodReserve.NONE, reserve(YlSourceClass.LOCAL))
        assertEquals(YlAdaptiveVodReserve.NONE, reserve(YlSourceClass.NETWORK_VOD))
        assertEquals(YlAdaptiveVodReserve.NONE, reserve(YlSourceClass.HTTP_FLV_LIVE))
        assertEquals(YlAdaptiveVodReserve.PLATFORM_RETRY, reserve(YlSourceClass.NETWORK_VOD, dash = true))
        assertEquals(YlAdaptiveVodReserve.NONE, reserve(YlSourceClass.NETWORK_VOD, dash = true, drm = true))
        assertEquals(YlAdaptiveVodReserve.SWITCH, reserve(intent = AndroidStreamIntent.ON_DEMAND, drm = true))
    }

    @Test fun `managed adaptive VOD covers fast playback during retries without increasing the byte budget`() {
        val low = YlBufferRequest.automatic().copy(mode = "lowLatency")
        val profile = YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE)
        for (dash in listOf(false, true)) {
            val source = if (dash) YlSourceClass.NETWORK_VOD else YlSourceClass.HLS_LIVE
            val reserve = adaptiveVodReserve(source, AndroidStreamIntent.AUTOMATIC, dash, low, true, false)
            val control = YlAdaptiveLoadControl(profile, adaptiveVodReserve = reserve)
            val video = videoSelection()
            control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
            fun loading(ms: Long, speed: Float) = control.shouldContinueLoading(parameters(ms, speed))
            assertTrue(loading(6_999, 1f))
            assertFalse(loading(7_000, 1f))
            assertTrue(loading(11_999, 1.25f))
            assertFalse(loading(12_000, 1.25f))
            assertTrue(loading(13_999, 1.5f))
            assertFalse(loading(14_000, 4f))
            assertFalse(loading(7_000, 1f))
            assertFalse(control.shouldContinueLoading(parameters(5_000, 1.25f, live = true)))
            assertFalse(control.shouldContinueLoading(parameters(5_000, 1.25f, dynamic = true)))
            assertFalse(control.shouldContinueLoading(parameters(5_000, 1.25f, ad = true)))
            val allocator = control.getAllocator(PlayerId.UNSET)
            val allocation = allocator.allocate()
            try {
                assertFalse(loading(7_000, 1.25f))
            } finally { allocator.release(allocation) }
            `when`(video.length()).thenReturn(1)
            control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
            assertFalse(loading(6_250, 1.25f))
        }
    }

    @Test fun `managed VOD keeps recovery headroom when a cap leaves only the lowest rendition`() {
        val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
            adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY)
        val video = videoSelection()
        fun select(count: Int, index: Int = 0) {
            `when`(video.length()).thenReturn(count)
            `when`(video.getIndexInTrackGroup(0)).thenReturn(index)
            control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
        }
        fun loading(ms: Long) = control.shouldContinueLoading(parameters(ms, 1f))
        select(2)
        assertFalse(loading(7_000))
        select(1)
        assertTrue(loading(5_000))
        assertTrue(loading(9_999))
        assertFalse(loading(10_000))
        // Reading ahead into a new Period must retain the same protection.
        select(1)
        assertTrue(loading(7_000))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, live = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, ad = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, dynamic = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, unknown = true)))
        assertFalse(control.shouldContinueLoading(parameters(6_250, 1.25f)))
        val allocator = control.getAllocator(PlayerId.UNSET)
        val allocation = allocator.allocate()
        try {
            assertFalse(loading(5_000))
        } finally { allocator.release(allocation) }
        select(1, 1)
        assertFalse(loading(5_000))
        select(1)
        select(2)
        assertTrue(loading(6_999))
        assertFalse(loading(7_000))
        select(1)
        control.onStopped(PlayerId.UNSET)
        assertFalse(loading(5_000))
    }

    @Test fun `lowest tier protection requires a known ladder and default managed buffering`() {
        val video = videoSelection()
        val low = video.trackGroup.getFormat(0)
        val high = video.trackGroup.getFormat(1)
        `when`(video.length()).thenReturn(1)
        fun loading(group: TrackGroup, index: Int = 0, explicit: Boolean = false,
                    reserve: YlAdaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY): Boolean {
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = reserve, explicitMinBuffer = explicit)
            `when`(video.trackGroup).thenReturn(group)
            `when`(video.getIndexInTrackGroup(0)).thenReturn(index)
            control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
            return control.shouldContinueLoading(parameters(5_000, 1f))
        }
        mockStatic(android.text.TextUtils::class.java).use {
            val reversed = TrackGroup("video", high, low)
            assertTrue(loading(reversed, 1))
            assertFalse(loading(reversed))
            assertFalse(loading(TrackGroup("video", low)))
            assertFalse(loading(TrackGroup("video", low, low)))
            val unknown = low.buildUpon().setAverageBitrate(Format.NO_VALUE).build()
            assertFalse(loading(TrackGroup("video", unknown, high)))
            assertFalse(loading(TrackGroup("video", low, unknown)))
            assertFalse(loading(reversed, 1, explicit = true))
            assertFalse(loading(reversed, 1, reserve = YlAdaptiveVodReserve.PLATFORM_RETRY))
            assertFalse(loading(reversed, 1, reserve = YlAdaptiveVodReserve.SWITCH))
        }
    }

    @Test fun `platform retries retain playout headroom at fast speeds within the byte budget`() {
        val short = YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE)
        val control = YlAdaptiveLoadControl(short, adaptiveVodReserve = YlAdaptiveVodReserve.PLATFORM_RETRY)
        control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(videoSelection()))
        assertTrue(control.shouldContinueLoading(parameters(9_999, 1f)))
        assertFalse(control.shouldContinueLoading(parameters(10_000, 1f)))
        assertTrue(control.shouldContinueLoading(parameters(14_999, 1.25f)))
        assertFalse(control.shouldContinueLoading(parameters(15_000, 1.25f)))
        assertTrue(control.shouldContinueLoading(parameters(19_999, 1.5f)))
        assertFalse(control.shouldContinueLoading(parameters(20_000, 1.5f)))
        assertTrue(control.shouldContinueLoading(parameters(19_999, 2f)))
        assertFalse(control.shouldContinueLoading(parameters(20_000, 4f)))
        assertFalse(control.shouldContinueLoading(parameters(10_000, 0.5f)))
        assertFalse(control.shouldContinueLoading(parameters(10_000, 1f)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1.25f, live = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1.25f, ad = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, live = true)))
        assertFalse(control.shouldContinueLoading(parameters(5_000, 1f, dynamic = true)))
        assertTrue(control.shouldStartPlayback(parameters(1_000, 1f)))
        val allocator = control.getAllocator(PlayerId.UNSET)
        val allocation = allocator.allocate()
        try {
            assertFalse(control.shouldContinueLoading(parameters(7_000, 1f)))
            assertFalse(control.shouldContinueLoading(parameters(7_000, 1.25f)))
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

    @Test fun `lowest rendition waits for recovery headroom across DASH lookahead after a queue reset`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY)
            val video = videoSelection()
            `when`(video.getIndexInTrackGroup(0)).thenReturn(0)
            fun switchDown() {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(1_000L)
                for (count in listOf(2, 1)) {
                    `when`(video.length()).thenReturn(count)
                    control.onTracksSelected(parameters(0, 1f, positionUs = 200_000, rebuffering = false),
                        TrackGroupArray.EMPTY, arrayOf(video))
                }
            }
            switchDown()
            clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(1_260L)
            assertFalse(control.shouldStartPlayback(parameters(600, 1f, rebufferAt = 1_003)))
            assertFalse(control.shouldStartPlayback(parameters(1_200, 1f, rebufferAt = 1_003)))
            control.onTracksSelected(parameters(1_800, 1f, positionUs = -1_800_000, rebufferAt = 1_003),
                TrackGroupArray.EMPTY, arrayOf(video))
            clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(1_940L)
            assertFalse(control.shouldStartPlayback(parameters(3_999, 1f, rebufferAt = 1_003)))
            assertTrue(control.shouldStartPlayback(parameters(4_000, 1f, rebufferAt = 1_003)))
            switchDown()
            clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(2_003L)
            assertFalse(control.shouldStartPlayback(parameters(2_999, 1f, rebufferAt = 1_003)))
            assertTrue(control.shouldStartPlayback(parameters(3_000, 1f, rebufferAt = 1_003)))
            switchDown()
            clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(2_502L)
            assertFalse(control.shouldStartPlayback(parameters(1_100, 1f, rebufferAt = 1_003)))
            clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(2_503L)
            assertTrue(control.shouldStartPlayback(parameters(1_100, 1f, rebufferAt = 1_003)))
            // A later underrun has the normal recovery target, even if no
            // intervening readiness callback consumed the switch marker.
            switchDown()
            clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(1_300L)
            assertTrue(control.shouldStartPlayback(parameters(2_000, 1f, rebufferAt = 1_101)))
            switchDown()
            val allocator = control.getAllocator(PlayerId.UNSET)
            val segment = allocator.allocate()
            try {
                assertFalse(control.shouldStartPlayback(parameters(0, 1f, rebufferAt = 1_003)))
                assertTrue(control.shouldStartPlayback(parameters(200, 1f, rebufferAt = 1_003)))
            } finally { allocator.release(segment) }
        }
    }

    @Test fun `lowest rendition guards actual underruns but not startup seeks or manual pauses`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY)
            val video = videoSelection()
            `when`(video.getIndexInTrackGroup(0)).thenReturn(0)
            `when`(video.length()).thenReturn(1)
            control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
            clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(2_000L)
            assertFalse(control.shouldStartPlayback(parameters(1_999, 1f, rebufferAt = 1_000)))
            assertTrue(control.shouldStartPlayback(parameters(2_000, 1f, rebufferAt = 1_000)))
            assertTrue(control.shouldStartPlayback(parameters(1_000, 1f, rebuffering = false)))
            assertTrue(control.shouldStartPlayback(parameters(1_000, 1f, playWhenReady = false, rebufferAt = 1_000)))
            assertTrue(control.shouldStartPlayback(parameters(1_000, 1f, live = true, rebufferAt = 1_000)))
            assertTrue(control.shouldStartPlayback(parameters(1_000, 1f, ad = true, rebufferAt = 1_000)))
            assertTrue(control.shouldStartPlayback(parameters(1_250, 1.25f, rebufferAt = 1_000)))
        }
    }

    @Test fun `a depleted lowest tier with enough playable media stops waiting after a retry window`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY)
            val video = videoSelection()
            `when`(video.length()).thenReturn(1)
            `when`(video.getIndexInTrackGroup(0)).thenReturn(0)
            control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
            fun ready(elapsed: Long, buffered: Long): Boolean {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(1_000L + elapsed)
                return control.shouldStartPlayback(parameters(buffered, 1f, rebufferAt = 1_000L))
            }
            assertFalse(ready(1_999, 1_999))
            assertFalse(ready(2_000, 1_499))
            assertTrue(ready(2_000, 1_500))
            assertFalse(ready(2_999, 1_499))
            assertTrue(ready(3_000, 1_000))
            assertFalse(ready(3_001, 999))
        }
    }

    @Test fun `slow lowest tier recovery spends less time waiting for the last second of reserve`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY)
            val video = videoSelection()
            `when`(video.length()).thenReturn(1)
            `when`(video.getIndexInTrackGroup(0)).thenReturn(0)
            control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
            var stallStart = 1_000L
            fun ready(elapsed: Long, buffered: Long): Boolean {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(stallStart + elapsed)
                return control.shouldStartPlayback(parameters(buffered, 1f, rebufferAt = stallStart))
            }
            fun refill() {
                control.shouldContinueLoading(parameters(5_000, 1f, rebuffering = false))
                control.onTracksSelected(parameters(1_200, 1f, positionUs = -1_200_000, rebuffering = false),
                    TrackGroupArray.EMPTY, arrayOf(video))
                stallStart += 10_000L
            }
            // Slow trickle after the cap: never enough headroom to relax.
            control.shouldContinueLoading(parameters(4_999, 1f, rebuffering = false))
            assertFalse(ready(2_999, 1_000))
            assertTrue(ready(3_000, 1_000))
            refill()
            assertFalse(ready(1_500, 1_999))
            assertFalse(ready(1_750, 1_499))
            assertTrue(ready(1_750, 1_500))
            // A second underrun must not inherit headroom already consumed.
            stallStart += 5_000L
            assertFalse(ready(2_500, 1_000))
            assertTrue(ready(3_000, 1_000))
            refill()
            assertFalse(ready(1_999, 1_000))
            assertTrue(ready(2_000, 1_000))
            refill()
            assertFalse(ready(3_000, 999))
            assertTrue(ready(3_010, 1_000))
            refill()
            assertTrue(control.shouldStartPlayback(parameters(1_000, 1f, rebuffering = false)))
            assertFalse(ready(2_500, 1_000))
            assertTrue(ready(3_000, 1_000))
            refill()
            control.onStopped(PlayerId.UNSET)
            control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
            assertFalse(ready(2_500, 1_000))
        }
    }

    @Test fun `TV first slow depleted refill rebuilds once without delaying fast delivery or DASH lookahead`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true)
            val video = videoSelection()
            `when`(video.length()).thenReturn(1)
            `when`(video.getIndexInTrackGroup(0)).thenReturn(0)
            fun at(ms: Long) {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(ms)
            }
            fun drain(start: Long = 4_000) {
                at(start - 3_000)
                control.shouldContinueLoading(parameters(2_800, 1f, rebuffering = false))
                at(start)
                control.shouldContinueLoading(parameters(50, 1f, rebuffering = false))
            }
            fun first() {
                control.onStopped(PlayerId.UNSET)
                control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
                drain()
            }
            fun ready(elapsed: Long, buffer: Long, last: Int = 0, start: Long = 4_000): Boolean {
                at(start + elapsed)
                return control.shouldStartPlayback(parameters(buffer, 1f, rebufferAt = start, lastPeriod = last))
            }
            first()
            assertFalse(ready(3_000, 1_531))
            assertFalse(ready(5_000, 3_177))
            assertFalse(ready(5_999, 3_750))
            assertTrue(ready(6_000, 3_750))
            drain(14_000)
            assertTrue(ready(2_100, 2_100, start = 14_000))
            first()
            assertTrue(ready(4_500, 5_000))
            first()
            // Without a prior full queue the normal first refill still
            // requires three seconds of media after two seconds of waiting.
            assertFalse(ready(2_000, 2_500))
            assertTrue(ready(2_000, 3_000))
            first()
            assertTrue(ready(3_000, 2_000, last = 2))
        }
    }

    @Test fun `TV repeat underrun waits for new playout but stays bounded and respects memory pressure`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true)
            val video = videoSelection()
            `when`(video.length()).thenReturn(1)
            `when`(video.getIndexInTrackGroup(0)).thenReturn(0)
            fun at(ms: Long) {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(ms)
            }
            fun drain() {
                control.onStopped(PlayerId.UNSET)
                control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
                at(3_000)
                assertTrue(control.shouldStartPlayback(parameters(2_000, 1f, rebufferAt = 1_000)))
                control.shouldContinueLoading(parameters(2_000, 1f, rebuffering = false))
                at(5_500)
                control.shouldContinueLoading(parameters(50, 1f, rebuffering = false))
            }
            fun ready(elapsed: Long, ms: Long, last: Int = 0): Boolean {
                at(5_500 + elapsed)
                return control.shouldStartPlayback(parameters(ms, 1f, rebufferAt = 5_500, lastPeriod = last))
            }
            drain()
            assertFalse(ready(1_500, 1_146))
            assertFalse(ready(3_000, 1_146))
            assertFalse(ready(3_999, 1_146))
            assertTrue(ready(4_000, 1_146))
            drain()
            assertFalse(ready(2_050, 1_600))
            assertTrue(ready(2_100, 2_000))
            drain()
            assertTrue(ready(3_000, 1_146, last = 2))
            drain()
            val allocator = control.getAllocator(PlayerId.UNSET)
            val allocation = allocator.allocate()
            try {
                assertTrue(ready(2_000, 500))
            } finally {
                allocator.release(allocation)
            }
        }
    }

    @Test fun `time alone must not restart a depleted queue while delivery is stalled`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY)
            val video = videoSelection()
            `when`(video.length()).thenReturn(1)
            `when`(video.getIndexInTrackGroup(0)).thenReturn(0)
            fun at(ms: Long) {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(ms)
            }
            fun drain() {
                control.onStopped(PlayerId.UNSET)
                control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
                at(0)
                control.shouldContinueLoading(parameters(5_000, 1f, rebuffering = false))
                at(1_000)
                control.shouldContinueLoading(parameters(2_700, 1f, rebuffering = false))
                at(3_000)
                control.shouldContinueLoading(parameters(50, 1f, rebuffering = false))
            }
            fun ready(elapsed: Long, ms: Long, start: Long = 3_000): Boolean {
                at(start + elapsed)
                return control.shouldStartPlayback(parameters(ms, 1f, rebufferAt = start))
            }
            drain()
            assertFalse(ready(1_400, 1_382))
            assertFalse(ready(2_150, 1_382))
            assertFalse(ready(3_000, 1_382))
            assertTrue(ready(3_100, 1_640)) // delivery resumed
            drain()
            assertFalse(ready(1_400, 1_382))
            assertFalse(ready(3_999, 1_382))
            assertTrue(ready(4_000, 1_382)) // bounded from the stall, not the last poll
            drain()
            assertFalse(ready(1_400, 1_382))
            assertTrue(ready(2_150, 1_382, start = 6_000)) // different stall
            drain()
            assertFalse(ready(1_400, 1_382))
            assertTrue(ready(2_150, 1_400))
            drain()
            assertFalse(ready(1_400, 1_382))
            assertTrue(ready(2_150, 2_000))
        }
    }

    @Test fun `sustained lowest tier depletion earns one bounded refill across the stall`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY)
            val video = videoSelection()
            `when`(video.length()).thenReturn(1)
            `when`(video.getIndexInTrackGroup(0)).thenReturn(0)
            control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
            fun at(ms: Long) {
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(ms)
            }
            fun drain() {
                at(1_000)
                control.shouldContinueLoading(parameters(2_800, 1f, rebuffering = false))
                at(3_000)
                control.shouldContinueLoading(parameters(50, 1f, rebuffering = false))
                control.shouldContinueLoading(parameters(500, 1f, rebufferAt = 3_000))
            }
            fun ready(elapsed: Long, buffer: Long): Boolean {
                at(3_000 + elapsed)
                return control.shouldStartPlayback(parameters(buffer, 1f, rebufferAt = 3_000))
            }
            drain()
            assertFalse(ready(2_000, 1_650))
            assertFalse(ready(2_499, 2_500))
            assertTrue(ready(2_500, 2_500))
            // Without reaching normal again a second starvation must not
            // restart the extended reserve.
            drain()
            assertTrue(ready(2_000, 1_500))
            control.onStopped(PlayerId.UNSET)
            control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
            drain()
            assertFalse(ready(2_999, 2_000))
            assertTrue(ready(3_000, 2_000))
            control.onStopped(PlayerId.UNSET)
            control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
            drain()
            assertFalse(ready(3_499, 1_500))
            assertFalse(ready(3_500, 999))
            assertTrue(ready(3_500, 1_000))
            control.shouldContinueLoading(parameters(5_000, 1f, rebuffering = false))
            drain()
            assertFalse(ready(2_000, 1_000))
            assertFalse(ready(2_249, 1_250))
            assertTrue(ready(2_250, 1_250))
            drain()
            assertTrue(ready(900, 2_050))
            drain()
            control.shouldContinueLoading(parameters(3_000, 1f, rebuffering = false))
            assertTrue(ready(2_000, 1_650))
            drain()
            control.shouldContinueLoading(parameters(100, 1f, rebuffering = false, playWhenReady = false))
            assertTrue(ready(2_000, 1_650))
        }
    }

    @Test fun `only uninterrupted normal speed lowest tier playback earns early recovery`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(3_500L)
            val video = videoSelection()
            `when`(video.getIndexInTrackGroup(0)).thenReturn(0)
            val profile = YlBufferProfile(1_000, 5_000, C.DEFAULT_BUFFER_SEGMENT_SIZE)
            fun resumesAfter(sample: LoadControl.Parameters, leaveLow: Boolean = false): Boolean {
                val control = YlAdaptiveLoadControl(profile, adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY)
                fun select(count: Int) {
                    `when`(video.length()).thenReturn(count)
                    control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
                }
                select(1)
                control.shouldContinueLoading(sample)
                if (leaveLow) {
                    select(2)
                    select(1)
                }
                return control.shouldStartPlayback(parameters(1_000, 1f, rebufferAt = 1_000))
            }
            val full = parameters(5_000, 1f, rebuffering = false)
            assertTrue(resumesAfter(full))
            assertFalse(resumesAfter(full, leaveLow = true))
            assertFalse(resumesAfter(parameters(5_000, 1f, rebuffering = true)))
            assertFalse(resumesAfter(parameters(5_000, 1f, rebuffering = false, playWhenReady = false)))
            assertFalse(resumesAfter(parameters(5_000, 1.25f, rebuffering = false)))
            assertFalse(resumesAfter(parameters(5_000, 1f, rebuffering = false, live = true)))
        }
    }

    @Test fun `fast refill after changing between adaptive and fixed high video can resume once`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val control = YlAdaptiveLoadControl(profile, adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY)
            val video = videoSelection()
            `when`(video.getIndexInTrackGroup(0)).thenReturn(1)
            control.onTracksSelected(parameters(0, 1f), TrackGroupArray.EMPTY, arrayOf(video))
            for (count in listOf(1, 2)) {
                `when`(video.length()).thenReturn(count)
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(1_000L)
                control.onTracksSelected(parameters(0, 1f, positionUs = 250_000, rebuffering = false),
                    TrackGroupArray.EMPTY, arrayOf(video))
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(1_400L)
                assertFalse(control.shouldStartPlayback(parameters(499, 1f, rebufferAt = 1_003)))
                assertTrue(control.shouldStartPlayback(parameters(500, 1f, rebufferAt = 1_003)))
                assertFalse(control.shouldStartPlayback(parameters(600, 1f, rebufferAt = 1_080)))
            }
        }
    }

    @Test fun `slow refill and late or unrelated underruns at the higher tier keep the normal buffer target`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val video = videoSelection()
            `when`(video.getIndexInTrackGroup(0)).thenReturn(1)
            fun switched(): YlAdaptiveLoadControl {
                val control = YlAdaptiveLoadControl(profile, adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY)
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(1_000L)
                for (count in listOf(2, 1)) {
                    `when`(video.length()).thenReturn(count)
                    control.onTracksSelected(parameters(0, 1f, positionUs = 200_000, rebuffering = false),
                        TrackGroupArray.EMPTY, arrayOf(video))
                }
                return control
            }
            val slow = switched()
            clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(1_450L)
            assertFalse(slow.shouldStartPlayback(parameters(550, 1f, rebufferAt = 1_003)))
            clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(1_501L)
            assertFalse(slow.shouldStartPlayback(parameters(900, 1f, rebufferAt = 1_003)))
            assertTrue(slow.shouldStartPlayback(parameters(2_000, 1f, rebufferAt = 1_003)))
            for (other in listOf(
                parameters(900, 1f, rebufferAt = 1_101),
                parameters(900, 1f, rebufferAt = 999),
                parameters(900, 1f, rebufferAt = 1_003, rebuffering = false),
                parameters(900, 1f, rebufferAt = 1_003, playWhenReady = false),
                parameters(900, 1.25f, rebufferAt = 1_003),
                parameters(900, 1f, rebufferAt = 1_003, live = true),
                parameters(900, 1f, rebufferAt = 1_003, ad = true),
            )) {
                val control = switched()
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(1_200L)
                assertFalse(control.shouldStartPlayback(other))
                assertFalse(control.shouldStartPlayback(parameters(900, 1f, rebufferAt = 1_003)))
            }
            val stopped = switched()
            stopped.onStopped(PlayerId.UNSET)
            assertFalse(stopped.shouldStartPlayback(parameters(900, 1f, rebufferAt = 1_000)))
        }
    }

    @Test fun `only a queue flush during managed low latency VOD can shorten buffering`() {
        mockStatic(android.os.SystemClock::class.java).use { clock ->
            val video = videoSelection()
            `when`(video.getIndexInTrackGroup(0)).thenReturn(1)
            val selection = parameters(0, 1f, positionUs = 200_000, rebuffering = false)
            fun resumes(p: LoadControl.Parameters = selection, explicit: Boolean = false,
                        reserve: YlAdaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY,
                        previous: Int? = 2): Boolean {
                val control = YlAdaptiveLoadControl(profile, adaptiveVodReserve = reserve, explicitMinBuffer = explicit)
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(1_000L)
                if (previous != null) {
                    `when`(video.length()).thenReturn(previous)
                    control.onTracksSelected(selection, TrackGroupArray.EMPTY, arrayOf(video))
                }
                `when`(video.length()).thenReturn(1)
                control.onTracksSelected(p, TrackGroupArray.EMPTY, arrayOf(video))
                clock.`when`<Long> { android.os.SystemClock.elapsedRealtime() }.thenReturn(1_250L)
                return control.shouldStartPlayback(parameters(700, 1f, rebufferAt = 1_005))
            }
            assertTrue(resumes())
            assertFalse(resumes(previous = null))
            assertFalse(resumes(previous = 1))
            assertFalse(resumes(explicit = true))
            assertFalse(resumes(reserve = YlAdaptiveVodReserve.PLATFORM_RETRY))
            assertFalse(resumes(reserve = YlAdaptiveVodReserve.SWITCH))
            assertFalse(resumes(reserve = YlAdaptiveVodReserve.NONE))
            assertFalse(resumes(parameters(0, 1f, rebuffering = false)))
            assertFalse(resumes(parameters(0, 1f, positionUs = -1, rebuffering = false)))
            assertFalse(resumes(parameters(500, 1f, positionUs = 1, rebuffering = false)))
            assertFalse(resumes(parameters(0, 1f, positionUs = 1, rebuffering = false, dynamic = true)))
            assertFalse(resumes(parameters(0, 1f, positionUs = 1)))
        }
    }

    private fun parameters(ms: Long, speed: Float, live: Boolean = false, dynamic: Boolean = false,
        unknown: Boolean = false, ad: Boolean = false, placeholder: Boolean = false,
        positionUs: Long = 0, rebuffering: Boolean = true, rebufferAt: Long = C.TIME_UNSET,
        playWhenReady: Boolean = true, lastPeriod: Int = 0): LoadControl.Parameters {
        val timeline = if (unknown) Timeline.EMPTY else mock(Timeline::class.java).also { timeline ->
            `when`(timeline.windowCount).thenReturn(1)
            `when`(timeline.getIndexOfPeriod("period")).thenReturn(0)
            `when`(timeline.getPeriod(eq(0), any(Timeline.Period::class.java), eq(false))).thenAnswer {
                (it.arguments[1] as Timeline.Period).apply { windowIndex = 0 }
            }
            `when`(timeline.getWindow(eq(0), any(Timeline.Window::class.java), eq(0L))).thenAnswer {
                (it.arguments[1] as Timeline.Window).apply {
                    lastPeriodIndex = lastPeriod
                    isDynamic = dynamic
                    isPlaceholder = placeholder
                    liveConfiguration = if (live) MediaItem.LiveConfiguration.Builder().build() else null
                }
            }
        }
        val id = if (ad) MediaPeriodId("period", 0, 0, 0L) else MediaPeriodId("period")
        return LoadControl.Parameters(PlayerId.UNSET, timeline, id, positionUs, ms * 1000, speed,
            playWhenReady, rebuffering, C.TIME_UNSET, rebufferAt)
    }
}
