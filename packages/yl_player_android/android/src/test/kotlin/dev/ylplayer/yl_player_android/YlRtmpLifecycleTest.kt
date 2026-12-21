package dev.ylplayer.yl_player_android

import dev.ylplayer.yl_player_android.pigeon.*
import kotlinx.coroutines.*
import kotlinx.coroutines.test.*
import kotlin.test.*

@OptIn(ExperimentalCoroutinesApi::class)
class YlRtmpLifecycleTest {
    @Test fun `a paused retry reports paused and uses only running time for rebuffering`() {
        val events = mutableListOf<YlEngineEvent>()
        recoveryCore(events) { core, ledger, queue ->
            val metrics = core.javaClass.getDeclaredField("metricsCollector").apply { isAccessible = true }
                .get(core) as YlMetricsCollector
            metrics.start(0, false)
            metrics.ready(50)
            core.field("hasBeenReady", true)
            core.play()
            fun at(ms: Long) {
                org.mockito.Mockito.`when`(android.os.SystemClock.elapsedRealtime()).thenReturn(ms)
            }
            at(100)
            assertTrue(core.recover(YlFailureKind.RTMP_DISCONNECTED, true))
            at(200)
            core.pause()
            assertTrue(queue.isEmpty())
            at(2_200)
            core.play()
            assertEquals(400L, queue.single().second)
            assertEquals(1, ledger.attempts)
            at(2_400)
            core.emitState()
        }
        val snapshots = events.filterIsInstance<YlEngineEvent.Snapshot>().map { it.value }
        assertEquals(listOf(AndroidPlaybackStatus.BUFFERING, AndroidPlaybackStatus.PAUSED,
            AndroidPlaybackStatus.BUFFERING), snapshots.take(3).map { it.status })
        assertEquals(100L, snapshots[1].metrics.rebufferDurationMs)
        assertEquals(100L, snapshots[2].metrics.rebufferDurationMs)
        assertEquals(300L, snapshots.last().metrics.rebufferDurationMs)
        assertEquals(1, events.filterIsInstance<YlEngineEvent.Retry>().size)
    }

    @Test fun `a low latency switch shares the last reserved retry instead of exhausting it`() =
        recoveryCore { core, ledger, queue ->
            core.field("sourceIsLive", true)
            core.play()
            repeat(2) { ledger.next(YlFailureKind.RTMP_DISCONNECTED, true) }
            assertTrue(core.recover(YlFailureKind.RTMP_DISCONNECTED, true))
            val pending = queue.single()
            val mode = core.setLivePlaybackMode(AndroidLivePlaybackMode.LOW_LATENCY, 9L)
            assertEquals(AndroidLivePlaybackMode.LOW_LATENCY, mode.mode)
            assertEquals(3, ledger.attempts)
            assertEquals(pending, queue.single())
            core.stop()
            assertTrue(queue.isEmpty())
        }

    @Test fun frozenReadyClockRestartsOnceAndUsesTheSharedBudget() = recoveryCore { core, ledger, _ ->
        val player = core.javaClass.getDeclaredField("exoPlayer").apply { isAccessible = true }
            .get(core) as androidx.media3.exoplayer.ExoPlayer
        val refresh = core.javaClass.getDeclaredMethod("refreshRtmpLiveHeadIfNeeded").apply { isAccessible = true }
        fun checkAt(ms: Long) {
            org.mockito.Mockito.`when`(android.os.SystemClock.elapsedRealtime()).thenReturn(ms)
            refresh.invoke(core)
        }
        val source = org.mockito.Mockito.mock(androidx.media3.exoplayer.source.MediaSource::class.java)
        core.field("sourceFactory", org.mockito.Mockito.mock(YlMediaSourceFactory::class.java) { call ->
            if (call.method.name == "create") source else org.mockito.Mockito.RETURNS_DEFAULTS.answer(call)
        })
        core.play()
        core.field("hasBeenReady", true)
        org.mockito.Mockito.`when`(player.playWhenReady).thenReturn(true)
        org.mockito.Mockito.`when`(player.playbackState).thenReturn(androidx.media3.common.Player.STATE_READY)
        org.mockito.Mockito.`when`(player.currentPosition).thenReturn(488662L)
        val epoch = core.mediaEpoch
        checkAt(0)
        checkAt(4999)
        assertEquals(0, ledger.attempts)
        org.mockito.Mockito.mockStatic(android.net.Uri::class.java).use { uri ->
            uri.`when`<android.net.Uri> { android.net.Uri.parse("rtmp://owned.test/live/key") }
                .thenReturn(org.mockito.Mockito.mock(android.net.Uri::class.java))
            checkAt(5000)
            checkAt(15000)
        }
        assertTrue(core.mediaEpoch > epoch)
        assertEquals(1, ledger.attempts)
        org.mockito.Mockito.verify(player).prepare()
    }

