package dev.ylplayer.yl_player_android

import dev.ylplayer.yl_player_android.pigeon.*
import kotlin.test.*
import android.os.SystemClock
import org.mockito.Mockito.*

class YlStateReducerTest {
    @Test fun `each terminal kind correlates state event and safe log without reusing a retry ID`() {
        val ids = mutableSetOf<String>()
        val lines = mutableListOf<String>()
        val mapper = YlFailureMapper(YlSafeDiagnostics(lines::add))
        val secret = "https://private.invalid/live?token=secret Authorization: Bearer private-value"
        for (kind in YlFailureKind.entries) {
            lines.clear()
            val events = SessionEvents()
            val reducer = YlStateReducer(events, mapper, clockMs = { 200L })
            reducer.commit(YlSessionIdentity("a1-s1", "r1"), YlOutputIdentity(1, true))
            val retry = YlEngineEvent.Retry(1, 20, 100, YlFailureDescriptions.http(503))
            reducer.retry(retry)
            reducer.fail(kind, IllegalStateException(secret))
            reducer.retry(retry)
            reducer.fail(YlFailureKind.INTERNAL)

            val scheduled = events.retries.single().failure
            val terminal = events.failures.single().failure
            assertEquals(terminal, events.states.last().failure)
            assertEquals(terminal, reducer.state.failure)
            assertEquals(kind.code, terminal.code)
            assertEquals(kind.category, terminal.category)
            assertEquals(kind.retryable, terminal.retryable)
            assertEquals("network.http_status.503", scheduled.code)
            assertTrue(lines.first().contains("httpStatus=503"))
            assertEquals(2, lines.size)
            for ((failure, line) in listOf(scheduled, terminal).zip(lines)) {
                assertEquals(AndroidFailureScope.SESSION, failure.scope)
                assertTrue(failure.diagnosticId.isNotBlank() && ids.add(failure.diagnosticId))
                assertTrue(line.contains("diagnosticId=${failure.diagnosticId} "))
                assertTrue(line.contains("code=${failure.code} reason=${failure.message}"))
                for (marker in listOf("private", "secret", "Authorization", "https:", "IllegalStateException")) {
                    assertFalse(line.contains(marker) || failure.toString().contains(marker))
                }
            }
        }
    }

