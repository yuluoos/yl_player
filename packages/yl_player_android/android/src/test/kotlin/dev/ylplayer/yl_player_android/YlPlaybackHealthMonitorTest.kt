package dev.ylplayer.yl_player_android

import kotlin.test.Test
import kotlin.test.assertEquals

class YlPlaybackHealthMonitorTest {
    @Test
    fun `two unhealthy windows downgrade one step`() {
        val monitor = YlPlaybackHealthMonitor()

        assertEquals(YlRecoveryAction.None, monitor.record(unhealthyWindow(nowMs = 30_000)))
        assertEquals(
            YlRecoveryAction.DowngradeOneStep,
            monitor.record(unhealthyWindow(nowMs = 60_000)),
        )
    }

    @Test
    fun `sustained frame drops cannot terminate a fixed rendition`() {
        val monitor = YlPlaybackHealthMonitor()
        for (nowMs in listOf(30_000L, 60_000L, 90_000L, 120_000L)) {
            assertEquals(
                YlRecoveryAction.None,
                monitor.record(sample(nowMs, dropped = 2_000, canDowngrade = false)),
            )
        }
    }

    @Test
    fun `rebuffer statistics alone cannot declare a fixed rendition unsupported`() {
        val monitor = YlPlaybackHealthMonitor()
        for (nowMs in listOf(30_000L, 60_000L)) {
            assertEquals(
                YlRecoveryAction.None,
                monitor.record(sample(nowMs, rebuffers = 3, rebufferMs = 4_000, canDowngrade = false)),
            )
        }
    }

    @Test
    fun `downgrade cooldown is sixty seconds and never emits upgrade`() {
        val monitor = YlPlaybackHealthMonitor()
        monitor.record(unhealthyWindow(30_000))
        monitor.record(unhealthyWindow(60_000))

        assertEquals(YlRecoveryAction.None, monitor.record(unhealthyWindow(90_000)))
        assertEquals(
            YlRecoveryAction.DowngradeOneStep,
            monitor.record(unhealthyWindow(120_000)),
        )
        assertEquals(YlRecoveryAction.None, monitor.record(healthyWindow(150_000)))
    }

    @Test
    fun `drop ratio and rebuffer thresholds mark a window unhealthy`() {
        val ratioMonitor = YlPlaybackHealthMonitor()
        assertEquals(YlRecoveryAction.None, ratioMonitor.record(sample(30_000, dropped = 6, rendered = 100)))
        assertEquals(
            YlRecoveryAction.DowngradeOneStep,
            ratioMonitor.record(sample(60_000, dropped = 6, rendered = 100)),
        )

        val rebufferMonitor = YlPlaybackHealthMonitor()
        rebufferMonitor.record(sample(30_000, rebuffers = 2))
        assertEquals(
            YlRecoveryAction.LimitForRebuffer,
            rebufferMonitor.record(sample(60_000, rebufferMs = 3_001)),
        )
    }

    @Test fun `only consecutive stable output can release a rebuffer limit`() {
        val monitor = YlPlaybackHealthMonitor()
        fun stable(now: Long) = sample(now).copy(hasRebufferLimit = true, bufferedDurationMs = 2_000)
        assertEquals(YlRecoveryAction.None, monitor.record(stable(30_000)))
        monitor.discardObservation()
        assertEquals(YlRecoveryAction.None, monitor.record(stable(60_000)))
        assertEquals(YlRecoveryAction.None, monitor.record(stable(90_000).copy(renderedFrames = 0)))
        assertEquals(YlRecoveryAction.None, monitor.record(stable(120_000)))
        assertEquals(YlRecoveryAction.None, monitor.record(stable(150_000).copy(rebufferCount = 1)))
        assertEquals(YlRecoveryAction.None, monitor.record(stable(180_000)))
        assertEquals(YlRecoveryAction.ClearRebufferLimit, monitor.record(stable(210_000)))
        assertEquals(YlRecoveryAction.None, monitor.record(stable(240_000).copy(hasRebufferLimit = false)))
    }

    @Test fun `mixed pressure uses the persistent frame protection limit`() {
        val monitor = YlPlaybackHealthMonitor()
        monitor.record(unhealthyWindow(30_000))
        assertEquals(YlRecoveryAction.DowngradeOneStep, monitor.record(sample(60_000, rebuffers = 2)))
    }

    @Test
    fun `running low memory downgrades adaptive streams but keeps fixed streams alive`() {
        val adaptive = YlPlaybackHealthMonitor()
        assertEquals(
            YlRecoveryAction.LimitForMemory,
            adaptive.record(sample(1_000, memoryPressure = true)),
        )

        val fixed = YlPlaybackHealthMonitor()
        assertEquals(
            YlRecoveryAction.None,
            fixed.record(sample(1_000, memoryPressure = true, canDowngrade = false)),
        )
    }

