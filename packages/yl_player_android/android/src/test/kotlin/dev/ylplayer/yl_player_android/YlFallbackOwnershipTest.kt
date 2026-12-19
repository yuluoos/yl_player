package dev.ylplayer.yl_player_android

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
