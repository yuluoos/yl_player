package dev.ylplayer.yl_player_android

import android.media.AudioTimestamp
import android.media.AudioTrack
import androidx.media3.common.C
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.util.Clock
import androidx.media3.common.util.Util
import androidx.media3.exoplayer.audio.AudioOutput
import androidx.media3.exoplayer.audio.AudioOutputProvider
import androidx.media3.exoplayer.audio.AudioTrackAudioOutput
import androidx.media3.exoplayer.audio.ForwardingAudioOutput
import androidx.media3.exoplayer.audio.ForwardingAudioOutputProvider
import java.nio.ByteBuffer
import kotlin.math.abs

private const val MIN_FUTURE_US = 250_000L
private const val MAX_PAUSE_QUEUE_BYTES = 512 * 1024L

/**
 * On some devices the PCM timestamp moves further into the future on each
 * sample. Media3 extrapolates backwards until it rejects the timestamp and
 * jumps to the mixer head. Use the presented frames only after sustained
 * drift, and compensate for excess consumption separately from clock lag.
 */
internal class YlRtmpPcmClock {
    private var firstLeadUs = 0L
    private var initialFrameUs = 0L
    private var sinceUs = 0L
    private var previousFrameUs = -1L
    private var previousTimeUs = 0L
    private var positionUs = 0L
    private var nextAdjustmentUs = 0L
    var correcting = false
        private set
    var speed = 1f
        private set

    fun reset() {
        previousFrameUs = -1
        correcting = false
        nextAdjustmentUs = 0
        speed = 1f
    }

    fun current(nativeUs: Long) = if (correcting) positionUs else nativeUs

    fun missingTimestamp(nowUs: Long) {
        // A single failed read must not switch back to a clock seconds behind.
        if (!correcting || nowUs - previousTimeUs !in 0..100_000) reset()
    }

    fun position(nowUs: Long, nativeUs: Long, presentedUs: Long, leadUs: Long): Long {
        val elapsed = nowUs - previousTimeUs
        if (elapsed !in 0..500_000 || presentedUs < previousFrameUs || leadUs < MIN_FUTURE_US) reset()
        if (leadUs < MIN_FUTURE_US || (!correcting && presentedUs <= nativeUs)) return nativeUs
        if (presentedUs == previousFrameUs) return current(nativeUs)
        if (previousFrameUs < 0) {
            firstLeadUs = leadUs
            initialFrameUs = presentedUs
            sinceUs = nowUs
        }
        val durationUs = nowUs - sinceUs
        if (durationUs >= 5_000_000 && leadUs - firstLeadUs >= 100_000 &&
            presentedUs - nativeUs >= 200_000) correcting = true

        // Correct excess PCM consumption over ten seconds, bounded to 2%.
        // Ignore mixer block jitter and leave pitch at its default.
        if (correcting && nowUs >= nextAdjustmentUs) {
            val excessUs = presentedUs - initialFrameUs - durationUs
            val trimPermille = (excessUs / 10_000).coerceIn(0, 20)
            val target = if (trimPermille < 4) 1f else 1f - trimPermille / 1000f
            if (abs(target - speed) > 0.002f) speed = target
            nextAdjustmentUs = nowUs + 3_000_000
        }

        // Setting playback parameters can briefly switch Media3 to the mixer
        // head. Limit catch-up to 5% and never pass the last presented frame.
        positionUs = if (correcting) minOf(presentedUs, positionUs + elapsed + elapsed / 20) else nativeUs
        previousTimeUs = nowUs
        previousFrameUs = presentedUs
        return positionUs
    }
}

