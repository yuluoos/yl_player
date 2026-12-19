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

    @Test fun pauseBeforePeerAcknowledgesDoesNotStealDecoder() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        val play = p.displace()
        val peer = p.peer.engines.single()
        val owner = p.leases.owner
        val released = CompletableDeferred<Unit>()
        peer.quiesceAcknowledgement = released
        val attempt = async { p.first.coordinator.play(play) }
        runCurrent()
        assertEquals(1, peer.quiesces)
        p.first.coordinator.pause(play)
        runCurrent()
        assertFalse(attempt.isCompleted)
        released.complete(Unit)
        attempt.await()
        runCurrent()
        assertSame(owner, p.leases.owner)
        assertTrue(peer.playing)
        assertEquals(0, p.old.restores)
        assertEquals(1, peer.restores)
        assertTrue(p.first.events.failures.isEmpty())
        p.first.coordinator.play(play)
        assertTrue(p.old.playing)
        assertEquals(1_234L, p.old.position)
        assertFalse(peer.playing)
        p.close()
    }

    @Test fun pauseDuringRestoreReturnsDecoderWithoutWaitingForVideoReadiness() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        val play = p.displace()
        val owner = p.leases.owner
        val ready = CompletableDeferred<Unit>()
        p.old.restoreAcknowledgement = ready
        val attempt = async { p.first.coordinator.play(play) }
        runCurrent()
        assertEquals(1, p.old.restores)
        p.first.coordinator.pause(play)
        runCurrent()
        assertTrue(attempt.isCompleted)
        attempt.await()
        assertSame(owner, p.leases.owner)
        assertTrue(p.peer.engines.single().playing)
        assertFalse(p.old.playing)
        assertEquals("abandon", p.driver.calls.last())
        assertEquals(0, p.old.disposals)
        ready.complete(Unit)
        runCurrent()
        assertSame(owner, p.leases.owner)
        p.first.coordinator.play(play)
        assertTrue(p.old.playing)
        p.close()
    }

    @Test fun pauseDuringForegroundReacquisitionLeavesPeerPlaying() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        val play = p.displace()
        val owner = p.leases.owner
        p.first.coordinator.onBackground()
        runCurrent()
        p.first.coordinator.play(play)
        p.old.restoreAcknowledgement = CompletableDeferred()
        p.first.coordinator.onForeground()
        runCurrent()
        assertEquals(1, p.old.restores)
        p.first.coordinator.pause(play)
        runCurrent()
        assertTrue(p.peer.engines.single().playing)
        assertSame(owner, p.leases.owner)
        assertTrue(p.first.events.failures.isEmpty())
        p.old.restoreAcknowledgement!!.complete(Unit)
        p.first.coordinator.play(play)
        assertTrue(p.old.playing)
        assertFalse(p.old.backgrounded)
        p.close()
    }

    @Test fun pausingDisplacedSessionDoesNotCancelItsReplacementLoad() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        val old = p.displace()
        val gate = CompletableDeferred<Unit>()
        p.first.next = FakeSessionEngine().apply { preparation = gate }
        val pending = async { p.first.coordinator.load(request("replacement").withAutoplay(true)) }
        runCurrent()
        p.first.coordinator.pause(old)
        runCurrent()
        assertFalse(pending.isCompleted)
        assertTrue(p.peer.engines.single().playing)
        gate.complete(Unit)
        val next = pending.await()
        runCurrent()
        assertEquals(next.sessionId, p.leases.owner?.leaseId)
        assertTrue(p.first.engines.last().playing)
        assertEquals(0, p.old.restores)
        p.close()
    }

    @Test fun immediateRetryWaitsForCancelledTransferToRestorePeer() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        val play = p.displace()
        val peer = p.peer.engines.single()
        val rollback = CompletableDeferred<Unit>()
        peer.restoreAcknowledgement = rollback
        val ready = CompletableDeferred<Unit>()
        p.old.restoreAcknowledgement = ready
        val attempt = async { p.first.coordinator.play(play) }
        runCurrent()
        p.first.coordinator.pause(play)
        val retry = async { p.first.coordinator.play(play) }
        runCurrent()
        assertEquals(1, peer.restores)
        assertFalse(attempt.isCompleted)
        assertFalse(retry.isCompleted)
        assertEquals(1, p.old.restores)
        ready.complete(Unit)
        rollback.complete(Unit)
        attempt.await()
        retry.await()
        runCurrent()
        assertTrue(p.old.playing)
        assertEquals(2, p.old.restores)
        assertEquals(play.sessionId, p.leases.owner?.leaseId)
        assertTrue(p.first.events.failures.isEmpty())
        p.close()
    }

    @Test fun permanentAudioInterruptionAlsoWithdrawsPendingReacquisition() = runTest {
        for (change in listOf(YlAudioFocusChange.LOSS, YlAudioFocusChange.NOISY)) {
            val p = Players(StandardTestDispatcher(testScheduler))
            val play = p.displace()
            val peer = p.leases.owner
            p.old.restoreAcknowledgement = CompletableDeferred()
            val attempt = async { p.first.coordinator.play(play) }
            runCurrent()
            assertEquals(1, p.old.restores)
            if (change == YlAudioFocusChange.LOSS) p.driver.listener!!(change) else p.driver.noisy!!()
            runCurrent()
            assertTrue(attempt.isCompleted)
            attempt.await()
            assertSame(peer, p.leases.owner)
            assertTrue(p.peer.engines.single().playing)
            assertFalse(p.old.playing)
            assertEquals("abandon", p.driver.calls.last())
            assertTrue(p.first.events.failures.isEmpty())
            p.old.restoreAcknowledgement!!.complete(Unit)
            p.close()
        }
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

    private suspend fun TestScope.interruptedForeground(samePlayer: Boolean, prepareFails: Boolean) {
        val p = Players(StandardTestDispatcher(testScheduler))
        val c = p.first.coordinator
        val first = c.load(request("a").withAutoplay(true))
        runCurrent()
        p.old.position = 1_234L
        c.onBackground()
        runCurrent()
        val restore = CompletableDeferred<Unit>()
        p.old.restoreAcknowledgement = restore
        c.onForeground()
        runCurrent()
        assertEquals(1, p.old.restores)
        val target = if (samePlayer) p.first else p.peer
        val gate = CompletableDeferred<Unit>()
        val failure = YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
        target.next = FakeSessionEngine().apply {
            preparation = gate
            if (prepareFails) prepareError = failure else activationError = failure
        }
        val load = async { runCatching { target.coordinator.load(request("bad")) } }
        runCurrent()
        restore.complete(Unit)
        runCurrent()
        assertFalse(p.old.playing)
        assertEquals(1, p.old.restores)
        gate.complete(Unit)
        assertSame(failure, load.await().exceptionOrNull())
        runCurrent()
        assertEquals(first.sessionId, c.initialState.sessionId)
        assertTrue(p.first.events.failures.isEmpty())
        assertEquals(2, p.old.restores)
        assertTrue(p.old.playing)
        assertEquals(1_234L, p.old.position)
        assertFalse(p.old.backgrounded)
        assertEquals(first.sessionId, p.leases.owner?.leaseId)
        assertEquals("register", p.driver.calls.last())
        p.close()
    }

    @Test fun failedReplacementDuringForegroundRestoresOriginalSession() = runTest {
        interruptedForeground(samePlayer = true, prepareFails = true)
        interruptedForeground(samePlayer = true, prepareFails = false)
    }

    @Test fun failedPeerLoadDuringForegroundReturnsDecoderToInterruptedSession() = runTest {
        interruptedForeground(samePlayer = false, prepareFails = true)
        interruptedForeground(samePlayer = false, prepareFails = false)
    }

    @Test fun foregroundWaitsForAlreadyPendingPeerLoadAndRecoversIfItFails() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        p.first.coordinator.load(request("a").withAutoplay(true))
        runCurrent()
        p.first.coordinator.onBackground()
        runCurrent()
        val gate = CompletableDeferred<Unit>()
        p.peer.next = FakeSessionEngine().apply {
            preparation = gate
            prepareError = YlBoundaryException(YlFailureKind.NETWORK_FAILED)
        }
        val load = async { runCatching { p.peer.coordinator.load(request("b")) } }
        runCurrent()
        p.first.coordinator.onForeground()
        runCurrent()
        assertEquals(0, p.old.restores)
        assertFalse(load.isCompleted)
        gate.complete(Unit)
        assertTrue(load.await().isFailure)
        runCurrent()
        assertTrue(p.old.playing)
        assertFalse(p.old.backgrounded)
        p.close()
    }

    @Test fun pauseAndSeekDuringFailedReplacementOverrideInterruptedRestore() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        val c = p.first.coordinator
        val id = c.load(request("first").withAutoplay(true)).sessionId
        runCurrent()
        c.onBackground()
        runCurrent()
        p.old.restoreAcknowledgement = CompletableDeferred()
        c.onForeground()
        runCurrent()
        val gate = CompletableDeferred<Unit>()
        p.first.next = FakeSessionEngine().apply {
            preparation = gate
            prepareError = YlBoundaryException(YlFailureKind.NETWORK_FAILED)
        }
        val load = async { runCatching { c.load(request("bad")) } }
        runCurrent()
        p.old.restoreAcknowledgement!!.complete(Unit)
        c.pause(AndroidSessionCommand(id))
        c.seekTo(AndroidSeekCommand(id, 780))
        gate.complete(Unit)
        assertTrue(load.await().isFailure)
        runCurrent()
        assertEquals(id, p.leases.owner?.leaseId)
        assertFalse(p.old.playing)
        assertEquals(780L, p.old.position)
        assertEquals("abandon", p.driver.calls.last())
        c.play(AndroidSessionCommand(id))
        assertTrue(p.old.playing)
        p.close()
    }

    @Test fun successfulReplacementDoesNotReceiveThePreviousSessionsForegroundCallback() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        val c = p.first.coordinator
        c.load(request("old").withAutoplay(true))
        runCurrent()
        c.onBackground()
        runCurrent()
        val load = async { c.load(request("new")) }
        runCurrent()
        c.onForeground()
        val replacement = load.await()
        runCurrent()
        assertEquals(replacement.sessionId, c.initialState.sessionId)
        assertEquals(0, p.first.engines.last().foregroundCalls)
        assertEquals(0, p.old.restores)
        assertFalse(p.first.engines.last().playing)
        p.close()
    }

    @Test fun peerLoadResolvingToAudioLetsForegroundVideoResume() = runTest {
        val p = Players(StandardTestDispatcher(testScheduler))
        val first = p.first.coordinator.load(request("a").withAutoplay(true))
        runCurrent()
        p.first.coordinator.onBackground()
        runCurrent()
        val gate = CompletableDeferred<Unit>()
        p.peer.next = FakeSessionEngine().apply {
            preparation = gate
            onActivate = { needsExclusiveLease = false }
        }
        val load = async { p.peer.coordinator.load(request("audio").withAutoplay(true)) }
        runCurrent()
        p.first.coordinator.onForeground()
        runCurrent()
        assertEquals(0, p.old.restores)
        gate.complete(Unit)
        load.await()
        runCurrent()
        assertTrue(p.peer.engines.single().playing)
        assertTrue(p.old.playing)
        assertEquals(first.sessionId, p.leases.owner?.leaseId)
        p.close()
    }

    @Test fun leavingForegroundOrStoppingWhileWaitingCannotResurrectTheSession() = runTest {
        for (stop in listOf(false, true)) {
            val p = Players(StandardTestDispatcher(testScheduler))
            val c = p.first.coordinator
            c.load(request("a").withAutoplay(true))
            runCurrent()
            c.onBackground()
            runCurrent()
            val gate = CompletableDeferred<Unit>()
            p.peer.next = FakeSessionEngine().apply {
                preparation = gate
                prepareError = YlBoundaryException(YlFailureKind.NETWORK_FAILED)
            }
            val load = async { runCatching { p.peer.coordinator.load(request("b")) } }
            runCurrent()
            c.onForeground()
            runCurrent()
            if (stop) c.stop() else c.onBackground()
            gate.complete(Unit)
            assertTrue(load.await().isFailure)
            runCurrent()
            assertEquals(0, p.old.restores)
            assertFalse(p.old.playing)
            assertNull(p.leases.owner)
            if (!stop) {
                c.onForeground()
                runCurrent()
                assertTrue(p.old.playing)
                assertEquals(1, p.old.foregroundCalls)
            }
            p.close()
        }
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
