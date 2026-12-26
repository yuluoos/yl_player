package dev.ylplayer.yl_player_android

import android.os.SystemClock
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Timeline
import androidx.media3.common.TrackGroup
import androidx.media3.common.Tracks
import androidx.media3.exoplayer.DecoderCounters
import androidx.media3.exoplayer.ExoPlaybackException
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import androidx.media3.exoplayer.hls.HlsManifest
import androidx.media3.exoplayer.hls.playlist.HlsMediaPlaylist
import androidx.media3.exoplayer.source.BehindLiveWindowException
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import dev.ylplayer.yl_player_android.pigeon.AndroidLivePlaybackMode
import dev.ylplayer.yl_player_android.pigeon.AndroidMediaFormat
import dev.ylplayer.yl_player_android.pigeon.AndroidNetworkPolicyKind
import dev.ylplayer.yl_player_android.pigeon.AndroidNetworkPolicyMessage
import dev.ylplayer.yl_player_android.pigeon.AndroidPlaybackStatus
import dev.ylplayer.yl_player_android.pigeon.AndroidStreamIntent
import dev.ylplayer.yl_player_android.pigeon.AndroidVideoConstraintsMessage
import org.mockito.Mockito.*
import kotlin.test.*

class YlCoreFrameHealthTest {
    private fun managedLive(retries: Long = 1) = source().copy(
        format = AndroidMediaFormat.HLS, intent = AndroidStreamIntent.LIVE,
        networkPolicy = AndroidNetworkPolicyMessage(AndroidNetworkPolicyKind.MANAGED, 1000, 15000, retries, 500, 8000, 5),
    )

    private fun expiredWindow() = ExoPlaybackException.createForSource(
        BehindLiveWindowException(), PlaybackException.ERROR_CODE_BEHIND_LIVE_WINDOW,
    )

    @Test fun `managed HLS bounds expired window recovery independently of past HTTP retries`() =
        withCore(coreSource = managedLive()) { core, player, events ->
            val event = ready(core, player)
            core.play()
            core.field("reconnectCount", 3)
            core.onPlayerError(event, expiredWindow())
            verify(player).seekToDefaultPosition()
            verify(player).prepare()
            assertEquals(4, core.value("reconnectCount"))
            assertEquals(listOf(1L), events.filterIsInstance<YlEngineEvent.Retry>().map { it.index })
            assertTrue(events.none { it is YlEngineEvent.Failed })
            core.onPlayerError(event, expiredWindow())
            verify(player, times(1)).prepare()
            assertEquals(1, events.filterIsInstance<YlEngineEvent.Failed>().size)
        }

    @Test fun `managed HLS never replays terminal HTTP errors or overrides user intent`() {
        for (guard in listOf("http", "disabled", "paused", "rewind", "speed", "focus", "loading")) {
            withCore(coreSource = managedLive(if (guard == "disabled") 0 else 1)) { core, player, events ->
                val event = ready(core, player)
                core.play()
                when (guard) {
                    "paused" -> core.pause()
                    "rewind" -> core.seekTo(500)
                    "speed" -> core.setPlaybackSpeed(1.5)
                    "focus" -> core.pauseForAudioFocus()
                    "loading" -> core.field("hasBeenReady", false)
                }
                val error = if (guard == "http") ExoPlaybackException.createForSource(
                    java.io.IOException(), PlaybackException.ERROR_CODE_IO_BAD_HTTP_STATUS,
                ) else expiredWindow()
                core.onPlayerError(event, error)
                verify(player, never()).seekToDefaultPosition()
                verify(player, never()).prepare()
                assertTrue(events.none { it is YlEngineEvent.Retry }, guard)
                assertTrue(events.any { it is YlEngineEvent.Failed }, guard)
            }
        }
    }

    private fun slidingWindow(player: Player): Timeline.Window {
        val timeline = mock(Timeline::class.java)
        val window = Timeline.Window().apply {
            liveConfiguration = MediaItem.LiveConfiguration.Builder().build()
            isDynamic = true
            isSeekable = true
            durationUs = 6_078_000L
            defaultPositionUs = 3_026_000L
            positionInFirstPeriodUs = 30_390_000L
        }
        `when`(timeline.windowCount).thenReturn(1)
        `when`(timeline.getPeriod(eq(0), any(Timeline.Period::class.java))).thenReturn(Timeline.Period())
        `when`(timeline.getWindow(eq(0), any(Timeline.Window::class.java), eq(0L))).thenReturn(window)
        `when`(player.currentTimeline).thenReturn(timeline)
        `when`(player.isCurrentMediaItemLive).thenReturn(true)
        `when`(player.isCurrentMediaItemDynamic).thenReturn(true)
        `when`(player.playbackState).thenReturn(Player.STATE_READY)
        `when`(player.currentPosition).thenReturn(-8_394L)
        return window
    }

    private fun preparedVod(core: YlMedia3Core, player: androidx.media3.exoplayer.ExoPlayer): Timeline.Window {
        ready(core, player)
        val window = slidingWindow(player).apply {
            liveConfiguration = null
            isDynamic = false
        }
        `when`(player.isCurrentMediaItemLive).thenReturn(false)
        `when`(player.isCurrentMediaItemDynamic).thenReturn(false)
        `when`(player.currentPosition).thenReturn(0L)
        `when`(player.totalBufferedDuration).thenReturn(2_000L)
        core.field("legacyMiTv", true)
        core.field("decoderName", "OMX.MS.AVC.Decoder")
        core.field("availableVideoBitrates", listOf(764_000))
        return window
    }

    @Test fun `Mi TV RTMPS handoff preserves only a ready buffered MStar AVC renderer`() {
        val live = managedLive().copy(locator = "rtmps://stream.example.org/live/bars",
            format = AndroidMediaFormat.FLV, networkPolicy = null)
        for (guard in listOf("ready", "device", "decoder", "empty", "loading", "ad", "http")) {
            val input = if (guard == "http") live.copy(locator = "https://stream.example.org/live.flv") else live
            withCore(coreSource = input) { core, player, _ ->
                core.field("legacyMiTv", guard != "device")
                core.field("decoderName", if (guard == "decoder") "OMX.other.avc" else "OMX.MS.AVC.Decoder")
                `when`(player.playbackState).thenReturn(if (guard == "loading") Player.STATE_BUFFERING else Player.STATE_READY)
                `when`(player.totalBufferedDuration).thenReturn(if (guard == "empty") 0L else 1077L)
                `when`(player.isPlayingAd).thenReturn(guard == "ad")
                val surface = mock(android.view.Surface::class.java)
                core.switchNativeOutput(surface, YlOutputIdentity(1, true))
                verify(player).setVideoSurface(surface)
                assertEquals(guard != "ready", core.value("tunnelingEnabled"), guard)
                verify(player, never()).stop()
                verify(player, never()).prepare()
            }
        }
    }

