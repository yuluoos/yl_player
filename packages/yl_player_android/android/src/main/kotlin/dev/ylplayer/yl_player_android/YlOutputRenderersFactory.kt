@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package dev.ylplayer.yl_player_android

import android.content.Context
import android.media.MediaFormat
import android.hardware.display.DisplayManager
import android.view.Display
import android.view.Surface
import androidx.media3.common.Timeline
import android.os.Build
import android.os.Handler
import android.os.SystemClock
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.AudioTrackAudioOutputProvider
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.exoplayer.audio.ForwardingAudioSink
import java.nio.ByteBuffer
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.VideoSize
import androidx.media3.container.NalUnitUtil
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.Renderer
import androidx.media3.exoplayer.RendererCapabilities
import androidx.media3.exoplayer.mediacodec.DefaultMediaCodecAdapterFactory
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import androidx.media3.exoplayer.mediacodec.MediaCodecInfo
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import androidx.media3.exoplayer.video.MediaCodecVideoRenderer
import androidx.media3.exoplayer.video.VideoRendererEventListener
import dev.ylplayer.yl_player_android.pigeon.AndroidVideoGeometryMessage
import java.util.concurrent.atomic.AtomicLong

internal data class YlRenderedVideo(
    val geometry: AndroidVideoGeometryMessage,
    val coverage: YlDashVideoCoverage?,
    val decoder: String?,
    val trackId: String?,
    val bitrate: Int,
)

/** Pinned to Media3 1.11's output-format queue and output-stream clock, never its input Format.
 * All mutable observations live on the playback thread. Only changed immutable values are posted
 * to the application handler; the atomic generation also fences already queued lifecycle work. */
