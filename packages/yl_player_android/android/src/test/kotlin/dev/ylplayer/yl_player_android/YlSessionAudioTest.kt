package dev.ylplayer.yl_player_android

import dev.ylplayer.yl_player_android.pigeon.*
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import kotlin.test.*

@OptIn(ExperimentalCoroutinesApi::class)
class YlSessionAudioTest {
    private val managed = sessionOptions.copy(audioPolicy = AndroidAudioPolicy.PLUGIN_MANAGED_MEDIA_PLAYBACK)
    private val finished = YlEngineSnapshot(
        status = AndroidPlaybackStatus.COMPLETED,
        timeline = AndroidTimelineMessage(4000, 4000, 4000, true, false),
    )

    @Test fun `late controls and end seeks cannot reclaim focus or prime a later seek`() = runTest {
        val driver = RecordingAudioDriver()
        val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        val id = f.coordinator.load(request("finished").withAutoplay(true)).sessionId
        runCurrent()
        val engine = f.engines.single()
        engine.position = 4000
        engine.emit(YlEngineEvent.Snapshot(finished))
        val calls = driver.calls.toList()
        repeat(2) { f.coordinator.play(AndroidSessionCommand(id)) }
        f.coordinator.pause(AndroidSessionCommand(id))
        f.coordinator.seekTo(AndroidSeekCommand(id, 4000))
        f.coordinator.seekTo(AndroidSeekCommand(id, 5000))
        runCurrent()
        assertEquals(calls, driver.calls)
        assertEquals(1, engine.playCalls)
        assertEquals(4000L, engine.position)
        assertEquals(AndroidPlaybackStatus.COMPLETED, f.coordinator.initialState.status)
        f.coordinator.seekTo(AndroidSeekCommand(id, 0))
        f.coordinator.play(AndroidSessionCommand(id))
        runCurrent()
        assertEquals(0L, engine.position)
        assertEquals(2, engine.playCalls)
        assertEquals(2, driver.calls.count { it == "request" })
        f.finish()
    }

    @Test fun `restoring a finished session keeps its final position and does not replay`() = runTest {
        val driver = RecordingAudioDriver()
        val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        val id = f.coordinator.load(request("finished").withAutoplay(true)).sessionId
        runCurrent()
        val engine = f.engines.single()
        engine.position = 4000
        engine.emit(YlEngineEvent.Snapshot(finished))
        engine.onRestore = { engine.emit(YlEngineEvent.Snapshot(YlEngineSnapshot(status = AndroidPlaybackStatus.PAUSED))) }
        f.coordinator.onBackground()
        runCurrent()
        f.coordinator.play(AndroidSessionCommand(id))
        f.coordinator.onForeground()
        runCurrent()
        assertEquals(0, engine.restores)
        assertFalse(engine.playing)
        assertEquals(1, driver.calls.count { it == "request" })
        assertEquals(AndroidPlaybackStatus.COMPLETED, f.coordinator.initialState.status)
        assertEquals(4000L, f.coordinator.initialState.timeline.positionMs)
        f.coordinator.seekTo(AndroidSeekCommand(id, 1200))
        runCurrent()
        assertEquals(1, engine.restores)
        assertEquals(1, engine.foregroundCalls)
        assertEquals(1200L, engine.position)
        assertFalse(engine.playing)
        assertEquals(AndroidPlaybackStatus.PAUSED, f.coordinator.initialState.status)
        assertEquals(1, driver.calls.count { it == "request" })
        f.coordinator.play(AndroidSessionCommand(id))
        runCurrent()
        assertEquals(1200L, engine.position)
        assertTrue(engine.playing)
        f.finish()
    }