internal class YlRtmpAudioOutputProvider(delegate: AudioOutputProvider) : ForwardingAudioOutputProvider(delegate) {
    override fun getAudioOutput(config: AudioOutputProvider.OutputConfig): AudioOutput {
        val output = super.getAudioOutput(config)
        if (output !is AudioTrackAudioOutput || config.isTunneling || config.isOffload ||
            !Util.isEncodingLinearPcm(config.encoding)) return output
        val queue = if (android.os.Build.FINGERPRINT == YlAndroidDecodeProfiles.FIRMWARE) {
            val stride = Util.getPcmFrameSize(config.encoding, Integer.bitCount(config.channelMask))
            val frames = output.bufferSizeInFrames
            if (stride > 0 && frames in 1..(MAX_PAUSE_QUEUE_BYTES / stride)) {
                YlRtmpPauseQueue(frames.toInt(), stride)
            } else null
        } else null
        return YlRtmpPcmOutput(output, queue = queue)
    }
}

// On CPH2065 the mixer can discard a full queue on each route change and
// advance the paused playback head to the end of the submitted PCM. Retain
// one queue so the missing samples can be submitted before any new media.
internal class YlRtmpPauseQueue(private val frames: Int, private val stride: Int) {
    private val history = ByteBuffer.allocateDirect(frames * stride)
    private var mediaBytes = 0L
    private var pausedHead: Long? = null
    private var replayBytes = 0
    var discardedFrames = 0L
        private set

    fun clear() {
        pausedHead = null
        mediaBytes = 0
        replayBytes = 0
        discardedFrames = 0
    }

    fun pause(head: Long) {
        if (pausedHead == null) pausedHead = head
    }

    fun observe(track: AudioTrack) {
        val previous = pausedHead ?: return
        if (track.playState != AudioTrack.PLAYSTATE_PAUSED) return
        val head = track.playbackHeadPosition.toLong() and 0xffffffffL
        if (head == previous) return
        pausedHead = head
        val advanced = head - previous
        // Include prior replays only as the delegate accepts the bytes. A
        // partial advance, a reset or an unrelated head must not replay PCM.
        val submittedBytes = mediaBytes + discardedFrames * stride - replayBytes
        if (advanced != frames.toLong() || head * stride != submittedBytes) return
        discardedFrames += advanced
        replayBytes = history.capacity()
    }

    fun resume() { pausedHead = null }

    fun remember(buffer: ByteBuffer, start: Int) {
        val size = buffer.position() - start
        if (size == 0) return
        mediaBytes += size
        val source = buffer.duplicate()
        val end = buffer.position()
        source.position(maxOf(start, end - history.capacity()))
        while (source.position() < end) {
            val offset = ((mediaBytes - (end - source.position())) % history.capacity()).toInt()
            history.clear()
            history.position(offset)
            source.limit(source.position() + minOf(end - source.position(), history.remaining()))
            history.put(source)
        }
    }

    fun drain(output: AudioOutput): Boolean {
        while (replayBytes > 0) {
            val offset = ((mediaBytes - replayBytes) % history.capacity()).toInt()
            val chunk = history.duplicate()
            chunk.clear()
            chunk.position(offset)
            chunk.limit(minOf(chunk.capacity(), offset + replayBytes))
            val consumed = output.write(chunk, 1, C.TIME_UNSET)
            replayBytes -= chunk.position() - offset
            if (!consumed || chunk.hasRemaining()) return false
        }
        return true
    }
}

