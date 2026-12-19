package dev.ylplayer.yl_player_android

import dev.ylplayer.yl_player_android.pigeon.AndroidPlaybackStatus
import dev.ylplayer.yl_player_android.pigeon.AndroidMetricsMessage
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import kotlin.test.*

@OptIn(ExperimentalCoroutinesApi::class)
class YlFallbackOwnershipTest {
    private class Fixture(dispatcher: CoroutineDispatcher) {
        val id = YlSessionIdentity("video", "source")
        val primary = FakeSessionEngine().apply { identity = id }
        val fallback = FakeSessionEngine().apply { identity = id }
        val output = FakeSessionOutput()
        val events = mutableListOf<YlEngineEvent>()
        var creations = 0
        val managed = YlManagedAndroidEngine(id, primary, { creations++; fallback }, dispatcher, clockMs = { 0 })
        suspend fun start() {
            managed.registerCallback { _, event -> events += event }
            managed.prepare()
            managed.activate(output)
            managed.play()
        }
        fun fail() = primary.emit(YlEngineEvent.Failed(YlFailureKind.DECODER_UNSUPPORTED))
    }

    @Test fun fallbackUsesTheFinalPrimaryPositionInsteadOfOldProgressOrStartupSnapshots() = runTest {
        val f = Fixture(StandardTestDispatcher(testScheduler))
        f.start()
        f.primary.emit(YlEngineEvent.Snapshot(YlEngineSnapshot(AndroidPlaybackStatus.PLAYING,
            timeline = emptyTimeline().copy(positionMs = 300))))
        f.primary.emit(YlEngineEvent.Tick(emptyTimeline().copy(positionMs = 3500), AndroidMetricsMessage()))
        f.primary.position = 3670
        f.events.clear()
        f.fallback.onActivate = {
            f.fallback.emit(YlEngineEvent.Tick(emptyTimeline(), AndroidMetricsMessage()))
            f.fallback.emit(YlEngineEvent.Snapshot(YlEngineSnapshot(AndroidPlaybackStatus.READY)))
        }
        f.fail()
        runCurrent()
        assertEquals(3670L, f.fallback.position)
        assertTrue(f.fallback.playing)
        assertEquals(1, f.events.filterIsInstance<YlEngineEvent.BackendChanged>().size)
        assertTrue(f.events.filterIsInstance<YlEngineEvent.Tick>().none { it.timeline.positionMs < 3670 })
        assertTrue(f.events.filterIsInstance<YlEngineEvent.Snapshot>().none { it.value.timeline.positionMs < 3670 })
        f.managed.dispose().await()
    }

    @Test fun fallbackWaitsForActivationBeforeApplyingASeekDuringRecovery() = runTest {
        val f = Fixture(StandardTestDispatcher(testScheduler))
        f.start()
        f.primary.position = 8100
        val opening = CompletableDeferred<Unit>()
        f.fallback.preparation = opening
        f.fail()
        runCurrent()
        val seek = async { f.managed.seekTo(1300) }
        runCurrent()
        val premature = seek.isCompleted
        val earlyPosition = f.fallback.position
        opening.complete(Unit)
        seek.await()
        runCurrent()
        assertFalse(premature)
        assertEquals(0L, earlyPosition)
        assertEquals(1300L, f.fallback.position)
        f.managed.dispose().await()
    }

    @Test fun audioSelectionCannotReachAnUnopenedFallbackOrSurviveStop() = runTest {
        val f = Fixture(StandardTestDispatcher(testScheduler))
        f.start()
        f.fallback.preparation = CompletableDeferred()
        f.fail()
        runCurrent()
        val request = async { runCatching { f.managed.selectAudioTrack("audio-old") } }
        runCurrent()
        val premature = request.isCompleted
        f.managed.cancelPendingReads()
        f.managed.stop()
        runCurrent()
        assertFalse(premature)
        assertTrue(request.await().isFailure)
        assertNull(f.fallback.currentTrack)
        assertTrue(f.events.isEmpty())
        f.managed.dispose().await()
    }

    @Test fun pausedFallbackKeepsThePositionReachedAfterAnEarlierSeek() = runTest {
        val f = Fixture(StandardTestDispatcher(testScheduler))
        f.start()
        f.managed.seekTo(2000)
        f.primary.position = 4500
        f.managed.pause()
        f.fail()
        runCurrent()
        assertEquals(4500L, f.fallback.position)
        assertFalse(f.fallback.playing)
        f.managed.dispose().await()
    }

    @Test fun stopWhileOpeningFallbackDoesNotSeekTheAbandonedDecoder() = runTest {
        val f = Fixture(StandardTestDispatcher(testScheduler))
        f.start()
        f.fallback.preparation = CompletableDeferred()
        f.fail()
        runCurrent()
        val seek = async { runCatching { f.managed.seekTo(2400) } }
        runCurrent()
        f.managed.cancelPendingReads()
        f.managed.stop()
        runCurrent()
        assertEquals(0L, f.fallback.position)
        assertTrue(seek.await().isFailure)
        assertTrue(f.events.isEmpty())
        f.managed.dispose().await()
    }

