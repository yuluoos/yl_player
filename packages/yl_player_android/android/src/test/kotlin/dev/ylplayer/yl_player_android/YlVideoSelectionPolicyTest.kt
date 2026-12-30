package dev.ylplayer.yl_player_android

import androidx.media3.common.*
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import dev.ylplayer.yl_player_android.pigeon.AndroidStreamIntent
import androidx.media3.exoplayer.LoadControl
import androidx.media3.exoplayer.analytics.PlayerId
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import androidx.media3.exoplayer.source.chunk.MediaChunkIterator
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import org.mockito.Mockito.*
import androidx.media3.exoplayer.trackselection.ExoTrackSelection
import androidx.media3.exoplayer.trackselection.MappingTrackSelector
import androidx.media3.exoplayer.source.TrackGroupArray
import androidx.media3.exoplayer.source.chunk.MediaChunk
import kotlin.test.*

class YlVideoSelectionPolicyTest {
    private val caps = AndroidQualityConstraint()
    private val envelope = YlVideoEnvelope(1920, 1080, 60.0)
    private fun format(id: String, bitrate: Int = 900000, codec: String = "avc1.64001f") = Format.Builder()
        .setId(id).setSampleMimeType("video/avc").setCodecs(codec).setWidth(1280).setHeight(720)
        .setAverageBitrate(bitrate).setFrameRate(30f).build()
    private fun tracks(vararg formats: Format, supported: Int = C.FORMAT_HANDLED) = Tracks(listOf(
        Tracks.Group(TrackGroup("period-group", *formats), true, IntArray(formats.size) { supported }, BooleanArray(formats.size))))
    private fun android(action: () -> Unit) {
        mockStatic(android.text.TextUtils::class.java) { invocation ->
            if (invocation.method.name == "isEmpty") (invocation.arguments[0] as? CharSequence).isNullOrEmpty() else invocation.callRealMethod()
        }.use {
            mockConstruction(android.util.SparseArray::class.java).use {
                mockConstruction(android.util.SparseBooleanArray::class.java) { value, _ ->
                    `when`(value.clone()).thenReturn(value)
                }.use {
                    mockStatic(android.util.Pair::class.java).use { pairs ->
                        pairs.`when`<android.util.Pair<Any?, Any?>> { android.util.Pair.create<Any?, Any?>(any(), any()) }.thenAnswer { invocation ->
                            mock(android.util.Pair::class.java).also { pair ->
                                android.util.Pair::class.java.getField("first").set(pair, invocation.getArgument<Any?>(0))
                                android.util.Pair::class.java.getField("second").set(pair, invocation.getArgument<Any?>(1))
                            }
                        }
                        mockStatic(android.os.SystemClock::class.java).use { action() }
                    }
                }
            }
        }
    }

    @Test fun `TV upgrade confirmation rejects spikes stale estimates and repeated evaluations`() {
        var now = 0L
        val window = YlUpgradeWindow { now }
        fun at(ms: Long, enough: Boolean = true): Boolean {
            now = ms
            return window.allows(enough)
        }
        assertFalse(at(0))
        assertFalse(at(750))
        assertFalse(at(800, false))
        assertFalse(at(900))
        assertFalse(at(3_000))
        repeat(4) { assertFalse(at(3_000)) }
        assertFalse(at(4_800))
        assertFalse(at(5_799))
        assertTrue(at(5_800))
        window.reset()
        assertFalse(at(5_900))
    }

    @Test fun `TV upgrade confirmation preserves initial choice downshift and exclusion`() = android {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val group = TrackGroup("video", format("low", 350_000), format("high", 700_000))
        val video = ylAdaptiveFactory(5_000, true).createTrackSelections(
            arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter, MediaPeriodId("first"), Timeline.EMPTY,
        ).single() as YlPeriodVideo
        var now = 0L
        video.upgradeWindow = YlUpgradeWindow { now }
        fun choose(time: Long, bps: Long = 2_000_000): String? {
            now = time
            `when`(meter.bitrateEstimate).thenReturn(bps)
            video.updateSelectedTrack(0, 6_000_000, C.TIME_UNSET, emptyList(), emptyArray())
            return video.selectedFormat.id
        }
        assertEquals("high", choose(0))
        assertEquals("low", choose(1_000, 200_000))
        assertEquals("low", choose(1_100))
        assertEquals("low", choose(2_100))
        video.onDiscontinuity()
        assertEquals("low", choose(3_100))
        assertEquals("low", choose(4_100))
        assertEquals("high", choose(5_100))
        assertEquals("low", choose(6_100, 200_000))
        assertTrue(video.excludeTrack(1, 1_000))
        assertEquals("high", choose(6_200, 200_000))
    }

    @Test fun `TV upgrade confirmation crosses only matching consecutive DASH periods`() = android {
        checkPeriodWindow(highTier = false)
    }

    @Test fun `TV high tier cannot renew marginal delivery at a matching DASH boundary`() = android {
        checkPeriodWindow(highTier = true)
    }

