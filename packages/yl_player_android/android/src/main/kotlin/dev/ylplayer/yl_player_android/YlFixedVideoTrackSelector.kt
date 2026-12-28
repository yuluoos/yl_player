package dev.ylplayer.yl_player_android

import android.content.Context
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.PlaybackException
import androidx.media3.common.TrackGroup
import androidx.media3.common.util.Clock
import androidx.media3.exoplayer.ExoPlaybackException
import androidx.media3.exoplayer.RendererCapabilities
import androidx.media3.exoplayer.source.chunk.MediaChunk
import androidx.media3.exoplayer.source.chunk.MediaChunkIterator
import androidx.media3.exoplayer.trackselection.AdaptiveTrackSelection
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import androidx.media3.exoplayer.trackselection.ExoTrackSelection
import androidx.media3.exoplayer.upstream.BandwidthMeter
import com.google.common.collect.ImmutableList

// The default ten-second upgrade gate cannot be reached with a five-second
// load ceiling. Leave headroom for the next segment without forcing a track.
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal fun ylAdaptiveFactory(maxBufferMs: Int, managedVod: Boolean = false): AdaptiveTrackSelection.Factory {
    val normal = AdaptiveTrackSelection.DEFAULT_MIN_DURATION_FOR_QUALITY_INCREASE_MS
    if (maxBufferMs > normal) return AdaptiveTrackSelection.Factory()
    val threshold = (maxBufferMs * AdaptiveTrackSelection.DEFAULT_BUFFERED_FRACTION_TO_LIVE_EDGE_FOR_QUALITY_INCREASE)
        .toInt().coerceAtLeast(1_000)
    if (managedVod) return YlVodAdaptiveFactory(threshold, maxBufferMs)
    return AdaptiveTrackSelection.Factory(
        threshold,
        AdaptiveTrackSelection.DEFAULT_MAX_DURATION_FOR_QUALITY_DECREASE_MS,
        AdaptiveTrackSelection.DEFAULT_MIN_DURATION_TO_RETAIN_AFTER_DISCARD_MS,
        AdaptiveTrackSelection.DEFAULT_BANDWIDTH_FRACTION,
    )
}

// Only credit consecutive upgrade decisions. A single fast transfer
// followed by an idle, full queue is not evidence of continued recovery.
internal class YlUpgradeWindow(
    val dash: Boolean = false,
    private val now: () -> Long = android.os.SystemClock::elapsedRealtime,
) {
    private var lastMs: Long? = null
    private val windowMs = YlAdaptiveVodReserve.MANAGED_RETRY.ms.toLong()
    private var confirmedMs = 0L
    private var dipAvailable = true
    var deferHlsUpgrade = false
    var recoveredHls = false
        private set
    private var protectHlsReserve = false
    private var lastAlignedTailUs = C.TIME_UNSET
    var pacingHls = false
        private set

    fun observeHlsTail(endUs: Long) {
        recoveredHls = false
        if (!dash && deferHlsUpgrade) lastAlignedTailUs = endUs
    }

    // A long low-tier queue can pass the next restart while bandwidth
    // is still being confirmed. Keep startup and weak-link protection
    // until the extra reserve fills, then leave room for one more short chunk.
    fun paceHls(positionUs: Long, bufferedMs: Long, normalMs: Int, rebuffering: Boolean): Boolean {
        val aheadUs = lastAlignedTailUs - positionUs
        if (protectHlsReserve || lastAlignedTailUs == C.TIME_UNSET || rebuffering || bufferedMs < normalMs ||
            aheadUs !in 1L..(normalMs + YlAdaptiveVodReserve.MANAGED_LOWEST.ms) * 1_000L) {
            pacingHls = false
        } else if (positionUs >= normalMs * 1_000L &&
            bufferedMs >= normalMs + YlAdaptiveVodReserve.MANAGED_LOWEST.ms) {
            pacingHls = true
        }
        return pacingHls
    }

    // A new Period or a queue-size evaluation is not evidence of recovery.
    // Rearm only on an actual high-tier decision at full bandwidth.
    fun allowDip(fits: Boolean, marginal: Boolean): Boolean {
        if (fits) {
            dipAvailable = true
            return false
        }
        if (!marginal || !dipAvailable) return false
        dipAvailable = false
        return true
    }

    fun selectedHigher() {
        recoveredHls = recoveredHls || pacingHls
        clearLookahead()
    }

    fun reset() {
        recoveredHls = false
        clearLookahead()
    }

    private fun clearLookahead() {
        protectHlsReserve = false
        lastAlignedTailUs = C.TIME_UNSET
        pacingHls = false
        resetConfirmation()
    }

    private fun resetConfirmation() {
        lastMs = null
        confirmedMs = 0
    }

    val confirmingDashUpgrade: Boolean
        get() = dash && lastMs?.let { now() - it in 0L..windowMs } == true

    fun allows(enough: Boolean, lowestFits: Boolean = true): Boolean {
        if (!enough) {
            // A full queue is not evidence that the link can sustain the lowest
            // rendition. Keep the reserve through a direct jump to the high tier:
            // draining it during confirmation would leave a gap between samples.
            if (!dash) protectHlsReserve = !lowestFits
            resetConfirmation()
            return false
        }
        val time = now()
        val gap = lastMs?.let { time - it }
        confirmedMs = if (gap == null || gap !in 0..windowMs) 0L
            else minOf(windowMs, confirmedMs + minOf(gap, windowMs / 2))
        lastMs = time
        return confirmedMs >= windowMs
    }
}

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal interface YlPeriodVideo : ExoTrackSelection {
    var precedingQuality: YlVideoQualityIdentity?
    var upgradeWindow: YlUpgradeWindow?
    var buildRetryReserve: Boolean
    // Period origin on the playback timeline, not time since allocation.
    var startupWindowUs: Long
    val onlyLowestRequested: Boolean
    val primingLowest: Boolean
}

