package dev.ylplayer.yl_player_android

import androidx.media3.common.*
import androidx.media3.exoplayer.analytics.AnalyticsListener
import dev.ylplayer.yl_player_android.pigeon.*
import org.mockito.Mockito.*
import kotlin.test.*

class YlMedia3FixedVideoTest {
    private fun tracks(id: String, bitrate: Int = 900000) = Tracks(listOf(Tracks.Group(
        TrackGroup("g-$id", Format.Builder().setId(id).setSampleMimeType("video/avc").setCodecs("avc1.64001f")
            .setWidth(1280).setHeight(720).setAverageBitrate(bitrate).setFrameRate(30f).build()),
        false, intArrayOf(C.FORMAT_HANDLED), booleanArrayOf(true))))
    private fun event(): AnalyticsListener.EventTime = AnalyticsListener.EventTime(0, Timeline.EMPTY, 0, null, 0, Timeline.EMPTY, 0, null, 0, 0)

    @Test fun `a DASH command can cross a Period rename on either side of track publication`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.DASH)) { core, player, events ->
            val timeline = mock(Timeline::class.java)
            `when`(timeline.periodCount).thenReturn(3)
            `when`(player.currentTimeline).thenReturn(timeline)
            val item = MediaItem.Builder().setMediaId("test").build()
            `when`(player.currentMediaItem).thenReturn(item)
            fun ladder(low: String, high: String, reversed: Boolean = false, bitrate: Int = 350000): Tracks {
                val small = tracks(low, bitrate).groups.single().getTrackFormat(0)
                val large = tracks(high, 700000).groups.single().getTrackFormat(0)
                val group = if (reversed) TrackGroup("video", large, small) else TrackGroup("video", small, large)
                return Tracks(listOf(Tracks.Group(group, true, intArrayOf(C.FORMAT_HANDLED, C.FORMAT_HANDLED),
                    booleanArrayOf(true, true))))
            }
            val first = ladder("second-0", "second-1", true)
            `when`(player.currentTracks).thenReturn(first)
            core.onTracksChanged(event(), first)
            val low = events.lastSnapshot().videoTracks.single { it.bitrate == 350000L }.id
            val next = ladder("0", "1")
            `when`(player.currentTracks).thenReturn(next)
            // ExoPlayer has advanced but the command used the last published snapshot.
            core.selectVideoTrack(low)
            assertEquals(low, events.lastSnapshot().videoSelection.fixedTrackId)
            assertEquals("0", core.snapshotRestorePoint().videoSelection.fixedTrackId)
            core.onTracksChanged(event(), next)
            assertEquals(low, events.lastSnapshot().videoTracks.single { it.bitrate == 350000L }.id)
            core.selectVideoTrack(null)
            core.selectVideoTrack(low)
            assertEquals(low, events.lastSnapshot().videoSelection.fixedTrackId)
            core.selectVideoTrack(null)
            // The former native ID now denotes another tier. Never follow the name.
            val swapped = ladder("1", "0")
            `when`(player.currentTracks).thenReturn(swapped)
            core.onTracksChanged(event(), swapped)
            core.outputFrame(swapped.groups.single().getTrackFormat(0))
            assertEquals(low, events.lastSnapshot().videoTracks.single { it.isSelected }.id)
            core.selectVideoTrack(low)
            assertEquals("1", core.snapshotRestorePoint().videoSelection.fixedTrackId)
            core.selectVideoTrack(null)
            val changed = ladder("1", "0", bitrate = 360000)
            `when`(player.currentTracks).thenReturn(changed)
            assertFailsWith<YlBoundaryException> { core.selectVideoTrack(low) }
            core.onTracksChanged(event(), changed)
            assertNotEquals(low, events.lastSnapshot().videoTracks.single { it.bitrate == 360000L }.id)
            assertFailsWith<YlBoundaryException> { core.selectVideoTrack(low) }
        }

    @Test fun `DASH handles never bypass ambiguity support or host constraints`() = withCore { _, _, _ ->
        val catalog = YlDashVideoCatalog()
        val one = tracks("first")
        val other = tracks("second")
        val duplicate = Tracks(one.groups + other.groups)
        val caps = AndroidQualityConstraint()
        val envelope = YlVideoEnvelope(1920, 1080, 60.0)
        catalog.publish(one)
        val id = catalog.idAt(0)
        assertFailsWith<YlBoundaryException> { catalog.select(id, duplicate, caps, envelope) }
        assertFailsWith<YlBoundaryException> { catalog.select(id, Tracks.EMPTY, caps, envelope) }
        assertFailsWith<YlBoundaryException> { catalog.select(id, other, AndroidQualityConstraint(maxWidth = 320), envelope) }
        val blocked = Tracks(listOf(Tracks.Group(other.groups.single().mediaTrackGroup, false,
            intArrayOf(C.FORMAT_UNSUPPORTED_TYPE), booleanArrayOf(false))))
        assertFailsWith<YlBoundaryException> { catalog.select(id, blocked, caps, envelope) }
        catalog.publish(duplicate)
        assertNotEquals(catalog.idAt(0), catalog.idAt(1))
        assertFailsWith<YlBoundaryException> { catalog.select(catalog.idAt(0), other, caps, envelope) }
        catalog.publish(Tracks(one.groups + one.groups))
        assertNull(catalog.fromNative("first"))
        catalog.publish(other)
        assertNotEquals(id, catalog.idAt(0))
    }

    @Test fun `read ahead input and scheduled future size stay pending until current Period mode changes`() = withCore { core, player, events ->
        val item = MediaItem.Builder().setMediaId("test").build()
        `when`(player.currentMediaItem).thenReturn(item)
        val timeline = mock(Timeline::class.java)
        `when`(timeline.isEmpty).thenReturn(false)
        `when`(timeline.getUidOfPeriod(0)).thenReturn("p0")
        `when`(timeline.getUidOfPeriod(1)).thenReturn("p1")
        `when`(timeline.getIndexOfPeriod("p0")).thenReturn(0)
        `when`(timeline.getIndexOfPeriod("p1")).thenReturn(1)
        `when`(player.currentTimeline).thenReturn(timeline)
        fun periodEvent(event: String, current: String) = AnalyticsListener.EventTime(0, Timeline.EMPTY, 0,
            androidx.media3.exoplayer.source.MediaSource.MediaPeriodId(event), 0, Timeline.EMPTY, 0,
            androidx.media3.exoplayer.source.MediaSource.MediaPeriodId(current), 0, 0)
        val high = tracks("high")
        `when`(player.currentTracks).thenReturn(high)
        `when`(player.videoFormat).thenReturn(high.groups.single().getTrackFormat(0))
        core.onTracksChanged(periodEvent("p0", "p0"), high)
        core.outputFrame(high.groups.single().getTrackFormat(0))
        core.selectVideoTrack("high")
        val lowFormat = high.groups.single().getTrackFormat(0).buildUpon().setId("low")
            .setWidth(640).setHeight(360).setAverageBitrate(200000).build()
        val low = Tracks(listOf(Tracks.Group(TrackGroup("next", lowFormat), false, intArrayOf(C.FORMAT_HANDLED), booleanArrayOf(true))))
        // Device reproduction: low input arrives at3270ms; output release is scheduled later,
        // and its size event arrives at3937ms while playing Period is still p0.
        `when`(player.videoFormat).thenReturn(lowFormat)
        `when`(player.currentPosition).thenReturn(3270)
        core.emitState()
        assertEquals(AndroidSizeMessage(1280.0, 720.0), events.lastSnapshot().geometry!!.encodedSize)
        core.outputFrame(lowFormat, "p1")
        core.emitState()
        assertEquals("high", events.lastSnapshot().videoSelection.fixedTrackId)
        assertEquals(AndroidSizeMessage(1280.0, 720.0), events.lastSnapshot().geometry!!.displaySize)
        core.field("active", true)
        core.seekTo(player.currentPosition) // Media3 can return without renderer reset or another size callback.
        `when`(player.currentPeriodIndex).thenReturn(1)
        `when`(player.currentPosition).thenReturn(4007)
        `when`(player.currentTracks).thenReturn(low)
        core.onTracksChanged(periodEvent("p1", "p1"), low)
        val current = events.lastSnapshot()
        assertEquals("trackUnavailable", current.videoSelection.reason)
        assertEquals(AndroidSizeMessage(640.0, 360.0), current.geometry!!.encodedSize)
        assertEquals(AndroidSizeMessage(640.0, 360.0), current.geometry!!.displaySize)
    }

    @Test fun `same Period explicit quality change publishes output size without waiting for new tracks`() = withCore { core, player, events ->
        val item = MediaItem.Builder().setMediaId("test").build()
        `when`(player.currentMediaItem).thenReturn(item)
        val high = tracks("high")
        val highFormat = high.groups.single().getTrackFormat(0)
        val lowFormat = highFormat.buildUpon().setId("low").setWidth(640).setHeight(360).setAverageBitrate(200000).build()
        val ladder = Tracks(listOf(Tracks.Group(TrackGroup("ladder", lowFormat, highFormat), true,
            intArrayOf(C.FORMAT_HANDLED, C.FORMAT_HANDLED), booleanArrayOf(true, false))))
        `when`(player.currentTracks).thenReturn(ladder)
        `when`(player.videoFormat).thenReturn(lowFormat)
        core.onTracksChanged(event(), ladder)
        core.outputFrame(lowFormat)
        core.selectVideoTrack("high")
        `when`(player.videoFormat).thenReturn(highFormat)
        core.emitState()
        assertEquals(AndroidSizeMessage(640.0, 360.0), events.lastSnapshot().geometry!!.encodedSize)
        core.outputFrame(highFormat)
        assertEquals("high", events.lastSnapshot().videoSelection.fixedTrackId)
        assertEquals(AndroidSizeMessage(1280.0, 720.0), events.lastSnapshot().geometry!!.encodedSize)
    }

    @Test fun `queued earlier output must not borrow the latest input coded format`() = withCore { core, player, events ->
        val item = MediaItem.Builder().setMediaId("test").build()
        `when`(player.currentMediaItem).thenReturn(item)
        val high = tracks("high").groups.single().getTrackFormat(0)
        val laterInput = high.buildUpon().setWidth(640).setHeight(360).build()
        `when`(player.videoFormat).thenReturn(laterInput)
        core.outputFrame(high)
        assertEquals(AndroidSizeMessage(1280.0, 720.0), events.lastSnapshot().geometry!!.encodedSize)
    }

    @Test fun `output coded metadata changes even when cropped VideoSize is unchanged`() = withCore { core, player, events ->
        val item = MediaItem.Builder().setMediaId("test").build()
        `when`(player.currentMediaItem).thenReturn(item)
        val original = Format.Builder().setWidth(1280).setHeight(720).build()
        core.outputFrame(original)
        val output = mock(android.media.MediaFormat::class.java)
        listOf("crop-left", "crop-right", "crop-top", "crop-bottom").forEach { `when`(output.containsKey(it)).thenReturn(true) }
        `when`(output.getInteger("crop-right")).thenReturn(1279)
        `when`(output.getInteger("crop-bottom")).thenReturn(719)
        // Coded padding changes, crop/output dimensions remain exactly 1280x720: no size event.
        core.outputFrame(original.buildUpon().setWidth(1296).setHeight(736).build(), mediaFormat = output)
        val geometry = events.lastSnapshot().geometry!!
        assertEquals(AndroidSizeMessage(1296.0, 736.0), geometry.encodedSize)
        assertEquals(AndroidSizeMessage(1280.0, 720.0), geometry.displaySize)
    }

    @Test fun `DASH adaptive selection follows rendered bitrate even when both renditions share geometry`() =
        checkRenderedRendition(AndroidMediaFormat.DASH)

    @Test fun `HLS adaptive selection follows rendered bitrate even when both renditions share geometry`() =
        checkRenderedRendition(AndroidMediaFormat.HLS)

    @Test fun `HLS video-only output matches a unique variant including audio bandwidth`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.HLS)) { core, player, events ->
            val item = MediaItem.Builder().setMediaId("test").build()
            `when`(player.currentMediaItem).thenReturn(item)
            val low = Format.Builder().setSampleMimeType("video/avc")
                .setWidth(320).setHeight(180).setAverageBitrate(414000).build()
            val high = low.buildUpon().setWidth(640).setHeight(360).setAverageBitrate(764000).build()
            fun publish(other: Format) = core.onTracksChanged(event(), Tracks(listOf(Tracks.Group(
                TrackGroup("video", low, other), true, intArrayOf(C.FORMAT_HANDLED, C.FORMAT_HANDLED),
                booleanArrayOf(true, true)))))
            fun selected() = events.lastSnapshot().videoTracks.filter { it.isSelected }.map { it.bitrate }
            core.outputFrame(high.buildUpon().setAverageBitrate(700000).build())
            publish(high)
            assertEquals(listOf(764000L), selected())
            core.outputFrame(low.buildUpon().setAverageBitrate(350000).build())
            assertEquals(listOf(414000L), selected())
            // Resolution alone cannot identify two renditions of the same size.
            publish(low.buildUpon().setAverageBitrate(764000).build())
            assertEquals(listOf(414000L, 764000L), selected())
            assertNull(core.javaClass.getDeclaredField("selectedVideoBitrate").apply { isAccessible = true }.get(core))
        }

    private fun checkRenderedRendition(mediaFormat: AndroidMediaFormat) =
        withCore(coreSource = source().copy(format = mediaFormat)) { core, player, events ->
            val item = MediaItem.Builder().setMediaId("test").build()
            `when`(player.currentMediaItem).thenReturn(item)
            val low = tracks("low", 350000).groups.single().getTrackFormat(0)
            val high = low.buildUpon().setId("high").setAverageBitrate(700000).build()
            fun adaptive(first: Format, second: Format) = Tracks(listOf(Tracks.Group(
                TrackGroup("video", first, second), true, intArrayOf(C.FORMAT_HANDLED, C.FORMAT_HANDLED),
                booleanArrayOf(true, true))))
            fun checkOutput(format: Format) {
                val current = events.lastSnapshot().videoTracks
                assertEquals(2, current.size)
                assertEquals(format.id, current.singleOrNull { it.isSelected }?.id)
                assertEquals(format.bitrate, core.javaClass.getDeclaredField("selectedVideoBitrate")
                    .apply { isAccessible = true }.get(core))
            }
            val timeline = mock(Timeline::class.java)
            `when`(timeline.isEmpty).thenReturn(false)
            for (index in 0..1) {
                `when`(timeline.getUidOfPeriod(index)).thenReturn("p$index")
                `when`(timeline.getIndexOfPeriod("p$index")).thenReturn(index)
            }
            `when`(player.currentTimeline).thenReturn(timeline)
            core.onTracksChanged(event(), adaptive(low, high))
            assertEquals(2, events.lastSnapshot().videoTracks.count { it.isSelected })
            core.outputFrame(high)
            checkOutput(high)
            // The input can already refer to the next segment before its first frame.
            `when`(player.videoFormat).thenReturn(low)
            core.onTracksChanged(event(), adaptive(high, low))
            checkOutput(high)
            core.outputFrame(low)
            checkOutput(low)
            core.outputFrame(high)
            checkOutput(high)
            core.outputFrame(low, period = "p1")
            checkOutput(high)
            `when`(player.currentPeriodIndex).thenReturn(1)
            core.onTracksChanged(event(), adaptive(high, low))
            checkOutput(low)
            core.outputFrame(high, period = "p0")
            checkOutput(low)
            core.outputObserver.reset()
            assertEquals(2, events.lastSnapshot().videoTracks.count { it.isSelected })
            assertNull(core.snapshotRestorePoint().videoSelection.quality)
        }

    @Test fun `paused progressive Mi TV seeks release the HEVC VP9 and AV1 tunnels before seeking`() {
        for (codec in listOf("OMX.MS.HEVC.Decoder", "OMX.MS.VP9.Decoder", "OMX.MS.AV1.Decoder")) withCore { core, player, _ ->
            core.field("active", true)
            core.field("useMiTvPlatformRate", true)
            core.field("tunnelingEnabled", true)
            val selector = core.javaClass.getDeclaredField("trackSelector").apply { isAccessible = true }
                .get(core) as YlFixedVideoTrackSelector
            val builder = selector.buildUponParameters()
            `when`(player.isCurrentMediaItemSeekable).thenReturn(true)
            core.field("decoderName", "$codec.secure")
            core.seekTo(1_000L)
            core.field("decoderName", codec)
            `when`(player.playWhenReady).thenReturn(true)
            core.seekTo(1_250L)
            verify(builder, never()).setTunnelingEnabled(false)
            `when`(player.playWhenReady).thenReturn(false)
            core.seekTo(2_000L)
            val order = inOrder(builder, player)
            order.verify(builder).setTunnelingEnabled(false)
            order.verify(player).seekTo(2_000L)
            verify(player, never()).play()
        }
    }

    @Test fun `only paused progressive Mi TV AVC leaves tunneling before a real seek`() = withCore { core, player, _ ->
        core.field("active", true)
        core.field("nativePresentation", true)
        core.field("tunnelingEnabled", true)
        core.field("useMiTvPlatformRate", true)
        val selector = core.javaClass.getDeclaredField("trackSelector").apply { isAccessible = true }
            .get(core) as YlFixedVideoTrackSelector
        val builder = selector.buildUponParameters()
        `when`(player.isCurrentMediaItemSeekable).thenReturn(true)
        `when`(player.currentPosition).thenReturn(3_000L)
        core.field("decoderName", "OMX.MS.AVC.Decoder")
        `when`(player.playWhenReady).thenReturn(true)
        core.seekTo(500L)
        `when`(player.playWhenReady).thenReturn(false)
        core.seekTo(3_000L)
        core.field("useMiTvPlatformRate", false)
        core.seekTo(500L)
        core.field("useMiTvPlatformRate", true)
        core.field("decoderName", "OMX.other.AVC.Decoder")
        core.seekTo(500L)
        core.field("decoderName", "OMX.MS.AVC.Decoder")
        `when`(player.isCurrentMediaItemLive).thenReturn(true)
        core.seekTo(500L)
        verify(builder, never()).setTunnelingEnabled(false)
        `when`(player.isCurrentMediaItemLive).thenReturn(false)
        core.seekTo(2_000L)
        core.seekTo(1_250L)
        val order = inOrder(builder, player)
        order.verify(builder).setTunnelingEnabled(false)
        order.verify(player).seekTo(2_000L)
        order.verify(player).seekTo(1_250L)
        verify(builder, times(1)).setTunnelingEnabled(false)
        verify(player, never()).play()
    }

    @Test fun `seeking out of EOF cannot republish completion during synchronous Period track changes`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.DASH)) { core, player, events ->
            core.javaClass.getDeclaredField("active").apply { isAccessible = true }.setBoolean(core, true)
            val item = MediaItem.Builder().setMediaId("test").build()
            `when`(player.currentMediaItem).thenReturn(item)
            `when`(player.duration).thenReturn(9000L)
            `when`(player.currentPosition).thenReturn(9000L)
            `when`(player.playbackState).thenReturn(Player.STATE_ENDED)
            core.onPlaybackStateChanged(event(), Player.STATE_ENDED)
            core.seekTo(9000L)
            verify(player, never()).seekTo(9000L)
            core.emitState()
            assertEquals(AndroidPlaybackStatus.COMPLETED, events.lastSnapshot().status)

            doAnswer {
                `when`(player.currentPosition).thenReturn(500L)
                `when`(player.playbackState).thenReturn(Player.STATE_BUFFERING)
                core.onTracksChanged(event(), Tracks.EMPTY)
                null
            }.`when`(player).seekTo(500L)
            events.clear()
            core.seekTo(500L)
            assertEquals(500L, events.lastSnapshot().timeline.positionMs)
            assertEquals(AndroidPlaybackStatus.BUFFERING, events.lastSnapshot().status)
            verify(player, never()).play()
        }

    @Test fun `finite DASH public clock cannot run beyond programme while AudioTrack drains`() = withCore(coreSource = source().copy(format = AndroidMediaFormat.DASH)) { core, player, events ->
        core.javaClass.getDeclaredField("active").apply { isAccessible = true }.setBoolean(core, true)
        `when`(player.duration).thenReturn(3500)
        `when`(player.currentPosition).thenReturn(3571)
        `when`(player.bufferedPosition).thenReturn(3600)
        core.emitState()
        val timeline = events.lastSnapshot().timeline
        assertEquals(3500, timeline.durationMs)
        assertEquals(3500, timeline.positionMs)
        assertEquals(3500, timeline.bufferedPositionMs)
        // Do not rewrite Media3's native clock or turn this into output timing evidence.
        assertEquals(3571, player.currentPosition)
    }

    @Test fun `actual renderer reset hides old picture before a new output can publish`() = withCore(coreSource = source().copy(format = AndroidMediaFormat.DASH)) { core, _, events ->
        core.outputFrame(Format.Builder().setWidth(320).setHeight(180).build())
        assertNotNull(events.lastSnapshot().geometry)
        core.outputObserver.reset()
        core.emitState()
        assertNull(events.lastSnapshot().geometry)
    }

    @Test fun `DASH output coverage follows actual format and half open period clock`() = withCore { core, player, events ->
        val timeline = mock(Timeline::class.java)
        `when`(timeline.isEmpty).thenReturn(false)
        `when`(timeline.getIndexOfPeriod("p0")).thenReturn(0)
        val period = Timeline.Period()
        `when`(timeline.getPeriod(anyInt(), any(Timeline.Period::class.java))).thenReturn(period)
        `when`(player.currentTimeline).thenReturn(timeline)
        val coverage = YlDashVideoCoverage.merge(listOf(
            YlDashVideoCoverage.Range(YlDashTime.of(1, 2), YlDashTime.of(1)),
            YlDashVideoCoverage.Range(YlDashTime.of(2), YlDashTime.of(3))), YlDashTime.of(4))
        val format = Format.Builder().setWidth(320).setHeight(180).setMetadata(Metadata(coverage, coverage)).build()
        core.outputFrame(format)
        for ((ms, visible) in listOf(0L to false, 499L to false, 500L to true, 999L to true,
            1000L to false, 1999L to false, 2000L to true, 3000L to false)) {
            `when`(player.currentPosition).thenReturn(ms)
            core.emitState()
            assertEquals(visible, events.lastSnapshot().geometry != null, "position=$ms")
        }
        // Reading-ahead/input format cannot overwrite the accepted output coverage.
        val input = format.buildUpon().setMetadata(null).build()
        `when`(player.videoFormat).thenReturn(input)
        core.emitState()
        assertNull(events.lastSnapshot().geometry)
    }

    @Test fun `output generations fence queued frames and deduplicate without losing reset recovery`() {
        val queued = mutableListOf<() -> Unit>()
        val received = mutableListOf<Pair<Any?, AndroidVideoGeometryMessage?>>()
        val observer = YlVideoOutputObserver(queued::add) { uid, frame -> received.add(uid to frame?.geometry) }
        val format = Format.Builder().setWidth(1280).setHeight(720).build()
        // Nonzero renderer clock and submillisecond difference: exact integer stream keys,
        // not division of presentation timestamps or matching track IDs/format dimensions.
        val offset = 1_000_000_001L
        observer.stream(offset + 7, offset, "p0")
        observer.stream(offset + 4_000_008, offset + 4_000_001, "p1")
        observer.outputFormat(format, null)
        repeat(120) { observer.rendered(offset + 7, offset) }
        assertEquals(1, queued.size)
        queued.removeAt(0)()
        assertEquals("p0", received.single().first)
        observer.rendered(offset + 4_000_008, offset + 4_000_001)
        observer.reset(offset + 7, offset, "p0") // genuine seek, prior queued p1 must not publish
        queued.toList().forEach { it() }; queued.clear()
        assertEquals(listOf("p0", null), received.map { it.first })
        observer.rendered(offset + 4_000_008, offset + 4_000_001)
        assertTrue(queued.isEmpty())
        observer.rendered(offset + 7, offset) // same geometry is republished after actual reset
        queued.removeAt(0)()
        assertEquals("p0", received.last().first)
        observer.outputFormat(format.buildUpon().setWidth(640).setHeight(360).build(), null)
        observer.rendered(offset + 7, offset)
        observer.invalidate() // stop/new source before worker receives changed output
        queued.removeAt(0)()
        assertEquals(1280.0, received.last().second!!.encodedSize.width)
    }

    @Test fun `prewarmed streams publish their own geometry only after surface transfer`() {
        val queued = mutableListOf<() -> Unit>()
        val received = mutableListOf<Pair<Any?, YlRenderedVideo?>>()
        val primary = YlVideoOutputObserver(queued::add) { uid, frame -> received.add(uid to frame) }
        val next = primary.forPrewarming()
        fun drain() { queued.forEach { it() }; queued.clear() }
        val firstFormat = Format.Builder().setWidth(320).setHeight(180).build()
        primary.stream(0, 0, "p0")
        primary.outputFormat(firstFormat, null)
        primary.rendered(0, 0, "avc")
        next.reset(1, 1, "p1")
        next.outputFormat(firstFormat.buildUpon().setWidth(640).setHeight(360).build(), null)
        next.rendered(1, 1, "hevc")
        drain()
        assertEquals(listOf("p0"), received.map { it.first })
        primary.reset(0, 0, "p0")
        next.takeOutput()
        primary.reset()
        next.rendered(1, 1, "hevc")
        drain()
        assertEquals(listOf("p0", "p1"), received.map { it.first })
        assertEquals(640.0, received.last().second!!.geometry.encodedSize.width)
        assertEquals(listOf("avc", "hevc"), received.map { it.second?.decoder })
        next.rendered(1, 1, "replacement")
        drain()
        assertEquals("replacement", received.last().second?.decoder)
        next.reset(1, 1, "p1")
        next.rendered(1, 1, "hevc")
        primary.invalidate()
        drain()
        assertEquals(3, received.size)
    }

    @Test fun `core preserves fixed and catalog across transient emptiness then publishes PD01 and sticky reason`() = withCore { core, player, events ->
        val item = MediaItem.Builder().setMediaId("test").build()
        `when`(player.currentMediaItem).thenReturn(item)
        val first = tracks("high")
        `when`(player.currentTracks).thenReturn(first)
        core.onTracksChanged(event(), first)
        core.selectVideoTrack("high")
        val saved = core.snapshotRestorePoint()
        assertEquals("high", saved.videoSelection.fixedTrackId)
        core.onTracksChanged(event(), Tracks.EMPTY)
        `when`(player.currentTracks).thenReturn(Tracks.EMPTY)
        assertEquals("high", events.lastSnapshot().videoSelection.fixedTrackId)
        assertEquals("high", events.lastSnapshot().videoTracks.single().id)
        assertFailsWith<YlBoundaryException> { core.selectVideoTrack("high") }
        val next = tracks("low", 200000)
        `when`(player.currentTracks).thenReturn(next)
        core.onTracksChanged(event(), next)
        assertNull(events.lastSnapshot().videoSelection.fixedTrackId)
        assertEquals("trackUnavailable", events.lastSnapshot().videoSelection.reason)
        core.emitState()
        assertEquals("trackUnavailable", events.lastSnapshot().videoSelection.reason)
        assertEquals("high", saved.videoSelection.fixedTrackId)
        core.stop()
        assertEquals("initial", events.lastSnapshot().videoSelection.reason)
        assertTrue(events.lastSnapshot().videoTracks.isEmpty())
    }

    @Test fun `lookahead and delayed prior Period callbacks cannot release fixed mode and stop fences old callbacks`() = withCore { core, player, events ->
        val item = MediaItem.Builder().setMediaId("test").build()
        `when`(player.currentMediaItem).thenReturn(item)
        val first = tracks("high")
        `when`(player.currentTracks).thenReturn(first)
        core.onTracksChanged(event(), first); core.selectVideoTrack("high")
        val current = androidx.media3.exoplayer.source.MediaSource.MediaPeriodId("current")
        val future = androidx.media3.exoplayer.source.MediaSource.MediaPeriodId("future")
        val lookahead = AnalyticsListener.EventTime(0, Timeline.EMPTY, 0, future, 0, Timeline.EMPTY, 0, current, 0, 0)
        core.onTracksChanged(lookahead, tracks("low", 200000))
        assertEquals("high", events.lastSnapshot().videoSelection.fixedTrackId)
        val timeline = mock(Timeline::class.java)
        `when`(timeline.isEmpty).thenReturn(false)
        `when`(timeline.getUidOfPeriod(0)).thenReturn("current")
        `when`(player.currentTimeline).thenReturn(timeline)
        val prior = androidx.media3.exoplayer.source.MediaSource.MediaPeriodId("prior")
        val delayed = AnalyticsListener.EventTime(0, Timeline.EMPTY, 0, prior, 0, Timeline.EMPTY, 0, prior, 0, 0)
        core.onTracksChanged(delayed, tracks("old-low", 200000))
        assertEquals("high", events.lastSnapshot().videoSelection.fixedTrackId)
        core.stop()
        core.onTracksChanged(event(), first)
        assertEquals("initial", events.lastSnapshot().videoSelection.reason)
        assertTrue(events.lastSnapshot().videoTracks.isEmpty())
    }

    @Test fun `restore carries semantic fixed intent and rebinds recreated tracks before publication`() = withCore { core, player, events ->
        val item = MediaItem.Builder().setMediaId("test").build()
        `when`(player.currentMediaItem).thenReturn(item)
        val first = tracks("high")
        `when`(player.currentTracks).thenReturn(first)
        core.onTracksChanged(event(), first); core.selectVideoTrack("high")
        val saved = core.snapshotRestorePoint()
        core.restore(saved)
        val recreated = tracks("new-high")
        `when`(player.currentTracks).thenReturn(recreated)
        core.onTracksChanged(event(), recreated)
        assertEquals("new-high", events.lastSnapshot().videoSelection.fixedTrackId)
        assertEquals("user", events.lastSnapshot().videoSelection.reason)
        assertEquals("new-high", events.lastSnapshot().videoTracks.single().id)
        assertEquals(saved.videoSelection.quality, core.snapshotRestorePoint().videoSelection.quality)
    }

    @Test fun `fixed cap conflict leaves policy and restore point unchanged and health cannot downgrade`() = withCore { core, player, events ->
        val item = MediaItem.Builder().setMediaId("test").build()
        `when`(player.currentMediaItem).thenReturn(item)
        val first = tracks("high")
        `when`(player.currentTracks).thenReturn(first)
        core.onTracksChanged(event(), first)
        core.setVideoConstraints(AndroidVideoConstraintsMessage(maxWidth = 1920))
        core.selectVideoTrack("high")
        assertFailsWith<YlBoundaryException> { core.setVideoConstraints(AndroidVideoConstraintsMessage(maxWidth = 640)) }
        assertEquals(1920L, core.snapshotRestorePoint().maxWidth)
        core.field("selectedVideoBitrate", 900000)
        core.field("availableVideoBitrates", listOf(900000, 200000))
        val method = core.javaClass.getDeclaredMethod("applyRecoveryAction", YlRecoveryAction::class.java).apply { isAccessible = true }
        method.invoke(core, YlRecoveryAction.DowngradeOneStep)
        core.emitState()
        assertEquals("high", events.lastSnapshot().videoSelection.fixedTrackId)
        val ceiling = core.javaClass.getDeclaredField("adaptiveBitrateCeiling").apply { isAccessible = true }.get(core)
        assertNull(ceiling)
    }

    @Test fun `automatic caps must keep a decodable rendition and reject without changing the restore point`() =
        withCore { core, player, _ ->
            val high = tracks("high").groups.single().getTrackFormat(0)
            val low = high.buildUpon().setId("low").setWidth(640).setHeight(360).setAverageBitrate(300000).build()
            val ladder = Tracks(listOf(Tracks.Group(TrackGroup("video", low, high), true,
                intArrayOf(C.FORMAT_HANDLED, C.FORMAT_HANDLED), booleanArrayOf(false, true))))
            `when`(player.currentTracks).thenReturn(ladder)
            core.setVideoConstraints(AndroidVideoConstraintsMessage(640, 360, 300000))
            val before = core.snapshotRestorePoint()
            for (cap in listOf(AndroidVideoConstraintsMessage(maxWidth = 639),
                AndroidVideoConstraintsMessage(maxHeight = 359), AndroidVideoConstraintsMessage(maxBitrate = 299999))) {
                val error = assertFailsWith<YlBoundaryException> { core.setVideoConstraints(cap) }
                assertEquals(YlFailureKind.POLICY_UNSUPPORTED, error.kind)
                assertEquals(before, core.snapshotRestorePoint())
            }
            assertFailsWith<YlBoundaryException> { core.selectVideoTrack("high") }
            core.selectVideoTrack("low")
            core.selectVideoTrack(null)
            core.setVideoConstraints(AndroidVideoConstraintsMessage())
            core.selectVideoTrack("high")
        }

    @Test fun `automatic caps require one supported track satisfying every limit together`() =
        withCore { core, player, _ ->
            val high = tracks("high", 200000).groups.single().getTrackFormat(0)
            val low = high.buildUpon().setId("low").setWidth(640).setHeight(360).setAverageBitrate(500000).build()
            val blocked = low.buildUpon().setId("blocked").setAverageBitrate(180000).build()
            val ladder = Tracks(listOf(Tracks.Group(TrackGroup("video", low, high, blocked), true,
                intArrayOf(C.FORMAT_HANDLED, C.FORMAT_HANDLED, C.FORMAT_EXCEEDS_CAPABILITIES),
                booleanArrayOf(true, true, false))))
            `when`(player.currentTracks).thenReturn(ladder)
            val cap = AndroidVideoConstraintsMessage(maxWidth = 640, maxBitrate = 300000)
            assertFailsWith<YlBoundaryException> { core.setVideoConstraints(cap) }
            core.field("memoryBitrateCeiling", 300000)
            assertFailsWith<YlBoundaryException> { core.setVideoConstraints(AndroidVideoConstraintsMessage(maxWidth = 640)) }
            core.setVideoConstraints(AndroidVideoConstraintsMessage(maxBitrate = 200000))
        }

    @Test fun `incompatible DASH family cannot satisfy an automatic cap`() =
        withCore(coreSource = source().copy(format = AndroidMediaFormat.DASH)) { core, player, _ ->
            val high = tracks("high").groups.single().getTrackFormat(0)
            val pq = high.buildUpon().setId("pq").setWidth(640).setHeight(360)
                .setColorInfo(ColorInfo.Builder().setColorTransfer(C.COLOR_TRANSFER_ST2084).build()).build()
            val ladder = Tracks(listOf(Tracks.Group(TrackGroup("video", high, pq), true,
                intArrayOf(C.FORMAT_HANDLED, C.FORMAT_HANDLED), booleanArrayOf(true, false))))
            `when`(player.currentTracks).thenReturn(ladder)
            core.field("dashVideoFamily", YlDashVideoFamilyPolicy(YlDashVideoFamily(null, C.COLOR_TRANSFER_SDR)))
            assertFailsWith<YlBoundaryException> { core.setVideoConstraints(AndroidVideoConstraintsMessage(maxWidth = 640)) }
        }

    @Test fun `automatic caps preserve audio only and temporarily empty catalogs`() = withCore { core, player, _ ->
        val audio = Format.Builder().setSampleMimeType("audio/mp4a-latm").build()
        val audioOnly = Tracks(listOf(Tracks.Group(TrackGroup("audio", audio), false,
            intArrayOf(C.FORMAT_HANDLED), booleanArrayOf(true))))
        for (catalog in listOf(Tracks.EMPTY, audioOnly)) {
            `when`(player.currentTracks).thenReturn(catalog)
            core.setVideoConstraints(AndroidVideoConstraintsMessage(maxHeight = 360))
            assertEquals(360L, core.snapshotRestorePoint().maxHeight)
        }
    }
}