internal class YlVideoOutputObserver private constructor(
    private val post: (() -> Unit) -> Unit,
    private val receive: (Any?, YlRenderedVideo?) -> Unit,
    private val output: Output,
) {
    constructor(post: (() -> Unit) -> Unit, receive: (Any?, YlRenderedVideo?) -> Unit)
        : this(post, receive, Output()) { output.owner = this }

    // Both renderers may decode at once. Only the renderer holding Media3's
    // display surface can publish, and each keeps its own stream/format queue.
    private class Output {
        lateinit var owner: YlVideoOutputObserver
        val generation = AtomicLong()
        val publication = AtomicLong()
        var family: YlDashVideoFamilyPolicy? = null
    }

    var dashVideoFamily: YlDashVideoFamilyPolicy?
        get() = output.family
        set(value) { output.family = value }

    val ownsOutput get() = output.owner === this
    val waitingForOwnerFrame get() = !ownsOutput && output.owner.last == null

    fun forPrewarming() = YlVideoOutputObserver(post, receive, output)

    fun takeOutput() {
        output.publication.incrementAndGet()
        output.owner = this
        last = null
    }

    private data class Stream(val startUs: Long, val offsetUs: Long)
    private data class Entry(val uid: Any, val generation: Long)
    private var pendingFormat: Format? = null
    private var pendingTransfer: Int? = null
    private val streams = linkedMapOf<Stream, Entry>()
    private var geometry: AndroidVideoGeometryMessage? = null
    private var trackId: String? = null
    private var bitrate = Format.NO_VALUE
    private var coverage: YlDashVideoCoverage? = null
    private var last: Pair<Entry, YlRenderedVideo>? = null

    // Application thread: do not touch playback-thread collections here.
    fun invalidate() {
        output.generation.incrementAndGet()
        output.publication.incrementAndGet()
    }

    fun stream(startUs: Long, offsetUs: Long, uid: Any) {
        streams[Stream(startUs, offsetUs)] = Entry(uid, output.generation.get())
        // Bound even pathological sequences of replaced streams with no rendered frames.
        while (streams.size > 64) streams.remove(streams.keys.first())
    }

    fun reset(startUs: Long? = null, offsetUs: Long? = null, uid: Any? = null) {
        streams.clear()
        if (startUs != null && offsetUs != null && uid != null) stream(startUs, offsetUs, uid)
        last = null
        if (output.owner === this) {
            val epoch = output.publication.incrementAndGet()
            post { if (output.publication.get() == epoch) receive(null, null) }
        }
    }

    fun outputFormat(format: Format, mediaFormat: MediaFormat?) {
        trackId = format.id
        bitrate = format.bitrate
        coverage = format.metadata?.let { metadata ->
            (0 until metadata.length()).mapNotNull { metadata[it] as? YlDashVideoCoverage }.distinct().also {
                check(it.size <= 1) { "Conflicting DASH video coverage" }
            }.singleOrNull()
        }
        pendingTransfer = mediaFormat?.takeIf { it.containsKey(MediaFormat.KEY_COLOR_TRANSFER) }
            ?.getInteger(MediaFormat.KEY_COLOR_TRANSFER)
        pendingFormat = format
        verifyFormatBeforeRelease()
        // Same calculation as 1.11 MediaCodecVideoRenderer.onOutputFormatChanged. The Core
        // does not enable a VideoSink; MediaFormat describes the decoded crop.
        var width = format.width
        var height = format.height
        if (mediaFormat != null) {
            val cropped = listOf("crop-left", "crop-right", "crop-top", "crop-bottom").all(mediaFormat::containsKey)
            width = if (cropped) mediaFormat.getInteger("crop-right") - mediaFormat.getInteger("crop-left") + 1
                else mediaFormat.getInteger(MediaFormat.KEY_WIDTH)
            height = if (cropped) mediaFormat.getInteger("crop-bottom") - mediaFormat.getInteger("crop-top") + 1
                else mediaFormat.getInteger(MediaFormat.KEY_HEIGHT)
        }
        var ratio = format.pixelWidthHeightRatio
        if (format.rotationDegrees == 90 || format.rotationDegrees == 270) {
            val oldWidth = width; width = height; height = oldWidth
            ratio = 1f / ratio
        }
        geometry = media3VideoGeometry(VideoSize(width, height, ratio), format)
    }

    fun verifyFormatBeforeRelease() {
        if (output.owner !== this) return
        pendingFormat?.let { dashVideoFamily?.verifyOutput(it, pendingTransfer) }
        pendingFormat = null
    }

    fun rendered(startUs: Long, offsetUs: Long, decoder: String? = null) {
        val stream = streams[Stream(startUs, offsetUs)] ?: return
        val value = geometry ?: return
        if (output.owner !== this || stream.generation != output.generation.get()) return
        // Do not allocate or post per frame. A decoder rebuild can retain the same geometry.
        last?.let { (previous, frame) ->
            if (previous == stream && frame.geometry == value && frame.coverage == coverage &&
                frame.decoder == decoder && frame.trackId == trackId && frame.bitrate == bitrate) return
        }
        val frame = YlRenderedVideo(value, coverage, decoder, trackId, bitrate)
        last = stream to frame
        val epoch = output.publication.get()
        post {
            if (stream.generation == output.generation.get() && output.publication.get() == epoch)
                receive(stream.uid, frame)
        }
    }
}

/** Limit the size exception to the measured clear, progressive, 8-bit High@1.2 stream class. */
internal fun isSmallHonorAvc(api: Int, model: String, format: Format): Boolean {
    if (api != 28 || model != "STF-AL00" || format.containerMimeType != MimeTypes.VIDEO_MATROSKA ||
        format.sampleMimeType != MimeTypes.VIDEO_H264 || format.width != 160 || format.height != 90 ||
        !format.codecs.equals("avc1.64000C", ignoreCase = true) || format.drmInitData != null ||
        format.cryptoType != C.CRYPTO_TYPE_NONE || format.rotationDegrees != 0 ||
        (format.frameRate != Format.NO_VALUE.toFloat() && !(format.frameRate > 0f && format.frameRate <= 60f))) return false
    val data = format.initializationData
    if (data.size != 2) return false
    fun nal(bytes: ByteArray, type: Int) = bytes.size > 5 &&
        bytes[0].toInt() == 0 && bytes[1].toInt() == 0 && bytes[2].toInt() == 0 &&
        bytes[3].toInt() == 1 && (bytes[4].toInt() and 31) == type
    if (!nal(data[0], 7) || !nal(data[1], 8)) return false
    val sps = try {
        NalUnitUtil.parseSpsNalUnit(data[0], 4, data[0].size)
    } catch (_: RuntimeException) {
        return false
    }
    return sps.width == 160 && sps.height == 90 && sps.profileIdc == 100 && sps.levelIdc == 12 &&
        sps.frameMbsOnlyFlag && sps.bitDepthLumaMinus8 == 0 && sps.bitDepthChromaMinus8 == 0
}