    @Test fun `Mi TV keeps prepared single rendition AVC HLS on the public VOD surface`() {
        val vod = managedLive().copy(intent = AndroidStreamIntent.AUTOMATIC)
        for (source in listOf(vod, vod.copy(intent = AndroidStreamIntent.ON_DEMAND, networkPolicy = null))) {
            withCore(coreSource = source) { core, player, _ ->
                preparedVod(core, player)
                val surface = mock(android.view.Surface::class.java)
                core.switchNativeOutput(surface, YlOutputIdentity(1, true))
                verify(player).setVideoSurface(surface)
                assertEquals(false, core.value("tunnelingEnabled"))
                verify(player, never()).stop()
                verify(player, never()).prepare()
            }
        }
    }

    @Test fun `prepared AVC VOD requires a finite seekable window and supported buffer mode`() {
        for (guard in listOf("liveIntent", "unseekable", "unknown", "zero", "bounded", "placeholder")) {
            val intent = if (guard == "liveIntent") AndroidStreamIntent.LIVE else AndroidStreamIntent.ON_DEMAND
            withCore(coreSource = managedLive().copy(intent = intent)) { core, player, _ ->
                val window = preparedVod(core, player)
                val config = core.value("configuration") as PlayerConfiguration
                when (guard) {
                    "unseekable" -> window.isSeekable = false
                    "unknown" -> window.durationUs = C.TIME_UNSET
                    "zero" -> window.durationUs = 0L
                    "bounded" -> core.field("configuration", config.copy(maxBufferMs = 8_000))
                    "placeholder" -> window.isPlaceholder = true
                }
                core.switchNativeOutput(mock(android.view.Surface::class.java), YlOutputIdentity(1, true))
                assertEquals(true, core.value("tunnelingEnabled"), guard)
            }
        }
    }

    @Test fun `Mi TV smooth HLS VOD keeps the prepared AVC decoder with either HTTP policy`() {
        val vod = managedLive().copy(intent = AndroidStreamIntent.AUTOMATIC)
        for (source in listOf(vod, vod.copy(networkPolicy = null))) {
            withCore(coreSource = source) { core, player, _ ->
                preparedVod(core, player)
                val config = core.value("configuration") as PlayerConfiguration
                core.field("configuration", config.copy(bufferMode = "stable"))
                core.switchNativeOutput(mock(android.view.Surface::class.java), YlOutputIdentity(1, true))
                assertEquals(false, core.value("tunnelingEnabled"))
                verify(player, never()).prepare()
            }
        }
    }

    @Test fun `Mi TV keeps prepared live AVC queues when attaching the public HLS surface`() {
        val live = managedLive()
        val automatic = live.copy(intent = AndroidStreamIntent.AUTOMATIC)
        for (source in listOf(live, automatic, live.copy(networkPolicy = null), automatic.copy(networkPolicy = null))) {
            withCore(coreSource = source) { core, player, _ ->
                ready(core, player)
                slidingWindow(player)
                core.field("legacyMiTv", true)
                core.field("decoderName", "OMX.MS.AVC.Decoder")
                `when`(player.totalBufferedDuration).thenReturn(2_041L)
                val surface = mock(android.view.Surface::class.java)
                core.switchNativeOutput(surface, YlOutputIdentity(1, true))
                verify(player).setVideoSurface(surface)
                assertEquals(false, core.value("tunnelingEnabled"))
                verify(player, never()).stop()
                verify(player, never()).prepare()
            }
        }
    }

    @Test fun `Mi TV keeps the live HEVC renderer mode when the public HLS surface arrives`() {
        val live = managedLive()
        for (source in listOf(live.copy(intent = AndroidStreamIntent.AUTOMATIC), live.copy(networkPolicy = null))) {
            withCore(coreSource = source) { core, player, _ ->
                ready(core, player)
                slidingWindow(player)
                core.field("legacyMiTv", true)
                core.field("decoderName", "OMX.MS.HEVC.Decoder")
                `when`(player.totalBufferedDuration).thenReturn(2_041L)
                val surface = mock(android.view.Surface::class.java)
                core.switchNativeOutput(surface, YlOutputIdentity(1, true))
                verify(player).setVideoSurface(surface)
                assertEquals(false, core.value("tunnelingEnabled"))
                verify(player, never()).stop()
                verify(player, never()).prepare()
            }
        }
    }

    @Test fun `HEVC first holder warmup is separate from empty buffers and stalls after presentation`() {
        for (cause in listOf("warmup", "empty", "presented", "playing")) {
            withCore(coreSource = managedLive()) { core, player, _ ->
                val time = ready(core, player)
                slidingWindow(player)
                core.field("legacyMiTv", true)
                core.field("decoderName", "OMX.MS.HEVC.Decoder")
                `when`(player.playWhenReady).thenReturn(false)
                `when`(player.totalBufferedDuration).thenReturn(2_041L)
                val metrics = YlMetricsCollector().apply { start(0, true); ready(50) }
                core.field("metricsCollector", metrics)
                val surface = mock(android.view.Surface::class.java)
                assertTrue(core.preferDirectHlsOutput())
                core.switchNativeOutput(surface, YlOutputIdentity(1, true))
                `when`(player.playWhenReady).thenReturn(true)
                when (cause) {
                    "empty" -> `when`(player.totalBufferedDuration).thenReturn(0L)
                    "presented" -> core.onRenderedFirstFrame(time, surface, 100)
                    "playing" -> core.onIsPlayingChanged(time, true)
                }
                fun state(value: Int, at: Long) {
                    `when`(player.playbackState).thenReturn(value)
                    core.onPlaybackStateChanged(AnalyticsListener.EventTime(
                        at, Timeline.EMPTY, 0, null, 0, Timeline.EMPTY, 0, null, 0, 0), value)
                }
                state(Player.STATE_BUFFERING, 150)
                if (cause == "warmup") core.onRenderedFirstFrame(time, surface, 180)
                state(Player.STATE_READY, 200)
                val expected = if (cause == "warmup") 0L else 1L
                assertEquals(expected, metrics.snapshot(200).rebufferCount, cause)
                if (cause == "warmup") assertEquals(180L, metrics.snapshot(200).loadToFirstFrameMs)
                state(Player.STATE_BUFFERING, 300)
                state(Player.STATE_READY, 420)
                assertEquals(expected + 1, metrics.snapshot(420).rebufferCount)
                assertEquals(expected * 50 + 120, metrics.snapshot(420).rebufferDurationMs)
            }
        }
    }

    @Test fun `Mi TV holds input only for the first private HEVC codec on confirmed VOD`() {
        val hevc = "OMX.MS.HEVC.Decoder"
        val surface = mock(android.view.Surface::class.java)
        val adapter = mock(MediaCodecAdapter::class.java)
        val opening = YlMiTvHlsOpening()
        opening.arm(surface)
        opening.staticVod = true
        val held = opening.wrap(adapter, hevc, surface)
        assertTrue(opening.held)
        assertEquals(-1, held.dequeueInputBufferIndex())
        verify(adapter, never()).dequeueInputBufferIndex()
        held.release()
        verify(adapter).release()
        assertFalse(opening.held)
        assertSame(adapter, opening.wrap(adapter, hevc, surface))

        for (guard in listOf("other", "public", "live", "unarmed")) {
            val gate = YlMiTvHlsOpening()
            if (guard != "unarmed") gate.arm(surface)
            gate.staticVod = guard != "live"
            val name = if (guard == "other") "OMX.MS.AVC.Decoder" else hevc
            val target = if (guard == "public") mock(android.view.Surface::class.java) else surface
            assertSame(adapter, gate.wrap(adapter, name, target))
            assertFalse(gate.held)
            assertSame(adapter, gate.wrap(adapter, hevc, surface))
        }
    }

