@file:androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)

package dev.ylplayer.yl_player_android

import android.content.Context
import androidx.media3.common.Format
import androidx.media3.exoplayer.DecoderReuseEvaluation
import androidx.media3.exoplayer.FormatHolder
import androidx.media3.exoplayer.Renderer
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import androidx.media3.exoplayer.mediacodec.MediaCodecInfo
import androidx.media3.exoplayer.video.MediaCodecVideoRenderer
import androidx.media3.exoplayer.video.PlaceholderSurface
import java.util.concurrent.FutureTask

/**
 * On the STF-AL00 the old AVC codec blocks Media3's playback looper for hundreds
 * of milliseconds in release(), even with a fully prepared successor. Only
 * retire an output after synchronous detachment. Both renderers share the same
 * playback looper and budget. The worker owns only the retired codec and Surface.
 */
internal class YlDashPrewarmedCodecs(private val context: Context) {
    private var live = 0
    private var retiring: FutureTask<Unit>? = null

    val canPrewarm get() = retiring?.isDone != false

    private fun joinRetired() {
        val task = retiring ?: return
        task.get()
        retiring = null
    }

    fun factory(delegate: MediaCodecAdapter.Factory, observer: YlVideoOutputObserver) =
        MediaCodecAdapter.Factory { config ->
            // Never start a third codec, including during a reverse seek.
            joinRetired()
            val codec = delegate.createAdapter(config)
            live++
            object : MediaCodecAdapter by codec {
                override fun release() {
                    live--
                    if (live > 0 && observer.ownsOutput && config.crypto == null &&
                        config.format.drmInitData == null && config.codecInfo.name == "OMX.hisi.video.decoder.avc" &&
                        detachAndRetire(codec)) return
                    try {
                        codec.release()
                    } finally {
                        if (live == 0) joinRetired()
                    }
                }
            }
        }

    private fun detachAndRetire(codec: MediaCodecAdapter): Boolean {
        val parked = try {
            PlaceholderSurface.newInstance(context, false)
        } catch (_: RuntimeException) {
            return false
        }
        try {
            codec.setOutputSurface(parked)
        } catch (_: RuntimeException) {
            parked.release()
            return false
        }
        val task = FutureTask<Unit> {
            try { codec.release() } finally { parked.release() }
        }
        retiring = task
        Thread(task, "yl-dash-retire").start()
        return true
    }

    companion object {
        fun supported(api: Int, model: String) = api == 28 && model == "STF-AL00"
    }
}

/** Keep secondary decoder configuration off the looper driving the first Period.
 * Media3 still creates the configuration and attaches the result on that looper. */
internal class YlDashPrewarmRenderer(
    context: Context,
    builder: MediaCodecVideoRenderer.Builder,
    private val output: YlVideoOutputObserver,
    audioPosition: () -> Long?,
    waiting: () -> Boolean,
    private val pool: YlDashPrewarmedCodecs,
    private val handoff: YlDashCodecHandoff,
) : YlOutputVideoRenderer(context, builder, output, null, null, audioPosition, waiting) {
    private var input: Format? = null
    private var targetSpeed = 1f
    private var deadlineMs = 0L

    override fun onInputFormatChanged(holder: FormatHolder): DecoderReuseEvaluation? {
        if (input != holder.format) handoff.discard()
        input = holder.format
        return super.onInputFormatChanged(holder)
    }

    override fun shouldInitCodec(info: MediaCodecInfo): Boolean {
        if (!super.shouldInitCodec(info)) return false
        val format = input ?: return true
        if (output.ownsOutput || configuration.tunneling || format.drmInitData != null ||
            (info.name != "OMX.hisi.video.decoder.avc" && info.name != "OMX.hisi.video.decoder.hevc")) return true
        if (!pool.canPrewarm) return false
        if (output.waitingForOwnerFrame) {
            // Do not wait indefinitely for gaps or audio-only Periods.
            val now = clock.elapsedRealtime()
            if (deadlineMs == 0L) deadlineMs = now + 250
            if (now < deadlineMs) return false
        }
        return handoff.ready {
            val rate = getCodecOperatingRateV23(targetSpeed, format, streamFormats)
            super.getMediaCodecConfiguration(info, format, null, if (rate > 0f) rate else -1f)
        }
    }

    override fun setPlaybackSpeed(current: Float, target: Float) {
        if (target != targetSpeed) handoff.discard()
        targetSpeed = target
        super.setPlaybackSpeed(current, target)
    }

    override fun handleMessage(messageType: Int, message: Any?) {
        if (messageType == Renderer.MSG_SET_VIDEO_OUTPUT) handoff.discard()
        super.handleMessage(messageType, message)
    }

    override fun onPositionReset(positionUs: Long, joining: Boolean, sampleStreamIsResetToKeyFrame: Boolean) {
        deadlineMs = 0L
        handoff.discard()
        super.onPositionReset(positionUs, joining, sampleStreamIsResetToKeyFrame)
    }

    override fun onDisabled() {
        handoff.discard()
        super.onDisabled()
    }

    override fun onReset() {
        handoff.discard()
        super.onReset()
    }

    override fun onRelease() {
        try { handoff.discard() } finally { super.onRelease() }
    }
}
