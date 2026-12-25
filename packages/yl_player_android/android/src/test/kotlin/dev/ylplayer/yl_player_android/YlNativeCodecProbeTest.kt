package dev.ylplayer.yl_player_android

import android.media.MediaCodec
import android.view.Surface
import dev.ylplayer.yl_player_android.pigeon.AndroidDecoderMode
import android.media.MediaCodecInfo
import android.media.MediaFormat
import dev.ylplayer.yl_player_android.pigeon.AndroidDecoderPolicy
import java.nio.ByteBuffer
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertFailsWith
import org.mockito.Mockito.*

class YlNativeCodecProbeTest {
    private val stream = YlNativeStreamInfo(0, YlNativeStreamKind.VIDEO,
        YlNativeCodec.HEVC, 3840, 2160, 25.0, profile = 2)

    @Test fun planarAv1RequiresOneBytePixelsAndEnoughDataIncludingRowPadding() {
        // Each 854-pixel luma row corresponds to 427 samples per chroma plane.
        assertTrue(YlAv1Bt709Renderer.validPlane(427, 240, 1, 427, 102480))
        assertTrue(YlAv1Bt709Renderer.validPlane(427, 240, 1, 432, 239 * 432 + 427))
        assertFalse(YlAv1Bt709Renderer.validPlane(427, 240, 1, 432, 239 * 432 + 426))
        assertFalse(YlAv1Bt709Renderer.validPlane(427, 240, 1, 426, 102480))
        assertFalse(YlAv1Bt709Renderer.validPlane(427, 240, 2, 854, 204960))
        assertFalse(YlAv1Bt709Renderer.validPlane(427, 240, 1, Int.MAX_VALUE, Int.MAX_VALUE))
    }

    @Test fun missingAv1ImageReleasesTheCodecSlotWithoutRenderingOrReleasingBorrowedSurfaces() {
        val codec = mock(MediaCodec::class.java)
        val first = mock(Surface::class.java)
        val second = mock(Surface::class.java)
        YlAv1Bt709Renderer(640, 360, first).use { renderer ->
            renderer.replaceSurface(second)
            val error = assertFailsWith<YlBoundaryException> { renderer.present(codec, 7) }
            assertEquals(YlFailureKind.DECODER_UNSUPPORTED, error.kind)
        }
        verify(codec).releaseOutputBuffer(7, false)
        verify(first, never()).release()
        verify(second, never()).release()
    }

    @Test fun `non-strict legacy policies can decode native 4K HEVC without strict hardware proof`() {
        assertEquals("OMX.MS.HEVC.Decoder", probe(AndroidDecoderPolicy.SYSTEM_DEFAULT))
        assertEquals("OMX.MS.HEVC.Decoder", probe(AndroidDecoderPolicy.HARDWARE_PREFERRED))
        assertNull(probe(AndroidDecoderPolicy.HARDWARE_REQUIRED))
    }

    @Test fun `legacy software names and unsupported Main10 profiles stay rejected`() {
        assertNull(probe(AndroidDecoderPolicy.HARDWARE_PREFERRED, name = "OMX.google.hevc.decoder"))
        assertNull(probe(AndroidDecoderPolicy.HARDWARE_PREFERRED, main10 = false))
        assertNull(probe(AndroidDecoderPolicy.HARDWARE_PREFERRED, formatSupported = false))
    }

