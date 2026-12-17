package dev.ylplayer.yl_player_android

import android.media.AudioTimestamp
import android.media.AudioTrack
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.util.Clock
import androidx.media3.exoplayer.audio.AudioTrackAudioOutput
import org.mockito.Mockito.*
import kotlin.test.*

class YlRtmpPcmOutputTest {
    private val track = mock(AudioTrack::class.java)
    private val delegate = mock(AudioTrackAudioOutput::class.java)
    private val clock = mock(Clock::class.java)
    private var nowUs = 0L
    private var params = PlaybackParameters.DEFAULT

    init {
        `when`(delegate.audioTrack).thenReturn(track)
        `when`(delegate.sampleRate).thenReturn(48_000)
        `when`(delegate.positionUs).thenAnswer { nowUs }
        `when`(delegate.playbackParameters).thenAnswer { params }
        doAnswer { params = it.getArgument(0); null }.`when`(delegate).setPlaybackParameters(any())
        `when`(clock.nanoTime()).thenAnswer { nowUs * 1000 }
        `when`(track.playState).thenReturn(AudioTrack.PLAYSTATE_PLAYING)
        `when`(track.playbackHeadPosition).thenReturn(Int.MAX_VALUE)
        `when`(track.getTimestamp(any())).thenAnswer {
            val stamp = it.getArgument<AudioTimestamp>(0)
            val leadUs = 300_000 + nowUs / 63
            stamp.nanoTime = (nowUs + leadUs) * 1000
            stamp.framePosition = (nowUs + leadUs) * 48 / 1000
            true
        }
    }

    private fun exercise(block: (YlRtmpPcmOutput, Long) -> Unit) {
        mockConstruction(AudioTimestamp::class.java).use {
            val output = YlRtmpPcmOutput(delegate, clock)
            var position = 0L
            for (n in 0L..40L) {
                nowUs = n * 250_000
                position = output.positionUs
            }
            block(output, position)
        }
    }

    @Test fun `pause flush and stop discard drift and restore the platform rate`() {
        for (reset in listOf(YlRtmpPcmOutput::pause, YlRtmpPcmOutput::flush, YlRtmpPcmOutput::stop)) {
            exercise { output, position ->
                assertTrue(position > nowUs)
                assertTrue(params.speed < 1f)
                reset(output)
                assertEquals(PlaybackParameters.DEFAULT, params)
                assertEquals(nowUs, output.positionUs)
            }
        }
        verify(delegate).pause()
        verify(delegate).flush()
        verify(delegate).stop()
    }

    @Test fun `returning to the normal route cannot jump to the mixer head`() {
        exercise { output, position ->
            assertTrue(params.speed < 1f)
            // The new route reports a valid timestamp again. Its initial
            // mixer position is ahead while Media3 learns the new latency.
            doAnswer {
                val stamp = it.getArgument<AudioTimestamp>(0)
                stamp.nanoTime = nowUs * 1000
                stamp.framePosition = nowUs * 48 / 1000
                true
            }.`when`(track).getTimestamp(any())
            val start = nowUs
            var last = position
            for (n in 1L..500L) {
                nowUs = start + n * 10_000
                val native = position + n * 10_000 + maxOf(0L, 400_000 - n * 1000)
                doReturn(native).`when`(delegate).positionUs
                val current = output.positionUs
                assertTrue(current - last in 0..10_500, "jump at sample $n")
                assertTrue(current <= native)
                last = current
            }
            assertEquals(PlaybackParameters.DEFAULT, params)
            assertEquals(position + 5_000_000, last)
        }
    }

    @Test fun `missing timestamps followed by a mixer jump between polls keep the clock continuous`() {
        exercise { output, position ->
            assertTrue(params.speed < 1f)
            doReturn(false).`when`(track).getTimestamp(any())
            // CPH2065 switching back to A2DP. The first reading is behind,
            // then the native clock advances by 709 ms in just 12 ms.
            nowUs += 110_000
            doReturn(position - 202_924).`when`(delegate).positionUs
            assertEquals(position, output.positionUs)
            assertEquals(PlaybackParameters.DEFAULT, params)
            nowUs += 12_090
            doReturn(position + 506_460).`when`(delegate).positionUs
            assertTrue(output.positionUs - position in 0..12_695)

            output.flush()
            doReturn(0L).`when`(delegate).positionUs
            assertEquals(0L, output.positionUs)
        }
    }

    @Test fun `a rejected speed adjustment leaves playback on the upstream clock`() {
        doReturn(PlaybackParameters.DEFAULT).`when`(delegate).playbackParameters
        exercise { output, position ->
            assertEquals(nowUs, position)
            assertEquals(PlaybackParameters.DEFAULT, params)
            nowUs += 250_000
            assertEquals(nowUs, output.positionUs)
            verify(delegate, times(2)).setPlaybackParameters(any())
        }
    }

    @Test fun `explicit platform parameters supersede compensation`() {
        exercise { output, _ ->
            val requested = PlaybackParameters(1.5f)
            output.setPlaybackParameters(requested)
            repeat(40) {
                nowUs += 250_000
                assertEquals(nowUs, output.positionUs)
            }
            output.pause()
            assertEquals(requested, params)
        }
    }

    @Test fun `an impossible timestamp frame cannot activate correction`() {
        `when`(track.playbackHeadPosition).thenReturn(1)
        exercise { _, position ->
            assertEquals(nowUs, position)
            verify(delegate, never()).setPlaybackParameters(any())
        }
    }
}