    private fun checkPeriodWindow(highTier: Boolean) {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val timeline = mock(Timeline::class.java)
        `when`(timeline.windowCount).thenReturn(1)
        `when`(timeline.getIndexOfPeriod("first")).thenReturn(0)
        `when`(timeline.getIndexOfPeriod("second")).thenReturn(1)
        `when`(timeline.getPeriod(anyInt(), any(Timeline.Period::class.java), eq(false))).thenAnswer {
            it.arguments[1] as Timeline.Period
        }
        `when`(timeline.getWindow(eq(0), any(Timeline.Window::class.java), eq(0L))).thenAnswer {
            it.arguments[1] as Timeline.Window
        }
        fun checkBoundary(same: Boolean, sequence: Long, expected: Boolean) {
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, 4_000_000),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true)
            fun period(name: String, seq: Long, high: Int): YlPeriodVideo {
                val group = TrackGroup(name, format("low", 350_000), format("high", high))
                val id = MediaPeriodId(name, seq)
                val video = ylAdaptiveFactory(5_000, true).createTrackSelections(
                    arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter, id, timeline,
                ).single() as YlPeriodVideo
                val p = LoadControl.Parameters(PlayerId.UNSET, timeline, id, -6_000_000, 6_000_000,
                    1f, true, false, C.TIME_UNSET, C.TIME_UNSET)
                control.onTracksSelected(p, TrackGroupArray.EMPTY, arrayOf(video))
                return video
            }
            val first = period("first", 1, 700_000)
            `when`(meter.bitrateEstimate).thenReturn(if (highTier) 2_000_000L else 200_000L)
            first.updateSelectedTrack(0, 0, C.TIME_UNSET, emptyList(), emptyArray())
            assertEquals(if (highTier) "high" else "low", first.selectedFormat.id)
            if (highTier) assertTrue(assertNotNull(first.upgradeWindow).allowDip(false, true))
            val next = period("second", sequence, if (same) 700_000 else 800_000)
            assertNotNull(next.upgradeWindow)
            assertEquals(expected, first.upgradeWindow === next.upgradeWindow)
            if (highTier && expected) {
                val window = assertNotNull(next.upgradeWindow)
                assertFalse(window.allowDip(false, true))
                assertFalse(window.allowDip(false, false))
                assertFalse(window.allowDip(false, true))
                assertFalse(window.allowDip(true, false))
                assertTrue(window.allowDip(false, true))
            }
        }
        checkBoundary(true, 1, true)
        checkBoundary(false, 1, false)
        checkBoundary(true, 2, false)
    }

    @Test fun `TV upgrade confirmation bridges one marginal DASH chunk only with sufficient cover`() = android {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val high = format("high", 700_000)
        val group = TrackGroup("video", format("low", 350_000), high)
        val source = mock(DataSource::class.java)
        val spec = mock(DataSpec::class.java)
        fun run(dash: Boolean = true, rate: Long = 460_000, duration: Long = 1_000_000,
            buffer: Long = 6_000_000): List<String?> {
            val video = ylAdaptiveFactory(5_000, true).createTrackSelections(
                arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter, MediaPeriodId("first"), Timeline.EMPTY,
            ).single() as YlPeriodVideo
            video.upgradeWindow = YlUpgradeWindow(dash) { 0L }
            `when`(meter.bitrateEstimate).thenReturn(2_000_000L)
            video.updateSelectedTrack(0, 0, C.TIME_UNSET, emptyList(), emptyArray())
            `when`(meter.bitrateEstimate).thenReturn(rate)
            return List(2) { i ->
                val start = duration * i
                val chunk = object : MediaChunk(source, spec, high, C.SELECTION_REASON_INITIAL, null,
                    start, start + duration, i.toLong(), null) {
                    override fun isLoadCompleted() = true
                    override fun load() = Unit
                    override fun cancelLoad() = Unit
                }
                video.updateSelectedTrack(start + duration - buffer, buffer, C.TIME_UNSET, listOf(chunk), emptyArray())
                video.selectedFormat.id
            }
        }
        assertEquals(listOf("high", "low"), run())
        assertEquals("low", run(dash = false).first())
        assertEquals("low", run(rate = 250_000).first())
        assertEquals("low", run(duration = 1_100_000).first())
        assertEquals("low", run(buffer = 4_999_999).first())
    }

    @Test fun hlsOutageKeepsReserveUntilTheLowestTierFits() = android {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val low = format("low", 414_000)
        val group = TrackGroup("video", low, format("high", 764_000))
        val video = ylAdaptiveFactory(5_000, true).createTrackSelections(
            arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter, MediaPeriodId("hls"), Timeline.EMPTY,
        ).single() as YlPeriodVideo
        var now = 0L
        val window = YlUpgradeWindow { now }
        video.upgradeWindow = window
        `when`(meter.bitrateEstimate).thenReturn(480_000L)
        video.updateSelectedTrack(0, 0, C.TIME_UNSET, emptyList(), emptyArray())
        val source = mock(DataSource::class.java)
        val spec = mock(DataSpec::class.java)
        fun decide(second: Long, bps: Long, defer: Boolean = true): String? {
            now = second * 1_000
            val end = (second + 10) * 1_000_000
            val last = object : MediaChunk(source, spec, low, C.SELECTION_REASON_ADAPTIVE, null,
                end - 1_000_000, end, second, null) {
                override fun isLoadCompleted() = true
                override fun load() = Unit
                override fun cancelLoad() = Unit
            }
            `when`(meter.bitrateEstimate).thenReturn(bps)
            window.deferHlsUpgrade = defer
            video.updateSelectedTrack(end - 10_000_000, 9_000_000, C.TIME_UNSET, listOf(last), emptyArray())
            window.deferHlsUpgrade = false
            return video.selectedFormat.id
        }
        fun pace(second: Long) = window.paceHls(second * 1_000_000, 10_000, 5_000, false)
        // Media3's discounted budget is below the floor even though the raw rate is above it.
        assertEquals("low", decide(6, 480_000))
        assertFalse(pace(6))
        assertEquals("low", decide(7, 900_000))
        assertTrue(pace(7))
        assertEquals("low", decide(8, 480_000))
        assertFalse(pace(8))
        // A direct jump to high must not insert a four-second idle gap in confirmation.
        assertEquals("low", decide(9, 2_000_000))
        assertFalse(pace(9))
        assertEquals("low", decide(10, 2_000_000))
        assertEquals("high", decide(11, 2_000_000, defer = false))
    }

    @Test fun hlsRecoveryBridgesOnlyOneCoveredMarginalChunk() = android {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val high = format("high", 764_000)
        val group = TrackGroup("video", format("low", 414_000), high)
        val source = mock(DataSource::class.java)
        val spec = mock(DataSpec::class.java)
        fun run(rate: Long = 448_000, buffer: Long = 5_600_000, reset: Boolean = false): List<String?> {
            val video = ylAdaptiveFactory(5_000, true).createTrackSelections(
                arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter, MediaPeriodId("hls"), Timeline.EMPTY,
            ).single() as YlPeriodVideo
            val window = YlUpgradeWindow { 0L }
            video.upgradeWindow = window
            window.deferHlsUpgrade = true
            window.observeHlsTail(16_000_000)
            window.deferHlsUpgrade = false
            assertTrue(window.paceHls(6_000_000, 10_000, 5_000, false))
            `when`(meter.bitrateEstimate).thenReturn(2_000_000L)
            video.updateSelectedTrack(0, 0, C.TIME_UNSET, emptyList(), emptyArray())
            assertTrue(window.recoveredHls)
            if (reset) video.onDiscontinuity()
            `when`(meter.bitrateEstimate).thenReturn(rate)
            return List(2) { i ->
                val start = (27 + i) * 1_000_000L
                val chunk = object : MediaChunk(source, spec, high, C.SELECTION_REASON_ADAPTIVE, null,
                    start, start + 1_000_000, i.toLong(), null) {
                    override fun isLoadCompleted() = true
                    override fun load() = Unit
                    override fun cancelLoad() = Unit
                }
                // Non-independent HLS discounts the completed last chunk.
                video.updateSelectedTrack(start - buffer, buffer, C.TIME_UNSET, listOf(chunk), emptyArray())
                video.selectedFormat.id
            }
        }
        assertEquals(listOf("high", "low"), run())
        assertEquals("low", run(rate = 350_000).first())
        assertEquals("low", run(buffer = 4_999_999).first())
        assertEquals("low", run(reset = true).first())
    }

    @Test fun dashInitAndFirstMediaShareOneMarginalDecision() = android {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val high = format("high", 700_000)
        val group = TrackGroup("next", format("low", 350_000), high)
        val source = mock(DataSource::class.java)
        val spec = mock(DataSpec::class.java)
        fun run(rate: Long = 460_000, buffer: Long = 6_700_000): List<String?> {
            val video = ylAdaptiveFactory(5_000, true).createTrackSelections(
                arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter, MediaPeriodId("next"), Timeline.EMPTY,
            ).single() as YlPeriodVideo
            video.upgradeWindow = YlUpgradeWindow(dash = true) { 0L }
            video.precedingQuality = YlVideoSelectionPolicy.renditionIdentity(high)
            fun firstChunk(bufferUs: Long, bandwidth: Long): String? {
                `when`(meter.bitrateEstimate).thenReturn(bandwidth)
                val chunks = Array(2) {
                    mock(MediaChunkIterator::class.java).also {
                        `when`(it.next()).thenReturn(true)
                        `when`(it.chunkStartTimeUs).thenReturn(0L)
                        `when`(it.chunkEndTimeUs).thenReturn(1_000_000L)
                    }
                }
                video.updateSelectedTrack(-bufferUs, bufferUs, C.TIME_UNSET, emptyList(), chunks)
                return video.selectedFormat.id
            }
            val init = firstChunk(6_750_000, 460_000)
            val media = firstChunk(buffer, rate)
            val first = object : MediaChunk(source, spec, high, C.SELECTION_REASON_INITIAL, null,
                0, 1_000_000, 0, null) {
                override fun isLoadCompleted() = true
                override fun load() = Unit
                override fun cancelLoad() = Unit
            }
            video.updateSelectedTrack(-5_700_000, 6_700_000, C.TIME_UNSET, listOf(first), emptyArray())
            return listOf(init, media, video.selectedFormat.id)
        }
        assertEquals(listOf("high", "high", "low"), run())
        assertEquals("low", run(rate = 250_000)[1])
        assertEquals("low", run(buffer = 4_999_999)[1])
    }

    @Test fun `adjacent static periods can retain the same video on short buffered lookahead only`() = android {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val timeline = mock(Timeline::class.java)
        `when`(timeline.windowCount).thenReturn(1)
        `when`(timeline.getIndexOfPeriod("first")).thenReturn(0)
        `when`(timeline.getIndexOfPeriod("second")).thenReturn(1)
        `when`(timeline.getIndexOfPeriod("third")).thenReturn(2)
        `when`(timeline.getPeriod(anyInt(), any(Timeline.Period::class.java), eq(false))).thenAnswer {
            it.arguments[1] as Timeline.Period
        }
        `when`(timeline.getWindow(eq(0), any(Timeline.Window::class.java), eq(0L))).thenAnswer {
            it.arguments[1] as Timeline.Window
        }
        fun run(next: String = "second", sequence: Long = 1, buffer: Long = 6_000_000,
            position: Long = -buffer, duration: Long = 1_000_000, rate: Long = 750_000,
            stop: Boolean = false, excluded: Boolean = false, highId: String = "high",
            previousRate: Long = 2_000_000, rebuffer: Boolean = false, speed: Float = 1f,
            firstStart: Long = 0, available: Boolean = true, paused: Boolean = false,
            changed: Boolean = false, duplicate: Boolean = false): String? {
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, 4_000_000),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY)
            fun choose(id: MediaPeriodId, high: String, pos: Long, queued: Long, bps: Long): ExoTrackSelection {
                val low = format("low", 350_000)
                val top = format(high, if (changed && queued > 0) 750_000 else 700_000)
                val group = when {
                    queued == 0L -> TrackGroup("video", low, top)
                    duplicate -> TrackGroup("video", top, low, format("alternate", 700_000))
                    else -> TrackGroup("video", top, low)
                }
                val selection = ylAdaptiveFactory(5_000, managedVod = true).createTrackSelections(
                    arrayOf(ExoTrackSelection.Definition(group, *IntArray(group.length) { it })), meter, id, timeline,
                ).single()!!
                val params = LoadControl.Parameters(PlayerId.UNSET, timeline, id, pos, queued, speed,
                    !paused, rebuffer, C.TIME_UNSET, C.TIME_UNSET)
                control.onTracksSelected(params, TrackGroupArray.EMPTY, arrayOf(selection))
                selection.onPlaybackSpeed(speed)
                if (excluded && queued > 0) assertTrue(selection.excludeTrack(selection.indexOf(top), 1_000))
                `when`(meter.bitrateEstimate).thenReturn(bps)
                val chunks = Array(group.length) {
                    mock(MediaChunkIterator::class.java).also {
                        `when`(it.next()).thenReturn(available)
                        `when`(it.chunkStartTimeUs).thenReturn(firstStart)
                        `when`(it.chunkEndTimeUs).thenReturn(firstStart + duration)
                    }
                }
                selection.updateSelectedTrack(pos, queued, C.TIME_UNSET, emptyList(), chunks)
                return selection
            }
            choose(MediaPeriodId("first", 1L), "high", 0, 0, previousRate)
            if (stop) control.onStopped(PlayerId.UNSET)
            return choose(MediaPeriodId(next, sequence), highId, position, buffer, rate).selectedFormat.id
        }
        assertEquals("high", run())
        assertEquals("low", run(next = "third"))
        assertEquals("low", run(sequence = 2))
        assertEquals("low", run(position = 0))
        assertEquals("low", run(buffer = 4_999_999, duration = 1_200_000))
        assertEquals("high", run(buffer = 3_496_401, rate = 784_000))
        assertEquals("high", run(buffer = 3_496_401, rate = 680_000))
        assertEquals("low", run(buffer = 3_496_401, rate = 550_000))
        assertEquals("high", run(buffer = 4_000_000, rate = 840_000))
        assertEquals("low", run(buffer = 4_000_000, rate = 840_000, changed = true))
        assertEquals("high", run(buffer = 2_900_000, rate = 740_000))
        assertEquals("high", run(buffer = 1_300_000, rate = 840_000))
        assertEquals("high", run(buffer = 1_300_000, rate = 750_000))
        assertEquals("low", run(buffer = 1_300_000, rate = 650_000))
        assertEquals("high", run(buffer = 1_200_000, rate = 840_000))
        assertEquals("low", run(buffer = 1_200_000, rate = 720_000))
        assertEquals("low", run(buffer = 990_000, rate = 990_000))
        assertEquals("low", run(buffer = 1_300_000, rate = 840_000, excluded = true))
        assertEquals("low", run(duration = 2_000_001))
        assertEquals("low", run(rate = 400_000))
        assertEquals("low", run(stop = true))
        assertEquals("low", run(excluded = true))
        // The network fixture reverses order and renames both representations on odd Periods.
        assertEquals("second-high", run(highId = "second-high"))
        assertEquals("low", run(changed = true))
        assertEquals("low", run(duplicate = true))
        assertEquals("low", run(previousRate = 400_000))
        assertEquals("low", run(rebuffer = true))
        assertEquals("low", run(paused = true))
        assertEquals("low", run(available = false))
        assertEquals("low", run(firstStart = 100_000))
        assertEquals("low", run(position = -5_000_000))
        assertEquals("low", run(speed = 1.25f))
        assertEquals("low", run(next = "first"))
    }

    @Test fun `accelerated TV lookahead budgets for refill only at startup and never pins a tier`() = android {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val group = TrackGroup("video", format("low", 350_000), format("high", 700_000))
        val timeline = mock(Timeline::class.java)
        `when`(timeline.windowCount).thenReturn(1)
        `when`(timeline.getIndexOfPeriod("next")).thenReturn(1)
        `when`(timeline.getWindow(eq(0), any(Timeline.Window::class.java), eq(0L))).thenAnswer {
            it.arguments[1] as Timeline.Window
        }
        val id = MediaPeriodId("next", 1L)
        fun choose(rate: Long = 2_000_000L, position: Long = -3_000_000L, start: Long = 4_000_000L,
            speed: Float = 1.25f, tv: Boolean = true, rebuffer: Boolean = false, exclude: Boolean = false): String? {
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, 4_000_000),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = tv)
            `when`(timeline.getPeriod(anyInt(), any(Timeline.Period::class.java), eq(false))).thenAnswer {
                (it.arguments[1] as Timeline.Period).apply { positionInWindowUs = start }
            }
            val selection = ylAdaptiveFactory(5_000, true).createTrackSelections(
                arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter, id, timeline,
            ).single()!!
            val buffered = (-position).coerceAtLeast(0L)
            val p = LoadControl.Parameters(PlayerId.UNSET, timeline, id, position, buffered, speed,
                true, rebuffer, C.TIME_UNSET, C.TIME_UNSET)
            control.onTracksSelected(p, TrackGroupArray.EMPTY, arrayOf(selection))
            selection.onPlaybackSpeed(speed)
            if (exclude) assertTrue(selection.excludeTrack(selection.indexOf(group.getFormat(0)), 1_000))
            `when`(meter.bitrateEstimate).thenReturn(rate)
            selection.updateSelectedTrack(position, buffered, C.TIME_UNSET, emptyList(), emptyArray())
            return selection.selectedFormat.id
        }
        assertEquals("low", choose())
        assertEquals("high", choose(rate = 4_000_000))
        assertEquals("high", choose(speed = 1f))
        assertEquals("high", choose(tv = false))
        assertEquals("high", choose(position = 0))
        assertEquals("high", choose(start = 13_000_000))
        assertEquals("low", choose(rate = 3_000_000))
        assertEquals("low", choose(start = 16_000_000, position = -14_000_000))
        assertEquals("high", choose(rebuffer = true))
        assertEquals("high", choose(exclude = true))
    }

    @Test fun `managed short VOD holds a funded video tier through a small dip but drops on real pressure`() = android {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val group = TrackGroup("video", format("low", 350_000), format("high", 700_000))
        val selection = ylAdaptiveFactory(5_000, managedVod = true).createTrackSelections(
            arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter,
            androidx.media3.exoplayer.source.MediaSource.MediaPeriodId("period"), Timeline.EMPTY,
        ).single()!!
        fun select(bps: Long, ms: Long = 5_000): String? {
            `when`(meter.bitrateEstimate).thenReturn(bps)
            selection.updateSelectedTrack(0, ms * 1_000, 30_000_000, emptyList(), emptyArray())
            return selection.selectedFormat.id
        }
        assertEquals("low", select(900_000)) // No boost on startup or upgrades.
        assertEquals("high", select(1_200_000))
        assertEquals("high", select(900_000))
        assertEquals("low", select(900_000, 3_000))
        assertEquals("low", select(900_000))
        assertEquals("high", select(1_200_000))
        assertEquals("low", select(600_000, 6_000))
        assertEquals("high", select(1_200_000))
        selection.onPlaybackSpeed(1.25f)
        assertEquals("low", select(1_100_000))
    }

    @Test fun `startup reserve budgets only speculative short video and respects real capacity and exclusions`() = android {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val high = format("high", 764_000)
        val group = TrackGroup("video", format("low", 414_000), high)
        val source = mock(DataSource::class.java)
        val spec = mock(DataSpec::class.java)
        fun pick(end: Long, rate: Long = 2_400_000, pos: Long = 750_000, exclude: Boolean = false,
            start: Long = 0L, speed: Float = 1f): String? {
            val selection = ylAdaptiveFactory(5_000, true).createTrackSelections(
                arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter, MediaPeriodId("first"), Timeline.EMPTY,
            ).single() as YlPeriodVideo
            selection.startupWindowUs = start
            selection.onPlaybackSpeed(speed)
            `when`(meter.bitrateEstimate).thenReturn(rate)
            selection.updateSelectedTrack(0, 0, C.TIME_UNSET, emptyList(), emptyArray())
            assertEquals("high", selection.selectedFormat.id)
            if (exclude) assertTrue(selection.excludeTrack(selection.indexOf(group.getFormat(0)), 1_000))
            val chunk = object : MediaChunk(source, spec, high, C.SELECTION_REASON_INITIAL, null,
                end - 1_000_000L, end, 0, null) {
                override fun isLoadCompleted() = true
                override fun load() = Unit
                override fun cancelLoad() = Unit
            }
            selection.updateSelectedTrack(pos, end - pos, C.TIME_UNSET, listOf(chunk), emptyArray())
            assertFalse(selection.onlyLowestRequested)
            return selection.selectedFormat.id
        }
        assertEquals("low", pick(4_000_000))
        assertEquals("low", pick(8_000_000, pos = 2_100_000))
        assertEquals("high", pick(3_000_000))
        assertEquals("high", pick(4_000_000, rate = 5_000_000))
        assertEquals("high", pick(4_000_000, exclude = true))
        assertEquals("high", pick(4_000_000, start = C.TIME_UNSET))
        assertEquals("high", pick(4_000_000, speed = 1.25f))
        assertEquals("high", pick(8_000_000, pos = 3_000_000))
    }

    @Test fun `startup reserve follows adjacent lookahead only and cannot relabel a mixed queue`() = android {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val group = TrackGroup("video", format("low", 350_000), format("high", 700_000))
        val timeline = mock(Timeline::class.java)
        `when`(timeline.windowCount).thenReturn(1)
        `when`(timeline.getIndexOfPeriod("first")).thenReturn(0)
        `when`(timeline.getIndexOfPeriod("next")).thenReturn(1)
        `when`(timeline.getWindow(eq(0), any(Timeline.Window::class.java), eq(0L))).thenAnswer {
            it.arguments[1] as Timeline.Window
        }
        `when`(timeline.getPeriod(anyInt(), any(Timeline.Period::class.java), eq(false))).thenAnswer {
            (it.arguments[1] as Timeline.Period).apply { positionInWindowUs = it.getArgument<Int>(0) * 4_000_000L }
        }
        fun choose(tv: Boolean, sequence: Long): YlPeriodVideo {
            val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, 4_000_000),
                adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = tv)
            fun period(id: MediaPeriodId, pos: Long): YlPeriodVideo {
                val selection = ylAdaptiveFactory(5_000, true).createTrackSelections(
                    arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter, id, timeline,
                ).single() as YlPeriodVideo
                control.onTracksSelected(LoadControl.Parameters(PlayerId.UNSET, timeline, id, pos, -pos,
                    1f, true, false, C.TIME_UNSET, C.TIME_UNSET), TrackGroupArray.EMPTY, arrayOf(selection))
                `when`(meter.bitrateEstimate).thenReturn(2_400_000)
                selection.updateSelectedTrack(pos, -pos, C.TIME_UNSET, emptyList(), emptyArray())
                return selection
            }
            assertEquals("high", period(MediaPeriodId("first", 1L), 0L).selectedFormat.id)
            return period(MediaPeriodId("next", sequence), -3_000_000L)
        }
        assertFalse(choose(false, 1L).onlyLowestRequested)
        assertFalse(choose(true, 2L).onlyLowestRequested)
        val low = choose(true, 1L)
        assertTrue(low.onlyLowestRequested)
        assertEquals("low", low.selectedFormat.id)
        `when`(meter.bitrateEstimate).thenReturn(6_000_000)
        low.updateSelectedTrack(0, 5_000_000L, C.TIME_UNSET, emptyList(), emptyArray())
        assertEquals("high", low.selectedFormat.id)
        assertFalse(low.onlyLowestRequested)
        `when`(meter.bitrateEstimate).thenReturn(300_000)
        low.updateSelectedTrack(0, 0, C.TIME_UNSET, emptyList(), emptyArray())
        assertEquals("low", low.selectedFormat.id)
        assertFalse(low.onlyLowestRequested)
    }

    @Test fun `prime pairing follows adaptive low lookahead without waiting for a cap`() = android {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val high = format("high", 764_000)
        val group = TrackGroup("video", format("low", 414_000), high)
        val timeline = mock(Timeline::class.java)
        `when`(timeline.windowCount).thenReturn(1)
        `when`(timeline.getIndexOfPeriod("vod")).thenReturn(0)
        `when`(timeline.getPeriod(eq(0), any(Timeline.Period::class.java), eq(false))).thenAnswer {
            it.arguments[1] as Timeline.Period
        }
        `when`(timeline.getWindow(eq(0), any(Timeline.Window::class.java), eq(0L))).thenAnswer {
            it.arguments[1] as Timeline.Window
        }
        val control = YlAdaptiveLoadControl(YlBufferProfile(1_000, 5_000, 4_000_000),
            adaptiveVodReserve = YlAdaptiveVodReserve.MANAGED_RETRY, fastRetryHeadroom = true)
        val id = MediaPeriodId("vod", 1L)
        val selection = ylAdaptiveFactory(5_000, true).createTrackSelections(
            arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter, id, timeline,
        ).single()!!
        control.onTracksSelected(LoadControl.Parameters(PlayerId.UNSET, timeline, id, 0L, 0L,
            1f, true, false, C.TIME_UNSET, C.TIME_UNSET), TrackGroupArray.EMPTY, arrayOf(selection))
        `when`(meter.bitrateEstimate).thenReturn(2_400_000)
        selection.updateSelectedTrack(0, 0, C.TIME_UNSET, emptyList(), emptyArray())
        assertFalse(control.coordinateLowest)
        val chunk = object : MediaChunk(mock(DataSource::class.java), mock(DataSpec::class.java), high,
            C.SELECTION_REASON_INITIAL, null, 3_000_000L, 4_000_000L, 3, null) {
            override fun isLoadCompleted() = true
            override fun load() = Unit
            override fun cancelLoad() = Unit
        }
        selection.updateSelectedTrack(500_000, 3_500_000, C.TIME_UNSET, listOf(chunk), emptyArray())
        assertTrue(control.coordinateLowest)
        selection.updateSelectedTrack(3_000_000, 1_000_000, C.TIME_UNSET, listOf(chunk), emptyArray())
        assertFalse(control.coordinateLowest)
    }

    @Test fun `a full queue covers a short completed chunk through a dip but not sustained depletion`() = android {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val high = format("high", 764_000)
        val group = TrackGroup("video", format("low", 414_000), high)
        val source = mock(DataSource::class.java)
        val spec = mock(DataSpec::class.java)
        fun run(bps: Long, bufferedMs: Long, durationMs: Long = 1_000, complete: Boolean = true,
            chunkFormat: Format = high, speed: Float = 1f, startMs: Long = 0, exclude: Boolean = false, positionMs: Long = 0, priorEndMs: Long? = null): String? {
            val selection = ylAdaptiveFactory(5_000, managedVod = true).createTrackSelections(
                arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter,
                androidx.media3.exoplayer.source.MediaSource.MediaPeriodId("period"), Timeline.EMPTY,
            ).single()!!
            `when`(meter.bitrateEstimate).thenReturn(2_000_000)
            selection.updateSelectedTrack(0, 0, 30_000_000, emptyList(), emptyArray())
            selection.onPlaybackSpeed(speed)
            val chunk = object : MediaChunk(source, spec, chunkFormat, C.SELECTION_REASON_INITIAL, null,
                startMs * 1_000, (startMs + durationMs) * 1_000, 0, null) {
                override fun isLoadCompleted() = complete
                override fun load() = Unit
                override fun cancelLoad() = Unit
            }
            `when`(meter.bitrateEstimate).thenReturn(bps)
            if (exclude) assertTrue(selection.excludeTrack(selection.indexOf(high), 1_000))
            val prior = priorEndMs?.let {
                object : MediaChunk(source, spec, high, C.SELECTION_REASON_INITIAL, null, 0, it * 1_000, 0, null) {
                    override fun isLoadCompleted() = true
                    override fun load() = Unit
                    override fun cancelLoad() = Unit
                }
            }
            selection.updateSelectedTrack(positionMs * 1_000, bufferedMs * 1_000, 30_000_000, listOfNotNull(prior, chunk), emptyArray())
            return selection.selectedFormat.id
        }
        assertEquals("high", run(750_000, 5_000))
        assertEquals("low", run(750_000, 4_999))
        assertEquals("low", run(750_000, 5_000, durationMs = 3_000))
        assertEquals("low", run(750_000, 5_000, complete = false))
        assertEquals("low", run(400_000, 7_000))
        // DASH requests the third second of a new Period with the
        // playhead still in the preceding Period. Include the entire queue.
        assertEquals("high", run(850_000, 4_500, startMs = 1_000, positionMs = -2_500))
        assertEquals("high", run(850_000, 2_999, startMs = 1_000, positionMs = -999))
        assertEquals("low", run(600_000, 4_500, startMs = 1_000, positionMs = -2_500))
        assertEquals("low", run(850_000, 4_500, startMs = 1_000, positionMs = -2_500, complete = false))
        assertEquals("low", run(850_000, 4_500, startMs = 1_000, positionMs = -2_500, exclude = true))
        // The budget can still cover a short next segment during
        // lookahead even before the three-segment reserve has filled.
        assertEquals("high", run(920_000, 1_853, positionMs = -853))
        assertEquals("high", run(920_000, 1_499, positionMs = -499))
        assertEquals("high", run(920_000, 1_249, positionMs = -249))
        assertEquals("low", run(920_000, 1_050, positionMs = -50))
        assertEquals("low", run(920_000, 1_853, positionMs = -853, speed = 1.25f))
        assertEquals("low", run(920_000, 1_853, positionMs = -853, complete = false))
        assertEquals("low", run(920_000, 1_853, positionMs = -853, exclude = true))
        assertEquals("high", run(850_000, 1_800, startMs = 1_000, positionMs = 200, priorEndMs = 1_000))
        assertEquals("low", run(850_000, 1_800, startMs = 1_000, positionMs = 200, priorEndMs = 900))
        assertEquals("high", run(650_000, 1_800, startMs = 1_000, positionMs = 200, priorEndMs = 1_000))
        assertEquals("low", run(600_000, 1_800, startMs = 1_000, positionMs = 200, priorEndMs = 1_000))
        // DASH can resume part way through the first segment after
        // clearing a fixed selection. The next request is still in this Period.
        assertEquals("high", run(885_000, 774, startMs = 2_000, positionMs = 2_226))
        assertEquals("low", run(740_000, 774, startMs = 2_000, positionMs = 2_226))
        assertEquals("low", run(885_000, 499, startMs = 2_000, positionMs = 2_501))
        assertEquals("low", run(885_000, 774, startMs = 2_000, positionMs = 2_226, exclude = true))
        assertEquals("low", run(885_000, 774, startMs = 2_000, positionMs = 2_226, complete = false))
        assertEquals("low", run(885_000, 774, startMs = 2_000, positionMs = 2_226, speed = 1.25f))
        // HLS queues the playlist variant, while the selectable format
        // can carry video-only codec and track metadata.
        val variant = high.buildUpon().setCodecs("avc1.64001f,mp4a.40.2").build()
        assertEquals("high", run(750_000, 6_000, chunkFormat = variant))
        assertEquals("low", run(400_000, 6_000, chunkFormat = variant))
        // Without independent segments HLS discounts the completed tail
        // from the switchable queue. A downgrade would fetch it again.
        assertEquals("high", run(800_000, 2_000, chunkFormat = variant, startMs = 2_000))
        assertEquals("low", run(800_000, 2_000, chunkFormat = variant, startMs = 1_000))
        // Count a completed overlapping HLS tail once, and leave at
        // least a quarter of the segment for the next request.
        assertEquals("high", run(650_000, 600, chunkFormat = variant, startMs = 600))
        assertEquals("low", run(600_000, 600, chunkFormat = variant, startMs = 600))
        assertEquals("low", run(650_000, 100, chunkFormat = variant, startMs = 100))
        // Media3 clamps the discount to zero inside the first segment.
        assertEquals("high", run(922_680, 0, chunkFormat = variant, startMs = 22_000, positionMs = 22_161))
        assertEquals("low", run(922_680, 0, startMs = 22_000, positionMs = 22_950))
        assertEquals("low", run(922_680, 0, startMs = 22_000, positionMs = 23_000))
        assertEquals("low", run(600_000, 0, startMs = 22_000, positionMs = 22_161))
        assertEquals("low", run(922_680, 0, startMs = 22_000, positionMs = 22_161,
            chunkFormat = variant.buildUpon().setWidth(320).build()))
        assertEquals("low", run(800_000, 2_000, startMs = 2_000, complete = false))
        assertEquals("low", run(800_000, 2_000, startMs = 2_000, exclude = true))
        assertEquals("low", run(800_000, 2_000, startMs = 2_000, speed = 1.25f))
        assertEquals("low", run(400_000, 2_000, startMs = 2_000))
        // At 1.25x a 6.25 s media queue funds only five seconds of playout.
        assertEquals("high", run(900_000, 6_250, chunkFormat = variant, speed = 1.25f))
        assertEquals("low", run(900_000, 6_249, chunkFormat = variant, speed = 1.25f))
        assertEquals("low", run(400_000, 10_000, chunkFormat = variant, speed = 1.25f))
        assertEquals("low", run(900_000, 6_250, complete = false, speed = 1.25f))
        assertEquals("low", run(750_000, 4_999, speed = .75f))
    }

    @Test fun `short VOD hold is video only and preserves fixed tracks and exclusions`() = android {
        val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
        `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
        val video = TrackGroup("video", format("low", 350_000), format("high", 700_000))
        val audio = TrackGroup("audio", Format.Builder().setSampleMimeType("audio/mp4a-latm")
            .setAverageBitrate(350_000).setId("low").build(), Format.Builder()
            .setSampleMimeType("audio/mp4a-latm").setAverageBitrate(700_000).setId("high").build())
        fun exercise(group: TrackGroup, managed: Boolean = true, fixed: Boolean = false, exclude: Boolean = false): String? {
            val tracks = if (fixed) intArrayOf(1) else intArrayOf(0, 1)
            val selection = ylAdaptiveFactory(5_000, managed).createTrackSelections(
                arrayOf(ExoTrackSelection.Definition(group, *tracks)), meter,
                androidx.media3.exoplayer.source.MediaSource.MediaPeriodId("period"), Timeline.EMPTY,
            ).single()!!
            fun step(rate: Long) {
                `when`(meter.bitrateEstimate).thenReturn(rate)
                selection.updateSelectedTrack(0, 5_000_000, 30_000_000, emptyList(), emptyArray())
            }
            step(1_200_000)
            assertEquals("high", selection.selectedFormat.id)
            if (exclude) assertTrue(selection.excludeTrack(selection.selectedIndex, 2_000))
            step(900_000)
            return selection.selectedFormat.id
        }
        assertEquals("low", exercise(video, managed = false))
        assertEquals("low", exercise(audio))
        assertEquals("low", exercise(video, exclude = true))
        assertEquals("high", exercise(video, fixed = true))
    }

    @Test fun `short buffer allows bandwidth recovery before EOF and normal buffer keeps Media3 hysteresis`() = android {
        fun verifyRecovery(maxBufferMs: Int, recoveryBufferMs: Long) {
            val meter = mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java)
            `when`(meter.timeToFirstByteEstimateUs).thenReturn(C.TIME_UNSET)
            val group = TrackGroup("video", format("low", 240_000), format("high", 850_000))
            val selection = ylAdaptiveFactory(maxBufferMs).createTrackSelections(
                arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter,
                androidx.media3.exoplayer.source.MediaSource.MediaPeriodId("period"), Timeline.EMPTY,
            ).single()!!
            fun select(bandwidth: Long, bufferedMs: Long): String? {
                `when`(meter.bitrateEstimate).thenReturn(bandwidth)
                selection.updateSelectedTrack(0L, bufferedMs * 1000, 90_000_000L, emptyList(), emptyArray())
                return selection.selectedFormat.id
            }
            assertEquals("high", select(3_000_000, 0))
            assertEquals("low", select(400_000, 2_000))
            assertEquals("low", select(3_000_000, 1_000))
            if (maxBufferMs == 20_000) assertEquals("low", select(3_000_000, 9_000))
            assertEquals("high", select(3_000_000, recoveryBufferMs))
        }
        verifyRecovery(20_000, 10_000)
        verifyRecovery(5_000, 4_000)
    }

    @Test fun `low latency HLS notices a slow video segment but ignores a small slow transfer`() = android {
        val context = mock(android.content.Context::class.java)
        val meter = assertNotNull(lowLatencyHlsMeter(context, YlSourceClass.HLS_LIVE,
            AndroidStreamIntent.ON_DEMAND, "lowLatency"))
        val data = mock(DataSource::class.java)
        val spec = mock(DataSpec::class.java)
        var now = 0L
        fun transfer(bytes: Int, durationMs: Long) {
            `when`(android.os.SystemClock.elapsedRealtime()).thenReturn(now)
            meter.onTransferStart(data, spec, true)
            meter.onBytesTransferred(data, spec, true, bytes)
            now += durationMs
            `when`(android.os.SystemClock.elapsedRealtime()).thenReturn(now)
            meter.onTransferEnd(data, spec, true)
        }
        val group = TrackGroup("video", format("low", 414_000), format("high", 764_000))
        val selection = ylAdaptiveFactory(5_000).createTrackSelections(
            arrayOf(ExoTrackSelection.Definition(group, 0, 1)), meter,
            androidx.media3.exoplayer.source.MediaSource.MediaPeriodId("period"), Timeline.EMPTY,
        ).single()!!
        fun selected(bufferMs: Long): String? {
            selection.updateSelectedTrack(0, bufferMs * 1000, 30_000_000, emptyList(), emptyArray())
            return selection.selectedFormat.id
        }
        repeat(12) { transfer(65_536, 170) }
        assertEquals("high", selected(5_000))
        transfer(4_096, 250)
        assertEquals("high", selected(4_750))
        transfer(65_536, 2_100)
        assertEquals("low", selected(3_650))
        repeat(4) { transfer(32_768, 90) }
        assertEquals("low", selected(1_000))
        assertEquals("high", selected(4_000))
    }

    @Test fun `live HLS and other buffering modes retain their shared bandwidth meter`() {
        val context = mock(android.content.Context::class.java)
        for (intent in listOf(AndroidStreamIntent.LIVE, AndroidStreamIntent.AUTOMATIC)) {
            assertNull(lowLatencyHlsMeter(context, YlSourceClass.HLS_LIVE, intent, "lowLatency"))
        }
        for (mode in listOf("stable", "automatic")) {
            assertNull(lowLatencyHlsMeter(context, YlSourceClass.HLS_LIVE, AndroidStreamIntent.ON_DEMAND, mode))
        }
        assertNull(lowLatencyHlsMeter(context, YlSourceClass.NETWORK_VOD, AndroidStreamIntent.ON_DEMAND, "lowLatency"))
    }

    @Test fun `fixed override contains exactly requested track and survives changed IDs and order`() = android {
        val first = tracks(format("low", 200000), format("high"))
        val selected = YlVideoSelectionPolicy.select(first, "high", caps, envelope)
        val parameters = YlVideoSelectionPolicy.parameters(DefaultTrackSelector.Parameters.Builder().build(), first, selected)
        assertEquals(listOf(1), parameters.overrides.values.single().trackIndices)
        val next = tracks(format("new-high"), format("new-low", 200000))
        val rebound = YlVideoSelectionPolicy.reconcile(next, selected, caps, envelope)
        assertEquals("new-high", rebound.fixedTrackId)
        assertEquals(listOf(0), YlVideoSelectionPolicy.parameters(parameters, next, rebound).overrides.values.single().trackIndices)
        assertEquals("high", selected.fixedTrackId) // immutable captured restore state
    }

    @Test fun `absence returns auto and clears override while transient empty groups retain fixed intent`() = android {
        val first = tracks(format("high"), format("low", 200000))
        val selected = YlVideoSelectionPolicy.select(first, "high", caps, envelope)
        assertEquals(selected, YlVideoSelectionPolicy.reconcile(Tracks.EMPTY, selected, caps, envelope))
        assertFailsWith<YlBoundaryException> { YlVideoSelectionPolicy.select(Tracks.EMPTY, "high", caps, envelope) }
        val next = tracks(format("low-next", 200000))
        val auto = YlVideoSelectionPolicy.reconcile(next, selected, caps, envelope)
        assertNull(auto.fixedTrackId)
        assertEquals("trackUnavailable", auto.reason)
        val previous = YlVideoSelectionPolicy.parameters(DefaultTrackSelector.Parameters.Builder().build(), first, selected)
        assertTrue(YlVideoSelectionPolicy.parameters(previous, next, auto).overrides.isEmpty())
        assertEquals(auto, YlVideoSelectionPolicy.reconcile(next, auto, caps, envelope))
    }

    @Test fun `same resolution is not identity and duplicate semantic identity is rejected`() = android {
        val fixed = YlVideoSelectionPolicy.select(tracks(format("high")), "high", caps, envelope)
        for (changed in listOf(format("high", 899999), format("high", codec = "avc1.4d401f"))) {
            assertEquals("trackUnavailable", YlVideoSelectionPolicy.reconcile(tracks(changed), fixed, caps, envelope).reason)
        }
        assertFailsWith<YlBoundaryException> {
            YlVideoSelectionPolicy.reconcile(tracks(format("a"), format("b")), fixed, caps, envelope)
        }
        assertFailsWith<YlBoundaryException> { YlVideoSelectionPolicy.select(tracks(format("a"), format("a", 200000)), "a", caps, envelope) }
        assertFailsWith<YlBoundaryException> { YlVideoSelectionPolicy.reconcile(tracks(format("duplicate-id"), format("duplicate-id", 200000)), fixed, caps, envelope) }
    }

    @Test fun `automatic selection checks requested limits without imposing fixed codec or frame rate metadata`() = android {
        fun validate(format: Format, limits: AndroidQualityConstraint) {
            YlVideoSelectionPolicy.validateAutomatic(tracks(format), limits, envelope, Int.MAX_VALUE, null)
        }
        val av1 = format("auto", codec = "av01.0.08M.08").buildUpon().setSampleMimeType("video/av01")
            .setFrameRate(Format.NO_VALUE.toFloat()).build()
        val width = AndroidQualityConstraint(maxWidth = 1280)
        validate(av1, width)
        val unknown = av1.buildUpon().setAverageBitrate(Format.NO_VALUE).build()
        validate(unknown, width)
        assertFailsWith<YlBoundaryException> { validate(unknown, AndroidQualityConstraint(maxBitrate = 900000)) }
        assertFailsWith<YlBoundaryException> { validate(av1.buildUpon().setWidth(Format.NO_VALUE).build(), width) }
        assertFailsWith<YlBoundaryException> { validate(av1.buildUpon().setFrameRate(90f).build(), width) }
        assertFailsWith<YlBoundaryException> { validate(av1.buildUpon().setHeight(1440).build(), width) }
    }

    @Test fun `unsupported decoder cap conflict unknown constrained metadata and HDR fail safely`() = android {
        val high = format("high")
        val fixed = YlVideoSelectionPolicy.select(tracks(high), "high", caps, envelope)
        for (bad in listOf(AndroidQualityConstraint(maxWidth = 640), AndroidQualityConstraint(maxHeight = 360), AndroidQualityConstraint(maxBitrate = 200000))) {
            assertFailsWith<YlBoundaryException> { YlVideoSelectionPolicy.validate(fixed.quality!!, bad, envelope) }
        }
        assertFailsWith<YlBoundaryException> { YlVideoSelectionPolicy.select(tracks(high, supported = C.FORMAT_EXCEEDS_CAPABILITIES), "high", caps, envelope) }
        assertFailsWith<YlBoundaryException> { YlVideoSelectionPolicy.select(tracks(high.buildUpon().setFrameRate(Format.NO_VALUE.toFloat()).build()), "high", caps, envelope) }
        assertFailsWith<YlBoundaryException> { YlVideoSelectionPolicy.select(tracks(high.buildUpon().setColorInfo(ColorInfo.Builder().setColorTransfer(C.COLOR_TRANSFER_ST2084).build()).build()), "high", caps, envelope) }
        assertFailsWith<YlBoundaryException> { YlVideoSelectionPolicy.select(tracks(high.buildUpon().setSampleMimeType("video/hevc").setCodecs("hvc1.2.4.L93").build()), "high", caps, envelope) }
    }

    @Test fun `selection boundary fixes recreated group before next Period prebuffer without changing public intent`() = android {
        val initial = tracks(format("low", 200000), format("high"))
        val fixed = YlVideoSelectionPolicy.select(initial, "high", caps, envelope)
        val params = DefaultTrackSelector.Parameters.Builder().build().buildUpon()
            // The application has accepted fixed quality while Exo's queued parameters still
            // contain a prior health cap. Selection must use one coherent accepted policy.
            .setMaxVideoBitrate(200000)
            .setConstrainAudioChannelCountToDeviceCapabilities(false).build()
        val withOldOverride = YlVideoSelectionPolicy.parameters(params, initial, fixed)
        val selector = YlFixedVideoTrackSelector(mock(android.content.Context::class.java), withOldOverride)
        selector.fixedIntent = YlFixedVideoIntent(fixed.quality!!, caps, envelope)
        selector.init(mock(androidx.media3.exoplayer.trackselection.TrackSelector.InvalidationListener::class.java),
            mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java))
        val next = TrackGroup("different-period", format("new-high"), format("new-low", 200000))
        val mapped = mock(MappingTrackSelector.MappedTrackInfo::class.java)
        `when`(mapped.rendererCount).thenReturn(1)
        `when`(mapped.getRendererType(0)).thenReturn(C.TRACK_TYPE_VIDEO)
        `when`(mapped.getTrackGroups(0)).thenReturn(TrackGroupArray(next))
        `when`(mapped.unmappedTrackGroups).thenReturn(TrackGroupArray.EMPTY)
        val method = DefaultTrackSelector::class.java.getDeclaredMethod("selectTracks",
            MappingTrackSelector.MappedTrackInfo::class.java, Array<Array<IntArray>>::class.java, IntArray::class.java,
            androidx.media3.exoplayer.source.MediaSource.MediaPeriodId::class.java, Timeline::class.java).apply { isAccessible = true }
        @Suppress("UNCHECKED_CAST")
        val result = method.invoke(selector, mapped,
            arrayOf(arrayOf(intArrayOf(C.FORMAT_HANDLED, C.FORMAT_HANDLED))), intArrayOf(0),
            androidx.media3.exoplayer.source.MediaSource.MediaPeriodId("next-period"), Timeline.EMPTY)
            as android.util.Pair<*, Array<ExoTrackSelection?>>
        val selected = result.second.single()!!
        assertEquals(1, selected.length())
        assertEquals(0, selected.getIndexInTrackGroup(0))
        assertEquals(next, selected.trackGroup)
        assertEquals("high", fixed.fixedTrackId)
    }

    @Test fun `explicit high bitdepth AVC metadata is incompatible even when codec profile claims SDR`() = android {
        val high = format("high").buildUpon().setColorInfo(ColorInfo.Builder()
            .setColorTransfer(C.COLOR_TRANSFER_SDR).setLumaBitdepth(10).setChromaBitdepth(10).build()).build()
        assertFailsWith<YlBoundaryException> { YlVideoSelectionPolicy.select(tracks(high), "high", caps, envelope) }
    }

    @Test fun `auto explicit choice and reset have separate stable reasons`() = android {
        assertEquals("initial", YlFixedVideoState().reason)
        assertEquals("user", YlVideoSelectionPolicy.select(Tracks.EMPTY, null, caps, envelope).reason)
    }
    @Test fun `SDR HEVC fixed quality preserves identity across recreated Period groups`() = android {
        val hevc = format("hevc").buildUpon().setSampleMimeType("video/hevc").setCodecs("hvc1.1.6.L93").build()
        val selected = YlVideoSelectionPolicy.select(tracks(hevc), "hevc", caps, envelope)
        val recreated = hevc.buildUpon().setId("next-hevc").build()
        assertEquals("next-hevc", YlVideoSelectionPolicy.reconcile(tracks(recreated), selected, caps, envelope).fixedTrackId)
        assertFailsWith<YlBoundaryException> { YlVideoSelectionPolicy.select(tracks(hevc, supported = C.FORMAT_EXCEEDS_CAPABILITIES), "hevc", caps, envelope) }
    }

    @Test fun `missing AVC fixed quality can fall back to supported SDR HEVC while preserving independent caps`() = android {
        val selected = YlVideoSelectionPolicy.select(tracks(format("avc")), "avc", caps, envelope)
        val hevc = format("hevc").buildUpon().setSampleMimeType("video/hevc").setCodecs("hvc1.1.6.L93").build()
        val recovered = YlVideoSelectionPolicy.reconcile(tracks(hevc), selected, caps, envelope)
        assertNull(recovered.fixedTrackId)
        assertEquals("trackUnavailable", recovered.reason)
        assertFailsWith<YlBoundaryException> { YlVideoSelectionPolicy.select(tracks(hevc), "hevc", AndroidQualityConstraint(maxWidth = 640), envelope) }
    }

    private fun choose(selector: YlFixedVideoTrackSelector, vararg groups: TrackGroup): ExoTrackSelection {
        val mapped = mock(MappingTrackSelector.MappedTrackInfo::class.java)
        `when`(mapped.rendererCount).thenReturn(1)
        `when`(mapped.getRendererType(0)).thenReturn(C.TRACK_TYPE_VIDEO)
        `when`(mapped.getTrackGroups(0)).thenReturn(TrackGroupArray(*groups))
        `when`(mapped.unmappedTrackGroups).thenReturn(TrackGroupArray.EMPTY)
        val method = DefaultTrackSelector::class.java.getDeclaredMethod("selectTracks",
            MappingTrackSelector.MappedTrackInfo::class.java, Array<Array<IntArray>>::class.java, IntArray::class.java,
            androidx.media3.exoplayer.source.MediaSource.MediaPeriodId::class.java, Timeline::class.java).apply { isAccessible = true }
        @Suppress("UNCHECKED_CAST")
        val result = method.invoke(selector, mapped,
            // Media3 retains unused null entries in its Java backing arrays. Only
            // mapped renderer/group counts describe valid capability entries.
            arrayOf((groups.map { IntArray(it.length) { C.FORMAT_HANDLED } } + listOf<IntArray?>(null)).toTypedArray()), intArrayOf(0),
            androidx.media3.exoplayer.source.MediaSource.MediaPeriodId("period"), Timeline.EMPTY) as android.util.Pair<*, Array<ExoTrackSelection?>>
        return result.second.single()!!
    }

    @Test fun `host caps exclude unproven renditions before adaptive selection and DASH lookahead`() = android {
        val params = DefaultTrackSelector.Parameters.Builder()
            .setConstrainAudioChannelCountToDeviceCapabilities(false)
            .setExceedVideoConstraintsIfNecessary(false).build()
        val low = format("low", 200000).buildUpon().setWidth(320).setHeight(180).build()
        val unknown = format("high").buildUpon().setWidth(Format.NO_VALUE).setHeight(Format.NO_VALUE).build()
        for (dash in listOf(false, true)) {
            val selector = YlFixedVideoTrackSelector(mock(android.content.Context::class.java), params)
            if (dash) selector.dashVideoFamily = YlDashVideoFamilyPolicy()
            selector.init(mock(androidx.media3.exoplayer.trackselection.TrackSelector.InvalidationListener::class.java),
                mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java))
            val limited = params.buildUpon().setMaxVideoSize(320, 180).build()
            selector.applyVideoLimits(AndroidQualityConstraint(320, 180), limited)
            val selected = choose(selector, TrackGroup("mixed", unknown, low))
            assertEquals(1, selected.length())
            assertEquals("low", selected.selectedFormat.id)
            for (excluded in listOf(unknown, format("oversized"))) {
                val error = assertFailsWith<java.lang.reflect.InvocationTargetException> {
                    choose(selector, TrackGroup("next", excluded))
                }
                assertEquals(YlFailureKind.POLICY_UNSUPPORTED, mediaFailure(
                    error.cause as androidx.media3.exoplayer.ExoPlaybackException,
                    dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy.SYSTEM_DEFAULT))
            }
            // Device limits may keep the same Media3 parameters after the host clears its cap.
            selector.applyVideoLimits(caps, limited)
            assertEquals("high", choose(selector, TrackGroup("clear", unknown)).selectedFormat.id)
        }
    }

    @Test fun `bitrate cap survives missing fixed tier without requiring unrelated dimensions`() = android {
        val params = DefaultTrackSelector.Parameters.Builder().setMaxVideoBitrate(400000)
            .setConstrainAudioChannelCountToDeviceCapabilities(false)
            .setExceedVideoConstraintsIfNecessary(false).build()
        val selector = YlFixedVideoTrackSelector(mock(android.content.Context::class.java), params)
        val listener = mock(androidx.media3.exoplayer.trackselection.TrackSelector.InvalidationListener::class.java)
        selector.init(listener, mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java))
        val limit = AndroidQualityConstraint(maxBitrate = 400000)
        selector.applyVideoLimits(limit, params)
        selector.dashVideoFamily = YlDashVideoFamilyPolicy()
        selector.fixedIntent = YlFixedVideoIntent(YlVideoSelectionPolicy.identity(format("gone", 350000)), limit, envelope)
        val unknownRate = format("unknown", Format.NO_VALUE)
        val sizedByDecoder = format("eligible", 300000).buildUpon().setHeight(Format.NO_VALUE).build()
        val next = TrackGroup("next", unknownRate, sizedByDecoder)
        val selection = choose(selector, next)
        assertEquals(1, selection.length())
        assertEquals("eligible", selection.selectedFormat.id)
        assertEquals(Format.NO_VALUE, next.getFormat(0).bitrate)
        val error = assertFailsWith<java.lang.reflect.InvocationTargetException> {
            choose(selector, TrackGroup("missing-rate", unknownRate))
        }
        assertIs<androidx.media3.exoplayer.ExoPlaybackException>(error.cause)
    }

    @Test fun `DASH automatic selection stays in accepted SDR family across Period and restore`() = android {
        val selector = YlFixedVideoTrackSelector(mock(android.content.Context::class.java),
            DefaultTrackSelector.Parameters.Builder().setConstrainAudioChannelCountToDeviceCapabilities(false).build())
        selector.dashVideoFamily = YlDashVideoFamilyPolicy()
        selector.init(mock(androidx.media3.exoplayer.trackselection.TrackSelector.InvalidationListener::class.java),
            mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java))
        choose(selector, TrackGroup("first", format("avc").buildUpon()
            .setColorInfo(ColorInfo.Builder().setColorTransfer(C.COLOR_TRANSFER_SDR).build()).build()))
        val accepted = selector.dashVideoFamily!!.accepted
        val hdr = format("hdr", 1800000).buildUpon().setSampleMimeType("video/hevc").setCodecs("hvc1.2.4.L93")
            .setColorInfo(ColorInfo.Builder().setColorTransfer(C.COLOR_TRANSFER_ST2084).build()).build()
        val sdr = format("sdr", 200000).buildUpon().setSampleMimeType("video/hevc").setCodecs("hvc1.1.6.L93").build()
        assertEquals("sdr", choose(selector, TrackGroup("hdr", hdr), TrackGroup("sdr", sdr)).selectedFormat.id)
        selector.dashVideoFamily = YlDashVideoFamilyPolicy(accepted)
        val error = assertFailsWith<java.lang.reflect.InvocationTargetException> { choose(selector, TrackGroup("only-hdr", hdr)) }
        assertTrue(error.cause is androidx.media3.exoplayer.ExoPlaybackException)
        assertEquals(accepted, selector.dashVideoFamily!!.accepted)
    }

    @Test fun `DASH actual decoder color cannot contradict accepted manifest family`() = android {
        val policy = YlDashVideoFamilyPolicy()
        policy.verifyOutput(format("avc"), C.COLOR_TRANSFER_SDR)
        val changed = format("hidden-hdr").buildUpon().setColorInfo(ColorInfo.Builder()
            .setColorTransfer(C.COLOR_TRANSFER_ST2084).build()).build()
        assertFailsWith<YlBoundaryException> { policy.verifyOutput(changed, C.COLOR_TRANSFER_ST2084) }
        policy.verifyOutput(format("sdr"), C.COLOR_TRANSFER_SDR)
    }

    @Test fun `DASH Dolby family retains profile and transfer and rejects unproven FEL path`() = android {
        fun dolby(profile: String, transfer: Int) = format("dv").buildUpon().setSampleMimeType("video/dolby-vision")
            .setCodecs("dvhe.$profile.06").setColorInfo(ColorInfo.Builder().setColorTransfer(transfer).build()).build()
        val policy = YlDashVideoFamilyPolicy()
        policy.accept(dolby("08", C.COLOR_TRANSFER_ST2084))
        assertFalse(policy.compatible(dolby("08", C.COLOR_TRANSFER_HLG)))
        assertFalse(policy.compatible(dolby("05", C.COLOR_TRANSFER_ST2084)))
        assertFailsWith<YlBoundaryException> { YlDashVideoFamilyPolicy().accept(dolby("07", C.COLOR_TRANSFER_ST2084)) }
        assertFailsWith<YlBoundaryException> { policy.restore(YlDashVideoFamily(null, C.COLOR_TRANSFER_SDR)) }
    }

    private fun dashDv(id: String, codec: String, bitrate: Int = 900000) =
        format(id, bitrate, codec).buildUpon().setSampleMimeType(MimeTypes.VIDEO_DOLBY_VISION).build()

    @Test fun dashDolbyLookaheadKeepsProfileWithoutManifestTransfer() = android {
        val selector = YlFixedVideoTrackSelector(mock(android.content.Context::class.java),
            DefaultTrackSelector.Parameters.Builder().setConstrainAudioChannelCountToDeviceCapabilities(false).build())
        selector.dashVideoFamily = YlDashVideoFamilyPolicy()
        selector.init(mock(androidx.media3.exoplayer.trackselection.TrackSelector.InvalidationListener::class.java),
            mock(androidx.media3.exoplayer.upstream.BandwidthMeter::class.java))
        choose(selector, TrackGroup("opening", dashDv("first", "dvhe.08.06")))
        val wrong = dashDv("other", "dvhe.05.06", 2400000)
        val same = dashDv("compatible", "dvh1.08.04", 350000)
        val selected = choose(selector, TrackGroup("higher", wrong), TrackGroup("lower", same))
        assertEquals("compatible", selected.selectedFormat.id)
        val error = assertFailsWith<java.lang.reflect.InvocationTargetException> {
            choose(selector, TrackGroup("incompatible", wrong))
        }
        assertIs<YlBoundaryException>(error.cause?.cause)
    }

    @Test fun dashDolbyRestoreRefinesOnlyMissingTransfer() = android {
        val family = YlDashVideoFamilyPolicy()
        val first = dashDv("opening", "dvhe.08.06")
        family.accept(first)
        val beforeDecode = family.accepted
        val restored = YlDashVideoFamilyPolicy(beforeDecode)
        assertFalse(restored.compatible(dashDv("different", "dvhe.05.06")))
        restored.verifyOutput(first, C.COLOR_TRANSFER_ST2084)
        restored.restore(beforeDecode)
        assertTrue(restored.compatible(dashDv("alias", "dvh1.08.04")))
        assertFailsWith<YlBoundaryException> { restored.verifyOutput(first, C.COLOR_TRANSFER_HLG) }
        assertFalse(restored.compatible(format("avc")))
    }

    @Test fun dashDolbyMissingTransferCannotOverrideConfirmedFamily() = android {
        val family = YlDashVideoFamilyPolicy()
        family.verifyOutput(dashDv("opening", "dvhe.08.06"), C.COLOR_TRANSFER_ST2084)
        assertFalse(family.compatible(dashDv("other", "dvhe.05.06")))
        assertFalse(family.compatible(dashDv("avc", "dva1.08.06")))
        assertFailsWith<YlBoundaryException> { family.accept(dashDv("forced", "dvhe.05.06")) }
        assertTrue(family.compatible(dashDv("same", "dvhe.08.04")))
    }

    @Test fun dashDolbyCannotReplacePlainVideoBeforeDecoderReportsTransfer() = android {
        val family = YlDashVideoFamilyPolicy()
        family.accept(format("opening"))
        assertFalse(family.compatible(dashDv("different", "dvhe.05.06")))
        family.verifyOutput(format("opening"), C.COLOR_TRANSFER_SDR)
        assertTrue(family.compatible(format("same")))
    }
}