    @Test
    fun `HLS catches up gently and resets speed inside target`() {
        val monitor = YlPlaybackHealthMonitor()
        assertEquals(
            YlRecoveryAction.SetCatchUpSpeed(1.03f),
            monitor.record(hlsSample(nowMs = 1_000, liveOffsetMs = 10_000)),
        )
        assertEquals(
            YlRecoveryAction.SetCatchUpSpeed(1f),
            monitor.record(hlsSample(nowMs = 2_000, liveOffsetMs = 7_000)),
        )
    }

    @Test
    fun `untimed HLS uses the published window for jumps but never for speed changes`() {
        val monitor = YlPlaybackHealthMonitor()
        val atLimit = hlsSample(1_000, 15_000).copy(liveOffsetMs = null)
        assertEquals(YlRecoveryAction.None, monitor.record(atLimit))
        val behind = atLimit.copy(nowMs = 2_000, hlsSeekBacklogMs = 15_001)
        assertEquals(YlRecoveryAction.None, monitor.record(behind.copy(canCatchUp = false)))
        assertEquals(YlRecoveryAction.SeekLiveEdge, monitor.record(behind))
        assertEquals(YlRecoveryAction.None, monitor.record(behind.copy(nowMs = 31_999)))
        assertEquals(YlRecoveryAction.SeekLiveEdge, monitor.record(behind.copy(nowMs = 32_000)))
    }

    @Test
    fun `HLS forced live edge recovery is rate limited`() {
        val monitor = YlPlaybackHealthMonitor()
        assertEquals(
            YlRecoveryAction.SeekLiveEdge,
            monitor.record(hlsSample(nowMs = 1_000, liveOffsetMs = 16_000)),
        )
        assertEquals(
            YlRecoveryAction.SetCatchUpSpeed(1.03f),
            monitor.record(hlsSample(nowMs = 20_000, liveOffsetMs = 16_000)),
        )
        assertEquals(
            YlRecoveryAction.SeekLiveEdge,
            monitor.record(hlsSample(nowMs = 31_000, liveOffsetMs = 16_000)),
        )
    }

    @Test
    fun `ineligible live catch-up still evaluates frame pressure`() {
        val monitor = YlPlaybackHealthMonitor()
        fun window(now: Long) = flvSample(3).copy(
            nowMs = now, elapsedMs = 30_000, canCatchUp = false, droppedFrames = 61,
        )
        assertEquals(YlRecoveryAction.None, monitor.record(window(30_000)))
        assertEquals(YlRecoveryAction.DowngradeOneStep, monitor.record(window(60_000)))
    }

    @Test
    fun `HTTP FLV severe backlog reconnects and then exhausts`() {
        val monitor = YlPlaybackHealthMonitor()
        assertEquals(
            YlRecoveryAction.ReconnectLiveHead,
            monitor.record(flvSample(reconnectCount = 0)),
        )
        assertEquals(
            YlRecoveryAction.Fail(stableError(YlPlaybackFailure.LIVE_RETRY_EXHAUSTED)),
            monitor.record(flvSample(reconnectCount = 3)),
        )
    }

    private fun unhealthyWindow(nowMs: Long) = sample(nowMs, dropped = 61)

    private fun healthyWindow(nowMs: Long) = sample(nowMs)

    private fun sample(
        nowMs: Long,
        dropped: Int = 0,
        rendered: Int = 900,
        rebuffers: Int = 0,
        rebufferMs: Long = 0,
        memoryPressure: Boolean = false,
        canDowngrade: Boolean = true,
    ) = YlHealthSample(
        nowMs = nowMs,
        elapsedMs = 30_000,
        droppedFrames = dropped,
        renderedFrames = rendered,
        rebufferCount = rebuffers,
        rebufferDurationMs = rebufferMs,
        memoryPressure = memoryPressure,
        canDowngrade = canDowngrade,
        canCatchUp = true,
        sourceClass = YlSourceClass.NETWORK_VOD,
        liveOffsetMs = null,
        hlsSeekBacklogMs = null,
        bufferedDurationMs = 0,
        targetLiveOffsetMs = 8_000,
        maxBufferMs = 15_000,
        reconnectCount = 0,
        maxRetries = 3,
    )

    private fun hlsSample(nowMs: Long, liveOffsetMs: Long) = sample(nowMs).copy(
        elapsedMs = 1_000,
        sourceClass = YlSourceClass.HLS_LIVE,
        liveOffsetMs = liveOffsetMs,
        hlsSeekBacklogMs = liveOffsetMs,
        targetLiveOffsetMs = 8_000,
        maxBufferMs = 12_000,
    )

    private fun flvSample(reconnectCount: Int) = sample(1_000).copy(
        elapsedMs = 1_000,
        sourceClass = YlSourceClass.HTTP_FLV_LIVE,
        bufferedDurationMs = 8_001,
        maxBufferMs = 5_000,
        reconnectCount = reconnectCount,
        maxRetries = 3,
    )
}
