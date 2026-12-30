package dev.ylplayer.yl_player_android

import android.content.Context
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import dev.ylplayer.yl_player_android.pigeon.*
import io.flutter.view.TextureRegistry
import kotlinx.coroutines.*
import kotlinx.coroutines.android.asCoroutineDispatcher

/** The application Looper for every Media3 call is an explicitly owned worker. Its startup,
 * surface replacement, foreground-mode release and player release execute off main.
 * SurfaceHolder destruction is the one synchronous main-to-worker lifetime barrier.
 * Coordinator, Flutter texture access and the callback ingress remain on main.
 */
@OptIn(UnstableApi::class)
internal class YlMedia3Engine(
    private val context: Context,
    private val identity: YlSessionIdentity,
    private val source: AndroidSourceMessage,
    private val options: AndroidLoadOptionsMessage,
    private val playerOptions: AndroidPlayerOptionsMessage,
    dispatcher: CoroutineDispatcher = Dispatchers.Main,
    private val protectedPlayback: YlProtectedPlayback? = null,
    // Internal clear-content observation seams; the factory still receives Core's codec policy.
    private val renderersFactory: ((Context, YlVideoOutputObserver) -> YlOutputRenderersFactory)? = null,
    private val networkBytes: YlNetworkByteCounter? = if (source.kind == AndroidSourceKind.NETWORK) YlNetworkByteCounter() else null,
    private val surfaceForOutput: ((YlVideoOutput) -> android.view.Surface)? = null,
    private val nativeOutputAvailable: Boolean = false,
) : YlPlaybackEngineAdapter {
    init {
        require(protectedPlayback == null || (renderersFactory == null && surfaceForOutput == null)) {
            "Clear-output observation is unavailable for protected playback"
        }
        YlMedia3Diagnostics.install()
    }
    private val main = CoroutineScope(SupervisorJob() + dispatcher)
    private val cleanup = CoroutineScope(SupervisorJob() + dispatcher)
    private var callback: ((YlSessionIdentity, YlEngineEvent) -> Unit)? = null
    private var publicOutput: YlVideoOutput? = null
    private var nativeView: YlNativeViewBinding? = null
    private var closed = false
    private val nativePort = object : YlNativeOutputPort {
        override suspend fun attach(surface: android.view.Surface, current: () -> Boolean) {
            val output = publicOutput ?: return
            if (closed || !current()) return
            val generation = output.advanceNativeGeneration()
            val displayId = nativeView?.displayId
            onWorker { if (!closed && current()) requireCore().switchNativeOutput(surface, generation, displayId) }
        }
        override fun detachBeforeDestroy() {
            runBlocking { onWorker {
                if (closed) { check(core?.dispose() != false) }
                else core?.parkNativeOutput()
            } }
        }
        override fun failed(error: Throwable) {
            val kind = (error as? YlBoundaryException)?.kind ?: YlFailureKind.PLATFORM_FAILURE
            if (!closed) callback?.invoke(identity, YlEngineEvent.Failed(kind, error))
        }
    }
    private val protectedOutput: YlProtectedViewRegistry.Binding? = protectedPlayback?.let { route ->
        if (route.identity.sessionId != identity.sessionId || source.format != AndroidMediaFormat.DASH) throw YlBoundaryException(YlFailureKind.DRM_CONFIG_INVALID)
        route.registry.register(route.identity, object : YlProtectedOutputPort {
            override suspend fun attach(surface: android.view.Surface, identity: YlOutputIdentity, isCurrent: () -> Boolean) {
                if (closed) throw YlBoundaryException(YlFailureKind.SESSION_STALE)
                val displayId = protectedDisplayId()
                onWorker { if (isCurrent()) requireCore().switchProtectedOutput(surface, identity, displayId) }
            }
            override suspend fun park() { if (!closed) onWorker { core?.parkProtectedOutput() } }
            override fun detachBeforeDestroy() {
                // Native rendering cannot outlive a borrowed holder. No worker action waits on
                // main. The regular background/transaction paths remain suspendable.
                runBlocking { onWorker { requireCore().detachProtectedHolder() } }
            }
        }) { kind -> if (!closed) callback?.invoke(identity, YlEngineEvent.Failed(kind)) }
    }
    private fun protectedDisplayId() = protectedOutput?.claim?.displayId
    override val protectedSurface get() = protectedPlayback?.identity
    override val presentationIdentity get() = protectedOutput?.outputIdentity
    private var protectedDrm: YlMedia3DrmSessionManager? = null
    private var closeResult: CompletableDeferred<Unit>? = null
    private val worker = cleanup.async(Dispatchers.Default) {
        val thread = HandlerThread("yl-media3-${identity.sessionId}")
        thread.start()
        // HandlerThread.getLooper can wait during startup; never call it on main.
        val handler = Handler(thread.looper)
        Worker(thread, handler, handler.asCoroutineDispatcher())
    }
    // These fields are exclusively accessed on the owned worker.
    private var core: YlMedia3Core? = null
    private var privateOutput: YlCandidateVideoOutput? = null
    private val decoderGate = YlInitializedDecoderGate(if (protectedPlayback != null) AndroidDecoderPolicy.HARDWARE_REQUIRED else options.decoderPolicyOverride ?: playerOptions.decoderPolicy)
    private val rtmpRecovery = YlRtmpRecovery()
    override fun markCommitted() { rtmpRecovery.committed = true; protectedOutput?.commit() }
    private var exclusive = true // Main-owned; unknown is conservative until READY track evidence.
    override val needsExclusiveLease get() = exclusive
    override val supportsVideoTrackSelection = true

    override fun registerCallback(callback: (YlSessionIdentity, YlEngineEvent) -> Unit) { this.callback = callback }
    private suspend fun <T> onWorker(action: () -> T): T {
        val owner = worker.await()
        return withContext(owner.dispatcher) {
            check(Looper.myLooper() == owner.handler.looper)
            action()
        }
    }
    override suspend fun prepare() {
        val owner = worker.await()
        onWorker {
            val candidate = YlCandidateVideoOutput(context, protectedPlayback != null).also { privateOutput = it }
            protectedDrm = protectedPlayback?.let { route -> YlMedia3DrmSessionManager(route.identity, route.cbcs, route.timeoutMs, route.exchange) }
            core = YlMedia3Core(context, identity, source, options, createMedia3Configuration(source, options, playerOptions),
                owner.handler, YlEngineVideoOutput(candidate, retainCandidate = nativeOutputAvailable), ::receive, rtmpRecovery, decoderGate::resetForEpoch, protectedDrm = protectedDrm, networkBytes = networkBytes, renderersFactoryOverride = renderersFactory)
            requireCore().initialize()
            requireCore().prepare()
        }
    }
    private fun receive(event: YlEngineEvent) {
        // Immutable value is captured on the worker; no mutable latest session ID is consulted.
        when (event) {
            is YlEngineEvent.Snapshot -> decoderGate.accept(event.value)
            is YlEngineEvent.Failed -> decoderGate.fail(event.kind, event.cause)
            else -> Unit
        }
        val epoch = core?.mediaEpoch
        main.launch {
            if (!closed && (!YlRtmpSourcePolicy.isRtmp(source) || core?.mediaEpoch == epoch)) {
                if (event is YlEngineEvent.Snapshot) { publicOutput?.updateGeometry(event.value.geometry); protectedOutput?.updateGeometry(event.value.geometry) }
                if (event is YlEngineEvent.FirstFrame && event.output == publicOutput?.identity) nativeView?.frame(nativePort)
                if (event is YlEngineEvent.FirstFrame && protectedOutput != null) {
                    protectedOutput.frame(event.output) { if (!closed) callback?.invoke(identity, event) }
                } else callback?.invoke(identity, event)
            }
        }
    }
    override suspend fun activate(output: YlSessionVideoOutput) {
        val readiness = onWorker { decoderGate.reset(); requireCore().initializeDecoder(); decoderGate.ready }
        val prepared = readiness.await()
        protectedDrm?.awaitUsableKeys()
        requireSelectedVideo(prepared)
        if (YlRtmpSourcePolicy.isRtmp(source) && prepared.videoTracks.none { it.isSelected }) throw YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
        exclusive = prepared.videoTracks.isNotEmpty() || prepared.audioTracks.isEmpty()
        attachPublicOutput(output)
    }
    private suspend fun attachPublicOutput(output: YlSessionVideoOutput) {
        if (protectedOutput != null) { protectedOutput.resumePresentation(); return }
        val video = output as YlVideoOutput
        publicOutput = video
        if (nativeView == null) {
            val acquire = video.acquireSessionView
            nativeView = video.nativeView
            if (nativeView == null && acquire != null && source.kind == AndroidSourceKind.FILE &&
                android.os.Build.FINGERPRINT == LOCAL_HDR_FIRMWARE &&
                onWorker { requireCore().prefersLocalHdrView() }) {
                nativeView = acquire()
                onWorker { requireCore().enableLocalHdrView() }
            }
        }
        // Avoid rebuilding the legacy HLS HEVC codec twice if the host
        // already mounted its holder. A late holder still needs the texture.
        val binding = nativeView
        if (video.nativeView != null && onWorker { requireCore().preferDirectHlsOutput() } &&
            video.nativeView.bindAvailable(nativePort)) return
        val surface = surfaceForOutput?.invoke(video) ?: video.borrowSurface() // Main-owned texture access.
        val outputIdentity = video.identity
        // A host may mount its view only after load/FirstFrame. Keep that existing
        // texture startup contract, then negotiate the holder when it is mounted.
        onWorker { requireCore().switchOutput(surface, outputIdentity) }
        binding?.bind(nativePort)
    }
    override suspend fun quiesce(): YlEngineRestorePoint {
        nativeView?.unbind(nativePort)
        protectedOutput?.suspendPresentation()
        return onWorker { requireCore().snapshotRestorePoint().also { requireCore().deactivate() } }
    }
    override suspend fun restore(point: YlEngineRestorePoint, output: YlSessionVideoOutput) {
        val restored = onWorker {
            decoderGate.reset()
            requireCore().restore(point)
            decoderGate.ready
        }
        restored.await()
        protectedDrm?.awaitUsableKeys()
        attachPublicOutput(output)
        // stop() can clear track groups. Reapply the captured selection only after the restored
        // source reports READY and its current groups exist, never against stale TrackGroups.
        point.selectedAudioTrack?.let { track -> onWorker { requireCore().selectAudioTrack(track) } }
    }
    override suspend fun play() = onWorker { requireCore().play() }
    override suspend fun pause() = onWorker { requireCore().pause() }
    override suspend fun pauseForAudioFocus() = onWorker { requireCore().pauseForAudioFocus() }
    override suspend fun seekTo(positionMs: Long) = onWorker { requireCore().seekTo(positionMs) }
    override suspend fun seekToLiveEdge() = onWorker { requireCore().seekToLiveEdge() }
    override suspend fun setPlaybackSpeed(speed: Double) = onWorker { requireCore().setPlaybackSpeed(speed) }
    override suspend fun selectAudioTrack(trackId: String) = onWorker { requireCore().selectAudioTrack(trackId) }
    override suspend fun selectVideoTrack(trackId: String?) = onWorker { requireCore().selectVideoTrack(trackId) }
    override suspend fun setVideoConstraints(constraints: AndroidVideoConstraintsMessage) = onWorker { requireCore().setVideoConstraints(constraints) }
    override suspend fun setLivePlaybackMode(mode: AndroidLivePlaybackMode, requestId: Long) =
        onWorker { requireCore().setLivePlaybackMode(mode, requestId) }
    override fun hintSubtitleTiming(boundaryMs: Long?, continuous: Boolean, replacementMs: Long?) {
        if (closed) return
        main.launch {
            onWorker { core?.hintSubtitleTiming(boundaryMs, continuous, replacementMs) }
        }
    }
    override suspend fun setVolume(volume: Double) = onWorker { requireCore().setVolume(volume) }
    override suspend fun stop() { protectedOutput?.suspendPresentation(); onWorker { requireCore().stop() } }
    override suspend fun onForeground() { onWorker { requireCore().restoreAfterForeground() }; protectedOutput?.resumePresentation() }
    override suspend fun onBackground() { protectedOutput?.suspendPresentation(); onWorker { requireCore().releaseForLifecycle() } }
    override suspend fun onTrimMemory(level: Int) = onWorker {
        handleAndroidTrimMemory(level,
            shrink = { limitVideo -> core?.handleRunningLowMemory(limitVideo) },
            release = { core?.releaseForLifecycle() })
        Unit
    }
    override suspend fun onConfigurationChanged() {
        val output = publicOutput ?: return
        if (nativeView != null) return
        replacePublicVideoOutput(output,
            canRebuild = { onWorker { requireCore().canRebuildOutput() } },
            detach = { onWorker { requireCore().detachOutput() } },
            install = { surface, identity -> onWorker { requireCore().rebuildVideoOutput(surface, identity) } })
    }
    override fun dispose(): Deferred<Unit> {
        closeResult?.let { return it }
        closed = true
        protectedOutput?.retire()
        callback = null
        main.cancel()
        val result = CompletableDeferred<Unit>().also { closeResult = it }
        cleanup.launch {
            try {
                val safe = onWorker {
                    val engine = core
                    if (engine == null) { privateOutput?.releaseAfterAcknowledgedDetach(); true }
                    else engine.dispose()
                }
                if (safe) {
                    nativeView?.unbind(nativePort)
                    val owner = worker.await()
                    owner.handler.quitAfterMedia3Release()
                    withContext(Dispatchers.IO) { owner.thread.join() }
                    nativeView = null
                    publicOutput = null
                    result.complete(Unit)
                }
                // Timeout has no public later acknowledgement in pinned Media3. Keep result pending,
                // worker/private/public resources retained. Registry may still close other players.
            } catch (_: Throwable) {
                // An unexpected native teardown exception provides no output safety evidence either.
            }
        }
        return result
    }
    private fun requireCore() = checkNotNull(core)
    private data class Worker(val thread: HandlerThread, val handler: Handler, val dispatcher: CoroutineDispatcher)
}