internal class YlRtmpPcmOutput(
    private val output: AudioTrackAudioOutput, private val clock: Clock = Clock.DEFAULT,
    private val queue: YlRtmpPauseQueue? = null,
) : ForwardingAudioOutput(output) {
    private val track = output.audioTrack
    private val rate = output.sampleRate
    private val stamp = AudioTimestamp()
    private val pcm = YlRtmpPcmClock()
    private var nextPollUs = 0L
    private var lastCorrectionUs = C.TIME_UNSET
    private var lastReadUs = 0L
    private var lastPositionUs = 0L
    private var appliedSpeed = 1f
    private var platformDefault = true
    private var rateSupported = true

    override fun setPlaybackParameters(parameters: PlaybackParameters) {
        platformDefault = parameters == PlaybackParameters.DEFAULT
        appliedSpeed = 1f
        resetClock()
        super.setPlaybackParameters(parameters)
    }

    override fun getPositionUs(): Long {
        queue?.observe(track)
        val discarded = queue?.discardedFrames ?: 0L
        val rawUs = super.getPositionUs()
        val nativeUs = if (discarded == 0L) rawUs else
            (rawUs - Util.sampleCountToDurationUs(discarded, rate)).coerceAtLeast(0)
        if (!platformDefault || !rateSupported) return nativeUs
        val nowUs = clock.nanoTime() / 1000
        if (nowUs < nextPollUs) return position(nowUs, nativeUs)
        if (track.playState != AudioTrack.PLAYSTATE_PLAYING) {
            pcm.reset()
        } else if (!track.getTimestamp(stamp)) {
            pcm.missingTimestamp(nowUs)
        } else {
            val leadUs = stamp.nanoTime / 1000 - nowUs
            val frame = stamp.framePosition
            // The playback head includes the mixer queue. Reject impossible
            // frame counts and a wrapped head instead of extrapolating.
            if (leadUs >= MIN_FUTURE_US && frame > discarded && frame <= (track.playbackHeadPosition.toLong() and 0xffffffffL)) {
                pcm.position(nowUs, nativeUs, Util.sampleCountToDurationUs(frame - discarded, rate), leadUs)
            } else pcm.reset()
        }
        applyRate()
        nextPollUs = nowUs + if (pcm.correcting) 10_000 else 250_000
        return position(nowUs, nativeUs)
    }

    // Restoring 1x on a new route resets Media3's timestamp estimate. Its
    // first reading may still lag and the next may jump to the mixer head.
    // Bound every read, including those between timestamp polls, until the
    // native clock has settled and matches the position we return.
    private fun position(nowUs: Long, nativeUs: Long): Long {
        if (pcm.correcting) {
            lastCorrectionUs = nowUs
            lastPositionUs = pcm.current(nativeUs)
        } else {
            if (lastCorrectionUs == C.TIME_UNSET) return nativeUs
            val elapsed = nowUs - lastReadUs
            if (elapsed !in 0..500_000 || !rateSupported) {
                lastCorrectionUs = C.TIME_UNSET
                return nativeUs
            }
            lastPositionUs = nativeUs.coerceIn(lastPositionUs, lastPositionUs + elapsed + elapsed / 20)
            if (nowUs - lastCorrectionUs >= 1_000_000 && lastPositionUs == nativeUs) lastCorrectionUs = C.TIME_UNSET
        }
        lastReadUs = nowUs
        return lastPositionUs
    }

    private fun applyRate() {
        if (pcm.speed == appliedSpeed || track.playState != AudioTrack.PLAYSTATE_PLAYING) return
        super.setPlaybackParameters(PlaybackParameters(pcm.speed))
        appliedSpeed = pcm.speed
        // Media3 can swallow a rejected platform change. Advancing just the
        // video clock on such a route would drain the live buffer even sooner.
        if (abs(super.getPlaybackParameters().speed - appliedSpeed) > 0.001f) {
            super.setPlaybackParameters(PlaybackParameters.DEFAULT)
            rateSupported = false
            pcm.reset()
        }
    }

    private fun resetClock() {
        lastCorrectionUs = C.TIME_UNSET
        pcm.reset()
        applyRate()
        nextPollUs = 0
    }

    override fun write(buffer: ByteBuffer, encodedAccessUnitCount: Int, presentationTimeUs: Long): Boolean {
        queue?.observe(track)
        if (queue?.drain(output) == false) return false
        val start = buffer.position()
        val consumed = super.write(buffer, encodedAccessUnitCount, presentationTimeUs)
        queue?.remember(buffer, start)
        return consumed
    }

    override fun play() {
        queue?.observe(track)
        queue?.resume()
        super.play()
    }

    override fun pause() {
        resetClock()
        super.pause()
        queue?.pause(track.playbackHeadPosition.toLong() and 0xffffffffL)
    }

    override fun flush() { queue?.clear(); resetClock(); super.flush() }
    override fun stop() { queue?.resume(); resetClock(); super.stop() }
}
