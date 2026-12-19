package dev.ylplayer.yl_player_android

import dev.ylplayer.yl_player_android.pigeon.*
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import kotlin.test.*

@OptIn(ExperimentalCoroutinesApi::class)
class YlSessionPauseTest {
    private class Videos(scope: TestScope) {
        private val dispatcher = StandardTestDispatcher(scope.testScheduler)
        val leases = YlDecoderLeaseCoordinator(dispatcher) { scope.testScheduler.currentTime }
        val a = SessionFixture(dispatcher, 1).also { it.coordinator.bindLeases(leases) }
        val b = SessionFixture(dispatcher, 2).also { it.coordinator.bindLeases(leases) }
        lateinit var first: AndroidSessionCommand
        lateinit var second: AndroidSessionCommand
        suspend fun start() {
            first = AndroidSessionCommand(a.coordinator.load(request("A").withAutoplay(true)).sessionId)
            second = AndroidSessionCommand(b.coordinator.load(request("B").withAutoplay(true)).sessionId)
        }
        fun hide() { a.coordinator.onBackground(); b.coordinator.onBackground() }
        suspend fun finish() { a.finish(); b.finish() }
    }

    @Test fun explicitBackgroundPlayBeatsPreviousOwnerInEitherForegroundOrder() = runTest {
        for (selectedFirst in listOf(true, false)) {
            val pair = Videos(this)
            with(pair) {
                start()
                runCurrent()
                hide()
                runCurrent()
                a.coordinator.play(first)
                if (selectedFirst) a.coordinator.onForeground()
                b.coordinator.onForeground()
                if (!selectedFirst) a.coordinator.onForeground()
                runCurrent()
                assertTrue(a.engines.single().playing, "selectedFirst=$selectedFirst")
                assertFalse(b.engines.single().playing)
                assertEquals(0, b.engines.single().restores)
                assertNull(b.coordinator.initialState.failure)
                b.coordinator.play(second)
                assertTrue(b.engines.single().playing)
                assertFalse(a.engines.single().playing)
                finish()
            }
        }
    }

    @Test fun slowBackgroundReleaseCannotTakeBackDecoderAfterSelectedVideoResumes() = runTest {
        with(Videos(this)) {
            start()
            runCurrent()
            val delayed = CompletableDeferred<Unit>()
            b.engines.single().backgroundAcknowledgement = delayed
            hide()
            runCurrent()
            a.coordinator.play(first)
            a.coordinator.onForeground()
            b.coordinator.onForeground()
            runCurrent()
            delayed.complete(Unit)
            runCurrent()
            assertTrue(a.engines.single().playing)
            assertFalse(b.engines.single().playing)
            assertEquals(0, b.engines.single().restores)
            finish()
        }
    }

    @Test fun lastExplicitBackgroundPlayWinsEvenWhenOlderRequestReturnsLast() = runTest {
        with(Videos(this)) {
            start()
            runCurrent()
            hide()
            runCurrent()
            b.coordinator.play(second)
            a.coordinator.play(first)
            a.coordinator.onForeground()
            runCurrent()
            assertTrue(a.engines.single().playing)
            b.coordinator.onForeground()
            runCurrent()
            assertTrue(a.engines.single().playing)
            assertFalse(b.engines.single().playing)
            finish()
        }
    }

    @Test fun withdrawingBackgroundSelectionAllowsPreviousOwnerToResume() = runTest {
        for (action in listOf("pause", "stop", "close")) {
            with(Videos(this)) {
                start()
                runCurrent()
                hide()
                runCurrent()
                a.coordinator.play(first)
                when (action) {
                    "pause" -> a.coordinator.pause(first)
                    "stop" -> a.coordinator.stop()
                    "close" -> a.finish()
                }
                a.coordinator.onForeground()
                b.coordinator.onForeground()
                runCurrent()
                assertTrue(b.engines.single().playing, action)
                assertEquals(0, a.engines.single().restores, action)
                finish()
            }
        }
    }

