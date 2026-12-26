package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.Timeline
import androidx.media3.common.TrackGroup
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.TransferListener
import androidx.media3.exoplayer.dash.DashMediaSource
import androidx.media3.exoplayer.dash.manifest.DashManifest
import androidx.media3.exoplayer.dash.manifest.Period
import androidx.media3.exoplayer.source.*
import androidx.media3.exoplayer.upstream.Allocator
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy
import androidx.media3.exoplayer.upstream.Loader
import androidx.media3.exoplayer.upstream.ParsingLoadable
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import java.io.IOException
import java.util.IdentityHashMap

/** One managed root load, then immutable sideloaded Periods. Each real Period is
 * clipped at the exact programme boundary; declared gaps consume real bounded
 * PCM silence. Media3 still owns decoding, selection, buffering and media I/O. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class YlDashProgramMediaSource(
    private val item: MediaItem,
    private val dataSources: DataSource.Factory,
    private val parser: YlDashManifestParser,
    private val policy: LoadErrorHandlingPolicy,
    private val gapGroups: YlDashGapGroups,
    private val decoderSizing: YlDashDecoderSizing? = null,
    private val pairedLoaders: YlPairedLoaderFactory? = null,
    private val initCalls: YlInitCalls? = null,
) : CompositeMediaSource<Unit>(), Loader.Callback<ParsingLoadable<DashManifest>> {
    private var loader: Loader? = null
    private var child: MediaSource? = null
    private var failure: IOException? = null
    private var released = false
    override fun getMediaItem() = item
    override fun prepareSourceInternal(mediaTransferListener: TransferListener?) {
        super.prepareSourceInternal(mediaTransferListener)
        released = false; failure = null
        val source = dataSources.createDataSource()
        mediaTransferListener?.let(source::addTransferListener)
        val loadable = ParsingLoadable(source, requireNotNull(item.localConfiguration).uri, C.DATA_TYPE_MANIFEST, parser)
        loader = Loader("YlDashProgram").also { it.startLoading(loadable, this, policy.getMinimumLoadableRetryCount(C.DATA_TYPE_MANIFEST)) }
    }
    private fun loadInfo(loadable: ParsingLoadable<DashManifest>, elapsed: Long, duration: Long) =
        LoadEventInfo.Builder(loadable.loadTaskId, loadable.dataSpec, elapsed)
            .setUri(loadable.uri).setResponseHeaders(loadable.responseHeaders)
            .setLoadDurationMs(duration).setBytesLoaded(loadable.bytesLoaded()).build()
    override fun onLoadStarted(loadable: ParsingLoadable<DashManifest>, elapsedRealtimeMs: Long, loadDurationMs: Long, retryCount: Int) {
        createEventDispatcher(null).loadStarted(loadInfo(loadable, elapsedRealtimeMs, loadDurationMs), C.DATA_TYPE_MANIFEST)
    }
    override fun onLoadCompleted(loadable: ParsingLoadable<DashManifest>, elapsedRealtimeMs: Long, loadDurationMs: Long) {
        if (released) return
        policy.onLoadTaskConcluded(loadable.loadTaskId)
        createEventDispatcher(null).loadCompleted(loadInfo(loadable, elapsedRealtimeMs, loadDurationMs), C.DATA_TYPE_MANIFEST)
        try {
            val manifest = loadable.result as YlDashProgramManifest
            decoderSizing?.update(manifest)
            val builder = ConcatenatingMediaSource2.Builder().setMediaItem(item)
            var cursor = YlDashTime.ZERO
            for ((index, window) in manifest.program.windows.withIndex()) {
                if (window.start > cursor) {
                    builder.add(YlDashGapSource(SilenceMediaSource.Factory()
                        .setDurationUs(window.start.units(1_000_000, true) - cursor.units(1_000_000, true)).createMediaSource(), gapGroups))
                }
                val original = manifest.getPeriod(index)
                val duration = window.end - window.start
                // Source time is relative to this Period. Resource URLs and PTO
                // remain the original graph; no child manifest or media rewrite.
                val single = DashManifest(manifest.availabilityStartTimeMs, duration.units(1000, true), manifest.minBufferTimeMs,
                    false, manifest.minUpdatePeriodMs, manifest.timeShiftBufferDepthMs,
                    manifest.suggestedPresentationDelayMs, manifest.publishTimeMs, manifest.programInformation,
                    manifest.utcTiming, manifest.serviceDescription,
                    listOf(Period(original.id, 0, original.adaptationSets, original.eventStreams, original.assetIdentifier)), manifest.locations)
                // Project absolute endpoints once, so fractional Periods do not
                // accumulate one rounding error per transition.
                val durationUs = window.end.units(1_000_000, true) - window.start.units(1_000_000, true)
                val next = manifest.program.windows.getOrNull(index + 1)
                val prepare = if (initCalls != null && next != null && window.end == next.start)
                    nextInit(original, manifest.getPeriod(index + 1), initCalls) else null
                val pair = initCalls?.let { YlDashPairPlan.create(original, durationUs, it) }
                val dash = DashMediaSource.Factory(dataSources).setLoadErrorHandlingPolicy(policy)
                    .apply { pairedLoaders?.forPeriod(durationUs, pair, prepare)?.let { setCompositeSequenceableLoaderFactory(it) } }
                    .createMediaSource(single, item)
                builder.add(ClippingMediaSource.Builder(YlDashDeclaredWindowSource(dash, durationUs, audioPrerollUs(original))).setEndPositionUs(durationUs).build())
                cursor = window.end
            }
            child = builder.build().also { prepareChildSource(Unit, it) }
        } catch (error: RuntimeException) {
            failure = IOException("Unsupported DASH programme.", YlBoundaryException(YlFailureKind.CONTAINER_UNSUPPORTED))
        }
    }
    // Restrict early opens to an unchanged two-tier ladder with one
    // independent audio representation. Leave ranges and mirrors to Media3.
    private fun nextInit(current: Period, next: Period, calls: YlInitCalls): (() -> Unit)? {
        fun tracks(period: Period, type: Int) =
            period.adaptationSets.singleOrNull { it.type == type }?.representations.orEmpty()
                .sortedBy { it.format.bitrate }
        val urls = listOf(C.TRACK_TYPE_AUDIO, C.TRACK_TYPE_VIDEO).map { type ->
            val before = tracks(current, type)
            val after = tracks(next, type)
            if (after.size != (if (type == C.TRACK_TYPE_AUDIO) 1 else 2) || after.size != before.size) return null
            for (i in after.indices) {
                val a = before[i].format
                val b = after[i].format
                if (a.sampleMimeType != b.sampleMimeType || a.bitrate != b.bitrate ||
                    a.width != b.width || a.height != b.height || b.drmInitData != null) return null
            }
            val low = after.first()
            if (type == C.TRACK_TYPE_VIDEO && (low.format.bitrate <= 0 ||
                low.format.bitrate >= after.last().format.bitrate)) return null
            val base = low.baseUrls.singleOrNull()?.url ?: return null
            val init = low.initializationUri ?: return null
            if (low.index == null || low.indexUri != null || init.start != 0L ||
                init.length != C.LENGTH_UNSET.toLong()) return null
            init.resolveUriString(base).toHttpUrlOrNull() ?: return null
        }
        return { calls.prepare(urls) }
    }

    /** Bounded audio decoder preroll. AAC includes its largest supported frame;
     * FLAC can contain 65,535 samples. The sample sink still starts at the exact seek. */
    private fun audioPrerollUs(period: Period): Long = period.adaptationSets.filter { it.type == C.TRACK_TYPE_AUDIO }
        .flatMap { it.representations }.maxOfOrNull { dashAudioPrerollUs(it.format) } ?: 0

    override fun onLoadCanceled(loadable: ParsingLoadable<DashManifest>, elapsedRealtimeMs: Long, loadDurationMs: Long, released: Boolean) {
        policy.onLoadTaskConcluded(loadable.loadTaskId)
        createEventDispatcher(null).loadCanceled(loadInfo(loadable, elapsedRealtimeMs, loadDurationMs), C.DATA_TYPE_MANIFEST)
    }
    override fun onLoadError(loadable: ParsingLoadable<DashManifest>, elapsedRealtimeMs: Long, loadDurationMs: Long, error: IOException, errorCount: Int): Loader.LoadErrorAction {
        val info = loadInfo(loadable, elapsedRealtimeMs, loadDurationMs)
        val delay = policy.getRetryDelayMsFor(LoadErrorHandlingPolicy.LoadErrorInfo(info, MediaLoadData(C.DATA_TYPE_MANIFEST), error, errorCount))
        val action = if (delay == C.TIME_UNSET) Loader.DONT_RETRY_FATAL else Loader.createRetryAction(false, delay)
        createEventDispatcher(null).loadError(info, C.DATA_TYPE_MANIFEST, error, !action.isRetry)
        if (!action.isRetry) policy.onLoadTaskConcluded(loadable.loadTaskId)
        return action
    }
    override fun maybeThrowSourceInfoRefreshError() {
        failure?.let { throw it }; loader?.maybeThrowError(); super.maybeThrowSourceInfoRefreshError()
    }
    override fun onChildSourceInfoRefreshed(childSourceId: Unit, mediaSource: MediaSource, newTimeline: Timeline) = refreshSourceInfo(newTimeline)
    override fun createPeriod(id: MediaSource.MediaPeriodId, allocator: Allocator, startPositionUs: Long): MediaPeriod = requireNotNull(child).createPeriod(id, allocator, startPositionUs)
    override fun releasePeriod(mediaPeriod: MediaPeriod) = requireNotNull(child).releasePeriod(mediaPeriod)
    override fun releaseSourceInternal() {
        initCalls?.discard()
        decoderSizing?.clear()
        released = true; loader?.release(); loader = null
        super.releaseSourceInternal(); child = null; failure = null
    }
}

