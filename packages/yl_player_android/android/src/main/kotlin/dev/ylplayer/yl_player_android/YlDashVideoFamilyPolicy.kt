@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes

/** A missing transfer does not erase the known codec path during Period lookahead. */
internal data class YlDashVideoFamily(val dolbyProfile: String?, val transfer: Int?) {
    fun compatible(other: YlDashVideoFamily) = dolbyProfile == other.dolbyProfile &&
        (transfer == null || other.transfer == null || transfer == other.transfer)
}

/** Session-scoped colour intent shared by the DASH selector and decoded output gate.
 * Seek/reprepare may fill a missing transfer, but never discard a confirmed one. */
internal class YlDashVideoFamilyPolicy(initial: YlDashVideoFamily? = null) {
    @Volatile var accepted: YlDashVideoFamily? = initial
        private set

    /** Restore occurs while this engine is quiesced, before its streams are activated. */
    fun restore(value: YlDashVideoFamily?) {
        if (value != null) merge(value)
    }

    var onAccepted: (() -> Unit)? = null

    fun compatible(format: Format) = try {
        val next = family(format)
        accepted?.compatible(next) != false
    } catch (_: YlBoundaryException) { false }

    fun accept(format: Format) = merge(family(format))

    fun verifyOutput(format: Format, decodedTransfer: Int?) = merge(family(format, decodedTransfer, decoded = true))

    private fun merge(next: YlDashVideoFamily) {
        val current = accepted
        if (current != null) {
            if (!current.compatible(next)) unsupported()
            if (current.transfer != null || next.transfer == null) return
        }
        accepted = next
        if (next.transfer != null || next.dolbyProfile != null) onAccepted?.invoke()
    }

    private fun family(format: Format, decodedTransfer: Int? = null, decoded: Boolean = false): YlDashVideoFamily {
        val transfer = decodedTransfer?.takeUnless { it == Format.NO_VALUE }
            ?: format.colorInfo?.colorTransfer?.takeUnless { it == Format.NO_VALUE }
        if (format.sampleMimeType == MimeTypes.VIDEO_DOLBY_VISION) {
            val codec = format.codecs?.lowercase() ?: unsupported()
            val (type, profile) = dolbyCodec.matchEntire(codec)?.destructured ?: unsupported()
            // Profile 7 does not identify MEL vs FEL. This Media3 path has no evidence
            // of a complete enhancement-layer decoder, so never choose a BL fallback.
            if (profile == "07") unsupported()
            val base = if (type == "dvhe" || type == "dvh1") "hevc" else "avc"
            return YlDashVideoFamily("$base:$profile", transfer)
        }
        val plain = transfer ?: if (decoded) C.COLOR_TRANSFER_SDR else null
        if (format.colorInfo?.hdrStaticInfo != null && plain == C.COLOR_TRANSFER_SDR) unsupported()
        return when (plain) {
            null, C.COLOR_TRANSFER_SDR, C.COLOR_TRANSFER_ST2084, C.COLOR_TRANSFER_HLG -> YlDashVideoFamily(null, plain)
            else -> unsupported()
        }
    }

    private fun unsupported(): Nothing = throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)

    private companion object {
        val dolbyCodec = Regex("""(dvhe|dvh1|dvav|dva1)\.(\d{2})\.\d{2}""")
    }
}