    @Test fun frozenReadyClockRequiresContinuousDemandInTheSameEpoch() {
        val clock = YlRtmpLiveModePolicy()
        assertFalse(clock.stalled(0, 488662, true))
        assertFalse(clock.stalled(4999, 488662, true))
        assertTrue(clock.stalled(5000, 488662, true))
        clock.refreshed()
        assertFalse(clock.stalled(5100, 488662, true))
        assertFalse(clock.stalled(10500, 488663, true))
        clock.paused()
        assertFalse(clock.stalled(32000, 488663, true))
        assertFalse(clock.stalled(39000, 488663, false))
        assertFalse(clock.stalled(45000, 488663, true))
    }

    @Test fun delayedVisibilityTrimCannotParkAnAlreadyVisiblePlayer() {
        assertTrue(staleUiHidden(20, 1))
        assertFalse(staleUiHidden(20, 0))
        assertFalse(staleUiHidden(15, 1))
        assertFalse(staleUiHidden(80, 1))
    }

    @Test fun hiddenTrimAndImmediateForegroundRestoreOnlyOnce() = runTest {
        val f = SessionFixture(StandardTestDispatcher(testScheduler))
        val id = f.coordinator.load(rtmp("trim")).sessionId
        f.coordinator.play(AndroidSessionCommand(id))
        runCurrent()
        f.coordinator.onTrimMemory(20)
        f.coordinator.onForeground()
        runCurrent()
        val engine = f.engines.single()
        assertTrue(engine.memoryLevels.isEmpty())
        assertTrue(engine.playing)
        f.finish()
    }

    private fun rtmp(id:String, scheme:String="rtmp") = request(id).let { it.copy(source=it.source.copy(locator="$scheme://owned.test/live/key",intent=AndroidStreamIntent.LIVE,format=AndroidMediaFormat.AUTOMATIC)) }
    @Test fun `secure live session uses the same no seek policy`() = runTest {
        val f=SessionFixture(StandardTestDispatcher(testScheduler))
        val id = f.coordinator.load(rtmp("secure","rtmps")).sessionId
        assertEquals(YlFailureKind.POLICY_UNSUPPORTED, assertFailsWith<YlBoundaryException> {
            f.coordinator.seekTo(AndroidSeekCommand(id, 900L))
        }.kind)
        assertEquals(1, f.engines.size)
        f.finish()
    }
    @Test fun `runtime time seek rejects zero and nonzero before changing intent`() = runTest {
        val f=SessionFixture(StandardTestDispatcher(testScheduler))
        val id=f.coordinator.load(rtmp("live")).sessionId
        for(position in listOf(0L,900L)) assertEquals(YlFailureKind.POLICY_UNSUPPORTED, assertFailsWith<YlBoundaryException> { f.coordinator.seekTo(AndroidSeekCommand(id,position)) }.kind)
        runCurrent()
        assertEquals(0L,f.engines.single().position)
        f.coordinator.onBackground(); runCurrent(); f.coordinator.onForeground(); runCurrent()
        assertEquals(0L,f.engines.single().position)
        f.finish()
    }
    @Test fun `fresh epochs fence stale callbacks and preserve spent automatic budget`() {
        val r=YlRtmpRecovery(); r.committed=true
        assertEquals(500L,r.next(YlFailureKind.RTMP_DISCONNECTED,true))
        val old=r.invalidate()
        repeat(10) { r.invalidate() }
        assertFalse(r.accepts(old)); assertTrue(r.accepts(r.epoch))
        assertEquals(1,r.attempts)
        assertEquals(1000L,r.next(YlFailureKind.RTMP_DISCONNECTED,true))
    }
    @Test fun `Core defers transient failure while paused without reserving and Stop discards it`() = recoveryCore { core,ledger,queue ->
        core.pause()
        assertTrue(core.recover(YlFailureKind.RTMP_DISCONNECTED,true))
        assertEquals(0,ledger.attempts);assertTrue(queue.isEmpty())
        core.play()
        assertEquals(1,ledger.attempts);assertEquals(500L,queue.single().second)
        core.pause();assertTrue(queue.isEmpty())
        core.stop();core.play()
        assertTrue(queue.isEmpty());assertEquals(1,ledger.attempts)
    }
    @Test fun `Core pause retains reserved backoff and rapid play cannot lose or double debit continuation`() = recoveryCore { core,ledger,queue ->
        core.play()
        assertTrue(core.recover(YlFailureKind.RTMP_DISCONNECTED,true))
        val callback=queue.single().first
        org.mockito.Mockito.`when`(android.os.SystemClock.elapsedRealtime()).thenReturn(200L)
        repeat(20) {
            core.pause();assertTrue(queue.isEmpty())
            callback.run() // Simulate an already dequeued cancelled Handler callback.
            core.play();assertEquals(1,queue.size);assertEquals(300L,queue.single().second);assertNotSame(callback,queue.single().first)
            callback.run();assertEquals(1,queue.size) // Old ticket cannot execute after resume.
        }
        assertEquals(1,ledger.attempts)
        val fakeMediaSource=org.mockito.Mockito.mock(androidx.media3.exoplayer.source.MediaSource::class.java)
        val factory=org.mockito.Mockito.mock(YlMediaSourceFactory::class.java) { call ->
            if(call.method.name=="create") fakeMediaSource else org.mockito.Mockito.RETURNS_DEFAULTS.answer(call)
        }
        core.field("sourceFactory",factory)
        val epoch=core.mediaEpoch
        org.mockito.Mockito.mockStatic(android.net.Uri::class.java).use { uri ->
            uri.`when`<android.net.Uri> { android.net.Uri.parse("rtmp://owned.test/live/key") }.thenReturn(org.mockito.Mockito.mock(android.net.Uri::class.java))
            queue.removeAt(0).first.run()
        }
        assertTrue(core.mediaEpoch>epoch);assertTrue(queue.isEmpty());assertEquals(1,ledger.attempts)
        val player=core.javaClass.getDeclaredField("exoPlayer").apply { isAccessible=true }.get(core) as androidx.media3.exoplayer.ExoPlayer
        org.mockito.Mockito.verify(player).prepare()
        core.stop();callback.run();assertTrue(queue.isEmpty());assertEquals(1,ledger.attempts)
    }
    @Test fun `Core keeps permanent and exhausted failures terminal while paused`() = recoveryCore { core,ledger,queue ->
        core.pause()
        assertFalse(core.recover(YlFailureKind.RTMP_STREAM_UNAVAILABLE,false))
        repeat(3) { ledger.next(YlFailureKind.RTMP_DISCONNECTED,true) }
        assertFalse(core.recover(YlFailureKind.RTMP_DISCONNECTED,true))
        assertTrue(queue.isEmpty());assertEquals(3,ledger.attempts)
    }
    @Test fun `Stop discards unreserved paused recovery and play does not resurrect it`() = recoveryCore { core,ledger,queue ->
        core.pause();assertTrue(core.recover(YlFailureKind.RTMP_DISCONNECTED,true))
        core.stop();core.play()
        assertEquals(0,ledger.attempts);assertTrue(queue.isEmpty())
    }
    @Test fun `recovery publishes the typed RTMP cause after play resumes`() {
        for (kind in listOf(YlFailureKind.RTMP_DISCONNECTED, YlFailureKind.RTMP_HANDSHAKE_FAILED)) {
            val observed = mutableListOf<YlEngineEvent>()
            recoveryCore(observed) { core, _, _ ->
                core.pause()
                assertTrue(core.recover(kind, true))
                core.play()
            }
            val events = SessionEvents()
            val reducer = YlStateReducer(events, clockMs = { 10L })
            reducer.commit(YlSessionIdentity("a1-s1", "r1"), YlOutputIdentity(1, true))
            reducer.retry(observed.filterIsInstance<YlEngineEvent.Retry>().single())
            val retry = events.retries.single()
            assertEquals(kind.code, retry.failure.code)
            assertEquals(AndroidFailureScope.SESSION, retry.failure.scope)
            assertTrue(retry.failure.retryable)
            assertEquals(500L, retry.delayMs)
        }
    }

