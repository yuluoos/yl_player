package dev.ylplayer.yl_player_android

import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.TrackGroup
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.exoplayer.source.chunk.MediaChunk
import androidx.media3.exoplayer.source.MediaPeriod
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import androidx.media3.exoplayer.source.SampleStream
import androidx.media3.exoplayer.trackselection.ExoTrackSelection
import androidx.media3.exoplayer.trackselection.FixedTrackSelection
import androidx.media3.exoplayer.upstream.Allocator
import org.mockito.Mockito.*
import kotlin.test.*

class YlVideoHandoffTest {
    private val low = Format.Builder().setSampleMimeType("video/avc").setAverageBitrate(350_000).build()
    private val group = mockStatic(android.text.TextUtils::class.java).use {
        TrackGroup("video", low, low.buildUpon().setAverageBitrate(750_000).build())
    }
    private val adaptive = mock(YlPeriodVideo::class.java).also {
        `when`(it.trackGroup).thenReturn(group)
        `when`(it.length()).thenReturn(2)
    }
    private val limit = FixedTrackSelection(group, 0)
    private val audio = mockStatic(android.text.TextUtils::class.java).use {
        FixedTrackSelection(TrackGroup("audio", Format.Builder().setSampleMimeType("audio/mp4a-latm").build()), 0)
    }
    private val child = object : MediaPeriod by mock(MediaPeriod::class.java) {
        var nextUs = C.TIME_END_OF_SOURCE
        override fun getNextLoadPositionUs() = nextUs
        var buffered = 3_000_000L
        var primary: ExoTrackSelection? = null
        var retained = booleanArrayOf()
        val seeks = mutableListOf<Long>()
        var rewindResult = 0L
        var bufferedAfterSeek: Long? = null
        override fun seekToUs(positionUs: Long): Long {
            seeks.add(positionUs)
            bufferedAfterSeek?.let { buffered = it }
            return rewindResult
        }
        var loading = false
        override fun isLoading() = loading
        override fun getBufferedPositionUs() = buffered
        override fun selectTracks(selections: Array<out ExoTrackSelection?>, mayRetainStreamFlags: BooleanArray,
            streams: Array<SampleStream?>, streamResetFlags: BooleanArray, positionUs: Long): Long {
            primary = selections[0]
            retained = mayRetainStreamFlags
            for (i in streams.indices) {
                if (selections[i] == null) streams[i] = null
                else if (!mayRetainStreamFlags[i]) streams[i] = mock(SampleStream::class.java)
            }
            return positionUs
        }
    }
    private val streams = arrayOfNulls<SampleStream>(2)
    private val id = MediaPeriodId("following", 1L)
    private val allocator = mock(Allocator::class.java)
    private var revision = 0L
    private fun start(period: MediaPeriod) {
        period.selectTracks(arrayOf(adaptive, audio), BooleanArray(2), streams, BooleanArray(2), 0L)
    }

    @Test fun hlsCompletedFinalChunkSkipsOnlyRedundantAdaptation() {
        val period = YlHlsSwitchPeriod(child, 4_000_000L) { revision }
        start(period)
        val video = checkNotNull(child.primary)
        val high = group.getFormat(1)
        `when`(adaptive.selectedFormat).thenReturn(high)
        `when`(adaptive.selectionReason).thenReturn(C.SELECTION_REASON_ADAPTIVE)
        val source = mock(DataSource::class.java)
        val spec = mock(DataSpec::class.java)
        var complete = true
        fun chunk(end: Long) = object : MediaChunk(source, spec, high, C.SELECTION_REASON_ADAPTIVE, null,
            end - 1_000_000L, end, 3L, null) {
            override fun isLoadCompleted() = complete
            override fun load() = Unit
            override fun cancelLoad() = Unit
        }
        val next = emptyArray<androidx.media3.exoplayer.source.chunk.MediaChunkIterator>()
        fun update(end: Long) {
            val queue = listOf(chunk(end))
            video.updateSelectedTrack(0L, 0L, C.TIME_UNSET, queue, next)
        }
        mockStatic(android.os.SystemClock::class.java).use {
            update(4_000_000L)
            verify(adaptive, never()).updateSelectedTrack(anyLong(), anyLong(), anyLong(), anyList(), any())
            update(3_000_000L)
            complete = false
            update(4_000_000L)
            complete = true
            `when`(adaptive.isTrackExcluded(0, 0L)).thenReturn(true)
            update(4_000_000L)
            verify(adaptive, times(3)).updateSelectedTrack(anyLong(), anyLong(), anyLong(), anyList(), any())
        }
    }

