package dev.ylplayer.yl_player_android

import dev.ylplayer.yl_player_android.pigeon.*
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import kotlin.test.*

@OptIn(ExperimentalCoroutinesApi::class)
class YlSessionRestoreFailureTest {
    private class Players(dispatcher: CoroutineDispatcher) {
        val leases = YlDecoderLeaseCoordinator(dispatcher) { 100L }
        val driver = RecordingAudioDriver()
        private val focus = YlAudioFocusCoordinator(driver)
        val first = SessionFixture(dispatcher, 1,
            options = sessionOptions.copy(audioPolicy = AndroidAudioPolicy.PLUGIN_MANAGED_MEDIA_PLAYBACK),
            audioFocus = { focus }).also { it.coordinator.bindLeases(leases) }
        val peer = SessionFixture(dispatcher, 2).also { it.coordinator.bindLeases(leases) }
        val old get() = first.engines.first()
        suspend fun displace(): AndroidSessionCommand {
            val a = first.coordinator.load(request("first"))
            first.coordinator.play(AndroidSessionCommand(a.sessionId))
            old.position = 1_234L
            val b = peer.coordinator.load(request("peer"))
            peer.coordinator.play(AndroidSessionCommand(b.sessionId))
            assertTrue(peer.engines.single().playing)
            assertEquals("abandon", driver.calls.last())
            return AndroidSessionCommand(a.sessionId)
        }
        suspend fun close() { first.finish(); peer.finish() }
    }

    @Test fun failedReplayRetiresOnlyTheBrokenSessionAndKeepsTheOriginalError() = runTest {
        for (callback in listOf(false, true)) {
            val p = Players(StandardTestDispatcher(testScheduler))
            val play = p.displace()
            val peerOwner = p.leases.owner
            val failure = YlHttpStatusException(403)
            p.old.onRestore = {
                if (!callback) throw YlBoundaryException(YlFailureKind.NETWORK_FAILED, failure)
                p.old.emit(YlEngineEvent.Failed(YlFailureKind.NETWORK_FAILED, failure))
                p.old.emit(YlEngineEvent.Snapshot(YlEngineSnapshot(status = AndroidPlaybackStatus.PLAYING)))
            }
            val error = assertFailsWith<YlBoundaryException> { p.first.coordinator.play(play) }
            runCurrent()
            assertEquals("network.http_forbidden", YlFailureMapper().toMessage(error).code)
            assertEquals(AndroidPlaybackStatus.FAILED, p.first.coordinator.initialState.status)
            assertEquals("network.http_forbidden", p.first.events.failures.single().failure.code)
            assertEquals("abandon", p.driver.calls.last())
            assertSame(peerOwner, p.leases.owner)
            assertTrue(p.peer.engines.single().playing)
            assertEquals(YlFailureKind.SESSION_STALE,
                assertFailsWith<YlBoundaryException> { p.first.coordinator.play(play) }.kind)
            assertEquals(1, p.old.restores)
            val fresh = p.first.coordinator.load(request("fresh").withAutoplay(true))
            runCurrent()
            assertEquals(fresh.sessionId, p.first.coordinator.initialState.sessionId)
            assertNull(p.first.coordinator.initialState.failure)
            assertTrue(p.first.engines.last().playing)
            assertEquals(1, p.old.disposals)
            p.close()
        }
    }