// The default 25 s downgrade guard is unreachable on a short VOD buffer.
// Use the existing allocation for upgrades. The queue can protect the
// current video through a brief dip without loading the same time range
// again at a lower bitrate. Media3 still evaluates exclusions first.
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
private class YlVodAdaptiveFactory(
    private val thresholdMs: Int,
    private val normalMs: Int,
) : AdaptiveTrackSelection.Factory(
    thresholdMs,
    AdaptiveTrackSelection.DEFAULT_MAX_DURATION_FOR_QUALITY_DECREASE_MS,
    AdaptiveTrackSelection.DEFAULT_MIN_DURATION_TO_RETAIN_AFTER_DISCARD_MS,
    AdaptiveTrackSelection.DEFAULT_BANDWIDTH_FRACTION,
) {
    override fun createAdaptiveTrackSelection(
        group: TrackGroup, tracks: IntArray, type: Int, bandwidthMeter: BandwidthMeter,
        checkpoints: ImmutableList<AdaptiveTrackSelection.AdaptationCheckpoint>,
    ): AdaptiveTrackSelection {
        if (group.type != C.TRACK_TYPE_VIDEO) {
            return super.createAdaptiveTrackSelection(group, tracks, type, bandwidthMeter, checkpoints)
        }
        return object : AdaptiveTrackSelection(
            group, tracks, type, bandwidthMeter, thresholdMs.toLong(),
            AdaptiveTrackSelection.DEFAULT_MAX_DURATION_FOR_QUALITY_DECREASE_MS.toLong(),
            AdaptiveTrackSelection.DEFAULT_MIN_DURATION_TO_RETAIN_AFTER_DISCARD_MS.toLong(),
            AdaptiveTrackSelection.DEFAULT_MAX_WIDTH_TO_DISCARD, AdaptiveTrackSelection.DEFAULT_MAX_HEIGHT_TO_DISCARD,
            AdaptiveTrackSelection.DEFAULT_BANDWIDTH_FRACTION, AdaptiveTrackSelection.DEFAULT_BUFFERED_FRACTION_TO_LIVE_EDGE_FOR_QUALITY_INCREASE,
            checkpoints, Clock.DEFAULT,
        ), YlPeriodVideo {
            override var precedingQuality: YlVideoQualityIdentity? = null
            override var upgradeWindow: YlUpgradeWindow? = null
            private var upgrading = false
            private var canBridgeDip = false
            private var bridgedFirstChunk: YlUpgradeWindow? = null
            override var buildRetryReserve = false
            override var startupWindowUs = C.TIME_UNSET
            // A later downgrade cannot prove earlier requests were low.
            private var requested = false
            private var higher = false
            override val onlyLowestRequested get() = requested && !higher
            private var startupReserve = false
            override var primingLowest = false
                private set
            private var speed = 1f
            private var retained: Format? = null
            private var requiredBitrate = 0L

            override fun onPlaybackSpeed(playbackSpeed: Float) {
                if (speed != playbackSpeed) {
                    upgradeWindow?.reset()
                    bridgedFirstChunk = null
                }
                speed = playbackSpeed
                super.onPlaybackSpeed(playbackSpeed)
            }

            override fun onDiscontinuity() {
                super<AdaptiveTrackSelection>.onDiscontinuity()
                bridgedFirstChunk = null
                upgradeWindow?.reset()
            }

            // Keep at least four short chunks in reserve. At half the
            // declared throughput one more chunk can cost two playout
            // durations, consuming one of the five buffered durations.
            private fun coveredBudget(bitrate: Long, durationUs: Long, bufferedUs: Long, overlap: Boolean = false): Long {
                // Only after an aligned HLS recovery. The buffer here
                // already excludes the overlap chunk discounted by Media3.
                val window = upgradeWindow
                canBridgeDip = (window?.dash == true || (overlap && window?.recoveredHls == true)) && speed == 1f &&
                    durationUs in 1..minOf(1_000_000L, bufferedUs / 5)
                return (bitrate + 1) / 2
            }

            // Media3 already reserves 30% of the link. For the same short
            // tier only, budget up to 1.25 segment durations for delivery
            // and leave a quarter in the queue. A shrinking queue therefore
            // raises the required rate instead of indefinitely hiding a dip.
            private fun shortSegmentBudget(bitrate: Long, durationUs: Long, bufferUs: Long): Long? {
                if (durationUs !in 1..1_000_000L || bufferUs < durationUs) return null
                val marginUs = (durationUs + 3) / 4
                val deliveryUs = minOf(bufferUs - marginUs, durationUs + durationUs / 4)
                if (deliveryUs <= 0) return null
                val denominator = 10 * deliveryUs
                return (7 * bitrate * durationUs + denominator - 1) / denominator
            }

            // The first DASH request can be initialization only. Peek and
            // rewind the actual next segment so Media3 sees the same iterator.
            private fun adjacentTier(bufferUs: Long, full: Boolean, iterators: Array<MediaChunkIterator>): Format? {
                val previous = precedingQuality ?: return null
                // DASH Representation IDs and ordering are local to a Period.
                // Never carry a tier across an ambiguous or changed ladder.
                if (previous.width <= 0 || previous.height <= 0) return null
                val index = (0 until length()).singleOrNull {
                    YlVideoSelectionPolicy.renditionIdentity(getFormat(it)) == previous
                } ?: return null
                val candidate = getFormat(index)
                if (candidate.bitrate <= 0 ||
                    (selectionReason != C.SELECTION_REASON_UNKNOWN && selectedFormat !== candidate)
                ) return null
                val chunks = iterators.getOrNull(index) ?: return null
                return try {
                    if (!chunks.next() || chunks.chunkStartTimeUs != 0L) return null
                    val durationUs = chunks.chunkEndTimeUs
                    val bitrate = candidate.bitrate.toLong()
                    requiredBitrate = if (full && durationUs in 1..bufferUs / 3) {
                        coveredBudget(bitrate, durationUs, bufferUs)
                    } else {
                        shortSegmentBudget(bitrate, durationUs, bufferUs) ?: return null
                    }
                    candidate
                } finally {
                    chunks.reset()
                }
            }

            override fun updateSelectedTrack(
                playbackPositionUs: Long, bufferedDurationUs: Long, availableDurationUs: Long,
                queue: List<MediaChunk>, mediaChunkIterators: Array<MediaChunkIterator>,
            ) {
                if (speed <= 1f || playbackPositionUs >= 0) buildRetryReserve = false
                // Media3 scales bandwidth for speed. Check the playout reserve in wall time too.
                val full = bufferedDurationUs >= normalMs * 1_000L * speed.toDouble()
                // At a DASH boundary the new selection has no history yet.
                // Only an adjacent, matching low tier can continue the window.
                upgrading = upgradeWindow != null && speed == 1f && length() == 2 &&
                    getFormat(1).bitrate in 1 until getFormat(0).bitrate &&
                    if (selectionReason != C.SELECTION_REASON_UNKNOWN) selectedIndex == 1
                    else precedingQuality != null &&
                        precedingQuality == YlVideoSelectionPolicy.renditionIdentity(getFormat(1))
                val boundary = if (precedingQuality != null && speed == 1f && bufferedDurationUs > 0 &&
                    queue.isEmpty() && playbackPositionUs == -bufferedDurationUs
                ) adjacentTier(bufferedDurationUs, full, mediaChunkIterators) else null
                if (boundary == null) {
                    precedingQuality = null
                    bridgedFirstChunk = null
                }
                if (boundary != null) {
                    retained = boundary
                } else if ((speed == 1f || (speed > 1f && full)) &&
                    selectionReason != C.SELECTION_REASON_UNKNOWN
                ) {
                    val last = queue.lastOrNull()
                    // Mirror Media3's queue lookup. HLS may queue a muxed
                    // variant while the selectable group is video-only.
                    val index = last?.let { indexOf(it.trackFormat) } ?: C.INDEX_UNSET
                    val current = if (index == C.INDEX_UNSET) selectedFormat else getFormat(index)
                    val bitrate = current.bitrate.toLong()
                    // HLS without independent segments discounts exactly
                    // the last chunk. Switching would download it again.
                    // The discount clamps to zero inside the first chunk.
                    // Only count a matching, completed tail that is still
                    // at least half playable.
                    val overlap = speed == 1f && last != null && last.isLoadCompleted &&
                        last.durationUs in 1..1_000_000L && current.width > 0 && current.height > 0 &&
                        last.trackFormat.width == current.width && last.trackFormat.height == current.height &&
                        (last.startTimeUs - playbackPositionUs).coerceAtLeast(0L) == bufferedDurationUs &&
                        last.endTimeUs - playbackPositionUs >= (last.durationUs + 1) / 2
                    // Returning to adaptive playback inside a DASH segment
                    // leaves only its unplayed tail. The first completed
                    // chunk can cover one decision at a sustainable rate.
                    val initialTail = speed == 1f && selectionReason == C.SELECTION_REASON_INITIAL &&
                        queue.size == 1 && last != null && last.isLoadCompleted &&
                        last.trackFormat === current && current === selectedFormat &&
                        last.durationUs in 1..1_000_000L && playbackPositionUs > last.startTimeUs &&
                        last.endTimeUs - playbackPositionUs == bufferedDurationUs &&
                        bufferedDurationUs >= (last.durationUs + 1) / 2
                    // DASH lookahead has a negative Period-relative position.
                    // Once playback crosses zero, require two contiguous
                    // completed chunks of the selected tier as evidence.
                    val prior = queue.getOrNull(queue.size - 2)
                    val lookahead = if (speed == 1f && last != null && last.isLoadCompleted &&
                        last.trackFormat === current && current === selectedFormat &&
                        last.endTimeUs - playbackPositionUs == bufferedDurationUs &&
                        (playbackPositionUs < 0 || (prior != null && prior.isLoadCompleted &&
                            prior.trackFormat === current && prior.endTimeUs == last.startTimeUs))
                    ) shortSegmentBudget(bitrate, last.durationUs, bufferedDurationUs) else null
                    if (bitrate > 0 && (bufferedDurationUs >= thresholdMs * 1_000L || overlap || initialTail || lookahead != null)) {
                        val covered = full && last != null && last.isLoadCompleted &&
                            last.durationUs in 1..bufferedDurationUs / 3
                        if (speed == 1f || covered) retained = current
                        requiredBitrate = when {
                            covered && last != null -> coveredBudget(bitrate, last.durationUs, bufferedDurationUs, overlap)
                            lookahead != null -> lookahead
                            initialTail -> (bitrate * 7 + 9) / 10
                            overlap && last != null -> {
                                val playableUs = last.endTimeUs - playbackPositionUs
                                val budget = shortSegmentBudget(bitrate, last.durationUs, playableUs)
                                minOf((bitrate * 7 + 9) / 10, budget ?: Long.MAX_VALUE)
                            }
                            else -> (bitrate * 7 + 7) / 8
                        }
                    }
                }
                // Preserve the initial tier for two retry windows of media.
                // Allow one short chunk for an in-flight transfer at the end
                // of the startup window so a refill cannot bounce back early.
                val start = startupWindowUs
                if (start != C.TIME_UNSET) {
                    val position = start + playbackPositionUs
                    val retryUs = YlAdaptiveVodReserve.MANAGED_RETRY.ms * 1_000L
                    if (speed != 1f || position >= retryUs + 1_000_000L) startupWindowUs = C.TIME_UNSET
                    val last = queue.lastOrNull()
                    val end = start + (last?.endTimeUs ?: 0L)
                    startupReserve = startupWindowUs != C.TIME_UNSET && position >= 0 &&
                        end >= 2 * retryUs && end - position >= retryUs &&
                        (last == null || last.durationUs in 1L..1_000_000L)
                }
                try {
                    super.updateSelectedTrack(playbackPositionUs, bufferedDurationUs, availableDurationUs, queue, mediaChunkIterators)
                    primingLowest = startupReserve && selectedIndex == length() - 1
                    requested = true
                    if (selectedIndex != length() - 1) {
                        higher = true
                        upgradeWindow?.selectedHigher()
                    } else if (speed == 1f && queue.isNotEmpty()) {
                        upgradeWindow?.observeHlsTail(queue.last().endTimeUs)
                    }
                } finally {
                    canBridgeDip = false
                    upgrading = false
                    startupReserve = false
                    retained = null
                }
            }

            override fun canSelectFormat(format: Format, trackBitrate: Int, effectiveBitrate: Long): Boolean {
                // Budget playout and recovery together. Strong links can
                // still qualify for the high tier; exclusions always win.
                val reserve = buildRetryReserve || startupReserve
                val budget = if (reserve) effectiveBitrate / 3 else effectiveBitrate
                val fits = super.canSelectFormat(format, trackBitrate, budget)
                if (upgrading && format === getFormat(0)) {
                    val window = checkNotNull(upgradeWindow)
                    return window.allows(fits, lowestFits = effectiveBitrate >= getFormat(1).bitrate) &&
                        !window.deferHlsUpgrade
                }
                val keep = !reserve && format === retained && effectiveBitrate >= requiredBitrate
                if (canBridgeDip && !reserve && format === retained && format === getFormat(0)) {
                    // Media3 already discounts bandwidth by 30%.
                    val marginal = !fits && !keep && effectiveBitrate * 20 >= trackBitrate.toLong() * 7
                    val window = checkNotNull(upgradeWindow)
                    // A DASH init request and its first media request can
                    // evaluate the same empty-queue boundary twice. Charge
                    // the dip once, still checking bandwidth and cover.
                    if (marginal && bridgedFirstChunk === window) return true
                    if (window.allowDip(fits, marginal)) {
                        if (precedingQuality != null) bridgedFirstChunk = window
                        return true
                    }
                    bridgedFirstChunk = null
                }
                return fits || keep
            }
        }
    }
}

