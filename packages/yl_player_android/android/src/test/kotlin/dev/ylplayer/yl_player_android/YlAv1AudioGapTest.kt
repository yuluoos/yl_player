package dev.ylplayer.yl_player_android

import android.media.AudioTrack
import java.io.ByteArrayOutputStream
import kotlin.test.*
import org.mockito.Mockito.*

class YlAv1AudioGapTest {
    private class Output(
        val channels: Int = 1,
        codec: YlNativeCodec = YlNativeCodec.OPUS,
    ) : AutoCloseable {
        val track = mock(AudioTrack::class.java)
        val sink = ByteArrayOutputStream()
        var limit = Int.MAX_VALUE
        private val session = mock(YlFfmpegSession::class.java)
        val audio: YlPcmAudioOutput
        val chunk = ByteArray(960 * channels * 2) { 1 }

        init {
            `when`(session.configureSoftwareAudio(1)).thenReturn(true)
            val stream = YlNativeStreamInfo(1, YlNativeStreamKind.AUDIO, codec,
                sampleRate = 48_000, channelCount = channels)
            audio = YlPcmAudioOutput(session, stream)
            YlPcmAudioOutput::class.java.getDeclaredField("output").apply { isAccessible = true }.set(audio, track)
            `when`(track.write(any(ByteArray::class.java), anyInt(), anyInt(), eq(AudioTrack.WRITE_NON_BLOCKING)))
                .thenAnswer { call ->
                    val written = minOf(limit, call.getArgument<Int>(2))
                    sink.write(call.getArgument<ByteArray>(0), call.getArgument<Int>(1), written)
                    written
                }
            feed(0)
            assertEquals(chunk.size, audio.drainPending())
        }

        fun feed(ptsUs: Long, pad: Boolean = true) {
            val packet = YlNativePacket(1, byteArrayOf(1), ptsUs, ptsUs, 20_000, true)
            val pcm = YlNativePcmChunk(chunk, 48_000, channels, ptsUs)
            `when`(session.decodeSoftwareAudio(packet)).thenReturn(pcm)
            audio.consume(packet, 0L, padShortOpusGaps = pad)
        }

        override fun close() = audio.close()
    }

    @Test fun bothObservedJoinsKeepTheHeadAndDoNotRepeatThePadding() {
        for (gap in listOf(26_500L, 38_000L, 40_000L)) {
            Output().use { out ->
                val next = 20_000L + gap
                val padding = ByteArray((gap * 48_000 / 1_000_000).toInt() * 2)
                out.feed(next)
                assertEquals(0L, out.audio.consumedPositionUs())
                assertEquals(padding.size + out.chunk.size, out.audio.drainPending())
                out.feed(next + 20_000)
                assertEquals(out.chunk.size, out.audio.drainPending())
                assertContentEquals(out.chunk + padding + out.chunk + out.chunk, out.sink.toByteArray())
                `when`(out.track.playbackHeadPosition).thenReturn(out.sink.size() / 2)
                assertEquals(next + 40_000, out.audio.drainedPositionUs())
                verify(out.track, never()).flush()
                verify(out.track, never()).pause()
            }
        }
    }

    @Test fun partialStereoWritesKeepFrameAlignmentAndSeekDropsTheRemainder() {
        Output(channels = 2).use { out ->
            out.feed(46_501)
            out.limit = 0
            assertEquals(0, out.audio.drainPending())
            assertTrue(out.audio.hasPendingData)
            out.limit = 1273 * 4 // 26.501 ms rounded up to a complete stereo frame.
            assertEquals(out.limit, out.audio.drainPending())
            assertContentEquals(out.chunk + ByteArray(out.limit), out.sink.toByteArray())
            `when`(out.track.playbackHeadPosition).thenReturn(960 + 1273)
            assertNull(out.audio.drainedPositionUs())
            assertEquals(46_520L, out.audio.consumedPositionUs())
            out.audio.flush(1_000_000L)
            assertFalse(out.audio.hasPendingData)
            assertEquals(0, out.audio.drainPending())
            assertNull(out.audio.consumedPositionUs())
        }
    }

    @Test fun ordinaryPrimingDoesNotAddSamples() {
        Output().use { out ->
            out.feed(40_000)
            assertEquals(out.chunk.size, out.audio.drainPending())
            assertContentEquals(out.chunk + out.chunk, out.sink.toByteArray())
        }
    }

    @Test fun largerGapsAndUnrelatedAudioStillDrainBeforeRestart() {
        for ((codec, enabled, next) in listOf(
            Triple(YlNativeCodec.OPUS, true, 60_001L),
            Triple(YlNativeCodec.OPUS, false, 58_000L),
            Triple(YlNativeCodec.FLAC, true, 58_000L),
        )) {
            Output(codec = codec).use { out ->
                out.feed(next, enabled)
                assertEquals(0, out.audio.drainPending())
                assertFalse(out.audio.drainedBeforeGap)
                `when`(out.track.playbackHeadPosition).thenReturn(960)
                assertTrue(out.audio.drainedBeforeGap)
                out.audio.prepareAfterGap()
                verify(out.track).flush()
                assertEquals(out.chunk.size, out.audio.drainPending())
                assertContentEquals(out.chunk + out.chunk, out.sink.toByteArray())
            }
        }
    }
}
