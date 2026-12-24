package dev.ylplayer.yl_player_android

import android.media.AudioTrack
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.test.assertFalse
import org.mockito.Mockito.*

/** A stalled output must not acquire consumption evidence from elapsed time. */
class YlConsumedAudioClockTest {
    @Test fun `paused preview can prefill audio without applying a rate or starting playback`() {
        val session = mock(YlFfmpegSession::class.java)
        `when`(session.configureSoftwareAudio(1)).thenReturn(true)
        val stream = YlNativeStreamInfo(1, YlNativeStreamKind.AUDIO, YlNativeCodec.FLAC,
            sampleRate = 48_000, channelCount = 2)
        val track = mock(AudioTrack::class.java)
        val packet = YlNativePacket(1, byteArrayOf(1), 2_381_000, 0, 20_000, true)
        val pcm = YlNativePcmChunk(ByteArray(3840), 48_000, 2, 2_381_000)
        `when`(session.decodeSoftwareAudio(packet)).thenReturn(pcm)
        `when`(track.write(pcm.data, 0, 3840, AudioTrack.WRITE_NON_BLOCKING)).thenReturn(3840)
        YlPcmAudioOutput(session, stream).use { output ->
            YlPcmAudioOutput::class.java.getDeclaredField("output").apply { isAccessible = true }.set(output, track)
            output.flush(2_381_000L)
            output.consume(packet, 2_381_000L)
            assertEquals(3840, output.drainPending())
            output.setSpeed(1.5)
            verify(track, never()).play()
            verify(track, never()).setPlaybackParams(any())
            assertEquals(2_381_000L, output.positionUs())
            output.play()
            verify(track).play()
        }
    }

    @Test fun `only fully written and consumed PCM can start a video tail`() {
        val session = mock(YlFfmpegSession::class.java)
        `when`(session.configureSoftwareAudio(1)).thenReturn(true)
        val stream = YlNativeStreamInfo(1, YlNativeStreamKind.AUDIO, YlNativeCodec.MP3,
            sampleRate = 48_000, channelCount = 2)
        val track = mock(AudioTrack::class.java)
        val packet = YlNativePacket(1, byteArrayOf(1), 0, 0, 20_000, true)
        val pcm = YlNativePcmChunk(ByteArray(3840), 48_000, 2, 4_000_000)
        `when`(session.decodeSoftwareAudio(packet)).thenReturn(pcm)
        `when`(track.write(pcm.data, 0, 3840, AudioTrack.WRITE_NON_BLOCKING)).thenReturn(1920)
        `when`(track.write(pcm.data, 1920, 1920, AudioTrack.WRITE_NON_BLOCKING)).thenReturn(1920)
        YlPcmAudioOutput(session, stream).use { output ->
            YlPcmAudioOutput::class.java.getDeclaredField("output").apply { isAccessible = true }.set(output, track)
            assertNull(output.drainedPositionUs())
            output.consume(packet)
            assertEquals(1920, output.drainPending())
            `when`(track.playbackHeadPosition).thenReturn(480)
            assertNull(output.drainedPositionUs()) // half the chunk still pending
            assertEquals(1920, output.drainPending())
            assertNull(output.drainedPositionUs()) // mixer still has queued samples
            `when`(track.playbackHeadPosition).thenReturn(960)
            assertEquals(4_020_000L, output.drainedPositionUs())
            output.flush()
            assertNull(output.drainedPositionUs())
        }
    }

    @Test fun `new consumption catches up a slow estimate without passing the write boundary`() {
        val session = mock(YlFfmpegSession::class.java)
        `when`(session.configureSoftwareAudio(1)).thenReturn(true)
        val stream = YlNativeStreamInfo(1, YlNativeStreamKind.AUDIO, YlNativeCodec.MP3,
            sampleRate = 48_000, channelCount = 2)
        val track = mock(AudioTrack::class.java)
        YlPcmAudioOutput(session, stream).use { output ->
            fun set(name: String, value: Any) {
                YlPcmAudioOutput::class.java.getDeclaredField(name).apply { isAccessible = true }.set(output, value)
            }
            set("output", track)
            set("playing", true)
            set("firstPresentationUs", 2_000_000L)
            set("writtenFrames", 48_000L)
            set("clockFramePosition", 12_000L)
            set("clockTimestampNs", System.nanoTime())
            `when`(track.playbackHeadPosition).thenReturn(36_000)
            assertTrue(checkNotNull(output.positionUs()) in 2_750_000L..3_000_000L)
            `when`(track.playbackHeadPosition).thenReturn(49_000)
            assertEquals(3_000_000L, output.positionUs())
        }
    }

