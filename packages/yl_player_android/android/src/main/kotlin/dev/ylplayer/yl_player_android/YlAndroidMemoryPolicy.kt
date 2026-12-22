package dev.ylplayer.yl_player_android

import android.content.ComponentCallbacks2

/** Dispatch on the engine worker so memory notifications cannot race player operations. */
@Suppress("DEPRECATION")
internal fun handleAndroidTrimMemory(level: Int, shrink: (limitVideo: Boolean) -> Unit, release: () -> Unit) {
    // RUNNING_CRITICAL still describes a visible app: trim non-essential buffers,
    // not the decoder required by the active load/play operation. Background and
    // onLowMemory (forwarded as COMPLETE) still release playback resources.
    // Compare thresholds, since Android may introduce intermediate levels.
    if (level >= ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN) release()
    else if (level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_MODERATE) {
        // A brief moderate warning can clear without another foreground event.
        // Trim allocations now, but reserve a persistent video cap for LOW or worse.
        shrink(level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW)
    }
}

/** A delayed UI_HIDDEN may arrive after the activity has already restarted.
 * Only the visibility notification is stale. Genuine pressure still applies. */
@Suppress("DEPRECATION")
internal fun staleUiHidden(level: Int, startedActivities: Int) =
    level == ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN && startedActivities > 0