internal fun needsSynchronousOpus(api: Int, codec: String, encrypted: Boolean): Boolean =
    api == 36 && codec == "c2.android.opus.decoder" && !encrypted

/** Leave the first GOP in Media3's sample queue while validating the
 * private MStar codec. Its replacement receives an ordinary adapter. */
internal class YlMiTvHlsOpening {
    @Volatile private var candidate: Surface? = null
    @Volatile var held = false
        private set
    var staticVod = false

    fun arm(surface: Surface) { candidate = surface }

    fun wrap(adapter: MediaCodecAdapter, name: String, surface: Surface?): MediaCodecAdapter {
        val initial = candidate ?: return adapter
        candidate = null
        if (surface !== initial || !staticVod || name != "OMX.MS.HEVC.Decoder") return adapter
        held = true
        return object : MediaCodecAdapter by adapter {
            override fun dequeueInputBufferIndex() = android.media.MediaCodec.INFO_TRY_AGAIN_LATER
            override fun release() {
                held = false
                adapter.release()
            }
        }
    }
}

/** Preserves the existing factory's audio/text/etc and the pinned video Builder defaults.
 * DASH may allocate a second video renderer for Media3 to prepare a following Period. */
internal open class YlOutputRenderersFactory(context: Context, private val observer: YlVideoOutputObserver) : DefaultRenderersFactory(context) {
    var allowDashPrewarming = true
    private val prewarmedCodecs by lazy {
        if (allowDashPrewarming && YlDashPrewarmedCodecs.supported(Build.VERSION.SDK_INT, Build.MODEL))
            YlDashPrewarmedCodecs(context) else null
    }
    var dashPlayWhenReady: () -> Boolean = { false }
    private var dashStartupAudioPosition: (() -> Long?)? = null
    var dashDecoderSizing: YlDashDecoderSizing? = null
    private var dashAudioWaiting: (() -> Boolean)? = null
    var allowEac3SoftwareAudio = false
    var useConstrainedTvAudioBuffer = false
    var useMiTvPlatformRate = false
    var guardRtmpAudioClock = false
    var hlsOpening: YlMiTvHlsOpening? = null
    var isMiTv3xRequested: (() -> Boolean)? = null
    // Keep the Google AAC input queue fed while video output and the audio
    // sink compete for playback-thread time at high rates.
    private val miTvAdapters by lazy {
        val ordinary = super.getCodecAdapterFactory()
        val asyncAac = DefaultMediaCodecAdapterFactory(context).forceEnableAsynchronous()
        MediaCodecAdapter.Factory { config ->
            if (config.codecInfo.name.equals("OMX.google.aac.decoder", ignoreCase = true)) {
                asyncAac.createAdapter(config)
            } else ordinary.createAdapter(config)
        }
    }

    // Media3 1.11 closes its async callback thread before MediaCodec.release().
    // API 36's Opus decoder can still post input callbacks during that gap.
    private val defaultAdapters by lazy {
        val ordinary = super.getCodecAdapterFactory()
        val synchronous by lazy { DefaultMediaCodecAdapterFactory(context).forceDisableAsynchronous() }
        MediaCodecAdapter.Factory { config ->
            val encrypted = config.crypto != null || config.format.drmInitData != null
            val adapter = if (needsSynchronousOpus(Build.VERSION.SDK_INT, config.codecInfo.name, encrypted)) {
                synchronous
            } else ordinary
            adapter.createAdapter(config)
        }
    }

    override fun getCodecAdapterFactory(): MediaCodecAdapter.Factory =
        if (useMiTvPlatformRate) miTvAdapters else defaultAdapters

