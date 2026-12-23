package dev.ylplayer.yl_player_android

internal enum class YlNativeStreamKind { UNKNOWN, VIDEO, AUDIO }

internal enum class YlNativeCodec(val mimeType: String?) {
    UNKNOWN(null),
    H264("video/avc"),
    HEVC("video/hevc"),
    AAC("audio/mp4a-latm"),
    MP3("audio/mpeg"),
    AC3("audio/ac3"),
    EAC3("audio/eac3"),
    DTS("audio/vnd.dts"),
    FLAC("audio/flac"),
    OPUS("audio/opus"),
    VORBIS("audio/vorbis"),
    VP9("video/x-vnd.on2.vp9"),
    AV1("video/av01"),
    DOLBY_VISION(null), // Append only: native codec ordinals are an ABI.
}

internal data class YlNativeStreamInfo(
    val index: Int,
    val kind: YlNativeStreamKind,
    val codec: YlNativeCodec,
    val width: Int = 0,
    val height: Int = 0,
    val frameRate: Double = 0.0,
    val profile: Int = 0,
    val level: Int = 0,
    val sampleRate: Int = 0,
    val channelCount: Int = 0,
    val bitrate: Long = 0,
    val language: String? = null,
    val durationUs: Long = -1,
    val codecConfig: ByteArray = byteArrayOf(),
    val fpsNumerator: Int = 0,
    val fpsDenominator: Int = 0,
    val bitDepth: Int = 0,
    val chroma: Int = 0,
    val colorRange: Int = 0,
    val colorSpace: Int = 2,
    val colorTransfer: Int = 2,
)

internal data class YlNativeMediaInfo(
    val durationUs: Long,
    val seekable: Boolean,
    val streams: List<YlNativeStreamInfo>,
)

internal data class YlNativePacket(
    val streamIndex: Int,
    val data: ByteArray,
    val presentationTimeUs: Long,
    val decodeTimeUs: Long,
    val durationUs: Long,
    val keyFrame: Boolean,
    val ownership: AutoCloseable? = null,
) : AutoCloseable { override fun close() { ownership?.close() } }

/** Owned little-endian, interleaved signed 16-bit PCM. [presentationTimeUs]
 * identifies the first stored frame, before the output's presentation-floor trim;
 * decoded preroll can have negative PTS. [data] contains complete sample frames. */
internal data class YlNativePcmChunk(
    val data: ByteArray,
    val sampleRate: Int,
    val channelCount: Int,
    val presentationTimeUs: Long,
)

internal const val MAX_PENDING_CODEC_PACKETS = 30

internal enum class YlNativeVideoPath { HARDWARE, SOFTWARE, PLATFORM_AV1, UNSUPPORTED }

/** AudioTrack may report the same position for longer than a video frame.
 * Only interpolate after observed progress. A stopped head cannot carry the
 * video clock forward indefinitely. After audio drains, only submitted video
 * frames advance the public position, even if decoding stalls. */
internal class YlVideoPresentationClock(private val frameUs: Long) {
    private var head: Long? = null
    private var anchorNs = 0L
    private var progressing = false
    var tail = false
        private set
    private var tailFrameUs: Long? = null
    private var tailAnchorUs = 0L

    fun reset() {
        reanchor()
        tail = false
        tailFrameUs = null
    }

    // Pause and rate changes discard elapsed time but preserve video progress.
    fun reanchor() {
        head = null
        progressing = false
    }

    fun presented(ptsUs: Long) {
        if (tail) tailFrameUs = maxOf(ptsUs, tailFrameUs ?: ptsUs)
    }

    fun positionUs(consumedUs: Long): Long = maxOf(consumedUs, tailFrameUs ?: consumedUs)

    fun dueUs(consumedUs: Long, nowNs: Long, speed: Double, audioDrained: Boolean): Long {
        if (consumedUs != head || tail != audioDrained) {
            progressing = head?.let { consumedUs > it } == true
            head = consumedUs
            anchorNs = nowNs
            tail = audioDrained
            if (!tail) tailFrameUs = null
            tailAnchorUs = positionUs(consumedUs)
        }
        val elapsedUs = ((nowNs - anchorNs).coerceAtLeast(0) / 1000 * speed).toLong()
        return when {
            tail -> tailAnchorUs + elapsedUs
            progressing -> consumedUs + minOf(frameUs, elapsedUs)
            else -> consumedUs
        }
    }
}

internal enum class YlVideoPacingAction { WAIT, PRESENT }

internal object YlVideoPacingPolicy {
    private const val EARLY_TOLERANCE_US = 12_000L

    fun action(presentationTimeUs: Long, clockUs: Long): YlVideoPacingAction =
        if (presentationTimeUs != Long.MIN_VALUE && presentationTimeUs - clockUs > EARLY_TOLERANCE_US) {
            YlVideoPacingAction.WAIT
        } else {
            YlVideoPacingAction.PRESENT
        }
}

