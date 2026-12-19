package dev.ylplayer.yl_player_android

import dev.ylplayer.yl_player_android.pigeon.*
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import kotlin.test.*

@OptIn(ExperimentalCoroutinesApi::class)
class YlStopReleaseTest {
    @Test fun stopOrCloseGivesUpAudioFocusBeforeTheDecoderFinishes() = runTest {
        for (closing in listOf(false, true)) {
            val driver = RecordingAudioDriver()
            val focus = YlAudioFocusCoordinator(driver)
            val f = SessionFixture(StandardTestDispatcher(testScheduler),
                options = sessionOptions.copy(audioPolicy = AndroidAudioPolicy.PLUGIN_MANAGED_MEDIA_PLAYBACK),
                audioFocus = { focus })
            f.coordinator.load(request("video").withAutoplay(true))
            runCurrent()
            val engine = f.engines.single()
            assertTrue(engine.playing)
            val release = CompletableDeferred<Unit>()
            engine.release = release
            val done = if (closing) f.coordinator.close() else async { f.coordinator.stop() }
            runCurrent()
            try {
                assertFalse(done.isCompleted)
                assertEquals(0, f.output.releases)
                assertEquals("abandon", driver.calls.last())
            } finally {
                release.complete(Unit)
                done.await()
                f.finish()
            }
            assertEquals(1, driver.calls.count { it == "abandon" })
        }
    }

    @Test fun slowStopReportsResourceFailureWithoutRecyclingAnUnacknowledgedOutput() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val leases = YlDecoderLeaseCoordinator(dispatcher) { testScheduler.currentTime }
        val f = SessionFixture(dispatcher, 1).also { it.coordinator.bindLeases(leases) }
        val peer = SessionFixture(dispatcher, 2).also { it.coordinator.bindLeases(leases) }
        f.coordinator.load(request("old"))
        val old = f.engines.single()
        val owner = assertNotNull(leases.owner)
        val release = CompletableDeferred<Unit>()
        old.release = release
        val stop = async { runCatching { f.coordinator.stop() } }
        runCurrent()
        val retry = async { runCatching { f.coordinator.stop() } }
        val local = async { runCatching { f.coordinator.load(request("local")) } }
        val remote = async { runCatching { peer.coordinator.load(request("peer")) } }
        try {
            advanceTimeBy(4999)
            assertFalse(stop.isCompleted)
            advanceTimeBy(1)
            runCurrent()
            for (result in listOf(stop, retry, local, remote)) {
                assertTrue(result.isCompleted, "Caller stuck behind an unacknowledged release")
                val error = assertIs<YlBoundaryException>(result.await().exceptionOrNull())
                assertEquals(YlFailureKind.RESOURCE_EXHAUSTED, error.kind)
            }
            assertFalse(release.isCompleted)
            assertSame(owner, leases.owner)
            assertEquals(0, f.output.releases)
            assertEquals(AndroidPlaybackStatus.IDLE, f.coordinator.initialState.status)
            assertEquals(1, old.disposals)
            assertTrue(peer.engines.none { it.activationCalls > 0 })
            assertEquals(1, f.engines.size)
        } finally {
            release.complete(Unit)
            runCurrent()
        }
        val fresh = f.coordinator.load(request("fresh"))
        assertEquals(fresh.sessionId, f.coordinator.initialState.sessionId)
        assertEquals(1, old.disposals)
        f.finish()
        peer.finish()
    }

    @Test fun closeAfterStopTimeoutStillNeedsTheOriginalAcknowledgement() = runTest {
        val f = SessionFixture(StandardTestDispatcher(testScheduler))
        f.coordinator.load(request("old"))
        val old = f.engines.single()
        val release = CompletableDeferred<Unit>()
        old.release = release
        val stop = async { runCatching { f.coordinator.stop() } }
        try {
            advanceTimeBy(5001)
            assertTrue(stop.isCompleted)
            assertEquals(YlFailureKind.RESOURCE_EXHAUSTED,
                assertIs<YlBoundaryException>(stop.await().exceptionOrNull()).kind)
            val closed = f.coordinator.close()
            advanceTimeBy(10000)
            assertFalse(closed.isCompleted)
            assertEquals(0, f.output.releases)
            assertEquals(1, old.disposals)
        } finally {
            release.complete(Unit)
            f.finish()
        }
        assertEquals(1, f.output.releases)
        assertEquals(1, old.disposals)
    }
}
