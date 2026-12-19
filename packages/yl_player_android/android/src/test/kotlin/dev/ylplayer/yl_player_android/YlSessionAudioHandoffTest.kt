package dev.ylplayer.yl_player_android

import dev.ylplayer.yl_player_android.pigeon.*
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import kotlin.test.*

@OptIn(ExperimentalCoroutinesApi::class)
class YlSessionAudioHandoffTest {
    private class Handoff(dispatcher: CoroutineDispatcher) {
        val driver = RecordingAudioDriver()
        private val audio = YlAudioFocusCoordinator(driver)
        val player = SessionFixture(dispatcher, options = sessionOptions.copy(
            audioPolicy = AndroidAudioPolicy.PLUGIN_MANAGED_MEDIA_PLAYBACK
        ), audioFocus = { audio })
        val gate = CompletableDeferred<Unit>()
        val next = FakeSessionEngine()
        val old get() = player.engines.first()
        val coordinator get() = player.coordinator
        suspend fun start() {
            coordinator.load(request("old").withAutoplay(true))
        }
        fun replace(scope: CoroutineScope, preparing: Boolean = false): Deferred<AndroidLoadReply> {
            if (preparing) next.preparation = gate else next.activationAcknowledgement = gate
            player.next = next
            return scope.async { coordinator.load(request("next").withAutoplay(true)) }
        }
    }

    @Test fun unplugWhilePreparingPausesOldSourceBeforeReplacementIsReady() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        h.start()
        runCurrent()
        val load = h.replace(this, preparing = true)
        runCurrent()
        assertTrue(h.old.playing)
        h.driver.noisy!!()
        runCurrent()
        assertFalse(load.isCompleted)
        assertFalse(h.old.playing)
        assertEquals("abandon", h.driver.calls.last())
        h.gate.complete(Unit)
        load.await()
        runCurrent()
        assertEquals(0, h.next.playCalls)
        h.player.finish()
    }

    @Test fun unplugDuringActivationDoesNotAutoplayOnSpeakerUntilExplicitPlay() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        h.start()
        runCurrent()
        val load = h.replace(this)
        runCurrent()
        assertEquals(1, h.next.activationCalls)
        val stale = assertNotNull(h.driver.listener)
        h.driver.noisy!!()
        h.gate.complete(Unit)
        val id = load.await().sessionId
        runCurrent()
        stale(YlAudioFocusChange.GAIN)
        runCurrent()
        assertEquals(0, h.next.playCalls)
        assertEquals("abandon", h.driver.calls.last())
        h.coordinator.play(AndroidSessionCommand(id))
        runCurrent()
        assertTrue(h.next.playing)
        assertEquals(2, h.driver.calls.count { it == "request" })
        h.player.finish()
    }

    @Test fun permanentLossDoesNotReacquireForPendingLoadButAllowsLaterLoad() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        h.start()
        runCurrent()
        val load = h.replace(this)
        runCurrent()
        h.driver.listener!!(YlAudioFocusChange.LOSS)
        h.gate.complete(Unit)
        load.await()
        runCurrent()
        assertEquals(1, h.driver.calls.count { it == "request" })
        assertFalse(h.next.playing)
        h.coordinator.load(request("later").withAutoplay(true))
        runCurrent()
        assertTrue(h.player.engines.last().playing)
        h.player.finish()
    }

    @Test fun transientLossDelaysAutoplayUntilGainWithoutFailingNewSession() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        h.start()
        runCurrent()
        val load = h.replace(this)
        runCurrent()
        h.driver.listener!!(YlAudioFocusChange.LOSS_TRANSIENT)
        h.gate.complete(Unit)
        load.await()
        runCurrent()
        assertTrue(h.player.events.failures.isEmpty())
        assertEquals(0, h.next.playCalls)
        h.driver.listener!!(YlAudioFocusChange.GAIN)
        runCurrent()
        assertEquals(1, h.next.playCalls)
        assertFalse(h.old.playing)
        assertEquals(listOf("request", "register"), h.driver.calls)
        h.player.finish()
    }

    @Test fun transientGainAfterManualPauseDoesNotRestartReplacement() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        h.start()
        runCurrent()
        val load = h.replace(this, preparing = true)
        runCurrent()
        h.driver.listener!!(YlAudioFocusChange.LOSS_TRANSIENT)
        runCurrent()
        assertFalse(h.old.playing)
        h.gate.complete(Unit)
        val next = load.await()
        runCurrent()
        h.coordinator.pause(AndroidSessionCommand(next.sessionId))
        h.driver.listener!!(YlAudioFocusChange.GAIN)
        runCurrent()
        assertEquals(0, h.next.playCalls)
        assertEquals("abandon", h.driver.calls.last())
        h.player.finish()
    }

    @Test fun unplugDuringPeerRollbackSilencesRestoringSource() = runTest {
        checkPeerRollback(transient = false)
    }

    @Test fun gainDuringPeerRollbackResumesOnlyAfterTransientLoss() = runTest {
        checkPeerRollback(transient = true)
    }

    private suspend fun TestScope.checkPeerRollback(transient: Boolean) {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val leases = YlDecoderLeaseCoordinator(dispatcher) { testScheduler.currentTime }
        val h = Handoff(dispatcher)
        h.coordinator.bindLeases(leases)
        val peer = SessionFixture(dispatcher, 2)
        peer.coordinator.bindLeases(leases)
        h.start()
        runCurrent()
        h.old.restoreAcknowledgement = h.gate
        peer.next = FakeSessionEngine().apply {
            activationError = YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
        }
        val bad = async { runCatching { peer.coordinator.load(request("bad")) } }
        runCurrent()
        assertEquals(1, h.old.restores)
        assertTrue(h.old.playing)
        if (transient) h.driver.listener!!(YlAudioFocusChange.LOSS_TRANSIENT) else h.driver.noisy!!()
        runCurrent()
        assertFalse(h.old.playing)
        h.driver.listener!!(YlAudioFocusChange.GAIN)
        runCurrent()
        h.gate.complete(Unit)
        runCurrent()
        assertTrue(bad.await().isFailure)
        assertEquals(transient, h.old.playing)
        assertEquals(if (transient) "register" else "abandon", h.driver.calls.last())
        assertTrue(h.player.events.failures.isEmpty())
        h.player.finish()
        peer.finish()
    }

    @Test fun unplugDuringExplicitReacquisitionDoesNotReplayAfterRestoreReturns() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val leases = YlDecoderLeaseCoordinator(dispatcher) { testScheduler.currentTime }
        val h = Handoff(dispatcher)
        h.coordinator.bindLeases(leases)
        val peer = SessionFixture(dispatcher, 2)
        peer.coordinator.bindLeases(leases)
        val first = h.coordinator.load(request("old").withAutoplay(true))
        runCurrent()
        peer.coordinator.load(request("other"))
        h.old.restoreAcknowledgement = h.gate
        val play = async { h.coordinator.play(AndroidSessionCommand(first.sessionId)) }
        runCurrent()
        assertEquals(1, h.old.restores)
        h.driver.noisy!!()
        runCurrent()
        h.gate.complete(Unit)
        play.await()
        runCurrent()
        assertEquals(1, h.old.playCalls)
        assertFalse(h.old.playing)
        assertEquals("abandon", h.driver.calls.last())
        h.coordinator.play(AndroidSessionCommand(first.sessionId))
        assertTrue(h.old.playing)
        h.player.finish()
        peer.finish()
    }
}
