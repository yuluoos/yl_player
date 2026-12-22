package dev.ylplayer.yl_player_android

import android.content.Context
import android.content.pm.PackageManager
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy

/** AudioTrack may report the same position for longer than a video frame.
 * Only interpolate after observed progress. A stopped head cannot carry the
 * video clock forward indefinitely. After audio drains, only submitted video
 * frames advance the public position, even if decoding stalls. */
internal class YlAv1PresentationClock(private val frameUs: Long) {
    private var head: Long? = null
    private var anchorNs = 0L
    private var progressing = false
    private var tail = false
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

/**
 * A platform software codec runs in the media service. Bound the app's packet queue,
 * process CPU and submission time, and sample device thermal state. Service-owned
 * buffers and CPU are outside the app's accounting, so qualify the module separately.
 */
internal class YlPlatformAv1 private constructor(observe: (Long) -> YlSoftwareDecodeObservation) :
    YlSoftwareDecodeMonitor(LIMITS, YlSoftwareDecodeBudget(LIMITS), observe) {
    // Up to 30 queued packets plus the packet being submitted. Reserve the worst
    // case once, including across seeks, instead of charging after the copy.
    private val reservation = budget.reserve(limits.maxOwnedBytes, limits.maxFrames)

    override fun close() {
        reservation.close()
        super.close()
    }

    companion object {
        const val NAME = "c2.android.av1-dav1d.decoder"
        const val MAX_PACKET = 1024 * 1024
        // MediaCodec initialization overlaps app startup and codec service IPC.
        // Allow short startup bursts, with a sustained 60% app CPU ceiling.
        private val LIMITS = YlSoftwareDecodeLimits(
            (MAX_PENDING_CODEC_PACKETS + 1L) * MAX_PACKET, MAX_PENDING_CODEC_PACKETS + 1, MAX_PACKET,
            windowNs = 5_000_000_000, maxCpuNs = 3_000_000_000, maxDecodeWallNs = 1_000_000_000,
        )

        fun accepts(stream: YlNativeStreamInfo, policy: AndroidDecoderPolicy): Boolean {
            if (policy == AndroidDecoderPolicy.HARDWARE_REQUIRED || stream.codec != YlNativeCodec.AV1 ||
                stream.kind != YlNativeStreamKind.VIDEO || stream.fpsDenominator != 1 ||
                stream.frameRate != stream.fpsNumerator.toDouble() || stream.colorTransfer !in listOf(1, 2, 6)) return false
            val level = YlAndroidDecodeProfiles.av1Level(stream.width, stream.height, stream.fpsNumerator) ?: return false
            if (stream.height >= 720 && (stream.colorSpace != 1 || stream.colorTransfer != 1 ||
                    stream.colorRange != 1)) return false
            // av1C marker/version, Main profile, 8-bit non-monochrome 4:2:0.
            // The bundled FFmpeg demuxer can leave profile/pixel format unknown.
            val config = stream.codecConfig
            return config.size in 4..MAX_PACKET && config[0] == 0x81.toByte() &&
                config[1].toInt() == level && config[2].toInt() == 0x0c &&
                stream.profile in listOf(-99, 0) && stream.bitDepth in listOf(0, 8) && stream.chroma in listOf(0, 420)
        }

        @Suppress("DEPRECATION")
        fun available(context: Context, stream: YlNativeStreamInfo, policy: AndroidDecoderPolicy): Boolean {
            if (!accepts(stream, policy) || Build.VERSION.SDK_INT != 31 ||
                Build.FINGERPRINT != YlAndroidDecodeProfiles.FIRMWARE) return false
            return runCatching {
                val module = context.packageManager.getPackageInfo("com.google.android.media.swcodec", PackageManager.MATCH_APEX)
                if (module.longVersionCode != 372042380L) return false
                val format = MediaFormat.createVideoFormat("video/av01", stream.width, stream.height)
                format.setInteger(MediaFormat.KEY_FRAME_RATE, stream.fpsNumerator)
                MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.any {
                    it.name == NAME && !it.isEncoder && it.isSoftwareOnly && !it.isHardwareAccelerated &&
                        it.getCapabilitiesForType("video/av01").isFormatSupported(format)
                }
            }.getOrDefault(false)
        }

        fun acquire(context: Context) = YlPlatformAv1(YlSoftwareDecodeServices.observations(context))
    }
}