    @Test fun `HLS reuses the primary stream but cannot select the queued high tier`() {
        val period = YlHlsSwitchPeriod(child) { revision }
        start(period)
        revision++
        val old = child.primary
        val before = streams.clone()
        period.selectTracks(arrayOf(limit, audio), booleanArrayOf(false, true), streams, BooleanArray(2), 2_000_000L)
        assertContentEquals(before, streams)
        val restricted = checkNotNull(child.primary)
        assertEquals(old, restricted)
        assertEquals(2, restricted.length())
        assertSame(low, restricted.selectedFormat)
        assertTrue(restricted.isTrackExcluded(restricted.indexOf(1), 1L))
        assertFalse(restricted.isTrackExcluded(restricted.indexOf(0), 1L))
        assertFalse(restricted.excludeTrack(restricted.indexOf(0), 1_000L))
        val source = mock(DataSource::class.java)
        val spec = mock(DataSpec::class.java)
        val queue = (0..6).map { n ->
            object : MediaChunk(source, spec, group.getFormat(1), C.SELECTION_REASON_INITIAL, null,
                n * 1_000_000L, (n + 1) * 1_000_000L, n.toLong(), null) {
                override fun isLoadCompleted() = true
                override fun load() = Unit
                override fun cancelLoad() = Unit
            }
        }
        assertEquals(5, restricted.evaluateQueueSize(2_200_000L, queue))
        assertEquals(7, restricted.evaluateQueueSize(3_000_000L, queue))
        revision++
        period.selectTracks(arrayOf(adaptive, audio), booleanArrayOf(false, true), streams, BooleanArray(2), 3_000_000L)
        assertContentEquals(before, streams)
        assertEquals(2, child.primary?.length())
    }

    @Test fun `HLS resets if the audio is changing or the command preceded playout`() {
        for (retainAudio in listOf(true, false)) {
            val period = YlHlsSwitchPeriod(child) { revision }
            start(period)
            revision++
            val previous = child.primary
            val positionUs = if (retainAudio) 0L else 2_000_000L
            period.selectTracks(arrayOf(limit, audio), booleanArrayOf(false, retainAudio), streams, BooleanArray(2), positionUs)
            assertFalse(child.retained[0])
            assertNotEquals(previous, child.primary)
        }
    }

    private fun shortPeriod(durationUs: Long = 4_000_000L): YlDashSwitchPeriod {
        `when`(adaptive.getIndexInTrackGroup(0)).thenReturn(1)
        `when`(adaptive.getIndexInTrackGroup(1)).thenReturn(0)
        return YlDashSwitchPeriod(child, id, allocator, 0L, durationUs) { revision }
    }

    @Test fun `DASH tail keeps a complete short video but pins all new requests to the low representation`() {
        val period = shortPeriod()
        start(period)
        val original = streams.clone()
        revision++
        period.selectTracks(arrayOf(limit, audio), booleanArrayOf(false, true), streams, BooleanArray(2), 2_000_000L)
        assertContentEquals(original, streams)
        val pinned = checkNotNull(child.primary)
        assertEquals(2, pinned.length())
        assertSame(low, pinned.selectedFormat)
        assertEquals(1, pinned.selectedIndex)
        assertTrue(pinned.isTrackExcluded(0, 0))
        assertFalse(pinned.excludeTrack(1, 1_000))
        // Reselecting an equivalent track must not change the holder mapping.
        period.selectTracks(arrayOf(limit, audio), booleanArrayOf(true, true), streams, BooleanArray(2), 2_250_000L)
        assertSame(pinned, child.primary)
    }

