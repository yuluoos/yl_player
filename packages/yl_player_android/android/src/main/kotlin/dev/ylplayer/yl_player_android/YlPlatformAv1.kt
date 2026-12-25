package dev.ylplayer.yl_player_android

import android.content.Context
import android.content.pm.PackageManager
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy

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
                stream.kind != YlNativeStreamKind.VIDEO || stream.colorTransfer !in listOf(1, 2, 6)) return false
            val level = YlAndroidDecodeProfiles.av1Level(
                stream.width, stream.height, stream.fpsNumerator, stream.fpsDenominator,
            ) ?: return false
            if (stream.frameRate != stream.fpsNumerator.toDouble() / stream.fpsDenominator) return false
            // The original 180p profile permits unspecified metadata. Other
            // profiles require matching FFmpeg matrix and transfer identifiers.
            if (stream.height != 180) {
                if (stream.colorRange != 1) return false
                val bt601 = isSd(stream) && stream.fpsNumerator == 30 &&
                    stream.colorSpace == 6 && stream.colorTransfer == 6
                if (!bt601 && !bt709(stream)) return false
            }
            // av1C marker/version, Main profile, 8-bit non-monochrome 4:2:0.
            // The bundled FFmpeg demuxer can leave profile/pixel format unknown.
            val config = stream.codecConfig
            return config.size in 4..MAX_PACKET && config[0] == 0x81.toByte() &&
                config[1].toInt() == level && config[2].toInt() == 0x0c &&
                stream.profile in listOf(-99, 0) && stream.bitDepth in listOf(0, 8) && stream.chroma in listOf(0, 420)
        }

        private fun isSd(stream: YlNativeStreamInfo) = stream.height == 360 || stream.height == 480
        private fun bt709(stream: YlNativeStreamInfo) = stream.colorSpace == 1 && stream.colorTransfer == 1

        // Called only for admitted platform AV1 streams.
        fun needsRgbConversion(stream: YlNativeStreamInfo) = isSd(stream) && bt709(stream)

        // Composing these RGB frames through a Flutter texture as well as
        // uploading them exceeds the sustained CPU limit at 30 fps.
        fun needsNativeSurface(stream: YlNativeStreamInfo) =
            needsRgbConversion(stream) && stream.fpsNumerator == 30 && stream.fpsDenominator == 1

        // Interpolation is capped at one frame of the admitted stream.
        fun frameDurationUs(stream: YlNativeStreamInfo): Long =
            1_000_000L * stream.fpsDenominator / stream.fpsNumerator

        // RGB uploads add work even for SD. Under CPU pressure give these
        // streams the same VOD pacing as high-rate full HD.
        fun pressureFrameUs(stream: YlNativeStreamInfo): Long? =
            if (needsRgbConversion(stream) || (stream.height == 1080 && stream.frameRate > 25.0)) {
                frameDurationUs(stream)
            } else null

        // Charge time already spent decoding and feeding PCM. dav1d needs
        // multiple input packets before it can return a picture. If input
        // falls within six frames of the audio head, recover 1/8 of a
        // frame per packet. Below four frames dav1d risks falling behind
        // during continuous playback. Recover 1/4 in that band, keeping
        // the separate CPU backoff intact.
        fun pressureDelayMs(frameUs: Long, previousNs: Long?, nowNs: Long, packetLeadUs: Long? = null): Long {
            if (previousNs == null) return 16L
            val catchUpUs = when {
                packetLeadUs == null || packetLeadUs < 0 -> 0L
                packetLeadUs < frameUs * 4 -> frameUs / 4
                packetLeadUs <= frameUs * 6 -> frameUs / 8
                else -> 0L
            }
            val intervalNs = (frameUs - catchUpUs) * 1000
            return (intervalNs - (nowNs - previousNs)).coerceIn(0L, intervalNs) / 1_000_000L
        }

        // On network VOD, a seek can overlap HTTP reads, decoder
        // preroll and composition. Start backing off in the final 12% of
        // the CPU allowance. Add 1 ms per 16 ms consumed in that band,
        // at most 22 ms for our 3 s limit. No delay carries to later windows.
        fun networkBackoffMs(pressureHeadroomNs: Long): Long {
            val reserveNs = LIMITS.maxCpuNs * 12 / 100
            return (reserveNs - pressureHeadroomNs).coerceAtLeast(0L) / 16_000_000L
        }

        @Suppress("DEPRECATION")
        fun available(context: Context, stream: YlNativeStreamInfo, policy: AndroidDecoderPolicy): Boolean {
            if (!accepts(stream, policy) || Build.VERSION.SDK_INT != 31 ||
                Build.FINGERPRINT != YlAndroidDecodeProfiles.FIRMWARE) return false
            return runCatching {
                val module = context.packageManager.getPackageInfo("com.google.android.media.swcodec", PackageManager.MATCH_APEX)
                if (module.longVersionCode != 372042380L) return false
                val format = MediaFormat.createVideoFormat("video/av01", stream.width, stream.height)
                format.setFloat(MediaFormat.KEY_FRAME_RATE, stream.frameRate.toFloat())
                if (needsRgbConversion(stream)) {
                    format.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
                }
                MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.any {
                    it.name == NAME && !it.isEncoder && it.isSoftwareOnly && !it.isHardwareAccelerated &&
                        it.getCapabilitiesForType("video/av01").isFormatSupported(format)
                }
            }.getOrDefault(false)
        }

        fun acquire(context: Context) = YlPlatformAv1(YlSoftwareDecodeServices.observations(context))
    }
}
