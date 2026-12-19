package dev.ylplayer.yl_player_android

import androidx.annotation.OptIn
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.mediacodec.MediaCodecInfo
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import dev.ylplayer.yl_player_android.pigeon.AndroidPlaybackStatus

internal data class YlCodecDescriptor(
    val name: String,
    val hardwareAccelerated: Boolean,
    val softwareOnly: Boolean,
    val canonicalName: String = name,
    val supportedTypes: List<String> = emptyList(),
)

internal data class YlVideoEnvelope(
    val maxWidth: Int?,
    val maxHeight: Int?,
    val maxFrameRate: Double?,
) {
    fun intersect(maxWidth: Int?, maxHeight: Int?): YlVideoEnvelope = copy(
        maxWidth = minimum(this.maxWidth, maxWidth),
        maxHeight = minimum(this.maxHeight, maxHeight),
    )
}

internal fun videoEnvelope(
    tier: YlDeviceTier,
    displayRate: Double?,
): YlVideoEnvelope = if (tier == YlDeviceTier.CONSTRAINED) {
    YlVideoEnvelope(
        maxWidth = 1920,
        maxHeight = 1080,
        maxFrameRate = minimum(30.0, displayRate),
    )
} else {
    YlVideoEnvelope(null, null, displayRate)
}

internal fun isHardwareCodecName(decoderName: String): Boolean {
    val name = decoderName.lowercase()
    if (
        name.startsWith("omx.google.") ||
        name.startsWith("c2.android.") ||
        name.startsWith("c2.google.") ||
        name.startsWith("omx.pv.") ||
        name == "omx.qcom.video.decoder.hevcswvdec" ||
        name.contains("software") ||
        name.contains(".sw.") ||
        name.contains("ffmpeg")
    ) {
        return false
    }
    return name.startsWith("omx.") || name.startsWith("c2.")
}

internal fun shouldAcceptCodec(
    mimeType: String,
    name: String,
    hardwareAccelerated: Boolean,
    softwareOnly: Boolean,
): Boolean {
    if (!MimeTypes.isVideo(mimeType)) return true
    if (softwareOnly) return false
    return hardwareAccelerated
}

internal fun hasExplicitHardwareDecoder(
    mimeType: String,
    candidates: List<YlCodecDescriptor>,
    apiLevel: Int = android.os.Build.VERSION.SDK_INT,
): Boolean = !MimeTypes.isVideo(mimeType) || YlDecoderEvidenceProvider(apiLevel, candidates).hardwareAttainable

@OptIn(UnstableApi::class)
internal class YlHardwareCodecSelector(
    delegate: MediaCodecSelector = MediaCodecSelector.DEFAULT,
    evidence: YlDecoderEvidenceProvider = YlDecoderEvidenceProvider.collect(),
) : MediaCodecSelector {
    private val delegate = YlPolicyCodecSelector(dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy.HARDWARE_REQUIRED, delegate, evidence)
    override fun getDecoderInfos(
        mimeType: String,
        requiresSecureDecoder: Boolean,
        requiresTunnelingDecoder: Boolean,
    ): List<MediaCodecInfo> = delegate.getDecoderInfos(
        mimeType,
        requiresSecureDecoder,
        requiresTunnelingDecoder,
    )
}

private fun minimum(first: Int?, second: Int?): Int? = when {
    first == null -> second
    second == null -> first
    else -> minOf(first, second)
}

private fun minimum(first: Double?, second: Double?): Double? = when {
    first == null -> second
    second == null -> first
    else -> minOf(first, second)
}

/** v2 selection preference, deliberately separate from positive hardware evidence. */
@OptIn(UnstableApi::class)
internal class YlPolicyCodecSelector(
    private val policy: dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy,
    private val delegate: MediaCodecSelector = MediaCodecSelector.DEFAULT,
    private val evidence: YlDecoderEvidenceProvider = YlDecoderEvidenceProvider.collect(),
) : MediaCodecSelector {
    override fun getDecoderInfos(mimeType: String, requiresSecureDecoder: Boolean, requiresTunnelingDecoder: Boolean): List<MediaCodecInfo> {
        val codecs = delegate.getDecoderInfos(mimeType, requiresSecureDecoder, requiresTunnelingDecoder)
        if (!MimeTypes.isVideo(mimeType)) return codecs
        // Preserve platform order among eligible legacy vendor candidates. Their
        // names do not establish hardware evidence for strict playback.
        // Unbudgeted MediaCodec software remains excluded under every policy.
        return codecs.filter { !it.softwareOnly && evidence.allowsPlayback(policy, it.name) }
    }
}