    @Test fun `DASH tail never widens an existing single representation source on cap removal`() {
        val period = shortPeriod()
        period.selectTracks(arrayOf(limit, audio), BooleanArray(2), streams, BooleanArray(2), 0L)
        val original = streams.clone()
        revision++
        period.selectTracks(arrayOf(adaptive, audio), booleanArrayOf(false, true), streams, BooleanArray(2), 2_000_000L)
        assertContentEquals(original, streams)
        assertSame(limit, child.primary)
        period.selectTracks(arrayOf(adaptive, audio), booleanArrayOf(true, true), streams, BooleanArray(2), 2_500_000L)
        assertSame(limit, child.primary)
        val next = shortPeriod()
        start(next)
        assertSame(adaptive, child.primary)
    }

    @Test fun dashReleaseKeepsLowTailWhileLastChunkIsLoading() {
        val period = shortPeriod()
        period.selectTracks(arrayOf(limit, audio), BooleanArray(2), streams, BooleanArray(2), 0L)
        val before = streams.clone()
        child.loading = true
        child.nextUs = 3_000_000L
        revision++
        period.selectTracks(arrayOf(adaptive, audio), booleanArrayOf(false, true), streams, BooleanArray(2), 2_100_000L)
        assertContentEquals(before, streams)
        assertContentEquals(booleanArrayOf(true, true), child.retained)
        assertSame(limit, child.primary)
        start(shortPeriod())
        assertSame(adaptive, child.primary)
    }

    @Test fun dashReleaseRejectsLongTailOrDifferentSelection() {
        child.loading = true
        child.nextUs = 3_000_000L
        for (case in listOf("long", "audio", "mapping", "unrelated", "last")) {
            val period = shortPeriod(if (case == "last") C.TIME_UNSET else 4_000_000L)
            period.selectTracks(arrayOf(limit, audio), BooleanArray(2), streams, BooleanArray(2), 0L)
            val before = streams[0]
            if (case != "unrelated") revision++
            `when`(adaptive.indexOf(0)).thenReturn(if (case == "mapping") C.INDEX_UNSET else 1)
            period.selectTracks(arrayOf(adaptive, audio), booleanArrayOf(false, case != "audio"),
                streams, BooleanArray(2), if (case == "long") 900_000L else 2_000_000L)
            assertNotSame(before, streams[0], case)
            assertSame(adaptive, child.primary, case)
        }
    }

    @Test fun `DASH tail rejects incomplete incompatible or unrelated reselects`() {
        fun checkReset(duration: Long = 4_000_000L, pos: Long = 2_000_000L, change: Boolean = true,
            retainAudio: Boolean = true, reversed: Boolean = false) {
            val period = shortPeriod(duration)
            if (reversed) `when`(adaptive.getIndexInTrackGroup(0)).thenReturn(0)
            start(period)
            val old = streams[0]
            if (change) revision++
            period.selectTracks(arrayOf(limit, audio), booleanArrayOf(false, retainAudio), streams, BooleanArray(2), pos)
            assertNotSame(old, streams[0])
            assertSame(limit, child.primary)
        }
        checkReset(duration = C.TIME_UNSET)
        checkReset(duration = 7_000_000L, pos = 6_000_000L)
        checkReset(pos = 999_999L)
        checkReset(change = false)
        checkReset(retainAudio = false)
        checkReset(reversed = true)
        child.loading = true
        checkReset()
        child.loading = false
        child.nextUs = 3_750_000L
        checkReset()
    }

    private fun dash() = YlDashSwitchPeriod(child, id, allocator, 0L) { revision }.also(::start)

    @Test fun `DASH preserves only matching unread audio when reselecting the next period`() {
        val period = dash()
        val original = streams.clone()
        assertFalse(period.detachVideo())
        revision++
        child.loading = true
        assertTrue(period.detachVideo())
        assertNull(child.primary)
        assertTrue(period.matches(id, allocator, 0L, revision))
        assertFalse(period.matches(MediaPeriodId("following", 2L), allocator, 0L, revision))
        assertFalse(period.matches(id, allocator, 100L, revision))
        assertFalse(period.matches(id, allocator, 0L, revision + 1))
        val next = arrayOfNulls<SampleStream>(2)
        val resets = BooleanArray(2)
        period.selectTracks(arrayOf(limit, audio), BooleanArray(2), next, resets, 0L)
        assertNotSame(original[0], next[0])
        assertSame(original[1], next[1])
        assertTrue(resets[1])
        assertContentEquals(booleanArrayOf(false, true), child.retained)
    }

