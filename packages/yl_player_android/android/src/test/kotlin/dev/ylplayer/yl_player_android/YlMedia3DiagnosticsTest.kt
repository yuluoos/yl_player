package dev.ylplayer.yl_player_android

import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.util.Log as MediaLog
import androidx.media3.common.util.UnstableApi
import kotlin.test.Test
import kotlin.test.assertEquals

@OptIn(UnstableApi::class)
class YlMedia3DiagnosticsTest {
    @Test
    fun arbitraryTagsMessagesAndExceptionsNeverReachTheSink() {
        val lines = mutableListOf<Pair<Int, String>>()
        val logger = YlMedia3Diagnostics { priority, line -> lines.add(priority to line) }
        val text = "https://private.test/token?key=abc\nCookie: private\n at Secret.frame(Secret.kt:9)"
        val failure = object : Exception() {
            override val message: String get() = error("untrusted exception inspected")
            override fun toString(): String = error("untrusted exception formatted")
        }
        logger.d(text, text, failure)
        logger.i(text, text, failure)
        logger.w(text, text, failure)
        logger.e("ExoPlayerImplInternal", text, failure)
        logger.e("MediaCodecRenderer", text, null)
        logger.e("ExoPlayerImplInternal$text", text, null)
        assertEquals(listOf(
            Log.WARN to "Media3 diagnostic",
            Log.ERROR to "Playback engine diagnostic",
            Log.ERROR to "Decoder diagnostic",
            Log.ERROR to "Media3 diagnostic",
        ), lines)
    }

    @Test
    fun loggingFailureDoesNotEscapeTheMedia3Callback() {
        val logger = YlMedia3Diagnostics { _, _ -> error("sink unavailable") }
        logger.e("ExoPlayerImplInternal", "Playback error", Exception("private"))
    }

    @Test
    fun media3DispatchPreservesSeverityAndLogLevel() {
        val lines = mutableListOf<Pair<Int, String>>()
        val level = MediaLog.getLogLevel()
        try {
            MediaLog.setLogger(YlMedia3Diagnostics { priority, line -> lines.add(priority to line) })
            MediaLog.setLogLevel(MediaLog.LOG_LEVEL_ERROR)
            MediaLog.w("private", "private")
            MediaLog.e("ExoPlayerImplInternal", "private", Exception("private"))
            assertEquals(listOf(Log.ERROR to "Playback engine diagnostic"), lines)
        } finally {
            MediaLog.setLogLevel(level)
            MediaLog.setLogger(MediaLog.Logger.DEFAULT)
        }
    }
}
