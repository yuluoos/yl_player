package dev.ylplayer.yl_player_android

import android.media.AudioDeviceInfo
import android.media.AudioTimestamp
import android.media.AudioTrack
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.util.Clock
import androidx.media3.exoplayer.audio.AudioTrackAudioOutput
import java.nio.ByteBuffer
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

    @Test fun `a speaker switch discarding a playing queue replays the exact tail before new PCM`() {
        val device = mock(AudioDeviceInfo::class.java)
        doReturn(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP).`when`(device).type
        doReturn(device).`when`(track).routedDevice
        doReturn(48_000).`when`(track).sampleRate
        val queue = YlRtmpPauseQueue(24_000, 2)
        val data = ByteArray(410_681 * 2) { (it % 251).toByte() }
        val replayed = java.io.ByteArrayOutputStream()
        doAnswer {
            val input = it.getArgument<ByteBuffer>(0)
            replayed.write(ByteArray(input.remaining()).also { input.get(it) })
            true
        }.`when`(delegate).write(any(), anyInt(), anyLong())
        queue.remember(ByteBuffer.wrap(data).apply { position(limit()) }, 0)
        doReturn(386_681).`when`(track).playbackHeadPosition
        queue.observe(track, 0L)
        assertEquals(7_800_000L, queue.positionUs(7_800_000, 48_000, 0))
        doReturn(AudioDeviceInfo.TYPE_BUILTIN_SPEAKER).`when`(device).type
        doReturn(410_681).`when`(track).playbackHeadPosition
        queue.observe(track, 48_662_000L)
        queue.observe(track, 50_000_000L)
        assertEquals(24_000L, queue.discardedFrames)
        assertTrue(queue.drain(delegate))
        assertContentEquals(data.copyOfRange(386_681 * 2, data.size), replayed.toByteArray())
        // Media3 initially still reports its pre-switch clock. A full
        // subtraction here froze the surface for the next two polls.
        assertEquals(8_000_000L, queue.positionUs(8_020_000, 48_000, 200_000))
        assertEquals(386_681L * 1_000_000 / 48_000, queue.positionUs(8_200_000, 48_000, 400_000))
        doReturn(434_681).`when`(track).playbackHeadPosition
        queue.observe(track, 550_000_000L)
        assertEquals(8_400_000L, queue.positionUs(8_900_000, 48_000, 550_000))
        assertEquals(8_400_000L, queue.positionUs(8_900_000, 48_000, 600_000))
        // The mixer can still report speaker when switching back to A2DP.
        queue.remember(ByteBuffer.allocate(48_000).apply { position(limit()) }, 0)
        doReturn(458_681).`when`(track).playbackHeadPosition
        queue.observe(track, 630_000_000L)
        assertEquals(24_000L, queue.discardedFrames)
        queue.clear()
        assertEquals(0L, queue.positionUs(0, 48_000, 620_000))
    }

    @Test fun `normal playout and ambiguous changes cannot replay a playing queue`() {
        val device = mock(AudioDeviceInfo::class.java)
        doReturn(device).`when`(track).routedDevice
        fun checkHead(
            start: Int = 24_000, end: Int = 48_000, elapsedNs: Long = 81_103_000,
            rate: Int = 48_000, route: Int = AudioDeviceInfo.TYPE_BUILTIN_SPEAKER,
            initialRoute: Int = AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            reset: Boolean = false, allowPlaying: Boolean = true,
        ) {
            doReturn(initialRoute).`when`(device).type
            doReturn(rate).`when`(track).sampleRate
            val queue = YlRtmpPauseQueue(24_000, 2)
            doReturn(start).`when`(track).playbackHeadPosition
            queue.observe(track, 0)
            queue.observe(track, elapsedNs - 1)
            doReturn(route).`when`(device).type
            if (reset) queue.clear()
            queue.remember(ByteBuffer.allocate(96_000).apply { position(limit()) }, 0)
            doReturn(end).`when`(track).playbackHeadPosition
            queue.observe(track, elapsedNs, allowPlaying)
            assertEquals(0L, queue.discardedFrames)
            assertTrue(queue.drain(delegate))
        }
        checkHead(elapsedNs = 500_000_000)
        checkHead(start = 25_586)
        checkHead(start = 23_999, end = 47_999)
        checkHead(rate = 44_100)
        checkHead(route = AudioDeviceInfo.TYPE_BLUETOOTH_A2DP)
        checkHead(initialRoute = AudioDeviceInfo.TYPE_BUILTIN_SPEAKER)
        checkHead(reset = true)
        checkHead(allowPlaying = false)
        verify(delegate, never()).write(any(), anyInt(), anyLong())
    }

    @Test fun `a paused route discarding the PCM queue must not charge unplayed samples`() {
        mockConstruction(AudioTimestamp::class.java).use {
            val output = YlRtmpPcmOutput(delegate, clock, YlRtmpPauseQueue(24_000, 2))
            // End partway through the ring to exercise both sides of a wrap.
            val data = ByteArray(144_200) { (it % 251).toByte() }
            val played = java.io.ByteArrayOutputStream()
            var allowance = Int.MAX_VALUE
            doAnswer {
                val input = it.getArgument<ByteBuffer>(0)
                val bytes = ByteArray(minOf(allowance, input.remaining()))
                input.get(bytes)
                played.write(bytes)
                !input.hasRemaining()
            }.`when`(delegate).write(any(), anyInt(), anyLong())
            assertTrue(output.write(ByteBuffer.wrap(data), 1, 0))
            doReturn(AudioTrack.PLAYSTATE_PAUSED).`when`(track).playState
            doReturn(48_100).`when`(track).playbackHeadPosition
            nowUs = 1_000_000
            output.pause()
            val tail = data.copyOfRange(data.size - 48_000, data.size)
            for (head in listOf(72_100, 96_100)) {
                assertEquals(1_000_000L, output.positionUs)
                doReturn(head).`when`(track).playbackHeadPosition
                nowUs += 500_000
                assertEquals(1_000_000L, output.positionUs)
                played.reset()
                allowance = 4000
                val next = ByteBuffer.wrap(byteArrayOf(1, 2))
                assertFalse(output.write(next, 1, 0))
                assertEquals(0, next.position())
                allowance = Int.MAX_VALUE
                assertTrue(output.write(ByteBuffer.allocate(0), 1, 0))
                assertContentEquals(tail, played.toByteArray())
            }
            output.play()
            nowUs += 50_000
            assertEquals(1_050_000L, output.positionUs)
            output.flush()
            assertEquals(nowUs, output.positionUs)
        }
    }

    @Test fun `only a full paused queue ending at the submitted frame can replay`() {
        for ((start, end) in listOf(2 to 4, 0 to 4, 6 to 2, 2 to 6)) {
            val queue = YlRtmpPauseQueue(4, 2)
            val source = ByteBuffer.allocate(12)
            source.position(12)
            queue.remember(source, 0)
            queue.pause(start.toLong())
            doReturn(end).`when`(track).playbackHeadPosition
            doReturn(if (end == 6) AudioTrack.PLAYSTATE_PLAYING else AudioTrack.PLAYSTATE_PAUSED)
                .`when`(track).playState
            queue.observe(track)
            assertEquals(0L, queue.discardedFrames)
            assertTrue(queue.drain(delegate))
        }
        verify(delegate, never()).write(any(), anyInt(), anyLong())
    }

    @Test fun `resume observes a discard between polls and flush cancels an unfinished replay`() {
        mockConstruction(AudioTimestamp::class.java).use {
            val output = YlRtmpPcmOutput(delegate, clock, YlRtmpPauseQueue(3, 2))
            val writes = mutableListOf<List<Byte>>()
            doAnswer {
                val input = it.getArgument<ByteBuffer>(0)
                // Accept a single frame at a time, including on the retry.
                writes.add(listOf(input.get(), input.get()))
                !input.hasRemaining()
            }.`when`(delegate).write(any(), anyInt(), anyLong())
            val input = ByteBuffer.wrap(byteArrayOf(1, 2, 3, 4, 5, 6, 7, 8))
            repeat(4) { output.write(input, 1, 0) }
            doReturn(AudioTrack.PLAYSTATE_PAUSED).`when`(track).playState
            doReturn(1).`when`(track).playbackHeadPosition
            output.pause()
            doReturn(4).`when`(track).playbackHeadPosition
            output.play()
            val next = ByteBuffer.wrap(byteArrayOf(9, 10))
            assertFalse(output.write(next, 1, 0))
            assertEquals(0, next.position())
            assertEquals(writes[1], writes.last())
            output.flush()
            assertTrue(output.write(next, 1, 0))
            assertEquals(listOf<Byte>(9, 10), writes.last())
            assertEquals(6, writes.size)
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