    @Test fun queuedAudioPlaybackDoesNotDisplaceVideoSelection() = runTest {
        with(Videos(this)) {
            b.next = FakeSessionEngine().apply { needsExclusiveLease = false }
            start()
            runCurrent()
            hide()
            runCurrent()
            a.coordinator.play(first)
            b.coordinator.play(second)
            b.coordinator.onForeground()
            a.coordinator.onForeground()
            runCurrent()
            assertTrue(a.engines.single().playing)
            assertTrue(b.engines.single().playing)
            assertEquals(first.sessionId, leases.owner?.leaseId)
            finish()
        }
    }

    @Test fun foregroundLoadSupersedesAnEarlierHiddenPlay() = runTest {
        with(Videos(this)) {
            start()
            runCurrent()
            hide()
            runCurrent()
            a.coordinator.play(first)
            b.coordinator.onForeground()
            val newer = b.coordinator.load(request("replacement").withAutoplay(true))
            runCurrent()
            a.coordinator.onForeground()
            runCurrent()
            assertEquals(newer.sessionId, leases.owner?.leaseId)
            assertEquals(0, a.engines.single().restores)
            assertTrue(b.engines.last().playing)
            finish()
        }
    }

    @Test fun pauseDuringPrepareStopsCurrentSessionWithoutChangingNewSessionAutoplay() = runTest {
        for (policy in AndroidAudioPolicy.entries) {
            val driver = RecordingAudioDriver()
            val focus = YlAudioFocusCoordinator(driver)
            val f = SessionFixture(StandardTestDispatcher(testScheduler),
                options = sessionOptions.copy(audioPolicy = policy), audioFocus = { focus })
            val old = f.coordinator.load(request("old").withAutoplay(true))
            runCurrent()
            val first = f.engines.single()
            val gate = CompletableDeferred<Unit>()
            f.next = FakeSessionEngine().apply { preparation = gate }
            val load = async { f.coordinator.load(request("new").withAutoplay(true)) }
            runCurrent()
            assertTrue(first.playing)
            f.coordinator.pause(AndroidSessionCommand(old.sessionId))
            runCurrent()
            assertFalse(load.isCompleted)
            assertFalse(first.playing)
            if (policy == AndroidAudioPolicy.PLUGIN_MANAGED_MEDIA_PLAYBACK) {
                assertEquals("abandon", driver.calls.last())
            }
            gate.complete(Unit)
            val next = load.await()
            runCurrent()
            assertEquals(next.sessionId, f.coordinator.initialState.sessionId)
            assertTrue(f.engines.last().playing)
            assertEquals(1, f.engines.last().playCalls)
            f.finish()
        }
    }

