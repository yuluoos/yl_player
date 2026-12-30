package dev.ylplayer.yl_player_android

import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Handler
import android.view.Display

@Suppress("DEPRECATION")
internal fun supportsDolbyDisplay(display: Display?, api: Int = Build.VERSION.SDK_INT): Boolean {
    if (display == null || !display.isValid) return false
    val types = if (supportsAndroidApi(34, api)) display.mode.supportedHdrTypes
        else display.hdrCapabilities?.supportedHdrTypes
    return types?.contains(Display.HdrCapabilities.HDR_TYPE_DOLBY_VISION) == true
}

/** Worker-owned. The decoder may survive a holder replacement or a mode switch.
 * Follow only the current public output, never a parked private surface. */
internal class YlDolbyDisplay(
    private val manager: DisplayManager?,
    private val handler: Handler,
    private val onLost: () -> Unit,
) {
    private var target: Int? = null
    private var listener: DisplayManager.DisplayListener? = null

    fun attach(displayId: Int?, dolby: Boolean) {
        detach()
        target = displayId ?: Display.INVALID_DISPLAY
        select(dolby)
    }

    fun select(dolby: Boolean) {
        val id = target ?: return
        if (!dolby) {
            stopListening()
            return
        }
        val displays = manager
        if (id == Display.INVALID_DISPLAY || displays == null) unsupported()
        if (listener == null) {
            val watch = object : DisplayManager.DisplayListener {
                override fun onDisplayAdded(displayId: Int) = Unit
                override fun onDisplayChanged(displayId: Int) {
                    if (listener === this && displayId == id && !supportsDolbyDisplay(displays.getDisplay(id))) {
                        lost()
                    }
                }
                override fun onDisplayRemoved(displayId: Int) {
                    if (listener === this && displayId == id) lost()
                }
                private fun lost() {
                    detach()
                    onLost()
                }
            }
            displays.registerDisplayListener(watch, handler)
            listener = watch
        }
        // Register first to close the gap between checking and subscribing.
        if (!supportsDolbyDisplay(displays.getDisplay(id))) unsupported()
    }

    private fun unsupported(): Nothing {
        detach()
        throw YlBoundaryException(YlFailureKind.DOLBY_VISION_UNSUPPORTED)
    }

    fun detach() {
        target = null
        stopListening()
    }

    private fun stopListening() {
        val previous = listener ?: return
        listener = null
        manager?.unregisterDisplayListener(previous)
    }
}