    private fun recoveryCore(observed: MutableList<YlEngineEvent>? = null, action:(YlMedia3Core,YlRtmpRecovery,MutableList<Pair<Runnable,Long>>)->Unit) {
        val handler=org.mockito.Mockito.mock(android.os.Handler::class.java)
        val queue=mutableListOf<Pair<Runnable,Long>>()
        org.mockito.Mockito.doAnswer { call -> queue.add((call.arguments[0] as Runnable) to (call.arguments[1] as Long));true }
            .`when`(handler).postDelayed(org.mockito.Mockito.any(Runnable::class.java),org.mockito.Mockito.anyLong())
        org.mockito.Mockito.doAnswer { call -> queue.removeAll { it.first === call.arguments[0] };null }
            .`when`(handler).removeCallbacks(org.mockito.Mockito.any(Runnable::class.java))
        org.mockito.Mockito.doAnswer { queue.clear();null }.`when`(handler).removeCallbacksAndMessages(null)
        withCore(coreSource=rtmp("core").source,coreHandler=handler) { core,_,events ->
            val ledger=YlRtmpRecovery().apply { committed=true }
            core.field("rtmpRecovery",ledger);core.field("active",true)
            action(core,ledger,queue)
            observed?.addAll(events)
        }
    }
    private fun YlMedia3Core.recover(kind:YlFailureKind, transient:Boolean):Boolean =
        javaClass.getDeclaredMethod("tryRtmpRecovery",androidx.media3.common.PlaybackException::class.java).apply { isAccessible=true }
            .invoke(this,androidx.media3.common.PlaybackException("owned test",YlRtmpException(kind,transient),androidx.media3.common.PlaybackException.ERROR_CODE_IO_UNSPECIFIED)) as Boolean

}
