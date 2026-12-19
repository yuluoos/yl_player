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

    @Test fun playWhilePreparingResumesCurrentVideoWithoutChangingReplacementAutoplay() = runTest {
        for (policy in AndroidAudioPolicy.entries) {
            val driver = RecordingAudioDriver()
            val focus = YlAudioFocusCoordinator(driver)
            val f = SessionFixture(StandardTestDispatcher(testScheduler),
                options = sessionOptions.copy(audioPolicy = policy), audioFocus = { focus })
            val old = f.coordinator.load(request("old"))
            val gate = CompletableDeferred<Unit>()
            f.next = FakeSessionEngine().apply { preparation = gate }
            val load = async { f.coordinator.load(request("new")) }
            runCurrent()
            val play = async { f.coordinator.play(AndroidSessionCommand(old.sessionId)) }
            runCurrent()
            assertFalse(load.isCompleted)
            assertTrue(play.isCompleted)
            play.await()
            assertTrue(f.engines.first().playing)
            gate.complete(Unit)
            val next = load.await()
            runCurrent()
            assertEquals(next.sessionId, f.coordinator.initialState.sessionId)
            assertFalse(f.engines.last().playing)
            assertEquals(0, f.engines.last().playCalls)
            if (policy == AndroidAudioPolicy.PLUGIN_MANAGED_MEDIA_PLAYBACK) {
                assertEquals(listOf("request", "register", "unregister", "abandon"), driver.calls)
            } else assertTrue(driver.calls.isEmpty())
            f.finish()
        }
    }

    @Test fun transientGainBeforeReplacementIsReadyResumesOldVideo() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        h.start()
        runCurrent()
        val load = h.replace(this, preparing = true)
        runCurrent()
        val focus = assertNotNull(h.driver.listener)
        focus(YlAudioFocusChange.LOSS_TRANSIENT)
        runCurrent()
        assertFalse(h.old.playing)
        focus(YlAudioFocusChange.GAIN)
        runCurrent()
        assertFalse(load.isCompleted)
        assertTrue(h.old.playing)
        assertEquals(2, h.old.playCalls)
        h.gate.complete(Unit)
        load.await()
        runCurrent()
        assertTrue(h.next.playing)
        assertEquals(1, h.next.playCalls)
        h.player.finish()
    }

    @Test fun seekBeforePlayWhilePreparingIsAppliedBeforePlaybackAndSurvivesLoadFailure() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        val id = h.coordinator.load(request("paused")).sessionId
        val seek = CompletableDeferred<Unit>()
        h.old.seekCommandAcknowledgement = seek
        h.next.prepareError = YlBoundaryException(YlFailureKind.NETWORK_FAILED)
        h.next.preparation = h.gate
        h.player.next = h.next
        val load = async { runCatching { h.coordinator.load(request("bad")) } }
        runCurrent()
        h.coordinator.seekTo(AndroidSeekCommand(id, 1200))
        val play = async { h.coordinator.play(AndroidSessionCommand(id)) }
        runCurrent()
        assertEquals(0, h.old.playCalls)
        assertFalse(play.isCompleted)
        seek.complete(Unit)
        runCurrent()
        assertFalse(load.isCompleted)
        assertEquals(1200L, h.old.position)
        assertTrue(h.old.playing)
        play.await()
        h.gate.complete(Unit)
        assertTrue(load.await().isFailure)
        runCurrent()
        assertEquals(id, h.coordinator.initialState.sessionId)
        assertEquals(1, h.old.playCalls)
        assertTrue(h.old.playing)
        h.player.finish()
    }

    @Test fun pauseWhileWaitingForSeekDuringPrepareWithdrawsPlay() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        val id = h.coordinator.load(request("paused")).sessionId
        val seek = CompletableDeferred<Unit>()
        h.old.seekCommandAcknowledgement = seek
        val load = h.replace(this, preparing = true)
        runCurrent()
        h.coordinator.seekTo(AndroidSeekCommand(id, 900))
        val play = async { h.coordinator.play(AndroidSessionCommand(id)) }
        runCurrent()
        h.coordinator.pause(AndroidSessionCommand(id))
        seek.complete(Unit)
        runCurrent()
        assertTrue(play.isCompleted)
        play.await()
        assertEquals(900L, h.old.position)
        assertEquals(0, h.old.playCalls)
        assertTrue(h.driver.calls.isEmpty())
        h.gate.complete(Unit)
        load.await()
        runCurrent()
        assertTrue(h.next.playing)
        h.player.finish()
    }

    @Test fun transferWaitsForPlayWorkerAndDoesNotRestartYieldedVideo() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        val id = h.coordinator.load(request("paused")).sessionId
        val load = h.replace(this, preparing = true)
        runCurrent()
        val volume = CompletableDeferred<Unit>()
        h.old.volumeAcknowledgement = volume
        val play = async { h.coordinator.play(AndroidSessionCommand(id)) }
        runCurrent()
        h.gate.complete(Unit)
        runCurrent()
        assertEquals(1, h.old.quiesces)
        assertEquals(0, h.next.activationCalls)
        assertFalse(load.isCompleted)
        volume.complete(Unit)
        play.await()
        load.await()
        runCurrent()
        assertEquals(0, h.old.playCalls)
        assertTrue(h.next.playing)
        h.player.finish()
    }

    @Test fun deniedPlayDuringPrepareDoesNotCauseRollbackToRequestFocusAgain() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        val id = h.coordinator.load(request("paused")).sessionId
        h.driver.granted = false
        h.next.preparation = h.gate
        h.next.activationError = YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
        h.player.next = h.next
        val load = async { runCatching { h.coordinator.load(request("bad")) } }
        runCurrent()
        val denied = assertFailsWith<YlBoundaryException> { h.coordinator.play(AndroidSessionCommand(id)) }
        assertEquals(YlFailureKind.RESOURCE_EXHAUSTED, denied.kind)
        h.gate.complete(Unit)
        val failure = load.await().exceptionOrNull()
        runCurrent()
        assertEquals(listOf("request"), h.driver.calls)
        assertEquals(YlFailureKind.DECODER_UNAVAILABLE, (failure as YlBoundaryException).kind)
        assertFalse(h.old.playing)
        assertTrue(h.player.events.failures.isEmpty())
        h.driver.granted = true
        h.coordinator.play(AndroidSessionCommand(id))
        assertTrue(h.old.playing)
        h.player.finish()
    }

    @Test fun deniedRepeatPlayDuringTransientLossStillResumesOnGain() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        h.start()
        runCurrent()
        val id = checkNotNull(h.coordinator.initialState.sessionId)
        val load = h.replace(this, preparing = true)
        runCurrent()
        val focus = assertNotNull(h.driver.listener)
        focus(YlAudioFocusChange.LOSS_TRANSIENT)
        runCurrent()
        val denied = assertFailsWith<YlBoundaryException> { h.coordinator.play(AndroidSessionCommand(id)) }
        assertEquals(YlFailureKind.RESOURCE_EXHAUSTED, denied.kind)
        assertFalse(h.old.playing)
        focus(YlAudioFocusChange.GAIN)
        runCurrent()
        assertTrue(h.old.playing)
        assertEquals(2, h.old.playCalls)
        h.gate.complete(Unit)
        load.await()
        runCurrent()
        assertEquals(1, h.next.playCalls)
        h.player.finish()
    }

    @Test fun muteReachesAudibleSourceDuringPrepareAndFollowsReplacement() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        h.start()
        runCurrent()
        val load = h.replace(this, preparing = true)
        runCurrent()
        h.coordinator.setVolume(0.0)
        runCurrent()
        assertFalse(load.isCompleted)
        assertTrue(h.old.playing)
        assertEquals(0.0, h.old.currentVolume)
        h.gate.complete(Unit)
        load.await()
        runCurrent()
        assertTrue(h.next.playing)
        assertEquals(0.0, h.next.currentVolume)
        h.player.finish()
    }

    @Test fun duckAndGainUpdateTheAudibleSourceWhilePreparing() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        h.start()
        runCurrent()
        val load = h.replace(this, preparing = true)
        runCurrent()
        val focus = assertNotNull(h.driver.listener)
        focus(YlAudioFocusChange.DUCK)
        runCurrent()
        assertEquals(0.2, h.old.currentVolume)
        h.coordinator.setVolume(0.4)
        runCurrent()
        assertEquals(0.08, h.old.currentVolume, 0.000001)
        focus(YlAudioFocusChange.GAIN)
        runCurrent()
        assertEquals(0.4, h.old.currentVolume)
        assertEquals(1, h.old.playCalls)
        assertFalse(load.isCompleted)
        h.gate.complete(Unit)
        load.await()
        runCurrent()
        assertEquals(0.4, h.next.currentVolume)
        h.player.finish()
    }

    @Test fun duckDuringPlayVolumeAcknowledgementDoesNotCancelPlayback() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        val id = h.coordinator.load(request("paused")).sessionId
        runCurrent()
        h.old.volumeAcknowledgement = h.gate
        val play = async { h.coordinator.play(AndroidSessionCommand(id)) }
        runCurrent()
        assertFalse(play.isCompleted)
        assertNotNull(h.driver.listener)(YlAudioFocusChange.DUCK)
        runCurrent()
        h.gate.complete(Unit)
        play.await()
        runCurrent()
        assertEquals(0.2, h.old.currentVolume)
        assertEquals(1, h.old.playCalls)
        assertTrue(h.old.playing)
        h.player.finish()
    }

    @Test fun duckAfterFocusReturnsCannotCancelPendingTransientResume() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        h.start()
        runCurrent()
        val focus = assertNotNull(h.driver.listener)
        focus(YlAudioFocusChange.LOSS_TRANSIENT)
        runCurrent()
        assertFalse(h.old.playing)
        focus(YlAudioFocusChange.GAIN)
        focus(YlAudioFocusChange.DUCK)
        runCurrent()
        assertEquals(0.2, h.old.currentVolume)
        assertTrue(h.old.playing)
        assertEquals(2, h.old.playCalls)
        h.player.finish()
    }

    @Test fun muteDuringForegroundRestoreDoesNotWaitForReadiness() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        h.start()
        runCurrent()
        h.coordinator.onBackground()
        runCurrent()
        h.old.restoreAcknowledgement = h.gate
        h.coordinator.onForeground()
        runCurrent()
        assertTrue(h.old.playing)
        h.coordinator.setVolume(0.0)
        runCurrent()
        assertEquals(0.0, h.old.currentVolume)
        assertFalse(h.gate.isCompleted)
        h.gate.complete(Unit)
        runCurrent()
        assertTrue(h.old.playing)
        assertEquals(0.0, h.old.currentVolume)
        h.player.finish()
    }

    @Test fun pendingMuteIsSettledBeforeTheNextDecoderActivates() = runTest {
        val f = SessionFixture(StandardTestDispatcher(testScheduler))
        f.coordinator.load(request("old").withAutoplay(true))
        runCurrent()
        val old = f.engines.single()
        val mute = CompletableDeferred<Unit>()
        old.volumeAcknowledgement = mute
        val preparing = CompletableDeferred<Unit>()
        val next = FakeSessionEngine().apply { preparation = preparing }
        f.next = next
        val load = async { f.coordinator.load(request("replacement").withAutoplay(true)) }
        runCurrent()
        f.coordinator.setVolume(0.0)
        preparing.complete(Unit)
        runCurrent()
        assertEquals(0.0, old.currentVolume)
        assertEquals(1, old.quiesces)
        assertEquals(0, next.activationCalls)
        assertFalse(load.isCompleted)
        mute.complete(Unit)
        load.await()
        runCurrent()
        assertTrue(next.playing)
        assertEquals(0.0, next.currentVolume)
        f.finish()
    }

    @Test fun volumeOnlyFocusChangesCannotUndoPauseDuringStart() = runTest {
        val h = Handoff(StandardTestDispatcher(testScheduler))
        val command = AndroidSessionCommand(h.coordinator.load(request("old")).sessionId)
        runCurrent()
        h.old.volumeAcknowledgement = h.gate
        val play = async { h.coordinator.play(command) }
        runCurrent()
        val focus = assertNotNull(h.driver.listener)
        focus(YlAudioFocusChange.DUCK)
        h.coordinator.pause(command)
        focus(YlAudioFocusChange.GAIN)
        h.gate.complete(Unit)
        play.await()
        runCurrent()
        assertFalse(h.old.playing)
        assertEquals(0, h.old.playCalls)
        assertEquals("abandon", h.driver.calls.last())
        h.player.finish()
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