    @Suppress("DEPRECATION")
    override fun buildAudioSink(context: Context, enableFloatOutput: Boolean, enableAudioOutputPlaybackParams: Boolean): androidx.media3.exoplayer.audio.AudioSink? {
        val platformRate = enableAudioOutputPlaybackParams || useMiTvPlatformRate
        val sink = if (useConstrainedTvAudioBuffer || guardRtmpAudioClock) {
            val builder = DefaultAudioSink.Builder(context)
                .setEnableFloatOutput(enableFloatOutput)
                .setEnableAudioOutputPlaybackParameters(platformRate)
            val sizes = YlTvAudioBufferSizeProvider(useMiTvPlatformRate, isMiTv3xRequested)
            if (useMiTvPlatformRate || guardRtmpAudioClock) {
                val output = AudioTrackAudioOutputProvider.Builder(context)
                if (useConstrainedTvAudioBuffer) output.setAudioTrackBufferSizeProvider(sizes)
                val provider = output.build()
                val guarded = if (guardRtmpAudioClock) YlRtmpAudioOutputProvider(provider) else YlMiTvAudioOutputProvider(provider)
                val playbackSink = builder.setAudioOutputProvider(guarded).build()
                // DefaultAudioSink can only query capabilities from an unwrapped AudioTrack provider.
                object : ForwardingAudioSink(playbackSink) {
                    override fun getAudioCapabilities() = provider.audioCapabilities
                }
            } else builder.setAudioTrackBufferSizeProvider(sizes).build()
        } else super.buildAudioSink(context, enableFloatOutput, platformRate) ?: return null
        return if (observer.dashVideoFamily != null) YlDashPcmAudioSink(sink) else sink
    }

    override fun buildAudioRenderers(context: Context, extensionRendererMode: Int, mediaCodecSelector: MediaCodecSelector,
        enableDecoderFallback: Boolean, audioSink: androidx.media3.exoplayer.audio.AudioSink, eventHandler: Handler,
        eventListener: androidx.media3.exoplayer.audio.AudioRendererEventListener, out: ArrayList<Renderer>) {
        if (audioSink !is YlDashPcmAudioSink) {
            // Media3 renders in array order. Give the TV's AAC decoder and PCM
            // sink a turn before the synchronous video codec starts or drains.
            val audio = if (useMiTvPlatformRate) ArrayList<Renderer>() else out
            super.buildAudioRenderers(context, extensionRendererMode, mediaCodecSelector, enableDecoderFallback, audioSink, eventHandler, eventListener, audio)
            if (allowEac3SoftwareAudio) audio.add(YlEac3AudioRenderer(eventHandler, eventListener, audioSink))
            if (useMiTvPlatformRate) out.addAll(0, audio)
            return
        }
        check(extensionRendererMode == EXTENSION_RENDERER_MODE_OFF)
        val renderer = object : androidx.media3.exoplayer.audio.MediaCodecAudioRenderer(context, codecAdapterFactory,
            mediaCodecSelector, enableDecoderFallback, eventHandler, eventListener, audioSink) {
            override fun onPositionReset(positionUs: Long, joining: Boolean, sampleStreamIsResetToKeyFrame: Boolean) {
                super.onPositionReset(positionUs, joining, sampleStreamIsResetToKeyFrame)
                audioSink.resetPosition(positionUs)
            }
            override fun processOutputBuffer(positionUs: Long, elapsedRealtimeUs: Long, codec: MediaCodecAdapter?,
                buffer: ByteBuffer?, bufferIndex: Int, bufferFlags: Int, sampleCount: Int,
                bufferPresentationTimeUs: Long, isDecodeOnlyBuffer: Boolean, isLastBuffer: Boolean, format: Format): Boolean {
                val keepTail = isDecodeOnlyBuffer && buffer != null &&
                    bufferFlags and android.media.MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0 &&
                    audioSink.keepsPrerollTail(bufferPresentationTimeUs, buffer.remaining())
                return super.processOutputBuffer(positionUs, elapsedRealtimeUs, codec, buffer, bufferIndex,
                    bufferFlags, sampleCount, bufferPresentationTimeUs, isDecodeOnlyBuffer && !keepTail, isLastBuffer, format)
            }
        }
        out.add(renderer)
        if (dashDecoderSizing != null || prewarmedCodecs != null) dashStartupAudioPosition = {
            if (renderer.state == Renderer.STATE_DISABLED || renderer.isEnded) null
            else audioSink.getCurrentPositionUs(false)
        }
        dashAudioWaiting = {
            renderer.state != Renderer.STATE_DISABLED && !renderer.isEnded &&
                audioSink.getCurrentPositionUs(false) == AudioSink.CURRENT_POSITION_NOT_SET
        }
    }

    override fun buildVideoRenderers(context: Context, extensionRendererMode: Int, mediaCodecSelector: MediaCodecSelector,
        enableDecoderFallback: Boolean, eventHandler: Handler, eventListener: VideoRendererEventListener,
        allowedVideoJoiningTimeMs: Long, out: ArrayList<Renderer>) {
        check(extensionRendererMode == EXTENSION_RENDERER_MODE_OFF)
        out.add(videoRenderer(context, mediaCodecSelector, enableDecoderFallback, eventHandler, eventListener, allowedVideoJoiningTimeMs, observer))
    }