    @Test fun `Mi TV HEVC HLS skips replay only at the retained initial position`() {
        for (guard in listOf("opening", "private", "moved", "started", "empty", "tunneled", "released", "resumeMoved", "resume")) {
            withCore(coreSource = managedLive().copy(intent = AndroidStreamIntent.ON_DEMAND)) { core, player, _ ->
                preparedVod(core, player)
                val hevc = "OMX.MS.HEVC.Decoder"
                core.field("decoderName", hevc)
                `when`(player.isCurrentMediaItemSeekable).thenReturn(true)
                `when`(player.playWhenReady).thenReturn(false)
                val opening = YlMiTvHlsOpening()
                val candidate = mock(android.view.Surface::class.java)
                opening.arm(candidate)
                opening.staticVod = true
                val adapter = opening.wrap(mock(MediaCodecAdapter::class.java), hevc, candidate)
                core.field("hlsOpening", opening)
                when (guard) {
                    "moved" -> `when`(player.currentPosition).thenReturn(100L)
                    "resume", "resumeMoved" -> {
                        core.field("loadOptions", request("load").options.copy(startPositionMs = 2_250L))
                        `when`(player.currentPosition).thenReturn(if (guard == "resume") 2_250L else 0L)
                    }
                    "started" -> core.field("hasPlayed", true)
                    "empty" -> `when`(player.totalBufferedDuration).thenReturn(0L)
                    "tunneled" -> core.field("tunnelingEnabled", true)
                    "released" -> adapter.release()
                }
                val surface = mock(android.view.Surface::class.java)
                core.switchOutput(surface, YlOutputIdentity(1, guard != "private"))
                if (guard == "opening" || guard == "resume") {
                    verify(player, never()).stop()
                    verify(player, never()).prepare()
                    verify(player).setVideoSurface(surface)
                } else {
                    val order = inOrder(player)
                    order.verify(player).stop()
                    order.verify(player).setVideoSurface(surface)
                    order.verify(player).prepare()
                }
                verify(player, never()).play()
                verify(player, never()).seekTo(anyLong())
            }
        }
    }

    @Test fun `Mi TV HEVC HLS replays the first GOP without enabling the tunnel on the new surface`() {
        withCore(coreSource = managedLive().copy(intent = AndroidStreamIntent.ON_DEMAND)) { core, player, _ ->
            preparedVod(core, player)
            core.field("decoderName", "OMX.MS.HEVC.Decoder")
            `when`(player.isCurrentMediaItemSeekable).thenReturn(true)
            `when`(player.playWhenReady).thenReturn(false)
            assertTrue(core.preferDirectHlsOutput())
            doAnswer {
                `when`(player.playbackState).thenReturn(Player.STATE_IDLE)
                `when`(player.totalBufferedDuration).thenReturn(0L)
                null
            }.`when`(player).stop()
            val surface = mock(android.view.Surface::class.java)
            core.switchNativeOutput(surface, YlOutputIdentity(1, true))
            val order = inOrder(player)
            order.verify(player).stop()
            order.verify(player).setVideoSurface(surface)
            order.verify(player).prepare()
            assertEquals(false, core.value("tunnelingEnabled"))
            assertEquals(false, core.value("preparingPublicDecoder"))
            assertFalse(core.preferDirectHlsOutput())
        }
    }

    @Test fun `direct HEVC HLS attachment is only for a prepared initial VOD picture`() {
        for (guard in listOf("presented", "started", "playing", "unseekable", "unknown", "other", "ad", "empty")) {
            withCore(coreSource = managedLive().copy(intent = AndroidStreamIntent.AUTOMATIC)) { core, player, _ ->
                val window = preparedVod(core, player)
                core.field("decoderName", "OMX.MS.HEVC.Decoder")
                `when`(player.playWhenReady).thenReturn(guard == "playing")
                when (guard) {
                    "presented" -> core.field("firstFrameRendered", true)
                    "started" -> core.field("hasPlayed", true)
                    "unseekable" -> window.isSeekable = false
                    "unknown" -> window.durationUs = C.TIME_UNSET
                    "other" -> core.field("legacyMiTv", false)
                    "ad" -> `when`(player.isPlayingAd).thenReturn(true)
                    "empty" -> `when`(player.totalBufferedDuration).thenReturn(0L)
                }
                assertFalse(core.preferDirectHlsOutput(), guard)
            }
        }
    }

    @Test fun `Mi TV HEVC HLS leaves the tunnel once before a paused VOD seek without restarting playback`() {
        for (intent in listOf(AndroidStreamIntent.AUTOMATIC, AndroidStreamIntent.ON_DEMAND)) {
            withCore(coreSource = managedLive().copy(intent = intent)) { core, player, _ ->
                preparedVod(core, player)
                core.field("decoderName", "OMX.MS.HEVC.Decoder")
                core.field("tunnelingEnabled", true)
                `when`(player.isCurrentMediaItemSeekable).thenReturn(true)
                `when`(player.playWhenReady).thenReturn(false)
                val builder = (core.value("trackSelector") as YlFixedVideoTrackSelector).buildUponParameters()
                core.seekTo(6_200L)
                core.seekTo(1_250L)
                val order = inOrder(builder, player)
                order.verify(builder).setTunnelingEnabled(false)
                order.verify(player).seekTo(6_200L)
                order.verify(player).seekTo(1_250L)
                verify(builder, times(1)).setTunnelingEnabled(false)
                verify(player, never()).play()
                verify(player, never()).stop()
                verify(player, never()).prepare()
            }
        }
    }

    @Test fun `paused HEVC tunnel workaround requires a clear seekable static HLS item on this TV`() {
        for (guard in listOf("playing", "same", "live", "liveIntent", "dynamic", "placeholder", "ad",
            "unseekable", "empty", "otherTv", "otherDecoder", "protected", "otherSource")) {
            val source = managedLive().copy(intent = if (guard == "liveIntent") AndroidStreamIntent.LIVE
                else AndroidStreamIntent.AUTOMATIC)
            withCore(coreSource = source) { core, player, _ ->
                val window = preparedVod(core, player)
                core.field("decoderName", "OMX.MS.HEVC.Decoder")
                core.field("tunnelingEnabled", true)
                `when`(player.isCurrentMediaItemSeekable).thenReturn(guard != "unseekable")
                `when`(player.playWhenReady).thenReturn(guard == "playing")
                when (guard) {
                    "live" -> `when`(player.isCurrentMediaItemLive).thenReturn(true)
                    "dynamic" -> window.isDynamic = true
                    "placeholder" -> window.isPlaceholder = true
                    "ad" -> `when`(player.isPlayingAd).thenReturn(true)
                    "empty" -> `when`(player.currentTimeline).thenReturn(Timeline.EMPTY)
                    "otherTv" -> core.field("legacyMiTv", false)
                    "otherDecoder" -> core.field("decoderName", "OMX.other.HEVC.Decoder")
                    "protected" -> core.field("protectedDrm", mock(androidx.media3.exoplayer.drm.DrmSessionManager::class.java))
                    "otherSource" -> core.field("isHls", false)
                }
                core.seekTo(if (guard == "same") 0L else 6_200L)
                assertEquals(true, core.value("tunnelingEnabled"), guard)
            }
        }
    }