internal fun Handler.quitAfterMedia3Release() {
    // release() posts the final analytics events. quitSafely() would run those
    // events but reject the listener messages they enqueue. Register from a
    // posted turn so even an already idle queue wakes up to run the idle handler.
    check(post {
        Looper.myQueue().addIdleHandler {
            looper.quitSafely()
            false
        }
    })
}

internal fun requireSelectedVideo(snapshot: YlEngineSnapshot) {
    val videoUnavailable = snapshot.videoTracks.isNotEmpty() && snapshot.videoTracks.none { it.isSelected }
    val audioUnavailable = snapshot.audioTracks.isNotEmpty() && snapshot.audioTracks.none { it.isSelected }
    if (videoUnavailable || audioUnavailable) {
        throw YlBoundaryException(YlFailureKind.DECODER_UNSUPPORTED)
    }
}

internal fun createMedia3Configuration(
    source: AndroidSourceMessage,
    options: AndroidLoadOptionsMessage,
    playerOptions: AndroidPlayerOptionsMessage,
): PlayerConfiguration {
    YlBoundaryValidation.player(playerOptions)
    YlBoundaryValidation.load(source, options)
    val policy = source.networkPolicy
    return PlayerConfiguration(
        bufferMode = when (options.bufferStrategy.kind) {
            AndroidBufferKind.LOW_LATENCY -> "lowLatency"
            AndroidBufferKind.SMOOTH_PLAYBACK -> "stable"
            else -> "automatic"
        }, decoderPolicy = (options.decoderPolicyOverride ?: playerOptions.decoderPolicy).name,
        minBufferMs = null, maxBufferMs = null, maxBufferBytes = null,
        positionEventIntervalMs = playerOptions.positionUpdateIntervalMs,
        network = NetworkConfiguration(policy?.connectTimeoutMs?.toInt() ?: 10_000,
            policy?.readTimeoutMs?.toInt() ?: 15_000, policy?.maxRetries?.toInt() ?: 3,
            policy?.baseRetryDelayMs ?: 500, policy?.maxRetryDelayMs ?: 8_000, policy?.maxRedirects?.toInt() ?: 5),
        managesAudioSession = false)
}