    @Test fun `speed changes do not rescale audio that already played`() {
        val session = mock(YlFfmpegSession::class.java)
        `when`(session.configureSoftwareAudio(1)).thenReturn(true)
        val stream = YlNativeStreamInfo(1, YlNativeStreamKind.AUDIO, YlNativeCodec.MP3,
            sampleRate = 48_000, channelCount = 2)
        val track = mock(AudioTrack::class.java)
        YlPcmAudioOutput(session, stream).use { output ->
            fun set(name: String, value: Any) {
                YlPcmAudioOutput::class.java.getDeclaredField(name).apply { isAccessible = true }.set(output, value)
            }
            set("output", track)
            set("playing", true)
            set("firstPresentationUs", 8_000_000L)
            set("writtenFrames", 96_000L)
            `when`(track.playbackHeadPosition).thenReturn(72_000)
            // One second has elapsed since the old 0.5 s anchor. PCM is
            // queued through 2 s, but the mixer has consumed only 1.5 s.
            for (speed in listOf(0.5, 2.0, 1.0)) {
                set("clockFramePosition", 24_000L)
                set("clockTimestampNs", System.nanoTime() - 1_000_000_000L)
                output.setSpeed(speed)
                val position = checkNotNull(output.positionUs())
                assertTrue(position in 9_500_000L..9_600_000L, "speed=$speed position=$position")
                assertEquals(9_500_000L, output.consumedPositionUs())
            }
        }
    }

    @Test fun `a drained gap keeps the new chunk and uses its own clock after prefill`() {
        val session = mock(YlFfmpegSession::class.java)
        `when`(session.configureSoftwareAudio(1)).thenReturn(true)
        val stream = YlNativeStreamInfo(1, YlNativeStreamKind.AUDIO, YlNativeCodec.FLAC,
            sampleRate = 48000, channelCount = 2)
        val track = mock(AudioTrack::class.java)
        val packet = YlNativePacket(1, byteArrayOf(1), 0, 0, 20_000, true)
        val first = YlNativePcmChunk(ByteArray(3840), 48000, 2, 0)
        val next = first.copy(presentationTimeUs = 27_500)
        val later = first.copy(data = ByteArray(3840) { 1 }, presentationTimeUs = 3_040_000)
        `when`(session.decodeSoftwareAudio(packet)).thenReturn(first, next, later)
        `when`(track.write(first.data, 0, 3840, AudioTrack.WRITE_NON_BLOCKING)).thenReturn(3840)
        `when`(track.write(later.data, 0, 3840, AudioTrack.WRITE_NON_BLOCKING)).thenReturn(1920)
        `when`(track.write(later.data, 1920, 1920, AudioTrack.WRITE_NON_BLOCKING)).thenReturn(1920)
        YlPcmAudioOutput(session, stream).use { output ->
            output.play()
            YlPcmAudioOutput::class.java.getDeclaredField("output").apply { isAccessible = true }.set(output, track)
            repeat(2) {
                output.consume(packet, 0)
                assertEquals(3840, output.drainPending())
            }
            verify(track, never()).flush()
            output.consume(packet, 10_000)
            assertFalse(output.drainedBeforeGap)
            `when`(track.playbackHeadPosition).thenReturn(1920)
            assertTrue(output.drainedBeforeGap)
            assertEquals(40_000L, output.consumedPositionUs())
            output.prepareAfterGap()
            verify(track).flush()
            `when`(track.playbackHeadPosition).thenReturn(0)
            assertFalse(output.drainedBeforeGap)
            assertTrue(output.awaitingStart)
            assertNull(output.consumedPositionUs())
            assertEquals(1920, output.drainPending())
            assertEquals(1920, output.drainPending())
            assertFalse(output.hasPendingData)
            output.startIfDue(3_039_999)
            verify(track, never()).play()
            output.startIfDue(3_040_000)
            verify(track).play()
            `when`(track.playbackHeadPosition).thenReturn(480)
            assertEquals(3_050_000L, output.consumedPositionUs())
        }
    }

