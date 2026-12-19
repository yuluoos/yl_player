package dev.ylplayer.yl_player_android

import android.os.Handler
import android.os.SystemClock
import androidx.test.platform.app.InstrumentationRegistry
import dev.ylplayer.yl_player_android.pigeon.*
import io.flutter.view.TextureRegistry
import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

class YlDecoderReacquireInstrumentedTest {
    private enum class Scenario {
        PEER, PAUSED, FINISHED, FINISHED_WITH_PEER, BACKGROUND_PLAY, FAILED_REPLACEMENT, FAILED_PEER,
        SPEED_PREPARE, SPEED_BACKGROUND, AUDIO_PREPARE
    }

    @Test fun audioSwitchWhilePreparingSurvivesFailedActivation() = runScenario(Scenario.AUDIO_PREPARE)

    @Test fun speedChangesWhileReplacementPrepares() = runScenario(Scenario.SPEED_PREPARE)

    @Test fun queuedSpeedSurvivesBackgroundDuringSeek() = runScenario(Scenario.SPEED_BACKGROUND)

    @Test fun failedReplacementDuringForegroundResumesVideo() = runScenario(Scenario.FAILED_REPLACEMENT)

    @Test fun failedPeerDuringForegroundResumesVideo() = runScenario(Scenario.FAILED_PEER)

    @Test fun backgroundPlayOverridesAutomaticResumeOfPreviousOwner() = runScenario(Scenario.BACKGROUND_PLAY)

    @Test fun pauseBeforePeerReleaseReturnsDecoderAndAllowsRetry() = runScenario(Scenario.PEER)

    @Test fun pausedForegroundRestoreCompletesBeforeExplicitReplay() = runScenario(Scenario.PAUSED)

    @Test fun completedForegroundWaitsForInteriorSeek() = runScenario(Scenario.FINISHED)

    @Test fun completedForegroundLeavesPeerPlaying() = runScenario(Scenario.FINISHED_WITH_PEER)