    @Test fun `live HLS tunnel exception requires a confirmed Mi TV decoder and reusable media`() {
        for (guard in listOf("device", "decoder", "vod", "protocol", "empty", "buffering",
            "ad", "unknown", "placeholder", "static", "notLive")) {
            val source = when (guard) {
                "vod" -> managedLive().copy(intent = AndroidStreamIntent.ON_DEMAND)
                "protocol" -> managedLive().copy(format = AndroidMediaFormat.AUTOMATIC)
                else -> managedLive()
            }
            withCore(coreSource = source) { core, player, _ ->
                ready(core, player)
                val window = slidingWindow(player)
                core.field("legacyMiTv", guard != "device")
                core.field("decoderName", if (guard == "decoder") "OMX.MS.VP9.Decoder" else "OMX.MS.AVC.Decoder")
                `when`(player.totalBufferedDuration).thenReturn(if (guard == "empty") 0L else 1_708L)
                when (guard) {
                    "buffering" -> `when`(player.playbackState).thenReturn(Player.STATE_BUFFERING)
                    "ad" -> `when`(player.isPlayingAd).thenReturn(true)
                    "unknown" -> `when`(player.currentTimeline).thenReturn(Timeline.EMPTY)
                    "placeholder" -> window.isPlaceholder = true
                    "static" -> window.isDynamic = false
                    "notLive" -> window.liveConfiguration = null
                }
                core.switchNativeOutput(mock(android.view.Surface::class.java), YlOutputIdentity(1, true))
                assertEquals(true, core.value("tunnelingEnabled"), guard)
            }
        }
    }

    @Test fun `Mi TV evaluates an expired window after low latency commit without waiting for another tick`() {
        for (guard in listOf("playing", "paused", "superseded", "generation", "userSeek", "speed", "fresh")) {
            val worker = mock(android.os.Handler::class.java)
            withCore(coreSource = managedLive(), coreHandler = worker) { core, player, _ ->
                ready(core, player)
                slidingWindow(player)
                core.field("legacyMiTv", true)
                `when`(player.isPlaying).thenReturn(true)
                core.setLivePlaybackMode(AndroidLivePlaybackMode.SMOOTH_PLAYBACK, 1L)
                tick(core, 10_000L)
                clearInvocations(worker)
                core.setLivePlaybackMode(AndroidLivePlaybackMode.LOW_LATENCY, 2L)
                verify(player, never()).seekToDefaultPosition()
                val work = org.mockito.ArgumentCaptor.forClass(Runnable::class.java)
                verify(worker).post(work.capture())
                when (guard) {
                    "paused" -> `when`(player.isPlaying).thenReturn(false)
                    "superseded" -> core.setLivePlaybackMode(AndroidLivePlaybackMode.SMOOTH_PLAYBACK, 3L)
                    "generation" -> core.field("sourceGeneration", 2L)
                    "userSeek" -> core.seekTo(500L)
                    "speed" -> core.setPlaybackSpeed(1.5)
                    "fresh" -> `when`(player.currentPosition).thenReturn(3_000L)
                }
                work.value.run()
                val expected = if (guard == "playing") 1 else 0
                verify(player, times(expected).description(guard)).seekToDefaultPosition()
                if (guard == "playing") {
                    tick(core, 11_100L)
                    verify(player, times(1)).seekToDefaultPosition()
                }
                verify(player, never()).play()
            }
        }
    }

    @Test fun `resume skips a disconnected HLS buffer before starting its clock even during catch up cooldown`() =
        withCore(coreSource = managedLive()) { core, player, events ->
            ready(core, player)
            core.field("hasPlayed", true)
            slidingWindow(player)
            core.setLivePlaybackMode(AndroidLivePlaybackMode.LOW_LATENCY, 1L)
            tick(core, 1_000L)
            verify(player).seekToDefaultPosition()
            core.pause()
            `when`(player.playWhenReady).thenReturn(false)
            core.field("status", "paused")
            `when`(player.currentPosition).thenReturn(-8_000L)
            `when`(player.bufferedPosition).thenReturn(-3_000L)
            tick(core, 13_000L)
            clearInvocations(player)
            core.play()
            val order = inOrder(player)
            order.verify(player).seekToDefaultPosition()
            order.verify(player).play()
            verify(player, never()).prepare()
            assertTrue(events.none { it is YlEngineEvent.Retry || it is YlEngineEvent.Failed })
            `when`(player.playWhenReady).thenReturn(true)
            core.field("status", "playing")
            tick(core, 14_000L)
            verify(player, times(1)).seekToDefaultPosition()
            // A stale timeline outlives the original cooldown, but the
            // explicit recovery must get its own full interval.
            tick(core, 31_001L)
            verify(player, times(1)).seekToDefaultPosition()
            tick(core, 43_000L)
            verify(player, times(2)).seekToDefaultPosition()
        }

    @Test fun `HLS resume preserves usable cache and never overrides a user position or uncertain window`() {
        for (guard in listOf("overlap", "adjacent", "missing", "invalid", "smooth", "rewind", "speed",
            "focus", "static", "placeholder", "unseekable", "otherPeriod", "ad", "buffering", "vod")) {
            val source = if (guard == "vod") managedLive().copy(intent = AndroidStreamIntent.ON_DEMAND) else managedLive()
            withCore(coreSource = source) { core, player, _ ->
                ready(core, player)
                core.field("hasPlayed", true)
                val window = slidingWindow(player)
                core.field("liveMode", if (guard == "smooth") AndroidLivePlaybackMode.SMOOTH_PLAYBACK
                    else AndroidLivePlaybackMode.LOW_LATENCY)
                core.play()
                if (guard == "focus") core.pauseForAudioFocus() else core.pause()
                `when`(player.playWhenReady).thenReturn(false)
                core.field("status", "paused")
                `when`(player.bufferedPosition).thenReturn(-3_000L)
                when (guard) {
                    "overlap" -> `when`(player.bufferedPosition).thenReturn(1_000L)
                    "adjacent" -> `when`(player.bufferedPosition).thenReturn(0L)
                    "missing" -> `when`(player.bufferedPosition).thenReturn(C.TIME_UNSET)
                    "invalid" -> `when`(player.bufferedPosition).thenReturn(-9_000L)
                    "rewind" -> core.seekTo(500)
                    "speed" -> core.setPlaybackSpeed(1.5)
                    "static" -> window.isDynamic = false
                    "placeholder" -> window.isPlaceholder = true
                    "unseekable" -> window.isSeekable = false
                    "otherPeriod" -> window.positionInFirstPeriodUs = 5_000_000L
                    "ad" -> `when`(player.isPlayingAd).thenReturn(true)
                    "buffering" -> `when`(player.playbackState).thenReturn(Player.STATE_BUFFERING)
                }
                clearInvocations(player)
                core.play()
                verify(player, never().description(guard)).seekToDefaultPosition()
                verify(player).play()
            }
        }
    }

