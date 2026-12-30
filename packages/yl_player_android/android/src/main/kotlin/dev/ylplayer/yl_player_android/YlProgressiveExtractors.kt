@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package dev.ylplayer.yl_player_android

import androidx.media3.common.ParserException
import androidx.media3.common.C
import androidx.media3.extractor.*
import androidx.media3.extractor.mkv.MatroskaExtractor
import dev.ylplayer.yl_player_android.pigeon.AndroidSourceKind
import dev.ylplayer.yl_player_android.pigeon.AndroidStreamIntent

/** Only finite, explicitly requested FLV needs the new seek route. Automatic
 * network sources retain the established streaming extractor. */
internal fun requiresOwnedFlvSeek(kind: AndroidSourceKind, intent: AndroidStreamIntent): Boolean =
    kind != AndroidSourceKind.NETWORK || intent == AndroidStreamIntent.ON_DEMAND

/** Route formats whose default extractor cannot preserve seek or video timing.
 * PS must not be mistaken for raw MP3; AVI needs verified presentation timing
 * and FLV needs indexed seeking. The owned demux uses the same managed source. */
internal class YlProgressiveExtractors(
    private val routeFlvForSeek: Boolean = true,
    private val allowMatroskaPreroll: Boolean = false,
) : ExtractorsFactory {
    override fun createExtractors(): Array<Extractor> {
        val extractors = DefaultExtractorsFactory().createExtractors()
        if (allowMatroskaPreroll) {
            for ((index, extractor) in extractors.withIndex()) {
                if (extractor.underlyingImplementation is MatroskaExtractor) {
                    extractors[index] = ShortMatroskaExtractor(extractor)
                }
            }
        }
        return arrayOf<Extractor>(OwnedRoute(routeFlvForSeek)) + extractors
    }

    internal class OwnedRoute(private val routeFlvForSeek: Boolean = true) : Extractor {
        override fun sniff(input: ExtractorInput): Boolean {
            val header = ByteArray(12)
            val owned = try {
                input.peekFully(header, 0, header.size, true) && (
                    (header.copyOfRange(0,4).contentEquals("RIFF".toByteArray()) &&
                        header.copyOfRange(8,12).contentEquals("AVI ".toByteArray())) ||
                    (routeFlvForSeek && header[0] == 70.toByte() && header[1] == 76.toByte() && header[2] == 86.toByte() &&
                        header[3] == 1.toByte() && (header[4].toInt() and 0xfa) == 0))
            } catch (_: java.io.EOFException) { false }
            input.resetPeekPosition()
            if (owned || isProgramStreamPack(input)) throw ParserException.createForUnsupportedContainerFeature("Container requires the owned seek and video demux route.")
            return false
        }
        override fun init(output: ExtractorOutput) = error("Owned routing probe cannot be selected")
        override fun read(input: ExtractorInput, seekPosition: PositionHolder): Int = error("Owned routing probe cannot read samples")
        override fun seek(position: Long, timeUs: Long) = Unit
        override fun release() = Unit

        /** Complete MPEG-1/2 pack markers and MPEG-2 stuffing, using at most 21 bytes. */
        private fun isProgramStreamPack(input: ExtractorInput): Boolean {
            val bytes = ByteArray(21)
            fun at(index: Int) = bytes[index].toInt() and 255
            return try {
                if (!input.peekFully(bytes, 0, 12, true)) return false
                if (at(0) != 0 || at(1) != 0 || at(2) != 1 || at(3) != 0xba) return false
                if (at(4) and 0xf1 == 0x21) return at(6) and 1 == 1 && at(8) and 1 == 1 &&
                    at(9) and 0x80 == 0x80 && at(11) and 1 == 1
                if (!input.peekFully(bytes, 12, 2, true)) return false
                if (at(4) and 0xc4 != 0x44 || at(6) and 4 != 4 || at(8) and 4 != 4 ||
                    at(9) and 1 != 1 || at(12) and 3 != 3 || at(13) and 0xf8 != 0xf8) return false
                val stuffing = at(13) and 7
                if (!input.peekFully(bytes, 14, stuffing, true)) return false
                (14 until 14 + stuffing).all { at(it) == 255 }
            } catch (_: java.io.EOFException) { false }
        }
    }
}

// Media3 resets an unseekable period to time zero, even when the caller
// requested a later position. For a short finite clip the first sample is
// a usable seek point. Preserve that point so the renderer decodes preroll
// but discards it up to the requested time. Never guess a byte offset.
private const val PREROLL_LIMIT_BYTES = 16L * 1024 * 1024

internal fun matroskaPrerollMap(map: SeekMap, length: Long, lastSampleAtEofUs: Long = C.TIME_UNSET): SeekMap {
    // Bound worst-case sequential work to the constrained local VOD envelope.
    if (map !is SeekMap.Unseekable || length !in 1L..PREROLL_LIMIT_BYTES) return map
    val extentUs = if (map.durationUs == C.TIME_UNSET) lastSampleAtEofUs else map.durationUs
    if (extentUs !in 1L..10_000_000L) return map
    return object : ForwardingSeekMap(map) {
        override fun isSeekable() = true
    }
}

private class ShortMatroskaExtractor(delegate: Extractor) : ForwardingExtractor(delegate) {
    private var length = -1L
    private var lastSampleUs = C.TIME_UNSET
    private var pending: SeekMap.Unseekable? = null
    private lateinit var target: ExtractorOutput

    override fun sniff(input: ExtractorInput): Boolean {
        length = input.length
        return super.sniff(input)
    }

    override fun init(output: ExtractorOutput) {
        if (length !in 1L..PREROLL_LIMIT_BYTES) return super.init(output)
        target = output
        super.init(object : ForwardingExtractorOutput(output) {
            override fun seekMap(seekMap: SeekMap) {
                pending = (seekMap as? SeekMap.Unseekable)?.takeIf { it.durationUs == C.TIME_UNSET }
                super.seekMap(matroskaPrerollMap(seekMap, length))
            }

            override fun track(id: Int, type: Int): TrackOutput =
                object : ForwardingTrackOutput(super.track(id, type)) {
                    override fun sampleMetadata(timeUs: Long, flags: Int, size: Int, offset: Int,
                                                cryptoData: TrackOutput.CryptoData?) {
                        if (pending != null) lastSampleUs = maxOf(lastSampleUs, timeUs)
                        super.sampleMetadata(timeUs, flags, size, offset, cryptoData)
                    }
                }
        })
    }

    override fun read(input: ExtractorInput, seekPosition: PositionHolder): Int {
        val result = super.read(input, seekPosition)
        // Streaming muxers can omit both Duration and Cues. Wait until the
        // finite input is exhausted and let Media3 estimate its own duration.
        val map = pending
        if (result == Extractor.RESULT_END_OF_INPUT && map != null) {
            pending = null
            val replacement = matroskaPrerollMap(map, length, lastSampleUs)
            if (replacement !== map) target.seekMap(replacement)
        }
        return result
    }
}
