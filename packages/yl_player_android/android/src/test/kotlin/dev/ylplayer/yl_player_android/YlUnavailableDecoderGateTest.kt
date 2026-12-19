package dev.ylplayer.yl_player_android

import dev.ylplayer.yl_player_android.pigeon.*
import kotlinx.coroutines.runBlocking
import kotlin.test.*

class YlUnavailableDecoderGateTest {
    @Test fun pausedRestoreRequiresCurrentReadinessRatherThanPlaybackHistory() = runBlocking {
        val gate = YlInitializedDecoderGate(AndroidDecoderPolicy.SYSTEM_DEFAULT)
        val paused = YlEngineSnapshot(status = AndroidPlaybackStatus.PAUSED, reachedReady = true)
        gate.accept(paused)
        assertFalse(gate.ready.isCompleted)
        gate.accept(paused.copy(status = AndroidPlaybackStatus.BUFFERING, decoderReadyWhilePaused = true))
        assertFalse(gate.ready.isCompleted)
        gate.accept(paused.copy(decoderReadyWhilePaused = true))
        assertTrue(gate.ready.isCompleted)
        assertEquals(AndroidPlaybackStatus.PAUSED, gate.ready.await().status)
    }

    @Test fun pausedRestoreStillRequiresHardwareDecoderEvidence() = runBlocking {
        val gate = YlInitializedDecoderGate(AndroidDecoderPolicy.HARDWARE_REQUIRED)
        val paused = YlEngineSnapshot(status = AndroidPlaybackStatus.PAUSED, decoderReadyWhilePaused = true,
            videoTracks = listOf(AndroidTrackMessage("avc", AndroidTrackKind.VIDEO, isSelected = true)))
        gate.accept(paused)
        assertFalse(gate.ready.isCompleted)
        gate.accept(paused.copy(decoderIdentity = "software", decoderMode = AndroidDecoderMode.SOFTWARE))
        assertTrue(gate.ready.isCompleted)
        assertEquals(YlFailureKind.DECODER_UNAVAILABLE, assertFailsWith<YlBoundaryException> { gate.ready.await() }.kind)
        gate.reset()
        gate.accept(paused.copy(decoderIdentity = "hardware", decoderMode = AndroidDecoderMode.HARDWARE))
        assertTrue(gate.ready.isCompleted)
        assertEquals(AndroidPlaybackStatus.PAUSED, gate.ready.await().status)
    }

    @Test fun networkFailureSurvivesTheReadinessFuture() = runBlocking {
        val gate = YlInitializedDecoderGate(AndroidDecoderPolicy.SYSTEM_DEFAULT)
        gate.fail(YlFailureKind.NETWORK_FAILED, YlHttpStatusException(503))
        val failure = assertFailsWith<YlBoundaryException> { gate.ready.await() }
        assertEquals("network.http_status.503", YlFailureMapper(YlSafeDiagnostics {}).toMessage(failure).code)
    }

    @Test fun declaredButUnselectedVideoCannotWaitForAnImpossibleDecoderIdentity() = runBlocking {
        val gate=YlInitializedDecoderGate(AndroidDecoderPolicy.HARDWARE_REQUIRED)
        gate.accept(YlEngineSnapshot(status=AndroidPlaybackStatus.READY,
            videoTracks=listOf(AndroidTrackMessage("av1",AndroidTrackKind.VIDEO,isSelected=false)),
            audioTracks=listOf(AndroidTrackMessage("opus",AndroidTrackKind.AUDIO,isSelected=true))))
        assertTrue(gate.ready.isCompleted,"Unsupported declared video must fail without waiting for decoder initialization")
        val error=assertFailsWith<YlBoundaryException> { gate.ready.await() }
        assertEquals(YlFailureKind.DECODER_UNAVAILABLE,error.kind)
    }
    @Test fun selectedVideoStillWaitsForActualIdentity() {
        val gate=YlInitializedDecoderGate(AndroidDecoderPolicy.HARDWARE_REQUIRED)
        gate.accept(YlEngineSnapshot(status=AndroidPlaybackStatus.READY,
            videoTracks=listOf(AndroidTrackMessage("avc",AndroidTrackKind.VIDEO,isSelected=true))))
        assertFalse(gate.ready.isCompleted)
    }
}
