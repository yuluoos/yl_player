package dev.ylplayer.yl_player_android

import android.content.Context
import android.net.Uri
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.util.Util
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.TransferListener
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.dash.DashMediaSource
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.hls.playlist.*
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.extractor.ExtractorsFactory
import androidx.media3.extractor.flv.FlvExtractor
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy
import androidx.media3.exoplayer.upstream.ParsingLoadable
import dev.ylplayer.yl_player_android.pigeon.*
import okhttp3.HttpUrl.Companion.toHttpUrl

internal fun requiresHlsCredentialAncestry(
    headers: Map<String, String>,
    credentials: Map<String, String>,
): Boolean = credentials.isNotEmpty() || headers.keys.any { name ->
    name.equals("Authorization", ignoreCase = true) ||
        name.equals("Cookie", ignoreCase = true) ||
        name.equals("Proxy-Authorization", ignoreCase = true)
}

/** One factory and provenance graph per source, retained through stop/restore/recovery. */
@OptIn(UnstableApi::class)
internal class YlMediaSourceFactory(source: AndroidSourceMessage, network: NetworkConfiguration, private val drmManager: androidx.media3.exoplayer.drm.DrmSessionManager? = null, private val networkBytes: YlNetworkByteCounter? = null, private val dashDecoderSizing: YlDashDecoderSizing? = null, onRetry: (YlHttpRetry) -> Unit) {
    private val routeFlvForSeek = requiresOwnedFlvSeek(source.kind, source.intent)
    private val allowMatroskaPreroll = drmManager == null && source.intent != AndroidStreamIntent.LIVE &&
        (source.kind == AndroidSourceKind.FILE ||
            source.kind == AndroidSourceKind.NETWORK && source.intent == AndroidStreamIntent.ON_DEMAND)
    private val rtmp = if (YlRtmpSourcePolicy.isRtmp(source)) YlRtmpDataSources(source.locator, networkBytes) else null
    private val managed = source.networkPolicy?.kind == AndroidNetworkPolicyKind.MANAGED
    private val requestHeaders = source.request?.headers.orEmpty()
    private val requestCredentials = source.request?.credentials.orEmpty()
    private val credentials = if (source.kind == AndroidSourceKind.NETWORK && rtmp == null) YlOriginCredentialPolicy(
        source.locator.toHttpUrl(), requestHeaders, requestCredentials,
        requireKnownAncestry = source.format in listOf(AndroidMediaFormat.HLS, AndroidMediaFormat.DASH) || source.locator.toHttpUrl().encodedPath.lowercase().let { it.endsWith(".m3u8") || it.endsWith(".mpd") }) else null
    private val protectHlsCredentialAncestry =
        credentials != null && requiresHlsCredentialAncestry(requestHeaders, requestCredentials)
    private val dashCandidates = if (managed && drmManager == null && credentials != null &&
        (source.format == AndroidMediaFormat.DASH || source.locator.toHttpUrl().encodedPath.lowercase().endsWith(".mpd"))) YlDashCandidateRegistry() else null
    private val http = credentials?.let { YlManagedHttpClient(it, if (managed) network else null, onRetry = onRetry, networkBytes = networkBytes,
        dashCandidates = dashCandidates?.let { registry -> registry::candidatesFor }) }
    private val loaderPolicy = if (managed || rtmp != null) YlManagedLoadErrorPolicy() else YlDefaultLoadErrorPolicy()
    val mediaRetryCount get() = loaderPolicy.getMinimumLoadableRetryCount(C.DATA_TYPE_MEDIA)
    private val dashGapGroups = YlDashGapGroups()
    fun isDashGapGroup(group: androidx.media3.common.TrackGroup) = dashGapGroups.contains(group)
    fun create(
        context: Context,
        item: MediaItem,
        limitProgressiveReadAhead: Boolean = false,
        vodTransferListener: TransferListener? = null,
        pairedLoaders: YlPairedLoaderFactory? = null,
    ): MediaSource {
        rtmp?.let { return ProgressiveMediaSource.Factory(it.factory(), ExtractorsFactory { arrayOf(FlvExtractor()) })
            .setLoadErrorHandlingPolicy(loaderPolicy).createMediaSource(item) }
        val hls = item.localConfiguration?.mimeType == "application/x-mpegURL" ||
            item.localConfiguration?.mimeType == "application/vnd.apple.mpegurl" ||
            item.localConfiguration?.uri?.path?.lowercase()?.endsWith(".m3u8") == true
        val dash = item.localConfiguration?.mimeType == "application/dash+xml" ||
            item.localConfiguration?.uri?.path?.lowercase()?.endsWith(".mpd") == true
        val initCalls = if ((hls || dash && dashCandidates != null) && pairedLoaders != null && managed && drmManager == null &&
            requestHeaders.isEmpty() && requestCredentials.isEmpty() && http != null)
            YlInitCalls(http, YlHttpOrigin.from(checkNotNull(item.localConfiguration).uri.toString().toHttpUrl())) else null
        val dataSources = if (http == null) DefaultDataSource.Factory(context)
            else DefaultDataSource.Factory(context, OkHttpDataSource.Factory(initCalls ?: http))
        // Keep Media3's shared listener attached. The session-local estimator
        // observes the same transfers without issuing another request.
        if ((hls || dash) && vodTransferListener != null) dataSources.setTransferListener(vodTransferListener)
        // Preserve the established DRM route. The programme PCM/window adapters
        // are for clear sources and must not replace its supplied DRM manager.
        return if (dash && drmManager != null) DashMediaSource.Factory(dataSources)
            .setDrmSessionManagerProvider { drmManager }
            .setManifestParser(YlDashManifestParser(credentials, drmManager = drmManager))
            .setLoadErrorHandlingPolicy(loaderPolicy)
            .createMediaSource(item)
        else if (dash) YlDashProgramMediaSource(item, dataSources, YlDashManifestParser(credentials, dashCandidates), loaderPolicy, dashGapGroups, dashDecoderSizing, pairedLoaders, initCalls)
        else if (hls) HlsMediaSource.Factory(dataSources)
            .setLoadErrorHandlingPolicy(loaderPolicy)
            .apply {
                pairedLoaders?.let { loaders ->
                    setCompositeSequenceableLoaderFactory(loaders)
                    setPlaylistTrackerFactory { data, errors, parser, cmcd, executor ->
                        val tracker = DefaultHlsPlaylistTracker.FACTORY.createTracker(data, errors, parser, cmcd, executor)
                        YlHlsSwitchTracker(tracker).also { loaders.hlsSwitches = it }
                    }
                }
                val plan = initCalls?.let(::YlHlsInitPlan)
                pairedLoaders?.hlsInit = plan
                val ancestry = credentials.takeIf { protectHlsCredentialAncestry || plan != null }
                setPlaylistParserFactory(YlOriginPlaylistParserFactory(ancestry, plan))
            }
            .createMediaSource(item)
        else {
            val extractors = YlProgressiveExtractors(routeFlvForSeek, allowMatroskaPreroll)
            val local = item.localConfiguration
            if (limitProgressiveReadAhead && local != null &&
                Util.inferContentTypeForUriAndMimeType(local.uri, local.mimeType) == C.CONTENT_TYPE_OTHER) {
                // Give load control a chance to stop extraction between smaller
                // bursts after both renderers are reselected for a tunnel change.
                ProgressiveMediaSource.Factory(dataSources, extractors).setContinueLoadingCheckIntervalBytes(64 * 1024)
                    .setLoadErrorHandlingPolicy(loaderPolicy).createMediaSource(item)
            } else DefaultMediaSourceFactory(dataSources, extractors).setLoadErrorHandlingPolicy(loaderPolicy).createMediaSource(item)
        }
    }
    fun setPlaybackPaused(paused: Boolean) { rtmp?.setPlaybackPaused(paused) }
    fun cancelAll() { rtmp?.cancelAll(); http?.cancelAll() }
    fun close() { rtmp?.cancelAll(); http?.close() }
}