/** Identity-only registry: an untrusted manifest cannot imitate a programme gap
 * by declaring a magic ID, MIME type or label. Entries live only with their Period. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class YlDashGapGroups {
    private val groups = IdentityHashMap<TrackGroup, Int>()
    @Synchronized fun add(group: TrackGroup) { groups[group] = (groups[group] ?: 0) + 1 }
    @Synchronized fun remove(group: TrackGroup) { val count = groups[group] ?: return; if (count == 1) groups.remove(group) else groups[group] = count - 1 }
    @Synchronized fun contains(group: TrackGroup) = groups.containsKey(group)
}

/** Wrap the platform's bounded SilenceMediaSource without replacing its PCM
 * generator. Mark its track identity before selectors or callbacks can see it. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
private class YlDashGapSource(source: MediaSource, private val groups: YlDashGapGroups) : WrappingMediaSource(source) {
    private class GapPeriod(val delegate: MediaPeriod, val groups: YlDashGapGroups) : MediaPeriod by delegate {
        var registered = emptyList<TrackGroup>()
        override fun prepare(callback: MediaPeriod.Callback, positionUs: Long) {
            delegate.prepare(object : MediaPeriod.Callback {
                override fun onPrepared(mediaPeriod: MediaPeriod) {
                    registered = (0 until delegate.trackGroups.length).map { delegate.trackGroups[it] }
                    registered.forEach(groups::add)
                    callback.onPrepared(this@GapPeriod)
                }
                override fun onContinueLoadingRequested(source: MediaPeriod) = callback.onContinueLoadingRequested(this@GapPeriod)
            }, positionUs)
        }
    }
    override fun createPeriod(id: MediaSource.MediaPeriodId, allocator: Allocator, startPositionUs: Long): MediaPeriod = GapPeriod(super.createPeriod(id, allocator, startPositionUs), groups)
    override fun releasePeriod(mediaPeriod: MediaPeriod) {
        val period = mediaPeriod as GapPeriod
        period.registered.forEach(groups::remove)
        super.releasePeriod(period.delegate)
    }
}

/** Static programme bounds are authoritative even if one track's first/last sample
 * is inside them. Media3's intersection of segment availability must not shorten
 * the window or turn a leading gap into an implicit seek. Sample timestamps stay intact. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
private class YlDashDeclaredWindowSource(source: MediaSource, private val durationUs: Long, private val prerollUs: Long) : WrappingMediaSource(source) {
    private class PrerollPeriod(val delegate: MediaPeriod, val prerollUs: Long) : MediaPeriod by delegate {
        private fun start(positionUs: Long) = (positionUs - prerollUs).coerceAtLeast(0)
        override fun prepare(callback: MediaPeriod.Callback, positionUs: Long) {
            delegate.prepare(object : MediaPeriod.Callback {
                override fun onPrepared(mediaPeriod: MediaPeriod) = callback.onPrepared(this@PrerollPeriod)
                override fun onContinueLoadingRequested(source: MediaPeriod) = callback.onContinueLoadingRequested(this@PrerollPeriod)
            }, start(positionUs))
        }
        override fun selectTracks(selections: Array<out androidx.media3.exoplayer.trackselection.ExoTrackSelection?>,
            mayRetainStreamFlags: BooleanArray, streams: Array<SampleStream?>, streamResetFlags: BooleanArray, positionUs: Long): Long {
            delegate.selectTracks(selections, mayRetainStreamFlags, streams, streamResetFlags, start(positionUs))
            return positionUs
        }
        override fun seekToUs(positionUs: Long): Long { delegate.seekToUs(start(positionUs)); return positionUs }
        override fun getAdjustedSeekPositionUs(positionUs: Long, seekParameters: androidx.media3.exoplayer.SeekParameters) = positionUs
        override fun readDiscontinuity(): Long { delegate.readDiscontinuity(); return C.TIME_UNSET }
    }
    override fun createPeriod(id: MediaSource.MediaPeriodId, allocator: Allocator, startPositionUs: Long): MediaPeriod =
        PrerollPeriod(super.createPeriod(id, allocator, (startPositionUs - prerollUs).coerceAtLeast(0)), prerollUs)
    override fun releasePeriod(mediaPeriod: MediaPeriod) = super.releasePeriod((mediaPeriod as PrerollPeriod).delegate)

    override fun onChildSourceInfoRefreshed(newTimeline: Timeline) {
        check(newTimeline.windowCount == 1 && newTimeline.periodCount == 1)
        refreshSourceInfo(object : ForwardingTimeline(newTimeline) {
            override fun getWindow(index: Int, window: Timeline.Window, projectionUs: Long): Timeline.Window =
                super.getWindow(index, window, projectionUs).also {
                    it.positionInFirstPeriodUs = 0
                    it.defaultPositionUs = 0
                    it.durationUs = this@YlDashDeclaredWindowSource.durationUs
                }
            override fun getPeriod(index: Int, period: Timeline.Period, setIds: Boolean): Timeline.Period =
                super.getPeriod(index, period, setIds).also {
                    it.positionInWindowUs = 0
                    it.durationUs = this@YlDashDeclaredWindowSource.durationUs
                }
        })
    }
}