internal class YlSoftwareVideoFrames(
    private val decodeFrameTimestamps: (YlNativePacket) -> LongArray,
    private val renderNextFrame: (Long) -> Boolean,
    private val finishDecoding: () -> LongArray = { longArrayOf() },
) {
    private val pendingPresentationTimesUs = ArrayDeque<Long>()

    val bufferedCount: Int get() = pendingPresentationTimesUs.size
    val nextPresentationTimeUs: Long? get() = pendingPresentationTimesUs.firstOrNull()

    fun decode(packet: YlNativePacket): Int = enqueue(decodeFrameTimestamps(packet))

    fun finish(): Int = enqueue(finishDecoding())

    fun renderDue(clockUs: Long): Int {
        var rendered = 0
        while (pendingPresentationTimesUs.isNotEmpty() &&
            YlVideoPacingPolicy.action(pendingPresentationTimesUs.first(), clockUs) == YlVideoPacingAction.PRESENT
        ) {
            renderNext()
            rendered++
        }
        return rendered
    }

    fun renderNext() {
        val presentationTimeUs = pendingPresentationTimesUs.removeFirst()
        if (!renderNextFrame(presentationTimeUs)) {
            throw YlBoundaryException(YlFailureKind.PLATFORM_FAILURE)
        }
    }

    fun clear() = pendingPresentationTimesUs.clear()

    private fun enqueue(timestamps: LongArray): Int {
        timestamps.forEach(pendingPresentationTimesUs::addLast)
        return timestamps.size
    }
}

internal class YlPendingPcmWrite {
    private var data: ByteArray? = null
    private var offset = 0

    val hasData: Boolean get() = data != null

    fun enqueue(bytes: ByteArray) {
        check(data == null) { "Previous PCM data has not been written" }
        if (bytes.isNotEmpty()) data = bytes
    }

    fun writeAvailable(writer: (ByteArray, Int, Int) -> Int): Int {
        val current = data ?: return 0
        val remaining = current.size - offset
        val written = writer(current, offset, remaining)
        require(written in 0..remaining) { "PCM writer returned an invalid byte count" }
        offset += written
        if (offset == current.size) clear()
        return written
    }

    fun clear() {
        data = null
        offset = 0
    }
}

internal object YlAudioClockEstimator {
    fun positionUs(
        firstPresentationUs: Long,
        sampleRate: Int,
        hardwareFramePosition: Long,
        hardwareTimestampNs: Long,
        nowNs: Long,
        speed: Double,
        writtenFrames: Long,
    ): Long {
        // Enqueuing PCM is not evidence of consumption. Bluetooth startup
        // latency must not become a permanent lead on the video clock.
        if (sampleRate <= 0 || hardwareFramePosition == 0L) return firstPresentationUs
        val hardwarePositionUs = firstPresentationUs +
            hardwareFramePosition * 1_000_000L / sampleRate
        val elapsedUs = ((nowNs - hardwareTimestampNs).coerceAtLeast(0) / 1000 * speed).toLong()
        val lastWrittenPositionUs = firstPresentationUs + writtenFrames * 1_000_000L / sampleRate
        return (hardwarePositionUs + elapsedUs).coerceIn(firstPresentationUs, lastWrittenPositionUs)
    }
}

internal object YlAudioPlaybackRatePolicy {
    fun shouldApply(speed: Float, parametersWereApplied: Boolean): Boolean =
        parametersWereApplied || speed != 1f
}

/** Hardware first; the historical geometry envelope is only an extra bound, never admission. */
internal class YlNativePlaybackPlanner(
    private val admittedSoftware: (YlNativeStreamInfo) -> Boolean = { false },
    private val admittedPlatformAv1: (YlNativeStreamInfo) -> Boolean = { false },
    private val supportsHardwareConfiguration: (YlNativeStreamInfo) -> Boolean,
) {
    fun chooseVideoPath(stream: YlNativeStreamInfo): YlNativeVideoPath {
        if (stream.codec == YlNativeCodec.DOLBY_VISION) {
            throw YlBoundaryException(YlFailureKind.DOLBY_VISION_UNSUPPORTED)
        }
        // AV1 uses raw OBUs. Never pass them through the AVC/HEVC Annex B path.
        if (stream.codec == YlNativeCodec.AV1 && admittedPlatformAv1(stream)) {
            return YlNativeVideoPath.PLATFORM_AV1
        }
        if (stream.codec !in setOf(YlNativeCodec.H264, YlNativeCodec.HEVC)) {
            return YlNativeVideoPath.UNSUPPORTED
        }
        if (supportsHardwareConfiguration(stream)) return YlNativeVideoPath.HARDWARE
        val inEnvelope = stream.width in 1..1920 && stream.height in 1..1080 &&
            (stream.frameRate.isFinite() && stream.frameRate > 0.0 && stream.frameRate <= 30.0)
        return if (inEnvelope && admittedSoftware(stream)) YlNativeVideoPath.SOFTWARE else YlNativeVideoPath.UNSUPPORTED
    }
}

internal class YlNativeTickSchedule(private val intervalMs: Long) {
    private var lastMs = 0L
    private var generation: Long? = null

    fun due(nowMs: Long, currentGeneration: Long): Boolean {
        if (generation == currentGeneration && nowMs - lastMs < intervalMs) return false
        generation = currentGeneration
        lastMs = nowMs
        return true
    }
}
