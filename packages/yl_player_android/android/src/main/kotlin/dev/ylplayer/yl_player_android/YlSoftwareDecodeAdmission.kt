package dev.ylplayer.yl_player_android

/** Exact measured identity. Geometry is pixels, fps a positive rational; no family matching.
 * outputPixelFormat=1 identifies the native 8-bit limited BT.601 -> opaque GL RGBX contract. */
internal data class YlSoftwareDecodeKey(
    val model: String, val osBuild: String, val decoderBuild: String,
    val codec: Int, val profile: Int, val bitDepth: Int, val chroma: Int,
    val width: Int, val height: Int, val fpsNumerator: Int, val fpsDenominator: Int,
    val threads: Int, val outputPixelFormat: Int,
) {
    val valid: Boolean get() = model.isNotBlank() && osBuild.isNotBlank() && decoderBuild.isNotBlank() &&
        codec > 0 && profile >= 0 && bitDepth in listOf(8, 10, 12) && chroma in listOf(400, 420, 422, 444) &&
        width > 0 && height > 0 && width.toLong() * height <= Long.MAX_VALUE / 8 &&
        fpsNumerator > 0 && fpsDenominator > 0 && threads in 1..16 && outputPixelFormat > 0
}

/** Owned bytes/frame counts; process CPU, rolling window and call latency are nanoseconds. */
internal data class YlSoftwareDecodeLimits(
    val maxOwnedBytes: Long, val maxFrames: Int, val maxPacketBytes: Int,
    val windowNs: Long, val maxCpuNs: Long, val maxDecodeWallNs: Long,
) {
    val valid get() = maxOwnedBytes > 0 && maxFrames > 0 && maxPacketBytes > 0 &&
        maxPacketBytes <= maxOwnedBytes && windowNs > 0 && maxCpuNs > 0 && maxDecodeWallNs > 0
}

/** Tests use an empty table by default. Production selects measured profiles explicitly. */
internal class YlSoftwareDecodeAdmission(private val entries: Map<YlSoftwareDecodeKey, YlSoftwareDecodeLimits> = emptyMap()) {
    fun limits(key: YlSoftwareDecodeKey): YlSoftwareDecodeLimits? =
        if (key.valid) entries[key]?.takeIf { it.valid } else null
}

/** Exact Android configurations measured on CPH2065. Keep hardware selection first.
 * The system AV1 component has an independent module version check in YlPlatformAv1. */
internal object YlAndroidDecodeProfiles {
    const val FIRMWARE = "OPPO/CPH2065T2/OP4BDCL1:12/SP1A.210812.016/Q.202206292303:user/release-keys"

    // Main 8-bit 4:2:0. Values are AV1 seq_level_idx_0, not level numbers.
    fun av1Level(width: Int, height: Int, numerator: Int, denominator: Int): Int? = when {
        // Match the exact demuxer ratio, never a rounded 24 or 30 fps.
        denominator == 1001 && (numerator == 24000 || numerator == 30000) -> when {
            width == 1280 && height == 720 -> 5
            width == 1920 && height == 1080 -> 8
            else -> null
        }
        denominator != 1 -> null
        width == 320 && height == 180 && numerator == 24 -> 0
        width == 640 && height == 360 && (numerator == 24 || numerator == 30) -> 1
        width == 854 && height == 480 && (numerator == 24 || numerator == 30) -> 4
        width == 1280 && height == 720 && (numerator == 24 || numerator == 25 || numerator == 30) -> 5
        width == 1920 && height == 1080 && (numerator == 24 || numerator == 25 || numerator == 30) -> 8
        else -> null
    }

    // FFmpeg represents constrained baseline as 512 + 66.
    private val avc = YlSoftwareDecodeKey(
        "OPPO/CPH2065", FIRMWARE, "5b8e095c8cfa5b563885767acbdfc1af1f6059f57ed4ee5de70586b0da43fb2a",
        YlNativeCodec.H264.ordinal, 578, 8, 420, 320, 180, 24, 1, 2, 1,
    )
    val fallback = YlSoftwareDecodeAdmission(mapOf(avc to YlSoftwareDecodeLimits(
        maxOwnedBytes = 32L * 1024 * 1024, maxFrames = 64, maxPacketBytes = 1024 * 1024,
        windowNs = 1_000_000_000, maxCpuNs = 600_000_000, maxDecodeWallNs = 1_000_000_000,
    )))
}