    @Test fun queuedFallbackCannotReclaimTheSameOutputAfterRestore() = runTest {
        val f = Fixture(StandardTestDispatcher(testScheduler))
        f.start()
        f.fail()
        val point = f.managed.quiesce()
        f.fail()
        f.managed.restore(point, f.output)
        runCurrent()
        assertEquals(0, f.creations)
        assertEquals(1, f.primary.restores)
        assertTrue(f.events.isEmpty())
        f.fail()
        runCurrent()
        assertEquals(1, f.fallback.activationCalls)
        assertTrue(f.fallback.playing)
        assertIs<YlEngineEvent.BackendChanged>(f.events.single())
        f.managed.dispose().await()
    }

    @Test fun shutdownBeforeDispatchPreventsLateFallbackCreation() = runTest {
        for (dispose in listOf(false, true)) {
            val f = Fixture(StandardTestDispatcher(testScheduler))
            f.start()
            f.fail()
            if (dispose) f.managed.dispose() else f.managed.stop()
            runCurrent()
            assertEquals(0, f.creations)
            assertTrue(f.events.isEmpty())
            f.managed.dispose().await()
        }
    }

    @Test fun transferCannotReturnWhileFallbackCanStillAttach() = runTest {
        val f = Fixture(StandardTestDispatcher(testScheduler))
        f.start()
        val ready = CompletableDeferred<Unit>()
        f.fallback.preparation = ready
        f.fail()
        runCurrent()
        assertEquals(1, f.creations)
        val handoff = async { f.managed.quiesce() }
        runCurrent()
        val early = handoff.isCompleted
        ready.complete(Unit)
        val point = handoff.await()
        runCurrent()
        assertFalse(early)
        assertFalse(f.fallback.playing)
        assertEquals(1, f.fallback.quiesces)
        assertTrue(point.playbackIntended)
        f.managed.dispose().await()
    }

    @Test fun stopDuringPrepareCannotActivateOrAnnounceFallback() = runTest {
        val f = Fixture(StandardTestDispatcher(testScheduler))
        f.start()
        val ready = CompletableDeferred<Unit>()
        f.fallback.preparation = ready
        f.fail()
        runCurrent()
        assertEquals(1, f.creations)
        f.managed.cancelPendingReads()
        f.managed.stop()
        ready.complete(Unit)
        runCurrent()
        assertEquals(0, f.fallback.activationCalls)
        assertTrue(f.events.isEmpty())
        f.managed.dispose().await()
    }

    @Test fun failedRecoveryCannotAcknowledgeAConcurrentHandoff() = runTest {
        val f = Fixture(StandardTestDispatcher(testScheduler))
        f.start()
        val ready = CompletableDeferred<Unit>()
        val error = YlBoundaryException(YlFailureKind.NETWORK_FAILED)
        f.fallback.preparation = ready
        f.fallback.prepareError = error
        f.fail()
        runCurrent()
        val handoff = async { runCatching { f.managed.quiesce() } }
        runCurrent()
        ready.complete(Unit)
        assertSame(error, handoff.await().exceptionOrNull())
        assertSame(error, assertIs<YlEngineEvent.Failed>(f.events.single()).cause)
        assertEquals(0, f.fallback.quiesces)
        f.managed.dispose().await()
    }

    @Test fun activationAndCallbackFailureCannotRetryAnUnsafeDetach() = runTest {
        val f = Fixture(StandardTestDispatcher(testScheduler))
        f.primary.onActivate = { f.fail() }
        f.primary.activationError = YlBoundaryException(YlFailureKind.DECODER_UNSUPPORTED)
        val error = YlBoundaryException(YlFailureKind.PLATFORM_FAILURE)
        f.primary.quiesceError = error
        assertSame(error, assertFailsWith<YlBoundaryException> { f.start() })
        runCurrent()
        assertEquals(1, f.primary.quiesces)
        assertEquals(0, f.creations)
        assertTrue(f.events.isEmpty())
        f.managed.dispose().await()
    }

    @Test fun unacknowledgedPrimaryDetachCannotStartFallback() = runTest {
        val f = Fixture(StandardTestDispatcher(testScheduler))
        f.start()
        val error = YlBoundaryException(YlFailureKind.PLATFORM_FAILURE)
        f.primary.quiesceError = error
        f.fail()
        runCurrent()
        assertEquals(0, f.fallback.activationCalls)
        assertSame(error, assertIs<YlEngineEvent.Failed>(f.events.single()).cause)
        f.managed.dispose().await()
    }
}