    private fun lowLookahead(): YlDashSwitchPeriod {
        `when`(adaptive.onlyLowestRequested).thenReturn(true)
        `when`(adaptive.getFormat(1)).thenReturn(low)
        `when`(adaptive.getFormat(0)).thenReturn(group.getFormat(1))
        `when`(adaptive.selectedIndexInTrackGroup).thenReturn(0)
        child.loading = true
        return shortPeriod().also(::start)
    }

    @Test fun dashQueueRewindsCompletedVideoReadAheadBeforeReattaching() {
        val period = lowLookahead()
        val before = streams.clone()
        streams[0]!!.skipData(100L)
        child.loading = false
        child.buffered = C.TIME_END_OF_SOURCE
        revision++
        assertTrue(period.detachVideo())
        assertEquals(listOf(0L), child.seeks)
        val next = arrayOfNulls<SampleStream>(2)
        val reset = BooleanArray(2)
        period.selectTracks(arrayOf(limit, audio), BooleanArray(2), next, reset, 0L)
        assertContentEquals(before, next)
        assertContentEquals(booleanArrayOf(true, true), reset)
    }

    @Test fun dashQueueDeclinesFailedRewindAndPartiallyConsumedVideo() {
        for (complete in listOf(false, true)) {
            val period = lowLookahead()
            streams[0]!!.skipData(100L)
            child.loading = false
            child.buffered = if (complete) C.TIME_END_OF_SOURCE else 1_000_000L
            child.rewindResult = 200L
            revision++
            assertTrue(period.detachVideo())
            assertNull(child.primary)
            assertEquals(if (complete) 1 else 0, child.seeks.size)
        }
    }

    @Test fun dashQueueKeepsCappedLookaheadOnlyForMatchingShortPeriod() {
        for (case in listOf("same", "long", "audio", "fixedHigh")) {
            val period = shortPeriod(if (case == "long") 4_000_001L else 4_000_000L)
            period.selectTracks(arrayOf(limit, audio), BooleanArray(2), streams, BooleanArray(2), 0L)
            val before = streams.clone()
            revision++
            assertTrue(period.detachVideo())
            val next = arrayOfNulls<SampleStream>(2)
            val video = if (case == "fixedHigh") FixedTrackSelection(group, 1) else adaptive
            period.selectTracks(arrayOf(video, audio.takeUnless { case == "audio" }),
                BooleanArray(2), next, BooleanArray(2), 0L)
            if (case == "same") {
                assertContentEquals(before, next)
                assertSame(limit, child.primary)
            } else {
                assertNotSame(before[0], next[0], case)
                assertSame(video, child.primary, case)
            }
        }
    }

    @Test fun dashPartialChecksSingleTrackReserveAfterRewind() {
        for (after in listOf(0L, 500_000L, 1_000_000L, 1_500_000L, C.TIME_END_OF_SOURCE)) {
            val period = shortPeriod()
            period.selectTracks(arrayOf(limit, audio), BooleanArray(2), streams, BooleanArray(2), 0L)
            val before = streams.clone()
            child.loading = true
            child.buffered = 1_000_000L
            child.bufferedAfterSeek = after
            streams[0]!!.skipData(200_000L)
            revision++
            assertTrue(period.detachVideo())
            assertEquals(0L, child.seeks.last())
            val next = arrayOfNulls<SampleStream>(2)
            period.selectTracks(arrayOf(adaptive, audio), BooleanArray(2), next, BooleanArray(2), 0L)
            if (after == C.TIME_END_OF_SOURCE || after >= 1_000_000L) {
                assertContentEquals(before, next)
                assertSame(limit, child.primary)
            } else {
                assertNotSame(before[0], next[0])
                assertSame(adaptive, child.primary)
            }
        }
    }

