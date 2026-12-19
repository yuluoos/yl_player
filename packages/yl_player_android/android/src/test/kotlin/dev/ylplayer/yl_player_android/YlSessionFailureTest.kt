package dev.ylplayer.yl_player_android

import dev.ylplayer.yl_player_android.pigeon.*
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import kotlin.test.*

@OptIn(ExperimentalCoroutinesApi::class)
class YlSessionFailureTest {
    private val managed = sessionOptions.copy(audioPolicy = AndroidAudioPolicy.PLUGIN_MANAGED_MEDIA_PLAYBACK)

    @Test fun failedSeekKeepsTheHttpCauseAndReleasesFocusAndOutput() = runTest {
        val driver = RecordingAudioDriver()
        val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        val id = f.coordinator.load(request("old").withAutoplay(true)).sessionId
        runCurrent()
        val engine = f.engines.single()
        assertTrue(engine.playing)
        val listener = assertNotNull(driver.listener)
        engine.seekError = YlBoundaryException(YlFailureKind.NETWORK_FAILED, YlHttpStatusException(403))
        f.coordinator.seekTo(AndroidSeekCommand(id, 0))
        runCurrent()
        assertEquals("network.http_forbidden", f.events.failures.single().failure.code)
        assertEquals("abandon", driver.calls.last())
        assertFalse(engine.playing)
        assertEquals(1, engine.disposals)
        listener(YlAudioFocusChange.GAIN)
        f.coordinator.onBackground()
        runCurrent()
        f.coordinator.onForeground()
        runCurrent()
        assertEquals(0, engine.restores)
        assertEquals(1, engine.playCalls)
        assertEquals(AndroidPlaybackStatus.FAILED, f.coordinator.initialState.status)
        val fresh = f.coordinator.load(request("new").withAutoplay(true))
        runCurrent()
        assertTrue(f.engines.last().playing)
        assertEquals(fresh.sessionId, f.coordinator.initialState.sessionId)
        assertEquals(2, driver.calls.count { it == "request" })
        f.finish()
    }

    @Test fun engineFailureRejectsQueuedPlayAndNeverResurrectsOnForeground() = runTest {
        val driver = RecordingAudioDriver()
        val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        val id = f.coordinator.load(request("old")).sessionId
        val engine = f.engines.single()
        val gate = CompletableDeferred<Unit>()
        engine.seekCommandAcknowledgement = gate
        engine.onCancelReads = { gate.complete(Unit) }
        f.coordinator.seekTo(AndroidSeekCommand(id, 1000))
        runCurrent()
        val play = async { runCatching { f.coordinator.play(AndroidSessionCommand(id)) } }
        runCurrent()
        assertFalse(play.isCompleted)
        engine.emit(YlEngineEvent.Failed(YlFailureKind.DECODER_UNAVAILABLE))
        assertTrue(gate.isCompleted)
        runCurrent()
        val error = assertIs<YlBoundaryException>(play.await().exceptionOrNull())
        assertEquals(YlFailureKind.SESSION_STALE, error.kind)
        assertEquals(0, engine.playCalls)
        assertTrue(driver.calls.isEmpty())
        f.coordinator.onBackground()
        runCurrent()
        f.coordinator.onForeground()
        runCurrent()
        assertEquals(0, engine.restores)
        assertEquals(1, f.events.failures.size)
        f.finish()
    }

    @Test fun replacementAlreadyPreparingWaitsForFailedPredecessorWithoutRestoringIt() = runTest {
        val f = SessionFixture(StandardTestDispatcher(testScheduler))
        f.coordinator.load(request("old"))
        val old = f.engines.single()
        val release = CompletableDeferred<Unit>()
        old.release = release
        val prepare = CompletableDeferred<Unit>()
        val next = FakeSessionEngine().apply { preparation = prepare }
        f.next = next
        val replacement = async { f.coordinator.load(request("new")) }
        runCurrent()
        old.emit(YlEngineEvent.Failed(YlFailureKind.NETWORK_FAILED))
        prepare.complete(Unit)
        runCurrent()
        val activatedEarly = next.activationCalls
        release.complete(Unit)
        val fresh = replacement.await()
        assertEquals(0, activatedEarly)
        assertEquals(0, old.quiesces)
        assertEquals(1, old.disposals)
        assertEquals(fresh.sessionId, f.coordinator.initialState.sessionId)
        assertNull(f.coordinator.initialState.failure)
        f.finish()
    }

    @Test fun audioOnlyPeerCannotReinstateAnOwnerThatFailedDuringPreparation() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val leases = YlDecoderLeaseCoordinator(dispatcher) { 123L }
        val video = SessionFixture(dispatcher, playerId = 1)
        val audio = SessionFixture(dispatcher, playerId = 2)
        video.coordinator.bindLeases(leases)
        audio.coordinator.bindLeases(leases)
        video.coordinator.load(request("video"))
        val old = video.engines.single()
        val prepare = CompletableDeferred<Unit>()
        audio.next = FakeSessionEngine().apply {
            preparation = prepare
            onActivate = { needsExclusiveLease = false }
        }
        val load = async { audio.coordinator.load(request("audio")) }
        runCurrent()
        old.emit(YlEngineEvent.Failed(YlFailureKind.NETWORK_FAILED))
        runCurrent()
        assertEquals(1, old.disposals)
        prepare.complete(Unit)
        load.await()
        assertNull(leases.owner)
        assertEquals(0, old.quiesces)
        assertEquals(0, old.restores)
        assertEquals(AndroidPlaybackStatus.FAILED, video.coordinator.initialState.status)
        audio.finish()
        video.finish()
    }

    @Test fun stopAndCloseAwaitTheOriginalFailureRelease() = runTest {
        for (close in listOf(false, true)) {
            val f = SessionFixture(StandardTestDispatcher(testScheduler))
            f.coordinator.load(request("old"))
            val engine = f.engines.single()
            val release = CompletableDeferred<Unit>()
            engine.release = release
            engine.emit(YlEngineEvent.Failed(YlFailureKind.NETWORK_FAILED))
            runCurrent()
            val alreadyDisposing = engine.disposals
            val ending = if (close) f.coordinator.close() else async { f.coordinator.stop() }
            runCurrent()
            assertFalse(ending.isCompleted)
            assertEquals(0, f.output.releases)
            release.complete(Unit)
            ending.await()
            assertEquals(1, alreadyDisposing)
            assertEquals(1, engine.disposals)
            f.finish()
        }
    }
}