    @Test fun `audio after a gap cannot overwrite the remaining queue and seek drops the pending chunk`() {
        val session = mock(YlFfmpegSession::class.java)
        `when`(session.configureSoftwareAudio(1)).thenReturn(true)
        val stream = YlNativeStreamInfo(1, YlNativeStreamKind.AUDIO, YlNativeCodec.FLAC,
            sampleRate = 48000, channelCount = 2)
        val track = mock(AudioTrack::class.java)
        val packet = YlNativePacket(1, byteArrayOf(1), 0, 0, 20_000, true)
        val first = YlNativePcmChunk(ByteArray(3840), 48000, 2, 0)
        val later = first.copy(data = ByteArray(3840) { 1 }, presentationTimeUs = 420_000)
        `when`(session.decodeSoftwareAudio(packet)).thenReturn(first, later)
        `when`(track.write(first.data, 0, 3840, AudioTrack.WRITE_NON_BLOCKING)).thenReturn(3840)
        `when`(track.write(later.data, 0, 3840, AudioTrack.WRITE_NON_BLOCKING)).thenReturn(3840)
        YlPcmAudioOutput(session, stream).use { output ->
            output.play()
            YlPcmAudioOutput::class.java.getDeclaredField("output").apply { isAccessible = true }.set(output, track)
            output.consume(packet, 0)
            assertEquals(3840, output.drainPending())
            `when`(track.playbackHeadPosition).thenReturn(480)
            output.consume(packet, 10_000)
            assertEquals(0, output.drainPending())
            assertEquals(10_000L, output.consumedPositionUs())
            assertTrue(output.hasPendingData)
            verify(track, never()).flush()
            output.flush(800_000)
            assertFalse(output.hasPendingData)
            assertNull(output.consumedPositionUs())
            assertEquals(0, output.drainPending())
            verify(track, never()).write(later.data, 0, 3840, AudioTrack.WRITE_NON_BLOCKING)
        }
    }

    @Test fun `late interleaved PCM cannot pull the clock back behind video that already played`() {
        val session = mock(YlFfmpegSession::class.java)
        `when`(session.configureSoftwareAudio(1)).thenReturn(true)
        val stream = YlNativeStreamInfo(1, YlNativeStreamKind.AUDIO, YlNativeCodec.MP3,
            sampleRate = 48_000, channelCount = 2)
        val packet = YlNativePacket(1, byteArrayOf(1), 4_056_000, 0, 24_000, true)
        val stale = YlNativePcmChunk(ByteArray(4608), 48_000, 2, 4_056_000)
        val overlapping = stale.copy(presentationTimeUs = 5_738_000)
        `when`(session.decodeSoftwareAudio(packet)).thenReturn(stale, overlapping)
        val delivered = mutableListOf<YlNativePcmChunk>()
        YlPcmAudioOutput(session, stream) { delivered.add(it) }.use { output ->
            val track = mock(AudioTrack::class.java)
            YlPcmAudioOutput::class.java.getDeclaredField("output").apply { isAccessible = true }.set(output, track)
            output.consume(packet, 5_750_000, trimToProgramme = true)
            assertTrue(delivered.isEmpty())
            assertFalse(output.hasPendingData)
            output.consume(packet, 5_750_000, trimToProgramme = true)
            assertEquals(5_750_000L, delivered.single().presentationTimeUs)
            assertEquals(2304, delivered.single().data.size)
            verify(session, times(2)).decodeSoftwareAudio(packet)
        }
    }

