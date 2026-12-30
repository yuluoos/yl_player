package dev.ylplayer.yl_player_android

import android.hardware.display.DisplayManager
import android.os.Handler
import android.view.Display
import android.view.Surface
import org.mockito.ArgumentCaptor
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import org.mockito.Mockito.*
import kotlin.test.*

class YlDolbyDisplayTest {
    private fun dolby() = Format.Builder().setSampleMimeType(MimeTypes.VIDEO_DOLBY_VISION)
        .setCodecs("dvhe.08.06").build()

    @Test fun unverifiedHolderMustNotInheritInitialDisplay() = withCore { core, player, _ ->
        val surface = mock(Surface::class.java)
        val format = dolby()
        `when`(player.videoFormat).thenReturn(format)
        val error = assertFailsWith<YlBoundaryException> {
            core.switchNativeOutput(surface, YlOutputIdentity(1, true))
        }
        assertEquals(YlFailureKind.DOLBY_VISION_UNSUPPORTED, error.kind)
        verify(player, never()).setVideoSurface(surface)
    }

    @Suppress("DEPRECATION")
    private fun display(vararg types: Int): Display {
        val display = mock(Display::class.java)
        val hdr = mock(Display.HdrCapabilities::class.java)
        `when`(display.isValid).thenReturn(true)
        `when`(display.hdrCapabilities).thenReturn(hdr)
        `when`(hdr.supportedHdrTypes).thenReturn(types)
        return display
    }

    @Test fun currentModeOverridesAggregateCapabilities() {
        val panel = display(Display.HdrCapabilities.HDR_TYPE_DOLBY_VISION)
        val mode = mock(Display.Mode::class.java)
        `when`(panel.mode).thenReturn(mode)
        `when`(mode.supportedHdrTypes).thenReturn(intArrayOf(Display.HdrCapabilities.HDR_TYPE_HDR10))
        assertTrue(supportsDolbyDisplay(panel, 33))
        assertFalse(supportsDolbyDisplay(panel, 34))
        `when`(mode.supportedHdrTypes).thenReturn(intArrayOf(Display.HdrCapabilities.HDR_TYPE_DOLBY_VISION))
        assertTrue(supportsDolbyDisplay(panel, 34))
        `when`(panel.isValid).thenReturn(false)
        assertFalse(supportsDolbyDisplay(panel, 34))
    }

    @Test fun protectedOutputRejectsNonDolbyHolderBeforeParkingOrAttaching() {
        val manager = mock(DisplayManager::class.java)
        val primary = display(Display.HdrCapabilities.HDR_TYPE_DOLBY_VISION)
        val secondary = display(Display.HdrCapabilities.HDR_TYPE_HDR10)
        `when`(manager.getDisplay(0)).thenReturn(primary)
        `when`(manager.getDisplay(9)).thenReturn(secondary)
        val drm = mock(androidx.media3.exoplayer.drm.DrmSessionManager::class.java)
        withCore(coreSource = source().copy(format = dev.ylplayer.yl_player_android.pigeon.AndroidMediaFormat.DASH),
            protectedDrm = drm, displays = manager) { core, player, _ ->
            val surface = mock(Surface::class.java)
            val format = dolby()
            `when`(player.videoFormat).thenReturn(format)
            clearInvocations(player)
            val error = assertFailsWith<YlBoundaryException> {
                core.switchProtectedOutput(surface, YlOutputIdentity(2, true), 9)
            }
            assertEquals(YlFailureKind.DOLBY_VISION_UNSUPPORTED, error.kind)
            verify(player, never()).setVideoSurface(any())
            verify(manager).unregisterDisplayListener(any())
        }
    }

    @Test fun lostModePausesCurrentNativeOutputOnlyOnce() {
        val manager = mock(DisplayManager::class.java)
        val valid = display(Display.HdrCapabilities.HDR_TYPE_DOLBY_VISION)
        `when`(manager.getDisplay(4)).thenReturn(valid)
        withCore(displays = manager) { core, player, events ->
            val surface = mock(Surface::class.java)
            val format = dolby()
            `when`(player.videoFormat).thenReturn(format)
            core.switchNativeOutput(surface, YlOutputIdentity(1, true), 4)
            verify(player).setVideoSurface(surface)
            val capture = ArgumentCaptor.forClass(DisplayManager.DisplayListener::class.java)
            verify(manager).registerDisplayListener(capture.capture(), any())
            val listener = capture.value
            val changed = display(Display.HdrCapabilities.HDR_TYPE_HLG)
            `when`(manager.getDisplay(4)).thenReturn(changed)
            listener.onDisplayChanged(0)
            assertTrue(events.none { it is YlEngineEvent.Failed })
            listener.onDisplayChanged(4)
            listener.onDisplayRemoved(4)
            verify(player).pause()
            verify(manager).unregisterDisplayListener(listener)
            assertEquals(YlFailureKind.DOLBY_VISION_UNSUPPORTED, events.filterIsInstance<YlEngineEvent.Failed>().single().kind)
        }
    }

    @Test fun reusedDisplayNumberCannotForwardOldRemovalOrParkedEvents() {
        val manager = mock(DisplayManager::class.java)
        val handler = mock(Handler::class.java)
        val valid = display(Display.HdrCapabilities.HDR_TYPE_DOLBY_VISION)
        `when`(manager.getDisplay(7)).thenReturn(valid)
        var failures = 0
        val gate = YlDolbyDisplay(manager, handler) { failures++ }
        gate.attach(7, false)
        verifyNoInteractions(manager)
        gate.select(true)
        gate.attach(7, true)
        gate.select(false)
        gate.select(true)
        val capture = ArgumentCaptor.forClass(DisplayManager.DisplayListener::class.java)
        verify(manager, times(3)).registerDisplayListener(capture.capture(), eq(handler))
        val (old, parked, current) = capture.allValues
        old.onDisplayRemoved(7)
        parked.onDisplayRemoved(7)
        assertEquals(0, failures)
        current.onDisplayRemoved(7)
        assertEquals(1, failures)
        gate.detach()
        verify(manager, times(3)).unregisterDisplayListener(any())
    }
}
