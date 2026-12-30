package dev.ylplayer.yl_player_android

import dev.ylplayer.yl_player_android.pigeon.*
import android.os.SystemClock
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** Invocation order and successful acceptance are distinct: a rejected newer command does
 * not displace an older success. Track and timeline each own one independent order. */
private class YlIntentOrder {
    private var issued = 0L
    var accepted = 0L
        private set
    fun issue() = ++issued
    fun supersedes(ticket: Long) = accepted > ticket
    fun accept(ticket: Long, remember: () -> Unit) {
        if (supersedes(ticket)) return
        remember()
        accepted = ticket
    }
}
private data class YlSelectionVersions(val track: Long, val timeline: Long)
private data class YlPendingSeek(val ticket: Long, val positionMs: Long)
private class WithdrawnPlay : CancellationException()

/** Main-owned transaction authority. Worker results enter only through immutable session identity. */
internal class YlSessionCoordinator(
    private val playerId: Long,
    private val options: AndroidPlayerOptionsMessage,
    private val output: YlSessionVideoOutput,
    private val engines: YlPlaybackEngineFactory,
    dispatcher: CoroutineDispatcher = Dispatchers.Main,
    clockMs: () -> Long = SystemClock::elapsedRealtime,
    private val decoderEvidence: YlDecoderEvidenceProvider = YlDecoderEvidenceProvider.collect(),
    private val audioFocus: (() -> YlAudioFocusCoordinator)? = null,
    private val protectedViews: YlProtectedViewRegistry? = null,
    private val drmDevice: () -> Pair<Int, Boolean> = { android.os.Build.VERSION.SDK_INT to
        runCatching { android.media.MediaDrm.isCryptoSchemeSupported(YL_WIDEVINE_UUID) }.getOrDefault(false) },
) : YlPlayerSession {
    private val scope = CoroutineScope(SupervisorJob() + dispatcher)
    private val cleanup = CoroutineScope(SupervisorJob() + dispatcher)
    private val reducer = YlStateReducer(clockMs = clockMs)
    private val transaction = Mutex()
    private lateinit var leases: YlDecoderLeaseCoordinator
    private var activeLease: SessionLease? = null
    override fun bindLeases(leases: YlDecoderLeaseCoordinator) { check(active == null); this.leases = leases }
    private val owned = mutableSetOf<YlPlaybackEngineAdapter>()
    private var active: YlPreparedSession? = null
    private var pending: Deferred<AndroidLoadReply>? = null
    private var pendingLoadRequestId: String? = null
    private var pendingCommitted = false
    private var autoplayPending: YlSessionIdentity? = null
    private var pendingIdentity: YlSessionIdentity? = null
    private var candidateEngine: YlPlaybackEngineAdapter? = null
    private var candidateSnapshot: YlEngineSnapshot? = null
    private var candidateFailure: YlBoundaryException? = null
    private var stopping = false
    private var candidateFrame: YlEngineEvent.FirstFrame? = null
    private var candidateBackend: YlEngineEvent.BackendChanged? = null
    private val candidateRetries = mutableListOf<YlEngineEvent.Retry>()
    private var lastLiveModeRequestId = 0L
    private val liveModeCommands = mutableSetOf<Deferred<AndroidLivePlaybackModeReply>>()
    private fun cancelLiveModeCommands() { liveModeCommands.toList().forEach { it.cancel() } }
    private var operation = 0L
    private var loadSequence = 0L
    private var autoplayBlockedThrough = 0L
    private var closed = false
    private var transacting = false
    private var inCommit = false
    private var stopRelease: Deferred<Unit>? = null
    private var failedRelease: Deferred<Unit>? = null
    private var closeResult: Deferred<Unit>? = null
    private var volume = 1.0
    private val managedAudio = options.audioPolicy == AndroidAudioPolicy.PLUGIN_MANAGED_MEDIA_PLAYBACK
    private var audioOwner: YlAudioFocusCoordinator? = null
    private var audioIntended = false
    private var focusPaused = false
    private var duckMultiplier = 1.0
    private var audioGeneration = 0L
    private val audioParticipant = YlAudioFocusParticipant(::onAudioFocus)
    private fun effectiveVolume() = volume * duckMultiplier
    private fun acquireAudio() {
        if (!managedAudio) return
        val owner = audioOwner ?: checkNotNull(audioFocus).invoke()
        if (!owner.acquire(audioParticipant)) {
            // A rejected Play must not become permission to play on rollback.
            // Transient loss retains the existing request until focus returns.
            if (!focusPaused) {
                audioIntended = false
                activeLease?.desiredPlay = false
            }
            throw YlBoundaryException(YlFailureKind.RESOURCE_EXHAUSTED)
        }
        audioOwner = owner
        duckMultiplier = owner.volumeMultiplier
    }
    private fun releaseAudio() {
        audioOwner?.release(audioParticipant)
        audioOwner = null
        focusPaused = false
        duckMultiplier = 1.0
        audioGeneration++
    }
    private fun pauseOnWorker(lease: SessionLease, transient: Boolean = false) {
        // Submit before returning to the caller. A replacement may hold the
        // transaction through network preparation while this engine is audible.
        val generation = audioGeneration
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            lease.commandWorker {
                runEngine(lease.session.identity) { if (transient) pauseForAudioFocus() else pause() }
            }
            // A newer play or a successful replacement may now own the focus.
            if (activeLease === lease && generation == audioGeneration && !audioIntended) releaseAudio()
        }
    }
    private fun onAudioFocus(change: YlAudioFocusChange) {
        if (closed || !managedAudio) return
        val identity = active?.identity ?: return
        val wasPaused = focusPaused
        when (change) {
            YlAudioFocusChange.DUCK -> duckMultiplier = 0.2
            YlAudioFocusChange.GAIN -> { duckMultiplier = 1.0; focusPaused = false }
            YlAudioFocusChange.LOSS_TRANSIENT -> { focusPaused = true; duckMultiplier = 1.0 }
            YlAudioFocusChange.LOSS, YlAudioFocusChange.NOISY -> {
                focusPaused = false; duckMultiplier = 1.0; audioIntended = false
                // The in-flight replacement was requested before the interruption too.
                autoplayBlockedThrough = loadSequence
                activeLease?.withdrawPlay()
                if (autoplayPending == identity) autoplayPending = null
                if (backgrounded) backgroundPlayIntent = identity to false
            }
        }
        // Duck and the gain that undoes it change the level only. Invalidating
        // playback here can drop a Play or a pending resume after transient loss.
        if (change == YlAudioFocusChange.DUCK || (change == YlAudioFocusChange.GAIN && !wasPaused)) {
            applyPlayerVolume()
            return
        }
        val generation = ++audioGeneration
        val playingLease = activeLease ?: return
        val preparing = pendingIdentity != null && !playingLease.quiescing && playingLease.suspended == null
        if (!backgrounded && (preparing || playingLease.restoring) && (focusPaused || !audioIntended)) {
            pauseOnWorker(playingLease, transient = focusPaused)
            return
        }
        scope.launch {
            // A peer can be rolling this player back without holding our transaction.
            // Wait for that attempt before applying gain, then recheck user intent.
            playingLease.awaitRestoration()
            playingLease.withPlaybackControl {
                if (closed || activeLease !== playingLease || generation != audioGeneration) return@withPlaybackControl
                if (!backgrounded && !playingLease.quiescing && playingLease.suspended == null) runEngine(identity) {
                    setVolume(effectiveVolume())
                    if (closed || backgrounded || generation != audioGeneration ||
                        activeLease !== playingLease || playingLease.quiescing || playingLease.suspended != null) return@runEngine
                    when {
                        focusPaused -> pauseForAudioFocus()
                        !audioIntended -> pause()
                        change == YlAudioFocusChange.GAIN && wasPaused -> { acquireAudio(); play() }
                    }
                }
                if (!audioIntended) releaseAudio()
            }
        }
    }
    private suspend fun playWithAudio(engine: YlPlaybackEngineAdapter) {
        val identity = active?.takeIf { it.engine === engine }?.identity ?: return
        // A play request may have waited for the decoder across an interruption.
        if (!audioIntended) return
        if (activeLease?.completedTimeline != null) return
        val generation = audioGeneration
        acquireAudio()
        try {
            engine.setVolume(effectiveVolume())
            val lease = activeLease
            if (closed || active?.identity != identity) return
            if (backgrounded || generation != audioGeneration || lease?.quiescing == true || lease?.suspended != null || focusPaused) {
                // Preserve a current explicit/autoplay intention across the volume worker await.
                if (audioIntended) {
                    lease?.desiredPlay = true
                    if (backgrounded) backgroundPlayIntent = identity to true
                }
                return
            }
            engine.play()
        } catch (error: Throwable) {
            if (active?.identity == identity) releaseAudio()
            throw error
        }
    }
    private var backgrounded = false
    private var lifecycleGeneration = 0L
    private data class BackgroundRelease(
        val identity: YlSessionIdentity,
        val lease: SessionLease,
        val completion: Deferred<Unit>,
    )
    private var backgroundRelease: BackgroundRelease? = null
    private var foreground = CompletableDeferred(Unit)
    private var backgroundPlayIntent: Pair<YlSessionIdentity, Boolean>? = null
    override val initialState get() = reducer.state
    override val capabilities = AndroidCapabilitiesMessage("android",
        listOf(AndroidEngine.MEDIA3, AndroidEngine.MANAGED_FALLBACK), AndroidDecoderEvidence.HARDWARE_AND_SOFTWARE,
        hardwareVideoCodecs = decoderEvidence.hardwareCodecs,
        supportedOperations = AndroidPlayerOperation.entries)
    private var drmBridge: YlDrmBridge? = null
    override val drmSupport get() = protectedViews?.let { val (api, scheme) = drmDevice(); AndroidDrmSupportMessage(1, playerId, api.toLong(), scheme) }
    override fun bindDrm(bridge: YlDrmBridge) { check(bridge.playerId == playerId); drmBridge = bridge; bridge.cancelPending = ::cancelProtectedLoad }
    fun cancelProtectedLoad(requestId: String) {
        checkOpen()
        if (pendingLoadRequestId == requestId && !pendingCommitted) {
            pending?.cancel()
            leases.cancel(playerId.toString())
        }
    }
    private var eventSink: YlPlayerEventSink? = null
    override fun attach(events: YlPlayerEventSink) { eventSink = events; reducer.attach(events) }
    override fun assess(request: AndroidAssessRequest): AndroidAssessmentReply {
        checkOpen()
        if (request.source.drm != null) {
            val error = drmAdmission()
            if (error != null) return AndroidAssessmentReply(AndroidAssessmentOutcome.INCOMPATIBLE, AndroidEngine.MEDIA3,
                emptyList(), emptyList(), YlFailureMapper().toMessage(YlBoundaryException(error)))
        }
        return assessment.assess(request.source, request.options, request.options.decoderPolicyOverride ?: options.decoderPolicy)
    }
    private fun drmAdmission(): YlFailureKind? = when {
        protectedViews == null || drmBridge == null -> YlFailureKind.DRM_UNSUPPORTED
        (drmSupport?.androidApi ?: 0) < 29 -> YlFailureKind.DRM_PROTECTION_INSUFFICIENT
        drmSupport?.schemeAvailable != true -> YlFailureKind.DRM_UNSUPPORTED
        else -> null
    }
    private val assessment = YlSourceAssessment(decoderEvidence)
    private fun validate(source: AndroidSourceMessage, load: AndroidLoadOptionsMessage) {
        if (source.drm != null) drmAdmission()?.let { throw YlBoundaryException(it) }
        val decision = assessment.assess(source, load, load.decoderPolicyOverride ?: options.decoderPolicy)
        decision.rejection?.let { throw YlBoundaryException(when (it.code) {
            "policy.unsupported" -> YlFailureKind.POLICY_UNSUPPORTED
            "decoder.unavailable" -> YlFailureKind.DECODER_UNAVAILABLE
            "network.protocol_unsupported" -> YlFailureKind.NETWORK_PROTOCOL_UNSUPPORTED
            "container.unsupported" -> YlFailureKind.CONTAINER_UNSUPPORTED
            else -> YlFailureKind.entries.firstOrNull { kind -> kind.code == it.code } ?: YlFailureKind.SOURCE_INVALID
        }) }
    }
    override suspend fun load(request: AndroidLoadRequest): AndroidLoadReply {
        checkOpen()
        YlBoundaryValidation.identity(request.loadRequestId)
        validate(request.source, request.options)
        stopping = false
        pendingCommitted = false
        val sequence = ++loadSequence
        val identity = YlSessionIdentity("a$playerId-s$sequence", request.loadRequestId)
        cancelLiveModeCommands()
        val token = ++operation
        pending?.cancel()
        leases.cancel(playerId.toString())
        val priorStop = stopRelease
        val task = scope.async {
            // A pending Stop may still own the transaction while its engine shuts down.
            priorStop?.waitForSafeRelease()
            transaction.withLock {
                checkGeneration(token)
                // A Load requested while hidden remains cancellable without allocating a decoder.
                foreground.await()
                checkGeneration(token)
                active?.let { session -> activeLease?.let { awaitBackgroundRelease(session.identity, it) } }
                checkGeneration(token)
                var candidate: YlPreparedSession? = null
                var committed = false
                transacting = false
                pendingIdentity = identity
                candidateFailure = null
                candidateSnapshot = null
                candidateFrame = null
                candidateBackend = null
                candidateRetries.clear()
                try {
                    val engine = request.source.drm?.let { drm ->
                        val bridge = checkNotNull(drmBridge)
                        val viewIdentity = bridge.views.nextIdentity(playerId, identity.sessionId)
                        engines.createProtected(identity, request.source, request.options,
                            YlProtectedPlayback(viewIdentity, bridge.views, drm.cbcs, drm.timeoutMs) { key -> bridge.exchange(identity.loadRequestId, key) })
                    } ?: engines.create(identity, request.source, request.options)
                    owned += engine
                    candidateEngine = engine
                    candidate = YlPreparedSession(identity, request.source, request.options, engine,
                        when (request.options.decoderPolicyOverride ?: options.decoderPolicy) {
                            AndroidDecoderPolicy.HARDWARE_REQUIRED -> YlDecoderRequirement.HARDWARE_REQUIRED
                            AndroidDecoderPolicy.HARDWARE_PREFERRED -> YlDecoderRequirement.PREFERRED
                            AndroidDecoderPolicy.SYSTEM_DEFAULT -> YlDecoderRequirement.DEFAULT
                        })
                    engine.registerCallback(::onEngineEvent)
                    val participant = SessionLease(candidate) {
                        val former = active
                        active = candidate
                        audioIntended = request.options.autoplay && sequence > autoplayBlockedThrough
                        audioGeneration++
                        // Same-player replacement keeps its shared lease through successful handoff.
                        if (!audioIntended) releaseAudio()
                        backgroundPlayIntent = null
                        autoplayPending = identity.takeIf { audioIntended }
                        pendingCommitted = true
                        committed = true
                        transacting = false
                        pendingIdentity = null
                        reducer.commit(identity, engine.presentationIdentity ?: output.identity)
                        // commitLease has crossed its final fallible check and installed activeLease.
                        // Preserve occurrence time and retry order; the reducer only enqueues events.
                        val retries = candidateRetries.toList()
                        candidateRetries.clear()
                        for (retry in retries) {
                            if (!closed && active?.identity == identity && token == operation) reducer.retry(retry)
                        }
                        val snapshot = candidateSnapshot
                        val frame = candidateFrame
                        val backend = candidateBackend
                        // Loading is installed before any staged decoder/Ready callback is published.
                        scope.launch {
                            if (active?.identity == identity && token == operation) {
                                backend?.let(reducer::engineChanged)
                                snapshot?.let { activeLease?.publishSnapshot(it) }
                                frame?.let { reducer.firstFrame(it.output, it.occurredAtMs) }
                                if (autoplayPending == identity && !backgrounded) {
                                    // A transient loss keeps the shared request. Its gain
                                    // callback will resume the newly committed session.
                                    if (!focusPaused) runEngine(identity) { playWithAudio(this) }
                                    if (autoplayPending == identity) autoplayPending = null
                                }
                            }
                        }
                        former?.engine?.let(::releaseEngine)
                    }
                    leases.acquire(participant, activeLease?.takeIf { it.suspended == null }) {
                        engine.prepare()
                        candidateFailure?.let { throw it }
                        checkGeneration(token)
                    }
                    AndroidLoadReply(identity.loadRequestId, identity.sessionId, engine.protectedSurface?.wire())
                } catch (error: Throwable) {
                    if (!committed) withContext(NonCancellable) {
                        candidate?.engine?.let { runCatching { releaseEngine(it).await() } }
                    }
                    if (error is CancellationException) throw YlBoundaryException(YlFailureKind.LOAD_CANCELLED)
                    throw error
                } finally {
                    if (pendingIdentity == identity) { pendingIdentity = null; candidateRetries.clear() }
                    if (candidateEngine === candidate?.engine) candidateEngine = null
                    transacting = false
                }
            }
        }
        pending = task
        pendingLoadRequestId = request.loadRequestId
        try { return task.await() }
        finally { if (!task.isCompleted) task.cancel(); if (pending === task) { pending = null; pendingLoadRequestId = null } }
    }
    private inner class SessionLease(
        val session: YlPreparedSession,
        val commit: () -> Unit,
    ) : YlDecoderLeaseParticipant {
        override val leaseId get() = session.sessionId
        override val playerLeaseId get() = playerId.toString()
        override val needsExclusiveLease get() = session.engine.needsExclusiveLease
        override val canRestore get() = !resourcesFailed && !closed && !stopping && !backgrounded && active?.identity == session.identity
        var suspended: YlLeaseSnapshot? = null
        var displacedByPeer = false
            private set
        var deferredForeground = false
        private var suspendedAtEnd = false
        var quiescing = false
            private set
        private var quiesceOperation: Deferred<YlLeaseSnapshot>? = null
        private var committedOnce = false
        private var restorationDone: CompletableDeferred<Unit>? = null
        val restoring get() = restorationDone != null
        suspend fun awaitRestoration() { restorationDone?.await() }
        private var restorationSnapshot: YlEngineSnapshot? = null
        private var restorationFailure: YlBoundaryException? = null
        fun stageRestoration(event: YlEngineEvent) {
            if (!restoring || restorationFailure != null) return
            when (event) {
                is YlEngineEvent.Snapshot -> restorationSnapshot = event.value
                is YlEngineEvent.Failed -> restorationFailure = YlBoundaryException(event.kind, event.cause)
                else -> Unit
            }
        }
        private suspend fun restoreEngine(point: YlEngineRestorePoint) {
            // Focus can be denied before a worker is touched. The suspended session
            // is still usable in that case and an explicit Play may retry.
            val runtime = restorePoint(point)
            restorationDone = CompletableDeferred()
            session.engine.restore(runtime, output)
            appliedSpeed = runtime.speed
            restorationFailure?.let { throw it }
        }
        private fun clearRestoration() {
            val done = restorationDone
            restorationDone = null
            restorationSnapshot = null
            restorationFailure = null
            done?.complete(Unit)
        }
        private fun publishRestoration() {
            val snapshot = restorationSnapshot
            clearRestoration()
            if (canRestore) snapshot?.let(::publishSnapshot)
        }

        // Decoder recreation may report READY or PAUSED for drained media. Keep
        // the final position until a new seek, even across a lease handoff.
        var completedTimeline: AndroidTimelineMessage? = null
        fun publishSnapshot(snapshot: YlEngineSnapshot) {
            if (snapshot.status == AndroidPlaybackStatus.COMPLETED) {
                // A paused last frame can drain after the host has requested
                // an earlier frame but before the worker processes the seek.
                // Latching that old EOF would mask the new paused snapshot.
                val seek = pendingSeek
                val duration = snapshot.timeline.durationMs
                if (desiredPlay == false && seek != null && !timelineIntent.supersedes(seek.ticket) &&
                    duration != null && seek.positionMs < duration && snapshot.timeline.isSeekable &&
                    !snapshot.timeline.isLive && session.source.intent != AndroidStreamIntent.LIVE
                ) return
                if (!snapshot.timeline.isLive && session.source.intent != AndroidStreamIntent.LIVE) {
                    completedTimeline = snapshot.timeline
                    leases.clearForegroundChoice(this)
                    desiredPlay = false
                    if (autoplayPending == session.identity) autoplayPending = null
                    if (backgroundPlayIntent?.first == session.identity) backgroundPlayIntent = null
                }
                audioIntended = false
                releaseAudio()
            }
            val end = completedTimeline
            reducer.snapshot(if (end != null && snapshot.status != AndroidPlaybackStatus.FAILED)
                snapshot.copy(status = AndroidPlaybackStatus.COMPLETED, timeline = end) else snapshot)
        }
        override var leaseCommitVersion = 0L
            private set
        override fun publicationFailed(error: Throwable) {
            try { eventSink?.onBoundaryFailure(error) } finally { close() }
        }
        private var resourcesFailed = false
        // A seek can hold the command queue past the decoder snapshot. Speed
        // stays constant until the user changes it, so keep it for this lease.
        var desiredSpeed: Double? = null
        private var appliedSpeed: Double? = null
        suspend fun applyPendingSpeed() {
            val speed = desiredSpeed ?: return
            if (speed == appliedSpeed) return
            session.engine.setPlaybackSpeed(speed)
            appliedSpeed = speed
        }
        var desiredTrack: String? = null
        var desiredPosition: Long? = null
        var desiredLiveEdge: Boolean? = null
        var desiredPlay: Boolean? = null
        fun deferForPeer(playRequested: Boolean = false): Boolean {
            if (displacedByPeer && !playRequested) return true
            if (suspended == null || leases.canResume(this)) return false
            deactivateAfterLeaseTransfer()
            return true
        }
        suspend fun previewAfterCompletion(ticket: Long) {
            if (!suspendedAtEnd || !canRestore) return
            awaitBackgroundRelease(session.identity, this)
            if (!canRestore || timelineIntent.supersedes(ticket) || deferForPeer()) return
            // restorePoint consumes the seek. A competing Play may still win.
            try { leases.acquire(this) {} }
            catch (error: CancellationException) {
                if (error is TimeoutCancellationException) throw error
                currentCoroutineContext().ensureActive()
                if (canRestore && suspended != null) deactivateAfterLeaseTransfer()
            }
        }
        fun withdrawPlay() {
            desiredPlay = false
            leases.clearForegroundChoice(this)
            // Only an explicit Play can bring a displaced session back. Until
            // commit, cancelling it must restore the peer instead of taking its
            // decoder just to display a paused frame.
            if (displacedByPeer && suspended != null) leases.cancelAcquisition(this, WithdrawnPlay())
        }
        var desiredConstraints: AndroidVideoConstraintsMessage? = null
        val trackIntent = YlIntentOrder()
        val videoTrackIntent = YlIntentOrder()
        val constraintsIntent = YlIntentOrder()
        val timelineIntent = YlIntentOrder()
        var pendingSeek: YlPendingSeek? = null
        private fun selectionVersions() = YlSelectionVersions(trackIntent.accepted, timelineIntent.accepted)
        private val commandWorkers = mutableSetOf<CompletableDeferred<Unit>>()
        private val playbackControls = Mutex()
        val controlsDuringPrepare get() = pendingIdentity != null && canRestore && !quiescing && suspended == null

        // A load owns the player transaction while preparing its candidate. The
        // committed engine can still accept ordered playback commands until it
        // starts yielding the decoder. Never reacquire a lease on this path.
        suspend fun <T> withPlaybackControl(action: suspend () -> T): T {
            if (controlsDuringPrepare) {
                playbackControls.withLock {
                    if (controlsDuringPrepare) return commandWorker(action)
                }
            }
            // Preparation can fail with an earlier command still in progress.
            return transaction.withLock { playbackControls.withLock { action() } }
        }
        suspend fun <T> commandWorker(action: suspend () -> T): T {
            val settled = CompletableDeferred<Unit>()
            commandWorkers += settled
            try { return action() }
            finally { commandWorkers -= settled; settled.complete(Unit) }
        }
        private suspend fun applyLateSelections(appliedVersions: YlSelectionVersions) {
            var appliedTrack = appliedVersions.track
            var appliedTimeline = appliedVersions.timeline
            while (canRestore) {
                val trackVersion = trackIntent.accepted
                if (appliedTrack != trackVersion) {
                    desiredTrack?.let { session.engine.selectAudioTrack(it) }
                    appliedTrack = trackVersion
                    if (!canRestore) return
                }
                // Read timeline intent after the track await; an unrelated track update must
                // neither invalidate a valid seek nor replay a captured older live-edge choice.
                val timelineVersion = timelineIntent.accepted
                if (appliedTimeline != timelineVersion) {
                    if (desiredLiveEdge == true) session.engine.seekToLiveEdge()
                    else if (desiredLiveEdge == false) desiredPosition?.let { session.engine.seekTo(it) }
                    appliedTimeline = timelineVersion
                }
                if (!canRestore) return
                applyPendingSpeed()
                if (appliedTrack == trackIntent.accepted && appliedTimeline == timelineIntent.accepted &&
                    (desiredSpeed == null || desiredSpeed == appliedSpeed)) return
            }
        }
        fun resetRuntimeEdits() {
            desiredTrack = null
            // The worker snapshot already incorporates applied commands, but a valid seek may
            // still be queued behind a held command. Preserve only that unapplied winning seek;
            // retaining every historical seek here would rewind later natural playback progress.
            val pendingPosition = pendingSeek?.takeUnless { timelineIntent.supersedes(it.ticket) }
            desiredPosition = pendingPosition?.positionMs
            desiredLiveEdge = pendingPosition?.let { false }
            // The worker may still have playWhenReady set after natural completion.
            suspendedAtEnd = completedTimeline != null
            desiredPlay = if (suspendedAtEnd) false else null
            desiredConstraints = null
        }
        private fun restorePoint(point: YlEngineRestorePoint): YlEngineRestorePoint {
            val intended = backgroundPlayIntent?.takeIf { it.first == session.identity }?.second
                ?: desiredPlay ?: if (managedAudio) audioIntended else point.playbackIntended
            val permitted = completedTimeline == null && intended && (!managedAudio || !focusPaused)
            if (permitted) acquireAudio()
            return point.copy(
                speed = desiredSpeed ?: point.speed,
                selectedAudioTrack = desiredTrack ?: point.selectedAudioTrack,
                positionMs = desiredPosition ?: point.positionMs,
                liveEdge = desiredLiveEdge ?: point.liveEdge,
                playbackIntended = permitted,
                volume = effectiveVolume(),
                maxWidth = if (desiredConstraints != null) desiredConstraints?.maxWidth else point.maxWidth,
                maxHeight = if (desiredConstraints != null) desiredConstraints?.maxHeight else point.maxHeight,
                maxBitrate = if (desiredConstraints != null) desiredConstraints?.maxBitrate else point.maxBitrate,
            )
        }
        private fun <T> operation(complete: (Result<T>) -> Unit, retain: Boolean = false, action: suspend () -> T): YlCancelHandle {
            val job = cleanup.launch { complete(runCatching { action() }) }
            return YlCancelHandle { if (!retain) job.cancel() }
        }
        override fun quiesceForLease(attempt: YlLeaseAttempt, complete: (Result<YlLeaseSnapshot>) -> Unit): YlCancelHandle {
            val lifecycleRelease = backgroundRelease?.takeIf { it.identity == session.identity && it.lease === this }
            if (lifecycleRelease != null) return operation(complete, retain = true) {
                lifecycleRelease.completion.await()
                beginQuiesce().await()
            }
            // Install the fence synchronously, before returning the cancellable stage handle.
            val pending = beginQuiesce()
            return operation(complete, retain = true) { pending.await() }
        }
        fun beginQuiesce(): Deferred<YlLeaseSnapshot> {
            ensureResourcesUsable()
            quiesceOperation?.takeUnless { it.isCompleted }?.let { return it }
            suspended?.let { return CompletableDeferred(it) }
            quiescing = true
            transacting = true
            // Only workers already entered before this fence can still change the old engine.
            // Later suspended commands only save intent and must not join this wait set.
            val priorCommands = commandWorkers.toList()
            resetRuntimeEdits()
            return cleanup.async(start = CoroutineStart.LAZY) {
                try {
                    val runtime = session.engine.quiesce()
                    priorCommands.forEach { it.await() }
                    YlLeaseSnapshot(session.identity, session.source, session.options, runtime, session.engine.presentationIdentity ?: output.identity)
                        .also { suspended = it }
                } catch (error: Throwable) {
                    restorationFailed()
                    // A partial native quiesce may have no safe acknowledgement. Retain ownership
                    // until independent disposal confirms release; failed metadata stays authoritative.
                    cleanup.launch {
                        runCatching { disposeForLease().await() }
                        leases.relinquish(this@SessionLease)
                    }
                    throw error
                } finally {
                    // Failure has a resource fence; success has its acknowledged snapshot. Clearing
                    // this pending flag alone is never evidence that a decoder can be reacquired.
                    quiescing = false
                }
            }.also { quiesceOperation = it; it.start() }
        }
        fun ensureResourcesUsable() {
            if (resourcesFailed) throw YlBoundaryException(YlFailureKind.RESOURCE_EXHAUSTED)
        }
        override val activationTimeoutMs get() = if (
            session.source.kind == AndroidSourceKind.NETWORK &&
            session.source.intent == AndroidStreamIntent.ON_DEMAND
        ) 45_000L else 15_000L
        override val activationTimeoutFailure get() = if (session.decoderRequirement == YlDecoderRequirement.HARDWARE_REQUIRED) YlFailureKind.DECODER_UNAVAILABLE else YlFailureKind.RESOURCE_EXHAUSTED
        override fun activateForLease(attempt: YlLeaseAttempt, complete: (Result<Unit>) -> Unit) = operation(complete) {
            ensureResourcesUsable()
            val restore = suspended
            val selectionAtRestore = selectionVersions()
            if (restore == null) session.engine.activate(output) else {
                restoreEngine(restore.runtime)
                if (deferredForeground && canRestore) {
                    session.engine.onForeground()
                    deferredForeground = false
                }
            }
            // Player volume can change while codec initialization is suspended.
            session.engine.setVolume(effectiveVolume())
            if (restore != null) applyLateSelections(selectionAtRestore)
            candidateFailure?.takeIf { pendingIdentity == session.identity }?.let { throw it }
            if (closed || backgrounded || stopping) throw CancellationException()
        }
        override fun commitLease() {
            if (closed || backgrounded || stopping) throw CancellationException()
            // An error can arrive after restore returns, while volume or tracks are applied.
            restorationFailure?.let { throw it }
            candidateFailure?.takeIf { pendingIdentity == session.identity }?.let { throw it }
            // Linearization: all fallible validation precedes this point. The installed event
            // ingress only enqueues; asynchronous callback failure closes the host, not rollback.
            leaseCommitVersion++
            activeLease?.let(leases::clearForegroundChoice)
            activeLease = this
            suspended = null
            displacedByPeer = false
            transacting = false
            if (!committedOnce) {
                inCommit = true
                try { commit(); committedOnce = true; session.engine.markCommitted() } finally { inCommit = false }
            }
            publishRestoration()
        }
        override fun rollbackLease(snapshot: YlLeaseSnapshot, attempt: YlLeaseAttempt, complete: (Result<Unit>) -> Unit) = operation(complete) {
            if (completedTimeline != null) {
                transacting = false
                leases.relinquish(this)
                return@operation
            }
            val selectionAtRestore = selectionVersions()
            restoreEngine(snapshot.runtime)
            session.engine.setVolume(effectiveVolume())
            applyLateSelections(selectionAtRestore)
            restorationFailure?.let { throw it }
            if (canRestore) { suspended = null; transacting = false }
            // A background transition keeps the resume point, but ends this attempt.
            // Discard its staged events before any late callbacks can reach the next one.
            publishRestoration()
        }
        override fun deactivateAfterLeaseTransfer() {
            transacting = false
            if (active?.identity == session.identity) {
                displacedByPeer = true
                releaseAudio()
                reducer.pauseForLifecycle()
            }
        }
        override suspend fun abortActivation(error: Throwable) {
            if (!committedOnce || activeLease !== this || suspended == null || closed || stopping) {
                clearRestoration()
                disposeForLease().await()
                return
            }
            // Another owner can fail to yield before our activation even starts.
            if (!restoring) return
            if (error !is CancellationException || error is TimeoutCancellationException) {
                restorationFailed(error)
                disposeForLease().await()
                return
            }
            // Cancellation preserves the original resume point and worker for a retry.
            try {
                session.engine.quiesce()
                clearRestoration()
                releaseAudio()
            } catch (failure: Throwable) {
                restorationFailed(failure)
                disposeForLease().await()
                throw failure
            }
        }
        override var terminalRelease: Deferred<Unit>? = null
        override fun disposeForLease() = terminalRelease ?: releaseEngine(session.engine)
        override fun restorationFailed(error: Throwable?) {
            resourcesFailed = true
            transacting = false
            clearRestoration()
            val kind = when (error) {
                null, is TimeoutCancellationException -> YlFailureKind.RESOURCE_EXHAUSTED
                is YlBoundaryException -> error.kind
                else -> YlFailureKind.PLATFORM_FAILURE
            }
            failActive(session.identity, kind, error)
        }
    }

    private var trafficIdentity: YlSessionIdentity? = null
    private var trafficEmittedAtMs = Long.MIN_VALUE

    private fun onEngineEvent(identity: YlSessionIdentity, event: YlEngineEvent) {
        if (closed) return
        // Candidate traffic is observable without committing its playback state.
        val measured = when (event) {
            is YlEngineEvent.Snapshot -> event.value.metrics
            is YlEngineEvent.Tick -> event.metrics
            else -> null
        }
        if (measured != null && (pendingIdentity == identity ||
                pendingIdentity == null && active?.identity == identity)) {
            val now = System.nanoTime() / 1_000_000
            if (trafficIdentity != identity || now - trafficEmittedAtMs >= 1000) {
                trafficIdentity = identity; trafficEmittedAtMs = now
                eventSink?.onNetworkBytesReceived(identity.loadRequestId, measured.networkBytesReceived)
            }
        }
        if (pendingIdentity == identity) {
            when (event) {
                is YlEngineEvent.Snapshot -> candidateSnapshot = event.value
                is YlEngineEvent.FirstFrame -> if (event.output == (candidateEngine?.presentationIdentity ?: output.identity)) candidateFrame = event
                is YlEngineEvent.Failed -> candidateFailure = YlBoundaryException(event.kind, event.cause)
                is YlEngineEvent.Retry -> candidateRetries += event
                is YlEngineEvent.BackendChanged -> candidateBackend = event
                else -> Unit
            }
            return
        }
        if (active?.identity != identity) return
        if (transacting || activeLease?.suspended != null) {
            activeLease?.stageRestoration(event)
            return
        }
        when (event) {
            is YlEngineEvent.Snapshot -> activeLease?.publishSnapshot(event.value)
            is YlEngineEvent.Tick -> reducer.tick(activeLease?.completedTimeline ?: event.timeline, event.metrics)
            is YlEngineEvent.FirstFrame -> if (!backgrounded && event.output == (active?.engine?.presentationIdentity ?: output.identity)) {
                reducer.updateOutput(event.output)
                reducer.firstFrame(event.output, event.occurredAtMs)
            }
            is YlEngineEvent.Failed -> failActive(identity, event.kind, event.cause)
            is YlEngineEvent.Retry -> reducer.retry(event)
            is YlEngineEvent.BackendChanged -> reducer.engineChanged(event)
        }
    }
    private fun failActive(identity: YlSessionIdentity, kind: YlFailureKind, cause: Throwable?) {
        if (closed || active?.identity != identity) return
        val lease = checkNotNull(activeLease)
        // Fence queued commands and late callbacks before publishing failure. A replacement
        // may already be preparing, so leave its operation and lease attempt intact.
        active = null
        activeLease = null
        autoplayPending = null
        backgroundPlayIntent = null
        audioIntended = false
        releaseAudio()
        lease.session.engine.cancelPendingReads()
        val release = releaseEngine(lease.session.engine)
        lease.terminalRelease = release
        failedRelease = release
        leases.retire(lease, release)
        release.invokeOnCompletion { if (failedRelease === release) failedRelease = null }
        reducer.fail(kind, cause)
    }
    private fun checkOpen() { if (closed) throw YlBoundaryException(YlFailureKind.PLAYER_DISPOSED) }
    private suspend fun checkGeneration(token: Long) { checkOpen(); currentCoroutineContext().ensureActive(); if (token != operation) throw YlBoundaryException(YlFailureKind.LOAD_CANCELLED) }
    private fun current(id: String): YlPreparedSession {
        checkOpen()
        YlBoundaryValidation.identity(id)
        return active?.takeIf { it.sessionId == id } ?: throw YlBoundaryException(YlFailureKind.SESSION_STALE)
    }
    private suspend fun runEngine(identity: YlSessionIdentity, action: suspend YlPlaybackEngineAdapter.() -> Unit) {
        val session = active?.takeIf { it.identity == identity } ?: return
        try { session.engine.action() } catch (error: Throwable) {
            failActive(identity, (error as? YlBoundaryException)?.kind ?: YlFailureKind.PLATFORM_FAILURE, error)
        }
    }
    private fun queueBackgroundPlay(lease: SessionLease) {
        backgroundPlayIntent = lease.session.identity to true
        leases.selectForForeground(lease)
    }
    override suspend fun play(command: AndroidSessionCommand) {
        val session = current(command.sessionId)
        val lease = checkNotNull(activeLease)
        lease.ensureResourcesUsable()
        if (lease.completedTimeline != null) return
        lease.desiredPlay = true
        audioIntended = true; audioGeneration++
        if (autoplayPending == session.identity) autoplayPending = null
        if (backgrounded) { queueBackgroundPlay(lease); return }
        backgroundPlayIntent = null
        lease.withPlaybackControl {
            val current = current(command.sessionId)
            awaitBackgroundRelease(current.identity, lease)
            current(command.sessionId)
            if (!audioIntended) return@withPlaybackControl
            if (backgrounded) queueBackgroundPlay(lease) else {
                if (lease.quiescing || lease.suspended != null) {
                    try { leases.acquire(lease) {} }
                    catch (_: WithdrawnPlay) {
                        currentCoroutineContext().ensureActive()
                        return@withPlaybackControl
                    }
                }
                lease.ensureResourcesUsable()
                playWithAudio(current.engine)
            }
        }
    }
    override fun pause(command: AndroidSessionCommand) {
        val session = current(command.sessionId)
        val lease = checkNotNull(activeLease)
        if (lease.completedTimeline != null) return
        lease.withdrawPlay()
        audioIntended = false; audioGeneration++
        if (autoplayPending == session.identity) autoplayPending = null
        // A foreground transition may still be applying an earlier background Play.
        backgroundPlayIntent = if (backgrounded) session.identity to false else null
        if (backgrounded || lease.quiescing || lease.suspended != null && !lease.restoring) {
            releaseAudio()
            return
        }
        pauseOnWorker(lease)
    }
    override fun seekTo(command: AndroidSeekCommand) {
        val session = current(command.sessionId)
        YlBoundaryValidation.position(command.positionMs)
        if (YlRtmpSourcePolicy.isRtmp(session.source)) throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)
        val lease = checkNotNull(activeLease)
        val end = lease.completedTimeline
        if (end?.durationMs != null && command.positionMs >= end.durationMs) return
        val ticket = lease.timelineIntent.issue()
        lease.timelineIntent.accept(ticket) {
            lease.completedTimeline = null
            lease.desiredPosition = command.positionMs
            lease.desiredLiveEdge = false
        }
        val pending = YlPendingSeek(ticket, command.positionMs).also { lease.pendingSeek = it }
        // Enqueue before an immediate Play can overtake a seek out of EOF or
        // a seek submitted while the next source is preparing.
        val immediate = end != null || lease.controlsDuringPrepare
        scope.launch(start = if (immediate) CoroutineStart.UNDISPATCHED else CoroutineStart.DEFAULT) {
            try { lease.withPlaybackControl {
                if (activeLease !== lease || lease.timelineIntent.supersedes(ticket) || lease.quiescing) return@withPlaybackControl
                if (lease.suspended != null) {
                    runEngine(session.identity) { lease.previewAfterCompletion(ticket) }
                    return@withPlaybackControl
                }
                lease.commandWorker { runEngine(session.identity) { seekTo(command.positionMs) } }
            } } finally { if (lease.pendingSeek === pending) lease.pendingSeek = null }
        }
    }
    override suspend fun seekToLiveEdge(command: AndroidSessionCommand) = acceptedCommand(command.sessionId,
        intent = { timelineIntent },
        validate = {
            if (!reducer.state.timeline.isLive) throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)
        }, apply = { seekToLiveEdge() }, remember = { desiredLiveEdge = true })

    /** Command rejection returns through the owned host coroutine. A worker exception here is
     * not a playback event. Retain intent only after eligibility/worker acknowledgement, and
     * never write an old command into a replacement, stopped or newly suspended lease. */
    private suspend fun acceptedCommand(
        id: String,
        intent: SessionLease.() -> YlIntentOrder,
        validate: () -> Unit,
        apply: suspend YlPlaybackEngineAdapter.() -> Unit,
        remember: SessionLease.() -> Unit,
        workerRequired: Boolean = false,
    ) {
        val session = current(id)
        val lease = checkNotNull(activeLease)
        validate()
        lease.ensureResourcesUsable()
        val order = lease.intent()
        val ticket = order.issue()
        if (lease.quiescing || lease.suspended != null) {
            if (workerRequired) throw YlBoundaryException(YlFailureKind.RESOURCE_EXHAUSTED)
            order.accept(ticket) { lease.remember() }; return
        }
        val token = operation
        lease.withPlaybackControl {
            current(id)
            currentCoroutineContext().ensureActive()
            if (activeLease !== lease || operation != token) throw YlBoundaryException(YlFailureKind.SESSION_STALE)
            validate()
            lease.ensureResourcesUsable()
            if (lease.quiescing || lease.suspended != null) {
                if (workerRequired) throw YlBoundaryException(YlFailureKind.RESOURCE_EXHAUSTED)
                order.accept(ticket) { lease.remember() }; return@withPlaybackControl
            }
            if (order.supersedes(ticket)) {
                if (workerRequired) throw YlBoundaryException(YlFailureKind.SESSION_STALE)
                return@withPlaybackControl
            }
            lease.commandWorker {
                if (workerRequired || !lease.quiescing && lease.suspended == null) session.engine.apply()
                currentCoroutineContext().ensureActive()
                current(id)
                if (activeLease !== lease || operation != token) throw YlBoundaryException(YlFailureKind.SESSION_STALE)
                order.accept(ticket) { lease.remember() }
            }
        }
    }
    override fun setPlaybackSpeed(command: AndroidSpeedCommand) {
        current(command.sessionId)
        YlBoundaryValidation.speed(command.speed)
        val lease = checkNotNull(activeLease)
        lease.desiredSpeed = command.speed
        if (backgrounded || lease.quiescing || lease.suspended != null && !lease.restoring) return
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            lease.withPlaybackControl {
                if (!lease.canRestore || lease.quiescing || lease.suspended != null) return@withPlaybackControl
                lease.commandWorker { runEngine(lease.session.identity) { lease.applyPendingSpeed() } }
            }
        }
    }
    override suspend fun selectAudioTrack(command: AndroidTrackCommand) = acceptedCommand(command.sessionId,
        intent = { trackIntent },
        validate = {
            YlBoundaryValidation.identity(command.trackId)
            if (reducer.state.audioTracks.none { it.id == command.trackId }) throw YlBoundaryException(YlFailureKind.TRACK_NOT_FOUND)
        }, apply = { selectAudioTrack(command.trackId) }, remember = { desiredTrack = command.trackId })
    override suspend fun selectVideoTrack(command: AndroidVideoTrackCommand) = acceptedCommand(command.sessionId,
        intent = { videoTrackIntent },
        validate = {
            command.trackId?.let { id ->
                YlBoundaryValidation.identity(id)
                if (reducer.state.videoTracks.none { it.id == id }) throw YlBoundaryException(YlFailureKind.SOURCE_MISSING)
            }
            if (active?.engine?.supportsVideoTrackSelection != true) throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)
        }, apply = { selectVideoTrack(command.trackId) }, remember = {
            // Worker-required commands are already captured as semantic identity in quiesce().
            // There is no unvalidated late video intent to replay against recreated groups.
        }, workerRequired = true)
    override suspend fun setVideoConstraints(command: AndroidVideoConstraintsCommand) = acceptedCommand(command.sessionId,
        intent = { constraintsIntent }, validate = { YlBoundaryValidation.constraints(command.constraints) },
        apply = { setVideoConstraints(command.constraints) },
        remember = { desiredConstraints = command.constraints }, workerRequired = true)
    override suspend fun setLivePlaybackMode(command: AndroidLivePlaybackModeCommand): AndroidLivePlaybackModeReply {
        val session = current(command.sessionId)
        if (command.requestId <= lastLiveModeRequestId || command.requestId <= 0) throw YlBoundaryException(YlFailureKind.PROTOCOL_MISMATCH)
        lastLiveModeRequestId = command.requestId
        if (liveModeCommands.size >= 32) throw YlBoundaryException(YlFailureKind.RESOURCE_EXHAUSTED)
        val lease = checkNotNull(activeLease)
        val token = operation
        val job = scope.async(start = CoroutineStart.LAZY) {
            lease.withPlaybackControl {
                current(command.sessionId)
                checkGeneration(token)
                lease.ensureResourcesUsable()
                if (backgrounded || activeLease !== lease || lease.quiescing || lease.suspended != null)
                    throw YlBoundaryException(YlFailureKind.RESOURCE_EXHAUSTED)
                if (reducer.state.livePlayback?.switchableModes?.contains(command.mode) != true)
                    throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)
                val value = lease.commandWorker { session.engine.setLivePlaybackMode(command.mode, command.requestId) }
                checkGeneration(token)
                current(command.sessionId)
                if (value.mode != command.mode || value.committedRequestId != command.requestId) throw YlBoundaryException(YlFailureKind.PROTOCOL_MISMATCH)
                val revision = reducer.commitLiveMode(value)
                AndroidLivePlaybackModeReply(command.sessionId, command.requestId, revision)
            }
        }
        liveModeCommands += job
        job.start()
        return try { job.await() } finally { liveModeCommands -= job }
    }
    override fun hintSubtitleTiming(sessionId: String, boundaryMs: Long?, continuous: Boolean, replacementMs: Long?) {
        if (closed || stopping || options.positionUpdateIntervalMs != 50L) return
        val session = active?.takeIf { it.sessionId == sessionId } ?: return
        if (boundaryMs != null && boundaryMs !in 0L..1_209_600_000L) return
        if (replacementMs != null && (continuous || boundaryMs == null ||
            replacementMs !in (boundaryMs + 1)..minOf(1_209_600_000L, boundaryMs + 80))) return
        session.engine.hintSubtitleTiming(boundaryMs, continuous, replacementMs)
    }

    override fun setVolume(volume: Double) {
        checkOpen()
        YlBoundaryValidation.volume(volume)
        this.volume = volume
        applyPlayerVolume()
    }
    private fun applyPlayerVolume() {
        val lease = activeLease
        if (lease != null && !backgrounded && !lease.quiescing && (lease.suspended == null || lease.restoring)) {
            // The audible engine can keep playing throughout a slow replacement
            // prepare. Submit now and include the worker in the handoff fence.
            scope.launch(start = CoroutineStart.UNDISPATCHED) {
                lease.commandWorker { runEngine(lease.session.identity) { setVolume(effectiveVolume()) } }
            }
            return
        }
        // Activation may already have assigned its volume. Resolve the final
        // player after commit or rollback, never write to a released decoder.
        scope.launch { transaction.withLock {
            val current = activeLease ?: return@withLock
            if (!backgrounded && !current.quiescing && current.suspended == null) {
                runEngine(current.session.identity) { setVolume(effectiveVolume()) }
            }
        } }
    }
    override suspend fun stop() {
        cancelLiveModeCommands()
        checkOpen(); audioIntended = false; audioGeneration++; stopping = true; ++operation; pending?.cancel(); leases.cancel(playerId.toString())
        val previous = active
        val previousLease = activeLease
        val pendingBackground = backgroundRelease?.takeIf { it.lease === previousLease }
        val pendingFailure = failedRelease
        // Stop is a presentation/session fence now, independent of native safe-release latency.
        active = null; activeLease = null
        backgroundPlayIntent = null; autoplayPending = null
        releaseAudio()
        reducer.idle()
        stopRelease?.let {
            it.waitForSafeRelease()
            return it.await()
        }
        previous?.engine?.cancelPendingReads()
        val released = cleanup.async {
            transaction.withLock {
                pendingBackground?.let { runCatching { it.completion.await() } }
                pendingFailure?.await()
                previous?.engine?.let { engine ->
                    runCatching { engine.stop() }.exceptionOrNull()?.let { YlFailureMapper().record(it) }
                    releaseEngine(engine).await()
                }
            }
            Unit
        }
        stopRelease = released
        released.invokeOnCompletion { if (stopRelease === released) stopRelease = null }
        previousLease?.let { leases.retire(it, released) }
        released.waitForSafeRelease()
        released.await()
    }
    private fun releaseEngine(engine: YlPlaybackEngineAdapter): Deferred<Unit> = cleanup.async {
        try { engine.dispose().await() }
        catch (error: Throwable) { YlFailureMapper().record(error); throw error }
        finally { owned.remove(engine) }
    }
    override fun close(): Deferred<Unit> {
        closeResult?.let { return it }
        closed = true; audioIntended = false; audioGeneration++; ++operation; pending?.cancel(); scope.cancel(); leases.cancel(playerId.toString())
        val previousLease = activeLease
        val pendingBackground = backgroundRelease
        val pendingFailure = failedRelease
        releaseAudio()
        active?.engine?.cancelPendingReads()
        return cleanup.async {
            transaction.withLock {
                pendingBackground?.let { runCatching { it.completion.await() } }
                val failedClose = runCatching { pendingFailure?.await() }.exceptionOrNull()
                // Safe exceptional completion still requires *every* borrower to finish.
                val failures = owned.toList().map { engine -> async { runCatching { engine.dispose().await() }.exceptionOrNull() } }.awaitAll()
                owned.clear(); active = null
                backgroundPlayIntent = null
                autoplayPending = null
                output.release()
                (failedClose ?: failures.filterNotNull().firstOrNull())?.let { throw it }
                Unit
            }
        }.also { result -> closeResult = result; previousLease?.let { leases.retire(it, result) } }
    }
    private suspend fun awaitBackgroundRelease(identity: YlSessionIdentity, lease: SessionLease) {
        backgroundRelease?.takeIf { it.identity == identity && it.lease === lease }?.completion?.await()
    }
    override fun onForeground() {
        if (closed || !backgrounded) return
        backgrounded = false
        val generation = ++lifecycleGeneration
        foreground.complete(Unit)
        activeLease?.let { resumeForeground(it, generation) }
    }
    private fun resumeForeground(lease: SessionLease, generation: Long, afterLoad: Job? = null) {
        scope.launch {
            // A same-player replacement needs the transaction to prepare and
            // commit. Never wait for it while holding that transaction.
            afterLoad?.join()
            transaction.withLock {
                if (backgrounded || generation != lifecycleGeneration || activeLease !== lease) return@withLock
                // An explicit Play can already have delivered onForeground. A
                // lease rollback only restores the engine and still needs it.
                if (afterLoad != null && !lease.deferredForeground) return@withLock
                val session = lease.session
                var applied = false
                var intent: Pair<YlSessionIdentity, Boolean>? = null
                fun waitForLoad(): Boolean {
                    val load = pending?.takeUnless { it.isCompleted }
                        ?: (if (lease.needsExclusiveLease) leases.pendingVideoLoad() else null)
                        ?: return false
                    lease.deferredForeground = true
                    resumeForeground(lease, generation, load)
                    return true
                }
                runEngine(session.identity) {
                    awaitBackgroundRelease(session.identity, lease)
                    if (backgrounded || generation != lifecycleGeneration || activeLease !== lease) return@runEngine
                    lease.ensureResourcesUsable()
                    intent = backgroundPlayIntent?.takeIf { it.first == session.identity }
                    if (lease.suspended != null && waitForLoad()) return@runEngine
                    // Reopening at EOF cannot resume playback. A late foreground
                    // callback must also respect a competing player's selection.
                    if (lease.completedTimeline != null || lease.deferForPeer(intent?.second == true)) {
                        lease.deferredForeground = true
                        applied = true
                        return@runEngine
                    }
                    if (intent?.second == false) pause()
                    lease.deferredForeground = false
                    if (lease.quiescing || lease.suspended != null) {
                        try {
                            leases.acquire(lease) {}
                        } catch (error: CancellationException) {
                            if (generation != lifecycleGeneration) return@runEngine
                            // Another player can win the decoder during foreground restore.
                            // The cancelled attempt retained its snapshot for explicit Play.
                            if (activeLease !== lease || lease.suspended == null) throw error
                            if (error !is WithdrawnPlay && waitForLoad()) return@runEngine
                            lease.deactivateAfterLeaseTransfer()
                            lease.deferredForeground = true
                            applied = true
                            return@runEngine
                        }
                    }
                    if (backgrounded || generation != lifecycleGeneration || activeLease !== lease) return@runEngine
                    onForeground()
                    if (!backgrounded && generation == lifecycleGeneration && activeLease === lease && backgroundPlayIntent == intent) {
                        if (intent?.second == true) playWithAudio(this)
                        applied = true
                    }
                }
                if (applied && backgroundPlayIntent == intent) backgroundPlayIntent = null
                if (applied && intent != null && autoplayPending == session.identity) autoplayPending = null
            }
        }
    }
    override fun onBackground() {
        if (closed || backgrounded) return
        cancelLiveModeCommands()
        backgrounded = true
        ++lifecycleGeneration
        foreground = CompletableDeferred()
        // A bounce must not erase an explicit command whose foreground application is queued or
        // still suspended. Autoplay is only a fallback when no current-session intent is pending.
        backgroundPlayIntent = backgroundPlayIntent?.takeIf { it.first == active?.identity }
            ?: autoplayPending?.takeIf { it == active?.identity }?.let { it to true }
        ++operation
        // A committed state already owns its reply. Only an uncommitted candidate is cancelled.
        if (!pendingCommitted) pending?.cancel()
        if (!inCommit) leases.cancel(playerId.toString())
        val session = active ?: return
        val lease = activeLease?.takeIf { it.session.identity == session.identity } ?: return
        // A foreground waiting for this release cannot have resumed playback yet, so another
        // background entry shares the same owned release rather than racing a second producer.
        backgroundRelease?.takeIf { it.identity == session.identity && it.lease === lease && !it.completion.isCompleted }
            ?.let { return }
        val quiescence = lease.beginQuiesce()
        // Cleanup ownership survives Load/Stop/close cancellation. It does not wait behind a
        // candidate's disposal or the local command mutex; only resource-acquiring work awaits it.
        val completion = cleanup.async(start = CoroutineStart.LAZY) {
            quiescence.await()
            session.engine.onBackground()
            releaseAudio()
            leases.relinquish(lease)
            if (!closed && backgrounded && active?.identity == session.identity && activeLease === lease) reducer.pauseForLifecycle()
        }
        val pending = BackgroundRelease(session.identity, lease, completion)
        backgroundRelease = pending
        completion.invokeOnCompletion { if (backgroundRelease === pending) backgroundRelease = null }
        completion.start()
    }
    override fun onTrimMemory(level: Int) {
        // The background transaction already releases the engine and fences
        // foreground restore. A second, untracked release can race that restore.
        if (level >= android.content.ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN) {
            onBackground()
            return
        }
        notifyEngines { onTrimMemory(level) }
    }
    override fun onConfigurationChanged() = notifyEngines { onConfigurationChanged() }
    private fun notifyEngines(action: suspend YlPlaybackEngineAdapter.() -> Unit) {
        if (closed) return
        listOfNotNull(active?.engine, candidateEngine).distinct().forEach { engine ->
            scope.launch { runCatching { engine.action() }.exceptionOrNull()?.let { YlFailureMapper().record(it) } }
        }
    }
}