    @Test fun dashResumeChecksAdaptiveLookaheadLoadBoundsBeforeRewind() {
        for (nextUs in listOf(0L, 3_999_999L, 4_000_001L)) {
            val period = lowLookahead()
            streams[0]!!.skipData(100L)
            child.buffered = 3_708_333L
            child.nextUs = nextUs
            revision++
            assertTrue(period.detachVideo())
            assertEquals(nextUs == 3_999_999L, period.hasShortLowQueue)
        }
        assertEquals(listOf(0L), child.seeks)
    }

    @Test fun dashResumeUsesEquivalentTwoTrackGroupOnlyWhenItStillIncludesLow() {
        val high = group.getFormat(1)
        val equalGroup = mockStatic(android.text.TextUtils::class.java).use { TrackGroup("video", low, high) }
        val reversed = mockStatic(android.text.TextUtils::class.java).use { TrackGroup("video", high, low) }
        for (case in listOf("same", "reversed", "missing")) {
            val period = shortPeriod()
            period.selectTracks(arrayOf(limit, audio), BooleanArray(2), streams, BooleanArray(2), 0L)
            val before = streams[0]
            revision++
            assertTrue(period.detachVideo())
            val next = mock(ExoTrackSelection::class.java)
            `when`(next.trackGroup).thenReturn(if (case == "reversed") reversed else equalGroup)
            `when`(next.length()).thenReturn(2)
            `when`(next.indexOf(0)).thenReturn(if (case == "missing") C.INDEX_UNSET else 1)
            val attached = arrayOfNulls<SampleStream>(2)
            period.selectTracks(arrayOf(next, audio), BooleanArray(2), attached, BooleanArray(2), 0L)
            if (case == "same") {
                assertSame(before, attached[0])
                assertSame(limit, child.primary)
            } else {
                assertNotSame(before, attached[0])
                assertSame(next, child.primary)
            }
        }
    }

    @Test fun dashQueueExtraSlotRequiresShortLowVideoAndUnreadAudio() {
        val period = lowLookahead()
        revision++
        assertTrue(period.detachVideo(requireShortLow = true))
        assertTrue(period.hasShortLowQueue)
        val mixed = lowLookahead()
        `when`(adaptive.onlyLowestRequested).thenReturn(false)
        revision++
        assertFalse(mixed.detachVideo(requireShortLow = true))
        val consumed = lowLookahead()
        streams[1]!!.skipData(0L)
        revision++
        assertFalse(consumed.detachVideo(requireShortLow = true))
    }

    @Test fun `reserve handoff keeps unread low video including the active download exactly once`() {
        val period = lowLookahead()
        child.buffered = 0L // First fragment is still in flight.
        val original = streams.clone()
        revision++
        assertTrue(period.detachVideo())
        assertSame(adaptive, child.primary)
        val next = arrayOfNulls<SampleStream>(2)
        val resets = BooleanArray(2)
        period.selectTracks(arrayOf(limit, audio), BooleanArray(2), next, resets, 0L)
        assertContentEquals(original, next)
        assertContentEquals(booleanArrayOf(true, true), resets)
        assertContentEquals(booleanArrayOf(true, true), child.retained)
        assertSame(low, child.primary?.selectedFormat)
        assertTrue(checkNotNull(child.primary).isTrackExcluded(0, 0))
        assertFalse(period.detachVideo())
    }

    @Test fun `reserve handoff releases video after a read or any higher request`() {
        for (read in listOf(true, false)) {
            val period = lowLookahead()
            val original = streams.clone()
            if (read) streams[0]!!.skipData(0L) else `when`(adaptive.onlyLowestRequested).thenReturn(false)
            revision++
            assertTrue(period.detachVideo())
            assertNull(child.primary)
            val next = arrayOfNulls<SampleStream>(2)
            period.selectTracks(arrayOf(limit, audio), BooleanArray(2), next, BooleanArray(2), 0L)
            assertNotSame(original[0], next[0])
            assertSame(original[1], next[1])
        }
    }