    private fun runScenario(scenario: Scenario) = runBlocking<Unit> {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val context = instrumentation.targetContext
        fun mark(step: String) = instrumentation.sendStatus(2, android.os.Bundle().apply {
            putString("stream", "handoff $step\n")
        })
        val file = File.createTempFile("peer", ".mkv", context.cacheDir)
        val asset = if (scenario == Scenario.AUDIO_PREPARE) "two_audio_tracks.mkv" else "format_matrix/mkv-avc-aac.mkv"
        instrumentation.context.assets.open(asset).use { input ->
            file.outputStream().use(input::copyTo)
        }
        val source = AndroidSourceMessage(AndroidSourceKind.FILE, file.absolutePath,
            AndroidStreamIntent.ON_DEMAND, AndroidMediaFormat.AUTOMATIC)
        val options = AndroidLoadOptionsMessage(true,
            bufferStrategy = AndroidBufferStrategyMessage(AndroidBufferKind.AUTOMATIC),
            videoConstraints = AndroidVideoConstraintsMessage())
        val player = AndroidPlayerOptionsMessage(AndroidDecoderPolicy.HARDWARE_PREFERRED,
            AndroidAudioPolicy.APP_MANAGED, 100)
        val leases = YlDecoderLeaseCoordinator()
        val released = CompletableDeferred<Unit>()
        val acknowledge = CompletableDeferred<Unit>()
        val interrupted = CompletableDeferred<Unit>()
        val interruptRestore = scenario == Scenario.FAILED_REPLACEMENT || scenario == Scenario.FAILED_PEER
        val frameError = AtomicReference<Throwable?>()
        class Video(val id: Long) {
            val probe = YlDashSurfaceProbe(Handler(context.mainLooper))
            val frames = AtomicInteger()
            val output = YlVideoOutput(object : TextureRegistry.SurfaceTextureEntry {
                override fun id() = id
                override fun surfaceTexture() = probe.texture
                override fun release() = Unit
            })
            var restores = 0
            var restoredSpeed: Double? = null
            var speedAcceptedAt: Long? = null
            val factory = YlPlaybackEngineFactory { identity, media, load ->
                val engine = YlMedia3Engine(context, identity, media, load, player)
                object : YlPlaybackEngineAdapter by engine {
                    override suspend fun prepare() {
                        engine.prepare()
                        if (identity.loadRequestId == "slow") {
                            interrupted.complete(Unit)
                            acknowledge.await()
                            if (scenario != Scenario.AUDIO_PREPARE) throw YlBoundaryException(YlFailureKind.SOURCE_MISSING)
                        }
                        if (identity.loadRequestId == "bad") throw YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
                    }
                    override suspend fun activate(output: YlSessionVideoOutput) {
                        if (scenario == Scenario.AUDIO_PREPARE && identity.loadRequestId == "slow")
                            throw YlBoundaryException(YlFailureKind.DECODER_UNAVAILABLE)
                        engine.activate(output)
                    }
                    override suspend fun setPlaybackSpeed(speed: Double) {
                        engine.setPlaybackSpeed(speed)
                        speedAcceptedAt = SystemClock.elapsedRealtime()
                    }
                    override suspend fun seekTo(positionMs: Long) {
                        engine.seekTo(positionMs)
                        if (scenario == Scenario.SPEED_BACKGROUND) {
                            interrupted.complete(Unit)
                            acknowledge.await()
                        }
                    }
                    override fun registerCallback(callback: (YlSessionIdentity, YlEngineEvent) -> Unit) {
                        var previous: AndroidPlaybackStatus? = null
                        engine.registerCallback { session, event ->
                            if (event is YlEngineEvent.Snapshot && previous != event.value.status) {
                                previous = event.value.status
                                if (restores > 0) mark("video $id state=$previous")
                            }
                            callback(session, event)
                        }
                    }
                    override suspend fun quiesce(): YlEngineRestorePoint {
                        val point = engine.quiesce()
                        if (scenario == Scenario.SPEED_BACKGROUND) released.complete(Unit)
                        mark("video $id yielded at ${point.positionMs} play=${point.playbackIntended}")
                        if (id == 2L) {
                            released.complete(Unit)
                            acknowledge.await()
                        }
                        return point
                    }
                    override suspend fun restore(point: YlEngineRestorePoint, output: YlSessionVideoOutput) {
                        restores++
                        restoredSpeed = point.speed
                        mark("video $id restoring at ${point.positionMs} play=${point.playbackIntended}")
                        if (interruptRestore && id == 1L && restores == 1) {
                            interrupted.complete(Unit)
                            awaitCancellation()
                        }
                        engine.restore(point, output)
                        mark("video $id restored")
                    }
                }
            }
            val coordinator = YlSessionCoordinator(id, player, output, factory)
            suspend fun start(): AndroidSessionCommand {
                probe.observe({ _, _, _, _ -> frames.incrementAndGet() }, frameError::set)
                coordinator.setVolume(0.0)
                val reply = coordinator.load(AndroidLoadRequest("video$id", source, options))
                progress(0, 0)
                mark("video $id playing")
                return AndroidSessionCommand(reply.sessionId)
            }
            suspend fun sampleSpeed(): Double {
                val start = coordinator.initialState.timeline.positionMs
                val before = frames.get()
                val began = SystemClock.elapsedRealtime()
                delay(750)
                val elapsed = SystemClock.elapsedRealtime() - began
                val advanced = coordinator.initialState.timeline.positionMs - start
                mark("$scenario elapsed=$elapsed advanced=$advanced frames=${frames.get() - before} restoredSpeed=$restoredSpeed")
                assertTrue(frames.get() > before)
                return advanced.toDouble() / elapsed
            }
            suspend fun progress(before: Int, position: Long) {
                while (frames.get() <= before || coordinator.initialState.status != AndroidPlaybackStatus.PLAYING ||
                    coordinator.initialState.timeline.positionMs < position + 250) {
                    frameError.get()?.let { throw it }
                    check(coordinator.initialState.failure == null)
                    delay(20)
                }
            }
        }
        val a = Video(1)
        val b = Video(2)
        try {
            withContext(Dispatchers.Main) {
                a.coordinator.bindLeases(leases)
                b.coordinator.bindLeases(leases)
                withTimeout(30000) {
                    val first = a.start()
                    if (scenario == Scenario.AUDIO_PREPARE) {
                        val current = a.coordinator
                        // Keep this short dual-audio sample away from EOF while the candidate waits.
                        current.pause(first)
                        while (current.initialState.status != AndroidPlaybackStatus.PAUSED) delay(20)
                        val target = current.initialState.audioTracks.single { !it.isSelected }
                        fun selected() = current.initialState.audioTracks.any { it.id == target.id && it.isSelected }
                        val load = async { runCatching { current.load(AndroidLoadRequest("slow", source, options)) } }
                        interrupted.await()
                        val switch = async { current.selectAudioTrack(AndroidTrackCommand(first.sessionId, target.id)) }
                        val observed = withTimeoutOrNull(2000) {
                            switch.await()
                            while (!selected()) delay(20)
                            true
                        } == true
                        mark("audio before handoff acknowledged=${switch.isCompleted} selected=$observed")
                        assertFalse(load.isCompleted)
                        acknowledge.complete(Unit)
                        val failure = load.await().exceptionOrNull()
                        assertEquals(YlFailureKind.DECODER_UNAVAILABLE, (failure as? YlBoundaryException)?.kind)
                        switch.await()
                        assertEquals(first.sessionId, current.initialState.sessionId)
                        assertEquals(1, a.restores)
                        val before = a.frames.get()
                        current.play(first)
                        a.progress(before, current.initialState.timeline.positionMs)
                        mark("audio after rollback selected=${selected()} frames=${a.frames.get() - before}")
                        assertTrue(observed)
                        assertTrue(selected())
                        return@withTimeout
                    }
                    if (scenario == Scenario.SPEED_PREPARE) {
                        val load = async { runCatching { a.coordinator.load(AndroidLoadRequest("slow", source, options)) } }
                        interrupted.await()
                        val requestedAt = SystemClock.elapsedRealtime()
                        a.coordinator.setPlaybackSpeed(AndroidSpeedCommand(first.sessionId, 2.0))
                        // Already queued audio can still be playing at the old rate.
                        // Check command delivery separately from sustained media speed.
                        a.sampleSpeed()
                        val acceptedAfter = a.speedAcceptedAt?.minus(requestedAt)
                        mark("speed command acknowledged after $acceptedAfter ms")
                        val rate = a.sampleSpeed()
                        assertFalse(load.isCompleted)
                        acknowledge.complete(Unit)
                        val failure = load.await().exceptionOrNull()
                        assertEquals(YlFailureKind.SOURCE_MISSING, (failure as? YlBoundaryException)?.kind)
                        assertEquals(first.sessionId, a.coordinator.initialState.sessionId)
                        a.progress(a.frames.get(), a.coordinator.initialState.timeline.positionMs)
                        assertNotNull(acceptedAfter)
                        assertTrue("Expected 2x playback", rate > 1.4)
                        return@withTimeout
                    }
                    if (scenario == Scenario.SPEED_BACKGROUND) {
                        a.coordinator.seekTo(AndroidSeekCommand(first.sessionId, 500))
                        interrupted.await()
                        a.coordinator.setPlaybackSpeed(AndroidSpeedCommand(first.sessionId, 2.0))
                        a.coordinator.onBackground()
                        released.await()
                        acknowledge.complete(Unit)
                        while (leases.owner != null) delay(20)
                        val before = a.frames.get()
                        a.coordinator.onForeground()
                        a.progress(before, 500)
                        assertTrue("Expected 2x playback", a.sampleSpeed() > 1.4)
                        assertEquals(2.0, a.restoredSpeed)
                        return@withTimeout
                    }
                    if (interruptRestore) {
                        val owner = checkNotNull(leases.owner)
                        a.coordinator.onBackground()
                        while (leases.owner != null) delay(20)
                        val before = a.frames.get()
                        val saved = a.coordinator.initialState.timeline.positionMs
                        a.coordinator.onForeground()
                        interrupted.await()
                        val target = if (scenario == Scenario.FAILED_PEER) b else a
                        target.coordinator.setVolume(0.0)
                        val failure = runCatching {
                            target.coordinator.load(AndroidLoadRequest("bad", source, options))
                        }.exceptionOrNull()
                        assertEquals(YlFailureKind.DECODER_UNAVAILABLE, (failure as? YlBoundaryException)?.kind)
                        withTimeoutOrNull(5000) {
                            while (leases.owner == null && a.coordinator.initialState.failure == null) delay(20)
                        }
                        mark("$scenario restored=${owner === leases.owner} attempts=${a.restores} state=${a.coordinator.initialState.status}")
                        assertSame(owner, leases.owner)
                        assertEquals(first.sessionId, a.coordinator.initialState.sessionId)
                        a.progress(before, saved)
                        mark("$scenario frames=${a.frames.get() - before} position=$saved to ${a.coordinator.initialState.timeline.positionMs}")
                        return@withTimeout
                    }
                    if (scenario == Scenario.BACKGROUND_PLAY) {
                        val selected = checkNotNull(leases.owner)
                        val second = b.start()
                        acknowledge.complete(Unit)
                        a.coordinator.onBackground()
                        b.coordinator.onBackground()
                        while (leases.owner != null) delay(20)
                        val before = a.frames.get()
                        val saved = a.coordinator.initialState.timeline.positionMs
                        a.coordinator.play(first)
                        assertNull(leases.owner)
                        a.coordinator.onForeground()
                        b.coordinator.onForeground()
                        while (leases.owner == null) {
                            check(a.coordinator.initialState.failure == null && b.coordinator.initialState.failure == null)
                            delay(20)
                        }
                        mark("selected A=${selected === leases.owner} restores A=${a.restores} B=${b.restores}")
                        assertSame(selected, leases.owner)
                        a.progress(before, saved)
                        assertEquals(0, b.restores)
                        assertEquals(AndroidPlaybackStatus.PAUSED, b.coordinator.initialState.status)
                        mark("selected A frames=${a.frames.get() - before} position=$saved to ${a.coordinator.initialState.timeline.positionMs}")
                        val last = b.frames.get()
                        val prior = b.coordinator.initialState.timeline.positionMs
                        b.coordinator.play(second)
                        b.progress(last, prior)
                        assertEquals(AndroidPlaybackStatus.PAUSED, a.coordinator.initialState.status)
                        mark("switch B frames=${b.frames.get() - last} position=$prior to ${b.coordinator.initialState.timeline.positionMs}")
                        return@withTimeout
                    }
                    if (scenario == Scenario.FINISHED || scenario == Scenario.FINISHED_WITH_PEER) {
                        while (a.coordinator.initialState.status != AndroidPlaybackStatus.COMPLETED) {
                            check(a.coordinator.initialState.failure == null)
                            delay(20)
                        }
                        val end = a.coordinator.initialState.timeline.positionMs
                        a.coordinator.onBackground()
                        while (leases.owner != null) delay(20)
                        val withPeer = scenario == Scenario.FINISHED_WITH_PEER
                        acknowledge.complete(Unit)
                        if (withPeer) b.start()
                        val owner = leases.owner
                        val frames = b.frames.get()
                        val position = b.coordinator.initialState.timeline.positionMs
                        a.coordinator.onForeground()
                        delay(350)
                        mark("finished peer=$withPeer end=$end restores=${a.restores} sameOwner=${owner === leases.owner} B=${b.coordinator.initialState.status}")
                        assertSame(owner, leases.owner)
                        assertEquals(0, a.restores)
                        assertEquals(AndroidPlaybackStatus.COMPLETED, a.coordinator.initialState.status)
                        assertEquals(end, a.coordinator.initialState.timeline.positionMs)
                        a.coordinator.seekTo(AndroidSeekCommand(first.sessionId, 1000))
                        if (withPeer) {
                            b.progress(frames, position)
                            delay(200)
                            assertSame(owner, leases.owner)
                            assertEquals(0, a.restores)
                            mark("B uninterrupted frames=${b.frames.get() - frames} position=$position to ${b.coordinator.initialState.timeline.positionMs}")
                        } else {
                            while (a.coordinator.initialState.status != AndroidPlaybackStatus.PAUSED) {
                                check(a.coordinator.initialState.failure == null)
                                delay(20)
                            }
                            delay(250)
                            val state = a.coordinator.initialState
                            mark("preview status=${state.status} position=${state.timeline.positionMs}")
                            assertEquals(AndroidPlaybackStatus.PAUSED, state.status)
                            assertTrue(state.timeline.positionMs in 950L..1100L)
                        }
                        val before = a.frames.get()
                        a.coordinator.play(first)
                        a.progress(before, 1000)
                        assertEquals(1, a.restores)
                        mark("finished replay frames=${a.frames.get() - before} position=${a.coordinator.initialState.timeline.positionMs}")
                        return@withTimeout
                    }
                    if (scenario == Scenario.PAUSED) {
                        a.coordinator.pause(first)
                        while (a.coordinator.initialState.status != AndroidPlaybackStatus.PAUSED) delay(20)
                        val owner = checkNotNull(leases.owner)
                        a.coordinator.onBackground()
                        while (leases.owner != null) delay(20)
                        a.coordinator.onForeground()
                        while (leases.owner == null && a.coordinator.initialState.failure == null) delay(20)
                        val state = a.coordinator.initialState
                        mark("foreground status=${state.status} error=${state.failure?.code}")
                        assertSame(owner, leases.owner)
                        assertEquals(AndroidPlaybackStatus.PAUSED, state.status)
                        val frames = a.frames.get()
                        val position = state.timeline.positionMs
                        a.coordinator.play(first)
                        a.progress(frames, position)
                        mark("foreground replay frames=${a.frames.get() - frames} position=$position to ${a.coordinator.initialState.timeline.positionMs}")
                        return@withTimeout
                    }
                    b.start()
                    val peer = leases.owner
                    val position = b.coordinator.initialState.timeline.positionMs
                    val attempt = async { a.coordinator.play(first) }
                    released.await()
                    a.coordinator.pause(first)
                    mark("A paused before B acknowledged")
                    assertFalse(attempt.isCompleted)
                    val before = b.frames.get()
                    acknowledge.complete(Unit)
                    attempt.await()
                    mark("peer retained=${leases.owner === peer} A restores=${a.restores} B restores=${b.restores}")
                    assertSame(peer, leases.owner)
                    assertEquals(0, a.restores)
                    assertEquals(1, b.restores)
                    b.progress(before, position)
                    mark("B frames=${b.frames.get() - before} position=$position to ${b.coordinator.initialState.timeline.positionMs}")
                    assertEquals(AndroidPlaybackStatus.PAUSED, a.coordinator.initialState.status)
                    val old = a.frames.get()
                    val saved = a.coordinator.initialState.timeline.positionMs
                    a.coordinator.play(first)
                    a.progress(old, saved)
                    mark("retry A frames=${a.frames.get() - old} position=$saved to ${a.coordinator.initialState.timeline.positionMs}")
                    assertEquals(AndroidPlaybackStatus.PAUSED, b.coordinator.initialState.status)
                }
            }
        } finally {
            acknowledge.complete(Unit)
            try {
                withContext(Dispatchers.Main) {
                    withTimeout(10000) { awaitAll(a.coordinator.close(), b.coordinator.close()) }
                }
            } finally {
                a.probe.close()
                b.probe.close()
                file.delete()
            }
        }
    }
}
