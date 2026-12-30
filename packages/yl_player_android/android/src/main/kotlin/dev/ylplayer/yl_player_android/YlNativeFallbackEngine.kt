package dev.ylplayer.yl_player_android

import android.content.Context
import android.os.SystemClock
import android.view.Surface
import dev.ylplayer.yl_player_android.pigeon.*
import java.util.concurrent.Executors
import kotlinx.coroutines.*
import kotlinx.coroutines.asCoroutineDispatcher

/** FFmpeg demux + MediaCodec hardware video, with bounded FFmpeg software video/audio fallback. */
internal class YlNativeFallbackEngine(
    private val context: Context,
    private val identity: YlSessionIdentity,
    private val source: AndroidSourceMessage,
    private val options: AndroidLoadOptionsMessage,
    private val playerOptions: AndroidPlayerOptionsMessage,
    private val dispatcher: CoroutineDispatcher = Dispatchers.Main,
    softwareServicesOverride: YlSoftwareDecodeServices? = null,
    private val findHardwareDecoder: (YlNativeStreamInfo) -> String? = { YlHardwareCodecProbe.findVideoDecoder(it, options.decoderPolicyOverride ?: playerOptions.decoderPolicy) },
    // Internal observation seams sample real output; production has no observer.
    private val observePcm: ((YlNativePcmChunk) -> Unit)? = null,
    private val observeVideo: ((Long) -> Unit)? = null,
    // Fresh AudioTrack consumption only; excludes both native estimate and wall fallback.
    // Test observers must return promptly and must not retain production buffers.
    private val observeAudioClock: ((Long) -> Unit)? = null,
    private val seekNative: (YlFfmpegSession, Long) -> Boolean = { native, target -> native.seekTo(target) },
    private val networkBytes: YlNetworkByteCounter? = if (source.kind == AndroidSourceKind.NETWORK) YlNetworkByteCounter() else null,
    private val requiresSurfaceRestart: (String) -> Boolean = { needsLegacyHevcSurfaceRestart(it) },
    private val surfaceForOutput: (YlVideoOutput) -> Surface = { it.borrowSurface() },
) : YlPlaybackEngineAdapter {
    private val softwareServices by lazy { softwareServicesOverride ?: YlSoftwareDecodeServices.production(context) }
    private val events = CoroutineScope(SupervisorJob() + dispatcher)
    // Schedule retries on the same serial worker. A plain executor makes
    // each delay wake a second thread before dispatching back here.
    private val worker = Executors.newSingleThreadScheduledExecutor { task ->
        Thread(task, "yl-ffmpeg-${identity.sessionId}").apply { isDaemon = true }
    }.asCoroutineDispatcher()
    private val scope = CoroutineScope(SupervisorJob() + worker)
    private var callback: ((YlSessionIdentity, YlEngineEvent) -> Unit)? = null
    private var session: YlFfmpegSession? = null
    @Volatile private var input: YlNativeByteSource? = null
    private var closeResult: Deferred<Unit>? = null
    private var video: YlNativeStreamInfo? = null
    private var audio: YlNativeStreamInfo? = null
    private var videoPath = YlNativeVideoPath.UNSUPPORTED
    private var hardwareName: String? = null
    // Planned candidates are not evidence: publish only after successful initialization.
    private var observedDecoderMode = AndroidDecoderMode.UNKNOWN
    private var observedDecoderIdentity: String? = null
    private var av1Port: Av1Port? = null
    private var platformVideo: YlPlatformVideoDecoder? = null
    private var audioOutput: YlPcmAudioOutput? = null
    private val ticks = YlNativeTickSchedule(playerOptions.positionUpdateIntervalMs)
    private var presentationClock: YlVideoPresentationClock? = null
    private var output: YlVideoOutput? = null
    private var outputIdentity: YlOutputIdentity? = null
    private var playbackJob: Job? = null
    private var budgetJob: Job? = null
    private var decodeMonitor: YlSoftwareDecodeMonitor? = null
    private var terminalFailure = false
    private val decoderPolicy = options.decoderPolicyOverride ?: playerOptions.decoderPolicy
    @Volatile private var playing = false
    @Volatile private var closed = false
    private var positionUs = options.startPositionMs?.times(1000) ?: 0
    private var monotonicAnchorNs = 0L
    private var positionAnchorUs = positionUs
    private var speed = 1.0
    private var volume = 1.0
    private var firstFrame = false
    private var firstFrameAtMs = 0L
    private var preparedAtMs = 0L
    private var readyAtMs = 0L
    private val selectedAudioIndex get() = audio?.index ?: -1
    private var playbackGeneration = 0L
    private var softwareTail: YlSoftwareSeekTail? = null
    private var previewDeadlineMs: Long? = null
    private var waitingForResumeKeyFrame = false
    private var initialPositionApplied = false
    /** Read after awaited disposal; reports ownership, not an acoustic-output claim. */
    internal val audioOutputClosed: Boolean get() = audioOutput == null
    override val needsExclusiveLease: Boolean get() = video != null

    override fun registerCallback(callback: (YlSessionIdentity, YlEngineEvent) -> Unit) { this.callback = callback }

    override suspend fun prepare() = prepare(null)
    override suspend fun prepareAfterFailure(point: YlEngineRestorePoint) = prepare(point)

    private suspend fun prepare(resume: YlEngineRestorePoint?) = withContext(worker) {
        preparedAtMs = SystemClock.elapsedRealtime()
        val byteSource = YlNativeByteSourceFactory.create(context, source, options, networkBytes) { retry ->
            emit(YlEngineEvent.Retry(retry.index.toLong(), retry.delayMs, SystemClock.elapsedRealtime(), retry.failure))
        }
        val openingTraffic = events.launch {
            while (isActive && !closed) {
                callback?.invoke(identity, YlEngineEvent.Tick(emptyTimeline(),
                    AndroidMetricsMessage(networkBytesReceived = networkBytes?.bytesReceived)))
                delay(1000)
            }
        }
        input = byteSource
        try {
            if (closed) {
                byteSource.close()
                throw CancellationException("Fallback stopped")
            }
            // nativeOpen performs synchronous AVIO reads. A cancelled load must
            // interrupt those reads before the lease can await worker cleanup.
            suspendCancellableCoroutine<Unit> { pending ->
                pending.invokeOnCancellation { byteSource.cancel() }
                pending.resumeWith(runCatching {
                    // Keep ownership on the worker even if cancellation wins on return.
                    session = YlFfmpegSession.open(byteSource, localFile = source.kind == AndroidSourceKind.FILE)
                })
            }
        } finally {
            openingTraffic.cancel()
        }
        val opened = checkNotNull(session)
        val media = opened.mediaInfo
        video = selectVideo(media.streams)
        audio = if (resume?.selectedAudioTrack == null) {
            media.streams.firstOrNull { it.kind == YlNativeStreamKind.AUDIO && it.codec in supportedAudio }
        } else {
            val stream = resume.fallbackAudio?.resolve(media.streams)
                ?: throw YlBoundaryException(YlFailureKind.TRACK_NOT_FOUND)
            requireSupportedAudio(stream)
        }
        video?.let { stream ->
            hardwareName = findHardwareDecoder(stream)
            videoPath = YlNativePlaybackPlanner(
                admittedSoftware = softwareServices::isAdmitted,
                admittedPlatformAv1 = { YlPlatformAv1.available(context, it, decoderPolicy) },
            ) { hardwareName != null }.chooseVideoPath(stream)
            if (decoderPolicy == AndroidDecoderPolicy.HARDWARE_REQUIRED) {
                if (videoPath != YlNativeVideoPath.HARDWARE) throw YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
            }
            if (videoPath == YlNativeVideoPath.UNSUPPORTED) throw YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
        }
        if (video == null && audio == null) throw YlBoundaryException(YlFailureKind.DECODER_UNSUPPORTED)
        audio?.let { audioOutput = YlPcmAudioOutput(opened, it, observePcm) }
        emitSnapshot(AndroidPlaybackStatus.LOADING, reachedReady = false)
    }

    private fun selectVideo(streams: List<YlNativeStreamInfo>): YlNativeStreamInfo? {
        val constraints = options.videoConstraints
        return streams.filter { it.kind == YlNativeStreamKind.VIDEO }
            .filter { constraints.maxWidth == null || it.width <= constraints.maxWidth }
            .filter { constraints.maxHeight == null || it.height <= constraints.maxHeight }
            .filter { constraints.maxBitrate == null || it.bitrate <= 0 || it.bitrate <= constraints.maxBitrate }
            .maxByOrNull { it.width.toLong() * it.height }
            ?: streams.firstOrNull { it.kind == YlNativeStreamKind.VIDEO }
    }

    override suspend fun activate(output: YlSessionVideoOutput) = activate(output, null)
    override suspend fun activateAfterFailure(output: YlSessionVideoOutput, point: YlEngineRestorePoint) =
        activate(output, point)

    private suspend fun activate(output: YlSessionVideoOutput, resume: YlEngineRestorePoint?) = withContext(worker) {
        val public = output as YlVideoOutput
        val surface = surfaceForOutput(public)
        this@YlNativeFallbackEngine.output = public
        outputIdentity = public.identity
        configureVideo(surface)
        if (!initialPositionApplied) {
            // Apply either the original start offset or the interrupted
            // position, never both. A fresh demuxer already starts at zero.
            val native = requireSession()
            when {
                resume == null -> if (positionUs > 0) seekAndReset(positionUs)
                resume.liveEdge && native.isLivePlaylist -> seekToLiveEdge()
                !resume.liveEdge && !isLive && native.mediaInfo.seekable && resume.positionMs > 0 ->
                    seekAndReset(resume.positionMs * 1000)
                else -> {
                    positionUs = 0
                    positionAnchorUs = 0
                }
            }
            initialPositionApplied = true
        }
        val stream = video
        val converter = platformVideo?.converter
        if (stream != null && converter != null && YlPlatformAv1.needsNativeSurface(stream)) {
            withContext(dispatcher) {
                val binding = public.acquireSessionView?.invoke() ?: throw YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
                val port = Av1Port(binding, converter, android.util.Size(stream.width, stream.height))
                av1Port = port
                binding.bind(port)
            }
        }
        stream?.let { public.updateGeometry(geometry(it)) }
        readyAtMs = SystemClock.elapsedRealtime()
        emitSnapshot(AndroidPlaybackStatus.READY, reachedReady = true)
        ensureLoop()
    }

    private inner class Av1Port(
        val binding: YlNativeViewBinding,
        private val renderer: YlAv1Bt709Renderer,
        override val bufferSize: android.util.Size,
    ) : YlNativeOutputPort {
        override suspend fun attach(surface: Surface, current: () -> Boolean) = withContext(worker) {
            if (closed || av1Port !== this@Av1Port) return@withContext
            renderer.attach(surface, current) {
                events.launch { if (current()) binding.frame(this@Av1Port) }
            }
        }

        override fun detachBeforeDestroy() = renderer.detach()

        override fun failed(error: Throwable) {
            scope.launch { if (av1Port === this@Av1Port) failOnce(error) }
        }
    }

    private fun configureVideo(surface: Surface) {
        observedDecoderMode = AndroidDecoderMode.UNKNOWN
        observedDecoderIdentity = null
        val stream = video ?: return
        val native = requireSession()
        presentationClock = audioOutput?.let {
            YlVideoPresentationClock(if (paceAv1Output) YlPlatformAv1.frameDurationUs(stream) else 0L)
        }
        if (videoPath == YlNativeVideoPath.PLATFORM_AV1) {
            val permit = YlPlatformAv1.acquire(context).also { decodeMonitor = it }
            native.limitPacketBytes(permit.limits.maxPacketBytes)
            permit.measured {
                platformVideo = YlPlatformVideoDecoder(stream, surface, YlPlatformAv1.NAME, stream.codecConfig,
                    cancelled = { closed }, observePresented = ::onVideoPresented, decoderPolicy = decoderPolicy, av1 = permit)
            }
            observedDecoderMode = checkNotNull(platformVideo).decoderMode
            observedDecoderIdentity = checkNotNull(platformVideo).decoderIdentity
        }
        if (videoPath == YlNativeVideoPath.HARDWARE) {
            val configured = native.configureHardwareVideo(stream.index)
            if (configured) {
                platformVideo = runCatching {
                    YlPlatformVideoDecoder(stream, surface, checkNotNull(hardwareName), native.hardwareCodecConfig(), cancelled = { closed }, observePresented = ::onVideoPresented, decoderPolicy = decoderPolicy)
                }.getOrNull()
            }
            if (platformVideo == null) {
                val allowSoftware = decoderPolicy != AndroidDecoderPolicy.HARDWARE_REQUIRED &&
                    YlNativePlaybackPlanner(admittedSoftware = softwareServices::isAdmitted) { false }.chooseVideoPath(stream) == YlNativeVideoPath.SOFTWARE
                if (!allowSoftware) throw YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
                videoPath = YlNativeVideoPath.SOFTWARE
                hardwareName = null
            } else {
                observedDecoderMode = platformVideo?.decoderMode ?: AndroidDecoderMode.UNKNOWN
                observedDecoderIdentity = platformVideo?.decoderIdentity
            }
        }
        if (videoPath == YlNativeVideoPath.SOFTWARE) {
            val lease = decodeMonitor as? YlSoftwareDecodeLease ?: softwareServices.acquire(stream).also { decodeMonitor = it }
            if (!native.configureSoftwareVideo(stream.index, surface, lease)) throw YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
            observedDecoderMode = AndroidDecoderMode.SOFTWARE
            observedDecoderIdentity = "ffmpeg-${stream.codec.name.lowercase()}"
        }
        val monitor = decodeMonitor ?: return
        if (budgetJob == null) budgetJob = scope.launch {
            try { while (isActive && !closed) { delay(monitor.observationIntervalMs); monitor.observe() } }
            catch (_: CancellationException) { }
            catch (error: Throwable) { failOnce(error) }
        }
    }

    private fun ensureLoop() {
        if (playbackJob?.isActive == true) return
        playbackJob = scope.launch {
            try {
                val pendingCodecVideo = ArrayDeque<YlNativePacket>()
                val softwareVideoFrames = if (videoPath == YlNativeVideoPath.SOFTWARE) {
                    YlSoftwareVideoFrames(
                        decodeFrameTimestamps = { requireSession().decodeSoftwareVideo(it) },
                        renderNextFrame = { pts ->
                            requireSession().renderSoftwareVideoFrame().also { if (it) onVideoPresented(pts) }
                        },
                        finishDecoding = { requireSession().finishSoftwareVideo() },
                    )
                } else {
                    null
                }
                var generation = playbackGeneration
                val presentation = presentationClock
                val pressureFrameUs = video?.takeIf { paceAv1Output && !isLive }
                    ?.let(YlPlatformAv1::pressureFrameUs)
                var previousPacketNs: Long? = null
                var videoInputEnded = false
                var lastProgressMs = SystemClock.elapsedRealtime()
                while (isActive && !closed) {
                    val preview = previewDeadlineMs?.let { SystemClock.elapsedRealtime() < it } == true
                    if (!playing && !preview) {
                        if (previewDeadlineMs != null) {
                            previewDeadlineMs = null
                            platformVideo?.discardSeekOutput()
                        }
                        delay(10)
                        lastProgressMs = SystemClock.elapsedRealtime()
                        continue
                    }
                    if (generation != playbackGeneration) {
                        pendingCodecVideo.clear()
                        presentation?.reset()
                        videoInputEnded = false
                        previousPacketNs = null
                        lastProgressMs = SystemClock.elapsedRealtime()
                        softwareVideoFrames?.clear()
                        generation = playbackGeneration
                    }
                    // Match Media3's position cadence, independent of packet rate and
                    // including periods spent waiting for AudioTrack to accept PCM.
                    if (!preview) emitTickIfDue(generation)
                    val audio = audioOutput
                    if (audio?.drainedBeforeGap == true) {
                        // Continue from the last picture until the next PCM is due.
                        positionAnchorUs = currentPositionUs()
                        monotonicAnchorNs = System.nanoTime()
                        audio.prepareAfterGap()
                        presentation?.reset()
                    }
                    if (preview && softwareVideoFrames != null) {
                        // FFmpeg already discards preroll before the seek target. The
                        // paused clock cannot reach the next frame's exact timestamp.
                        if (softwareVideoFrames.bufferedCount > 0) {
                            softwareVideoFrames.renderNext()
                            markFirstFrame(1)
                            previewDeadlineMs = null
                            continue
                        }
                        if (videoInputEnded) {
                            previewDeadlineMs = null
                            continue
                        }
                    } else if (preview && !paceAv1Output) {
                        // Hardware normally feeds packets against the running audio clock.
                        // While paused, feed one at a time until a target picture is ready.
                        val codec = checkNotNull(platformVideo)
                        val rendered = codec.pumpOutput(pendingCodecVideo, positionUs, videoInputEnded, preview = true)
                        if (rendered || codec.drained) {
                            if (rendered) markFirstFrame(1)
                            previewDeadlineMs = null
                            continue
                        }
                        if (videoInputEnded || pendingCodecVideo.isNotEmpty()) {
                            delay(AUDIO_DRAIN_RETRY_MS)
                            continue
                        }
                    } else if (paceAv1Output) {
                        val codec = checkNotNull(platformVideo)
                        val before = pendingCodecVideo.size
                        // A video-only stream already has a speed-adjusted monotonic
                        // clock. Only AudioTrack consumption needs interpolation.
                        val masterUs = if (preview) positionUs else currentPositionUs(includeTail = false)
                        audio?.startIfDue(masterUs)
                        val clock = if (preview || audio == null) masterUs else {
                            val drained = (videoInputEnded || before >= codec.pendingLimit) &&
                                !audio.hasPendingData && !audio.hasQueuedPlayback
                            checkNotNull(presentation).dueUs(masterUs, System.nanoTime(), speed, drained)
                        }
                        val monitor = checkNotNull(decodeMonitor)
                        val start = System.nanoTime()
                        val rendered = codec.pumpOutput(pendingCodecVideo, clock, videoInputEnded,
                            normalSpeedNs = if (speed == 1.0) start else null, preview = preview)
                        val elapsed = System.nanoTime() - start
                        // Record each packet submission and any overlong call. Polls waiting
                        // for a frame use the periodic monitor, not two samples per loop.
                        if (pendingCodecVideo.size < before || elapsed > monitor.limits.maxDecodeWallNs) {
                            monitor.observe(elapsed)
                        }
                        if (rendered) markFirstFrame(1)
                        if (preview && (rendered || codec.drained)) {
                            previewDeadlineMs = null
                            continue
                        }
                        val blocked = videoInputEnded || pendingCodecVideo.size >= codec.pendingLimit
                        if (rendered || !blocked || pendingCodecVideo.size < before) {
                            lastProgressMs = SystemClock.elapsedRealtime()
                        }
                        if (preview && blocked) {
                            delay(AUDIO_DRAIN_RETRY_MS)
                            continue
                        }
                        if (blocked && (!codec.drained || audio?.awaitingStart == true) && audio?.hasPendingData != true) {
                            if (SystemClock.elapsedRealtime() - lastProgressMs >= 5_000L) {
                                throw YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
                            }
                            delay(AUDIO_DRAIN_RETRY_MS)
                            continue
                        }
                    } else startPendingAudio()
                    if (audioOutput?.hasPendingData == true) {
                        val written = audioOutput?.drainPending() ?: 0
                        drainDueVideo(pendingCodecVideo)
                        softwareVideoFrames?.let { markFirstFrame(it.renderDue(currentPositionUs())) }
                        if (!preview) positionUs = currentPositionUs()
                        if (written == 0) {
                            // At 1x the qualified AV1 streams are at most 30 fps.
                            // Half a frame still gives the worker two chances to
                            // present a picture while the PCM queue is full.
                            delay(if (paceAv1Output && speed == 1.0) 16L else AUDIO_DRAIN_RETRY_MS)
                        } else yield()
                        continue
                    }
                    val packet = if (videoInputEnded) null else requireSession().readPacket()
                    if (packet == null) {
                        if (softwareVideoFrames != null && !videoInputEnded) {
                            // Check delayed pictures before retrying a seek inside
                            // the last frame. Never rewind the public or PCM clock.
                            softwareVideoFrames.finish()
                            val candidate = softwareTail?.takeAtEnd(firstFrame, softwareVideoFrames.bufferedCount)
                            if (candidate != null && seekNative(requireSession(), candidate)) continue
                            videoInputEnded = true
                            if (preview) continue
                        } else if ((paceAv1Output || preview) && !videoInputEnded) {
                            videoInputEnded = true
                            lastProgressMs = SystemClock.elapsedRealtime()
                            continue
                        }
                        audio?.finishSegment()
                        while (pendingCodecVideo.isNotEmpty() && playing) {
                            if (!renderWhenDue(pendingCodecVideo.first(), generation)) break
                            pendingCodecVideo.removeFirst()
                        }
                        if (generation != playbackGeneration || closed) continue
                        if (!paceAv1Output) platformVideo?.let { markFirstFrame(if (it.finish()) 1 else 0) }
                        softwareVideoFrames?.let { frames ->
                            while (frames.bufferedCount > 0 && playing && generation == playbackGeneration) renderSoftwareWhenDue(frames, generation)
                        }
                        while (playing && !closed && generation == playbackGeneration && audioOutput?.hasQueuedPlayback == true) {
                            startPendingAudio()
                            emitTickIfDue(generation)
                            delay(AUDIO_DRAIN_RETRY_MS)
                        }
                        if (!playing || closed || generation != playbackGeneration) continue
                        if (paceAv1Output || presentation?.tail == true) positionUs = currentPositionUs()
                        playing = false; audioOutput?.pause(); emitSnapshot(AndroidPlaybackStatus.COMPLETED, true); break
                    }
                    try { when (packet.streamIndex) {
                        selectedAudioIndex -> {
                            // The first pass already supplied all audio through EOF.
                            if (softwareTail?.readingVideoOnly == true) continue
                            val afterTail = !paceAv1Output && presentation?.tail == true
                            val programmeUs = if (video != null) currentPositionUs() else null
                            // A final old audio packet can be interleaved after a
                            // long video run. Decode for continuity, but don't
                            // hand the clock back to already presented samples.
                            audio?.consume(packet, programmeUs, trimToProgramme = afterTail,
                                padShortOpusGaps = paceAv1Output && !isLive)
                            // A nonblocking write can avoid an extra pass through the codec.
                            if (paceAv1Output) audio?.drainPending()
                            if (afterTail && audio?.hasPendingData == true && !audio.drainedBeforeGap) {
                                presentation.reset()
                            }
                            drainDueVideo(pendingCodecVideo)
                            softwareVideoFrames?.let { markFirstFrame(it.renderDue(currentPositionUs())) }
                        }
                        video?.index -> {
                            if (waitingForResumeKeyFrame) {
                                if (!packet.keyFrame) continue
                                waitingForResumeKeyFrame = false
                            }
                            // Drain queued pictures instead of decoding ahead during a CPU
                            // burst. Keep the wait bounded even if another thread is busy.
                            val monitor = decodeMonitor
                            var waits = 0
                            while (monitor?.budget?.cpuPressure == true && waits++ < 8 && playing &&
                                generation == playbackGeneration && !closed) {
                                softwareVideoFrames?.let { markFirstFrame(it.renderDue(currentPositionUs())) }
                                drainDueVideo(pendingCodecVideo)
                                if (pressureFrameUs != null && speed == 1.0) {
                                    val backoffMs = if (source.kind == AndroidSourceKind.NETWORK) {
                                        YlPlatformAv1.networkBackoffMs(monitor.budget.pressureHeadroomNs)
                                    } else 0L
                                    val leadUs = if (source.kind == AndroidSourceKind.NETWORK && video?.height == 1080) {
                                        audio?.consumedPositionUs()?.let { packet.presentationTimeUs - it }
                                    } else null
                                    val pacingMs = YlPlatformAv1.pressureDelayMs(
                                        pressureFrameUs, previousPacketNs, System.nanoTime(), leadUs)
                                    delay(pacingMs + backoffMs)
                                    previousPacketNs = System.nanoTime()
                                    break
                                }
                                delay(16)
                                // Each AV1 submission is measured in the pump. Return to
                                // it after one wait so pending PCM and video can advance.
                                if (paceAv1Output) break
                                monitor.observe()
                            }
                            if (generation != playbackGeneration || closed) continue
                            if (softwareVideoFrames != null) {
                                while (softwareVideoFrames.bufferedCount >= MAX_SOFTWARE_VIDEO_FRAMES && generation == playbackGeneration) {
                                    renderSoftwareWhenDue(softwareVideoFrames, generation)
                                }
                                if (generation != playbackGeneration || closed) continue
                                if (!firstFrame) softwareTail?.observe(packet)
                                softwareVideoFrames.decode(packet)
                                if (!preview) markFirstFrame(softwareVideoFrames.renderDue(currentPositionUs()))
                            } else {
                                pendingCodecVideo.addLast(packet)
                                drainDueVideo(pendingCodecVideo)
                                if (pendingCodecVideo.size > MAX_PENDING_CODEC_PACKETS) {
                                    if (renderWhenDue(pendingCodecVideo.first(), generation)) pendingCodecVideo.removeFirst()
                                }
                            }
                        }
                    }
                    } finally { packet.close() }
                    if (!preview) positionUs = currentPositionUs()
                    yield()
                }
            } catch (_: CancellationException) {
                Unit
            } catch (error: Throwable) {
                failOnce(error)
            }
        }
    }

    private val paceAv1Output get() = videoPath == YlNativeVideoPath.PLATFORM_AV1

    // A short delayed track can fit entirely in AudioTrack before EOF.
    // Keep checking its start time even when no further packets will arrive.
    private fun startPendingAudio() {
        val audio = audioOutput ?: return
        if (audio.awaitingStart) audio.startIfDue(currentPositionUs(includeTail = false))
    }

    private fun emitTickIfDue(generation: Long) {
        if (ticks.due(SystemClock.elapsedRealtime(), generation)) {
            emit(YlEngineEvent.Tick(timeline(), metrics()))
        }
    }

    private fun onVideoPresented(pts: Long) {
        presentationClock?.presented(pts)
        observeVideo?.invoke(pts)
    }

    private fun drainDueVideo(pending: ArrayDeque<YlNativePacket>) {
        if (paceAv1Output || previewDeadlineMs != null) return
        while (pending.isNotEmpty()) {
            val packet = pending.first()
            val clockUs = currentPositionUs()
            if (YlVideoPacingPolicy.action(packet.presentationTimeUs, clockUs) == YlVideoPacingAction.WAIT) {
                if (!firstFrame && audioOutput != null) platformVideo?.primeFirstPacket(packet, clockUs)
                return
            }
            renderVideo(pending.removeFirst())
        }
    }

    /** A suspended render belongs to the generation that removed/read its packet.
     * Pause retains it; seek invalidates it before it can reach the new decoder. */
    private suspend fun awaitPresentation(pts: Long, generation: Long): Boolean {
        while (!closed && generation == playbackGeneration) {
            if (!playing) { delay(10); continue }
            if (pts == Long.MIN_VALUE) return true
            startPendingAudio()
            emitTickIfDue(generation)
            // Only a full video queue or EOF can block the demuxer here. Once
            // PCM has actually drained the head cannot advance until we render.
            // Wall time schedules pictures but never advances public progress.
            val drained = audioOutput?.drainedPositionUs()
            val clockUs = if (drained != null) {
                checkNotNull(presentationClock).dueUs(drained, System.nanoTime(), speed, audioDrained = true)
            } else currentPositionUs()
            if (YlVideoPacingPolicy.action(pts, clockUs) == YlVideoPacingAction.PRESENT) return true
            delay(((pts - clockUs) / 1000).coerceIn(1, 20))
        }
        return false
    }

    private suspend fun renderWhenDue(packet: YlNativePacket, generation: Long): Boolean {
        if (!awaitPresentation(packet.presentationTimeUs, generation)) return false
        renderVideo(packet)
        return true
    }

    private suspend fun renderSoftwareWhenDue(frames: YlSoftwareVideoFrames, generation: Long) {
        val pts = frames.nextPresentationTimeUs ?: return
        if (awaitPresentation(pts, generation)) {
            frames.renderNext()
            markFirstFrame(1)
        }
    }

    private fun renderVideo(packet: YlNativePacket) {
        val codec = platformVideo ?: return
        val rendered = decodeMonitor?.measured { codec.consume(packet) } ?: codec.consume(packet)
        if (rendered) markFirstFrame(1)
    }

    private fun markFirstFrame(renderedCount: Int) {
        if (renderedCount > 0 && !firstFrame) {
            firstFrame = true
            firstFrameAtMs = SystemClock.elapsedRealtime()
            outputIdentity?.let { emit(YlEngineEvent.FirstFrame(it, firstFrameAtMs)) }
        }
    }

    override suspend fun play() = withContext(worker) {
        previewDeadlineMs = null
        positionAnchorUs = currentPositionUs()
        monotonicAnchorNs = System.nanoTime()
        playing = true
        audioOutput?.play()
        emitSnapshot(AndroidPlaybackStatus.PLAYING, true)
        ensureLoop()
    }
    override suspend fun pause() = withContext(worker) {
        positionUs = currentPositionUs()
        presentationClock?.reanchor()
        playing = false
        audioOutput?.pause()
        emitSnapshot(AndroidPlaybackStatus.PAUSED, true)
    }
    override suspend fun seekTo(positionMs: Long) = withContext(worker) {
        val targetUs = positionMs.coerceAtLeast(0) * 1000
        seekAndReset(targetUs)
        val softwareReady = videoPath == YlNativeVideoPath.SOFTWARE && decodeMonitor != null
        if (!playing && (platformVideo != null || softwareReady) && !isLive && requireSession().mediaInfo.seekable) {
            startPausedPreview()
        }
        emitSnapshot(if (playing) AndroidPlaybackStatus.PLAYING else AndroidPlaybackStatus.PAUSED, true)
    }
    private fun startPausedPreview() {
        // Share the playback pump and its bounded queues. A full paused
        // AudioTrack or a missing picture must not keep polling forever.
        previewDeadlineMs = SystemClock.elapsedRealtime() + 1_500L
        ensureLoop()
    }

    /** Worker-confined programme-time transaction shared by initial positioning,
     * explicit seek and audio replacement. */
    private fun seekAndReset(targetUs: Long) {
        if (!seekNative(requireSession(), targetUs)) throw YlBoundaryException(YlFailureKind.SOURCE_INVALID)
        resetOutputTimeline(targetUs)
    }
    private fun resetOutputTimeline(targetUs: Long, flushHardware: Boolean = true) {
        previewDeadlineMs = null
        softwareTail = if (targetUs > 0 && videoPath == YlNativeVideoPath.SOFTWARE &&
            !isLive && requireSession().mediaInfo.seekable) YlSoftwareSeekTail(targetUs) else null
        presentationClock?.reset()
        if (flushHardware) platformVideo?.let { decoder ->
            val info = requireSession().mediaInfo
            if (targetUs > 0 && paceAv1Output && !isLive && info.seekable) {
                decoder.flush(targetUs, YlPlatformAv1.frameDurationUs(checkNotNull(video)), info.durationUs)
            } else decoder.flush(targetUs)
        }
        audioOutput?.flush(targetUs)
        requireSession().flush()
        playbackGeneration++
        waitingForResumeKeyFrame = false
        positionUs = targetUs
        positionAnchorUs = targetUs
        monotonicAnchorNs = System.nanoTime()
        firstFrame = false
        firstFrameAtMs = 0L
    }
    override suspend fun seekToLiveEdge() = withContext(worker) {
        val native = requireSession()
        if (!native.isLivePlaylist) throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)
        if (!seekNative(native, Long.MAX_VALUE)) throw YlBoundaryException(YlFailureKind.SOURCE_INVALID)
        resetOutputTimeline(0)
    }
    override suspend fun setPlaybackSpeed(speed: Double) = withContext(worker) {
        positionUs = currentPositionUs(); positionAnchorUs = positionUs; monotonicAnchorNs = System.nanoTime()
        presentationClock?.reanchor()
        this@YlNativeFallbackEngine.speed = speed; audioOutput?.setSpeed(speed)
        Unit
    }
    private fun requireSupportedAudio(stream: YlNativeStreamInfo): YlNativeStreamInfo {
        if (stream.codec !in supportedAudio) throw YlBoundaryException(YlFailureKind.DECODER_UNSUPPORTED)
        return stream
    }
    private fun audioStream(trackId: String): YlNativeStreamInfo {
        val stream = requireSession().mediaInfo.streams.firstOrNull {
            it.kind == YlNativeStreamKind.AUDIO && trackId == "ffmpeg-audio-${it.index}"
        } ?: throw YlBoundaryException(YlFailureKind.TRACK_NOT_FOUND)
        return requireSupportedAudio(stream)
    }
    override suspend fun selectAudioTrack(trackId: String) = withContext(worker) {
        val stream = audioStream(trackId)
        if (stream.index == selectedAudioIndex) return@withContext
        val targetUs = currentPositionUs().coerceAtLeast(0)
        val native = requireSession()
        // A rejected seek must not destroy the selected audio output.
        if (!seekNative(native, targetUs)) throw YlBoundaryException(YlFailureKind.SOURCE_INVALID)
        try {
            replaceAudio(stream)
        } catch (error: Throwable) {
            // Codec configuration can replace native audio state before failing.
            // Restore the prior stream at the same programme point or terminate.
            if (audio?.let { native.configureSoftwareAudio(it.index) } == true) resetOutputTimeline(targetUs)
            else failOnce(error)
            throw error
        }
        resetOutputTimeline(targetUs)
        if (playing) audioOutput?.play()
        emitSnapshot(if (playing) AndroidPlaybackStatus.PLAYING else AndroidPlaybackStatus.PAUSED, true)
    }
    private fun replaceAudio(stream: YlNativeStreamInfo) {
        val replacement = YlPcmAudioOutput(requireSession(), stream, observePcm).also {
            it.setVolume(volume)
            it.setSpeed(speed)
        }
        audioOutput?.close()
        audioOutput = replacement
        audio = stream
    }
    override suspend fun setVideoConstraints(constraints: AndroidVideoConstraintsMessage) {
        val stream = video ?: return
        if ((constraints.maxWidth != null && stream.width > constraints.maxWidth) ||
            (constraints.maxHeight != null && stream.height > constraints.maxHeight) ||
            (constraints.maxBitrate != null && stream.bitrate > constraints.maxBitrate)) {
            throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)
        }
    }
    override suspend fun setVolume(volume: Double) = withContext(worker) {
        this@YlNativeFallbackEngine.volume = volume; audioOutput?.setVolume(volume)
        Unit
    }
    override fun cancelPendingReads() {
        closed = true
        input?.cancel()
    }
    override suspend fun stop() { cancelPendingReads(); closePlayback() }
    override suspend fun quiesce(): YlEngineRestorePoint = withContext(worker) {
        positionUs = currentPositionUs()
        val point = YlEngineRestorePoint(positionUs / 1000, isLive,
            playing, audio?.let { "ffmpeg-audio-${it.index}" }, video?.let { listOf("ffmpeg-video-${it.index}") }.orEmpty(),
            speed, volume, options.videoConstraints.maxWidth, options.videoConstraints.maxHeight, options.videoConstraints.maxBitrate)
        playing = false
        audioOutput?.pause()
        previewDeadlineMs = null
        // A paused MediaCodec still owns the Surface's producer connection.
        // Release it before acknowledging the handoff. Restore will activate
        // a fresh codec on the same output and seek the retained demuxer.
        if (platformVideo != null) {
            stopVideoWorker()
            decodeMonitor?.close()
            decodeMonitor = null
            output = null
            outputIdentity = null
        }
        point
    }
    override suspend fun restore(point: YlEngineRestorePoint, output: YlSessionVideoOutput) = withContext(worker) {
        // A suspended selection shares the restore seek, including on live inputs.
        point.selectedAudioTrack?.let { trackId ->
            val stream = audioStream(trackId)
            if (stream.index != selectedAudioIndex) replaceAudio(stream)
        }
        activate(output)
        val native = requireSession()
        when {
            point.liveEdge && native.isLivePlaylist -> seekToLiveEdge()
            !point.liveEdge && native.mediaInfo.seekable -> seekTo(point.positionMs)
            else -> {
                // Keep the demux cursor and queued audio. A new decoder cannot
                // use inter frames whose references belonged to the old codec.
                playbackGeneration++
                waitingForResumeKeyFrame = video != null
                firstFrame = false
                firstFrameAtMs = 0L
            }
        }
        setPlaybackSpeed(point.speed)
        setVolume(point.volume)
        if (point.playbackIntended) play() else pause()
    }
    override suspend fun onForeground() = Unit
    override suspend fun onBackground() = pause()
    override suspend fun onTrimMemory(level: Int) = Unit
    override suspend fun onConfigurationChanged() = withContext(worker) {
        val public = output ?: return@withContext
        if (terminalFailure || closed || session == null) return@withContext
        val surface = public.recreateBorrowedSurface()
        val decoder = platformVideo
        if (decoder != null) {
            try {
                val targetUs = currentPositionUs().coerceAtLeast(0)
                if (decoder.replaceSurface(surface, targetUs, requiresSurfaceRestart)) {
                    firstFrame = false
                    firstFrameAtMs = 0L
                    val native = requireSession()
                    if (!isLive && native.mediaInfo.seekable && seekNative(native, targetUs)) {
                        // The new codec already has fresh CSD and the presentation floor.
                        resetOutputTimeline(targetUs, flushHardware = false)
                    }
                    // Forward-only inputs keep their audio clock and resume at the next keyframe.
                }
            } catch (error: Exception) {
                failOnce(error)
                closePlayback()
                return@withContext
            }
        } else video?.let { stream ->
            val native = requireSession()
            val targetUs = (if (playing) currentPositionUs() else positionUs).coerceAtLeast(0)
            val refresh = playing || firstFrame || previewDeadlineMs != null
            if (!native.configureSoftwareVideo(stream.index, surface, decodeMonitor as YlSoftwareDecodeLease)) {
                throw YlBoundaryException(YlFailureKind.PLATFORM_FAILURE)
            }
            // Replacing the EGL output also recreates FFmpeg's decoder. The
            // retained demux cursor can be beyond the last random access point.
            if (refresh && playbackJob?.isActive == true && !isLive && native.mediaInfo.seekable &&
                seekNative(native, targetUs)) {
                resetOutputTimeline(targetUs)
                if (!playing) startPausedPreview()
            } else {
                softwareTail = null
                playbackGeneration++
                waitingForResumeKeyFrame = true
                previewDeadlineMs = null
                firstFrame = false
                firstFrameAtMs = 0L
            }
        }
        public.acknowledgeReplacement(surface)
        outputIdentity = public.identity
    }

    private suspend fun stopVideoWorker() {
        previewDeadlineMs = null
        budgetJob?.cancel(); budgetJob = null
        playbackJob?.cancel(); playbackJob = null
        av1Port?.let { port ->
            av1Port = null
            withContext(NonCancellable + dispatcher) { port.binding.unbind(port) }
        }
        platformVideo?.close(); platformVideo = null
    }

    private suspend fun closePlayback() = withContext(worker) {
        playing = false
        stopVideoWorker()
        audioOutput?.close(); audioOutput = null
        session?.close(); session = null
        input = null
        decodeMonitor?.close(); decodeMonitor = null
    }
    @Synchronized override fun dispose(): Deferred<Unit> {
        closeResult?.let { return it }
        val result = CompletableDeferred<Unit>()
        closeResult = result
        cancelPendingReads()
        scope.launch {
            runCatching { closePlayback() }.onSuccess { result.complete(Unit) }.onFailure(result::completeExceptionally)
            events.cancel(); scope.cancel(); worker.close()
        }
        return result
    }

    /** Sample the real playback head on its owning worker, including while draining or paused. */
    internal suspend fun sampleAudioHead(): Pair<Long, Long>? = withContext(worker) {
        audioOutput?.consumedPositionUs()?.let { it to SystemClock.elapsedRealtimeNanos() / 1000 }
    }

    private fun currentPositionUs(includeTail: Boolean = true): Long {
        if (paceAv1Output) audioOutput?.consumedPositionUs()?.let { head ->
            observeAudioClock?.invoke(head)
            return if (includeTail) presentationClock?.positionUs(head) ?: head else head
        }
        audioOutput?.positionUs()?.let { audioPosition ->
            if (observeAudioClock != null) audioOutput?.consumedPositionUs()?.let(observeAudioClock)
            return if (includeTail) presentationClock?.positionUs(audioPosition) ?: audioPosition else audioPosition
        }
        return if (playing && monotonicAnchorNs != 0L) {
            positionAnchorUs + ((System.nanoTime() - monotonicAnchorNs) / 1000 * speed).toLong()
        } else positionUs
    }
    private val isLive get() = source.intent == AndroidStreamIntent.LIVE || session?.isLivePlaylist == true
    private fun timeline(): AndroidTimelineMessage {
        val info = requireSession().mediaInfo
        val durationMs = info.durationUs.takeIf { it >= 0 }?.div(1000)
        val live = isLive
        // Draining the decoder can outlast the remaining media, especially
        // with a monotonic video-only clock. Keep pacing on the real clock.
        val clockMs = currentPositionUs().coerceAtLeast(0) / 1000
        val positionMs = if (paceAv1Output && !live && durationMs != null && durationMs > 0) {
            clockMs.coerceAtMost(durationMs)
        } else clockMs
        return AndroidTimelineMessage(positionMs, durationMs, positionMs, info.seekable, live, isAtLiveEdge = live)
    }
    private fun metrics() = AndroidMetricsMessage(
        networkBytesReceived = networkBytes?.bytesReceived,
        loadToReadyMs = readyAtMs.takeIf { it > 0 }?.minus(preparedAtMs),
        loadToFirstFrameMs = firstFrameAtMs.takeIf { it > 0 }?.minus(preparedAtMs),
    )
    private fun geometry(stream: YlNativeStreamInfo) = AndroidVideoGeometryMessage(
        AndroidSizeMessage(stream.width.toDouble(), stream.height.toDouble()),
        AndroidSizeMessage(stream.width.toDouble(), stream.height.toDouble()), 1.0, 0,
        useNativeSurface = av1Port != null)
    private fun emitSnapshot(status: AndroidPlaybackStatus, reachedReady: Boolean) = emit(YlEngineEvent.Snapshot(YlEngineSnapshot(
        status, timeline(), video?.let(::geometry), audioTracks(), videoTracks(),
        observedDecoderMode, observedDecoderIdentity, metrics(), reachedReady)))
    private fun audioTracks() = requireSession().mediaInfo.streams.filter { it.kind == YlNativeStreamKind.AUDIO }.map {
        AndroidTrackMessage("ffmpeg-audio-${it.index}", AndroidTrackKind.AUDIO, language = it.language,
            codec = it.codec.name.lowercase(), bitrate = it.bitrate.takeIf { value -> value > 0 }, isSelected = it.index == selectedAudioIndex)
    }
    private fun videoTracks() = video?.let {
        listOf(AndroidTrackMessage("ffmpeg-video-${it.index}", AndroidTrackKind.VIDEO, codec = it.codec.name.lowercase(),
            bitrate = it.bitrate.takeIf { value -> value > 0 }, width = it.width.toLong(), height = it.height.toLong(), isSelected = true))
    }.orEmpty()
    private fun failOnce(error: Throwable) {
        if (closed || terminalFailure) return
        terminalFailure = true; playing = false; budgetJob?.cancel(); playbackJob?.cancel()
        session?.cancel(); decodeMonitor?.close()
        emit(YlEngineEvent.Failed((error as? YlBoundaryException)?.kind ?: YlFailureKind.PLATFORM_FAILURE, error))
    }
    private fun emit(event: YlEngineEvent) { events.launch { if (!closed) callback?.invoke(identity, event) } }
    private fun requireSession() = checkNotNull(session)

    companion object {
        private const val AUDIO_DRAIN_RETRY_MS = 8L
        private const val MAX_SOFTWARE_VIDEO_FRAMES = 30
        private val supportedAudio = setOf(YlNativeCodec.AAC, YlNativeCodec.MP3, YlNativeCodec.AC3,
            YlNativeCodec.EAC3, YlNativeCodec.DTS, YlNativeCodec.FLAC, YlNativeCodec.OPUS, YlNativeCodec.VORBIS)
    }
}

/** Native software decoding suppresses all preroll. Keep only a timestamp,
 * never a packet, so an empty drain can recover the frame covering the seek. */
internal class YlSoftwareSeekTail(private val targetUs: Long) {
    private var lastPtsUs = -1L
    private var durationUs = 0L
    var readingVideoOnly = false
        private set

    fun observe(packet: YlNativePacket) {
        // Decode order may differ from presentation order.
        if (!readingVideoOnly && packet.presentationTimeUs > lastPtsUs) {
            lastPtsUs = packet.presentationTimeUs
            durationUs = packet.durationUs
        }
    }

    fun takeAtEnd(presented: Boolean, pending: Int): Long? {
        if (readingVideoOnly || presented || pending != 0 || lastPtsUs < 0 ||
            lastPtsUs >= targetUs || targetUs - lastPtsUs > durationUs) return null
        readingVideoOnly = true
        return lastPtsUs
    }
}