    @Test fun `finished foreground and seek leave a newer video alone until explicit play`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val leases = YlDecoderLeaseCoordinator(dispatcher) { testScheduler.currentTime }
        val a = SessionFixture(dispatcher, 1)
        val b = SessionFixture(dispatcher, 2)
        a.coordinator.bindLeases(leases)
        b.coordinator.bindLeases(leases)
        val id = a.coordinator.load(request("finished").withAutoplay(true)).sessionId
        runCurrent()
        val engine = a.engines.single()
        engine.position = 4000
        engine.emit(YlEngineEvent.Snapshot(finished))
        a.coordinator.onBackground()
        runCurrent()
        b.coordinator.load(request("other").withAutoplay(true))
        runCurrent()
        val owner = assertNotNull(leases.owner)
        a.coordinator.onForeground()
        runCurrent()
        a.coordinator.seekTo(AndroidSeekCommand(id, 900))
        runCurrent()
        assertSame(owner, leases.owner)
        assertEquals(0, b.engines.single().quiesces)
        assertTrue(b.engines.single().playing)
        assertEquals(0, engine.restores)
        a.coordinator.play(AndroidSessionCommand(id))
        runCurrent()
        assertEquals(900L, engine.position)
        assertTrue(engine.playing)
        assertFalse(b.engines.single().playing)
        a.finish()
        b.finish()
    }

    @Test fun `failed replacement leaves drained media released until an interior seek`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val leases = YlDecoderLeaseCoordinator(dispatcher) { testScheduler.currentTime }
        val f = SessionFixture(dispatcher)
        f.coordinator.bindLeases(leases)
        val id = f.coordinator.load(request("finished").withAutoplay(true)).sessionId
        runCurrent()
        val engine = f.engines.single()
        engine.position = 4000
        engine.emit(YlEngineEvent.Snapshot(finished))
        f.next = FakeSessionEngine().apply { activationError = YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE) }
        assertFailsWith<YlBoundaryException> { f.coordinator.load(request("replacement")) }
        assertEquals(0, engine.restores)
        assertNull(leases.owner)
        assertEquals(AndroidPlaybackStatus.COMPLETED, f.coordinator.initialState.status)
        f.coordinator.seekTo(AndroidSeekCommand(id, 300))
        runCurrent()
        assertEquals(300L, engine.position)
        assertFalse(engine.playing)
        assertNotNull(leases.owner)
        f.finish()
    }

    @Test fun `a background seek from EOF does not cancel another player loading video`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val leases = YlDecoderLeaseCoordinator(dispatcher) { testScheduler.currentTime }
        val a = SessionFixture(dispatcher, 1)
        val b = SessionFixture(dispatcher, 2)
        a.coordinator.bindLeases(leases)
        b.coordinator.bindLeases(leases)
        val id = a.coordinator.load(request("finished")).sessionId
        val engine = a.engines.single()
        engine.emit(YlEngineEvent.Snapshot(finished))
        a.coordinator.onBackground()
        runCurrent()
        val pending = CompletableDeferred<Unit>()
        b.next = FakeSessionEngine().apply { activationAcknowledgement = pending }
        val load = async { b.coordinator.load(request("video").withAutoplay(true)) }
        runCurrent()
        assertNull(leases.owner)
        a.coordinator.seekTo(AndroidSeekCommand(id, 600))
        a.coordinator.onForeground()
        runCurrent()
        assertFalse(load.isCompleted)
        assertEquals(0, engine.restores)
        pending.complete(Unit)
        load.await()
        runCurrent()
        assertTrue(b.engines.single().playing)
        a.coordinator.play(AndroidSessionCommand(id))
        assertEquals(600L, engine.position)
        assertTrue(engine.playing)
        a.finish()
        b.finish()
    }

    @Test fun `discovering an audio-only peer does not reassign the drained video decoder`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val leases = YlDecoderLeaseCoordinator(dispatcher) { testScheduler.currentTime }
        val a = SessionFixture(dispatcher, 1)
        val b = SessionFixture(dispatcher, 2)
        a.coordinator.bindLeases(leases)
        b.coordinator.bindLeases(leases)
        val id = a.coordinator.load(request("finished")).sessionId
        val engine = a.engines.single()
        engine.emit(YlEngineEvent.Snapshot(finished))
        b.next = FakeSessionEngine().apply { onActivate = { needsExclusiveLease = false } }
        b.coordinator.load(request("audio").withAutoplay(true))
        runCurrent()
        assertNull(leases.owner)
        assertEquals(0, engine.restores)
        a.coordinator.seekTo(AndroidSeekCommand(id, 800))
        runCurrent()
        assertEquals(800L, engine.position)
        assertFalse(engine.playing)
        assertTrue(b.engines.single().playing)
        a.finish()
        b.finish()
    }

    @Test fun `a peer can interrupt a pending preview without losing the latest seek or failing the session`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val leases = YlDecoderLeaseCoordinator(dispatcher) { testScheduler.currentTime }
        val a = SessionFixture(dispatcher, 1)
        val b = SessionFixture(dispatcher, 2)
        a.coordinator.bindLeases(leases)
        b.coordinator.bindLeases(leases)
        val id = a.coordinator.load(request("finished")).sessionId
        val engine = a.engines.single()
        engine.emit(YlEngineEvent.Snapshot(finished))
        a.coordinator.onBackground()
        runCurrent()
        a.coordinator.onForeground()
        runCurrent()
        engine.restoreAcknowledgement = CompletableDeferred()
        a.coordinator.seekTo(AndroidSeekCommand(id, 800))
        runCurrent()
        assertEquals(1, engine.restores)
        a.coordinator.seekTo(AndroidSeekCommand(id, 1600))
        b.coordinator.load(request("video").withAutoplay(true))
        runCurrent()
        assertNull(a.coordinator.initialState.failure)
        assertTrue(b.engines.single().playing)
        engine.restoreAcknowledgement?.complete(Unit)
        a.coordinator.play(AndroidSessionCommand(id))
        assertEquals(1600L, engine.position)
        assertTrue(engine.playing)
        assertFalse(b.engines.single().playing)
        a.finish()
        b.finish()
    }

    @Test fun `completion during activation cancels pending autoplay`() = runTest {
        val driver = RecordingAudioDriver()
        val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        f.next = FakeSessionEngine().apply { onActivate = { emit(YlEngineEvent.Snapshot(finished)) } }
        f.coordinator.load(request("ended").withAutoplay(true))
        runCurrent()
        assertEquals(AndroidPlaybackStatus.COMPLETED, f.coordinator.initialState.status)
        assertEquals(0, f.engines.single().playCalls)
        assertTrue(driver.calls.isEmpty())
        f.finish()
    }

    @Test fun `immediate replay waits for the accepted interior seek even without a new snapshot`() = runTest {
        val driver = RecordingAudioDriver()
        val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        val id = f.coordinator.load(request("finished")).sessionId
        val engine = f.engines.single()
        engine.emit(YlEngineEvent.Snapshot(finished))
        val seek = CompletableDeferred<Unit>()
        engine.seekCommandAcknowledgement = seek
        f.coordinator.seekTo(AndroidSeekCommand(id, 500))
        val play = async(start = CoroutineStart.UNDISPATCHED) { f.coordinator.play(AndroidSessionCommand(id)) }
        runCurrent()
        val startedEarly = engine.playCalls > 0 || driver.calls.isNotEmpty()
        seek.complete(Unit)
        play.await()
        runCurrent()
        assertFalse(startedEarly)
        assertEquals(500L, engine.position)
        assertEquals(1, engine.playCalls)
        assertEquals(1, driver.calls.count { it == "request" })
        f.finish()
    }

    @Test fun `queued old EOF must not latch over a paused interior seek`() = runTest {
        val f = SessionFixture(StandardTestDispatcher(testScheduler))
        val id = f.coordinator.load(request("near-end").withAutoplay(true)).sessionId
        runCurrent()
        val engine = f.engines.single()
        f.coordinator.pause(AndroidSessionCommand(id))
        f.coordinator.seekTo(AndroidSeekCommand(id, 2000))
        // The last frame was already draining when the host paused. Its
        // completion reaches the coordinator before the queued seek runs.
        engine.emit(YlEngineEvent.Snapshot(finished))
        runCurrent()
        assertEquals(2000L, engine.position)
        engine.emit(YlEngineEvent.Snapshot(YlEngineSnapshot(status = AndroidPlaybackStatus.PAUSED,
            timeline = AndroidTimelineMessage(2000, 4000, 4000, true, false))))
        assertEquals(AndroidPlaybackStatus.PAUSED, f.coordinator.initialState.status)
        assertEquals(2000L, f.coordinator.initialState.timeline.positionMs)
        assertFalse(engine.playing)
        f.coordinator.play(AndroidSessionCommand(id))
        runCurrent()
        assertTrue(engine.playing)
        engine.emit(YlEngineEvent.Snapshot(finished))
        assertEquals(AndroidPlaybackStatus.COMPLETED, f.coordinator.initialState.status)
        f.finish()
    }

    @Test fun `paused seek to or beyond duration still accepts a pending completion`() = runTest {
        for (target in listOf(4_000L, 5_000L)) {
            val f = SessionFixture(StandardTestDispatcher(testScheduler))
            val id = f.coordinator.load(request("end").withAutoplay(true)).sessionId
            runCurrent()
            val engine = f.engines.single()
            f.coordinator.pause(AndroidSessionCommand(id))
            f.coordinator.seekTo(AndroidSeekCommand(id, target))
            engine.emit(YlEngineEvent.Snapshot(finished))
            runCurrent()
            f.coordinator.play(AndroidSessionCommand(id))
            runCurrent()
            assertFalse(engine.playing)
            assertEquals(AndroidPlaybackStatus.COMPLETED, f.coordinator.initialState.status)
            assertEquals(4_000L, f.coordinator.initialState.timeline.positionMs)
            f.finish()
        }
    }

    @Test fun `completed seek keeps focus released until explicit replay`() = runTest {
        val driver = RecordingAudioDriver()
        val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        val id = f.coordinator.load(request("one").withAutoplay(true)).sessionId
        runCurrent()
        val stale = assertNotNull(driver.listener)
        val engine = f.engines.single()
        engine.emit(YlEngineEvent.Snapshot(YlEngineSnapshot(status = AndroidPlaybackStatus.COMPLETED)))
        assertEquals("abandon", driver.calls.last())
        f.coordinator.seekTo(AndroidSeekCommand(id, 1000))
        stale(YlAudioFocusChange.GAIN)
        runCurrent()
        assertEquals(1000L, engine.position)
        assertEquals(1, engine.playCalls)
        assertEquals(1, driver.calls.count { it == "request" })
        f.coordinator.play(AndroidSessionCommand(id))
        runCurrent()
        assertEquals(2, driver.calls.count { it == "request" })
        assertEquals(2, engine.playCalls)
        f.finish()
    }

    @Test fun `last participant release resets shared duck policy without waiting for gain`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
        val a = SessionFixture(dispatcher, 1, managed, { audio })
        a.coordinator.load(request("a").withAutoplay(true)); runCurrent()
        val stale = assertNotNull(driver.listener)
        stale(YlAudioFocusChange.DUCK); runCurrent()
        assertEquals(0.2, a.engines.single().currentVolume)
        a.finish()
        val b = SessionFixture(dispatcher, 2, managed, { audio })
        b.coordinator.load(request("b").withAutoplay(true)); runCurrent()
        assertTrue(b.engines.single().playing)
        assertEquals(1.0, b.engines.single().currentVolume)
        stale(YlAudioFocusChange.DUCK); runCurrent()
        assertEquals(1.0, b.engines.single().currentVolume)
        assertEquals(2, driver.calls.count { it == "request" })
        b.finish()
    }
    @Test fun `participant joining an already ducked request inherits multiplier before play and volume edits`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
        val a = SessionFixture(dispatcher, 1, managed, { audio })
        val b = SessionFixture(dispatcher, 2, managed, { audio })
        a.next = FakeSessionEngine().apply { needsExclusiveLease = false }
        b.next = FakeSessionEngine().apply { needsExclusiveLease = false }
        val first = a.coordinator.load(request("a")).sessionId
        val second = b.coordinator.load(request("b")).sessionId
        a.coordinator.play(AndroidSessionCommand(first)); runCurrent()
        assertNotNull(driver.listener)(YlAudioFocusChange.DUCK); runCurrent()
        assertEquals(0.2, a.engines.single().currentVolume)
        b.coordinator.play(AndroidSessionCommand(second))
        // Assert before queued callbacks can repair a wrong initial playback volume.
        assertTrue(b.engines.single().playing)
        assertEquals(0.2, b.engines.single().currentVolume)
        b.coordinator.setVolume(0.4); runCurrent()
        assertEquals(0.08, b.engines.single().currentVolume, 0.000001)
        assertEquals(0.2, a.engines.single().currentVolume)
        assertNotNull(driver.listener)(YlAudioFocusChange.GAIN); runCurrent()
        assertEquals(1.0, a.engines.single().currentVolume)
        assertEquals(0.4, b.engines.single().currentVolume)
        assertEquals(listOf("request", "register"), driver.calls)
        a.finish(); b.finish()
    }
    @Test fun `permanent loss then play before queued pause acquires a fresh request without stale gain`() = runTest {
        val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        val id = f.coordinator.load(request("one").withAutoplay(true)).sessionId; runCurrent()
        val stale = assertNotNull(driver.listener)
        stale(YlAudioFocusChange.LOSS)
        // The newer explicit intent supersedes the queued pause, never ownership retirement.
        f.coordinator.play(AndroidSessionCommand(id)); runCurrent()
        assertTrue(f.engines.single().playing)
        assertEquals(2, f.engines.single().playCalls)
        assertEquals(listOf("request", "register", "unregister", "abandon", "request", "register"), driver.calls)
        stale(YlAudioFocusChange.GAIN); runCurrent()
        assertEquals(2, f.engines.single().playCalls)
        f.finish()
        assertEquals(2, driver.calls.count { it == "abandon" })
    }
    @Test fun `permanent loss across volume acknowledgement retains newer play and retires old request`() = runTest {
        val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        val id = f.coordinator.load(request("one").withAutoplay(true)).sessionId; runCurrent()
        val engine = f.engines.single(); engine.volumeAcknowledgement = CompletableDeferred()
        val stale = assertNotNull(driver.listener)
        stale(YlAudioFocusChange.LOSS); runCurrent()
        val play = async { runCatching { f.coordinator.play(AndroidSessionCommand(id)) } }; runCurrent()
        assertFalse(play.isCompleted)
        engine.volumeAcknowledgement!!.complete(Unit); runCurrent()
        assertTrue(play.await().isSuccess)
        assertTrue(engine.playing); assertEquals(2, engine.playCalls)
        assertEquals(listOf("request", "register", "unregister", "abandon", "request", "register"), driver.calls)
        stale(YlAudioFocusChange.GAIN); runCurrent()
        assertEquals(2, engine.playCalls)
        f.finish()
        assertEquals(2, driver.calls.count { it == "abandon" })
    }
    @Test fun `noisy and permanent loss pause all participants and late gain cannot restart them`() = runTest {
        for (change in listOf(YlAudioFocusChange.NOISY, YlAudioFocusChange.LOSS)) {
            val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
            val a = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
            val b = SessionFixture(StandardTestDispatcher(testScheduler), 8, managed, { audio })
            a.coordinator.load(request("a").withAutoplay(true)); b.coordinator.load(request("b").withAutoplay(true)); runCurrent()
            val callback = assertNotNull(driver.listener)
            if (change == YlAudioFocusChange.NOISY) assertNotNull(driver.noisy)() else callback(change)
            runCurrent()
            assertFalse(a.engines.single().playing); assertFalse(b.engines.single().playing)
            assertEquals(listOf("request", "register", "unregister", "abandon"), driver.calls)
            callback(YlAudioFocusChange.GAIN); runCurrent()
            assertEquals(1, a.engines.single().playCalls); assertEquals(1, b.engines.single().playCalls)
            a.finish(); b.finish()
        }
    }
    @Test fun `same player successful autoplay handoff retains ownership and nonautoplay replacement releases it`() = runTest {
        val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        f.coordinator.load(request("one").withAutoplay(true)); runCurrent()
        f.coordinator.load(request("two").withAutoplay(true)); runCurrent()
        assertEquals(listOf("request", "register"), driver.calls)
        assertTrue(f.engines.last().playing)
        f.coordinator.load(request("three")); runCurrent()
        assertFalse(f.engines.last().playing)
        assertEquals(listOf("request", "register", "unregister", "abandon"), driver.calls)
        f.finish()
    }
    @Test fun `cross player candidate failure keeps acquired focus throughout quiesce and rollback`() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val leases = YlDecoderLeaseCoordinator(dispatcher) { testScheduler.currentTime }
        val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
        val a = SessionFixture(dispatcher, 1, managed, { audio }).also { it.coordinator.bindLeases(leases) }
        val b = SessionFixture(dispatcher, 2, managed, { audio }).also { it.coordinator.bindLeases(leases) }
        a.coordinator.load(request("one").withAutoplay(true)); runCurrent()
        val candidate = FakeSessionEngine().apply { activationAcknowledgement = CompletableDeferred(); activationError = YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE) }
        b.next = candidate
        val load = async { runCatching { b.coordinator.load(request("two").withAutoplay(true)) } }; runCurrent()
        assertFalse(a.engines.single().playing)
        assertEquals(listOf("request", "register"), driver.calls)
        candidate.activationAcknowledgement!!.complete(Unit); runCurrent(); assertTrue(load.await().isFailure)
        assertTrue(a.engines.single().playing)
        assertEquals(listOf("request", "register"), driver.calls)
        a.finish(); b.finish()
    }
    @Test fun `focus gain awaiting volume cannot replay into a pending background quiesce`() = runTest {
        val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        f.coordinator.load(request("one").withAutoplay(true)); runCurrent()
        val engine = f.engines.single(); val callback = assertNotNull(driver.listener)
        callback(YlAudioFocusChange.LOSS_TRANSIENT); runCurrent()
        engine.volumeAcknowledgement = CompletableDeferred()
        callback(YlAudioFocusChange.GAIN); runCurrent()
        engine.quiesceAcknowledgement = CompletableDeferred()
        f.coordinator.onBackground(); runCurrent()
        engine.volumeAcknowledgement!!.complete(Unit); runCurrent()
        assertEquals(1, engine.playCalls)
        assertFalse(engine.playing)
        engine.quiesceAcknowledgement!!.complete(Unit); runCurrent()
        f.finish()
    }
    @Test fun `managed explicit play awaiting volume preserves intent through background without playing hidden`() = runTest {
        val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        val id = f.coordinator.load(request("one")).sessionId; runCurrent()
        val engine = f.engines.single(); engine.volumeAcknowledgement = CompletableDeferred()
        val play = async { f.coordinator.play(AndroidSessionCommand(id)) }; runCurrent()
        f.coordinator.onBackground(); runCurrent()
        engine.volumeAcknowledgement!!.complete(Unit); runCurrent(); play.await()
        assertEquals(0, engine.playCalls); assertFalse(engine.playing)
        f.coordinator.onForeground(); runCurrent(); assertTrue(engine.playing)
        f.finish()
    }
    @Test fun `app managed play pause background stop and close never touch shared driver`() = runTest {
        val driver = RecordingAudioDriver()
        val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), audioFocus = { audio })
        val id = f.coordinator.load(request("one").withAutoplay(true)).sessionId
        runCurrent(); f.coordinator.pause(AndroidSessionCommand(id)); runCurrent()
        f.coordinator.play(AndroidSessionCommand(id)); f.coordinator.onBackground(); runCurrent()
        f.coordinator.onForeground(); runCurrent(); f.coordinator.stop(); f.finish()
        assertTrue(driver.calls.isEmpty())
    }
    @Test fun `candidate prepare is silent and denied direct play never starts engine`() = runTest {
        val driver = RecordingAudioDriver().apply { granted = false }
        val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        val id = f.coordinator.load(request("one")).sessionId
        runCurrent(); assertTrue(driver.calls.isEmpty())
        assertFailsWith<YlBoundaryException> { f.coordinator.play(AndroidSessionCommand(id)) }
        assertEquals(0, f.engines.single().playCalls)
        f.finish(); assertEquals(listOf("request"), driver.calls)
    }
    @Test fun `denied autoplay reports failure after commit without starting engine`() = runTest {
        val driver = RecordingAudioDriver().apply { granted = false }
        val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        f.coordinator.load(request("one").withAutoplay(true)); runCurrent()
        assertEquals(0, f.engines.single().playCalls)
        assertEquals(AndroidPlaybackStatus.FAILED, f.events.states.last().status)
        f.finish(); assertEquals(listOf("request"), driver.calls)
    }
    @Test fun `two managed players share focus and close of one does not release the other`() = runTest {
        val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
        val a = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        val b = SessionFixture(StandardTestDispatcher(testScheduler), playerId = 8, options = managed, audioFocus = { audio })
        a.coordinator.load(request("a").withAutoplay(true)); b.coordinator.load(request("b").withAutoplay(true)); runCurrent()
        assertEquals(listOf("request", "register"), driver.calls)
        a.finish(); assertEquals(2, driver.calls.size)
        b.coordinator.stop(); assertEquals(listOf("request", "register", "unregister", "abandon"), driver.calls)
        b.finish()
    }
    @Test fun `transient gain never overrides later explicit pause or stop`() = runTest {
        for (stop in listOf(false, true)) {
            val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
            val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
            val id = f.coordinator.load(request("one").withAutoplay(true)).sessionId; runCurrent()
            val callback = assertNotNull(driver.listener)
            callback(YlAudioFocusChange.LOSS_TRANSIENT); runCurrent()
            assertFalse(f.engines.single().playing)
            callback(YlAudioFocusChange.GAIN)
            if (stop) f.coordinator.stop() else f.coordinator.pause(AndroidSessionCommand(id))
            runCurrent(); assertEquals(1, f.engines.single().playCalls)
            assertFalse(f.engines.single().playing); f.finish()
        }
    }
    @Test fun `focus resumes intended current player and duck composes latest volume`() = runTest {
        val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        f.coordinator.load(request("one").withAutoplay(true)); runCurrent()
        val callback = assertNotNull(driver.listener)
        callback(YlAudioFocusChange.DUCK); runCurrent()
        f.coordinator.setVolume(0.4); runCurrent()
        assertEquals(0.08, f.engines.single().currentVolume, 0.000001)
        callback(YlAudioFocusChange.GAIN); runCurrent()
        assertEquals(0.4, f.engines.single().currentVolume)
        callback(YlAudioFocusChange.LOSS_TRANSIENT); runCurrent()
        callback(YlAudioFocusChange.GAIN); runCurrent()
        assertTrue(f.engines.single().playing)
        assertEquals(2, f.engines.single().playCalls)
        f.finish()
    }
    @Test fun `background waits for quiesce and release acknowledgement then foreground reacquires`() = runTest {
        val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        f.coordinator.load(request("one").withAutoplay(true)); runCurrent()
        val engine = f.engines.single()
        engine.backgroundAcknowledgement = CompletableDeferred()
        f.coordinator.onBackground(); runCurrent()
        assertEquals(listOf("request", "register"), driver.calls)
        f.coordinator.onForeground(); runCurrent(); assertFalse(engine.playing)
        engine.backgroundAcknowledgement!!.complete(Unit); runCurrent()
        assertTrue(engine.playing)
        assertEquals(listOf("request", "register", "unregister", "abandon", "request", "register"), driver.calls)
        f.finish()
    }
    @Test fun `failed same player handoff preserves ownership and ducked latest volume on rollback`() = runTest {
        val driver = RecordingAudioDriver(); val audio = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler), options = managed, audioFocus = { audio })
        f.coordinator.load(request("one").withAutoplay(true)); runCurrent()
        assertNotNull(driver.listener)(YlAudioFocusChange.DUCK); runCurrent()
        val candidate = FakeSessionEngine().apply { activationAcknowledgement = CompletableDeferred(); activationError = YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE) }
        f.next = candidate
        val load = async { runCatching { f.coordinator.load(request("two").withAutoplay(true)) } }; runCurrent()
        f.coordinator.setVolume(0.3)
        candidate.activationAcknowledgement!!.complete(Unit); runCurrent(); assertTrue(load.await().isFailure)
        assertEquals(listOf("request", "register"), driver.calls)
        assertEquals(0.06, f.engines.first().currentVolume, 0.000001)
        assertNotNull(driver.listener)(YlAudioFocusChange.GAIN); runCurrent()
        assertEquals(0.3, f.engines.first().currentVolume)
        f.finish()
    }
}
