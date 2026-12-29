package dev.ylplayer.yl_player_android

import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.util.Log as MediaLog
import androidx.media3.common.util.UnstableApi

/**
 * ExoPlayer logs before onPlayerError. Even with stack traces disabled the default
 * logger prints Throwable.message, and parsers can embed input directly in a tag
 * or message. Only emit fixed markers here. YlFailureMapper owns correlation.
 */
@OptIn(UnstableApi::class)
internal class YlMedia3Diagnostics(
    private val write: (Int, String) -> Unit = { priority, line ->
        Log.println(priority, "YlMedia3", line)
    },
) : MediaLog.Logger {
    override fun d(tag: String, message: String, throwable: Throwable?) = Unit
    override fun i(tag: String, message: String, throwable: Throwable?) = Unit

    override fun w(tag: String, message: String, throwable: Throwable?) = marker(Log.WARN, tag)
    override fun e(tag: String, message: String, throwable: Throwable?) = marker(Log.ERROR, tag)

    private fun marker(priority: Int, tag: String) {
        val line = when (tag) {
            "ExoPlayerImplInternal" -> "Playback engine diagnostic"
            "MediaCodecRenderer", "MediaCodecVideoRenderer" -> "Decoder diagnostic"
            else -> "Media3 diagnostic"
        }
        try {
            write(priority, line)
        } catch (_: Exception) {
            // A broken log sink must not interrupt Media3's error dispatch.
        }
    }

    companion object {
        // Media3 1.11 has one process logger and no getter. Install once on first
        // use. Never reset on release: other engines and late callbacks may exist.
        private val installed by lazy { MediaLog.setLogger(YlMedia3Diagnostics()) }
        fun install() = installed
    }
}