/** Audio content intent and fixed video quality are enforced on reading-ahead Periods.
 * DefaultTrackSelector runs on ExoPlayer's playback thread. A group-only
 * override cannot cover recreated groups, so enforce the immutable quality before ABR definitions
 * are built. Public mode is changed only by Core's current-Period observation, never by lookahead. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class YlFixedVideoTrackSelector : DefaultTrackSelector {
    constructor(context: Context, loadControl: YlAdaptiveLoadControl) : super(
        context,
        ExoTrackSelection.Factory { definitions, meter, period, timeline ->
            ylAdaptiveFactory(loadControl.currentProfile.maxBufferMs, loadControl.managedStaticVod(timeline, period))
                .createTrackSelections(definitions, meter, period, timeline)
        },
    )
    constructor(context: Context, parameters: Parameters) : super(context, parameters)
    @Volatile private var hostLimits: AndroidQualityConstraint? = null

    fun applyVideoLimits(limits: AndroidQualityConstraint, next: Parameters) {
        // Device and health ceilings can mask a change in explicit host limits.
        val explicit = limits.takeIf { it.maxWidth != null || it.maxHeight != null || it.maxBitrate != null }
        val refresh = hostLimits != explicit && parameters == next
        hostLimits = explicit
        parameters = next
        if (refresh) invalidate(null)
    }

    // Media3 treats unknown dimensions and bitrate as satisfying a maximum.
    // Exclude those tracks only for fields explicitly limited by the host.
    // Keep Media3's capability arrays intact for later changes to the limits.
    private fun eligibleVideo(
        info: MappedTrackInfo, supports: Array<Array<IntArray>>, limits: AndroidQualityConstraint,
    ): Array<Array<IntArray>> {
        val filtered = supports.clone()
        var excluded = false
        var eligible = false
        for (renderer in 0 until info.rendererCount) {
            if (info.getRendererType(renderer) != C.TRACK_TYPE_VIDEO) continue
            val groups = info.getTrackGroups(renderer)
            filtered[renderer] = Array(groups.length) { g ->
                val group = groups[g]
                val flags = supports[renderer][g].clone()
                for (i in 0 until group.length) {
                    val handled = RendererCapabilities.getFormatSupport(flags[i]) == C.FORMAT_HANDLED
                    if (!YlVideoSelectionPolicy.fitsHostLimits(group.getFormat(i), limits)) {
                        flags[i] = RendererCapabilities.create(C.FORMAT_UNSUPPORTED_SUBTYPE)
                        if (handled) excluded = true
                    } else if (handled) eligible = true
                }
                flags
            }
        }
        // A policy conflict must not trigger a decoder retry on another backend.
        if (excluded && !eligible) throw ExoPlaybackException.createForUnexpected(
            YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED), PlaybackException.ERROR_CODE_FAILED_RUNTIME_CHECK)
        return filtered
    }

    // Identity and independent limits travel together. Exo's queued parameters may still
    // contain a superseded health ceiling when a valid explicit fixed command arrives.
    @Volatile var audioIntent: YlAudioIntent? = null
        set(value) {
            if (field == value) return
            field = value
            invalidate(/* parameters */ null)
        }
    var dashVideoFamily: YlDashVideoFamilyPolicy? = null
        set(value) {
            field?.onAccepted = null
            field = value
            value?.onAccepted = { invalidate(/* parameters */ null) }
        }
    @Volatile var fixedIntent: YlFixedVideoIntent? = null
    /** Owned gap PCM is timing, not a replacement content choice. */
    var isDashGapGroup: (androidx.media3.common.TrackGroup) -> Boolean = { false }

    override fun selectAllTracks(
        definitions: Array<ExoTrackSelection.Definition?>,
        mappedTrackInfo: MappedTrackInfo,
        rendererFormatSupports: Array<Array<IntArray>>,
        rendererMixedMimeTypeAdaptationSupports: IntArray,
        params: Parameters,
    ) {
        val groups = (0 until mappedTrackInfo.rendererCount).flatMap { renderer ->
            val available = mappedTrackInfo.getTrackGroups(renderer)
            (0 until available.length).map { available[it] }
        }
        if (groups.isNotEmpty() && groups.all(isDashGapGroup)) {
            super.selectAllTracks(definitions, mappedTrackInfo, rendererFormatSupports, rendererMixedMimeTypeAdaptationSupports, params)
            return
        }
        audioIntent?.let { audio ->
            try {
                val groups = mutableListOf<Pair<androidx.media3.common.TrackGroup, List<Int>>>()
                val owners = mutableListOf<Int>()
                for (renderer in 0 until mappedTrackInfo.rendererCount) {
                    if (mappedTrackInfo.getRendererType(renderer) != C.TRACK_TYPE_AUDIO) continue
                    val audioGroups = mappedTrackInfo.getTrackGroups(renderer)
                    for (index in 0 until audioGroups.length) {
                        val group = audioGroups[index]
                        groups += group to (0 until group.length).filter {
                            RendererCapabilities.getFormatSupport(rendererFormatSupports[renderer][index][it]) == C.FORMAT_HANDLED
                        }
                        owners += renderer
                    }
                }
                val unmapped = mappedTrackInfo.unmappedTrackGroups
                for (index in 0 until unmapped.length) if (unmapped[index].type == C.TRACK_TYPE_AUDIO) {
                    groups += unmapped[index] to emptyList<Int>(); owners += -1
                }
                val catalog = YlAudioSelectionPolicy.candidates(groups, audio.dash)
                val chosen = YlAudioSelectionPolicy.resolve(catalog, audio.id)
                for (renderer in definitions.indices) {
                    if (mappedTrackInfo.getRendererType(renderer) == C.TRACK_TYPE_AUDIO) definitions[renderer] = null
                }
                definitions[owners[catalog.indexOf(chosen)]] = ExoTrackSelection.Definition(chosen.group, chosen.selectedIndex())
            } catch (error: YlBoundaryException) {
                throw ExoPlaybackException.createForUnexpected(error, PlaybackException.ERROR_CODE_FAILED_RUNTIME_CHECK)
            }
        }
        var fixedRenderer: Int? = null
        val intent = fixedIntent
        if (intent != null) {
            try {
                val catalog = mutableListOf<Pair<Int, YlVideoCandidate>>()
                for (renderer in 0 until mappedTrackInfo.rendererCount) {
                    if (mappedTrackInfo.getRendererType(renderer) != C.TRACK_TYPE_VIDEO) continue
                    val groups = mappedTrackInfo.getTrackGroups(renderer)
                    for (groupIndex in 0 until groups.length) {
                        val group = groups[groupIndex]
                        for (index in 0 until group.length) catalog += renderer to YlVideoCandidate(
                            group.getFormat(index).id ?: "video-$groupIndex-$index", group, index,
                            RendererCapabilities.getFormatSupport(rendererFormatSupports[renderer][groupIndex][index]) == C.FORMAT_HANDLED)
                    }
                }
                val unmapped = mappedTrackInfo.unmappedTrackGroups
                for (groupIndex in 0 until unmapped.length) {
                    val group = unmapped[groupIndex]
                    if (group.type == C.TRACK_TYPE_VIDEO) for (index in 0 until group.length)
                        catalog += -1 to YlVideoCandidate(group.getFormat(index).id ?: "unmapped-$index", group, index, false)
                }
                val chosen = YlVideoSelectionPolicy.resolve(intent.quality, catalog.map { it.second }, intent.constraints, intent.envelope)
                if (chosen != null) {
                    for (renderer in definitions.indices) {
                        if (mappedTrackInfo.getRendererType(renderer) == C.TRACK_TYPE_VIDEO) definitions[renderer] = null
                    }
                    val renderer = catalog.single { it.second === chosen }.first
                    definitions[renderer] = ExoTrackSelection.Definition(chosen.group, chosen.index)
                    fixedRenderer = renderer
                }
            } catch (error: YlBoundaryException) {
                throw ExoPlaybackException.createForUnexpected(error, PlaybackException.ERROR_CODE_FAILED_RUNTIME_CHECK)
            }
        }
        val eligible = hostLimits?.let { eligibleVideo(mappedTrackInfo, rendererFormatSupports, it) } ?: rendererFormatSupports
        super.selectAllTracks(definitions, mappedTrackInfo, eligible, rendererMixedMimeTypeAdaptationSupports, params)
        dashVideoFamily?.let { family ->
            try {
                val videoRenderers = definitions.indices.filter { mappedTrackInfo.getRendererType(it) == C.TRACK_TYPE_VIDEO }
                if (family.accepted == null) videoRenderers.firstNotNullOfOrNull { definitions[it] }?.let {
                    family.accept(it.group.getFormat(it.tracks[0]))
                }
                val filtered = Array(mappedTrackInfo.rendererCount) { renderer ->
                    Array(mappedTrackInfo.getTrackGroups(renderer).length) { group -> eligible[renderer][group].clone() }
                }
                var hasVideo = false
                for (renderer in videoRenderers) {
                    val available = mappedTrackInfo.getTrackGroups(renderer)
                    for (group in 0 until available.length) for (track in 0 until available[group].length) {
                        hasVideo = true
                        if (!family.compatible(available[group].getFormat(track))) {
                            filtered[renderer][group][track] = RendererCapabilities.create(C.FORMAT_UNSUPPORTED_SUBTYPE)
                        }
                    }
                    // Keep a resolved fixed choice; automatic fallback uses the same selector
                    // and ABR policy, with only incompatible formats marked unsupported.
                    if (renderer == fixedRenderer) definitions[renderer]?.let { def ->
                        def.tracks.forEach { family.accept(def.group.getFormat(it)) }
                    } else definitions[renderer] = null
                }
                super.selectAllTracks(definitions, mappedTrackInfo, filtered, rendererMixedMimeTypeAdaptationSupports,
                    params.buildUpon().setExceedRendererCapabilitiesIfNecessary(false).build())
                if (hasVideo && videoRenderers.none { definitions[it] != null }) throw YlBoundaryException(YlFailureKind.POLICY_UNSUPPORTED)
                videoRenderers.forEach { renderer -> definitions[renderer]?.let { def ->
                    def.tracks.forEach { family.accept(def.group.getFormat(it)) }
                } }
            } catch (error: YlBoundaryException) {
                throw ExoPlaybackException.createForUnexpected(error, PlaybackException.ERROR_CODE_FAILED_RUNTIME_CHECK)
            }
        }
    }
}
