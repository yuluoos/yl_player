package dev.ylplayer.yl_player_android

/** Worker-owned intent guard; ending automatic catch-up also restores its effect. */
internal class YlLiveCatchUpPolicy {
    var automaticEdgeAllowed = true
    fun absoluteSeek(requestedSpeed: Float, restoreRate: (Float) -> Unit) {
        restoreRate(requestedSpeed)
        automaticEdgeAllowed = false
    }
    fun canResumeAtEdge(playing: Boolean, active: Boolean, requestedSpeed: Float) =
        playing && active && automaticEdgeAllowed && requestedSpeed == 1f
    fun canCatchUp(low: Boolean, playing: Boolean, active: Boolean, requestedSpeed: Float) =
        low && canResumeAtEdge(playing, active, requestedSpeed)
}

/** RTMP has no source clock/DVR window. A new extractor epoch discards transport
 * backlog; do so only with playing intent and the shared session recovery budget. */
internal class YlRtmpLiveModePolicy {
    private var refreshPending = false
    private var lastPositionMs: Long? = null
    private var lastProgressMs = 0L

    fun paused() { refreshPending = true; lastPositionMs = null }
    fun refreshed() { refreshPending = false; lastPositionMs = null }

    // The socket inactivity timer cannot catch a stalled renderer with buffered
    // packets. Observe only a running, unsuppressed READY clock in this epoch.
    fun stalled(nowMs: Long, positionMs: Long, running: Boolean): Boolean {
        if (!running || lastPositionMs != positionMs || nowMs < lastProgressMs) {
            lastPositionMs = positionMs.takeIf { running }
            lastProgressMs = nowMs
            return false
        }
        return nowMs - lastProgressMs >= 5_000L
    }

    fun shouldRefresh(low: Boolean, playing: Boolean, bufferedMs: Long, maxBufferMs: Int) =
        low && playing && (refreshPending || bufferedMs > maxBufferMs)
}

/** HTTP-FLV has no DVR edge. A long paused low-mode stream needs a new extractor
 * on resumed demand; short pauses and smooth playback keep their existing media. */
internal class YlHttpFlvResumePolicy {
    private var pausedAtMs: Long? = null
    fun paused(nowMs: Long) { if (pausedAtMs == null) pausedAtMs = nowMs }
    fun clear() { pausedAtMs = null }
    fun requiresRefresh(low: Boolean, live: Boolean, nowMs: Long): Boolean {
        val paused = pausedAtMs
        return low && live && paused != null && nowMs - paused >= 2000L
    }
}