    override fun buildSecondaryVideoRenderer(renderer: Renderer, context: Context, extensionRendererMode: Int,
        mediaCodecSelector: MediaCodecSelector, enableDecoderFallback: Boolean, eventHandler: Handler,
        eventListener: VideoRendererEventListener, allowedVideoJoiningTimeMs: Long): Renderer? {
        if (!allowDashPrewarming || renderer !is YlOutputVideoRenderer || dashAudioWaiting == null) return null
        return videoRenderer(context, mediaCodecSelector, enableDecoderFallback, eventHandler, eventListener, allowedVideoJoiningTimeMs, observer.forPrewarming())
    }

    private fun videoRenderer(context: Context, mediaCodecSelector: MediaCodecSelector, enableDecoderFallback: Boolean,
        eventHandler: Handler, eventListener: VideoRendererEventListener, allowedVideoJoiningTimeMs: Long, rendererObserver: YlVideoOutputObserver): YlOutputVideoRenderer {
        val sizing = dashDecoderSizing
        val handoff = if (sizing != null || useMiTvPlatformRate) YlDashCodecHandoff(codecAdapterFactory) else null
        val pool = prewarmedCodecs
        val prewarm = pool?.let { YlDashCodecHandoff(codecAdapterFactory) }
        val adapters = if (pool != null && prewarm != null) pool.factory(prewarm, rendererObserver)
            else handoff ?: codecAdapterFactory
        val opening = hlsOpening
        val builder = MediaCodecVideoRenderer.Builder(context)
            .setCodecAdapterFactory(if (opening == null) adapters else MediaCodecAdapter.Factory { config ->
                opening.wrap(adapters.createAdapter(config), config.codecInfo.name, config.surface)
            })
            .setMediaCodecSelector(mediaCodecSelector)
            .setAllowedJoiningTimeMs(allowedVideoJoiningTimeMs)
            .setEnableDecoderFallback(enableDecoderFallback)
            .setEventHandler(eventHandler).setEventListener(eventListener)
            .setMaxDroppedFramesToNotify(MAX_DROPPED_VIDEO_FRAME_COUNT_TO_NOTIFY)
        // A prewarmed renderer joins an advancing clock. Waiting for another
        // startup would stall its first frame until after the Period boundary.
        val audioPosition = {
            if (rendererObserver === observer && dashPlayWhenReady()) dashStartupAudioPosition?.invoke() else null
        }
        val waiting = { dashAudioWaiting?.invoke() == true }
        return if (pool != null && prewarm != null) {
            YlDashPrewarmRenderer(context, builder, rendererObserver, audioPosition, waiting, pool, prewarm)
        } else if (sizing != null && handoff != null) {
            YlDashTransitionRenderer(context, builder, rendererObserver, sizing, audioPosition, waiting, dashPlayWhenReady, handoff)
        } else if (handoff != null && isMiTv3xRequested != null) {
            YlMiTvSpeedVideoRenderer(context, builder, rendererObserver, checkNotNull(isMiTv3xRequested), handoff)
        } else YlOutputVideoRenderer(context, builder, rendererObserver, isMiTv3xRequested, sizing, audioPosition, waiting, opening)
    }
}