    @Test fun `a short final queue can start without padding and flush restores its original capacity`() {
        val session = mock(YlFfmpegSession::class.java)
        `when`(session.configureSoftwareAudio(1)).thenReturn(true)
        val stream = YlNativeStreamInfo(1, YlNativeStreamKind.AUDIO, YlNativeCodec.MP3,
            sampleRate = 48_000, channelCount = 2)
        val track = mock(AudioTrack::class.java)
        `when`(track.bufferSizeInFrames).thenReturn(24_000)
        `when`(track.setBufferSizeInFrames(14_976)).thenReturn(14_976)
        YlPcmAudioOutput(session, stream).use { output ->
            YlPcmAudioOutput::class.java.getDeclaredField("output").apply { isAccessible = true }.set(output, track)
            output.finishSegment()
            verify(track, never()).setBufferSizeInFrames(anyInt())
            YlPcmAudioOutput::class.java.getDeclaredField("writtenFrames").apply { isAccessible = true }.set(output, 14_976L)
            repeat(2) { output.finishSegment() }
            verify(track).setBufferSizeInFrames(14_976)
            output.flush()
            verify(track).setBufferSizeInFrames(24_000)
        }
    }

    @Test fun `a short MP3 gap preserves the last old samples and starts the prefetched chunk on time`() {
        val session = mock(YlFfmpegSession::class.java)
        `when`(session.configureSoftwareAudio(1)).thenReturn(true)
        val stream = YlNativeStreamInfo(1, YlNativeStreamKind.AUDIO, YlNativeCodec.MP3,
            sampleRate = 48_000, channelCount = 2)
        val track = mock(AudioTrack::class.java)
        val packet = YlNativePacket(1, byteArrayOf(1), 4_056_000, 0, 24_000, true)
        val old = YlNativePcmChunk(ByteArray(4608), 48_000, 2, 4_056_000)
        val next = old.copy(data = ByteArray(4608), presentationTimeUs = 4_488_000)
        `when`(session.decodeSoftwareAudio(packet)).thenReturn(old, next)
        `when`(track.write(any(ByteArray::class.java), eq(0), eq(4608), eq(AudioTrack.WRITE_NON_BLOCKING)))
            .thenReturn(4608)
        YlPcmAudioOutput(session, stream).use { output ->
            output.play()
            YlPcmAudioOutput::class.java.getDeclaredField("output").apply { isAccessible = true }.set(output, track)
            output.consume(packet, 4_056_000)
            assertEquals(4608, output.drainPending())
            output.consume(packet, 4_060_000)
            assertEquals(0, output.drainPending())
            assertFalse(output.drainedBeforeGap)
            `when`(track.playbackHeadPosition).thenReturn(1152)
            assertTrue(output.drainedBeforeGap)
            assertEquals(4_080_000L, output.consumedPositionUs())
            output.prepareAfterGap()
            `when`(track.playbackHeadPosition).thenReturn(0)
            assertEquals(4608, output.drainPending())
            assertFalse(output.hasPendingData)
            assertTrue(output.hasQueuedPlayback)
            output.startIfDue(4_487_999)
            assertNull(output.positionUs())
            verify(track, never()).play()
            output.startIfDue(4_488_000)
            verify(track).play()
            `when`(track.playbackHeadPosition).thenReturn(1152)
            assertEquals(4_512_000L, output.drainedPositionUs())
        }
    }