/** Real create binding. Idle creation allocates no Media3 player or private decoder output. */
internal class YlMedia3SessionFactory(
    private val context: Context,
    private val dispatcher: CoroutineDispatcher = Dispatchers.Main,
    private val protectedViews: YlProtectedViewRegistry? = null,
    private val nativeViews: YlNativeViewRegistry? = null,
    // Optional internal observation factory; recovery policy and protected routing are unchanged.
    private val createFallback: ((YlSessionIdentity, AndroidSourceMessage, AndroidLoadOptionsMessage, AndroidPlayerOptionsMessage) -> YlPlaybackEngineAdapter)? = null,
    private val createEngine: ((YlSessionIdentity, AndroidSourceMessage, AndroidLoadOptionsMessage, AndroidPlayerOptionsMessage) -> YlPlaybackEngineAdapter)? = null,
) : YlPlayerSessionFactory {
    private var nextPlayerId = 0L
    override fun prepare(options: AndroidPlayerOptionsMessage): (TextureRegistry.SurfaceTextureEntry) -> YlPlayerSession {
        YlBoundaryValidation.player(options)
        val playerId = ++nextPlayerId
        return { texture ->
            val native = if (nativeViews != null && android.os.Build.VERSION.SDK_INT in 24..28 &&
                (context.resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_TYPE_MASK) == android.content.res.Configuration.UI_MODE_TYPE_TELEVISION) nativeViews?.register(texture.id()) else null
            YlSessionCoordinator(playerId, options, YlVideoOutput(texture, ownsTexture = false, nativeView = native,
                acquireSessionView = nativeViews?.let { views ->
                    { views.get(texture.id()) ?: views.register(texture.id()) }
                },
                releaseNativeView = { nativeViews?.remove(texture.id()) }),
                object : YlPlaybackEngineFactory {
                  override fun createProtected(identity: YlSessionIdentity, source: AndroidSourceMessage, loadOptions: AndroidLoadOptionsMessage,
                      playback: YlProtectedPlayback): YlPlaybackEngineAdapter =
                      YlMedia3Engine(context, identity, source, loadOptions, options, dispatcher, playback)
                  override fun create(identity: YlSessionIdentity, source: AndroidSourceMessage, loadOptions: AndroidLoadOptionsMessage): YlPlaybackEngineAdapter {

                    val networkBytes = if (source.kind == AndroidSourceKind.NETWORK) YlNetworkByteCounter() else null
                    val primary = createEngine?.invoke(identity, source, loadOptions, options)
                        ?: YlMedia3Engine(context, identity, source, loadOptions, options, dispatcher, networkBytes = networkBytes, nativeOutputAvailable = native != null)
                    return YlManagedAndroidEngine(identity, primary, {
                        createFallback?.invoke(identity, source, loadOptions, options)
                            ?: YlNativeFallbackEngine(context, identity, source, loadOptions, options, dispatcher, networkBytes = networkBytes)
                    }, dispatcher, allowFallback = !YlRtmpSourcePolicy.isRtmp(source) && source.format != AndroidMediaFormat.DASH &&
                        runCatching { java.net.URI(source.locator).path?.lowercase()?.endsWith(".mpd") }.getOrNull() != true)
                } }, dispatcher, audioFocus = { YlSharedAudioFocus.get(context) }, protectedViews = protectedViews)
        }
    }
}

/** Internal route supplied only after DRM bridge admission (3B3). No public wire
 * configuration is silently promoted to this path. */
internal class YlProtectedPlayback(val identity: YlDrmSessionIdentity,
    val registry: YlProtectedViewRegistry, val cbcs: Boolean, val timeoutMs: Long,
    val exchange: suspend (YlDrmKeyRequest) -> ByteArray)
