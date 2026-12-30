@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package dev.ylplayer.yl_player_android

import dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode
import dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.media.PlaybackParams
import android.os.Build
import android.view.Surface
import java.nio.ByteBuffer
import kotlin.math.max

// Use the single-argument getter available at minSdk. Missing colour metadata
// must fail closed before passing a frame to the limited-range RGB converter.
internal fun MediaFormat.isLimitedBt709Sdr(): Boolean =
    containsKey(MediaFormat.KEY_COLOR_STANDARD) && getInteger(MediaFormat.KEY_COLOR_STANDARD) == MediaFormat.COLOR_STANDARD_BT709 &&
    containsKey(MediaFormat.KEY_COLOR_RANGE) && getInteger(MediaFormat.KEY_COLOR_RANGE) == MediaFormat.COLOR_RANGE_LIMITED &&
    containsKey(MediaFormat.KEY_COLOR_TRANSFER) && getInteger(MediaFormat.KEY_COLOR_TRANSFER) == MediaFormat.COLOR_TRANSFER_SDR_VIDEO

internal object YlHardwareCodecProbe {
    fun findVideoDecoder(stream: YlNativeStreamInfo,
        policy: AndroidDecoderPolicy = AndroidDecoderPolicy.HARDWARE_REQUIRED,
        apiLevel: Int = Build.VERSION.SDK_INT,
        codecInfos: () -> Array<MediaCodecInfo> = { MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos },
    ): String? {
        val mime = stream.codec.mimeType ?: return null
        val format = MediaFormat.createVideoFormat(mime, stream.width, stream.height).apply {
            if (stream.frameRate > 0) setFloat(MediaFormat.KEY_FRAME_RATE, stream.frameRate.toFloat())
        }
        return codecInfos().firstOrNull { info ->
            !info.isEncoder && info.supportedTypes.any { it.equals(mime, ignoreCase = true) } &&
                evidence(info, apiLevel).allowsPlayback(policy, info.name) && runCatching {
                    val capabilities = info.getCapabilitiesForType(mime)
                    capabilities.isFormatSupported(format) && supportsProfile(capabilities, stream)
                }.getOrDefault(false)
        }?.name
    }

    // Selection permission and positive hardware evidence are separate on API < 29.
    internal fun evidence(info: MediaCodecInfo, apiLevel: Int = Build.VERSION.SDK_INT): YlDecoderEvidenceProvider {
        val descriptor = if (supportsAndroidApi(29, apiLevel)) {
            YlCodecDescriptor(info.name, info.isHardwareAccelerated, info.isSoftwareOnly, info.canonicalName)
        } else {
            YlCodecDescriptor(info.name, hardwareAccelerated = false, softwareOnly = false)
        }
        return YlDecoderEvidenceProvider(apiLevel, listOf(descriptor))
    }

    private fun supportsProfile(capabilities: MediaCodecInfo.CodecCapabilities, stream: YlNativeStreamInfo): Boolean {
        val profile = when (stream.codec) {
            YlNativeCodec.H264 -> when (stream.profile) {
                66, 578 -> MediaCodecInfo.CodecProfileLevel.AVCProfileBaseline
                77 -> MediaCodecInfo.CodecProfileLevel.AVCProfileMain
                88 -> MediaCodecInfo.CodecProfileLevel.AVCProfileExtended
                100 -> MediaCodecInfo.CodecProfileLevel.AVCProfileHigh
                110 -> MediaCodecInfo.CodecProfileLevel.AVCProfileHigh10
                else -> null
            }
            YlNativeCodec.HEVC -> when (stream.profile) {
                1 -> MediaCodecInfo.CodecProfileLevel.HEVCProfileMain
                2 -> MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10
                else -> null
            }
            else -> null
        } ?: return false
        val level = androidLevel(stream)
        return capabilities.profileLevels.any { it.profile == profile && (level == null || it.level >= level) }
    }