/** Keep platform-default recovery for transient failures, but do not replay a known HTTP denial. */
@OptIn(UnstableApi::class)
internal class YlDefaultLoadErrorPolicy : DefaultLoadErrorHandlingPolicy() {
    override fun getRetryDelayMsFor(loadErrorInfo: LoadErrorHandlingPolicy.LoadErrorInfo): Long =
        if (YlFailureDescriptions.describe(loadErrorInfo.exception).kind == YlFailureKind.NETWORK_HTTP_FORBIDDEN) C.TIME_UNSET
        else super.getRetryDelayMsFor(loadErrorInfo)
}

/** Media3 must surface terminal managed errors, never replay them via loader or HLS fallback. */
@OptIn(UnstableApi::class)
internal class YlManagedLoadErrorPolicy : DefaultLoadErrorHandlingPolicy(0) {
    override fun getRetryDelayMsFor(loadErrorInfo: LoadErrorHandlingPolicy.LoadErrorInfo) = C.TIME_UNSET
    override fun getFallbackSelectionFor(fallbackOptions: LoadErrorHandlingPolicy.FallbackOptions, loadErrorInfo: LoadErrorHandlingPolicy.LoadErrorInfo): LoadErrorHandlingPolicy.FallbackSelection? = null
}

/** Register the parser's fully resolved graph before any consumer can issue child requests.
 * The delegate retains Media3 variable substitution, key inheritance and LL-HLS semantics. */