    @Test fun `failure shares the monotonic epoch of rendered frame and retry`() {
        val events = SessionEvents()
        val output = YlOutputIdentity(1, true)
        mockStatic(SystemClock::class.java).use { clock ->
            clock.`when`<Long> { SystemClock.elapsedRealtime() }.thenReturn(120L)
            val reducer = YlStateReducer(events)
            reducer.commit(YlSessionIdentity("a1-s1", "r1"), output)
            reducer.firstFrame(output, 100)
            reducer.retry(YlEngineEvent.Retry(1, 5, 110))
            reducer.fail(YlFailureKind.NETWORK_FAILED)
            assertEquals(listOf(100L, 110L, 120L), listOf(events.frames.single().occurredAtMs,
                events.retries.single().occurredAtMs, events.failures.single().occurredAtMs))
        }
    }
    @Test fun `output replacement rejects old public output without consuming the milestone`() {
        val events = SessionEvents()
        val reducer = YlStateReducer(events, clockMs = { 123L })
        reducer.commit(YlSessionIdentity("a1-s1", "r1"), YlOutputIdentity(1, true))
        reducer.updateOutput(YlOutputIdentity(2, true))
        reducer.firstFrame(YlOutputIdentity(1, true), 1)
        reducer.firstFrame(YlOutputIdentity(2, true), 2)
        assertEquals(2L, events.frames.single().occurredAtMs)
    }
    @Test fun `timeline metadata changes publish full state and metrics only snapshots use delta`() {
        val events = SessionEvents()
        val reducer = YlStateReducer(events, clockMs = { 123L })
        reducer.commit(YlSessionIdentity("a1-s1", "r1"), YlOutputIdentity(1, true))
        val initial = YlEngineSnapshot(status = AndroidPlaybackStatus.READY)
        reducer.snapshot(initial)
        reducer.snapshot(initial.copy(metrics = AndroidMetricsMessage(droppedVideoFrames = 3)))
        assertEquals(2, events.states.size)
        assertEquals(1, events.deltas.size)
        reducer.tick(emptyTimeline().copy(durationMs = 100, isSeekable = true), AndroidMetricsMessage())
        assertEquals(100L, events.states.last().timeline.durationMs)
        assertTrue(events.states.last().timeline.isSeekable)
    }
    @Test fun `semantic changes and timeline deltas each own consecutive revisions and sequences`() {
        val events = SessionEvents()
        val reducer = YlStateReducer(events, clockMs = { 123L })
        assertEquals(0, reducer.state.revision)
        assertEquals(0, reducer.state.sequence)
        reducer.commit(YlSessionIdentity("a1-s1", "r1"), YlOutputIdentity(1, true))
        reducer.snapshot(YlEngineSnapshot(status = AndroidPlaybackStatus.READY, timeline = emptyTimeline().copy(isSeekable = true)))
        reducer.tick(AndroidTimelineMessage(42, bufferedPositionMs = 99, isSeekable = true, isLive = false), AndroidMetricsMessage(droppedVideoFrames = 2))
        assertEquals(listOf(1L, 2L), events.states.map { it.revision })
        val delta = events.deltas.single()
        assertEquals(2L, delta.previousRevision)
        assertEquals(3L, delta.revision)
        assertEquals(3L, delta.sequence)
        assertEquals(42L, reducer.state.timeline.positionMs)
        reducer.snapshot(YlEngineSnapshot(status = AndroidPlaybackStatus.PLAYING))
        assertEquals(4L, events.states.last().revision)
        assertEquals(4L, events.states.last().sequence)
    }
    @Test fun `initial buffering remains loading and later buffering retains reached Ready`() {
        val reducer = YlStateReducer(SessionEvents(), clockMs = { 123L })
        reducer.commit(YlSessionIdentity("a1-s1", "r1"), YlOutputIdentity(1, true))
        reducer.snapshot(YlEngineSnapshot(status = AndroidPlaybackStatus.BUFFERING))
        assertEquals(AndroidPlaybackStatus.LOADING, reducer.state.status)
        reducer.snapshot(YlEngineSnapshot(status = AndroidPlaybackStatus.READY))
        reducer.snapshot(YlEngineSnapshot(status = AndroidPlaybackStatus.BUFFERING))
        assertEquals(AndroidPlaybackStatus.BUFFERING, reducer.state.status)
        reducer.commit(YlSessionIdentity("a1-s2", "r2"), YlOutputIdentity(1, true))
        reducer.snapshot(YlEngineSnapshot(status = AndroidPlaybackStatus.BUFFERING, reachedReady = true))
        assertEquals(AndroidPlaybackStatus.BUFFERING, reducer.state.status)
    }
    @Test fun `failures and public frame milestones deduplicate independently of state revisions`() {
        val events = SessionEvents()
        val reducer = YlStateReducer(events, clockMs = { 123L })
        val output = YlOutputIdentity(1, true)
        reducer.commit(YlSessionIdentity("a1-s1", "r1"), output)
        reducer.firstFrame(YlOutputIdentity(2, false), 1)
        repeat(2) { reducer.firstFrame(output, 2) }
        assertEquals(1, events.frames.size)
        repeat(2) { reducer.fail(YlFailureKind.NETWORK_FAILED) }
        assertEquals(1, events.failures.size)
        assertEquals(listOf(1L, 2L), events.states.map { it.revision })
        assertEquals(listOf(1L, 3L), events.states.map { it.sequence })
        assertEquals(4L, events.failures.single().sequence)
        assertEquals("r1", reducer.state.loadRequestId)
    }
}