    @Test fun `initialized legacy vendor retains unknown evidence and strict mode releases rejected codec`() {
        withInitializedCodec("OMX.MS.HEVC.Decoder") { codec ->
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                assertEquals(AndroidDecoderMode.UNKNOWN, decoder.decoderMode)
                assertEquals("OMX.MS.HEVC.Decoder", decoder.decoderIdentity)
                verify(codec).start()
            }
            verify(codec).release()
        }
        withInitializedCodec("OMX.MS.HEVC.Decoder") { codec ->
            assertFailsWith<YlBoundaryException> {
                YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                    decoderPolicy = AndroidDecoderPolicy.HARDWARE_REQUIRED)
            }
            verify(codec, never()).start()
            verify(codec).release()
        }
    }

    @Test fun `actual software codec is rejected even when discovery returned a vendor candidate`() {
        withInitializedCodec("OMX.google.hevc.decoder") { codec ->
            assertFailsWith<YlBoundaryException> {
                YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                    decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED)
            }
            verify(codec, never()).start()
            verify(codec).release()
        }
    }

    @Test fun `only the known pre-29 HEVC codec needs a surface restart`() {
        for (api in 24..28) assertTrue(needsLegacyHevcSurfaceRestart("OMX.MS.HEVC.Decoder", api))
        for (api in 29..36) assertFalse(needsLegacyHevcSurfaceRestart("OMX.MS.HEVC.Decoder", api))
        assertFalse(needsLegacyHevcSurfaceRestart("OMX.MS.AVC.Decoder", 24))
        assertFalse(needsLegacyHevcSurfaceRestart("c2.mtk.hevc.decoder", 28))
    }

    @Test fun `legacy surface change restarts with CSD and waits for a sync sample`() {
        withInitializedCodec("OMX.MS.HEVC.Decoder") { codec ->
            val old = mock(Surface::class.java)
            val next = mock(Surface::class.java)
            val csd = byteArrayOf(0, 0, 0, 1, 64, 1)
            YlPlatformVideoDecoder(stream, old, "candidate", csd,
                decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                assertTrue(decoder.replaceSurface(next, 1000) { needsLegacyHevcSurfaceRestart(it, 28) })
                val order = inOrder(codec)
                order.verify(codec).configure(any(MediaFormat::class.java), eq(old), isNull(), eq(0))
                order.verify(codec).start()
                order.verify(codec).stop()
                val format = org.mockito.ArgumentCaptor.forClass(MediaFormat::class.java)
                order.verify(codec).configure(format.capture(), eq(next), isNull(), eq(0))
                verify(format.value, atLeastOnce()).setByteBuffer("csd-0", ByteBuffer.wrap(csd))
                order.verify(codec).start()
                verify(codec, never()).setOutputSurface(any())
                val delta = YlNativePacket(0, byteArrayOf(1), 400, 400, 40, false)
                assertFalse(decoder.consume(delta))
                assertFalse(decoder.finish())
                verify(codec, never()).dequeueInputBuffer(anyLong())
                `when`(codec.dequeueOutputBuffer(any(), anyLong())).thenReturn(MediaCodec.INFO_TRY_AGAIN_LATER)
                `when`(codec.getInputBuffer(0)).thenReturn(ByteBuffer.allocate(64))
                decoder.consume(delta.copy(keyFrame = true))
                verify(codec).queueInputBuffer(0, 0, 1, 400, MediaCodec.BUFFER_FLAG_KEY_FRAME)
            }
            verify(codec).release()
        }
    }

    @Test fun `paused preview after surface restart drops dependent packets and unlocks playback on sync`() {
        withInitializedCodec("OMX.MS.HEVC.Decoder") { codec ->
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                `when`(codec.dequeueOutputBuffer(any(), anyLong())).thenReturn(MediaCodec.INFO_TRY_AGAIN_LATER)
                `when`(codec.getInputBuffer(0)).thenReturn(ByteBuffer.allocate(8))
                // EOS belonged to the old codec. It cannot block a seek on the new one.
                decoder.pumpOutput(ArrayDeque(), 0, true, preview = true)
                assertTrue(decoder.replaceSurface(mock(Surface::class.java)) { true })
                val delta = YlNativePacket(0, byteArrayOf(1), 400, 400, 40, false)
                val pending = ArrayDeque(listOf(delta, delta.copy(keyFrame = true)))
                decoder.pumpOutput(pending, 0, false, preview = true)
                assertEquals(1, pending.size)
                verify(codec, never()).queueInputBuffer(0, 0, 1, 400, 0)
                decoder.pumpOutput(pending, 0, false, preview = true)
                verify(codec).queueInputBuffer(0, 0, 1, 400, MediaCodec.BUFFER_FLAG_KEY_FRAME)
                decoder.consume(delta)
                verify(codec).queueInputBuffer(0, 0, 1, 400, 0)
            }
        }
    }

    @Test fun `failed legacy reconfigure releases codec without a direct surface retry`() {
        withInitializedCodec("OMX.MS.HEVC.Decoder") { codec ->
            val next = mock(Surface::class.java)
            doThrow(IllegalStateException("reconfigure failed")).`when`(codec)
                .configure(any(MediaFormat::class.java), eq(next), isNull(), eq(0))
            assertFailsWith<IllegalStateException> {
                YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                    decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                    decoder.replaceSurface(next, 0) { needsLegacyHevcSurfaceRestart(it, 24) }
                }
            }
            verify(codec, never()).setOutputSurface(any())
            verify(codec).start()
            verify(codec).stop()
            verify(codec).release()
        }
    }

    @Test fun `other vendor codec switches surfaces without interrupting decode`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            val next = mock(Surface::class.java)
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                assertFalse(decoder.replaceSurface(next, 0) { needsLegacyHevcSurfaceRestart(it, 28) })
                verify(codec).setOutputSurface(next)
                verify(codec, never()).stop()
            }
        }
    }

    @Test fun `hardware priming never releases an early frame and flush discards the old submission`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            val shown = mutableListOf<Long>()
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                observePresented = { shown += it }, decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                val packet = YlNativePacket(0, byteArrayOf(0, 0, 0, 1, 7), 23_000L, 0, 41_666L, true)
                `when`(codec.dequeueInputBuffer(0)).thenReturn(MediaCodec.INFO_TRY_AGAIN_LATER, 1, 2)
                `when`(codec.getInputBuffer(1)).thenReturn(ByteBuffer.allocate(16))
                `when`(codec.getInputBuffer(2)).thenReturn(ByteBuffer.allocate(16))
                decoder.primeFirstPacket(packet.copy(keyFrame = false), 0)
                decoder.primeFirstPacket(packet.copy(presentationTimeUs = 500_000L), 0)
                verify(codec, never()).dequeueInputBuffer(anyLong())
                repeat(3) { decoder.primeFirstPacket(packet, 0) }
                verify(codec, times(2)).dequeueInputBuffer(0)
                verify(codec).queueInputBuffer(1, 0, 5, 23_000L, MediaCodec.BUFFER_FLAG_KEY_FRAME)
                verify(codec, never()).dequeueOutputBuffer(any(), anyLong())
                decoder.flush()
                val next = packet.copy()
                decoder.primeFirstPacket(next, 0)
                verify(codec).queueInputBuffer(2, 0, 5, 23_000L, MediaCodec.BUFFER_FLAG_KEY_FRAME)
                var polls = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    info.presentationTimeUs = 23_000L
                    if (++polls == 1) 4 else MediaCodec.INFO_TRY_AGAIN_LATER
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                assertTrue(decoder.consume(next))
                verify(codec, times(3)).dequeueInputBuffer(anyLong())
                assertEquals(listOf(23_000L), shown)
            }
        }
    }

    // Reuse the initialized JVM codec fixture to exercise buffer ownership.
    // The device probe covers actual AV1 admission and decoder identity.
    @Test fun `AV1 releases an on-time frame without asking for a second slot before feeding input`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                val pending = ArrayDeque(listOf(YlNativePacket(0, byteArrayOf(7), 33_367L, 0, 33_367L, false)))
                `when`(codec.dequeueOutputBuffer(any(), eq(0L))).thenReturn(4, MediaCodec.INFO_TRY_AGAIN_LATER)
                `when`(codec.dequeueInputBuffer(0)).thenReturn(2)
                `when`(codec.getInputBuffer(2)).thenReturn(ByteBuffer.allocate(8))
                assertTrue(decoder.pumpOutput(pending, 0, false))
                verify(codec).releaseOutputBuffer(4, true)
                verify(codec).dequeueOutputBuffer(any(), eq(0L))
                verify(codec).queueInputBuffer(2, 0, 1, 33_367L, 0)
                assertTrue(pending.isEmpty())
            }
        }
    }

    @Test fun `paused hardware preview canonicalizes Annex B without sending end of input twice on resume`() {
        withInitializedCodec("OMX.MS.HEVC.Decoder") { codec ->
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                val pending = ArrayDeque(listOf(YlNativePacket(0, byteArrayOf(0, 0, 1, 64), 0, 0, 40_000, true)))
                val input = ByteBuffer.allocate(8)
                `when`(codec.dequeueOutputBuffer(any(), eq(0L))).thenReturn(MediaCodec.INFO_TRY_AGAIN_LATER)
                `when`(codec.dequeueInputBuffer(0)).thenReturn(2)
                `when`(codec.getInputBuffer(2)).thenReturn(input)
                assertFalse(decoder.pumpOutput(pending, 0, false, preview = true))
                assertContentEquals(byteArrayOf(0, 0, 0, 1, 64), input.array().copyOf(input.position()))
                assertFalse(decoder.pumpOutput(pending, 0, true, preview = true))
                doAnswer {
                    (it.arguments[0] as MediaCodec.BufferInfo).flags = MediaCodec.BUFFER_FLAG_END_OF_STREAM
                    3
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                assertFalse(decoder.finish())
                verify(codec, never()).dequeueInputBuffer(5_000)
                verify(codec).queueInputBuffer(2, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
            }
        }
    }

    @Test fun `paused AV1 shows one post-seek picture then retains the next one for timed playback`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            val shown = mutableListOf<Long>()
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                observePresented = { shown += it }, decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                val pending = ArrayDeque<YlNativePacket>()
                var polls = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    info.presentationTimeUs = when (++polls) {
                        1 -> 2_367_000L // preroll
                        2 -> 2_400_000L // more than 12 ms ahead of the frozen target
                        3 -> 2_433_000L
                        4 -> 2_467_000L
                        else -> return@doAnswer MediaCodec.INFO_TRY_AGAIN_LATER
                    }
                    polls
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                decoder.flush(2_381_000L)
                assertTrue(decoder.pumpOutput(pending, 2_381_000L, false, preview = true))
                verify(codec).releaseOutputBuffer(1, false)
                verify(codec).releaseOutputBuffer(2, true)
                assertEquals(2, polls)
                assertFalse(decoder.pumpOutput(pending, 2_381_000L, false))
                verify(codec, never()).releaseOutputBuffer(3, true)
                assertTrue(decoder.pumpOutput(pending, 2_433_000L, false))
                assertEquals(listOf(2_400_000L, 2_433_000L), shown)
                decoder.flush(2_450_000L)
                assertTrue(decoder.pumpOutput(pending, 2_450_000L, true, preview = true))
                assertEquals(4, polls)
                assertEquals(2_467_000L, shown.last())
            }
        }
    }

    @Test fun `paused AV1 keeps the final picture across polls until a separate EOS`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            val shown = mutableListOf<Long>()
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                observePresented = { shown += it }, decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                var polls = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    when (++polls) {
                        1 -> { info.presentationTimeUs = 11_933_000; info.size = 1; 1 }
                        2 -> { info.presentationTimeUs = 11_967_000; info.size = 1; 2 }
                        3 -> MediaCodec.INFO_TRY_AGAIN_LATER
                        else -> {
                            info.flags = MediaCodec.BUFFER_FLAG_END_OF_STREAM
                            info.presentationTimeUs = 0; info.size = 0; 3
                        }
                    }
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                decoder.flush(11_999_000)
                assertFalse(decoder.pumpOutput(ArrayDeque(), 11_999_000, false, preview = true))
                verify(codec).releaseOutputBuffer(1, false)
                verify(codec, never()).releaseOutputBuffer(eq(2), anyBoolean())
                assertTrue(shown.isEmpty())
                assertTrue(decoder.pumpOutput(ArrayDeque(), 11_999_000, true, preview = true))
                verify(codec).releaseOutputBuffer(2, true)
                verify(codec).releaseOutputBuffer(3, false)
                assertTrue(decoder.drained)
                assertFalse(decoder.pumpOutput(ArrayDeque(), 11_999_000, true))
                assertEquals(listOf(11_967_000L), shown)
            }
        }
    }

    @Test fun `without a timed seek window only paused preview can use a picture below the floor`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            val shown = mutableListOf<Long>()
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                observePresented = { shown += it }, decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                var index = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    info.size = 12
                    info.flags = MediaCodec.BUFFER_FLAG_END_OF_STREAM
                    info.presentationTimeUs = 11_958_000
                    ++index
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                decoder.flush(11_999_000)
                assertFalse(decoder.pumpOutput(ArrayDeque(), 11_999_000, true))
                verify(codec).releaseOutputBuffer(1, false)
                decoder.flush(11_999_000)
                assertTrue(decoder.pumpOutput(ArrayDeque(), 11_999_000, true, preview = true))
                verify(codec).releaseOutputBuffer(2, true)
                assertEquals(listOf(11_958_000L), shown)
            }
        }
    }

    @Test fun `playing AV1 seek retains the covering frame until a separate EOS across polls`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            val shown = mutableListOf<Long>()
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                observePresented = { shown += it }, decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                var polls = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    when (++polls) {
                        1 -> { info.presentationTimeUs = 11_933_000; info.size = 1; 1 }
                        2 -> { info.presentationTimeUs = 11_967_000; info.size = 1; 2 }
                        3 -> MediaCodec.INFO_TRY_AGAIN_LATER
                        else -> { info.flags = MediaCodec.BUFFER_FLAG_END_OF_STREAM; info.size = 0; 3 }
                    }
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                decoder.flush(11_999_000, seekFrameUs = 33_333)
                assertFalse(decoder.pumpOutput(ArrayDeque(), 11_999_000, false))
                verify(codec).releaseOutputBuffer(1, false)
                verify(codec, never()).releaseOutputBuffer(eq(2), anyBoolean())
                assertTrue(shown.isEmpty())
                assertTrue(decoder.pumpOutput(ArrayDeque(), 12_010_000, true))
                verify(codec).releaseOutputBuffer(2, true)
                verify(codec).releaseOutputBuffer(3, false)
                assertTrue(decoder.drained)
                assertEquals(listOf(11_967_000L), shown)
            }
        }
    }

    @Test fun `without a known end playing AV1 accepts EOS only within one frame of the target`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                var index = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    info.flags = MediaCodec.BUFFER_FLAG_END_OF_STREAM
                    info.size = 1
                    info.presentationTimeUs = 11_958_000
                    ++index
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                decoder.flush(11_999_000, seekFrameUs = 33_333)
                assertFalse(decoder.pumpOutput(ArrayDeque(), 11_999_000, true))
                verify(codec).releaseOutputBuffer(1, false)
                decoder.flush(11_999_000, seekFrameUs = 41_666)
                assertTrue(decoder.pumpOutput(ArrayDeque(), 11_999_000, true))
                verify(codec).releaseOutputBuffer(2, true)
            }
        }
    }

    @Test fun `playing AV1 can reach a padded container endpoint before a separate EOS`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            val shown = mutableListOf<Long>()
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                observePresented = { shown += it }, decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                var polls = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    when (++polls) {
                        1 -> { info.presentationTimeUs = 11_917_000; info.size = 1; 1 }
                        2 -> { info.presentationTimeUs = 11_958_000; info.size = 1; 2 }
                        3 -> MediaCodec.INFO_TRY_AGAIN_LATER
                        else -> { info.flags = MediaCodec.BUFFER_FLAG_END_OF_STREAM; info.size = 0; 3 }
                    }
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                decoder.flush(12_008_000, seekFrameUs = 41_666, durationUs = 12_008_000)
                assertFalse(decoder.pumpOutput(ArrayDeque(), 12_008_000, false))
                verify(codec).releaseOutputBuffer(1, false)
                verify(codec, never()).releaseOutputBuffer(eq(2), anyBoolean())
                assertTrue(shown.isEmpty())
                assertTrue(decoder.pumpOutput(ArrayDeque(), 12_008_000, true))
                verify(codec).releaseOutputBuffer(2, true)
                verify(codec).releaseOutputBuffer(3, false)
                assertEquals(listOf(11_958_000L), shown)
            }
        }
    }

    @Test fun `only a picture overlapping the last frame interval can bridge a short AV1 tail`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                var pts = 11_967_000L
                var index = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    info.presentationTimeUs = pts
                    info.flags = MediaCodec.BUFFER_FLAG_END_OF_STREAM
                    info.size = 1
                    ++index
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                fun seek(targetUs: Long, durationUs: Long, frameUs: Long = 33_333): Boolean {
                    decoder.flush(targetUs, seekFrameUs = frameUs, durationUs = durationUs)
                    return decoder.pumpOutput(ArrayDeque(), targetUs, true)
                }
                assertTrue(seek(12_007_000, 12_008_000))
                assertFalse(seek(12_007_000, 15_000_000))
                assertFalse(seek(12_007_000, -1))
                assertFalse(seek(12_007_000, 12_008_000, frameUs = 0))
                assertFalse(seek(12_010_000, 12_008_000))
                pts = 12_008_000L - 2 * 33_333
                assertFalse(seek(12_008_000, 12_008_000))
                pts++
                assertTrue(seek(12_008_000, 12_008_000))
            }
        }
    }

    @Test fun `a post-target AV1 picture replaces the seek candidate but still waits for its clock`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            val shown = mutableListOf<Long>()
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                observePresented = { shown += it }, decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                var polls = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    info.size = 1
                    when (++polls) {
                        1 -> { info.presentationTimeUs = 2_367_000; 1 }
                        2 -> MediaCodec.INFO_TRY_AGAIN_LATER
                        else -> { info.presentationTimeUs = 2_400_000; info.flags = MediaCodec.BUFFER_FLAG_END_OF_STREAM; 2 }
                    }
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                decoder.flush(2_381_000, seekFrameUs = 33_333)
                assertFalse(decoder.pumpOutput(ArrayDeque(), 2_381_000, false, preview = true))
                assertFalse(decoder.pumpOutput(ArrayDeque(), 2_381_000, true))
                verify(codec).releaseOutputBuffer(1, false)
                verify(codec, never()).releaseOutputBuffer(eq(2), anyBoolean())
                assertTrue(shown.isEmpty())
                assertTrue(decoder.pumpOutput(ArrayDeque(), 2_400_000, true))
                verify(codec).releaseOutputBuffer(2, true)
                assertEquals(listOf(2_400_000L), shown)
            }
        }
    }

    @Test fun `a second AV1 seek invalidates the preview slot before an empty EOS`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                var polls = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    when (++polls) {
                        1 -> { info.presentationTimeUs = 11_967_000; info.size = 1; 1 }
                        2 -> MediaCodec.INFO_TRY_AGAIN_LATER
                        else -> { info.size = 0; info.flags = MediaCodec.BUFFER_FLAG_END_OF_STREAM; 2 }
                    }
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                decoder.flush(11_999_000)
                assertFalse(decoder.pumpOutput(ArrayDeque(), 11_999_000, false, preview = true))
                decoder.flush(5_000_000)
                assertFalse(decoder.pumpOutput(ArrayDeque(), 5_000_000, true, preview = true))
                verify(codec, never()).releaseOutputBuffer(eq(1), anyBoolean())
                verify(codec).releaseOutputBuffer(2, false)
                assertTrue(decoder.drained)
            }
        }
    }

    @Test fun `expired and interrupted AV1 previews release their candidate without presenting it`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                var polls = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    info.presentationTimeUs = 11_967_000
                    info.size = 1
                    when (++polls) {
                        1 -> 1
                        3 -> 2
                        else -> MediaCodec.INFO_TRY_AGAIN_LATER
                    }
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                decoder.flush(11_999_000)
                assertFalse(decoder.pumpOutput(ArrayDeque(), 11_999_000, false, preview = true))
                decoder.discardSeekOutput()
                decoder.discardSeekOutput()
                verify(codec).releaseOutputBuffer(1, false)
                decoder.flush(11_999_000)
                assertFalse(decoder.pumpOutput(ArrayDeque(), 11_999_000, false, preview = true))
                assertFalse(decoder.pumpOutput(ArrayDeque(), 11_999_000, false))
                verify(codec).releaseOutputBuffer(2, false)
                verify(codec, never()).releaseOutputBuffer(anyInt(), eq(true))
            }
        }
    }

    @Test fun `AV1 defers only an on-time picture poll and still drains EOS and seek output`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            val shown = mutableListOf<Long>()
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                observePresented = { shown += it }, decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                val pending = ArrayDeque<YlNativePacket>()
                var polls = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    info.presentationTimeUs = when (++polls) {
                        1 -> 0L
                        2 -> 33_367L
                        3 -> 1_000_000L
                        else -> return@doAnswer MediaCodec.INFO_TRY_AGAIN_LATER
                    }
                    polls
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                `when`(codec.dequeueInputBuffer(0)).thenReturn(MediaCodec.INFO_TRY_AGAIN_LATER)
                assertTrue(decoder.pumpOutput(pending, 0L, false, 0L))
                assertFalse(decoder.pumpOutput(pending, 10_000L, false, 11_999_999L))
                assertEquals(1, polls)
                assertFalse(decoder.pumpOutput(pending, 12_000L, false, 12_000_000L))
                assertEquals(2, polls)
                assertTrue(decoder.pumpOutput(pending, 30_000L, false, 30_000_000L))
                decoder.flush(1_000_000L)
                assertTrue(decoder.pumpOutput(pending, 1_000_000L, false, 31_000_000L))
                assertFalse(decoder.pumpOutput(pending, 1_001_000L, true, 32_000_000L))
                assertEquals(4, polls)
                assertEquals(listOf(0L, 33_367L, 1_000_000L), shown)
            }
        }
    }

    @Test fun `AV1 keeps draining late pictures and speed changes without a poll delay`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            val shown = mutableListOf<Long>()
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                observePresented = { shown += it }, decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                val pending = ArrayDeque<YlNativePacket>()
                var polls = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    info.presentationTimeUs = when (++polls) {
                        1 -> 0L
                        2 -> 33_367L
                        3 -> 66_733L
                        else -> return@doAnswer MediaCodec.INFO_TRY_AGAIN_LATER
                    }
                    polls
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                assertTrue(decoder.pumpOutput(pending, 33_367L, false, 0L))
                assertEquals(listOf(0L, 33_367L), shown)
                assertTrue(decoder.pumpOutput(pending, 66_733L, false, null))
                assertEquals(4, polls)
                assertEquals(listOf(0L, 33_367L, 66_733L), shown)
            }
        }
    }

    @Test fun `AV1 backpressure preserves the original packet and queues end of stream only once`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                val data = byteArrayOf(0x12, 0, 0x32, 1, 7)
                val packet = YlNativePacket(0, data, 33_333L, 0, 33_333L, false)
                val pending = ArrayDeque(listOf(packet))
                val input = ByteBuffer.allocate(16)
                `when`(codec.dequeueOutputBuffer(any(), eq(0L))).thenReturn(MediaCodec.INFO_TRY_AGAIN_LATER)
                `when`(codec.dequeueInputBuffer(0)).thenReturn(MediaCodec.INFO_TRY_AGAIN_LATER, 2, 3)
                `when`(codec.getInputBuffer(2)).thenReturn(input)
                `when`(codec.getInputBuffer(3)).thenReturn(ByteBuffer.allocate(16))
                assertFalse(decoder.pumpOutput(pending, 0, true))
                assertTrue(pending.single() === packet)
                assertFalse(decoder.pumpOutput(pending, 0, true))
                assertTrue(pending.isEmpty())
                assertTrue(input.array().copyOf(input.position()).contentEquals(data))
                verify(codec).queueInputBuffer(2, 0, data.size, 33_333L, 0)
                repeat(3) { assertFalse(decoder.pumpOutput(pending, 0, true)) }
                verify(codec).queueInputBuffer(3, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                verify(codec, times(3)).dequeueInputBuffer(0)
                assertFalse(decoder.drained)
            }
        }
    }

    @Test fun `output pacing queues input early but holds one decoded frame until audio catches up`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            val shown = mutableListOf<Long>()
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                observePresented = { shown += it }, decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                val pending = ArrayDeque<YlNativePacket>()
                pending.add(YlNativePacket(0, byteArrayOf(9), 100_000L, 0, 33_333L, true))
                `when`(codec.dequeueInputBuffer(0)).thenReturn(3)
                `when`(codec.getInputBuffer(3)).thenReturn(ByteBuffer.allocate(16))
                var polls = 0
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    when (++polls) {
                        2 -> { info.presentationTimeUs = 100_000L; 4 }
                        4 -> { info.flags = MediaCodec.BUFFER_FLAG_END_OF_STREAM; info.size = 0; 5 }
                        else -> MediaCodec.INFO_TRY_AGAIN_LATER
                    }
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                assertFalse(decoder.pumpOutput(pending, 0, false))
                assertTrue(pending.isEmpty())
                verify(codec).queueInputBuffer(3, 0, 1, 100_000L, MediaCodec.BUFFER_FLAG_KEY_FRAME)
                assertFalse(decoder.pumpOutput(pending, 30_000, true))
                assertFalse(decoder.pumpOutput(pending, 60_000, true))
                assertEquals(2, polls)
                verify(codec, never()).releaseOutputBuffer(anyInt(), anyBoolean())
                assertTrue(decoder.pumpOutput(pending, 98_000, true))
                verify(codec).releaseOutputBuffer(4, true)
                assertFalse(decoder.drained)
                assertFalse(decoder.pumpOutput(pending, 120_000, true))
                assertTrue(decoder.drained)
                verify(codec).queueInputBuffer(3, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                verify(codec).releaseOutputBuffer(5, false)
                assertEquals(listOf(100_000L), shown)
            }
        }
    }

    @Test fun `seek invalidates an early output slot including a final picture carrying EOS`() {
        withInitializedCodec("OMX.vendor.hevc.decoder") { codec ->
            YlPlatformVideoDecoder(stream, mock(Surface::class.java), "candidate", byteArrayOf(),
                decoderPolicy = AndroidDecoderPolicy.HARDWARE_PREFERRED).use { decoder ->
                var first = true
                doAnswer {
                    val info = it.arguments[0] as MediaCodec.BufferInfo
                    info.flags = MediaCodec.BUFFER_FLAG_END_OF_STREAM
                    info.size = 1
                    info.presentationTimeUs = if (first) 100_000L else 950_000L
                    if (first) { first = false; 1 } else 2
                }.`when`(codec).dequeueOutputBuffer(any(), eq(0L))
                val pending = ArrayDeque<YlNativePacket>()
                assertFalse(decoder.pumpOutput(pending, 0, false))
                assertFalse(decoder.drained)
                decoder.flush(900_000)
                assertTrue(decoder.pumpOutput(pending, 950_000, false))
                verify(codec, never()).releaseOutputBuffer(eq(1), anyBoolean())
                verify(codec).releaseOutputBuffer(2, true)
                assertTrue(decoder.drained)
            }
        }
    }

    private fun withInitializedCodec(name: String, block: (MediaCodec) -> Unit) {
        val codec = mock(MediaCodec::class.java)
        val info = mock(MediaCodecInfo::class.java)
        `when`(codec.name).thenReturn(name)
        `when`(info.name).thenReturn(name)
        `when`(codec.codecInfo).thenReturn(info)
        mockStatic(MediaCodec::class.java).use { codecs ->
            codecs.`when`<MediaCodec> { MediaCodec.createByCodecName("candidate") }.thenReturn(codec)
            mockStatic(MediaFormat::class.java).use { formats ->
                formats.`when`<MediaFormat> { MediaFormat.createVideoFormat("video/hevc", 3840, 2160) }
                    .thenReturn(mock(MediaFormat::class.java))
                block(codec)
            }
        }
    }

    private fun probe(policy: AndroidDecoderPolicy, name: String = "OMX.MS.HEVC.Decoder",
        main10: Boolean = true, formatSupported: Boolean = true): String? {
        val format = mock(MediaFormat::class.java)
        val codec = mock(MediaCodecInfo::class.java)
        val capabilities = mock(MediaCodecInfo.CodecCapabilities::class.java)
        capabilities.profileLevels = arrayOf(MediaCodecInfo.CodecProfileLevel().apply {
            profile = if (main10) MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10
                else MediaCodecInfo.CodecProfileLevel.HEVCProfileMain
            level = MediaCodecInfo.CodecProfileLevel.HEVCMainTierLevel51
        })
        `when`(codec.name).thenReturn(name)
        `when`(codec.supportedTypes).thenReturn(arrayOf("video/hevc"))
        `when`(codec.getCapabilitiesForType("video/hevc")).thenReturn(capabilities)
        `when`(capabilities.isFormatSupported(format)).thenReturn(formatSupported)
        return mockStatic(MediaFormat::class.java).use { factory ->
            factory.`when`<MediaFormat> { MediaFormat.createVideoFormat("video/hevc", 3840, 2160) }.thenReturn(format)
            YlHardwareCodecProbe.findVideoDecoder(stream, policy, 28) { arrayOf(codec) }
        }
    }
}