    @Test fun `reserve handoff declines a different tier audio or holder mapping`() {
        for (change in listOf("video", "audio", "mapping")) {
            val period = lowLookahead()
            val before = streams.clone()
            revision++
            assertTrue(period.detachVideo())
            if (change == "mapping") `when`(adaptive.getIndexInTrackGroup(0)).thenReturn(0)
            val target = if (change == "video") FixedTrackSelection(group, 1) else limit
            val sound = if (change == "audio") null else audio
            val next = arrayOfNulls<SampleStream>(2)
            period.selectTracks(arrayOf(target, sound), BooleanArray(2), next, BooleanArray(2), 0L)
            assertFalse(child.retained[0])
            assertNotSame(before[0], next[0])
            assertSame(target, child.primary)
        }
    }

    @Test fun `DASH declines empty or consumed streams`() {
        val period = dash()
        revision++
        child.buffered = 0L
        assertFalse(period.detachVideo())
        child.buffered = C.TIME_END_OF_SOURCE
        streams[1]!!.skipData(100L)
        assertFalse(period.detachVideo())
    }

    @Test fun `HLS does not retain video on an unrelated track change`() {
        val period = YlHlsSwitchPeriod(child) { revision }
        start(period)
        val old = child.primary
        period.selectTracks(arrayOf(limit, audio), booleanArrayOf(false, true), streams, BooleanArray(2), 2_000_000L)
        assertFalse(child.retained[0])
        assertNotEquals(old, child.primary)
    }

    @Test fun `DASH releases old audio when the requested track changes`() {
        val period = dash()
        revision++
        assertTrue(period.detachVideo())
        val next = arrayOfNulls<SampleStream>(2)
        val changed = mockStatic(android.text.TextUtils::class.java).use {
            FixedTrackSelection(TrackGroup("other", audio.selectedFormat), 0)
        }
        period.selectTracks(arrayOf(limit, changed), BooleanArray(2), next, BooleanArray(2), 0L)
        assertFalse(child.retained[1])
        assertNotSame(streams[1], next[1])
    }

    @Test fun `DASH seek invalidates the pending audio even if it has not been read`() {
        val period = dash()
        revision++
        period.seekToUs(100L)
        assertFalse(period.detachVideo())
    }

    @Test fun `DASH lookahead holds two unread periods on one deadline and expires the remainder`() {
        val source = mock(MediaSource::class.java)
        val current = MediaPeriodId("current", 1L)
        val second = MediaPeriodId("second", 1L)
        val third = MediaPeriodId("third", 1L)
        val ids = listOf(current, id, second, third)
        val children = ids.map { object : MediaPeriod by child {} }
        ids.forEachIndexed { i, key -> `when`(source.createPeriod(key, allocator, 0L)).thenReturn(children[i]) }
        val looper = mock(android.os.Looper::class.java)
        mockStatic(android.os.Looper::class.java).use { clock ->
            clock.`when`<android.os.Looper> { android.os.Looper.myLooper() }.thenReturn(looper)
            mockConstruction(android.os.Handler::class.java).use { handlers ->
                val owner = YlDashAudioHandoff(source) { revision }
                val periods = ids.map { owner.createPeriod(it, allocator, 0L).also(::start) }
                revision++
                periods.drop(1).forEach(owner::releasePeriod)
                verify(source, never()).releasePeriod(children[1])
                verify(source, never()).releasePeriod(children[2])
                verify(source).releasePeriod(children[3])
                val timer = handlers.constructed().last()
                val timeout = org.mockito.ArgumentCaptor.forClass(Runnable::class.java)
                verify(timer).postDelayed(timeout.capture(), eq(4_000L))
                val resumed = owner.createPeriod(id, allocator, 0L)
                assertSame(periods[1], resumed)
                val callback = mock(MediaPeriod.Callback::class.java)
                resumed.prepare(callback, 0L)
                verify(callback).onPrepared(resumed)
                timeout.value.run()
                verify(source).releasePeriod(children[2])
                verify(source, never()).releasePeriod(children[1])
                owner.releasePeriod(resumed)
                owner.releasePeriod(periods[0])
                children.forEach { verify(source).releasePeriod(it) }
            }
        }
    }
}