@OptIn(UnstableApi::class)
internal class YlOriginPlaylistParserFactory(
    private val credentials: YlOriginCredentialPolicy?, private val initPlan: YlHlsInitPlan? = null,
) : HlsPlaylistParserFactory {
    private val delegate = DefaultHlsPlaylistParserFactory()
    override fun createPlaylistParser() = protect(delegate.createPlaylistParser())
    override fun createPlaylistParser(multivariantPlaylist: HlsMultivariantPlaylist, previousMediaPlaylist: HlsMediaPlaylist?) =
        protect(delegate.createPlaylistParser(multivariantPlaylist, previousMediaPlaylist))
    private fun protect(parser: ParsingLoadable.Parser<HlsPlaylist>) = ParsingLoadable.Parser<HlsPlaylist> { uri, input ->
        val parsed = parser.parse(uri, input)
        val playlist = if (parsed is HlsMultivariantPlaylist) parsed.compatibleVideoRanges() else parsed
        if (credentials != null) {
            val parent = uri.toString().toHttpUrl()
            fun child(value: String?) { value?.let { parent.resolve(it) }?.let { credentials.inherit(parent, it) } }
            fun segment(value: HlsMediaPlaylist.SegmentBase) {
                child(value.url); child(value.fullSegmentEncryptionKeyUri)
                value.initializationSegment?.let { child(it.url); child(it.fullSegmentEncryptionKeyUri) }
            }
            when (playlist) {
                is HlsMultivariantPlaylist -> {
                    playlist.mediaPlaylistUrls.forEach { child(it.toString()) }
                    child(playlist.contentSteeringInfo?.serverUri?.toString())
                }
                is HlsMediaPlaylist -> {
                    playlist.segments.forEach { segment(it); it.parts.forEach(::segment) }
                    playlist.trailingParts.forEach(::segment)
                    playlist.lastSeenInitSegment?.let(::segment)
                    playlist.renditionReports.keys.forEach { child(it.toString()) }
                    playlist.interstitials.forEach { child(it.assetUri?.toString()); child(it.assetListUri?.toString()) }
                }
            }
            initPlan?.observe(parent, playlist)
        }
        playlist
    }
}
