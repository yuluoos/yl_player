package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.exoplayer.dash.DashSegmentIndex
import androidx.media3.exoplayer.dash.manifest.Period
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

// Use the manifest's actual timestamps, including audio rounding. Never
// construct a segment URL from a filename or extrapolate past a Period.
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal object YlDashPairPlan {
    private class Track(val index: DashSegmentIndex, val base: String, val durationUs: Long) {
        fun segment(startUs: Long): HttpUrl? {
            val n = index.getSegmentNum(startUs, durationUs)
            if (n < index.firstSegmentNum || n - index.firstSegmentNum >= index.getSegmentCount(durationUs) ||
                index.getTimeUs(n) != startUs || index.getDurationUs(n, durationUs) !in 100_000L..1_100_000L) return null
            val uri = index.getSegmentUrl(n)
            if (uri.start != 0L || uri.length != C.LENGTH_UNSET.toLong()) return null
            return uri.resolveUriString(base).toHttpUrlOrNull()
        }
    }

    fun create(period: Period, durationUs: Long, calls: YlInitCalls): ((Long, Long) -> Unit)? {
        fun track(type: Int, count: Int): Track? {
            val variants = period.adaptationSets.singleOrNull { it.type == type }?.representations ?: return null
            if (variants.size != count || variants.any { it.format.drmInitData != null }) return null
            val low = variants.minBy { it.format.bitrate }
            if (low.format.bitrate !in 1..1_000_000 || variants.count { it.format.bitrate == low.format.bitrate } != 1 ||
                low.indexUri != null || low.initializationUri == null) return null
            return Track(low.index ?: return null, low.baseUrls.singleOrNull()?.url ?: return null, durationUs)
        }
        val video = track(C.TRACK_TYPE_VIDEO, 2) ?: return null
        val audio = track(C.TRACK_TYPE_AUDIO, 1) ?: return null
        return pair@{ v, a ->
            val vu = video.segment(v) ?: return@pair
            val au = audio.segment(a) ?: return@pair
            calls.prepare(listOf(vu, au))
        }
    }
}
