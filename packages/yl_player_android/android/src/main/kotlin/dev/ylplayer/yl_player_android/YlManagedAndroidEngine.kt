package dev.ylplayer.yl_player_android

import android.os.SystemClock
import dev.ylplayer.yl_player_android.pigeon.AndroidEngine
import dev.ylplayer.yl_player_android.pigeon.AndroidLivePlaybackMode
import dev.ylplayer.yl_player_android.pigeon.AndroidPlaybackStatus
import dev.ylplayer.yl_player_android.pigeon.AndroidVideoConstraintsMessage
import dev.ylplayer.yl_player_android.pigeon.AndroidVideoSelectionMessage
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** Owns one Media3 attempt and, for backend-recoverable failures only, one native attempt. */
internal class YlManagedAndroidEngine(
    private val identity: YlSessionIdentity,
    primary: YlPlaybackEngineAdapter,
    private val createFallback: () -> YlPlaybackEngineAdapter,
    dispatcher: CoroutineDispatcher = Dispatchers.Main,
    private val clockMs: () -> Long = SystemClock::elapsedRealtime,
    private val allowFallback: Boolean = true,
) : YlPlaybackEngineAdapter {
    private val scope = CoroutineScope(SupervisorJob() + dispatcher)
    private val switchLock = Mutex()
    private val owned = linkedSetOf(primary)
    private var current = primary
    private var callback: ((YlSessionIdentity, YlEngineEvent) -> Unit)? = null
    // A restored session can borrow the very same texture. Its old error callbacks
    // must not be able to start a fallback on the new attachment.
    private class Attachment(val output: YlSessionVideoOutput) {
        var recovery: Job? = null
        var failure: Throwable? = null
        var resuming = false
    }
    private var attachment: Attachment? = null
    private var fallbackAttempted = false
    private var closed = false
    private var closeResult: Deferred<Unit>? = null
    private var playing = false
    private var speed = 1.0
    private var volume = 1.0
    private var videoSelection = AndroidVideoSelectionMessage(reason = "initial")
    private val fixedVideo get() = videoSelection.fixedTrackId != null
    override val presentationIdentity get() = current.presentationIdentity
    override val supportsVideoTrackSelection get() = current.supportsVideoTrackSelection
    private var constraints: AndroidVideoConstraintsMessage? = null
    override val needsExclusiveLease: Boolean get() = current.needsExclusiveLease

    init { bind(primary) }

    private fun bind(engine: YlPlaybackEngineAdapter) {
        engine.registerCallback { eventIdentity, event ->
            if (closed || eventIdentity != identity || engine !== current) return@registerCallback
            // The replacement's opening ticks and initial snapshots describe its
            // own start, before it has applied the interrupted video's position.
            if (attachment?.resuming == true && (event is YlEngineEvent.Tick || event is YlEngineEvent.Snapshot)) return@registerCallback
            val forwarded = if (event is YlEngineEvent.Snapshot) {
                // A decoder fallback after an EOF seek must not replay a finished session.
                if (event.value.status == AndroidPlaybackStatus.COMPLETED) playing = false
                val incoming = event.value.videoSelection
                // Backend replacement stays in this session. A fallback that cannot select video
                // reports only its default initial state, not a new accepted selection intent.
                if (!fallbackAttempted || incoming.fixedTrackId != null || incoming.reason != "initial") {
                    videoSelection = incoming
                }
                event.copy(value = event.value.copy(videoSelection = videoSelection))
            } else event
            if (event is YlEngineEvent.Failed && !fixedVideo && current.presentationIdentity == null && allowFallback && YlFallbackRoutingPolicy.shouldFallback(event.kind, fallbackAttempted)) {
                recoverAsync(engine)
                return@registerCallback
            }
            callback?.invoke(identity, forwarded)
        }
    }

    private fun recoverAsync(engine: YlPlaybackEngineAdapter) {
        val active = attachment ?: return
        if (active.recovery != null) return
        active.recovery = scope.launch {
            switchLock.withLock {
                if (attachment !== active || current !== engine) return@withLock
                try {
                    switchToFallback(active, resume = true)
                } catch (error: Throwable) {
                    if (attachment === active) {
                        // A concurrent handoff may already be staging callbacks. It also
                        // needs the error directly, not a snapshot of a half-open engine.
                        active.failure = error
                        callback?.invoke(identity, YlEngineEvent.Failed(failureKind(error), error))
                    }
                }
            }
        }
    }

    override fun registerCallback(callback: (YlSessionIdentity, YlEngineEvent) -> Unit) { this.callback = callback }
    override fun markCommitted() { current.markCommitted() }
    override suspend fun prepare() {
        try { current.prepare() }
        catch (error: Throwable) {
            if (!shouldFallback(error)) throw error
            val fallback = installFallback()
            fallback.prepare()
            notifyBackendChanged()
        }
    }
    private suspend fun attach(output: YlSessionVideoOutput, action: suspend (Attachment) -> Unit) = switchLock.withLock {
        val active = Attachment(output).also { attachment = it }
        try {
            action(active)
        } catch (error: Throwable) {
            // The activation itself can fail after scheduling a matching callback.
            cancelRecovery()
            throw error
        }
    }

    override suspend fun activate(output: YlSessionVideoOutput) = attach(output) { active ->
        try { current.activate(output) }
        catch (error: Throwable) {
            if (!shouldFallback(error)) throw error
            switchToFallback(active, resume = false)
        }
    }

    private fun shouldFallback(error: Throwable): Boolean =
        !fixedVideo && current.presentationIdentity == null && allowFallback && (error as? YlBoundaryException)?.kind?.let { YlFallbackRoutingPolicy.shouldFallback(it, fallbackAttempted) } == true

    // Called under switchLock. No handoff may acknowledge a free output while
    // this switch can still attach a producer.
    private suspend fun switchToFallback(active: Attachment, resume: Boolean) {
        if (attachment !== active) throw CancellationException()
        if (current.presentationIdentity != null) throw YlBoundaryException(YlFailureKind.DRM_PROTECTION_INSUFFICIENT)
        if (fixedVideo) throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)
        if (fallbackAttempted) return
        val previous = current
        // Retire the primary's callbacks before its stop snapshots can overwrite
        // the position and controls to be restored. Never ignore a failed detach.
        previous.registerCallback { _, _ -> }
        val point = previous.quiesce()
        previous.stop()
        if (attachment !== active) throw CancellationException()
        val fallback = installFallback()
        active.resuming = resume
        if (resume) fallback.prepareAfterFailure(point) else fallback.prepare()
        if (attachment !== active) throw CancellationException()
        if (resume) fallback.activateAfterFailure(active.output, point) else fallback.activate(active.output)
        active.resuming = false
        constraints?.let { fallback.setVideoConstraints(it) }
        fallback.setPlaybackSpeed(speed)
        fallback.setVolume(volume)
        if (attachment !== active) throw CancellationException()
        if (playing) fallback.play() else fallback.pause()
        if (attachment !== active) throw CancellationException()
        notifyBackendChanged()
        previous.dispose()
    }

    private fun notifyBackendChanged() {
        callback?.invoke(
            identity,
            YlEngineEvent.BackendChanged(
                AndroidEngine.MEDIA3,
                AndroidEngine.MANAGED_FALLBACK,
                clockMs(),
            ),
        )
    }

    private fun installFallback(): YlPlaybackEngineAdapter {
        fallbackAttempted = true
        return createFallback().also { fallback -> owned += fallback; current = fallback; bind(fallback) }
    }

    private fun failureKind(error: Throwable) = (error as? YlBoundaryException)?.kind ?: YlFailureKind.PLATFORM_FAILURE
    override suspend fun quiesce(): YlEngineRestorePoint = switchLock.withLock {
        attachment?.failure?.let { throw it }
        cancelRecovery()
        val point = current.quiesce()
        val saved = if (fallbackAttempted && point.videoSelection == YlFixedVideoState()) {
            point.copy(videoSelection = YlFixedVideoState(reason = videoSelection.reason))
        } else point
        saved.also(::remember)
    }
    override suspend fun restore(point: YlEngineRestorePoint, output: YlSessionVideoOutput) = attach(output) {
        remember(point)
        current.restore(point, output)
    }
    private fun remember(point: YlEngineRestorePoint) {
        videoSelection = point.videoSelection.message()
        playing = point.playbackIntended
        speed = point.speed; volume = point.volume
        constraints = AndroidVideoConstraintsMessage(point.maxWidth, point.maxHeight, point.maxBitrate)
    }
    override suspend fun play() { playing = true; current.play() }
    override suspend fun pause() { playing = false; current.pause() }
    override suspend fun pauseForAudioFocus() { playing = false; current.pauseForAudioFocus() }
    // Wait for the replacement to open. A queued command must never run on
    // a stopped or subsequently restored engine.
    private suspend fun withAttachedEngine(action: suspend YlPlaybackEngineAdapter.() -> Unit) {
        val active = attachment ?: throw YlBoundaryException(YlFailureKind.SESSION_STALE)
        switchLock.withLock {
            if (attachment !== active) throw YlBoundaryException(YlFailureKind.SESSION_STALE)
            active.failure?.let { throw it }
            current.action()
        }
    }
    override suspend fun seekTo(positionMs: Long) = withAttachedEngine { seekTo(positionMs) }
    override suspend fun seekToLiveEdge() = withAttachedEngine { seekToLiveEdge() }
    override suspend fun setPlaybackSpeed(speed: Double) { this.speed = speed; current.setPlaybackSpeed(speed) }
    override suspend fun selectAudioTrack(trackId: String) = withAttachedEngine { selectAudioTrack(trackId) }
    override suspend fun selectVideoTrack(trackId: String?) = switchLock.withLock {
        current.selectVideoTrack(trackId)
        videoSelection = AndroidVideoSelectionMessage(trackId, "user")
    }
    override suspend fun setVideoConstraints(constraints: AndroidVideoConstraintsMessage) {
        current.setVideoConstraints(constraints)
        this.constraints = constraints
    }
    override suspend fun setLivePlaybackMode(mode: AndroidLivePlaybackMode, requestId: Long) =
        current.setLivePlaybackMode(mode, requestId)
    override fun hintSubtitleTiming(boundaryMs: Long?, continuous: Boolean, replacementMs: Long?) =
        current.hintSubtitleTiming(boundaryMs, continuous, replacementMs)
    override suspend fun setVolume(volume: Double) { this.volume = volume; current.setVolume(volume) }
    private fun cancelRecovery() {
        val active = attachment
        attachment = null
        active?.recovery?.cancel()
    }
    override fun cancelPendingReads() {
        cancelRecovery()
        current.cancelPendingReads()
    }
    override suspend fun stop() {
        cancelRecovery()
        playing = false
        videoSelection = AndroidVideoSelectionMessage(reason = "initial")
        current.stop()
    }
    override suspend fun onForeground() = current.onForeground()
    override suspend fun onBackground() = current.onBackground()
    override suspend fun onTrimMemory(level: Int) = current.onTrimMemory(level)
    override suspend fun onConfigurationChanged() = current.onConfigurationChanged()
    override fun dispose(): Deferred<Unit> {
        closeResult?.let { return it }
        closed = true; callback = null
        cancelRecovery()
        return scope.async {
            // Start every borrower release, then await all acknowledgements even when
            // one fails. A safe exceptional close must not abandon another borrower.
            val releases = owned.map { runCatching { it.dispose() } }
            val failures = releases.map { release ->
                runCatching { release.getOrThrow().await() }.exceptionOrNull()
            }
            failures.firstOrNull { it != null }?.let { throw it }
            Unit
        }.also { result ->
            closeResult = result
            // Cancelling our parent inside async cancels this very acknowledgement,
            // turning successful Stop into load.cancelled. Retire after it settles.
            result.invokeOnCompletion { scope.cancel() }
        }
    }
}