    @Test fun `untimed HLS jumps only from an eligible moving window and keeps public offsets unknown`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.HLS, intent = AndroidStreamIntent.AUTOMATIC)) { core, player, events ->
            ready(core, player)
            val timeline = mock(Timeline::class.java)
            val window = Timeline.Window().apply {
                liveConfiguration = MediaItem.LiveConfiguration.Builder().build()
                isDynamic = true
                isSeekable = true
                durationUs = 36_000_000L
                defaultPositionUs = 32_000_000L
            }
            `when`(timeline.windowCount).thenReturn(1)
            `when`(timeline.getPeriod(eq(0), any(Timeline.Period::class.java))).thenReturn(Timeline.Period())
            `when`(timeline.getWindow(eq(0), any(Timeline.Window::class.java), eq(0L))).thenReturn(window)
            `when`(player.currentTimeline).thenReturn(timeline)
            `when`(player.isCurrentMediaItemLive).thenReturn(true)
            `when`(player.isCurrentMediaItemDynamic).thenReturn(true)
            `when`(player.duration).thenReturn(36_000L)
            `when`(player.currentPosition).thenReturn(21_000L)
            `when`(player.currentLiveOffset).thenReturn(C.TIME_UNSET)
            core.setLivePlaybackMode(AndroidLivePlaybackMode.SMOOTH_PLAYBACK, 1L)
            tick(core, 1_000)
            core.setLivePlaybackMode(AndroidLivePlaybackMode.LOW_LATENCY, 2L)
            window.isPlaceholder = true
            tick(core, 2_000)
            window.isPlaceholder = false
            window.isDynamic = false
            tick(core, 3_000)
            window.isDynamic = true
            window.isSeekable = false
            tick(core, 4_000)
            window.isSeekable = true
            window.durationUs = C.TIME_UNSET
            tick(core, 5_000)
            window.durationUs = 36_000_000L
            window.defaultPositionUs = 20_000_000L
            tick(core, 6_000)
            window.defaultPositionUs = 32_000_000L
            core.setPlaybackSpeed(0.5)
            tick(core, 7_000)
            verify(player, never()).seekToDefaultPosition()
            core.setPlaybackSpeed(1.0)
            tick(core, 8_000)
            verify(player).seekToDefaultPosition()
            tick(core, 9_000)
            verify(player, times(1)).seekToDefaultPosition()
            core.emitState()
            assertNull(events.lastSnapshot().timeline.liveOffsetMs)
            assertNull(events.lastSnapshot().metrics.liveOffsetMs)
            assertNull(events.lastSnapshot().timeline.isAtLiveEdge)
            assertFalse(core.snapshotRestorePoint().liveEdge)
        }

    @Test fun `untimed HLS catches up cached playback before a sliding window only within its period`() =
        withCore(coreSource = managedLive()) { core, player, events ->
            ready(core, player)
            val window = slidingWindow(player).apply {
                durationUs = 6_000_000L
                defaultPositionUs = 3_000_000L
                positionInFirstPeriodUs = 11_000_000L
            }
            `when`(player.currentLiveOffset).thenReturn(C.TIME_UNSET)
            `when`(player.currentPosition).thenReturn(-8_500L)
            core.setLivePlaybackMode(AndroidLivePlaybackMode.SMOOTH_PLAYBACK, 1L)
            tick(core, 1_000)
            core.setLivePlaybackMode(AndroidLivePlaybackMode.LOW_LATENCY, 2L)
            for ((i, invalid) in listOf(C.TIME_UNSET, C.TIME_END_OF_SOURCE, -11_001L, -2_000L).withIndex()) {
                `when`(player.currentPosition).thenReturn(invalid)
                tick(core, 2_000L + i * 1_000L)
            }
            `when`(player.currentPosition).thenReturn(-8_500L)
            window.defaultPositionUs = -1_000_000L
            tick(core, 6_000)
            window.defaultPositionUs = 3_000_000L
            core.setPlaybackSpeed(0.5)
            tick(core, 7_000)
            verify(player, never()).seekToDefaultPosition()
            core.setPlaybackSpeed(1.0)
            tick(core, 8_000)
            tick(core, 9_000)
            verify(player, times(1)).seekToDefaultPosition()
            verify(player, never()).setPlaybackSpeed(1.03f)
            core.emitState()
            assertNull(events.lastSnapshot().timeline.liveOffsetMs)
            assertNull(events.lastSnapshot().metrics.liveOffsetMs)
            assertNull(events.lastSnapshot().timeline.isAtLiveEdge)
        }

    @Test fun `HLS must not jump backward to the playlist default or consume the next forward seek`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.HLS, intent = AndroidStreamIntent.LIVE)) { core, player, _ ->
            ready(core, player)
            val timeline = mock(Timeline::class.java)
            `when`(timeline.windowCount).thenReturn(1)
            `when`(timeline.getPeriod(eq(0), any(Timeline.Period::class.java))).thenReturn(Timeline.Period())
            `when`(timeline.getWindow(eq(0), any(Timeline.Window::class.java), eq(0L))).thenAnswer {
                (it.arguments[1] as Timeline.Window).apply {
                    liveConfiguration = MediaItem.LiveConfiguration.Builder().build()
                    isDynamic = true
                    defaultPositionUs = 24_000_000L
                }
            }
            `when`(player.currentTimeline).thenReturn(timeline)
            `when`(player.isCurrentMediaItemLive).thenReturn(true)
            `when`(player.isCurrentMediaItemDynamic).thenReturn(true)
            `when`(player.duration).thenReturn(36_000L)
            core.setLivePlaybackMode(AndroidLivePlaybackMode.LOW_LATENCY, 1L)
            fun advance(now: Long, position: Long) {
                `when`(player.currentPosition).thenReturn(position)
                `when`(player.currentLiveOffset).thenReturn(36_000L - position)
                tick(core, now)
            }
            advance(1_000, 25_000)
            advance(2_000, 24_000)
            verify(player, never()).seekToDefaultPosition()
            advance(3_000, 14_000)
            verify(player).seekToDefaultPosition()
        }

    @Test fun `ahead device clock cannot waste the only HLS jump before a real backlog`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.HLS, intent = AndroidStreamIntent.AUTOMATIC)) { core, player, events ->
            ready(core, player)
            `when`(player.isCurrentMediaItemLive).thenReturn(true)
            `when`(player.isCurrentMediaItemDynamic).thenReturn(true)
            `when`(player.duration).thenReturn(36_000L)
            `when`(player.currentPosition).thenReturn(33_000L)
            val playlist = mock(HlsMediaPlaylist::class.java)
            val manifest = mock(HlsManifest::class.java)
            HlsMediaPlaylist::class.java.getField("targetDurationUs").apply {
                isAccessible = true
                setLong(playlist, 1_000_000L)
            }
            HlsManifest::class.java.getField("mediaPlaylist").apply {
                isAccessible = true
                set(manifest, playlist)
            }
            `when`(player.currentManifest).thenReturn(manifest)
            core.setLivePlaybackMode(AndroidLivePlaybackMode.LOW_LATENCY, 1L)
            `when`(player.currentLiveOffset).thenReturn(63_000L)
            tick(core, 1_000)
            verify(player, never()).seekToDefaultPosition()
            for ((raw, expected) in listOf(C.TIME_UNSET to null, -57_000L to 3_000L, 3_650L to 3_650L, 63_000L to 4_000L)) {
                `when`(player.currentLiveOffset).thenReturn(raw)
                core.emitState()
                assertEquals(expected, events.lastSnapshot().timeline.liveOffsetMs)
                assertEquals(expected, events.lastSnapshot().metrics.liveOffsetMs)
            }
            `when`(player.currentPosition).thenReturn(23_000L)
            `when`(player.currentLiveOffset).thenReturn(73_000L)
            tick(core, 2_000)
            verify(player).seekToDefaultPosition()
            tick(core, 3_000)
            verify(player, times(1)).seekToDefaultPosition()
        }

    @Test fun `timestamped sliding HLS uses the published edge when the device clock lags`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.HLS, intent = AndroidStreamIntent.AUTOMATIC)) { core, player, events ->
            ready(core, player)
            `when`(player.isCurrentMediaItemLive).thenReturn(true)
            `when`(player.isCurrentMediaItemDynamic).thenReturn(true)
            `when`(player.duration).thenReturn(36_000L)
            `when`(player.currentPosition).thenReturn(21_000L)
            core.setLivePlaybackMode(AndroidLivePlaybackMode.LOW_LATENCY, 1L)
            for ((raw, expected) in listOf(C.TIME_UNSET to null, -45_000L to 15_000L, 500L to 15_000L, 17_000L to 17_000L)) {
                `when`(player.currentLiveOffset).thenReturn(raw)
                core.emitState()
                val snapshot = events.lastSnapshot()
                assertEquals(expected, snapshot.timeline.liveOffsetMs)
                assertEquals(expected, snapshot.metrics.liveOffsetMs)
                assertEquals(expected?.let { it <= 2_000L }, snapshot.timeline.isAtLiveEdge)
                assertFalse(core.snapshotRestorePoint().liveEdge)
            }
            `when`(player.currentLiveOffset).thenReturn(-45_000L)
            core.setPlaybackSpeed(0.5)
            tick(core, 1_000)
            verify(player, never()).seekToDefaultPosition()
            core.setPlaybackSpeed(1.0)
            tick(core, 2_000)
            verify(player).seekToDefaultPosition()
        }

    @Test fun `HLS offset floor requires a known moving live window and valid position`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.HLS, intent = AndroidStreamIntent.LIVE)) { core, player, events ->
            ready(core, player)
            `when`(player.currentLiveOffset).thenReturn(-500L)
            `when`(player.duration).thenReturn(36_000L)
            `when`(player.currentPosition).thenReturn(21_000L)
            `when`(player.isCurrentMediaItemLive).thenReturn(true)
            `when`(player.isCurrentMediaItemDynamic).thenReturn(false)
            fun checkZero() {
                core.emitState()
                assertEquals(0L, events.lastSnapshot().timeline.liveOffsetMs)
            }
            checkZero()
            `when`(player.isCurrentMediaItemDynamic).thenReturn(true)
            `when`(player.isCurrentMediaItemLive).thenReturn(false)
            checkZero()
            `when`(player.isCurrentMediaItemLive).thenReturn(true)
            `when`(player.currentPosition).thenReturn(C.TIME_UNSET)
            checkZero()
            `when`(player.currentPosition).thenReturn(37_000L)
            checkZero()
            `when`(player.duration).thenReturn(C.TIME_UNSET)
            checkZero()
        }

    @Test fun `pause during live buffering freezes stall time until play is requested again`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.HLS, intent = AndroidStreamIntent.LIVE)) { core, player, events ->
            ready(core, player)
            core.field("hasPlayed", true)
            val collector = core.value("metricsCollector") as YlMetricsCollector
            collector.start(0, false)
            collector.ready(100)
            fun event(now: Long): AnalyticsListener.EventTime {
                `when`(SystemClock.elapsedRealtime()).thenReturn(now)
                return AnalyticsListener.EventTime(now, Timeline.EMPTY, 0, null, 0, Timeline.EMPTY, 0, null, 0, 0)
            }
            `when`(player.playbackState).thenReturn(Player.STATE_BUFFERING)
            core.onPlaybackStateChanged(event(500), Player.STATE_BUFFERING)
            assertEquals(AndroidPlaybackStatus.BUFFERING, events.lastSnapshot().status)
            `when`(player.playWhenReady).thenReturn(false)
            core.onPlayWhenReadyChanged(event(700), false, Player.PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST)
            assertEquals(AndroidPlaybackStatus.PAUSED, events.lastSnapshot().status)
            assertFalse(events.lastSnapshot().decoderReadyWhilePaused)
            core.onPlaybackStateChanged(event(3_000), Player.STATE_BUFFERING)
            assertEquals(AndroidPlaybackStatus.PAUSED, events.lastSnapshot().status)
            assertEquals(200L, events.lastSnapshot().metrics.rebufferDurationMs)

            `when`(player.playWhenReady).thenReturn(true)
            core.onPlayWhenReadyChanged(event(4_000), true, Player.PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST)
            assertEquals(AndroidPlaybackStatus.BUFFERING, events.lastSnapshot().status)
            `when`(player.playbackState).thenReturn(Player.STATE_READY)
            core.onPlaybackStateChanged(event(4_500), Player.STATE_READY)
            assertEquals(700L, events.lastSnapshot().metrics.rebufferDurationMs)
            assertEquals(700L, core.value("rebufferDurationMs"))
        }

    @Test fun `slow HLS playback does not consume the next allowed live edge seek`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.HLS, intent = AndroidStreamIntent.LIVE)) { core, player, _ ->
            ready(core, player)
            core.field("liveMode", AndroidLivePlaybackMode.LOW_LATENCY)
            `when`(player.currentLiveOffset).thenReturn(60_000L)
            core.setPlaybackSpeed(0.5)
            tick(core, 1_000)
            verify(player, never()).seekToDefaultPosition()
            core.setPlaybackSpeed(1.0)
            tick(core, 2_000)
            verify(player).seekToDefaultPosition()
            tick(core, 3_000)
            verify(player, times(1)).seekToDefaultPosition()
        }

    @Test fun `HTTP FLV backlog cannot exhaust recovery while user speed prevents reconnect`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.FLV, intent = AndroidStreamIntent.LIVE)) { core, player, events ->
            ready(core, player)
            core.field("liveMode", AndroidLivePlaybackMode.LOW_LATENCY)
            core.field("reconnectCount", 3)
            `when`(player.bufferedPosition).thenReturn(60_000L)
            core.setPlaybackSpeed(0.5)
            tick(core, 1_000)
            assertTrue(events.none { it is YlEngineEvent.Failed })
            core.setPlaybackSpeed(1.0)
            tick(core, 2_000)
            assertEquals(1, events.filterIsInstance<YlEngineEvent.Failed>().size)
        }

    @Test fun `DASH prewarming does not turn normal handoff drops into sustained frame pressure`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.DASH)) { core, player, _ ->
            val event = ready(core, player)
            var current = DecoderCounters()
            core.onVideoEnabled(event, current)
            tick(core, 0)
            repeat(2) { window ->
                repeat(8) {
                    current.renderedOutputBufferCount = 4
                    current.droppedBufferCount = 1
                    val next = DecoderCounters()
                    core.onVideoEnabled(event, next)
                    // The playing renderer continues until the Period boundary.
                    current.renderedOutputBufferCount = 89
                    core.onVideoDisabled(event, current)
                    current = next
                }
                tick(core, (window + 1) * 30_000L)
            }
            assertEquals(0, core.value("adaptiveDowngradeCount"))
            assertEquals(YlVideoFrameCounts(1424, 16, true), core.value("healthWindowFrames"))
        }

    @Test fun `memory pressure cannot downgrade a low DASH output just because high is first in the set`() =
        checkAdaptivePressure(AndroidMediaFormat.DASH)

    @Test fun `memory pressure cannot downgrade a low HLS output just because high is first in the set`() =
        checkAdaptivePressure(AndroidMediaFormat.HLS)

    private fun checkAdaptivePressure(mediaFormat: AndroidMediaFormat) =
        withCore(coreSource = source().copy(format = mediaFormat)) { core, player, _ ->
            val event = ready(core, player)
            val high = Format.Builder().setId("high").setSampleMimeType("video/avc")
                .setWidth(640).setHeight(360).setAverageBitrate(700000).build()
            val low = high.buildUpon().setId("low").setWidth(320).setHeight(180).setAverageBitrate(350000).build()
            val tracks = Tracks(listOf(Tracks.Group(TrackGroup("video", high, low), true,
                intArrayOf(C.FORMAT_HANDLED, C.FORMAT_HANDLED), booleanArrayOf(true, true))))
            core.onTracksChanged(event, tracks)
            core.outputFrame(low)
            core.handleRunningLowMemory()
            assertNull(core.value("memoryBitrateCeiling"))
            assertNull(core.value("adaptiveBitrateCeiling"))
            assertEquals(0, core.value("adaptiveDowngradeCount"))

            // A real high output must still respond to pressure.
            core.outputFrame(high)
            core.handleRunningLowMemory()
            assertEquals(350000, core.value("memoryBitrateCeiling"))
            assertNull(core.value("adaptiveBitrateCeiling"))
            assertEquals(1, core.value("adaptiveDowngradeCount"))
        }

    @Test fun `moderate trim keeps recovered DASH adaptive until running low pressure arrives`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.DASH)) { core, player, _ ->
            ready(core, player)
            val control = core.value("loadControl") as YlAdaptiveLoadControl
            val budget = control.targetBufferBytes
            val selector = core.value("trackSelector") as YlFixedVideoTrackSelector
            clearInvocations(selector)
            fun trim(level: Int) = handleAndroidTrimMemory(level, core::handleRunningLowMemory, core::releaseForLifecycle)

            trim(5)
            trim(9)
            assertEquals(budget / 4 * 3, control.targetBufferBytes)
            assertNull(core.value("memoryBitrateCeiling"))
            assertEquals(0, core.value("adaptiveDowngradeCount"))
            verify(selector, never()).buildUponParameters()

            // A moderate warning must not consume the cooldown for a subsequent low warning.
            trim(10)
            assertEquals(1_000_000, core.value("memoryBitrateCeiling"))
            assertEquals(1, core.value("adaptiveDowngradeCount"))
            trim(5)
            assertEquals(1_000_000, core.value("memoryBitrateCeiling"))
            assertEquals(budget / 4 * 3, control.targetBufferBytes)
        }

    @Test fun `foreground restores ABR eligibility with the memory budget and keeps host limits`() =
        checkMemoryRestore(AndroidMediaFormat.HLS, host = 2_500_000)

    @Test fun `foreground keeps the decoder ceiling that preceded a DASH memory downgrade`() =
        checkMemoryRestore(AndroidMediaFormat.DASH, decoder = 2_000_000)

    @Test fun `foreground keeps an independent rebuffer limit after a memory downgrade`() =
        checkMemoryRestore(AndroidMediaFormat.HLS, rebuffer = 2_000_000)

    private fun checkMemoryRestore(format: AndroidMediaFormat, host: Int? = null,
        decoder: Int? = null, rebuffer: Int? = null) =
        withCore(coreSource = source().copy(format = format)) { core, player, _ ->
            ready(core, player)
            val control = core.value("loadControl") as YlAdaptiveLoadControl
            val budget = control.targetBufferBytes
            val selector = core.value("trackSelector") as YlFixedVideoTrackSelector
            val builder = mock(DefaultTrackSelector.Parameters.Builder::class.java, RETURNS_SELF)
            doReturn(mock(DefaultTrackSelector.Parameters::class.java)).`when`(builder).build()
            doReturn(builder).`when`(selector).buildUponParameters()
            core.field("adaptiveBitrateCeiling", decoder)
            core.field("rebufferBitrateCeiling", rebuffer)
            core.setVideoConstraints(AndroidVideoConstraintsMessage(maxBitrate = host?.toLong()))
            clearInvocations(builder)
            core.handleRunningLowMemory()
            verify(builder).setMaxVideoBitrate(1_000_000)
            assertTrue(control.targetBufferBytes < budget)
            core.releaseForLifecycle()
            clearInvocations(builder)
            core.restoreAfterForeground()
            assertEquals(budget, control.targetBufferBytes)
            verify(builder).setMaxVideoBitrate(host ?: decoder ?: rebuffer ?: Int.MAX_VALUE)
            assertEquals(decoder, core.value("adaptiveBitrateCeiling"))
            assertEquals(rebuffer, core.value("rebufferBitrateCeiling"))
            assertEquals(1, core.value("adaptiveDowngradeCount"))
        }

    @Test fun `HLS decoder recovery maps failing video to aggregate bandwidth and retries only once`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.HLS)) { core, player, _ ->
            val event = ready(core, player)
            val low = Format.Builder().setSampleMimeType("video/avc")
                .setWidth(320).setHeight(180).setAverageBitrate(414000).build()
            val high = low.buildUpon().setWidth(640).setHeight(360).setAverageBitrate(764000).build()
            core.onTracksChanged(event, Tracks(listOf(Tracks.Group(TrackGroup("video", low, high), true,
                intArrayOf(C.FORMAT_HANDLED, C.FORMAT_HANDLED), booleanArrayOf(true, true)))))
            core.outputFrame(low.buildUpon().setAverageBitrate(350000).build())
            assertEquals(414000, core.value("selectedVideoBitrate"))
            val failure = ExoPlaybackException.createForRenderer(IllegalStateException(), "video", 0,
                high.buildUpon().setAverageBitrate(700000).build(), C.FORMAT_HANDLED, false,
                PlaybackException.ERROR_CODE_DECODER_INIT_FAILED)
            core.onPlayerError(event, failure)
            assertEquals(414000, core.value("adaptiveBitrateCeiling"))
            assertEquals("opening", core.value("status"))
            core.onPlayerError(event, failure)
            assertEquals("error", core.value("status"))
            verify(player, times(1)).prepare()
        }

    @Test fun `actual frames at high speed prevent false adaptive downgrade from a wall clock estimate`() {
        checkWindows(renderedPerWindow = 1350, droppedPerWindow = 50, expectedDowngrades = 0)
    }

    @Test fun `low actual output cannot be hidden by fictional rendered frames during a stall`() {
        checkWindows(renderedPerWindow = 100, droppedPerWindow = 6, expectedDowngrades = 1)
    }

    @Test fun `paused time and old frames are discarded before the next health window`() = withCore { core, player, _ ->
        val event = ready(core, player)
        val decoder = DecoderCounters()
        core.onVideoEnabled(event, decoder)
        tick(core, 0)
        decoder.renderedOutputBufferCount = 100
        decoder.droppedBufferCount = 10
        tick(core, 30_000) // One unhealthy window, not yet a downgrade.
        `when`(player.playWhenReady).thenReturn(false)
        core.onPlayWhenReadyChanged(event, false, Player.PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST)
        tick(core, 300_000)
        `when`(player.playWhenReady).thenReturn(true)
        core.onPlayWhenReadyChanged(event, true, Player.PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST)
        tick(core, 301_000)
        assertEquals(0, core.value("adaptiveDowngradeCount"))
        decoder.renderedOutputBufferCount = 200
        decoder.droppedBufferCount = 20
        tick(core, 330_000) // First fresh unhealthy window, not the second old one.
        assertEquals(0, core.value("adaptiveDowngradeCount"))
    }

    @Test fun `ongoing rebuffer duration is not counted again in subsequent windows`() = withCore { core, player, _ ->
        ready(core, player)
        core.field("bufferingStartedAtMs", 0L)
        core.field("status", "buffering")
        tick(core, 0)
        tick(core, 30_000)
        assertEquals(30_000L, core.value("healthWindowRebufferDurationMs"))
        // Buffering ends one second into the next window: only that second belongs to it.
        core.field("rebufferDurationMs", 31_000L)
        core.field("bufferingStartedAtMs", null)
        core.field("status", "playing")
        tick(core, 60_000)
        assertEquals(0, core.value("adaptiveDowngradeCount"))
    }

    @Test fun `foreground preparation does not count as a stall for adaptive quality`() = withCore { core, player, _ ->
        val event = ready(core, player)
        (core.value("metricsCollector") as YlMetricsCollector).start(0, true)
        core.onPlaybackStateChanged(event, Player.STATE_READY)
        core.releaseForLifecycle()
        core.restoreAfterForeground()
        core.onPlaybackStateChanged(event, Player.STATE_BUFFERING)
        assertNull(core.value("bufferingStartedAtMs"))
        assertEquals(0, core.value("rebufferCount"))
        core.onPlaybackStateChanged(event, Player.STATE_READY)
        core.onPlaybackStateChanged(event, Player.STATE_BUFFERING)
        assertNotNull(core.value("bufferingStartedAtMs"))
        assertEquals(1, core.value("rebufferCount"))
    }

    @Test fun `repeated stalls do not pin auto quality after sustained recovery`() = withCore { core, player, _ ->
        val event = ready(core, player)
        val decoder = DecoderCounters()
        core.onVideoEnabled(event, decoder)
        core.field("hostQualityConstraint", AndroidQualityConstraint(maxBitrate = 2_500_000))
        `when`(player.bufferedPosition).thenReturn(10_000L)
        val selector = core.value("trackSelector") as YlFixedVideoTrackSelector
        val builder = androidx.media3.exoplayer.trackselection.DefaultTrackSelector.Parameters.Builder()
        `when`(selector.buildUponParameters()).thenReturn(builder)
        tick(core, 0)
        for (window in 1..2) {
            core.field("rebufferCount", 2 * window)
            decoder.renderedOutputBufferCount += 600
            tick(core, 30_000L * window)
        }
        assertEquals(1_000_000, builder.build().maxVideoBitrate)
        core.field("selectedVideoBitrate", 1_000_000)
        decoder.renderedOutputBufferCount += 600
        tick(core, 90_000)
        assertEquals(1_000_000, builder.build().maxVideoBitrate)
        decoder.renderedOutputBufferCount += 600
        tick(core, 120_000)
        assertEquals(2_500_000, builder.build().maxVideoBitrate)
        assertEquals(1, core.value("adaptiveDowngradeCount"))
        verify(player, never()).stop()
    }

    private fun checkWindows(renderedPerWindow: Int, droppedPerWindow: Int, expectedDowngrades: Int) = withCore { core, player, _ ->
        val event = ready(core, player)
        val decoder = DecoderCounters()
        core.onVideoEnabled(event, decoder)
        tick(core, 0)
        for (window in 1..2) {
            decoder.renderedOutputBufferCount = renderedPerWindow * window
            decoder.droppedBufferCount = droppedPerWindow * window
            tick(core, 30_000L * window)
        }
        assertEquals(expectedDowngrades, core.value("adaptiveDowngradeCount"))
        verify(player, never()).setPlaybackSpeed(anyFloat())
        verify(player, never()).stop()
    }

    private fun ready(core: YlMedia3Core, player: androidx.media3.exoplayer.ExoPlayer): AnalyticsListener.EventTime {
        core.field("active", true)
        core.field("hasBeenReady", true)
        core.field("status", "playing")
        core.field("selectedVideoBitrate", 2_000_000)
        core.field("availableVideoBitrates", listOf(2_000_000, 1_000_000))
        `when`(player.playWhenReady).thenReturn(true)
        `when`(player.playbackParameters).thenReturn(PlaybackParameters(1.5f))
        val item = MediaItem.Builder().setMediaId("test").build()
        `when`(player.currentMediaItem).thenReturn(item)
        return AnalyticsListener.EventTime(0, Timeline.EMPTY, 0, null, 0, Timeline.EMPTY, 0, null, 0, 0)
    }

    private fun tick(core: YlMedia3Core, now: Long) {
        `when`(SystemClock.elapsedRealtime()).thenReturn(now)
        (core.value("positionTicker") as Runnable).run()
    }
    private fun YlMedia3Core.value(name: String): Any? = javaClass.getDeclaredField(name).apply { isAccessible = true }.get(this)
}