    private fun androidLevel(stream: YlNativeStreamInfo): Int? = when (stream.codec) {
        YlNativeCodec.H264 -> when (stream.level) {
            10 -> MediaCodecInfo.CodecProfileLevel.AVCLevel1
            11 -> MediaCodecInfo.CodecProfileLevel.AVCLevel11
            12 -> MediaCodecInfo.CodecProfileLevel.AVCLevel12
            13 -> MediaCodecInfo.CodecProfileLevel.AVCLevel13
            20 -> MediaCodecInfo.CodecProfileLevel.AVCLevel2
            21 -> MediaCodecInfo.CodecProfileLevel.AVCLevel21
            22 -> MediaCodecInfo.CodecProfileLevel.AVCLevel22
            30 -> MediaCodecInfo.CodecProfileLevel.AVCLevel3
            31 -> MediaCodecInfo.CodecProfileLevel.AVCLevel31
            32 -> MediaCodecInfo.CodecProfileLevel.AVCLevel32
            40 -> MediaCodecInfo.CodecProfileLevel.AVCLevel4
            41 -> MediaCodecInfo.CodecProfileLevel.AVCLevel41
            42 -> MediaCodecInfo.CodecProfileLevel.AVCLevel42
            50 -> MediaCodecInfo.CodecProfileLevel.AVCLevel5
            51 -> MediaCodecInfo.CodecProfileLevel.AVCLevel51
            52 -> MediaCodecInfo.CodecProfileLevel.AVCLevel52
            else -> null
        }
        YlNativeCodec.HEVC -> when (stream.level) {
            30 -> MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel1
            60 -> MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel2
            63 -> MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel21
            90 -> MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel3
            93 -> MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel31
            120 -> MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel4
            123 -> MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel41
            150 -> MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel5
            153 -> MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel51
            156 -> MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel52
            180 -> MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel6
            183 -> MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel61
            186 -> MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel62
            else -> null
        }
        else -> null
    }
}

internal fun needsLegacyHevcSurfaceRestart(codecName: String, apiLevel: Int = Build.VERSION.SDK_INT): Boolean =
    apiLevel < 29 && codecName == "OMX.MS.HEVC.Decoder"

// This MStar AVC decoder rejects setOutputSurface on a tunneled codec retained
// after a terminal playback error. Media3 must recreate it on the next Surface.
internal fun needsLegacyTunneledAvcSurfaceRestart(codecName: String, tunneling: Boolean, apiLevel: Int = Build.VERSION.SDK_INT): Boolean =
    tunneling && apiLevel < 29 && codecName == "OMX.MS.AVC.Decoder"

