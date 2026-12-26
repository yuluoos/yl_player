package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.exoplayer.LoadingInfo
import androidx.media3.exoplayer.hls.playlist.HlsMediaPlaylist
import androidx.media3.exoplayer.source.CompositeSequenceableLoaderFactory
import androidx.media3.exoplayer.source.DefaultCompositeSequenceableLoaderFactory
import androidx.media3.exoplayer.source.SequenceableLoader

// Keep Media3's composite clock, end-of-source handling and loader order.
// At the bottom of the ladder the audio loader can get a whole fragment
// ahead while the matching video is still resuming a broken transfer.
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class YlPairedLoaderFactory(
    private val endUs: Long = C.TIME_UNSET,
    private val prepareNext: (() -> Unit)? = null,
    private val constrained: () -> Boolean,
) : CompositeSequenceableLoaderFactory by DefaultCompositeSequenceableLoaderFactory() {
    // A VOD discontinuity can split a final AAC frame into its own
    // tiny segment. Only use declared boundaries, not ordinary A/V drift.
    var hlsInit: YlHlsInitPlan? = null
    private var boundaries = emptySet<Long>()

    fun setHlsBoundaries(playlist: HlsMediaPlaylist?) {
        val segments = playlist?.segments
        boundaries = if (segments == null || !playlist.hasEndTag) emptySet() else buildSet {
            for (i in 1 until segments.size) {
                val segment = segments[i]
                if (segment.relativeDiscontinuitySequence != segments[i - 1].relativeDiscontinuitySequence &&
                    segment.initializationSegment != null) add(segment.relativeStartTimeUs)
            }
        }
    }

    fun forPeriod(durationUs: Long, prepare: (() -> Unit)? = null) =
        YlPairedLoaderFactory(durationUs, prepare, constrained)

    override fun create(loaders: List<SequenceableLoader>, types: List<List<Int>>): SequenceableLoader {
        val factory = DefaultCompositeSequenceableLoaderFactory()
        // HLS can also advertise ID3 or caption groups on its primary stream.
        val audioIndex = types.indexOfFirst { C.TRACK_TYPE_AUDIO in it && C.TRACK_TYPE_VIDEO !in it }
        val videoIndex = types.indexOfFirst { C.TRACK_TYPE_VIDEO in it && C.TRACK_TYPE_AUDIO !in it }
        if (loaders.size != 2 || audioIndex < 0 || videoIndex < 0) return factory.create(loaders, types)
        val video = loaders[videoIndex]
        val audio = loaders[audioIndex]
        val paired = object : SequenceableLoader by audio {
            private var preparedAt = C.TIME_UNSET
            override fun continueLoading(loadingInfo: LoadingInfo): Boolean {
                if (loadingInfo.playbackSpeed != 1f || !constrained() || audio.isLoading) {
                    return audio.continueLoading(loadingInfo)
                }
                val nextVideo = video.nextLoadPositionUs
                val boundary = if (endUs > 0L) endUs else nextVideo.takeIf { it in boundaries }
                val finalAudio = boundary != null && audio.nextLoadPositionUs in (boundary - 100_000L) until boundary
                if (video.isLoading) {
                    val ahead = audio.bufferedPositionUs
                    val behind = video.bufferedPositionUs
                    // Only defer a new request. A low audio queue must still
                    // load in parallel. Video completion wakes the composite.
                    // A short trailing audio sample can gate the entire
                    // next DASH Period. Let it finish beside the last video.
                    val tail = finalAudio || (endUs > 0L && ahead >= endUs - 100_000L)
                    if (!tail && behind >= 0L && ahead > loadingInfo.playbackPositionUs + 500_000L &&
                        ahead > behind + 300_000L) return false
                }
                val started = audio.continueLoading(loadingInfo)
                if (started && finalAudio && boundary != null && preparedAt != boundary &&
                    (nextVideo == C.TIME_END_OF_SOURCE || nextVideo >= boundary)) {
                    preparedAt = boundary
                    if (endUs > 0L) prepareNext?.invoke() else hlsInit?.prepare(boundary)
                }
                return started
            }
        }
        return factory.create(loaders.mapIndexed { i, loader -> if (i == audioIndex) paired else loader }, types)
    }
}
