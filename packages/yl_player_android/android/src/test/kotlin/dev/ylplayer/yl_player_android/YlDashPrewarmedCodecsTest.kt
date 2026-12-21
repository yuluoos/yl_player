package dev.ylplayer.yl_player_android

import android.content.Context
import android.media.MediaFormat
import androidx.media3.common.Format
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import androidx.media3.exoplayer.mediacodec.MediaCodecInfo
import androidx.media3.exoplayer.video.PlaceholderSurface
import org.mockito.Mockito.*
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.test.*

class YlDashPrewarmedCodecsTest {
    private val owner = YlVideoOutputObserver({ it() }) { _, _ -> }
    private val next = owner.forPrewarming()
    private val context = mock(Context::class.java)
    private val old = mock(MediaCodecAdapter::class.java)
    private val replacement = mock(MediaCodecAdapter::class.java)
    private val parked = mock(PlaceholderSurface::class.java)
    private val codecs = YlDashPrewarmedCodecs(context)

    private fun create(observer: YlVideoOutputObserver, codec: MediaCodecAdapter) =
        codecs.factory({ codec }, observer).createAdapter(MediaCodecAdapter.Configuration.createForVideoDecoding(
            MediaCodecInfo.newInstance("OMX.hisi.video.decoder.avc", "video/avc", "video/avc", null,
                true, false, true, false, false),
            mock(MediaFormat::class.java), Format.Builder().setSampleMimeType("video/avc").build(), parked, null))

    @Test fun scopedToMeasuredDeviceAndApi() {
        assertTrue(YlDashPrewarmedCodecs.supported(28, "STF-AL00"))
        assertFalse(YlDashPrewarmedCodecs.supported(29, "STF-AL00"))
        assertFalse(YlDashPrewarmedCodecs.supported(28, "MiTV-MTTP0"))
    }

    @Test fun prewarmWaitEndsAtFirstOutputOrOwnershipTransfer() {
        assertTrue(next.waitingForOwnerFrame)
        assertFalse(owner.waitingForOwnerFrame)
        owner.stream(0, 0, "first")
        owner.outputFormat(Format.Builder().setWidth(320).setHeight(180).build(), null)
        owner.rendered(0, 0, "avc")
        assertFalse(next.waitingForOwnerFrame)
        owner.reset()
        assertTrue(next.waitingForOwnerFrame)
        next.takeOutput()
        assertFalse(next.waitingForOwnerFrame)
    }

    @Test fun retiringCodecDetachesBeforeReturningAndLastReleaseJoinsWorker() {
        val enter = CountDownLatch(1)
        val finish = CountDownLatch(1)
        doAnswer {
            enter.countDown()
            check(finish.await(5, TimeUnit.SECONDS))
            null
        }.`when`(old).release()
        mockStatic(PlaceholderSurface::class.java).use { surfaces ->
            surfaces.`when`<PlaceholderSurface> { PlaceholderSurface.newInstance(context, false) }.thenReturn(parked)
            val first = create(owner, old)
            val second = create(next, replacement)
            try {
                first.release()
                verify(old).setOutputSurface(parked)
                assertTrue(enter.await(2, TimeUnit.SECONDS))
                verify(parked, never()).release()
            } finally {
                finish.countDown()
                second.release()
            }
            verify(parked).release()
            verify(replacement).release()
        }
    }

    @Test fun failedDetachReleasesSynchronouslyAndCancellationDoesNotPark() {
        mockStatic(PlaceholderSurface::class.java).use { surfaces ->
            surfaces.`when`<PlaceholderSurface> { PlaceholderSurface.newInstance(context, false) }.thenReturn(parked)
            doThrow(IllegalStateException()).`when`(old).setOutputSurface(parked)
            val first = create(owner, old)
            val second = create(next, replacement)
            first.release()
            verify(old).release()
            verify(parked).release()
            second.release()
            verify(replacement, never()).setOutputSurface(parked)
            verify(replacement).release()
        }
    }
}
