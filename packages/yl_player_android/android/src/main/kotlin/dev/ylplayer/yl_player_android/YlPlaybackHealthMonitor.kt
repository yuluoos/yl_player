package dev.ylplayer.yl_player_android

internal data class YlHealthSample(
    val nowMs: Long,
    val elapsedMs: Long,
    val droppedFrames: Int,
    val renderedFrames: Int?,
    val rebufferCount: Int,
    val rebufferDurationMs: Long,
    val memoryPressure: Boolean,
    val canDowngrade: Boolean,
    val canCatchUp: Boolean,
    val sourceClass: YlSourceClass,
    val liveOffsetMs: Long?,
    val hlsSeekBacklogMs: Long?,
    val bufferedDurationMs: Long,
    val targetLiveOffsetMs: Long,
    val maxBufferMs: Int,
    val reconnectCount: Int,
    val maxRetries: Int,
    val hasRebufferLimit: Boolean = false,
)

internal sealed interface YlRecoveryAction {
    data object None : YlRecoveryAction
    data object DowngradeOneStep : YlRecoveryAction
    data object LimitForMemory : YlRecoveryAction
    data object LimitForRebuffer : YlRecoveryAction
    data object ClearRebufferLimit : YlRecoveryAction
    data object SeekLiveEdge : YlRecoveryAction
    data object ReconnectLiveHead : YlRecoveryAction
    data class SetCatchUpSpeed(val speed: Float) : YlRecoveryAction
    data class Fail(val error: YlStableError) : YlRecoveryAction
}

internal class YlPlaybackHealthMonitor {
    private var consecutiveUnhealthyWindows = 0
    private var sawFramePressure = false
    private var stableWindows = 0
    private var lastDowngradeMs: Long? = null
    private var lastLiveEdgeSeekMs: Long? = null

    fun reset() {
        discardObservation()
        lastDowngradeMs = null
        lastLiveEdgeSeekMs = null
    }

    /** Pause discards the observation streak but never bypasses recovery cooldowns. */
    fun discardObservation() {
        consecutiveUnhealthyWindows = 0
        sawFramePressure = false
        stableWindows = 0
    }

    fun onLiveEdgeSeek(nowMs: Long) {
        lastLiveEdgeSeekMs = nowMs
    }

    fun record(sample: YlHealthSample): YlRecoveryAction {
        if (sample.memoryPressure) {
            discardObservation()
            return downgradeIfAvailable(sample, YlRecoveryAction.LimitForMemory)
        }

        // Only an eligible recovery may consume the HLS seek cooldown or
        // fail an FLV session for exhausted reconnects. Still assess frame health.
        if (
            sample.canCatchUp && sample.sourceClass == YlSourceClass.HTTP_FLV_LIVE &&
            sample.bufferedDurationMs > sample.maxBufferMs + LIVE_RECOVERY_MARGIN_MS
        ) {
            return if (sample.reconnectCount >= sample.maxRetries) {
                YlRecoveryAction.Fail(stableError(YlPlaybackFailure.LIVE_RETRY_EXHAUSTED))
            } else {
                YlRecoveryAction.ReconnectLiveHead
            }
        }

        val healthAction = evaluateHealthWindow(sample)
        if (healthAction != YlRecoveryAction.None) return healthAction

        if (sample.canCatchUp && sample.sourceClass == YlSourceClass.HLS_LIVE) {
            val forceThreshold = sample.maxBufferMs + LIVE_RECOVERY_MARGIN_MS
            if (sample.hlsSeekBacklogMs != null && sample.hlsSeekBacklogMs > forceThreshold && canSeekLiveEdge(sample.nowMs)) {
                onLiveEdgeSeek(sample.nowMs)
                return YlRecoveryAction.SeekLiveEdge
            }
            if (sample.liveOffsetMs == null) return YlRecoveryAction.None
            return YlRecoveryAction.SetCatchUpSpeed(
                if (sample.liveOffsetMs > sample.targetLiveOffsetMs) 1.03f else 1f,
            )
        }

        return YlRecoveryAction.None
    }

    private fun evaluateHealthWindow(sample: YlHealthSample): YlRecoveryAction {
        if (sample.elapsedMs < HEALTH_WINDOW_MS) return YlRecoveryAction.None
        val totalFrames = sample.renderedFrames?.let { it.toLong() + sample.droppedFrames }
        val dropRatio = if (totalFrames != null && totalFrames > 0) sample.droppedFrames.toDouble() / totalFrames else 0.0
        val framePressure = sample.droppedFrames > 60 || dropRatio > 0.05
        val stalled = sample.rebufferCount >= 2 || sample.rebufferDurationMs > 3_000
        if (!framePressure && !stalled) {
            consecutiveUnhealthyWindows = 0
            sawFramePressure = false
            // Restore eligibility only. Media3 still chooses within the host and decoder limits.
            val stable = sample.hasRebufferLimit && (sample.renderedFrames ?: 0) > 0 &&
                sample.rebufferCount == 0 && sample.rebufferDurationMs == 0L &&
                sample.bufferedDurationMs >= 1_000
            stableWindows = if (stable) stableWindows + 1 else 0
            if (stableWindows >= 2) {
                stableWindows = 0
                return YlRecoveryAction.ClearRebufferLimit
            }
            return YlRecoveryAction.None
        }
        stableWindows = 0
        sawFramePressure = sawFramePressure || framePressure
        consecutiveUnhealthyWindows += 1
        if (consecutiveUnhealthyWindows < 2 || !downgradeCooldownElapsed(sample.nowMs)) {
            return YlRecoveryAction.None
        }
        val action = if (sawFramePressure) YlRecoveryAction.DowngradeOneStep else YlRecoveryAction.LimitForRebuffer
        discardObservation()
        return downgradeIfAvailable(sample, action)
    }

    private fun downgradeIfAvailable(sample: YlHealthSample, action: YlRecoveryAction): YlRecoveryAction {
        if (!sample.canDowngrade) {
            // Dropping frames or rebuffering does not prove decoder incompatibility.
            // Fixed renditions (including high-speed VOD) have no lower track to select.
            return YlRecoveryAction.None
        }
        if (!downgradeCooldownElapsed(sample.nowMs)) return YlRecoveryAction.None
        lastDowngradeMs = sample.nowMs
        return action
    }

    private fun downgradeCooldownElapsed(nowMs: Long): Boolean =
        lastDowngradeMs?.let { nowMs - it >= DOWNGRADE_COOLDOWN_MS } ?: true

    private fun canSeekLiveEdge(nowMs: Long): Boolean =
        lastLiveEdgeSeekMs?.let { nowMs - it >= LIVE_EDGE_SEEK_COOLDOWN_MS } ?: true

    private companion object {
        const val HEALTH_WINDOW_MS = 30_000L
        const val DOWNGRADE_COOLDOWN_MS = 60_000L
        const val LIVE_EDGE_SEEK_COOLDOWN_MS = 30_000L
        const val LIVE_RECOVERY_MARGIN_MS = 3_000L
    }
}