    @Test fun `preread audio cannot advance playback before the first retained PCM timestamp`() {
        val session = mock(YlFfmpegSession::class.java)
        `when`(session.configureSoftwareAudio(1)).thenReturn(true)
        val stream = YlNativeStreamInfo(1, YlNativeStreamKind.AUDIO, YlNativeCodec.FLAC,
            sampleRate = 48000, channelCount = 2)
        val track = mock(AudioTrack::class.java)
        val packet = YlNativePacket(1, byteArrayOf(1), 5_980_000, 0, 20_000, true)
        val pcm = YlNativePcmChunk(ByteArray(3840), 48000, 2, 5_993_000)
        `when`(session.decodeSoftwareAudio(packet)).thenReturn(pcm)
        `when`(track.write(pcm.data, 0, pcm.data.size, AudioTrack.WRITE_NON_BLOCKING)).thenReturn(pcm.data.size)
        YlPcmAudioOutput(session, stream).use { output ->
            output.play()
            YlPcmAudioOutput::class.java.getDeclaredField("output").apply { isAccessible = true }.set(output, track)
            output.consume(packet, 4_815_000)
            verify(track).pause()
            assertEquals(pcm.data.size, output.drainPending())
            assertTrue(output.hasQueuedPlayback)
            assertNull(output.positionUs())
            assertNull(output.consumedPositionUs())
            output.pause()
            output.startIfDue(6_000_000)
            output.play()
            output.startIfDue(5_992_999)
            verify(track, never()).play()
            assertTrue(output.awaitingStart)
            output.startIfDue(5_993_000)
            output.startIfDue(6_000_000)
            verify(track).play()
            assertFalse(output.awaitingStart)
            assertEquals(5_993_000L, output.consumedPositionUs())
        }
    }

    @Test fun `seek discards pending start and trimmed audio due at the target starts immediately`() {
        val session = mock(YlFfmpegSession::class.java)
        `when`(session.configureSoftwareAudio(1)).thenReturn(true)
        val stream = YlNativeStreamInfo(1, YlNativeStreamKind.AUDIO, YlNativeCodec.FLAC,
            sampleRate = 48000, channelCount = 2)
        val track = mock(AudioTrack::class.java)
        val packet = YlNativePacket(1, byteArrayOf(1), 6_000_000, 0, 20_000, true)
        `when`(session.decodeSoftwareAudio(packet)).thenReturn(YlNativePcmChunk(ByteArray(3840), 48000, 2, 6_000_000))
        YlPcmAudioOutput(session, stream).use { output ->
            output.play()
            YlPcmAudioOutput::class.java.getDeclaredField("output").apply { isAccessible = true }.set(output, track)
            output.consume(packet, 4_800_000)
            assertTrue(output.awaitingStart)
            output.flush(6_010_000)
            assertFalse(output.awaitingStart)
            assertFalse(output.hasPendingData)
            assertNull(output.consumedPositionUs())
            output.consume(packet, 6_010_000)
            assertFalse(output.awaitingStart)
            assertEquals(6_010_000L, output.consumedPositionUs())
            output.startIfDue(8_000_000)
            verify(track).play()
        }
    }

    @Test fun `consumption stays at the real head while programme estimate advances`() {
        val session=mock(YlFfmpegSession::class.java)
        `when`(session.configureSoftwareAudio(1)).thenReturn(true)
        val output=YlPcmAudioOutput(session,YlNativeStreamInfo(1,YlNativeStreamKind.AUDIO,YlNativeCodec.FLAC,sampleRate=48000,channelCount=2))
        val track=mock(AudioTrack::class.java)
        fun set(name:String,value:Any) {YlPcmAudioOutput::class.java.getDeclaredField(name).apply {isAccessible=true}.set(output,value)}
        set("output",track);set("firstPresentationUs",1_250_000L);set("playing",true)
        set("clockFramePosition",480L);set("clockTimestampNs",System.nanoTime()-1_000_000_000L);set("writtenFrames",96000L)
        `when`(track.playbackHeadPosition).thenReturn(480)
        check(output.positionUs()!!>2_000_000L) // Existing production estimate is deliberately unchanged.
        assertEquals(1_260_000L,output.consumedPositionUs())
        set("clockTimestampNs",System.nanoTime()-2_000_000_000L)
        assertEquals(1_260_000L,output.consumedPositionUs(),"Wall time is not consumed PCM")
        `when`(track.playbackHeadPosition).thenReturn(960)
        assertEquals(1_270_000L,output.consumedPositionUs())
        output.flush(2_250_000L)
        assertNull(output.consumedPositionUs(),"Old generation must lose its sample origin")
        output.close();assertNull(output.consumedPositionUs())
    }
}