internal class YlPlatformVideoDecoder(
    private val stream: YlNativeStreamInfo,
    surface: Surface,
    codecName: String,
    codecConfig: ByteArray,
    private val cancelled: () -> Boolean = { false },
    private val observePresented: ((Long) -> Unit)? = null,
    private val decoderPolicy: AndroidDecoderPolicy = AndroidDecoderPolicy.HARDWARE_REQUIRED,
    private val av1: YlPlatformAv1? = null,
) : AutoCloseable {
    val converter = if (av1 != null && YlPlatformAv1.needsRgbConversion(stream)) {
        YlAv1Bt709Renderer(stream.width, stream.height, surface)
    } else null
    // One reserved packet slot covers the three R8 textures (at most 614880 bytes).
    val pendingLimit = if (converter == null) MAX_PENDING_CODEC_PACKETS else MAX_PENDING_CODEC_PACKETS - 1
    private val codec = MediaCodec.createByCodecName(codecName)
    private val info = MediaCodec.BufferInfo()
    private val configuration = if (av1 != null) codecConfig.copyOf() else canonicalAnnexB(codecConfig.copyOf())
    private var resendConfiguration = false
    private var observedOutput = false
    private var primedPacket: YlNativePacket? = null
    private var presentationFloorUs = 0L
    private var reachedEos = false
    private var queuedEos = false
    private var heldOutput = -1
    private var seekOutput = -1
    private var seekPtsUs = 0L
    private var seekCandidateFloorUs = Long.MAX_VALUE
    private var lastAv1ReleaseNs: Long? = null
    private var waitingForKeyFrame = false
    private var started = false
    /** Identity of the initialized codec, rather than its discovery candidate. */
    val decoderIdentity: String get() = codec.name
    var decoderMode = AndroidDecoderMode.UNKNOWN
        private set
    init {
      try {
        val actual = codec.codecInfo
        val evidence = YlHardwareCodecProbe.evidence(actual)
        val permitted = if (av1 == null) evidence.allowsPlayback(decoderPolicy, codec.name)
        else YlPlatformAv1.accepts(stream, decoderPolicy) && codec.name == YlPlatformAv1.NAME &&
            evidence.mode(codec.name) == AndroidDecoderMode.SOFTWARE
        if (actual.isEncoder || !permitted) {
            throw YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
        }
        configureAndStart(surface)
        decoderMode = evidence.mode(codec.name)
      } catch (error: Throwable) {
        codec.release()
        throw error
      }
    }

    private fun configureAndStart(surface: Surface) {
        val format = MediaFormat.createVideoFormat(checkNotNull(stream.codec.mimeType), stream.width, stream.height)
        if (stream.frameRate > 0) format.setFloat(MediaFormat.KEY_FRAME_RATE, stream.frameRate.toFloat())
        if (configuration.isNotEmpty()) {
            if (stream.codec == YlNativeCodec.H264) {
                val units = androidx.media3.common.util.CodecSpecificDataUtil.splitNalUnits(configuration)
                    ?: throw YlBoundaryException(YlFailureKind.DECODER_UNSUPPORTED)
                val sps = units.filter { (if (it.size > 4) it[4].toInt() and 31 else -1) == 7 }.fold(byteArrayOf()) { a,b -> a+b }
                val pps = units.filter { (if (it.size > 4) it[4].toInt() and 31 else -1) == 8 }.fold(byteArrayOf()) { a,b -> a+b }
                if (sps.isEmpty() || pps.isEmpty()) throw YlBoundaryException(YlFailureKind.DECODER_UNSUPPORTED)
                format.setByteBuffer("csd-0", ByteBuffer.wrap(sps))
                format.setByteBuffer("csd-1", ByteBuffer.wrap(pps))
            } else format.setByteBuffer("csd-0", ByteBuffer.wrap(configuration))
        }
        if (converter == null) {
            codec.configure(format, surface, null, 0)
        } else {
            format.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
            codec.configure(format, null, null, 0)
        }
        codec.start()
        started = true
    }

    private fun queue(bytes: ByteArray, pts: Long, flags: Int): Boolean {
        val deadline = System.nanoTime()+5_000_000_000L
        var rendered = false
        while (true) {
            if (cancelled() || Thread.currentThread().isInterrupted) throw kotlinx.coroutines.CancellationException()
            if (System.nanoTime() >= deadline) throw YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
            val index=codec.dequeueInputBuffer(5_000)
            if (index < 0) { rendered=drainOutput() || rendered; continue }
            submit(index, bytes, pts, flags)
            return drainOutput() || rendered
        }
    }

    private fun submit(index: Int, bytes: ByteArray, pts: Long, flags: Int) {
        val input = checkNotNull(codec.getInputBuffer(index))
        input.clear()
        if (bytes.size > input.remaining()) throw YlBoundaryException(YlFailureKind.DECODER_UNSUPPORTED)
        input.put(bytes)
        codec.queueInputBuffer(index, 0, bytes.size, pts, flags)
    }

    val drained get() = reachedEos

    // dav1d playback and paused MediaCodec seeks need multiple inputs before
    // the first picture. Never block the worker that also feeds PCM.
    fun pumpOutput(
        pending: ArrayDeque<YlNativePacket>, clockUs: Long, endOfInput: Boolean,
        normalSpeedNs: Long? = System.nanoTime(),
        preview: Boolean = false,
    ): Boolean {
        // Paused preview can keep older preroll than a playing seek.
        if (!preview && seekOutput >= 0 && !canFinishSeek(seekPtsUs)) discardSeekOutput()
        val now = normalSpeedNs.takeUnless { endOfInput || preview }
        val last = lastAv1ReleaseNs
        // Keep feeding input during the short interval before another frame
        // is due. Never sleep here: the same worker also feeds AudioTrack.
        val rendered = if (now != null && last != null && now - last in 0L until 12_000_000L) {
            false
        } else {
            lastAv1ReleaseNs = null
            drainOutput(clockUs, now, preview)
        }
        if (preview && rendered) return true
        if (heldOutput >= 0 || reachedEos || queuedEos || (pending.isEmpty() && !endOfInput)) return rendered
        if (waitingForKeyFrame && pending.firstOrNull()?.keyFrame == false) {
            pending.removeFirst()
            return rendered
        }
        val index = codec.dequeueInputBuffer(0)
        if (index < 0) return rendered
        when {
            resendConfiguration -> {
                submit(index, configuration, 0, MediaCodec.BUFFER_FLAG_CODEC_CONFIG)
                resendConfiguration = false
            }
            pending.isNotEmpty() -> {
                val packet = pending.removeFirst()
                waitingForKeyFrame = false
                submit(index, packetBytes(packet), packet.presentationTimeUs.coerceAtLeast(0),
                    if (packet.keyFrame) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0)
            }
            else -> {
                submit(index, byteArrayOf(), 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                queuedEos = true
            }
        }
        return rendered
    }
    /** Warm the hardware codec while waiting for a near-start key frame.
     * Leave the packet at the front of the engine queue. Only consume() may
     * release its output when the presentation clock reaches this packet. */
    fun primeFirstPacket(packet: YlNativePacket, clockUs: Long) {
        if (av1 != null || primedPacket != null || observedOutput || resendConfiguration ||
            waitingForKeyFrame || !packet.keyFrame || packet.presentationTimeUs - clockUs !in 1L..50_000L) return
        val index = codec.dequeueInputBuffer(0)
        if (index < 0) return
        submit(index, canonicalAnnexB(packet.data), packet.presentationTimeUs.coerceAtLeast(0),
            MediaCodec.BUFFER_FLAG_KEY_FRAME)
        primedPacket = packet
    }

    // AV1 low-overhead OBUs must never pass through NAL start-code rewriting.
    private fun packetBytes(packet: YlNativePacket) =
        if (av1 != null) packet.data else canonicalAnnexB(packet.data)

    fun consume(packet: YlNativePacket): Boolean {
        if (primedPacket === packet) {
            primedPacket = null
            return drainOutput()
        }
        if (waitingForKeyFrame) {
            if (!packet.keyFrame) return false
            waitingForKeyFrame = false
        }
        var rendered=drainOutput()
        if (resendConfiguration) {
            rendered=queue(configuration,0,MediaCodec.BUFFER_FLAG_CODEC_CONFIG) || rendered
            resendConfiguration=false
        }
        return queue(packetBytes(packet),packet.presentationTimeUs.coerceAtLeast(0),
            if(packet.keyFrame) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0) || rendered
    }
    /** Drain reordered output before publishing completion; cancellation remains bounded. */
    fun finish(): Boolean {
        if (reachedEos || waitingForKeyFrame) return false
        // A paused preview near the tail may already have submitted EOS.
        var rendered = !queuedEos && queue(byteArrayOf(), 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
        val deadline=System.nanoTime()+5_000_000_000L
        while (!reachedEos) {
            if (cancelled()) throw kotlinx.coroutines.CancellationException()
            if (System.nanoTime()>=deadline) throw YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
            rendered=drainOutput() || rendered
            if (!reachedEos) Thread.sleep(1)
        }
        return rendered
    }

    private fun canFinishSeek(ptsUs: Long) =
        ptsUs >= seekCandidateFloorUs && ptsUs < presentationFloorUs

    fun discardSeekOutput() {
        if (seekOutput < 0) return
        codec.releaseOutputBuffer(seekOutput, false)
        seekOutput = -1
    }

    private fun present(index: Int, ptsUs: Long) {
        seekCandidateFloorUs = Long.MAX_VALUE
        if (converter != null) converter.present(codec, index)
        else codec.releaseOutputBuffer(index, true)
        observePresented?.invoke(ptsUs)
    }

    private fun drainOutput(
        clockUs: Long? = null, normalSpeedNs: Long? = null, preview: Boolean = false,
    ): Boolean {
        var rendered = false
        while (!reachedEos) {
            // Keep one codec-owned slot and its BufferInfo until the frame is due.
            when (val outputIndex = if (heldOutput >= 0) heldOutput else codec.dequeueOutputBuffer(info, 0)) {
                MediaCodec.INFO_TRY_AGAIN_LATER -> return rendered
                MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    if (av1 != null) {
                        val format = codec.outputFormat
                        if (converter != null && !format.isLimitedBt709Sdr()) {
                            throw YlBoundaryException(YlFailureKind.DECODER_UNSUPPORTED)
                        }
                        if (format.getInteger(MediaFormat.KEY_WIDTH) != stream.width ||
                            format.getInteger(MediaFormat.KEY_HEIGHT) != stream.height) {
                            throw YlBoundaryException(YlFailureKind.DECODER_UNSUPPORTED)
                        }
                    }
                    observedOutput = true
                }
                else -> if (outputIndex >= 0) {
                    observedOutput=true
                    val eos = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                    val picture = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0 &&
                        !(eos && info.size == 0)
                    val beforeTarget = info.presentationTimeUs < presentationFloorUs
                    val candidate = picture && beforeTarget && (preview || canFinishSeek(info.presentationTimeUs))
                    if (picture && seekOutput >= 0) discardSeekOutput()
                    if (candidate && !eos) {
                        // A seek inside the final frame can be later than every
                        // PTS. Retain just the latest preroll slot until a newer
                        // picture supersedes it or a separate EOS confirms it.
                        seekOutput = outputIndex
                        seekPtsUs = info.presentationTimeUs
                        continue
                    }
                    val render = picture && (!beforeTarget || (candidate && eos))
                    // A paused seek has a stationary clock. Allow the first
                    // picture at or after the target without waiting.
                    if (render && !preview && clockUs != null &&
                        YlVideoPacingPolicy.action(info.presentationTimeUs, clockUs) == YlVideoPacingAction.WAIT) {
                        heldOutput = outputIndex
                        return rendered
                    }
                    heldOutput = -1
                    reachedEos = eos
                    if (render) present(outputIndex, info.presentationTimeUs)
                    else codec.releaseOutputBuffer(outputIndex, false)
                    if (eos && seekOutput >= 0) {
                        val last = seekOutput
                        seekOutput = -1
                        present(last, seekPtsUs)
                        return true
                    }
                    if (render && preview) return true
                    rendered = rendered || render
                    // At <= 30 fps, even 8 ms late plus 12 ms of early
                    // tolerance leaves over 13 ms until the next nominal frame.
                    // Keep draining if behind, changing speed or finishing.
                    if (render && normalSpeedNs != null && clockUs != null &&
                        info.presentationTimeUs >= clockUs - 8_000L) {
                        lastAv1ReleaseNs = normalSpeedNs
                        return true
                    }
                }
            }
        }
        return rendered
    }

    fun flush(targetUs: Long = 0, seekFrameUs: Long = 0, durationUs: Long = -1) {
        // Android MediaCodec documents CSD loss on flush before first output.
        resendConfiguration = !observedOutput && configuration.isNotEmpty()
        converter?.invalidateFrame()
        codec.flush()
        resetCodecQueues(targetUs)
        seekCandidateFloorUs = when {
            seekFrameUs <= 0 -> Long.MAX_VALUE
            // Audio padding can extend the seek bar beyond the last video
            // frame. At EOS also accept a picture whose end overlaps the
            // final frame interval: pts + frame > duration - frame.
            durationUs >= targetUs && targetUs > 0 -> minOf(
                targetUs - seekFrameUs, durationUs - 2 * seekFrameUs + 1,
            )
            else -> targetUs - seekFrameUs
        }
    }

    // Both flush and stop invalidate the codec's slots and the submitted EOS.
    private fun resetCodecQueues(targetUs: Long) {
        primedPacket = null
        lastAv1ReleaseNs = null
        presentationFloorUs = targetUs
        seekCandidateFloorUs = Long.MAX_VALUE
        reachedEos = false
        heldOutput = -1
        seekOutput = -1
        queuedEos = false
    }
    /** Returns true when decoded reference frames were lost and demux can replay from a sync point. */
    fun replaceSurface(
        surface: Surface,
        positionUs: Long = presentationFloorUs,
        requiresRestart: (String) -> Boolean = { needsLegacyHevcSurfaceRestart(it) },
    ): Boolean {
        if (converter != null) {
            converter.replaceSurface(surface)
            return false
        }
        if (!requiresRestart(decoderIdentity)) {
            codec.setOutputSurface(surface)
            return false
        }
        // Stop disconnects the old buffer producer. Configure with fresh CSD on the
        // replacement surface, without allocating a second hardware decoder.
        started = false
        codec.stop()
        configureAndStart(surface)
        resetCodecQueues(positionUs)
        observedOutput = false
        resendConfiguration = false
        waitingForKeyFrame = true
        return true
    }
    override fun close() {
        converter?.close()
        if (started) runCatching { codec.stop() }
        codec.release()
    }
}

internal class YlPcmAudioOutput(
    private val session: YlFfmpegSession,
    private val stream: YlNativeStreamInfo,
    private val observePcm: ((YlNativePcmChunk) -> Unit)? = null,
) : AutoCloseable {
    private var output: AudioTrack? = null
    private val pendingWrite = YlPendingPcmWrite()
    private var firstPresentationUs = Long.MIN_VALUE
    private var afterGapUs: Long? = null
    private var originalThreshold = 0
    private var presentationFloorUs = 0L
    private var writtenFrames = 0L
    private var outputChannelCount = 0
    private var clockFramePosition = 0L
    private var clockTimestampNs = 0L
    private var volume = 1f
    private var speed = 1f
    private var playing = false
    private var playbackRateParametersApplied = false
    var awaitingStart = false
        private set

    init {
        if (!session.configureSoftwareAudio(stream.index)) throw YlBoundaryException(YlFailureKind.DECODER_UNSUPPORTED)
    }

    val hasPendingData: Boolean get() = pendingWrite.hasData
    val hasQueuedPlayback: Boolean get() = output?.let {
        (it.playbackHeadPosition.toLong() and 0xffffffffL) < writtenFrames
    } ?: false
    // An idle or stalled head is not evidence that the last PCM has played.
    fun drainedPositionUs(): Long? {
        if (writtenFrames == 0L || hasPendingData || hasQueuedPlayback) return null
        return consumedPositionUs()
    }

    val drainedBeforeGap: Boolean get() = afterGapUs != null && !hasQueuedPlayback

    fun consume(
        packet: YlNativePacket, programmeUs: Long? = null, trimToProgramme: Boolean = false,
        padShortOpusGaps: Boolean = false,
    ) {
        check(!pendingWrite.hasData)
        val floorUs = if (trimToProgramme) maxOf(presentationFloorUs, checkNotNull(programmeUs)) else presentationFloorUs
        val pcm = session.decodeSoftwareAudio(packet)?.let { trimNativePcm(it, floorUs) } ?: return
        var data = pcm.data
        if (firstPresentationUs == Long.MIN_VALUE) {
            firstPresentationUs = pcm.presentationTimeUs.coerceAtLeast(0)
            // Prefill the existing AudioTrack buffer without making a future
            // audio timestamp the playback clock. A seek may reuse a playing track.
            awaitingStart = programmeUs != null && firstPresentationUs > programmeUs
            if (awaitingStart) output?.pause()
        } else if (programmeUs != null && stream.sampleRate > 0) {
            // Do not splice future PCM onto the old clock. Allow small timestamp
            // rounding and codec priming differences (one 20 ms Opus packet).
            val endUs = firstPresentationUs + writtenFrames * 1_000_000L / stream.sampleRate
            val gapUs = pcm.presentationTimeUs - endUs
            if (padShortOpusGaps && gapUs in 20_001L..40_000L &&
                stream.codec == YlNativeCodec.OPUS && stream.sampleRate == 48_000 &&
                pcm.sampleRate == stream.sampleRate && pcm.channelCount == outputChannelCount) {
                // Draining and restarting AudioTrack blocks the AV1 input pump
                // for much longer than the hole. Preserve up to 40 ms of
                // silence in the existing nonblocking write instead. Only bytes
                // actually accepted by AudioTrack advance writtenFrames.
                val frames = (gapUs * pcm.sampleRate + 999_999L) / 1_000_000L
                val prefix = frames.toInt() * pcm.channelCount * 2
                data = pcm.data.copyInto(ByteArray(prefix + pcm.data.size), prefix)
            } else if (gapUs > 20_000L) {
                finishSegment()
                afterGapUs = pcm.presentationTimeUs
            }
        }
        outputChannelCount = pcm.channelCount.coerceAtLeast(1)
        output ?: create(pcm).also { output = it }
        observePcm?.invoke(pcm)
        pendingWrite.enqueue(data)
    }

    /** A short final segment may never fill the normal half-second queue.
     * Lower the startup threshold only when no more PCM can be appended. */
    fun finishSegment() {
        val track = output ?: return
        if (writtenFrames == 0L || originalThreshold != 0 || track.playbackHeadPosition != 0) return
        val threshold = if (Build.VERSION.SDK_INT >= 31) track.startThresholdInFrames else track.bufferSizeInFrames
        if (writtenFrames >= threshold) return
        if (Build.VERSION.SDK_INT >= 31) {
            track.setStartThresholdInFrames(writtenFrames.toInt())
        } else if (track.setBufferSizeInFrames(writtenFrames.toInt()) <= 0) return
        originalThreshold = threshold
    }

    private fun restoreThreshold(track: AudioTrack) {
        if (originalThreshold == 0) return
        if (Build.VERSION.SDK_INT >= 31) track.setStartThresholdInFrames(originalThreshold)
        else track.setBufferSizeInFrames(originalThreshold)
        originalThreshold = 0
    }

    /** Keep the one pending PCM chunk. Only the old, fully consumed track is reset. */
    fun prepareAfterGap() {
        val startUs = checkNotNull(afterGapUs)
        check(!hasQueuedPlayback)
        val track = checkNotNull(output)
        track.pause()
        track.flush()
        restoreThreshold(track)
        writtenFrames = 0
        clockFramePosition = 0
        clockTimestampNs = 0
        firstPresentationUs = startUs
        awaitingStart = true
        afterGapUs = null
    }

    fun drainPending(): Int {
        if (!pendingWrite.hasData || afterGapUs != null) return 0
        val audio = output ?: return 0
        val written = pendingWrite.writeAvailable { data, offset, length ->
            audio.write(data, offset, length, AudioTrack.WRITE_NON_BLOCKING).also {
                if (it < 0) throw YlBoundaryException(YlFailureKind.PLATFORM_FAILURE)
            }
        }
        writtenFrames += written / (outputChannelCount * 2L)
        return written
    }

    private fun create(pcm: YlNativePcmChunk): AudioTrack {
        val channels = if (pcm.channelCount == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
        val minimum = AudioTrack.getMinBufferSize(pcm.sampleRate, channels, AudioFormat.ENCODING_PCM_16BIT)
        return AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
            .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(pcm.sampleRate).setChannelMask(channels).build())
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(max(minimum, pcm.sampleRate * pcm.channelCount * 2 / 2))
            .build().also {
                applyParameters(it)
                if (playing && !awaitingStart) {
                    it.play()
                    resetClockAnchor(it)
                }
            }
    }

    fun play() {
        playing = true
        if (awaitingStart) return
        output?.let {
            applyParameters(it)
            it.play()
            resetClockAnchor(it)
        }
    }
    fun startIfDue(programmeUs: Long) {
        if (!playing || !awaitingStart || programmeUs < firstPresentationUs) return
        awaitingStart = false
        play()
    }

    fun pause() { playing = false; output?.pause() }
    fun flush(targetUs: Long = 0) {
        afterGapUs = null
        awaitingStart = false
        presentationFloorUs=targetUs
        output?.let { audio ->
            audio.pause()
            audio.flush()
            restoreThreshold(audio)
            if (playing) {
                audio.play()
                resetClockAnchor(audio)
            }
        }
        pendingWrite.clear()
        firstPresentationUs = Long.MIN_VALUE
        writtenFrames = 0
        outputChannelCount = 0
        clockFramePosition = 0
        clockTimestampNs = 0
    }
    fun setVolume(value: Double) { volume = value.toFloat(); output?.setVolume(volume) }
    fun setSpeed(value: Double) {
        val previous = speed
        speed = value.toFloat()
        output?.let { audio ->
            applyParameters(audio)
            // Elapsed time before this change belongs to the previous rate.
            // Anchor at consumed PCM, never at the end of the queued data.
            if (speed != previous && playing && !awaitingStart) resetClockAnchor(audio)
        }
    }
    private fun applyParameters(audio: AudioTrack) {
        audio.setVolume(volume)
        // Applying a nonzero playback speed can start a paused AudioTrack.
        // A preview may prefill it, but only play() may start consumption.
        if (!playing || awaitingStart) return
        if (!YlAudioPlaybackRatePolicy.shouldApply(speed, playbackRateParametersApplied)) return
        runCatching {
            audio.playbackParams = PlaybackParams().setSpeed(speed).setPitch(1f)
                .setAudioFallbackMode(PlaybackParams.AUDIO_FALLBACK_MODE_DEFAULT)
        }.onSuccess { playbackRateParametersApplied = true }
    }

    /** Fresh AudioTrack consumption observation, with no wall-time extrapolation.
     * Null before the first PCM origin or after flush/close. Worker-confined;
     * this programme timestamp is not a physical speaker-latency measurement.
     */
    fun consumedPositionUs(): Long? {
        val audio = output ?: return null
        if (awaitingStart || firstPresentationUs == Long.MIN_VALUE || stream.sampleRate <= 0) return null
        val frames = audio.playbackHeadPosition.toLong() and 0xffffffffL
        return firstPresentationUs + frames * 1_000_000L / stream.sampleRate
    }

    fun positionUs(): Long? {
        val audio = output ?: return null
        if (awaitingStart || firstPresentationUs == Long.MIN_VALUE || stream.sampleRate <= 0) return null
        if (!playing) {
            val coarseFramePosition = audio.playbackHeadPosition.toLong() and 0xffffffffL
            return firstPresentationUs + coarseFramePosition * 1_000_000L / stream.sampleRate
        }
        // Keep sampling through startup and flush. Interpolate from the
        // first advancing head, not the earlier call to AudioTrack.play().
        if (clockTimestampNs == 0L || clockFramePosition == 0L) resetClockAnchor(audio)
        val nowNs = System.nanoTime()
        val estimated = YlAudioClockEstimator.positionUs(
            firstPresentationUs = firstPresentationUs,
            sampleRate = stream.sampleRate,
            hardwareFramePosition = clockFramePosition,
            hardwareTimestampNs = clockTimestampNs,
            nowNs = nowNs,
            speed = speed.toDouble(),
            writtenFrames = writtenFrames,
        )
        val lastWrittenPositionUs = firstPresentationUs + writtenFrames * 1_000_000L / stream.sampleRate
        // The mixer can advance faster than the estimate from the initial
        // sample, especially after a rate transition. Catch up to actual
        // consumption without snapping backwards on coarse head updates.
        val consumedFrames = (audio.playbackHeadPosition.toLong() and 0xffffffffL).coerceAtMost(writtenFrames)
        val consumedUs = firstPresentationUs + consumedFrames * 1_000_000L / stream.sampleRate
        if (consumedUs > estimated) {
            clockFramePosition = consumedFrames
            clockTimestampNs = nowNs
            return consumedUs
        }
        if (estimated == lastWrittenPositionUs) {
            clockFramePosition = writtenFrames
            clockTimestampNs = nowNs
        }
        return estimated
    }

    private fun resetClockAnchor(audio: AudioTrack) {
        clockFramePosition = audio.playbackHeadPosition.toLong() and 0xffffffffL
        clockTimestampNs = System.nanoTime()
    }

    override fun close() {
        pendingWrite.clear()
        afterGapUs = null
        output?.let { runCatching { it.stop() }; it.release() }
        output = null
        playbackRateParametersApplied = false
        clockFramePosition = 0
        clockTimestampNs = 0
    }
}
