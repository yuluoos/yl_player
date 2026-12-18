package dev.ylplayer.yl_player_android

import android.os.Handler
import android.os.HandlerThread
import org.junit.Assert.*
import org.junit.Test

class YlMedia3WorkerInstrumentedTest {
    @Test fun releaseCallbacksCanFinishPostingBeforeWorkerExits() {
        val thread = HandlerThread("yl-media3-drain-test").apply { start() }
        try {
            val owner = Handler(thread.looper)
            val analytics = Handler(thread.looper)
            val events = mutableListOf<String>()
            // Run in one turn so shutdown always starts with the release event queued.
            assertTrue(owner.post {
                analytics.post {
                    events.add("release")
                    analytics.postAtFrontOfQueue {
                        events.add("listeners")
                        analytics.post { events.add("complete") }
                    }
                }
                owner.postDelayed({ events.add("stale") }, 60_000)
                owner.quitAfterMedia3Release()
            })
            thread.join(5_000)
            assertFalse("worker still running", thread.isAlive)
            assertEquals(listOf("release", "listeners", "complete"), events)
        } finally {
            thread.quit()
            thread.join(5_000)
        }
    }
}