internal open class YlOutputVideoRenderer(private val playbackContext: Context, builder: Builder, private val observer: YlVideoOutputObserver,
    private val isMiTv3xRequested: (() -> Boolean)?, private val dashDecoderSizing: YlDashDecoderSizing?,
    private val startupAudioPosition: () -> Long?, private val waitingForAudio: () -> Boolean,
    private val opening: YlMiTvHlsOpening? = null,
) : MediaCodecVideoRenderer(builder) {
    // Poll on ordinary renderer iterations. A missing/late audio stream must never
    // prevent a preview, a seek or a video-only Period from producing a frame.
    private companion object { const val MAX_FIRST_FRAME_AUDIO_WAIT_MS = 250L }
    private var firstOutputPending = true
    private var firstOutputWaitStartMs = 0L
    private var startupPollDeadlineMs = 0L
    private val startupGate = YlDashStartupFrameGate()
    protected open fun gateDecoderStartup() = true

    override fun isReady() = if (opening?.held == true) isSourceReady else super.isReady() || (startupGate.holding && surface != null && codec != null)

    override fun getDurationToProgressUs(positionUs: Long, elapsedRealtimeUs: Long, hasBufferAvailableListener: Boolean): Long {
        val normal = super.getDurationToProgressUs(positionUs, elapsedRealtimeUs, hasBufferAvailableListener)
        if (!firstOutputPending || hasBufferAvailableListener || normal <= 2_000 ||
            isMiTv3xRequested?.invoke() != true || codec == null || configuration.tunneling) return normal
        val now = clock.elapsedRealtime()
        if (startupPollDeadlineMs == 0L) {
            startupPollDeadlineMs = now + 500
            android.util.Log.d("YlPlayer", "Mi TV polling for first untunneled 3x frame")
        }
        return if (now < startupPollDeadlineMs) 2_000 else normal
    }

    override fun processOutputBuffer(positionUs: Long, elapsedRealtimeUs: Long, codec: MediaCodecAdapter?,
        buffer: ByteBuffer?, bufferIndex: Int, bufferFlags: Int, sampleCount: Int,
        bufferPresentationTimeUs: Long, isDecodeOnlyBuffer: Boolean, isLastBuffer: Boolean, format: Format): Boolean {
        if (firstOutputPending && gateDecoderStartup() && surface != null && !isDecodeOnlyBuffer && !isLastBuffer &&
            startupGate.awaitAudio(startupAudioPosition(), state == Renderer.STATE_STARTED, SystemClock.elapsedRealtime())) {
            return false
        }
        if (firstOutputPending && gateDecoderStartup() && surface != null && !isDecodeOnlyBuffer && !isLastBuffer && waitingForAudio()) {
            val now = SystemClock.elapsedRealtime()
            if (firstOutputWaitStartMs == 0L) firstOutputWaitStartMs = now
            if (now - firstOutputWaitStartMs < MAX_FIRST_FRAME_AUDIO_WAIT_MS) return false
        }
        return super.processOutputBuffer(positionUs, elapsedRealtimeUs, codec, buffer, bufferIndex, bufferFlags,
            sampleCount, bufferPresentationTimeUs, isDecodeOnlyBuffer, isLastBuffer, format)
    }

    override fun handleMessage(messageType: Int, message: Any?) {
        super.handleMessage(messageType, message)
        if (messageType == Renderer.MSG_TRANSFER_RESOURCES && message is YlOutputVideoRenderer) {
            message.observer.takeOutput()
        }
    }

    override fun getCodecMaxValues(codecInfo: MediaCodecInfo,
        format: Format, streamFormats: Array<Format>): CodecMaxValues {
        val original = super.getCodecMaxValues(codecInfo, format, streamFormats)
        val next = dashDecoderSizing?.nextFormat(format)
        if (next == null || !codecInfo.adaptive || codecInfo.secure ||
            !codecInfo.isVideoSizeAndRateSupported(next.width, next.height, next.frameRate.toDouble())) {
            return original
        }
        val expanded = super.getCodecMaxValues(codecInfo, format, streamFormats + next)
        return CodecMaxValues(maxOf(original.width, expanded.width), maxOf(original.height, expanded.height),
            maxOf(original.inputSize, expanded.inputSize))
    }

    override fun codecNeedsSetOutputSurfaceWorkaround(codecName: String): Boolean =
        super.codecNeedsSetOutputSurfaceWorkaround(codecName) ||
            needsLegacyHevcSurfaceRestart(codecName) ||
            needsLegacyTunneledAvcSurfaceRestart(codecName, state != Renderer.STATE_DISABLED && configuration.tunneling)
    override fun onProcessedTunneledBuffer(presentationTimeUs: Long) {
        super.onProcessedTunneledBuffer(presentationTimeUs)
        observer.rendered(outputStreamStartPositionUs, outputStreamOffsetUs, codecInfo?.name)
    }
    override fun supportsFormat(selector: MediaCodecSelector, format: Format): Int {
        val support = super.supportsFormat(selector, format)
        if (RendererCapabilities.getFormatSupport(support) != C.FORMAT_EXCEEDS_CAPABILITIES ||
            !isSmallHonorAvc(Build.VERSION.SDK_INT, Build.MODEL, format)) return support

        // The STF-AL00 advertises a 128-line minimum, but decodes 160x90 AVC
        // with a 96-line slice height and a 90-line crop. Check the other constraints
        // at the advertised minimum. Never change the stream or codec setup.
        val decoder = selector.getDecoderInfos(MimeTypes.VIDEO_H264, false, false).singleOrNull()
            ?: return support
        if (decoder.name != "OMX.hisi.video.decoder.avc" || decoder.softwareOnly) return support
        val probe = format.buildUpon().setHeight(128).build()
        if (!decoder.isFormatSupported(playbackContext, probe)) return support
        return RendererCapabilities.create(C.FORMAT_HANDLED)
    }

    override fun getDecoderInfos(selector: MediaCodecSelector, format: Format, requiresSecureDecoder: Boolean): List<MediaCodecInfo> {
        val candidates = super.getDecoderInfos(selector, format, requiresSecureDecoder)
        if (format.sampleMimeType != MimeTypes.VIDEO_DOLBY_VISION) return candidates

        // Media3 can offer the HEVC/AVC base layer when Dolby output is unavailable.
        // The selected stream needs a decoder for the full profile on this display.
        val display = playbackContext.getSystemService(DisplayManager::class.java).getDisplay(Display.DEFAULT_DISPLAY)
        val dolbyOutput = display?.hdrCapabilities?.supportedHdrTypes?.contains(Display.HdrCapabilities.HDR_TYPE_DOLBY_VISION) == true
        val profile = format.codecs?.split('.')?.getOrNull(1)
        if (!dolbyOutput || profile == "07") throw YlBoundaryException(YlFailureKind.DOLBY_VISION_UNSUPPORTED)
        return candidates.filter {
            it.mimeType == MimeTypes.VIDEO_DOLBY_VISION && it.isFormatSupported(playbackContext, format)
        }.ifEmpty { throw YlBoundaryException(YlFailureKind.DOLBY_VISION_UNSUPPORTED) }
    }

    override fun onStreamChanged(formats: Array<Format>, startPositionUs: Long, offsetUs: Long, mediaPeriodId: MediaPeriodId) {
        if (opening != null) {
            opening.staticVod = !configuration.tunneling && !mediaPeriodId.isAd && timeline.windowCount == 1 &&
                timeline.getWindow(0, Timeline.Window()).let { it.isStaticVod && it.isSeekable && it.durationMs > 0 }
        }
        observer.stream(startPositionUs, offsetUs, mediaPeriodId.periodUid)
        super.onStreamChanged(formats, startPositionUs, offsetUs, mediaPeriodId)
    }
    override fun onPositionReset(positionUs: Long, joining: Boolean, sampleStreamIsResetToKeyFrame: Boolean) {
        firstOutputPending = true
        startupGate.cancelWait()
        firstOutputWaitStartMs = 0L
        startupPollDeadlineMs = 0L
        super.onPositionReset(positionUs, joining, sampleStreamIsResetToKeyFrame)
        observer.reset(outputStreamStartPositionUs, outputStreamOffsetUs, mediaPeriodId?.periodUid)
    }
    override fun onDisabled() {
        startupGate.cancelWait()
        observer.reset()
        super.onDisabled()
    }
    override fun onOutputFormatChanged(format: Format, mediaFormat: MediaFormat?) {
        super.onOutputFormatChanged(format, mediaFormat)
        observer.outputFormat(format, mediaFormat)
    }
    override fun renderOutputBuffer(codec: MediaCodecAdapter, index: Int, presentationTimeUs: Long) {
        firstOutputPending = false
        startupGate.rendered()
        observer.verifyFormatBeforeRelease()
        super.renderOutputBuffer(codec, index, presentationTimeUs)
        observer.rendered(outputStreamStartPositionUs, outputStreamOffsetUs, codecInfo?.name)
    }
    override fun renderOutputBufferV21(codec: MediaCodecAdapter, index: Int, presentationTimeUs: Long, releaseTimeNs: Long) {
        firstOutputPending = false
        startupGate.rendered()
        observer.verifyFormatBeforeRelease()
        super.renderOutputBufferV21(codec, index, presentationTimeUs, releaseTimeNs)
        observer.rendered(outputStreamStartPositionUs, outputStreamOffsetUs, codecInfo?.name)
    }
}