    @Test fun immediatePlayAfterPauseWinsAndKeepsFocus() = runTest {
        val driver = RecordingAudioDriver()
        val focus = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler),
            options = sessionOptions.copy(audioPolicy = AndroidAudioPolicy.PLUGIN_MANAGED_MEDIA_PLAYBACK),
            audioFocus = { focus })
        val id = AndroidSessionCommand(f.coordinator.load(request("old").withAutoplay(true)).sessionId)
        runCurrent()
        f.coordinator.pause(id)
        f.coordinator.play(id)
        runCurrent()
        assertTrue(f.engines.single().playing)
        assertEquals("register", driver.calls.last())
        f.finish()
    }

    @Test fun pauseAtForegroundEntrySupersedesPlayRequestedWhileHidden() = runTest {
        val f = SessionFixture(StandardTestDispatcher(testScheduler))
        val id = AndroidSessionCommand(f.coordinator.load(request("old")).sessionId)
        f.coordinator.onBackground()
        runCurrent()
        f.coordinator.play(id)
        f.coordinator.onForeground()
        f.coordinator.pause(id)
        runCurrent()
        assertEquals(0, f.engines.single().playCalls)
        assertFalse(f.engines.single().playing)
        f.finish()
    }

    @Test fun pauseDuringRestoreStopsOutputBeforeAcknowledgementAndPreventsReplay() = runTest {
        val f = SessionFixture(StandardTestDispatcher(testScheduler))
        val id = AndroidSessionCommand(f.coordinator.load(request("old")).sessionId)
        val engine = f.engines.single()
        f.coordinator.onBackground()
        runCurrent()
        f.coordinator.play(id)
        val gate = CompletableDeferred<Unit>()
        engine.restoreAcknowledgement = gate
        f.coordinator.onForeground()
        runCurrent()
        assertEquals(1, engine.restores)
        assertTrue(engine.playing)
        f.coordinator.pause(id)
        runCurrent()
        assertFalse(engine.playing)
        gate.complete(Unit)
        runCurrent()
        assertEquals(0, engine.playCalls)
        assertFalse(engine.playing)
        f.coordinator.play(id)
        assertTrue(engine.playing)
        f.finish()
    }

    @Test fun pauseDuringBackgroundReleaseOverridesOldWorkerSnapshot() = runTest {
        val f = SessionFixture(StandardTestDispatcher(testScheduler))
        val id = AndroidSessionCommand(f.coordinator.load(request("old").withAutoplay(true)).sessionId)
        runCurrent()
        f.coordinator.onBackground()
        f.coordinator.pause(id)
        runCurrent()
        f.coordinator.onForeground()
        runCurrent()
        assertFalse(f.engines.single().playing)
        f.finish()
    }

    @Test fun delayedPauseAcknowledgementCannotAbandonFocusAfterLaterPlay() = runTest {
        val driver = RecordingAudioDriver()
        val focus = YlAudioFocusCoordinator(driver)
        val f = SessionFixture(StandardTestDispatcher(testScheduler),
            options = sessionOptions.copy(audioPolicy = AndroidAudioPolicy.PLUGIN_MANAGED_MEDIA_PLAYBACK),
            audioFocus = { focus })
        val id = AndroidSessionCommand(f.coordinator.load(request("old").withAutoplay(true)).sessionId)
        runCurrent()
        val gate = CompletableDeferred<Unit>()
        val engine = f.engines.single()
        engine.pauseAcknowledgement = gate
        f.coordinator.pause(id)
        runCurrent()
        assertFalse(engine.playing)
        val replay = async { f.coordinator.play(id) }
        runCurrent()
        assertTrue(engine.playing)
        gate.complete(Unit)
        replay.await()
        runCurrent()
        assertEquals(listOf("request", "register"), driver.calls)
        f.finish()
        assertEquals("abandon", driver.calls.last())
    }

    @Test fun playWaitingForSeekCannotOverrideLaterPause() = runTest {
        val f = SessionFixture(StandardTestDispatcher(testScheduler))
        val id = AndroidSessionCommand(f.coordinator.load(request("old")).sessionId)
        val gate = CompletableDeferred<Unit>()
        val engine = f.engines.single()
        engine.seekCommandAcknowledgement = gate
        f.coordinator.seekTo(AndroidSeekCommand(id.sessionId, 1200))
        runCurrent()
        val play = async { f.coordinator.play(id) }
        runCurrent()
        assertFalse(play.isCompleted)
        f.coordinator.pause(id)
        gate.complete(Unit)
        play.await()
        runCurrent()
        assertEquals(1200L, engine.position)
        assertEquals(0, engine.playCalls)
        assertFalse(engine.playing)
        f.finish()
    }

    @Test fun replacementWaitsForAlreadySubmittedPauseBeforeActivating() = runTest {
        val f = SessionFixture(StandardTestDispatcher(testScheduler))
        val id = AndroidSessionCommand(f.coordinator.load(request("old").withAutoplay(true)).sessionId)
        runCurrent()
        val gate = CompletableDeferred<Unit>()
        f.engines.single().pauseAcknowledgement = gate
        f.coordinator.pause(id)
        val load = async { f.coordinator.load(request("new").withAutoplay(true)) }
        runCurrent()
        assertEquals(2, f.engines.size)
        assertEquals(0, f.engines.last().activationCalls)
        gate.complete(Unit)
        load.await()
        runCurrent()
        assertEquals(1, f.engines.last().activationCalls)
        assertTrue(f.engines.last().playing)
        f.finish()
    }
}
