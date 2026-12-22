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