    @Test fun failedForegroundCallbackDoesNotPublishReadyOrLeakAudioFocus() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        p.first.coordinator.load(request("first").withAutoplay(true))
        runCurrent()
        p.first.coordinator.onBackground()
        runCurrent()
        p.old.onRestore = {
            p.old.emit(YlEngineEvent.Failed(YlFailureKind.SOURCE_MISSING))
            p.old.emit(YlEngineEvent.Snapshot(YlEngineSnapshot(status = AndroidPlaybackStatus.READY)))
        }
        p.first.coordinator.onForeground()
        runCurrent()
        assertEquals(AndroidPlaybackStatus.FAILED, p.first.coordinator.initialState.status)
        assertEquals(YlFailureKind.SOURCE_MISSING.code, p.first.events.failures.single().failure.code)
        assertEquals("abandon", p.driver.calls.last())
        assertEquals(1, p.old.disposals)
        assertNull(p.leases.owner)
        p.close()
    }

    @Test fun failedRollbackCannotPublishAHealthySnapshot() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        p.first.coordinator.load(request("first").withAutoplay(true))
        runCurrent()
        p.old.onRestore = { p.old.emit(YlEngineEvent.Failed(YlFailureKind.SOURCE_MISSING)) }
        p.first.next = FakeSessionEngine().apply {
            activationError = YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
        }
        assertFailsWith<YlBoundaryException> { p.first.coordinator.load(request("bad")) }
        runCurrent()
        assertEquals(AndroidPlaybackStatus.FAILED, p.first.coordinator.initialState.status)
        assertEquals(YlFailureKind.SOURCE_MISSING.code, p.first.events.failures.single().failure.code)
        assertEquals("abandon", p.driver.calls.last())
        assertNull(p.leases.owner)
        assertEquals(1, p.old.disposals)
        p.close()
    }

    @Test fun backgroundDuringRollbackDoesNotCarryLateErrorsIntoForeground() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        p.first.coordinator.load(request("first").withAutoplay(true))
        runCurrent()
        val gate = CompletableDeferred<Unit>()
        p.old.restoreAcknowledgement = gate
        p.peer.next = FakeSessionEngine().apply {
            activationError = YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
        }
        val attempt = async { runCatching { p.peer.coordinator.load(request("bad")) } }
        runCurrent()
        assertEquals(1, p.old.restores)
        p.first.coordinator.onBackground()
        runCurrent()
        gate.complete(Unit)
        runCurrent()
        assertTrue(attempt.await().isFailure)
        p.old.emit(YlEngineEvent.Failed(YlFailureKind.SOURCE_MISSING))
        runCurrent()
        p.first.coordinator.onForeground()
        runCurrent()
        assertEquals(2, p.old.restores)
        assertTrue(p.first.events.failures.isEmpty())
        assertEquals(0, p.old.disposals)
        assertTrue(p.old.playing)
        p.close()
    }

    @Test fun failureBeforeRestoreBeginsLeavesDisplacedPlayerAvailableForRetry() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        val play = p.displace()
        p.peer.engines.single().quiesceError = YlBoundaryException(YlFailureKind.PLATFORM_FAILURE)
        assertFailsWith<YlBoundaryException> { p.first.coordinator.play(play) }
        runCurrent()
        assertEquals(0, p.old.restores)
        assertEquals(0, p.old.disposals)
        assertTrue(p.first.events.failures.isEmpty())
        p.first.coordinator.play(play)
        assertTrue(p.old.playing)
        p.close()
    }

    @Test fun deniedFocusDoesNotDestroyAnUntouchedEngine() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        val play = p.displace()
        p.driver.granted = false
        val denied = assertFailsWith<YlBoundaryException> { p.first.coordinator.play(play) }
        assertEquals(YlFailureKind.RESOURCE_EXHAUSTED, denied.kind)
        assertEquals(0, p.old.restores)
        assertEquals(0, p.old.disposals)
        assertTrue(p.first.events.failures.isEmpty())
        assertTrue(p.peer.engines.single().playing)
        p.driver.granted = true
        p.first.coordinator.play(play)
        assertTrue(p.old.playing)
        p.close()
    }

    @Test fun callbackDuringVolumeRestoreVetoesCommit() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        val play = p.displace()
        val volume = CompletableDeferred<Unit>()
        p.old.volumeAcknowledgement = volume
        val started = CompletableDeferred<Unit>()
        p.old.volumeAssigned = started
        val attempt = async { runCatching { p.first.coordinator.play(play) } }
        runCurrent()
        assertTrue(started.isCompleted)
        p.old.emit(YlEngineEvent.Failed(YlFailureKind.DECODER_UNAVAILABLE))
        volume.complete(Unit)
        runCurrent()
        val error = assertIs<YlBoundaryException>(attempt.await().exceptionOrNull())
        assertEquals(YlFailureKind.DECODER_UNAVAILABLE, error.kind)
        assertEquals(error.kind.code, p.first.events.failures.single().failure.code)
        assertTrue(p.peer.engines.single().playing)
        assertEquals(1, p.old.disposals)
        p.close()
    }

    @Test fun cancelledExplicitRestoreReleasesFocusButCanResumeFromTheOriginalPoint() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        val play = p.displace()
        val gate = CompletableDeferred<Unit>()
        p.old.restoreAcknowledgement = gate
        val attempt = async { p.first.coordinator.play(play) }
        runCurrent()
        assertEquals(1, p.old.restores)
        p.old.position = 2_000L
        attempt.cancelAndJoin()
        runCurrent()
        assertEquals("abandon", p.driver.calls.last())
        assertTrue(p.peer.engines.single().playing)
        assertEquals(0, p.old.disposals)
        assertTrue(p.first.events.failures.isEmpty())
        gate.complete(Unit)
        p.first.coordinator.play(play)
        assertTrue(p.old.playing)
        assertEquals(1_234L, p.old.position)
        p.close()
    }

    @Test fun anotherPlayerWinningDuringForegroundRestoreDoesNotFailTheLoser() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        val first = p.first.coordinator.load(request("a").withAutoplay(true))
        runCurrent()
        p.first.coordinator.onBackground()
        runCurrent()
        val gate = CompletableDeferred<Unit>()
        p.old.restoreAcknowledgement = gate
        p.first.coordinator.onForeground()
        runCurrent()
        assertEquals(1, p.old.restores)
        p.peer.coordinator.load(request("b").withAutoplay(true))
        runCurrent()
        assertEquals(0, p.old.disposals)
        assertTrue(p.first.events.failures.isEmpty())
        assertTrue(p.peer.engines.single().playing)
        assertEquals("abandon", p.driver.calls.last())
        gate.complete(Unit)
        p.first.coordinator.play(AndroidSessionCommand(first.sessionId))
        assertTrue(p.old.playing)
        p.close()
    }
}