/** API metadata is proof only when it matches the decoder actually initialized. */
internal class YlDecoderEvidenceProvider(val apiLevel: Int, private val records: List<YlCodecDescriptor>) {
    val hardwareAttainable get() = records.any { mode(it.name) == dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.HARDWARE }
    val capability get() = if (apiLevel >= 29 && records.isNotEmpty()) dev.ylplayer.yl_player_android.pigeon.AndroidDecoderEvidence.HARDWARE_AND_SOFTWARE else dev.ylplayer.yl_player_android.pigeon.AndroidDecoderEvidence.NONE
    val hardwareCodecs get() = records.filter { mode(it.name) == dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.HARDWARE }
        .flatMap { it.supportedTypes }.map(String::lowercase)
        .filter { Regex("video/[a-z0-9][a-z0-9._+-]{0,121}").matches(it) }.distinct().sorted()
    fun mode(initializedName: String?): dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode {
        val unknown = dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.UNKNOWN
        if (apiLevel < 29 || initializedName == null) return unknown
        val canonical = records.filter { it.name == initializedName || it.canonicalName == initializedName }.map { it.canonicalName }.toSet()
        val matched = records.filter { it.canonicalName in canonical }
        if (matched.isEmpty()) return unknown
        return when {
            matched.all { it.softwareOnly && !it.hardwareAccelerated } -> dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.SOFTWARE
            matched.all { it.hardwareAccelerated && !it.softwareOnly } -> dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.HARDWARE
            else -> unknown
        }
    }
    fun allowsPlayback(policy: dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy, initializedName: String?): Boolean {
        if (mode(initializedName) == dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.HARDWARE) return true
        return apiLevel < 29 &&
            policy != dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy.HARDWARE_REQUIRED &&
            initializedName != null && isHardwareCodecName(initializedName)
    }
    fun satisfiesRequired(hasVideo: Boolean, initializedName: String?) = !hasVideo || mode(initializedName) == dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.HARDWARE
    companion object {
        fun collect(api: Int = android.os.Build.VERSION.SDK_INT,
            codecInfos: () -> Array<android.media.MediaCodecInfo> = { android.media.MediaCodecList(android.media.MediaCodecList.ALL_CODECS).codecInfos },
        ): YlDecoderEvidenceProvider {
            val records = if (api >= 29) runCatching {
                codecInfos()
                    .filter { !it.isEncoder && it.supportedTypes.any { type -> type.lowercase().startsWith("video/") } }
                    .map { YlCodecDescriptor(it.name, it.isHardwareAccelerated, it.isSoftwareOnly, it.canonicalName, it.supportedTypes.toList()) }
            }.getOrDefault(emptyList()) else emptyList()
            return YlDecoderEvidenceProvider(api, records)
        }
    }
}


/** Worker-owned READY/evidence latch, reset for every decoder acquisition. The lease authority
 * owns its deadline; this gate never acquires a decoder or publishes a session. */
internal class YlInitializedDecoderGate(private val policy: dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy) {
    var ready = kotlinx.coroutines.CompletableDeferred<YlEngineSnapshot>()
        private set
    fun reset() { ready = kotlinx.coroutines.CompletableDeferred() }
    /** A restore operation can span automatic media epochs. Keep its pending waiter while
     * Core clears decoder evidence and fences old callbacks; completed epochs get a new gate. */
    fun resetForEpoch() { if (ready.isCompleted) reset() }
    fun fail(kind: YlFailureKind, cause: Throwable? = null) { ready.completeExceptionally(YlBoundaryException(kind, cause)) }
    fun accept(snapshot: YlEngineSnapshot) {
        when (snapshot.status) {
            AndroidPlaybackStatus.READY, AndroidPlaybackStatus.PLAYING -> Unit
            AndroidPlaybackStatus.PAUSED -> if (!snapshot.decoderReadyWhilePaused) return
            else -> return
        }
        if (policy == dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy.HARDWARE_REQUIRED) {
            if (snapshot.videoTracks.isEmpty() && snapshot.audioTracks.isNotEmpty()) { ready.complete(snapshot); return }
            // READY with declared but unselected video cannot initialize a
            // decoder. Resolve the failure instead of waiting for its identity.
            if (snapshot.videoTracks.isNotEmpty() && snapshot.videoTracks.none { it.isSelected }) {
                fail(YlFailureKind.DECODER_UNAVAILABLE); return
            }
            if (snapshot.decoderIdentity == null) return
            if (snapshot.decoderMode != dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode.HARDWARE) { fail(YlFailureKind.DECODER_UNAVAILABLE); return }
        }
        ready.complete(snapshot)
    }
}
